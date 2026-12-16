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
