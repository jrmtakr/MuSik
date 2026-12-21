import Foundation
import NaturalLanguage
import os

/// Compares this phone's models with the ones they were made from. It transcribes 3 English songs, keeps exactly what
/// the model was given (the separated singing and the hint of every 30 s window) and what it wrote, and times published
/// lyrics with the timing model. "Compare Phone And PC" on the PC starts it over Wi-Fi, runs the original model on the
/// same input and reports the differences. Nothing is saved to the library.
actor ModelCheck {
    static let shared = ModelCheck()

    struct Window: Codable, Sendable {
        var start: Double
        var end: Double
        var hintTokens: [Int]
        var text: String
    }

    struct Song: Codable, Sendable {
        var title: String
        var artist: String
        var audioSeconds: Double
        var transcribeSeconds: Double
        var heatBefore: Int
        var heatAfter: Int
        var windows: [Window]
        var timedLines: Int
        var linesWithinHalfSecond: Int
        var medianLineError: Double?
        var timingSeconds: Double
    }

    struct Report: Codable, Sendable {
        var state = "idle"
        var lyricsModel = ""
        var timingModel = ""
        var phone = ""
        var songs: [Song] = []
    }

    static let songCount = 3
    private(set) var report = Report()
    private var task: Task<Void, Never>?

    // MARK: Recording what the lyrics model is given (called by WhisperTranscriptionEngine)

    private struct Recording: Sendable {
        var path: String?
        var windows: [Window] = []
        var samples: [Float] = []
        var seconds = 0.0
    }

    private static let recording = OSAllocatedUnfairLock(initialState: Recording())

    nonisolated static func isRecording(_ url: URL) -> Bool {
        recording.withLock { $0.path == url.path }
    }

    nonisolated static func record(samples: [Float], windows: [Window], seconds: Double) {
        recording.withLock {
            $0.samples = samples
            $0.windows = windows
            $0.seconds = seconds
        }
    }

    // MARK: Running

    var reportJSON: Data { (try? JSONEncoder().encode(report)) ?? Data("{}".utf8) }

    nonisolated static func audioURL(_ index: Int) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ModelCheck", isDirectory: true)
            .appendingPathComponent("\(index).wav")
    }

    func start() {
        guard task == nil else { return }
        report = Report(state: "running", phone: WhisperTranscriptionEngine.deviceModelIdentifier)
        task = Task(priority: .userInitiated) { await self.run() }
    }

    private func run() async {
        defer { task = nil }
        guard await WhisperTranscriptionEngine.shared.isOwnModelLoaded(),
              ForcedAligner.currentAlignerVersion == ModelCatalog.current?.aligner?.version else {
            report.state = "Your own models aren't ready on this phone yet. Open Settings and wait until everything's loaded."
            return
        }
        report.lyricsModel = WhisperTranscriptionEngine.currentModelVersion
        report.timingModel = ForcedAligner.currentAlignerVersion
        let folder = Self.audioURL(0).deletingLastPathComponent()
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let candidates = await MainActor.run {
            MediaManager.shared.items.filter {
                !$0.isVideo && LyricHint.header(title: $0.displayTitle, artist: $0.artist) != nil
                    && (90...360).contains($0.durationSeconds ?? 0)
            }
        }
        for item in candidates.shuffled().prefix(60) where report.songs.count < Self.songCount {
            guard FileManager.default.fileExists(atPath: item.fileURL.path), let duration = item.durationSeconds,
                  let published = await LyricAccuracyTest.publishedTiming(title: item.displayTitle, artist: item.artist ?? "", duration: duration),
                  published.count >= 12, Self.isEnglish(published.map(\.text).joined(separator: " ")) else { continue }
            if let song = await check(title: item.displayTitle, artist: item.artist ?? "", url: item.fileURL, duration: duration, published: published) {
                report.songs.append(song)
            }
        }
        report.state = report.songs.isEmpty ? "No English songs with published lyrics could be checked." : "done"
    }

    private func check(title: String, artist: String, url: URL, duration: Double, published: [SyncedLyricLine]) async -> Song? {
        let heatBefore = ProcessInfo.processInfo.thermalState.rawValue
        Self.recording.withLock { $0 = Recording(path: url.path) }
        _ = await SongAudioListener.listenWithSummary(to: url, titleHint: title, artistHint: artist, allowModelDownload: false, languageHint: "en")
        let heard = Self.recording.withLock { state -> Recording in
            let copy = state
            state = Recording()
            return copy
        }
        guard !heard.windows.isEmpty, !heard.samples.isEmpty,
              (try? Self.wav(heard.samples).write(to: Self.audioURL(report.songs.count))) != nil else { return nil }

        let started = Date()
        let plain = ResolvedTrackLyrics(
            cacheKey: "model-check|\(UUID().uuidString)", trackTitle: title, artistName: artist, isTimeSynced: false,
            sourceLabel: "Lyrics", attributionText: nil, syncedOffsetSeconds: 0,
            lines: published.filter { !$0.text.isEmpty }.map { SyncedLyricLine(startTime: 0, endTime: 0, text: $0.text) }
        )
        let timed = await ForcedAligner.shared.align(plain, fileURL: url)
        let score = LyricAccuracyTest.score(reference: published, timed: timed?.lines ?? [])
        return Song(
            title: title, artist: artist, audioSeconds: Double(heard.samples.count) / 16_000, transcribeSeconds: heard.seconds,
            heatBefore: heatBefore, heatAfter: ProcessInfo.processInfo.thermalState.rawValue, windows: heard.windows,
            timedLines: score.referenceLines, linesWithinHalfSecond: score.withinHalfSecond,
            medianLineError: score.medianAbsoluteError, timingSeconds: Date().timeIntervalSince(started)
        )
    }

    static func isEnglish(_ text: String) -> Bool {
        NLLanguageRecognizer.dominantLanguage(for: text) == .english
    }

    /// 16 kHz mono 16-bit WAV.
    static func wav(_ samples: [Float]) -> Data {
        var data = Data(capacity: 44 + samples.count * 2)
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        data.append(contentsOf: "RIFF".utf8); add(36 + bytes); data.append(contentsOf: "WAVEfmt ".utf8)
        add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(UInt32(16_000)); add(UInt32(32_000)); add(UInt16(2)); add(UInt16(16))
        data.append(contentsOf: "data".utf8); add(bytes)
        for sample in samples { add(Int16(max(-1, min(1, sample)) * 32_767)) }
        return data
    }
}
