import XCTest
@testable import FolderTest

/// Whole phones, sharing a made-up iCloud folder and real sockets on this machine.
final class EngineTests: XCTestCase {
    /// iCloud: what one phone writes, the others see a little later, and have to ask for before they can read it.
    final class Cloud: @unchecked Sendable {
        struct Item { var data: Data; var at: Date; var by: String; var number: Int }
        private let lock = NSLock()
        private var items: [String: Item] = [:]
        private var asked: Set<String> = []
        private var count = 0
        private var most = 0
        var delay = 0.3
        var isFull = false
        var isStuck = false

        var songBytes: Int { lock.withLock { songs } }
        var mostSongBytes: Int { lock.withLock { most } }
        var songNames: [String] { lock.withLock { items.keys.filter { $0.hasPrefix("songs/") }.sorted() } }
        private var songs: Int { items.filter { $0.key.hasPrefix("songs/") }.reduce(0) { $0 + $1.value.data.count } }

        func change<T>(_ body: (inout [String: Item], inout Set<String>) throws -> T) rethrows -> T {
            try lock.withLock {
                defer { most = max(most, songs) }
                return try body(&items, &asked)
            }
        }
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    struct Folder: FolderAccess {
        struct Missing: Error {}
        let cloud: Cloud
        let phone: String

        private func wait() async throws { while cloud.isStuck { try await Task.sleep(nanoseconds: 50_000_000) } }

        func list(_ directory: String) async throws -> [FolderFile] {
            try await wait()
            return cloud.change { items, asked in
                items.compactMap { path, item in
                    guard path.hasPrefix(directory + "/") else { return nil }
                    let isMine = item.by == phone
                    let isThere = Date().timeIntervalSince(item.at) > cloud.delay && !cloud.isFull
                    guard isMine || isThere else { return nil }
                    return FolderFile(name: String(path.dropFirst(directory.count + 1)), size: item.data.count, modified: item.at,
                                      isHere: isMine || asked.contains("\(phone) \(path) \(item.number)"), isUploaded: isThere,
                                      isRefused: isMine && cloud.isFull)
                }
            }
        }
        func ask(for path: String) async {
            cloud.change { items, asked in
                if let item = items[path] { asked.insert("\(phone) \(path) \(item.number)") }
            }
        }
        func read(_ path: String) async throws -> Data {
            try await wait()
            guard let item = cloud.change({ items, _ in items[path] }) else { throw Missing() }
            return item.data
        }
        func write(_ data: Data, to path: String) async throws {
            try await wait()
            let number = cloud.next()
            cloud.change { items, _ in items[path] = .init(data: data, at: Date(), by: phone, number: number) }
        }
        func delete(_ path: String) async throws { cloud.change { items, _ in items[path] = nil } }
    }

    private var place: URL!
    private var engines: [GroupEngine] = []

    override func setUpWithError() throws {
        place = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for engine in engines {
            await engine.change(EngineSettings(usesFolder: false, usesDirect: false))
            await engine.stop()
        }
        engines = []
        try FileManager.default.removeItem(at: place)
    }

    /// Only locks out strangers. The app uses real encryption.
    @Sendable private static func toy(_ key: Data) -> JamSealer {
        JamSealer(seal: { key + $0 }, open: { $0.starts(with: key) ? Data($0.dropFirst(key.count)) : nil })
    }

    private func phone(_ name: String, _ cloud: Cloud?, direct: Bool = false) async throws -> GroupEngine {
        let engine = try GroupEngine(directory: place.appendingPathComponent(name), name: name, sealer: Self.toy)
        engines.append(engine)
        await engine.change(EngineSettings(usesFolder: true, usesDirect: direct))
        if let cloud { await engine.use(Folder(cloud: cloud, phone: name)) }
        return engine
    }

    private func file(_ size: Int, _ name: String = "song.m4a") throws -> URL {
        let url = place.appendingPathComponent(name)
        var random = SystemRandomNumberGenerator()
        var data = Data(capacity: size + 8)
        while data.count < size { withUnsafeBytes(of: random.next()) { data.append(contentsOf: $0) } }
        try data.prefix(size).write(to: url)
        return url
    }

    private func wait(upTo seconds: Double = 15, _ what: String, until done: () async -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await done() { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("waited \(seconds) s: \(what)")
    }

    private func haveMet(_ a: GroupEngine, _ b: GroupEngine) async -> Bool {
        let one = await a.state, two = await b.state
        return !one.others.isEmpty && !two.others.isEmpty && one.limitMB == two.limitMB
    }

    private func areLinked(_ a: GroupEngine, _ b: GroupEngine) async -> Bool {
        let one = await a.status.directWith, two = await b.status.directWith
        return !one.isEmpty && !two.isEmpty
    }

    private func hasExactly(_ engine: GroupEngine, _ song: GroupSong, _ original: Data) async -> Bool {
        guard await engine.state.me.have.contains(song.id) else { return false }
        return (try? Data(contentsOf: engine.url(song))) == original
    }

    func testASongIsThereWhenTheFriendOpensTheAppLater() async throws {
        let cloud = Cloud()
        let a = try await phone("a", cloud), b = try await phone("b", cloud)
        await a.start(.opened)
        await b.start(.opened)
        await wait("they meet") { await self.haveMet(a, b) }
        await b.stop()

        let original = try file(3_000_001)
        let data = try Data(contentsOf: original)
        let song = try await a.add(original, title: "One")
        // The adder deletes their own file and closes the app.
        try FileManager.default.removeItem(at: original)
        await wait("the song has left the phone") { await a.hasSentAll }
        await a.stop()

        await b.start(.opened)
        await wait("the song arrives") { await self.hasExactly(b, song, data) }
        let arrival = await b.state.me.arrivals[song.id]
        XCTAssertEqual(arrival?.way, .folder)
        XCTAssertEqual(arrival?.wake, .opened)
        await wait("the folder is empty again") { cloud.songNames.isEmpty }

        await a.start(.opened)
        await wait("the adder sees how long it took") { await a.state.others.values.first?.arrivals[song.id] != nil }
    }

    func testAFullICloudFallsBackToPhoneToPhone() async throws {
        let cloud = Cloud()
        let a = try await phone("a", cloud, direct: true), b = try await phone("b", cloud, direct: true)
        await a.start(.opened)
        await b.start(.opened)
        await wait("they link up") { await self.areLinked(a, b) }
        cloud.isFull = true
        let original = try file(10_000_000)
        let data = try Data(contentsOf: original)
        let song = try await a.add(original, title: "Two pieces")
        await wait(upTo: 30, "the song arrives directly") { await self.hasExactly(b, song, data) }
        let way = await b.state.me.arrivals[song.id]?.way
        XCTAssertEqual(way, .direct)
        await wait("the app notices, and leaves nothing waiting in line") {
            let isFull = await a.status.isFull
            return isFull && cloud.songNames.isEmpty
        }
        let problem = await a.status.problem
        XCTAssertNil(problem)
    }

    func testAStuckICloudHoldsNothingUp() async throws {
        let cloud = Cloud()
        let a = try await phone("a", cloud, direct: true), b = try await phone("b", cloud, direct: true)
        await a.start(.opened)
        await b.start(.opened)
        await wait("they link up") { await self.areLinked(a, b) }
        cloud.isStuck = true
        let original = try file(2_000_000)
        let data = try Data(contentsOf: original)
        let song = try await a.add(original, title: "One")
        await wait("the song arrives directly") { await self.hasExactly(b, song, data) }
        cloud.isStuck = false
    }

    func testATextAloneIsEnoughToFetchFromAnOpenPhone() async throws {
        let a = try await phone("a", nil, direct: true), b = try await phone("b", nil, direct: true)
        await a.start(.opened)
        let original = try file(1_500_000)
        let data = try Data(contentsOf: original)
        let song = try await a.add(original, title: "One")
        await wait("the phone knows its address") { await a.state.me.address != nil }
        await a.sent([song.id])

        await b.start(.text, isLocked: true)
        await b.accept(await a.invite())
        let count = await b.catchUp(for: 20, atLeast: 20)
        XCTAssertEqual(count, 1)
        let hasIt = await hasExactly(b, song, data)
        XCTAssertTrue(hasIt)
        let arrival = await b.state.me.arrivals[song.id]
        XCTAssertEqual(arrival?.wake, .text)
        XCTAssertEqual(arrival?.wasLocked, true)
        let waits = await WaitSummary.all(b.state)
        XCTAssertEqual(waits.map(\.wake), [.text])
        print("TEXT: \(waits.first?.longest ?? -1) s from Send to playable, on one machine")
    }

    func testASongInsideATextWaitsForItsListEntry() async throws {
        let cloud = Cloud()
        let a = try await phone("a", cloud), b = try await phone("b", cloud)
        let original = try file(9_000_000)
        let data = try Data(contentsOf: original)
        let song = try await a.add(original, title: "One")
        try await b.receive(original, named: "renamed by Messages.m4a")
        try await b.receive(try file(1000, "other.jpg"), named: "other.jpg")
        let early = await b.state.me.have.isEmpty
        XCTAssertTrue(early)
        await a.start(.opened)
        await b.start(.text)
        await wait("the entry arrives") { await self.hasExactly(b, song, data) }
        let way = await b.state.me.arrivals[song.id]?.way
        XCTAssertEqual(way, .insideText)
    }

    func testBothAddAtOnceThroughASmallFolder() async throws {
        let cloud = Cloud()
        let a = try await phone("a", cloud), b = try await phone("b", cloud)
        await a.setLimit(40)
        await a.start(.opened)
        await b.start(.opened)
        await wait("they meet, and agree on the limit") { await self.haveMet(a, b) }
        var songs: [GroupSong] = []
        for i in 0..<4 {
            songs.append(try await a.add(try file(12_000_000, "a\(i).mp4"), title: "a\(i)"))
            songs.append(try await b.add(try file(12_000_000, "b\(i).mp4"), title: "b\(i)"))
        }
        await wait(upTo: 50, "everyone has everything") { let one = await a.state.me.have.count, two = await b.state.me.have.count; return one + two == 16 }
        for song in songs {
            let one = try Data(contentsOf: a.url(song)), two = try Data(contentsOf: b.url(song))
            XCTAssertEqual(one, two)
        }
        XCTAssertLessThanOrEqual(cloud.mostSongBytes, 40 * 1_048_576)
        await wait("the folder is empty again") { cloud.songNames.isEmpty }
    }

    func testRemovingASongTakesItOffEveryPhoneAndRestartingKeepsTheRest() async throws {
        let cloud = Cloud()
        let a = try await phone("a", cloud), b = try await phone("b", cloud)
        await a.start(.opened)
        await b.start(.opened)
        let keep = try await a.add(try file(500_000, "1.mp3"), title: "Keep")
        let drop = try await a.add(try file(500_000, "2.mp3"), title: "Drop")
        await wait("both arrive") { await b.state.me.have.count == 2 }
        await b.remove(drop.id)
        await wait("it's gone") { await a.state.songs.map(\.id) == [keep.id] }
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.url(drop).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.url(drop).path))

        await b.stop()
        let again = try GroupEngine(directory: place.appendingPathComponent("b"), name: "x", sealer: Self.toy)
        let old = await b.state, new = await again.state
        XCTAssertEqual(old, new)
    }
}
