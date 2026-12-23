import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct MainScreen: View {
    @EnvironmentObject private var model: AppModel
    @State private var isPickingFolder = false
    @State private var isPickingSongs = false
    @State private var note: TextNote?
    @State private var playing: PlayingSong?

    private struct PlayingSong: Identifiable {
        let id: UUID
        let title: String
        let player: AVPlayer
    }

    var body: some View {
        NavigationStack {
            List {
                if let status = model.status {
                    folderSection(status)
                    songSection(status)
                    waitSection(status)
                    Section {
                        NavigationLink("How to set up the test") { GuideScreen() }
                        NavigationLink("Settings") { SettingsScreen(status: status) }
                    }
                }
            }
            .navigationTitle("Muse Test")
            .toolbar {
                Menu("Add", systemImage: "plus") {
                    Button("Songs or videos from Files", systemImage: "folder") { isPickingSongs = true }
                    Button("A test song", systemImage: "music.note") { model.addTestSong() }
                }
            }
            .background {
                // Two pickers on one view cancel each other out.
                Color.clear.fileImporter(isPresented: $isPickingFolder, allowedContentTypes: [.folder]) { model.pick($0) }
            }
            .fileImporter(isPresented: $isPickingSongs, allowedContentTypes: [.audio, .movie, .item], allowsMultipleSelection: true) {
                if case .success(let files) = $0 { model.add(files) }
            }
            .sheet(item: $note) { note in
                TextScreen(note: note, numbers: numbers) { wasSent in
                    if wasSent { model.sent(note) }
                    self.note = nil
                }
                .ignoresSafeArea()
            }
            .sheet(item: $playing) { song in
                NavigationStack {
                    VideoPlayer(player: song.player)
                        .navigationTitle(song.title)
                        .navigationBarTitleDisplayMode(.inline)
                }
                .onAppear { song.player.play() }
                .onDisappear { song.player.pause() }
            }
            .alert("Something went wrong", isPresented: .init(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
                Button("OK") {}
            } message: {
                Text(model.alert ?? "")
            }
        }
    }

    private var numbers: [String] {
        model.numbers.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // MARK: - Folder

    @ViewBuilder private func folderSection(_ status: EngineStatus) -> some View {
        Section("Your group") {
            if status.hasFolder, let sharing = model.sharing {
                Label(folderText(sharing), systemImage: isReady(sharing) ? "checkmark.icloud.fill" : "exclamationmark.icloud.fill")
                    .foregroundStyle(isReady(sharing) ? Color.primary : .orange)
                LabeledContent("Space used", value: "\(status.folderBytes.formatted(.byteCount(style: .file))) of \(status.state.limitMB) MB")
                Button("Use another folder") { isPickingFolder = true }
            } else {
                Button("Pick the shared iCloud folder", systemImage: "folder.badge.person.crop") { isPickingFolder = true }
            }
            if status.isFull {
                Label("This iCloud is full. Songs go phone to phone.", systemImage: "arrow.left.arrow.right").foregroundStyle(.orange)
            }
            ForEach(status.state.others.values.sorted { $0.name < $1.name }, id: \.id) { friend in
                LabeledContent(friend.name) {
                    Text(status.directWith.contains(friend.id) ? "Connected now" : "Seen \(friend.seenAt.formatted(.relative(presentation: .named)))")
                        .foregroundStyle(status.directWith.contains(friend.id) ? .green : .secondary)
                }
            }
            if let problem = status.problem {
                Text(problem).font(.footnote).foregroundStyle(.orange)
            }
        }
    }

    private func isReady(_ sharing: ICloudFolder.Sharing) -> Bool { sharing.isInICloud && sharing.isShared && sharing.canWrite }

    private func folderText(_ sharing: ICloudFolder.Sharing) -> String {
        if !sharing.isInICloud { return "This folder isn't in iCloud Drive" }
        if !sharing.isShared { return "This folder isn't shared yet" }
        if !sharing.canWrite { return "You can't add to this folder. Ask its owner to allow changes." }
        return sharing.isMine ? "Shared folder, in your iCloud" : "Shared folder, in \(sharing.owner ?? "your friend")'s iCloud"
    }

    // MARK: - Songs

    @ViewBuilder private func songSection(_ status: EngineStatus) -> some View {
        Section {
            Picker("Tell friends with", selection: $model.telling) {
                Text("iCloud").tag(AppModel.Telling.folder)
                Text("Text").tag(AppModel.Telling.text)
                Text("Song in text").tag(AppModel.Telling.textWithSong)
            }
            .pickerStyle(.segmented)
            if model.telling != .folder, !model.untold.isEmpty {
                Button("Text friends about \(model.untold.count) \(model.untold.count == 1 ? "song" : "songs")", systemImage: "message.fill") {
                    guard TextScreen.isAvailable else {
                        model.alert = "This phone can't send texts."
                        return
                    }
                    Task { note = await model.note() }
                }
            }
            if model.isAdding { Label("Adding…", systemImage: "hourglass") }
            ForEach(status.state.songs) { song in
                Button { play(song) } label: { SongRow(song: song, state: status.state) }
                    .buttonStyle(.plain)
                    .disabled(!status.state.me.have.contains(song.id))
                    .swipeActions { Button("Remove", role: .destructive) { model.remove(song) } }
            }
        } header: {
            Text("Songs")
        } footer: {
            if status.state.songs.isEmpty { Text("Tap + to add a song.") }
        }
    }

    private func play(_ song: GroupSong) {
        guard let url = model.engine?.url(song) else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        playing = PlayingSong(id: song.id, title: song.title, player: AVPlayer(url: url))
    }

    // MARK: - Waits

    @ViewBuilder private func waitSection(_ status: EngineStatus) -> some View {
        let all = WaitSummary.all(status.state)
        if !all.isEmpty {
            Section("How long songs took") {
                ForEach(all, id: \.wake) { WaitRow(summary: $0) }
                NavigationLink("Every song") { ArrivalsScreen(state: status.state) }
            }
        }
    }
}

struct SongRow: View {
    let song: GroupSong
    let state: GroupState

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title).lineLimit(1)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            if state.me.have.contains(song.id) {
                Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(.tint)
            } else {
                ProgressView(value: Double(state.me.partly[song.id]?.count ?? 0), total: Double(song.pieceCount)).frame(width: 60)
            }
        }
        .contentShape(Rectangle())
    }

    private var detail: String {
        let adder = song.addedBy == state.me.id ? "You" : state.others[song.addedBy]?.name ?? "A friend"
        let others = state.others.values.filter { $0.have.contains(song.id) && $0.id != song.addedBy }.map(\.name).sorted()
        let size = song.size.formatted(.byteCount(style: .file))
        if song.addedBy == state.me.id, !state.others.isEmpty {
            return "\(adder) · \(size) · " + (others.isEmpty ? "nobody else has it yet" : "\(others.joined(separator: ", ")) has it")
        }
        return "\(adder) · \(size)"
    }
}

extension Arrival.Wake {
    var title: String {
        switch self {
        case .opened: "After opening the app"
        case .text: "After a text"
        case .checkIn: "At a set time"
        case .background: "Whenever iOS felt like it"
        }
    }

    var start: String {
        switch self {
        case .opened: "Counted from opening the app"
        case .text: "Counted from tapping Send"
        case .checkIn, .background: "Counted from adding the song"
        }
    }
}

extension TimeInterval {
    var asWait: String {
        if self < 60 { return "\(Int(rounded())) s" }
        if self < 3600 { return "\(Int(self / 60)) min \(Int(truncatingRemainder(dividingBy: 60))) s" }
        return "\(Int(self / 3600)) h \(Int(truncatingRemainder(dividingBy: 3600) / 60)) min"
    }
}

struct WaitRow: View {
    let summary: WaitSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(summary.wake.title).font(.headline)
                Spacer()
                Image(systemName: summary.passes ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(summary.passes ? .green : .red)
            }
            Text("Usually \(summary.typical.asWait), longest \(summary.longest.asWait), \(summary.count) \(summary.count == 1 ? "song" : "songs")")
            Text(summary.wake.start).font(.footnote).foregroundStyle(.secondary)
        }
    }
}

struct ArrivalsScreen: View {
    let state: GroupState

    private struct Row: Identifiable {
        let id: String
        let title: String
        let detail: String
        let at: Date
    }

    private var rows: [Row] {
        let songs = Dictionary(state.everyone.flatMap(\.songs).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return state.everyone.flatMap { member in
            member.arrivals.compactMap { id, arrival -> Row? in
                guard let song = songs[id] else { return nil }
                let adder = state.everyone.first { $0.id == song.addedBy }
                let wait = WaitSummary.wait(arrival, song: song, texted: adder?.texted[id])
                let way = switch arrival.way {
                case .folder: "through iCloud"
                case .direct: "phone to phone"
                case .insideText: "inside the text"
                }
                var detail = "\(member.name): \(wait.asWait), \(way), \(arrival.wake.title.lowercased())"
                if arrival.wasLocked { detail += ", phone locked" }
                if let left = adder?.uploaded[id] {
                    detail += ". Fully in iCloud \(max(0, left.timeIntervalSince(song.addedAt)).asWait) after adding"
                }
                return Row(id: member.id + id.uuidString, title: song.title, detail: detail, at: arrival.at)
            }
        }.sorted { $0.at > $1.at }
    }

    var body: some View {
        List(rows) { row in
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                Text(row.detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Every song")
        .toolbar {
            ShareLink(item: rows.map { "\($0.at.formatted(date: .abbreviated, time: .standard))  \($0.title)  \($0.detail)" }.joined(separator: "\n"))
        }
    }
}

struct SettingsScreen: View {
    @EnvironmentObject private var model: AppModel
    @State var status: EngineStatus
    @State private var name = ""

    var body: some View {
        Form {
            Section("Your name") {
                TextField("Name", text: $name).onSubmit { model.rename(name) }
            }
            Section {
                Picker("Most space to use", selection: .init(get: { model.status?.state.limitMB ?? 250 }, set: { model.setLimit($0) })) {
                    ForEach([100, 250, 500], id: \.self) { Text("\($0) MB").tag($0) }
                }
            } footer: {
                Text("Songs leave the folder once everyone has them. Changes for the whole group.")
            }
            Section {
                Toggle("iCloud folder", isOn: $status.settings.usesFolder)
                Toggle("Phone to phone", isOn: $status.settings.usesDirect)
                Toggle("Act as if iCloud is full", isOn: $status.settings.pretendsFull)
            } header: {
                Text("Ways songs can travel")
            } footer: {
                Text("Turn one off on both phones to time the other by itself.")
            }
            Section {
                TextField("Friends' numbers", text: $model.numbers).keyboardType(.numbersAndPunctuation)
            } footer: {
                Text("Optional, with commas in between. Fills in who the text goes to.")
            }
        }
        .navigationTitle("Settings")
        .onAppear { name = status.state.me.name }
        .onDisappear { if !name.isEmpty, name != status.state.me.name { model.rename(name) } }
        .onChange(of: status.settings) { _, new in model.change(new) }
    }
}

struct GuideScreen: View {
    var body: some View {
        List {
            Section("1. The shared folder (one of you)") {
                step("In the Files app, open iCloud Drive and make a new folder, such as Muse Group.")
                step("Hold the folder, tap Share, choose Collaborate, and check that people you invite can make changes. Send it to your friend.")
                step("Your friend opens the link, so the folder shows up in their iCloud Drive.")
            }
            Section("2. Both of you") {
                step("Tap \"Pick the shared iCloud folder\" here and choose that same folder.")
                step("Wait until you see each other's name under Your group.")
            }
            Section("3. Texts that wake the app (both of you)") {
                step("In the Shortcuts app, make a new automation and choose Message.")
                step("Set Message Contains to \(TextNote.word). Leave Sender empty.")
                step("Choose Run Immediately. If you see Notify When Run, turn it off.")
                step("Add the action \"Get Songs from a Text\" from Muse Test, and set its Message to Shortcut Input. If it lets you, set Songs to Shortcut Input too.")
            }
            Section("4. Set times (both of you)") {
                step("Make another automation: Time of Day, daily, Run Immediately, with the action \"Check for New Songs\".")
                step("Use the same minute on both phones, and make one for each time you want to test.")
            }
            Section("Good to know") {
                step("After a restart, unlock the phone once. Until then nothing can wake the app.")
                step("Don't swipe the app away in the app switcher during the test.")
            }
        }
        .navigationTitle("Set up the test")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func step(_ text: String) -> some View { Text(text) }
}

/// Made-up contents, only for pictures of the screens.
enum Demo {
    static var untold: [UUID] { Array(status.state.me.songs.prefix(2).map(\.id)) }

    static let status: EngineStatus = {
        let now = Date()
        func member(_ name: String) -> MemberFile {
            MemberFile(id: name, name: name, joinedAt: now, key: Data(count: 16), seenAt: now.addingTimeInterval(-400))
        }
        func song(_ title: String, _ by: String, _ size: Int, _ ago: TimeInterval) -> GroupSong {
            GroupSong(id: UUID(), title: title, fileExtension: "m4a", size: size,
                      checks: Array(repeating: 0, count: size / GroupSong.pieceSize + 1), addedAt: now.addingTimeInterval(-ago), addedBy: by)
        }
        var me = member("Me"), friend = member("Friend")
        me.songs = [song("Song one", "Me", 3_100_000, 60), song("Song two", "Me", 4_200_000, 90), song("Song three", "Me", 3_900_000, 4000)]
        friend.songs = [song("A video", "Friend", 84_000_000, 300), song("Song four", "Friend", 5_000_000, 5000)]
        me.have = Set(me.songs.map(\.id) + [friend.songs[1].id])
        me.partly = [friend.songs[0].id: [0, 1, 2, 3]]
        friend.have = Set(friend.songs.map(\.id) + me.songs.dropFirst().map(\.id))
        func arrival(_ wake: Arrival.Wake, _ song: GroupSong, _ wait: TimeInterval) -> Arrival {
            let start = wake == .text ? song.addedAt.addingTimeInterval(20) : song.addedAt
            return Arrival(at: start.addingTimeInterval(wait), way: .folder, wake: wake, wokeAt: song.addedAt, listedAt: song.addedAt, wasLocked: wake != .opened)
        }
        me.texted[me.songs[1].id] = me.songs[1].addedAt.addingTimeInterval(20)
        friend.arrivals = [me.songs[1].id: arrival(.text, me.songs[1], 9), me.songs[2].id: arrival(.checkIn, me.songs[2], 760)]
        me.arrivals = [friend.songs[1].id: arrival(.opened, friend.songs[1], 6)]
        return EngineStatus(state: GroupState(me: me, others: ["Friend": friend]), directWith: ["Friend"], hasFolder: true, folderBytes: 31_000_000)
    }()
}
