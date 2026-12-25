import XCTest
@testable import JamTest

final class CoreTests: XCTestCase {
    private func endpoint(_ n: UInt8) -> JamEndpoint {
        JamEndpoint(bytes: [0x26, 0, n] + [UInt8](repeating: 1, count: 13), port: 50000)!
    }

    private func invite(_ n: UInt8, key: Data = JamSealer.newKey(), isReply: Bool = false) -> JamInvite {
        JamInvite(key: key, peerID: UInt64(n), isReply: isReply, endpoints: [endpoint(n)])
    }

    func testTextsCarryTheirLink() {
        let one = invite(1), two = invite(2, isReply: true)
        XCTAssertEqual(JamText.find(in: JamText.invite(one) + "\nsee you"), one)
        XCTAssertEqual(JamText.find(in: JamText.reply(two)), two)
        XCTAssertNil(JamText.find(in: "is musejam any good?"))
        XCTAssertNil(JamText.find(in: "musejam://join/nonsense"))
    }

    /// Both links have to set off the automation, and the last text must not, or two phones would text each other forever.
    func testAnswersStopAfterOneRound() {
        XCTAssertTrue(JamText.invite(invite(1)).contains(JamText.word))
        XCTAssertTrue(JamText.reply(invite(1, isReply: true)).contains(JamText.word))
        XCTAssertFalse(JamText.ready.lowercased().contains(JamText.word))
    }

    func testRemembersEachFriendOnceWithTheNewestAddress() {
        var memory = JamMemory()
        func friend(_ i: JamInvite) -> JamMemory.Friend { .init(id: i.peerID, name: "Sam", code: i.encoded, seen: .now) }
        let old = invite(3, key: memory.key, isReply: true)
        var new = old
        new.endpoints = [endpoint(9)]
        memory.remember(friend(old), asHost: false)
        memory.remember(friend(new), asHost: false)
        memory.remember(friend(invite(4)), asHost: false) // someone else's Jam
        XCTAssertEqual(memory.guests.map(\.invite), [new])
        memory.remember(friend(invite(5)), asHost: true)
        let key = memory.key
        memory.forgetGuests()
        XCTAssertNotEqual(memory.key, key)
        XCTAssertTrue(memory.guests.isEmpty)
        XCTAssertEqual(memory.hosts.count, 1)
    }

    // MARK: - Two strict networks

    func testOneLinkAloneIsNotEnoughOnStrictNetworks() {
        XCTAssertNil(seconds(answered: false, remembered: false))
    }

    func testTheAutomaticAnswerLetsTheFriendIn() throws {
        XCTAssertLessThan(try XCTUnwrap(seconds(answered: true, remembered: false)), 2)
    }

    func testRememberedFriendsNeedNoLink() throws {
        XCTAssertLessThan(try XCTUnwrap(seconds(answered: false, remembered: true)), 2)
    }

    func testARememberedFriendWhoMovedNeedsALink() {
        XCTAssertNil(seconds(answered: false, remembered: true, moved: true))
    }

    /// How long the friend waits after opening the Jam. Every network only lets in who was written to in the last 30 seconds.
    private func seconds(answered: Bool, remembered: Bool, moved: Bool = false) -> Double? {
        let key = JamSealer.newKey()
        let plain = JamSealer(seal: { $0 }, open: { $0 })
        var now = 1_800_000_000.0
        let address = [endpoint(1), endpoint(moved ? 3 : 2)]
        let cores = [true, false].enumerated().map { i, isHost in
            JamLinkCore(selfID: UInt64(i + 1), name: "\(i)", isHost: isHost, sealer: plain, now: now)
        }
        var wire: [(due: Double, from: Int, to: JamEndpoint, data: Data)] = []
        var wroteTo: [[JamEndpoint: Double]] = [[:], [:]]
        var isOpen = [true, false]
        for (i, core) in cores.enumerated() {
            core.send = { _, to, data in
                guard isOpen[i] else { return }
                wroteTo[i][to] = now
                wire.append((now + 0.05, i, to, data))
            }
            core.setPorts([0])
            core.setLocalEndpoints([address[i]], now: now)
        }
        let host = JamInvite(key: key, peerID: 1, isReply: false, endpoints: [address[0]])
        if answered { cores[0].add(invite(2, key: key, isReply: true), now: now) }
        if remembered { cores[0].add(invite(2, key: key, isReply: true), now: now) }
        for step in 0..<400 {
            if step == 200 { // the friend opens it 20 seconds later
                isOpen[1] = true
                cores[1].add(host, now: now)
            }
            now += 0.1
            let due = wire.filter { $0.due <= now }
            wire.removeAll { $0.due <= now }
            for packet in due {
                guard let to = address.firstIndex(of: packet.to), isOpen[to],
                      now - (wroteTo[to][address[packet.from]] ?? 0) < 30 else { continue }
                cores[to].receive(packet.data, port: 0, from: address[packet.from], now: now)
            }
            for (i, core) in cores.enumerated() where isOpen[i] { core.tick(now: now) }
            if step >= 200, cores.allSatisfy(\.hasDirectLink) { return Double(step - 200) / 10 }
        }
        return nil
    }
}
