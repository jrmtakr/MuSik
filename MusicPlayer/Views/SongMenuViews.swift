import SwiftUI

// The three-dot menu shared by every song row, plus the screen-level host that opens what the menu asks for.
//
// The host lives on the screen, not on the row: a row can disappear while its sheet is open (a queued song starts
// playing, "Last Played" reorders), and a sheet attached to the row would close with it.

/// What a three-dot menu asked the current screen to open.
@Observable
final class SongMenuRouter {
    enum Sheet: Identifiable {
        case editInfo(MediaItem)
        case verifyArtist(MediaItem)
        case quickLook(QuickLookTarget)
        case sendToGroup(CollabSongNoteTarget)

        var id: String {
            switch self {
            case .editInfo(let item): return "edit-\(item.relativePath)"
            case .verifyArtist(let item): return "verify-\(item.relativePath)"
            case .quickLook(let target): return "look-\(target.id)"
            case .sendToGroup(let target): return "group-\(target.id)"
            }
        }
    }

    var sheet: Sheet?
    var artistPageName: String?
    private(set) var renameTarget: MediaItem?
    var renameText = ""
    var deleteTarget: MediaItem?
    var deleteFileTarget: LocalFile?
    var newPlaylistTarget: MediaItem?

    func startRename(_ item: MediaItem) {
        renameText = item.name
        renameTarget = item
    }

    func endRename() {
        renameTarget = nil
    }
}

/// Picks the artist whose page "Go to Artist" opens for a song's artist label.
enum SongMenuArtist {
    private static let collaborationRegex = try? NSRegularExpression(
        pattern: #"\s(?:feat\.?|ft\.?|featuring)\s"#,
        options: [.caseInsensitive]
    )

    /// Returns nil when the song has no real artist, so the menu can leave the option out.
    static func pageName(for rawArtist: String?) -> String? {
        guard let raw = rawArtist?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !ArtistDatabase.isUnknownArtistPlaceholder(raw),
              !ArtistDatabase.isJunkArtistString(raw) else {
            return nil
        }
        let whole = ArtistDatabase.canonicalizeSingle(raw)
        let parts = ArtistDatabase.splitAndCanonicalize(raw)
        guard parts.count > 1, let first = parts.first else { return whole }

        // "Drake, 21 Savage" and "X feat. Y" are collaborations. "Someone & The Somethings" may be one band, so only
        // split on weaker separators such as "&" when the first name is an artist we know.
        let isClearCollaboration: Bool = {
            if raw.contains(",") || raw.contains(";") { return true }
            guard let regex = Self.collaborationRegex else { return false }
            let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
            return regex.firstMatch(in: raw, options: [], range: range) != nil
        }()
        return isClearCollaboration || ArtistDatabase.lookup(first) != nil ? first : whole
    }
}

// MARK: - Screen host

private struct SongMenuHostModifier: ViewModifier {
    @Environment(MediaManager.self) private var mediaManager

    let showPlayerSheet: Binding<Bool>?
    /// Set when the screen already has its own way to open an artist page.
    let openArtistPage: ((String) -> Void)?

    @State private var router = SongMenuRouter()
    @State private var playlistName = ""

    private var isRenaming: Binding<Bool> {
        Binding(
            get: { router.renameTarget != nil },
            set: { if !$0 { router.endRename() } }
        )
    }

    private func isPresent<T>(_ path: ReferenceWritableKeyPath<SongMenuRouter, T?>) -> Binding<Bool> {
        Binding(
            get: { router[keyPath: path] != nil },
            set: { if !$0 { router[keyPath: path] = nil } }
        )
    }

    @ViewBuilder
    private func attachArtistNavigation<V: View>(_ view: V) -> some View {
        if let openArtistPage {
            view
                .onChange(of: router.artistPageName) { _, name in
                    guard let name else { return }
                    router.artistPageName = nil
                    openArtistPage(name)
                }
        } else {
            view
                .navigationDestination(item: $router.artistPageName) { name in
                    ArtistProfileView(artistName: name, showPlayerSheet: showPlayerSheet)
                }
        }
    }

    func body(content: Content) -> some View {
        attachArtistNavigation(content.environment(router))
            .sheet(item: $router.sheet) { sheet in
                switch sheet {
                case .editInfo(let item): EditTrackInfoSheet(item: item)
                case .verifyArtist(let item): VerifyTrackArtistSheet(item: item)
                case .quickLook(let target): QuickLookSheetView(target: target)
                case .sendToGroup(let target): CollabSongNoteComposerSheet(target: target)
                }
            }
            .alert("Rename Media", isPresented: isRenaming, presenting: router.renameTarget) { item in
                TextField("New name", text: $router.renameText)
                Button("Cancel", role: .cancel) {}
                Button("Save") { mediaManager.rename(item, to: router.renameText) }
            }
            .alert("New Playlist", isPresented: isPresent(\.newPlaylistTarget), presenting: router.newPlaylistTarget) { item in
                TextField("Playlist name", text: $playlistName)
                Button("Cancel", role: .cancel) { playlistName = "" }
                Button("Create & Add") {
                    mediaManager.createPlaylist(name: playlistName, initialPaths: [item.relativePath])
                    playlistName = ""
                }
            } message: { _ in
                Text("Enter a name for your new offline playlist.")
            }
            .alert(
                "Delete \"\(router.deleteTarget?.displayTitle ?? "")\" from device?",
                isPresented: isPresent(\.deleteTarget),
                presenting: router.deleteTarget
            ) { item in
                Button("Delete Permanently", role: .destructive) { mediaManager.delete(item) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This removes the file from your library and all playlists.")
            }
            .alert(
                "Delete \"\(router.deleteFileTarget?.name ?? "")\" from device?",
                isPresented: isPresent(\.deleteFileTarget),
                presenting: router.deleteFileTarget
            ) { file in
                Button("Delete Permanently", role: .destructive) { mediaManager.deleteOtherFile(file) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This permanently removes the file from your device.")
            }
    }
}

extension View {
    /// Lets the three-dot menus inside this screen open artist pages, edit sheets and so on. Every screen that shows
    /// song rows needs it, inside its `NavigationStack`. Leave `showPlayerSheet` nil inside a sheet.
    func songMenuHost(showPlayerSheet: Binding<Bool>? = nil) -> some View {
        modifier(SongMenuHostModifier(showPlayerSheet: showPlayerSheet, openArtistPage: nil))
    }

    /// Same, for a screen that opens artist pages its own way.
    func songMenuHost(openArtistPage: @escaping (String) -> Void) -> some View {
        modifier(SongMenuHostModifier(showPlayerSheet: nil, openArtistPage: openArtistPage))
    }
}

// MARK: - Tapping a row

extension MediaManager {
    /// Tapping a song row: starts the song and opens the player, or opens/resumes when it is already the current one.
    func playFromRow(_ item: MediaItem, showPlayerSheet: Binding<Bool>? = nil, start: () -> Bool) {
        if currentItem?.relativePath == item.relativePath {
            if let showPlayerSheet {
                showPlayerSheet.wrappedValue = true
                if !isPlaying { resume() }
                return
            }
            // The second tap of an accidental double tap must not pause the song that just started.
            guard Date().timeIntervalSince(lastPlaybackStartAt) >= 0.6 else { return }
            togglePlayPause()
        } else if start() {
            showPlayerSheet?.wrappedValue = true
        }
    }
}

// MARK: - Three-dot menus

struct SongMenuIcon: View {
    var tint: Color = .secondary

    var body: some View {
        Image(systemName: "ellipsis.circle")
            .font(.title3)
            .foregroundStyle(tint)
            .frame(width: 34, height: 34)
            .contentShape(Rectangle())
    }
}

/// The full three-dot menu for a song or video saved in the library.
struct LocalSongMenuButton: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(SongMenuRouter.self) private var router: SongMenuRouter?

    let item: MediaItem
    let onPlay: () -> Void
    var tint: Color = .secondary
    // Screens with their own Quick Look, Rename or Edit handling pass it in; the others use the screen host's.
    var onQuickLook: (() -> Void)? = nil
    var onRename: (() -> Void)? = nil
    var onEditInfo: (() -> Void)? = nil
    var onMove: (() -> Void)? = nil
    var onMoveToTop: (() -> Void)? = nil
    var onRemoveFromQueue: (() -> Void)? = nil
    var onRemoveFromPlaylist: (() -> Void)? = nil

    @State private var songIDService = SongIdentificationService.shared

    private var isPlayingThis: Bool {
        mediaManager.currentItem?.relativePath == item.relativePath && mediaManager.isPlaying
    }

    var body: some View {
        Menu {
            playbackActions
            goToArtistAction
            Divider()
            infoActions
            fileActions
            Divider()
            removalActions
        } label: {
            SongMenuIcon(tint: tint)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("More options for \(item.displayTitle)")
    }

    @ViewBuilder
    private var playbackActions: some View {
        Button {
            if isPlayingThis {
                mediaManager.pause()
            } else {
                if songIDService.isBlockedPendingAI(item) {
                    songIDService.prioritize(item)
                }
                onPlay()
            }
        } label: {
            Label(isPlayingThis ? "Pause" : "Play", systemImage: isPlayingThis ? "pause.fill" : "play.fill")
        }

        if let onMoveToTop {
            Button(action: onMoveToTop) {
                Label("Move to Top (Play Next)", systemImage: "arrow.up.to.line")
            }
        }

        if onRemoveFromQueue == nil {
            Button {
                mediaManager.addToNextPlay(item)
            } label: {
                Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }

            Button {
                mediaManager.addToQueue(item)
            } label: {
                Label("Add to Queue", systemImage: "text.append")
            }
        }

        FavoriteMenuItem(item: item, mediaManager: mediaManager)
        LocalPlaylistMenu(item: item, mediaManager: mediaManager, router: router)
    }

    @ViewBuilder
    private var goToArtistAction: some View {
        GoToArtistMenuItem(artist: item.artist, router: router)
    }

    @ViewBuilder
    private var infoActions: some View {
        Button {
            if let onEditInfo {
                onEditInfo()
            } else {
                router?.sheet = .editInfo(item)
            }
        } label: {
            Label("Edit Info & Cover", systemImage: "music.note.list")
        }

        if !item.relativePath.hasPrefix("__remote__/") {
            Button {
                router?.sheet = .verifyArtist(item)
            } label: {
                Label("Verify Artist (Wrapped)", systemImage: "checkmark.seal")
            }
        }
    }

    @ViewBuilder
    private var fileActions: some View {
        if let onMove {
            Button(action: onMove) {
                Label("Move to Folder", systemImage: "folder")
            }
        }

        if !item.isHLS && item.isVideo {
            Button {
                Task { await mediaManager.extractAudioToM4A(item: item) }
            } label: {
                Label("Extract Audio (.m4a)", systemImage: "music.note")
            }
            .disabled(mediaManager.convertingItemID != nil)

            if item.fileExtension.lowercased() != "mp4" {
                Button {
                    Task { await mediaManager.convertToMP4(item: item) }
                } label: {
                    Label("Convert to MP4", systemImage: "film.stack")
                }
                .disabled(mediaManager.convertingItemID != nil)
            }
        }

        if !item.isHLS {
            Button {
                if mediaManager.isPlaying {
                    mediaManager.pause()
                }
                if let onQuickLook {
                    onQuickLook()
                } else {
                    router?.sheet = .quickLook(QuickLookTarget(title: item.displayTitle, fileURL: item.fileURL))
                }
            } label: {
                Label("Quick Look", systemImage: "eye")
            }
        }

        Button {
            if let onRename {
                onRename()
            } else {
                router?.startRename(item)
            }
        } label: {
            Label("Rename", systemImage: "pencil")
        }

        if !item.isHLS {
            ShareLink(item: item.fileURL) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }
    }

    @ViewBuilder
    private var removalActions: some View {
        if let onRemoveFromQueue {
            Button(role: .destructive, action: onRemoveFromQueue) {
                Label("Remove from Queue", systemImage: "minus.circle")
            }
        }

        if let onRemoveFromPlaylist {
            Button(role: .destructive, action: onRemoveFromPlaylist) {
                Label("Remove from Playlist", systemImage: "minus.circle")
            }
        }

        Button(role: .destructive) {
            router?.deleteTarget = item
        } label: {
            Label(
                onRemoveFromPlaylist != nil || onRemoveFromQueue != nil ? "Delete from Device" : "Delete",
                systemImage: "trash"
            )
        }
    }
}

/// Three-dot menu for songs that may not be saved yet: Discover Queue, group playlists and Jams.
struct SongEntryMenuButton: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(SongMenuRouter.self) private var router: SongMenuRouter?

    let title: String
    let artist: String
    let durationSeconds: Double?
    let localMatch: MediaItem?
    var videoID: String? = nil
    var artworkURLString: String? = nil
    var excludeGroupID: UUID? = nil
    var tint: Color = .secondary
    var onPlay: (() -> Void)? = nil
    var onPlayNext: (() -> Void)? = nil
    var onAddToQueue: (() -> Void)? = nil
    var onSaveOffline: (() -> Void)? = nil
    var removeLabel = "Remove"
    var onRemove: (() -> Void)? = nil

    static func exactYouTubeUpload(
        videoID: String?,
        title: String,
        artist: String,
        durationSeconds: Double?,
        artworkURLString: String?
    ) -> LookupOtherUpload? {
        guard let raw = videoID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let pageURL = URL(string: "https://www.youtube.com/watch?v=\(raw)") else {
            return nil
        }
        return LookupOtherUpload(
            source: .youtube,
            uploadID: raw,
            rawTitle: title,
            uploader: artist,
            durationSeconds: durationSeconds,
            playCount: 0,
            artworkURL: artworkURLString.flatMap(URL.init(string:))
                ?? URL(string: "https://i.ytimg.com/vi/\(raw)/hqdefault.jpg"),
            pageURL: pageURL,
            directAudioURL: nil,
            isOfficial: true
        )
    }

    private var matchedStreamLike: LikedStream? {
        mediaManager.likedStreams.first {
            $0.isSameSong(videoID: videoID, title: title, artist: artist, durationSeconds: durationSeconds)
        }
    }

    private func toggleStreamFavorite() {
        AppHaptics.selection()
        if let existing = matchedStreamLike {
            mediaManager.removeStreamLike(existing)
            mediaManager.statusMessage = "Removed from Favorites"
        } else {
            let cleanVID = videoID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedArtwork = artworkURLString
                ?? cleanVID.flatMap { $0.isEmpty ? nil : "https://i.ytimg.com/vi/\($0)/hqdefault.jpg" }
            let like = LikedStream(
                videoID: (cleanVID?.isEmpty == false) ? cleanVID : nil,
                title: title,
                artist: artist,
                durationSeconds: durationSeconds,
                artworkURLString: resolvedArtwork,
                isVideo: false
            )
            mediaManager.addStreamLike(like)
            mediaManager.statusMessage = "Added to Favorites"
        }
    }

    var body: some View {
        Menu {
            if let onPlay {
                Button(action: onPlay) {
                    Label("Play Now", systemImage: "play.fill")
                }
            }
            if let onPlayNext {
                Button(action: onPlayNext) {
                    Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                }
            }
            if let onAddToQueue {
                Button(action: onAddToQueue) {
                    Label("Add to Queue", systemImage: "text.append")
                }
            }

            savedSongActions
            GoToArtistMenuItem(artist: artist, router: router)

            if let onRemove {
                Divider()
                Button(role: .destructive, action: onRemove) {
                    Label(removeLabel, systemImage: "trash")
                }
            }
        } label: {
            SongMenuIcon(tint: tint)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("More options for \(title)")
    }

    @ViewBuilder
    private var savedSongActions: some View {
        if let localMatch {
            FavoriteMenuItem(item: localMatch, mediaManager: mediaManager)
            LocalPlaylistMenu(
                item: localMatch,
                mediaManager: mediaManager,
                router: router,
                excludeGroupID: excludeGroupID
            )
        } else {
            let isLiked = matchedStreamLike != nil
            Button {
                toggleStreamFavorite()
            } label: {
                Label(isLiked ? "Remove Favorite" : "Favorite", systemImage: isLiked ? "heart.slash" : "heart")
            }

            if let onSaveOffline {
                Button(action: onSaveOffline) {
                    Label("Save Offline", systemImage: "arrow.down.circle")
                }
            }
            if !mediaManager.playlists.isEmpty {
                Menu {
                    ForEach(mediaManager.playlists) { playlist in
                        Button {
                            saveToPlaylist(playlist)
                        } label: {
                            Label(playlist.name, systemImage: "plus")
                        }
                    }
                } label: {
                    Label("Add to Playlist", systemImage: "text.badge.plus")
                }
            }
        }
    }

    private func saveToPlaylist(_ playlist: Playlist) {
        mediaManager.statusMessage = "Adding to \"\(playlist.name)\": \(title)"
        let exact = Self.exactYouTubeUpload(
            videoID: videoID,
            title: title,
            artist: artist,
            durationSeconds: durationSeconds,
            artworkURLString: artworkURLString
        )
        Task {
            _ = await TrendingArtistsService.shared.downloadArtistTrackOffline(
                title: title,
                artist: artist,
                downloader: WebMediaDownloader.shared,
                targetPlaylistID: playlist.id,
                expectedDurationSeconds: durationSeconds,
                exactUpload: exact
            )
        }
    }
}

/// Three-dot menu for the Trending rows in Discovery. A separate view so the library search for a saved copy only
/// reruns when the library changes, not each time Discovery redraws.
struct TrendingSongMenuButton: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(TrendingArtistsService.self) private var trendingService
    @Environment(WebMediaDownloader.self) private var downloader
    @Environment(SongMenuRouter.self) private var router: SongMenuRouter?

    let song: TrendingSongItem
    @Binding var showPlayerSheet: Bool
    private let providedLocalMatch: MediaItem?
    private let hasProvidedLocalMatch: Bool

    @State private var resolvedLocalMatch: MediaItem?

    init(song: TrendingSongItem, showPlayerSheet: Binding<Bool>) {
        self.song = song
        self._showPlayerSheet = showPlayerSheet
        self.providedLocalMatch = nil
        self.hasProvidedLocalMatch = false
    }

    init(song: TrendingSongItem, showPlayerSheet: Binding<Bool>, localMatch: MediaItem?) {
        self.song = song
        self._showPlayerSheet = showPlayerSheet
        self.providedLocalMatch = localMatch
        self.hasProvidedLocalMatch = true
    }

    private var effectiveLocalMatch: MediaItem? {
        hasProvidedLocalMatch ? providedLocalMatch : resolvedLocalMatch
    }

    private var goToArtist: (() -> Void)? {
        guard let router, let name = SongMenuArtist.pageName(for: song.artist) else { return nil }
        return { router.artistPageName = name }
    }

    private func refreshLocalMatchIfNeeded() {
        guard !hasProvidedLocalMatch else { return }
        resolvedLocalMatch = mediaManager.findVerifiedLocalMatch(
            title: song.title,
            artist: song.artist,
            expectedDuration: TrendingArtistsService.trustworthyExpectedTrackDuration(song.durationSeconds),
            videoID: song.videoID
        )
    }

    var body: some View {
        let exact = SongEntryMenuButton.exactYouTubeUpload(
            videoID: song.videoID,
            title: song.title,
            artist: song.artist,
            durationSeconds: song.durationSeconds,
            artworkURLString: song.artworkURL?.absoluteString
        )
        CatalogSongMenuButton(
            title: song.title,
            artist: song.artist,
            artworkURL: song.artworkURL,
            durationSeconds: song.durationSeconds,
            localMatch: effectiveLocalMatch,
            isBusy: trendingService.resolvingSongID == song.id,
            exactUpload: exact,
            onStartRadio: {
                showPlayerSheet = true
                Task { @MainActor in
                    trendingService.resolvingSongID = song.id
                    defer {
                        if trendingService.resolvingSongID == song.id {
                            trendingService.resolvingSongID = nil
                        }
                    }
                    _ = await trendingService.startRadioFromCatalogTrack(
                        title: song.title,
                        artist: song.artist,
                        artworkURL: song.artworkURL,
                        durationSeconds: song.durationSeconds,
                        exactUpload: exact
                    )
                }
            },
            onGoToArtist: goToArtist,
            onSaveOffline: {
                Task { _ = await trendingService.cacheTrendingSongOffline(song, downloader: downloader) }
            }
        )
        .onAppear {
            refreshLocalMatchIfNeeded()
        }
        .onChange(of: mediaManager.libraryRevision) { _, _ in
            refreshLocalMatchIfNeeded()
        }
        .onChange(of: song.id) { _, _ in
            refreshLocalMatchIfNeeded()
        }
    }
}

// MARK: - Shared menu items

// These take the manager and router as values instead of reading the environment, because menu content is drawn by
// UIKit outside the row's view tree.

private struct GoToArtistMenuItem: View {
    let artist: String?
    let router: SongMenuRouter?

    var body: some View {
        if let router, let name = SongMenuArtist.pageName(for: artist) {
            Button {
                AppHaptics.selection()
                router.artistPageName = name
            } label: {
                Label("Go to Artist", systemImage: "person.crop.circle")
            }
        }
    }
}

private struct FavoriteMenuItem: View {
    let item: MediaItem
    let mediaManager: MediaManager

    var body: some View {
        let isFavorite = mediaManager.isFavorite(item)
        Button {
            mediaManager.toggleFavorite(item)
        } label: {
            Label(isFavorite ? "Remove Favorite" : "Favorite", systemImage: isFavorite ? "heart.slash" : "heart")
        }
    }
}

private struct LocalPlaylistMenu: View {
    let item: MediaItem
    let mediaManager: MediaManager
    let router: SongMenuRouter?
    var excludeGroupID: UUID? = nil

    var body: some View {
        Menu {
            Button {
                router?.newPlaylistTarget = item
            } label: {
                Label("New Playlist...", systemImage: "plus")
            }

            if !mediaManager.playlists.isEmpty {
                Divider()
                ForEach(mediaManager.playlists) { playlist in
                    let isInPlaylist = mediaManager.playlistContains(item, in: playlist)
                    Button {
                        if isInPlaylist {
                            mediaManager.remove(item, from: playlist)
                        } else {
                            mediaManager.add(item, to: playlist)
                        }
                    } label: {
                        Label(playlist.name, systemImage: isInPlaylist ? "checkmark" : "plus")
                    }
                }
            }

            let targetGroups = GroupPlaylistService.shared.groups.filter { $0.id != excludeGroupID }
            if !targetGroups.isEmpty {
                Divider()
                ForEach(targetGroups) { group in
                    Button {
                        router?.sheet = .sendToGroup(
                            CollabSongNoteTarget(
                                groupID: group.id,
                                songTitle: item.displayTitle,
                                songArtist: item.artist ?? "",
                                localItem: item,
                                youtubeVideoID: mediaManager.sourceVideoID(for: item),
                                durationSeconds: item.durationSeconds
                            )
                        )
                    } label: {
                        Label("Send to Group: \(group.name)", systemImage: "person.2.wave.2")
                    }
                }
            }

            let activeParties = PartyQueueService.shared.parties.filter { $0.isEnded != true }
            if !activeParties.isEmpty {
                Divider()
                ForEach(activeParties) { party in
                    Button {
                        PartyQueueService.shared.queueLocalItem(item, to: party.id)
                    } label: {
                        Label("Queue in Party: \(party.name)", systemImage: "radio")
                    }
                }
            }
        } label: {
            Label("Add to Playlist", systemImage: "text.badge.plus")
        }
    }
}
