import SwiftUI
import UIKit

struct CreatePartyQueueSheet: View {
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(PartyQueueService.self) private var partyService
    @Environment(\.dismiss) private var dismiss

    var onCreated: ((UUID) -> Void)? = nil

    @State private var partyName = ""
    @State private var guestsCanControl = true
    @State private var isCreating = false

    var body: some View {
        @Bindable var groupService = groupService

        NavigationStack {
            Form {
                Section("Jam Session Details") {
                    TextField("Jam name (e.g. Friday Mix / Car Ride)", text: $partyName)
                    TextField("Your name (shown to friends)", text: $groupService.userDisplayName)
                    Toggle("Let guests control what's playing", isOn: $guestsCanControl)
                }

                Section {
                    Button {
                        isCreating = true
                        Task {
                            let created = await partyService.createParty(
                                name: partyName,
                                guestsCanControl: guestsCanControl
                            )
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
                            Label("Start Live Jam", systemImage: "dot.radiowaves.left.and.right")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(isCreating)
                } footer: {
                    Text("Friends scan your code or tap your link. Friends right next to you see your Jam by themselves, even without Wi-Fi. Keep Bluetooth on.")
                }
            }
            .applyAppTheme()
            .navigationTitle("Start a Jam")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

struct JoinPartyQueueSheet: View {
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(PartyQueueService.self) private var partyService
    @Environment(\.dismiss) private var dismiss

    var onJoined: ((UUID) -> Void)? = nil

    @State private var inviteInput = ""
    @State private var isJoining = false
    @State private var showQRScanner = false
    @State private var pendingScannedQR: String?

    private var parsedPreview: (code: String, name: String?)? {
        GroupPlaylistService.parseInviteInput(inviteInput)
    }

    var body: some View {
        @Bindable var groupService = groupService

        NavigationStack {
            Form {
                if !partyService.nearbyJams.isEmpty {
                    Section("Jams near you") {
                        ForEach(partyService.nearbyJams) { nearby in
                            Button {
                                isJoining = true
                                Task {
                                    let joined = await partyService.joinParty(
                                        input: nearby.link ?? nearby.code,
                                        opensScreen: false
                                    )
                                    isJoining = false
                                    if let joined {
                                        dismiss()
                                        onJoined?(joined.id)
                                    }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    ZStack {
                                        Circle()
                                            .fill(Color.green.opacity(0.18))
                                            .frame(width: 40, height: 40)
                                        Image(systemName: "dot.radiowaves.left.and.right")
                                            .foregroundStyle(.green)
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(nearby.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        Text("Hosted by \(nearby.hostName) • \(nearby.formattedCode)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("Join")
                                        .font(.caption.weight(.bold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color.green, in: Capsule())
                                        .foregroundStyle(JamStyle.onGreen)
                                }
                            }
                            .disabled(isJoining)
                        }
                    }
                }

                Section {
                    TextField("Paste the message or link you got", text: $inviteInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    HStack {
                        Button {
                            if let clip = UIPasteboard.general.string {
                                inviteInput = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        } label: {
                            Label("Paste", systemImage: "doc.on.clipboard")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)

                        Button {
                            showQRScanner = true
                        } label: {
                            Label("Scan QR", systemImage: "qrcode.viewfinder")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(.green)

                        Spacer()

                        if let parsed = parsedPreview {
                            let display = parsed.code.count == 8
                                ? "\(parsed.code.prefix(4))-\(parsed.code.suffix(4))"
                                : parsed.code
                            Text("Code: \(display)")
                                .font(.caption.monospaced().weight(.bold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.green.opacity(0.16), in: Capsule())
                                .foregroundStyle(.green)
                        }
                    }

                    TextField("Your name (shown in the Jam)", text: $groupService.userDisplayName)
                } header: {
                    Text("Invite Link")
                } footer: {
                    Text("Copy the whole message your friend sent and paste it here. The 8-letter code works when you're both on the same Wi-Fi.")
                }

                if let err = partyService.lastSyncError {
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
                            let joined = await partyService.joinParty(input: inviteInput, opensScreen: false)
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
                                Text("Joining Jam...")
                            } else {
                                Label("Join Live Jam", systemImage: "person.2.wave.2.fill")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(parsedPreview == nil || isJoining)
                }
            }
            .applyAppTheme()
            .navigationTitle("Join a Jam")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear {
                partyService.lastSyncError = nil
                partyService.startBonjourDiscovery()
            }
            .onChange(of: inviteInput) { _, _ in
                if partyService.lastSyncError != nil {
                    partyService.lastSyncError = nil
                }
            }
            .onDisappear {
                partyService.stopBonjourDiscovery()
            }
            .sheet(isPresented: $showQRScanner, onDismiss: {
                guard let scanned = pendingScannedQR else { return }
                pendingScannedQR = nil
                inviteInput = scanned
                isJoining = true
                Task {
                    let joined = await partyService.joinParty(input: scanned, opensScreen: false)
                    isJoining = false
                    if let joined {
                        dismiss()
                        onJoined?(joined.id)
                    }
                }
            }) {
                JamQRScannerSheet { scanned in
                    pendingScannedQR = scanned
                }
            }
        }
    }
}

/// Quick-launch / active Jam sheet opened right from the Now Playing pill.
struct JamSessionSheet: View {
    @Environment(PartyQueueService.self) private var partyService
    @Environment(\.dismiss) private var dismiss

    @Binding var showPlayerSheet: Bool

    private enum ActiveSheet: Identifiable {
        case create
        case join
        var id: Int { hashValue }
    }

    @State private var activeSheet: ActiveSheet?
    @State private var isJoining = false

    var body: some View {
        NavigationStack {
            if let active = partyService.activeJamSession ?? partyService.parties.first(where: { $0.isEnded != true }) {
                PartyQueueDetailView(partyID: active.id, showPlayerSheet: $showPlayerSheet)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { dismiss() }
                        }
                    }
            } else {
                List {
                    Section {
                        VStack(spacing: 12) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .font(.system(size: 44, weight: .semibold))
                                .foregroundStyle(.green)
                            Text("Listen & Queue Together in Real Time")
                                .font(.headline)
                            Text("Start a Jam to share a QR code & link with friends. Everyone hears the same track synced to the second, or queues songs onto your speaker.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)

                            HStack(spacing: 10) {
                                Button {
                                    activeSheet = .create
                                } label: {
                                    Label("Start a Jam", systemImage: "dot.radiowaves.left.and.right")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(JamStyle.onGreen)
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.green)

                                Button {
                                    activeSheet = .join
                                } label: {
                                    Label("Join Jam", systemImage: "person.badge.plus")
                                        .font(.subheadline.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                            }
                            .padding(.top, 4)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                    }

                    if let err = partyService.lastSyncError {
                        Section {
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }

                    if !partyService.nearbyJams.isEmpty {
                        Section("Jams near you") {
                            ForEach(partyService.nearbyJams) { nearby in
                                Button {
                                    guard !isJoining else { return }
                                    isJoining = true
                                    Task {
                                        _ = await partyService.joinParty(
                                            input: nearby.link ?? nearby.code,
                                            opensScreen: false
                                        )
                                        isJoining = false
                                    }
                                } label: {
                                    HStack {
                                        Label(nearby.name, systemImage: "dot.radiowaves.left.and.right")
                                        Spacer()
                                        if isJoining {
                                            ProgressView()
                                                .controlSize(.small)
                                        } else {
                                            Text("Join")
                                                .font(.caption.weight(.bold))
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(Color.green, in: Capsule())
                                                .foregroundStyle(JamStyle.onGreen)
                                        }
                                    }
                                }
                                .disabled(isJoining)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .applyAppTheme()
                .navigationTitle("Jam")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                }
                .onAppear {
                    partyService.lastSyncError = nil
                    partyService.startBonjourDiscovery()
                }
                .onDisappear { partyService.stopBonjourDiscovery() }
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .create:
                CreatePartyQueueSheet()
            case .join:
                JoinPartyQueueSheet()
            }
        }
    }
}
