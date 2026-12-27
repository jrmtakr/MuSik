import AVFoundation
import Foundation
import Observation
@preconcurrency import Speech
import UIKit

// MARK: - Public model

/// A confident answer to "what song is this?".
struct IdentifiedSong: Sendable, Hashable {
    var title: String
    var artist: String
    var album: String?
    var genre: String?
    var isrc: String?
    var artworkURL: URL?
    var durationSeconds: Double?
    /// Which sources agreed, e.g. "Spotify playlist + iTunes". Shown in the UI.
    var source: String
}

enum SongRecognitionOutcome: Sendable {
    case match(IdentifiedSong)
    case noMatch
    /// The engine can't run at all right now (so stop trying it for a while).
    case unavailable(String)
}

/// Anything that can listen to an audio file and say which song it is.
///
/// No engine is registered by default — the metadata pipeline below needs no audio recognition and
/// no Apple service. An audio fingerprint engine (our own, or AcoustID/Chromaprint) can be added
/// later by conforming to this protocol and appending it to `SongIdentificationService.shared.engines`;
/// it is only consulted when the metadata sources can't agree.
protocol SongRecognitionEngine: Sendable {
    var name: String { get }
    func recognize(fileURL: URL, durationHint: Double?) async -> SongRecognitionOutcome
}

// MARK: - Service

/// Runs after each song is imported from a playlist link and fixes its title, artist, album and cover
/// art with no user input, so the lyrics lookup (which matches on title + artist + length) finds the
/// right lyrics.
///
/// How it decides, strongest evidence first — it only renames a song when two independent sources agree:
///   1. The playlist itself: Spotify / Apple Music list the exact title and artist.
///   2. YouTube's own "Music" box on the video (YouTube's Content ID recognition: song, artist, album).
///   3. Music catalogs: iTunes and MusicBrainz, with the song length required to match within a few
///      seconds so remixes, live, sped-up or cover versions aren't renamed to the original.
///   4. LRCLIB: an exact title + artist + length lyrics hit also counts as agreement.
///   5. Last resort: the existing `TrackVerificationService` scoring (cleaned YouTube title, iTunes,
///      LRCLIB, Genius, YouTube credits), accepted only for a high score and matching length.
@MainActor
@Observable
final class SongIdentificationService {
    static let shared = SongIdentificationService()

    nonisolated static let enabledDefaultsKey = "musicplayer.import.autoIdentify"

    var isEnabled: Bool {
        (UserDefaults.standard.object(forKey: Self.enabledDefaultsKey) as? Bool) ?? true
    }

    private(set) var pendingCount = 0 {
        didSet {
            BackgroundWorkCoordinator.shared.refreshBackgroundState()
        }
    }
    private(set) var identifiedThisSession = 0
    private(set) var activePath: String? {
        didSet {
            BackgroundWorkCoordinator.shared.refreshBackgroundState()
        }
    }
    var hasPendingWork: Bool { activePath != nil || !queue.isEmpty || pendingCount > 0 }
    var hasBackgroundRunnableWork: Bool {
        if isPausedForHeat { return false }
        if activePath != nil { return true }
        guard !queue.isEmpty else { return false }
        if Self.isAppBackgrounded && queue.allSatisfy(\.isVocalDeferredPass) {
            return false
        }
        return true
    }
    private(set) var isWaitingForImports = false
    private(set) var lastStatus: String?
    /// Per-track live analysis progress (`0.0 ... 1.0`) and step label for imported songs/videos.
    private(set) var progressByPath: [String: Double] = [:]
    private(set) var stepLabelByPath: [String: String] = [:]
    /// Incremented whenever any track finishes analysis so waiting views refresh track info and synced lyrics.
    private(set) var lastCompletedRelativePath: String?
    private(set) var completedRevision: Int = 0
    /// Set when an optional audio engine can't run; shown in Settings.
    private(set) var engineUnavailableReason: String?

    @ObservationIgnored var engines: [any SongRecognitionEngine] = [ShazamFingerprintEngine.shared]
    @ObservationIgnored private var disabledEngineNames = Set<String>()
    @ObservationIgnored private var queue: [Request] = []
    @ObservationIgnored private var queuedPaths = Set<String>()
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var importWaitSleepTask: Task<Void, Never>?
    @ObservationIgnored private var pendingFingerprintQueue: [(fileURL: URL, trackKey: String, song: IdentifiedSong)] = []
    @ObservationIgnored private var fingerprintDrainTask: Task<Void, Never>?
    @ObservationIgnored private var lastMusicBrainzRequestAt = Date.distantPast

    private final class ImportActivityBox: @unchecked Sendable {
        private let lock = NSLock()
        private var playlistImporting = false
        private var downloaderActive = false
        private var convertingActive = false

        func setPlaylistImporting(_ value: Bool) {
            lock.lock(); playlistImporting = value; lock.unlock()
        }

        func setDownloaderActive(_ value: Bool) {
            lock.lock(); downloaderActive = value; lock.unlock()
        }

        func setConvertingActive(_ value: Bool) {
            lock.lock(); convertingActive = value; lock.unlock()
        }

        var isAnyImportActive: Bool {
            lock.lock()
            let result = playlistImporting || downloaderActive || convertingActive
            lock.unlock()
            return result
        }
    }

    nonisolated private static let importActivityBox = ImportActivityBox()

    nonisolated static func setPlaylistImporting(_ active: Bool) {
        importActivityBox.setPlaylistImporting(active)
    }

    nonisolated static func setDownloaderActive(_ active: Bool) {
        importActivityBox.setDownloaderActive(active)
    }

    nonisolated static func setConvertingActive(_ active: Bool) {
        importActivityBox.setConvertingActive(active)
    }

    nonisolated static func hasActiveImports(
        playlistImporting: Bool,
        downloaderActive: Bool,
        convertingActive: Bool
    ) -> Bool {
        playlistImporting || downloaderActive || convertingActive
    }

    nonisolated static func isImportInProgress() -> Bool {
        importActivityBox.isAnyImportActive
    }

    func notifyImportStateChanged() {
        guard !Self.isImportInProgress() else { return }
        importWaitSleepTask?.cancel()
        importWaitSleepTask = nil
        if !queue.isEmpty {
            startWorkerIfNeeded()
        }
        SyncedLyricsService.shared.resumeDeferredAnalysisIfNeeded()
        if let current = MediaManager.shared.currentItem {
            WholeSongAIService.shared.resumeDeferredIfPlaying(current)
        }
    }

    nonisolated static func waitUntilImportsFinish() async {
        while !Task.isCancelled && isImportInProgress() {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
    }

    private final class SyncStateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var pendingPaths = Set<String>()
        private var stepLabels: [String: String] = [:]

        func setPending(_ path: String, pending: Bool) {
            lock.lock()
            if pending {
                pendingPaths.insert(path)
            } else {
                pendingPaths.remove(path)
                stepLabels.removeValue(forKey: path)
            }
            lock.unlock()
        }

        func setLabel(_ path: String, label: String) {
            lock.lock()
            stepLabels[path] = label
            lock.unlock()
        }

        func isPending(_ path: String) -> Bool {
            lock.lock()
            let result = pendingPaths.contains(path)
            lock.unlock()
            return result
        }

        func label(for path: String) -> String? {
            lock.lock()
            let val = stepLabels[path]
            lock.unlock()
            return val
        }

        func rekey(from oldPath: String, to newPath: String) {
            lock.lock()
            if pendingPaths.remove(oldPath) != nil {
                pendingPaths.insert(newPath)
            }
            if let oldLabel = stepLabels.removeValue(forKey: oldPath) {
                stepLabels[newPath] = oldLabel
            }
            lock.unlock()
        }
    }

    nonisolated private static let syncStateBox = SyncStateBox()

    nonisolated static func isIdentifyingSync(relativePath: String) -> Bool {
        syncStateBox.isPending(relativePath)
    }

    nonisolated static func stepLabelSync(forRelativePath path: String) -> String? {
        syncStateBox.label(for: path)
    }

    private struct Request {
        let relativePath: String
        let fileURL: URL
        let hintTitle: String
        let hintArtist: String
        let durationSeconds: Double?
        let sourceVideoID: String?
        let sourcePlatform: ExternalPlaylistPlatform?
        let jobID: UUID?
        var isVocalDeferredPass: Bool = false
    }

    private enum FullIdentificationResult {
        case finished(IdentifiedSong?, ranHeavyWork: Bool)
        case deferredForVocalRecognition
    }

    struct Candidate: Sendable {
        var title: String
        var artist: String
        var album: String?
        var genre: String?
        var isrc: String?
        var artworkURL: URL?
        var durationSeconds: Double?
        var sourceName: String
    }

    nonisolated private static let userAgent = "MuseJRM/1.0 (https://github.com/jrmtakr/music-player)"
    /// Max length difference (seconds) for two sources to count as the same recording.
    nonisolated private static let durationTolerance: Double = 4

    /// Sources backed by streaming playlist metadata or distributor-supplied YouTube Art Track blocks.
    nonisolated static func isAuthoritativeSource(_ source: String) -> Bool {
        let lower = source.lowercased()
        return lower.contains("spotify playlist")
            || lower.contains("apple music playlist")
            || lower.contains("youtube art track")
    }

    /// True when a Whisper-rejected match should be dropped rather than kept over the file's own metadata.
    nonisolated static func shouldDropMatchOnWhisperRejection(
        isTitleOnlyGuess: Bool,
        source: String,
        isNonEnglishTrack: Bool,
        englishASROnForeignTrack: Bool
    ) -> Bool {
        if englishASROnForeignTrack { return false }
        if isTitleOnlyGuess || source.localizedCaseInsensitiveContains("LRCLIB") { return true }
        return !isNonEnglishTrack && !isAuthoritativeSource(source)
    }

    /// Prefers embedded track artwork, then sibling folder cover art, then the YouTube video thumbnail, then a decoded video frame.
    private static func loadLocalOrYouTubeCover(fileURL: URL, ytThumbnailURL: URL?, allowVideoFrame: Bool = true) async -> UIImage? {
        if let embedded = await Task.detached(priority: .utility, operation: {
            FFmpegMediaService.extractEmbeddedArtwork(from: fileURL)
        }).value {
            return embedded
        }
        if let siblingCover = await Task.detached(priority: .utility, operation: {
            Self.loadSiblingFolderCover(for: fileURL)
        }).value {
            return siblingCover
        }
        if let ytThumb = ytThumbnailURL, let downloaded = await downloadImage(ytThumb) {
            return downloaded
        }
        guard allowVideoFrame else { return nil }
        return await Task.detached(priority: .utility) {
            FFmpegMediaService.extractArtworkOrFrame(from: fileURL, at: 2.0, maxDimension: 640)
        }.value
    }

    nonisolated private static func loadSiblingFolderCover(for fileURL: URL) -> UIImage? {
        let parentDir = fileURL.deletingLastPathComponent()
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: parentDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        let imageExts: Set<String> = ["jpg", "jpeg", "png", "webp"]
        let imageFiles = entries.filter { url in
            guard imageExts.contains(url.pathExtension.lowercased()) else { return false }
            let vals = try? url.resourceValues(forKeys: [.isRegularFileKey])
            return vals?.isRegularFile != false
        }
        guard !imageFiles.isEmpty else { return nil }

        let preferredStems = ["cover", "folder", "front", "artwork", "album"]
        for stem in preferredStems {
            if let match = imageFiles.first(where: { $0.deletingPathExtension().lastPathComponent.lowercased() == stem }),
               let image = UIImage(contentsOfFile: match.path) {
                return image
            }
        }
        if imageFiles.count == 1, let sole = imageFiles.first, let image = UIImage(contentsOfFile: sole.path) {
            return image
        }
        return nil
    }

    private init() {}

    // MARK: Queueing

    func enqueue(
        _ item: MediaItem,
        hintTitle: String,
        hintArtist: String,
        sourceVideoID: String?,
        sourcePlatform: ExternalPlaylistPlatform? = nil,
        jobID: UUID?
    ) {
        guard !item.isHLS else {
            MediaManager.shared.markAIAnalysisCompleted(relativePath: item.relativePath)
            completedRevision &+= 1
            return
        }
        // Never fight metadata the user confirmed or edited by hand.
        if let meta = MediaManager.shared.customMetadata(forRelativePath: item.relativePath),
           meta.isArtistVerified == true, meta.autoIdentifiedSource == nil {
            MediaManager.shared.markAIAnalysisCompleted(relativePath: item.relativePath)
            completedRevision &+= 1
            return
        }
        guard FileManager.default.fileExists(atPath: item.fileURL.path) else {
            MediaManager.shared.markAIAnalysisCompleted(relativePath: item.relativePath)
            completedRevision &+= 1
            return
        }

        // If still waiting in the queue, merge any richer hints (e.g. sourceVideoID/title applied right after import).
        if let qIdx = queue.firstIndex(where: { $0.relativePath == item.relativePath }) {
            let prev = queue[qIdx]
            queue[qIdx] = Request(
                relativePath: item.relativePath,
                fileURL: item.fileURL,
                hintTitle: (!hintTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && hintTitle != item.fileName) ? hintTitle : prev.hintTitle,
                hintArtist: !hintArtist.isEmpty ? hintArtist : prev.hintArtist,
                durationSeconds: item.durationSeconds ?? prev.durationSeconds,
                sourceVideoID: sourceVideoID ?? prev.sourceVideoID,
                sourcePlatform: sourcePlatform ?? prev.sourcePlatform,
                jobID: jobID ?? prev.jobID
            )
            return
        }

        guard !queuedPaths.contains(item.relativePath) else { return }
        queuedPaths.insert(item.relativePath)
        let queuedLabel = "Queued for full-song matching..."
        if !Self.isImportInProgress() {
            progressByPath[item.relativePath] = 0.02
            stepLabelByPath[item.relativePath] = queuedLabel
        }
        Self.syncStateBox.setPending(item.relativePath, pending: true)
        Self.syncStateBox.setLabel(item.relativePath, label: queuedLabel)
        queue.append(Request(
            relativePath: item.relativePath,
            fileURL: item.fileURL,
            hintTitle: hintTitle,
            hintArtist: hintArtist,
            durationSeconds: item.durationSeconds,
            sourceVideoID: sourceVideoID,
            sourcePlatform: sourcePlatform,
            jobID: jobID
        ))
        pendingCount = queue.count
        startWorkerIfNeeded()
    }

    private func updateTrackStep(path: String, progress: Double? = nil, label: String? = nil) {
        if let progress {
            progressByPath[path] = progress
        }
        if let label {
            stepLabelByPath[path] = label
            Self.syncStateBox.setLabel(path, label: label)
        }
    }

    nonisolated static func shouldAllowHeavyVocalML(isImporting: Bool, isBackgrounded: Bool) -> Bool {
        !isImporting && !isBackgrounded
    }

    private static var isAppBackgrounded: Bool {
        UIApplication.shared.applicationState == .background
    }

    private func startWorkerIfNeeded() {
        guard worker == nil else { return }
        // Background matching runs below playback priority so importing videos & playing come first.
        worker = Task(priority: .utility) { [weak self] in
            while true {
                guard let self else { return }
                await PlaybackStartGate.waitForPlaybackToStart()
                guard !self.queue.isEmpty else {
                    self.isWaitingForImports = false
                    self.worker = nil
                    self.pendingCount = 0
                    self.drainPendingFingerprintsIfIdle()
                    return
                }
                // While a playlist import is actively downloading, pause ALL non-playing track
                // identification (metadata + vocal) so imports never compete with scrolling, taps,
                // or playback on @MainActor or the network. If the user taps a song to play it,
                // movePlayingSongToFront() lets that single playing song proceed immediately.
                self.movePlayingSongToFront()
                if Self.isImportInProgress() && !self.playingSongIsNext {
                    self.isWaitingForImports = true
                    await ForcedAligner.shared.releaseModelKeepingReadyStatus()
                    await WhisperTranscriptionEngine.shared.releaseModelIfIdleKeepingStatus()
                    while Self.isImportInProgress() && !self.queue.isEmpty {
                        if Task.isCancelled { return }
                        self.movePlayingSongToFront()
                        if self.playingSongIsNext { break }
                        let sleepTask = Task<Void, Never> {
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                        }
                        self.importWaitSleepTask = sleepTask
                        await sleepTask.value
                        self.importWaitSleepTask = nil
                    }
                    self.isWaitingForImports = false
                    guard !self.queue.isEmpty else {
                        self.worker = nil
                        self.pendingCount = 0
                        return
                    }
                }
                self.movePlayingSongToFront()
                if !self.playingSongIsNext,
                   let firstMetaIdx = self.queue.firstIndex(where: { !$0.isVocalDeferredPass }), firstMetaIdx > 0 {
                    let metaReq = self.queue.remove(at: firstMetaIdx)
                    self.queue.insert(metaReq, at: 0)
                }
                guard !self.queue.isEmpty else { continue }
                let nextNeedsVocal = self.queue[0].isVocalDeferredPass || !self.queue.dropFirst().contains(where: { !$0.isVocalDeferredPass })
                if self.queue[0].isVocalDeferredPass && Self.isAppBackgrounded {
                    // Defer heavy vocal ML passes until the user opens the app in the foreground so
                    // background Siri / Discover playback never hits iOS Jetsam memory limits.
                    await ForcedAligner.shared.releaseModelKeepingReadyStatus()
                    await WhisperTranscriptionEngine.shared.releaseModelIfIdleKeepingStatus()
                    if self.queue.allSatisfy(\.isVocalDeferredPass) {
                        self.worker = nil
                        BackgroundWorkCoordinator.shared.refreshBackgroundState()
                        return
                    }
                    let sleepTask = Task<Void, Never> {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                    }
                    self.importWaitSleepTask = sleepTask
                    await sleepTask.value
                    self.importWaitSleepTask = nil
                    continue
                }
                if nextNeedsVocal && self.queue[0].relativePath != MediaManager.shared.currentItem?.relativePath {
                    if Self.isImportInProgress() {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        continue
                    }
                    await self.waitUntilBackgroundWorkIsAllowed()
                }
                guard !self.queue.isEmpty else { continue }
                let request = self.queue.removeFirst()
                let isPlayingNow = (request.relativePath == MediaManager.shared.currentItem?.relativePath)
                let hasRemainingMetadataPasses = self.queue.contains { !$0.isVocalDeferredPass }
                let allowVocal = (isPlayingNow || request.isVocalDeferredPass || !hasRemainingMetadataPasses)
                    && Self.shouldAllowHeavyVocalML(isImporting: Self.isImportInProgress(), isBackgrounded: Self.isAppBackgrounded)
                self.pendingCount = self.queue.count
                self.activePath = request.relativePath
                Self.syncStateBox.setPending(request.relativePath, pending: true)
                let outcome = await self.process(request, allowVocalRecognition: allowVocal)
                let ranHeavyWork: Bool
                switch outcome {
                case .deferredForVocalRecognition:
                    self.activePath = nil
                    var deferredReq = request
                    deferredReq.isVocalDeferredPass = true
                    self.queue.append(deferredReq)
                    self.pendingCount = self.queue.count
                    self.updateTrackStep(
                        path: request.relativePath,
                        progress: 0.25,
                        label: "Track info verified — queued for vocal sync..."
                    )
                    continue
                case .finished(_, let heavy):
                    ranHeavyWork = heavy
                }
                self.progressByPath.removeValue(forKey: request.relativePath)
                self.stepLabelByPath.removeValue(forKey: request.relativePath)
                Self.syncStateBox.setPending(request.relativePath, pending: false)
                self.activePath = nil
                self.queuedPaths.remove(request.relativePath)
                self.lastCompletedRelativePath = request.relativePath
                self.completedRevision &+= 1
                if ranHeavyWork && request.relativePath != MediaManager.shared.currentItem?.relativePath {
                    await self.restBetweenBackgroundSongs()
                }
            }
        }
    }

    /// How long the Neural Engine rests after analyzing a library song that isn't playing.
    nonisolated static let backgroundRestSeconds = 20

    /// Library songs that aren't playing are analyzed only on a cool phone (thermal state nominal) outside Low
    /// Power Mode, to keep the phone cool. The song that's playing never waits (it's moved to the front).
    /// On the charger a slightly warm phone ("fair") may also work: the heat lands on the nightstand, not in your
    /// hand, and songs are timed before you play them.
    nonisolated static func backgroundWorkAllowed(thermal: ProcessInfo.ThermalState, lowPower: Bool, charging: Bool = false) -> Bool {
        guard !lowPower else { return false }
        return thermal == .nominal || (charging && thermal == .fair)
    }

    private static var isCharging: Bool {
        let device = UIDevice.current
        if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        return device.batteryState == .charging || device.batteryState == .full
    }

    /// True while library analysis waits for the phone to cool down (or Low Power Mode to end).
    private(set) var isPausedForHeat = false {
        didSet {
            if isPausedForHeat != oldValue {
                BackgroundWorkCoordinator.shared.refreshBackgroundState()
            }
        }
    }

    /// True when the next song waiting is the one playing, which goes ahead right away.
    private var playingSongIsNext: Bool {
        guard let next = queue.first else { return false }
        return next.relativePath == MediaManager.shared.currentItem?.relativePath
    }

    /// The song that's playing goes to the front of the queue (a song tapped in Discover was left behind the
    /// library songs waiting for a cool phone, so its analysis never progressed).
    private func movePlayingSongToFront() {
        guard let playing = MediaManager.shared.currentItem?.relativePath,
              let idx = queue.firstIndex(where: { $0.relativePath == playing }), idx > 0 else { return }
        let playingRequest = queue.remove(at: idx)
        queue.insert(playingRequest, at: 0)
    }

    private func waitUntilBackgroundWorkIsAllowed() async {
        // Without lyric timing the work left is light (song details), so it doesn't wait for a cool phone.
        guard AppSettings.isLyricAnalysisEnabled else {
            isPausedForHeat = false
            return
        }
        var logged = false
        movePlayingSongToFront()
        while !playingSongIsNext,
              !Self.backgroundWorkAllowed(thermal: ProcessInfo.processInfo.thermalState,
                                          lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                          charging: Self.isCharging) {
            if !logged {
                DebugLogBuffer.shared.append("MJRM library analysis paused: phone hot or Low Power Mode")
                logged = true
                isPausedForHeat = true
            }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            movePlayingSongToFront()
        }
        isPausedForHeat = false
        if logged { DebugLogBuffer.shared.append("MJRM library analysis resumed") }
    }

    private func restBetweenBackgroundSongs() async {
        for _ in 0..<Self.backgroundRestSeconds where !playingSongIsNext {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    func isIdentifying(_ item: MediaItem) -> Bool {
        activePath == item.relativePath || queuedPaths.contains(item.relativePath)
    }

    func isBlockedPendingAI(_ item: MediaItem) -> Bool {
        guard !item.relativePath.hasPrefix("__remote__/"), !item.isHLS else { return false }
        if isIdentifying(item) { return true }
        return MediaManager.shared.customMetadata(forRelativePath: item.relativePath)?.aiAnalysisCompleted == false
    }

    func analysisProgress(for item: MediaItem) -> Double? {
        progressByPath[item.relativePath]
    }

    func analysisStatusText(for item: MediaItem) -> String? {
        if (isWaitingForImports || Self.isImportInProgress()) && isBlockedPendingAI(item) {
            return "Waiting for imports to finish..."
        }
        if let step = stepLabelByPath[item.relativePath], !step.isEmpty {
            return step
        }
        if isBlockedPendingAI(item) {
            return isPausedForHeat ? "Waiting for the phone to cool down..." : "Queued for full-song matching..."
        }
        return nil
    }

    /// Moves a queued track to the front of the queue so a user-tapped song finishes analysis first.
    func prioritize(_ item: MediaItem) {
        if let idx = queue.firstIndex(where: { $0.relativePath == item.relativePath }), idx > 0 {
            let target = queue.remove(at: idx)
            queue.insert(target, at: 0)
            updateTrackStep(path: item.relativePath, label: "Prioritized for full-song matching...")
            // Wake any sleeping wait loop immediately so the playing song starts right away.
            importWaitSleepTask?.cancel()
            importWaitSleepTask = nil
        } else if activePath != item.relativePath && !queuedPaths.contains(item.relativePath)
                    && MediaManager.shared.customMetadata(forRelativePath: item.relativePath)?.aiAnalysisCompleted == false {
            enqueue(
                item,
                hintTitle: item.displayTitle,
                hintArtist: item.artist ?? "",
                sourceVideoID: MediaManager.shared.customMetadata(forRelativePath: item.relativePath)?.sourceVideoID,
                sourcePlatform: nil,
                jobID: nil
            )
            importWaitSleepTask?.cancel()
            importWaitSleepTask = nil
        }
    }

    private func enqueueDeferredFingerprint(fileURL: URL, trackKey: String, song: IdentifiedSong) {
        pendingFingerprintQueue.removeAll { $0.trackKey == trackKey }
        pendingFingerprintQueue.append((fileURL, trackKey, song))
        if pendingFingerprintQueue.count > 40 {
            pendingFingerprintQueue.removeFirst(pendingFingerprintQueue.count - 40)
        }
        drainPendingFingerprintsIfIdle()
    }

    private func drainPendingFingerprintsIfIdle() {
        guard activePath == nil, queue.isEmpty, !pendingFingerprintQueue.isEmpty, fingerprintDrainTask == nil else { return }
        fingerprintDrainTask = Task(priority: .background) { [weak self] in
            while let self, !Task.isCancelled, self.activePath == nil, self.queue.isEmpty,
                  !self.pendingFingerprintQueue.isEmpty {
                let next = self.pendingFingerprintQueue.removeFirst()
                await ShazamFingerprintEngine.shared.indexConfirmedTrack(
                    fileURL: next.fileURL,
                    trackKey: next.trackKey,
                    song: next.song
                )
            }
            self?.fingerprintDrainTask = nil
        }
    }

    func resumePendingIfNeeded() {
        guard isEnabled else { return }
        for item in MediaManager.shared.items where !item.isHLS && !item.relativePath.hasPrefix("__remote__/") {
            guard MediaManager.shared.customMetadata(forRelativePath: item.relativePath)?.aiAnalysisCompleted == false else {
                continue
            }
            if activePath != item.relativePath && !queuedPaths.contains(item.relativePath) {
                enqueue(
                    item,
                    hintTitle: item.displayTitle,
                    hintArtist: item.artist ?? "",
                    sourceVideoID: MediaManager.shared.customMetadata(forRelativePath: item.relativePath)?.sourceVideoID,
                    sourcePlatform: nil,
                    jobID: nil
                )
            }
        }
        startWorkerIfNeeded()
    }

    func rekeyPath(from oldPath: String, to newPath: String) {
        Self.syncStateBox.rekey(from: oldPath, to: newPath)
        if let prog = progressByPath.removeValue(forKey: oldPath) {
            progressByPath[newPath] = prog
        }
        if let label = stepLabelByPath.removeValue(forKey: oldPath) {
            stepLabelByPath[newPath] = label
        }
        if activePath == oldPath {
            activePath = newPath
        }
        if queuedPaths.remove(oldPath) != nil {
            queuedPaths.insert(newPath)
        }
        if let newURL = MediaManager.shared.items.first(where: { $0.relativePath == newPath })?.fileURL {
            queue = queue.map { req in
                guard req.relativePath == oldPath else { return req }
                return Request(
                    relativePath: newPath,
                    fileURL: newURL,
                    hintTitle: req.hintTitle,
                    hintArtist: req.hintArtist,
                    durationSeconds: req.durationSeconds,
                    sourceVideoID: req.sourceVideoID,
                    sourcePlatform: req.sourcePlatform,
                    jobID: req.jobID
                )
            }
        }
    }

    /// Runs whole-song Shazam AI + vocal lyric identification immediately on demand for an item.
    @discardableResult
    func identifyNow(_ item: MediaItem) async -> IdentifiedSong? {
        guard !item.isHLS, FileManager.default.fileExists(atPath: item.fileURL.path) else { return nil }
        activePath = item.relativePath
        defer { if activePath == item.relativePath { activePath = nil } }

        let req = Request(
            relativePath: item.relativePath,
            fileURL: item.fileURL,
            hintTitle: item.displayTitle,
            hintArtist: item.artist ?? "",
            durationSeconds: item.durationSeconds,
            sourceVideoID: MediaManager.shared.customMetadata(forRelativePath: item.relativePath)?.sourceVideoID,
            sourcePlatform: nil,
            jobID: nil
        )
        switch await runFullIdentification(req, allowOverwriteVerified: true, allowVocalRecognition: true) {
        case .finished(let song, _): return song
        case .deferredForVocalRecognition: return nil
        }
    }

    // MARK: Processing

    private func process(_ request: Request, allowVocalRecognition: Bool) async -> FullIdentificationResult {
        await runFullIdentification(request, allowOverwriteVerified: false, allowVocalRecognition: allowVocalRecognition)
    }

    @discardableResult
    private func runFullIdentification(
        _ request: Request,
        allowOverwriteVerified: Bool,
        allowVocalRecognition: Bool = true
    ) async -> FullIdentificationResult {
        var shouldMarkCompleted = true
        defer {
            if shouldMarkCompleted {
                MediaManager.shared.markAIAnalysisCompleted(relativePath: request.relativePath)
            }
        }
        guard FileManager.default.fileExists(atPath: request.fileURL.path) else {
            return .finished(nil, ranHeavyWork: false)
        }
        let initialCustomMeta = MediaManager.shared.customMetadata(forRelativePath: request.relativePath)
        let initialUserEditedAt = initialCustomMeta?.userEditedAt
        // If this file was downloaded from a verified catalog (Lookup / Spotify / Apple Music) and the user
        // did NOT explicitly trigger manual Identify Song, never rename it — keep its verified metadata intact.
        if !allowOverwriteVerified, initialCustomMeta?.metadataVerifiedByCatalog == true {
            progressByPath[request.relativePath] = 1.0
            return .finished(nil, ranHeavyWork: false)
        }
        updateTrackStep(path: request.relativePath, progress: 0.08, label: "Reading track tags & metadata...")
        lastStatus = "Analyzing \"\(request.hintTitle)\"..."

        let knownDuration = (request.durationSeconds?.isFinite == true && (request.durationSeconds ?? 0) > 0)
            ? request.durationSeconds
            : nil
        async let fileProbeTask = Self.probeFileMetadataAndDuration(from: request.fileURL, knownDuration: knownDuration)
        async let ytInfoTask: (cards: [Candidate], languageCode: String?, thumbnailURL: URL?) = (request.sourceVideoID?.isEmpty == false)
            ? Self.fetchYouTubeVideoMetadata(videoID: request.sourceVideoID!)
            : ([], nil, nil)
        let (fileProbe, ytInfo) = await (fileProbeTask, ytInfoTask)
        let embedded = (title: fileProbe.title, artist: fileProbe.artist, album: fileProbe.album)
        let effectiveDuration = fileProbe.durationSeconds
        let ytCards = ytInfo.cards
        let ytLangCode = ytInfo.languageCode
        let ytThumbnailURL = ytInfo.thumbnailURL
        let isLocalFileImport = (request.sourceVideoID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && request.sourcePlatform == nil
        let seedTitle = (embedded.title?.isEmpty == false ? embedded.title! : request.hintTitle)
        let seedArtist = (embedded.artist?.isEmpty == false ? embedded.artist! : request.hintArtist)

        if let earlyComp = ArtistDatabase.detectCompilation(
            rawTitle: seedTitle,
            rawArtistTag: seedArtist.isEmpty ? nil : seedArtist,
            fileName: request.fileURL.lastPathComponent,
            embeddedAlbum: embedded.album,
            durationSeconds: effectiveDuration,
            youtubeSongs: ytCards.map { ($0.title, $0.artist, $0.genre) },
            allowLongDurationFallback: false
        ) {
            return .finished(await finalizeCompilation(
                earlyComp,
                ytCards: ytCards,
                request: request,
                allowOverwriteVerified: allowOverwriteVerified
            ), ranHeavyWork: false)
        }

        let ignoredChannels = ListeningWrappedService.shared.ignoredChannels
        let bareFileTitle = request.fileURL.deletingPathExtension().lastPathComponent
        let fileHintParsed = ArtistDatabase.parseTrackHints(
            rawTitle: bareFileTitle,
            rawArtistTag: nil,
            fileName: request.fileURL.lastPathComponent,
            ignoredChannels: ignoredChannels,
            trustArtistTag: isLocalFileImport
        )
        let fileParsed = ArtistDatabase.parseTrackHints(
            rawTitle: seedTitle,
            rawArtistTag: seedArtist.isEmpty ? nil : seedArtist,
            fileName: request.fileURL.lastPathComponent,
            ignoredChannels: ignoredChannels,
            trustArtistTag: isLocalFileImport
        )
        let hasRealEmbeddedTitle: Bool = {
            guard isLocalFileImport,
                  let eTitle = embedded.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !eTitle.isEmpty,
                  !Self.isGenericTitleHint(eTitle) else {
                return false
            }
            return true
        }()
        let hasRealEmbeddedArtist: Bool = {
            guard isLocalFileImport,
                  let eArtist = embedded.artist?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !eArtist.isEmpty,
                  !ArtistDatabase.isUnknownArtistPlaceholder(eArtist),
                  !ArtistDatabase.isJunkArtistString(eArtist),
                  !ArtistDatabase.isExactKnownChannel(eArtist, customIgnoredChannels: ignoredChannels) else {
                return false
            }
            return true
        }()
        let preferFileHint = !hasRealEmbeddedTitle && !fileHintParsed.songTitle.isEmpty && (
            fileParsed.songTitle.isEmpty ||
            Self.isGenericTitleHint(fileParsed.songTitle) ||
            (!hasRealEmbeddedArtist && fileParsed.artistHint == nil && fileHintParsed.artistHint != nil)
        )
        let effectiveParsed = preferFileHint ? fileHintParsed : fileParsed
        let folderCtx: (isUnreleasedFolder: Bool, artistHint: String?, albumHint: String?) = isLocalFileImport
            ? Self.folderContext(forRelativePath: request.relativePath)
            : (false, nil, nil)
        let bestSeedTitle: String
        let bestSeedArtist: String
        var localSmallLabels: [String] = []
        if isLocalFileImport {
            let localDetails = ArtistDatabase.sanitizeLocalFileTrackDetails(
                rawTitle: hasRealEmbeddedTitle ? (embedded.title ?? seedTitle) : (effectiveParsed.songTitle.isEmpty ? seedTitle : effectiveParsed.songTitle),
                rawArtistTag: hasRealEmbeddedArtist ? embedded.artist : (effectiveParsed.artistHint ?? (seedArtist.isEmpty ? nil : seedArtist)),
                fileName: request.fileURL.lastPathComponent,
                ignoredChannels: ignoredChannels
            )
            localSmallLabels = localDetails.smallLabels
            if localSmallLabels.isEmpty {
                let fileNameLabels = ArtistDatabase.sanitizeLocalFileTrackDetails(
                    rawTitle: bareFileTitle,
                    rawArtistTag: nil,
                    fileName: request.fileURL.lastPathComponent,
                    ignoredChannels: ignoredChannels
                ).smallLabels
                localSmallLabels = fileNameLabels
            }
            let strippedTitle = ArtistDatabase.stripSmallLabelsAndNoiseForSearch(localDetails.title)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            bestSeedTitle = strippedTitle.isEmpty ? localDetails.title : strippedTitle
            bestSeedArtist = (localDetails.artist?.isEmpty == false ? localDetails.artist! : nil) ?? folderCtx.artistHint ?? ""
        } else {
            let rawTitleForSeed = effectiveParsed.songTitle.isEmpty ? seedTitle : effectiveParsed.songTitle
            let strippedTitle = ArtistDatabase.stripSmallLabelsAndNoiseForSearch(rawTitleForSeed)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            bestSeedTitle = strippedTitle.isEmpty ? rawTitleForSeed : strippedTitle
            let rawSeedArtist: String? = effectiveParsed.artistHint ?? {
                guard !seedArtist.isEmpty,
                      !ArtistDatabase.isUnknownArtistPlaceholder(seedArtist),
                      !ArtistDatabase.looksLikeUploaderChannel(seedArtist, customIgnoredChannels: ignoredChannels) else {
                    return nil
                }
                return ArtistDatabase.canonicalizeYouTubeArtist(seedArtist)
            }()
            bestSeedArtist = rawSeedArtist ?? ""
        }
        let releaseTagsToPersist: [String]? = localSmallLabels.isEmpty ? nil : localSmallLabels
        let hasUnreleasedOrAlternate = isLocalFileImport && (
            folderCtx.isUnreleasedFolder || Self.hasUnreleasedOrAlternateMarker(
                smallLabels: localSmallLabels,
                rawTitles: [seedTitle, request.hintTitle, bareFileTitle]
            )
        )
        let fileAlbumOrProject = (embedded.album?.isEmpty == false ? embedded.album : nil)
            ?? effectiveParsed.albumHint
            ?? fileHintParsed.albumHint
            ?? folderCtx.albumHint

        SyncDiagnosticsService.shared.updateTrack(relativePath: request.relativePath, fileName: request.fileURL.lastPathComponent) { diag in
            diag.durationSeconds = effectiveDuration
            diag.hintTitle = request.hintTitle
            diag.hintArtist = request.hintArtist
            diag.sourceVideoID = request.sourceVideoID
            diag.sourcePlatform = request.sourcePlatform?.rawValue
            diag.parsedSong = bestSeedTitle
            diag.parsedArtist = bestSeedArtist
            diag.parsedAlbum = fileAlbumOrProject
            diag.ytCaptionLanguage = ytLangCode
            diag.ytCards = ytCards.prefix(6).map { "\($0.sourceName): \($0.title) — \($0.artist) (\($0.album ?? "nil"))" }
        }

        var song = await identify(
            fileURL: request.fileURL,
            hintTitle: bestSeedTitle,
            hintArtist: bestSeedArtist,
            durationSeconds: effectiveDuration,
            sourceVideoID: request.sourceVideoID,
            sourcePlatform: request.sourcePlatform,
            fileParsed: effectiveParsed,
            alternateFileParsed: fileHintParsed,
            prefetchedYTCards: ytCards
        )
        if let candidate = song,
           !acceptCandidateSong(
               candidate,
               seedTitle: bestSeedTitle,
               seedArtist: bestSeedArtist,
               relativePath: request.relativePath,
               bareFileTitle: bareFileTitle,
               isLocalFileImport: isLocalFileImport
           ) {
            song = nil
        }

        let titleHasInstrumentalHint = SongAudioListener.hasInstrumentalFilenameHint(bestSeedTitle)
            || SongAudioListener.hasInstrumentalFilenameHint(seedTitle)
            || SongAudioListener.hasInstrumentalFilenameHint(bareFileTitle)

        // Start extracting harmonic vocal curve (only when needed upfront), prefetching lyrics, and fetching cover art concurrently.
        let vocalFileURL = request.fileURL
        let shouldExtractVocalCurveUpfront = (song != nil || titleHasInstrumentalHint)
        async let vocalCurveTask: VocalEnvelope? = shouldExtractVocalCurveUpfront
            ? SongAudioListener.extractVocalCurve(for: vocalFileURL)
            : nil
        let prefetchSeedSong = song
        let prefetchItem = MediaManager.shared.items.first(where: { $0.relativePath == request.relativePath })
        async let prefetchedLyricsTask: [ResolvedTrackLyrics]? = prefetchLyricsIfReady(
            item: prefetchItem,
            candidate: prefetchSeedSong,
            fallbackDuration: effectiveDuration
        )

        let earlyTitleOnlyGuess = Self.isTitleOnlyGuess(seedArtist: bestSeedArtist, source: song?.source)
        var earlyApplied = false
        var earlyCoverApplied = false
        if var immediateSong = song, !earlyTitleOnlyGuess, !hasUnreleasedOrAlternate {
            if immediateSong.album?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                immediateSong.album = fileAlbumOrProject ?? "Single"
            } else {
                immediateSong.album = Self.normalizeReleaseLabel(immediateSong.album, fallbackWhenNoAlbum: fileAlbumOrProject ?? "Single")
            }
            updateTrackStep(path: request.relativePath, progress: 0.25, label: "Applying verified artist, album & cover...")
            let missingDiskCover = MediaManager.shared.customMetadata(forRelativePath: request.relativePath)?.coverFileName == nil
            var earlyCover: UIImage?
            if let artURL = immediateSong.artworkURL {
                earlyCover = await Self.downloadImage(artURL)
            }
            if earlyCover == nil && (MediaManager.shared.thumbnails[request.relativePath] == nil || missingDiskCover) {
                earlyCover = await Self.loadLocalOrYouTubeCover(
                    fileURL: request.fileURL,
                    ytThumbnailURL: ytThumbnailURL
                )
            }
            if earlyCover == nil && missingDiskCover {
                earlyCover = MediaManager.shared.thumbnails[request.relativePath]
            }
            earlyApplied = MediaManager.shared.applyAutoIdentifiedMetadata(
                relativePath: request.relativePath,
                title: immediateSong.title,
                artist: immediateSong.artist,
                album: immediateSong.album,
                genre: immediateSong.genre,
                isrc: immediateSong.isrc,
                coverImage: earlyCover,
                source: immediateSong.source,
                forceOverwriteVerified: allowOverwriteVerified,
                releaseTags: releaseTagsToPersist
            )
            earlyCoverApplied = (earlyCover != nil)
            song = immediateSong
        }

        let vocalCurve = await vocalCurveTask
        let prefetchedCandidates = await prefetchedLyricsTask

        let langTargetTitle = song?.title ?? bestSeedTitle
        let langTargetArtist = (song?.artist.isEmpty == false ? song!.artist : bestSeedArtist)
        let langCtx = SongAudioListener.detectLanguageContext(
            title: langTargetTitle,
            artist: langTargetArtist.isEmpty ? nil : langTargetArtist
        )
        let genreNonEnglish: Bool = {
            let g = (song?.genre ?? "").lowercased()
            return g.contains("anime") || g.contains("j-pop") || g.contains("j-rock") || g.contains("k-pop") || g.contains("kayokyoku")
        }()
        let ytNonEnglish = ytLangCode.map { !$0.lowercased().hasPrefix("en") && !$0.isEmpty } ?? false
        let isNonEnglishEarly = langCtx.isNonEnglish || genreNonEnglish || ytNonEnglish

        // Fast Synced Path: when catalog/YouTube already confirmed the exact track and we already have
        // time-synced lyrics matching its harmonic vocal curve, align & finish in ~2-3s instead of running slow full-song STT.
        let modelReadyInRAM = await WhisperTranscriptionEngine.shared.isModelReadyInMemory
        // A song found only by searching its bare title (file "STARS.mp4" -> "Stars" by Hum) is a guess: it must
        // be confirmed by the listening pass below before its lyrics are used.
        let isTitleOnlyGuess = Self.isTitleOnlyGuess(seedArtist: bestSeedArtist, source: song?.source)
        if let immediateSong = song,
           !isTitleOnlyGuess,
           !hasUnreleasedOrAlternate,
           !titleHasInstrumentalHint,
           let prefetchedCandidates,
           !prefetchedCandidates.isEmpty,
           let item = MediaManager.shared.items.first(where: { $0.relativePath == request.relativePath }) {
            let titleMatched = prefetchedCandidates.filter { cand in
                Self.similarity(Self.stripVersionNoise(cand.trackTitle, keepVersionTags: false),
                                Self.stripVersionNoise(immediateSong.title, keepVersionTags: false)) >= 0.8
            }
            if let verified = await SyncedLyricsService.shared.selectVerifiedCandidateOffMain(
                from: titleMatched.isEmpty ? prefetchedCandidates : titleMatched,
                targetTitle: immediateSong.title,
                targetArtist: immediateSong.artist,
                targetDuration: immediateSong.durationSeconds ?? effectiveDuration,
                heard: nil,
                isNonEnglish: isNonEnglishEarly,
                englishASROnForeignTrack: false,
                vocalCurve: vocalCurve
            ), verified.lyrics.isTimeSynced {
                let acousticFit = vocalCurve.map { SongAudioListener.acousticTimingScore(for: verified.lyrics, curve: $0) } ?? 0.25
                if acousticFit >= 0.08 || (!isLocalFileImport && !modelReadyInRAM) {
                    updateTrackStep(path: request.relativePath, progress: 0.85, label: "Aligning lyrics across whole song...")
                    let aligned = await SongAudioListener.autoAlign(
                        lyrics: verified.lyrics,
                        heard: nil,
                        fileURL: item.fileURL,
                        precomputedCurve: vocalCurve,
                        wordTimingWithoutListening: true
                    )
                    SyncedLyricsService.shared.storeAlignedLyrics(aligned, for: item)
                    SyncDiagnosticsService.shared.updateTrack(relativePath: request.relativePath) { diag in
                        diag.fastPathTaken = true
                        diag.finalTitle = immediateSong.title
                        diag.finalArtist = immediateSong.artist
                        diag.finalAlbum = immediateSong.album
                        diag.finalSource = immediateSong.source
                        diag.lyricsCandidates = prefetchedCandidates.prefix(6).map {
                            "\($0.sourceLabel): \($0.trackTitle) — \($0.artistName) (synced=\($0.isTimeSynced), dur=\($0.expectedDurationSeconds.map { Int($0) } ?? 0)s)"
                        }
                    }
                    if Self.normalize(immediateSong.title) != Self.normalize(immediateSong.artist) {
                        enqueueDeferredFingerprint(
                            fileURL: request.fileURL,
                            trackKey: request.relativePath,
                            song: immediateSong
                        )
                    }
                    WholeSongAIService.shared.markCompletedFromImport(
                        relativePath: request.relativePath,
                        title: immediateSong.title,
                        album: immediateSong.album,
                        artist: immediateSong.artist,
                        genre: immediateSong.genre,
                        heardWordCount: 0,
                        heardExcerpt: nil,
                        hasLyrics: true
                    )
                    if earlyApplied {
                        identifiedThisSession += 1
                        lastStatus = "Identified \"\(immediateSong.title)\" by \(immediateSong.artist) (\(immediateSong.album ?? "Single"))"
                        if let jobID = request.jobID {
                            PlaylistImportManager.shared.noteTrackIdentified(jobID: jobID)
                        }
                    }
                    progressByPath[request.relativePath] = 1.0
                    return .finished(earlyApplied ? immediateSong : nil, ranHeavyWork: false)
                }
            }
        }

        // Never run vocal recognition while active imports are still downloading/caching or while earlier imported
        // tracks still need their catalog metadata & covers checked first.
        if !allowVocalRecognition || Self.isImportInProgress() {
            shouldMarkCompleted = false
            return .deferredForVocalRecognition
        }

        // Slow/Rescue Path: listen across the song when track is unknown, lacks synced online lyrics, or needs ASR verification.
        await Self.ensureSpeechPermissionIfPossible()
        updateTrackStep(path: request.relativePath, progress: 0.32, label: "Listening to whole song...")
        lastStatus = "Listening to whole song: \"\(song?.title ?? bestSeedTitle)\"..."

        let inferredLangHint: String? = {
            if let ytLangCode, !ytLangCode.isEmpty { return ytLangCode }
            let g = (song?.genre ?? "").lowercased()
            if g.contains("anime") || g.contains("j-pop") || g.contains("j-rock") { return "ja" }
            if g.contains("k-pop") { return "ko" }
            return nil
        }()

        let capturedPath = request.relativePath
        let capturedLabelTitle = song?.title ?? bestSeedTitle
        let listenSummary = await SongAudioListener.listenWithSummary(
            to: request.fileURL,
            titleHint: langTargetTitle,
            artistHint: langTargetArtist.isEmpty ? nil : langTargetArtist,
            allowModelDownload: !earlyApplied,
            languageHint: inferredLangHint
        ) { [weak self] chunkIdx, totalChunks, totalSeconds in
            Task { @MainActor in
                let frac = 0.32 + 0.45 * (Double(chunkIdx) / Double(max(1, totalChunks)))
                let mins = Int(totalSeconds) / 60
                let secs = Int(totalSeconds) % 60
                let label = "Listening to song (\(chunkIdx)/\(totalChunks) • \(mins):\(String(format: "%02d", secs)))..."
                self?.updateTrackStep(path: capturedPath, progress: frac, label: label)
                self?.lastStatus = "Listening to whole song (\(chunkIdx)/\(totalChunks)): \"\(capturedLabelTitle)\""
            }
        }
        let heard: [HeardWord]? = listenSummary.words.isEmpty ? nil : listenSummary.words
        let isNonEnglishTrack = isNonEnglishEarly || {
            guard let lang = listenSummary.detectedLanguage?.lowercased(), !lang.isEmpty else { return false }
            return !lang.hasPrefix("en")
        }()
        // A title or video in another language ("【Persona5】Take your heart【AMV】") doesn't stop a search by the words
        // heard when the singing itself is clearly English.
        let heardEnglishSinging = Self.heardIsClearlyEnglish(
            detectedLanguage: listenSummary.detectedLanguage, wordCount: listenSummary.words.count
        )
        let blockEnglishAudioGuess = listenSummary.isMostlyInstrumental || titleHasInstrumentalHint
            || (isNonEnglishTrack && !heardEnglishSinging)
        let englishASROnForeignTrack = isNonEnglishTrack
            && (listenSummary.detectedLanguage?.lowercased().hasPrefix("en") ?? false)
        var lyricsToAlign: ResolvedTrackLyrics?
        var ranHeardLyricsLRCLIBSearch = false

        if var candidate = song, let heard, !listenSummary.isMostlyInstrumental, !titleHasInstrumentalHint {
            let sufficientForCoverageCheck = heard.count >= SyncedLyricsService.minimumHeardWordsForCoverageCheck
            let titleMatchedPrefetch = (prefetchedCandidates ?? []).filter { cand in
                Self.similarity(Self.stripVersionNoise(cand.trackTitle, keepVersionTags: false),
                                Self.stripVersionNoise(candidate.title, keepVersionTags: false)) >= 0.8
            }
            if !titleMatchedPrefetch.isEmpty {
                let verified = await SyncedLyricsService.shared.selectVerifiedCandidateOffMain(
                    from: titleMatchedPrefetch,
                    targetTitle: candidate.title,
                    targetArtist: candidate.artist,
                    targetDuration: candidate.durationSeconds ?? effectiveDuration,
                    heard: heard,
                    isNonEnglish: isNonEnglishTrack,
                    englishASROnForeignTrack: englishASROnForeignTrack
                )
                let passesUnreleasedCoverage = !hasUnreleasedOrAlternate || {
                    guard let verified else { return false }
                    return SyncedLyricsService.heardWordsCoverage(lyrics: verified.lyrics, heard: heard) >= SyncedLyricsService.minimumLyricsCoverage
                }()
                if let verified, passesUnreleasedCoverage {
                    let candTitle = verified.lyrics.trackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    let candArtist = verified.lyrics.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let renameAllowed = (!isLocalFileImport || bestSeedArtist.isEmpty || Self.artistsAgree(bestSeedArtist, candArtist))
                        && (!isLocalFileImport || Self.similarity(Self.stripVersionNoise(candTitle, keepVersionTags: false), Self.stripVersionNoise(candidate.title, keepVersionTags: false)) >= 0.70)
                    if renameAllowed,
                       !candTitle.isEmpty && !candArtist.isEmpty && !ArtistDatabase.isUnknownArtistPlaceholder(candArtist)
                        && (candTitle.caseInsensitiveCompare(candidate.title) != .orderedSame
                            || candArtist.caseInsensitiveCompare(candidate.artist) != .orderedSame) {
                        candidate.title = candTitle
                        candidate.artist = candArtist
                    }
                    if verified.confirmedByAudio {
                        candidate.source += " + heard lyrics match"
                    }
                    lyricsToAlign = verified.lyrics
                    song = candidate
                } else if (sufficientForCoverageCheck || hasUnreleasedOrAlternate) && !englishASROnForeignTrack {
                    // Initial match failed Whisper >= 0.50 coverage check (or 3s duration rule):
                    // try replacing it from LRCLIB heard-words search, else drop non-authoritative guesses.
                    ranHeardLyricsLRCLIBSearch = true
                    if let replacement = await identifyFromHeardLyrics(heard, localDuration: effectiveDuration),
                       (bestSeedArtist.isEmpty || Self.artistsAgree(bestSeedArtist, replacement.song.artist)),
                       acceptCandidateSong(
                           replacement.song,
                           seedTitle: bestSeedTitle,
                           seedArtist: bestSeedArtist,
                           relativePath: request.relativePath,
                           bareFileTitle: bareFileTitle,
                           isLocalFileImport: isLocalFileImport
                       ) {
                        song = replacement.song
                        lyricsToAlign = replacement.lyrics
                    } else if hasUnreleasedOrAlternate || Self.shouldDropMatchOnWhisperRejection(
                        isTitleOnlyGuess: isTitleOnlyGuess,
                        source: candidate.source,
                        isNonEnglishTrack: isNonEnglishTrack,
                        englishASROnForeignTrack: englishASROnForeignTrack
                    ) {
                        song = nil
                        lyricsToAlign = nil
                    }
                } else if isTitleOnlyGuess, !englishASROnForeignTrack {
                    var allContradicted = !titleMatchedPrefetch.isEmpty
                    for cand in titleMatchedPrefetch {
                        if case .contradicted = await SongAudioListener.verdictOffMain(heard: heard, lyrics: cand) { continue }
                        allContradicted = false
                        break
                    }
                    if allContradicted {
                        song = nil
                        lyricsToAlign = nil
                    }
                }
            } else if let lyrics = await SyncedLyricsService.shared.fetchLyricsForVerification(
                title: candidate.title,
                artist: candidate.artist,
                duration: candidate.durationSeconds ?? effectiveDuration
            ), Self.similarity(Self.stripVersionNoise(lyrics.trackTitle, keepVersionTags: false),
                                Self.stripVersionNoise(candidate.title, keepVersionTags: false)) >= 0.8 {
                let coverageRejected: Bool = {
                    guard sufficientForCoverageCheck || hasUnreleasedOrAlternate else { return false }
                    let cov = SyncedLyricsService.heardWordsCoverage(lyrics: lyrics, heard: heard)
                    if cov < SyncedLyricsService.minimumLyricsCoverage {
                        SyncedLyricsService.logRejectedLyricsMatch(
                            title: lyrics.trackTitle,
                            artist: lyrics.artistName,
                            durationDifference: SyncedLyricsService.durationDifference(
                                candidateDuration: lyrics.expectedDurationSeconds,
                                audioDuration: effectiveDuration
                            ),
                            coverage: cov,
                            reason: "SongID verification Whisper coverage < 0.50"
                        )
                        return true
                    }
                    return false
                }()
                if coverageRejected {
                    ranHeardLyricsLRCLIBSearch = !englishASROnForeignTrack
                    if !englishASROnForeignTrack,
                       let replacement = await identifyFromHeardLyrics(heard, localDuration: effectiveDuration),
                       (bestSeedArtist.isEmpty || Self.artistsAgree(bestSeedArtist, replacement.song.artist)),
                       acceptCandidateSong(
                           replacement.song,
                           seedTitle: bestSeedTitle,
                           seedArtist: bestSeedArtist,
                           relativePath: request.relativePath,
                           bareFileTitle: bareFileTitle,
                           isLocalFileImport: isLocalFileImport
                       ) {
                        song = replacement.song
                        lyricsToAlign = replacement.lyrics
                    } else {
                        if hasUnreleasedOrAlternate || Self.shouldDropMatchOnWhisperRejection(
                            isTitleOnlyGuess: isTitleOnlyGuess,
                            source: candidate.source,
                            isNonEnglishTrack: isNonEnglishTrack,
                            englishASROnForeignTrack: englishASROnForeignTrack
                        ) {
                            song = nil
                        }
                        lyricsToAlign = nil
                    }
                } else {
                    switch await SongAudioListener.verdictOffMain(heard: heard, lyrics: lyrics) {
                    case .confirmed:
                        candidate.source += " + heard lyrics match"
                        lyricsToAlign = lyrics
                        song = candidate
                    case .contradicted:
                        if (hasUnreleasedOrAlternate || isTitleOnlyGuess || (sufficientForCoverageCheck && !isNonEnglishTrack && !Self.isAuthoritativeSource(candidate.source))) && !englishASROnForeignTrack {
                            // Unconfirmed guesses contradicted by sufficient Whisper audio fall back to the file/YouTube title & artist.
                            song = nil
                            lyricsToAlign = nil
                            break
                        }
                        // Keep verified catalog/playlist/title metadata (noisy ASR on beats/skits must never
                        // wipe out a real match); if foreign vocals were transcribed in English, don't block valid foreign lyrics.
                        lyricsToAlign = englishASROnForeignTrack ? lyrics : nil
                    case .inconclusive:
                        lyricsToAlign = lyrics
                    }
                }
            }
        }

        // Unreleased / alternate local files must never adopt an official catalog song without >= 0.50 Whisper lyrics confirmation.
        if hasUnreleasedOrAlternate && song != nil && lyricsToAlign == nil {
            song = nil
        }

        // Unconfirmed title-only guesses on local instrumental/unreadable tracks must not rewrite the file without
        // Whisper confirmation (Shazam acoustic match below can still confirm an instrumental track).
        if let candidate = song,
           isLocalFileImport,
           isTitleOnlyGuess,
           !Self.isAuthoritativeSource(candidate.source),
           (listenSummary.isMostlyInstrumental || titleHasInstrumentalHint || heard == nil || blockEnglishAudioGuess) {
            song = nil
            lyricsToAlign = nil
        }

        if song == nil, let heard, !blockEnglishAudioGuess {
            updateTrackStep(path: request.relativePath, progress: 0.72, label: "Matching heard lyrics...")
            ranHeardLyricsLRCLIBSearch = true
            if let byLyrics = await identifyFromHeardLyrics(heard, localDuration: effectiveDuration),
               acceptCandidateSong(
                   byLyrics.song,
                   seedTitle: bestSeedTitle,
                   seedArtist: bestSeedArtist,
                   relativePath: request.relativePath,
                   bareFileTitle: bareFileTitle,
                   isLocalFileImport: isLocalFileImport
               ) {
                song = byLyrics.song
                lyricsToAlign = byLyrics.lyrics
            }
        }

        // Shazam acoustic constellation + preview matcher across the whole song (lyric guessing disabled for foreign/instrumental tracks).
        if song == nil {
            updateTrackStep(path: request.relativePath, progress: 0.77, label: "Running acoustic match...")
            lastStatus = "Running acoustic fingerprint match..."
            let splitSeed = bestSeedArtist.isEmpty ? Self.splitTrailingCatalogArtist(bestSeedTitle) : nil
            let shazamSeedTitle = splitSeed?.title ?? bestSeedTitle
            let shazamSeedArtist = splitSeed?.artist ?? bestSeedArtist
            if case .match(let shazamSong) = await ShazamFingerprintEngine.shared.recognize(
                fileURL: request.fileURL,
                durationHint: effectiveDuration,
                seedHintTitle: shazamSeedTitle,
                seedHintArtist: shazamSeedArtist,
                heardWords: heard,
                allowLyricSearch: !blockEnglishAudioGuess,
                skipLRCLIB: ranHeardLyricsLRCLIBSearch
            ), acceptCandidateSong(
                shazamSong,
                seedTitle: bestSeedTitle,
                seedArtist: bestSeedArtist,
                relativePath: request.relativePath,
                bareFileTitle: bareFileTitle,
                isLocalFileImport: isLocalFileImport
            ) {
                var shazamAccepted = true
                var shazamVerifiedLyrics: ResolvedTrackLyrics?
                if !blockEnglishAudioGuess,
                   let heard,
                   heard.count >= SyncedLyricsService.minimumHeardWordsForCoverageCheck {
                    if let shazamLyrics = await SyncedLyricsService.shared.fetchLyricsForVerification(
                        title: shazamSong.title,
                        artist: shazamSong.artist,
                        duration: shazamSong.durationSeconds ?? effectiveDuration
                    ) {
                        let cov = SyncedLyricsService.heardWordsCoverage(lyrics: shazamLyrics, heard: heard)
                        let verdict = await SongAudioListener.verdictOffMain(heard: heard, lyrics: shazamLyrics)
                        if cov < SyncedLyricsService.minimumLyricsCoverage || { if case .contradicted = verdict { return true }; return false }() {
                            SyncedLyricsService.logRejectedLyricsMatch(
                                title: shazamLyrics.trackTitle,
                                artist: shazamLyrics.artistName,
                                durationDifference: SyncedLyricsService.durationDifference(
                                    candidateDuration: shazamLyrics.expectedDurationSeconds,
                                    audioDuration: effectiveDuration
                                ),
                                coverage: cov,
                                reason: "Shazam acoustic match rejected by Whisper lyrics check"
                            )
                            shazamAccepted = false
                        } else {
                            shazamVerifiedLyrics = shazamLyrics
                        }
                    } else if hasUnreleasedOrAlternate {
                        shazamAccepted = false
                    }
                } else if hasUnreleasedOrAlternate {
                    shazamAccepted = false
                }
                if shazamAccepted {
                    song = shazamSong
                    if let shazamVerifiedLyrics {
                        lyricsToAlign = shazamVerifiedLyrics
                    }
                }
            }
        }

        // Unreleased / leak song rescue via Genius (matches unreleased catalog such as Kanye West / Ye leaks).
        if song == nil, !bestSeedTitle.isEmpty, !Self.isGenericTitleHint(bestSeedTitle) {
            updateTrackStep(path: request.relativePath, progress: 0.81, label: "Checking unreleased catalog & lyrics...")
            if let geniusHit = await SyncedLyricsService.shared.fetchGeniusTrackDetails(
                song: bestSeedTitle,
                artist: bestSeedArtist
            ) {
                let geniusTitleSim = Self.similarity(
                    Self.stripVersionNoise(bestSeedTitle, keepVersionTags: false),
                    Self.stripVersionNoise(geniusHit.title, keepVersionTags: false)
                )
                let hasHeardAudio = (heard != nil && !(heard?.isEmpty ?? true))
                var acceptable: Bool
                if hasHeardAudio {
                    acceptable = geniusTitleSim >= 0.45
                } else {
                    let artistMatches = bestSeedArtist.isEmpty || Self.artistsAgree(bestSeedArtist, geniusHit.artist)
                    acceptable = geniusTitleSim >= 0.72 && artistMatches
                }
                if acceptable, !blockEnglishAudioGuess, let heard, !heard.isEmpty {
                    if heard.count >= SyncedLyricsService.minimumHeardWordsForCoverageCheck {
                        let cov = SyncedLyricsService.heardWordsCoverage(lyrics: geniusHit.lyrics, heard: heard)
                        if cov < SyncedLyricsService.minimumLyricsCoverage {
                            SyncedLyricsService.logRejectedLyricsMatch(
                                title: geniusHit.title,
                                artist: geniusHit.artist,
                                durationDifference: nil,
                                coverage: cov,
                                reason: "Genius unreleased match Whisper coverage < 0.50"
                            )
                            acceptable = false
                        }
                    } else if case .contradicted = await SongAudioListener.verdictOffMain(heard: heard, lyrics: geniusHit.lyrics) {
                        acceptable = false
                    }
                }
                if acceptable {
                    let releaseAlbum = Self.normalizeReleaseLabel(
                        geniusHit.album ?? fileAlbumOrProject,
                        fallbackWhenNoAlbum: effectiveParsed.isExplicitSingle ? "Single" : "Unknown Single"
                    )
                    let geniusSong = IdentifiedSong(
                        title: geniusHit.title,
                        artist: geniusHit.artist,
                        album: releaseAlbum,
                        genre: ArtistDatabase.genre(forArtist: geniusHit.artist),
                        isrc: nil,
                        artworkURL: nil,
                        durationSeconds: effectiveDuration,
                        source: "Genius Unreleased Match"
                    )
                    if acceptCandidateSong(
                        geniusSong,
                        seedTitle: bestSeedTitle,
                        seedArtist: bestSeedArtist,
                        relativePath: request.relativePath,
                        bareFileTitle: bareFileTitle,
                        isLocalFileImport: isLocalFileImport
                    ) {
                        song = geniusSong
                        lyricsToAlign = geniusHit.lyrics
                    }
                }
            }
        }

        let heardExcerpt = heard.map { $0.prefix(16).map(\.token).joined(separator: " ") }
        let heardCount = heard?.count ?? 0

        guard var finalSong = song else {
            if let lateComp = ArtistDatabase.detectCompilation(
                rawTitle: seedTitle,
                rawArtistTag: seedArtist.isEmpty ? nil : seedArtist,
                fileName: request.fileURL.lastPathComponent,
                embeddedAlbum: embedded.album,
                durationSeconds: effectiveDuration,
                youtubeSongs: ytCards.map { ($0.title, $0.artist, $0.genre) },
                allowLongDurationFallback: true
            ) {
                return .finished(await finalizeCompilation(
                    lateComp,
                    ytCards: ytCards,
                    request: request,
                    allowOverwriteVerified: allowOverwriteVerified
                ), ranHeavyWork: true)
            }

            // Even when a song isn't in any database, preserve/apply on-file song name & artist,
            // classify album vs Unknown Single cleanly, extract local artwork/frame, and sync/transcribe lyrics.
            updateTrackStep(path: request.relativePath, progress: 0.88, label: "Saving file metadata & syncing lyrics...")
            var fallbackTitle = bestSeedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (request.fileURL.deletingPathExtension().lastPathComponent)
                : bestSeedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            var fallbackArtist = bestSeedArtist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Unknown artist"
                : bestSeedArtist.trimmingCharacters(in: .whitespacesAndNewlines)

            // Online artist-existence tie-breaker for untagged local "A - B" imports when neither side was in
            // the offline artist database and the specific track wasn't in catalogs: if `fallbackTitle` is a
            // registered artist on Apple Music / Deezer and `fallbackArtist` is NOT, flip them cleanly!
            if isLocalFileImport,
               !hasRealEmbeddedArtist,
               !ArtistDatabase.isUnknownArtistPlaceholder(fallbackArtist),
               ArtistDatabase.lookup(fallbackArtist) == nil,
               ArtistDatabase.lookup(fallbackTitle) == nil,
               let resolved = await Self.resolveAmbiguousLocalArtistOrientation(
                   candidateTitle: fallbackTitle,
                   candidateArtist: fallbackArtist
               ) {
                fallbackTitle = resolved.title
                fallbackArtist = resolved.artist
            }
            let fallbackAlbum: String = {
                if let explicitProj = fileAlbumOrProject, !explicitProj.isEmpty {
                    return explicitProj
                }
                return effectiveParsed.isExplicitSingle ? "Single" : "Unknown Single"
            }()
            let fallbackGenre = (!ArtistDatabase.isUnknownArtistPlaceholder(fallbackArtist)) ? ArtistDatabase.genre(forArtist: fallbackArtist) : nil
            let existingThumb = MediaManager.shared.thumbnails[request.relativePath]
            let missingDiskCover = MediaManager.shared.customMetadata(forRelativePath: request.relativePath)?.coverFileName == nil
            var frameCover: UIImage? = (existingThumb == nil || missingDiskCover || earlyCoverApplied)
                ? await Self.loadLocalOrYouTubeCover(
                    fileURL: request.fileURL,
                    ytThumbnailURL: ytThumbnailURL
                )
                : nil
            if frameCover == nil && missingDiskCover {
                frameCover = existingThumb
            }
            if frameCover == nil,
               !ArtistDatabase.isUnknownArtistPlaceholder(fallbackArtist) {
                await TrendingArtistsService.shared.ensureArtistPhotos(for: [fallbackArtist])
                if let artistURL = TrendingArtistsService.shared.cachedArtistImageURL(for: fallbackArtist) {
                    frameCover = await Self.downloadImage(artistURL)
                }
            }

            let userEditedDuringAnalysis = MediaManager.shared.customMetadata(forRelativePath: request.relativePath)?.userEditedAt != initialUserEditedAt
            let existingMetaNow = MediaManager.shared.customMetadata(forRelativePath: request.relativePath)
            let wouldDegradeArtist = ArtistDatabase.isUnknownArtistPlaceholder(fallbackArtist)
                && !(existingMetaNow?.artist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            if !userEditedDuringAnalysis && !wouldDegradeArtist && (
                !ArtistDatabase.isUnknownArtistPlaceholder(fallbackArtist)
                    || fallbackTitle != request.hintTitle
                    || frameCover != nil
                    || !fallbackAlbum.isEmpty
                    || releaseTagsToPersist != nil
                    || earlyApplied
            ) {
                _ = MediaManager.shared.applyAutoIdentifiedMetadata(
                    relativePath: request.relativePath,
                    title: fallbackTitle,
                    artist: fallbackArtist,
                    album: fallbackAlbum,
                    genre: fallbackGenre,
                    isrc: nil,
                    coverImage: frameCover,
                    source: "On-File Audio Match",
                    forceOverwriteVerified: allowOverwriteVerified || (earlyApplied && !userEditedDuringAnalysis),
                    releaseTags: releaseTagsToPersist
                )
            }

            var alignedDuringImport = false
            if !titleHasInstrumentalHint,
               let item = MediaManager.shared.items.first(where: { $0.relativePath == request.relativePath }) {
                alignedDuringImport = await SyncedLyricsService.shared.fetchAndAlignDuringImport(
                    item: item,
                    title: fallbackTitle,
                    artist: ArtistDatabase.isUnknownArtistPlaceholder(fallbackArtist) ? "" : fallbackArtist,
                    duration: effectiveDuration,
                    heard: heard,
                    listenedBy: listenSummary.listenedBy
                )
            }
            WholeSongAIService.shared.markCompletedFromImport(
                relativePath: request.relativePath,
                title: fallbackTitle,
                album: fallbackAlbum,
                artist: fallbackArtist,
                genre: fallbackGenre,
                heardWordCount: heardCount,
                heardExcerpt: heardExcerpt,
                hasLyrics: alignedDuringImport
            )
            progressByPath[request.relativePath] = 1.0
            lastStatus = "Analyzed: \"\(fallbackTitle)\" by \(fallbackArtist) (\(fallbackAlbum))"
            return .finished(nil, ranHeavyWork: true)
        }

        // Prefer explicit on-file project/album tag (e.g. "Bully") when catalog returned nil or generic empty release;
        // otherwise classify release cleanly as Album vs "Single" vs "Unknown Single".
        if finalSong.album?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            finalSong.album = fileAlbumOrProject ?? (finalSong.source == "Genius Unreleased Match"
                ? (effectiveParsed.isExplicitSingle ? "Single" : "Unknown Single")
                : "Single")
        } else {
            finalSong.album = Self.normalizeReleaseLabel(finalSong.album, fallbackWhenNoAlbum: fileAlbumOrProject ?? "Single")
        }

        updateTrackStep(path: request.relativePath, progress: 0.85, label: "Saving verified title, artist & cover...")
        var cover: UIImage?
        let sameArtURL = earlyApplied && earlyCoverApplied && finalSong.artworkURL == prefetchSeedSong?.artworkURL
        let missingDiskCover = MediaManager.shared.customMetadata(forRelativePath: request.relativePath)?.coverFileName == nil
        if !sameArtURL, let artURL = finalSong.artworkURL {
            cover = await Self.downloadImage(artURL)
        }
        if cover == nil && (MediaManager.shared.thumbnails[request.relativePath] == nil || missingDiskCover || (earlyCoverApplied && !sameArtURL)) {
            cover = await Self.loadLocalOrYouTubeCover(
                fileURL: request.fileURL,
                ytThumbnailURL: ytThumbnailURL
            )
        }
        if cover == nil && missingDiskCover {
            cover = MediaManager.shared.thumbnails[request.relativePath]
        }
        if cover == nil,
           !ArtistDatabase.isUnknownArtistPlaceholder(finalSong.artist) {
            await TrendingArtistsService.shared.ensureArtistPhotos(for: [finalSong.artist])
            if let artistURL = TrendingArtistsService.shared.cachedArtistImageURL(for: finalSong.artist) {
                cover = await Self.downloadImage(artistURL)
            }
        }

        let needsMetadataUpdate = !earlyApplied
            || allowOverwriteVerified
            || (!earlyCoverApplied && cover != nil)
            || finalSong.source != prefetchSeedSong?.source
            || finalSong.title.caseInsensitiveCompare(prefetchSeedSong?.title ?? "") != .orderedSame
            || finalSong.artist.caseInsensitiveCompare(prefetchSeedSong?.artist ?? "") != .orderedSame
            || (finalSong.album ?? "").caseInsensitiveCompare(prefetchSeedSong?.album ?? "") != .orderedSame

        let userEditedDuringAnalysis = MediaManager.shared.customMetadata(forRelativePath: request.relativePath)?.userEditedAt != initialUserEditedAt
        let applied: Bool = {
            guard needsMetadataUpdate && !userEditedDuringAnalysis else { return !userEditedDuringAnalysis }
            return MediaManager.shared.applyAutoIdentifiedMetadata(
                relativePath: request.relativePath,
                title: finalSong.title,
                artist: finalSong.artist,
                album: finalSong.album,
                genre: finalSong.genre,
                isrc: finalSong.isrc,
                coverImage: cover,
                source: finalSong.source,
                forceOverwriteVerified: allowOverwriteVerified || (earlyApplied && !userEditedDuringAnalysis),
                releaseTags: releaseTagsToPersist
            )
        }()
        if applied && !earlyApplied {
            identifiedThisSession += 1
            lastStatus = "Identified \"\(finalSong.title)\" by \(finalSong.artist) (\(finalSong.album ?? "Single"))"
            if let jobID = request.jobID {
                PlaylistImportManager.shared.noteTrackIdentified(jobID: jobID)
            }
        } else if earlyApplied {
            lastStatus = "Identified \"\(finalSong.title)\" by \(finalSong.artist) (\(finalSong.album ?? "Single"))"
        }

        // Defer Shazam acoustic fingerprint indexing until the identification queue is idle.
        if Self.normalize(finalSong.title) != Self.normalize(finalSong.artist) {
            enqueueDeferredFingerprint(
                fileURL: request.fileURL,
                trackKey: request.relativePath,
                song: finalSong
            )
        }

        // Pre-fetch & auto-align lyrics to this exact file during import (Speech anchors + Acoustic vocal alignment)
        // so lyrics always line up immediately on first playback with zero user input.
        updateTrackStep(path: request.relativePath, progress: 0.92, label: "Aligning lyrics across whole song...")
        SyncDiagnosticsService.shared.updateTrack(relativePath: request.relativePath) { diag in
            diag.fastPathTaken = false
            diag.finalTitle = finalSong.title
            diag.finalArtist = finalSong.artist
            diag.finalAlbum = finalSong.album
            diag.finalSource = finalSong.source
            if let prefetchedCandidates, !prefetchedCandidates.isEmpty {
                diag.lyricsCandidates = prefetchedCandidates.prefix(6).map {
                    "\($0.sourceLabel): \($0.trackTitle) — \($0.artistName) (synced=\($0.isTimeSynced), dur=\($0.expectedDurationSeconds.map { Int($0) } ?? 0)s)"
                }
            }
        }
        var hasFinalLyrics = false
        if !titleHasInstrumentalHint,
           let item = MediaManager.shared.items.first(where: { $0.relativePath == request.relativePath }) {
            if let lyrics = lyricsToAlign {
                // Lyrics timed without the model are timed again once it can listen.
                let waiting = listenSummary.listenedBy == .waitingForModel
                let aligned = await SongAudioListener.autoAlign(lyrics: lyrics, heard: waiting ? nil : heard, fileURL: item.fileURL, precomputedCurve: vocalCurve)
                SyncedLyricsService.shared.storeAlignedLyrics(aligned, for: item, isFinal: !waiting)
                hasFinalLyrics = true
            } else {
                let reusablePrefetch: [ResolvedTrackLyrics]? = {
                    guard let prefetchedCandidates,
                          let seeded = prefetchSeedSong,
                          finalSong.title.caseInsensitiveCompare(seeded.title) == .orderedSame,
                          finalSong.artist.caseInsensitiveCompare(seeded.artist) == .orderedSame else {
                        return nil
                    }
                    return prefetchedCandidates
                }()
                hasFinalLyrics = await SyncedLyricsService.shared.fetchAndAlignDuringImport(
                    item: item,
                    title: finalSong.title,
                    artist: finalSong.artist,
                    duration: finalSong.durationSeconds ?? effectiveDuration,
                    heard: heard,
                    prefetchedCandidates: reusablePrefetch,
                    isNonEnglish: isNonEnglishTrack,
                    englishASROnForeignTrack: englishASROnForeignTrack,
                    listenedBy: listenSummary.listenedBy
                )
            }
        } else if titleHasInstrumentalHint,
                  let item = MediaManager.shared.items.first(where: { $0.relativePath == request.relativePath }),
                  let inst = SongAudioListener.buildInstrumentalLyricsIfNeeded(
                      trackTitle: finalSong.title,
                      artistName: finalSong.artist,
                      cacheKey: SyncedLyricsService.shared.cacheKey(for: item),
                      duration: finalSong.durationSeconds ?? request.durationSeconds,
                      curve: vocalCurve
                  ) {
            SyncedLyricsService.shared.storeAlignedLyrics(inst, for: item)
            hasFinalLyrics = true
        }
        WholeSongAIService.shared.markCompletedFromImport(
            relativePath: request.relativePath,
            title: finalSong.title,
            album: finalSong.album,
            artist: finalSong.artist,
            genre: finalSong.genre,
            heardWordCount: heardCount,
            heardExcerpt: heardExcerpt,
            hasLyrics: hasFinalLyrics
        )
        progressByPath[request.relativePath] = 1.0
        return .finished(applied ? finalSong : nil, ranHeavyWork: true)
    }

    private func prefetchLyricsIfReady(
        item: MediaItem?,
        candidate: IdentifiedSong?,
        fallbackDuration: Double?
    ) async -> [ResolvedTrackLyrics]? {
        guard let item, let candidate else { return nil }
        return await SyncedLyricsService.shared.prefetchCandidatesForImport(
            item: item,
            title: candidate.title,
            artist: candidate.artist,
            duration: candidate.durationSeconds ?? fallbackDuration
        )
    }

    private func finalizeCompilation(
        _ comp: ArtistDatabase.CompilationDetection,
        ytCards: [Candidate],
        request: Request,
        allowOverwriteVerified: Bool
    ) async -> IdentifiedSong {
        updateTrackStep(path: request.relativePath, progress: 0.65, label: "Detected compilation — resolving genre & cover...")
        var resolvedGenre = comp.genre
        if resolvedGenre == "Music" {
            for card in ytCards.prefix(3) {
                if let hit = await Self.itunesMatch(for: card, localDuration: nil),
                   let norm = ArtistDatabase.normalizeGenreLabel(hit.genre) {
                    resolvedGenre = norm
                    break
                }
            }
        }
        if resolvedGenre == "Music",
           comp.artistLabel != "Various Artists",
           let artistGenre = ArtistDatabase.normalizeGenreLabel(ArtistDatabase.genre(forArtist: comp.artistLabel)) {
            resolvedGenre = artistGenre
        }
        let albumLabel = "\(resolvedGenre) Compilation"

        var cover: UIImage?
        if let artURL = ytCards.compactMap(\.artworkURL).first {
            cover = await Self.downloadImage(Self.upscaledArtworkURL(artURL))
        }
        if cover == nil && MediaManager.shared.thumbnails[request.relativePath] == nil {
            cover = await Task.detached(priority: .utility) {
                FFmpegMediaService.extractArtworkOrFrame(from: request.fileURL, at: 4.0, maxDimension: 640)
            }.value
        }

        _ = MediaManager.shared.applyAutoIdentifiedMetadata(
            relativePath: request.relativePath,
            title: comp.cleanTitle,
            artist: comp.artistLabel,
            album: albumLabel,
            genre: resolvedGenre,
            isrc: nil,
            coverImage: cover,
            source: "Compilation Audio Match",
            forceOverwriteVerified: allowOverwriteVerified
        )
        WholeSongAIService.shared.markCompletedFromImport(
            relativePath: request.relativePath,
            title: comp.cleanTitle,
            album: albumLabel,
            artist: comp.artistLabel,
            genre: resolvedGenre,
            heardWordCount: 0,
            heardExcerpt: nil,
            hasLyrics: false
        )
        progressByPath[request.relativePath] = 1.0
        lastStatus = "Identified \(albumLabel): \"\(comp.cleanTitle)\""
        return IdentifiedSong(
            title: comp.cleanTitle,
            artist: comp.artistLabel,
            album: albumLabel,
            genre: resolvedGenre,
            isrc: nil,
            artworkURL: ytCards.compactMap(\.artworkURL).first,
            durationSeconds: request.durationSeconds,
            source: "Compilation Audio Match"
        )
    }

    private static func probeFileMetadataAndDuration(
        from url: URL,
        knownDuration: Double?
    ) async -> (title: String?, artist: String?, album: String?, durationSeconds: Double?) {
        let ffInfo = await Task.detached(priority: .utility) {
            FFmpegMediaService.probeMetadata(for: url)
        }.value
        var title = ffInfo?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        var artist = ffInfo?.artist?.trimmingCharacters(in: .whitespacesAndNewlines)
        var album = ffInfo?.album?.trimmingCharacters(in: .whitespacesAndNewlines)
        var duration: Double? = {
            if let knownDuration, knownDuration.isFinite, knownDuration > 0 {
                return knownDuration
            }
            if let ffDur = ffInfo?.durationSeconds, ffDur.isFinite, ffDur > 0 {
                return ffDur
            }
            return nil
        }()

        let needsTextFallback = (title?.isEmpty != false) || (artist?.isEmpty != false) || (album?.isEmpty != false)
        let needsDurationFallback = (duration == nil)
        if needsTextFallback || needsDurationFallback {
            let asset = AVURLAsset(url: url)
            if needsTextFallback, let commonMeta = try? await asset.load(.commonMetadata) {
                for meta in commonMeta {
                    let key = meta.commonKey
                    let strVal = try? await meta.load(.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let val = strVal, !val.isEmpty else { continue }
                    if key == .commonKeyTitle && (title?.isEmpty != false) { title = val }
                    else if key == .commonKeyArtist && (artist?.isEmpty != false) { artist = val }
                    else if key == .commonKeyAlbumName && (album?.isEmpty != false) { album = val }
                }
            }
            if needsDurationFallback, let cmDur = try? await asset.load(.duration) {
                let secs = CMTimeGetSeconds(cmDur)
                if secs.isFinite, secs > 0 { duration = secs }
            }
        }
        return (
            (title?.isEmpty == false) ? title : nil,
            (artist?.isEmpty == false) ? artist : nil,
            (album?.isEmpty == false) ? album : nil,
            duration
        )
    }

    private static func normalizeReleaseLabel(_ raw: String?, fallbackWhenNoAlbum: String) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return fallbackWhenNoAlbum
        }
        let lower = trimmed.lowercased()
        if lower == "single" || lower.hasSuffix(" - single") || lower.hasSuffix(" [single]") || lower.hasSuffix(" (single)") {
            return "Single"
        }
        return trimmed
    }

    private static func ensureSpeechPermissionIfPossible() async {
        guard SFSpeechRecognizer.authorizationStatus() == .notDetermined,
              UIApplication.shared.applicationState == .active else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            SFSpeechRecognizer.requestAuthorization { _ in cont.resume() }
        }
    }

    /// Last resort when no name source agrees: search lyrics sites for phrases actually sung in the file,
    /// and accept a song only if its full lyrics match what was heard.
    private func identifyFromHeardLyrics(
        _ heard: [HeardWord],
        localDuration: Double?
    ) async -> (song: IdentifiedSong, lyrics: ResolvedTrackLyrics)? {
        for phrase in SongAudioListener.searchPhrases(from: heard) {
            var comps = URLComponents(string: "https://lrclib.net/api/search")
            comps?.queryItems = [URLQueryItem(name: "q", value: phrase)]
            guard let url = comps?.url else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 12
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { continue }

            for row in rows.prefix(8) {
                guard let title = row["trackName"] as? String,
                      let artist = row["artistName"] as? String else { continue }
                let text = (row["syncedLyrics"] as? String) ?? (row["plainLyrics"] as? String) ?? ""
                guard !text.isEmpty else { continue }
                let duration = (row["duration"] as? NSNumber)?.doubleValue
                if let localDuration, localDuration > 10 {
                    guard let duration, abs(localDuration - duration) <= 3.0 else { continue }
                }
                let parsed = SyncedLyricsService.parseLRCOrPlain(text: text, duration: duration)
                let lyrics = ResolvedTrackLyrics(
                    cacheKey: "heard",
                    trackTitle: title,
                    artistName: artist,
                    isTimeSynced: parsed.isSynced,
                    sourceLabel: parsed.isSynced ? "Synced Lyrics" : "Lyrics",
                    attributionText: "Time-synced via LRCLIB",
                    syncedOffsetSeconds: 0,
                    expectedDurationSeconds: duration,
                    lines: parsed.lines
                )
                if heard.count >= SyncedLyricsService.minimumHeardWordsForCoverageCheck {
                    let cov = SyncedLyricsService.heardWordsCoverage(lyrics: lyrics, heard: heard)
                    guard cov >= SyncedLyricsService.minimumLyricsCoverage else {
                        SyncedLyricsService.logRejectedLyricsMatch(
                            title: title,
                            artist: artist,
                            durationDifference: SyncedLyricsService.durationDifference(candidateDuration: duration, audioDuration: localDuration),
                            coverage: cov,
                            reason: "Heard lyrics LRCLIB search coverage < 0.50"
                        )
                        continue
                    }
                } else {
                    guard case .confirmed(let ratio) = await SongAudioListener.verdictOffMain(heard: heard, lyrics: lyrics),
                          ratio >= 0.45,
                          await SongAudioListener.hasOrderedPhraseMatchOffMain(heard: heard, lyrics: lyrics) else {
                        continue
                    }
                }
                // Lyrics match strongly. Pull album/cover from a catalog when one agrees.
                let claim = Candidate(title: title, artist: artist, album: row["albumName"] as? String,
                                      durationSeconds: duration, sourceName: "Heard lyrics")
                if let confirmed = await confirm(claim, localDuration: localDuration) {
                    return (confirmed, lyrics)
                }
                return (IdentifiedSong(
                    title: title,
                    artist: artist,
                    album: row["albumName"] as? String,
                    durationSeconds: duration,
                    source: "Heard lyrics (LRCLIB)"
                ), lyrics)
            }
        }
        return nil
    }

    /// True when the transcript is long enough and its language was detected as English.
    nonisolated static func heardIsClearlyEnglish(detectedLanguage: String?, wordCount: Int) -> Bool {
        guard let lang = detectedLanguage?.lowercased(), lang.hasPrefix("en") else { return false }
        return wordCount >= 60
    }

    /// Fan-made uploads whose name is not the song's title (AMVs, edits, lyric translations, nightcore).
    nonisolated static func isFanUploadTitle(_ title: String) -> Bool {
        let lower = title.lowercased()
        let markers = ["amv", "gmv", "mad", "edit", "【", "「", "歌詞", "lyrics", "translate", "nightcore", "fan made",
                       "fanmade", "tribute", "mashup", "sub español", "vostfr", "legendado", "letra"]
        return markers.contains { marker in
            marker.unicodeScalars.allSatisfy(\.isASCII)
                ? lower.range(of: "\\b" + NSRegularExpression.escapedPattern(for: marker) + "\\b", options: .regularExpression) != nil
                : lower.contains(marker)
        }
    }

    /// Uploads whose title obscures the actual song name (e.g. AMV, GMV, Mashup, Nightcore), unlike normal `"Song (Lyrics)"` or `【Artist】Song` uploads.
    nonisolated static func isTitleHidingFanUpload(_ title: String) -> Bool {
        let lower = title.lowercased()
        let hidingMarkers = ["amv", "gmv", "mad", "nightcore", "fan made", "fanmade", "tribute", "mashup"]
        return hidingMarkers.contains { marker in
            marker.unicodeScalars.allSatisfy(\.isASCII)
                ? lower.range(of: "\\b" + NSRegularExpression.escapedPattern(for: marker) + "\\b", options: .regularExpression) != nil
                : lower.contains(marker)
        }
    }

    /// Resolves the filename's artist credit while ignoring non-catalog game/anime tags in AMV/GMV/MAD uploads.
    nonisolated private static func effectiveFileNamedArtist(
        bareFileName: String,
        ignoredChannels: Set<String>
    ) -> String? {
        let ytDetails = ArtistDatabase.sanitizeYouTubeTrackDetails(rawTitle: bareFileName, rawAuthor: nil)
        let parsed = ArtistDatabase.parseTrackHints(
            rawTitle: bareFileName,
            rawArtistTag: nil,
            fileName: bareFileName,
            ignoredChannels: ignoredChannels
        )
        let raw = ytDetails.artist ?? parsed.artistHint
        guard let raw, !ArtistDatabase.isUnknownArtistPlaceholder(raw) else { return nil }
        guard !isTitleHidingFanUpload(bareFileName) || (ArtistDatabase.lookup(raw) != nil) else {
            return nil
        }
        return raw
    }

    /// Guards automated transcript/catalog renames so an already-named track cannot be overwritten into a completely different song.
    nonisolated static func isAcceptableMetadataOverwrite(
        existingTitle: String,
        existingArtist: String?,
        candidateTitle: String,
        candidateArtist: String,
        bareFileName: String,
        source: String,
        ignoredChannels: Set<String> = [],
        isLocalFile: Bool = false
    ) -> Bool {
        let fileNamedArtist = effectiveFileNamedArtist(bareFileName: bareFileName, ignoredChannels: ignoredChannels)
        if contradictsFileNamedArtist(fileNamedArtist: fileNamedArtist, candidateArtist: candidateArtist, source: source) {
            return false
        }

        let cleanExistingArtist = existingArtist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerExistingArtist = cleanExistingArtist.lowercased()
        let lowerSrc = source.lowercased()
        let isStrongCorrectionSource = Self.isAuthoritativeSource(source)
            || lowerSrc.contains("youtube music")
            || lowerSrc.contains("topic description")
            || (!isLocalFile && lowerSrc.contains("lrclib"))
        let isRealExistingArtist = !cleanExistingArtist.isEmpty
            && !ArtistDatabase.isUnknownArtistPlaceholder(cleanExistingArtist)
            && lowerExistingArtist != "various artists"
            && !ArtistDatabase.isJunkArtistString(cleanExistingArtist)
            && !ArtistDatabase.looksLikeUploaderChannel(cleanExistingArtist, customIgnoredChannels: ignoredChannels)
        let hasKnownArtist = isRealExistingArtist && (isLocalFile || ArtistDatabase.lookup(cleanExistingArtist) != nil)
        if hasKnownArtist && !artistsAgree(cleanExistingArtist, candidateArtist) && !isStrongCorrectionSource {
            return false
        }

        let cleanSeed = stripVersionNoise(existingTitle, keepVersionTags: false)
        let cleanCand = stripVersionNoise(candidateTitle, keepVersionTags: false)
        guard !cleanCand.isEmpty else { return false }

        let seedLooksReal = !cleanSeed.isEmpty && !isGenericTitleHint(cleanSeed) && !isGenericTitleHint(bareFileName)
        let allowCrossTitleReplacement = Self.isAuthoritativeSource(source)
            || lowerSrc.contains("youtube music")
            || lowerSrc.contains("topic description")
        if seedLooksReal && !isTitleHidingFanUpload(bareFileName) && !allowCrossTitleReplacement {
            let titleMatch = similarity(cleanSeed, cleanCand)
            let minTitleSimilarity = isLocalFile ? 0.55 : 0.45
            if titleMatch < minTitleSimilarity {
                return false
            }
            if isRealExistingArtist
                && !isStrongCorrectionSource
                && !artistsAgree(cleanExistingArtist, candidateArtist) {
                return false
            }
        }
        return true
    }

    nonisolated private static func splitTrailingCatalogArtist(_ rawTitle: String) -> (title: String, artist: String)? {
        let noParen = stripVersionNoise(rawTitle, keepVersionTags: false)
        let tokens = noParen.split(separator: " ").map(String.init)
        guard tokens.count >= 2 else { return nil }
        for splitLen in [2, 1] where tokens.count > splitLen {
            let suffix = tokens.suffix(splitLen).joined(separator: " ")
            if ArtistDatabase.lookup(suffix) != nil {
                let prefix = tokens.dropLast(splitLen).joined(separator: " ")
                if !prefix.isEmpty {
                    return (prefix, ArtistDatabase.canonicalizeYouTubeArtist(suffix))
                }
            }
        }
        return nil
    }

    /// True when the file's name credits an artist and the identified song is credited to a different one. Even an
    /// acoustic match or matching lyrics don't overrule the file's name: a re-upload ("American Wedding" by
    /// Phantechol, a fan channel) sounds and reads exactly like the original, so the file keeps its own name.
    nonisolated static func contradictsFileNamedArtist(fileNamedArtist: String?, candidateArtist: String, source: String) -> Bool {
        guard let named = fileNamedArtist?.trimmingCharacters(in: .whitespacesAndNewlines), !named.isEmpty else { return false }
        return !artistsAgree(named, candidateArtist)
    }

    /// Whether two artist credits name at least one of the same artists ("Frank Ocean" vs "Frank Ocean, André 3000",
    /// or cross-script "周杰倫" vs "Jay Chou" / "아이유" vs "IU").
    nonisolated static func artistsAgree(_ a: String, _ b: String) -> Bool {
        let split: (String) -> [String] = { credit in
            credit.replacingOccurrences(
                of: #"\s*(/|&|,|\+|\bx\b|\bfeat\.?|\bft\.?|\band\b|\bwith\b)\s*"#,
                with: "|",
                options: [.regularExpression, .caseInsensitive]
            ).split(separator: "|").flatMap { rawPart -> [String] in
                let part = String(rawPart).trimmingCharacters(in: .whitespacesAndNewlines)
                let canon = ArtistDatabase.canonicalizeYouTubeArtist(part)
                var forms = [normalize(part).joined(separator: " ")]
                if let hit = ArtistDatabase.lookup(part) {
                    let hitNorm = normalize(hit.canonicalName).joined(separator: " ")
                    if !hitNorm.isEmpty && !forms.contains(hitNorm) {
                        forms.append(hitNorm)
                    }
                }
                let canonNorm = normalize(canon).joined(separator: " ")
                if !canonNorm.isEmpty && !forms.contains(canonNorm) {
                    forms.append(canonNorm)
                }
                return forms
            }.filter { !$0.isEmpty }
        }
        let left = split(a)
        let right = split(b)
        guard !left.isEmpty, !right.isEmpty else { return true }
        for x in left {
            for y in right where x == y || similarity(x, y) >= 0.8 {
                return true
            }
        }
        return false
    }

    /// True when the only evidence for an identification is a catalog search on the file's title, with no artist
    /// from the file, its metadata or a playlist.
    nonisolated static func isTitleOnlyGuess(seedArtist: String, source: String?) -> Bool {
        guard seedArtist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let source else { return false }
        return !Self.isAuthoritativeSource(source)
    }

    nonisolated private static func isGenericTitleHint(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let lower = trimmed.lowercased()
        let genericExact: Set<String> = [
            "audio", "track", "song", "music", "video", "untitled", "unknown",
            "recording", "voice memo", "videoplayback", "download", "clip", "sound"
        ]
        if genericExact.contains(lower) { return true }
        if lower.range(of: #"^(track|audio|song|video|recording|img|dsc|vid|aud|download|copy)[\s_\-#()]*\d*$"#, options: .regularExpression) != nil {
            return true
        }
        // Pure digits or YouTube-style 11-char opaque IDs with no spaces
        if lower.range(of: #"^\d{3,}$"#, options: .regularExpression) != nil { return true }
        if trimmed.count == 11, !trimmed.contains(" "),
           trimmed.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil,
           trimmed.range(of: #"[A-Z]"#, options: .regularExpression) != nil,
           trimmed.range(of: #"[0-9]"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    nonisolated static func shouldAcceptIdentifiedCandidate(
        candidateTitle: String,
        candidateArtist: String,
        candidateSource: String,
        seedTitle: String,
        seedArtist: String,
        bareFileTitle: String,
        isLocalFileImport: Bool = false,
        ignoredChannels: Set<String> = []
    ) -> Bool {
        // The file's own name or tags credit an artist ("frank ocean - american wedding", "C418 - Warmth").
        // Unauthoritative catalog/LRCLIB/acoustic hits credited to another artist must never hijack it —
        // EXCEPT when a catalog (iTunes / Deezer / MusicBrainz / LRCLIB / Shazam) explicitly confirms the
        // exact swapped orientation of an untagged "Song - Artist" file (e.g. "if only you knew - Datfootdive").
        let lowerAcceptSrc = candidateSource.lowercased()
        let isAuthoritativeYTOrPlaylist = Self.isAuthoritativeSource(candidateSource)
            || lowerAcceptSrc.contains("youtube music")
            || lowerAcceptSrc.contains("topic description")
        let cleanCand = Self.stripVersionNoise(candidateTitle, keepVersionTags: false)
        let candTitleNorm = Self.normalize(cleanCand)
        let candArtistNorm = Self.normalize(candidateArtist)
        guard !candTitleNorm.isEmpty else { return false }

        let cleanSeed = Self.stripVersionNoise(seedTitle, keepVersionTags: false)
        let seedTitleNorm = Self.normalize(cleanSeed)
        let seedArtistNorm = Self.normalize(seedArtist)

        let hasCatalogOrAudioConfirmation = isAuthoritativeYTOrPlaylist
            || lowerAcceptSrc.contains("itunes")
            || lowerAcceptSrc.contains("deezer")
            || lowerAcceptSrc.contains("musicbrainz")
            || lowerAcceptSrc.contains("lrclib")
            || lowerAcceptSrc.contains("shazam")
        let isVerifiedSwappedOrientation = hasCatalogOrAudioConfirmation
            && !cleanSeed.isEmpty
            && !seedArtist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && Self.similarity(seedArtist, cleanCand) >= 0.72
            && Self.similarity(cleanSeed, candidateArtist) >= 0.72

        let fileNamedArtist = Self.effectiveFileNamedArtist(
            bareFileName: bareFileTitle,
            ignoredChannels: ignoredChannels
        )
        if !isAuthoritativeYTOrPlaylist && !isVerifiedSwappedOrientation && Self.contradictsFileNamedArtist(fileNamedArtist: fileNamedArtist, candidateArtist: candidateArtist, source: candidateSource) {
            return false
        }

        // Never accept a song whose title is identical to its own artist unless the source file literally said that.
        if candTitleNorm == candArtistNorm, seedTitleNorm != seedArtistNorm {
            return false
        }

        // Never replace a direct artist/band with a derivative Piano Trio / Ensemble / Tribute / Karaoke / Cover act.
        let derivativeMarkers: Set<String> = [
            "piano", "trio", "quartet", "quintet", "ensemble", "orchestra", "symphony",
            "philharmonic", "choir", "tribute", "players", "singers", "lullaby", "babies",
            "karaoke", "backing", "8bit", "chiptune", "musicbox", "cover", "strings", "lofi"
        ]
        let candArtToks = Set(candArtistNorm)
        let allowedMarkers = Set(Self.normalize(seedArtist)).union(Self.normalize(seedTitle)).union(Self.normalize(bareFileTitle))
        if !candArtToks.subtracting(allowedMarkers).intersection(derivativeMarkers).isEmpty {
            return false
        }

        let seedLooksReal = !cleanSeed.isEmpty && !Self.isGenericTitleHint(cleanSeed) && !Self.isGenericTitleHint(bareFileTitle)
        if seedLooksReal && !isVerifiedSwappedOrientation {
            let titleMatch = Self.similarity(cleanSeed, cleanCand)
            // Never allow the artist name from "Song - Artist" to replace the actual song title.
            if !seedArtist.isEmpty, Self.similarity(seedArtist, cleanCand) >= 0.85, titleMatch < 0.35 {
                return false
            }

            let cleanSeedA = seedArtist.trimmingCharacters(in: .whitespacesAndNewlines)
            let seedHasExplicitArtist = !cleanSeedA.isEmpty
                && !ArtistDatabase.isUnknownArtistPlaceholder(cleanSeedA)
                && cleanSeedA.lowercased() != "various artists"
                && !ArtistDatabase.isJunkArtistString(cleanSeedA)
                && !ArtistDatabase.looksLikeUploaderChannel(cleanSeedA, customIgnoredChannels: ignoredChannels)
            let isLRCLIBOrYTCard = lowerAcceptSrc.contains("lrclib") || lowerAcceptSrc.contains("youtube music info")
            if (!isAuthoritativeYTOrPlaylist || isLRCLIBOrYTCard),
               seedHasExplicitArtist,
               (isLocalFileImport || isLRCLIBOrYTCard || ArtistDatabase.lookup(cleanSeedA) != nil),
               !Self.artistsAgree(cleanSeedA, candidateArtist) {
                return false
            }

            let isWeakOrHeuristicGuess = lowerAcceptSrc.contains("heard lyrics")
                || lowerAcceptSrc.contains("genius")
                || lowerAcceptSrc.contains("lyrics search")
                || lowerAcceptSrc.contains("shazam")
                || lowerAcceptSrc.contains("lrclib")
            // A fan upload whose title hides the song name ("Take your heart AMV") may identify a different name,
            // whereas normal songs and real local files must stay aligned with their track title.
            if !isAuthoritativeYTOrPlaylist && !Self.isTitleHidingFanUpload(bareFileTitle) {
                if isLocalFileImport && titleMatch < 0.55 {
                    return false
                }
                if isWeakOrHeuristicGuess && titleMatch < 0.45 {
                    return false
                }
            }
        }
        return true
    }

    /// Checks Apple iTunes + Deezer artist directories for both sides of an untagged local `"A - B"` file.
    /// If `candidateTitle` is a verified artist and `candidateArtist` is not, returns the corrected `(title, artist)`.
    nonisolated private static func resolveAmbiguousLocalArtistOrientation(
        candidateTitle: String,
        candidateArtist: String
    ) async -> (title: String, artist: String)? {
        async let titleAsArtistScore = catalogArtistMatchScore(for: candidateTitle)
        async let artistAsArtistScore = catalogArtistMatchScore(for: candidateArtist)
        let (tScore, aScore) = await (titleAsArtistScore, artistAsArtistScore)
        // Require strong multi-catalog or fan-backed artist evidence before flipping "Artist - Title"
        // so a single zero-fan iTunes stub artist sharing a song title cannot invert a real track.
        if tScore >= 3 && aScore == 0 {
            return (title: candidateArtist, artist: candidateTitle)
        }
        if tScore >= 4 && aScore <= 1 {
            return (title: candidateArtist, artist: candidateTitle)
        }
        return nil
    }

    nonisolated private static func catalogArtistMatchScore(for rawName: String) async -> Int {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetKey = ArtistDatabase.normalizeLookupKey(trimmed)
        guard targetKey.count >= 2,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return 0
        }

        async let itunesHit: Int = {
            guard let url = URL(string: "https://itunes.apple.com/search?term=\(encoded)&media=music&entity=musicArtist&limit=6") else {
                return 0
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 4.0
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = root["results"] as? [[String: Any]] else {
                return 0
            }
            for row in rows {
                if let name = row["artistName"] as? String,
                   ArtistDatabase.normalizeLookupKey(name) == targetKey {
                    return 2
                }
            }
            return 0
        }()

        async let deezerHit: Int = {
            guard let url = URL(string: "https://api.deezer.com/search/artist?q=\(encoded)&limit=6") else {
                return 0
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 4.0
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = root["data"] as? [[String: Any]] else {
                return 0
            }
            for row in rows {
                if let name = row["name"] as? String,
                   ArtistDatabase.normalizeLookupKey(name) == targetKey {
                    let fans = (row["nb_fan"] as? NSNumber)?.intValue ?? 0
                    return fans >= 50 ? 3 : 2
                }
            }
            return 0
        }()

        let (i, d) = await (itunesHit, deezerHit)
        return i + d
    }

    private func acceptCandidateSong(
        _ candidate: IdentifiedSong,
        seedTitle: String,
        seedArtist: String,
        relativePath: String,
        bareFileTitle: String,
        isLocalFileImport: Bool = false
    ) -> Bool {
        guard Self.shouldAcceptIdentifiedCandidate(
            candidateTitle: candidate.title,
            candidateArtist: candidate.artist,
            candidateSource: candidate.source,
            seedTitle: seedTitle,
            seedArtist: seedArtist,
            bareFileTitle: bareFileTitle,
            isLocalFileImport: isLocalFileImport,
            ignoredChannels: ListeningWrappedService.shared.ignoredChannels
        ) else {
            return false
        }

        let cleanCand = Self.stripVersionNoise(candidate.title, keepVersionTags: false)
        let cleanSeed = Self.stripVersionNoise(seedTitle, keepVersionTags: false)
        let seedLooksReal = !cleanSeed.isEmpty && !Self.isGenericTitleHint(cleanSeed) && !Self.isGenericTitleHint(bareFileTitle)
        if seedLooksReal {
            let titleMatch = max(
                Self.similarity(cleanSeed, cleanCand),
                Self.similarity(seedArtist, cleanCand) >= 0.72 && Self.similarity(cleanSeed, candidate.artist) >= 0.72 ? 1.0 : 0.0
            )
            // Anti-duplicate guard: refuse to copy an existing library track's song title onto a differently-named file.
            for other in MediaManager.shared.items where other.relativePath != relativePath {
                let custom = MediaManager.shared.customMetadata(forRelativePath: other.relativePath)
                let otherTitle = custom?.title ?? other.displayTitle
                let cleanOther = Self.stripVersionNoise(otherTitle, keepVersionTags: false)
                guard !cleanOther.isEmpty else { continue }
                if Self.similarity(cleanOther, cleanCand) >= 0.90, titleMatch < 0.50 {
                    return false
                }
            }
        }
        return true
    }

    /// Works out the real title/artist/album/cover for a file. Returns nil when the sources don't agree
    /// (the caller then keeps the original title rather than guessing).
    private func identify(
        fileURL: URL,
        hintTitle: String,
        hintArtist: String,
        durationSeconds: Double?,
        sourceVideoID: String?,
        sourcePlatform: ExternalPlaylistPlatform?,
        fileParsed: ArtistDatabase.ParsedTrackHints? = nil,
        alternateFileParsed: ArtistDatabase.ParsedTrackHints? = nil,
        prefetchedYTCards: [Candidate]? = nil
    ) async -> IdentifiedSong? {
        // --- Gather "what it claims to be" ---------------------------------------------------
        var claims: [Candidate] = []
        var seenClaimKeys = Set<String>()
        func appendUniqueClaim(_ c: Candidate) {
            let cleanT = c.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanA = c.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanT.isEmpty else { return }
            let key = Self.normalize(cleanT).joined(separator: " ") + "::" + Self.normalize(cleanA).joined(separator: " ") + "::" + c.sourceName
            guard seenClaimKeys.insert(key).inserted else { return }
            claims.append(Candidate(
                title: cleanT,
                artist: cleanA,
                album: c.album,
                genre: c.genre,
                isrc: c.isrc,
                artworkURL: c.artworkURL,
                durationSeconds: c.durationSeconds,
                sourceName: c.sourceName
            ))
        }

        // 1) Spotify / Apple Music playlists carry exact catalog titles & artists.
        if sourcePlatform == .spotify || sourcePlatform == .appleMusic,
           !hintTitle.isEmpty, !hintArtist.isEmpty {
            appendUniqueClaim(Candidate(
                title: Self.stripVersionNoise(hintTitle, keepVersionTags: true),
                artist: hintArtist,
                sourceName: "\(sourcePlatform?.rawValue ?? "Playlist") playlist"
            ))
        }

        // 2) YouTube's own "Music" box, Art-Track metadata ("Provided to YouTube by..."), & video details.
        let ytCards: [Candidate]
        if let prefetchedYTCards {
            ytCards = prefetchedYTCards
        } else if let videoID = sourceVideoID, !videoID.isEmpty {
            ytCards = await Self.youtubeMusicCardsInVideo(videoID: videoID)
        } else {
            ytCards = []
        }
        for card in ytCards where card.sourceName != "YouTube Description" {
            appendUniqueClaim(card)
        }

        // 3) Structured track & file candidates (trust embedded ID3 artist tags on local files; use YouTube
        //    upload rules only when identifying a YouTube video/playlist item).
        let isLocalFileImport = (sourceVideoID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && sourcePlatform == nil
        let ytDetails = isLocalFileImport
            ? ArtistDatabase.sanitizeLocalFileTrackDetails(
                rawTitle: hintTitle,
                rawArtistTag: hintArtist.isEmpty ? nil : hintArtist,
                fileName: fileURL.lastPathComponent,
                ignoredChannels: ListeningWrappedService.shared.ignoredChannels
            )
            : ArtistDatabase.sanitizeYouTubeTrackDetails(
                rawTitle: hintTitle,
                rawAuthor: hintArtist.isEmpty ? nil : hintArtist
            )
        let cleanedArtist = ytDetails.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        for (idx, cand) in ytDetails.candidates.enumerated() {
            let cleanT = Self.stripVersionNoise(cand.title, keepVersionTags: true)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanT.isEmpty else { continue }
            if let a = cand.artist, !a.isEmpty {
                let src = idx == 0 ? (isLocalFileImport ? "File tags" : "Video title") : "Alternate orientation"
                appendUniqueClaim(Candidate(title: cleanT, artist: a, sourceName: src))
            }
        }

        // 3b) Direct bare-filename claim if it differs from video metadata.
        if let altFile = alternateFileParsed, !altFile.songTitle.isEmpty {
            let bareClean = Self.stripVersionNoise(altFile.songTitle, keepVersionTags: true)
            let bareA = altFile.artistHint ?? cleanedArtist
            if !bareA.isEmpty {
                appendUniqueClaim(Candidate(
                    title: bareClean,
                    artist: bareA,
                    sourceName: "File name"
                ))
            }
        }

        // 3b-bis) Raw "Song / Artist" description regex lines run after explicit title claims so they cannot
        // override a video's actual title/artist when Fan/Mixer descriptions cite a different track.
        for card in ytCards where card.sourceName == "YouTube Description" {
            appendUniqueClaim(card)
        }

        // 3c) Concatenated catalog artist at the end of a title without a separator.
        let cleanedTitle = Self.stripVersionNoise(ytDetails.title, keepVersionTags: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanedArtist.isEmpty, let split = Self.splitTrailingCatalogArtist(cleanedTitle) {
            appendUniqueClaim(Candidate(title: split.title, artist: split.artist, sourceName: "Catalog artist split"))
        }

        // 3d) Alternate orientation fallback ("Artist - Song" <-> "Song - Artist").
        if let pair = fileParsed?.alternatePair ?? alternateFileParsed?.alternatePair {
            let cleanAltSong = Self.stripVersionNoise(pair.song, keepVersionTags: true)
            appendUniqueClaim(Candidate(title: cleanAltSong, artist: pair.artist, sourceName: "Alternate orientation"))
        }

        // 3e) Title-only candidates LAST (never run blind title-only lookups when a local file already credits an artist).
        let skipTitleOnlyForLocalArtist = isLocalFileImport && !cleanedArtist.isEmpty
        if !skipTitleOnlyForLocalArtist {
            for cand in ytDetails.candidates where cand.artist == nil {
                let cleanT = Self.stripVersionNoise(cand.title, keepVersionTags: false)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanT.isEmpty {
                    appendUniqueClaim(Candidate(title: cleanT, artist: "", sourceName: "Video title (title only)"))
                }
            }
        }

        // --- Confirm each claim against catalogs, strongest claim first -----------------------
        for claim in claims {
            if let confirmed = await confirm(claim, localDuration: durationSeconds) {
                return confirmed
            }
        }

        // A trusted claim that no catalog knows (indie/unreleased) is still better than a video title,
        // but only if it came from the playlist or YouTube's Music box, never from a cleaned-up title or description regex.
        if let trusted = claims.first(where: {
            !$0.artist.isEmpty
                && !$0.sourceName.hasPrefix("Video title")
                && $0.sourceName != "File name"
                && $0.sourceName != "File tags"
                && $0.sourceName != "Alternate orientation"
                && $0.sourceName != "Catalog artist split"
                && $0.sourceName != "YouTube Description"
        }) {
            return IdentifiedSong(
                title: trusted.title,
                artist: trusted.artist,
                album: trusted.album,
                genre: trusted.genre,
                isrc: trusted.isrc,
                artworkURL: trusted.artworkURL,
                durationSeconds: trusted.durationSeconds,
                source: trusted.sourceName
            )
        }

        // --- Optional audio engines (Shazam runs in runFullIdentification with seed hints, duration, & Whisper guards) ---
        for engine in engines where !disabledEngineNames.contains(engine.name) && !(engine is ShazamFingerprintEngine) {
            switch await engine.recognize(fileURL: fileURL, durationHint: durationSeconds) {
            case .match(let song):
                return song
            case .noMatch:
                continue
            case .unavailable(let reason):
                disabledEngineNames.insert(engine.name)
                engineUnavailableReason = "\(engine.name): \(reason)"
            }
        }

        // --- Last resort: existing multi-source scorer, strict thresholds -------------------------
        let verification = await TrackVerificationService.verifyTrack(
            rawTitle: hintTitle,
            rawArtist: hintArtist.isEmpty ? nil : hintArtist,
            localDuration: durationSeconds,
            sourceVideoID: sourceVideoID
        )
        guard let best = verification.candidates.first, best.score >= 85 else { return nil }
        if (cleanedArtist.isEmpty || isLocalFileImport) && best.durationSeconds == nil {
            return nil
        }
        if isLocalFileImport && cleanedArtist.isEmpty && durationSeconds == nil {
            return nil
        }
        if isLocalFileImport && !cleanedArtist.isEmpty && !Self.artistsAgree(cleanedArtist, best.artistName) {
            return nil
        }
        if isLocalFileImport, !Self.isGenericTitleHint(hintTitle) {
            let tSim = Self.similarity(
                Self.stripVersionNoise(hintTitle, keepVersionTags: false),
                Self.stripVersionNoise(best.trackTitle, keepVersionTags: false)
            )
            if tSim < 0.70 { return nil }
        }
        if let local = durationSeconds, let remote = best.durationSeconds, abs(local - remote) > Self.durationTolerance + 2 {
            return nil
        }
        return IdentifiedSong(
            title: best.trackTitle,
            artist: best.artistName,
            album: best.albumName,
            genre: best.genre,
            isrc: nil,
            artworkURL: best.artworkURL.map(Self.upscaledArtworkURL),
            durationSeconds: best.durationSeconds,
            source: best.sources.joined(separator: " + ")
        )
    }

    /// A claim is confirmed when a catalog (iTunes, Deezer, or MusicBrainz) or an exact LRCLIB lyrics entry
    /// has the same title + artist and — when we know the file length — the same length.
    private func confirm(_ claim: Candidate, localDuration: Double?) async -> IdentifiedSong? {
        // Title-only claims (Rule 4): check LRCLIB within 3 s before falling back to open-ended iTunes/Deezer guesses.
        if claim.artist.isEmpty,
           claim.sourceName == "Video title (title only)",
           let duration = localDuration,
           !Self.isGenericTitleHint(claim.title) {
            if let lrc = await Self.lrclibTitleMatch(title: claim.title, duration: duration) {
                let enriched = Candidate(title: lrc.title, artist: lrc.artist, sourceName: claim.sourceName)
                async let eItunesTask = Self.itunesMatch(for: enriched, localDuration: localDuration)
                async let eDeezerTask = Self.deezerMatch(for: enriched, localDuration: localDuration)
                let (eItunes, eDeezer) = await (eItunesTask, eDeezerTask)
                if let hit = eItunes {
                    return Self.merge(claim: claim, catalog: Candidate(
                        title: lrc.title, artist: lrc.artist, album: hit.album, genre: hit.genre,
                        isrc: hit.isrc, artworkURL: hit.artworkURL, durationSeconds: lrc.durationSeconds ?? hit.durationSeconds,
                        sourceName: hit.sourceName
                    ), catalogName: "LRCLIB + iTunes")
                }
                if let hit = eDeezer {
                    return Self.merge(claim: claim, catalog: Candidate(
                        title: lrc.title, artist: lrc.artist, album: hit.album, genre: hit.genre,
                        isrc: hit.isrc, artworkURL: hit.artworkURL, durationSeconds: lrc.durationSeconds ?? hit.durationSeconds,
                        sourceName: hit.sourceName
                    ), catalogName: "LRCLIB + Deezer")
                }
                return Self.merge(claim: claim, catalog: lrc, catalogName: "LRCLIB")
            }
            return nil
        }

        async let itunesTask = Self.itunesMatchScored(for: claim, localDuration: localDuration)
        async let deezerTask = Self.deezerMatchScored(for: claim, localDuration: localDuration)
        let (itunesHit, deezerHit) = await (itunesTask, deezerTask)

        if let itunesHit, let deezerHit {
            if deezerHit.score > itunesHit.score + 0.04 {
                return Self.merge(claim: claim, catalog: deezerHit.hit, catalogName: "Deezer")
            }
            return Self.merge(claim: claim, catalog: itunesHit.hit, catalogName: "iTunes")
        }
        if let itunesHit {
            return Self.merge(claim: claim, catalog: itunesHit.hit, catalogName: "iTunes")
        }
        if let deezerHit {
            return Self.merge(claim: claim, catalog: deezerHit.hit, catalogName: "Deezer")
        }
        if let hit = await musicBrainzMatch(for: claim, localDuration: localDuration) {
            return Self.merge(claim: claim, catalog: hit, catalogName: "MusicBrainz")
        }
        if let duration = localDuration {
            if !claim.artist.isEmpty,
               let lrc = await Self.lrclibExact(title: claim.title, artist: claim.artist, duration: duration) {
                return Self.merge(claim: claim, catalog: lrc, catalogName: "LRCLIB")
            }
            if claim.artist.isEmpty,
               !Self.isGenericTitleHint(claim.title),
               let lrc = await Self.lrclibTitleMatch(title: claim.title, duration: duration) {
                let enriched = Candidate(title: lrc.title, artist: lrc.artist, sourceName: claim.sourceName)
                async let eItunesTask = Self.itunesMatch(for: enriched, localDuration: localDuration)
                async let eDeezerTask = Self.deezerMatch(for: enriched, localDuration: localDuration)
                let (eItunes, eDeezer) = await (eItunesTask, eDeezerTask)
                if let hit = eItunes {
                    return Self.merge(claim: claim, catalog: hit, catalogName: "LRCLIB + iTunes")
                }
                if let hit = eDeezer {
                    return Self.merge(claim: claim, catalog: hit, catalogName: "LRCLIB + Deezer")
                }
                return Self.merge(claim: claim, catalog: lrc, catalogName: "LRCLIB")
            }
        }
        return nil
    }

    private static func merge(claim: Candidate, catalog: Candidate, catalogName: String) -> IdentifiedSong {
        IdentifiedSong(
            // Catalog spelling/capitalisation wins (it's what lyrics sites index).
            title: catalog.title,
            artist: catalog.artist,
            album: catalog.album ?? claim.album,
            genre: catalog.genre ?? claim.genre,
            isrc: catalog.isrc ?? claim.isrc,
            artworkURL: (catalog.artworkURL ?? claim.artworkURL).map(upscaledArtworkURL),
            durationSeconds: catalog.durationSeconds ?? claim.durationSeconds,
            source: "\(claim.sourceName) + \(catalogName)"
        )
    }

    // MARK: - Source: YouTube "Music" box + Official Art Track / Video Credits

    /// Reads all tracks listed in YouTube's "Music" section plus official Art Track & video description credits.
    private static func youtubeMusicCardsInVideo(videoID: String) async -> [Candidate] {
        await fetchYouTubeVideoMetadata(videoID: videoID).cards
    }

    /// Queries YouTube `/next` and `/player` concurrently so track title, artist, album, artwork, and caption language
    /// come straight from YouTube's Music box, `- Topic` Art Track blocks, and description credits.
    private static func fetchYouTubeVideoMetadata(videoID: String) async -> (cards: [Candidate], languageCode: String?, thumbnailURL: URL?) {
        async let nextCardsTask = fetchYouTubeNextCards(videoID: videoID)
        async let playerTask = fetchYouTubePlayerArtTrack(videoID: videoID)
        let (nextCards, playerInfo) = await (nextCardsTask, playerTask)

        var combined: [Candidate] = []
        var seen = Set<String>()
        for cand in (nextCards + playerInfo.cards) {
            let key = "\(normalize(cand.title).joined(separator: " "))|\(normalize(cand.artist).joined(separator: " "))"
            if seen.insert(key).inserted {
                combined.append(cand)
            }
        }
        // Keep original order within each tier: cards with explicit albums come before albumless entries.
        let withAlbum = combined.filter { !($0.album?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
        let withoutAlbum = combined.filter { ($0.album?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
        let fallbackThumb = URL(string: "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg")
        return (withAlbum + withoutAlbum, playerInfo.languageCode, playerInfo.thumbnailURL ?? fallbackThumb)
    }

    private static func fetchYouTubeNextCards(videoID: String) async -> [Candidate] {
        await fetchYouTubeNextMusicAndBadge(videoID: videoID).cards
    }

    private static func fetchYouTubeNextMusicAndBadge(videoID: String) async -> (cards: [Candidate], isOfficialArtistChannel: Bool) {
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/next?prettyPrint=false") else {
            return ([], false)
        }
        let body: [String: Any] = [
            "videoId": videoID,
            "context": ["client": ["clientName": "WEB", "clientVersion": "2.20250220.01.00", "hl": "en", "gl": "US"]]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return ([], false) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = bodyData
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(WebMediaDownloader.browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("1", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue("2.20250220.01.00", forHTTPHeaderField: "X-YouTube-Client-Version")
        if let cookies = await BrowserYouTubeResolver.youtubeCookieHeader(timeoutSeconds: 0.4) {
            request.setValue(cookies, forHTTPHeaderField: "Cookie")
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            return ([], false)
        }
        return (parseYouTubeMusicCards(json), hasOfficialArtistBadge(in: json))
    }

    nonisolated static func hasOfficialArtistBadge(in json: Any) -> Bool {
        var found = false
        func walk(_ node: Any, depth: Int) {
            guard !found, depth < 35 else { return }
            if let dict = node as? [String: Any] {
                if let badge = dict["metadataBadgeRenderer"] as? [String: Any] {
                    if let icon = badge["icon"] as? [String: Any],
                       (icon["iconType"] as? String) == "OFFICIAL_ARTIST_BADGE" {
                        found = true
                        return
                    }
                    if (badge["style"] as? String) == "BADGE_STYLE_TYPE_OFFICIAL_ARTIST" {
                        found = true
                        return
                    }
                    if let tip = badge["tooltip"] as? String,
                       tip.localizedCaseInsensitiveContains("Official Artist Channel") {
                        found = true
                        return
                    }
                }
                for val in dict.values { walk(val, depth: depth + 1) }
            } else if let arr = node as? [Any] {
                for val in arr { walk(val, depth: depth + 1) }
            }
        }
        walk(json, depth: 0)
        return found
    }

    private static func fetchYouTubePlayerArtTrack(videoID: String) async -> (cards: [Candidate], languageCode: String?, thumbnailURL: URL?) {
        guard let apiURL = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false") else {
            return ([], nil, nil)
        }
        let body: [String: Any] = [
            "videoId": videoID,
            "context": [
                "client": [
                    "clientName": "IOS",
                    "clientVersion": YouTubeStreamResolver.iosClientVersion,
                    "deviceMake": "Apple",
                    "deviceModel": "iPhone16,2",
                    "osName": "iPhone",
                    "osVersion": "18.3.2",
                    "hl": "en",
                    "gl": "US"
                ]
            ],
            "contentCheckOk": true,
            "racyCheckOk": true
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            return ([], nil, nil)
        }
        var req = URLRequest(url: apiURL)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(YouTubeStreamResolver.iosClientUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        req.setValue("5", forHTTPHeaderField: "X-YouTube-Client-Name")
        req.setValue(YouTubeStreamResolver.iosClientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        if let cookies = await BrowserYouTubeResolver.youtubeCookieHeader() {
            req.setValue(cookies, forHTTPHeaderField: "Cookie")
        }

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ([], nil, nil)
        }

        var langCode: String?
        if let captions = dict["captions"] as? [String: Any],
           let list = captions["playerCaptionsTracklistRenderer"] as? [String: Any],
           let tracks = list["captionTracks"] as? [[String: Any]] {
            // Auto-generated ASR captions reflect actual sung/spoken audio language, whereas a single/first
            // community track is often a fan translation (ar, zh, it, de, en) rather than the audio language.
            if let asr = tracks.first(where: { ($0["kind"] as? String) == "asr" }),
               let code = (asr["languageCode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !code.isEmpty {
                langCode = code
            }
        }

        guard let videoDetails = dict["videoDetails"] as? [String: Any] else {
            return ([], langCode, nil)
        }
        let vdTitle = (videoDetails["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let vdAuthor = (videoDetails["author"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let vdDur = (videoDetails["lengthSeconds"] as? String).flatMap { Double($0) }
        let desc = (videoDetails["shortDescription"] as? String) ?? ""
        let artURL: URL? = {
            if let thumb = videoDetails["thumbnail"] as? [String: Any],
               let thumbs = thumb["thumbnails"] as? [[String: Any]],
               let lastStr = thumbs.last?["url"] as? String,
               let parsed = URL(string: lastStr) {
                return parsed
            }
            return URL(string: "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg")
        }()

        var cards: [Candidate] = []
        let lines = desc
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        // 1) Official "- Topic" / Distributor Art Track description:
        //    "Provided to YouTube by ..."
        //    "<Song Title> · <Artist Name>"
        //    "<Album Title>"
        if desc.contains("Provided to YouTube by") || vdAuthor.localizedCaseInsensitiveContains("- Topic") {
            if let dotIdx = lines.firstIndex(where: { $0.contains(" · ") }) {
                let parts = lines[dotIdx].components(separatedBy: " · ")
                let songPart = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let artistPart = (parts.count >= 2 ? parts[1] : vdAuthor.replacingOccurrences(of: #"(?i)\s*-\s*topic$"#, with: "", options: .regularExpression))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                var albumPart: String?
                if dotIdx + 1 < lines.count {
                    let nextLine = lines[dotIdx + 1]
                    let lowerNext = nextLine.lowercased()
                    let isMetaLine = nextLine.hasPrefix("℗")
                        || nextLine.hasPrefix("©")
                        || lowerNext.hasPrefix("released on:")
                        || lowerNext.hasPrefix("provided to youtube")
                        || lowerNext.hasPrefix("auto-generated")
                        || lowerNext.hasPrefix("http")
                        || nextLine.contains(":")
                    if !isMetaLine && nextLine.count <= 90 {
                        albumPart = nextLine
                    }
                }
                if !songPart.isEmpty && !artistPart.isEmpty {
                    cards.append(Candidate(
                        title: songPart,
                        artist: ArtistDatabase.canonicalizeSingle(artistPart),
                        album: albumPart,
                        artworkURL: artURL,
                        durationSeconds: vdDur,
                        sourceName: "YouTube Art Track"
                    ))
                }
            }
        }

        // 2) Structured "Song / Artist / Album" lines inside normal video descriptions.
        var descSong: String?
        var descArtist: String?
        var descAlbum: String?
        for line in lines {
            if let r = line.range(of: #"(?i)^(song|track|title)\s*[:\-]\s*(.+)$"#, options: .regularExpression) {
                let val = String(line[r]).replacingOccurrences(of: #"(?i)^(song|track|title)\s*[:\-]\s*"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
                if descSong == nil && !val.isEmpty { descSong = val }
            } else if let r = line.range(of: #"(?i)^artist\s*[:\-]\s*(.+)$"#, options: .regularExpression) {
                let val = String(line[r]).replacingOccurrences(of: #"(?i)^artist\s*[:\-]\s*"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
                if descArtist == nil && !val.isEmpty { descArtist = val }
            } else if let r = line.range(of: #"(?i)^album\s*[:\-]\s*(.+)$"#, options: .regularExpression) {
                let val = String(line[r]).replacingOccurrences(of: #"(?i)^album\s*[:\-]\s*"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
                if descAlbum == nil && !val.isEmpty { descAlbum = val }
            }
        }
        if let descSong, let descArtist {
            cards.append(Candidate(
                title: descSong,
                artist: ArtistDatabase.canonicalizeSingle(descArtist),
                album: descAlbum,
                artworkURL: artURL,
                durationSeconds: vdDur,
                sourceName: "YouTube Description"
            ))
        } else if vdAuthor.localizedCaseInsensitiveContains("- Topic"), !vdTitle.isEmpty {
            let cleanTopicArtist = vdAuthor
                .replacingOccurrences(of: #"(?i)\s*-\s*topic$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTopicArtist.isEmpty && !ArtistDatabase.isJunkArtistString(cleanTopicArtist) {
                cards.append(Candidate(
                    title: stripVersionNoise(vdTitle, keepVersionTags: true),
                    artist: ArtistDatabase.canonicalizeSingle(cleanTopicArtist),
                    album: descAlbum,
                    artworkURL: artURL,
                    durationSeconds: vdDur,
                    sourceName: "YouTube Art Track"
                ))
            }
        }

        // Infer non-English language if description/title contains CJK script even without captions.
        if langCode == nil && containsCJKOrKanaOrHangul("\(vdTitle) \(desc.prefix(300))") {
            let joinedSample = "\(vdTitle) \(desc.prefix(300))"
            let hasKana = joinedSample.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
            let hasHangul = joinedSample.unicodeScalars.contains { (0xAC00...0xD7AF).contains($0.value) }
            if hasKana { langCode = "ja" }
            else if hasHangul { langCode = "ko" }
        }

        return (cards, langCode, artURL)
    }

    /// Handles both layouts YouTube has used: `videoAttributeViewModel` cards (title = song,
    /// subtitle = artist, secondarySubtitle = album) and older `infoRowRenderer` rows (SONG / ARTIST / ALBUM).
    nonisolated static func parseYouTubeMusicCards(_ json: Any) -> [Candidate] {
        var attributeCards: [[String: Any]] = []
        var infoRows: [(label: String, value: String)] = []

        func text(_ any: Any?) -> String? {
            if let s = any as? String { return s }
            guard let d = any as? [String: Any] else { return nil }
            if let s = d["simpleText"] as? String { return s }
            if let s = d["content"] as? String { return s }
            if let runs = d["runs"] as? [[String: Any]] {
                let joined = runs.compactMap { $0["text"] as? String }.joined()
                return joined.isEmpty ? nil : joined
            }
            return nil
        }

        func walk(_ node: Any, depth: Int) {
            guard depth < 60 else { return }
            if let dict = node as? [String: Any] {
                if let card = dict["videoAttributeViewModel"] as? [String: Any] {
                    attributeCards.append(card)
                }
                if let row = dict["infoRowRenderer"] as? [String: Any],
                   let label = text(row["title"]),
                   let value = text(row["defaultMetadata"]) ?? text(row["expandedMetadata"]) {
                    infoRows.append((label.uppercased(), value))
                }
                for value in dict.values { walk(value, depth: depth + 1) }
            } else if let array = node as? [Any] {
                for value in array { walk(value, depth: depth + 1) }
            }
        }
        walk(json, depth: 0)

        var results: [Candidate] = []
        let bioPattern = #"(?i)\(born\s|\b\d{4}\s*[–\-]\s*(?:\d{4}|present)\b|\b(?:singer-songwriter|singer|songwriter|musician|record producer|hip-hop producer|producer|rapper|recording artist|vocalist|composer|actor|actress|author|youtuber)\b"#
        for card in attributeCards {
            guard let rawCardTitle = text(card["title"]), !rawCardTitle.isEmpty,
                  let artist = text(card["subtitle"]), !artist.isEmpty else { continue }
            let rawAlbum = text(card["secondarySubtitle"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            let album = (rawAlbum?.isEmpty == false) ? rawAlbum : nil

            // Reject YouTube Knowledge Graph people/bio cards ("Karol G" / "Colombian singer-songwriter (born 1991)")
            if album == nil && artist.range(of: bioPattern, options: .regularExpression) != nil {
                continue
            }

            // Clean cards where YouTube echoes "Artist - Song [Official Audio]" inside card title (e.g. Nujabes).
            var cleanTitle = stripVersionNoise(rawCardTitle, keepVersionTags: true)
            let normArtist = normalize(artist)
            for sep in [" - ", " — ", " – "] {
                if let range = cleanTitle.range(of: sep) {
                    let left = String(cleanTitle[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let right = String(cleanTitle[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !right.isEmpty && !normArtist.isEmpty && normalize(left) == normArtist {
                        cleanTitle = stripVersionNoise(right, keepVersionTags: true)
                        break
                    }
                }
            }
            guard !cleanTitle.isEmpty else { continue }

            var artURL: URL?
            if let image = card["image"] as? [String: Any],
               let sources = (image["sources"] as? [[String: Any]]) ?? ((image["image"] as? [String: Any])?["sources"] as? [[String: Any]]),
               let urlString = sources.last?["url"] as? String {
                artURL = URL(string: urlString)
            }
            results.append(Candidate(
                title: cleanTitle,
                artist: artist,
                album: album,
                artworkURL: artURL,
                sourceName: "YouTube Music info"
            ))
        }
        let withAlbum = results.filter { !($0.album?.isEmpty ?? true) }
        let withoutAlbum = results.filter { ($0.album?.isEmpty ?? true) }
        if !withAlbum.isEmpty || !withoutAlbum.isEmpty {
            return withAlbum + withoutAlbum
        }

        // Scan each carouselLockupRenderer separately first so multi-card Music sections don't bleed rows across cards.
        var lockupCards: [Candidate] = []
        func collectLockups(_ node: Any, depth: Int) {
            guard depth < 60 else { return }
            if let dict = node as? [String: Any] {
                if let rows = (dict["carouselLockupRenderer"] as? [String: Any])?["infoRows"] as? [[String: Any]] {
                    var localRows: [(label: String, value: String)] = []
                    for rowWrap in rows {
                        if let row = rowWrap["infoRowRenderer"] as? [String: Any],
                           let label = text(row["title"]),
                           let value = text(row["defaultMetadata"]) ?? text(row["expandedMetadata"]) {
                            localRows.append((label.uppercased(), value))
                        }
                    }
                    if let song = localRows.first(where: { $0.label == "SONG" || $0.label == "TITLE" })?.value,
                       let artist = localRows.first(where: { $0.label == "ARTIST" || $0.label == "ARTISTS" })?.value,
                       !song.isEmpty, !artist.isEmpty {
                        lockupCards.append(Candidate(
                            title: song,
                            artist: artist,
                            album: localRows.first(where: { $0.label == "ALBUM" })?.value,
                            sourceName: "YouTube Music info"
                        ))
                    }
                }
                for val in dict.values { collectLockups(val, depth: depth + 1) }
            } else if let arr = node as? [Any] {
                for val in arr { collectLockups(val, depth: depth + 1) }
            }
        }
        collectLockups(json, depth: 0)
        if !lockupCards.isEmpty {
            return lockupCards
        }

        let song = infoRows.first(where: { $0.label == "SONG" })?.value
        let artist = infoRows.first(where: { $0.label == "ARTIST" || $0.label == "ARTISTS" })?.value
        if let song, let artist, !song.isEmpty, !artist.isEmpty {
            return [Candidate(
                title: song,
                artist: artist,
                album: infoRows.first(where: { $0.label == "ALBUM" })?.value,
                sourceName: "YouTube Music info"
            )]
        }
        return []
    }

    // MARK: - Catalog: iTunes

    private static func itunesMatch(for claim: Candidate, localDuration: Double?) async -> Candidate? {
        await itunesMatchScored(for: claim, localDuration: localDuration)?.hit
    }

    nonisolated private static func fetchITunesStorefrontMatch(
        term: String,
        country: String,
        resultLimit: String,
        claim: Candidate,
        localDuration: Double?
    ) async -> (score: Double, hit: Candidate)? {
        var comps = URLComponents(string: "https://itunes.apple.com/search")
        comps?.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "country", value: country),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: resultLimit)
        ]
        guard let url = comps?.url,
              let json = await fetchJSON(url),
              let rows = json["results"] as? [[String: Any]] else { return nil }

        var localBest: (score: Double, hit: Candidate)?
        for row in rows {
            guard let title = row["trackName"] as? String,
                  let artist = row["artistName"] as? String else { continue }
            let duration = (row["trackTimeMillis"] as? NSNumber).map { $0.doubleValue / 1000.0 }
            let candAlbum = row["collectionName"] as? String
            guard let score = matchScore(claim: claim, title: title, artist: artist, duration: duration, localDuration: localDuration, album: candAlbum) else {
                continue
            }
            let hit = Candidate(
                title: title,
                artist: artist,
                album: candAlbum,
                genre: row["primaryGenreName"] as? String,
                artworkURL: (row["artworkUrl100"] as? String).flatMap { URL(string: $0) },
                durationSeconds: duration,
                sourceName: "iTunes"
            )
            if localBest == nil || score > localBest!.score { localBest = (score, hit) }
        }
        return localBest
    }

    private static func itunesMatchScored(for claim: Candidate, localDuration: Double?) async -> (score: Double, hit: Candidate)? {
        let term = [claim.artist, stripVersionNoise(claim.title, keepVersionTags: false)]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let resultLimit = claim.artist.isEmpty ? "25" : "15"
        let hasCJKOrKanaOrHangul = Self.containsCJKOrKanaOrHangul(claim.title + " " + claim.artist)
        let langCtx = SongAudioListener.detectLanguageContext(title: claim.title, artist: claim.artist)

        // For Latin/English queries, query US storefront first to cut HTTP requests 3x and avoid JP bonus-track noise;
        // only fall back to GB/JP on a US miss.
        if !hasCJKOrKanaOrHangul && !langCtx.isNonEnglish {
            if let usHit = await fetchITunesStorefrontMatch(
                term: term,
                country: "US",
                resultLimit: resultLimit,
                claim: claim,
                localDuration: localDuration
            ) {
                return usHit
            }
            let fallbackStores = ["GB", "JP"]
            return await withTaskGroup(of: (score: Double, hit: Candidate)?.self) { group in
                for country in fallbackStores {
                    group.addTask {
                        await fetchITunesStorefrontMatch(
                            term: term,
                            country: country,
                            resultLimit: resultLimit,
                            claim: claim,
                            localDuration: localDuration
                        )
                    }
                }
                var overallBest: (score: Double, hit: Candidate)?
                for await cand in group {
                    guard let cand else { continue }
                    if overallBest == nil || cand.score > overallBest!.score {
                        overallBest = cand
                    }
                }
                return overallBest
            }
        }

        var countries = Array(langCtx.preferredITunesCountries.prefix(3))
        if !countries.contains(where: { $0.uppercased() == "US" }) {
            countries.append("US")
        }
        let stores = Array(countries.prefix(3))

        return await withTaskGroup(of: (score: Double, hit: Candidate)?.self) { group in
            for country in stores {
                group.addTask {
                    await fetchITunesStorefrontMatch(
                        term: term,
                        country: country,
                        resultLimit: resultLimit,
                        claim: claim,
                        localDuration: localDuration
                    )
                }
            }

            var overallBest: (score: Double, hit: Candidate)?
            for await cand in group {
                guard let cand else { continue }
                if overallBest == nil || cand.score > overallBest!.score {
                    overallBest = cand
                }
            }
            return overallBest
        }
    }

    // MARK: - Catalog: Deezer (global & indie tracks, no key required)

    private static func deezerMatch(for claim: Candidate, localDuration: Double?) async -> Candidate? {
        await deezerMatchScored(for: claim, localDuration: localDuration)?.hit
    }

    private static func deezerMatchScored(for claim: Candidate, localDuration: Double?) async -> (score: Double, hit: Candidate)? {
        let term = [claim.artist, stripVersionNoise(claim.title, keepVersionTags: false)]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        var comps = URLComponents(string: "https://api.deezer.com/search")
        comps?.queryItems = [
            URLQueryItem(name: "q", value: term),
            URLQueryItem(name: "limit", value: claim.artist.isEmpty ? "20" : "15")
        ]
        guard let url = comps?.url,
              let json = await fetchJSON(url),
              let rows = json["data"] as? [[String: Any]] else { return nil }

        var best: (score: Double, hit: Candidate)?
        for row in rows {
            guard let title = row["title"] as? String,
                  let artistObj = row["artist"] as? [String: Any],
                  let artist = artistObj["name"] as? String else { continue }
            let duration = (row["duration"] as? NSNumber)?.doubleValue
            let albumObj = row["album"] as? [String: Any]
            let candAlbum = albumObj?["title"] as? String
            guard let score = matchScore(claim: claim, title: title, artist: artist, duration: duration, localDuration: localDuration, album: candAlbum) else {
                continue
            }
            let coverStr = (albumObj?["cover_xl"] as? String)
                ?? (albumObj?["cover_big"] as? String)
                ?? (albumObj?["cover_medium"] as? String)
            let hit = Candidate(
                title: title,
                artist: artist,
                album: candAlbum,
                isrc: row["isrc"] as? String,
                artworkURL: coverStr.flatMap { URL(string: $0) },
                durationSeconds: duration,
                sourceName: "Deezer"
            )
            if best == nil || score > best!.score { best = (score, hit) }
        }
        return best
    }

    // MARK: - Catalog: MusicBrainz (+ Cover Art Archive)

    private func musicBrainzMatch(for claim: Candidate, localDuration: Double?) async -> Candidate? {
        guard !claim.artist.isEmpty else { return nil }
        // MusicBrainz allows ~1 request/second per app.
        let wait = 1.1 - Date().timeIntervalSince(lastMusicBrainzRequestAt)
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        lastMusicBrainzRequestAt = Date()

        let safeTitle = Self.stripVersionNoise(claim.title, keepVersionTags: false).replacingOccurrences(of: "\"", with: "")
        let safeArtist = claim.artist.replacingOccurrences(of: "\"", with: "")
        var comps = URLComponents(string: "https://musicbrainz.org/ws/2/recording")
        comps?.queryItems = [
            URLQueryItem(name: "query", value: "recording:\"\(safeTitle)\" AND artist:\"\(safeArtist)\""),
            URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "limit", value: "8")
        ]
        guard let url = comps?.url,
              let json = await Self.fetchJSON(url),
              let recordings = json["recordings"] as? [[String: Any]] else { return nil }

        var best: (score: Double, hit: Candidate)?
        for rec in recordings {
            guard let title = rec["title"] as? String else { continue }
            let credits = (rec["artist-credit"] as? [[String: Any]]) ?? []
            let artist = credits.map { (($0["name"] as? String) ?? "") + (($0["joinphrase"] as? String) ?? "") }.joined()
            let duration = (rec["length"] as? NSNumber).map { $0.doubleValue / 1000.0 }
            guard !artist.isEmpty,
                  let score = Self.matchScore(claim: claim, title: title, artist: artist, duration: duration, localDuration: localDuration) else {
                continue
            }
            let releases = (rec["releases"] as? [[String: Any]]) ?? []
            let release = releases.first(where: { ($0["status"] as? String) == "Official" }) ?? releases.first
            let cover = (release?["id"] as? String).flatMap { URL(string: "https://coverartarchive.org/release/\($0)/front-500") }
            let isrc = (rec["isrcs"] as? [String])?.first
            let hit = Candidate(
                title: title,
                artist: artist,
                album: release?["title"] as? String,
                isrc: isrc,
                artworkURL: cover,
                durationSeconds: duration,
                sourceName: "MusicBrainz"
            )
            if best == nil || score > best!.score { best = (score, hit) }
        }
        return best?.hit
    }

    // MARK: - Lyrics: LRCLIB candidate lookup (Rule 4)

    struct LRCLIBTrackRow: Sendable, Equatable {
        let trackName: String
        let artistName: String
        let albumName: String?
        let duration: Double?
        let isSynced: Bool
    }

    struct ResolvedYouTubeName: Sendable {
        let title: String
        let artist: String?
        let uploader: String?
        let smallLabels: [String]
        let nameSource: String
        let isVerified: Bool
    }

    private actor LRCLIBQueryCoordinator {
        static let shared = LRCLIBQueryCoordinator()
        private var cache: [String: [LRCLIBTrackRow]] = [:]
        private var nextAllowedAt = Date.distantPast
        private var backoffSeconds: TimeInterval = 0

        func cached(for key: String) -> [LRCLIBTrackRow]? {
            cache[key]
        }

        func store(_ rows: [LRCLIBTrackRow], for key: String) {
            if cache.count > 600 { cache.removeAll(keepingCapacity: true) }
            cache[key] = rows
        }

        func waitTurn() async {
            let now = Date()
            if nextAllowedAt > now {
                let ns = UInt64(nextAllowedAt.timeIntervalSince(now) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: min(ns, 15_000_000_000))
            }
            // Cap at ~3.5 requests/second (285ms spacing) + any active HTTP 429 backoff.
            nextAllowedAt = Date().addingTimeInterval(max(0.285, backoffSeconds))
        }

        func noteSuccess() {
            backoffSeconds = 0
        }

        func noteRateLimit(retryAfterSeconds: TimeInterval?) {
            let wait = max(retryAfterSeconds ?? 0, max(2.0, backoffSeconds * 2))
            backoffSeconds = min(wait, 15.0)
            nextAllowedAt = Date().addingTimeInterval(backoffSeconds)
        }
    }

    nonisolated private static func fetchLRCLIBRows(trackName: String, artistName: String?, useFreeTextQuery: Bool = false) async -> [LRCLIBTrackRow] {
        var comps = URLComponents(string: "https://lrclib.net/api/search")
        var items: [URLQueryItem] = []
        if useFreeTextQuery {
            let q = [trackName, artistName ?? ""].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
            items.append(URLQueryItem(name: "q", value: q))
        } else {
            items.append(URLQueryItem(name: "track_name", value: trackName))
            if let artistName, !artistName.isEmpty {
                items.append(URLQueryItem(name: "artist_name", value: artistName))
            }
        }
        comps?.queryItems = items
        guard let url = comps?.url else { return [] }
        let cacheKey = url.absoluteString
        if let hit = await LRCLIBQueryCoordinator.shared.cached(for: cacheKey) {
            return hit
        }

        for attempt in 0..<2 {
            await LRCLIBQueryCoordinator.shared.waitTurn()
            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse else {
                return []
            }
            if http.statusCode == 429 {
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                await LRCLIBQueryCoordinator.shared.noteRateLimit(retryAfterSeconds: retryAfter)
                if attempt == 0 { continue }
                return []
            }
            guard (200...299).contains(http.statusCode),
                  let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return []
            }
            await LRCLIBQueryCoordinator.shared.noteSuccess()
            let parsed = rows.compactMap { row -> LRCLIBTrackRow? in
                guard let name = row["trackName"] as? String,
                      let artist = row["artistName"] as? String,
                      !artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let synced = ((row["syncedLyrics"] as? String) ?? "").isEmpty == false
                return LRCLIBTrackRow(
                    trackName: name,
                    artistName: artist,
                    albumName: row["albumName"] as? String,
                    duration: (row["duration"] as? NSNumber)?.doubleValue,
                    isSynced: synced
                )
            }
            await LRCLIBQueryCoordinator.shared.store(parsed, for: cacheKey)
            return parsed
        }
        return []
    }

    /// Unified YouTube naming pipeline implementing Rules 1-7 across playlist, browser, URL, and Discover imports:
    /// 1) "- Topic" / "Provided to YouTube by" Art-Track metadata
    /// 2) YouTube watch "Music" card & OFFICIAL_ARTIST_BADGE check (optional network)
    /// 3) Multilingual parser + strict channel allowlist
    /// 4) LRCLIB verification within 3 s (using track+artist then q=, cached & rate-limited <= 3.5 req/s)
    /// 5) Clean unverified fallback — never assigning a label/fan/uploader channel as the artist.
    nonisolated static func resolveYouTubeTrackName(
        rawTitle: String,
        rawChannel: String?,
        shortDescription: String? = nil,
        durationSeconds: Double? = nil,
        videoID: String? = nil,
        allowNetwork: Bool = true
    ) async -> ResolvedYouTubeName {
        let initial = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: rawTitle,
            rawAuthor: rawChannel,
            shortDescription: shortDescription,
            isTopicChannel: rawChannel?.lowercased().hasSuffix("- topic") == true,
            isOfficialArtistChannel: false
        )

        // Authoritative Art-Track / Topic description match doesn't need extra YouTube /next calls.
        if let artTrack = ArtistDatabase.parseProvidedToYouTubeDescription(shortDescription),
           !artTrack.title.isEmpty,
           let firstArtist = artTrack.artists.first {
            return ResolvedYouTubeName(
                title: initial.title,
                artist: ArtistDatabase.canonicalizeYouTubeArtist(firstArtist),
                uploader: nil,
                smallLabels: initial.smallLabels,
                nameSource: "Topic description",
                isVerified: true
            )
        }

        var workingDetails = initial
        var badgeSource: String?

        if allowNetwork, let vid = videoID?.trimmingCharacters(in: .whitespacesAndNewlines), !vid.isEmpty {
            let needMusicCardOrBadge = workingDetails.artist == nil || workingDetails.uploader != nil
            let nextInfo = needMusicCardOrBadge ? await fetchYouTubeNextMusicAndBadge(videoID: vid) : (cards: [], isOfficialArtistChannel: false)

            if nextInfo.isOfficialArtistChannel && (workingDetails.artist == nil || workingDetails.uploader != nil) {
                workingDetails = ArtistDatabase.sanitizeYouTubeTrackDetails(
                    rawTitle: rawTitle,
                    rawAuthor: rawChannel,
                    shortDescription: shortDescription,
                    isTopicChannel: rawChannel?.lowercased().hasSuffix("- topic") == true,
                    isOfficialArtistChannel: true
                )
                if workingDetails.artist != nil && workingDetails.uploader == nil {
                    badgeSource = "Official Artist Channel"
                }
            }

            if let musicCard = nextInfo.cards.first(where: {
                !ArtistDatabase.isUnknownArtistPlaceholder($0.artist)
                    && !ArtistDatabase.looksLikeUploaderChannel($0.artist)
                    && !ArtistDatabase.isJunkArtistString($0.artist)
            }) {
                let cardTitle = ArtistDatabase.stripSmallLabelsAndNoiseForSearch(musicCard.title)
                let cleanTitle = cardTitle.isEmpty ? musicCard.title : cardTitle
                let cleanArtist = ArtistDatabase.canonicalizeYouTubeArtist(musicCard.artist)
                let durOK = durationSeconds == nil || musicCard.durationSeconds == nil
                    || abs((durationSeconds ?? 0) - (musicCard.durationSeconds ?? 0)) <= 20.0
                if durOK && !cleanTitle.isEmpty && !cleanArtist.isEmpty {
                    let uploader = (workingDetails.uploader?.isEmpty == false) ? workingDetails.uploader : rawChannel
                    let isOfficial = workingDetails.uploader == nil
                    return ResolvedYouTubeName(
                        title: cleanTitle,
                        artist: cleanArtist,
                        uploader: isOfficial ? nil : uploader,
                        smallLabels: initial.smallLabels,
                        nameSource: "YouTube Music info",
                        isVerified: true
                    )
                }
            }

            if let dur = durationSeconds, dur > 5, dur < 900,
               let lrcHit = await resolveYouTubeCandidatesOnLRCLIB(
                   candidates: workingDetails.candidates,
                   audioDuration: dur
               ) {
                let cleanLRCTitle = lrcHit.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanLRCArtist = ArtistDatabase.canonicalizeYouTubeArtist(lrcHit.artist)
                if !cleanLRCTitle.isEmpty && !cleanLRCArtist.isEmpty
                    && !ArtistDatabase.looksLikeUploaderChannel(cleanLRCArtist) {
                    return ResolvedYouTubeName(
                        title: cleanLRCTitle,
                        artist: cleanLRCArtist,
                        uploader: workingDetails.uploader,
                        smallLabels: workingDetails.smallLabels,
                        nameSource: "LRCLIB",
                        isVerified: true
                    )
                }
            }
        }

        let isTopic = rawChannel?.lowercased().hasSuffix("- topic") == true
        let isVEVO = rawChannel?.lowercased().hasSuffix("vevo") == true
        let sourceLabel: String = {
            if isTopic { return "Topic channel" }
            if isVEVO { return "VEVO channel" }
            if let badgeSource { return badgeSource }
            if workingDetails.artist != nil { return "Parsed title" }
            return "Unverified parse"
        }()

        return ResolvedYouTubeName(
            title: workingDetails.title,
            artist: workingDetails.artist,
            uploader: workingDetails.uploader,
            smallLabels: workingDetails.smallLabels,
            nameSource: sourceLabel,
            isVerified: isTopic || isVEVO || badgeSource != nil
        )
    }

    /// Rule 4: Checks `(track + artist)` candidates first, then `title` only (`track_name` and `q=`), accepting
    /// the closest LRCLIB match whose duration is within `3 s` of the audio and returning LRCLIB's exact track and artist names.
    nonisolated static func resolveYouTubeCandidatesOnLRCLIB(
        candidates: [ArtistDatabase.YouTubeTitleArtistCandidate],
        audioDuration: Double,
        searchHandler: (@Sendable (_ track: String, _ artist: String?) async -> [LRCLIBTrackRow])? = nil
    ) async -> IdentifiedSong? {
        let performSearch: @Sendable (_ track: String, _ artist: String?) async -> [LRCLIBTrackRow] = searchHandler ?? { track, artist in
            let structured = await fetchLRCLIBRows(trackName: track, artistName: artist, useFreeTextQuery: false)
            if !structured.isEmpty { return structured }
            return await fetchLRCLIBRows(trackName: track, artistName: artist, useFreeTextQuery: true)
        }

        func pickBestWithin3s(_ rows: [LRCLIBTrackRow], title: String, expectedArtist: String?) -> LRCLIBTrackRow? {
            let stripped = stripVersionNoise(title, keepVersionTags: false)
            guard !stripped.isEmpty else { return nil }
            let expectedVer = versionTags(stripVersionNoise(title, keepVersionTags: true))
            let valid = rows.compactMap { row -> (row: LRCLIBTrackRow, diff: Double)? in
                guard let dur = row.duration else { return nil }
                let diff = abs(dur - audioDuration)
                guard diff <= 3.0 else { return nil }
                let rowStripped = stripVersionNoise(row.trackName, keepVersionTags: false)
                guard similarity(stripped, rowStripped) >= 0.88 else { return nil }
                guard expectedVer == versionTags(stripVersionNoise(row.trackName, keepVersionTags: true)) else { return nil }
                if let expectedArtist, !expectedArtist.isEmpty,
                   !artistsAgree(expectedArtist, row.artistName) {
                    return nil
                }
                return (row, diff)
            }
            return valid.min { lhs, rhs in
                if abs(lhs.diff - rhs.diff) > 0.25 { return lhs.diff < rhs.diff }
                return lhs.row.isSynced && !rhs.row.isSynced
            }?.row
        }

        // 1) Track + artist candidates first
        for cand in candidates {
            guard let rawArtist = cand.artist?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawArtist.isEmpty else { continue }
            let cleanTitle = stripVersionNoise(cand.title, keepVersionTags: false)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty else { continue }
            let rows = await performSearch(cleanTitle, rawArtist)
            if let hit = pickBestWithin3s(rows, title: cleanTitle, expectedArtist: rawArtist) {
                return IdentifiedSong(
                    title: hit.trackName,
                    artist: hit.artistName,
                    album: hit.albumName,
                    durationSeconds: hit.duration,
                    source: "LRCLIB"
                )
            }
        }

        // 2) Title-only fallback in candidate priority order
        var seenTitles = Set<String>()
        let orderedTitles = candidates.map {
            stripVersionNoise($0.title, keepVersionTags: false).trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty && seenTitles.insert($0.lowercased()).inserted }

        for titleOnly in orderedTitles {
            let rows = await performSearch(titleOnly, nil)
            if let hit = pickBestWithin3s(rows, title: titleOnly, expectedArtist: nil) {
                return IdentifiedSong(
                    title: hit.trackName,
                    artist: hit.artistName,
                    album: hit.albumName,
                    durationSeconds: hit.duration,
                    source: "LRCLIB"
                )
            }
        }
        return nil
    }

    nonisolated private static func lrclibExact(title: String, artist: String, duration: Double) async -> Candidate? {
        let cleanTitle = stripVersionNoise(title, keepVersionTags: false)
        guard !cleanTitle.isEmpty, !artist.isEmpty else { return nil }
        var comps = URLComponents(string: "https://lrclib.net/api/get")
        comps?.queryItems = [
            URLQueryItem(name: "track_name", value: cleanTitle),
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "duration", value: String(Int(duration.rounded())))
        ]
        if let url = comps?.url,
           let row = await fetchJSON(url),
           let name = row["trackName"] as? String,
           let rowArtist = row["artistName"] as? String {
            let rowDuration = (row["duration"] as? NSNumber)?.doubleValue
            if rowDuration == nil || abs((rowDuration ?? duration) - duration) <= 3.0 {
                return Candidate(
                    title: name,
                    artist: rowArtist,
                    album: row["albumName"] as? String,
                    durationSeconds: rowDuration,
                    sourceName: "LRCLIB"
                )
            }
        }
        let rows = await fetchLRCLIBRows(trackName: cleanTitle, artistName: artist)
        let valid = rows.compactMap { row -> (row: LRCLIBTrackRow, diff: Double)? in
            guard let dur = row.duration else { return nil }
            let diff = abs(dur - duration)
            guard diff <= 3.0 else { return nil }
            guard similarity(cleanTitle, stripVersionNoise(row.trackName, keepVersionTags: false)) >= 0.88,
                  artistsAgree(artist, row.artistName) else { return nil }
            return (row, diff)
        }
        guard let best = valid.min(by: { $0.diff < $1.diff })?.row else { return nil }
        return Candidate(
            title: best.trackName,
            artist: best.artistName,
            album: best.albumName,
            durationSeconds: best.duration,
            sourceName: "LRCLIB"
        )
    }

    /// Resolves a title-only file via LRCLIB accepting the closest match whose duration is within 3 s of the audio.
    nonisolated private static func lrclibTitleMatch(title: String, duration: Double) async -> Candidate? {
        let stripped = stripVersionNoise(title, keepVersionTags: false)
        guard !stripped.isEmpty else { return nil }
        let rows = await fetchLRCLIBRows(trackName: stripped, artistName: nil)
        let valid = rows.compactMap { row -> (row: LRCLIBTrackRow, diff: Double)? in
            guard let rowDuration = row.duration else { return nil }
            let diff = abs(rowDuration - duration)
            guard diff <= 3.0 else { return nil }
            guard similarity(stripped, stripVersionNoise(row.trackName, keepVersionTags: false)) >= 0.88,
                  versionTags(stripVersionNoise(title, keepVersionTags: true)) == versionTags(stripVersionNoise(row.trackName, keepVersionTags: true)) else {
                return nil
            }
            return (row, diff)
        }
        guard let best = valid.min(by: { lhs, rhs in
            if abs(lhs.diff - rhs.diff) > 0.25 { return lhs.diff < rhs.diff }
            return lhs.row.isSynced && !rhs.row.isSynced
        })?.row else { return nil }
        return Candidate(
            title: best.trackName,
            artist: best.artistName,
            album: best.albumName,
            durationSeconds: best.duration,
            sourceName: "LRCLIB"
        )
    }

    // MARK: - Matching

    nonisolated private static func hasAlternateEditionTag(_ rawTitle: String) -> Bool {
        let lower = rawTitle.lowercased()
        let explicitBlockers = [
            "jp ver", "japanese ver", "kr ver", "korean ver", "cn ver", "chinese ver",
            "english ver", "spanish ver", "french ver", "rough mix", "australian release"
        ]
        return explicitBlockers.contains { lower.contains($0) }
    }

    nonisolated private static func hasExtraEditionParenthetical(_ rawTitle: String) -> Bool {
        let kept = stripVersionNoise(rawTitle, keepVersionTags: true)
        return kept.range(of: #"[\(\[][^\)\]]+[\)\]]"#, options: .regularExpression) != nil
    }

    /// nil = not the same song. Otherwise a 0...1 score (higher is better).
    nonisolated static func matchScore(
        claim: Candidate,
        title: String,
        artist: String,
        duration: Double?,
        localDuration: Double?,
        album candidateAlbum: String? = nil
    ) -> Double? {
        let titleSim = similarity(stripVersionNoise(claim.title, keepVersionTags: false), stripVersionNoise(title, keepVersionTags: false))
        guard titleSim >= 0.8 else { return nil }
        // A remix/live/acoustic/instrumental tag on only one side means a different recording.
        if versionTags(stripVersionNoise(claim.title, keepVersionTags: true)) != versionTags(stripVersionNoise(title, keepVersionTags: true)) {
            return nil
        }
        if !hasAlternateEditionTag(claim.title) && hasAlternateEditionTag(title) {
            return nil
        }

        // Reject derivative tribute/cover/ensemble artist acts (e.g. "Coda" must never match "Coda Piano Trio").
        let derivativeArtistTokens: Set<String> = [
            "piano", "trio", "quartet", "quintet", "ensemble", "orchestra", "symphony",
            "philharmonic", "choir", "tribute", "players", "singers", "lullaby", "babies",
            "karaoke", "backing", "8bit", "chiptune", "musicbox", "cover", "strings",
            "guitar", "saxophone", "violin", "cello", "lofi", "acapella"
        ]
        let candArtistSet = Set(normalize(artist))
        let allowedArtistExtras = Set(normalize(claim.artist)).union(Set(normalize(claim.title)))
        if !candArtistSet.subtracting(allowedArtistExtras).intersection(derivativeArtistTokens).isEmpty {
            return nil
        }

        var artistSim = 1.0
        if !claim.artist.isEmpty {
            let claimToks = normalize(claim.artist)
            let connectorWords: Set<String> = ["feat", "ft", "featuring", "with", "and", "x"]
            let extras = candArtistSet.subtracting(Set(claimToks))
            let hasCollaboratorConnector = !extras.intersection(connectorWords).isEmpty
            let artistContained = containsArtist(artist, claim.artist) && (claimToks.count >= 2 || extras.isEmpty || hasCollaboratorConnector)
                ? 0.90
                : 0.0
            let claimContainsCatalogArtist = (candArtistSet.count >= 2 && containsArtist(claim.artist, artist)) ? 0.85 : 0.0
            artistSim = max(similarity(claim.artist, artist), artistContained, claimContainsCatalogArtist)
            guard artistSim >= 0.6 else { return nil }
        }

        var durationScore = 0.5
        if let localDuration, localDuration > 0, let duration, duration > 0 {
            let diff = abs(localDuration - duration)
            // Never match a normal-length song/clip to a 12+ minute mix/sermon/compilation.
            if localDuration < 480 && duration > 720 && diff > durationTolerance * 3 {
                return nil
            }
            let strongExplicitTitleAndArtist = !claim.artist.isEmpty
                && titleSim >= 0.90
                && artistSim >= 0.85
                && claim.sourceName != "Alternate orientation"
                && claim.sourceName != "Heard lyrics"
            let exact = titleSim >= 0.96 && artistSim >= 0.90
            let isAuthoritativeMV = isAuthoritativeSource(claim.sourceName) || claim.sourceName == "YouTube Music info"
            let isLocalFileClaim = claim.sourceName == "File tags" || claim.sourceName == "File name"
            let mvIntrosAllowed = exact && !claim.artist.isEmpty && isAuthoritativeMV && localDuration < 480 && duration < 480
            let tolerance: Double
            if claim.artist.isEmpty {
                tolerance = 3.0
            } else if mvIntrosAllowed {
                tolerance = 35.0
            } else if isLocalFileClaim {
                tolerance = 5.0
            } else if strongExplicitTitleAndArtist {
                tolerance = isAuthoritativeMV ? 25.0 : 12.0
            } else {
                tolerance = exact ? (isAuthoritativeMV ? 25.0 : durationTolerance * 3) : durationTolerance
            }
            guard diff <= tolerance else { return nil }
            durationScore = max(0.05, 1.0 - diff / (tolerance + 1.0))
        }
        let editionPenalty = (!hasExtraEditionParenthetical(claim.title) && hasExtraEditionParenthetical(title)) ? 0.14 : 0.0

        var albumAdjustment = 0.0
        if let candAlb = candidateAlbum?.trimmingCharacters(in: .whitespacesAndNewlines), !candAlb.isEmpty {
            let cleanCandAlb = stripVersionNoise(candAlb, keepVersionTags: false)
            if let claimAlb = claim.album?.trimmingCharacters(in: .whitespacesAndNewlines), !claimAlb.isEmpty {
                let cleanClaimAlb = stripVersionNoise(claimAlb, keepVersionTags: false)
                if similarity(cleanClaimAlb, cleanCandAlb) >= 0.65
                    || normalize(cleanCandAlb).joined(separator: " ").contains(normalize(cleanClaimAlb).joined(separator: " ")) {
                    albumAdjustment += 0.12
                }
            }
            let lowerAlb = candAlb.lowercased()
            let lowerClaimAlb = (claim.album ?? "").lowercased()
            let genericMixMarkers = [
                "final mix", "greatest hits", "best of", "highlights", "anniversary",
                "now that's what i call", "ministry of sound", "party hits", "summer hits",
                "workout", "essential"
            ]
            if genericMixMarkers.contains(where: { lowerAlb.contains($0) && !lowerClaimAlb.contains($0) && !claim.title.lowercased().contains($0) }) {
                albumAdjustment -= 0.14
            }
        }
        return titleSim * 0.5 + artistSim * 0.3 + durationScore * 0.2 - editionPenalty + albumAdjustment
    }

    nonisolated static func normalize(_ s: String) -> [String] {
        let folded = s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: .init(identifier: "en_US"))
            .replacingOccurrences(of: "&", with: " and ")
        let cleaned = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(cleaned).split(separator: " ").map(String.init).filter { $0 != "the" && $0 != "a" }
    }

    nonisolated private static func containsCJKOrKanaOrHangul(_ s: String) -> Bool {
        s.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x3040...0x30FF).contains(v)
                || (0x3400...0x9FFF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
                || (0xFF66...0xFF9F).contains(v)
        }
    }

    nonisolated private static func cjkBigramSimilarity(_ a: String, _ b: String) -> Double {
        let fa = Array(a.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: .init(identifier: "en_US"))
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
        let fb = Array(b.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: .init(identifier: "en_US"))
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
        guard !fa.isEmpty, !fb.isEmpty else { return 0 }
        if fa == fb { return 1 }
        guard fa.count >= 2, fb.count >= 2 else {
            return Set(fa) == Set(fb) ? 1.0 : 0.0
        }
        var ba = Set<String>()
        for i in 0..<(fa.count - 1) { ba.insert(String([fa[i], fa[i + 1]])) }
        var bb = Set<String>()
        for i in 0..<(fb.count - 1) { bb.insert(String([fb[i], fb[i + 1]])) }
        let inter = Double(ba.intersection(bb).count)
        return (2.0 * inter) / Double(ba.count + bb.count)
    }

    /// Token-set similarity in 0...1 (with character-bigram support for unspaced CJK/Kana/Hangul names).
    nonisolated static func similarity(_ a: String, _ b: String) -> Double {
        let rawTa = normalize(a), rawTb = normalize(b)
        let ta = Set(rawTa), tb = Set(rawTb)
        guard !ta.isEmpty, !tb.isEmpty else { return 0 }
        if ta == tb { return 1 }
        let inter = Double(ta.intersection(tb).count)
        var score = (2 * inter) / Double(ta.count + tb.count)
        if (rawTa.count <= 3 || rawTb.count <= 3), (containsCJKOrKanaOrHangul(a) || containsCJKOrKanaOrHangul(b)) {
            score = max(score, cjkBigramSimilarity(a, b))
        }
        return score
    }

    nonisolated static func containsArtist(_ full: String, _ part: String) -> Bool {
        let f = Set(normalize(full)), p = Set(normalize(part))
        return !p.isEmpty && p.isSubset(of: f)
    }

    nonisolated private static let versionWords: Set<String> = [
        "remix", "live", "acoustic", "instrumental", "karaoke", "cover", "slowed", "reverb",
        "sped", "nightcore", "edit", "demo", "unplugged", "orchestral", "8d",
        "unreleased", "leak", "leaked", "og", "alt", "alternate", "ref", "reference",
        "v1", "v2", "v3", "freestyle"
    ]

    nonisolated private static let unreleasedOrAlternateMarkers: Set<String> = [
        "unreleased", "leak", "leaked", "og", "alt", "alternate", "alternate verse",
        "demo", "ref", "reference", "v1", "v2", "v3", "freestyle"
    ]

    nonisolated static func versionTags(_ title: String) -> Set<String> {
        var tags = Set(normalize(title)).intersection(versionWords)
        let lower = title.lowercased()
        if lower.contains("alternate verse") || lower.contains("alt verse") {
            tags.insert("alternate verse")
        }
        return tags
    }

    nonisolated static func hasUnreleasedOrAlternateMarker(
        smallLabels: [String],
        rawTitles: [String]
    ) -> Bool {
        if !smallLabels.isEmpty { return true }
        for raw in rawTitles where !raw.isEmpty {
            if !versionTags(raw).intersection(unreleasedOrAlternateMarkers).isEmpty {
                return true
            }
        }
        return false
    }

    nonisolated private static let unreleasedFolderKeywords: Set<String> = [
        "unreleased", "leak", "leaks", "leaked", "demo", "demos", "vault", "og",
        "bootleg", "bootlegs", "comp", "comps", "archive", "throwaway", "throwaways",
        "snippet", "snippets", "sessions", "yedits", "tracker", "ref", "refs", "reference",
        "yandhi", "turbografx16", "shmg", "swish", "narcissist"
    ]

    nonisolated private static let unreleasedFolderPhrases: [String] = [
        "so help me god", "good ass job", "turbo grafx", "donda 2", "love everyone",
        "cruel winter", "whole lotta red v1", "wlr v1", "wlr v2", "16 29", "16*29",
        "eternal atake v1", "barter 16", "unreleased era"
    ]

    nonisolated private static let genericRootFolders: Set<String> = [
        "downloads", "download", "music", "songs", "extracted", "new folder",
        "favorites", "favourites", "audio", "imports", "import", "media",
        "library", "tracks", "files", "desktop", "documents", "inbox",
        "my music", "local", "offline", "videos", "video", "folder", "untitled folder"
    ]

    nonisolated private static let pureUnreleasedContainerNames: Set<String> = [
        "unreleased", "leak", "leaks", "leaked", "demo", "demos", "vault",
        "og", "bootleg", "bootlegs", "comp", "comps", "archive", "throwaways",
        "snippets", "sessions", "edits", "yedits", "tracker", "misc"
    ]

    nonisolated static func isUnreleasedFolder(relativePath: String) -> Bool {
        let rawSegments = relativePath.split(separator: "/").map(String.init)
        guard rawSegments.count > 1 else { return false }
        let folderSegments = rawSegments.dropLast()
        for segment in folderSegments {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            let tokens = Set(normalize(lower))
            if !tokens.isDisjoint(with: unreleasedFolderKeywords) {
                return true
            }
            if unreleasedFolderPhrases.contains(where: { lower.contains($0) }) {
                return true
            }
        }
        return false
    }

    nonisolated static func folderContext(forRelativePath relativePath: String) -> (isUnreleasedFolder: Bool, artistHint: String?, albumHint: String?) {
        let rawSegments = relativePath.split(separator: "/").map(String.init)
        guard rawSegments.count > 1 else {
            return (false, nil, nil)
        }
        let isUnreleased = isUnreleasedFolder(relativePath: relativePath)
        let folderSegments = rawSegments.dropLast()

        var artistHint: String?
        var albumHint: String?

        func stripFolderQualifiers(_ text: String) -> String {
            var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let pattern = #"(?i)\s+(?:unreleased|leaks?|leaked|vault|archive|demos?|bootlegs?|comps?|sessions?|throwaways?|era|files?|collection)\s*$"#
            for _ in 0..<2 {
                let next = cleaned
                    .replacingOccurrences(of: pattern, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if next == cleaned || next.isEmpty { break }
                cleaned = next
            }
            return cleaned
        }

        for segment in folderSegments {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let normSeg = ArtistDatabase.normalizeLookupKey(trimmed)
            if genericRootFolders.contains(normSeg) || pureUnreleasedContainerNames.contains(normSeg) {
                continue
            }

            // Check "Artist - Album" or "Album - Artist" patterns inside a single folder name.
            var didSplit = false
            for sep in [" - ", " — ", " – "] {
                if let range = trimmed.range(of: sep) {
                    let left = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let right = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !left.isEmpty, !right.isEmpty {
                        let leftStripped = stripFolderQualifiers(left)
                        let rightStripped = stripFolderQualifiers(right)
                        let leftArtist = ArtistDatabase.lookup(left)?.canonicalName ?? ArtistDatabase.lookup(leftStripped)?.canonicalName
                        let rightArtist = ArtistDatabase.lookup(right)?.canonicalName ?? ArtistDatabase.lookup(rightStripped)?.canonicalName

                        if let la = leftArtist, rightArtist == nil {
                            if artistHint == nil { artistHint = la }
                            let rightNorm = ArtistDatabase.normalizeLookupKey(right)
                            if !pureUnreleasedContainerNames.contains(rightNorm) && !genericRootFolders.contains(rightNorm) {
                                albumHint = right
                            }
                            didSplit = true
                            break
                        } else if let ra = rightArtist, leftArtist == nil {
                            if artistHint == nil { artistHint = ra }
                            let leftNorm = ArtistDatabase.normalizeLookupKey(left)
                            if !pureUnreleasedContainerNames.contains(leftNorm) && !genericRootFolders.contains(leftNorm) {
                                albumHint = left
                            }
                            didSplit = true
                            break
                        }
                    }
                }
            }
            if didSplit { continue }

            let stripped = stripFolderQualifiers(trimmed)
            if let catalogArtist = ArtistDatabase.lookup(trimmed)?.canonicalName ?? ArtistDatabase.lookup(stripped)?.canonicalName {
                if artistHint == nil {
                    artistHint = catalogArtist
                }
            } else {
                let strippedNorm = ArtistDatabase.normalizeLookupKey(stripped)
                if !strippedNorm.isEmpty && !pureUnreleasedContainerNames.contains(strippedNorm) && !genericRootFolders.contains(strippedNorm) {
                    albumHint = trimmed
                }
            }
        }

        return (isUnreleased, artistHint, albumHint)
    }

    /// Removes video/marketing noise ("Official Video", "[HD]", "(Lyrics)", "feat. X", "- Remastered 2011").
    /// With `keepVersionTags`, parenthesised version info like "(Live)" or "(Remix)" is kept.
    nonisolated static func stripVersionNoise(_ title: String, keepVersionTags: Bool) -> String {
        var result = title
        if !keepVersionTags {
            result = ArtistDatabase.stripSmallLabelsAndNoiseForSearch(result)
        }
        let noisePatterns = [
            #"(?i)[\(\[][^\)\]]*(official|video|audio|lyric|visualizer|hd|4k|mv|m/v|music video|video oficial|audio oficial|clip officiel|videoclip|letra|paroles|explicit|clean)[^\)\]]*[\)\]]"#,
            #"(?i)【[^】]*(lyric|official|mv|sub|audio|full|hd|4k|和訳|歌詞)[^】]*】"#,
            #"(?i)\s+(official\s+(?:music\s+)?video|official\s+(?:audio|mv)|video\s+oficial|clip\s+officiel)\s*$"#,
            #"(?i)\s+-\s+(remaster(ed)?( \d{4})?|\d{4} remaster(ed)?|single version|radio edit|mono|stereo)\s*$"#,
            #"(?i)[\(\[](feat\.?|ft\.?|featuring|with) [^\)\]]*[\)\]]"#,
            #"(?i)\s+(?:feat|ft|featuring)(?:\.?\s+|\.).+$"#
        ]
        for pattern in noisePatterns {
            result = result.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        if !keepVersionTags {
            result = result.replacingOccurrences(of: #"(?<=\s)[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        }
        return result
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—|")))
    }

    // MARK: - Networking

    nonisolated static func upscaledArtworkURL(_ url: URL) -> URL {
        let s = url.absoluteString
        for small in ["100x100bb", "200x200bb", "300x300bb", "600x600bb"] where s.contains(small) {
            return URL(string: s.replacingOccurrences(of: small, with: "1000x1000bb")) ?? url
        }
        return url
    }

    nonisolated private static func fetchJSON(_ url: URL) async -> [String: Any]? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func downloadImage(_ url: URL) async -> UIImage? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
        return UIImage(data: data)
    }
}
