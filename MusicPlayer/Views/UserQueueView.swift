import SwiftUI

/// Full Apple Music-style Queue management view ("Playing Next" + Continue Playing + Song Picker).
/// Can be presented standalone as a sheet (from MiniPlayerBar, Library, Playlists, or NowPlaying)
/// or embedded directly inside NowPlayingView.
struct UserQueueSheetView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(\.dismiss) private var dismiss

    @State private var showAddSongsSheet = false
    @State private var showHistorySheet = false

    var body: some View {
        NavigationStack {
            UserQueueContentView(
                isEmbeddedDarkGlass: false,
                onAddSongs: { showAddSongsSheet = true }
            )
            .navigationTitle("Playing Next")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 12) {
                        if !mediaManager.upNextItems.isEmpty {
                            EditButton()
                        }
                        Button {
                            AppHaptics.selection()
                            showHistorySheet = true
                        } label: {
                            Image(systemName: "clock.arrow.circlepath")
                        }
                        .accessibilityLabel("Recently Played History")
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showAddSongsSheet = true
                    } label: {
                        Image(systemName: "plus.circle.fill")
                    }
                    .accessibilityLabel("Add Songs to Queue")

                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .sheet(isPresented: $showAddSongsSheet) {
                QueueSongPickerSheet()
            }
            .sheet(isPresented: $showHistorySheet) {
                ListeningHistorySheetView()
            }
            .songMenuHost()
            .alert(
                "Notice",
                isPresented: Binding(
                    get: { mediaManager.errorMessage != nil },
                    set: { if !$0 { mediaManager.errorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) {
                    mediaManager.errorMessage = nil
                }
            } message: {
                Text(mediaManager.errorMessage ?? "")
            }
        }
        .actionFeedbackHUD()
    }
}

struct UserQueueContentView: View {
    @Environment(MediaManager.self) private var mediaManager

    var isEmbeddedDarkGlass: Bool = false
    let onAddSongs: () -> Void

    private enum QueuePanelTab: String, CaseIterable {
        case upNext
        case discover
    }

    @State private var showAddSongsInline = false
    @State private var selectedTab: QueuePanelTab = .upNext
    @State private var discoverQueue = DiscoverQueueService.shared
    @State private var downloader = WebMediaDownloader.shared
    @State private var groupService = GroupPlaylistService.shared

    private struct QueuedRow: Identifiable {
        let index: Int
        let item: MediaItem
        var id: String { item.relativePath }
    }

    private var queuedRows: [QueuedRow] {
        mediaManager.upNextItems.enumerated().map { QueuedRow(index: $0.offset, item: $0.element) }
    }

    private var manualQueuedRows: [QueuedRow] {
        guard !mediaManager.manualQueuePaths.isEmpty else { return [] }
        let manualSet = Set(mediaManager.manualQueuePaths)
        return queuedRows.filter { manualSet.contains($0.item.relativePath) }
    }

    private var activeGroupContinueData: (group: GroupPlaylist, tracks: [GroupPlaylistTrack])? {
        guard let activeGroupID = groupService.activeGroupID,
              let group = groupService.groups.first(where: { $0.id == activeGroupID }) else {
            return nil
        }
        let ordered = groupService.orderedTracks(for: group)
        guard !ordered.isEmpty else { return (group, []) }

        let upcoming: [GroupPlaylistTrack]
        if let activeTrackID = groupService.activeGroupTrackID,
           let idx = ordered.firstIndex(where: { $0.id == activeTrackID }) {
            let after = Array(ordered.dropFirst(idx + 1))
            if mediaManager.repeatMode == .all {
                upcoming = after + Array(ordered.prefix(idx))
            } else {
                upcoming = after
            }
        } else {
            upcoming = ordered
        }
        return (group, upcoming)
    }

    private var continueItems: [MediaItem] {
        if mediaManager.shouldAutoContinueWithDiscover && queuedRows.isEmpty {
            return []
        }
        return mediaManager.continuePlayingItems
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            List {
                controlsAndNowPlayingSection
                if selectedTab == .upNext {
                    userQueueSection
                    if let activeGroup = activeGroupContinueData {
                        if !activeGroup.tracks.isEmpty {
                            groupContinuePlayingSection(group: activeGroup.group, tracks: activeGroup.tracks)
                        }
                    } else {
                        let upcoming = continueItems
                        if !upcoming.isEmpty {
                            continuePlayingSection(upcoming)
                        }
                    }
                } else {
                    if !mediaManager.manualQueuePaths.isEmpty && !manualQueuedRows.isEmpty {
                        manualQueueInDiscoverSection(manualQueuedRows)
                    }
                    discoverQueueSection(scrollProxy: scrollProxy)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(isEmbeddedDarkGlass ? .hidden : .automatic)
        }
        .sheet(isPresented: $showAddSongsInline) {
            QueueSongPickerSheet()
        }
        .onAppear {
            selectedTab = discoverQueue.isPlayingFromDiscoverQueue ? .discover : .upNext
            if (selectedTab == .discover || discoverQueue.isPlayingFromDiscoverQueue),
               let current = mediaManager.currentItem {
                discoverQueue.refreshIfNeeded(for: current)
            }
        }
        .onChange(of: discoverQueue.isPlayingFromDiscoverQueue) { _, isDiscover in
            selectedTab = isDiscover ? .discover : .upNext
        }
        .onChange(of: mediaManager.currentItem?.relativePath) { _, _ in
            if (selectedTab == .discover || discoverQueue.isPlayingFromDiscoverQueue),
               let current = mediaManager.currentItem {
                discoverQueue.refreshIfNeeded(for: current)
            }
        }
    }

    private var controlsAndNowPlayingSection: some View {
        Section {
            HStack(spacing: 10) {
                Button {
                    AppHaptics.selection()
                    mediaManager.isShuffleEnabled.toggle()
                } label: {
                    Label(mediaManager.isShuffleEnabled ? "Shuffle On" : "Shuffle", systemImage: "shuffle")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(mediaManager.isShuffleEnabled ? .accentColor : .secondary.opacity(0.28))

                Button {
                    AppHaptics.selection()
                    mediaManager.cycleRepeatMode()
                } label: {
                    Label(mediaManager.repeatMode.label, systemImage: mediaManager.repeatMode.systemImage)
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(mediaManager.repeatMode != .off ? .accentColor : .secondary.opacity(0.28))

                Button {
                    if isEmbeddedDarkGlass {
                        showAddSongsInline = true
                    } else {
                        onAddSongs()
                    }
                } label: {
                    Label("Add Songs", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            if let current = mediaManager.currentItem {
                HStack(spacing: 12) {
                    MediaArtworkView(
                        item: current,
                        image: mediaManager.thumbnails[current.relativePath],
                        cornerRadius: 8,
                        iconSize: 16
                    )
                    .frame(width: 46, height: 46)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("NOW PLAYING")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Color.accentColor)
                        Text(current.displayTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isEmbeddedDarkGlass ? .white : .primary)
                            .lineLimit(1)
                        if let artist = current.artist, !artist.isEmpty {
                            Text(artist)
                                .font(.caption)
                                .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.68) : .secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer()

                    Button {
                        mediaManager.togglePlayPause()
                    } label: {
                        Image(systemName: mediaManager.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.title2)
                            .foregroundStyle(isEmbeddedDarkGlass ? .white : .accentColor)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 4)
                .listRowBackground(isEmbeddedDarkGlass ? Color.white.opacity(0.08) : Color.secondary.opacity(0.08))
            }

            unifiedQueueModeSwitcher
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
    }

    /// Single unified 1-tap switcher: tapping Personal Queue or Discover Queue both shows that list
    /// AND switches what plays next, eliminating the old confusing two-row switcher.
    private var unifiedQueueModeSwitcher: some View {
        let isDiscoverActive = discoverQueue.isPlayingFromDiscoverQueue
        let personalLabel: String = {
            if let savedID = discoverQueue.savedPlaylistIDBeforeDiscover,
               let pl = mediaManager.playlists.first(where: { $0.id == savedID }) {
                return pl.name
            }
            if let activeID = mediaManager.activePlaylistID,
               let pl = mediaManager.playlists.first(where: { $0.id == activeID }) {
                return pl.name
            }
            if let groupID = groupService.activeGroupID,
               let group = groupService.groups.first(where: { $0.id == groupID }) {
                return group.name
            }
            if let scope = mediaManager.activeOfflineScope {
                return scope.displayTitle
            }
            return "My Queue (\(queuedRows.count))"
        }()

        let manualCount = manualQueuedRows.count
        let modeSubtitle: String = {
            if isDiscoverActive {
                if manualCount > 0 {
                    return "Playing \(manualCount) queued \(manualCount == 1 ? "track" : "tracks") next, then Discover Queue"
                }
                return "Playing next from Discover Queue"
            }
            return "Playing next from \(personalLabel)"
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    AppHaptics.selection()
                    discoverQueue.switchToPersonalQueue(playNextNow: false)
                    selectedTab = .upNext
                } label: {
                    Label(personalLabel, systemImage: "music.note.list")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(!isDiscoverActive ? Color.accentColor : (isEmbeddedDarkGlass ? Color.white.opacity(0.14) : Color.secondary.opacity(0.22)))
                .foregroundStyle(!isDiscoverActive ? .white : (isEmbeddedDarkGlass ? .white.opacity(0.85) : .primary))

                Button {
                    AppHaptics.selection()
                    discoverQueue.switchToDiscoverQueue(playNextNow: false)
                    selectedTab = .discover
                    if let current = mediaManager.currentItem {
                        discoverQueue.refreshIfNeeded(for: current, force: discoverQueue.items.isEmpty)
                    }
                } label: {
                    Label("Discover (\(discoverQueue.visibleItems.count))", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(isDiscoverActive ? Color.purple : (isEmbeddedDarkGlass ? Color.white.opacity(0.14) : Color.secondary.opacity(0.22)))
                .foregroundStyle(isDiscoverActive ? .white : (isEmbeddedDarkGlass ? .white.opacity(0.85) : .primary))
            }

            HStack(spacing: 5) {
                Image(systemName: isDiscoverActive ? "sparkles" : "music.note.list")
                    .font(.caption2)
                    .foregroundStyle(isDiscoverActive ? .purple : Color.accentColor)
                Text(modeSubtitle)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.68) : .secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 2)
        }
    }

    private var userQueueSection: some View {
        Section {
            if queuedRows.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "text.badge.plus")
                        .font(.title2)
                        .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.7) : .secondary)
                    Text("Your Queue is Empty")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isEmbeddedDarkGlass ? .white : .primary)
                    Text("Queue any song from your library or playlists to listen next in order.")
                        .font(.caption)
                        .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.65) : .secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 6) {
                        Button {
                            if isEmbeddedDarkGlass {
                                showAddSongsInline = true
                            } else {
                                onAddSongs()
                            }
                        } label: {
                            Label("Browse Songs", systemImage: "plus.circle.fill")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button {
                            mediaManager.reshuffleQueueWithAllCachedMedia()
                        } label: {
                            Label("Reshuffle All", systemImage: "shuffle")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            AppHaptics.selection()
                            discoverQueue.switchToDiscoverQueue(playNextNow: false)
                            selectedTab = .discover
                            if let current = mediaManager.currentItem {
                                discoverQueue.refreshIfNeeded(for: current, force: discoverQueue.items.isEmpty)
                            }
                        } label: {
                            Label("Discover Queue", systemImage: "sparkles")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .buttonStyle(.bordered)
                        .tint(.purple)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .listRowBackground(Color.clear)
            } else {
                ForEach(queuedRows) { row in
                    HStack(spacing: 8) {
                        Button {
                            mediaManager.playQueuedItem(at: row.index)
                        } label: {
                            HStack(spacing: 12) {
                                MediaArtworkView(
                                    item: row.item,
                                    image: mediaManager.thumbnails[row.item.relativePath],
                                    cornerRadius: 8,
                                    iconSize: 15
                                )
                                .frame(width: 44, height: 44)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.item.displayTitle)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(isEmbeddedDarkGlass ? .white : .primary)
                                        .lineLimit(1)
                                    Text(row.item.artist ?? row.item.fileExtension.uppercased())
                                        .font(.caption)
                                        .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.68) : .secondary)
                                        .lineLimit(1)
                                }

                                Spacer()

                                if let dur = row.item.formattedDuration {
                                    Text(dur)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.55) : .secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        queuedRowMenu(for: row)
                    }
                    .contextMenu {
                        Button {
                            mediaManager.playQueuedItem(at: row.index)
                        } label: {
                            Label("Play Now", systemImage: "play.fill")
                        }
                        if row.index > 0 {
                            Button {
                                mediaManager.moveQueuedItemToTop(at: row.index)
                            } label: {
                                Label("Move to Top (Play Next)", systemImage: "arrow.up.to.line")
                            }
                        }
                        Button(role: .destructive) {
                            mediaManager.removeFromUpNext(at: IndexSet(integer: row.index))
                        } label: {
                            Label("Remove from Queue", systemImage: "trash")
                        }
                    }
                    .listRowBackground(Color.clear)
                }
                .onDelete { offsets in
                    mediaManager.removeFromUpNext(at: offsets)
                }
                .onMove { source, destination in
                    mediaManager.moveUpNext(from: source, to: destination)
                }
            }
        } header: {
            HStack {
                Text("Playing Next (\(queuedRows.count))")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.82) : .secondary)
                Spacer()
                if !mediaManager.items.isEmpty {
                    Button {
                        mediaManager.reshuffleQueueWithAllCachedMedia()
                    } label: {
                        Label("Shuffle All", systemImage: "shuffle")
                            .font(.caption.weight(.semibold))
                    }
                    .tint(isEmbeddedDarkGlass ? .white : .accentColor)
                }
                if !queuedRows.isEmpty {
                    Button("Clear", role: .destructive) {
                        mediaManager.clearUpNext()
                    }
                    .font(.caption.weight(.semibold))
                }
            }
        }
    }

    @ViewBuilder
    private func queuedRowMenu(for row: QueuedRow) -> some View {
        if row.item.relativePath.hasPrefix(MediaManager.queuedRemotePathPrefix) {
            let remoteTrack = mediaManager.queuedRemoteTrack(forPath: row.item.relativePath)
            SongEntryMenuButton(
                title: remoteTrack?.title ?? row.item.displayTitle,
                artist: remoteTrack?.artist ?? row.item.artist ?? "",
                durationSeconds: remoteTrack?.durationSeconds ?? row.item.durationSeconds,
                localMatch: nil,
                videoID: remoteTrack?.videoID,
                artworkURLString: remoteTrack?.artworkURLString,
                tint: rowMenuTint,
                onPlay: { mediaManager.playQueuedItem(at: row.index) },
                onPlayNext: row.index > 0 ? { mediaManager.moveQueuedItemToTop(at: row.index) } : nil,
                removeLabel: "Remove from Queue",
                onRemove: { mediaManager.removeFromUpNext(at: IndexSet(integer: row.index)) }
            )
        } else {
            LocalSongMenuButton(
                item: row.item,
                onPlay: { mediaManager.playQueuedItem(at: row.index) },
                tint: rowMenuTint,
                onMoveToTop: row.index > 0 ? { mediaManager.moveQueuedItemToTop(at: row.index) } : nil,
                onRemoveFromQueue: { mediaManager.removeFromUpNext(at: IndexSet(integer: row.index)) }
            )
        }
    }

    private func manualQueueInDiscoverSection(_ rows: [QueuedRow]) -> some View {
        Section {
            ForEach(rows) { row in
                HStack(spacing: 8) {
                    Button {
                        mediaManager.playQueuedItem(at: row.index)
                    } label: {
                        HStack(spacing: 10) {
                            MediaArtworkView(
                                item: row.item,
                                image: mediaManager.thumbnails[row.item.relativePath],
                                cornerRadius: 7,
                                iconSize: 14
                            )
                            .frame(width: 38, height: 38)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.item.displayTitle)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(isEmbeddedDarkGlass ? .white : .primary)
                                    .lineLimit(1)
                                Text(row.item.artist ?? row.item.fileExtension.uppercased())
                                    .font(.caption)
                                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.68) : .secondary)
                                    .lineLimit(1)
                            }

                            Spacer()

                            if let dur = row.item.formattedDuration {
                                Text(dur)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.55) : .secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    queuedRowMenu(for: row)
                }
                .contextMenu {
                    Button {
                        mediaManager.playQueuedItem(at: row.index)
                    } label: {
                        Label("Play Now", systemImage: "play.fill")
                    }
                    if row.index > 0 {
                        Button {
                            mediaManager.moveQueuedItemToTop(at: row.index)
                        } label: {
                            Label("Move to Top (Play Next)", systemImage: "arrow.up.to.line")
                        }
                    }
                    Button(role: .destructive) {
                        mediaManager.removeFromUpNext(at: IndexSet(integer: row.index))
                    } label: {
                        Label("Remove from Queue", systemImage: "trash")
                    }
                }
                .listRowBackground(Color.clear)
            }
            .onDelete { offsets in
                let mapped = IndexSet(offsets.compactMap { idx in
                    rows.indices.contains(idx) ? rows[idx].index : nil
                })
                if !mapped.isEmpty {
                    mediaManager.removeFromUpNext(at: mapped)
                }
            }
        } header: {
            HStack {
                Text("Playing Next (Manual) (\(rows.count))")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.85) : .secondary)
                Spacer()
                Button("Clear", role: .destructive) {
                    let indices = IndexSet(rows.map(\.index))
                    if !indices.isEmpty {
                        mediaManager.removeFromUpNext(at: indices)
                    }
                }
                .font(.caption.weight(.semibold))
            }
        }
    }

    private func groupContinuePlayingSection(group: GroupPlaylist, tracks: [GroupPlaylistTrack]) -> some View {
        Section {
            ForEach(tracks.prefix(80)) { track in
                let localMatch = groupService.matchingLocalItem(for: track)
                let fallbackArtURL = track.artworkURLString.flatMap(URL.init(string:))
                    ?? track.youtubeVideoID.flatMap { URL(string: "https://i.ytimg.com/vi/\($0)/hqdefault.jpg") }

                HStack(spacing: 12) {
                    Button {
                        AppHaptics.selection()
                        Task {
                            _ = await groupService.playTrack(track, in: group.id, downloader: downloader)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            if let localMatch {
                                MediaArtworkView(
                                    item: localMatch,
                                    image: mediaManager.thumbnails[localMatch.relativePath],
                                    cornerRadius: 8,
                                    iconSize: 15
                                )
                                .frame(width: 42, height: 42)
                            } else if let artURL = fallbackArtURL {
                                AsyncImage(url: artURL) { phase in
                                    switch phase {
                                    case .success(let image):
                                        image
                                            .resizable()
                                            .aspectRatio(contentMode: .fill)
                                    default:
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .fill(Color.secondary.opacity(0.22))
                                            Image(systemName: "music.note")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .frame(width: 42, height: 42)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            } else {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.secondary.opacity(0.22))
                                    Image(systemName: "music.note")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(width: 42, height: 42)
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text(track.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.92) : .primary)
                                    .lineLimit(1)
                                Text(track.artist.isEmpty ? "Added by \(track.addedBy)" : track.artist)
                                    .font(.caption)
                                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.6) : .secondary)
                                    .lineLimit(1)
                            }
                            Spacer()

                            if let dur = track.formattedDuration {
                                Text(dur)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.55) : .secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    SongEntryMenuButton(
                        title: track.title,
                        artist: track.artist,
                        durationSeconds: track.durationSeconds,
                        localMatch: localMatch,
                        videoID: track.youtubeVideoID,
                        artworkURLString: track.artworkURLString,
                        excludeGroupID: group.id,
                        tint: rowMenuTint,
                        onPlay: {
                            Task {
                                _ = await groupService.playTrack(track, in: group.id, downloader: downloader)
                            }
                        },
                        onPlayNext: {
                            if let localMatch {
                                mediaManager.addToNextPlay(localMatch)
                            } else {
                                mediaManager.addRemoteToQueue(
                                    title: track.title,
                                    artist: track.artist,
                                    videoID: track.youtubeVideoID,
                                    artworkURLString: track.artworkURLString,
                                    durationSeconds: track.durationSeconds,
                                    isVideo: false,
                                    playNext: true
                                )
                            }
                        },
                        onAddToQueue: {
                            if let localMatch {
                                mediaManager.addToQueue(localMatch)
                            } else {
                                mediaManager.addRemoteToQueue(
                                    title: track.title,
                                    artist: track.artist,
                                    videoID: track.youtubeVideoID,
                                    artworkURLString: track.artworkURLString,
                                    durationSeconds: track.durationSeconds,
                                    isVideo: false,
                                    playNext: false
                                )
                            }
                        }
                    )
                }
                .listRowBackground(Color.clear)
            }
        } header: {
            Text("Continue Playing • \(group.name)")
                .font(.caption.weight(.bold))
                .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.75) : .secondary)
        }
    }

    private var rowMenuTint: Color {
        isEmbeddedDarkGlass ? .white.opacity(0.7) : .secondary
    }

    private func playContinueItem(_ item: MediaItem) {
        mediaManager.play(
            item,
            inPlaylist: mediaManager.activePlaylistID,
            offlineScope: mediaManager.activePlaylistID == nil ? mediaManager.activeOfflineScope : nil
        )
    }

    private func continuePlayingSection(_ upcoming: [MediaItem]) -> some View {
        Section {
            ForEach(upcoming.prefix(80)) { item in
                HStack(spacing: 12) {
                    Button {
                        playContinueItem(item)
                    } label: {
                        HStack(spacing: 12) {
                            MediaArtworkView(
                                item: item,
                                image: mediaManager.thumbnails[item.relativePath],
                                cornerRadius: 8,
                                iconSize: 15
                            )
                            .frame(width: 42, height: 42)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.displayTitle)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.92) : .primary)
                                    .lineLimit(1)
                                Text(item.artist ?? item.fileExtension.uppercased())
                                    .font(.caption)
                                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.6) : .secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    LocalSongMenuButton(item: item, onPlay: { playContinueItem(item) }, tint: rowMenuTint)
                }
                .listRowBackground(Color.clear)
            }
        } header: {
            Text("Continue Playing • \(mediaManager.upcomingContextTitle)")
                .font(.caption.weight(.bold))
                .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.75) : .secondary)
        }
    }

    private func triggerDiscoverMore(scrollProxy: ScrollViewProxy) {
        AppHaptics.selection()
        Task {
            await discoverQueue.discoverMore()
            try? await Task.sleep(nanoseconds: 60_000_000)
            if let firstID = discoverQueue.visibleItems.first?.id {
                withAnimation(.easeOut(duration: 0.28)) {
                    scrollProxy.scrollTo(firstID, anchor: .top)
                }
            }
        }
    }

    private func discoverQueueSection(scrollProxy: ScrollViewProxy) -> some View {
        let visibleItems = discoverQueue.visibleItems
        // One pass over the library for the rows that are downloaded songs, instead of one search per row.
        let localPaths = Set(visibleItems.compactMap(\.localRelativePath))
        var localByPath: [String: MediaItem] = [:]
        if !localPaths.isEmpty {
            for libraryItem in mediaManager.items where localPaths.contains(libraryItem.relativePath) {
                if localByPath[libraryItem.relativePath] == nil { localByPath[libraryItem.relativePath] = libraryItem }
            }
        }
        let localLookup = localByPath
        return Section {
            if let status = discoverQueue.statusMessage {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.85) : .secondary)
                }
                .listRowBackground(Color.clear)
            }

            if visibleItems.isEmpty && discoverQueue.isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Finding related songs & videos...")
                        .font(.caption)
                        .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.7) : .secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .listRowBackground(Color.clear)
            } else if visibleItems.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .font(.title2)
                        .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.7) : .secondary)
                    Text("No More Unplayed Tracks")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isEmbeddedDarkGlass ? .white : .primary)
                    Text("Tap Discover More to load a fresh wave of related songs & videos excluding what you just played.")
                        .font(.caption)
                        .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.65) : .secondary)
                        .multilineTextAlignment(.center)
                    Button {
                        triggerDiscoverMore(scrollProxy: scrollProxy)
                    } label: {
                        Label("Discover More", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.purple)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .listRowBackground(Color.clear)
            } else {
                ForEach(visibleItems) { item in
                    discoverQueueRow(item, localMatch: item.localRelativePath.flatMap { localLookup[$0] })
                        .id(item.id)
                }

                HStack {
                    Spacer()
                    Button {
                        triggerDiscoverMore(scrollProxy: scrollProxy)
                    } label: {
                        if discoverQueue.isLoading {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("Loading More...")
                                    .font(.caption.weight(.semibold))
                            }
                        } else {
                            Label("Discover More", systemImage: "sparkles")
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.purple)
                    .controlSize(.small)
                    .disabled(discoverQueue.isLoading)
                    Spacer()
                }
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }
        } header: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(
                        discoverQueue.seedTitle.isEmpty
                        ? "Discover Queue"
                        : "Discover Queue • Related to \(discoverQueue.seedTitle)"
                    )
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.85) : .secondary)
                    .lineLimit(1)

                    Spacer()

                    Menu {
                        Text("\(discoverQueue.playedEntries.count) Played Tracks Tracked")
                        if !discoverQueue.playedEntries.isEmpty {
                            Divider()
                            ForEach(discoverQueue.playedEntries.prefix(8)) { entry in
                                Text("\(entry.title) — \(entry.artist.isEmpty ? "Unknown" : entry.artist)")
                            }
                            Divider()
                            Button(role: .destructive) {
                                AppHaptics.selection()
                                discoverQueue.clearPlayedHistory()
                            } label: {
                                Label("Reset Played History", systemImage: "trash")
                            }
                        }
                    } label: {
                        Label("Played (\(discoverQueue.playedEntries.count))", systemImage: "clock.arrow.circlepath")
                            .font(.caption2.weight(.semibold))
                    }
                    .tint(isEmbeddedDarkGlass ? .white.opacity(0.8) : .secondary)

                    Button {
                        AppHaptics.selection()
                        discoverQueue.setDiscoverAutoPlayEnabled(!discoverQueue.isAutoPlayEnabled)
                    } label: {
                        Label(
                            discoverQueue.isAutoPlayEnabled ? "Auto-Play On" : "Auto-Play Off",
                            systemImage: discoverQueue.isAutoPlayEnabled ? "infinity.circle.fill" : "infinity.circle"
                        )
                        .font(.caption2.weight(.semibold))
                    }
                    .tint(discoverQueue.isAutoPlayEnabled ? .purple : .secondary)

                    Button {
                        triggerDiscoverMore(scrollProxy: scrollProxy)
                    } label: {
                        Label("Discover More", systemImage: "arrow.clockwise")
                            .font(.caption2.weight(.semibold))
                    }
                    .tint(.purple)
                    .disabled(discoverQueue.isLoading)
                }
            }
        }
    }

    private func discoverQueueRow(_ item: DiscoverQueueItem, localMatch: MediaItem?) -> some View {
        HStack(spacing: 12) {
            Button {
                AppHaptics.selection()
                Task {
                    await discoverQueue.playItem(item, userTapped: true)
                }
            } label: {
                HStack(spacing: 12) {
                    if let localMatch {
                        MediaArtworkView(
                            item: localMatch,
                            image: mediaManager.thumbnails[localMatch.relativePath],
                            cornerRadius: 8,
                            iconSize: 15
                        )
                        .frame(width: 44, height: 44)
                    } else if let artURL = item.artworkURL {
                        AsyncImage(url: artURL) { phase in
                            switch phase {
                            case .success(let image):
                                image
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                            default:
                                ZStack {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.secondary.opacity(0.22))
                                    Image(systemName: item.kind == .video ? "film" : "music.note")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    } else {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.secondary.opacity(0.22))
                            Image(systemName: item.kind == .video ? "film" : "music.note")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: 44, height: 44)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(isEmbeddedDarkGlass ? .white : .primary)
                            .lineLimit(1)

                        HStack(spacing: 5) {
                            Text(item.kind.rawValue)
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    (item.kind == .video ? Color.blue : Color.purple).opacity(0.22),
                                    in: Capsule()
                                )
                                .foregroundStyle(item.kind == .video ? Color.cyan : Color.purple)

                            if localMatch != nil {
                                Text("Offline")
                                    .font(.system(size: 9, weight: .bold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.green.opacity(0.2), in: Capsule())
                                    .foregroundStyle(.green)
                            }

                            Text(item.artist)
                                .font(.caption)
                                .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.68) : .secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer()

                    if let dur = item.durationText {
                        Text(dur)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.55) : .secondary)
                    }
                }
                // The whole row plays the song, including the empty space between the title and the time.
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            SongEntryMenuButton(
                title: item.title,
                artist: item.artist,
                durationSeconds: item.durationSeconds,
                localMatch: localMatch,
                videoID: item.videoID,
                artworkURLString: item.artworkURL?.absoluteString,
                tint: rowMenuTint,
                onPlay: { Task { await discoverQueue.playItem(item, userTapped: true) } },
                onPlayNext: { discoverQueue.enqueueNext(item, downloader: downloader) },
                onAddToQueue: { discoverQueue.addToPersonalQueue(item, downloader: downloader) },
                onSaveOffline: item.videoID == nil ? nil : {
                    discoverQueue.cacheOffline(item, downloader: downloader)
                }
            )
        }
        .listRowBackground(Color.clear)
    }
}

/// Fast song & playlist picker so users can build their own Up Next queue in seconds.
struct QueueSongPickerSheet: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""
    @State private var feedbackMessage: String?

    private var filteredSongs: [MediaItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = mediaManager.items
        guard !q.isEmpty else { return Array(base.prefix(500)) }
        return base.filter {
            $0.displayTitle.lowercased().contains(q)
                || ($0.artist?.lowercased().contains(q) ?? false)
                || $0.fileName.lowercased().contains(q)
        }
    }

    private var isUnsearchedListTruncated: Bool {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && mediaManager.items.count > 500
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let feedbackMessage {
                    HStack {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(feedbackMessage)
                            .font(.caption.weight(.semibold))
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.green.opacity(0.12))
                }

                List {
                    if searchText.isEmpty && !mediaManager.playlists.isEmpty {
                        Section("Queue Entire Playlist") {
                            ForEach(mediaManager.playlists) { playlist in
                                let plItems = mediaManager.items(in: playlist)
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(playlist.name)
                                            .font(.subheadline.weight(.semibold))
                                        Text("\(plItems.count) \(plItems.count == 1 ? "song" : "songs")")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("Play Next") {
                                        mediaManager.addMultipleToQueue(plItems, playNext: true)
                                        feedbackMessage = "Queued \"\(playlist.name)\" to Play Next"
                                    }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(plItems.isEmpty)

                                    Button("Queue") {
                                        mediaManager.addMultipleToQueue(plItems, playNext: false)
                                        feedbackMessage = "Added \"\(playlist.name)\" to Queue"
                                    }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .disabled(plItems.isEmpty)
                                }
                            }
                        }
                    }

                    Section("Songs (\(filteredSongs.count))") {
                        ForEach(filteredSongs) { item in
                            HStack(spacing: 10) {
                                MediaArtworkView(
                                    item: item,
                                    image: mediaManager.thumbnails[item.relativePath],
                                    cornerRadius: 8,
                                    iconSize: 15
                                )
                                .frame(width: 42, height: 42)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.displayTitle)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    Text(item.artist ?? item.fileExtension.uppercased())
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                Spacer()

                                Button {
                                    mediaManager.addToNextPlay(item)
                                    feedbackMessage = "Play Next: \(item.displayTitle)"
                                } label: {
                                    Image(systemName: "text.line.first.and.arrowtriangle.forward")
                                        .font(.subheadline)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .accessibilityLabel("Play Next")

                                Button {
                                    mediaManager.addToQueue(item)
                                    feedbackMessage = "Queued: \(item.displayTitle)"
                                } label: {
                                    Image(systemName: "plus")
                                        .font(.subheadline.weight(.bold))
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .accessibilityLabel("Add to Queue")
                            }
                        }
                        if isUnsearchedListTruncated {
                            Text("Showing the 500 newest songs. Search above to filter all \(mediaManager.items.count) items.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listStyle(.plain)
            }
            .navigationTitle("Add Songs to Queue")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Search songs, artists, or filenames")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text("\(mediaManager.upNextItems.count) queued")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }
}

/// 35-song Recently Played History drawer covering both offline library songs and streamed Discover / Genre Radio tracks.
struct ListeningHistorySheetView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(TrendingArtistsService.self) private var trendingService
    @Environment(WebMediaDownloader.self) private var downloader
    @Environment(\.dismiss) private var dismiss

    @State private var busyEntryID: UUID?
    @State private var navigateToArtistName: String?

    private func goToArtist(_ entry: ListeningHistoryEntry) -> (() -> Void)? {
        guard let name = SongMenuArtist.pageName(for: entry.artist) else { return nil }
        return { navigateToArtistName = name }
    }

    private func localMatch(for entry: ListeningHistoryEntry) -> MediaItem? {
        if let rel = entry.relativePath,
           let direct = mediaManager.items.first(where: { $0.relativePath == rel }),
           mediaManager.isPlayableCachedMediaItem(direct) {
            return direct
        }
        return mediaManager.findVerifiedLocalMatch(
            title: entry.title,
            artist: entry.artist.isEmpty ? nil : entry.artist,
            expectedDuration: TrendingArtistsService.trustworthyExpectedTrackDuration(entry.durationSeconds),
            videoID: entry.sourceVideoID
        )
    }

    var body: some View {
        NavigationStack {
            Group {
                if mediaManager.listeningHistory.isEmpty {
                    ContentUnavailableView(
                        "No Listening History Yet",
                        systemImage: "clock.arrow.circlepath",
                        description: Text("Songs you play — including Discover Queue and Genre Radio tracks — will show up here.")
                    )
                } else {
                    List {
                        ForEach(mediaManager.listeningHistory) { entry in
                            let local = localMatch(for: entry)
                            HStack(spacing: 12) {
                                Button {
                                    if let local {
                                        _ = mediaManager.play(local)
                                        dismiss()
                                    } else {
                                        busyEntryID = entry.id
                                        let artURL = entry.artworkURLString.flatMap(URL.init(string:))
                                        mediaManager.preparePendingRemoteTrack(
                                            title: entry.title,
                                            artist: entry.artist.isEmpty ? nil : entry.artist,
                                            artworkURL: artURL,
                                            durationSeconds: entry.durationSeconds
                                        )
                                        Task {
                                            _ = await trendingService.playArtistTrackAdFree(
                                                title: entry.title,
                                                artist: entry.artist,
                                                artworkURL: artURL,
                                                expectedDurationSeconds: entry.durationSeconds
                                            )
                                            busyEntryID = nil
                                        }
                                        dismiss()
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        if let local {
                                            MediaArtworkView(
                                                item: local,
                                                image: mediaManager.thumbnails[local.relativePath],
                                                cornerRadius: 8,
                                                iconSize: 14
                                            )
                                            .frame(width: 44, height: 44)
                                        } else {
                                            AsyncImage(url: entry.artworkURLString.flatMap(URL.init(string:))) { img in
                                                img.resizable().scaledToFill()
                                            } placeholder: {
                                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                    .fill(Color.secondary.opacity(0.2))
                                                    .overlay {
                                                        Image(systemName: "music.note")
                                                            .foregroundStyle(.secondary)
                                                    }
                                            }
                                            .frame(width: 44, height: 44)
                                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        }

                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 5) {
                                                Text(entry.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                if local != nil {
                                                    Image(systemName: "checkmark.circle.fill")
                                                        .font(.caption2)
                                                        .foregroundStyle(.green)
                                                }
                                            }
                                            HStack(spacing: 4) {
                                                if !entry.artist.isEmpty {
                                                    Text(entry.artist)
                                                        .lineLimit(1)
                                                    Text("•")
                                                }
                                                Text(entry.playedAt, style: .relative)
                                                Text("ago")
                                            }
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 4)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                CatalogSongMenuButton(
                                    title: entry.title,
                                    artist: entry.artist,
                                    artworkURL: entry.artworkURLString.flatMap(URL.init(string:)),
                                    durationSeconds: entry.durationSeconds,
                                    localMatch: local,
                                    isBusy: busyEntryID == entry.id,
                                    onStartRadio: {
                                        busyEntryID = entry.id
                                        Task {
                                            _ = await trendingService.startRadioFromCatalogTrack(
                                                title: entry.title,
                                                artist: entry.artist,
                                                artworkURL: entry.artworkURLString.flatMap(URL.init(string:)),
                                                durationSeconds: entry.durationSeconds
                                            )
                                            busyEntryID = nil
                                        }
                                        dismiss()
                                    },
                                    onGoToArtist: goToArtist(entry),
                                    onSaveOffline: {
                                        busyEntryID = entry.id
                                        mediaManager.statusMessage = "Saving Offline: \(entry.title)"
                                        Task {
                                            _ = await trendingService.downloadArtistTrackOffline(
                                                title: entry.title,
                                                artist: entry.artist,
                                                downloader: downloader
                                            )
                                            busyEntryID = nil
                                        }
                                    }
                                )
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Recently Played")
            .navigationDestination(item: $navigateToArtistName) { name in
                ArtistProfileView(artistName: name)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !mediaManager.listeningHistory.isEmpty {
                        Button("Clear", role: .destructive) {
                            mediaManager.clearListeningHistory()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .actionFeedbackHUD()
    }
}
