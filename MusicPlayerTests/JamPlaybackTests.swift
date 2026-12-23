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
        media.externalQueueNextHandler = { true }
        media.isPlayingJam = true
        media.recordListeningHistory(title: "Jam only \(UUID())", artist: "Somebody")
        XCTAssertEqual(media.listeningHistory.count, before)
        media.externalQueueNextHandler = nil
        XCTAssertFalse(media.isPlayingJam)
    }
}
