import Accelerate
import AVFoundation
import CoreML
import Foundation
import UIKit
import os

/// Short-time Fourier transform matching `torch.stft`/`torch.istft` (periodic Hann window, `center=True` with
/// reflect padding, unnormalized), which is what the vocal-separation model was trained with.
final class MDXSpectrogram: @unchecked Sendable {
    let nFFT: Int
    let hop: Int
    let window: [Float]
    private let forward: OpaquePointer
    private let inverse: OpaquePointer

    /// Any length vDSP's real DFT supports (f·2ⁿ with f in 1, 3, 5, 15), e.g. 4096 or 6144.
    init?(nFFT: Int = 4096, hop: Int = 1024) {
        guard nFFT >= 32, nFFT % 2 == 0,
              let forward = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(nFFT), .FORWARD),
              let inverse = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(nFFT), .INVERSE) else {
            return nil
        }
        self.nFFT = nFFT
        self.hop = hop
        self.forward = forward
        self.inverse = inverse
        self.window = (0..<nFFT).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(nFFT)) }
    }

    deinit {
        vDSP_DFT_DestroySetup(forward)
        vDSP_DFT_DestroySetup(inverse)
    }

    var bins: Int { nFFT / 2 + 1 }

    func frameCount(forLength length: Int) -> Int {
        1 + length / hop
    }

    /// Returns real and imaginary parts laid out `[bin * frames + frame]` for bins 0...nFFT/2.
    func stft(_ x: [Float]) -> (re: [Float], im: [Float], frames: Int) {
        let pad = nFFT / 2
        let padded = Self.reflectPad(x, pad: pad)
        let frames = 1 + (padded.count - nFFT) / hop
        let half = nFFT / 2
        var re = [Float](repeating: 0, count: bins * frames)
        var im = [Float](repeating: 0, count: bins * frames)
        var frame = [Float](repeating: 0, count: nFFT)
        var evens = [Float](repeating: 0, count: half)
        var odds = [Float](repeating: 0, count: half)
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        for t in 0..<frames {
            let start = t * hop
            padded.withUnsafeBufferPointer { src in
                vDSP_vmul(src.baseAddress! + start, 1, window, 1, &frame, 1, vDSP_Length(nFFT))
            }
            evens.withUnsafeMutableBufferPointer { ep in
                odds.withUnsafeMutableBufferPointer { op in
                    var split = DSPSplitComplex(realp: ep.baseAddress!, imagp: op.baseAddress!)
                    frame.withUnsafeBufferPointer { fp in
                        fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                        }
                    }
                }
            }
            vDSP_DFT_Execute(forward, evens, odds, &real, &imag)
            // vDSP's real FFT is scaled by 2 and packs the Nyquist bin into imag[0].
            re[t] = real[0] * 0.5
            im[t] = 0
            re[half * frames + t] = imag[0] * 0.5
            im[half * frames + t] = 0
            for k in 1..<half {
                re[k * frames + t] = real[k] * 0.5
                im[k * frames + t] = imag[k] * 0.5
            }
        }
        return (re, im, frames)
    }

    /// Inverse of `stft`, returning exactly `length` samples.
    func istft(re: [Float], im: [Float], frames: Int, length: Int) -> [Float] {
        let pad = nFFT / 2
        let half = nFFT / 2
        let total = nFFT + hop * (frames - 1)
        var output = [Float](repeating: 0, count: total)
        var envelope = [Float](repeating: 0, count: total)
        var windowSquared = [Float](repeating: 0, count: nFFT)
        vDSP_vsq(window, 1, &windowSquared, 1, vDSP_Length(nFFT))
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var evens = [Float](repeating: 0, count: half)
        var odds = [Float](repeating: 0, count: half)
        var frame = [Float](repeating: 0, count: nFFT)
        var scale = 1 / Float(nFFT)
        for t in 0..<frames {
            real[0] = re[t]
            imag[0] = re[half * frames + t]
            for k in 1..<half {
                real[k] = re[k * frames + t]
                imag[k] = im[k * frames + t]
            }
            vDSP_DFT_Execute(inverse, real, imag, &evens, &odds)
            evens.withUnsafeMutableBufferPointer { ep in
                odds.withUnsafeMutableBufferPointer { op in
                    var split = DSPSplitComplex(realp: ep.baseAddress!, imagp: op.baseAddress!)
                    frame.withUnsafeMutableBufferPointer { fp in
                        fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                            vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(half))
                        }
                    }
                }
            }
            frame.withUnsafeMutableBufferPointer { fp in
                let p = fp.baseAddress!
                vDSP_vsmul(p, 1, &scale, p, 1, vDSP_Length(nFFT))
                vDSP_vmul(p, 1, window, 1, p, 1, vDSP_Length(nFFT))
            }
            let start = t * hop
            output.withUnsafeMutableBufferPointer { op in
                vDSP_vadd(op.baseAddress! + start, 1, frame, 1, op.baseAddress! + start, 1, vDSP_Length(nFFT))
            }
            envelope.withUnsafeMutableBufferPointer { ep in
                vDSP_vadd(ep.baseAddress! + start, 1, windowSquared, 1, ep.baseAddress! + start, 1, vDSP_Length(nFFT))
            }
        }
        var result = [Float](repeating: 0, count: length)
        for i in 0..<length {
            let j = i + pad
            guard j < total else { break }
            let e = envelope[j]
            result[i] = e > 1e-8 ? output[j] / e : 0
        }
        return result
    }

    static func reflectPad(_ x: [Float], pad: Int) -> [Float] {
        let n = x.count
        guard n > 1 else { return [Float](repeating: x.first ?? 0, count: n + 2 * pad) }
        var out = [Float](repeating: 0, count: n + 2 * pad)
        for i in 0..<pad {
            out[pad - 1 - i] = x[min(n - 1, i + 1)]
            out[pad + n + i] = x[max(0, n - 2 - i)]
        }
        for i in 0..<n { out[pad + i] = x[i] }
        return out
    }
}

/// Pulls the singing out of a song before the speech model listens, using an on-device model (UVR MDX-Net Voc FT,
/// the most accurate vocal model of the set, MIT licensed, about 33 MB, downloaded once). Beats, bass and effects
/// that the speech model used to "hear" as words are mostly removed, so transcription and lyric timing are cleaner.
actor VocalSeparator {
    static let shared = VocalSeparator()

    static let sampleRate: Double = 44_100
    static let nFFT = 6144
    static let hop = 1024
    static let dimF = 3072
    static let dimT = 256
    static let chunkSize = hop * (dimT - 1)
    static let trim = nFFT / 2
    static var generatedPerChunk: Int { chunkSize - 2 * trim }

    private static let logger = Logger(subsystem: "com.personal.musicplayer.offline", category: "VocalSeparator")
    private static let excludedBackupLock = OSAllocatedUnfairLock(initialState: false)
    private static let backgroundStateLock = OSAllocatedUnfairLock(initialState: false)
    private static let verifiedReadyKey = "musejrm.vocal.verifiedReady.v1"
    private static let repoBase = "https://huggingface.co/gyoom/UVR-MDX-CoreML/resolve/main/UVR-MDX-NET-Voc_FT.mlpackage/"
    private static let packageFiles = [
        "Manifest.json",
        "Data/com.apple.CoreML/model.mlmodel",
        "Data/com.apple.CoreML/weights/weight.bin"
    ]

    private var model: MLModel?
    private var loadTask: Task<MLModel?, Never>?
    private var lastFailure: Date?
    private var activeSeparations = 0
    private var hasVerifiedReady = false
    private var memoryWarningObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { _ in
            Task { await VocalSeparator.shared.handleMemoryWarning() }
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { _ in
            VocalSeparator.setAppInBackground(true)
            guard !BGProcessingMLAllowance.isActive else { return }
            Task { await VocalSeparator.shared.handleDidEnterBackground() }
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: nil
        ) { _ in
            VocalSeparator.setAppInBackground(false)
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: nil
        ) { _ in
            VocalSeparator.setAppInBackground(false)
        }
    }

    nonisolated private static func setAppInBackground(_ isBackground: Bool) {
        backgroundStateLock.withLock { $0 = isBackground }
    }

    nonisolated private static func shouldAbortForBackgroundOrThermal() -> Bool {
        if ProcessInfo.processInfo.thermalState == .critical {
            return true
        }
        let isBackground = backgroundStateLock.withLock { $0 }
        return isBackground && !BGProcessingMLAllowance.isActive
    }

    private func handleDidEnterBackground() {
        guard !BGProcessingMLAllowance.isActive else { return }
        loadTask?.cancel()
        for (_, running) in inFlight {
            running.task.cancel()
        }
        inFlight.removeAll()
        releaseModelIfIdle()
    }

    private func handleMemoryWarning() {
        clearCache()
        if activeSeparations == 0 && loadTask == nil && model != nil {
            model = nil
            Self.publish(hasVerifiedReady ? .ready : .downloaded, fraction: 1)
            Self.logger.notice("MJRM vocalModel released on memory warning")
            DebugLogBuffer.shared.append("MJRM vocalModel released on memory warning")
        }
    }

    /// Drops cached 16 kHz separated vocals from RAM (e.g. after finishing alignment for a song).
    func clearCache() {
        recentVocals.removeAll()
    }

    /// Releases the loaded CoreML vocal separation model when no separation is active.
    func releaseModelIfIdle() {
        guard activeSeparations == 0, loadTask == nil, model != nil else { return }
        model = nil
        Self.publish(hasVerifiedReady ? .ready : .downloaded, fraction: 1)
        Self.logger.notice("MJRM vocalModel released while idle")
        DebugLogBuffer.shared.append("MJRM vocalModel released while idle")
    }

    static var modelsFolder: URL {
        var dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VocalModels", isDirectory: true)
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

    private static var packageURL: URL { modelsFolder.appendingPathComponent("UVR-MDX-NET-Voc_FT.mlpackage", isDirectory: true) }
    private static var compiledURL: URL { modelsFolder.appendingPathComponent("UVR-MDX-NET-Voc_FT.mlmodelc", isDirectory: true) }

    nonisolated private static var isCompiledModelPresent: Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: compiledURL.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let hasCoreMLData = ((try? fm.attributesOfItem(atPath: compiledURL.appendingPathComponent("coremldata.bin").path)[.size] as? NSNumber)?.int64Value ?? 0) > 0
        let hasModelMIL = ((try? fm.attributesOfItem(atPath: compiledURL.appendingPathComponent("model.mil").path)[.size] as? NSNumber)?.int64Value ?? 0) > 0
        return hasCoreMLData || hasModelMIL
    }

    nonisolated private static var arePackageFilesPresent: Bool {
        let fm = FileManager.default
        return packageFiles.allSatisfy { file in
            let dest = packageURL.appendingPathComponent(file)
            return ((try? fm.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value ?? 0) > 0
        }
    }

    nonisolated static var isVerifiedReadyOnDisk: Bool {
        isCompiledModelPresent && UserDefaults.standard.bool(forKey: verifiedReadyKey)
    }

    /// Shows the separator's state in Settings under the speech model, and logs changes.
    nonisolated static func publish(_ phase: SpeechModelStatus.Phase, fraction: Double? = nil) {
        Task { @MainActor in
            let status = SpeechModelStatus.shared
            let oldPhase = status.separatorPhase
            status.separatorPhase = phase
            if let fraction { status.separatorFraction = min(1, max(0, fraction)) }
            if phase != oldPhase {
                BackgroundWorkCoordinator.shared.refreshBackgroundState()
                let line = "MJRM vocalModel=\(String(describing: phase))"
                VocalSeparator.logger.notice("\(line, privacy: .public)")
                DebugLogBuffer.shared.append(line)
            }
        }
    }

    /// Download progress; ignored once the download has finished so a late update can't move the state back.
    nonisolated static func publishProgress(_ fraction: Double) {
        Task { @MainActor in
            let status = SpeechModelStatus.shared
            if status.separatorPhase == .downloading { status.separatorFraction = min(1, max(0, fraction)) }
        }
    }

    /// Updates Settings without loading anything.
    func refreshStatus() {
        let onDisk = Self.isCompiledModelPresent
        let verifiedOnDisk = Self.isVerifiedReadyOnDisk
        if model != nil || ((hasVerifiedReady || verifiedOnDisk) && onDisk) {
            if verifiedOnDisk { hasVerifiedReady = true }
            Self.publish(.ready, fraction: 1)
        } else if loadTask != nil {
            return
        } else if onDisk || Self.arePackageFilesPresent {
            Self.publish(.downloaded, fraction: 1)
        } else if lastFailure != nil {
            Self.publish(.failed)
        } else {
            Self.publish(.notDownloaded, fraction: 0)
        }
    }

    /// Downloads (once) and loads the separation model. Returns nil when it isn't available; callers then use the
    /// unseparated audio exactly as before. `retryNow` skips the wait after a recent failure (the Try Again button).
    func loadedModel(allowDownload: Bool = true, retryNow: Bool = false) async -> MLModel? {
        if let model { return model }
        if let loadTask { return await loadTask.value }
        if !retryNow, let lastFailure, Date().timeIntervalSince(lastFailure) < 300 { return nil }
        let alreadyVerifiedInMem = hasVerifiedReady
        let task = Task<MLModel?, Never> {
            let fm = FileManager.default
            let neededCompile = !Self.isCompiledModelPresent
            if neededCompile {
                guard allowDownload else { return nil }
                if !Self.arePackageFilesPresent {
                    Self.publish(.downloading, fraction: 0)
                    guard await Self.downloadPackage() else { return nil }
                }
                Self.publish(.preparing, fraction: 1)
                let compiled: URL
                do {
                    compiled = try await MLModel.compileModel(at: Self.packageURL)
                } catch {
                    let msg = "MJRM vocalModel compileModel failed error=\(String(describing: error).prefix(200))"
                    Self.logger.notice("\(msg, privacy: .public)")
                    DebugLogBuffer.shared.append(msg)
                    return nil
                }
                let stagingURL = Self.modelsFolder.appendingPathComponent(".UVR-MDX-NET-Voc_FT.\(UUID().uuidString).mlmodelc.tmp", isDirectory: true)
                defer { try? fm.removeItem(at: stagingURL) }
                do {
                    try fm.moveItem(at: compiled, to: stagingURL)
                    if fm.fileExists(atPath: Self.compiledURL.path) {
                        _ = try fm.replaceItemAt(Self.compiledURL, withItemAt: stagingURL)
                    } else {
                        try fm.moveItem(at: stagingURL, to: Self.compiledURL)
                    }
                } catch {
                    let msg = "MJRM vocalModel moveItem failed error=\(String(describing: error).prefix(200))"
                    Self.logger.notice("\(msg, privacy: .public)")
                    DebugLogBuffer.shared.append(msg)
                    try? fm.removeItem(at: compiled)
                    return nil
                }
                try? fm.removeItem(at: Self.packageURL)
            }
            if !neededCompile && !alreadyVerifiedInMem && !Self.isVerifiedReadyOnDisk {
                Self.publish(.preparing, fraction: 1)
            }
            let config = MLModelConfiguration()
            // Not the graphics chip: iOS blocks it in the background, and songs are separated on the home screen too.
            config.computeUnits = .cpuAndNeuralEngine
            return try? MLModel(contentsOf: Self.compiledURL, configuration: config)
        }
        loadTask = task
        let loaded = await task.value
        loadTask = nil
        if let loaded {
            model = loaded
            hasVerifiedReady = true
            lastFailure = nil
            UserDefaults.standard.set(true, forKey: Self.verifiedReadyKey)
            Self.publish(.ready, fraction: 1)
        } else {
            lastFailure = Date()
            Self.publish(.failed)
        }
        return loaded
    }

    private static func downloadPackage() async -> Bool {
        let fm = FileManager.default
        for file in packageFiles {
            let dest = packageURL.appendingPathComponent(file)
            if fm.fileExists(atPath: dest.path) { continue }
            // The weights are almost all of the download, so their progress is the bar's progress.
            let reporter = file.hasSuffix("weight.bin") ? DownloadProgressReporter(onProgress: { VocalSeparator.publishProgress($0) }) : nil
            guard let url = URL(string: repoBase + file),
                  let fetched = try? await URLSession.shared.download(from: url, delegate: reporter),
                  (fetched.1 as? HTTPURLResponse)?.statusCode == 200 else {
                return false
            }
            let temp = fetched.0
            do {
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.moveItem(at: temp, to: dest)
            } catch {
                return false
            }
        }
        return true
    }

    /// Longest stretch separated at once; longer files (mixes, full albums) are listened to unseparated to keep
    /// memory low.
    static let maxSeparatedSeconds: Double = 8 * 60

    private static let measured = OSAllocatedUnfairLock(initialState: [String: Double]())

    /// How long the song really is, or 0 if it can't be read. Some downloaded .m4a files claim twice their length,
    /// which made a 5-minute song look too long to separate or time. Only a length over the limit is checked, by
    /// reading the file through.
    nonisolated static func songSeconds(of url: URL) async -> Double {
        let key = cacheKey(for: url)
        if let key, let known = measured.withLock({ $0[key] }) { return known }
        let asset = AVURLAsset(url: url)
        guard let claimed = try? await asset.load(.duration).seconds, claimed.isFinite, claimed > 0 else { return 0 }
        guard claimed > maxSeparatedSeconds, claimed <= maxSeparatedSeconds * 2.1 else {
            if let key {
                measured.withLock { dict in
                    if dict.count >= 256 { dict.removeAll(keepingCapacity: true) }
                    dict[key] = claimed
                }
            }
            return claimed
        }
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return claimed }
        let rate = 8_000.0
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return claimed }
        reader.add(output)
        guard reader.startReading() else { return claimed }
        var frames = 0
        while let buffer = output.copyNextSampleBuffer() { frames += CMSampleBufferGetNumSamples(buffer) }
        guard reader.status == .completed, frames > 0 else { return claimed }
        let real = min(claimed, Double(frames) / rate)
        if let key {
            measured.withLock { dict in
                if dict.count >= 256 { dict.removeAll(keepingCapacity: true) }
                dict[key] = real
            }
        }
        return real
    }

    /// Returns already-cached 16 kHz mono vocals for `fileURL` without starting a new separation.
    func cachedVocals16k(for fileURL: URL) -> [Float]? {
        guard let key = Self.cacheKey(for: fileURL), let cached = recentVocals[key], cached.isWholeSong else { return nil }
        recentVocals[key]?.usedAt = Date()
        return cached.vocals
    }

    /// The vocals of `fileURL` (first `maxSeconds`), mono at 16 kHz for the speech model, or nil if separation
    /// isn't available. Pass `cacheKeyURL` when `fileURL` is a temporary transcoded copy (e.g. `.webm` → `.m4a`)
    /// so Whisper and ForcedAligner share the same cached separation. Pass `capToMaxSeconds: true` for short
    /// ID-only callers so they don't separate the whole song.
    func vocals16k(
        from fileURL: URL,
        maxSeconds: Double,
        cacheKeyURL: URL? = nil,
        capToMaxSeconds: Bool = false
    ) async -> [Float]? {
        guard AppSettings.isLyricAnalysisEnabled else { return nil }
        guard !Task.isCancelled else { return nil }
        let isBackground = await MainActor.run { UIApplication.shared.applicationState == .background }
        Self.setAppInBackground(isBackground)
        guard !(isBackground && !BGProcessingMLAllowance.isActive),
              ProcessInfo.processInfo.thermalState != .critical else {
            return nil
        }
        guard let model = await loadedModel() else { return nil }
        guard !Task.isCancelled, !Self.shouldAbortForBackgroundOrThermal() else { return nil }
        let duration = await Self.songSeconds(of: fileURL)
        guard duration > 0 else { return nil }
        let wanted = max(0, Int(maxSeconds * 16_000))
        // A song is listened to several times (identifying it, checking lyrics, timing words), often at once. Separate
        // the whole song a single time and hand every caller the part it asked for, unless a short caller explicitly
        // opts into `capToMaxSeconds`.
        if duration <= Self.maxSeparatedSeconds, let key = Self.cacheKey(for: cacheKeyURL ?? fileURL) {
            if let cached = recentVocals[key], cached.isWholeSong || cached.vocals.count >= wanted {
                recentVocals[key]?.usedAt = Date()
                return wanted >= cached.vocals.count ? cached.vocals : Array(cached.vocals.prefix(wanted))
            }
            if capToMaxSeconds, maxSeconds < duration, inFlight[key] == nil {
                guard let partial = await separateNow(fileURL: fileURL, maxSeconds: maxSeconds, model: model) else {
                    return nil
                }
                if recentVocals[key] == nil {
                    if recentVocals.count >= 2, let oldest = recentVocals.min(by: { $0.value.usedAt < $1.value.usedAt })?.key {
                        recentVocals[oldest] = nil
                    }
                    recentVocals[key] = (partial, false, Date())
                }
                return wanted >= partial.count ? partial : Array(partial.prefix(wanted))
            }
            let entry: (task: Task<[Float]?, Never>, refCount: Int)
            if var running = inFlight[key] {
                running.refCount += 1
                inFlight[key] = running
                entry = running
            } else {
                let task = Task { await self.separateNow(fileURL: fileURL, maxSeconds: duration + 1, model: model) }
                entry = (task, 1)
                inFlight[key] = entry
            }
            let vocals = await withTaskCancellationHandler {
                await entry.task.value
            } onCancel: {
                Task { await VocalSeparator.shared.decrementInFlight(key: key) }
            }
            if !Task.isCancelled {
                decrementInFlight(key: key, cancelIfZero: false)
            }
            guard !Task.isCancelled, let vocals else { return nil }
            if recentVocals[key]?.isWholeSong != true {
                if recentVocals[key] == nil, recentVocals.count >= 2,
                   let oldest = recentVocals.min(by: { $0.value.usedAt < $1.value.usedAt })?.key {
                    recentVocals[oldest] = nil
                }
                recentVocals[key] = (vocals, true, Date())
            }
            return wanted >= vocals.count ? vocals : Array(vocals.prefix(wanted))
        }
        guard min(duration, maxSeconds) <= Self.maxSeparatedSeconds else { return nil }
        return await separateNow(fileURL: fileURL, maxSeconds: maxSeconds, model: model)
    }

    private func decrementInFlight(key: String, cancelIfZero: Bool = true) {
        guard var running = inFlight[key] else { return }
        running.refCount -= 1
        if running.refCount <= 0 {
            inFlight[key] = nil
            if cancelIfZero { running.task.cancel() }
        } else {
            inFlight[key] = running
        }
    }

    /// Separated vocals of the most recent songs (16 kHz mono, ~15 MB each), kept in memory only.
    private var recentVocals: [String: (vocals: [Float], isWholeSong: Bool, usedAt: Date)] = [:]
    private var inFlight: [String: (task: Task<[Float]?, Never>, refCount: Int)] = [:]

    static func cacheKey(for url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\(size)|\(Int(modified))"
    }

    private func separateNow(fileURL: URL, maxSeconds: Double, model: MLModel) async -> [Float]? {
        activeSeparations += 1
        defer {
            activeSeparations = max(0, activeSeparations - 1)
            releaseModelIfIdle()
        }
        let started = Date()
        let sampleCount: Int
        let vocals: [Float]?
        do {
            guard let stereo = await Self.readStereo44k(from: fileURL, maxSeconds: maxSeconds), stereo.left.count > Self.nFFT else {
                return nil
            }
            sampleCount = stereo.left.count
            let left = stereo.left
            let right = stereo.right
            let separateTask = Task.detached(priority: Task.currentPriority) {
                Self.separate(left: left, right: right, model: model)
            }
            vocals = await withTaskCancellationHandler {
                await separateTask.value
            } onCancel: {
                separateTask.cancel()
            }
        }
        guard let vocals else { return nil }
        let resampled = Self.resample(vocals, from: Self.sampleRate, to: 16_000)
        let line = String(format: "MJRM separate seconds=%.1f audio=%.1f file=%@",
                          Date().timeIntervalSince(started), Double(sampleCount) / Self.sampleRate,
                          fileURL.lastPathComponent)
        Self.logger.notice("\(line, privacy: .public)")
        DebugLogBuffer.shared.append(line)
        return resampled
    }

    /// Number of model runs needed for `length` samples (each run covers `generatedPerChunk` new samples).
    static func chunkCount(forLength length: Int) -> Int {
        max(1, Int((Double(length) / Double(generatedPerChunk)).rounded(.up)))
    }

    /// Runs the model over the song in chunks the way UVR does: each chunk is padded by `trim` samples on both
    /// sides and only its middle is kept, so chunk edges don't click. Returns mono vocals at 44.1 kHz.
    static func separate(left: [Float], right: [Float], model: MLModel) -> [Float]? {
        guard let spectrogram = MDXSpectrogram(nFFT: nFFT, hop: hop) else { return nil }
        let predict: (MLMultiArray) -> MLMultiArray? = { input in
            guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["input": input]),
                  let result = try? model.prediction(from: provider),
                  let output = result.featureValue(for: "output")?.multiArrayValue else { return nil }
            return output
        }
        return separate(left: left, right: right, predict: predict, spectrogram: spectrogram)
    }

    /// The chunking and packing, with the model passed in so it can be tested with a stand-in.
    /// Pipelines CPU STFT (chunk c+1) and CPU iSTFT (chunk c-1) concurrently with ANE `predict` (chunk c),
    /// and skips silent/near-silent chunks via an RMS gate before CoreML inference.
    static func separate(
        left: [Float],
        right: [Float],
        predict: (MLMultiArray) -> MLMultiArray?,
        spectrogram: MDXSpectrogram
    ) -> [Float]? {
        let length = min(left.count, right.count)
        guard length > 0 else { return nil }
        var peak: Float = 0
        vDSP_maxmgv(left, 1, &peak, vDSP_Length(length))
        var peakR: Float = 0
        vDSP_maxmgv(right, 1, &peakR, vDSP_Length(length))
        peak = max(peak, peakR)
        let gain: Float = peak > 1e-6 ? 1 / peak : 1

        let chunks = chunkCount(forLength: length)
        let planeCount = dimF * dimT
        guard let input0 = try? MLMultiArray(shape: [1, 4, NSNumber(value: dimF), NSNumber(value: dimT)], dataType: .float16),
              let input1 = try? MLMultiArray(shape: [1, 4, NSNumber(value: dimF), NSNumber(value: dimT)], dataType: .float16) else {
            return nil
        }

        enum ChunkPrep {
            case failed
            case silent
            case ready
        }

        final class STFTState: @unchecked Sendable {
            let left: [Float]
            let right: [Float]
            let length: Int
            let gain: Float
            let spectrogram: MDXSpectrogram
            let inputs: [MLMultiArray]
            var segL: [Float]
            var segR: [Float]
            var planes: [Float]
            var results: [ChunkPrep] = [.failed, .failed]

            init(left: [Float], right: [Float], length: Int, gain: Float, spectrogram: MDXSpectrogram, inputs: [MLMultiArray]) {
                self.left = left
                self.right = right
                self.length = length
                self.gain = gain
                self.spectrogram = spectrogram
                self.inputs = inputs
                self.segL = [Float](repeating: 0, count: VocalSeparator.chunkSize)
                self.segR = [Float](repeating: 0, count: VocalSeparator.chunkSize)
                self.planes = [Float](repeating: 0, count: 4 * VocalSeparator.dimF * VocalSeparator.dimT)
            }

            func fillSegment(_ source: [Float], start: Int, into seg: inout [Float]) {
                var zero: Float = 0
                vDSP_vfill(&zero, &seg, 1, vDSP_Length(VocalSeparator.chunkSize))
                let from = max(0, start)
                let to = min(length, start + VocalSeparator.chunkSize)
                let count = to - from
                guard count > 0 else { return }
                var g = gain
                source.withUnsafeBufferPointer { src in
                    seg.withUnsafeMutableBufferPointer { dst in
                        vDSP_vsmul(src.baseAddress! + from, 1, &g, dst.baseAddress! + (from - start), 1, vDSP_Length(count))
                    }
                }
            }

            func prepareChunk(_ c: Int) {
                let slot = c & 1
                let planeCount = VocalSeparator.dimF * VocalSeparator.dimT
                results[slot] = autoreleasepool { () -> ChunkPrep in
                    let start = c * VocalSeparator.generatedPerChunk - VocalSeparator.trim
                    fillSegment(left, start: start, into: &segL)
                    fillSegment(right, start: start, into: &segR)
                    // Cheap RMS silence gate (-60 dB relative to track peak) skips silent intros/outros before STFT + CoreML.
                    var msL: Float = 0
                    var msR: Float = 0
                    vDSP_measqv(segL, 1, &msL, vDSP_Length(VocalSeparator.chunkSize))
                    vDSP_measqv(segR, 1, &msR, vDSP_Length(VocalSeparator.chunkSize))
                    if max(msL, msR) < 1e-6 {
                        return .silent
                    }
                    let specL = spectrogram.stft(segL)
                    let specR = spectrogram.stft(segR)
                    guard specL.frames == VocalSeparator.dimT, specR.frames == VocalSeparator.dimT else {
                        return .failed
                    }
                    // Planes [L_re, L_im, R_re, R_im], each [bin][frame]; the Nyquist bin is dropped.
                    for (plane, source) in [specL.re, specL.im, specR.re, specR.im].enumerated() {
                        source.withUnsafeBufferPointer { sp in
                            planes.withUnsafeMutableBufferPointer { pp in
                                (pp.baseAddress! + plane * planeCount).update(from: sp.baseAddress!, count: planeCount)
                            }
                        }
                    }
                    return VocalSeparator.writeFloat16(planes, into: inputs[slot]) ? .ready : .failed
                }
            }
        }

        final class ISTFTState: @unchecked Sendable {
            let spectrogram: MDXSpectrogram
            let bins: Int
            var invGain: Float
            var monoRe: [Float]
            var monoIm: [Float]
            var vocals: [Float]
            var badValues = 0
            var totalValues = 0

            init(spectrogram: MDXSpectrogram, invGain: Float, totalSamples: Int) {
                self.spectrogram = spectrogram
                self.bins = spectrogram.bins
                self.invGain = invGain
                self.monoRe = [Float](repeating: 0, count: spectrogram.bins * VocalSeparator.dimT)
                self.monoIm = [Float](repeating: 0, count: spectrogram.bins * VocalSeparator.dimT)
                self.vocals = [Float](repeating: 0, count: totalSamples)
            }

            func finishChunk(_ c: Int, values rawValues: [Float]?) {
                guard var values = rawValues else { return } // Silent chunk: output region is already zero-filled.
                let planeCount = VocalSeparator.dimF * VocalSeparator.dimT
                let keepCount = VocalSeparator.generatedPerChunk
                var halfScale: Float = 0.5
                autoreleasepool {
                    // Half-precision math can overflow on some chips; such values are dropped (treated as silence), and if
                    // too many are bad the song is listened to unseparated instead of as garbage.
                    badValues += VocalSeparator.sanitize(&values)
                    totalValues += values.count
                    // iSTFT is linear: averaging L and R spectrograms first halves inverse-FFT work with identical output!
                    var zero: Float = 0
                    vDSP_vfill(&zero, &monoRe, 1, vDSP_Length(bins * VocalSeparator.dimT))
                    vDSP_vfill(&zero, &monoIm, 1, vDSP_Length(bins * VocalSeparator.dimT))
                    values.withUnsafeBufferPointer { vp in
                        let base = vp.baseAddress!
                        monoRe.withUnsafeMutableBufferPointer { reBuf in
                            let rp = reBuf.baseAddress!
                            vDSP_vadd(base, 1, base + 2 * planeCount, 1, rp, 1, vDSP_Length(planeCount))
                            vDSP_vsmul(rp, 1, &halfScale, rp, 1, vDSP_Length(planeCount))
                        }
                        monoIm.withUnsafeMutableBufferPointer { imBuf in
                            let ip = imBuf.baseAddress!
                            vDSP_vadd(base + planeCount, 1, base + 3 * planeCount, 1, ip, 1, vDSP_Length(planeCount))
                            vDSP_vsmul(ip, 1, &halfScale, ip, 1, vDSP_Length(planeCount))
                        }
                    }
                    let outMono = spectrogram.istft(re: monoRe, im: monoIm, frames: VocalSeparator.dimT, length: VocalSeparator.chunkSize)
                    let dstOffset = c * keepCount
                    outMono.withUnsafeBufferPointer { mp in
                        vocals.withUnsafeMutableBufferPointer { vp in
                            vDSP_vsmul(mp.baseAddress! + VocalSeparator.trim, 1, &invGain, vp.baseAddress! + dstOffset, 1, vDSP_Length(keepCount))
                        }
                    }
                }
            }
        }

        let stftState = STFTState(left: left, right: right, length: length, gain: gain, spectrogram: spectrogram, inputs: [input0, input1])
        let istftState = ISTFTState(spectrogram: spectrogram, invGain: 1 / gain, totalSamples: chunks * generatedPerChunk)
        let stftQueue = DispatchQueue(label: "com.personal.musicplayer.vocal.stft", qos: .userInitiated)
        let istftQueue = DispatchQueue(label: "com.personal.musicplayer.vocal.istft", qos: .userInitiated)
        let stftGroup = DispatchGroup()
        let istftGroup = DispatchGroup()

        // Kick off STFT for chunk 0 ahead of the loop.
        stftGroup.enter()
        stftQueue.async {
            stftState.prepareChunk(0)
            stftGroup.leave()
        }

        var failed = false
        for c in 0..<chunks {
            stftGroup.wait()
            if Task.isCancelled || shouldAbortForBackgroundOrThermal() {
                failed = true
                break
            }
            let slot = c & 1
            let prep = stftState.results[slot]
            if prep == .failed {
                failed = true
                break
            }
            // Start STFT for chunk c+1 into the alternate MLMultiArray while ANE runs predict on chunk c.
            if c + 1 < chunks {
                let nextChunk = c + 1
                stftGroup.enter()
                stftQueue.async {
                    stftState.prepareChunk(nextChunk)
                    stftGroup.leave()
                }
            }
            var chunkValues: [Float]? = nil
            if prep == .ready {
                let predicted = autoreleasepool { () -> [Float]? in
                    guard let output = predict(stftState.inputs[slot]),
                          let values = readFloats(output, count: 4 * planeCount) else {
                        return nil
                    }
                    return values
                }
                guard let predicted else {
                    failed = true
                    break
                }
                chunkValues = predicted
            }
            // Wait for previous chunk's iSTFT before handing off chunk c to iSTFT.
            istftGroup.wait()
            let completedChunk = c
            let valuesToFinish = chunkValues
            istftGroup.enter()
            istftQueue.async {
                istftState.finishChunk(completedChunk, values: valuesToFinish)
                istftGroup.leave()
            }
        }

        stftGroup.wait()
        istftGroup.wait()
        if failed { return nil }

        if istftState.totalValues > 0, Double(istftState.badValues) / Double(istftState.totalValues) > maxBadFraction {
            DebugLogBuffer.shared.append(String(format: "MJRM separate unusable bad=%.1f%%", 100 * Double(istftState.badValues) / Double(istftState.totalValues)))
            return nil
        }
        return istftState.vocals.count == length ? istftState.vocals : Array(istftState.vocals.prefix(length))
    }

    /// More than this share of unusable model output means separation didn't work for this song.
    static let maxBadFraction = 0.2

    /// Replaces NaN and infinite values with 0 and returns how many there were.
    @discardableResult
    static func sanitize(_ values: inout [Float]) -> Int {
        var bad = 0
        for i in values.indices where !values[i].isFinite {
            values[i] = 0
            bad += 1
        }
        return bad
    }

    /// Writes floats into a half-precision MLMultiArray without needing Swift's Float16 type (unavailable on
    /// Intel simulators).
    static func writeFloat16(_ values: [Float], into array: MLMultiArray) -> Bool {
        guard array.dataType == .float16, array.count == values.count else { return false }
        return values.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return true }
            var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: base), height: 1, width: vImagePixelCount(src.count),
                                       rowBytes: src.count * MemoryLayout<Float>.size)
            var dest = vImage_Buffer(data: array.dataPointer, height: 1, width: vImagePixelCount(src.count),
                                     rowBytes: src.count * 2)
            return vImageConvert_PlanarFtoPlanar16F(&source, &dest, 0) == kvImageNoError
        }
    }

    /// Reads a float16 or float32 MLMultiArray as floats.
    static func readFloats(_ array: MLMultiArray, count: Int) -> [Float]? {
        guard array.count >= count else { return nil }
        // The Neural Engine pads rows in memory (28 letter scores per frame stored 32 apart), so the values are
        // only in order when the strides say there's no padding; otherwise each row is read where it really is.
        if !hasPackedLayout(shape: array.shape.map(\.intValue), strides: array.strides.map(\.intValue)) {
            return readPaddedFloats(array, count: count)
        }
        var out = [Float](repeating: 0, count: count)
        switch array.dataType {
        case .float32:
            let src = array.dataPointer.bindMemory(to: Float.self, capacity: count)
            out.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: src, count: count) }
            return out
        case .float16:
            let ok = out.withUnsafeMutableBufferPointer { dst -> Bool in
                var source = vImage_Buffer(data: array.dataPointer, height: 1, width: vImagePixelCount(count),
                                           rowBytes: count * 2)
                var dest = vImage_Buffer(data: dst.baseAddress!, height: 1, width: vImagePixelCount(count),
                                         rowBytes: count * MemoryLayout<Float>.size)
                return vImageConvert_Planar16FtoPlanarF(&source, &dest, 0) == kvImageNoError
            }
            return ok ? out : nil
        default:
            for i in 0..<count { out[i] = array[i].floatValue }
            return out
        }
    }

    /// True when the values sit one after another in row-major order, with no gaps.
    nonisolated static func hasPackedLayout(shape: [Int], strides: [Int]) -> Bool {
        guard shape.count == strides.count else { return false }
        var expected = 1
        for d in stride(from: shape.count - 1, through: 0, by: -1) {
            if shape[d] > 1 && strides[d] != expected { return false }
            expected *= shape[d]
        }
        return true
    }

    /// Memory position (in elements) of each row's first value, for rows along the last dimension.
    nonisolated static func rowOffsets(shape: [Int], strides: [Int]) -> [Int] {
        guard let rowLength = shape.last, rowLength > 0 else { return [] }
        let rows = shape.reduce(1, *) / rowLength
        return (0..<rows).map { row in
            var rest = row
            var offset = 0
            for d in stride(from: shape.count - 2, through: 0, by: -1) {
                offset += (rest % shape[d]) * strides[d]
                rest /= shape[d]
            }
            return offset
        }
    }

    private static func readPaddedFloats(_ array: MLMultiArray, count: Int) -> [Float]? {
        let shape = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        guard let rowLength = shape.last, rowLength > 0, strides.last == 1 else {
            // Unusual layout: read value by value.
            var out = [Float](repeating: 0, count: count)
            for i in 0..<count { out[i] = array[i].floatValue }
            return out
        }
        let offsets = rowOffsets(shape: shape, strides: strides)
        var out = [Float](repeating: 0, count: offsets.count * rowLength)
        let elementSize: Int
        switch array.dataType {
        case .float32: elementSize = 4
        case .float16: elementSize = 2
        default:
            var fallback = [Float](repeating: 0, count: count)
            for i in 0..<count { fallback[i] = array[i].floatValue }
            return fallback
        }
        let ok = out.withUnsafeMutableBufferPointer { dst -> Bool in
            for (row, offset) in offsets.enumerated() {
                let src = array.dataPointer.advanced(by: offset * elementSize)
                let target = dst.baseAddress! + row * rowLength
                if elementSize == 4 {
                    target.update(from: src.bindMemory(to: Float.self, capacity: rowLength), count: rowLength)
                } else {
                    var source = vImage_Buffer(data: src, height: 1, width: vImagePixelCount(rowLength), rowBytes: rowLength * 2)
                    var dest = vImage_Buffer(data: target, height: 1, width: vImagePixelCount(rowLength),
                                             rowBytes: rowLength * MemoryLayout<Float>.size)
                    guard vImageConvert_Planar16FtoPlanarF(&source, &dest, 0) == kvImageNoError else { return false }
                }
            }
            return true
        }
        guard ok, out.count >= count else { return nil }
        return Array(out.prefix(count))
    }

    /// Resamples mono audio using `AVAudioConverter` (high-quality SIMD polyphase resampler) with a vectorized `vDSP` fallback.
    static func resample(_ x: [Float], from: Double, to: Double) -> [Float] {
        guard !x.isEmpty, from > 0, to > 0, from != to else { return x }
        let outCount = Int(Double(x.count) * to / from)
        guard outCount > 0 else { return [] }

        let chunkFrames = 65_536
        let dstChunkCap = AVAudioFrameCount(ceil(Double(chunkFrames) * to / from)) + 64
        if let srcFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: from, channels: 1, interleaved: false),
           let dstFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: to, channels: 1, interleaved: false),
           let converter = AVAudioConverter(from: srcFormat, to: dstFormat),
           let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(chunkFrames)),
           let dstBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: dstChunkCap),
           let srcData = srcBuf.floatChannelData?[0],
           let dstData = dstBuf.floatChannelData?[0] {
            var out: [Float] = []
            out.reserveCapacity(outCount)
            var readOffset = 0
            var error: NSError?
            var status: AVAudioConverterOutputStatus = .haveData
            x.withUnsafeBufferPointer { xBuf in
                let xBase = xBuf.baseAddress!
                while status != .endOfStream && status != .error && error == nil {
                    dstBuf.frameLength = 0
                    status = converter.convert(to: dstBuf, error: &error) { inNumPackets, outStatus in
                        let remaining = x.count - readOffset
                        guard remaining > 0 else {
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                        let n = min(remaining, min(Int(inNumPackets), chunkFrames))
                        srcData.update(from: xBase + readOffset, count: n)
                        srcBuf.frameLength = AVAudioFrameCount(n)
                        readOffset += n
                        outStatus.pointee = .haveData
                        return srcBuf
                    }
                    let produced = Int(dstBuf.frameLength)
                    if produced > 0 {
                        out.append(contentsOf: UnsafeBufferPointer(start: dstData, count: produced))
                    }
                }
            }
            if error == nil, !out.isEmpty {
                return out.count > outCount ? Array(out.prefix(outCount)) : out
            }
        }

        // Vectorized vDSP fallback (low-pass filter when downsampling + vDSP_vlint linear interpolation).
        var filtered = x
        if to < from {
            let taps = 9
            let kernel = [Float](repeating: 1 / Float(taps), count: taps)
            var smoothed = [Float](repeating: 0, count: x.count)
            let pad = taps / 2
            var padded = [Float](repeating: 0, count: x.count + 2 * pad)
            x.withUnsafeBufferPointer { src in
                padded.withUnsafeMutableBufferPointer { dst in
                    (dst.baseAddress! + pad).update(from: src.baseAddress!, count: x.count)
                }
            }
            vDSP_conv(padded, 1, kernel, 1, &smoothed, 1, vDSP_Length(x.count), vDSP_Length(taps))
            filtered = smoothed
        }
        guard filtered.count >= 2 else {
            return [Float](repeating: filtered[0], count: outCount)
        }
        var indices = [Float](repeating: 0, count: outCount)
        var start: Float = 0
        var step = Float(from / to)
        vDSP_vramp(&start, &step, &indices, 1, vDSP_Length(outCount))
        var low: Float = 0
        var high = Float(filtered.count - 1).nextDown
        indices.withUnsafeMutableBufferPointer { buf in
            vDSP_vclip(buf.baseAddress!, 1, &low, &high, buf.baseAddress!, 1, vDSP_Length(outCount))
        }
        var out = [Float](repeating: 0, count: outCount)
        vDSP_vlint(filtered, indices, 1, &out, 1, vDSP_Length(outCount), vDSP_Length(filtered.count))
        return out
    }

    /// Decodes the file to stereo floats at 44.1 kHz using preallocated buffers and vectorized `vDSP_ctoz` deinterleaving.
    static func readStereo44k(from url: URL, maxSeconds: Double) async -> (left: [Float], right: [Float])? {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), let track = tracks.first else {
            return nil
        }
        let claimedSeconds = (try? await asset.load(.duration).seconds) ?? maxSeconds
        let estimatedSeconds: Double
        if claimedSeconds.isFinite, claimedSeconds > 0 {
            estimatedSeconds = min(maxSeconds, claimedSeconds + 1.0)
        } else {
            estimatedSeconds = min(maxSeconds, 60.0)
        }
        let readTask = Task.detached(priority: .utility) { () -> (left: [Float], right: [Float])? in
            guard let reader = try? AVAssetReader(asset: asset) else { return nil }
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: Self.sampleRate,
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
            let maxFrames = max(0, Int(Self.sampleRate * maxSeconds))
            guard maxFrames > 0 else { return nil }
            // Size upfront capacity from the track's duration (capped at 180s) instead of a fixed 300s buffer.
            let estimatedFrames = max(Int(Self.sampleRate * 5), Int(Self.sampleRate * min(estimatedSeconds, 180.0)))
            let initialCap = min(maxFrames, estimatedFrames)
            var left = [Float](repeating: 0, count: initialCap)
            var right = [Float](repeating: 0, count: initialCap)
            var scratch: [Float] = []
            var written = 0
            while reader.status == .reading, written < maxFrames {
                if Task.isCancelled {
                    reader.cancelReading()
                    return nil
                }
                let gotMore = autoreleasepool { () -> Bool in
                    guard let sb = output.copyNextSampleBuffer(), let bb = CMSampleBufferGetDataBuffer(sb) else { return false }
                    var lenAtOffset = 0
                    var totalLen = 0
                    var pointer: UnsafeMutablePointer<Int8>?
                    if CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: &lenAtOffset, totalLengthOut: &totalLen,
                                                   dataPointerOut: &pointer) == noErr, totalLen > 0 {
                        let frameCount = min(totalLen / (2 * MemoryLayout<Float>.size), maxFrames - written)
                        if frameCount > 0 {
                            if written + frameCount > left.count {
                                let newCap = min(maxFrames, max(left.count * 2, written + frameCount))
                                let grow = newCap - left.count
                                if grow > 0 {
                                    left.append(contentsOf: repeatElement(0, count: grow))
                                    right.append(contentsOf: repeatElement(0, count: grow))
                                }
                            }
                            if lenAtOffset == totalLen, let ptr = pointer {
                                ptr.withMemoryRebound(to: DSPComplex.self, capacity: frameCount) { cp in
                                    left.withUnsafeMutableBufferPointer { lb in
                                        right.withUnsafeMutableBufferPointer { rb in
                                            var split = DSPSplitComplex(realp: lb.baseAddress! + written, imagp: rb.baseAddress! + written)
                                            vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(frameCount))
                                        }
                                    }
                                }
                                written += frameCount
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
                                    scratch.withUnsafeBufferPointer { sbBuf in
                                        guard let base = sbBuf.baseAddress else { return }
                                        base.withMemoryRebound(to: DSPComplex.self, capacity: frameCount) { cp in
                                            left.withUnsafeMutableBufferPointer { lb in
                                                right.withUnsafeMutableBufferPointer { rb in
                                                    var split = DSPSplitComplex(realp: lb.baseAddress! + written, imagp: rb.baseAddress! + written)
                                                    vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(frameCount))
                                                }
                                            }
                                        }
                                    }
                                    written += frameCount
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
            guard written > 0 else { return nil }
            if written < left.count {
                left.removeLast(left.count - written)
                right.removeLast(right.count - written)
            }
            return (left, right)
        }
        return await withTaskCancellationHandler {
            await readTask.value
        } onCancel: {
            readTask.cancel()
        }
    }
}

/// Reports a download's progress from the task URLSession creates for `download(from:delegate:)`.
final class DownloadProgressReporter: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?
    private var lastStep = -1

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            guard let self else { return }
            let step = Int(progress.fractionCompleted * 100)
            guard step != self.lastStep else { return }
            self.lastStep = step
            self.onProgress(progress.fractionCompleted)
        }
    }
}
