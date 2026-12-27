import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// One clock for the whole Jam engine. It never jumps when the phone corrects its time, and keeps counting asleep.
enum JamClock {
    private static let wallAtStart = Date().timeIntervalSince1970
    private static let tickAtStart = ticks()

    private static func ticks() -> TimeInterval {
        var t = timespec()
        clock_gettime(CLOCK_MONOTONIC, &t)
        return TimeInterval(t.tv_sec) + TimeInterval(t.tv_nsec) / 1_000_000_000
    }

    static var now: TimeInterval {
        let wall = wallAtStart
        return wall + ticks() - tickAtStart
    }
}

/// Moves a Jam's packets over this phone's own Wi-Fi and mobile data. It looks nothing up online: the phone reads its
/// own addresses, and asks the home router (if it allows that) to let friends in.
final class JamLinkDriver: @unchecked Sendable {
    /// What the phone is connected to right now. The app fills this in from the system.
    struct Network: Equatable, Sendable {
        /// The Wi-Fi router, which may agree to let friends in.
        var router: JamEndpoint?
        /// The mobile data interface, when it's up next to Wi-Fi. Keeping both links ready is what lets a Jam carry on
        /// when the phone leaves the house.
        var mobileInterface: String?
        var isOnMobileOnly = false
        /// Incremented whenever the OS reports a network path transition (even between two 192.168.1.1 Wi-Fi networks).
        var pathGeneration: UInt64 = 0
    }

    let key: Data
    let core: JamLinkCore
    private let songs = JamSongShare()
    private let queue = DispatchQueue(label: "musejrm.jam-link", qos: .userInitiated)
    private let snapshotLock = NSLock()
    private var cachedHostClockOffset: TimeInterval?
    private var cachedOwnEndpoints: [JamEndpoint] = []
    private var cachedOpenFriends: [JamInvite.Friend] = []
    private var sockets: [Int: Socket] = [:]
    private var network = Network()
    private var timer: DispatchSourceTimer?
    private var lastTick: TimeInterval = 0
    private var opened: (public: JamEndpoint, until: TimeInterval)?
    private var routerAddress: [UInt8]?
    private var routerPort: UInt16?
    private var routerLeaseSeconds: TimeInterval = 7200
    private var routerTries = 0
    private var door: JamRouter?
    private var isOpeningDoor = false
    private var wantedPort: UInt16?
    private var nextRouterAsk: TimeInterval = 0
    private var closed = false
    private var sides: [JamEndpoint: (port: Int, send: (Data) -> Void)] = [:]
    private var nextSide: UInt16 = 0

    /// Called on the engine's own queue.
    var onMessage: (Data) -> Void = { _ in }
    var onLive: (Data) -> Void = { _ in }
    var onPeersChanged: ([JamLinkedPeer]) -> Void = { _ in }
    /// Invites made before this no longer lead here.
    var onAddressesChanged: () -> Void = {}

    private static let wifiPort = 0
    private static let mobilePort = 1
    private static let routerService: UInt16 = 5351

    init(key: Data, selfID: JamPeerID, name: String, isHost: Bool, sealer: JamSealer) {
        self.key = key
        core = JamLinkCore(selfID: selfID, name: name, isHost: isHost, sealer: sealer, now: JamClock.now)
        core.send = { [unowned self] port, remote, data in
            if port >= JamLinkCore.firstSidePort { sides[remote]?.send(data) } else { sockets[port]?.send(data, to: remote) }
        }
        core.onMessage = { [unowned self] in onMessage($0) }
        core.onLive = { [unowned self] in onLive($0) }
        core.onDirect = { [unowned self] friend, body in songs.received(body, from: friend, now: JamClock.now) }
        songs.send = { [unowned self] friend, body in core.sendDirect(body, to: friend, now: JamClock.now) }
        songs.link = { [unowned self] in core.directLink(to: $0) }
        core.onPeersChanged = { [unowned self] in
            refreshSnapshot()
            onPeersChanged(core.peerList)
        }
        refreshSnapshot()
    }

    private func refreshSnapshot() {
        let offset = core.hostClockOffset
        let own = core.ownEndpoints
        let friends = core.openFriends
        snapshotLock.lock()
        cachedHostClockOffset = offset
        cachedOwnEndpoints = own
        cachedOpenFriends = friends
        snapshotLock.unlock()
    }

    /// With the same `port` each time, a link sent earlier still leads here after the app was closed.
    func start(network: Network, port: UInt16? = nil) {
        queue.async { [self] in
            guard timer == nil, !closed else { return }
            wantedPort = port
            self.network = network
            openSockets()
            lastTick = JamClock.now
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(250), leeway: .milliseconds(40))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
    }

    func networkChanged(_ new: Network) {
        queue.async { [self] in
            guard timer != nil, !closed else { return }
            let primaryPathChanged = new.router != network.router
                || new.pathGeneration != network.pathGeneration
                || new.isOnMobileOnly != network.isOnMobileOnly
            if new != network {
                network = new
                if primaryPathChanged {
                    opened = nil
                    routerAddress = nil
                    routerPort = nil
                    routerTries = 0
                    nextRouterAsk = 0
                    if let oldDoor = door {
                        door = nil
                        Task { await oldDoor.close() }
                    }
                    sockets.values.forEach { $0.clearRewriteCache() }
                }
            }
            openSockets(forceEndpointRefresh: primaryPathChanged)
        }
    }

    func add(_ invite: JamInvite) { queue.async { self.core.add(invite, now: JamClock.now) } }
    func publish(_ body: Data) { queue.async { self.core.publish(body, now: JamClock.now) } }
    func publishLive(_ body: Data, wakes: Bool = false) {
        queue.async { self.core.publishLive(body, wakes: wakes, now: JamClock.now) }
    }
    /// Waits until the news is on its way, because iOS may stop the app right after.
    func setResting(_ resting: Bool) { queue.sync { core.setResting(resting, now: JamClock.now) } }
    func rename(_ name: String) { queue.async { self.core.rename(name, now: JamClock.now) } }

    /// A link to a phone right next to this one. Returns the name to use for it from here on.
    /// `peer` is who's on the other end, when known. Otherwise the link waits until they speak first.
    func openSide(port: Int, peer: JamPeerID?, send: @escaping (Data) -> Void) -> JamEndpoint {
        queue.sync {
            repeat { nextSide = nextSide == .max ? 1 : nextSide + 1 } while sides.keys.contains { $0.port == nextSide }
            // 100::/64 is never a real address, so this can't be mistaken for one.
            let name = JamEndpoint(bytes: [1] + [UInt8](repeating: 0, count: 14) + [UInt8(port)], port: nextSide)!
            guard !closed else { return name }
            sides[name] = (port, send)
            if let peer { core.openSide(to: peer, port: port, remote: name, now: JamClock.now) }
            return name
        }
    }

    func sideReceived(_ data: Data, from side: JamEndpoint) {
        queue.async { [self] in
            guard !closed, let port = sides[side]?.port else { return }
            core.receive(data, port: port, from: side, now: JamClock.now)
        }
    }

    func closeSide(_ side: JamEndpoint) {
        queue.async { [self] in
            guard let port = sides.removeValue(forKey: side)?.port, !closed else { return }
            core.closeSide(port: port, remote: side, now: JamClock.now)
        }
    }

    func nudge() { queue.async { self.core.nudge(now: JamClock.now) } }
    func remove(_ id: JamPeerID) { queue.async { self.core.remove(id, now: JamClock.now) } }

    /// Which songs of the Jam this phone can pass on. Asked on the engine's own queue.
    func shareSongs(_ saved: @escaping (UUID) -> JamSongShare.Saved?) { queue.async { self.songs.saved = saved } }

    /// A friend's saved copy of a song, playable while it's still arriving. Nil when no friend has it.
    /// `onlyIfQuick` asks only friends on the same Wi-Fi, where it's faster than loading the song from the internet.
    func song(_ id: UUID, onlyIfQuick: Bool) async -> JamIncomingSong? {
        await withCheckedContinuation { done in
            queue.async { [self] in
                let friends = core.directFriends.filter { friend in
                    guard onlyIfQuick else { return true }
                    return core.directLink(to: friend).map { !$0.isBluetooth && $0.trip < 0.025 } ?? false
                }
                songs.ask(for: id, friends: closed ? [] : friends, now: JamClock.now) { done.resume(returning: $0) }
            }
        }
    }

    func stopSong(_ id: UUID) { queue.async { self.songs.stop(id) } }

    /// How far the host's clock is ahead of this phone's `JamClock`. Never blocks the main thread.
    func hostClockOffset() -> TimeInterval? {
        snapshotLock.withLock { cachedHostClockOffset }
    }

    /// The invite for this phone as it is right now. It stops working when the phone changes networks.
    func invite(isReply: Bool) -> JamInvite {
        snapshotLock.withLock {
            JamInvite(key: key, peerID: core.selfID, isReply: isReply, endpoints: cachedOwnEndpoints,
                      others: isReply ? [] : cachedOpenFriends)
        }
    }

    /// Says goodbye and closes. When `immediately` is true (e.g. replacing a driver), tears down sockets right away
    /// so the replacement driver never contends for the same port or UPnP mapping.
    func stop(immediately: Bool = false) {
        queue.async { [self] in
            guard !closed else { return }
            songs.stopAll()
            core.leave(now: JamClock.now)
            askRouter(seconds: 0)
            if immediately {
                finishClose()
            } else {
                queue.asyncAfter(deadline: .now() + 0.25) { [self] in
                    guard !closed else { return }
                    finishClose()
                }
            }
        }
    }

    private func finishClose() {
        closed = true
        timer?.cancel()
        timer = nil
        sockets.values.forEach { $0.close() }
        sockets.removeAll()
        sides.removeAll()
    }

    // MARK: - Running

    private func tick() {
        let now = JamClock.now
        // A long gap means iOS paused the app, which breaks its sockets.
        if now - lastTick > 5 || sockets.values.contains(where: \.isBroken) { openSockets(fresh: true) }
        lastTick = now
        if network.router != nil, now >= nextRouterAsk { askRouter(seconds: 7200) }
        if let until = opened?.until, now > until {
            opened = nil
            updateAddresses()
        }
        core.tick(now: now)
        songs.tick(now: now)
        refreshSnapshot()
    }

    private func openSockets(fresh: Bool = false, forceEndpointRefresh: Bool = false) {
        if fresh {
            // The same port numbers, so invites and friends' firewalls still match.
            for (id, old) in sockets {
                old.close()
                let replacement = makeSocket(id, interface: old.interface, port: old.port)
                sockets[id] = replacement
                if id == Self.wifiPort, replacement?.port != old.port {
                    // Port changed on wake: invalidate stale port-forwarded router state and re-request.
                    opened = nil
                    routerPort = nil
                    door = nil
                    routerTries = 0
                    nextRouterAsk = 0
                }
            }
        }
        if sockets[Self.wifiPort] == nil { sockets[Self.wifiPort] = makeSocket(Self.wifiPort, interface: nil, port: wantedPort) }
        let mobile = network.mobileInterface
        if sockets[Self.mobilePort]?.interface != mobile {
            sockets[Self.mobilePort]?.close()
            sockets[Self.mobilePort] = mobile.flatMap { makeSocket(Self.mobilePort, interface: $0, port: nil) }
        }
        core.setPorts(Set(sockets.keys))
        updateAddresses(force: forceEndpointRefresh)
        if fresh { core.nudge(now: JamClock.now) }
    }

    private func makeSocket(_ id: Int, interface: String?, port: UInt16?) -> Socket? {
        Socket(interface: interface, port: port, queue: queue) { [weak self] data, remote in
            guard let self, !closed else { return }
            if id == Self.wifiPort, remote.port == Self.routerService, remote.isIPv4,
               Array(remote.bytes[12...]) == network.router.map({ Array($0.bytes[12...]) }) {
                routerAnswered(data)
            } else if id == Self.wifiPort, remote.isIPv4, data.starts(with: Data("HTTP/1.".utf8)),
                      remote.address == network.router?.address {
                routerDescribed(data)
            } else {
                core.receive(data, port: id, from: remote, now: JamClock.now)
                refreshSnapshot()
            }
        }
    }

    private func updateAddresses(force: Bool = false) {
        var list: [JamEndpoint] = []
        if let main = sockets[Self.wifiPort] {
            if let v6 = main.ownAddress(ipv6: true), v6.isPublic { list.append(v6) }
            if let open = opened?.public { list.append(open) }
            // A private address still works for a friend on the same Wi-Fi.
            if let v4 = main.ownAddress(ipv6: false), v4.isPublic || !network.isOnMobileOnly { list.append(v4) }
        }
        if let mobile = sockets[Self.mobilePort] {
            if let v6 = mobile.ownAddress(ipv6: true), v6.isPublic { list.append(v6) }
            if let v4 = mobile.ownAddress(ipv6: false), v4.isPublic { list.append(v4) }
        }
        core.setLocalEndpoints(list, now: JamClock.now, force: force)
        refreshSnapshot()
        onAddressesChanged()
    }

    // MARK: - Asking the home router to let friends in (NAT-PMP, RFC 6886)

    private func askRouter(seconds: UInt32) {
        guard let router = network.router, let socket = sockets[Self.wifiPort] else { return }
        let now = JamClock.now
        routerTries += 1
        nextRouterAsk = routerTries < 5 ? now + 0.5 * pow(2, Double(routerTries - 1)) : now + 900
        guard let to = JamEndpoint(bytes: router.bytes, port: Self.routerService) else { return }
        var ask = JamWriter()
        ask.u8(0)
        ask.u8(1) // open a UDP port
        ask.u16(0)
        ask.u16(socket.port)
        ask.u16(seconds == 0 ? 0 : socket.port)
        ask.u32(seconds)
        if seconds > 0 { socket.send(Data([0, 0]), to: to) } // what's your outside address?
        socket.send(ask.data, to: to)
        guard seconds > 0 else {
            if let door {
                self.door = nil
                Task { await door.close() }
            }
            return
        }
        // No answer yet, or this router needed the longer way last time.
        if routerTries > 1 || door != nil, let search = JamEndpoint(bytes: router.bytes, port: 1900) {
            socket.send(JamRouter.search(router.address), to: search)
        }
    }

    /// The router speaks UPnP. That takes a few questions back and forth.
    private func routerDescribed(_ answer: Data) {
        guard !isOpeningDoor, let router = network.router, let main = sockets[Self.wifiPort], let own = main.ownAddress(ipv6: false),
              let description = JamRouter.description(in: answer, router: router.address) else { return }
        isOpeningDoor = true
        let door = door ?? JamRouter(description: description, own: own)
        let v6 = main.ownAddress(ipv6: true).flatMap { $0.isPublic ? $0 : nil }
        Task { [weak self] in
            let outside = await door.open(v6: v6, seconds: 7200)
            self?.queue.async { [weak self] in
                guard let self else { return }
                isOpeningDoor = false
                guard let outside else { return }
                // The Jam ended or the phone moved on while the router was thinking.
                guard !closed, network.router == router else {
                    Task { await door.close() }
                    return
                }
                self.door = door
                routerTries = 0
                nextRouterAsk = JamClock.now + 3600
                opened = (outside, JamClock.now + 7200)
                updateAddresses()
            }
        }
    }

    private func routerAnswered(_ data: Data) {
        var r = JamReader(data)
        guard r.u8() == 0, let op = r.u8(), r.u16() == 0, r.u32() != nil else { return }
        if op == 128, let address = r.raw(4) {
            routerAddress = Array(address)
        } else if op == 129, r.u16() == sockets[Self.wifiPort]?.port, let port = r.u16(), let seconds = r.u32(), seconds > 0 {
            routerPort = port
            routerLeaseSeconds = TimeInterval(seconds)
            routerTries = 0
            nextRouterAsk = JamClock.now + Double(seconds) / 2
        }
        // Behind a second router, "outside" isn't really outside, and the address is no use to anyone.
        if let routerAddress, let routerPort, let outside = JamEndpoint(bytes: routerAddress, port: routerPort),
           outside.isPublic {
            opened = (outside, JamClock.now + routerLeaseSeconds)
            updateAddresses()
        }
    }

    // MARK: - A UDP socket that speaks IPv4 and IPv6

    private final class Socket {
        let interface: String?
        let port: UInt16
        private(set) var isBroken = false
        private let fd: Int32
        private let queue: DispatchQueue
        private let source: DispatchSourceRead
        private var rewritten: [JamEndpoint: sockaddr_in6] = [:]
        private var rewriteFailedAt: [JamEndpoint: TimeInterval] = [:]
        private var rewriting: Set<JamEndpoint> = []
        private var isClosed = false

        init?(interface: String?, port wanted: UInt16?, queue: DispatchQueue,
              received: @escaping (Data, JamEndpoint) -> Void) {
            guard let fd = Self.makeFD(interface: interface) else { return nil }
            var bound: UInt16?
            for attempt in 0..<20 {
                let port = attempt == 0 ? (wanted ?? .random(in: 49152...65000)) : .random(in: 49152...65000)
                var address = Self.sockaddr(JamEndpoint(bytes: [UInt8](repeating: 0, count: 16), port: port)!)
                let size = socklen_t(MemoryLayout<sockaddr_in6>.size)
                let result = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: Self.Address.self, capacity: 1) { bind(fd, $0, size) }
                }
                if result == 0 {
                    bound = port
                    break
                }
            }
            guard let bound else {
                Self.closeFD(fd)
                return nil
            }
            self.fd = fd
            self.queue = queue
            self.interface = interface
            port = bound
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setCancelHandler { Self.closeFD(fd) }
            source.setEventHandler { [weak self] in
                var buffer = [UInt8](repeating: 0, count: 2048)
                for _ in 0..<256 {
                    var from = sockaddr_in6()
                    var size = socklen_t(MemoryLayout<sockaddr_in6>.size)
                    let n = withUnsafeMutablePointer(to: &from) {
                        $0.withMemoryRebound(to: Self.Address.self, capacity: 1) {
                            recvfrom(fd, &buffer, buffer.count, 0, $0, &size)
                        }
                    }
                    if n < 0 {
                        if errno != EAGAIN, errno != EINTR, errno != ECONNREFUSED { self?.isBroken = true }
                        return
                    }
                    if n > 0, let remote = Self.endpoint(from) { received(Data(buffer[0..<n]), remote) }
                }
            }
            source.resume()
        }

        func close() {
            isClosed = true
            source.cancel()
        }

        func clearRewriteCache() {
            rewritten.removeAll()
            rewriteFailedAt.removeAll()
        }

        func send(_ data: Data, to remote: JamEndpoint) {
            guard !isClosed else { return }
            if write(data, rewritten[remote] ?? Self.sockaddr(remote)) { return }
            switch errno {
            case EBADF, ENOTCONN, EPIPE:
                isBroken = true
            case ENETUNREACH, EHOSTUNREACH:
                // Some mobile networks only speak IPv6 (NAT64/DNS64). Resolve off-queue so we never stall the engine or UI.
                guard remote.isIPv4, rewritten[remote] == nil, !rewriting.contains(remote) else { return }
                let now = JamClock.now
                if let failedAt = rewriteFailedAt[remote], now - failedAt < 15 { return }
                rewriting.insert(remote)
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let address = Self.ipv6Form(of: remote)
                    guard let self else { return }
                    self.queue.async { [weak self] in
                        guard let self else { return }
                        self.rewriting.remove(remote)
                        guard !self.isClosed else { return }
                        if let address {
                            self.rewritten[remote] = address
                            _ = self.write(data, address)
                        } else {
                            self.rewriteFailedAt[remote] = JamClock.now
                        }
                    }
                }
            default:
                break
            }
        }

        private func write(_ data: Data, _ address: sockaddr_in6) -> Bool {
            var address = address
            let size = socklen_t(MemoryLayout<sockaddr_in6>.size)
            return data.withUnsafeBytes { raw in
                withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: Self.Address.self, capacity: 1) {
                        sendto(fd, raw.baseAddress, raw.count, 0, $0, size)
                    }
                }
            } >= 0
        }

        /// The address the outside sees packets coming from, unless a router changes it. "Connecting" a UDP socket only
        /// makes the system pick a route. Nothing is sent.
        func ownAddress(ipv6: Bool) -> JamEndpoint? {
            guard let probe = Self.makeFD(interface: interface) else { return nil }
            defer { Self.closeFD(probe) }
            let anywhere = ipv6 ? [0x20, 0x00] + [UInt8](repeating: 0, count: 13) + [1] : [192, 0, 2, 1]
            var target = Self.sockaddr(JamEndpoint(bytes: anywhere, port: 9)!)
            var size = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let connected = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: Self.Address.self, capacity: 1) { connect(probe, $0, size) }
            }
            if connected == 0 {
                var own = sockaddr_in6()
                let named = withUnsafeMutablePointer(to: &own) {
                    $0.withMemoryRebound(to: Self.Address.self, capacity: 1) { getsockname(probe, $0, &size) }
                }
                if named == 0, let found = Self.endpoint(own), found.isIPv4 != ipv6 {
                    return JamEndpoint(bytes: found.bytes, port: port)
                }
            }
            // Offline LAN fallback (e.g. car/plane hotspot with no internet route): read local Wi-Fi IPv4 directly.
            if !ipv6 && interface == nil {
                return Self.offlineLANIPv4(port: port)
            }
            return nil
        }

        private static func offlineLANIPv4(port: UInt16) -> JamEndpoint? {
            #if canImport(Darwin)
            var list: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&list) == 0, let first = list else { return nil }
            defer { freeifaddrs(list) }
            var fallback: JamEndpoint?
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let current = cursor {
                defer { cursor = current.pointee.ifa_next }
                let flags = Int32(current.pointee.ifa_flags)
                guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                      let addr = current.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
                let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let bytes = withUnsafeBytes(of: sin.sin_addr) { Array($0) }
                guard bytes.count == 4, !(bytes[0] == 169 && bytes[1] == 254),
                      let endpoint = JamEndpoint(bytes: bytes, port: port) else { continue }
                let ifName = String(cString: current.pointee.ifa_name)
                if ifName == "en0" { return endpoint }
                if fallback == nil && (ifName.hasPrefix("en") || ifName.hasPrefix("bridge")) {
                    fallback = endpoint
                }
            }
            return fallback
            #else
            return nil
            #endif
        }

        // MARK: System details

        #if canImport(Darwin)
        typealias Address = Darwin.sockaddr
        private static func closeFD(_ fd: Int32) { _ = Darwin.close(fd) }
        #else
        typealias Address = Glibc.sockaddr
        private static func closeFD(_ fd: Int32) { _ = Glibc.close(fd) }
        #endif

        private static func makeFD(interface: String?) -> Int32? {
            #if canImport(Darwin)
            let fd = socket(AF_INET6, SOCK_DGRAM, 0)
            #else
            let fd = socket(AF_INET6, Int32(SOCK_DGRAM.rawValue), 0)
            #endif
            guard fd >= 0 else { return nil }
            var off: Int32 = 0
            var on: Int32 = 1
            let int = socklen_t(MemoryLayout<Int32>.size)
            setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &off, int)
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, int)
            #if canImport(Darwin)
            setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, int)
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, int)
            #endif
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            if let interface {
                #if canImport(Darwin)
                var index = if_nametoindex(interface)
                guard index != 0, setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_BOUND_IF, &index, int) == 0 else {
                    closeFD(fd)
                    return nil
                }
                #else
                guard setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, interface, socklen_t(interface.utf8.count)) == 0 else {
                    closeFD(fd)
                    return nil
                }
                #endif
            }
            return fd
        }

        private static func sockaddr(_ e: JamEndpoint) -> sockaddr_in6 {
            var a = sockaddr_in6()
            #if canImport(Darwin)
            a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            #endif
            a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_port = e.port.bigEndian
            withUnsafeMutableBytes(of: &a.sin6_addr) { $0.copyBytes(from: e.bytes) }
            return a
        }

        private static func endpoint(_ a: sockaddr_in6) -> JamEndpoint? {
            JamEndpoint(bytes: withUnsafeBytes(of: a.sin6_addr) { Array($0) }, port: UInt16(bigEndian: a.sin6_port))
        }

        private static func ipv6Form(of e: JamEndpoint) -> sockaddr_in6? {
            #if canImport(Darwin)
            var hints = addrinfo()
            hints.ai_family = AF_INET6
            hints.ai_socktype = SOCK_DGRAM
            hints.ai_flags = AI_DEFAULT
            var found: UnsafeMutablePointer<addrinfo>?
            let text = e.bytes[12...].map(String.init).joined(separator: ".")
            guard getaddrinfo(text, String(e.port), &hints, &found) == 0, let first = found else { return nil }
            defer { freeaddrinfo(found) }
            guard first.pointee.ai_family == AF_INET6, let raw = first.pointee.ai_addr else { return nil }
            let address = raw.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            return endpoint(address)?.isIPv4 == false ? address : nil
            #else
            return nil
            #endif
        }
    }
}
