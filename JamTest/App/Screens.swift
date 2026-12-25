import MessageUI
import SwiftUI

struct HomeScreen: View {
    @EnvironmentObject private var room: JamRoom
    @State private var showsSetup = CommandLine.arguments.contains("-setup")
    @State private var draft: Draft?
    @State private var isPreparing = false

    private struct Draft: Identifiable {
        let id = UUID()
        let text: String
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Your name") { TextField("What friends see", text: $room.name) }
                jam
                if room.role == nil, !room.memory.hosts.isEmpty { friends }
                Section {
                    Button { showsSetup = true } label: {
                        HStack {
                            Label("Automatic replies", systemImage: "arrowshape.turn.up.left.fill")
                            Spacer()
                            Text(room.lastAnswer.map { "Worked \($0.formatted(date: .omitted, time: .shortened))" } ?? "Set up")
                                .foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("Set this up on both phones, once.")
                }
                if !room.lines.isEmpty { history }
                if !room.memory.guests.isEmpty {
                    Section {
                        Button("Forget friends from my Jams", role: .destructive) { room.forgetGuests() }
                    } footer: {
                        Text("\(room.memory.guests.map(\.name).joined(separator: ", ")) can come back without a link. After this they need a new one.")
                    }
                }
            }
            .navigationTitle("Muse Jam Test")
        }
        .sheet(isPresented: $showsSetup) { SetupScreen() }
        .sheet(item: $draft) { draft in
            MessageScreen(text: draft.text) { self.draft = nil }.ignoresSafeArea()
        }
    }

    @ViewBuilder private var jam: some View {
        switch room.role {
        case nil:
            Section {
                Button { room.host() } label: { Label("Start a Jam", systemImage: "play.fill") }
            } footer: {
                Text("To join a friend's Jam, tap the link they text you.")
            }
        case .host:
            Section("Your Jam") {
                people
                sendButton("Text the link to a friend") { await room.inviteText() }
                Button("End the Jam", role: .destructive) { room.leave() }
            }
        case .guest:
            Section(room.hostName.isEmpty ? "Your friend's Jam" : "\(room.hostName)'s Jam") {
                if room.peers.isEmpty || !room.isLinked { Label("Connecting", systemImage: "antenna.radiowaves.left.and.right") }
                people
                if room.isStuck {
                    Text("Your friend's phone doesn't have your address yet. Send it, and they tap it.")
                    sendButton("Send a link back") { await room.replyText() }
                    Text("Still nothing after that? Turn on mobile data in Settings, and turn off any VPN, on both phones.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("Leave the Jam", role: .destructive) { room.leave() }
            }
        }
    }

    @ViewBuilder private var people: some View {
        ForEach(room.peers, id: \.id) { peer in
            HStack {
                Label(peer.name.isEmpty ? "A friend" : peer.name, systemImage: "person.fill")
                Spacer()
                Text(peer.reach == .lost ? "Not connected" : "Connected")
                    .foregroundStyle(peer.reach == .lost ? Color.secondary : .green)
            }
        }
        if room.role == .guest, room.isLinked, let gap = room.gap {
            LabeledContent("Out of step by", value: String(format: "%.0f ms", abs(gap) * 1000))
        }
    }

    private var friends: some View {
        Section {
            ForEach(room.memory.hosts) { friend in
                Button { if let invite = friend.invite { room.join(invite, hostName: friend.name) } } label: {
                    Label("Join \(friend.name)", systemImage: "person.wave.2.fill")
                }
            }
        } header: {
            Text("Without a link")
        } footer: {
            Text("Works while their Jam is on, if neither phone changed networks since last time.")
        }
    }

    private var history: some View {
        Section("What happened") {
            ForEach(room.lines) { line in
                HStack(alignment: .firstTextBaseline) {
                    Text(line.at, format: .dateTime.hour().minute().second()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text(line.text).font(.subheadline)
                }
            }
            ShareLink("Share this list", item: room.lines.reversed()
                .map { "\($0.at.formatted(date: .omitted, time: .standard)) \($0.text)" }.joined(separator: "\n"))
        }
    }

    private func sendButton(_ title: String, _ text: @escaping () async -> String?) -> some View {
        Button {
            isPreparing = true
            Task {
                defer { isPreparing = false }
                guard let text = await text() else { return room.note("No internet address right now. Check Wi-Fi or mobile data") }
                guard MFMessageComposeViewController.canSendText() else { return UIPasteboard.general.string = text }
                draft = Draft(text: text)
            }
        } label: {
            Label(title, systemImage: "message.fill")
        }
        .disabled(isPreparing)
    }
}

/// The one-time setup, with links straight to the right pages in Apple's Shortcuts app.
struct SetupScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var copied = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Your iPhone answers Jam links by itself, so nobody has to send a link back. Two parts, once per phone.")
                }
                Section {
                    link("Open a new shortcut", "shortcuts://create-shortcut")
                    step(1, "Search for **Muse Jam Test** and tap **Answer a Jam Text**.")
                    step(2, "Tap **Text** in it and choose **Shortcut Input**.")
                    step(3, "Search for **Send Message** and add it.")
                    step(4, "Tap **Message** and choose **Jam Answer**. Touch and hold **Recipients** and choose **Shortcut Input**.")
                    step(5, "Tap the arrow in Send Message and turn off **Show When Run**, or **Show Compose Sheet**.")
                    step(6, "Name it **Jam Reply** and tap Done.")
                } header: {
                    Text("Part 1: the reply")
                } footer: {
                    Text("Did a friend already make it? They can share it with you: touch and hold Jam Reply, then Share. It only works if this app was put on both phones with the same Apple ID.")
                }
                Section {
                    Button { UIPasteboard.general.string = JamText.word; copied = true } label: {
                        Label(copied ? "Copied" : "Copy the word \(JamText.word)", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    link("Turn on automatic replies", "shortcuts://create-automation")
                    step(1, "Tap the green **Message** row.")
                    step(2, "Tap **Message Contains**, paste **\(JamText.word)** and tap Done.")
                    step(3, "Choose **Run Immediately**, then tap **Next**.")
                    step(4, "Tap **Jam Reply**.")
                } header: {
                    Text("Part 2: turn it on")
                } footer: {
                    Text("The first time, your iPhone may ask before it sends. Choose Always Allow. Anyone who texts you a real Jam link gets this phone's internet address back. To stop, delete the automation in Shortcuts.")
                }
            }
            .navigationTitle("Automatic replies")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func link(_ title: String, _ address: String) -> some View {
        Button {
            guard let url = URL(string: address), let app = URL(string: "shortcuts://") else { return }
            openURL(url) { if !$0 { openURL(app) } }
        } label: {
            Label(title, systemImage: "arrow.up.forward.app").foregroundStyle(.blue)
        }
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        Label { Text(text) } icon: { Image(systemName: "\(number).circle.fill").foregroundStyle(.secondary) }
    }
}
