import Foundation
import os

/// Writes a line to the Wi-Fi debug log whenever the main thread (screen + playback controls) stops responding
/// for more than a second, with the song that was playing, so freezes can be traced without a cable.
final class MainThreadHangWatchdog: @unchecked Sendable {
    static let shared = MainThreadHangWatchdog()

    /// Freezes shorter than this aren't noticeable and aren't logged.
    static let reportThresholdSeconds: Double = 1.0

    private static let logger = Logger(subsystem: "com.personal.musicplayer.offline", category: "Hang")
    private let lock = NSLock()
    private var started = false
    private var lastAnswer = Date()
    private var lastLoggedAt = Date.distantPast
    private var ongoingReported = false
    private var currentSong = "-"
    private var ignorePingsBefore = Date.distantPast
    private var lastLoopAt = Date()
    private var isPaused = false

    /// While the app is in the background nothing is on screen to freeze, so the main thread isn't woken four
    /// times a second to check (less work while the screen is locked).
    func setPaused(_ paused: Bool) {
        lock.lock()
        isPaused = paused
        let now = Date()
        lastAnswer = now
        ignorePingsBefore = now
        ongoingReported = false
        lock.unlock()
    }

    /// A gap this long between the tracker's own checks (normally 0.25s apart) means iOS paused the app.
    static let suspensionGapSeconds: Double = 2.0

    /// True when a ping's delay should count as a freeze: it was sent after the app last resumed and waited at
    /// least the report threshold. Kept separate so it can be tested.
    static func countsAsFreeze(sentAt: Date, delay: Double, ignoreBefore: Date) -> Bool {
        sentAt >= ignoreBefore && delay >= reportThresholdSeconds
    }

    private init() {}

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        started = true
        lastAnswer = Date()
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "MuseJRM.HangWatchdog"
        thread.qualityOfService = .utility
        thread.start()
    }

    /// Text of the line logged for a freeze. Kept separate so it can be tested.
    static func hangLine(seconds: Double, song: String, ongoing: Bool) -> String {
        let secs = String(format: "%.1f", seconds)
        return ongoing
            ? "MJRM hang ongoing seconds=\(secs) song=\(song)"
            : "MJRM hang seconds=\(secs) song=\(song)"
    }

    private func run() {
        var lastLoop = Date()
        while true {
            // When iOS pauses the app (home screen, locked, nothing playing) this thread stops too. A long gap
            // between loops means the app was paused, not frozen: forget that time instead of reporting it.
            let loopStart = Date()
            if loopStart.timeIntervalSince(lastLoop) > Self.suspensionGapSeconds {
                lock.lock()
                lastAnswer = loopStart
                ignorePingsBefore = loopStart
                ongoingReported = false
                lock.unlock()
            }
            lastLoop = loopStart
            lock.lock()
            lastLoopAt = loopStart
            let paused = isPaused
            if paused {
                lastAnswer = loopStart
                ignorePingsBefore = loopStart
            }
            lock.unlock()
            if paused {
                Thread.sleep(forTimeInterval: 1.0)
                lastLoop = Date()
                lock.lock()
                lastLoopAt = lastLoop
                lock.unlock()
                continue
            }
            let sent = Date()
            DispatchQueue.main.async { [weak self] in
                self?.answer(sentAt: sent, song: MediaManager.shared.currentItem?.fileName ?? "-")
            }
            Thread.sleep(forTimeInterval: 0.25)
            let woke = Date()
            if woke.timeIntervalSince(sent) > Self.suspensionGapSeconds {
                // Paused by iOS during the sleep: not a freeze.
                lock.lock()
                lastAnswer = woke
                ignorePingsBefore = woke
                lastLoopAt = woke
                lock.unlock()
                lastLoop = woke
                continue
            }

            lock.lock()
            let silence = Date().timeIntervalSince(lastAnswer)
            let song = currentSong
            let shouldReportOngoing = silence >= 5 && !ongoingReported
            if shouldReportOngoing { ongoingReported = true }
            lock.unlock()
            if shouldReportOngoing {
                emit(Self.hangLine(seconds: silence, song: song, ongoing: true))
            }
        }
    }

    private func answer(sentAt: Date, song: String) {
        let now = Date()
        let delay = now.timeIntervalSince(sentAt)
        lock.lock()
        // If this thread hasn't checked in for a while, the whole app was paused and has just resumed; the main
        // thread is answering pings from before the pause, which aren't freezes.
        if now.timeIntervalSince(lastLoopAt) > Self.suspensionGapSeconds {
            ignorePingsBefore = now
        }
        lastAnswer = now
        currentSong = song
        ongoingReported = false
        // Pings queued during one freeze all arrive together; only the oldest (longest delay) is logged.
        let shouldLog = Self.countsAsFreeze(sentAt: sentAt, delay: delay, ignoreBefore: ignorePingsBefore)
            && sentAt > lastLoggedAt
        if shouldLog { lastLoggedAt = now }
        lock.unlock()
        if shouldLog {
            emit(Self.hangLine(seconds: delay, song: song, ongoing: false))
        }
    }

    private func emit(_ line: String) {
        Self.logger.notice("\(line, privacy: .public)")
        DebugLogBuffer.shared.append(line)
    }
}

/// Heavy song analysis (decoding a whole .webm, running the speech model) competing with a song that is just
/// starting made playback sit at 0:00 for several seconds ("couldn't even look in my eyes"). Analysis steps wait
/// here until the new song is actually playing, for at most a few seconds.
@MainActor
/// Lyric analysis (vocal separation, the speech model, word timing) waits for the song to get going first, so
/// starting a song and saving it always come before the heavy work.
enum PlaybackStartGate {
    /// Seconds of the song that play before analysis starts.
    static let settleSeconds = 4.0

    static func waitForPlaybackToStart(maxSeconds: Double = 12) async {
        let deadline = Date().addingTimeInterval(maxSeconds)
        // Give a song that was just tapped a moment to begin, so "not playing yet" isn't taken as "paused".
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        while Date() < deadline {
            let manager = MediaManager.shared
            if hasSettled(isPlaying: manager.isPlaying, currentTime: manager.currentTime) { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// Paused (nothing to wait for), or a few seconds into the song.
    static func hasSettled(isPlaying: Bool, currentTime: Double) -> Bool {
        !isPlaying || currentTime >= settleSeconds
    }
}
