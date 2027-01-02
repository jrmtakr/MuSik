import AVFoundation
import Darwin
import ImageIO
import KSPlayer
import MediaPlayer
import Observation
import SwiftUI
import UIKit

@Observable
final class MediaThumbnailSlot {
    var image: UIImage?

    init(image: UIImage? = nil) {
        self.image = image
    }
}

struct RemoteStreamCandidate: Sendable, Equatable {
    let url: URL
    let headers: [String: String]?
    let isVideo: Bool
}

struct ListeningHistoryEntry: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let title: String
    let artist: String
    let relativePath: String?
    let sourceVideoID: String?
    let artworkURLString: String?
    let durationSeconds: Double?
    let playedAt: Date

    init(
        id: UUID = UUID(),
        title: String,
        artist: String,
        relativePath: String? = nil,
        sourceVideoID: String? = nil,
        artworkURLString: String? = nil,
        durationSeconds: Double? = nil,
        playedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.relativePath = relativePath
        self.sourceVideoID = sourceVideoID
        self.artworkURLString = artworkURLString
        self.durationSeconds = durationSeconds
        self.playedAt = playedAt
    }
}

@Observable
final class MediaManager {
    static let shared = MediaManager()

    static let supportedExtensions: Set<String> = MediaItem.allSupportedExtensions

    struct CustomTrackMetadata: Codable, Hashable, Sendable {
        var title: String?
        var artist: String?
        var coverFileName: String?
        var sourceVideoID: String?
        /// The upload this file was downloaded from, set when the app saves the download. `sourceVideoID` alone doesn't
        /// prove that: older versions also filled it in on imported files, from a search by title and artist.
        var downloadedVideoID: String?
        var isArtistVerified: Bool?
        var verifiedArtist: String?
        var genre: String?
        var album: String?
        /// Set when the song-ID AI filled in the metadata, e.g. "Shazam" or "iTunes match".
        var autoIdentifiedSource: String?
        var isrc: String?
        /// Explicitly false while newly imported media is still undergoing whole-song AI analysis before playback.
        var aiAnalysisCompleted: Bool?
        /// Non-artist YouTube uploader / fan / leak channel name shown as a small secondary line when unmatched.
        var uploaderName: String?
        /// Small UI badges extracted from video title, e.g. "(unreleased)", "(leak)", "[V1]".
        var releaseTags: [String]?
        /// True when title & artist came directly from a verified music catalog (Lookup, iTunes, Spotify/Apple playlist).
        var metadataVerifiedByCatalog: Bool?
        /// Timestamp recorded whenever the user manually edits a track's title/artist/album.
        var userEditedAt: Date?
    }

    struct LibraryPersistedState: Codable, Sendable {
        var likedPaths: [String] = []
        var recentPaths: [String] = []
        var upNextPaths: [String] = []
        var manualQueuePaths: [String]? = nil
        var customMetadataByPath: [String: CustomTrackMetadata] = [:]
        var lastPlaylistID: UUID?
        var repeatMode: RepeatMode = .off
        var lastPlayedRelativePath: String? = nil
        var lastPlayedTimestamp: Double? = nil
        var listeningHistory: [ListeningHistoryEntry]? = nil
        var lastPlayedAtByPath: [String: Date]? = nil
        var likedStreams: [LikedStream]? = nil
        var durationsByPath: [String: Double]? = nil
    }

    struct QueuedRemoteTrack: Identifiable, Sendable {
        let id: String
        let itemID: UUID
        let queuePath: String
        let title: String
        let artist: String
        var videoID: String?
        let artworkURLString: String?
        let durationSeconds: Double?
        let isVideo: Bool
        var otherSavedVersions: Set<String> = []
        var resolvedResult: YouTubeResolvedResult?
        var resolvedAt: Date?
        var resolvedPathGen: UInt64?
    }

    static let queuedRemotePathPrefix = "__queued_remote__/"

    enum OfflinePlaybackScope: Equatable, Sendable {
        case allOfflineMedia
        case offlineSongs
        case offlineVideos
        case likedSongs
        case lastPlayed
        case customPaths(title: String, paths: [String])

        var displayTitle: String {
            switch self {
            case .allOfflineMedia: return "All Offline Media"
            case .offlineSongs: return "Offline Songs"
            case .offlineVideos: return "Offline Videos"
            case .likedSongs: return "Liked Songs"
            case .lastPlayed: return "Last Played"
            case .customPaths(let title, _): return title
            }
        }

        var contextKey: String {
            switch self {
            case .allOfflineMedia: return "scope:allOfflineMedia"
            case .offlineSongs: return "scope:offlineSongs"
            case .offlineVideos: return "scope:offlineVideos"
            case .likedSongs: return "scope:likedSongs"
            case .lastPlayed: return "scope:lastPlayed"
            case .customPaths(let title, _): return "scope:custom:\(title)"
            }
        }
    }

    var libraryRevision: Int = 0
    var items: [MediaItem] = [] {
        didSet {
            itemsByPathValid = false
            fileNameIndexValid = false
            videoIDIndexValid = false
            playlistMembershipCacheValid = false
            libraryRevision &+= 1
        }
    }
    var otherFiles: [LocalFile] = [] {
        didSet {
            rebuildFolderHasImages()
            libraryRevision &+= 1
        }
    }
    var folders: [LocalFolder] = [] {
        didSet {
            libraryRevision &+= 1
        }
    }
    var playlists: [Playlist] = [] {
        didSet {
            playlistMembershipCacheValid = false
            libraryRevision &+= 1
        }
    }
    var activePlaylistID: UUID?
    var lastPlaylistID: UUID?
    var activeOfflineScope: OfflinePlaybackScope?

    var likedPaths: Set<String> = [] {
        didSet {
            libraryRevision &+= 1
        }
    }
    /// Likes given to songs that aren't saved on the phone, newest first.
    var likedStreams: [LikedStream] = [] {
        didSet {
            libraryRevision &+= 1
        }
    }
    var recentPaths: [String] = []
    var upNextPaths: [String] = []
    var manualQueuePaths: [String] = []
    @ObservationIgnored private var queuedRemoteTracksByPath: [String: QueuedRemoteTrack] = [:]
    @ObservationIgnored private var queuedRemotePrewarmTask: Task<Void, Never>?
    @ObservationIgnored private var queuedRemoteResolveTask: Task<Void, Never>?
    @ObservationIgnored private var consecutiveQueuedRemoteFailures: Int = 0
    private static let maxConsecutiveQueuedRemoteFailures = 5
    var customMetadataByPath: [String: CustomTrackMetadata] = [:] {
        didSet {
            libraryRevision &+= 1
        }
    }
    @ObservationIgnored private var lastPlayedAtByPath: [String: Date] = [:]
    @ObservationIgnored private var didUserClearQueueThisSession = false
    /// Second copies of a recording that Shuffle All left out, each with the copy it queued instead.
    @ObservationIgnored private var shuffleAllSkippedCopies: [String: String] = [:]
    @ObservationIgnored private var copyComparisonTask: Task<Void, Never>?

    var currentItem: MediaItem? {
        didSet {
            guard let item = currentItem else { return }
            let idChanged = item.id != oldValue?.id
            if idChanged {
                SyncDiagnosticsService.shared.recordSongPlayed(
                    relativePath: item.relativePath,
                    fileName: item.fileName,
                    title: item.displayTitle,
                    artist: item.artist ?? "",
                    durationSeconds: item.durationSeconds
                )
                // Find lyrics and check their timing as soon as a song starts, even when it was started from the lock
                // screen, a widget or the home screen and no lyrics screen is open to ask for them.
                Task { @MainActor in
                    SyncedLyricsService.shared.loadLyricsIfNeeded(for: item)
                }
                preloadUpcomingLyrics()
            } else if let prev = oldValue {
                Task { @MainActor in
                    let newKey = SyncedLyricsService.shared.cacheKey(for: item)
                    let oldKey = SyncedLyricsService.shared.cacheKey(for: prev)
                    if newKey != oldKey {
                        SyncedLyricsService.shared.loadLyricsIfNeeded(for: item)
                    }
                }
            }
        }
    }
    var isPlaying = false {
        didSet {
            if oldValue && !isPlaying {
                pauseWrappedSession()
            }
        }
    }
    var currentTime: Double = 0 {
        didSet {
            let sec = (currentTime.isFinite && currentTime >= 0) ? Int(currentTime) : 0
            if sec != currentTimeSecond {
                currentTimeSecond = sec
            }
        }
    }
    var currentTimeSecond: Int = 0
    var duration: Double = 0
    var playbackRate: Float = 1.0
    var repeatMode: RepeatMode = .off
    var isShuffleEnabled = false {
        // Turning shuffle on (or tapping "Shuffle Play" again) starts a brand-new no-repeat cycle.
        didSet { if isShuffleEnabled || isShuffleEnabled != oldValue { shuffleBag.reset() } }
    }
    @ObservationIgnored private var shuffleBag = ShuffleBag()

    private var shuffleContextKey: String {
        if let activePlaylistID {
            return activePlaylistID.uuidString
        }
        if let activeOfflineScope {
            return activeOfflineScope.contextKey
        }
        return "library"
    }

    /// True only when auto-play should continue via Discover Queue (Discover Queue playback itself or
    /// streaming an online track without an active offline playlist/collection or queued Up Next songs).
    nonisolated static func shouldAutoContinueDiscoverWhenPersonalQueueEmpty(
        playingFromDiscoverQueue: Bool,
        discoverAutoPlayEnabled: Bool,
        currentItemRelativePath: String?,
        hasActivePlaylist: Bool,
        hasActiveOfflineScope: Bool,
        hasQueuedUpNext: Bool,
        hasRemoteStreamSource: Bool
    ) -> Bool {
        if playingFromDiscoverQueue {
            return true
        }
        guard discoverAutoPlayEnabled,
              !hasQueuedUpNext,
              !hasActivePlaylist,
              !hasActiveOfflineScope else {
            return false
        }
        return currentItemRelativePath?.hasPrefix("__remote__/") == true || hasRemoteStreamSource
    }

    var shouldAutoContinueWithDiscover: Bool {
        Self.shouldAutoContinueDiscoverWhenPersonalQueueEmpty(
            playingFromDiscoverQueue: DiscoverQueueService.isPlayingFromDiscoverQueueSync,
            discoverAutoPlayEnabled: DiscoverQueueService.isAutoPlayEnabledSync,
            currentItemRelativePath: currentItem?.relativePath,
            hasActivePlaylist: activePlaylistID != nil,
            hasActiveOfflineScope: activeOfflineScope != nil,
            hasQueuedUpNext: !upNextPaths.isEmpty,
            hasRemoteStreamSource: remoteStreamSourceURL != nil
        )
    }

    /// When the user only has a single song in their active playlist/queue and nothing in Up Next,
    /// fall through to Discover Queue instead of stopping (only when Repeat Off is active, so Loop All & Loop One still loop).
    nonisolated static func shouldFallbackToDiscoverForSingleTrackQueue(
        activeQueueCount: Int,
        hasQueuedUpNext: Bool,
        repeatMode: RepeatMode,
        isVideo: Bool
    ) -> Bool {
        guard repeatMode == .off, !hasQueuedUpNext, !isVideo else { return false }
        return activeQueueCount <= 1
    }

    private var shouldFallbackSingleTrackToDiscover: Bool {
        Self.shouldFallbackToDiscoverForSingleTrackQueue(
            activeQueueCount: activeQueue.count,
            hasQueuedUpNext: !upNextPaths.isEmpty,
            repeatMode: repeatMode,
            isVideo: currentItem?.isVideo ?? false
        )
    }

    /// Next song from the no-repeat shuffle bag. `consume: false` only peeks.
    private func nextShuffledItem(from queue: [MediaItem], consume: Bool, allowNewCycle: Bool) -> MediaItem? {
        let path = shuffleBag.next(
            queue: queue.map(\.relativePath),
            current: currentItem?.relativePath,
            contextKey: shuffleContextKey,
            consume: consume,
            allowNewCycle: allowNewCycle
        )
        guard let path else { return nil }
        return queue.first(where: { $0.relativePath == path })
    }

    var convertingItemID: UUID? {
        didSet {
            let active = convertingItemID != nil
            SongIdentificationService.setConvertingActive(active)
            Task { @MainActor in
                BackgroundWorkCoordinator.shared.refreshBackgroundState()
                if oldValue != nil, !active {
                    SongIdentificationService.shared.notifyImportStateChanged()
                }
            }
        }
    }
    var conversionProgress: Double = 0
    var conversionLabel: String = "Converting to MP4..."
    var listeningHistory: [ListeningHistoryEntry] = []
    @ObservationIgnored private var pendingRekeyedCurrentPath: String?
    @ObservationIgnored private var pendingRestoreRelativePath: String?
    @ObservationIgnored private var pendingRestoreTimestamp: Double = 0
    @ObservationIgnored private var didRestoreLastSession = false
    var statusMessage: String? {
        didSet {
            if statusMessage != nil {
                statusMessageNonce &+= 1
            }
        }
    }
    var statusMessageNonce: Int = 0
    var errorMessage: String?
    @ObservationIgnored var thumbnails: [String: UIImage] = [:]
    @ObservationIgnored private var thumbnailSlots: [String: MediaThumbnailSlot] = [:]
    @ObservationIgnored private var thumbnailAccessTick: [String: UInt64] = [:]
    @ObservationIgnored private var thumbnailAccessCounter: UInt64 = 0
    var playlistCovers: [UUID: UIImage] = [:]

    let equalizerPlayer = EqualizerAudioPlayer()
    private(set) var player: AVPlayer?

    /// Seconds of the playing stream already loaded ahead of the playhead (0 when unknown, e.g. the FFmpeg player).
    var bufferedAheadSeconds: Double {
        guard let item = player?.currentItem else { return 0 }
        let now = item.currentTime().seconds
        guard now.isFinite else { return 0 }
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            let start = range.start.seconds
            let end = (range.start + range.duration).seconds
            if start.isFinite, end.isFinite, now >= start - 0.5, now <= end { return max(0, end - now) }
        }
        return 0
    }
    private(set) var ffmpegPlayer: KSMEPlayer?
    private(set) var isUsingFFmpegBackend = false
    /// Where the song is, or nil when no sound is coming out.
    var soundPosition: Double? {
        isPlayerConfirmedPlaying ? livePlaybackTimeNow() : nil
    }

    /// The song was started but iOS kept the speaker from it. False while a stream is only loading.
    var needsPlaybackRetry: Bool {
        isAudioInterrupted || lastSessionActivationFailed || playerIsRunning != true
    }

    /// Records when Siri initiated a playback start attempt so interruption `.ended` handling can recover cleanly.
    func recordSiriStartAttempt() {
        lastSiriStartAt = Date()
    }

    /// Tries once more to start the song Siri was asked for.
    func retrySiriStart(mayMix: Bool) -> Bool {
        guard !userDidPause, currentItem != nil else { return false }
        lastSiriStartAt = Date()
        mayMixForSiri = mayMix
        defer { mayMixForSiri = false }
        guard tryActivatePlaybackAudioSession() else { return false }
        isAudioInterrupted = false
        shouldResumeAfterInterruption = false
        let allowRemoteRecovery = !AVAudioSession.sharedInstance().isOtherAudioPlaying
        let started = performSingleResumeAttempt(
            triggerRecoveryIfInactive: false,
            fromInterruption: true,
            allowRemoteRecovery: allowRemoteRecovery
        )
        if started && isMixingForSiriFallback {
            scheduleSiriMixAudioSessionUpgrade()
        }
        return started
    }

    /// When Siri fallback had to activate `.mixWithOthers`, re-assert exclusive `.playback` once Siri finishes
    /// speaking so Lock Screen / CarPlay Now Playing controls are restored.
    private func scheduleSiriMixAudioSessionUpgrade() {
        let gen = playbackIntentGeneration
        siriMixUpgradeTask?.cancel()
        siriMixUpgradeTask = Task { @MainActor [weak self] in
            let delays: [UInt64] = [
                1_000_000_000, 1_500_000_000, 2_000_000_000, 2_500_000_000, 3_000_000_000
            ]
            for delayNs in delays {
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled,
                      let self,
                      self.isMixingForSiriFallback,
                      self.playbackIntentGeneration == gen,
                      !self.userDidPause,
                      let item = self.currentItem else {
                    return
                }
                let session = AVAudioSession.sharedInstance()
                guard !self.isAudioInterrupted, !session.isOtherAudioPlaying else {
                    continue
                }
                do {
                    try session.setCategory(.playback, mode: .default, options: [])
                    try session.setActive(true)
                    self.isMixingForSiriFallback = false
                    self.siriMixUpgradeTask = nil
                    self.updateNowPlayingInfo(for: item)
                    DebugLogBuffer.shared.append("MJRM upgraded Siri mixing audio session to exclusive playback")
                    return
                } catch {
                    DebugLogBuffer.shared.append("MJRM Siri audio session upgrade deferred: \(error.localizedDescription)")
                }
            }
        }
    }

    private(set) var isUsingEqualizerBackend = false
    @ObservationIgnored private var crossfadeTriggeredForCurrentTrack = false

    @ObservationIgnored var externalQueueNextHandler: ((Bool) -> Bool)? {
        didSet { isPlayingJam = false }
    }
    /// The song belongs to a Jam, which keeps its own history. It stays out of the app's history, stats and suggestions.
    @ObservationIgnored var isPlayingJam = false {
        didSet {
            if isPlayingJam && !oldValue {
                endWrappedSession(didFinishTrack: false)
            }
        }
    }
    /// Asked first when a song ends. True means somebody else picks the next song: the host of a Jam.
    @ObservationIgnored var songEndedHandler: (() -> Bool)?
    /// A Jam may have to start the music while the phone is locked. iOS allows that only for sound that can mix.
    @ObservationIgnored var mayStartFromBackground = false
    /// Set only during `retrySiriStart`. Siri's card can leave the app marked as interrupted after Siri is done.
    @ObservationIgnored private var mayMixForSiri = false
    @ObservationIgnored private var isMixingForSiriFallback = false
    @ObservationIgnored private var siriMixUpgradeTask: Task<Void, Never>?
    @ObservationIgnored private(set) var lastSiriStartAt = Date.distantPast
    @ObservationIgnored private var lastSessionActivationFailed = false
    @ObservationIgnored private var lastEndedItemID: UUID?
    @ObservationIgnored private var lastEndedAt = Date.distantPast
    @ObservationIgnored var externalQueuePreviousHandler: (() -> Bool)?
    @ObservationIgnored private let docsURL = MediaItem.documentsDirectory
    private var timeObserverToken: Any?
    private var playerItemStatusObservation: NSKeyValueObservation?
    private var playerReadyStatusObservation: NSKeyValueObservation?
    private var playerTimeControlObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failedToPlayToEndObserver: NSObjectProtocol?
    private var playbackStalledObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var mediaServicesResetObserver: NSObjectProtocol?
    private var memoryWarningObserver: NSObjectProtocol?
    private var didBecomeActiveObserver: NSObjectProtocol?
    private var networkPathObserver: NSObjectProtocol?
    @ObservationIgnored private(set) var isAudioInterrupted = false
    @ObservationIgnored private var shouldResumeAfterInterruption = false
    @ObservationIgnored private var isRecoveringFromConfigChange = false
    @ObservationIgnored private var lastUnintendedConfigPauseAt = Date.distantPast
    @ObservationIgnored private var pausedByOutputDisconnect = false
    @ObservationIgnored private var interruptionResumeTask: Task<Void, Never>?
    @ObservationIgnored private var userDidPause = false
    @ObservationIgnored private var restoredPausedOnLaunch = false
    @ObservationIgnored private var hasObservedPlaybackAdvance = false
    @ObservationIgnored private(set) var lastPlaybackStartAt = Date.distantPast
    private(set) var playbackIntentGeneration: UInt64 = 0
    @ObservationIgnored private var startupAutoPlayTask: Task<Void, Never>?
    @ObservationIgnored private var lockScreenGuardTask: Task<Void, Never>?
    @ObservationIgnored private var remoteResumeVerifyTask: Task<Void, Never>?
    @ObservationIgnored private var playbackStallRecoveryTask: Task<Void, Never>?
    @ObservationIgnored private var routeChangeVerifyTask: Task<Void, Never>?
    @ObservationIgnored private var externalVideoPauseDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var audioPlayerPausedDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var suppressExternalVideoPauseUntil = Date.distantPast
    @ObservationIgnored private var lastAudioPlayerPausedKickUptime: TimeInterval = 0
    var isAudioSessionInterrupted: Bool { isAudioInterrupted }
    var isUserPaused: Bool { userDidPause }
    var isAutoPlayOnBluetoothEnabled: Bool { AppSettings.isAutoPlayOnBluetoothEnabled }
    var hasActiveInterruptionResumeTask: Bool { interruptionResumeTask != nil }
    var hasActiveOrInterruptedPlayback: Bool {
        isPlaying || isAudioInterrupted || shouldResumeAfterInterruption
    }
    var isPlaybackTransitioningOrInterrupted: Bool {
        isPlaying || isAudioInterrupted || shouldResumeAfterInterruption
            || isRecoveringFromConfigChange || pendingAutoDiscoverTask != nil
            || queuedRemoteResolveTask != nil || remoteRetryTask != nil
    }
    private var isActivePlayerRemote: Bool {
        remoteStreamSourceURL != nil && !isUsingEqualizerBackend
    }
    private var ffmpegTimeTimer: Timer?
    private var ksBridge: KSMEPlayerBridge?
    private var isScrubbing = false
    @ObservationIgnored private var seekSettlingUntil: Date = .distantPast
    @ObservationIgnored private var seekSettlingTarget: Double = 0
    @ObservationIgnored private var seekGeneration: UInt64 = 0
    @ObservationIgnored private var pendingInitialSeekTime: Double?
    /// When the seek now loading started (nil when none is): taps while it loads are folded into one.
    @ObservationIgnored private var seekStartedAt: Date?
    @ObservationIgnored private var queuedSeekTarget: Double?
    @ObservationIgnored private var lastWrappedHeartbeatUptime: TimeInterval = 0
    @ObservationIgnored private var currentPlaybackInstanceID: UInt64 = 0
    @ObservationIgnored private var hasActiveWrappedSession = false
    @ObservationIgnored private var lastFFmpegObservedTime: Double = 0
    @ObservationIgnored private var lastFFmpegAdvanceUptime: TimeInterval = 0
    @ObservationIgnored private var ffmpegStallRecoveryAttempts: Int = 0
    @ObservationIgnored private var thumbnailLoadInFlight: Set<String> = []
    @ObservationIgnored private var thumbnailLoadTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeNowPlayingThumbnailPath: String?
    @ObservationIgnored private var failedYouTubeThumbnailIDs: Set<String> = []
    private(set) var remoteStreamSourceURL: URL?
    @ObservationIgnored private var remoteStreamProxiedPort: UInt16?
    @ObservationIgnored private var remoteStreamStartPathGeneration: UInt64 = 0
    @ObservationIgnored private var remoteAttemptToken = UUID()
    @ObservationIgnored private var remotePlaybackFallbackQueue: [RemoteStreamCandidate] = []
    @ObservationIgnored private var remoteFallbackRetryHandler: (@MainActor () async -> [RemoteStreamCandidate]?)?
    @ObservationIgnored private var remoteFreshRetryCount: Int = 0
    @ObservationIgnored private var lastCleanProgressAdvanceAnchor: Double = 0
    @ObservationIgnored private var lastPrematureEOFResetAnchor: Double = 0
    @ObservationIgnored private var remoteTerminalFailureHandler: (@MainActor () -> Bool)?
    @ObservationIgnored private var remoteTrackTitle: String = ""
    @ObservationIgnored private var remoteTrackArtist: String?
    @ObservationIgnored private var remoteTrackSourceVideoID: String?
    @ObservationIgnored private var remoteTrackDurationSeconds: Double?
    @ObservationIgnored private var remoteLoadWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var remoteRetryTask: Task<Void, Never>?
    @ObservationIgnored private var prematureRemoteEOFRetryCount: Int = 0
    @ObservationIgnored private var consecutiveQuickLocalFailures: Int = 0
    private enum SkipDirection {
        case next
        case previous
    }
    @ObservationIgnored private var lastSkipActionUptime: TimeInterval = 0
    @ObservationIgnored private var lastSkipActionDirection: SkipDirection?
    @ObservationIgnored private var lastSkipActionItemID: UUID?
    @ObservationIgnored private var lastSkipActionIntentGen: UInt64 = 0
    @ObservationIgnored private var didTriggerNearEndPrewarmForItemID: UUID?

    private var existingIDsByPath: [String: UUID] = [:]
    private var existingOtherIDsByPath: [String: UUID] = [:]
    private var existingFolderIDsByPath: [String: UUID] = [:]
    private var durationsByPath: [String: Double] = [:]
    private var titlesByPath: [String: String] = [:]
    private var artistsByPath: [String: String] = [:]
    private var albumsByPath: [String: String] = [:]
    private var metadataLoadedPaths: Set<String> = []
    private var metadataLoadTask: Task<Void, Never>?
    @ObservationIgnored private var spotlightIndexTask: Task<Void, Never>?
    @ObservationIgnored private var pendingAutoDiscoverTask: Task<Void, Never>?
    @ObservationIgnored private var activeAutoDiscoverTaskID: UUID?
    @ObservationIgnored private var isExecutingAutoDiscoverTask = false
    @ObservationIgnored private var isExecutingQueuedRemoteResolveTask = false
    @ObservationIgnored private var pendingLibraryStateSaveTask: Task<Void, Never>?
    @ObservationIgnored private let playlistsFile = RecordFile<[Playlist]>(
        url: LibraryRestore.appLibrary.appSupport.appendingPathComponent("playlists.json")
    )
    @ObservationIgnored private let libraryStateFile = RecordFile<LibraryPersistedState>(
        url: LibraryRestore.appLibrary.appSupport.appendingPathComponent("library_state.json")
    )
    @ObservationIgnored private let libraryStateSaveQueue = DispatchQueue(label: "com.personal.musicplayer.libraryStateSave", qos: .utility)
    @ObservationIgnored private var lockScreenTransitionTaskID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var lockScreenTransitionGeneration: UInt64 = 0
    @ObservationIgnored private var lockScreenTransitionTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var transitionSilencePlayer: AVAudioPlayer?
    @ObservationIgnored private var transitionSilenceTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var didAttemptAudioRescueForCurrentItem = false
    @ObservationIgnored private var didRepairProtectionThisLaunch = false
    @ObservationIgnored private var needsProtectionRepairRetry = false
    @ObservationIgnored private var protectedDataObserver: NSObjectProtocol?
    @ObservationIgnored private var itemsByPath: [String: MediaItem] = [:]
    @ObservationIgnored private var itemsByPathValid = false
    @ObservationIgnored private var duplicateFileNamesCache: Set<String> = []
    @ObservationIgnored private var uniqueItemsByFileName: [String: MediaItem] = [:]
    @ObservationIgnored private var fileNameIndexValid = false
    @ObservationIgnored private var videoIDToRelativePath: [String: String] = [:]
    @ObservationIgnored private var videoIDIndexValid = false
    @ObservationIgnored private var playlistMembershipByID: [UUID: (count: Int, first: String?, last: String?, resolvedPaths: Set<String>, bareKeys: Set<String>)] = [:]
    @ObservationIgnored private var playlistMembershipCacheValid = false
    @ObservationIgnored private var playabilityCache: [String: (fileSize: Int64, mtimeSec: Int, mtimeNsec: Int, isPlayable: Bool)] = [:]
    @ObservationIgnored private let playabilityCacheLock = NSLock()
    @ObservationIgnored private(set) var folderHasImages: Set<String> = []
    @ObservationIgnored private var pendingPlaylistsSaveTask: Task<Void, Never>?
    @ObservationIgnored private var lastSiriPlaylistSignature: String = ""
    @ObservationIgnored private var capturedImportPlaylistBaselines: Set<UUID> = []
    @ObservationIgnored private var resumePlaylistTrackPath: String?

    init() {
        KSOptions.canBackgroundPlay = true
        KSOptions.secondPlayerType = KSMEPlayer.self
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                LocalMediaCacheProxy.shared.start()
                let appState = UIApplication.shared.applicationState
                self.isInBackground = (appState == .background)
                self.isAppActive = (appState == .active)
                if appState == .background {
                    MainThreadHangWatchdog.shared.setPaused(true)
                }
            }
        } else {
            Task { @MainActor [weak self] in
                LocalMediaCacheProxy.shared.start()
                let appState = UIApplication.shared.applicationState
                self?.isInBackground = (appState == .background)
                self?.isAppActive = (appState == .active)
                if appState == .background {
                    MainThreadHangWatchdog.shared.setPaused(true)
                }
            }
        }
        setupAudioSession()
        setupAudioNotifications()
        setupLockScreenPlaybackGuard()
        setupForegroundTracking()
        setupRemoteCommands()
        setupEqualizerCallbacks()
        _ = LibraryRestore.recoverAtLaunch
        loadPlaylists()
        loadPlaylistCovers()
        loadLibraryState()
        loadLocalFiles()
        populateLaunchRandomizedQueue()
        PlaylistTimeMachineService.shared.ensureBaselinesIfNeeded(
            for: playlists,
            items: items,
            metadataByPath: customMetadataByPath
        )
    }

    deinit {
        if let token = timeObserverToken, let player {
            player.removeTimeObserver(token)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        if let failedToPlayToEndObserver {
            NotificationCenter.default.removeObserver(failedToPlayToEndObserver)
        }
        if let playbackStalledObserver {
            NotificationCenter.default.removeObserver(playbackStalledObserver)
        }
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
        if let mediaServicesResetObserver {
            NotificationCenter.default.removeObserver(mediaServicesResetObserver)
        }
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        interruptionResumeTask?.cancel()
        lockScreenGuardTask?.cancel()
        remoteResumeVerifyTask?.cancel()
        playbackStallRecoveryTask?.cancel()
        routeChangeVerifyTask?.cancel()
        externalVideoPauseDebounceTask?.cancel()
        if let lockScreenObserver {
            NotificationCenter.default.removeObserver(lockScreenObserver)
        }
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
        }
        if let willTerminateObserver {
            NotificationCenter.default.removeObserver(willTerminateObserver)
        }
        if let didBecomeActiveObserver {
            NotificationCenter.default.removeObserver(didBecomeActiveObserver)
        }
        if let networkPathObserver {
            NotificationCenter.default.removeObserver(networkPathObserver)
        }
        if let protectedDataObserver {
            NotificationCenter.default.removeObserver(protectedDataObserver)
        }
        metadataLoadTask?.cancel()
        pendingAutoDiscoverTask?.cancel()
        pendingLibraryStateSaveTask?.cancel()
        pendingPlaylistsSaveTask?.cancel()
    }

    private func setupAudioSession() {
        // Configure the playback category at launch without eagerly calling setActive(true)
        // before playback starts — cold-launching in the background (e.g. via Siri while Siri
        // still owns the audio session) otherwise triggers AVAudioSessionErrorInsufficientPriority
        // and surfaces a spurious "Audio session error: Session activation failed" alert.
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
        } catch {
            DebugLogBuffer.shared.append("MJRM setupAudioSession category failed: \(error.localizedDescription)")
        }
    }

    @ObservationIgnored private var lockScreenObserver: NSObjectProtocol?
    @ObservationIgnored private var foregroundObserver: NSObjectProtocol?
    /// While the app is in the background nothing on screen shows the time, so it's published twice a second
    /// instead of twenty times (less work for the phone while the screen is locked).
    @ObservationIgnored private(set) var isInBackground = false
    @ObservationIgnored private var isAppActive = true

    func suppressExternalVideoPause(for duration: TimeInterval = 0.45) {
        let candidate = Date().addingTimeInterval(max(0.1, duration))
        if candidate > suppressExternalVideoPauseUntil {
            suppressExternalVideoPauseUntil = candidate
        }
        externalVideoPauseDebounceTask?.cancel()
        externalVideoPauseDebounceTask = nil
    }

    nonisolated static func timeWorthPublishing(_ new: Double, previous: Double, inBackground: Bool) -> Bool {
        !inBackground || abs(new - previous) >= 0.5
    }

    /// Locking the screen sometimes stopped the song: iOS pauses a player that was showing video, and the app still
    /// thought it was playing. For a few seconds after going to the background, a song the app is playing that the
    /// player stopped on its own is started again — while holding a short UIBackgroundTask so iOS never suspends us
    /// before the check runs, and strictly respecting `userDidPause` & `isAudioInterrupted`.
    private func setupLockScreenPlaybackGuard() {
        lockScreenObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isInBackground = true
            self.isAppActive = false
            self.updateProgressTimersForBackgroundState(true)
            self.externalVideoPauseDebounceTask?.cancel()
            self.externalVideoPauseDebounceTask = nil
            self.flushLibraryStateInBackground()
            ListeningWrappedService.shared.flushDiskSave()
            self.trimThumbnailsIfNeeded(maxEntries: 60)
            MainThreadHangWatchdog.shared.setPaused(true)
            // Immediately release idle ML models on background entry (unless an overnight BGProcessing
            // allowance is active) so Siri / lock-screen audio stays below iOS's background Jetsam ceiling
            // while preserving ForcedAligner's `.ready` status.
            if !BGProcessingMLAllowance.isActive {
                Task(priority: .utility) {
                    await ForcedAligner.shared.releaseModelKeepingReadyStatus()
                    await WhisperTranscriptionEngine.shared.releaseModelIfIdleKeepingStatus()
                }
            }
            if !self.isPlaying, let item = self.currentItem {
                // Guarantee Lock Screen / Control Center shows the Play triangle (▶), never the two pause lines (||),
                // when leaving the app while paused.
                self.updateNowPlayingInfo(for: item)
            }
            guard self.isPlaying, !self.userDidPause, !self.isAudioInterrupted else { return }
            MainActor.assumeIsolated { self.beginLockScreenTransitionTask() }
            self.lockScreenGuardTask?.cancel()
            self.lockScreenGuardTask = Task { @MainActor [weak self] in
                for delayNs: UInt64 in [
                    150_000_000, 350_000_000, 500_000_000, 500_000_000,
                    500_000_000, 500_000_000, 500_000_000, 500_000_000
                ] {
                    try? await Task.sleep(nanoseconds: delayNs)
                    guard !Task.isCancelled,
                          let self,
                          self.isInBackground,
                          self.isPlaying,
                          !self.userDidPause,
                          !self.isAudioInterrupted else { return }
                    if self.interruptionResumeTask != nil { continue }
                    if Self.playerStoppedOnItsOwn(appIsPlaying: self.isPlaying, playerIsRunning: self.playerIsRunning) {
                        DebugLogBuffer.shared.append("MJRM playback stopped after going to the background; resuming")
                        _ = self.performSingleResumeAttempt(triggerRecoveryIfInactive: false, fromInterruption: false)
                    }
                }
                self?.lockScreenGuardTask = nil
            }
        }
    }

    @ObservationIgnored private var resignActiveObserver: NSObjectProtocol?
    @ObservationIgnored private var willTerminateObserver: NSObjectProtocol?

    private func setupForegroundTracking() {
        // The video window when leaving the app follows the setting (off unless turned on).
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isAppActive = false
            self.externalVideoPauseDebounceTask?.cancel()
            self.externalVideoPauseDebounceTask = nil
            self.ffmpegPlayer?.pipController?.canStartPictureInPictureAutomaticallyFromInline =
                AppSettings.showsVideoWindowWhenLeavingApp
            ListeningWrappedService.shared.flushDiskSave()
            if !self.isPlaying, let item = self.currentItem {
                self.updateNowPlayingInfo(for: item)
            }
        }
        willTerminateObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.flushStateBeforeTermination()
            ListeningWrappedService.shared.flushDiskSave()
        }
        didBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isAppActive = true
            self.isInBackground = false
            self.updateProgressTimersForBackgroundState(false)
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainThreadHangWatchdog.shared.setPaused(false)
            MainActor.assumeIsolated { LocalMediaCacheProxy.shared.start() }
            guard let self else { return }
            self.isInBackground = false
            self.updateProgressTimersForBackgroundState(false)
            self.lockScreenGuardTask?.cancel()
            self.lockScreenGuardTask = nil
            SongIdentificationService.shared.notifyImportStateChanged()
            self.retryUnreadableRecords()
            if self.hasLoadedLibraryRecords {
                self.runAutoStorageCleanupIfNeeded()
            }
            if self.needsProtectionRepairRetry {
                self.repairLibraryFileProtectionIfNeeded(urls: self.items.filter { !$0.relativePath.hasPrefix("__remote__/") }.map(\.fileURL))
            }
            self.refreshTimeNow()
        }
        networkPathObserver = NotificationCenter.default.addObserver(
            forName: NetworkStatus.pathDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.prewarmNextQueuedTracks()
            guard self.isActivePlayerRemote,
                  self.isPlaying,
                  !self.userDidPause,
                  !self.isAudioInterrupted else { return }
            self.triggerPlaybackStallRecovery(reason: "network path changed")
        }
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.retryUnreadableRecords()
            guard self.needsProtectionRepairRetry else { return }
            self.repairLibraryFileProtectionIfNeeded(urls: self.items.filter { !$0.relativePath.hasPrefix("__remote__/") }.map(\.fileURL))
        }
    }

    /// Relaxes iOS file protection from `.complete` / `.completeUnlessOpen` to `.completeUntilFirstUserAuthentication`
    /// so files moved from `Inbox`, `URLSession` background downloads, or external pickers remain readable while the screen is locked.
    @discardableResult
    nonisolated static func ensureLockScreenReadableProtection(at url: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return true }
        var allOK = true
        func relaxSingle(_ target: URL) {
            let current = (try? fm.attributesOfItem(atPath: target.path)[.protectionKey] as? FileProtectionType)
            if current == .complete || current == .completeUnlessOpen {
                do {
                    try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: target.path)
                } catch {
                    allOK = false
                }
            }
        }
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            relaxSingle(url)
            if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: nil) {
                for case let child as URL in enumerator {
                    relaxSingle(child)
                }
            }
        } else {
            relaxSingle(url)
        }
        return allOK
    }

    private func repairLibraryFileProtectionIfNeeded(urls: [URL]) {
        guard !urls.isEmpty || !didRepairProtectionThisLaunch else { return }
        let cacheDir = LocalMediaCacheProxy.proxyCacheDirectory
        needsProtectionRepairRetry = false
        Task.detached(priority: .utility) { [weak self] in
            var anyFailed = false
            for fileURL in urls {
                if !Self.ensureLockScreenReadableProtection(at: fileURL) {
                    anyFailed = true
                }
            }
            if !Self.ensureLockScreenReadableProtection(at: cacheDir) {
                anyFailed = true
            }
            let repairFailed = anyFailed
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.needsProtectionRepairRetry = repairFailed
                if !repairFailed {
                    self.didRepairProtectionThisLaunch = true
                }
            }
        }
    }

    func holdLockScreenTransitionAssertion() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                guard isInBackground || UIApplication.shared.applicationState != .active else { return }
                beginLockScreenTransitionTask()
            }
        } else {
            Task { @MainActor [weak self] in
                guard let self, self.isInBackground || UIApplication.shared.applicationState != .active else { return }
                self.beginLockScreenTransitionTask()
            }
        }
    }

    @MainActor
    private func beginLockScreenTransitionTask() {
        lockScreenTransitionGeneration &+= 1
        let gen = lockScreenTransitionGeneration
        let previousTaskID = lockScreenTransitionTaskID
        lockScreenTransitionTaskID = UIApplication.shared.beginBackgroundTask(withName: "MuseJRM.LockScreenPlayback") { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.lockScreenTransitionGeneration == gen else { return }
                self.endLockScreenTransitionTask()
            }
        }
        if previousTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(previousTaskID)
        }
        lockScreenTransitionTimeoutTask?.cancel()
        lockScreenTransitionTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            guard !Task.isCancelled, let self, self.lockScreenTransitionGeneration == gen else { return }
            self.endLockScreenTransitionTask()
        }
    }

    @MainActor
    private func endLockScreenTransitionTask() {
        lockScreenTransitionTimeoutTask?.cancel()
        lockScreenTransitionTimeoutTask = nil
        guard lockScreenTransitionTaskID != .invalid else { return }
        let idToEnd = lockScreenTransitionTaskID
        lockScreenTransitionTaskID = .invalid
        UIApplication.shared.endBackgroundTask(idToEnd)
    }

    /// Marks that real playback has advanced on the active engine, stopping any transition silence bridge
    /// and releasing the Lock Screen background task assertion early.
    private func markPlaybackObservedAdvance() {
        hasObservedPlaybackAdvance = true
        stopTransitionSilenceBridge()
        if let item = currentItem, !hasActiveWrappedSession, isConfirmedPlayingForWrapped() {
            syncWrappedSessionStart(for: item)
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { endLockScreenTransitionTask() }
        } else {
            Task { @MainActor [weak self] in self?.endLockScreenTransitionTask() }
        }
    }

    /// Keeps the exclusive `.playback` audio session alive across brief background engine teardown ->
    /// remote resolve / stream-open gaps (bounded to 20s max; never mixes with other apps).
    func startTransitionSilenceBridge() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { startTransitionSilenceBridgeOnMain() }
        } else {
            Task { @MainActor [weak self] in self?.startTransitionSilenceBridgeOnMain() }
        }
    }

    @MainActor
    private func startTransitionSilenceBridgeOnMain() {
        pauseWrappedSession()
        guard isInBackground, !isAudioInterrupted, !userDidPause else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playback || session.mode != .default || !session.categoryOptions.isEmpty {
                try session.setCategory(.playback, mode: .default, options: [])
            }
            try session.setActive(true)
            if transitionSilencePlayer?.isPlaying != true {
                let silent = try AVAudioPlayer(data: ImportKeepAlive.silentWAV(seconds: 2))
                silent.numberOfLoops = -1
                silent.volume = 1.0
                silent.prepareToPlay()
                guard silent.play() else {
                    transitionSilencePlayer = nil
                    return
                }
                transitionSilencePlayer = silent
            }
        } catch {
            return
        }
        transitionSilenceTimeoutTask?.cancel()
        transitionSilenceTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled else { return }
            self?.stopTransitionSilenceBridgeOnMain()
        }
    }

    func stopTransitionSilenceBridge() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { stopTransitionSilenceBridgeOnMain() }
        } else {
            Task { @MainActor [weak self] in self?.stopTransitionSilenceBridgeOnMain() }
        }
    }

    @MainActor
    private func stopTransitionSilenceBridgeOnMain() {
        transitionSilenceTimeoutTask?.cancel()
        transitionSilenceTimeoutTask = nil
        if let bridgePlayer = transitionSilencePlayer {
            bridgePlayer.stop()
            transitionSilencePlayer = nil
        }
    }

    /// Brings the shown time up to date right away (coming back from the background).
    private func refreshTimeNow() {
        guard !isScrubbing else { return }
        if isUsingFFmpegBackend {
            if let elapsed = ffmpegPlayer?.currentPlaybackTime, elapsed.isFinite, elapsed >= 0 { currentTime = elapsed }
        } else if isUsingEqualizerBackend {
            let elapsed = equalizerPlayer.liveCurrentTime()
            if elapsed.isFinite, elapsed >= 0 { currentTime = elapsed }
        } else if let player {
            let elapsed = CMTimeGetSeconds(player.currentTime())
            if elapsed.isFinite, elapsed >= 0 { currentTime = elapsed }
        }
    }

    /// Whether the active player is actually running (nil when there's no player).
    private var playerIsRunning: Bool? {
        if isUsingFFmpegBackend { return ffmpegPlayer?.isPlaying }
        if isUsingEqualizerBackend { return equalizerPlayer.isEngineActive }
        guard let player else { return nil }
        return player.timeControlStatus != .paused
    }

    /// Stricter check requiring confirmed audio rendering (excludes AVPlayer's `.waitingToPlayAtSpecifiedRate`).
    private var isPlayerConfirmedPlaying: Bool {
        if isUsingFFmpegBackend { return ffmpegPlayer?.isPlaying == true }
        if isUsingEqualizerBackend { return equalizerPlayer.isEngineActive }
        return player?.timeControlStatus == .playing
    }

    /// The app means to be playing but the player stopped without being told to.
    static func playerStoppedOnItsOwn(appIsPlaying: Bool, playerIsRunning: Bool?) -> Bool {
        appIsPlaying && playerIsRunning == false
    }

    nonisolated static func shouldAttemptResumeAfterInterruption(
        wasPlayingBeforeInterruption: Bool,
        optionsRaw: UInt,
        userDidPause: Bool = false
    ) -> Bool {
        guard wasPlayingBeforeInterruption, !userDidPause else { return false }
        let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
        return options.contains(.shouldResume)
    }

    /// Preserves resume intent across nested `.began` notifications and `AVAudioEngineConfigurationChange`
    /// races (e.g. Siri switching Bluetooth A2DP -> HFP right before `.began`), while strictly honoring `userDidPause`.
    nonisolated static func preserveResumeIntentOnInterruptionBegan(
        userDidPause: Bool,
        isPlaying: Bool,
        playerIsRunning: Bool?,
        existingShouldResume: Bool,
        isRecoveringFromConfigChange: Bool,
        hasActiveRemoteRetry: Bool = false,
        hasPendingTrackTransition: Bool = false
    ) -> Bool {
        guard !userDidPause else { return false }
        return isPlaying || (playerIsRunning == true) || existingShouldResume || isRecoveringFromConfigChange || hasActiveRemoteRetry || hasPendingTrackTransition
    }

    nonisolated static func shouldPauseOnOldDeviceUnavailable(
        isAudioInterrupted: Bool,
        currentRouteHasExternalOutput: Bool
    ) -> Bool {
        !isAudioInterrupted && !currentRouteHasExternalOutput
    }

    nonisolated static func shouldAutoPlayOnBluetoothRouteChange(
        isEnabled: Bool,
        isPlaying: Bool,
        isAudioInterrupted: Bool,
        userDidPause: Bool,
        pausedByOutputDisconnect: Bool,
        hasCurrentItem: Bool,
        isOtherAudioPlaying: Bool,
        previousRouteWasBluetooth: Bool,
        currentRouteIsBluetooth: Bool,
        restoredPausedOnLaunch: Bool = false
    ) -> Bool {
        guard isEnabled,
              !isPlaying,
              !isAudioInterrupted,
              !isOtherAudioPlaying,
              currentRouteIsBluetooth,
              !previousRouteWasBluetooth else {
            return false
        }
        return !userDidPause || restoredPausedOnLaunch || pausedByOutputDisconnect || !hasCurrentItem
    }

    nonisolated static func hasExternalAudioOutput(_ route: AVAudioSessionRouteDescription) -> Bool {
        route.outputs.contains { port in
            switch port.portType {
            case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .headphones, .airPlay, .carAudio, .usbAudio, .lineOut:
                return true
            default:
                return false
            }
        }
    }

    private func setupAudioNotifications() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let info = notification.userInfo,
                  let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

            switch type {
            case .began:
                self.stopTransitionSilenceBridge()
                let reason = (info[AVAudioSessionInterruptionReasonKey] as? UInt)
                    .flatMap(AVAudioSession.InterruptionReason.init(rawValue:))
                if reason == .builtInMicMuted {
                    // Playback-only app has no active microphone input.
                    return
                }
                self.pauseWrappedSession()
                let wasSuspended = (reason == .appWasSuspended)
                    || ((info["AVAudioSessionInterruptionWasSuspendedKey"] as? Bool) == true)
                if wasSuspended {
                    // iOS delivers `.appWasSuspended` on wake without a matching `.ended` — never wedge `isAudioInterrupted`.
                    self.isAudioInterrupted = false
                    self.shouldResumeAfterInterruption = false
                    self.isRecoveringFromConfigChange = false
                    if self.isPlaying || (self.playerIsRunning == true) {
                        self.pausePlayback(clearInterruptionIntent: false)
                    }
                    return
                }
                if #available(iOS 17.0, *), reason == .routeDisconnected {
                    // iOS 17+ can post `.routeDisconnected` without `.ended`; pause cleanly without wedging interruption state.
                    let hadActivePlayback = !self.userDidPause && (
                        self.isPlaying
                        || (self.playerIsRunning == true)
                        || self.pendingAutoDiscoverTask != nil
                        || self.queuedRemoteResolveTask != nil
                    )
                    self.isAudioInterrupted = false
                    self.shouldResumeAfterInterruption = false
                    self.isRecoveringFromConfigChange = false
                    if hadActivePlayback {
                        self.pause()
                        self.pausedByOutputDisconnect = true
                    }
                    return
                }
                self.externalVideoPauseDebounceTask?.cancel()
                self.externalVideoPauseDebounceTask = nil
                let recentlyConfigPaused = !self.userDidPause && (
                    self.isRecoveringFromConfigChange
                    || Date().timeIntervalSince(self.lastUnintendedConfigPauseAt) < 1.5
                )
                let wasActive = Self.preserveResumeIntentOnInterruptionBegan(
                    userDidPause: self.userDidPause,
                    isPlaying: self.isPlaying,
                    playerIsRunning: self.playerIsRunning,
                    existingShouldResume: self.shouldResumeAfterInterruption,
                    isRecoveringFromConfigChange: recentlyConfigPaused,
                    hasActiveRemoteRetry: self.remoteRetryTask != nil,
                    hasPendingTrackTransition: self.pendingAutoDiscoverTask != nil || self.queuedRemoteResolveTask != nil
                )
                self.isAudioInterrupted = true
                self.shouldResumeAfterInterruption = wasActive
                self.interruptionResumeTask?.cancel()
                self.interruptionResumeTask = nil
                self.audioPlayerPausedDebounceTask?.cancel()
                self.audioPlayerPausedDebounceTask = nil
                if self.isPlaying || (self.playerIsRunning == true) {
                    self.pausePlayback(clearInterruptionIntent: false)
                }
            case .ended:
                self.isAudioInterrupted = false
                self.isRecoveringFromConfigChange = false
                let wasPlayingBefore = self.shouldResumeAfterInterruption
                let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let recentlyStartedBySiri = !self.userDidPause
                    && self.currentItem != nil
                    && Date().timeIntervalSince(self.lastSiriStartAt) <= 12.0
                let shouldResume = Self.shouldAttemptResumeAfterInterruption(
                    wasPlayingBeforeInterruption: wasPlayingBefore,
                    optionsRaw: optionsValue,
                    userDidPause: self.userDidPause
                ) || (recentlyStartedBySiri && (wasPlayingBefore || self.isPlaying))
                if shouldResume && self.currentItem != nil {
                    self.shouldResumeAfterInterruption = false
                    self.userDidPause = false
                    self.resumeAfterInterruptionWithRetries()
                } else {
                    self.shouldResumeAfterInterruption = false
                    if self.isPlaying && self.playerIsRunning != true {
                        self.isPlaying = false
                        if let item = self.currentItem {
                            self.updateNowPlayingInfo(for: item)
                        }
                    }
                }
            @unknown default:
                break
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let info = notification.userInfo,
                  let reasonValue = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }

            let currentRoute = AVAudioSession.sharedInstance().currentRoute
            let previousRoute = info[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription

            if reason == .oldDeviceUnavailable {
                let stillHasExternalOutput = Self.hasExternalAudioOutput(currentRoute)
                if Self.shouldPauseOnOldDeviceUnavailable(
                    isAudioInterrupted: self.isAudioInterrupted,
                    currentRouteHasExternalOutput: stillHasExternalOutput
                ) {
                    let wasActivelyPlaying = self.isPlaying
                        || (self.playerIsRunning == true)
                        || self.pendingAutoDiscoverTask != nil
                        || self.queuedRemoteResolveTask != nil
                    self.pause()
                    if wasActivelyPlaying {
                        self.pausedByOutputDisconnect = true
                    }
                } else if self.isAudioInterrupted && !stillHasExternalOutput {
                    // Headphones unplugged during a call: never blast speaker audio when the call ends.
                    self.shouldResumeAfterInterruption = false
                }
            } else if reason == .newDeviceAvailable || reason == .categoryChange || reason == .routeConfigurationChange || reason == .override {
                if !self.userDidPause,
                   !self.isAudioInterrupted,
                   self.shouldResumeAfterInterruption,
                   self.currentItem != nil,
                   self.interruptionResumeTask == nil,
                   self.playerIsRunning != true {
                    self.resumeAfterInterruptionWithRetries()
                } else if reason == .newDeviceAvailable,
                          Self.shouldAutoPlayOnBluetoothRouteChange(
                              isEnabled: AppSettings.isAutoPlayOnBluetoothEnabled,
                              isPlaying: self.isPlaying,
                              isAudioInterrupted: self.isAudioInterrupted,
                              userDidPause: self.userDidPause,
                              pausedByOutputDisconnect: self.pausedByOutputDisconnect,
                              hasCurrentItem: self.currentItem != nil,
                              isOtherAudioPlaying: AVAudioSession.sharedInstance().isOtherAudioPlaying,
                              previousRouteWasBluetooth: previousRoute.map { Self.isBluetoothAudioOutput($0) } ?? false,
                              currentRouteIsBluetooth: Self.isBluetoothAudioOutput(currentRoute),
                              restoredPausedOnLaunch: self.restoredPausedOnLaunch
                          ) {
                    self.handleBluetoothConnectAutoPlay()
                } else if (reason == .newDeviceAvailable || reason == .routeConfigurationChange || reason == .override),
                          self.isPlaying,
                          !self.userDidPause,
                          !self.isAudioInterrupted,
                          !self.isUsingEqualizerBackend,
                          self.interruptionResumeTask == nil,
                          self.currentItem != nil {
                    // Active AVPlayer / KSMEPlayer can stall silently during codec/route switches without posting interruptionNotification.
                    self.scheduleRouteChangePlaybackCheck()
                }
            }
        }

        mediaServicesResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let savedItem = self.currentItem
            let resumeAt = self.clampedResumeTime(self.livePlaybackTimeNow(), for: savedItem)
            let wantResume = !self.userDidPause && (self.isPlaying || self.shouldResumeAfterInterruption)
            let wasDiscover = DiscoverQueueService.isPlayingFromDiscoverQueueSync
            let savedPlaylistID = self.activePlaylistID
            let savedScope = self.activeOfflineScope

            self.isAudioInterrupted = false
            self.shouldResumeAfterInterruption = false
            self.isRecoveringFromConfigChange = false
            self.interruptionResumeTask?.cancel()
            self.interruptionResumeTask = nil

            self.setupAudioSession()
            self.setupRemoteCommands()
            self.equalizerPlayer.recreateEngine()
            Task { @MainActor in ImportKeepAlive.shared.handleMediaServicesReset() }

            guard let savedItem else { return }
            if wantResume {
                if savedItem.relativePath.hasPrefix("__remote__/") {
                    self.recoverFailedRemoteTrackPlayback(for: savedItem, seekTo: resumeAt)
                } else {
                    self.reloadLocalTrackPreservingContext(
                        savedItem,
                        at: resumeAt,
                        playlistID: savedPlaylistID,
                        offlineScope: savedScope,
                        fromDiscoverQueue: wasDiscover
                    )
                }
            } else {
                self.stopCurrentEngines()
                self.currentItem = savedItem
                self.currentTime = resumeAt
                self.isPlaying = false
                self.userDidPause = true
                self.updateNowPlayingInfo(for: savedItem)
            }
        }

        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleMemoryWarning()
        }
    }

    private func scheduleRouteChangePlaybackCheck() {
        routeChangeVerifyTask?.cancel()
        let gen = playbackIntentGeneration
        let snapBefore = livePlaybackTimeNow()
        routeChangeVerifyTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled,
                  let self,
                  self.playbackIntentGeneration == gen,
                  self.isPlaying,
                  !self.userDidPause,
                  !self.isAudioInterrupted,
                  !self.isUsingEqualizerBackend else { return }
            if self.playerIsRunning == false {
                self.resumeAfterInterruptionWithRetries()
                return
            }
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled,
                  self.playbackIntentGeneration == gen,
                  self.isPlaying,
                  !self.userDidPause,
                  !self.isAudioInterrupted,
                  !self.isUsingEqualizerBackend else { return }
            let snapAfter = self.livePlaybackTimeNow()
            if Self.needsFrozenPlaybackRecovery(
                beforeTime: snapBefore,
                afterTime: snapAfter,
                userDidPause: self.userDidPause,
                isAudioInterrupted: self.isAudioInterrupted
            ) {
                self.resumeAfterInterruptionWithRetries()
            }
            self.routeChangeVerifyTask = nil
        }
    }

    private var lastBluetoothAutoPlayAt: Date = .distantPast
    private var bluetoothTakeoverTask: Task<Void, Never>?

    nonisolated static func isBluetoothAudioOutput(_ route: AVAudioSessionRouteDescription) -> Bool {
        route.outputs.contains { port in
            port.portType == .bluetoothA2DP || port.portType == .bluetoothHFP || port.portType == .bluetoothLE
        }
    }

    private func handleBluetoothConnectAutoPlay() {
        guard !isPlaying, !isAudioInterrupted else { return }
        guard !userDidPause || restoredPausedOnLaunch || pausedByOutputDisconnect || currentItem == nil else { return }
        let now = Date()
        guard now.timeIntervalSince(lastBluetoothAutoPlayAt) >= 4.0 else { return }
        lastBluetoothAutoPlayAt = now
        bluetoothTakeoverTask?.cancel()
        bluetoothTakeoverTask = Task { @MainActor [weak self] in
            // Wait 350ms for the iOS Bluetooth A2DP audio route to finish switching before calling play;
            // calling AVPlayer.play() at 0ms during routeChangeNotification can freeze the timer with no audio.
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self,
                  !Task.isCancelled,
                  !self.isAudioInterrupted,
                  !AVAudioSession.sharedInstance().isOtherAudioPlaying else { return }
            if let item = self.currentItem {
                guard !self.userDidPause || self.restoredPausedOnLaunch || self.pausedByOutputDisconnect else { return }
                let startTimeSnapshot = self.livePlaybackTimeNow()
                self.pausedByOutputDisconnect = false
                self.restoredPausedOnLaunch = false
                self.userDidPause = false
                _ = self.tryActivatePlaybackAudioSession()
                self.resume()
                if !self.isPlaying || self.playerIsRunning != true {
                    // Never throw away the user's current track on a transient route handoff — recover it cleanly!
                    self.resumeAfterInterruptionWithRetries()
                    return
                }
                // Verify 1.2s later that audio actually started advancing on ALL backends (EQ, FFmpeg, AVPlayer).
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !Task.isCancelled,
                      !self.userDidPause,
                      !self.isAudioInterrupted,
                      self.currentItem?.relativePath == item.relativePath else { return }
                let nowTime = self.livePlaybackTimeNow()
                if Self.needsFrozenPlaybackRecovery(
                    beforeTime: startTimeSnapshot,
                    afterTime: nowTime,
                    userDidPause: self.userDidPause,
                    isAudioInterrupted: self.isAudioInterrupted
                ) {
                    self.resumeAfterInterruptionWithRetries()
                }
            } else {
                _ = self.startBluetoothAutoPlay(forceTakeover: true)
            }
        }
    }

    /// Starts a random shuffled song from the user's playlists (or offline library if no playlists exist),
    /// activating a non-mixing `.playback` audio session so MuseJRM interrupts Apple Music and takes
    /// priority on Bluetooth headphones / car stereos. If the chosen playlist only has 1 song,
    /// end-of-track handling automatically transitions into the Discover Queue.
    @discardableResult
    func startBluetoothAutoPlay(forceTakeover: Bool = true) -> Bool {
        if isPlaying, currentItem != nil {
            return true
        }
        if forceTakeover {
            _ = tryActivatePlaybackAudioSession()
        }

        let nonEmptyPlaylists = playlists.compactMap { pl -> (id: UUID, tracks: [MediaItem])? in
            let tracks = items(in: pl)
            return tracks.isEmpty ? nil : (pl.id, tracks)
        }

        let started: Bool
        if let chosen = nonEmptyPlaylists.randomElement(),
           let firstTrack = chosen.tracks.randomElement() {
            isShuffleEnabled = true
            started = play(firstTrack, inPlaylist: chosen.id)
        } else {
            let offlineTracks = items.filter { !$0.relativePath.hasPrefix("__remote__/") }
            if let firstTrack = offlineTracks.randomElement() {
                isShuffleEnabled = true
                started = play(firstTrack)
            } else {
                // Offline library is empty — fall back to Discover Queue so Bluetooth/CarPlay still plays music.
                userDidPause = false
                restoredPausedOnLaunch = false
                holdLockScreenTransitionAssertion()
                startTransitionSilenceBridge()
                queuedRemoteResolveTask?.cancel()
                queuedRemoteResolveTask = nil
                playbackIntentGeneration &+= 1
                pendingAutoDiscoverTask?.cancel()
                let taskID = UUID()
                activeAutoDiscoverTaskID = taskID
                pendingAutoDiscoverTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isExecutingAutoDiscoverTask = true
                    defer {
                        if self.activeAutoDiscoverTaskID == taskID {
                            self.isExecutingAutoDiscoverTask = false
                            self.pendingAutoDiscoverTask = nil
                            self.activeAutoDiscoverTaskID = nil
                        }
                    }
                    _ = await DiscoverQueueService.shared.playNextAutoDiscover(after: nil, forceAdvance: true)
                }
                started = true
            }
        }

        if started && forceTakeover {
            // Car stereos often fire a delayed AVRCP Play command ~0.5–1.5s after Bluetooth connects,
            // which can briefly wake Apple Music. Re-assert our active playback session once if interrupted,
            // ONLY if iOS allows activating playback audio (never wiping an active phone call / Siri).
            bluetoothTakeoverTask?.cancel()
            bluetoothTakeoverTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                guard let self,
                      !Task.isCancelled,
                      !self.userDidPause,
                      !self.isAudioInterrupted,
                      self.currentItem != nil else { return }
                if !self.isPlaying || self.playerIsRunning == false {
                    if self.tryActivatePlaybackAudioSession() {
                        self.resume()
                    }
                }
            }
        }
        return started
    }

    func thumbnailSlot(for relativePath: String) -> MediaThumbnailSlot {
        if let existing = thumbnailSlots[relativePath] {
            if let img = thumbnails[relativePath], existing.image !== img {
                existing.image = img
            }
            return existing
        }
        let slot = MediaThumbnailSlot(image: thumbnails[relativePath])
        thumbnailSlots[relativePath] = slot
        return slot
    }

    private func setThumbnail(_ image: UIImage, forPath path: String) {
        thumbnails[path] = image
        thumbnailAccessCounter &+= 1
        thumbnailAccessTick[path] = thumbnailAccessCounter
        thumbnailSlots[path]?.image = image
    }

    private func removeThumbnail(forPath path: String) {
        thumbnails.removeValue(forKey: path)
        thumbnailAccessTick.removeValue(forKey: path)
        thumbnailSlots[path]?.image = nil
    }

    private func removeThumbnails(where predicate: (String) -> Bool) {
        let matchingKeys = thumbnails.keys.filter(predicate)
        for key in matchingKeys {
            thumbnails.removeValue(forKey: key)
            thumbnailAccessTick.removeValue(forKey: key)
        }
        for (key, slot) in thumbnailSlots where predicate(key) {
            if slot.image != nil {
                slot.image = nil
            }
        }
    }

    private func clearAllThumbnails() {
        thumbnails.removeAll()
        thumbnailAccessTick.removeAll()
        for slot in thumbnailSlots.values where slot.image != nil {
            slot.image = nil
        }
    }

    private func invalidatePlayabilityCache(forPath path: String? = nil) {
        playabilityCacheLock.lock()
        if let path {
            playabilityCache.removeValue(forKey: path)
        } else {
            playabilityCache.removeAll(keepingCapacity: true)
        }
        playabilityCacheLock.unlock()
    }

    private func invalidatePlayabilityCache(where predicate: (String) -> Bool) {
        playabilityCacheLock.lock()
        for key in playabilityCache.keys where predicate(key) {
            playabilityCache.removeValue(forKey: key)
        }
        playabilityCacheLock.unlock()
    }

    private func handleMemoryWarning() {
        trimThumbnailsIfNeeded(maxEntries: 60)
        let pinned = pinnedThumbnailPaths()
        thumbnailSlots = thumbnailSlots.filter { key, slot in
            slot.image != nil || pinned.contains(key) || thumbnailLoadInFlight.contains(key)
        }
        thumbnailLoadInFlight.removeAll()
        failedYouTubeThumbnailIDs.removeAll()
        let prevMem = URLCache.shared.memoryCapacity
        URLCache.shared.memoryCapacity = 0
        URLCache.shared.memoryCapacity = prevMem
    }

    private func pinnedThumbnailPaths() -> Set<String> {
        var pinned = Set<String>()
        if let cur = currentItem?.relativePath { pinned.insert(cur) }
        for path in upNextPaths.prefix(20) { pinned.insert(path) }
        return pinned
    }

    private func trimThumbnailsIfNeeded(maxEntries: Int = 300) {
        guard thumbnails.count > maxEntries else { return }
        let pinned = pinnedThumbnailPaths()
        let excess = thumbnails.count - maxEntries
        guard excess > 0 else { return }
        var candidates: [(path: String, tick: UInt64)] = []
        candidates.reserveCapacity(thumbnails.count)
        for key in thumbnails.keys where !pinned.contains(key) {
            candidates.append((key, thumbnailAccessTick[key] ?? 0))
        }
        candidates.sort { $0.tick < $1.tick }
        var removed = 0
        for candidate in candidates where removed < excess {
            removeThumbnail(forPath: candidate.path)
            removed += 1
        }
    }

    private func cacheThumbnail(_ image: UIImage, forPath path: String, maxDimension: CGFloat = 320, alreadyScaled: Bool = false) {
        let scaled = alreadyScaled ? image : Self.scaledCoverImage(image, maxDimension: maxDimension)
        setThumbnail(scaled, forPath: path)
        if thumbnails.count > 300 {
            trimThumbnailsIfNeeded(maxEntries: 270)
        }
    }

    private func persistCoverImage(
        _ image: UIImage,
        forPath relativePath: String,
        maxDimension: CGFloat = 600,
        saveState: Bool = true
    ) {
        guard !relativePath.hasPrefix("__remote__/"),
              !relativePath.hasPrefix(Self.queuedRemotePathPrefix) else { return }
        var entry = customMetadataByPath[relativePath] ?? CustomTrackMetadata()
        let oldCover = entry.coverFileName
        let coversDir = coversDirectoryURL
        let coverName = "\(UUID().uuidString).jpg"
        let destURL = coversDir.appendingPathComponent(coverName)
        let displayMax = min(maxDimension, 420)

        // Reserve cover filename & show artwork immediately on @MainActor (0ms, no CoreGraphics or disk I/O),
        // then perform all scaling, JPEG compression, and atomic disk writes off-main-thread.
        entry.coverFileName = coverName
        customMetadataByPath[relativePath] = entry
        cacheThumbnail(image, forPath: relativePath, maxDimension: displayMax, alreadyScaled: true)
        if currentItem?.relativePath == relativePath, let current = currentItem {
            updateNowPlayingInfo(for: current)
        }

        Task.detached(priority: .utility) { [weak self] in
            let scaledForDisk = Self.scaledCoverImage(image, maxDimension: maxDimension)
            let displayThumb = Self.scaledCoverImage(scaledForDisk, maxDimension: displayMax)
            var wroteOK = false
            if let jpeg = scaledForDisk.jpegData(compressionQuality: 0.85) {
                try? FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)
                do {
                    try jpeg.write(to: destURL, options: [.atomic])
                    _ = Self.ensureLockScreenReadableProtection(at: destURL)
                    wroteOK = true
                    if let oldCover, oldCover != coverName {
                        try? FileManager.default.removeItem(at: coversDir.appendingPathComponent(oldCover))
                    }
                } catch {
                    try? FileManager.default.removeItem(at: destURL)
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if wroteOK {
                    if saveState {
                        self.saveLibraryState()
                    }
                    self.cacheThumbnail(displayThumb, forPath: relativePath, maxDimension: displayMax, alreadyScaled: true)
                } else if self.customMetadataByPath[relativePath]?.coverFileName == coverName {
                    var revert = self.customMetadataByPath[relativePath] ?? CustomTrackMetadata()
                    revert.coverFileName = oldCover
                    self.customMetadataByPath[relativePath] = revert
                }
            }
        }
    }

    nonisolated private static func fetchYouTubeFallbackArtwork(videoID: String) async -> UIImage? {
        let cleanID = videoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { return nil }
        for variant in ["hqdefault.jpg", "mqdefault.jpg"] {
            guard let url = URL(string: "https://i.ytimg.com/vi/\(cleanID)/\(variant)") else { continue }
            var req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
            req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               data.count > 1024,
               let image = UIImage(data: data) {
                return image
            }
        }
        return nil
    }

    nonisolated private static func decodeDownscaledImage(from data: Data, maxDimension: CGFloat) -> UIImage? {
        let maxPixel = max(64, Int(ceil(maxDimension * 2.0)))
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return UIImage(cgImage: cgImage)
            }
        }
        guard let image = UIImage(data: data) else { return nil }
        return scaledCoverImage(image, maxDimension: maxDimension)
    }

    func ensureThumbnailLoaded(for item: MediaItem, maxDimension: CGFloat = 320) {
        let path = item.relativePath
        guard !path.hasPrefix("__remote__/"),
              thumbnails[path] == nil,
              !thumbnailLoadInFlight.contains(path) else {
            return
        }
        if path.hasPrefix(Self.queuedRemotePathPrefix) {
            guard let artStr = queuedRemoteTracksByPath[path]?.artworkURLString,
                  let artURL = URL(string: artStr) else {
                return
            }
            thumbnailLoadInFlight.insert(path)
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.thumbnailLoadInFlight.remove(path)
                    self.thumbnailLoadTasks.removeValue(forKey: path)
                }
                guard let (data, resp) = try? await URLSession.shared.data(from: artURL),
                      !Task.isCancelled else { return }
                if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    return
                }
                let decoded = await Task.detached(priority: .utility) {
                    Self.decodeDownscaledImage(from: data, maxDimension: maxDimension)
                }.value
                guard !Task.isCancelled, let decoded else { return }
                self.cacheThumbnail(decoded, forPath: path, maxDimension: maxDimension, alreadyScaled: true)
            }
            thumbnailLoadTasks[path] = task
            return
        }
        // Cancel stale high-res now-playing thumbnail decode when user skips rapidly.
        if maxDimension >= 600,
           let prevPath = activeNowPlayingThumbnailPath,
           prevPath != path,
           prevPath != currentItem?.relativePath {
            thumbnailLoadTasks.removeValue(forKey: prevPath)?.cancel()
            thumbnailLoadInFlight.remove(prevPath)
        }
        if maxDimension >= 600 {
            activeNowPlayingThumbnailPath = path
        }
        thumbnailLoadInFlight.insert(path)
        let coverFile = customMetadataByPath[path]?.coverFileName
        let sourceVideoID = customMetadataByPath[path]?.sourceVideoID
        let coversDir = coversDirectoryURL
        let fileURL = item.fileURL
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.thumbnailLoadInFlight.remove(path)
                self.thumbnailLoadTasks.removeValue(forKey: path)
            }
            if let coverFile {
                let coverURL = coversDir.appendingPathComponent(coverFile)
                let diskImg = await Task.detached(priority: .utility) { () -> UIImage? in
                    guard !Task.isCancelled else { return nil }
                    _ = Self.ensureLockScreenReadableProtection(at: coverURL)
                    guard let data = try? Data(contentsOf: coverURL) else { return nil }
                    return Self.decodeDownscaledImage(from: data, maxDimension: maxDimension)
                }.value
                guard !Task.isCancelled else { return }
                if let diskImg {
                    self.cacheThumbnail(diskImg, forPath: path, maxDimension: maxDimension, alreadyScaled: true)
                    if self.currentItem?.relativePath == path {
                        self.updateNowPlayingInfo(for: item)
                    }
                    return
                }
            }
            guard !Task.isCancelled else { return }
            let meta = await extractMetadata(from: fileURL)
            guard !Task.isCancelled else { return }
            if let art = meta.artwork {
                let scaledArt = await Task.detached(priority: .utility) {
                    Self.scaledCoverImage(art, maxDimension: maxDimension)
                }.value
                guard !Task.isCancelled else { return }
                if self.customMetadataByPath[path]?.coverFileName == nil {
                    self.persistCoverImage(art, forPath: path, maxDimension: max(maxDimension, 480))
                } else {
                    self.cacheThumbnail(scaledArt, forPath: path, maxDimension: maxDimension, alreadyScaled: true)
                }
                if self.currentItem?.relativePath == path {
                    self.updateNowPlayingInfo(for: item)
                }
                return
            }
            if let sourceVideoID, !sourceVideoID.isEmpty, !self.failedYouTubeThumbnailIDs.contains(sourceVideoID) {
                if let ytImg = await Self.fetchYouTubeFallbackArtwork(videoID: sourceVideoID) {
                    guard !Task.isCancelled else { return }
                    let scaledYT = await Task.detached(priority: .utility) {
                        Self.scaledCoverImage(ytImg, maxDimension: maxDimension)
                    }.value
                    guard !Task.isCancelled else { return }
                    if self.customMetadataByPath[path]?.coverFileName == nil {
                        self.persistCoverImage(ytImg, forPath: path, maxDimension: 480)
                    } else {
                        self.cacheThumbnail(scaledYT, forPath: path, maxDimension: maxDimension, alreadyScaled: true)
                    }
                    if self.currentItem?.relativePath == path {
                        self.updateNowPlayingInfo(for: item)
                    }
                } else {
                    self.failedYouTubeThumbnailIDs.insert(sourceVideoID)
                }
            }
        }
        thumbnailLoadTasks[path] = task
    }

    // MARK: - Scanning & Importing

    func loadLocalFiles() {
        _ = reloadLocalFiles()
    }

    @discardableResult
    private func reloadLocalFiles() -> Set<String> {
        WhisperTranscriptionEngine.relocateLegacyDocumentsHuggingFaceFolder()
        let drainedInboxPaths = drainInboxIfNeeded()

        var loadedItems: [MediaItem] = []
        var loadedOthers: [LocalFile] = []
        var loadedFolders: [LocalFolder] = []

        _ = scanDirectory(
            at: docsURL,
            relativePrefix: "",
            loadedItems: &loadedItems,
            loadedOthers: &loadedOthers,
            loadedFolders: &loadedFolders
        )

        loadedItems.sort { $0.dateAdded > $1.dateAdded }
        loadedOthers.sort { $0.dateAdded > $1.dateAdded }
        loadedFolders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        let previousPathSet = Set(items.map(\.relativePath))
        invalidatePlayabilityCache()
        items = loadedItems
        rebuildMediaLookupIndexes()
        for like in likedStreams {
            if let videoID = like.videoID, let path = videoIDToRelativePath[videoID],
               confirmedVideoID(forPath: path) != nil, let saved = itemsByPath[path] {
                moveStreamLike(to: saved)
            }
        }
        otherFiles = loadedOthers
        folders = loadedFolders

        let validPathSet = Set(loadedItems.map(\.relativePath))
        let prunedUpNext = upNextPaths.filter { validPathSet.contains($0) || queuedRemoteTracksByPath[$0] != nil }
        let prunedManual = manualQueuePaths.filter { validPathSet.contains($0) || queuedRemoteTracksByPath[$0] != nil }
        if prunedUpNext.count != upNextPaths.count || prunedManual.count != manualQueuePaths.count {
            upNextPaths = prunedUpNext
            manualQueuePaths = prunedManual
            saveLibraryState()
        }

        // Ensure Inbox files, newly discovered external imports, and interrupted pre-play AI tasks are all queued.
        let autoIDEnabled = (UserDefaults.standard.object(forKey: "musicplayer.import.autoIdentify") as? Bool) ?? true
        let drainedSet = Set(drainedInboxPaths)
        var pendingAIItems: [MediaItem] = []
        var markedPendingDirty = false
        for item in loadedItems where !item.isHLS {
            var entry = customMetadataByPath[item.relativePath] ?? CustomTrackMetadata()
            let status = entry.aiAnalysisCompleted
            let isDrainedInbox = drainedSet.contains(item.relativePath)
            let isNewlyDiscovered = !previousPathSet.isEmpty && !previousPathSet.contains(item.relativePath)
            let manuallyVerified = (entry.isArtistVerified == true && entry.autoIdentifiedSource == nil)
            if (isDrainedInbox || (status == nil && isNewlyDiscovered && !manuallyVerified)) && autoIDEnabled {
                entry.aiAnalysisCompleted = false
                customMetadataByPath[item.relativePath] = entry
                markedPendingDirty = true
                pendingAIItems.append(item)
            } else if status == false && autoIDEnabled {
                pendingAIItems.append(item)
            }
        }
        if markedPendingDirty {
            saveLibraryState()
        }
        if !pendingAIItems.isEmpty && autoIDEnabled {
            let capturedPending = pendingAIItems
            Task { @MainActor in
                for item in capturedPending {
                    SongIdentificationService.shared.enqueue(
                        item,
                        hintTitle: item.displayTitle,
                        hintArtist: item.artist ?? "",
                        sourceVideoID: self.customMetadataByPath[item.relativePath]?.sourceVideoID,
                        sourcePlatform: nil,
                        jobID: nil
                    )
                }
            }
        }

        if let currentItem, !currentItem.relativePath.hasPrefix("__remote__/") {
            let targetPath = pendingRekeyedCurrentPath ?? currentItem.relativePath
            pendingRekeyedCurrentPath = nil
            if let refreshed = loadedItems.first(where: { $0.relativePath == targetPath }) {
                self.currentItem = refreshed
                updateNowPlayingInfo(for: refreshed)
            } else if !FileManager.default.fileExists(atPath: currentItem.fileURL.path) {
                stop()
            }
        } else {
            pendingRekeyedCurrentPath = nil
            // Restore exact last song & timestamp once on cold launch (paused, ready to tap Play).
            if !didRestoreLastSession,
               let restorePath = pendingRestoreRelativePath,
               let restored = loadedItems.first(where: { $0.relativePath == restorePath }) {
                didRestoreLastSession = true
                pendingRestoreRelativePath = nil
                currentItem = restored
                let restoredDur = restored.durationSeconds ?? durationsByPath[restored.relativePath] ?? 0
                duration = restoredDur
                let clampedTime = restoredDur > 2 ? min(max(pendingRestoreTimestamp, 0), restoredDur - 1) : max(pendingRestoreTimestamp, 0)
                currentTime = clampedTime
                isPlaying = false
                userDidPause = true
                restoredPausedOnLaunch = true
                if let lastID = lastPlaylistID, playlists.contains(where: { $0.id == lastID }) {
                    activePlaylistID = lastID
                }
            }
        }

        metadataLoadTask?.cancel()
        metadataLoadTask = Task {
            await loadMetadataAndThumbnails(for: loadedItems)
            await MainActor.run {
                self.scheduleSpotlightReindex()
            }
        }
        scheduleSpotlightReindex()
        if !didRepairProtectionThisLaunch || needsProtectionRepairRetry {
            repairLibraryFileProtectionIfNeeded(urls: loadedItems.map(\.fileURL))
        }
        return autoIDEnabled ? Set(pendingAIItems.map(\.relativePath)) : []
    }

    private func scheduleSpotlightReindex() {
        spotlightIndexTask?.cancel()
        spotlightIndexTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, !Task.isCancelled else { return }
            SpotlightIndexer.reindex(
                items: self.items,
                playlists: self.playlists,
                otherFiles: self.otherFiles,
                thumbnails: self.thumbnails,
                customMetadata: self.customMetadataByPath
            )
        }
    }

    @discardableResult
    private func drainInboxIfNeeded() -> [String] {
        let inboxURL = docsURL.appendingPathComponent("Inbox", isDirectory: true)
        guard FileManager.default.fileExists(atPath: inboxURL.path),
              let contents = try? FileManager.default.contentsOfDirectory(at: inboxURL, includingPropertiesForKeys: nil) else {
            return []
        }
        var drained: [String] = []
        for url in contents {
            let dest = uniqueDestinationURL(for: url.lastPathComponent, inFolder: "")
            if (try? FileManager.default.moveItem(at: url, to: dest)) != nil {
                Self.ensureLockScreenReadableProtection(at: dest)
                drained.append(dest.lastPathComponent)
            }
        }
        return drained
    }

    @discardableResult
    private func scanDirectory(
        at directoryURL: URL,
        relativePrefix: String,
        loadedItems: inout [MediaItem],
        loadedOthers: inout [LocalFile],
        loadedFolders: inout [LocalFolder]
    ) -> Int {
        let keys: [URLResourceKey] = [.fileSizeKey, .creationDateKey, .contentModificationDateKey, .isDirectoryKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var directCount = 0

        for url in urls {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let isDir = values?.isDirectory == true
            let fileName = url.lastPathComponent
            if !isDir && relativePrefix.isEmpty && fileName == SyncDiagnosticsService.playbackLogFileName {
                continue
            }
            let ext = url.pathExtension.lowercased()
            let relPath = relativePrefix.isEmpty ? fileName : "\(relativePrefix)/\(fileName)"
            let dateAdded = values?.contentModificationDate ?? values?.creationDate ?? .now

            if isDir {
                if relativePrefix.isEmpty && (fileName == "Inbox" || fileName == "huggingface") {
                    continue
                }
                if ext == "movpkg" {
                    directCount += 1
                    let id = existingIDsByPath[relPath] ?? UUID()
                    existingIDsByPath[relPath] = id
                    let size = Self.diskSize(at: url)
                    let custom = customMetadataByPath[relPath]
                    loadedItems.append(
                        MediaItem(
                            id: id,
                            name: url.deletingPathExtension().lastPathComponent,
                            fileName: fileName,
                            relativePath: relPath,
                            fileSize: size,
                            dateAdded: dateAdded,
                            durationSeconds: durationsByPath[relPath],
                            metadataTitle: custom?.title ?? titlesByPath[relPath],
                            artist: custom?.artist ?? artistsByPath[relPath],
                            album: custom?.album ?? albumsByPath[relPath],
                            uploaderName: custom?.uploaderName,
                            releaseTags: custom?.releaseTags
                        )
                    )
                } else {
                    directCount += 1
                    let subCount = scanDirectory(
                        at: url,
                        relativePrefix: relPath,
                        loadedItems: &loadedItems,
                        loadedOthers: &loadedOthers,
                        loadedFolders: &loadedFolders
                    )
                    let folderID = existingFolderIDsByPath[relPath] ?? UUID()
                    existingFolderIDsByPath[relPath] = folderID
                    loadedFolders.append(
                        LocalFolder(
                            id: folderID,
                            name: fileName,
                            relativePath: relPath,
                            itemCount: subCount,
                            dateModified: dateAdded
                        )
                    )
                }
                continue
            }

            directCount += 1
            let fileSize = Int64(values?.fileSize ?? 0)
            let displayName = url.deletingPathExtension().lastPathComponent

            if Self.supportedExtensions.contains(ext) {
                let id = existingIDsByPath[relPath] ?? UUID()
                existingIDsByPath[relPath] = id
                let custom = customMetadataByPath[relPath]
                loadedItems.append(
                    MediaItem(
                        id: id,
                        name: displayName,
                        fileName: fileName,
                        relativePath: relPath,
                        fileSize: fileSize,
                        dateAdded: dateAdded,
                        durationSeconds: durationsByPath[relPath],
                        metadataTitle: custom?.title ?? titlesByPath[relPath],
                        artist: custom?.artist ?? artistsByPath[relPath],
                        album: custom?.album ?? albumsByPath[relPath],
                        uploaderName: custom?.uploaderName,
                        releaseTags: custom?.releaseTags
                    )
                )
            } else {
                let id = existingOtherIDsByPath[relPath] ?? UUID()
                existingOtherIDsByPath[relPath] = id
                loadedOthers.append(
                    LocalFile(
                        id: id,
                        name: displayName,
                        fileName: fileName,
                        relativePath: relPath,
                        fileSize: fileSize,
                        dateAdded: dateAdded
                    )
                )
            }
        }

        return directCount
    }

    enum ImportedOutcome {
        case media(MediaItem)
        case document(LocalFile)
        case folder(name: String, fileCount: Int)
    }

    func fileExists(named fileName: String, inFolder folderPath: String = "") -> Bool {
        let targetURL = folderURL(for: folderPath).appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: targetURL.path)
    }

    @discardableResult
    func importAnyFile(
        from sourceURL: URL,
        inFolder folderPath: String = "",
        conflictAction: DuplicateConflictAction = .keepBoth
    ) -> ImportedOutcome? {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let targetDir = folderURL(for: folderPath)
        let resourceValues = try? sourceURL.resourceValues(forKeys: [.isDirectoryKey])
        let isDirectory = (resourceValues?.isDirectory == true) && sourceURL.pathExtension.lowercased() != "movpkg"

        if sourceURL.standardizedFileURL.deletingLastPathComponent() == targetDir.standardizedFileURL {
            let alreadyEnqueued = reloadLocalFiles()
            if isDirectory {
                return nil
            }
            let rel = folderPath.isEmpty ? sourceURL.lastPathComponent : "\(folderPath)/\(sourceURL.lastPathComponent)"
            let outcome = outcomeForRelativePath(rel)
            if case .media(let importedMedia) = outcome, !importedMedia.isHLS, !alreadyEnqueued.contains(rel) {
                markAIAnalysisPendingIfNeeded(for: importedMedia, flushState: true)
            }
            return outcome
        }

        let candidateRel = folderPath.isEmpty
            ? sourceURL.lastPathComponent
            : "\(folderPath)/\(sourceURL.lastPathComponent)"
        let conflictsWithProtectedPlayback: Bool = {
            guard conflictAction == .overwrite else { return false }
            let protectedPaths = [currentItem?.relativePath, pendingRestoreRelativePath].compactMap { $0 }
            if isDirectory {
                let prefix = candidateRel + "/"
                return protectedPaths.contains { $0 == candidateRel || $0.hasPrefix(prefix) }
            }
            return protectedPaths.contains(candidateRel)
        }()
        let effectiveConflictAction: DuplicateConflictAction = conflictsWithProtectedPlayback ? .keepBoth : conflictAction

        let destURL: URL
        if effectiveConflictAction == .overwrite {
            destURL = targetDir.appendingPathComponent(sourceURL.lastPathComponent)
        } else {
            destURL = uniqueDestinationURL(for: sourceURL.lastPathComponent, inFolder: folderPath)
        }

        do {
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

            if isDirectory {
                let sourceBase = sourceURL.resolvingSymlinksInPath().standardizedFileURL
                let destBase = destURL.resolvingSymlinksInPath().standardizedFileURL
                guard destBase != sourceBase,
                      !destBase.path.hasPrefix(sourceBase.path + "/") else {
                    errorMessage = "Cannot import a folder into itself."
                    return nil
                }

                let relFolder = folderPath.isEmpty ? destURL.lastPathComponent : "\(folderPath)/\(destURL.lastPathComponent)"
                if effectiveConflictAction == .overwrite, FileManager.default.fileExists(atPath: destURL.path) {
                    clearCachedMetadata(underRelativePrefix: relFolder)
                    forgetDownloadSource { $0.hasPrefix(relFolder + "/") }
                    try FileManager.default.removeItem(at: destURL)
                }

                let copiedCount = try copyDirectoryContents(from: sourceURL, to: destURL)
                let alreadyEnqueued = reloadLocalFiles()
                let prefix = relFolder + "/"
                var markedAdditionalPending = false
                for imported in items where imported.relativePath.hasPrefix(prefix) && !imported.isHLS && !alreadyEnqueued.contains(imported.relativePath) {
                    markAIAnalysisPendingIfNeeded(for: imported, flushState: false)
                    markedAdditionalPending = true
                }
                if markedAdditionalPending {
                    saveLibraryState()
                }
                statusMessage = "Saved folder \"\(destURL.lastPathComponent)\" (\(copiedCount) \(copiedCount == 1 ? "file" : "files"))"
                return .folder(name: destURL.lastPathComponent, fileCount: copiedCount)
            }

            if effectiveConflictAction == .overwrite, FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            let srcExt = sourceURL.pathExtension.lowercased()
            if Self.supportedExtensions.contains(srcExt) && !["m3u8", "movpkg"].contains(srcExt) {
                let srcSize = (try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                guard srcSize > 0 else {
                    errorMessage = "Cannot import an empty media file."
                    return nil
                }
                if let fh = try? FileHandle(forReadingFrom: sourceURL),
                   let head = try? fh.read(upToCount: 512) {
                    try? fh.close()
                    if WebMediaDownloader.isInvalidMediaPayloadHeader(head) {
                        errorMessage = "File appears to be corrupted or not valid media."
                        return nil
                    }
                }
            }
            try FileManager.default.copyItem(at: sourceURL, to: destURL)
            Self.ensureLockScreenReadableProtection(at: destURL)
            let rel = folderPath.isEmpty ? destURL.lastPathComponent : "\(folderPath)/\(destURL.lastPathComponent)"
            lastPlayedAtByPath[rel] = Date()
            forgetDownloadSource { $0 == rel }
            if effectiveConflictAction == .overwrite {
                durationsByPath.removeValue(forKey: rel)
                metadataLoadedPaths.remove(rel)
                removeThumbnail(forPath: rel)
                customMetadataByPath[rel]?.aiAnalysisCompleted = nil
            }
            invalidatePlayabilityCache(forPath: rel)
            let alreadyEnqueued = reloadLocalFiles()
            statusMessage = "Saved \(destURL.lastPathComponent)"
            let outcome = outcomeForRelativePath(rel)
            if case .media(let importedMedia) = outcome, !importedMedia.isHLS, !alreadyEnqueued.contains(rel) {
                markAIAnalysisPendingIfNeeded(for: importedMedia, flushState: true)
            }
            return outcome
        } catch {
            errorMessage = "Import failed: \(error.localizedDescription)"
            return nil
        }
    }

    private func clearCachedMetadata(underRelativePrefix relativePrefix: String) {
        let prefixWithSlash = relativePrefix + "/"
        for key in Array(durationsByPath.keys) where key == relativePrefix || key.hasPrefix(prefixWithSlash) {
            durationsByPath.removeValue(forKey: key)
        }
        for key in metadataLoadedPaths where key == relativePrefix || key.hasPrefix(prefixWithSlash) {
            metadataLoadedPaths.remove(key)
        }
        removeThumbnails { $0 == relativePrefix || $0.hasPrefix(prefixWithSlash) }
        invalidatePlayabilityCache { $0 == relativePrefix || $0.hasPrefix(prefixWithSlash) }
    }

    private func copyDirectoryContents(from sourceFolderURL: URL, to destFolderURL: URL) throws -> Int {
        try FileManager.default.createDirectory(at: destFolderURL, withIntermediateDirectories: true)

        let baseComponents = sourceFolderURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard let enumerator = FileManager.default.enumerator(
            at: sourceFolderURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var copiedCount = 0
        while let childURL = enumerator.nextObject() as? URL {
            if childURL.lastPathComponent == "__MACOSX" {
                enumerator.skipDescendants()
                continue
            }

            let childComponents = childURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            guard childComponents.count > baseComponents.count,
                  Array(childComponents.prefix(baseComponents.count)) == baseComponents else {
                continue
            }

            let relComponents = childComponents.dropFirst(baseComponents.count)
            let targetChildURL = relComponents.reduce(destFolderURL) { $0.appendingPathComponent($1) }
            let values = try? childURL.resourceValues(forKeys: [.isDirectoryKey])
            let isChildDir = values?.isDirectory == true

            if isChildDir && childURL.pathExtension.lowercased() != "movpkg" {
                try FileManager.default.createDirectory(at: targetChildURL, withIntermediateDirectories: true)
            } else {
                let childDidAccess = childURL.startAccessingSecurityScopedResource()
                defer {
                    if childDidAccess {
                        childURL.stopAccessingSecurityScopedResource()
                    }
                }
                try FileManager.default.createDirectory(
                    at: targetChildURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                if FileManager.default.fileExists(atPath: targetChildURL.path) {
                    try FileManager.default.removeItem(at: targetChildURL)
                }
                try FileManager.default.copyItem(at: childURL, to: targetChildURL)
                Self.ensureLockScreenReadableProtection(at: targetChildURL)
                copiedCount += 1
                if childURL.pathExtension.lowercased() == "movpkg" {
                    enumerator.skipDescendants()
                }
            }
        }

        return copiedCount
    }

    @discardableResult
    func importFile(from sourceURL: URL, inFolder folderPath: String = "") -> MediaItem? {
        if case .media(let item) = importAnyFile(from: sourceURL, inFolder: folderPath) {
            return item
        }
        return nil
    }

    @discardableResult
    func importTemporaryFile(
        from tempURL: URL,
        preferredFileName: String? = nil,
        inFolder folderPath: String = "",
        conflictAction: DuplicateConflictAction = .keepBoth
    ) -> MediaItem? {
        let targetName = preferredFileName ?? tempURL.lastPathComponent
        let lowerExt = (targetName as NSString).pathExtension.lowercased()
        let nonMediaPayloadExts: Set<String> = ["m3u8", "movpkg", "jpg", "jpeg", "png", "heic", "webp", "gif", "pdf", "epub", "cbz", "txt", "json"]
        if !lowerExt.isEmpty && !nonMediaPayloadExts.contains(lowerExt) {
            let srcSize = (try? tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let looksBad: Bool = {
                guard srcSize > 0 else { return true }
                guard let fh = try? FileHandle(forReadingFrom: tempURL),
                      let head = try? fh.read(upToCount: 512) else { return false }
                try? fh.close()
                return WebMediaDownloader.isInvalidMediaPayloadHeader(head)
            }()
            if looksBad {
                try? FileManager.default.removeItem(at: tempURL)
                errorMessage = "Downloaded file was corrupted or blocked by server."
                return nil
            }
        }
        let targetDir = folderURL(for: folderPath)
        let candidateRel = folderPath.isEmpty ? targetName : "\(folderPath)/\(targetName)"
        let conflictsWithProtectedPlayback = conflictAction == .overwrite && (
            candidateRel == currentItem?.relativePath || candidateRel == pendingRestoreRelativePath
        )
        let effectiveConflictAction: DuplicateConflictAction = conflictsWithProtectedPlayback ? .keepBoth : conflictAction
        let destURL = effectiveConflictAction == .overwrite
            ? targetDir.appendingPathComponent(targetName)
            : uniqueDestinationURL(for: targetName, inFolder: folderPath)

        do {
            try FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if effectiveConflictAction == .overwrite, FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.moveItem(at: tempURL, to: destURL)
            Self.ensureLockScreenReadableProtection(at: destURL)
            let rel = folderPath.isEmpty ? destURL.lastPathComponent : "\(folderPath)/\(destURL.lastPathComponent)"
            forgetDownloadSource { $0 == rel }
            if effectiveConflictAction == .overwrite {
                durationsByPath.removeValue(forKey: rel)
                metadataLoadedPaths.remove(rel)
                removeThumbnail(forPath: rel)
                customMetadataByPath[rel]?.aiAnalysisCompleted = nil
            }
            invalidatePlayabilityCache(forPath: rel)
            let alreadyEnqueued = reloadLocalFiles()
            statusMessage = "Saved \(destURL.lastPathComponent)"
            let saved = items.first(where: { $0.relativePath == rel })
            if let saved, !saved.isHLS, !alreadyEnqueued.contains(rel) {
                markAIAnalysisPendingIfNeeded(for: saved, flushState: true)
            }
            return saved
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            errorMessage = "Import failed: \(error.localizedDescription)"
            return nil
        }
    }

    private func outcomeForRelativePath(_ relativePath: String) -> ImportedOutcome? {
        if let media = items.first(where: { $0.relativePath == relativePath }) {
            return .media(media)
        }
        if let doc = otherFiles.first(where: { $0.relativePath == relativePath }) {
            return .document(doc)
        }
        return nil
    }

    // MARK: - Pre-Playback AI Analysis State

    func isAIAnalysisPending(for item: MediaItem) -> Bool {
        guard !item.relativePath.hasPrefix("__remote__/"), !item.isHLS else { return false }
        if SongIdentificationService.isIdentifyingSync(relativePath: item.relativePath) {
            return true
        }
        return customMetadataByPath[item.relativePath]?.aiAnalysisCompleted == false
    }

    func markAIAnalysisPendingIfNeeded(for item: MediaItem, flushState: Bool = true) {
        guard !item.relativePath.hasPrefix("__remote__/"), !item.isHLS else { return }
        let autoIDEnabled = (UserDefaults.standard.object(forKey: SongIdentificationService.enabledDefaultsKey) as? Bool) ?? true
        guard autoIDEnabled else { return }
        var entry = customMetadataByPath[item.relativePath] ?? CustomTrackMetadata()
        if entry.isArtistVerified == true && entry.autoIdentifiedSource == nil {
            return
        }
        guard entry.aiAnalysisCompleted != true else { return }
        entry.aiAnalysisCompleted = false
        customMetadataByPath[item.relativePath] = entry
        if flushState {
            saveLibraryState()
        }
        let capturedItem = item
        Task { @MainActor in
            SongIdentificationService.shared.enqueue(
                capturedItem,
                hintTitle: capturedItem.displayTitle,
                hintArtist: capturedItem.artist ?? "",
                sourceVideoID: self.customMetadataByPath[capturedItem.relativePath]?.sourceVideoID,
                sourcePlatform: nil,
                jobID: nil
            )
        }
    }

    func markAIAnalysisCompleted(relativePath: String, flushState: Bool = true) {
        var entry = customMetadataByPath[relativePath] ?? CustomTrackMetadata()
        guard entry.aiAnalysisCompleted != true else { return }
        entry.aiAnalysisCompleted = true
        customMetadataByPath[relativePath] = entry
        if flushState {
            saveLibraryState()
        }
    }

    // MARK: - Playback, Repeat, Favorites, Recents, & Up Next

    private func activatePlaybackAudioSession() {
        _ = tryActivatePlaybackAudioSession()
    }

    @discardableResult
    private func tryActivatePlaybackAudioSession() -> Bool {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                ImportKeepAlive.shared.stop(preservingPlaybackSession: true)
                SiriPlaybackStarter.shared.stopSilencePublic()
            }
        } else {
            Task { @MainActor in
                ImportKeepAlive.shared.stop(preservingPlaybackSession: true)
                SiriPlaybackStarter.shared.stopSilencePublic()
            }
        }
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playback || session.mode != .default || !session.categoryOptions.isEmpty {
                try session.setCategory(.playback, mode: .default, options: [])
            }
            try session.setActive(true)
            lastSessionActivationFailed = false
            isMixingForSiriFallback = false
            siriMixUpgradeTask?.cancel()
            siriMixUpgradeTask = nil
            return true
        } catch {
            lastSessionActivationFailed = true
            DebugLogBuffer.shared.append("MJRM audio session activate failed: \(error.localizedDescription)")
            // Another app that's playing right now keeps the speaker.
            if (mayStartFromBackground && !isAudioInterrupted) || mayMixForSiri, isInBackground, !session.isOtherAudioPlaying {
                do {
                    try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                    try session.setActive(true)
                    lastSessionActivationFailed = false
                    if mayMixForSiri {
                        isMixingForSiriFallback = true
                    }
                    DebugLogBuffer.shared.append("MJRM audio session started from the background, mixing")
                    return true
                } catch {
                    DebugLogBuffer.shared.append("MJRM background start failed: \(error.localizedDescription)")
                }
            }
            return false
        }
    }

    private func clampedResumeTime(_ seconds: Double, for item: MediaItem? = nil) -> Double {
        let base = seconds.isFinite ? max(0, seconds) : 0
        let knownDur = duration > 0 ? duration : (item?.durationSeconds ?? 0)
        if knownDur.isFinite && knownDur > 0 {
            return min(base, max(0, knownDur - 1.0))
        }
        return base
    }

    /// Reloads a local file while preserving playlist/scope/Discover/external-queue context and seeking cleanly
    /// once ready (handles AVPlayer, EQ, and async FFmpeg `readyToPlay`).
    @discardableResult
    private func reloadLocalTrackPreservingContext(
        _ item: MediaItem,
        at seconds: Double,
        playlistID: UUID? = nil,
        offlineScope: OfflinePlaybackScope? = nil,
        fromDiscoverQueue: Bool? = nil
    ) -> Bool {
        let effectivePlaylist = playlistID ?? activePlaylistID
        let effectiveScope = effectivePlaylist == nil ? (offlineScope ?? activeOfflineScope) : nil
        let effectiveDiscover = fromDiscoverQueue ?? DiscoverQueueService.isPlayingFromDiscoverQueueSync
        let clampedSeconds = clampedResumeTime(seconds, for: item)
        let started = play(
            item,
            inPlaylist: effectivePlaylist,
            offlineScope: effectiveScope,
            resetExhaustedShuffle: false,
            keepExternalQueue: true,
            fromDiscoverQueue: effectiveDiscover,
            forceReload: true,
            keepIntentGeneration: true
        )
        if started && clampedSeconds > 0.5 {
            seek(to: clampedSeconds, resumeAfterSeek: true)
        }
        return started
    }

    @discardableResult
    func play(
        _ item: MediaItem,
        inPlaylist playlistID: UUID? = nil,
        offlineScope: OfflinePlaybackScope? = nil,
        resetExhaustedShuffle: Bool = true,
        keepExternalQueue: Bool = false,
        fromDiscoverQueue: Bool = false,
        forceReload: Bool = false,
        keepIntentGeneration: Bool = false
    ) -> Bool {
        // Absorb accidental rapid double-taps (< 0.6s) on the exact same already-starting local track.
        if !forceReload,
           currentItem?.relativePath == item.relativePath,
           !item.relativePath.hasPrefix("__remote__/"),
           isPlaying,
           !userDidPause,
           currentTime < 0.6,
           activePlaylistID == playlistID,
           activeOfflineScope == ((playlistID == nil && !fromDiscoverQueue) ? offlineScope : nil),
           Date().timeIntervalSince(lastPlaybackStartAt) < 0.6 {
            return true
        }
        holdLockScreenTransitionAssertion()
        guard FileManager.default.fileExists(atPath: item.fileURL.path) else {
            errorMessage = "File not found: \(item.fileName)"
            loadLocalFiles()
            return false
        }
        if !Self.ensureLockScreenReadableProtection(at: item.fileURL) {
            needsProtectionRepairRetry = true
        }
        if !FileManager.default.isReadableFile(atPath: item.fileURL.path) {
            needsProtectionRepairRetry = true
            errorMessage = "Unlock your device to play \"\(item.displayTitle)\"."
            return false
        }
        if !isPlayableCachedMediaItem(item) {
            // Never delete user-imported or real media files. Only clean up tiny (<4 KB)
            // corrupt YouTube SABR/HTML download stubs tied to a `sourceVideoID`.
            if customMetadataByPath[item.relativePath]?.sourceVideoID != nil,
               let attrs = try? FileManager.default.attributesOfItem(atPath: item.fileURL.path),
               let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
               fileSize > 0, fileSize < 4096,
               let fh = try? FileHandle(forReadingFrom: item.fileURL),
               let head = try? fh.read(upToCount: 512),
               WebMediaDownloader.isInvalidMediaPayloadHeader(head) {
                try? fh.close()
                try? FileManager.default.removeItem(at: item.fileURL)
                loadLocalFiles()
            }
            errorMessage = "File for \"\(item.displayTitle)\" could not be played."
            return false
        }
        // Auto-heal any already-cached .m4a whose MP4 header was inflated to 2x length (e.g. 9:38 for a 4:49 song).
        // Fast <1ms header check on healthy files; ~30ms lossless atomic remux on broken cached files.
        let item: MediaItem = {
            guard !item.isVideo,
                  let repairedDur = FFmpegMediaService.repairInflatedM4ADurationInPlace(
                      url: item.fileURL,
                      maxFragmentedBytes: Self.maxFragmentedBytesRepairedOnTap,
                      nonBlocking: true
                  ) else {
                return item
            }
            LyricsLengthMigration.keepLyrics(for: item, trueDuration: repairedDur)
            var healed = item
            healed.durationSeconds = repairedDur
            durationsByPath[item.relativePath] = repairedDur
            if let idx = items.firstIndex(where: { $0.relativePath == item.relativePath }) {
                mutateItemInPlace(at: idx) { $0.durationSeconds = repairedDur }
            }
            return healed
        }()

        if isAIAnalysisPending(for: item) {
            let capturedItem = item
            Task { @MainActor in
                SongIdentificationService.shared.prioritize(capturedItem)
            }
        }

        if !keepExternalQueue {
            externalQueueNextHandler = nil
            externalQueuePreviousHandler = nil
            if Thread.isMainThread {
                MainActor.assumeIsolated { GroupPlaylistService.shared.clearActiveGroupPlaybackState() }
            } else {
                Task { @MainActor in GroupPlaylistService.shared.clearActiveGroupPlaybackState() }
            }
        }

        let wasInterruptedBeforeStart = isAudioInterrupted
        restoredPausedOnLaunch = false
        stopCurrentEngines(preserveAutoDiscoverTask: fromDiscoverQueue)
        if !keepIntentGeneration || currentPlaybackInstanceID == 0 {
            mintPlaybackInstanceID()
        }
        lastEndedItemID = nil
        didTriggerNearEndPrewarmForItemID = nil
        pausedByOutputDisconnect = false
        isRecoveringFromConfigChange = false
        interruptionResumeTask?.cancel()
        interruptionResumeTask = nil
        clearRemoteFallbackChain()
        didAttemptAudioRescueForCurrentItem = false
        crossfadeTriggeredForCurrentTrack = false
        remoteStreamSourceURL = nil
        remoteStreamProxiedPort = nil
        activePlaylistID = playlistID
        activeOfflineScope = (playlistID == nil && !fromDiscoverQueue) ? offlineScope : nil
        consecutiveQueuedRemoteFailures = 0
        if let playlistID {
            lastPlaylistID = playlistID
            if let pl = playlists.first(where: { $0.id == playlistID }),
               playlistContains(item, in: pl) {
                resumePlaylistTrackPath = item.relativePath
            } else if let resumePath = resumePlaylistTrackPath,
                      let pl = playlists.first(where: { $0.id == playlistID }),
                      pl.itemFileNames.contains(resumePath) || pl.itemFileNames.contains((resumePath as NSString).lastPathComponent) {
                // Keep the resume anchor while playing an externally queued song inside this playlist.
            } else {
                resumePlaylistTrackPath = nil
            }
        } else if let scope = activeOfflineScope {
            let scopePaths = Set(items(forOfflineScope: scope).map(\.relativePath))
            if scopePaths.contains(item.relativePath) {
                resumePlaylistTrackPath = item.relativePath
            } else if let resumePath = resumePlaylistTrackPath, scopePaths.contains(resumePath) {
                // Keep the resume anchor while playing an externally queued song inside this offline scope.
            } else {
                resumePlaylistTrackPath = nil
            }
        } else if !fromDiscoverQueue {
            resumePlaylistTrackPath = item.relativePath
        } else {
            resumePlaylistTrackPath = nil
        }
        if isShuffleEnabled && !fromDiscoverQueue {
            let queuePaths = activeQueue.map(\.relativePath)
            let key = shuffleContextKey
            if resetExhaustedShuffle,
               shuffleBag.contextKey != key || shuffleBag.isCycleExhausted(forContextKey: key) {
                shuffleBag.reset()
            }
            // Songs played from Playing Next count as played too, so shuffle doesn't deal them again afterwards.
            shuffleBag.sync(queue: queuePaths, current: item.relativePath, contextKey: key)
        }
        recordRecent(item.relativePath)
        ensureThumbnailLoaded(for: item, maxDimension: 600)
        let sessionActivated = tryActivatePlaybackAudioSession()
        if sessionActivated {
            isAudioInterrupted = false
            shouldResumeAfterInterruption = false
        } else {
            // Keep resume intent alive when Siri / another transient interruption still owns the audio session.
            isAudioInterrupted = wasInterruptedBeforeStart
            shouldResumeAfterInterruption = true
        }

        if item.prefersFFmpegEngine {
            if !keepIntentGeneration { playbackIntentGeneration &+= 1 }
            userDidPause = false
            restoredPausedOnLaunch = false
            hasObservedPlaybackAdvance = false
            lastPlaybackStartAt = Date()
            playWithFFmpegEngine(url: item.fileURL, item: item, headers: nil)
            scheduleAutoPlayStartupGuard()
            if !sessionActivated && !wasInterruptedBeforeStart {
                resumeAfterInterruptionWithRetries()
            }
            Task { @MainActor in WholeSongAIService.shared.handlePlaybackStarted(for: item) }
            DiscoverQueueService.syncModeForNewTrack(fromDiscoverQueue: fromDiscoverQueue)
            Task { @MainActor in DiscoverQueueService.shared.handleNowPlayingChanged(to: item, fromDiscoverQueue: fromDiscoverQueue) }
            return true
        }

        var avFallbackDuration = item.durationSeconds ?? 0
        if !item.isVideo {
            do {
                let effectiveRate = Self.effectivePlaybackRate(playbackRate)
                equalizerPlayer.setPlaybackRate(effectiveRate)
                // If Siri currently owns the audio session (`!sessionActivated`), stage the file in EQ without
                // starting `AVAudioEngine` yet so we don't catch a priority error and downgrade to AVPlayer!
                try equalizerPlayer.play(url: item.fileURL, startImmediately: sessionActivated)
                if !keepIntentGeneration { playbackIntentGeneration &+= 1 }
                userDidPause = false
                restoredPausedOnLaunch = false
                hasObservedPlaybackAdvance = false
                lastPlaybackStartAt = Date()
                isUsingEqualizerBackend = true
                currentItem = item
                currentTime = 0
                duration = equalizerPlayer.duration > 0 ? equalizerPlayer.duration : (item.durationSeconds ?? 0)
                isPlaying = equalizerPlayer.isEngineActive || !sessionActivated
                if equalizerPlayer.isEngineActive {
                    stopTransitionSilenceBridge()
                }
                scheduleAutoPlayStartupGuard()
                if !sessionActivated && !wasInterruptedBeforeStart {
                    resumeAfterInterruptionWithRetries()
                }
                updateNowPlayingInfo(for: item)
                if equalizerPlayer.isEngineActive {
                    syncWrappedSessionStart(for: item)
                }
                Task { @MainActor in WholeSongAIService.shared.handlePlaybackStarted(for: item) }
                DiscoverQueueService.syncModeForNewTrack(fromDiscoverQueue: fromDiscoverQueue)
                Task { @MainActor in DiscoverQueueService.shared.handleNowPlayingChanged(to: item, fromDiscoverQueue: fromDiscoverQueue) }
                return true
            } catch {
                let nsErr = error as NSError
                let isEQFormatValidationError = nsErr.domain == "EqualizerAudioPlayer"
                    && [-1, -2, -3, -4, -5, -6].contains(nsErr.code)
                // Only downgrade EQ -> AVPlayer for genuine file/format validation or AVAudioFile decode errors.
                // For transient background HAL / `engine.start()` errors, stage the file in EQ and recover cleanly.
                if !isEQFormatValidationError,
                   (try? equalizerPlayer.play(url: item.fileURL, startImmediately: false)) != nil {
                    if !keepIntentGeneration { playbackIntentGeneration &+= 1 }
                    userDidPause = false
                    restoredPausedOnLaunch = false
                    hasObservedPlaybackAdvance = false
                    lastPlaybackStartAt = Date()
                    isUsingEqualizerBackend = true
                    currentItem = item
                    currentTime = 0
                    duration = equalizerPlayer.duration > 0 ? equalizerPlayer.duration : (item.durationSeconds ?? 0)
                    isPlaying = true
                    scheduleAutoPlayStartupGuard()
                    if !wasInterruptedBeforeStart {
                        resumeAfterInterruptionWithRetries()
                    }
                    updateNowPlayingInfo(for: item)
                    Task { @MainActor in WholeSongAIService.shared.handlePlaybackStarted(for: item) }
                    DiscoverQueueService.syncModeForNewTrack(fromDiscoverQueue: fromDiscoverQueue)
                    Task { @MainActor in DiscoverQueueService.shared.handleNowPlayingChanged(to: item, fromDiscoverQueue: fromDiscoverQueue) }
                    return true
                }
                equalizerPlayer.stop()
                isUsingEqualizerBackend = false
                // If EQ rejected an HE-AAC/SBR file whose cached duration was poisoned to 2x by an older build,
                // read the true container header duration immediately so the player never flashes a 2x length.
                if let probed = FFmpegMediaService.probeMetadata(for: item.fileURL)?.durationSeconds,
                   probed.isFinite, probed > 0 {
                    avFallbackDuration = probed
                    durationsByPath[item.relativePath] = probed
                    if let idx = items.firstIndex(where: { $0.relativePath == item.relativePath }) {
                        mutateItemInPlace(at: idx) { $0.durationSeconds = probed }
                    }
                }
            }
        }

        let playerItem = AVPlayerItem(url: item.fileURL)
        let newPlayer = AVPlayer(playerItem: playerItem)
        newPlayer.actionAtItemEnd = .pause
        newPlayer.defaultRate = playbackRate

        player = newPlayer
        currentItem = item
        currentTime = 0
        duration = avFallbackDuration

        attachTimeObserver(to: newPlayer, playerItem: playerItem)
        attachEndObserver(to: playerItem)
        attachFailureFallbackObserver(to: playerItem, item: item)

        if !keepIntentGeneration { playbackIntentGeneration &+= 1 }
        userDidPause = false
        restoredPausedOnLaunch = false
        hasObservedPlaybackAdvance = false
        lastPlaybackStartAt = Date()
        let rate = Self.effectivePlaybackRate(playbackRate)
        newPlayer.defaultRate = rate
        isPlaying = true
        // Attach KVO observers BEFORE calling playImmediately so fast synchronous transitions to `.playing` are never missed.
        attachAutoPlayReadyObservers(to: newPlayer, playerItem: playerItem)
        newPlayer.playImmediately(atRate: rate)
        scheduleAutoPlayStartupGuard()
        if !sessionActivated && !wasInterruptedBeforeStart {
            resumeAfterInterruptionWithRetries()
        }
        updateNowPlayingInfo(for: item)
        if newPlayer.timeControlStatus == .playing {
            syncWrappedSessionStart(for: item)
        }
        Task { @MainActor in WholeSongAIService.shared.handlePlaybackStarted(for: item) }
        DiscoverQueueService.syncModeForNewTrack(fromDiscoverQueue: fromDiscoverQueue)
        Task { @MainActor in DiscoverQueueService.shared.handleNowPlayingChanged(to: item, fromDiscoverQueue: fromDiscoverQueue) }
        return true
    }

    nonisolated static func isFFmpegPreferredRemoteStream(url: URL, isVideo: Bool) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "m3u8" || url.absoluteString.lowercased().contains(".m3u8") {
            return false
        }
        if MediaItem.ffmpegVideoExtensions.contains(ext) || MediaItem.ffmpegAudioExtensions.contains(ext) {
            return true
        }
        let mime = LocalMediaCacheProxy.inferredMIME(for: url).lowercased()
        if mime.contains("webm") || mime.contains("ogg") || mime.contains("opus") || mime.contains("matroska") {
            return true
        }
        _ = isVideo
        return false
    }

    nonisolated static func shouldPassAVAssetHeaders(playURL: URL, originalURL: URL) -> Bool {
        playURL == originalURL
    }

    nonisolated static func resolvedFFmpegOptionValues(
        headers: [String: String]?
    ) -> (userAgent: String, extraHeaders: [String: String], rwTimeout: String) {
        let sanitized = LocalMediaCacheProxy.sanitizedRequestHeaders(headers)
        let ua = (sanitized["User-Agent"].flatMap { $0.isEmpty ? nil : $0 }) ?? WebMediaDownloader.browserUserAgent
        let extra = sanitized.filter {
            $0.key.caseInsensitiveCompare("User-Agent") != .orderedSame
        }
        return (ua, extra, "10000000")
    }

    static func configureKSOptions(
        _ options: KSOptions,
        url: URL,
        headers: [String: String]?,
        isVideo: Bool,
        appInBackground: Bool
    ) {
        options.registerRemoteControll = false
        options.isLoopPlay = false
        options.videoDisable = !isVideo || appInBackground

        guard !url.isFileURL else { return }
        let isLoopbackProxy = (url.host == "127.0.0.1" || url.host == "localhost")
        if !isLoopbackProxy {
            let resolved = resolvedFFmpegOptionValues(headers: headers)
            options.userAgent = resolved.userAgent
            if !resolved.extraHeaders.isEmpty {
                options.appendHeader(resolved.extraHeaders)
            }
        }
        if options.formatContextOptions["rw_timeout"] == nil {
            options.formatContextOptions["rw_timeout"] = resolvedFFmpegOptionValues(headers: headers).rwTimeout
        }
        if options.formatContextOptions["reconnect"] == nil {
            options.formatContextOptions["reconnect"] = 1
        }
        if options.formatContextOptions["reconnect_streamed"] == nil {
            options.formatContextOptions["reconnect_streamed"] = 1
        }
        if options.formatContextOptions["reconnect_delay_max"] == nil {
            options.formatContextOptions["reconnect_delay_max"] = 2
        }
    }

    private func clearRemoteFallbackChain() {
        remoteAttemptToken = UUID()
        remotePlaybackFallbackQueue = []
        remoteFallbackRetryHandler = nil
        remoteFreshRetryCount = 0
        prematureRemoteEOFRetryCount = 0
        lastCleanProgressAdvanceAnchor = 0
        lastPrematureEOFResetAnchor = 0
        remoteTerminalFailureHandler = nil
        remoteTrackTitle = ""
        remoteTrackArtist = nil
        remoteTrackSourceVideoID = nil
        remoteTrackDurationSeconds = nil
        remoteLoadWatchdogTask?.cancel()
        remoteLoadWatchdogTask = nil
        remoteRetryTask?.cancel()
        remoteRetryTask = nil
    }

    private func makeRemoteVirtualItem(
        for candidate: RemoteStreamCandidate,
        title: String,
        artist: String?,
        sourceVideoID: String?,
        durationSeconds: Double?,
        previousArtworkPath: String? = nil
    ) -> MediaItem {
        let ext = candidate.url.pathExtension.lowercased()
        let syntheticExt = MediaItem.allSupportedExtensions.contains(ext)
            ? ext
            : (candidate.isVideo ? "mp4" : "m4a")
        let remotePath = "__remote__/\(candidate.url.absoluteString)"
        let virtualItem = MediaItem(
            id: UUID(),
            name: title,
            fileName: "\(title).\(syntheticExt)",
            relativePath: remotePath,
            fileSize: 0,
            dateAdded: .now,
            durationSeconds: durationSeconds,
            metadataTitle: title,
            artist: artist ?? candidate.url.host
        )
        if let sourceVideoID, !sourceVideoID.isEmpty {
            var entry = customMetadataByPath[remotePath] ?? CustomTrackMetadata()
            entry.sourceVideoID = sourceVideoID
            customMetadataByPath[remotePath] = entry
        }
        if let previousArtworkPath,
           previousArtworkPath != remotePath,
           thumbnails[remotePath] == nil,
           let cachedArt = thumbnails[previousArtworkPath] {
            cacheThumbnail(cachedArt, forPath: remotePath, maxDimension: 600)
        }
        return virtualItem
    }

    /// Strips YouTube noise tags like "(Official HD Audio)", "[Official Audio]", "(Official Music Video)",
    /// "(Lyrics)", "(HD)", "(4K)", "(Visualizer)" from displayed track titles while keeping real info like "(feat. ...)" or "(Remix)".
    nonisolated static func stripYouTubeTagNoise(from rawTitle: String) -> String {
        var cleaned = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return cleaned }
        let patterns = [
            #"\s*[\(\[\{]\s*(?:official\s+)?(?:hd\s+|hq\s+|4k\s+|8k\s+)?(?:music\s+|lyric\s+|lyrics\s+)?(?:audio|video|mv|visualizer|visualiser|hd|hq|4k|lyrics|lyric\s+video|explicit\s+audio|clean\s+audio|hd\s+audio|hq\s+audio|official\s+audio|official\s+hd\s+audio|official\s+hq\s+audio|official\s+music\s+video|official\s+video|official\s+lyric\s+video|official\s+visualizer)(?:\s+(?:hd|hq|4k|audio|video))?\s*[\)\]\}]"#,
            #"\s*[\|\-–—]\s*(?:official\s+)?(?:hd\s+|hq\s+)?(?:music\s+|lyric\s+)?(?:audio|video|visualizer|lyrics|hd\s+audio)\s*$"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
                cleaned = regex.stringByReplacingMatches(in: cleaned, range: range, withTemplate: "")
            }
        }
        cleaned = cleaned.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? rawTitle : cleaned
    }

    /// Immediately stages a pending remote track (title, artist, duration, and 600px artwork) so tapping a song
    /// in Lookup / Artist Profile / Album Tracklist opens the player in 0ms while the audio stream resolves.
    @MainActor
    func preparePendingRemoteTrack(
        title: String,
        artist: String?,
        artworkURL: URL?,
        durationSeconds: Double?,
        keepExternalQueue: Bool = false,
        preservePlaylistContext: Bool = false,
        userInitiated: Bool = true
    ) {
        let title = Self.stripYouTubeTagNoise(from: title)
        playbackIntentGeneration &+= 1
        if userInitiated {
            userDidPause = false
            restoredPausedOnLaunch = false
        }
        startupAutoPlayTask?.cancel()
        startupAutoPlayTask = nil
        interruptionResumeTask?.cancel()
        interruptionResumeTask = nil
        startTransitionSilenceBridge()
        stopCurrentEngines()
        clearRemoteFallbackChain()
        remoteStreamSourceURL = nil
        if !preservePlaylistContext {
            activePlaylistID = nil
            activeOfflineScope = nil
        }
        if !keepExternalQueue {
            externalQueueNextHandler = nil
            externalQueuePreviousHandler = nil
        }
        let placeholderURL = URL(string: "https://music.youtube.com/pending/\(UUID().uuidString)")!
        let candidate = RemoteStreamCandidate(url: placeholderURL, headers: nil, isVideo: false)
        let pendingItem = makeRemoteVirtualItem(
            for: candidate,
            title: title,
            artist: artist,
            sourceVideoID: nil,
            durationSeconds: durationSeconds
        )
        remoteTrackTitle = title
        remoteTrackArtist = artist
        remoteTrackSourceVideoID = nil
        remoteTrackDurationSeconds = durationSeconds
        currentItem = pendingItem
        currentTime = 0
        duration = durationSeconds ?? 0
        isPlaying = false

        if let artworkURL {
            let capturedPath = pendingItem.relativePath
            let targetTitle = title
            Task { @MainActor [weak self] in
                guard let self,
                      let (data, _) = try? await URLSession.shared.data(from: artworkURL),
                      let img = UIImage(data: data) else { return }
                self.cacheThumbnail(img, forPath: capturedPath, maxDimension: 600)
                if let activePath = self.currentItem?.relativePath,
                   activePath.hasPrefix("__remote__/"),
                   self.remoteTrackTitle == targetTitle {
                    self.cacheThumbnail(img, forPath: activePath, maxDimension: 600)
                    if let current = self.currentItem {
                        self.updateNowPlayingInfo(for: current)
                    }
                }
            }
        }
    }

    func playRemoteStream(
        url: URL,
        title: String,
        artist: String? = nil,
        headers: [String: String]? = nil,
        isVideo: Bool,
        keepExternalQueue: Bool = false,
        sourceVideoID: String? = nil,
        artworkURL: URL? = nil,
        durationSeconds: Double? = nil,
        fromDiscoverQueue: Bool = false,
        fallbackCandidates: [RemoteStreamCandidate] = [],
        onRetryResolve: (@MainActor () async -> [RemoteStreamCandidate]?)? = nil,
        onTerminalFailure: (@MainActor () -> Bool)? = nil,
        initialSeekTime: Double = 0,
        preservePlaylistContext: Bool = false,
        keepIntentGeneration: Bool = false
    ) {
        holdLockScreenTransitionAssertion()
        if !keepExternalQueue {
            externalQueueNextHandler = nil
            externalQueuePreviousHandler = nil
            if Thread.isMainThread {
                MainActor.assumeIsolated { GroupPlaylistService.shared.clearActiveGroupPlaybackState() }
            } else {
                Task { @MainActor in GroupPlaylistService.shared.clearActiveGroupPlaybackState() }
            }
        }

        let wasInterruptedBeforeStart = isAudioInterrupted
        let previousPathForAdoption = keepIntentGeneration ? currentItem?.relativePath : nil
        restoredPausedOnLaunch = false
        startTransitionSilenceBridge()
        stopCurrentEngines(preserveAutoDiscoverTask: fromDiscoverQueue)
        if !keepIntentGeneration || currentPlaybackInstanceID == 0 {
            mintPlaybackInstanceID()
        }
        lastEndedItemID = nil
        didTriggerNearEndPrewarmForItemID = nil
        pausedByOutputDisconnect = false
        isRecoveringFromConfigChange = false
        interruptionResumeTask?.cancel()
        interruptionResumeTask = nil
        clearRemoteFallbackChain()
        didAttemptAudioRescueForCurrentItem = false
        if !preservePlaylistContext {
            activePlaylistID = nil
            activeOfflineScope = nil
        }
        let sessionActivated = tryActivatePlaybackAudioSession()
        if sessionActivated {
            isAudioInterrupted = false
            shouldResumeAfterInterruption = false
        } else {
            isAudioInterrupted = wasInterruptedBeforeStart
            shouldResumeAfterInterruption = true
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { LocalMediaCacheProxy.shared.start() }
        } else {
            Task { @MainActor in LocalMediaCacheProxy.shared.start() }
        }

        let title = Self.stripYouTubeTagNoise(from: title)
        let primary = RemoteStreamCandidate(url: url, headers: headers, isVideo: isVideo)
        remotePlaybackFallbackQueue = fallbackCandidates.filter { $0.url != url || $0.isVideo != isVideo }
        remoteFallbackRetryHandler = onRetryResolve
        remoteTerminalFailureHandler = onTerminalFailure
        remoteTrackTitle = title
        remoteTrackArtist = artist
        remoteTrackSourceVideoID = sourceVideoID
        remoteTrackDurationSeconds = durationSeconds
        if let vid = sourceVideoID?.trimmingCharacters(in: .whitespacesAndNewlines), !vid.isEmpty {
            var backfilled = false
            for idx in likedStreams.indices where (likedStreams[idx].videoID?.isEmpty ?? true) {
                if likedStreams[idx].isSameSong(
                    videoID: nil,
                    title: title,
                    artist: artist,
                    durationSeconds: durationSeconds
                ) {
                    likedStreams[idx].videoID = vid
                    if (likedStreams[idx].artworkURLString?.isEmpty ?? true),
                       let artStr = artworkURL?.absoluteString, !artStr.isEmpty {
                        likedStreams[idx].artworkURLString = artStr
                    }
                    if likedStreams[idx].durationSeconds == nil, let dur = durationSeconds, dur > 1 {
                        likedStreams[idx].durationSeconds = dur
                    }
                    backfilled = true
                }
            }
            if backfilled {
                saveLibraryState()
            }
        }
        recordListeningHistory(
            title: title,
            artist: artist,
            relativePath: nil,
            sourceVideoID: sourceVideoID,
            artworkURL: artworkURL,
            durationSeconds: durationSeconds
        )

        let token = UUID()
        remoteAttemptToken = token
        let virtualItem = makeRemoteVirtualItem(
            for: primary,
            title: title,
            artist: artist,
            sourceVideoID: sourceVideoID,
            durationSeconds: durationSeconds
        )
        if let previousPathForAdoption {
            adoptWrappedActiveTrack(fromOldPath: previousPathForAdoption, to: virtualItem)
        }
        if let artworkURL, thumbnails[virtualItem.relativePath] == nil {
            let capturedPath = virtualItem.relativePath
            Task { @MainActor [weak self] in
                guard let self,
                      let (data, _) = try? await URLSession.shared.data(from: artworkURL),
                      let img = UIImage(data: data) else { return }
                self.cacheThumbnail(img, forPath: capturedPath, maxDimension: 600)
                if let activeItem = self.currentItem {
                    let activePath = activeItem.relativePath
                    let matchesRemote = activePath.hasPrefix("__remote__/")
                        && (self.remoteTrackSourceVideoID == sourceVideoID || activePath == capturedPath)
                    let matchesAdopted = !activePath.hasPrefix("__remote__/")
                        && sourceVideoID != nil
                        && !(sourceVideoID?.isEmpty ?? true)
                        && self.customMetadataByPath[activePath]?.sourceVideoID == sourceVideoID
                    if matchesRemote {
                        if self.thumbnails[activePath] == nil {
                            self.cacheThumbnail(img, forPath: activePath, maxDimension: 600)
                        }
                        self.updateNowPlayingInfo(for: activeItem)
                    } else if matchesAdopted {
                        if self.customMetadataByPath[activePath]?.coverFileName == nil {
                            self.persistCoverImage(img, forPath: activePath, maxDimension: 600)
                        } else if self.thumbnails[activePath] == nil {
                            self.cacheThumbnail(img, forPath: activePath, maxDimension: 600)
                        }
                        self.updateNowPlayingInfo(for: activeItem)
                    }
                }
            }
        }
        Task { @MainActor in WholeSongAIService.shared.handlePlaybackStarted(for: virtualItem) }

        startRemoteCandidate(
            primary,
            virtualItem: virtualItem,
            token: token,
            resumeAt: initialSeekTime,
            keepIntentGeneration: keepIntentGeneration
        )
        if !sessionActivated && !wasInterruptedBeforeStart {
            resumeAfterInterruptionWithRetries()
        }
        DiscoverQueueService.syncModeForNewTrack(fromDiscoverQueue: fromDiscoverQueue)
        Task { @MainActor in DiscoverQueueService.shared.handleNowPlayingChanged(to: virtualItem, fromDiscoverQueue: fromDiscoverQueue) }
    }

    private func startRemoteCandidate(
        _ candidate: RemoteStreamCandidate,
        virtualItem: MediaItem,
        token: UUID,
        resumeAt: Double = 0,
        keepIntentGeneration: Bool = false
    ) {
        let initialAnchor = max(0, resumeAt)
        lastCleanProgressAdvanceAnchor = initialAnchor
        lastPrematureEOFResetAnchor = initialAnchor
        remoteStreamSourceURL = candidate.url
        remoteStreamStartPathGeneration = NetworkStatus.shared.pathGeneration
        LocalMediaCacheProxy.setActivePlaybackURL(candidate.url)
        let cleanHeaders = LocalMediaCacheProxy.sanitizedRequestHeaders(candidate.headers)
        let ext = candidate.url.pathExtension.lowercased()
        let isHLS = ext == "m3u8" || candidate.url.absoluteString.lowercased().contains(".m3u8")

        if isHLS || !Self.isFFmpegPreferredRemoteStream(url: candidate.url, isVideo: candidate.isVideo) {
            let playURL = isHLS ? candidate.url : LocalMediaCacheProxy.proxiedURL(for: candidate.url, headers: cleanHeaders)
            remoteStreamProxiedPort = (playURL.host == "127.0.0.1") ? playURL.port.map(UInt16.init) : nil
            let assetOptions: [String: Any]? = Self.shouldPassAVAssetHeaders(playURL: playURL, originalURL: candidate.url)
                ? ["AVURLAssetHTTPHeaderFieldsKey": cleanHeaders]
                : nil
            let asset = AVURLAsset(url: playURL, options: assetOptions)
            let playerItem = AVPlayerItem(asset: asset)
            // Keep initial buffer threshold tight (1.0s) so 5G/cellular streams begin playing immediately
            // without waiting for iOS's default 5-10s buffer fill.
            playerItem.preferredForwardBufferDuration = 1.0
            playerItem.canUseNetworkResourcesForLiveStreamingWhilePaused = true
            let newPlayer = AVPlayer(playerItem: playerItem)
            newPlayer.actionAtItemEnd = .pause
            newPlayer.defaultRate = playbackRate

            player = newPlayer
            currentItem = virtualItem
            currentTime = max(0, resumeAt)
            pendingInitialSeekTime = resumeAt > 0.5 ? resumeAt : nil
            duration = remoteTrackDurationSeconds ?? virtualItem.durationSeconds ?? 0

            attachTimeObserver(to: newPlayer, playerItem: playerItem)
            attachEndObserver(to: playerItem)
            playerItemStatusObservation = playerItem.observe(\.status, options: [.new]) { [weak self] itemObj, _ in
                if itemObj.status == .failed {
                    let underlyingErr = itemObj.error?.localizedDescription ?? "unknown"
                    let upstreamErr = LocalMediaCacheProxy.upstreamFailureStatus(for: candidate.url)
                    DispatchQueue.main.async {
                        guard let self,
                              self.remoteAttemptToken == token,
                              self.player?.currentItem === itemObj else { return }
                        self.pauseWrappedSession()
                        self.remoteLoadWatchdogTask?.cancel()
                        self.remoteLoadWatchdogTask = nil
                        if self.userDidPause {
                            self.isPlaying = false
                            return
                        }
                        let resumePos = self.livePlaybackTimeNow()
                        if upstreamErr != nil && (!self.remotePlaybackFallbackQueue.isEmpty || self.remoteFallbackRetryHandler != nil) {
                            DebugLogBuffer.shared.append("MJRM remote AVPlayer failed with HTTP \(upstreamErr!); skipping FFmpeg for fallback")
                            self.handleRemotePlaybackFailure(forToken: token, errorDescription: "HTTP \(upstreamErr!)", resumeAt: resumePos)
                        } else {
                            DebugLogBuffer.shared.append("MJRM remote AVPlayer failed (\(underlyingErr)); trying FFmpeg via proxy")
                            self.playWithFFmpegEngine(url: candidate.url, item: virtualItem, headers: cleanHeaders, remoteToken: token, resumeAt: resumePos)
                        }
                    }
                }
            }

            holdLockScreenTransitionAssertion()
            let initialSnap = max(0, resumeAt)
            let isFriendStream = candidate.url.scheme == JamSongServer.scheme
            remoteLoadWatchdogTask?.cancel()
            remoteLoadWatchdogTask = Task { @MainActor [weak self, weak playerItem] in
                defer {
                    if self?.remoteAttemptToken == token {
                        self?.remoteLoadWatchdogTask = nil
                    }
                }
                // Wait up to ~15s while Siri / another audio interruption holds the session before starting
                // the 3.2s/6.5s load timeout, so Siri speaking does not permanently kill the watchdog.
                let interruptionWaitDeadline = Date().addingTimeInterval(15.0)
                while Date() < interruptionWaitDeadline {
                    guard !Task.isCancelled,
                          let self,
                          let playerItem,
                          self.isPlaying,
                          !self.userDidPause,
                          self.remoteAttemptToken == token,
                          self.player?.currentItem === playerItem,
                          abs(self.livePlaybackTimeNow() - initialSnap) <= 0.15 else {
                        return
                    }
                    let blockedByInterruption = self.isAudioInterrupted
                        || AVAudioSession.sharedInstance().isOtherAudioPlaying
                        || self.lastSessionActivationFailed
                        || self.shouldResumeAfterInterruption
                    if !blockedByInterruption {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }

                // Fast zero-byte failover: if 0 bytes arrived after 3.2s and we have backup stream candidates,
                // immediately jump to the next candidate (e.g. VISIONOS HLS) instead of stalling 6.5s on a throttled stream.
                // Friend-to-friend Jam streams over Bluetooth need extra patience before timing out.
                try? await Task.sleep(nanoseconds: isFriendStream ? 6_000_000_000 : 3_200_000_000)
                guard !Task.isCancelled,
                      let self,
                      let playerItem,
                      self.isPlaying,
                      !self.userDidPause,
                      !self.isAudioInterrupted,
                      !AVAudioSession.sharedInstance().isOtherAudioPlaying,
                      !self.lastSessionActivationFailed,
                      !self.shouldResumeAfterInterruption,
                      self.remoteAttemptToken == token,
                      self.player?.currentItem === playerItem,
                      abs(self.livePlaybackTimeNow() - initialSnap) <= 0.15 else {
                    return
                }
                let earlyLoaded = playerItem.loadedTimeRanges.compactMap { $0.timeRangeValue.duration.seconds }.filter(\.isFinite).max() ?? 0
                if earlyLoaded <= 0.05 && (!self.remotePlaybackFallbackQueue.isEmpty || self.remoteFallbackRetryHandler != nil) {
                    DebugLogBuffer.shared.append("MJRM remote AVPlayer had 0 bytes after 3.2s; fast-switching to fallback candidate")
                    self.handleRemotePlaybackFailure(forToken: token, errorDescription: "Timed out loading remote stream.", resumeAt: initialSnap)
                    return
                }

                try? await Task.sleep(nanoseconds: isFriendStream ? 6_000_000_000 : 3_300_000_000)
                guard !Task.isCancelled,
                      self.isPlaying,
                      !self.userDidPause,
                      !self.isAudioInterrupted,
                      !AVAudioSession.sharedInstance().isOtherAudioPlaying,
                      !self.lastSessionActivationFailed,
                      !self.shouldResumeAfterInterruption,
                      self.remoteAttemptToken == token,
                      self.player?.currentItem === playerItem,
                      abs(self.livePlaybackTimeNow() - initialSnap) <= 0.15 else {
                    return
                }
                // If AVPlayer has already downloaded buffer data over cellular and is actively waiting to play,
                // give it an extra 4s grace instead of falsely failing & auto-skipping on Control Center skips.
                let loadedSeconds = playerItem.loadedTimeRanges.compactMap { $0.timeRangeValue.duration.seconds }.filter(\.isFinite).max() ?? 0
                if loadedSeconds > 0.25 && self.player?.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                    self.activatePlaybackAudioSession()
                    self.player?.playImmediately(atRate: Self.effectivePlaybackRate(self.playbackRate))
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    guard !Task.isCancelled,
                          self.isPlaying,
                          !self.userDidPause,
                          !self.isAudioInterrupted,
                          self.remoteAttemptToken == token,
                          self.player?.currentItem === playerItem,
                          abs(self.livePlaybackTimeNow() - initialSnap) <= 0.15 else {
                        return
                    }
                }
                DebugLogBuffer.shared.append("MJRM remote AVPlayer stalled loading stream; trying fallback")
                if !self.remotePlaybackFallbackQueue.isEmpty || self.remoteFallbackRetryHandler != nil {
                    self.handleRemotePlaybackFailure(forToken: token, errorDescription: "Timed out loading remote stream.", resumeAt: initialSnap)
                } else {
                    self.playWithFFmpegEngine(url: candidate.url, item: virtualItem, headers: cleanHeaders, remoteToken: token, resumeAt: initialSnap)
                }
            }

            if !keepIntentGeneration { playbackIntentGeneration &+= 1 }
            userDidPause = false
            hasObservedPlaybackAdvance = false
            lastPlaybackStartAt = Date()
            let rate = Self.effectivePlaybackRate(playbackRate)
            newPlayer.defaultRate = rate
            isPlaying = true
            attachAutoPlayReadyObservers(to: newPlayer, playerItem: playerItem)
            newPlayer.playImmediately(atRate: rate)
            scheduleAutoPlayStartupGuard()
            updateNowPlayingInfo(for: virtualItem)
            if newPlayer.timeControlStatus == .playing && hasObservedPlaybackAdvance {
                syncWrappedSessionStart(for: virtualItem)
            }
        } else {
            if !keepIntentGeneration { playbackIntentGeneration &+= 1 }
            userDidPause = false
            hasObservedPlaybackAdvance = false
            lastPlaybackStartAt = Date()
            playWithFFmpegEngine(url: candidate.url, item: virtualItem, headers: cleanHeaders, remoteToken: token, resumeAt: resumeAt)
            scheduleAutoPlayStartupGuard()
        }
    }

    /// A streamed song finished saving to the library while it plays: from now on it's that saved song (Last Played,
    /// lyrics and timing analysis use the file), and the stream simply keeps playing.
    /// Only when the saved file is the same recording as the stream (lengths within 1.5 s): lyrics are timed to the
    /// saved file, so a different version (a music video with a longer intro) would put every line off.
    @MainActor
    func adoptSavedCopy(_ saved: MediaItem, forRemotePath remotePath: String, sourceVideoID: String? = nil) async {
        guard isPlayableCachedMediaItem(saved) else { return }
        moveStreamLike(to: saved)
        let isSameRemoteTrack: Bool = {
            guard let activePath = currentItem?.relativePath, activePath.hasPrefix("__remote__/") else { return false }
            if activePath == remotePath { return true }
            if let sourceVideoID, !sourceVideoID.isEmpty,
               customMetadataByPath[activePath]?.sourceVideoID == sourceVideoID {
                return true
            }
            return false
        }()
        guard isSameRemoteTrack, let activePath = currentItem?.relativePath else { return }
        let playing = duration
        let savedSeconds: Double
        if let probed = await Task.detached(priority: .utility, operation: {
            FFmpegMediaService.probeMetadata(for: saved.fileURL)?.durationSeconds
        }).value, probed.isFinite, probed > 0 {
            savedSeconds = probed
        } else if let known = saved.durationSeconds, known > 0 {
            savedSeconds = known
        } else {
            savedSeconds = (try? await AVURLAsset(url: saved.fileURL).load(.duration).seconds) ?? 0
        }
        guard currentItem?.relativePath == activePath else { return }
        if let activeIsVideo = currentItem?.isVideo, activeIsVideo && !saved.isVideo {
            DebugLogBuffer.shared.append("MJRM keeping live video stream instead of adopting audio-only saved copy \(saved.fileName)")
            return
        }
        if playing > 1, savedSeconds.isFinite, savedSeconds > 1, abs(savedSeconds - playing) > 1.5 {
            DebugLogBuffer.shared.append(String(format: "MJRM saved copy is a different version (%.1fs, playing %.1fs); kept for next time",
                                                savedSeconds, playing))
            return
        }
        // Preserve cleaner streaming title/artist onto the saved copy if the saved file didn't have verified metadata.
        var adoptedItem = saved
        if savedSeconds.isFinite, savedSeconds > 0 {
            durationsByPath[saved.relativePath] = savedSeconds
            adoptedItem.durationSeconds = savedSeconds
        }
        if customMetadataByPath[saved.relativePath]?.metadataVerifiedByCatalog != true,
           customMetadataByPath[saved.relativePath]?.userEditedAt == nil {
            var entry = customMetadataByPath[saved.relativePath] ?? CustomTrackMetadata()
            var changedMeta = false
            if (entry.artist?.isEmpty ?? true),
               let streamArtist = remoteTrackArtist?.trimmingCharacters(in: .whitespacesAndNewlines),
               !streamArtist.isEmpty,
               !ArtistDatabase.isUnknownArtistPlaceholder(streamArtist),
               !ArtistDatabase.looksLikeUploaderChannel(streamArtist) {
                entry.artist = ArtistDatabase.canonicalizeYouTubeArtist(streamArtist)
                adoptedItem.artist = entry.artist
                changedMeta = true
            }
            let streamTitle = remoteTrackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if (entry.title?.isEmpty ?? true),
               !streamTitle.isEmpty {
                entry.title = streamTitle
                adoptedItem.metadataTitle = streamTitle
                changedMeta = true
            }
            if changedMeta {
                customMetadataByPath[saved.relativePath] = entry
                if let idx = items.firstIndex(where: { $0.relativePath == saved.relativePath }) {
                    mutateItemInPlace(at: idx) { $0 = adoptedItem }
                } else {
                    itemsByPath[saved.relativePath] = adoptedItem
                }
                saveLibraryState()
            }
        }
        DebugLogBuffer.shared.append(String(format: "MJRM saved copy adopted %.1fs file=%@", savedSeconds, adoptedItem.fileName))
        if let art = thumbnails[activePath] ?? thumbnails[remotePath] {
            if customMetadataByPath[adoptedItem.relativePath]?.coverFileName == nil {
                persistCoverImage(art, forPath: adoptedItem.relativePath, maxDimension: 600)
            } else if thumbnails[adoptedItem.relativePath] == nil {
                cacheThumbnail(art, forPath: adoptedItem.relativePath, maxDimension: 600)
            }
        } else if customMetadataByPath[adoptedItem.relativePath]?.coverFileName == nil {
            let vid = sourceVideoID ?? customMetadataByPath[adoptedItem.relativePath]?.sourceVideoID
            if let vid, !vid.isEmpty {
                let targetPath = adoptedItem.relativePath
                Task { @MainActor [weak self] in
                    guard let self,
                          self.customMetadataByPath[targetPath]?.coverFileName == nil,
                          let ytImg = await Self.fetchYouTubeFallbackArtwork(videoID: vid) else { return }
                    self.persistCoverImage(ytImg, forPath: targetPath, maxDimension: 480)
                }
            }
        }
        if let oldRemoteItem = currentItem {
            SyncedLyricsService.shared.migrateCachedLyrics(from: oldRemoteItem, to: adoptedItem)
        }
        currentItem = adoptedItem
        adoptWrappedActiveTrack(fromOldPath: activePath, to: adoptedItem)
        // It's playing now, so it shouldn't also be waiting in Playing Next, unless it was put there by hand.
        if upNextPaths.contains(adoptedItem.relativePath), !manualQueuePaths.contains(adoptedItem.relativePath) {
            upNextPaths.removeAll { $0 == adoptedItem.relativePath }
            saveLibraryState()
        }
        updateNowPlayingInfo(for: adoptedItem)
        // The saved song is analyzed before library songs waiting in the background.
        SongIdentificationService.shared.prioritize(adoptedItem)
    }

    private func playWithFFmpegEngine(
        url: URL,
        item: MediaItem,
        headers: [String: String]?,
        remoteToken: UUID? = nil,
        resumeAt: Double = 0
    ) {
        holdLockScreenTransitionAssertion()
        _ = tryActivatePlaybackAudioSession()
        cleanupObservers()
        ffmpegTimeTimer?.invalidate()
        ffmpegTimeTimer = nil
        ffmpegPlayer?.shutdown()
        ffmpegPlayer = nil
        ksBridge = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        equalizerPlayer.stop()
        isUsingEqualizerBackend = false
        remoteLoadWatchdogTask?.cancel()
        remoteLoadWatchdogTask = nil

        let resolvedPlayURL: URL = {
            guard !url.isFileURL else { return url }
            let lower = url.absoluteString.lowercased()
            let ext = url.pathExtension.lowercased()
            if ext == "m3u8" || lower.contains(".m3u8") {
                return url
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { LocalMediaCacheProxy.shared.start() }
            } else {
                Task { @MainActor in LocalMediaCacheProxy.shared.start() }
            }
            return LocalMediaCacheProxy.proxiedURL(for: url, headers: headers)
        }()

        let options = KSOptions()
        let appInBackground = isInBackground || (Thread.isMainThread && MainActor.assumeIsolated { UIApplication.shared.applicationState == .background })
        Self.configureKSOptions(options, url: resolvedPlayURL, headers: headers, isVideo: item.isVideo, appInBackground: appInBackground)

        let bridge = KSMEPlayerBridge(manager: self)
        let ksPlayer = KSMEPlayer(url: resolvedPlayURL, options: options)
        ksPlayer.delegate = bridge
        ksPlayer.playbackRate = playbackRate

        self.ksBridge = bridge
        self.ffmpegPlayer = ksPlayer
        self.isUsingFFmpegBackend = true
        self.currentItem = item
        self.currentTime = max(0, resumeAt)
        self.pendingInitialSeekTime = resumeAt > 0.5 ? resumeAt : nil
        self.lastFFmpegObservedTime = max(0, resumeAt)
        self.lastFFmpegAdvanceUptime = ProcessInfo.processInfo.systemUptime
        self.ffmpegStallRecoveryAttempts = 0
        self.duration = item.durationSeconds ?? 0
        self.isPlaying = true

        if !url.isFileURL || item.relativePath.hasPrefix("__remote__/") {
            let activeToken = remoteToken ?? remoteAttemptToken
            let initialSnap = max(0, resumeAt)
            remoteLoadWatchdogTask = Task { @MainActor [weak self, weak ksPlayer] in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard !Task.isCancelled,
                      let self,
                      let ksPlayer,
                      self.isPlaying,
                      !self.userDidPause,
                      !self.isAudioInterrupted,
                      !AVAudioSession.sharedInstance().isOtherAudioPlaying,
                      !self.lastSessionActivationFailed,
                      !self.shouldResumeAfterInterruption,
                      self.isUsingFFmpegBackend,
                      self.ffmpegPlayer === ksPlayer,
                      self.remoteAttemptToken == activeToken,
                      abs(self.livePlaybackTimeNow() - initialSnap) <= 0.15 || !ksPlayer.isPlaying else {
                    return
                }
                DebugLogBuffer.shared.append("MJRM remote FFmpeg timed out opening stream; trying fallback")
                self.handleRemotePlaybackFailure(forToken: activeToken, errorDescription: "Timed out opening remote stream.", resumeAt: initialSnap)
            }
        }

        ksPlayer.prepareToPlay()
        startFFmpegTimer()
        updateNowPlayingInfo(for: item)
    }

    @MainActor
    private func handleRemotePlaybackFailure(
        forToken token: UUID,
        errorDescription: String,
        resumeAt: Double = 0,
        skipStaleFallbackCandidates: Bool = false
    ) {
        guard remoteAttemptToken == token else { return }
        remoteLoadWatchdogTask?.cancel()
        remoteLoadWatchdogTask = nil
        if userDidPause {
            isPlaying = false
            return
        }

        // If the remote stream was already adopted as a local saved file on disk, hot-swap immediately
        // onto the local file at `resumeAt` instead of re-fetching YouTube over cellular!
        if let localSaved = currentItem,
           !localSaved.relativePath.hasPrefix("__remote__/"),
           FileManager.default.fileExists(atPath: localSaved.fileURL.path) {
            DebugLogBuffer.shared.append("MJRM remote failed after local copy was saved; hot-swapping to local file at \(String(format: "%.1f", resumeAt))s")
            _ = reloadLocalTrackPreservingContext(localSaved, at: resumeAt)
            return
        }

        if skipStaleFallbackCandidates {
            remotePlaybackFallbackQueue.removeAll()
        }

        if !remotePlaybackFallbackQueue.isEmpty {
            let next = remotePlaybackFallbackQueue.removeFirst()
            let previousPath = currentItem?.relativePath
            let nextToken = UUID()
            remoteAttemptToken = nextToken
            stopCurrentEngines()
            DebugLogBuffer.shared.append("MJRM remote stream failed (\(errorDescription)); trying fallback \(next.url.host ?? "stream")")
            let nextVirtualItem = makeRemoteVirtualItem(
                for: next,
                title: remoteTrackTitle.isEmpty ? (currentItem?.displayTitle ?? "Stream Media") : remoteTrackTitle,
                artist: remoteTrackArtist ?? currentItem?.artist,
                sourceVideoID: remoteTrackSourceVideoID,
                durationSeconds: remoteTrackDurationSeconds ?? currentItem?.durationSeconds,
                previousArtworkPath: previousPath
            )
            if let previousPath {
                adoptWrappedActiveTrack(fromOldPath: previousPath, to: nextVirtualItem)
            }
            startRemoteCandidate(
                next,
                virtualItem: nextVirtualItem,
                token: nextToken,
                resumeAt: resumeAt,
                keepIntentGeneration: true
            )
            return
        }

        // Allow up to 3 fresh stream re-resolutions per song (counter resets whenever >3s of clean playback passes)
        // with brief backoff so a 5G dead zone / Wi-Fi handoff never skips a song on attempt 1.
        // Do NOT burn retry attempts while offline: pause cleanly, preserve resumeAt, and wait up to 45s for reconnection.
        if remoteFreshRetryCount < 3, let retryHandler = remoteFallbackRetryHandler {
            let previousPath = currentItem?.relativePath
            let savedResumeAt = clampedResumeTime(resumeAt, for: currentItem)
            remoteRetryTask?.cancel()
            remoteRetryTask = nil
            stopCurrentEngines()
            let retryToken = UUID()
            remoteAttemptToken = retryToken
            isPlaying = false
            currentTime = savedResumeAt
            if let currentItem {
                updateNowPlayingInfo(for: currentItem)
            }
            remoteRetryTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.remoteAttemptToken == retryToken {
                        self.remoteRetryTask = nil
                    }
                }
                let backoffsNs: [UInt64] = [0, 1_500_000_000, 3_000_000_000]
                var attemptIdx = 0
                while self.remoteFreshRetryCount < 3 {
                    if !NetworkStatus.shared.isConnected {
                        DebugLogBuffer.shared.append("MJRM remote playback paused offline at \(String(format: "%.1f", savedResumeAt))s; waiting up to 45s for network")
                        self.isPlaying = false
                        self.currentTime = savedResumeAt
                        if let cur = self.currentItem {
                            self.updateNowPlayingInfo(for: cur)
                        }
                        let waitDeadline = Date().addingTimeInterval(45.0)
                        while !NetworkStatus.shared.isConnected && Date() < waitDeadline {
                            try? await Task.sleep(nanoseconds: 500_000_000)
                            guard !Task.isCancelled,
                                  self.remoteAttemptToken == retryToken,
                                  !self.userDidPause,
                                  !self.isAudioInterrupted else {
                                return
                            }
                        }
                        if !NetworkStatus.shared.isConnected {
                            DebugLogBuffer.shared.append("MJRM still offline after 45s; pausing cleanly without skipping track")
                            self.isPlaying = false
                            self.currentTime = savedResumeAt
                            self.pauseWrappedSession()
                            if let cur = self.currentItem {
                                self.updateNowPlayingInfo(for: cur)
                            }
                            self.errorMessage = "No internet connection. Tap play to retry."
                            return
                        }
                        DebugLogBuffer.shared.append("MJRM network restored; resuming stream at \(String(format: "%.1f", savedResumeAt))s")
                        attemptIdx = 0
                    }

                    let delay = backoffsNs[min(attemptIdx, backoffsNs.count - 1)]
                    attemptIdx += 1
                    if delay > 0 {
                        try? await Task.sleep(nanoseconds: delay)
                    }
                    guard !Task.isCancelled,
                          self.remoteAttemptToken == retryToken,
                          !self.userDidPause,
                          !self.isAudioInterrupted else {
                        return
                    }
                    if !NetworkStatus.shared.isConnected {
                        continue
                    }
                    self.remoteFreshRetryCount += 1
                    DebugLogBuffer.shared.append("MJRM remote stream candidates exhausted (attempt \(self.remoteFreshRetryCount)/3); resolving fresh stream")
                    if let fresh = await retryHandler(),
                       !fresh.isEmpty,
                       self.remoteAttemptToken == retryToken {
                        guard !self.userDidPause, !self.isAudioInterrupted else {
                            self.isPlaying = false
                            return
                        }
                        let firstFresh = fresh[0]
                        self.remotePlaybackFallbackQueue = Array(fresh.dropFirst())
                        let nextToken = UUID()
                        self.remoteAttemptToken = nextToken
                        self.remoteRetryTask = nil
                        let nextVirtualItem = self.makeRemoteVirtualItem(
                            for: firstFresh,
                            title: self.remoteTrackTitle.isEmpty ? (self.currentItem?.displayTitle ?? "Stream Media") : self.remoteTrackTitle,
                            artist: self.remoteTrackArtist ?? self.currentItem?.artist,
                            sourceVideoID: self.remoteTrackSourceVideoID,
                            durationSeconds: self.remoteTrackDurationSeconds ?? self.currentItem?.durationSeconds,
                            previousArtworkPath: previousPath
                        )
                        if let previousPath {
                            self.adoptWrappedActiveTrack(fromOldPath: previousPath, to: nextVirtualItem)
                        }
                        self.startRemoteCandidate(
                            firstFresh,
                            virtualItem: nextVirtualItem,
                            token: nextToken,
                            resumeAt: savedResumeAt,
                            keepIntentGeneration: true
                        )
                        return
                    }
                }
                guard self.remoteAttemptToken == retryToken, !self.userDidPause else {
                    self.isPlaying = false
                    return
                }
                if !NetworkStatus.shared.isConnected {
                    self.isPlaying = false
                    self.currentTime = savedResumeAt
                    self.pauseWrappedSession()
                    if let cur = self.currentItem {
                        self.updateNowPlayingInfo(for: cur)
                    }
                    self.errorMessage = "No internet connection. Tap play to retry."
                    return
                }
                self.finalizeRemoteTerminalFailure(forToken: retryToken, errorDescription: errorDescription)
            }
            return
        }

        if !NetworkStatus.shared.isConnected {
            let savedResumeAt = clampedResumeTime(resumeAt, for: currentItem)
            stopCurrentEngines()
            isPlaying = false
            currentTime = savedResumeAt
            pauseWrappedSession()
            if let cur = currentItem {
                updateNowPlayingInfo(for: cur)
            }
            errorMessage = "No internet connection. Tap play to retry."
            return
        }

        finalizeRemoteTerminalFailure(forToken: token, errorDescription: errorDescription)
    }

    @MainActor
    private func finalizeRemoteTerminalFailure(forToken token: UUID, errorDescription: String) {
        guard remoteAttemptToken == token else { return }
        let terminalHandler = remoteTerminalFailureHandler
        clearRemoteFallbackChain()
        stopCurrentEngines()
        isPlaying = false
        pauseWrappedSession()
        let handledSilently = terminalHandler?() ?? false
        if !handledSilently {
            currentItem = nil
            currentTime = 0
            duration = 0
            NowPlayingManager.clear()
            errorMessage = "Playback error: \(errorDescription)"
        }
    }

    private func stopCurrentEngines(preserveAutoDiscoverTask: Bool = false) {
        pauseWrappedSession()
        isScrubbing = false
        seekGeneration &+= 1
        pendingInitialSeekTime = nil
        startupAutoPlayTask?.cancel()
        startupAutoPlayTask = nil
        bluetoothTakeoverTask?.cancel()
        bluetoothTakeoverTask = nil
        lockScreenGuardTask?.cancel()
        lockScreenGuardTask = nil
        remoteResumeVerifyTask?.cancel()
        remoteResumeVerifyTask = nil
        playbackStallRecoveryTask?.cancel()
        playbackStallRecoveryTask = nil
        routeChangeVerifyTask?.cancel()
        routeChangeVerifyTask = nil
        externalVideoPauseDebounceTask?.cancel()
        externalVideoPauseDebounceTask = nil
        if !preserveAutoDiscoverTask && !isExecutingAutoDiscoverTask {
            pendingAutoDiscoverTask?.cancel()
            pendingAutoDiscoverTask = nil
            activeAutoDiscoverTaskID = nil
        }
        if !isExecutingQueuedRemoteResolveTask {
            queuedRemoteResolveTask?.cancel()
            queuedRemoteResolveTask = nil
        }
        remoteLoadWatchdogTask?.cancel()
        remoteLoadWatchdogTask = nil
        remoteRetryTask?.cancel()
        remoteRetryTask = nil
        siriMixUpgradeTask?.cancel()
        siriMixUpgradeTask = nil
        isMixingForSiriFallback = false
        LocalMediaCacheProxy.setActivePlaybackURL(nil)
        cleanupObservers()
        ffmpegTimeTimer?.invalidate()
        ffmpegTimeTimer = nil
        seekSettlingUntil = .distantPast
        seekStartedAt = nil
        queuedSeekTarget = nil
        ffmpegPlayer?.shutdown()
        ffmpegPlayer = nil
        ksBridge = nil
        isUsingFFmpegBackend = false

        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        equalizerPlayer.stop()
        isUsingEqualizerBackend = false
    }

    private func attachFailureFallbackObserver(to playerItem: AVPlayerItem, item: MediaItem) {
        playerItemStatusObservation = playerItem.observe(\.status, options: [.new]) { [weak self] itemObj, _ in
            if itemObj.status == .failed {
                let avErr = itemObj.error?.localizedDescription ?? "unknown"
                DispatchQueue.main.async {
                    guard let self,
                          self.player?.currentItem === itemObj,
                          self.currentItem?.relativePath == item.relativePath else { return }
                    self.pauseWrappedSession()
                    if self.userDidPause {
                        self.isPlaying = false
                        return
                    }
                    let resumePos = self.livePlaybackTimeNow()
                    DebugLogBuffer.shared.append("MJRM AVPlayer failed for \(item.fileName): \(avErr)")
                    if !Self.ensureLockScreenReadableProtection(at: item.fileURL) {
                        self.needsProtectionRepairRetry = true
                    }
                    if !FileManager.default.isReadableFile(atPath: item.fileURL.path) {
                        self.needsProtectionRepairRetry = true
                        self.isPlaying = false
                        self.pauseWrappedSession()
                        self.updateNowPlayingInfo(for: item)
                        self.errorMessage = "File is locked while screen is off. Unlock your iPhone once with MuseJRM open to finish updating file permissions."
                        return
                    }
                    let appInBackground = self.isInBackground || MainActor.assumeIsolated { UIApplication.shared.applicationState == .background }
                    // In background/lock transitions, try native CoreAudio playback first for local non-HLS media
                    // so transient background video/VideoToolbox interruptions don't trigger avformat errors.
                    if appInBackground && !item.isHLS && !self.didAttemptAudioRescueForCurrentItem {
                        self.didAttemptAudioRescueForCurrentItem = true
                        if self.tryEqualizerAudioRescue(for: item, resumingAt: resumePos) {
                            return
                        }
                    }
                    self.playWithFFmpegEngine(url: item.fileURL, item: item, headers: nil, resumeAt: resumePos)
                }
            }
        }
    }

    @discardableResult
    private func tryEqualizerAudioRescue(for item: MediaItem, resumingAt seconds: Double = 0) -> Bool {
        guard !item.isHLS, !item.relativePath.hasPrefix("__remote__/") else { return false }
        do {
            stopCurrentEngines()
            activatePlaybackAudioSession()
            equalizerPlayer.setPlaybackRate(playbackRate)
            try equalizerPlayer.play(url: item.fileURL)
            if seconds > 0.5 && seconds < equalizerPlayer.duration {
                equalizerPlayer.seek(to: seconds)
            }
            isUsingEqualizerBackend = true
            remoteStreamSourceURL = nil
            remoteStreamProxiedPort = nil
            currentItem = item
            currentTime = equalizerPlayer.currentTime
            duration = equalizerPlayer.duration > 0 ? equalizerPlayer.duration : (item.durationSeconds ?? 0)
            isPlaying = equalizerPlayer.isEngineActive
            updateNowPlayingInfo(for: item)
            if isPlaying {
                syncWrappedSessionStart(for: item)
            }
            DebugLogBuffer.shared.append("MJRM CoreAudio rescue active for \(item.fileName)")
            return isPlaying
        } catch {
            equalizerPlayer.stop()
            isUsingEqualizerBackend = false
            return false
        }
    }

    private func updateProgressTimersForBackgroundState(_ inBackground: Bool) {
        equalizerPlayer.setBackgroundThrottled(inBackground)
        if ffmpegTimeTimer != nil {
            startFFmpegTimer()
        }
        if let player, let playerItem = player.currentItem, let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
            attachTimeObserver(to: player, playerItem: playerItem)
        }
    }

    private func startFFmpegTimer() {
        ffmpegTimeTimer?.invalidate()
        lastFFmpegObservedTime = currentTime
        lastFFmpegAdvanceUptime = ProcessInfo.processInfo.systemUptime
        let interval: TimeInterval = isInBackground ? 0.5 : 0.05
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self, self.isUsingFFmpegBackend, let ks = self.ffmpegPlayer else { return }
            let nowUptime = ProcessInfo.processInfo.systemUptime
            if !self.isScrubbing {
                let elapsed = ks.currentPlaybackTime
                let settling = Date() < self.seekSettlingUntil
                if elapsed.isFinite && elapsed >= 0 {
                    if abs(elapsed - self.lastFFmpegObservedTime) > 0.03 {
                        self.lastFFmpegObservedTime = elapsed
                        self.lastFFmpegAdvanceUptime = nowUptime
                        self.ffmpegStallRecoveryAttempts = 0
                        if self.pendingInitialSeekTime == nil && self.seekStartedAt == nil {
                            if elapsed < self.lastCleanProgressAdvanceAnchor {
                                self.lastCleanProgressAdvanceAnchor = elapsed
                            } else if elapsed - self.lastCleanProgressAdvanceAnchor > 3.0 {
                                self.lastCleanProgressAdvanceAnchor = elapsed
                                self.remoteFreshRetryCount = 0
                            }
                            if elapsed < self.lastPrematureEOFResetAnchor {
                                self.lastPrematureEOFResetAnchor = elapsed
                            } else if elapsed - self.lastPrematureEOFResetAnchor > 10.0 {
                                self.lastPrematureEOFResetAnchor = elapsed
                                self.prematureRemoteEOFRetryCount = 0
                            }
                        }
                        if elapsed > 2.0 {
                            self.consecutiveQuickLocalFailures = 0
                            self.consecutiveQueuedRemoteFailures = 0
                        }
                    }
                    if settling && abs(elapsed - self.seekSettlingTarget) > 0.15 {
                        // Ignore stale pre-seek ticks until KSPlayer lands on the target timestamp.
                    } else {
                        if settling {
                            self.seekSettlingUntil = .distantPast
                        }
                        if elapsed > 0.1 && !self.hasObservedPlaybackAdvance {
                            self.markPlaybackObservedAdvance()
                            if let currentItem = self.currentItem {
                                self.updateNowPlayingInfo(for: currentItem)
                            }
                        }
                        if elapsed > 0.25, self.remoteLoadWatchdogTask != nil {
                            self.remoteLoadWatchdogTask?.cancel()
                            self.remoteLoadWatchdogTask = nil
                        }
                        if Self.timeWorthPublishing(elapsed, previous: self.currentTime, inBackground: self.isInBackground) {
                            self.currentTime = elapsed
                        }
                    }
                }
                // Detect mid-song FFmpeg silent freezes (piggybacks on existing active timer — zero extra battery).
                let stallThreshold: TimeInterval = self.isActivePlayerRemote ? 6.5 : 3.5
                if self.isPlaying,
                   self.hasObservedPlaybackAdvance,
                   !self.userDidPause,
                   !self.isAudioInterrupted,
                   self.interruptionResumeTask == nil,
                   (self.duration <= 0 || self.currentTime < self.duration - 0.5),
                   (!ks.isPlaying || (nowUptime - self.lastFFmpegAdvanceUptime) >= stallThreshold) {
                    self.lastFFmpegAdvanceUptime = nowUptime
                    self.recoverStalledFFmpegPlayback()
                }
            }
            let dur = ks.duration
            if dur.isFinite, dur > 0, abs(self.duration - dur) > 0.2 {
                self.duration = dur
                if let path = self.currentItem?.relativePath, !path.hasPrefix("__remote__/") {
                    self.durationsByPath[path] = dur
                }
                if let currentItem = self.currentItem {
                    self.updateNowPlayingInfo(for: currentItem)
                }
            }
            self.triggerNearEndPrewarmIfNeeded(elapsed: self.currentTime, totalDuration: self.duration)
            self.syncWrappedHeartbeat()
        }
        RunLoop.main.add(timer, forMode: .common)
        ffmpegTimeTimer = timer
    }

    private func recoverStalledFFmpegPlayback() {
        guard isUsingFFmpegBackend,
              let ks = ffmpegPlayer,
              let item = currentItem,
              isPlaying,
              !userDidPause,
              !isAudioInterrupted else { return }
        pauseWrappedSession()
        let resumeAt = livePlaybackTimeNow()
        ffmpegStallRecoveryAttempts += 1
        if ffmpegStallRecoveryAttempts == 1 {
            DebugLogBuffer.shared.append("MJRM FFmpeg stalled at \(String(format: "%.1f", resumeAt))s; re-kicking playback")
            _ = tryActivatePlaybackAudioSession()
            ks.pause()
            ks.playbackRate = Self.effectivePlaybackRate(playbackRate)
            ks.play()
        } else if ffmpegStallRecoveryAttempts == 2 {
            DebugLogBuffer.shared.append("MJRM FFmpeg still stalled at \(String(format: "%.1f", resumeAt))s; reloading track")
            if !item.relativePath.hasPrefix("__remote__/"),
               FileManager.default.fileExists(atPath: item.fileURL.path) {
                _ = reloadLocalTrackPreservingContext(item, at: resumeAt)
            } else if isActivePlayerRemote {
                let pathChanged = NetworkStatus.shared.pathGeneration != remoteStreamStartPathGeneration
                Task { @MainActor in
                    self.handleRemotePlaybackFailure(
                        forToken: self.remoteAttemptToken,
                        errorDescription: "FFmpeg playback stalled",
                        resumeAt: resumeAt,
                        skipStaleFallbackCandidates: pathChanged
                    )
                }
            } else {
                isPlaying = false
                updateNowPlayingInfo(for: item)
            }
        } else {
            isPlaying = false
            updateNowPlayingInfo(for: item)
        }
    }

    fileprivate func handleFFmpegReady(player: any MediaPlayerProtocol) {
        guard isUsingFFmpegBackend, let ks = player as? KSMEPlayer, ks === ffmpegPlayer else { return }
        if player.duration.isFinite, player.duration > 0 {
            duration = player.duration
            if let path = currentItem?.relativePath, !path.hasPrefix("__remote__/") {
                durationsByPath[path] = player.duration
            }
        }
        if #available(iOS 14.2, *) {
            player.pipController?.canStartPictureInPictureAutomaticallyFromInline = AppSettings.showsVideoWindowWhenLeavingApp
        }
        player.playbackRate = Self.effectivePlaybackRate(playbackRate)
        if !userDidPause && !isAudioInterrupted && isPlaying {
            _ = tryActivatePlaybackAudioSession()
            if let seekTarget = pendingInitialSeekTime, seekTarget > 0.5 {
                pendingInitialSeekTime = nil
                let clamped = duration > 1 ? min(seekTarget, duration - 0.5) : seekTarget
                ks.seek(time: clamped) { [weak self, weak ks] _ in
                    DispatchQueue.main.async {
                        guard let self,
                              let ks,
                              self.isUsingFFmpegBackend,
                              self.ffmpegPlayer === ks,
                              !self.userDidPause,
                              !self.isAudioInterrupted,
                              self.isPlaying else { return }
                        ks.play()
                        if let currentItem = self.currentItem {
                            self.updateNowPlayingInfo(for: currentItem)
                            if self.isConfirmedPlayingForWrapped() {
                                self.syncWrappedSessionStart(for: currentItem)
                            }
                        }
                    }
                }
            } else {
                pendingInitialSeekTime = nil
                player.play()
                isPlaying = true
                if let currentItem {
                    updateNowPlayingInfo(for: currentItem)
                    if isConfirmedPlayingForWrapped() {
                        syncWrappedSessionStart(for: currentItem)
                    }
                }
            }
        } else {
            pendingInitialSeekTime = nil
            player.pause()
            isPlaying = false
            if let currentItem {
                updateNowPlayingInfo(for: currentItem)
            }
        }
    }

    @MainActor
    func saveCurrentRemoteStreamOffline(using downloader: WebMediaDownloader) {
        guard let sourceURL = remoteStreamSourceURL else { return }
        let title = currentItem?.displayTitle ?? "Stream Media"
        let rawName = currentItem?.fileName ?? "stream.mp4"
        let safeFileName = rawName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        if let cachedBin = LocalMediaCacheProxy.cachedDataURL(for: sourceURL) {
            let tempCopy = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString)_\(safeFileName)")
            if (try? FileManager.default.copyItem(at: cachedBin, to: tempCopy)) != nil {
                _ = importTemporaryFile(from: tempCopy, preferredFileName: safeFileName)
                return
            }
        }
        downloader.downloadDirectMedia(from: sourceURL, title: title)
    }

    @MainActor
    fileprivate func handleFFmpegFinish(player: any MediaPlayerProtocol, error: Error?) {
        guard isUsingFFmpegBackend, let ks = player as? KSMEPlayer, ks === ffmpegPlayer else { return }
        remoteLoadWatchdogTask?.cancel()
        remoteLoadWatchdogTask = nil
        if userDidPause {
            isPlaying = false
            return
        }
        if let error {
            pauseWrappedSession()
            let resumePos = livePlaybackTimeNow()
            DebugLogBuffer.shared.append("MJRM FFmpeg finished with error for \(currentItem?.fileName ?? "-"): \(error.localizedDescription)")
            if isActivePlayerRemote {
                handleRemotePlaybackFailure(forToken: remoteAttemptToken, errorDescription: error.localizedDescription, resumeAt: resumePos)
                return
            }
            if let item = currentItem, !item.relativePath.hasPrefix("__remote__/"), !item.isHLS {
                if !didAttemptAudioRescueForCurrentItem,
                   FileManager.default.isReadableFile(atPath: item.fileURL.path) {
                    didAttemptAudioRescueForCurrentItem = true
                    if tryEqualizerAudioRescue(for: item, resumingAt: resumePos) {
                        return
                    }
                }
                if !FileManager.default.fileExists(atPath: item.fileURL.path) {
                    isPlaying = false
                    pauseWrappedSession()
                    errorMessage = "File not found: \(item.fileName)"
                    return
                }
                if !FileManager.default.isReadableFile(atPath: item.fileURL.path) {
                    needsProtectionRepairRetry = true
                    isPlaying = false
                    pauseWrappedSession()
                    errorMessage = "File is locked while screen is off. Unlock your iPhone once with MuseJRM open to finish updating file permissions."
                    return
                }
            }
            isPlaying = false
            pauseWrappedSession()
            errorMessage = "Playback error: \(error.localizedDescription)"
            return
        }
        if isActivePlayerRemote,
           prematureRemoteEOFRetryCount < 3,
           duration > 15,
           !isScrubbing {
            let pos = livePlaybackTimeNow()
            if pos < duration - 4.0 {
                prematureRemoteEOFRetryCount += 1
                DebugLogBuffer.shared.append(String(format: "MJRM FFmpeg premature remote EOF at %.1f/%.1fs (attempt %d/3); retrying stream", pos, duration, prematureRemoteEOFRetryCount))
                handleRemotePlaybackFailure(forToken: remoteAttemptToken, errorDescription: "Premature remote EOF", resumeAt: pos)
                return
            }
        }
        handlePlaybackEnded()
    }

    func togglePlayPause() {
        AppHaptics.light()
        isPlaying ? pause() : resume()
    }

    func resume() {
        holdLockScreenTransitionAssertion()
        playbackIntentGeneration &+= 1
        userDidPause = false
        restoredPausedOnLaunch = false
        pausedByOutputDisconnect = false
        isRecoveringFromConfigChange = false
        isAudioInterrupted = false
        shouldResumeAfterInterruption = false
        interruptionResumeTask?.cancel()
        interruptionResumeTask = nil
        remoteRetryTask?.cancel()
        remoteRetryTask = nil
        remoteFreshRetryCount = 0
        prematureRemoteEOFRetryCount = 0
        performSingleResumeAttempt(triggerRecoveryIfInactive: true)
    }

    var shouldAutoPlayAttachedPlayer: Bool {
        !userDidPause && currentItem != nil && isPlaying
    }

    nonisolated static func effectivePlaybackRate(_ rate: Float) -> Float {
        (rate.isFinite && rate >= 0.25) ? min(rate, 4.0) : 1.0
    }

    nonisolated static func shouldEnforceStartupAutoPlay(
        userDidPause: Bool,
        hasCurrentItem: Bool,
        isActuallyRunning: Bool,
        hasObservedAdvance: Bool,
        elapsedSincePlayStart: TimeInterval
    ) -> Bool {
        guard !userDidPause, hasCurrentItem, !isActuallyRunning else { return false }
        return !hasObservedAdvance || elapsedSincePlayStart < 2.5
    }

    /// Re-kicks playback when opening the full-screen player or finishing initial buffering if a
    /// sheet/WKWebView/audio-session transition left the newly started track paused.
    func ensureAutoPlayWhenPlayerOpens() {
        guard !userDidPause, currentItem != nil, (isPlaying || shouldResumeAfterInterruption) else { return }
        if currentItem?.relativePath.contains("/pending/") == true { return }
        let elapsed = Date().timeIntervalSince(lastPlaybackStartAt)
        guard Self.shouldEnforceStartupAutoPlay(
            userDidPause: userDidPause,
            hasCurrentItem: true,
            isActuallyRunning: isPlayerConfirmedPlaying,
            hasObservedAdvance: hasObservedPlaybackAdvance,
            elapsedSincePlayStart: elapsed
        ) else {
            return
        }
        // While Siri/CallKit still holds an active interruption, do NOT wipe `shouldResumeAfterInterruption`;
        // wait for `.ended(.shouldResume)` so `resumeAfterInterruptionWithRetries()` takes over cleanly.
        if isAudioInterrupted {
            return
        }
        _ = tryActivatePlaybackAudioSession()
        _ = performSingleResumeAttempt(triggerRecoveryIfInactive: false)
    }

    private func scheduleAutoPlayStartupGuard() {
        let gen = playbackIntentGeneration
        let startSnapshot = livePlaybackTimeNow()
        startupAutoPlayTask?.cancel()
        startupAutoPlayTask = Task { @MainActor [weak self] in
            // Cover both fast local starts (150ms) and Siri spoken-dialog handoffs (~2-8s while Siri
            // finishes speaking "Playing ..." and releases the iOS audio session).
            let delays: [UInt64] = [
                150_000_000, 450_000_000, 900_000_000,
                1_000_000_000, 1_200_000_000, 1_500_000_000, 1_500_000_000, 1_500_000_000
            ]
            for (index, delayNs) in delays.enumerated() {
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled,
                      let self,
                      self.playbackIntentGeneration == gen,
                      !self.userDidPause,
                      self.currentItem != nil else {
                    return
                }
                let liveNow = self.livePlaybackTimeNow()
                let advanced = liveNow > startSnapshot + 0.08
                if self.isPlayerConfirmedPlaying && advanced {
                    self.markPlaybackObservedAdvance()
                    return
                }
                if !self.isAudioInterrupted {
                    self.ensureAutoPlayWhenPlayerOpens()
                    if index == delays.count - 1 && self.isUsingEqualizerBackend && !advanced {
                        _ = self.tryActivatePlaybackAudioSession()
                        _ = self.equalizerPlayer.forceRecoverPlayback(at: startSnapshot)
                        self.isPlaying = self.equalizerPlayer.isEngineActive
                        if let item = self.currentItem {
                            self.updateNowPlayingInfo(for: item)
                        }
                    }
                }
            }
        }
    }

    private func attachAutoPlayReadyObservers(to player: AVPlayer, playerItem: AVPlayerItem) {
        playerReadyStatusObservation?.invalidate()
        playerReadyStatusObservation = playerItem.observe(\.status, options: [.new]) { [weak self] itemObj, _ in
            guard itemObj.status == .readyToPlay else { return }
            DispatchQueue.main.async {
                guard let self,
                      self.player?.currentItem === itemObj,
                      let activePlayer = self.player else { return }
                if let seekTarget = self.pendingInitialSeekTime {
                    self.pendingInitialSeekTime = nil
                    let shouldResume = self.isPlaying && !self.userDidPause && !self.isAudioInterrupted
                    self.seek(to: seekTarget, resumeAfterSeek: shouldResume)
                    return
                }
                guard !self.userDidPause,
                      !self.isAudioInterrupted,
                      self.isPlaying,
                      activePlayer.timeControlStatus == .paused else { return }
                if self.tryActivatePlaybackAudioSession() {
                    let rate = Self.effectivePlaybackRate(self.playbackRate)
                    activePlayer.defaultRate = rate
                    activePlayer.playImmediately(atRate: rate)
                }
            }
        }
        playerTimeControlObservation?.invalidate()
        playerTimeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            DispatchQueue.main.async {
                guard let self, self.player === observedPlayer else { return }
                switch observedPlayer.timeControlStatus {
                case .playing:
                    self.externalVideoPauseDebounceTask?.cancel()
                    self.externalVideoPauseDebounceTask = nil
                    let wasPausedVideo = !self.isPlaying && (self.currentItem?.isVideo == true)
                    self.markPlaybackObservedAdvance()
                    if wasPausedVideo {
                        self.isPlaying = true
                        self.userDidPause = false
                        self.restoredPausedOnLaunch = false
                    }
                    if let item = self.currentItem {
                        self.updateNowPlayingInfo(for: item)
                        if self.isConfirmedPlayingForWrapped() {
                            self.syncWrappedSessionStart(for: item)
                        }
                    }
                case .waitingToPlayAtSpecifiedRate:
                    // Pause Wrapped session while AVPlayer is buffering/stalled.
                    self.pauseWrappedSession()
                    // When the user finishes dragging AVPlayerViewController's native scrubber on a remote video,
                    // AVKit sets rate > 0 and enters `.waitingToPlayAtSpecifiedRate` while buffering.
                    self.externalVideoPauseDebounceTask?.cancel()
                    self.externalVideoPauseDebounceTask = nil
                    if self.currentItem?.isVideo == true,
                       !self.isPlaying,
                       observedPlayer.rate > 0,
                       !self.isAudioInterrupted {
                        self.isPlaying = true
                        self.userDidPause = false
                        if let item = self.currentItem {
                            self.updateNowPlayingInfo(for: item)
                        }
                    }
                case .paused:
                    self.pauseWrappedSession()
                    let elapsed = Date().timeIntervalSince(self.lastPlaybackStartAt)
                    let atEOF = self.duration > 1 && self.livePlaybackTimeNow() >= self.duration - 0.35
                    if Self.shouldEnforceStartupAutoPlay(
                        userDidPause: self.userDidPause,
                        hasCurrentItem: self.currentItem != nil,
                        isActuallyRunning: false,
                        hasObservedAdvance: self.hasObservedPlaybackAdvance,
                        elapsedSincePlayStart: elapsed
                    ), self.isPlaying, !self.isAudioInterrupted, !self.isScrubbing, !atEOF {
                        let nowUptime = ProcessInfo.processInfo.systemUptime
                        guard nowUptime - self.lastAudioPlayerPausedKickUptime >= 0.30 else { return }
                        self.lastAudioPlayerPausedKickUptime = nowUptime
                        if self.tryActivatePlaybackAudioSession() {
                            let rate = Self.effectivePlaybackRate(self.playbackRate)
                            observedPlayer.defaultRate = rate
                            observedPlayer.playImmediately(atRate: rate)
                        }
                    } else if self.hasObservedPlaybackAdvance,
                              self.isPlaying,
                              !self.isAudioInterrupted,
                              !self.isScrubbing,
                              !atEOF,
                              self.isAppActive,
                              !self.isInBackground,
                              Date() >= self.suppressExternalVideoPauseUntil,
                              self.currentItem?.isVideo == true,
                              observedPlayer.currentItem?.status == .readyToPlay,
                              observedPlayer.currentItem?.isPlaybackBufferEmpty == false {
                        // Debounce 150ms before treating an AVPlayerViewController `.paused` as an intentional user pause
                        // so racing screen locks, Siri `.began`, sheet dismissal, or EOF never falsely set `userDidPause = true`.
                        self.externalVideoPauseDebounceTask?.cancel()
                        let gen = self.playbackIntentGeneration
                        self.externalVideoPauseDebounceTask = Task { @MainActor [weak self, weak observedPlayer] in
                            try? await Task.sleep(nanoseconds: 150_000_000)
                            guard !Task.isCancelled,
                                  let self,
                                  let observedPlayer,
                                  self.player === observedPlayer,
                                  self.playbackIntentGeneration == gen,
                                  self.isPlaying,
                                  !self.isAudioInterrupted,
                                  !self.isScrubbing,
                                  self.isAppActive,
                                  !self.isInBackground,
                                  Date() >= self.suppressExternalVideoPauseUntil,
                                  observedPlayer.timeControlStatus == .paused,
                                  !(self.duration > 1 && self.livePlaybackTimeNow() >= self.duration - 0.35) else {
                                return
                            }
                            self.isPlaying = false
                            self.userDidPause = true
                            self.pausedByOutputDisconnect = false
                            self.pauseWrappedSession()
                            if let item = self.currentItem {
                                self.updateNowPlayingInfo(for: item)
                            }
                        }
                    } else if self.isPlaying,
                              !self.userDidPause,
                              !self.isAudioInterrupted,
                              !self.isScrubbing,
                              !atEOF,
                              self.interruptionResumeTask == nil,
                              !AVAudioSession.sharedInstance().isOtherAudioPlaying,
                              !(self.currentItem?.isVideo == true && self.isAppActive && !self.isInBackground && observedPlayer.rate == 0) {
                        // Debounce ~180ms before auto-recovering an unexpected `.paused` state so racing
                        // interruptions (`.began`), other-app audio takeovers, or user pauses cancel cleanly.
                        self.audioPlayerPausedDebounceTask?.cancel()
                        let gen = self.playbackIntentGeneration
                        self.audioPlayerPausedDebounceTask = Task { @MainActor [weak self, weak observedPlayer] in
                            try? await Task.sleep(nanoseconds: 180_000_000)
                            guard !Task.isCancelled,
                                  let self,
                                  let observedPlayer,
                                  self.player === observedPlayer,
                                  self.playbackIntentGeneration == gen,
                                  self.isPlaying,
                                  !self.userDidPause,
                                  !self.isAudioInterrupted,
                                  !self.isScrubbing,
                                  self.interruptionResumeTask == nil,
                                  !AVAudioSession.sharedInstance().isOtherAudioPlaying,
                                  observedPlayer.timeControlStatus == .paused,
                                  !(self.currentItem?.isVideo == true && self.isAppActive && !self.isInBackground && observedPlayer.rate == 0),
                                  !(self.duration > 1 && self.livePlaybackTimeNow() >= self.duration - 0.35) else {
                                return
                            }
                            let nowUptime = ProcessInfo.processInfo.systemUptime
                            if nowUptime - self.lastAudioPlayerPausedKickUptime >= 0.40 {
                                self.lastAudioPlayerPausedKickUptime = nowUptime
                                self.resumeAfterInterruptionWithRetries()
                            }
                        }
                    }
                @unknown default:
                    break
                }
            }
        }
    }

    /// Reads the active backend's live playback position directly (even while backgrounded/locked when
    /// UI timers are throttled) so interruption recovery can verify that audio is genuinely advancing.
    private func livePlaybackTimeNow() -> Double {
        if isUsingFFmpegBackend, let t = ffmpegPlayer?.currentPlaybackTime, t.isFinite, t >= 0 {
            return t
        }
        if isUsingEqualizerBackend {
            return equalizerPlayer.liveCurrentTime()
        }
        if let player {
            let t = CMTimeGetSeconds(player.currentTime())
            if t.isFinite, t >= 0 {
                return t
            }
        }
        return currentTime
    }

    nonisolated static func needsFrozenPlaybackRecovery(
        beforeTime: Double,
        afterTime: Double,
        userDidPause: Bool,
        isAudioInterrupted: Bool
    ) -> Bool {
        guard !userDidPause, !isAudioInterrupted else { return false }
        guard beforeTime.isFinite, afterTime.isFinite else { return true }
        return abs(afterTime - beforeTime) <= 0.15
    }

    @discardableResult
    private func performSingleResumeAttempt(
        triggerRecoveryIfInactive: Bool,
        fromInterruption: Bool = false,
        allowRemoteRecovery: Bool = false
    ) -> Bool {
        guard let currentItem else { return false }
        // If Lookup / Artist Profile is actively resolving a pending remote track, don't spawn a duplicate PlaySongIntent.
        if currentItem.relativePath.contains("/pending/") {
            userDidPause = false
            return false
        }
        let sessionActive = tryActivatePlaybackAudioSession()

        if isUsingFFmpegBackend, let ks = ffmpegPlayer {
            ks.playbackRate = playbackRate
            ks.play()
            let started = sessionActive && ks.isPlaying
            isPlaying = started
            updateNowPlayingInfo(for: currentItem)
            if started && hasObservedPlaybackAdvance {
                syncWrappedSessionStart(for: currentItem)
            }
            if !started && triggerRecoveryIfInactive {
                resumeAfterInterruptionWithRetries()
            }
            return started
        }

        if isUsingEqualizerBackend {
            equalizerPlayer.resume(forceReschedule: fromInterruption)
            let engineActive = equalizerPlayer.isEngineActive
            isPlaying = engineActive
            updateNowPlayingInfo(for: currentItem)
            if engineActive {
                syncWrappedSessionStart(for: currentItem)
            } else if triggerRecoveryIfInactive {
                resumeAfterInterruptionWithRetries()
            }
            return sessionActive && engineActive
        }

        if !isUsingFFmpegBackend && !isUsingEqualizerBackend {
            let isRemote = isActivePlayerRemote || currentItem.relativePath.hasPrefix("__remote__/")
            if isRemote {
                if Thread.isMainThread {
                    MainActor.assumeIsolated { LocalMediaCacheProxy.shared.start() }
                } else {
                    Task { @MainActor in LocalMediaCacheProxy.shared.start() }
                }
                // If the local proxy listener died while paused and rebound onto a different port,
                // hot-swap the AVPlayerItem onto the active port (or onto the adopted local file!) at `currentTime`.
                if let boundPort = remoteStreamProxiedPort,
                   let livePort = LocalMediaCacheProxy.currentPort,
                   boundPort != livePort {
                    let resumeAt = livePlaybackTimeNow()
                    if !currentItem.relativePath.hasPrefix("__remote__/"),
                       FileManager.default.fileExists(atPath: currentItem.fileURL.path) {
                        return reloadLocalTrackPreservingContext(currentItem, at: resumeAt)
                    } else if triggerRecoveryIfInactive || allowRemoteRecovery {
                        recoverFailedRemoteTrackPlayback(for: currentItem, seekTo: resumeAt)
                        return false
                    }
                }
            }
            let itemStatus = player?.currentItem?.status
            let unknownTooLong = (itemStatus == .unknown)
                && remoteLoadWatchdogTask == nil
                && Date().timeIntervalSince(lastPlaybackStartAt) > 4.0
            let remoteIsDead = isRemote
                && (player == nil
                    || player?.currentItem == nil
                    || itemStatus == .failed
                    || (currentTime <= 0.15 && unknownTooLong))
            if remoteIsDead {
                if !currentItem.relativePath.hasPrefix("__remote__/"),
                   FileManager.default.fileExists(atPath: currentItem.fileURL.path) {
                    return reloadLocalTrackPreservingContext(currentItem, at: livePlaybackTimeNow())
                }
                if triggerRecoveryIfInactive || allowRemoteRecovery {
                    recoverFailedRemoteTrackPlayback(for: currentItem, seekTo: livePlaybackTimeNow())
                }
                return false
            }
        }

        if player == nil && !currentItem.relativePath.hasPrefix("__remote__/") {
            // Cold-launch restored session: start the local track and jump straight to the saved timestamp.
            return reloadLocalTrackPreservingContext(currentItem, at: currentTime)
        }

        guard let player else { return false }
        let beforeTime = livePlaybackTimeNow()
        let rate = Self.effectivePlaybackRate(playbackRate)
        player.defaultRate = rate
        player.playImmediately(atRate: rate)
        // Treat `.waitingToPlayAtSpecifiedRate` with an active audio session and non-failed item as in-progress
        // so buffering remote streams aren't prematurely torn down into `recoverFailedRemoteTrackPlayback`.
        let itemNotFailed = player.currentItem?.status != .failed
        let statusInProgress = player.timeControlStatus == .playing
            || (player.timeControlStatus == .waitingToPlayAtSpecifiedRate && itemNotFailed)
        let running = fromInterruption
            ? (sessionActive && statusInProgress)
            : (sessionActive && player.timeControlStatus != .paused)
        isPlaying = sessionActive && (player.timeControlStatus != .paused)
        updateNowPlayingInfo(for: currentItem)
        if sessionActive && player.timeControlStatus == .playing {
            syncWrappedSessionStart(for: currentItem)
        }
        // If user explicitly tapped Play on a remote track whose HTTP socket quietly died while paused,
        // verify 1.6s later that playback actually advanced — otherwise hot-swap to local copy or re-resolve.
        if triggerRecoveryIfInactive && (isActivePlayerRemote || currentItem.relativePath.hasPrefix("__remote__/")) {
            let capturedPath = currentItem.relativePath
            let capturedItem = currentItem
            let gen = playbackIntentGeneration
            remoteResumeVerifyTask?.cancel()
            remoteResumeVerifyTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_600_000_000)
                guard !Task.isCancelled,
                      let self,
                      self.playbackIntentGeneration == gen,
                      !self.userDidPause,
                      !self.isAudioInterrupted,
                      self.currentItem?.relativePath == capturedPath else { return }
                let moved = abs(self.livePlaybackTimeNow() - beforeTime) > 0.12
                let actuallyPlaying = self.player?.timeControlStatus == .playing
                if !moved && !actuallyPlaying {
                    if !capturedItem.relativePath.hasPrefix("__remote__/"),
                       FileManager.default.fileExists(atPath: capturedItem.fileURL.path) {
                        _ = self.reloadLocalTrackPreservingContext(capturedItem, at: beforeTime)
                    } else {
                        self.recoverFailedRemoteTrackPlayback(for: capturedItem, seekTo: beforeTime)
                    }
                }
                self.remoteResumeVerifyTask = nil
            }
        }
        if !running && triggerRecoveryIfInactive {
            resumeAfterInterruptionWithRetries()
        }
        return running
    }

    private func recoverFailedRemoteTrackPlayback(for item: MediaItem, seekTo: Double? = nil) {
        guard !userDidPause, !isAudioInterrupted, remoteRetryTask == nil else { return }
        let resumeAt = clampedResumeTime(seekTo ?? livePlaybackTimeNow(), for: item)
        // If the track already finished caching locally via adoptSavedCopy, play the local file directly!
        if !item.relativePath.hasPrefix("__remote__/"),
           FileManager.default.fileExists(atPath: item.fileURL.path) {
            _ = reloadLocalTrackPreservingContext(item, at: resumeAt)
            return
        }
        let vid = remoteTrackSourceVideoID ?? customMetadataByPath[item.relativePath]?.sourceVideoID
        // Prefer the existing remoteFallbackRetryHandler so Discover/Group/Jam queue flags & onTerminalFailure stay intact!
        if remoteFallbackRetryHandler != nil {
            let token = remoteAttemptToken
            remoteRetryTask = Task { @MainActor [weak self] in
                defer {
                    if self?.remoteAttemptToken == token {
                        self?.remoteRetryTask = nil
                    }
                }
                guard let self else { return }
                if let vid, !vid.isEmpty {
                    await YouTubeStreamResolver.invalidateCachedStreams(for: vid)
                }
                guard !Task.isCancelled, self.remoteAttemptToken == token else { return }
                self.remoteRetryTask = nil
                self.handleRemotePlaybackFailure(
                    forToken: token,
                    errorDescription: "Stream connection lost",
                    resumeAt: resumeAt,
                    skipStaleFallbackCandidates: true
                )
            }
            return
        }
        let title = item.displayTitle
        let artist = item.artist ?? ""
        let artworkURL = vid.flatMap { URL(string: "https://i.ytimg.com/vi/\($0)/hqdefault.jpg") }
        let dur = item.durationSeconds ?? (duration > 0 ? duration : nil)
        let gen = playbackIntentGeneration
        let wasDiscover = DiscoverQueueService.isPlayingFromDiscoverQueueSync
        let recoveryToken = remoteAttemptToken
        remoteRetryTask = Task { @MainActor [weak self] in
            defer {
                if self?.remoteAttemptToken == recoveryToken {
                    self?.remoteRetryTask = nil
                }
            }
            guard let self, !self.userDidPause, !self.isAudioInterrupted, self.playbackIntentGeneration == gen else { return }
            if let vid, !vid.isEmpty, let watchURL = URL(string: "https://www.youtube.com/watch?v=\(vid)") {
                await YouTubeStreamResolver.invalidateCachedStreams(for: vid)
                if let resolved = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                    for: watchURL,
                    videoID: vid,
                    titleHint: title,
                    authorHint: artist,
                    durationHint: dur,
                    bypassCache: true,
                    interactiveFast: true,
                    preferAudio: !item.isVideo,
                    preferAlternateClients: true
                ) {
                    guard !self.userDidPause, !self.isAudioInterrupted, self.playbackIntentGeneration == gen else { return }
                    let ordered = DiscoverQueueService.prioritizedPlayableStreams(from: resolved.streams, preferVideo: item.isVideo)
                    if let primary = ordered.first {
                        let fallbacks = ordered.dropFirst().map {
                            RemoteStreamCandidate(
                                url: $0.url,
                                headers: $0.customHeaders,
                                isVideo: DiscoverQueueService.candidateIsVideo($0, preferVideo: item.isVideo)
                            )
                        }
                        self.playRemoteStream(
                            url: primary.url,
                            title: title,
                            artist: artist.isEmpty ? nil : artist,
                            headers: primary.customHeaders,
                            isVideo: DiscoverQueueService.candidateIsVideo(primary, preferVideo: item.isVideo),
                            keepExternalQueue: true,
                            sourceVideoID: vid,
                            artworkURL: artworkURL,
                            durationSeconds: dur,
                            fromDiscoverQueue: wasDiscover,
                            fallbackCandidates: fallbacks,
                            initialSeekTime: resumeAt,
                            keepIntentGeneration: true
                        )
                        return
                    }
                }
            }
            guard !self.userDidPause, !self.isAudioInterrupted, self.playbackIntentGeneration == gen else { return }
            let query = artist.isEmpty ? title : "\(title) by \(artist)"
            _ = await PlaySongIntent.execute(query: query)
        }
    }

    private func resumeAfterInterruptionWithRetries() {
        guard let item = currentItem, !userDidPause, !isAudioInterrupted else { return }
        // While SiriPlaybackStarter.keepTrying is actively managing the Siri handoff (including `.mixWithOthers`
        // fallback), avoid launching a competing `interruptionResumeTask` that blocks `retrySiriStart(mayMix:)`.
        if Thread.isMainThread, MainActor.assumeIsolated({ SiriPlaybackStarter.shared.isWatching }) {
            return
        }
        shouldResumeAfterInterruption = true
        if Thread.isMainThread {
            MainActor.assumeIsolated { beginLockScreenTransitionTask() }
        } else {
            Task { @MainActor [weak self] in self?.beginLockScreenTransitionTask() }
        }
        interruptionResumeTask?.cancel()
        let targetPath = item.relativePath
        let initialSnapshot = livePlaybackTimeNow()
        let immediateStarted = performSingleResumeAttempt(triggerRecoveryIfInactive: false, fromInterruption: true)

        interruptionResumeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if SiriPlaybackStarter.shared.isWatching {
                self.interruptionResumeTask = nil
                return
            }
            var started = immediateStarted
            if !started {
                let backoffNs: [UInt64] = [
                    250_000_000,
                    350_000_000,
                    500_000_000,
                    700_000_000,
                    900_000_000,
                    1_000_000_000,
                    1_000_000_000,
                    1_000_000_000
                ]
                for waitNs in backoffNs {
                    try? await Task.sleep(nanoseconds: waitNs)
                    guard !Task.isCancelled,
                          !self.userDidPause,
                          !self.isAudioInterrupted,
                          self.shouldResumeAfterInterruption,
                          self.currentItem?.relativePath == targetPath else {
                        return
                    }
                    if SiriPlaybackStarter.shared.isWatching {
                        self.interruptionResumeTask = nil
                        return
                    }
                    if self.performSingleResumeAttempt(triggerRecoveryIfInactive: false, fromInterruption: true) {
                        started = true
                        break
                    }
                }
            }

            guard !Task.isCancelled,
                  !self.userDidPause,
                  !self.isAudioInterrupted,
                  self.currentItem?.relativePath == targetPath else {
                return
            }
            if SiriPlaybackStarter.shared.isWatching {
                self.interruptionResumeTask = nil
                return
            }

            // Even when the engine/player reports `isPlaying == true` right after Siri ends (especially over
            // Bluetooth HFP -> A2DP route transitions), verify 1.1s later that the real playback clock actually
            // advanced. If the clock is frozen (pause icon showing with flat waveform dots), force-recover it!
            let checkBaseline = started ? self.livePlaybackTimeNow() : initialSnapshot
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            guard !Task.isCancelled,
                  !self.userDidPause,
                  !self.isAudioInterrupted,
                  let activeItem = self.currentItem,
                  activeItem.relativePath == targetPath else {
                return
            }
            if SiriPlaybackStarter.shared.isWatching {
                self.interruptionResumeTask = nil
                return
            }

            let afterFirstCheck = self.livePlaybackTimeNow()
            if Self.needsFrozenPlaybackRecovery(
                beforeTime: checkBaseline,
                afterTime: afterFirstCheck,
                userDidPause: self.userDidPause,
                isAudioInterrupted: self.isAudioInterrupted
            ) {
                DebugLogBuffer.shared.append("MJRM playback clock frozen at \(String(format: "%.1f", afterFirstCheck))s after interruption; forcing recovery")
                _ = self.tryActivatePlaybackAudioSession()
                let resumeAt = self.clampedResumeTime(max(checkBaseline, afterFirstCheck), for: activeItem)

                if self.isUsingEqualizerBackend {
                    _ = self.equalizerPlayer.forceRecoverPlayback(at: resumeAt)
                    self.isPlaying = self.equalizerPlayer.isEngineActive
                    self.updateNowPlayingInfo(for: activeItem)
                } else if self.isUsingFFmpegBackend, let ks = self.ffmpegPlayer {
                    ks.pause()
                    ks.playbackRate = self.playbackRate
                    ks.play()
                    self.isPlaying = ks.isPlaying
                    self.updateNowPlayingInfo(for: activeItem)
                } else if self.isActivePlayerRemote || activeItem.relativePath.hasPrefix("__remote__/") {
                    self.shouldResumeAfterInterruption = false
                    self.isRecoveringFromConfigChange = false
                    self.interruptionResumeTask = nil
                    let isActivelyBuffering = self.player?.timeControlStatus == .waitingToPlayAtSpecifiedRate
                        && self.player?.currentItem?.status != .failed
                        && self.remoteLoadWatchdogTask != nil
                    if !isActivelyBuffering {
                        self.recoverFailedRemoteTrackPlayback(for: activeItem, seekTo: resumeAt)
                    }
                    return
                } else if let player = self.player {
                    let rate = Self.effectivePlaybackRate(self.playbackRate)
                    player.defaultRate = rate
                    player.playImmediately(atRate: rate)
                    self.isPlaying = (player.timeControlStatus != .paused)
                    self.updateNowPlayingInfo(for: activeItem)
                }

                // Final confirmation 1.0s later: if AVPlayer/FFmpeg/EQ STILL hasn't moved, reload the local track
                // cleanly from disk preserving context and jump right back to the exact timestamp where Siri paused it.
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled,
                      !self.userDidPause,
                      !self.isAudioInterrupted,
                      let reloadItem = self.currentItem,
                      reloadItem.relativePath == targetPath else {
                    return
                }
                let afterSecondCheck = self.livePlaybackTimeNow()
                if Self.needsFrozenPlaybackRecovery(
                    beforeTime: resumeAt,
                    afterTime: afterSecondCheck,
                    userDidPause: self.userDidPause,
                    isAudioInterrupted: self.isAudioInterrupted
                ) {
                    self.interruptionResumeTask = nil
                    self.shouldResumeAfterInterruption = false
                    self.isRecoveringFromConfigChange = false
                    if !reloadItem.relativePath.hasPrefix("__remote__/") {
                        DebugLogBuffer.shared.append("MJRM reloading local track at \(String(format: "%.1f", resumeAt))s after stalled interruption resume")
                        _ = self.tryActivatePlaybackAudioSession()
                        _ = self.reloadLocalTrackPreservingContext(reloadItem, at: resumeAt)
                    } else {
                        self.recoverFailedRemoteTrackPlayback(for: reloadItem, seekTo: resumeAt)
                    }
                    return
                } else {
                    self.currentTime = afterSecondCheck
                    self.isPlaying = true
                    self.updateNowPlayingInfo(for: reloadItem)
                }
            } else {
                self.currentTime = afterFirstCheck
                self.isPlaying = true
                self.updateNowPlayingInfo(for: activeItem)
                DebugLogBuffer.shared.append("MJRM resumed cleanly after audio interruption (advancing past \(String(format: "%.1f", afterFirstCheck))s)")
            }

            self.interruptionResumeTask = nil
            self.isRecoveringFromConfigChange = false
            // Keep UI honest if iOS ultimately refused audio playback after all recovery passes.
            if self.playerIsRunning != true {
                self.isPlaying = false
                if let current = self.currentItem {
                    self.updateNowPlayingInfo(for: current)
                }
            }
            self.shouldResumeAfterInterruption = false
        }
    }

    func pause() {
        playbackIntentGeneration &+= 1
        pausePlayback(clearInterruptionIntent: true)
    }

    private func pausePlayback(clearInterruptionIntent: Bool) {
        audioPlayerPausedDebounceTask?.cancel()
        audioPlayerPausedDebounceTask = nil
        if clearInterruptionIntent {
            stopTransitionSilenceBridge()
            queuedRemoteResolveTask?.cancel()
            queuedRemoteResolveTask = nil
            userDidPause = true
            restoredPausedOnLaunch = false
            pausedByOutputDisconnect = false
            isRecoveringFromConfigChange = false
            startupAutoPlayTask?.cancel()
            startupAutoPlayTask = nil
            lockScreenGuardTask?.cancel()
            lockScreenGuardTask = nil
            remoteResumeVerifyTask?.cancel()
            remoteResumeVerifyTask = nil
            remoteRetryTask?.cancel()
            remoteRetryTask = nil
            siriMixUpgradeTask?.cancel()
            siriMixUpgradeTask = nil
            isMixingForSiriFallback = false
            playbackStallRecoveryTask?.cancel()
            playbackStallRecoveryTask = nil
            routeChangeVerifyTask?.cancel()
            routeChangeVerifyTask = nil
            externalVideoPauseDebounceTask?.cancel()
            externalVideoPauseDebounceTask = nil
            shouldResumeAfterInterruption = false
            interruptionResumeTask?.cancel()
            interruptionResumeTask = nil
            pendingAutoDiscoverTask?.cancel()
            pendingAutoDiscoverTask = nil
            activeAutoDiscoverTaskID = nil
            isExecutingAutoDiscoverTask = false
            bluetoothTakeoverTask?.cancel()
            bluetoothTakeoverTask = nil
        }
        pauseWrappedSession()
        if isUsingFFmpegBackend, let ks = ffmpegPlayer {
            ks.pause()
            let t = ks.currentPlaybackTime
            if t.isFinite && t >= 0 {
                currentTime = t
            }
            isPlaying = false
            if let currentItem {
                updateNowPlayingInfo(for: currentItem)
            }
            if clearInterruptionIntent {
                Task { @MainActor in BackgroundWorkCoordinator.shared.refreshBackgroundState() }
            }
            return
        }

        if isUsingEqualizerBackend {
            equalizerPlayer.pause()
            currentTime = equalizerPlayer.currentTime
            isPlaying = false
            if let currentItem {
                updateNowPlayingInfo(for: currentItem)
            }
            if clearInterruptionIntent {
                Task { @MainActor in BackgroundWorkCoordinator.shared.refreshBackgroundState() }
            }
            return
        }

        currentTime = livePlaybackTimeNow()
        player?.pause()
        isPlaying = false
        if let currentItem {
            updateNowPlayingInfo(for: currentItem)
        }
        if clearInterruptionIntent {
            Task { @MainActor in BackgroundWorkCoordinator.shared.refreshBackgroundState() }
        }
    }

    /// Clears a transient `/pending/` loading placeholder without setting `userDidPause = true`
    /// or tearing down Discover Queue / external queue handlers.
    func clearPendingRemotePlaceholder() {
        guard currentItem?.relativePath.contains("/pending/") == true else { return }
        let preserveNowPlayingForDiscover = pendingAutoDiscoverTask != nil
            || DiscoverQueueService.isPlayingFromDiscoverQueueSync
            || shouldAutoContinueWithDiscover
        stopCurrentEngines(preserveAutoDiscoverTask: true)
        clearRemoteFallbackChain()
        remoteStreamSourceURL = nil
        remoteStreamProxiedPort = nil
        currentItem = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        if !preserveNowPlayingForDiscover {
            stopTransitionSilenceBridge()
            NowPlayingManager.clear()
        }
        Task { @MainActor in BackgroundWorkCoordinator.shared.refreshBackgroundState() }
    }

    func stop() {
        playbackIntentGeneration &+= 1
        userDidPause = true
        restoredPausedOnLaunch = false
        stopTransitionSilenceBridge()
        pausedByOutputDisconnect = false
        isRecoveringFromConfigChange = false
        startupAutoPlayTask?.cancel()
        startupAutoPlayTask = nil
        isAudioInterrupted = false
        shouldResumeAfterInterruption = false
        interruptionResumeTask?.cancel()
        interruptionResumeTask = nil
        audioPlayerPausedDebounceTask?.cancel()
        audioPlayerPausedDebounceTask = nil
        pendingAutoDiscoverTask?.cancel()
        pendingAutoDiscoverTask = nil
        activeAutoDiscoverTaskID = nil
        isExecutingAutoDiscoverTask = false
        queuedRemoteResolveTask?.cancel()
        queuedRemoteResolveTask = nil
        isExecutingQueuedRemoteResolveTask = false
        consecutiveQueuedRemoteFailures = 0
        consecutiveQuickLocalFailures = 0
        didTriggerNearEndPrewarmForItemID = nil
        bluetoothTakeoverTask?.cancel()
        bluetoothTakeoverTask = nil
        endWrappedSession(didFinishTrack: false)
        stopCurrentEngines()
        clearRemoteFallbackChain()
        crossfadeTriggeredForCurrentTrack = false
        remoteStreamSourceURL = nil
        remoteStreamProxiedPort = nil
        activePlaylistID = nil
        activeOfflineScope = nil
        resumePlaylistTrackPath = nil
        externalQueueNextHandler = nil
        externalQueuePreviousHandler = nil
        _ = DiscoverQueueService.exitDiscoverModeSync()
        Task { @MainActor in
            if DiscoverQueueService.shared.isPlayingFromDiscoverQueue {
                DiscoverQueueService.shared.switchToPersonalQueue(playNextNow: false, restorePlaylistID: false)
            }
        }
        currentItem = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        NowPlayingManager.clear()
        Task { @MainActor in BackgroundWorkCoordinator.shared.refreshBackgroundState() }
    }

    func beginScrubbing() {
        isScrubbing = true
        pauseWrappedSession()
    }

    func cancelScrubbing() {
        isScrubbing = false
        if !isPlayingJam, let item = currentItem, isConfirmedPlayingForWrapped() {
            ListeningWrappedService.shared.noteSeekOrRateChange(
                mediaTime: wrappedMediaTimeNow(),
                playbackRate: effectiveWrappedPlaybackRate
            )
            syncWrappedSessionStart(for: item)
        }
    }

    func endScrubbing(at seconds: Double) {
        isScrubbing = false
        let clamped: Double
        if duration.isFinite && duration > 0 {
            clamped = min(max(0, seconds), max(0, duration - 0.5))
        } else {
            clamped = max(0, seconds)
        }
        seek(to: clamped)
    }

    /// The moment of the song people hear from this phone right now. Nil while nothing comes out yet.
    func audibleTime() -> Double? {
        guard isPlaying, !userDidPause, seekStartedAt == nil else { return nil }
        if isUsingEqualizerBackend { return equalizerPlayer.audibleTime() }
        if isUsingFFmpegBackend {
            guard let ks = ffmpegPlayer, ks.isPlaying, ks.currentPlaybackTime > 0 else { return nil }
            return ks.currentPlaybackTime
        }
        // AVPlayer's clock already allows for the delay of headphones and speakers.
        guard let player, player.timeControlStatus == .playing else { return nil }
        let time = player.currentTime().seconds
        return time.isFinite && time > 0 ? time : nil
    }

    /// High-resolution live playback clock for synced lyrics (avoids waiting on 0.25s UI ticks).
    func liveLyricsTime() -> Double {
        guard isPlaying else { return currentTime }
        if isUsingEqualizerBackend {
            if let t = equalizerPlayer.audibleTime(), t.isFinite {
                return max(0, t)
            }
            return currentTime
        }
        if isUsingFFmpegBackend {
            if let ks = ffmpegPlayer, ks.currentPlaybackTime.isFinite, ks.currentPlaybackTime >= 0 {
                return ks.currentPlaybackTime
            }
            return currentTime
        }
        if let player {
            let t = player.currentTime().seconds
            if t.isFinite, t >= 0 {
                return t
            }
        }
        return currentTime
    }

    /// Plays a touch faster or slower without changing the speed the user picked. Every new song starts at 1.
    func setPace(_ pace: Double) {
        let pace = Float(pace)
        if isUsingEqualizerBackend { return equalizerPlayer.setPace(pace) }
        guard isPlaying else { return }
        let rate = Self.effectivePlaybackRate(playbackRate) * pace
        if isUsingFFmpegBackend {
            if let ks = ffmpegPlayer, abs(ks.playbackRate - rate) > 0.002 { ks.playbackRate = rate }
        } else if let player, player.timeControlStatus == .playing, abs(player.rate - rate) > 0.002 {
            player.rate = rate
        }
    }

    /// `exact` lands on the very moment asked for, even in a stream.
    func seek(to seconds: Double, resumeAfterSeek: Bool = false, exact: Bool = false) {
        crossfadeTriggeredForCurrentTrack = false
        let upperBound = max(duration, 0)
        let clamped = min(max(seconds, 0), upperBound > 0 ? upperBound : max(seconds, 0))
        if !isPlayingJam {
            ListeningWrappedService.shared.noteSeekOrRateChange(
                mediaTime: clamped,
                playbackRate: effectiveWrappedPlaybackRate
            )
        }
        lastCleanProgressAdvanceAnchor = clamped
        lastPrematureEOFResetAnchor = clamped
        if upperBound <= 0 || clamped < upperBound - 0.5 {
            lastEndedItemID = nil
        }
        seekSettlingTarget = clamped
        seekSettlingUntil = Date().addingTimeInterval(0.75)

        // Skipping again and again while a streamed song loads on data used to stack the seeks up and freeze the
        // song. While one seek is loading, the slider and lyrics move to the newest spot right away and only that
        // spot is loaded next.
        if !resumeAfterSeek && Self.seekShouldWait(loadingSince: seekStartedAt, now: Date()) {
            queuedSeekTarget = clamped
            currentTime = clamped
            seekSettlingUntil = Date().addingTimeInterval(Self.seekLoadLimit)
            return
        }
        queuedSeekTarget = nil
        seekGeneration &+= 1
        let activeSeekGen = seekGeneration
        seekStartedAt = Date()

        if isUsingFFmpegBackend, let ks = ffmpegPlayer {
            let shouldBePlaying = (isPlaying || resumeAfterSeek) && !userDidPause && !isAudioInterrupted
            currentTime = clamped
            // If KSPlayer hasn't become ready yet, stash pendingInitialSeekTime so handleFFmpegReady applies it cleanly.
            if ks.duration <= 0 && !hasObservedPlaybackAdvance {
                pendingInitialSeekTime = clamped
                seekStartedAt = nil
                return
            }
            ks.seek(time: clamped) { [weak self, weak ks] _ in
                DispatchQueue.main.async {
                    guard let self, let ks,
                          self.isUsingFFmpegBackend,
                          self.ffmpegPlayer === ks,
                          self.seekGeneration == activeSeekGen else { return }
                    if shouldBePlaying && !self.userDidPause && !self.isAudioInterrupted {
                        _ = self.tryActivatePlaybackAudioSession()
                        ks.playbackRate = Self.effectivePlaybackRate(self.playbackRate)
                        ks.play()
                        self.isPlaying = ks.isPlaying
                        if !ks.isPlaying && resumeAfterSeek, let item = self.currentItem, !item.relativePath.hasPrefix("__remote__/") {
                            // EOF'd FFmpeg demuxer occasionally ignores seek(0)+play; reload cleanly.
                            _ = self.reloadLocalTrackPreservingContext(item, at: clamped)
                            self.finishSeek()
                            return
                        }
                    }
                    let actual = ks.currentPlaybackTime
                    if !actual.isFinite || abs(actual - clamped) <= 0.15 {
                        self.seekSettlingUntil = .distantPast
                    } else {
                        self.seekSettlingUntil = Date().addingTimeInterval(0.20)
                    }
                    if let currentItem = self.currentItem {
                        self.updateNowPlayingInfo(for: currentItem)
                        if !self.isPlayingJam {
                            ListeningWrappedService.shared.noteSeekOrRateChange(
                                mediaTime: self.wrappedMediaTimeNow(),
                                playbackRate: self.effectiveWrappedPlaybackRate
                            )
                            if !self.hasActiveWrappedSession && self.isConfirmedPlayingForWrapped() {
                                self.syncWrappedSessionStart(for: currentItem)
                            }
                        }
                    }
                    self.finishSeek()
                }
            }
            return
        }

        if isUsingEqualizerBackend {
            seekSettlingUntil = .distantPast
            seekStartedAt = nil
            let isAtEOF = duration > 0 && clamped >= duration - 0.05
            let wantPlay = (isPlaying || resumeAfterSeek) && !userDidPause && !isAudioInterrupted && !isAtEOF
            if wantPlay {
                _ = tryActivatePlaybackAudioSession()
            }
            equalizerPlayer.seek(to: clamped)
            if wantPlay && !equalizerPlayer.isEngineActive {
                equalizerPlayer.resume(forceReschedule: true)
            }
            currentTime = equalizerPlayer.currentTime
            if wantPlay {
                isPlaying = equalizerPlayer.isEngineActive
                if !equalizerPlayer.isEngineActive {
                    resumeAfterInterruptionWithRetries()
                }
            }
            if let currentItem {
                updateNowPlayingInfo(for: currentItem)
                if !isPlayingJam {
                    ListeningWrappedService.shared.noteSeekOrRateChange(
                        mediaTime: wrappedMediaTimeNow(),
                        playbackRate: effectiveWrappedPlaybackRate
                    )
                    if !hasActiveWrappedSession && isConfirmedPlayingForWrapped() {
                        syncWrappedSessionStart(for: currentItem)
                    }
                }
            }
            return
        }

        guard let player else {
            seekStartedAt = nil
            return
        }
        // If AVPlayerItem hasn't loaded metadata yet, defer the seek cleanly until `.readyToPlay`.
        if player.currentItem?.status == .unknown && clamped > 0.1 {
            pendingInitialSeekTime = clamped
            currentTime = clamped
            seekStartedAt = nil
            return
        }
        let shouldBePlaying = (isPlaying || resumeAfterSeek) && !userDidPause && !isAudioInterrupted
        currentTime = clamped
        let cmTime = CMTime(seconds: clamped, preferredTimescale: 600)
        // A streamed song lands on the nearest spot it can play right away (within half a second) instead of
        // waiting to download the exact frame.
        let isStream = isActivePlayerRemote || (currentItem?.relativePath.hasPrefix("__remote__/") == true)
        let tolerance = (isStream && clamped > 0.1 && !exact) ? CMTime(seconds: 0.5, preferredTimescale: 600) : .zero
        player.seek(to: cmTime, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self, weak player] finished in
            DispatchQueue.main.async {
                guard let self,
                      let player,
                      self.player === player,
                      self.seekGeneration == activeSeekGen else { return }
                self.seekSettlingUntil = .distantPast
                if shouldBePlaying && !self.userDidPause && !self.isAudioInterrupted {
                    if player.timeControlStatus == .paused {
                        if self.tryActivatePlaybackAudioSession() {
                            let rate = Self.effectivePlaybackRate(self.playbackRate)
                            player.defaultRate = rate
                            player.playImmediately(atRate: rate)
                        }
                    }
                    self.isPlaying = (player.timeControlStatus != .paused)
                }
                if let item = self.currentItem {
                    self.updateNowPlayingInfo(for: item)
                }
                if finished || self.queuedSeekTarget != nil {
                    self.finishSeek()
                } else {
                    self.seekStartedAt = nil
                }
                if !self.isPlayingJam, let item = self.currentItem {
                    ListeningWrappedService.shared.noteSeekOrRateChange(
                        mediaTime: self.wrappedMediaTimeNow(),
                        playbackRate: self.effectiveWrappedPlaybackRate
                    )
                    if !self.hasActiveWrappedSession && self.isConfirmedPlayingForWrapped() {
                        self.syncWrappedSessionStart(for: item)
                    }
                }
            }
        }
    }

    /// A seek still loading after this long no longer holds new ones back, so playback can never stay stuck.
    static let seekLoadLimit: TimeInterval = 3

    /// True while an earlier seek is still loading (and hasn't hit the time limit), so a new tap is queued.
    static func seekShouldWait(loadingSince: Date?, now: Date) -> Bool {
        guard let loadingSince else { return false }
        return now.timeIntervalSince(loadingSince) < seekLoadLimit
    }

    /// The seek finished: run the newest spot tapped meanwhile, if any.
    private func finishSeek() {
        seekStartedAt = nil
        if let next = queuedSeekTarget {
            queuedSeekTarget = nil
            seek(to: next)
        }
    }

    func skip(by delta: Double) {
        seek(to: currentTime + delta)
    }

    func setPlaybackRate(_ rate: Float) {
        let clamped = Self.effectivePlaybackRate(rate)
        if !isPlayingJam {
            ListeningWrappedService.shared.noteSeekOrRateChange(
                mediaTime: wrappedMediaTimeNow(),
                playbackRate: Double(clamped)
            )
        }
        playbackRate = clamped
        if isUsingFFmpegBackend {
            ffmpegPlayer?.playbackRate = clamped
        } else if isUsingEqualizerBackend {
            equalizerPlayer.setPlaybackRate(clamped)
        } else {
            player?.defaultRate = clamped
            if isPlaying {
                player?.rate = clamped
            }
        }
        if let currentItem {
            updateNowPlayingInfo(for: currentItem)
        }
    }

    func cycleRepeatMode() {
        repeatMode = repeatMode.next
        saveLibraryState()
        statusMessage = repeatMode.label
    }

    private func items(forOfflineScope scope: OfflinePlaybackScope) -> [MediaItem] {
        switch scope {
        case .allOfflineMedia:
            return items
        case .offlineSongs:
            return audioItems.isEmpty ? items : audioItems
        case .offlineVideos:
            return videoItems
        case .likedSongs:
            return favoriteItems
        case .lastPlayed:
            return recentItems
        case .customPaths(_, let paths):
            ensureItemsByPath()
            return paths.compactMap { itemsByPath[$0] }
        }
    }

    var activeQueue: [MediaItem] {
        if let activePlaylistID,
           let playlist = playlists.first(where: { $0.id == activePlaylistID }) {
            let playlistItems = items(in: playlist)
            if !playlistItems.isEmpty {
                return playlistItems
            }
        }
        if let activeOfflineScope {
            let scoped = items(forOfflineScope: activeOfflineScope)
            if !scoped.isEmpty {
                return scoped
            }
        }
        guard !shuffleAllSkippedCopies.isEmpty else { return items }
        ensureItemsByPath()
        let currentPath = currentItem?.relativePath
        return items.filter { item in
            guard item.relativePath != currentPath, let kept = shuffleAllSkippedCopies[item.relativePath] else { return true }
            return itemsByPath[kept] == nil
        }
    }

    var upNextItems: [MediaItem] {
        guard !upNextPaths.isEmpty else { return [] }
        ensureItemsByPath()
        return upNextPaths.compactMap { path in
            if let local = itemsByPath[path] { return local }
            if let remote = queuedRemoteTracksByPath[path] { return makeQueuedRemoteMediaItem(for: remote) }
            return nil
        }
    }

    var favoriteItems: [MediaItem] {
        items.filter { likedPaths.contains($0.relativePath) }
    }

    var videoItems: [MediaItem] {
        items.filter { $0.isVideo }
    }

    var audioItems: [MediaItem] {
        items.filter { !$0.isVideo }
    }

    var recentItems: [MediaItem] {
        guard !recentPaths.isEmpty else { return [] }
        ensureItemsByPath()
        return recentPaths.compactMap { itemsByPath[$0] }
    }

    var lastPlaylist: Playlist? {
        guard let lastPlaylistID else { return nil }
        return playlists.first(where: { $0.id == lastPlaylistID })
    }

    func isFavorite(_ item: MediaItem) -> Bool {
        if item.relativePath.hasPrefix(Self.queuedRemotePathPrefix) {
            guard let remote = queuedRemoteTracksByPath[item.relativePath] else { return false }
            return isStreamLiked(title: remote.title, artist: remote.artist, videoID: remote.videoID)
        }
        guard item.relativePath.hasPrefix("__remote__/") else { return likedPaths.contains(item.relativePath) }
        return likedStreams.contains { isLike($0, for: item) }
            || savedPath(ofStream: item).map(likedPaths.contains) == true
    }

    func toggleFavorite(_ item: MediaItem) {
        if item.relativePath.hasPrefix(Self.queuedRemotePathPrefix) {
            guard let remote = queuedRemoteTracksByPath[item.relativePath] else { return }
            toggleStreamLike(
                title: remote.title,
                artist: remote.artist,
                videoID: remote.videoID,
                durationSeconds: remote.durationSeconds,
                artworkURLString: remote.artworkURLString
            )
            return
        }
        AppHaptics.selection()
        let isStream = item.relativePath.hasPrefix("__remote__/")
        // A stream of a song that's already saved is liked as the saved song.
        let savedPath = isStream ? savedPath(ofStream: item) : item.relativePath
        if isFavorite(item) {
            if let savedPath { likedPaths.remove(savedPath) }
            if isStream { likedStreams.removeAll { isLike($0, for: item) } }
            statusMessage = "Removed from Favorites"
        } else {
            if let savedPath {
                likedPaths.insert(savedPath)
            } else {
                likedStreams.insert(streamLike(for: item), at: 0)
            }
            statusMessage = "Added to Favorites"
        }
        saveLibraryState()
        if currentItem?.relativePath == item.relativePath {
            updateNowPlayingInfo(for: item)
        }
    }

    func isStreamLiked(title: String, artist: String, videoID: String?) -> Bool {
        let cleanVID = videoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveVID = (cleanVID?.isEmpty == false) ? cleanVID : nil
        if let vid = effectiveVID {
            if !videoIDIndexValid { rebuildMediaLookupIndexes() }
            if let savedPath = videoIDToRelativePath[vid], likedPaths.contains(savedPath) {
                return true
            }
        }
        return likedStreams.contains {
            $0.isSameSong(videoID: effectiveVID, title: title, artist: artist, durationSeconds: nil)
        }
    }

    func addStreamLike(_ stream: LikedStream) {
        let cleanVID = stream.videoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveVID = (cleanVID?.isEmpty == false) ? cleanVID : nil
        if let vid = effectiveVID {
            if !videoIDIndexValid { rebuildMediaLookupIndexes() }
            if let savedPath = videoIDToRelativePath[vid] {
                likedPaths.insert(savedPath)
                likedStreams.removeAll {
                    $0.isSameSong(videoID: vid, title: stream.title, artist: stream.artist, durationSeconds: stream.durationSeconds)
                }
                saveLibraryState()
                if let currentItem { updateNowPlayingInfo(for: currentItem) }
                return
            }
        }
        if let existingIdx = likedStreams.firstIndex(where: {
            $0.isSameSong(videoID: effectiveVID, title: stream.title, artist: stream.artist, durationSeconds: stream.durationSeconds)
        }) {
            if (likedStreams[existingIdx].videoID?.isEmpty ?? true), let effectiveVID {
                likedStreams[existingIdx].videoID = effectiveVID
            }
            if (likedStreams[existingIdx].artworkURLString?.isEmpty ?? true),
               let art = stream.artworkURLString, !art.isEmpty {
                likedStreams[existingIdx].artworkURLString = art
            }
            if likedStreams[existingIdx].durationSeconds == nil, let dur = stream.durationSeconds {
                likedStreams[existingIdx].durationSeconds = dur
            }
        } else {
            var normalized = stream
            normalized.videoID = effectiveVID
            likedStreams.insert(normalized, at: 0)
        }
        saveLibraryState()
        if let currentItem { updateNowPlayingInfo(for: currentItem) }
    }

    func toggleStreamLike(
        title: String,
        artist: String,
        videoID: String?,
        durationSeconds: Double?,
        artworkURLString: String?
    ) {
        AppHaptics.selection()
        let cleanTitle = Self.stripYouTubeTagNoise(from: title).trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = cleanTitle.isEmpty ? title : cleanTitle
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVID = videoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveVID = (cleanVID?.isEmpty == false) ? cleanVID : nil
        var savedPath: String?
        if let vid = effectiveVID {
            if !videoIDIndexValid { rebuildMediaLookupIndexes() }
            savedPath = videoIDToRelativePath[vid]
        }
        let currentlyLiked = (savedPath.map(likedPaths.contains) == true)
            || likedStreams.contains {
                $0.isSameSong(videoID: effectiveVID, title: displayTitle, artist: cleanArtist, durationSeconds: durationSeconds)
            }
        if currentlyLiked {
            if let savedPath { likedPaths.remove(savedPath) }
            likedStreams.removeAll {
                $0.isSameSong(videoID: effectiveVID, title: displayTitle, artist: cleanArtist, durationSeconds: durationSeconds)
            }
            statusMessage = "Removed from Favorites"
            saveLibraryState()
            if let currentItem { updateNowPlayingInfo(for: currentItem) }
        } else {
            let trimmedArt = artworkURLString?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveArt = (trimmedArt?.isEmpty == false)
                ? trimmedArt
                : effectiveVID.map { "https://i.ytimg.com/vi/\($0)/hqdefault.jpg" }
            let stream = LikedStream(
                videoID: effectiveVID,
                title: displayTitle,
                artist: cleanArtist,
                durationSeconds: durationSeconds,
                artworkURLString: effectiveArt,
                isVideo: false
            )
            addStreamLike(stream)
            statusMessage = "Added to Favorites"
        }
    }

    func removeStreamLike(_ like: LikedStream) {
        likedStreams.removeAll { $0.id == like.id }
        saveLibraryState()
        if let currentItem { updateNowPlayingInfo(for: currentItem) }
    }

    /// Stream likes that can be shown by name.
    var unsavedLikes: [LikedStream] { likedStreams.filter { !$0.title.isEmpty } }

    private func streamVideoID(of item: MediaItem) -> String? {
        customMetadataByPath[item.relativePath]?.sourceVideoID
            ?? (currentItem?.relativePath == item.relativePath ? remoteTrackSourceVideoID : nil)
    }

    /// Read while drawing the heart, so it only uses the index and never opens the file.
    private func savedPath(ofStream item: MediaItem) -> String? {
        guard let videoID = streamVideoID(of: item) else { return nil }
        if !videoIDIndexValid { rebuildMediaLookupIndexes() }
        return videoIDToRelativePath[videoID]
    }

    /// A stream with no known artist carries its server's name instead.
    private func streamArtist(of item: MediaItem) -> String {
        guard let artist = item.artist, !item.relativePath.contains("://\(artist)/") else { return "" }
        return artist
    }

    private func isLike(_ like: LikedStream, for item: MediaItem) -> Bool {
        like.isSameSong(
            videoID: streamVideoID(of: item), title: item.displayTitle, artist: streamArtist(of: item),
            durationSeconds: item.durationSeconds
        )
    }

    private func streamLike(for item: MediaItem) -> LikedStream {
        let videoID = streamVideoID(of: item)
        let played = listeningHistory.first { videoID != nil && $0.sourceVideoID == videoID }
        return LikedStream(
            videoID: videoID, title: item.displayTitle, artist: streamArtist(of: item), durationSeconds: item.durationSeconds,
            artworkURLString: played?.artworkURLString, isVideo: item.isVideo
        )
    }

    /// A liked stream was saved: the like now belongs to the file, which also keeps cleanup from deleting it.
    private func moveStreamLike(to saved: MediaItem) {
        guard !likedStreams.isEmpty, !saved.relativePath.hasPrefix("__remote__/") else { return }
        let videoID = confirmedVideoID(forPath: saved.relativePath)
        let remaining = likedStreams.filter {
            !$0.isSameSong(videoID: videoID, title: saved.displayTitle, artist: saved.artist, durationSeconds: saved.durationSeconds)
        }
        guard remaining.count != likedStreams.count else { return }
        likedStreams = remaining
        likedPaths.insert(saved.relativePath)
        saveLibraryState()
    }

    /// Older versions stored a stream's like under its temporary link. The song is looked up again from what was
    /// saved about that link, so those likes aren't lost.
    nonisolated static func recoveringStreamLikes(in state: LibraryPersistedState) -> LibraryPersistedState {
        let links = state.likedPaths.filter { $0.hasPrefix("__remote__/") }
        guard !links.isEmpty else { return state }
        var state = state
        state.likedPaths.removeAll { $0.hasPrefix("__remote__/") }
        var likes = state.likedStreams ?? []
        for link in links {
            guard let videoID = state.customMetadataByPath[link]?.sourceVideoID, !videoID.isEmpty,
                  !likes.contains(where: { $0.videoID == videoID }) else { continue }
            if let saved = state.customMetadataByPath.first(where: { path, entry in
                !path.hasPrefix("__remote__/") && confirmedVideoID(in: entry) == videoID
            }) {
                if !state.likedPaths.contains(saved.key) { state.likedPaths.append(saved.key) }
                continue
            }
            let played = state.listeningHistory?.first { $0.sourceVideoID == videoID }
            likes.append(LikedStream(
                videoID: videoID, title: played?.title ?? "", artist: played?.artist ?? "",
                durationSeconds: played?.durationSeconds, artworkURLString: played?.artworkURLString
            ))
        }
        state.likedStreams = likes
        return state
    }

    var upcomingContextTitle: String {
        if let activePlaylistID,
           let playlist = playlists.first(where: { $0.id == activePlaylistID }) {
            return playlist.name
        }
        if let activeOfflineScope {
            return activeOfflineScope.displayTitle
        }
        return "Library"
    }

    private func currentQueueAnchorIndex(in queue: [MediaItem]) -> Int? {
        if let currentItem, let idx = queue.firstIndex(where: { $0.id == currentItem.id }) {
            return idx
        }
        if let resumePath = resumePlaylistTrackPath,
           let resumeIdx = queue.firstIndex(where: { $0.relativePath == resumePath }) {
            return resumeIdx
        }
        return nil
    }

    /// What plays after Playing Next. Songs still waiting in Playing Next aren't listed a second time.
    var continuePlayingItems: [MediaItem] {
        let upcoming = upcomingContextItems
        guard !upNextPaths.isEmpty else { return upcoming }
        let queued = Set(upNextPaths)
        return upcoming.filter { item in
            if queued.contains(item.relativePath) { return false }
            guard let kept = shuffleAllSkippedCopies[item.relativePath] else { return true }
            return !queued.contains(kept)
        }
    }

    private var upcomingContextItems: [MediaItem] {
        let queue = activeQueue
        guard !queue.isEmpty else { return [] }
        if isShuffleEnabled {
            let order = shuffleBag.upcomingPreview(
                queue: queue.map(\.relativePath),
                current: currentItem?.relativePath ?? resumePlaylistTrackPath,
                contextKey: shuffleContextKey
            )
            let byPath = Dictionary(queue.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
            return order.compactMap { byPath[$0] }
        }
        guard let index = currentQueueAnchorIndex(in: queue) else {
            return queue
        }
        let nextIndex = index + 1
        guard nextIndex < queue.count else {
            return repeatMode == .all ? Array(queue[..<index]) : []
        }
        return Array(queue[nextIndex...])
    }

    /// Reconciles persisted personal queue paths with files on disk without pre-filling the
    /// whole library on launch (which would override playlists and Discover Auto-Play).
    func populateLaunchRandomizedQueue() {
        let validSet = Set(items.map(\.relativePath))
        guard !validSet.isEmpty else {
            upNextPaths = []
            manualQueuePaths = []
            return
        }
        var seenUpNext = Set<String>()
        let validUpNext = upNextPaths.filter {
            (validSet.contains($0) || queuedRemoteTracksByPath[$0] != nil)
                && $0 != currentItem?.relativePath
                && seenUpNext.insert($0).inserted
        }
        var seenManual = Set<String>()
        let pinned = manualQueuePaths.filter {
            (validSet.contains($0) || queuedRemoteTracksByPath[$0] != nil)
                && $0 != currentItem?.relativePath
                && seenManual.insert($0).inserted
        }
        let missingPinned = pinned.filter { !seenUpNext.contains($0) }
        manualQueuePaths = pinned
        upNextPaths = missingPinned + validUpNext
        saveLibraryState()
    }

    func reshuffleQueueWithAllCachedMedia() {
        let currentRel = currentItem?.relativePath
        let lookalikes = SavedSongCopies.lookalikes(
            in: items,
            duration: { $0.durationSeconds ?? durationsByPath[$0.relativePath] },
            rank: { item in
                if item.relativePath == currentRel { return 4 }
                return (likedPaths.contains(item.relativePath) ? 2 : 0) + (item.isVideo ? 0 : 1)
            }
        )
        // A shared name and length isn't enough: an artist's old version may be saved next to the new one. Only copies
        // whose sound was compared are left out, and the rest are compared in the background.
        var skipped: [String: String] = [:]
        var uncompared: [SavedSongCopies.Pair] = []
        for pair in lookalikes {
            switch SavedSongCopies.knownAnswer(for: pair) {
            case true?: skipped[pair.copy.relativePath] = pair.kept.relativePath
            case false?: break
            case nil: uncompared.append(pair)
            }
        }
        shuffleAllSkippedCopies = skipped
        copyComparisonTask?.cancel()
        copyComparisonTask = uncompared.isEmpty ? nil : Task { @MainActor [weak self] in
            for pair in uncompared {
                let isSame = await SavedSongCopies.compare(pair)
                guard !Task.isCancelled, let self else { return }
                if isSame { self.leaveCopyOutOfShuffleAll(pair) }
            }
        }
        let pool = items.map(\.relativePath)
            .filter { $0 != currentRel && shuffleAllSkippedCopies[$0] == nil }
            .shuffled()
        queuedRemotePrewarmTask?.cancel()
        queuedRemotePrewarmTask = nil
        queuedRemoteTracksByPath.removeAll()
        manualQueuePaths = []
        didUserClearQueueThisSession = false
        upNextPaths = pool
        saveLibraryState()
        statusMessage = "Randomized queue (\(pool.count) items)"
    }

    private func leaveCopyOutOfShuffleAll(_ pair: SavedSongCopies.Pair) {
        let copy = pair.copy.relativePath
        // A song that's playing or was queued by hand stays.
        guard itemsByPath[pair.kept.relativePath] != nil,
              currentItem?.relativePath != copy,
              !manualQueuePaths.contains(copy) else { return }
        shuffleAllSkippedCopies[copy] = pair.kept.relativePath
        guard upNextPaths.contains(copy) else { return }
        upNextPaths.removeAll { $0 == copy }
        saveLibraryState()
    }

    func addToNextPlay(_ item: MediaItem, afterPaths: Set<String> = []) {
        didUserClearQueueThisSession = false
        upNextPaths.removeAll { $0 == item.relativePath }
        manualQueuePaths.removeAll { $0 == item.relativePath }
        if afterPaths.isEmpty {
            upNextPaths.insert(item.relativePath, at: 0)
            manualQueuePaths.insert(item.relativePath, at: 0)
        } else {
            let upIdx = upNextPaths.lastIndex(where: { afterPaths.contains($0) }).map { $0 + 1 } ?? 0
            upNextPaths.insert(item.relativePath, at: min(upIdx, upNextPaths.count))
            let manIdx = manualQueuePaths.lastIndex(where: { afterPaths.contains($0) }).map { $0 + 1 } ?? 0
            manualQueuePaths.insert(item.relativePath, at: min(manIdx, manualQueuePaths.count))
        }
        saveLibraryState()
        statusMessage = "Playing Next: \(item.displayTitle)"
    }

    func addToQueue(_ item: MediaItem) {
        didUserClearQueueThisSession = false
        upNextPaths.removeAll { $0 == item.relativePath }
        manualQueuePaths.removeAll { $0 == item.relativePath }
        let insertAt = manualQueuePaths.count
        let safeIdx = min(insertAt, upNextPaths.count)
        upNextPaths.insert(item.relativePath, at: safeIdx)
        manualQueuePaths.append(item.relativePath)
        saveLibraryState()
        statusMessage = "Added to Queue: \(item.displayTitle)"
    }

    func addMultipleToQueue(_ newItems: [MediaItem], playNext: Bool = false) {
        var seen = Set<String>()
        let paths = newItems.map(\.relativePath).filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !paths.isEmpty else { return }
        didUserClearQueueThisSession = false
        let set = Set(paths)
        if playNext {
            upNextPaths.removeAll { set.contains($0) }
            upNextPaths.insert(contentsOf: paths, at: 0)
            manualQueuePaths.removeAll { set.contains($0) }
            manualQueuePaths.insert(contentsOf: paths, at: 0)
            statusMessage = "Added \(paths.count) \(paths.count == 1 ? "song" : "songs") to Play Next"
        } else {
            upNextPaths.removeAll { set.contains($0) }
            manualQueuePaths.removeAll { set.contains($0) }
            let safeIdx = min(manualQueuePaths.count, upNextPaths.count)
            upNextPaths.insert(contentsOf: paths, at: safeIdx)
            manualQueuePaths.append(contentsOf: paths)
            statusMessage = "Added \(paths.count) \(paths.count == 1 ? "song" : "songs") to Queue"
        }
        saveLibraryState()
    }

    private static func stableQueuedRemoteKey(for input: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(hash, radix: 16)
    }

    private func makeQueuedRemoteMediaItem(for track: QueuedRemoteTrack) -> MediaItem {
        MediaItem(
            id: track.itemID,
            name: track.title,
            fileName: "\(track.id).m4a",
            relativePath: track.queuePath,
            durationSeconds: track.durationSeconds,
            metadataTitle: track.title,
            artist: track.artist.isEmpty ? nil : track.artist
        )
    }

    func queuedRemoteTrack(forPath path: String) -> QueuedRemoteTrack? {
        queuedRemoteTracksByPath[path]
    }

    /// Queues a remote track in memory (zero disk writes) and pre-warms the next 2 queued remote tracks in RAM.
    @discardableResult
    func addRemoteToQueue(
        title: String,
        artist: String,
        videoID: String? = nil,
        artworkURLString: String? = nil,
        durationSeconds: Double? = nil,
        isVideo: Bool = false,
        otherSavedVersions: Set<String> = [],
        playNext: Bool
    ) -> String {
        let cleanTitle = Self.stripYouTubeTagNoise(from: title).trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = cleanTitle.isEmpty ? title : cleanTitle
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVID = videoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyID: String
        if let trimmedVID, !trimmedVID.isEmpty {
            keyID = trimmedVID
        } else {
            let norm = "\(ArtistDatabase.normalizeLookupKey(displayTitle))|\(ArtistDatabase.normalizeLookupKey(cleanArtist))"
            keyID = Self.stableQueuedRemoteKey(for: norm)
        }
        let queuePath = "\(Self.queuedRemotePathPrefix)\(keyID)"
        let existing = queuedRemoteTracksByPath[queuePath]
        let effectiveVID = (trimmedVID?.isEmpty == false ? trimmedVID : existing?.videoID)
        let trimmedArt = artworkURLString?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveArtworkURLString: String? = {
            if let trimmedArt, !trimmedArt.isEmpty { return trimmedArt }
            if let existingArt = existing?.artworkURLString, !existingArt.isEmpty { return existingArt }
            if let vid = effectiveVID, !vid.isEmpty {
                return "https://i.ytimg.com/vi/\(vid)/hqdefault.jpg"
            }
            return nil
        }()
        let track = QueuedRemoteTrack(
            id: keyID,
            itemID: existing?.itemID ?? UUID(),
            queuePath: queuePath,
            title: displayTitle,
            artist: cleanArtist,
            videoID: effectiveVID,
            artworkURLString: effectiveArtworkURLString,
            durationSeconds: durationSeconds ?? existing?.durationSeconds,
            isVideo: isVideo,
            otherSavedVersions: (existing?.otherSavedVersions ?? []).union(otherSavedVersions),
            resolvedResult: existing?.resolvedResult,
            resolvedAt: existing?.resolvedAt,
            resolvedPathGen: existing?.resolvedPathGen
        )
        queuedRemoteTracksByPath[queuePath] = track

        if let artStr = track.artworkURLString, let artURL = URL(string: artStr), thumbnails[queuePath] == nil {
            Task { @MainActor [weak self] in
                guard let self,
                      let (data, _) = try? await URLSession.shared.data(from: artURL),
                      let img = UIImage(data: data) else { return }
                self.cacheThumbnail(img, forPath: queuePath, maxDimension: 280)
            }
        }

        didUserClearQueueThisSession = false
        upNextPaths.removeAll { $0 == queuePath }
        manualQueuePaths.removeAll { $0 == queuePath }
        if playNext {
            upNextPaths.insert(queuePath, at: 0)
            manualQueuePaths.insert(queuePath, at: 0)
            statusMessage = "Playing Next: \(displayTitle)"
        } else {
            let safeIdx = min(manualQueuePaths.count, upNextPaths.count)
            upNextPaths.insert(queuePath, at: safeIdx)
            manualQueuePaths.append(queuePath)
            statusMessage = "Added to Queue: \(displayTitle)"
        }
        saveLibraryState()
        prewarmNextQueuedTracks()
        return queuePath
    }

    private func preloadUpcomingLyrics() {
        var upcoming: [MediaItem] = Array(upNextItems.prefix(2))
        if upcoming.count < 2 {
            let queue = activeQueue
            if let idx = currentQueueAnchorIndex(in: queue) {
                var cursor = idx + 1
                while upcoming.count < 2 && cursor < queue.count {
                    let candidate = queue[cursor]
                    if !upcoming.contains(where: { $0.relativePath == candidate.relativePath }) {
                        upcoming.append(candidate)
                    }
                    cursor += 1
                }
            }
        }
        guard !upcoming.isEmpty else { return }
        Task { @MainActor in
            SyncedLyricsService.shared.preloadCachedLyrics(for: upcoming)
        }
    }

    private func triggerNearEndPrewarmIfNeeded(elapsed: Double, totalDuration: Double) {
        guard isPlaying,
              let itemID = currentItem?.id,
              didTriggerNearEndPrewarmForItemID != itemID,
              totalDuration.isFinite, totalDuration > 10,
              elapsed.isFinite, elapsed > 0 else { return }
        let remaining = totalDuration - elapsed
        let progress = elapsed / totalDuration
        if progress >= 0.70 || remaining <= 25.0 {
            didTriggerNearEndPrewarmForItemID = itemID
            prewarmNextQueuedTracks()
        }
    }

    /// Pre-resolves stream URLs and warms ~160 KB in RAM (0 disk writes) for the next 2 queued remote tracks
    /// in parallel, ensures lock-screen readable protection for the next local queued files, and preloads cached lyrics.
    func prewarmNextQueuedTracks() {
        preloadUpcomingLyrics()

        // Ensure lock-screen readable protection on the next 1-2 upcoming local queued files.
        var localURLsToProtect: [URL] = []
        for item in upNextItems.prefix(2) where !item.relativePath.hasPrefix("__remote__/") && !item.relativePath.hasPrefix(Self.queuedRemotePathPrefix) {
            localURLsToProtect.append(item.fileURL)
        }
        if localURLsToProtect.isEmpty {
            let queue = activeQueue
            if let idx = currentQueueAnchorIndex(in: queue), idx + 1 < queue.count {
                let nextLocal = queue[idx + 1]
                if !nextLocal.relativePath.hasPrefix("__remote__/") {
                    localURLsToProtect.append(nextLocal.fileURL)
                }
            }
        }
        if !localURLsToProtect.isEmpty {
            let urls = localURLsToProtect
            Task.detached(priority: .utility) {
                for url in urls {
                    _ = Self.ensureLockScreenReadableProtection(at: url)
                }
            }
        }

        let upNextIsEmpty = upNextPaths.isEmpty
        Task { @MainActor in
            let discover = DiscoverQueueService.shared
            if discover.isPlayingFromDiscoverQueue || (discover.isAutoPlayEnabled && upNextIsEmpty) {
                discover.prefetchUpcoming()
            }
        }

        let upcomingRemotes: [QueuedRemoteTrack] = upNextPaths.compactMap { queuedRemoteTracksByPath[$0] }.prefix(2).map { $0 }
        guard !upcomingRemotes.isEmpty else {
            queuedRemotePrewarmTask?.cancel()
            queuedRemotePrewarmTask = nil
            return
        }
        queuedRemotePrewarmTask?.cancel()
        queuedRemotePrewarmTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let proc = ProcessInfo.processInfo
            guard proc.thermalState != .critical else { return }
            let allowOpeningBytes = !NetworkStatus.shared.isConstrained
            let currentGen = NetworkStatus.shared.pathGeneration

            var bgTaskID: UIBackgroundTaskIdentifier = .invalid
            if self.isInBackground || UIApplication.shared.applicationState == .background {
                bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "PrewarmNextQueuedTracks") {
                    if bgTaskID != .invalid {
                        UIApplication.shared.endBackgroundTask(bgTaskID)
                        bgTaskID = .invalid
                    }
                }
            }
            defer {
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }

            let targets = Array(upcomingRemotes.prefix(2))
            struct PrewarmResult: Sendable {
                let queuePath: String
                let videoID: String?
                let resolved: YouTubeResolvedResult?
                let pathGen: UInt64
            }

            let results: [PrewarmResult] = await withTaskGroup(of: PrewarmResult?.self) { group in
                for target in targets {
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        var vid = target.videoID?.trimmingCharacters(in: .whitespacesAndNewlines)
                        var resolved: YouTubeResolvedResult?
                        var resolvedGen = currentGen

                        if let cached = target.resolvedResult,
                           let at = target.resolvedAt,
                           let gen = target.resolvedPathGen,
                           DiscoverQueueService.prefetchIsUsable(cachedAt: at, cachedPathGeneration: gen, currentPathGeneration: currentGen) {
                            resolved = cached
                            resolvedGen = gen
                        } else {
                            if vid == nil || vid?.isEmpty == true {
                                vid = await PlaylistURLImporter.findBestYouTubeVideoID(
                                    title: target.title,
                                    artist: target.artist,
                                    expectedDurationSeconds: TrendingArtistsService.trustworthyExpectedTrackDuration(target.durationSeconds)
                                )
                                guard !Task.isCancelled else { return nil }
                            }
                            guard let finalVID = vid, !finalVID.isEmpty,
                                  let watchURL = URL(string: "https://www.youtube.com/watch?v=\(finalVID)") else {
                                return nil
                            }
                            let pathGenBefore = NetworkStatus.shared.pathGeneration
                            let fetched = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                                for: watchURL,
                                videoID: finalVID,
                                titleHint: target.title,
                                authorHint: target.artist,
                                durationHint: target.durationSeconds,
                                preferAudio: !target.isVideo
                            )
                            guard !Task.isCancelled,
                                  let fetched,
                                  !fetched.streams.isEmpty,
                                  NetworkStatus.shared.pathGeneration == pathGenBefore else {
                                return nil
                            }
                            resolved = fetched
                            resolvedGen = pathGenBefore
                        }

                        if allowOpeningBytes, !target.isVideo, let resolved {
                            let audioStreams = DiscoverQueueService.prioritizedPlayableStreams(from: resolved.streams, preferVideo: false)
                            if let nextAudio = audioStreams.first(where: {
                                LocalMediaCacheProxy.isCacheableAudioPrefetchCandidate(
                                    url: $0.url,
                                    isVideo: DiscoverQueueService.candidateIsVideo($0, preferVideo: false),
                                    isHLS: $0.isHLS
                                )
                            }) {
                                await LocalMediaCacheProxy.prepareOpening(
                                    of: nextAudio.url,
                                    headers: nextAudio.customHeaders,
                                    bytes: JamSongs.openingBytes,
                                    imminent: true
                                )
                            }
                        }

                        return PrewarmResult(
                            queuePath: target.queuePath,
                            videoID: vid,
                            resolved: resolved,
                            pathGen: resolvedGen
                        )
                    }
                }
                var collected: [PrewarmResult] = []
                for await result in group {
                    if let result {
                        collected.append(result)
                    }
                }
                return collected
            }

            guard !Task.isCancelled else { return }
            for res in results {
                guard var track = self.queuedRemoteTracksByPath[res.queuePath] else { continue }
                if let vid = res.videoID, !vid.isEmpty {
                    track.videoID = vid
                }
                if let resolved = res.resolved,
                   NetworkStatus.shared.pathGeneration == res.pathGen {
                    track.resolvedResult = resolved
                    track.resolvedAt = Date()
                    track.resolvedPathGen = res.pathGen
                }
                self.queuedRemoteTracksByPath[res.queuePath] = track
            }
        }
    }

    private func playQueuedRemoteTrack(
        _ track: QueuedRemoteTrack,
        keepExternalQueue: Bool,
        fromDiscoverQueue: Bool
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.playQueuedRemoteTrack(
                    track,
                    keepExternalQueue: keepExternalQueue,
                    fromDiscoverQueue: fromDiscoverQueue
                )
            }
            return
        }
        if let vid = track.videoID, !vid.isEmpty,
           let local = existingMediaItem(forVideoID: vid),
           !track.otherSavedVersions.contains(local.relativePath) {
            play(
                local,
                inPlaylist: activePlaylistID,
                offlineScope: activePlaylistID == nil ? activeOfflineScope : nil,
                resetExhaustedShuffle: false,
                keepExternalQueue: keepExternalQueue,
                fromDiscoverQueue: fromDiscoverQueue
            )
            prewarmNextQueuedTracks()
            return
        }
        if let local = findVerifiedLocalMatch(
            title: track.title,
            artist: track.artist,
            expectedDuration: TrendingArtistsService.trustworthyExpectedTrackDuration(track.durationSeconds),
            excluding: track.otherSavedVersions
        ) {
            play(
                local,
                inPlaylist: activePlaylistID,
                offlineScope: activePlaylistID == nil ? activeOfflineScope : nil,
                resetExhaustedShuffle: false,
                keepExternalQueue: keepExternalQueue,
                fromDiscoverQueue: fromDiscoverQueue
            )
            prewarmNextQueuedTracks()
            return
        }

        if let prevPath = currentItem?.relativePath,
           !prevPath.hasPrefix("__remote__/"),
           !prevPath.hasPrefix(Self.queuedRemotePathPrefix),
           activePlaylistID == nil {
            resumePlaylistTrackPath = prevPath
        }

        let artworkURL = track.artworkURLString.flatMap(URL.init(string:))
        MainActor.assumeIsolated {
            self.preparePendingRemoteTrack(
                title: track.title,
                artist: track.artist.isEmpty ? nil : track.artist,
                artworkURL: artworkURL,
                durationSeconds: track.durationSeconds,
                keepExternalQueue: keepExternalQueue,
                preservePlaylistContext: true
            )
        }
        let intentGen = playbackIntentGeneration
        queuedRemoteResolveTask?.cancel()
        queuedRemoteResolveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isExecutingQueuedRemoteResolveTask = true
            defer {
                self.isExecutingQueuedRemoteResolveTask = false
                if self.playbackIntentGeneration == intentGen {
                    self.queuedRemoteResolveTask = nil
                }
            }
            let currentGen = NetworkStatus.shared.pathGeneration
            var resolved: YouTubeResolvedResult?
            var finalVID = track.videoID?.trimmingCharacters(in: .whitespacesAndNewlines)

            if let cached = track.resolvedResult,
               let at = track.resolvedAt,
               let gen = track.resolvedPathGen,
               DiscoverQueueService.prefetchIsUsable(cachedAt: at, cachedPathGeneration: gen, currentPathGeneration: currentGen) {
                resolved = cached
            } else {
                if finalVID == nil || finalVID?.isEmpty == true {
                    finalVID = await PlaylistURLImporter.findBestYouTubeVideoID(
                        title: track.title,
                        artist: track.artist,
                        expectedDurationSeconds: TrendingArtistsService.trustworthyExpectedTrackDuration(track.durationSeconds)
                    )
                }
                if let vid = finalVID, !vid.isEmpty,
                   let watchURL = URL(string: "https://www.youtube.com/watch?v=\(vid)") {
                    resolved = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                        for: watchURL,
                        videoID: vid,
                        titleHint: track.title,
                        authorHint: track.artist,
                        durationHint: track.durationSeconds,
                        interactiveFast: true,
                        preferAudio: !track.isVideo
                    )
                }
            }

            guard !Task.isCancelled, self.playbackIntentGeneration == intentGen else { return }
            guard let resolved, !resolved.streams.isEmpty else {
                self.clearPendingRemotePlaceholder()
                guard !self.userDidPause else { return }
                guard self.consecutiveQueuedRemoteFailures < Self.maxConsecutiveQueuedRemoteFailures else {
                    self.errorMessage = "Could not load \"\(track.title)\"."
                    return
                }
                self.consecutiveQueuedRemoteFailures += 1
                self.statusMessage = "\"\(track.title)\" couldn't load — playing next"
                self.playNext(fromQueueOnly: false)
                return
            }

            let ordered = DiscoverQueueService.prioritizedPlayableStreams(from: resolved.streams, preferVideo: track.isVideo)
            guard let primary = ordered.first else {
                self.clearPendingRemotePlaceholder()
                guard !self.userDidPause else { return }
                guard self.consecutiveQueuedRemoteFailures < Self.maxConsecutiveQueuedRemoteFailures else {
                    self.errorMessage = "Could not load \"\(track.title)\"."
                    return
                }
                self.consecutiveQueuedRemoteFailures += 1
                self.statusMessage = "\"\(track.title)\" couldn't load — playing next"
                self.playNext(fromQueueOnly: false)
                return
            }
            let primaryIsVideo = DiscoverQueueService.candidateIsVideo(primary, preferVideo: track.isVideo)
            let fallbacks = ordered.dropFirst().map { stream in
                RemoteStreamCandidate(
                    url: stream.url,
                    headers: stream.customHeaders,
                    isVideo: DiscoverQueueService.candidateIsVideo(stream, preferVideo: track.isVideo)
                )
            }
            let resolvedDuration = track.durationSeconds ?? resolved.durationSeconds
            let effectiveArtworkURL = artworkURL
                ?? finalVID.flatMap { !$0.isEmpty ? URL(string: "https://i.ytimg.com/vi/\($0)/hqdefault.jpg") : nil }
            let retryVID = finalVID
            let retryTitle = track.title
            let retryArtist = track.artist
            let retryPreferVideo = track.isVideo
            let retryResolve: (@MainActor () async -> [RemoteStreamCandidate]?)? = retryVID.flatMap { vid in
                guard !vid.isEmpty, let watchURL = URL(string: "https://www.youtube.com/watch?v=\(vid)") else {
                    return nil
                }
                return {
                    guard let fresh = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                        for: watchURL,
                        videoID: vid,
                        titleHint: retryTitle,
                        authorHint: retryArtist,
                        durationHint: resolvedDuration,
                        bypassCache: true,
                        interactiveFast: true,
                        preferAudio: !retryPreferVideo,
                        preferAlternateClients: true
                    ) else { return nil }
                    return DiscoverQueueService.prioritizedPlayableStreams(
                        from: fresh.streams,
                        preferVideo: retryPreferVideo
                    ).map { stream in
                        RemoteStreamCandidate(
                            url: stream.url,
                            headers: stream.customHeaders,
                            isVideo: DiscoverQueueService.candidateIsVideo(stream, preferVideo: retryPreferVideo)
                        )
                    }
                }
            }
            guard !Task.isCancelled, self.playbackIntentGeneration == intentGen, !self.userDidPause else { return }
            guard !self.isAudioInterrupted else {
                if let vid = finalVID, !vid.isEmpty {
                    self.remoteTrackSourceVideoID = vid
                }
                self.shouldResumeAfterInterruption = true
                return
            }
            var startedGen: UInt64?
            self.playRemoteStream(
                url: primary.url,
                title: track.title,
                artist: track.artist.isEmpty ? nil : track.artist,
                headers: primary.customHeaders,
                isVideo: primaryIsVideo,
                keepExternalQueue: keepExternalQueue,
                sourceVideoID: finalVID,
                artworkURL: effectiveArtworkURL,
                durationSeconds: resolvedDuration,
                fromDiscoverQueue: fromDiscoverQueue,
                fallbackCandidates: fallbacks,
                onRetryResolve: retryResolve,
                onTerminalFailure: { [weak self] in
                    guard let self else { return false }
                    if self.userDidPause { return true }
                    guard startedGen == nil || self.playbackIntentGeneration == startedGen else { return false }
                    if self.currentTime > 5 {
                        self.consecutiveQueuedRemoteFailures = 0
                    }
                    guard self.consecutiveQueuedRemoteFailures < Self.maxConsecutiveQueuedRemoteFailures else {
                        return false
                    }
                    self.consecutiveQueuedRemoteFailures += 1
                    self.statusMessage = "\"\(retryTitle)\" couldn't play — playing next"
                    self.playNext(fromQueueOnly: false)
                    return true
                },
                preservePlaylistContext: true
            )
            startedGen = self.playbackIntentGeneration
            self.prewarmNextQueuedTracks()
        }
    }

    func playQueuedItem(at queueIndex: Int) {
        let currentUpNext = upNextItems
        guard currentUpNext.indices.contains(queueIndex) else { return }
        let selected = currentUpNext[queueIndex]
        let isManualItem = manualQueuePaths.contains(selected.relativePath)
        let keepExternalQueue = isManualItem && externalQueueNextHandler != nil && !isPlayingJam
        let fromDiscoverQueue = isManualItem && DiscoverQueueService.isPlayingFromDiscoverQueueSync

        if !fromDiscoverQueue && DiscoverQueueService.isPlayingFromDiscoverQueueSync {
            if let restoredPlaylistID = DiscoverQueueService.exitDiscoverModeSync() {
                activePlaylistID = restoredPlaylistID
            }
            Task { @MainActor in
                DiscoverQueueService.shared.switchToPersonalQueue(playNextNow: false, restorePlaylistID: false)
            }
        }

        consecutiveQueuedRemoteFailures = 0
        let remainingPaths = Array(currentUpNext.dropFirst(queueIndex + 1)).map(\.relativePath)
        let queuedRemote = queuedRemoteTracksByPath.removeValue(forKey: selected.relativePath)
        upNextPaths = remainingPaths
        let remainingSet = Set(remainingPaths)
        manualQueuePaths.removeAll { $0 == selected.relativePath || !remainingSet.contains($0) }
        for key in Array(queuedRemoteTracksByPath.keys) where !remainingSet.contains(key) {
            queuedRemoteTracksByPath.removeValue(forKey: key)
        }
        saveLibraryState()
        if let queuedRemote {
            playQueuedRemoteTrack(
                queuedRemote,
                keepExternalQueue: keepExternalQueue,
                fromDiscoverQueue: fromDiscoverQueue
            )
        } else {
            play(
                selected,
                inPlaylist: activePlaylistID,
                offlineScope: activePlaylistID == nil ? activeOfflineScope : nil,
                resetExhaustedShuffle: false,
                keepExternalQueue: keepExternalQueue,
                fromDiscoverQueue: fromDiscoverQueue
            )
            prewarmNextQueuedTracks()
        }
    }

    func moveQueuedItemToTop(at queueIndex: Int) {
        let visible = upNextItems
        guard visible.indices.contains(queueIndex), queueIndex > 0 else { return }
        let path = visible[queueIndex].relativePath
        upNextPaths.removeAll { $0 == path }
        upNextPaths.insert(path, at: 0)
        manualQueuePaths.removeAll { $0 == path }
        manualQueuePaths.insert(path, at: 0)
        saveLibraryState()
        if let moved = items.first(where: { $0.relativePath == path }) {
            statusMessage = "Playing Next: \(moved.displayTitle)"
        } else if let remote = queuedRemoteTracksByPath[path] {
            statusMessage = "Playing Next: \(remote.title)"
        }
        prewarmNextQueuedTracks()
    }

    func removeFromUpNext(at offsets: IndexSet) {
        let visible = upNextItems
        let pathsToRemove = offsets.compactMap { visible.indices.contains($0) ? visible[$0].relativePath : nil }
        guard !pathsToRemove.isEmpty else { return }
        let removeSet = Set(pathsToRemove)
        upNextPaths.removeAll { removeSet.contains($0) }
        manualQueuePaths.removeAll { removeSet.contains($0) }
        for path in removeSet {
            queuedRemoteTracksByPath.removeValue(forKey: path)
        }
        saveLibraryState()
        prewarmNextQueuedTracks()
    }

    func moveUpNext(from source: IndexSet, to destination: Int) {
        var visiblePaths = upNextItems.map(\.relativePath)
        guard !visiblePaths.isEmpty else { return }
        var manualSet = Set(manualQueuePaths)
        visiblePaths.move(fromOffsets: source, toOffset: destination)
        let visibleSet = Set(visiblePaths)
        let hiddenPaths = upNextPaths.filter { !visibleSet.contains($0) }
        upNextPaths = visiblePaths + hiddenPaths
        if let lastManualIndex = upNextPaths.lastIndex(where: { manualSet.contains($0) }) {
            for idx in 0...lastManualIndex {
                manualSet.insert(upNextPaths[idx])
            }
        }
        manualQueuePaths = upNextPaths.filter { manualSet.contains($0) }
        saveLibraryState()
        prewarmNextQueuedTracks()
    }

    func clearUpNext() {
        didUserClearQueueThisSession = true
        copyComparisonTask?.cancel()
        copyComparisonTask = nil
        shuffleAllSkippedCopies = [:]
        queuedRemotePrewarmTask?.cancel()
        queuedRemotePrewarmTask = nil
        queuedRemoteTracksByPath.removeAll()
        upNextPaths.removeAll()
        manualQueuePaths.removeAll()
        saveLibraryState()
    }

    /// True for the song that's streaming now or one streamed just before it. Its saved copy shouldn't be queued:
    /// it would play a second time.
    func wasJustStreamed(videoID: String?) -> Bool {
        guard let videoID, !videoID.isEmpty else { return false }
        if currentItem?.relativePath.hasPrefix("__remote__/") == true, remoteTrackSourceVideoID == videoID { return true }
        return listeningHistory.prefix(5).contains { $0.relativePath == nil && $0.sourceVideoID == videoID }
    }

    private enum PoppedQueueEntry {
        case local(MediaItem)
        case remote(QueuedRemoteTrack)
    }

    private func popNextQueuedItem() -> PoppedQueueEntry? {
        let byPath = Dictionary(items.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        for idx in upNextPaths.indices {
            let nextPath = upNextPaths[idx]
            if let match = byPath[nextPath] {
                upNextPaths.remove(at: idx)
                manualQueuePaths.removeAll { $0 == nextPath }
                saveLibraryState()
                return .local(match)
            }
            if let remote = queuedRemoteTracksByPath.removeValue(forKey: nextPath) {
                upNextPaths.remove(at: idx)
                manualQueuePaths.removeAll { $0 == nextPath }
                saveLibraryState()
                return .remote(remote)
            }
        }
        return nil
    }

    private func popNextManualQueuedItem() -> PoppedQueueEntry? {
        let byPath = Dictionary(items.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        var didMutate = false
        while !manualQueuePaths.isEmpty {
            let nextPath = manualQueuePaths.removeFirst()
            upNextPaths.removeAll { $0 == nextPath }
            didMutate = true
            if let match = byPath[nextPath] {
                saveLibraryState()
                return .local(match)
            }
            if let remote = queuedRemoteTracksByPath.removeValue(forKey: nextPath) {
                saveLibraryState()
                return .remote(remote)
            }
        }
        if didMutate { saveLibraryState() }
        return nil
    }

    @discardableResult
    private func playPoppedQueueEntry(
        _ entry: PoppedQueueEntry,
        keepExternalQueue: Bool,
        fromDiscoverQueue: Bool
    ) -> Bool {
        switch entry {
        case .local(let item):
            let started = play(
                item,
                inPlaylist: activePlaylistID,
                offlineScope: activePlaylistID == nil ? activeOfflineScope : nil,
                resetExhaustedShuffle: false,
                keepExternalQueue: keepExternalQueue,
                fromDiscoverQueue: fromDiscoverQueue
            )
            if started {
                prewarmNextQueuedTracks()
            }
            return started
        case .remote(let track):
            playQueuedRemoteTrack(
                track,
                keepExternalQueue: keepExternalQueue,
                fromDiscoverQueue: fromDiscoverQueue
            )
            return true
        }
    }

    private func shouldDebounceSkipAction(direction: SkipDirection) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let itemID = currentItem?.id
        let gen = playbackIntentGeneration
        if direction == lastSkipActionDirection
            && itemID == lastSkipActionItemID
            && gen == lastSkipActionIntentGen
            && (now - lastSkipActionUptime) < 0.12 {
            return true
        }
        lastSkipActionUptime = now
        lastSkipActionDirection = direction
        lastSkipActionItemID = itemID
        lastSkipActionIntentGen = gen
        return false
    }

    func playNext(fromQueueOnly: Bool = false) {
        if !fromQueueOnly && shouldDebounceSkipAction(direction: .next) { return }
        if !fromQueueOnly {
            userDidPause = false
            restoredPausedOnLaunch = false
        }
        consecutiveQuickLocalFailures = 0
        holdLockScreenTransitionAssertion()
        AppHaptics.light()
        if isPlayingJam, let nextHandler = externalQueueNextHandler, nextHandler(true) {
            return
        }
        let inDiscoverOrExternalMode = DiscoverQueueService.isPlayingFromDiscoverQueueSync || externalQueueNextHandler != nil
        if inDiscoverOrExternalMode {
            // Honor manually queued "Play Next" / "Add to Queue" tracks ahead of Discover Queue or an external queue,
            // without tearing down the active Discover Queue or external Jam/Collab queue behind them.
            if !manualQueuePaths.isEmpty, let queued = popNextManualQueuedItem(),
               playPoppedQueueEntry(
                   queued,
                   keepExternalQueue: true,
                   fromDiscoverQueue: DiscoverQueueService.isPlayingFromDiscoverQueueSync
               ) {
                return
            }
        } else if let queued = popNextQueuedItem(),
                  playPoppedQueueEntry(queued, keepExternalQueue: false, fromDiscoverQueue: false) {
            // In personal mode, pop `upNextPaths` directly so playback preserves the exact visible order
            // (including after drag-to-reorder) while keeping `manualQueuePaths` strictly synced.
            return
        }

        if DiscoverQueueService.isPlayingFromDiscoverQueueSync {
            let seed = currentItem
            queuedRemoteResolveTask?.cancel()
            queuedRemoteResolveTask = nil
            playbackIntentGeneration &+= 1
            startTransitionSilenceBridge()
            pendingAutoDiscoverTask?.cancel()
            let taskID = UUID()
            activeAutoDiscoverTaskID = taskID
            pendingAutoDiscoverTask = Task { @MainActor [weak self] in
                guard let self else { return }
                self.isExecutingAutoDiscoverTask = true
                defer {
                    if self.activeAutoDiscoverTaskID == taskID {
                        self.isExecutingAutoDiscoverTask = false
                        self.pendingAutoDiscoverTask = nil
                        self.activeAutoDiscoverTaskID = nil
                    }
                }
                let started = await DiscoverQueueService.shared.playNextAutoDiscover(after: seed, forceAdvance: true)
                guard !Task.isCancelled else { return }
                if !started {
                    self.playFallbackActiveQueue(fromQueueOnly: true)
                }
            }
            return
        }

        if let nextHandler = externalQueueNextHandler, nextHandler(true) {
            return
        }

        if let queued = popNextQueuedItem(),
           playPoppedQueueEntry(queued, keepExternalQueue: false, fromDiscoverQueue: false) {
            return
        }

        // Continue into Discover Queue when streaming online without an offline queue, OR when
        // the active playlist/queue only has 1 song and Up Next is empty (so we play new music instead of replaying the same track).
        if shouldAutoContinueWithDiscover || shouldFallbackSingleTrackToDiscover {
            let seed = currentItem
            queuedRemoteResolveTask?.cancel()
            queuedRemoteResolveTask = nil
            playbackIntentGeneration &+= 1
            startTransitionSilenceBridge()
            pendingAutoDiscoverTask?.cancel()
            let taskID = UUID()
            activeAutoDiscoverTaskID = taskID
            pendingAutoDiscoverTask = Task { @MainActor [weak self] in
                guard let self else { return }
                self.isExecutingAutoDiscoverTask = true
                defer {
                    if self.activeAutoDiscoverTaskID == taskID {
                        self.isExecutingAutoDiscoverTask = false
                        self.pendingAutoDiscoverTask = nil
                        self.activeAutoDiscoverTaskID = nil
                    }
                }
                let started = await DiscoverQueueService.shared.playNextAutoDiscover(after: seed, forceAdvance: true)
                guard !Task.isCancelled else { return }
                if !started {
                    self.playFallbackActiveQueue(fromQueueOnly: true)
                }
            }
            return
        }

        playFallbackActiveQueue(fromQueueOnly: fromQueueOnly)
    }

    private func finishPlaybackAtEndOfQueue() {
        pause()
        seek(to: 0)
        if let currentItem {
            updateNowPlayingInfo(for: currentItem)
        }
        Task { @MainActor in BackgroundWorkCoordinator.shared.refreshBackgroundState() }
    }

    private func continueToDiscoverAtEndOfQueue(fromQueueOnly: Bool) {
        guard !fromQueueOnly,
              repeatMode != .one,
              !(currentItem?.isVideo ?? false),
              DiscoverQueueService.isAutoPlayEnabledSync else {
            finishPlaybackAtEndOfQueue()
            return
        }
        let seed = currentItem
        // Pause engines without marking `userDidPause = true` or starting `ImportKeepAlive`,
        // because Discover Queue auto-advance is a system track transition, not an explicit user pause.
        startTransitionSilenceBridge()
        pausePlayback(clearInterruptionIntent: false)
        queuedRemoteResolveTask?.cancel()
        queuedRemoteResolveTask = nil
        playbackIntentGeneration &+= 1
        pendingAutoDiscoverTask?.cancel()
        let taskID = UUID()
        activeAutoDiscoverTaskID = taskID
        pendingAutoDiscoverTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isExecutingAutoDiscoverTask = true
            defer {
                if self.activeAutoDiscoverTaskID == taskID {
                    self.isExecutingAutoDiscoverTask = false
                    self.pendingAutoDiscoverTask = nil
                    self.activeAutoDiscoverTaskID = nil
                }
            }
            let started = await DiscoverQueueService.shared.playNextAutoDiscover(after: seed, forceAdvance: true)
            guard !Task.isCancelled else { return }
            if !started && !self.userDidPause {
                self.finishPlaybackAtEndOfQueue()
            }
        }
    }

    private func playFallbackActiveQueue(fromQueueOnly: Bool) {
        DebugLogBuffer.shared.append("MJRM next: advancing in offline/active queue (shuffle=\(isShuffleEnabled ? "on" : "off"))")
        let queue = activeQueue
        guard !queue.isEmpty else {
            continueToDiscoverAtEndOfQueue(fromQueueOnly: fromQueueOnly)
            return
        }

        let preservedScope = activePlaylistID == nil ? activeOfflineScope : nil

        if isShuffleEnabled, queue.count > 1 {
            // No-repeat shuffle: play each offline track once; once the last song finishes (with Repeat Off), hand off to Discover Queue.
            if let shuffledNext = nextShuffledItem(
                from: queue,
                consume: true,
                allowNewCycle: !fromQueueOnly && repeatMode == .all
            ) {
                play(
                    shuffledNext,
                    inPlaylist: activePlaylistID,
                    offlineScope: preservedScope,
                    resetExhaustedShuffle: false
                )
            } else {
                continueToDiscoverAtEndOfQueue(fromQueueOnly: fromQueueOnly)
            }
            return
        }

        guard let index = currentQueueAnchorIndex(in: queue) else {
            if let first = queue.first {
                play(first, inPlaylist: activePlaylistID, offlineScope: preservedScope, resetExhaustedShuffle: false)
            }
            return
        }

        let nextIndex = index + 1
        if nextIndex < queue.count {
            play(queue[nextIndex], inPlaylist: activePlaylistID, offlineScope: preservedScope, resetExhaustedShuffle: false)
        } else if !fromQueueOnly && repeatMode == .all && queue.count > 1, let first = queue.first {
            play(first, inPlaylist: activePlaylistID, offlineScope: preservedScope, resetExhaustedShuffle: false)
        } else {
            continueToDiscoverAtEndOfQueue(fromQueueOnly: fromQueueOnly)
        }
    }

    func playPrevious() {
        if currentTime > 3 {
            userDidPause = false
            restoredPausedOnLaunch = false
            playbackIntentGeneration &+= 1
            consecutiveQuickLocalFailures = 0
            holdLockScreenTransitionAssertion()
            seek(to: 0)
            return
        }
        if shouldDebounceSkipAction(direction: .previous) { return }
        userDidPause = false
        restoredPausedOnLaunch = false
        consecutiveQuickLocalFailures = 0
        holdLockScreenTransitionAssertion()
        if isPlayingJam, let prevHandler = externalQueuePreviousHandler, prevHandler() {
            return
        }
        if DiscoverQueueService.isPlayingFromDiscoverQueueSync {
            queuedRemoteResolveTask?.cancel()
            queuedRemoteResolveTask = nil
            playbackIntentGeneration &+= 1
            startTransitionSilenceBridge()
            pendingAutoDiscoverTask?.cancel()
            let taskID = UUID()
            activeAutoDiscoverTaskID = taskID
            pendingAutoDiscoverTask = Task { @MainActor [weak self] in
                guard let self else { return }
                self.isExecutingAutoDiscoverTask = true
                defer {
                    if self.activeAutoDiscoverTaskID == taskID {
                        self.isExecutingAutoDiscoverTask = false
                        self.pendingAutoDiscoverTask = nil
                        self.activeAutoDiscoverTaskID = nil
                    }
                }
                let handled = await DiscoverQueueService.shared.playPreviousDiscoverItem()
                guard !Task.isCancelled else { return }
                if !handled {
                    self.seek(to: 0)
                }
            }
            return
        }
        if let prevHandler = externalQueuePreviousHandler, prevHandler() {
            return
        }

        let queue = activeQueue
        guard !queue.isEmpty else { return }
        let preservedScope = activePlaylistID == nil ? activeOfflineScope : nil

        if isShuffleEnabled, queue.count > 1 {
            // Go back to what actually played before, not the neighbour in playlist order.
            if let previousPath = shuffleBag.previous(
                queue: queue.map(\.relativePath),
                current: currentItem?.relativePath,
                contextKey: shuffleContextKey
            ), let previousItem = queue.first(where: { $0.relativePath == previousPath }) {
                play(
                    previousItem,
                    inPlaylist: activePlaylistID,
                    offlineScope: preservedScope,
                    resetExhaustedShuffle: false
                )
            } else {
                seek(to: 0)
            }
            return
        }

        guard let index = currentQueueAnchorIndex(in: queue) else {
            if let first = queue.first {
                play(first, inPlaylist: activePlaylistID, offlineScope: preservedScope, resetExhaustedShuffle: false)
            }
            return
        }

        let previousIndex = (index - 1 + queue.count) % queue.count
        play(queue[previousIndex], inPlaylist: activePlaylistID, offlineScope: preservedScope, resetExhaustedShuffle: false)
    }

    // MARK: - Track Info & Custom Cover Art

    func updateTrackInfo(
        for item: MediaItem,
        title: String,
        artist: String,
        album: String? = nil,
        coverImage: UIImage? = nil,
        removeCustomCover: Bool = false,
        markArtistVerified: Bool = true,
        genre: String? = nil,
        autoIdentifiedSource: String? = nil
    ) {
        let previousMeta = resolvedTitleAndRawArtist(for: item)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        var entry = customMetadataByPath[item.relativePath] ?? CustomTrackMetadata()
        // A manual edit clears autoIdentifiedSource and stamps userEditedAt so background AI never overwrites it.
        entry.autoIdentifiedSource = autoIdentifiedSource
        if autoIdentifiedSource == nil {
            entry.userEditedAt = Date()
        }

        entry.title = cleanTitle.isEmpty ? nil : cleanTitle
        if cleanArtist.isEmpty {
            entry.artist = nil
            entry.verifiedArtist = nil
            entry.isArtistVerified = false
        } else {
            let canonical = ArtistDatabase.canonicalizeSingle(cleanArtist)
            entry.artist = canonical
            if markArtistVerified {
                entry.verifiedArtist = canonical
                entry.isArtistVerified = true
            }
        }
        if let album {
            let cleanAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)
            entry.album = cleanAlbum.isEmpty ? nil : cleanAlbum
        }
        if let genre, !genre.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            entry.genre = genre
        }

        if removeCustomCover {
            if let oldCover = entry.coverFileName {
                try? FileManager.default.removeItem(at: coversDirectoryURL.appendingPathComponent(oldCover))
            }
            entry.coverFileName = nil
            removeThumbnail(forPath: item.relativePath)
            metadataLoadedPaths.remove(item.relativePath)
        } else if let coverImage, let jpeg = coverImage.jpegData(compressionQuality: 0.85) {
            if let oldCover = entry.coverFileName {
                try? FileManager.default.removeItem(at: coversDirectoryURL.appendingPathComponent(oldCover))
            }
            let coverName = "\(UUID().uuidString).jpg"
            try? FileManager.default.createDirectory(at: coversDirectoryURL, withIntermediateDirectories: true)
            let coverURL = coversDirectoryURL.appendingPathComponent(coverName)
            try? jpeg.write(to: coverURL, options: [.atomic])
            Self.ensureLockScreenReadableProtection(at: coverURL)
            entry.coverFileName = coverName
            cacheThumbnail(coverImage, forPath: item.relativePath, maxDimension: 600)
        }

        if entry.title == nil && entry.artist == nil && entry.album == nil && entry.coverFileName == nil && entry.sourceVideoID == nil {
            customMetadataByPath.removeValue(forKey: item.relativePath)
        } else {
            customMetadataByPath[item.relativePath] = entry
        }

        saveLibraryState()
        loadLocalFiles()

        let newTitleForWrapped = entry.title ?? previousMeta.title
        let newArtistForWrapped = (entry.artist?.isEmpty == false) ? entry.artist : nil
        if newArtistForWrapped != nil || newTitleForWrapped != previousMeta.title {
            ListeningWrappedService.shared.reattributeTrack(
                relativePath: item.relativePath,
                oldTitle: previousMeta.title,
                oldArtist: previousMeta.rawArtist,
                newTitle: newTitleForWrapped,
                newArtist: newArtistForWrapped,
                saveImmediately: true
            )
        }

        if currentItem?.relativePath == item.relativePath,
           let updated = items.first(where: { $0.relativePath == item.relativePath }) {
            currentItem = updated
            updateNowPlayingInfo(for: updated)
            adoptWrappedActiveTrack(fromOldPath: item.relativePath, to: updated)
        }
        statusMessage = "Updated track info"
    }

    func isArtistVerified(for item: MediaItem) -> Bool {
        let custom = customMetadataByPath[item.relativePath]
        return custom?.isArtistVerified == true && !(custom?.artist?.isEmpty ?? true)
    }

    func confirmVerifiedArtist(
        for item: MediaItem,
        artistName: String,
        updatedTitle: String? = nil,
        albumName: String? = nil,
        genre: String? = nil
    ) {
        let cleanTitle = updatedTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleToKeep = (cleanTitle?.isEmpty == false ? cleanTitle! : (customMetadataByPath[item.relativePath]?.title ?? item.displayTitle))
        let resolvedAlbum = albumName ?? customMetadataByPath[item.relativePath]?.album ?? item.album
        updateTrackInfo(
            for: item,
            title: titleToKeep,
            artist: artistName,
            album: resolvedAlbum,
            markArtistVerified: true,
            genre: genre
        )
        let canonical = ArtistDatabase.canonicalizeSingle(artistName)
        statusMessage = "Verified \"\(titleToKeep)\" by \(canonical)"
    }

    /// Applies metadata found by `SongIdentificationService` without a full library reload, so it is
    /// cheap enough to run after every imported song. Never overwrites an artist the user verified by hand.
    @discardableResult
    func applyAutoIdentifiedMetadata(
        relativePath: String,
        title: String,
        artist: String,
        album: String?,
        genre: String?,
        isrc: String?,
        coverImage: UIImage?,
        source: String,
        forceOverwriteVerified: Bool = false,
        releaseTags: [String]? = nil
    ) -> Bool {
        var entry = customMetadataByPath[relativePath] ?? CustomTrackMetadata()
        if source == "Whisper + LRCLIB Match",
           (entry.userEditedAt != nil
                || entry.metadataVerifiedByCatalog == true
                || !(entry.releaseTags?.isEmpty ?? true)
                || SongIdentificationService.isUnreleasedFolder(relativePath: relativePath)) {
            return false
        }
        if !forceOverwriteVerified && (entry.isArtistVerified == true || entry.metadataVerifiedByCatalog == true || entry.userEditedAt != nil) {
            let existingArtist = entry.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let existingTitle = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hasRealArtist = !ArtistDatabase.isUnknownArtistPlaceholder(existingArtist)
            if entry.userEditedAt != nil || entry.metadataVerifiedByCatalog == true || entry.autoIdentifiedSource == nil || (hasRealArtist && !existingTitle.isEmpty) {
                if let coverImage, entry.coverFileName == nil {
                    persistCoverImage(coverImage, forPath: relativePath, maxDimension: 420)
                }
                return false
            }
        }
        let previousItem = items.first(where: { $0.relativePath == relativePath })
        let previousMeta = previousItem.map { resolvedTitleAndRawArtist(for: $0) }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let blockedUploader = (source == "On-File Audio Match") && ArtistDatabase.isExactKnownChannel(rawArtist)
        let hasKnownArtist = !ArtistDatabase.isUnknownArtistPlaceholder(rawArtist)
            && !ArtistDatabase.isJunkArtistString(rawArtist)
            && !blockedUploader
        let cleanArtist: String? = hasKnownArtist ? ArtistDatabase.canonicalizeYouTubeArtist(rawArtist) : nil
        guard !cleanTitle.isEmpty else { return false }

        entry.title = cleanTitle
        entry.artist = cleanArtist
        if let cleanArtist, !cleanArtist.isEmpty {
            entry.verifiedArtist = cleanArtist
            let hasEmbeddedArtist = !(artistsByPath[relativePath]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let isCatalogArtist = ArtistDatabase.lookup(cleanArtist) != nil
            entry.isArtistVerified = (source != "On-File Audio Match") || isCatalogArtist || hasEmbeddedArtist
        } else {
            entry.verifiedArtist = nil
            entry.isArtistVerified = false
        }
        // Once a track matches a real catalog/LRCLIB/Shazam/Genius entry, drop any temporary uploader credit;
        // on "On-File Audio Match" (no catalog match, Rule 5), preserve the uploader for small-line display.
        if source != "On-File Audio Match" && cleanArtist != nil {
            entry.uploaderName = nil
        }
        if let album, !album.isEmpty { entry.album = album }
        if let genre, !genre.isEmpty { entry.genre = genre }
        if let isrc, !isrc.isEmpty { entry.isrc = isrc }
        if let releaseTags, !releaseTags.isEmpty { entry.releaseTags = releaseTags }
        entry.autoIdentifiedSource = source
        entry.aiAnalysisCompleted = true

        if let coverImage, let jpeg = coverImage.jpegData(compressionQuality: 0.85) {
            if let oldCover = entry.coverFileName {
                try? FileManager.default.removeItem(at: coversDirectoryURL.appendingPathComponent(oldCover))
            }
            let coverName = "\(UUID().uuidString).jpg"
            try? FileManager.default.createDirectory(at: coversDirectoryURL, withIntermediateDirectories: true)
            let coverURL = coversDirectoryURL.appendingPathComponent(coverName)
            try? jpeg.write(to: coverURL, options: [.atomic])
            Self.ensureLockScreenReadableProtection(at: coverURL)
            entry.coverFileName = coverName
            cacheThumbnail(coverImage, forPath: relativePath, maxDimension: 420)
        }
        customMetadataByPath[relativePath] = entry

        let oldTitleForWrapped = previousMeta?.title ?? cleanTitle
        let oldArtistForWrapped = previousMeta?.rawArtist
        if cleanArtist != nil || oldTitleForWrapped != cleanTitle {
            ListeningWrappedService.shared.reattributeTrack(
                relativePath: relativePath,
                oldTitle: oldTitleForWrapped,
                oldArtist: oldArtistForWrapped,
                newTitle: cleanTitle,
                newArtist: cleanArtist,
                saveImmediately: true
            )
        }

        if let idx = items.firstIndex(where: { $0.relativePath == relativePath }) {
            mutateItemInPlace(at: idx) { item in
                item.metadataTitle = cleanTitle
                item.artist = cleanArtist
                if let album, !album.isEmpty { item.album = album }
                item.uploaderName = entry.uploaderName
                item.releaseTags = entry.releaseTags
            }
            if currentItem?.relativePath == relativePath {
                currentItem = items[idx]
                updateNowPlayingInfo(for: items[idx])
                adoptWrappedActiveTrack(fromOldPath: relativePath, to: items[idx])
            }
        }
        saveLibraryState()
        return true
    }

    func customMetadata(forRelativePath path: String) -> CustomTrackMetadata? {
        customMetadataByPath[path]
    }

    /// For a file the app just downloaded. Never pass an ID found by searching: a shared title and artist can belong
    /// to another recording.
    func setSourceVideoID(_ videoID: String?, for item: MediaItem) {
        guard let raw = videoID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return }
        var entry = customMetadataByPath[item.relativePath] ?? CustomTrackMetadata()
        guard entry.sourceVideoID != raw else { return }
        if videoIDIndexValid {
            if let oldVID = entry.sourceVideoID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !oldVID.isEmpty,
               videoIDToRelativePath[oldVID] == item.relativePath {
                videoIDToRelativePath.removeValue(forKey: oldVID)
            }
            videoIDToRelativePath[raw] = item.relativePath
        }
        entry.sourceVideoID = raw
        customMetadataByPath[item.relativePath] = entry
        saveLibraryState()
    }

    func sourceVideoID(for item: MediaItem) -> String? {
        customMetadataByPath[item.relativePath]?.sourceVideoID
    }

    /// The upload this file is known to come from. Nil for imported files, and for downloads saved before the app
    /// kept track of it.
    func confirmedVideoID(forPath path: String) -> String? {
        guard let entry = customMetadataByPath[path] else { return nil }
        return Self.confirmedVideoID(in: entry)
    }

    static func confirmedVideoID(in entry: CustomTrackMetadata) -> String? {
        guard let id = entry.downloadedVideoID, !id.isEmpty, id == entry.sourceVideoID else { return nil }
        return id
    }

    /// Whether a file may stand in for the upload its saved ID names. An unconfirmed ID can be an old guess, so it
    /// doesn't count on files that can't have come from YouTube: it never serves MP3, WAV or FLAC.
    static func canStandIn(path: String, entry: CustomTrackMetadata) -> Bool {
        if confirmedVideoID(in: entry) != nil { return true }
        let youTubeFormats: Set<String> = ["m4a", "m4b", "mp4", "webm", "ogg", "opus", "movpkg"]
        return entry.title?.isEmpty == false
            && youTubeFormats.contains((path as NSString).pathExtension.lowercased())
    }

    /// A file the person just put here replaces whatever was downloaded under that name.
    private func forgetDownloadSource(where isReplaced: (String) -> Bool) {
        for (path, entry) in customMetadataByPath
        where isReplaced(path) && (entry.sourceVideoID != nil || entry.downloadedVideoID != nil) {
            customMetadataByPath[path]?.sourceVideoID = nil
            customMetadataByPath[path]?.downloadedVideoID = nil
            videoIDIndexValid = false
        }
    }

    @discardableResult
    func applyDownloadedMetadataAndPlaylist(
        for item: MediaItem,
        title: String? = nil,
        artist: String? = nil,
        explicitPlaylistID: UUID? = nil,
        appendOrder: Bool = false,
        sourceVideoID: String? = nil
    ) -> MediaItem {
        let rawTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = rawTitle.map {
            $0.replacingOccurrences(of: #"(?i)#shorts\b"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let cleanedArtistCandidate = artist?
            .replacingOccurrences(of: #"(?i)\s*-\s*topic$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist: String? = {
            guard let a = cleanedArtistCandidate, !a.isEmpty,
                  !ArtistDatabase.isJunkArtistString(a) else { return nil }
            return a
        }()
        let cleanVID = sourceVideoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if (cleanTitle?.isEmpty == false) || (cleanArtist?.isEmpty == false) || (cleanVID?.isEmpty == false) {
            var entry = customMetadataByPath[item.relativePath] ?? CustomTrackMetadata()
            if let cleanTitle, !cleanTitle.isEmpty { entry.title = cleanTitle }
            if let cleanArtist, !cleanArtist.isEmpty { entry.artist = cleanArtist }
            if let cleanVID, !cleanVID.isEmpty { entry.sourceVideoID = cleanVID }
            customMetadataByPath[item.relativePath] = entry
            saveLibraryState()
            loadLocalFiles()
        }

        let refreshedItem = items.first(where: { $0.relativePath == item.relativePath }) ?? item
        if !refreshedItem.isHLS {
            Task { @MainActor in
                SongIdentificationService.shared.enqueue(
                    refreshedItem,
                    hintTitle: refreshedItem.displayTitle,
                    hintArtist: refreshedItem.artist ?? "",
                    sourceVideoID: cleanVID ?? customMetadataByPath[refreshedItem.relativePath]?.sourceVideoID,
                    sourcePlatform: nil,
                    jobID: nil
                )
            }
        }

        if let explicitPlaylistID,
           let idx = playlists.firstIndex(where: { $0.id == explicitPlaylistID }) {
            if !playlistContains(refreshedItem, in: playlists[idx]) {
                PlaylistTimeMachineService.shared.ensurePreChangeCaptured(
                    for: playlists[idx],
                    items: items,
                    metadataByPath: customMetadataByPath
                )
                if appendOrder {
                    playlists[idx].itemFileNames.append(refreshedItem.relativePath)
                } else {
                    playlists[idx].itemFileNames.insert(refreshedItem.relativePath, at: 0)
                }
                savePlaylists()
                PlaylistTimeMachineService.shared.recordSnapshot(
                    for: playlists[idx],
                    items: items,
                    metadataByPath: customMetadataByPath,
                    trigger: .imported,
                    summary: "Downloaded \"\(refreshedItem.displayTitle)\""
                )
            }
            statusMessage = "Saved to \(playlists[idx].name): \(refreshedItem.displayTitle)"
            return refreshedItem
        }

        recordRecent(refreshedItem.relativePath)

        if AppSettings.isAutoAddDownloadsToPlaylistEnabled,
           let configuredID = AppSettings.storedTargetDownloadPlaylistID,
           let idx = playlists.firstIndex(where: { $0.id == configuredID }) {
            if !playlistContains(refreshedItem, in: playlists[idx]) {
                PlaylistTimeMachineService.shared.ensurePreChangeCaptured(
                    for: playlists[idx],
                    items: items,
                    metadataByPath: customMetadataByPath
                )
                playlists[idx].itemFileNames.insert(refreshedItem.relativePath, at: 0)
                savePlaylists()
                PlaylistTimeMachineService.shared.recordSnapshot(
                    for: playlists[idx],
                    items: items,
                    metadataByPath: customMetadataByPath,
                    trigger: .imported,
                    summary: "Downloaded \"\(refreshedItem.displayTitle)\""
                )
            }
            statusMessage = "Saved to Files & \(playlists[idx].name): \(refreshedItem.displayTitle)"
        } else {
            statusMessage = "Saved to Files & Last Played: \(refreshedItem.displayTitle)"
        }
        return refreshedItem
    }

    // MARK: - Folders & Moving

    @discardableResult
    func createFolder(named rawName: String, inParentFolder parentPath: String = "") -> LocalFolder? {
        let sanitized = sanitizeName(rawName)
        guard !sanitized.isEmpty else {
            errorMessage = "Please enter a valid folder name."
            return nil
        }

        let relPath = parentPath.isEmpty ? sanitized : "\(parentPath)/\(sanitized)"
        let targetURL = docsURL.appendingPathComponent(relPath, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: targetURL.path) else {
            errorMessage = "A folder named \"\(sanitized)\" already exists."
            return nil
        }

        do {
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
            loadLocalFiles()
            statusMessage = "Created folder \"\(sanitized)\""
            return folders.first(where: { $0.relativePath == relPath })
        } catch {
            errorMessage = "Could not create folder: \(error.localizedDescription)"
            return nil
        }
    }

    func renameFolder(_ folder: LocalFolder, to rawName: String) {
        let sanitized = sanitizeName(rawName)
        guard !sanitized.isEmpty else {
            errorMessage = "Please enter a valid folder name."
            return
        }
        guard sanitized != folder.name else { return }

        let parent = folder.parentRelativePath
        let newRelPath = parent.isEmpty ? sanitized : "\(parent)/\(sanitized)"
        let destURL = docsURL.appendingPathComponent(newRelPath, isDirectory: true)
        let isCaseOnlyRename = folder.name.lowercased() == sanitized.lowercased()
        if !isCaseOnlyRename, FileManager.default.fileExists(atPath: destURL.path) {
            errorMessage = "A folder named \"\(sanitized)\" already exists."
            return
        }

        do {
            if isCaseOnlyRename {
                let tempURL = folder.folderURL.deletingLastPathComponent().appendingPathComponent(".rename_\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.moveItem(at: folder.folderURL, to: tempURL)
                try FileManager.default.moveItem(at: tempURL, to: destURL)
            } else {
                try FileManager.default.moveItem(at: folder.folderURL, to: destURL)
            }
            rekeyTrackedFolder(from: folder.relativePath, to: newRelPath)
            let playingPrefix = "\(folder.relativePath)/"
            if let oldRel = currentItem?.relativePath, oldRel.hasPrefix(playingPrefix) {
                let suffix = String(oldRel.dropFirst(playingPrefix.count))
                pendingRekeyedCurrentPath = "\(newRelPath)/\(suffix)"
            }
            loadLocalFiles()
            statusMessage = "Renamed folder to \"\(sanitized)\""
        } catch {
            errorMessage = "Rename folder failed: \(error.localizedDescription)"
        }
    }

    func deleteFolder(_ folder: LocalFolder) {
        let prefix = "\(folder.relativePath)/"
        if currentItem?.relativePath.hasPrefix(prefix) == true {
            stop()
        }
        do {
            try FileManager.default.removeItem(at: folder.folderURL)
            removeTrackedPaths { $0 == folder.relativePath || $0.hasPrefix(prefix) }
            loadLocalFiles()
            statusMessage = "Deleted folder \"\(folder.name)\""
        } catch {
            errorMessage = "Could not delete folder: \(error.localizedDescription)"
        }
    }

    func moveItem(_ item: MediaItem, toFolder targetFolderPath: String) {
        guard item.folderRelativePath != targetFolderPath else { return }
        let destURL = uniqueDestinationURL(for: item.fileName, inFolder: targetFolderPath)
        let newRelPath = targetFolderPath.isEmpty ? destURL.lastPathComponent : "\(targetFolderPath)/\(destURL.lastPathComponent)"

        do {
            try FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: item.fileURL, to: destURL)
            rekeyTrackedPath(from: item.relativePath, to: newRelPath)
            if currentItem?.relativePath == item.relativePath {
                pendingRekeyedCurrentPath = newRelPath
            }
            loadLocalFiles()
            statusMessage = targetFolderPath.isEmpty ? "Moved to Root" : "Moved to \(targetFolderPath)"
        } catch {
            errorMessage = "Move failed: \(error.localizedDescription)"
        }
    }

    func moveItems(_ targetItems: [MediaItem], toFolder targetFolder: String) {
        let movable = targetItems.filter { $0.folderRelativePath != targetFolder }
        guard !movable.isEmpty else { return }
        var movedCount = 0
        var lastError: String?
        for item in movable {
            let destURL = uniqueDestinationURL(for: item.fileName, inFolder: targetFolder)
            let newRelPath = targetFolder.isEmpty ? destURL.lastPathComponent : "\(targetFolder)/\(destURL.lastPathComponent)"
            do {
                try FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: item.fileURL, to: destURL)
                rekeyTrackedPath(from: item.relativePath, to: newRelPath)
                if currentItem?.relativePath == item.relativePath {
                    pendingRekeyedCurrentPath = newRelPath
                }
                movedCount += 1
            } catch {
                lastError = error.localizedDescription
            }
        }
        if movedCount > 0 {
            loadLocalFiles()
            let destLabel = targetFolder.isEmpty ? "Root" : targetFolder
            statusMessage = movedCount == 1 ? "Moved to \(destLabel)" : "Moved \(movedCount) items to \(destLabel)"
        }
        if let lastError {
            errorMessage = "Move failed: \(lastError)"
        }
    }

    func moveOtherFile(_ file: LocalFile, toFolder targetFolderPath: String) {
        guard file.folderRelativePath != targetFolderPath else { return }
        let destURL = uniqueDestinationURL(for: file.fileName, inFolder: targetFolderPath)
        let newRelPath = targetFolderPath.isEmpty ? destURL.lastPathComponent : "\(targetFolderPath)/\(destURL.lastPathComponent)"

        do {
            try FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: file.fileURL, to: destURL)
            if let oldID = existingOtherIDsByPath.removeValue(forKey: file.relativePath) {
                existingOtherIDsByPath[newRelPath] = oldID
            }
            loadLocalFiles()
            statusMessage = targetFolderPath.isEmpty ? "Moved to Root" : "Moved to \(targetFolderPath)"
        } catch {
            errorMessage = "Move failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Playlists

    enum PlaylistIntentOutcome {
        case playing(name: String, count: Int)
        case empty(name: String)
        case notFound
    }

    private func ensureItemsByPath() {
        if itemsByPathValid && itemsByPath.count == items.count { return }
        var byPath: [String: MediaItem] = [:]
        byPath.reserveCapacity(items.count)
        for item in items where byPath[item.relativePath] == nil {
            byPath[item.relativePath] = item
        }
        itemsByPath = byPath
        itemsByPathValid = true
    }

    private func mutateItemInPlace(at index: Int, _ body: (inout MediaItem) -> Void) {
        let wasByPathValid = itemsByPathValid
        let wasFileNameValid = fileNameIndexValid
        let wasVideoIDValid = videoIDIndexValid
        let wasPlaylistValid = playlistMembershipCacheValid
        body(&items[index])
        let updated = items[index]
        itemsByPath[updated.relativePath] = updated
        if wasFileNameValid && !duplicateFileNamesCache.contains(updated.fileName) {
            uniqueItemsByFileName[updated.fileName] = updated
        }
        itemsByPathValid = wasByPathValid
        fileNameIndexValid = wasFileNameValid
        videoIDIndexValid = wasVideoIDValid
        playlistMembershipCacheValid = wasPlaylistValid
    }

    private func ensureFileNameLookupIndex() {
        if fileNameIndexValid && itemsByPathValid && itemsByPath.count == items.count { return }
        var byPath: [String: MediaItem] = [:]
        byPath.reserveCapacity(items.count)
        var counts: [String: Int] = [:]
        counts.reserveCapacity(items.count)
        for item in items {
            if byPath[item.relativePath] == nil {
                byPath[item.relativePath] = item
            }
            counts[item.fileName, default: 0] += 1
        }
        let dupes = Set(counts.compactMap { $0.value > 1 ? $0.key : nil })
        var uniqueByName: [String: MediaItem] = [:]
        uniqueByName.reserveCapacity(items.count)
        for item in items where !dupes.contains(item.fileName) {
            if uniqueByName[item.fileName] == nil {
                uniqueByName[item.fileName] = item
            }
        }
        itemsByPath = byPath
        itemsByPathValid = true
        duplicateFileNamesCache = dupes
        uniqueItemsByFileName = uniqueByName
        fileNameIndexValid = true
    }

    private func duplicateLibraryFileNames() -> Set<String> {
        ensureFileNameLookupIndex()
        return duplicateFileNamesCache
    }

    private func playlistKeyMatches(_ storedKey: String, item: MediaItem, duplicateNames: Set<String>) -> Bool {
        if storedKey == item.relativePath {
            return true
        }
        if !storedKey.contains("/") && !duplicateNames.contains(item.fileName) && storedKey == item.fileName {
            return true
        }
        return false
    }

    func items(in playlist: Playlist) -> [MediaItem] {
        ensureFileNameLookupIndex()
        var seenPaths = Set<String>()
        seenPaths.reserveCapacity(playlist.itemFileNames.count)
        return playlist.itemFileNames.compactMap { key in
            guard let match = itemsByPath[key] ?? (!key.contains("/") ? uniqueItemsByFileName[key] : nil) else {
                return nil
            }
            guard seenPaths.insert(match.relativePath).inserted else { return nil }
            return match
        }
    }

    @discardableResult
    func createPlaylist(name: String, initialPaths: [String] = []) -> Playlist? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Please enter a playlist name."
            return nil
        }

        var seen = Set<String>()
        let uniqueInitial = initialPaths.filter { seen.insert($0).inserted }
        let playlist = Playlist(id: UUID(), name: trimmed, itemFileNames: uniqueInitial)
        playlists.insert(playlist, at: 0)
        savePlaylists()
        PlaylistTimeMachineService.shared.recordSnapshot(
            for: playlist,
            items: items,
            metadataByPath: customMetadataByPath,
            trigger: .baseline,
            summary: "Created playlist (\(playlist.itemFileNames.count) \(playlist.itemFileNames.count == 1 ? "track" : "tracks"))"
        )
        statusMessage = "Created playlist \"\(trimmed)\""
        return playlist
    }

    func deletePlaylist(_ playlist: Playlist) {
        let livePlaylist = playlists.first(where: { $0.id == playlist.id }) ?? playlist
        let liveCount = items(in: livePlaylist).count
        PlaylistTimeMachineService.shared.recordSnapshot(
            for: livePlaylist,
            items: items,
            metadataByPath: customMetadataByPath,
            trigger: .beforeDelete,
            summary: "Before deleting \"\(livePlaylist.name)\" (\(liveCount) \(liveCount == 1 ? "track" : "tracks"))",
            isPinned: true
        )
        if activePlaylistID == playlist.id {
            activePlaylistID = nil
        }
        if lastPlaylistID == playlist.id {
            lastPlaylistID = nil
            saveLibraryState()
        }
        let targetKey = "musicplayer.targetDownloadPlaylistID"
        if UserDefaults.standard.string(forKey: targetKey) == playlist.id.uuidString {
            UserDefaults.standard.removeObject(forKey: targetKey)
        }
        if let coverFile = playlist.customCoverFileName {
            try? FileManager.default.removeItem(at: coversDirectoryURL.appendingPathComponent(coverFile))
        }
        playlistCovers.removeValue(forKey: playlist.id)
        playlists.removeAll { $0.id == playlist.id }
        savePlaylists()
        let deletedPlaylistID = playlist.id
        let cancelActiveImportsForDeletedPlaylist: @MainActor () -> Void = {
            let matchingJobIDs = PlaylistImportManager.shared.jobs
                .filter { $0.targetPlaylistID == deletedPlaylistID && !$0.isFinished }
                .map(\.id)
            for jobID in matchingJobIDs {
                PlaylistImportManager.shared.cancelJob(id: jobID)
            }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { cancelActiveImportsForDeletedPlaylist() }
        } else {
            Task { @MainActor in cancelActiveImportsForDeletedPlaylist() }
        }
        statusMessage = "Deleted playlist \"\(playlist.name)\""
    }

    nonisolated private static func scaledCoverImage(_ image: UIImage, maxDimension: CGFloat = 800) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let ratio = maxDimension / longest
        let targetSize = CGSize(width: max(1, floor(size.width * ratio)), height: max(1, floor(size.height * ratio)))
        if let thumb = image.preparingThumbnail(of: targetSize) {
            return thumb
        }
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    func updatePlaylistCover(for playlist: Playlist, image: UIImage?, remove: Bool = false) {
        guard let index = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }

        if let oldCover = playlists[index].customCoverFileName {
            try? FileManager.default.removeItem(at: coversDirectoryURL.appendingPathComponent(oldCover))
        }

        if remove || image == nil {
            playlists[index].customCoverFileName = nil
            playlistCovers.removeValue(forKey: playlist.id)
        } else if let image {
            let scaled = Self.scaledCoverImage(image)
            if let jpeg = scaled.jpegData(compressionQuality: 0.85) {
                let fileName = "playlist_\(playlist.id.uuidString).jpg"
                try? FileManager.default.createDirectory(at: coversDirectoryURL, withIntermediateDirectories: true)
                try? jpeg.write(to: coversDirectoryURL.appendingPathComponent(fileName), options: [.atomic])
                playlists[index].customCoverFileName = fileName
                playlistCovers[playlist.id] = scaled
            }
        }

        savePlaylists()
        statusMessage = remove ? "Reset playlist cover" : "Updated playlist cover"
    }

    private func loadPlaylistCovers() {
        for playlist in playlists {
            guard let coverName = playlist.customCoverFileName,
                  let data = try? Data(contentsOf: coversDirectoryURL.appendingPathComponent(coverName)),
                  let image = UIImage(data: data) else {
                continue
            }
            playlistCovers[playlist.id] = Self.scaledCoverImage(image)
        }
    }

    func renamePlaylist(_ playlist: Playlist, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Please enter a valid playlist name."
            return
        }
        guard let index = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        PlaylistTimeMachineService.shared.ensurePreChangeCaptured(
            for: playlists[index],
            items: items,
            metadataByPath: customMetadataByPath
        )
        playlists[index].name = trimmed
        savePlaylists()
        PlaylistTimeMachineService.shared.recordSnapshot(
            for: playlists[index],
            items: items,
            metadataByPath: customMetadataByPath,
            trigger: .renamed,
            summary: "Renamed to \"\(trimmed)\""
        )
        statusMessage = "Renamed playlist to \"\(trimmed)\""
    }

    func renamePlaylistSilently(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].name = trimmed
        savePlaylists()
    }

    private func cachedPlaylistMembership(for playlist: Playlist) -> (resolvedPaths: Set<String>, bareKeys: Set<String>) {
        if !playlistMembershipCacheValid {
            playlistMembershipByID.removeAll(keepingCapacity: true)
            playlistMembershipCacheValid = true
        }
        let count = playlist.itemFileNames.count
        let first = playlist.itemFileNames.first
        let last = playlist.itemFileNames.last
        if let cached = playlistMembershipByID[playlist.id],
           cached.count == count,
           cached.first == first,
           cached.last == last {
            return (cached.resolvedPaths, cached.bareKeys)
        }
        ensureFileNameLookupIndex()
        var resolvedPaths = Set<String>()
        resolvedPaths.reserveCapacity(count)
        var bareKeys = Set<String>()
        for key in playlist.itemFileNames {
            resolvedPaths.insert(key)
            if !key.contains("/") {
                bareKeys.insert(key)
                if let match = uniqueItemsByFileName[key] {
                    resolvedPaths.insert(match.relativePath)
                }
            } else if let match = itemsByPath[key] {
                resolvedPaths.insert(match.relativePath)
            }
        }
        playlistMembershipByID[playlist.id] = (count, first, last, resolvedPaths, bareKeys)
        return (resolvedPaths, bareKeys)
    }

    func playlistContains(_ item: MediaItem, in playlist: Playlist) -> Bool {
        guard !playlist.itemFileNames.isEmpty else { return false }
        let membership = cachedPlaylistMembership(for: playlist)
        if membership.resolvedPaths.contains(item.relativePath) {
            return true
        }
        if !membership.bareKeys.isEmpty && membership.bareKeys.contains(item.fileName) {
            ensureFileNameLookupIndex()
            return !duplicateFileNamesCache.contains(item.fileName)
        }
        return false
    }

    func add(_ item: MediaItem, to playlist: Playlist) {
        guard let index = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        if !playlistContains(item, in: playlists[index]) {
            PlaylistTimeMachineService.shared.ensurePreChangeCaptured(
                for: playlists[index],
                items: items,
                metadataByPath: customMetadataByPath
            )
            playlists[index].itemFileNames.append(item.relativePath)
            savePlaylists()
            PlaylistTimeMachineService.shared.recordSnapshot(
                for: playlists[index],
                items: items,
                metadataByPath: customMetadataByPath,
                trigger: .tracksAdded,
                summary: "Added \"\(item.displayTitle)\""
            )
            statusMessage = "Added to \"\(playlist.name)\""
        } else {
            statusMessage = "Already in \"\(playlist.name)\""
        }
    }

    func add(_ newItems: [MediaItem], to playlist: Playlist) {
        guard !newItems.isEmpty,
              let index = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        let duplicateNames = duplicateLibraryFileNames()
        var existingKeys = Set(playlists[index].itemFileNames)
        var toAppend: [MediaItem] = []
        toAppend.reserveCapacity(newItems.count)
        for item in newItems {
            if existingKeys.contains(item.relativePath) { continue }
            if !duplicateNames.contains(item.fileName), existingKeys.contains(item.fileName) {
                continue
            }
            existingKeys.insert(item.relativePath)
            toAppend.append(item)
        }
        guard !toAppend.isEmpty else {
            statusMessage = "Already in \"\(playlist.name)\""
            return
        }
        PlaylistTimeMachineService.shared.ensurePreChangeCaptured(
            for: playlists[index],
            items: items,
            metadataByPath: customMetadataByPath
        )
        playlists[index].itemFileNames.append(contentsOf: toAppend.map(\.relativePath))
        savePlaylists()
        let summary = toAppend.count == 1
            ? "Added \"\(toAppend[0].displayTitle)\""
            : "Added \(toAppend.count) tracks"
        PlaylistTimeMachineService.shared.recordSnapshot(
            for: playlists[index],
            items: items,
            metadataByPath: customMetadataByPath,
            trigger: .tracksAdded,
            summary: summary
        )
        statusMessage = toAppend.count == 1
            ? "Added to \"\(playlist.name)\""
            : "Added \(toAppend.count) tracks to \"\(playlist.name)\""
    }

    func remove(_ item: MediaItem, from playlist: Playlist) {
        guard let index = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        let duplicateNames = duplicateLibraryFileNames()
        guard playlists[index].itemFileNames.contains(where: { playlistKeyMatches($0, item: item, duplicateNames: duplicateNames) }) else {
            return
        }
        PlaylistTimeMachineService.shared.ensurePreChangeCaptured(
            for: playlists[index],
            items: items,
            metadataByPath: customMetadataByPath
        )
        let before = playlists[index].itemFileNames.count
        playlists[index].itemFileNames.removeAll { playlistKeyMatches($0, item: item, duplicateNames: duplicateNames) }
        if playlists[index].itemFileNames.count != before {
            savePlaylists()
            PlaylistTimeMachineService.shared.recordSnapshot(
                for: playlists[index],
                items: items,
                metadataByPath: customMetadataByPath,
                trigger: .tracksRemoved,
                summary: "Removed \"\(item.displayTitle)\""
            )
            statusMessage = "Removed from \"\(playlist.name)\""
        }
    }

    func removeItems(at offsets: IndexSet, from playlist: Playlist) {
        guard let index = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        let resolved = items(in: playlists[index])
        let duplicateNames = duplicateLibraryFileNames()
        let victims = offsets.compactMap { resolved.indices.contains($0) ? resolved[$0] : nil }
        guard !victims.isEmpty else { return }
        PlaylistTimeMachineService.shared.ensurePreChangeCaptured(
            for: playlists[index],
            items: items,
            metadataByPath: customMetadataByPath
        )
        playlists[index].itemFileNames.removeAll { key in
            victims.contains { playlistKeyMatches(key, item: $0, duplicateNames: duplicateNames) }
        }
        savePlaylists()
        let victimSummary = victims.count == 1 ? "\"\(victims[0].displayTitle)\"" : "\(victims.count) tracks"
        PlaylistTimeMachineService.shared.recordSnapshot(
            for: playlists[index],
            items: items,
            metadataByPath: customMetadataByPath,
            trigger: .tracksRemoved,
            summary: "Removed \(victimSummary)"
        )
    }

    func moveItems(from source: IndexSet, to destination: Int, in playlist: Playlist) {
        guard let index = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        ensureFileNameLookupIndex()
        let existingKeys = playlists[index].itemFileNames
        var resolvedIndices: [Int] = []
        var resolvedPaths: [String] = []
        var seenResolved = Set<String>()
        var duplicateEntryIndices = Set<Int>()
        for (entryIdx, key) in existingKeys.enumerated() {
            if let match = itemsByPath[key] ?? (!key.contains("/") ? uniqueItemsByFileName[key] : nil) {
                if seenResolved.insert(match.relativePath).inserted {
                    resolvedIndices.append(entryIdx)
                    resolvedPaths.append(match.relativePath)
                } else {
                    duplicateEntryIndices.insert(entryIdx)
                }
            }
        }
        guard !resolvedPaths.isEmpty else { return }
        PlaylistTimeMachineService.shared.ensurePreChangeCaptured(
            for: playlists[index],
            items: items,
            metadataByPath: customMetadataByPath
        )
        resolvedPaths.move(fromOffsets: source, toOffset: destination)
        var updatedEntries = existingKeys
        for (slot, entryIdx) in resolvedIndices.enumerated() {
            updatedEntries[entryIdx] = resolvedPaths[slot]
        }
        if !duplicateEntryIndices.isEmpty {
            updatedEntries = updatedEntries.enumerated().compactMap { duplicateEntryIndices.contains($0.offset) ? nil : $0.element }
        }
        playlists[index].itemFileNames = updatedEntries
        savePlaylists()
        PlaylistTimeMachineService.shared.recordSnapshot(
            for: playlists[index],
            items: items,
            metadataByPath: customMetadataByPath,
            trigger: .reordered,
            summary: "Reordered \(resolvedPaths.count) tracks"
        )
    }

    // MARK: - Fast Batch Playlist Import (No O(N^2) Scans on 5,000+ Tracks)

    func existingMediaMapByVideoID() -> [String: MediaItem] {
        let byPath = Dictionary(items.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        var map: [String: MediaItem] = [:]
        map.reserveCapacity(customMetadataByPath.count)
        for (relPath, meta) in customMetadataByPath {
            guard let vid = meta.sourceVideoID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !vid.isEmpty,
                  let item = byPath[relPath],
                  Self.canStandIn(path: relPath, entry: meta) else {
                continue
            }
            if map[vid] == nil || Self.confirmedVideoID(in: meta) != nil {
                map[vid] = item
            }
        }
        return map
    }

    private func rebuildMediaLookupIndexes() {
        fileNameIndexValid = false
        playlistMembershipCacheValid = false
        itemsByPath = Dictionary(items.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        itemsByPathValid = true
        var vidIndex: [String: String] = [:]
        vidIndex.reserveCapacity(customMetadataByPath.count)
        for (relPath, meta) in customMetadataByPath {
            if let cleanVID = meta.sourceVideoID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !cleanVID.isEmpty,
               itemsByPath[relPath] != nil,
               Self.canStandIn(path: relPath, entry: meta),
               vidIndex[cleanVID] == nil || Self.confirmedVideoID(in: meta) != nil {
                vidIndex[cleanVID] = relPath
            }
        }
        videoIDToRelativePath = vidIndex
        videoIDIndexValid = true
    }

    func isPlayableCachedMediaItem(_ match: MediaItem) -> Bool {
        let ext = match.fileExtension.lowercased()
        let url = match.fileURL
        let path = url.path
        var st = stat()
        guard Darwin.stat(path, &st) == 0 else {
            invalidatePlayabilityCache(forPath: match.relativePath)
            return false
        }
        if ext == "movpkg" {
            return true
        }
        let diskSize = Int64(st.st_size)
        let mtimeSec = st.st_mtimespec.tv_sec
        let mtimeNsec = st.st_mtimespec.tv_nsec
        guard diskSize > 0 else {
            playabilityCacheLock.lock()
            playabilityCache[match.relativePath] = (fileSize: 0, mtimeSec: mtimeSec, mtimeNsec: mtimeNsec, isPlayable: false)
            playabilityCacheLock.unlock()
            return false
        }
        playabilityCacheLock.lock()
        if let cached = playabilityCache[match.relativePath],
           cached.fileSize == diskSize,
           cached.mtimeSec == mtimeSec,
           cached.mtimeNsec == mtimeNsec {
            playabilityCacheLock.unlock()
            return cached.isPlayable
        }
        playabilityCacheLock.unlock()

        let playable: Bool = {
            guard let fh = try? FileHandle(forReadingFrom: url) else {
                return false
            }
            defer { try? fh.close() }
            guard let head = try? fh.read(upToCount: 512),
                  !head.isEmpty else {
                return false
            }
            if WebMediaDownloader.isInvalidMediaPayloadHeader(head) {
                return false
            }
            // For real ISO-BMFF containers (beginning with an `ftyp` atom), verify top-level MP4 boxes aren't truncated.
            if ["m4a", "m4b", "mp4", "m4v", "mov"].contains(ext),
               head.count >= 8,
               head[4] == 0x66, head[5] == 0x74, head[6] == 0x79, head[7] == 0x70 {
                return FFmpegMediaService.isMP4BoxStructureComplete(at: url)
            }
            return true
        }()

        playabilityCacheLock.lock()
        playabilityCache[match.relativePath] = (fileSize: diskSize, mtimeSec: mtimeSec, mtimeNsec: mtimeNsec, isPlayable: playable)
        playabilityCacheLock.unlock()
        return playable
    }

    /// Strict offline library lookup matching by verified `videoID` first, then exact core title + compatible artist
    /// + duration sanity + on-disk playability check (never substring or title-only collisions).
    func findVerifiedLocalMatch(
        title: String,
        artist: String?,
        expectedDuration: Double? = nil,
        videoID: String? = nil,
        excluding excludedPaths: Set<String> = [],
        in candidates: [MediaItem]? = nil
    ) -> MediaItem? {
        if let vid = videoID?.trimmingCharacters(in: .whitespacesAndNewlines), !vid.isEmpty,
           let byVID = existingMediaItem(forVideoID: vid),
           !excludedPaths.contains(byVID.relativePath) {
            return byVID
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return nil }
        for candidate in candidates ?? items where !excludedPaths.contains(candidate.relativePath) {
            guard ArtistDatabase.matchesOfflineCatalogTrack(
                itemTitle: candidate.displayTitle,
                itemArtist: candidate.artist,
                itemFileName: candidate.name,
                targetTitle: cleanTitle,
                targetArtist: artist
            ) else {
                continue
            }
            guard isPlayableCachedMediaItem(candidate) else { continue }
            if let expected = expectedDuration, expected > 45.0,
               let localDur = candidate.durationSeconds ?? durationsByPath[candidate.relativePath],
               localDur > 0 {
                if expected >= 60.0 && localDur <= 35.0 { continue }
                if expected < 420.0 && localDur < expected * 0.65 { continue }
                if localDur > expected * 1.50 && (localDur - expected) > 25.0 { continue }
            }
            return candidate
        }
        return nil
    }

    func existingMediaItem(forVideoID videoID: String) -> MediaItem? {
        let cleanID = videoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { return nil }
        if !videoIDIndexValid || itemsByPath.count != items.count {
            rebuildMediaLookupIndexes()
        }
        guard let relPath = videoIDToRelativePath[cleanID] else {
            return nil
        }
        if customMetadataByPath[relPath]?.sourceVideoID?.trimmingCharacters(in: .whitespacesAndNewlines) == cleanID,
           let match = itemsByPath[relPath],
           isPlayableCachedMediaItem(match) {
            return match
        }
        // Self-heal only when a cached positive entry became stale out-of-band.
        rebuildMediaLookupIndexes()
        guard let refreshedPath = videoIDToRelativePath[cleanID],
              customMetadataByPath[refreshedPath]?.sourceVideoID?.trimmingCharacters(in: .whitespacesAndNewlines) == cleanID,
              let refreshedMatch = itemsByPath[refreshedPath],
              isPlayableCachedMediaItem(refreshedMatch) else {
            return nil
        }
        return refreshedMatch
    }

    private func recordPlaylistAddition(
        _ newItem: MediaItem,
        relativePath relPath: String,
        at playlistIndex: Int,
        appendToPlaylist: Bool,
        flushState: Bool
    ) -> Bool {
        guard !playlistContains(newItem, in: playlists[playlistIndex]) else { return false }
        let targetPlaylist = playlists[playlistIndex]
        if flushState || capturedImportPlaylistBaselines.insert(targetPlaylist.id).inserted {
            PlaylistTimeMachineService.shared.ensurePreChangeCaptured(
                for: targetPlaylist,
                items: items,
                metadataByPath: customMetadataByPath
            )
        }
        if appendToPlaylist {
            playlists[playlistIndex].itemFileNames.append(relPath)
        } else {
            playlists[playlistIndex].itemFileNames.insert(relPath, at: 0)
        }
        if flushState {
            PlaylistTimeMachineService.shared.recordSnapshot(
                for: playlists[playlistIndex],
                items: items,
                metadataByPath: customMetadataByPath,
                trigger: .imported,
                summary: "Downloaded \"\(newItem.displayTitle)\""
            )
        }
        return true
    }

    @discardableResult
    func fastImportDownloadedFile(
        from tempURL: URL,
        preferredFileName: String,
        title: String?,
        artist: String?,
        uploaderName: String? = nil,
        releaseTags: [String]? = nil,
        durationSeconds: Double?,
        sourceVideoID: String?,
        playlistID: UUID?,
        inFolder folderPath: String = "",
        appendToPlaylist: Bool = true,
        recordRecentOnSuccess: Bool = false,
        autoAddTargetPlaylist: Bool = false,
        enqueueSongID: Bool = false,
        flushState: Bool = false,
        isVerifiedCatalogMetadata: Bool = false,
        alreadyValidatedDuration: Double? = nil
    ) -> MediaItem? {
        let cleanBase = sanitizeName((preferredFileName as NSString).deletingPathExtension)
        let ext = (preferredFileName as NSString).pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerExt = ext.lowercased()
        let nonErrorCheckExts: Set<String> = ["m3u8", "movpkg", "jpg", "jpeg", "png", "heic", "webp", "gif"]
        var isRealMP4Container = false
        if !nonErrorCheckExts.contains(lowerExt) {
            let srcSize = (try? FileManager.default.attributesOfItem(atPath: tempURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            let looksLikeErrorPayload: Bool = {
                guard srcSize > 0 else { return true }
                guard let fh = try? FileHandle(forReadingFrom: tempURL),
                      let head = try? fh.read(upToCount: 512),
                      !head.isEmpty else { return true }
                try? fh.close()
                if ["m4a", "m4b", "mp4", "m4v", "mov"].contains(lowerExt),
                   head.count >= 8,
                   head[4] == 0x66, head[5] == 0x74, head[6] == 0x79, head[7] == 0x70 {
                    isRealMP4Container = true
                }
                return WebMediaDownloader.isInvalidMediaPayloadHeader(head)
            }()
            if looksLikeErrorPayload {
                try? FileManager.default.removeItem(at: tempURL)
                return nil
            }
            if isRealMP4Container && !FFmpegMediaService.isMP4BoxStructureComplete(at: tempURL) {
                try? FileManager.default.removeItem(at: tempURL)
                return nil
            }
        }
        let resolvedBase = cleanBase.isEmpty ? "Track_\(Int(Date().timeIntervalSince1970))" : String(cleanBase.prefix(120))
        let targetName = ext.isEmpty ? "\(resolvedBase).m4a" : "\(resolvedBase).\(ext)"
        let destURL = uniqueDestinationURL(for: targetName, inFolder: folderPath)

        do {
            try FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: tempURL, to: destURL)
            Self.ensureLockScreenReadableProtection(at: destURL)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return nil
        }

        // Probe real on-disk duration and auto-repair inflated 2x AAC .m4a headers on import so
        // bad remote hints or HE-AAC container headers never persist into library metadata.
        // Skip synchronous `@MainActor` probing when the caller already validated duration off-main.
        var effectiveDuration: Double? = {
            if let validated = alreadyValidatedDuration, validated.isFinite, validated > 0 {
                return validated
            }
            if let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 {
                return durationSeconds
            }
            return nil
        }()
        if alreadyValidatedDuration == nil,
           !nonErrorCheckExts.contains(lowerExt),
           let probed = FFmpegMediaService.probeMetadata(for: destURL) {
            if probed.hasInflatedDurationHeader, ["m4a", "m4b"].contains(lowerExt),
               let repaired = FFmpegMediaService.repairInflatedM4ADurationInPlace(url: destURL),
               repaired.isFinite, repaired > 0 {
                effectiveDuration = repaired
            } else if let actualDur = probed.durationSeconds, actualDur.isFinite, actualDur > 0 {
                effectiveDuration = actualDur
            }
        }

        let fileName = destURL.lastPathComponent
        let relPath = folderPath.isEmpty ? fileName : "\(folderPath)/\(fileName)"
        let fileSize = (try? destURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        lastPlayedAtByPath[relPath] = Date()

        let rawTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = rawTitle.map {
            $0.replacingOccurrences(of: #"(?i)#shorts\b"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let cleanedArtistCandidate = artist?
            .replacingOccurrences(of: #"(?i)\s*-\s*topic$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let artistWasChannel: Bool = {
            guard !isVerifiedCatalogMetadata, let a = cleanedArtistCandidate, !a.isEmpty else { return false }
            return ArtistDatabase.looksLikeUploaderChannel(a)
        }()
        let cleanArtist: String? = {
            guard let a = cleanedArtistCandidate, !a.isEmpty,
                  !ArtistDatabase.isUnknownArtistPlaceholder(a),
                  !ArtistDatabase.isJunkArtistString(a),
                  !artistWasChannel else { return nil }
            return ArtistDatabase.canonicalizeYouTubeArtist(a)
        }()
        let cleanUploader = uploaderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedUploader = (cleanUploader?.isEmpty == false)
            ? cleanUploader
            : (artistWasChannel ? cleanedArtistCandidate : nil)
        let cleanTags = releaseTags?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let resolvedTags = (cleanTags?.isEmpty == false) ? cleanTags : nil
        let cleanVID = sourceVideoID?.trimmingCharacters(in: .whitespacesAndNewlines)

        var entry = customMetadataByPath[relPath] ?? CustomTrackMetadata()
        if let cleanTitle, !cleanTitle.isEmpty { entry.title = cleanTitle }
        if let cleanArtist, !cleanArtist.isEmpty { entry.artist = cleanArtist }
        if let resolvedUploader { entry.uploaderName = resolvedUploader }
        if let resolvedTags { entry.releaseTags = resolvedTags }
        if let cleanVID, !cleanVID.isEmpty {
            entry.sourceVideoID = cleanVID
            entry.downloadedVideoID = cleanVID
        }
        if isVerifiedCatalogMetadata {
            entry.metadataVerifiedByCatalog = true
            if let cleanArtist, !cleanArtist.isEmpty {
                entry.isArtistVerified = true
                entry.verifiedArtist = cleanArtist
            }
            entry.aiAnalysisCompleted = true
        }
        let autoIDEnabled = (UserDefaults.standard.object(forKey: SongIdentificationService.enabledDefaultsKey) as? Bool) ?? true
        let isHLSExt = ["m3u8", "movpkg"].contains(ext.lowercased())
        if !isVerifiedCatalogMetadata && autoIDEnabled && !isHLSExt && entry.aiAnalysisCompleted != true {
            entry.aiAnalysisCompleted = false
        }
        customMetadataByPath[relPath] = entry

        if let effectiveDuration, effectiveDuration.isFinite, effectiveDuration > 0 {
            durationsByPath[relPath] = effectiveDuration
        }

        let newItem = MediaItem(
            id: UUID(),
            name: (fileName as NSString).deletingPathExtension,
            fileName: fileName,
            relativePath: relPath,
            fileSize: fileSize,
            dateAdded: .now,
            durationSeconds: effectiveDuration,
            metadataTitle: (cleanTitle?.isEmpty == false ? cleanTitle : nil),
            artist: (cleanArtist?.isEmpty == false ? cleanArtist : nil),
            uploaderName: resolvedUploader,
            releaseTags: resolvedTags
        )
        existingIDsByPath[relPath] = newItem.id
        if let cleanTitle, !cleanTitle.isEmpty { titlesByPath[relPath] = cleanTitle }
        if let cleanArtist, !cleanArtist.isEmpty { artistsByPath[relPath] = cleanArtist }
        let wasItemsByPathValid = itemsByPathValid
        let wasVideoIDValid = videoIDIndexValid
        items.insert(newItem, at: 0)
        itemsByPath[relPath] = newItem
        if wasItemsByPathValid && itemsByPath.count == items.count {
            itemsByPathValid = true
        }
        invalidatePlayabilityCache(forPath: relPath)
        moveStreamLike(to: newItem)
        fileNameIndexValid = false
        if wasVideoIDValid {
            if let cleanVID, !cleanVID.isEmpty,
               videoIDToRelativePath[cleanVID].map({ confirmedVideoID(forPath: $0) == nil }) ?? true {
                videoIDToRelativePath[cleanVID] = relPath
            }
            videoIDIndexValid = true
        }

        if !folderPath.isEmpty {
            if let existingFolderIdx = folders.firstIndex(where: { $0.relativePath == folderPath }) {
                folders[existingFolderIdx].itemCount += 1
                folders[existingFolderIdx].dateModified = .now
            } else {
                let folderName = (folderPath as NSString).lastPathComponent
                let folderID = existingFolderIDsByPath[folderPath] ?? UUID()
                existingFolderIDsByPath[folderPath] = folderID
                folders.append(
                    LocalFolder(
                        id: folderID,
                        name: folderName,
                        relativePath: folderPath,
                        itemCount: 1
                    )
                )
                folders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
        }

        if recordRecentOnSuccess,
           !didUserClearQueueThisSession,
           activePlaylistID == nil,
           activeOfflineScope == nil,
           externalQueueNextHandler == nil,
           !DiscoverQueueService.isPlayingFromDiscoverQueueSync,
           !upNextPaths.contains(relPath),
           currentItem?.relativePath != relPath,
           !wasJustStreamed(videoID: cleanVID) {
            upNextPaths.append(relPath)
        }

        var playlistsDirty = false
        if let playlistID, let pIdx = playlists.firstIndex(where: { $0.id == playlistID }) {
            if recordPlaylistAddition(
                newItem,
                relativePath: relPath,
                at: pIdx,
                appendToPlaylist: appendToPlaylist,
                flushState: flushState
            ) {
                playlistsDirty = true
            }
            if recordRecentOnSuccess || autoAddTargetPlaylist {
                statusMessage = "Saved to \(playlists[pIdx].name): \(newItem.displayTitle)"
            }
        } else {
            if recordRecentOnSuccess {
                recentPaths.removeAll { $0 == relPath }
                recentPaths.insert(relPath, at: 0)
                if recentPaths.count > 2000 {
                    recentPaths = Array(recentPaths.prefix(2000))
                }
            }
            if autoAddTargetPlaylist,
               AppSettings.isAutoAddDownloadsToPlaylistEnabled,
               let configuredID = AppSettings.storedTargetDownloadPlaylistID,
               let pIdx = playlists.firstIndex(where: { $0.id == configuredID }) {
                if recordPlaylistAddition(
                    newItem,
                    relativePath: relPath,
                    at: pIdx,
                    appendToPlaylist: false,
                    flushState: flushState
                ) {
                    playlistsDirty = true
                }
                statusMessage = "Saved to Files & \(playlists[pIdx].name): \(newItem.displayTitle)"
            } else if recordRecentOnSuccess || autoAddTargetPlaylist {
                statusMessage = "Saved to Files & Last Played: \(newItem.displayTitle)"
            }
        }

        if enqueueSongID && !isHLSExt {
            Task { @MainActor in
                SongIdentificationService.shared.enqueue(
                    newItem,
                    hintTitle: newItem.displayTitle,
                    hintArtist: newItem.artist ?? "",
                    sourceVideoID: cleanVID ?? customMetadataByPath[newItem.relativePath]?.sourceVideoID,
                    sourcePlatform: nil,
                    jobID: nil
                )
            }
        }
        // During batch playlist imports (flushState == false), avoid launching 70+ simultaneous
        // fallback thumbnail downloads & MainActor thumbnail mutations at once; visible rows load
        // artwork lazily on demand via ensureThumbnailLoaded(for:).
        if flushState, let cleanVID, !cleanVID.isEmpty, customMetadataByPath[relPath]?.coverFileName == nil {
            let capturedPath = relPath
            Task(priority: .utility) { @MainActor [weak self] in
                guard let self,
                      self.customMetadataByPath[capturedPath]?.coverFileName == nil,
                      !self.failedYouTubeThumbnailIDs.contains(cleanVID) else { return }
                if let ytImg = await Self.fetchYouTubeFallbackArtwork(videoID: cleanVID) {
                    if self.customMetadataByPath[capturedPath]?.coverFileName == nil {
                        self.persistCoverImage(ytImg, forPath: capturedPath, maxDimension: 480)
                    }
                } else {
                    self.failedYouTubeThumbnailIDs.insert(cleanVID)
                }
            }
        }

        if flushState {
            saveLibraryState()
            if playlistsDirty {
                savePlaylists()
            }
        }
        return newItem
    }

    @discardableResult
    func addExistingItemsToPlaylistFast(
        _ itemsToAdd: [MediaItem],
        playlistID: UUID,
        flushState: Bool = false
    ) -> Int {
        guard !itemsToAdd.isEmpty,
              let pIdx = playlists.firstIndex(where: { $0.id == playlistID }) else { return 0 }
        let duplicateNames = duplicateLibraryFileNames()
        var existingKeys = Set(playlists[pIdx].itemFileNames)
        var added = 0
        for item in itemsToAdd {
            if existingKeys.contains(item.relativePath) { continue }
            if !duplicateNames.contains(item.fileName), existingKeys.contains(item.fileName) {
                continue
            }
            playlists[pIdx].itemFileNames.append(item.relativePath)
            existingKeys.insert(item.relativePath)
            added += 1
        }
        if added > 0 && flushState {
            savePlaylists()
        }
        return added
    }

    @discardableResult
    func addExistingItemToPlaylistFast(
        _ item: MediaItem,
        playlistID: UUID,
        flushState: Bool = false
    ) -> Bool {
        addExistingItemsToPlaylistFast([item], playlistID: playlistID, flushState: flushState) > 0
    }

    /// Moves a song an import just added to the end of a playlist up to before the first of the `later` songs, so
    /// the playlist keeps the order of the one it was imported from, whichever download finishes first.
    func moveImportedSong(_ path: String, beforeFirstOf later: Set<String>, inPlaylist playlistID: UUID) {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        let ordered = Self.playlistOrder(playlists[index].itemFileNames, moving: path, beforeFirstOf: later)
        if ordered != playlists[index].itemFileNames { playlists[index].itemFileNames = ordered }
    }

    nonisolated static func playlistOrder(_ entries: [String], moving path: String, beforeFirstOf later: Set<String>) -> [String] {
        guard let from = entries.lastIndex(of: path),
              let to = entries.firstIndex(where: { later.contains($0) }), to < from else { return entries }
        var ordered = entries
        ordered.insert(ordered.remove(at: from), at: to)
        return ordered
    }

    func flushBatchPlaylistImport(
        playlistID: UUID?,
        summary: String?,
        reloadLibrary: Bool = false
    ) {
        saveLibraryState()
        savePlaylists(updateSiriShortcuts: reloadLibrary)
        if reloadLibrary {
            loadLocalFiles()
            capturedImportPlaylistBaselines.removeAll()
        } else if playlistID == nil {
            capturedImportPlaylistBaselines.removeAll()
        }
        // Only record a Time-Machine snapshot when the import pauses or finishes (reloadLibrary == true),
        // never every 10 tracks mid-import while the user is scrolling and playing music.
        if reloadLibrary,
           let playlistID,
           let playlist = playlists.first(where: { $0.id == playlistID }) {
            let label = (summary?.isEmpty == false)
                ? summary!
                : "Imported tracks (\(playlist.itemFileNames.count) total)"
            PlaylistTimeMachineService.shared.recordSnapshot(
                for: playlist,
                items: items,
                metadataByPath: customMetadataByPath,
                trigger: .imported,
                summary: label
            )
        }
    }

    // MARK: - Playlist Time-Machine Restore

    @discardableResult
    func restoreDeletedSongs(
        tracksToRestore: [(track: PlaylistSnapshotTrack, item: MediaItem)],
        snapshotTracks: [PlaylistSnapshotTrack],
        into playlistID: UUID,
        summary: String? = nil
    ) -> Int {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return 0 }
        let newAdditions = tracksToRestore.filter { !playlistContains($0.item, in: playlists[index]) }
        guard !newAdditions.isEmpty else {
            statusMessage = "All selected tracks are already in \"\(playlists[index].name)\""
            return 0
        }

        let backupLabel = "Before restoring \(newAdditions.count) \(newAdditions.count == 1 ? "song" : "songs")"
        PlaylistTimeMachineService.shared.recordSnapshot(
            for: playlists[index],
            items: items,
            metadataByPath: customMetadataByPath,
            trigger: .beforeRestore,
            summary: backupLabel
        )

        var paths = playlists[index].itemFileNames
        var addedCount = 0
        for (snapTrack, item) in newAdditions {
            if paths.contains(item.relativePath) { continue }
            insertPathPreservingOrder(
                item.relativePath,
                snapshotKey: snapTrack.key,
                snapshotTracks: snapshotTracks,
                into: &paths
            )
            addedCount += 1
        }

        playlists[index].itemFileNames = paths
        savePlaylists()

        let finalSummary = summary ?? "Restored \(addedCount) \(addedCount == 1 ? "song" : "songs") from Time-Machine"
        PlaylistTimeMachineService.shared.recordSnapshot(
            for: playlists[index],
            items: items,
            metadataByPath: customMetadataByPath,
            trigger: .restored,
            summary: finalSummary
        )
        statusMessage = "Restored \(addedCount) \(addedCount == 1 ? "song" : "songs") to \"\(playlists[index].name)\""
        return addedCount
    }

    @discardableResult
    func restoreSingleTrackFromTimeMachine(
        _ item: MediaItem,
        snapshotTrack: PlaylistSnapshotTrack?,
        snapshotTracks: [PlaylistSnapshotTrack],
        into playlistID: UUID,
        summary: String? = nil
    ) -> Bool {
        let track = snapshotTrack ?? PlaylistSnapshotTrack(
            key: item.relativePath,
            fileName: item.fileName,
            displayTitle: item.displayTitle,
            artist: item.artist,
            durationSeconds: item.durationSeconds,
            sourceVideoID: customMetadataByPath[item.relativePath]?.sourceVideoID,
            isVideo: item.isVideo
        )
        return restoreDeletedSongs(
            tracksToRestore: [(track, item)],
            snapshotTracks: snapshotTracks,
            into: playlistID,
            summary: summary ?? "Restored \"\(item.displayTitle)\""
        ) > 0
    }

    @discardableResult
    func revertPlaylist(
        _ playlistID: UUID,
        to snapshot: PlaylistSnapshot,
        includeName: Bool = true
    ) -> (restoredCount: Int, missingCount: Int) {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else {
            return (0, snapshot.tracks.count)
        }
        let stamp = PlaylistTimeMachineService.shortDateFormatter.string(from: snapshot.createdAt)
        PlaylistTimeMachineService.shared.recordSnapshot(
            for: playlists[index],
            items: items,
            metadataByPath: customMetadataByPath,
            trigger: .beforeRestore,
            summary: "Before reverting to \(stamp)"
        )

        var resolvedPaths: [String] = []
        var seen = Set<String>()
        var missingCount = 0
        for track in snapshot.tracks {
            if let matched = PlaylistTimeMachineService.shared.resolveLibraryItem(
                for: track,
                in: items,
                metadataByPath: customMetadataByPath
            ) {
                if seen.insert(matched.relativePath).inserted {
                    resolvedPaths.append(matched.relativePath)
                }
            } else {
                missingCount += 1
            }
        }

        playlists[index].itemFileNames = resolvedPaths
        if includeName, !snapshot.playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            playlists[index].name = snapshot.playlistName
        }
        savePlaylists()

        PlaylistTimeMachineService.shared.recordSnapshot(
            for: playlists[index],
            items: items,
            metadataByPath: customMetadataByPath,
            trigger: .restored,
            summary: "Reverted to \(stamp) (\(resolvedPaths.count) tracks)"
        )

        if missingCount > 0 {
            statusMessage = "Reverted \"\(playlists[index].name)\" (\(resolvedPaths.count) tracks; \(missingCount) files missing from Library)"
        } else {
            statusMessage = "Reverted \"\(playlists[index].name)\" to \(stamp) (\(resolvedPaths.count) tracks)"
        }
        return (resolvedPaths.count, missingCount)
    }

    @discardableResult
    func restoreSnapshotAsCopy(
        _ snapshot: PlaylistSnapshot,
        customName: String? = nil
    ) -> (playlist: Playlist, missingCount: Int) {
        var resolvedPaths: [String] = []
        var seen = Set<String>()
        var missingCount = 0
        for track in snapshot.tracks {
            if let matched = PlaylistTimeMachineService.shared.resolveLibraryItem(
                for: track,
                in: items,
                metadataByPath: customMetadataByPath
            ) {
                if seen.insert(matched.relativePath).inserted {
                    resolvedPaths.append(matched.relativePath)
                }
            } else {
                missingCount += 1
            }
        }

        let stamp = PlaylistTimeMachineService.shortDateFormatter.string(from: snapshot.createdAt)
        let trimmedCustom = customName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetName = trimmedCustom.isEmpty ? "\(snapshot.playlistName) (\(stamp))" : trimmedCustom
        let created = Playlist(id: UUID(), name: targetName, itemFileNames: resolvedPaths, dateCreated: .now)
        playlists.insert(created, at: 0)
        savePlaylists()
        PlaylistTimeMachineService.shared.recordSnapshot(
            for: created,
            items: items,
            metadataByPath: customMetadataByPath,
            trigger: .restored,
            summary: "Created from snapshot (\(resolvedPaths.count) tracks)"
        )
        statusMessage = "Created copy \"\(targetName)\" (\(resolvedPaths.count) tracks)"
        return (created, missingCount)
    }

    @discardableResult
    func restoreDeletedPlaylist(from snapshot: PlaylistSnapshot) -> (playlist: Playlist, missingCount: Int) {
        if playlists.contains(where: { $0.id == snapshot.playlistID }) {
            return restoreSnapshotAsCopy(snapshot, customName: "\(snapshot.playlistName) (Recovered)")
        }

        var resolvedPaths: [String] = []
        var seen = Set<String>()
        var missingCount = 0
        for track in snapshot.tracks {
            if let matched = PlaylistTimeMachineService.shared.resolveLibraryItem(
                for: track,
                in: items,
                metadataByPath: customMetadataByPath
            ) {
                if seen.insert(matched.relativePath).inserted {
                    resolvedPaths.append(matched.relativePath)
                }
            } else {
                missingCount += 1
            }
        }

        let restored = Playlist(
            id: snapshot.playlistID,
            name: snapshot.playlistName,
            itemFileNames: resolvedPaths,
            dateCreated: .now
        )
        playlists.insert(restored, at: 0)
        savePlaylists()
        PlaylistTimeMachineService.shared.recordSnapshot(
            for: restored,
            items: items,
            metadataByPath: customMetadataByPath,
            trigger: .restored,
            summary: "Recovered deleted playlist (\(resolvedPaths.count) tracks)"
        )
        statusMessage = missingCount > 0
            ? "Recovered \"\(restored.name)\" (\(resolvedPaths.count) tracks; \(missingCount) files missing)"
            : "Recovered deleted playlist \"\(restored.name)\" (\(resolvedPaths.count) tracks)"
        return (restored, missingCount)
    }

    private func insertPathPreservingOrder(
        _ newPath: String,
        snapshotKey: String?,
        snapshotTracks: [PlaylistSnapshotTrack],
        into currentPaths: inout [String]
    ) {
        guard let snapshotKey,
              !snapshotTracks.isEmpty,
              let snapIdx = snapshotTracks.firstIndex(where: { $0.key == snapshotKey }) else {
            currentPaths.append(newPath)
            return
        }

        let duplicateNames = duplicateLibraryFileNames()
        func currentIndex(for snapTrack: PlaylistSnapshotTrack) -> Int? {
            if let direct = currentPaths.firstIndex(of: snapTrack.key) {
                return direct
            }
            if let matched = PlaylistTimeMachineService.shared.resolveLibraryItem(
                for: snapTrack,
                in: items,
                metadataByPath: customMetadataByPath
            ) {
                return currentPaths.firstIndex { playlistKeyMatches($0, item: matched, duplicateNames: duplicateNames) }
            }
            return nil
        }

        if snapIdx > 0 {
            for prevIdx in stride(from: snapIdx - 1, through: 0, by: -1) {
                if let currIdx = currentIndex(for: snapshotTracks[prevIdx]) {
                    currentPaths.insert(newPath, at: min(currIdx + 1, currentPaths.count))
                    return
                }
            }
        }

        if snapIdx + 1 < snapshotTracks.count {
            for nextIdx in (snapIdx + 1)..<snapshotTracks.count {
                if let currIdx = currentIndex(for: snapshotTracks[nextIdx]) {
                    currentPaths.insert(newPath, at: currIdx)
                    return
                }
            }
        }

        currentPaths.append(newPath)
    }

    func playPlaylist(_ playlist: Playlist, startingAt startItem: MediaItem? = nil) {
        let allItems = items(in: playlist)
        guard !allItems.isEmpty else {
            errorMessage = "Playlist \"\(playlist.name)\" has no playable files."
            return
        }
        DiscoverQueueService.syncModeForNewTrack(fromDiscoverQueue: false)
        if DiscoverQueueService.isPlayingFromDiscoverQueueSync {
            _ = DiscoverQueueService.exitDiscoverModeSync()
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if DiscoverQueueService.shared.isPlayingFromDiscoverQueue {
                    DiscoverQueueService.shared.switchToPersonalQueue(playNextNow: false, restorePlaylistID: false)
                }
            }
        } else {
            Task { @MainActor in
                if DiscoverQueueService.shared.isPlayingFromDiscoverQueue {
                    DiscoverQueueService.shared.switchToPersonalQueue(playNextNow: false, restorePlaylistID: false)
                }
            }
        }
        let manualSet = Set(manualQueuePaths)
        let manualOnlyUpNext = upNextPaths.filter { manualSet.contains($0) }
        if manualOnlyUpNext.count != upNextPaths.count {
            upNextPaths = manualOnlyUpNext
            saveLibraryState()
        }

        let playlistItems = allItems
        let first: MediaItem
        if let startItem {
            first = startItem
            if isShuffleEnabled {
                shuffleBag.reset()
                shuffleBag.sync(
                    queue: playlistItems.map(\.relativePath),
                    current: first.relativePath,
                    contextKey: playlist.id.uuidString
                )
            }
        } else if isShuffleEnabled {
            let excludedPath = currentItem?.relativePath
            shuffleBag.reset()
            let poolPaths = playlistItems.map(\.relativePath)
            let nonRepeatingPool = playlistItems.count > 1
                ? playlistItems.filter { $0.relativePath != excludedPath }
                : playlistItems
            first = nonRepeatingPool.randomElement() ?? playlistItems[0]
            shuffleBag.sync(
                queue: poolPaths,
                current: first.relativePath,
                contextKey: playlist.id.uuidString
            )
        } else {
            first = playlistItems[0]
        }
        play(first, inPlaylist: playlist.id, resetExhaustedShuffle: false)
    }

    @MainActor
    @discardableResult
    func playPlaylist(named name: String) -> PlaylistIntentOutcome {
        loadPlaylists()
        loadLocalFiles()

        let query = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return .notFound }

        let matched = playlists.first { $0.name.compare(query, options: .caseInsensitive) == .orderedSame }
            ?? playlists.first { $0.name.localizedCaseInsensitiveContains(query) }

        guard let playlist = matched else {
            return .notFound
        }

        let playlistItems = items(in: playlist)
        guard !playlistItems.isEmpty else {
            return .empty(name: playlist.name)
        }

        playPlaylist(playlist)
        return .playing(name: playlist.name, count: playlistItems.count)
    }

    @discardableResult
    func playSong(named query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let matched = items.first {
            $0.displayTitle.compare(trimmed, options: .caseInsensitive) == .orderedSame
        } ?? items.first {
            $0.displayTitle.localizedCaseInsensitiveContains(trimmed) ||
                ($0.artist?.localizedCaseInsensitiveContains(trimmed) ?? false)
        }
        guard let matched else { return false }
        return play(matched)
    }

    @discardableResult
    func playOfflineCollection(
        _ scope: OfflinePlaybackScope,
        startingAt startItem: MediaItem? = nil,
        shuffled: Bool? = nil
    ) -> Bool {
        let pool = items(forOfflineScope: scope)
        guard !pool.isEmpty else {
            errorMessage = "No offline tracks available."
            return false
        }

        if let shuffled {
            isShuffleEnabled = shuffled
        }

        let pick: MediaItem
        if let startItem {
            pick = startItem
            if isShuffleEnabled {
                if shuffleBag.contextKey != scope.contextKey || shuffleBag.isCycleExhausted(forContextKey: scope.contextKey) {
                    shuffleBag.reset()
                }
                shuffleBag.sync(queue: pool.map(\.relativePath), current: pick.relativePath, contextKey: scope.contextKey)
            }
        } else if isShuffleEnabled {
            let excludedPath = currentItem?.relativePath
            let nonRepeatingPool = pool.count > 1
                ? pool.filter { $0.relativePath != excludedPath }
                : pool
            pick = nonRepeatingPool.randomElement() ?? pool[0]
            shuffleBag.reset()
            shuffleBag.sync(queue: pool.map(\.relativePath), current: pick.relativePath, contextKey: scope.contextKey)
        } else {
            pick = pool[0]
        }

        let manualSet = Set(manualQueuePaths)
        let prunedUpNext = upNextPaths.filter { manualSet.contains($0) }
        if prunedUpNext.count != upNextPaths.count {
            upNextPaths = prunedUpNext
            let remainingSet = Set(prunedUpNext)
            for key in Array(queuedRemoteTracksByPath.keys) where !remainingSet.contains(key) {
                queuedRemoteTracksByPath.removeValue(forKey: key)
            }
            saveLibraryState()
        }

        return play(pick, inPlaylist: nil, offlineScope: scope, resetExhaustedShuffle: false)
    }

    func shuffleAllOfflineMusic() {
        let scope: OfflinePlaybackScope = audioItems.isEmpty ? .allOfflineMedia : .offlineSongs
        guard !items(forOfflineScope: scope).isEmpty else {
            errorMessage = "No offline tracks available to shuffle."
            return
        }
        if playOfflineCollection(scope, shuffled: true), let pick = currentItem {
            statusMessage = "Shuffling: \(pick.displayTitle)"
        }
    }

    func resumeOrPlayMostRecent() {
        if currentItem != nil {
            if !isPlaying {
                resume()
            }
            return
        }
        if let queued = popNextQueuedItem() {
            playPoppedQueueEntry(queued, keepExternalQueue: false, fromDiscoverQueue: false)
            return
        }
        if let recent = recentItems.first ?? items.first {
            play(recent)
        } else {
            errorMessage = "No offline media in library yet."
        }
    }

    // MARK: - Delete, Rename, & MP4 Conversion

    func delete(_ item: MediaItem) {
        if currentItem?.relativePath == item.relativePath {
            stop()
        }
        guard removeFileAtURL(item.fileURL, displayName: item.name) else { return }
        removeTrackedPaths { $0 == item.relativePath }
        loadLocalFiles()
    }

    @discardableResult
    func deleteItems(_ targetItems: [MediaItem]) -> (removedCount: Int, freedBytes: Int64) {
        guard !targetItems.isEmpty else { return (0, 0) }
        var removedPaths = Set<String>()
        var freed: Int64 = 0
        for item in targetItems {
            if currentItem?.relativePath == item.relativePath {
                stop()
            }
            if removeFileAtURL(item.fileURL, displayName: item.name) {
                removedPaths.insert(item.relativePath)
                freed += item.fileSize
            }
        }
        guard !removedPaths.isEmpty else { return (0, 0) }
        removeTrackedPaths { removedPaths.contains($0) }
        loadLocalFiles()
        return (removedPaths.count, freed)
    }

    func deleteOtherFile(_ file: LocalFile) {
        guard removeFileAtURL(file.fileURL, displayName: file.name) else { return }
        existingOtherIDsByPath.removeValue(forKey: file.relativePath)
        loadLocalFiles()
    }

    func deleteOtherFiles(_ files: [LocalFile]) {
        guard !files.isEmpty else { return }
        var removedCount = 0
        var lastRemovedName = ""
        for file in files {
            if removeFileAtURL(file.fileURL, displayName: file.name) {
                existingOtherIDsByPath.removeValue(forKey: file.relativePath)
                removedCount += 1
                lastRemovedName = file.name
            }
        }
        guard removedCount > 0 else { return }
        loadLocalFiles()
        statusMessage = removedCount == 1 ? "Deleted \(lastRemovedName)" : "Deleted \(removedCount) files"
    }

    func rename(_ item: MediaItem, to rawName: String) {
        let previousMeta = resolvedTitleAndRawArtist(for: item)
        guard let result = moveRenamedFile(
            from: item.fileURL,
            folderPath: item.folderRelativePath,
            currentFileName: item.fileName,
            ext: item.fileExtension,
            to: rawName
        ) else { return }

        rekeyTrackedPath(from: item.relativePath, to: result.newRelativePath)
        // Persist the renamed display title even when customMetadataByPath[path] was previously nil
        // so embedded ID3 tags never revert the rename on relaunch.
        titlesByPath[result.newRelativePath] = result.displayName
        var custom = customMetadataByPath[result.newRelativePath] ?? CustomTrackMetadata()
        custom.title = result.displayName
        custom.userEditedAt = Date()
        customMetadataByPath[result.newRelativePath] = custom
        saveLibraryState()

        if result.displayName != previousMeta.title {
            ListeningWrappedService.shared.reattributeTrack(
                relativePath: result.newRelativePath,
                oldTitle: previousMeta.title,
                oldArtist: previousMeta.rawArtist,
                newTitle: result.displayName,
                newArtist: nil,
                saveImmediately: true
            )
        }

        if currentItem?.relativePath == item.relativePath {
            pendingRekeyedCurrentPath = result.newRelativePath
        }
        loadLocalFiles()
        statusMessage = "Renamed to \(result.displayName)"
    }

    /// Atomically upgrades a cached audio-only track (`.m4a`) to a muxed `.mp4` video in the same folder
    /// while preserving its UUID, playlists, artwork, favorites, recents, custom metadata, and sourceVideoID.
    @discardableResult
    func upgradeAudioTrackToVideo(from oldItem: MediaItem, muxedMP4URL: URL) -> MediaItem? {
        guard !activeProtectedStoragePaths.contains(oldItem.relativePath) else { return nil }
        guard FileManager.default.fileExists(atPath: muxedMP4URL.path) else { return nil }
        let destURL = uniqueDestinationURL(for: "\(oldItem.name).mp4", inFolder: oldItem.folderRelativePath)
        do {
            try FileManager.default.moveItem(at: muxedMP4URL, to: destURL)
            Self.ensureLockScreenReadableProtection(at: destURL)
        } catch {
            return nil
        }

        let newRelPath = oldItem.folderRelativePath.isEmpty
            ? destURL.lastPathComponent
            : "\(oldItem.folderRelativePath)/\(destURL.lastPathComponent)"

        rekeyTrackedPath(from: oldItem.relativePath, to: newRelPath)
        try? FileManager.default.removeItem(at: oldItem.fileURL)
        loadLocalFiles()
        return items.first(where: { $0.relativePath == newRelPath })
    }

    // MARK: - Smart Storage Manager & Auto-Cleanup (Liked & Playlist Songs Always Protected)

    struct StorageCandidateInfo: Sendable {
        let relativePath: String
        let fileSize: Int64
        let modifiedDate: Date
        let isVideo: Bool
    }

    struct StorageBreakdown: Sendable {
        let likedCount: Int
        let likedBytes: Int64
        let playlistProtectedCount: Int
        let playlistProtectedBytes: Int64
        let cleanableUnlikedCount: Int
        let cleanableUnlikedBytes: Int64
        let videoCount: Int
        let videoBytes: Int64
        let totalBytes: Int64
    }

    /// Selects un-liked, non-playlist tracks eligible for auto-cleanup (oldest first).
    /// Songs the user pressed Like on (`likedPaths`), songs in any playlist (`playlistPaths`),
    /// and the currently playing track are ALWAYS protected and never returned.
    nonisolated static func selectAutoCleanupCandidates(
        items: [StorageCandidateInfo],
        likedPaths: Set<String>,
        playlistPaths: Set<String>,
        currentlyPlayingPath: String?,
        maxAgeDays: Int,
        maxCacheBytes: Int64,
        now: Date = .now,
        protectedPaths: Set<String> = []
    ) -> [String] {
        let eligible = items
            .filter { item in
                !likedPaths.contains(item.relativePath)
                    && !playlistPaths.contains(item.relativePath)
                    && !protectedPaths.contains(item.relativePath)
                    && item.relativePath != currentlyPlayingPath
            }
            .sorted { $0.modifiedDate < $1.modifiedDate }

        var toDelete: [String] = []
        var kept: [StorageCandidateInfo] = []

        let cutoffDate: Date? = maxAgeDays > 0
            ? now.addingTimeInterval(-Double(maxAgeDays) * 86_400.0)
            : nil

        for item in eligible {
            if let cutoffDate, item.modifiedDate < cutoffDate {
                toDelete.append(item.relativePath)
            } else {
                kept.append(item)
            }
        }

        if maxCacheBytes > 0 {
            var remainingBytes = kept.reduce(Int64(0)) { $0 + $1.fileSize }
            for item in kept {
                if remainingBytes <= maxCacheBytes { break }
                toDelete.append(item.relativePath)
                remainingBytes -= item.fileSize
            }
        }

        return toDelete
    }

    private var allPlaylistMemberPaths: Set<String> {
        var set = Set<String>()
        for pl in playlists {
            for path in pl.itemFileNames {
                set.insert(path)
            }
            for resolved in items(in: pl) {
                set.insert(resolved.relativePath)
            }
        }
        return set
    }

    private var activeProtectedStoragePaths: Set<String> {
        var protected = Set<String>()
        if let cur = currentItem?.relativePath { protected.insert(cur) }
        if let restore = pendingRestoreRelativePath { protected.insert(restore) }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if let idActive = SongIdentificationService.shared.activePath {
                    protected.insert(idActive)
                }
                if let aiActive = WholeSongAIService.shared.activeTrackPath {
                    protected.insert(aiActive)
                }
                for localPath in DiscoverQueueService.shared.items.compactMap(\.localRelativePath) {
                    protected.insert(localPath)
                }
                var protectedVideoIDs = Set(
                    GroupPlaylistService.shared.groups
                        .flatMap(\.tracks)
                        .compactMap(\.youtubeVideoID)
                        .filter { !$0.isEmpty }
                )
                var partyTitleKeys = Set<String>()
                for party in PartyQueueService.shared.parties where party.isEnded != true {
                    if let np = party.nowPlayingEntry {
                        if let vid = np.youtubeVideoID, !vid.isEmpty { protectedVideoIDs.insert(vid) }
                        let key = ArtistDatabase.normalizeLookupKey(np.title)
                        if !key.isEmpty { partyTitleKeys.insert(key) }
                    }
                    if let live = party.livePlayback {
                        if let vid = live.youtubeVideoID, !vid.isEmpty { protectedVideoIDs.insert(vid) }
                        let key = ArtistDatabase.normalizeLookupKey(live.title)
                        if !key.isEmpty { partyTitleKeys.insert(key) }
                    }
                    for entry in party.upNext {
                        if let vid = entry.youtubeVideoID, !vid.isEmpty { protectedVideoIDs.insert(vid) }
                        let key = ArtistDatabase.normalizeLookupKey(entry.title)
                        if !key.isEmpty { partyTitleKeys.insert(key) }
                    }
                }
                if !protectedVideoIDs.isEmpty || !partyTitleKeys.isEmpty {
                    for item in items {
                        if let vid = sourceVideoID(for: item), protectedVideoIDs.contains(vid) {
                            protected.insert(item.relativePath)
                        } else if !partyTitleKeys.isEmpty {
                            let itemKey = ArtistDatabase.normalizeLookupKey(item.displayTitle)
                            if !itemKey.isEmpty && partyTitleKeys.contains(itemKey) {
                                protected.insert(item.relativePath)
                            }
                        }
                    }
                }
            }
        }
        for path in upNextPaths { protected.insert(path) }
        for path in manualQueuePaths { protected.insert(path) }
        return protected
    }

    func storageBreakdown() -> StorageBreakdown {
        let playlistSet = allPlaylistMemberPaths
        let protectedSet = activeProtectedStoragePaths
        let recordsLoaded = hasLoadedLibraryRecords
        var likedCount = 0
        var likedBytes: Int64 = 0
        var plOnlyCount = 0
        var plOnlyBytes: Int64 = 0
        var cleanableCount = 0
        var cleanableBytes: Int64 = 0
        var videoCount = 0
        var videoBytes: Int64 = 0
        var totalBytes: Int64 = 0

        for item in items {
            let sz = item.fileSize
            totalBytes += sz
            if item.isVideo {
                videoCount += 1
                videoBytes += sz
            }
            if likedPaths.contains(item.relativePath) {
                likedCount += 1
                likedBytes += sz
            } else if playlistSet.contains(item.relativePath) {
                plOnlyCount += 1
                plOnlyBytes += sz
            } else if recordsLoaded
                        && !protectedSet.contains(item.relativePath)
                        && confirmedVideoID(forPath: item.relativePath) != nil {
                cleanableCount += 1
                cleanableBytes += sz
            }
        }

        return StorageBreakdown(
            likedCount: likedCount,
            likedBytes: likedBytes,
            playlistProtectedCount: plOnlyCount,
            playlistProtectedBytes: plOnlyBytes,
            cleanableUnlikedCount: cleanableCount,
            cleanableUnlikedBytes: cleanableBytes,
            videoCount: videoCount,
            videoBytes: videoBytes,
            totalBytes: totalBytes
        )
    }

    /// The songs a manual clear would delete: not liked, not in a playlist, and not playing, queued or being identified.
    /// Songs the app has no record of downloading might be the person's own files, which can't be downloaded
    /// again, so they're left out unless asked for.
    func clearableUnlikedItems(includingPossibleImports: Bool) -> [MediaItem] {
        guard hasLoadedLibraryRecords else { return [] }
        let playlistSet = allPlaylistMemberPaths
        let protectedSet = activeProtectedStoragePaths
        return items.filter { item in
            !likedPaths.contains(item.relativePath)
                && !playlistSet.contains(item.relativePath)
                && !protectedSet.contains(item.relativePath)
                && (includingPossibleImports || confirmedVideoID(forPath: item.relativePath) != nil)
        }
    }

    /// Deletes the songs the person agreed to clear. Each one is checked again first, so a song that was liked
    /// or queued in the meantime stays, and a song that wasn't in the count they saw is never deleted.
    @discardableResult
    func clearUnlikedItems(
        _ agreed: [MediaItem],
        includingPossibleImports: Bool
    ) -> (removedCount: Int, freedBytes: Int64) {
        let agreedPaths = Set(agreed.map(\.relativePath))
        return deleteItems(
            clearableUnlikedItems(includingPossibleImports: includingPossibleImports)
                .filter { agreedPaths.contains($0.relativePath) }
        )
    }

    /// Deletes un-liked, non-playlist tracks matching the age/cap limits.
    /// Liked songs, playlist songs, queued tracks, and active/identifying tracks are NEVER deleted.
    @discardableResult
    func cleanUnlikedStorage(
        olderThanDays: Int? = nil,
        maxBytes: Int64? = nil,
        automaticOnly: Bool = false
    ) -> (removedCount: Int, freedBytes: Int64) {
        guard hasLoadedLibraryRecords else { return (0, 0) }
        let playlistSet = allPlaylistMemberPaths
        let protectedSet = activeProtectedStoragePaths
        let activePath = currentItem?.relativePath
        let candidates: [StorageCandidateInfo] = items.compactMap { item in
            // Automatic cleanup only removes files the app is sure it downloaded. A saved video ID isn't enough:
            // older versions also put one on imported files, which can't be downloaded again.
            if automaticOnly, confirmedVideoID(forPath: item.relativePath) == nil { return nil }
            let vals = try? item.fileURL.resourceValues(forKeys: [.creationDateKey])
            let activityDate = max(
                lastPlayedAtByPath[item.relativePath] ?? .distantPast,
                max(item.dateAdded, vals?.creationDate ?? .distantPast)
            )
            return StorageCandidateInfo(
                relativePath: item.relativePath,
                fileSize: item.fileSize,
                modifiedDate: activityDate,
                isVideo: item.isVideo
            )
        }

        let pathsToRemove = Self.selectAutoCleanupCandidates(
            items: candidates,
            likedPaths: likedPaths,
            playlistPaths: playlistSet,
            currentlyPlayingPath: activePath,
            maxAgeDays: olderThanDays ?? AppSettings.autoCleanUnlikedAgeDaysValue,
            maxCacheBytes: maxBytes ?? AppSettings.autoCleanUnlikedMaxBytes,
            protectedPaths: protectedSet
        )

        guard !pathsToRemove.isEmpty else { return (0, 0) }
        let removeSet = Set(pathsToRemove)
        let safeToDelete = items.filter { item in
            removeSet.contains(item.relativePath)
                && !likedPaths.contains(item.relativePath)
                && !playlistSet.contains(item.relativePath)
                && !protectedSet.contains(item.relativePath)
                && item.relativePath != currentItem?.relativePath
        }
        return deleteItems(safeToDelete)
    }

    func runAutoStorageCleanupIfNeeded() {
        guard AppSettings.isAutoCleanUnlikedEnabled, hasLoadedLibraryRecords else { return }
        let lastKey = "musicplayer.storage.lastAutoCleanAt"
        let lastRun = UserDefaults.standard.double(forKey: lastKey)
        if lastRun > 0 && Date().timeIntervalSince1970 - lastRun < 12 * 3600 {
            return
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastKey)
        let result = cleanUnlikedStorage(automaticOnly: true)
        if result.removedCount > 0 {
            let freedStr = ByteCountFormatter.string(fromByteCount: result.freedBytes, countStyle: .file)
            DebugLogBuffer.shared.append("MJRM storage auto-clean: removed \(result.removedCount) un-liked tracks, freed \(freedStr)")
        }
    }

    /// Returns offline video tracks eligible for audio-only shrinking.
    /// Defaults to downloaded videos only (`confirmedVideoID != nil`), protecting personal/imported videos
    /// unless `includePersonalImports` is explicitly opted into.
    func shrinkableVideos(includePersonalImports: Bool = false) -> [MediaItem] {
        guard hasLoadedLibraryRecords else { return [] }
        let protectedSet = activeProtectedStoragePaths
        return items.filter { item in
            item.isVideo
                && !item.isHLS
                && !protectedSet.contains(item.relativePath)
                && (includePersonalImports || confirmedVideoID(forPath: item.relativePath) != nil)
        }
    }

    func shrinkableVideoCount(includePersonalImports: Bool = false) -> Int {
        shrinkableVideos(includePersonalImports: includePersonalImports).count
    }

    func shrinkableVideoBytes(includePersonalImports: Bool = false) -> Int64 {
        shrinkableVideos(includePersonalImports: includePersonalImports).reduce(0) { $0 + $1.fileSize }
    }

    @MainActor
    @discardableResult
    func shrinkAllVideos(includePersonalImports: Bool = false) async -> Int {
        let candidates = shrinkableVideos(includePersonalImports: includePersonalImports)
        var converted = 0
        for video in candidates {
            if await shrinkVideoToAudioOnly(video) != nil {
                converted += 1
            }
        }
        return converted
    }

    /// Converts a cached video track to `.m4a` audio-only in place to free ~85-90% storage
    /// while preserving Likes, Playlists, Artwork, Custom Metadata, and sourceVideoID.
    @MainActor
    @discardableResult
    func shrinkVideoToAudioOnly(_ item: MediaItem) async -> MediaItem? {
        guard item.isVideo, !item.isHLS, !activeProtectedStoragePaths.contains(item.relativePath) else { return nil }
        let tempM4A = FileManager.default.temporaryDirectory
            .appendingPathComponent("shrink_\(UUID().uuidString).m4a")
        let sourceURL = item.fileURL
        let expectedDur = item.durationSeconds ?? durationsByPath[item.relativePath]
        let validated: FFmpegMediaService.ValidatedMediaResult? = await Task.detached(priority: .userInitiated) {
            guard FFmpegMediaService.remuxAudioTrackToM4A(inputURL: sourceURL, outputURL: tempM4A),
                  FileManager.default.fileExists(atPath: tempM4A.path) else {
                return nil
            }
            guard let res = FFmpegMediaService.validateDownloadedMedia(
                at: tempM4A,
                expectedDurationSeconds: expectedDur,
                requireAudio: true,
                autoRepairInflatedAAC: true
            ) else {
                return nil
            }
            if let expectedDur, expectedDur > 5.0 {
                let diff = abs(res.durationSeconds - expectedDur)
                if diff > max(5.0, expectedDur * 0.10) {
                    return nil
                }
            }
            return res
        }.value
        guard let validated else {
            try? FileManager.default.removeItem(at: tempM4A)
            return nil
        }
        // Re-check after async remux: if auto-advance or protection claimed this video while remuxing,
        // never delete the active/protected file out from under the player!
        guard !activeProtectedStoragePaths.contains(item.relativePath) else {
            try? FileManager.default.removeItem(at: tempM4A)
            return nil
        }
        // Persist existing video cover thumbnail BEFORE deleting the original video file so artwork isn't lost.
        if customMetadataByPath[item.relativePath]?.coverFileName == nil,
           let thumb = thumbnails[item.relativePath] {
            persistCoverImage(thumb, forPath: item.relativePath, maxDimension: 480, saveState: false)
        }

        let destURL = uniqueDestinationURL(for: "\(item.name).m4a", inFolder: item.folderRelativePath)
        do {
            try FileManager.default.moveItem(at: tempM4A, to: destURL)
            Self.ensureLockScreenReadableProtection(at: destURL)
        } catch {
            try? FileManager.default.removeItem(at: tempM4A)
            return nil
        }

        let newRelPath = item.folderRelativePath.isEmpty
            ? destURL.lastPathComponent
            : "\(item.folderRelativePath)/\(destURL.lastPathComponent)"
        rekeyTrackedPath(from: item.relativePath, to: newRelPath)
        if validated.durationSeconds > 0 {
            durationsByPath[newRelPath] = validated.durationSeconds
        }
        try? FileManager.default.removeItem(at: item.fileURL)
        loadLocalFiles()
        return items.first(where: { $0.relativePath == newRelPath })
    }

    func renameOtherFile(_ file: LocalFile, to rawName: String) {
        guard let result = moveRenamedFile(
            from: file.fileURL,
            folderPath: file.folderRelativePath,
            currentFileName: file.fileName,
            ext: file.fileExtension,
            to: rawName
        ) else { return }

        existingOtherIDsByPath[result.newRelativePath] = file.id
        existingOtherIDsByPath.removeValue(forKey: file.relativePath)
        loadLocalFiles()
        statusMessage = "Renamed to \(result.displayName)"
    }

    @MainActor
    func convertToMP4(item: MediaItem) async {
        guard !item.isHLS else {
            errorMessage = "HLS (.movpkg) streams are already packaged for offline playback."
            return
        }
        guard convertingItemID == nil else {
            errorMessage = "An MP4 conversion is already in progress."
            return
        }

        convertingItemID = item.id
        conversionLabel = "Converting to MP4..."
        conversionProgress = 0
        defer {
            convertingItemID = nil
            conversionProgress = 0
        }

        let asset = AVURLAsset(url: item.fileURL)
        let candidatePresets = [
            AVAssetExportPresetHighestQuality,
            AVAssetExportPreset1920x1080,
            AVAssetExportPreset1280x720,
            AVAssetExportPresetMediumQuality
        ]

        var selectedSession: AVAssetExportSession?
        for preset in candidatePresets {
            if let session = AVAssetExportSession(asset: asset, presetName: preset),
               session.supportedFileTypes.contains(.mp4) {
                selectedSession = session
                break
            }
        }

        guard let session = selectedSession else {
            let baseOutputName = item.name.hasSuffix("_converted") ? "\(item.name)_new.mp4" : "\(item.name)_converted.mp4"
            let outputURL = uniqueDestinationURL(for: baseOutputName, inFolder: item.folderRelativePath)
            try? FileManager.default.removeItem(at: outputURL)
            conversionProgress = 0.5
            let remuxed = await Task.detached(priority: .userInitiated) {
                FFmpegMediaService.remuxToMP4(inputURL: item.fileURL, outputURL: outputURL)
            }.value
            if remuxed {
                loadLocalFiles()
                statusMessage = "Exported \(outputURL.lastPathComponent)"
            } else {
                try? FileManager.default.removeItem(at: outputURL)
                errorMessage = "This container's codecs cannot be losslessly remuxed to MP4, but it plays directly with the built-in FFmpeg player."
            }
            return
        }

        let baseOutputName = item.name.hasSuffix("_converted") ? "\(item.name)_new.mp4" : "\(item.name)_converted.mp4"
        let outputURL = uniqueDestinationURL(for: baseOutputName, inFolder: item.folderRelativePath)
        try? FileManager.default.removeItem(at: outputURL)

        session.outputURL = outputURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true

        let progressTask = Task { @MainActor in
            while !Task.isCancelled {
                self.conversionProgress = Double(session.progress)
                if session.status == .completed || session.status == .failed || session.status == .cancelled {
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }

        await session.export()
        progressTask.cancel()

        switch session.status {
        case .completed:
            loadLocalFiles()
            statusMessage = "Exported \(outputURL.lastPathComponent)"
        case .failed:
            try? FileManager.default.removeItem(at: outputURL)
            conversionProgress = 0.5
            let remuxed = await Task.detached(priority: .userInitiated) {
                FFmpegMediaService.remuxToMP4(inputURL: item.fileURL, outputURL: outputURL)
            }.value
            if remuxed {
                loadLocalFiles()
                statusMessage = "Exported \(outputURL.lastPathComponent)"
            } else {
                try? FileManager.default.removeItem(at: outputURL)
                errorMessage = session.error?.localizedDescription ?? "MP4 conversion failed."
            }
        case .cancelled:
            try? FileManager.default.removeItem(at: outputURL)
            statusMessage = "MP4 conversion cancelled."
        default:
            break
        }
    }

    @MainActor
    func extractAudioToM4A(item: MediaItem) async {
        guard !item.isHLS else {
            errorMessage = "Cannot extract audio directly from an offline HLS (.movpkg) stream."
            return
        }
        guard !item.relativePath.hasPrefix("__remote__/") else {
            errorMessage = "Save this stream offline before extracting audio."
            return
        }
        guard convertingItemID == nil else {
            errorMessage = "A media conversion is already in progress."
            return
        }

        convertingItemID = item.id
        conversionLabel = "Extracting Audio..."
        conversionProgress = 0
        defer {
            convertingItemID = nil
            conversionProgress = 0
        }

        let asset = AVURLAsset(url: item.fileURL)
        let outputURL = uniqueDestinationURL(for: "\(item.name).m4a", inFolder: item.folderRelativePath)
        try? FileManager.default.removeItem(at: outputURL)

        let appleSession: AVAssetExportSession? = {
            if let s = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A),
               s.supportedFileTypes.contains(.m4a) {
                return s
            }
            return nil
        }()

        guard let session = appleSession else {
            conversionProgress = 0.5
            let remuxed = await Task.detached(priority: .userInitiated) {
                FFmpegMediaService.remuxAudioTrackToM4A(inputURL: item.fileURL, outputURL: outputURL)
            }.value
            if remuxed {
                loadLocalFiles()
                statusMessage = "Extracted \(outputURL.lastPathComponent)"
            } else {
                try? FileManager.default.removeItem(at: outputURL)
                errorMessage = "Audio extraction is only available for AAC/ALAC tracks in this container."
            }
            return
        }

        session.outputURL = outputURL
        session.outputFileType = .m4a

        let progressTask = Task { @MainActor in
            while !Task.isCancelled {
                self.conversionProgress = Double(session.progress)
                if session.status == .completed || session.status == .failed || session.status == .cancelled {
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }

        await session.export()
        progressTask.cancel()

        switch session.status {
        case .completed:
            loadLocalFiles()
            statusMessage = "Extracted \(outputURL.lastPathComponent)"
        case .failed:
            try? FileManager.default.removeItem(at: outputURL)
            conversionProgress = 0.5
            let remuxed = await Task.detached(priority: .userInitiated) {
                FFmpegMediaService.remuxAudioTrackToM4A(inputURL: item.fileURL, outputURL: outputURL)
            }.value
            if remuxed {
                loadLocalFiles()
                statusMessage = "Extracted \(outputURL.lastPathComponent)"
            } else {
                try? FileManager.default.removeItem(at: outputURL)
                errorMessage = session.error?.localizedDescription ?? "Audio extraction failed."
            }
        case .cancelled:
            try? FileManager.default.removeItem(at: outputURL)
            statusMessage = "Audio extraction cancelled."
        default:
            break
        }
    }

    @MainActor
    func saveVideoScreenshot(from item: MediaItem, at seconds: Double) async {
        let saveFolder = item.relativePath.hasPrefix("__remote__/") ? "" : item.folderRelativePath

        if isUsingFFmpegBackend,
           currentItem?.relativePath == item.relativePath,
           let cgImage = await ffmpegPlayer?.thumbnailImageAtCurrentTime(),
           let pngData = UIImage(cgImage: cgImage).pngData() {
            let destURL = uniqueDestinationURL(for: "\(item.name)_frame.png", inFolder: saveFolder)
            try? pngData.write(to: destURL, options: [.atomic])
            loadLocalFiles()
            statusMessage = "Saved screenshot: \(destURL.lastPathComponent)"
            return
        }

        if item.prefersFFmpegEngine {
            let captured = await Task.detached(priority: .userInitiated) {
                FFmpegMediaService.extractArtworkOrFrame(from: item.fileURL, at: max(seconds, 0), maxDimension: 1920)
            }.value
            if let captured, let pngData = captured.pngData() {
                let destURL = uniqueDestinationURL(for: "\(item.name)_frame.png", inFolder: saveFolder)
                try? pngData.write(to: destURL, options: [.atomic])
                loadLocalFiles()
                statusMessage = "Saved screenshot: \(destURL.lastPathComponent)"
                return
            }
        }

        let assetURL = item.relativePath.hasPrefix("__remote__/") ? (remoteStreamSourceURL ?? item.fileURL) : item.fileURL
        let asset = AVURLAsset(url: assetURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        let cmTime = CMTime(seconds: max(seconds, 0), preferredTimescale: 600)
        do {
            let (cgImage, _) = try await generator.image(at: cmTime)
            let uiImage = UIImage(cgImage: cgImage)
            guard let pngData = uiImage.pngData() else { return }
            let destURL = uniqueDestinationURL(for: "\(item.name)_frame.png", inFolder: saveFolder)
            try pngData.write(to: destURL, options: [.atomic])
            loadLocalFiles()
            statusMessage = "Saved screenshot: \(destURL.lastPathComponent)"
        } catch {
            errorMessage = "Could not capture screenshot: \(error.localizedDescription)"
        }
    }

    @discardableResult
    func extractArchive(_ file: LocalFile) -> String? {
        let baseName = sanitizeName(file.name)
        let folderTitle = baseName.isEmpty ? "Extracted" : baseName
        let destURL = uniqueDestinationURL(for: folderTitle, inFolder: file.folderRelativePath)
        let relFolder = file.folderRelativePath.isEmpty
            ? destURL.lastPathComponent
            : "\(file.folderRelativePath)/\(destURL.lastPathComponent)"

        do {
            let count = try ZipExtractor.extract(archiveURL: file.fileURL, to: destURL)
            let alreadyEnqueued = reloadLocalFiles()
            let prefix = relFolder + "/"
            let extractedMedia = items.filter { item in
                !item.isHLS
                    && (item.relativePath == relFolder || item.relativePath.hasPrefix(prefix))
                    && !alreadyEnqueued.contains(item.relativePath)
            }
            for (idx, mediaItem) in extractedMedia.enumerated() {
                markAIAnalysisPendingIfNeeded(for: mediaItem, flushState: idx == extractedMedia.count - 1)
            }
            statusMessage = "Extracted \(count) \(count == 1 ? "file" : "files") to \(destURL.lastPathComponent)"
            return relFolder
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func rebuildFolderHasImages() {
        var imgFolders = Set<String>()
        for file in otherFiles where file.isImage {
            imgFolders.insert("")
            var path = file.folderRelativePath
            while !path.isEmpty {
                if !imgFolders.insert(path).inserted { break }
                let parent = (path as NSString).deletingLastPathComponent
                path = (parent == "." ? "" : parent)
            }
        }
        folderHasImages = imgFolders
    }

    func hasImages(inFolder folderPath: String) -> Bool {
        folderHasImages.contains(folderPath)
    }

    func images(inFolder folderPath: String) -> [LocalFile] {
        guard folderHasImages.contains(folderPath) else { return [] }
        return otherFiles
            .filter { $0.isImage && $0.folderRelativePath == folderPath }
            .sorted { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
    }

    func imagesRecursive(inFolder folderPath: String) -> [LocalFile] {
        guard folderHasImages.contains(folderPath) else { return [] }
        let prefix = folderPath + "/"
        return otherFiles
            .filter { file in
                guard file.isImage else { return false }
                if folderPath.isEmpty { return true }
                return file.folderRelativePath == folderPath || file.folderRelativePath.hasPrefix(prefix)
            }
            .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    }

    func mangaImageChapters() -> [(title: String, folderPath: String, files: [LocalFile])] {
        var grouped: [String: [LocalFile]] = [:]
        for file in otherFiles where file.isImage {
            grouped[file.folderRelativePath, default: []].append(file)
        }
        return grouped.keys
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .compactMap { folderPath in
                let sortedFiles = (grouped[folderPath] ?? []).sorted {
                    $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending
                }
                guard !sortedFiles.isEmpty else { return nil }
                let title = folderPath.isEmpty ? "Library Pictures" : (folderPath as NSString).lastPathComponent
                return (title: title, folderPath: folderPath, files: sortedFiles)
            }
    }

    @MainActor
    @discardableResult
    func saveImagesFromWeb(_ imageURLs: [URL], folderName: String, referer: String? = nil) async -> [LocalFile] {
        guard !imageURLs.isEmpty else {
            errorMessage = "No downloadable images found on this page."
            return []
        }

        let cleanFolder = sanitizeName(folderName)
        let targetName = cleanFolder.isEmpty ? "Web Images" : String(cleanFolder.prefix(60))
        let folderURL = uniqueDestinationURL(for: targetName, inFolder: "")
        do {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        } catch {
            errorMessage = "Could not create images folder: \(error.localizedDescription)"
            return []
        }

        let folderRel = folderURL.lastPathComponent
        var saved = 0
        for (idx, url) in imageURLs.prefix(100).enumerated() {
            var request = URLRequest(url: url)
            if let referer {
                request.setValue(referer, forHTTPHeaderField: "Referer")
            }
            guard let (tempURL, resp) = try? await URLSession.shared.download(for: request) else { continue }
            let mime = resp.mimeType?.lowercased() ?? ""
            let ext: String
            switch mime {
            case "image/png": ext = "png"
            case "image/webp": ext = "webp"
            case "image/gif": ext = "gif"
            default:
                let urlExt = url.pathExtension.lowercased()
                ext = ["png", "jpg", "jpeg", "webp", "gif"].contains(urlExt) ? urlExt : "jpg"
            }
            let fileName = String(format: "%03d.%@", idx + 1, ext)
            let dest = folderURL.appendingPathComponent(fileName)
            if (try? FileManager.default.moveItem(at: tempURL, to: dest)) != nil {
                saved += 1
            } else {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        loadLocalFiles()
        if saved > 0 {
            statusMessage = "Saved \(saved) images into \"\(folderRel)\""
            return images(inFolder: folderRel)
        } else {
            try? FileManager.default.removeItem(at: folderURL)
            errorMessage = "Could not download images from this page."
            return []
        }
    }

    var totalStorageBytes: Int64 {
        items.reduce(0) { $0 + $1.fileSize } + otherFiles.reduce(0) { $0 + $1.fileSize }
    }

    var formattedTotalStorage: String {
        ByteCountFormatter.string(fromByteCount: totalStorageBytes, countStyle: .file)
    }

    // MARK: - Persistence & Path Bookkeeping

    private var appSupportDirectory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var coversDirectoryURL: URL {
        appSupportDirectory.appendingPathComponent("Covers", isDirectory: true)
    }

    /// Playlists and likes were both read. Until then, songs that belong to them can't be told apart from clutter,
    /// so nothing may be cleaned up.
    var hasLoadedLibraryRecords: Bool { playlistsFile.isLoaded && libraryStateFile.isLoaded }

    private func loadPlaylists() {
        let wasLoaded = playlistsFile.isLoaded
        let loaded: [Playlist]
        switch playlistsFile.load() {
        case .none:
            return
        case .value(let value):
            loaded = value
        case .spareCopy(let value):
            loaded = value
            DebugLogBuffer.shared.append("MJRM playlists.json was damaged, loaded the spare copy")
        case .lost:
            reportLostRecords("playlists")
            return
        case .unavailable:
            DebugLogBuffer.shared.append("MJRM playlists.json can't be opened yet, saving is off")
            return
        }
        // Playlists made while the file couldn't be opened are added to the ones in it.
        playlists = wasLoaded ? loaded : Self.merging(playlists, into: loaded)
    }

    private func reportLostRecords(_ what: String) {
        DebugLogBuffer.shared.append("MJRM \(what) couldn't be read and there was no spare copy")
        UserDefaults.standard.set(false, forKey: AppSettings.autoCleanUnlikedEnabledKey)
        errorMessage = "Your \(what) couldn't be read. The damaged file was kept, and Auto-Clean was turned off so none of your songs are deleted. If you have a backup, restore it with Merge."
    }

    /// Tries again when playlists or likes couldn't be opened at launch, as happens before the phone's first unlock.
    func retryUnreadableRecords() {
        guard !hasLoadedLibraryRecords else { return }
        if !playlistsFile.isLoaded {
            loadPlaylists()
            loadPlaylistCovers()
        }
        if !libraryStateFile.isLoaded { loadLibraryState() }
        guard hasLoadedLibraryRecords else { return }
        loadLocalFiles()
        savePlaylists()
        saveLibraryState()
        runAutoStorageCleanupIfNeeded()
    }

    private func savePlaylists(updateSiriShortcuts: Bool = true, synchronous: Bool = false) {
        let snapshot = playlists
        let file = playlistsFile
        let queue = libraryStateSaveQueue
        pendingPlaylistsSaveTask?.cancel()
        if synchronous {
            pendingPlaylistsSaveTask = nil
            queue.sync { _ = file.save(snapshot) }
        } else {
            pendingPlaylistsSaveTask = Task(priority: .utility) {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
                queue.async { file.save(snapshot) }
            }
        }
        if updateSiriShortcuts {
            scheduleSpotlightReindex()
            let sig = snapshot.map { "\($0.id.uuidString):\($0.name)" }.joined(separator: "|")
            if sig != lastSiriPlaylistSignature {
                lastSiriPlaylistSignature = sig
                // Teach Siri the current playlist names without hammering LinkDaemon mid-import.
                MusicPlayerShortcuts.updateAppShortcutParameters()
            }
        }
    }

    /// Playlists for Siri / Shortcuts. Loads them from disk when Siri wakes the app in the background.
    @MainActor
    func playlistsForSiri() -> [Playlist] {
        if playlists.isEmpty { loadPlaylists() }
        return playlists
    }

    /// "Hey Siri, play <playlist> in MuseJRM" / "Shuffle <playlist> in MuseJRM".
    @MainActor
    func playPlaylistFromSiri(id: UUID, shuffle: Bool?) -> PlaylistIntentOutcome {
        loadPlaylists()
        loadLocalFiles()
        guard let playlist = playlists.first(where: { $0.id == id }) else { return .notFound }
        let count = items(in: playlist).count
        guard count > 0 else { return .empty(name: playlist.name) }
        if let shuffle { isShuffleEnabled = shuffle }
        playPlaylist(playlist)
        return .playing(name: playlist.name, count: count)
    }

    private func loadLibraryState() {
        let wasLoaded = libraryStateFile.isLoaded
        var state: LibraryPersistedState
        switch libraryStateFile.load() {
        case .none:
            return
        case .value(let value):
            state = value
        case .spareCopy(let value):
            state = value
            DebugLogBuffer.shared.append("MJRM library_state.json was damaged, loaded the spare copy")
        case .lost:
            reportLostRecords("likes and history")
            return
        case .unavailable:
            DebugLogBuffer.shared.append("MJRM library_state.json can't be opened yet, saving is off")
            return
        }
        // Likes given while the file couldn't be opened are added to the ones in it.
        if !wasLoaded { state = Self.merging(snapshotLibraryState(), into: state) }
        state = Self.recoveringStreamLikes(in: state)
        likedPaths = Set(state.likedPaths)
        likedStreams = state.likedStreams ?? []
        var seenUpNext = Set<String>()
        upNextPaths = state.upNextPaths.filter { seenUpNext.insert($0).inserted }
        var seenManual = Set<String>()
        manualQueuePaths = (state.manualQueuePaths ?? []).filter { seenManual.insert($0).inserted }
        recentPaths = state.recentPaths
        customMetadataByPath = state.customMetadataByPath
        lastPlaylistID = state.lastPlaylistID
        repeatMode = state.repeatMode
        pendingRestoreRelativePath = state.lastPlayedRelativePath
        pendingRestoreTimestamp = state.lastPlayedTimestamp ?? 0
        listeningHistory = state.listeningHistory ?? []
        lastPlayedAtByPath = state.lastPlayedAtByPath ?? [:]
        if let savedDurations = state.durationsByPath {
            durationsByPath.merge(savedDurations) { current, _ in current }
        }
        videoIDIndexValid = false
        capturedImportPlaylistBaselines.removeAll()
    }

    func reloadAllFromDisk() {
        durationsByPath.removeAll()
        titlesByPath.removeAll()
        artistsByPath.removeAll()
        albumsByPath.removeAll()
        metadataLoadedPaths.removeAll()
        clearAllThumbnails()
        invalidatePlayabilityCache()
        playlistCovers.removeAll()
        loadPlaylists()
        loadPlaylistCovers()
        loadLibraryState()
        loadLocalFiles()
    }

    // MARK: - Restoring a backup

    nonisolated static func canLoadRecord(name: String, data: Data) -> Bool {
        name == "playlists.json"
            ? (try? JSONDecoder().decode([Playlist].self, from: data)) != nil
            : (try? JSONDecoder().decode(LibraryPersistedState.self, from: data)) != nil
    }

    /// Moves a restored library into place without a delayed save writing the old playlists and likes over it.
    @MainActor
    func installRestoredLibrary(replacing: Bool, records: [String: Data], moveFiles: () throws -> Void) throws {
        // Saves whatever is pending and waits for it, so nothing is left to write during the move.
        flushStateBeforeTermination()
        try moveFiles()
        if replacing {
            reloadAllFromDisk()
            MusicPlayerShortcuts.updateAppShortcutParameters()
            return
        }
        let decoder = JSONDecoder()
        if let data = records["library_state.json"], let backup = try? decoder.decode(LibraryPersistedState.self, from: data) {
            let merged = Self.merging(Self.recoveringStreamLikes(in: backup), into: snapshotLibraryState())
            likedPaths = Set(merged.likedPaths)
            likedStreams = merged.likedStreams ?? []
            recentPaths = merged.recentPaths
            customMetadataByPath = merged.customMetadataByPath
            listeningHistory = merged.listeningHistory ?? []
            lastPlayedAtByPath = merged.lastPlayedAtByPath ?? [:]
            videoIDIndexValid = false
        }
        if let data = records["playlists.json"], let backup = try? decoder.decode([Playlist].self, from: data) {
            playlists = Self.merging(backup, into: playlists)
            loadPlaylistCovers()
        }
        loadLocalFiles()
        flushStateBeforeTermination()
        scheduleSpotlightReindex()
        MusicPlayerShortcuts.updateAppShortcutParameters()
    }

    /// Adds the backup's playlists, and the songs missing from the ones that are still here. Nothing is taken out.
    nonisolated static func merging(_ backup: [Playlist], into current: [Playlist]) -> [Playlist] {
        var merged = current
        for playlist in backup {
            guard let index = merged.firstIndex(where: { $0.id == playlist.id })
                ?? merged.firstIndex(where: { $0.name.caseInsensitiveCompare(playlist.name) == .orderedSame }) else {
                merged.append(playlist)
                continue
            }
            // Older playlists list a song by its file name alone instead of its full path.
            var present = Set(merged[index].itemFileNames)
            present.formUnion(merged[index].itemFileNames.map { ($0 as NSString).lastPathComponent })
            for path in playlist.itemFileNames where !merged[index].itemFileNames.contains(path) {
                if !path.contains("/"), present.contains(path) { continue }
                merged[index].itemFileNames.append(path)
            }
            if merged[index].customCoverFileName == nil { merged[index].customCoverFileName = playlist.customCoverFileName }
        }
        return merged
    }

    /// Adds the backup's likes, song details and history. What's set now wins where both have something, and the
    /// queue stays as it is.
    nonisolated static func merging(_ backup: LibraryPersistedState, into current: LibraryPersistedState) -> LibraryPersistedState {
        var merged = current
        merged.likedPaths = Array(Set(current.likedPaths).union(backup.likedPaths))
        let streams = current.likedStreams ?? []
        merged.likedStreams = streams + (backup.likedStreams ?? []).filter { like in !streams.contains { $0.id == like.id } }
        let recent = Set(current.recentPaths)
        merged.recentPaths = Array((current.recentPaths + backup.recentPaths.filter { !recent.contains($0) }).prefix(2000))
        merged.customMetadataByPath.merge(backup.customMetadataByPath) { now, _ in now }
        merged.lastPlayedAtByPath = (current.lastPlayedAtByPath ?? [:]).merging(backup.lastPlayedAtByPath ?? [:]) { max($0, $1) }
        let mergedDurations = (current.durationsByPath ?? [:]).merging(backup.durationsByPath ?? [:]) { now, _ in now }
        merged.durationsByPath = mergedDurations.isEmpty ? nil : mergedDurations
        let history = current.listeningHistory ?? []
        let known = Set(history.map(\.id))
        merged.listeningHistory = Array((history + (backup.listeningHistory ?? []).filter { !known.contains($0.id) })
            .sorted { $0.playedAt > $1.playedAt }
            .prefix(35))
        return merged
    }

    /// Saves state asynchronously on `libraryStateSaveQueue` under a background task assertion so
    /// locking the screen or backgrounding never stalls the main actor / audio controls.
    private func flushLibraryStateInBackground() {
        pendingLibraryStateSaveTask?.cancel()
        pendingLibraryStateSaveTask = nil
        let state = snapshotLibraryState()
        let stateFile = libraryStateFile
        let queue = libraryStateSaveQueue
        let playlistsSnapshot = playlists
        let playlistsFile = self.playlistsFile
        var taskID: UIBackgroundTaskIdentifier = .invalid
        taskID = UIApplication.shared.beginBackgroundTask(withName: "MuseJRM.FlushStateBackground") {
            if taskID != .invalid {
                UIApplication.shared.endBackgroundTask(taskID)
                taskID = .invalid
            }
        }
        queue.async {
            stateFile.save(state)
            playlistsFile.save(playlistsSnapshot)
            DispatchQueue.main.async {
                if taskID != .invalid {
                    UIApplication.shared.endBackgroundTask(taskID)
                    taskID = .invalid
                }
            }
        }
    }

    func flushStateBeforeTermination() {
        pendingLibraryStateSaveTask?.cancel()
        pendingLibraryStateSaveTask = nil
        let state = snapshotLibraryState()
        libraryStateSaveQueue.sync { _ = libraryStateFile.save(state) }
        savePlaylists(updateSiriShortcuts: false, synchronous: true)
    }

    private func snapshotLibraryState() -> LibraryPersistedState {
        let savedRelPath: String? = {
            guard let path = currentItem?.relativePath, !path.hasPrefix("__remote__/") else { return nil }
            return path
        }()
        let savedTime: Double? = savedRelPath != nil ? currentTime : nil
        let persistedUpNext = upNextPaths.filter { !$0.hasPrefix(Self.queuedRemotePathPrefix) }
        let persistedManual = manualQueuePaths.filter { !$0.hasPrefix(Self.queuedRemotePathPrefix) }
        return LibraryPersistedState(
            likedPaths: Array(likedPaths),
            recentPaths: recentPaths,
            upNextPaths: persistedUpNext,
            manualQueuePaths: persistedManual,
            customMetadataByPath: customMetadataByPath,
            lastPlaylistID: lastPlaylistID,
            repeatMode: repeatMode,
            lastPlayedRelativePath: savedRelPath,
            lastPlayedTimestamp: savedTime,
            listeningHistory: Array(listeningHistory.prefix(35)),
            lastPlayedAtByPath: lastPlayedAtByPath,
            likedStreams: likedStreams,
            durationsByPath: durationsByPath.isEmpty ? nil : durationsByPath
        )
    }

    private func saveLibraryState() {
        let file = libraryStateFile
        let queue = libraryStateSaveQueue
        pendingLibraryStateSaveTask?.cancel()
        pendingLibraryStateSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, let self else { return }
            let state = self.snapshotLibraryState()
            queue.async { file.save(state) }
        }
    }

    func recordListeningHistory(
        title: String,
        artist: String?,
        relativePath: String? = nil,
        sourceVideoID: String? = nil,
        artworkURL: URL? = nil,
        durationSeconds: Double? = nil
    ) {
        guard !isPlayingJam else { return }
        let cleanTitle = Self.stripYouTubeTagNoise(from: title).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        let cleanArtist = (artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = listeningHistory.first,
           ArtistDatabase.normalizeLookupKey(first.title) == ArtistDatabase.normalizeLookupKey(cleanTitle),
           ArtistDatabase.normalizeLookupKey(first.artist) == ArtistDatabase.normalizeLookupKey(cleanArtist) {
            return
        }
        let entry = ListeningHistoryEntry(
            title: cleanTitle,
            artist: cleanArtist,
            relativePath: relativePath?.hasPrefix("__remote__/") == true ? nil : relativePath,
            sourceVideoID: sourceVideoID,
            artworkURLString: artworkURL?.absoluteString,
            durationSeconds: durationSeconds,
            playedAt: Date()
        )
        listeningHistory.insert(entry, at: 0)
        if listeningHistory.count > 35 {
            listeningHistory = Array(listeningHistory.prefix(35))
        }
        saveLibraryState()
    }

    func clearListeningHistory() {
        listeningHistory.removeAll()
        saveLibraryState()
        statusMessage = "Cleared Listening History"
    }

    private func recordRecent(_ relativePath: String) {
        guard !isPlayingJam else { return }
        lastPlayedAtByPath[relativePath] = Date()
        recentPaths.removeAll { $0 == relativePath }
        recentPaths.insert(relativePath, at: 0)
        if recentPaths.count > 2000 {
            recentPaths = Array(recentPaths.prefix(2000))
        }
        if let item = items.first(where: { $0.relativePath == relativePath }) {
            recordListeningHistory(
                title: item.displayTitle,
                artist: item.artist,
                relativePath: item.relativePath,
                sourceVideoID: customMetadataByPath[item.relativePath]?.sourceVideoID,
                artworkURL: nil,
                durationSeconds: item.durationSeconds ?? durationsByPath[item.relativePath]
            )
        }
        saveLibraryState()
    }

    private func rekeyTrackedPath(from oldPath: String, to newPath: String) {
        if let id = existingIDsByPath.removeValue(forKey: oldPath) {
            existingIDsByPath[newPath] = id
        }
        if let playedAt = lastPlayedAtByPath.removeValue(forKey: oldPath) {
            lastPlayedAtByPath[newPath] = playedAt
        }
        if let dur = durationsByPath.removeValue(forKey: oldPath) {
            durationsByPath[newPath] = dur
        }
        if let title = titlesByPath.removeValue(forKey: oldPath) {
            titlesByPath[newPath] = title
        }
        if let artist = artistsByPath.removeValue(forKey: oldPath) {
            artistsByPath[newPath] = artist
        }
        if let album = albumsByPath.removeValue(forKey: oldPath) {
            albumsByPath[newPath] = album
        }
        if metadataLoadedPaths.remove(oldPath) != nil {
            metadataLoadedPaths.insert(newPath)
        }
        if let thumb = thumbnails[oldPath] {
            removeThumbnail(forPath: oldPath)
            setThumbnail(thumb, forPath: newPath)
        } else {
            removeThumbnail(forPath: oldPath)
        }
        invalidatePlayabilityCache(forPath: oldPath)
        invalidatePlayabilityCache(forPath: newPath)
        if let custom = customMetadataByPath.removeValue(forKey: oldPath) {
            customMetadataByPath[newPath] = custom
        }
        itemsByPath.removeValue(forKey: oldPath)
        itemsByPathValid = false
        fileNameIndexValid = false
        videoIDIndexValid = false
        playlistMembershipCacheValid = false
        if likedPaths.remove(oldPath) != nil {
            likedPaths.insert(newPath)
        }
        recentPaths = recentPaths.map { $0 == oldPath ? newPath : $0 }
        upNextPaths = upNextPaths.map { $0 == oldPath ? newPath : $0 }
        manualQueuePaths = manualQueuePaths.map { $0 == oldPath ? newPath : $0 }
        if resumePlaylistTrackPath == oldPath {
            resumePlaylistTrackPath = newPath
        }

        let oldBasename = URL(fileURLWithPath: oldPath).lastPathComponent
        let hasOtherRootFileWithSameBasename = oldPath.contains("/") && items.contains(where: { $0.relativePath == oldBasename })
        var playlistsChanged = false
        for idx in playlists.indices {
            for itemIdx in playlists[idx].itemFileNames.indices {
                let entry = playlists[idx].itemFileNames[itemIdx]
                if entry == oldPath || (!entry.contains("/") && entry == oldBasename && !hasOtherRootFileWithSameBasename) {
                    playlists[idx].itemFileNames[itemIdx] = newPath
                    playlistsChanged = true
                }
            }
        }
        if playlistsChanged { savePlaylists() }
        PlaylistTimeMachineService.shared.updatePathReferences(from: oldPath, to: newPath)
        Task { @MainActor in
            WholeSongAIService.shared.rekeyPath(from: oldPath, to: newPath)
            SongIdentificationService.shared.rekeyPath(from: oldPath, to: newPath)
            ListeningWrappedService.shared.rekeyPath(from: oldPath, to: newPath)
        }
        saveLibraryState()
    }

    private func rekeyTrackedFolder(from oldFolderPath: String, to newFolderPath: String) {
        let oldPrefix = "\(oldFolderPath)/"
        let newPrefix = "\(newFolderPath)/"
        let affected = Array(existingIDsByPath.keys.filter { $0.hasPrefix(oldPrefix) })
        for oldPath in affected {
            let suffix = String(oldPath.dropFirst(oldPrefix.count))
            rekeyTrackedPath(from: oldPath, to: "\(newPrefix)\(suffix)")
        }
    }

    private func removeTrackedPaths(matching predicate: (String) -> Bool) {
        for key in existingIDsByPath.keys where predicate(key) { existingIDsByPath.removeValue(forKey: key) }
        for key in existingOtherIDsByPath.keys where predicate(key) { existingOtherIDsByPath.removeValue(forKey: key) }
        for key in existingFolderIDsByPath.keys where predicate(key) { existingFolderIDsByPath.removeValue(forKey: key) }
        for key in durationsByPath.keys where predicate(key) { durationsByPath.removeValue(forKey: key) }
        for key in titlesByPath.keys where predicate(key) { titlesByPath.removeValue(forKey: key) }
        for key in artistsByPath.keys where predicate(key) { artistsByPath.removeValue(forKey: key) }
        for key in albumsByPath.keys where predicate(key) { albumsByPath.removeValue(forKey: key) }
        removeThumbnails(where: predicate)
        invalidatePlayabilityCache(where: predicate)
        for key in lastPlayedAtByPath.keys where predicate(key) { lastPlayedAtByPath.removeValue(forKey: key) }
        metadataLoadedPaths = metadataLoadedPaths.filter { !predicate($0) }

        let metadataSnapshotBeforeDelete = customMetadataByPath
        for key in customMetadataByPath.keys where predicate(key) {
            if let cover = customMetadataByPath.removeValue(forKey: key)?.coverFileName {
                try? FileManager.default.removeItem(at: coversDirectoryURL.appendingPathComponent(cover))
            }
        }
        for key in itemsByPath.keys where predicate(key) { itemsByPath.removeValue(forKey: key) }
        itemsByPathValid = false
        fileNameIndexValid = false
        videoIDIndexValid = false
        playlistMembershipCacheValid = false

        let matchedPaths = Set(items.map(\.relativePath).filter(predicate))
        likedPaths = likedPaths.filter { !predicate($0) }
        recentPaths.removeAll(where: predicate)
        upNextPaths.removeAll(where: predicate)
        manualQueuePaths.removeAll(where: predicate)
        if let resumePath = resumePlaylistTrackPath, predicate(resumePath) {
            resumePlaylistTrackPath = nil
        }
        if !matchedPaths.isEmpty {
            Task { @MainActor in WholeSongAIService.shared.removePaths(matching: { matchedPaths.contains($0) }) }
        }

        var affectedPlaylistIDs: [UUID] = []
        for idx in playlists.indices {
            if playlists[idx].itemFileNames.contains(where: predicate) {
                PlaylistTimeMachineService.shared.ensurePreChangeCaptured(
                    for: playlists[idx],
                    items: items,
                    metadataByPath: metadataSnapshotBeforeDelete
                )
                playlists[idx].itemFileNames.removeAll(where: predicate)
                affectedPlaylistIDs.append(playlists[idx].id)
            }
        }
        if !affectedPlaylistIDs.isEmpty {
            savePlaylists()
            for pid in affectedPlaylistIDs {
                if let live = playlists.first(where: { $0.id == pid }) {
                    PlaylistTimeMachineService.shared.recordSnapshot(
                        for: live,
                        items: items,
                        metadataByPath: customMetadataByPath,
                        trigger: .tracksRemoved,
                        summary: "Library file deleted"
                    )
                }
            }
        }
        saveLibraryState()
    }

    // MARK: - Private Helpers

    nonisolated static func sanitizedDisplayName(_ raw: String) -> String {
        let invalidChars = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        var cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: invalidChars)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip leading dots so files/folders can never become hidden dotfiles skipped by scanDirectory.
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sanitizeName(_ raw: String) -> String {
        Self.sanitizedDisplayName(raw)
    }

    private func folderURL(for folderPath: String) -> URL {
        folderPath.isEmpty ? docsURL : docsURL.appendingPathComponent(folderPath, isDirectory: true)
    }

    private func removeFileAtURL(_ fileURL: URL, displayName: String) -> Bool {
        do {
            try FileManager.default.removeItem(at: fileURL)
            statusMessage = "Deleted \(displayName)"
            return true
        } catch {
            errorMessage = "Could not delete file: \(error.localizedDescription)"
            return false
        }
    }

    private func moveRenamedFile(
        from sourceURL: URL,
        folderPath: String,
        currentFileName: String,
        ext: String,
        to rawName: String
    ) -> (newRelativePath: String, displayName: String)? {
        var sanitized = sanitizeName(rawName)
        if !ext.isEmpty, sanitized.lowercased().hasSuffix(".\(ext.lowercased())") {
            sanitized = String(sanitized.dropLast(ext.count + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !sanitized.isEmpty else {
            errorMessage = "Please enter a valid file name."
            return nil
        }

        let newFileName = ext.isEmpty ? sanitized : "\(sanitized).\(ext)"
        guard newFileName != currentFileName else { return nil }

        let parentURL = folderURL(for: folderPath)
        let destinationURL = parentURL.appendingPathComponent(newFileName)
        let isCaseOnlyRename = newFileName.lowercased() == currentFileName.lowercased()
        if !isCaseOnlyRename, FileManager.default.fileExists(atPath: destinationURL.path) {
            errorMessage = "A file named \"\(newFileName)\" already exists."
            return nil
        }

        do {
            if isCaseOnlyRename {
                let tempURL = parentURL.appendingPathComponent(".rename_\(UUID().uuidString).\(ext)")
                try FileManager.default.moveItem(at: sourceURL, to: tempURL)
                try FileManager.default.moveItem(at: tempURL, to: destinationURL)
            } else {
                try FileManager.default.moveItem(at: sourceURL, to: destinationURL)
            }
            let newRel = folderPath.isEmpty ? newFileName : "\(folderPath)/\(newFileName)"
            return (newRel, sanitized)
        } catch {
            errorMessage = "Rename failed: \(error.localizedDescription)"
            return nil
        }
    }

    private func cleanupObservers() {
        playerItemStatusObservation?.invalidate()
        playerItemStatusObservation = nil
        playerReadyStatusObservation?.invalidate()
        playerReadyStatusObservation = nil
        playerTimeControlObservation?.invalidate()
        playerTimeControlObservation = nil
        if let token = timeObserverToken, let player {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let failedToPlayToEndObserver {
            NotificationCenter.default.removeObserver(failedToPlayToEndObserver)
            self.failedToPlayToEndObserver = nil
        }
        if let playbackStalledObserver {
            NotificationCenter.default.removeObserver(playbackStalledObserver)
            self.playbackStalledObserver = nil
        }
    }

    /// Files up to this size are rewritten when tapped (a few dozen ms). Longer mixes wait for the background pass.
    nonisolated static let maxFragmentedBytesRepairedOnTap: Int64 = 15_000_000

    /// AVPlayer reports twice the real length for fragmented YouTube audio (see
    /// `FFmpegMediaService.hasFragmentedMP4Layout`). Returns the real length when that happened, otherwise `nil`.
    nonisolated static func trueDurationIfDoubled(reported: Double, known: Double?) -> Double? {
        guard let known, known.isFinite, known > 5, reported.isFinite,
              abs(reported - known * 2) <= max(1.5, known * 0.01) else { return nil }
        return known
    }

    /// The exact length YouTube writes into its stream links (`dur=168.022`).
    nonisolated static func streamLinkDuration(_ url: URL?) -> Double? {
        guard let url, url.host?.lowercased().contains("googlevideo.com") == true,
              let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                  .queryItems?.first(where: { $0.name == "dur" })?.value,
              let seconds = Double(value), seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    private func attachTimeObserver(to player: AVPlayer, playerItem: AVPlayerItem) {
        // Streams: only the link's own length is exact enough. Saved files: `duration` was just read by FFmpeg.
        let knownDuration = remoteStreamSourceURL == nil ? duration : Self.streamLinkDuration(remoteStreamSourceURL)
        let interval = CMTime(seconds: isInBackground ? 0.5 : 0.05, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self, weak player] time in
            guard let self, let player, self.player === player else { return }
            let elapsed = CMTimeGetSeconds(time)
            if elapsed.isFinite, elapsed >= 0, !self.isScrubbing {
                let settling = Date() < self.seekSettlingUntil
                if !settling || abs(elapsed - self.seekSettlingTarget) <= 0.20 {
                    if settling {
                        self.seekSettlingUntil = .distantPast
                    }
                    if elapsed > 0.1 && !self.hasObservedPlaybackAdvance {
                        self.markPlaybackObservedAdvance()
                        if let currentItem = self.currentItem {
                            self.updateNowPlayingInfo(for: currentItem)
                        }
                    }
                    if elapsed > 0.25, self.remoteLoadWatchdogTask != nil {
                        self.remoteLoadWatchdogTask?.cancel()
                        self.remoteLoadWatchdogTask = nil
                    }
                    if elapsed > 1.5 && self.isInBackground && playerItem.preferredForwardBufferDuration < 5.0 {
                        // Once initial instant start succeeds on Lock Screen, buffer 5s ahead so brief cellular
                        // hiccups never starve the audio stream.
                        playerItem.preferredForwardBufferDuration = 5.0
                    }
                    if self.pendingInitialSeekTime == nil && self.seekStartedAt == nil {
                        if elapsed < self.lastCleanProgressAdvanceAnchor {
                            self.lastCleanProgressAdvanceAnchor = elapsed
                        } else if elapsed - self.lastCleanProgressAdvanceAnchor > 3.0 {
                            self.lastCleanProgressAdvanceAnchor = elapsed
                            self.remoteFreshRetryCount = 0
                        }
                        if elapsed < self.lastPrematureEOFResetAnchor {
                            self.lastPrematureEOFResetAnchor = elapsed
                        } else if elapsed - self.lastPrematureEOFResetAnchor > 10.0 {
                            self.lastPrematureEOFResetAnchor = elapsed
                            self.prematureRemoteEOFRetryCount = 0
                        }
                    }
                    if elapsed > 2.0 {
                        self.consecutiveQuickLocalFailures = 0
                        self.consecutiveQueuedRemoteFailures = 0
                    }
                    if Self.timeWorthPublishing(elapsed, previous: self.currentTime, inBackground: self.isInBackground) {
                        self.currentTime = elapsed
                    }
                }
            }

            var itemDuration = CMTimeGetSeconds(playerItem.duration)
            if let real = Self.trueDurationIfDoubled(reported: itemDuration, known: knownDuration) {
                itemDuration = real
                // Without this the player would sit through a second song's worth of silence before moving on.
                if !playerItem.forwardPlaybackEndTime.isNumeric {
                    playerItem.forwardPlaybackEndTime = CMTime(seconds: real, preferredTimescale: 44_100)
                }
            }
            if itemDuration.isFinite, itemDuration > 0, abs(self.duration - itemDuration) > 0.1 {
                self.duration = itemDuration
                if let path = self.currentItem?.relativePath {
                    self.durationsByPath[path] = itemDuration
                    if !path.hasPrefix("__remote__/"),
                       let idx = self.items.firstIndex(where: { $0.relativePath == path }),
                       abs((self.items[idx].durationSeconds ?? 0) - itemDuration) > 0.5 {
                        self.mutateItemInPlace(at: idx) { $0.durationSeconds = itemDuration }
                    }
                }
                if let currentItem = self.currentItem {
                    self.updateNowPlayingInfo(for: currentItem)
                }
            }
            self.triggerNearEndPrewarmIfNeeded(elapsed: self.currentTime, totalDuration: self.duration)
            self.syncWrappedHeartbeat()
        }
    }

    private func attachEndObserver(to playerItem: AVPlayerItem) {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let playbackStalledObserver {
            NotificationCenter.default.removeObserver(playbackStalledObserver)
            self.playbackStalledObserver = nil
        }
        if let failedToPlayToEndObserver {
            NotificationCenter.default.removeObserver(failedToPlayToEndObserver)
            self.failedToPlayToEndObserver = nil
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            guard let self,
                  self.player?.currentItem === playerItem else { return }
            if self.isActivePlayerRemote,
               self.prematureRemoteEOFRetryCount < 3,
               self.duration > 15,
               !self.isScrubbing {
                let pos = self.livePlaybackTimeNow()
                if pos < self.duration - 4.0 {
                    self.prematureRemoteEOFRetryCount += 1
                    DebugLogBuffer.shared.append(String(format: "MJRM AVPlayer premature remote EOF at %.1f/%.1fs (attempt %d/3); retrying stream", pos, self.duration, self.prematureRemoteEOFRetryCount))
                    self.handleRemotePlaybackFailure(forToken: self.remoteAttemptToken, errorDescription: "Premature remote EOF", resumeAt: pos)
                    return
                }
            }
            self.handlePlaybackEnded()
        }
        playbackStalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            guard let self,
                  self.player?.currentItem === playerItem,
                  self.isPlaying,
                  !self.userDidPause,
                  !self.isAudioInterrupted,
                  !self.isScrubbing else { return }
            self.pauseWrappedSession()
            self.triggerPlaybackStallRecovery(reason: "AVPlayerItemPlaybackStalled")
        }
        failedToPlayToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  self.player?.currentItem === playerItem else { return }
            self.pauseWrappedSession()
            if self.userDidPause {
                self.isPlaying = false
                return
            }
            let err = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
                ?? playerItem.error?.localizedDescription
                ?? "Stream interrupted"
            let resumePos = self.livePlaybackTimeNow()

            // Case 1: Local file (either originally offline OR adopted via adoptSavedCopy while streaming!).
            if let item = self.currentItem,
               !item.relativePath.hasPrefix("__remote__/"),
               FileManager.default.fileExists(atPath: item.fileURL.path) {
                if !FileManager.default.isReadableFile(atPath: item.fileURL.path) {
                    self.needsProtectionRepairRetry = true
                    self.isPlaying = false
                    self.pauseWrappedSession()
                    self.updateNowPlayingInfo(for: item)
                    self.errorMessage = "File is locked while screen is off. Unlock your iPhone once with MuseJRM open to finish updating file permissions."
                    return
                }
                if self.isActivePlayerRemote {
                    DebugLogBuffer.shared.append("MJRM adopted remote stream failed mid-song (\(err)); hot-swapping to local copy at \(String(format: "%.1f", resumePos))s")
                    _ = self.reloadLocalTrackPreservingContext(item, at: resumePos)
                    return
                }
                if !self.didAttemptAudioRescueForCurrentItem && !item.isHLS {
                    self.didAttemptAudioRescueForCurrentItem = true
                    if self.tryEqualizerAudioRescue(for: item, resumingAt: resumePos) {
                        return
                    }
                    self.playWithFFmpegEngine(url: item.fileURL, item: item, headers: nil, resumeAt: resumePos)
                    return
                }
                if DiscoverQueueService.isPlayingFromDiscoverQueueSync {
                    self.consecutiveQuickLocalFailures += 1
                    if self.consecutiveQuickLocalFailures >= 2 {
                        self.isPlaying = false
                        self.pauseWrappedSession()
                        self.updateNowPlayingInfo(for: item)
                        self.errorMessage = "Playback paused after repeated track errors: \(err)"
                        return
                    }
                    self.handlePlaybackEnded()
                } else {
                    self.isPlaying = false
                    self.pauseWrappedSession()
                    self.updateNowPlayingInfo(for: item)
                    self.errorMessage = "Playback error: \(err)"
                }
                return
            }

            // Case 2: Remote stream failure mid-song — recover at `resumePos` instead of restarting at 0:00 or freezing!
            if self.isActivePlayerRemote || self.currentItem?.relativePath.hasPrefix("__remote__/") == true {
                let pathChanged = NetworkStatus.shared.pathGeneration != self.remoteStreamStartPathGeneration
                if !self.remotePlaybackFallbackQueue.isEmpty || (self.remoteFreshRetryCount < 3 && self.remoteFallbackRetryHandler != nil) {
                    self.handleRemotePlaybackFailure(
                        forToken: self.remoteAttemptToken,
                        errorDescription: err,
                        resumeAt: resumePos,
                        skipStaleFallbackCandidates: pathChanged
                    )
                } else if let item = self.currentItem {
                    self.recoverFailedRemoteTrackPlayback(for: item, seekTo: resumePos)
                } else {
                    self.handlePlaybackEnded()
                }
            } else if DiscoverQueueService.isPlayingFromDiscoverQueueSync {
                self.handlePlaybackEnded()
            } else {
                self.isPlaying = false
                self.pauseWrappedSession()
                if let item = self.currentItem {
                    self.updateNowPlayingInfo(for: item)
                }
                self.errorMessage = "Playback error: \(err)"
            }
        }
    }

    /// Bounded mid-song stall recovery for `AVPlayer` (5G dead zones, Wi-Fi <-> 5G IP handoffs, URL expiry, proxy port bounce).
    /// Piggybacks purely on notifications (zero background polling) and strictly honors `userDidPause` & `isAudioInterrupted`.
    private func triggerPlaybackStallRecovery(reason: String) {
        guard isPlaying,
              !userDidPause,
              !isAudioInterrupted,
              !isScrubbing,
              !isUsingEqualizerBackend,
              !isUsingFFmpegBackend,
              let activePlayer = player,
              let activeItem = currentItem else { return }
        pauseWrappedSession()
        if playbackStallRecoveryTask != nil { return }

        let gen = playbackIntentGeneration
        let targetPath = activeItem.relativePath
        let snapBefore = livePlaybackTimeNow()
        let initialBuffered = bufferedAheadSeconds
        DebugLogBuffer.shared.append("MJRM mid-song stall detected (\(reason)) at \(String(format: "%.1f", snapBefore))s")

        playbackStallRecoveryTask = Task { @MainActor [weak self, weak activePlayer] in
            defer { self?.playbackStallRecoveryTask = nil }
            // Step 1: Give healthy cellular buffering 1.5s to self-recover before intervening.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled,
                  let self,
                  let activePlayer,
                  self.player === activePlayer,
                  self.playbackIntentGeneration == gen,
                  self.isPlaying,
                  !self.userDidPause,
                  !self.isAudioInterrupted,
                  !self.isScrubbing,
                  self.currentItem?.relativePath == targetPath else { return }

            if abs(self.livePlaybackTimeNow() - snapBefore) > 0.15 {
                return
            }

            // If a local saved copy was adopted on disk while streaming, immediately hot-swap onto it!
            if self.isActivePlayerRemote,
               !activeItem.relativePath.hasPrefix("__remote__/"),
               FileManager.default.fileExists(atPath: activeItem.fileURL.path) {
                DebugLogBuffer.shared.append("MJRM stall recovery hot-swapping to adopted local copy at \(String(format: "%.1f", snapBefore))s")
                _ = self.reloadLocalTrackPreservingContext(activeItem, at: snapBefore)
                return
            }

            // Step 2: Ensure proxy & audio session are live and nudge AVPlayer once (unless IP/expiry already invalid).
            let pathChanged = NetworkStatus.shared.pathGeneration != self.remoteStreamStartPathGeneration
            let urlExpired: Bool = {
                guard let url = self.remoteStreamSourceURL else { return false }
                return !YouTubeStreamResolver.isStreamURLUnexpired(url)
            }()
            if self.isActivePlayerRemote && (pathChanged || urlExpired) {
                DebugLogBuffer.shared.append("MJRM mid-song stall with \(pathChanged ? "IP/network change" : "expired URL"); re-resolving at \(String(format: "%.1f", snapBefore))s")
                self.handleRemotePlaybackFailure(
                    forToken: self.remoteAttemptToken,
                    errorDescription: pathChanged ? "Network changed" : "Stream URL expired",
                    resumeAt: snapBefore,
                    skipStaleFallbackCandidates: true
                )
                return
            }

            if self.isActivePlayerRemote {
                LocalMediaCacheProxy.shared.start()
            }
            _ = self.tryActivatePlaybackAudioSession()
            let rate = Self.effectivePlaybackRate(self.playbackRate)
            activePlayer.defaultRate = rate
            activePlayer.playImmediately(atRate: rate)

            // Step 3: Wait 3.5s (or 5.0s if buffer is actively growing); if still frozen, recover cleanly at `snapBefore`.
            let waitNs: UInt64 = (self.bufferedAheadSeconds > initialBuffered + 0.5) ? 5_000_000_000 : 3_500_000_000
            try? await Task.sleep(nanoseconds: waitNs)
            guard !Task.isCancelled,
                  self.player === activePlayer,
                  self.playbackIntentGeneration == gen,
                  self.isPlaying,
                  !self.userDidPause,
                  !self.isAudioInterrupted,
                  !self.isScrubbing,
                  self.currentItem?.relativePath == targetPath else { return }

            let snapAfter = self.livePlaybackTimeNow()
            if abs(snapAfter - snapBefore) > 0.15 {
                return
            }

            DebugLogBuffer.shared.append("MJRM mid-song stall persisted at \(String(format: "%.1f", snapAfter))s; forcing recovery")
            if self.isActivePlayerRemote || activeItem.relativePath.hasPrefix("__remote__/") {
                if !self.remotePlaybackFallbackQueue.isEmpty || (self.remoteFreshRetryCount < 3 && self.remoteFallbackRetryHandler != nil) {
                    self.handleRemotePlaybackFailure(
                        forToken: self.remoteAttemptToken,
                        errorDescription: "Stream stalled mid-playback",
                        resumeAt: snapAfter,
                        skipStaleFallbackCandidates: NetworkStatus.shared.pathGeneration != self.remoteStreamStartPathGeneration
                    )
                } else {
                    self.recoverFailedRemoteTrackPlayback(for: activeItem, seekTo: snapAfter)
                }
            } else if !activeItem.isHLS && !self.didAttemptAudioRescueForCurrentItem {
                self.didAttemptAudioRescueForCurrentItem = true
                if !self.tryEqualizerAudioRescue(for: activeItem, resumingAt: snapAfter) {
                    _ = self.reloadLocalTrackPreservingContext(activeItem, at: snapAfter)
                }
            } else {
                self.isPlaying = false
                self.updateNowPlayingInfo(for: activeItem)
            }
        }
    }

    private func restartCurrentTrackFromZero() {
        lastEndedItemID = nil
        mintPlaybackInstanceID()
        seek(to: 0, resumeAfterSeek: true)
    }

    private func shouldTreatLocalEndAsReal() -> Bool {
        guard let item = currentItem, !item.relativePath.hasPrefix("__remote__/") else {
            return true
        }
        let pos = livePlaybackTimeNow()
        let dur = duration > 0 ? duration : (item.durationSeconds ?? 0)
        if dur > 10.0 && pos < 2.0 {
            return false
        }
        return true
    }

    private func handlePlaybackEnded() {
        guard !userDidPause else {
            isPlaying = false
            return
        }
        if !shouldTreatLocalEndAsReal() {
            if let item = currentItem,
               !item.relativePath.hasPrefix("__remote__/"),
               !FileManager.default.isReadableFile(atPath: item.fileURL.path) {
                needsProtectionRepairRetry = true
                isPlaying = false
                pauseWrappedSession()
                updateNowPlayingInfo(for: item)
                errorMessage = "File is locked while screen is off. Unlock your iPhone once with MuseJRM open to finish updating file permissions."
                return
            }
            consecutiveQuickLocalFailures += 1
            DebugLogBuffer.shared.append("MJRM suspicious local end <2s for \(currentItem?.displayTitle ?? "-") (count=\(consecutiveQuickLocalFailures))")
            if consecutiveQuickLocalFailures >= 2 {
                isPlaying = false
                pauseWrappedSession()
                if let currentItem { updateNowPlayingInfo(for: currentItem) }
                errorMessage = "Playback paused after repeated track errors. Tap play to retry."
                return
            }
        } else {
            consecutiveQuickLocalFailures = 0
        }
        holdLockScreenTransitionAssertion()
        // The same song can report "ended" twice (player and stream engine); act on it once.
        let endedID = currentItem?.id
        if let endedID, endedID == lastEndedItemID, Date().timeIntervalSince(lastEndedAt) < 0.6 { return }
        lastEndedItemID = endedID
        lastEndedAt = Date()
        DebugLogBuffer.shared.append(String(format: "MJRM ended %@ at=%.1f/%.1f discover=%@ upNext=%ld",
                                            currentItem?.displayTitle ?? "-", currentTime, duration,
                                            DiscoverQueueService.isPlayingFromDiscoverQueueSync ? "yes" : "no",
                                            upNextPaths.count))
        if !isPlayingJam {
            endWrappedSession(didFinishTrack: true)
        }
        if isPlayingJam, let songEndedHandler, songEndedHandler() {
            isPlaying = false
            if let currentItem { updateNowPlayingInfo(for: currentItem) }
            return
        }
        // In a live Jam, the Jam queue always takes priority over Repeat One, personal manual queue, and Discover Queue.
        if isPlayingJam, let nextHandler = externalQueueNextHandler, nextHandler(false) {
            return
        }
        if repeatMode == .one {
            restartCurrentTrackFromZero()
            return
        }

        let inDiscoverOrExternalMode = DiscoverQueueService.isPlayingFromDiscoverQueueSync || externalQueueNextHandler != nil
        if inDiscoverOrExternalMode {
            // Honor manually queued "Play Next" / "Add to Queue" tracks ahead of Discover Queue or an external queue,
            // without tearing down the active Discover Queue or external queue behind them.
            if !manualQueuePaths.isEmpty, let queued = popNextManualQueuedItem(),
               playPoppedQueueEntry(
                   queued,
                   keepExternalQueue: true,
                   fromDiscoverQueue: DiscoverQueueService.isPlayingFromDiscoverQueueSync
               ) {
                return
            }
        } else if let queued = popNextQueuedItem(),
                  playPoppedQueueEntry(queued, keepExternalQueue: false, fromDiscoverQueue: false) {
            // In personal mode, pop `upNextPaths` directly so playback preserves the exact visible order
            // (including after drag-to-reorder) while keeping `manualQueuePaths` strictly synced.
            return
        }

        if DiscoverQueueService.isPlayingFromDiscoverQueueSync {
            if pendingAutoDiscoverTask != nil {
                return
            }
            let seed = currentItem
            isPlaying = false
            startTransitionSilenceBridge()
            let taskID = UUID()
            activeAutoDiscoverTaskID = taskID
            pendingAutoDiscoverTask = Task { @MainActor [weak self] in
                guard let self else { return }
                self.isExecutingAutoDiscoverTask = true
                defer {
                    if self.activeAutoDiscoverTaskID == taskID {
                        self.isExecutingAutoDiscoverTask = false
                        self.pendingAutoDiscoverTask = nil
                        self.activeAutoDiscoverTaskID = nil
                    }
                }
                let started = await DiscoverQueueService.shared.playNextAutoDiscover(after: seed, forceAdvance: false)
                guard !Task.isCancelled, !self.userDidPause else { return }
                if !started {
                    if self.activeQueue.count > 1 || self.repeatMode == .all {
                        self.playFallbackActiveQueue(fromQueueOnly: false)
                    } else {
                        self.seek(to: 0)
                        if let currentItem = self.currentItem {
                            self.updateNowPlayingInfo(for: currentItem)
                        }
                        BackgroundWorkCoordinator.shared.refreshBackgroundState()
                    }
                }
            }
            return
        }

        if let nextHandler = externalQueueNextHandler, nextHandler(false) {
            return
        }

        if let queued = popNextQueuedItem(),
           playPoppedQueueEntry(queued, keepExternalQueue: false, fromDiscoverQueue: false) {
            return
        }

        // Continue into Discover Queue when streaming online without an offline queue, OR when
        // the active playlist/queue only has 1 song and Up Next is empty (so we play new music instead of replaying the same track).
        if shouldAutoContinueWithDiscover || shouldFallbackSingleTrackToDiscover {
            if pendingAutoDiscoverTask != nil {
                return
            }
            let seed = currentItem
            isPlaying = false
            startTransitionSilenceBridge()
            let taskID = UUID()
            activeAutoDiscoverTaskID = taskID
            pendingAutoDiscoverTask = Task { @MainActor [weak self] in
                guard let self else { return }
                self.isExecutingAutoDiscoverTask = true
                defer {
                    if self.activeAutoDiscoverTaskID == taskID {
                        self.isExecutingAutoDiscoverTask = false
                        self.pendingAutoDiscoverTask = nil
                        self.activeAutoDiscoverTaskID = nil
                    }
                }
                let started = await DiscoverQueueService.shared.playNextAutoDiscover(after: seed, forceAdvance: true)
                guard !Task.isCancelled, !self.userDidPause else { return }
                if !started {
                    if self.activeQueue.count > 1 {
                        self.playFallbackActiveQueue(fromQueueOnly: false)
                    } else if self.repeatMode == .all {
                        self.restartCurrentTrackFromZero()
                    } else {
                        self.finishPlaybackAtEndOfQueue()
                    }
                }
            }
            return
        }

        if activeQueue.count > 1 {
            playFallbackActiveQueue(fromQueueOnly: false)
            return
        }

        if repeatMode == .all {
            restartCurrentTrackFromZero()
        } else {
            finishPlaybackAtEndOfQueue()
        }
    }

    private func uniqueDestinationURL(for fileName: String, inFolder folderPath: String) -> URL {
        let baseFolder = folderURL(for: folderPath)
        let nsName = fileName as NSString
        let baseName = nsName.deletingPathExtension
        let ext = nsName.pathExtension

        var candidate = baseFolder.appendingPathComponent(fileName)
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let nextName = ext.isEmpty ? "\(baseName) (\(counter))" : "\(baseName) (\(counter)).\(ext)"
            candidate = baseFolder.appendingPathComponent(nextName)
            counter += 1
        }
        return candidate
    }

    private func updateNowPlayingInfo(for item: MediaItem) {
        let custom = customMetadataByPath[item.relativePath]
        let resolvedTitle = custom?.title ?? item.metadataTitle ?? titlesByPath[item.relativePath] ?? item.name
        let resolvedArtist = custom?.artist ?? item.artist ?? artistsByPath[item.relativePath] ?? (item.isVideo ? "MuseJRM Video" : "Unknown artist")
        let resolvedAlbum = custom?.album ?? item.album ?? albumsByPath[item.relativePath]
        let omitQueueBounds = DiscoverQueueService.isPlayingFromDiscoverQueueSync || shouldAutoContinueWithDiscover
        let queue = omitQueueBounds ? [] : activeQueue
        let queueIdx = omitQueueBounds ? nil : queue.firstIndex(where: { $0.relativePath == item.relativePath })
        let queueCount = (omitQueueBounds || queue.isEmpty) ? nil : queue.count
        let isBufferingRemoteAtStart = item.relativePath.hasPrefix("__remote__/")
            && !hasObservedPlaybackAdvance
            && currentTime <= 0.05
        let effectiveRate = (isPlaying && !isBufferingRemoteAtStart && !isAudioInterrupted && playerIsRunning != false)
            ? Double(playbackRate)
            : 0.0
        NowPlayingManager.updateNowPlayingInfo(
            title: resolvedTitle,
            artist: resolvedArtist,
            album: resolvedAlbum,
            duration: duration,
            elapsed: isScrubbing ? currentTime : livePlaybackTimeNow(),
            artworkImage: thumbnails[item.relativePath],
            playbackRate: effectiveRate,
            mediaType: item.isVideo ? .movie : .music,
            isFavorite: isFavorite(item),
            queueIndex: queueIdx,
            queueCount: queueCount
        )
    }

    private func setupEqualizerCallbacks() {
        equalizerPlayer.onProgressUpdate = { [weak self] elapsed, totalDuration in
            guard let self, self.isUsingEqualizerBackend, !self.isScrubbing else { return }
            if elapsed > 0.1 && !self.hasObservedPlaybackAdvance {
                self.markPlaybackObservedAdvance()
                if let currentItem = self.currentItem {
                    self.updateNowPlayingInfo(for: currentItem)
                }
            }
            if elapsed > 2.0 {
                self.consecutiveQuickLocalFailures = 0
                self.consecutiveQueuedRemoteFailures = 0
            }
            if Self.timeWorthPublishing(elapsed, previous: self.currentTime, inBackground: self.isInBackground) {
                self.currentTime = elapsed
            }
            if totalDuration > 0, abs(self.duration - totalDuration) > 0.1 {
                self.duration = totalDuration
                if let path = self.currentItem?.relativePath {
                    self.durationsByPath[path] = totalDuration
                }
                if let currentItem = self.currentItem {
                    self.updateNowPlayingInfo(for: currentItem)
                }
            }
            self.triggerNearEndPrewarmIfNeeded(elapsed: elapsed, totalDuration: totalDuration > 0 ? totalDuration : self.duration)
            self.syncWrappedHeartbeat()

            if !self.crossfadeTriggeredForCurrentTrack,
               self.isPlaying,
               AppSettings.isCrossfadeEnabled,
               self.repeatMode != .one,
               self.externalQueueNextHandler == nil {
                let fadeSec = AppSettings.storedCrossfadeDuration
                let rate = Double(max(0.25, self.playbackRate))
                if totalDuration > (fadeSec * rate) + 1.5,
                   elapsed > 0.5,
                   ((totalDuration - elapsed) / rate) <= fadeSec {
                    self.performAutomaticCrossfade(duration: fadeSec)
                }
            }
        }

        equalizerPlayer.onPlaybackEnded = { [weak self] in
            guard let self,
                  self.isUsingEqualizerBackend,
                  !self.userDidPause,
                  !self.isAudioInterrupted else { return }
            self.handlePlaybackEnded()
        }

        equalizerPlayer.onPlaybackStalled = { [weak self] in
            guard let self,
                  self.isUsingEqualizerBackend,
                  self.isPlaying,
                  !self.userDidPause,
                  !self.isAudioInterrupted,
                  self.interruptionResumeTask == nil else { return }
            self.pauseWrappedSession()
            DebugLogBuffer.shared.append("MJRM EqualizerAudioPlayer render clock stalled; triggering bounded recovery")
            self.resumeAfterInterruptionWithRetries()
        }

        equalizerPlayer.onConfigurationPause = { [weak self] in
            guard let self, self.isUsingEqualizerBackend else { return }
            self.pauseWrappedSession()
            self.currentTime = self.equalizerPlayer.currentTime
            self.isPlaying = false
            if let currentItem = self.currentItem {
                self.updateNowPlayingInfo(for: currentItem)
            }
            if !self.userDidPause && !self.isAudioInterrupted {
                self.holdLockScreenTransitionAssertion()
                // Record recovery intent BEFORE the 0.15s delay so if `.began` arrives milliseconds later
                // (e.g. Siri switching Bluetooth A2DP -> HFP), we preserve `shouldResumeAfterInterruption = true`.
                self.isRecoveringFromConfigChange = true
                self.lastUnintendedConfigPauseAt = Date()
                let delaySeconds: TimeInterval = self.shouldResumeAfterInterruption ? 0.05 : 0.15
                DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds) { [weak self] in
                    guard let self,
                          self.isUsingEqualizerBackend,
                          !self.isPlaying,
                          !self.userDidPause,
                          !self.isAudioInterrupted else { return }
                    self.resumeAfterInterruptionWithRetries()
                }
            } else {
                Task { @MainActor in BackgroundWorkCoordinator.shared.refreshBackgroundState() }
            }
        }
    }

    private func peekNextCrossfadeCandidate() -> (item: MediaItem, fromUserQueue: Bool)? {
        if DiscoverQueueService.isPlayingFromDiscoverQueueSync {
            return nil
        }
        if let queued = upNextItems.first {
            return (queued, true)
        }
        if shouldAutoContinueWithDiscover {
            return nil
        }
        let queue = activeQueue
        guard !queue.isEmpty else { return nil }
        if isShuffleEnabled, queue.count > 1 {
            // Peek only: the bag syncs once the crossfaded song becomes current, so the choice stays consistent.
            if let shuffledNext = nextShuffledItem(from: queue, consume: false, allowNewCycle: repeatMode == .all) {
                return (shuffledNext, false)
            }
            return nil
        }
        guard let index = currentQueueAnchorIndex(in: queue) else {
            return queue.first.map { ($0, false) }
        }
        let nextIndex = index + 1
        if nextIndex < queue.count {
            return (queue[nextIndex], false)
        }
        if repeatMode == .all, let first = queue.first, queue.count > 1 {
            return (first, false)
        }
        return nil
    }

    private func performAutomaticCrossfade(duration fadeSec: Double) {
        crossfadeTriggeredForCurrentTrack = true
        guard let candidate = peekNextCrossfadeCandidate() else { return }
        let nextItem = candidate.item
        guard !nextItem.isVideo,
              !nextItem.prefersFFmpegEngine,
              isPlayableCachedMediaItem(nextItem) else {
            return
        }

        Self.ensureLockScreenReadableProtection(at: nextItem.fileURL)

        do {
            equalizerPlayer.setPlaybackRate(playbackRate)
            try equalizerPlayer.crossfadeTo(url: nextItem.fileURL, duration: fadeSec)
            if candidate.fromUserQueue {
                _ = popNextQueuedItem()
            }
            if !isPlayingJam {
                endWrappedSession(didFinishTrack: true)
            }
            cancelScrubbing()
            playbackIntentGeneration &+= 1
            mintPlaybackInstanceID()
            isUsingEqualizerBackend = true
            remoteStreamSourceURL = nil
            remoteStreamProxiedPort = nil
            currentItem = nextItem
            if let playlistID = activePlaylistID,
               let pl = playlists.first(where: { $0.id == playlistID }),
               playlistContains(nextItem, in: pl) {
                resumePlaylistTrackPath = nextItem.relativePath
            }
            if isShuffleEnabled {
                shuffleBag.sync(
                    queue: activeQueue.map(\.relativePath),
                    current: nextItem.relativePath,
                    contextKey: shuffleContextKey
                )
            }
            currentTime = 0
            duration = equalizerPlayer.duration > 0 ? equalizerPlayer.duration : (nextItem.durationSeconds ?? 0)
            isPlaying = true
            stopTransitionSilenceBridge()
            crossfadeTriggeredForCurrentTrack = false
            recordRecent(nextItem.relativePath)
            ensureThumbnailLoaded(for: nextItem, maxDimension: 600)
            updateNowPlayingInfo(for: nextItem)
            syncWrappedSessionStart(for: nextItem)
            Task { @MainActor in WholeSongAIService.shared.handlePlaybackStarted(for: nextItem) }
            DiscoverQueueService.syncModeForNewTrack(fromDiscoverQueue: false)
            Task { @MainActor in DiscoverQueueService.shared.handleNowPlayingChanged(to: nextItem, fromDiscoverQueue: false) }
        } catch {
            crossfadeTriggeredForCurrentTrack = true
        }
    }

    private func resolvedTitleAndRawArtist(for item: MediaItem) -> (title: String, rawArtist: String?) {
        let custom = customMetadataByPath[item.relativePath]
        let title = custom?.title ?? item.metadataTitle ?? titlesByPath[item.relativePath] ?? item.name
        let artist = custom?.artist ?? item.artist ?? artistsByPath[item.relativePath]
        return (title, artist)
    }

    private var effectiveWrappedPlaybackRate: Double {
        Double(Self.effectivePlaybackRate(playbackRate))
    }

    private func wrappedMediaTimeNow() -> Double? {
        let t = livePlaybackTimeNow()
        return (t.isFinite && t >= 0) ? t : nil
    }

    private func wrappedTrackDuration(for item: MediaItem) -> Double? {
        if duration.isFinite && duration > 0 {
            return duration
        }
        if let itemDur = item.durationSeconds, itemDur.isFinite, itemDur > 0 {
            return itemDur
        }
        return nil
    }

    private func mintPlaybackInstanceID() {
        currentPlaybackInstanceID &+= 1
        if currentPlaybackInstanceID == 0 {
            currentPlaybackInstanceID = 1
        }
    }

    private func isConfirmedPlayingForWrapped(nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard isPlaying,
              !isPlayingJam,
              !isAudioInterrupted,
              !userDidPause,
              !isScrubbing,
              seekStartedAt == nil,
              transitionSilencePlayer?.isPlaying != true,
              let item = currentItem,
              !item.relativePath.contains("/pending/"),
              isPlayerConfirmedPlaying else {
            return false
        }
        let isRemote = isActivePlayerRemote || item.relativePath.hasPrefix("__remote__/")
        if isUsingFFmpegBackend {
            guard hasObservedPlaybackAdvance, (nowUptime - lastFFmpegAdvanceUptime) < 1.5 else {
                return false
            }
        } else if isRemote {
            guard hasObservedPlaybackAdvance else {
                return false
            }
        }
        return true
    }

    private func pauseWrappedSession() {
        hasActiveWrappedSession = false
        ListeningWrappedService.shared.pauseSession(
            mediaTime: wrappedMediaTimeNow(),
            playbackRate: effectiveWrappedPlaybackRate
        )
    }

    private func endWrappedSession(didFinishTrack: Bool) {
        hasActiveWrappedSession = false
        ListeningWrappedService.shared.endSession(
            didFinishTrack: didFinishTrack,
            mediaTime: wrappedMediaTimeNow(),
            playbackRate: effectiveWrappedPlaybackRate,
            trackDuration: currentItem.flatMap { wrappedTrackDuration(for: $0) }
        )
    }

    private func adoptWrappedActiveTrack(fromOldPath oldPath: String, to newItem: MediaItem) {
        guard !isPlayingJam else { return }
        let meta = resolvedTitleAndRawArtist(for: newItem)
        ListeningWrappedService.shared.adoptActiveTrack(
            fromOldPath: oldPath,
            to: newItem,
            resolvedTitle: meta.title,
            resolvedArtistTag: meta.rawArtist,
            isArtistVerified: isArtistVerified(for: newItem),
            customGenre: customMetadataByPath[newItem.relativePath]?.genre
        )
    }

    private func syncWrappedSessionStart(for item: MediaItem) {
        guard !isPlayingJam,
              !isAudioInterrupted,
              !userDidPause,
              !isScrubbing,
              !item.relativePath.contains("/pending/"),
              transitionSilencePlayer?.isPlaying != true else { return }
        if currentPlaybackInstanceID == 0 {
            mintPlaybackInstanceID()
        }
        let meta = resolvedTitleAndRawArtist(for: item)
        hasActiveWrappedSession = true
        lastWrappedHeartbeatUptime = ProcessInfo.processInfo.systemUptime
        ListeningWrappedService.shared.beginOrResumeSession(
            for: item,
            resolvedTitle: meta.title,
            resolvedArtistTag: meta.rawArtist,
            isArtistVerified: isArtistVerified(for: item),
            customGenre: customMetadataByPath[item.relativePath]?.genre,
            playbackInstanceID: currentPlaybackInstanceID,
            mediaTime: wrappedMediaTimeNow(),
            playbackRate: effectiveWrappedPlaybackRate,
            trackDuration: wrappedTrackDuration(for: item)
        )
    }

    private func syncWrappedHeartbeat() {
        guard !isPlayingJam else { return }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        guard let item = currentItem, isConfirmedPlayingForWrapped(nowUptime: nowUptime) else {
            if hasActiveWrappedSession {
                pauseWrappedSession()
            }
            return
        }
        guard nowUptime - lastWrappedHeartbeatUptime >= 0.50 else { return }
        lastWrappedHeartbeatUptime = nowUptime
        if currentPlaybackInstanceID == 0 {
            mintPlaybackInstanceID()
        }
        let meta = resolvedTitleAndRawArtist(for: item)
        hasActiveWrappedSession = true
        ListeningWrappedService.shared.recordPlaybackHeartbeat(
            for: item,
            resolvedTitle: meta.title,
            resolvedArtistTag: meta.rawArtist,
            isArtistVerified: isArtistVerified(for: item),
            customGenre: customMetadataByPath[item.relativePath]?.genre,
            isPlaying: true,
            playbackInstanceID: currentPlaybackInstanceID,
            mediaTime: wrappedMediaTimeNow(),
            playbackRate: effectiveWrappedPlaybackRate,
            trackDuration: wrappedTrackDuration(for: item)
        )
    }

    private func setupRemoteCommands() {
        NowPlayingManager.setupRemoteCommands(
            onPlay: { [weak self] in
                guard let self else { return }
                if self.currentItem != nil {
                    self.resume()
                } else if AppSettings.isAutoPlayOnBluetoothEnabled {
                    _ = self.startBluetoothAutoPlay(forceTakeover: true)
                }
            },
            onPause: { [weak self] in self?.pause() },
            onNext: { [weak self] in self?.playNext() },
            onPrev: { [weak self] in self?.playPrevious() },
            onTogglePlayPause: { [weak self] in self?.togglePlayPause() },
            onSeek: { [weak self] time in
                guard let self else { return }
                let clamped: Double
                if self.duration.isFinite && self.duration > 0 {
                    clamped = min(max(0, time), max(0, self.duration - 1.0))
                } else {
                    clamped = max(0, time)
                }
                self.seek(to: clamped)
            },
            onLikeToggle: { [weak self] in
                guard let self, let item = self.currentItem else { return }
                self.toggleFavorite(item)
            },
            onChangeRate: { [weak self] rate in
                self?.setPlaybackRate(rate)
            }
        )
    }

    @MainActor
    private func loadMetadataAndThumbnails(for snapshot: [MediaItem]) async {
        let pinned = pinnedThumbnailPaths()
        var eagerCoverDecodes = thumbnails.count
        var persistedCoverCount = 0
        var persistedDurationCount = 0
        for item in snapshot {
            if Task.isCancelled { break }
            let path = item.relativePath

            let isPriorityCover = pinned.contains(path)
            let canDecodeCoverNow = isPriorityCover || eagerCoverDecodes < 220
            let coverFile = customMetadataByPath[path]?.coverFileName
            let needsCover = canDecodeCoverNow && coverFile != nil && thumbnails[path] == nil
            let needsDuration = durationsByPath[path] == nil
            let needsMetadata = !metadataLoadedPaths.contains(path)
            if !needsCover && !needsDuration && !needsMetadata {
                continue
            }

            if let coverFile,
               needsCover {
                let coverURL = coversDirectoryURL.appendingPathComponent(coverFile)
                let customImage = await Task.detached(priority: .utility) { () -> UIImage? in
                    _ = Self.ensureLockScreenReadableProtection(at: coverURL)
                    guard let data = try? Data(contentsOf: coverURL) else { return nil }
                    return UIImage(data: data)
                }.value
                if let customImage {
                    cacheThumbnail(customImage, forPath: path, maxDimension: isPriorityCover ? 600 : 280)
                    eagerCoverDecodes += 1
                }
            }

            if !needsDuration && !needsMetadata {
                continue
            }

            let asset = AVURLAsset(url: item.fileURL)

            if needsDuration {
                var resolvedSec: Double?
                if !item.isHLS {
                    // Rewrite songs saved by older builds in the form that shows double length, unless a player has it open.
                    let isOpenInPlayer = currentItem?.relativePath == path
                        && (player != nil || isUsingEqualizerBackend || isUsingFFmpegBackend)
                    var repairedSec: Double?
                    if !isOpenInPlayer && !item.isVideo {
                        repairedSec = await Task.detached(priority: .utility) {
                            FFmpegMediaService.repairInflatedM4ADurationInPlace(url: item.fileURL)
                        }.value
                    }
                    if let repairedSec {
                        LyricsLengthMigration.keepLyrics(for: item, trueDuration: repairedSec)
                        resolvedSec = repairedSec
                    } else {
                        resolvedSec = await Task.detached(priority: .utility) {
                            FFmpegMediaService.probeMetadata(for: item.fileURL)?.durationSeconds
                        }.value
                    }
                }
                if resolvedSec == nil, !item.prefersFFmpegEngine, let loadedDuration = try? await asset.load(.duration) {
                    let sec = CMTimeGetSeconds(loadedDuration)
                    if sec.isFinite, sec > 0 { resolvedSec = sec }
                }
                if let seconds = resolvedSec, seconds > 0 {
                    durationsByPath[path] = seconds
                    persistedDurationCount += 1
                    if persistedDurationCount % 25 == 0 { saveLibraryState() }
                    if let idx = items.firstIndex(where: { $0.relativePath == path }) {
                        mutateItemInPlace(at: idx) { $0.durationSeconds = seconds }
                    }
                    if currentItem?.relativePath == path {
                        currentItem?.durationSeconds = seconds
                        duration = seconds
                        updateNowPlayingInfo(for: items.first(where: { $0.relativePath == path }) ?? item)
                    }
                }
            }

            if !metadataLoadedPaths.contains(path) {
                let metadata = await extractMetadata(from: item.fileURL)
                metadataLoadedPaths.insert(path)
                var shouldRefreshNowPlaying = false

                if let image = metadata.artwork {
                    if customMetadataByPath[path]?.coverFileName == nil {
                        persistCoverImage(
                            image,
                            forPath: path,
                            maxDimension: isPriorityCover ? 600 : 420,
                            saveState: false
                        )
                        persistedCoverCount += 1
                        if persistedCoverCount % 15 == 0 { saveLibraryState() }
                        eagerCoverDecodes += 1
                        shouldRefreshNowPlaying = true
                    } else if thumbnails[path] == nil, (isPriorityCover || eagerCoverDecodes < 220) {
                        cacheThumbnail(image, forPath: path, maxDimension: isPriorityCover ? 600 : 280)
                        eagerCoverDecodes += 1
                        shouldRefreshNowPlaying = true
                    }
                } else if thumbnails[path] == nil,
                          customMetadataByPath[path]?.coverFileName == nil,
                          (isPriorityCover || eagerCoverDecodes < 120),
                          let vid = customMetadataByPath[path]?.sourceVideoID,
                          !vid.isEmpty,
                          !failedYouTubeThumbnailIDs.contains(vid) {
                    if let ytImg = await Self.fetchYouTubeFallbackArtwork(videoID: vid) {
                        persistCoverImage(
                            ytImg,
                            forPath: path,
                            maxDimension: isPriorityCover ? 600 : 420,
                            saveState: false
                        )
                        persistedCoverCount += 1
                        if persistedCoverCount % 15 == 0 { saveLibraryState() }
                        eagerCoverDecodes += 1
                        shouldRefreshNowPlaying = true
                    } else {
                        failedYouTubeThumbnailIDs.insert(vid)
                    }
                }

                let customEntry = customMetadataByPath[path]
                let isYouTubeLinked = (customEntry?.sourceVideoID != nil || customEntry?.uploaderName != nil)
                let sanitizedLocal: ArtistDatabase.YouTubeTrackMetadata? = {
                    guard !item.isVideo && !isArtistVerified(for: item) else { return nil }
                    let rawMetaArtistTag = ArtistDatabase.isUnknownArtistPlaceholder(metadata.artist) ? nil : metadata.artist
                    if isYouTubeLinked {
                        return ArtistDatabase.sanitizeYouTubeTrackDetails(
                            rawTitle: metadata.title,
                            rawAuthor: rawMetaArtistTag
                        )
                    }
                    return ArtistDatabase.sanitizeLocalFileTrackDetails(
                        rawTitle: metadata.title,
                        rawArtistTag: rawMetaArtistTag,
                        fileName: item.name,
                        ignoredChannels: ListeningWrappedService.shared.ignoredChannels
                    )
                }()

                let effectiveMetaTitle = (sanitizedLocal?.title.isEmpty == false ? sanitizedLocal!.title : metadata.title)
                if customMetadataByPath[path]?.title == nil,
                   titlesByPath[path] == nil,
                   effectiveMetaTitle != item.name {
                    titlesByPath[path] = effectiveMetaTitle
                    if let idx = items.firstIndex(where: { $0.relativePath == path }) {
                        mutateItemInPlace(at: idx) { $0.metadataTitle = effectiveMetaTitle }
                    }
                    if currentItem?.relativePath == path {
                        currentItem?.metadataTitle = effectiveMetaTitle
                        shouldRefreshNowPlaying = true
                    }
                }

                let rawMetaArtist: String? = {
                    if let sanitizedArtist = sanitizedLocal?.artist, !sanitizedArtist.isEmpty {
                        return sanitizedArtist
                    }
                    guard !ArtistDatabase.isUnknownArtistPlaceholder(metadata.artist),
                          !ArtistDatabase.isJunkArtistString(metadata.artist),
                          !ArtistDatabase.isExactKnownChannel(metadata.artist) else {
                        return nil
                    }
                    return metadata.artist
                }()
                if !item.isVideo,
                   customMetadataByPath[path]?.artist == nil,
                   let cleanMetaArtist = rawMetaArtist,
                   artistsByPath[path] == nil {
                    artistsByPath[path] = cleanMetaArtist
                    if let idx = items.firstIndex(where: { $0.relativePath == path }) {
                        mutateItemInPlace(at: idx) { $0.artist = cleanMetaArtist }
                    }
                    if currentItem?.relativePath == path {
                        currentItem?.artist = cleanMetaArtist
                        shouldRefreshNowPlaying = true
                    }
                }

                if customMetadataByPath[path]?.album == nil,
                   let metaAlbum = metadata.album,
                   !metaAlbum.isEmpty,
                   albumsByPath[path] == nil {
                    albumsByPath[path] = metaAlbum
                    if let idx = items.firstIndex(where: { $0.relativePath == path }) {
                        mutateItemInPlace(at: idx) { $0.album = metaAlbum }
                    }
                    if currentItem?.relativePath == path {
                        currentItem?.album = metaAlbum
                        shouldRefreshNowPlaying = true
                    }
                }

                if shouldRefreshNowPlaying, currentItem?.relativePath == path {
                    updateNowPlayingInfo(for: currentItem ?? item)
                }
            }
        }
        if persistedCoverCount > 0 || persistedDurationCount > 0 {
            saveLibraryState()
        }
    }

    private static func diskSize(at url: URL) -> Int64 {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        if let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let child as URL in enumerator {
                let sz = (try? child.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                total += Int64(sz)
            }
        }
        return total
    }
}

private final class WeakManagerBox: @unchecked Sendable {
    weak var value: MediaManager?
    init(_ value: MediaManager) {
        self.value = value
    }
}

@MainActor
private final class KSMEPlayerBridge: MediaPlayerDelegate {
    private let managerBox: WeakManagerBox

    nonisolated init(manager: MediaManager) {
        self.managerBox = WeakManagerBox(manager)
    }

    nonisolated func readyToPlay(player: some MediaPlayerProtocol) {
        let box = managerBox
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                box.value?.handleFFmpegReady(player: player)
            }
        }
    }

    nonisolated func changeLoadState(player: some MediaPlayerProtocol) {
        _ = player
    }

    nonisolated func changeBuffering(player _: some MediaPlayerProtocol, progress: Int) {
        _ = progress
    }

    nonisolated func playBack(player _: some MediaPlayerProtocol, loopCount: Int) {
        _ = loopCount
    }

    nonisolated func finish(player: some MediaPlayerProtocol, error: Error?) {
        let box = managerBox
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                box.value?.handleFFmpegFinish(player: player, error: error)
            }
        }
    }
}
