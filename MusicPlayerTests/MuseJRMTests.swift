import AVFoundation
import CoreML
import KSPlayer
import Network
import UIKit
import XCTest
@testable import MusicPlayer

final class MuseJRMTests: XCTestCase {

    // MARK: - Multilingual & Punctuated Title Parsing

    func testParseTrackHintsJapaneseKoreanSpanishEnglish() {
        let yoasobi = ArtistDatabase.parseTrackHints(
            rawTitle: "YOASOBI「アイドル」 Official Music Video",
            rawArtistTag: "Ayase / YOASOBI"
        )
        XCTAssertEqual(yoasobi.songTitle, "アイドル")
        XCTAssertEqual(yoasobi.artistHint, "YOASOBI")

        let ado = ArtistDatabase.parseTrackHints(
            rawTitle: "【Ado】うっせぇわ",
            rawArtistTag: "Ado"
        )
        XCTAssertEqual(ado.songTitle, "うっせぇわ")
        XCTAssertEqual(ado.artistHint, "Ado")

        let newJeans = ArtistDatabase.parseTrackHints(
            rawTitle: "NewJeans (뉴진스) 'Super Shy' Official MV",
            rawArtistTag: "HYBE LABELS"
        )
        XCTAssertEqual(newJeans.songTitle, "Super Shy")
        XCTAssertEqual(newJeans.artistHint, "NewJeans")

        let badBunny = ArtistDatabase.parseTrackHints(
            rawTitle: "Bad Bunny - Tití Me Preguntó (Video Oficial) | Un Verano Sin Ti",
            rawArtistTag: "Bad Bunny"
        )
        XCTAssertEqual(badBunny.songTitle, "Tití Me Preguntó")
        XCTAssertEqual(badBunny.artistHint, "Bad Bunny")
        XCTAssertEqual(badBunny.albumHint, "Un Verano Sin Ti")

        let nujabes = ArtistDatabase.parseTrackHints(
            rawTitle: "Nujabes - Luv(sic) feat.Shing02 [Official Audio]",
            rawArtistTag: "Nujabes"
        )
        XCTAssertEqual(nujabes.songTitle, "Luv(sic)")
        XCTAssertEqual(nujabes.artistHint, "Nujabes")
    }

    // MARK: - Artist Compatibility & Derivative Act Guards

    func testArtistCompatibilityAndDerivativeRejection() {
        XCTAssertTrue(SyncedLyricsService.areArtistsCompatible(target: "Coda - Topic", candidate: "Coda"))
        XCTAssertFalse(SyncedLyricsService.areArtistsCompatible(target: "Coda", candidate: "Coda Piano Trio"))
        XCTAssertFalse(SyncedLyricsService.areArtistsCompatible(target: "Ado", candidate: "Ado (Lullaby Version)"))
        XCTAssertFalse(SyncedLyricsService.areArtistsCompatible(target: "Datfootdive", candidate: "Justin Bieber"))
        XCTAssertTrue(SyncedLyricsService.areArtistsCompatible(target: "BTS (방탄소년단)", candidate: "방탄소년단(BTS)"))
        XCTAssertTrue(SyncedLyricsService.areArtistsCompatible(target: "KAROL G, Shakira", candidate: "KAROL G"))
        XCTAssertTrue(SyncedLyricsService.areArtistsCompatible(target: "Nujabes", candidate: "Nujabes feat. Shing02"))
    }

    // MARK: - LRC Bilingual Deduplication & SongIdentificationService Helpers

    func testBilingualLRCDeduplicationAndTitlePreservation() {
        let lrc = """
        [00:10.00] 唯一無二じゃなくちゃイヤイヤ
        [00:10.00] Yuiitsumu ni janakucha iya iya
        [00:13.50] それこそ本物のアイ
        [00:13.50] Sorekoso honmono no ai
        """
        let parsed = SyncedLyricsService.parseLRCOrPlain(text: lrc, duration: 25.0)
        XCTAssertTrue(parsed.isSynced)
        let lyricLines = parsed.lines.filter { !$0.isInstrumentalBreak }
        XCTAssertEqual(lyricLines.count, 2)
        XCTAssertEqual(lyricLines[0].text, "唯一無二じゃなくちゃイヤイヤ")
        XCTAssertEqual(lyricLines[0].endTime, 13.50, accuracy: 0.05)
        XCTAssertEqual(lyricLines[1].text, "それこそ本物のアイ")

        XCTAssertEqual(SongIdentificationService.stripVersionNoise("Luv(sic)", keepVersionTags: false), "Luv(sic)")
        XCTAssertEqual(SongIdentificationService.similarity("BLOODY STREAM", "Bloody Stream"), 1.0, accuracy: 0.001)
    }

    // MARK: - Real Swift Audio Vocal-Curve Alignment (AVAssetReader + vDSP)

    func testAudioAlignmentRecoversLateLRCOnSynthesizedVocalFixture() async throws {
        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("musejrm_sync_fixture_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }

        // Generate 22s stereo 44.1 kHz audio: quiet backing rumble + strong harmonic center-panned vocal bursts at 4..7.5s and 12..15.5s.
        let sr = 44100.0
        let totalDur = 22.0
        let frameCount = AVAudioFrameCount(sr * totalDur)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            XCTFail("Failed to allocate PCM buffer")
            return
        }
        buffer.frameLength = frameCount
        let chL = buffer.floatChannelData![0]
        let chR = buffer.floatChannelData![1]

        for i in 0..<Int(frameCount) {
            let t = Double(i) / sr
            let base = Float(0.08 * sin(2.0 * .pi * 95.0 * t))
            let inVocal1 = (t >= 4.0 && t <= 7.5)
            let inVocal2 = (t >= 12.0 && t <= 15.5)
            var vocal: Float = 0
            if inVocal1 || inVocal2 {
                vocal = Float(
                    0.30 * sin(2.0 * .pi * 380.0 * t)
                    + 0.24 * sin(2.0 * .pi * 760.0 * t)
                    + 0.18 * sin(2.0 * .pi * 1140.0 * t)
                    + 0.14 * sin(2.0 * .pi * 1520.0 * t)
                    + 0.10 * sin(2.0 * .pi * 2280.0 * t)
                )
            }
            chL[i] = base + vocal
            chR[i] = base + vocal
        }
        let pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sr,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        do {
            let audioFile = try AVAudioFile(forWriting: wavURL, settings: pcmSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try audioFile.write(from: buffer)
        }

        let curve = await SongAudioListener.extractVocalCurve(for: wavURL)
        XCTAssertNotNil(curve)

        // Feed intentionally +1.3s late LRC lines (`5.3s` and `13.3s`) and verify autoAlign pulls them onto `4.0s` / `12.0s`.
        let lateLyrics = ResolvedTrackLyrics(
            cacheKey: "test-fixture",
            trackTitle: "Fixture Song",
            artistName: "Fixture Artist",
            isTimeSynced: true,
            sourceLabel: "Synced Lyrics",
            attributionText: "Test Fixture",
            syncedOffsetSeconds: 0,
            expectedDurationSeconds: totalDur,
            lines: [
                SyncedLyricLine(startTime: 5.3, endTime: 8.8, text: "First vocal phrase here", words: [], isInstrumentalBreak: false),
                SyncedLyricLine(startTime: 13.3, endTime: 16.8, text: "Second vocal phrase here", words: [], isInstrumentalBreak: false)
            ]
        )

        // Timing is never guessed from loudness: lyrics for another cut, before the models have listened, keep
        // their published timing so they follow and can be tapped (they used to be pulled onto the loud parts,
        // which put lines early or late). The models replace it once they've listened.
        let aligned = await SongAudioListener.autoAlign(lyrics: lateLyrics, heard: nil, fileURL: wavURL, precomputedCurve: curve)
        XCTAssertTrue(aligned.isTimeSynced, "Lyrics follow the song right away")
        XCTAssertEqual(aligned.lines.filter { !$0.isInstrumentalBreak }.map(\.text), lateLyrics.lines.map(\.text), "Every line still shows")
        XCTAssertEqual(aligned.lines.filter { !$0.isInstrumentalBreak }.map(\.startTime), [5.3, 13.3], "Published timing, not moved by guesses")

        // Lyrics with no timing at all stay plain until the models have listened.
        let plain = ResolvedTrackLyrics(
            cacheKey: "test-fixture-plain", trackTitle: "Fixture Song", artistName: "Fixture Artist", isTimeSynced: false,
            sourceLabel: "Lyrics", attributionText: nil, syncedOffsetSeconds: 0, lines: lateLyrics.lines
        )
        let untimed = await SongAudioListener.autoAlign(lyrics: plain, heard: nil, fileURL: wavURL, precomputedCurve: curve)
        XCTAssertFalse(untimed.isTimeSynced)
        XCTAssertTrue((untimed.attributionText ?? "").contains(SongAudioListener.untimedNote))
    }

    // MARK: - Duration-Matched LRC Keeps Original Timing (Coda "Crazy my Beat" regression)

    func testDurationMatchedLRCDetection() {
        let lrclib = Self.makeSyncedLyrics(
            starts: [31.65, 35.40, 39.15, 46.29, 53.27, 58.38],
            expectedDuration: 270.0,
            sourceLabel: "Synced Lyrics",
            attribution: "Time-synced via LRCLIB"
        )
        // Same master as the 269.6s file: trusted.
        XCTAssertTrue(SongAudioListener.isDurationMatchedSyncedLyrics(lrclib, audioDuration: 269.6))
        // Music video with a 20s skit: must still be free to section-align.
        XCTAssertFalse(SongAudioListener.isDurationMatchedSyncedLyrics(lrclib, audioDuration: 290.0))
        // Lyrics we already warped are never treated as trusted originals.
        let warped = Self.makeSyncedLyrics(
            starts: [32.80, 35.55, 39.95, 46.71, 53.67, 59.48],
            expectedDuration: 269.6,
            sourceLabel: "Synced Lyrics · auto-aligned",
            attribution: "Time-synced via LRCLIB · section-DTW (-4.0s..+5.0s)"
        )
        XCTAssertFalse(SongAudioListener.isDurationMatchedSyncedLyrics(warped, audioDuration: 269.6))
        XCTAssertFalse(SongAudioListener.isDurationMatchedSyncedLyrics(lrclib, audioDuration: nil))
    }

    func testDurationMatchedLRCIsNotRewarpedOnSynthesizedFixture() async throws {
        let bursts: [(Double, Double)] = [(4.0, 7.5), (12.0, 15.5), (22.0, 25.5), (30.0, 33.5)]
        let wavURL = try Self.writeVocalFixture(duration: 40.0, vocalBursts: bursts)
        defer { try? FileManager.default.removeItem(at: wavURL) }
        let curve = await SongAudioListener.extractVocalCurve(for: wavURL)
        XCTAssertNotNil(curve)

        let original = Self.makeSyncedLyrics(
            starts: bursts.map { $0.0 },
            lineLength: 3.4,
            expectedDuration: 40.2,
            sourceLabel: "Synced Lyrics",
            attribution: "Time-synced via LRCLIB"
        )
        let aligned = await SongAudioListener.autoAlign(lyrics: original, heard: nil, fileURL: wavURL, precomputedCurve: curve)
        XCTAssertFalse((aligned.attributionText ?? "").contains("section-DTW"), "Duration-matched lyrics must not be section-warped")
        XCTAssertTrue((aligned.attributionText ?? "").contains(SongAudioListener.durationLockedNote))
        for (orig, got) in zip(original.lines, aligned.lines.filter { !$0.isInstrumentalBreak && !$0.isSpokenDialogue }) {
            XCTAssertEqual(got.text, orig.text)
            XCTAssertLessThan(abs(got.startTime - orig.startTime), 0.5, "\(orig.text) moved from \(orig.startTime) to \(got.startTime)")
        }

        // Different cut (expected 60s vs 40s audio) keeps the normal re-alignment path.
        let otherCut = Self.makeSyncedLyrics(
            starts: bursts.map { $0.0 },
            lineLength: 3.4,
            expectedDuration: 60.0,
            sourceLabel: "Synced Lyrics",
            attribution: "Time-synced via LRCLIB"
        )
        let otherAligned = await SongAudioListener.autoAlign(lyrics: otherCut, heard: nil, fileURL: wavURL, precomputedCurve: curve)
        XCTAssertFalse((otherAligned.attributionText ?? "").contains(SongAudioListener.durationLockedNote))
    }

    // MARK: - Vocal Adlib Tracks Must Not Be Cached As Dots (datfootdive "stay" regression)

    func testDotsOnlyCacheIsRebuiltForVocalTracks() {
        let dots = ResolvedTrackLyrics(
            cacheKey: "stay",
            trackTitle: "stay",
            artistName: "Datfootdive",
            isTimeSynced: true,
            sourceLabel: "Instrumental",
            attributionText: "Instrumental / beat timeline",
            syncedOffsetSeconds: 0,
            expectedDurationSeconds: 180,
            lines: [
                SyncedLyricLine(startTime: 0.5, endTime: 16.1, text: "", words: [], isInstrumentalBreak: true),
                SyncedLyricLine(startTime: 16.5, endTime: 32.1, text: "", words: [], isInstrumentalBreak: true)
            ]
        )
        XCTAssertTrue(SyncedLyricsService.isDotsOnlyLyrics(dots))
        XCTAssertTrue(SyncedLyricsService.cachedLyricsNeedFreshCandidates(dots, title: "stay"))
        XCTAssertFalse(SyncedLyricsService.cachedLyricsNeedFreshCandidates(dots, title: "stay (Instrumental)"))

        let warped = Self.makeSyncedLyrics(
            starts: [32.80, 35.55, 39.95, 46.71],
            expectedDuration: 269.6,
            sourceLabel: "Synced Lyrics · auto-aligned",
            attribution: "Time-synced via LRCLIB · section-DTW (-4.0s..+5.0s)"
        )
        XCTAssertTrue(SyncedLyricsService.cachedLyricsNeedFreshCandidates(warped, title: "Crazy my Beat"))
        XCTAssertFalse(SyncedLyricsService.isDotsOnlyLyrics(warped))
    }

    func testSparseAdlibsBecomeSyncedTextLinesNotDots() {
        let heard = [
            HeardWord(token: "yeah", time: 12.0, endTime: 12.4),
            HeardWord(token: "stay", time: 12.5, endTime: 13.0),
            HeardWord(token: "with", time: 13.1, endTime: 13.3),
            HeardWord(token: "me", time: 13.35, endTime: 13.8),
            HeardWord(token: "stay", time: 41.0, endTime: 41.6)
        ]
        let built = SongAudioListener.buildSyncedLyricsFromHeard(
            heard,
            trackTitle: "stay",
            artistName: "Datfootdive",
            cacheKey: "stay",
            duration: 120
        )
        XCTAssertNotNil(built)
        guard let built else { return }
        XCTAssertEqual(built.sourceLabel, "Vocal Adlibs & Instrumental")
        XCTAssertFalse(SyncedLyricsService.isDotsOnlyLyrics(built))
        let textLines = built.lines.filter { !$0.isInstrumentalBreak }
        XCTAssertEqual(textLines.first?.text, "yeah stay with me")
        XCTAssertEqual(textLines.first?.startTime ?? -1, 12.0, accuracy: 0.01)
        XCTAssertTrue(built.lines.contains { $0.isInstrumentalBreak }, "Long gaps between adlibs keep instrumental dots")
    }

    func testVocalCurveDetectionAndStayRejectionReasons() async throws {
        XCTAssertFalse(SongAudioListener.curveIndicatesVocals(nil))
        let wavURL = try Self.writeVocalFixture(duration: 24.0, vocalBursts: [(2.0, 10.0), (13.0, 22.0)])
        defer { try? FileManager.default.removeItem(at: wavURL) }
        let curve = await SongAudioListener.extractVocalCurve(for: wavURL)
        XCTAssertTrue(SongAudioListener.curveIndicatesVocals(curve), "Mostly-vocal fixture must not be treated as instrumental")

        // The four LRCLIB hits for datfootdive "stay" were all other songs; diagnostics must say why.
        let wrong = [
            Self.makeSyncedLyrics(starts: [1, 2, 3, 4], expectedDuration: 273, sourceLabel: "Synced Lyrics", attribution: nil, title: "Stay", artist: "Stay Design - Topic"),
            Self.makeSyncedLyrics(starts: [1, 2, 3, 4], expectedDuration: 239, sourceLabel: "Synced Lyrics", attribution: nil, title: "Stay - Rihanna", artist: "Stay - Rihanna"),
            Self.makeSyncedLyrics(starts: [1, 2, 3, 4], expectedDuration: 136, sourceLabel: "Synced Lyrics", attribution: nil, title: "Stay Homa", artist: "Stay Homas")
        ]
        let reasons = SyncedLyricsService.rejectionReasons(for: wrong, targetArtist: "datfootdive - Topic")
        XCTAssertEqual(reasons.count, 3)
        XCTAssertTrue(reasons.allSatisfy { $0.contains("artist mismatch") }, "\(reasons)")
    }

    // MARK: - Browser Page-Title File Names ("crazy my beat - Google Search")

    func testBrowserPageTitleSuffixIsNotParsedAsArtist() {
        XCTAssertEqual(ArtistDatabase.stripBrowserPageTitleSuffix("crazy my beat - Google Search"), "crazy my beat")
        XCTAssertEqual(ArtistDatabase.stripBrowserPageTitleSuffix("Luv(sic) - Google Search - Google Chrome"), "Luv(sic)")
        XCTAssertEqual(ArtistDatabase.stripBrowserPageTitleSuffix("Song - Artist - YouTube"), "Song - Artist")
        // Real song titles that happen to be browser-ish words stay untouched.
        XCTAssertEqual(ArtistDatabase.stripBrowserPageTitleSuffix("Sara Bareilles - Brave"), "Sara Bareilles - Brave")
        XCTAssertEqual(ArtistDatabase.stripBrowserPageTitleSuffix("stay"), "stay")

        let parsed = ArtistDatabase.parseTrackHints(
            rawTitle: "crazy my beat - Google Search",
            rawArtistTag: nil,
            fileName: "crazy my beat - Google Search.mp4"
        )
        XCTAssertEqual(parsed.songTitle.lowercased(), "crazy my beat")
        XCTAssertNotEqual(parsed.artistHint?.lowercased(), "google search")
        XCTAssertFalse(parsed.allArtists.contains { $0.lowercased().contains("google") })
    }

    // MARK: - Round 1: Sync Accuracy Score, Speech Hints, Scorable Lyrics

    func testSyncAccuracyReportMeasuresLateAndEarlyLyrics() {
        // Lyrics displayed at 10/20/30/40s; the voice is actually heard 0.3s later on every line.
        let lyrics = ResolvedTrackLyrics(
            cacheKey: "acc-en",
            trackTitle: "Fixture",
            artistName: "Fixture Artist",
            isTimeSynced: true,
            sourceLabel: "Synced Lyrics",
            attributionText: "Time-synced via LRCLIB",
            syncedOffsetSeconds: 0,
            expectedDurationSeconds: 60,
            lines: [
                SyncedLyricLine(startTime: 10, endTime: 13, text: "Hello darkness my old friend", words: [], isInstrumentalBreak: false),
                SyncedLyricLine(startTime: 20, endTime: 23, text: "Running through the city lights", words: [], isInstrumentalBreak: false),
                SyncedLyricLine(startTime: 30, endTime: 33, text: "Nobody knows the trouble", words: [], isInstrumentalBreak: false),
                SyncedLyricLine(startTime: 40, endTime: 43, text: "Something wonderful tonight", words: [], isInstrumentalBreak: false)
            ]
        )
        func words(_ text: String, at t: Double) -> [HeardWord] {
            text.split(separator: " ").enumerated().map { idx, w in
                HeardWord(token: SongAudioListener.normalizeToken(String(w)), rawText: String(w), time: t + Double(idx) * 0.4, endTime: t + Double(idx) * 0.4 + 0.35)
            }
        }
        let heard = words("hello darkness my old friend", at: 10.3) + words("running through the city lights", at: 20.3)
            + words("nobody knows the trouble", at: 30.3) + words("something wonderful tonight", at: 40.3)
        let report = SongAudioListener.syncAccuracyReport(lyrics: lyrics, heard: heard)
        XCTAssertEqual(report.matchedLines, 4)
        XCTAssertEqual(report.totalLines, 4)
        XCTAssertEqual(report.medianOffsetSeconds ?? 99, 0.3, accuracy: 0.02)
        XCTAssertEqual(report.p90AbsOffsetSeconds ?? 99, 0.3, accuracy: 0.02)

        // A user timing offset shifts where lines are displayed, and the score follows it.
        var shifted = lyrics
        shifted.syncedOffsetSeconds = -0.3
        XCTAssertEqual(SongAudioListener.syncAccuracyReport(lyrics: shifted, heard: heard).medianOffsetSeconds ?? 99, 0.0, accuracy: 0.02)

        // Nothing heard: no score, but the line count is still reported.
        let empty = SongAudioListener.syncAccuracyReport(lyrics: lyrics, heard: [])
        XCTAssertEqual(empty.matchedLines, 0)
        XCTAssertNil(empty.medianOffsetSeconds)
    }

    func testSyncAccuracyReportWorksForJapaneseLines() {
        // Coda "Crazy my Beat": LRCLIB has 31.65s/35.40s/39.15s; the old aligner displayed them at 32.80s/35.55s/39.95s.
        let warped = ResolvedTrackLyrics(
            cacheKey: "acc-ja",
            trackTitle: "Crazy my Beat",
            artistName: "Coda",
            isTimeSynced: true,
            sourceLabel: "Synced Lyrics",
            attributionText: "Time-synced via LRCLIB",
            syncedOffsetSeconds: 0,
            expectedDurationSeconds: 269.6,
            lines: [
                SyncedLyricLine(startTime: 32.80, endTime: 35.49, text: "たまんねーぜッ", words: [], isInstrumentalBreak: false),
                SyncedLyricLine(startTime: 35.55, endTime: 39.16, text: "なんか知んねーうちに", words: [], isInstrumentalBreak: false),
                SyncedLyricLine(startTime: 39.95, endTime: 45.99, text: "悪夢は始まってんだ dangerous yeah", words: [], isInstrumentalBreak: false)
            ]
        )
        let heard = [
            HeardWord(token: "たまんねーぜ", rawText: "たまんねーぜ", time: 31.65, endTime: 33.0),
            HeardWord(token: "なんか知んねーうちに", rawText: "なんか知んねーうちに", time: 35.40, endTime: 37.0),
            HeardWord(token: "悪夢は始まってんだ", rawText: "悪夢は始まってんだ", time: 39.15, endTime: 41.0)
        ]
        let report = SongAudioListener.syncAccuracyReport(lyrics: warped, heard: heard)
        XCTAssertEqual(report.matchedLines, 3)
        XCTAssertEqual(report.medianOffsetSeconds ?? 99, -0.80, accuracy: 0.02, "Negative = lyrics shown late")
        XCTAssertEqual(report.p90AbsOffsetSeconds ?? 99, 1.15, accuracy: 0.02)
    }

    func testSpeechHintsUseTitleAndArtistOnly() {
        XCTAssertEqual(SongAudioListener.whisperLanguageHint(title: "うっせぇわ", artist: "Ado"), "ja")
        XCTAssertEqual(SongAudioListener.whisperLanguageHint(title: "Super Shy", artist: "뉴진스"), "ko")
        XCTAssertNil(SongAudioListener.whisperLanguageHint(title: "Crazy my Beat", artist: "Coda"))
        XCTAssertNil(SongAudioListener.whisperLanguageHint(title: "月亮代表我的心", artist: nil), "Han-only text stays on auto-detect")

        XCTAssertEqual(LyricHint.header(title: "stay", artist: "datfootdive - Topic"), "datfootdive - stay.")
        XCTAssertEqual(LyricHint.header(title: "Lemon (Official Video)", artist: "Kenshi Yonezu"), "Kenshi Yonezu - Lemon.")
        XCTAssertNil(LyricHint.header(title: "Lemon", artist: "Unknown Artist"), "The model never saw a hint without an artist")
        XCTAssertNil(LyricHint.header(title: nil, artist: "Coda"))
    }

    func testLyricHintMatchesTrainingFormat() {
        let lines = [
            LyricHint.Line(text: "too old", time: 5), LyricHint.Line(text: "first", time: 40),
            LyricHint.Line(text: " second ", time: 45), LyricHint.Line(text: "third", time: 50),
            LyricHint.Line(text: "inside the window", time: 60)
        ]
        XCTAssertEqual(LyricHint.previousLines(lines, before: 58), ["second", "third"])
        XCTAssertEqual(LyricHint.previousLines(lines, before: 0), [])
        XCTAssertEqual(LyricHint.text(header: "Artist - Title.", previous: ["second", "third"]), " Artist - Title. second third")
        XCTAssertEqual(LyricHint.trimmed(Array(0..<200)), Array(80..<200), "The end of the hint is kept, not the start")
    }

    func testModelKeyOnlyGoesToOwnRepository() {
        XCTAssertTrue(ModelCatalog.needsKey(URL(string: "https://huggingface.co/\(ModelCatalog.repoID)/resolve/main/current.json")!))
        XCTAssertTrue(ModelCatalog.needsKey(URL(string: "https://huggingface.co/api/models/\(ModelCatalog.repoID)/tree/main/x")!))
        XCTAssertFalse(ModelCatalog.needsKey(URL(string: "https://huggingface.co/argmaxinc/whisperkit-coreml/resolve/main/a/b")!))
        XCTAssertFalse(ModelCatalog.needsKey(URL(string: "https://example.com/\(ModelCatalog.repoID)/resolve/main/current.json")!))
    }

    func testAdLibsAreSplitFromTheMainLine() {
        let line = "Money on my mind (money) every single day"
        XCTAssertEqual(AdLibs.pieces(line).map(\.isAdLib), [false, true, false])
        XCTAssertEqual(AdLibs.pieces(line).map(\.text).joined(), line)
        XCTAssertEqual(AdLibs.pieces("(Yeah, yeah)").map(\.isAdLib), [true])
        XCTAssertEqual(AdLibs.pieces("an open ( bracket").map(\.isAdLib), [false])
        XCTAssertEqual(AdLibs.pieces("no ad-libs").map(\.text), ["no ad-libs"])
        let words = ["Mine", "(let's", "go)", "now"].map {
            LyricWordTiming(text: $0, startTime: 0, endTime: 1, hasTrailingSpace: true)
        }
        XCTAssertEqual(AdLibs.flags(words), [false, true, true, false])
    }

    func testModelCheckAudioFormat() {
        let wav = ModelCheck.wav([0, 1, -1])
        XCTAssertEqual(wav.count, 50)
        XCTAssertEqual(Array(wav.suffix(6)), [0, 0, 0xFF, 0x7F, 0x01, 0x80])
        XCTAssertTrue(ModelCheck.isEnglish("I was walking down the road and thinking about you all night long"))
        XCTAssertFalse(ModelCheck.isEnglish("Estoy caminando por la calle y pensando en ti toda la noche"))
    }

    func testModelCatalogParsing() {
        let good = #"{"lyrics":{"variant":"musejrm-lyrics-v59","hints":true},"aligner":{"version":"musejrm-aligner-v56","package":"musejrm-aligner-v56/a.mlpackage","files":[{"path":"Data/com.apple.CoreML/weights/weight.bin","bytes":10}]}}"#
        XCTAssertEqual(ModelCatalog.parse(Data(good.utf8))?.lyrics?.variant, "musejrm-lyrics-v59")
        XCTAssertNil(ModelCatalog.parse(Data(good.replacingOccurrences(of: "musejrm-aligner-v56/a", with: "../a").utf8)))
        XCTAssertNil(ModelCatalog.parse(Data("not json".utf8)))
        XCTAssertEqual(SpeechModelBackgroundDownloader.repoID(forVariant: "musejrm-lyrics-v59"), ModelCatalog.repoID)
        XCTAssertEqual(SpeechModelBackgroundDownloader.repoID(forVariant: "openai_whisper-base"), "argmaxinc/whisperkit-coreml")
    }

    func testOnlyPublishedTimingIsScoredForAccuracy() {
        let published = Self.makeSyncedLyrics(starts: [1, 5, 9, 13], expectedDuration: 30, sourceLabel: "Synced Lyrics", attribution: "Time-synced via LRCLIB")
        XCTAssertTrue(SyncedLyricsService.isScorableSyncedLyrics(published))
        let transcribed = Self.makeSyncedLyrics(starts: [1, 5, 9, 13], expectedDuration: 30, sourceLabel: "Vocal Adlibs & Instrumental", attribution: nil)
        XCTAssertFalse(SyncedLyricsService.isScorableSyncedLyrics(transcribed), "Lines built from the transcript would trivially score 0s")
        let fullSong = Self.makeSyncedLyrics(starts: [1, 5, 9, 13], expectedDuration: 30, sourceLabel: "Full-Song Lyrics", attribution: nil)
        XCTAssertFalse(SyncedLyricsService.isScorableSyncedLyrics(fullSong))
    }

    func testDiagnosticsExportIncludesSyncScoreAndPlaybackBackend() throws {
        let testPath = "__xctest__/round1_track.mp4"
        SyncDiagnosticsService.shared.updateTrack(relativePath: testPath, fileName: "round1_track.mp4") { diag in
            diag.syncMatchedLines = "31/35"
            diag.syncMedianOffsetSeconds = -0.12
            diag.syncP90OffsetSeconds = 0.4
            diag.syncScoreSource = "playback check"
            diag.playbackBackend = "AVPlayer (player compensates latency)"
            diag.latencyCompensationSeconds = 0
        }
        XCTAssertEqual(SyncDiagnosticsService.shared.entry(for: testPath)?.syncMatchedLines, "31/35")
        let url = try XCTUnwrap(SyncDiagnosticsService.shared.exportDiagnosticsFileURL())
        defer { try? FileManager.default.removeItem(at: url) }
        let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let entry = (obj?["tracks"] as? [[String: Any]])?.first(where: { ($0["relativePath"] as? String) == testPath })
        XCTAssertEqual(entry?["syncMatchedLines"] as? String, "31/35")
        XCTAssertEqual(entry?["syncMedianOffsetSeconds"] as? Double ?? 99, -0.12, accuracy: 0.001)
        XCTAssertEqual(entry?["playbackBackend"] as? String, "AVPlayer (player compensates latency)")
    }

    // MARK: - USB Log Capture Line

    func testDiagnosticsLogLineSummarizesDecisionsCompactly() {
        var entry = SyncDiagnosticsService.TrackEntry(
            relativePath: "Crazy my Beat.mp4",
            updatedAtISO: "2026-11-28T21:00:00Z",
            fileName: "Crazy my Beat.mp4"
        )
        entry.finalTitle = "Crazy my Beat"
        entry.finalArtist = "CODA"
        entry.finalSource = "YouTube Music info + Deezer"
        entry.selectedLyricsSource = "Synced Lyrics"
        entry.selectedLyricsTitle = "Crazy my Beat"
        entry.lineCount = 35
        entry.syncMatchedLines = "31/35"
        entry.syncMedianOffsetSeconds = -0.12
        entry.syncP90OffsetSeconds = 0.4
        entry.syncScoreSource = "playback check"
        entry.alignmentNote = "Time-synced via LRCLIB · original timing kept"
        entry.playbackBackend = "AVPlayer (player compensates latency)"
        entry.audioOutputRoute = "BluetoothA2DPOutput(AirPods)"
        entry.outputLatencySeconds = 0.18
        entry.latencyCompensationSeconds = 0
        let line = SyncDiagnosticsService.logSummary(for: entry)
        XCTAssertTrue(line.hasPrefix("MJRM file=Crazy my Beat.mp4"))
        XCTAssertTrue(line.contains("id=Crazy my Beat — CODA"))
        XCTAssertTrue(line.contains("sync=31/35 med=-0.12 p90=0.40"))
        XCTAssertTrue(line.contains("original timing kept"))
        XCTAssertTrue(line.contains("lat=0.18"))

        entry.alignmentNote = String(repeating: "x", count: 2000)
        XCTAssertLessThanOrEqual(SyncDiagnosticsService.logSummary(for: entry).count, 901, "Must stay under the unified-log line limit")
    }

    // MARK: - Wi-Fi Debug Log Buffer

    func testDebugLogBufferReturnsOnlyNewLinesSinceLastPoll() {
        let buffer = DebugLogBuffer.shared
        let start = buffer.lines(since: Int.max).lastSeq
        buffer.append("MJRM test line one")
        buffer.append("MJRM test line two")
        let first = buffer.lines(since: start)
        // The host app may log its own lines concurrently, so only count this test's lines.
        func ours(_ text: String) -> [Substring] { text.split(separator: "\n").filter { $0.contains("MJRM test line") } }
        XCTAssertGreaterThanOrEqual(first.lastSeq, start + 2)
        XCTAssertEqual(ours(first.text).count, 2)
        XCTAssertTrue(ours(first.text).first?.hasSuffix("MJRM test line one") ?? false)

        buffer.append("MJRM test line three")
        let second = buffer.lines(since: first.lastSeq)
        XCTAssertEqual(ours(second.text).count, 1, "Lines already polled must not repeat")
        XCTAssertTrue(ours(second.text).first?.hasSuffix("MJRM test line three") ?? false)
        XCTAssertTrue(ours(buffer.lines(since: second.lastSeq).text).isEmpty)
    }

    func testDiagnosticsUpdatesAppearInDebugLog() {
        let start = DebugLogBuffer.shared.lines(since: Int.max).lastSeq
        SyncDiagnosticsService.shared.updateTrack(relativePath: "__xctest__/debuglog.mp4", fileName: "debuglog.mp4") { diag in
            diag.lyricsFallback = "Instrumental"
        }
        let new = DebugLogBuffer.shared.lines(since: start).text
        XCTAssertTrue(new.contains("MJRM file=debuglog.mp4"))
        XCTAssertTrue(new.contains("fallback=Instrumental"))
    }

    // MARK: - Speech Model Junk Filter (datfootdive "stay" screen recording regression)

    func testTranscriptJunkFromStayRecordingIsDropped() {
        func w(_ text: String, _ t: Double) -> HeardWord {
            HeardWord(token: SongAudioListener.normalizeToken(text), rawText: text, time: t, endTime: t + 0.4)
        }
        let heard = [
            w("[Music]", 2.36),
            w("[music]", 21.9),
            w("hhhhhhhhhhhhhhhhhhhhhhhyhhhhhhhhh", 30.0),
            w("ɛʰ", 34.0), w("h", 34.4), w("t", 34.8), w("hhhhhhyhhhhhhhhhhhh,", 35.0), w("hh", 35.6),
            w("వారినికికికికికికికికికికికికికనికనికనికనిక", 58.34),
            w("yeah", 40.0), w("stay", 40.5), w("with", 40.9), w("me", 41.2),
            w("(upbeat", 50.0), w("music)", 50.4),
            w("(yeah)", 52.0),
            w("[Music]", 88.44),
            w("stay", 88.9)
        ]
        let kept = SongAudioListener.filterTranscriptJunk(heard, title: "stay", artist: "datfootdive - Topic", audioDuration: 71.6)
        XCTAssertEqual(kept.map { $0.rawText }, ["yeah", "stay", "with", "me", "(yeah)"])
    }

    func testJunkFilterKeepsRealLyricsAndMatchingScripts() {
        XCTAssertFalse(SongAudioListener.isJunkTranscriptToken("I", context: "stay"))
        XCTAssertFalse(SongAudioListener.isJunkTranscriptToken("ooh", context: "stay"))
        XCTAssertFalse(SongAudioListener.isJunkTranscriptToken("yeahhh", context: "stay"))
        XCTAssertFalse(SongAudioListener.isJunkTranscriptToken("たまんねーぜッ", context: "Crazy my Beat Coda"))
        XCTAssertFalse(SongAudioListener.isJunkTranscriptToken("사랑해", context: "Super Shy NewJeans"))
        XCTAssertFalse(SongAudioListener.isJunkTranscriptToken("2", context: "stay"))
        // A Telugu word is fine when the song itself is Telugu.
        XCTAssertFalse(SongAudioListener.isJunkTranscriptToken("ప్రేమ", context: "ప్రేమ పాట"))
        XCTAssertTrue(SongAudioListener.isJunkTranscriptToken("ప్రేమ", context: "stay datfootdive"))
        XCTAssertTrue(SongAudioListener.isJunkTranscriptToken("lalalalalala", context: "stay"))
        XCTAssertTrue(SongAudioListener.isJunkTranscriptToken("...", context: "stay"))
    }

    func testCachedJunkTranscriptLyricsAreRebuilt() {
        let junk = ResolvedTrackLyrics(
            cacheKey: "stay",
            trackTitle: "stay",
            artistName: "Datfootdive",
            isTimeSynced: true,
            sourceLabel: "Vocal Adlibs & Instrumental",
            attributionText: "Synced vocal phrases & instrumental breaks",
            syncedOffsetSeconds: 0,
            expectedDurationSeconds: 72,
            lines: [
                SyncedLyricLine(startTime: 2.36, endTime: 2.81, text: "[Music]", words: [], isInstrumentalBreak: false),
                SyncedLyricLine(startTime: 5, endTime: 20, text: "", words: [], isInstrumentalBreak: true),
                SyncedLyricLine(startTime: 58.34, endTime: 58.79, text: "వారినికికికికికికికిక", words: [], isInstrumentalBreak: false)
            ]
        )
        XCTAssertTrue(SongAudioListener.lyricsContainTranscriptJunk(junk))
        XCTAssertTrue(SyncedLyricsService.cachedLyricsNeedFreshCandidates(junk, title: "stay"))

        let clean = ResolvedTrackLyrics(
            cacheKey: "stay2",
            trackTitle: "stay",
            artistName: "Datfootdive",
            isTimeSynced: true,
            sourceLabel: "Vocal Adlibs & Instrumental",
            attributionText: nil,
            syncedOffsetSeconds: 0,
            expectedDurationSeconds: 72,
            lines: [SyncedLyricLine(startTime: 40, endTime: 41.6, text: "yeah stay with me", words: [], isInstrumentalBreak: false)]
        )
        XCTAssertFalse(SongAudioListener.lyricsContainTranscriptJunk(clean))

        let published = Self.makeSyncedLyrics(starts: [1, 5], expectedDuration: 72, sourceLabel: "LRCLIB", attribution: nil)
        XCTAssertFalse(SongAudioListener.lyricsContainTranscriptJunk(published), "Downloaded lyrics are never treated as junk")
    }

    // MARK: - Parallel Listening Slices

    func testTranscriptionSlicesCoverWholeSongWithSingleOwnership() {
        let sr = 16000
        XCTAssertEqual(WhisperTranscriptionEngine.transcriptionSlices(totalSamples: 25 * sr, sampleRate: sr).count, 1)
        let slices = WhisperTranscriptionEngine.transcriptionSlices(totalSamples: 71 * sr + 8000, sampleRate: sr)
        XCTAssertEqual(slices.count, 3)
        XCTAssertEqual(slices.first?.start, 0)
        XCTAssertEqual(slices.last?.end, 71 * sr + 8000, "Every sample is listened to; nothing is skipped")
        for (a, b) in zip(slices, slices.dropFirst()) {
            XCTAssertLessThan(b.start, a.end, "Neighbouring slices overlap")
            XCTAssertEqual(a.keepEnd, b.keepStart, accuracy: 0.0001, "Each moment belongs to exactly one slice")
        }
        XCTAssertEqual(slices.first?.keepStart, 0)
    }

    // MARK: - Freeze Tracing & Background Scoring

    func testHangLineFormat() {
        XCTAssertEqual(MainThreadHangWatchdog.hangLine(seconds: 2.345, song: "Hot (feat. Gunna) - Young Thug.webm", ongoing: false),
                       "MJRM hang seconds=2.3 song=Hot (feat. Gunna) - Young Thug.webm")
        XCTAssertTrue(MainThreadHangWatchdog.hangLine(seconds: 6, song: "-", ongoing: true).hasPrefix("MJRM hang ongoing"))
    }

    func testTimeWhileAppIsPausedIsNotAFreeze() {
        let resumedAt = Date()
        // A ping sent before iOS paused the app and answered after it resumed is not a freeze.
        XCTAssertFalse(MainThreadHangWatchdog.countsAsFreeze(sentAt: resumedAt.addingTimeInterval(-24.5), delay: 24.5, ignoreBefore: resumedAt))
        // A real 3-second freeze after the app resumed is.
        XCTAssertTrue(MainThreadHangWatchdog.countsAsFreeze(sentAt: resumedAt.addingTimeInterval(1), delay: 3, ignoreBefore: resumedAt))
        XCTAssertFalse(MainThreadHangWatchdog.countsAsFreeze(sentAt: resumedAt.addingTimeInterval(1), delay: 0.3, ignoreBefore: resumedAt))
    }

    func testBackgroundCandidateScoresMatchMainThreadScores() async {
        let lyrics = Self.makeSyncedLyrics(starts: [2, 6, 10, 14, 18], expectedDuration: 30, sourceLabel: "Synced Lyrics", attribution: nil)
        let heard = (0..<30).map { i in
            HeardWord(token: "fixture", rawText: "fixture", time: Double(i), endTime: Double(i) + 0.4)
        }
        let pre = await SyncedLyricsService.precomputeCandidateScores(candidates: [lyrics, lyrics], heard: heard, vocalCurve: nil)
        XCTAssertEqual(pre.count, 2)
        let direct = SongAudioListener.versionAlignmentConfidence(heard: heard, lyrics: lyrics)
        XCTAssertEqual(pre[0].report?.globalMatchRatio, direct.globalMatchRatio)
        XCTAssertNil(pre[0].acoustic, "No vocal curve means no acoustic score")
        let offMain = await SongAudioListener.verdictOffMain(heard: heard, lyrics: lyrics)
        XCTAssertEqual(offMain, SongAudioListener.verdict(heard: heard, lyrics: lyrics))
    }

    // MARK: - Published Lyrics Are Never Replaced By Guesses (Young Thug "Hot" regression)

    func testDurationMatchedLyricsKeepEveryLineWhenVerseIsUnintelligible() async throws {
        let bursts: [(Double, Double)] = [(2, 5.5), (6, 9.5), (10, 13.5), (14, 17.5), (18, 21.5), (22, 25.5), (26, 29.5), (30, 33.5)]
        let wavURL = try Self.writeVocalFixture(duration: 40.0, vocalBursts: bursts)
        defer { try? FileManager.default.removeItem(at: wavURL) }
        let curve = await SongAudioListener.extractVocalCurve(for: wavURL)
        let original = Self.makeSyncedLyrics(
            starts: bursts.map { $0.0 },
            lineLength: 3.4,
            expectedDuration: 40.2,
            sourceLabel: "Synced Lyrics",
            attribution: "Time-synced via LRCLIB"
        )
        // What the speech model "heard" over a mumbled verse: nothing that matches the real words.
        var heard: [HeardWord] = []
        var t = 2.0
        while t < 34 {
            heard.append(HeardWord(token: "a", rawText: "A", time: t, endTime: t + 0.2))
            heard.append(HeardWord(token: "e", rawText: "(e)", time: t + 0.25, endTime: t + 0.45))
            heard.append(HeardWord(token: "cash", rawText: "cash", time: t + 0.5, endTime: t + 0.8))
            t += 1.0
        }
        let aligned = await SongAudioListener.autoAlign(lyrics: original, heard: heard, fileURL: wavURL, precomputedCurve: curve)
        let texts = aligned.lines.filter { !$0.isInstrumentalBreak }.map(\.text)
        XCTAssertEqual(texts, original.lines.map(\.text), "Real lyric lines must survive, with no heard-word lines added")
    }

    func testOldAlignedPublishedLyricsAreRebuiltOnce() {
        var old = Self.makeSyncedLyrics(starts: [1, 5, 9, 13], expectedDuration: 193, sourceLabel: "Synced Lyrics", attribution: "Time-synced via LRCLIB · original timing kept")
        old.alignmentVersion = 11
        XCTAssertTrue(SyncedLyricsService.cachedLyricsNeedFreshCandidates(old, title: "Hot"))
        old.alignmentVersion = SyncedLyricsService.currentAlignmentVersion
        XCTAssertFalse(SyncedLyricsService.cachedLyricsNeedFreshCandidates(old, title: "Hot"))
    }

    // MARK: - Smooth Lyrics Clock

    func testLyricsClockEasesSmallDriftAndSnapsOnJumps() {
        XCTAssertEqual(LyricsClock.anchor(predicted: 10.00, reported: 10.05), 10.01, accuracy: 0.0001)
        XCTAssertEqual(LyricsClock.anchor(predicted: 10.00, reported: 9.96), 9.992, accuracy: 0.0001)
        XCTAssertEqual(LyricsClock.anchor(predicted: 10.00, reported: 42.0), 42.0, "A seek is applied at once")
    }

    // MARK: - Same-Artist Wrong Song (Datfootdive "for..." / "Do You Love Me" regression)

    func testCandidateFromAnotherSongTitleIsRejected() {
        let wrong = "She Said, \"Don't Make Others Suffer for Your Personal Hatred.\""
        XCTAssertFalse(SyncedLyricsService.candidateTitleMatches(target: "for...", candidate: wrong))
        XCTAssertFalse(SyncedLyricsService.candidateTitleMatches(target: "Do You Love Me", candidate: wrong))
        XCTAssertTrue(SyncedLyricsService.candidateTitleMatches(target: "Hot (feat. Gunna)", candidate: "Hot"))
        XCTAssertTrue(SyncedLyricsService.candidateTitleMatches(target: "Photograph", candidate: "Photograph"))
        XCTAssertTrue(SyncedLyricsService.candidateTitleMatches(target: "Ikasuze! Positive Thinking", candidate: "Ikasuze! Positive Thinking"))
        XCTAssertTrue(SyncedLyricsService.candidateTitleMatches(target: "Crazy my Beat", candidate: "クレイジーマイビート"), "Different scripts are left to the audio check")
    }

    // MARK: - Wrong-Script Hallucinations (Son in the Red Hat / couldn't even look in my eyes)

    func testStrayChineseAndBrokenGlyphsDroppedOnEnglishSong() {
        func w(_ text: String, _ t: Double) -> HeardWord {
            HeardWord(token: SongAudioListener.normalizeToken(text), rawText: text, time: t, endTime: t + 0.3)
        }
        var heard = [w("[Música]", 1), w("王龍李博李博李玉", 20), w("黎", 22), w("ཀམཨོ\u{FFFD}", 24), w("(Música)", 26)]
        let english = "That girl helping me with my homework her and I were so pure".split(separator: " ")
        for (i, word) in english.enumerated() { heard.append(w(String(word), 70 + Double(i) * 0.4)) }
        let kept = SongAudioListener.filterTranscriptJunk(heard, title: "Son in the Red Hat", artist: "Jimothy", audioDuration: 400)
        XCTAssertEqual(kept.map(\.rawText), english.map(String.init))

        // A Korean song keeps its Korean words.
        let korean = [w("사랑해", 5), w("baby", 6), w("너를", 7)]
        XCTAssertEqual(SongAudioListener.filterTranscriptJunk(korean, title: "Babe", artist: "HyunA", audioDuration: 200).count, 3)
    }

    func testTitleOnlyGuessDetection() {
        XCTAssertTrue(SongIdentificationService.isTitleOnlyGuess(seedArtist: "", source: "Video title + iTunes"))
        XCTAssertFalse(SongIdentificationService.isTitleOnlyGuess(seedArtist: "Ye", source: "Video title + iTunes"))
        XCTAssertFalse(SongIdentificationService.isTitleOnlyGuess(seedArtist: "", source: "Spotify playlist + iTunes"))
    }

    // MARK: - Speech Hint Echoes On Instrumentals ("Magic of the Funk - Wings of Sunshine")

    func testTitleEchoesOnInstrumentalAreRemoved() {
        let raw = ["Wink", "of", "Sunshine", "Wings", "(Featured)", "Wings", "Wins", "of", "sunshine", "Precious",
                   "Wings", "of", "Sunshine", "Wink", "Wins", "of", "sun", "Wings"]
        let heard = raw.enumerated().map { i, t in
            HeardWord(token: SongAudioListener.normalizeToken(t), rawText: t, time: Double(i) * 0.4, endTime: Double(i) * 0.4 + 0.3)
        }
        let kept = SongAudioListener.dropPromptEchoes(heard, title: "Magic of the Funk (feat. Steve Dolfin)", artist: "Wings of Sunshine")
        XCTAssertEqual(kept.map(\.rawText), ["Precious"])
    }

    func testSongThatSingsItsTitleKeepsIt() {
        let raw = "I keep on positive thinking every day because the sky is wide and the night is long and we are alive".split(separator: " ").map(String.init)
        let heard = raw.enumerated().map { i, t in
            HeardWord(token: SongAudioListener.normalizeToken(t), rawText: t, time: Double(i) * 0.4, endTime: Double(i) * 0.4 + 0.3)
        }
        XCTAssertEqual(SongAudioListener.dropPromptEchoes(heard, title: "Ikasuze! Positive Thinking", artist: "Pearl Brothers").count, raw.count)
    }

    // MARK: - Speech Model Background Download

    func testBackgroundDownloadPlanSkipsFinishedFilesAndMapsPaths() {
        let base = URL(fileURLWithPath: "/tmp/WhisperModels", isDirectory: true)
        let listing = [
            SpeechModelBackgroundDownloader.RemoteFile(type: "directory", path: "openai_whisper-small/AudioEncoder.mlmodelc", size: nil),
            SpeechModelBackgroundDownloader.RemoteFile(type: "file", path: "openai_whisper-small/AudioEncoder.mlmodelc/weights/weight.bin", size: 1000),
            SpeechModelBackgroundDownloader.RemoteFile(type: "file", path: "openai_whisper-small/config.json", size: 20),
            SpeechModelBackgroundDownloader.RemoteFile(type: "file", path: "openai_whisper-base/config.json", size: 20)
        ]
        let folder = SpeechModelBackgroundDownloader.variantFolder(base: base, variant: "openai_whisper-small")
        let configURL = folder.appendingPathComponent("config.json")
        let plan = SpeechModelBackgroundDownloader.plan(listing: listing, variant: "openai_whisper-small", base: base) { url in
            url == configURL ? 20 : nil
        }
        XCTAssertEqual(plan.map(\.remotePath), ["openai_whisper-small/AudioEncoder.mlmodelc/weights/weight.bin"], "Finished files and other models are skipped")
        XCTAssertEqual(plan.first?.destination.path, "/tmp/WhisperModels/models/argmaxinc/whisperkit-coreml/openai_whisper-small/AudioEncoder.mlmodelc/weights/weight.bin")

        let remote = SpeechModelBackgroundDownloader.remoteURL(for: "openai_whisper-small/AudioEncoder.mlmodelc/weights/weight.bin")!
        XCTAssertEqual(remote.absoluteString, "https://huggingface.co/argmaxinc/whisperkit-coreml/resolve/main/openai_whisper-small/AudioEncoder.mlmodelc/weights/weight.bin")
        XCTAssertEqual(SpeechModelBackgroundDownloader.destination(forRemoteURL: remote, base: base), plan.first?.destination,
                       "A download finishing after a relaunch still lands in the right file")
    }

    // MARK: - Discover Queue: Same Song, Different Uploads ("Great Days" regression)

    func testOtherUploadsOfPlayingSongAreRecognized() {
        let seedArtists = DiscoverQueueService.artistNameKeys("Karen Aoki / Daisuke Hasegawa")
        let seedKeys = DiscoverQueueService.songIdentityKeys(title: "Great Days", artist: "Karen Aoki / Daisuke Hasegawa", knownArtists: seedArtists)
        XCTAssertTrue(seedKeys.contains("great days"))

        let s4m = DiscoverQueueService.songIdentityKeys(title: "Great Days - Karen Aoki [Original Lyrics]", artist: "S4M", knownArtists: seedArtists)
        let duck = DiscoverQueueService.songIdentityKeys(title: "Great Days - Karen Aoki & Daisuke Hasegawa", artist: "Glasses Duck", knownArtists: seedArtists)
        XCTAssertFalse(s4m.isDisjoint(with: seedKeys), "Another channel's upload of the playing song is a repeat")
        XCTAssertFalse(duck.isDisjoint(with: seedKeys))
        XCTAssertFalse(s4m.contains("karen aoki"), "An artist name never counts as the song")

        let v2 = DiscoverQueueService.songIdentityKeys(title: "Great Days v2 - Karen Aoki", artist: "S4M", knownArtists: seedArtists)
        XCTAssertTrue(v2.isDisjoint(with: seedKeys), "A title marked v2 is a different version and stays")
        XCTAssertEqual(DiscoverQueueService.explicitVersionTag("Great Days (Ver. 3)"), "v3")
        XCTAssertNil(DiscoverQueueService.explicitVersionTag("Great Days"))

        let other = DiscoverQueueService.songIdentityKeys(title: "Crazy Noisy Bizarre Town - THE DU", artist: "THE DU", knownArtists: seedArtists)
        XCTAssertTrue(other.isDisjoint(with: seedKeys), "Different songs stay")
        let opening = DiscoverQueueService.songIdentityKeys(title: "JoJo's Bizarre Adventure | Opening 3 Full", artist: "Crunchyroll", knownArtists: seedArtists)
        XCTAssertFalse(opening.contains { DiscoverQueueService.isGenericTitlePart($0) }, "Words like 'Opening' never identify a song")
    }

    // MARK: - File's Own Name Wins Over Unconfirmed Guesses ("frank ocean - american wedding")

    func testResultCreditedToAnotherArtistIsRejected() {
        XCTAssertTrue(SongIdentificationService.contradictsFileNamedArtist(
            fileNamedArtist: "Frank Ocean", candidateArtist: "dopuu", source: "YouTube Music info + Deezer"))
        XCTAssertFalse(SongIdentificationService.contradictsFileNamedArtist(
            fileNamedArtist: "Frank Ocean", candidateArtist: "Frank Ocean, André 3000", source: "Video title + iTunes"))
        XCTAssertTrue(SongIdentificationService.contradictsFileNamedArtist(
            fileNamedArtist: "Frank Ocean", candidateArtist: "Phantechol", source: "Shazam (acoustic match)"),
            "A re-upload matched by sound must not rename the file")
        XCTAssertTrue(SongIdentificationService.contradictsFileNamedArtist(
            fileNamedArtist: "Frank Ocean", candidateArtist: "dopuu", source: "Video title + iTunes + heard lyrics match"))
        XCTAssertFalse(SongIdentificationService.contradictsFileNamedArtist(
            fileNamedArtist: nil, candidateArtist: "Hum", source: "Video title + iTunes"))
        XCTAssertTrue(SongIdentificationService.artistsAgree("Karen Aoki", "Karen Aoki / Daisuke Hasegawa"))
    }

    func testUnclosedBracketDoesNotSwallowTheSong() {
        func w(_ text: String, _ t: Double) -> HeardWord {
            HeardWord(token: SongAudioListener.normalizeToken(text), rawText: text, time: t, endTime: t + 0.3)
        }
        var heard = [w("[Music", 1)]
        let words = "stay with me tonight hold me close never let go".split(separator: " ").map(String.init)
        for (i, word) in words.enumerated() { heard.append(w(word, 10 + Double(i) * 0.5)) }
        let kept = SongAudioListener.filterTranscriptJunk(heard, title: "test", artist: "tester", audioDuration: 60)
        XCTAssertEqual(kept.map(\.rawText), words)
    }

    // MARK: - Speech Model Always Loads (tries each chip in turn)

    func testSpeechModelTriesEveryChipAndNeverGivesUp() {
        typealias Tier = WhisperTranscriptionEngine.ChipTier
        // Neural Engine first, then the processor. The graphics chip closed the app (too much memory), so it's out.
        XCTAssertEqual(WhisperTranscriptionEngine.chipOrder(crashed: []), [Tier.neuralEngine, .processor])
        XCTAssertFalse(WhisperTranscriptionEngine.chipOrder(crashed: []).contains(.graphics))
        // A chip whose setup closed the app before is never tried again, so the app can't crash on every launch.
        XCTAssertEqual(WhisperTranscriptionEngine.chipOrder(crashed: [.neuralEngine]), [Tier.processor])
        XCTAssertEqual(WhisperTranscriptionEngine.chipOrder(crashed: [.neuralEngine, .processor]), [])
        // Cut short once (maybe the app was just closed by hand) is retried; twice means it really crashes.
        XCTAssertEqual(WhisperTranscriptionEngine.skippedChips(history: [0]), [])
        XCTAssertEqual(WhisperTranscriptionEngine.skippedChips(history: [0, 2, 0]), [.neuralEngine])
    }

    // MARK: - Word Timing Model (forced alignment)

    func testAlignerLettersWorkInAnyScript() {
        XCTAssertEqual(ForcedAligner.tokens(for: "Hello,"), [15, 3, 12, 12, 5])
        XCTAssertEqual(ForcedAligner.tokens(for: "Café"), [20, 1, 24, 3])
        XCTAssertEqual(ForcedAligner.tokens(for: "don’t"), [13, 5, 4, 25, 7])
        XCTAssertFalse(ForcedAligner.tokens(for: "こんにちは").isEmpty, "Japanese is romanized before aligning")
        XCTAssertFalse(ForcedAligner.tokens(for: "사랑").isEmpty, "Korean is romanized before aligning")
        XCTAssertTrue(ForcedAligner.tokens(for: "♪ 2").isEmpty)
    }

    func testAlignerWindowsCoverTheWholeSong() {
        XCTAssertEqual(ForcedAligner.windowStarts(sampleCount: 30 * 16_000), [0])
        XCTAssertEqual(ForcedAligner.windowStarts(sampleCount: 120 * 16_000), [0, 800_000, 1_600_000])
        // Each window gives only its middle; the frame at 57 s comes from the second window, 107 s from the third.
        let stitched = ForcedAligner.stitchEmissions(sampleCount: 120 * 16_000) { start in
            [Float](repeating: Float(start / 800_000), count: ForcedAligner.framesPerWindow * ForcedAligner.classes)
        }
        let s = try? XCTUnwrap(stitched)
        XCTAssertEqual(s?.frames, 6000)
        XCTAssertEqual(s?.values[500 * ForcedAligner.classes], 0)
        XCTAssertEqual(s?.values[2850 * ForcedAligner.classes], 1)
        XCTAssertEqual(s?.values[5350 * ForcedAligner.classes], 2)
    }

    func testAlignerFindsWhenEachLetterIsSung() throws {
        let classes = ForcedAligner.classes
        let frames = 12
        var emissions = [Float](repeating: -10, count: frames * classes)
        for t in 0..<frames { emissions[t * classes] = -0.1 }
        // "a" sung at frame 3, "i" at frame 8; silence otherwise.
        emissions[3 * classes] = -5; emissions[3 * classes + 1] = -0.05
        emissions[8 * classes] = -5; emissions[8 * classes + 2] = -0.05
        let path = try XCTUnwrap(ForcedAligner.alignTokens([1, 2], emissions: emissions, frames: frames, classes: classes))
        XCTAssertEqual(path.frames, [3, 8])
        XCTAssertGreaterThan(path.averageLogProb, -1)
        XCTAssertNil(ForcedAligner.alignTokens([1, 2, 3], emissions: emissions, frames: 2, classes: classes), "More letters than frames")
    }

    func testALineThatIsNotSungIsLeftOutInsteadOfDraggingOthers() throws {
        // Three lines of two letters: lines 1 and 3 are sung, line 2 (letters "e", "n") isn't in this version.
        let classes = ForcedAligner.classes
        let frames = 30
        var emissions = [Float](repeating: -15, count: frames * classes)
        for t in 0..<frames { emissions[t * classes] = -0.1 }
        func sing(_ t: Int, _ letter: Int) { emissions[t * classes] = -8; emissions[t * classes + letter] = -0.05 }
        sing(10, 1); sing(11, 2); sing(20, 5); sing(21, 6)
        let path = try XCTUnwrap(ForcedAligner.alignTokensSkippingLines(
            [1, 2, 3, 4, 5, 6], lineRanges: [0..<2, 2..<4, 4..<6], emissions: emissions, frames: frames, classes: classes
        ))
        XCTAssertEqual(path.frames, [10, 11, -1, -1, 20, 21])
        XCTAssertEqual(path.skippedLines, [1])
        XCTAssertGreaterThan(path.averageLogProb, -1, "Only placed letters count toward the fit")

        let lyrics = ResolvedTrackLyrics(
            cacheKey: "k", trackTitle: "t", artistName: "a", isTimeSynced: false, sourceLabel: "Lyrics",
            attributionText: nil, syncedOffsetSeconds: 0,
            lines: [SyncedLyricLine(startTime: 0, endTime: 0, text: "ai"), SyncedLyricLine(startTime: 0, endTime: 0, text: "en"),
                    SyncedLyricLine(startTime: 0, endTime: 0, text: "ou")]
        )
        let words = ForcedAligner.wordsToAlign(lyrics.lines)
        XCTAssertEqual(ForcedAligner.letterRanges(of: words), [0..<2, 2..<4, 4..<6])
        let timed = ForcedAligner.applyTimings(to: lyrics, words: words, tokenFrames: path.frames)
        XCTAssertEqual(timed.lines.map(\.text), ["ai", "ou"], "The line that isn't sung isn't shown")
        XCTAssertEqual(timed.lines[1].startTime, 0.4, accuracy: 0.001)
    }

    func testAlignedTimesReplaceLineAndWordTimes() {
        let lyrics = ResolvedTrackLyrics(
            cacheKey: "k", trackTitle: "t", artistName: "a", isTimeSynced: false, sourceLabel: "Lyrics",
            attributionText: nil, syncedOffsetSeconds: 0,
            lines: [SyncedLyricLine(startTime: 0, endTime: 0, text: "ai ai"), SyncedLyricLine(startTime: 0, endTime: 0, text: "i")]
        )
        let words = ForcedAligner.wordsToAlign(lyrics.lines)
        XCTAssertEqual(words.map(\.tokens), [[1, 2], [1, 2], [2]])
        // Letter frames: line 1 at 1.00-1.10 s and 2.00-2.10 s, line 2 at 10.00 s.
        let timed = ForcedAligner.applyTimings(to: lyrics, words: words, tokenFrames: [50, 55, 100, 105, 500])
        XCTAssertTrue(timed.isTimeSynced)
        XCTAssertEqual(timed.lines.count, 2)
        XCTAssertEqual(timed.lines[0].startTime, 1.0, accuracy: 0.001)
        XCTAssertEqual(timed.lines[0].words.map(\.startTime), [1.0, 2.0])
        XCTAssertEqual(timed.lines[0].endTime, 3.62, accuracy: 0.01, "Ends at most 1.5 s after its last word")
        XCTAssertEqual(timed.lines[1].startTime, 10.0, accuracy: 0.001)
        XCTAssertTrue(timed.lines.allSatisfy(\.hasNativeWordTimings))
    }

    // MARK: - Held Note at the End

    func testLongNoteAfterTheLastLineIsFound() throws {
        // 50 ms frames: singing until 10 s, silence, then a 4 s note from 12 s to 16 s, then a short breath at 18 s.
        var rms = [Float](repeating: 0, count: 400)
        for f in 0..<200 { rms[f] = 0.5 }
        for f in 240..<320 { rms[f] = f % 9 == 0 ? 0.01 : 0.4 }   // tiny dips don't break the note
        for f in 360..<366 { rms[f] = 0.4 }
        let note = try XCTUnwrap(SongAudioListener.heldEnding(rms: rms, frameSeconds: 0.05, after: 10))
        XCTAssertEqual(note.start, 12, accuracy: 0.06)
        XCTAssertEqual(note.end, 16, accuracy: 0.06)
        // Nothing long enough after 17 s.
        XCTAssertNil(SongAudioListener.heldEnding(rms: rms, frameSeconds: 0.05, after: 17))
        let loud = SongAudioListener.loudness(of: [3, 4, 3, 4], sampleRate: 4, frameSeconds: 0.5)
        XCTAssertEqual(loud.count, 2)
        XCTAssertEqual(loud[0], 3.5355, accuracy: 0.001)
    }

    // MARK: - Lyrics Don't Start in a Silent Intro

    func testIntroWithNoSingingIsDetected() {
        func w(_ t: Double) -> HeardWord {
            HeardWord(token: "word", rawText: "word", time: t, endTime: t + 0.3)
        }
        // Vocals start at 34 s: lines placed before that would sit in the instrumental intro.
        XCTAssertTrue(SongAudioListener.nothingSungBefore(35, heard: [34, 35, 36].map(w)))
        XCTAssertTrue(SongAudioListener.nothingSungBefore(35, heard: [12, 34, 35].map(w)), "A stray word doesn't count")
        XCTAssertFalse(SongAudioListener.nothingSungBefore(35, heard: [10, 14, 18, 22, 35].map(w)))
    }

    func testLyricsMoveOnlyWhenTheSingingAgreesOnOneDelay() {
        // American Wedding: lines about 3.3 s late throughout.
        let late = [-3.4, -3.2, -3.3, -3.5, -3.1, -3.3, -3.6, -3.2, -3.4, 9.0]
        XCTAssertEqual(SongAudioListener.consistentShift(late) ?? 0, -3.3, accuracy: 0.11)
        // Already lined up: nothing to fix.
        XCTAssertNil(SongAudioListener.consistentShift([0.1, -0.1, 0.0, 0.2, -0.2, 0.1, 0.0, -0.1]))
        // Lines disagree (some early, some late): no single shift.
        XCTAssertNil(SongAudioListener.consistentShift([-4, 3, -2, 5, -6, 1, 4, -3, 2]))
        // Too few matches to trust.
        XCTAssertNil(SongAudioListener.consistentShift([-3, -3, -3]))
    }

    func testRepeatedHookLinesDontDecideTheDelay() {
        // "Too Many Years": hook lines repeat, so a heard hook line can match the copy before it.
        func line(_ t: Double, _ text: String) -> SyncedLyricLine {
            SyncedLyricLine(startTime: t, endTime: t + 3, text: text, words: [], isInstrumentalBreak: false)
        }
        let lines = [
            line(10, "Too many years I been waiting"),
            line(17, "Too many years I been waiting"),
            line(24, "First verse line about the block"),
            line(30, "Oh yeah"),
            line(36, "Second verse line about my brother"),
            line(42, "Too many years I been waiting"),
            SyncedLyricLine(startTime: 45, endTime: 50, text: "", words: [], isInstrumentalBreak: true)
        ]
        XCTAssertEqual(SongAudioListener.linesSungOnce(lines), [2, 4], "Repeated and very short lines are left out")
    }

    func testDelayNeedsMatchesFromAcrossTheSong() {
        XCTAssertTrue(SongAudioListener.anchorsCoverSong([20, 70, 130, 200], duration: 240))
        XCTAssertFalse(SongAudioListener.anchorsCoverSong([20, 25, 30, 35, 40, 45, 50, 55], duration: 240),
                       "All matches in the first quarter (one hook) aren't enough")
        XCTAssertFalse(SongAudioListener.anchorsCoverSong([20, 200], duration: 0))
    }

    func testSongTitleCardIsNotALyric() {
        XCTAssertTrue(SongAudioListener.isTitleHeaderLine("Luvpt3 - Nujabes", artist: "Nujabes"))
        XCTAssertTrue(SongAudioListener.isTitleHeaderLine("Nujabes - Luv(sic.) pt3", artist: "Nujabes/Shing02"))
        XCTAssertFalse(SongAudioListener.isTitleHeaderLine("Breakdown, breakdown (listen)", artist: "Karen Aoki"))
        XCTAssertFalse(SongAudioListener.isTitleHeaderLine("Left - right - left", artist: "Nujabes"))
    }

    func testRadioEditWordIsReplacedWhenTheRealWordWasHeard() {
        // Espresso: the lyric sites had "My give-a-damns are on vacation", the singer says "fucks".
        let lyrics = ResolvedTrackLyrics(
            cacheKey: "espresso", trackTitle: "Espresso", artistName: "Sabrina Carpenter", isTimeSynced: true,
            sourceLabel: "Synced Lyrics", attributionText: nil, syncedOffsetSeconds: 0, tempoScale: 1,
            expectedDurationSeconds: 175, alignmentVersion: 1,
            lines: [
                SyncedLyricLine(startTime: 40, endTime: 43, text: "My give-a-damns are on vacation"),
                SyncedLyricLine(startTime: 90, endTime: 93, text: "Damn, I didn't know")
            ]
        )
        func h(_ token: String, _ t: Double) -> HeardWord { HeardWord(token: token, rawText: token, time: t, endTime: t + 0.3) }
        let heard = [h("my", 40.1), h("give", 40.4), h("a", 40.6), h("fucks", 40.8), h("are", 41.2), h("damn", 90.2)]
        let fixed = SongAudioListener.restoringExplicitWords(lyrics, heard: heard)
        XCTAssertEqual(fixed.lines[0].text, "My give-a-fucks are on vacation")
        XCTAssertEqual(fixed.lines[1].text, "Damn, I didn't know", "Left alone when the clean word is what was sung")
        XCTAssertEqual(SongAudioListener.restoringExplicitWords(lyrics, heard: nil).lines[0].text, lyrics.lines[0].text)
    }

    @MainActor
    func testLyricsThatMatchTheSingingBeatWordTimedJunk() {
        let real = [
            "Steady flow of the river runs deep", "Mountains echo every single dream", "Candles flicker in the evening breeze",
            "Painted letters on a city wall", "Silver rhythm keeps the beat alive", "Broken records spinning through the night",
            "Morning coffee with a quiet mind", "Footsteps fading down the empty street"
        ]
        func plainLine(_ i: Int) -> SyncedLyricLine {
            SyncedLyricLine(startTime: Double(10 + i * 10), endTime: Double(17 + i * 10), text: real[i])
        }
        func junkLine(_ i: Int) -> SyncedLyricLine {
            let text = i == 0 ? "Luvpt3 - Nujabes" : "Luva Luvo Luv Luv"
            let start = Double(10 + i * 10)
            return SyncedLyricLine(startTime: start, endTime: start + 2, text: text,
                                   words: [LyricWordTiming(text: text, startTime: start, endTime: start + 2)],
                                   hasNativeWordTimings: true)
        }
        func lyrics(_ label: String, _ lines: [SyncedLyricLine]) -> ResolvedTrackLyrics {
            ResolvedTrackLyrics(cacheKey: label, trackTitle: "Luv(sic.) pt3", artistName: "Nujabes", isTimeSynced: true,
                                sourceLabel: label, attributionText: nil, syncedOffsetSeconds: 0,
                                expectedDurationSeconds: 100, lines: lines)
        }
        let studio = lyrics("Word-Synced Lyrics · Studio", (0..<8).map(junkLine))
        let plain = lyrics("Synced Lyrics", (0..<8).map(plainLine))
        var heard: [HeardWord] = []
        for (i, text) in real.enumerated() {
            for (j, word) in text.split(separator: " ").enumerated() {
                let t = Double(10 + i * 10) + Double(j) * 0.8
                heard.append(HeardWord(token: SongAudioListener.normalizeToken(String(word)), rawText: String(word), time: t, endTime: t + 0.5))
            }
        }
        let picked = SyncedLyricsService.shared.selectVerifiedCandidateWithConfidence(
            from: [studio, plain], targetTitle: "Luv(sic.) pt3", targetArtist: "Nujabes", targetDuration: 100,
            heard: heard, isNonEnglish: false, englishASROnForeignTrack: false
        )
        XCTAssertEqual(picked?.lyrics.sourceLabel, "Synced Lyrics")
    }

    func testWordTimingIsDroppedWhenItIsConsistentlyOffFromWhatWasHeard() {
        // Espresso: every heard line about 4.8 s from where the word timing model put it.
        XCTAssertFalse(SongAudioListener.alignerOffsetIsAcceptable([4.7, 4.8, 4.9, 4.8, 4.6, 4.8, 5.0]))
        XCTAssertTrue(SongAudioListener.alignerOffsetIsAcceptable([0.1, -0.2, 0.0, 0.3, -0.1, 0.2]))
        XCTAssertTrue(SongAudioListener.alignerOffsetIsAcceptable([4.8, 4.8, 4.8]), "Too few lines heard to overrule it")
        XCTAssertTrue(SongAudioListener.alignerOffsetIsAcceptable([-6, 5, 0.1, 9, -3, 0.2, 7]), "Scattered matches prove nothing")
    }

    func testDiscoverQueueTreatsVersionsOfASongAsOneSong() {
        let base = DiscoverQueueService.baseSongKey(title: "Espresso", artist: "Sabrina Carpenter")
        XCTAssertEqual(base, "espresso")
        XCTAssertEqual(DiscoverQueueService.baseSongKey(title: "Espresso (Sped Up)", artist: "Sabrina Carpenter"), base)
        XCTAssertEqual(DiscoverQueueService.baseSongKey(title: "Espresso (Official Video)", artist: "Sabrina Carpenter"), base)
        XCTAssertEqual(DiscoverQueueService.baseSongKey(title: "Espresso Remix", artist: "Sabrina Carpenter"), base)
        XCTAssertNotEqual(DiscoverQueueService.baseSongKey(title: "Please Please Please", artist: "Sabrina Carpenter"), base)
    }

    func testDiscoverQueueSkipsVideosAboutASong() {
        XCTAssertTrue(DiscoverQueueService.isNotASong("Sabrina Carpenter - The Making of 'Nonsense' (Vevo Footnotes)"))
        XCTAssertTrue(DiscoverQueueService.isNotASong("Sabrina Carpenter Interview on Espresso"))
        XCTAssertFalse(DiscoverQueueService.isNotASong("Sabrina Carpenter - Nonsense (Official Video)"))
        XCTAssertEqual(DiscoverQueueService.baseSongKey(title: "Nonsense (Remix) with Coi Leray [Lyric Video] ft. Coi Leray", artist: "Sabrina Carpenter"),
                       DiscoverQueueService.baseSongKey(title: "Nonsense (Official Video)", artist: "Sabrina Carpenter"))
    }

    func testThePlayingSongIsListenedToFirst() {
        XCTAssertEqual(AnalysisGate.nextIndex(waiting: ["/a.mp4", "/b.mp4", "/c.mp4"], playing: "/c.mp4"), 2)
        XCTAssertEqual(AnalysisGate.nextIndex(waiting: ["/a.mp4", "/b.mp4"], playing: "/z.mp4"), 0)
        XCTAssertEqual(AnalysisGate.nextIndex(waiting: ["/a.mp4"], playing: nil), 0)
    }

    func testMadeUpWordsAndLoopsAreLeftOutOfTranscribedLyrics() {
        XCTAssertTrue(SongAudioListener.isMostlyRealWords("I'm feeling so much nonsense tonight"))
        XCTAssertFalse(SongAudioListener.isMostlyRealWords("Zxqvb fhqwhgads blorptastic wuxxle"))
        XCTAssertTrue(SongAudioListener.isMostlyRealWords("ナンセンス 今夜"), "Other scripts are kept")
        func h(_ token: String, _ i: Int) -> HeardWord { HeardWord(token: token, rawText: token, time: Double(i), endTime: Double(i) + 0.4) }
        let loop = ["na", "na", "na", "na", "na", "na", "na"].enumerated().map { h($1, $0) }
        XCTAssertEqual(SongAudioListener.withoutRepeatLoops(loop).count, 4)
        let phrase = (0..<5).flatMap { i in ["say", "it", "again"].enumerated().map { h($1, i * 3 + $0) } }
        XCTAssertEqual(SongAudioListener.withoutRepeatLoops(phrase).map(\.token), ["say", "it", "again", "say", "it", "again"])
    }

    func testLookedUpStreamsAreOnlyUsedWhileFresh() {
        let now = Date()
        XCTAssertTrue(DiscoverQueueService.prefetchIsFresh(now.addingTimeInterval(-60), now: now))
        XCTAssertFalse(DiscoverQueueService.prefetchIsFresh(now.addingTimeInterval(-25 * 60), now: now))
    }

    func testModelOutputWithPaddedRowsIsReadInOrder() throws {
        // Neural Engine layout: 3 frames of 28 scores, each row stored 32 values apart.
        let frames = 3, classes = 28, rowStride = 32
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: frames * rowStride)
        buffer.initialize(repeating: -99, count: frames * rowStride)
        for f in 0..<frames { for c in 0..<classes { buffer[f * rowStride + c] = Float(f * 100 + c) } }
        let array = try MLMultiArray(dataPointer: buffer, shape: [1, NSNumber(value: frames), NSNumber(value: classes)],
                                     dataType: .float32, strides: [NSNumber(value: frames * rowStride), NSNumber(value: rowStride), 1],
                                     deallocator: { $0.deallocate() })
        XCTAssertFalse(VocalSeparator.hasPackedLayout(shape: [1, 3, 28], strides: [96, 32, 1]))
        XCTAssertTrue(VocalSeparator.hasPackedLayout(shape: [1, 3, 28], strides: [84, 28, 1]))
        let values = try XCTUnwrap(VocalSeparator.readFloats(array, count: frames * classes))
        XCTAssertEqual(values[0], 0)
        XCTAssertEqual(values[27], 27)
        XCTAssertEqual(values[28], 100, "Frame 1 starts right after frame 0's 28 scores")
        XCTAssertEqual(values[2 * 28 + 5], 205)
        XCTAssertFalse(values.contains(-99), "Padding is never read")
    }

    func testFanUploadIsIdentifiedByTheWordsSungInIt() {
        // "【Persona5】Take your heart【AMV】" is Life Will Change: its name isn't the song's title.
        XCTAssertTrue(SongIdentificationService.isFanUploadTitle("【Persona5】Take your heart【AMV】"))
        XCTAssertTrue(SongIdentificationService.isFanUploadTitle("Persona 5 - Life Will Change (中英歌詞)"))
        XCTAssertFalse(SongIdentificationService.isFanUploadTitle("Sabrina Carpenter - Espresso"))
        XCTAssertFalse(SongIdentificationService.isFanUploadTitle("Made in the A.M."), "\"mad\" only counts as its own word")
        XCTAssertTrue(SongIdentificationService.heardIsClearlyEnglish(detectedLanguage: "en", wordCount: 404))
        XCTAssertFalse(SongIdentificationService.heardIsClearlyEnglish(detectedLanguage: "en", wordCount: 20))
        XCTAssertFalse(SongIdentificationService.heardIsClearlyEnglish(detectedLanguage: "ja", wordCount: 404))
    }

    func testHeardLineIsTimedFromWhereTheLineStarts() {
        // Each line ends with the word the next line starts with, as in a rap verse. Timing a match from the first
        // shared word put every line about 3.6 s early, so good word timing was thrown out (Benzi Box).
        let firsts = ["river", "candle", "mountain", "silver", "morning", "window", "garden", "thunder", "harbor"]
        let mids = ["flows", "burns", "rises", "shines", "breaks", "opens", "grows", "rolls"]
        let ends = ["slowly", "brightly", "quietly", "softly", "early", "widely", "greenly", "loudly"]
        var lines: [SyncedLyricLine] = []
        var heard: [HeardWord] = []
        for k in 0..<8 {
            let start = 10.0 + Double(k) * 6
            let words = [firsts[k], mids[k], ends[k], firsts[k + 1]]
            lines.append(SyncedLyricLine(startTime: start, endTime: start + 3.5, text: words.joined(separator: " ")))
            for (j, word) in words.enumerated() {
                let t = start + Double(j) * 0.8
                heard.append(HeardWord(token: word, rawText: word, time: t, endTime: t + 0.5))
            }
        }
        let timed = ResolvedTrackLyrics(cacheKey: "verse", trackTitle: "Verse", artistName: "Test", isTimeSynced: true,
                                        sourceLabel: "Synced Lyrics", attributionText: nil, syncedOffsetSeconds: 0,
                                        expectedDurationSeconds: 70, lines: lines)
        XCTAssertTrue(SongAudioListener.startsLine(heard: heard, at: 4, lineTokens: ["candle", "burns", "brightly", "mountain"], lineIndex: 0))
        XCTAssertFalse(SongAudioListener.startsLine(heard: heard, at: 3, lineTokens: ["candle", "burns", "brightly", "mountain"], lineIndex: 0),
                       "The end of the line before isn't where this line starts")
        XCTAssertTrue(SongAudioListener.alignerAgreesWithHeard(timed, heard: heard), "Lines placed right agree with what was heard")
    }

    func testLibraryIsOnlyAnalyzedInTheBackgroundOnACoolPhone() {
        XCTAssertTrue(SongIdentificationService.backgroundWorkAllowed(thermal: .nominal, lowPower: false))
        XCTAssertFalse(SongIdentificationService.backgroundWorkAllowed(thermal: .fair, lowPower: false), "Warm phone: wait")
        XCTAssertFalse(SongIdentificationService.backgroundWorkAllowed(thermal: .serious, lowPower: false))
        XCTAssertFalse(SongIdentificationService.backgroundWorkAllowed(thermal: .nominal, lowPower: true), "Low Power Mode: wait")
        XCTAssertGreaterThanOrEqual(SongIdentificationService.backgroundRestSeconds, 10)
    }

    func testBackgroundSaveOnCellularTakesOnlyAudio() {
        // (name, isAudio): the stream that's playing is index 1.
        let streams = [("video720", false), ("audio128", true), ("video360", false), ("audio64", true)]
        let wifi = NetworkStatus.saveOrder(streams, playing: 1, isAudio: { $0.1 }, cellular: false).map { $0.0 }
        XCTAssertEqual(wifi, ["audio128", "video720", "video360", "audio64"], "On Wi-Fi the playing stream is saved first")
        let cell = NetworkStatus.saveOrder(streams, playing: 0, isAudio: { $0.1 }, cellular: true).map { $0.0 }
        XCTAssertEqual(cell, ["audio128", "audio64"], "On cellular no video is downloaded")
        XCTAssertEqual(NetworkStatus.saveOrder(streams, playing: nil, isAudio: { $0.1 }, cellular: false).map { $0.0 },
                       ["video720", "audio128", "video360", "audio64"])
        XCTAssertGreaterThanOrEqual(NetworkStatus.cellularSaveDelaySeconds, 10)
    }

    func testTrendingKeepsOnlyRecentReleases() {
        let formatter = ISO8601DateFormatter()
        let now = formatter.date(from: "2026-11-30T12:00:00Z")!
        XCTAssertTrue(TrendingArtistsService.isRecentRelease("2026-10-03", now: now))
        XCTAssertTrue(TrendingArtistsService.isRecentRelease("2026-03-15", now: now))
        XCTAssertFalse(TrendingArtistsService.isRecentRelease("2024-04-11", now: now), "Espresso (2024) isn't new")
        XCTAssertFalse(TrendingArtistsService.isRecentRelease(nil, now: now))
        XCTAssertFalse(TrendingArtistsService.isRecentRelease("soon", now: now))
    }

    func testRepeatedSkipsWhileAStreamLoadsAreFoldedIntoOne() {
        let now = Date()
        XCTAssertFalse(MediaManager.seekShouldWait(loadingSince: nil, now: now), "Nothing loading: seek right away")
        XCTAssertTrue(MediaManager.seekShouldWait(loadingSince: now.addingTimeInterval(-0.5), now: now),
                      "A seek still loading: the new spot waits its turn")
        XCTAssertFalse(MediaManager.seekShouldWait(loadingSince: now.addingTimeInterval(-5), now: now),
                       "A seek stuck past the limit never blocks the next one")
    }

    func testWordTimingInputIsScaledLikeTheModelsTrainingAudio() {
        var samples: [Float] = (0..<1600).map { 0.01 * sin(Float($0) * 0.3) + 0.002 }
        samples.withUnsafeMutableBufferPointer { ForcedAligner.normalize($0.baseAddress!, count: $0.count) }
        let mean = samples.reduce(0, +) / Float(samples.count)
        let variance = samples.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Float(samples.count)
        XCTAssertEqual(mean, 0, accuracy: 1e-3)
        XCTAssertEqual(variance, 1, accuracy: 1e-2)
        var silence = [Float](repeating: 0, count: 100)
        silence.withUnsafeMutableBufferPointer { ForcedAligner.normalize($0.baseAddress!, count: $0.count) }
        XCTAssertEqual(silence, [Float](repeating: 0, count: 100), "Silence isn't blown up")
    }

    func testAWellFittingWordTimingIsNotOverruledByTheSpeechModel() {
        // Every heard line 4.8 s off (the speech model's own times), but the word timing fit is good: keep it.
        func line(_ t: Double, _ text: String) -> SyncedLyricLine { SyncedLyricLine(startTime: t, endTime: t + 3, text: text) }
        let texts = ["river flows slowly home", "candle burns brightly tonight", "mountain rises quietly above",
                     "silver shines softly here", "morning breaks early again", "window opens widely now"]
        let lines = texts.enumerated().map { line(10 + Double($0.offset) * 20, $0.element) }
        var heard: [HeardWord] = []
        for (k, text) in texts.enumerated() {
            for (j, w) in text.split(separator: " ").enumerated() {
                let t = 5.2 + Double(k) * 20 + Double(j) * 0.6
                heard.append(HeardWord(token: String(w), rawText: String(w), time: t, endTime: t + 0.4))
            }
        }
        let timed = ResolvedTrackLyrics(cacheKey: "k", trackTitle: "T", artistName: "A", isTimeSynced: true,
                                        sourceLabel: "Synced Lyrics", attributionText: nil, syncedOffsetSeconds: 0,
                                        expectedDurationSeconds: 140, lines: lines)
        XCTAssertFalse(SongAudioListener.alignerAgreesWithHeard(timed, heard: heard, fit: -4.6), "Weak fit: the check decides")
        XCTAssertTrue(SongAudioListener.alignerAgreesWithHeard(timed, heard: heard, fit: -2.0), "Strong fit: trusted")
    }

    // MARK: - Uncensored Lyrics

    func testMaskedWordsAreWrittenOut() {
        XCTAssertEqual(SongAudioListener.uncensored("what the f**k is this"), "what the fuck is this")
        XCTAssertEqual(SongAudioListener.uncensored("Sh*t, b!tch, f***in' n***as"), "Shit, bitch, fuckin' niggas")
        XCTAssertEqual(SongAudioListener.uncensored("F***ING LOUD"), "FUCKING LOUD")
        XCTAssertEqual(SongAudioListener.uncensored("kick a** and d*mn"), "kick ass and damn")
        // Normal punctuation and names with symbols are left alone.
        XCTAssertEqual(SongAudioListener.uncensored("Hey! A$AP and Ke$ha, damn!!"), "Hey! A$AP and Ke$ha, damn!!")
        XCTAssertEqual(SongAudioListener.uncensored("no stars here"), "no stars here")
    }

    // MARK: - One Listen Per Song

    func testWholeSongTranscriptServesShorterRequests() {
        typealias Engine = WhisperTranscriptionEngine
        let words = [3.0, 90.0, 179.0, 200.0].map {
            Engine.TranscribedWord(rawText: "w", token: "w", startTime: $0, endTime: $0 + 0.4)
        }
        let whole = Engine.TranscriptionSummary(words: words, detectedLanguage: "en", avgNoSpeechProb: 0.1, durationSeconds: 245)
        let start = Engine.trimmed(whole, to: 180)
        XCTAssertEqual(start.words.map(\.startTime), [3, 90, 179])
        XCTAssertEqual(start.durationSeconds, 180)
        XCTAssertEqual(Engine.trimmed(whole, to: 900).words.count, 4, "Asking for more than the song returns all of it")
    }

    // MARK: - Setup Progress Estimate

    func testSetupProgressGrowsButNeverClaimsDone() {
        XCTAssertEqual(SpeechModelStatus.setupProgress(elapsed: 0, expected: 400), 0)
        XCTAssertEqual(SpeechModelStatus.setupProgress(elapsed: 200, expected: 400), 0.5, accuracy: 0.001)
        let late = SpeechModelStatus.setupProgress(elapsed: 800, expected: 400)
        XCTAssertGreaterThan(late, 0.9)
        XCTAssertLessThan(late, 1.0, "Never shows done before setup really finishes")
        XCTAssertGreaterThan(SpeechModelStatus.setupProgress(elapsed: 900, expected: 400), late, "Keeps moving")
    }

    // MARK: - Keep Models After Deleting the App

    func testSavedModelCopyRoundTripsAndOnlyCopiesWhatChanged() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("keeper-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let app = root.appendingPathComponent("app", isDirectory: true)
        let picked = root.appendingPathComponent("Downloads", isDirectory: true)
        let saved = picked.appendingPathComponent(ModelKeeper.copyFolderName, isDirectory: true)
        let weights = app.appendingPathComponent("WhisperModels/models/v/AudioEncoder.mlmodelc/weights/weight.bin")
        let vocal = app.appendingPathComponent("VocalModels/UVR.mlmodelc/model.mil")
        try fm.createDirectory(at: weights.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: vocal.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 4096).write(to: weights)
        try Data("mil".utf8).write(to: vocal)

        XCTAssertEqual(ModelKeeper.mergeCopy(folders: ModelKeeper.modelFolderNames, from: app, to: saved), 2)
        // Nothing changed: nothing is copied again.
        XCTAssertEqual(ModelKeeper.mergeCopy(folders: ModelKeeper.modelFolderNames, from: app, to: saved), 0)
        // The user may pick the saved folder itself or the folder holding it.
        XCTAssertEqual(ModelKeeper.copyFolder(in: picked)?.standardizedFileURL, saved.standardizedFileURL)
        XCTAssertEqual(ModelKeeper.copyFolder(in: saved)?.standardizedFileURL, saved.standardizedFileURL)
        XCTAssertNil(ModelKeeper.copyFolder(in: app.appendingPathComponent("WhisperModels")))

        // The Files app path shown to the user.
        XCTAssertEqual(ModelKeeper.filesAppPath(for: URL(fileURLWithPath: "/private/var/mobile/Containers/Shared/AppGroup/X/File Provider Storage/Downloads")),
                       "On My iPhone › Downloads › MuseJRM Models")
        XCTAssertEqual(ModelKeeper.filesAppPath(for: URL(fileURLWithPath: "/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs")),
                       "iCloud Drive › MuseJRM Models")

        // After deleting the app (its files are gone), restoring brings everything back byte for byte.
        try fm.removeItem(at: app)
        XCTAssertEqual(ModelKeeper.mergeCopy(folders: ModelKeeper.modelFolderNames, from: saved, to: app), 2)
        XCTAssertEqual(try Data(contentsOf: weights), Data(repeating: 7, count: 4096))
        XCTAssertEqual(try Data(contentsOf: vocal), Data("mil".utf8))
    }

    // MARK: - Vocal Separation

    func testSpectrogramRoundTripIsExact() throws {
        for size in [4096, 6144] {
            let spec = try XCTUnwrap(MDXSpectrogram(nFFT: size, hop: 1024))
            var generator = SystemRandomNumberGenerator()
            let signal = (0..<(1024 * 40)).map { _ in Float.random(in: -0.5...0.5, using: &generator) }
            let s = spec.stft(signal)
            XCTAssertEqual(s.frames, 1 + signal.count / 1024)
            let back = spec.istft(re: s.re, im: s.im, frames: s.frames, length: signal.count)
            var maxError: Float = 0
            for (a, b) in zip(signal, back) { maxError = max(maxError, abs(a - b)) }
            XCTAssertLessThan(maxError, 1e-3, "STFT -> iSTFT must give the signal back (n_fft \(size))")
        }
    }

    func testSpectrogramScaleMatchesTorch() throws {
        // torch.stft (periodic Hann, unnormalized) of a unit sine exactly on bin k has magnitude n_fft / 4.
        let n = 6144
        let spec = try XCTUnwrap(MDXSpectrogram(nFFT: n, hop: 1024))
        let k = 300
        let signal = Self.sine(count: n * 4, cyclesPerSample: Double(k) / Double(n), amplitude: 1)
        let s = spec.stft(signal)
        let t = s.frames / 2
        let index = k * s.frames + t
        let magnitude: Float = hypot(s.re[index], s.im[index])
        let expected: Float = Float(n) / 4
        XCTAssertEqual(magnitude, expected, accuracy: expected * 0.02)
    }

    func testSeparationChunkingWithPassThroughModelReturnsTheMix() throws {
        let spec = try XCTUnwrap(MDXSpectrogram(nFFT: VocalSeparator.nFFT, hop: VocalSeparator.hop))
        let length = Int(VocalSeparator.sampleRate * 7.3)
        let left = Self.sine(count: length, cyclesPerSample: 220 / VocalSeparator.sampleRate, amplitude: 0.6)
        let right = Self.sine(count: length, cyclesPerSample: 330 / VocalSeparator.sampleRate, amplitude: 0.4)
        // A stand-in model that returns its input: the "vocals" are then the whole mix, so the output must equal
        // the mono mix if chunking, trimming, packing and the half-precision conversion are all right.
        let out = try XCTUnwrap(VocalSeparator.separate(left: left, right: right, predict: { $0 }, spectrogram: spec))
        XCTAssertEqual(out.count, length)
        var maxError: Float = 0
        for i in stride(from: 0, to: length, by: 97) {
            let mono: Float = 0.5 * (left[i] + right[i])
            let diff: Float = abs(out[i] - mono)
            maxError = max(maxError, diff)
        }
        XCTAssertLessThan(maxError, 0.01)
        let expectedChunks: Double = (Double(length) / Double(VocalSeparator.generatedPerChunk)).rounded(.up)
        XCTAssertEqual(VocalSeparator.chunkCount(forLength: length), Int(expectedChunks))
    }

    private static func sine(count: Int, cyclesPerSample: Double, amplitude: Double) -> [Float] {
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let phase: Double = 2 * Double.pi * cyclesPerSample * Double(i)
            out[i] = Float(amplitude * sin(phase))
        }
        return out
    }

    func testRealVocalModelRunsOnOneChunk() async throws {
        guard let model = await VocalSeparator.shared.loadedModel() else {
            throw XCTSkip("Vocal model download unavailable in this environment")
        }
        let length = VocalSeparator.generatedPerChunk
        // Music-like input (noise plus a tone). On some machines the model's half-precision math overflows; then
        // separation must give up cleanly (nil, so the song is heard unseparated) rather than return garbage.
        var generator = SystemRandomNumberGenerator()
        let tone = Self.sine(count: length, cyclesPerSample: 440 / VocalSeparator.sampleRate, amplitude: 0.2)
        let left = tone.map { $0 + Float.random(in: -0.1...0.1, using: &generator) }
        let right = tone.map { $0 + Float.random(in: -0.1...0.1, using: &generator) }
        if let out = VocalSeparator.separate(left: left, right: right, model: model) {
            XCTAssertEqual(out.count, length)
            XCTAssertTrue(out.allSatisfy { $0.isFinite }, "The model's output must be real audio")
        }
    }

    func testUnusableModelOutputIsCleanedOrRejected() throws {
        var values: [Float] = [1, .nan, -2, .infinity, 3]
        XCTAssertEqual(VocalSeparator.sanitize(&values), 2)
        XCTAssertEqual(values, [1, 0, -2, 0, 3])

        // A stand-in model that returns nothing but NaN: separation gives up instead of returning garbage.
        let spec = try XCTUnwrap(MDXSpectrogram(nFFT: VocalSeparator.nFFT, hop: VocalSeparator.hop))
        let length = VocalSeparator.generatedPerChunk
        let mix = Self.sine(count: length, cyclesPerSample: 220 / VocalSeparator.sampleRate, amplitude: 0.5)
        let broken: (MLMultiArray) -> MLMultiArray? = { input in
            guard let out = try? MLMultiArray(shape: input.shape, dataType: .float32) else { return nil }
            for i in 0..<out.count { out[i] = NSNumber(value: Float.nan) }
            return out
        }
        XCTAssertNil(VocalSeparator.separate(left: mix, right: mix, predict: broken, spectrogram: spec))
    }

    // MARK: - Fixture Helpers

    private static func makeSyncedLyrics(
        starts: [Double],
        lineLength: Double = 2.5,
        expectedDuration: Double?,
        sourceLabel: String,
        attribution: String?,
        title: String = "Fixture Song",
        artist: String = "Fixture Artist"
    ) -> ResolvedTrackLyrics {
        let lines = starts.enumerated().map { idx, start in
            SyncedLyricLine(
                startTime: start,
                endTime: start + lineLength,
                text: "Fixture vocal phrase number \(idx + 1)",
                words: [],
                isInstrumentalBreak: false
            )
        }
        return ResolvedTrackLyrics(
            cacheKey: "fixture-\(title)-\(artist)",
            trackTitle: title,
            artistName: artist,
            isTimeSynced: true,
            sourceLabel: sourceLabel,
            attributionText: attribution,
            syncedOffsetSeconds: 0,
            expectedDurationSeconds: expectedDuration,
            lines: lines
        )
    }

    /// Writes a stereo 44.1 kHz WAV: quiet 95 Hz backing rumble + strong harmonic center-panned "vocal" bursts.
    private static func writeVocalFixture(duration: Double, vocalBursts: [(Double, Double)]) throws -> URL {
        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("musejrm_fixture_\(UUID().uuidString).wav")
        let sr = 44100.0
        let frameCount = AVAudioFrameCount(sr * duration)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw NSError(domain: "MuseJRMTests", code: 1)
        }
        buffer.frameLength = frameCount
        let chL = buffer.floatChannelData![0]
        let chR = buffer.floatChannelData![1]
        for i in 0..<Int(frameCount) {
            let t = Double(i) / sr
            let base = Float(0.08 * sin(2.0 * .pi * 95.0 * t))
            var vocal: Float = 0
            if vocalBursts.contains(where: { t >= $0.0 && t <= $0.1 }) {
                vocal = Float(
                    0.30 * sin(2.0 * .pi * 380.0 * t)
                    + 0.24 * sin(2.0 * .pi * 760.0 * t)
                    + 0.18 * sin(2.0 * .pi * 1140.0 * t)
                    + 0.14 * sin(2.0 * .pi * 1520.0 * t)
                    + 0.10 * sin(2.0 * .pi * 2280.0 * t)
                )
            }
            chL[i] = base + vocal
            chR[i] = base + vocal
        }
        let pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sr,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        let audioFile = try AVAudioFile(forWriting: wavURL, settings: pcmSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try audioFile.write(from: buffer)
        return wavURL
    }

    // MARK: - SyncDiagnosticsService Ring Buffer & JSON Export

    func testSyncDiagnosticsServiceUpdateAndExport() throws {
        let testPath = "__xctest__/sample_track.mp4"
        SyncDiagnosticsService.shared.updateTrack(relativePath: testPath, fileName: "sample_track.mp4") { diag in
            diag.finalTitle = "BLOODY STREAM"
            diag.finalArtist = "Coda"
            diag.finalAlbum = "BLOODY STREAM - Single"
            diag.selectedLyricsSource = "Synced Lyrics"
            diag.alignmentVersion = SyncedLyricsService.currentAlignmentVersion
            diag.heardWordCount = 0
            diag.lyricsFallback = "Instrumental"
            diag.transcriptionRescue = "full-model listen heard 0 words"
        }
        let exportedURL = SyncDiagnosticsService.shared.exportDiagnosticsFileURL()
        XCTAssertNotNil(exportedURL)
        if let exportedURL {
            let data = try Data(contentsOf: exportedURL)
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let tracks = obj?["tracks"] as? [[String: Any]]
            let entry = tracks?.first(where: { ($0["relativePath"] as? String) == testPath })
            XCTAssertNotNil(entry)
            XCTAssertEqual(entry?["lyricsFallback"] as? String, "Instrumental")
            XCTAssertEqual(entry?["heardWordCount"] as? Int, 0)
            XCTAssertEqual(obj?["alignmentVersion"] as? Int, SyncedLyricsService.currentAlignmentVersion)
            try? FileManager.default.removeItem(at: exportedURL)
        }
    }

    // MARK: - Official audio for YouTube search

    func testOfficialAudioSettingIsOnUnlessTurnedOff() {
        let key = "musicplayer.youtube.officialAudio"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertTrue(AppSettings.prefersOfficialAudio)
        UserDefaults.standard.set(false, forKey: key)
        XCTAssertFalse(AppSettings.prefersOfficialAudio)
    }

    func testOfficialAudioPicksTheAlbumSongNotAnotherVersion() {
        typealias Hit = (videoID: String, title: String, artist: String, durationSeconds: Double?)
        let results: [Hit] = [
            ("sped", "Espresso (Sped Up)", "Sabrina Carpenter", 150),
            ("cover", "Espresso", "Acoustic Covers Band", 170),
            ("live", "Espresso (Live)", "Sabrina Carpenter", 190),
            ("album", "Espresso", "Sabrina Carpenter", 175),
        ]
        let pick = PlaylistURLImporter.bestOfficialAudio(among: results, title: "Espresso (Official Video)", artist: "Sabrina Carpenter")
        XCTAssertEqual(pick?.videoID, "album")
        XCTAssertEqual(pick?.durationSeconds, 175)

        // A remix is picked only when that's what the title asks for.
        let remix = PlaylistURLImporter.bestOfficialAudio(
            among: [("r", "Espresso (Remix)", "Sabrina Carpenter", 200)], title: "Espresso Remix", artist: "Sabrina Carpenter"
        )
        XCTAssertEqual(remix?.videoID, "r")
        XCTAssertNil(PlaylistURLImporter.bestOfficialAudio(
            among: [("r", "Espresso (Remix)", "Sabrina Carpenter", 200)], title: "Espresso", artist: "Sabrina Carpenter"
        ))

        // Features in the title and a duet credit still match the same song.
        let duet = PlaylistURLImporter.bestOfficialAudio(
            among: [("d", "Die With A Smile", "Lady Gaga & Bruno Mars", 252)], title: "Die With A Smile feat. Bruno Mars", artist: "Lady Gaga"
        )
        XCTAssertEqual(duet?.videoID, "d")
        XCTAssertNil(PlaylistURLImporter.bestOfficialAudio(
            among: [("x", "Another Song", "Lady Gaga", 200)], title: "Die With A Smile", artist: "Lady Gaga"
        ))
    }

    func testYouTubeMusicSongResultsAreRead() throws {
        let json = """
        {"contents":[{"musicResponsiveListItemRenderer":{
          "overlay":{"musicItemThumbnailOverlayRenderer":{"content":{"musicPlayButtonRenderer":{"playNavigationEndpoint":{"watchEndpoint":{"videoId":"abc123"}}}}}},
          "flexColumns":[
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Espresso"}]}}},
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Sabrina Carpenter"},{"text":" • "},{"text":"Espresso"},{"text":" • "},{"text":"2:55"}]}}}
          ]}}]}
        """
        let root = try JSONSerialization.jsonObject(with: Data(json.utf8))
        var seen = Set<String>()
        let items = PlaylistURLImporter.remixListItems(in: root, limit: 5, skipping: &seen)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.videoID, "abc123")
        XCTAssertEqual(items.first?.title, "Espresso")
        XCTAssertEqual(items.first?.artist, "Sabrina Carpenter")
        XCTAssertEqual(items.first?.durationSeconds, 175)
        XCTAssertTrue(PlaylistURLImporter.remixListItems(in: root, limit: 5, skipping: &seen).isEmpty, "Already-seen ids are skipped")
    }

    func testDiscoverRadioKeepsTheAlbumSongOverItsMusicVideo() {
        func panel(_ id: String, _ type: String) -> [String: Any] {
            ["videoId": id, "navigationEndpoint": ["watchEndpoint": ["watchEndpointMusicSupportedConfigs": [
                "watchEndpointMusicConfig": ["musicVideoType": type]]]]]
        }
        let wrapper: [String: Any] = [
            "primaryRenderer": ["playlistPanelVideoRenderer": panel("mv", "MUSIC_VIDEO_TYPE_OMV")],
            "counterpart": [["counterpartRenderer": ["playlistPanelVideoRenderer": panel("song", "MUSIC_VIDEO_TYPE_ATV")]]]
        ]
        XCTAssertEqual(DiscoverQueueService.panelChoice(fromWrapper: wrapper, prefersOfficialAudio: true)?["videoId"] as? String, "song")
        XCTAssertEqual(DiscoverQueueService.panelChoice(fromWrapper: wrapper, prefersOfficialAudio: false)?["videoId"] as? String, "mv")
        let videoOnly: [String: Any] = ["primaryRenderer": ["playlistPanelVideoRenderer": panel("mv", "MUSIC_VIDEO_TYPE_OMV")]]
        XCTAssertEqual(DiscoverQueueService.panelChoice(fromWrapper: videoOnly, prefersOfficialAudio: true)?["videoId"] as? String, "mv",
                       "A song with only a video still plays")

        func item(_ id: String, _ kind: DiscoverQueueItem.MediaKind) -> DiscoverQueueItem {
            DiscoverQueueItem(id: id, videoID: id, title: id, artist: "a", album: nil, artworkURL: nil, durationSeconds: nil,
                              durationText: nil, kind: kind, localRelativePath: nil, relationReason: "r")
        }
        let ordered = DiscoverQueueService.songsBeforeVideos([item("v1", .video), item("s1", .song), item("v2", .video), item("s2", .song)])
        XCTAssertEqual(ordered.map(\.id), ["s1", "s2", "v1", "v2"])
    }


    // MARK: - Lyric accuracy test

    func testAccuracyScorePairsLinesAndMeasuresTiming() {
        let reference = [
            SyncedLyricLine(startTime: 10, endTime: 12, text: "I can't relate to desperation"),
            SyncedLyricLine(startTime: 20, endTime: 22, text: "Give a f**k about it now"),
            SyncedLyricLine(startTime: 30, endTime: 32, text: "A line the models left out"),
            SyncedLyricLine(startTime: 40, endTime: 42, text: "That's that me espresso"),
        ]
        let timed = [
            SyncedLyricLine(startTime: 10.2, endTime: 12, text: "I can't relate to desperation"),
            SyncedLyricLine(startTime: 20.8, endTime: 22, text: "Give a fuck about it now"),
            SyncedLyricLine(startTime: 43, endTime: 45, text: "That's that me espresso"),
        ]
        let score = LyricAccuracyTest.score(reference: reference, timed: timed)
        XCTAssertEqual(score.referenceLines, 4)
        XCTAssertEqual(score.matchedLines, 3, "A masked word still pairs; the left-out line doesn't")
        XCTAssertEqual(score.withinHalfSecond, 1)
        XCTAssertEqual(score.withinOneSecond, 2)
        XCTAssertEqual(score.medianAbsoluteError ?? 0, 0.8, accuracy: 0.001)
        XCTAssertEqual(score.medianSignedError ?? 0, 0.8, accuracy: 0.001, "Lines showing late give a positive bias")
        XCTAssertEqual(score.shareWithinHalfSecond, 0.25, accuracy: 0.001)

        let none = LyricAccuracyTest.score(reference: reference, timed: [])
        XCTAssertEqual(none.matchedLines, 0)
        XCTAssertNil(none.medianAbsoluteError)
    }


    // MARK: - Lyrics keep following when the aligner struggles

    func testYouTubeSearchAsksForOfficialAudio() {
        XCTAssertEqual(SearchEngineOption.officialAudioQuery("espresso"), "espresso official audio")
        XCTAssertEqual(SearchEngineOption.officialAudioQuery("  Sabrina Carpenter Espresso "), "Sabrina Carpenter Espresso official audio")
        XCTAssertEqual(SearchEngineOption.officialAudioQuery("espresso music video"), "espresso music video", "Asked for a video")
        XCTAssertEqual(SearchEngineOption.officialAudioQuery("espresso remix"), "espresso remix")
        XCTAssertEqual(SearchEngineOption.officialAudioQuery("espresso official audio"), "espresso official audio")
        XCTAssertEqual(SearchEngineOption.officialAudioQuery(""), "")
    }

    func testHeardLinesAgreeingOnOneDelayConfirmTheTiming() {
        let onTime = [0.1, -0.2, 0.05, 0.3, 0.0, -0.1, 0.2, 0.15, -0.05, 0.1]
        XCTAssertEqual(SongAudioListener.agreedDelay(onTime) ?? 99, 0.1, accuracy: 0.11, "A delay of zero counts")
        let late = onTime.map { $0 + 3 }
        XCTAssertEqual(SongAudioListener.agreedDelay(late) ?? 99, 3.1, accuracy: 0.11)
        XCTAssertNil(SongAudioListener.agreedDelay([0, 4, -3, 7, 1, -6, 2, 9, -2, 5]), "Heard lines disagree")
        XCTAssertNil(SongAudioListener.agreedDelay([0.1, 0.2, 0.1]), "Too few lines heard")
        XCTAssertNil(SongAudioListener.agreedDelay(onTime.map { $0 + 12 }), "More than 8 s off is another cut")
    }

    func testAWeaklyHeardLineIsStillPlacedNotLeftOut() throws {
        // Line 2 is sung but hard to hear (its letters score about -5, as in a loud mix): it's placed, not skipped.
        let classes = ForcedAligner.classes
        let frames = 30
        var emissions = [Float](repeating: -15, count: frames * classes)
        for t in 0..<frames { emissions[t * classes] = -0.1 }
        func sing(_ t: Int, _ letter: Int, _ score: Float) { emissions[t * classes] = -8; emissions[t * classes + letter] = score }
        sing(5, 1, -0.05); sing(6, 2, -0.05); sing(12, 3, -5); sing(13, 4, -5); sing(20, 5, -0.05); sing(21, 6, -0.05)
        let path = try XCTUnwrap(ForcedAligner.alignTokensSkippingLines(
            [1, 2, 3, 4, 5, 6], lineRanges: [0..<2, 2..<4, 4..<6], emissions: emissions, frames: frames, classes: classes
        ))
        XCTAssertEqual(path.skippedLines, [])
        XCTAssertEqual(path.frames, [5, 6, 12, 13, 20, 21])
    }


    func testCellularSaveStartsOnceThePlayingSongHasAHeadStart() {
        XCTAssertFalse(NetworkStatus.saveMayStart(bufferedAhead: 3))
        XCTAssertTrue(NetworkStatus.saveMayStart(bufferedAhead: 25))
        XCTAssertLessThanOrEqual(NetworkStatus.cellularSaveDelaySeconds, 15, "Never waits longer than before")
    }


    func testTappingADiscoverSongKeepsTheSameQueue() {
        XCTAssertTrue(DiscoverQueueService.keepsQueue(force: false, playingFromDiscover: true, sameSeed: false, hasItems: true),
                      "A song from the queue doesn't rebuild the queue")
        XCTAssertTrue(DiscoverQueueService.keepsQueue(force: false, playingFromDiscover: false, sameSeed: true, hasItems: true))
        XCTAssertFalse(DiscoverQueueService.keepsQueue(force: false, playingFromDiscover: false, sameSeed: false, hasItems: true),
                       "A song played from elsewhere gets a new queue")
        XCTAssertFalse(DiscoverQueueService.keepsQueue(force: false, playingFromDiscover: true, sameSeed: false, hasItems: false),
                       "An empty queue is filled")
        XCTAssertFalse(DiscoverQueueService.keepsQueue(force: true, playingFromDiscover: true, sameSeed: true, hasItems: true))
    }


    @MainActor
    func testLyricAnalysisWaitsForTheSongToGetGoing() {
        XCTAssertFalse(PlaybackStartGate.hasSettled(isPlaying: true, currentTime: 0.5), "Song just started: playing comes first")
        XCTAssertTrue(PlaybackStartGate.hasSettled(isPlaying: true, currentTime: 4.5))
        XCTAssertTrue(PlaybackStartGate.hasSettled(isPlaying: false, currentTime: 0), "Paused: nothing to wait for")
    }


    func testLyricsWaitForTheModelsBeforeShowing() {
        XCTAssertEqual(SyncedLyricsService.pendingAlignmentVersion, SyncedLyricsService.currentAlignmentVersion - 1,
                       "Lyrics shown before the models finished are timed again next time")
    }


    func testASongStoppedByTheLockScreenIsStartedAgain() {
        XCTAssertTrue(MediaManager.playerStoppedOnItsOwn(appIsPlaying: true, playerIsRunning: false))
        XCTAssertFalse(MediaManager.playerStoppedOnItsOwn(appIsPlaying: false, playerIsRunning: false), "Paused by you: stays paused")
        XCTAssertFalse(MediaManager.playerStoppedOnItsOwn(appIsPlaying: true, playerIsRunning: true))
        XCTAssertFalse(MediaManager.playerStoppedOnItsOwn(appIsPlaying: true, playerIsRunning: nil))
    }


    func testChargingPhoneMayAnalyzeWhenSlightlyWarm() {
        XCTAssertTrue(SongIdentificationService.backgroundWorkAllowed(thermal: .fair, lowPower: false, charging: true))
        XCTAssertFalse(SongIdentificationService.backgroundWorkAllowed(thermal: .serious, lowPower: false, charging: true))
        XCTAssertFalse(SongIdentificationService.backgroundWorkAllowed(thermal: .nominal, lowPower: true, charging: true))
    }

    func testWordTimingWithoutListeningIsCheckedAgainstPublishedLines() {
        func lines(_ shift: Double) -> [SyncedLyricLine] {
            (0..<10).map { SyncedLyricLine(startTime: Double($0) * 5 + shift, endTime: Double($0) * 5 + 4 + shift,
                                           text: "Line number \($0)", words: [], isInstrumentalBreak: false) }
        }
        XCTAssertEqual(SongAudioListener.medianLineStartDifference(lines(0.3), lines(0)) ?? -1, 0.3, accuracy: 0.001)
        XCTAssertEqual(SongAudioListener.medianLineStartDifference(lines(2), lines(0)) ?? -1, 2, accuracy: 0.001)
        XCTAssertNil(SongAudioListener.medianLineStartDifference(Array(lines(0).prefix(5)), lines(0)), "Too few lines to judge")
    }

    func testLyricsMadeForThisRecordingNeedTheSameLength() {
        let lines = (0..<6).map { SyncedLyricLine(startTime: Double($0) * 10, endTime: Double($0) * 10 + 5,
                                                  text: "Words \($0)", words: [], isInstrumentalBreak: false) }
        let lyrics = ResolvedTrackLyrics(cacheKey: "k", trackTitle: "Song", artistName: "Artist", isTimeSynced: true,
                                         sourceLabel: "Synced Lyrics", attributionText: "LRCLIB", syncedOffsetSeconds: 0,
                                         expectedDurationSeconds: 180, lines: lines)
        XCTAssertNotNil(SyncedLyricsService.lyricsMadeForThisRecording([lyrics], duration: 181))
        XCTAssertNil(SyncedLyricsService.lyricsMadeForThisRecording([lyrics], duration: 190), "Another cut: still listened to")
    }

    func testTimeIsPublishedLessOftenInTheBackground() {
        XCTAssertTrue(MediaManager.timeWorthPublishing(10.05, previous: 10.0, inBackground: false))
        XCTAssertFalse(MediaManager.timeWorthPublishing(10.05, previous: 10.0, inBackground: true))
        XCTAssertTrue(MediaManager.timeWorthPublishing(10.5, previous: 10.0, inBackground: true))
    }

    func testLyricsClockReanchorsFiveTimesASecondOrOnAJump() {
        XCTAssertFalse(LyricsClock.needsReanchor(sinceLast: 0.05, predicted: 10.0, reported: 10.02))
        XCTAssertTrue(LyricsClock.needsReanchor(sinceLast: 0.21, predicted: 10.0, reported: 10.02))
        XCTAssertTrue(LyricsClock.needsReanchor(sinceLast: 0.05, predicted: 10.0, reported: 12.0), "A seek snaps at once")
    }

    func testVideoWindowWhenLeavingTheAppIsOffUnlessTurnedOn() {
        let key = "musicplayer.video.pipWhenLeaving"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertFalse(AppSettings.showsVideoWindowWhenLeavingApp, "Off by default")
        UserDefaults.standard.set(true, forKey: key)
        XCTAssertTrue(AppSettings.showsVideoWindowWhenLeavingApp)
    }

    func testYouTubeLinksDownloadInBiggerPiecesAtFullQuality() {
        XCTAssertGreaterThanOrEqual(WebMediaDownloader.downloadPieceBytes, 1_048_576)
        XCTAssertGreaterThanOrEqual(WebMediaDownloader.piecesAtOnce, 6)
    }

    // MARK: - Fast caching

    private func streamFromLoopback(
        _ mode: RangeTestServer.Mode, body: Data, pieceBytes: Int64 = WebMediaDownloader.wholeSongPieceBytes
    ) async throws -> (file: Data, written: Int64, total: Int64?, served: Int, status: Int) {
        let server = try RangeTestServer(body: body, mode: mode)
        defer { server.stop() }
        let port = try await server.start()
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: dest) }
        let handle = try FileHandle(forWritingTo: dest)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/song"))
        let out = await WebMediaDownloader.streamLargePieces(
            from: url, headers: [:], handle: handle, expectedTotal: nil, pieceBytes: pieceBytes, onProgress: nil
        )
        try handle.close()
        return (try Data(contentsOf: dest), out.written, out.total, server.requestCount, out.status)
    }

    private func fakeSong(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: ($0 &* 31) ^ ($0 >> 8)) | 0x80 })
    }

    func testWholeSongArrivesInOneRequest() async throws {
        let song = fakeSong(3_400_000)
        let out = try await streamFromLoopback(.normal, body: song)
        XCTAssertEqual(out.file, song)
        XCTAssertEqual(out.total, Int64(song.count))
        XCTAssertEqual(out.served, 1)
    }

    func testPlaylistImportDownloadsFourSongsAtOnceAndBacksOffWhenItShould() {
        func songsAtOnce(_ limits: (maxResolvers: Int, maxDownloads: Int), trouble: Bool = false) -> Int {
            var downloading = 0
            // Every song that starts is found and then downloads while the next one is looked for.
            while downloading < 20, PlaylistImportManager.mayStartAnotherSong(
                finding: 0, downloadingInApp: downloading, downloadingInBackground: 0,
                limits: limits, recentTrouble: trouble
            ) { downloading += 1 }
            return downloading
        }
        func limits(
            constrained: Bool = false, lowPower: Bool = false,
            heat: ProcessInfo.ThermalState = .nominal, blocked: Bool = false
        ) -> (maxResolvers: Int, maxDownloads: Int) {
            PlaylistImportManager.concurrencyLimits(
                isConstrained: constrained, isLowPowerMode: lowPower, thermalState: heat,
                isBackgrounded: false, isRateLimited: blocked
            )
        }
        XCTAssertEqual(songsAtOnce(limits()), 8)
        XCTAssertEqual(songsAtOnce(limits(), trouble: true), 2)
        XCTAssertEqual(songsAtOnce(limits(blocked: true)), 1)
        XCTAssertEqual(songsAtOnce(limits(lowPower: true)), 1)
        XCTAssertEqual(songsAtOnce(limits(heat: .serious)), 1)
        XCTAssertEqual(songsAtOnce(limits(heat: .critical)), 1)
        XCTAssertEqual(songsAtOnce(limits(constrained: true)), 1)
        // Never more than four songs being looked for, and background downloads still count.
        XCTAssertFalse(PlaylistImportManager.mayStartAnotherSong(
            finding: 4, downloadingInApp: 0, downloadingInBackground: 0, limits: limits(), recentTrouble: false
        ))
        XCTAssertFalse(PlaylistImportManager.mayStartAnotherSong(
            finding: 0, downloadingInApp: 0, downloadingInBackground: 8, limits: limits(), recentTrouble: false
        ))
    }

    func testImportedPlaylistKeepsTheSourceOrder() {
        let source = ["one", "two", "three", "four", "five", "six"]
        for finished in [[3, 1, 0, 2, 5, 4], [5, 4, 3, 2, 1, 0], [0, 1, 2, 3, 4, 5]] {
            // Two songs were in the playlist before the import, one of them also in the source.
            var playlist = ["mine", "six"]
            var added = Set<Int>()
            for track in finished where source[track] != "six" {
                playlist.append(source[track])
                playlist = MediaManager.playlistOrder(
                    playlist, moving: source[track], beforeFirstOf: Set(added.filter { $0 > track }.map { source[$0] })
                )
                added.insert(track)
            }
            XCTAssertEqual(playlist, ["mine", "six", "one", "two", "three", "four", "five"])
        }
    }

    @MainActor
    func testImportTroubleWearsOffAfterAMinute() {
        let manager = PlaylistImportManager.shared
        let now = Date.now
        manager.noteInAppDownloadTrouble(now: now)
        XCTAssertTrue(manager.hadInAppDownloadTrouble(at: now.addingTimeInterval(30)))
        XCTAssertFalse(manager.hadInAppDownloadTrouble(at: now.addingTimeInterval(61)))
    }

    func testPlaylistImportNamesKeepWhatThePlaylistSaid() {
        func names(_ title: String, artist: String?, uploader: String?, labels: [String]) -> WebMediaDownloader.ImportNames {
            PlaylistImportManager.mergedImportNames(
                looked: SongIdentificationService.ResolvedYouTubeName(
                    title: title, artist: artist, uploader: uploader, smallLabels: labels, nameSource: "test", isVerified: true
                ),
                rawTitle: "Artist - Song (Official Video)", playlistUploader: "Some Channel", playlistLabels: ["Live"]
            )
        }
        XCTAssertEqual(
            names("Song", artist: "Artist", uploader: nil, labels: ["live", "Remix"]),
            .init(title: "Song", artist: "Artist", uploader: "Some Channel", releaseTags: ["Live", "Remix"])
        )
        XCTAssertEqual(
            names("", artist: nil, uploader: "Uploader", labels: []),
            .init(title: "Artist - Song (Official Video)", artist: nil, uploader: "Uploader", releaseTags: ["Live"])
        )
    }

    func testLookupDoesNotWaitForTheSearchOnceTheOfficialSongIsFound() async {
        let start = Date()
        let found = await TrendingArtistsService.officialFirst(
            official: { () -> String? in "official" },
            search: { () -> [String] in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                return ["search"]
            }
        )
        XCTAssertEqual(found.official, "official")
        XCTAssertNil(found.hits)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)

        let missed = await TrendingArtistsService.officialFirst(
            official: { () -> String? in nil },
            search: { () -> [String] in ["search"] }
        )
        XCTAssertNil(missed.official)
        XCTAssertEqual(missed.hits, ["search"])

        XCTAssertFalse(TrendingArtistsService.isWrongLength(205, expected: 200))
        XCTAssertFalse(TrendingArtistsService.isWrongLength(nil, expected: 200))
        XCTAssertFalse(TrendingArtistsService.isWrongLength(400, expected: nil))
        XCTAssertTrue(TrendingArtistsService.isWrongLength(1500, expected: 760))
        XCTAssertTrue(TrendingArtistsService.isWrongLength(100, expected: 200))
    }

    /// A file shaped like a finished m4a, as the player's proxy only keeps complete ones.
    private func fakeM4A(_ audioBytes: Int) -> Data {
        func box(_ name: String, _ content: Data) -> Data {
            let size = UInt32(content.count + 8).bigEndian
            return withUnsafeBytes(of: size) { Data($0) } + Data(name.utf8) + content
        }
        return box("ftyp", Data("M4A 0000".utf8)) + box("moov", Data(count: 64)) + box("mdat", fakeSong(audioBytes))
    }

    @MainActor
    private func startedProxy() async throws {
        LocalMediaCacheProxy.shared.start()
        for _ in 0..<100 where LocalMediaCacheProxy.currentPort == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNotNil(LocalMediaCacheProxy.currentPort)
    }

    private func playerRequest(for song: URL, bytes: Int) -> URLRequest {
        var request = URLRequest(url: LocalMediaCacheProxy.proxiedURL(for: song))
        request.setValue("bytes=0-\(bytes - 1)", forHTTPHeaderField: "Range")
        return request
    }

    func testSavingAPlayingSongUsesTheCopyThePlayerDownloaded() async throws {
        try await startedProxy()
        let song = fakeM4A(3_000_000)
        let server = try RangeTestServer(body: song, mode: .normal)
        defer { server.stop() }
        let port = try await server.start()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/playing-\(UUID().uuidString)"))
        defer { LocalMediaCacheProxy.removeCachedEntry(for: url) }

        let (played, _) = try await URLSession.shared.data(for: playerRequest(for: url, bytes: song.count))
        XCTAssertEqual(played, song)
        let taken = await LocalMediaCacheProxy.takeStreamedCopy(of: url, ext: "m4a")
        let copy = try XCTUnwrap(taken)
        defer { try? FileManager.default.removeItem(at: copy) }
        XCTAssertEqual(try Data(contentsOf: copy), song)
        XCTAssertEqual(server.requestCount, 1)
    }

    func testSaveFinishesTheCopyWhenThePlayerStopsLoading() async throws {
        try await startedProxy()
        let song = fakeM4A(20_000_000)
        let server = try RangeTestServer(body: song, mode: .normal)
        defer { server.stop() }
        let port = try await server.start()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/skipped-\(UUID().uuidString)"))
        defer { LocalMediaCacheProxy.removeCachedEntry(for: url) }

        let request = playerRequest(for: url, bytes: song.count)
        let player = Task {
            let (bytes, _) = try await URLSession.shared.bytes(for: request)
            for try await _ in bytes { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        let key = LocalMediaCacheProxy.cacheKey(for: url.absoluteString)
        for _ in 0..<500 {
            if StreamedCopyTracker.shared.isLoading(key: key) || LocalMediaCacheProxy.cachedDataURL(for: url) != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // The save starts while the player is loading, then the player goes away.
        let save = Task { await LocalMediaCacheProxy.takeStreamedCopy(of: url, ext: "m4a") }
        for _ in 0..<50 {
            if StreamedCopyTracker.shared.isSaveWaiting(key: key) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        player.cancel()
        let taken = await save.value
        let copy = try XCTUnwrap(taken)
        defer { try? FileManager.default.removeItem(at: copy) }
        XCTAssertEqual(try Data(contentsOf: copy), song)
        XCTAssertEqual(server.requestCount, 1)
    }

    func testSaveDoesNotWaitForACopyThatIsNotComing() async throws {
        let nothingPlaying = try XCTUnwrap(URL(string: "https://example.com/\(UUID().uuidString)"))
        let start = Date()
        let taken = await LocalMediaCacheProxy.takeStreamedCopy(of: nothingPlaying, ext: "m4a")
        XCTAssertNil(taken)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)

        let now = Date()
        func transfer(written: Int64, seconds: Double, silentFor silence: Double = 0) -> StreamedCopyTracker.Transfer {
            .init(written: written, expected: 10_000_000, startedAt: now.addingTimeInterval(-seconds), lastByteAt: now.addingTimeInterval(-silence))
        }
        XCTAssertTrue(StreamedCopyTracker.isWorthWaiting(for: transfer(written: 0, seconds: 1), now: now))
        XCTAssertTrue(StreamedCopyTracker.isWorthWaiting(for: transfer(written: 5_000_000, seconds: 20), now: now))
        XCTAssertFalse(StreamedCopyTracker.isWorthWaiting(for: transfer(written: 9_000_000, seconds: 20, silentFor: 7), now: now))
        XCTAssertFalse(StreamedCopyTracker.isWorthWaiting(for: transfer(written: 500_000, seconds: 10), now: now))
    }

    func testLongFileIsJoinedFromSeveralPiecesExactly() async throws {
        let song = fakeSong(1_000_001)
        let out = try await streamFromLoopback(.normal, body: song, pieceBytes: 300_000)
        XCTAssertEqual(out.file, song)
        XCTAssertEqual(out.served, 4)
    }

    func testRefusedOrCutOffDownloadKeepsOnlyGoodBeginning() async throws {
        let song = fakeSong(500_000)
        let refused = try await streamFromLoopback(.refuse, body: song)
        XCTAssertEqual(refused.written, 0)
        XCTAssertEqual(refused.status, 403)
        XCTAssertTrue(refused.file.isEmpty)

        let ignoredRange = try await streamFromLoopback(.ignoreRange, body: song)
        XCTAssertEqual(ignoredRange.written, 0, "A 200 reply is left to the older path")

        let cut = try await streamFromLoopback(.cutOff(after: 200_000), body: song)
        XCTAssertLessThan(cut.written, Int64(song.count))
        XCTAssertEqual(cut.file, song.prefix(Int(cut.written)))
    }

    func testLockedStreamIsRecognisedWithOneSmallRequest() async throws {
        for (mode, locked) in [(RangeTestServer.Mode.refuse, true), (.normal, false)] {
            let server = try RangeTestServer(body: fakeSong(3_000_000), mode: mode)
            let port = try await server.start()
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/song"))
            let result = await WebMediaDownloader.isLockedPastFirstMegabyte(url, headers: [:], total: 3_000_000)
            XCTAssertEqual(result, locked)
            XCTAssertEqual(server.requestCount, 1)
            server.stop()
        }
        let short = await WebMediaDownloader.isLockedPastFirstMegabyte(
            try XCTUnwrap(URL(string: "http://127.0.0.1:1/x")), headers: [:], total: 900_000
        )
        XCTAssertFalse(short, "A file under 1 MB has no locked part")
    }

    @MainActor
    func testWiFiSaveStartsWhenTheSongIsAudible() async {
        let begun = Date()
        await NetworkStatus.waitUntilSongIsPlaying(limit: 5, position: { Date().timeIntervalSince(begun) > 0.2 ? 0.1 : 0 })
        XCTAssertLessThan(Date().timeIntervalSince(begun), 2.5)
        let silent = Date()
        await NetworkStatus.waitUntilSongIsPlaying(limit: 0.3, position: { 0 })
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(silent), 0.3, "Still starts if the song never plays")
    }

    func testClientsAreCheckedAtTheSameTimeAndKeepTheirOrder() async throws {
        let lists = try (0..<3).map { i in
            [DetectedBrowserMedia(url: try XCTUnwrap(URL(string: "https://example.com/\(i)")), isHLS: false, isAudio: true)]
        }
        let running = PeakCounter()
        let out = await YouTubeStreamResolver.probeAll(lists, preferAudio: true) { streams, _ in
            await running.enter()
            try? await Task.sleep(nanoseconds: streams[0].url.lastPathComponent == "0" ? 600_000_000 : 300_000_000)
            await running.leave()
            return streams
        }
        XCTAssertEqual(out.map { $0.first?.url.lastPathComponent }, ["0", "1", "2"])
        let peak = await running.peak
        XCTAssertEqual(peak, 3)
    }

    func testFinishedDownloadIsSavedUnderTheLookedUpName() async {
        let given = WebMediaDownloader.ImportNames(title: "Raw (Official Video)", artist: "SomeChannel", uploader: nil, releaseTags: nil)
        let lookup = Task { () -> SongIdentificationService.ResolvedYouTubeName in
            try? await Task.sleep(nanoseconds: 200_000_000)
            return .init(title: "Raw", artist: "Artist", uploader: "SomeChannel", smallLabels: ["Live"], nameSource: "test", isVerified: true)
        }
        let looked = await WebMediaDownloader.importNames(from: lookup, otherwise: given)
        XCTAssertEqual(looked, .init(title: "Raw", artist: "Artist", uploader: "SomeChannel", releaseTags: ["Live"]))
        let plain = await WebMediaDownloader.importNames(from: nil, otherwise: given)
        XCTAssertEqual(plain, given)
    }

    func testLyricTimingIsOnUnlessTurnedOff() {
        let key = "musicplayer.lyrics.analysisEnabled"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertTrue(AppSettings.isLyricAnalysisEnabled, "On by default")
        UserDefaults.standard.set(false, forKey: key)
        XCTAssertFalse(AppSettings.isLyricAnalysisEnabled)
    }

    func testNothingIsListenedToWithLyricTimingOff() async {
        let key = "musicplayer.lyrics.analysisEnabled"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.set(false, forKey: key)
        let summary = await SongAudioListener.listenWithSummary(to: URL(fileURLWithPath: "/nonexistent/song.m4a"), titleHint: "Song")
        XCTAssertTrue(summary.words.isEmpty)
    }

    func testStreamURLExpirationValidation() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let freshURL = try XCTUnwrap(URL(string: "https://rr1---sn.googlevideo.com/videoplayback?expire=1750003600&itag=140"))
        let expiringURL = try XCTUnwrap(URL(string: "https://rr1---sn.googlevideo.com/videoplayback?expire=1750000060&itag=140"))
        let expiredURL = try XCTUnwrap(URL(string: "https://rr1---sn.googlevideo.com/videoplayback?expire=1749999000&itag=140"))
        let staticURL = try XCTUnwrap(URL(string: "https://cdn.example.com/media/track.mp4"))

        XCTAssertTrue(YouTubeStreamResolver.isStreamURLUnexpired(freshURL, minRemainingSeconds: 120, now: now))
        XCTAssertFalse(YouTubeStreamResolver.isStreamURLUnexpired(expiringURL, minRemainingSeconds: 120, now: now))
        XCTAssertFalse(YouTubeStreamResolver.isStreamURLUnexpired(expiredURL, minRemainingSeconds: 120, now: now))
        XCTAssertTrue(YouTubeStreamResolver.isStreamURLUnexpired(staticURL, minRemainingSeconds: 120, now: now))
    }

    func testProxyByteRangeAndCompleteRangeParsing() {
        let headSlice = LocalMediaCacheProxy.parseByteRange("bytes=0-1023", totalLength: 4096)
        XCTAssertEqual(headSlice?.start, 0)
        XCTAssertEqual(headSlice?.end, 1023)

        let tailSlice = LocalMediaCacheProxy.parseByteRange("bytes=3000-", totalLength: 4096)
        XCTAssertEqual(tailSlice?.start, 3000)
        XCTAssertEqual(tailSlice?.end, 4095)

        let suffixSlice = LocalMediaCacheProxy.parseByteRange("bytes=-256", totalLength: 4096)
        XCTAssertEqual(suffixSlice?.start, 3840)
        XCTAssertEqual(suffixSlice?.end, 4095)

        XCTAssertNil(LocalMediaCacheProxy.parseByteRange("bytes=5000-6000", totalLength: 4096))

        XCTAssertTrue(LocalMediaCacheProxy.isCompleteRangeFromZero(statusCode: 206, contentRange: "bytes 0-99/100"))
        XCTAssertFalse(LocalMediaCacheProxy.isCompleteRangeFromZero(statusCode: 206, contentRange: "bytes 0-49/100"))
        XCTAssertFalse(LocalMediaCacheProxy.isCompleteRangeFromZero(statusCode: 200, contentRange: "bytes 0-99/100"))
    }

    func testLockScreenReadableProtectionHelper() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prot_test_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("track.mp4")
        try Data([0x00, 0x01, 0x02]).write(to: fileURL)

        XCTAssertTrue(MediaManager.ensureLockScreenReadableProtection(at: fileURL))
        XCTAssertTrue(MediaManager.ensureLockScreenReadableProtection(at: dir))
        let prot = try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.protectionKey] as? FileProtectionType
        XCTAssertNotEqual(prot, .complete)
        XCTAssertNotEqual(prot, .completeUnlessOpen)
        XCTAssertTrue(MediaManager.ensureLockScreenReadableProtection(at: dir.appendingPathComponent("missing.mp4")))
    }

    func testMetadataOverwriteGuardPreventsWrongSongReplacement() {
        XCTAssertTrue(SongIdentificationService.isTitleHidingFanUpload("【Persona5】Take your heart【AMV】"))
        XCTAssertFalse(SongIdentificationService.isTitleHidingFanUpload("Good Morning, Prison (Lyrics)"))
        XCTAssertFalse(SongIdentificationService.isTitleHidingFanUpload("【Ado】うっせぇわ"))

        XCTAssertFalse(
            SongIdentificationService.isAcceptableMetadataOverwrite(
                existingTitle: "Good Morning, Prison",
                existingArtist: "asookha",
                candidateTitle: "Completely Different Song",
                candidateArtist: "Other Artist",
                bareFileName: "Good Morning, Prison",
                source: "LRCLIB + iTunes"
            )
        )
        XCTAssertFalse(
            SongIdentificationService.isAcceptableMetadataOverwrite(
                existingTitle: "Accordion (Lyrics)",
                existingArtist: "MF DOOM",
                candidateTitle: "Unrelated Hit",
                candidateArtist: "Pop Star",
                bareFileName: "MF DOOM - Accordion (Lyrics)",
                source: "Shazam (acoustic match)"
            )
        )
        XCTAssertFalse(
            SongIdentificationService.isAcceptableMetadataOverwrite(
                existingTitle: "うっせぇわ",
                existingArtist: "Ado",
                candidateTitle: "Unrelated Song",
                candidateArtist: "Other Singer",
                bareFileName: "【Ado】うっせぇわ",
                source: "Heard lyrics"
            )
        )
        XCTAssertTrue(
            SongIdentificationService.isAcceptableMetadataOverwrite(
                existingTitle: "audio_001",
                existingArtist: nil,
                candidateTitle: "Life Will Change",
                candidateArtist: "Lyn",
                bareFileName: "audio_001",
                source: "Heard lyrics"
            )
        )
        XCTAssertTrue(
            SongIdentificationService.isAcceptableMetadataOverwrite(
                existingTitle: "【Persona5】Take your heart【AMV】",
                existingArtist: nil,
                candidateTitle: "Life Will Change",
                candidateArtist: "Lyn",
                bareFileName: "【Persona5】Take your heart【AMV】",
                source: "Heard lyrics"
            )
        )
    }

    func testBestOfficialAudioRejectsLooseTitleAndWeakArtistCollisions() {
        typealias Hit = (videoID: String, title: String, artist: String, durationSeconds: Double?)

        // A short song title like "Home" must not match longer songs merely sharing the word.
        let longerWrongTitles: [Hit] = [
            ("wrong", "Take Me Home", "Phillip Phillips", 210),
            ("wrong2", "Welcome Home", "Coheed and Cambria", 375),
        ]
        XCTAssertNil(
            PlaylistURLImporter.bestOfficialAudio(among: longerWrongTitles, title: "Home", artist: "Phillip Phillips")
        )

        // Shared generic prefixes ("Lil", "The", "Young") must never substitute another artist.
        let artistCollisions: [Hit] = [
            ("wrongArtist", "Home", "Lil Baby", 190),
        ]
        XCTAssertNil(
            PlaylistURLImporter.bestOfficialAudio(among: artistCollisions, title: "Home", artist: "Lil Wayne")
        )
        let thePrefixCollisions: [Hit] = [
            ("wrongBand", "Stay", "The Doors", 195),
        ]
        XCTAssertNil(
            PlaylistURLImporter.bestOfficialAudio(among: thePrefixCollisions, title: "Stay", artist: "The Weeknd")
        )
    }

    func testYouTubeFallbackRejectsShortOverlapAndGenericPrefixCollision() {
        // One shared word in a multi-word title must not score >= 0.72 overlap.
        XCTAssertLessThan(YouTubeStreamResolver.titleTokenOverlap("Home", "Take Me Home Tonight"), 0.5)
        XCTAssertEqual(YouTubeStreamResolver.titleTokenOverlap("Espresso (Official Video)", "Espresso"), 1.0, accuracy: 0.01)

        XCTAssertFalse(
            YouTubeStreamResolver.artistMatchesTarget(
                expectedTokens: ["lil", "wayne"],
                candidateTitle: "Some Song",
                candidateArtist: "Lil Baby"
            )
        )
        XCTAssertTrue(
            YouTubeStreamResolver.artistMatchesTarget(
                expectedTokens: ["lil", "wayne"],
                candidateTitle: "Lil Wayne - A Milli",
                candidateArtist: "Lil Wayne - Topic"
            )
        )
    }

    func testYouTubeLabelSanitizerCleansNoiseChannelsAndOrientation() {
        let indie = ArtistDatabase.sanitizeYouTubeTrackLabels(
            rawTitle: "Unknown Indie Artist - Midnight Drive (Official Video) [4K]",
            rawAuthor: "CloudMusicPromotions"
        )
        XCTAssertEqual(indie.title, "Midnight Drive")
        XCTAssertEqual(indie.artist, "Unknown Indie Artist")

        let topic = ArtistDatabase.sanitizeYouTubeTrackLabels(
            rawTitle: "Good Morning, Prison",
            rawAuthor: "asookha - Topic"
        )
        XCTAssertEqual(topic.title, "Good Morning, Prison")
        XCTAssertEqual(topic.artist, "asookha")

        let badChannel = ArtistDatabase.sanitizeYouTubeTrackLabels(
            rawTitle: "Mystery Track (Official Audio)",
            rawAuthor: "Various Artists - Topic"
        )
        XCTAssertEqual(badChannel.title, "Mystery Track")
        XCTAssertNil(badChannel.artist)
    }

    func testVocalRecognitionDeferredWhileImportsActive() {
        defer {
            SongIdentificationService.setPlaylistImporting(false)
            SongIdentificationService.setDownloaderActive(false)
            SongIdentificationService.setConvertingActive(false)
        }

        XCTAssertFalse(SongIdentificationService.hasActiveImports(
            playlistImporting: false,
            downloaderActive: false,
            convertingActive: false
        ))
        XCTAssertTrue(SongIdentificationService.hasActiveImports(
            playlistImporting: true,
            downloaderActive: false,
            convertingActive: false
        ))
        XCTAssertTrue(SongIdentificationService.hasActiveImports(
            playlistImporting: false,
            downloaderActive: true,
            convertingActive: false
        ))
        XCTAssertTrue(SongIdentificationService.hasActiveImports(
            playlistImporting: false,
            downloaderActive: false,
            convertingActive: true
        ))

        SongIdentificationService.setPlaylistImporting(false)
        SongIdentificationService.setDownloaderActive(false)
        SongIdentificationService.setConvertingActive(false)
        XCTAssertFalse(SongIdentificationService.isImportInProgress())

        SongIdentificationService.setPlaylistImporting(true)
        XCTAssertTrue(SongIdentificationService.isImportInProgress())

        SongIdentificationService.setDownloaderActive(true)
        SongIdentificationService.setPlaylistImporting(false)
        XCTAssertTrue(SongIdentificationService.isImportInProgress())

        SongIdentificationService.setConvertingActive(true)
        SongIdentificationService.setDownloaderActive(false)
        XCTAssertTrue(SongIdentificationService.isImportInProgress())

        SongIdentificationService.setConvertingActive(false)
        XCTAssertFalse(SongIdentificationService.isImportInProgress())
    }

    func testForcedAlignerLanguageDetectionAndTokenizerV2() throws {
        XCTAssertEqual(ForcedAligner.romanizationVersion, 2)

        XCTAssertEqual(ForcedAligner.lineLanguage(for: "東京の夜"), .japanese)
        XCTAssertEqual(ForcedAligner.lineLanguage(for: "ありがとう"), .japanese)
        XCTAssertEqual(ForcedAligner.lineLanguage(for: "東京", songLanguage: .japanese), .japanese)
        XCTAssertEqual(ForcedAligner.lineLanguage(for: "我爱你"), .chinese)
        XCTAssertEqual(ForcedAligner.lineLanguage(for: "사랑해요"), .other)
        XCTAssertEqual(ForcedAligner.lineLanguage(for: "Привет, мир"), .other)
        XCTAssertEqual(ForcedAligner.lineLanguage(for: "Café déjà vu"), .other)

        // Verbatim output required for PC training parity check (printed before assertions so logs always capture it).
        let specCases: [(label: String, line: String, songLang: ForcedAligner.LyricLanguage?)] = [
            ("東京の夜", "東京の夜", nil),
            ("ありがとう", "ありがとう", nil),
            ("世界は夢を見る", "世界は夢を見る", nil),
            ("ずっと一緒にいたい", "ずっと一緒にいたい", nil),
            ("コーヒーを飲もう", "コーヒーを飲もう", nil),
            ("君の名は", "君の名は", nil),
            ("光る海に霞む船は", "光る海に霞む船は", nil),
            ("I love you 大好き", "I love you 大好き", nil),
            ("1000年先も", "1000年先も", nil),
            ("我爱你 (as a Chinese line)", "我爱你", nil),
            ("사랑해요", "사랑해요", nil),
            ("Привет, мир", "Привет, мир", nil),
            ("Café déjà vu", "Café déjà vu", nil)
        ]
        for entry in specCases {
            let words = ForcedAligner.splitLine(entry.line, songLanguage: entry.songLang)
            let formatted = words.map { "\($0.text) -> \(ForcedAligner.letters(for: $0.tokens))" }.joined(separator: " | ")
            let msg = "[FORCED_ALIGNER_SEND_BACK] \(entry.label) :: \(formatted)"
            print(msg)
            ForcedAligner.log(msg)
        }

        // Timed LRC lines must re-split Japanese and Chinese using CFStringTokenizer just like untimed lines.
        let untimedLine = SyncedLyricLine(startTime: 1, endTime: 4, text: "東京の夜")
        let timedUnspacedLine = SyncedLyricLine(
            startTime: 1,
            endTime: 4,
            text: "東京の夜",
            words: [LyricWordTiming(text: "東京の夜", startTime: 1, endTime: 4)]
        )
        let untimedWords = ForcedAligner.splitLine(untimedLine)
        let timedWords = ForcedAligner.splitLine(timedUnspacedLine)
        XCTAssertEqual(untimedWords.map(\.text), timedWords.map(\.text))
        XCTAssertEqual(untimedWords.map(\.tokens), timedWords.map(\.tokens))
        XCTAssertGreaterThan(untimedWords.count, 1)

        // Pure-kanji line inside a Japanese song uses track-level kana to choose Japanese rather than Chinese.
        let mixedLyrics = ResolvedTrackLyrics(
            cacheKey: "jp-test",
            trackTitle: "東京",
            artistName: "Artist",
            isTimeSynced: false,
            sourceLabel: "Lyrics",
            attributionText: nil,
            syncedOffsetSeconds: 0,
            lines: [
                SyncedLyricLine(startTime: 0, endTime: 0, text: "東京"),
                SyncedLyricLine(startTime: 0, endTime: 0, text: "の夜")
            ]
        )
        let mixedAlignWords = ForcedAligner.wordsToAlign(mixedLyrics)
        XCTAssertEqual(mixedAlignWords.first?.text, "東京")
        let tokyoLetters = mixedAlignWords.first.map { ForcedAligner.letters(for: $0.tokens) } ?? ""
        XCTAssertNotEqual(tokyoLetters, "dongjing", "Kanji in Japanese song must not use Mandarin pinyin")
        XCTAssertTrue(tokyoLetters == "tokyo" || tokyoLetters == "toukyou", "Unexpected Tokyo letters: \(tokyoLetters)")

        // Chinese line keeps Han-pinyin (.toLatin) spelling while splitting Chinese words.
        let chineseWords = ForcedAligner.splitLine("我爱你")
        XCTAssertEqual(chineseWords.map { ForcedAligner.letters(for: $0.tokens) }.joined(), "woaini")

        // Digits/punctuation left with no aligner letters are attached to the neighbouring word for display.
        let numberedLine = "1000年先も"
        let numberedWords = ForcedAligner.splitLine(numberedLine)
        XCTAssertFalse(numberedWords.contains { $0.text == "1000" })
        let reconstructed = numberedWords.enumerated().map { idx, w in
            (idx + 1 < numberedWords.count && w.hasTrailingSpace) ? "\(w.text) " : w.text
        }.joined()
        XCTAssertEqual(reconstructed, numberedLine)
        for word in numberedWords {
            let range = try XCTUnwrap(word.originalRange)
            XCTAssertEqual(String(numberedLine[range]), word.text)
        }

        // Particles は -> wa, へ -> e, を -> o (and applyTimings preserves Japanese word boundaries).
        let particleWords = ForcedAligner.splitLine("家へ夢をは見る")
        let particlePairs = Dictionary(uniqueKeysWithValues: particleWords.map { ($0.text, ForcedAligner.letters(for: $0.tokens)) })
        XCTAssertEqual(particlePairs["へ"], "e")
        XCTAssertEqual(particlePairs["を"], "o")
        XCTAssertEqual(particlePairs["は"], "wa")

        let jpLyrics = ResolvedTrackLyrics(
            cacheKey: "jp-apply",
            trackTitle: "東京の夜",
            artistName: "Artist",
            isTimeSynced: true,
            sourceLabel: "Lyrics",
            attributionText: nil,
            syncedOffsetSeconds: 0,
            lines: [timedUnspacedLine]
        )
        let jpAlignWords = ForcedAligner.wordsToAlign(jpLyrics)
        let jpTokenCount = jpAlignWords.reduce(0) { $0 + $1.tokens.count }
        let fakeFrames = (0..<jpTokenCount).map { 10 + $0 * 5 }
        let jpTimed = ForcedAligner.applyTimings(to: jpLyrics, words: jpAlignWords, tokenFrames: fakeFrames)
        XCTAssertEqual(jpTimed.lines.first?.words.count, jpAlignWords.count)
        let jpRendered = (jpTimed.lines.first?.words ?? []).enumerated().map { idx, w in
            (idx + 1 < (jpTimed.lines.first?.words.count ?? 0) && w.hasTrailingSpace) ? "\(w.text) " : w.text
        }.joined()
        XCTAssertEqual(jpRendered, "東京の夜")

        // English, accented Latin, Korean, and Cyrillic must match legacy whitespace + .toLatin identically.
        let unchangedSamples = [
            "Hello world, I'm don’t stop!",
            "사랑해요",
            "Привет, мир",
            "Café déjà vu"
        ]
        for sample in unchangedSamples {
            let split = ForcedAligner.splitLine(sample)
            let legacyParts = sample.split(whereSeparator: \.isWhitespace).map(String.init)
            XCTAssertEqual(split.map(\.text), legacyParts, "Words must match legacy split for: \(sample)")
            XCTAssertEqual(split.map(\.tokens), legacyParts.map { ForcedAligner.tokens(for: $0) }, "Letters must match legacy .toLatin for: \(sample)")
        }
    }

    @MainActor
    func testLRCLIBDurationFilterAndWhisperCoverageVerification() {
        // 1. words(text): NFKC lowercase, distinct 3+ char alphanumeric runs, or CJK adjacent character pairs.
        XCTAssertEqual(
            SyncedLyricsService.transcriptWords(for: "I'm RUNNING 100miles,Café\u{FF21}\u{FF22}\u{FF23}! Go."),
            Set(["running", "100miles", "caféabc"])
        )
        XCTAssertEqual(
            SyncedLyricsService.transcriptWords(for: "世界は、夢 を 見る！"),
            Set(["世界", "界は", "は夢", "夢を", "を見", "見る"])
        )

        // 2. Duration filter: strictly <= 3.0s for LRCLIB results when audio duration is known.
        XCTAssertTrue(SyncedLyricsService.isWithinLRCLIBDurationLimit(candidateDuration: 202.9, audioDuration: 200.0))
        XCTAssertTrue(SyncedLyricsService.isWithinLRCLIBDurationLimit(candidateDuration: 197.0, audioDuration: 200.0))
        XCTAssertFalse(SyncedLyricsService.isWithinLRCLIBDurationLimit(candidateDuration: 203.2, audioDuration: 200.0))
        XCTAssertFalse(SyncedLyricsService.isWithinLRCLIBDurationLimit(candidateDuration: nil, audioDuration: 200.0))

        func makeLRCLIBCand(title: String, artist: String, duration: Double, lines: [String]) -> ResolvedTrackLyrics {
            let lyricLines = lines.enumerated().map { idx, text in
                SyncedLyricLine(startTime: Double(idx * 4 + 2), endTime: Double(idx * 4 + 5), text: text)
            }
            return ResolvedTrackLyrics(
                cacheKey: "k-\(title)-\(artist)-\(duration)",
                trackTitle: title,
                artistName: artist,
                isTimeSynced: true,
                sourceLabel: "Synced Lyrics",
                attributionText: "Time-synced via LRCLIB",
                syncedOffsetSeconds: 0,
                expectedDurationSeconds: duration,
                lines: lyricLines
            )
        }

        let realLines = [
            "Walking through the midnight rain together",
            "City lights are shining down below",
            "Every shadow fades before the morning",
            "Holding onto memories we know",
            "Dancing through the quiet golden hours",
            "Listening to the distant silver chime",
            "Following the river to the ocean",
            "Waiting for another sign of time"
        ]
        let wrongLines = [
            "Totally unrelated desert highway song",
            "Rolling thunder crashing on the stones",
            "Strangers talking in the empty station",
            "Broken guitars playing out of tune",
            "Heavy clouds are gathering above",
            "Running faster through the winter wind"
        ]
        let heardWords = realLines
            .flatMap { $0.split(separator: " ").map(String.init) }
            .enumerated()
            .map { idx, word in
                HeardWord(
                    token: SongAudioListener.normalizeToken(word),
                    rawText: word,
                    time: Double(idx),
                    endTime: Double(idx) + 0.4
                )
            }
        XCTAssertGreaterThanOrEqual(heardWords.count, 30)

        let wrongTitleMatch = makeLRCLIBCand(title: "Target Song", artist: "Target Artist", duration: 200.2, lines: wrongLines)
        let tooFarDuration = makeLRCLIBCand(title: "Actual Track", artist: "Real Artist", duration: 205.0, lines: realLines)
        let goodAlternate = makeLRCLIBCand(title: "Actual Track", artist: "Real Artist", duration: 199.1, lines: realLines)
        let closerAlternate = makeLRCLIBCand(title: "Actual Track", artist: "Real Artist", duration: 200.1, lines: realLines)

        // Rejects wrong candidate (< 0.50 coverage) and >3s candidate; accepts closest-duration passing candidate even under different title/artist.
        let selected = SyncedLyricsService.shared.selectVerifiedCandidateWithConfidence(
            from: [wrongTitleMatch, tooFarDuration, goodAlternate, closerAlternate],
            targetTitle: "Target Song",
            targetArtist: "Target Artist",
            targetDuration: 200.0,
            heard: heardWords,
            isNonEnglish: false,
            englishASROnForeignTrack: false
        )
        XCTAssertEqual(selected?.lyrics.trackTitle, "Actual Track")
        XCTAssertEqual(selected?.lyrics.artistName, "Real Artist")
        XCTAssertEqual(selected?.lyrics.expectedDurationSeconds ?? 0, 200.1, accuracy: 0.01)

        // Returns nil when no candidate passes coverage >= 0.50, allowing Whisper heard-lyrics fallback.
        let nonePassed = SyncedLyricsService.shared.selectVerifiedCandidateWithConfidence(
            from: [wrongTitleMatch, tooFarDuration],
            targetTitle: "Target Song",
            targetArtist: "Target Artist",
            targetDuration: 200.0,
            heard: heardWords,
            isNonEnglish: false,
            englishASROnForeignTrack: false
        )
        XCTAssertNil(nonePassed)

        // Fewer than 30 heard words skips the coverage check even when coverage is below 0.50.
        let shortHeard = Array(heardWords.prefix(12))
        XCTAssertLessThan(SyncedLyricsService.heardWordsCoverage(lyrics: closerAlternate, heard: shortHeard), 0.50)
        let skippedCheck = SyncedLyricsService.shared.selectVerifiedCandidateWithConfidence(
            from: [closerAlternate],
            targetTitle: "Actual Track",
            targetArtist: "Real Artist",
            targetDuration: 200.0,
            heard: shortHeard,
            isNonEnglish: false,
            englishASROnForeignTrack: false
        )
        XCTAssertNotNil(skippedCheck)
    }

    func testPlaybackTimingLogUpsertAndSourceFormatting() {
        var entries: [SyncDiagnosticsService.PlaybackLogEntry] = []
        let first = SyncDiagnosticsService.PlaybackLogEntry(
            relativePath: "Tracks/songA.mp4",
            fileName: "songA.mp4",
            title: "Song A",
            artist: "Artist A",
            playedAtISO: "2026-12-07T23:00:00Z",
            durationSeconds: 182.4,
            timingVerdict: "trusted",
            confidenceScore: -2.41,
            heardWordsCoverage: 0.88,
            heardWordCount: 64,
            lyricsSource: "Synced Lyrics (Time-synced via LRCLIB · word timing model)",
            lyricsTitle: "Song A",
            lyricsArtist: "Artist A",
            rejectionReason: nil
        )
        SyncDiagnosticsService.upsertPlaybackEntry(first, into: &entries, maxEntries: 2)

        let second = SyncDiagnosticsService.PlaybackLogEntry(
            relativePath: "Tracks/songB.mp4",
            fileName: "songB.mp4",
            title: "Song B",
            artist: "Artist B",
            playedAtISO: "2026-12-07T23:05:00Z",
            durationSeconds: 210.0,
            timingVerdict: "rejected",
            confidenceScore: -6.32,
            heardWordsCoverage: 0.24,
            heardWordCount: 52,
            lyricsSource: "Whisper Heard Lyrics",
            lyricsTitle: "Song B",
            lyricsArtist: "Artist B",
            rejectionReason: "fit -6.32 below -6.00"
        )
        SyncDiagnosticsService.upsertPlaybackEntry(second, into: &entries, maxEntries: 2)
        XCTAssertEqual(entries.map(\.relativePath), ["Tracks/songB.mp4", "Tracks/songA.mp4"])

        // Replay of songA without new alignment metrics preserves its prior verdict/confidence/coverage/source and moves it to front.
        let replay = SyncDiagnosticsService.PlaybackLogEntry(
            relativePath: "Tracks/songA.mp4",
            fileName: "songA.mp4",
            title: "Song A",
            artist: "Artist A",
            playedAtISO: "2026-12-07T23:10:00Z",
            durationSeconds: 182.4,
            timingVerdict: nil,
            confidenceScore: nil,
            heardWordsCoverage: nil,
            heardWordCount: nil,
            lyricsSource: nil,
            lyricsTitle: nil,
            lyricsArtist: nil,
            rejectionReason: nil
        )
        SyncDiagnosticsService.upsertPlaybackEntry(replay, into: &entries, maxEntries: 2)
        XCTAssertEqual(entries.first?.relativePath, "Tracks/songA.mp4")
        XCTAssertEqual(entries.first?.timingVerdict, "trusted")
        XCTAssertEqual(entries.first?.confidenceScore ?? 0, -2.41, accuracy: 0.001)
        XCTAssertEqual(entries.first?.heardWordsCoverage ?? 0, 0.88, accuracy: 0.001)
        XCTAssertEqual(entries.first?.lyricsSource, "Synced Lyrics (Time-synced via LRCLIB · word timing model)")

        XCTAssertEqual(
            SyncDiagnosticsService.formattedLyricsSource(sourceLabel: "Synced Lyrics", attribution: "Time-synced via LRCLIB"),
            "Synced Lyrics (Time-synced via LRCLIB)"
        )
        XCTAssertEqual(SyncDiagnosticsService.playbackLogFileName, "playback_timing_log.json")
    }

    // MARK: - YouTube Title & Channel Naming (Rules 1-6)

    func testYouTubeNamingPlaylistExamplesAndRules1To3And5() {
        // Example 1: "Ye - Showtime - by reallycool83 or Some Kanye Lover idk" -> Showtime / Ye
        let ex1 = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "Ye - Showtime - by reallycool83 or Some Kanye Lover idk",
            rawAuthor: nil
        )
        XCTAssertEqual(ex1.title, "Showtime")
        XCTAssertEqual(ex1.artist, "Ye")
        XCTAssertEqual(ex1.displayArtist, "Ye")
        XCTAssertTrue(ex1.smallLabels.isEmpty)

        // Example 2: "TROUBLE - Frank Ocean Lyrics" -> TROUBLE / Frank Ocean
        let ex2 = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "TROUBLE - Frank Ocean Lyrics",
            rawAuthor: nil
        )
        XCTAssertEqual(ex2.title, "TROUBLE")
        XCTAssertEqual(ex2.artist, "Frank Ocean")
        XCTAssertEqual(ex2.displayArtist, "Frank Ocean")

        // Example 3: "(unreleased) Xxxtentacion - Selfish" -> Selfish / XXXTENTACION + (unreleased) small label
        let ex3 = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "(unreleased) Xxxtentacion - Selfish",
            rawAuthor: nil
        )
        XCTAssertEqual(ex3.title, "Selfish")
        XCTAssertEqual(ex3.artist, "XXXTENTACION")
        XCTAssertEqual(ex3.smallLabels, ["(unreleased)"])
        XCTAssertEqual(
            SongIdentificationService.stripVersionNoise("(unreleased) Selfish (leak) [V1]", keepVersionTags: false),
            "Selfish"
        )

        // Example 4: "One Piece OP / Opening 9 - Jungle P" -> dual candidates + "Jungle P" prioritized for title-only LRCLIB
        let ex4 = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "One Piece OP / Opening 9 - Jungle P",
            rawAuthor: nil
        )
        XCTAssertEqual(ex4.title, "Jungle P")
        XCTAssertNil(ex4.artist)
        XCTAssertTrue(ex4.candidates.contains(ArtistDatabase.YouTubeTitleArtistCandidate(title: "Jungle P", artist: "One Piece OP / Opening 9")))
        XCTAssertTrue(ex4.candidates.contains(ArtistDatabase.YouTubeTitleArtistCandidate(title: "One Piece OP / Opening 9", artist: "Jungle P")))
        XCTAssertTrue(ex4.candidates.contains(ArtistDatabase.YouTubeTitleArtistCandidate(title: "Jungle P", artist: nil)))

        // Example 5: "WORlD WAR 3" on channel userunkn0wn -> WORlD WAR 3 / Unknown artist + uploader line
        let ex5 = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "WORlD WAR 3",
            rawAuthor: "userunkn0wn"
        )
        XCTAssertEqual(ex5.title, "WORlD WAR 3")
        XCTAssertNil(ex5.artist)
        XCTAssertEqual(ex5.displayArtist, "Unknown artist")
        XCTAssertEqual(ex5.uploader, "userunkn0wn")

        let noMatchItem = MediaItem(
            id: UUID(),
            name: "WORlD WAR 3",
            fileName: "WORlD WAR 3.m4a",
            relativePath: "WORlD WAR 3.m4a",
            metadataTitle: ex5.title,
            artist: ex5.artist,
            uploaderName: ex5.uploader,
            releaseTags: ["(leak)", "[V1]"]
        )
        XCTAssertEqual(noMatchItem.displayTitle, "WORlD WAR 3")
        XCTAssertEqual(noMatchItem.displayArtist, "Unknown artist")
        XCTAssertEqual(noMatchItem.uploaderName, "userunkn0wn")
        XCTAssertEqual(noMatchItem.releaseTags, ["(leak)", "[V1]"])

        // Rule 1 extra labels: Lyric Video, Official Video/Audio/MV, HD/HQ/4K, prod. ..., (leak), [V1]
        let noisy = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "ArtistName - TrackName (leak) [V1] (Official MV) Lyric Video HD 4K prod. ProducerX",
            rawAuthor: "ArtistFanArchive"
        )
        XCTAssertEqual(noisy.title, "TrackName")
        XCTAssertEqual(noisy.artist, "ArtistName")
        XCTAssertEqual(noisy.smallLabels, ["(leak)", "[V1]"])
        XCTAssertEqual(noisy.uploader, "ArtistFanArchive")

        // Rule 2: "Title by Artist" and "Artist 'Title'"
        let byFormat = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "Showtime by Ye Lyrics",
            rawAuthor: "YeLeaks"
        )
        XCTAssertEqual(byFormat.title, "Showtime")
        XCTAssertEqual(byFormat.artist, "Ye")
        XCTAssertEqual(byFormat.uploader, "YeLeaks")

        let quotedFormat = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "Frank Ocean 'TROUBLE' (Official Audio)",
            rawAuthor: "SomeFanChannel"
        )
        XCTAssertEqual(quotedFormat.title, "TROUBLE")
        XCTAssertEqual(quotedFormat.artist, "Frank Ocean")
        XCTAssertEqual(quotedFormat.uploader, "SomeFanChannel")

        // Idioms with "by" like "Stand by Me" are not falsely split.
        let idiom = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "Stand by Me",
            rawAuthor: "userunkn0wn"
        )
        XCTAssertEqual(idiom.title, "Stand by Me")
        XCTAssertNil(idiom.artist)

        // Rule 3: Only "- Topic", VEVO, or artist's official channel sets artist; fan/leak channels remain uploaders.
        let vevo = ArtistDatabase.sanitizeYouTubeTrackDetails(rawTitle: "Pyramids", rawAuthor: "FrankOceanVEVO")
        XCTAssertEqual(vevo.artist, "Frank Ocean")
        XCTAssertNil(vevo.uploader)

        let officialChannel = ArtistDatabase.sanitizeYouTubeTrackDetails(rawTitle: "Nightfall", rawAuthor: "IndieAct Official Channel")
        XCTAssertEqual(officialChannel.artist, "IndieAct")
        XCTAssertNil(officialChannel.uploader)

        let leakOfficial = ArtistDatabase.sanitizeYouTubeTrackDetails(rawTitle: "Showtime", rawAuthor: "Kanye Leaks Official")
        XCTAssertNil(leakOfficial.artist)
        XCTAssertEqual(leakOfficial.uploader, "Kanye Leaks Official")
    }

    func testYouTubeNamingRule4LRCLIBLookupAndRule6WhisperVerification() async {
        // Rule 4: "One Piece OP / Opening 9 - Jungle P" checks (track + artist) both ways, then title-only within 3 s -> "Jungle P" / "5050"
        let details = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "One Piece OP / Opening 9 - Jungle P (unreleased) [V1]",
            rawAuthor: "AnimeUploads"
        )
        XCTAssertEqual(details.smallLabels, ["(unreleased)", "[V1]"])

        final class QueryLog: @unchecked Sendable {
            var queries: [(track: String, artist: String?)] = []
        }
        let queryLog = QueryLog()

        let resolved = await SongIdentificationService.resolveYouTubeCandidatesOnLRCLIB(
            candidates: details.candidates,
            audioDuration: 205.0
        ) { track, artist in
            queryLog.queries.append((track, artist))
            // Ensure (unreleased) and [V1] are omitted from every LRCLIB search.
            XCTAssertFalse(track.lowercased().contains("unreleased"))
            XCTAssertFalse(track.lowercased().contains("v1"))
            if artist == nil && track == "Jungle P" {
                return [
                    // Outside 3 s tolerance (5.0 s off): must be ignored even if earlier.
                    SongIdentificationService.LRCLIBTrackRow(
                        trackName: "Jungle P",
                        artistName: "Wrong Duration Cover",
                        albumName: nil,
                        duration: 210.0,
                        isSynced: true
                    ),
                    // Within 3 s tolerance (0.6 s off): must be selected with LRCLIB's exact track & artist names.
                    SongIdentificationService.LRCLIBTrackRow(
                        trackName: "Jungle P",
                        artistName: "5050",
                        albumName: "One Piece",
                        duration: 205.6,
                        isSynced: true
                    )
                ]
            }
            return []
        }

        XCTAssertEqual(resolved?.title, "Jungle P")
        XCTAssertEqual(resolved?.artist, "5050")
        XCTAssertGreaterThanOrEqual(queryLog.queries.count, 3)
        // First two searches are track + artist orientations, followed by title-only "Jungle P".
        XCTAssertNotNil(queryLog.queries[0].artist)
        XCTAssertNotNil(queryLog.queries[1].artist)
        XCTAssertEqual(queryLog.queries.last?.track, "Jungle P")
        XCTAssertNil(queryLog.queries.last?.artist)

        // Rule 6: Once Whisper listens (>= 30 words), wrong candidate fails < 0.50 coverage and matching replacement wins.
        let heardSentence = """
        stand up for the grand line pirate crew sailing across every ocean wave tonight
        freedom rings when the sunny ship sets sail under golden skies and open seas
        we run together through the storm never backing down from any fight ahead
        """
        let heardWords = heardSentence
            .split(whereSeparator: \.isWhitespace)
            .enumerated()
            .map { idx, tok in
                HeardWord(token: SongAudioListener.normalizeToken(String(tok)), rawText: String(tok), time: Double(idx) * 0.4, endTime: Double(idx) * 0.4 + 0.3)
            }
        let wrongCand = ResolvedTrackLyrics(
            cacheKey: "wrong",
            trackTitle: "Jungle P",
            artistName: "Wrong Act",
            isTimeSynced: true,
            sourceLabel: "Synced Lyrics",
            attributionText: "Time-synced via LRCLIB",
            syncedOffsetSeconds: 0,
            expectedDurationSeconds: 205.0,
            lines: [
                SyncedLyricLine(startTime: 1, endTime: 5, text: "different words entirely about city traffic and midnight rain", words: [], isInstrumentalBreak: false)
            ]
        )
        let rightCand = ResolvedTrackLyrics(
            cacheKey: "right",
            trackTitle: "Jungle P",
            artistName: "5050",
            isTimeSynced: true,
            sourceLabel: "Synced Lyrics",
            attributionText: "Time-synced via LRCLIB",
            syncedOffsetSeconds: 0,
            expectedDurationSeconds: 205.4,
            lines: [
                SyncedLyricLine(startTime: 1, endTime: 6, text: "stand up for the grand line pirate crew sailing across every ocean wave tonight", words: [], isInstrumentalBreak: false),
                SyncedLyricLine(startTime: 7, endTime: 12, text: "freedom rings when the sunny ship sets sail under golden skies and open seas", words: [], isInstrumentalBreak: false)
            ]
        )
        XCTAssertLessThan(SyncedLyricsService.heardWordsCoverage(lyrics: wrongCand, heard: heardWords), 0.50)
        XCTAssertGreaterThanOrEqual(SyncedLyricsService.heardWordsCoverage(lyrics: rightCand, heard: heardWords), 0.50)

        let selected = await SyncedLyricsService.shared.selectVerifiedCandidateOffMain(
            from: [wrongCand, rightCand],
            targetTitle: "Jungle P",
            targetArtist: "",
            targetDuration: 205.0,
            heard: heardWords,
            isNonEnglish: false,
            englishASROnForeignTrack: false
        )
        XCTAssertEqual(selected?.lyrics.artistName, "5050")
    }

    func testAsymmetricDashSplittingYouTubeAndTrackHints() {
        let missingRightSpace = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "selfish -ye",
            rawAuthor: "reallycool"
        )
        XCTAssertEqual(missingRightSpace.title, "selfish")
        XCTAssertEqual(missingRightSpace.artist, "Ye")
        XCTAssertEqual(missingRightSpace.uploader, "reallycool")

        let missingLeftSpace = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "selfish- ye",
            rawAuthor: "reallycool"
        )
        XCTAssertEqual(missingLeftSpace.title, "selfish")
        XCTAssertEqual(missingLeftSpace.artist, "Ye")
        XCTAssertEqual(missingLeftSpace.uploader, "reallycool")

        let hintParsed = ArtistDatabase.parseTrackHints(
            rawTitle: "selfish -ye",
            rawArtistTag: "reallycool"
        )
        XCTAssertEqual(hintParsed.songTitle, "selfish")
        XCTAssertEqual(hintParsed.artistHint, "Ye")

        let hyphenatedWord = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "Spider-Man",
            rawAuthor: "userunkn0wn"
        )
        XCTAssertEqual(hyphenatedWord.title, "Spider-Man")
        XCTAssertNil(hyphenatedWord.artist)
        XCTAssertEqual(hyphenatedWord.uploader, "userunkn0wn")
    }

    func testSongIdentificationMatchScoreDurationAndAuthorityGuards() {
        let titleOnlyClaim = SongIdentificationService.Candidate(
            title: "Selfish",
            artist: "",
            sourceName: "Video title (title only)"
        )
        XCTAssertNotNil(SongIdentificationService.matchScore(
            claim: titleOnlyClaim,
            title: "Selfish",
            artist: "Slum Village",
            duration: 182.8,
            localDuration: 180.0
        ))
        XCTAssertNil(SongIdentificationService.matchScore(
            claim: titleOnlyClaim,
            title: "Selfish",
            artist: "Slum Village",
            duration: 184.5,
            localDuration: 180.0
        ))

        let videoTitleClaim = SongIdentificationService.Candidate(
            title: "Selfish",
            artist: "Ye",
            sourceName: "Video title"
        )
        XCTAssertNotNil(SongIdentificationService.matchScore(
            claim: videoTitleClaim,
            title: "Selfish",
            artist: "Ye",
            duration: 190.0,
            localDuration: 180.0
        ))
        XCTAssertNil(SongIdentificationService.matchScore(
            claim: videoTitleClaim,
            title: "Selfish",
            artist: "Ye",
            duration: 200.0,
            localDuration: 180.0
        ))

        let artTrackClaim = SongIdentificationService.Candidate(
            title: "Selfish",
            artist: "Ye",
            sourceName: "YouTube Art Track"
        )
        XCTAssertNotNil(SongIdentificationService.matchScore(
            claim: artTrackClaim,
            title: "Selfish",
            artist: "Ye",
            duration: 210.0,
            localDuration: 180.0
        ))
        XCTAssertNil(SongIdentificationService.matchScore(
            claim: artTrackClaim,
            title: "Selfish",
            artist: "Ye",
            duration: 230.0,
            localDuration: 180.0
        ))

        XCTAssertTrue(SongIdentificationService.isAuthoritativeSource("Spotify playlist + iTunes"))
        XCTAssertTrue(SongIdentificationService.isAuthoritativeSource("Apple Music playlist + Deezer"))
        XCTAssertTrue(SongIdentificationService.isAuthoritativeSource("YouTube Art Track + iTunes"))
        XCTAssertFalse(SongIdentificationService.isAuthoritativeSource("Video title + iTunes"))
        XCTAssertFalse(SongIdentificationService.isAuthoritativeSource("YouTube Description"))
        XCTAssertFalse(SongIdentificationService.isAuthoritativeSource("YouTube Music info"))

        XCTAssertTrue(SongIdentificationService.shouldDropMatchOnWhisperRejection(
            isTitleOnlyGuess: false,
            source: "Video title + iTunes",
            isNonEnglishTrack: false,
            englishASROnForeignTrack: false
        ))
        XCTAssertFalse(SongIdentificationService.shouldDropMatchOnWhisperRejection(
            isTitleOnlyGuess: false,
            source: "YouTube Art Track + iTunes",
            isNonEnglishTrack: false,
            englishASROnForeignTrack: false
        ))
        XCTAssertFalse(SongIdentificationService.shouldDropMatchOnWhisperRejection(
            isTitleOnlyGuess: false,
            source: "Video title + iTunes",
            isNonEnglishTrack: true,
            englishASROnForeignTrack: true
        ))
    }

    func testWebMediaDownloaderPrioritizesAudioOnlyWithoutDroppingFallbacks() {
        let hls = DetectedBrowserMedia(url: URL(string: "https://example.com/master.m3u8")!, isHLS: true, isAudio: false)
        let muxed = DetectedBrowserMedia(url: URL(string: "https://example.com/video.mp4")!, isHLS: false, isAudio: false)
        let paired = DetectedBrowserMedia(
            url: URL(string: "https://example.com/video_only.mp4")!,
            pairedAudioURL: URL(string: "https://example.com/audio_only.m4a")!,
            isHLS: false,
            isAudio: false
        )
        let directAudio = DetectedBrowserMedia(url: URL(string: "https://example.com/direct.m4a")!, isHLS: false, isAudio: true)

        let prioritized = WebMediaDownloader.prioritizeCandidatesForImport(
            [hls, muxed, paired, directAudio],
            preferAudioOnly: true
        )
        XCTAssertEqual(prioritized.map { $0.url.lastPathComponent }, ["direct.m4a", "video_only.mp4", "video.mp4", "master.m3u8"])

        let unchanged = WebMediaDownloader.prioritizeCandidatesForImport(
            [hls, muxed, paired, directAudio],
            preferAudioOnly: false
        )
        XCTAssertEqual(unchanged.map { $0.url.lastPathComponent }, ["master.m3u8", "video.mp4", "video_only.mp4", "direct.m4a"])
    }

    @MainActor
    func testMediaManagerExistingMediaItemByVideoIDIndexLifecycle() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_vid_\(UUID().uuidString).m4a")
        try Data("test-audio-bytes".utf8).write(to: tempURL)

        let firstID = "vidA_\(UUID().uuidString)"
        let secondID = "vidB_\(UUID().uuidString)"
        guard let imported = MediaManager.shared.fastImportDownloadedFile(
            from: tempURL,
            preferredFileName: "Selfish_Ye_\(UUID().uuidString).m4a",
            title: "selfish",
            artist: "Ye",
            uploaderName: "reallycool",
            durationSeconds: 180,
            sourceVideoID: firstID,
            playlistID: nil,
            enqueueSongID: false,
            flushState: false
        ) else {
            try? FileManager.default.removeItem(at: tempURL)
            XCTFail("Expected fastImportDownloadedFile to succeed for test file")
            return
        }
        defer { MediaManager.shared.delete(imported) }

        XCTAssertEqual(MediaManager.shared.existingMediaItem(forVideoID: firstID)?.relativePath, imported.relativePath)

        MediaManager.shared.setSourceVideoID(secondID, for: imported)
        XCTAssertNil(MediaManager.shared.existingMediaItem(forVideoID: firstID))
        XCTAssertEqual(MediaManager.shared.existingMediaItem(forVideoID: secondID)?.relativePath, imported.relativePath)

        MediaManager.shared.delete(imported)
        XCTAssertNil(MediaManager.shared.existingMediaItem(forVideoID: secondID))
    }

    func testYouTubeNamingPromptMultilingualAndChannelCases() {
        let cases: [(title: String, channel: String?, expTitle: String, expArtist: String, expUploader: String?)] = [
            ("SHOWTIME - YE (KANYE WEST)", "Tudor Tudor", "SHOWTIME", "Ye", "Tudor Tudor"),
            ("周杰倫 Jay Chou【稻香 Rice Field】-Official Music Video", "周杰倫 Jay Chou", "稻香", "Jay Chou", nil),
            ("Full Audio: Tujhe Kitna Chahne Lage | Kabir Singh | Mithoon Feat. Arijit Singh | Shahid K, Kiara A", "T-Series", "Tujhe Kitna Chahne Lage", "Arijit Singh", "T-Series"),
            ("[MV] IU(아이유) _ Blueming(블루밍)", "1theK (원더케이)", "Blueming", "IU", "1theK (원더케이)"),
            ("【imase】NIGHT DANCER（Official Audio）", "imase", "NIGHT DANCER", "imase", nil),
            ("スピッツ / チェリー", "spitzclips", "チェリー", "Spitz", "spitzclips"),
            ("Godzilla (feat. Juice WRLD) [Official Audio]", "EminemMusic", "Godzilla", "Eminem", nil),
            ("BTS - Fake Love (Audio)", "Playlist Bts", "Fake Love", "BTS", "Playlist Bts"),
            ("Lag Jaa Gale - Sadhana, Lata Mangeshkar, Woh Kaun Thi Romantic Song", "Ultra Bollywood", "Lag Jaa Gale", "Lata Mangeshkar", "Ultra Bollywood"),
            ("米津玄師 - 感電   Kenshi Yonezu - KANDEN", "Kenshi Yonezu  米津玄師", "感電", "Kenshi Yonezu", nil),
            ("【第75回NHK紅白歌合戦 歌唱曲】踊り子 / Vaundy：MUSIC VIDEO", "Vaundy", "踊り子", "Vaundy", nil),
            ("(G)I-DLE Queencard Lyrics ((여자)아이들 퀸카 가사) (Color Coded Lyrics)", "Jaeguchi", "Queencard", "(G)I-DLE", "Jaeguchi")
        ]

        for c in cases {
            let res = ArtistDatabase.sanitizeYouTubeTrackDetails(rawTitle: c.title, rawAuthor: c.channel)
            XCTAssertEqual(res.title, c.expTitle, "Title mismatch for '\(c.title)'")
            XCTAssertEqual(res.artist, c.expArtist, "Artist mismatch for '\(c.title)'")
            XCTAssertEqual(res.uploader, c.expUploader, "Uploader mismatch for '\(c.title)'")
        }
    }

    @MainActor
    func testQueueOrderingAfterPathsAndLaunchQueueGuards() throws {
        let mgr = MediaManager.shared
        let savedUpNext = mgr.upNextPaths
        let savedManual = mgr.manualQueuePaths
        defer {
            mgr.upNextPaths = savedUpNext
            mgr.manualQueuePaths = savedManual
        }

        let dir = FileManager.default.temporaryDirectory
        var urls: [URL] = []
        var imported: [MediaItem] = []
        for idx in 1...3 {
            let url = dir.appendingPathComponent("q_test_\(idx)_\(UUID().uuidString).m4a")
            try Data("audio-\(idx)".utf8).write(to: url)
            urls.append(url)
            if let item = mgr.fastImportDownloadedFile(
                from: url,
                preferredFileName: "QueueTest\(idx)_\(UUID().uuidString).m4a",
                title: "Song \(idx)",
                artist: "Artist",
                uploaderName: nil,
                durationSeconds: 180,
                sourceVideoID: nil,
                playlistID: nil,
                enqueueSongID: false,
                flushState: false
            ) {
                imported.append(item)
            }
        }
        defer {
            for item in imported { mgr.delete(item) }
            for u in urls { try? FileManager.default.removeItem(at: u) }
        }
        XCTAssertEqual(imported.count, 3)
        let a = imported[0]
        let b = imported[1]
        let c = imported[2]

        mgr.upNextPaths = []
        mgr.manualQueuePaths = []

        // Launch queue reconciliation does not stuff arbitrary unqueued library items into upNextPaths.
        mgr.populateLaunchRandomizedQueue()
        XCTAssertTrue(mgr.upNextPaths.isEmpty)

        // Tap-order preservation with afterPaths: A tapped first, B after A, C ahead at front.
        mgr.addToNextPlay(a)
        mgr.addToNextPlay(b, afterPaths: [a.relativePath])
        XCTAssertEqual(mgr.upNextPaths.prefix(2).map { $0 }, [a.relativePath, b.relativePath])
        XCTAssertEqual(mgr.manualQueuePaths.prefix(2).map { $0 }, [a.relativePath, b.relativePath])

        mgr.addToNextPlay(c)
        XCTAssertEqual(mgr.upNextPaths.prefix(3).map { $0 }, [c.relativePath, a.relativePath, b.relativePath])
        XCTAssertEqual(mgr.manualQueuePaths.prefix(3).map { $0 }, [c.relativePath, a.relativePath, b.relativePath])

        // Moving C from index 0 to index 2 keeps manualQueuePaths in lockstep with upNextPaths.
        mgr.moveUpNext(from: IndexSet(integer: 0), to: 3)
        XCTAssertEqual(mgr.upNextPaths.prefix(3).map { $0 }, [a.relativePath, b.relativePath, c.relativePath])
        XCTAssertEqual(mgr.manualQueuePaths.prefix(3).map { $0 }, [a.relativePath, b.relativePath, c.relativePath])
    }

    // MARK: - Discover Queue Stream Prioritization, Proxy Headers, & Remote Fallback Helpers

    func testLocalMediaCacheProxyHeadersMIMEAndHTTPStatus() {
        let nativeHeaders = LocalMediaCacheProxy.sanitizedRequestHeaders([
            "user-agent": "com.google.android.youtube/20.12.4 (Linux; U; Android 14; en_US) gzip",
            "User-Agent": "com.google.android.youtube/20.12.4 (Linux; U; Android 14; en_US) gzip",
            "Referer": "https://m.youtube.com/watch?v=abc123",
            "Origin": "https://m.youtube.com",
            "Cookie": "SAPISID=secret"
        ])
        XCTAssertEqual(nativeHeaders["User-Agent"], "com.google.android.youtube/20.12.4 (Linux; U; Android 14; en_US) gzip")
        XCTAssertNil(nativeHeaders["Referer"])
        XCTAssertNil(nativeHeaders["Origin"])
        XCTAssertNil(nativeHeaders["Cookie"])
        XCTAssertEqual(nativeHeaders["Accept"], "*/*")

        let webHeaders = LocalMediaCacheProxy.sanitizedRequestHeaders([
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0)",
            "Referer": "https://soundcloud.com/datfootdive/friends"
        ])
        XCTAssertEqual(webHeaders["User-Agent"], "Mozilla/5.0 (Windows NT 10.0)")
        XCTAssertEqual(webHeaders["Referer"], "https://soundcloud.com/datfootdive/friends")
        XCTAssertEqual(webHeaders["Accept"], "*/*")

        XCTAssertEqual(
            LocalMediaCacheProxy.inferredMIME(for: URL(string: "https://rr3---sn-a5mekn6k.googlevideo.com/videoplayback?itag=140&mime=audio%2Fmp4&clen=1088000")!),
            "audio/mp4"
        )
        XCTAssertEqual(
            LocalMediaCacheProxy.inferredMIME(for: URL(string: "https://rr3---sn-a5mekn6k.googlevideo.com/videoplayback?itag=251&mime=audio%2Fwebm%3B%20codecs%3D%22opus%22")!),
            "audio/webm"
        )
        XCTAssertEqual(LocalMediaCacheProxy.httpStatusLine(for: 206), "206 Partial Content")
        XCTAssertEqual(LocalMediaCacheProxy.httpStatusLine(for: 200), "200 OK")
        XCTAssertFalse(LocalMediaCacheProxy.httpStatusLine(for: 403).contains("OK"))
    }

    func testFFmpegOptionsAndStreamRoutingHelpers() {
        let ffmpegOpts = MediaManager.resolvedFFmpegOptionValues(headers: [
            "User-Agent": "com.google.ios.youtube/20.11.6",
            "Cookie": "CONSENT=YES",
            "Referer": "https://m.youtube.com/watch?v=test"
        ])
        XCTAssertEqual(ffmpegOpts.userAgent, "com.google.ios.youtube/20.11.6")
        XCTAssertNil(ffmpegOpts.extraHeaders["User-Agent"])
        XCTAssertNil(ffmpegOpts.extraHeaders["Cookie"])
        XCTAssertNil(ffmpegOpts.extraHeaders["Referer"])
        XCTAssertEqual(ffmpegOpts.extraHeaders["Accept"], "*/*")

        XCTAssertTrue(MediaManager.isFFmpegPreferredRemoteStream(
            url: URL(string: "https://rr1.googlevideo.com/videoplayback?mime=audio%2Fwebm&itag=251")!,
            isVideo: false
        ))
        XCTAssertFalse(MediaManager.isFFmpegPreferredRemoteStream(
            url: URL(string: "https://rr1.googlevideo.com/videoplayback?mime=audio%2Fmp4&itag=140")!,
            isVideo: false
        ))
        XCTAssertFalse(MediaManager.isFFmpegPreferredRemoteStream(
            url: URL(string: "https://manifest.googlevideo.com/api/manifest/hls_variant/file/index.m3u8")!,
            isVideo: true
        ))
        XCTAssertFalse(MediaManager.shouldPassAVAssetHeaders(
            playURL: URL(string: "http://127.0.0.1:54321/proxy?url=https%3A%2F%2Fexample.com")!,
            originalURL: URL(string: "https://example.com")!
        ))
        XCTAssertTrue(MediaManager.shouldPassAVAssetHeaders(
            playURL: URL(string: "https://manifest.googlevideo.com/index.m3u8")!,
            originalURL: URL(string: "https://manifest.googlevideo.com/index.m3u8")!
        ))
    }

    func testDiscoverQueuePrioritizedPlayableStreamsAndNetworkAwarePrefetch() {
        let umpURL = URL(string: "https://rr1.googlevideo.com/videoplayback?ump=1&itag=140")!
        let webmAudioURL = URL(string: "https://rr1.googlevideo.com/videoplayback?mime=audio%2Fwebm&itag=251&range=0-999")!
        let hdMP4URL = URL(string: "https://rr1.googlevideo.com/videoplayback?mime=video%2Fmp4&itag=22&rbuf=1")!
        let sdMP4URL = URL(string: "https://rr1.googlevideo.com/videoplayback?mime=video%2Fmp4&itag=18&rn=3")!
        let hlsURL = URL(string: "https://manifest.googlevideo.com/api/manifest/hls_playlist/index.m3u8")!
        let pairedVideoURL = URL(string: "https://rr1.googlevideo.com/videoplayback?mime=video%2Fmp4&itag=137")!
        let pairedAudioURL = URL(string: "https://rr1.googlevideo.com/videoplayback?mime=audio%2Fmp4&itag=140&range=0-512")!

        let raw: [DetectedBrowserMedia] = [
            DetectedBrowserMedia(url: umpURL, isHLS: false, isAudio: true, qualityLabel: "UMP"),
            DetectedBrowserMedia(url: webmAudioURL, isHLS: false, isAudio: true, qualityLabel: "Opus"),
            DetectedBrowserMedia(url: hlsURL, isHLS: true, isAudio: false, qualityLabel: "HLS"),
            DetectedBrowserMedia(url: hdMP4URL, isHLS: false, isAudio: false, qualityLabel: "720p MP4"),
            DetectedBrowserMedia(url: sdMP4URL, isHLS: false, isAudio: false, qualityLabel: "360p MP4"),
            DetectedBrowserMedia(url: pairedVideoURL, pairedAudioURL: pairedAudioURL, isHLS: false, isAudio: false, qualityLabel: "1080p")
        ]

        let songOrder = DiscoverQueueService.prioritizedPlayableStreams(from: raw, preferVideo: false)
        XCTAssertFalse(songOrder.contains { $0.url.absoluteString.contains("ump=1") })
        XCTAssertEqual(songOrder.count, 5)
        // Native unwrapped M4A audio first, then fast 360p MP4, 720p MP4, HLS, and WebM/Opus last.
        XCTAssertTrue(songOrder[0].isAudio)
        XCTAssertEqual(songOrder[0].url.absoluteString, "https://rr1.googlevideo.com/videoplayback?mime=audio%2Fmp4&itag=140")
        XCTAssertEqual(songOrder[1].qualityLabel, "360p MP4")
        XCTAssertEqual(songOrder[2].qualityLabel, "720p MP4")
        XCTAssertTrue(songOrder[3].isHLS)
        XCTAssertEqual(songOrder[4].qualityLabel, "Opus")

        let videoOrder = DiscoverQueueService.prioritizedPlayableStreams(from: raw, preferVideo: true)
        XCTAssertEqual(videoOrder[0].qualityLabel, "720p MP4")
        XCTAssertEqual(videoOrder[1].qualityLabel, "360p MP4")
        XCTAssertTrue(videoOrder[2].isHLS)
        XCTAssertTrue(videoOrder[3].isAudio)

        let now = Date()
        XCTAssertTrue(DiscoverQueueService.prefetchIsUsable(cachedAt: now.addingTimeInterval(-60), cachedPathGeneration: 4, currentPathGeneration: 4, now: now))
        // Changing network path (e.g. Wi-Fi -> 5G) must immediately invalidate cached IP-locked streams.
        XCTAssertFalse(DiscoverQueueService.prefetchIsUsable(cachedAt: now.addingTimeInterval(-60), cachedPathGeneration: 4, currentPathGeneration: 5, now: now))
        XCTAssertFalse(DiscoverQueueService.prefetchIsUsable(cachedAt: now.addingTimeInterval(-25 * 60), cachedPathGeneration: 4, currentPathGeneration: 4, now: now))
    }

    func testYouTubeNamingAll197RealLibraryCasesOffline() {
        let cases: [(Int, String, String, Double, String, [String], String)] = [
            (0, "Ye - Showtime - by reallycool83 or Some Kanye Lover idk", "Pixion", 146.0, "Ye", ["Kanye West"], "Showtime"),
            (1, "TROUBLE - Frank Ocean Lyrics", "praezone", 158.1, "Frank Ocean", [], "Trouble"),
            (2, "SHOWTIME - YE (KANYE WEST)", "Tudor Tudor", 195.1, "Ye", ["Kanye West"], "Showtime"),
            (3, "King Gnu - 白日", "King Gnu official YouTube channel", 279.5, "King Gnu", [], "白日"),
            (4, "【Ado】うっせぇわ", "Ado", 202.8, "Ado", [], "うっせぇわ"),
            (5, "YOASOBI「群青」Official Music Video", "YOASOBI", 262.2, "YOASOBI", [], "群青"),
            (6, "米津玄師  Kenshi Yonezu  - Lemon", "Kenshi Yonezu  米津玄師", 274.3, "Kenshi Yonezu", [], "Lemon"),
            (7, "Creepy Nuts｢Bling-Bang-Bang-Born｣ × TV Anime｢マッシュル-MASHLE-｣ Collaboration Music Video #BBBBダンス", "Creepy Nuts", 172.3, "Creepy Nuts", [], "Bling-Bang-Bang-Born"),
            (8, "恋", "星野源 Gen Hoshino - Topic", 251.3, "Hoshino Gen", [], "恋"),
            (9, "スピッツ / チェリー", "spitzclips", 263.2, "Spitz", [], "チェリー"),
            (10, "【Ado】新時代 (ウタ from ONE PIECE FILM RED)", "Ado", 237.3, "Ado", [], "新時代"),
            (11, "LiSA 『炎』 -MUSiC CLiP-", "LiSA Official YouTube", 301.5, "LiSA", [], "炎"),
            (12, "夜に駆ける", "YOASOBI - Topic", 261.0, "YOASOBI", [], "夜に駆ける"),
            (13, "YOASOBI「アイドル」 Official Music Video", "YOASOBI", 225.8, "YOASOBI", [], "アイドル"),
            (14, "Official髭男dism - Subtitle [Official Audio]", "Official髭男dism", 305.5, "Official髭男dism", [], "Subtitle"),
            (15, "米津玄師 Kenshi Yonezu - KICKBACK", "Kenshi Yonezu  米津玄師", 227.3, "Kenshi Yonezu", [], "KICK BACK"),
            (16, "米津玄師 - 感電   Kenshi Yonezu - KANDEN", "Kenshi Yonezu  米津玄師", 292.8, "Kenshi Yonezu", [], "感電"),
            (17, "King Gnu - 一途", "King Gnu official YouTube channel", 190.3, "King Gnu", [], "一途"),
            (18, "【Ado】 唱", "Ado", 189.4, "Ado", [], "唱"),
            (19, "【第75回NHK紅白歌合戦 歌唱曲】踊り子 / Vaundy：MUSIC VIDEO", "Vaundy", 245.4, "Vaundy", [], "踊り子"),
            (20, "Mrs. GREEN APPLE – 「青と夏」 Official Lyric Video", "Mrs. GREEN APPLE", 273.1, "Mrs. GREEN APPLE", [], "青と夏"),
            (21, "Mrs. GREEN APPLE「ライラック」Official Music Video", "Mrs. GREEN APPLE", 303.4, "Mrs. GREEN APPLE", [], "ライラック"),
            (22, "Fujii Kaze - Shinunoga E-Wa (Not a MV)", "Fujii Kaze", 191.4, "Fujii Kaze", [], "死ぬのがいいわ"),
            (23, "Fujii Kaze - Kirari (Official Video)", "Fujii Kaze", 240.5, "Fujii Kaze", [], "きらり"),
            (24, "Aimer 『カタオモイ』MUSIC VIDEO（FULL ver.）", "Aimer Official YouTube Channel", 221.1, "Aimer", [], "カタオモイ"),
            (25, "紅蓮華", "LiSA Official YouTube", 237.3, "LiSA", [], "紅蓮華"),
            (26, "RADWIMPS - 前前前世 [original ver.] [Official Music Video]", "RADWIMPS", 284.4, "RADWIMPS", [], "前前前世"),
            (27, "廻廻奇譚 - Eve CGMV(Adam by Eve ver.)", "Eve", 220.1, "Eve", [], "廻廻奇譚"),
            (28, "なとり - Overdose", "なとり / natori", 193.2, "Natori", [], "Overdose"),
            (29, "【imase】NIGHT DANCER（Official Audio）", "imase", 211.0, "imase", [], "NIGHT DANCER"),
            (30, "【English Lyric Video】Creepy Nuts - Otonoke", "Creepy Nuts", 186.9, "Creepy Nuts", [], "オトノケ"),
            (31, "ずっと真夜中でいいのに。『秒針を噛む』MV (ZUTOMAYO – Byoushinwo Kamu)", "ずっと真夜中でいいのに。 ZUTOMAYO", 272.1, "ずっと真夜中でいいのに。", [], "秒針を噛む"),
            (32, "宇多田ヒカル - First Love", "HikaruUtadaVEVO", 257.6, "Hikaru Utada", [], "First Love"),
            (33, "TIAGO IORC - Amei Te Ver (Clipe Oficial)", "TIAGO IORC", 262.8, "Tiago Iorc", [], "Amei Te Ver"),
            (34, "Jorge & Mateus - Propaganda [Terra Sem CEP] (Vídeo Oficial)", "Jorge & Mateus Oficial", 139.4, "Jorge & Mateus", [], "Propaganda"),
            (35, "\"Ainda Bem\"  Marisa Monte - Clipe Oficial", "MARISAMONTE", 225.0, "Marisa Monte", [], "Ainda Bem"),
            (36, "Pitty - Me Adora (Clipe Oficial)", "Pitty", 273.4, "Pitty", [], "Me Adora"),
            (37, "Marília Mendonça - Infiel (Vídeo Oficial)", "Marília Mendonça", 209.1, "Marília Mendonça", [], "Infiel"),
            (38, "TIAGO IORC - Coisa Linda", "TIAGO IORC", 177.0, "Tiago Iorc", [], "Coisa Linda"),
            (39, "Jorge & Mateus - Sosseguei (Como Sempre Feito Nunca) [Vídeo Oficial]", "Jorge & Mateus Oficial", 197.6, "Jorge & Mateus", [], "Sosseguei"),
            (40, "Gusttavo Lima - Balada Boa - [DVD Gusttavo Lima e Você] - (Clipe Oficial)", "Gusttavo Lima Oficial", 203.7, "Gusttavo Lima", [], "Balada"),
            (41, "Show das Poderosas (Batutinha DJ - Radio Edit)", "Anitta", 140.9, "Anitta", [], "Show das Poderosas"),
            (42, "LUDMILLA - Rainha da Favela (Official Music Video)", "LUDMILLA", 200.3, "Ludmilla", [], "Rainha da Favela"),
            (43, "Amor I Love You (Clipe Oficial) - Marisa Monte", "MARISAMONTE", 208.9, "Marisa Monte", [], "Amor I Love You"),
            (44, "Gostava Tanto De Você", "Tim Maia", 256.4, "Tim Maia", [], "Gostava Tanto de Você"),
            (45, "Cássia Eller - Malandragem (Lyric)", "Cássia Eller", 247.1, "Cássia Eller", [], "Malandragem"),
            (46, "Pais E Filhos", "Legião Urbana", 308.8, "Legião Urbana", [], "Pais e Filhos"),
            (47, "Linterna De Los Afiebrados (Lanterna Dos Afogados)", "Os Paralamas do Sucesso", 189.9, "Os Paralamas do Sucesso", [], "Lanterna dos Afogados"),
            (48, "Charlie Brown Jr. - Só Os Loucos Sabem (Video Clipe)", "Charlie Brown Jr.", 205.8, "Charlie Brown Jr.", [], "Só os Loucos Sabem"),
            (49, "Seu Jorge - Burguesinha", "Seu Jorge", 310.0, "Seu Jorge", [], "Burguesinha"),
            (50, "Melim - Ouvi Dizer", "Melim", 228.0, "Melim", [], "Ouvi Dizer"),
            (51, "IZA - Pesadão (Participação especial Marcelo Falcão)", "IZA", 200.2, "Iza", [], "Pesadão"),
            (52, "Amar pelos Dois", "Salvador Sobral", 187.1, "Salvador Sobral", [], "Amar pelos Dois"),
            (53, "NewJeans (뉴진스) 'Hype Boy' Dance Practice", "NewJeans", 178.7, "NewJeans", [], "Hype Boy"),
            (54, "IVE 아이브 'LOVE DIVE' MV", "STARSHIP", 179.0, "IVE", [], "LOVE DIVE"),
            (55, "BIGBANG - 뱅뱅뱅 (BANG BANG BANG) M/V", "BIGBANG", 229.8, "BIGBANG", [], "뱅뱅뱅"),
            (56, "NewJeans (뉴진스) 'Ditto' Performance Video", "NewJeans", 189.1, "NewJeans", [], "Ditto"),
            (57, "02. I AM", "IVE", 183.9, "IVE", [], "I AM"),
            (58, "周杰倫 Jay Chou【稻香 Rice Field】-Official Music Video", "周杰倫 Jay Chou", 223.8, "Jay Chou", [], "稻香"),
            (59, "G.E.M.【光年之外 LIGHT YEARS AWAY 】MV (電影《太空潛航者 Passengers》中文主題曲) [HD] 鄧紫棋", "GEM鄧紫棋", 235.6, "G.E.M.", [], "光年之外"),
            (60, "倔強", "Mayday - Topic", 313.7, "Mayday", [], "倔強"),
            (61, "周杰倫 Jay Chou【晴天 Sunny Day】-Official Music Video", "周杰倫 Jay Chou", 318.3, "Jay Chou", [], "晴天"),
            (62, "周杰倫 Jay Chou【七里香 Orange Jasmine】-Official Music Video", "周杰倫 Jay Chou", 303.9, "Jay Chou", [], "七里香"),
            (63, "Bubble (G.E.M. Version)", "GEM鄧紫棋", 258.3, "G.E.M.", [], "泡沫"),
            (64, "突然好想你", "Mayday - Topic", 237.7, "Mayday", [], "突然好想你"),
            (65, "富士山下", "Eason Chan", 259.1, "Eason Chan", [], "富士山下"),
            (66, "月亮代表我的心", "鄧麗君 Teresa Teng テレサ・テン", 208.4, "Teresa Teng", [], "月亮代表我的心"),
            (67, "王菲 - 紅豆", "Faye Wong Official Channel 王菲 官方頻道", 259.6, "Faye Wong", [], "紅豆"),
            (68, "Eminem - Rap God (Audio)", "EminemMusic", 366.4, "Eminem", [], "Rap God"),
            (69, "HUMBLE - Kendrick Lamar (DAMN)", "Kendrick Lamar Spotlight", 177.1, "Kendrick Lamar", [], "HUMBLE."),
            (70, "Billie Eilish - bad guy (with Justin Bieber) [Audio]", "Billie Eilish", 194.9, "Billie Eilish", [], "bad guy"),
            (71, "Metallica: Enter Sandman (Remastered) (Audio Preview)", "Metallica", 331.6, "Metallica", [], "Enter Sandman"),
            (72, "Godzilla (feat. Juice WRLD) [Official Audio]", "EminemMusic", 210.9, "Eminem", [], "Godzilla"),
            (73, "DNA.", "Kendrick Lamar", 185.9, "Kendrick Lamar", [], "DNA."),
            (74, "Look At Me Now (Explicit)", "Chris Brown - Topic", 224.0, "Busta Rhymes", [], "Look at Me Now"),
            (75, "Travis Scott - SICKO MODE (Official Video) ft. Drake", "Travis Scott", 323.0, "Travis Scott", [], "SICKO MODE"),
            (76, "Ultimate", "Denzel Curry", 190.0, "Denzel Curry", [], "ULTIMATE"),
            (77, "System Of A Down - Chop Suey! (Official HD Video)", "System Of A Down", 208.7, "System of a Down", [], "Chop Suey!"),
            (78, "Faint", "Linkin Park", 162.7, "Linkin Park", [], "Faint"),
            (79, "Slipknot - Duality [OFFICIAL VIDEO] [HD]", "Slipknot", 214.6, "Slipknot", [], "Duality"),
            (80, "Rage Against The Machine - Killing In The Name (Official HD Video)", "Rage Against the Machine", 313.9, "Rage Against the Machine", [], "Killing in the Name"),
            (81, "Rammstein - Du Hast (Official 4K Video)", "Rammstein Official", 235.1, "Rammstein", [], "Du hast"),
            (82, "Herbert Grönemeyer - Mensch (offizielles Musikvideo)", "Herbert Grönemeyer", 240.4, "Herbert Grönemeyer", [], "Mensch"),
            (83, "Haus am See", "Pierre Baigorry - Topic", 214.5, "Peter Fox", [], "Haus am See"),
            (84, "CRO - EASY (Re-Recorded)", "CRO", 173.4, "Cro", [], "Easy"),
            (85, "Mark Forster - Chöre (Willkommen bei den Hartmanns Version)", "MarkForsterVEVO", 208.8, "Mark Forster", [], "Chöre"),
            (86, "Barfuß am Klavier", "AnnenMayKantereit - Topic", 195.4, "AnnenMayKantereit", [], "Barfuß am Klavier"),
            (87, "Tim Bendzko - Nur Noch Kurz Die Welt Retten (Offizielles Video)", "Tim Bendzko", 191.0, "Tim Bendzko", [], "Nur noch kurz die Welt retten"),
            (88, "Helene Fischer | Atemlos durch die Nacht", "Helene Fischer (Official)", 217.3, "Helene Fischer", [], "Atemlos durch die Nacht"),
            (89, "Das Beste", "Silbermond - Topic", 284.5, "Silbermond", [], "Das Beste"),
            (90, "Gewinner (Remastered 2014)", "Clueso - Topic", 226.8, "Clueso", [], "Gewinner"),
            (91, "Wie soll ein Mensch das ertragen", "Philipp Poisel - Topic", 303.1, "Philipp Poisel", [], "Wie soll ein Mensch das ertragen"),
            (92, "Tum Hi Ho", "Arijit Singh - Topic", 262.4, "Arijit Singh", [], "Tum Hi Ho"),
            (93, "Channa Mereya", "Arijit Singh - Topic", 289.9, "Arijit Singh", [], "Channa Mereya"),
            (94, "Pal Pal Dil Ke Paas | Lyrics | Kishore Kumar | Audio | Old Songs | MP3", "Kishore Kumar & M. Rafi", 329.6, "Kishore Kumar", [], "Pal Pal Dil Ke Paas"),
            (95, "Maan Meri Jaan | Official Music Video | Champagne Talk | King", "King", 258.4, "King", [], "Maan Meri Jaan"),
            (96, "Juanes - La Camisa Negra (Audio)", "JuanesVEVO", 216.8, "Juanes", [], "La Camisa Negra"),
            (97, "ROSALÍA - MALAMENTE  (Cap.1: Augurio)", "ROSALÍA", 168.1, "Rosalía", [], "Malamente"),
            (98, "Rayando el Sol", "Maná - Topic", 251.1, "Maná", [], "Rayando el Sol"),
            (99, "Soda Stereo - De Música Ligera (Audio)", "SodaStereoVEVO", 212.8, "Soda Stereo", [], "De Música Ligera"),
            (100, "Camilo - Vida de Rico (Official Video)", "CamiloVEVO", 189.7, "Camilo", [], "Vida de Rico"),
            (101, "KAROL G - Provenza (Official Video)", "KarolGVEVO", 226.4, "Karol G", [], "Provenza"),
            (102, "Eminem - Lose Yourself", "EminemMusic", 327.6, "Eminem", [], "Lose Yourself"),
            (103, "Eminem - Without Me (Official Music Video)", "EminemVEVO", 297.7, "Eminem", [], "Without Me"),
            (104, "Till I Collapse", "Eminem - Topic", 297.8, "Eminem", [], "Till I Collapse"),
            (105, "Eminem - Venom", "EminemVEVO", 295.8, "Eminem", [], "Venom"),
            (106, "m.A.A.d city", "Kendrick Lamar - Topic", 350.1, "Kendrick Lamar", [], "m.A.A.d city"),
            (107, "Alright", "Kendrick Lamar - Topic", 194.5, "Kendrick Lamar", [], "Alright"),
            (108, "Not Like Us", "Kendrick Lamar", 273.4, "Kendrick Lamar", [], "Not Like Us"),
            (109, "J. Cole - MIDDLE CHILD (Official Audio)", "J. Cole", 213.6, "J. Cole", [], "MIDDLE CHILD"),
            (110, "No Role Modelz", "J. Cole - Topic", 292.8, "J. Cole", [], "No Role Modelz"),
            (111, "Nonstop", "Drake - Topic", 238.6, "Drake", [], "Nonstop"),
            (112, "Worldwide Choppers", "Tech N9ne - Topic", 326.4, "Tech N9ne", [], "Worldwide Choppers"),
            (113, "Break Ya Neck", "Busta Rhymes - Topic", 231.3, "Busta Rhymes", [], "Break Ya Neck"),
            (114, "Slow Jamz", "Twista - Topic", 316.1, "Twista", [], "Slow Jamz"),
            (115, "Joyner Lucas - ADHD (official audio)", "Joyner Lucas", 206.0, "Joyner Lucas", [], "ADHD"),
            (116, "NF - Let You Down (Audio)", "NFVEVO", 212.2, "NF", [], "Let You Down"),
            (117, "NF - The Search", "NFVEVO", 291.8, "NF", [], "The Search"),
            (118, "Logic - Homicide ft. Eminem (Official Video)", "LogicVEVO", 432.9, "Logic", [], "Homicide"),
            (119, "Nicki Minaj - Super Bass (Official Audio)", "Nicki M.", 200.1, "Nicki Minaj", [], "Super Bass"),
            (120, "Get Ur Freak On", "Missy \"Misdemeanor\" Elliott - Topic", 211.1, "Missy Elliott", [], "Get Ur Freak On"),
            (121, "B.O.B. (Bombs Over Baghdad)", "OutKast - Topic", 304.3, "OutKast", [], "B.O.B"),
            (122, "Doja Cat - Paint The Town Red (Official Video)", "dojacatVEVO", 296.0, "Doja Cat", [], "Paint The Town Red"),
            (123, "J.I.D - Surround Sound (feat. 21 Savage & Baby Tate) [Official Music Video]", "JIDVEVO", 271.9, "JID", [], "Surround Sound"),
            (124, "Lucid Dreams", "Juice WRLD - Topic", 239.8, "Juice WRLD", [], "Lucid Dreams"),
            (125, "Mac Miller - Self Care", "Mac Miller", 347.3, "Mac Miller", [], "Self Care"),
            (126, "BTS - DNA (Audio)", "Playlist Bts", 223.3, "BTS", [], "DNA"),
            (127, "BTS - Fake Love (Audio)", "Playlist Bts", 242.7, "BTS", [], "FAKE LOVE"),
            (128, "BLACKPINK - ‘뚜두뚜두 (DDU-DU DDU-DU)’ M/V", "BLACKPINK", 215.3, "BLACKPINK", [], "뚜두뚜두"),
            (129, "BLACKPINK - 'How You Like That' M/V", "BLACKPINK", 183.5, "BLACKPINK", [], "How You Like That"),
            (130, "神메뉴 God’s Menu", "Stray Kids - Topic", 167.9, "Stray Kids", [], "神메뉴"),
            (131, "Stray Kids \"MANIAC\" Dance Practice Video (Zombie ver.)", "Stray Kids", 204.0, "Stray Kids", [], "MANIAC"),
            (132, "SEVENTEEN (세븐틴) '손오공' ENG Lyric Video", "HYBE LABELS", 199.5, "SEVENTEEN", [], "손오공"),
            (133, "지코 (ZICO) - 아무노래 (Any song) 안무연습영상｜Dance Practice", "ZICO", 226.0, "ZICO", [], "아무노래"),
            (134, "Gangnam Style (강남스타일)", "Psy - Topic", 219.5, "PSY", [], "강남스타일"),
            (135, "AKMU - '어떻게 이별까지 사랑하겠어, 널 사랑하는 거지(How can I love the heartbreak, you`re the one I love)' M/V", "AKMU", 295.7, "AKMU", [], "어떻게 이별까지 사랑하겠어, 널 사랑하는 거지"),
            (136, "Through the Night (밤편지)", "IU - Topic", 253.3, "IU", [], "밤편지"),
            (137, "Super Shy", "NewJeans - Topic", 154.7, "NewJeans", [], "Super Shy"),
            (138, "aespa 에스파 'Next Level' aespa Company ver. Dance Practice", "aespa", 227.0, "aespa", [], "Next Level"),
            (139, "Emicida - AmarElo (Sample: Belchior - Sujeito de Sorte) part. Majur e Pabllo Vittar", "Emicida", 533.8, "Emicida", [], "AmarElo"),
            (140, "Criolo - Não Existe Amor em SP", "Criolo", 280.8, "Criolo", [], "Não Existe Amor em SP"),
            (141, "MC Kevinho e Wesley Safadão - Olha a Explosão", "Kevinho", 158.0, "MC Kevinho", [], "Olha a Explosão"),
            (142, "Anitta, Mc Zaac, Maejor feat. Tropkillaz & DJ Yuri Martins - Vai Malandra [Official Music Video]", "Anitta", 206.6, "Anitta", [], "Vai Malandra"),
            (143, "Pabllo Vittar - K.O. (Videoclipe Oficial)", "Pabllo Vittar", 167.5, "Pabllo Vittar", [], "K.O."),
            (144, "Gabriel o Pensador - Cachimbo da Paz", "Gabriel o Pensador", 334.0, "Gabriel o Pensador", [], "Cachimbo da Paz"),
            (145, "青花瓷", "Jay Chou - Topic", 238.4, "Jay Chou", [], "青花瓷"),
            (146, "周杰倫 Jay Chou【夜曲 Nocturne】-Official Music Video", "周杰倫 Jay Chou", 233.9, "Jay Chou", [], "夜曲"),
            (147, "周杰倫 Jay Chou【以父之名 In The Name of The Father】-Official Music Video", "周杰倫 Jay Chou", 363.1, "Jay Chou", [], "以父之名"),
            (148, "溫柔 #MaydayBlue20th", "Mayday - Topic", 271.0, "Mayday", [], "温柔"),
            (149, "王力宏 Leehom Wang - 唯一", "leehomwangVEVO", 260.8, "Wang Leehom", [], "唯一"),
            (150, "薛之謙 Joker Xue【演員】Official Music Video", "薛之謙 JokerXue", 298.6, "Joker Xue", [], "演员"),
            (151, "Made in China", "Higher Brothers - Topic", 277.6, "Higher Brothers", [], "Made in China"),
            (152, "ヨルシカ - だから僕は音楽を辞めた (Music Video)", "ヨルシカ / n-buna Official", 246.2, "Yorushika", [], "だから僕は音楽を辞めた"),
            (153, "優里『ドライフラワー』Official Music Video -ディレクターズカットver.-", "優里 Official YouTube Channel", 287.7, "Yuuri", [], "ドライフラワー"),
            (154, "Vitor Kley  - O Sol  (Videoclipe Oficial)", "Midas Music", 215.9, "Vitor Kley", [], "O Sol"),
            (155, "Vitor Kley & Samuel Rosa - A Tal Canção Pra Lua (Microfonado)", "Midas Music", 210.0, "Vitor Kley", [], "A Tal Canção Pra Lua"),
            (156, "Matuê - Kenny G", "30PRAUM", 178.7, "Matuê", [], "Kenny G"),
            (157, "아이유(IU) - 좋은 날 [가사/Lyrics]", "웅키", 235.6, "IU", [], "좋은 날"),
            (158, "aespa 에스파 'Supernova' MV", "SMTOWN", 193.4, "aespa", [], "Supernova"),
            (159, "BTS (방탄소년단) '봄날 (Spring Day)' Official MV", "HYBE LABELS", 328.6, "BTS", [], "봄날"),
            (160, "[MV] IU(아이유) _ Blueming(블루밍)", "1theK (원더케이)", 221.8, "IU", [], "Blueming"),
            (161, "LE SSERAFIM (르세라핌) 'ANTIFRAGILE' OFFICIAL M/V", "HYBE LABELS", 231.8, "LE SSERAFIM", [], "ANTIFRAGILE"),
            (162, "林俊傑 JJ Lin【江南 River South】官方完整版 MV", "太合音樂 Taihe Music-精選", 264.0, "JJ Lin", [], "江南"),
            (163, "Andreas Bourani - Auf Uns (Lyric Video)", "Universal Music Deutschland", 240.1, "Andreas Bourani", [], "Auf uns"),
            (164, "Full Audio: Tujhe Kitna Chahne Lage | Kabir Singh | Mithoon Feat. Arijit Singh | Shahid K, Kiara A", "T-Series", 284.8, "Arijit Singh", [], "Tujhe Kitna Chahne Lage"),
            (165, "Tera Hone Laga Hoon Lyrical - Ajab Prem Ki Ghazab Kahani | Atif Aslam | Ranbir, Katrina K | Pritam", "Tips Official", 298.9, "Atif Aslam", [], "Tera Hone Laga Hoon"),
            (166, "Lag Jaa Gale - Sadhana, Lata Mangeshkar, Woh Kaun Thi Romantic Song", "Ultra Bollywood", 258.8, "Lata Mangeshkar", [], "Lag Jaa Gale"),
            (167, "Raataan Lambiyan – Official Video | Shershaah | Sidharth – Kiara | Tanishk B| Jubin Nautiyal  |Asees", "Sony Music India", 151.3, "Jubin Nautiyal", [], "Raataan Lambiyan"),
            (168, "Tum Se Hi Lyrcial | Jab We Met | Kareena Kapoor, Shahid Kapoor | Pritam | Mohit Chauhan", "T-Series", 339.0, "Mohit Chauhan", [], "Tum Se Hi"),
            (169, "Abhi Mujh Mein Kahin Lyrics | Agneepath |  Sonu Nigam | Hrithik & Priyanka", "Superhit Music", 364.7, "Sonu Nigam", [], "Abhi Mujh Mein Kahin"),
            (170, "Shakira - La Tortura feat. Alejandro Sanz", "Top Squad", 214.8, "Shakira", [], "La Tortura"),
            (171, "¡Corre!", "Jesse & Joy - Topic", 288.7, "Jesse & Joy", [], "¡Corre!"),
            (172, "Lil Wayne - A Milli", "LilWayneVEVO", 245.3, "Lil Wayne", [], "A Milli"),
            (173, "Childish Gambino - This Is America (Official Video)", "ChildishGambinoVEVO", 244.9, "Childish Gambino", [], "This Is America"),
            (174, "BTS (방탄소년단) '피 땀 눈물 (Blood Sweat & Tears)' Official MV", "HYBE LABELS", 363.4, "BTS", [], "피 땀 눈물"),
            (175, "TWICE \"FANCY\" Cute Video", "TWICE", 217.1, "TWICE", [], "FANCY"),
            (176, "Red Velvet Red Flavor Lyrics (레드벨벳 빨간 맛 가사) (Color Coded Lyrics)", "Chaereve", 191.0, "Red Velvet", [], "빨간 맛"),
            (177, "에픽하이(EPIK HIGH) - 우산 (Feat. 윤하) [가사/Lyrics]", "웅키", 302.3, "Epik High", [], "우산"),
            (178, "다이나믹 듀오(Dynamicduo) - '죽일 놈 (Guilty)' M/V", "Amoeba Culture (아메바컬쳐)", 225.0, "Dynamic Duo", [], "죽일 놈"),
            (179, "(여자)아이들((G)I-DLE) - 'TOMBOY' Official Music Video", "i-dle (아이들)", 197.3, "(G)I-DLE", [], "TOMBOY"),
            (180, "헤이즈 (Heize) - 비도 오고 그래서 (You, Clouds, Rain) (Feat. 신용재 (Shin Yong Jae)) MV", "STONE MUSIC", 205.8, "Heize", [], "비도 오고 그래서"),
            (181, "[도깨비 OST Part 4] 크러쉬 (Crush) - Beautiful MV (ENG Sub)", "STONE MUSIC", 227.6, "Crush", [], "Beautiful"),
            (182, "Negro Drama - Nada Como Um Dia Após O Outro Dia (Chora Agora)", "Racionais TV", 413.2, "Racionais MC's", [], "Negro Drama"),
            (183, "Racionais - Sobrevivendo no Inferno - Diário de um Detento", "Racionais TV", 451.7, "Racionais MC's", [], "Diário de um Detento"),
            (184, "MATUÊ - QUER VOAR 🩸", "30PRAUM", 271.0, "Matuê", [], "Quer Voar"),
            (185, "Jão - Idiota (Lyric Video)", "Jão", 181.6, "Jão", [], "Idiota"),
            (186, "Zé Neto e Cristiano - NOTIFICAÇÃO PREFERIDA - #EsqueceOMundoLaFora", "Zé Neto e Cristiano", 188.4, "Zé Neto & Cristiano", [], "Notificação Preferida"),
            (187, "Quero Ser Feliz Também", "Natiruts - Topic", 254.0, "Natiruts", [], "Quero Ser Feliz Também"),
            (188, "Zóio De Lula", "Charlie Brown Jr. - Topic", 252.2, "Charlie Brown Jr.", [], "Zóio de Lula"),
            (189, "蔡依林 Jolin Tsai - 日不落 Sun Will Never Set (華納official 官方完整版MV)", "JOLIN 蔡依林", 221.9, "Jolin Tsai", [], "日不落"),
            (190, "『MV』毛不易Mao Buyi - 消愁 官方高畫質 Official HD MV", "Dreamer Music", 261.4, "Mao Buyi", [], "消愁"),
            (191, "BIGBANG (빅뱅) - 거짓말 [가사/Lyrics]", "웅키", 228.9, "BIGBANG", [], "거짓말"),
            (192, "(G)I-DLE Queencard Lyrics ((여자)아이들 퀸카 가사) (Color Coded Lyrics)", "Jaeguchi", 161.7, "(G)I-DLE", [], "퀸카"),
            (193, "ヨルシカ - ただ君に晴れ (MUSIC VIDEO)", "ヨルシカ / n-buna Official", 199.9, "Yorushika", [], "ただ君に晴れ"),
            (194, "back number - 高嶺の花子さん", "UNIVERSAL MUSIC JAPAN", 127.7, "back number", [], "高嶺の花子さん"),
            (195, "Official髭男dism - Pretender［Official Video］", "Official髭男dism", 335.6, "Official髭男dism", [], "Pretender"),
            (196, "Stray Kids Thunderous Lyrics (스트레이키즈 소리꾼 가사) (Color Coded Lyrics)", "Jaeguchi", 183.9, "Stray Kids", [], "소리꾼")
        ]

        let forbiddenChannels: Set<String> = [
            "tseries", "tipsofficial", "sonymusicindia", "ultrabollywood", "smtown",
            "hybelabels", "1thek원더케이", "dreamermusic", "太合音樂taihemusic精選",
            "midasmusic", "웅키", "jaeguchi", "superhitmusic", "playlistbts",
            "praezone", "pixion", "tudortudor", "starship", "stonemusic",
            "universalmusicdeutschland", "universalmusicjapan", "racionaistv",
            "30praum", "topsquad", "spitzclips", "amoebaculture아메바컬쳐",
            "chaereve"
        ]

        func normKey(_ s: String) -> String {
            let simplified = s.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? s
            let folded = simplified
                .precomposedStringWithCompatibilityMapping
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        }

        func looseMatch(_ actual: String, expected: String, alts: [String] = []) -> Bool {
            let act = normKey(actual)
            if act.isEmpty { return false }
            let targets = ([expected] + alts).map(normKey).filter { !$0.isEmpty }
            let actParts = actual
                .components(separatedBy: CharacterSet(charactersIn: "()[]{}（）【】「」『』/|,&"))
                .map(normKey)
                .filter { !$0.isEmpty }
            for t in targets {
                if act == t || actParts.contains(t) { return true }
                if act.count >= 4 && t.count >= 4 && (act.contains(t) || t.contains(act)) { return true }
            }
            return false
        }

        var passed = 0
        var badChannelLeaks: [String] = []
        var misses: [String] = []

        for (idx, rawTitle, rawChannel, _, expectedArtist, altArtists, expectedTitle) in cases {
            let res = ArtistDatabase.sanitizeYouTubeTrackDetails(rawTitle: rawTitle, rawAuthor: rawChannel)
            let gotArtist = res.artist ?? ""
            let artistNorm = normKey(gotArtist)
            if !artistNorm.isEmpty && forbiddenChannels.contains(artistNorm) {
                badChannelLeaks.append("[\(idx)] leaked channel \(gotArtist) for \(rawTitle)")
            }
            let artistOK = looseMatch(gotArtist, expected: expectedArtist, alts: altArtists)
            let titleOK = looseMatch(res.title, expected: expectedTitle)
            if artistOK && titleOK {
                passed += 1
            } else {
                misses.append("[\(idx)] got=(\(gotArtist) | \(res.title)) exp=(\(expectedArtist) | \(expectedTitle)) raw=(\(rawTitle) // \(rawChannel))")
            }
        }

        print("YouTube 197-case offline benchmark: \(passed)/\(cases.count) matched, channelLeaks=\(badChannelLeaks.count)")
        for miss in misses {
            print("  MISS \(miss)")
        }
        XCTAssertTrue(badChannelLeaks.isEmpty, "Forbidden label/fan channels became artist: \(badChannelLeaks)")
        XCTAssertGreaterThanOrEqual(passed, 180, "Expected at least 180/197 offline matches; got \(passed)/\(cases.count)")
    }

    func testYouTubeScreenshotRegressionsAndUnifiedResolver() async {
        // Strict fan/uploader channel isolation from screenshot regressions
        let missYouSo = await SongIdentificationService.resolveYouTubeTrackName(
            rawTitle: "Miss You So",
            rawChannel: "dopuu",
            allowNetwork: false
        )
        XCTAssertEqual(missYouSo.title, "Miss You So")
        XCTAssertNil(missYouSo.artist)
        XCTAssertEqual(missYouSo.uploader, "dopuu")

        let friendsUploader = await SongIdentificationService.resolveYouTubeTrackName(
            rawTitle: "Friends",
            rawChannel: "datfootdive",
            allowNetwork: false
        )
        XCTAssertEqual(friendsUploader.title, "Friends")
        XCTAssertNil(friendsUploader.artist)
        XCTAssertEqual(friendsUploader.uploader, "datfootdive")

        let friendsTopic = await SongIdentificationService.resolveYouTubeTrackName(
            rawTitle: "Friends",
            rawChannel: "datfootdive - Topic",
            allowNetwork: false
        )
        XCTAssertEqual(friendsTopic.title, "Friends")
        XCTAssertEqual(friendsTopic.artist, "datfootdive")
        XCTAssertNil(friendsTopic.uploader)
        XCTAssertEqual(friendsTopic.nameSource, "Topic channel")

        let brothersProd = await SongIdentificationService.resolveYouTubeTrackName(
            rawTitle: "Kanye West - Brothers (prod. OCEVN)",
            rawChannel: "prod. OCEVN",
            allowNetwork: false
        )
        XCTAssertEqual(brothersProd.title, "Brothers")
        XCTAssertEqual(brothersProd.artist, "Kanye West")
        XCTAssertEqual(brothersProd.uploader, "prod. OCEVN")

        let ww3 = await SongIdentificationService.resolveYouTubeTrackName(
            rawTitle: "WORlD WAR 3",
            rawChannel: "userunkn0wn",
            allowNetwork: false
        )
        XCTAssertEqual(ww3.title, "WORlD WAR 3")
        XCTAssertNil(ww3.artist)
        XCTAssertEqual(ww3.uploader, "userunkn0wn")

        // Provided to YouTube Art-Track description overrides pseudonymous Topic channel
        let artTrack = await SongIdentificationService.resolveYouTubeTrackName(
            rawTitle: "Haus am See",
            rawChannel: "Pierre Baigorry - Topic",
            shortDescription: "Provided to YouTube by Warner Music Group\n\nHaus am See \u{00B7} Peter Fox\n\nStadtaffe",
            allowNetwork: false
        )
        XCTAssertEqual(artTrack.title, "Haus am See")
        XCTAssertEqual(artTrack.artist, "Peter Fox")
        XCTAssertEqual(artTrack.nameSource, "Topic description")
        XCTAssertTrue(artTrack.isVerified)

        // /next JSON parsing: Official Artist badge & carouselLockupRenderer Music cards
        let mockNextBadgeJSON: [String: Any] = [
            "videoSecondaryInfoRenderer": [
                "owner": [
                    "videoOwnerRenderer": [
                        "badges": [
                            ["metadataBadgeRenderer": ["style": "BADGE_STYLE_TYPE_OFFICIAL_ARTIST"]]
                        ]
                    ]
                ]
            ]
        ]
        XCTAssertTrue(SongIdentificationService.hasOfficialArtistBadge(in: mockNextBadgeJSON))

        let mockMusicCardJSON: [String: Any] = [
            "carouselLockupRenderer": [
                "infoRows": [
                    ["infoRowRenderer": ["title": ["simpleText": "Song"], "defaultMetadata": ["simpleText": "Showtime"]]],
                    ["infoRowRenderer": ["title": ["simpleText": "Artist"], "defaultMetadata": ["simpleText": "Ye"]]]
                ]
            ]
        ]
        let parsedCards = SongIdentificationService.parseYouTubeMusicCards(mockMusicCardJSON)
        XCTAssertEqual(parsedCards.first?.title, "Showtime")
        XCTAssertEqual(parsedCards.first?.artist, "Ye")
        XCTAssertEqual(parsedCards.first?.sourceName, "YouTube Music info")

        // Cross-script artist agreement & strong-source overwrite of wrong channel artist
        XCTAssertTrue(SongIdentificationService.artistsAgree("周杰倫", "Jay Chou"))
        XCTAssertTrue(SongIdentificationService.artistsAgree("아이유", "IU"))
        XCTAssertTrue(SongIdentificationService.isAcceptableMetadataOverwrite(
            existingTitle: "Miss You So",
            existingArtist: "dopuu",
            candidateTitle: "Miss You So",
            candidateArtist: "Ye",
            bareFileName: "Miss You So",
            source: "LRCLIB"
        ))
    }

    func testLocalMediaCacheProxyPoisonRejectionAndFastImportHTMLGuard() throws {
        let remoteURL = URL(string: "https://example.com/audio_test_\(UUID().uuidString).m4a")!
        let key = LocalMediaCacheProxy.cacheKey(for: remoteURL.absoluteString)
        LocalMediaCacheProxy.recordUpstreamFailure(statusCode: 403, forKey: key)
        XCTAssertEqual(LocalMediaCacheProxy.upstreamFailureStatus(for: remoteURL), 403)
        LocalMediaCacheProxy.clearUpstreamFailure(for: remoteURL)
        XCTAssertNil(LocalMediaCacheProxy.upstreamFailureStatus(for: remoteURL))

        try FileManager.default.createDirectory(at: LocalMediaCacheProxy.proxyCacheDirectory, withIntermediateDirectories: true)
        let binURL = LocalMediaCacheProxy.proxyCacheDirectory.appendingPathComponent("\(key).bin")
        let metaURL = LocalMediaCacheProxy.proxyCacheDirectory.appendingPathComponent("\(key).meta")
        defer {
            try? FileManager.default.removeItem(at: binURL)
            try? FileManager.default.removeItem(at: metaURL)
        }

        // Undersized < 2048 B cache entry must be treated as poisoned and deleted
        try Data(repeating: 0x41, count: 512).write(to: binURL)
        try Data("audio/mp4".utf8).write(to: metaURL)
        XCTAssertNil(LocalMediaCacheProxy.cachedMetadata(for: remoteURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: binURL.path))

        // >= 2048 B cache entry with text/html MIME must also be rejected and deleted
        try Data(repeating: 0x42, count: 4096).write(to: binURL)
        try Data("text/html; charset=utf-8".utf8).write(to: metaURL)
        XCTAssertNil(LocalMediaCacheProxy.cachedMetadata(for: remoteURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: binURL.path))

        // fastImportDownloadedFile must reject HTML error pages saved with .m4a extension
        let htmlTempURL = FileManager.default.temporaryDirectory.appendingPathComponent("html_error_\(UUID().uuidString).m4a")
        try Data("<!DOCTYPE html><html><body>403 Forbidden</body></html>".utf8).write(to: htmlTempURL)
        defer { try? FileManager.default.removeItem(at: htmlTempURL) }
        XCTAssertNil(MediaManager.shared.fastImportDownloadedFile(
            from: htmlTempURL,
            preferredFileName: "html_error.m4a",
            title: "Friends",
            artist: nil,
            uploaderName: "datfootdive",
            durationSeconds: 68,
            sourceVideoID: nil,
            playlistID: nil,
            enqueueSongID: false,
            flushState: false
        ))

        // configureKSOptions skips re-appending upstream headers on 127.0.0.1 loopback proxy and enables reconnect
        let loopbackOptions = KSOptions()
        let loopbackURL = URL(string: "http://127.0.0.1:54321/stream?k=1")!
        MediaManager.configureKSOptions(
            loopbackOptions,
            url: loopbackURL,
            headers: ["User-Agent": "SentinelUpstreamUA/1.0"],
            isVideo: false,
            appInBackground: true
        )
        XCTAssertEqual(String(describing: loopbackOptions.formatContextOptions["reconnect"] ?? ""), "1")
        XCTAssertEqual(String(describing: loopbackOptions.formatContextOptions["reconnect_streamed"] ?? ""), "1")
        XCTAssertEqual(String(describing: loopbackOptions.formatContextOptions["reconnect_delay_max"] ?? ""), "2")
        XCTAssertTrue(loopbackOptions.videoDisable)
        XCTAssertNotEqual(loopbackOptions.userAgent, "SentinelUpstreamUA/1.0")

        let directOptions = KSOptions()
        let directURL = URL(string: "https://rr1---sn-example.googlevideo.com/videoplayback")!
        MediaManager.configureKSOptions(
            directOptions,
            url: directURL,
            headers: ["User-Agent": "SentinelUpstreamUA/1.0"],
            isVideo: false,
            appInBackground: false
        )
        XCTAssertEqual(directOptions.userAgent, "SentinelUpstreamUA/1.0")
    }

    @MainActor
    func testOfflineShuffleAndPlayStayWithinOfflineMediaUntilExhausted() throws {
        // 1) ShuffleBag deals every track once and stops when allowNewCycle == false (Repeat Off),
        //    only reshuffling a fresh cycle when allowNewCycle == true (Repeat All).
        var bag = ShuffleBag()
        let poolPaths = ["a.m4a", "b.m4a", "c.m4a"]
        guard let first = bag.next(queue: poolPaths, current: nil, contextKey: "scope:offlineSongs", consume: true, allowNewCycle: true) else {
            return XCTFail("Expected initial shuffle pick")
        }
        guard let second = bag.next(queue: poolPaths, current: first, contextKey: "scope:offlineSongs", consume: true, allowNewCycle: false),
              let third = bag.next(queue: poolPaths, current: second, contextKey: "scope:offlineSongs", consume: true, allowNewCycle: false) else {
            return XCTFail("Expected remaining tracks in finite shuffle cycle")
        }
        XCTAssertEqual(Set([first, second, third]), Set(poolPaths))
        XCTAssertNil(bag.next(queue: poolPaths, current: third, contextKey: "scope:offlineSongs", consume: true, allowNewCycle: false))
        XCTAssertTrue(bag.isCycleExhausted(forContextKey: "scope:offlineSongs"))
        XCTAssertNotNil(bag.next(queue: poolPaths, current: third, contextKey: "scope:offlineSongs", consume: true, allowNewCycle: true))

        // 2) Auto-Discover only triggers for Discover Queue or remote online streams with no offline queue/scope.
        XCTAssertFalse(MediaManager.shouldAutoContinueDiscoverWhenPersonalQueueEmpty(
            playingFromDiscoverQueue: false,
            discoverAutoPlayEnabled: true,
            currentItemRelativePath: "Track.m4a",
            hasActivePlaylist: false,
            hasActiveOfflineScope: true,
            hasQueuedUpNext: false,
            hasRemoteStreamSource: false
        ))
        XCTAssertFalse(MediaManager.shouldAutoContinueDiscoverWhenPersonalQueueEmpty(
            playingFromDiscoverQueue: false,
            discoverAutoPlayEnabled: true,
            currentItemRelativePath: "Track.m4a",
            hasActivePlaylist: false,
            hasActiveOfflineScope: false,
            hasQueuedUpNext: false,
            hasRemoteStreamSource: false
        ))
        XCTAssertTrue(MediaManager.shouldAutoContinueDiscoverWhenPersonalQueueEmpty(
            playingFromDiscoverQueue: false,
            discoverAutoPlayEnabled: true,
            currentItemRelativePath: "__remote__/abc",
            hasActivePlaylist: false,
            hasActiveOfflineScope: false,
            hasQueuedUpNext: false,
            hasRemoteStreamSource: true
        ))
        XCTAssertTrue(MediaManager.shouldAutoContinueDiscoverWhenPersonalQueueEmpty(
            playingFromDiscoverQueue: true,
            discoverAutoPlayEnabled: false,
            currentItemRelativePath: "Track.m4a",
            hasActivePlaylist: false,
            hasActiveOfflineScope: false,
            hasQueuedUpNext: false,
            hasRemoteStreamSource: false
        ))

        // 3) End-to-end offline collection Shuffle Play & Play All stay strictly in offline tracks and stop when exhausted.
        let mgr = MediaManager.shared
        let discover = DiscoverQueueService.shared
        let savedAutoPlay = discover.isAutoPlayEnabled
        let savedPlayingDiscover = discover.isPlayingFromDiscoverQueue
        let savedShuffle = mgr.isShuffleEnabled
        let savedRepeat = mgr.repeatMode
        let savedScope = mgr.activeOfflineScope
        let savedPlaylistID = mgr.activePlaylistID
        let savedUpNext = mgr.upNextPaths
        let savedManual = mgr.manualQueuePaths

        let dir = FileManager.default.temporaryDirectory
        var tempURLs: [URL] = []
        var imported: [MediaItem] = []
        for idx in 1...3 {
            let url = dir.appendingPathComponent("offline_shuffle_\(idx)_\(UUID().uuidString).m4a")
            try Data("audio-\(idx)".utf8).write(to: url)
            tempURLs.append(url)
            if let item = mgr.fastImportDownloadedFile(
                from: url,
                preferredFileName: "OfflineShuffle\(idx)_\(UUID().uuidString).m4a",
                title: "Offline Track \(idx)",
                artist: "Local Artist",
                durationSeconds: 180,
                sourceVideoID: nil,
                playlistID: nil,
                enqueueSongID: false,
                flushState: false
            ) {
                imported.append(item)
            }
        }
        defer {
            mgr.stop()
            discover.isAutoPlayEnabled = savedAutoPlay
            discover.isPlayingFromDiscoverQueue = savedPlayingDiscover
            DiscoverQueueService.syncModeForNewTrack(fromDiscoverQueue: savedPlayingDiscover)
            mgr.isShuffleEnabled = savedShuffle
            mgr.repeatMode = savedRepeat
            mgr.activeOfflineScope = savedScope
            mgr.activePlaylistID = savedPlaylistID
            mgr.upNextPaths = savedUpNext
            mgr.manualQueuePaths = savedManual
            for item in imported { mgr.delete(item) }
            for u in tempURLs { try? FileManager.default.removeItem(at: u) }
        }

        XCTAssertEqual(imported.count, 3)
        let scopePaths = imported.map(\.relativePath)
        let scope = MediaManager.OfflinePlaybackScope.customPaths(title: "Offline Songs Test", paths: scopePaths)

        discover.isAutoPlayEnabled = true
        discover.isPlayingFromDiscoverQueue = false
        DiscoverQueueService.syncModeForNewTrack(fromDiscoverQueue: false)
        mgr.upNextPaths = []
        mgr.manualQueuePaths = []
        mgr.repeatMode = .off

        XCTAssertTrue(mgr.playOfflineCollection(scope, shuffled: true))
        guard let p1 = mgr.currentItem?.relativePath else {
            return XCTFail("Expected currentItem after starting offline shuffle")
        }
        XCTAssertTrue(scopePaths.contains(p1))
        XCTAssertFalse(mgr.shouldAutoContinueWithDiscover)
        XCTAssertFalse(DiscoverQueueService.isPlayingFromDiscoverQueueSync)
        XCTAssertEqual(mgr.continuePlayingItems.count, 2)

        mgr.playNext()
        let p2 = mgr.currentItem?.relativePath
        XCTAssertNotNil(p2)
        XCTAssertTrue(p2.map { scopePaths.contains($0) } ?? false)
        XCTAssertNotEqual(p2, p1)
        XCTAssertFalse(DiscoverQueueService.isPlayingFromDiscoverQueueSync)

        mgr.playNext()
        let p3 = mgr.currentItem?.relativePath
        XCTAssertNotNil(p3)
        XCTAssertTrue(p3.map { scopePaths.contains($0) } ?? false)
        XCTAssertEqual(Set([p1, p2 ?? "", p3 ?? ""]), Set(scopePaths))
        XCTAssertFalse(DiscoverQueueService.isPlayingFromDiscoverQueueSync)

        // All 3 offline tracks have now played and Repeat is Off -> advancing must stop cleanly, never jump to Discover Queue.
        mgr.playNext()
        XCTAssertFalse(mgr.isPlaying)
        XCTAssertEqual(mgr.currentItem?.relativePath, p3)
        XCTAssertFalse(DiscoverQueueService.isPlayingFromDiscoverQueueSync)

        // Sequential Play All plays strictly 1 -> 2 -> 3 and stops cleanly at the end with Repeat Off.
        XCTAssertTrue(mgr.playOfflineCollection(scope, shuffled: false))
        XCTAssertEqual(mgr.currentItem?.relativePath, scopePaths[0])
        mgr.playNext()
        XCTAssertEqual(mgr.currentItem?.relativePath, scopePaths[1])
        mgr.playNext()
        XCTAssertEqual(mgr.currentItem?.relativePath, scopePaths[2])
        mgr.playNext()
        XCTAssertFalse(mgr.isPlaying)
        XCTAssertEqual(mgr.currentItem?.relativePath, scopePaths[2])
        XCTAssertFalse(DiscoverQueueService.isPlayingFromDiscoverQueueSync)
    }

    func testYouTubeParsePlayerResponseRejectsMismatchedVideoID() throws {
        let wrongPayload: [String: Any] = [
            "videoDetails": [
                "videoId": "adOrOtherVideo99",
                "title": "Different Video",
                "author": "Someone Else",
                "lengthSeconds": "195"
            ],
            "playabilityStatus": ["status": "OK"],
            "streamingData": [
                "formats": [
                    ["url": "https://example.com/wrong.mp4", "height": 360, "bitrate": 450_000]
                ]
            ]
        ]
        let wrongData = try JSONSerialization.data(withJSONObject: wrongPayload)
        let rejected = YouTubeStreamResolver.parsePlayerResponseJSON(
            wrongData,
            videoID: "warmthTarget418",
            sourcePageURL: URL(string: "https://m.youtube.com/watch?v=warmthTarget418"),
            headers: nil
        )
        XCTAssertNotNil(rejected)
        XCTAssertTrue(rejected?.streams.isEmpty == true)
        XCTAssertEqual(rejected?.errorReason, "Mismatched video payload (adOrOtherVideo99).")

        let matchingPayload: [String: Any] = [
            "videoDetails": [
                "videoId": "warmthTarget418",
                "title": "Warmth",
                "author": "C418",
                "lengthSeconds": "238"
            ],
            "playabilityStatus": ["status": "OK"],
            "streamingData": [
                "formats": [
                    ["url": "https://example.com/warmth.mp4", "height": 360, "bitrate": 450_000]
                ]
            ]
        ]
        let matchingData = try JSONSerialization.data(withJSONObject: matchingPayload)
        let accepted = YouTubeStreamResolver.parsePlayerResponseJSON(
            matchingData,
            videoID: "warmthTarget418",
            sourcePageURL: URL(string: "https://m.youtube.com/watch?v=warmthTarget418"),
            headers: nil
        )
        XCTAssertEqual(accepted?.videoID, "warmthTarget418")
        XCTAssertEqual(accepted?.title, "Warmth")
        XCTAssertEqual(accepted?.author, "C418")
        XCTAssertEqual(accepted?.durationSeconds, 238)
        XCTAssertEqual(accepted?.streams.count, 1)
    }

    func testYouTubeFallbackMatchingRespectsArtistAndDuration() {
        let topicTokens = YouTubeStreamResolver.expectedArtistTokens(rawTitle: "Warmth", author: "C418 - Topic")
        XCTAssertEqual(topicTokens, Set(["c418"]))
        XCTAssertTrue(YouTubeStreamResolver.artistMatchesTarget(expectedTokens: topicTokens, candidateTitle: "Warmth", candidateArtist: "C418"))
        XCTAssertFalse(YouTubeStreamResolver.artistMatchesTarget(expectedTokens: topicTokens, candidateTitle: "Warmth", candidateArtist: "Other Artist"))

        let officialChannelTokens = YouTubeStreamResolver.expectedArtistTokens(rawTitle: "Godzilla", author: "EminemMusic")
        XCTAssertEqual(officialChannelTokens, Set(["eminem"]))

        let uploaderTokens = YouTubeStreamResolver.expectedArtistTokens(rawTitle: "Warmth", author: "reallycool83")
        XCTAssertTrue(uploaderTokens.isEmpty)

        // Normal 3:58 (238 s) song must never accept a completely different duration in either tier.
        XCTAssertFalse(YouTubeStreamResolver.matchesDurationOrStudioAudio(candidateDuration: 120, targetDuration: 238, overlap: 1.0, strictTier: true))
        XCTAssertFalse(YouTubeStreamResolver.matchesDurationOrStudioAudio(candidateDuration: 120, targetDuration: 238, overlap: 1.0, strictTier: false))
        XCTAssertTrue(YouTubeStreamResolver.matchesDurationOrStudioAudio(candidateDuration: 239, targetDuration: 238, overlap: 1.0, strictTier: true))

        // Long cinematic MVs (>= 7 min) may still match studio audio uploads around 4 min in Tier 2.
        XCTAssertTrue(YouTubeStreamResolver.matchesDurationOrStudioAudio(candidateDuration: 240, targetDuration: 480, overlap: 0.9, strictTier: false))
    }

    func testYouTubePlaylistImportNeverAllowsAlternateUploadFallback() {
        XCTAssertFalse(PlaylistImportManager.shouldAllowAlternateUploadFallback(for: .youtubeMusic))
        XCTAssertFalse(PlaylistImportManager.shouldAllowAlternateUploadFallback(for: nil))
        XCTAssertTrue(PlaylistImportManager.shouldAllowAlternateUploadFallback(for: .spotify))
        XCTAssertTrue(PlaylistImportManager.shouldAllowAlternateUploadFallback(for: .appleMusic))
    }

    // MARK: - Local File Import Labeling & Non-Substitution

    func testLocalFileLabelingPreservesEmbeddedTagsAndArtistTitleOrder() {
        let tagged = ArtistDatabase.sanitizeLocalFileTrackDetails(
            rawTitle: "04. Mysterious Indie Duo - Warmth",
            rawArtistTag: "Mysterious Indie Duo",
            fileName: "04. Mysterious Indie Duo - Warmth.mp3"
        )
        XCTAssertEqual(tagged.title, "Warmth")
        XCTAssertEqual(tagged.artist, "Mysterious Indie Duo")

        let warmthTagged = ArtistDatabase.sanitizeLocalFileTrackDetails(
            rawTitle: "04. C418 - Warmth",
            rawArtistTag: "C418",
            fileName: "04. C418 - Warmth.mp3"
        )
        XCTAssertEqual(warmthTagged.title, "Warmth")
        XCTAssertEqual(warmthTagged.artist, "C418")
        XCTAssertNil(warmthTagged.uploader)
        XCTAssertEqual(warmthTagged.candidates.count, 1)
        XCTAssertEqual(warmthTagged.candidates.first?.artist, "C418")

        let slashedTagged = ArtistDatabase.sanitizeLocalFileTrackDetails(
            rawTitle: "House of Balloons / Glass Table Girls",
            rawArtistTag: "The Weeknd",
            fileName: "02 House of Balloons _ Glass Table Girls.m4a"
        )
        XCTAssertEqual(slashedTagged.title, "House of Balloons / Glass Table Girls")
        XCTAssertEqual(slashedTagged.artist, "The Weeknd")

        let parsedWithTag = ArtistDatabase.parseTrackHints(
            rawTitle: "House of Balloons / Glass Table Girls",
            rawArtistTag: "The Weeknd",
            trustArtistTag: true
        )
        XCTAssertEqual(parsedWithTag.songTitle, "House of Balloons / Glass Table Girls")
        XCTAssertEqual(parsedWithTag.artistHint, "The Weeknd")
        XCTAssertNil(parsedWithTag.alternatePair)

        let untaggedArtistFirst = ArtistDatabase.sanitizeLocalFileTrackDetails(
            rawTitle: "04 - Indie Band Example - Night Drive (Unreleased).mp3",
            rawArtistTag: nil,
            fileName: "04 - Indie Band Example - Night Drive (Unreleased).mp3"
        )
        XCTAssertEqual(untaggedArtistFirst.title, "Night Drive")
        XCTAssertEqual(untaggedArtistFirst.artist, "Indie Band Example")
        XCTAssertEqual(untaggedArtistFirst.smallLabels, ["(Unreleased)"])

        let parsedUntagged = ArtistDatabase.parseTrackHints(
            rawTitle: "Indie Band Example - Night Drive",
            rawArtistTag: nil,
            trustArtistTag: true
        )
        XCTAssertEqual(parsedUntagged.songTitle, "Night Drive")
        XCTAssertEqual(parsedUntagged.artistHint, "Indie Band Example")

        let numberedSongTitle = ArtistDatabase.sanitizeLocalFileTrackDetails(
            rawTitle: "24 - Kanye West.mp3",
            rawArtistTag: nil,
            fileName: "24 - Kanye West.mp3"
        )
        XCTAssertEqual(numberedSongTitle.title, "24")
        XCTAssertEqual(numberedSongTitle.artist, "Kanye West")
    }

    func testLocalFileIdentificationGuardsPreventWrongSongOrArtistReplacement() {
        XCTAssertFalse(
            SongIdentificationService.shouldAcceptIdentifiedCandidate(
                candidateTitle: "Warmth",
                candidateArtist: "Other Artist",
                candidateSource: "LRCLIB + iTunes",
                seedTitle: "Warmth",
                seedArtist: "Unlisted Indie Composer",
                bareFileTitle: "Warmth",
                isLocalFileImport: true
            )
        )
        XCTAssertFalse(
            SongIdentificationService.shouldAcceptIdentifiedCandidate(
                candidateTitle: "Warmth",
                candidateArtist: "Other Artist",
                candidateSource: "Shazam (acoustic match)",
                seedTitle: "Warmth",
                seedArtist: "C418",
                bareFileTitle: "C418 - Warmth",
                isLocalFileImport: true
            )
        )
        XCTAssertFalse(
            SongIdentificationService.shouldAcceptIdentifiedCandidate(
                candidateTitle: "Completely Different Song",
                candidateArtist: "Unlisted Indie Composer",
                candidateSource: "iTunes",
                seedTitle: "Warmth",
                seedArtist: "Unlisted Indie Composer",
                bareFileTitle: "Unlisted Indie Composer - Warmth",
                isLocalFileImport: true
            )
        )
        XCTAssertTrue(
            SongIdentificationService.shouldAcceptIdentifiedCandidate(
                candidateTitle: "Warmth",
                candidateArtist: "Unlisted Indie Composer",
                candidateSource: "iTunes",
                seedTitle: "Warmth",
                seedArtist: "Unlisted Indie Composer",
                bareFileTitle: "Warmth",
                isLocalFileImport: true
            )
        )
        XCTAssertTrue(
            SongIdentificationService.shouldAcceptIdentifiedCandidate(
                candidateTitle: "Life Will Change",
                candidateArtist: "Lyn",
                candidateSource: "Shazam (acoustic match)",
                seedTitle: "audio_001",
                seedArtist: "",
                bareFileTitle: "audio_001",
                isLocalFileImport: true
            )
        )

        XCTAssertFalse(
            SongIdentificationService.isAcceptableMetadataOverwrite(
                existingTitle: "Warmth",
                existingArtist: "Unlisted Indie Composer",
                candidateTitle: "Warmth",
                candidateArtist: "Other Artist",
                bareFileName: "Warmth",
                source: "LRCLIB + iTunes",
                isLocalFile: true
            )
        )
        XCTAssertFalse(
            SongIdentificationService.isAcceptableMetadataOverwrite(
                existingTitle: "Warmth",
                existingArtist: "Unlisted Indie Composer",
                candidateTitle: "Unrelated Song",
                candidateArtist: "Unlisted Indie Composer",
                bareFileName: "Warmth",
                source: "iTunes",
                isLocalFile: true
            )
        )
    }

    // MARK: - Call Interruption, Artwork Persistence, Playlist Shuffle & Discover Prefetch Guardrails

    @MainActor
    func testCallInterruptionResumeAndEqualizerEngineState() {
        // Another media app (Instagram/TikTok/YouTube) ends without .shouldResume -> stay paused.
        XCTAssertFalse(
            MediaManager.shouldAttemptResumeAfterInterruption(
                wasPlayingBeforeInterruption: true,
                optionsRaw: 0
            )
        )
        // Not playing before mic/dictation/interruption -> never start playing when interruption ends.
        XCTAssertFalse(
            MediaManager.shouldAttemptResumeAfterInterruption(
                wasPlayingBeforeInterruption: false,
                optionsRaw: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            )
        )
        // Actively playing before a system interruption (call/Siri) that sets .shouldResume -> resume.
        XCTAssertTrue(
            MediaManager.shouldAttemptResumeAfterInterruption(
                wasPlayingBeforeInterruption: true,
                optionsRaw: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
                userDidPause: false
            )
        )
        XCTAssertFalse(
            MediaManager.shouldAttemptResumeAfterInterruption(
                wasPlayingBeforeInterruption: false,
                optionsRaw: 0
            )
        )
        let eqPlayer = EqualizerAudioPlayer()
        XCTAssertFalse(eqPlayer.isEngineActive)
    }

    @MainActor
    func testPlaylistShuffleIsolationExplicitDiscoverOptInAndCoverPersistence() throws {
        XCTAssertFalse(DiscoverQueueService.resolveInitialAutoPlayEnabled(hasManualOptIn: false, storedValue: true))
        XCTAssertFalse(DiscoverQueueService.resolveInitialAutoPlayEnabled(hasManualOptIn: true, storedValue: false))
        XCTAssertTrue(DiscoverQueueService.resolveInitialAutoPlayEnabled(hasManualOptIn: true, storedValue: true))

        let mgr = MediaManager.shared
        let discover = DiscoverQueueService.shared
        let defaults = UserDefaults.standard
        let autoKey = "musicplayer.discoverQueueAutoPlay"
        let optInKey = "musicplayer.discoverQueueAutoPlay.manualOptInV1"
        let savedAutoObj = defaults.object(forKey: autoKey)
        let savedOptInObj = defaults.object(forKey: optInKey)
        let savedPlayingDiscover = discover.isPlayingFromDiscoverQueue
        let savedAutoPlay = discover.isAutoPlayEnabled
        let savedShuffle = mgr.isShuffleEnabled
        let savedRepeat = mgr.repeatMode
        let savedScope = mgr.activeOfflineScope
        let savedPlaylistID = mgr.activePlaylistID
        let savedUpNext = mgr.upNextPaths
        let savedManual = mgr.manualQueuePaths

        let dir = FileManager.default.temporaryDirectory
        var tempURLs: [URL] = []
        var imported: [MediaItem] = []
        for idx in 1...4 {
            let url = dir.appendingPathComponent("pl_shuffle_\(idx)_\(UUID().uuidString).m4a")
            try Data("audio-\(idx)".utf8).write(to: url)
            tempURLs.append(url)
            if let item = mgr.fastImportDownloadedFile(
                from: url,
                preferredFileName: "PLShuffle\(idx)_\(UUID().uuidString).m4a",
                title: "Playlist Song \(idx)",
                artist: "Playlist Artist",
                durationSeconds: 150,
                sourceVideoID: nil,
                playlistID: nil,
                enqueueSongID: false,
                flushState: false
            ) {
                imported.append(item)
            }
        }
        XCTAssertEqual(imported.count, 4)

        let playlistTracks = Array(imported.prefix(3))
        let outsideTrack = imported[3]
        guard let testPlaylist = mgr.createPlaylist(
            name: "Shuffle Isolation \(UUID().uuidString.prefix(6))",
            initialPaths: playlistTracks.map(\.relativePath)
        ) else {
            return XCTFail("Failed to create test playlist")
        }

        defer {
            mgr.stop()
            mgr.deletePlaylist(testPlaylist)
            mgr.isShuffleEnabled = savedShuffle
            mgr.repeatMode = savedRepeat
            mgr.activeOfflineScope = savedScope
            mgr.activePlaylistID = savedPlaylistID
            mgr.upNextPaths = savedUpNext
            mgr.manualQueuePaths = savedManual
            discover.isPlayingFromDiscoverQueue = savedPlayingDiscover
            DiscoverQueueService.syncModeForNewTrack(fromDiscoverQueue: savedPlayingDiscover)
            discover.isAutoPlayEnabled = savedAutoPlay
            if let savedAutoObj {
                defaults.set(savedAutoObj, forKey: autoKey)
            } else {
                defaults.removeObject(forKey: autoKey)
            }
            if let savedOptInObj {
                defaults.set(savedOptInObj, forKey: optInKey)
            } else {
                defaults.removeObject(forKey: optInKey)
            }
            for item in imported { mgr.delete(item) }
            for u in tempURLs { try? FileManager.default.removeItem(at: u) }
        }

        // Cover art persisted even on a verified track lacking a cover file on disk.
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24))
        let sampleCover = renderer.image { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        _ = mgr.applyAutoIdentifiedMetadata(
            relativePath: playlistTracks[0].relativePath,
            title: "Playlist Song 1",
            artist: "Playlist Artist",
            album: "Test Album",
            genre: nil,
            isrc: nil,
            coverImage: nil,
            source: "User Edit",
            forceOverwriteVerified: true
        )
        _ = mgr.applyAutoIdentifiedMetadata(
            relativePath: playlistTracks[0].relativePath,
            title: "Playlist Song 1",
            artist: "Playlist Artist",
            album: "Test Album",
            genre: nil,
            isrc: nil,
            coverImage: sampleCover,
            source: "YouTube Music info",
            forceOverwriteVerified: false
        )
        XCTAssertNotNil(mgr.customMetadata(forRelativePath: playlistTracks[0].relativePath)?.coverFileName)
        XCTAssertNotNil(mgr.thumbnails[playlistTracks[0].relativePath])

        // Non-manual leftover items in upNextPaths must not hijack playlist shuffle.
        mgr.upNextPaths = [outsideTrack.relativePath]
        mgr.manualQueuePaths = []
        mgr.repeatMode = .off
        mgr.isShuffleEnabled = true
        discover.switchToDiscoverQueue(playNextNow: false)
        XCTAssertTrue(DiscoverQueueService.isPlayingFromDiscoverQueueSync)

        mgr.playPlaylist(testPlaylist)
        XCTAssertFalse(DiscoverQueueService.isPlayingFromDiscoverQueueSync)
        XCTAssertEqual(mgr.activePlaylistID, testPlaylist.id)
        XCTAssertTrue(mgr.upNextPaths.isEmpty)

        let playlistSet = Set(playlistTracks.map(\.relativePath))
        let first = mgr.currentItem?.relativePath
        XCTAssertNotNil(first)
        XCTAssertTrue(first.map { playlistSet.contains($0) } ?? false)

        mgr.playNext()
        let second = mgr.currentItem?.relativePath
        XCTAssertNotNil(second)
        XCTAssertTrue(second.map { playlistSet.contains($0) } ?? false)
        XCTAssertNotEqual(second, first)
        XCTAssertFalse(DiscoverQueueService.isPlayingFromDiscoverQueueSync)

        mgr.playNext()
        let third = mgr.currentItem?.relativePath
        XCTAssertNotNil(third)
        XCTAssertTrue(third.map { playlistSet.contains($0) } ?? false)
        XCTAssertEqual(Set([first ?? "", second ?? "", third ?? ""]), playlistSet)
        XCTAssertFalse(DiscoverQueueService.isPlayingFromDiscoverQueueSync)

        // Exhausting playlist shuffle with Repeat Off pauses and hands off to Discover Queue instead of replaying.
        mgr.playNext()
        XCTAssertFalse(mgr.isPlaying)
        XCTAssertEqual(mgr.currentItem?.relativePath, third)

        // Manually opting into Discover Queue switches next-up source to Discover Queue while saving playlist.
        discover.setDiscoverAutoPlayEnabled(true)
        XCTAssertTrue(discover.isPlayingFromDiscoverQueue)
        XCTAssertTrue(DiscoverQueueService.isPlayingFromDiscoverQueueSync)
        XCTAssertEqual(discover.savedPlaylistIDBeforeDiscover, testPlaylist.id)

        discover.switchToPersonalQueue(playNextNow: false)
        XCTAssertFalse(discover.isPlayingFromDiscoverQueue)
        XCTAssertEqual(mgr.activePlaylistID, testPlaylist.id)
    }

    func testDiscoverPrefetchThermalAndMediaGuardrails() {
        XCTAssertTrue(
            LocalMediaCacheProxy.shouldAllowBackgroundPrefetch(
                thermalState: .nominal,
                lowPowerModeEnabled: false,
                isImportingOnCellular: false
            )
        )
        XCTAssertTrue(
            LocalMediaCacheProxy.shouldAllowBackgroundPrefetch(
                thermalState: .fair,
                lowPowerModeEnabled: false,
                isImportingOnCellular: false
            )
        )
        XCTAssertFalse(
            LocalMediaCacheProxy.shouldAllowBackgroundPrefetch(
                thermalState: .serious,
                lowPowerModeEnabled: false,
                isImportingOnCellular: false
            )
        )
        XCTAssertFalse(
            LocalMediaCacheProxy.shouldAllowBackgroundPrefetch(
                thermalState: .critical,
                lowPowerModeEnabled: false,
                isImportingOnCellular: false
            )
        )
        XCTAssertFalse(
            LocalMediaCacheProxy.shouldAllowBackgroundPrefetch(
                thermalState: .nominal,
                lowPowerModeEnabled: true,
                isImportingOnCellular: false
            )
        )
        XCTAssertFalse(
            LocalMediaCacheProxy.shouldAllowBackgroundPrefetch(
                thermalState: .nominal,
                lowPowerModeEnabled: false,
                isImportingOnCellular: true
            )
        )

        let m4aURL = URL(string: "https://example.com/audio.m4a")!
        XCTAssertTrue(LocalMediaCacheProxy.isCacheableAudioPrefetchCandidate(url: m4aURL, isVideo: false, isHLS: false))
        XCTAssertFalse(LocalMediaCacheProxy.isCacheableAudioPrefetchCandidate(url: m4aURL, isVideo: true, isHLS: false))
        XCTAssertFalse(LocalMediaCacheProxy.isCacheableAudioPrefetchCandidate(url: m4aURL, isVideo: false, isHLS: true))
    }

    func testDiscoverQueueSelectBackupLibraryTrackAndAutoContinueGuardrails() {
        let remoteItem = MediaItem(
            id: UUID(),
            name: "Remote Song",
            fileName: "remote.m4a",
            relativePath: "__remote__/abc123",
            metadataTitle: "Remote Song",
            artist: "Remote Artist"
        )
        let currentLocal = MediaItem(
            id: UUID(),
            name: "Current Song",
            fileName: "current.m4a",
            relativePath: "current.m4a",
            metadataTitle: "Current Song",
            artist: "Current Artist"
        )
        let recentlyPlayedLocal = MediaItem(
            id: UUID(),
            name: "Played Song",
            fileName: "played.m4a",
            relativePath: "played.m4a",
            metadataTitle: "Played Song",
            artist: "Played Artist"
        )
        let freshLocal = MediaItem(
            id: UUID(),
            name: "Fresh Backup",
            fileName: "fresh.m4a",
            relativePath: "fresh.m4a",
            metadataTitle: "Fresh Backup",
            artist: "Fresh Artist"
        )

        let playedKey = DiscoverQueueService.normalizedTrackKey(title: "Played Song", artist: "Played Artist")
        XCTAssertFalse(playedKey.isEmpty)

        // Prefers unplayed local song over remote items, excludingPath, and recently played tracks.
        let picked = DiscoverQueueService.selectBackupLibraryTrack(
            excludingPath: currentLocal.relativePath,
            excludedKeys: [playedKey],
            library: [remoteItem, currentLocal, recentlyPlayedLocal, freshLocal]
        )
        XCTAssertEqual(picked?.relativePath, freshLocal.relativePath)

        // When all other local tracks have been played recently, still returns a local track rather than stopping.
        let currentKey = DiscoverQueueService.normalizedTrackKey(title: "Current Song", artist: "Current Artist")
        let freshKey = DiscoverQueueService.normalizedTrackKey(title: "Fresh Backup", artist: "Fresh Artist")
        let recycled = DiscoverQueueService.selectBackupLibraryTrack(
            excludingPath: currentLocal.relativePath,
            excludedKeys: [playedKey, currentKey, freshKey],
            library: [remoteItem, currentLocal, recentlyPlayedLocal, freshLocal]
        )
        XCTAssertNotNil(recycled)
        XCTAssertNotEqual(recycled?.relativePath, remoteItem.relativePath)
        XCTAssertNotEqual(recycled?.relativePath, currentLocal.relativePath)

        // Even with only one local song matching excludingPath, falls back to it instead of halting Discover Queue.
        let singleFallback = DiscoverQueueService.selectBackupLibraryTrack(
            excludingPath: currentLocal.relativePath,
            excludedKeys: [currentKey],
            library: [remoteItem, currentLocal]
        )
        XCTAssertEqual(singleFallback?.relativePath, currentLocal.relativePath)

        // Remote-only libraries have no offline backup candidate.
        XCTAssertNil(
            DiscoverQueueService.selectBackupLibraryTrack(
                excludingPath: nil,
                excludedKeys: [],
                library: [remoteItem]
            )
        )

        // While actively playing Discover Queue, auto-continuation stays active even during transient local backup playback.
        XCTAssertTrue(
            MediaManager.shouldAutoContinueDiscoverWhenPersonalQueueEmpty(
                playingFromDiscoverQueue: true,
                discoverAutoPlayEnabled: false,
                currentItemRelativePath: freshLocal.relativePath,
                hasActivePlaylist: true,
                hasActiveOfflineScope: true,
                hasQueuedUpNext: true,
                hasRemoteStreamSource: false
            )
        )

        // Outside Discover Queue, playlist/offline modes must remain isolated and never hijack into Discover Queue.
        XCTAssertFalse(
            MediaManager.shouldAutoContinueDiscoverWhenPersonalQueueEmpty(
                playingFromDiscoverQueue: false,
                discoverAutoPlayEnabled: true,
                currentItemRelativePath: remoteItem.relativePath,
                hasActivePlaylist: true,
                hasActiveOfflineScope: false,
                hasQueuedUpNext: false,
                hasRemoteStreamSource: true
            )
        )
        XCTAssertFalse(
            MediaManager.shouldAutoContinueDiscoverWhenPersonalQueueEmpty(
                playingFromDiscoverQueue: false,
                discoverAutoPlayEnabled: true,
                currentItemRelativePath: freshLocal.relativePath,
                hasActivePlaylist: false,
                hasActiveOfflineScope: false,
                hasQueuedUpNext: false,
                hasRemoteStreamSource: false
            )
        )
    }

    func testYouTubeBotCheckAndNoSignInPromptGuardrails() {
        XCTAssertTrue(YouTubeStreamResolver.isBotCheckReason("Sign in to confirm you\u{2019}re not a bot"))
        XCTAssertTrue(YouTubeStreamResolver.isBotCheckReason("Sign in to confirm you're not a bot. This helps protect our community."))
        XCTAssertTrue(YouTubeStreamResolver.isBotCheckReason("Unusual traffic detected"))
        XCTAssertFalse(YouTubeStreamResolver.isBotCheckReason("This video is unavailable"))
        XCTAssertFalse(YouTubeStreamResolver.isBotCheckReason(nil))

        let fallback = "Could not load stream for this video."
        for authMessage in [
            "Sign in to confirm you\u{2019}re not a bot",
            "Sign in to confirm you're not a bot",
            "Sign in to confirm your age",
            "LOGIN_REQUIRED",
            "This video may be inappropriate for some users. Sign in to confirm your age"
        ] {
            let safe = YouTubeStreamResolver.userFacingStreamErrorMessage(authMessage, fallback: fallback)
            XCTAssertEqual(safe, fallback)
            XCTAssertFalse(safe.lowercased().contains("sign in"))
            XCTAssertFalse(safe.lowercased().contains("bot"))
            XCTAssertFalse(safe.lowercased().contains("login"))
        }

        XCTAssertEqual(
            YouTubeStreamResolver.userFacingStreamErrorMessage("This video is private.", fallback: fallback),
            "This video is private."
        )

        let redirectSignin = URL(string: "https://m.youtube.com/signin?next=%2Fwatch%3Fv%3DdQw4w9WgXcQ")!
        XCTAssertEqual(YouTubeStreamResolver.unwrapLoginContinueYouTubeVideoURL(redirectSignin)?.videoID, "dQw4w9WgXcQ")

        let googleBounce = URL(string: "https://accounts.google.com/v3/signin/identifier?continue=https%3A%2F%2Fwww.youtube.com%2Fwatch%3Fv%3D9bZkp7q19f0")!
        XCTAssertEqual(YouTubeStreamResolver.unwrapLoginContinueYouTubeVideoURL(googleBounce)?.videoID, "9bZkp7q19f0")

        let manualSigninOnly = URL(string: "https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fm.youtube.com%2F")!
        XCTAssertNil(YouTubeStreamResolver.unwrapLoginContinueYouTubeVideoURL(manualSigninOnly))
    }

    func testYouTubeOrderedCacheStreamsPreservesAudioFallbackAndFiltersWebM() {
        let webmURL = URL(string: "https://rr1---sn.googlevideo.com/videoplayback?mime=video%2Fwebm&clen=1000")!
        let webmAudioURL = URL(string: "https://rr1---sn.googlevideo.com/videoplayback?mime%3Daudio%2Fwebm&clen=900")!
        let mp4URL = URL(string: "https://rr1---sn.googlevideo.com/videoplayback?mime=video%2Fmp4&clen=2000")!
        let m4aURL = URL(string: "https://rr1---sn.googlevideo.com/videoplayback?mime=audio%2Fmp4&clen=500")!

        XCTAssertTrue(YouTubeStreamResolver.isUnsupportedWebMURL(webmURL))
        XCTAssertTrue(YouTubeStreamResolver.isUnsupportedWebMURL(webmAudioURL))
        XCTAssertFalse(YouTubeStreamResolver.isUnsupportedWebMURL(mp4URL))
        XCTAssertFalse(YouTubeStreamResolver.isUnsupportedWebMURL(m4aURL))

        let audioFirst = DetectedBrowserMedia(url: m4aURL, isHLS: false, isAudio: true)
        let webmVideo = DetectedBrowserMedia(url: webmURL, isHLS: false, isAudio: false)
        let mp4Video = DetectedBrowserMedia(url: mp4URL, isHLS: false, isAudio: false)

        let ordered = YouTubeStreamResolver.orderedCacheStreams(from: [audioFirst, webmVideo, mp4Video])
        XCTAssertEqual(ordered.map(\.url), [mp4URL, m4aURL])
    }

    func testCookieIsolatedDownloadConfigAndGooglevideoQueryRangeURL() {
        let cfg = WebMediaDownloader.makeCookieIsolatedSessionConfiguration(
            timeoutRequest: 25,
            timeoutResource: 900,
            maxConnections: 6
        )
        XCTAssertFalse(cfg.httpShouldSetCookies)
        XCTAssertEqual(cfg.httpCookieAcceptPolicy, .never)
        XCTAssertNil(cfg.httpCookieStorage)
        XCTAssertNil(cfg.urlCache)

        let base = URL(string: "https://rr1---sn.googlevideo.com/videoplayback?itag=18&clen=500000")!
        let sliced = WebMediaDownloader.googlevideoQueryRangeURL(base, start: 0, end: 65_535)
        XCTAssertEqual(
            URLComponents(url: sliced, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "range" })?.value,
            "0-65535"
        )
        let resliced = WebMediaDownloader.googlevideoQueryRangeURL(sliced, start: 65_536, end: 327_679)
        let matchingRangeParams = URLComponents(url: resliced, resolvingAgainstBaseURL: false)?
            .queryItems?
            .filter { $0.name.lowercased() == "range" }
            .compactMap(\.value) ?? []
        XCTAssertEqual(matchingRangeParams, ["65536-327679"])
    }

    func testWebMediaDownloaderPrioritizeAndFilterWebMAndHeaders() {
        let webmURL = URL(string: "https://rr1---sn.googlevideo.com/videoplayback?mime=video%2Fwebm&clen=2000")!
        let m4aURL = URL(string: "https://rr1---sn.googlevideo.com/videoplayback?mime=audio%2Fmp4&clen=500")!
        let mp4URL = URL(string: "https://rr1---sn.googlevideo.com/videoplayback?mime=video%2Fmp4&clen=3000")!
        let dashVideoURL = URL(string: "https://rr1---sn.googlevideo.com/videoplayback?mime=video%2Fmp4&itag=137&clen=4000")!
        let hlsURL = URL(string: "https://manifest.googlevideo.com/api/manifest/hls_variant/index.m3u8")!

        let webm = DetectedBrowserMedia(url: webmURL, isHLS: false, isAudio: false)
        let hls = DetectedBrowserMedia(url: hlsURL, isHLS: true, isAudio: false)
        let mp4 = DetectedBrowserMedia(url: mp4URL, isHLS: false, isAudio: false)
        let dash = DetectedBrowserMedia(url: dashVideoURL, pairedAudioURL: m4aURL, isHLS: false, isAudio: false)
        let directAudio = DetectedBrowserMedia(url: m4aURL, isHLS: false, isAudio: true)

        let videoPref = WebMediaDownloader.prioritizeCandidatesForImport(
            [webm, hls, mp4, dash, directAudio],
            preferAudioOnly: false
        )
        XCTAssertEqual(videoPref.map(\.url), [hlsURL, mp4URL, dashVideoURL, m4aURL])

        let audioPref = WebMediaDownloader.prioritizeCandidatesForImport(
            [webm, hls, mp4, dash, directAudio],
            preferAudioOnly: true
        )
        XCTAssertEqual(audioPref.map(\.url), [m4aURL, dashVideoURL, mp4URL, hlsURL])

        let webmOnly = WebMediaDownloader.prioritizeCandidatesForImport([webm], preferAudioOnly: true)
        XCTAssertEqual(webmOnly.map(\.url), [webmURL])

        let iosHeaders = LocalMediaCacheProxy.sanitizedRequestHeaders(
            ["User-Agent": "com.google.ios.youtube/20.11.6", "Cookie": "SID=secret", "Referer": "https://www.youtube.com/watch?v=1", "Origin": "https://www.youtube.com"]
        )
        XCTAssertEqual(iosHeaders["User-Agent"], "com.google.ios.youtube/20.11.6")
        XCTAssertNil(iosHeaders["Cookie"])
        XCTAssertNil(iosHeaders["Referer"])
        XCTAssertNil(iosHeaders["Origin"])

        let webHeaders = LocalMediaCacheProxy.sanitizedRequestHeaders(
            ["Cookie": "SID=secret", "Referer": "https://www.youtube.com/watch?v=1"]
        )
        XCTAssertEqual(webHeaders["Cookie"], "SID=secret")
        XCTAssertEqual(webHeaders["Referer"], "https://www.youtube.com/watch?v=1")
    }

    func testLocalMediaCacheProxyDiskCacheEvictionPoisonAndFailureState() throws {
        let testURL = URL(string: "https://cache-test.example.com/track_\(UUID().uuidString).m4a")!
        let key = LocalMediaCacheProxy.cacheKey(for: testURL.absoluteString)
        let dir = LocalMediaCacheProxy.proxyCacheDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let binURL = dir.appendingPathComponent("\(key).bin")
        let metaURL = dir.appendingPathComponent("\(key).meta")
        let oldURL = URL(string: "https://cache-test.example.com/old_\(UUID().uuidString).m4a")!
        let oldKey = LocalMediaCacheProxy.cacheKey(for: oldURL.absoluteString)
        let oldBin = dir.appendingPathComponent("\(oldKey).bin")
        let oldMeta = dir.appendingPathComponent("\(oldKey).meta")

        defer {
            try? FileManager.default.removeItem(at: binURL)
            try? FileManager.default.removeItem(at: metaURL)
            try? FileManager.default.removeItem(at: oldBin)
            try? FileManager.default.removeItem(at: oldMeta)
            LocalMediaCacheProxy.clearUpstreamFailure(for: testURL)
        }

        // Upstream failure recording and clearing
        XCTAssertNil(LocalMediaCacheProxy.upstreamFailureStatus(for: testURL))
        LocalMediaCacheProxy.recordUpstreamFailure(statusCode: 403, forKey: key)
        XCTAssertEqual(LocalMediaCacheProxy.upstreamFailureStatus(for: testURL), 403)
        LocalMediaCacheProxy.clearUpstreamFailure(for: testURL)
        XCTAssertNil(LocalMediaCacheProxy.upstreamFailureStatus(for: testURL))

        // Undersized file (< 2048 bytes) is purged by cachedMetadata
        try Data(repeating: 0xAA, count: 512).write(to: binURL)
        try "audio/mp4".write(to: metaURL, atomically: true, encoding: .utf8)
        XCTAssertNil(LocalMediaCacheProxy.cachedMetadata(for: testURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: binURL.path))

        // HTML-poisoned entry is purged by cachedMetadata
        try Data("<!DOCTYPE html><html>blocked</html>".utf8 + Data(repeating: 0x20, count: 2200)).write(to: binURL)
        try "text/html".write(to: metaURL, atomically: true, encoding: .utf8)
        XCTAssertNil(LocalMediaCacheProxy.cachedMetadata(for: testURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: binURL.path))

        // Valid entry >= 2048 bytes succeeds and oldest entry is evicted when cap is tight
        try Data(repeating: 0x11, count: 4096).write(to: oldBin)
        try "audio/mp4".write(to: oldMeta, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: oldBin.path)

        try Data(repeating: 0x22, count: 4096).write(to: binURL)
        try "audio/mp4".write(to: metaURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: binURL.path)

        let meta = LocalMediaCacheProxy.cachedMetadata(for: testURL)
        XCTAssertEqual(meta?.dataURL.standardizedFileURL, binURL.standardizedFileURL)
        XCTAssertEqual(meta?.mimeType, "audio/mp4")

        // Calculate current directory total minus oldBin size (minus tiny slack) so cap forces evicting oldBin while keeping binURL.
        let totalAfterSave: Int64 = {
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            return files.reduce(0) { sum, f in
                sum + Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }()
        LocalMediaCacheProxy.enforceDiskCacheCap(maxTotalBytes: max(4096, totalAfterSave - 2048))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldBin.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldMeta.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: binURL.path))
    }

    @MainActor
    func testMediaManagerFastImportAndAutoIdentifiedMetadataLabelingGuards() throws {
        let mgr = MediaManager.shared
        let dir = FileManager.default.temporaryDirectory
        var tempFiles: [URL] = []
        var importedItems: [MediaItem] = []

        defer {
            for item in importedItems { mgr.delete(item) }
            for u in tempFiles { try? FileManager.default.removeItem(at: u) }
        }

        // Empty 0-byte payload rejected
        let emptyURL = dir.appendingPathComponent("empty_\(UUID().uuidString).m4a")
        try Data().write(to: emptyURL)
        tempFiles.append(emptyURL)
        XCTAssertNil(mgr.fastImportDownloadedFile(
            from: emptyURL,
            preferredFileName: "EmptyTrack.m4a",
            title: "Empty",
            artist: "Artist",
            durationSeconds: 120,
            sourceVideoID: nil,
            playlistID: nil,
            enqueueSongID: false,
            flushState: false
        ))

        // HTML error payload rejected
        let htmlURL = dir.appendingPathComponent("html_\(UUID().uuidString).mp4")
        try Data("<!DOCTYPE html><html><body>403 Forbidden</body></html>".utf8).write(to: htmlURL)
        tempFiles.append(htmlURL)
        XCTAssertNil(mgr.fastImportDownloadedFile(
            from: htmlURL,
            preferredFileName: "BlockedTrack.mp4",
            title: "Blocked",
            artist: "Artist",
            durationSeconds: 120,
            sourceVideoID: nil,
            playlistID: nil,
            enqueueSongID: false,
            flushState: false
        ))

        // Valid audio file: uploader channel stripped from artist & preserved as uploaderName, tags preserved
        let validURL = dir.appendingPathComponent("valid_\(UUID().uuidString).m4a")
        try Data(repeating: 0x55, count: 4096).write(to: validURL)
        tempFiles.append(validURL)
        let saved = mgr.fastImportDownloadedFile(
            from: validURL,
            preferredFileName: "Showtime_\(UUID().uuidString).m4a",
            title: "Showtime",
            artist: "Pixion",
            uploaderName: "Pixion",
            releaseTags: ["(unreleased)", "[V1]"],
            durationSeconds: 146,
            sourceVideoID: "vid_showtime_test",
            playlistID: nil,
            enqueueSongID: false,
            flushState: false
        )
        XCTAssertNotNil(saved)
        if let saved {
            importedItems.append(saved)
            XCTAssertEqual(saved.displayTitle, "Showtime")
            XCTAssertNil(saved.artist)
            XCTAssertEqual(saved.uploaderName, "Pixion")
            XCTAssertEqual(saved.releaseTags, ["(unreleased)", "[V1]"])
            XCTAssertEqual(mgr.sourceVideoID(for: saved), "vid_showtime_test")

            // On-File Audio Match must NEVER promote an uploader channel or junk string into artist
            let applied = mgr.applyAutoIdentifiedMetadata(
                relativePath: saved.relativePath,
                title: "Showtime",
                artist: "T-Series",
                album: "Single",
                genre: nil,
                isrc: nil,
                coverImage: nil,
                source: "On-File Audio Match",
                forceOverwriteVerified: false
            )
            XCTAssertTrue(applied)
            XCTAssertNil(mgr.items.first(where: { $0.relativePath == saved.relativePath })?.artist)
            XCTAssertEqual(mgr.items.first(where: { $0.relativePath == saved.relativePath })?.uploaderName, "Pixion")

            // Real catalog verification promotes real artist & clears temporary uploader credit
            let promoted = mgr.applyAutoIdentifiedMetadata(
                relativePath: saved.relativePath,
                title: "Showtime",
                artist: "Ye",
                album: "BULLY",
                genre: "Hip-Hop/Rap",
                isrc: nil,
                coverImage: nil,
                source: "YouTube Music",
                forceOverwriteVerified: true
            )
            XCTAssertTrue(promoted)
            let updated = mgr.items.first(where: { $0.relativePath == saved.relativePath })
            XCTAssertEqual(updated?.artist, "Ye")
            XCTAssertNil(updated?.uploaderName)
        }
    }

    func testExtensiveSongLabelingYouTubeIndieChannelLocalFilesAndGuards() {
        // Unlisted indie channel matching artist in title ("Title - IndieArtist" on "IndieArtist")
        let indie = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "Midnight Echoes - NeonHarbor (Official Audio)",
            rawAuthor: "NeonHarbor"
        )
        XCTAssertEqual(indie.title, "Midnight Echoes")
        XCTAssertEqual(indie.artist, "NeonHarbor")
        XCTAssertNil(indie.uploader)

        // Fan / leak channels never become artist
        let unknownFan = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: "WORlD WAR 3",
            rawAuthor: "userunkn0wn"
        )
        XCTAssertEqual(unknownFan.title, "WORlD WAR 3")
        XCTAssertNil(unknownFan.artist)
        XCTAssertEqual(unknownFan.uploader, "userunkn0wn")

        // Local file labeling with embedded tags + redundant "Artist - Title"
        let embeddedLocal = ArtistDatabase.sanitizeLocalFileTrackDetails(
            rawTitle: "C418 - Warmth",
            rawArtistTag: "C418",
            fileName: "C418 - Warmth.mp3"
        )
        XCTAssertEqual(embeddedLocal.title, "Warmth")
        XCTAssertEqual(embeddedLocal.artist, "C418")

        // Track-numbered untagged local file preserves artist/title order & extracts release tags
        let numberedLocal = ArtistDatabase.sanitizeLocalFileTrackDetails(
            rawTitle: "01. Frank Ocean - Self Control (unreleased)",
            rawArtistTag: nil,
            fileName: "01. Frank Ocean - Self Control (unreleased).m4a"
        )
        XCTAssertEqual(numberedLocal.title, "Self Control")
        XCTAssertEqual(numberedLocal.artist, "Frank Ocean")
        XCTAssertEqual(numberedLocal.smallLabels, ["(unreleased)"])

        // Overwrite guards prevent unrelated artist or song hijack on local files
        XCTAssertFalse(
            SongIdentificationService.shouldAcceptIdentifiedCandidate(
                candidateTitle: "Completely Different Song",
                candidateArtist: "Other Artist",
                candidateSource: "LRCLIB",
                seedTitle: "Warmth",
                seedArtist: "C418",
                bareFileTitle: "C418 - Warmth",
                isLocalFileImport: true
            )
        )
        XCTAssertFalse(
            SongIdentificationService.shouldAcceptIdentifiedCandidate(
                candidateTitle: "Warmth (Piano Trio Tribute)",
                candidateArtist: "Vitamin String Quartet",
                candidateSource: "Shazam",
                seedTitle: "Warmth",
                seedArtist: "C418",
                bareFileTitle: "C418 - Warmth",
                isLocalFileImport: true
            )
        )
    }

    func testAutoPlayWhenPlayerOpensAndPlaybackRateClamping() {
        XCTAssertEqual(MediaManager.effectivePlaybackRate(0.0), 1.0)
        XCTAssertEqual(MediaManager.effectivePlaybackRate(-1.0), 1.0)
        XCTAssertEqual(MediaManager.effectivePlaybackRate(.nan), 1.0)
        XCTAssertEqual(MediaManager.effectivePlaybackRate(1.25), 1.25)
        XCTAssertEqual(MediaManager.effectivePlaybackRate(8.0), 4.0)

        // Newly started track still paused (e.g. sheet presentation / WebKit pause race): must enforce auto-play.
        XCTAssertTrue(MediaManager.shouldEnforceStartupAutoPlay(
            userDidPause: false,
            hasCurrentItem: true,
            isActuallyRunning: false,
            hasObservedAdvance: false,
            elapsedSincePlayStart: 0.3
        ))
        // Even if timeControlStatus briefly reported playing, re-kick if paused inside the initial 2.5s open window.
        XCTAssertTrue(MediaManager.shouldEnforceStartupAutoPlay(
            userDidPause: false,
            hasCurrentItem: true,
            isActuallyRunning: false,
            hasObservedAdvance: true,
            elapsedSincePlayStart: 1.2
        ))
        // After playback is established (> 2.5s) or already running or user explicitly paused, never fight user.
        XCTAssertFalse(MediaManager.shouldEnforceStartupAutoPlay(
            userDidPause: true,
            hasCurrentItem: true,
            isActuallyRunning: false,
            hasObservedAdvance: false,
            elapsedSincePlayStart: 0.2
        ))
        XCTAssertFalse(MediaManager.shouldEnforceStartupAutoPlay(
            userDidPause: false,
            hasCurrentItem: true,
            isActuallyRunning: true,
            hasObservedAdvance: false,
            elapsedSincePlayStart: 0.2
        ))
        XCTAssertFalse(MediaManager.shouldEnforceStartupAutoPlay(
            userDidPause: false,
            hasCurrentItem: true,
            isActuallyRunning: false,
            hasObservedAdvance: true,
            elapsedSincePlayStart: 10.0
        ))
        XCTAssertFalse(MediaManager.shouldEnforceStartupAutoPlay(
            userDidPause: false,
            hasCurrentItem: false,
            isActuallyRunning: false,
            hasObservedAdvance: false,
            elapsedSincePlayStart: 0.1
        ))
    }

    func testSABROrUMPURLAndInvalidMediaPayloadHeaderDetection() {
        XCTAssertTrue(WebMediaDownloader.isSABROrUMPURL(
            URL(string: "https://rr1---sn.googlevideo.com/videoplayback?ump=1&mime=audio%2Fmp4")!
        ))
        XCTAssertTrue(WebMediaDownloader.isSABROrUMPURL(
            URL(string: "https://rr1---sn.googlevideo.com/videoplayback?sabr=1&mime=audio/mp4")!
        ))
        XCTAssertTrue(WebMediaDownloader.isSABROrUMPURL(
            URL(string: "https://rr1---sn.googlevideo.com/videoplayback?sabr%3d1&clen=12345")!
        ))
        XCTAssertFalse(WebMediaDownloader.isSABROrUMPURL(
            URL(string: "https://rr1---sn.googlevideo.com/videoplayback?mime=audio%2Fmp4&clen=4194304")!
        ))

        let sabrMalformedPayload = Data([0x2C, 0x1D, 0x0D, 0x0A, 0x15])
            + Data("sabr.malformed_config".utf8)
            + Data([0x10, 0x02, 0x1A, 0x02, 0x20, 0x04, 0x0D, 0x0A])
        XCTAssertEqual(sabrMalformedPayload.count, 34)
        XCTAssertTrue(WebMediaDownloader.isInvalidMediaPayloadHeader(sabrMalformedPayload))
        XCTAssertTrue(WebMediaDownloader.isInvalidMediaPayloadHeader(Data()))
        XCTAssertTrue(WebMediaDownloader.isInvalidMediaPayloadHeader(Data("<!DOCTYPE html><html>blocked</html>".utf8)))
        XCTAssertTrue(WebMediaDownloader.isInvalidMediaPayloadHeader(Data("{\"error\":\"forbidden\"}".utf8)))
        XCTAssertTrue(WebMediaDownloader.isInvalidMediaPayloadHeader(Data("<Error><Code>AccessDenied</Code></Error>".utf8)))

        let validMP4Header = Data([0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70, 0x6D, 0x70, 0x34, 0x32])
        XCTAssertFalse(WebMediaDownloader.isInvalidMediaPayloadHeader(validMP4Header))
        XCTAssertFalse(WebMediaDownloader.isInvalidMediaPayloadHeader(Data([0x49, 0x44, 0x33, 0x03, 0x00])))
        XCTAssertFalse(WebMediaDownloader.isInvalidMediaPayloadHeader(Data("audio-1".utf8)))
    }

    func testFastImportRejectsSABRPayloadAndExistingMediaItemSkipsBrokenStub() throws {
        let mgr = MediaManager.shared
        let dir = FileManager.default.temporaryDirectory
        let sabrPayload = Data([0x2C, 0x1D, 0x0D, 0x0A, 0x15])
            + Data("sabr.malformed_config".utf8)
            + Data([0x10, 0x02, 0x1A, 0x02, 0x20, 0x04, 0x0D, 0x0A])

        let badTemp = dir.appendingPathComponent("sabr_bad_\(UUID().uuidString).mp4")
        try sabrPayload.write(to: badTemp)
        let badVideoID = "sabrBad\(UUID().uuidString.prefix(6))"
        let rejected = mgr.fastImportDownloadedFile(
            from: badTemp,
            preferredFileName: "SABRBad_\(UUID().uuidString).mp4",
            title: "Warmth",
            artist: "C418",
            durationSeconds: 238,
            sourceVideoID: badVideoID,
            playlistID: nil,
            enqueueSongID: false,
            flushState: false
        )
        XCTAssertNil(rejected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: badTemp.path))
        XCTAssertNil(mgr.existingMediaItem(forVideoID: badVideoID))

        let goodTemp = dir.appendingPathComponent("sabr_good_\(UUID().uuidString).m4a")
        try Data("audio-valid-mock".utf8).write(to: goodTemp)
        let testVideoID = "sabrVid\(UUID().uuidString.prefix(6))"
        guard let imported = mgr.fastImportDownloadedFile(
            from: goodTemp,
            preferredFileName: "SABRGood_\(UUID().uuidString).m4a",
            title: "Warmth",
            artist: "C418",
            durationSeconds: 238,
            sourceVideoID: testVideoID,
            playlistID: nil,
            enqueueSongID: false,
            flushState: false
        ) else {
            return XCTFail("Expected valid mock audio import to succeed")
        }
        defer { mgr.delete(imported) }

        XCTAssertEqual(mgr.existingMediaItem(forVideoID: testVideoID)?.relativePath, imported.relativePath)

        // Simulate a 31-byte sabr.malformed_config stub left on disk from an earlier version:
        // existingMediaItem(forVideoID:) must ignore it so playback re-downloads a clean file.
        try sabrPayload.write(to: imported.fileURL)
        XCTAssertNil(mgr.existingMediaItem(forVideoID: testVideoID))

        let savedError = mgr.errorMessage
        XCTAssertFalse(mgr.play(imported))
        XCTAssertFalse(FileManager.default.fileExists(atPath: imported.fileURL.path))
        mgr.errorMessage = savedError
    }

    func testSelectPreferredHLSVariantAndPast1MiBReachabilityOffset() {
        let vp9High = HLSQualityVariant(
            id: "vp9_720",
            label: "720p",
            width: 1280,
            height: 720,
            peakBitrate: 550_000,
            variantURL: URL(string: "https://example.com/vp9_720.m3u8")!,
            audioGroupID: "234",
            codecs: "vp09.00.40.08,mp4a.40.2"
        )
        let avcHE = HLSQualityVariant(
            id: "avc_720_he",
            label: "720p",
            width: 1280,
            height: 720,
            peakBitrate: 190_000,
            variantURL: URL(string: "https://example.com/avc_720_he.m3u8")!,
            audioGroupID: "233",
            codecs: "avc1.640020,mp4a.40.5"
        )
        let avcLC = HLSQualityVariant(
            id: "avc_720_lc",
            label: "720p",
            width: 1280,
            height: 720,
            peakBitrate: 243_822,
            variantURL: URL(string: "https://example.com/avc_720_lc.m3u8")!,
            audioGroupID: "234",
            codecs: "avc1.640020,mp4a.40.2"
        )
        let av1High = HLSQualityVariant(
            id: "av1_1080",
            label: "1080p",
            width: 1920,
            height: 1080,
            peakBitrate: 900_000,
            variantURL: URL(string: "https://example.com/av1_1080.m3u8")!,
            audioGroupID: "234",
            codecs: "av01.0.08M.08,mp4a.40.2"
        )
        let picked = WebMediaDownloader.selectPreferredHLSVariant(from: [vp9High, avcHE, avcLC, av1High])
        XCTAssertEqual(picked?.id, "avc_720_lc")
        XCTAssertEqual(picked?.audioGroupID, "234")

        // Past-1MiB reachability check must always exceed 1,048,576 bytes when clen > 1.05 MB
        // (catches YouTube's 1 MiB PO-token block on 1.2-1.4 MB audio tracks like wGIOVWPEPgc/RUsUQ9tRHHQ).
        XCTAssertNil(YouTubeStreamResolver.reachabilityProbeMidOffset(forContentLength: 900_000))
        if let mid123 = YouTubeStreamResolver.reachabilityProbeMidOffset(forContentLength: 1_236_960) {
            XCTAssertGreaterThanOrEqual(mid123, 1_048_576)
            XCTAssertLessThan(mid123 + 1023, 1_236_960)
        } else {
            XCTFail("Expected reachability mid offset for 1.23 MB track")
        }
        if let mid455 = YouTubeStreamResolver.reachabilityProbeMidOffset(forContentLength: 4_557_665) {
            XCTAssertGreaterThanOrEqual(mid455, 1_048_576)
        } else {
            XCTFail("Expected reachability mid offset for 4.55 MB track")
        }
    }

    @MainActor
    func testEndToEndVisionOSHLSFormatCacheMuxAndPlaybackInSimulator() async throws {
        // 1. Build a real 3.0s H.264 video-only MP4 using Apple AVAssetWriter (matches fMP4/MP4 HLS video track)
        let tempDir = FileManager.default.temporaryDirectory
        let videoFixtureURL = tempDir.appendingPathComponent("e2e_h264_\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: videoFixtureURL) }

        let writer = try AVAssetWriter(outputURL: videoFixtureURL, fileType: .mp4)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        let pbAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64,
            kCVPixelBufferHeightKey as String: 64
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: pbAttrs)
        XCTAssertTrue(writer.canAdd(videoInput))
        writer.add(videoInput)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let fps: Int32 = 10
        for frameIdx in 0..<30 {
            while !videoInput.isReadyForMoreMediaData {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            var pb: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, pbAttrs as CFDictionary, &pb)
            XCTAssertEqual(status, kCVReturnSuccess)
            if let pb {
                let pts = CMTime(value: CMTimeValue(frameIdx), timescale: fps)
                adaptor.append(pb, withPresentationTime: pts)
            }
        }
        videoInput.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "AVAssetWriter failed: \(writer.error?.localizedDescription ?? "unknown")")
        let h264MP4Data = try Data(contentsOf: videoFixtureURL)
        XCTAssertGreaterThan(h264MP4Data.count, 500)

        // 2. Build 3 real ID3-prefixed ADTS AAC-LC segments (exact format served by YouTube VISIONOS Group 234)
        //    Each segment has 45x 28-byte 44.1kHz stereo AAC-LC frames => 3 * 45 = 135 frames (~3.13s total, AV_NOPTS_VALUE dts)
        let id3Header = Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        let adtsFrame = Data([
            0xFF, 0xF1, 0x50, 0x80, 0x03, 0x9F, 0xFC, 0xDC,
            0x00, 0x4C, 0x61, 0x76, 0x63, 0x36, 0x33, 0x2E,
            0x31, 0x2E, 0x31, 0x30, 0x32, 0x00, 0x42, 0x20,
            0x08, 0xC1, 0x18, 0x38
        ])
        var adtsSegment = id3Header
        for _ in 0..<45 {
            adtsSegment.append(adtsFrame)
        }

        // 3. Serve VISIONOS-format master.m3u8 (with higher-bitrate VP9 trap + H.264/AAC-LC variant + audio group 234) on loopback
        let masterPlaylist = """
        #EXTM3U
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-MEDIA:URI="/audio_233.m3u8",TYPE=AUDIO,GROUP-ID="233",NAME="Default",DEFAULT=YES,AUTOSELECT=YES
        #EXT-X-MEDIA:URI="/audio_234.m3u8",TYPE=AUDIO,GROUP-ID="234",NAME="Default",DEFAULT=YES,AUTOSELECT=YES
        #EXT-X-STREAM-INF:BANDWIDTH=600000,CODECS="vp09.00.40.08,mp4a.40.2",RESOLUTION=1280x720,AUDIO="234"
        /vp9_trap.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=243822,CODECS="avc1.640020,mp4a.40.2",RESOLUTION=1114x720,AUDIO="234"
        /avc_720.m3u8
        """
        let audio234Playlist = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-TARGETDURATION:2
        #EXTINF:1.045,
        /aseg0/file/seg.ts
        #EXTINF:1.045,
        /aseg1/file/seg.ts
        #EXTINF:1.045,
        /aseg2/file/seg.ts
        #EXT-X-ENDLIST
        """
        let avc720Playlist = """
        #EXTM3U
        #EXT-X-VERSION:6
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-TARGETDURATION:4
        #EXTINF:3.0,
        /vseg0/file/seg.m4s
        #EXT-X-ENDLIST
        """

        let routes: [String: (mime: String, body: Data)] = [
            "/master.m3u8": ("application/vnd.apple.mpegurl", Data(masterPlaylist.utf8)),
            "/audio_234.m3u8": ("application/vnd.apple.mpegurl", Data(audio234Playlist.utf8)),
            "/avc_720.m3u8": ("application/vnd.apple.mpegurl", Data(avc720Playlist.utf8)),
            "/aseg0/file/seg.ts": ("application/octet-stream", adtsSegment),
            "/aseg1/file/seg.ts": ("application/octet-stream", adtsSegment),
            "/aseg2/file/seg.ts": ("application/octet-stream", adtsSegment),
            "/vseg0/file/seg.m4s": ("video/mp4", h264MP4Data)
        ]

        let listener = try NWListener(using: .tcp)
        let queue = DispatchQueue(label: "com.musejrm.e2e.hls.test")
        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let req = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let path = req.components(separatedBy: "\r\n").first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                let response: Data
                if let hit = routes[path] {
                    let hdr = "HTTP/1.1 200 OK\r\nContent-Type: \(hit.mime)\r\nContent-Length: \(hit.body.count)\r\nConnection: close\r\n\r\n"
                    response = Data(hdr.utf8) + hit.body
                } else {
                    response = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                }
                conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            let gate = ResumeOnceGate()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.claim() {
                        cont.resume(returning: listener.port?.rawValue ?? 0)
                    }
                case .failed(let err):
                    if gate.claim() {
                        cont.resume(throwing: err)
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }
        XCTAssertGreaterThan(port, 0)

        let masterURL = URL(string: "http://127.0.0.1:\(port)/master.m3u8")!
        let hlsMedia = DetectedBrowserMedia(
            url: masterURL,
            pairedAudioURL: nil,
            isHLS: true,
            isAudio: false,
            title: "E2E VisionOS Track",
            author: "Test Artist",
            qualityLabel: "HLS Multi-Quality",
            referer: nil,
            customHeaders: ["User-Agent": YouTubeStreamResolver.visionOSUserAgent],
            durationSeconds: 3.0,
            isActivelyPlaying: true
        )

        let mgr = MediaManager.shared
        let downloader = WebMediaDownloader.shared
        let savedErr = mgr.errorMessage
        var createdItems: [MediaItem] = []
        defer {
            mgr.pause()
            for item in createdItems {
                mgr.delete(item)
            }
            mgr.errorMessage = savedErr
        }

        // 4A. End-to-end Audio-Only HLS cache -> FFmpeg remuxAudioTrackToM4A (with ADTS->ASC + timestamp fix) -> AVFoundation + MediaManager.play
        guard let audioItem = await downloader.downloadGroupTrackOffline(
            hlsMedia,
            fallbackStreams: [],
            sourceVideoID: nil,
            preferAudioOnly: true
        ) else {
            return XCTFail("HLS audio-only downloadGroupTrackOffline returned nil")
        }
        createdItems.append(audioItem)
        XCTAssertEqual(audioItem.fileURL.pathExtension.lowercased(), "m4a")
        let audioAsset = AVURLAsset(url: audioItem.fileURL)
        let audioPlayable = try await audioAsset.load(.isPlayable)
        let audioDuration = try await audioAsset.load(.duration).seconds
        let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
        print("[E2E-SIM] audio-only file=\(audioItem.fileName) playable=\(audioPlayable) dur=\(audioDuration)s aTracks=\(audioTracks.count)")
        XCTAssertTrue(audioPlayable, "Remuxed M4A must be natively playable by AVFoundation")
        XCTAssertGreaterThan(audioDuration, 2.5, "ADTS AAC timestamps must preserve full ~3.13s duration, not collapse to ~0.003s")
        XCTAssertGreaterThanOrEqual(audioTracks.count, 1)

        mgr.errorMessage = nil
        XCTAssertTrue(mgr.play(audioItem))
        XCTAssertTrue(mgr.isPlaying)
        XCTAssertNil(mgr.errorMessage)
        mgr.pause()

        // 4B. End-to-end Video+Audio HLS cache (must skip higher-bitrate VP9 trap and pick H.264 + Audio 234) -> FFmpeg muxVideoAndAudioToMP4 -> AVPlayer
        guard let videoItem = await downloader.downloadGroupTrackOffline(
            hlsMedia,
            fallbackStreams: [],
            sourceVideoID: nil,
            preferAudioOnly: false
        ) else {
            return XCTFail("HLS video+audio downloadGroupTrackOffline returned nil")
        }
        createdItems.append(videoItem)
        XCTAssertEqual(videoItem.fileURL.pathExtension.lowercased(), "mp4")
        let videoAsset = AVURLAsset(url: videoItem.fileURL)
        let videoPlayable = try await videoAsset.load(.isPlayable)
        let videoDuration = try await videoAsset.load(.duration).seconds
        let vTracks = try await videoAsset.loadTracks(withMediaType: .video)
        let aTracks = try await videoAsset.loadTracks(withMediaType: .audio)
        print("[E2E-SIM] video+audio file=\(videoItem.fileName) playable=\(videoPlayable) dur=\(videoDuration)s vTracks=\(vTracks.count) aTracks=\(aTracks.count)")
        XCTAssertTrue(videoPlayable, "Muxed MP4 must be natively playable by AVFoundation")
        XCTAssertGreaterThan(videoDuration, 2.5)
        XCTAssertGreaterThanOrEqual(vTracks.count, 1)
        XCTAssertGreaterThanOrEqual(aTracks.count, 1)

        mgr.errorMessage = nil
        XCTAssertTrue(mgr.play(videoItem))
        let deadline = Date().addingTimeInterval(15.0)
        while Date() < deadline {
            if let st = mgr.player?.currentItem?.status, st == .readyToPlay || st == .failed {
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(mgr.player?.currentItem?.status, .readyToPlay)
        XCTAssertNil(mgr.errorMessage)
    }

    func testForeignLyricsPronunciationHelper() {
        // Chinese -> Mandarin Pinyin with tone marks
        let zh = LyricsPronunciationHelper.pronunciation(for: "我爱你", songScript: .chinese)
        XCTAssertNotNil(zh)
        XCTAssertTrue(zh?.contains("wǒ") == true || zh?.contains("ài") == true, "Expected tone-marked Pinyin, got: \(zh ?? "nil")")

        // Japanese -> Romaji (and Kanji-only line inside Japanese song stays Romaji, not Mandarin Pinyin)
        let ja = LyricsPronunciationHelper.pronunciation(for: "夢ならばどれほどよかったでしょう", songScript: .japanese)
        XCTAssertNotNil(ja)
        XCTAssertTrue(ja?.lowercased().contains("yume") == true, "Expected Japanese Romaji, got: \(ja ?? "nil")")

        let jaKanjiOnly = LyricsPronunciationHelper.detectLineScript("夢", songScript: .japanese)
        XCTAssertEqual(jaKanjiOnly, .japanese)

        // Korean -> Romanization
        let ko = LyricsPronunciationHelper.pronunciation(for: "사랑해", songScript: .korean)
        XCTAssertNotNil(ko)
        XCTAssertFalse(ko?.isEmpty ?? true)

        // English / Latin-script lyrics must return nil (no redundant subtitle)
        XCTAssertNil(LyricsPronunciationHelper.pronunciation(for: "Flashing lights, lights, lights"))
    }

    func testLookupGenreCatalogMatching() {
        XCTAssertEqual(LookupGenreCatalog.match(query: "rock")?.id, "rock")
        XCTAssertEqual(LookupGenreCatalog.match(query: "Rock Radio")?.id, "rock")
        XCTAssertEqual(LookupGenreCatalog.match(query: "classic rock")?.id, "classic-rock")
        XCTAssertEqual(LookupGenreCatalog.match(query: "hip hop")?.id, "hip-hop")
        XCTAssertEqual(LookupGenreCatalog.match(query: "r&b")?.id, "rnb")
        XCTAssertEqual(LookupGenreCatalog.match(query: "kpop")?.id, "kpop")
        XCTAssertEqual(LookupGenreCatalog.match(query: "lofi")?.id, "lofi")
        XCTAssertNil(LookupGenreCatalog.match(query: "Kanye West"))
        XCTAssertNil(LookupGenreCatalog.match(query: "Flashing Lights"))
    }

    func testPlayerAnd3DotAuditFixes() {
        // 1. Leading dots must be stripped so renaming can never hide a song as a dotfile
        XCTAssertEqual(MediaManager.sanitizedDisplayName(".hidden song"), "hidden song")
        XCTAssertEqual(MediaManager.sanitizedDisplayName("..."), "")
        XCTAssertEqual(MediaManager.sanitizedDisplayName("My/Song:Name"), "MySongName")

        // 2. RepeatMode.all on a 1-song playlist must loop instead of falling through to Discover Queue
        XCTAssertFalse(
            MediaManager.shouldFallbackToDiscoverForSingleTrackQueue(
                activeQueueCount: 1,
                hasQueuedUpNext: false,
                repeatMode: .all,
                isVideo: false
            )
        )
        XCTAssertTrue(
            MediaManager.shouldFallbackToDiscoverForSingleTrackQueue(
                activeQueueCount: 1,
                hasQueuedUpNext: false,
                repeatMode: .off,
                isVideo: false
            )
        )

        // 3. Interruption .ended must never auto-resume music the user explicitly paused
        XCTAssertFalse(
            MediaManager.shouldAttemptResumeAfterInterruption(
                wasPlayingBeforeInterruption: false,
                optionsRaw: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
                userDidPause: true
            )
        )
        XCTAssertTrue(
            MediaManager.shouldAttemptResumeAfterInterruption(
                wasPlayingBeforeInterruption: true,
                optionsRaw: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
                userDidPause: false
            )
        )
    }

    func testOfficialSongFilterKeepsStudioAndRemasterAndDropsClutter() {
        let candidates: [LookupSongMatch] = [
            LookupSongMatch(id: "1", title: "Owner of a Lonely Heart", artistName: "Yes", albumName: "90125", durationSeconds: 267, artworkURL: nil),
            LookupSongMatch(id: "2", title: "Owner of a Lonely Heart (2009 Remaster)", artistName: "Yes", albumName: "90125 (Deluxe)", durationSeconds: 268, artworkURL: nil),
            LookupSongMatch(id: "3", title: "Owner of a Lonely Heart", artistName: "Yes", albumName: "Classic Yes", durationSeconds: 267, artworkURL: nil),
            LookupSongMatch(id: "4", title: "Owner of a Lonely Heart (Live At The Apollo)", artistName: "Yes", albumName: "Live at the Apollo", durationSeconds: 489, artworkURL: nil),
            LookupSongMatch(id: "5", title: "\"Owner of a Lonely Heart\" | 2017 Induction", artistName: "Yes", albumName: "Hall of Fame", durationSeconds: 361, artworkURL: nil),
            LookupSongMatch(id: "6", title: "Owner of a Lonely Heart (The Prince's Trust)", artistName: "Yes", albumName: "Benefit", durationSeconds: 343, artworkURL: nil),
            LookupSongMatch(id: "7", title: "Owner of a Lonely Heart 1983 Video", artistName: "Yes", albumName: "Videos", durationSeconds: 264, artworkURL: nil),
            LookupSongMatch(id: "8", title: "Owner of a Lonely Heart", artistName: "Max Graham Vs Yes", albumName: "Club Hits", durationSeconds: 182, artworkURL: nil),
            LookupSongMatch(id: "9", title: "Owner of a Lonely Heart (Karaoke Version)", artistName: "The Karaoke Channel", albumName: "Karaoke Hits", durationSeconds: 265, artworkURL: nil),
        ]

        // Standard search keeps ONLY the official studio version + official remaster (deduped)
        let standard = TrendingArtistsService.filterOfficialSongs(candidates, query: "Owner of a lonely heart")
        XCTAssertEqual(standard.map(\.id), ["1", "2"])

        // Explicitly searching "live" allows live versions
        let withLive = TrendingArtistsService.filterOfficialSongs(candidates, query: "Owner of a lonely heart live")
        XCTAssertTrue(withLive.contains(where: { $0.id == "4" }))
        XCTAssertFalse(withLive.contains(where: { $0.id == "9" }))

        // Edge case 1: Legitimate song titles containing "live" or "video" MUST pass even when searching only the artist!
        let legitWordTitles: [LookupSongMatch] = [
            LookupSongMatch(id: "oasis1", title: "Live Forever", artistName: "Oasis", albumName: "Definitely Maybe", durationSeconds: 276, artworkURL: nil),
            LookupSongMatch(id: "oasis2", title: "Live Forever (Live at Knebworth)", artistName: "Oasis", albumName: "Knebworth 1996 (Live)", durationSeconds: 310, artworkURL: nil),
            LookupSongMatch(id: "ldr1", title: "Video Games", artistName: "Lana Del Rey", albumName: "Born to Die", durationSeconds: 282, artworkURL: nil),
        ]
        let oasisFiltered = TrendingArtistsService.filterOfficialSongs(legitWordTitles, query: "Oasis")
        XCTAssertTrue(oasisFiltered.contains(where: { $0.id == "oasis1" }))
        XCTAssertFalse(oasisFiltered.contains(where: { $0.id == "oasis2" }))
        let ldrFiltered = TrendingArtistsService.filterOfficialSongs(legitWordTitles, query: "Lana Del Rey")
        XCTAssertTrue(ldrFiltered.contains(where: { $0.id == "ldr1" }))

        // Edge case 2: Unmarked obscure cover artist is suppressed via Deezer licensed popularity rank,
        // while two genuinely famous songs sharing a title ("Hello" by Adele & Lionel Richie) BOTH survive!
        let coverCheck: [LookupSongMatch] = [
            LookupSongMatch(id: "yes", title: "Owner of a Lonely Heart", artistName: "Yes", albumName: "90125", durationSeconds: 267, artworkURL: nil),
            LookupSongMatch(id: "indie", title: "Owner of a Lonely Heart", artistName: "Alex Rivera", albumName: "80s Sessions", durationSeconds: 250, artworkURL: nil),
            LookupSongMatch(id: "adele", title: "Hello", artistName: "Adele", albumName: "25", durationSeconds: 295, artworkURL: nil),
            LookupSongMatch(id: "lionel", title: "Hello", artistName: "Lionel Richie", albumName: "Can't Slow Down", durationSeconds: 251, artworkURL: nil),
        ]
        let ranks: [String: Int] = [
            "owner of a lonely heart|yes": 880_000,
            "owner of a lonely heart|alex rivera": 4_200,
            "hello|adele": 940_000,
            "hello|lionel richie": 760_000,
        ]
        let officialOnly = TrendingArtistsService.filterOfficialSongs(coverCheck, query: "Owner of a lonely heart", popularityRanks: ranks)
        XCTAssertTrue(officialOnly.contains(where: { $0.id == "yes" }))
        XCTAssertFalse(officialOnly.contains(where: { $0.id == "indie" }))
        let helloOfficial = TrendingArtistsService.filterOfficialSongs(coverCheck, query: "Hello", popularityRanks: ranks)
        XCTAssertTrue(helloOfficial.contains(where: { $0.id == "adele" }))
        XCTAssertTrue(helloOfficial.contains(where: { $0.id == "lionel" }))
    }

    func testLookupQueryMatchIgnoresSpacingAndUnfinishedArtistNames() {
        func match(_ title: String, _ artist: String, _ query: String) -> TrendingArtistsService.LookupQueryMatch {
            TrendingArtistsService.lookupQueryMatch(title: title, artist: artist, query: query)
        }
        XCTAssertEqual(match("NOSTYLIST", "Destroy Lonely", "no stylist destroy"), .titleAndArtist)
        XCTAssertEqual(match("NOSTYLIST", "Destroy Lonely", "nostylist by destroy lonely"), .titleAndArtist)
        XCTAssertEqual(match("NOSTYLIST", "Destroy Lonely", "destroy lonely no stylist"), .titleAndArtist)
        XCTAssertEqual(match("NOSTYLIST", "Destroy Lonely", "No Stylist"), .titleOnly)
        XCTAssertEqual(match("President (feat. Ken Carson)", "Southside", "president ken carson"), .titleAndArtist)

        XCTAssertEqual(match("No Stylist (feat. Drake)", "French Montana", "no stylist destroy"), .none)
        XCTAssertEqual(match("ONTHEFLOOR", "Destroy Lonely", "no stylist destroy"), .none)
        XCTAssertEqual(match("Freeze X Rockstar made carti", "CALLNINE88", "rockstar made carti"), .none)
        XCTAssertEqual(match("NOSTYLIST", "Destroy Lonely", "destroy lonely"), .none)
        XCTAssertEqual(match("NOSTYLIST", "Destroy Lonely", ""), .none)
    }

    func testLookupAddsReleasedSongsThatAppleSearchMisses() {
        // What Apple and Deezer really return for "no stylist destroy".
        let apple: [LookupSongMatch] = [
            LookupSongMatch(id: "a1", title: "risk", artistName: "Destroy Lonely", albumName: "</3³", durationSeconds: 150, artworkURL: nil),
            LookupSongMatch(id: "a2", title: "No Stylist (feat. Drake)", artistName: "French Montana", albumName: "MONTANA", durationSeconds: 192, artworkURL: nil),
        ]
        func row(_ id: Int, _ title: String, _ artist: String, _ album: String, _ rank: Int) -> [String: Any] {
            ["id": id, "title": title, "duration": 180, "rank": rank, "readable": true,
             "artist": ["name": artist], "album": ["title": album]]
        }
        let deezer = TrendingArtistsService.parseDeezerCatalogRows([
            row(1, "NOSTYLIST", "Destroy Lonely", "NO STYLIST", 525_971),
            row(2, "NOSTYLIST", "Destroy Lonely", "NS+ (ULTRA)", 245_428),
            row(3, "ONTHEFLOOR", "Destroy Lonely", "NO STYLIST", 121_025),
            row(4, "NOSTYLIST (Karaoke Version)", "Destroy Lonely Karaoke", "Karaoke", 300_000),
            row(5, "NOSTYLIST", "Destroy Tributes", "Uploads", 900),
        ])
        let query = "no stylist destroy"
        let merged = TrendingArtistsService.mergeOfficialSongs(
            iTunes: apple, deezer: deezer.songs, query: query, popularityRanks: deezer.ranks
        )
        XCTAssertEqual(merged.map(\.id), ["a1", "a2", "dz-search-1"])
        XCTAssertEqual(merged.last?.durationSeconds, 180)

        let ranked = TrendingArtistsService.rankLookupSongs(merged, query: query, popularityRanks: deezer.ranks)
        XCTAssertEqual(ranked.first?.title, "NOSTYLIST")
        let order = TrendingArtistsService.preferredLookupSectionOrder(
            query: query,
            results: LookupCatalogResults(artists: [], albums: [], songs: ranked)
        )
        XCTAssertEqual(order.first, .songs)

        // Typing only the title adds the well-known song, not a cover band's version of it.
        let covers = TrendingArtistsService.parseDeezerCatalogRows([
            row(7, "Bohemian Rhapsody", "Queen", "A Night at the Opera", 780_000),
            row(8, "Bohemian Rhapsody", "Hindley Street Country Club", "Covers Band", 213_257),
        ])
        XCTAssertEqual(
            TrendingArtistsService.mergeOfficialSongs(
                iTunes: [], deezer: covers.songs, query: "bohemian rhapsody", popularityRanks: covers.ranks
            ).map(\.id),
            ["dz-search-7"]
        )

        // An artist's name is never split into a title and an artist.
        let oceanDrive = TrendingArtistsService.parseDeezerCatalogRows([row(6, "Frank", "Ocean Drive", "Frank", 400_000)])
        XCTAssertTrue(
            TrendingArtistsService.mergeOfficialSongs(
                iTunes: [], deezer: oceanDrive.songs, query: "Frank Ocean", popularityRanks: oceanDrive.ranks
            ).isEmpty
        )

        // Neither is a complete song title.
        let purple = TrendingArtistsService.parseDeezerCatalogRows([
            row(9, "Purple", "Rain", "Purple", 300_000),
            row(10, "Purple Rain", "Prince", "Purple Rain", 800_000),
        ])
        let purpleMerged = TrendingArtistsService.mergeOfficialSongs(
            iTunes: [], deezer: purple.songs, query: "purple rain", popularityRanks: purple.ranks
        )
        XCTAssertEqual(purpleMerged.map(\.id), ["dz-search-10"])

        // With only a title typed, a popular upload by an unknown artist isn't added.
        let unknown = TrendingArtistsService.parseDeezerCatalogRows([row(11, "Hello", "Zzqx Unknown Uploads", "Hello", 990_000)])
        XCTAssertTrue(
            TrendingArtistsService.mergeOfficialSongs(
                iTunes: [], deezer: unknown.songs, query: "hello", popularityRanks: unknown.ranks
            ).isEmpty
        )

        // Works when Apple returns nothing, and never duplicates a song Apple already has.
        XCTAssertEqual(
            TrendingArtistsService.mergeOfficialSongs(
                iTunes: [], deezer: deezer.songs, query: "nostylist destroy lonely", popularityRanks: deezer.ranks
            ).map(\.id),
            ["dz-search-1"]
        )
        let appleHasIt = [LookupSongMatch(id: "a3", title: "NOSTYLIST", artistName: "Destroy Lonely", albumName: "NO STYLIST", durationSeconds: 180, artworkURL: nil)]
        XCTAssertEqual(
            TrendingArtistsService.mergeOfficialSongs(
                iTunes: appleHasIt, deezer: deezer.songs, query: query, popularityRanks: deezer.ranks
            ).map(\.id),
            ["a3"]
        )
    }

    @MainActor
    func testSongSearchHistoryRecordFilterAndPerItemDelete() {
        let store = SongSearchHistoryStore.shared
        let original = store.entries
        defer {
            store.clearAll()
            for entry in original.reversed() {
                store.record(entry)
            }
        }

        store.clearAll()
        store.record("Owner of a Lonely Heart")
        store.record("Roundabout Yes")
        store.record("owner of a lonely heart") // case-insensitive dedupe moves to top

        XCTAssertEqual(store.entries.count, 2)
        XCTAssertEqual(store.entries.first, "owner of a lonely heart")
        XCTAssertEqual(store.filtered(matching: "round").count, 1)

        store.remove("Roundabout Yes")
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertFalse(store.entries.contains("Roundabout Yes"))
    }

    func testFilesImportOrientationDoesNotSwapArtistAndSong() {
        // Both "Song - Artist" and "Artist - Song" for an unknown indie artist must yield Title="if only you knew", Artist="Datfootdive"
        let songFirst = ArtistDatabase.parseTrackHints(
            rawTitle: "if only you knew - Datfootdive",
            rawArtistTag: nil,
            fileName: "if only you knew - Datfootdive.mp4",
            trustArtistTag: true
        )
        XCTAssertEqual(songFirst.songTitle, "if only you knew")
        XCTAssertEqual(songFirst.artistHint, "Datfootdive")

        let artistFirst = ArtistDatabase.parseTrackHints(
            rawTitle: "Datfootdive - if only you knew",
            rawArtistTag: nil,
            fileName: "Datfootdive - if only you knew.mp4",
            trustArtistTag: true
        )
        XCTAssertEqual(artistFirst.songTitle, "if only you knew")
        XCTAssertEqual(artistFirst.artistHint, "Datfootdive")

        // When a catalog confirms the swapped orientation of an untagged local file, shouldAcceptIdentifiedCandidate MUST accept it!
        XCTAssertTrue(
            SongIdentificationService.shouldAcceptIdentifiedCandidate(
                candidateTitle: "if only you knew",
                candidateArtist: "Datfootdive",
                candidateSource: "Alternate orientation + iTunes",
                seedTitle: "Datfootdive",
                seedArtist: "if only you knew",
                bareFileTitle: "if only you knew - Datfootdive",
                isLocalFileImport: true
            )
        )

        // Meanwhile an unrelated artist must STILL be rejected for an explicit local file artist.
        XCTAssertFalse(
            SongIdentificationService.shouldAcceptIdentifiedCandidate(
                candidateTitle: "if only you knew",
                candidateArtist: "Completely Different Singer",
                candidateSource: "iTunes",
                seedTitle: "if only you knew",
                seedArtist: "Datfootdive",
                bareFileTitle: "Datfootdive - if only you knew",
                isLocalFileImport: true
            )
        )
    }

    func testFrozenPlaybackAfterSiriInterruptionDetection() {
        // Frozen clock after Siri ends (exact 1:37 stuck bug) MUST trigger recovery.
        XCTAssertTrue(
            MediaManager.needsFrozenPlaybackRecovery(
                beforeTime: 97.0,
                afterTime: 97.0,
                userDidPause: false,
                isAudioInterrupted: false
            )
        )
        // Genuine advancing audio MUST NOT trigger unnecessary recovery.
        XCTAssertFalse(
            MediaManager.needsFrozenPlaybackRecovery(
                beforeTime: 97.0,
                afterTime: 98.1,
                userDidPause: false,
                isAudioInterrupted: false
            )
        )
        // User-paused or still-interrupted playback MUST NOT trigger recovery.
        XCTAssertFalse(
            MediaManager.needsFrozenPlaybackRecovery(
                beforeTime: 97.0,
                afterTime: 97.0,
                userDidPause: true,
                isAudioInterrupted: false
            )
        )
        XCTAssertFalse(
            MediaManager.needsFrozenPlaybackRecovery(
                beforeTime: 97.0,
                afterTime: 97.0,
                userDidPause: false,
                isAudioInterrupted: true
            )
        )
    }

    func testInterruptionBeganPreservesResumeIntentAcrossDoubleBeganAndConfigRace() {
        // Double `.began` (Siri + Maps / CallKit): 2nd `.began` arrives after 1st already paused (`isPlaying == false`).
        XCTAssertTrue(
            MediaManager.preserveResumeIntentOnInterruptionBegan(
                userDidPause: false,
                isPlaying: false,
                playerIsRunning: false,
                existingShouldResume: true,
                isRecoveringFromConfigChange: false
            )
        )
        // Config change (`AVAudioEngineConfigurationChange`) fires milliseconds before `.began` on BT A2DP -> HFP switch.
        XCTAssertTrue(
            MediaManager.preserveResumeIntentOnInterruptionBegan(
                userDidPause: false,
                isPlaying: false,
                playerIsRunning: false,
                existingShouldResume: false,
                isRecoveringFromConfigChange: true
            )
        )
        // Explicit user pause MUST NEVER be overridden under any combination of flags.
        XCTAssertFalse(
            MediaManager.preserveResumeIntentOnInterruptionBegan(
                userDidPause: true,
                isPlaying: true,
                playerIsRunning: true,
                existingShouldResume: true,
                isRecoveringFromConfigChange: true
            )
        )
    }

    func testOldDeviceUnavailableAndBluetoothAutoPlayGuardrails() {
        // Siri tearing down HFP while A2DP stays connected MUST NOT pause playback.
        XCTAssertFalse(
            MediaManager.shouldPauseOnOldDeviceUnavailable(
                isAudioInterrupted: false,
                currentRouteHasExternalOutput: true
            )
        )
        // Unplugging wired headphones / turning off Bluetooth completely MUST pause playback.
        XCTAssertTrue(
            MediaManager.shouldPauseOnOldDeviceUnavailable(
                isAudioInterrupted: false,
                currentRouteHasExternalOutput: false
            )
        )

        // Fresh Bluetooth connect after Bluetooth-disconnect pause MUST resume cleanly.
        XCTAssertTrue(
            MediaManager.shouldAutoPlayOnBluetoothRouteChange(
                isEnabled: true,
                isPlaying: false,
                isAudioInterrupted: false,
                userDidPause: true,
                pausedByOutputDisconnect: true,
                hasCurrentItem: true,
                isOtherAudioPlaying: false,
                previousRouteWasBluetooth: false,
                currentRouteIsBluetooth: true
            )
        )
        // HFP -> A2DP switch on ALREADY-connected AirPods after manual pause MUST NEVER auto-play.
        XCTAssertFalse(
            MediaManager.shouldAutoPlayOnBluetoothRouteChange(
                isEnabled: true,
                isPlaying: false,
                isAudioInterrupted: false,
                userDidPause: true,
                pausedByOutputDisconnect: false,
                hasCurrentItem: true,
                isOtherAudioPlaying: false,
                previousRouteWasBluetooth: true,
                currentRouteIsBluetooth: true
            )
        )
        // Connecting AirPods while user explicitly paused manually MUST NOT auto-play.
        XCTAssertFalse(
            MediaManager.shouldAutoPlayOnBluetoothRouteChange(
                isEnabled: true,
                isPlaying: false,
                isAudioInterrupted: false,
                userDidPause: true,
                pausedByOutputDisconnect: false,
                hasCurrentItem: true,
                isOtherAudioPlaying: false,
                previousRouteWasBluetooth: false,
                currentRouteIsBluetooth: true
            )
        )
        // Connecting AirPods while another app (YouTube/Instagram/Spotify) plays audio MUST NOT hijack it.
        XCTAssertFalse(
            MediaManager.shouldAutoPlayOnBluetoothRouteChange(
                isEnabled: true,
                isPlaying: false,
                isAudioInterrupted: false,
                userDidPause: false,
                pausedByOutputDisconnect: true,
                hasCurrentItem: true,
                isOtherAudioPlaying: true,
                previousRouteWasBluetooth: false,
                currentRouteIsBluetooth: true
            )
        )
        // Fresh Bluetooth connect with empty player starts random playlist when no other audio is playing.
        XCTAssertTrue(
            MediaManager.shouldAutoPlayOnBluetoothRouteChange(
                isEnabled: true,
                isPlaying: false,
                isAudioInterrupted: false,
                userDidPause: true,
                pausedByOutputDisconnect: false,
                hasCurrentItem: false,
                isOtherAudioPlaying: false,
                previousRouteWasBluetooth: false,
                currentRouteIsBluetooth: true
            )
        )
    }

    func testImportKeepAliveRespectsOtherAudioAndJamStaleEventRejection() {
        // When another app is playing audio, silent keep-alive MUST mixWithOthers (never steal AVAudioSession).
        XCTAssertEqual(
            ImportKeepAlive.audioSessionOptions(hasLoadedTrack: true, isOtherAudioPlaying: true),
            [.mixWithOthers]
        )
        XCTAssertEqual(
            ImportKeepAlive.audioSessionOptions(hasLoadedTrack: true, isOtherAudioPlaying: false),
            []
        )
        XCTAssertEqual(
            ImportKeepAlive.audioSessionOptions(hasLoadedTrack: false, isOtherAudioPlaying: false),
            [.mixWithOthers]
        )

        // Jam transient commands older than 15s (e.g. replayed from ntfy `since=all`) MUST be rejected.
        let now: TimeInterval = 1_800_000_000
        XCTAssertTrue(PartyQueueService.isStaleTransientEvent(eventTimestamp: now - 30, serverTime: nil, now: now))
        XCTAssertTrue(PartyQueueService.isStaleTransientEvent(eventTimestamp: now - 2, serverTime: now - 25, now: now))
        XCTAssertFalse(PartyQueueService.isStaleTransientEvent(eventTimestamp: now - 5, serverTime: now - 4, now: now))
    }

    func testEqualizerHEAACAndDoubleDurationGuard() {
        // Explicit HE-AAC v1/v2 SBR formats MUST be rejected by EqualizerAudioPlayer so MediaManager
        // seamlessly plays them via AVPlayer with accurate duration and full SBR high frequencies.
        XCTAssertTrue(EqualizerAudioPlayer.isHEAACFormatID(kAudioFormatMPEG4AAC_HE))
        XCTAssertTrue(EqualizerAudioPlayer.isHEAACFormatID(kAudioFormatMPEG4AAC_HE_V2))
        XCTAssertFalse(EqualizerAudioPlayer.isHEAACFormatID(kAudioFormatMPEG4AAC))

        // Implicit-SBR 2x duration mismatches (e.g. Get Em High 9:38 vs 4:49, Last Call 25:20 vs 12:40) MUST trip guard.
        XCTAssertTrue(EqualizerAudioPlayer.hasMismatchedFrameDuration(audioFileDuration: 578.0, containerDuration: 289.0))
        XCTAssertTrue(EqualizerAudioPlayer.hasMismatchedFrameDuration(audioFileDuration: 1520.0, containerDuration: 760.0))

        // Normal AAC-LC files match container duration closely and continue playing through EqualizerAudioPlayer.
        XCTAssertFalse(EqualizerAudioPlayer.hasMismatchedFrameDuration(audioFileDuration: 289.2, containerDuration: 289.0))
        XCTAssertFalse(EqualizerAudioPlayer.hasMismatchedFrameDuration(audioFileDuration: 180.0, containerDuration: nil))

        // ISO 14496-3 AudioSpecificConfig parsing & inflated 2x .m4a duration header detection:
        // AAC-LC 44100 Hz stereo -> AOT=2 (00010), freqIdx=4 (0100), ch=2 (0010) -> [0x12, 0x10]
        let aacLC44k = FFmpegMediaService.parseAACAudioSpecificConfig([0x12, 0x10])
        XCTAssertEqual(aacLC44k?.coreSampleRate, 44100)
        XCTAssertEqual(aacLC44k?.coreSamplesPerFrame, 1024)
        XCTAssertEqual(aacLC44k?.isExplicitSBR, false)

        // Implicit-SBR HE-AAC 22050 Hz core / 44100 Hz SBR -> AOT=2 (00010), freqIdx=7 (0111), ch=2 -> [0x13, 0x90]
        let heAAC22k = FFmpegMediaService.parseAACAudioSpecificConfig([0x13, 0x90])
        XCTAssertEqual(heAAC22k?.coreSampleRate, 22050)
        XCTAssertEqual(heAAC22k?.coreSamplesPerFrame, 1024)
        XCTAssertEqual(heAAC22k?.isExplicitSBR, false)

        // Get Em High (4:49 = 289s -> 6223 HE-AAC packets) claiming 9:38 (578s) MUST be detected & return ~289s.
        let repairedGetEmHigh = FFmpegMediaService.detectInflatedAACDuration(
            claimedDuration: 578.0,
            packetCount: 6223,
            coreSampleRate: 22050,
            coreSamplesPerFrame: 1024
        )
        XCTAssertNotNil(repairedGetEmHigh)
        XCTAssertEqual(repairedGetEmHigh ?? 0, 289.0, accuracy: 0.2)

        // Last Call (12:40 = 760s -> 16365 HE-AAC packets) claiming 25:20 (1520s) MUST be detected & return ~760s.
        let repairedLastCall = FFmpegMediaService.detectInflatedAACDuration(
            claimedDuration: 1520.0,
            packetCount: 16365,
            coreSampleRate: 22050,
            coreSamplesPerFrame: 1024
        )
        XCTAssertNotNil(repairedLastCall)
        XCTAssertEqual(repairedLastCall ?? 0, 760.0, accuracy: 0.2)

        // Healthy AAC-LC 4:49 (12446 packets at 44100 Hz) claiming 4:49 MUST NOT be flagged.
        XCTAssertNil(
            FFmpegMediaService.detectInflatedAACDuration(
                claimedDuration: 289.0,
                packetCount: 12446,
                coreSampleRate: 44100,
                coreSamplesPerFrame: 1024
            )
        )
    }

    /// One minute of silence laid out the way YouTube serves `.m4a` audio: a header that already states the full
    /// length, followed by fragments (`moof` + `mdat`) that hold the audio.
    private static func makeFragmentedM4A() -> Data {
        func be32(_ values: Int...) -> Data {
            values.reduce(into: Data()) { out, v in
                withUnsafeBytes(of: UInt32(v).bigEndian) { out.append(contentsOf: $0) }
            }
        }
        func be16(_ values: Int...) -> Data {
            values.reduce(into: Data()) { out, v in
                withUnsafeBytes(of: UInt16(v).bigEndian) { out.append(contentsOf: $0) }
            }
        }
        func box(_ type: String, _ parts: [Data]) -> Data {
            let body = parts.reduce(into: Data()) { $0.append($1) }
            return be32(8 + body.count) + Data(type.utf8) + body
        }
        func fullBox(_ type: String, _ versionAndFlags: Int, _ parts: [Data]) -> Data {
            box(type, [be32(versionAndFlags)] + parts)
        }
        func descriptor(_ tag: UInt8, _ body: Data) -> Data { Data([tag, UInt8(body.count)]) + body }

        let frame = Data([0x21, 0x10, 0x04, 0x60, 0x8c, 0x1c]) // one silent stereo AAC-LC packet
        let rate = 44_100, packetCount = 2_584, packetsPerFragment = 430
        let length = packetCount * 1_024
        let matrix = be32(0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000)

        let decoder = descriptor(4, Data([0x40, 0x15, 0, 0, 0]) + be32(128_000, 128_000) + descriptor(5, Data([0x12, 0x10])))
        let esds = fullBox("esds", 0, [descriptor(3, Data([0, 1, 0]) + decoder + descriptor(6, Data([2])))])
        let mp4a = box("mp4a", [be16(0, 0, 0, 1), be32(0, 0), be16(2, 16, 0, 0), be32(rate << 16), esds])
        let stbl = box("stbl", [
            fullBox("stsd", 0, [be32(1), mp4a]),
            fullBox("stts", 0, [be32(0)]),
            fullBox("stsc", 0, [be32(0)]),
            fullBox("stsz", 0, [be32(0, 0)]),
            fullBox("stco", 0, [be32(0)])
        ])
        let dinf = box("dinf", [fullBox("dref", 0, [be32(1), fullBox("url ", 1, [])])])
        let minf = box("minf", [fullBox("smhd", 0, [be32(0)]), dinf, stbl])
        let mdia = box("mdia", [
            fullBox("mdhd", 0, [be32(0, 0, rate, length), be16(0x55c4, 0)]),
            fullBox("hdlr", 0, [be32(0), Data("soun".utf8), be32(0, 0, 0), Data([0x53, 0])]),
            minf
        ])
        let trak = box("trak", [
            fullBox("tkhd", 7, [be32(0, 0, 1, 0, length, 0, 0), be16(0, 0, 0x100, 0), matrix, be32(0, 0)]),
            mdia
        ])
        let mvhd = fullBox("mvhd", 0, [
            be32(0, 0, rate, length, 0x10000), be16(0x100, 0), be32(0, 0), matrix, be32(0, 0, 0, 0, 0, 0, 2)
        ])
        let mvex = box("mvex", [fullBox("trex", 0, [be32(1, 1, 1_024, frame.count, 0)])])

        var file = box("ftyp", [Data("dash".utf8), be32(0), Data("iso6mp41".utf8)]) + box("moov", [mvhd, mvex, trak])
        var first = 0
        var sequence = 1
        while first < packetCount {
            let count = min(packetsPerFragment, packetCount - first)
            func moof(_ dataOffset: Int) -> Data {
                box("moof", [
                    fullBox("mfhd", 0, [be32(sequence)]),
                    box("traf", [
                        fullBox("tfhd", 0x20000, [be32(1)]),
                        fullBox("tfdt", 0, [be32(first * 1_024)]),
                        fullBox("trun", 1, [be32(count, dataOffset)])
                    ])
                ])
            }
            file.append(moof(moof(0).count + 8))
            file.append(box("mdat", Array(repeating: frame, count: count)))
            first += count
            sequence += 1
        }
        return file
    }

    /// NOSTYLIST showed 5:59, Ride On 11:40, Paranoid 5:36: YouTube's fragmented files show twice their length in
    /// Apple's player, while FFmpeg reads them correctly, so the older header repair never touched them.
    @MainActor
    func testFragmentedYouTubeM4AIsRewrittenToItsRealLength() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mjrm_fragmented_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = Self.makeFragmentedM4A()

        // A new download is rewritten before it reaches the library.
        let download = dir.appendingPathComponent("download.m4a")
        try data.write(to: download)
        XCTAssertTrue(FFmpegMediaService.hasFragmentedMP4Layout(at: download))
        let untouchedLength = try await AVURLAsset(url: download).load(.duration).seconds
        print("MJRM Apple length of an untouched 60 s fragmented file: \(untouchedLength)")
        let result = try XCTUnwrap(FFmpegMediaService.validateDownloadedMedia(at: download, expectedDurationSeconds: 60))
        XCTAssertTrue(result.didRepairInflatedHeader)
        XCTAssertEqual(result.durationSeconds, 60, accuracy: 0.2)

        // A song already on the phone is rewritten in place and keeps its date, which is what the library sorts by.
        let saved = dir.appendingPathComponent("saved.m4a")
        try data.write(to: saved)
        let added = Date(timeIntervalSince1970: 1_750_000_000)
        try FileManager.default.setAttributes([.modificationDate: added], ofItemAtPath: saved.path)
        XCTAssertNil(FFmpegMediaService.repairInflatedM4ADurationInPlace(url: saved, maxFragmentedBytes: 100))
        XCTAssertEqual(try Data(contentsOf: saved), data)
        XCTAssertEqual(try XCTUnwrap(FFmpegMediaService.repairInflatedM4ADurationInPlace(url: saved)), 60, accuracy: 0.2)
        let keptDate = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: saved.path)[.modificationDate] as? Date)
        XCTAssertEqual(keptDate.timeIntervalSince1970, added.timeIntervalSince1970, accuracy: 1)

        for url in [download, saved] {
            XCTAssertFalse(FFmpegMediaService.hasFragmentedMP4Layout(at: url))
            let appleLength = try await AVURLAsset(url: url).load(.duration).seconds
            XCTAssertEqual(appleLength, 60, accuracy: 0.2)
            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 60, accuracy: 0.2)
            // A healthy file is left alone.
            let before = try Data(contentsOf: url)
            XCTAssertNil(FFmpegMediaService.repairInflatedM4ADurationInPlace(url: url))
            XCTAssertEqual(try Data(contentsOf: url), before)
        }

        // A file cut off mid-download is never replaced.
        let cut = dir.appendingPathComponent("cut.m4a")
        let cutData = Data(data.prefix(data.count - 500))
        try cutData.write(to: cut)
        XCTAssertNil(FFmpegMediaService.repairInflatedM4ADurationInPlace(url: cut))
        XCTAssertEqual(try Data(contentsOf: cut), cutData)
    }

    func testDoubledPlayerLengthIsCorrectedOnlyWhenItIsExactlyDoubled() {
        XCTAssertEqual(MediaManager.trueDurationIfDoubled(reported: 336.04, known: 168.02), 168.02)
        XCTAssertNil(MediaManager.trueDurationIfDoubled(reported: 168.04, known: 168.02))
        XCTAssertNil(MediaManager.trueDurationIfDoubled(reported: 300, known: 168.02))
        XCTAssertNil(MediaManager.trueDurationIfDoubled(reported: 336, known: nil))
        XCTAssertNil(MediaManager.trueDurationIfDoubled(reported: .nan, known: 168))

        XCTAssertEqual(
            MediaManager.streamLinkDuration(URL(string: "https://rr1---sn.googlevideo.com/videoplayback?itag=140&dur=168.022")), 168.022
        )
        XCTAssertNil(MediaManager.streamLinkDuration(URL(string: "https://example.com/a.m4a?dur=168.022")))
        XCTAssertNil(MediaManager.streamLinkDuration(URL(string: "https://rr1---sn.googlevideo.com/videoplayback?itag=140")))
    }

    func testLyricsFollowASongWhoseLengthWasCorrected() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mjrm_lyrics_move_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func save(_ key: String, source: String) throws {
            try JSONSerialization.data(withJSONObject: ["cacheKey": key, "sourceLabel": source])
                .write(to: dir.appendingPathComponent("\(key).json"))
        }
        func source(_ key: String) -> String? {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("\(key).json")),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  json["cacheKey"] as? String == key else { return nil }
            return json["sourceLabel"] as? String
        }
        try save("a336", source: "LRCLIB")
        LyricsLengthMigration.copyFirst(from: ["a336"], to: "a168", customOnly: true, in: dir)
        XCTAssertNil(source("a168"))
        try save("a336", source: "Custom .LRC Synced")
        LyricsLengthMigration.copyFirst(from: ["a336"], to: "a168", customOnly: true, in: dir)
        XCTAssertEqual(source("a168"), "Custom .LRC Synced")
        // Lyrics already saved under the right length win.
        LyricsLengthMigration.copyFirst(from: ["a336"], to: "a336", customOnly: false, in: dir)
        try save("b", source: "LRCLIB")
        LyricsLengthMigration.copyFirst(from: ["a336"], to: "b", customOnly: false, in: dir)
        XCTAssertEqual(source("b"), "LRCLIB")
    }

    func testYouTubeHLSMasterManifestPrefersAACLCGroup234OverHEAACGroup233() throws {
        // Real YouTube VISIONOS HLS master playlists emit the SAME 1080p video URL twice:
        // first with HE-AAC group 233 (mp4a.40.5, 48kbps) and second with AAC-LC group 234 (mp4a.40.2, 128kbps).
        let manifest = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="233",NAME="English original (default)",DEFAULT=YES,URI="https://manifest.googlevideo.com/api/manifest/hls_playlist/itag/233/index.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",NAME="English original (default)",DEFAULT=YES,URI="https://manifest.googlevideo.com/api/manifest/hls_playlist/itag/234/index.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.5",AUDIO="233"
        https://manifest.googlevideo.com/api/manifest/hls_playlist/itag/270/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2",AUDIO="234"
        https://manifest.googlevideo.com/api/manifest/hls_playlist/itag/270/index.m3u8
        """
        let baseURL = try XCTUnwrap(URL(string: "https://manifest.googlevideo.com/api/manifest/hls_variant/index.m3u8"))

        let audioOnlySelection = WebMediaDownloader.resolveMasterHLSAudioSelection(
            manifestText: manifest,
            baseURL: baseURL,
            audioOnly: true
        )
        XCTAssertEqual(audioOnlySelection.variant?.audioGroupID, "234")
        XCTAssertEqual(audioOnlySelection.audioURL?.absoluteString, "https://manifest.googlevideo.com/api/manifest/hls_playlist/itag/234/index.m3u8")

        let videoSelection = WebMediaDownloader.resolveMasterHLSAudioSelection(
            manifestText: manifest,
            baseURL: baseURL,
            audioOnly: false
        )
        XCTAssertEqual(videoSelection.variant?.audioGroupID, "234")
        XCTAssertEqual(videoSelection.audioURL?.absoluteString, "https://manifest.googlevideo.com/api/manifest/hls_playlist/itag/234/index.m3u8")
    }

    func testSmartLookupSectionOrderingAdaptsToArtistSongAndAlbumIntent() {
        let kanyeArtist = LookupArtistMatch(name: "Kanye West", genre: "Hip-Hop/Rap", iTunesArtistID: 2715720, artworkURL: nil)
        let brunoArtist = LookupArtistMatch(name: "Bruno Mars", genre: "Pop", iTunesArtistID: 278873078, artworkURL: nil)
        let yesArtist = LookupArtistMatch(name: "Yes", genre: "Rock", iTunesArtistID: 155913, artworkURL: nil)

        let collegeDropoutAlbum = ArtistReleaseItem(
            collectionId: 1,
            title: "The College Dropout",
            artistName: "Kanye West",
            releaseDate: nil,
            releaseYearText: "2004",
            artworkURL: nil,
            trackCount: 21,
            genre: "Hip-Hop/Rap",
            isSingleOrEP: false
        )
        let roundaboutSingle = ArtistReleaseItem(
            collectionId: 2,
            title: "Roundabout - Single",
            artistName: "Done Again",
            releaseDate: nil,
            releaseYearText: "2012",
            artworkURL: nil,
            trackCount: 1,
            genre: "Rock",
            isSingleOrEP: true
        )

        let getEmHigh = LookupSongMatch(id: "s1", title: "Get Em High (feat. Talib Kweli & Common)", artistName: "Kanye West", albumName: "The College Dropout", durationSeconds: 289, artworkURL: nil)
        let lastCall = LookupSongMatch(id: "s2", title: "Last Call", artistName: "Kanye West", albumName: "The College Dropout", durationSeconds: 760, artworkURL: nil)
        let stronger = LookupSongMatch(id: "s3", title: "Stronger", artistName: "Kanye West", albumName: "Graduation", durationSeconds: 312, artworkURL: nil)
        let roundabout = LookupSongMatch(id: "s4", title: "Roundabout", artistName: "Yes", albumName: "Fragile", durationSeconds: 515, artworkURL: nil)
        let lonelyHeart = LookupSongMatch(id: "s5", title: "Owner of a Lonely Heart", artistName: "Yes", albumName: "90125", durationSeconds: 268, artworkURL: nil)
        let yesSong = LookupSongMatch(id: "s6", title: "Yes", artistName: "Shekinah Glory Ministry", albumName: "Yes", durationSeconds: 240, artworkURL: nil)

        // 1. Artist queries put Artists at the top.
        let kanyeResults = LookupCatalogResults(artists: [kanyeArtist], albums: [collegeDropoutAlbum], songs: [stronger, getEmHigh])
        XCTAssertEqual(TrendingArtistsService.preferredLookupSectionOrder(query: "Kanye West", results: kanyeResults).first, .artists)
        XCTAssertEqual(TrendingArtistsService.preferredLookupSectionOrder(query: "kanye", results: kanyeResults).first, .artists)

        let brunoResults = LookupCatalogResults(artists: [brunoArtist], albums: [], songs: [LookupSongMatch(id: "b1", title: "Locked Out of Heaven", artistName: "Bruno Mars", albumName: nil, durationSeconds: 233, artworkURL: nil)])
        XCTAssertEqual(TrendingArtistsService.preferredLookupSectionOrder(query: "Bruno Mars", results: brunoResults).first, .artists)

        // Known artist name that also equals a song title still prioritizes Artists.
        let yesResults = LookupCatalogResults(artists: [yesArtist], albums: [roundaboutSingle], songs: [yesSong, roundabout])
        XCTAssertEqual(TrendingArtistsService.preferredLookupSectionOrder(query: "Yes", results: yesResults).first, .artists)

        // 2. Song queries & "song + artist" queries put Songs at the top.
        XCTAssertEqual(TrendingArtistsService.preferredLookupSectionOrder(query: "Get Em High", results: kanyeResults).first, .songs)
        XCTAssertEqual(TrendingArtistsService.preferredLookupSectionOrder(query: "Get Em High Kanye", results: kanyeResults).first, .songs)

        let lastCallResults = LookupCatalogResults(artists: [kanyeArtist], albums: [collegeDropoutAlbum], songs: [lastCall])
        XCTAssertEqual(TrendingArtistsService.preferredLookupSectionOrder(query: "Last Call Kanye West", results: lastCallResults).first, .songs)

        let roundaboutResults = LookupCatalogResults(artists: [yesArtist], albums: [roundaboutSingle], songs: [roundabout])
        XCTAssertEqual(TrendingArtistsService.preferredLookupSectionOrder(query: "Roundabout Yes", results: roundaboutResults).first, .songs)

        let lonelyResults = LookupCatalogResults(artists: [yesArtist], albums: [], songs: [lonelyHeart])
        XCTAssertEqual(TrendingArtistsService.preferredLookupSectionOrder(query: "Owner of a Lonely Heart", results: lonelyResults).first, .songs)
        XCTAssertEqual(TrendingArtistsService.preferredLookupSectionOrder(query: "Stronger by Kanye", results: kanyeResults).first, .songs)

        // 3. Full album queries put Albums at the top.
        XCTAssertEqual(TrendingArtistsService.preferredLookupSectionOrder(query: "The College Dropout", results: kanyeResults).first, .albums)
        XCTAssertEqual(TrendingArtistsService.preferredLookupSectionOrder(query: "College Dropout Kanye", results: kanyeResults).first, .albums)
    }

    func testITunesGenreRSSIgnores30SecondPreviewDurationAndResolvesFullSongs() {
        // Apple's iTunes RSS feed attaches `im:duration = 30000` (30s store preview) to enclosure links.
        let rssEntries: [[String: Any]] = [
            [
                "im:name": ["label": "Enter Sandman"],
                "im:artist": ["label": "Metallica"],
                "im:collection": ["im:name": ["label": "Metallica"]],
                "id": ["attributes": ["im:id": "579373079"]],
                "link": [
                    ["attributes": ["rel": "alternate"]],
                    ["attributes": ["rel": "enclosure", "title": "Preview"], "im:duration": ["label": "30000"]]
                ]
            ],
            [
                "im:name": ["label": "Livin' On a Prayer"],
                "im:artist": ["label": "Bon Jovi"],
                "id": ["attributes": ["im:id": "1440677662"]],
                "link": [
                    ["attributes": ["rel": "enclosure", "title": "Preview"], "im:duration": ["label": "30000"]]
                ]
            ]
        ]

        // 1. Without a lookup match, 30s preview `im:duration` MUST be ignored (nil, never 30.0).
        let withoutLookup = TrendingArtistsService.parseITunesGenreRSSEntries(rssEntries)
        XCTAssertEqual(withoutLookup.count, 2)
        XCTAssertNil(withoutLookup[0].durationSeconds)
        XCTAssertNil(withoutLookup[1].durationSeconds)

        // 2. With batch iTunes Lookup `trackTimeMillis` durations, real full-track lengths are used.
        let withLookup = TrendingArtistsService.parseITunesGenreRSSEntries(
            rssEntries,
            realDurationsByTrackID: ["579373079": 331.5, "1440677662": 249.2]
        )
        XCTAssertEqual(withLookup[0].durationSeconds ?? 0, 331.5, accuracy: 0.01)
        XCTAssertEqual(withLookup[1].durationSeconds ?? 0, 249.2, accuracy: 0.01)

        // 3. Guard rejects 30s preview hints while preserving real full-track hints.
        XCTAssertNil(TrendingArtistsService.trustworthyExpectedTrackDuration(30.0))
        XCTAssertEqual(TrendingArtistsService.trustworthyExpectedTrackDuration(331.5), 331.5)

        // 4. Even if a 30s hint ever leaks in, pickBestYouTubeHit MUST pick the full 5:31 song, never a 0:30 clip.
        let ytHits: [(videoID: String, title: String, artist: String, durationSeconds: Double?)] = [
            ("clip30", "Enter Sandman", "Metallica", 30.0),
            ("full531", "Enter Sandman (Remastered)", "Metallica", 331.0)
        ]
        let chosen = TrendingArtistsService.pickBestYouTubeHit(
            ytHits,
            title: "Enter Sandman",
            artist: "Metallica",
            expectedDurationSeconds: 30.0
        )
        XCTAssertEqual(chosen?.videoID, "full531")
    }

    // MARK: - Deep Song-Integrity Hardening Suite

    @MainActor
    func testMP4BoxStructureAndPlayableMediaGuardsRejectTruncatedAndPoisonedFiles() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mjrm_integrity_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        func makeBox(type: String, payload: Data) -> Data {
            var d = Data()
            var size = UInt32(8 + payload.count).bigEndian
            d.append(Data(bytes: &size, count: 4))
            d.append(Data(type.utf8.prefix(4)))
            d.append(payload)
            return d
        }

        // 1. Valid top-level ISO-BMFF container (ftyp + moov + mdat)
        var validMP4 = Data()
        validMP4.append(makeBox(type: "ftyp", payload: Data("M4A \u{0}\u{0}\u{0}\u{0}M4A isom".utf8)))
        validMP4.append(makeBox(type: "moov", payload: Data(repeating: 0x01, count: 32)))
        validMP4.append(makeBox(type: "mdat", payload: Data(repeating: 0xAA, count: 64)))
        let validURL = tmpDir.appendingPathComponent("valid_boxes.m4a")
        try validMP4.write(to: validURL)
        XCTAssertTrue(FFmpegMediaService.isMP4BoxStructureComplete(at: validURL))

        // 2. Truncated faststart MP4 (mdat claims 5000 bytes, file cuts off after 64 bytes)
        var truncatedMP4 = Data()
        truncatedMP4.append(makeBox(type: "ftyp", payload: Data("M4A \u{0}\u{0}\u{0}\u{0}M4A isom".utf8)))
        truncatedMP4.append(makeBox(type: "moov", payload: Data(repeating: 0x01, count: 32)))
        var bogusMdatSize = UInt32(5008).bigEndian
        truncatedMP4.append(Data(bytes: &bogusMdatSize, count: 4))
        truncatedMP4.append(Data("mdat".utf8))
        truncatedMP4.append(Data(repeating: 0xAA, count: 64))
        let truncatedURL = tmpDir.appendingPathComponent("truncated.m4a")
        try truncatedMP4.write(to: truncatedURL)
        XCTAssertFalse(FFmpegMediaService.isMP4BoxStructureComplete(at: truncatedURL))
        XCTAssertNil(FFmpegMediaService.validateDownloadedMedia(at: truncatedURL, expectedDurationSeconds: 180, requireAudio: true))

        // 3. Empty file & >1KB HTML 403 error payload (catches the old inverted size < 512 check!)
        let emptyURL = tmpDir.appendingPathComponent("empty.m4a")
        try Data().write(to: emptyURL)
        XCTAssertNil(FFmpegMediaService.validateDownloadedMedia(at: emptyURL, expectedDurationSeconds: nil, requireAudio: true))

        let bigHTML = "<!DOCTYPE html><html><body>403 Forbidden" + String(repeating: " padding", count: 250) + "</body></html>"
        let htmlURL = tmpDir.appendingPathComponent("poison.m4a")
        try Data(bigHTML.utf8).write(to: htmlURL)
        XCTAssertNil(FFmpegMediaService.validateDownloadedMedia(at: htmlURL, expectedDurationSeconds: nil, requireAudio: true))

        // 4. MediaManager.isPlayableCachedMediaItem rejects 0-byte, >512B HTML, and truncated real MP4
        let docDir = MediaItem.documentsDirectory
        let testPrefix = "mjrm_guard_\(UUID().uuidString)"
        let htmlRel = "\(testPrefix)_html.m4a"
        let truncRel = "\(testPrefix)_trunc.m4a"
        let emptyRel = "\(testPrefix)_empty.m4a"
        let okRel = "\(testPrefix)_ok.m4a"
        defer {
            for rel in [htmlRel, truncRel, emptyRel, okRel] {
                try? FileManager.default.removeItem(at: docDir.appendingPathComponent(rel))
            }
        }
        try Data(bigHTML.utf8).write(to: docDir.appendingPathComponent(htmlRel))
        try truncatedMP4.write(to: docDir.appendingPathComponent(truncRel))
        try Data().write(to: docDir.appendingPathComponent(emptyRel))
        try validMP4.write(to: docDir.appendingPathComponent(okRel))

        func makeItem(_ rel: String) -> MediaItem {
            MediaItem(id: UUID(), name: rel, fileName: rel, relativePath: rel)
        }
        XCTAssertFalse(MediaManager.shared.isPlayableCachedMediaItem(makeItem(htmlRel)), ">512B HTML must never pass playability check")
        XCTAssertFalse(MediaManager.shared.isPlayableCachedMediaItem(makeItem(truncRel)), "Truncated MP4 must never pass playability check")
        XCTAssertFalse(MediaManager.shared.isPlayableCachedMediaItem(makeItem(emptyRel)), "Empty 0-byte file must never pass playability check")
        XCTAssertTrue(MediaManager.shared.isPlayableCachedMediaItem(makeItem(okRel)), "Complete ISO-BMFF container should pass")
    }

    func testSoundCloudPreviewRejectionAndHLSExpiryParsing() {
        // SoundCloud Go+ 30-second preview transcodings must always be rejected
        XCTAssertFalse(YouTubeStreamResolver.isPlayableSoundCloudTranscoding(
            urlString: "https://api-v2.soundcloud.com/media/soundcloud:tracks:123/abc/preview/hls",
            protocolName: "hls",
            mimeType: "audio/mpeg",
            snipped: false
        ))
        XCTAssertFalse(YouTubeStreamResolver.isPlayableSoundCloudTranscoding(
            urlString: "https://api-v2.soundcloud.com/media/soundcloud:tracks:123/abc/stream/hls",
            protocolName: "hls",
            mimeType: "audio/mpeg",
            snipped: true
        ))
        XCTAssertTrue(YouTubeStreamResolver.isPlayableSoundCloudTranscoding(
            urlString: "https://api-v2.soundcloud.com/media/soundcloud:tracks:123/abc/stream/progressive",
            protocolName: "progressive",
            mimeType: "audio/mpeg",
            snipped: false
        ))

        // URL expiry check catches both query-string ?expire= and HLS path /expire/<epoch>/
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiredQuery = URL(string: "https://rr1---sn.googlevideo.com/videoplayback?expire=1799999000&itag=140")!
        let freshQuery = URL(string: "https://rr1---sn.googlevideo.com/videoplayback?expire=1800010000&itag=140")!
        let expiredHLS = URL(string: "https://manifest.googlevideo.com/api/manifest/hls_playlist/expire/1799999000/id/abc/playlist.m3u8")!
        let freshHLS = URL(string: "https://manifest.googlevideo.com/api/manifest/hls_playlist/expire/1800010000/id/abc/playlist.m3u8")!

        XCTAssertFalse(YouTubeStreamResolver.isStreamURLUnexpired(expiredQuery, now: now))
        XCTAssertTrue(YouTubeStreamResolver.isStreamURLUnexpired(freshQuery, now: now))
        XCTAssertFalse(YouTubeStreamResolver.isStreamURLUnexpired(expiredHLS, now: now))
        XCTAssertTrue(YouTubeStreamResolver.isStreamURLUnexpired(freshHLS, now: now))
    }

    func testEqualizerBidirectionalFrameDurationMismatchGuard() {
        XCTAssertTrue(EqualizerAudioPlayer.hasMismatchedFrameDuration(audioFileDuration: 578.0, containerDuration: 289.0))
        XCTAssertTrue(EqualizerAudioPlayer.hasMismatchedFrameDuration(audioFileDuration: 120.0, containerDuration: 240.0))
        XCTAssertFalse(EqualizerAudioPlayer.hasMismatchedFrameDuration(audioFileDuration: 240.5, containerDuration: 240.0))
        XCTAssertFalse(EqualizerAudioPlayer.hasMismatchedFrameDuration(audioFileDuration: 10.0, containerDuration: 11.5))
    }

    func testArtistDatabaseCatalogNonCollisionAndStrictOfflineMatching() {
        // 2-pass catalog prevents band/solo alias collisions
        XCTAssertEqual(ArtistDatabase.canonicalizeSingle("Joy Division"), "Joy Division")
        XCTAssertEqual(ArtistDatabase.canonicalizeSingle("New Order"), "New Order")
        XCTAssertEqual(ArtistDatabase.canonicalizeSingle("No Doubt"), "No Doubt")
        XCTAssertEqual(ArtistDatabase.canonicalizeSingle("Gwen Stefani"), "Gwen Stefani")
        XCTAssertEqual(ArtistDatabase.canonicalizeSingle("Quavo"), "Quavo")
        XCTAssertEqual(ArtistDatabase.canonicalizeSingle("Migos"), "Migos")
        XCTAssertEqual(ArtistDatabase.canonicalizeSingle("The xx"), "The xx")
        XCTAssertEqual(ArtistDatabase.canonicalizeSingle("Jamie xx"), "Jamie xx")
        XCTAssertEqual(ArtistDatabase.canonicalizeSingle("Big Thief"), "Big Thief")
        XCTAssertEqual(ArtistDatabase.canonicalizeSingle("Adrianne Lenker"), "Adrianne Lenker")
        XCTAssertEqual(ArtistDatabase.canonicalizeSingle("The Black Eyed Peas"), "The Black Eyed Peas")
        XCTAssertEqual(ArtistDatabase.canonicalizeSingle("Black Eyed Peas"), "The Black Eyed Peas")
        XCTAssertEqual(ArtistDatabase.canonicalizeSingle("Fergie"), "Fergie")

        // Numbered artists & song titles survive stripLeadingTrackNumber
        XCTAssertEqual(ArtistDatabase.stripLeadingTrackNumber("50 Cent"), "50 Cent")
        XCTAssertEqual(ArtistDatabase.stripLeadingTrackNumber("21 Savage"), "21 Savage")
        XCTAssertEqual(ArtistDatabase.stripLeadingTrackNumber("7 Rings"), "7 Rings")
        XCTAssertEqual(ArtistDatabase.stripLeadingTrackNumber("99 Problems"), "99 Problems")
        XCTAssertEqual(ArtistDatabase.stripLeadingTrackNumber("01. Stronger"), "Stronger")
        XCTAssertEqual(ArtistDatabase.stripLeadingTrackNumber("03 - Last Call"), "Last Call")

        // Unseparated prefix scan never mangles "Future Nostalgia"
        let fn = ArtistDatabase.sanitizeYouTubeTrackDetails(rawTitle: "Future Nostalgia", rawAuthor: "Dua Lipa")
        XCTAssertEqual(fn.title, "Future Nostalgia")
        XCTAssertEqual(fn.artist, "Dua Lipa")

        // Real artist names never tripped by mid-word uploader tokens ("idk", "lover", "yt", "news", "tv")
        XCTAssertFalse(ArtistDatabase.looksLikeUploaderChannel("David Kushner"))
        XCTAssertFalse(ArtistDatabase.looksLikeUploaderChannel("Donald Glover"))
        XCTAssertFalse(ArtistDatabase.looksLikeUploaderChannel("Huey Lewis & The News"))
        XCTAssertFalse(ArtistDatabase.looksLikeUploaderChannel("TV On The Radio"))
        XCTAssertFalse(ArtistDatabase.looksLikeUploaderChannel("Peyton"))

        // Strict offline matching rejects short-title substring false positives, cross-artist collisions, and sequels
        XCTAssertFalse(ArtistDatabase.matchesOfflineCatalogTrack(
            itemTitle: "Time to Make History",
            itemArtist: "Shoji Meguro",
            itemFileName: "Time to Make History.m4a",
            targetTitle: "Time",
            targetArtist: "Pink Floyd"
        ))
        XCTAssertFalse(ArtistDatabase.matchesOfflineCatalogTrack(
            itemTitle: "Hello",
            itemArtist: "Adele",
            itemFileName: "Hello.m4a",
            targetTitle: "Hello",
            targetArtist: "Lionel Richie"
        ))
        XCTAssertFalse(ArtistDatabase.matchesOfflineCatalogTrack(
            itemTitle: "Moog City 2",
            itemArtist: "C418",
            itemFileName: "Moog City 2.m4a",
            targetTitle: "Moog City",
            targetArtist: "C418"
        ))
        XCTAssertTrue(ArtistDatabase.matchesOfflineCatalogTrack(
            itemTitle: "Stronger (2007 Remaster)",
            itemArtist: "Kanye West",
            itemFileName: "Stronger.m4a",
            targetTitle: "Stronger",
            targetArtist: "Kanye West"
        ))
    }

    func testOfficialAudioMatcherRemastersShortTitlesAndDurationFit() {
        // Allows official studio remaster and picks best duration-fitting candidate
        let remasterSongs: [(videoID: String, title: String, artist: String, durationSeconds: Double?)] = [
            ("padded25m", "Last Call", "Kanye West", 1500.0),
            ("studio12m", "Last Call (2004 Remaster)", "Kanye West", 760.0)
        ]
        let picked = PlaylistURLImporter.bestOfficialAudio(
            among: remasterSongs,
            title: "Last Call",
            artist: "Kanye West",
            expectedDurationSeconds: 760.0
        )
        XCTAssertEqual(picked?.videoID, "studio12m")

        // Real titles that happen to be common filter words ("Clean", "Music") still match
        let cleanSongs: [(videoID: String, title: String, artist: String, durationSeconds: Double?)] = [
            ("tsClean", "Clean", "Taylor Swift", 271.0)
        ]
        XCTAssertEqual(
            PlaylistURLImporter.bestOfficialAudio(among: cleanSongs, title: "Clean", artist: "Taylor Swift")?.videoID,
            "tsClean"
        )

        // Sequels are never confused for the original track
        let moogSongs: [(videoID: String, title: String, artist: String, durationSeconds: Double?)] = [
            ("moog2", "Moog City 2", "C418", 180.0),
            ("moog1", "Moog City", "C418", 160.0)
        ]
        XCTAssertEqual(
            PlaylistURLImporter.bestOfficialAudio(among: moogSongs, title: "Moog City", artist: "C418")?.videoID,
            "moog1"
        )
    }

    func testSiriRankingProtectsShortSongsWordBoundariesAndByPrepositions() {
        // Genuine 55s song is NOT penalized as a clip just because an unrelated 4m upload exists
        let hits: [PlaySongIntent.YouTubeSearchHit] = [
            (videoID: "unrelated4m", title: "Random 4 Minute Chill Mix", artist: "Some Channel", durationSeconds: 240.0),
            (videoID: "fert55", title: "Fertilizer", artist: "Frank Ocean", durationSeconds: 55.0)
        ]
        let ranked = PlaySongIntent.rankSearchHits(hits, parsedTitle: "Fertilizer", parsedArtist: "Frank Ocean")
        XCTAssertEqual(ranked.first?.videoID, "fert55")

        // Word-boundary tag checks never penalize "Eclipse" ("clip") or "Recovery" ("cover")
        let eclipseHits: [PlaySongIntent.YouTubeSearchHit] = [
            (videoID: "eclipseOfficial", title: "Eclipse", artist: "Pink Floyd", durationSeconds: 132.0),
            (videoID: "eclipseReaction", title: "Eclipse Reaction Clip", artist: "Reactor", durationSeconds: 420.0)
        ]
        let rankedEclipse = PlaySongIntent.rankSearchHits(eclipseHits, parsedTitle: "Eclipse", parsedArtist: "Pink Floyd")
        XCTAssertEqual(rankedEclipse.first?.videoID, "eclipseOfficial")

        // Spoken "by" preposition song titles are not split into bogus artists
        let standByMe = SongEntityQuery.parseSpokenQuery("Stand by Me")
        XCTAssertEqual(standByMe.title, "Stand by Me")
        XCTAssertEqual(standByMe.artist, "")

        let stepByStep = SongEntityQuery.parseSpokenQuery("Step by Step")
        XCTAssertEqual(stepByStep.title, "Step by Step")
        XCTAssertEqual(stepByStep.artist, "")

        let strongerByKanye = SongEntityQuery.parseSpokenQuery("Stronger by Kanye West")
        XCTAssertEqual(strongerByKanye.title, "Stronger")
        XCTAssertEqual(strongerByKanye.artist, "Kanye West")
    }

    func testTrendingOfficialFiltersAndDurationValidators() {
        // Real studio titles ("Cover Me Up", "Tribute") and studio albums ("LONG.LIVE.A$AP") pass cleanly
        let songs = [
            LookupSongMatch(id: "asap1", title: "Goldie", artistName: "A$AP Rocky", albumName: "LONG.LIVE.A$AP", durationSeconds: nil, artworkURL: nil),
            LookupSongMatch(id: "asap2", title: "Goldie", artistName: "A$AP Rocky", albumName: "LONG.LIVE.A$AP", durationSeconds: 192.0, artworkURL: nil),
            LookupSongMatch(id: "isbell", title: "Cover Me Up", artistName: "Jason Isbell", albumName: "Southeastern", durationSeconds: 293.0, artworkURL: nil),
            LookupSongMatch(id: "tenacious", title: "Tribute", artistName: "Tenacious D", albumName: "Tenacious D", durationSeconds: 248.0, artworkURL: nil),
            LookupSongMatch(id: "liveBootleg", title: "Goldie (Live at Apollo)", artistName: "A$AP Rocky", albumName: "Live at Apollo", durationSeconds: 210.0, artworkURL: nil)
        ]
        let filtered = TrendingArtistsService.filterOfficialSongs(songs, query: "Goldie")
        XCTAssertTrue(filtered.contains(where: { $0.id == "asap1" && $0.durationSeconds == 192.0 }), "Duplicate studio row should upgrade missing durationSeconds")
        XCTAssertTrue(filtered.contains(where: { $0.id == "isbell" }))
        XCTAssertTrue(filtered.contains(where: { $0.id == "tenacious" }))
        XCTAssertFalse(filtered.contains(where: { $0.id == "liveBootleg" }))

        // Artist compatibility avoids raw substring false positive ("Ye" vs "Yes") while accepting collaborations
        XCTAssertTrue(TrendingArtistsService.isUnofficialCoverOrTribute(title: "Roundabout", artist: "Yes", expectedArtist: "Ye"))
        XCTAssertFalse(TrendingArtistsService.isUnofficialCoverOrTribute(title: "Die With A Smile", artist: "Lady Gaga & Bruno Mars", expectedArtist: "Bruno Mars"))

        // pickBestYouTubeHit preserves title/artist relevance alongside duration fit
        let hits: [(videoID: String, title: String, artist: String, durationSeconds: Double?)] = [
            ("wrongSong", "Totally Different Song", "Random Channel", 235.0),
            ("rightSong", "Stronger", "Kanye West", 242.0)
        ]
        XCTAssertEqual(
            TrendingArtistsService.pickBestYouTubeHit(hits, title: "Stronger", artist: "Kanye West", expectedDurationSeconds: 235.0)?.videoID,
            "rightSong"
        )

        // Duration validators reject 30s unreadable Deezer previews & bogus <=10s iTunes millis
        XCTAssertNil(TrendingArtistsService.validDeezerDuration(from: ["duration": 30, "readable": false]))
        XCTAssertEqual(TrendingArtistsService.validDeezerDuration(from: ["duration": 235, "readable": true]), 235.0)
        XCTAssertNil(TrendingArtistsService.validITunesMillisDuration(from: 5_000))
        XCTAssertEqual(TrendingArtistsService.validITunesMillisDuration(from: 235_000) ?? 0, 235.0, accuracy: 0.01)
    }

    func testSmartStorageProtectsActiveAndQueuedTracksFromAutoCleanup() {
        let oldDate = Date(timeIntervalSinceNow: -60 * 86_400)
        let candidates = [
            MediaManager.StorageCandidateInfo(relativePath: "queued_next.m4a", fileSize: 8_000_000, modifiedDate: oldDate, isVideo: false),
            MediaManager.StorageCandidateInfo(relativePath: "evictable_old.m4a", fileSize: 8_000_000, modifiedDate: oldDate, isVideo: false)
        ]
        let toDelete = MediaManager.selectAutoCleanupCandidates(
            items: candidates,
            likedPaths: [],
            playlistPaths: [],
            currentlyPlayingPath: nil,
            maxAgeDays: 14,
            maxCacheBytes: 1_000_000,
            protectedPaths: ["queued_next.m4a"]
        )
        XCTAssertFalse(toDelete.contains("queued_next.m4a"), "Active/queued tracks must never be deleted by Smart Storage")
        XCTAssertTrue(toDelete.contains("evictable_old.m4a"))
    }
}

private actor PeakCounter {
    private var now = 0
    private(set) var peak = 0
    func enter() { now += 1; peak = max(peak, now) }
    func leave() { now -= 1 }
}

/// A tiny local web server that answers Range requests, for download tests that must not touch the internet.
private final class RangeTestServer: @unchecked Sendable {
    enum Mode { case normal, refuse, ignoreRange, cutOff(after: Int) }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "range-test-server")
    private let body: Data
    private let mode: Mode
    private var served = 0

    init(body: Data, mode: Mode) throws {
        self.body = body
        self.mode = mode
        listener = try NWListener(using: .tcp)
    }

    var requestCount: Int { queue.sync { served } }

    func stop() { listener.cancel() }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.readRequest(connection, soFar: Data())
        }
        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            listener.stateUpdateHandler = { [listener] state in
                guard !resumed else { return }
                if case .ready = state {
                    resumed = true
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                } else if case .failed(let error) = state {
                    resumed = true
                    continuation.resume(throwing: error)
                }
            }
            listener.start(queue: queue)
        }
    }

    private func readRequest(_ connection: NWConnection, soFar: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, done, error in
            guard let self, let data, error == nil else { return connection.cancel() }
            let request = soFar + data
            guard let text = String(data: request, encoding: .utf8), text.contains("\r\n\r\n") else {
                return done ? connection.cancel() : self.readRequest(connection, soFar: request)
            }
            self.served += 1
            self.reply(connection, to: text)
        }
    }

    private func reply(_ connection: NWConnection, to request: String) {
        var start = 0
        var end = body.count - 1
        if let line = request.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("range: bytes=") }) {
            let parts = line.dropFirst("range: bytes=".count).split(separator: "-")
            start = Int(parts[0]) ?? 0
            end = min(end, parts.count > 1 ? Int(parts[1]) ?? end : end)
        }
        var status = "206 Partial Content"
        var payload = body.subdata(in: start..<(end + 1))
        var length = payload.count
        switch mode {
        case .normal: break
        case .refuse:
            status = "403 Forbidden"
            payload = Data()
            length = 0
        case .ignoreRange:
            status = "200 OK"
            payload = body
            length = body.count
        case .cutOff(let after):
            payload = payload.prefix(after)
        }
        let head = "HTTP/1.1 \(status)\r\nContent-Type: audio/mp4\r\nContent-Length: \(length)\r\n"
            + "Content-Range: bytes \(start)-\(end)/\(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + payload, completion: .contentProcessed { _ in connection.cancel() })
    }
}
