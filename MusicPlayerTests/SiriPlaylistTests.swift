import XCTest
@testable import MusicPlayer

/// "Hey Siri, play <playlist> in MuseJRM": Siri hands us loosely heard names.
final class SiriPlaylistTests: XCTestCase {
    private let playlists = [
        PlaylistEntity(id: UUID(), name: "Gym Mix 💪"),
        PlaylistEntity(id: UUID(), name: "Chill Vibes"),
        PlaylistEntity(id: UUID(), name: "Kanye Classics"),
        PlaylistEntity(id: UUID(), name: "Gym")
    ]

    func testExactNameWinsOverLongerNames() {
        XCTAssertEqual(PlaylistEntityQuery.bestMatches(for: "gym", in: playlists).map(\.name), ["Gym"])
    }

    func testEmojiAndCaseAreIgnored() {
        XCTAssertEqual(PlaylistEntityQuery.bestMatches(for: "gym mix", in: playlists).map(\.name), ["Gym Mix 💪"])
    }

    func testPartialNameFindsPlaylist() {
        XCTAssertEqual(PlaylistEntityQuery.bestMatches(for: "chill", in: playlists).map(\.name), ["Chill Vibes"])
        XCTAssertEqual(PlaylistEntityQuery.bestMatches(for: "kanye", in: playlists).map(\.name), ["Kanye Classics"])
    }

    func testUnknownNameFindsNothing() {
        XCTAssertTrue(PlaylistEntityQuery.bestMatches(for: "road trip", in: playlists).isEmpty)
        XCTAssertTrue(PlaylistEntityQuery.bestMatches(for: "   ", in: playlists).isEmpty)
    }

    func testVoiceRecognitionSettingDefaultsOn() {
        let key = "musicplayer.lyrics.analysisEnabled"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertTrue(AppSettings.isLyricAnalysisEnabled)
        UserDefaults.standard.set(false, forKey: key)
        XCTAssertFalse(AppSettings.isLyricAnalysisEnabled)
    }

    func testSongEntityBestMatchesTitleAndArtist() {
        let songs = [
            SongEntity(id: "warmth.m4a", title: "Warmth", artist: "C418"),
            SongEntity(id: "trouble_fo.m4a", title: "Trouble", artist: "Frank Ocean"),
            SongEntity(id: "trouble_cp.m4a", title: "Trouble", artist: "Coldplay"),
            SongEntity(id: "showtime.m4a", title: "Showtime", artist: "Ye")
        ]
        XCTAssertEqual(SongEntityQuery.bestMatches(for: "warmth", in: songs).map(\.id), ["warmth.m4a"])
        XCTAssertEqual(SongEntityQuery.bestMatches(for: "c418", in: songs).map(\.id), ["warmth.m4a"])
        XCTAssertEqual(SongEntityQuery.bestMatches(for: "show", in: songs).map(\.id), ["showtime.m4a"])
        XCTAssertEqual(SongEntityQuery.bestMatches(for: "Trouble by Frank Ocean", in: songs).map(\.id), ["trouble_fo.m4a"])
        XCTAssertEqual(SongEntityQuery.bestMatches(for: "Trouble by Coldplay", in: songs).map(\.id), ["trouble_cp.m4a"])
        XCTAssertTrue(SongEntityQuery.bestMatches(for: "Flashing Lights by Kanye West", in: songs).isEmpty)

        let parsed = SongEntityQuery.parseSpokenQuery("Flashing Lights by Kanye West")
        XCTAssertEqual(parsed.title, "Flashing Lights")
        XCTAssertEqual(parsed.artist, "Kanye West")

        let fallback = SongEntityQuery.onlineFallbackEntity(for: "Flashing Lights by Kanye West")
        XCTAssertEqual(fallback?.id, "__search__/Flashing Lights by Kanye West")
        XCTAssertEqual(fallback?.title, "Flashing Lights")
        XCTAssertEqual(fallback?.artist, "Kanye West")
    }

    func testThreeSegmentSoundtrackTitlesKeepSongNameNotAlbum() {
        // Real YouTube #1 for "Moog City C418 official audio"
        let moogFan = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "C418 - Moog City - Minecraft Volume Alpha",
            rawAuthor: "SMORT"
        )
        XCTAssertEqual(moogFan.title, "Moog City")
        XCTAssertEqual(moogFan.artist, "C418")

        // Real YouTube #2 (C418 official upload)
        let moogOfficial = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "Minecraft Volume Alpha - 6 - Moog City",
            rawAuthor: "C418"
        )
        XCTAssertEqual(moogOfficial.title, "Moog City")
        XCTAssertEqual(moogOfficial.artist, "C418")

        let warmth = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "C418 - Warmth - Minecraft Volume Beta",
            rawAuthor: "SMORT"
        )
        XCTAssertEqual(warmth.title, "Warmth")
        XCTAssertEqual(warmth.artist, "C418")

        let leadingTrackNum = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "06 - C418 - Moog City",
            rawAuthor: "SMORT"
        )
        XCTAssertEqual(leadingTrackNum.title, "Moog City")
        XCTAssertEqual(leadingTrackNum.artist, "C418")

        // Existing "Artist - Album - Title" format must stay intact
        let racionais = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "Racionais - Sobrevivendo no Inferno - Diário de um Detento",
            rawAuthor: "Racionais TV"
        )
        XCTAssertEqual(racionais.title, "Diário de um Detento")
        XCTAssertEqual(racionais.artist, "Racionais MC's")
    }

    func testSiriRankSearchHitsPrefersExactSongOverSequelAmbientAndExtended() {
        let hits: [PlaySongIntent.YouTubeSearchHit] = [
            (videoID: "seq2", title: "Moog City 2", artist: "C418", durationSeconds: 180),
            (videoID: "amb", title: "moog city (ambient)", artist: "exhibit", durationSeconds: 150),
            (videoID: "ext", title: "Moog City Extended Version", artist: "C418", durationSeconds: 3702),
            (videoID: "exact", title: "Moog City", artist: "C418", durationSeconds: 160)
        ]
        let ranked = PlaySongIntent.rankSearchHits(hits, parsedTitle: "Moog City", parsedArtist: "C418")
        XCTAssertEqual(ranked.first?.videoID, "exact")
    }
}

// MARK: - A song asked for through Siri that isn't saved yet

@MainActor
final class SiriStartTests: XCTestCase {
    private let hit: PlaySongIntent.YouTubeSearchHit = (
        videoID: "saintpablo1", title: "Saint Pablo", artist: "Kanye West", durationSeconds: 373
    )

    override func tearDown() async throws {
        MediaManager.shared.stop()
    }

    func testSiriDoesNotSayPlayingBeforeTheSongIsHeard() async {
        let hit = hit
        let answer = await PlaySongIntent.execute(
            query: "Saint Pablo by Kanye West Siri Test",
            siriTimeBudgetSeconds: 1.0,
            searchTracks: { _, _ in [hit] },
            playDiscoverItem: { _ in true } // The stream was handed over, but no sound came.
        )
        XCTAssertFalse(answer.hasPrefix("Playing"), answer)
        XCTAssertTrue(answer.contains("loading"), answer)
    }

    func testASongFoundAfterSirisAnswerStillStarts() async {
        let hit = hit
        let started = expectation(description: "The song starts after Siri answered")
        let before = Date()
        let answer = await PlaySongIntent.execute(
            query: "Saint Pablo by Kanye West Siri Test",
            siriTimeBudgetSeconds: 0.5,
            searchTracks: { _, _ in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                return [hit]
            },
            playDiscoverItem: { _ in
                started.fulfill()
                return true
            }
        )
        XCTAssertLessThan(Date().timeIntervalSince(before), 1.4, "Siri must get its answer on time")
        XCTAssertTrue(answer.hasPrefix("Still finding"), answer)
        await fulfillment(of: [started], timeout: 5)
    }

    func testANewSiriRequestReplacesTheOneStillSearching() async {
        let hit = hit
        let stale = expectation(description: "The first song never starts")
        stale.isInverted = true
        _ = await SiriPlaybackStarter.shared.run {
            await PlaySongIntent.execute(
                query: "First Song Siri Test",
                siriTimeBudgetSeconds: 0.3,
                searchTracks: { _, _ in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    return [hit]
                },
                playDiscoverItem: { _ in
                    stale.fulfill()
                    return true
                }
            )
        }
        await SiriPlaybackStarter.shared.run {}
        await fulfillment(of: [stale], timeout: 1.5)
    }

    func testSiriLooksEverywhereWhenYouTubeHasNoPlayableUpload() async {
        let hit = hit
        var askedFor: [String] = []
        let answer = await PlaySongIntent.execute(
            query: "Saint Pablo Siri Test by Kanye West",
            searchTracks: { _, _ in [hit] },
            playDiscoverItem: { _ in false },
            playFromAnywhere: { title, artist in
                askedFor = [title, artist]
                return "\(title) by \(artist)"
            }
        )
        XCTAssertEqual(askedFor, ["Saint Pablo Siri Test", "Kanye West"])
        XCTAssertEqual(answer, "Playing Saint Pablo Siri Test by Kanye West.")
    }

    func testSiriTriesAgainWhenTheSignalDrops() async {
        let hit = hit
        let started = expectation(description: "The second search finds it")
        var searches = 0
        let answer = await PlaySongIntent.execute(
            query: "Saint Pablo by Kanye West Siri Test",
            siriTimeBudgetSeconds: 0.5,
            retryPauses: [1],
            searchTracks: { _, _ in
                searches += 1
                return searches <= 2 ? [] : [hit] // Both wordings of the first search come back empty.
            },
            playDiscoverItem: { _ in
                started.fulfill()
                return true
            },
            playFromAnywhere: { _, _ in nil }
        )
        XCTAssertFalse(answer.contains("Couldn't"), answer)
        await fulfillment(of: [started], timeout: 5)
    }

    func testASavedSongPlaysWhenTheRequestedOneCannotBeReached() async throws {
        let manager = MediaManager.shared
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("siri_backup.wav")
        try ImportKeepAlive.silentWAV(seconds: 20).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let saved = try XCTUnwrap(manager.importTemporaryFile(from: file, preferredFileName: "Siri Backup.wav"))
        defer { manager.stop(); manager.delete(saved) }

        let answer = await PlaySongIntent.execute(
            query: "Zzyzx Unreachable Siri Test",
            siriTimeBudgetSeconds: 0.5,
            retryPauses: [],
            searchTracks: { _, _ in [] },
            playDiscoverItem: { _ in false },
            playFromAnywhere: { _, _ in nil }
        )
        XCTAssertFalse(answer.contains("Couldn't"), answer)
        let deadline = Date().addingTimeInterval(12)
        while !manager.isPlaying, Date() < deadline {
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTAssertTrue(manager.isPlaying, "There must be music, even without the song asked for")
    }

    func testSiriNeverStartsAnOldSongOrOneTheUserPaused() {
        func should(started: Bool, playing: Bool, paused: Bool, searching: Bool = false) -> Bool {
            SiriPlaybackStarter.shouldBePlaying(
                startedASong: started, wasPlayingAlready: playing, userDidPause: paused, isStillSearching: searching
            )
        }
        XCTAssertTrue(should(started: true, playing: false, paused: false))
        XCTAssertFalse(should(started: false, playing: false, paused: false), "Nothing found: a song left from before stays quiet")
        XCTAssertFalse(should(started: true, playing: true, paused: true), "A pause always wins")
        XCTAssertFalse(should(started: false, playing: true, paused: false, searching: true))
    }

    func testMovingMeansTheClockAdvances() {
        XCTAssertTrue(SiriPlaybackStarter.isMoving(from: 1.0, to: 1.15))
        XCTAssertFalse(SiriPlaybackStarter.isMoving(from: 1.0, to: 1.0))
        XCTAssertFalse(SiriPlaybackStarter.isMoving(from: nil, to: 1.0))
        XCTAssertFalse(SiriPlaybackStarter.isMoving(from: 1.0, to: nil))
    }
}
