import Foundation
import XCTest
@testable import MusicPlayer

/// Lookup's "On your phone" section, and telling an old saved version from the one now online.
final class LookupSavedSongsTests: XCTestCase {

    private func saved(_ title: String, _ details: String, daysAgo: Double = 0) -> LookupSavedSongs.Candidate {
        LookupSavedSongs.Candidate(
            path: title, title: title, details: details,
            dateAdded: Date(timeIntervalSince1970: 1_700_000_000 - daysAgo * 86_400)
        )
    }

    private func paths(_ songs: [LookupSavedSongs.Candidate], query: String) -> [String] {
        LookupSavedSongs.matches(songs, query: query).map(\.path)
    }

    func testFindsSavedSongsByTitleAndArtist() {
        let songs = [
            saved("Circles", "Kanye West"),
            saved("Running in Circles", "Someone Else"),
            saved("Heartless", "Kanye West")
        ]
        XCTAssertEqual(paths(songs, query: "circles"), ["Circles", "Running in Circles"])
        XCTAssertEqual(paths(songs, query: "circles kanye west"), ["Circles"])
        XCTAssertEqual(paths(songs, query: "circles ye"), ["Circles"])
        XCTAssertEqual(paths(songs, query: "wolves"), [])
    }

    func testArtistSearchIsMarkedAsNotNamingTheSong() {
        let matches = LookupSavedSongs.matches([saved("Circles", "Kanye West")], query: "kanye west")
        XCTAssertEqual(matches, [LookupSavedSongs.Match(path: "Circles", isNamedByTitle: false)])
    }

    func testSlowedSearchFindsOnlySlowedCopies() {
        let songs = [saved("Starboy", "The Weeknd"), saved("Starboy (Slowed)", "The Weeknd")]
        XCTAssertEqual(paths(songs, query: "starboy slowed"), ["Starboy (Slowed)"])
    }

    func testNewestSavedCopyComesFirstWhenTitlesMatchEqually() {
        let songs = [saved("Circles (demo)", "Kanye West", daysAgo: 9), saved("Circles (v2)", "Kanye West", daysAgo: 1)]
        XCTAssertEqual(paths(songs, query: "circles"), ["Circles (v2)", "Circles (demo)"])
    }

    func testSharesNameNeedsTheSameTitleAndArtist() {
        let official = LookupSongMatch(
            id: "1", title: "Circles", artistName: "Kanye West", albumName: nil, durationSeconds: 190, artworkURL: nil
        )
        XCTAssertTrue(LookupSavedSongs.sharesName(savedTitle: "Circles", savedArtist: "Kanye West", with: official))
        XCTAssertFalse(LookupSavedSongs.sharesName(savedTitle: "Circles", savedArtist: "Post Malone", with: official))
        XCTAssertFalse(LookupSavedSongs.sharesName(savedTitle: "Circles", savedArtist: nil, with: official))
    }

    func testQuickVerdict() {
        func verdict(_ saved: String?, _ online: String?, _ a: Double?, _ b: Double?) -> LookupSavedSongs.Verdict? {
            LookupSavedSongs.quickVerdict(savedVideoID: saved, onlineVideoID: online, savedDuration: a, onlineDuration: b)
        }
        XCTAssertEqual(verdict("abc", "abc", 180, 240), .same)
        XCTAssertEqual(verdict("abc", "xyz", 272, 301), .different)
        // Same length from another upload: only the sound can tell.
        XCTAssertNil(verdict("abc", "xyz", 180, 183))
        XCTAssertNil(verdict("", "", nil, 183))
    }

    func testRememberedAnswerSurvivesDeezersChangingSignature() {
        func key(_ address: String) -> String {
            let song = LookupSongMatch(
                id: "1", title: "Circles", artistName: "Kanye West", albumName: nil, durationSeconds: 190,
                artworkURL: nil, sampleURL: URL(string: address)
            )
            let item = MediaItem(id: UUID(), name: "Circles", fileName: "Circles.m4a", relativePath: "Circles.m4a")
            return LookupSavedSongs.verdictKey(saved: item, song: song)
        }
        XCTAssertEqual(key("https://example.com/a.mp3?hdnea=1"), key("https://example.com/a.mp3?hdnea=2"))
        XCTAssertFalse(key("https://example.com/a.mp3") == key("https://example.com/b.mp3"))
    }

    // MARK: - Comparing the sound

    private let rate = RecordingComparison.sampleRate

    private func beat(seconds: Int) -> [Float] {
        let notes = [110.0, 130.8, 146.8, 98.0, 123.5]
        return (0..<seconds * rate).map { i in
            let t = Double(i) / Double(rate)
            let sinceKick = t.truncatingRemainder(dividingBy: 0.5)
            let note = notes[Int(t / 1.7) % notes.count]
            return Float(0.3 * exp(-sinceKick * 14) * sin(2 * .pi * 60 * sinceKick) + 0.15 * sin(2 * .pi * note * t))
        }
    }

    private func vocals(seconds: Int, seed: UInt64) -> [Float] {
        var state = seed
        var phase = 0.0, pitch = 220.0
        return (0..<seconds * rate).map { i in
            if i % (rate / 4) == 0 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                pitch = 160 + Double((state >> 33) % 240)
            }
            phase += 2 * .pi * pitch / Double(rate)
            return Float(0.2 * sin(phase) + 0.1 * sin(2 * phase))
        }
    }

    private func mix(_ a: [Float], _ b: [Float]) -> [Float] { zip(a, b).map { $0 + $1 } }

    func testSameRecordingIsRecognizedAtAnotherVolumeAndStart() {
        let song = mix(beat(seconds: 24), vocals(seconds: 24, seed: 7))
        let start = rate * 9 + 1_234
        let sample = song[start..<start + rate * 8].map { $0 * 0.6 }
        XCTAssertEqual(RecordingComparison.isSameRecording(sample: sample, song: song), true)
    }

    func testNewVocalsOverTheSameBeatAreAnotherRecording() {
        let oldVersion = mix(beat(seconds: 24), vocals(seconds: 24, seed: 7))
        let newVersion = mix(beat(seconds: 24), vocals(seconds: 24, seed: 8))
        let sample = Array(newVersion[rate * 9..<rate * 17])
        XCTAssertEqual(RecordingComparison.isSameRecording(sample: sample, song: oldVersion), false)
    }

    func testTooShortOrSilentAudioGivesNoAnswer() {
        let song = beat(seconds: 12)
        XCTAssertNil(RecordingComparison.isSameRecording(sample: Array(song.prefix(rate * 2)), song: song))
        XCTAssertNil(RecordingComparison.isSameRecording(sample: [Float](repeating: 0, count: rate * 8), song: song))
    }
}
