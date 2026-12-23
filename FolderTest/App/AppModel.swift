import AVFoundation
import BackgroundTasks
import Network
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    enum Telling: String, CaseIterable { case folder, text, textWithSong }

    @Published private(set) var status: EngineStatus?
    @Published private(set) var sharing: ICloudFolder.Sharing?
    @Published private(set) var isAdding = false
    @Published var alert: String?
    /// Songs waiting for one text about all of them.
    @Published var untold: [UUID] = []
    @Published var telling = Telling(rawValue: UserDefaults.standard.string(forKey: "telling") ?? "") ?? .folder {
        didSet { UserDefaults.standard.set(telling.rawValue, forKey: "telling") }
    }
    @Published var numbers = UserDefaults.standard.string(forKey: "numbers") ?? "" {
        didSet { UserDefaults.standard.set(numbers, forKey: "numbers") }
    }

    private(set) var engine: GroupEngine?
    private var folder: ICloudFolder?
    private var isOpen = false
    /// How many woken-up runs are going on.
    private var runs = 0
    private var network = JamLinkDriver.Network()
    private var mobile: String?
    private var monitors: [NWPathMonitor] = []

    static let refreshTask = "com.personal.musejrm.foldertest.refresh"
    /// iOS gives a woken app about 30 seconds.
    private static let wokenFor: TimeInterval = 25

    private init() {
        if CommandLine.arguments.contains("-demo") {
            status = Demo.status
            sharing = .init(isInICloud: true, isShared: true, isMine: true, canWrite: true, owner: nil)
            untold = Demo.untold
            return
        }
        do {
            let place = URL.applicationSupportDirectory.appendingPathComponent("Group", isDirectory: true)
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            engine = try GroupEngine(directory: place, name: UIDevice.current.name, port: Self.port, sealer: { JamSealer(key: $0) }) { status in
                Task { @MainActor in AppModel.shared.status = status }
            }
        } catch {
            alert = "The saved playlist couldn't be read: \(error.localizedDescription)"
        }
        if let folder = ICloudFolder.remembered() { use(folder) }
        watchNetwork()
        Task { status = await engine?.status }
    }

    // MARK: - Opening and waking

    func opened() {
        isOpen = true
        Task {
            await engine?.start(.opened)
            sharing = folder?.sharing
        }
    }

    func closed() {
        guard isOpen else { return }
        isOpen = false
        planRefresh()
        // Whatever this phone still has to send gets the last seconds iOS allows.
        runs += 1
        let task = Hold(name: "Send songs")
        Task {
            for _ in 0..<50 {
                if isOpen || task.isOver { break }
                if await engine?.hasSentAll != false { break }
                try? await Task.sleep(for: .seconds(0.5))
            }
            await finishRun()
            task.end()
        }
    }

    /// A text, a set time or iOS itself woke the app.
    func woken(_ how: Arrival.Wake, text: String? = nil, files: [(url: URL, name: String)] = []) async {
        guard let engine else { return }
        runs += 1
        let task = Hold(name: "Get songs")
        await engine.start(how, isLocked: !UIApplication.shared.isProtectedDataAvailable)
        if let invite = text.flatMap(TextNote.invite) { await engine.accept(invite) }
        for file in files { try? await engine.receive(file.url, named: file.name) }
        _ = await engine.catchUp(for: Self.wokenFor, atLeast: how == .text ? Self.wokenFor : 12)
        await finishRun()
        task.end()
    }

    private func finishRun() async {
        runs -= 1
        if runs == 0, !isOpen { await engine?.stop() }
    }

    func open(_ url: URL) {
        guard let invite = TextNote.invite(url.absoluteString) else { return }
        Task { await engine?.accept(invite) }
    }

    func planRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTask)
        request.earliestBeginDate = Date().addingTimeInterval(5 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    // MARK: - The folder

    func pick(_ result: Result<URL, Error>) {
        do {
            let new = try ICloudFolder.remember(try result.get())
            use(new)
        } catch {
            alert = "That folder can't be used: \(error.localizedDescription)"
        }
    }

    private func use(_ new: ICloudFolder) {
        folder?.close()
        folder = new
        sharing = new.sharing
        new.onChange = { [weak engine] in Task { await engine?.folderChanged() } }
        Task { await engine?.use(new) }
    }

    // MARK: - Songs

    func add(_ files: [URL]) {
        Task {
            isAdding = true
            defer { isAdding = false }
            for file in files {
                let isOutside = file.startAccessingSecurityScopedResource()
                defer { if isOutside { file.stopAccessingSecurityScopedResource() } }
                do {
                    if let song = try await engine?.add(file, title: file.deletingPathExtension().lastPathComponent) {
                        untold.append(song.id)
                    }
                } catch {
                    alert = "\(file.lastPathComponent) couldn't be added: \(error.localizedDescription)"
                }
            }
        }
    }

    func addTestSong() {
        let number = (status?.state.me.songs.count ?? 0) + 1
        let name = "Test song \(number) from \(status?.state.me.name ?? "me")"
        do { add([try TestSong.make(named: name, pitch: 220 * pow(2, Double(number % 12) / 12))]) } catch { alert = error.localizedDescription }
    }

    func remove(_ song: GroupSong) { Task { await engine?.remove(song.id) } }
    func change(_ settings: EngineSettings) { Task { await engine?.change(settings) } }
    func rename(_ name: String) { Task { await engine?.rename(name) } }
    func setLimit(_ megabytes: Int) { Task { await engine?.setLimit(megabytes) } }

    func note() async -> TextNote? {
        guard let engine, let status else { return nil }
        let songs = untold.compactMap { id in status.state.songs.first { $0.id == id } }
        guard !songs.isEmpty else { return nil }
        return TextNote(songs: songs, invite: await engine.invite(),
                        files: telling == .textWithSong ? songs.map { ($0, engine.url($0)) } : [])
    }

    func sent(_ note: TextNote) {
        untold.removeAll { id in note.songs.contains { $0.id == id } }
        Task { await engine?.sent(note.songs.map(\.id)) }
    }

    // MARK: - Network

    /// The same port every time, so an address a friend already has still leads here.
    private static var port: UInt16 {
        if let saved = UInt16(exactly: UserDefaults.standard.integer(forKey: "port")), saved >= 49152 { return saved }
        let port = UInt16.random(in: 49152...65000)
        UserDefaults.standard.set(Int(port), forKey: "port")
        return port
    }

    private func watchNetwork() {
        let main = NWPathMonitor()
        main.pathUpdateHandler = { path in
            let onWiFi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            let router = onWiFi ? path.gateways.compactMap { gateway -> JamEndpoint? in
                guard case .hostPort(host: .ipv4(let address), port: _) = gateway else { return nil }
                return JamEndpoint(bytes: Array(address.rawValue), port: 5351)
            }.first : nil
            Task { @MainActor in
                AppModel.shared.network.isOnMobileOnly = !onWiFi
                AppModel.shared.network.router = router
                AppModel.shared.networkChanged()
            }
        }
        let cellular = NWPathMonitor(requiredInterfaceType: .cellular)
        cellular.pathUpdateHandler = { path in
            let name = path.status == .satisfied ? path.availableInterfaces.first { $0.type == .cellular }?.name : nil
            Task { @MainActor in
                AppModel.shared.mobile = name
                AppModel.shared.networkChanged()
            }
        }
        monitors = [main, cellular]
        monitors.forEach { $0.start(queue: DispatchQueue(label: "network")) }
    }

    private func networkChanged() {
        network.mobileInterface = network.isOnMobileOnly ? nil : mobile
        let network = network
        Task { await engine?.networkChanged(network) }
    }
}

/// Asks iOS to keep the app running a little longer.
@MainActor
private final class Hold {
    private var id = UIBackgroundTaskIdentifier.invalid
    private(set) var isOver = false

    init(name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        isOver = true
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// A 3 MB sound with its own pitch, about the size of a real song.
enum TestSong {
    static func make(named name: String, pitch: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).wav")
        try? FileManager.default.removeItem(at: url)
        let rate = 22_050.0
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true)!
        let count = AVAudioFrameCount(rate * 70)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
        buffer.frameLength = count
        let samples = buffer.int16ChannelData![0]
        for i in 0..<Int(count) {
            let t = Double(i) / rate
            samples[i] = Int16(sin(2 * .pi * pitch * t) * exp(-3 * t.truncatingRemainder(dividingBy: 1)) * 9000)
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        try file.write(from: buffer)
        return url
    }
}
