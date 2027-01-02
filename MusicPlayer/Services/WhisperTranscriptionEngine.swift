import Accelerate
import AVFoundation
import CoreML
import Foundation
import Observation
import UIKit
import os
import WhisperKit

/// Scoped opt-in flag allowing CoreML/Whisper/ForcedAligner execution while the app is `.background`
/// ONLY during an active charging `BGProcessingTask` (never during normal lock-screen/Siri playback).
enum BGProcessingMLAllowance {
    private static let lock = NSLock()
    private static var _active = false
    static var isActive: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _active }
        set { lock.lock(); _active = newValue; lock.unlock() }
    }
}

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

    /// The vocal separation model, which downloads alongside the speech model and is shown under it.
    var separatorPhase: Phase = .notDownloaded
    /// 0...1 download progress while `separatorPhase == .downloading`.
    var separatorFraction: Double = 0
    /// The word timing model (lines lyrics up with the singing), downloaded with the other two.
    var alignerPhase: Phase = .notDownloaded
    /// 0...1 download progress while `alignerPhase == .downloading`.
    var alignerFraction: Double = 0
    /// The model works on a slower chip and the Neural Engine setup is running in the background.
    var upgradeInProgress = false
    /// When setting up started, so the log can say how long it took and Settings can show progress.
    var preparingStartedAt: Date?

    /// How long a full first-time setup is expected to take: the last one measured on this phone (kept in the
    /// keychain so it survives reinstalling), or 7 minutes before there's a measurement.
    var expectedSetupSeconds: Double {
        KeychainStore.data(Self.setupTimeKey).flatMap { Double(String(decoding: $0, as: UTF8.self)) } ?? 420
    }

    private static let setupTimeKey = "speechSetupSeconds"

    /// Only full setups count (quick reloads of an already set-up model take seconds and would skew the estimate).
    static func rememberSetupTime(_ seconds: Double) {
        guard seconds >= 60 else { return }
        KeychainStore.set(Data(String(Int(seconds)).utf8), for: setupTimeKey)
    }

    /// Progress estimate for a setup that started at `started`: grows with elapsed time against the expected
    /// duration, but never claims to be done (iOS doesn't report real progress for this step).
    nonisolated static func setupProgress(elapsed: Double, expected: Double) -> Double {
        guard expected > 0, elapsed > 0 else { return 0 }
        let linear = elapsed / expected
        if linear <= 0.9 { return linear }
        // Past 90%, slow down and approach 99% so the bar keeps moving if it runs long.
        return min(0.99, 0.9 + 0.09 * (1 - exp(-(linear - 0.9) * 3)))
    }

    private init() {}

    var isBusy: Bool {
        phase == .downloading || phase == .preparing || separatorPhase == .downloading || separatorPhase == .preparing
            || alignerPhase == .downloading || alignerPhase == .preparing || upgradeInProgress
    }

    /// Both models are loaded and lyrics listening runs at full accuracy.
    var allReady: Bool { phase == .ready && separatorPhase == .ready && alignerPhase == .ready }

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
    static let stockVariantName = "openai_whisper-large-v3-v20240930_turbo_632MB"
    /// The model to use: the user's own trained one once the catalog names it, otherwise the stock one.
    nonisolated static var primaryVariantName: String { ModelCatalog.current?.lyrics?.variant ?? stockVariantName }
    /// Saved onto finalized lyrics so shipping a newer Whisper model triggers a one-time re-check on low-confidence tracks.
    /// Stays on the old name until the new model is on the phone, so lyrics are never tagged with a model that didn't run.
    nonisolated static var currentModelVersion: String { primaryModelOnPhone ? primaryVariantName : stockVariantName }
    static let fallbackVariantNames = ["openai_whisper-small", "openai_whisper-base"]
    private static let savedFolderDefaultsKey = "musejrm.whisper.modelFolder.v3"
    private static let verifiedReadyVersionKey = "musejrm.whisper.verifiedReadyVersion.v1"
    private static let excludedBackupLock = OSAllocatedUnfairLock(initialState: false)
    /// Time cap for loading/compiling the model on device (the download itself is not capped). The first setup of
    /// the large model on the Neural Engine can take several minutes.
    static let downloadLoadTimeoutSeconds: Double = 900

    nonisolated static var verifiedReadyVersion: String? {
        UserDefaults.standard.string(forKey: verifiedReadyVersionKey)
    }

    private var whisperKit: WhisperKit?
    private var initTask: Task<WhisperKit?, Never>?
    private var initTaskIsNetworkDownload = false
    private var lastFailureAt: Date?
    private var activeTranscriptions = 0
    private var hasVerifiedReady = false
    private var idleUnloadTask: Task<Void, Never>?
    private var memoryWarningObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?

    private var cachedFolderPath: String? {
        guard let saved = UserDefaults.standard.string(forKey: Self.savedFolderDefaultsKey),
              !saved.isEmpty,
              FileManager.default.fileExists(atPath: saved) else {
            return nil
        }
        return saved
    }

    private var isVerifiedReadyOnDisk: Bool {
        guard let folder = cachedFolderPath else { return false }
        let variantName = URL(fileURLWithPath: folder).lastPathComponent
        return Self.verifiedReadyVersion == variantName || Self.neuralAlreadySetUp(folder: folder)
    }

    var isModelReadyInMemory: Bool {
        whisperKit != nil || ((hasVerifiedReady || isVerifiedReadyOnDisk) && isModelCachedLocally)
    }

    /// The big model's largest file is on the phone (from a download or a restored copy).
    nonisolated static var primaryModelOnPhone: Bool {
        let folder = SpeechModelBackgroundDownloader.variantFolder(base: modelsBaseURL, variant: primaryVariantName)
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent("AudioEncoder.mlmodelc/weights/weight.bin").path)
    }

    nonisolated private static var modelsBaseURL: URL {
        var dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhisperModels", isDirectory: true)
        let existed = FileManager.default.fileExists(atPath: dir.path)
        if !existed {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let needsExclusion = !existed || excludedBackupLock.withLock { marked -> Bool in
            if marked { return false }
            marked = true
            return true
        }
        if needsExclusion {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
        }
        return dir
    }

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { _ in
            Task { await WhisperTranscriptionEngine.shared.handleMemoryWarning() }
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { _ in
            guard !BGProcessingMLAllowance.isActive else { return }
            Task { await WhisperTranscriptionEngine.shared.releaseModelIfIdleKeepingStatus() }
        }
    }

    private func handleMemoryWarning() {
        recentTranscripts.removeAll()
        if activeTranscriptions == 0 && initTask == nil && !upgrading && whisperKit != nil {
            idleUnloadTask?.cancel()
            idleUnloadTask = nil
            whisperKit = nil
            Self.publish(hasVerifiedReady ? .ready : .downloaded, fraction: 1)
            Self.transcribeLogger.notice("MJRM speechModel released on memory warning")
            DebugLogBuffer.shared.append("MJRM speechModel released on memory warning")
        }
    }

    func releaseModelIfIdleKeepingStatus() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        guard activeTranscriptions == 0, initTask == nil, !upgrading, whisperKit != nil else { return }
        whisperKit = nil
        if hasVerifiedReady {
            Self.publish(.ready, fraction: 1)
        }
        Self.transcribeLogger.notice("MJRM speechModel idle-unloaded to free memory")
        DebugLogBuffer.shared.append("MJRM speechModel idle-unloaded to free memory")
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = Task {
            let isBackground = await MainActor.run { UIApplication.shared.applicationState == .background }
            if isBackground && !BGProcessingMLAllowance.isActive {
                releaseModelIfIdleKeepingStatus()
                return
            }
            let delaySeconds: UInt64 = BGProcessingMLAllowance.isActive ? 45 : 180
            try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            releaseModelIfIdleKeepingStatus()
        }
    }

    /// User-initiated download from Settings: clears the retry cooldown and downloads (with progress) + loads the model.
    @discardableResult
    func downloadNow() async -> Bool {
        lastFailureAt = nil
        await ModelKeeper.shared.skipRestore()
        await ModelCatalog.refresh()
        // All models download at the same time.
        let alignerAlreadyReady = ForcedAligner.isWantedReadyOnDisk
        async let separator = VocalSeparator.shared.loadedModel()
        async let alignerFiles: Void = {
            if !alignerAlreadyReady {
                await ForcedAligner.shared.downloadOnly()
            }
        }()
        let loaded = await ensureLoaded(allowDownload: true) != nil
        _ = await separator
        await alignerFiles
        // Set up one big model at a time: two Neural Engine setups together can run out of memory.
        if ForcedAligner.isWantedReadyOnDisk {
            await ForcedAligner.shared.refreshStatus()
        } else if await AnalysisGate.shared.acquire(path: "__download_aligner__") {
            if !Self.canCoResideWhisperAndAligner() {
                releaseModelIfIdleKeepingStatus()
            }
            _ = await ForcedAligner.shared.loadedModel()
            await ForcedAligner.shared.releaseModelKeepingReadyStatus()
            await AnalysisGate.shared.release()
        }
        return loaded
    }

    /// True when the user's own model is the one that would transcribe right now.
    func isOwnModelLoaded() async -> Bool {
        guard let own = ModelCatalog.current?.lyrics?.variant, let kit = await ensureLoaded(allowDownload: false) else { return false }
        return kit.modelFolder?.lastPathComponent == own
    }

    /// After the key for the user's own models was entered: fetches them and switches over. Returns false when the
    /// key doesn't open the repository.
    func useOwnModels() async -> Bool {
        guard await ModelCatalog.refresh() else { return false }
        await ForcedAligner.shared.releaseModelKeepingReadyStatus()
        Task {
            await self.downloadNow()
            await self.upgradeIfNeeded()
        }
        return true
    }

    /// Re-publishes the current state for the Settings screen without starting any download.
    func refreshStatus() {
        let verifiedOnDisk = isVerifiedReadyOnDisk
        if whisperKit != nil || ((hasVerifiedReady || verifiedOnDisk) && isModelCachedLocally) {
            if verifiedOnDisk { hasVerifiedReady = true }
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
            if phase == .preparing, oldPhase != .preparing { status.preparingStartedAt = Date() }
            var took = ""
            if phase != .preparing, oldPhase == .preparing, let started = status.preparingStartedAt {
                let seconds = Date().timeIntervalSince(started)
                took = String(format: " setupSeconds=%.0f", seconds)
                status.preparingStartedAt = nil
                if phase == .ready { SpeechModelStatus.rememberSetupTime(seconds) }
            }
            if phase != oldPhase || Int(status.fraction * 10) != oldBucket {
                let line = "MJRM speechModel=\(String(describing: phase)) progress=\(Int((status.fraction * 100).rounded()))%\(took) \(detail ?? "")"
                SpeechModelStatus.logger.notice("\(line, privacy: .public)")
                DebugLogBuffer.shared.append(line)
            }
        }
    }

    /// Warms up or downloads the local Whisper CoreML model silently in background after app launch.
    func warmUpInBackground() async {
        // Lyric timing turned off in Settings: the models aren't loaded (memory, heat, and downloads go faster).
        guard AppSettings.isLyricAnalysisEnabled else { return }
        await SongIdentificationService.waitUntilImportsFinish()
        guard !Task.isCancelled else { return }
        Self.relocateLegacyDocumentsHuggingFaceFolder()
        // A copy saved outside the app (Settings › Keep Models) is copied back in first, so nothing is downloaded. If
        // it can't be reached on its own, wait for the user to point at it rather than download again.
        if whisperKit == nil, await ModelKeeper.shared.prepareAtLaunch(modelOnPhone: Self.primaryModelOnPhone) {
            Self.publish(.notDownloaded, fraction: 0)
            return
        }
        await ModelCatalog.refresh()
        // The vocal separation model (about 33 MB) downloads alongside the speech model, so both are ready together.
        async let separator = VocalSeparator.shared.loadedModel()
        // The word timing model (about 630 MB) downloads at the same time too, and is set up once the speech model
        // is ready: two Neural Engine setups together can run out of memory.
        let alignerAlreadyReady = ForcedAligner.isWantedReadyOnDisk
        async let alignerFiles: Void = {
            if !alignerAlreadyReady {
                await ForcedAligner.shared.downloadOnly()
            }
        }()
        _ = await ensureLoaded(allowDownload: true)
        _ = await separator
        await alignerFiles
        if ForcedAligner.isWantedReadyOnDisk {
            // Already compiled & verified on disk: skip loading 631 MB into RAM only to immediately unload it.
            await ForcedAligner.shared.refreshStatus()
        } else if await AnalysisGate.shared.acquire(path: "__warmup_aligner__") {
            if !Self.canCoResideWhisperAndAligner() {
                releaseModelIfIdleKeepingStatus()
            }
            _ = await ForcedAligner.shared.loadedModel()
            // Release ForcedAligner's 631 MB RAM footprint once compiled & verified; alignWithFit reloads it in <0.3s on demand.
            await ForcedAligner.shared.releaseModelKeepingReadyStatus()
            await AnalysisGate.shared.release()
        }
        // Keep the saved copy up to date with what's now on the phone.
        await ModelKeeper.shared.refreshSavedCopy()
        // If the model ended up on a slower chip (or a stand-in loaded), keep working toward the Neural Engine.
        await upgradeIfNeeded()
    }

    /// Moves any legacy `Documents/huggingface` cache created by older WhisperKit defaults out of user Documents
    /// into `Application Support/WhisperModels` so users never see an internal cache folder in Files.
    nonisolated static func relocateLegacyDocumentsHuggingFaceFolder() {
        let fm = FileManager.default
        guard let docsURL = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let legacyHF = docsURL.appendingPathComponent("huggingface", isDirectory: true)
        guard fm.fileExists(atPath: legacyHF.path) else { return }

        let modelsBase = Self.modelsBaseURL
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
        hintHeader: String? = nil,
        hintLines: [LyricHint.Line] = [],
        onProgress: (@Sendable (Int, Int, Double) -> Void)? = nil
    ) async -> TranscriptionSummary? {
        // The same song is often listened to twice in a row (identifying it, then checking lyric timing while it
        // plays). Reuse the recent result instead of running separation and the speech model again.
        // Listening again with downloaded lines as hints is a different listen, so it isn't answered from the first one.
        // A model check always listens again.
        let cacheKey = ModelCheck.isRecording(fileURL) ? nil
            : Self.transcriptCacheKey(for: fileURL).map { hintLines.isEmpty ? $0 : $0 + "|hinted" }
        // Reusable when it already covered the whole song, or at least as much as is asked for now.
        if let cacheKey, let cached = recentTranscripts[cacheKey],
           cached.wholeSong || cached.coveredSeconds >= maxSeconds - 0.5 {
            return Self.trimmed(cached.summary, to: maxSeconds)
        }
        // Several steps ask for the same song at about the same time (identifying it, choosing lyrics, timing
        // words). One already listening to enough of it is shared instead of starting the speech model again.
        // Ref-counting ensures that if every waiting caller cancels (e.g. user skipped), the underlying job cancels too.
        if let cacheKey, var running = inFlightTranscripts[cacheKey], running.seconds >= maxSeconds - 0.5 {
            running.refCount += 1
            inFlightTranscripts[cacheKey] = running
            let summary = await withTaskCancellationHandler {
                await running.task.value
            } onCancel: {
                Task { await WhisperTranscriptionEngine.shared.releaseInFlight(cacheKey: cacheKey) }
            }
            if !Task.isCancelled {
                releaseInFlight(cacheKey: cacheKey, cancelIfZero: false)
            }
            guard !Task.isCancelled, let summary else { return nil }
            return Self.trimmed(summary, to: maxSeconds)
        }
        // Listen to the whole song once (when it isn't very long), even if only the start was asked for: the rest
        // is asked for moments later anyway, and listening once is much faster than listening two or three times.
        var runSeconds = maxSeconds
        let duration = await VocalSeparator.songSeconds(of: fileURL)
        if duration > maxSeconds, duration <= VocalSeparator.maxSeparatedSeconds {
            runSeconds = duration + 1
        }
        let task = Task {
            await self.transcribeUncached(
                fileURL: fileURL,
                maxSeconds: runSeconds,
                allowDownload: allowDownload,
                languageHint: languageHint,
                hintHeader: hintHeader,
                hintLines: hintLines,
                onProgress: onProgress
            )
        }
        if let cacheKey { inFlightTranscripts[cacheKey] = (runSeconds, task, 1) }
        let fresh = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            if let cacheKey {
                Task { await WhisperTranscriptionEngine.shared.releaseInFlight(cacheKey: cacheKey) }
            } else {
                task.cancel()
            }
        }
        if let cacheKey {
            if !Task.isCancelled {
                releaseInFlight(cacheKey: cacheKey, cancelIfZero: false)
            }
            if let fresh {
                if recentTranscripts.count >= 6, let oldest = recentTranscripts.min(by: { $0.value.storedAt < $1.value.storedAt })?.key {
                    recentTranscripts[oldest] = nil
                }
                let wholeSong = fresh.durationSeconds < runSeconds - 0.5
                recentTranscripts[cacheKey] = (fresh, fresh.durationSeconds, wholeSong, Date())
            }
        }
        return fresh.map { Self.trimmed($0, to: maxSeconds) }
    }

    private func releaseInFlight(cacheKey: String, cancelIfZero: Bool = true) {
        guard var running = inFlightTranscripts[cacheKey] else { return }
        running.refCount -= 1
        if running.refCount <= 0 {
            inFlightTranscripts[cacheKey] = nil
            if cancelIfZero { running.task.cancel() }
        } else {
            inFlightTranscripts[cacheKey] = running
        }
    }

    private var inFlightTranscripts: [String: (seconds: Double, task: Task<TranscriptionSummary?, Never>, refCount: Int)] = [:]

    /// Only the words in the first `maxSeconds`.
    static func trimmed(_ summary: TranscriptionSummary, to maxSeconds: Double) -> TranscriptionSummary {
        guard summary.durationSeconds > maxSeconds + 0.5 else { return summary }
        return TranscriptionSummary(
            words: summary.words.filter { $0.startTime < maxSeconds },
            detectedLanguage: summary.detectedLanguage,
            avgNoSpeechProb: summary.avgNoSpeechProb,
            durationSeconds: maxSeconds
        )
    }

    private var recentTranscripts: [String: (summary: TranscriptionSummary, coveredSeconds: Double, wholeSong: Bool, storedAt: Date)] = [:]

    /// True when this song was listened to recently, so asking again costs nothing.
    func hasRecentTranscript(for fileURL: URL) -> Bool {
        guard let key = Self.transcriptCacheKey(for: fileURL) else { return false }
        return recentTranscripts[key] != nil || inFlightTranscripts[key] != nil
    }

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
        hintHeader: String?,
        hintLines: [LyricHint.Line],
        onProgress: (@Sendable (Int, Int, Double) -> Void)?
    ) async -> TranscriptionSummary? {
        // One song is listened to at a time, the playing song first: skipping through several songs used to listen
        // to all of them at once, and the song left playing waited minutes behind the skipped ones.
        // Ensure model is loaded before grabbing the gate so a long initial download/compile never starves other jobs.
        guard !Task.isCancelled, let kit = await ensureLoaded(allowDownload: allowDownload) else {
            return nil
        }
        let acquired = await AnalysisGate.shared.acquire(path: fileURL.path)
        guard acquired, !Task.isCancelled else {
            if acquired { await AnalysisGate.shared.release() }
            return nil
        }
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        activeTranscriptions += 1
        defer {
            activeTranscriptions = max(0, activeTranscriptions - 1)
            if activeTranscriptions == 0 {
                scheduleIdleUnload()
            }
            Task { await AnalysisGate.shared.release() }
        }
        // Free idle aligner weights unless there is ample available memory (>= 1.4 GB) and we are not in a BG task.
        let keepAlignerInRAM = Self.canCoResideWhisperAndAligner()
        if !keepAlignerInRAM {
            await ForcedAligner.shared.releaseModelKeepingReadyStatus()
        }
        guard let prepared = await SongAudioListener.prepareReadableAudioFile(for: fileURL) else {
            return nil
        }
        defer {
            if let cleanup = prepared.cleanupURL {
                try? FileManager.default.removeItem(at: cleanup)
            }
        }

        // Listen to the singing alone when the vocal separation model is available; otherwise the full mix with
        // the existing voice-band enhancement, exactly as before.
        let pcm: (samples: [Float], durationSeconds: Double)
        let usedSeparatedVocals: Bool
        if let vocals = await VocalSeparator.shared.vocals16k(from: prepared.url, maxSeconds: maxSeconds, cacheKeyURL: fileURL),
           vocals.count > WhisperKit.sampleRate * 2 {
            pcm = (vocals, Double(vocals.count) / Double(WhisperKit.sampleRate))
            usedSeparatedVocals = true
        } else {
            guard !Task.isCancelled,
                  let mixed = await Self.extract16kVocalEnhancedPCM(from: prepared.url, maxSeconds: maxSeconds),
                  !mixed.samples.isEmpty else {
                return nil
            }
            pcm = mixed
            usedSeparatedVocals = false
        }
        guard !Task.isCancelled else { return nil }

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
        // Hints only go to a model that was trained with them; any other model gets worse.
        let isOwnModel = kit.modelFolder?.lastPathComponent == ModelCatalog.current?.lyrics?.variant
        if isOwnModel, let tokenizer = kit.tokenizer {
            options.suppressTokens = Self.suppressedTokens(modelFolder: kit.modelFolder, tokenizer: tokenizer)
        }
        let hintHeader = (isOwnModel && ModelCatalog.current?.lyrics?.hints == true) ? hintHeader : nil
        func hintTokens(previous: [String]) -> [Int]? {
            guard let hintHeader, let tokenizer = kit.tokenizer else { return nil }
            let tokens = tokenizer.encode(text: LyricHint.text(header: hintHeader, previous: previous))
                .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
            return tokens.isEmpty ? nil : LyricHint.trimmed(tokens)
        }
        // The first window has no lines before it.
        options.promptTokens = hintTokens(previous: [])

        onProgress?(1, totalChunks, totalSec)
        // Parallel listening: split the song into overlapping 30s slices (every part of the song is kept, nothing
        // is skipped for being instrumental) and decode up to 4 slices at once on the Neural Engine.
        let transcribeStarted = Date()
        let sampleRate = WhisperKit.sampleRate
        let slices = Self.transcriptionSlices(totalSamples: pcm.samples.count, sampleRate: sampleRate)
        var sliceResultSets: [(results: [TranscriptionResult], offset: Double, keep: Range<Double>)] = []
        var lockedLanguage: String?
        var checkedWindows: [ModelCheck.Window] = []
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
            // Scale parallel slice workers: 1 in BG task / background (prevent Jetsam OOM),
            // 3 on 8 GB+ foreground devices with nominal thermals & ample available memory, 2 otherwise.
            let isBackground = await MainActor.run { UIApplication.shared.applicationState == .background }
            if BGProcessingMLAllowance.isActive || isBackground {
                sliceOptions.concurrentWorkerCount = 1
            } else if ProcessInfo.processInfo.thermalState == .nominal,
                      ProcessInfo.processInfo.physicalMemory >= UInt64(8) * 1024 * 1024 * 1024,
                      Self.canCoResideWhisperAndAligner() {
                sliceOptions.concurrentWorkerCount = 3
            } else {
                sliceOptions.concurrentWorkerCount = 2
            }
            func store(_ results: [TranscriptionResult], slice: TranscriptionSlice, hint: [Int]?) {
                checkedWindows.append(ModelCheck.Window(
                    start: Double(slice.start) / Double(sampleRate), end: Double(slice.end) / Double(sampleRate),
                    hintTokens: hint ?? [], text: results.map(\.text).joined(separator: " ")
                ))
                sliceResultSets.append((results, Double(slice.start) / Double(sampleRate), slice.keepStart..<slice.keepEnd))
            }
            if hintHeader != nil, hintLines.isEmpty {
                // No downloaded lines: each window is hinted with the last lines heard in the one before it, so the
                // windows have to run in order.
                var previous: [String] = []
                for (index, slice) in slices.enumerated() {
                    guard !Task.isCancelled else { break }
                    // Skip pure-silence separated vocal slices (instrumental intros/breaks/outros) in 0ms.
                    if usedSeparatedVocals && Self.rms(pcm.samples, slice.start, slice.end) < 0.004 {
                        onProgress?(min(totalChunks, index + 1), totalChunks, totalSec)
                        continue
                    }
                    var windowOptions = sliceOptions
                    windowOptions.promptTokens = hintTokens(previous: previous)
                    previous = []
                    // A part that fails is tried once more, or that half minute would have no words.
                    var heardResults: [TranscriptionResult]?
                    for _ in 0..<2 where heardResults == nil {
                        heardResults = try? await kit.transcribe(
                            audioArray: Array(pcm.samples[slice.start..<slice.end]),
                            decodeOptions: windowOptions,
                            callback: { _ in !Task.isCancelled }
                        )
                    }
                    if let results = heardResults {
                        store(results, slice: slice, hint: windowOptions.promptTokens)
                        previous = Self.hintableLines(from: results)
                    }
                    onProgress?(min(totalChunks, index + 1), totalChunks, totalSec)
                }
            } else {
                let activeSlices: [TranscriptionSlice] = usedSeparatedVocals
                    ? slices.filter { Self.rms(pcm.samples, $0.start, $0.end) >= 0.004 }
                    : slices
                let effectiveSlices = activeSlices.isEmpty ? slices : activeSlices
                var arrays = effectiveSlices.map { Array(pcm.samples[$0.start..<$0.end]) }
                let windowOptions: [DecodingOptions?] = effectiveSlices.map { slice in
                    var own = sliceOptions
                    own.promptTokens = hintTokens(
                        previous: LyricHint.previousLines(hintLines, before: Double(slice.start) / Double(sampleRate))
                    )
                    return own
                }
                let outcomes = await kit.transcribeWithOptions(
                    audioArrays: arrays,
                    decodeOptionsArray: windowOptions,
                    callback: { progress in
                        let step = max(1, min(totalChunks, progress.windowId + 1))
                        onProgress?(step, totalChunks, totalSec)
                        return !Task.isCancelled
                    }
                )
                arrays.removeAll(keepingCapacity: false)
                for (index, outcome) in outcomes.enumerated() where index < effectiveSlices.count {
                    guard !Task.isCancelled else { break }
                    var heardResults: [TranscriptionResult]?
                    if case .success(let results) = outcome {
                        heardResults = results
                    } else {
                        // A part that fails is tried once more, or that half minute would have no words.
                        heardResults = try? await kit.transcribe(
                            audioArray: Array(pcm.samples[effectiveSlices[index].start..<effectiveSlices[index].end]),
                            decodeOptions: windowOptions[index] ?? sliceOptions,
                            callback: { _ in !Task.isCancelled }
                        )
                    }
                    if let heardResults { store(heardResults, slice: effectiveSlices[index], hint: windowOptions[index]?.promptTokens) }
                }
            }
            guard !sliceResultSets.isEmpty else { return nil }
            if sliceResultSets.count < slices.count {
                DebugLogBuffer.shared.append("MJRM transcribe missed \(slices.count - sliceResultSets.count) of \(slices.count) parts")
            }
        }
        let elapsed = Date().timeIntervalSince(transcribeStarted)
        if ModelCheck.isRecording(fileURL) {
            ModelCheck.record(samples: pcm.samples, windows: checkedWindows, seconds: elapsed)
        }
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
                    var rescueOpts = DecodingOptions(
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
                    rescueOpts.promptTokens = hintTokens(previous: [])
                    rescueOpts.suppressTokens = options.suppressTokens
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
        // No words is an answer too. Nil only means the model didn't listen; it used to be returned here as well, and
        // the backup then made up words for songs the model had found nothing in.
        return TranscriptionSummary(
            words: words,
            detectedLanguage: dominantLang,
            avgNoSpeechProb: avgNoSpeech,
            durationSeconds: totalSec
        )
    }

    /// The last lines of a window worth passing on. Repetition loops and near-silence aren't, or one bad window
    /// would spoil every window after it.
    nonisolated static func hintableLines(from results: [TranscriptionResult]) -> [String] {
        results.flatMap(\.segments)
            .filter { $0.noSpeechProb < 0.8 && $0.compressionRatio < 2.4 }
            .map {
                $0.text.replacingOccurrences(of: #"<\|[^>]+\|>"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
            .suffix(LyricHint.lineCount)
    }

    /// The tokens the model's own settings block, minus parentheses, which it was trained to use for ad-libs.
    private static func suppressedTokens(modelFolder: URL?, tokenizer: WhisperTokenizer) -> [Int] {
        guard let url = modelFolder?.appendingPathComponent("generation_config.json"),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let blocked = json["suppress_tokens"] as? [Int] else { return [] }
        let parentheses = ["(", ")", " (", " )", "((", "))", " ((", "),", ")."].compactMap { text -> Int? in
            let ids = tokenizer.encode(text: text).filter { $0 < tokenizer.specialTokens.specialTokenBegin }
            return ids.count == 1 ? ids[0] : nil
        }
        return blocked.filter { !parentheses.contains($0) }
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

    private func ensureLoaded(allowDownload requestedDownload: Bool) async -> WhisperKit? {
        // Never load or initialize heavy WhisperKit CoreML/Metal models while backgrounded
        // (e.g. Siri or lock-screen Discover Queue playback): iOS enforces strict background
        // Jetsam memory limits and kills background apps that spike RAM or touch GPU.
        let isBackground = await MainActor.run { UIApplication.shared.applicationState == .background }
        if isBackground && !BGProcessingMLAllowance.isActive {
            return nil
        }
        if let whisperKit { return whisperKit }
        // While a saved copy is waiting to be restored, nothing downloads on its own.
        let waiting = await ModelKeeper.shared.waitingForRestore
        let allowDownload = requestedDownload && !waiting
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

        let alreadyVerifiedInMem = hasVerifiedReady
        let task = Task<WhisperKit?, Never> {
            Self.relocateLegacyDocumentsHuggingFaceFolder()
            var loaded: (kit: WhisperKit, tier: ChipTier)?
            let cachedIsPrimary = cachedPath.map { URL(fileURLWithPath: $0).lastPathComponent == Self.primaryVariantName } ?? false

            // 1. The big model, already on the phone: load it, trying each chip in turn so it always loads.
            if let cachedPath, cachedIsPrimary {
                let alreadyVerified = alreadyVerifiedInMem
                    || Self.verifiedReadyVersion == Self.primaryVariantName
                    || Self.neuralAlreadySetUp(folder: cachedPath)
                if !alreadyVerified {
                    Self.publish(.preparing, fraction: 1)
                }
                loaded = await Self.loadOnBestChip(folder: cachedPath)
            }
            // 2. Not on the phone yet: download it (files already there are kept), then load it the same way.
            if loaded == nil, allowDownload, !cachedIsPrimary, let folder = await Self.downloadVariant(Self.primaryVariantName) {
                let alreadyVerified = Self.verifiedReadyVersion == Self.primaryVariantName
                    || Self.neuralAlreadySetUp(folder: folder.path)
                if !alreadyVerified {
                    Self.publish(.preparing, fraction: 1)
                }
                loaded = await Self.loadOnBestChip(folder: folder.path)
            }
            // 3. Only when the big model couldn't even be downloaded (no connection): use a smaller model already
            //    on the phone, or download one, as a stand-in. The big model is tried again on the next launch.
            if loaded == nil, let cachedPath, !cachedIsPrimary {
                let cachedVariant = URL(fileURLWithPath: cachedPath).lastPathComponent
                let alreadyVerified = alreadyVerifiedInMem
                    || Self.verifiedReadyVersion == cachedVariant
                    || Self.neuralAlreadySetUp(folder: cachedPath)
                if !alreadyVerified {
                    Self.publish(.preparing, fraction: 1)
                }
                if let kit = await Self.loadKitWithTimeout(config: Self.config(folder: cachedPath, compute: ChipTier.neuralEngine.options), timeoutSeconds: 120) {
                    loaded = (kit, .neuralEngine)
                }
            }
            if loaded == nil, allowDownload {
                for variant in Self.fallbackVariantNames {
                    guard !Task.isCancelled else { break }
                    guard let folder = await Self.downloadVariant(variant) else { continue }
                    let alreadyVerified = Self.verifiedReadyVersion == variant
                        || Self.neuralAlreadySetUp(folder: folder.path)
                    if !alreadyVerified {
                        Self.publish(.preparing, fraction: 1)
                    }
                    if let kit = await Self.loadKitWithTimeout(config: Self.config(folder: folder.path, compute: ChipTier.neuralEngine.options), timeoutSeconds: Self.downloadLoadTimeoutSeconds) {
                        loaded = (kit, .neuralEngine)
                        break
                    }
                }
            }
            guard let loaded else {
                if allowDownload {
                    Self.publish(.failed, detail: "Download didn't finish. Check your connection and try again.")
                } else {
                    Self.publish(.notDownloaded, fraction: 0)
                }
                return nil
            }
            let variantName = loaded.kit.modelFolder?.lastPathComponent ?? "-"
            if variantName != "-" {
                UserDefaults.standard.set(variantName, forKey: Self.verifiedReadyVersionKey)
            }
            Self.publish(.ready, fraction: 1, detail: "model=\(variantName) chip=\(loaded.tier.name)")
            if let folderPath = loaded.kit.modelFolder?.path, !folderPath.isEmpty {
                UserDefaults.standard.set(folderPath, forKey: Self.savedFolderDefaultsKey)
            }
            self.loadedTier = loaded.tier
            return loaded.kit
        }

        initTask = task
        initTaskIsNetworkDownload = (cachedPath == nil && allowDownload)
        let loaded = await task.value
        initTask = nil
        initTaskIsNetworkDownload = false
        if let loaded {
            self.whisperKit = loaded
            self.hasVerifiedReady = true
            if loadedTier == .neuralEngine { Self.removeReplacedModels(keeping: loaded.modelFolder) }
            self.lastFailureAt = nil
            if self.activeTranscriptions == 0 {
                self.scheduleIdleUnload()
            }
            if loadedTier != .neuralEngine || loaded.modelFolder?.lastPathComponent != Self.primaryVariantName {
                // Lyrics already work; start the Neural Engine setup (or the big model) now, quietly.
                Task { await self.upgradeIfNeeded() }
            }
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

    /// Which chip the speech model runs on. The Neural Engine is fastest and works on the home screen; the graphics
    /// chip sets up in about a minute but only works while the app is open; the processor always works, just slower.
    enum ChipTier: Int, Sendable {
        case neuralEngine = 0
        case graphics = 1
        case processor = 2

        var name: String {
            switch self {
            case .neuralEngine: return "neural"
            case .graphics: return "graphics"
            case .processor: return "cpu"
            }
        }

        var options: ModelComputeOptions {
            switch self {
            case .neuralEngine:
                return ModelComputeOptions(melCompute: .cpuAndNeuralEngine, audioEncoderCompute: .cpuAndNeuralEngine,
                                           textDecoderCompute: .cpuAndNeuralEngine)
            case .graphics:
                return ModelComputeOptions(melCompute: .cpuAndGPU, audioEncoderCompute: .cpuAndGPU,
                                           textDecoderCompute: .cpuAndGPU)
            case .processor:
                return ModelComputeOptions(melCompute: .cpuOnly, audioEncoderCompute: .cpuOnly,
                                           textDecoderCompute: .cpuOnly)
            }
        }

        /// Longest a first-time setup on this chip may take before the next chip is tried.
        var setupTimeoutSeconds: Double {
            switch self {
            case .neuralEngine: return 900
            case .graphics: return 240
            case .processor: return 600
            }
        }
    }

    /// The chip the current model was loaded on.
    private var loadedTier: ChipTier = .neuralEngine

    static func config(folder: String, compute: ModelComputeOptions) -> WhisperKitConfig {
        WhisperKitConfig(
            downloadBase: modelsBaseURL,
            modelFolder: folder,
            tokenizerFolder: modelsBaseURL,
            computeOptions: compute,
            verbose: false,
            logLevel: .none,
            prewarm: false,
            load: true,
            download: false
        )
    }

    /// Order the chips are tried in: the Neural Engine, then the processor, which always works. The graphics chip
    /// isn't used for the big model: setting it up there needs more memory than iOS allows and the app was closed.
    /// Any chip whose setup closed the app before is skipped, so a crash can never repeat on every launch. (If
    /// every chip did, the smaller model is used so lyrics still work.)
    static func chipOrder(crashed: Set<ChipTier>) -> [ChipTier] {
        [ChipTier.neuralEngine, .processor].filter { !crashed.contains($0) }
    }

    // MARK: Crash guard
    //
    // Before a setup starts, the chip is written down; it's cleared when the setup returns. If it's still written
    // down at the next launch, that setup was cut short. Closing the app by hand mid-setup looks the same, so a
    // chip is only skipped from then on after it was cut short twice.

    private static let launchID = UUID().uuidString

    private static func pendingKey(_ folder: String) -> String {
        "musejrm.whisper.pendingSetup." + URL(fileURLWithPath: folder).lastPathComponent
    }

    private static func crashedKey(_ folder: String) -> String {
        "musejrm.whisper.crashedChips." + URL(fileURLWithPath: folder).lastPathComponent
    }

    /// Chips whose setup was cut short twice for this model (each entry in the stored list is one time).
    static func crashedChips(folder: String) -> Set<ChipTier> {
        let defaults = UserDefaults.standard
        var history = defaults.array(forKey: crashedKey(folder)) as? [Int] ?? []
        if let pending = defaults.string(forKey: pendingKey(folder)) {
            let parts = pending.split(separator: "|")
            if parts.count == 2, String(parts[1]) != launchID, let raw = Int(parts[0]), let tier = ChipTier(rawValue: raw) {
                history.append(raw)
                defaults.set(history, forKey: crashedKey(folder))
                defaults.removeObject(forKey: pendingKey(folder))
                DebugLogBuffer.shared.append("MJRM speechModel previous setup was cut short chip=\(tier.name) times=\(history.filter { $0 == raw }.count)")
            }
        }
        return skippedChips(history: history)
    }

    /// A chip is skipped once its setup was cut short twice.
    static func skippedChips(history: [Int]) -> Set<ChipTier> {
        Set(history.compactMap(ChipTier.init(rawValue:)).filter { tier in history.filter { $0 == tier.rawValue }.count >= 2 })
    }

    /// Sets up the model on one chip, unless that chip's setup closed the app before.
    private static func loadGuarded(folder: String, tier: ChipTier) async -> WhisperKit? {
        guard !crashedChips(folder: folder).contains(tier) else { return nil }
        let variantName = URL(fileURLWithPath: folder).lastPathComponent
        let isFastReload = (tier == .neuralEngine && neuralAlreadySetUp(folder: folder))
            || (verifiedReadyVersion == variantName && tier == .processor)
        let defaults = UserDefaults.standard
        if !isFastReload {
            defaults.set("\(tier.rawValue)|\(launchID)", forKey: pendingKey(folder))
            defaults.synchronize()
            DebugLogBuffer.shared.append("MJRM speechModel setup chip=\(tier.name)")
        }
        let kit = await loadKitWithTimeout(config: config(folder: folder, compute: tier.options), timeoutSeconds: tier.setupTimeoutSeconds)
        if !isFastReload {
            defaults.removeObject(forKey: pendingKey(folder))
        }
        if kit != nil, tier == .neuralEngine { markNeuralSetUp(folder: folder) }
        return kit
    }

    private static func neuralSetUpKey(_ folder: String) -> String {
        "musejrm.whisper.neuralReady." + URL(fileURLWithPath: folder).lastPathComponent
    }

    nonisolated static var neuralAlreadySetUp: Bool {
        let folder = SpeechModelBackgroundDownloader.variantFolder(base: modelsBaseURL, variant: primaryVariantName).path
        return neuralAlreadySetUp(folder: folder)
    }

    static func neuralAlreadySetUp(folder: String) -> Bool {
        UserDefaults.standard.bool(forKey: neuralSetUpKey(folder))
    }

    static func markNeuralSetUp(folder: String) {
        UserDefaults.standard.set(true, forKey: neuralSetUpKey(folder))
    }

    /// Loads the model in `folder` on the fastest chip that works, so the model always ends up loaded.
    private static func loadOnBestChip(folder: String) async -> (kit: WhisperKit, tier: ChipTier)? {
        for tier in chipOrder(crashed: crashedChips(folder: folder)) {
            guard !Task.isCancelled else { return nil }
            if let kit = await loadGuarded(folder: folder, tier: tier) {
                return (kit, tier)
            }
        }
        return nil
    }

    /// Downloads every file of a model (resuming what's already there). Returns its folder, or nil.
    private static func downloadVariant(_ variant: String) async -> URL? {
        publish(.downloading, fraction: 0)
        if let folder = await SpeechModelBackgroundDownloader.shared.download(
            variant: variant,
            base: modelsBaseURL,
            progress: { fraction in publish(.downloading, fraction: fraction) }
        ) {
            return folder
        }
        return try? await WhisperKit.download(
            variant: variant,
            downloadBase: modelsBaseURL,
            from: SpeechModelBackgroundDownloader.repoID(forVariant: variant),
            token: variant.hasPrefix("musejrm-") ? ModelCatalog.accessKey : nil,
            progressCallback: { progress in publish(.downloading, fraction: progress.fractionCompleted) }
        )
    }

    /// When the model is running on a slower chip, or a stand-in model is loaded, quietly try to get the big model
    /// onto the Neural Engine and switch to it once it's ready. Safe to call often.
    func upgradeIfNeeded() async {
        guard let current = whisperKit, initTask == nil, !upgrading else { return }
        let currentName = current.modelFolder?.lastPathComponent
        let onPrimary = currentName == Self.primaryVariantName
        guard !onPrimary || loadedTier != .neuralEngine else { return }
        if let lastUpgradeAttempt, Date().timeIntervalSince(lastUpgradeAttempt) < 600 { return }
        upgrading = true
        lastUpgradeAttempt = Date()
        await Self.setUpgradeInProgress(true)
        defer {
            upgrading = false
            Task { await Self.setUpgradeInProgress(false) }
        }
        let folder: String
        if onPrimary, let path = current.modelFolder?.path {
            folder = path
        } else if let downloaded = await Self.downloadVariant(Self.primaryVariantName) {
            Self.publish(.ready, fraction: 1)
            folder = downloaded.path
        } else {
            Self.publish(.ready, fraction: 1)
            return
        }
        DebugLogBuffer.shared.append("MJRM speechModel upgrade start from=\(currentName ?? "-") chip=\(loadedTier.name)")
        // Only a better result replaces what's loaded: the big model on the Neural Engine, or (replacing a stand-in)
        // the big model on any chip.
        let attempt: (kit: WhisperKit, tier: ChipTier)?
        if onPrimary {
            let neural = ChipTier.neuralEngine
            if let kit = await Self.loadGuarded(folder: folder, tier: neural) {
                attempt = (kit, neural)
            } else {
                attempt = nil
            }
        } else {
            attempt = await Self.loadOnBestChip(folder: folder)
        }
        guard let attempt else { return }
        whisperKit = attempt.kit
        loadedTier = attempt.tier
        UserDefaults.standard.set(folder, forKey: Self.savedFolderDefaultsKey)
        UserDefaults.standard.set(Self.primaryVariantName, forKey: Self.verifiedReadyVersionKey)
        if attempt.tier == .neuralEngine { Self.removeReplacedModels(keeping: attempt.kit.modelFolder) }
        Self.publish(.ready, fraction: 1, detail: "model=\(Self.primaryVariantName) chip=\(attempt.tier.name) upgraded")
        if attempt.tier != .neuralEngine {
            // The big model replaced a stand-in but isn't on the Neural Engine yet: carry straight on with that.
            lastUpgradeAttempt = nil
            Task { await self.upgradeIfNeeded() }
        }
    }

    /// Deletes the big models that the user's own model replaced (about 630 MB each), once it runs on the Neural Engine.
    private static func removeReplacedModels(keeping folder: URL?) {
        guard let kept = folder?.lastPathComponent, kept.hasPrefix("musejrm-"), kept == primaryVariantName else { return }
        let fm = FileManager.default
        let own = SpeechModelBackgroundDownloader.variantFolder(base: modelsBaseURL, variant: kept).deletingLastPathComponent()
        for url in (try? fm.contentsOfDirectory(at: own, includingPropertiesForKeys: nil)) ?? []
        where url.lastPathComponent.hasPrefix("musejrm-") && url.lastPathComponent != kept {
            try? fm.removeItem(at: url)
        }
        try? fm.removeItem(at: SpeechModelBackgroundDownloader.variantFolder(base: modelsBaseURL, variant: stockVariantName))
    }

    private var upgrading = false
    private var lastUpgradeAttempt: Date?

    /// Keeps the app awake in the background while the Neural Engine setup runs, like the first setup.
    @MainActor
    private static func setUpgradeInProgress(_ value: Bool) {
        let status = SpeechModelStatus.shared
        guard status.upgradeInProgress != value else { return }
        status.upgradeInProgress = value
        BackgroundWorkCoordinator.shared.refreshBackgroundState()
    }

    /// e.g. "iPhone15,2", to tell which phone a setup problem happened on.
    static var deviceModelIdentifier: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    private static func loadKitWithTimeout(config: WhisperKitConfig, timeoutSeconds: Double) async -> WhisperKit? {
        let gate = KitTimeoutGate()
        let started = Date()
        let modelName = config.modelFolder.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "-"
        let loadTask = Task {
            do {
                let kit = try await WhisperKit(config)
                gate.finish(kit)
            } catch {
                // Say why setup failed (and on what phone), instead of quietly moving on to the next model.
                let line = String(format: "MJRM speechModel load failed after %.0fs model=%@ device=%@ ram=%.1fGB error=%@",
                                  Date().timeIntervalSince(started), modelName, Self.deviceModelIdentifier,
                                  Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824,
                                  String(describing: error).prefix(300).description)
                SpeechModelStatus.logger.notice("\(line, privacy: .public)")
                DebugLogBuffer.shared.append(line)
                gate.finish(nil)
            }
        }
        let timerTask = Task {
            let ns = UInt64(max(1.0, timeoutSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            if !Task.isCancelled {
                DebugLogBuffer.shared.append(String(format: "MJRM speechModel load timed out after %.0fs model=%@", timeoutSeconds, modelName))
            }
            loadTask.cancel()
            gate.finish(nil)
        }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<WhisperKit?, Never>) in
                gate.wait(cont)
            }
        } onCancel: {
            timerTask.cancel()
            loadTask.cancel()
            gate.finish(nil)
        }
        // Finished in time: stop the timer, which otherwise reported a time-out 15 minutes after a good load.
        timerTask.cancel()
        return result
    }

    /// True when the process has enough remaining memory headroom to keep both Whisper and ForcedAligner resident.
    private nonisolated static func canCoResideWhisperAndAligner() -> Bool {
        guard !BGProcessingMLAllowance.isActive else { return false }
        #if targetEnvironment(simulator)
        return ProcessInfo.processInfo.physicalMemory >= UInt64(8) * 1024 * 1024 * 1024
        #else
        return os_proc_available_memory() >= 1_400_000_000
        #endif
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
        let extractTask = Task.detached(priority: .utility) { () -> (samples: [Float], durationSeconds: Double)? in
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
            var scratch: [Float] = []

            var sumMidSq: Double = 0
            var sumSideSq: Double = 0
            while reader.status == .reading, midSamples.count < maxFrames {
                if Task.isCancelled {
                    reader.cancelReading()
                    return nil
                }
                let gotMore = autoreleasepool { () -> Bool in
                    guard let sb = output.copyNextSampleBuffer(),
                          let bb = CMSampleBufferGetDataBuffer(sb) else {
                        return false
                    }
                    var lenAtOffset = 0
                    var totalLen = 0
                    var pointer: UnsafeMutablePointer<Int8>?
                    if CMBlockBufferGetDataPointer(
                        bb,
                        atOffset: 0,
                        lengthAtOffsetOut: &lenAtOffset,
                        totalLengthOut: &totalLen,
                        dataPointerOut: &pointer
                    ) == noErr, totalLen >= 8 {
                        let frameCount = min(totalLen / (2 * MemoryLayout<Float>.size), maxFrames - midSamples.count)
                        if frameCount > 0 {
                            if lenAtOffset == totalLen, let ptr = pointer {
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
                            } else {
                                let neededFloats = frameCount * 2
                                let neededBytes = neededFloats * MemoryLayout<Float>.size
                                if scratch.count < neededFloats {
                                    scratch = [Float](repeating: 0, count: neededFloats)
                                }
                                let copied = scratch.withUnsafeMutableBytes { rawBuf -> Bool in
                                    guard let base = rawBuf.baseAddress else { return false }
                                    return CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: neededBytes, destination: base) == noErr
                                }
                                if copied {
                                    for idx in 0..<frameCount {
                                        let l = scratch[idx * 2]
                                        let r = scratch[idx * 2 + 1]
                                        let m = 0.5 * (l + r)
                                        let s = 0.5 * (l - r)
                                        midSamples.append(m)
                                        sideSamples.append(s)
                                        sumMidSq += Double(m * m)
                                        sumSideSq += Double(s * s)
                                    }
                                }
                            }
                        }
                    }
                    CMSampleBufferInvalidate(sb)
                    return true
                }
                if !gotMore { break }
            }
            reader.cancelReading()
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
        }
        return await withTaskCancellationHandler {
            await extractTask.value
        } onCancel: {
            extractTask.cancel()
        }
    }
}


/// Lets one song be listened to (vocals separated and transcribed) at a time. When several wait, the song that is
/// playing goes next; cancelled tasks drop out immediately instead of piling up behind skipped songs.
actor AnalysisGate {
    static let shared = AnalysisGate()

    private struct Waiter {
        let id: UUID
        let path: String
        let resume: CheckedContinuation<Bool, Never>
    }

    private var busy = false
    private var waiters: [Waiter] = []

    /// Acquires the analysis slot. Returns `false` if the calling task was cancelled while waiting.
    @discardableResult
    func acquire(path: String) async -> Bool {
        if Task.isCancelled { return false }
        guard busy else {
            busy = true
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append(Waiter(id: id, path: path, resume: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return }
        let removed = waiters.remove(at: idx)
        removed.resume.resume(returning: false)
    }

    func release() async {
        guard !waiters.isEmpty else {
            busy = false
            return
        }
        let playing = await MainActor.run { MediaManager.shared.currentItem?.fileURL.path }
        guard !waiters.isEmpty else {
            busy = false
            return
        }
        let index = Self.nextIndex(waiting: waiters.map(\.path), playing: playing)
        guard waiters.indices.contains(index) else {
            busy = false
            return
        }
        let next = waiters.remove(at: index)
        next.resume.resume(returning: true)
    }

    /// The waiting song to run next: the playing one if it is waiting, otherwise the first to ask.
    nonisolated static func nextIndex(waiting: [String], playing: String?) -> Int {
        if let playing, let index = waiting.firstIndex(of: playing) { return index }
        return 0
    }
}
