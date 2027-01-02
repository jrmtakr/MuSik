import SwiftUI
import UIKit

struct PartyQueueDetailView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(PartyQueueService.self) private var partyService
    @Environment(WebMediaDownloader.self) private var downloader
    @Environment(\.dismiss) private var dismiss

    let partyID: UUID
    @Binding var showPlayerSheet: Bool

    @State private var showAddMusic = false
    @State private var showInvite = false
    @State private var showReconnect = false
    @State private var isInlineComposerPresented = false
    @State private var isReconnectComposerPresented = false
    @State private var pendingDismissReconnect = false
    @State private var showRenameAlert = false
    @State private var renameText = ""
    @State private var showEditNicknameAlert = false
    @State private var nicknameInput = ""
    @State private var showLeaveConfirm = false
    @State private var isPlayerVisible = true

    private var party: PartyQueueSession? {
        partyService.parties.first(where: { $0.id == partyID })
    }

    private var isHost: Bool { partyService.isHost(of: partyID) }
    private var canControl: Bool { partyService.canControlPlayback(in: partyID) }
    private var friends: Int { partyService.reachedFriends(in: partyID) }
    private var isViewingInactiveJam: Bool {
        partyService.activePartyID != nil && partyService.activePartyID != partyID
    }
    /// A guest who was in before but reaches nobody now.
    private var isCutOff: Bool { !isHost && !isViewingInactiveJam && friends == 0 }
    private var endedDescription: String {
        if party?.kickedSenderIDs?.contains(partyService.localSenderID) == true {
            return "You were removed from this Jam by the host."
        }
        return "The host ended this Jam session."
    }

    var body: some View {
        Group {
            if let party, party.isEnded != true {
                if partyService.isStillJoining(party) || isInlineComposerPresented {
                    VStack(spacing: 0) {
                        if isViewingInactiveJam {
                            switchToJamRow(party)
                                .padding(.horizontal, 16)
                                .padding(.top, 12)
                        }
                        JamConnectView(party: party, isComposerPresented: $isInlineComposerPresented)
                    }
                    .background(Color(.systemGroupedBackground))
                    .navigationTitle("Join \(party.name)")
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { menu(party) } }
                } else {
                    jam(party)
                }
            } else {
                ContentUnavailableView(
                    "Jam Ended",
                    systemImage: "dot.radiowaves.left.and.right",
                    description: Text(endedDescription)
                )
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .applyAppTheme()
        .tint(.green)
        .songMenuHost(showPlayerSheet: $showPlayerSheet)
        .sheet(isPresented: $showAddMusic) { addMusicSheet }
        .sheet(isPresented: $showInvite) {
            if let party { JamInviteSheet(party: party) }
        }
        .sheet(isPresented: $showReconnect, onDismiss: {
            isReconnectComposerPresented = false
            pendingDismissReconnect = false
        }) {
            if let party {
                NavigationStack {
                    JamConnectView(party: party, isComposerPresented: $isReconnectComposerPresented)
                        .navigationTitle("Reconnect")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close") { showReconnect = false }
                            }
                        }
                }
            }
        }
        .onChange(of: friends) { _, now in
            if now > 0 && showReconnect {
                if isReconnectComposerPresented {
                    pendingDismissReconnect = true
                } else {
                    showReconnect = false
                }
            }
        }
        .onChange(of: isReconnectComposerPresented) { _, presented in
            if !presented && (pendingDismissReconnect || friends > 0) && showReconnect {
                pendingDismissReconnect = false
                showReconnect = false
            }
        }
        .alert("Rename Jam", isPresented: $showRenameAlert) {
            TextField("Jam name", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Save") { partyService.renameParty(id: partyID, to: renameText) }
        }
        .alert("Your Display Name", isPresented: $showEditNicknameAlert) {
            TextField("Your name", text: $nicknameInput)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let cleaned = nicknameInput.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    groupService.userDisplayName = cleaned
                    partyService.updateLocalDisplayName(cleaned)
                }
            }
        }
        .confirmationDialog(
            isHost ? "End Jam \"\(party?.name ?? "Jam")\"?" : "Leave \"\(party?.name ?? "Jam")\"?",
            isPresented: $showLeaveConfirm,
            titleVisibility: .visible
        ) {
            if isHost {
                Button("End Jam for Everyone", role: .destructive) {
                    partyService.endJamForEveryone(id: partyID)
                    dismiss()
                }
            } else {
                Button("Leave Jam", role: .destructive) {
                    partyService.leaveParty(id: partyID)
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onAppear {
            if party?.isEnded != true,
               partyService.activePartyID == nil || partyService.activePartyID == partyID {
                partyService.activePartyID = partyID
            }
            partyService.startObservingParty(id: partyID)
        }
    }

    // MARK: - Layout

    private func jam(_ party: PartyQueueSession) -> some View {
        let entry = party.nowPlayingEntry
        let art = artworkItem(party)

        return List {
            Group {
                if isViewingInactiveJam {
                    switchToJamRow(party)
                } else if isCutOff {
                    reconnectRow
                }
                playerSection(party, art: art)
                    .onGeometryChange(for: Bool.self) { $0.frame(in: .global).maxY > 220 } action: { isPlayerVisible = $0 }
                    .onDisappear { isPlayerVisible = false }
                friendsRow(party)
                upNextSection(party)
                peopleSection(party)
                if !party.playedHistory.isEmpty { historySection(party) }
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 0)
        .background { backdrop(entry: entry, art: art) }
        .refreshable { await partyService.refreshParty(id: party.id) }
        .safeAreaInset(edge: .bottom) {
            if hasSong(party), !isPlayerVisible {
                miniBar(party, art: art)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: isPlayerVisible)
        .navigationTitle(party.name)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(party.name)
                        .font(.headline)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Circle()
                            .fill(isViewingInactiveJam ? Color.secondary : (isCutOff ? Color.orange : .green))
                            .frame(width: 7, height: 7)
                        Text(statusText)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            ToolbarItem(placement: .topBarTrailing) { menu(party) }
        }
    }

    private var statusText: String {
        if isViewingInactiveJam { return "Another Jam is active" }
        if isCutOff { return "Reconnecting..." }
        if friends == 0 { return "Live, just you so far" }
        return "Live with \(friends) \(friends == 1 ? "friend" : "friends")"
    }

    /// The cover, blurred, colors the top of the screen.
    private func backdrop(entry: PartyQueueEntry?, art: MediaItem?) -> some View {
        GeometryReader { proxy in
            if entry != nil {
                ZStack {
                    JamArtwork(entry: entry, item: art, cornerRadius: 0)
                        .frame(width: proxy.size.width, height: proxy.size.width)
                        .scaleEffect(1.5)
                        .blur(radius: 50)
                        .opacity(isPlayerVisible ? 0.5 : 0.12)
                    Color(.systemBackground)
                        .opacity(0.45)
                }
                .mask { LinearGradient(colors: [.black, .black, .clear], startPoint: .top, endPoint: .bottom) }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    // MARK: - Player

    private func hasSong(_ party: PartyQueueSession) -> Bool {
        party.nowPlayingEntry != nil || party.livePlayback != nil
    }

    private func title(_ party: PartyQueueSession) -> String {
        party.livePlayback?.title ?? party.nowPlayingEntry?.title ?? ""
    }

    private func artist(_ party: PartyQueueSession) -> String {
        party.livePlayback?.artist ?? party.nowPlayingEntry?.artist ?? ""
    }

    private func isPlaying(_ party: PartyQueueSession) -> Bool {
        party.livePlayback?.isPlaying ?? (isHost && mediaManager.isPlaying)
    }

    private func artworkItem(_ party: PartyQueueSession) -> MediaItem? {
        if let current = mediaManager.currentItem, current.displayTitle == title(party) { return current }
        return party.nowPlayingEntry.flatMap { partyService.matchingLocalItem(for: $0) }
    }

    @ViewBuilder
    private func playerSection(_ party: PartyQueueSession, art: MediaItem?) -> some View {
        let canOpenJamPlayer = mediaManager.isPlayingJam && mediaManager.currentItem != nil
        if hasSong(party) {
            VStack(spacing: 14) {
                Button {
                    if canOpenJamPlayer { showPlayerSheet = true }
                } label: {
                    JamArtwork(entry: party.nowPlayingEntry, item: art, cornerRadius: 18, targetSize: CGSize(width: 300, height: 300))
                        .frame(maxWidth: 272)
                        .shadow(color: .black.opacity(0.35), radius: 18, y: 10)
                        .overlay {
                            if let entry = party.nowPlayingEntry, partyService.resolvingEntryID == entry.id {
                                ProgressView().controlSize(.large).tint(.white)
                            }
                        }
                }
                .disabled(!canOpenJamPlayer)
                .accessibilityLabel("Open the full player")

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title(party))
                            .font(.title2.weight(.bold))
                            .lineLimit(2)
                        Text(artist(party))
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if let entry = party.nowPlayingEntry {
                        HStack(spacing: 6) {
                            JamAvatar(id: entry.queuedBySenderID, name: entry.queuedBy, size: 20)
                            Text("Added by \(entry.queuedBy)")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .layoutPriority(-1)
                    }
                }

                JamScrubber(state: party.livePlayback, isHost: isHost, canSeek: canControl) { target in
                    Task { await partyService.seekJam(to: target, in: party.id) }
                }

                if canControl {
                    controls(party)
                } else if party.nowPlayingEntry != nil || party.livePlayback != nil {
                    HStack {
                        Text("Only the host picks what plays")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Sync") {
                            Task { await partyService.syncGuestToHost(in: party.id) }
                        }
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.bordered)
                    }
                }

                addMusicButton
            }
            .buttonStyle(.plain)
        } else {
            VStack(spacing: 14) {
                JamArtwork(entry: party.upNext.first, item: party.upNext.first.flatMap { partyService.matchingLocalItem(for: $0) }, cornerRadius: 18)
                    .frame(maxWidth: 272)
                VStack(spacing: 4) {
                    Text(party.upNext.isEmpty ? "Pick the first song" : "Ready to play")
                        .font(.title2.weight(.bold))
                    Text(party.upNext.isEmpty ? "It starts playing for everyone here." : songCount(party.upNext.count) + " in line")
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
                if !party.upNext.isEmpty, canControl {
                    Button { advance(party) } label: { JamBigButton(title: "Start Jam", systemImage: "play.fill") }
                    Button { showAddMusic = true } label: { JamSmallButton(title: "Add music", systemImage: "plus") }
                } else {
                    addMusicButton
                    HStack(spacing: 10) {
                        Button { blend(party) } label: { JamSmallButton(title: "Blend favorites", systemImage: "sparkles") }
                        Button { showInvite = true } label: { JamSmallButton(title: "Invite friends", systemImage: "person.badge.plus") }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .buttonStyle(.plain)
        }
    }

    private func controls(_ party: PartyQueueSession) -> some View {
        HStack(spacing: 40) {
            Button {
                Task { await partyService.seekJam(to: 0, in: party.id) }
            } label: {
                Image(systemName: "backward.end.fill").font(.title).frame(width: 48, height: 48)
            }
            .accessibilityLabel("Back to the start")

            Button {
                Task { await partyService.toggleJamPlayPause(in: party.id, downloader: downloader) }
            } label: {
                Image(systemName: isPlaying(party) ? "pause.fill" : "play.fill")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(JamStyle.onGreen)
                    .frame(width: 68, height: 68)
                    .background(Color.green, in: Circle())
            }
            .accessibilityLabel(isPlaying(party) ? "Pause" : "Play")

            Button { advance(party) } label: {
                Image(systemName: "forward.end.fill").font(.title).frame(width: 48, height: 48)
            }
            .disabled(party.upNext.isEmpty)
            .opacity(party.upNext.isEmpty ? 0.35 : 1)
            .accessibilityLabel("Next song")
        }
        .frame(maxWidth: .infinity)
    }

    private var addMusicButton: some View {
        Button { showAddMusic = true } label: { JamBigButton(title: "Add music", systemImage: "plus") }
            .buttonStyle(.plain)
    }

    private func miniBar(_ party: PartyQueueSession, art: MediaItem?) -> some View {
        let canOpenJamPlayer = mediaManager.isPlayingJam && mediaManager.currentItem != nil
        return JamMiniBar(
            entry: party.nowPlayingEntry,
            item: art,
            state: party.livePlayback,
            title: title(party),
            artist: artist(party),
            isHost: isHost,
            isPlaying: isPlaying(party),
            canControl: canControl,
            canSkip: !party.upNext.isEmpty,
            onTogglePlay: { Task { await partyService.toggleJamPlayPause(in: party.id, downloader: downloader) } },
            onSkip: { advance(party) },
            onAdd: { showAddMusic = true },
            onTap: canOpenJamPlayer ? { showPlayerSheet = true } : nil
        )
    }

    // MARK: - Sections

    private func switchToJamRow(_ party: PartyQueueSession) -> some View {
        HStack(spacing: 10) {
            Text("Another Jam is currently active on this phone.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button {
                partyService.switchActiveParty(to: party.id)
            } label: {
                Text("Switch to this Jam")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(JamStyle.onGreen)
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
        }
        .padding(12)
        .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var reconnectRow: some View {
        HStack(spacing: 10) {
            Text("Your phone lost the Jam. It keeps trying by itself.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button("Reconnect") { showReconnect = true }
                .font(.footnote.weight(.semibold))
                .buttonStyle(.bordered)
                .tint(.orange)
        }
        .padding(12)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private func friendsRow(_ party: PartyQueueSession) -> some View {
        let people = party.activeParticipantsList
        let names = people.filter { $0.id != partyService.localSenderID }.map(\.name)
        if hasSong(party) || !names.isEmpty {
            HStack(spacing: 10) {
                HStack(spacing: -9) {
                    ForEach(people.prefix(5)) { person in
                        JamAvatar(id: person.id, name: person.name)
                            .overlay { Circle().stroke(Color(.systemBackground), lineWidth: 2) }
                    }
                }
                Text(names.isEmpty ? "Just you so far" : names.formatted(.list(type: .and)))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                inviteButton
            }
        }
    }

    private var inviteButton: some View {
        Button { showInvite = true } label: {
            HStack(spacing: 6) {
                Image(systemName: "person.badge.plus")
                Text("Invite")
            }
            .font(.subheadline.weight(.semibold))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.green)
    }

    private func sectionTitle<Trailing: View>(_ text: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack {
            Text(text)
                .font(.title3.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            trailing()
        }
        .padding(.top, 10)
    }

    @ViewBuilder
    private func upNextSection(_ party: PartyQueueSession) -> some View {
        if !party.upNext.isEmpty || hasSong(party) {
            sectionTitle("Up next") {
                Text(songCount(party.upNext.count))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        ForEach(party.upNext) { entry in
            entryRow(entry, party: party)
        }
        .onMove { source, destination in
            partyService.moveUpNext(from: source, to: destination, in: party.id)
        }
        .onDelete { offsets in
            let victims = offsets.compactMap { party.upNext.indices.contains($0) ? party.upNext[$0] : nil }
            for entry in victims { partyService.removeEntry(entry.id, from: party.id) }
        }
        if hasSong(party) || !party.upNext.isEmpty {
            HStack(spacing: 10) {
                Button { blend(party) } label: { JamSmallButton(title: "Blend favorites", systemImage: "sparkles") }
                if canControl {
                    Button { partyService.interleaveBlendOrder(in: party.id) } label: {
                        JamSmallButton(title: "Take turns", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(party.upNext.count < 3)
                    .opacity(party.upNext.count < 3 ? 0.4 : 1)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func entryRow(_ entry: PartyQueueEntry, party: PartyQueueSession) -> some View {
        let localMatch = partyService.matchingLocalItem(for: entry)
        let canRemove = canControl || entry.queuedBySenderID == partyService.localSenderID

        return HStack(spacing: 12) {
            Button {
                if canControl {
                    play(entry, in: party)
                } else {
                    AppHaptics.light()
                    mediaManager.statusMessage = "Only the host can pick what plays right now"
                }
            } label: {
                HStack(spacing: 12) {
                    JamArtwork(entry: entry, item: localMatch)
                        .frame(width: 48, height: 48)
                        .overlay {
                            if partyService.resolvingEntryID == entry.id {
                                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.black.opacity(0.45))
                                ProgressView().controlSize(.small).tint(.white)
                            }
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        HStack(spacing: 4) {
                            if localMatch != nil {
                                Image(systemName: "arrow.down.circle.fill")
                                    .foregroundStyle(.green)
                                    .accessibilityLabel("Saved on this phone")
                            }
                            Text([entry.artist, entry.formattedDuration ?? ""].filter { !$0.isEmpty }.joined(separator: " • "))
                                .lineLimit(1)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 5) {
                        JamAvatar(id: entry.queuedBySenderID, name: entry.queuedBy, size: 20)
                        Text(entry.queuedBy)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Added by \(entry.queuedBy)")
                }
                .opacity(canControl ? 1 : 0.72)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(canControl ? "Plays this song in the Jam" : "Only the host can pick what plays right now")

            SongEntryMenuButton(
                title: entry.title,
                artist: entry.artist,
                durationSeconds: entry.durationSeconds,
                localMatch: localMatch,
                onPlay: canControl ? { play(entry, in: party) } : nil,
                removeLabel: "Remove from Queue",
                onRemove: canRemove ? { partyService.removeEntry(entry.id, from: party.id) } : nil
            )
        }
        .moveDisabled(!canControl)
        .deleteDisabled(!canRemove)
    }

    @ViewBuilder
    private func peopleSection(_ party: PartyQueueSession) -> some View {
        let people = party.activeParticipantsList
        if people.count > 1 {
            sectionTitle("In this Jam") { inviteButton }
            ForEach(people) { person in
                HStack(spacing: 12) {
                    JamAvatar(id: person.id, name: person.name, size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(person.isHost ? "\(person.name) (Host)" : person.name)
                            .font(.subheadline.weight(.semibold))
                        connectionText(person)
                            .font(.caption)
                    }
                    Spacer()
                    if isHost, !person.isHost, person.id != partyService.localSenderID {
                        Menu {
                            Button(role: .destructive) {
                                partyService.kickParticipant(person.id, from: party.id)
                            } label: {
                                Label("Remove from Jam", systemImage: "person.fill.xmark")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .foregroundStyle(.secondary)
                                .frame(width: 36, height: 36)
                        }
                        .accessibilityLabel("Options for \(person.name)")
                    }
                }
            }
        }
    }

    private func connectionText(_ person: JamParticipant) -> Text {
        if person.id == partyService.localSenderID { return Text("This phone").foregroundStyle(.secondary) }
        switch partyService.connection(to: person.id) {
        case .direct: return Text("Connected").foregroundStyle(.green)
        case .through(let id):
            return Text("Connected through \(partyService.linkedName(id) ?? "a friend")").foregroundStyle(.green)
        case .lost, nil: return Text("Reconnecting...").foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private func historySection(_ party: PartyQueueSession) -> some View {
        sectionTitle("Recently played") {}
        ForEach(party.playedHistory) { old in
            HStack(spacing: 12) {
                JamArtwork(entry: old, item: nil)
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(old.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text("Added by \(old.queuedBy)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("Add again") {
                    addThenStart { partyService.requeueHistoryEntry(old, in: party.id) }
                }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private func menu(_ party: PartyQueueSession) -> some View {
        @Bindable var partyService = partyService

        return Menu {
            Button { showInvite = true } label: { Label("Invite Friends", systemImage: "person.badge.plus") }
            Button { Task { await partyService.refreshParty(id: party.id) } } label: {
                Label("Sync Now", systemImage: "arrow.clockwise")
            }
            Section {
                if isHost {
                    Toggle("Guests Can Control the Music", isOn: Binding(
                        get: { party.allowsGuestControls },
                        set: { partyService.setGuestsCanControl($0, in: party.id) }
                    ))
                } else {
                    Toggle("Listen on This Phone", isOn: $partyService.listenOnThisDevice)
                }
                Toggle("Save Jam Songs Offline", isOn: $partyService.autoSavePartyTracks)
            }
            Section {
                if isHost {
                    Button {
                        renameText = party.name
                        showRenameAlert = true
                    } label: { Label("Rename Jam", systemImage: "pencil") }
                }
                Button {
                    nicknameInput = groupService.userDisplayName
                    showEditNicknameAlert = true
                } label: { Label("Change Your Name", systemImage: "person.circle") }
            }
            Button(role: .destructive) { showLeaveConfirm = true } label: {
                Label(isHost ? "End Jam" : "Leave Jam", systemImage: "rectangle.portrait.and.arrow.right")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("Jam options")
    }

    // MARK: - Actions

    private var existingQueueSignatures: Set<String> {
        guard let party else { return [] }
        let entries = [party.nowPlayingEntry].compactMap { $0 } + party.upNext
        var signatures: Set<String> = []
        for entry in entries {
            let sig = Self.normalizedQueueSignature(title: entry.title, artist: entry.artist)
            if !sig.isEmpty {
                signatures.insert(sig)
            }
            if let vid = entry.youtubeVideoID?.trimmingCharacters(in: .whitespacesAndNewlines), !vid.isEmpty {
                signatures.insert(vid)
            }
        }
        return signatures
    }

    private static func normalizedQueueSignature(title: String, artist: String) -> String {
        func clean(_ raw: String) -> String {
            raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
        }
        let cleanTitle = clean(title)
        guard !cleanTitle.isEmpty else { return "" }
        let cleanArtist = clean(artist)
        return "\(cleanTitle)|\(cleanArtist)"
    }

    private var addMusicSheet: some View {
        CollaborativeAddSongsSheet(
            navigationTitle: "Add music",
            actionTitle: "Add",
            onSendLocal: { item in
                addThenStart { partyService.queueLocalItem(item, to: partyID) }
            },
            onSendSearched: { title, artist, videoID, durationSeconds, artworkURLString in
                addThenStart {
                    partyService.queueSearchedSong(
                        title: title,
                        artist: artist,
                        youtubeVideoID: videoID,
                        durationSeconds: durationSeconds,
                        artworkURLString: artworkURLString,
                        to: partyID
                    )
                }
            },
            jamStyle: true,
            existingSignatures: existingQueueSignatures
        )
        .tint(.green)
    }

    private func blend(_ party: PartyQueueSession) {
        addThenStart { partyService.blendMyFavorites(into: party.id) }
    }

    /// The first song of an empty Jam starts by itself.
    private func addThenStart(_ add: () -> Void) {
        let wasEmpty = party.map { !hasSong($0) && $0.upNext.isEmpty } ?? false
        add()
        if wasEmpty, canControl, let party, !party.upNext.isEmpty { advance(party) }
    }

    private func advance(_ party: PartyQueueSession) {
        Task {
            let started = await partyService.startOrAdvanceFIFOPlayback(in: party.id, downloader: downloader)
            if started && mediaManager.currentItem?.isVideo == true { showPlayerSheet = true }
        }
    }

    private func play(_ entry: PartyQueueEntry, in party: PartyQueueSession) {
        Task {
            let started = await partyService.startOrAdvanceFIFOPlayback(
                in: party.id,
                downloader: downloader,
                specificEntry: entry
            )
            if started && mediaManager.currentItem?.isVideo == true { showPlayerSheet = true }
        }
    }

    private func songCount(_ count: Int) -> String { "\(count) \(count == 1 ? "song" : "songs")" }
}
