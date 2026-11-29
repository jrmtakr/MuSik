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
        while true {
            let sent = Date()
            DispatchQueue.main.async { [weak self] in
                self?.answer(sentAt: sent, song: MediaManager.shared.currentItem?.fileName ?? "-")
            }
            Thread.sleep(forTimeInterval: 0.25)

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
        lastAnswer = now
        currentSong = song
        ongoingReported = false
        // Pings queued during one freeze all arrive together; only the oldest (longest delay) is logged.
        let shouldLog = delay >= Self.reportThresholdSeconds && sentAt > lastLoggedAt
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
enum PlaybackStartGate {
    static func waitForPlaybackToStart(maxSeconds: Double = 8) async {
        let deadline = Date().addingTimeInterval(maxSeconds)
        while Date() < deadline {
            let manager = MediaManager.shared
            if !manager.isPlaying || manager.currentTime > 0.3 { return }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }
}
