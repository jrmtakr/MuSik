import Network
import XCTest
@testable import MusicPlayer

@MainActor
final class JamPlaybackTests: XCTestCase {
    private var jams: PartyQueueService { .shared }

    private func state(_ position: Double, at time: TimeInterval, measured: Bool = true, playing: Bool = true, entry: UUID) -> JamPlaybackState {
        JamPlaybackState(entryID: entry, title: "Song", artist: "Artist", youtubeVideoID: nil, durationSeconds: 200, isPlaying: playing,
                         positionSeconds: position, playbackRate: 1, updatedAt: time, updatedBy: "Host", measuredAt: measured ? time : nil)
    }

    func testTheHostSpeaksUpOnlyWhenSomethingChanged() {
        let id = UUID()
        let last = state(10, at: 1000, entry: id)
        XCTAssertFalse(PartyQueueService.isWorthSending(state(11.01, at: 1001, entry: id), after: last))
        XCTAssertTrue(PartyQueueService.isWorthSending(state(11.2, at: 1001, entry: id), after: last), "out of step")
        XCTAssertTrue(PartyQueueService.isWorthSending(state(14, at: 1004, entry: id), after: last), "now and then for latecomers")
        XCTAssertTrue(PartyQueueService.isWorthSending(state(11, at: 1001, playing: false, entry: id), after: last))
        XCTAssertTrue(PartyQueueService.isWorthSending(state(0, at: 1001, entry: UUID()), after: last))
        XCTAssertTrue(PartyQueueService.isWorthSending(state(11, at: 1001, entry: id), after: state(10, at: 1000, measured: false, entry: id)),
                      "the first exact time goes out at once")
    }

    func testOnlyTheSameRecordingCounts() {
        func same(_ a: (String?, Double?), _ b: (String?, Double?)) -> Bool {
            PartyQueueService.isSameRecording(videoID: a.0, duration: a.1, asVideoID: b.0, duration: b.1)
        }
        XCTAssertTrue(same(("a", 200), ("a", 200.9)))
        XCTAssertTrue(same(("a", nil), ("a", 200)))
        XCTAssertFalse(same(("a", 200), ("a", 230)), "a wrong ID on a saved song is caught by its length")
        XCTAssertTrue(same((nil, 200.1), ("a", 200.3)))
        XCTAssertFalse(same((nil, 204), ("a", 200)))
        XCTAssertFalse(same((nil, nil), (nil, nil)))
    }

    func testAnOpeningIsJoinedToTheRestWithoutAGap() {
        let whole = LocalMediaCacheProxy.split(start: 0, end: 999, opening: 160)
        XCTAssertEqual(whole?.ready, 0..<160)
        XCTAssertEqual(whole?.restFrom, 160)
        let inside = LocalMediaCacheProxy.split(start: 10, end: 99, opening: 160)
        XCTAssertEqual(inside?.ready, 10..<100)
        XCTAssertNil(inside?.restFrom)
        XCTAssertNil(LocalMediaCacheProxy.split(start: 160, end: 999, opening: 160))
        XCTAssertNil(LocalMediaCacheProxy.split(start: 0, end: 159, opening: 160)?.restFrom)
        XCTAssertEqual(LocalMediaCacheProxy.totalLength(inContentRange: "bytes 0-159/4000"), 4000)
        XCTAssertNil(LocalMediaCacheProxy.totalLength(inContentRange: "bytes 0-159/*"))
    }

    func testAWarmPhonePreparesLess() {
        XCTAssertEqual(JamSongs.countToPrepare(thermalState: .nominal, isLowPower: false), JamSongs.songsReady)
        XCTAssertEqual(JamSongs.countToPrepare(thermalState: .nominal, isLowPower: true), 3)
        XCTAssertEqual(JamSongs.countToPrepare(thermalState: .serious, isLowPower: false), 1)
        XCTAssertEqual(JamSongs.countToPrepare(thermalState: .critical, isLowPower: false), 0)
    }

    func testTheFirstAnswerWinsAndNobodyAnsweringEndsTheWait() async {
        let quick = await FirstFound<Int>().of([
            { try? await Task.sleep(for: .seconds(5)); return 1 },
            { nil },
            { try? await Task.sleep(for: .milliseconds(20)); return 2 }
        ])
        XCTAssertEqual(quick, 2)
        let none = await FirstFound<Int>().of([{ nil }, { nil }])
        XCTAssertNil(none)
    }

    /// The whole way from a friend's file to what the player reads, while the song is still coming in.
    func testThePlayerReadsAFriendsSongWhileItArrives() async throws {
        let song = Data((0..<400_000).map { UInt8(truncatingIfNeeded: $0 &* 7 >> 2) })
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
        try song.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let id = UUID()
        let friend = JamSongShare(), own = JamSongShare()
        friend.saved = { _ in .init(url: file, size: song.count, fileExtension: "m4a") }
        own.link = { _ in (0.01, false) }
        let wire = DispatchQueue(label: "test.wire")
        friend.send = { _, body in wire.asyncAfter(deadline: .now() + 0.005) { own.received(body, from: 1, now: JamClock.now) } }
        own.send = { _, body in wire.asyncAfter(deadline: .now() + 0.005) { friend.received(body, from: 2, now: JamClock.now) } }
        let found = await withCheckedContinuation { done in
            wire.async { own.ask(for: id, friends: [1], now: JamClock.now) { done.resume(returning: $0) } }
        }
        let incoming = try XCTUnwrap(found)
        JamSongServer.add(incoming)
        defer { JamSongServer.remove(id) }

        LocalMediaCacheProxy.shared.start()
        var url = incoming.url
        for _ in 0..<50 where url.scheme != "http" {
            url = LocalMediaCacheProxy.proxiedURL(for: incoming.url)
            if url.scheme != "http" { try await Task.sleep(for: .milliseconds(100)) }
        }
        let (all, _) = try await URLSession.shared.data(from: url)
        XCTAssertEqual(all, song)
        var request = URLRequest(url: url)
        request.setValue("bytes=399000-399999", forHTTPHeaderField: "Range")
        let (end, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(end, song[399_000...])
    }

    func testGoesBackIntoAJamOnlySoonAfter() {
        XCTAssertTrue(PartyQueueService.shouldRejoin(lastSeen: 1000, now: 1060))
        XCTAssertFalse(PartyQueueService.shouldRejoin(lastSeen: 1000, now: 9000))
        XCTAssertFalse(PartyQueueService.shouldRejoin(lastSeen: 1000, now: 900))
    }

    /// Ten quick skips through songs of 3, 6 and 12 minutes, on a connection that takes 0.2 s to answer and carries
    /// 10 Mbps. Prints how long each start waits for its first three seconds of music.
    func testQuickSkipsPlayRightAwayWhateverTheLength() async throws {
        let server = try SlowServer(delay: 0.2, bytesPerSecond: 1_250_000)
        defer { server.stop() }
        LocalMediaCacheProxy.shared.start()
        for _ in 0..<50 where LocalMediaCacheProxy.currentPort == nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertNotNil(LocalMediaCacheProxy.currentPort)

        func start(_ song: URL) async throws -> TimeInterval {
            let url = LocalMediaCacheProxy.proxiedURL(for: song)
            XCTAssertEqual(url.path, "/proxy")
            let port = try XCTUnwrap(url.port.flatMap { NWEndpoint.Port(rawValue: UInt16($0)) })
            let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
            defer { connection.cancel() }
            let began = Date()
            connection.start(queue: .global())
            let ask = "GET /proxy?\(url.query(percentEncoded: true) ?? "") HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-\r\n\r\n"
            connection.send(content: Data(ask.utf8), completion: .idempotent)
            await withCheckedContinuation { done in
                connection.receive(minimumIncompleteLength: 48_000, maximumLength: 1_000_000) { data, _, _, _ in
                    XCTAssertGreaterThanOrEqual(data?.count ?? 0, 48_000)
                    done.resume()
                }
            }
            return Date().timeIntervalSince(began)
        }

        for (minutes, size) in [(3, 2_880_000), (6, 5_760_000), (12, 11_520_000)] {
            let songs = (0..<10).map { server.url("\(minutes)-\($0)", size: size) }
            let cold = try await start(server.url("\(minutes)-cold", size: size))
            for song in songs { await LocalMediaCacheProxy.prepareOpening(of: song, headers: nil, bytes: JamSongs.openingBytes) }
            // From here on the internet doesn't answer in time, so a start under 1 s can only come from memory. That holds
            // on a slow Mac too.
            server.answers(after: 60)
            var waits: [TimeInterval] = []
            for song in songs { waits.append(try await start(song)) }
            print(String(format: "JAM SKIPS: %d min songs, not prepared %.0f ms, prepared: slowest of 10 skips %.0f ms", minutes, cold * 1000, waits.max()! * 1000))
            XCTAssertLessThan(waits.max()!, 1)
            // The songs skipped in the round before were never answered. If they kept their download slots, this start
            // would wait about 12 s, until they time out.
            XCTAssertLessThan(cold, 8)
            server.answers(after: 0.2)
        }

        // A song skipped before anything arrived isn't marked as broken.
        server.answers(after: 60)
        let skipped = server.url("skipped", size: 300_000)
        let before = try XCTUnwrap(URLComponents(url: LocalMediaCacheProxy.proxiedURL(for: skipped), resolvingAgainstBaseURL: false))
        let leaving = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(before.port.flatMap { NWEndpoint.Port(rawValue: UInt16($0)) }), using: .tcp)
        leaving.start(queue: .global())
        leaving.send(content: Data("GET /proxy?\(before.percentEncodedQuery ?? "") HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-\r\n\r\n".utf8),
                     completion: .idempotent)
        try await Task.sleep(for: .seconds(1))
        leaving.cancel()
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(LocalMediaCacheProxy.upstreamFailureStatus(for: skipped))
        server.answers(after: 0.2)

        // The rest of the song follows on without a missing or doubled byte.
        let song = server.url("whole", size: 300_000)
        await LocalMediaCacheProxy.prepareOpening(of: song, headers: nil, bytes: JamSongs.openingBytes)
        let (all, _) = try await URLSession.shared.data(from: LocalMediaCacheProxy.proxiedURL(for: song))
        XCTAssertEqual(all, SlowServer.bytes(0..<300_000))
        LocalMediaCacheProxy.dropOpenings()
    }

    func testAFinishedJamKeepsItsSongsAndNothingElse() async throws {
        let quiet = await jams.createParty(name: "Quiet")
        jams.leaveParty(id: quiet.id)
        XCTAssertNil(jams.parties.first { $0.id == quiet.id }, "a Jam without music leaves nothing behind")

        let jam = await jams.createParty(name: "Loud")
        let index = try XCTUnwrap(jams.parties.firstIndex { $0.id == jam.id })
        let first = PartyQueueEntry(id: UUID(), title: "One", artist: "A", queuedBy: "Sam", queuedBySenderID: "s", localQueuedAt: 1)
        let second = PartyQueueEntry(id: UUID(), title: "Two", artist: "A", queuedBy: "Kim", queuedBySenderID: "k", localQueuedAt: 2)
        jams.parties[index].playedHistory = [first]
        jams.parties[index].nowPlayingEntry = second
        jams.leaveParty(id: jam.id)

        let past = try XCTUnwrap(jams.pastJams.first { $0.id == jam.id })
        XCTAssertEqual(past.playedHistory.map(\.title), ["Two", "One"])
        XCTAssertNil(past.linkKey)
        XCTAssertNil(jams.activeJamSession)
        jams.deletePastJam(jam.id)
        XCTAssertNil(jams.parties.first { $0.id == jam.id })
    }

    func testJamSongsStayOutOfTheAppsHistory() {
        let media = MediaManager.shared
        let before = media.listeningHistory.count
        media.externalQueueNextHandler = { _ in true }
        media.isPlayingJam = true
        media.recordListeningHistory(title: "Jam only \(UUID())", artist: "Somebody")
        XCTAssertEqual(media.listeningHistory.count, before)
        media.externalQueueNextHandler = nil
        XCTAssertFalse(media.isPlayingJam)
    }
}

/// A small web server that answers late and slowly, like a song from the internet.
private final class SlowServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.slow-server")
    private var delay: TimeInterval
    private let bytesPerSecond: Double

    init(delay: TimeInterval, bytesPerSecond: Double) throws {
        self.delay = delay
        self.bytesPerSecond = bytesPerSecond
        listener = try NWListener(using: .tcp)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] in self?.serve($0) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
    }

    func stop() { listener.cancel() }
    func answers(after delay: TimeInterval) { queue.sync { self.delay = delay } }

    func url(_ name: String, size: Int) -> URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/\(name)/\(size)/song.m4a")! }

    /// The same 251 bytes over and over, so a gap or a doubled piece shows. The start looks like a music file.
    static func bytes(_ range: Range<Int>) -> Data {
        let from = range.lowerBound / 251 * 251
        var data = Data()
        while from + data.count < range.upperBound { data.append(pattern) }
        data = data.subdata(in: range.lowerBound - from..<range.upperBound - from)
        if range.lowerBound == 0 { data.replaceSubrange(0..<12, with: [0, 0, 0, 0x20] + Array("ftypM4A ".utf8)) }
        return data
    }
    private static let pattern = Data((0..<251).map { UInt8($0) })

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [self] data, _, _, _ in
            guard let text = data.map({ String(decoding: $0, as: UTF8.self) }),
                  let size = text.components(separatedBy: "/").dropFirst(2).first.flatMap(Int.init) else { return connection.cancel() }
            let asked = text.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("range:") }
                .flatMap { LocalMediaCacheProxy.parseByteRange($0.dropFirst(6).trimmingCharacters(in: .whitespaces), totalLength: Int64(size)) }
            let start = Int(asked?.start ?? 0), end = Int(asked?.end ?? Int64(size - 1))
            var header = "HTTP/1.1 \(asked == nil ? "200 OK" : "206 Partial Content")\r\nContent-Type: audio/mp4\r\nContent-Length: \(end - start + 1)\r\n"
            if asked != nil { header += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
            queue.asyncAfter(deadline: .now() + delay) {
                connection.send(content: Data((header + "Connection: close\r\n\r\n").utf8), completion: .idempotent)
                self.send(from: start, to: end, on: connection)
            }
        }
    }

    private func send(from start: Int, to end: Int, on connection: NWConnection) {
        guard start <= end else {
            return connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        }
        let next = min(end + 1, start + 25_000)
        connection.send(content: Self.bytes(start..<next), completion: .contentProcessed { [self] error in
            guard error == nil else { return connection.cancel() }
            queue.asyncAfter(deadline: .now() + Double(next - start) / bytesPerSecond) { self.send(from: next, to: end, on: connection) }
        })
    }
}
