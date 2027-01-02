import AVFoundation
import Foundation
import Observation

enum EqualizerPreset: String, CaseIterable, Identifiable, Codable {
    case flat = "Flat"
    case bassBoost = "Bass Boost"
    case vocal = "Vocal"
    case treble = "Treble"
    case electronic = "Electronic"
    case rock = "Rock"
    case acoustic = "Acoustic"
    case custom = "Custom"

    var id: String { rawValue }

    var gains: [Float] {
        switch self {
        case .flat:       return [0, 0, 0, 0, 0]
        case .bassBoost:  return [7, 4.5, 0, -1, 0]
        case .vocal:      return [-2, 1, 4.5, 3.5, 1]
        case .treble:     return [0, 0, 1.5, 4.5, 6.5]
        case .electronic: return [5.5, 3, -1, 2.5, 5]
        case .rock:       return [4.5, 2, -1.5, 2.5, 4]
        case .acoustic:   return [3, 1.5, 1, 2.5, 3.5]
        case .custom:     return [0, 0, 0, 0, 0]
        }
    }

    static var selectablePresets: [EqualizerPreset] {
        allCases.filter { $0 != .custom }
    }
}

@Observable
final class EqualizerAudioPlayer {
    private var engine = AVAudioEngine()
    private var deckA = AVAudioPlayerNode()
    private var deckB = AVAudioPlayerNode()
    private var deckMixerNode = AVAudioMixerNode()
    private var eqNode = AVAudioUnitEQ(numberOfBands: 5)
    private var timePitchNode = AVAudioUnitTimePitch()

    private var activeDeckIsA = true
    private var activeNode: AVAudioPlayerNode { activeDeckIsA ? deckA : deckB }
    private var outgoingNode: AVAudioPlayerNode { activeDeckIsA ? deckB : deckA }
    private var activeBus: AVAudioNodeBus { activeDeckIsA ? 0 : 1 }

    let frequencies: [Float] = [60, 230, 910, 3600, 14000] // Hz
    let frequencyLabels = ["60Hz", "230Hz", "910Hz", "3.6kHz", "14kHz"]

    var bandGains: [Float] = [0, 0, 0, 0, 0]
    var isEnabled = true
    var selectedPreset: EqualizerPreset = .flat

    var isPlaying = false
    var isEngineActive: Bool {
        isPlaying && engine.isRunning && activeNode.isPlaying
    }
    var currentTime: Double = 0
    var duration: Double = 0
    var playbackRate: Float = 1.0
    /// A touch faster or slower for a moment, to line up with the other phones in a Jam.
    private(set) var pace: Float = 1.0

    var onPlaybackEnded: (() -> Void)?
    var onProgressUpdate: ((Double, Double) -> Void)?
    var onConfigurationPause: (() -> Void)?
    var onPlaybackStalled: (() -> Void)?

    private var currentFile: AVAudioFile?
    private var deckAFormat: AVAudioFormat?
    private var deckBFormat: AVAudioFormat?
    private var seekOffsetSeconds: Double = 0
    private var scheduleGeneration: UInt64 = 0
    private var progressTimer: Timer?
    private var crossfadeTimer: Timer?
    private var configChangeObserver: NSObjectProtocol?
    private var hasCaptureTap = false
    private var needsGraphRebuild = false
    private var lastObservedRenderTime: Double = 0
    private var lastRenderAdvanceUptime: TimeInterval = 0
    private var lastStallNotifyUptime: TimeInterval = 0
    private var isBackgroundThrottled = false

    func setBackgroundThrottled(_ throttled: Bool) {
        guard isBackgroundThrottled != throttled else { return }
        isBackgroundThrottled = throttled
        if progressTimer != nil {
            startProgressTimer()
        }
    }

    private static let gainsDefaultsKey = "pocketmedia.eq.gains"
    private static let enabledDefaultsKey = "pocketmedia.eq.enabled"
    private static let presetDefaultsKey = "pocketmedia.eq.preset"

    init() {
        setupEQ()
        loadSavedSettings()
        attachNodesToEngine()
        connectEngineGraph()
        registerConfigChangeObserver()
    }

    private func attachNodesToEngine() {
        engine.attach(deckA)
        engine.attach(deckB)
        engine.attach(deckMixerNode)
        engine.attach(eqNode)
        engine.attach(timePitchNode)
    }

    private func registerConfigChangeObserver() {
        if let configChangeObserver {
            NotificationCenter.default.removeObserver(configChangeObserver)
            self.configChangeObserver = nil
        }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            // Invalidate any pending scheduleSegment completion BEFORE stopping/resetting so
            // flushed buffers can never falsely fire onPlaybackEnded() (which skips mid-song or
            // auto-plays the next song while userDidPause == true!).
            self.scheduleGeneration &+= 1
            self.removeAudioCaptureTap()
            self.deckAFormat = nil
            self.deckBFormat = nil
            self.abortCrossfade()
            let wasPlaying = self.isPlaying
            if wasPlaying {
                self.pause()
            } else {
                self.deckA.stop()
                self.deckB.stop()
            }
            self.engine.stop()
            self.engine.reset()
            self.needsGraphRebuild = true
            if wasPlaying {
                self.onConfigurationPause?()
            }
        }
    }

    private static func clampedTimePitchRate(_ raw: Float) -> Float {
        guard raw.isFinite else { return 1.0 }
        return min(32.0, max(1.0 / 32.0, raw))
    }

    private func applyEQAndRateToNodes() {
        for (index, freq) in frequencies.enumerated() where index < eqNode.bands.count {
            let band = eqNode.bands[index]
            band.filterType = .parametric
            band.frequency = freq
            band.bandwidth = 1.0
            band.gain = index < bandGains.count ? bandGains[index] : 0
            band.bypass = !isEnabled
        }
        timePitchNode.rate = Self.clampedTimePitchRate(playbackRate * pace)
        deckA.volume = 1.0
        deckB.volume = 1.0
    }

    private func connectEngineGraph() {
        engine.connect(deckA, to: deckMixerNode, fromBus: 0, toBus: 0, format: nil)
        engine.connect(deckB, to: deckMixerNode, fromBus: 0, toBus: 1, format: nil)
        engine.connect(deckMixerNode, to: eqNode, format: nil)
        engine.connect(eqNode, to: timePitchNode, format: nil)
        engine.connect(timePitchNode, to: engine.mainMixerNode, format: nil)
        applyEQAndRateToNodes()
        deckAFormat = nil
        deckBFormat = nil
        needsGraphRebuild = false
    }

    private func rebuildGraphIfNeeded() {
        guard needsGraphRebuild else { return }
        scheduleGeneration &+= 1
        abortCrossfade()
        removeAudioCaptureTap()
        deckA.stop()
        deckB.stop()
        engine.stop()
        engine.reset()
        connectEngineGraph()
    }

    /// Destroys and recreates the AVAudioEngine and all attached AudioUnits from scratch.
    /// Used after `mediaserverd` resets or when a Bluetooth HFP->A2DP route switch leaves the HAL render thread wedged.
    func recreateEngine() {
        scheduleGeneration &+= 1
        stopProgressTimer()
        abortCrossfade()
        removeAudioCaptureTap()
        if let configChangeObserver {
            NotificationCenter.default.removeObserver(configChangeObserver)
            self.configChangeObserver = nil
        }
        deckA.stop()
        deckB.stop()
        engine.stop()
        engine.reset()

        engine = AVAudioEngine()
        deckA = AVAudioPlayerNode()
        deckB = AVAudioPlayerNode()
        deckMixerNode = AVAudioMixerNode()
        eqNode = AVAudioUnitEQ(numberOfBands: 5)
        timePitchNode = AVAudioUnitTimePitch()
        activeDeckIsA = true
        isPlaying = false

        setupEQ()
        attachNodesToEngine()
        connectEngineGraph()
        registerConfigChangeObserver()
    }

    deinit {
        progressTimer?.invalidate()
        crossfadeTimer?.invalidate()
        if let configChangeObserver {
            NotificationCenter.default.removeObserver(configChangeObserver)
        }
        if hasCaptureTap {
            engine.mainMixerNode.removeTap(onBus: 0)
            hasCaptureTap = false
        }
        deckA.stop()
        deckB.stop()
        engine.stop()
    }

    private func setupEQ() {
        for (index, freq) in frequencies.enumerated() {
            let band = eqNode.bands[index]
            band.filterType = .parametric
            band.frequency = freq
            band.bandwidth = 1.0
            band.gain = 0.0 // Range: -12.0 dB to +12.0 dB
            band.bypass = false
        }
    }

    func setBandGain(bandIndex: Int, gain: Float) {
        guard bandIndex >= 0, bandIndex < eqNode.bands.count else { return }
        let clamped = max(-12, min(12, gain))
        eqNode.bands[bandIndex].gain = clamped
        bandGains[bandIndex] = clamped
        selectedPreset = .custom
        saveSettings()
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        for band in eqNode.bands {
            band.bypass = !enabled
        }
        saveSettings()
    }

    func applyPreset(_ preset: EqualizerPreset) {
        let gains = preset.gains
        for (index, gain) in gains.enumerated() where index < eqNode.bands.count {
            let clamped = max(-12, min(12, gain))
            eqNode.bands[index].gain = clamped
            bandGains[index] = clamped
        }
        selectedPreset = preset
        if !isEnabled {
            setEnabled(true)
        } else {
            saveSettings()
        }
    }

    func reset() {
        applyPreset(.flat)
    }

    private func deckFormat(isDeckA: Bool) -> AVAudioFormat? {
        isDeckA ? deckAFormat : deckBFormat
    }

    private func setDeckFormat(_ format: AVAudioFormat?, isDeckA: Bool) {
        if isDeckA { deckAFormat = format } else { deckBFormat = format }
    }

    private func connectDeck(isDeckA: Bool, format: AVAudioFormat, forceReconnect: Bool = false) throws {
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "EqualizerAudioPlayer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid audio format"])
        }
        rebuildGraphIfNeeded()
        if deckFormat(isDeckA: isDeckA) == format && !forceReconnect { return }
        let node = isDeckA ? deckA : deckB
        let bus: AVAudioNodeBus = isDeckA ? 0 : 1
        engine.connect(node, to: deckMixerNode, fromBus: 0, toBus: bus, format: format)
        setDeckFormat(format, isDeckA: isDeckA)
    }

    private func connectActiveDeck(format: AVAudioFormat, forceReconnect: Bool = false) throws {
        try connectDeck(isDeckA: activeDeckIsA, format: format, forceReconnect: forceReconnect)
    }

    private func abortCrossfade() {
        crossfadeTimer?.invalidate()
        crossfadeTimer = nil
        outgoingNode.stop()
        outgoingNode.volume = 1.0
        activeNode.volume = 1.0
    }

    /// Returns true for HE-AAC v1/v2 (SBR/PS) formats where CoreAudio `AVAudioFile` misreports
    /// `file.length / processingFormat.sampleRate` as 2x the real song length with half trailing silence.
    nonisolated static func isHEAACFormatID(_ formatID: AudioFormatID) -> Bool {
        formatID == kAudioFormatMPEG4AAC_HE || formatID == kAudioFormatMPEG4AAC_HE_V2
    }

    /// Detects CoreAudio `AVAudioFile` / `ExtAudioFile` frame-count mismatches in BOTH directions:
    /// - Over-reported (>1.15x, e.g. HE-AAC implicit-SBR 2x duration with half trailing silence)
    /// - Under-reported (<0.85x, e.g. headerless VBR MP3 cutting off the end of a song early)
    nonisolated static func hasMismatchedFrameDuration(
        audioFileDuration: Double,
        containerDuration: Double?
    ) -> Bool {
        guard audioFileDuration.isFinite, audioFileDuration > 1.0,
              let containerDuration, containerDuration.isFinite, containerDuration > 1.0 else {
            return false
        }
        guard abs(audioFileDuration - containerDuration) > 2.0 else { return false }
        return audioFileDuration > containerDuration * 1.15 || audioFileDuration < containerDuration * 0.85
    }

    private func validateAudioFileForEngine(_ file: AVAudioFile, url: URL) throws {
        let formatID = file.fileFormat.streamDescription.pointee.mFormatID
        if Self.isHEAACFormatID(formatID) {
            throw NSError(
                domain: "EqualizerAudioPlayer",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "HE-AAC SBR stream uses AVPlayer for accurate duration and SBR decoding"]
            )
        }
        let channels = file.processingFormat.channelCount
        let sampleRate = file.processingFormat.sampleRate
        let eqDuration = sampleRate > 0 ? Double(file.length) / sampleRate : 0
        guard sampleRate > 0, file.length > 0, eqDuration >= 0.1 else {
            throw NSError(
                domain: "EqualizerAudioPlayer",
                code: -5,
                userInfo: [NSLocalizedDescriptionKey: "Audio file has 0 playable frames in AVAudioFile; falling back to AVPlayer"]
            )
        }
        guard channels > 0 && channels <= 2 else {
            throw NSError(
                domain: "EqualizerAudioPlayer",
                code: -6,
                userInfo: [NSLocalizedDescriptionKey: "Multichannel audio (\(channels)ch) uses AVPlayer downmix safely"]
            )
        }
        let ext = url.pathExtension.lowercased()
        let shouldCheckContainer = ["m4a", "mp4", "m4b", "aac", "mov", "3gp", "mp3"].contains(ext)
            || file.fileFormat.sampleRate <= 24_000
        if shouldCheckContainer,
           let containerDur = FFmpegMediaService.probeMetadata(for: url)?.durationSeconds,
           Self.hasMismatchedFrameDuration(audioFileDuration: eqDuration, containerDuration: containerDur) {
            throw NSError(
                domain: "EqualizerAudioPlayer",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: "AVAudioFile duration (\(Int(eqDuration))s) mismatches container duration (\(Int(containerDur))s); using AVPlayer"]
            )
        }
    }

    func play(url: URL, fadeInDuration: Double = 0, startImmediately: Bool = true) throws {
        abortCrossfade()
        rebuildGraphIfNeeded()
        let file = try AVAudioFile(forReading: url)
        try validateAudioFileForEngine(file, url: url)
        let format = file.processingFormat
        let sampleRate = format.sampleRate

        scheduleGeneration &+= 1
        deckA.stop()
        deckB.stop()
        deckA.volume = 1.0
        deckB.volume = 1.0

        if engine.isRunning, deckFormat(isDeckA: activeDeckIsA) != format {
            removeAudioCaptureTap()
            engine.stop()
        }

        try connectActiveDeck(format: format)
        // Pre-connect the idle alternate deck while stopped so same-format crossfades never
        // call engine.connect() on a live running AVAudioEngine graph.
        if !engine.isRunning {
            try? connectDeck(isDeckA: !activeDeckIsA, format: format)
        }

        currentFile = file
        duration = sampleRate > 0 ? Double(file.length) / sampleRate : 0
        currentTime = 0
        seekOffsetSeconds = 0
        lastObservedRenderTime = 0
        lastRenderAdvanceUptime = ProcessInfo.processInfo.systemUptime

        applyEQAndRateToNodes()
        guard startImmediately else {
            isPlaying = false
            stopProgressTimer()
            return
        }

        engine.prepare()
        if !engine.isRunning {
            try engine.start()
        }

        guard scheduleSegment(fromSeconds: 0) else {
            isPlaying = false
            stopProgressTimer()
            throw NSError(domain: "EqualizerAudioPlayer", code: -7, userInfo: [NSLocalizedDescriptionKey: "Failed to schedule initial audio segment"])
        }

        if fadeInDuration > 0.1 {
            activeNode.volume = 0.0
            activeNode.play()
            startLinearVolumeFade(node: activeNode, duration: min(fadeInDuration, 3.0))
        } else {
            activeNode.volume = 1.0
            activeNode.play()
        }
        isPlaying = engine.isRunning && activeNode.isPlaying
        if isPlaying {
            startProgressTimer()
        } else {
            stopProgressTimer()
            throw NSError(domain: "EqualizerAudioPlayer", code: -8, userInfo: [NSLocalizedDescriptionKey: "AVAudioEngine failed to enter playing state"])
        }
    }

    /// Seamlessly crossfades out the outgoing song while fading in the next song on the alternate deck
    /// using an equal-power S-curve over `crossfadeDuration` seconds.
    func crossfadeTo(url: URL, duration crossfadeDuration: Double) throws {
        let clampedFade = max(0.5, crossfadeDuration)
        rebuildGraphIfNeeded()
        let newFile = try AVAudioFile(forReading: url)
        try validateAudioFileForEngine(newFile, url: url)
        let format = newFile.processingFormat
        let sampleRate = format.sampleRate
        guard sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "EqualizerAudioPlayer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid crossfade audio format"])
        }

        let incomingDeckIsA = !activeDeckIsA
        let fadingInNode = incomingDeckIsA ? deckA : deckB
        if engine.isRunning {
            // Never disconnect/reconnect an audio deck while AVAudioEngine is live running (including when
            // existingFmt == nil after a route/config change) — let handlePlaybackEnded do a clean handoff.
            guard let existingFmt = deckFormat(isDeckA: incomingDeckIsA),
                  existingFmt.channelCount == format.channelCount,
                  existingFmt.sampleRate == format.sampleRate else {
                throw NSError(domain: "EqualizerAudioPlayer", code: -2, userInfo: [NSLocalizedDescriptionKey: "Crossfade format mismatch; using clean track transition"])
            }
        }

        fadingInNode.stop()
        fadingInNode.volume = 0.0
        if deckFormat(isDeckA: incomingDeckIsA) != format {
            try connectDeck(isDeckA: incomingDeckIsA, format: format, forceReconnect: true)
        }

        timePitchNode.rate = Self.clampedTimePitchRate(playbackRate * pace)
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }

        // Only flip active deck state once the incoming node and engine are ready.
        let prevDeckIsA = activeDeckIsA
        let prevFile = currentFile
        let prevDuration = duration
        let prevScheduleGeneration = scheduleGeneration
        let prevSeekOffsetSeconds = seekOffsetSeconds
        let prevCurrentTime = currentTime
        let prevIsPlaying = isPlaying
        scheduleGeneration &+= 1
        crossfadeTimer?.invalidate()
        crossfadeTimer = nil

        let fadingOutNode = activeNode
        let initialOutVolume = fadingOutNode.volume
        activeDeckIsA = incomingDeckIsA

        currentFile = newFile
        duration = sampleRate > 0 ? Double(newFile.length) / sampleRate : 0
        currentTime = 0
        seekOffsetSeconds = 0
        lastObservedRenderTime = 0
        lastRenderAdvanceUptime = ProcessInfo.processInfo.systemUptime

        guard scheduleSegment(fromSeconds: 0) else {
            activeDeckIsA = prevDeckIsA
            currentFile = prevFile
            duration = prevDuration
            scheduleGeneration = prevScheduleGeneration
            seekOffsetSeconds = prevSeekOffsetSeconds
            currentTime = prevCurrentTime
            isPlaying = prevIsPlaying
            throw NSError(domain: "EqualizerAudioPlayer", code: -7, userInfo: [NSLocalizedDescriptionKey: "Failed to schedule crossfade segment"])
        }
        fadingInNode.play()
        isPlaying = engine.isRunning && fadingInNode.isPlaying
        if isPlaying {
            startProgressTimer()
        } else {
            fadingInNode.stop()
            activeDeckIsA = prevDeckIsA
            currentFile = prevFile
            duration = prevDuration
            scheduleGeneration = prevScheduleGeneration
            seekOffsetSeconds = prevSeekOffsetSeconds
            currentTime = prevCurrentTime
            isPlaying = prevIsPlaying
            throw NSError(domain: "EqualizerAudioPlayer", code: -8, userInfo: [NSLocalizedDescriptionKey: "Incoming crossfade deck did not start"])
        }

        let startDate = Date()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self, weak fadingOutNode, weak fadingInNode] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            let elapsed = Date().timeIntervalSince(startDate)
            let t = min(1.0, max(0.0, elapsed / clampedFade))
            let angle = t * (.pi / 2.0)

            fadingOutNode?.volume = initialOutVolume * Float(cos(angle))
            fadingInNode?.volume = Float(sin(angle))

            if t >= 1.0 {
                timer.invalidate()
                self.crossfadeTimer = nil
                fadingOutNode?.stop()
                fadingOutNode?.volume = 1.0
                fadingInNode?.volume = 1.0
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        crossfadeTimer = timer
    }

    private func startLinearVolumeFade(node: AVAudioPlayerNode, duration: Double) {
        crossfadeTimer?.invalidate()
        let startDate = Date()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self, weak node] timer in
            let elapsed = Date().timeIntervalSince(startDate)
            let t = min(1.0, max(0.0, elapsed / max(0.1, duration)))
            node?.volume = Float(sin(t * .pi / 2.0))
            if t >= 1.0 {
                timer.invalidate()
                node?.volume = 1.0
                self?.crossfadeTimer = nil
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        crossfadeTimer = timer
    }

    func pause() {
        guard currentFile != nil else { return }
        abortCrossfade()
        updateElapsedTime(detectStall: false)
        activeNode.pause()
        if engine.isRunning {
            engine.pause()
        }
        isPlaying = false
        stopProgressTimer()
    }

    func resume(forceReschedule: Bool = false) {
        guard let file = currentFile else { return }
        abortCrossfade()
        let resumeFrom = (currentTime >= duration && duration > 0) ? 0 : max(0, currentTime)
        do {
            let engineWasStopped = !engine.isRunning
            rebuildGraphIfNeeded()
            if deckFormat(isDeckA: activeDeckIsA) == nil {
                let format = file.processingFormat
                try connectActiveDeck(format: format, forceReconnect: true)
                if !engine.isRunning {
                    try? connectDeck(isDeckA: !activeDeckIsA, format: format)
                }
                applyEQAndRateToNodes()
                engine.prepare()
                try engine.start()
                guard scheduleSegment(fromSeconds: resumeFrom) else {
                    isPlaying = false
                    stopProgressTimer()
                    return
                }
                activeNode.volume = 1.0
                activeNode.play()
            } else {
                applyEQAndRateToNodes()
                if !engine.isRunning {
                    engine.prepare()
                    try engine.start()
                }
                // After an iOS audio interruption (e.g. Siri / phone call / Bluetooth HFP->A2DP switch),
                // AVAudioEngine stops and AVAudioPlayerNode's render timeline/scheduled segment can be
                // flushed even though `activeNode.play()` flips `isPlaying = true` with frozen time and
                // silence. Always re-schedule the segment from `resumeFrom` whenever the engine had stopped
                // or `forceReschedule` was requested.
                if engineWasStopped || forceReschedule || !activeNode.isPlaying {
                    if engineWasStopped || forceReschedule || (currentTime >= duration && duration > 0) {
                        guard scheduleSegment(fromSeconds: resumeFrom) else {
                            isPlaying = false
                            stopProgressTimer()
                            return
                        }
                    }
                    activeNode.volume = 1.0
                    activeNode.play()
                }
            }
            lastObservedRenderTime = currentTime
            lastRenderAdvanceUptime = ProcessInfo.processInfo.systemUptime
            isPlaying = engine.isRunning && activeNode.isPlaying
            if isPlaying {
                startProgressTimer()
            } else {
                stopProgressTimer()
            }
        } catch {
            isPlaying = false
            needsGraphRebuild = true
            stopProgressTimer()
        }
    }

    /// Rebuilds the AVAudioEngine and its AudioUnits from scratch and resumes cleanly at `seconds`.
    /// Used when an interruption (such as Siri over Bluetooth) leaves the audio hardware clock frozen.
    @discardableResult
    func forceRecoverPlayback(at seconds: Double) -> Bool {
        guard currentFile != nil else { return false }
        let clamped = duration > 0 ? min(max(seconds, 0), max(0, duration - 0.25)) : max(0, seconds)
        recreateEngine()
        currentTime = clamped
        resume(forceReschedule: true)
        return isEngineActive
    }

    func stop() {
        scheduleGeneration &+= 1
        stopProgressTimer()
        abortCrossfade()
        removeAudioCaptureTap()
        deckA.stop()
        deckB.stop()
        deckA.volume = 1.0
        deckB.volume = 1.0
        // Fully stop and reset the audio engine on teardown so switching away to remote AVPlayer
        // or FFmpeg never leaves a stale paused HAL graph fighting the session in background.
        engine.stop()
        engine.reset()
        deckAFormat = nil
        deckBFormat = nil
        needsGraphRebuild = true
        currentFile = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        seekOffsetSeconds = 0
    }

    func seek(to seconds: Double) {
        guard let file = currentFile else { return }
        abortCrossfade()
        let clamped = min(max(seconds, 0), max(duration, 0))
        let wasPlaying = isPlaying

        do {
            rebuildGraphIfNeeded()
            if deckFormat(isDeckA: activeDeckIsA) == nil {
                try connectActiveDeck(format: file.processingFormat, forceReconnect: true)
            }
            applyEQAndRateToNodes()
        } catch {
            isPlaying = false
            needsGraphRebuild = true
            stopProgressTimer()
            return
        }

        guard scheduleSegment(fromSeconds: clamped) else {
            isPlaying = false
            stopProgressTimer()
            return
        }
        if wasPlaying {
            do {
                if !engine.isRunning {
                    engine.prepare()
                    try engine.start()
                }
                activeNode.volume = 1.0
                activeNode.play()
                lastObservedRenderTime = currentTime
                lastRenderAdvanceUptime = ProcessInfo.processInfo.systemUptime
                isPlaying = engine.isRunning && activeNode.isPlaying
                if isPlaying {
                    startProgressTimer()
                } else {
                    stopProgressTimer()
                }
            } catch {
                isPlaying = false
                needsGraphRebuild = true
                stopProgressTimer()
            }
        }
    }

    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        timePitchNode.rate = Self.clampedTimePitchRate(rate * pace)
    }

    func setPace(_ pace: Float) {
        guard pace != self.pace else { return }
        self.pace = pace
        timePitchNode.rate = Self.clampedTimePitchRate(playbackRate * pace)
    }

    /// The moment of the song coming out of the speaker or headphones right now. Nil while nothing is playing.
    func audibleTime() -> Double? {
        guard isEngineActive, let at = activeNode.lastRenderTime, at.isHostTimeValid, at.isSampleTimeValid,
              let played = activeNode.playerTime(forNodeTime: at), played.sampleRate > 0, played.sampleTime >= 0 else { return nil }
        let sinceRender = AVAudioTime.seconds(forHostTime: mach_absolute_time()) - AVAudioTime.seconds(forHostTime: at.hostTime)
        let onTheWay = timePitchNode.latency + AVAudioSession.sharedInstance().outputLatency
        let rate = Double(playbackRate * pace)
        return max(0, seekOffsetSeconds + Double(played.sampleTime) / played.sampleRate + (sinceRender - onTheWay) * rate)
    }

    /// Reads the live CoreAudio render clock directly (safe to call from Lock Screen / background when
    /// `RunLoop.main` progress timers may be coalesced by iOS).
    func liveCurrentTime() -> Double {
        guard let file = currentFile else { return currentTime }
        let fileRate = file.processingFormat.sampleRate
        let targetNode = activeNode
        guard engine.isRunning,
              targetNode.isPlaying,
              let nodeTime = targetNode.lastRenderTime,
              nodeTime.isSampleTimeValid,
              let playerTime = targetNode.playerTime(forNodeTime: nodeTime) else {
            return currentTime
        }
        let clockRate = playerTime.sampleRate > 0 ? playerTime.sampleRate : fileRate
        guard clockRate > 0 else { return currentTime }
        let playedSeconds = max(0, Double(playerTime.sampleTime) / clockRate)
        let updated = max(0, seekOffsetSeconds + playedSeconds)
        return duration > 0 ? min(updated, duration) : updated
    }

    func installAudioCaptureTap(_ handler: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) {
        let install: () -> Void = {
            if self.hasCaptureTap {
                self.engine.mainMixerNode.removeTap(onBus: 0)
                self.hasCaptureTap = false
            }
            guard !self.needsGraphRebuild, self.engine.isRunning else { return }
            let format = self.engine.mainMixerNode.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else { return }
            // Pass format: nil so Bluetooth HFP<->A2DP route changes never throw an uncatchable Obj-C NSException.
            self.engine.mainMixerNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, time in
                handler(buffer, time)
            }
            self.hasCaptureTap = true
        }
        if Thread.isMainThread { install() } else { DispatchQueue.main.async(execute: install) }
    }

    func removeAudioCaptureTap() {
        let remove: () -> Void = {
            guard self.hasCaptureTap else { return }
            self.engine.mainMixerNode.removeTap(onBus: 0)
            self.hasCaptureTap = false
        }
        if Thread.isMainThread { remove() } else { DispatchQueue.main.async(execute: remove) }
    }

    // MARK: - Private Helpers

    @discardableResult
    private func scheduleSegment(fromSeconds seconds: Double) -> Bool {
        guard let file = currentFile else { return false }
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate > 0 else { return false }

        let totalFrames = file.length
        let startFrame = min(max(AVAudioFramePosition((seconds * sampleRate).rounded()), 0), totalFrames)
        let remainingFrames = totalFrames - startFrame

        scheduleGeneration &+= 1
        let generation = scheduleGeneration
        let targetNode = activeNode
        targetNode.stop()

        seekOffsetSeconds = Double(startFrame) / sampleRate
        currentTime = seekOffsetSeconds

        guard remainingFrames > 0 else {
            let wasPlaying = isPlaying
            isPlaying = false
            stopProgressTimer()
            if wasPlaying {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.scheduleGeneration == generation else { return }
                    self.onPlaybackEnded?()
                }
            }
            return false
        }

        let frameCount = AVAudioFrameCount(min(remainingFrames, Int64(UInt32.max)))
        targetNode.scheduleSegment(
            file,
            startingFrame: startFrame,
            frameCount: frameCount,
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.scheduleGeneration == generation, self.isPlaying else { return }
                self.isPlaying = false
                self.stopProgressTimer()
                self.currentTime = self.duration
                self.onPlaybackEnded?()
            }
        }
        return true
    }

    private func startProgressTimer() {
        stopProgressTimer()
        lastObservedRenderTime = currentTime
        lastRenderAdvanceUptime = ProcessInfo.processInfo.systemUptime
        let interval: TimeInterval = isBackgroundThrottled ? 0.5 : 0.05
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.updateElapsedTime()
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func updateElapsedTime(detectStall: Bool = true) {
        guard currentFile != nil else { return }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let liveTime = liveCurrentTime()
        if !detectStall {
            lastObservedRenderTime = liveTime
            lastRenderAdvanceUptime = nowUptime
            currentTime = liveTime
            return
        }
        if abs(liveTime - lastObservedRenderTime) > 0.01 {
            lastObservedRenderTime = liveTime
            lastRenderAdvanceUptime = nowUptime
            currentTime = liveTime
            onProgressUpdate?(currentTime, duration)
            return
        }
        // Detect a silently stalled AVAudioEngine clock while isPlaying == true (piggybacks on the
        // existing active playback timer — zero extra timers or background wakeups).
        if isPlaying,
           duration <= 0 || currentTime < duration - 0.15,
           (!engine.isRunning || !activeNode.isPlaying || (nowUptime - lastRenderAdvanceUptime) > 1.8),
           (nowUptime - lastStallNotifyUptime) > 4.0 {
            lastStallNotifyUptime = nowUptime
            onPlaybackStalled?()
        }
    }

    private func saveSettings() {
        let defaults = UserDefaults.standard
        defaults.set(bandGains, forKey: Self.gainsDefaultsKey)
        defaults.set(isEnabled, forKey: Self.enabledDefaultsKey)
        defaults.set(selectedPreset.rawValue, forKey: Self.presetDefaultsKey)
    }

    private func loadSavedSettings() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.enabledDefaultsKey) != nil {
            isEnabled = defaults.bool(forKey: Self.enabledDefaultsKey)
        }
        if let savedRaw = defaults.string(forKey: Self.presetDefaultsKey),
           let preset = EqualizerPreset(rawValue: savedRaw) {
            selectedPreset = preset
        }
        if let savedGains = defaults.array(forKey: Self.gainsDefaultsKey) as? [NSNumber],
           savedGains.count == frequencies.count {
            for (index, number) in savedGains.enumerated() {
                let clamped = max(-12, min(12, number.floatValue))
                bandGains[index] = clamped
                eqNode.bands[index].gain = clamped
            }
        }
        for band in eqNode.bands {
            band.bypass = !isEnabled
        }
    }
}
