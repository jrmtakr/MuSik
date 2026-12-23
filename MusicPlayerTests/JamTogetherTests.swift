import XCTest
@testable import MusicPlayer

/// Playing the same moment on every phone, and passing songs from phone to phone.
final class JamTogetherTests: XCTestCase {

    // MARK: - The same moment

    /// A phone whose clock runs a little off, whose jumps take time, and whose readings aren't perfect.
    private struct Phone {
        var position = 0.0
        var pace = 1.0
        var stuckFor = 0.0
        let drift: Double
        let jumpTime: Double
        let noise: Double

        mutating func run(_ seconds: Double) {
            let stuck = min(stuckFor, seconds)
            stuckFor -= stuck
            position += (seconds - stuck) * pace * (1 + drift)
        }
    }

    private func gaps(startingAt start: Double, drift: Double = 0.00005, jumpTime: Double = 0.3, noise: Double = 0.003,
                      seconds: Int = 180) -> (gaps: [Double], jumps: Int) {
        var random = SeededRandom(seed: UInt64(abs(start) * 1000) + 7)
        var phone = Phone(position: 60 + start, drift: drift, jumpTime: jumpTime, noise: noise)
        var host = 60.0
        var sync = JamSync()
        var list: [Double] = []
        var jumps = 0
        for second in 0..<seconds {
            let gap = phone.position - host
            list.append(gap)
            let seen = gap + .random(in: -phone.noise...phone.noise, using: &random)
            switch sync.step(gap: seen, now: Double(second)) {
            case .hold: break
            case .pace(let pace): phone.pace = pace
            case .jump(let lead):
                jumps += 1
                phone.pace = 1
                phone.position = host + lead
                phone.stuckFor = phone.jumpTime
            }
            phone.run(1)
            host += 1
        }
        return (list, jumps)
    }

    func testPhonesLineUpAndStayLinedUp() {
        for start in [-12.0, -2, -0.3, -0.08, 0.05, 0.25, 0.7, 5] {
            let (list, jumps) = gaps(startingAt: start)
            let settled = list.dropFirst(25).map(abs)
            print(String(format: "JAM SYNC: starts %+.2f s off, worst after 25 s %.0f ms, jumps %d", start, settled.max()! * 1000, jumps))
            XCTAssertLessThan(settled.max()!, 0.025, "starting \(start) s off")
            XCTAssertLessThanOrEqual(jumps, 2)
        }
    }

    func testSmallGapsNeverCauseAJump() {
        XCTAssertEqual(gaps(startingAt: 0.35).jumps, 0)
        XCTAssertEqual(gaps(startingAt: 0, drift: 0.0002, noise: 0.01).jumps, 0)
    }

    func testASlowJumpIsLearnedInsteadOfRepeated() {
        let (list, jumps) = gaps(startingAt: -20, jumpTime: 1.1)
        XCTAssertLessThanOrEqual(jumps, 2)
        XCTAssertLessThan(abs(list[40]), 0.025)
    }

    func testOneBadReadingChangesNothing() {
        var sync = JamSync()
        for i in 0..<5 { XCTAssertEqual(sync.step(gap: 0.001, now: Double(i)), .pace(1)) }
        XCTAssertEqual(sync.step(gap: 3, now: 5), .pace(1))
        XCTAssertEqual(sync.step(gap: 0.002, now: 6), .pace(1))
    }

    // MARK: - Routers and invites

    func testReadsWhatARouterSays() {
        let answer = Data("HTTP/1.1 200 OK\r\nST: x\r\nLOCATION: http://192.168.4.1:5000/root.xml\r\n\r\n".utf8)
        XCTAssertEqual(JamRouter.description(in: answer, router: "192.168.4.1")?.absoluteString, "http://192.168.4.1:5000/root.xml")
        XCTAssertNil(JamRouter.description(in: answer, router: "192.168.4.2"), "only the router itself is ever asked")
        let xml = "<root><service><serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>"
            + "<controlURL>/ctl</controlURL></service></root>"
        XCTAssertEqual(JamRouter.services(in: xml), [.init(type: "urn:schemas-upnp-org:service:WANIPConnection:1", control: "/ctl")])
    }

    func testAnInviteNamesFriendsWhoAreEasyToReach() {
        let own = JamEndpoint(bytes: [10, 0, 0, 2], port: 50_000)!, open = JamEndpoint(bytes: [8, 8, 4, 4], port: 50_001)!
        let key = Data(repeating: 7, count: 16)
        let invite = JamInvite(key: key, peerID: 1, isReply: false, endpoints: [own], others: [.init(id: 2, endpoints: [open])])
        XCTAssertEqual(JamInvite(encoded: invite.encoded), invite)
        let plain = JamInvite(key: key, peerID: 1, isReply: false, endpoints: [own])
        XCTAssertEqual(JamInvite(encoded: plain.encoded), plain)
    }

    // MARK: - Passing songs on

    private func pass(size: Int, trip: Double, bytesPerSecond: Double, loss: Double = 0, isBluetooth: Bool = false,
                      readFrom: Int = 0) throws -> (first: Double, all: Double, sent: Int) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
        let song = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        try song.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        var random = SeededRandom(seed: 11)
        var now = 1000.0
        var wire: [(due: Double, to: Int, body: Data)] = []
        var lineFree = [0.0, 0.0]
        let shares = [JamSongShare(), JamSongShare()] // 0 has the song, 1 wants it
        for (i, share) in shares.enumerated() {
            share.link = { _ in (trip, isBluetooth) }
            share.send = { _, body in
                lineFree[i] = max(lineFree[i], now) + Double(body.count + 60) / bytesPerSecond
                // A phone's line holds only so much. The rest is dropped, as on a real network.
                guard lineFree[i] - now < 0.25, .random(in: 0..<1, using: &random) >= loss else { return }
                wire.append((lineFree[i] + trip / 2, 1 - i, body))
            }
        }
        shares[0].saved = { _ in .init(url: file, size: size, fileExtension: "m4a") }
        var incoming: JamIncomingSong?
        shares[1].ask(for: UUID(), friends: [1], now: now) { incoming = $0 }
        var first: Double?, all: Double?
        var got = Data()
        var isReading = false
        let start = now
        while now - start < 400, all == nil {
            now += 0.002
            for packet in wire.filter({ $0.due <= now }) { shares[packet.to].received(packet.body, from: 1, now: now) }
            wire.removeAll { $0.due <= now }
            if Int((now - start) * 500) % 125 == 0 { shares.forEach { $0.tick(now: now) } }
            if let incoming, !isReading, readFrom + got.count < size {
                isReading = true
                incoming.read(at: readFrom + got.count, limit: 65_536) { data in
                    isReading = false
                    guard let data else { return }
                    got.append(data)
                    if first == nil, got.count >= 48_000 { first = now - start }
                }
            }
            if incoming?.isComplete == true, readFrom + got.count >= size { all = now - start }
        }
        XCTAssertEqual(got, song[readFrom...], "every byte arrives, in the right place")
        return (first ?? .infinity, all ?? .infinity, shares[0].bytesSent)
    }

    func testAFriendsCopyPlaysWhileItsStillArriving() throws {
        let size = 3_000_000 // about three minutes
        let wifi = try pass(size: size, trip: 0.006, bytesPerSecond: 5_000_000)
        let far = try pass(size: size, trip: 0.08, bytesPerSecond: 1_000_000, loss: 0.01)
        let bluetooth = try pass(size: size, trip: 0.06, bytesPerSecond: 50_000, isBluetooth: true)
        for (name, r) in [("same Wi-Fi", wifi), ("far away, 8 Mbps", far), ("Bluetooth", bluetooth)] {
            print(String(format: "JAM PASS: %@ first 3 s of music after %.2f s, whole song %.1f s, sent %.2f times", name, r.first, r.all, Double(r.sent) / Double(size)))
        }
        XCTAssertLessThan(wifi.first, 0.3)
        XCTAssertLessThan(far.first, 1)
        XCTAssertLessThan(bluetooth.first, 2)
        XCTAssertLessThan(bluetooth.all, 120, "faster than the song plays")
        for r in [wifi, far, bluetooth] { XCTAssertLessThan(Double(r.sent) / Double(size), 1.1, "each piece goes out about once") }
    }

    func testThePartThePlayerNeedsComesFirst() throws {
        // Some files keep their index at the end, so the player asks for that before anything else.
        let r = try pass(size: 2_000_000, trip: 0.06, bytesPerSecond: 50_000, isBluetooth: true, readFrom: 1_940_000)
        XCTAssertLessThan(r.first, 2)
    }

    func testAPhoneServesOnlyAFewFriendsAtOnce() {
        let share = JamSongShare()
        var answers = 0
        share.send = { _, _ in answers += 1 }
        share.saved = { _ in .init(url: URL(fileURLWithPath: "/dev/null"), size: 5000, fileExtension: "mp3") }
        for friend in 1...6 as ClosedRange<JamPeerID> {
            var w = JamWriter()
            w.u8(2)
            w.raw(Data(repeating: 1, count: 16))
            w.u8(0)
            share.received(w.data, from: friend, now: 10)
        }
        var ask = JamWriter()
        ask.u8(0)
        ask.raw(Data(repeating: 1, count: 16))
        share.received(ask.data, from: 6, now: 10)
        XCTAssertEqual(answers, 0)
        share.received(ask.data, from: 1, now: 10)
        XCTAssertEqual(answers, 1)
    }

    func testASongThatIsGoneStopsThePlayerInsteadOfHangingIt() {
        let song = JamIncomingSong(id: UUID(), size: 5000, fileExtension: "m4a")
        var ended = false
        song.read(at: 0, limit: 100) { ended = $0 == nil }
        song.close()
        XCTAssertTrue(ended)
    }
}

private struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
