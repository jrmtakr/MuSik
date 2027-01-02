import Foundation
import Observation
import SwiftUI
import UIKit
import UserNotifications

struct WrappedTrackSummary: Codable, Hashable, Sendable {
    var title: String
    var primaryArtist: String
    var relativePath: String?
}

struct WrappedArtistRecord: Codable, Hashable, Sendable {
    var canonicalName: String
    var genre: String?
    var totalSeconds: Double = 0
    var playCount: Int = 0
    var tracksSeconds: [String: Double] = [:]
    var tracksPlayCount: [String: Int] = [:]
    var trackPaths: [String: String] = [:]
}

struct WrappedYearStats: Codable, Hashable, Sendable {
    let year: Int
    var totalSeconds: Double = 0
    var totalPlays: Int = 0
    var artists: [String: WrappedArtistRecord] = [:]
    var secondsByMonth: [Int: Double] = [:]
    var secondsByHour: [Int: Double] = [:]
    var activeDayStrings: Set<String> = []
    var tracksGlobalSeconds: [String: Double] = [:]
    var tracksGlobalPlays: [String: Int] = [:]
    var tracksMeta: [String: WrappedTrackSummary] = [:]
}

struct WrappedPersistedDatabase: Codable, Sendable {
    var years: [Int: WrappedYearStats] = [:]
    var customArtistAliases: [String: String] = [:]
    var ignoredChannelNames: [String]? = nil
    var revealedYears: Set<Int> = []
    var reminderNotificationsEnabled: Bool = true
    var countConfirmedFilesOnly: Bool? = false
}

enum WrappedAuditReason: String, Hashable {
    case unknownArtist = "Unknown Artist"
    case suspectedChannel = "Uploader / Channel Tag"
    case uncataloguedArtist = "Unconfirmed Artist"
}

struct WrappedAuditItem: Identifiable, Hashable {
    var id: String { item.relativePath }
    let item: MediaItem
    let detectedArtist: String
    let detectedGenre: String?
    let trackedSeconds: Double
    let trackedPlays: Int
    let reason: WrappedAuditReason
}

struct WrappedArtistRanking: Identifiable, Hashable {
    var id: String { normalizedKey }
    let normalizedKey: String
    let canonicalName: String
    let genre: String?
    let totalSeconds: Double
    let playCount: Int
    let sharePercentage: Double
    let topTrackTitle: String?
    let trackEntries: [(title: String, seconds: Double, plays: Int, relativePath: String?)]

    static func == (lhs: WrappedArtistRanking, rhs: WrappedArtistRanking) -> Bool {
        lhs.normalizedKey == rhs.normalizedKey &&
            lhs.canonicalName == rhs.canonicalName &&
            lhs.totalSeconds == rhs.totalSeconds &&
            lhs.playCount == rhs.playCount
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(normalizedKey)
        hasher.combine(canonicalName)
        hasher.combine(totalSeconds)
        hasher.combine(playCount)
    }
}

struct WrappedTrackRanking: Identifiable, Hashable {
    var id: String { normalizedKey }
    let normalizedKey: String
    let title: String
    let primaryArtist: String
    let relativePath: String?
    let totalSeconds: Double
    let playCount: Int
}

struct WrappedSummaryReport {
    let scopeLabel: String
    let year: Int?
    let totalSeconds: Double
    let totalPlays: Int
    let namedArtists: [WrappedArtistRanking]
    let allArtists: [WrappedArtistRanking]
    let topSongs: [WrappedTrackRanking]
    let topGenres: [(genre: String, seconds: Double, percentage: Double)]
    let monthlyBreakdown: [(month: Int, label: String, seconds: Double)]
    let peakMonth: (month: Int, name: String, seconds: Double)?
    let peakHourLabel: String
    let activeDaysCount: Int
    let longestStreakDays: Int
    let personaTitle: String
    let personaSubtitle: String
    let personaSystemImage: String
    let strictConfirmedOnly: Bool
    let excludedUnconfirmedSeconds: Double

    var heroTopArtist: WrappedArtistRanking? {
        namedArtists.first ?? allArtists.first
    }

    var totalMinutes: Int {
        Int((totalSeconds / 60.0).rounded())
    }

    var formattedDurationHero: String {
        if totalSeconds >= 3600 {
            let hrs = totalSeconds / 3600.0
            return String(format: "%.1f hrs", hrs)
        }
        let roundedSeconds = Int(totalSeconds.rounded())
        if roundedSeconds < 60 {
            return "\(max(0, roundedSeconds)) sec"
        }
        let mins = max(1, Int((totalSeconds / 60.0).rounded()))
        return "\(mins) min"
    }
}

@Observable
final class ListeningWrappedService {
    static let shared = ListeningWrappedService()

    private static let dec1NotificationID = "musicplayer.wrapped.december1"
    private static let maxDirtyAgeBeforeForcedSave: TimeInterval = 15.0
    private static let normalSaveThrottleInterval: TimeInterval = 5.0
    private static let minCommitDeltaSeconds: Double = 0.05
    private static let lockScreenCoalesceToleranceSeconds: Double = 3.5

    private var db = WrappedPersistedDatabase()
    var pendingOpenWrappedSheet = false
    var shouldPresentDecemberPremiere = false
    private(set) var lastUpdatedTick: Date = .now

    // Active playback tracking state (wall-clock uptime heartbeat + Lock Screen mediaDelta cross-check)
    @ObservationIgnored private var activePlaybackInstanceID: UInt64?
    @ObservationIgnored private var activeTrackKey: String?
    @ObservationIgnored private var activeMetadataSignature: String?
    @ObservationIgnored private var activeSourcePath: String?
    @ObservationIgnored private var activeTrackTitle: String = ""
    @ObservationIgnored private var activeArtistName: String = ""
    @ObservationIgnored private var activeArtistGenre: String?
    @ObservationIgnored private var activeRelativePath: String?
    @ObservationIgnored private var lastHeartbeatUptime: TimeInterval?
    @ObservationIgnored private var lastCommittedMediaTime: Double?
    @ObservationIgnored private var activePlaybackRate: Double = 1.0
    @ObservationIgnored private var activeTrackDuration: Double?
    @ObservationIgnored private var activeSessionAccumulatedSeconds: Double = 0
    @ObservationIgnored private var didCountPlayForCurrentSession = false

    // Persistence state: max-dirty-age throttle + dedicated serial background queue + RecordFile spare backup
    @ObservationIgnored private let recordFile: RecordFile<WrappedPersistedDatabase>
    @ObservationIgnored private let persistenceQueue = DispatchQueue(
        label: "com.musejrm.listeningwrapped.persistence",
        qos: .utility
    )
    @ObservationIgnored private var pendingDiskSaveTask: Task<Void, Never>?
    @ObservationIgnored private var isDirty = false
    @ObservationIgnored private var dirtySinceUptime: TimeInterval?
    @ObservationIgnored private var lastNotificationRefreshAt: Date?
    @ObservationIgnored private var protectedDataObserver: NSObjectProtocol?
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []

    // Thread-safe snapshot so non-isolated callers (e.g. DiscoverQueueService) can read ignoredChannels safely
    @ObservationIgnored private let ignoredChannelsLock = NSLock()
    @ObservationIgnored private var cachedIgnoredChannels: Set<String> = []

    private static func makeStorageFileURL() -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("listening_wrapped.json")
    }

    var ignoredChannels: Set<String> {
        ignoredChannelsLock.lock()
        let copy = cachedIgnoredChannels
        ignoredChannelsLock.unlock()
        return copy
    }

    private func syncIgnoredChannelsCache() {
        let next = Set(db.ignoredChannelNames ?? [])
        ignoredChannelsLock.lock()
        cachedIgnoredChannels = next
        ignoredChannelsLock.unlock()
    }

    var countConfirmedFilesOnly: Bool {
        get { db.countConfirmedFilesOnly ?? false }
        set {
            db.countConfirmedFilesOnly = newValue
            lastUpdatedTick = .now
            scheduleDiskSave(immediate: true)
        }
    }

    var notificationsEnabled: Bool {
        get { db.reminderNotificationsEnabled }
        set {
            db.reminderNotificationsEnabled = newValue
            scheduleDiskSave(immediate: true)
            if newValue {
                Task { await requestPermissionAndScheduleDecemberDrop() }
            } else {
                UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.dec1NotificationID])
            }
        }
    }

    private init() {
        _ = LibraryRestore.recoverAtLaunch
        self.recordFile = RecordFile<WrappedPersistedDatabase>(url: Self.makeStorageFileURL())
        loadFromDisk(mergePreUnlockDelta: false)
        registerLifecycleObservers()
        evaluateDecemberPremiereIfNeeded()
    }

    deinit {
        if let obs = protectedDataObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    // MARK: - Playback Tracking

    func beginOrResumeSession(
        for item: MediaItem,
        resolvedTitle: String,
        resolvedArtistTag: String?,
        isArtistVerified: Bool = false,
        customGenre: String? = nil,
        playbackInstanceID: UInt64? = nil,
        mediaTime: Double? = nil,
        playbackRate: Double = 1.0,
        trackDuration: Double? = nil
    ) {
        let cleanTitle = Self.resolvedDisplayTitle(resolvedTitle, fallback: item.displayTitle)
        let fallbackKey = Self.makeFallbackSessionKey(
            path: item.relativePath,
            title: cleanTitle,
            artistTag: resolvedArtistTag,
            isArtistVerified: isArtistVerified
        )
        let metaSig = Self.makeMetadataSignature(
            path: item.relativePath,
            title: cleanTitle,
            artistTag: resolvedArtistTag,
            isArtistVerified: isArtistVerified,
            customGenre: customGenre
        )
        let cleanRate = Self.normalizedRate(playbackRate)
        let cleanMedia = Self.normalizedMediaTime(mediaTime)
        let cleanDuration = Self.normalizedDuration(trackDuration) ?? Self.normalizedDuration(item.durationSeconds)

        if isSameActiveSession(fallbackKey: fallbackKey, playbackInstanceID: playbackInstanceID) {
            if let playbackInstanceID, activePlaybackInstanceID == nil {
                activePlaybackInstanceID = playbackInstanceID
            }
            if let cleanDuration {
                activeTrackDuration = cleanDuration
            }

            // If already playing and metadata changed mid-song, commit pending delta first before refreshing labels.
            if activeMetadataSignature != metaSig {
                if lastHeartbeatUptime != nil {
                    commitPendingDelta(
                        isFinal: false,
                        mediaTime: cleanMedia,
                        playbackRate: cleanRate,
                        trackDuration: activeTrackDuration,
                        saveOnPauseOrFinal: false
                    )
                }
                applyActiveMetadata(
                    for: item,
                    cleanTitle: cleanTitle,
                    resolvedArtistTag: resolvedArtistTag,
                    isArtistVerified: isArtistVerified,
                    customGenre: customGenre,
                    fallbackKey: fallbackKey,
                    metadataSignature: metaSig
                )
            }

            activePlaybackRate = cleanRate
            if let cleanMedia {
                lastCommittedMediaTime = cleanMedia
            }
            if lastHeartbeatUptime == nil {
                lastHeartbeatUptime = ProcessInfo.processInfo.systemUptime
            }
            return
        }

        // Switching tracks cleanly commits any accumulated delta first
        commitPendingDelta(isFinal: true)

        activePlaybackInstanceID = playbackInstanceID
        applyActiveMetadata(
            for: item,
            cleanTitle: cleanTitle,
            resolvedArtistTag: resolvedArtistTag,
            isArtistVerified: isArtistVerified,
            customGenre: customGenre,
            fallbackKey: fallbackKey,
            metadataSignature: metaSig
        )
        activeTrackDuration = cleanDuration
        activePlaybackRate = cleanRate
        lastCommittedMediaTime = cleanMedia
        activeSessionAccumulatedSeconds = 0
        didCountPlayForCurrentSession = false
        lastHeartbeatUptime = ProcessInfo.processInfo.systemUptime
    }

    func recordPlaybackHeartbeat(
        for item: MediaItem?,
        resolvedTitle: String?,
        resolvedArtistTag: String?,
        isArtistVerified: Bool = false,
        customGenre: String? = nil,
        isPlaying: Bool,
        playbackInstanceID: UInt64? = nil,
        mediaTime: Double? = nil,
        playbackRate: Double = 1.0,
        trackDuration: Double? = nil
    ) {
        guard isPlaying, let item else {
            pauseSession(mediaTime: mediaTime, playbackRate: playbackRate)
            return
        }

        let cleanTitle = Self.resolvedDisplayTitle(resolvedTitle, fallback: item.displayTitle)
        let fallbackKey = Self.makeFallbackSessionKey(
            path: item.relativePath,
            title: cleanTitle,
            artistTag: resolvedArtistTag,
            isArtistVerified: isArtistVerified
        )
        let metaSig = Self.makeMetadataSignature(
            path: item.relativePath,
            title: cleanTitle,
            artistTag: resolvedArtistTag,
            isArtistVerified: isArtistVerified,
            customGenre: customGenre
        )

        if !isSameActiveSession(fallbackKey: fallbackKey, playbackInstanceID: playbackInstanceID) {
            beginOrResumeSession(
                for: item,
                resolvedTitle: cleanTitle,
                resolvedArtistTag: resolvedArtistTag,
                isArtistVerified: isArtistVerified,
                customGenre: customGenre,
                playbackInstanceID: playbackInstanceID,
                mediaTime: mediaTime,
                playbackRate: playbackRate,
                trackDuration: trackDuration
            )
            return
        }

        if let playbackInstanceID, activePlaybackInstanceID == nil {
            activePlaybackInstanceID = playbackInstanceID
        }
        let cleanRate = Self.normalizedRate(playbackRate)
        let cleanMedia = Self.normalizedMediaTime(mediaTime)
        if let dur = Self.normalizedDuration(trackDuration) ?? Self.normalizedDuration(item.durationSeconds) {
            activeTrackDuration = dur
        }

        // Mid-song metadata/auto-ID change under the same playbackInstanceID:
        // commit pending delta under old labels, then update active labels WITHOUT resetting playCount or accumulated time!
        if activeMetadataSignature != metaSig {
            if lastHeartbeatUptime != nil {
                commitPendingDelta(
                    isFinal: false,
                    mediaTime: cleanMedia,
                    playbackRate: cleanRate,
                    trackDuration: activeTrackDuration,
                    saveOnPauseOrFinal: false
                )
            }
            applyActiveMetadata(
                for: item,
                cleanTitle: cleanTitle,
                resolvedArtistTag: resolvedArtistTag,
                isArtistVerified: isArtistVerified,
                customGenre: customGenre,
                fallbackKey: fallbackKey,
                metadataSignature: metaSig
            )
            activePlaybackRate = cleanRate
            if let cleanMedia {
                lastCommittedMediaTime = cleanMedia
            }
            if lastHeartbeatUptime == nil {
                lastHeartbeatUptime = ProcessInfo.processInfo.systemUptime
            }
            return
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        if let prev = lastHeartbeatUptime {
            let wallDelta = nowUptime - prev
            if wallDelta >= 0.8 {
                let credited = computeCreditedDelta(
                    wallDelta: wallDelta,
                    mediaTime: cleanMedia,
                    playbackRate: cleanRate,
                    trackDuration: activeTrackDuration,
                    didFinishTrack: false
                )
                lastHeartbeatUptime = nowUptime
                activePlaybackRate = cleanRate
                if let cleanMedia {
                    lastCommittedMediaTime = cleanMedia
                }
                if credited >= Self.minCommitDeltaSeconds {
                    applyListeningDelta(seconds: credited, date: .now)
                }
            }
        } else {
            lastHeartbeatUptime = nowUptime
            activePlaybackRate = cleanRate
            if let cleanMedia {
                lastCommittedMediaTime = cleanMedia
            }
        }
    }

    func pauseSession(mediaTime: Double? = nil, playbackRate: Double = 1.0) {
        commitPendingDelta(
            isFinal: false,
            mediaTime: mediaTime,
            playbackRate: playbackRate,
            trackDuration: activeTrackDuration,
            saveOnPauseOrFinal: true
        )
        lastHeartbeatUptime = nil
        if let cleanMedia = Self.normalizedMediaTime(mediaTime) {
            lastCommittedMediaTime = cleanMedia
        }
        activePlaybackRate = Self.normalizedRate(playbackRate)
    }

    func endSession(
        didFinishTrack: Bool = false,
        mediaTime: Double? = nil,
        playbackRate: Double = 1.0,
        trackDuration: Double? = nil
    ) {
        if let dur = Self.normalizedDuration(trackDuration) {
            activeTrackDuration = dur
        }
        commitPendingDelta(
            isFinal: true,
            didFinishTrack: didFinishTrack,
            mediaTime: mediaTime,
            playbackRate: playbackRate,
            trackDuration: activeTrackDuration,
            saveOnPauseOrFinal: true
        )
        activePlaybackInstanceID = nil
        activeTrackKey = nil
        activeMetadataSignature = nil
        activeSourcePath = nil
        activeRelativePath = nil
        lastHeartbeatUptime = nil
        lastCommittedMediaTime = nil
        activeTrackDuration = nil
        activePlaybackRate = 1.0
        activeSessionAccumulatedSeconds = 0
        didCountPlayForCurrentSession = false
    }

    func adoptActiveTrack(
        fromOldPath: String,
        to newItem: MediaItem,
        resolvedTitle: String,
        resolvedArtistTag: String?,
        isArtistVerified: Bool = false,
        customGenre: String? = nil
    ) {
        let matchesActive = (activeTrackKey != nil) && (
            activeRelativePath == fromOldPath ||
                activeSourcePath == fromOldPath ||
                (activeTrackKey?.hasPrefix("\(fromOldPath)|") == true)
        )
        guard matchesActive else {
            if !fromOldPath.hasPrefix("__remote__/"), !newItem.relativePath.hasPrefix("__remote__/") {
                rekeyPath(from: fromOldPath, to: newItem.relativePath)
            }
            return
        }

        // Commit any uncredited slice before adopting the new file/path so it gets backfilled too.
        if lastHeartbeatUptime != nil {
            commitPendingDelta(isFinal: false, saveOnPauseOrFinal: false)
        }

        let oldTitle = activeTrackTitle
        let oldArtist = activeArtistName
        let cleanTitle = Self.resolvedDisplayTitle(resolvedTitle, fallback: newItem.displayTitle)
        let fallbackKey = Self.makeFallbackSessionKey(
            path: newItem.relativePath,
            title: cleanTitle,
            artistTag: resolvedArtistTag,
            isArtistVerified: isArtistVerified
        )
        let metaSig = Self.makeMetadataSignature(
            path: newItem.relativePath,
            title: cleanTitle,
            artistTag: resolvedArtistTag,
            isArtistVerified: isArtistVerified,
            customGenre: customGenre
        )

        applyActiveMetadata(
            for: newItem,
            cleanTitle: cleanTitle,
            resolvedArtistTag: resolvedArtistTag,
            isArtistVerified: isArtistVerified,
            customGenre: customGenre,
            fallbackKey: fallbackKey,
            metadataSignature: metaSig
        )
        if let dur = Self.normalizedDuration(newItem.durationSeconds) {
            activeTrackDuration = dur
        }

        let newRelPath: String? = newItem.relativePath.hasPrefix("__remote__/") ? nil : newItem.relativePath
        var didModifyDB = false

        // Rekey existing local path references if moving from one local path to another
        if !fromOldPath.hasPrefix("__remote__/"), let newRelPath, fromOldPath != newRelPath {
            rekeyPathInDatabase(from: fromOldPath, to: newRelPath)
            didModifyDB = true
        }

        // If artist or title changed during adoption, move this session's accumulated stats cleanly
        let oldArtistKey = Self.safeArtistKey(oldArtist)
        let newArtistKey = Self.safeArtistKey(activeArtistName)
        let oldTitleNorm = ArtistDatabase.normalizeLookupKey(oldTitle)
        let newTitleNorm = ArtistDatabase.normalizeLookupKey(activeTrackTitle)
        if activeSessionAccumulatedSeconds > 0, (oldArtistKey != newArtistKey || oldTitleNorm != newTitleNorm) {
            reattributeTrack(
                relativePath: newRelPath,
                oldTitle: oldTitle,
                oldArtist: oldArtist,
                newTitle: activeTrackTitle,
                newArtist: activeArtistName,
                saveImmediately: false,
                genre: activeArtistGenre
            )
            didModifyDB = true
        }

        // Backfill relativePath into tracksMeta & artistRec.trackPaths so Strict Mode recognizes adopted streams!
        if let newRelPath {
            let currentYear = Self.gregorianLocalCalendar.component(.year, from: .now)
            if var stats = db.years[currentYear] {
                var yearChanged = false
                for artistKey in [newArtistKey, oldArtistKey] {
                    if var rec = stats.artists[artistKey] {
                        for titleCandidate in [activeTrackTitle, oldTitle] where rec.tracksSeconds[titleCandidate] != nil {
                            if rec.trackPaths[titleCandidate] == nil || rec.trackPaths[titleCandidate] == fromOldPath {
                                rec.trackPaths[titleCandidate] = newRelPath
                                yearChanged = true
                            }
                        }
                        if rec.genre == nil, let activeArtistGenre {
                            rec.genre = activeArtistGenre
                            yearChanged = true
                        }
                        if yearChanged {
                            stats.artists[artistKey] = rec
                        }
                    }
                }
                for globalKey in [
                    Self.makeGlobalTrackKey(artist: activeArtistName, title: activeTrackTitle),
                    Self.makeGlobalTrackKey(artist: oldArtist, title: oldTitle)
                ] {
                    if var meta = stats.tracksMeta[globalKey],
                       meta.relativePath == nil || meta.relativePath == fromOldPath {
                        meta.relativePath = newRelPath
                        stats.tracksMeta[globalKey] = meta
                        yearChanged = true
                    }
                }
                if yearChanged {
                    db.years[currentYear] = stats
                    didModifyDB = true
                }
            }
        }

        if didModifyDB {
            lastUpdatedTick = .now
            scheduleDiskSave(immediate: false)
        }
    }

    func noteSeekOrRateChange(mediaTime: Double?, playbackRate: Double = 1.0) {
        if activeTrackKey != nil, lastHeartbeatUptime != nil {
            // Commit pending wall-clock delta up to the seek/rate-change under the OLD rate,
            // passing mediaTime: nil so a jump in mediaTime can NEVER spoof advancement.
            commitPendingDelta(
                isFinal: false,
                mediaTime: nil,
                playbackRate: activePlaybackRate,
                trackDuration: activeTrackDuration,
                saveOnPauseOrFinal: false
            )
            lastHeartbeatUptime = ProcessInfo.processInfo.systemUptime
        }
        activePlaybackRate = Self.normalizedRate(playbackRate)
        lastCommittedMediaTime = Self.normalizedMediaTime(mediaTime)
    }

    private func isSameActiveSession(fallbackKey: String, playbackInstanceID: UInt64?) -> Bool {
        guard activeTrackKey != nil else { return false }
        if let playbackInstanceID {
            if let activeID = activePlaybackInstanceID {
                return activeID == playbackInstanceID
            }
            return activeTrackKey == fallbackKey
        }
        return activeTrackKey == fallbackKey
    }

    private func applyActiveMetadata(
        for item: MediaItem,
        cleanTitle: String,
        resolvedArtistTag: String?,
        isArtistVerified: Bool,
        customGenre: String?,
        fallbackKey: String,
        metadataSignature: String
    ) {
        let extracted = ArtistDatabase.extractArtists(
            rawArtistTag: resolvedArtistTag,
            rawTitle: cleanTitle,
            fileName: item.fileName,
            customAliases: db.customArtistAliases,
            ignoredChannels: ignoredChannels,
            isArtistVerified: isArtistVerified
        )
        let normalizedGenre = ArtistDatabase.normalizeGenreLabel(customGenre)
        activeTrackKey = fallbackKey
        activeMetadataSignature = metadataSignature
        activeSourcePath = item.relativePath
        activeTrackTitle = cleanTitle
        activeArtistName = extracted.primaryArtist
        activeArtistGenre = normalizedGenre ?? extracted.genre ?? ArtistDatabase.genre(forArtist: extracted.primaryArtist)
        activeRelativePath = item.relativePath.hasPrefix("__remote__/") ? nil : item.relativePath
    }

    private func playCountThresholdSeconds() -> Double {
        let dur = activeTrackDuration ?? 60.0
        return min(30.0, max(8.0, dur * 0.5))
    }

    private func finishPlayCountThresholdSeconds() -> Double {
        let dur = activeTrackDuration ?? 60.0
        return min(30.0, max(3.0, dur * 0.5))
    }

    private func computeCreditedDelta(
        wallDelta: Double,
        mediaTime: Double?,
        playbackRate: Double,
        trackDuration: Double?,
        didFinishTrack: Bool
    ) -> Double {
        guard wallDelta.isFinite, wallDelta > 0 else { return 0 }
        let safeRate = max(0.25, Self.normalizedRate(playbackRate))

        if wallDelta <= 5.0 {
            return wallDelta
        }

        // Wall delta > 5.0s (e.g. Lock Screen timer coalescing): cross-check against actual media progress.
        if let prevMedia = lastCommittedMediaTime, prevMedia.isFinite, prevMedia >= 0 {
            var effectiveMedia = mediaTime
            // On EOF some players report mediaTime == nil or reset to 0; substitute trackDuration if known.
            if didFinishTrack, let dur = trackDuration, dur.isFinite, dur > 1.0 {
                if effectiveMedia == nil || (effectiveMedia ?? 0) < 0.5 {
                    effectiveMedia = dur
                }
            }

            if let currentMedia = effectiveMedia, currentMedia.isFinite, currentMedia >= 0 {
                let mediaDelta = currentMedia - prevMedia
                guard mediaDelta > 0 else { return 0 }
                let expectedMedia = wallDelta * safeRate
                let withinDuration = trackDuration.map { dur in
                    dur <= 0 || (mediaDelta <= dur + 2.0 && currentMedia <= dur + 2.0)
                } ?? true

                if withinDuration && abs(mediaDelta - expectedMedia) <= Self.lockScreenCoalesceToleranceSeconds {
                    return min(wallDelta, mediaDelta / safeRate)
                }
                // Media moved less (or jumped wildly): cap safely to 5s and actual media advance.
                return min(5.0, min(wallDelta, mediaDelta / safeRate))
            }
        }

        return min(wallDelta, 5.0)
    }

    private func commitPendingDelta(
        isFinal: Bool,
        didFinishTrack: Bool = false,
        mediaTime: Double? = nil,
        playbackRate: Double? = nil,
        trackDuration: Double? = nil,
        saveOnPauseOrFinal: Bool = true
    ) {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let cleanRate = Self.normalizedRate(playbackRate ?? activePlaybackRate)
        let cleanMedia = Self.normalizedMediaTime(mediaTime)
        let effectiveDuration = Self.normalizedDuration(trackDuration) ?? activeTrackDuration

        if activeTrackKey != nil {
            if let prev = lastHeartbeatUptime {
                let wallDelta = max(0, nowUptime - prev)
                let credited = computeCreditedDelta(
                    wallDelta: wallDelta,
                    mediaTime: cleanMedia,
                    playbackRate: cleanRate,
                    trackDuration: effectiveDuration,
                    didFinishTrack: didFinishTrack
                )
                lastHeartbeatUptime = nowUptime
                if let cleanMedia {
                    lastCommittedMediaTime = cleanMedia
                }
                if credited >= Self.minCommitDeltaSeconds {
                    applyListeningDelta(
                        seconds: credited,
                        date: .now,
                        didFinishTrack: didFinishTrack
                    )
                } else if didFinishTrack && !didCountPlayForCurrentSession && activeSessionAccumulatedSeconds >= finishPlayCountThresholdSeconds() {
                    incrementPlayCounts(date: .now)
                }
            } else if didFinishTrack && !didCountPlayForCurrentSession && activeSessionAccumulatedSeconds >= finishPlayCountThresholdSeconds() {
                incrementPlayCounts(date: .now)
            }
        }

        if (isFinal || saveOnPauseOrFinal) && isDirty {
            scheduleDiskSave(immediate: true)
        }
    }

    private func applyListeningDelta(
        seconds: Double,
        date: Date,
        didFinishTrack: Bool = false
    ) {
        guard activeTrackKey != nil, seconds.isFinite, seconds > 0 else { return }
        let cal = Self.gregorianLocalCalendar
        let year = cal.component(.year, from: date)
        let month = cal.component(.month, from: date)
        let hour = cal.component(.hour, from: date)
        let dayStr = Self.dayString(for: date)

        var yStats = db.years[year] ?? WrappedYearStats(year: year)
        yStats.totalSeconds += seconds
        yStats.secondsByMonth[month, default: 0] += seconds
        yStats.secondsByHour[hour, default: 0] += seconds
        yStats.activeDayStrings.insert(dayStr)

        let safeArtistKey = Self.safeArtistKey(activeArtistName)
        var artistRec = yStats.artists[safeArtistKey] ?? WrappedArtistRecord(
            canonicalName: activeArtistName,
            genre: activeArtistGenre ?? ArtistDatabase.genre(forArtist: activeArtistName)
        )
        if artistRec.genre == nil, let genre = activeArtistGenre ?? ArtistDatabase.genre(forArtist: activeArtistName) {
            artistRec.genre = genre
        }
        artistRec.totalSeconds += seconds
        artistRec.tracksSeconds[activeTrackTitle, default: 0] += seconds
        if let rel = activeRelativePath {
            artistRec.trackPaths[activeTrackTitle] = rel
        }
        yStats.artists[safeArtistKey] = artistRec

        let globalTrackKey = Self.makeGlobalTrackKey(artist: activeArtistName, title: activeTrackTitle)
        yStats.tracksGlobalSeconds[globalTrackKey, default: 0] += seconds
        yStats.tracksMeta[globalTrackKey] = WrappedTrackSummary(
            title: activeTrackTitle,
            primaryArtist: activeArtistName,
            relativePath: activeRelativePath ?? yStats.tracksMeta[globalTrackKey]?.relativePath
        )

        db.years[year] = yStats
        activeSessionAccumulatedSeconds += seconds

        let reachedPlayThreshold = activeSessionAccumulatedSeconds >= playCountThresholdSeconds()
        let reachedFinishThreshold = didFinishTrack && activeSessionAccumulatedSeconds >= finishPlayCountThresholdSeconds()
        if !didCountPlayForCurrentSession && (reachedPlayThreshold || reachedFinishThreshold) {
            incrementPlayCounts(date: date)
        }

        lastUpdatedTick = .now
        scheduleDiskSave(immediate: false)
    }

    private func incrementPlayCounts(date: Date) {
        guard !didCountPlayForCurrentSession, activeTrackKey != nil else { return }
        didCountPlayForCurrentSession = true

        let year = Self.gregorianLocalCalendar.component(.year, from: date)
        var yStats = db.years[year] ?? WrappedYearStats(year: year)
        yStats.totalPlays += 1

        let safeArtistKey = Self.safeArtistKey(activeArtistName)
        var artistRec = yStats.artists[safeArtistKey] ?? WrappedArtistRecord(
            canonicalName: activeArtistName,
            genre: activeArtistGenre ?? ArtistDatabase.genre(forArtist: activeArtistName)
        )
        if artistRec.genre == nil, let genre = activeArtistGenre ?? ArtistDatabase.genre(forArtist: activeArtistName) {
            artistRec.genre = genre
        }
        artistRec.playCount += 1
        artistRec.tracksPlayCount[activeTrackTitle, default: 0] += 1
        if let rel = activeRelativePath {
            artistRec.trackPaths[activeTrackTitle] = rel
        }
        yStats.artists[safeArtistKey] = artistRec

        let globalTrackKey = Self.makeGlobalTrackKey(artist: activeArtistName, title: activeTrackTitle)
        yStats.tracksGlobalPlays[globalTrackKey, default: 0] += 1
        if yStats.tracksMeta[globalTrackKey] == nil {
            yStats.tracksMeta[globalTrackKey] = WrappedTrackSummary(
                title: activeTrackTitle,
                primaryArtist: activeArtistName,
                relativePath: activeRelativePath
            )
        }

        db.years[year] = yStats
        markDirty()
        evaluateDecemberPremiereIfNeeded()
        refreshDecemberNotificationIfDue()
    }

    // MARK: - December 1st Annual Drop & Notifications

    static func isDecemberRevealActive(date: Date = .now) -> Bool {
        gregorianLocalCalendar.component(.month, from: date) == 12
    }

    static func daysUntilDecemberFirst(from date: Date = .now) -> Int {
        let cal = gregorianLocalCalendar
        let month = cal.component(.month, from: date)
        if month == 12 { return 0 }
        let year = cal.component(.year, from: date)
        guard let target = cal.date(from: DateComponents(year: year, month: 12, day: 1)) else {
            return 0
        }
        let startToday = cal.startOfDay(for: date)
        let startTarget = cal.startOfDay(for: target)
        return max(0, cal.dateComponents([.day], from: startToday, to: startTarget).day ?? 0)
    }

    func evaluateDecemberPremiereIfNeeded() {
        let now = Date()
        let cal = Self.gregorianLocalCalendar
        let year = cal.component(.year, from: now)
        guard Self.isDecemberRevealActive(date: now),
              !db.revealedYears.contains(year),
              let yearStats = db.years[year],
              yearStats.totalSeconds >= 5 else {
            return
        }
        shouldPresentDecemberPremiere = true
    }

    func markPremiereViewed(for year: Int) {
        db.revealedYears.insert(year)
        shouldPresentDecemberPremiere = false
        scheduleDiskSave(immediate: true)
    }

    func triggerPreviewPremiere() {
        shouldPresentDecemberPremiere = true
    }

    func requestPermissionAndScheduleDecemberDrop() async {
        guard db.reminderNotificationsEnabled else { return }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
        scheduleDecemberFirstNotification()
    }

    func scheduleDecemberFirstNotification() {
        guard db.reminderNotificationsEnabled else { return }
        let currentYear = Self.gregorianLocalCalendar.component(.year, from: .now)
        let report = report(forYear: currentYear)

        let content = UNMutableNotificationContent()
        content.title = "\(currentYear) MuseJRM Wrapped Is Ready!"
        if let hero = report.heroTopArtist {
            let formatted = Self.formatHoursMinutes(hero.totalSeconds)
            content.body = "Your #1 artist of the year is \(hero.canonicalName) (\(formatted), \(hero.playCount) streams). Tap to reveal your Wrapped!"
        } else {
            content.body = "December 1st is here! Tap to see your top listened artists of the year."
        }
        content.sound = .default
        content.userInfo = ["wrappedDeepLink": "musicplayer://wrapped"]

        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.month = 12
        components.day = 1
        components.hour = 9
        components.minute = 0

        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: true)
        let request = UNNotificationRequest(
            identifier: Self.dec1NotificationID,
            content: content,
            trigger: trigger
        )
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    private func refreshDecemberNotificationIfDue() {
        guard db.reminderNotificationsEnabled else { return }
        if let last = lastNotificationRefreshAt, Date().timeIntervalSince(last) < 60 {
            return
        }
        lastNotificationRefreshAt = .now
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                return
            }
            Task { @MainActor [weak self] in
                self?.scheduleDecemberFirstNotification()
            }
        }
    }

    // MARK: - Custom Alias & Merging & Re-Scan

    func renameOrMergeArtist(oldKey: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let catalogCanon = ArtistDatabase.splitAndCanonicalize(trimmed, customAliases: db.customArtistAliases).first
            ?? ArtistDatabase.canonicalizeSingle(trimmed, customAliases: db.customArtistAliases)
        let newKey = ArtistDatabase.normalizeLookupKey(catalogCanon)
        guard !newKey.isEmpty, oldKey != newKey else { return }

        if oldKey != "unknown artist" {
            db.customArtistAliases[oldKey] = catalogCanon
        }

        if Self.safeArtistKey(activeArtistName) == oldKey {
            activeArtistName = catalogCanon
            activeArtistGenre = ArtistDatabase.genre(forArtist: catalogCanon) ?? activeArtistGenre
        }

        for year in Array(db.years.keys) {
            guard var stats = db.years[year],
                  let oldRec = stats.artists.removeValue(forKey: oldKey) else {
                continue
            }
            var target = stats.artists[newKey] ?? WrappedArtistRecord(
                canonicalName: catalogCanon,
                genre: ArtistDatabase.genre(forArtist: catalogCanon) ?? oldRec.genre
            )
            target.totalSeconds += oldRec.totalSeconds
            target.playCount += oldRec.playCount
            for (tTitle, secs) in oldRec.tracksSeconds {
                target.tracksSeconds[tTitle, default: 0] += secs
            }
            for (tTitle, pCount) in oldRec.tracksPlayCount {
                target.tracksPlayCount[tTitle, default: 0] += pCount
            }
            for (tTitle, relPath) in oldRec.trackPaths {
                target.trackPaths[tTitle] = relPath
            }
            stats.artists[newKey] = target

            for trackKey in Array(stats.tracksMeta.keys) {
                guard let meta = stats.tracksMeta[trackKey] else { continue }
                let metaArtistKey = Self.safeArtistKey(meta.primaryArtist)
                let keyArtistPrefix = trackKey.components(separatedBy: "::").first ?? ""
                guard metaArtistKey == oldKey || keyArtistPrefix == oldKey else { continue }

                let destKey = Self.makeGlobalTrackKey(artist: catalogCanon, title: meta.title)
                if destKey == trackKey {
                    stats.tracksMeta[trackKey]?.primaryArtist = catalogCanon
                } else {
                    let secs = stats.tracksGlobalSeconds.removeValue(forKey: trackKey) ?? 0
                    let plays = stats.tracksGlobalPlays.removeValue(forKey: trackKey) ?? 0
                    stats.tracksMeta.removeValue(forKey: trackKey)
                    stats.tracksGlobalSeconds[destKey, default: 0] += secs
                    stats.tracksGlobalPlays[destKey, default: 0] += plays
                    let existing = stats.tracksMeta[destKey]
                    let existingTitle = existing?.title
                    stats.tracksMeta[destKey] = WrappedTrackSummary(
                        title: (existingTitle?.isEmpty == false ? existingTitle : nil) ?? meta.title,
                        primaryArtist: catalogCanon,
                        relativePath: meta.relativePath ?? existing?.relativePath
                    )
                }
            }
            db.years[year] = stats
        }

        lastUpdatedTick = .now
        scheduleDiskSave(immediate: true)
    }

    func reattributeTrack(
        relativePath: String?,
        oldTitle: String,
        oldArtist: String?,
        newTitle: String,
        newArtist: String?,
        saveImmediately: Bool = true,
        genre: String? = nil
    ) {
        let trimmedPath = relativePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPath = (trimmedPath?.isEmpty == false) ? trimmedPath : nil
        let trimmedNewArtist = newArtist?.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonicalNewArtist: String? = {
            guard let trimmed = trimmedNewArtist, !trimmed.isEmpty else { return nil }
            let primary = ArtistDatabase.splitAndCanonicalize(trimmed, customAliases: db.customArtistAliases).first
                ?? ArtistDatabase.canonicalizeSingle(trimmed, customAliases: db.customArtistAliases)
            return primary.isEmpty ? nil : primary
        }()
        let targetArtistKey: String? = canonicalNewArtist.map { Self.safeArtistKey($0) }

        let resolvedGenre = ArtistDatabase.normalizeGenreLabel(genre)
            ?? canonicalNewArtist.flatMap { ArtistDatabase.genre(forArtist: $0) }
        let normOldTitle = ArtistDatabase.normalizeLookupKey(oldTitle)
        let preferredTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let normNewTitle = ArtistDatabase.normalizeLookupKey(preferredTitle)

        // Build candidate old artist keys so title-based fallback NEVER hijacks another artist's song
        var allowedOldArtistKeys = Set<String>()
        if let rawOld = oldArtist?.trimmingCharacters(in: .whitespacesAndNewlines), !rawOld.isEmpty {
            let direct = ArtistDatabase.normalizeLookupKey(rawOld)
            if !direct.isEmpty { allowedOldArtistKeys.insert(direct) }
            if let splitFirst = ArtistDatabase.splitAndCanonicalize(rawOld, customAliases: db.customArtistAliases).first {
                let splitKey = ArtistDatabase.normalizeLookupKey(splitFirst)
                if !splitKey.isEmpty { allowedOldArtistKeys.insert(splitKey) }
            }
            let canonKey = ArtistDatabase.normalizeLookupKey(
                ArtistDatabase.canonicalizeSingle(rawOld, customAliases: db.customArtistAliases)
            )
            if !canonKey.isEmpty { allowedOldArtistKeys.insert(canonKey) }
        }

        // Must have either a path or a non-empty old title to match against
        guard cleanPath != nil || !normOldTitle.isEmpty else { return }

        var didModify = false
        for year in Array(db.years.keys) {
            guard var stats = db.years[year] else { continue }

            let hasExactPathMatchInArtists: Bool = {
                guard let cleanPath else { return false }
                return stats.artists.values.contains { rec in
                    rec.trackPaths.values.contains(cleanPath)
                }
            }()

            for oldArtistKey in Array(stats.artists.keys) {
                guard var oldRec = stats.artists[oldArtistKey] else { continue }
                let matchingTitles = oldRec.tracksSeconds.keys.filter { tTitle in
                    if let cleanPath {
                        if oldRec.trackPaths[tTitle] == cleanPath {
                            return true
                        }
                        if let existingPath = oldRec.trackPaths[tTitle], existingPath != cleanPath {
                            return false
                        }
                    }
                    let artistMatches: Bool = {
                        if !allowedOldArtistKeys.isEmpty {
                            return allowedOldArtistKeys.contains(oldArtistKey)
                        }
                        return !hasExactPathMatchInArtists
                    }()
                    guard artistMatches else { return false }
                    let tNorm = ArtistDatabase.normalizeLookupKey(tTitle)
                    if !normOldTitle.isEmpty && tNorm == normOldTitle {
                        return true
                    }
                    if cleanPath != nil && !normNewTitle.isEmpty && tNorm == normNewTitle && !allowedOldArtistKeys.isEmpty {
                        return true
                    }
                    return false
                }
                guard !matchingTitles.isEmpty else { continue }

                let destArtistKey = targetArtistKey ?? oldArtistKey
                if destArtistKey == oldArtistKey {
                    var changedInsideSameArtist = false
                    for oldT in matchingTitles {
                        let destTitle = preferredTitle.isEmpty ? oldT : preferredTitle
                        if let cleanPath, oldRec.trackPaths[destTitle] != cleanPath {
                            oldRec.trackPaths[destTitle] = cleanPath
                            changedInsideSameArtist = true
                        }
                        if oldT != destTitle {
                            let secs = oldRec.tracksSeconds.removeValue(forKey: oldT) ?? 0
                            let plays = oldRec.tracksPlayCount.removeValue(forKey: oldT) ?? 0
                            let savedPath = oldRec.trackPaths.removeValue(forKey: oldT) ?? cleanPath
                            oldRec.tracksSeconds[destTitle, default: 0] += secs
                            oldRec.tracksPlayCount[destTitle, default: 0] += plays
                            if let savedPath {
                                oldRec.trackPaths[destTitle] = savedPath
                            }
                            changedInsideSameArtist = true
                        }
                    }
                    if oldRec.genre == nil, let resolvedGenre {
                        oldRec.genre = resolvedGenre
                        changedInsideSameArtist = true
                    }
                    if changedInsideSameArtist {
                        stats.artists[oldArtistKey] = oldRec
                        didModify = true
                    }
                    continue
                }

                guard let canonicalNewArtist else { continue }
                var target = stats.artists[destArtistKey] ?? WrappedArtistRecord(
                    canonicalName: canonicalNewArtist,
                    genre: resolvedGenre
                )
                if target.genre == nil { target.genre = resolvedGenre }

                var movedSecs = 0.0
                var movedPlays = 0
                for oldT in matchingTitles {
                    let secs = oldRec.tracksSeconds.removeValue(forKey: oldT) ?? 0
                    let plays = oldRec.tracksPlayCount.removeValue(forKey: oldT) ?? 0
                    let savedPath = oldRec.trackPaths.removeValue(forKey: oldT) ?? cleanPath
                    let destTitle = preferredTitle.isEmpty ? oldT : preferredTitle

                    target.totalSeconds += secs
                    target.playCount += plays
                    target.tracksSeconds[destTitle, default: 0] += secs
                    target.tracksPlayCount[destTitle, default: 0] += plays
                    if let savedPath {
                        target.trackPaths[destTitle] = savedPath
                    }
                    movedSecs += secs
                    movedPlays += plays
                }

                oldRec.totalSeconds = max(0, oldRec.totalSeconds - movedSecs)
                oldRec.playCount = max(0, oldRec.playCount - movedPlays)
                if oldRec.tracksSeconds.isEmpty || oldRec.totalSeconds < Self.minCommitDeltaSeconds {
                    stats.artists.removeValue(forKey: oldArtistKey)
                } else {
                    stats.artists[oldArtistKey] = oldRec
                }
                stats.artists[destArtistKey] = target
                didModify = true
            }

            // Update global top songs using compound artist::title keys; match by relativePath first, then (oldArtist, oldTitle)
            let hasExactPathMatchInGlobal: Bool = {
                guard let cleanPath else { return false }
                return stats.tracksMeta.values.contains { $0.relativePath == cleanPath }
            }()

            for trackKey in Array(stats.tracksMeta.keys) {
                guard let meta = stats.tracksMeta[trackKey] else { continue }
                if let cleanPath, let metaPath = meta.relativePath, metaPath != cleanPath {
                    continue
                }
                let matchesPath = cleanPath != nil && meta.relativePath == cleanPath
                let keyArtistPrefix = trackKey.components(separatedBy: "::").first ?? ""
                let metaArtistKey = Self.safeArtistKey(meta.primaryArtist)
                let artistMatchesOld: Bool = {
                    if !allowedOldArtistKeys.isEmpty {
                        return allowedOldArtistKeys.contains(metaArtistKey) || allowedOldArtistKeys.contains(keyArtistPrefix)
                    }
                    return !hasExactPathMatchInGlobal
                }()
                let titleMatchesOld = !normOldTitle.isEmpty && ArtistDatabase.normalizeLookupKey(meta.title) == normOldTitle
                guard matchesPath || (artistMatchesOld && titleMatchesOld) else { continue }

                let destArtistName = canonicalNewArtist ?? meta.primaryArtist
                let destTitle = preferredTitle.isEmpty ? meta.title : preferredTitle
                let destGlobalKey = Self.makeGlobalTrackKey(artist: destArtistName, title: destTitle)
                let preservedPath = cleanPath ?? meta.relativePath

                if destGlobalKey == trackKey {
                    if meta.title != destTitle || meta.primaryArtist != destArtistName || meta.relativePath != preservedPath {
                        stats.tracksMeta[trackKey] = WrappedTrackSummary(
                            title: destTitle,
                            primaryArtist: destArtistName,
                            relativePath: preservedPath
                        )
                        didModify = true
                    }
                } else {
                    let secs = stats.tracksGlobalSeconds.removeValue(forKey: trackKey) ?? 0
                    let plays = stats.tracksGlobalPlays.removeValue(forKey: trackKey) ?? 0
                    stats.tracksMeta.removeValue(forKey: trackKey)

                    stats.tracksGlobalSeconds[destGlobalKey, default: 0] += secs
                    stats.tracksGlobalPlays[destGlobalKey, default: 0] += plays
                    let existing = stats.tracksMeta[destGlobalKey]
                    stats.tracksMeta[destGlobalKey] = WrappedTrackSummary(
                        title: destTitle,
                        primaryArtist: destArtistName,
                        relativePath: preservedPath ?? existing?.relativePath
                    )
                    didModify = true
                }
            }

            db.years[year] = stats
        }

        // Keep active session labels aligned if the currently playing track was reattributed
        if let cleanPath, activeRelativePath == cleanPath {
            if !preferredTitle.isEmpty {
                activeTrackTitle = preferredTitle
            }
            if let canonicalNewArtist {
                activeArtistName = canonicalNewArtist
            }
            if let resolvedGenre {
                activeArtistGenre = resolvedGenre
            }
        }

        if didModify {
            lastUpdatedTick = .now
            if saveImmediately {
                scheduleDiskSave(immediate: true)
                refreshDecemberNotificationIfDue()
            } else {
                markDirty()
            }
        }
    }

    /// Backwards-compatible overload for callers using the legacy parameter labels.
    func reattributeTrack(
        relativePath: String?,
        oldTrackTitle: String?,
        newTrackTitle: String? = nil,
        toVerifiedArtist rawArtist: String,
        genre: String? = nil,
        saveImmediately: Bool = true
    ) {
        let trimmedOld = oldTrackTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedNew = newTrackTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effectiveOld = trimmedOld.isEmpty ? trimmedNew : trimmedOld
        let effectiveNew = trimmedNew.isEmpty ? effectiveOld : trimmedNew
        reattributeTrack(
            relativePath: relativePath,
            oldTitle: effectiveOld,
            oldArtist: nil,
            newTitle: effectiveNew,
            newArtist: rawArtist,
            saveImmediately: saveImmediately,
            genre: genre
        )
    }

    @discardableResult
    func markAsUploaderChannel(
        _ rawNameOrKey: String,
        libraryItems: [MediaItem],
        metadataByPath: [String: MediaManager.CustomTrackMetadata]
    ) -> Int {
        let channelKey = ArtistDatabase.normalizeLookupKey(rawNameOrKey)
        guard !channelKey.isEmpty, channelKey != "unknown artist" else { return 0 }

        var existing = db.ignoredChannelNames ?? []
        if !existing.contains(channelKey) {
            existing.append(channelKey)
            db.ignoredChannelNames = existing
            syncIgnoredChannelsCache()
        }

        var reassignedCount = 0
        let updatedIgnored = Set(existing)

        for year in Array(db.years.keys) {
            guard let stats = db.years[year],
                  let channelRec = stats.artists[channelKey] else {
                continue
            }
            for tTitle in Array(channelRec.tracksSeconds.keys) {
                let relPath = channelRec.trackPaths[tTitle]
                let item = relPath.flatMap { p in libraryItems.first(where: { $0.relativePath == p }) }
                let custom = relPath.flatMap { metadataByPath[$0] }
                let isVerified = custom?.isArtistVerified == true
                let rawTag = isVerified ? custom?.artist : nil
                let extracted = ArtistDatabase.extractArtists(
                    rawArtistTag: rawTag,
                    rawTitle: tTitle,
                    fileName: item?.fileName,
                    customAliases: db.customArtistAliases,
                    ignoredChannels: updatedIgnored,
                    isArtistVerified: isVerified
                )
                reattributeTrack(
                    relativePath: relPath,
                    oldTitle: tTitle,
                    oldArtist: channelRec.canonicalName,
                    newTitle: tTitle,
                    newArtist: extracted.primaryArtist,
                    saveImmediately: false,
                    genre: custom?.genre ?? extracted.genre
                )
                reassignedCount += 1
            }
        }

        lastUpdatedTick = .now
        scheduleDiskSave(immediate: true)
        refreshDecemberNotificationIfDue()
        return reassignedCount
    }

    func rekeyPath(from oldPath: String, to newPath: String) {
        guard oldPath != newPath else { return }

        if activeRelativePath == oldPath {
            activeRelativePath = newPath
        }
        if activeSourcePath == oldPath {
            activeSourcePath = newPath
        }
        if let activeKey = activeTrackKey, activeKey.hasPrefix("\(oldPath)|") {
            activeTrackKey = "\(newPath)\(activeKey.dropFirst(oldPath.count))"
        }

        if rekeyPathInDatabase(from: oldPath, to: newPath) {
            lastUpdatedTick = .now
            scheduleDiskSave(immediate: true)
        }
    }

    @discardableResult
    private func rekeyPathInDatabase(from oldPath: String, to newPath: String) -> Bool {
        var didModify = false
        for year in Array(db.years.keys) {
            guard var stats = db.years[year] else { continue }
            var yearChanged = false

            for artistKey in Array(stats.artists.keys) {
                guard var rec = stats.artists[artistKey] else { continue }
                var artistChanged = false
                for (tTitle, path) in rec.trackPaths where path == oldPath {
                    rec.trackPaths[tTitle] = newPath
                    artistChanged = true
                }
                if artistChanged {
                    stats.artists[artistKey] = rec
                    yearChanged = true
                }
            }

            for trackKey in Array(stats.tracksMeta.keys) {
                if stats.tracksMeta[trackKey]?.relativePath == oldPath {
                    stats.tracksMeta[trackKey]?.relativePath = newPath
                    yearChanged = true
                }
            }

            if yearChanged {
                db.years[year] = stats
                didModify = true
            }
        }
        return didModify
    }

    func removeIgnoredChannel(_ key: String) {
        let norm = ArtistDatabase.normalizeLookupKey(key)
        guard var list = db.ignoredChannelNames else { return }
        list.removeAll { $0 == norm }
        db.ignoredChannelNames = list
        syncIgnoredChannelsCache()
        lastUpdatedTick = .now
        scheduleDiskSave(immediate: true)
    }

    func trackedStatsForTrack(relativePath: String, title: String) -> (seconds: Double, plays: Int) {
        let normTitle = ArtistDatabase.normalizeLookupKey(title)
        var totalSecs = 0.0
        var totalPlays = 0
        for yearStats in db.years.values {
            for rec in yearStats.artists.values {
                for (tTitle, secs) in rec.tracksSeconds {
                    let storedPath = rec.trackPaths[tTitle]
                    let matchesPath = storedPath == relativePath
                    let matchesTitleOnly = storedPath == nil && !normTitle.isEmpty && ArtistDatabase.normalizeLookupKey(tTitle) == normTitle
                    if matchesPath || matchesTitleOnly {
                        totalSecs += secs
                        totalPlays += rec.tracksPlayCount[tTitle] ?? 0
                    }
                }
            }
        }
        return (totalSecs, totalPlays)
    }

    func assessItem(
        _ item: MediaItem,
        metadataByPath: [String: MediaManager.CustomTrackMetadata]
    ) -> (artist: String, genre: String?, reason: WrappedAuditReason?, isVerified: Bool) {
        let custom = metadataByPath[item.relativePath]
        let isVerified = custom?.isArtistVerified == true && !(custom?.artist?.isEmpty ?? true)
        let title = custom?.title ?? item.displayTitle
        let rawTag = custom?.artist ?? item.artist

        let extracted = ArtistDatabase.extractArtists(
            rawArtistTag: rawTag,
            rawTitle: title,
            fileName: item.fileName,
            customAliases: db.customArtistAliases,
            ignoredChannels: ignoredChannels,
            isArtistVerified: isVerified
        )
        let customGenre = ArtistDatabase.normalizeGenreLabel(custom?.genre)

        if isVerified {
            return (extracted.primaryArtist, customGenre ?? extracted.genre, nil, true)
        }
        let norm = ArtistDatabase.normalizeLookupKey(extracted.primaryArtist)
        if norm.isEmpty || norm == "unknown artist" {
            return (extracted.primaryArtist, nil, .unknownArtist, false)
        }
        if ArtistDatabase.looksLikeUploaderChannel(extracted.primaryArtist, customIgnoredChannels: ignoredChannels) {
            return (extracted.primaryArtist, nil, .suspectedChannel, false)
        }
        if !extracted.matchedFromCatalog {
            return (extracted.primaryArtist, customGenre ?? extracted.genre, .uncataloguedArtist, false)
        }
        return (extracted.primaryArtist, customGenre ?? extracted.genre, nil, false)
    }

    func auditItems(
        libraryItems: [MediaItem],
        metadataByPath: [String: MediaManager.CustomTrackMetadata]
    ) -> [WrappedAuditItem] {
        var list: [WrappedAuditItem] = []
        for item in libraryItems where !item.isVideo {
            let assessment = assessItem(item, metadataByPath: metadataByPath)
            guard !assessment.isVerified, let reason = assessment.reason else {
                continue
            }
            let stats = trackedStatsForTrack(relativePath: item.relativePath, title: item.displayTitle)
            list.append(
                WrappedAuditItem(
                    item: item,
                    detectedArtist: assessment.artist,
                    detectedGenre: assessment.genre,
                    trackedSeconds: stats.seconds,
                    trackedPlays: stats.plays,
                    reason: reason
                )
            )
        }
        return list.sorted { lhs, rhs in
            if lhs.trackedSeconds != rhs.trackedSeconds {
                return lhs.trackedSeconds > rhs.trackedSeconds
            }
            if lhs.reason != rhs.reason {
                let rank: (WrappedAuditReason) -> Int = {
                    switch $0 {
                    case .suspectedChannel: return 0
                    case .unknownArtist: return 1
                    case .uncataloguedArtist: return 2
                    }
                }
                return rank(lhs.reason) < rank(rhs.reason)
            }
            return lhs.item.displayTitle.localizedCaseInsensitiveCompare(rhs.item.displayTitle) == .orderedAscending
        }
    }

    // MARK: - Wrapped Reporting

    var availableYears: [Int] {
        let currentYear = Self.gregorianLocalCalendar.component(.year, from: .now)
        var all = Set(db.years.keys)
        all.insert(currentYear)
        return all.sorted(by: >)
    }

    /// Defaults to the current Gregorian year when it has listening history, or falls back to the most recent
    /// year with data (so Jan 1st opens cleanly on the year that just wrapped instead of an empty screen).
    var defaultSelectedYear: Int {
        let currentYear = Self.gregorianLocalCalendar.component(.year, from: .now)
        if (db.years[currentYear]?.totalSeconds ?? 0) > 0 {
            return currentYear
        }
        if let latestWithData = db.years
            .filter({ $0.value.totalSeconds > 0 })
            .map(\.key)
            .max() {
            return latestWithData
        }
        return currentYear
    }

    func report(
        forYear year: Int?,
        verifiedPaths: Set<String>? = nil,
        onlyConfirmed: Bool? = nil
    ) -> WrappedSummaryReport {
        let scopeStats: WrappedYearStats
        let scopeLabel: String

        if let year {
            scopeStats = db.years[year] ?? WrappedYearStats(year: year)
            scopeLabel = "\(year) Wrapped"
        } else {
            scopeLabel = "All-Time Wrapped"
            var combined = WrappedYearStats(year: 0)
            for yr in db.years.keys.sorted() {
                guard let y = db.years[yr] else { continue }
                combined.totalSeconds += y.totalSeconds
                combined.totalPlays += y.totalPlays
                for (m, s) in y.secondsByMonth { combined.secondsByMonth[m, default: 0] += s }
                for (h, s) in y.secondsByHour { combined.secondsByHour[h, default: 0] += s }
                combined.activeDayStrings.formUnion(y.activeDayStrings)
                for (tk, s) in y.tracksGlobalSeconds { combined.tracksGlobalSeconds[tk, default: 0] += s }
                for (tk, p) in y.tracksGlobalPlays { combined.tracksGlobalPlays[tk, default: 0] += p }
                for (tk, meta) in y.tracksMeta {
                    let preservedPath = meta.relativePath ?? combined.tracksMeta[tk]?.relativePath
                    combined.tracksMeta[tk] = WrappedTrackSummary(
                        title: meta.title,
                        primaryArtist: meta.primaryArtist,
                        relativePath: preservedPath
                    )
                }
                for (ak, rec) in y.artists {
                    var target = combined.artists[ak] ?? WrappedArtistRecord(canonicalName: rec.canonicalName, genre: rec.genre)
                    target.canonicalName = rec.canonicalName
                    target.genre = rec.genre ?? target.genre
                    target.totalSeconds += rec.totalSeconds
                    target.playCount += rec.playCount
                    for (t, s) in rec.tracksSeconds { target.tracksSeconds[t, default: 0] += s }
                    for (t, p) in rec.tracksPlayCount { target.tracksPlayCount[t, default: 0] += p }
                    for (t, path) in rec.trackPaths { target.trackPaths[t] = path }
                    combined.artists[ak] = target
                }
            }
            scopeStats = combined
        }

        let strictMode = (onlyConfirmed ?? countConfirmedFilesOnly) && (verifiedPaths != nil)
        let activeVerified = verifiedPaths ?? []
        var excludedUnconfirmedSecs = 0.0

        var filteredArtistEntries: [(key: String, rec: WrappedArtistRecord, totalSecs: Double, totalPlays: Int, filteredTracks: [(title: String, seconds: Double, plays: Int, relativePath: String?)])] = []

        for (key, rec) in scopeStats.artists {
            let tracks = rec.tracksSeconds.keys.compactMap { tTitle -> (title: String, seconds: Double, plays: Int, relativePath: String?)? in
                let secs = rec.tracksSeconds[tTitle] ?? 0
                let plays = rec.tracksPlayCount[tTitle] ?? 0
                let relPath = rec.trackPaths[tTitle]
                if let verifiedPaths {
                    let isConfirmed = relPath.map { verifiedPaths.contains($0) } ?? false
                    if !isConfirmed {
                        excludedUnconfirmedSecs += secs
                    }
                    if strictMode && !isConfirmed {
                        return nil
                    }
                }
                return (title: tTitle, seconds: secs, plays: plays, relativePath: relPath)
            }
            .sorted { lhs, rhs in
                if lhs.seconds != rhs.seconds { return lhs.seconds > rhs.seconds }
                if lhs.plays != rhs.plays { return lhs.plays > rhs.plays }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }

            if strictMode && tracks.isEmpty {
                continue
            }
            let artistSecs = strictMode ? tracks.reduce(0) { $0 + $1.seconds } : rec.totalSeconds
            let artistPlays = strictMode ? tracks.reduce(0) { $0 + $1.plays } : rec.playCount
            filteredArtistEntries.append((key, rec, artistSecs, artistPlays, tracks))
        }

        let totalSec = strictMode
            ? max(0, filteredArtistEntries.reduce(0) { $0 + $1.totalSecs })
            : max(0, scopeStats.totalSeconds)
        let totalPlaysCount = strictMode
            ? filteredArtistEntries.reduce(0) { $0 + $1.totalPlays }
            : scopeStats.totalPlays

        let sortedArtistEntries = filteredArtistEntries.sorted { lhs, rhs in
            if lhs.totalSecs != rhs.totalSecs {
                return lhs.totalSecs > rhs.totalSecs
            }
            if lhs.totalPlays != rhs.totalPlays {
                return lhs.totalPlays > rhs.totalPlays
            }
            return lhs.rec.canonicalName.localizedCaseInsensitiveCompare(rhs.rec.canonicalName) == .orderedAscending
        }

        let allRankings: [WrappedArtistRanking] = sortedArtistEntries.map { entry in
            let share = totalSec > 0 ? (entry.totalSecs / totalSec) * 100.0 : 0
            return WrappedArtistRanking(
                normalizedKey: entry.key,
                canonicalName: entry.rec.canonicalName,
                genre: entry.rec.genre ?? ArtistDatabase.genre(forArtist: entry.rec.canonicalName),
                totalSeconds: entry.totalSecs,
                playCount: entry.totalPlays,
                sharePercentage: share,
                topTrackTitle: entry.filteredTracks.first?.title,
                trackEntries: entry.filteredTracks
            )
        }

        let namedArtists = allRankings.filter { $0.normalizedKey != "unknown artist" }

        let topSongs: [WrappedTrackRanking] = scopeStats.tracksGlobalSeconds.compactMap { tk, secs in
            let meta = scopeStats.tracksMeta[tk]
            if strictMode {
                guard let rel = meta?.relativePath, activeVerified.contains(rel) else { return nil }
            }
            return WrappedTrackRanking(
                normalizedKey: tk,
                title: meta?.title ?? tk.components(separatedBy: "::").last ?? tk,
                primaryArtist: meta?.primaryArtist ?? "Unknown Artist",
                relativePath: meta?.relativePath,
                totalSeconds: secs,
                playCount: scopeStats.tracksGlobalPlays[tk] ?? 0
            )
        }
        .sorted { lhs, rhs in
            if lhs.totalSeconds != rhs.totalSeconds { return lhs.totalSeconds > rhs.totalSeconds }
            if lhs.playCount != rhs.playCount { return lhs.playCount > rhs.playCount }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }

        var genreBuckets: [String: Double] = [:]
        var categorizedTotal = 0.0
        for artist in namedArtists {
            let g = artist.genre ?? "Independent / Other"
            genreBuckets[g, default: 0] += artist.totalSeconds
            categorizedTotal += artist.totalSeconds
        }
        let topGenres = genreBuckets
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .map { (genre: $0.key, seconds: $0.value, percentage: categorizedTotal > 0 ? ($0.value / categorizedTotal) * 100.0 : 0) }

        let cal = Self.gregorianLocalCalendar
        let monthSymbols = cal.shortMonthSymbols
        let fullMonthSymbols = cal.monthSymbols
        let monthlyBreakdown: [(month: Int, label: String, seconds: Double)] = (1...12).map { m in
            let label = (m - 1) < monthSymbols.count ? monthSymbols[m - 1] : "\(m)"
            return (m, label, scopeStats.secondsByMonth[m] ?? 0)
        }
        let peakMonthEntry = monthlyBreakdown.max(by: { $0.seconds < $1.seconds })
        let peakMonth: (month: Int, name: String, seconds: Double)? = {
            guard let p = peakMonthEntry, p.seconds > 0 else { return nil }
            let full = (p.month - 1) < fullMonthSymbols.count ? fullMonthSymbols[p.month - 1] : p.label
            return (p.month, full, p.seconds)
        }()

        let peakHour = scopeStats.secondsByHour.max(by: { $0.value < $1.value })?.key
        let peakHourLabel: String = {
            guard let h = peakHour else { return "Anytime Listener" }
            switch h {
            case 5..<11: return "Early Morning (\(formattedHour(h)))"
            case 11..<17: return "Afternoon (\(formattedHour(h)))"
            case 17..<22: return "Evening Prime (\(formattedHour(h)))"
            default: return "Night Owl (\(formattedHour(h)))"
            }
        }()

        let streak = computeLongestStreak(from: scopeStats.activeDayStrings)
        let persona = computePersona(
            hero: namedArtists.first,
            uniqueNamedCount: namedArtists.count,
            genreCount: topGenres.count,
            peakHour: peakHour,
            streak: streak,
            totalMinutes: Int((totalSec / 60.0).rounded()),
            scopeYear: year
        )

        return WrappedSummaryReport(
            scopeLabel: scopeLabel,
            year: year,
            totalSeconds: totalSec,
            totalPlays: totalPlaysCount,
            namedArtists: namedArtists,
            allArtists: allRankings,
            topSongs: topSongs,
            topGenres: topGenres,
            monthlyBreakdown: monthlyBreakdown,
            peakMonth: peakMonth,
            peakHourLabel: peakHourLabel,
            activeDaysCount: scopeStats.activeDayStrings.count,
            longestStreakDays: streak,
            personaTitle: persona.title,
            personaSubtitle: persona.subtitle,
            personaSystemImage: persona.icon,
            strictConfirmedOnly: strictMode,
            excludedUnconfirmedSeconds: excludedUnconfirmedSecs
        )
    }

    static func formatHoursMinutes(_ seconds: Double) -> String {
        let totalMins = Int((seconds / 60.0).rounded())
        if totalMins >= 60 {
            let h = totalMins / 60
            let m = totalMins % 60
            return m == 0 ? "\(h)h" : "\(h)h \(m)m"
        }
        if totalMins >= 1 {
            return "\(totalMins) min"
        }
        return "\(max(0, Int(seconds.rounded())))s"
    }

    // MARK: - Backup Merge & Reload

    /// Merges Wrapped stats from a backup archive into the live database without double-counting
    /// backups from the same device (using per-year/per-track max + set unions for days and aliases).
    @discardableResult
    func merge(fromBackupData data: Data) -> Bool {
        guard var incoming = try? JSONDecoder().decode(WrappedPersistedDatabase.self, from: data) else {
            return false
        }

        commitPendingDelta(isFinal: false, saveOnPauseOrFinal: false)
        _ = Self.migrateLegacyGlobalTrackKeys(in: &incoming)
        _ = Self.migrateLegacyGlobalTrackKeys(in: &db)

        for (year, incYear) in incoming.years {
            if var cur = db.years[year] {
                cur.activeDayStrings.formUnion(incYear.activeDayStrings)
                for (m, s) in incYear.secondsByMonth {
                    cur.secondsByMonth[m] = max(cur.secondsByMonth[m] ?? 0, s)
                }
                for (h, s) in incYear.secondsByHour {
                    cur.secondsByHour[h] = max(cur.secondsByHour[h] ?? 0, s)
                }

                for (ak, incRec) in incYear.artists {
                    if var curRec = cur.artists[ak] {
                        if curRec.genre == nil { curRec.genre = incRec.genre }
                        for (t, s) in incRec.tracksSeconds {
                            curRec.tracksSeconds[t] = max(curRec.tracksSeconds[t] ?? 0, s)
                        }
                        for (t, p) in incRec.tracksPlayCount {
                            curRec.tracksPlayCount[t] = max(curRec.tracksPlayCount[t] ?? 0, p)
                        }
                        for (t, path) in incRec.trackPaths where curRec.trackPaths[t] == nil {
                            curRec.trackPaths[t] = path
                        }
                        let sumTrackSecs = curRec.tracksSeconds.values.reduce(0, +)
                        let sumTrackPlays = curRec.tracksPlayCount.values.reduce(0, +)
                        curRec.totalSeconds = max(max(curRec.totalSeconds, incRec.totalSeconds), sumTrackSecs)
                        curRec.playCount = max(max(curRec.playCount, incRec.playCount), sumTrackPlays)
                        cur.artists[ak] = curRec
                    } else {
                        cur.artists[ak] = incRec
                    }
                }

                for (tk, s) in incYear.tracksGlobalSeconds {
                    cur.tracksGlobalSeconds[tk] = max(cur.tracksGlobalSeconds[tk] ?? 0, s)
                }
                for (tk, p) in incYear.tracksGlobalPlays {
                    cur.tracksGlobalPlays[tk] = max(cur.tracksGlobalPlays[tk] ?? 0, p)
                }
                for (tk, incMeta) in incYear.tracksMeta {
                    if let existing = cur.tracksMeta[tk] {
                        cur.tracksMeta[tk] = WrappedTrackSummary(
                            title: existing.title.isEmpty ? incMeta.title : existing.title,
                            primaryArtist: existing.primaryArtist == "Unknown Artist" ? incMeta.primaryArtist : existing.primaryArtist,
                            relativePath: existing.relativePath ?? incMeta.relativePath
                        )
                    } else {
                        cur.tracksMeta[tk] = incMeta
                    }
                }

                let sumArtistSecs = cur.artists.values.reduce(0.0) { $0 + $1.totalSeconds }
                let sumArtistPlays = cur.artists.values.reduce(0) { $0 + $1.playCount }
                cur.totalSeconds = max(max(cur.totalSeconds, incYear.totalSeconds), sumArtistSecs)
                cur.totalPlays = max(max(cur.totalPlays, incYear.totalPlays), sumArtistPlays)
                db.years[year] = cur
            } else {
                db.years[year] = incYear
            }
        }

        for (aliasKey, aliasValue) in incoming.customArtistAliases where db.customArtistAliases[aliasKey] == nil {
            db.customArtistAliases[aliasKey] = aliasValue
        }

        if let incomingIgnored = incoming.ignoredChannelNames, !incomingIgnored.isEmpty {
            var mergedIgnored = db.ignoredChannelNames ?? []
            var seen = Set(mergedIgnored)
            for name in incomingIgnored where seen.insert(name).inserted {
                mergedIgnored.append(name)
            }
            db.ignoredChannelNames = mergedIgnored
        }

        db.revealedYears.formUnion(incoming.revealedYears)
        syncIgnoredChannelsCache()
        lastUpdatedTick = .now
        markDirty()
        flushDiskSave()
        evaluateDecemberPremiereIfNeeded()
        return true
    }

    /// Additive merge for listening stats collected in-memory before first unlock once protected disk data opens.
    private static func mergeAdditive(_ delta: WrappedPersistedDatabase, into base: inout WrappedPersistedDatabase) {
        for (year, incYear) in delta.years {
            if var cur = base.years[year] {
                cur.totalSeconds += incYear.totalSeconds
                cur.totalPlays += incYear.totalPlays
                cur.activeDayStrings.formUnion(incYear.activeDayStrings)
                for (m, s) in incYear.secondsByMonth { cur.secondsByMonth[m, default: 0] += s }
                for (h, s) in incYear.secondsByHour { cur.secondsByHour[h, default: 0] += s }
                for (tk, s) in incYear.tracksGlobalSeconds { cur.tracksGlobalSeconds[tk, default: 0] += s }
                for (tk, p) in incYear.tracksGlobalPlays { cur.tracksGlobalPlays[tk, default: 0] += p }
                for (tk, incMeta) in incYear.tracksMeta {
                    let existing = cur.tracksMeta[tk]
                    cur.tracksMeta[tk] = WrappedTrackSummary(
                        title: incMeta.title.isEmpty ? (existing?.title ?? "") : incMeta.title,
                        primaryArtist: incMeta.primaryArtist == "Unknown Artist" ? (existing?.primaryArtist ?? "Unknown Artist") : incMeta.primaryArtist,
                        relativePath: incMeta.relativePath ?? existing?.relativePath
                    )
                }
                for (ak, incRec) in incYear.artists {
                    var target = cur.artists[ak] ?? WrappedArtistRecord(canonicalName: incRec.canonicalName, genre: incRec.genre)
                    if target.genre == nil { target.genre = incRec.genre }
                    target.totalSeconds += incRec.totalSeconds
                    target.playCount += incRec.playCount
                    for (t, s) in incRec.tracksSeconds { target.tracksSeconds[t, default: 0] += s }
                    for (t, p) in incRec.tracksPlayCount { target.tracksPlayCount[t, default: 0] += p }
                    for (t, path) in incRec.trackPaths { target.trackPaths[t] = path }
                    cur.artists[ak] = target
                }
                base.years[year] = cur
            } else {
                base.years[year] = incYear
            }
        }
        for (k, v) in delta.customArtistAliases {
            base.customArtistAliases[k] = v
        }
        if let incomingIgnored = delta.ignoredChannelNames, !incomingIgnored.isEmpty {
            var merged = base.ignoredChannelNames ?? []
            var seen = Set(merged)
            for name in incomingIgnored where seen.insert(name).inserted {
                merged.append(name)
            }
            base.ignoredChannelNames = merged
        }
        base.revealedYears.formUnion(delta.revealedYears)
    }

    // MARK: - Helpers & Persistence

    private func computePersona(
        hero: WrappedArtistRanking?,
        uniqueNamedCount: Int,
        genreCount: Int,
        peakHour: Int?,
        streak: Int,
        totalMinutes: Int,
        scopeYear: Int?
    ) -> (title: String, subtitle: String, icon: String) {
        if let hero, hero.sharePercentage >= 45, totalMinutes >= 5 {
            return (
                "The Devoted Superfan",
                "\(Int(hero.sharePercentage.rounded()))% of your listening belonged to \(hero.canonicalName).",
                "crown.fill"
            )
        }
        if let h = peakHour, (h >= 22 || h <= 4) {
            return (
                "The Midnight Curator",
                "Your soundtrack comes alive late at night.",
                "moon.stars.fill"
            )
        }
        if uniqueNamedCount >= 18 || genreCount >= 5 {
            return (
                "The Sonic Explorer",
                "You ventured across \(uniqueNamedCount) artists and \(max(1, genreCount)) genres.",
                "sparkles"
            )
        }
        if streak >= 5 {
            return (
                "The Daily Ritualist",
                "\(streak)-day listening streak — music is part of your routine.",
                "flame.fill"
            )
        }
        if hero != nil {
            return (
                "The Focused Listener",
                "Keep pressing play — your listening story grows with every track.",
                "headphones"
            )
        }
        let label = scopeYear.map { "\($0) Wrapped" } ?? "All-Time Wrapped"
        return (
            "Ready to Press Play",
            "Play your songs or videos offline to build your \(label).",
            "waveform"
        )
    }

    private func computeLongestStreak(from dayStrings: Set<String>) -> Int {
        guard !dayStrings.isEmpty else { return 0 }
        let utcCal = Self.utcGregorianCalendar
        let dates: [Date] = {
            Self.dayFormatterLock.lock()
            defer { Self.dayFormatterLock.unlock() }
            return dayStrings.compactMap { Self.utcGregorianDayFormatter.date(from: $0) }.sorted()
        }()
        guard !dates.isEmpty else { return 0 }
        var best = 1
        var current = 1
        for idx in 1..<dates.count {
            let diff = utcCal.dateComponents([.day], from: dates[idx - 1], to: dates[idx]).day ?? 0
            if diff == 1 {
                current += 1
                best = max(best, current)
            } else if diff > 1 {
                current = 1
            }
        }
        return best
    }

    private func formattedHour(_ hour: Int) -> String {
        let h12 = hour % 12 == 0 ? 12 : hour % 12
        let ampm = hour < 12 ? "AM" : "PM"
        return "\(h12) \(ampm)"
    }

    private func markDirty() {
        isDirty = true
        if dirtySinceUptime == nil {
            dirtySinceUptime = ProcessInfo.processInfo.systemUptime
        }
    }

    private func scheduleDiskSave(immediate: Bool) {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        isDirty = true
        if dirtySinceUptime == nil {
            dirtySinceUptime = nowUptime
        }
        guard recordFile.isLoaded else { return }

        let dirtyAge = dirtySinceUptime.map { nowUptime - $0 } ?? 0
        if immediate || dirtyAge >= Self.maxDirtyAgeBeforeForcedSave {
            pendingDiskSaveTask?.cancel()
            pendingDiskSaveTask = nil
            dispatchAsyncSnapshotSave()
            return
        }

        // Max-dirty-age throttle: do NOT cancel an already-scheduled save on every heartbeat!
        guard pendingDiskSaveTask == nil else { return }
        let delay = max(1.0, min(Self.normalSaveThrottleInterval, Self.maxDirtyAgeBeforeForcedSave - dirtyAge))
        pendingDiskSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.pendingDiskSaveTask = nil
            guard self.isDirty else { return }
            self.dispatchAsyncSnapshotSave()
        }
    }

    private func dispatchAsyncSnapshotSave() {
        guard recordFile.isLoaded else { return }
        let snapshot = db
        isDirty = false
        dirtySinceUptime = nil
        let recordFile = self.recordFile
        persistenceQueue.async {
            Self.persistSnapshot(snapshot, using: recordFile)
        }
    }

    func flushDiskSave() {
        commitPendingDelta(isFinal: false, saveOnPauseOrFinal: false)
        pendingDiskSaveTask?.cancel()
        pendingDiskSaveTask = nil

        let shouldWrite = isDirty && recordFile.isLoaded
        let snapshot = db
        if shouldWrite {
            isDirty = false
            dirtySinceUptime = nil
        }
        let recordFile = self.recordFile
        persistenceQueue.sync {
            if shouldWrite {
                Self.persistSnapshot(snapshot, using: recordFile)
            }
        }
    }

    private final class BackgroundTaskGate: @unchecked Sendable {
        private let lock = NSLock()
        private var taskID: UIBackgroundTaskIdentifier = .invalid

        func set(_ id: UIBackgroundTaskIdentifier) {
            lock.lock()
            taskID = id
            lock.unlock()
        }

        func endOnce() {
            lock.lock()
            let id = taskID
            taskID = .invalid
            lock.unlock()
            guard id != .invalid else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    UIApplication.shared.endBackgroundTask(id)
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        UIApplication.shared.endBackgroundTask(id)
                    }
                }
            }
        }
    }

    private func flushDiskSaveInBackgroundTask() {
        commitPendingDelta(isFinal: false, saveOnPauseOrFinal: false)
        pendingDiskSaveTask?.cancel()
        pendingDiskSaveTask = nil

        let shouldWrite = isDirty && recordFile.isLoaded
        let snapshot = db
        if shouldWrite {
            isDirty = false
            dirtySinceUptime = nil
        }

        let gate = BackgroundTaskGate()
        let startedID: UIBackgroundTaskIdentifier = MainActor.assumeIsolated {
            UIApplication.shared.beginBackgroundTask(withName: "ListeningWrappedFlush") {
                gate.endOnce()
            }
        }
        gate.set(startedID)

        let recordFile = self.recordFile
        persistenceQueue.async {
            if shouldWrite {
                Self.persistSnapshot(snapshot, using: recordFile)
            }
            gate.endOnce()
        }
    }

    private static func persistSnapshot(
        _ snapshot: WrappedPersistedDatabase,
        using recordFile: RecordFile<WrappedPersistedDatabase>
    ) {
        guard recordFile.isLoaded else { return }
        let isEffectivelyEmpty = snapshot.years.isEmpty
            && snapshot.customArtistAliases.isEmpty
            && (snapshot.ignoredChannelNames?.isEmpty ?? true)
            && snapshot.revealedYears.isEmpty
        if isEffectivelyEmpty && recordFile.sizeOnDisk > 0 {
            return
        }
        _ = recordFile.save(snapshot)
    }

    /// Used after a backup was restored (Replace Restore).
    func reloadFromDisk() {
        pendingDiskSaveTask?.cancel()
        pendingDiskSaveTask = nil
        persistenceQueue.sync {}
        isDirty = false
        dirtySinceUptime = nil
        loadFromDisk(mergePreUnlockDelta: false)
        lastUpdatedTick = .now
        evaluateDecemberPremiereIfNeeded()
    }

    private func loadFromDisk(mergePreUnlockDelta: Bool) {
        let preUnlockDB = mergePreUnlockDelta ? db : WrappedPersistedDatabase()
        let hadPreUnlockData = mergePreUnlockDelta && (
            !preUnlockDB.years.isEmpty
                || !preUnlockDB.customArtistAliases.isEmpty
                || !(preUnlockDB.ignoredChannelNames?.isEmpty ?? true)
                || !preUnlockDB.revealedYears.isEmpty
        )

        switch recordFile.load() {
        case .value(var loaded), .spareCopy(var loaded):
            let migratedDisk = Self.migrateLegacyGlobalTrackKeys(in: &loaded)
            if hadPreUnlockData {
                var preUnlockMigrated = preUnlockDB
                _ = Self.migrateLegacyGlobalTrackKeys(in: &preUnlockMigrated)
                Self.mergeAdditive(preUnlockMigrated, into: &loaded)
            }
            db = loaded
            syncIgnoredChannelsCache()
            if hadPreUnlockData || isDirty {
                scheduleDiskSave(immediate: true)
            } else if migratedDisk {
                scheduleDiskSave(immediate: false)
            }
        case .none, .lost:
            if hadPreUnlockData {
                db = preUnlockDB
                syncIgnoredChannelsCache()
                scheduleDiskSave(immediate: true)
            } else {
                db = WrappedPersistedDatabase()
                syncIgnoredChannelsCache()
            }
        case .unavailable:
            // Protected data unavailable before first unlock: refuse to overwrite until unlock + merge succeeds.
            observeProtectedDataAvailabilityIfNeeded()
        }
    }

    private func registerLifecycleObservers() {
        let center = NotificationCenter.default
        let bgObs = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.flushDiskSaveInBackgroundTask()
        }
        let termObs = center.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.flushDiskSave()
        }
        lifecycleObservers = [bgObs, termObs]
    }

    private func observeProtectedDataAvailabilityIfNeeded() {
        guard protectedDataObserver == nil else { return }
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if let obs = self.protectedDataObserver {
                NotificationCenter.default.removeObserver(obs)
                self.protectedDataObserver = nil
            }
            if !self.recordFile.isLoaded {
                self.commitPendingDelta(isFinal: false, saveOnPauseOrFinal: false)
                self.loadFromDisk(mergePreUnlockDelta: true)
                self.lastUpdatedTick = .now
                self.evaluateDecemberPremiereIfNeeded()
            }
        }
    }

    @discardableResult
    private static func migrateLegacyGlobalTrackKeys(in database: inout WrappedPersistedDatabase) -> Bool {
        var didMigrate = false
        for year in Array(database.years.keys) {
            guard var stats = database.years[year] else { continue }
            let allKeys = Set(stats.tracksGlobalSeconds.keys)
                .union(stats.tracksGlobalPlays.keys)
                .union(stats.tracksMeta.keys)
            guard allKeys.contains(where: { !$0.contains("::") }) else { continue }

            var newSeconds: [String: Double] = [:]
            var newPlays: [String: Int] = [:]
            var newMeta: [String: WrappedTrackSummary] = [:]

            for oldKey in allKeys.sorted() {
                let secs = stats.tracksGlobalSeconds[oldKey] ?? 0
                let plays = stats.tracksGlobalPlays[oldKey] ?? 0
                let meta = stats.tracksMeta[oldKey]

                let targetKey: String
                if oldKey.contains("::") {
                    targetKey = oldKey
                } else {
                    let artist = meta?.primaryArtist ?? "Unknown Artist"
                    let title = meta?.title ?? oldKey
                    targetKey = makeGlobalTrackKey(artist: artist, title: title)
                    didMigrate = true
                }

                if secs > 0 || stats.tracksGlobalSeconds[oldKey] != nil {
                    newSeconds[targetKey, default: 0] += secs
                }
                if plays > 0 || stats.tracksGlobalPlays[oldKey] != nil {
                    newPlays[targetKey, default: 0] += plays
                }
                if let meta {
                    if let existing = newMeta[targetKey] {
                        newMeta[targetKey] = WrappedTrackSummary(
                            title: existing.title.isEmpty ? meta.title : existing.title,
                            primaryArtist: existing.primaryArtist == "Unknown Artist" ? meta.primaryArtist : existing.primaryArtist,
                            relativePath: existing.relativePath ?? meta.relativePath
                        )
                    } else {
                        newMeta[targetKey] = meta
                    }
                }
            }

            stats.tracksGlobalSeconds = newSeconds
            stats.tracksGlobalPlays = newPlays
            stats.tracksMeta = newMeta
            database.years[year] = stats
        }
        return didMigrate
    }

    private static func safeArtistKey(_ artistName: String) -> String {
        let key = ArtistDatabase.normalizeLookupKey(artistName)
        return key.isEmpty ? "unknown artist" : key
    }

    private static func makeGlobalTrackKey(artist: String, title: String) -> String {
        let artistKey = safeArtistKey(artist)
        let trackNorm = ArtistDatabase.normalizeLookupKey(title)
        let safeTrackKey = trackNorm.isEmpty ? title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : trackNorm
        return "\(artistKey)::\(safeTrackKey)"
    }

    private static func resolvedDisplayTitle(_ raw: String?, fallback: String) -> String {
        if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return trimmed
        }
        return fallback
    }

    private static func makeFallbackSessionKey(
        path: String,
        title: String,
        artistTag: String?,
        isArtistVerified: Bool
    ) -> String {
        "\(path)|\(title)|\(artistTag ?? "")|\(isArtistVerified ? "1" : "0")"
    }

    private static func makeMetadataSignature(
        path: String,
        title: String,
        artistTag: String?,
        isArtistVerified: Bool,
        customGenre: String?
    ) -> String {
        "\(path)|\(title)|\(artistTag ?? "")|\(isArtistVerified ? "1" : "0")|\(customGenre ?? "")"
    }

    private static func normalizedRate(_ rate: Double) -> Double {
        guard rate.isFinite, rate > 0 else { return 1.0 }
        return max(0.25, min(rate, 4.0))
    }

    private static func normalizedMediaTime(_ mediaTime: Double?) -> Double? {
        guard let mediaTime, mediaTime.isFinite, mediaTime >= 0 else { return nil }
        return mediaTime
    }

    private static func normalizedDuration(_ duration: Double?) -> Double? {
        guard let duration, duration.isFinite, duration > 0 else { return nil }
        return duration
    }

    private static var gregorianLocalCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        return cal
    }

    private static let utcGregorianCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return cal
    }()

    private static let dayFormatterLock = NSLock()

    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static let utcGregorianDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static func dayString(for date: Date) -> String {
        dayFormatterLock.lock()
        defer { dayFormatterLock.unlock() }
        dayKeyFormatter.timeZone = .autoupdatingCurrent
        return dayKeyFormatter.string(from: date)
    }
}
