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
    /// Incremented when lyric romanization or word splitting changes so training scripts can stay aligned with the app.
    /// v2: Japanese lyrics use CFStringTokenizer ("ja") with Latin transcription and particle pronunciation
    /// (は -> wa, へ -> e, を -> o); Chinese lyrics use CFStringTokenizer ("zh") word segmentation with .toLatin;
    /// other languages preserve the existing whitespace word splitting and .toLatin spelling.
    static let romanizationVersion = 2
    /// Windows overlap by 10 s and only their middle is kept, so words at a window edge are never cut.
    static let hopSeconds = 50.0
    static let edgeSeconds = 5.0
    static let blank = 0
    /// Version tag saved onto finalized lyrics so model upgrades can re-check low-confidence tracks once.
    /// Stays on the old name until the new model is set up on the phone.
    nonisolated static var currentAlignerVersion: String {
        Source.wanted.isSetUp ? Source.wanted.version : Source.stock.version
    }
    /// Per-line minimum average log-probability; below this, keep the downloaded line time rather than bad word times.
    nonisolated static let minimumLineAverageLogProb = -6.0

    /// Label numbers, as listed in the model's mms_fa_dict.json.
    static let labels: [Character: Int] = [
        "a": 1, "i": 2, "e": 3, "n": 4, "o": 5, "u": 6, "t": 7, "s": 8, "r": 9, "m": 10, "k": 11, "l": 12, "d": 13,
        "g": 14, "h": 15, "y": 16, "b": 17, "p": 18, "w": 19, "c": 20, "v": 21, "j": 22, "z": 23, "f": 24, "'": 25,
        "q": 26, "x": 27
    ]

    private static let logger = Logger(subsystem: "com.personal.musicplayer.offline", category: "ForcedAligner")
    private static let excludedBackupLock = OSAllocatedUnfairLock(initialState: false)

    /// Where one aligner model is downloaded from and kept. Each version has its own files on the phone, so the old
    /// one keeps working until the new one is ready.
    struct Source: Sendable {
        let version: String
        let baseURL: String
        let files: [ModelCatalog.PackageFile]
        let fileStem: String

        static let stock = Source(
            version: "mms-fa-aligner-coreml-v1",
            baseURL: "https://huggingface.co/chordai/mms-fa-aligner-coreml/resolve/main/mms_fa_aligner.mlpackage/",
            files: [
                .init(path: "Manifest.json", bytes: 617),
                .init(path: "Data/com.apple.CoreML/model.mlmodel", bytes: 302_515),
                .init(path: "Data/com.apple.CoreML/weights/weight.bin", bytes: 630_959_608)
            ],
            fileStem: "mms_fa_aligner"
        )

        /// The user's own trained aligner once the catalog names it, otherwise the stock one.
        static var wanted: Source {
            guard let own = ModelCatalog.current?.aligner else { return stock }
            return Source(
                version: own.version,
                baseURL: "https://huggingface.co/\(ModelCatalog.repoID)/resolve/main/\(own.package)/",
                files: own.files,
                fileStem: own.version
            )
        }

        var packageURL: URL { ForcedAligner.modelsFolder.appendingPathComponent(fileStem + ".mlpackage", isDirectory: true) }
        var compiledURL: URL { ForcedAligner.modelsFolder.appendingPathComponent(fileStem + ".mlmodelc", isDirectory: true) }

        /// True only when all `.mlpackage` files are already present on disk at their expected byte sizes.
        var arePackageFilesComplete: Bool {
            guard !files.isEmpty else { return false }
            return files.allSatisfy { file in
                let dest = packageURL.appendingPathComponent(file.path)
                guard let size = Self.fileSize(at: dest) else { return false }
                return file.bytes > 0 ? size == file.bytes : size > 0
            }
        }

        /// Verifies the compiled `.mlmodelc` directory contains actual compiled CoreML contents
        /// (`coremldata.bin` or `model.mil`, plus non-empty compiled weights), rejecting empty or partial dirs.
        var isSetUp: Bool {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: compiledURL.path, isDirectory: &isDir), isDir.boolValue else {
                return false
            }
            let hasCoreMLData = Self.nonEmptyFileExists(at: compiledURL.appendingPathComponent("coremldata.bin"))
            let hasModelMIL = Self.nonEmptyFileExists(at: compiledURL.appendingPathComponent("model.mil"))
            guard hasCoreMLData || hasModelMIL else {
                return false
            }
            if let weightSpec = files.first(where: { $0.path.hasSuffix("weight.bin") }), weightSpec.bytes > 0 {
                let minimumExpected = max(Int64(1), weightSpec.bytes / 2)
                let directWeight = Self.fileSize(at: compiledURL.appendingPathComponent("weights/weight.bin")) ?? 0
                if directWeight >= minimumExpected {
                    return true
                }
                let espressoWeight = Self.fileSize(at: compiledURL.appendingPathComponent("model.espresso.weights")) ?? 0
                if espressoWeight >= minimumExpected {
                    return true
                }
                let weightsDir = compiledURL.appendingPathComponent("weights", isDirectory: true)
                var totalWeightBytes: Int64 = 0
                if let entries = try? fm.contentsOfDirectory(at: weightsDir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
                    for entry in entries {
                        if let vals = try? entry.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                           vals.isRegularFile == true,
                           let sz = vals.fileSize {
                            totalWeightBytes += Int64(sz)
                        }
                    }
                }
                guard totalWeightBytes >= minimumExpected else {
                    return false
                }
            }
            return true
        }

        static func fileSize(at url: URL) -> Int64? {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber else {
                return nil
            }
            return size.int64Value
        }

        private static func nonEmptyFileExists(at url: URL) -> Bool {
            guard let size = fileSize(at: url) else { return false }
            return size > 0
        }
    }

    nonisolated static var modelsFolder: URL {
        var dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlignerModels", isDirectory: true)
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

    private var model: MLModel?
    private var loadTask: Task<(model: MLModel, version: String)?, Never>?
    private var downloadTask: Task<Bool, Never>?
    private var lastFailure: Date?
    private var recent: [String: (lyrics: ResolvedTrackLyrics, fit: Double)] = [:]
    private var recentOrder: [String] = []
    private var activeAlignments = 0
    private var hasVerifiedReady = false
    private var idleUnloadTask: Task<Void, Never>?
    private var memoryWarningObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { _ in
            Task { await ForcedAligner.shared.handleMemoryWarning() }
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { _ in
            guard !BGProcessingMLAllowance.isActive else { return }
            Task { await ForcedAligner.shared.releaseModelKeepingReadyStatus() }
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
        if hasVerifiedReady || Self.isWantedReadyOnDisk {
            hasVerifiedReady = true
            Self.publish(.ready, fraction: 1)
        }
        Self.log("MJRM alignModel idle-unloaded to free memory")
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = Task {
            let isBackground = await MainActor.run { UIApplication.shared.applicationState == .background }
            if isBackground && !BGProcessingMLAllowance.isActive {
                releaseModelKeepingReadyStatus()
                return
            }
            let delaySeconds: UInt64 = BGProcessingMLAllowance.isActive ? 20 : 60
            try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            releaseModelKeepingReadyStatus()
        }
    }

    // MARK: Status shown in Settings

    private static let verifiedReadyVersionKey = "musejrm.aligner.verifiedReadyVersion.v1"

    nonisolated static var verifiedReadyVersion: String? {
        UserDefaults.standard.string(forKey: verifiedReadyVersionKey)
    }

    /// True when the wanted aligner's `.mlmodelc` is intact on disk and has already been verified ready on this device.
    nonisolated static var isWantedReadyOnDisk: Bool {
        let wanted = Source.wanted
        return wanted.isSetUp && verifiedReadyVersion == wanted.version
    }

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
        if downloadTask != nil || loadTask != nil || ForcedAlignerBackgroundDownloader.shared.hasActiveDownload {
            return
        }
        let wanted = Source.wanted
        let wantedReady = wanted.isSetUp
        let stockReady = Source.stock.isSetUp
        let onPhone = wantedReady || stockReady
        let verified = Self.verifiedReadyVersion
        let isVerifiedOnDisk = (wantedReady && verified == wanted.version)
            || (stockReady && verified == Source.stock.version)
        if model != nil || ((hasVerifiedReady || isVerifiedOnDisk) && onPhone) {
            if isVerifiedOnDisk { hasVerifiedReady = true }
            Self.publish(.ready, fraction: 1)
        } else if onPhone || wanted.arePackageFilesComplete {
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
        // Never compile or load the CoreML aligner while backgrounded unless explicitly allowed
        // inside a charging BGProcessingTask (prevents iOS Jetsam kills during Siri/lock-screen playback).
        let isBackground = await MainActor.run { UIApplication.shared.applicationState == .background }
        if isBackground && !BGProcessingMLAllowance.isActive {
            return nil
        }
        if let model { return model }
        if let loadTask { return await loadTask.value?.model }
        if !allowDownload {
            if downloadTask != nil || ForcedAlignerBackgroundDownloader.shared.hasActiveDownload {
                return nil
            }
            if !Source.wanted.isSetUp && !Source.stock.isSetUp {
                return nil
            }
        }
        if !retryNow, let lastFailure, Date().timeIntervalSince(lastFailure) < 300 { return nil }
        if retryNow { UserDefaults.standard.removeObject(forKey: Self.crashCountKey) }
        guard !Self.setupKeepsFailing() else {
            Self.publish(.failed)
            return nil
        }
        let alreadyVerifiedInMem = hasVerifiedReady
        let task = Task<(model: MLModel, version: String)?, Never> {
            let wanted = Source.wanted
            if !wanted.isSetUp, allowDownload { await Self.downloadAndCompile(wanted) }
            if wanted.isSetUp, let loaded = Self.load(wanted, alreadyVerified: alreadyVerifiedInMem) {
                Self.removeOtherModels(keeping: wanted)
                return (loaded, wanted.version)
            }
            // The new model isn't here yet or doesn't load on this phone: keep timing lyrics with the stock one.
            guard wanted.version != Source.stock.version, Source.stock.isSetUp else { return nil }
            guard let fallback = Self.load(.stock, alreadyVerified: alreadyVerifiedInMem) else { return nil }
            return (fallback, Source.stock.version)
        }
        loadTask = task
        let loaded = await task.value
        loadTask = nil
        if let loaded {
            model = loaded.model
            hasVerifiedReady = true
            lastFailure = nil
            UserDefaults.standard.removeObject(forKey: Self.crashCountKey)
            UserDefaults.standard.set(loaded.version, forKey: Self.verifiedReadyVersionKey)
            Self.publish(.ready, fraction: 1)
            return loaded.model
        } else {
            if downloadTask == nil && !ForcedAlignerBackgroundDownloader.shared.hasActiveDownload {
                lastFailure = Date()
                Self.publish(.failed)
            }
            return nil
        }
    }

    /// Downloads the model's files without setting it up, so the download can run alongside the speech model's while
    /// the memory-heavy setup waits until the speech model is ready.
    func downloadOnly() async {
        _ = await downloadOnlyIfNeeded()
    }

    private func downloadOnlyIfNeeded() async -> Bool {
        let wanted = Source.wanted
        if model != nil || wanted.isSetUp {
            return true
        }
        if let loadTask {
            return await loadTask.value != nil
        }
        if let existing = downloadTask {
            return await existing.value
        }
        if wanted.arePackageFilesComplete {
            Self.publish(.downloaded, fraction: 1)
            return true
        }
        let task = Task<Bool, Never> {
            if !ForcedAlignerBackgroundDownloader.shared.isDownloading(version: wanted.version) {
                Self.publish(.downloading, fraction: Self.existingPackageFraction(for: wanted))
            } else {
                Self.publish(.downloading)
            }
            return await Self.downloadPackage(wanted)
        }
        downloadTask = task
        let ok = await task.value
        downloadTask = nil
        if ok {
            Self.publish(.downloaded, fraction: 1)
        } else {
            lastFailure = Date()
            Self.publish(.failed)
        }
        return ok
    }

    /// User-initiated retry from Settings: downloads (resuming any active background download), then acquires
    /// `AnalysisGate` and releases idle Whisper weights before compiling/loading the 631 MB aligner.
    func retryDownloadAndSetup() async {
        lastFailure = nil
        UserDefaults.standard.removeObject(forKey: Self.crashCountKey)
        let downloaded = await downloadOnlyIfNeeded()
        guard !Task.isCancelled else { return }
        guard downloaded || Source.wanted.isSetUp || Source.stock.isSetUp else { return }
        let acquired = await AnalysisGate.shared.acquire(path: "__retry_aligner__")
        guard acquired else { return }
        await WhisperTranscriptionEngine.shared.releaseModelIfIdleKeepingStatus()
        _ = await loadedModel(allowDownload: true, retryNow: true)
        if model != nil {
            releaseModelKeepingReadyStatus()
        }
        await AnalysisGate.shared.release()
    }

    private static func existingPackageFraction(for source: Source) -> Double {
        let total = source.files.reduce(Int64(0)) { $0 + max(0, $1.bytes) }
        guard total > 0 else { return 0 }
        var present: Int64 = 0
        for file in source.files {
            let dest = source.packageURL.appendingPathComponent(file.path)
            if let size = Source.fileSize(at: dest), file.bytes > 0, size == file.bytes {
                present += file.bytes
            }
        }
        return min(1, max(0, Double(present) / Double(total)))
    }

    private static func downloadAndCompile(_ source: Source) async {
        let fm = FileManager.default
        if !source.arePackageFilesComplete {
            if !ForcedAlignerBackgroundDownloader.shared.isDownloading(version: source.version) {
                publish(.downloading, fraction: existingPackageFraction(for: source))
            } else {
                publish(.downloading)
            }
            guard await downloadPackage(source) else { return }
        }
        publish(.preparing, fraction: 1)
        let defaults = UserDefaults.standard
        defaults.set(launchID, forKey: pendingKey)
        defaults.synchronize()
        defer { defaults.removeObject(forKey: pendingKey) }

        let compiled: URL
        do {
            compiled = try await MLModel.compileModel(at: source.packageURL)
        } catch {
            log("MJRM alignModel compileModel failed version=\(source.version) error=\(String(describing: error).prefix(300))")
            return
        }
        let stagingURL = modelsFolder.appendingPathComponent(".\(source.fileStem).\(UUID().uuidString).mlmodelc.tmp", isDirectory: true)
        defer { try? fm.removeItem(at: stagingURL) }
        do {
            try fm.moveItem(at: compiled, to: stagingURL)
            if fm.fileExists(atPath: source.compiledURL.path) {
                _ = try fm.replaceItemAt(source.compiledURL, withItemAt: stagingURL)
            } else {
                try fm.moveItem(at: stagingURL, to: source.compiledURL)
            }
        } catch {
            log("MJRM alignModel moveItem failed version=\(source.version) error=\(String(describing: error).prefix(300))")
            try? fm.removeItem(at: compiled)
            return
        }
        do {
            try fm.removeItem(at: source.packageURL)
        } catch {
            log("MJRM alignModel cleanup package warning version=\(source.version) error=\(String(describing: error).prefix(200))")
        }
    }

    private static func load(_ source: Source, alreadyVerified: Bool) -> MLModel? {
        let isFirstTimeSetup = !alreadyVerified && (verifiedReadyVersion != source.version)
        let defaults = UserDefaults.standard
        if isFirstTimeSetup {
            publish(.preparing, fraction: 1)
            defaults.set(launchID, forKey: pendingKey)
            defaults.synchronize()
        }
        defer {
            if isFirstTimeSetup {
                defaults.removeObject(forKey: pendingKey)
            }
        }
        let config = MLModelConfiguration()
        // Not the graphics chip: iOS blocks it in the background, and songs are timed on the home screen too.
        config.computeUnits = .cpuAndNeuralEngine
        do {
            return try MLModel(contentsOf: source.compiledURL, configuration: config)
        } catch {
            log("MJRM alignModel load failed version=\(source.version) error=\(String(describing: error).prefix(300))")
            return nil
        }
    }

    /// Each aligner takes about 630 MB, so older ones are deleted once a newer one has loaded.
    private static func removeOtherModels(keeping source: Source) {
        let fm = FileManager.default
        for url in (try? fm.contentsOfDirectory(at: modelsFolder, includingPropertiesForKeys: nil)) ?? []
        where ["mlmodelc", "mlpackage"].contains(url.pathExtension) && url.lastPathComponent != source.compiledURL.lastPathComponent {
            try? fm.removeItem(at: url)
        }
    }

    private static func downloadPackage(_ source: Source) async -> Bool {
        if source.arePackageFilesComplete {
            return true
        }
        return await ForcedAlignerBackgroundDownloader.shared.download(source: source) { fraction in
            ForcedAligner.publishProgress(fraction)
        }
    }

    // MARK: Aligning

    /// The lyrics with every line and word timed to where it's sung in `fileURL`, or nil when the model isn't
    /// available or the lyrics don't fit the singing well enough to trust.
    func align(_ lyrics: ResolvedTrackLyrics, fileURL: URL) async -> ResolvedTrackLyrics? {
        await alignWithFit(lyrics, fileURL: fileURL)?.lyrics
    }

    enum AlignOutcome: Sendable {
        case aligned(lyrics: ResolvedTrackLyrics, fit: Double)
        case rejected(fit: Double?, skippedLines: Int, lineCount: Int, reason: String)
    }

    /// The timed lyrics and how well they fit the singing (average log-probability per letter; higher is better).
    func alignWithFit(_ lyrics: ResolvedTrackLyrics, fileURL: URL) async -> (lyrics: ResolvedTrackLyrics, fit: Double)? {
        guard case .aligned(let aligned, let fit) = await alignWithOutcome(lyrics, fileURL: fileURL) else {
            return nil
        }
        return (aligned, fit)
    }

    /// Full outcome of running `ForcedAligner`, including exact score and reason when rejected.
    func alignWithOutcome(_ lyrics: ResolvedTrackLyrics, fileURL: URL) async -> AlignOutcome {
        guard AppSettings.isLyricAnalysisEnabled else {
            return .rejected(fit: nil, skippedLines: 0, lineCount: 0, reason: "lyric analysis disabled")
        }
        let lines = lyrics.lines.filter { !$0.isInstrumentalBreak && !$0.isSpokenDialogue }
        guard !lines.isEmpty, FileManager.default.fileExists(atPath: fileURL.path) else {
            return .rejected(fit: nil, skippedLines: 0, lineCount: 0, reason: "no lines or missing file")
        }
        let key = (VocalSeparator.cacheKey(for: fileURL) ?? fileURL.path) + "|" + String(lines.map(\.text).joined(separator: "\n").hashValue)
        if let done = recent[key] { return .aligned(lyrics: done.lyrics, fit: done.fit) }
        // Serialize ForcedAligner inference with WhisperTranscriptionEngine so both big models never run concurrently.
        let acquired = await AnalysisGate.shared.acquire(path: fileURL.path)
        guard acquired, !Task.isCancelled else {
            if acquired { await AnalysisGate.shared.release() }
            return .rejected(fit: nil, skippedLines: 0, lineCount: lines.count, reason: "cancelled")
        }
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        activeAlignments += 1
        defer {
            activeAlignments = max(0, activeAlignments - 1)
            if activeAlignments == 0 {
                scheduleIdleUnload()
            }
            Task { await AnalysisGate.shared.release() }
        }
        let keepWhisperInRAM = Self.canCoResideWhisperAndAligner()
        if !keepWhisperInRAM {
            await WhisperTranscriptionEngine.shared.releaseModelIfIdleKeepingStatus()
        }
        guard let model = await loadedModel(allowDownload: false) else {
            Self.log("MJRM align skipped: model not ready file=\(fileURL.lastPathComponent)")
            return .rejected(fit: nil, skippedLines: 0, lineCount: lines.count, reason: "aligner model not ready")
        }
        // .webm and other files iOS can't open are turned into a readable copy first, the same way the speech
        // model hears them (they used to be skipped as "length 0s").
        guard let readable = await SongAudioListener.prepareReadableAudioFile(for: fileURL) else {
            Self.log("MJRM align skipped: unreadable file=\(fileURL.lastPathComponent)")
            return .rejected(fit: nil, skippedLines: 0, lineCount: lines.count, reason: "unreadable audio file")
        }
        defer {
            if let cleanup = readable.cleanupURL { try? FileManager.default.removeItem(at: cleanup) }
        }
        let duration = await VocalSeparator.songSeconds(of: readable.url)
        guard duration > 5, duration <= VocalSeparator.maxSeparatedSeconds else {
            Self.log(String(format: "MJRM align skipped: length %.0fs file=%@", duration, fileURL.lastPathComponent))
            return .rejected(fit: nil, skippedLines: 0, lineCount: lines.count, reason: String(format: "duration %.0fs out of range", duration))
        }
        guard let vocals = await VocalSeparator.shared.vocals16k(from: readable.url, maxSeconds: duration + 1, cacheKeyURL: fileURL),
              vocals.count > Self.sampleRate * 2 else {
            Self.log("MJRM align skipped: no separated vocals file=\(fileURL.lastPathComponent)")
            return .rejected(fit: nil, skippedLines: 0, lineCount: lines.count, reason: "no separated vocals")
        }
        let started = Date()

        let words = Self.wordsToAlign(lyrics)
        let tokens = words.flatMap(\.tokens)
        guard !tokens.isEmpty else {
            return .rejected(fit: nil, skippedLines: 0, lineCount: lines.count, reason: "no alignable letters")
        }
        let lineCount = Set(words.map(\.line)).count
        let alignTask = Task.detached(priority: Task.currentPriority) { () -> (frames: [Int], score: Double, emissionFrames: Int, skipped: Int, lineScores: [Int: Double])? in
            guard !Task.isCancelled,
                  let stitched = Self.emissions(for: vocals, model: model),
                  !Task.isCancelled,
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
               !Task.isCancelled,
               let every = Self.alignTokens(tokens, emissions: stitched.values, frames: stitched.frames, classes: Self.classes) {
                Self.log("MJRM align placing every line: \(path.skippedLines.count) of \(lineCount) would have been left out")
                let scores = Self.computePerLineScores(
                    words: words,
                    tokens: tokens,
                    tokenFrames: every.frames,
                    emissions: stitched.values,
                    classes: Self.classes
                )
                return (every.frames, every.averageLogProb, stitched.frames, 0, scores)
            }
            let scores = Self.computePerLineScores(
                words: words,
                tokens: tokens,
                tokenFrames: path.frames,
                emissions: stitched.values,
                classes: Self.classes
            )
            return (path.frames, path.averageLogProb, stitched.frames, path.skippedLines.count, scores)
        }
        let result = await withTaskCancellationHandler {
            await alignTask.value
        } onCancel: {
            alignTask.cancel()
        }
        guard let result else {
            Self.log("MJRM align failed file=\(fileURL.lastPathComponent)")
            return .rejected(fit: nil, skippedLines: 0, lineCount: lineCount, reason: "aligner DP failed")
        }
        let line = String(format: "MJRM align seconds=%.1f words=%ld letters=%ld avgLogP=%.2f skippedLines=%ld file=%@",
                          Date().timeIntervalSince(started), words.count, tokens.count, result.score, result.skipped,
                          fileURL.lastPathComponent)
        Self.log(line)
        // Lyrics that don't belong to this song (or a different version) fit poorly; keep the old timing then.
        // Most lines not found in the singing: these lyrics are for another song or a very different version.
        guard Double(result.skipped) <= Double(lineCount) * Self.maximumSkippedLineShare else {
            let reason = "\(result.skipped) of \(lineCount) lines not found in the singing"
            Self.log("MJRM align not used: \(reason)")
            return .rejected(fit: result.score, skippedLines: result.skipped, lineCount: lineCount, reason: reason)
        }
        guard result.score > Self.minimumAverageLogProb else {
            let reason = String(format: "fit %.2f below %.2f", result.score, Self.minimumAverageLogProb)
            Self.log("MJRM align not used: \(reason)")
            return .rejected(fit: result.score, skippedLines: result.skipped, lineCount: lineCount, reason: reason)
        }
        let aligned = Self.applyTimings(to: lyrics, words: words, tokenFrames: result.frames, lineScores: result.lineScores)
        let firstLines = aligned.lines.prefix(3).map { String(format: "%.1f", $0.startTime) }.joined(separator: ",")
        let before = lyrics.lines.filter { !$0.isInstrumentalBreak && !$0.isSpokenDialogue }.prefix(3)
            .map { String(format: "%.1f", $0.startTime) }.joined(separator: ",")
        Self.log("MJRM align first lines \(firstLines) (were \(before))")
        recent[key] = (aligned, result.score)
        recentOrder.append(key)
        if recentOrder.count > 6 { recent[recentOrder.removeFirst()] = nil }
        return .aligned(lyrics: aligned, fit: result.score)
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

    enum LyricLanguage: Equatable, Sendable {
        case japanese
        case chinese
        case other
    }

    struct LineWord: Equatable {
        let text: String
        let originalRange: Range<String.Index>?
        let existingID: UUID?
        let hasTrailingSpace: Bool
        let tokens: [Int]
    }

    struct AlignWord: Equatable {
        let line: Int
        let index: Int
        let text: String
        let originalRange: Range<String.Index>?
        let existingID: UUID?
        let hasTrailingSpace: Bool
        let tokens: [Int]
    }

    private nonisolated static let leadingAttachCharacters: Set<Character> = [
        "(", "[", "{", "「", "『", "（", "【", "《", "〈", "〝"
    ]

    nonisolated static func containsJapaneseKana(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x3040...0x30FF).contains(v)
                || (0x31F0...0x31FF).contains(v)
                || (0xFF66...0xFF9F).contains(v)
        }
    }

    nonisolated static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
        }
    }

    nonisolated static func detectSongLanguage(for lyrics: ResolvedTrackLyrics) -> LyricLanguage? {
        if containsJapaneseKana(lyrics.trackTitle)
            || containsJapaneseKana(lyrics.artistName)
            || containsJapaneseKana(in: lyrics.lines) {
            return .japanese
        }
        return nil
    }

    private nonisolated static func containsJapaneseKana(in lines: [SyncedLyricLine]) -> Bool {
        lines.contains { containsJapaneseKana($0.text) || $0.words.contains(where: { containsJapaneseKana($0.text) }) }
    }

    nonisolated static func lineLanguage(for lineText: String, songLanguage: LyricLanguage? = nil) -> LyricLanguage {
        if containsJapaneseKana(lineText) {
            return .japanese
        }
        if songLanguage == .japanese && containsHan(lineText) {
            return .japanese
        }
        if containsHan(lineText) {
            return .chinese
        }
        return .other
    }

    /// Normalizes Latin text to the aligner's label alphabet: strip diacritics, lowercased, `’` mapped to `'`.
    nonisolated static func normalizeLatinToTokens(_ romanized: String) -> [Int] {
        let plain = (romanized.applyingTransform(.stripDiacritics, reverse: false) ?? romanized).lowercased()
        return plain.compactMap { labels[$0 == "’" ? "'" : $0] }
    }

    /// Letters the model knows, for one word in any script: converted to Latin letters, accents removed, lowercased.
    nonisolated static func tokens(for word: String) -> [Int] {
        let latin = word.applyingTransform(.toLatin, reverse: false) ?? word
        return normalizeLatinToTokens(latin)
    }

    private nonisolated static let tokenCharactersByID: [Int: Character] = {
        Dictionary(uniqueKeysWithValues: labels.map { ($1, $0) })
    }()

    /// Spells aligner token IDs back into letters for diagnostics and training checks.
    nonisolated static func letters(for tokens: [Int]) -> String {
        String(tokens.compactMap { tokenCharactersByID[$0] })
    }

    /// Shared word-and-letter splitter used everywhere a line (timed or untimed) is prepared for alignment.
    nonisolated static func splitLine(_ line: SyncedLyricLine, songLanguage: LyricLanguage? = nil) -> [LineWord] {
        let sourceText: String = {
            if !line.text.isEmpty || line.words.isEmpty {
                return line.text
            }
            return line.words.enumerated().map { idx, w in
                (idx + 1 < line.words.count && w.hasTrailingSpace) ? "\(w.text) " : w.text
            }.joined()
        }()

        let language = lineLanguage(for: sourceText, songLanguage: songLanguage)
        switch language {
        case .japanese, .chinese:
            return splitCJKLine(sourceText, language: language)
        case .other:
            if line.words.isEmpty {
                return line.text.split(whereSeparator: \.isWhitespace).map { slice in
                    let wordText = String(slice)
                    return LineWord(
                        text: wordText,
                        originalRange: slice.startIndex..<slice.endIndex,
                        existingID: nil,
                        hasTrailingSpace: true,
                        tokens: tokens(for: wordText)
                    )
                }
            } else {
                var searchStart = line.text.startIndex
                return line.words.map { word in
                    let range: Range<String.Index>?
                    if !word.text.isEmpty, let found = line.text.range(of: word.text, range: searchStart..<line.text.endIndex) {
                        range = found
                        searchStart = found.upperBound
                    } else {
                        range = nil
                    }
                    return LineWord(
                        text: word.text,
                        originalRange: range,
                        existingID: word.id,
                        hasTrailingSpace: word.hasTrailingSpace,
                        tokens: tokens(for: word.text)
                    )
                }
            }
        }
    }

    /// Convenience wrapper over the shared line splitter for plain text lines.
    nonisolated static func splitLine(_ text: String, songLanguage: LyricLanguage? = nil) -> [LineWord] {
        splitLine(SyncedLyricLine(startTime: 0, endTime: 0, text: text), songLanguage: songLanguage)
    }

    private nonisolated static func splitCJKLine(_ sourceText: String, language: LyricLanguage) -> [LineWord] {
        let cfText = sourceText as CFString
        let fullLength = CFStringGetLength(cfText)
        guard fullLength > 0 else { return [] }

        let localeID = (language == .japanese) ? "ja" : "zh"
        let options: CFOptionFlags = (language == .japanese)
            ? (CFOptionFlags(kCFStringTokenizerUnitWord) | CFOptionFlags(kCFStringTokenizerAttributeLatinTranscription))
            : CFOptionFlags(kCFStringTokenizerUnitWord)
        let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            cfText,
            CFRangeMake(0, fullLength),
            options,
            Locale(identifier: localeID) as CFLocale
        )

        struct RawItem {
            var range: Range<String.Index>
            var tokens: [Int]
            var hasTrailingSpace: Bool = false
        }

        let apostropheID = labels["'"]
        var alignedItems: [RawItem] = []
        var lastEnd = sourceText.startIndex

        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            let cfRange = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard cfRange.location != kCFNotFound, cfRange.length > 0,
                  let swiftRange = Range(NSRange(location: cfRange.location, length: cfRange.length), in: sourceText),
                  swiftRange.lowerBound >= lastEnd else {
                continue
            }
            lastEnd = swiftRange.upperBound

            let rawText = String(sourceText[swiftRange])
            guard !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            let tokenIDs: [Int]
            if language == .japanese {
                let romanSource: String
                if rawText == "は" {
                    romanSource = "wa"
                } else if rawText == "へ" {
                    romanSource = "e"
                } else if rawText == "を" {
                    romanSource = "o"
                } else if let transcription = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String,
                          !transcription.isEmpty {
                    romanSource = transcription
                } else {
                    romanSource = rawText.applyingTransform(.toLatin, reverse: false) ?? rawText
                }
                tokenIDs = normalizeLatinToTokens(romanSource)
            } else {
                tokenIDs = tokens(for: rawText)
            }

            // Punctuation/digits (no aligner letters) are skipped for alignment and attached to the neighbouring word below.
            guard tokenIDs.contains(where: { $0 != apostropheID }) else { continue }
            alignedItems.append(RawItem(range: swiftRange, tokens: tokenIDs))
        }

        guard !alignedItems.isEmpty else {
            let trimmed = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return [] }
            return [LineWord(
                text: trimmed,
                originalRange: sourceText.startIndex..<sourceText.endIndex,
                existingID: nil,
                hasTrailingSpace: false,
                tokens: []
            )]
        }

        // Attach leading skipped punctuation/digits to the first aligned word.
        let prefix = sourceText[..<alignedItems[0].range.lowerBound]
        if let firstNonWS = prefix.firstIndex(where: { !$0.isWhitespace }) {
            alignedItems[0].range = firstNonWS..<alignedItems[0].range.upperBound
        }

        // Preserve any skipped punctuation/digits and spacing between consecutive aligned words.
        for idx in 0..<(alignedItems.count - 1) {
            let gapStart = alignedItems[idx].range.upperBound
            let gapEnd = alignedItems[idx + 1].range.lowerBound
            guard gapStart < gapEnd else { continue }
            let between = sourceText[gapStart..<gapEnd]
            if between.allSatisfy(\.isWhitespace) {
                alignedItems[idx].hasTrailingSpace = true
                continue
            }

            if let firstWS = between.firstIndex(where: \.isWhitespace) {
                if gapStart < firstWS {
                    alignedItems[idx].range = alignedItems[idx].range.lowerBound..<firstWS
                }
                alignedItems[idx].hasTrailingSpace = true

                let afterFirstWSRun = between[firstWS...].drop(while: \.isWhitespace)
                if !afterFirstWSRun.isEmpty {
                    let trimmedEnd = afterFirstWSRun.lastIndex(where: { !$0.isWhitespace })
                        .map { afterFirstWSRun.index(after: $0) } ?? afterFirstWSRun.endIndex
                    let middleNonWS = afterFirstWSRun[..<trimmedEnd]
                    let hadTrailingWS = trimmedEnd < afterFirstWSRun.endIndex
                    if hadTrailingWS {
                        let isOpeningOnly = middleNonWS.allSatisfy { leadingAttachCharacters.contains($0) }
                        if isOpeningOnly {
                            alignedItems[idx + 1].range = middleNonWS.startIndex..<alignedItems[idx + 1].range.upperBound
                        } else {
                            alignedItems[idx].range = alignedItems[idx].range.lowerBound..<middleNonWS.endIndex
                        }
                    } else {
                        alignedItems[idx + 1].range = middleNonWS.startIndex..<alignedItems[idx + 1].range.upperBound
                    }
                }
            } else {
                if let firstNonOpening = between.firstIndex(where: { !leadingAttachCharacters.contains($0) }) {
                    let splitAt = between[firstNonOpening...].lastIndex(where: { !leadingAttachCharacters.contains($0) })
                        .map { between.index(after: $0) } ?? between.endIndex
                    alignedItems[idx].range = alignedItems[idx].range.lowerBound..<splitAt
                    if splitAt < gapEnd {
                        alignedItems[idx + 1].range = splitAt..<alignedItems[idx + 1].range.upperBound
                    }
                } else {
                    alignedItems[idx + 1].range = gapStart..<alignedItems[idx + 1].range.upperBound
                }
            }
        }

        // Attach trailing skipped punctuation/digits to the last aligned word.
        let lastIdx = alignedItems.count - 1
        let suffix = sourceText[alignedItems[lastIdx].range.upperBound...]
        if let lastNonWS = suffix.lastIndex(where: { !$0.isWhitespace }) {
            alignedItems[lastIdx].range = alignedItems[lastIdx].range.lowerBound..<suffix.index(after: lastNonWS)
        }

        return alignedItems.map { item in
            LineWord(
                text: String(sourceText[item.range]),
                originalRange: item.range,
                existingID: nil,
                hasTrailingSpace: item.hasTrailingSpace,
                tokens: item.tokens
            )
        }
    }

    /// The words of each line, in order, with the letters to find and each word's original text mapping.
    nonisolated static func wordsToAlign(_ lines: [SyncedLyricLine], songLanguage: LyricLanguage? = nil) -> [AlignWord] {
        let resolvedSongLanguage = songLanguage ?? (containsJapaneseKana(in: lines) ? .japanese : nil)
        var out: [AlignWord] = []
        for (lineIndex, line) in lines.enumerated() {
            for (wordIndex, splitWord) in splitLine(line, songLanguage: resolvedSongLanguage).enumerated() {
                out.append(AlignWord(
                    line: lineIndex,
                    index: wordIndex,
                    text: splitWord.text,
                    originalRange: splitWord.originalRange,
                    existingID: splitWord.existingID,
                    hasTrailingSpace: splitWord.hasTrailingSpace,
                    tokens: splitWord.tokens
                ))
            }
        }
        return out
    }

    /// The words of each lyric line in a track, carrying track-level language detection for all-kanji lines.
    nonisolated static func wordsToAlign(_ lyrics: ResolvedTrackLyrics, songLanguage: LyricLanguage? = nil) -> [AlignWord] {
        let songLines = lyrics.lines.filter { !$0.isInstrumentalBreak && !$0.isSpokenDialogue }
        let resolvedSongLanguage = songLanguage ?? detectSongLanguage(for: lyrics)
        return wordsToAlign(songLines, songLanguage: resolvedSongLanguage)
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
        guard let input = try? MLMultiArray(shape: [1, NSNumber(value: windowSamples)], dataType: .float32),
              let provider = try? MLDictionaryFeatureProvider(dictionary: ["waveform": input]) else {
            return nil
        }
        let pointer = input.dataPointer.bindMemory(to: Float.self, capacity: windowSamples)
        return stitchEmissions(sampleCount: samples.count) { start in
            autoreleasepool {
                let count = max(0, min(windowSamples, samples.count - start))
                if count > 0 {
                    samples.withUnsafeBufferPointer { src in pointer.update(from: src.baseAddress! + start, count: count) }
                    // The model was trained on audio scaled to zero mean and unit variance; the separated vocals are
                    // much quieter than that, which weakens every letter's score.
                    normalize(pointer, count: count)
                }
                if count < windowSamples {
                    var zero: Float = 0
                    vDSP_vfill(&zero, pointer + count, 1, vDSP_Length(windowSamples - count))
                }
                guard let output = try? model.prediction(from: provider),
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
            if Task.isCancelled { return nil }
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
        guard n > 0, frames >= n, classes > blank, emissions.count >= frames * classes else { return nil }
        guard tokens.allSatisfy({ $0 >= 0 && $0 < classes }) else { return nil }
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
        guard n > 0, frames > 0, classes > blank, emissions.count >= frames * classes else { return nil }
        guard tokens.allSatisfy({ $0 >= 0 && $0 < classes }) else { return nil }
        let ranges = lineRanges
            .filter { !$0.isEmpty && $0.lowerBound >= 0 && $0.upperBound <= n }
            .sorted { $0.lowerBound < $1.lowerBound }
        let rangeCount = ranges.count
        var rangeByEnd = [Int](repeating: -1, count: n + 1)
        for (k, range) in ranges.enumerated() {
            rangeByEnd[range.upperBound] = k
        }
        let negInf = -Float.greatestFiniteMagnitude
        var previous = [Float](repeating: negInf, count: n + 1)
        var current = [Float](repeating: negInf, count: n + 1)
        previous[0] = 0
        var moved = [Bool](repeating: false, count: frames * (n + 1))
        // skipped[t * lines + k]: at frame t, reaching the end of line k came from leaving line k out.
        var skipped = [Bool](repeating: false, count: frames * max(1, rangeCount))
        var finalScore = negInf
        var cancelled = false
        var maxReachable = 0
        var highWater = 0
        let strideN = n + 1
        tokens.withUnsafeBufferPointer { tokBuf in
            emissions.withUnsafeBufferPointer { emBuf in
                previous.withUnsafeMutableBufferPointer { prevBuf in
                    current.withUnsafeMutableBufferPointer { currBuf in
                        moved.withUnsafeMutableBufferPointer { movedBuf in
                            skipped.withUnsafeMutableBufferPointer { skippedBuf in
                                let tokPtr = tokBuf.baseAddress!
                                let emPtr = emBuf.baseAddress!
                                var prevPtr = prevBuf.baseAddress!
                                var currPtr = currBuf.baseAddress!
                                let movedPtr = movedBuf.baseAddress!
                                let skippedPtr = skippedBuf.baseAddress!
                                for t in 0..<frames {
                                    if (t & 0xFF) == 0, Task.isCancelled {
                                        cancelled = true
                                        break
                                    }
                                    let row = t * classes
                                    let blankScore = emPtr[row + blank]
                                    let movedRow = t * strideN
                                    // Disable lower-band pruning when line skipping is active: a valid path can stay
                                    // behind `n - (frames - t)` and jump over trailing un-sung lines at the end.
                                    let lowest = (rangeCount == 0 && frames >= n) ? max(0, n - (frames - t)) : 0
                                    let nextUpper = min(n, maxReachable + 1)
                                    var newMax = 0
                                    if lowest > 0 {
                                        currPtr[lowest - 1] = negInf
                                    }
                                    if highWater > nextUpper {
                                        for j in (nextUpper + 1)...highWater {
                                            currPtr[j] = negInf
                                        }
                                    }
                                    if lowest <= nextUpper {
                                        for j in lowest...nextUpper {
                                            var best = negInf
                                            var advanced = false
                                            let prevJ = prevPtr[j]
                                            if prevJ > negInf {
                                                let hold = j > 0 ? max(blankScore, emPtr[row + tokPtr[j - 1]]) : blankScore
                                                best = prevJ + hold
                                            }
                                            if j > 0 {
                                                let prevPrev = prevPtr[j - 1]
                                                if prevPrev > negInf {
                                                    let move = prevPrev + emPtr[row + tokPtr[j - 1]]
                                                    if move > best {
                                                        best = move
                                                        advanced = true
                                                    }
                                                }
                                            }
                                            currPtr[j] = best
                                            movedPtr[movedRow + j] = advanced
                                            if best > negInf { newMax = j }
                                        }
                                    }
                                    if rangeCount > 0 {
                                        let skipRow = t * rangeCount
                                        for k in 0..<rangeCount {
                                            let range = ranges[k]
                                            if range.lowerBound > newMax { break }
                                            if range.lowerBound < lowest { continue }
                                            let start = currPtr[range.lowerBound]
                                            guard start > negInf else { continue }
                                            let viaSkip = start - skipCostPerLetter * Float(range.count)
                                            if viaSkip > currPtr[range.upperBound] {
                                                currPtr[range.upperBound] = viaSkip
                                                skippedPtr[skipRow + k] = true
                                                if range.upperBound > newMax { newMax = range.upperBound }
                                            }
                                        }
                                    }
                                    if newMax > highWater { highWater = newMax }
                                    maxReachable = newMax
                                    swap(&prevPtr, &currPtr)
                                }
                                finalScore = prevPtr[n]
                            }
                        }
                    }
                }
            }
        }
        guard !cancelled, finalScore > negInf else { return nil }
        var tokenFrames = [Int](repeating: -1, count: n)
        var skippedLines: [Int] = []
        var j = n
        var t = frames - 1
        var total: Double = 0
        var placed = 0
        while j > 0 {
            guard t >= 0 else { return nil }
            let k = rangeByEnd[j]
            if k >= 0, skipped[t * rangeCount + k] {
                skippedLines.append(k)
                j = ranges[k].lowerBound
                continue
            }
            if moved[t * strideN + j] {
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

    /// Computes the average log-probability per line from the CTC emissions and aligned token frames.
    nonisolated static func computePerLineScores(
        words: [AlignWord],
        tokens: [Int],
        tokenFrames: [Int],
        emissions: [Float],
        classes: Int
    ) -> [Int: Double] {
        var sumByLine: [Int: Double] = [:]
        var countByLine: [Int: Int] = [:]
        var cursor = 0
        for word in words {
            for offset in 0..<word.tokens.count {
                let idx = cursor + offset
                guard idx < tokenFrames.count, idx < tokens.count else { continue }
                let frame = tokenFrames[idx]
                guard frame >= 0 else { continue }
                let emissionIdx = frame * classes + tokens[idx]
                guard emissionIdx >= 0, emissionIdx < emissions.count else { continue }
                sumByLine[word.line, default: 0] += Double(emissions[emissionIdx])
                countByLine[word.line, default: 0] += 1
            }
            cursor += word.tokens.count
        }
        var scores: [Int: Double] = [:]
        for (lineIdx, sum) in sumByLine {
            if let count = countByLine[lineIdx], count > 0 {
                scores[lineIdx] = sum / Double(count)
            }
        }
        return scores
    }

    /// Moves every line and word to the aligned times. Words with no letters (numbers, symbols) sit between their
    /// neighbours; a line ends where the next one starts, at most 1.5 s after its last word.
    /// If the aligner reports a poor fit for a line (skipped or per-line log-prob below threshold), keep the
    /// downloaded line time for that line rather than a bad word time.
    nonisolated static func applyTimings(
        to lyrics: ResolvedTrackLyrics,
        words: [AlignWord],
        tokenFrames: [Int],
        lineScores: [Int: Double]? = nil
    ) -> ResolvedTrackLyrics {
        let songLines = lyrics.lines.filter { !$0.isInstrumentalBreak && !$0.isSpokenDialogue }
        var starts = [Double?](repeating: nil, count: words.count)
        var ends = [Double?](repeating: nil, count: words.count)
        var cursor = 0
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
        var wordIndicesByLine = [[Int]](repeating: [], count: songLines.count)
        for (i, word) in words.enumerated() where word.line >= 0 && word.line < songLines.count {
            wordIndicesByLine[word.line].append(i)
        }
        let tempo = max(0.25, lyrics.tempoScale)
        let offset = lyrics.syncedOffsetSeconds
        var lines: [SyncedLyricLine] = []
        lines.reserveCapacity(songLines.count)
        for (lineIndex, line) in songLines.enumerated() {
            let wasSkipped = linesWithLetters.contains(lineIndex) && !placedLines.contains(lineIndex)
            let hasPoorFit = lineScores?[lineIndex].map { $0 < Self.minimumLineAverageLogProb } ?? false
            if wasSkipped || hasPoorFit {
                if lyrics.isTimeSynced, line.startTime >= 0 {
                    // Convert downloaded lyric-space timing into raw audio time before resetting
                    // syncedOffsetSeconds/tempoScale to 0/1.0 so fallback lines never shift out of sync.
                    let adjustedStart = max(0, (line.startTime - offset) / tempo)
                    let adjustedEnd = max(adjustedStart, (max(line.startTime, line.endTime) - offset) / tempo)
                    lines.append(SyncedLyricLine(
                        id: line.id,
                        startTime: adjustedStart,
                        endTime: adjustedEnd,
                        text: line.text,
                        words: [],
                        isInstrumentalBreak: false,
                        hasNativeWordTimings: false,
                        isSpokenDialogue: false,
                        isUnsure: line.isUnsure
                    ))
                }
                continue
            }
            let wordIdx = wordIndicesByLine[lineIndex]
            guard let firstIdx = wordIdx.first, let lastIdx = wordIdx.last,
                  let lineStart = starts[firstIdx], let lastEnd = ends[lastIdx] else {
                continue
            }
            let timedWords = wordIdx.map { i in
                let w = words[i]
                return LyricWordTiming(
                    id: w.existingID ?? UUID(),
                    text: w.text,
                    startTime: starts[i] ?? lineStart,
                    endTime: max(starts[i] ?? lineStart, ends[i] ?? lastEnd),
                    hasTrailingSpace: w.hasTrailingSpace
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
                isSpokenDialogue: false,
                isUnsure: line.isUnsure
            ))
        }
        for i in lines.indices.dropLast() {
            let lastWordEnd = lines[i].endTime
            let next = lines[i + 1].startTime
            if next >= lines[i].startTime {
                lines[i].endTime = max(lastWordEnd, min(next, lastWordEnd + 1.5))
            }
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
            lyricsModelVersion: lyrics.lyricsModelVersion,
            alignerVersion: Self.currentAlignerVersion,
            matchScore: lyrics.matchScore,
            usedWhisperText: lyrics.usedWhisperText,
            heardByModel: lyrics.heardByModel,
            audioFileSize: lyrics.audioFileSize,
            audioFileModTime: lyrics.audioFileModTime,
            lines: lines
        )
    }

    nonisolated static func log(_ line: String) {
        logger.notice("\(line, privacy: .public)")
        DebugLogBuffer.shared.append(line)
    }
}

/// Downloads the 631 MB word-timing (`ForcedAligner`) model files using an iOS background `URLSession`,
/// so locking the phone or switching apps mid-download never restarts `weight.bin` from 0%.
/// Completed files are moved atomically into `AlignerModels/<fileStem>.mlpackage/...`, even when
/// iOS relaunches the app in the background after termination.
final class ForcedAlignerBackgroundDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let sessionIdentifier = "com.personal.musicplayer.aligner.bg"
    static let shared = ForcedAlignerBackgroundDownloader()

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
        let progress: @Sendable (Double) -> Void
    }

    private struct QueuedStarter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    private let lock = NSLock()
    private var _backgroundEventsCompletionHandler: (() -> Void)?
    private var activeVersion: String?
    private var pending: Set<String> = []
    private var expectedBytes: [String: Int64] = [:]
    private var writtenBytes: [String: Int64] = [:]
    private var doneBytes: Int64 = 0
    private var totalBytes: Int64 = 0
    private var failed = false
    private var lastReportedFraction = -1.0
    private var waiters: [Waiter] = []
    private var queuedStarters: [QueuedStarter] = []

    /// Set by `AppDelegate` when iOS wakes the app for finished background downloads.
    var backgroundEventsCompletionHandler: (() -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _backgroundEventsCompletionHandler
        }
        set {
            lock.lock()
            _backgroundEventsCompletionHandler = newValue
            lock.unlock()
        }
    }

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.waitsForConnectivity = true
        config.allowsCellularAccess = true
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private override init() {}

    /// Re-creates / re-attaches to the background `URLSession` on launch so iOS delivers in-flight downloads.
    func reconnect() {
        _ = session
    }

    /// Stores the system background URLSession completion handler and reconnects the session.
    func handleBackgroundSessionEvents(completionHandler: @escaping () -> Void) {
        backgroundEventsCompletionHandler = completionHandler
        reconnect()
    }

    var hasActiveDownload: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeVersion != nil
    }

    func isDownloading(version: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeVersion == version
    }

    /// Resolves the destination file inside `AlignerModels/<fileStem>.mlpackage/...` for a background task,
    /// working reliably even if iOS relaunched the app after termination.
    static func destination(for task: URLSessionTask) -> URL? {
        if let desc = task.taskDescription, let sep = desc.firstIndex(of: "|") {
            let fileStem = String(desc[..<sep])
            let relativePath = String(desc[desc.index(after: sep)...])
            let parts = relativePath.split(separator: "/").map(String.init)
            if !fileStem.isEmpty,
               !fileStem.contains("/"),
               !fileStem.contains(".."),
               !relativePath.isEmpty,
               !relativePath.hasPrefix("/"),
               !parts.isEmpty,
               !parts.contains("..") {
                var dest = ForcedAligner.modelsFolder.appendingPathComponent(fileStem + ".mlpackage", isDirectory: true)
                for part in parts {
                    dest.appendPathComponent(part)
                }
                return dest
            }
        }
        guard let urlString = task.originalRequest?.url?.absoluteString else { return nil }
        for source in [ForcedAligner.Source.wanted, ForcedAligner.Source.stock] {
            for file in source.files where source.baseURL + file.path == urlString {
                return source.packageURL.appendingPathComponent(file.path)
            }
        }
        return nil
    }

    /// Downloads every missing file of `source` via the background `URLSession`, coalescing concurrent callers
    /// and re-attaching to any already-running background task without restarting from 0%.
    func download(source: ForcedAligner.Source, progress: @escaping @Sendable (Double) -> Void) async -> Bool {
        guard !Task.isCancelled else { return false }
        if source.arePackageFilesComplete {
            progress(1)
            return true
        }

        enum SlotAction {
            case start
            case join
            case waitForOther
        }

        while true {
            if Task.isCancelled { return false }
            let action: SlotAction = {
                lock.lock()
                defer { lock.unlock() }
                if activeVersion == nil {
                    activeVersion = source.version
                    return .start
                } else if activeVersion == source.version {
                    return .join
                } else {
                    return .waitForOther
                }
            }()

            switch action {
            case .start:
                let tasks = await withCheckedContinuation { (cont: CheckedContinuation<[URLSessionTask], Never>) in
                    session.getAllTasks { cont.resume(returning: $0) }
                }
                var alreadyRunningBytes: [String: Int64] = [:]
                for task in tasks {
                    guard let key = task.originalRequest?.url?.absoluteString else { continue }
                    if task.state == .suspended {
                        task.resume()
                        alreadyRunningBytes[key] = max(0, task.countOfBytesReceived)
                    } else if task.state == .running {
                        alreadyRunningBytes[key] = max(0, task.countOfBytesReceived)
                    }
                }

                let waiterID = UUID()
                return await withTaskCancellationHandler {
                    await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                        lock.lock()
                        if Task.isCancelled {
                            if waiters.isEmpty {
                                activeVersion = nil
                                let starters = queuedStarters
                                queuedStarters.removeAll()
                                lock.unlock()
                                for starter in starters { starter.continuation.resume() }
                                cont.resume(returning: false)
                                return
                            }
                            let (toStart, immediateResult) = setupPendingLocked(
                                source: source,
                                alreadyRunningBytes: alreadyRunningBytes
                            )
                            lock.unlock()
                            cont.resume(returning: false)
                            if let immediateResult {
                                finish(success: immediateResult)
                            } else {
                                reportProgress(force: true)
                                startDownloadTasks(toStart)
                            }
                            return
                        }

                        waiters.append(Waiter(id: waiterID, continuation: cont, progress: progress))
                        let (toStart, immediateResult) = setupPendingLocked(
                            source: source,
                            alreadyRunningBytes: alreadyRunningBytes
                        )
                        lock.unlock()

                        if let immediateResult {
                            finish(success: immediateResult)
                            return
                        }
                        reportProgress(force: true)
                        startDownloadTasks(toStart)
                    }
                } onCancel: { [weak self] in
                    self?.cancelWaiter(id: waiterID)
                }

            case .join:
                let ok = await joinActiveDownload(version: source.version, progress: progress)
                if ok { return true }
                if !Task.isCancelled, source.arePackageFilesComplete {
                    progress(1)
                    return true
                }
                return false

            case .waitForOther:
                await waitForActiveDownloadToFinish()
            }
        }
    }

    private func startDownloadTasks(_ entries: [(url: URL, taskDescription: String)]) {
        for entry in entries {
            let task = session.downloadTask(with: ModelCatalog.request(for: entry.url))
            task.taskDescription = entry.taskDescription
            task.resume()
        }
    }

    /// Must be called while holding `lock`. Re-checks disk sizes before populating `pending` so files that
    /// completed while waiting on `getAllTasks` are never queued forever.
    private func setupPendingLocked(
        source: ForcedAligner.Source,
        alreadyRunningBytes: [String: Int64]
    ) -> (toStart: [(url: URL, taskDescription: String)], immediateResult: Bool?) {
        let total = max(Int64(1), source.files.reduce(Int64(0)) { $0 + max(0, $1.bytes) })
        var alreadyDoneBytes: Int64 = 0
        var missingFiles: [ModelCatalog.PackageFile] = []
        for file in source.files {
            let dest = source.packageURL.appendingPathComponent(file.path)
            if let have = ForcedAligner.Source.fileSize(at: dest),
               (file.bytes > 0 ? have == file.bytes : have > 0) {
                alreadyDoneBytes += max(0, file.bytes)
            } else {
                missingFiles.append(file)
            }
        }
        if missingFiles.isEmpty {
            return ([], true)
        }

        failed = false
        lastReportedFraction = -1
        totalBytes = total
        doneBytes = max(0, alreadyDoneBytes)
        pending = []
        writtenBytes = [:]
        expectedBytes = [:]

        var toStart: [(url: URL, taskDescription: String)] = []
        for file in missingFiles {
            guard let url = URL(string: source.baseURL + file.path) else {
                return ([], false)
            }
            let key = url.absoluteString
            pending.insert(key)
            expectedBytes[key] = max(0, file.bytes)
            if let inFlightBytes = alreadyRunningBytes[key] {
                writtenBytes[key] = inFlightBytes
            } else {
                toStart.append((url: url, taskDescription: "\(source.fileStem)|\(file.path)"))
            }
        }
        if pending.isEmpty {
            return ([], false)
        }
        return (toStart, nil)
    }

    private func joinActiveDownload(version: String, progress: @escaping @Sendable (Double) -> Void) async -> Bool {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if Task.isCancelled || activeVersion != version {
                    lock.unlock()
                    cont.resume(returning: false)
                    return
                }
                waiters.append(Waiter(id: waiterID, continuation: cont, progress: progress))
                let currentFraction = currentFractionLocked()
                lock.unlock()
                if currentFraction > 0 {
                    progress(currentFraction)
                }
            }
        } onCancel: { [weak self] in
            self?.cancelWaiter(id: waiterID)
        }
    }

    private func waitForActiveDownloadToFinish() async {
        let starterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                lock.lock()
                if Task.isCancelled || activeVersion == nil {
                    lock.unlock()
                    cont.resume()
                    return
                }
                queuedStarters.append(QueuedStarter(id: starterID, continuation: cont))
                lock.unlock()
            }
        } onCancel: { [weak self] in
            self?.cancelQueuedStarter(id: starterID)
        }
    }

    private func cancelWaiter(id: UUID) {
        lock.lock()
        guard let idx = waiters.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        let removed = waiters.remove(at: idx)
        lock.unlock()
        removed.continuation.resume(returning: false)
    }

    private func cancelQueuedStarter(id: UUID) {
        lock.lock()
        guard let idx = queuedStarters.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        let removed = queuedStarters.remove(at: idx)
        lock.unlock()
        removed.continuation.resume()
    }

    private func currentFractionLocked() -> Double {
        let written = writtenBytes.values.reduce(0, +)
        return min(1, max(0, Double(doneBytes + written) / Double(max(1, totalBytes))))
    }

    private func reportProgress(force: Bool = false) {
        lock.lock()
        let fraction = currentFractionLocked()
        let shouldReport = force || fraction - lastReportedFraction >= 0.005 || fraction >= 1
        if shouldReport { lastReportedFraction = fraction }
        let handlers = waiters.map(\.progress)
        lock.unlock()
        if shouldReport {
            for handler in handlers { handler(fraction) }
        }
    }

    private func finish(success: Bool) {
        lock.lock()
        let currentWaiters = waiters
        waiters.removeAll()
        let starters = queuedStarters
        queuedStarters.removeAll()
        activeVersion = nil
        pending.removeAll()
        writtenBytes.removeAll()
        expectedBytes.removeAll()
        lock.unlock()
        if success {
            for waiter in currentWaiters { waiter.progress(1) }
        }
        for waiter in currentWaiters { waiter.continuation.resume(returning: success) }
        for starter in starters { starter.continuation.resume() }
    }

    @discardableResult
    private func markDone(_ key: String, success: Bool) -> Bool {
        lock.lock()
        guard pending.contains(key) else {
            lock.unlock()
            return false
        }
        pending.remove(key)
        writtenBytes[key] = nil
        if success {
            doneBytes += expectedBytes[key] ?? 0
        } else {
            failed = true
        }
        let allDone = pending.isEmpty
        let anyFailed = failed
        lock.unlock()
        reportProgress()
        if allDone { finish(success: !anyFailed) }
        return true
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let url = downloadTask.originalRequest?.url else { return }
        let key = url.absoluteString
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status),
              let dest = Self.destination(for: downloadTask) else {
            ForcedAligner.log("MJRM alignModel background download bad response status=\(status) file=\(url.lastPathComponent)")
            markDone(key, success: false)
            return
        }
        // Temporary file is deleted as soon as this delegate method returns; stage + move atomically now.
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let staged = dest.deletingLastPathComponent()
                .appendingPathComponent(".\(dest.lastPathComponent).\(UUID().uuidString).tmp")
            defer { try? fm.removeItem(at: staged) }
            try fm.moveItem(at: location, to: staged)
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: staged)
            } else {
                try fm.moveItem(at: staged, to: dest)
            }
            let wasTracked = markDone(key, success: true)
            if !wasTracked {
                let wanted = ForcedAligner.Source.wanted
                if wanted.arePackageFilesComplete && !wanted.isSetUp {
                    ForcedAligner.publish(.downloaded, fraction: 1)
                }
            }
        } catch {
            ForcedAligner.log("MJRM alignModel background move failed file=\(dest.lastPathComponent) error=\(String(describing: error).prefix(200))")
            markDone(key, success: false)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let key = downloadTask.originalRequest?.url?.absoluteString else { return }
        lock.lock()
        let tracked = pending.contains(key)
        if tracked { writtenBytes[key] = max(0, totalBytesWritten) }
        lock.unlock()
        if tracked { reportProgress() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let key = task.originalRequest?.url?.absoluteString else { return }
        ForcedAligner.log("MJRM alignModel background download failed error=\(String(describing: error).prefix(200))")
        markDone(key, success: false)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let handler: (() -> Void)? = {
            lock.lock()
            defer { lock.unlock() }
            let current = _backgroundEventsCompletionHandler
            _backgroundEventsCompletionHandler = nil
            return current
        }()
        if let handler {
            DispatchQueue.main.async {
                handler()
            }
        }
    }
}
