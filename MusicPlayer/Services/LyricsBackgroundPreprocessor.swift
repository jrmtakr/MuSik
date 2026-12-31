import BackgroundTasks
import Foundation
import UIKit
import os

/// Pre-processes lyrics alignment for uncached local songs while the device is plugged in
/// and idle, using iOS `BGProcessingTask` so songs open with instant finalized lyrics.
@MainActor
final class LyricsBackgroundPreprocessor {
    static let shared = LyricsBackgroundPreprocessor()
    static let taskIdentifier = "com.personal.musicplayer.lyrics.preprocess"

    private static let logger = Logger(subsystem: "com.personal.musicplayer", category: "LyricsBGPreprocess")
    private static let failedCooldownKey = "musejrm.lyricsBGPreprocess.failedAt.v1"
    private static let failedCooldownSeconds: TimeInterval = 24 * 60 * 60
    private static let interSongSleepNanoseconds: UInt64 = 3_000_000_000

    private var isRegistered = false

    private init() {}

    /// Registers the `BGProcessingTask` handler. Must be called once in `AppDelegate.didFinishLaunchingWithOptions`.
    func register() {
        guard !isRegistered else { return }
        isRegistered = true
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: nil) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                LyricsBackgroundPreprocessor.shared.handle(task: processingTask)
            }
        }
    }

    /// Submits a charging-only `BGProcessingTaskRequest` if lyric analysis is enabled, the primary
    /// Whisper model is on-device and Neural Engine setup has completed, and at least one eligible
    /// local track still needs finalized lyrics.
    func scheduleIfNeeded() {
        guard AppSettings.isLyricAnalysisEnabled,
              WhisperTranscriptionEngine.primaryModelOnPhone,
              WhisperTranscriptionEngine.neuralAlreadySetUp,
              hasEligibleUncachedTrack() else {
            return
        }

        let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = Date(timeIntervalSinceNow: 120)
        do {
            try BGTaskScheduler.shared.submit(request)
            Self.logger.notice("MJRM lyricsBG scheduled charging pre-processing task")
        } catch {
            Self.logger.debug("MJRM lyricsBG schedule skipped: \(error.localizedDescription)")
        }
    }

    // MARK: - Task Execution

    func handle(task: BGProcessingTask) {
        let taskHandle = BackgroundTaskHandle()
        UIDevice.current.isBatteryMonitoringEnabled = true

        task.expirationHandler = { [weak self] in
            taskHandle.cancelWorker()
            BGProcessingMLAllowance.isActive = false
            Task { @MainActor in
                await self?.releaseModelsAndCleanup()
                self?.scheduleIfNeeded()
                taskHandle.complete(task, success: false)
            }
        }

        let worker = Task { @MainActor [weak self] in
            guard let self else {
                taskHandle.complete(task, success: false)
                return
            }

            BGProcessingMLAllowance.isActive = true
            defer { BGProcessingMLAllowance.isActive = false }

            guard AppSettings.isLyricAnalysisEnabled,
                  WhisperTranscriptionEngine.primaryModelOnPhone,
                  WhisperTranscriptionEngine.neuralAlreadySetUp else {
                await self.releaseModelsAndCleanup()
                taskHandle.complete(task, success: true)
                return
            }

            let queue = self.buildPriorityQueue()
            var processedCount = 0

            for item in queue {
                guard !Task.isCancelled, self.canContinueProcessing() else { break }
                if SyncedLyricsService.shared.hasFinalizedDiskCache(for: item) {
                    continue
                }

                let key = SyncedLyricsService.shared.cacheKey(for: item)
                let title = item.displayTitle
                let artist = item.hasKnownArtist ? item.displayArtist : ""
                let langCtx = SongAudioListener.detectLanguageContext(
                    title: title,
                    artist: artist.isEmpty ? nil : artist
                )

                let summary = await SongAudioListener.listenWithSummary(
                    to: item.fileURL,
                    titleHint: title,
                    artistHint: artist.isEmpty ? nil : artist,
                    allowModelDownload: false,
                    skipBackupWhenModelCanListenLater: true
                )

                guard !Task.isCancelled else { break }
                if summary.listenedBy == .waitingForModel {
                    break
                }

                let aligned = await SyncedLyricsService.shared.fetchAndAlignDuringImport(
                    item: item,
                    title: title,
                    artist: artist,
                    duration: item.durationSeconds,
                    heard: summary.words,
                    isNonEnglish: langCtx.isNonEnglish,
                    listenedBy: summary.listenedBy
                )

                if aligned {
                    if let current = SyncedLyricsService.shared.currentLyrics,
                       current.cacheKey == SyncedLyricsService.shared.cacheKey(for: item) {
                        await SyncedLyricsService.shared.saveToDiskImmediately(current)
                    }
                    self.clearFailure(cacheKey: key)
                    processedCount += 1
                } else if !Task.isCancelled {
                    self.recordFailure(cacheKey: key)
                }

                await VocalSeparator.shared.clearCache()
                SyncedLyricsService.sweepOrphanedTempAudioFiles()

                guard !Task.isCancelled, self.canContinueProcessing() else { break }
                try? await Task.sleep(nanoseconds: Self.interSongSleepNanoseconds)
            }

            await self.releaseModelsAndCleanup()
            if !Task.isCancelled && self.hasEligibleUncachedTrack() {
                self.scheduleIfNeeded()
            }
            Self.logger.notice("MJRM lyricsBG finished processed=\(processedCount) cancelled=\(Task.isCancelled)")
            taskHandle.complete(task, success: !Task.isCancelled)
        }
        taskHandle.setWorker(worker)
    }

    // MARK: - Priority Queue & Eligibility

    private func buildPriorityQueue() -> [MediaItem] {
        var result: [MediaItem] = []
        var seenPaths = Set<String>()

        func appendIfEligible(_ item: MediaItem) {
            guard !seenPaths.contains(item.relativePath) else { return }
            guard isEligibleLocalTrack(item) else { return }
            seenPaths.insert(item.relativePath)
            result.append(item)
        }

        // 1. Current track + Up Next queue
        if let current = MediaManager.shared.currentItem {
            appendIfEligible(current)
        }
        for item in MediaManager.shared.upNextItems {
            appendIfEligible(item)
        }

        // 2. Tracks explicitly waiting for the lyrics model
        let waitingKeys = SyncedLyricsService.shared.waitingForModelKeys
        if !waitingKeys.isEmpty {
            for item in MediaManager.shared.items {
                let key = SyncedLyricsService.shared.cacheKey(for: item)
                if waitingKeys.contains(key) {
                    appendIfEligible(item)
                }
            }
        }

        // 3. Remaining local library tracks
        for item in MediaManager.shared.items {
            appendIfEligible(item)
        }

        return result
    }

    private func hasEligibleUncachedTrack() -> Bool {
        if let current = MediaManager.shared.currentItem, isEligibleLocalTrack(current) {
            return true
        }
        if MediaManager.shared.upNextItems.contains(where: { isEligibleLocalTrack($0) }) {
            return true
        }
        return MediaManager.shared.items.contains(where: { isEligibleLocalTrack($0) })
    }

    private func isEligibleLocalTrack(_ item: MediaItem) -> Bool {
        guard !item.isHLS,
              !item.relativePath.hasPrefix("__remote__/"),
              !item.relativePath.hasPrefix("__queued_remote__/"),
              FileManager.default.fileExists(atPath: item.fileURL.path) else {
            return false
        }
        let key = SyncedLyricsService.shared.cacheKey(for: item)
        if isInFailedCooldown(cacheKey: key) {
            return false
        }
        return !SyncedLyricsService.shared.hasFinalizedDiskCache(for: item)
    }

    // MARK: - Device & Model Guards

    private func canContinueProcessing() -> Bool {
        guard !Task.isCancelled, AppSettings.isLyricAnalysisEnabled else { return false }
        let batteryState = UIDevice.current.batteryState
        guard batteryState == .charging || batteryState == .full else { return false }
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        let thermal = ProcessInfo.processInfo.thermalState
        guard thermal == .nominal || thermal == .fair else { return false }
        return true
    }

    private func releaseModelsAndCleanup() async {
        await WhisperTranscriptionEngine.shared.releaseModelIfIdleKeepingStatus()
        await ForcedAligner.shared.releaseModelKeepingReadyStatus()
        await VocalSeparator.shared.clearCache()
        await VocalSeparator.shared.releaseModelIfIdle()
        SyncedLyricsService.sweepOrphanedTempAudioFiles()
    }

    // MARK: - 24h Failed-Track Cooldown

    private func loadCooldownMap() -> [String: TimeInterval] {
        UserDefaults.standard.dictionary(forKey: Self.failedCooldownKey) as? [String: TimeInterval] ?? [:]
    }

    private func isInFailedCooldown(cacheKey: String) -> Bool {
        guard let failedAt = loadCooldownMap()[cacheKey] else { return false }
        return Date().timeIntervalSince1970 - failedAt < Self.failedCooldownSeconds
    }

    private func recordFailure(cacheKey: String) {
        let now = Date().timeIntervalSince1970
        var map = loadCooldownMap().filter { now - $0.value < Self.failedCooldownSeconds }
        map[cacheKey] = now
        UserDefaults.standard.set(map, forKey: Self.failedCooldownKey)
    }

    private func clearFailure(cacheKey: String) {
        var map = loadCooldownMap()
        guard map.removeValue(forKey: cacheKey) != nil else { return }
        UserDefaults.standard.set(map, forKey: Self.failedCooldownKey)
    }
}

/// Thread-safe handle holding the active worker task and one-shot `BGTask.setTaskCompleted(success:)` guard.
private final class BackgroundTaskHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var cancelled = false
    private var workerTask: Task<Void, Never>?

    func setWorker(_ task: Task<Void, Never>) {
        lock.lock()
        workerTask = task
        let alreadyCancelled = cancelled
        lock.unlock()
        if alreadyCancelled {
            task.cancel()
        }
    }

    func cancelWorker() {
        lock.lock()
        cancelled = true
        let task = workerTask
        lock.unlock()
        task?.cancel()
    }

    func complete(_ task: BGProcessingTask, success: Bool) {
        lock.lock()
        let shouldComplete = !completed
        completed = true
        lock.unlock()
        if shouldComplete {
            task.setTaskCompleted(success: success)
        }
    }
}
