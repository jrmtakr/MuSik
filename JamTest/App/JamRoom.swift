import Network
import SwiftUI

/// The Jam this phone is in: its own or a friend's.
@MainActor
final class JamRoom: ObservableObject {
    static let shared = JamRoom(defaults: .standard)

    enum Problem: LocalizedError {
        case noLink, ownLink, notHosting, noAddress

        var errorDescription: String? {
            switch self {
            case .noLink: "There's no working Jam link in that text."
            case .ownLink: "That's this phone's own Jam link."
            case .notHosting: "This phone's Jam isn't on right now."
            case .noAddress: "This phone has no internet address to send right now."
            }
        }
    }

    struct Line: Identifiable {
        let id = UUID()
        let at = Date()
        let text: String
    }

    enum Role { case host, guest }

    @Published private(set) var role: Role?
    @Published private(set) var hostName = ""
    @Published private(set) var peers: [JamLinkedPeer] = []
    @Published private(set) var lines: [Line] = []
    @Published private(set) var memory: JamMemory
    /// Set once the friend has waited long enough that something must be in the way.
    @Published private(set) var isStuck = false
    @Published private(set) var gap: Double?
    @Published private(set) var lastAnswer: Date?
    @Published var name: String { didSet { defaults.set(name, forKey: "name") } }

    private let defaults: UserDefaults
    private let beat = JamBeat()
    private let id: JamPeerID
    private var driver: JamLinkDriver?
    private var isInside = false
    private var openedAt: Date?
    private var endedAt: Date?
    private var goneSince: [JamPeerID: Date] = [:]
    private var loop: Task<Void, Never>?
    private var network = JamLinkDriver.Network()
    private var mobile: String?
    private var knowsNetwork = false
    private var monitors: [NWPathMonitor] = []

    var isLinked: Bool { peers.contains(where: \.isDirect) }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        memory = defaults.data(forKey: "memory").flatMap { try? JSONDecoder().decode(JamMemory.self, from: $0) } ?? JamMemory()
        name = defaults.string(forKey: "name") ?? ""
        lastAnswer = defaults.object(forKey: "lastAnswer") as? Date
        id = (defaults.string(forKey: "id").flatMap { UInt64($0) }) ?? .random(in: 1...UInt64.max)
        defaults.set(String(id), forKey: "id")
        save()
        watchNetwork()
    }

    // MARK: - Your own Jam

    func host() {
        guard role != .host else { return }
        begin(key: memory.key, as: .host)
        isInside = true
        memory.guests.compactMap(\.invite).forEach { driver?.add($0) }
        defaults.set(Date(), forKey: "hostingSince")
        beat.start()
        note(memory.guests.isEmpty ? "Your Jam is on" : "Your Jam is on. Looking for \(memory.guests.map(\.name).joined(separator: ", "))")
    }

    func inviteText() async -> String? {
        guard role == .host, let invite = await ownInvite(isReply: false) else { return nil }
        return JamText.invite(invite)
    }

    // MARK: - A friend's Jam

    /// The friend tapped the link, or a Jam they were in before.
    func join(_ invite: JamInvite, hostName: String = "") {
        guard invite.peerID != id else { return note(Problem.ownLink.localizedDescription) }
        listen(to: invite)
        if !hostName.isEmpty { self.hostName = hostName }
        isInside = true
        isStuck = false
        openedAt = .now
        beat.start(muted: true)
        note(isLinked ? "Opened. The phones were already connected" : "Opened. Connecting")
        linkChanged()
    }

    /// For a friend without the automation: the link back, sent by hand like today.
    func replyText() async -> String? {
        guard role == .guest, let reply = await ownInvite(isReply: true) else { return nil }
        return JamText.reply(reply)
    }

    func open(_ url: URL) {
        guard let invite = JamText.find(in: url.absoluteString) else { return }
        if invite.isReply {
            do { try accept(invite, how: "You tapped their link") } catch { note(error.localizedDescription) }
        } else {
            join(invite)
        }
    }

    func leave() {
        end()
        defaults.removeObject(forKey: "hostingSince")
        note("Left the Jam")
    }

    func forgetGuests() {
        if role == .host { leave() }
        memory.forgetGuests()
        save()
    }

    // MARK: - Answering texts

    /// Run by the automation, often with the phone locked. What it returns is texted back to the friend.
    func answer(_ text: String) async throws -> String {
        guard let invite = JamText.find(in: text) else { throw Problem.noLink }
        guard invite.peerID != id else { throw Problem.ownLink }
        lastAnswer = .now
        defaults.set(lastAnswer, forKey: "lastAnswer")
        let isLocked = !UIApplication.shared.isProtectedDataAvailable
        if invite.isReply {
            try accept(invite, how: "Their address came by text")
            return JamText.ready
        }
        note("A Jam link came by text\(isLocked ? " while locked" : ""). Answering")
        // A text never pulls this phone out of the Jam it's in. It moves over once its owner opens the new one.
        if !isInside || (role == .guest && driver?.key == invite.key) { listen(to: invite) }
        guard var reply = await ownInvite(isReply: true) else { throw Problem.noAddress }
        reply.key = invite.key
        return JamText.reply(reply)
    }

    private func accept(_ reply: JamInvite, how: String) throws {
        guard reply.key == memory.key else { throw Problem.noLink }
        if role != .host {
            // iOS may have closed the app since the link went out.
            guard let since = defaults.object(forKey: "hostingSince") as? Date, since.timeIntervalSinceNow > -7200 else {
                throw Problem.notHosting
            }
            host()
        }
        driver?.add(reply)
        note("\(how). Connecting")
    }

    /// Connects without going in yet, so the music only starts once the friend opens the Jam.
    private func listen(to invite: JamInvite) {
        if role != .guest || driver?.key != invite.key {
            begin(key: invite.key, as: .guest)
            let known = memory.hosts.first { $0.id == invite.peerID }
            hostName = known?.name ?? ""
        }
        driver?.add(invite)
    }

    /// This phone's address right now. A phone that was just woken up needs a moment to find it.
    private func ownInvite(isReply: Bool) async -> JamInvite? {
        guard let driver else { return nil }
        var invite = driver.invite(isReply: isReply)
        for _ in 0..<40 where !(knowsNetwork && invite.endpoints.contains(where: \.isPublic)) {
            try? await Task.sleep(for: .milliseconds(150))
            invite = driver.invite(isReply: isReply)
        }
        return invite.endpoints.isEmpty ? nil : invite
    }

    // MARK: - Running

    private func begin(key: Data, as role: Role) {
        end()
        self.role = role
        let shownName = name.isEmpty ? (role == .host ? "Host" : "Friend") : name
        let driver = JamLinkDriver(key: key, selfID: id, name: shownName, isHost: role == .host, sealer: JamSealer(key: key))
        self.driver = driver
        driver.onPeersChanged = { [weak self, weak driver] list in
            Task { @MainActor in
                guard let self, let driver, self.driver === driver else { return }
                self.peers = list
                self.linkChanged()
            }
        }
        driver.onMessage = { [weak self] body in
            Task { @MainActor in self?.received(body) }
        }
        driver.onAddressesChanged = { [weak self, weak driver] in
            Task { @MainActor in
                guard let self, let driver, self.driver === driver, self.isLinked else { return }
                self.sendCard()
            }
        }
        // The last Jam holds on to the port for a moment, and friends only know this one.
        let pause = 3 + (endedAt?.timeIntervalSinceNow ?? -3)
        if pause > 0 {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(pause))
                guard let self, self.driver === driver else { return }
                driver.start(network: network, port: port)
            }
        } else {
            driver.start(network: network, port: port)
        }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.keepInStep()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func end() {
        loop?.cancel()
        if let driver {
            driver.stop()
            endedAt = .now
        }
        driver = nil
        beat.stop()
        role = nil
        peers = []
        gap = nil
        isInside = false
        isStuck = false
        openedAt = nil
        wasLinked = false
        hostName = ""
    }

    private var wasLinked = false

    private func linkChanged() {
        if isLinked, !wasLinked {
            sendCard()
            if let openedAt {
                note(String(format: "Connected %.1f seconds after opening", Date().timeIntervalSince(openedAt)))
            } else {
                note(role == .host ? "A friend's phone connected" : "The phones are connected. Waiting for you to open it")
            }
        } else if !isLinked, wasLinked {
            note("Lost the connection. Trying again")
        }
        wasLinked = isLinked
        if isLinked {
            isStuck = false
            if isInside { openedAt = nil }
        }
        beat.isMuted = !(isInside && (role == .host || isLinked))
    }

    private func keepInStep() {
        guard let driver else { return }
        if role == .host { watchForFriends() }
        if let openedAt, !isLinked, Date().timeIntervalSince(openedAt) > 6 { isStuck = true }
        guard isInside, let offset = role == .host ? 0 : driver.hostClockOffset() else { return gap = nil }
        gap = beat.follow(hostTime: JamClock.now + offset)
    }

    /// Someone who left can come back without a link, as long as this phone keeps looking for them.
    private func watchForFriends() {
        for friend in memory.guests {
            if peers.contains(where: { $0.id == friend.id }) {
                goneSince[friend.id] = nil
            } else if let since = goneSince[friend.id] {
                guard since.timeIntervalSinceNow < -4, let invite = friend.invite else { continue }
                goneSince[friend.id] = nil
                driver?.add(invite)
            } else {
                goneSince[friend.id] = .now
            }
        }
    }

    private func sendCard() {
        guard let driver, let role else { return }
        let card = JamCard(id: id, name: name, isHost: role == .host, code: driver.invite(isReply: role != .host).encoded)
        if let body = try? JSONEncoder().encode(card) { driver.publish(body) }
    }

    private func received(_ body: Data) {
        guard let card = try? JSONDecoder().decode(JamCard.self, from: body), card.id != id else { return }
        let friend = JamMemory.Friend(id: card.id, name: card.name.isEmpty ? "A friend" : card.name, code: card.code, seen: .now)
        if role == .host, !card.isHost { memory.remember(friend, asHost: false) }
        if role == .guest, card.isHost {
            memory.remember(friend, asHost: true)
            hostName = friend.name
        }
        save()
    }

    func note(_ text: String) { lines = Array(([Line(text: text)] + lines).prefix(40)) }

    private func save() { defaults.set(try? JSONEncoder().encode(memory), forKey: "memory") }

    /// The same port every time, so an address a friend already has still leads here.
    private var port: UInt16 {
        if let saved = UInt16(exactly: defaults.integer(forKey: "port")), saved >= 49152 { return saved }
        let port = UInt16.random(in: 49152...65000)
        defaults.set(Int(port), forKey: "port")
        return port
    }

    // MARK: - Network

    private func watchNetwork() {
        let main = NWPathMonitor()
        main.pathUpdateHandler = { [weak self] path in
            let onWiFi = path.status == .satisfied && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            let router = onWiFi ? path.gateways.compactMap { gateway -> JamEndpoint? in
                guard case .hostPort(host: .ipv4(let address), port: _) = gateway else { return nil }
                return JamEndpoint(bytes: Array(address.rawValue), port: 5351)
            }.first : nil
            Task { @MainActor in
                guard let self else { return }
                self.network.isOnMobileOnly = !onWiFi
                self.network.router = router
                self.networkChanged()
                self.knowsNetwork = true
            }
        }
        let cellular = NWPathMonitor(requiredInterfaceType: .cellular)
        cellular.pathUpdateHandler = { [weak self] path in
            let name = path.status == .satisfied ? path.availableInterfaces.first { $0.type == .cellular }?.name : nil
            Task { @MainActor in
                guard let self else { return }
                self.mobile = name
                self.networkChanged()
            }
        }
        monitors = [main, cellular]
        monitors.forEach { $0.start(queue: DispatchQueue(label: "network")) }
    }

    private func networkChanged() {
        network.mobileInterface = network.isOnMobileOnly ? nil : mobile
        driver?.networkChanged(network)
    }
}
