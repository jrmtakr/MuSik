import AVFoundation
import Foundation
import Observation
@preconcurrency import Speech
import UIKit

struct WholeSongAIResult: Codable, Hashable, Sendable {
    let relativePath: String
    var completedFullListen: Bool
    var identifiedTitle: String?
    var identifiedAlbum: String?
    var identifiedArtist: String?
    var identifiedGenre: String?
    var confidenceScore: Int
    var heardWordCount: Int
    var heardExcerpt: String?
    var generatedLyricsAvailable: Bool
    var analyzedAt: Date
}

@MainActor
@Observable
final class WholeSongAIService {
    static let shared = WholeSongAIService()

    var activeTrackPath: String? {
        didSet {
            BackgroundWorkCoordinator.shared.refreshBackgroundState()
        }
    }
    var progressFraction: Double = 0
    var statusMessage: String?
    var lastError: String?
    var resultsByPath: [String: WholeSongAIResult] = [:]

    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var activeRunID: UUID?
    @ObservationIgnored private var pendingSaveTask: Task<Void, Never>?
    @ObservationIgnored private var attemptedPaths: [String: Date] = [:]
    @ObservationIgnored private var listenCache = ListenCache()
    @ObservationIgnored private let diskQueue = DispatchQueue(label: "com.musicplayer.wholesongai.disk", qos: .utility)
    @ObservationIgnored private var mayOverwriteDisk = true
    @ObservationIgnored private var protectedDataObserver: NSObjectProtocol?
    @ObservationIgnored private var backgroundObserver: NSObjectProtocol?

    private static let retryCooldownSeconds: TimeInterval = 600
    private static let unreleasedVersionTags: Set<String> = [
        "unreleased", "leak", "leaked", "og", "demo", "v1", "v2", "v3",
        "alt", "alternate", "alternate verse", "ref", "reference"
    ]

    /// Short-TTL LRU cache of `SongAudioListener.ListenSummary` keyed by lyrics cache key so
    /// repeated callers don't run Whisper twice on the same track. Validates file size, mtime, and covered seconds.
    private struct ListenCache {
        private struct Entry {
            let summary: SongAudioListener.ListenSummary
            let relativePath: String
            let fileSize: Int64
            let fileModTime: Int
            let coveredSeconds: Double
            let storedAt: Date
        }

        private let maxEntries: Int
        private let ttl: TimeInterval
        private var entries: [String: Entry] = [:]
        private var accessOrder: [String] = []

        init(maxEntries: Int = 12, ttl: TimeInterval = 600) {
            self.maxEntries = maxEntries
            self.ttl = ttl
        }

        mutating func get(
            _ key: String,
            fileSize: Int64,
            fileModTime: Int,
            requiredSeconds: Double,
            now: Date = Date()
        ) -> SongAudioListener.ListenSummary? {
            guard let entry = entries[key] else { return nil }
            if now.timeIntervalSince(entry.storedAt) > ttl
                || entry.fileSize != fileSize
                || entry.fileModTime != fileModTime {
                entries.removeValue(forKey: key)
                accessOrder.removeAll { $0 == key }
                return nil
            }
            if requiredSeconds > 1.0 && entry.coveredSeconds < requiredSeconds - 1.0 {
                return nil
            }
            accessOrder.removeAll { $0 == key }
            accessOrder.append(key)
            return entry.summary
        }

        mutating func set(
            _ summary: SongAudioListener.ListenSummary,
            for key: String,
            relativePath: String,
            fileSize: Int64,
            fileModTime: Int,
            coveredSeconds: Double,
            now: Date = Date()
        ) {
            guard summary.listenedBy != .waitingForModel else { return }
            pruneExpired(now: now)
            entries[key] = Entry(
                summary: summary,
                relativePath: relativePath,
                fileSize: fileSize,
                fileModTime: fileModTime,
                coveredSeconds: coveredSeconds,
                storedAt: now
            )
            accessOrder.removeAll { $0 == key }
            accessOrder.append(key)
            while accessOrder.count > maxEntries {
                let oldest = accessOrder.removeFirst()
                entries.removeValue(forKey: oldest)
            }
        }

        mutating func remove(_ key: String) {
            entries.removeValue(forKey: key)
            accessOrder.removeAll { $0 == key }
        }

        mutating func removeWhere(_ predicate: (String) -> Bool) {
            let toRemove = entries.compactMap { key, entry in
                predicate(entry.relativePath) ? key : nil
            }
            guard !toRemove.isEmpty else { return }
            let removeSet = Set(toRemove)
            for key in toRemove {
                entries.removeValue(forKey: key)
            }
            accessOrder.removeAll { removeSet.contains($0) }
        }

        private mutating func pruneExpired(now: Date) {
            let expired = entries.compactMap { key, entry in
                now.timeIntervalSince(entry.storedAt) > ttl ? key : nil
            }
            guard !expired.isEmpty else { return }
            let expiredSet = Set(expired)
            for key in expired {
                entries.removeValue(forKey: key)
            }
            accessOrder.removeAll { expiredSet.contains($0) }
        }
    }

    private struct TimedHeardWord: Sendable {
        let text: String
        let startTime: Double
        let endTime: Double
    }

    private static var stateFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("whole_song_ai_state.json")
    }

    private init() {
        _ = LibraryRestore.recoverAtLaunch
        loadFromDisk()
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.activeTask != nil || self.activeTrackPath != nil {
                    self.cancelActiveListen()
                }
            }
        }
    }

    private var isAppBackgrounded: Bool {
        UIApplication.shared.applicationState == .background || MediaManager.shared.isInBackground
    }

    // MARK: - Public Query & Trigger APIs

    func isListening(to item: MediaItem) -> Bool {
        activeTrackPath == item.relativePath
    }

    func hasCompletedFirstListen(for item: MediaItem) -> Bool {
        resultsByPath[item.relativePath]?.completedFullListen == true
    }

    func result(for item: MediaItem) -> WholeSongAIResult? {
        resultsByPath[item.relativePath]
    }

    /// True when the track appears unknown/unidentified and has not yet completed its first-time full-song AI listen.
    func isUnknownSongNeedingFirstListen(_ item: MediaItem) -> Bool {
        guard !item.relativePath.hasPrefix("__remote__/"),
              !hasCompletedFirstListen(for: item),
              !MediaManager.shared.isArtistVerified(for: item) else {
            return false
        }

        if let dur = item.durationSeconds, dur > 1800 {
            return false
        }

        let rawArtist = item.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ignoredChannels = ListeningWrappedService.shared.ignoredChannels
        let extracted = ArtistDatabase.extractArtists(
            rawArtistTag: rawArtist.isEmpty ? nil : rawArtist,
            rawTitle: item.displayTitle,
            fileName: item.fileName,
            ignoredChannels: ignoredChannels,
            isArtistVerified: false
        )

        let normArtist = ArtistDatabase.normalizeLookupKey(extracted.primaryArtist)
        if normArtist.isEmpty || normArtist == "unknown artist" {
            return true
        }
        if ArtistDatabase.looksLikeUploaderChannel(extracted.primaryArtist, customIgnoredChannels: ignoredChannels) {
            return true
        }

        let hasAlbum = !(item.album?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if !extracted.matchedFromCatalog && !hasAlbum {
            return true
        }

        return false
    }

    /// While an unknown song is on its first listen (before AI finishes listening to the whole song),
    /// lyrics should not be guessed prematurely so the UI cleanly displays "Analyzing Lyrics".
    func shouldDeferOnlineLyricsForFirstListen(_ item: MediaItem) -> Bool {
        guard !item.relativePath.hasPrefix("__remote__/") else { return false }
        return isUnknownSongNeedingFirstListen(item) || isListening(to: item)
    }

    private func isOnRetryCooldown(_ relativePath: String) -> Bool {
        guard let lastAttempt = attemptedPaths[relativePath] else { return false }
        if Date().timeIntervalSince(lastAttempt) < Self.retryCooldownSeconds {
            return true
        }
        attemptedPaths.removeValue(forKey: relativePath)
        return false
    }

    func handlePlaybackStarted(for item: MediaItem) {
        if isAppBackgrounded {
            if activeTask != nil || activeTrackPath != nil {
                cancelActiveListen()
            }
            return
        }

        guard !item.relativePath.hasPrefix("__remote__/") else {
            if activeTrackPath != nil {
                cancelActiveListen()
            }
            return
        }

        if activeTrackPath == item.relativePath {
            return
        }

        if activeTrackPath != nil {
            cancelActiveListen()
        }

        if isUnknownSongNeedingFirstListen(item),
           !isOnRetryCooldown(item.relativePath),
           !SongIdentificationService.shared.isIdentifying(item),
           !SongIdentificationService.isImportInProgress() {
            startWholeSongListen(for: item, force: false)
        }
    }

    func resumeDeferredIfPlaying(_ item: MediaItem) {
        guard !isAppBackgrounded,
              MediaManager.shared.currentItem?.relativePath == item.relativePath,
              !SongIdentificationService.isImportInProgress(),
              !isOnRetryCooldown(item.relativePath),
              isUnknownSongNeedingFirstListen(item),
              !SongIdentificationService.shared.isIdentifying(item) else {
            return
        }
        startWholeSongListen(for: item, force: false)
    }

    private static func fileSignature(for url: URL) -> (size: Int64, modTime: Int)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modTime = Int((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        return (size, modTime)
    }

    func cachedListenSummary(for item: MediaItem, requiredSeconds: Double? = nil) -> SongAudioListener.ListenSummary? {
        guard let sig = Self.fileSignature(for: item.fileURL) else { return nil }
        let key = SyncedLyricsService.shared.cacheKey(for: item)
        let needed = min(1800.0, requiredSeconds ?? item.durationSeconds ?? 0)
        return listenCache.get(key, fileSize: sig.size, fileModTime: sig.modTime, requiredSeconds: needed)
    }

    func cacheListenSummary(_ summary: SongAudioListener.ListenSummary, for item: MediaItem, coveredSeconds: Double? = nil) {
        guard let sig = Self.fileSignature(for: item.fileURL) else { return }
        let key = SyncedLyricsService.shared.cacheKey(for: item)
        let covered = coveredSeconds
            ?? item.durationSeconds.map { min(1800.0, $0) }
            ?? summary.words.map(\.endTime).max()
            ?? 0
        listenCache.set(
            summary,
            for: key,
            relativePath: item.relativePath,
            fileSize: sig.size,
            fileModTime: sig.modTime,
            coveredSeconds: covered
        )
    }

    func triggerIfFirstTimeUnknown(item: MediaItem) {
        guard !isAppBackgrounded,
              !item.relativePath.hasPrefix("__remote__/"),
              !hasCompletedFirstListen(for: item),
              !isOnRetryCooldown(item.relativePath),
              activeTrackPath != item.relativePath,
              !SongIdentificationService.shared.isIdentifying(item),
              !SongIdentificationService.isImportInProgress(),
              !SyncedLyricsService.shared.hasFinalizedDiskCache(for: item),
              LyricsBackgroundPreprocessor.shared.activeRelativePath != item.relativePath else {
            return
        }
        if let dur = item.durationSeconds, dur > 1800 {
            return
        }
        startWholeSongListen(for: item, force: false)
    }

    func startWholeSongListen(for item: MediaItem, force: Bool = true) {
        guard !item.relativePath.hasPrefix("__remote__/"),
              LyricsBackgroundPreprocessor.shared.activeRelativePath != item.relativePath else {
            return
        }
        if force {
            attemptedPaths.removeValue(forKey: item.relativePath)
            let listenKey = SyncedLyricsService.shared.cacheKey(for: item)
            listenCache.remove(listenKey)
            listenCache.removeWhere { $0 == item.relativePath }
        } else if hasCompletedFirstListen(for: item) ||
                    isOnRetryCooldown(item.relativePath) ||
                    activeTrackPath == item.relativePath ||
                    SongIdentificationService.shared.isIdentifying(item) ||
                    SyncedLyricsService.shared.hasFinalizedDiskCache(for: item) {
            return
        }

        activeTask?.cancel()
        let runID = UUID()
        activeRunID = runID
        activeTrackPath = item.relativePath
        progressFraction = 0.02
        statusMessage = "Preparing to listen to whole song..."
        lastError = nil

        let capturedItem = item
        activeTask = Task { [weak self] in
            await self?.runFullSongAnalysis(for: capturedItem, runID: runID)
        }
    }

    func markCompletedFromImport(
        relativePath: String,
        title: String?,
        album: String?,
        artist: String?,
        genre: String?,
        heardWordCount: Int,
        heardExcerpt: String?,
        hasLyrics: Bool
    ) {
        if activeTrackPath == relativePath {
            cancelActiveListen()
        }
        resultsByPath[relativePath] = WholeSongAIResult(
            relativePath: relativePath,
            completedFullListen: true,
            identifiedTitle: title,
            identifiedAlbum: album,
            identifiedArtist: artist,
            identifiedGenre: genre,
            confidenceScore: hasLyrics ? 100 : (heardWordCount > 0 ? 75 : 50),
            heardWordCount: heardWordCount,
            heardExcerpt: heardExcerpt,
            generatedLyricsAvailable: hasLyrics,
            analyzedAt: .now
        )
        scheduleSave()
    }

    func cancelActiveListen() {
        activeTask?.cancel()
        activeTask = nil
        activeRunID = nil
        activeTrackPath = nil
        progressFraction = 0
        statusMessage = nil
    }

    func rekeyPath(from oldPath: String, to newPath: String) {
        if activeTrackPath == oldPath {
            activeTrackPath = newPath
        }
        if let attemptDate = attemptedPaths.removeValue(forKey: oldPath) {
            attemptedPaths[newPath] = attemptDate
        }
        listenCache.removeWhere { $0 == oldPath || $0 == newPath }
        if var existing = resultsByPath.removeValue(forKey: oldPath) {
            existing = WholeSongAIResult(
                relativePath: newPath,
                completedFullListen: existing.completedFullListen,
                identifiedTitle: existing.identifiedTitle,
                identifiedAlbum: existing.identifiedAlbum,
                identifiedArtist: existing.identifiedArtist,
                identifiedGenre: existing.identifiedGenre,
                confidenceScore: existing.confidenceScore,
                heardWordCount: existing.heardWordCount,
                heardExcerpt: existing.heardExcerpt,
                generatedLyricsAvailable: existing.generatedLyricsAvailable,
                analyzedAt: existing.analyzedAt
            )
            resultsByPath[newPath] = existing
            scheduleSave()
        }
    }

    func removePaths(matching predicate: (String) -> Bool) {
        var changed = false
        for key in Array(resultsByPath.keys) where predicate(key) {
            resultsByPath.removeValue(forKey: key)
            changed = true
        }
        listenCache.removeWhere(predicate)
        if let active = activeTrackPath, predicate(active) {
            cancelActiveListen()
        }
        if changed {
            scheduleSave()
        }
    }

    // MARK: - Full-Song Listening & Decision Pipeline

    private func runFullSongAnalysis(for item: MediaItem, runID: UUID) async {
        defer {
            if activeRunID == runID {
                activeRunID = nil
                activeTrackPath = nil
            }
        }

        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            _ = await Self.requestSpeechPermission()
        }
        guard !Task.isCancelled, activeRunID == runID else { return }

        let sourceFileURL = item.fileURL
        let asset = AVURLAsset(url: sourceFileURL)
        let loadedDur = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) }
        var totalSec: Double = 0
        if let loadedDur, loadedDur.isFinite, loadedDur > 1.0 {
            totalSec = loadedDur
        } else if let knownDur = item.durationSeconds, knownDur.isFinite, knownDur > 1.0 {
            totalSec = knownDur
        } else if let infoDur = await Task.detached(priority: .utility, operation: {
            FFmpegMediaService.probeMetadata(for: sourceFileURL)?.durationSeconds
        }).value, infoDur.isFinite, infoDur > 1.0 {
            totalSec = infoDur
        }
        guard !Task.isCancelled, activeRunID == runID else { return }

        // Step 1: Listen across the entire audio/video (WhisperKit first -> FFmpeg + overlapping SFSpeech fallback),
        // reusing a short-TTL cached summary when available.
        progressFraction = 0.04
        statusMessage = "Listening to whole song..."

        let requiredSeconds = totalSec > 1.0 ? min(totalSec, 1800.0) : (item.durationSeconds.map { min($0, 1800.0) } ?? 0)
        let summary: SongAudioListener.ListenSummary
        if let cachedSummary = cachedListenSummary(for: item, requiredSeconds: requiredSeconds) {
            summary = cachedSummary
            progressFraction = 0.84
            statusMessage = "Using recent audio analysis..."
        } else {
            let freshSummary = await SongAudioListener.listenWithSummary(
                to: sourceFileURL,
                titleHint: item.displayTitle,
                artistHint: item.artist,
                maxSeconds: 1800.0,
                skipBackupWhenModelCanListenLater: true
            ) { [weak self] chunkIdx, totalChunks, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.activeRunID == runID else { return }
                    let denom = Double(max(1, totalChunks))
                    self.progressFraction = max(0.04, (Double(max(0, chunkIdx - 1)) / denom) * 0.82)
                    self.statusMessage = "Listening to whole song (\(chunkIdx)/\(totalChunks))..."
                }
            }
            if Task.isCancelled || activeRunID != runID { return }
            if freshSummary.listenedBy != .waitingForModel {
                let coveredSec = max(requiredSeconds, freshSummary.words.map(\.endTime).max() ?? 0)
                cacheListenSummary(freshSummary, for: item, coveredSeconds: coveredSec)
            }
            summary = freshSummary
        }
        if Task.isCancelled || activeRunID != runID { return }
        if summary.listenedBy == .waitingForModel {
            // Not counted as listened to: cooldown prevents tight retry loops while model is unavailable.
            attemptedPaths[item.relativePath] = .now
            statusMessage = nil
            progressFraction = 0
            return
        }

        if totalSec <= 1.0, let lastHeardEnd = summary.words.map(\.endTime).max(), lastHeardEnd > 1.0 {
            totalSec = lastHeardEnd + 1.0
        }
        guard totalSec > 1.0 else {
            attemptedPaths[item.relativePath] = .now
            lastError = "Song duration could not be read."
            statusMessage = nil
            progressFraction = 0
            return
        }

        if summary.words.isEmpty && !summary.isMostlyInstrumental && SFSpeechRecognizer.authorizationStatus() != .authorized {
            attemptedPaths[item.relativePath] = .now
            lastError = "Speech Recognition permission is required for lyric analysis."
            statusMessage = nil
            progressFraction = 0
            return
        }

        let heardWordsForAlign = summary.words
        let allWords: [TimedHeardWord] = summary.words.map {
            TimedHeardWord(text: $0.rawText, startTime: $0.time, endTime: $0.endTime)
        }

        // Step 2: Create full-song lyrics after listening to the entire song
        progressFraction = 0.86
        statusMessage = "Creating lyrics from full song..."

        let fullTranscript = allWords.map(\.text).joined(separator: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let aiGeneratedLines = Self.buildSyncedLyricLines(from: allWords, totalDuration: totalSec)

        // Step 3: Decide what song, album, and artist it belongs to
        progressFraction = 0.92
        statusMessage = "Deciding song, album & artist..."

        let lyricClues = Self.extractRepresentativeClues(
            fromTranscript: fullTranscript,
            lines: aiGeneratedLines
        )

        let initialTitle = item.displayTitle
        let initialArtist = item.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sourceVideoID = MediaManager.shared.sourceVideoID(for: item)
        let ignoredChannels = ListeningWrappedService.shared.ignoredChannels

        async let verificationTask = TrackVerificationService.identifyFromFullSongTranscript(
            fullTranscript: fullTranscript,
            lyricClues: lyricClues,
            localDuration: totalSec,
            rawTitle: initialTitle,
            rawArtist: item.artist,
            sourceVideoID: sourceVideoID,
            ignoredChannels: ignoredChannels
        )
        async let prefetchedCandidatesTask = SyncedLyricsService.shared.prefetchCandidatesForImport(
            item: item,
            title: initialTitle,
            artist: initialArtist,
            duration: totalSec
        )

        let (verification, prefetchedCandidates) = await (verificationTask, prefetchedCandidatesTask)
        if Task.isCancelled || activeRunID != runID { return }

        let topCandidate = verification.candidates.first
        let topHasLyricEvidence = topCandidate?.matchReasons.contains(where: { $0.contains("Lyrics") }) == true
        let topTitleMatches = topCandidate.map {
            ArtistDatabase.normalizeLookupKey($0.trackTitle) == ArtistDatabase.normalizeLookupKey(item.displayTitle)
        } ?? false
        let isLocalFile = MediaManager.shared.sourceVideoID(for: item) == nil
        let hasUnreleasedMarker = SongIdentificationService.isUnreleasedFolder(relativePath: item.relativePath)
            || !SongIdentificationService.versionTags(item.displayTitle).isDisjoint(with: Self.unreleasedVersionTags)
            || !SongIdentificationService.versionTags(item.name).isDisjoint(with: Self.unreleasedVersionTags)

        let isConfidentMatch: Bool = {
            guard let top = topCandidate else { return false }
            // Never hijack unreleased/leak/demo/og tracks onto released catalog songs.
            guard !hasUnreleasedMarker else { return false }
            let thresholdMet = (top.score >= 76) || (topHasLyricEvidence && (top.score >= 66 || (topTitleMatches && top.score >= 56)))
            guard thresholdMet else { return false }
            if isLocalFile {
                if let candDur = top.durationSeconds, candDur > 10, totalSec > 10, abs(totalSec - candDur) > 5.0 {
                    return false
                }
                if let snippet = top.lyricsSnippet, !snippet.isEmpty, !fullTranscript.isEmpty {
                    let cov = SyncedLyricsService.heardWordsCoverage(lyricsText: snippet, heardText: fullTranscript)
                    guard cov >= 0.50 else { return false }
                } else if heardWordsForAlign.count >= SyncedLyricsService.minimumHeardWordsForCoverageCheck {
                    return false
                }
            }
            return SongIdentificationService.isAcceptableMetadataOverwrite(
                existingTitle: item.displayTitle,
                existingArtist: item.artist,
                candidateTitle: top.trackTitle,
                candidateArtist: top.artistName,
                bareFileName: item.name,
                source: top.sources.joined(separator: " + "),
                ignoredChannels: ListeningWrappedService.shared.ignoredChannels,
                isLocalFile: isLocalFile
            )
        }()

        var decidedTitle = item.displayTitle
        var decidedArtist = item.artist
        var decidedAlbum = item.album
        var decidedGenre: String?
        var decidedArtworkURL: URL?
        var confidenceScore = topCandidate?.score ?? 0

        if isConfidentMatch, let top = topCandidate {
            decidedTitle = top.trackTitle
            decidedArtist = top.artistName
            decidedAlbum = top.albumName
            decidedGenre = top.genre ?? ArtistDatabase.genre(forArtist: top.artistName)
            decidedArtworkURL = top.artworkURL
        } else {
            confidenceScore = 0
        }

        // Download artwork if missing and matched
        var downloadedArtwork: UIImage?
        if MediaManager.shared.thumbnails[item.relativePath] == nil,
           let artURL = decidedArtworkURL {
            if let (imgData, _) = try? await URLSession.shared.data(from: artURL) {
                downloadedArtwork = UIImage(data: imgData)
            }
        }
        if Task.isCancelled || activeRunID != runID { return }

        // Only overwrite track title/artist/album when verification reached high confidence.
        let cleanFinalArtist = decidedArtist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanFinalAlbum = decidedAlbum?.trimmingCharacters(in: .whitespacesAndNewlines)

        if isConfidentMatch {
            MediaManager.shared.updateTrackInfo(
                for: item,
                title: decidedTitle,
                artist: cleanFinalArtist,
                album: cleanFinalAlbum,
                coverImage: downloadedArtwork,
                markArtistVerified: true,
                genre: decidedGenre,
                autoIdentifiedSource: "Full-Song Audio Match"
            )
        }

        let refreshedItem = MediaManager.shared.items.first(where: { $0.relativePath == item.relativePath }) ?? item

        // Finalize Lyrics (official synced lyrics if matched & overlapping what AI heard, otherwise AI whole-song synced lyrics)
        let targetKey = SyncedLyricsService.shared.cacheKey(for: refreshedItem)
        var finalResolvedLyrics: ResolvedTrackLyrics?

        if isConfidentMatch {
            let langCtx = SongAudioListener.detectLanguageContext(
                title: decidedTitle,
                artist: cleanFinalArtist.isEmpty ? nil : cleanFinalArtist
            )
            let isNonEnglishTrack = langCtx.isNonEnglish || {
                guard let lang = summary.detectedLanguage?.lowercased(), !lang.isEmpty else { return false }
                return !lang.hasPrefix("en")
            }()
            let englishASROnForeignTrack = isNonEnglishTrack
                && (summary.detectedLanguage?.lowercased().hasPrefix("en") ?? false)

            let metadataChanged = ArtistDatabase.normalizeLookupKey(decidedTitle) != ArtistDatabase.normalizeLookupKey(initialTitle)
                || ArtistDatabase.normalizeLookupKey(cleanFinalArtist) != ArtistDatabase.normalizeLookupKey(initialArtist)

            var verified: (lyrics: ResolvedTrackLyrics, confirmedByAudio: Bool)?
            if !prefetchedCandidates.isEmpty {
                verified = await SyncedLyricsService.shared.selectVerifiedCandidateOffMain(
                    from: prefetchedCandidates,
                    targetTitle: decidedTitle,
                    targetArtist: cleanFinalArtist,
                    targetDuration: totalSec,
                    heard: heardWordsForAlign.isEmpty ? nil : heardWordsForAlign,
                    isNonEnglish: isNonEnglishTrack,
                    englishASROnForeignTrack: englishASROnForeignTrack
                )
            }
            if verified == nil && metadataChanged {
                verified = await SyncedLyricsService.shared.fetchVerifiedLyricsCandidate(
                    item: refreshedItem,
                    title: decidedTitle,
                    artist: cleanFinalArtist,
                    duration: totalSec,
                    heard: heardWordsForAlign.isEmpty ? nil : heardWordsForAlign,
                    isNonEnglish: isNonEnglishTrack,
                    englishASROnForeignTrack: englishASROnForeignTrack
                )
            }

            if let verified {
                finalResolvedLyrics = await SongAudioListener.autoAlign(
                    lyrics: verified.lyrics,
                    heard: heardWordsForAlign.isEmpty ? nil : heardWordsForAlign,
                    fileURL: refreshedItem.fileURL
                )
            } else if !aiGeneratedLines.isEmpty {
                finalResolvedLyrics = ResolvedTrackLyrics(
                    cacheKey: targetKey,
                    trackTitle: decidedTitle,
                    artistName: cleanFinalArtist,
                    isTimeSynced: true,
                    sourceLabel: "Full-Song Lyrics",
                    attributionText: "Listened to full song • Auto-Matched",
                    syncedOffsetSeconds: 0,
                    lines: aiGeneratedLines
                )
            }
        }

        if finalResolvedLyrics == nil && !aiGeneratedLines.isEmpty {
            finalResolvedLyrics = ResolvedTrackLyrics(
                cacheKey: targetKey,
                trackTitle: decidedTitle,
                artistName: cleanFinalArtist.isEmpty ? "Unknown Artist" : cleanFinalArtist,
                isTimeSynced: true,
                sourceLabel: "Full-Song Lyrics",
                attributionText: isConfidentMatch
                    ? "Listened to full song • Auto-Matched"
                    : "Generated automatically from full song audio",
                syncedOffsetSeconds: 0,
                lines: aiGeneratedLines
            )
        }

        if var finalResolvedLyrics {
            finalResolvedLyrics.heardByModel = summary.listenedBy == .model
            SyncedLyricsService.shared.installLyrics(finalResolvedLyrics, for: refreshedItem)
        } else if MediaManager.shared.currentItem?.relativePath == refreshedItem.relativePath {
            SyncedLyricsService.shared.lastError = "Analyzing Lyrics"
        }

        let excerpt = fullTranscript.isEmpty
            ? nil
            : String(fullTranscript.split(separator: " ").prefix(16).joined(separator: " "))

        let record = WholeSongAIResult(
            relativePath: item.relativePath,
            completedFullListen: true,
            identifiedTitle: decidedTitle,
            identifiedAlbum: cleanFinalAlbum,
            identifiedArtist: cleanFinalArtist.isEmpty ? nil : cleanFinalArtist,
            identifiedGenre: decidedGenre,
            confidenceScore: confidenceScore,
            heardWordCount: allWords.count,
            heardExcerpt: excerpt,
            generatedLyricsAvailable: finalResolvedLyrics != nil,
            analyzedAt: .now
        )
        resultsByPath[item.relativePath] = record
        scheduleSave()

        guard !Task.isCancelled, activeRunID == runID else { return }
        progressFraction = 1.0
        if isConfidentMatch {
            let albumSuffix = (cleanFinalAlbum?.isEmpty == false) ? " • \(cleanFinalAlbum!)" : ""
            MediaManager.shared.statusMessage = "Matched: \(decidedTitle) — \(cleanFinalArtist)\(albumSuffix)"
        } else if finalResolvedLyrics != nil {
            MediaManager.shared.statusMessage = "Finished listening and created lyrics"
        }
        statusMessage = nil
    }

    // MARK: - Chunk Export & Speech Recognition

    nonisolated private static func requestSpeechPermission() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current != .notDetermined {
            return current
        }
        return await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
    }

    // MARK: - Whole-Song Lyric Assembly & Clue Extraction

    nonisolated private static func buildSyncedLyricLines(
        from rawWords: [TimedHeardWord],
        totalDuration: Double
    ) -> [SyncedLyricLine] {
        let sortedWords = rawWords
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.startTime < $1.startTime }

        guard !sortedWords.isEmpty else { return [] }

        var lineGroups: [[TimedHeardWord]] = []
        var currentGroup: [TimedHeardWord] = []

        for word in sortedWords {
            if let prev = currentGroup.last {
                let gap = word.startTime - prev.endTime
                let prevEndsSentence = prev.text.hasSuffix(".") || prev.text.hasSuffix("!") || prev.text.hasSuffix("?")
                let prevEndsClause = prev.text.hasSuffix(",") || prev.text.hasSuffix(";")
                let shouldBreak = gap >= 0.72
                    || prevEndsSentence
                    || (prevEndsClause && currentGroup.count >= 4)
                    || currentGroup.count >= 9

                if shouldBreak {
                    lineGroups.append(currentGroup)
                    currentGroup = [word]
                } else {
                    currentGroup.append(word)
                }
            } else {
                currentGroup.append(word)
            }
        }
        if !currentGroup.isEmpty {
            lineGroups.append(currentGroup)
        }

        var lines: [SyncedLyricLine] = []
        if let firstWord = lineGroups.first?.first, firstWord.startTime > 5.5 {
            lines.append(
                SyncedLyricLine(
                    startTime: 0.4,
                    endTime: max(1.0, firstWord.startTime - 0.35),
                    text: "",
                    words: [],
                    isInstrumentalBreak: true
                )
            )
        }

        for (idx, group) in lineGroups.enumerated() {
            guard let first = group.first, let last = group.last else { continue }
            let nextGroupStart: Double = {
                if idx + 1 < lineGroups.count, let nextFirst = lineGroups[idx + 1].first {
                    return nextFirst.startTime
                }
                return min(totalDuration, last.endTime + 2.5)
            }()

            let lineText = group.map(\.text).joined(separator: " ")
            let lineEnd = min(max(last.endTime, first.startTime + 0.5), max(last.endTime, nextGroupStart - 0.1))
            let wordTimings = group.map { w in
                LyricWordTiming(text: w.text, startTime: w.startTime, endTime: max(w.startTime + 0.06, w.endTime))
            }

            lines.append(
                SyncedLyricLine(
                    startTime: first.startTime,
                    endTime: lineEnd,
                    text: lineText,
                    words: wordTimings,
                    isInstrumentalBreak: false
                )
            )

            let gapToNext = nextGroupStart - lineEnd
            if idx + 1 < lineGroups.count && gapToNext >= 7.0 {
                lines.append(
                    SyncedLyricLine(
                        startTime: lineEnd + 0.35,
                        endTime: max(lineEnd + 1.0, nextGroupStart - 0.35),
                        text: "",
                        words: [],
                        isInstrumentalBreak: true
                    )
                )
            }
        }

        return lines
    }

    nonisolated private static func extractRepresentativeClues(
        fromTranscript transcript: String,
        lines: [SyncedLyricLine]
    ) -> [String] {
        var clues: [String] = []
        var seen = Set<String>()

        func appendClue(_ candidate: String) {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            let words = trimmed.split(whereSeparator: { $0.isWhitespace })
            guard words.count >= 4 else { return }
            let clipped = words.prefix(12).map(String.init).joined(separator: " ")
            let key = clipped.lowercased()
            if seen.insert(key).inserted {
                clues.append(clipped)
            }
        }

        // 1. Most repeated 4-word phrase across the whole song (almost always the chorus hook)
        let normTokens = transcript
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9'\\s]", with: " ", options: .regularExpression)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        if normTokens.count >= 8 {
            var ngramCounts: [String: Int] = [:]
            for i in 0...(normTokens.count - 4) {
                let gram = normTokens[i..<(i + 4)].joined(separator: " ")
                ngramCounts[gram, default: 0] += 1
            }
            if let topHook = ngramCounts.max(by: { $0.value < $1.value }), topHook.value >= 2 {
                appendClue(topHook.key)
            }
        }

        // 2. Evenly spaced vocal lines from verse, chorus, and bridge/outro
        let vocalLines = lines.filter { !$0.isInstrumentalBreak && $0.text.split(separator: " ").count >= 4 }
        if !vocalLines.isEmpty {
            let indices = [
                vocalLines.count / 5,
                vocalLines.count / 2,
                (vocalLines.count * 4) / 5
            ]
            for idx in indices where vocalLines.indices.contains(idx) {
                appendClue(vocalLines[idx].text)
            }
        }

        if clues.isEmpty && !transcript.isEmpty {
            appendClue(transcript)
        }

        return Array(clues.prefix(4))
    }

    // MARK: - Persistence

    private func loadFromDisk() {
        let url = Self.stateFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            mayOverwriteDisk = true
            return
        }
        do {
            let data = try Data(contentsOf: url)
            if let decoded = try? JSONDecoder().decode([String: WholeSongAIResult].self, from: data) {
                resultsByPath = decoded
                mayOverwriteDisk = true
            } else {
                mayOverwriteDisk = data.isEmpty
            }
        } catch {
            mayOverwriteDisk = false
            observeProtectedDataAvailabilityIfNeeded()
        }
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
            if !self.mayOverwriteDisk {
                self.reloadFromDisk()
            }
        }
    }

    /// Used after a backup was restored.
    func reloadFromDisk() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        loadFromDisk()
    }

    private func scheduleSave() {
        guard mayOverwriteDisk else { return }
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self, self.mayOverwriteDisk else { return }
            let snapshot = self.resultsByPath
            let url = Self.stateFileURL
            self.diskQueue.async {
                if let data = try? JSONEncoder().encode(snapshot) {
                    try? data.write(to: url, options: [.atomic])
                }
            }
        }
    }
}
