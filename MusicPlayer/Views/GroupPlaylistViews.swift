import MessageUI
import SwiftUI
import UIKit

struct CreateGroupPlaylistSheet: View {
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(\.dismiss) private var dismiss

    var onCreated: ((UUID) -> Void)? = nil

    @State private var groupName = ""
    @State private var displayNameInput = ""
    @State private var isEditingDisplayName = false
    @State private var isCreating = false

    private var needsNameField: Bool {
        groupService.needsDisplayNameSetup || isEditingDisplayName
    }

    private var trimmedDisplayName: String {
        displayNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        if isCreating { return false }
        if needsNameField && trimmedDisplayName.isEmpty { return false }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Playlist Info") {
                    TextField("Playlist name (e.g. Late Night Vibes)", text: $groupName)

                    if needsNameField {
                        TextField("Your first name (e.g. Alex)", text: $displayNameInput)
                            .textContentType(.givenName)
                    } else {
                        HStack {
                            Text("Joining as \(groupService.userDisplayName)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text("·")
                                .foregroundStyle(.secondary)
                            Button("Edit") {
                                displayNameInput = groupService.userDisplayName
                                isEditingDisplayName = true
                            }
                            .font(.subheadline.weight(.semibold))
                            Spacer()
                        }
                    }
                }

                Section {
                    Button {
                        isCreating = true
                        if needsNameField && !trimmedDisplayName.isEmpty {
                            groupService.updateDisplayName(trimmedDisplayName, broadcast: false)
                        }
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
                            Label("Create Group Playlist", systemImage: "person.2.wave.2.fill")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(!canSubmit)
                } footer: {
                    Text("Syncs with friends directly through Messages — zero servers, zero limits. Set up the 1-time Shortcuts rule inside the playlist so incoming updates apply automatically.")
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
    @State private var displayNameInput = ""
    @State private var isEditingDisplayName = false
    @State private var isJoining = false

    private var parsedPreview: (code: String, name: String?)? {
        GroupPlaylistService.parseInviteInput(inviteInput)
    }

    private var needsNameField: Bool {
        groupService.needsDisplayNameSetup || isEditingDisplayName
    }

    private var trimmedDisplayName: String {
        displayNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        guard parsedPreview != nil, !isJoining else { return false }
        if needsNameField && trimmedDisplayName.isEmpty { return false }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Paste Code, Invite Link, or Sync Message", text: $inviteInput)
                        .textInputAutocapitalization(.never)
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

                    if needsNameField {
                        TextField("Your first name (e.g. Alex)", text: $displayNameInput)
                            .textContentType(.givenName)
                    } else {
                        HStack {
                            Text("Joining as \(groupService.userDisplayName)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text("·")
                                .foregroundStyle(.secondary)
                            Button("Edit") {
                                displayNameInput = groupService.userDisplayName
                                isEditingDisplayName = true
                            }
                            .font(.subheadline.weight(.semibold))
                            Spacer()
                        }
                    }
                } header: {
                    Text("Group Code, Link, or Sync Message")
                } footer: {
                    Text("Paste the 8-character code, invite link, or any Messages sync update (MJRM1...) from a friend.")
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
                        if needsNameField && !trimmedDisplayName.isEmpty {
                            groupService.updateDisplayName(trimmedDisplayName, broadcast: false)
                        }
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
                    .disabled(!canSubmit)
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

private struct GroupDisplayNamePromptSheet: View {
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(\.dismiss) private var dismiss

    @State private var nameInput = ""
    @FocusState private var isFocused: Bool

    private var trimmedName: String {
        nameInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Your first name (e.g. Alex)", text: $nameInput)
                        .textContentType(.givenName)
                        .focused($isFocused)
                        .submitLabel(.done)
                        .onSubmit { saveAndDismiss() }
                } header: {
                    Text("What should friends call you?")
                } footer: {
                    Text("Shown next to songs and notes you share in Group Playlists.")
                }

                Section {
                    Button {
                        saveAndDismiss()
                    } label: {
                        HStack {
                            Spacer()
                            Text("Continue")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(trimmedName.isEmpty)
                }
            }
            .applyAppTheme()
            .navigationTitle("Your Name")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Later") { dismiss() }
                }
            }
            .onAppear {
                isFocused = true
            }
        }
        .presentationDetents([.height(280), .medium])
    }

    private func saveAndDismiss() {
        guard !trimmedName.isEmpty else { return }
        groupService.updateDisplayName(trimmedName, broadcast: true)
        dismiss()
    }
}

struct GroupPlaylistDetailView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(WebMediaDownloader.self) private var downloader
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    let groupID: UUID
    @Binding var showPlayerSheet: Bool

    @State private var showAddSongsSheet = false
    @State private var showMessagesSheet = false
    @State private var pendingOpenAddSongs = false
    @State private var showShortcutsSetupSheet = false
    @State private var showDisplayNameSetupSheet = false
    @State private var pendingOutgoingPayload: GroupOutgoingSyncPayload?
    @State private var shareFileItem: GroupOutgoingSyncPayload?
    @State private var showRenameAlert = false
    @State private var renameText = ""
    @State private var showEditNicknameAlert = false
    @State private var nicknameInput = ""
    @State private var showLeaveConfirm = false
    @State private var sessionNewTrackIDs: Set<UUID> = []
    @AppStorage("groupPlaylistAutoSyncSetupDone") private var autoSyncSetupDone = false

    private var group: GroupPlaylist? {
        groupService.groups.first(where: { $0.id == groupID })
    }

    private func sendUpdate(for group: GroupPlaylist, fullSnapshot: Bool = false) {
        guard let payload = groupService.prepareOutgoingSync(for: group.id, includeFullSnapshot: fullSnapshot) else { return }
        if payload.isLarge, payload.fileURL != nil {
            shareFileItem = payload
        } else if MFMessageComposeViewController.canSendText() {
            pendingOutgoingPayload = payload
        } else {
            UIPasteboard.general.string = payload.text
            groupService.markOutgoingEventsSent(
                payload.eventIDs,
                for: group.id,
                clearOutOfSync: payload.includesFullSnapshot
            )
            mediaManager.statusMessage = "Copied sync message — paste it in your group chat"
        }
    }

    private func newTracksSummary(for newTracks: [GroupPlaylistTrack], in group: GroupPlaylist) -> String {
        let count = newTracks.count
        let noun = count == 1 ? "new song" : "new songs"
        var uniqueAdders: [String] = []
        var seen: Set<String> = []
        for track in newTracks {
            let resolved = groupService.resolvedAdder(for: track, in: group).label
            let key = resolved.lowercased()
            if seen.insert(key).inserted {
                uniqueAdders.append(resolved)
            }
        }
        if uniqueAdders.isEmpty {
            return "\(count) \(noun)"
        } else if uniqueAdders.count == 1 {
            return "\(count) \(noun) from \(uniqueAdders[0])"
        } else if uniqueAdders.count == 2 {
            return "\(count) \(noun) from \(uniqueAdders[0]) & \(uniqueAdders[1])"
        } else {
            return "\(count) \(noun) from \(uniqueAdders[0]) & \(uniqueAdders.count - 1) others"
        }
    }

    private static func compactRelativeTime(from timestamp: TimeInterval) -> String {
        guard timestamp > 0 else { return "" }
        let date = Date(timeIntervalSince1970: timestamp)
        let now = Date()
        let delta = max(0, now.timeIntervalSince(date))
        if delta < 60 { return "Just now" }
        if delta < 3600 { return "\(Int(delta / 60))m ago" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        if delta < 86400 { return "\(Int(delta / 3600))h ago" }
        if delta < 7 * 86400 { return "\(Int(delta / 86400))d ago" }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    var body: some View {
        @Bindable var groupService = groupService

        Group {
            if let group {
                let orderedTracks = groupService.orderedTracks(for: group)
                let sessionNewTracks = orderedTracks.filter { sessionNewTrackIDs.contains($0.id) }
                let unsentCount = group.pendingOutbox.count
                let badgeColor: Color = group.isOutOfSync ? .orange : (unsentCount > 0 ? .blue : .green)
                let badgeText: String = group.isOutOfSync
                    ? "Out of Sync"
                    : (unsentCount > 0 ? "\(unsentCount) Unsent" : "Messages Sync")

                List {
                    if !sessionNewTracks.isEmpty {
                        Section {
                            HStack(spacing: 10) {
                                Image(systemName: "sparkles")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(.green)

                                Text(newTracksSummary(for: sessionNewTracks, in: group))
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(2)

                                Spacer(minLength: 4)

                                Button {
                                    if let firstNew = sessionNewTracks.first {
                                        Task {
                                            let played = await groupService.playTrack(
                                                firstNew,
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
                                    Text("Play New")
                                        .font(.caption.weight(.bold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color.green, in: Capsule())
                                        .foregroundStyle(.white)
                                }
                                .buttonStyle(.plain)

                                Button {
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        sessionNewTrackIDs = []
                                    }
                                    groupService.markGroupViewed(id: group.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 24, height: 24)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Dismiss new songs banner")
                            }
                            .padding(.vertical, 2)
                        }
                        .listRowBackground(Color.green.opacity(0.12))
                    }

                    Section {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(spacing: 8) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(badgeColor)
                                        .frame(width: 8, height: 8)
                                    Text(badgeText)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(badgeColor)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(badgeColor.opacity(0.14), in: Capsule())

                                if !group.knownMembers.isEmpty {
                                    Text("\(group.knownMembers.count) \(group.knownMembers.count == 1 ? "member" : "members")")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Button {
                                    UIPasteboard.general.string = group.formattedCode
                                    mediaManager.statusMessage = "Copied \(group.formattedCode)"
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

                            if unsentCount > 0 || group.isOutOfSync {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(
                                        group.isOutOfSync
                                            ? "A friend's update arrived out of order. Tap Send Full Sync to share this playlist in Messages so everyone matches."
                                            : "Not shared with friends yet (\(unsentCount) unsent \(unsentCount == 1 ? "update" : "updates")). Tap Send to share this update in Messages."
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)

                                    HStack(spacing: 8) {
                                        Button {
                                            sendUpdate(for: group, fullSnapshot: group.isOutOfSync)
                                        } label: {
                                            Label(
                                                group.isOutOfSync ? "Send Full Sync in Messages" : "Send to Group in Messages",
                                                systemImage: "message.fill"
                                            )
                                            .font(.caption.weight(.bold))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 4)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(group.isOutOfSync ? .orange : .green)
                                    }

                                    if !autoSyncSetupDone {
                                        Button {
                                            showShortcutsSetupSheet = true
                                        } label: {
                                            HStack(alignment: .top, spacing: 5) {
                                                Image(systemName: "bolt.horizontal.circle")
                                                    .padding(.top, 1)
                                                Text("Haven't set up Auto-Sync yet? Complete the 1-time Auto-Sync setup so friends' updates appear automatically.")
                                                    .multilineTextAlignment(.leading)
                                            }
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(10)
                                .background(badgeColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }

                            HStack(spacing: 10) {
                                Button {
                                    if let first = orderedTracks.first {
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
                                .disabled(orderedTracks.isEmpty)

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

                            HStack(spacing: 8) {
                                Button {
                                    sendUpdate(for: group, fullSnapshot: true)
                                } label: {
                                    Label("Share Sync", systemImage: "message.badge.waveform")
                                        .font(.caption.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 2)
                                }
                                .buttonStyle(.bordered)

                                Button {
                                    showShortcutsSetupSheet = true
                                } label: {
                                    Label("Auto-Sync", systemImage: "bolt.horizontal.circle")
                                        .font(.caption.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 2)
                                }
                                .buttonStyle(.bordered)

                                Button {
                                    showMessagesSheet = true
                                } label: {
                                    HStack(spacing: 4) {
                                        Label("Notes", systemImage: "bubble.left.and.bubble.right")
                                            .font(.caption.weight(.semibold))
                                        if !group.messages.isEmpty {
                                            Text("\(group.messages.count)")
                                                .font(.caption2.weight(.bold).monospacedDigit())
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.accentColor.opacity(0.2), in: Capsule())
                                        }
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 2)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    Section {
                        ForEach(orderedTracks) { track in
                            groupTrackRow(track, in: group)
                        }
                        .onDelete { offsets in
                            let victims = offsets.compactMap { orderedTracks.indices.contains($0) ? orderedTracks[$0] : nil }
                            for track in victims {
                                groupService.removeTrack(track.id, from: group.id)
                            }
                        }
                    } header: {
                        HStack {
                            Text("Songs (\(orderedTracks.count))")
                            Spacer()
                            Menu {
                                Picker("Sort Order", selection: $groupService.trackSortOrder) {
                                    Label("Most Recent", systemImage: "clock")
                                        .tag(GroupPlaylistService.GroupTrackSortOrder.mostRecent)
                                    Label("Playlist Order", systemImage: "list.number")
                                        .tag(GroupPlaylistService.GroupTrackSortOrder.playlistOrder)
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.up.arrow.down")
                                        .font(.caption2.weight(.semibold))
                                    Text(groupService.trackSortOrder == .mostRecent ? "Most Recent" : "Playlist Order")
                                        .font(.caption2.weight(.semibold))
                                }
                                .textCase(nil)
                                .foregroundStyle(Color.accentColor)
                            }
                        }
                    } footer: {
                        if orderedTracks.isEmpty {
                            VStack(spacing: 6) {
                                Text("No songs added yet.")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text("Tap \"Add Songs\" above to add a song from your library or search online, then tap Send to share the update in Messages.")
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
                                sendUpdate(for: group, fullSnapshot: true)
                            } label: {
                                Label("Send Full Playlist Sync", systemImage: "message.fill")
                            }

                            Button {
                                if let clip = UIPasteboard.general.string {
                                    let res = groupService.ingestSyncText(clip)
                                    mediaManager.statusMessage = res.appliedCount > 0
                                        ? "Applied update from clipboard!"
                                        : "No MuseJRM sync code found in clipboard."
                                }
                            } label: {
                                Label("Paste Update from Messages", systemImage: "doc.on.clipboard")
                            }

                            Button {
                                showShortcutsSetupSheet = true
                            } label: {
                                Label("Auto-Sync Shortcuts Setup", systemImage: "bolt.horizontal.circle")
                            }

                            Divider()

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
                                mediaManager.statusMessage = "Copied code \(group.formattedCode)"
                            } label: {
                                Label("Copy Share Code", systemImage: "doc.on.doc")
                            }

                            Button {
                                UIPasteboard.general.string = group.inviteLinkString
                                mediaManager.statusMessage = "Copied invite link"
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
        .sheet(isPresented: $showMessagesSheet, onDismiss: {
            if pendingOpenAddSongs {
                pendingOpenAddSongs = false
                showAddSongsSheet = true
            }
        }) {
            CollabMessagesSheet(groupID: groupID) { _ in
                pendingOpenAddSongs = true
            }
        }
        .sheet(isPresented: $showShortcutsSetupSheet) {
            GroupShortcutsSetupSheet()
        }
        .sheet(isPresented: $showDisplayNameSetupSheet) {
            GroupDisplayNamePromptSheet()
        }
        .sheet(item: $pendingOutgoingPayload) { payload in
            GroupMessageComposer(text: payload.text) { sent in
                pendingOutgoingPayload = nil
                if sent {
                    groupService.markOutgoingEventsSent(
                        payload.eventIDs,
                        for: payload.groupID,
                        clearOutOfSync: payload.includesFullSnapshot
                    )
                    mediaManager.statusMessage = "Sent update to group!"
                }
            }
            .ignoresSafeArea()
        }
        .sheet(item: $shareFileItem) { payload in
            GroupShareActivitySheet(items: payload.fileURL.map { [$0 as Any] } ?? [payload.text as Any]) { completed in
                shareFileItem = nil
                if completed {
                    groupService.markOutgoingEventsSent(
                        payload.eventIDs,
                        for: payload.groupID,
                        clearOutOfSync: payload.includesFullSnapshot
                    )
                    mediaManager.statusMessage = "Shared full playlist sync!"
                }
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
            TextField("Your first name (e.g. Alex)", text: $nicknameInput)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let cleaned = nicknameInput.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    groupService.updateDisplayName(cleaned, broadcast: true)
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
            if let group {
                sessionNewTrackIDs = Set(group.unseenTrackIDs)
            }
            if groupService.needsDisplayNameSetup {
                showDisplayNameSetupSheet = true
            }
        }
        .onDisappear {
            groupService.markGroupViewed(id: groupID)
            groupService.stopObservingGroup()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                groupService.markGroupViewed(id: groupID)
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
        let exactUpload = SongEntryMenuButton.exactYouTubeUpload(
            videoID: track.youtubeVideoID,
            title: track.title,
            artist: track.artist,
            durationSeconds: track.durationSeconds,
            artworkURLString: track.artworkURLString
        )
        TrendingArtistsService.shared.queueCatalogTrack(
            title: track.title,
            artist: track.artist,
            playNext: playNext,
            downloader: downloader,
            expectedDurationSeconds: track.durationSeconds,
            exactUpload: exactUpload
        )
    }

    private func groupTrackRow(_ track: GroupPlaylistTrack, in group: GroupPlaylist) -> some View {
        let localMatch = groupService.matchingLocalItem(for: track)
        let isActive = groupService.activeGroupID == group.id && groupService.activeGroupTrackID == track.id
        let isResolving = groupService.resolvingTrackID == track.id
        let isNew = sessionNewTrackIDs.contains(track.id)
        let adder = groupService.resolvedAdder(for: track, in: group)
        let relativeAdded = Self.compactRelativeTime(from: track.addedAt)

        return HStack(spacing: 12) {
            Button {
                Task {
                    let ok = await groupService.playTrack(
                        track,
                        in: group.id,
                        downloader: downloader,
                        saveOfflineOnly: false
                    )
                    if ok {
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
                        HStack(spacing: 6) {
                            Text(track.title)
                                .font(.subheadline.weight(isActive ? .bold : .semibold))
                                .foregroundStyle(isActive ? Color.accentColor : .primary)
                                .lineLimit(1)

                            if isNew {
                                Text("NEW")
                                    .font(.system(size: 9, weight: .heavy))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Color.green, in: Capsule())
                            }
                        }

                        if !track.artist.isEmpty || track.formattedDuration != nil {
                            HStack(spacing: 5) {
                                if !track.artist.isEmpty {
                                    Text(track.artist)
                                        .lineLimit(1)
                                }
                                if !track.artist.isEmpty && track.formattedDuration != nil {
                                    Text("•")
                                }
                                if let dur = track.formattedDuration {
                                    Text(dur)
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }

                        HStack(spacing: 4) {
                            Text("Added by \(adder.label)")
                                .lineLimit(1)
                            if !relativeAdded.isEmpty {
                                Text("· \(relativeAdded)")
                                    .lineLimit(1)
                            }
                        }
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(adder.isYou ? Color.accentColor : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (adder.isYou ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.10)),
                            in: Capsule()
                        )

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
                videoID: track.youtubeVideoID,
                artworkURLString: track.artworkURLString,
                excludeGroupID: group.id,
                onPlay: {
                    Task {
                        let ok = await groupService.playTrack(track, in: group.id, downloader: downloader, saveOfflineOnly: false)
                        if ok {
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
                    if ok {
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
            actionTitle: "Add",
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
    @Environment(GroupPlaylistService.self) private var groupService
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

    private struct ExistingGroupTrackIndex {
        let videoIDs: Set<String>
        let signatures: Set<String>

        func contains(title: String, artist: String, videoID: String?) -> Bool {
            if let vid = videoID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !vid.isEmpty,
               videoIDs.contains(vid) {
                return true
            }
            let sig = CollaborativeAddSongsSheet.normalizedTrackSignature(title: title, artist: artist)
            return !sig.isEmpty && signatures.contains(sig)
        }
    }

    @State private var sourceTab: GroupAddSourceTab = .library
    @State private var libraryFilter = ""
    @State private var searchQuery = ""
    @State private var searchResults: [SearchSongHitRow] = []
    @State private var isSearching = false
    @State private var hasSearched = false
    @State private var lastSearchedQuery = ""
    @State private var searchTask: Task<Void, Never>?
    @State private var sentKeys: Set<String> = []
    @State private var composerTarget: CollabSongNoteTarget?
    @State private var pendingComposerSentKey: String?
    @State private var searchHistory = SongSearchHistoryStore.shared
    @FocusState private var isSearchFieldFocused: Bool

    private var existingGroupTrackIndex: ExistingGroupTrackIndex? {
        guard let targetGroupID,
              let group = groupService.groups.first(where: { $0.id == targetGroupID }) else {
            return nil
        }
        var vids: Set<String> = []
        var sigs: Set<String> = []
        for track in group.tracks {
            if let vid = track.youtubeVideoID?.trimmingCharacters(in: .whitespacesAndNewlines), !vid.isEmpty {
                vids.insert(vid)
            }
            let sig = Self.normalizedTrackSignature(title: track.title, artist: track.artist)
            if !sig.isEmpty {
                sigs.insert(sig)
            }
        }
        return ExistingGroupTrackIndex(videoIDs: vids, signatures: sigs)
    }

    private static func normalizedTrackComponent(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func normalizedTrackSignature(title: String, artist: String) -> String {
        let cleanTitle = normalizedTrackComponent(title)
        guard !cleanTitle.isEmpty else { return "" }
        let cleanArtist = normalizedTrackComponent(artist)
        return "\(cleanTitle)|\(cleanArtist)"
    }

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
        let existingIndex = existingGroupTrackIndex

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
                                description: Text("Switch to \"Search Songs\" above to find and add any song directly.")
                            )
                        } else {
                            ForEach(filteredLibraryItems) { item in
                                let itemVideoID = mediaManager.sourceVideoID(for: item)
                                let alreadySent = sentKeys.contains(item.relativePath) ||
                                    (existingIndex?.contains(
                                        title: item.displayTitle,
                                        artist: item.artist ?? "",
                                        videoID: itemVideoID
                                    ) ?? false)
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
                                                youtubeVideoID: itemVideoID,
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
                                        .disabled(alreadySent)
                                        .opacity(alreadySent ? 0.35 : 1)
                                        .accessibilityLabel("Add with Note or GIF")
                                    }

                                    Button {
                                        sentKeys.insert(item.relativePath)
                                        onSendLocal(item)
                                    } label: {
                                        sendLabel(alreadySent: alreadySent)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(alreadySent)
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
                                        searchTask?.cancel()
                                        searchTask = nil
                                        isSearching = false
                                        hasSearched = false
                                        searchResults = []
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
                            .disabled(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).count < 2)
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
                        } else if searchResults.isEmpty && hasSearched {
                            ContentUnavailableView(
                                "No results found",
                                systemImage: "music.note.list",
                                description: Text("No songs matched \"\(lastSearchedQuery)\". Try a different title or artist.")
                            )
                        } else if searchResults.isEmpty {
                            ContentUnavailableView(
                                "Search Any Song",
                                systemImage: "magnifyingglass",
                                description: Text(
                                    jamStyle
                                        ? "Find an official song by name or artist and add it to the Jam."
                                        : "Find an official song by name or artist to add to this playlist."
                                )
                            )
                        } else {
                            List(searchResults) { hit in
                                let alreadySent = sentKeys.contains(hit.key) ||
                                    (existingIndex?.contains(
                                        title: hit.title,
                                        artist: hit.artist,
                                        videoID: hit.videoID
                                    ) ?? false)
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
                                        .disabled(alreadySent)
                                        .opacity(alreadySent ? 0.35 : 1)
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
                                    .disabled(alreadySent)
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
                } else if !jamStyle && targetGroupID != nil && !sentKeys.isEmpty {
                    VStack(spacing: 2) {
                        Text("\(sentKeys.count) \(sentKeys.count == 1 ? "song" : "songs") added to playlist")
                            .font(.subheadline.weight(.bold))
                        Text("Tap Done, then tap Send to share this update in Messages.")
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
            .onChange(of: searchQuery) { _, newValue in
                if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    searchTask?.cancel()
                    searchTask = nil
                    isSearching = false
                    hasSearched = false
                    searchResults = []
                }
            }
            .onDisappear {
                searchTask?.cancel()
                searchTask = nil
            }
        }
        .actionFeedbackHUD()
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
            Text(alreadySent ? (targetGroupID != nil ? "Added" : "Sent") : actionTitle)
                .font(.caption.weight(.bold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background((alreadySent ? Color.green : Color.accentColor).opacity(0.16), in: Capsule())
                .foregroundStyle(alreadySent ? .green : Color.accentColor)
        }
    }

    private func performSearch(queryOverride: String? = nil) {
        let query = (queryOverride ?? searchQuery).trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2 else { return }
        searchTask?.cancel()
        isSearchFieldFocused = false
        searchHistory.record(query)
        lastSearchedQuery = query
        isSearching = true
        searchTask = Task {
            let officialHits = await TrendingArtistsService.shared.searchOfficialSongs(query: query, limit: 15)
            guard !Task.isCancelled else { return }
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
                guard !Task.isCancelled else { return }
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

            guard !Task.isCancelled else { return }
            await MainActor.run {
                searchResults = rows
                hasSearched = true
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
                            .frame(minWidth: 40, minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete \(entry) from search history")
                }
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .padding(.vertical, 4)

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

struct GroupMessageComposer: UIViewControllerRepresentable {
    let text: String
    let onDone: (_ sent: Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    func makeUIViewController(context: Context) -> MFMessageComposeViewController {
        let controller = MFMessageComposeViewController()
        controller.body = text
        controller.messageComposeDelegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: MFMessageComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMessageComposeViewControllerDelegate {
        let onDone: (Bool) -> Void
        init(onDone: @escaping (Bool) -> Void) { self.onDone = onDone }

        func messageComposeViewController(
            _ controller: MFMessageComposeViewController,
            didFinishWith result: MessageComposeResult
        ) {
            onDone(result == .sent)
        }
    }
}

struct GroupShareActivitySheet: UIViewControllerRepresentable {
    let items: [Any]
    let onDone: (_ completed: Bool) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.completionWithItemsHandler = { _, completed, _, _ in
            Task { @MainActor in
                onDone(completed)
            }
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct GroupShortcutsSetupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var copiedTrigger = false
    @AppStorage("groupPlaylistAutoSyncSetupDone") private var autoSyncSetupDone = false

    private let steps: [(number: String, title: String, detail: String)] = [
        ("1", "Open Apple Shortcuts → Automation", "Tap the + button in the top-right corner and choose Message."),
        ("2", "Set Message Contains to MJRM1.", "Leave Sender blank (iOS only triggers on group chats when Sender is blank). Select Run Immediately and turn Notify When Run OFF so updates run silently."),
        ("3", "Add MuseJRM's Action", "Tap New Blank Automation (iOS 17) or Create New Shortcut (iOS 18) → Add Action → search MuseJRM → choose \"Import Group Playlist Update\"."),
        ("4", "Pass Shortcut Input", "Tap the Message Text parameter, then tap the \"Shortcut Input\" pill in the bar right above the keyboard → tap Done. Every future sync text updates your Group Playlist automatically!")
    ]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Zero Servers, Zero Limits", systemImage: "bolt.horizontal.circle.fill")
                            .font(.headline)
                            .foregroundStyle(.green)
                        Text("Group Playlists sync directly through Messages. Set up this 30-second rule once and incoming song updates apply silently in the background — even with your phone locked.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }

                Section("One-Time Setup") {
                    ForEach(steps, id: \.number) { step in
                        HStack(alignment: .top, spacing: 12) {
                            Text(step.number)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 24, height: 24)
                                .background(Color.green, in: Circle())
                            VStack(alignment: .leading, spacing: 3) {
                                Text(step.title)
                                    .font(.subheadline.weight(.semibold))
                                Text(step.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }

                Section {
                    Button {
                        UIPasteboard.general.string = GroupSyncCodec.prefix
                        copiedTrigger = true
                    } label: {
                        HStack {
                            Label(copiedTrigger ? "Copied \"MJRM1.\"" : "Copy Trigger Text (MJRM1.)", systemImage: copiedTrigger ? "checkmark.circle.fill" : "doc.on.doc")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .tint(copiedTrigger ? .green : .accentColor)

                    Button {
                        if let url = URL(string: "shortcuts://") {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        HStack {
                            Label("Open Shortcuts App", systemImage: "arrow.up.forward.app")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }

                    Button {
                        autoSyncSetupDone = true
                        dismiss()
                    } label: {
                        HStack {
                            Label(autoSyncSetupDone ? "Auto-Sync Marked Set Up" : "I've Set It Up", systemImage: "checkmark.seal.fill")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .tint(.green)
                } footer: {
                    Text("Friends who haven't set up the rule yet can still tap Paste Update inside the Group Playlist anytime.")
                }
            }
            .applyAppTheme()
            .navigationTitle("Auto-Sync Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
