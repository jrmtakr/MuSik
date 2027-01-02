import Foundation
import Observation
import UIKit

struct DiscoverPlayedEntry: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let videoID: String?
    let normKey: String
    let title: String
    let artist: String
    var playedAt: Date
}

struct DiscoverQueueItem: Identifiable, Hashable, Sendable {
    enum MediaKind: String, Sendable {
        case song = "Song"
        case video = "Video"
    }

    let id: String
    var videoID: String?
    let title: String
    let artist: String
    let album: String?
    let artworkURL: URL?
    let durationSeconds: Double?
    let durationText: String?
    let kind: MediaKind
    let localRelativePath: String?
    let relationReason: String
    var reseedDiscoverQueueOnPlay: Bool = false
}

/// Curates & auto-plays related songs and music videos for whatever track is currently playing.
/// Powers the `Discover Queue` tab inside `UserQueueContentView` and automatically takes over
/// when `MediaManager.upNextItems` (the user's personal Playing Next queue) is empty.
@MainActor
@Observable
final class DiscoverQueueService {
    static let shared = DiscoverQueueService()

    nonisolated private static let autoPlayDefaultsKey = "musicplayer.discoverQueueAutoPlay"
    nonisolated private static let autoPlayManualOptInKey = "musicplayer.discoverQueueAutoPlay.manualOptInV1"
    private static let remixClientVersion = "1.20250311.01.00"
    private static let webUA =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

    private final class PlaybackModeSyncBox: @unchecked Sendable {
        private let lock = NSLock()
        private var playingFromDiscoverQueue = false
        private var autoPlayEnabled: Bool
        private var savedPlaylistID: UUID?

        init(autoPlayEnabled: Bool) {
            self.autoPlayEnabled = autoPlayEnabled
        }

        func snapshotPlayingFromDiscoverQueue() -> Bool {
            lock.lock()
            let val = playingFromDiscoverQueue
            lock.unlock()
            return val
        }

        func setPlayingFromDiscoverQueue(_ value: Bool) {
            lock.lock()
            playingFromDiscoverQueue = value
            if !value {
                savedPlaylistID = nil
            }
            lock.unlock()
        }

        func snapshotAutoPlayEnabled() -> Bool {
            lock.lock()
            let val = autoPlayEnabled
            lock.unlock()
            return val
        }

        func setAutoPlayEnabled(_ value: Bool) {
            lock.lock()
            autoPlayEnabled = value
            lock.unlock()
        }

        func setSavedPlaylistID(_ id: UUID?) {
            lock.lock()
            savedPlaylistID = id
            lock.unlock()
        }

        func exitDiscoverAndConsumeSavedPlaylist() -> UUID? {
            lock.lock()
            playingFromDiscoverQueue = false
            let id = savedPlaylistID
            savedPlaylistID = nil
            lock.unlock()
            return id
        }
    }

    nonisolated static func resolveInitialAutoPlayEnabled(hasManualOptIn: Bool, storedValue: Bool) -> Bool {
        hasManualOptIn && storedValue
    }

    nonisolated private static let syncModeBox = PlaybackModeSyncBox(
        autoPlayEnabled: resolveInitialAutoPlayEnabled(
            hasManualOptIn: UserDefaults.standard.bool(forKey: autoPlayManualOptInKey),
            storedValue: UserDefaults.standard.bool(forKey: autoPlayDefaultsKey)
        )
    )

    nonisolated static var isPlayingFromDiscoverQueueSync: Bool {
        syncModeBox.snapshotPlayingFromDiscoverQueue()
    }

    nonisolated static var isAutoPlayEnabledSync: Bool {
        syncModeBox.snapshotAutoPlayEnabled()
    }

    nonisolated static func syncModeForNewTrack(fromDiscoverQueue: Bool) {
        syncModeBox.setPlayingFromDiscoverQueue(fromDiscoverQueue)
    }

    nonisolated static func exitDiscoverModeSync() -> UUID? {
        syncModeBox.exitDiscoverAndConsumeSavedPlaylist()
    }

    var items: [DiscoverQueueItem] = []
    var seedKey: String = ""
    var seedTitle: String = ""
    var seedArtist: String = ""
    var isLoading: Bool = false
    var isResolvingPlayback: Bool = false
    @ObservationIgnored private var playRequestGeneration = 0
    @ObservationIgnored private var consecutivePlaybackFailures = 0
    private static let maxConsecutivePlaybackFailures = 5
    @ObservationIgnored private var lastPlayAttemptStartedPlayback = false
    @ObservationIgnored private var nextPlayNextSeq = 0
    @ObservationIgnored private var recentPlayNextCompletions: [(seq: Int, path: String)] = []
    var activePlayingID: String?
    var statusMessage: String?

    private func nextPlayNextSequence() -> Int {
        nextPlayNextSeq &+= 1
        return nextPlayNextSeq
    }

    private func insertPlayNextPreservingTapOrder(_ item: MediaItem, sequence: Int) {
        let laterPaths = Set(recentPlayNextCompletions.filter { $0.seq > sequence }.map(\.path))
        MediaManager.shared.addToNextPlay(item, afterPaths: laterPaths)
        recentPlayNextCompletions.removeAll { $0.path == item.relativePath }
        recentPlayNextCompletions.append((sequence, item.relativePath))
        if recentPlayNextCompletions.count > 24 {
            recentPlayNextCompletions.removeFirst(recentPlayNextCompletions.count - 24)
        }
    }

    /// True whenever playback is actively advancing through Discover Queue instead of the user's
    /// personal Playing Next / playlist queue (preserved intact until the user switches back).
    var isPlayingFromDiscoverQueue: Bool = false {
        didSet {
            Self.syncModeBox.setPlayingFromDiscoverQueue(isPlayingFromDiscoverQueue)
        }
    }
    @ObservationIgnored var savedPlaylistIDBeforeDiscover: UUID? {
        didSet {
            Self.syncModeBox.setSavedPlaylistID(savedPlaylistIDBeforeDiscover)
        }
    }

    @ObservationIgnored private var isInitializing = true

    var isAutoPlayEnabled: Bool {
        didSet {
            if !isInitializing {
                UserDefaults.standard.set(true, forKey: Self.autoPlayManualOptInKey)
            }
            UserDefaults.standard.set(isAutoPlayEnabled, forKey: Self.autoPlayDefaultsKey)
            Self.syncModeBox.setAutoPlayEnabled(isAutoPlayEnabled)
        }
    }

    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var discoverMoreTask: Task<Void, Never>?
    @ObservationIgnored private var inFlightDiscoverItemID: String?
    @ObservationIgnored private var requeuedForwardIDs: Set<String> = []
    private(set) var playedEntries: [DiscoverPlayedEntry] = []
    @ObservationIgnored private var playedHistoryIDs: [String] = []
    @ObservationIgnored private var playedNormKeys: Set<String> = []
    @ObservationIgnored private var playedDiscoverStack: [DiscoverQueueItem] = []
    @ObservationIgnored private var usedSeedVideoIDs: Set<String> = []
    /// Songs Discover More has already listed since the queue last changed vibe or ran out of new ones.
    @ObservationIgnored private var shownIDs: Set<String> = []
    @ObservationIgnored private var shownNorms: Set<String> = []
    @ObservationIgnored private var lastSeedItem: MediaItem?
    @ObservationIgnored private var videoIDCacheByNormKey: [String: String] = [:]
    @ObservationIgnored private var pendingHistorySaveTask: Task<Void, Never>?
    @ObservationIgnored private var mayOverwriteHistoryDisk = true
    @ObservationIgnored private var protectedDataObserver: NSObjectProtocol?
    @ObservationIgnored private var networkPathObserver: NSObjectProtocol?

    private static var historyFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("discover_played_history.json")
    }

    private static let maxPersistedHistoryCount = 1000

    private init() {
        let initialEnabled = Self.resolveInitialAutoPlayEnabled(
            hasManualOptIn: UserDefaults.standard.bool(forKey: Self.autoPlayManualOptInKey),
            storedValue: UserDefaults.standard.bool(forKey: Self.autoPlayDefaultsKey)
        )
        self.isAutoPlayEnabled = initialEnabled
        Self.syncModeBox.setAutoPlayEnabled(initialEnabled)
        isInitializing = false
        loadPlayedHistoryFromDisk()
        networkPathObserver = NotificationCenter.default.addObserver(
            forName: NetworkStatus.pathDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.prefetchedStreams.removeAll()
                self.scheduleDeferredPrefetch(afterSeconds: 0.6)
            }
        }
    }

    // MARK: - Queue Source Switching (Personal Queue / Playlist <-> Discover Queue)

    private func pushToPlayedDiscoverStack(_ item: DiscoverQueueItem) {
        if playedDiscoverStack.last?.id == item.id {
            return
        }
        playedDiscoverStack.append(item)
        if playedDiscoverStack.count > 40 {
            playedDiscoverStack.removeFirst(playedDiscoverStack.count - 40)
        }
    }

    private func makeDiscoverItem(from mediaItem: MediaItem, relationReason: String = "Recently Played") -> DiscoverQueueItem {
        let mm = MediaManager.shared
        let clean = cleanedMetadata(for: mediaItem)
        let vid = mm.sourceVideoID(for: mediaItem)
        let isRemote = mediaItem.relativePath.hasPrefix("__remote__/")
        let id: String
        if let vid, !vid.isEmpty {
            id = vid
        } else if !isRemote {
            id = "local:\(mediaItem.relativePath)"
        } else {
            id = mediaItem.relativePath
        }
        return DiscoverQueueItem(
            id: id,
            videoID: vid,
            title: clean.song.isEmpty ? mediaItem.displayTitle : clean.song,
            artist: clean.artist.isEmpty ? (mediaItem.artist ?? "Unknown Artist") : clean.artist,
            album: mediaItem.album,
            artworkURL: nil,
            durationSeconds: mediaItem.durationSeconds,
            durationText: mediaItem.formattedDuration,
            kind: mediaItem.isVideo ? .video : .song,
            localRelativePath: isRemote ? nil : mediaItem.relativePath,
            relationReason: relationReason
        )
    }

    func enterDiscoverPlaybackMode(preservingPlaylistID playlistID: UUID?) {
        if !isPlayingFromDiscoverQueue {
            savedPlaylistIDBeforeDiscover = playlistID
            if let seed = MediaManager.shared.currentItem ?? lastSeedItem {
                pushToPlayedDiscoverStack(makeDiscoverItem(from: seed, relationReason: "Seed"))
            }
        }
        isPlayingFromDiscoverQueue = true
    }

    func switchToPersonalQueue(playNextNow: Bool = false, restorePlaylistID: Bool = true) {
        let mm = MediaManager.shared
        isPlayingFromDiscoverQueue = false
        if restorePlaylistID, let saved = savedPlaylistIDBeforeDiscover {
            mm.activePlaylistID = saved
        }
        savedPlaylistIDBeforeDiscover = nil
        if playNextNow {
            mm.playNext(fromQueueOnly: false)
        }
    }

    func switchToDiscoverQueue(playNextNow: Bool = false) {
        UserDefaults.standard.set(true, forKey: Self.autoPlayManualOptInKey)
        if !isAutoPlayEnabled {
            isAutoPlayEnabled = true
        }
        enterDiscoverPlaybackMode(preservingPlaylistID: MediaManager.shared.activePlaylistID)
        if let current = MediaManager.shared.currentItem, items.isEmpty && !isLoading {
            refreshIfNeeded(for: current, force: true)
        }
        if playNextNow {
            let seed = MediaManager.shared.currentItem
            Task { @MainActor in
                _ = await playNextAutoDiscover(after: seed)
            }
        }
    }

    func setDiscoverAutoPlayEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(true, forKey: Self.autoPlayManualOptInKey)
        isAutoPlayEnabled = enabled
        if enabled {
            switchToDiscoverQueue(playNextNow: false)
        } else if isPlayingFromDiscoverQueue {
            switchToPersonalQueue(playNextNow: false)
        }
    }

    /// Starts a Genre Radio station with a massive shuffled auto-queue (40–65 popular tracks)
    /// and immediately begins playing the selected track (or a random first track).
    func startGenreRadio(
        genre: LookupGenreMatch,
        tracks: [LookupSongMatch],
        startAt index: Int? = nil
    ) async -> Bool {
        guard !tracks.isEmpty else { return false }
        let mm = MediaManager.shared

        let chosenIndex: Int
        let remaining: [LookupSongMatch]
        if let idx = index, tracks.indices.contains(idx) {
            chosenIndex = idx
            var rest = Array(tracks[(idx + 1)...]) + Array(tracks[..<idx])
            rest.shuffle()
            remaining = rest
        } else {
            let shuffled = tracks.shuffled()
            chosenIndex = 0
            remaining = Array(shuffled.dropFirst())
            let first = shuffled[0]
            return await launchGenreRadio(genre: genre, first: first, remaining: remaining, mediaManager: mm)
        }

        return await launchGenreRadio(
            genre: genre,
            first: tracks[chosenIndex],
            remaining: remaining,
            mediaManager: mm
        )
    }

    private func launchGenreRadio(
        genre: LookupGenreMatch,
        first: LookupSongMatch,
        remaining: [LookupSongMatch],
        mediaManager mm: MediaManager
    ) async -> Bool {
        refreshTask?.cancel()
        discoverMoreTask?.cancel()
        discoverMoreTask = nil
        prefetchTask?.cancel()
        requeuedForwardIDs.removeAll()
        isLoading = false
        statusMessage = nil

        forgetShownSongs()
        seedKey = "genre-radio::\(genre.id)"
        seedTitle = "\(genre.displayName) Radio"
        seedArtist = genre.displayName
        usedSeedVideoIDs.removeAll()

        let queueItems: [DiscoverQueueItem] = remaining.map { song in
            let safeDur = TrendingArtistsService.trustworthyExpectedTrackDuration(song.durationSeconds)
            let localPath = mm.findVerifiedLocalMatch(
                title: song.title,
                artist: song.artistName,
                expectedDuration: safeDur
            )?.relativePath
            let durText: String? = song.durationSeconds.flatMap { secs -> String? in
                guard secs.isFinite, secs > 0 else { return nil }
                let total = max(0, Int(secs.rounded()))
                return String(format: "%d:%02d", total / 60, total % 60)
            }
            return DiscoverQueueItem(
                id: "genre-\(genre.id)-\(song.id)",
                videoID: nil,
                title: song.title,
                artist: song.artistName,
                album: song.albumName,
                artworkURL: song.artworkURL,
                durationSeconds: song.durationSeconds,
                durationText: durText,
                kind: .song,
                localRelativePath: localPath,
                relationReason: "\(genre.displayName) Radio"
            )
        }

        items = queueItems
        consecutivePlaybackFailures = 0
        isAutoPlayEnabled = true
        enterDiscoverPlaybackMode(preservingPlaylistID: mm.activePlaylistID)
        mm.statusMessage = "\(genre.displayName) Radio: \(queueItems.count + 1) tracks queued"

        let firstSafeDur = TrendingArtistsService.trustworthyExpectedTrackDuration(first.durationSeconds)
        let firstDurText: String? = first.durationSeconds.flatMap { secs -> String? in
            guard secs.isFinite, secs > 0 else { return nil }
            let total = max(0, Int(secs.rounded()))
            return String(format: "%d:%02d", total / 60, total % 60)
        }
        let firstLocal = mm.findVerifiedLocalMatch(
            title: first.title,
            artist: first.artistName,
            expectedDuration: firstSafeDur
        )
        let firstDiscoverItem = DiscoverQueueItem(
            id: "genre-\(genre.id)-\(first.id)",
            videoID: nil,
            title: first.title,
            artist: first.artistName,
            album: first.albumName,
            artworkURL: first.artworkURL,
            durationSeconds: first.durationSeconds,
            durationText: firstDurText,
            kind: .song,
            localRelativePath: firstLocal?.relativePath,
            relationReason: "\(genre.displayName) Radio"
        )
        if let local = firstLocal {
            let startedLocal = mm.play(local, inPlaylist: nil, fromDiscoverQueue: true)
            if startedLocal {
                pushToPlayedDiscoverStack(firstDiscoverItem)
                scheduleDeferredPrefetch()
            }
            return startedLocal
        }

        playRequestGeneration &+= 1
        let generation = playRequestGeneration
        mm.preparePendingRemoteTrack(
            title: first.title,
            artist: first.artistName,
            artworkURL: first.artworkURL,
            durationSeconds: first.durationSeconds
        )
        let startIntentGen = mm.playbackIntentGeneration
        var startedStreamGen: UInt64?
        let started = await TrendingArtistsService.shared.playArtistTrackAdFree(
            title: first.title,
            artist: first.artistName,
            isVideo: false,
            artworkURL: first.artworkURL,
            expectedDurationSeconds: first.durationSeconds,
            fromDiscoverQueue: true,
            onTerminalFailure: { [weak self] in
                guard let self else { return false }
                let mm = MediaManager.shared
                guard !mm.isUserPaused else { return true }
                guard self.playRequestGeneration == generation,
                      self.isPlayingFromDiscoverQueue,
                      (startedStreamGen == nil || mm.playbackIntentGeneration == startedStreamGen) else {
                    return false
                }
                if mm.currentTime > 5 {
                    self.consecutivePlaybackFailures = 0
                }
                guard self.consecutivePlaybackFailures < Self.maxConsecutivePlaybackFailures else {
                    return false
                }
                self.consecutivePlaybackFailures += 1
                mm.holdLockScreenTransitionAssertion()
                let failureGen = mm.playbackIntentGeneration
                Task { @MainActor [weak self] in
                    guard !Task.isCancelled,
                          let self,
                          self.playRequestGeneration == generation,
                          self.isPlayingFromDiscoverQueue,
                          MediaManager.shared.playbackIntentGeneration == failureGen,
                          !MediaManager.shared.isUserPaused else { return }
                    _ = await self.playNextAutoDiscover(after: nil, forceAdvance: true, fromTerminalFailure: true)
                }
                return true
            }
        )
        if started {
            startedStreamGen = mm.playbackIntentGeneration
            pushToPlayedDiscoverStack(firstDiscoverItem)
            if generation == playRequestGeneration && !Task.isCancelled {
                scheduleDeferredPrefetch()
            }
            return true
        }
        guard generation == playRequestGeneration,
              mm.playbackIntentGeneration == startIntentGen,
              isPlayingFromDiscoverQueue,
              !Task.isCancelled else {
            return false
        }
        if !mm.isUserPaused && !items.isEmpty {
            return await playNextAutoDiscover(after: nil, forceAdvance: true)
        }
        return false
    }

    // MARK: - Playback Tracking & Auto-Refresh

    /// The queue screen reads this on every redraw; working it out compared every item's cleaned title against the
    /// playing song from scratch each time, which made the queue buttons lag. It's now worked out once per change.
    @ObservationIgnored private var visibleCache: (key: Int, value: [DiscoverQueueItem])?

    var visibleItems: [DiscoverQueueItem] {
        var hasher = Hasher()
        hasher.combine(items.count)
        for item in items {
            hasher.combine(item.id)
            hasher.combine(item.videoID)
        }
        hasher.combine(playedHistoryIDs.count)
        hasher.combine(playedHistoryIDs.first)
        hasher.combine(playedHistoryIDs.last)
        hasher.combine(playedNormKeys.count)
        hasher.combine(inFlightDiscoverItemID)
        hasher.combine(requeuedForwardIDs.count)
        for id in requeuedForwardIDs.sorted() {
            hasher.combine(id)
        }
        hasher.combine(MediaManager.shared.currentItem?.relativePath)
        hasher.combine(lastSeedItem?.relativePath)
        let key = hasher.finalize()
        if let visibleCache, visibleCache.key == key { return visibleCache.value }
        let exclusionIDs = currentExclusionIDs(including: lastSeedItem)
        let value = items.filter { !isCurrentOrPlayed($0, exclusionIDs: exclusionIDs) }
        visibleCache = (key, value)
        return value
    }

    func isCurrentOrPlayed(_ candidate: DiscoverQueueItem) -> Bool {
        isCurrentOrPlayed(candidate, exclusionIDs: currentExclusionIDs(including: lastSeedItem))
    }

    private func isCurrentOrPlayed(_ candidate: DiscoverQueueItem, exclusionIDs: Set<String>) -> Bool {
        if let inFlight = inFlightDiscoverItemID, candidate.id == inFlight {
            return true
        }
        if let current = MediaManager.shared.currentItem, matches(candidate, item: current) {
            return true
        }
        if candidate.id.hasPrefix("siri_queue_") || requeuedForwardIDs.contains(candidate.id) {
            return false
        }
        if exclusionIDs.contains(candidate.id) { return true }
        if let vid = candidate.videoID, !vid.isEmpty, exclusionIDs.contains(vid) { return true }
        if let rel = candidate.localRelativePath, !rel.isEmpty, exclusionIDs.contains("local:\(rel)") { return true }
        let norm = Self.normalizedTrackKey(title: candidate.title, artist: candidate.artist)
        if !norm.isEmpty && playedNormKeys.contains(norm) {
            return true
        }
        return false
    }

    private func preservingPinnedSiriQueue(_ merged: [DiscoverQueueItem]) -> [DiscoverQueueItem] {
        let pinnedQueued = items.filter { $0.id.hasPrefix("siri_queue_") }
        guard !pinnedQueued.isEmpty else { return merged }
        let pinnedIDs = Set(pinnedQueued.map(\.id))
        let pinnedVideoIDs = Set(pinnedQueued.compactMap(\.videoID))
        let filtered = merged.filter { item in
            !pinnedIDs.contains(item.id) && (item.videoID == nil || !pinnedVideoIDs.contains(item.videoID!))
        }
        return pinnedQueued + filtered
    }

    func handleNowPlayingChanged(to item: MediaItem, fromDiscoverQueue: Bool = false) {
        guard !MediaManager.shared.isPlayingJam else { return }
        let key = trackKey(for: item)
        recordPlayedTrack(item)
        if !fromDiscoverQueue {
            lastSeedItem = item
        }

        let activeID = fromDiscoverQueue ? activePlayingID : nil
        items.removeAll { candidate in
            if let activeID, candidate.id == activeID { return true }
            return matches(candidate, item: item)
        }

        if fromDiscoverQueue {
            isPlayingFromDiscoverQueue = true
            if visibleItems.count <= 3 && discoverMoreTask == nil {
                Task { @MainActor [weak self] in
                    await self?.discoverMore(appendToRemaining: true)
                }
            }
        } else {
            isPlayingFromDiscoverQueue = false
            savedPlaylistIDBeforeDiscover = nil
            if isAutoPlayEnabled && (key != seedKey || items.isEmpty) {
                refreshIfNeeded(for: item, force: true)
            }
        }
    }

    /// Playing a song from the Discover queue (or its saved copy taking over from the stream) keeps the same queue;
    /// it used to be rebuilt around every song tapped in it.
    nonisolated static func keepsQueue(force: Bool, playingFromDiscover: Bool, sameSeed: Bool, hasItems: Bool) -> Bool {
        guard !force, hasItems else { return false }
        return sameSeed || playingFromDiscover
    }

    func refreshIfNeeded(for item: MediaItem, force: Bool = false) {
        let key = trackKey(for: item)
        if Self.keepsQueue(force: force, playingFromDiscover: isPlayingFromDiscoverQueue, sameSeed: seedKey == key,
                           hasItems: !items.isEmpty || isLoading) {
            return
        }

        refreshTask?.cancel()
        discoverMoreTask?.cancel()
        discoverMoreTask = nil
        requeuedForwardIDs.removeAll()
        forgetShownSongs()
        seedKey = key
        lastSeedItem = item
        let cleanMeta = cleanedMetadata(for: item)
        seedTitle = cleanMeta.song
        seedArtist = cleanMeta.artist
        statusMessage = nil

        // Populate instant offline related tracks right away so UI & end-of-track transitions work immediately.
        let offlineMatches = buildLocalRelatedItems(for: item, cleanArtist: cleanMeta.artist, cleanTitle: cleanMeta.song)
        items = preservingPinnedSiriQueue(mergeOnline([], withOffline: offlineMatches, seedItem: item))
        isLoading = true

        let itemID = MediaManager.shared.sourceVideoID(for: item)
        if let itemID, !itemID.isEmpty {
            usedSeedVideoIDs.insert(itemID)
        }
        let capturedItem = item
        let exclusionIDs = currentExclusionIDs(including: item)
        let exclusionNorms = currentExclusionNorms(including: item)

        refreshTask = Task { [weak self] in
            guard let self else { return }
            let fetched = await Self.fetchOnlineRelatedItems(
                for: capturedItem,
                seedVideoID: itemID,
                cleanSong: cleanMeta.song,
                cleanArtist: cleanMeta.artist,
                videoCache: self.videoIDCacheByNormKey,
                excludedIDs: exclusionIDs,
                excludedNorms: exclusionNorms
            )
            guard !Task.isCancelled, self.seedKey == key else { return }

            if let resolvedSeed = fetched.resolvedSeedVideoID, !resolvedSeed.isEmpty {
                let normKey = Self.normalizedTrackKey(title: cleanMeta.song, artist: cleanMeta.artist)
                self.videoIDCacheByNormKey[normKey] = resolvedSeed
                self.usedSeedVideoIDs.insert(resolvedSeed)
                self.appendHistoryID(resolvedSeed)
            }

            let merged = self.mergeOnline(fetched.items, withOffline: offlineMatches, seedItem: capturedItem)
            self.items = self.preservingPinnedSiriQueue(merged)
            self.isLoading = false
            self.prefetchUpcoming()
        }
    }

    nonisolated static let minimumNewSongs = 5

    nonisolated static func shownKeys(for item: DiscoverQueueItem) -> Set<String> {
        var keys: Set<String> = [item.id]
        if let vid = item.videoID, !vid.isEmpty { keys.insert(vid) }
        if let rel = item.localRelativePath, !rel.isEmpty { keys.insert("local:\(rel)") }
        return keys
    }

    /// The songs in `candidates` that weren't listed before, whichever upload or saved copy they came from.
    nonisolated static func newSongs(
        in candidates: [DiscoverQueueItem],
        shownIDs: Set<String>,
        shownNorms: Set<String>
    ) -> [DiscoverQueueItem] {
        candidates.filter { item in
            shownKeys(for: item).isDisjoint(with: shownIDs)
                && !shownNorms.contains(normalizedTrackKey(title: item.title, artist: item.artist))
        }
    }

    private func rememberShown(_ shown: [DiscoverQueueItem]) {
        for item in shown {
            shownIDs.formUnion(Self.shownKeys(for: item))
            let norm = Self.normalizedTrackKey(title: item.title, artist: item.artist)
            if !norm.isEmpty { shownNorms.insert(norm) }
        }
    }

    private func forgetShownSongs() {
        shownIDs.removeAll()
        shownNorms.removeAll()
    }

    /// Reloads fresh related songs and music videos while strictly excluding everything that played prior.
    /// Coalesced onto a single `discoverMoreTask` so proactive background refills and `playNextAutoDiscover`
    /// never spawn duplicate fetches.
    func discoverMore(appendToRemaining: Bool = false) async {
        if let existing = discoverMoreTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performDiscoverMore(appendToRemaining: appendToRemaining)
            self.discoverMoreTask = nil
        }
        discoverMoreTask = task
        await task.value
    }

    private func performDiscoverMore(appendToRemaining: Bool) async {
        let anchorItem = MediaManager.shared.currentItem ?? lastSeedItem
        guard let anchorItem else { return }

        refreshTask?.cancel()
        isLoading = true
        statusMessage = "Discovering more related tracks..."

        // Pick a related un-seeded videoID from the tail of current Discover items (or latest played)
        // so YouTube Music returns a fresh wave instead of repeating the first 50 items.
        let unusedFromQueue = items.reversed().compactMap(\.videoID).first { !usedSeedVideoIDs.contains($0) }
        let unusedFromPlayed = playedDiscoverStack.reversed().compactMap(\.videoID).first { !usedSeedVideoIDs.contains($0) }
        let fallbackVid = MediaManager.shared.sourceVideoID(for: anchorItem)
        let chosenSeedVid = unusedFromQueue ?? unusedFromPlayed ?? fallbackVid

        if let chosenSeedVid, !chosenSeedVid.isEmpty {
            usedSeedVideoIDs.insert(chosenSeedVid)
        }

        let clean = cleanedMetadata(for: anchorItem)
        let previousItems = items
        rememberShown(previousItems)
        let baseExcludedIDs = currentExclusionIDs(including: anchorItem)
        let baseExcludedNorms = currentExclusionNorms(including: anchorItem)

        let fetched = await Self.fetchOnlineRelatedItems(
            for: anchorItem,
            seedVideoID: chosenSeedVid,
            cleanSong: clean.song,
            cleanArtist: clean.artist,
            videoCache: videoIDCacheByNormKey,
            excludedIDs: baseExcludedIDs.union(shownIDs),
            excludedNorms: baseExcludedNorms.union(shownNorms)
        )
        if Task.isCancelled {
            isLoading = false
            statusMessage = nil
            return
        }

        // New songs only, from online and from the library.
        let newOffline = buildLocalRelatedItems(
            for: anchorItem, cleanArtist: clean.artist, cleanTitle: clean.song, skippingShown: true
        )
        var merged = Self.newSongs(
            in: mergeOnline(fetched.items, withOffline: newOffline, seedItem: anchorItem),
            shownIDs: shownIDs,
            shownNorms: shownNorms
        )

        // Too few new ones left: songs listed before come back after them, still never the playing song or played ones.
        if merged.count < Self.minimumNewSongs {
            let widened = await Self.fetchOnlineRelatedItems(
                for: anchorItem,
                seedVideoID: unusedFromQueue ?? fallbackVid ?? chosenSeedVid,
                cleanSong: clean.song,
                cleanArtist: clean.artist,
                videoCache: videoIDCacheByNormKey,
                excludedIDs: baseExcludedIDs,
                excludedNorms: baseExcludedNorms
            )
            if Task.isCancelled {
                isLoading = false
                statusMessage = nil
                return
            }
            let offline = buildLocalRelatedItems(for: anchorItem, cleanArtist: clean.artist, cleanTitle: clean.song)
            merged = mergeOnline(
                merged + widened.items + previousItems,
                withOffline: offline,
                seedItem: anchorItem
            )
            forgetShownSongs()
        }
        if Task.isCancelled {
            isLoading = false
            statusMessage = nil
            return
        }
        if appendToRemaining {
            let remaining = visibleItems
            if !remaining.isEmpty {
                let remainingIDs = Set(remaining.map(\.id))
                let remainingVIDs = Set(remaining.compactMap(\.videoID))
                let freshTail = merged.filter { item in
                    !remainingIDs.contains(item.id)
                        && (item.videoID == nil || !remainingVIDs.contains(item.videoID!))
                }
                merged = remaining + freshTail
            }
        }
        items = preservingPinnedSiriQueue(merged)
        isLoading = false
        statusMessage = nil
        prefetchUpcoming()
    }

    // MARK: - Playback & Auto-Play

    @discardableResult
    /// Inserts a song at the very front of the Discover Queue so the currently playing track finishes first,
    /// then this track plays next. When `switchDiscoverVibe` is true, once this track starts playing,
    /// Discover Queue automatically re-seeds around this track's artist/vibe instead of keeping the old radio.
    func queueUpNext(_ discoverItem: DiscoverQueueItem, switchDiscoverVibe: Bool) {
        var queued = discoverItem
        queued.reseedDiscoverQueueOnPlay = switchDiscoverVibe
        items.removeAll { $0.id == queued.id || (queued.videoID != nil && $0.videoID == queued.videoID) }
        items.insert(queued, at: 0)
        if !isAutoPlayEnabled {
            isAutoPlayEnabled = true
        }
        // Pre-warm stream in background so the transition when the current song finishes is instant.
        scheduleDeferredPrefetch()
    }

    /// `userTapped`: a song tapped in the queue takes over from one still being started (a second tap used to be
    /// ignored while the first song's stream was being found, which felt unresponsive).
    func playItem(
        _ discoverItem: DiscoverQueueItem,
        userTapped: Bool = false,
        autoAdvanceOnFailure: Bool = true,
        autoAdvanceOnResolveFailure: Bool? = nil,
        autoAdvanceOnPlaybackFailure: Bool? = nil,
        reseedDiscoverQueue: Bool = false,
        allowDuringInterruption: Bool = false,
        pushToHistoryStack: Bool = true
    ) async -> Bool {
        guard userTapped || !isResolvingPlayback else { return false }
        let shouldAutoAdvanceOnResolveFailure = autoAdvanceOnResolveFailure ?? autoAdvanceOnFailure
        let shouldAutoAdvanceOnPlaybackFailure = autoAdvanceOnPlaybackFailure ?? autoAdvanceOnFailure
        let shouldReseed = reseedDiscoverQueue || discoverItem.reseedDiscoverQueueOnPlay
        if userTapped {
            if shouldAutoAdvanceOnResolveFailure {
                consecutivePlaybackFailures = 0
            }
            prefetchTask?.cancel()
            prefetchTask = nil
        }
        playRequestGeneration += 1
        let generation = playRequestGeneration
        isResolvingPlayback = true
        lastPlayAttemptStartedPlayback = false
        inFlightDiscoverItemID = discoverItem.id
        activePlayingID = discoverItem.id
        statusMessage = "Loading \(discoverItem.title)..."
        defer {
            if generation == playRequestGeneration {
                isResolvingPlayback = false
                inFlightDiscoverItemID = nil
                statusMessage = nil
            }
        }

        // Read any prefetched videoID and claim the candidate synchronously before any `await`
        // so rapid Next taps immediately advance to the next item instead of restarting this one.
        let removedIndex = items.firstIndex(where: { $0.id == discoverItem.id })
        let resolvedVideoID = items.first(where: { $0.id == discoverItem.id })?.videoID ?? discoverItem.videoID
        if removedIndex != nil {
            items.removeAll { $0.id == discoverItem.id }
        }

        let mm = MediaManager.shared
        let startIntentGen = mm.playbackIntentGeneration
        if !shouldReseed {
            enterDiscoverPlaybackMode(preservingPlaylistID: mm.activePlaylistID)
        } else {
            isAutoPlayEnabled = true
        }

        if let localMatch = findCachedLocalMatch(for: discoverItem, in: mm.items) {
            guard !Task.isCancelled else { return false }
            if (!userTapped && mm.isUserPaused) || (!allowDuringInterruption && mm.isAudioInterrupted) {
                restoreClaimedItemIfNeeded(discoverItem, at: removedIndex)
                return false
            }
            let startedLocal = mm.play(localMatch, inPlaylist: nil, fromDiscoverQueue: !shouldReseed)
            if startedLocal {
                if shouldReseed {
                    isPlayingFromDiscoverQueue = false
                    isAutoPlayEnabled = true
                }
                requeuedForwardIDs.remove(discoverItem.id)
                recordPlayedDiscoverItem(discoverItem)
                if pushToHistoryStack {
                    pushToPlayedDiscoverStack(discoverItem)
                }
                consecutivePlaybackFailures = 0
                lastPlayAttemptStartedPlayback = true
                scheduleDeferredPrefetch()
                return true
            }
            // If local file playback fails (e.g. locked device / file protection) and we have a videoID,
            // fall through to stream remotely instead of skipping the song.
            if (resolvedVideoID ?? "").isEmpty {
                lastPlayAttemptStartedPlayback = false
                if !mm.isInBackground {
                    recordPlayedDiscoverItem(discoverItem)
                }
                return false
            }
        }

        guard let videoID = resolvedVideoID,
              !videoID.isEmpty,
              let watchURL = URL(string: "https://www.youtube.com/watch?v=\(videoID)") else {
            // Genre Radio / catalog-seeded Discover tracks have no pre-resolved YouTube videoID yet:
            // resolve and stream them directly via TrendingArtistsService (with auto-cache & artwork).
            guard !Task.isCancelled else { return false }
            if (!userTapped && mm.isUserPaused) || (!allowDuringInterruption && mm.isAudioInterrupted) {
                restoreClaimedItemIfNeeded(discoverItem, at: removedIndex)
                return false
            }
            var startedStreamGen: UInt64?
            let isSiriTrack = discoverItem.id.hasPrefix("siri_")
            let started = await TrendingArtistsService.shared.playArtistTrackAdFree(
                title: discoverItem.title,
                artist: discoverItem.artist,
                isVideo: !mm.isInBackground && discoverItem.kind == .video,
                artworkURL: discoverItem.artworkURL,
                expectedDurationSeconds: discoverItem.durationSeconds,
                fromDiscoverQueue: !shouldReseed,
                allowDuringInterruption: allowDuringInterruption,
                onTerminalFailure: { [weak self] in
                    guard let self else { return false }
                    let mm = MediaManager.shared
                    guard !mm.isUserPaused else { return true }
                    guard shouldAutoAdvanceOnPlaybackFailure,
                          !isSiriTrack,
                          self.playRequestGeneration == generation,
                          self.isPlayingFromDiscoverQueue,
                          (startedStreamGen == nil || mm.playbackIntentGeneration == startedStreamGen) else {
                        return false
                    }
                    if mm.currentTime > 5 {
                        self.consecutivePlaybackFailures = 0
                    }
                    guard self.consecutivePlaybackFailures < Self.maxConsecutivePlaybackFailures else {
                        return false
                    }
                    self.consecutivePlaybackFailures += 1
                    mm.holdLockScreenTransitionAssertion()
                    let failureGen = mm.playbackIntentGeneration
                    Task { @MainActor [weak self] in
                        guard !Task.isCancelled,
                              let self,
                              self.playRequestGeneration == generation,
                              self.isPlayingFromDiscoverQueue,
                              MediaManager.shared.playbackIntentGeneration == failureGen,
                              !MediaManager.shared.isUserPaused else { return }
                        _ = await self.playNextAutoDiscover(after: nil, forceAdvance: true, fromTerminalFailure: true)
                    }
                    return true
                }
            )
            if started {
                startedStreamGen = mm.playbackIntentGeneration
                guard generation == playRequestGeneration, !Task.isCancelled else { return false }
                if shouldReseed {
                    isPlayingFromDiscoverQueue = false
                    isAutoPlayEnabled = true
                }
                requeuedForwardIDs.remove(discoverItem.id)
                recordPlayedDiscoverItem(discoverItem)
                if pushToHistoryStack {
                    pushToPlayedDiscoverStack(discoverItem)
                }
                lastPlayAttemptStartedPlayback = true
                scheduleDeferredPrefetch()
                return true
            }
            guard generation == playRequestGeneration,
                  mm.playbackIntentGeneration == startIntentGen,
                  !Task.isCancelled else { return false }
            if (!userTapped && mm.isUserPaused) || (!allowDuringInterruption && mm.isAudioInterrupted) {
                restoreClaimedItemIfNeeded(discoverItem, at: removedIndex)
                return false
            }
            recordPlayedDiscoverItem(discoverItem)
            lastPlayAttemptStartedPlayback = false
            if shouldAutoAdvanceOnResolveFailure && !isSiriTrack && isPlayingFromDiscoverQueue && !items.isEmpty && (userTapped || !mm.isUserPaused) {
                return await playNextAutoDiscover(after: mm.currentItem, forceAdvance: true, allowDuringInterruption: allowDuringInterruption)
            }
            return false
        }

        let preferVideo = !mm.isInBackground && (discoverItem.kind == .video || (mm.currentItem?.isVideo == true))
        var resolved: YouTubeResolvedResult?
        var triedBrowserFallback = false
        if let ready = takePrefetched(videoID) {
            DebugLogBuffer.shared.append("MJRM discover next: stream was ready for \(discoverItem.title)")
            resolved = ready
        } else {
            resolved = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                for: watchURL,
                videoID: videoID,
                titleHint: discoverItem.title,
                authorHint: discoverItem.artist,
                durationHint: discoverItem.durationSeconds,
                allowBrowserResolver: false,
                interactiveFast: true,
                preferAudio: !preferVideo
            )
        }
        // A newer tap took over, or the user paused / got interrupted while resolving.
        guard generation == playRequestGeneration,
              !Task.isCancelled,
              mm.playbackIntentGeneration == startIntentGen else { return false }
        if (!userTapped && mm.isUserPaused) || (!allowDuringInterruption && mm.isAudioInterrupted) {
            restoreClaimedItemIfNeeded(discoverItem, at: removedIndex)
            return false
        }

        var orderedCandidates = Self.prioritizedPlayableStreams(
            from: resolved?.streams ?? [],
            preferVideo: preferVideo
        )
        if orderedCandidates.isEmpty && !triedBrowserFallback {
            triedBrowserFallback = true
            if let browserResolved = await BrowserYouTubeResolver.shared.resolveStreamsInBrowser(videoID: videoID)?.result,
               generation == playRequestGeneration {
                resolved = browserResolved
                orderedCandidates = Self.prioritizedPlayableStreams(
                    from: browserResolved.streams,
                    preferVideo: preferVideo
                )
            }
        }
        guard generation == playRequestGeneration,
              !Task.isCancelled,
              mm.playbackIntentGeneration == startIntentGen else { return false }
        if (!userTapped && mm.isUserPaused) || (!allowDuringInterruption && mm.isAudioInterrupted) {
            restoreClaimedItemIfNeeded(discoverItem, at: removedIndex)
            return false
        }

        guard let stream = orderedCandidates.first else {
            recordPlayedDiscoverItem(discoverItem)
            lastPlayAttemptStartedPlayback = false
            if userTapped && shouldAutoAdvanceOnResolveFailure && !discoverItem.id.hasPrefix("siri_") && isPlayingFromDiscoverQueue {
                mm.holdLockScreenTransitionAssertion()
                let failGen = mm.playbackIntentGeneration
                mm.statusMessage = "\"\(discoverItem.title)\" unavailable — finding next..."
                Task { @MainActor [weak self] in
                    guard !Task.isCancelled,
                          let self,
                          self.playRequestGeneration == generation,
                          self.isPlayingFromDiscoverQueue,
                          MediaManager.shared.playbackIntentGeneration == failGen,
                          !MediaManager.shared.isUserPaused else { return }
                    _ = await self.playNextAutoDiscover(after: nil, forceAdvance: true, allowDuringInterruption: allowDuringInterruption)
                }
            }
            return false
        }

        requeuedForwardIDs.remove(discoverItem.id)
        recordPlayedDiscoverItem(discoverItem)
        if pushToHistoryStack {
            pushToPlayedDiscoverStack(discoverItem)
        }

        let primaryIsVideo = Self.candidateIsVideo(stream, preferVideo: preferVideo)
        let fallbackCandidates = orderedCandidates.dropFirst().map {
            RemoteStreamCandidate(
                url: $0.url,
                headers: $0.customHeaders,
                isVideo: Self.candidateIsVideo($0, preferVideo: preferVideo)
            )
        }

        let capturedPreferVideo = preferVideo
        let capturedItem = discoverItem
        let capturedIndex = removedIndex
        let isSiriTrack = discoverItem.id.hasPrefix("siri_")
        let resolvedDur = (resolved?.durationSeconds ?? 0) > 10 ? resolved?.durationSeconds : nil
        let safeItemDur = TrendingArtistsService.trustworthyExpectedTrackDuration(discoverItem.durationSeconds)
        let effectiveDuration = resolvedDur ?? safeItemDur
        lastPlayAttemptStartedPlayback = true
        var startedStreamGen: UInt64?
        mm.playRemoteStream(
            url: stream.url,
            title: discoverItem.title,
            artist: discoverItem.artist,
            headers: stream.customHeaders,
            isVideo: primaryIsVideo,
            sourceVideoID: videoID,
            artworkURL: discoverItem.artworkURL,
            durationSeconds: effectiveDuration,
            fromDiscoverQueue: !shouldReseed,
            fallbackCandidates: fallbackCandidates,
            onRetryResolve: {
                var fresh = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                    for: watchURL,
                    videoID: videoID,
                    titleHint: capturedItem.title,
                    authorHint: capturedItem.artist,
                    durationHint: effectiveDuration,
                    allowBrowserResolver: false,
                    bypassCache: true,
                    interactiveFast: true,
                    preferAudio: !capturedPreferVideo,
                    preferAlternateClients: true
                )
                if fresh == nil || (fresh?.streams.isEmpty ?? true) {
                    fresh = await BrowserYouTubeResolver.shared.resolveStreamsInBrowser(videoID: videoID)?.result
                }
                guard let fresh else { return nil }
                var freshOrdered = Self.prioritizedPlayableStreams(
                    from: fresh.streams,
                    preferVideo: capturedPreferVideo
                )
                if freshOrdered.isEmpty && capturedPreferVideo {
                    freshOrdered = Self.prioritizedPlayableStreams(
                        from: fresh.streams,
                        preferVideo: false
                    )
                }
                return freshOrdered.map {
                    RemoteStreamCandidate(
                        url: $0.url,
                        headers: $0.customHeaders,
                        isVideo: Self.candidateIsVideo($0, preferVideo: capturedPreferVideo)
                    )
                }
            },
            onTerminalFailure: { [weak self] in
                guard let self else { return false }
                self.lastPlayAttemptStartedPlayback = false
                if self.activePlayingID == capturedItem.id {
                    self.activePlayingID = nil
                }
                let mm = MediaManager.shared
                if mm.isUserPaused {
                    return true
                }
                guard self.playRequestGeneration == generation,
                      (startedStreamGen == nil || mm.playbackIntentGeneration == startedStreamGen) else {
                    return false
                }
                if shouldAutoAdvanceOnPlaybackFailure,
                   !isSiriTrack,
                   self.isPlayingFromDiscoverQueue {
                    if mm.currentTime > 5 {
                        self.consecutivePlaybackFailures = 0
                    }
                    guard self.consecutivePlaybackFailures < Self.maxConsecutivePlaybackFailures else {
                        return false
                    }
                    self.consecutivePlaybackFailures += 1
                    mm.holdLockScreenTransitionAssertion()
                    let failureGen = mm.playbackIntentGeneration
                    mm.statusMessage = "\"\(capturedItem.title)\" couldn't play — playing next"
                    Task { @MainActor [weak self] in
                        guard !Task.isCancelled,
                              let self,
                              self.playRequestGeneration == generation,
                              self.isPlayingFromDiscoverQueue,
                              MediaManager.shared.playbackIntentGeneration == failureGen,
                              !MediaManager.shared.isUserPaused else { return }
                        _ = await self.playNextAutoDiscover(after: nil, forceAdvance: true, fromTerminalFailure: true)
                    }
                    return true
                }
                if userTapped {
                    self.restoreItemIfNeeded(capturedItem, at: capturedIndex)
                    return false
                }
                return false
            }
        )
        startedStreamGen = mm.playbackIntentGeneration
        if shouldReseed {
            isPlayingFromDiscoverQueue = false
            isAutoPlayEnabled = true
        }
        // Save a copy in the background without stopping the stream: the song then shows up in Last Played, and its
        // lyrics and timing are analysed from the saved file (a stream can't be analysed).
        let remotePath = "__remote__/\(stream.url.absoluteString)"
        scheduleDeferredPrefetch()

        let capturedID = discoverItem.id
        let hasCleanCatalogMeta = (discoverItem.kind == .song && !Self.isPlaceholderArtist(discoverItem.artist))
        Task { @MainActor in
            // Always give active playback a head start on cellular so background saving never starves 5G streaming.
            if NetworkStatus.shared.isOnCellular {
                await NetworkStatus.waitForPlaybackHeadStart()
            } else {
                await NetworkStatus.waitUntilSongIsPlaying()
            }
            // The player is already downloading this song; let it finish and save that copy.
            if !primaryIsVideo, stream.isAudio, !stream.isHLS {
                await LocalMediaCacheProxy.waitForStreamedCopy(of: stream.url)
            }
            guard !Task.isCancelled else { return }
            guard DiscoverQueueService.shared.activePlayingID == capturedID
                    || MediaManager.shared.currentItem?.relativePath == remotePath else {
                return
            }

            if let alreadySaved = MediaManager.shared.existingMediaItem(forVideoID: videoID) {
                await MediaManager.shared.adoptSavedCopy(alreadySaved, forRemotePath: remotePath, sourceVideoID: videoID)
                return
            }

            if !primaryIsVideo,
               let cached = LocalMediaCacheProxy.cachedMetadata(for: stream.url) {
                let mimeLower = cached.mimeType?.lowercased() ?? ""
                let ext: String
                if mimeLower.contains("mpeg") || mimeLower.contains("mp3") {
                    ext = "mp3"
                } else if mimeLower.contains("webm") {
                    ext = "webm"
                } else if mimeLower.contains("ogg") || mimeLower.contains("opus") {
                    ext = "ogg"
                } else if mimeLower.contains("aac") {
                    ext = "aac"
                } else if mimeLower.contains("flac") {
                    ext = "flac"
                } else if mimeLower.contains("wav") {
                    ext = "wav"
                } else {
                    ext = "m4a"
                }
                let tempCopy = FileManager.default.temporaryDirectory
                    .appendingPathComponent("discover_cached_\(UUID().uuidString).\(ext)")
                if (try? FileManager.default.copyItem(at: cached.dataURL, to: tempCopy)) != nil {
                    let validation = await Task.detached(priority: .utility) {
                        FFmpegMediaService.validateDownloadedMedia(
                            at: tempCopy,
                            expectedDurationSeconds: effectiveDuration,
                            requireAudio: true
                        )
                    }.value
                    guard DiscoverQueueService.shared.activePlayingID == capturedID
                            || MediaManager.shared.currentItem?.relativePath == remotePath else {
                        try? FileManager.default.removeItem(at: tempCopy)
                        return
                    }
                    if let validated = validation,
                       let saved = MediaManager.shared.fastImportDownloadedFile(
                           from: tempCopy,
                           preferredFileName: "\(discoverItem.title).\(ext)",
                           title: discoverItem.title,
                           artist: discoverItem.artist,
                           durationSeconds: validated.durationSeconds > 1 ? validated.durationSeconds : effectiveDuration,
                           sourceVideoID: videoID,
                           playlistID: nil,
                           appendToPlaylist: false,
                           recordRecentOnSuccess: true,
                           enqueueSongID: true,
                           flushState: true,
                           isVerifiedCatalogMetadata: hasCleanCatalogMeta
                       ) {
                        await MediaManager.shared.adoptSavedCopy(saved, forRemotePath: remotePath, sourceVideoID: videoID)
                        return
                    }
                    try? FileManager.default.removeItem(at: tempCopy)
                    if validation == nil {
                        LocalMediaCacheProxy.removeCachedEntry(for: stream.url)
                    }
                }
            }

            guard DiscoverQueueService.shared.activePlayingID == capturedID || MediaManager.shared.currentItem?.relativePath == remotePath else {
                return
            }
            if let alreadySaved = MediaManager.shared.existingMediaItem(forVideoID: videoID) {
                await MediaManager.shared.adoptSavedCopy(alreadySaved, forRemotePath: remotePath, sourceVideoID: videoID)
                return
            }
            let cellular = NetworkStatus.shared.isOnCellular
            let audioOnlyPreferred = AppSettings.shouldCacheAudioOnly(isOnCellular: cellular)
            let order = NetworkStatus.saveOrder(
                orderedCandidates,
                playing: orderedCandidates.firstIndex { $0.url == stream.url },
                isAudio: { $0.isAudio && !$0.isHLS },
                cellular: audioOnlyPreferred
            )
            guard let first = order.first,
                  !WebMediaDownloader.shared.isDownloadAlreadyActive(url: first.url, videoID: videoID, title: discoverItem.title) else {
                return
            }
            let taggedFirst = DetectedBrowserMedia(
                url: first.url,
                pairedAudioURL: first.pairedAudioURL,
                isHLS: first.isHLS,
                isAudio: first.isAudio,
                title: discoverItem.title,
                author: Self.isPlaceholderArtist(discoverItem.artist) ? first.author : discoverItem.artist,
                uploader: first.uploader,
                releaseTags: first.releaseTags,
                qualityLabel: first.qualityLabel,
                referer: first.referer,
                customHeaders: first.customHeaders,
                durationSeconds: effectiveDuration ?? first.durationSeconds,
                isActivelyPlaying: true
            )
            guard let saved = await WebMediaDownloader.shared.downloadGroupTrackOffline(
                taggedFirst,
                fallbackStreams: Array(order.dropFirst()),
                sourceVideoID: videoID,
                preferAudioOnly: audioOnlyPreferred,
                isVerifiedCatalogMetadata: hasCleanCatalogMeta
            ) else { return }
            await MediaManager.shared.adoptSavedCopy(saved, forRemotePath: remotePath, sourceVideoID: videoID)
        }
        return true
    }

    private func restoreClaimedItemIfNeeded(_ discoverItem: DiscoverQueueItem, at index: Int?) {
        guard let index, !items.contains(where: { $0.id == discoverItem.id }) else { return }
        if index >= 0 && index <= items.count {
            items.insert(discoverItem, at: index)
        } else {
            items.insert(discoverItem, at: 0)
        }
    }

    private func restoreItemIfNeeded(_ discoverItem: DiscoverQueueItem, at index: Int?) {
        unrecordPlayedDiscoverItem(discoverItem)
        guard !items.contains(where: { $0.id == discoverItem.id }) else { return }
        if let index, index >= 0, index <= items.count {
            items.insert(discoverItem, at: index)
        } else {
            items.insert(discoverItem, at: 0)
        }
    }

    private func unrecordPlayedDiscoverItem(_ discoverItem: DiscoverQueueItem) {
        let norm = Self.normalizedTrackKey(title: discoverItem.title, artist: discoverItem.artist)
        playedDiscoverStack.removeAll { $0.id == discoverItem.id }
        playedEntries.removeAll { entry in
            entry.id == discoverItem.id
                || (discoverItem.videoID != nil && !discoverItem.videoID!.isEmpty && entry.videoID == discoverItem.videoID)
                || (!norm.isEmpty && entry.normKey == norm)
        }
        rebuildPlayedLookupTables()
        schedulePlayedHistorySave()
    }

    nonisolated static func candidateIsVideo(_ stream: DetectedBrowserMedia, preferVideo: Bool) -> Bool {
        if stream.isAudio && !stream.isHLS { return false }
        if !stream.isAudio && !stream.isHLS && stream.pairedAudioURL == nil { return true }
        return preferVideo && !stream.isAudio
    }

    nonisolated static func prioritizedPlayableStreams(
        from candidateStreams: [DetectedBrowserMedia],
        preferVideo: Bool
    ) -> [DetectedBrowserMedia] {
        var expanded: [DetectedBrowserMedia] = []
        for candidate in candidateStreams {
            if WebMediaDownloader.isSABROrUMPURL(candidate.url) { continue }
            let cleanMainURL = candidate.isHLS ? candidate.url : YouTubeStreamResolver.cleanGooglevideoURL(candidate.url)

            if candidate.pairedAudioURL == nil {
                expanded.append(
                    DetectedBrowserMedia(
                        url: cleanMainURL,
                        pairedAudioURL: nil,
                        isHLS: candidate.isHLS,
                        isAudio: candidate.isAudio,
                        title: candidate.title,
                        author: candidate.author,
                        uploader: candidate.uploader,
                        releaseTags: candidate.releaseTags,
                        qualityLabel: candidate.qualityLabel,
                        referer: candidate.referer,
                        customHeaders: candidate.customHeaders,
                        durationSeconds: candidate.durationSeconds,
                        isActivelyPlaying: candidate.isActivelyPlaying
                    )
                )
            } else if let paired = candidate.pairedAudioURL,
                      !WebMediaDownloader.isSABROrUMPURL(paired) {
                let cleanAudio = YouTubeStreamResolver.cleanGooglevideoURL(paired)
                expanded.append(
                    DetectedBrowserMedia(
                        url: cleanAudio,
                        pairedAudioURL: nil,
                        isHLS: false,
                        isAudio: true,
                        title: candidate.title,
                        author: candidate.author,
                        uploader: candidate.uploader,
                        releaseTags: candidate.releaseTags,
                        qualityLabel: "Audio (.m4a)",
                        referer: candidate.referer,
                        customHeaders: candidate.customHeaders,
                        durationSeconds: candidate.durationSeconds,
                        isActivelyPlaying: candidate.isActivelyPlaying
                    )
                )
            }
        }

        let tier: (DetectedBrowserMedia) -> Int = { stream in
            let isFFmpegOnly = MediaManager.isFFmpegPreferredRemoteStream(url: stream.url, isVideo: !stream.isAudio)
            if preferVideo {
                if !stream.isAudio && !stream.isHLS && !isFFmpegOnly { return 0 }
                if stream.isHLS { return 1 }
                if stream.isAudio && !isFFmpegOnly { return 2 }
                return 3
            } else {
                if stream.isAudio && !stream.isHLS && !isFFmpegOnly { return 0 }
                if !stream.isAudio && !stream.isHLS && !isFFmpegOnly {
                    let q = stream.qualityLabel?.lowercased() ?? ""
                    return (q.contains("720p") || q.contains("1080p") || q.contains("1440p") || q.contains("2160p")) ? 2 : 1
                }
                if stream.isHLS { return 3 }
                return 4
            }
        }

        let sorted = expanded.enumerated().sorted { lhs, rhs in
            let lt = tier(lhs.element)
            let rt = tier(rhs.element)
            if lt != rt { return lt < rt }
            return lhs.offset < rhs.offset
        }.map(\.element)

        var seenKeys = Set<String>()
        return sorted.filter { s in
            let ua = s.customHeaders?["User-Agent"] ?? ""
            let key = "\(s.url.absoluteString)|\(s.isAudio)|\(s.isHLS)|\(ua)"
            return seenKeys.insert(key).inserted
        }
    }

    // MARK: Ready-to-play streams

    /// Streams already looked up for the next songs, so skipping starts them right away instead of after a lookup.
    @ObservationIgnored private var prefetchedStreams: [String: (result: YouTubeResolvedResult, at: Date, pathGen: UInt64)] = [:]
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private var prefetchBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var prefetchGeneration: UInt64 = 0

    private func endPrefetchBackgroundTask() {
        guard prefetchBackgroundTaskID != .invalid else { return }
        let id = prefetchBackgroundTaskID
        prefetchBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    /// Stream links stop working after a while; looked-up streams are used for this long.
    nonisolated static let prefetchLifetime: TimeInterval = 20 * 60

    nonisolated static func prefetchIsFresh(_ at: Date, now: Date = Date()) -> Bool {
        now.timeIntervalSince(at) < prefetchLifetime
    }

    nonisolated static func prefetchIsUsable(
        cachedAt: Date,
        cachedPathGeneration: UInt64,
        currentPathGeneration: UInt64,
        now: Date = Date()
    ) -> Bool {
        prefetchIsFresh(cachedAt, now: now) && cachedPathGeneration == currentPathGeneration
    }

    private func takePrefetched(_ videoID: String) -> YouTubeResolvedResult? {
        let currentGen = NetworkStatus.shared.pathGeneration
        guard let entry = prefetchedStreams.removeValue(forKey: videoID),
              Self.prefetchIsUsable(cachedAt: entry.at, cachedPathGeneration: entry.pathGen, currentPathGeneration: currentGen) else {
            return nil
        }
        let minRemaining = YouTubeStreamResolver.requiredRemainingSeconds(forDuration: entry.result.durationSeconds)
        let unexpiredStreams = entry.result.streams.filter {
            YouTubeStreamResolver.isStreamURLUnexpired($0.url, minRemainingSeconds: minRemaining)
        }
        guard !unexpiredStreams.isEmpty else { return nil }
        return YouTubeResolvedResult(
            videoID: entry.result.videoID,
            title: entry.result.title,
            author: entry.result.author,
            durationSeconds: entry.result.durationSeconds,
            streams: unexpiredStreams,
            errorReason: entry.result.errorReason,
            shortDescription: entry.result.shortDescription,
            channelID: entry.result.channelID
        )
    }

    private func scheduleDeferredPrefetch(afterSeconds delay: Double = 0) {
        prefetchTask?.cancel()
        guard !visibleItems.isEmpty else { return }
        prefetchTask = Task { @MainActor [weak self] in
            if delay > 0 {
                let ns = UInt64(delay * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
            }
            guard !Task.isCancelled else { return }
            self?.prefetchUpcoming()
        }
    }

    /// Pre-resolves stream URLs (~2 KB JSON) and warms only the first ~160 KB (~6s) in RAM via
    /// `LocalMediaCacheProxy.prepareOpening` for the next 4 upcoming queue tracks (including Genre Radio tracks
    /// whose `videoID` wasn't resolved yet). Never saves songs to disk or library before the user taps them.
    func prefetchUpcoming() {
        guard !visibleItems.isEmpty else { return }
        let currentGen = NetworkStatus.shared.pathGeneration
        prefetchedStreams = prefetchedStreams.filter {
            Self.prefetchIsUsable(cachedAt: $0.value.at, cachedPathGeneration: $0.value.pathGen, currentPathGeneration: currentGen)
        }
        if isResolvingPlayback {
            return
        }
        let info = ProcessInfo.processInfo
        guard info.thermalState != .critical else { return }
        let isOnWiFi = !NetworkStatus.shared.isOnCellular
        let importingOnCellular = PlaylistImportManager.shared.hasActiveBackgroundWork && !isOnWiFi
        let fullPrefetchAllowed = LocalMediaCacheProxy.shouldAllowBackgroundPrefetch(
            thermalState: info.thermalState,
            lowPowerModeEnabled: info.isLowPowerModeEnabled,
            isImportingOnCellular: importingOnCellular
        )
        // Always allow at least 1 next-track pre-warm even in Low Power Mode / .serious thermal state
        // (skipping only 160 KB opening bytes when Low Data Mode `isConstrained` is active).
        let maxPrefetchCount = fullPrefetchAllowed ? 4 : 1
        let maxOpeningCount = fullPrefetchAllowed ? (isOnWiFi ? 3 : 2) : 1
        let maxConcurrent = fullPrefetchAllowed ? (isOnWiFi ? 3 : 2) : 1
        let library = MediaManager.shared.items
        let upcoming = Array(visibleItems.prefix(maxPrefetchCount)).filter { item in
            if findCachedLocalMatch(for: item, in: library) != nil { return false }
            if let vid = item.videoID, !vid.isEmpty {
                return prefetchedStreams[vid] == nil
            }
            return true
        }
        guard !upcoming.isEmpty else { return }
        let allowOpeningBuffer = !NetworkStatus.shared.isConstrained
        let indexedUpcoming = Array(upcoming.enumerated())
        let workItem: @Sendable (Int, DiscoverQueueItem) async -> Void = { [weak self] offset, item in
            guard !Task.isCancelled else { return }
            let proc = ProcessInfo.processInfo
            guard proc.thermalState != .critical else { return }
            let cellularImport = await MainActor.run {
                PlaylistImportManager.shared.hasActiveBackgroundWork && NetworkStatus.shared.isOnCellular
            }
            let loopFullAllowed = LocalMediaCacheProxy.shouldAllowBackgroundPrefetch(
                thermalState: proc.thermalState,
                lowPowerModeEnabled: proc.isLowPowerModeEnabled,
                isImportingOnCellular: cellularImport
            )
            if !loopFullAllowed && offset >= 1 {
                return
            }
            let pathGenBefore = NetworkStatus.shared.pathGeneration
            var resolvedVID = item.videoID
            if (resolvedVID ?? "").isEmpty {
                resolvedVID = await PlaylistURLImporter.findBestYouTubeVideoID(
                    title: item.title,
                    artist: item.artist,
                    expectedDurationSeconds: TrendingArtistsService.trustworthyExpectedTrackDuration(item.durationSeconds)
                )
                guard !Task.isCancelled, let foundVID = resolvedVID, !foundVID.isEmpty else { return }
                await MainActor.run {
                    guard let self,
                          let idx = self.items.firstIndex(where: { $0.id == item.id }) else { return }
                    self.items[idx].videoID = foundVID
                    self.visibleCache = nil
                }
            }
            guard let vid = resolvedVID, !vid.isEmpty,
                  let url = URL(string: "https://www.youtube.com/watch?v=\(vid)") else { return }
            let result = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                for: url,
                videoID: vid,
                titleHint: item.title,
                authorHint: item.artist,
                durationHint: item.durationSeconds,
                allowBrowserResolver: false,
                preferAudio: item.kind != .video
            )
            guard !Task.isCancelled,
                  let result,
                  !result.streams.isEmpty,
                  NetworkStatus.shared.pathGeneration == pathGenBefore else { return }
            await MainActor.run {
                guard let self, !Task.isCancelled else { return }
                self.prefetchedStreams[vid] = (result, Date(), pathGenBefore)
            }
            DebugLogBuffer.shared.append("MJRM discover ready: \(item.title)")

            // Warm only the opening ~160 KB (~6-8s of audio) in RAM — zero disk writes, zero saved songs.
            if allowOpeningBuffer, !NetworkStatus.shared.isConstrained, offset < maxOpeningCount, item.kind != .video {
                let audioStreams = Self.prioritizedPlayableStreams(from: result.streams, preferVideo: false)
                if let nextAudio = audioStreams.first(where: {
                    LocalMediaCacheProxy.isCacheableAudioPrefetchCandidate(
                        url: $0.url,
                        isVideo: Self.candidateIsVideo($0, preferVideo: false),
                        isHLS: $0.isHLS
                    )
                }) {
                    await LocalMediaCacheProxy.prepareOpening(
                        of: nextAudio.url,
                        headers: nextAudio.customHeaders,
                        bytes: JamSongs.openingBytes,
                        imminent: offset == 0
                    )
                }
            }
        }
        prefetchTask?.cancel()
        endPrefetchBackgroundTask()
        prefetchGeneration &+= 1
        let gen = prefetchGeneration
        if MediaManager.shared.isInBackground || UIApplication.shared.applicationState != .active {
            var bgID: UIBackgroundTaskIdentifier = .invalid
            bgID = UIApplication.shared.beginBackgroundTask(withName: "MuseJRM.DiscoverPrefetch") { [weak self] in
                let expiredID = bgID
                bgID = .invalid
                let finish: @MainActor () -> Void = {
                    if let self {
                        if self.prefetchBackgroundTaskID == expiredID {
                            self.prefetchBackgroundTaskID = .invalid
                        }
                        if self.prefetchGeneration == gen {
                            self.prefetchTask?.cancel()
                            self.prefetchTask = nil
                        }
                    }
                    if expiredID != .invalid {
                        UIApplication.shared.endBackgroundTask(expiredID)
                    }
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated(finish)
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated(finish)
                    }
                }
            }
            prefetchBackgroundTaskID = bgID
        }
        prefetchTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.prefetchGeneration == gen {
                    self.endPrefetchBackgroundTask()
                }
            }
            await withTaskGroup(of: Void.self) { group in
                var nextIndex = 0
                let initialBatch = min(maxConcurrent, indexedUpcoming.count)
                while nextIndex < initialBatch {
                    let (offset, item) = indexedUpcoming[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await workItem(offset, item)
                    }
                }
                while await group.next() != nil {
                    guard !Task.isCancelled else {
                        group.cancelAll()
                        break
                    }
                    if nextIndex < indexedUpcoming.count {
                        let (offset, item) = indexedUpcoming[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            await workItem(offset, item)
                        }
                    }
                }
            }
        }
    }

    @discardableResult
    func playPreviousDiscoverItem(allowDuringInterruption: Bool = false) async -> Bool {
        guard playedDiscoverStack.count >= 2 else { return false }
        consecutivePlaybackFailures = 0
        // Peek without popping until playback succeeds so a failed/cancelled Previous never loses history.
        let current = playedDiscoverStack[playedDiscoverStack.count - 1]
        let prev = playedDiscoverStack[playedDiscoverStack.count - 2]
        let started = await playItem(
            prev,
            userTapped: true,
            autoAdvanceOnResolveFailure: false,
            autoAdvanceOnPlaybackFailure: false,
            allowDuringInterruption: allowDuringInterruption,
            pushToHistoryStack: false
        )
        guard started else { return false }
        if playedDiscoverStack.last?.id == current.id {
            playedDiscoverStack.removeLast()
        }
        requeuedForwardIDs.insert(current.id)
        items.removeAll { $0.id == current.id }
        items.insert(current, at: 0)
        visibleCache = nil
        return true
    }

    nonisolated static func selectBackupLibraryTrack(
        excludingPath: String?,
        excludedKeys: Set<String>,
        library: [MediaItem],
        requireReadableOnDisk: Bool = false
    ) -> MediaItem? {
        let pool = library.filter {
            !$0.relativePath.hasPrefix("__remote__/")
                && $0.relativePath != excludingPath
                && (!requireReadableOnDisk || FileManager.default.isReadableFile(atPath: $0.fileURL.path))
        }
        guard !pool.isEmpty else {
            return library.first {
                !$0.relativePath.hasPrefix("__remote__/")
                    && $0.relativePath == excludingPath
                    && (!requireReadableOnDisk || FileManager.default.isReadableFile(atPath: $0.fileURL.path))
            }
        }
        if let unplayed = pool.first(where: { item in
            let key = normalizedTrackKey(title: item.displayTitle, artist: item.artist ?? "")
            return key.isEmpty || !excludedKeys.contains(key)
        }) {
            return unplayed
        }
        return pool.randomElement() ?? pool.first
    }

    @discardableResult
    func playNextAutoDiscover(
        after item: MediaItem?,
        forceAdvance: Bool = false,
        allowDuringInterruption: Bool = false,
        fromTerminalFailure: Bool = false
    ) async -> Bool {
        if !fromTerminalFailure {
            consecutivePlaybackFailures = 0
        }
        if !allowDuringInterruption && MediaManager.shared.isAudioInterrupted {
            return false
        }
        if !forceAdvance && isResolvingPlayback {
            DebugLogBuffer.shared.append("MJRM discover next: already starting a song, waiting")
            let deadline = Date().addingTimeInterval(20)
            while isResolvingPlayback && Date() < deadline {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            if lastPlayAttemptStartedPlayback && MediaManager.shared.currentItem != nil {
                return true
            }
        }
        if forceAdvance {
            playRequestGeneration &+= 1
            isResolvingPlayback = false
            inFlightDiscoverItemID = nil
        }
        enterDiscoverPlaybackMode(preservingPlaylistID: MediaManager.shared.activePlaylistID)
        if visibleItems.isEmpty {
            if let existingDiscover = discoverMoreTask {
                await existingDiscover.value
            } else if isLoading {
                let deadline = Date().addingTimeInterval(3.5)
                while isLoading && Date() < deadline {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
            }
            if visibleItems.isEmpty
                && !Task.isCancelled
                && (forceAdvance || !MediaManager.shared.isUserPaused)
                && (allowDuringInterruption || !MediaManager.shared.isAudioInterrupted) {
                await discoverMore()
            }
        }

        let tryWave: ([DiscoverQueueItem]) async -> Bool = { wave in
            let maxAttempts = MediaManager.shared.isInBackground ? 4 : 10
            for candidate in wave.prefix(maxAttempts) {
                guard !Task.isCancelled else { return false }
                if !allowDuringInterruption && MediaManager.shared.isAudioInterrupted { return false }
                if !forceAdvance && MediaManager.shared.isUserPaused { return false }
                if !self.isPlayingFromDiscoverQueue { return false }
                // Pass `autoAdvanceOnResolveFailure: false` so `tryWave` owns sequential advancement cleanly
                // without spawning competing recursive `playNextAutoDiscover` tasks, while keeping
                // `autoAdvanceOnPlaybackFailure: true` so terminal stream failures still advance.
                if await self.playItem(
                    candidate,
                    userTapped: forceAdvance,
                    autoAdvanceOnResolveFailure: false,
                    autoAdvanceOnPlaybackFailure: true,
                    allowDuringInterruption: allowDuringInterruption
                ) {
                    DebugLogBuffer.shared.append("MJRM discover next: playing \(candidate.title)")
                    return true
                }
                if !allowDuringInterruption && MediaManager.shared.isAudioInterrupted { return false }
                DebugLogBuffer.shared.append("MJRM discover next: couldn't play \(candidate.title)")
            }
            return false
        }

        if await tryWave(visibleItems) {
            return true
        }

        if isPlayingFromDiscoverQueue
            && !Task.isCancelled
            && (forceAdvance || !MediaManager.shared.isUserPaused)
            && (allowDuringInterruption || !MediaManager.shared.isAudioInterrupted) {
            await discoverMore()
            guard !Task.isCancelled,
                  (forceAdvance || !MediaManager.shared.isUserPaused),
                  (allowDuringInterruption || !MediaManager.shared.isAudioInterrupted) else { return false }
            if await tryWave(visibleItems) {
                return true
            }
        }

        // Offline/rate-limit safety net so Discover Queue keeps playing uninterrupted music until paused.
        let mm = MediaManager.shared
        let preservedSeed = lastSeedItem ?? mm.currentItem ?? item
        if isPlayingFromDiscoverQueue,
           !Task.isCancelled,
           (forceAdvance || !mm.isUserPaused),
           (allowDuringInterruption || !mm.isAudioInterrupted),
           let backup = Self.selectBackupLibraryTrack(
               excludingPath: mm.currentItem?.relativePath ?? item?.relativePath,
               excludedKeys: playedNormKeys,
               library: mm.items,
               requireReadableOnDisk: mm.isInBackground
           ),
           mm.play(backup, inPlaylist: nil, fromDiscoverQueue: true) {
            if let preservedSeed {
                lastSeedItem = preservedSeed
            }
            consecutivePlaybackFailures = 0
            recordPlayedTrack(backup)
            pushToPlayedDiscoverStack(makeDiscoverItem(from: backup, relationReason: "Offline Backup"))
            DebugLogBuffer.shared.append("MJRM discover backup: playing offline \(backup.displayTitle)")
            scheduleDeferredPrefetch()
            return true
        }

        DebugLogBuffer.shared.append("MJRM discover next: nothing playable")
        return false
    }

    func enqueueNext(_ discoverItem: DiscoverQueueItem, downloader: WebMediaDownloader) {
        let mm = MediaManager.shared
        if let local = findCachedLocalMatch(for: discoverItem, in: mm.items) {
            insertPlayNextPreservingTapOrder(local, sequence: nextPlayNextSequence())
            return
        }
        mm.addRemoteToQueue(
            title: discoverItem.title,
            artist: discoverItem.artist,
            videoID: discoverItem.videoID,
            artworkURLString: discoverItem.artworkURL?.absoluteString,
            durationSeconds: discoverItem.durationSeconds,
            isVideo: discoverItem.kind == .video,
            playNext: true
        )
    }

    func addToPersonalQueue(_ discoverItem: DiscoverQueueItem, downloader: WebMediaDownloader) {
        let mm = MediaManager.shared
        if let local = findCachedLocalMatch(for: discoverItem, in: mm.items) {
            mm.addToQueue(local)
            return
        }
        mm.addRemoteToQueue(
            title: discoverItem.title,
            artist: discoverItem.artist,
            videoID: discoverItem.videoID,
            artworkURLString: discoverItem.artworkURL?.absoluteString,
            durationSeconds: discoverItem.durationSeconds,
            isVideo: discoverItem.kind == .video,
            playNext: false
        )
    }

    func cacheOffline(
        _ discoverItem: DiscoverQueueItem,
        downloader: WebMediaDownloader,
        playNextWhenSaved: Bool = false,
        addToQueueWhenSaved: Bool = false
    ) {
        let seq = playNextWhenSaved ? nextPlayNextSequence() : 0
        let preferAudioOnly = (discoverItem.kind != .video)
            || AppSettings.shouldCacheAudioOnly(isOnCellular: NetworkStatus.shared.isOnCellular)
        let safeExpected = TrendingArtistsService.trustworthyExpectedTrackDuration(discoverItem.durationSeconds)
        let hasCleanCatalogMeta = (discoverItem.kind == .song && !Self.isPlaceholderArtist(discoverItem.artist))
        statusMessage = "Caching \(discoverItem.title)..."
        Task { @MainActor in
            var resolvedVideoID = discoverItem.videoID?.trimmingCharacters(in: .whitespacesAndNewlines)
            if resolvedVideoID == nil || resolvedVideoID?.isEmpty == true {
                if AppSettings.prefersOfficialAudio,
                   let official = await PlaylistURLImporter.findOfficialAudio(
                       title: discoverItem.title,
                       artist: discoverItem.artist,
                       expectedDurationSeconds: safeExpected
                   ) {
                    resolvedVideoID = official.videoID
                }
                if resolvedVideoID == nil || resolvedVideoID?.isEmpty == true {
                    resolvedVideoID = await PlaylistURLImporter.findBestYouTubeVideoID(
                        title: discoverItem.title,
                        artist: discoverItem.artist,
                        expectedDurationSeconds: safeExpected
                    )
                }
            }
            guard let videoID = resolvedVideoID,
                  !videoID.isEmpty,
                  let watchURL = URL(string: "https://www.youtube.com/watch?v=\(videoID)") else {
                MediaManager.shared.errorMessage = "Could not cache \"\(discoverItem.title)\"."
                statusMessage = nil
                return
            }
            if let existing = MediaManager.shared.existingMediaItem(forVideoID: videoID) {
                statusMessage = nil
                if playNextWhenSaved {
                    insertPlayNextPreservingTapOrder(existing, sequence: seq)
                } else if addToQueueWhenSaved {
                    MediaManager.shared.addToQueue(existing)
                } else {
                    MediaManager.shared.statusMessage = "Already saved offline: \(existing.displayTitle)"
                }
                return
            }
            var resolved = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                for: watchURL,
                videoID: videoID,
                titleHint: discoverItem.title,
                authorHint: discoverItem.artist,
                durationHint: safeExpected,
                allowBrowserResolver: false
            )
            if resolved == nil || (resolved?.streams.isEmpty ?? true) {
                resolved = await BrowserYouTubeResolver.shared.resolveStreamsInBrowser(videoID: videoID)?.result
            }
            guard let resolved, !resolved.streams.isEmpty else {
                MediaManager.shared.errorMessage = "Could not cache \"\(discoverItem.title)\"."
                statusMessage = nil
                return
            }
            let prioritized = WebMediaDownloader.prioritizeCandidatesForImport(
                resolved.streams,
                preferAudioOnly: preferAudioOnly
            )
            guard let primary = prioritized.first else {
                MediaManager.shared.errorMessage = "Could not cache \"\(discoverItem.title)\"."
                statusMessage = nil
                return
            }
            let resolvedDur = (resolved.durationSeconds ?? 0) > 10 ? resolved.durationSeconds : nil
            let taggedPrimary = DetectedBrowserMedia(
                url: primary.url,
                pairedAudioURL: primary.pairedAudioURL,
                isHLS: primary.isHLS,
                isAudio: primary.isAudio,
                title: discoverItem.title,
                author: Self.isPlaceholderArtist(discoverItem.artist) ? primary.author : discoverItem.artist,
                uploader: primary.uploader,
                releaseTags: primary.releaseTags,
                qualityLabel: primary.qualityLabel,
                referer: primary.referer,
                customHeaders: primary.customHeaders,
                durationSeconds: resolvedDur ?? safeExpected ?? primary.durationSeconds,
                isActivelyPlaying: false
            )
            let saved = await downloader.downloadGroupTrackOffline(
                taggedPrimary,
                fallbackStreams: Array(prioritized.dropFirst()),
                sourceVideoID: videoID,
                preferAudioOnly: preferAudioOnly,
                isVerifiedCatalogMetadata: hasCleanCatalogMeta
            )
            statusMessage = nil
            if let saved {
                if playNextWhenSaved {
                    insertPlayNextPreservingTapOrder(saved, sequence: seq)
                } else if addToQueueWhenSaved {
                    MediaManager.shared.addToQueue(saved)
                } else {
                    MediaManager.shared.statusMessage = "Saved offline: \(saved.displayTitle)"
                }
            } else {
                MediaManager.shared.errorMessage = "Could not cache \"\(discoverItem.title)\"."
            }
        }
    }

    // MARK: - Discovery & Matching Helpers

    private func trackKey(for item: MediaItem) -> String {
        if let vid = MediaManager.shared.sourceVideoID(for: item), !vid.isEmpty {
            return "vid:\(vid)"
        }
        return item.relativePath
    }

    @ObservationIgnored private var cleanedMetadataMemo: [String: (song: String, artist: String)] = [:]

    private func cleanedMetadata(for item: MediaItem) -> (song: String, artist: String) {
        let memoKey = [item.relativePath, item.displayTitle, item.artist ?? "", item.fileName,
                       MediaManager.shared.isArtistVerified(for: item) ? "1" : "0",
                       String(ListeningWrappedService.shared.ignoredChannels.count)].joined(separator: "\u{1}")
        if let hit = cleanedMetadataMemo[memoKey] { return hit }
        let value = computeCleanedMetadata(for: item)
        if cleanedMetadataMemo.count > 2000 { cleanedMetadataMemo.removeAll(keepingCapacity: true) }
        cleanedMetadataMemo[memoKey] = value
        return value
    }

    private func computeCleanedMetadata(for item: MediaItem) -> (song: String, artist: String) {
        let mm = MediaManager.shared
        let rawTitle = item.displayTitle
        let rawArtist = item.artist ?? ""
        let isVerified = mm.isArtistVerified(for: item)
        let extracted = ArtistDatabase.extractArtists(
            rawArtistTag: rawArtist.isEmpty ? nil : rawArtist,
            rawTitle: rawTitle,
            fileName: item.fileName,
            ignoredChannels: ListeningWrappedService.shared.ignoredChannels,
            isArtistVerified: isVerified
        )
        let cleanMeta = ArtistDatabase.cleanSongTitleForSearch(
            rawTitle: rawTitle,
            rawArtistTag: extracted.primaryArtist.isEmpty ? rawArtist : extracted.primaryArtist
        )
        let song = cleanMeta.songOnly.isEmpty ? rawTitle : cleanMeta.songOnly
        let artist = extracted.primaryArtist.isEmpty ? rawArtist : extracted.primaryArtist
        return (song, artist)
    }

    private func loadPlayedHistoryFromDisk() {
        let url = Self.historyFileURL
        do {
            let data = try Data(contentsOf: url)
            if let decoded = try? JSONDecoder().decode([DiscoverPlayedEntry].self, from: data) {
                let inMemory = playedEntries
                var merged: [DiscoverPlayedEntry] = []
                var seenIDs = Set<String>()
                for entry in inMemory where seenIDs.insert(entry.id).inserted {
                    merged.append(entry)
                }
                for entry in decoded where seenIDs.insert(entry.id).inserted {
                    merged.append(entry)
                }
                playedEntries = Array(merged.prefix(Self.maxPersistedHistoryCount))
                rebuildPlayedLookupTables()
            }
            mayOverwriteHistoryDisk = true
        } catch {
            if FileManager.default.fileExists(atPath: url.path) {
                // Pre-unlock read failure: never overwrite existing history on disk; reload once unlocked.
                mayOverwriteHistoryDisk = false
                observeProtectedDataIfNeeded()
            } else {
                mayOverwriteHistoryDisk = true
            }
        }
    }

    private func observeProtectedDataIfNeeded() {
        guard protectedDataObserver == nil else { return }
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.mayOverwriteHistoryDisk else { return }
                self.loadPlayedHistoryFromDisk()
            }
        }
    }

    func flushPlayedHistoryToDisk() {
        pendingHistorySaveTask?.cancel()
        pendingHistorySaveTask = nil
        guard mayOverwriteHistoryDisk else { return }
        if let data = try? JSONEncoder().encode(playedEntries) {
            try? data.write(to: Self.historyFileURL, options: [.atomic])
        }
    }

    private func schedulePlayedHistorySave() {
        guard mayOverwriteHistoryDisk else { return }
        pendingHistorySaveTask?.cancel()
        let snapshot = playedEntries
        pendingHistorySaveTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: Self.historyFileURL, options: [.atomic])
            }
        }
    }

    private func rebuildPlayedLookupTables() {
        var ids: [String] = []
        var seenIDs = Set<String>()
        var norms = Set<String>()
        for entry in playedEntries {
            if let vid = entry.videoID, !vid.isEmpty, seenIDs.insert(vid).inserted {
                ids.append(vid)
            }
            if seenIDs.insert(entry.id).inserted {
                ids.append(entry.id)
            }
            if !entry.normKey.isEmpty {
                norms.insert(entry.normKey)
            }
        }
        playedHistoryIDs = ids
        playedNormKeys = norms
    }

    func clearPlayedHistory() {
        playedEntries.removeAll()
        playedHistoryIDs.removeAll()
        playedNormKeys.removeAll()
        playedDiscoverStack.removeAll()
        requeuedForwardIDs.removeAll()
        usedSeedVideoIDs.removeAll()
        if let current = MediaManager.shared.currentItem {
            recordPlayedTrack(current)
            refreshIfNeeded(for: current, force: true)
        } else {
            flushPlayedHistoryToDisk()
        }
    }

    private func appendPlayedEntry(
        id: String,
        videoID: String?,
        normKey: String,
        title: String,
        artist: String
    ) {
        let entryID = !id.isEmpty ? id : (!normKey.isEmpty ? "key:\(normKey)" : UUID().uuidString)
        playedEntries.removeAll { existing in
            existing.id == entryID
                || (videoID != nil && !videoID!.isEmpty && existing.videoID == videoID)
                || (!normKey.isEmpty && existing.normKey == normKey)
        }
        playedEntries.insert(
            DiscoverPlayedEntry(
                id: entryID,
                videoID: videoID,
                normKey: normKey,
                title: title,
                artist: artist,
                playedAt: .now
            ),
            at: 0
        )
        if playedEntries.count > Self.maxPersistedHistoryCount {
            playedEntries = Array(playedEntries.prefix(Self.maxPersistedHistoryCount))
        }
        rebuildPlayedLookupTables()
        schedulePlayedHistorySave()
    }

    private func currentExclusionIDs(including seedItem: MediaItem?) -> Set<String> {
        var ids = Set(playedHistoryIDs)
        let mm = MediaManager.shared
        let itemsToExclude = [seedItem, mm.currentItem].compactMap { $0 }
        for track in itemsToExclude {
            if let vid = mm.sourceVideoID(for: track), !vid.isEmpty {
                ids.insert(vid)
            }
            if track.relativePath.hasPrefix("__remote__/") {
                let raw = String(track.relativePath.dropFirst("__remote__/".count))
                if let first = raw.split(separator: "/").first, !first.isEmpty {
                    ids.insert(String(first))
                }
            }
            ids.insert("local:\(track.relativePath)")
        }
        return ids
    }

    private func currentExclusionNorms(including seedItem: MediaItem?) -> Set<String> {
        var norms = playedNormKeys
        let mm = MediaManager.shared
        let itemsToExclude = [seedItem, mm.currentItem].compactMap { $0 }
        for track in itemsToExclude {
            for k in canonicalKeys(for: track) {
                norms.insert(k)
            }
        }
        return norms
    }

    private func canonicalKeys(for item: MediaItem) -> Set<String> {
        var keys = Set<String>()
        let clean = cleanedMetadata(for: item)
        let cleanKey = Self.normalizedTrackKey(title: clean.song, artist: clean.artist)
        if !cleanKey.isEmpty { keys.insert(cleanKey) }
        let rawKey = Self.normalizedTrackKey(title: item.displayTitle, artist: item.artist ?? "")
        if !rawKey.isEmpty { keys.insert(rawKey) }
        return keys
    }

    private func recordPlayedTrack(_ item: MediaItem) {
        let vid = MediaManager.shared.sourceVideoID(for: item)
        if let vid, !vid.isEmpty {
            appendHistoryID(vid)
        }
        let clean = cleanedMetadata(for: item)
        let norm = Self.normalizedTrackKey(title: clean.song, artist: clean.artist)
        let entryID = (vid?.isEmpty == false) ? vid! : (!norm.isEmpty ? "key:\(norm)" : "local:\(item.relativePath)")
        appendPlayedEntry(
            id: entryID,
            videoID: vid,
            normKey: norm,
            title: clean.song.isEmpty ? item.displayTitle : clean.song,
            artist: clean.artist
        )
    }

    private func recordPlayedDiscoverItem(_ discoverItem: DiscoverQueueItem) {
        appendHistoryID(discoverItem.id)
        if let vid = discoverItem.videoID {
            appendHistoryID(vid)
        }
        let norm = Self.normalizedTrackKey(title: discoverItem.title, artist: discoverItem.artist)
        appendPlayedEntry(
            id: discoverItem.id,
            videoID: discoverItem.videoID,
            normKey: norm,
            title: discoverItem.title,
            artist: discoverItem.artist
        )
    }

    private func appendHistoryID(_ id: String) {
        guard !id.isEmpty else { return }
        playedHistoryIDs.removeAll { $0 == id }
        playedHistoryIDs.insert(id, at: 0)
        if playedHistoryIDs.count > Self.maxPersistedHistoryCount {
            playedHistoryIDs = Array(playedHistoryIDs.prefix(Self.maxPersistedHistoryCount))
        }
    }

    private func matches(_ discoverItem: DiscoverQueueItem, item: MediaItem) -> Bool {
        if let vid = discoverItem.videoID,
           !vid.isEmpty,
           let itemVid = MediaManager.shared.sourceVideoID(for: item),
           vid == itemVid {
            return true
        }
        if item.relativePath.hasPrefix("__remote__/"),
           let vid = discoverItem.videoID, !vid.isEmpty,
           item.relativePath.contains(vid) {
            return true
        }
        if let local = discoverItem.localRelativePath, local == item.relativePath {
            return true
        }
        let dNorm = Self.normalizedTrackKey(title: discoverItem.title, artist: discoverItem.artist)
        guard !dNorm.isEmpty else { return false }
        if canonicalKeys(for: item).contains(dNorm) {
            return true
        }
        let dSongOnly = Self.normalizedSongOnlyKey(title: discoverItem.title, artist: discoverItem.artist)
        let iClean = cleanedMetadata(for: item)
        let iSongOnly = Self.normalizedSongOnlyKey(title: iClean.song, artist: iClean.artist)
        let dArtistEmpty = Self.isPlaceholderArtist(discoverItem.artist)
        let iArtistEmpty = Self.isPlaceholderArtist(iClean.artist)
        return !dSongOnly.isEmpty && dSongOnly == iSongOnly && (dArtistEmpty || iArtistEmpty)
    }

    private func findCachedLocalMatch(for discoverItem: DiscoverQueueItem, in library: [MediaItem]) -> MediaItem? {
        let mm = MediaManager.shared
        if let rel = discoverItem.localRelativePath,
           let direct = library.first(where: { $0.relativePath == rel }),
           mm.isPlayableCachedMediaItem(direct) {
            return direct
        }
        return mm.findVerifiedLocalMatch(
            title: discoverItem.title,
            artist: Self.isPlaceholderArtist(discoverItem.artist) ? nil : discoverItem.artist,
            expectedDuration: TrendingArtistsService.trustworthyExpectedTrackDuration(discoverItem.durationSeconds),
            videoID: discoverItem.videoID
        )
    }

    private func buildLocalRelatedItems(
        for seed: MediaItem,
        cleanArtist: String,
        cleanTitle: String,
        skippingShown: Bool = false
    ) -> [DiscoverQueueItem] {
        let mm = MediaManager.shared
        let seedGenre = ArtistDatabase.genre(forArtist: cleanArtist)
        let seedArtistKey = ArtistDatabase.normalizeLookupKey(cleanArtist)
        let seedTitleKey = ArtistDatabase.normalizeLookupKey(cleanTitle)

        var scored: [(score: Int, item: MediaItem)] = []
        let exclusionIDs = currentExclusionIDs(including: seed)
        let exclusionNorms = currentExclusionNorms(including: seed)
        let activeCurrent = mm.currentItem
        for cand in mm.items where cand.relativePath != seed.relativePath && cand.relativePath != activeCurrent?.relativePath {
            if let candVid = mm.sourceVideoID(for: cand), exclusionIDs.contains(candVid) { continue }
            if exclusionIDs.contains("local:\(cand.relativePath)") { continue }
            if skippingShown, shownIDs.contains("local:\(cand.relativePath)") { continue }
            if !canonicalKeys(for: cand).isDisjoint(with: exclusionNorms) { continue }
            let meta = cleanedMetadata(for: cand)
            let candArtistKey = ArtistDatabase.normalizeLookupKey(meta.artist)
            let candTitleKey = ArtistDatabase.normalizeLookupKey(meta.song)
            if candTitleKey == seedTitleKey && candArtistKey == seedArtistKey { continue }

            var score = 0
            if !seedArtistKey.isEmpty && candArtistKey == seedArtistKey {
                score += 100
            } else if let sg = seedGenre,
                      let cg = ArtistDatabase.genre(forArtist: meta.artist),
                      sg.caseInsensitiveCompare(cg) == .orderedSame {
                score += 45
            }
            if cand.isVideo == seed.isVideo { score += 10 }
            if mm.isFavorite(cand) { score += 15 }
            if score > 0 {
                scored.append((score, cand))
            }
        }

        scored.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.item.dateAdded > $1.item.dateAdded
        }

        return scored.prefix(12).map { entry in
            let meta = cleanedMetadata(for: entry.item)
            let reason = entry.score >= 100 ? "In Your Library • \(meta.artist)" : "In Your Library • Related"
            return DiscoverQueueItem(
                id: "local:\(entry.item.relativePath)",
                videoID: mm.sourceVideoID(for: entry.item),
                title: meta.song,
                artist: meta.artist.isEmpty ? "Unknown Artist" : meta.artist,
                album: entry.item.album,
                artworkURL: nil,
                durationSeconds: entry.item.durationSeconds,
                durationText: entry.item.formattedDuration,
                kind: entry.item.isVideo ? .video : .song,
                localRelativePath: entry.item.relativePath,
                relationReason: reason
            )
        }
    }

    private func mergeOnline(
        _ online: [DiscoverQueueItem],
        withOffline offline: [DiscoverQueueItem],
        seedItem: MediaItem
    ) -> [DiscoverQueueItem] {
        let mm = MediaManager.shared
        let library = mm.items
        var seenIDs = currentExclusionIDs(including: seedItem)
        var seenNorms = currentExclusionNorms(including: seedItem)
        let activeItems = [seedItem, mm.currentItem].compactMap { $0 }
        let activeSongOnlyKeys = Set(activeItems.map { track in
            let clean = cleanedMetadata(for: track)
            return Self.normalizedSongOnlyKey(title: clean.song, artist: clean.artist)
        }.filter { !$0.isEmpty })

        var result: [DiscoverQueueItem] = []
        // The same song as a different upload ("Great Days - Karen Aoki [Original]" by S4M, "Great Days - Karen Aoki
        // & Daisuke Hasegawa" by Glasses Duck) only appears once, and never when that song is playing.
        var artistNames = Set<String>()
        for track in activeItems {
            artistNames.formUnion(Self.artistNameKeys(cleanedMetadata(for: track).artist))
            artistNames.formUnion(Self.artistNameKeys(track.artist ?? ""))
        }
        var seedSongKeys = Set<String>()
        var acceptedSongKeys = Set<String>()
        // One version of each song at most: remixes, sped-up, live, covers and lyric uploads of a song that's playing,
        // already played or already queued are left out ("the same song 6 times").
        var takenBaseKeys = Set(activeItems.compactMap { track -> String? in
            let clean = cleanedMetadata(for: track)
            return Self.baseSongKey(title: clean.song, artist: clean.artist)
        })
        for track in activeItems {
            if let key = Self.baseSongKey(title: track.displayTitle, artist: track.artist ?? "") { takenBaseKeys.insert(key) }
        }
        for norm in playedNormKeys {
            if let song = norm.split(separator: "|").first, let key = Self.baseSongKey(normalizedSong: String(song)) {
                takenBaseKeys.insert(key)
            }
        }
        for track in activeItems {
            let clean = cleanedMetadata(for: track)
            seedSongKeys.formUnion(Self.songIdentityKeys(title: clean.song, artist: clean.artist, knownArtists: artistNames))
            seedSongKeys.formUnion(Self.songIdentityKeys(title: track.displayTitle, artist: track.artist ?? "", knownArtists: artistNames))
        }

        func appendIfUnique(_ candidate: DiscoverQueueItem) {
            if seenIDs.contains(candidate.id) { return }
            if Self.isNotASong(candidate.title) { return }
            if let vid = candidate.videoID, !vid.isEmpty {
                guard seenIDs.insert(vid).inserted else { return }
            }
            if let rel = candidate.localRelativePath, !rel.isEmpty {
                if seenIDs.contains("local:\(rel)") { return }
            }
            for active in activeItems where matches(candidate, item: active) {
                return
            }
            let norm = Self.normalizedTrackKey(title: candidate.title, artist: candidate.artist)
            if !norm.isEmpty {
                guard seenNorms.insert(norm).inserted else { return }
            }
            if Self.isPlaceholderArtist(candidate.artist) {
                let songOnly = Self.normalizedSongOnlyKey(title: candidate.title, artist: candidate.artist)
                if !songOnly.isEmpty && activeSongOnlyKeys.contains(songOnly) {
                    return
                }
            }
            let songKeys = Self.songIdentityKeys(
                title: candidate.title,
                artist: candidate.artist,
                knownArtists: artistNames.union(Self.artistNameKeys(candidate.artist))
            )
            // Another upload of the song that's playing.
            if !songKeys.isDisjoint(with: seedSongKeys) { return }
            if let base = Self.baseSongKey(title: candidate.title, artist: candidate.artist) {
                guard takenBaseKeys.insert(base).inserted else { return }
            }
            // Two uploads of the same other song: the first one stays.
            if let key = Self.queueSongKey(title: candidate.title, artist: candidate.artist) {
                guard acceptedSongKeys.insert(key).inserted else { return }
            }
            if let local = findCachedLocalMatch(for: candidate, in: library),
               candidate.localRelativePath == nil {
                result.append(DiscoverQueueItem(
                    id: candidate.id,
                    videoID: candidate.videoID ?? MediaManager.shared.sourceVideoID(for: local),
                    title: candidate.title,
                    artist: candidate.artist,
                    album: candidate.album ?? local.album,
                    artworkURL: candidate.artworkURL,
                    durationSeconds: candidate.durationSeconds ?? local.durationSeconds,
                    durationText: candidate.durationText ?? local.formattedDuration,
                    kind: local.isVideo ? .video : candidate.kind,
                    localRelativePath: local.relativePath,
                    relationReason: candidate.relationReason
                ))
            } else {
                result.append(candidate)
            }
        }

        for item in online {
            appendIfUnique(item)
        }
        for item in offline where result.count < 35 {
            appendIfUnique(item)
        }
        return result
    }

    // MARK: - Non-Isolated Online YouTube Music Related Mix + Videos

    /// Normalized names in an artist credit ("Karen Aoki / Daisuke Hasegawa" -> both names, and the whole credit).
    nonisolated static func artistNameKeys(_ artist: String) -> Set<String> {
        var keys = Set<String>()
        let whole = ArtistDatabase.normalizeLookupKey(artist)
        if !whole.isEmpty { keys.insert(whole) }
        let parts = artist.replacingOccurrences(
            of: #"\s*(/|&|,|\+|\bx\b|\bfeat\.?|\bft\.?|\band\b)\s*"#,
            with: "|",
            options: [.regularExpression, .caseInsensitive]
        ).split(separator: "|")
        for part in parts {
            let key = ArtistDatabase.normalizeLookupKey(String(part))
            if !key.isEmpty { keys.insert(key) }
        }
        return keys
    }

    /// The explicit version a title marks ("v2", "ver. 3", "version 2"), or nil.
    nonisolated static func explicitVersionTag(_ title: String) -> String? {
        let pattern = #"(?i)\b(?:v|ver\.?|version)\s*([2-9])\b"#
        guard let range = title.range(of: pattern, options: .regularExpression) else { return nil }
        let digits = title[range].filter(\.isNumber)
        return digits.isEmpty ? nil : "v\(digits)"
    }

    /// Keys that identify which song an upload is, whatever the channel or video: the cleaned song title plus each
    /// " - " / " | " part of the raw title that isn't an artist name. Two uploads sharing a key are the same song,
    /// unless the title explicitly marks a different version (v2, v3).
    nonisolated static func songIdentityKeys(title: String, artist: String, knownArtists: Set<String>) -> Set<String> {
        var raw = Set<String>()
        let songOnly = normalizedSongOnlyKey(title: title, artist: artist)
        if !songOnly.isEmpty { raw.insert(songOnly) }
        let stripped = title.replacingOccurrences(
            of: #"\[[^\]]*\]|\([^)]*\)|【[^】]*】|「|」"#,
            with: " ",
            options: .regularExpression
        )
        let parts = stripped.replacingOccurrences(
            of: #"\s+[-–—|]\s+|\s*[|｜]\s*"#,
            with: "\u{1F}",
            options: .regularExpression
        ).split(separator: "\u{1F}")
        for part in parts {
            let key = ArtistDatabase.normalizeLookupKey(String(part))
            if key.count >= 2 { raw.insert(key) }
        }
        let artistKeys = knownArtists.union(artistNameKeys(artist))
        let version = explicitVersionTag(title)
        var keys = Set<String>()
        for key in raw where !artistKeys.contains(key) && !isGenericTitlePart(key) {
            let base = key.replacingOccurrences(
                of: #"\b(?:v|ver|version)\s*[2-9]\b"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            ).trimmingCharacters(in: .whitespaces)
            guard !base.isEmpty else { continue }
            keys.insert(version.map { "\(base)#\($0)" } ?? base)
        }
        return keys
    }

    /// Words that describe an upload rather than name a song; title parts containing them never identify a song
    /// (two different anime openings can share "JoJo's Bizarre Adventure | Opening").
    nonisolated static let genericTitleWords: Set<String> = [
        "official", "video", "audio", "lyric", "lyrics", "mv", "hd", "4k", "remaster", "remastered", "opening",
        "ending", "op", "ed", "ost", "soundtrack", "episode", "trailer", "medley", "compilation", "full", "album",
        "playlist", "mix", "topic", "visualizer", "live", "cover", "remix", "instrumental", "karaoke", "amv"
    ]

    nonisolated static func isGenericTitlePart(_ key: String) -> Bool {
        key.split(separator: " ").contains { genericTitleWords.contains(String($0)) }
    }

    /// Key for spotting two uploads of the same non-playing song in the queue, or nil when the title is too
    /// generic to tell.
    nonisolated static func queueSongKey(title: String, artist: String) -> String? {
        let song = normalizedSongOnlyKey(title: title, artist: artist)
        guard song.count >= 2, !isGenericTitlePart(song) else { return nil }
        let base = song.replacingOccurrences(
            of: #"\b(?:v|ver|version)\s*[2-9]\b"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        ).trimmingCharacters(in: .whitespaces)
        guard !base.isEmpty else { return nil }
        return explicitVersionTag(title).map { "\(base)#\($0)" } ?? base
    }

    /// Videos about a song rather than the song ("The Making of 'Nonsense' (Vevo Footnotes)", interviews, reactions).
    nonisolated static func isNotASong(_ title: String) -> Bool {
        let lower = title.lowercased()
        let phrases = [
            "making of", "footnotes", "behind the scenes", "behind-the-scenes", "interview", "reaction", "reacts",
            "documentary", "trailer", "teaser", "breakdown of", "explained", "tutorial", "how to play", "podcast",
            "q&a", "vlog", "unboxing", "first listen", "live stream", "livestream", "full concert", "full album"
        ]
        return phrases.contains { lower.contains($0) }
    }

    /// Words that only say which version or upload of a song it is.
    nonisolated static let versionWords: Set<String> = [
        "remix", "remixed", "rmx", "sped", "slowed", "reverb", "nightcore", "8d", "live", "cover", "acoustic",
        "instrumental", "karaoke", "lyrics", "lyric", "official", "audio", "video", "music", "mv", "visualizer",
        "extended", "clean", "explicit", "version", "ver", "edit", "radio", "remaster", "remastered", "hd", "4k",
        "tiktok", "mix", "bootleg", "mashup", "unplugged", "demo", "piano", "orchestral", "speed", "daycore",
        "v2", "v3", "v4", "feat", "ft", "prod"
    ]

    /// The song itself, whatever the version or upload ("Espresso (sped up)", "Espresso - Live", "Espresso Remix"
    /// all give "espresso"), or nil when too little is left to tell.
    nonisolated static func baseSongKey(title: String, artist: String) -> String? {
        baseSongKey(normalizedSong: ArtistDatabase.normalizeLookupKey(
            title.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|【[^】]*】"#, with: " ", options: .regularExpression)
        ), artist: artist, rawTitle: title)
    }

    nonisolated static func baseSongKey(normalizedSong: String, artist: String = "", rawTitle: String? = nil) -> String? {
        var song = normalizedSong
        if let rawTitle {
            let cleaned = normalizedSongOnlyKey(title: rawTitle, artist: artist)
            if !cleaned.isEmpty { song = cleaned }
        }
        let artistWords = Set(artistNameKeys(artist).flatMap { $0.split(separator: " ").map(String.init) })
        song = song.replacingOccurrences(of: #"\bsped up\b|\bslowed down\b|\bvs\b.*$|\b(?:feat|ft|featuring|prod)\b.*$"#,
                                         with: " ", options: .regularExpression)
        // "Nonsense (Remix) with Coi Leray": a guest credit after a tagged title isn't part of the song's name.
        if let rawTitle, rawTitle.contains("(") || rawTitle.contains("[") {
            song = song.replacingOccurrences(of: #"\bwith\b.*$"#, with: " ", options: .regularExpression)
        }
        // "Song - Artist" uploads: keep only the part that isn't the artist.
        let words = song.split(separator: " ").map(String.init).filter {
            !versionWords.contains($0) && !(artistWords.contains($0) && !artistWords.isEmpty)
        }
        let key = words.joined(separator: " ")
        return key.count >= 3 ? key : nil
    }

    nonisolated private static func isPlaceholderArtist(_ artist: String) -> Bool {
        let norm = ArtistDatabase.normalizeLookupKey(artist)
        return norm.isEmpty
            || norm == "unknown artist"
            || norm == "youtube music"
            || norm == "youtube video"
            || norm == "various artists"
    }

    /// Title/artist cleanup runs many regular expressions; results are remembered so redraws don't redo them.
    private final class KeyMemo: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: String] = [:]
        func value(_ key: String, compute: () -> String) -> String {
            lock.lock()
            if let hit = values[key] {
                lock.unlock()
                return hit
            }
            lock.unlock()
            let computed = compute()
            lock.lock()
            if values.count > 5000 { values.removeAll(keepingCapacity: true) }
            values[key] = computed
            lock.unlock()
            return computed
        }
    }
    nonisolated private static let songOnlyMemo = KeyMemo()
    nonisolated private static let trackKeyMemo = KeyMemo()

    nonisolated private static func normalizedSongOnlyKey(title: String, artist: String) -> String {
        songOnlyMemo.value(title + "\u{1}" + artist) { computeSongOnlyKey(title: title, artist: artist) }
    }

    nonisolated private static func computeSongOnlyKey(title: String, artist: String) -> String {
        let extracted = ArtistDatabase.extractArtists(
            rawArtistTag: isPlaceholderArtist(artist) ? nil : artist,
            rawTitle: title,
            isArtistVerified: false
        )
        let effectiveArtist = extracted.primaryArtist.isEmpty ? (isPlaceholderArtist(artist) ? nil : artist) : extracted.primaryArtist
        let cleaned = ArtistDatabase.cleanSongTitleForSearch(rawTitle: title, rawArtistTag: effectiveArtist)
        let song = cleaned.songOnly.isEmpty ? title : cleaned.songOnly
        return ArtistDatabase.normalizeLookupKey(song)
    }

    nonisolated static func normalizedTrackKey(title: String, artist: String) -> String {
        trackKeyMemo.value(title + "\u{1}" + artist) { computeTrackKey(title: title, artist: artist) }
    }

    nonisolated private static func computeTrackKey(title: String, artist: String) -> String {
        let extracted = ArtistDatabase.extractArtists(
            rawArtistTag: isPlaceholderArtist(artist) ? nil : artist,
            rawTitle: title,
            isArtistVerified: false
        )
        let effectiveArtist = extracted.primaryArtist.isEmpty
            ? (isPlaceholderArtist(artist) ? "" : artist)
            : extracted.primaryArtist
        let cleaned = ArtistDatabase.cleanSongTitleForSearch(
            rawTitle: title,
            rawArtistTag: effectiveArtist.isEmpty ? nil : effectiveArtist
        )
        let resolvedSong = cleaned.songOnly.isEmpty ? title : cleaned.songOnly
        let resolvedArtist = isPlaceholderArtist(effectiveArtist) ? "" : ArtistDatabase.canonicalizeSingle(effectiveArtist)
        let t = ArtistDatabase.normalizeLookupKey(resolvedSong)
        let a = ArtistDatabase.normalizeLookupKey(resolvedArtist)
        if t.isEmpty && a.isEmpty { return "" }
        return "\(t)|\(a)"
    }

    nonisolated private static func fetchOnlineRelatedItems(
        for seedItem: MediaItem,
        seedVideoID: String?,
        cleanSong: String,
        cleanArtist: String,
        videoCache: [String: String],
        excludedIDs: Set<String>,
        excludedNorms: Set<String>
    ) async -> (resolvedSeedVideoID: String?, items: [DiscoverQueueItem]) {
        let cacheKey = normalizedTrackKey(title: cleanSong, artist: cleanArtist)
        var workingVideoID = seedVideoID ?? videoCache[cacheKey]
        var seedMatchVerified = (workingVideoID != nil && !(workingVideoID?.isEmpty ?? true))

        if workingVideoID == nil || workingVideoID?.isEmpty == true {
            let query = [cleanArtist, cleanSong]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if !query.isEmpty {
                let hits = await PlaylistURLImporter.searchYouTubeTracks(query: query, limit: 6)
                if let best = TrendingArtistsService.pickBestYouTubeHit(
                    hits,
                    title: cleanSong,
                    artist: cleanArtist,
                    expectedDurationSeconds: seedItem.durationSeconds
                ) {
                    workingVideoID = best.videoID
                    let normBestTitle = ArtistDatabase.normalizedMatchCoreTitle(best.title)
                    let normSeedTitle = ArtistDatabase.normalizedMatchCoreTitle(cleanSong)
                    let titleCompatible = !normSeedTitle.isEmpty && (normBestTitle == normSeedTitle || normBestTitle.contains(normSeedTitle))
                    let durationCompatible: Bool = {
                        guard let expected = TrendingArtistsService.trustworthyExpectedTrackDuration(seedItem.durationSeconds),
                              let actual = best.durationSeconds, actual > 10 else { return true }
                        return abs(actual - expected) <= max(45, expected * 0.25)
                    }()
                    seedMatchVerified = titleCompatible && durationCompatible
                }
            }
        }

        guard let activeVideoID = workingVideoID, !activeVideoID.isEmpty else {
            return (nil, [])
        }

        async let mixTask = fetchYouTubeMusicRadioMix(
            videoID: activeVideoID,
            fallbackArtist: cleanArtist,
            excludedIDs: excludedIDs,
            excludedNorms: excludedNorms
        )
        // With "Official audio for YouTube search" on, music videos are only a fallback for when the radio has
        // little to offer: album versions keep published lyric timing in line.
        let prefersOfficialAudio = AppSettings.prefersOfficialAudio
        let relatedVideos: @Sendable () async -> [DiscoverQueueItem] = {
            guard !cleanArtist.isEmpty || !cleanSong.isEmpty else { return [] }
            let mvQuery = cleanArtist.isEmpty ? "\(cleanSong) official video" : "\(cleanArtist) \(cleanSong) music video"
            return await fetchRelatedMusicVideos(
                query: mvQuery,
                defaultArtist: cleanArtist,
                excludedIDs: Array(excludedIDs.union([activeVideoID])),
                excludedNorms: excludedNorms
            )
        }
        async let mvTask: [DiscoverQueueItem] = {
            if prefersOfficialAudio { return [] }
            return await relatedVideos()
        }()

        var mixItems = await mixTask
        var mvItems = await mvTask
        if prefersOfficialAudio {
            mixItems = songsBeforeVideos(mixItems)
            if mixItems.count < 5 { mvItems = await relatedVideos() }
        }

        // Interleave related Music Videos early if the user is watching a video, or mix cleanly after top related tracks.
        var combined: [DiscoverQueueItem] = []
        if seedItem.isVideo {
            combined.append(contentsOf: mvItems.prefix(4))
            combined.append(contentsOf: mixItems)
            combined.append(contentsOf: mvItems.dropFirst(4))
        } else {
            combined.append(contentsOf: mixItems.prefix(3))
            combined.append(contentsOf: mvItems.prefix(3))
            combined.append(contentsOf: mixItems.dropFirst(3))
            combined.append(contentsOf: mvItems.dropFirst(3))
        }

        return (seedMatchVerified ? activeVideoID : nil, combined)
    }

    nonisolated private static func fetchYouTubeMusicRadioMix(
        videoID: String,
        fallbackArtist: String,
        excludedIDs: Set<String>,
        excludedNorms: Set<String>
    ) async -> [DiscoverQueueItem] {
        guard let apiURL = URL(string: "https://music.youtube.com/youtubei/v1/next?prettyPrint=false") else {
            return []
        }
        let body: [String: Any] = [
            "videoId": videoID,
            "playlistId": "RDAMVM\(videoID)",
            "context": [
                "client": [
                    "clientName": "WEB_REMIX",
                    "clientVersion": remixClientVersion,
                    "hl": "en",
                    "gl": "US"
                ]
            ]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return [] }

        var req = URLRequest(url: apiURL)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(webUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        req.setValue("https://music.youtube.com/", forHTTPHeaderField: "Referer")
        req.setValue("67", forHTTPHeaderField: "X-YouTube-Client-Name")
        req.setValue(remixClientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }

        var rawPanels: [[String: Any]] = []
        collectPanelRenderers(in: json, into: &rawPanels)

        var out: [DiscoverQueueItem] = []
        for panel in rawPanels {
            guard let vid = panel["videoId"] as? String, !vid.isEmpty else { continue }
            if vid == videoID || excludedIDs.contains(vid) { continue }

            let title = extractText(from: panel["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }

            let shortByline = extractText(from: panel["shortBylineText"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let longByline = extractText(from: panel["longBylineText"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = longByline.components(separatedBy: " • ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let artist = shortByline.isEmpty ? (parts.first ?? fallbackArtist) : shortByline
            let album = (parts.count >= 2 && !parts[1].isEmpty && parts[1].count > 1) ? parts[1] : nil

            let norm = normalizedTrackKey(title: title, artist: artist)
            if excludedNorms.contains(norm) { continue }

            let durText = extractText(from: panel["lengthText"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if durText.lowercased().contains("live") || title.lowercased().contains("#shorts") { continue }
            let durSec = parseDurationText(durText)
            if let durSec, (durSec < 45 || durSec > 900) { continue }

            let nav = panel["navigationEndpoint"] as? [String: Any]
            let watch = nav?["watchEndpoint"] as? [String: Any]
            let configs = watch?["watchEndpointMusicSupportedConfigs"] as? [String: Any]
            let musicCfg = configs?["watchEndpointMusicConfig"] as? [String: Any]
            let mvType = (musicCfg?["musicVideoType"] as? String) ?? ""
            let isVideo = mvType == "MUSIC_VIDEO_TYPE_OMV" || mvType == "MUSIC_VIDEO_TYPE_UGC"
            let isAudioCatalogTrack = (mvType == "MUSIC_VIDEO_TYPE_ATV") || (mvType == "MUSIC_VIDEO_TYPE_OMV" && album != nil && !ArtistDatabase.looksLikeUploaderChannel(artist))
            let sanitizedYT: ArtistDatabase.YouTubeTrackMetadata? = isAudioCatalogTrack
                ? nil
                : ArtistDatabase.sanitizeYouTubeTrackDetails(rawTitle: title, rawAuthor: artist.isEmpty ? nil : artist)
            let displayTitle = sanitizedYT?.title.isEmpty == false ? sanitizedYT!.title : title
            let displayArtist: String = {
                if isAudioCatalogTrack {
                    return artist.isEmpty ? "YouTube Music" : artist
                }
                if let parsed = sanitizedYT?.artist, !parsed.isEmpty {
                    return parsed
                }
                return "Unknown Artist"
            }()

            let thumbArr = (panel["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
            let artURL = (thumbArr?.last?["url"] as? String).flatMap(URL.init(string:))

            let reason = isVideo ? "Related Music Video" : "Related • \(displayArtist)"
            out.append(DiscoverQueueItem(
                id: vid,
                videoID: vid,
                title: displayTitle,
                artist: displayArtist,
                album: album,
                artworkURL: artURL,
                durationSeconds: durSec,
                durationText: durText.isEmpty ? nil : durText,
                kind: isVideo ? .video : .song,
                localRelativePath: nil,
                relationReason: reason
            ))
        }
        return out
    }

    nonisolated private static func fetchRelatedMusicVideos(
        query: String,
        defaultArtist: String,
        excludedIDs: [String],
        excludedNorms: Set<String>
    ) async -> [DiscoverQueueItem] {
        let hits = await PlaylistURLImporter.searchYouTubeTracks(query: query, limit: 8)
        let excludedSet = Set(excludedIDs)
        var out: [DiscoverQueueItem] = []
        for hit in hits {
            let vid = hit.videoID
            guard !vid.isEmpty else { continue }
            if excludedSet.contains(vid) { continue }
            guard let durSec = hit.durationSeconds, durSec >= 45 && durSec <= 720 else { continue }

            let sanitized = ArtistDatabase.sanitizeYouTubeTrackDetails(
                rawTitle: hit.title,
                rawAuthor: hit.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultArtist : hit.artist
            )
            let artist = sanitized.artist ?? "Unknown Artist"
            let title = sanitized.title.isEmpty ? hit.title : sanitized.title
            let norm = normalizedTrackKey(title: title, artist: artist)
            if excludedNorms.contains(norm) { continue }

            let artURL = URL(string: "https://i.ytimg.com/vi/\(vid)/hqdefault.jpg")
            let durText = formatDurationText(durSec)
            out.append(DiscoverQueueItem(
                id: vid,
                videoID: vid,
                title: title,
                artist: artist,
                album: nil,
                artworkURL: artURL,
                durationSeconds: durSec,
                durationText: durText,
                kind: .video,
                localRelativePath: nil,
                relationReason: "Related Music Video"
            ))
        }
        return out
    }

    /// Album songs first, then music videos and uploads, each group in its original order.
    nonisolated static func songsBeforeVideos(_ items: [DiscoverQueueItem]) -> [DiscoverQueueItem] {
        items.filter { $0.kind != .video } + items.filter { $0.kind == .video }
    }

    /// The radio lists some tracks twice: a music video and its album-song "counterpart". With official audio
    /// preferred the album song is kept, otherwise the music video (YouTube Music's own choice).
    nonisolated static func panelChoice(fromWrapper wrapper: [String: Any], prefersOfficialAudio: Bool) -> [String: Any]? {
        let primary = (wrapper["primaryRenderer"] as? [String: Any])?["playlistPanelVideoRenderer"] as? [String: Any]
        guard prefersOfficialAudio else { return primary }
        let counterparts = (wrapper["counterpart"] as? [[String: Any]] ?? []).compactMap {
            ($0["counterpartRenderer"] as? [String: Any])?["playlistPanelVideoRenderer"] as? [String: Any]
        }
        let candidates = ([primary].compactMap { $0 }) + counterparts
        return candidates.first { panelMusicVideoType($0) == "MUSIC_VIDEO_TYPE_ATV" } ?? primary ?? counterparts.first
    }

    nonisolated static func panelMusicVideoType(_ panel: [String: Any]) -> String {
        let watch = (panel["navigationEndpoint"] as? [String: Any])?["watchEndpoint"] as? [String: Any]
        let configs = watch?["watchEndpointMusicSupportedConfigs"] as? [String: Any]
        return ((configs?["watchEndpointMusicConfig"] as? [String: Any])?["musicVideoType"] as? String) ?? ""
    }

    nonisolated static func collectPanelRenderers(in obj: Any, into out: inout [[String: Any]]) {
        if let dict = obj as? [String: Any] {
            if let wrapper = dict["playlistPanelVideoWrapperRenderer"] as? [String: Any] {
                if let chosen = panelChoice(fromWrapper: wrapper, prefersOfficialAudio: AppSettings.prefersOfficialAudio) {
                    out.append(chosen)
                }
                return
            }
            if let panel = dict["playlistPanelVideoRenderer"] as? [String: Any] {
                out.append(panel)
            }
            for (_, val) in dict {
                collectPanelRenderers(in: val, into: &out)
            }
        } else if let arr = obj as? [Any] {
            for item in arr {
                collectPanelRenderers(in: item, into: &out)
            }
        }
    }

    nonisolated private static func extractText(from obj: Any?) -> String {
        guard let dict = obj as? [String: Any] else { return "" }
        if let simple = dict["simpleText"] as? String { return simple }
        if let runs = dict["runs"] as? [[String: Any]] {
            return runs.compactMap { $0["text"] as? String }.joined()
        }
        return ""
    }

    nonisolated private static func formatDurationText(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }

    nonisolated private static func parseDurationText(_ text: String) -> Double? {
        let parts = text.split(separator: ":").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard !parts.isEmpty else { return nil }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        return nil
    }
}
