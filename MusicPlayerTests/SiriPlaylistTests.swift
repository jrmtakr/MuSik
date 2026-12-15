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
}
