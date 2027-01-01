import AVFoundation
import Foundation
import UIKit

/// Gets a song asked for through Siri all the way to sound.
///
/// iOS wakes the app in the background for a Siri request, and lets it start sound only for a short while. Finding a
/// song that isn't saved can outlast that, and Siri itself can hold the speaker until its card is gone. So this keeps
/// the app awake while the song is found, and keeps trying for a while after Siri has answered until the song is heard.
@MainActor
final class SiriPlaybackStarter {
    static let shared = SiriPlaybackStarter()

    /// How long to keep trying once the song is ready.
    nonisolated static let retrySeconds: TimeInterval = 30
    /// Extended wait when the requested track is actively loading/buffering and hasn't failed.
    nonisolated static let bufferingGraceSeconds: TimeInterval = 60
    /// Tries without mixing first: sound that mixes has no lock screen controls.
    nonisolated static let triesBeforeMixing = 3
    /// Grace period to wait for AVAudioSession's `.ended` interruption notification once other audio stops.
    nonisolated static let stuckInterruptionGraceSeconds: TimeInterval = 1.5

    private let voice = AVSpeechSynthesizer()
    private var silence: AVAudioPlayer?
    private var watchTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var request = 0
    private var isAwaitingSiriDialog = false

    /// True while a background Siri playback watch loop is actively monitoring/retrying playback.
    var isWatching: Bool { watchTask != nil }

    private init() {}

    /// Runs a Siri command that plays something. Returns once the sound is heard, or shortly after the command ends;
    /// if it isn't heard by then, trying goes on in the background.
    func run<T>(_ command: @MainActor () async -> T) async -> T {
        YouTubeStreamResolver.warmYouTubeAPIIfNeeded()
        request += 1
        let current = request
        watchTask?.cancel()
        searchTask?.cancel()
        searchTask = nil
        let songsStartedBefore = MediaManager.shared.playbackIntentGeneration
        MediaManager.shared.recordSiriStartAttempt()
        beginBackgroundTask()

        isAwaitingSiriDialog = true
        let result = await command()
        if current == request {
            isAwaitingSiriDialog = false
        }
        guard current == request else { return result }
        let postCommandWasDiscover = DiscoverQueueService.shared.isPlayingFromDiscoverQueue
        var postCommandGeneration: UInt64? = searchTask == nil ? MediaManager.shared.playbackIntentGeneration : nil
        var heardDuringRun = false
        if searchTask == nil, MediaManager.shared.playbackIntentGeneration != songsStartedBefore {
            heardDuringRun = await Self.waitUntilHeard(until: Date().addingTimeInterval(1.5))
        }
        guard current == request else { return result }
        if let gen = postCommandGeneration, MediaManager.shared.playbackIntentGeneration != gen {
            // An internal Discover failure auto-advance before first audio is not a user override.
            if !heardDuringRun,
               postCommandWasDiscover,
               DiscoverQueueService.shared.isPlayingFromDiscoverQueue,
               !MediaManager.shared.isUserPaused {
                postCommandGeneration = MediaManager.shared.playbackIntentGeneration
            } else {
                finish()
                return result
            }
        }
        watchTask = Task { [weak self] in
            await self?.keepTrying(
                songsStartedBefore: songsStartedBefore,
                postStartGeneration: postCommandGeneration,
                postStartWasDiscover: postCommandWasDiscover,
                alreadyHeard: heardDuringRun
            )
            guard let self, self.request == current, !Task.isCancelled else { return }
            self.finish()
        }
        return result
    }

    /// Finding a song that outlives Siri's answer. A newer Siri request cancels it.
    func search(_ work: @escaping @MainActor () async -> Void) {
        searchTask?.cancel()
        // Defer silent `.mixWithOthers` activation until after Siri's dialog returns (unless background time is nearly
        // exhausted) to avoid disrupting active Siri + Apple Maps navigation sessions.
        if !isAwaitingSiriDialog || UIApplication.shared.backgroundTimeRemaining < 10 {
            stayAwake()
        }
        searchTask = Task {
            await work()
            if !Task.isCancelled {
                self.searchTask = nil
                MediaManager.shared.recordSiriStartAttempt()
            }
        }
    }

    func stopSilencePublic() {
        stopSilence()
    }

    /// Informs the user when the requested song couldn't be reached, without replacing it with a random song.
    func playSavedInstead(of label: String, artist: String, expectedGeneration: UInt64? = nil) async {
        let manager = MediaManager.shared
        let expectedGen = expectedGeneration ?? manager.playbackIntentGeneration
        guard !Task.isCancelled, manager.playbackIntentGeneration == expectedGen else { return }
        await say("I couldn't reach \(label) right now. Ask me again in a moment.")
        guard !Task.isCancelled, manager.playbackIntentGeneration == expectedGen else { return }
    }

    /// Siri has already gone, so the app speaks for itself.
    private func say(_ text: String) async {
        stopSilence()
        DebugLogBuffer.shared.append("MJRM Siri start says: \(text)")
        voice.speak(AVSpeechUtterance(string: text))
        let limit = Date().addingTimeInterval(8)
        repeat {
            try? await Task.sleep(nanoseconds: 200_000_000)
        } while voice.isSpeaking && Date() < limit && !Task.isCancelled
    }

    /// True once the player's clock is moving.
    static func waitUntilHeard(until deadline: Date) async -> Bool {
        var last = MediaManager.shared.soundPosition
        while Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 150_000_000)
            let now = MediaManager.shared.soundPosition
            if isMoving(from: last, to: now) { return true }
            last = now
        }
        return false
    }

    nonisolated static func isMoving(from old: Double?, to new: Double?) -> Bool {
        guard let old, let new else { return false }
        return new > old + 0.02
    }

    /// Whether the app should be making sound because of this request, rather than because of a song left from before.
    nonisolated static func shouldBePlaying(
        startedASong: Bool,
        wasPlayingAlready: Bool,
        userDidPause: Bool,
        isStillSearching: Bool
    ) -> Bool {
        startedASong && !userDidPause && !isStillSearching
    }

    private func keepTrying(
        songsStartedBefore: UInt64,
        postStartGeneration: UInt64? = nil,
        postStartWasDiscover: Bool = false,
        alreadyHeard: Bool = false
    ) async {
        let manager = MediaManager.shared
        let giveUp = Date().addingTimeInterval(120)
        var loadWindowStart = Date()
        var deadline = loadWindowStart.addingTimeInterval(Self.retrySeconds)
        var secondsHeard = 0
        var everHeard = alreadyHeard
        var tries = 0
        var last = manager.soundPosition
        var expectedGeneration = postStartGeneration
        var expectedGenerationWasDiscover = postStartGeneration != nil ? postStartWasDiscover : false
        var interruptedSpeakerFreeSince: Date?
        while Date() < min(deadline, giveUp) {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            if searchTask != nil {
                expectedGeneration = nil
                expectedGenerationWasDiscover = false
                interruptedSpeakerFreeSince = nil
                loadWindowStart = Date()
                deadline = loadWindowStart.addingTimeInterval(Self.retrySeconds)
                last = manager.soundPosition
                if silence?.isPlaying != true { stayAwake() }
                continue
            }
            let currentGen = manager.playbackIntentGeneration
            if let expectedGen = expectedGeneration {
                // Any track change (foreground, background, lock screen, CarPlay, AirPods) stops keepTrying immediately,
                // EXCEPT internal Discover failure auto-advances while still waiting for first audio.
                if currentGen != expectedGen {
                    let isInternalDiscoverAdvance = !everHeard
                        && expectedGenerationWasDiscover
                        && DiscoverQueueService.shared.isPlayingFromDiscoverQueue
                        && !manager.isUserPaused
                    if isInternalDiscoverAdvance {
                        expectedGeneration = currentGen
                        loadWindowStart = Date()
                        deadline = min(loadWindowStart.addingTimeInterval(Self.retrySeconds), giveUp)
                        tries = 0
                        interruptedSpeakerFreeSince = nil
                    } else {
                        return
                    }
                }
            } else {
                expectedGeneration = currentGen
                expectedGenerationWasDiscover = DiscoverQueueService.shared.isPlayingFromDiscoverQueue
            }
            let startedASong = currentGen != songsStartedBefore
            guard Self.shouldBePlaying(
                startedASong: startedASong,
                wasPlayingAlready: manager.hasActiveOrInterruptedPlayback,
                userDidPause: manager.isUserPaused,
                isStillSearching: false
            ) else { return }

            // While Discover is internally resolving a failure replacement before first audio, wait instead of retrying.
            if !everHeard && expectedGenerationWasDiscover && DiscoverQueueService.shared.isResolvingPlayback {
                interruptedSpeakerFreeSince = nil
                continue
            }

            // If the requested track is actively loading/buffering and hasn't failed, extend wait up to ~60s.
            let isActivelyBuffering = manager.currentItem != nil
                && manager.player?.timeControlStatus == .waitingToPlayAtSpecifiedRate
                && manager.player?.currentItem?.status != .failed
            if isActivelyBuffering {
                let extendedCap = min(loadWindowStart.addingTimeInterval(Self.bufferingGraceSeconds), giveUp)
                if deadline < extendedCap {
                    deadline = extendedCap
                }
            }

            let now = manager.soundPosition
            defer { last = now }
            if Self.isMoving(from: last, to: now) {
                secondsHeard += 1
                everHeard = true
                interruptedSpeakerFreeSince = nil
                stopSilence()
                // Siri can still cut in when it speaks its answer, so make sure the song lasts.
                if secondsHeard >= 3 { return }
                continue
            }
            if let now, now > 0.5 {
                everHeard = true
            }
            secondsHeard = 0
            // Yield while Siri/system interruption is active or MediaManager's own interruption resume loop is running.
            // If Siri's card dismissed without posting `.ended`, `isAudioInterrupted` can stay stuck while
            // `isOtherAudioPlaying` is false — allow retry after a ~1.5s grace period once the speaker is free.
            let otherAudioPlaying = AVAudioSession.sharedInstance().isOtherAudioPlaying
            let interruptionClearedOrStuck: Bool
            if !manager.isAudioInterrupted {
                interruptedSpeakerFreeSince = nil
                interruptionClearedOrStuck = true
            } else if !otherAudioPlaying {
                let freeSince = interruptedSpeakerFreeSince ?? Date()
                interruptedSpeakerFreeSince = freeSince
                interruptionClearedOrStuck = Date().timeIntervalSince(freeSince) >= Self.stuckInterruptionGraceSeconds
            } else {
                interruptedSpeakerFreeSince = nil
                interruptionClearedOrStuck = false
            }
            guard startedASong,
                  interruptionClearedOrStuck,
                  !manager.hasActiveInterruptionResumeTask,
                  manager.needsPlaybackRetry,
                  !otherAudioPlaying else { continue }
            manager.recordSiriStartAttempt()
            tries += 1
            let started = manager.retrySiriStart(mayMix: tries > Self.triesBeforeMixing)
            DebugLogBuffer.shared.append("MJRM Siri start, try \(tries): \(started ? "started" : "not yet")")
        }
        DebugLogBuffer.shared.append("MJRM Siri start gave up")
        // The speaker is free or the stream failed and never came through.
        let streamFailedOrFree = manager.player?.currentItem?.status == .failed
            || (!manager.isAudioInterrupted && !manager.needsPlaybackRetry)
        guard !everHeard,
              secondsHeard == 0,
              manager.soundPosition == nil,
              streamFailedOrFree,
              manager.playbackIntentGeneration != songsStartedBefore,
              let song = manager.currentItem,
              song.relativePath.hasPrefix("__remote__/"),
              !(manager.isPlaying && (manager.bufferedAheadSeconds > 0 || manager.currentTime > 0.5)) else { return }
        if let expectedGen = expectedGeneration, manager.playbackIntentGeneration != expectedGen { return }
        await playSavedInstead(of: song.displayTitle, artist: song.artist ?? "", expectedGeneration: expectedGeneration)
    }

    private func finish() {
        watchTask = nil
        let wasSilent = silence != nil
        stopSilence()
        let manager = MediaManager.shared
        if wasSilent, !manager.isPlaybackTransitioningOrInterrupted, !ImportKeepAlive.shared.isRunning {
            let session = AVAudioSession.sharedInstance()
            if manager.currentItem == nil || manager.isUserPaused {
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
            }
            try? session.setCategory(.playback, mode: .default)
        }
        endBackgroundTask()
        BackgroundWorkCoordinator.shared.refreshBackgroundState()
    }

    /// Plays silence that mixes with everything, so iOS doesn't put the app to sleep before the song is found.
    private func stayAwake() {
        let manager = MediaManager.shared
        guard UIApplication.shared.applicationState == .background,
              !manager.isPlaybackTransitioningOrInterrupted,
              !ImportKeepAlive.shared.isRunning else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let player = try silence ?? AVAudioPlayer(data: ImportKeepAlive.silentWAV(seconds: 2))
            player.numberOfLoops = -1
            silence = player.play() ? player : nil
        } catch {
            silence = nil
            DebugLogBuffer.shared.append("MJRM Siri start couldn't stay awake: \(error.localizedDescription)")
        }
    }

    private func stopSilence() {
        silence?.stop()
        silence = nil
    }

    private func beginBackgroundTask() {
        endBackgroundTask()
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "MuseJRM.SiriStart") {
            MainActor.assumeIsolated { SiriPlaybackStarter.shared.endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }
}
