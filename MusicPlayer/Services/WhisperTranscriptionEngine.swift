import Accelerate
import AVFoundation
import CoreML
import Foundation
import Observation
import os
import WhisperKit

/// Observable download / readiness state of the on-device lyrics speech model, shown in Settings.
@MainActor
@Observable
final class SpeechModelStatus {
    static let shared = SpeechModelStatus()

    enum Phase: Equatable, Sendable {
        case notDownloaded
        case downloading
        case preparing
        case downloaded
        case ready
        case failed
    }

    var phase: Phase = .notDownloaded
    /// 0...1 download progress while `phase == .downloading`.
    var fraction: Double = 0
    var detail: String?

    private init() {}

    var isBusy: Bool { phase == .downloading || phase == .preparing }

    static let logger = Logger(subsystem: "com.personal.musicplayer.offline", category: "SpeechModel")
}

/// On-device CoreML Whisper transcription engine backed by `WhisperKit`.
/// Keeps the `.ipa` small by downloading the quantized `openai_whisper-base` CoreML bundle once into
/// `Application Support/WhisperModels` and running locally on the Neural Engine afterwards.
actor WhisperTranscriptionEngine {
    static let shared = WhisperTranscriptionEngine()

    struct TranscribedWord: Sendable {
        let rawText: String
        let token: String
        let startTime: Double
        let endTime: Double
    }

    struct TranscriptionSummary: Sendable {
        let words: [TranscribedWord]
        let detectedLanguage: String?
        let avgNoSpeechProb: Double
        let durationSeconds: Double
    }

    /// Whisper large-v3 turbo (compressed, 632 MB): far more accurate on sung and rapped lyrics than small. If it
    /// can't load on this phone, small and then base are used instead.
    static let primaryVariantName = "openai_whisper-large-v3-v20240930_turbo_632MB"
    static let fallbackVariantNames = ["openai_whisper-small", "openai_whisper-base"]
    private static let savedFolderDefaultsKey = "musejrm.whisper.modelFolder.v3"
    /// Time cap for loading/compiling the model on device (the download itself is not capped). The first setup of
    /// the large model on the Neural Engine can take several minutes.
    static let downloadLoadTimeoutSeconds: Double = 900
    private static let backgroundSafeComputeOptions = ModelComputeOptions(
        melCompute: .cpuAndNeuralEngine,
        audioEncoderCompute: .cpuAndNeuralEngine,
        textDecoderCompute: .cpuAndNeuralEngine
    )

    private var whisperKit: WhisperKit?
    private var initTask: Task<WhisperKit?, Never>?
    private var initTaskIsNetworkDownload = false
    private var lastFailureAt: Date?

    var isModelReadyInMemory: Bool {
        whisperKit != nil
    }

    private static var modelsBaseURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhisperModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private init() {}

    /// User-initiated download from Settings: clears the retry cooldown and downloads (with progress) + loads the model.
    @discardableResult
    func downloadNow() async -> Bool {
        lastFailureAt = nil
        // Both models download at the same time.
        async let separator = VocalSeparator.shared.loadedModel()
        let loaded = await ensureLoaded(allowDownload: true) != nil
        _ = await separator
        return loaded
    }

    /// Re-publishes the current state for the Settings screen without starting any download.
    func refreshStatus() {
        if whisperKit != nil {
            Self.publish(.ready, fraction: 1)
        } else if initTask != nil {
            return
        } else if isModelCachedLocally {
            Self.publish(.downloaded, fraction: 1)
        } else {
            Self.publish(.notDownloaded, fraction: 0)
        }
    }

    nonisolated static func publish(_ phase: SpeechModelStatus.Phase, fraction: Double? = nil, detail: String? = nil) {
        Task { @MainActor in
            let status = SpeechModelStatus.shared
            let oldPhase = status.phase
            let oldBucket = Int(status.fraction * 10)
            status.phase = phase
            if let fraction { status.fraction = min(1, max(0, fraction)) }
            status.detail = detail
            if phase != oldPhase {
                // Start or stop keeping the app awake in the background while the model is set up.
                BackgroundWorkCoordinator.shared.refreshBackgroundState()
            }
            if phase != oldPhase || Int(status.fraction * 10) != oldBucket {
                let line = "MJRM speechModel=\(String(describing: phase)) progress=\(Int((status.fraction * 100).rounded()))% \(detail ?? "")"
                SpeechModelStatus.logger.notice("\(line, privacy: .public)")
                DebugLogBuffer.shared.append(line)
            }
        }
    }

    /// Warms up or downloads the local Whisper CoreML model silently in background after app launch.
    func warmUpInBackground() async {
        Self.relocateLegacyDocumentsHuggingFaceFolder()
        // The vocal separation model (about 33 MB) downloads alongside the speech model, so both are ready together.
        async let separator = VocalSeparator.shared.loadedModel()
        _ = await ensureLoaded(allowDownload: true)
        _ = await separator
    }

    /// Moves any legacy `Documents/huggingface` cache created by older WhisperKit defaults out of user Documents
    /// into `Application Support/WhisperModels` so users never see an internal cache folder in Files.
    nonisolated static func relocateLegacyDocumentsHuggingFaceFolder() {
        let fm = FileManager.default
        guard let docsURL = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let legacyHF = docsURL.appendingPathComponent("huggingface", isDirectory: true)
        guard fm.fileExists(atPath: legacyHF.path) else { return }

        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let modelsBase = appSupport.appendingPathComponent("WhisperModels", isDirectory: true)
        try? fm.createDirectory(at: modelsBase, withIntermediateDirectories: true)
        let destHF = modelsBase.appendingPathComponent("huggingface", isDirectory: true)

        if !fm.fileExists(atPath: destHF.path) {
            if (try? fm.moveItem(at: legacyHF, to: destHF)) != nil {
                return
            }
        }

        if let enumerator = fm.enumerator(at: legacyHF, includingPropertiesForKeys: [.isDirectoryKey]) {
            let basePath = legacyHF.standardizedFileURL.path
            while let src = enumerator.nextObject() as? URL {
                let isDir = (try? src.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                let rel = String(src.standardizedFileURL.path.dropFirst(basePath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard !rel.isEmpty else { continue }
                let target = destHF.appendingPathComponent(rel, isDirectory: isDir)
                if isDir {
                    try? fm.createDirectory(at: target, withIntermediateDirectories: true)
                } else if !fm.fileExists(atPath: target.path) {
                    try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? fm.moveItem(at: src, to: target)
                }
            }
        }
        try? fm.removeItem(at: legacyHF)
    }

    var isModelCachedLocally: Bool {
        guard let saved = UserDefaults.standard.string(forKey: Self.savedFolderDefaultsKey),
              !saved.isEmpty else {
            return false
        }
        return FileManager.default.fileExists(atPath: saved)
    }

    /// Transcribes an entire audio/video file (up to `maxSeconds`) into word-level timestamps using Whisper.
    /// Returns `nil` when the model isn't ready/available so the caller falls back cleanly to `SFSpeechRecognizer`.
    func transcribeWholeFile(
        fileURL: URL,
        maxSeconds: Double = 15 * 60,
        allowDownload: Bool = false,
        languageHint: String? = nil,
        onProgress: (@Sendable (Int, Int, Double) -> Void)? = nil
    ) async -> [TranscribedWord]? {
        guard let summary = await transcribeWholeFileSummary(
            fileURL: fileURL,
            maxSeconds: maxSeconds,
            allowDownload: allowDownload,
            languageHint: languageHint,
            onProgress: onProgress
        ), !summary.words.isEmpty else {
            return nil
        }
        return summary.words
    }

    func transcribeWholeFileSummary(
        fileURL: URL,
        maxSeconds: Double = 15 * 60,
        allowDownload: Bool = false,
        languageHint: String? = nil,
        promptHint: String? = nil,
        onProgress: (@Sendable (Int, Int, Double) -> Void)? = nil
    ) async -> TranscriptionSummary? {
        // The same song is often listened to twice in a row (identifying it, then checking lyric timing while it
        // plays). Reuse the recent result instead of running separation and the speech model again.
        let cacheKey = Self.transcriptCacheKey(for: fileURL)
        // Reusable when it already covered the whole song, or at least as much as is asked for now.
        if let cacheKey, let cached = recentTranscripts[cacheKey],
           cached.wholeSong || cached.coveredSeconds >= maxSeconds - 0.5 {
            if cached.coveredSeconds <= maxSeconds + 0.5 { return cached.summary }
            let words = cached.summary.words.filter { $0.startTime < maxSeconds }
            return TranscriptionSummary(
                words: words,
                detectedLanguage: cached.summary.detectedLanguage,
                avgNoSpeechProb: cached.summary.avgNoSpeechProb,
                durationSeconds: min(maxSeconds, cached.summary.durationSeconds)
            )
        }
        let fresh = await transcribeUncached(
            fileURL: fileURL,
            maxSeconds: maxSeconds,
            allowDownload: allowDownload,
            languageHint: languageHint,
            promptHint: promptHint,
            onProgress: onProgress
        )
        if let cacheKey, let fresh {
            if recentTranscripts.count >= 6, let oldest = recentTranscripts.min(by: { $0.value.storedAt < $1.value.storedAt })?.key {
                recentTranscripts[oldest] = nil
            }
            let wholeSong = fresh.durationSeconds < maxSeconds - 0.5
            recentTranscripts[cacheKey] = (fresh, fresh.durationSeconds, wholeSong, Date())
        }
        return fresh
    }

    private var recentTranscripts: [String: (summary: TranscriptionSummary, coveredSeconds: Double, wholeSong: Bool, storedAt: Date)] = [:]

    private static func transcriptCacheKey(for url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\(size)|\(Int(modified))"
    }

    private func transcribeUncached(
        fileURL: URL,
        maxSeconds: Double,
        allowDownload: Bool,
        languageHint: String?,
        promptHint: String?,
        onProgress: (@Sendable (Int, Int, Double) -> Void)?
    ) async -> TranscriptionSummary? {
        guard let prepared = SongAudioListener.prepareReadableAudioFile(for: fileURL) else {
            return nil
        }
        defer {
            if let cleanup = prepared.cleanupURL {
                try? FileManager.default.removeItem(at: cleanup)
            }
        }

        guard let kit = await ensureLoaded(allowDownload: allowDownload) else {
            return nil
        }
        // Listen to the singing alone when the vocal separation model is available; otherwise the full mix with
        // the existing voice-band enhancement, exactly as before.
        let pcm: (samples: [Float], durationSeconds: Double)
        if let vocals = await VocalSeparator.shared.vocals16k(from: prepared.url, maxSeconds: maxSeconds),
           vocals.count > WhisperKit.sampleRate * 2 {
            pcm = (vocals, Double(vocals.count) / Double(WhisperKit.sampleRate))
        } else {
            guard let mixed = await Self.extract16kVocalEnhancedPCM(from: prepared.url, maxSeconds: maxSeconds),
                  !mixed.samples.isEmpty else {
                return nil
            }
            pcm = mixed
        }

        let totalSec = pcm.durationSeconds
        let totalChunks = max(1, Int(ceil(totalSec / 30.0)))
        let useAutoLang = (languageHint?.isEmpty ?? true)
        var options = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: useAutoLang ? nil : languageHint,
            temperature: 0.0,
            temperatureIncrementOnFallback: 0.25,
            temperatureFallbackCount: 1,
            usePrefillPrompt: true,
            detectLanguage: useAutoLang,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            wordTimestamps: true,
            suppressBlank: true,
            noSpeechThreshold: 0.92,
            chunkingStrategy: nil
        )
        // Context hint (song title / artist only, never candidate lyrics, so the transcript can't just echo
        // the lyrics we are trying to verify). Helps names, slang and script choice (e.g. Japanese titles).
        if let promptHint, !promptHint.isEmpty, let tokenizer = kit.tokenizer {
            let promptTokens = tokenizer.encode(text: " " + promptHint)
                .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
            if !promptTokens.isEmpty {
                options.promptTokens = Array(promptTokens.prefix(48))
            }
        }

        onProgress?(1, totalChunks, totalSec)
        // Parallel listening: split the song into overlapping 30s slices (every part of the song is kept, nothing
        // is skipped for being instrumental) and decode up to 4 slices at once on the Neural Engine.
        let transcribeStarted = Date()
        let sampleRate = WhisperKit.sampleRate
        let slices = Self.transcriptionSlices(totalSamples: pcm.samples.count, sampleRate: sampleRate)
        var sliceResultSets: [(results: [TranscriptionResult], offset: Double, keep: Range<Double>)] = []
        var lockedLanguage: String?
        if slices.count <= 1 {
            guard let results = try? await kit.transcribe(
                audioArray: pcm.samples,
                decodeOptions: options,
                callback: { progress in
                    let step = max(1, min(totalChunks, progress.windowId + 1))
                    onProgress?(step, totalChunks, totalSec)
                    return !Task.isCancelled
                }
            ) else {
                return nil
            }
            sliceResultSets = [(results, 0, 0..<Double.greatestFiniteMagnitude)]
        } else {
            var sliceOptions = options
            if useAutoLang {
                // Detect the language once on the loudest slice and use it for every slice, so a beat-only slice
                // can't be decoded as a random language on its own.
                let loudest = slices.max(by: { Self.rms(pcm.samples, $0.start, $0.end) < Self.rms(pcm.samples, $1.start, $1.end) })
                if let loudest,
                   let detected = try? await kit.detectLangauge(audioArray: Array(pcm.samples[loudest.start..<loudest.end])),
                   let raw = detected.langProbs[detected.language] {
                    let probability = raw <= 0 ? Double(exp(raw)) : Double(raw)
                    if probability >= 0.6 { lockedLanguage = detected.language }
                }
            }
            if let lockedLanguage {
                sliceOptions.language = lockedLanguage
                sliceOptions.detectLanguage = false
            }
            sliceOptions.concurrentWorkerCount = 4
            let arrays = slices.map { Array(pcm.samples[$0.start..<$0.end]) }
            let outcomes = await kit.transcribeWithResults(
                audioArrays: arrays,
                decodeOptions: sliceOptions,
                callback: { progress in
                    let step = max(1, min(totalChunks, progress.windowId + 1))
                    onProgress?(step, totalChunks, totalSec)
                    return !Task.isCancelled
                }
            )
            for (index, outcome) in outcomes.enumerated() where index < slices.count {
                if case .success(let results) = outcome {
                    let slice = slices[index]
                    sliceResultSets.append((results, Double(slice.start) / Double(sampleRate), slice.keepStart..<slice.keepEnd))
                }
            }
            guard !sliceResultSets.isEmpty else { return nil }
        }
        let elapsed = Date().timeIntervalSince(transcribeStarted)
        let timingLine = "MJRM transcribe seconds=\(String(format: "%.1f", elapsed)) audio=\(String(format: "%.1f", totalSec)) slices=\(slices.count) lang=\(lockedLanguage ?? languageHint ?? "auto")"
        Self.transcribeLogger.notice("\(timingLine, privacy: .public)")
        DebugLogBuffer.shared.append(timingLine)

        onProgress?(totalChunks, totalChunks, totalSec)
        var words: [TranscribedWord] = []
        var langCounts: [String: Int] = [:]
        var noSpeechSum = 0.0
        var noSpeechWeight = 0.0

        func extractWords(
            from segResults: [TranscriptionResult],
            timeUpperBound: Double? = nil,
            timeOffset: Double = 0,
            keepRange: Range<Double>? = nil
        ) -> (words: [TranscribedWord], langs: [String: Int], nsSum: Double, nsWeight: Double) {
            var localWords: [TranscribedWord] = []
            var localLangs: [String: Int] = [:]
            var localSum = 0.0
            var localWeight = 0.0
            let captionNoisePhrases = [
                "thanks for watching", "thank you for watching", "subscribe to",
                "subtitles by", "amara.org", "구독과 좋아요", "[music]", "(music)"
            ]
            for result in segResults {
                let lang = result.language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !lang.isEmpty {
                    localLangs[lang, default: 0] += max(1, result.segments.count)
                }
                for seg in result.segments {
                    let segDur = max(0.1, Double(seg.end - seg.start))
                    localSum += Double(seg.noSpeechProb) * segDur
                    localWeight += segDur
                    // Hip-hop / beat-backed & sparse vaporwave vocal adlibs often sit in noSpeechProb 0.72..0.97;
                    // only discard near-certain silence or silence noise hallucinations.
                    if seg.noSpeechProb > 0.98 { continue }
                    let lowerSeg = seg.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if seg.noSpeechProb > 0.50 && captionNoisePhrases.contains(where: { lowerSeg.contains($0) }) {
                        continue
                    }
                    if seg.noSpeechProb > 0.72 && (lowerSeg == "thank you" || lowerSeg == "thank you." || lowerSeg == "you") {
                        continue
                    }
                    if let segWords = seg.words, !segWords.isEmpty {
                        for w in segWords {
                            let cleanedRaw = w.word
                                .replacingOccurrences(of: #"<\|[^>]+\|>"#, with: "", options: .regularExpression)
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            let parts = cleanedRaw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                            guard !parts.isEmpty else { continue }
                            let s0 = max(0, Double(w.start)) + timeOffset
                            if let timeUpperBound, s0 >= timeUpperBound { continue }
                            if let keepRange, !keepRange.contains(s0) { continue }
                            let e0 = max(s0 + 0.05, Double(w.end) + timeOffset)
                            let stepDur = (e0 - s0) / Double(parts.count)
                            for (idx, p) in parts.enumerated() {
                                let tok = SongAudioListener.normalizeToken(p)
                                guard !tok.isEmpty else { continue }
                                let ws = s0 + Double(idx) * stepDur
                                let we = max(ws + 0.05, s0 + Double(idx + 1) * stepDur)
                                localWords.append(TranscribedWord(rawText: p, token: tok, startTime: ws, endTime: we))
                            }
                        }
                    } else {
                        let cleanSeg = seg.text
                            .replacingOccurrences(of: #"<\|[^>]+\|>"#, with: "", options: .regularExpression)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let parts = cleanSeg.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                        guard !parts.isEmpty else { continue }
                        let s0 = max(0, Double(seg.start)) + timeOffset
                        if let timeUpperBound, s0 >= timeUpperBound { continue }
                        if let keepRange, !keepRange.contains(s0) { continue }
                        let e0 = max(s0 + 0.2, Double(seg.end) + timeOffset)
                        let stepDur = (e0 - s0) / Double(parts.count)
                        for (idx, p) in parts.enumerated() {
                            let tok = SongAudioListener.normalizeToken(p)
                            guard !tok.isEmpty else { continue }
                            let ws = s0 + Double(idx) * stepDur
                            let we = max(ws + 0.05, s0 + Double(idx + 1) * stepDur)
                            localWords.append(TranscribedWord(rawText: p, token: tok, startTime: ws, endTime: we))
                        }
                    }
                }
            }
            return (localWords, localLangs, localSum, localWeight)
        }

        for sliceSet in sliceResultSets {
            let pass = extractWords(from: sliceSet.results, timeOffset: sliceSet.offset, keepRange: sliceSet.keep)
            words.append(contentsOf: pass.words)
            for (lang, count) in pass.langs { langCounts[lang, default: 0] += count }
            noSpeechSum += pass.nsSum
            noSpeechWeight += pass.nsWeight
        }
        words.sort { $0.startTime < $1.startTime }
        let dominantLang = langCounts.max(by: { $0.value < $1.value })?.key

        // Opening blind-spot rescue: when loud opening vocals (e.g. heavy vocoder/autotune hooks) precede a loud rap verse
        // in window 0, decode just the opening slice once with the resolved song language.
        let firstWordTime = words.first?.startTime ?? totalSec
        if totalSec >= 20.0 && firstWordTime >= 9.0 {
            let checkEnd = min(pcm.samples.count, Int(12.0 * Double(WhisperKit.sampleRate)))
            if checkEnd > WhisperKit.sampleRate * 2 {
                let sumSq = pcm.samples[0..<checkEnd].reduce(0.0) { $0 + Double($1 * $1) }
                let openingRMS = sqrt(sumSq / Double(checkEnd))
                if openingRMS > 0.03 {
                    let rescueSamples = Array(pcm.samples[0..<min(pcm.samples.count, Int(16.0 * Double(WhisperKit.sampleRate)))])
                    let rescueLang = dominantLang ?? languageHint ?? "en"
                    let rescueOpts = DecodingOptions(
                        verbose: false,
                        task: .transcribe,
                        language: rescueLang,
                        temperature: 0.0,
                        temperatureIncrementOnFallback: 0.25,
                        temperatureFallbackCount: 1,
                        usePrefillPrompt: true,
                        detectLanguage: false,
                        skipSpecialTokens: true,
                        withoutTimestamps: false,
                        wordTimestamps: true,
                        suppressBlank: true,
                        noSpeechThreshold: 0.96,
                        chunkingStrategy: nil
                    )
                    if let rescueResults = try? await kit.transcribe(audioArray: rescueSamples, decodeOptions: rescueOpts) {
                        let rescued = extractWords(from: rescueResults, timeUpperBound: firstWordTime - 0.15).words
                        if !rescued.isEmpty {
                            words = rescued + words
                        }
                    }
                }
            }
        }

        let avgNoSpeech = noSpeechWeight > 0 ? (noSpeechSum / noSpeechWeight) : 0.0
        guard !words.isEmpty || avgNoSpeech >= 0.90 else { return nil }
        return TranscriptionSummary(
            words: words,
            detectedLanguage: dominantLang,
            avgNoSpeechProb: avgNoSpeech,
            durationSeconds: totalSec
        )
    }

    private static let transcribeLogger = Logger(subsystem: "com.personal.musicplayer.offline", category: "SpeechModel")

    struct TranscriptionSlice: Equatable, Sendable {
        let start: Int
        let end: Int
        /// Absolute seconds this slice is responsible for; overlapping edges are split at the midpoint
        /// so a word near a boundary is kept exactly once.
        let keepStart: Double
        let keepEnd: Double
    }

    /// 30s windows every 29s (1s overlap). Songs of 30s or less stay a single window.
    nonisolated static func transcriptionSlices(totalSamples: Int, sampleRate: Int) -> [TranscriptionSlice] {
        let window = 30 * sampleRate
        let stride = 29 * sampleRate
        guard totalSamples > window else {
            return [TranscriptionSlice(start: 0, end: max(0, totalSamples), keepStart: 0, keepEnd: .greatestFiniteMagnitude)]
        }
        var starts: [Int] = []
        var s = 0
        while s < totalSamples {
            starts.append(s)
            if s + window >= totalSamples { break }
            s += stride
        }
        let sr = Double(sampleRate)
        return starts.enumerated().map { index, start in
            let end = min(totalSamples, start + window)
            let keepStart = index == 0 ? 0 : (Double(start) / sr) + 0.5
            let keepEnd = index == starts.count - 1 ? .greatestFiniteMagnitude : (Double(starts[index + 1]) / sr) + 0.5
            return TranscriptionSlice(start: start, end: end, keepStart: keepStart, keepEnd: keepEnd)
        }
    }

    private nonisolated static func rms(_ samples: [Float], _ start: Int, _ end: Int) -> Float {
        guard end > start else { return 0 }
        var sum: Float = 0
        var i = start
        while i < end {
            sum += samples[i] * samples[i]
            i += 8
        }
        return (sum / Float(max(1, (end - start) / 8))).squareRoot()
    }

    private func ensureLoaded(allowDownload: Bool) async -> WhisperKit? {
        if let whisperKit { return whisperKit }
        if let existingTask = initTask {
            if !allowDownload && initTaskIsNetworkDownload {
                return nil
            }
            return await existingTask.value
        }
        if let lastFailureAt, Date().timeIntervalSince(lastFailureAt) < 120 {
            return nil
        }

        let cachedPath: String? = {
            guard let saved = UserDefaults.standard.string(forKey: Self.savedFolderDefaultsKey),
                  !saved.isEmpty,
                  FileManager.default.fileExists(atPath: saved) else {
                return nil
            }
            return saved
        }()

        if cachedPath == nil && !allowDownload {
            return nil
        }

        let task = Task<WhisperKit?, Never> {
            Self.relocateLegacyDocumentsHuggingFaceFolder()
            var loadedKit: WhisperKit?
            if let cachedPath {
                Self.publish(.preparing, fraction: 1)
                let cachedConfig = WhisperKitConfig(
                    downloadBase: Self.modelsBaseURL,
                    modelFolder: cachedPath,
                    tokenizerFolder: Self.modelsBaseURL,
                    computeOptions: Self.backgroundSafeComputeOptions,
                    verbose: false,
                    logLevel: .none,
                    prewarm: false,
                    load: true,
                    download: false
                )
                loadedKit = await Self.loadKitWithTimeout(config: cachedConfig, timeoutSeconds: 90.0)
                if loadedKit == nil {
                    UserDefaults.standard.removeObject(forKey: Self.savedFolderDefaultsKey)
                }
            }
            if loadedKit == nil, allowDownload {
                // Download first (no time cap, with progress for Settings), then load/compile under a time cap.
                // Previously download + compile shared one 45s cap, which could cancel the first-time download.
                for variant in [Self.primaryVariantName] + Self.fallbackVariantNames {
                    guard !Task.isCancelled else { break }
                    Self.publish(.downloading, fraction: 0)
                    var folder: URL?
                    // Background download first: all files at once, and it keeps going on the home screen.
                    folder = await SpeechModelBackgroundDownloader.shared.download(
                        variant: variant,
                        base: Self.modelsBaseURL,
                        progress: { fraction in Self.publish(.downloading, fraction: fraction) }
                    )
                    if folder == nil {
                        do {
                            folder = try await WhisperKit.download(
                                variant: variant,
                                downloadBase: Self.modelsBaseURL,
                                progressCallback: { progress in
                                    Self.publish(.downloading, fraction: progress.fractionCompleted)
                                }
                            )
                        } catch {
                            folder = nil
                        }
                    }
                    guard let folder else { continue }
                    Self.publish(.preparing, fraction: 1)
                    let downloadedConfig = WhisperKitConfig(
                        downloadBase: Self.modelsBaseURL,
                        modelFolder: folder.path,
                        tokenizerFolder: Self.modelsBaseURL,
                        computeOptions: Self.backgroundSafeComputeOptions,
                        verbose: false,
                        logLevel: .none,
                        prewarm: false,
                        load: true,
                        download: false
                    )
                    loadedKit = await Self.loadKitWithTimeout(config: downloadedConfig, timeoutSeconds: Self.downloadLoadTimeoutSeconds)
                    if loadedKit != nil { break }
                }
            }
            guard let kit = loadedKit else {
                if allowDownload {
                    Self.publish(.failed, detail: "Download didn't finish. Check your connection and try again.")
                } else {
                    Self.publish(.notDownloaded, fraction: 0)
                }
                return nil
            }
            Self.publish(.ready, fraction: 1)
            if let folderPath = kit.modelFolder?.path, !folderPath.isEmpty {
                UserDefaults.standard.set(folderPath, forKey: Self.savedFolderDefaultsKey)
            }
            return kit
        }

        initTask = task
        initTaskIsNetworkDownload = (cachedPath == nil && allowDownload)
        let loaded = await task.value
        initTask = nil
        initTaskIsNetworkDownload = false
        if let loaded {
            self.whisperKit = loaded
            self.lastFailureAt = nil
        } else {
            self.lastFailureAt = Date()
        }
        return loaded
    }

    private final class KitTimeoutGate: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var result: WhisperKit?
        private var continuation: CheckedContinuation<WhisperKit?, Never>?

        func wait(_ cont: CheckedContinuation<WhisperKit?, Never>) {
            lock.lock()
            if finished {
                let value = result
                result = nil
                lock.unlock()
                cont.resume(returning: value)
                return
            }
            continuation = cont
            lock.unlock()
        }

        func finish(_ kit: WhisperKit?) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let cont = continuation
            continuation = nil
            if cont == nil {
                result = kit
            }
            lock.unlock()
            cont?.resume(returning: kit)
        }
    }

    private static func loadKitWithTimeout(config: WhisperKitConfig, timeoutSeconds: Double) async -> WhisperKit? {
        let gate = KitTimeoutGate()
        let loadTask = Task {
            let kit = try? await WhisperKit(config)
            gate.finish(kit)
        }
        let timerTask = Task {
            let ns = UInt64(max(1.0, timeoutSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            loadTask.cancel()
            gate.finish(nil)
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<WhisperKit?, Never>) in
                gate.wait(cont)
            }
        } onCancel: {
            timerTask.cancel()
            loadTask.cancel()
            gate.finish(nil)
        }
    }

    /// Extracts 16 kHz PCM and applies stereo Mid-Side Wiener center-vocal enhancement + sub-120 Hz attenuation
    /// so drums, wide guitars, and synths disturb Whisper far less while keeping exact sample timestamps.
    private static func extract16kVocalEnhancedPCM(
        from url: URL,
        maxSeconds: Double
    ) async -> (samples: [Float], durationSeconds: Double)? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration).seconds,
              duration.isFinite, duration > 2 else {
            return nil
        }
        let targetSec = min(duration, maxSeconds)
        return await Task.detached(priority: .utility) {
            guard let reader = try? AVAssetReader(asset: asset),
                  let track = asset.tracks(withMediaType: .audio).first else {
                return nil
            }
            let sampleRate: Double = Double(WhisperKit.sampleRate)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { return nil }
            reader.add(output)
            guard reader.startReading() else { return nil }

            let maxFrames = Int(sampleRate * targetSec)
            var midSamples: [Float] = []
            var sideSamples: [Float] = []
            midSamples.reserveCapacity(min(maxFrames, Int(sampleRate * 300)))
            sideSamples.reserveCapacity(min(maxFrames, Int(sampleRate * 300)))

            var sumMidSq: Double = 0
            var sumSideSq: Double = 0
            while reader.status == .reading, midSamples.count < maxFrames {
                guard let sb = output.copyNextSampleBuffer(),
                      let bb = CMSampleBufferGetDataBuffer(sb) else {
                    break
                }
                var totalLen = 0
                var pointer: UnsafeMutablePointer<Int8>?
                if CMBlockBufferGetDataPointer(
                    bb,
                    atOffset: 0,
                    lengthAtOffsetOut: nil,
                    totalLengthOut: &totalLen,
                    dataPointerOut: &pointer
                ) == noErr, let ptr = pointer, totalLen >= 8 {
                    let frameCount = min(totalLen / (2 * MemoryLayout<Float>.size), maxFrames - midSamples.count)
                    ptr.withMemoryRebound(to: Float.self, capacity: frameCount * 2) { fPtr in
                        for idx in 0..<frameCount {
                            let l = fPtr[idx * 2]
                            let r = fPtr[idx * 2 + 1]
                            let m = 0.5 * (l + r)
                            let s = 0.5 * (l - r)
                            midSamples.append(m)
                            sideSamples.append(s)
                            sumMidSq += Double(m * m)
                            sumSideSq += Double(s * s)
                        }
                    }
                }
                CMSampleBufferInvalidate(sb)
            }
            guard !midSamples.isEmpty else { return nil }
            let actualDur = Double(midSamples.count) / sampleRate

            // If effectively mono or very small, return clean mid channel directly.
            let n = midSamples.count
            let fftSize = 1024
            let log2N = vDSP_Length(10)
            let hop = 256
            let hasStereoSide = sqrt(sumSideSq / Double(n)) > 0.05 * sqrt(sumMidSq / Double(n) + 1e-12)
            guard n >= fftSize, let setup = vDSP_create_fftsetup(log2N, FFTRadix(kFFTRadix2)) else {
                return (midSamples, actualDur)
            }
            defer { vDSP_destroy_fftsetup(setup) }

            var window = [Float](repeating: 0, count: fftSize)
            vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
            let halfN = fftSize / 2

            // Empirical calibration so FFT + IFFT round-trip is guaranteed unit-gain across Accelerate versions.
            var calReal = [Float](repeating: 0, count: halfN)
            var calImag = [Float](repeating: 0, count: halfN)
            calReal[16] = 1.0
            calReal.withUnsafeMutableBufferPointer { rp in
                calImag.withUnsafeMutableBufferPointer { ip in
                    var cs = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    vDSP_fft_zrip(setup, &cs, 1, log2N, FFTDirection(FFT_FORWARD))
                    vDSP_fft_zrip(setup, &cs, 1, log2N, FFTDirection(FFT_INVERSE))
                }
            }
            let roundTripScale: Float = abs(calReal[16]) > 1e-3 ? (1.0 / calReal[16]) : (1.0 / Float(2 * fftSize))

            var out = [Float](repeating: 0, count: n)
            var normW = [Float](repeating: 0, count: n)

            var wMid = [Float](repeating: 0, count: fftSize)
            var wSide = [Float](repeating: 0, count: fftSize)
            var realM = [Float](repeating: 0, count: halfN)
            var imagM = [Float](repeating: 0, count: halfN)
            var realS = [Float](repeating: 0, count: halfN)
            var imagS = [Float](repeating: 0, count: halfN)
            var recon = [Float](repeating: 0, count: fftSize)

            var pos = 0
            while pos + fftSize <= n {
                midSamples.withUnsafeBufferPointer { mPtr in
                    vDSP_vmul(mPtr.baseAddress! + pos, 1, window, 1, &wMid, 1, vDSP_Length(fftSize))
                }
                if hasStereoSide {
                    sideSamples.withUnsafeBufferPointer { sPtr in
                        vDSP_vmul(sPtr.baseAddress! + pos, 1, window, 1, &wSide, 1, vDSP_Length(fftSize))
                    }
                }

                realM.withUnsafeMutableBufferPointer { rMp in
                    imagM.withUnsafeMutableBufferPointer { iMp in
                        var sM = DSPSplitComplex(realp: rMp.baseAddress!, imagp: iMp.baseAddress!)
                        wMid.withUnsafeBufferPointer { wp in
                            wp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cp in
                                vDSP_ctoz(cp, 2, &sM, 1, vDSP_Length(halfN))
                            }
                        }
                        vDSP_fft_zrip(setup, &sM, 1, log2N, FFTDirection(FFT_FORWARD))

                        if hasStereoSide {
                            realS.withUnsafeMutableBufferPointer { rSp in
                                imagS.withUnsafeMutableBufferPointer { iSp in
                                    var sS = DSPSplitComplex(realp: rSp.baseAddress!, imagp: iSp.baseAddress!)
                                    wSide.withUnsafeBufferPointer { wsp in
                                        wsp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cp in
                                            vDSP_ctoz(cp, 2, &sS, 1, vDSP_Length(halfN))
                                        }
                                    }
                                    vDSP_fft_zrip(setup, &sS, 1, log2N, FFTDirection(FFT_FORWARD))

                                    rMp[0] = 0; iMp[0] = 0
                                    for b in 1..<halfN {
                                        let pm = rMp[b] * rMp[b] + iMp[b] * iMp[b]
                                        let ps = rSp[b] * rSp[b] + iSp[b] * iSp[b]
                                        var g = (pm - 0.72 * ps) / (pm + 1e-6)
                                        g = max(0.16, min(1.0, g))
                                        if b < 8 { g *= 0.25 } // attenuate < 125 Hz sub-bass/kick
                                        rMp[b] *= g
                                        iMp[b] *= g
                                    }
                                }
                            }
                        } else {
                            rMp[0] = 0; iMp[0] = 0
                            for b in 1..<8 {
                                rMp[b] *= 0.25
                                iMp[b] *= 0.25
                            }
                        }

                        vDSP_fft_zrip(setup, &sM, 1, log2N, FFTDirection(FFT_INVERSE))
                        recon.withUnsafeMutableBufferPointer { recPtr in
                            recPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cp in
                                vDSP_ztoc(&sM, 1, cp, 2, vDSP_Length(halfN))
                            }
                        }
                    }
                }

                for k in 0..<fftSize {
                    let w = window[k]
                    out[pos + k] += recon[k] * roundTripScale * w
                    normW[pos + k] += w * w
                }
                pos += hop
            }

            for i in 0..<n {
                if normW[i] > 1e-5 {
                    out[i] = max(-1.0, min(1.0, out[i] / normW[i]))
                } else {
                    out[i] = midSamples[i]
                }
            }
            return (out, actualDur)
        }.value
    }
}
