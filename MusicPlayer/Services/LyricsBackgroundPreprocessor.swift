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
    private static let failedCooldownKey = "musejrm.lyricsBGPreprocess.cooldownUntil.v2"
    private static let failedCooldownSeconds: TimeInterval = 24 * 60 * 60
    private static let instrumentalCooldownSeconds: TimeInterval = 14 * 24 * 60 * 60
    private static let nominalSleepNanoseconds: UInt64 = 500_000_000
    private static let fairSleepNanoseconds: UInt64 = 3_000_000_000
    private static let thermalThrottleSleepNanoseconds: UInt64 = 30_000_000_000

    private var isRegistered = false
    /// Relative path of the local track currently being aligned in the background, if any.
    private(set) var activeRelativePath: String?
    /// Timestamp when battery monitoring was enabled for the active BG task so brief initial `.unknown` states are tolerated.
    private var batteryMonitoringStartedAt: Date?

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
        let wasBatteryMonitoringEnabled = UIDevice.current.isBatteryMonitoringEnabled
        UIDevice.current.isBatteryMonitoringEnabled = true
        batteryMonitoringStartedAt = Date()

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
                UIDevice.current.isBatteryMonitoringEnabled = wasBatteryMonitoringEnabled
                taskHandle.complete(task, success: false)
                return
            }

            BGProcessingMLAllowance.isActive = true
            defer {
                BGProcessingMLAllowance.isActive = false
                self.activeRelativePath = nil
                self.batteryMonitoringStartedAt = nil
                taskHandle.setPrefetch(nil)
                UIDevice.current.isBatteryMonitoringEnabled = wasBatteryMonitoringEnabled
            }

            // Allow a brief settling window if iOS initially reports `.unknown` right after enabling battery monitoring.
            if UIDevice.current.batteryState == .unknown {
                for _ in 0..<5 {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    if Task.isCancelled || UIDevice.current.batteryState != .unknown { break }
                }
            }

            guard AppSettings.isLyricAnalysisEnabled,
                  WhisperTranscriptionEngine.primaryModelOnPhone,
                  WhisperTranscriptionEngine.neuralAlreadySetUp else {
                await self.releaseModelsAndCleanup()
                taskHandle.complete(task, success: true)
                return
            }

            let queue = await self.buildPriorityQueue()
            var processedCount = 0
            var tierBQueue: [(item: MediaItem, prefetchedCandidates: [ResolvedTrackLyrics]?)] = []

            // MARK: Pass 1 (Tier A — ForcedAligner-only, skips Whisper, 1-item lookahead prefetch)
            var nextPrefetchTask: Task<[ResolvedTrackLyrics], Never>? = nil
            defer { nextPrefetchTask?.cancel() }

            for index in queue.indices {
                let item = queue[index]
                let currentPrefetchTask = nextPrefetchTask
                nextPrefetchTask = nil
                taskHandle.setPrefetch(nil)

                guard await self.waitForThermalClearanceIfNeeded() else {
                    currentPrefetchTask?.cancel()
                    break
                }
                if SyncedLyricsService.shared.hasFinalizedDiskCache(for: item) {
                    currentPrefetchTask?.cancel()
                    continue
                }

                // Start 1-item lookahead candidate prefetch for item[index + 1] while aligning item[index].
                if index + 1 < queue.count {
                    let nextItem = queue[index + 1]
                    if !SyncedLyricsService.shared.hasFinalizedDiskCache(for: nextItem) {
                        let nextTitle = nextItem.displayTitle
                        let nextArtist = nextItem.hasKnownArtist ? nextItem.displayArtist : ""
                        let nextDuration = nextItem.durationSeconds
                        let prefetch = Task { @MainActor in
                            guard !Task.isCancelled else { return [ResolvedTrackLyrics]() }
                            return await SyncedLyricsService.shared.prefetchCandidatesForImport(
                                item: nextItem,
                                title: nextTitle,
                                artist: nextArtist,
                                duration: nextDuration
                            )
                        }
                        nextPrefetchTask = prefetch
                        taskHandle.setPrefetch(prefetch)
                    }
                }

                let prefetchedCandidates: [ResolvedTrackLyrics]?
                if let currentPrefetchTask {
                    let resolved = await currentPrefetchTask.value
                    prefetchedCandidates = Task.isCancelled ? nil : resolved
                } else {
                    prefetchedCandidates = nil
                }
                guard !Task.isCancelled else { break }

                let key = SyncedLyricsService.shared.cacheKey(for: item)
                let title = item.displayTitle
                let artist = item.hasKnownArtist ? item.displayArtist : ""
                let langCtx = SongAudioListener.detectLanguageContext(
                    title: title,
                    artist: artist.isEmpty ? nil : artist
                )

                self.activeRelativePath = item.relativePath
                let aligned = await SyncedLyricsService.shared.fetchAndAlignDuringImport(
                    item: item,
                    title: title,
                    artist: artist,
                    duration: item.durationSeconds,
                    heard: nil,
                    prefetchedCandidates: prefetchedCandidates,
                    isNonEnglish: langCtx.isNonEnglish,
                    allowTranscriptionRescue: false,
                    listenedBy: .backup,
                    verifiedWithoutHeard: true
                )
                if self.activeRelativePath == item.relativePath {
                    self.activeRelativePath = nil
                }

                if aligned {
                    if let current = SyncedLyricsService.shared.currentLyrics,
                       current.cacheKey == key {
                        await SyncedLyricsService.shared.saveToDiskImmediately(current)
                    }
                    self.clearFailure(cacheKey: key)
                    processedCount += 1
                } else if !Task.isCancelled {
                    tierBQueue.append((item: item, prefetchedCandidates: prefetchedCandidates))
                }

                // Clear VocalSeparator cache once per song after alignment attempt.
                await VocalSeparator.shared.clearCache()
                SongAudioListener.sweepOrphanedTempAudioFiles()

                guard await self.sleepForAdaptiveCooldown() else { break }
            }

            nextPrefetchTask?.cancel()
            nextPrefetchTask = nil
            taskHandle.setPrefetch(nil)

            // MARK: Pass 2 (Tier B — Whisper fallback for tracks that Tier A did not finalize)
            if !tierBQueue.isEmpty && !Task.isCancelled {
                // Release ForcedAligner once before running Whisper across Tier B tracks.
                await ForcedAligner.shared.releaseModelKeepingReadyStatus()

                for entry in tierBQueue {
                    let item = entry.item
                    guard await self.waitForThermalClearanceIfNeeded() else { break }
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

                    self.activeRelativePath = item.relativePath
                    let summary: SongAudioListener.ListenSummary
                    if let cachedSummary = WholeSongAIService.shared.cachedListenSummary(for: item) {
                        summary = cachedSummary
                    } else {
                        let freshSummary = await SongAudioListener.listenWithSummary(
                            to: item.fileURL,
                            titleHint: title,
                            artistHint: artist.isEmpty ? nil : artist,
                            allowModelDownload: false,
                            skipBackupWhenModelCanListenLater: true
                        )
                        if freshSummary.listenedBy != .waitingForModel {
                            WholeSongAIService.shared.cacheListenSummary(freshSummary, for: item)
                        }
                        summary = freshSummary
                    }

                    guard !Task.isCancelled else {
                        if self.activeRelativePath == item.relativePath {
                            self.activeRelativePath = nil
                        }
                        break
                    }
                    if summary.listenedBy == .waitingForModel {
                        if self.activeRelativePath == item.relativePath {
                            self.activeRelativePath = nil
                        }
                        break
                    }

                    if summary.isMostlyInstrumental && summary.words.isEmpty {
                        if self.activeRelativePath == item.relativePath {
                            self.activeRelativePath = nil
                        }
                        self.recordFailure(cacheKey: key, isMostlyInstrumental: true)
                        await VocalSeparator.shared.clearCache()
                        SongAudioListener.sweepOrphanedTempAudioFiles()
                        guard await self.sleepForAdaptiveCooldown() else { break }
                        continue
                    }

                    let aligned = await SyncedLyricsService.shared.fetchAndAlignDuringImport(
                        item: item,
                        title: title,
                        artist: artist,
                        duration: item.durationSeconds,
                        heard: summary.words,
                        prefetchedCandidates: entry.prefetchedCandidates,
                        isNonEnglish: langCtx.isNonEnglish,
                        listenedBy: summary.listenedBy
                    )
                    if self.activeRelativePath == item.relativePath {
                        self.activeRelativePath = nil
                    }

                    if aligned {
                        if let current = SyncedLyricsService.shared.currentLyrics,
                           current.cacheKey == key {
                            await SyncedLyricsService.shared.saveToDiskImmediately(current)
                        }
                        self.clearFailure(cacheKey: key)
                        processedCount += 1
                    } else if !Task.isCancelled {
                        self.recordFailure(cacheKey: key, isMostlyInstrumental: summary.isMostlyInstrumental)
                    }

                    // Clear VocalSeparator cache once per song after final alignment.
                    await VocalSeparator.shared.clearCache()
                    SongAudioListener.sweepOrphanedTempAudioFiles()

                    guard await self.sleepForAdaptiveCooldown() else { break }
                }
            }

            await self.releaseModelsAndCleanup()
            if !Task.isCancelled {
                let hasMore = await self.hasEligibleUncachedTrackAsync()
                if hasMore {
                    self.scheduleIfNeeded()
                }
            }
            Self.logger.notice("MJRM lyricsBG finished processed=\(processedCount) tierB=\(tierBQueue.count) cancelled=\(Task.isCancelled)")
            taskHandle.complete(task, success: !Task.isCancelled)
        }
        taskHandle.setWorker(worker)
    }

    // MARK: - Priority Queue & Eligibility

    private func buildPriorityQueue() async -> [MediaItem] {
        let (currentItem, upNextSnapshot, itemsSnapshot) = await MainActor.run {
            (MediaManager.shared.currentItem, MediaManager.shared.upNextItems, MediaManager.shared.items)
        }
        var result: [MediaItem] = []
        var seenPaths = Set<String>()
        let cooldownMap = loadCooldownMap()
        let now = Date().timeIntervalSince1970

        func appendIfEligible(_ item: MediaItem) {
            guard !seenPaths.contains(item.relativePath) else { return }
            guard isEligibleLocalTrack(item, cooldownMap: cooldownMap, now: now) else { return }
            seenPaths.insert(item.relativePath)
            result.append(item)
        }

        // 1. Current track + Up Next queue
        if let current = currentItem {
            appendIfEligible(current)
        }
        for item in upNextSnapshot {
            appendIfEligible(item)
        }

        // 2. Tracks explicitly waiting for the lyrics model
        let waitingKeys = SyncedLyricsService.shared.waitingForModelKeys
        if !waitingKeys.isEmpty {
            for item in itemsSnapshot {
                let key = SyncedLyricsService.shared.cacheKey(for: item)
                if waitingKeys.contains(key) {
                    appendIfEligible(item)
                }
            }
        }

        // 3. Remaining local library tracks
        for item in itemsSnapshot {
            appendIfEligible(item)
        }

        return result
    }

    private func hasEligibleUncachedTrackAsync() async -> Bool {
        let (currentItem, upNextSnapshot, itemsSnapshot) = await MainActor.run {
            (MediaManager.shared.currentItem, MediaManager.shared.upNextItems, MediaManager.shared.items)
        }
        return hasEligibleUncachedTrack(currentItem: currentItem, upNext: upNextSnapshot, items: itemsSnapshot)
    }

    private func hasEligibleUncachedTrack() -> Bool {
        let currentItem = MediaManager.shared.currentItem
        let upNextSnapshot = MediaManager.shared.upNextItems
        let itemsSnapshot = MediaManager.shared.items
        return hasEligibleUncachedTrack(currentItem: currentItem, upNext: upNextSnapshot, items: itemsSnapshot)
    }

    private func hasEligibleUncachedTrack(
        currentItem: MediaItem?,
        upNext: [MediaItem],
        items: [MediaItem]
    ) -> Bool {
        let cooldownMap = loadCooldownMap()
        let now = Date().timeIntervalSince1970
        if let current = currentItem,
           isEligibleLocalTrack(current, cooldownMap: cooldownMap, now: now) {
            return true
        }
        if upNext.contains(where: { isEligibleLocalTrack($0, cooldownMap: cooldownMap, now: now) }) {
            return true
        }
        return items.contains(where: { isEligibleLocalTrack($0, cooldownMap: cooldownMap, now: now) })
    }

    private func isEligibleLocalTrack(
        _ item: MediaItem,
        cooldownMap: [String: TimeInterval],
        now: TimeInterval
    ) -> Bool {
        guard !item.isHLS,
              !item.relativePath.hasPrefix("__remote__/"),
              !item.relativePath.hasPrefix("__queued_remote__/") else {
            return false
        }
        let key = SyncedLyricsService.shared.cacheKey(for: item)
        if isInFailedCooldown(cacheKey: key, cooldownMap: cooldownMap, now: now) {
            return false
        }
        guard !SyncedLyricsService.shared.hasFinalizedDiskCache(for: item) else {
            return false
        }
        return FileManager.default.fileExists(atPath: item.fileURL.path)
    }

    // MARK: - Device, Thermal & Model Guards

    private func canContinueHardwareConditions() -> Bool {
        guard !Task.isCancelled, AppSettings.isLyricAnalysisEnabled else { return false }
        let batteryState = UIDevice.current.batteryState
        switch batteryState {
        case .charging, .full:
            break
        case .unknown:
            // Tolerate brief `.unknown` right after enabling battery monitoring; abort once past the grace window.
            guard let startedAt = batteryMonitoringStartedAt,
                  Date().timeIntervalSince(startedAt) < 5.0 else {
                return false
            }
        case .unplugged:
            return false
        @unknown default:
            return false
        }
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        return true
    }

    /// Waits in 30s increments while thermal state is `.serious` or `.critical`, releasing ML models during the wait.
    private func waitForThermalClearanceIfNeeded() async -> Bool {
        var releasedForThermal = false
        while canContinueHardwareConditions() {
            switch ProcessInfo.processInfo.thermalState {
            case .nominal, .fair:
                return true
            case .serious, .critical:
                if !releasedForThermal {
                    releasedForThermal = true
                    await releaseModelsAndCleanup()
                }
                Self.logger.debug("MJRM lyricsBG thermal throttle active; models released, sleeping 30s")
                do {
                    try await Task.sleep(nanoseconds: Self.thermalThrottleSleepNanoseconds)
                } catch {
                    return false
                }
            @unknown default:
                if !releasedForThermal {
                    releasedForThermal = true
                    await releaseModelsAndCleanup()
                }
                do {
                    try await Task.sleep(nanoseconds: Self.thermalThrottleSleepNanoseconds)
                } catch {
                    return false
                }
            }
        }
        return false
    }

    private func sleepForAdaptiveCooldown() async -> Bool {
        guard canContinueHardwareConditions() else { return false }
        switch ProcessInfo.processInfo.thermalState {
        case .nominal:
            do {
                try await Task.sleep(nanoseconds: Self.nominalSleepNanoseconds)
            } catch {
                return false
            }
            return canContinueHardwareConditions()
        case .fair:
            do {
                try await Task.sleep(nanoseconds: Self.fairSleepNanoseconds)
            } catch {
                return false
            }
            return canContinueHardwareConditions()
        case .serious, .critical:
            return await waitForThermalClearanceIfNeeded()
        @unknown default:
            return await waitForThermalClearanceIfNeeded()
        }
    }

    private func releaseModelsAndCleanup() async {
        activeRelativePath = nil
        await WhisperTranscriptionEngine.shared.releaseModelIfIdleKeepingStatus()
        await ForcedAligner.shared.releaseModelKeepingReadyStatus()
        await VocalSeparator.shared.clearCache()
        await VocalSeparator.shared.releaseModelIfIdle()
        SongAudioListener.sweepOrphanedTempAudioFiles()
    }

    // MARK: - Failed & Instrumental Track Cooldown

    private func loadCooldownMap() -> [String: TimeInterval] {
        UserDefaults.standard.dictionary(forKey: Self.failedCooldownKey) as? [String: TimeInterval] ?? [:]
    }

    private func isInFailedCooldown(
        cacheKey: String,
        cooldownMap: [String: TimeInterval],
        now: TimeInterval
    ) -> Bool {
        guard let expiresAt = cooldownMap[cacheKey] else { return false }
        return now < expiresAt
    }

    private func recordFailure(cacheKey: String, isMostlyInstrumental: Bool = false) {
        let now = Date().timeIntervalSince1970
        let duration = isMostlyInstrumental ? Self.instrumentalCooldownSeconds : Self.failedCooldownSeconds
        var map = loadCooldownMap().filter { $0.value > now }
        map[cacheKey] = now + duration
        UserDefaults.standard.set(map, forKey: Self.failedCooldownKey)
        if isMostlyInstrumental {
            Self.logger.debug("MJRM lyricsBG instrumental cooldown recorded key=\(cacheKey)")
        }
    }

    private func clearFailure(cacheKey: String) {
        var map = loadCooldownMap()
        guard map.removeValue(forKey: cacheKey) != nil else { return }
        UserDefaults.standard.set(map, forKey: Self.failedCooldownKey)
    }
}

/// Thread-safe handle holding the active worker/prefetch tasks and one-shot `BGTask.setTaskCompleted(success:)` guard.
private final class BackgroundTaskHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var cancelled = false
    private var workerTask: Task<Void, Never>?
    private var prefetchTask: Task<[ResolvedTrackLyrics], Never>?

    func setWorker(_ task: Task<Void, Never>) {
        lock.lock()
        workerTask = task
        let alreadyCancelled = cancelled
        lock.unlock()
        if alreadyCancelled {
            task.cancel()
        }
    }

    func setPrefetch(_ task: Task<[ResolvedTrackLyrics], Never>?) {
        lock.lock()
        prefetchTask = task
        let alreadyCancelled = cancelled
        lock.unlock()
        if alreadyCancelled {
            task?.cancel()
        }
    }

    func cancelWorker() {
        lock.lock()
        cancelled = true
        let task = workerTask
        let prefetch = prefetchTask
        lock.unlock()
        prefetch?.cancel()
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
