import XCTest
@testable import MusicPlayer

/// Whole Jams on made-up networks: firewalls, blocked phones, lost packets and phones that change networks.
final class JamLinkCoreTests: XCTestCase {

    // MARK: - One tap or two

    func testOneTapIsEnoughWhenTheHostCanBeReached() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .open)
        let guest = net.phone("Guest", wall: .remembersWho)
        guest.core.add(host.invite, now: net.now)
        net.run(3)
        XCTAssertTrue(net.linked(host, guest))
    }

    func testTwoFirewalledPhonesNeedTheReplyAndThenLinkFast() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .remembersWho)
        let guest = net.phone("Guest", wall: .remembersWho)
        guest.core.add(host.invite, now: net.now)
        net.run(180) // the host doesn't see the reply for three minutes
        XCTAssertFalse(net.linked(host, guest))
        host.core.add(guest.reply, now: net.now)
        net.run(4)
        XCTAssertTrue(net.linked(host, guest))
    }

    func testAFriendOnlyHasToReachOnePhoneToMeetEveryone() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .remembersWho)
        let guests = (0..<5).map { net.phone("Guest \($0)", wall: .remembersWho) }
        net.swapLinks(host, guests[0])
        net.run(4)
        // Everyone else swaps with a guest, never with the host.
        for g in guests.dropFirst() { net.swapLinks(guests[0], g) }
        net.run(12)
        for (i, a) in net.phones.enumerated() {
            for b in net.phones[(i + 1)...] { XCTAssertTrue(net.linked(a, b), "\(a.name) - \(b.name)") }
        }
        XCTAssertEqual(host.core.peerList.count, 5)
        XCTAssertEqual(Set(host.core.peerList.map(\.name)), Set(guests.map(\.name)))
    }

    // MARK: - Friends as the bridge

    func testPhonesThatCannotReachEachOtherHearEverythingThroughAFriend() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .remembersWho)
        let bridge = net.phone("Bridge", wall: .open)
        let guest = net.phone("Guest", wall: .remembersWho)
        net.block(host, guest)
        net.swapLinks(host, bridge)
        net.swapLinks(bridge, guest)
        net.run(6)
        XCTAssertFalse(net.linked(host, guest))
        host.core.publish(Data("play".utf8), now: net.now)
        guest.core.publish(Data("add song".utf8), now: net.now)
        XCTAssertTrue(host.core.publishLive(Data("0:42".utf8), now: net.now))
        net.run(1)
        XCTAssertEqual(guest.messages, ["play"])
        XCTAssertEqual(host.messages, ["add song"])
        XCTAssertEqual(guest.live.last, "0:42")
        XCTAssertEqual(guest.core.peerList.first { $0.name == "Host" }?.reach, .through(bridge.core.selfID))
        XCTAssertEqual(bridge.core.peerList.map(\.isDirect), [true, true])

        net.sleep(bridge)
        net.run(30)
        XCTAssertEqual(guest.core.peerList.map(\.reach), [.lost, .lost])
    }

    func testTheJamGoesOnWhenTheHubLeaves() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .remembersWho)
        let a = net.phone("A", wall: .remembersWho)
        let b = net.phone("B", wall: .remembersWho)
        net.swapLinks(host, a)
        net.swapLinks(host, b)
        net.run(8)
        net.sleep(host)
        a.core.publish(Data("still here".utf8), now: net.now)
        net.run(1)
        XCTAssertEqual(b.messages, ["still here"])
    }

    // MARK: - Nothing gets lost

    func testEverythingArrivesOnceAndInOrderOnABadConnection() {
        let net = FakeNet()
        net.loss = 0.25
        net.delay = 0.02...0.4
        let host = net.phone("Host", isHost: true, wall: .remembersWho)
        let guests = (0..<3).map { net.phone("Guest \($0)", wall: .remembersWho) }
        for g in guests { net.swapLinks(host, g) }
        net.run(20)
        let big = String(repeating: "queue ", count: 5000) // 30 KB, like a long queue
        host.core.publish(Data(big.utf8), now: net.now)
        for i in 0..<40 {
            host.core.publish(Data("h\(i)".utf8), now: net.now)
            guests[i % 3].core.publish(Data("g\(i)".utf8), now: net.now)
            net.run(0.25)
        }
        net.run(60)
        for (n, g) in guests.enumerated() {
            XCTAssertEqual(g.messages.filter { !$0.hasPrefix("g") }, [big] + (0..<40).map { "h\($0)" })
            for other in 0..<3 where other != n {
                XCTAssertEqual(g.messages.filter { $0.hasPrefix("g") && Int($0.dropFirst())! % 3 == other },
                               (0..<40).filter { $0 % 3 == other }.map { "g\($0)" })
            }
        }
        XCTAssertEqual(host.messages.count, 40)
    }

    func testALateFriendAndASleepingPhoneBothCatchUp() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .remembersWho)
        let a = net.phone("A", wall: .remembersWho)
        net.swapLinks(host, a)
        net.run(4)
        net.sleep(a)
        for i in 0..<300 { host.core.publish(Data("\(i)".utf8), now: net.now) }
        net.run(300)
        XCTAssertFalse(net.linked(host, a))
        net.wake(a)
        let late = net.phone("Late", wall: .remembersWho)
        net.swapLinks(host, late)
        net.run(15)
        XCTAssertTrue(net.linked(host, a))
        XCTAssertEqual(a.messages, (0..<300).map(String.init))
        XCTAssertEqual(late.messages, (0..<300).map(String.init))
    }

    // MARK: - Changing networks

    func testSwitchingNetworksKeepsTheJamWhenMobileDataIsAlreadyLinked() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .remembersWho)
        let guest = net.phone("Guest", wall: .remembersWho)
        net.addMobileData(guest, wall: .remembersWho)
        net.swapLinks(host, guest)
        net.run(20)
        net.dropWiFi(guest)
        host.core.publish(Data("next song".utf8), now: net.now)
        net.run(8)
        XCTAssertTrue(net.linked(host, guest))
        XCTAssertEqual(guest.messages, ["next song"])
    }

    func testANewAddressIsPassedOnByAFriendWhoStillHearsThePhone() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .remembersWho)
        let home = net.phone("Home", wall: .open)
        let guest = net.phone("Guest", wall: .remembersWho)
        net.swapLinks(host, home)
        net.swapLinks(home, guest)
        net.run(10)
        net.move(guest)
        net.run(25)
        XCTAssertTrue(net.linked(home, guest))
        XCTAssertTrue(net.linked(host, guest), "the host only learns the new address from the friend at home")
    }

    func testAStrictFirewallOnBothSidesNeedsANewLinkAfterMoving() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .remembersWho)
        let guest = net.phone("Guest", wall: .remembersWho)
        net.swapLinks(host, guest)
        net.run(5)
        net.move(guest)
        net.run(60)
        XCTAssertFalse(net.linked(host, guest))
        host.core.add(guest.reply, now: net.now)
        net.run(4)
        XCTAssertTrue(net.linked(host, guest))
    }

    // MARK: - Same moment of the song

    func testEveryoneLearnsTheHostsClockEvenThroughAFriend() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .remembersWho, clockError: 5)
        let bridge = net.phone("Bridge", wall: .open, clockError: -3)
        let guest = net.phone("Guest", wall: .remembersWho, clockError: 40)
        net.block(host, guest)
        net.swapLinks(host, bridge)
        net.swapLinks(bridge, guest)
        net.run(20)
        XCTAssertEqual(bridge.core.hostClockOffset ?? 0, 8, accuracy: 0.1)
        XCTAssertEqual(guest.core.hostClockOffset ?? 0, -35, accuracy: 0.15)
    }

    // MARK: - Leaving, removing and strangers

    func testLeavingRemovingAndComingBack() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .open)
        let a = net.phone("A", wall: .open)
        let b = net.phone("B", wall: .open)
        net.swapLinks(host, a)
        net.swapLinks(host, b)
        net.run(6)
        a.core.leave(now: net.now)
        net.run(2)
        XCTAssertEqual(host.core.peerList.map(\.name), ["B"])
        XCTAssertEqual(b.core.peerList.map(\.name), ["Host"])

        net.run(5)
        let back = net.phone("A", wall: .open, reusing: a)
        back.core.add(host.invite, now: net.now)
        net.run(6)
        XCTAssertEqual(Set(b.core.peerList.map(\.name)), ["Host", "A"])

        host.core.remove(b.core.selfID, now: net.now)
        net.run(3)
        XCTAssertEqual(host.core.peerList.map(\.name), ["A"])
        XCTAssertEqual(back.core.peerList.map(\.name), ["Host"])
        host.core.publish(Data("secret".utf8), now: net.now)
        net.run(5)
        XCTAssertEqual(b.messages, [])
        XCTAssertEqual(back.messages.last, "secret")
    }

    func testStrangersAndBrokenPacketsAreIgnored() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .open)
        let stranger = net.phone("Stranger", wall: .open, key: JamSealer.newKey())
        stranger.core.add(host.invite, now: net.now)
        net.run(5)
        XCTAssertTrue(host.core.peerList.isEmpty)
        let from = stranger.endpoints[0]
        for _ in 0..<2000 {
            // Right key, nonsense inside.
            var body = Data([UInt8.random(in: 0...6)])
            body.append(contentsOf: (0..<Int.random(in: 0...200)).map { _ in UInt8.random(in: 0...255) })
            host.core.receive(net.sealer(net.key).seal(body)!, port: 0, from: from, now: net.now)
            host.core.receive(body, port: 0, from: from, now: net.now)
        }
    }

    // MARK: - Side by side

    func testPhonesSideBySideLinkWithoutAnyNetwork() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .remembersWho)
        let guest = net.phone("Guest", wall: .remembersWho)
        net.block(host, guest)
        net.putSideBySide(guest, host)
        net.run(1)
        XCTAssertTrue(net.linked(host, guest))
        host.core.publish(Data("play".utf8), now: net.now)
        net.run(0.5)
        XCTAssertEqual(guest.messages, ["play"])
        XCTAssertFalse(host.core.ownEndpoints.contains { $0.bytes[0] == 1 }, "side links mean nothing to anyone else")
        net.takeApart(guest, host)
        net.run(1)
        XCTAssertFalse(net.linked(host, guest))
    }

    func testPhonesThatMetSideBySideStayLinkedWhenTheyWalkApart() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .remembersWho)
        let guest = net.phone("Guest", wall: .remembersWho)
        net.putSideBySide(guest, host)
        net.run(5)
        net.takeApart(guest, host)
        net.run(1)
        XCTAssertTrue(net.linked(host, guest), "they swapped addresses while they were close")
    }

    func testAFriendNextToSomebodyInTheJamHearsTheFarAwayHost() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .remembersWho)
        let near = net.phone("Near", wall: .remembersWho)
        let offline = net.phone("Offline", wall: .remembersWho)
        net.block(host, offline)
        net.swapLinks(host, near)
        net.putSideBySide(offline, near)
        net.run(5)
        host.core.publish(Data("play".utf8), now: net.now)
        net.run(1)
        XCTAssertEqual(offline.messages, ["play"])
    }

    func testASleepingPhoneIsLeftAloneUntilTheMusicStarts() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .remembersWho)
        let guest = net.phone("Guest", wall: .remembersWho)
        net.putSideBySide(guest, host)
        net.run(5)
        guest.core.setResting(true, now: net.now)
        net.run(1)
        guest.sidePackets = 0
        for i in 0..<600 {
            if i % 4 == 0 { host.core.publishLive(Data("paused".utf8), now: net.now) }
            net.run(1)
        }
        XCTAssertEqual(guest.sidePackets, 0, "every packet would wake the phone and cost battery")
        XCTAssertTrue(host.core.peerList[0].isDirect)

        host.core.publishLive(Data("playing".utf8), wakes: true, now: net.now)
        net.run(0.3)
        XCTAssertEqual(guest.live.last, "playing")
        host.core.publish(Data("skip".utf8), now: net.now)
        net.run(0.3)
        XCTAssertEqual(guest.messages, ["skip"])

        guest.core.setResting(false, now: net.now)
        net.run(3)
        host.core.publishLive(Data("0:07".utf8), now: net.now)
        net.run(0.3)
        XCTAssertEqual(guest.live.last, "0:07")
    }

    func testBluetoothPiecesFitTogetherAgain() {
        var out = JamFraming.Outbox()
        var inbox = JamFraming.Inbox()
        let long = Data((0..<1100).map { UInt8($0 % 251) }), short = Data("ping".utf8)
        out.add(long)
        var got: [Data] = []
        var pieces = 0
        while let piece = out.next(size: 180) {
            XCTAssertLessThanOrEqual(piece.count, 180)
            out.sent(piece)
            pieces += 1
            if pieces == 2 { out.add(short) }
            if let packet = inbox.add(piece) { got.append(packet) }
        }
        XCTAssertEqual(got, [short, long], "a ping doesn't wait behind a long packet")

        // A piece goes missing: that packet is lost, the next one isn't.
        out.add(long)
        let first = out.next(size: 500)!
        out.sent(first)
        _ = inbox.add(first)
        let missing = out.next(size: 500)!
        out.sent(missing)
        let last = out.next(size: 500)!
        out.sent(last)
        XCTAssertNil(inbox.add(last))
        out.add(short)
        let next = out.next(size: 500)!
        out.sent(next)
        XCTAssertEqual(inbox.add(next), short)
        XCTAssertTrue(out.isEmpty)

        for _ in 0..<500 { out.add(long) }
        var bytes = 0
        while let piece = out.next(size: 500) { out.sent(piece); bytes += piece.count }
        // Bounded well below the 550 KB pushed while still large enough for a ~96 KB Jam snapshot over Bluetooth.
        XCTAssertLessThan(bytes, 120_000, "a slow link never builds up an unbounded line")
    }

    // MARK: - Links and addresses

    func testInviteLinksSurviveBeingSentAndStayShort() throws {
        let v6 = JamEndpoint(bytes: [0x26, 0x07] + (0..<14).map { UInt8($0) }, port: 50123)!
        let v4 = JamEndpoint(bytes: [73, 1, 2, 3], port: 40000)!
        let invite = JamInvite(key: JamSealer.newKey(), peerID: .max - 3, isReply: true, endpoints: [v6, v4, v6])
        let text = invite.encoded
        XCTAssertEqual(JamInvite(encoded: text), invite)
        XCTAssertLessThan(text.count, 120)
        XCTAssertNil(text.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
        XCTAssertNil(JamInvite(encoded: String(text.dropLast(10))))
        XCTAssertNil(JamInvite(encoded: "ABCD-EFGH"))
    }

    func testOnlyRealInternetAddressesCountAsPublic() {
        func v4(_ a: UInt8, _ b: UInt8) -> Bool { JamEndpoint(bytes: [a, b, 5, 1], port: 1)!.isPublic }
        XCTAssertTrue(v4(73, 1))
        XCTAssertFalse(v4(192, 168))
        XCTAssertFalse(v4(10, 0))
        XCTAssertFalse(v4(172, 20))
        XCTAssertFalse(v4(100, 90), "shared carrier addresses can't be reached from outside")
        XCTAssertTrue(JamEndpoint(bytes: [0x26] + [UInt8](repeating: 1, count: 15), port: 1)!.isPublic)
        XCTAssertFalse(JamEndpoint(bytes: [0xfe, 0x80] + [UInt8](repeating: 1, count: 14), port: 1)!.isPublic)
    }

    func testAnHourOfJammingUsesLittleData() {
        let net = FakeNet()
        let host = net.phone("Host", isHost: true, wall: .remembersWho)
        let guests = (0..<4).map { net.phone("G\($0)", wall: .remembersWho) }
        for g in guests { net.swapLinks(host, g) }
        net.run(30)
        net.bytes = 0
        for i in 0..<120 {
            _ = host.core.publishLive(Data(repeating: 1, count: 300), now: net.now)
            if i % 60 == 0 { host.core.publish(Data(repeating: 2, count: 700), now: net.now) }
            net.run(1)
        }
        let megabytesPerPhoneHour = Double(net.bytes) * 30 / 5 / 1_000_000
        print("JAM DATA: \(megabytesPerPhoneHour) MB per phone per hour, 5 phones")
        XCTAssertLessThan(megabytesPerPhoneHour, 25)
    }
}

// MARK: - The made-up internet

private final class FakeNet {
    enum Wall {
        /// Lets anyone in.
        case open
        /// Lets in only addresses this phone has sent to in the last 30 seconds, which is how careful firewalls work.
        case remembersWho
    }

    final class Phone {
        let name: String
        let core: JamLinkCore
        let key: Data
        let clockError: TimeInterval
        var endpoints: [JamEndpoint]
        var walls: [Wall]
        var awake = true
        var sentTo: [String: TimeInterval] = [:]
        var messages: [String] = []
        var live: [String] = []
        /// Bluetooth links by the name this phone gave them, and who's at the other end.
        var sides: [JamEndpoint: Phone] = [:]
        var sidePackets = 0

        init(name: String, core: JamLinkCore, key: Data, clockError: TimeInterval, endpoint: JamEndpoint, wall: Wall) {
            self.name = name
            self.core = core
            self.key = key
            self.clockError = clockError
            endpoints = [endpoint]
            walls = [wall]
        }

        var invite: JamInvite { JamInvite(key: key, peerID: core.selfID, isReply: false, endpoints: core.ownEndpoints) }
        var reply: JamInvite { JamInvite(key: key, peerID: core.selfID, isReply: true, endpoints: core.ownEndpoints) }
    }

    struct Packet {
        let due: TimeInterval
        let from: JamEndpoint
        let to: JamEndpoint
        let data: Data
        var side: Phone?
    }

    /// Phone clocks are off by `clockError`, so nothing may depend on them agreeing.
    private(set) var time: TimeInterval = 1_800_000_000
    var now: TimeInterval { time }
    var loss = 0.0
    var delay: ClosedRange<TimeInterval> = 0.03...0.06
    var bytes = 0
    let key = JamSealer.newKey()
    private(set) var phones: [Phone] = []
    private var wire: [Packet] = []
    private var blocked: Set<Set<String>> = []
    private var nextAddress: UInt8 = 1

    func sealer(_ key: Data) -> JamSealer {
        #if canImport(CryptoKit)
        return JamSealer(key: key)
        #else
        return JamSealer(seal: { key + $0 }, open: { $0.starts(with: key) ? Data($0.dropFirst(key.count)) : nil })
        #endif
    }

    private func newEndpoint() -> JamEndpoint {
        nextAddress += 1
        return JamEndpoint(bytes: [0x26, 0, nextAddress] + [UInt8](repeating: 1, count: 13), port: 50000)!
    }

    func phone(_ name: String, isHost: Bool = false, wall: Wall, clockError: TimeInterval = 0, key: Data? = nil,
               reusing old: Phone? = nil) -> Phone {
        let key = key ?? self.key
        let core = JamLinkCore(selfID: old?.core.selfID ?? .random(in: 1...UInt64.max), name: name, isHost: isHost,
                               sealer: sealer(key), now: time + clockError)
        let phone = Phone(name: name, core: core, key: key, clockError: clockError, endpoint: newEndpoint(), wall: wall)
        if let old { phones.removeAll { $0 === old } }
        phones.append(phone)
        core.setPorts([0])
        core.setLocalEndpoints(phone.endpoints, now: time + clockError)
        core.onMessage = { [unowned phone] in phone.messages.append(String(decoding: $0, as: UTF8.self)) }
        core.onLive = { [unowned phone] in phone.live.append(String(decoding: $0, as: UTF8.self)) }
        core.send = { [unowned self, unowned phone] port, to, data in
            if port >= JamLinkCore.firstSidePort {
                guard let other = phone.sides[to], let back = other.sides.first(where: { $0.value === phone })?.key else { return }
                self.wire.append(Packet(due: self.time + 0.04, from: back, to: to, data: data, side: other))
                return
            }
            guard phone.awake, port < phone.endpoints.count else { return }
            let from = phone.endpoints[port]
            phone.sentTo["\(port)|\(to)"] = self.time
            self.bytes += data.count
            if Double.random(in: 0..<1) < self.loss { return }
            self.wire.append(Packet(due: self.time + .random(in: self.delay), from: from, to: to, data: data))
        }
        return phone
    }

    func swapLinks(_ a: Phone, _ b: Phone) {
        b.core.add(a.invite, now: time + b.clockError)
        a.core.add(b.reply, now: time + a.clockError)
    }

    func putSideBySide(_ a: Phone, _ b: Phone) {
        nextAddress += 1
        let name = JamEndpoint(bytes: [1] + [UInt8](repeating: 0, count: 15), port: UInt16(nextAddress))!
        a.sides[name] = b
        b.sides[name] = a
        a.core.openSide(to: b.core.selfID, port: JamLinkCore.bluetoothPort, remote: name, now: time + a.clockError)
    }

    func takeApart(_ a: Phone, _ b: Phone) {
        for (x, y) in [(a, b), (b, a)] {
            for name in x.sides.filter({ $0.value === y }).keys {
                x.sides[name] = nil
                x.core.closeSide(port: JamLinkCore.bluetoothPort, remote: name, now: time + x.clockError)
            }
        }
    }

    func block(_ a: Phone, _ b: Phone) { blocked.insert([a.name, b.name]) }
    func sleep(_ p: Phone) { p.awake = false }

    func wake(_ p: Phone) {
        p.awake = true
        p.core.nudge(now: time + p.clockError)
    }

    func addMobileData(_ p: Phone, wall: Wall) {
        p.endpoints.append(newEndpoint())
        p.walls.append(wall)
        p.core.setPorts([0, 1])
        p.core.setLocalEndpoints(p.endpoints, now: time + p.clockError)
    }

    func dropWiFi(_ p: Phone) {
        p.endpoints[0] = JamEndpoint(bytes: [0x26, 0xff] + [UInt8](repeating: 9, count: 14), port: 9)!
        p.core.setPorts([1])
        p.core.setLocalEndpoints([p.endpoints[1]], now: time + p.clockError)
    }

    func move(_ p: Phone) {
        p.endpoints[0] = newEndpoint()
        p.sentTo.removeAll()
        p.core.setLocalEndpoints(p.endpoints, now: time + p.clockError)
    }

    func linked(_ a: Phone, _ b: Phone) -> Bool {
        a.core.peerList.contains { $0.id == b.core.selfID && $0.isDirect }
            && b.core.peerList.contains { $0.id == a.core.selfID && $0.isDirect }
    }

    func run(_ seconds: TimeInterval) {
        let end = time + seconds
        var step = 0
        while time < end {
            time += 0.01
            step += 1
            if step % 25 == 0 {
                for p in phones where p.awake { p.core.tick(now: time + p.clockError) }
            }
            let due = wire.filter { $0.due <= time }
            guard !due.isEmpty else { continue }
            wire.removeAll { $0.due <= time }
            for packet in due { deliver(packet) }
        }
    }

    private func deliver(_ packet: Packet) {
        if let to = packet.side {
            guard to.sides[packet.from] != nil else { return }
            to.sidePackets += 1
            to.core.receive(packet.data, port: JamLinkCore.bluetoothPort, from: packet.from, now: time + to.clockError)
            return
        }
        guard let to = phones.first(where: { $0.endpoints.contains(packet.to) }), to.awake,
              let from = phones.first(where: { $0.endpoints.contains(packet.from) }),
              !blocked.contains([from.name, to.name]),
              let port = to.endpoints.firstIndex(of: packet.to) else { return }
        if to.walls[port] == .remembersWho {
            guard let last = to.sentTo["\(port)|\(packet.from)"], time - last < 30 else { return }
        }
        to.core.receive(packet.data, port: port, from: packet.from, now: time + to.clockError)
    }
}
