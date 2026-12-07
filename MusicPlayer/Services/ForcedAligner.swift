import Accelerate
import AVFoundation
import CoreML
import Foundation
import UIKit
import os

/// Word timing model: lines the lyrics up with the singing itself. Instead of writing down what it hears and matching
/// that to the lyrics, it is given the lyrics and the separated vocals and finds when each letter is sung (CTC forced
/// alignment, Meta MMS aligner, 1,000+ languages through romanization; CC-BY-NC, fine for this personal app).
/// About 630 MB, downloaded once next to the speech model.
actor ForcedAligner {
    static let shared = ForcedAligner()

    // Model contract (chordai/mms-fa-aligner-coreml): 60 s of 16 kHz mono in, log-probabilities out, one frame per
    // 20 ms over 28 labels (blank, then letters and an apostrophe).
    static let sampleRate = 16_000
    static let windowSamples = 960_000
    static let framesPerWindow = 2_999
    static let classes = 28
    static let frameSeconds = 0.02
    /// Windows overlap by 10 s and only their middle is kept, so words at a window edge are never cut.
    static let hopSeconds = 50.0
    static let edgeSeconds = 5.0
    static let blank = 0
    /// Label numbers, as listed in the model's mms_fa_dict.json.
    static let labels: [Character: Int] = [
        "a": 1, "i": 2, "e": 3, "n": 4, "o": 5, "u": 6, "t": 7, "s": 8, "r": 9, "m": 10, "k": 11, "l": 12, "d": 13,
        "g": 14, "h": 15, "y": 16, "b": 17, "p": 18, "w": 19, "c": 20, "v": 21, "j": 22, "z": 23, "f": 24, "'": 25,
        "q": 26, "x": 27
    ]

    private static let logger = Logger(subsystem: "com.personal.musicplayer.offline", category: "ForcedAligner")
    private static let repoBase = "https://huggingface.co/chordai/mms-fa-aligner-coreml/resolve/main/mms_fa_aligner.mlpackage/"
    private static let packageFiles: [(path: String, bytes: Int64)] = [
        ("Manifest.json", 617),
        ("Data/com.apple.CoreML/model.mlmodel", 302_515),
        ("Data/com.apple.CoreML/weights/weight.bin", 630_959_608)
    ]

    static var modelsFolder: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlignerModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var packageURL: URL { modelsFolder.appendingPathComponent("mms_fa_aligner.mlpackage", isDirectory: true) }
    private static var compiledURL: URL { modelsFolder.appendingPathComponent("mms_fa_aligner.mlmodelc", isDirectory: true) }

    private var model: MLModel?
    private var loadTask: Task<MLModel?, Never>?
    private var lastFailure: Date?
    private var recent: [String: (lyrics: ResolvedTrackLyrics, fit: Double)] = [:]
    private var recentOrder: [String] = []
    private var activeAlignments = 0
    private var hasVerifiedReady = false
    private var idleUnloadTask: Task<Void, Never>?
    private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { _ in
            Task { await ForcedAligner.shared.handleMemoryWarning() }
        }
    }

    private func handleMemoryWarning() {
        recent.removeAll()
        recentOrder.removeAll()
        if activeAlignments == 0 && loadTask == nil && model != nil {
            model = nil
            Self.publish(hasVerifiedReady ? .ready : .downloaded, fraction: 1)
            Self.log("MJRM alignModel released on memory warning")
        }
    }

    /// Releases the 631 MB CoreML weights from RAM when idle while keeping `.mlmodelc` compiled on disk
    /// and preserving Settings `.ready` status so Whisper / audio playback never hits Jetsam.
    func releaseModelKeepingReadyStatus() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        guard activeAlignments == 0, loadTask == nil, model != nil else { return }
        model = nil
        if hasVerifiedReady {
            Self.publish(.ready, fraction: 1)
        }
        Self.log("MJRM alignModel idle-unloaded to free memory")
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = Task {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled else { return }
            releaseModelKeepingReadyStatus()
        }
    }

    // MARK: Status shown in Settings

    nonisolated static func publish(_ phase: SpeechModelStatus.Phase, fraction: Double? = nil) {
        Task { @MainActor in
            let status = SpeechModelStatus.shared
            let oldPhase = status.alignerPhase
            status.alignerPhase = phase
            if let fraction { status.alignerFraction = min(1, max(0, fraction)) }
            if phase != oldPhase {
                BackgroundWorkCoordinator.shared.refreshBackgroundState()
                ForcedAligner.log("MJRM alignModel=\(String(describing: phase))")
            }
        }
    }

    nonisolated static func publishProgress(_ fraction: Double) {
        Task { @MainActor in
            let status = SpeechModelStatus.shared
            if status.alignerPhase == .downloading { status.alignerFraction = min(1, max(0, fraction)) }
        }
    }

    func refreshStatus() {
        if model != nil || (hasVerifiedReady && FileManager.default.fileExists(atPath: Self.compiledURL.path)) {
            Self.publish(.ready, fraction: 1)
        } else if loadTask != nil {
            return
        } else if FileManager.default.fileExists(atPath: Self.compiledURL.path) {
            Self.publish(.downloaded, fraction: 1)
        } else if lastFailure != nil {
            Self.publish(.failed)
        } else {
            Self.publish(.notDownloaded, fraction: 0)
        }
    }

    // MARK: Loading

    /// Setting the model up is recorded before it starts and cleared after; if it's still recorded at the next
    /// launch, setup closed the app. After two such times the model is left off so the app can't crash on launch.
    private static let pendingKey = "musejrm.aligner.pendingSetup"
    private static let crashCountKey = "musejrm.aligner.cutShortCount"
    private static let launchID = UUID().uuidString

    private static func setupKeepsFailing() -> Bool {
        let defaults = UserDefaults.standard
        if let pending = defaults.string(forKey: pendingKey), pending != launchID {
            defaults.set(defaults.integer(forKey: crashCountKey) + 1, forKey: crashCountKey)
            defaults.removeObject(forKey: pendingKey)
            log("MJRM alignModel previous setup was cut short times=\(defaults.integer(forKey: crashCountKey))")
        }
        return defaults.integer(forKey: crashCountKey) >= 2
    }

    /// Downloads (once) and loads the model. Nil when it isn't available; lyric timing then works as before.
    func loadedModel(allowDownload: Bool = true, retryNow: Bool = false) async -> MLModel? {
        if let model { return model }
        if let loadTask { return await loadTask.value }
        if !retryNow, let lastFailure, Date().timeIntervalSince(lastFailure) < 300 { return nil }
        if retryNow { UserDefaults.standard.removeObject(forKey: Self.crashCountKey) }
        guard !Self.setupKeepsFailing() else {
            Self.publish(.failed)
            return nil
        }
        let task = Task<MLModel?, Never> {
            let fm = FileManager.default
            if !fm.fileExists(atPath: Self.compiledURL.path) {
                guard allowDownload else { return nil }
                Self.publish(.downloading, fraction: 0)
                guard await Self.downloadPackage() else { return nil }
                Self.publish(.preparing, fraction: 1)
                guard let compiled = try? await MLModel.compileModel(at: Self.packageURL) else { return nil }
                try? fm.removeItem(at: Self.compiledURL)
                do {
                    try fm.moveItem(at: compiled, to: Self.compiledURL)
                } catch {
                    return nil
                }
                try? fm.removeItem(at: Self.packageURL)
            }
            Self.publish(.preparing, fraction: 1)
            let defaults = UserDefaults.standard
            defaults.set(Self.launchID, forKey: Self.pendingKey)
            defaults.synchronize()
            let config = MLModelConfiguration()
            // Not the graphics chip: iOS blocks it in the background, and songs are timed on the home screen too.
            config.computeUnits = .cpuAndNeuralEngine
            let loaded = try? MLModel(contentsOf: Self.compiledURL, configuration: config)
            defaults.removeObject(forKey: Self.pendingKey)
            return loaded
        }
        loadTask = task
        let loaded = await task.value
        loadTask = nil
        if let loaded {
            model = loaded
            hasVerifiedReady = true
            lastFailure = nil
            UserDefaults.standard.removeObject(forKey: Self.crashCountKey)
            Self.publish(.ready, fraction: 1)
        } else {
            lastFailure = Date()
            Self.publish(.failed)
        }
        return loaded
    }

    /// Downloads the model's files without setting it up, so the download can run alongside the speech model's while
    /// the memory-heavy setup waits until the speech model is ready.
    func downloadOnly() async {
        guard model == nil, loadTask == nil, !FileManager.default.fileExists(atPath: Self.compiledURL.path) else { return }
        Self.publish(.downloading, fraction: 0)
        if await Self.downloadPackage() {
            Self.publish(.downloaded, fraction: 1)
        } else {
            lastFailure = Date()
            Self.publish(.failed)
        }
    }

    private static func downloadPackage() async -> Bool {
        let fm = FileManager.default
        let total = Double(packageFiles.reduce(0) { $0 + $1.bytes })
        var done = 0.0
        for file in packageFiles {
            let dest = packageURL.appendingPathComponent(file.path)
            if let size = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value, size == file.bytes {
                done += Double(file.bytes)
                continue
            }
            let before = done
            let bytes = Double(file.bytes)
            let reporter = DownloadProgressReporter(onProgress: { ForcedAligner.publishProgress((before + bytes * $0) / total) })
            guard let url = URL(string: repoBase + file.path),
                  let fetched = try? await URLSession.shared.download(from: url, delegate: reporter),
                  (fetched.1 as? HTTPURLResponse)?.statusCode == 200 else {
                return false
            }
            do {
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.moveItem(at: fetched.0, to: dest)
            } catch {
                return false
            }
            done += bytes
            publishProgress(done / total)
        }
        return true
    }

    // MARK: Aligning

    /// The lyrics with every line and word timed to where it's sung in `fileURL`, or nil when the model isn't
    /// available or the lyrics don't fit the singing well enough to trust.
    func align(_ lyrics: ResolvedTrackLyrics, fileURL: URL) async -> ResolvedTrackLyrics? {
        await alignWithFit(lyrics, fileURL: fileURL)?.lyrics
    }

    /// The timed lyrics and how well they fit the singing (average log-probability per letter; higher is better).
    func alignWithFit(_ lyrics: ResolvedTrackLyrics, fileURL: URL) async -> (lyrics: ResolvedTrackLyrics, fit: Double)? {
        guard AppSettings.isLyricAnalysisEnabled else { return nil }
        let lines = lyrics.lines.filter { !$0.isInstrumentalBreak && !$0.isSpokenDialogue }
        guard !lines.isEmpty, FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let key = (VocalSeparator.cacheKey(for: fileURL) ?? fileURL.path) + "|" + String(lines.map(\.text).joined(separator: "\n").hashValue)
        if let done = recent[key] { return done }
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        activeAlignments += 1
        defer {
            activeAlignments = max(0, activeAlignments - 1)
            if activeAlignments == 0 {
                scheduleIdleUnload()
            }
        }
        await WhisperTranscriptionEngine.shared.releaseModelIfIdleKeepingStatus()
        guard let model = await loadedModel(allowDownload: false) else {
            Self.log("MJRM align skipped: model not ready file=\(fileURL.lastPathComponent)")
            return nil
        }
        // .webm and other files iOS can't open are turned into a readable copy first, the same way the speech
        // model hears them (they used to be skipped as "length 0s").
        guard let readable = SongAudioListener.prepareReadableAudioFile(for: fileURL) else {
            Self.log("MJRM align skipped: unreadable file=\(fileURL.lastPathComponent)")
            return nil
        }
        defer {
            if let cleanup = readable.cleanupURL { try? FileManager.default.removeItem(at: cleanup) }
        }
        let duration = (try? await AVURLAsset(url: readable.url).load(.duration).seconds) ?? 0
        guard duration.isFinite, duration > 5, duration <= VocalSeparator.maxSeparatedSeconds else {
            Self.log(String(format: "MJRM align skipped: length %.0fs file=%@", duration, fileURL.lastPathComponent))
            return nil
        }
        guard let vocals = await VocalSeparator.shared.vocals16k(from: readable.url, maxSeconds: duration + 1),
              vocals.count > Self.sampleRate * 2 else {
            Self.log("MJRM align skipped: no separated vocals file=\(fileURL.lastPathComponent)")
            return nil
        }
        let started = Date()

        let words = Self.wordsToAlign(lines)
        let tokens = words.flatMap(\.tokens)
        guard !tokens.isEmpty else { return nil }
        let lineCount = Set(words.map(\.line)).count
        let result = await Task.detached(priority: Task.currentPriority) { () -> (frames: [Int], score: Double, emissionFrames: Int, skipped: Int)? in
            guard let stitched = Self.emissions(for: vocals, model: model),
                  let path = Self.alignTokensSkippingLines(
                      tokens,
                      lineRanges: Self.letterRanges(of: words),
                      emissions: stitched.values,
                      frames: stitched.frames,
                      classes: Self.classes
                  ) else {
                return nil
            }
            // Too many lines left out usually means the lines were hard to hear (a loud mix, a music video's
            // sound effects), not that they aren't sung: place every line instead.
            if Double(path.skippedLines.count) > Double(lineCount) * Self.maximumSkippedLineShare,
               let every = Self.alignTokens(tokens, emissions: stitched.values, frames: stitched.frames, classes: Self.classes) {
                Self.log("MJRM align placing every line: \(path.skippedLines.count) of \(lineCount) would have been left out")
                return (every.frames, every.averageLogProb, stitched.frames, 0)
            }
            return (path.frames, path.averageLogProb, stitched.frames, path.skippedLines.count)
        }.value
        guard let result else {
            Self.log("MJRM align failed file=\(fileURL.lastPathComponent)")
            return nil
        }
        let line = String(format: "MJRM align seconds=%.1f words=%ld letters=%ld avgLogP=%.2f skippedLines=%ld file=%@",
                          Date().timeIntervalSince(started), words.count, tokens.count, result.score, result.skipped,
                          fileURL.lastPathComponent)
        Self.log(line)
        // Lyrics that don't belong to this song (or a different version) fit poorly; keep the old timing then.
        // Most lines not found in the singing: these lyrics are for another song or a very different version.
        guard Double(result.skipped) <= Double(lineCount) * Self.maximumSkippedLineShare else {
            Self.log("MJRM align not used: \(result.skipped) of \(lineCount) lines not found in the singing")
            return nil
        }
        guard result.score > Self.minimumAverageLogProb else {
            Self.log(String(format: "MJRM align not used: fit %.2f below %.2f", result.score, Self.minimumAverageLogProb))
            return nil
        }
        let aligned = Self.applyTimings(to: lyrics, words: words, tokenFrames: result.frames)
        let firstLines = aligned.lines.prefix(3).map { String(format: "%.1f", $0.startTime) }.joined(separator: ",")
        let before = lyrics.lines.filter { !$0.isInstrumentalBreak && !$0.isSpokenDialogue }.prefix(3)
            .map { String(format: "%.1f", $0.startTime) }.joined(separator: ",")
        Self.log("MJRM align first lines \(firstLines) (were \(before))")
        recent[key] = (aligned, result.score)
        recentOrder.append(key)
        if recentOrder.count > 6 { recent[recentOrder.removeFirst()] = nil }
        return (aligned, result.score)
    }

    /// More than this share of lines left out means the lyrics don't belong to this recording.
    static let maximumSkippedLineShare = 0.35

    /// The letters of each lyric line, as ranges into the flattened letter list.
    nonisolated static func letterRanges(of words: [AlignWord]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var cursor = 0
        var lineStart = 0
        var currentLine: Int?
        for word in words {
            if word.line != currentLine {
                if currentLine != nil { ranges.append(lineStart..<cursor) }
                currentLine = word.line
                lineStart = cursor
            }
            cursor += word.tokens.count
        }
        if currentLine != nil { ranges.append(lineStart..<cursor) }
        return ranges
    }

    /// Below this average log-probability per letter, the lyrics don't match the singing well enough to use.
    static let minimumAverageLogProb = -6.0

    // MARK: Pure steps (tested)

    struct AlignWord: Equatable {
        let line: Int
        let index: Int
        let tokens: [Int]
    }

    /// Letters the model knows, for one word in any script: converted to Latin letters, accents removed, lowercased.
    nonisolated static func tokens(for word: String) -> [Int] {
        let latin = word.applyingTransform(.toLatin, reverse: false) ?? word
        let plain = (latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin).lowercased()
        return plain.compactMap { labels[$0 == "’" ? "'" : $0] }
    }

    /// The words of each line, in order, with the letters to find. Lines keep their own word split when they have
    /// one (karaoke lyrics), otherwise the text is split on spaces.
    nonisolated static func wordsToAlign(_ lines: [SyncedLyricLine]) -> [AlignWord] {
        var out: [AlignWord] = []
        for (lineIndex, line) in lines.enumerated() {
            let texts = line.words.isEmpty ? line.text.split(whereSeparator: \.isWhitespace).map(String.init) : line.words.map(\.text)
            for (wordIndex, text) in texts.enumerated() {
                out.append(AlignWord(line: lineIndex, index: wordIndex, tokens: tokens(for: text)))
            }
        }
        return out
    }

    /// Start sample of each 60 s window: every 50 s, enough to cover `sampleCount`.
    nonisolated static func windowStarts(sampleCount: Int) -> [Int] {
        guard sampleCount > windowSamples else { return [0] }
        let hop = Int(hopSeconds) * sampleRate
        var starts: [Int] = []
        var s = 0
        while true {
            starts.append(s)
            if s + windowSamples >= sampleCount { break }
            s += hop
        }
        return starts
    }

    /// Runs the model over the vocals window by window and stitches the middles together: one row of `classes`
    /// log-probabilities per 20 ms frame. Nil when the model's output is unusable.
    nonisolated static func emissions(for samples: [Float], model: MLModel) -> (values: [Float], frames: Int)? {
        stitchEmissions(sampleCount: samples.count) { start in
            autoreleasepool {
                guard let input = try? MLMultiArray(shape: [1, NSNumber(value: windowSamples)], dataType: .float32) else { return nil }
                let pointer = input.dataPointer.bindMemory(to: Float.self, capacity: windowSamples)
                pointer.initialize(repeating: 0, count: windowSamples)
                let count = max(0, min(windowSamples, samples.count - start))
                if count > 0 {
                    samples.withUnsafeBufferPointer { src in pointer.update(from: src.baseAddress! + start, count: count) }
                    // The model was trained on audio scaled to zero mean and unit variance; the separated vocals are
                    // much quieter than that, which weakens every letter's score.
                    normalize(pointer, count: count)
                }
                guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["waveform": input]),
                      let output = try? model.prediction(from: provider),
                      let name = output.featureNames.first,
                      let array = output.featureValue(for: name)?.multiArrayValue else { return nil }
                return VocalSeparator.readFloats(array, count: framesPerWindow * classes)
            }
        }
    }

    /// Scales `count` samples to zero mean and unit variance in place (as the model's training audio was). Near
    /// silence is left as it is so noise isn't blown up.
    nonisolated static func normalize(_ samples: UnsafeMutablePointer<Float>, count: Int) {
        guard count > 1 else { return }
        var mean: Float = 0
        var meanSquare: Float = 0
        vDSP_meanv(samples, 1, &mean, vDSP_Length(count))
        vDSP_measqv(samples, 1, &meanSquare, vDSP_Length(count))
        let variance = max(0, meanSquare - mean * mean)
        let deviation = variance.squareRoot()
        guard deviation > 1e-4 else { return }
        var negMean = -mean
        var scale = 1 / deviation
        vDSP_vsadd(samples, 1, &negMean, samples, 1, vDSP_Length(count))
        vDSP_vsmul(samples, 1, &scale, samples, 1, vDSP_Length(count))
    }

    /// Stitches per-window model output (`run` returns `framesPerWindow × classes` values for the window starting at
    /// a sample). Each window contributes only its middle (from 5 s in to 5 s before its end), except at the song's
    /// start and end.
    nonisolated static func stitchEmissions(sampleCount: Int, run: (Int) -> [Float]?) -> (values: [Float], frames: Int)? {
        let totalSeconds = Double(sampleCount) / Double(sampleRate)
        let frames = max(1, Int((totalSeconds / frameSeconds).rounded(.up)))
        var values = [Float](repeating: -.infinity, count: frames * classes)
        var filled = [Bool](repeating: false, count: frames)
        var bad = 0
        var total = 0
        let starts = windowStarts(sampleCount: sampleCount)
        for (w, start) in starts.enumerated() {
            guard var window = run(start), window.count >= framesPerWindow * classes else { return nil }
            bad += VocalSeparator.sanitize(&window)
            total += window.count
            let startSeconds = Double(start) / Double(sampleRate)
            let keepFrom = w == 0 ? 0 : startSeconds + edgeSeconds
            let keepTo = w == starts.count - 1 ? totalSeconds : startSeconds + Double(windowSamples) / Double(sampleRate) - edgeSeconds
            for f in 0..<framesPerWindow {
                let t = startSeconds + Double(f) * frameSeconds
                guard t >= keepFrom - 1e-6, t < keepTo else { continue }
                let g = Int((t / frameSeconds).rounded())
                guard g < frames, !filled[g] else { continue }
                filled[g] = true
                for c in 0..<classes { values[g * classes + c] = window[f * classes + c] }
            }
        }
        guard total > 0, Double(bad) / Double(total) <= 0.2 else { return nil }
        // Frames no window covered (rounding at the very end) count as silence.
        for g in 0..<frames where !filled[g] {
            for c in 0..<classes { values[g * classes + c] = c == blank ? 0 : -30 }
        }
        return (values, frames)
    }

    /// CTC forced alignment: the frame where each letter is sung, in order, by the best path through the model's
    /// log-probabilities. Each frame either stays (silence, or the same letter held) or moves on to the next letter.
    nonisolated static func alignTokens(_ tokens: [Int], emissions: [Float], frames: Int, classes: Int) -> (frames: [Int], averageLogProb: Double)? {
        let n = tokens.count
        guard n > 0, frames >= n, emissions.count >= frames * classes else { return nil }
        let negInf = -Float.greatestFiniteMagnitude
        var previous = [Float](repeating: negInf, count: n + 1)
        var current = [Float](repeating: negInf, count: n + 1)
        previous[0] = 0
        // moved[t * (n + 1) + j]: the best way to have j letters after frame t was to sing letter j in frame t.
        var moved = [Bool](repeating: false, count: frames * (n + 1))
        for t in 0..<frames {
            let row = t * classes
            let blankScore = emissions[row + blank]
            // Only letter counts reachable by now, and still able to finish in the frames left.
            let lowest = max(0, n - (frames - t))
            let highest = min(n, t + 1)
            for j in 0...n { current[j] = negInf }
            for j in lowest...highest {
                var best = negInf
                var advanced = false
                if previous[j] > negInf {
                    let hold = j > 0 ? max(blankScore, emissions[row + tokens[j - 1]]) : blankScore
                    best = previous[j] + hold
                }
                if j > 0, previous[j - 1] > negInf {
                    let move = previous[j - 1] + emissions[row + tokens[j - 1]]
                    if move > best {
                        best = move
                        advanced = true
                    }
                }
                current[j] = best
                moved[t * (n + 1) + j] = advanced
            }
            swap(&previous, &current)
        }
        guard previous[n] > negInf else { return nil }
        // Walk back to find the frame where each letter starts.
        var tokenFrames = [Int](repeating: 0, count: n)
        var j = n
        var t = frames - 1
        var total: Double = 0
        while t >= 0 && j > 0 {
            if moved[t * (n + 1) + j] {
                tokenFrames[j - 1] = t
                total += Double(emissions[t * classes + tokens[j - 1]])
                j -= 1
            }
            t -= 1
        }
        guard j == 0 else { return nil }
        return (tokenFrames, total / Double(n))
    }

    /// Log-probability cost per letter of leaving a line out. A line whose letters fit the singing worse than this
    /// (on average) isn't sung in this version (a radio edit, a shorter cut) and is skipped instead of dragging the
    /// lines around it out of place.
    /// Sung letters in a loud mix often score -3 to -6 each, so the cost sits well above that: only lines with
    /// no trace in the singing are left out (4.5 left out 28 of 72 Espresso lines that were sung).
    static let skipCostPerLetter: Float = 9.0

    /// Like `alignTokens`, but whole lines (letters `lineRanges[k]`) may be left out at a cost. Skipped letters get
    /// frame -1. The fit averages only the letters that were placed.
    nonisolated static func alignTokensSkippingLines(
        _ tokens: [Int],
        lineRanges: [Range<Int>],
        emissions: [Float],
        frames: Int,
        classes: Int
    ) -> (frames: [Int], averageLogProb: Double, skippedLines: [Int])? {
        let n = tokens.count
        guard n > 0, frames > 0, emissions.count >= frames * classes else { return nil }
        let ranges = lineRanges.filter { !$0.isEmpty }
        let negInf = -Float.greatestFiniteMagnitude
        var previous = [Float](repeating: negInf, count: n + 1)
        var current = [Float](repeating: negInf, count: n + 1)
        previous[0] = 0
        var moved = [Bool](repeating: false, count: frames * (n + 1))
        // skipped[t * lines + k]: at frame t, reaching the end of line k came from leaving line k out.
        var skipped = [Bool](repeating: false, count: frames * max(1, ranges.count))
        for t in 0..<frames {
            let row = t * classes
            let blankScore = emissions[row + blank]
            for j in 0...n { current[j] = negInf }
            for j in 0...n {
                var best = negInf
                var advanced = false
                if previous[j] > negInf {
                    let hold = j > 0 ? max(blankScore, emissions[row + tokens[j - 1]]) : blankScore
                    best = previous[j] + hold
                }
                if j > 0, previous[j - 1] > negInf {
                    let move = previous[j - 1] + emissions[row + tokens[j - 1]]
                    if move > best {
                        best = move
                        advanced = true
                    }
                }
                current[j] = best
                moved[t * (n + 1) + j] = advanced
            }
            for (k, range) in ranges.enumerated() {
                let start = current[range.lowerBound]
                guard start > negInf else { continue }
                let viaSkip = start - skipCostPerLetter * Float(range.count)
                if viaSkip > current[range.upperBound] {
                    current[range.upperBound] = viaSkip
                    skipped[t * ranges.count + k] = true
                }
            }
            swap(&previous, &current)
        }
        guard previous[n] > negInf else { return nil }
        var tokenFrames = [Int](repeating: -1, count: n)
        var skippedLines: [Int] = []
        var j = n
        var t = frames - 1
        var total: Double = 0
        var placed = 0
        while j > 0 {
            guard t >= 0 else { return nil }
            if let k = ranges.firstIndex(where: { $0.upperBound == j }), skipped[t * ranges.count + k] {
                skippedLines.append(k)
                j = ranges[k].lowerBound
                continue
            }
            if moved[t * (n + 1) + j] {
                tokenFrames[j - 1] = t
                total += Double(emissions[t * classes + tokens[j - 1]])
                placed += 1
                j -= 1
            }
            t -= 1
        }
        guard placed > 0 else { return nil }
        return (tokenFrames, total / Double(placed), skippedLines.sorted())
    }

    /// Moves every line and word to the aligned times. Words with no letters (numbers, symbols) sit between their
    /// neighbours; a line ends where the next one starts, at most 1.5 s after its last word.
    nonisolated static func applyTimings(to lyrics: ResolvedTrackLyrics, words: [AlignWord], tokenFrames: [Int]) -> ResolvedTrackLyrics {
        let songLines = lyrics.lines.filter { !$0.isInstrumentalBreak && !$0.isSpokenDialogue }
        var starts = [Double?](repeating: nil, count: words.count)
        var ends = [Double?](repeating: nil, count: words.count)
        var cursor = 0
        // Lines the model left out (not sung in this version) have no placed letters at all; they aren't shown.
        var placedLines = Set<Int>()
        var linesWithLetters = Set<Int>()
        for (i, word) in words.enumerated() {
            guard !word.tokens.isEmpty else { continue }
            linesWithLetters.insert(word.line)
            let first = tokenFrames[cursor]
            let last = tokenFrames[cursor + word.tokens.count - 1]
            cursor += word.tokens.count
            guard first >= 0, last >= 0 else { continue }
            placedLines.insert(word.line)
            starts[i] = Double(first) * frameSeconds
            ends[i] = Double(last + 1) * frameSeconds
        }
        // Fill words without letters from their neighbours.
        for i in words.indices where starts[i] == nil {
            let before = (0..<i).reversed().first { ends[$0] != nil }.flatMap { ends[$0] } ?? 0
            let after = (i + 1..<words.count).first { starts[$0] != nil }.flatMap { starts[$0] } ?? before
            starts[i] = before
            ends[i] = max(before, after)
        }
        var lines: [SyncedLyricLine] = []
        for (lineIndex, line) in songLines.enumerated() {
            if linesWithLetters.contains(lineIndex) && !placedLines.contains(lineIndex) { continue }
            let wordIdx = words.indices.filter { words[$0].line == lineIndex }
            guard let firstIdx = wordIdx.first, let lastIdx = wordIdx.last,
                  let lineStart = starts[firstIdx], let lastEnd = ends[lastIdx] else {
                continue
            }
            let texts = line.words.isEmpty ? line.text.split(whereSeparator: \.isWhitespace).map(String.init) : line.words.map(\.text)
            let timedWords = wordIdx.enumerated().map { position, i in
                LyricWordTiming(
                    id: position < line.words.count ? line.words[position].id : UUID(),
                    text: texts[position],
                    startTime: starts[i] ?? lineStart,
                    endTime: max(starts[i] ?? lineStart, ends[i] ?? lastEnd),
                    hasTrailingSpace: position < line.words.count ? line.words[position].hasTrailingSpace : true
                )
            }
            lines.append(SyncedLyricLine(
                id: line.id,
                startTime: lineStart,
                endTime: lastEnd,
                text: line.text,
                words: timedWords,
                isInstrumentalBreak: false,
                hasNativeWordTimings: true,
                isSpokenDialogue: false
            ))
        }
        for i in lines.indices.dropLast() {
            let lastWordEnd = lines[i].endTime
            let next = lines[i + 1].startTime
            lines[i].endTime = max(lastWordEnd, min(next, lastWordEnd + 1.5))
        }
        return ResolvedTrackLyrics(
            cacheKey: lyrics.cacheKey,
            trackTitle: lyrics.trackTitle,
            artistName: lyrics.artistName,
            isTimeSynced: true,
            sourceLabel: lyrics.sourceLabel,
            attributionText: (lyrics.attributionText ?? "Lyrics") + " · word timing model",
            syncedOffsetSeconds: 0,
            tempoScale: 1.0,
            expectedDurationSeconds: lyrics.expectedDurationSeconds,
            alignmentVersion: lyrics.alignmentVersion,
            lines: lines
        )
    }

    nonisolated static func log(_ line: String) {
        logger.notice("\(line, privacy: .public)")
        DebugLogBuffer.shared.append(line)
    }
}
