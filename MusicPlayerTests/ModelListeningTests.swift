import Foundation
import XCTest
@testable import MusicPlayer

/// Only what the lyrics model heard becomes a song's lyrics. Apple's dictation, the backup while the app is in the
/// background, once left "money & sex" with a few wrong words for good.
final class ModelListeningTests: XCTestCase {

    private func lyrics(
        _ label: String, title: String = "money & sex", heardByModel: Bool? = nil, dots: Bool = false
    ) -> ResolvedTrackLyrics {
        ResolvedTrackLyrics(
            cacheKey: "k", trackTitle: title, artistName: "Destroy Lonely", isTimeSynced: true,
            sourceLabel: label, attributionText: nil, syncedOffsetSeconds: 0,
            alignmentVersion: SyncedLyricsService.currentAlignmentVersion, heardByModel: heardByModel,
            lines: [SyncedLyricLine(startTime: 250, endTime: 252, text: dots ? "" : "because he", words: [], isInstrumentalBreak: dots)]
        )
    }

    private func needsListen(_ lyrics: ResolvedTrackLyrics, modelCanListen: Bool = true) -> Bool {
        SyncedLyricsService.needsModelUpgradeRecheck(lyrics, modelCanListen: modelCanListen)
    }

    func testWhoListened() {
        XCTAssertEqual(SongAudioListener.listener(modelListened: true, modelOnPhone: true, inBackground: true), .model)
        XCTAssertEqual(SongAudioListener.listener(modelListened: false, modelOnPhone: true, inBackground: true), .waitingForModel)
        XCTAssertEqual(SongAudioListener.listener(modelListened: false, modelOnPhone: true, inBackground: false), .backup)
        XCTAssertEqual(SongAudioListener.listener(modelListened: false, modelOnPhone: false, inBackground: true), .backup,
                       "Without the model on the phone there is nothing to wait for")
    }

    func testLyricsWrittenWithoutTheModelAreListenedToOnceMore() {
        XCTAssertTrue(needsListen(lyrics("Vocal Adlibs & Instrumental")))
        XCTAssertTrue(needsListen(lyrics("Full-Song Lyrics")))
        XCTAssertTrue(needsListen(lyrics("Full-Song Lyrics", heardByModel: false)))
        XCTAssertTrue(needsListen(lyrics("Instrumental", dots: true)))

        XCTAssertFalse(needsListen(lyrics("Vocal Adlibs & Instrumental", heardByModel: true)), "Only once")
        XCTAssertFalse(needsListen(lyrics("Instrumental", heardByModel: true, dots: true)))
        XCTAssertFalse(needsListen(lyrics("Vocal Adlibs & Instrumental"), modelCanListen: false))
    }

    func testOtherLyricsAreNotListenedToAgain() {
        XCTAssertFalse(needsListen(lyrics("Synced Lyrics")), "Lyrics found online")
        XCTAssertFalse(needsListen(lyrics("Custom Lyrics")), "The user's own lyrics")
        XCTAssertFalse(needsListen(lyrics("Instrumental", title: "money & sex (Instrumental)", dots: true)))
    }

    func testWhoListenedIsSavedWithTheLyrics() throws {
        let saved = try JSONEncoder().encode(lyrics("Full-Song Lyrics", heardByModel: true))
        XCTAssertEqual(try JSONDecoder().decode(ResolvedTrackLyrics.self, from: saved).heardByModel, true)

        // Lyrics saved by older versions of the app don't say.
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        old["heardByModel"] = nil
        let data = try JSONSerialization.data(withJSONObject: old)
        XCTAssertNil(try JSONDecoder().decode(ResolvedTrackLyrics.self, from: data).heardByModel)
    }

    @MainActor
    func testBackupWordsAreNotSavedWhileTheModelCanListenLater() async throws {
        let service = SyncedLyricsService.shared
        let before = service.currentLyrics
        defer { service.currentLyrics = before }
        let name = "model_listening_\(UUID().uuidString)"
        let item = MediaItem(id: UUID(), name: name, fileName: "\(name).m4a", relativePath: "\(name).m4a")
        let key = service.cacheKey(for: item)
        var shown = lyrics("Synced Lyrics")
        shown = ResolvedTrackLyrics(
            cacheKey: key, trackTitle: name, artistName: "", isTimeSynced: true, sourceLabel: "Before",
            attributionText: nil, syncedOffsetSeconds: 0, lines: shown.lines
        )
        service.currentLyrics = shown
        let words = ["because", "he", "got", "a", "little"].enumerated().map {
            HeardWord(token: $0.element, time: 250 + Double($0.offset) * 0.4)
        }

        let savedWhileWaiting = await service.fetchAndAlignDuringImport(
            item: item, title: name, artist: "", duration: 271, heard: words,
            prefetchedCandidates: [], listenedBy: .waitingForModel
        )
        XCTAssertFalse(savedWhileWaiting)
        XCTAssertEqual(service.currentLyrics?.sourceLabel, "Before")
        XCTAssertTrue(service.waitingForModelKeys.contains(key))

        let savedFromModel = await service.fetchAndAlignDuringImport(
            item: item, title: name, artist: "", duration: 271, heard: words,
            prefetchedCandidates: [], listenedBy: .model
        )
        XCTAssertTrue(savedFromModel)
        XCTAssertEqual(service.currentLyrics?.sourceLabel, "Vocal Adlibs & Instrumental")
        XCTAssertEqual(service.currentLyrics?.heardByModel, true)
    }
}
