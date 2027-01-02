import PhotosUI
import SwiftUI

enum PlaylistSortOrder: String, CaseIterable, Identifiable {
    case date = "Sort by Date"
    case name = "Sort by Name"
    case count = "Sort by Songs"

    var id: String { rawValue }
}

private enum SmartPlaylistKind: String, Identifiable {
    case lastPlayed = "Last Played"
    case liked = "Liked Songs"
    case offline = "All Songs"
    case offlineVideos = "Offline Videos"
    case allOffline = "All Offline Media"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .liked: return "heart.fill"
        case .offline: return "music.note"
        case .lastPlayed: return "clock.fill"
        case .offlineVideos: return "film.fill"
        case .allOffline: return "arrow.down.circle.fill"
        }
    }

    var tintColor: Color {
        switch self {
        case .liked: return .pink
        case .offline: return .accentColor
        case .lastPlayed: return .blue
        case .offlineVideos: return .purple
        case .allOffline: return .green
        }
    }

    var offlineScope: MediaManager.OfflinePlaybackScope {
        switch self {
        case .liked: return .likedSongs
        case .offline: return .offlineSongs
        case .lastPlayed: return .lastPlayed
        case .offlineVideos: return .offlineVideos
        case .allOffline: return .allOfflineMedia
        }
    }
}

private enum PlaylistsActiveSheet: Identifiable {
    case editSearchItem(MediaItem)
    case importURL
    case importIssues(UUID)
    case createGroup
    case joinGroup
    case createParty
    case joinParty
    case timeMachine(UUID?)

    var id: String {
        switch self {
        case .editSearchItem(let item): return "edit-\(item.relativePath)"
        case .importURL: return "import-url"
        case .importIssues(let jobID): return "import-issues-\(jobID.uuidString)"
        case .createGroup: return "create-group"
        case .joinGroup: return "join-group"
        case .createParty: return "create-party"
        case .joinParty: return "join-party"
        case .timeMachine(let pid): return "time-machine-\(pid?.uuidString ?? "all")"
        }
    }
}

struct PlaylistsView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(AppSettings.self) private var settings
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(PartyQueueService.self) private var partyService
    @Environment(PlaylistTimeMachineService.self) private var timeMachine
    @Binding var showPlayerSheet: Bool
    @Binding var quickLookTarget: QuickLookTarget?

    @State private var searchText = ""
    @State private var sortOrder: PlaylistSortOrder = .date
    @State private var activeSheet: PlaylistsActiveSheet?
    @State private var showCreateAlert = false
    @State private var selectedGroupID: UUID?
    @State private var selectedPartyID: UUID?
    @State private var newPlaylistName = ""
    @State private var createdPlaylistID: UUID?
    @State private var playlistToRename: Playlist?
    @State private var renameText = ""
    @State private var searchItemToRename: MediaItem?
    @State private var searchRenameText = ""

    @State private var coverTargetPlaylist: Playlist?
    @State private var showCoverPicker = false
    @State private var selectedCoverPhoto: PhotosPickerItem?
    @State private var cachedData = PlaylistsCachedData()

    private struct PlaylistsCacheKey: Equatable {
        let libraryRevision: Int
        let sortOrder: PlaylistSortOrder
        let trimmedSearch: String
        let recentCount: Int
        let recentHeadPath: String?
        let likedStreamsCount: Int
        let playlistCount: Int
    }

    private struct PlaylistsCachedData {
        var sortedPlaylists: [Playlist] = []
        var trackCountByPlaylistID: [UUID: Int] = [:]
        var matchingTracks: [MediaItem] = []
        var personalMixes: [PersonalMix] = []
        var lastPlayedCount: Int = 0
        var likedCount: Int = 0
        var audioCount: Int = 0
        var videoCount: Int = 0
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var cacheKey: PlaylistsCacheKey {
        PlaylistsCacheKey(
            libraryRevision: mediaManager.libraryRevision,
            sortOrder: sortOrder,
            trimmedSearch: trimmedSearch,
            recentCount: mediaManager.recentPaths.count,
            recentHeadPath: mediaManager.recentPaths.first,
            likedStreamsCount: mediaManager.likedStreams.count,
            playlistCount: mediaManager.playlists.count
        )
    }

    private func rebuildCachedData() {
        let q = trimmedSearch
        var counts: [UUID: Int] = [:]
        counts.reserveCapacity(mediaManager.playlists.count)
        for pl in mediaManager.playlists {
            counts[pl.id] = mediaManager.items(in: pl).count
        }

        let base = mediaManager.playlists.filter {
            q.isEmpty || $0.name.localizedCaseInsensitiveContains(q)
        }
        let sorted: [Playlist]
        switch sortOrder {
        case .date:
            sorted = base.sorted { $0.dateCreated > $1.dateCreated }
        case .name:
            sorted = base.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .count:
            sorted = base.sorted { (counts[$0.id] ?? 0) > (counts[$1.id] ?? 0) }
        }

        let matched: [MediaItem]
        if q.isEmpty {
            matched = []
        } else {
            matched = mediaManager.items.filter {
                $0.displayTitle.localizedCaseInsensitiveContains(q) ||
                    ($0.artist?.localizedCaseInsensitiveContains(q) ?? false)
            }
        }

        let audio = mediaManager.audioItems
        let videos = mediaManager.videoItems
        let recent = mediaManager.recentItems
        let favorites = mediaManager.favoriteItems
        let unsaved = mediaManager.unsavedLikes

        cachedData = PlaylistsCachedData(
            sortedPlaylists: sorted,
            trackCountByPlaylistID: counts,
            matchingTracks: matched,
            personalMixes: computePersonalMixes(audioItems: audio, recentItems: recent, favoriteItems: favorites),
            lastPlayedCount: recent.count,
            likedCount: favorites.count + unsaved.count,
            audioCount: audio.count,
            videoCount: videos.count
        )
    }

    var body: some View {
        NavigationStack {
            List {
                if trimmedSearch.isEmpty {
                    PlaylistsBackgroundImportsSection { jobID in
                        activeSheet = .importIssues(jobID)
                    }
                }

                if trimmedSearch.isEmpty && settings.quickAccessLastPlaylist, let last = mediaManager.lastPlaylist {
                    Section("Quick Access") {
                        let count = cachedData.trackCountByPlaylistID[last.id] ?? mediaManager.items(in: last).count
                        HStack(spacing: 12) {
                            playlistArtwork(for: last, size: 46)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Last Playlist: \(last.name)")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                Text("\(count) \(count == 1 ? "track" : "tracks")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            Button {
                                UIApplication.shared.dismissKeyboard()
                                mediaManager.isShuffleEnabled = false
                                mediaManager.playPlaylist(last)
                                if mediaManager.currentItem?.isVideo == true {
                                    showPlayerSheet = true
                                }
                            } label: {
                                Label("Play", systemImage: "play.fill")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(count == 0)
                        }
                        .padding(.vertical, 2)
                    }
                }

                if trimmedSearch.isEmpty {
                    Section("Library Collections") {
                        smartPlaylistRow(.lastPlayed, count: cachedData.lastPlayedCount)
                        smartPlaylistRow(.liked, count: cachedData.likedCount)
                        smartPlaylistRow(.offline, count: cachedData.audioCount)
                        if cachedData.videoCount > 0 {
                            smartPlaylistRow(.offlineVideos, count: cachedData.videoCount)
                        }
                    }
                }

                Section("My Playlists") {
                    if trimmedSearch.isEmpty {
                        Button {
                            newPlaylistName = ""
                            showCreateAlert = true
                        } label: {
                            HStack(spacing: 14) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color.accentColor.opacity(0.14))
                                        .frame(width: 50, height: 50)
                                    Image(systemName: "plus")
                                        .font(.title3.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                                Text("New Playlist")
                                    .font(.body.weight(.semibold))
                            }
                        }

                        Button {
                            activeSheet = .importURL
                        } label: {
                            HStack(spacing: 14) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color.purple.opacity(0.15))
                                        .frame(width: 50, height: 50)
                                    Image(systemName: "link.badge.plus")
                                        .font(.title3.weight(.semibold))
                                        .foregroundStyle(.purple)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Import Playlist URL")
                                        .font(.body.weight(.semibold))
                                    Text("Spotify, Apple Music, YouTube & YT Music")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    if cachedData.sortedPlaylists.isEmpty && !trimmedSearch.isEmpty {
                        Text("No playlists matching \"\(searchText)\"")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(cachedData.sortedPlaylists) { playlist in
                            customPlaylistRow(playlist)
                        }
                        .onDelete { offsets in
                            let current = cachedData.sortedPlaylists
                            let victims = offsets.compactMap { current.indices.contains($0) ? current[$0] : nil }
                            for playlist in victims {
                                mediaManager.deletePlaylist(playlist)
                            }
                        }
                    }
                }

                if trimmedSearch.isEmpty {
                    Section("Group Playlists (Live)") {
                        HStack(spacing: 10) {
                            Button {
                                activeSheet = .createGroup
                            } label: {
                                Label("New Group", systemImage: "person.2.wave.2.fill")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)

                            Button {
                                activeSheet = .joinGroup
                            } label: {
                                Label("Join Code / Link", systemImage: "link.badge.plus")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.vertical, 2)

                        if groupService.groups.isEmpty {
                            Text("Create a Group Playlist or enter a friend's code/link to add & listen to songs live together.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(groupService.groups) { group in
                                let newCount = groupService.unseenCount(for: group)
                                NavigationLink {
                                    GroupPlaylistDetailView(groupID: group.id, showPlayerSheet: $showPlayerSheet)
                                } label: {
                                    HStack(spacing: 12) {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .fill(Color.green.opacity(0.16))
                                                .frame(width: 48, height: 48)
                                            Image(systemName: "person.2.wave.2.fill")
                                                .font(.title3.weight(.semibold))
                                                .foregroundStyle(.green)
                                        }

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(group.name)
                                                .font(.body.weight(.semibold))
                                                .lineLimit(1)
                                            HStack(spacing: 6) {
                                                Text("\(group.tracks.count) \(group.tracks.count == 1 ? "song" : "songs")")
                                                Text("•")
                                                Text(group.formattedCode)
                                                    .font(.caption2.monospaced().weight(.bold))
                                            }
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        }

                                        if newCount > 0 {
                                            Spacer(minLength: 4)
                                            Text("\(newCount) new")
                                                .font(.caption2.weight(.bold))
                                                .foregroundStyle(JamStyle.onGreen)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 3)
                                                .background(Color.green, in: Capsule())
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }

                    Section("Jam") {
                        HStack(spacing: 10) {
                            Button {
                                activeSheet = .createParty
                            } label: {
                                Label("Start a Jam", systemImage: "dot.radiowaves.left.and.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(JamStyle.onGreen)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)

                            Button {
                                activeSheet = .joinParty
                            } label: {
                                Label("Join a Jam", systemImage: "person.badge.plus")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.vertical, 2)

                        if !partyService.parties.contains(where: { $0.isEnded != true }) {
                            Text("Listen and queue songs together with friends in real time. Share a QR code, link, or join nearby over Wi-Fi.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(partyService.parties.filter { $0.isEnded != true }) { party in
                                NavigationLink {
                                    PartyQueueDetailView(partyID: party.id, showPlayerSheet: $showPlayerSheet)
                                } label: {
                                    HStack(spacing: 12) {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .fill(Color.orange.opacity(0.16))
                                                .frame(width: 48, height: 48)
                                            Image(systemName: "radio.fill")
                                                .font(.title3.weight(.semibold))
                                                .foregroundStyle(.orange)
                                        }

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(party.name)
                                                .font(.body.weight(.semibold))
                                                .lineLimit(1)
                                            HStack(spacing: 6) {
                                                Text("\(party.upNext.count) in queue")
                                                Text("•")
                                                Text(party.formattedCode)
                                                    .font(.caption2.monospaced().weight(.bold))
                                            }
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }

                    if !cachedData.personalMixes.isEmpty {
                        Section("Made For You") {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach(cachedData.personalMixes) { mix in
                                        personalMixCard(mix)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                            .listRowBackground(Color.clear)
                        }
                    }
                }

                if !cachedData.matchingTracks.isEmpty {
                    Section("Songs in Library") {
                        ForEach(cachedData.matchingTracks) { item in
                            MediaRowView(
                                item: item,
                                onPlay: {
                                    UIApplication.shared.dismissKeyboard()
                                    mediaManager.playFromRow(item, showPlayerSheet: $showPlayerSheet) {
                                        mediaManager.play(item, offlineScope: .allOfflineMedia)
                                    }
                                },
                                onQuickLook: {
                                    quickLookTarget = QuickLookTarget(title: item.displayTitle, fileURL: item.fileURL)
                                },
                                onRename: {
                                    searchRenameText = item.name
                                    searchItemToRename = item
                                },
                                onEditInfo: {
                                    activeSheet = .editSearchItem(item)
                                }
                            )
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Playlists")
            .searchable(text: $searchText, prompt: "Search on Library")
            .onAppear {
                rebuildCachedData()
            }
            .onChange(of: cacheKey) { _, _ in
                rebuildCachedData()
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Sort", selection: $sortOrder) {
                            ForEach(PlaylistSortOrder.allCases) { order in
                                Text(order.rawValue).tag(order)
                            }
                        }
                    } label: {
                        Label("Sort", systemImage: "arrow.up.arrow.down.circle")
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        activeSheet = .timeMachine(nil)
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }

                    Menu {
                        Button {
                            newPlaylistName = ""
                            showCreateAlert = true
                        } label: {
                            Label("New Playlist", systemImage: "plus.rectangle.on.folder")
                        }

                        Button {
                            activeSheet = .importURL
                        } label: {
                            Label("Import Playlist URL (Spotify / Apple / YT)", systemImage: "link.badge.plus")
                        }

                        Button {
                            activeSheet = .timeMachine(nil)
                        } label: {
                            Label("Playlist Time-Machine / Snapshots", systemImage: "clock.arrow.circlepath")
                        }

                        Divider()

                        Button {
                            activeSheet = .createGroup
                        } label: {
                            Label("New Group Playlist (Live)", systemImage: "person.2.wave.2.fill")
                        }

                        Button {
                            activeSheet = .joinGroup
                        } label: {
                            Label("Join Group with Code / Link", systemImage: "person.badge.plus")
                        }

                        Divider()

                        Button {
                            activeSheet = .createParty
                        } label: {
                            Label("Start Party Queue / Blend (FIFO)", systemImage: "radio.fill")
                        }

                        Button {
                            activeSheet = .joinParty
                        } label: {
                            Label("Join Party with Code / Link", systemImage: "link.badge.plus")
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                    }
                }
            }
            .miniPlayerInset(showPlayerSheet: $showPlayerSheet)
            .songMenuHost(showPlayerSheet: $showPlayerSheet)
            .modifier(
                PlaylistsRoutingModifier(
                    showPlayerSheet: $showPlayerSheet,
                    quickLookTarget: $quickLookTarget,
                    createdPlaylistID: $createdPlaylistID,
                    selectedGroupID: $selectedGroupID,
                    selectedPartyID: $selectedPartyID,
                    activeSheet: $activeSheet,
                    showCoverPicker: $showCoverPicker,
                    coverTargetPlaylist: $coverTargetPlaylist,
                    selectedCoverPhoto: $selectedCoverPhoto
                )
            )
            .modifier(
                PlaylistsSheetsAndAlertsModifier(
                    showPlayerSheet: $showPlayerSheet,
                    activeSheet: $activeSheet,
                    createdPlaylistID: $createdPlaylistID,
                    selectedGroupID: $selectedGroupID,
                    selectedPartyID: $selectedPartyID,
                    showCreateAlert: $showCreateAlert,
                    newPlaylistName: $newPlaylistName,
                    playlistToRename: $playlistToRename,
                    renameText: $renameText,
                    searchItemToRename: $searchItemToRename,
                    searchRenameText: $searchRenameText
                )
            )
        }
    }

    private struct PersonalMix: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let systemImage: String
        let colors: [Color]
        let tracks: [MediaItem]
    }

    private func computePersonalMixes(
        audioItems: [MediaItem],
        recentItems: [MediaItem],
        favoriteItems: [MediaItem]
    ) -> [PersonalMix] {
        var mixes: [PersonalMix] = []
        let audioPool = audioItems.isEmpty ? mediaManager.items : audioItems
        guard !audioPool.isEmpty else { return [] }

        // 1. On Repeat: most recently replayed / liked audio tracks
        var onRepeat: [MediaItem] = []
        var seenRepeat = Set<String>()
        for item in recentItems where !item.isVideo {
            if seenRepeat.insert(item.relativePath).inserted {
                onRepeat.append(item)
            }
            if onRepeat.count >= 25 { break }
        }
        if onRepeat.count >= 3 {
            mixes.append(PersonalMix(
                id: "on-repeat",
                title: "On Repeat",
                subtitle: "\(onRepeat.count) tracks you're loving",
                systemImage: "flame.fill",
                colors: [.orange, .red],
                tracks: onRepeat
            ))
        }

        // 2. Forgotten Favorites: liked or older library tracks not in the last 12 played
        let veryRecentSet = Set(recentItems.prefix(12).map(\.relativePath))
        var forgotten = favoriteItems.filter { !veryRecentSet.contains($0.relativePath) }
        if forgotten.count < 5 {
            let forgottenPaths = Set(forgotten.map(\.relativePath))
            let extra = audioPool.filter { !veryRecentSet.contains($0.relativePath) && !forgottenPaths.contains($0.relativePath) }
            forgotten.append(contentsOf: extra.prefix(max(0, 20 - forgotten.count)))
        }
        if forgotten.count >= 3 {
            mixes.append(PersonalMix(
                id: "forgotten-favorites",
                title: "Forgotten Gems",
                subtitle: "\(min(forgotten.count, 25)) tracks to revisit",
                systemImage: "sparkles",
                colors: [.indigo, .purple],
                tracks: Array(forgotten.prefix(25))
            ))
        }

        // 3. Top Artist Mix: artist with the most tracks in your offline library
        var byArtist: [String: (display: String, items: [MediaItem])] = [:]
        for item in audioPool {
            let raw = (item.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let key = ArtistDatabase.normalizeLookupKey(raw)
            guard !key.isEmpty, key != "unknown artist", key != "unknown" else { continue }
            if var existing = byArtist[key] {
                existing.items.append(item)
                byArtist[key] = existing
            } else {
                byArtist[key] = (raw, [item])
            }
        }
        if let top = byArtist.values.max(by: { $0.items.count < $1.items.count }), top.items.count >= 3 {
            mixes.append(PersonalMix(
                id: "top-artist-mix",
                title: "\(top.display) Mix",
                subtitle: "\(top.items.count) tracks in your library",
                systemImage: "star.fill",
                colors: [.teal, .blue],
                tracks: top.items
            ))
        }

        return mixes
    }

    private func personalMixCard(_ mix: PersonalMix) -> some View {
        Button {
            AppHaptics.light()
            let shuffled = mix.tracks.shuffled()
            guard let first = shuffled.first else { return }
            let paths = shuffled.map(\.relativePath)
            if mediaManager.play(
                first,
                inPlaylist: nil,
                offlineScope: .customPaths(title: mix.title, paths: paths)
            ) {
                showPlayerSheet = true
            }
            mediaManager.statusMessage = "Playing \(mix.title)"
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: mix.systemImage)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(.white.opacity(0.22), in: Circle())
                    Spacer()
                    Image(systemName: "play.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(mix.colors.first ?? .blue)
                        .frame(width: 28, height: 28)
                        .background(.white, in: Circle())
                }

                Spacer(minLength: 4)

                Text(mix.title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text(mix.subtitle)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.86))
                    .lineLimit(1)
            }
            .padding(14)
            .frame(width: 172, height: 124, alignment: .leading)
            .background(
                LinearGradient(
                    colors: mix.colors + [Color.black.opacity(0.45)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .shadow(color: (mix.colors.first ?? .blue).opacity(0.22), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
    }

    private func smartPlaylistRow(_ kind: SmartPlaylistKind, count: Int) -> some View {
        NavigationLink {
            SmartPlaylistDetailView(
                kind: kind,
                showPlayerSheet: $showPlayerSheet,
                quickLookTarget: $quickLookTarget
            )
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(kind.tintColor.opacity(0.16))
                        .frame(width: 50, height: 50)
                    Image(systemName: kind.systemImage)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(kind.tintColor)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(kind.rawValue)
                        .font(.body.weight(.semibold))
                    Text("\(count) \(count == 1 ? "Track" : "Tracks")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 3)
        }
    }

    private func customPlaylistRow(_ playlist: Playlist) -> some View {
        let resolvedCount = cachedData.trackCountByPlaylistID[playlist.id] ?? mediaManager.items(in: playlist).count
        let isActive = mediaManager.activePlaylistID == playlist.id

        return NavigationLink {
            PlaylistDetailView(
                playlistID: playlist.id,
                showPlayerSheet: $showPlayerSheet,
                quickLookTarget: $quickLookTarget
            )
        } label: {
            HStack(spacing: 14) {
                playlistArtwork(for: playlist, size: 50)

                VStack(alignment: .leading, spacing: 3) {
                    Text(playlist.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(isActive ? Color.accentColor : .primary)
                        .lineLimit(1)

                    Text("\(resolvedCount) \(resolvedCount == 1 ? "Track" : "Tracks")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    mediaManager.isShuffleEnabled = false
                    mediaManager.playPlaylist(playlist)
                    if mediaManager.currentItem?.isVideo == true {
                        showPlayerSheet = true
                    }
                } label: {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(resolvedCount == 0 ? Color.secondary.opacity(0.4) : Color.accentColor)
                }
                .buttonStyle(.plain)
                .disabled(resolvedCount == 0)
            }
            .padding(.vertical, 3)
        }
        .contextMenu {
            Button {
                mediaManager.isShuffleEnabled = false
                mediaManager.playPlaylist(playlist)
                if mediaManager.currentItem?.isVideo == true {
                    showPlayerSheet = true
                }
            } label: {
                Label("Play All", systemImage: "play.fill")
            }
            .disabled(resolvedCount == 0)

            Button {
                coverTargetPlaylist = playlist
                showCoverPicker = true
            } label: {
                Label("Change Cover", systemImage: "photo")
            }

            if mediaManager.playlistCovers[playlist.id] != nil {
                Button {
                    mediaManager.updatePlaylistCover(for: playlist, image: nil, remove: true)
                } label: {
                    Label("Reset Cover", systemImage: "arrow.uturn.backward")
                }
            }

            Button {
                activeSheet = .timeMachine(playlist.id)
            } label: {
                Label("Time-Machine / History", systemImage: "clock.arrow.circlepath")
            }

            Button {
                let created = timeMachine.createManualSnapshot(
                    for: playlist,
                    items: mediaManager.items,
                    metadataByPath: mediaManager.customMetadataByPath
                )
                mediaManager.statusMessage = "Saved snapshot \"\(created.label)\""
            } label: {
                Label("Save Snapshot Now", systemImage: "bookmark.fill")
            }

            Button {
                renameText = playlist.name
                playlistToRename = playlist
            } label: {
                Label("Rename", systemImage: "pencil")
            }

            Button(role: .destructive) {
                mediaManager.deletePlaylist(playlist)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func playlistArtwork(for playlist: Playlist, size: CGFloat) -> some View {
        let isActive = mediaManager.activePlaylistID == playlist.id
        if let cover = mediaManager.playlistCovers[playlist.id] {
            Image(uiImage: cover)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isActive ? Color.accentColor : Color.accentColor.opacity(0.15))
                    .frame(width: size, height: size)
                Image(systemName: isActive && mediaManager.isPlaying ? "waveform" : "music.note.list")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(isActive ? .white : Color.accentColor)
            }
        }
    }
}

private struct SmartPlaylistDetailView: View {
    @Environment(MediaManager.self) private var mediaManager
    let kind: SmartPlaylistKind
    @Binding var showPlayerSheet: Bool
    @Binding var quickLookTarget: QuickLookTarget?

    @State private var itemToRename: MediaItem?
    @State private var renameText = ""
    @State private var editingInfoItem: MediaItem?

    private var tracks: [MediaItem] {
        switch kind {
        case .liked: return mediaManager.favoriteItems
        case .offline: return mediaManager.audioItems
        case .offlineVideos: return mediaManager.videoItems
        case .allOffline: return mediaManager.items
        case .lastPlayed: return mediaManager.recentItems
        }
    }

    private var unsavedLikes: [LikedStream] {
        kind == .liked ? mediaManager.unsavedLikes : []
    }

    private var unsavedLikesSection: some View {
        Section {
            ForEach(unsavedLikes) { like in
                Button {
                    play(like)
                } label: {
                    HStack(spacing: 12) {
                        RemoteArtworkImage(url: like.artworkURL, targetSize: CGSize(width: 88, height: 88)) {
                            Color.secondary.opacity(0.15)
                                .overlay(Image(systemName: "music.note").foregroundStyle(.secondary))
                        }
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(like.title)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Text(like.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .swipeActions {
                    Button("Unlike", systemImage: "heart.slash", role: .destructive) {
                        mediaManager.removeStreamLike(like)
                    }
                }
            }
        } header: {
            Text("Not saved on this phone")
        }
    }

    private func play(_ like: LikedStream) {
        let item = DiscoverQueueItem(
            id: "liked_\(like.id)",
            videoID: like.videoID,
            title: like.title,
            artist: like.artist,
            album: nil,
            artworkURL: like.artworkURL,
            durationSeconds: like.durationSeconds,
            durationText: nil,
            kind: like.isVideo == true ? .video : .song,
            localRelativePath: nil,
            relationReason: "Liked"
        )
        showPlayerSheet = true
        Task {
            await DiscoverQueueService.shared.playItem(
                item, userTapped: true, autoAdvanceOnFailure: false, reseedDiscoverQueue: true
            )
        }
    }

    var body: some View {
        Group {
            if tracks.isEmpty && unsavedLikes.isEmpty {
                ContentUnavailableView(
                    "No \(kind.rawValue)",
                    systemImage: kind.systemImage,
                    description: Text("Tracks matching this collection will appear here.")
                )
            } else {
                List {
                    if !tracks.isEmpty {
                        Section {
                            HStack(spacing: 12) {
                                Button {
                                    if mediaManager.playOfflineCollection(kind.offlineScope, shuffled: false),
                                       mediaManager.currentItem?.isVideo == true {
                                        showPlayerSheet = true
                                    }
                                } label: {
                                    Label("Play All", systemImage: "play.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                }
                                .buttonStyle(.borderedProminent)

                                Button {
                                    if mediaManager.playOfflineCollection(kind.offlineScope, shuffled: true),
                                       mediaManager.currentItem?.isVideo == true {
                                        showPlayerSheet = true
                                    }
                                } label: {
                                    Label("Shuffle Play", systemImage: "shuffle")
                                        .font(.subheadline.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                }
                                .buttonStyle(.bordered)
                            }
                            .listRowSeparator(.hidden)
                        }

                        Section {
                            ForEach(tracks) { item in
                                MediaRowView(
                                    item: item,
                                    onPlay: {
                                        mediaManager.playFromRow(item, showPlayerSheet: $showPlayerSheet) {
                                            mediaManager.playOfflineCollection(kind.offlineScope, startingAt: item, shuffled: nil)
                                        }
                                    },
                                    onQuickLook: {
                                        quickLookTarget = QuickLookTarget(title: item.displayTitle, fileURL: item.fileURL)
                                    },
                                    onRename: {
                                        renameText = item.name
                                        itemToRename = item
                                    },
                                    onEditInfo: {
                                        editingInfoItem = item
                                    }
                                )
                            }
                        }
                    }
                    if !unsavedLikes.isEmpty { unsavedLikesSection }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle(kind.rawValue)
        .miniPlayerInset(showPlayerSheet: $showPlayerSheet)
        .sheet(item: $editingInfoItem) { item in
            EditTrackInfoSheet(item: item)
        }
        .alert(
            "Rename Media",
            isPresented: Binding(
                get: { itemToRename != nil },
                set: { if !$0 { itemToRename = nil } }
            )
        ) {
            TextField("New name", text: $renameText)
            Button("Cancel", role: .cancel) { itemToRename = nil }
            Button("Save") {
                if let itemToRename {
                    mediaManager.rename(itemToRename, to: renameText)
                }
                itemToRename = nil
            }
        }
    }
}

private struct PlaylistsBackgroundImportsSection: View {
    @Environment(PlaylistImportManager.self) private var playlistImportManager
    let onShowIssues: (UUID) -> Void

    var body: some View {
        if !playlistImportManager.jobs.isEmpty {
            Section("Background Playlist Imports") {
                ForEach(playlistImportManager.jobs.prefix(4)) { job in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(job.playlistName)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                Text(importJobSubtitle(job))
                                    .font(.caption2)
                                    .foregroundStyle(subtitleColor(for: job))
                            }
                            Spacer()
                            if !job.isFinished {
                                Button(job.isPaused ? "Resume" : "Pause") {
                                    if job.isPaused {
                                        playlistImportManager.resumeJob(id: job.id)
                                    } else {
                                        playlistImportManager.pauseJob(id: job.id)
                                    }
                                }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button(role: .destructive) {
                                    playlistImportManager.cancelJob(id: job.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                }
                                .buttonStyle(.plain)
                            } else {
                                if job.canRetry {
                                    Button(
                                        job.failedCount > 0
                                            ? "Retry (\(job.failedCount))"
                                            : (job.discoveryError != nil ? "Retry" : "Restart")
                                    ) {
                                        playlistImportManager.retryFailedTracks(inJobID: job.id)
                                    }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                Button("Clear") {
                                    playlistImportManager.clearFinishedJob(id: job.id)
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                            }
                        }

                        if job.isDiscoveringPages && job.totalCount == 0 {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .tint(.accentColor)
                        } else {
                            ProgressView(value: job.progressFraction)
                                .progressViewStyle(.linear)
                                .tint(progressTint(for: job))
                        }

                        if let discoveryError = job.discoveryError, !discoveryError.isEmpty {
                            Text(discoveryError)
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }

                        HStack {
                            Text("\(job.processedCount) / \(job.totalCount)")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                            Spacer()
                            Text("\(job.completedCount) downloaded • \(job.skippedCount) already cached\(job.failedCount > 0 ? " • \(job.failedCount) failed" : "")")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        ImportJobActiveTracksView(job: job)

                        ImportJobIssuesBar(job: job) {
                            onShowIssues(job.id)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        }
    }

    private func progressTint(for job: PlaylistImportJob) -> Color {
        if let err = job.discoveryError, !err.isEmpty {
            return job.totalCount == 0 ? .red : .orange
        }
        if job.isCancelled { return .orange }
        if job.isFinished && job.failedCount == 0 { return .green }
        return .accentColor
    }

    private func subtitleColor(for job: PlaylistImportJob) -> Color {
        if let err = job.discoveryError, !err.isEmpty {
            return job.totalCount == 0 ? .red : .orange
        }
        if job.isCancelled { return .orange }
        return .secondary
    }

    private func importJobSubtitle(_ job: PlaylistImportJob) -> String {
        if job.isCancelled { return "Cancelled • \(job.cancelledCount) not downloaded" }
        if let err = job.discoveryError, !err.isEmpty {
            return job.totalCount == 0
                ? "Discovery failed"
                : "Discovery failed • \(job.completedCount + job.skippedCount) saved"
        }
        if job.isFinished { return "Completed • \(job.completedCount + job.skippedCount) saved" }
        if job.isPaused { return "Paused • \(job.remainingCount) remaining" }
        if job.isDiscoveringPages && job.totalCount == 0 { return "Discovering playlist tracks..." }
        if job.isDiscoveringPages { return "Discovering pages (\(job.totalCount)+) & caching..." }
        return "Finding & caching via browser in background..."
    }
}

private struct PlaylistDetailEmptyImportStateView: View {
    @Environment(PlaylistImportManager.self) private var playlistImportManager
    let playlistID: UUID
    let hasNonEmptySnapshots: Bool
    let onAddMedia: () -> Void
    let onOpenTimeMachine: () -> Void

    var body: some View {
        let activeImportJob = playlistImportManager.jobs.first(where: { $0.targetPlaylistID == playlistID && !$0.isFinished })
        if let activeImportJob {
            List {
                Section("Downloading Playlist in Background") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(activeImportJob.isDiscoveringPages
                             ? (activeImportJob.totalCount == 0
                                ? "Discovering playlist tracks..."
                                : "Finding videos (\(activeImportJob.totalCount)+ discovered, no limit)...")
                             : "Resolving via browser & caching (\(activeImportJob.processedCount) / \(activeImportJob.totalCount))...")
                            .font(.subheadline.weight(.semibold))
                        if activeImportJob.isDiscoveringPages && activeImportJob.totalCount == 0 {
                            ProgressView()
                                .progressViewStyle(.linear)
                        } else {
                            ProgressView(value: activeImportJob.progressFraction)
                                .progressViewStyle(.linear)
                        }
                        HStack {
                            Text("\(activeImportJob.completedCount) saved • \(activeImportJob.skippedCount) cached")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(activeImportJob.isPaused ? "Resume" : "Pause") {
                                if activeImportJob.isPaused {
                                    playlistImportManager.resumeJob(id: activeImportJob.id)
                                } else {
                                    playlistImportManager.pauseJob(id: activeImportJob.id)
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .listStyle(.insetGrouped)
        } else {
            ContentUnavailableView {
                Label("Playlist Empty", systemImage: "music.note")
            } description: {
                Text("Add audio or video files from your library to this playlist.")
            } actions: {
                Button(action: onAddMedia) {
                    Label("Add Media", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)

                if hasNonEmptySnapshots {
                    Button(action: onOpenTimeMachine) {
                        Label("Restore from Time-Machine", systemImage: "clock.arrow.circlepath")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }
}

private struct PlaylistDetailActiveImportBannerSection: View {
    @Environment(PlaylistImportManager.self) private var playlistImportManager
    let playlistID: UUID

    var body: some View {
        if let activeImportJob = playlistImportManager.jobs.first(where: { $0.targetPlaylistID == playlistID && !$0.isFinished }) {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(activeImportJob.isPaused
                             ? "Paused: \(activeImportJob.processedCount) / \(activeImportJob.totalCount)"
                             : (activeImportJob.isDiscoveringPages && activeImportJob.totalCount == 0
                                ? "Discovering playlist tracks..."
                                : "Caching in background: \(activeImportJob.processedCount) / \(activeImportJob.totalCount)"))
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Button(activeImportJob.isPaused ? "Resume" : "Pause") {
                            if activeImportJob.isPaused {
                                playlistImportManager.resumeJob(id: activeImportJob.id)
                            } else {
                                playlistImportManager.pauseJob(id: activeImportJob.id)
                            }
                        }
                        .font(.caption2.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    if activeImportJob.isDiscoveringPages && activeImportJob.totalCount == 0 {
                        ProgressView()
                            .progressViewStyle(.linear)
                    } else {
                        ProgressView(value: activeImportJob.progressFraction)
                            .progressViewStyle(.linear)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }
}

struct PlaylistDetailView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(PlaylistTimeMachineService.self) private var timeMachine
    let playlistID: UUID
    @Binding var showPlayerSheet: Bool
    @Binding var quickLookTarget: QuickLookTarget?

    private enum DetailSheet: Identifiable {
        case addTracks(Playlist)
        case editInfo(MediaItem)
        case timeMachine

        var id: String {
            switch self {
            case .addTracks(let pl): return "add-\(pl.id.uuidString)"
            case .editInfo(let item): return "edit-\(item.relativePath)"
            case .timeMachine: return "time-machine"
            }
        }
    }

    @State private var activeSheet: DetailSheet?
    @State private var itemToRename: MediaItem?
    @State private var renameText = ""
    @State private var showCoverPicker = false
    @State private var selectedCoverPhoto: PhotosPickerItem?

    private var playlist: Playlist? {
        mediaManager.playlists.first(where: { $0.id == playlistID })
    }

    var body: some View {
        Group {
            if let playlist {
                let tracks = mediaManager.items(in: playlist)
                let hasNonEmptySnapshots = timeMachine.snapshots(for: playlist.id).contains { !$0.tracks.isEmpty }
                Group {
                    if tracks.isEmpty {
                        PlaylistDetailEmptyImportStateView(
                            playlistID: playlist.id,
                            hasNonEmptySnapshots: hasNonEmptySnapshots,
                            onAddMedia: { activeSheet = .addTracks(playlist) },
                            onOpenTimeMachine: { activeSheet = .timeMachine }
                        )
                    } else {
                        List {
                            PlaylistDetailActiveImportBannerSection(playlistID: playlist.id)
                            Section {
                                HStack(spacing: 12) {
                                    Button {
                                        mediaManager.isShuffleEnabled = false
                                        mediaManager.playPlaylist(playlist)
                                        if mediaManager.currentItem?.isVideo == true {
                                            showPlayerSheet = true
                                        }
                                    } label: {
                                        Label("Play All", systemImage: "play.fill")
                                            .font(.subheadline.weight(.semibold))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 10)
                                    }
                                    .buttonStyle(.borderedProminent)

                                    Button {
                                        mediaManager.isShuffleEnabled = true
                                        mediaManager.playPlaylist(playlist)
                                        if mediaManager.currentItem?.isVideo == true {
                                            showPlayerSheet = true
                                        }
                                    } label: {
                                        Label("Shuffle Play", systemImage: "shuffle")
                                            .font(.subheadline.weight(.semibold))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 10)
                                    }
                                    .buttonStyle(.bordered)

                                    Menu {
                                        Button {
                                            mediaManager.addMultipleToQueue(tracks, playNext: true)
                                        } label: {
                                            Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                                        }
                                        Button {
                                            mediaManager.addMultipleToQueue(tracks, playNext: false)
                                        } label: {
                                            Label("Add to Queue", systemImage: "text.append")
                                        }
                                    } label: {
                                        Image(systemName: "text.badge.plus")
                                            .font(.subheadline.weight(.semibold))
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 11)
                                    }
                                    .buttonStyle(.bordered)
                                    .accessibilityLabel("Queue Playlist")
                                }
                                .listRowSeparator(.hidden)
                            }

                            Section {
                                ForEach(tracks) { item in
                                    MediaRowView(
                                        item: item,
                                        onPlay: {
                                            mediaManager.playFromRow(item, showPlayerSheet: $showPlayerSheet) {
                                                mediaManager.play(item, inPlaylist: playlist.id)
                                            }
                                        },
                                        onQuickLook: {
                                            quickLookTarget = QuickLookTarget(title: item.displayTitle, fileURL: item.fileURL)
                                        },
                                        onRename: {
                                            renameText = item.name
                                            itemToRename = item
                                        },
                                        onEditInfo: {
                                            activeSheet = .editInfo(item)
                                        },
                                        onRemoveFromPlaylist: {
                                            mediaManager.remove(item, from: playlist)
                                        }
                                    )
                                }
                                .onDelete { offsets in
                                    mediaManager.removeItems(at: offsets, from: playlist)
                                }
                                .onMove { source, destination in
                                    mediaManager.moveItems(from: source, to: destination, in: playlist)
                                }
                            }
                        }
                        .listStyle(.plain)
                    }
                }
                .navigationTitle(playlist.name)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            activeSheet = .timeMachine
                        } label: {
                            Image(systemName: "clock.arrow.circlepath")
                        }
                        Button {
                            showCoverPicker = true
                        } label: {
                            Image(systemName: "photo")
                        }
                        if !tracks.isEmpty {
                            EditButton()
                        }
                        Button {
                            activeSheet = .addTracks(playlist)
                        } label: {
                            Image(systemName: "plus")
                        }
                    }
                }
                .photosPicker(isPresented: $showCoverPicker, selection: $selectedCoverPhoto, matching: .images)
                .onChange(of: selectedCoverPhoto) { _, picked in
                    guard let picked else { return }
                    selectedCoverPhoto = nil
                    Task {
                        if let data = try? await picked.loadTransferable(type: Data.self),
                           let image = UIImage(data: data) {
                            await MainActor.run {
                                mediaManager.updatePlaylistCover(for: playlist, image: image)
                            }
                        }
                    }
                }
                .alert(
                    "Rename Media",
                    isPresented: Binding(
                        get: { itemToRename != nil },
                        set: { if !$0 { itemToRename = nil } }
                    )
                ) {
                    TextField("New name", text: $renameText)
                    Button("Cancel", role: .cancel) {
                        itemToRename = nil
                    }
                    Button("Save") {
                        if let itemToRename {
                            mediaManager.rename(itemToRename, to: renameText)
                        }
                        itemToRename = nil
                    }
                }
            } else {
                let recoverable = timeMachine.snapshots(for: playlistID).first(where: { !$0.tracks.isEmpty })
                    ?? timeMachine.latestSnapshot(for: playlistID)
                ContentUnavailableView {
                    Label("Playlist Deleted", systemImage: "trash")
                } description: {
                    Text(
                        recoverable != nil
                            ? "You can recover this playlist from its saved Time-Machine snapshot."
                            : "This playlist is no longer in your library."
                    )
                } actions: {
                    if let recoverable {
                        Button {
                            _ = mediaManager.restoreDeletedPlaylist(from: recoverable)
                        } label: {
                            Label("Recover Deleted Playlist", systemImage: "clock.arrow.circlepath")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .addTracks(let targetPlaylist):
                AddToPlaylistSheet(playlist: targetPlaylist)
            case .editInfo(let item):
                EditTrackInfoSheet(item: item)
            case .timeMachine:
                PlaylistTimeMachineSheet(
                    initialPlaylistID: playlistID,
                    showPlayerSheet: $showPlayerSheet
                )
            }
        }
        .miniPlayerInset(showPlayerSheet: $showPlayerSheet)
    }
}

private struct AddToPlaylistItemRow: View {
    let item: MediaItem
    let isIncluded: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 12) {
                MediaArtworkView(
                    item: item,
                    cornerRadius: 8,
                    iconSize: 16
                )
                .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.displayTitle)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\(item.fileExtension.uppercased()) • \(item.formattedFileSize)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Image(systemName: isIncluded ? "checkmark.circle.fill" : "plus.circle")
                    .font(.title3)
                    .foregroundStyle(isIncluded ? Color.green : Color.accentColor)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct AddToPlaylistSheet: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(\.dismiss) private var dismiss

    let playlist: Playlist

    @State private var searchText = ""

    private var currentPlaylist: Playlist {
        mediaManager.playlists.first(where: { $0.id == playlist.id }) ?? playlist
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredItems: [MediaItem] {
        guard !trimmedSearch.isEmpty else { return mediaManager.items }
        return mediaManager.items.filter {
            $0.displayTitle.localizedCaseInsensitiveContains(trimmedSearch) ||
                ($0.artist?.localizedCaseInsensitiveContains(trimmedSearch) ?? false) ||
                $0.fileExtension.localizedCaseInsensitiveContains(trimmedSearch)
        }
    }

    private var unaddedFilteredItems: [MediaItem] {
        filteredItems.filter { !mediaManager.playlistContains($0, in: currentPlaylist) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if mediaManager.items.isEmpty {
                    ContentUnavailableView(
                        "No Library Media",
                        systemImage: "music.note",
                        description: Text("Import or download audio and video files first.")
                    )
                } else if filteredItems.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    List(filteredItems) { item in
                        let isIncluded = mediaManager.playlistContains(item, in: currentPlaylist)
                        AddToPlaylistItemRow(item: item, isIncluded: isIncluded) {
                            if isIncluded {
                                mediaManager.remove(item, from: currentPlaylist)
                            } else {
                                mediaManager.add(item, to: currentPlaylist)
                            }
                        }
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            .searchable(text: $searchText, prompt: "Search library")
            .navigationTitle("Add to \(currentPlaylist.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !unaddedFilteredItems.isEmpty {
                        Button("Add All (\(unaddedFilteredItems.count))") {
                            mediaManager.add(unaddedFilteredItems, to: currentPlaylist)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}

private struct PlaylistsRoutingModifier: ViewModifier {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(PartyQueueService.self) private var partyService
    @Environment(PlaylistTimeMachineService.self) private var timeMachine

    @Binding var showPlayerSheet: Bool
    @Binding var quickLookTarget: QuickLookTarget?
    @Binding var createdPlaylistID: UUID?
    @Binding var selectedGroupID: UUID?
    @Binding var selectedPartyID: UUID?
    @Binding var activeSheet: PlaylistsActiveSheet?
    @Binding var showCoverPicker: Bool
    @Binding var coverTargetPlaylist: Playlist?
    @Binding var selectedCoverPhoto: PhotosPickerItem?

    func body(content: Content) -> some View {
        content
            .navigationDestination(item: $createdPlaylistID) { pid in
                PlaylistDetailView(
                    playlistID: pid,
                    showPlayerSheet: $showPlayerSheet,
                    quickLookTarget: $quickLookTarget
                )
            }
            .navigationDestination(item: $selectedGroupID) { gid in
                GroupPlaylistDetailView(
                    groupID: gid,
                    showPlayerSheet: $showPlayerSheet
                )
            }
            .navigationDestination(item: $selectedPartyID) { pid in
                PartyQueueDetailView(
                    partyID: pid,
                    showPlayerSheet: $showPlayerSheet
                )
            }
            .onReceive(NotificationCenter.default.publisher(for: .dismissPresentedSheetsForDeepLink)) { _ in
                activeSheet = nil
            }
            .onAppear {
                if let pending = groupService.pendingOpenGroupID {
                    groupService.pendingOpenGroupID = nil
                    createdPlaylistID = nil
                    selectedPartyID = nil
                    selectedGroupID = pending
                }
                if let pendingParty = partyService.pendingOpenPartyID {
                    partyService.pendingOpenPartyID = nil
                    selectedPartyID = pendingParty
                }
                if timeMachine.pendingOpenGlobalSheet {
                    timeMachine.pendingOpenGlobalSheet = false
                    activeSheet = .timeMachine(nil)
                }
            }
            .onChange(of: groupService.pendingOpenGroupID) { _, pending in
                if let pending {
                    groupService.pendingOpenGroupID = nil
                    createdPlaylistID = nil
                    selectedPartyID = nil
                    selectedGroupID = pending
                }
            }
            .onChange(of: partyService.pendingOpenPartyID) { _, pendingParty in
                if let pendingParty {
                    partyService.pendingOpenPartyID = nil
                    selectedPartyID = pendingParty
                }
            }
            .onChange(of: timeMachine.pendingOpenGlobalSheet) { _, openSheet in
                if openSheet {
                    timeMachine.pendingOpenGlobalSheet = false
                    activeSheet = .timeMachine(nil)
                }
            }
            .photosPicker(isPresented: $showCoverPicker, selection: $selectedCoverPhoto, matching: .images)
            .onChange(of: selectedCoverPhoto) { _, picked in
                guard let picked, let target = coverTargetPlaylist else {
                    coverTargetPlaylist = nil
                    return
                }
                selectedCoverPhoto = nil
                Task {
                    let data = try? await picked.loadTransferable(type: Data.self)
                    let image = data.flatMap { UIImage(data: $0) }
                    await MainActor.run {
                        if let image {
                            mediaManager.updatePlaylistCover(for: target, image: image)
                        }
                        coverTargetPlaylist = nil
                    }
                }
            }
    }
}

private struct PlaylistsSheetsAndAlertsModifier: ViewModifier {
    @Environment(MediaManager.self) private var mediaManager

    @Binding var showPlayerSheet: Bool
    @Binding var activeSheet: PlaylistsActiveSheet?
    @Binding var createdPlaylistID: UUID?
    @Binding var selectedGroupID: UUID?
    @Binding var selectedPartyID: UUID?
    @Binding var showCreateAlert: Bool
    @Binding var newPlaylistName: String
    @Binding var playlistToRename: Playlist?
    @Binding var renameText: String
    @Binding var searchItemToRename: MediaItem?
    @Binding var searchRenameText: String

    func body(content: Content) -> some View {
        content
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .editSearchItem(let item):
                    EditTrackInfoSheet(item: item)
                case .importURL:
                    ImportPlaylistSheetView { importedID in
                        createdPlaylistID = importedID
                    }
                case .importIssues(let jobID):
                    ImportIssuesView(jobID: jobID)
                case .createGroup:
                    CreateGroupPlaylistSheet { newGroupID in
                        selectedGroupID = newGroupID
                    }
                case .joinGroup:
                    JoinGroupPlaylistSheet { joinedID in
                        selectedGroupID = joinedID
                    }
                case .createParty:
                    CreatePartyQueueSheet { newPartyID in
                        selectedPartyID = newPartyID
                    }
                case .joinParty:
                    JoinPartyQueueSheet { joinedPartyID in
                        selectedPartyID = joinedPartyID
                    }
                case .timeMachine(let targetPlaylistID):
                    PlaylistTimeMachineSheet(
                        initialPlaylistID: targetPlaylistID,
                        showPlayerSheet: $showPlayerSheet
                    ) { restoredPlaylistID in
                        createdPlaylistID = restoredPlaylistID
                    }
                }
            }
            .alert("New Playlist", isPresented: $showCreateAlert) {
                TextField("Playlist name", text: $newPlaylistName)
                Button("Cancel", role: .cancel) {
                    newPlaylistName = ""
                }
                Button("Create") {
                    if let created = mediaManager.createPlaylist(name: newPlaylistName) {
                        createdPlaylistID = created.id
                    }
                    newPlaylistName = ""
                }
            } message: {
                Text("Enter a name for your offline playlist.")
            }
            .alert(
                "Rename Playlist",
                isPresented: Binding(
                    get: { playlistToRename != nil },
                    set: { if !$0 { playlistToRename = nil } }
                )
            ) {
                TextField("Playlist name", text: $renameText)
                Button("Cancel", role: .cancel) {
                    playlistToRename = nil
                }
                Button("Save") {
                    if let playlistToRename {
                        mediaManager.renamePlaylist(playlistToRename, to: renameText)
                    }
                    playlistToRename = nil
                }
            }
            .alert(
                "Rename Media",
                isPresented: Binding(
                    get: { searchItemToRename != nil },
                    set: { if !$0 { searchItemToRename = nil } }
                )
            ) {
                TextField("New name", text: $searchRenameText)
                Button("Cancel", role: .cancel) {
                    searchItemToRename = nil
                }
                Button("Save") {
                    if let item = searchItemToRename {
                        mediaManager.rename(item, to: searchRenameText)
                    }
                    searchItemToRename = nil
                }
            }
    }
}
