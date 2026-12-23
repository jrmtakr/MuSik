import Foundation

/// One file in the shared folder, as this phone sees it.
struct FolderFile: Equatable, Sendable {
    var name: String
    var size: Int?
    var modified: Date?
    /// The newest version is on this phone and can be read without waiting.
    var isHere = true
    var isUploaded = true
    /// The folder owner's iCloud has no room for it.
    var isRefused = false
    var problem: String?
}

/// The shared folder. A protocol, so tests can use made-up ones.
protocol FolderAccess: Sendable {
    func list(_ directory: String) async throws -> [FolderFile]
    /// Asks for a file to be brought to this phone, without waiting for it.
    func ask(for path: String) async
    func read(_ path: String) async throws -> Data
    func write(_ data: Data, to path: String) async throws
    func delete(_ path: String) async throws
}

struct EngineSettings: Codable, Equatable, Sendable {
    var usesFolder = true
    var usesDirect = true
    /// Acts as if the folder owner's iCloud were full.
    var pretendsFull = false
}

/// What the screens show.
struct EngineStatus: Equatable, Sendable {
    var state: GroupState
    var settings = EngineSettings()
    var directWith: Set<String> = []
    var hasFolder = false
    var isFull = false
    var folderBytes = 0
    var problem: String?
}

/// Keeps this phone and the group in step while the app runs, through the folder and straight from phone to phone at the
/// same time. Whichever brings a piece first wins.
actor GroupEngine {
    private(set) var state: GroupState
    private(set) var settings: EngineSettings
    private let store: SongStore
    private let file: URL
    private let sealer: @Sendable (Data) -> JamSealer
    private let port: UInt16?
    private let onChange: @Sendable (EngineStatus) -> Void

    private var folder: FolderAccess?
    private var driver: JamLinkDriver?
    private var network = JamLinkDriver.Network()
    private var linked: Set<JamPeerID> = []
    private var wake: (how: Arrival.Wake, at: Date, isLocked: Bool)?
    private var loop: Task<Void, Never>?

    private var isPassing = false
    private var wantsPass = false
    private var isListDirty = true
    private var isLinkDirty = true
    private var lastSaid = Date.distantPast
    private var lastRead: [String: FolderFile] = [:]
    private var neededSince: [PieceID: Date] = [:]
    private var refusedUntil = Date.distantPast
    private var bytesInFolder = 0
    private var problem: String?
    private var fetching: Set<PieceID> = []
    private var triedDirect: [PieceID: Date] = [:]
    private var lastPass = Date.distantPast
    private(set) var hasReadLists = false

    private static let passEvery: TimeInterval = 3
    private static let sayEvery: TimeInterval = 2
    private static let refusedFor: TimeInterval = 600
    private static let mostAtOnce = 2

    private struct Saved: Codable {
        var state: GroupState
        var settings: EngineSettings
    }

    init(directory: URL, name: String, port: UInt16? = nil, sealer: @escaping @Sendable (Data) -> JamSealer,
         onChange: @escaping @Sendable (EngineStatus) -> Void = { _ in }) throws {
        store = try SongStore(root: directory.appendingPathComponent("Songs", isDirectory: true))
        file = directory.appendingPathComponent("group.json")
        self.sealer = sealer
        self.port = port
        self.onChange = onChange
        if let data = try? Data(contentsOf: file) {
            // A list that can't be read is an error, not an empty playlist.
            let saved = try JSONDecoder().decode(Saved.self, from: data)
            state = saved.state
            settings = saved.settings
        } else {
            let now = Date()
            state = GroupState(me: MemberFile(id: UUID().uuidString, name: name, joinedAt: now, key: JamSealer.newKey(), seenAt: now))
            settings = EngineSettings()
        }
    }

    var status: EngineStatus {
        EngineStatus(state: state, settings: settings,
                     directWith: Set(state.others.keys.filter { JamLinkID.make(from: $0).map(linked.contains) == true }),
                     hasFolder: folder != nil, isFull: isFull, folderBytes: bytesInFolder, problem: problem)
    }

    private var isFull: Bool { settings.pretendsFull || Date() < refusedUntil }

    nonisolated func url(_ song: GroupSong) -> URL { store.url(song) }

    // MARK: - From the app

    /// The app was opened, or something woke it. The waits are measured from here.
    func start(_ how: Arrival.Wake, isLocked: Bool = false) {
        // Being woken while it's already open changes nothing. Being opened does.
        if loop == nil || how == .opened { wake = (how, Date(), isLocked) }
        state.me.seenAt = Date()
        changed()
        openLink()
        driver?.nudge()
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.beat()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        save()
    }

    func use(_ folder: FolderAccess?) {
        self.folder = folder
        lastRead = [:]
        neededSince = [:]
        refusedUntil = .distantPast
        hasReadLists = false
        problem = nil
        isListDirty = true
        tell()
    }

    /// The folder changed.
    func folderChanged() { wantsPass = true }

    func networkChanged(_ new: JamLinkDriver.Network) {
        network = new
        driver?.networkChanged(new)
    }

    func change(_ settings: EngineSettings) {
        self.settings = settings
        if !settings.usesDirect { closeLink() } else { openLink() }
        wantsPass = true
        save()
        tell()
    }

    func rename(_ name: String) {
        state.me.name = name
        changed()
    }

    func setLimit(_ megabytes: Int) {
        state.me.limitMB = megabytes
        state.me.limitSetAt = Date()
        changed()
    }

    func add(_ song: GroupSong) {
        state.me.songs.append(song)
        state.me.have.insert(song.id)
        changed()
    }

    /// Copies the file first, away from everything else, because a big video takes a moment.
    nonisolated func add(_ file: URL, title: String) async throws -> GroupSong {
        let member = await state.me.id
        let store = store
        let song = try await Task.detached { try store.add(file, title: title, by: member) }.value
        await add(song)
        return song
    }

    func remove(_ id: UUID) {
        state.me.removed.insert(id)
        dropRemoved()
        changed()
    }

    func sent(_ songs: [UUID], at date: Date = Date()) {
        for id in songs { state.me.texted[id] = date }
        changed()
    }

    /// What a text carries: who's sending it and where that phone is right now.
    func invite() -> String {
        JamInvite(encoded: state.me.address ?? "")?.encoded
            ?? JamInvite(key: state.key, peerID: JamLinkID.make(from: state.me.id)!, isReply: false, endpoints: []).encoded
    }

    func accept(_ invite: String) {
        guard let invite = JamInvite(encoded: invite) else { return }
        // Someone without the folder joins on the text alone.
        if state.others.isEmpty, state.key != invite.key {
            state.me.key = invite.key
            changed()
            closeLink()
        }
        openLink()
        if invite.key == state.key, !invite.endpoints.isEmpty { driver?.add(invite) }
    }

    func receive(_ file: URL, named name: String) throws {
        try store.receive(file, named: name)
        claimTexted()
        tell()
    }

    /// Runs until there's nothing left to wait for. Used when iOS gives the app only a few seconds.
    /// - Returns: how many songs came in.
    func catchUp(for seconds: TimeInterval, atLeast: TimeInterval) async -> Int {
        let before = state.me.arrivals.count
        let began = Date()
        while Date().timeIntervalSince(began) < seconds, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 300_000_000)
            let isNew = state.me.arrivals.count > before
            if state.missing.isEmpty, hasSentAll, isNew || Date().timeIntervalSince(began) > atLeast { break }
        }
        await writeList()
        save()
        return state.me.arrivals.count - before
    }

    /// Whether everything this phone owes the others has left it.
    var hasSentAll: Bool {
        guard folder != nil, settings.usesFolder, !isFull else { return true }
        guard !isListDirty else { return false }
        return state.me.songs.allSatisfy { song in
            state.removed.contains(song.id) || state.me.uploaded[song.id] != nil
                || state.recentOthers(now: Date()).allSatisfy { $0.have.contains(song.id) }
        }
    }

    // MARK: - Running

    private func beat() async {
        if isLinkDirty, driver != nil, Date().timeIntervalSince(lastSaid) >= Self.sayEvery,
           let data = try? JSONEncoder().encode(state.me) {
            isLinkDirty = false
            lastSaid = Date()
            driver?.publish(data)
        }
        fetchDirectly()
        if wantsPass || Date().timeIntervalSince(lastPass) >= Self.passEvery, !isPassing {
            // On its own, so a slow iCloud never holds up the direct way.
            Task { await pass() }
        }
    }

    private func changed(said: Bool = true) {
        state.me.version += 1
        isListDirty = true
        if said { isLinkDirty = true }
        fillShelf()
        save()
        tell()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(Saved(state: state, settings: settings)) else { return }
        try? data.write(to: file, options: .atomic)
    }

    private func tell() { onChange(status) }

    private func merge(_ other: MemberFile) {
        let key = state.key
        guard state.merge(other, now: Date()) else { return }
        dropRemoved()
        fillShelf()
        claimTexted()
        save()
        if key != state.key { closeLink() }
        openLink()
        if let invite = other.address.flatMap(JamInvite.init(encoded:)), invite.key == state.key { driver?.add(invite) }
        wantsPass = true
        tell()
    }

    private func dropRemoved() {
        for song in state.everyone.flatMap(\.songs) where state.removed.contains(song.id) {
            store.remove(song)
            state.me.have.remove(song.id)
            state.me.partly[song.id] = nil
        }
    }

    private func song(_ id: UUID) -> GroupSong? { state.songs.first { $0.id == id } }

    private func got(_ data: Data, _ piece: PieceID, _ way: Arrival.Way) {
        guard !state.me.has(piece), let song = song(piece.song) else { return }
        do {
            guard try store.write(data, song, piece.index) else { return }
        } catch {
            problem = "This phone couldn't save a song: \(error.localizedDescription)"
            return tell()
        }
        state.me.partly[song.id, default: []].insert(piece.index)
        if state.me.partly[song.id]!.count == song.pieceCount { finished(song, way) } else { changed(said: false) }
    }

    private func finished(_ song: GroupSong, _ way: Arrival.Way) {
        state.me.partly[song.id] = nil
        state.me.have.insert(song.id)
        let now = Date()
        state.me.arrivals[song.id] = Arrival(at: now, way: way, wake: wake?.how ?? .background, wokeAt: wake?.at ?? now,
                                             listedAt: state.listedAt[song.id] ?? now, wasLocked: wake?.isLocked ?? false)
        changed()
        wantsPass = true
    }

    private func claimTexted() {
        for song in store.claim(state.songs.filter { !state.me.have.contains($0.id) }) { finished(song, .insideText) }
    }

    // MARK: - The folder

    private func pass() async {
        guard !isPassing, let folder, settings.usesFolder else { return }
        isPassing = true
        wantsPass = false
        defer {
            isPassing = false
            lastPass = Date()
        }
        do {
            try await readLists(folder)
            // The list goes first, so friends know about a song before its file is there.
            await writeList()
            try await moveSongs(folder)
            if problem != nil {
                problem = nil
                tell()
            }
        } catch {
            problem = "The folder isn't answering: \(error.localizedDescription)"
            tell()
        }
    }

    private func readLists(_ folder: FolderAccess) async throws {
        var isComplete = true
        for file in try await folder.list("members") where file.name.hasSuffix(".json") {
            if file.name == "\(state.me.id).json" {
                if file.isRefused { refusedUntil = Date().addingTimeInterval(Self.refusedFor) }
                continue
            }
            guard file.isHere else {
                isComplete = false
                await folder.ask(for: "members/\(file.name)")
                continue
            }
            guard lastRead[file.name] != file else { continue }
            // A list caught halfway can't be read. It's read again on the next round.
            guard let data = try? await folder.read("members/\(file.name)"),
                  let member = try? JSONDecoder().decode(MemberFile.self, from: data) else {
                isComplete = false
                continue
            }
            lastRead[file.name] = file
            merge(member)
        }
        hasReadLists = isComplete
    }

    private func writeList() async {
        guard isListDirty, let folder, settings.usesFolder, !settings.pretendsFull,
              let data = try? JSONEncoder().encode(state.me) else { return }
        isListDirty = false
        do {
            try await folder.write(data, to: "members/\(state.me.id).json")
        } catch {
            isListDirty = true
            problem = "Your list couldn't go in the folder: \(error.localizedDescription)"
            tell()
        }
    }

    private func moveSongs(_ folder: FolderAccess) async throws {
        var files: [FolderPiece: FolderFile] = [:]
        for file in try await folder.list("songs") {
            if let copy = FolderPiece(name: file.name) { files[copy] = file }
        }
        let mine = files.filter { $0.key.from == state.me.id }
        if mine.contains(where: \.value.isRefused) {
            refusedUntil = Date().addingTimeInterval(Self.refusedFor)
            // Nothing is left waiting in line, or iOS would keep telling people that iCloud is full.
            for (copy, file) in mine where !file.isUploaded {
                try await folder.delete("songs/\(copy.name)")
                files[copy] = nil
            }
        }
        bytesInFolder = files.keys.reduce(0) { $0 + (song($1.piece.song)?.pieceLength($1.piece.index) ?? 0) }

        let plan = FolderPlan.make(state, inFolder: Set(files.keys), neededSince: &neededSince, isFull: isFull, now: Date())
        for copy in plan.delete { try? await folder.delete("songs/\(copy.name)") }
        noteUploads(files, plan)

        for copy in plan.fetch.prefix(6) {
            guard files[copy]!.isHere else {
                await folder.ask(for: "songs/\(copy.name)")
                continue
            }
            guard !state.me.has(copy.piece) else { continue }
            if let data = try? await folder.read("songs/\(copy.name)") { got(data, copy.piece, .folder) }
        }
        for piece in plan.upload.prefix(4) {
            guard let song = song(piece.song) else { continue }
            let data = try store.read(song, piece.index)
            try await folder.write(data, to: "songs/\(FolderPiece(piece, from: state.me.id).name)")
        }
        if plan.upload.count > 4 || !plan.fetch.isEmpty { wantsPass = true }
        tell()
    }

    /// Notes the moment a song had fully left this phone, to tell a slow upload from a slow download.
    private func noteUploads(_ files: [FolderPiece: FolderFile], _ plan: FolderPlan) {
        for song in state.me.songs where state.me.uploaded[song.id] == nil && !state.removed.contains(song.id) {
            let copies = (0..<song.pieceCount).map { files[FolderPiece(PieceID(song: song.id, index: $0), from: state.me.id)] }
            guard copies.allSatisfy({ $0?.isUploaded == true }) else { continue }
            state.me.uploaded[song.id] = Date()
            changed()
        }
    }

    // MARK: - Straight from phone to phone

    private func openLink() {
        guard driver == nil, settings.usesDirect, loop != nil || wake != nil, let id = JamLinkID.make(from: state.me.id) else { return }
        let key = state.key
        let driver = JamLinkDriver(key: key, selfID: id, name: state.me.name, isHost: false, sealer: sealer(key))
        driver.onMessage = { [weak self] body in
            guard let member = try? JSONDecoder().decode(MemberFile.self, from: body) else { return }
            Task { await self?.merge(member) }
        }
        driver.onPeersChanged = { [weak self] peers in
            let direct = Set(peers.filter(\.isDirect).map(\.id))
            Task { await self?.linkedChanged(direct) }
        }
        driver.onAddressesChanged = { [weak self] in Task { await self?.addressChanged() } }
        driver.shareSongs { [shelf] in shelf[$0] }
        self.driver = driver
        isLinkDirty = true
        lastSaid = .distantPast
        driver.start(network: network, port: port)
        for other in state.others.values {
            if let invite = other.address.flatMap(JamInvite.init(encoded:)), invite.key == key { driver.add(invite) }
        }
        fillShelf()
    }

    private func closeLink() {
        driver?.stop()
        driver = nil
        linked = []
        fetching = []
    }

    private func linkedChanged(_ direct: Set<JamPeerID>) {
        guard direct != linked else { return }
        linked = direct
        triedDirect = [:]
        tell()
    }

    private func addressChanged() {
        guard let driver, driver.key == state.key else { return }
        let address = driver.invite(isReply: false)
        guard !address.endpoints.isEmpty, address.encoded != state.me.address else { return }
        state.me.address = address.encoded
        changed()
    }

    private let shelf = Shelf()

    private func fillShelf() {
        var songs: [UUID: JamSongShare.Saved] = [:]
        for song in state.songs where state.me.have.contains(song.id) {
            for index in 0..<song.pieceCount {
                songs[PieceID(song: song.id, index: index).direct] = .init(
                    url: store.url(song), size: song.pieceLength(index), fileExtension: "piece", offset: index * GroupSong.pieceSize)
            }
        }
        shelf.fill(songs)
    }

    private func fetchDirectly() {
        guard let driver, settings.usesDirect, !linked.isEmpty else { return }
        let now = Date()
        for piece in state.missing where fetching.count < Self.mostAtOnce {
            guard !fetching.contains(piece), now.timeIntervalSince(triedDirect[piece] ?? .distantPast) > 4 else { continue }
            fetching.insert(piece)
            triedDirect[piece] = now
            Task {
                let data = await Self.load(piece, from: driver)
                fetching.remove(piece)
                if let data { got(data, piece, .direct) }
            }
        }
    }

    private static func load(_ piece: PieceID, from driver: JamLinkDriver) async -> Data? {
        guard let incoming = await driver.song(piece.direct, onlyIfQuick: false), incoming.size <= GroupSong.pieceSize else { return nil }
        defer { driver.stopSong(piece.direct) }
        var all = Data()
        while all.count < incoming.size {
            let next: Data? = await withCheckedContinuation { done in
                incoming.read(at: all.count, limit: 262_144) { done.resume(returning: $0) }
            }
            guard let next else { return nil }
            all.append(next)
        }
        return all
    }
}

/// The pieces this phone can pass on. The link asks from its own queue.
private final class Shelf: @unchecked Sendable {
    private let lock = NSLock()
    private var songs: [UUID: JamSongShare.Saved] = [:]

    func fill(_ new: [UUID: JamSongShare.Saved]) { lock.withLock { songs = new } }
    subscript(id: UUID) -> JamSongShare.Saved? { lock.withLock { songs[id] } }
}
