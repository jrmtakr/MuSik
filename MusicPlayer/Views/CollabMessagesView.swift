import MessageUI
import SwiftUI

private enum CollabComposerMediaTab: String, CaseIterable {
    case stickers = "Stickers"
    case gifs = "GIFs"
}

struct CollabMessagesView: View {
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(MediaManager.self) private var mediaManager
    @Environment(WebMediaDownloader.self) private var downloader
    @Environment(TikTokMediaService.self) private var tiktokMedia

    let isEmbeddedDarkGlass: Bool
    var initialGroupID: UUID? = nil
    var onAddSongRequested: ((UUID) -> Void)? = nil
    var onDismissParentForVideo: (() -> Void)? = nil
    var onTrackPlayed: (() -> Void)? = nil

    private enum ActiveSheet: Identifiable {
        case createGroup
        case joinGroup
        case messageComposer(GroupOutgoingSyncPayload)
        case shareFile(GroupOutgoingSyncPayload)

        var id: String {
            switch self {
            case .createGroup: return "create-group"
            case .joinGroup: return "join-group"
            case .messageComposer(let payload): return "composer-\(payload.id.uuidString)"
            case .shareFile(let payload): return "share-\(payload.id.uuidString)"
            }
        }
    }

    @State private var selectedGroupID: UUID?
    @State private var draftNote: String = ""
    @State private var selectedSticker: String? = nil
    @State private var selectedGifURL: String? = nil
    @State private var mediaTab: CollabComposerMediaTab = .stickers
    @State private var showTikTokSearch: Bool = false
    @State private var tiktokSearchQuery: String = ""
    @State private var scopedStickers: [TikTokMediaAsset]? = nil
    @State private var scopedGifs: [TikTokMediaAsset]? = nil
    @State private var scopedStatusText: String? = nil
    @State private var isSearchingScoped: Bool = false
    @State private var scopedSearchTask: Task<Void, Never>? = nil
    @State private var attachCurrentTrack: Bool = false
    @State private var activeSheet: ActiveSheet?
    @State private var copiedSyncFeedback: String?
    @FocusState private var isComposerFocused: Bool

    private var displayedStickers: [TikTokMediaAsset] {
        scopedStickers ?? tiktokMedia.defaultCatalogStickers
    }

    private var displayedGifs: [TikTokMediaAsset] {
        scopedGifs ?? tiktokMedia.defaultCatalogGifs
    }

    private var displayedMediaStatus: String? {
        scopedStatusText ?? tiktokMedia.statusText
    }

    private var isMediaLoading: Bool {
        isSearchingScoped || tiktokMedia.isRefreshing
    }

    private func runScopedMediaSearch() {
        UIApplication.shared.dismissKeyboard()
        isComposerFocused = false
        let trimmed = tiktokSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        scopedSearchTask?.cancel()
        if trimmed.isEmpty {
            scopedStickers = nil
            scopedGifs = nil
            scopedStatusText = nil
            isSearchingScoped = false
            tiktokMedia.refreshCatalog(query: "", force: true)
            return
        }
        isSearchingScoped = true
        scopedSearchTask = Task {
            let result = await tiktokMedia.searchCatalog(query: trimmed)
            guard !Task.isCancelled else { return }
            scopedStickers = result.stickers
            scopedGifs = result.gifs
            scopedStatusText = result.statusText
            isSearchingScoped = false
        }
    }

    private func clearScopedMediaSearch() {
        scopedSearchTask?.cancel()
        scopedSearchTask = nil
        tiktokSearchQuery = ""
        scopedStickers = nil
        scopedGifs = nil
        scopedStatusText = nil
        isSearchingScoped = false
    }

    private var activeGroup: GroupPlaylist? {
        if let selectedGroupID, let match = groupService.groups.first(where: { $0.id == selectedGroupID }) {
            return match
        }
        if let initialGroupID, let match = groupService.groups.first(where: { $0.id == initialGroupID }) {
            return match
        }
        return groupService.defaultMessageGroup
    }

    var body: some View {
        VStack(spacing: 0) {
            if groupService.groups.isEmpty {
                emptyNoGroupsView
            } else {
                groupSelectorBar
                    .padding(.horizontal, 18)
                    .padding(.top, 4)
                    .padding(.bottom, 10)

                if let group = activeGroup {
                    if !group.pendingOutbox.isEmpty || group.isOutOfSync || copiedSyncFeedback != nil {
                        unsentSyncBar(for: group)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 8)
                    }
                    messagesFeed(for: group)
                    Divider()
                        .overlay(isEmbeddedDarkGlass ? Color.white.opacity(0.14) : Color.secondary.opacity(0.2))
                    quickMessageComposer(for: group)
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 6)
                }
            }
        }
        .onAppear {
            if selectedGroupID == nil {
                selectedGroupID = initialGroupID ?? groupService.defaultMessageGroup?.id
            }
            _ = groupService.drainPendingSyncTokens()
            tiktokMedia.refreshIfDue()
        }
        .onDisappear {
            scopedSearchTask?.cancel()
            scopedSearchTask = nil
            tiktokMedia.clearSearch()
        }
        .onChange(of: selectedGroupID) { _, _ in
            _ = groupService.drainPendingSyncTokens()
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .createGroup:
                CreateGroupPlaylistSheet { newID in
                    selectedGroupID = newID
                }
            case .joinGroup:
                JoinGroupPlaylistSheet { joinedID in
                    selectedGroupID = joinedID
                }
            case .messageComposer(let payload):
                GroupMessageComposer(text: payload.text) { sent in
                    activeSheet = nil
                    if sent {
                        groupService.markOutgoingEventsSent(
                            payload.eventIDs,
                            for: payload.groupID,
                            clearOutOfSync: payload.includesFullSnapshot
                        )
                        copiedSyncFeedback = nil
                    }
                }
                .ignoresSafeArea()
            case .shareFile(let payload):
                GroupShareActivitySheet(items: payload.fileURL.map { [$0 as Any] } ?? [payload.text as Any]) { completed in
                    activeSheet = nil
                    if completed {
                        groupService.markOutgoingEventsSent(
                            payload.eventIDs,
                            for: payload.groupID,
                            clearOutOfSync: payload.includesFullSnapshot
                        )
                        copiedSyncFeedback = nil
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func unsentSyncBar(for group: GroupPlaylist) -> some View {
        let count = group.pendingOutbox.count
        HStack(spacing: 10) {
            if let feedback = copiedSyncFeedback, count == 0 && !group.isOutOfSync {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.green)
                Text(feedback)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.85) : .secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    copiedSyncFeedback = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.6) : .secondary)
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    AppHaptics.selection()
                    sendUnsentUpdates(for: group)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "paperplane.fill")
                            .font(.caption.weight(.bold))
                        Text(
                            count > 0
                                ? "Send \(count) unsent in Messages"
                                : "Resync in Messages"
                        )
                        .font(.caption.weight(.bold))
                        .lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                            .opacity(0.75)
                    }
                    .foregroundStyle(isEmbeddedDarkGlass ? .black : .white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(isEmbeddedDarkGlass ? Color.white : (group.isOutOfSync ? Color.orange : Color.accentColor))
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func sendUnsentUpdates(for group: GroupPlaylist) {
        let fullSnapshot = group.isOutOfSync || group.pendingOutbox.isEmpty
        guard let payload = groupService.prepareOutgoingSync(for: group.id, includeFullSnapshot: fullSnapshot) else { return }
        if payload.isLarge, payload.fileURL != nil {
            activeSheet = .shareFile(payload)
        } else if MFMessageComposeViewController.canSendText() {
            activeSheet = .messageComposer(payload)
        } else {
            UIPasteboard.general.string = payload.text
            groupService.markOutgoingEventsSent(
                payload.eventIDs,
                for: group.id,
                clearOutOfSync: payload.includesFullSnapshot
            )
            copiedSyncFeedback = "Copied sync text — paste in Messages"
        }
    }

    private var emptyNoGroupsView: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(.system(size: 42))
                .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.75) : Color.accentColor)

            Text("Collab Playlist Messages")
                .font(.title3.weight(.bold))
                .foregroundStyle(isEmbeddedDarkGlass ? .white : .primary)

            Text("Create or join a Collab Playlist to share songs with custom notes, messages, and stickers.")
                .font(.subheadline)
                .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.68) : .secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            HStack(spacing: 10) {
                Button {
                    activeSheet = .createGroup
                } label: {
                    Label("Create Collab", systemImage: "plus.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(
                            isEmbeddedDarkGlass ? Color.white : Color.accentColor,
                            in: Capsule()
                        )
                        .foregroundStyle(isEmbeddedDarkGlass ? .black : .white)
                }
                .buttonStyle(.plain)

                Button {
                    activeSheet = .joinGroup
                } label: {
                    Label("Join with Code", systemImage: "person.badge.plus")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(
                            isEmbeddedDarkGlass ? Color.white.opacity(0.16) : Color.secondary.opacity(0.16),
                            in: Capsule()
                        )
                        .foregroundStyle(isEmbeddedDarkGlass ? .white : .primary)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var groupSelectorBar: some View {
        HStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(groupService.groups) { group in
                        let isSelected = activeGroup?.id == group.id
                        Button {
                            AppHaptics.selection()
                            selectedGroupID = group.id
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(group.pendingOutbox.isEmpty ? Color.green : Color.orange)
                                    .frame(width: 7, height: 7)
                                Text(group.name)
                                    .font(.caption.weight(.bold))
                                    .lineLimit(1)
                                if !group.messages.isEmpty {
                                    Text("\(group.messages.count)")
                                        .font(.caption2.weight(.bold))
                                        .monospacedDigit()
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(
                                            (isSelected
                                             ? (isEmbeddedDarkGlass ? Color.black.opacity(0.16) : Color.white.opacity(0.24))
                                             : (isEmbeddedDarkGlass ? Color.white.opacity(0.16) : Color.secondary.opacity(0.18))),
                                            in: Capsule()
                                        )
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(
                                Capsule().fill(
                                    isSelected
                                        ? (isEmbeddedDarkGlass ? Color.white : Color.accentColor)
                                        : (isEmbeddedDarkGlass ? Color.white.opacity(0.12) : Color.secondary.opacity(0.14))
                                )
                            )
                            .foregroundStyle(
                                isSelected
                                    ? (isEmbeddedDarkGlass ? Color.black : Color.white)
                                    : (isEmbeddedDarkGlass ? Color.white.opacity(0.88) : Color.primary)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let group = activeGroup, let onAddSongRequested {
                Button {
                    onAddSongRequested(group.id)
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.title3)
                        .foregroundStyle(isEmbeddedDarkGlass ? .white : Color.accentColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add Song with Note or Sticker")
            }
        }
    }

    private func messagesFeed(for group: GroupPlaylist) -> some View {
        let msgs = group.sortedMessages
        return Group {
            if msgs.isEmpty {
                ScrollView {
                    VStack(spacing: 10) {
                        Spacer(minLength: 48)
                        Text("No Notes or Stickers Yet")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(isEmbeddedDarkGlass ? .white : .primary)
                        Text("When you add a song to \"\(group.name)\", you can attach an optional note, message, or sticker—or drop one below.")
                            .font(.caption)
                            .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.66) : .secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                        Spacer(minLength: 48)
                    }
                    .frame(maxWidth: .infinity)
                    .containerRelativeFrame(.vertical, alignment: .center)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isComposerFocused = false
                        UIApplication.shared.dismissKeyboard()
                    }
                }
                .scrollDismissesKeyboard(.interactively)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(msgs) { msg in
                                messageCard(msg, in: group)
                                    .id(msg.id)
                            }
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onAppear {
                        if let lastID = msgs.last?.id {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                    .onChange(of: msgs.count) { _, _ in
                        if let lastID = msgs.last?.id {
                            withAnimation(.easeOut(duration: 0.25)) {
                                proxy.scrollTo(lastID, anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
    }

    private func messageCard(_ msg: GroupPlaylistMessage, in group: GroupPlaylist) -> some View {
        let matchedTrack = msg.trackID.flatMap { tid in group.tracks.first(where: { $0.id == tid }) }
        let songTitle = matchedTrack?.title ?? msg.trackTitle
        let songArtist = matchedTrack?.artist ?? msg.trackArtist
        let relativeTime = Date(timeIntervalSince1970: msg.timestamp)
            .formatted(.relative(presentation: .named))
        let isMe = msg.senderID == groupService.localSenderID
        let resolvedSenderName: String = {
            if isMe { return "You" }
            if let mapped = group.memberNamesBySenderID[msg.senderID]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !mapped.isEmpty {
                return mapped
            }
            let raw = msg.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? "Friend" : raw
        }()
        let avatarSource = isMe ? groupService.userDisplayName : resolvedSenderName
        let avatarInitial = String(avatarSource.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(avatarInitial.isEmpty ? "?" : avatarInitial)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isEmbeddedDarkGlass ? .black : .white)
                    .frame(width: 24, height: 24)
                    .background(
                        Circle().fill(isEmbeddedDarkGlass ? Color.white.opacity(0.88) : Color.accentColor)
                    )

                Text(resolvedSenderName)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isEmbeddedDarkGlass ? .white : .primary)

                Spacer()

                Text(relativeTime)
                    .font(.caption2)
                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.55) : .secondary)
            }

            if let songTitle, !songTitle.isEmpty {
                Button {
                    if let matchedTrack {
                        Task {
                            let ok = await groupService.playTrack(
                                matchedTrack,
                                in: group.id,
                                downloader: downloader,
                                saveOfflineOnly: false
                            )
                            if ok {
                                if let onTrackPlayed {
                                    onTrackPlayed()
                                } else if mediaManager.currentItem?.isVideo == true {
                                    onDismissParentForVideo?()
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: matchedTrack != nil ? "play.circle.fill" : "music.note")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isEmbeddedDarkGlass ? .white : Color.accentColor)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(songTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isEmbeddedDarkGlass ? .white : .primary)
                                .lineLimit(1)
                            if let songArtist, !songArtist.isEmpty {
                                Text(songArtist)
                                    .font(.caption2)
                                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.68) : .secondary)
                                    .lineLimit(1)
                            }
                        }

                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isEmbeddedDarkGlass ? Color.white.opacity(0.10) : Color.secondary.opacity(0.10))
                    )
                }
                .buttonStyle(.plain)
                .disabled(matchedTrack == nil)
            }

            if let gifStr = msg.gifURL, !gifStr.isEmpty, let gifURL = URL(string: gifStr) {
                AnimatedTikTokImageView(url: gifURL, contentMode: .scaleAspectFill)
                    .frame(maxWidth: 230, minHeight: 118, maxHeight: 164)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(isEmbeddedDarkGlass ? Color.white.opacity(0.16) : Color.secondary.opacity(0.16), lineWidth: 1)
                    )
            }

            HStack(alignment: .center, spacing: 10) {
                if let sticker = msg.sticker, !sticker.isEmpty {
                    TikTokStickerView(rawSticker: sticker, size: 48, showCodeBadge: true)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(isEmbeddedDarkGlass ? Color.white.opacity(0.08) : Color.secondary.opacity(0.08))
                        )
                }

                if let text = msg.text, !text.isEmpty {
                    Text(text)
                        .font(.subheadline)
                        .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.95) : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isEmbeddedDarkGlass ? Color.white.opacity(0.11) : Color.secondary.opacity(0.10))
        )
    }

    private func quickMessageComposer(for group: GroupPlaylist) -> some View {
        let collapseMediaStrip = isEmbeddedDarkGlass && isComposerFocused
        return VStack(spacing: 8) {
            if !collapseMediaStrip {
            // Stickers / GIFs switcher + live refresh bar
            HStack(spacing: 7) {
                ForEach(CollabComposerMediaTab.allCases, id: \.rawValue) { tab in
                    let isTab = mediaTab == tab
                    Button {
                        AppHaptics.selection()
                        mediaTab = tab
                    } label: {
                        Text(tab == .stickers ? "Stickers" : "GIFs")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                Capsule().fill(
                                    isTab
                                        ? (isEmbeddedDarkGlass ? Color.white : Color.accentColor)
                                        : (isEmbeddedDarkGlass ? Color.white.opacity(0.10) : Color.secondary.opacity(0.12))
                                )
                            )
                            .foregroundStyle(
                                isTab
                                    ? (isEmbeddedDarkGlass ? Color.black : Color.white)
                                    : (isEmbeddedDarkGlass ? Color.white.opacity(0.82) : Color.primary)
                            )
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                if let status = displayedMediaStatus, !isMediaLoading {
                    Text(status)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.55) : .secondary)
                        .lineLimit(1)
                }

                Button {
                    AppHaptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showTikTokSearch.toggle()
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.85) : .primary)
                        .padding(6)
                        .background(
                            Circle().fill(isEmbeddedDarkGlass ? Color.white.opacity(0.12) : Color.secondary.opacity(0.14))
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Search Stickers and GIFs")

                Button {
                    AppHaptics.selection()
                    runScopedMediaSearch()
                } label: {
                    Group {
                        if isMediaLoading {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(isEmbeddedDarkGlass ? .white : Color.accentColor)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption.weight(.bold))
                        }
                    }
                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.9) : Color.accentColor)
                    .padding(6)
                    .background(
                        Circle().fill(isEmbeddedDarkGlass ? Color.white.opacity(0.12) : Color.secondary.opacity(0.14))
                    )
                }
                .buttonStyle(.plain)
                .disabled(isMediaLoading)
                .accessibilityLabel("Refresh Stickers and GIFs")
            }

            if showTikTokSearch {
                HStack(spacing: 6) {
                    HStack(spacing: 6) {
                        TextField("Search GIFs or Stickers (e.g. dance, vibe, hype)...", text: $tiktokSearchQuery)
                            .font(.caption)
                            .foregroundStyle(isEmbeddedDarkGlass ? .white : .primary)
                            .submitLabel(.search)
                            .onSubmit {
                                runScopedMediaSearch()
                            }
                        if !tiktokSearchQuery.isEmpty || scopedStickers != nil || scopedGifs != nil {
                            Button {
                                clearScopedMediaSearch()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(0.65) : .secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        Capsule().fill(isEmbeddedDarkGlass ? Color.white.opacity(0.12) : Color.secondary.opacity(0.12))
                    )

                    Button("Fetch") {
                        runScopedMediaSearch()
                    }
                    .font(.caption.weight(.bold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(isMediaLoading)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 7) {
                    if mediaTab == .stickers {
                        ForEach(displayedStickers) { asset in
                            let isSelected = selectedSticker == asset.urlString
                            Button {
                                AppHaptics.selection()
                                selectedSticker = (selectedSticker == asset.urlString) ? nil : asset.urlString
                            } label: {
                                ZStack {
                                    TikTokStickerView(rawSticker: asset.urlString, size: 38)
                                }
                                .padding(4)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(
                                        isSelected
                                            ? (isEmbeddedDarkGlass ? Color.white.opacity(0.28) : Color.accentColor.opacity(0.22))
                                            : (isEmbeddedDarkGlass ? Color.white.opacity(0.08) : Color.secondary.opacity(0.09))
                                    )
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(
                                        isSelected
                                            ? (isEmbeddedDarkGlass ? Color.white.opacity(0.88) : Color.accentColor)
                                            : .clear,
                                        lineWidth: 1.4
                                    )
                                )
                            }
                            .buttonStyle(.plain)
                        }

                        ForEach(GroupPlaylistStickerPalette.presets, id: \.code) { preset in
                            let isSelected = selectedSticker == preset.code
                            Button {
                                AppHaptics.selection()
                                selectedSticker = (selectedSticker == preset.code) ? nil : preset.code
                            } label: {
                                VStack(spacing: 2) {
                                    TikTokStickerView(rawSticker: preset.code, size: 30)
                                    Text(preset.label)
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(isEmbeddedDarkGlass ? .white.opacity(isSelected ? 1 : 0.72) : .secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(
                                        isSelected
                                            ? (isEmbeddedDarkGlass ? Color.white.opacity(0.28) : Color.accentColor.opacity(0.22))
                                            : (isEmbeddedDarkGlass ? Color.white.opacity(0.08) : Color.secondary.opacity(0.09))
                                    )
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(
                                        isSelected
                                            ? (isEmbeddedDarkGlass ? Color.white.opacity(0.88) : Color.accentColor)
                                            : .clear,
                                        lineWidth: 1.3
                                    )
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        ForEach(displayedGifs) { asset in
                            let isSelected = selectedGifURL == asset.urlString
                            Button {
                                AppHaptics.selection()
                                selectedGifURL = (selectedGifURL == asset.urlString) ? nil : asset.urlString
                            } label: {
                                Group {
                                    if let url = asset.mediaURL {
                                        AnimatedTikTokImageView(url: url, contentMode: .scaleAspectFill)
                                    } else {
                                        Color.secondary.opacity(0.2)
                                    }
                                }
                                .frame(width: 74, height: 54)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(
                                        isSelected
                                            ? (isEmbeddedDarkGlass ? Color.white : Color.accentColor)
                                            : (isEmbeddedDarkGlass ? Color.white.opacity(0.14) : Color.secondary.opacity(0.18)),
                                        lineWidth: isSelected ? 2.2 : 0.8
                                    )
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            }

            HStack(spacing: 8) {
                if let current = mediaManager.currentItem {
                    Button {
                        AppHaptics.selection()
                        attachCurrentTrack.toggle()
                    } label: {
                        Image(systemName: attachCurrentTrack ? "music.note.list" : "music.note")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(
                                attachCurrentTrack
                                    ? (isEmbeddedDarkGlass ? .black : .white)
                                    : (isEmbeddedDarkGlass ? .white.opacity(0.72) : .secondary)
                            )
                            .frame(width: 32, height: 32)
                            .background(
                                Circle().fill(
                                    attachCurrentTrack
                                        ? (isEmbeddedDarkGlass ? Color.white : Color.accentColor)
                                        : (isEmbeddedDarkGlass ? Color.white.opacity(0.12) : Color.secondary.opacity(0.14))
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Tag current song: \(current.displayTitle)")
                }

                let composerPlaceholder = (attachCurrentTrack ? mediaManager.currentItem?.displayTitle : nil)
                    .map { "Note for \($0)..." }
                    ?? "Write a message or pick a GIF/sticker..."
                TextField(composerPlaceholder, text: $draftNote)
                .font(.subheadline)
                .foregroundStyle(isEmbeddedDarkGlass ? .white : .primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    Capsule().fill(isEmbeddedDarkGlass ? Color.white.opacity(0.13) : Color.secondary.opacity(0.12))
                )
                .focused($isComposerFocused)
                .submitLabel(.send)
                .onSubmit {
                    submitComposerMessage(to: group)
                }

                let canSend = !draftNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || selectedSticker != nil
                    || selectedGifURL != nil
                Button {
                    submitComposerMessage(to: group)
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(
                            canSend
                                ? (isEmbeddedDarkGlass ? Color.white : Color.accentColor)
                                : (isEmbeddedDarkGlass ? Color.white.opacity(0.28) : Color.secondary.opacity(0.35))
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
            }
        }
    }

    private func submitComposerMessage(to group: GroupPlaylist) {
        let attached: GroupPlaylistTrack?
        if attachCurrentTrack, let current = mediaManager.currentItem {
            let currentVideoID = mediaManager.sourceVideoID(for: current)
            let normalizedCurrentTitle = current.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let activeID = groupService.activeGroupTrackID,
               let byActiveID = group.tracks.first(where: { $0.id == activeID }) {
                attached = byActiveID
            } else if let vid = currentVideoID, !vid.isEmpty,
                      let byVideoID = group.tracks.first(where: { $0.youtubeVideoID == vid }) {
                attached = byVideoID
            } else if let byTitle = group.tracks.first(where: {
                $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedCurrentTitle
            }) {
                attached = byTitle
            } else {
                attached = GroupPlaylistTrack(
                    id: UUID(),
                    title: current.displayTitle,
                    artist: (current.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                    youtubeVideoID: currentVideoID,
                    durationSeconds: current.durationSeconds,
                    addedBy: groupService.userDisplayName,
                    addedAt: Date().timeIntervalSince1970
                )
            }
        } else {
            attached = nil
        }

        groupService.sendMessage(
            text: draftNote,
            sticker: selectedSticker,
            gifURL: selectedGifURL,
            attachedTrack: attached,
            to: group.id
        )
        draftNote = ""
        selectedSticker = nil
        selectedGifURL = nil
        attachCurrentTrack = false
        AppHaptics.selection()
    }
}

struct CollabMessagesSheet: View {
    @Environment(\.dismiss) private var dismiss
    let groupID: UUID
    var onAddSongRequested: ((UUID) -> Void)? = nil
    @State private var showLocalPlayerSheet = false

    var body: some View {
        NavigationStack {
            CollabMessagesView(
                isEmbeddedDarkGlass: false,
                initialGroupID: groupID,
                onAddSongRequested: { gid in
                    dismiss()
                    onAddSongRequested?(gid)
                },
                onTrackPlayed: {
                    showLocalPlayerSheet = true
                }
            )
            .applyAppTheme()
            .navigationTitle("Collab Messages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .sheet(isPresented: $showLocalPlayerSheet) {
            NowPlayingView()
        }
        .actionFeedbackHUD()
    }
}

struct CollabSongNoteTarget: Identifiable {
    let id = UUID()
    let groupID: UUID?
    let songTitle: String
    let songArtist: String
    let localItem: MediaItem?
    let youtubeVideoID: String?
    let durationSeconds: Double?
    var artworkURLString: String? = nil
}

struct CollabSongNoteComposerSheet: View {
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(TikTokMediaService.self) private var tiktokMedia
    @Environment(\.dismiss) private var dismiss

    let target: CollabSongNoteTarget
    var onCompleted: ((UUID) -> Void)? = nil

    @State private var chosenGroupID: UUID?
    @State private var noteText: String = ""
    @State private var selectedGifURL: String? = nil
    @State private var gifSearchQuery: String = ""
    @State private var scopedGifs: [TikTokMediaAsset]? = nil
    @State private var isSearchingGifs: Bool = false
    @State private var gifSearchTask: Task<Void, Never>? = nil
    @State private var isSubmitting = false

    private var effectiveGroupID: UUID? {
        chosenGroupID ?? target.groupID ?? groupService.defaultMessageGroup?.id
    }

    private var displayedGifs: [TikTokMediaAsset] {
        scopedGifs ?? tiktokMedia.defaultCatalogGifs
    }

    private var isGifLoading: Bool {
        isSearchingGifs || tiktokMedia.isRefreshing
    }

    private func runGifSearch() {
        UIApplication.shared.dismissKeyboard()
        let trimmed = gifSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        gifSearchTask?.cancel()
        if trimmed.isEmpty {
            scopedGifs = nil
            isSearchingGifs = false
            tiktokMedia.refreshCatalog(query: "", force: true)
            return
        }
        isSearchingGifs = true
        gifSearchTask = Task {
            let result = await tiktokMedia.searchCatalog(query: trimmed)
            guard !Task.isCancelled else { return }
            scopedGifs = result.gifs
            isSearchingGifs = false
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Song") {
                    HStack(spacing: 12) {
                        if let artStr = target.artworkURLString, let artURL = URL(string: artStr) {
                            RemoteArtworkImage(url: artURL, targetSize: CGSize(width: 88, height: 88)) {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.secondary.opacity(0.16))
                                    .overlay {
                                        Image(systemName: "music.note")
                                            .foregroundStyle(.secondary)
                                    }
                            }
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text(target.songTitle)
                                .font(.headline)
                            if !target.songArtist.isEmpty {
                                Text(target.songArtist)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }

                if target.groupID == nil && groupService.groups.count > 1 {
                    Section("Collab Playlist") {
                        Picker("Send To", selection: Binding(
                            get: { effectiveGroupID ?? groupService.groups.first?.id ?? UUID() },
                            set: { chosenGroupID = $0 }
                        )) {
                            ForEach(groupService.groups) { group in
                                Text(group.name).tag(group.id)
                            }
                        }
                    }
                }

                Section {
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("Search GIFs (e.g. hype, dance, fire)...", text: $gifSearchQuery)
                                .font(.subheadline)
                                .autocorrectionDisabled()
                                .submitLabel(.search)
                                .onSubmit {
                                    runGifSearch()
                                }
                            if !gifSearchQuery.isEmpty || scopedGifs != nil {
                                Button {
                                    gifSearchTask?.cancel()
                                    gifSearchTask = nil
                                    gifSearchQuery = ""
                                    scopedGifs = nil
                                    isSearchingGifs = false
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        Button("Search") {
                            runGifSearch()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isGifLoading)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 10) {
                            ForEach(displayedGifs.prefix(18)) { gifAsset in
                                let selected = selectedGifURL == gifAsset.urlString
                                Button {
                                    AppHaptics.selection()
                                    selectedGifURL = (selectedGifURL == gifAsset.urlString) ? nil : gifAsset.urlString
                                } label: {
                                    Group {
                                        if let url = gifAsset.mediaURL {
                                            AnimatedTikTokImageView(url: url, contentMode: .scaleAspectFill)
                                        }
                                    }
                                    .frame(width: 84, height: 60)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2.2)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    HStack {
                        Text("Optional GIF")
                        Spacer()
                        Button {
                            runGifSearch()
                        } label: {
                            Label(isGifLoading ? "Searching..." : "Refresh", systemImage: "arrow.clockwise")
                                .font(.caption2.weight(.semibold))
                        }
                        .disabled(isGifLoading)
                    }
                }

                Section("Optional Note / Message") {
                    TextField("Say why you're adding this song...", text: $noteText, axis: .vertical)
                        .lineLimit(2...5)
                }

                Section {
                    let hasExtras = !noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || selectedGifURL != nil
                    Button {
                        sendAndDismiss()
                    } label: {
                        HStack {
                            Spacer()
                            Text(hasExtras ? "Add Song with Note / GIF" : "Add Song (No Note)")
                                .font(.headline)
                            Spacer()
                        }
                    }
                    .disabled(effectiveGroupID == nil || isSubmitting)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .applyAppTheme()
            .navigationTitle("Add to Collab Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { sendAndDismiss() }
                        .disabled(effectiveGroupID == nil || isSubmitting)
                }
            }
            .onAppear {
                chosenGroupID = target.groupID ?? groupService.defaultMessageGroup?.id
                tiktokMedia.refreshIfDue()
            }
            .onDisappear {
                gifSearchTask?.cancel()
                gifSearchTask = nil
                tiktokMedia.clearSearch()
            }
        }
        .presentationDetents([.medium, .large])
        .actionFeedbackHUD()
    }

    private func sendAndDismiss() {
        guard !isSubmitting, let gid = effectiveGroupID else { return }
        isSubmitting = true
        UIApplication.shared.dismissKeyboard()

        let finalNote = noteText
        let finalGif = selectedGifURL
        let completed = onCompleted
        let localItem = target.localItem
        let songTitle = target.songTitle
        let songArtist = target.songArtist
        let videoID = target.youtubeVideoID
        let durationSeconds = target.durationSeconds
        let artworkURLString = target.artworkURLString

        if let local = localItem {
            groupService.sendLocalItem(local, to: gid, note: finalNote, sticker: nil, gifURL: finalGif)
        } else {
            groupService.sendSearchedSong(
                title: songTitle,
                artist: songArtist,
                youtubeVideoID: videoID,
                durationSeconds: durationSeconds,
                artworkURLString: artworkURLString,
                to: gid,
                note: finalNote,
                sticker: nil,
                gifURL: finalGif
            )
        }
        dismiss()
        if let completed {
            Task { @MainActor in
                completed(gid)
            }
        }
    }
}
