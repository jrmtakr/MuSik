import SwiftUI
import UIKit

struct CreateGroupPlaylistSheet: View {
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(\.dismiss) private var dismiss

    var onCreated: ((UUID) -> Void)? = nil

    @State private var groupName = ""
    @State private var isCreating = false

    var body: some View {
        @Bindable var groupService = groupService

        NavigationStack {
            Form {
                Section("Playlist Info") {
                    TextField("Playlist name (e.g. Late Night Vibes)", text: $groupName)
                    TextField("Your name (shown to friends)", text: $groupService.userDisplayName)
                }

                Section {
                    Button {
                        isCreating = true
                        Task {
                            let created = await groupService.createGroupPlaylist(name: groupName)
                            isCreating = false
                            dismiss()
                            onCreated?(created.id)
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if isCreating {
                                ProgressView()
                                    .padding(.trailing, 6)
                            }
                            Label("Create Live Group Playlist", systemImage: "person.2.wave.2.fill")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(isCreating)
                } footer: {
                    Text("You will receive an easy 8-character Group Code and Invite Link to share with friends. Anyone in the group can add or remove songs live.")
                }
            }
            .applyAppTheme()
            .navigationTitle("New Group Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

struct JoinGroupPlaylistSheet: View {
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(\.dismiss) private var dismiss

    var onJoined: ((UUID) -> Void)? = nil

    @State private var inviteInput = ""
    @State private var isJoining = false

    private var parsedPreview: (code: String, name: String?)? {
        GroupPlaylistService.parseInviteInput(inviteInput)
    }

    var body: some View {
        @Bindable var groupService = groupService

        NavigationStack {
            Form {
                Section {
                    TextField("Paste Code (XXXX-XXXX) or Invite Link", text: $inviteInput)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()

                    HStack {
                        Button {
                            if let clip = UIPasteboard.general.string {
                                inviteInput = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        } label: {
                            Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)

                        Spacer()

                        if let parsed = parsedPreview {
                            let display = parsed.code.count == 8
                                ? "\(parsed.code.prefix(4))-\(parsed.code.suffix(4))"
                                : parsed.code
                            Text("Code: \(display)")
                                .font(.caption.monospaced().weight(.bold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.accentColor.opacity(0.16), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }

                    TextField("Your name (shown to friends)", text: $groupService.userDisplayName)
                } header: {
                    Text("Group Code or Link")
                } footer: {
                    Text("Paste the 8-character code, musicplayer:// invite link, or the full invite text shared by your friend.")
                }

                if let err = groupService.lastSyncError {
                    Section {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        isJoining = true
                        Task {
                            let joined = await groupService.joinGroupPlaylist(input: inviteInput)
                            isJoining = false
                            if let joined {
                                dismiss()
                                onJoined?(joined.id)
                            }
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if isJoining {
                                ProgressView()
                                    .padding(.trailing, 6)
                                Text("Joining...")
                            } else {
                                Label("Join Live Playlist", systemImage: "person.badge.plus")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(parsedPreview == nil || isJoining)
                }
            }
            .applyAppTheme()
            .navigationTitle("Join Group Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

struct GroupPlaylistDetailView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(WebMediaDownloader.self) private var downloader
    @Environment(\.dismiss) private var dismiss

    let groupID: UUID
    @Binding var showPlayerSheet: Bool

    @State private var showAddSongsSheet = false
    @State private var showMessagesSheet = false
    @State private var showRenameAlert = false
    @State private var renameText = ""
    @State private var showEditNicknameAlert = false
    @State private var nicknameInput = ""
    @State private var showLeaveConfirm = false
    @State private var copiedFeedback: String?

    private var group: GroupPlaylist? {
        groupService.groups.first(where: { $0.id == groupID })
    }

    private var isLiveConnected: Bool {
        groupService.liveConnectedGroupID == groupID
    }

    var body: some View {
        @Bindable var groupService = groupService

        Group {
            if let group {
                List {
                    Section {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(spacing: 8) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(isLiveConnected ? Color.green : Color.orange)
                                        .frame(width: 8, height: 8)
                                    Text(isLiveConnected ? "Live" : "Syncing…")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(isLiveConnected ? .green : .orange)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background((isLiveConnected ? Color.green : Color.orange).opacity(0.14), in: Capsule())

                                if !group.knownMembers.isEmpty {
                                    Text("\(group.knownMembers.count) \(group.knownMembers.count == 1 ? "member" : "members")")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Button {
                                    UIPasteboard.general.string = group.formattedCode
                                    copiedFeedback = "Copied \(group.formattedCode)"
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(group.formattedCode)
                                            .font(.caption.monospaced().weight(.semibold))
                                        Image(systemName: "doc.on.doc")
                                            .font(.caption2)
                                    }
                                    .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }

                            HStack(spacing: 10) {
                                Button {
                                    if let first = group.tracks.first {
                                        Task {
                                            let played = await groupService.playTrack(
                                                first,
                                                in: group.id,
                                                downloader: downloader,
                                                saveOfflineOnly: false
                                            )
                                            if played {
                                                showPlayerSheet = true
                                            }
                                        }
                                    }
                                } label: {
                                    Label("Play", systemImage: "play.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 4)
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(group.tracks.isEmpty)

                                Button {
                                    showAddSongsSheet = true
                                } label: {
                                    Label("Add Songs", systemImage: "plus")
                                        .font(.subheadline.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 4)
                                }
                                .buttonStyle(.bordered)
                            }

                            HStack(spacing: 10) {
                                ShareLink(item: group.shareMessage) {
                                    Label("Invite Friends", systemImage: "square.and.arrow.up")
                                        .font(.caption.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 2)
                                }
                                .buttonStyle(.bordered)

                                Button {
                                    showMessagesSheet = true
                                } label: {
                                    HStack(spacing: 5) {
                                        Label("Messages", systemImage: "bubble.left.and.bubble.right")
                                            .font(.caption.weight(.semibold))
                                        if !group.messages.isEmpty {
                                            Text("\(group.messages.count)")
                                                .font(.caption2.weight(.bold).monospacedDigit())
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(Color.accentColor.opacity(0.2), in: Capsule())
                                        }
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 2)
                                }
                                .buttonStyle(.bordered)
                            }

                            if let copiedFeedback {
                                Text(copiedFeedback)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.green)
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    Section {
                        ForEach(group.tracks) { track in
                            groupTrackRow(track, in: group)
                        }
                        .onDelete { offsets in
                            let victims = offsets.compactMap { group.tracks.indices.contains($0) ? group.tracks[$0] : nil }
                            for track in victims {
                                groupService.removeTrack(track.id, from: group.id)
                            }
                        }
                    } header: {
                        Text("Shared Queue (\(group.tracks.count))")
                    } footer: {
                        if group.tracks.isEmpty {
                            VStack(spacing: 6) {
                                Text("No songs added yet.")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text("Tap \"Add Songs\" above to send a song from your library or search online. Friends with this code/link will see it live!")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .refreshable {
                    await groupService.refreshGroup(id: group.id)
                }
                .navigationTitle(group.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            showMessagesSheet = true
                        } label: {
                            Image(systemName: group.messages.isEmpty ? "bubble.left.and.bubble.right" : "bubble.left.and.bubble.right.fill")
                        }
                        .accessibilityLabel("Collab Messages")

                        Button {
                            showAddSongsSheet = true
                        } label: {
                            Image(systemName: "plus")
                        }

                        Menu {
                            Button {
                                Task { await groupService.refreshGroup(id: group.id) }
                            } label: {
                                Label("Sync Now", systemImage: "arrow.clockwise")
                            }

                            Button {
                                renameText = group.name
                                showRenameAlert = true
                            } label: {
                                Label("Rename Group", systemImage: "pencil")
                            }

                            Button {
                                nicknameInput = groupService.userDisplayName
                                showEditNicknameAlert = true
                            } label: {
                                Label("Edit Nickname (\(groupService.userDisplayName))", systemImage: "person.circle")
                            }

                            Button {
                                UIPasteboard.general.string = group.formattedCode
                                copiedFeedback = "Copied code \(group.formattedCode)"
                            } label: {
                                Label("Copy Share Code", systemImage: "doc.on.doc")
                            }

                            Button {
                                UIPasteboard.general.string = group.inviteLinkString
                                copiedFeedback = "Copied invite link"
                            } label: {
                                Label("Copy Invite Link", systemImage: "link")
                            }

                            Toggle("Auto-Save Friends' Songs", isOn: $groupService.autoSaveIncomingTracks)

                            Divider()

                            Button(role: .destructive) {
                                showLeaveConfirm = true
                            } label: {
                                Label("Leave Group Playlist", systemImage: "rectangle.portrait.and.arrow.right")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            } else {
                ContentUnavailableView("Group Not Found", systemImage: "person.2.slash")
            }
        }
        .miniPlayerInset(showPlayerSheet: $showPlayerSheet)
        .songMenuHost(showPlayerSheet: $showPlayerSheet)
        .sheet(isPresented: $showAddSongsSheet) {
            GroupAddSongsSheet(groupID: groupID)
        }
        .sheet(isPresented: $showMessagesSheet) {
            CollabMessagesSheet(groupID: groupID) { _ in
                showAddSongsSheet = true
            }
        }
        .alert("Rename Group Playlist", isPresented: $showRenameAlert) {
            TextField("Playlist name", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                groupService.renameGroupPlaylist(id: groupID, to: renameText)
            }
        }
        .alert("Your Display Name", isPresented: $showEditNicknameAlert) {
            TextField("Your name", text: $nicknameInput)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let cleaned = nicknameInput.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    groupService.userDisplayName = cleaned
                }
            }
        }
        .confirmationDialog(
            "Leave \"\(group?.name ?? "Group Playlist")\"?",
            isPresented: $showLeaveConfirm,
            titleVisibility: .visible
        ) {
            Button("Leave Group Playlist", role: .destructive) {
                groupService.leaveGroupPlaylist(id: groupID)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You can rejoin anytime with code \(group?.formattedCode ?? "").")
        }
        .onAppear {
            groupService.startObservingGroup(id: groupID)
        }
        .onDisappear {
            groupService.stopObservingGroup()
        }
        .task(id: copiedFeedback) {
            guard copiedFeedback != nil else { return }
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled {
                copiedFeedback = nil
            }
        }
    }

    private func queueTrack(_ track: GroupPlaylistTrack, localMatch: MediaItem?, playNext: Bool) {
        if let localMatch {
            if playNext {
                mediaManager.addToNextPlay(localMatch)
            } else {
                mediaManager.addToQueue(localMatch)
            }
            return
        }
        TrendingArtistsService.shared.queueCatalogTrack(
            title: track.title,
            artist: track.artist,
            playNext: playNext,
            downloader: downloader,
            expectedDurationSeconds: track.durationSeconds
        )
    }

    private func groupTrackRow(_ track: GroupPlaylistTrack, in group: GroupPlaylist) -> some View {
        let localMatch = groupService.matchingLocalItem(for: track)
        let isActive = groupService.activeGroupID == group.id && groupService.activeGroupTrackID == track.id
        let isResolving = groupService.resolvingTrackID == track.id

        return HStack(spacing: 12) {
            Button {
                Task {
                    let ok = await groupService.playTrack(
                        track,
                        in: group.id,
                        downloader: downloader,
                        saveOfflineOnly: false
                    )
                    if ok && mediaManager.currentItem?.isVideo == true {
                        showPlayerSheet = true
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        if let artStr = track.artworkURLString, let artURL = URL(string: artStr) {
                            AsyncImage(url: artURL) { phase in
                                if let image = phase.image {
                                    image
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(isActive ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.14))
                                        .overlay {
                                            Image(systemName: "music.note")
                                                .foregroundStyle(isActive ? Color.accentColor : .primary)
                                        }
                                }
                            }
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay {
                                if isResolving {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.black.opacity(0.45))
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(.white)
                                } else if isActive && mediaManager.isPlaying {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.black.opacity(0.4))
                                    Image(systemName: "waveform")
                                        .foregroundStyle(.white)
                                }
                            }
                        } else {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isActive ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.14))
                                .frame(width: 44, height: 44)
                            if isResolving {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: isActive && mediaManager.isPlaying ? "waveform" : "music.note")
                                    .foregroundStyle(isActive ? Color.accentColor : .primary)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title)
                            .font(.subheadline.weight(isActive ? .bold : .semibold))
                            .foregroundStyle(isActive ? Color.accentColor : .primary)
                            .lineLimit(1)

                        HStack(spacing: 5) {
                            if !track.artist.isEmpty {
                                Text(track.artist)
                                    .lineLimit(1)
                                Text("•")
                            }
                            Text("Added by \(track.addedBy)")
                                .lineLimit(1)
                            if let dur = track.formattedDuration {
                                Text("• \(dur)")
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                        if track.hasMessageOrSticker {
                            HStack(spacing: 5) {
                                if let sticker = track.sticker, !sticker.isEmpty {
                                    TikTokStickerView(rawSticker: sticker, size: 20)
                                }
                                if let gifStr = track.gifURL,
                                   !gifStr.isEmpty,
                                   let gifURL = URL(string: gifStr) {
                                    AnimatedTikTokImageView(url: gifURL, contentMode: .scaleAspectFill)
                                        .frame(width: 24, height: 20)
                                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                }
                                if let note = track.note, !note.isEmpty {
                                    Text("\"\(note)\"")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(Color.accentColor)
                                        .lineLimit(2)
                                } else if let sticker = track.sticker, !sticker.isEmpty {
                                    Text(GroupPlaylistStickerPalette.displayName(for: sticker))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                } else if track.gifURL != nil {
                                    Text("GIF")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.10), in: Capsule())
                        }
                    }

                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if localMatch != nil {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.green)
            } else {
                Button {
                    Task {
                        _ = await groupService.playTrack(
                            track,
                            in: group.id,
                            downloader: downloader,
                            saveOfflineOnly: true
                        )
                    }
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.subheadline)
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }

            SongEntryMenuButton(
                title: track.title,
                artist: track.artist,
                durationSeconds: track.durationSeconds,
                localMatch: localMatch,
                onPlay: {
                    Task {
                        let ok = await groupService.playTrack(track, in: group.id, downloader: downloader, saveOfflineOnly: false)
                        if ok && mediaManager.currentItem?.isVideo == true {
                            showPlayerSheet = true
                        }
                    }
                },
                onPlayNext: { queueTrack(track, localMatch: localMatch, playNext: true) },
                onAddToQueue: { queueTrack(track, localMatch: localMatch, playNext: false) },
                onSaveOffline: {
                    Task {
                        _ = await groupService.playTrack(track, in: group.id, downloader: downloader, saveOfflineOnly: true)
                    }
                },
                removeLabel: "Remove from Group Playlist",
                onRemove: { groupService.removeTrack(track.id, from: group.id) }
            )
        }
        .contextMenu {
            Button {
                Task {
                    let ok = await groupService.playTrack(track, in: group.id, downloader: downloader, saveOfflineOnly: false)
                    if ok && mediaManager.currentItem?.isVideo == true {
                        showPlayerSheet = true
                    }
                }
            } label: {
                Label("Play", systemImage: "play.fill")
            }

            if localMatch == nil {
                Button {
                    Task {
                        _ = await groupService.playTrack(track, in: group.id, downloader: downloader, saveOfflineOnly: true)
                    }
                } label: {
                    Label("Save Song Offline", systemImage: "arrow.down.circle")
                }
            }

            Button(role: .destructive) {
                groupService.removeTrack(track.id, from: group.id)
            } label: {
                Label("Remove from Group Playlist", systemImage: "trash")
            }
        }
    }
}

private enum GroupAddSourceTab: String, CaseIterable, Identifiable {
    case library = "My Library"
    case search = "Search Songs"

    var id: String { rawValue }
}

struct GroupAddSongsSheet: View {
    @Environment(GroupPlaylistService.self) private var groupService
    let groupID: UUID

    var body: some View {
        CollaborativeAddSongsSheet(
            navigationTitle: "Add Songs to Group",
            actionTitle: "Send",
            onSendLocal: { item in
                groupService.sendLocalItem(item, to: groupID)
            },
            onSendSearched: { title, artist, videoID, durationSeconds, artworkURLString in
                groupService.sendSearchedSong(
                    title: title,
                    artist: artist,
                    youtubeVideoID: videoID,
                    durationSeconds: durationSeconds,
                    artworkURLString: artworkURLString,
                    to: groupID
                )
            },
            allowOptionalNoteComposer: true,
            targetGroupID: groupID
        )
    }
}

struct CollaborativeAddSongsSheet: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(\.dismiss) private var dismiss

    let navigationTitle: String
    let actionTitle: String
    let onSendLocal: (MediaItem) -> Void
    let onSendSearched: (String, String, String?, Double?, String?) -> Void
    var allowOptionalNoteComposer: Bool = false
    var targetGroupID: UUID? = nil
    /// Bigger green buttons and a count at the bottom, for adding several songs in a row.
    var jamStyle = false

    private struct SearchSongHitRow: Identifiable, Hashable {
        let id = UUID()
        let key: String
        let videoID: String?
        let title: String
        let artist: String
        let album: String?
        let durationSeconds: Double?
        let artworkURL: URL?
    }

    @State private var sourceTab: GroupAddSourceTab = .library
    @State private var libraryFilter = ""
    @State private var searchQuery = ""
    @State private var searchResults: [SearchSongHitRow] = []
    @State private var isSearching = false
    @State private var sentKeys: Set<String> = []
    @State private var composerTarget: CollabSongNoteTarget?
    @State private var pendingComposerSentKey: String?
    @State private var searchHistory = SongSearchHistoryStore.shared
    @FocusState private var isSearchFieldFocused: Bool

    private var filteredLibraryItems: [MediaItem] {
        let trimmed = libraryFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return mediaManager.items }
        return mediaManager.items.filter {
            $0.displayTitle.localizedCaseInsensitiveContains(trimmed) ||
                ($0.artist?.localizedCaseInsensitiveContains(trimmed) ?? false)
        }
    }

    private var matchingHistoryEntries: [String] {
        searchHistory.filtered(matching: searchQuery)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Source", selection: $sourceTab) {
                    ForEach(GroupAddSourceTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if sourceTab == .library {
                    List {
                        if filteredLibraryItems.isEmpty {
                            ContentUnavailableView(
                                "No Offline Media",
                                systemImage: "music.note",
                                description: Text("Switch to \"Search Songs\" above to find and send any song directly.")
                            )
                        } else {
                            ForEach(filteredLibraryItems) { item in
                                let alreadySent = sentKeys.contains(item.relativePath)
                                HStack(spacing: 12) {
                                    MediaArtworkView(
                                        item: item,
                                        image: mediaManager.thumbnails[item.relativePath],
                                        cornerRadius: 8,
                                        iconSize: 16
                                    )
                                    .frame(width: 44, height: 44)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.displayTitle)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(1)
                                        Text(item.artist ?? item.fileExtension.uppercased())
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }

                                    Spacer()

                                    if allowOptionalNoteComposer {
                                        Button {
                                            pendingComposerSentKey = item.relativePath
                                            composerTarget = CollabSongNoteTarget(
                                                groupID: targetGroupID,
                                                songTitle: item.displayTitle,
                                                songArtist: item.artist ?? "",
                                                localItem: item,
                                                youtubeVideoID: mediaManager.sourceVideoID(for: item),
                                                durationSeconds: item.durationSeconds
                                            )
                                        } label: {
                                            Image(systemName: "bubble.and.pencil")
                                                .font(.caption.weight(.bold))
                                                .padding(.horizontal, 9)
                                                .padding(.vertical, 6)
                                                .background(Color.secondary.opacity(0.14), in: Capsule())
                                                .foregroundStyle(.primary)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("Add with Note or GIF")
                                    }

                                    Button {
                                        sentKeys.insert(item.relativePath)
                                        onSendLocal(item)
                                    } label: {
                                        sendLabel(alreadySent: alreadySent)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(jamStyle && alreadySent)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .searchable(text: $libraryFilter, prompt: "Filter your library")
                } else {
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            HStack(spacing: 6) {
                                Image(systemName: "magnifyingglass")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                TextField("Search official song or artist...", text: $searchQuery)
                                    .autocorrectionDisabled()
                                    .submitLabel(.search)
                                    .focused($isSearchFieldFocused)
                                    .onSubmit { performSearch() }
                                if !searchQuery.isEmpty {
                                    Button {
                                        searchQuery = ""
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                            Button("Search") {
                                performSearch()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSearching)
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)

                        if isSearchFieldFocused && !matchingHistoryEntries.isEmpty {
                            SearchHistoryDropdownView(
                                entries: Array(matchingHistoryEntries.prefix(6)),
                                onSelect: { pastQuery in
                                    searchQuery = pastQuery
                                    isSearchFieldFocused = false
                                    performSearch(queryOverride: pastQuery)
                                },
                                onDelete: { pastQuery in
                                    searchHistory.remove(pastQuery)
                                }
                            )
                            .padding(.horizontal, 16)
                            .padding(.bottom, 8)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }

                        if isSearching {
                            Spacer()
                            ProgressView("Searching official songs...")
                            Spacer()
                        } else if searchResults.isEmpty {
                            ContentUnavailableView(
                                "Search Any Song",
                                systemImage: "magnifyingglass",
                                description: Text("Find an official song by name or artist and send it live.")
                            )
                        } else {
                            List(searchResults) { hit in
                                let alreadySent = sentKeys.contains(hit.key)
                                HStack(spacing: 12) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(Color.secondary.opacity(0.16))
                                        if let artURL = hit.artworkURL {
                                            AsyncImage(url: artURL) { phase in
                                                if let image = phase.image {
                                                    image
                                                        .resizable()
                                                        .scaledToFill()
                                                } else {
                                                    Image(systemName: "music.note")
                                                        .font(.subheadline)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                        } else {
                                            Image(systemName: "music.note")
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .frame(width: 44, height: 44)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(hit.title)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(2)
                                        HStack(spacing: 5) {
                                            if !hit.artist.isEmpty {
                                                Text(hit.artist)
                                            }
                                            if let sec = hit.durationSeconds {
                                                Text("• \(MediaTimeFormatter.format(sec))")
                                            }
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    }

                                    Spacer()

                                    if allowOptionalNoteComposer {
                                        Button {
                                            isSearchFieldFocused = false
                                            pendingComposerSentKey = hit.key
                                            composerTarget = CollabSongNoteTarget(
                                                groupID: targetGroupID,
                                                songTitle: hit.title,
                                                songArtist: hit.artist,
                                                localItem: nil,
                                                youtubeVideoID: hit.videoID,
                                                durationSeconds: hit.durationSeconds,
                                                artworkURLString: hit.artworkURL?.absoluteString
                                            )
                                        } label: {
                                            Image(systemName: "bubble.and.pencil")
                                                .font(.caption.weight(.bold))
                                                .padding(.horizontal, 9)
                                                .padding(.vertical, 6)
                                                .background(Color.secondary.opacity(0.14), in: Capsule())
                                                .foregroundStyle(.primary)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("Add with Note or GIF")
                                    }

                                    Button {
                                        isSearchFieldFocused = false
                                        sentKeys.insert(hit.key)
                                        onSendSearched(
                                            hit.title,
                                            hit.artist,
                                            hit.videoID,
                                            hit.durationSeconds,
                                            hit.artworkURL?.absoluteString
                                        )
                                    } label: {
                                        sendLabel(alreadySent: alreadySent)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(jamStyle && alreadySent)
                                }
                            }
                            .listStyle(.plain)
                            .scrollDismissesKeyboard(.interactively)
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if jamStyle && !sentKeys.isEmpty {
                    VStack(spacing: 2) {
                        Text("\(sentKeys.count) \(sentKeys.count == 1 ? "song" : "songs") added")
                            .font(.subheadline.weight(.bold))
                        Text("They play after what's already in line.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(.bar)
                }
            }
            .applyAppTheme()
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $composerTarget) { target in
                CollabSongNoteComposerSheet(target: target) { _ in
                    if let key = pendingComposerSentKey {
                        sentKeys.insert(key)
                    }
                    pendingComposerSentKey = nil
                }
            }
        }
    }

    @ViewBuilder
    private func sendLabel(alreadySent: Bool) -> some View {
        if jamStyle {
            Label(alreadySent ? "Added" : actionTitle, systemImage: alreadySent ? "checkmark" : "plus")
                .font(.subheadline.weight(.bold))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.green.opacity(alreadySent ? 0.16 : 1), in: Capsule())
                .foregroundStyle(alreadySent ? Color.green : JamStyle.onGreen)
        } else {
            Text(alreadySent ? "Sent" : actionTitle)
                .font(.caption.weight(.bold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background((alreadySent ? Color.green : Color.accentColor).opacity(0.16), in: Capsule())
                .foregroundStyle(alreadySent ? .green : Color.accentColor)
        }
    }

    private func performSearch(queryOverride: String? = nil) {
        let query = (queryOverride ?? searchQuery).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        isSearchFieldFocused = false
        searchHistory.record(query)
        isSearching = true
        Task {
            let officialHits = await TrendingArtistsService.shared.searchOfficialSongs(query: query, limit: 15)
            var rows: [SearchSongHitRow] = officialHits.map { song in
                SearchSongHitRow(
                    key: "cat:\(song.id)",
                    videoID: nil,
                    title: song.title,
                    artist: song.artistName,
                    album: song.albumName,
                    durationSeconds: song.durationSeconds,
                    artworkURL: song.artworkURL
                )
            }

            // Fallback to YouTube only when the official catalog has zero matches (e.g. unreleased/SoundCloud-only tracks).
            if rows.isEmpty {
                let rawHits = await PlaylistURLImporter.searchYouTubeTracks(query: query, limit: 10)
                var seen = Set<String>()
                rows = rawHits.compactMap { hit -> SearchSongHitRow? in
                    guard !hit.videoID.isEmpty, seen.insert(hit.videoID).inserted else { return nil }
                    return SearchSongHitRow(
                        key: "yt:\(hit.videoID)",
                        videoID: hit.videoID,
                        title: hit.title,
                        artist: hit.artist,
                        album: nil,
                        durationSeconds: hit.durationSeconds,
                        artworkURL: URL(string: "https://i.ytimg.com/vi/\(hit.videoID)/mqdefault.jpg")
                    )
                }
            }

            await MainActor.run {
                searchResults = rows
                isSearching = false
            }
        }
    }
}

/// Reusable dropdown list of recent searches with a per-item × delete button on the right.
struct SearchHistoryDropdownView: View {
    let entries: [String]
    let onSelect: (String) -> Void
    let onDelete: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element) { idx, entry in
                HStack(spacing: 10) {
                    Button {
                        onSelect(entry)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(entry)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        AppHaptics.selection()
                        onDelete(entry)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete \(entry) from search history")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)

                if idx < entries.count - 1 {
                    Divider()
                        .padding(.leading, 34)
                }
            }
        }
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 0.8)
        )
    }
}
