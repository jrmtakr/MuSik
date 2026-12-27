import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

// Jams connect the phones to each other, with nothing in between. This file is the part that decides what to send and
// where. It never touches the network itself, so tests can run whole Jams on made-up networks. JamLinkDriver moves
// the packets.
//
// - Every phone keeps knocking on every address it knows for every other phone. When both sides knock, their
//   firewalls let the other one in.
// - Phones tell each other about everyone in the Jam, so a friend only has to reach one phone to meet the rest.
// - Whatever a phone hears, it passes on. Two phones that can't reach each other still hear everything through a
//   friend that reaches both.
// - Phones compare what they have a few times a minute and fill in whatever is missing.

/// An internet address and port. IPv4 is kept in its IPv6 form (::ffff:a.b.c.d).
struct JamEndpoint: Hashable, Sendable, CustomStringConvertible {
    let bytes: [UInt8]
    let port: UInt16

    init?(bytes: [UInt8], port: UInt16) {
        guard port != 0 else { return nil }
        if bytes.count == 16 {
            self.bytes = bytes
        } else if bytes.count == 4 {
            self.bytes = [UInt8](repeating: 0, count: 10) + [0xff, 0xff] + bytes
        } else {
            return nil
        }
        self.port = port
    }

    var isIPv4: Bool {
        bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
    }

    var address: String {
        if isIPv4 { return bytes[12...].map(String.init).joined(separator: ".") }
        return stride(from: 0, to: 16, by: 2).map { String(Int(bytes[$0]) << 8 | Int(bytes[$0 + 1]), radix: 16) }.joined(separator: ":")
    }

    var description: String { isIPv4 ? "\(address):\(port)" : "[\(address)]:\(port)" }

    /// An address that means something outside the phone's own network.
    var isPublic: Bool {
        if isIPv4 {
            let a = bytes[12], b = bytes[13]
            return !(a == 0 || a == 10 || a == 127 || a >= 224
                || (a == 172 && (16...31).contains(b))
                || (a == 192 && b == 168)
                || (a == 169 && b == 254)
                || (a == 100 && (64...127).contains(b))
                || (a == 192 && b == 0 && bytes[14] == 0))
        }
        return bytes[0] & 0xe0 == 0x20
    }
}

typealias JamPeerID = UInt64

enum JamLinkID {
    /// The same phone always gets the same short ID, made from the longer one Jams already use.
    static func make(from senderID: String) -> JamPeerID? {
        guard !senderID.isEmpty else { return nil }
        let hash = senderID.uppercased().utf8.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        return max(1, hash)
    }
}

/// What an invite link carries: the key to the Jam and where to find the phone that sent it.
struct JamInvite: Equatable, Sendable {
    static let maxEndpoints = 8

    var key: Data
    var peerID: JamPeerID
    var isReply: Bool
    var endpoints: [JamEndpoint]
    /// Others in the Jam who are easy to reach from outside. Getting through to any one of them is enough.
    var others: [Friend] = []

    struct Friend: Equatable, Sendable {
        var id: JamPeerID
        var endpoints: [JamEndpoint]
    }

    var encoded: String {
        var w = JamWriter()
        w.u8(1)
        w.u8(isReply ? 1 : 0)
        w.raw(key)
        w.u64(peerID)
        w.endpoints(Array(endpoints.prefix(Self.maxEndpoints)))
        if !others.isEmpty {
            w.u8(UInt8(clamping: others.count))
            for friend in others.prefix(255) {
                w.u64(friend.id)
                w.endpoints(friend.endpoints)
            }
        }
        return w.data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init(key: Data, peerID: JamPeerID, isReply: Bool, endpoints: [JamEndpoint], others: [Friend] = []) {
        self.others = others
        self.key = key
        self.peerID = peerID
        self.isReply = isReply
        self.endpoints = endpoints
    }

    init?(encoded: String) {
        var s = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        guard let data = Data(base64Encoded: s) else { return nil }
        var r = JamReader(data)
        guard r.u8() == 1, let flags = r.u8(), let key = r.raw(JamSealer.keyLength),
              let id = r.u64(), let endpoints = r.endpoints() else { return nil }
        self.init(key: key, peerID: id, isReply: flags & 1 == 1, endpoints: endpoints)
        for _ in 0..<min(r.u8() ?? 0, 4) {
            guard let id = r.u64(), let endpoints = r.endpoints() else { break }
            others.append(Friend(id: id, endpoints: endpoints))
        }
    }
}

/// Locks every packet with the Jam's key, so only phones holding the invite can read or send anything.
struct JamSealer {
    static let keyLength = 16
    let seal: (Data) -> Data?
    let open: (Data) -> Data?

    static func newKey() -> Data {
        Data((0..<keyLength).map { _ in UInt8.random(in: 0...255) })
    }

    #if canImport(CryptoKit)
    init(key: Data) {
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: key), info: Data("musejrm.jam.v1".utf8), outputByteCount: 32
        )
        seal = { try? ChaChaPoly.seal($0, using: derived).combined }
        open = { packet in
            guard let box = try? ChaChaPoly.SealedBox(combined: packet) else { return nil }
            return try? ChaChaPoly.open(box, using: derived)
        }
    }
    #endif

    init(seal: @escaping (Data) -> Data?, open: @escaping (Data) -> Data?) {
        self.seal = seal
        self.open = open
    }
}

struct JamLinkedPeer: Equatable, Sendable {
    enum Reach: Equatable, Sendable {
        case direct
        /// This friend's phone passes things along.
        case through(JamPeerID)
        case lost
    }

    let id: JamPeerID
    let name: String
    let reach: Reach

    var isDirect: Bool { reach == .direct }
}

final class JamLinkCore {
    /// Which of this phone's sockets a packet goes through (Wi-Fi, mobile data, a nearby phone).
    typealias PortID = Int
    /// Ports from here on are single links to one phone next to this one (phone-to-phone Wi-Fi, Bluetooth), not sockets
    /// that reach the internet. Nobody knocks through those.
    static let firstSidePort: PortID = 2
    /// Bluetooth is slow, so it steps back when there's another way that is about as quick.
    static let bluetoothPort: PortID = 3

    // Where things go out. Set before use.
    var send: (PortID, JamEndpoint, Data) -> Void = { _, _, _ in }
    /// A message that every phone in the Jam gets, once each, in the order its sender sent them.
    var onMessage: (Data) -> Void = { _ in }
    /// Short-lived state such as the playing position. Only the newest matters.
    var onLive: (Data) -> Void = { _ in }
    /// Straight from one phone, sent once and never passed on. Pieces of songs go this way.
    var onDirect: (JamPeerID, Data) -> Void = { _, _ in }
    var onPeersChanged: () -> Void = {}

    let selfID: JamPeerID
    let isHost: Bool

    private struct Path {
        var lastHeard: TimeInterval
        var confirmedAt: TimeInterval?
        var lastPing: TimeInterval = 0
        /// The other phone's last timestamp and when it got here, echoed back so it can measure the trip.
        var echo: (stamp: TimeInterval, arrived: TimeInterval)?
        /// Newest last: trip time, and how far the other phone's clock is ahead of this one's.
        var samples: [(rtt: TimeInterval, offset: TimeInterval, at: TimeInterval)] = []
    }

    private struct PathKey: Hashable {
        let port: PortID
        let remote: JamEndpoint
    }

    private struct RosterEntry {
        var version: UInt64
        var name: String
        var removed: Bool
        var endpoints: [JamEndpoint]
    }

    private struct Peer {
        var paths: [PathKey: Path] = [:]
        var lastProbe: TimeInterval = 0
        var urgentUntil: TimeInterval = 0
        var firstTried: TimeInterval
        var wasLinked = false
        var lastRosterSent: TimeInterval = 0
        var lastAck: TimeInterval = 0
        var resent: [MessageKey: TimeInterval] = [:]
        var hostClock: (hops: UInt8, offset: TimeInterval)?
        /// Locked and paused: iOS put the app to sleep, or is about to. Bluetooth still gets through and wakes it.
        var isResting = false
        /// Everyone this phone says it can reach, and over how many phones.
        var reaches: [JamPeerID: UInt8] = [:]
    }

    private struct MessageKey: Hashable {
        let origin: UInt64
        let seq: UInt32
    }

    private struct OriginLog {
        var messages: [Data] = [] // messages[0] is seq 1
        var early: [UInt32: Data] = [:]
        var parts: [UInt32: [Int: Data]] = [:]
        var partsAt: [UInt32: TimeInterval] = [:]
        var have: UInt32 { UInt32(messages.count) }
    }

    private let sealer: JamSealer
    private let origin: UInt64
    private var name: String
    private var ports: Set<PortID> = []
    private var roster: [JamPeerID: RosterEntry] = [:]
    private var peers: [JamPeerID: Peer] = [:]
    private var banned: Set<JamPeerID> = []
    private var removedAt: [JamPeerID: TimeInterval] = [:]
    private var logs: [UInt64: OriginLog] = [:]
    private var live: [UInt64: (seq: UInt32, body: Data, wakes: Bool)] = [:]
    private var liveSeq: UInt32 = 0
    private var localEndpoints: [JamEndpoint] = []
    private var seenAs: [(endpoint: JamEndpoint, at: TimeInterval)] = []
    private var now: TimeInterval = 0
    private var left = false
    private var isResting = false

    // How often things happen, in seconds.
    static let linkTimeout = 12.0
    private static let pingEvery = 2.0
    private static let sparePathPingEvery = 10.0
    private static let otherPathsEvery = 15.0
    static let chunk = 1050
    private static let resendAfter = 0.4
    private static let resendBatch = 48

    init(selfID: JamPeerID, name: String, isHost: Bool, sealer: JamSealer, now: TimeInterval,
         origin: UInt64 = .random(in: 1...UInt64.max)) {
        self.selfID = selfID
        self.name = name
        self.isHost = isHost
        self.sealer = sealer
        self.origin = origin
        self.now = now
        roster[selfID] = RosterEntry(version: Self.version(now), name: name, removed: false, endpoints: [])
    }

    // MARK: - From the app

    func setPorts(_ ids: Set<PortID>) {
        ports = ids
        for (id, peer) in peers {
            peers[id]!.paths = peer.paths.filter { ids.contains($0.key.port) || $0.key.port >= Self.firstSidePort }
        }
    }

    /// This phone's own addresses, and any its router handed out. Call again whenever the network changes.
    func setLocalEndpoints(_ endpoints: [JamEndpoint], now: TimeInterval, force: Bool = false) {
        self.now = now
        guard force || endpoints != localEndpoints else { return }
        localEndpoints = endpoints
        seenAs.removeAll()
        refreshOwnEntry()
        nudge(now: now)
    }

    /// The addresses to put in an invite or a reply.
    var ownEndpoints: [JamEndpoint] { roster[selfID]?.endpoints ?? [] }

    /// Adds the phone behind an invite or a reply and starts knocking.
    func add(_ invite: JamInvite, now: TimeInterval) {
        self.now = now
        for friend in [JamInvite.Friend(id: invite.peerID, endpoints: invite.endpoints)] + invite.others {
            guard friend.id != selfID, !banned.contains(friend.id) else { continue }
            var entry = roster[friend.id] ?? RosterEntry(version: 0, name: "", removed: false, endpoints: [])
            entry.removed = false
            entry.endpoints = Array((friend.endpoints + entry.endpoints.filter { !friend.endpoints.contains($0) })
                .prefix(JamInvite.maxEndpoints))
            roster[friend.id] = entry
            ensurePeer(friend.id)
            peers[friend.id]?.urgentUntil = now + 90
        }
        tick(now: now)
    }

    /// Friends whose home router lets others in. A link that names them works even when this phone can't be reached.
    var openFriends: [JamInvite.Friend] {
        linkedIDs().compactMap { id in
            let known = roster[id]?.endpoints ?? []
            guard let open = known.first(where: { $0.isIPv4 && $0.isPublic }) else { return nil }
            return .init(id: id, endpoints: [open] + known.filter { !$0.isIPv4 && $0.isPublic }.prefix(1))
        }.sorted { $0.id < $1.id }.prefix(2).map { $0 }
    }

    /// A link to a phone right next to this one opened.
    func openSide(to id: JamPeerID, port: PortID, remote: JamEndpoint, now: TimeInterval) {
        self.now = now
        guard id != selfID, !banned.contains(id) else { return }
        if roster[id] == nil { roster[id] = RosterEntry(version: 0, name: "", removed: false, endpoints: []) }
        roster[id]!.removed = false
        ensurePeer(id)
        let key = PathKey(port: port, remote: remote)
        peers[id]!.paths[key] = Path(lastHeard: now)
        ping(id, key, wantReply: true)
    }

    func closeSide(port: PortID, remote: JamEndpoint, now: TimeInterval) {
        self.now = now
        for id in peers.keys { peers[id]!.paths[PathKey(port: port, remote: remote)] = nil }
        tick(now: now)
    }

    /// Knocks hard on everyone again: the network changed, or the app came back.
    func nudge(now: TimeInterval) {
        self.now = now
        for id in peers.keys { peers[id]?.urgentUntil = now + 20 }
        tick(now: now)
    }

    func publish(_ body: Data, now: TimeInterval) {
        self.now = now
        logs[origin, default: OriginLog()].messages.append(body)
        let seq = logs[origin]!.have
        for id in linkedIDs() { sendMessage(origin: origin, seq: seq, body: body, to: id) }
    }

    func sendDirect(_ body: Data, to id: JamPeerID, now: TimeInterval) {
        self.now = now
        guard body.count <= Self.chunk, !left, let key = bestPath(id)?.key else { return }
        var w = packet(Kind.direct)
        w.raw(body)
        transmit(w, key)
    }

    /// How long a packet takes to a friend and back, for friends this phone reaches without anyone in between.
    func directLink(to id: JamPeerID) -> (trip: TimeInterval, isBluetooth: Bool)? {
        bestPath(id).map { (peers[id]!.paths[$0.key]?.samples.map(\.rtt).min() ?? $0.rtt, $0.key.port == Self.bluetoothPort) }
    }

    var directFriends: [JamPeerID] { linkedIDs() }

    /// Bodies over `chunk` bytes don't fit in one packet and are refused. `wakes` is for what a sleeping phone has to
    /// know right away, such as the music starting. It misses the rest until it's awake.
    @discardableResult
    func publishLive(_ body: Data, wakes: Bool = false, now: TimeInterval) -> Bool {
        self.now = now
        guard body.count <= Self.chunk else { return false }
        liveSeq += 1
        live[origin] = (liveSeq, body, wakes)
        for id in linkedIDs() { sendLive(origin: origin, to: id) }
        return true
    }

    /// iOS is about to put this phone's app to sleep, or it's awake again. Phones next to this one stop pinging it in
    /// the meantime, because every packet over Bluetooth would wake it up.
    func setResting(_ resting: Bool, now: TimeInterval) {
        self.now = now
        guard resting != isResting, !left else { return }
        isResting = resting
        guard resting else { return nudge(now: now) }
        for (id, peer) in peers {
            for key in peer.paths.keys where key.port >= Self.firstSidePort { ping(id, key, wantReply: false) }
        }
    }

    func rename(_ newName: String, now: TimeInterval) {
        self.now = now
        guard newName != name else { return }
        name = newName
        refreshOwnEntry(force: true)
    }

    /// Stops talking to a phone, and tells the others to do the same.
    func remove(_ id: JamPeerID, now: TimeInterval) {
        self.now = now
        banned.insert(id)
        let old = roster[id]
        roster[id] = RosterEntry(version: max(old?.version ?? 0, Self.version(now)) + 1, name: old?.name ?? "",
                                 removed: true, endpoints: [])
        peers[id] = nil
        for other in linkedIDs() { sendRoster(to: other) }
        onPeersChanged()
    }

    func leave(now: TimeInterval) {
        self.now = now
        roster[selfID] = RosterEntry(version: max(roster[selfID]!.version + 1, Self.version(now)), name: name,
                                     removed: true, endpoints: [])
        for id in linkedIDs() { sendRoster(to: id); sendRoster(to: id) }
        left = true
    }

    var peerList: [JamLinkedPeer] {
        roster.compactMap { id, entry in
            guard id != selfID, !entry.removed else { return nil }
            return JamLinkedPeer(id: id, name: entry.name, reach: reach(id))
        }.sorted { $0.id < $1.id }
    }

    private func reach(_ id: JamPeerID) -> JamLinkedPeer.Reach {
        if isLinked(id) { return .direct }
        return reachable()[id].map { .through($0.via) } ?? .lost
    }

    /// Everyone this phone gets through to. What a phone only reaches through `skipped` is left out, so two phones
    /// can't each believe the other one still reaches somebody who left.
    private func reachable(excluding skipped: JamPeerID? = nil) -> [JamPeerID: (hops: UInt8, via: JamPeerID)] {
        var found: [JamPeerID: (hops: UInt8, via: JamPeerID)] = [:]
        for id in linkedIDs() where id != skipped {
            found[id] = (1, id)
            for (far, hops) in peers[id]!.reaches where far != selfID && far != skipped && hops < 6 {
                if hops + 1 < found[far]?.hops ?? 255 { found[far] = (hops + 1, id) }
            }
        }
        return found
    }

    var hasDirectLink: Bool { !linkedIDs().isEmpty }

    /// How far the host's clock is ahead of this phone's, so everyone can play the same moment of the song.
    var hostClockOffset: TimeInterval? { hostClock()?.offset }

    // MARK: - From the network

    /// Call about four times a second.
    func tick(now: TimeInterval) {
        self.now = now
        guard !left, !isResting else { return }
        for id in peers.keys {
            let linked = isLinked(id)
            if peers[id]!.wasLinked != linked {
                peers[id]!.wasLinked = linked
                if linked {
                    sendRoster(to: id)
                    for source in live.keys { sendLive(origin: source, to: id) }
                } else {
                    peers[id]!.urgentUntil = now + 20
                    peers[id]!.firstTried = now
                }
                onPeersChanged()
            }

            // Forget paths that have been silent for long, and keep the good ones open.
            // A side link stays until it's closed.
            peers[id]!.paths = peers[id]!.paths.filter {
                now - $0.value.lastHeard < 60 || $0.key.port >= Self.firstSidePort
            }
            let best = bestPath(id)?.key
            for (key, path) in peers[id]!.paths where !(peers[id]!.isResting && key.port >= Self.firstSidePort) {
                let every = key == best || path.confirmedAt == nil || best == nil ? Self.pingEvery : Self.sparePathPingEvery
                if now - path.lastPing >= every { ping(id, key, wantReply: true) }
            }

            // Knock on every known address: often while there's no link, now and then to find a better one.
            let every: TimeInterval
            if linked {
                every = Self.otherPathsEvery
            } else if now < peers[id]!.urgentUntil {
                every = 0.5
            } else {
                every = now - peers[id]!.firstTried < 600 ? 2 : 10
            }
            if now - peers[id]!.lastProbe >= every {
                peers[id]!.lastProbe = now
                for endpoint in roster[id]?.endpoints ?? [] {
                    for port in ports where peers[id]!.paths[PathKey(port: port, remote: endpoint)] == nil {
                        sendPing(to: id, PathKey(port: port, remote: endpoint), echo: nil, wantReply: true)
                    }
                }
            }
        }
        if seenAs.contains(where: { now - $0.at > 120 }) {
            seenAs.removeAll { now - $0.at > 120 }
            refreshOwnEntry()
        }
        // Expire stale incomplete multi-part message buffers after 30s so flaky links cannot leak memory.
        for originKey in logs.keys {
            if logs[originKey]!.partsAt.values.contains(where: { now - $0 > 30 }) {
                let expired = logs[originKey]!.partsAt.filter { now - $0.value > 30 }.map(\.key)
                for seq in expired {
                    logs[originKey]!.parts[seq] = nil
                    logs[originKey]!.partsAt[seq] = nil
                }
            }
        }
    }

    func receive(_ packet: Data, port: PortID, from remote: JamEndpoint, now: TimeInterval) {
        self.now = now
        guard !left, let plain = sealer.open(packet) else { return }
        var r = JamReader(plain)
        guard let kind = r.u8(), let sender = r.u64(), sender != selfID, !banned.contains(sender) else { return }
        if roster[sender]?.removed == true {
            // Stray packets from someone who just left are ignored. Later ones mean they came back.
            guard now - (removedAt[sender] ?? 0) > 3 else { return }
            roster[sender]!.removed = false
            onPeersChanged()
        }

        // Knowing the key is what lets a phone in, so a friend who only has the invite can simply show up.
        if roster[sender] == nil {
            roster[sender] = RosterEntry(version: 0, name: "", removed: false, endpoints: [])
        }
        ensurePeer(sender)
        let key = PathKey(port: port, remote: remote)
        var path = peers[sender]!.paths[key] ?? Path(lastHeard: now)
        path.lastHeard = now
        peers[sender]!.paths[key] = path

        switch kind {
        case Kind.ping: receivePing(&r, sender, key)
        case Kind.roster: receiveRoster(&r)
        case Kind.message: receiveMessage(&r, sender)
        case Kind.live: receiveLive(&r, sender)
        case Kind.direct: onDirect(sender, r.rest())
        default: break
        }
    }

    // MARK: - Pings

    private enum Kind {
        static let ping: UInt8 = 1
        static let roster: UInt8 = 2
        static let message: UInt8 = 3
        static let live: UInt8 = 4
        static let direct: UInt8 = 5
    }

    private func ping(_ id: JamPeerID, _ key: PathKey, wantReply: Bool) {
        peers[id]?.paths[key]?.lastPing = now
        sendPing(to: id, key, echo: peers[id]?.paths[key]?.echo, wantReply: wantReply)
    }

    private func sendPing(to id: JamPeerID, _ key: PathKey, echo: (stamp: TimeInterval, arrived: TimeInterval)?,
                          wantReply: Bool) {
        var w = packet(Kind.ping)
        w.u8((wantReply ? 1 : 0) | (isResting ? 2 : 0))
        w.f64(now)
        w.f64(echo?.stamp ?? 0)
        w.f64(echo.map { now - $0.arrived } ?? 0)
        w.endpoints([key.remote])
        let clock = hostClock(excluding: id)
        w.u8(clock?.hops ?? 255)
        w.f64(clock?.offset ?? 0)
        w.u64(rosterDigest())
        let known = logs.filter { $0.value.have > 0 }.prefix(60)
        w.u8(UInt8(known.count))
        for (source, log) in known {
            w.u64(source)
            w.u32(log.have)
        }
        let others = reachable(excluding: id).prefix(30)
        w.u8(UInt8(others.count))
        for (far, how) in others {
            w.u64(far)
            w.u8(how.hops)
        }
        transmit(w, key)
    }

    private func receivePing(_ r: inout JamReader, _ sender: JamPeerID, _ key: PathKey) {
        guard let flags = r.u8(), let stamp = r.f64(), let echoed = r.f64(), let held = r.f64(),
              let seen = r.endpoints(), let hops = r.u8(), let hostOffset = r.f64(), let digest = r.u64(),
              let count = r.u8() else { return }
        var theirs: [UInt64: UInt32] = [:]
        for _ in 0..<count {
            guard let source = r.u64(), let have = r.u32() else { return }
            theirs[source] = have
        }
        var reaches: [JamPeerID: UInt8] = [:]
        for _ in 0..<(r.u8() ?? 0) {
            guard let far = r.u64(), let hops = r.u8() else { return }
            reaches[far] = hops
        }
        let changed = peers[sender]!.reaches != reaches
        peers[sender]!.reaches = reaches
        defer { if changed { onPeersChanged() } }

        // Only the newest ping counts: one that took a detour may be from before.
        let isNewest = peers[sender]!.paths.values.allSatisfy { ($0.echo?.stamp ?? 0) <= stamp }
        if isNewest { peers[sender]!.isResting = flags & 2 == 2 }
        peers[sender]!.paths[key]!.echo = (stamp, now)
        peers[sender]!.hostClock = hops < 8 ? (hops, hostOffset) : nil
        if echoed != 0 {
            let rtt = now - echoed - held
            if rtt >= 0, rtt < 10 {
                peers[sender]!.paths[key]!.confirmedAt = now
                var samples = peers[sender]!.paths[key]!.samples
                samples.append((rtt, stamp + rtt / 2 - now, now))
                peers[sender]!.paths[key]!.samples = Array(samples.suffix(8))
            }
        }
        // The friend sees this phone's outside address, which this phone can't look up for itself.
        if let mine = seen.first, mine.isPublic, !localEndpoints.contains(mine) {
            if let i = seenAs.firstIndex(where: { $0.endpoint == mine }) {
                seenAs[i].at = now
            } else if seenAs.count < 3 {
                // Some networks show every friend a different address. Those would never settle, so three is plenty.
                seenAs.append((mine, now))
                refreshOwnEntry()
            }
        }
        if digest != rosterDigest() { sendRoster(to: sender) }
        if flags & 1 == 1 { ping(sender, key, wantReply: peers[sender]!.paths[key]!.confirmedAt == nil) }

        var budget = Self.resendBatch
        for (source, log) in logs {
            let theirHave = theirs[source] ?? 0
            guard theirHave < log.have else { continue }
            var seq = theirHave + 1
            while seq <= log.have, budget > 0 {
                let wanted = MessageKey(origin: source, seq: seq)
                if now - (peers[sender]!.resent[wanted] ?? -1) >= Self.resendAfter {
                    budget -= sendMessage(origin: source, seq: seq, body: log.messages[Int(seq) - 1], to: sender)
                }
                if seq == .max { break }
                seq += 1
            }
        }
        peers[sender]!.resent = peers[sender]!.resent.filter { $0.key.seq > (theirs[$0.key.origin] ?? 0) }
    }

    // MARK: - Who's in the Jam

    private func rosterDigest() -> UInt64 {
        roster.reduce(0) { $0 ^ (($1.key &* 0x9E37_79B9_7F4A_7C15) ^ ($1.value.version &* 0xC2B2_AE3D_27D4_EB4F)) }
    }

    private func sendRoster(to id: JamPeerID) {
        guard let key = bestPath(id)?.key ?? peers[id]?.paths.max(by: { $0.value.lastHeard < $1.value.lastHeard })?.key,
              now - (peers[id]?.lastRosterSent ?? 0) >= 0.3 || roster[selfID]!.removed else { return }
        peers[id]?.lastRosterSent = now
        var w = packet(Kind.roster)
        for (entryID, entry) in roster {
            var e = JamWriter()
            e.u64(entryID)
            e.u64(entry.version)
            e.u8((entry.removed ? 1 : 0) | (banned.contains(entryID) ? 2 : 0))
            e.text(entry.name)
            e.endpoints(entry.endpoints)
            if w.data.count + e.data.count > Self.chunk {
                transmit(w, key)
                w = packet(Kind.roster)
            }
            w.raw(e.data)
        }
        transmit(w, key)
    }

    private func receiveRoster(_ r: inout JamReader) {
        var changed = false
        while let id = r.u64(), let version = r.u64(), let flags = r.u8(), let text = r.text(),
              let endpoints = r.endpoints() {
            guard version > (roster[id]?.version ?? 0) || roster[id] == nil else { continue }
            let removed = flags & 1 == 1
            if id == selfID {
                // An older copy of this phone from before a restart is still going around. Outrank it.
                if version >= roster[selfID]!.version, !removed { roster[selfID]!.version = version + 1 }
                continue
            }
            if banned.contains(id), !removed { continue }
            if flags & 2 == 2 { banned.insert(id) }
            roster[id] = RosterEntry(version: version, name: text, removed: removed, endpoints: endpoints)
            changed = true
            if removed {
                peers[id] = nil
                removedAt[id] = now
            } else {
                let isNew = peers[id] == nil
                ensurePeer(id)
                if isNew || !isLinked(id) { peers[id]!.urgentUntil = now + 20 }
            }
        }
        if changed {
            onPeersChanged()
            for id in linkedIDs() { sendRoster(to: id) }
        }
    }

    private func refreshOwnEntry(force: Bool = false) {
        let all = localEndpoints + seenAs.map(\.endpoint)
        let endpoints = Array(all.prefix(JamInvite.maxEndpoints))
        guard force || endpoints != roster[selfID]!.endpoints || name != roster[selfID]!.name else { return }
        roster[selfID] = RosterEntry(version: max(roster[selfID]!.version + 1, Self.version(now)), name: name,
                                     removed: false, endpoints: endpoints)
        for id in linkedIDs() { sendRoster(to: id) }
    }

    private static func version(_ now: TimeInterval) -> UInt64 { UInt64(max(1, now * 1000)) }

    // MARK: - Messages

    @discardableResult
    private func sendMessage(origin source: UInt64, seq: UInt32, body: Data, to id: JamPeerID) -> Int {
        guard let key = bestPath(id)?.key else { return 0 }
        peers[id]!.resent[MessageKey(origin: source, seq: seq)] = now
        let total = max(1, (body.count + Self.chunk - 1) / Self.chunk)
        guard total <= Int(UInt16.max) else { return 0 }
        for part in 0..<total {
            var w = packet(Kind.message)
            w.u64(source)
            w.u32(seq)
            w.u16(UInt16(part))
            w.u16(UInt16(total))
            let start = body.startIndex + part * Self.chunk
            w.raw(body[start..<min(start + Self.chunk, body.endIndex)])
            transmit(w, key)
        }
        return total
    }

    private func receiveMessage(_ r: inout JamReader, _ sender: JamPeerID) {
        guard let source = r.u64(), let seq = r.u32(), let part = r.u16(), let total = r.u16(), total > 0,
              part < total, seq > 0 else { return }
        var log = logs[source, default: OriginLog()]
        defer { acknowledge(sender) }
        guard seq > log.have, log.early[seq] == nil, seq - log.have < 5000 else { return }
        if log.parts[seq] == nil, log.parts.count >= 32 {
            if let oldest = log.partsAt.min(by: { $0.value < $1.value })?.key {
                log.parts[oldest] = nil
                log.partsAt[oldest] = nil
            }
        }
        log.parts[seq, default: [:]][Int(part)] = r.rest()
        log.partsAt[seq] = now
        guard let parts = log.parts[seq], parts.count == Int(total) else {
            logs[source] = log
            return
        }
        log.parts[seq] = nil
        log.partsAt[seq] = nil
        let body = (0..<Int(total)).reduce(into: Data()) { $0.append(parts[$1] ?? Data()) }
        if log.early.count >= 256, let farthest = log.early.keys.max(), farthest > seq {
            log.early[farthest] = nil
        }
        log.early[seq] = body
        var ready: [Data] = []
        while let next = log.early.removeValue(forKey: log.have + 1) {
            log.messages.append(next)
            ready.append(next)
        }
        logs[source] = log
        for id in linkedIDs() where id != sender { sendMessage(origin: source, seq: seq, body: body, to: id) }
        ready.forEach(onMessage)
    }

    /// Tells the sender what arrived, so it knows whether to send anything again.
    private func acknowledge(_ id: JamPeerID) {
        guard now - peers[id]!.lastAck >= 0.1, let key = bestPath(id)?.key else { return }
        peers[id]!.lastAck = now
        ping(id, key, wantReply: false)
    }

    private func sendLive(origin source: UInt64, to id: JamPeerID) {
        guard let state = live[source], state.wakes || !peers[id]!.isResting, let key = bestPath(id)?.key else { return }
        var w = packet(Kind.live)
        w.u64(source)
        w.u32(state.seq)
        w.u8(state.wakes ? 1 : 0)
        w.raw(state.body)
        transmit(w, key)
    }

    private func receiveLive(_ r: inout JamReader, _ sender: JamPeerID) {
        guard let source = r.u64(), let seq = r.u32(), let flags = r.u8(), source != origin,
              seq > (live[source]?.seq ?? 0) else { return }
        let body = r.rest()
        live[source] = (seq, body, flags & 1 == 1)
        for id in linkedIDs() where id != sender { sendLive(origin: source, to: id) }
        onLive(body)
    }

    // MARK: - Helpers

    private func ensurePeer(_ id: JamPeerID) {
        if peers[id] == nil { peers[id] = Peer(urgentUntil: now + 20, firstTried: now) }
    }

    private func bestPath(_ id: JamPeerID) -> (key: PathKey, rtt: TimeInterval)? {
        guard let paths = peers[id]?.paths else { return nil }
        // Only Bluetooth reaches a phone whose app is asleep.
        if peers[id]!.isResting, let side = paths.first(where: { $0.key.port == Self.bluetoothPort && $0.value.confirmedAt != nil }) {
            return (side.key, side.value.samples.map(\.rtt).min() ?? 0)
        }
        var best: (key: PathKey, rtt: TimeInterval)?
        for (key, path) in paths {
            guard path.confirmedAt != nil, now - path.lastHeard < Self.linkTimeout,
                  let rtt = path.samples.map(\.rtt).min() else { continue }
            // A path that has gone quiet loses to one that hasn't.
            let cost = rtt + (key.port == Self.bluetoothPort ? 0.05 : 0)
                + (now - path.lastHeard > 2.5 * Self.pingEvery ? 100 : 0)
            if best == nil || cost < best!.rtt { best = (key, cost) }
        }
        return best.map { ($0.key, $0.rtt >= 100 ? $0.rtt - 100 : $0.rtt) }
    }

    private func isLinked(_ id: JamPeerID) -> Bool { bestPath(id) != nil }

    private func linkedIDs() -> [JamPeerID] { peers.keys.filter { isLinked($0) } }

    private func hostClock(excluding skipped: JamPeerID? = nil) -> (hops: UInt8, offset: TimeInterval)? {
        if isHost { return (0, 0) }
        var best: (hops: UInt8, offset: TimeInterval)?
        for (id, peer) in peers where id != skipped {
            guard let theirs = peer.hostClock, let key = bestPath(id)?.key,
                  let sample = peer.paths[key]?.samples.min(by: { $0.rtt < $1.rtt }) else { continue }
            if best == nil || theirs.hops + 1 < best!.hops { best = (theirs.hops + 1, theirs.offset + sample.offset) }
        }
        return best
    }

    private func packet(_ kind: UInt8) -> JamWriter {
        var w = JamWriter()
        w.u8(kind)
        w.u64(selfID)
        return w
    }

    private func transmit(_ w: JamWriter, _ key: PathKey) {
        guard let sealed = sealer.seal(w.data) else { return }
        send(key.port, key.remote, sealed)
    }
}

// MARK: - Packing numbers into packets

struct JamWriter {
    private(set) var data = Data()

    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func f64(_ v: Double) { u64(v.bitPattern) }
    mutating func raw(_ v: Data) { data.append(v) }

    mutating func text(_ v: String) {
        var bytes = Array(v.utf8.prefix(60))
        while !bytes.isEmpty, String(validatingUTF8: bytes.map { CChar(bitPattern: $0) } + [0]) == nil { bytes.removeLast() }
        u8(UInt8(bytes.count))
        data.append(contentsOf: bytes)
    }

    mutating func endpoints(_ list: [JamEndpoint]) {
        u8(UInt8(list.count))
        for e in list {
            u8(e.isIPv4 ? 4 : 6)
            data.append(contentsOf: e.isIPv4 ? Array(e.bytes[12...]) : e.bytes)
            u16(e.port)
        }
    }
}

struct JamReader {
    private let bytes: [UInt8]
    private var at = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    private mutating func take(_ n: Int) -> ArraySlice<UInt8>? {
        guard n >= 0, bytes.count - at >= n else { return nil }
        defer { at += n }
        return bytes[at..<at + n]
    }

    mutating func u8() -> UInt8? { take(1)?.first }
    mutating func u16() -> UInt16? { take(2)?.reduce(0) { $0 << 8 | UInt16($1) } }
    mutating func u32() -> UInt32? { take(4)?.reduce(0) { $0 << 8 | UInt32($1) } }
    mutating func u64() -> UInt64? { take(8)?.reduce(0) { $0 << 8 | UInt64($1) } }

    /// Refuses anything that isn't an ordinary number.
    mutating func f64() -> Double? {
        guard let v = u64().map(Double.init(bitPattern:)), v.isFinite else { return nil }
        return v
    }

    mutating func raw(_ n: Int) -> Data? { take(n).map { Data($0) } }
    mutating func rest() -> Data { Data(take(bytes.count - at) ?? []) }

    mutating func text() -> String? {
        guard let n = u8(), let b = take(Int(n)) else { return nil }
        return String(decoding: b, as: UTF8.self)
    }

    mutating func endpoints() -> [JamEndpoint]? {
        guard let n = u8(), n <= 16 else { return nil }
        var list: [JamEndpoint] = []
        for _ in 0..<n {
            guard let family = u8(), family == 4 || family == 6, let b = take(family == 4 ? 4 : 16), let port = u16()
            else { return nil }
            if let e = JamEndpoint(bytes: Array(b), port: port) { list.append(e) }
        }
        return list
    }
}
