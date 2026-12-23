import Foundation

// A group shares one folder in iCloud Drive. Every phone writes only its own list there, so two phones never change the
// same file at the same time. The folder holds a song only until everyone has it, and never more than a fixed amount.

struct GroupSong: Codable, Equatable, Identifiable, Sendable {
    /// Songs travel in pieces, so a big video fits through a small folder.
    static let pieceSize = 8 * 1024 * 1024

    let id: UUID
    let title: String
    let fileExtension: String
    let size: Int
    /// One check per piece, to notice a piece that arrived damaged.
    let checks: [UInt64]
    let addedAt: Date
    let addedBy: String

    var pieceCount: Int { checks.count }
    func pieceLength(_ index: Int) -> Int { min(Self.pieceSize, size - index * Self.pieceSize) }

    static func check(_ data: Data) -> UInt64 {
        data.withUnsafeBytes { bytes in
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325 ^ UInt64(bytes.count)
            var at = 0
            while at + 8 <= bytes.count {
                hash = (hash ^ UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt64.self))) &* 0x100_0000_01b3
                hash ^= hash >> 32
                at += 8
            }
            while at < bytes.count {
                hash = (hash ^ UInt64(bytes[at])) &* 0x100_0000_01b3
                at += 1
            }
            return hash
        }
    }
}

struct PieceID: Hashable, Sendable {
    let song: UUID
    let index: Int

    /// The name this piece has when it goes straight from phone to phone.
    var direct: UUID {
        var id = song.uuid
        withUnsafeMutableBytes(of: &id) { bytes in
            let mixed = bytes.loadUnaligned(fromByteOffset: 12, as: UInt32.self) ^ UInt32(index + 1).bigEndian
            bytes.storeBytes(of: mixed, toByteOffset: 12, as: UInt32.self)
        }
        return UUID(uuid: id)
    }
}

/// A piece in the folder. Its name says which phone put it there, so two phones can't overwrite each other.
struct FolderPiece: Hashable, Sendable {
    let piece: PieceID
    let from: String

    var name: String { "\(piece.song.uuidString).\(piece.index).\(from)" }

    init(_ piece: PieceID, from: String) {
        self.piece = piece
        self.from = from
    }

    init?(name: String) {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let song = UUID(uuidString: parts[0]), let index = Int(parts[1]), index >= 0,
              !parts[2].isEmpty else { return nil }
        self.init(PieceID(song: song, index: index), from: parts[2])
    }
}

/// How a song got here, and what had the app running at that moment.
struct Arrival: Codable, Equatable, Sendable {
    enum Way: String, Codable, Sendable { case folder, direct, insideText }
    enum Wake: String, Codable, Sendable, CaseIterable { case opened, text, checkIn, background }

    var at: Date
    var way: Way
    var wake: Wake
    /// When the app was opened or woken.
    var wokeAt: Date
    /// When this phone first heard about the song.
    var listedAt: Date
    var wasLocked: Bool
}

/// Everything one phone says about itself. Only that phone writes it.
struct MemberFile: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var joinedAt: Date
    /// Locks what goes from phone to phone. The group uses the key of whoever joined first.
    var key: Data
    var version = 1
    var seenAt: Date
    var songs: [GroupSong] = []
    var removed: Set<UUID> = []
    var have: Set<UUID> = []
    var partly: [UUID: Set<Int>] = [:]
    /// Where this phone can be reached directly right now.
    var address: String?
    var uploaded: [UUID: Date] = [:]
    var texted: [UUID: Date] = [:]
    var arrivals: [UUID: Arrival] = [:]
    var limitMB = 250
    var limitSetAt = Date.distantPast

    func has(_ piece: PieceID) -> Bool { have.contains(piece.song) || partly[piece.song]?.contains(piece.index) == true }
}

struct GroupState: Codable, Equatable, Sendable {
    /// Someone who hasn't opened the app for this long doesn't hold up the folder. Once they're back, their missing songs
    /// are put in again.
    static let awayAfter: TimeInterval = 7 * 86400

    var me: MemberFile
    var others: [String: MemberFile] = [:]
    var listedAt: [UUID: Date] = [:]

    var everyone: [MemberFile] { [me] + others.values.sorted { $0.id < $1.id } }
    var removed: Set<UUID> { everyone.reduce(into: []) { $0.formUnion($1.removed) } }

    /// Newest first.
    var songs: [GroupSong] {
        let gone = removed
        var seen: Set<UUID> = []
        return everyone.flatMap(\.songs)
            .filter { !gone.contains($0.id) && seen.insert($0.id).inserted }
            .sorted { ($0.addedAt, $0.id.uuidString) > ($1.addedAt, $1.id.uuidString) }
    }

    var key: Data { everyone.min { ($0.joinedAt, $0.id) < ($1.joinedAt, $1.id) }!.key }
    var limitMB: Int { everyone.max { $0.limitSetAt < $1.limitSetAt }!.limitMB }

    func recentOthers(now: Date) -> [MemberFile] {
        others.values.filter { now.timeIntervalSince($0.seenAt) < Self.awayAfter }
    }

    /// The first pieces of every song go before the rest of a big one, so a video never holds up the songs behind it.
    var missing: [PieceID] {
        songs.filter { !me.have.contains($0.id) }.flatMap { song in
            (0..<song.pieceCount).map { PieceID(song: song.id, index: $0) }.filter { !me.has($0) }
        }.inTurns()
    }

    /// Takes in what another phone says. False when it's old news.
    mutating func merge(_ file: MemberFile, now: Date) -> Bool {
        guard file.id != me.id, file.version > others[file.id]?.version ?? 0 else { return false }
        others[file.id] = file
        for song in file.songs where listedAt[song.id] == nil { listedAt[song.id] = now }
        return true
    }
}

extension Array where Element == PieceID {
    /// Keeps the order of the songs, but goes round them four pieces at a time.
    func inTurns() -> [PieceID] {
        enumerated().sorted { ($0.element.index / 4, $0.offset) < ($1.element.index / 4, $1.offset) }.map(\.element)
    }
}

/// What to do with the songs in the folder right now.
struct FolderPlan: Equatable, Sendable {
    var upload: [PieceID] = []
    var delete: [FolderPiece] = []
    /// Copies in the folder that this phone still needs.
    var fetch: [FolderPiece] = []

    /// How long a phone waits for the one ahead of it to put a piece in the folder.
    static let turn: TimeInterval = 60

    /// - Parameters:
    ///   - neededSince: how long this phone has seen each piece missing. Kept from one plan to the next.
    ///   - isFull: the folder owner's iCloud has no room, so nothing new goes in.
    static func make(_ state: GroupState, inFolder: Set<FolderPiece>, neededSince: inout [PieceID: Date],
                     isFull: Bool = false, now: Date) -> FolderPlan {
        var plan = FolderPlan()
        let me = state.me
        let songs = state.songs
        let recent = state.recentOthers(now: now)
        let known = Dictionary(uniqueKeysWithValues: songs.map { ($0.id, $0) })
        let gone = state.removed
        let copies = Dictionary(grouping: inFolder, by: \.piece)

        plan.fetch = state.missing.compactMap { piece in copies[piece]?.min { $0.from < $1.from } }

        var mine: [PieceID] = []
        var stillNeeded: Set<PieceID> = []
        for song in songs {
            let holders = ([me] + recent).filter { $0.have.contains(song.id) }
                .sorted { ($0.id == song.addedBy ? 0 : 1, $0.id) < ($1.id == song.addedBy ? 0 : 1, $1.id) }
            for index in 0..<song.pieceCount {
                let piece = PieceID(song: song.id, index: index)
                guard recent.contains(where: { !$0.has(piece) }) else { continue }
                stillNeeded.insert(piece)
                guard let place = holders.firstIndex(where: { $0.id == me.id }) else { continue }
                let since = neededSince[piece] ?? now
                neededSince[piece] = since
                let others = (copies[piece] ?? []).filter { $0.from != me.id }
                if others.contains(where: { $0.from < me.id }) { continue }
                let isMineThere = inFolder.contains(FolderPiece(piece, from: me.id))
                if isMineThere || (others.isEmpty && now.timeIntervalSince(since) >= Double(place) * Self.turn) { mine.append(piece) }
            }
        }
        neededSince = neededSince.filter { stillNeeded.contains($0.key) }

        // Everyone gets an equal share of the space, so phones that put songs in at the same moment can't go over it.
        var room = state.limitMB * 1_048_576 / (recent.count + 1)
        var keep: Set<PieceID> = []
        for piece in mine.inTurns() {
            let size = known[piece.song]!.pieceLength(piece.index)
            guard size <= room else { continue }
            room -= size
            keep.insert(piece)
            if !isFull, !inFolder.contains(FolderPiece(piece, from: me.id)) { plan.upload.append(piece) }
        }

        plan.delete = inFolder.filter { copy in
            if gone.contains(copy.piece.song) { return true }
            // A song nobody listed yet: its list may still be on the way.
            guard known[copy.piece.song] != nil else { return copy.from == me.id }
            if copy.from == me.id { return !keep.contains(copy.piece) }
            return !stillNeeded.contains(copy.piece) && me.has(copy.piece)
        }.sorted { $0.name < $1.name }
        return plan
    }
}

/// The waits, per way of waking the app.
struct WaitSummary: Equatable, Sendable {
    static let most: TimeInterval = 600

    let wake: Arrival.Wake
    var waits: [TimeInterval]

    var count: Int { waits.count }
    var typical: TimeInterval { waits.sorted()[waits.count / 2] }
    var longest: TimeInterval { waits.max()! }
    var passes: Bool { longest <= Self.most }

    /// When the app was opened by hand, the clock starts at opening. When something woke it, the clock starts when the
    /// text was sent, or else when the song was added.
    static func wait(_ arrival: Arrival, song: GroupSong, texted: Date?) -> TimeInterval {
        switch arrival.wake {
        case .opened: max(0, arrival.at.timeIntervalSince(max(arrival.wokeAt, song.addedAt)))
        case .text: max(0, arrival.at.timeIntervalSince(texted ?? song.addedAt))
        case .checkIn, .background: max(0, arrival.at.timeIntervalSince(song.addedAt))
        }
    }

    static func all(_ state: GroupState) -> [WaitSummary] {
        let songs = Dictionary(state.everyone.flatMap(\.songs).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let texted = state.everyone.reduce(into: [UUID: Date]()) { $0.merge($1.texted) { min($0, $1) } }
        var waits: [Arrival.Wake: [TimeInterval]] = [:]
        for member in state.everyone {
            for (id, arrival) in member.arrivals {
                guard let song = songs[id] else { continue }
                waits[arrival.wake, default: []].append(wait(arrival, song: song, texted: texted[id]))
            }
        }
        return Arrival.Wake.allCases.compactMap { wake in waits[wake].map { WaitSummary(wake: wake, waits: $0) } }
    }
}
