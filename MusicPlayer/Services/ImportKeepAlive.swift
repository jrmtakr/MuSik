import AVFoundation
import BackgroundTasks
import Foundation
import UIKit

/// Keeps MuseJRM running while a playlist import is in progress and the screen is locked or the app
/// is in the background.
///
/// iOS suspends a backgrounded app after ~30 seconds unless it is playing audio. Downloads themselves
/// continue in the background URLSession, but *finding* each song's stream (YouTube lookups, the
/// built-in browser resolver) needs the app awake. While imports are running and nothing else is
/// playing, this plays silence (mixed with other apps, so it never interrupts your music or shows on
/// the lock screen). It stops as soon as imports finish, you return to the app, or you start playback.
///
/// iOS does not let any app keep working after you swipe it away in the app switcher — that is handled
/// separately: the queue is saved and resumes automatically the next time MuseJRM opens.
@MainActor
final class ImportKeepAlive {
    static let shared = ImportKeepAlive()
    static let enabledDefaultsKey = "musicplayer.import.keepAliveWhenLocked"

    static var isEnabled: Bool {
        (UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool) ?? true
    }

    private var player: AVAudioPlayer?
    private var interruptionObserver: NSObjectProtocol?

    var isRunning: Bool { player != nil }

    private init() {}

    /// When the user has a loaded/paused track in MuseJRM AND no other app is currently playing audio,
    /// keep `.playback` WITHOUT `.mixWithOthers` so iOS never evicts MuseJRM from Control Center.
    /// Otherwise (or when `forceMixWithOthers` is true for silent keep-alive during a locked playlist import)
    /// mix with other apps so silent keep-alive NEVER interrupts Spotify, YouTube, Instagram, or Siri,
    /// and never flips Control Center to "playing" while a loaded track is paused.
    nonisolated static func audioSessionOptions(
        hasLoadedTrack: Bool,
        isOtherAudioPlaying: Bool = false,
        forceMixWithOthers: Bool = false
    ) -> AVAudioSession.CategoryOptions {
        if forceMixWithOthers { return [.mixWithOthers] }
        return (hasLoadedTrack && !isOtherAudioPlaying) ? [] : [.mixWithOthers]
    }

    /// Silent keep-alive audio runs when nothing is loaded, when a Jam is waiting for the next synced song,
    /// or when a playlist import has active background work while playback is paused (using `.mixWithOthers`
    /// so iOS does not suspend the app after 30s when locked with paused music).
    /// When music is already playing, real audio keeps the app awake.
    nonisolated static func shouldRunSilentKeepAlive(
        hasLoadedTrack: Bool,
        isPlaying: Bool,
        isWaitingForJamSong: Bool,
        hasActivePlaylistImport: Bool = false
    ) -> Bool {
        if isWaitingForJamSong { return true }
        if isPlaying { return false }
        if hasActivePlaylistImport { return true }
        if hasLoadedTrack { return false }
        return true
    }

    func start() {
        guard Self.isEnabled, player == nil else { return }
        // Never spin up silent audio keep-alive while MuseJRM is playing, interrupted by Siri/calls,
        // recovering from a route/config change, or transitioning between tracks.
        guard !MediaManager.shared.isPlaybackTransitioningOrInterrupted else { return }
        let hasLoadedTrack = MediaManager.shared.currentItem != nil
        let hasActivePlaylistImport = PlaylistImportManager.shared.hasActiveBackgroundWork
        guard Self.shouldRunSilentKeepAlive(
            hasLoadedTrack: hasLoadedTrack,
            isPlaying: MediaManager.shared.isPlaying,
            isWaitingForJamSong: PartyQueueService.shared.isWaitingForSong,
            hasActivePlaylistImport: hasActivePlaylistImport
        ) else {
            return
        }
        let session = AVAudioSession.sharedInstance()
        do {
            let options = Self.audioSessionOptions(
                hasLoadedTrack: hasLoadedTrack,
                isOtherAudioPlaying: session.isOtherAudioPlaying,
                forceMixWithOthers: hasActivePlaylistImport && hasLoadedTrack
            )
            if session.category != .playback || session.mode != .default || session.categoryOptions != options {
                try session.setCategory(.playback, mode: .default, options: options)
            }
            try session.setActive(true)
            let silent = try AVAudioPlayer(data: Self.silentWAV(seconds: 2))
            silent.numberOfLoops = -1
            silent.volume = 1 // the samples are all zero, so this is silent
            silent.prepareToPlay()
            guard silent.play() else {
                player = nil
                return
            }
            player = silent
        } catch {
            player = nil
            return
        }

        if let existing = interruptionObserver {
            NotificationCenter.default.removeObserver(existing)
            interruptionObserver = nil
        }
        // If a phone call etc. interrupts us, pick back up afterwards only if music isn't already playing/interrupted.
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            guard options.contains(.shouldResume) else { return }
            Task { @MainActor in
                guard let self,
                      let silentPlayer = self.player,
                      !MediaManager.shared.isPlaybackTransitioningOrInterrupted,
                      !AVAudioSession.sharedInstance().isOtherAudioPlaying else { return }
                try? AVAudioSession.sharedInstance().setActive(true)
                silentPlayer.play()
            }
        }
    }

    func stop(preservingPlaybackSession: Bool = false) {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        guard let player else { return }
        player.stop()
        self.player = nil
        // Restore the normal (non-mixing) music category ONLY when no other app is playing audio
        // and MuseJRM isn't actively playing or configuring/resuming its own playback session.
        let session = AVAudioSession.sharedInstance()
        if !preservingPlaybackSession
            && !MediaManager.shared.isPlaying
            && !MediaManager.shared.isPlaybackTransitioningOrInterrupted {
            if !session.isOtherAudioPlaying {
                if session.category != .playback || session.mode != .default || !session.categoryOptions.isEmpty {
                    try? session.setCategory(.playback, mode: .default)
                }
            }
            if MediaManager.shared.currentItem == nil {
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    func handleMediaServicesReset() {
        let wasRunning = player != nil
        stop(preservingPlaybackSession: false)
        if wasRunning && !MediaManager.shared.isPlaybackTransitioningOrInterrupted {
            start()
        }
    }

    /// A tiny in-memory 16-bit mono PCM WAV file full of zeros.
    static func silentWAV(seconds: Double) -> Data {
        let sampleRate: UInt32 = 8000
        let sampleCount = UInt32(Double(sampleRate) * seconds)
        let dataSize = sampleCount * 2
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + dataSize))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16))          // PCM header size
        append(UInt16(1))           // PCM
        append(UInt16(1))           // mono
        append(sampleRate)
        append(sampleRate * 2)      // byte rate
        append(UInt16(2))           // block align
        append(UInt16(16))          // bits per sample
        data.append(contentsOf: Array("data".utf8))
        append(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}

/// Coordinates silent audio keep-alive, `UIApplication.beginBackgroundTask`, and `BGProcessingTask`
/// whenever ANY caching, download, conversion, playlist import, or song analysis is active while the
/// user swipes out of MuseJRM or locks the screen.
@MainActor
final class BackgroundWorkCoordinator {
    static let shared = BackgroundWorkCoordinator()
    static let cacheAnalysisBGTaskIdentifier = "com.personal.musicplayer.cache.analysis"

    private var didRegisterBGTask = false
    private var didStartObserving = false
    private var isSceneBackgrounded = false
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var activeBGProcessingTask: BGProcessingTask?
    private var hasScheduledBGProcessingThisBackgroundSession = false

    private init() {}

    var hasActiveCacheOrAnalysis: Bool {
        return PlaylistImportManager.shared.hasActiveBackgroundWork
            || WebMediaDownloader.shared.hasPendingWork
            || SongIdentificationService.shared.hasBackgroundRunnableWork
            || MediaManager.shared.convertingItemID != nil
            || LibraryBackupService.shared.isWorking
            // The Jam is playing and this phone's song is still loading. Going quiet here would put the app to sleep.
            || PartyQueueService.shared.isWaitingForSong
    }

    func registerBackgroundTasks() {
        guard !didRegisterBGTask else { return }
        didRegisterBGTask = true
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.cacheAnalysisBGTaskIdentifier, using: nil) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                self.handleBGProcessingTask(processingTask)
            }
        }
    }

    func startObserving() {
        guard !didStartObserving else { return }
        didStartObserving = true

        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.noteScenePhase(isBackground: true)
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.noteScenePhase(isBackground: false)
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.noteScenePhase(isBackground: false)
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                MediaManager.shared.flushStateBeforeTermination()
                DiscoverQueueService.shared.flushPlayedHistoryToDisk()
                ImportKeepAlive.shared.stop()
            }
        }
    }

    func noteScenePhase(isBackground: Bool) {
        isSceneBackgrounded = isBackground
        if !isBackground {
            hasScheduledBGProcessingThisBackgroundSession = false
            endBackgroundAssertion()
            ImportKeepAlive.shared.stop()
            SongIdentificationService.shared.resumePendingIfNeeded()
        } else {
            refreshBackgroundState()
        }
    }

    func refreshBackgroundState() {
        let inBackground = isSceneBackgrounded || (UIApplication.shared.applicationState == .background)
        let active = hasActiveCacheOrAnalysis

        guard active else {
            ImportKeepAlive.shared.stop()
            endBackgroundAssertion()
            completeBGProcessingTaskIfIdle()
            return
        }

        guard inBackground else {
            ImportKeepAlive.shared.stop()
            endBackgroundAssertion()
            return
        }

        beginBackgroundAssertionIfNeeded()
        let allowSilentKeepAlive = ImportKeepAlive.shouldRunSilentKeepAlive(
            hasLoadedTrack: MediaManager.shared.currentItem != nil,
            isPlaying: MediaManager.shared.isPlaying,
            isWaitingForJamSong: PartyQueueService.shared.isWaitingForSong,
            hasActivePlaylistImport: PlaylistImportManager.shared.hasActiveBackgroundWork
        )
        if allowSilentKeepAlive && !MediaManager.shared.isPlaybackTransitioningOrInterrupted {
            ImportKeepAlive.shared.start()
        } else {
            ImportKeepAlive.shared.stop(preservingPlaybackSession: MediaManager.shared.currentItem != nil)
        }
        scheduleBGProcessingTaskIfNeeded()
    }

    private func beginBackgroundAssertionIfNeeded() {
        guard bgTaskID == .invalid else { return }
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "MuseJRM.CacheAndAnalysis") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scheduleBGProcessingTaskIfNeeded()
                self.endBackgroundAssertion()
            }
        }
    }

    private func endBackgroundAssertion() {
        guard bgTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTaskID)
        bgTaskID = .invalid
    }

    private func scheduleBGProcessingTaskIfNeeded() {
        guard !hasScheduledBGProcessingThisBackgroundSession else { return }
        hasScheduledBGProcessingThisBackgroundSession = true
        let request = BGProcessingTaskRequest(identifier: Self.cacheAnalysisBGTaskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = true
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15)
        try? BGTaskScheduler.shared.submit(request)
    }

    private var isWarmingSpeechModelInBG = false
    private var bgWarmUpTask: Task<Void, Never>?

    private func handleBGProcessingTask(_ task: BGProcessingTask) {
        activeBGProcessingTask = task
        task.expirationHandler = { [weak self] in
            BGProcessingMLAllowance.isActive = false
            Task { @MainActor in
                self?.bgWarmUpTask?.cancel()
                self?.bgWarmUpTask = nil
                MediaManager.shared.flushStateBeforeTermination()
                self?.isWarmingSpeechModelInBG = false
                self?.activeBGProcessingTask?.setTaskCompleted(success: false)
                self?.activeBGProcessingTask = nil
            }
        }
        SongIdentificationService.shared.resumePendingIfNeeded()
        // Skip Whisper warm-up while a playlist import is actively running in the background so CPU/RAM
        // and thermal headroom stay dedicated to downloads.
        let thermalState = ProcessInfo.processInfo.thermalState
        guard !PlaylistImportManager.shared.hasActiveBackgroundWork,
              !ProcessInfo.processInfo.isLowPowerModeEnabled,
              thermalState != .serious,
              thermalState != .critical else {
            if !hasActiveCacheOrAnalysis {
                completeBGProcessingTaskIfIdle()
            }
            return
        }
        // Use background time iOS grants (often while charging) to finish setting up the speech model.
        // Also moves the model onto the Neural Engine if it's still on a slower chip.
        isWarmingSpeechModelInBG = true
        bgWarmUpTask?.cancel()
        bgWarmUpTask = Task { @MainActor [weak self] in
            BGProcessingMLAllowance.isActive = true
            defer { BGProcessingMLAllowance.isActive = false }
            await WhisperTranscriptionEngine.shared.warmUpInBackground()
            guard let self else { return }
            self.bgWarmUpTask = nil
            self.isWarmingSpeechModelInBG = false
            if !self.hasActiveCacheOrAnalysis {
                self.completeBGProcessingTaskIfIdle()
            }
        }
    }

    private func completeBGProcessingTaskIfIdle() {
        guard !isWarmingSpeechModelInBG, let task = activeBGProcessingTask else { return }
        task.setTaskCompleted(success: true)
        activeBGProcessingTask = nil
    }
}
