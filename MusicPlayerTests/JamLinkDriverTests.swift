import XCTest
@testable import MusicPlayer

/// Two Jam links on this machine, over real sockets and with the real encryption.
final class JamLinkDriverTests: XCTestCase {
    private final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ data: Data) { lock.withLock { items.append(String(decoding: data, as: UTF8.self)) } }
        var all: [String] { lock.withLock { items } }
    }

    private func make(_ name: String, isHost: Bool, key: Data, inbox: Inbox) -> JamLinkDriver {
        let driver = JamLinkDriver(key: key, selfID: .random(in: 1...UInt64.max), name: name, isHost: isHost,
                                   sealer: JamSealer(key: key))
        driver.onMessage = inbox.add
        driver.start(network: .init())
        return driver
    }

    private func wait(_ seconds: TimeInterval = 8, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try await Task.sleep(for: .milliseconds(50)) }
    }

    func testTwoPhonesLinkOverRealSocketsAndExchangeALongQueue() async throws {
        let key = JamSealer.newKey()
        let hostInbox = Inbox(), guestInbox = Inbox()
        let host = make("Host", isHost: true, key: key, inbox: hostInbox)
        let guest = make("Guest", isHost: false, key: key, inbox: guestInbox)
        defer { host.stop(); guest.stop() }
        try await wait { !host.invite(isReply: false).endpoints.isEmpty }
        let invite = host.invite(isReply: false)
        try XCTSkipIf(invite.endpoints.isEmpty, "This machine has no network")

        guest.add(try XCTUnwrap(JamInvite(encoded: invite.encoded)))
        let long = String(repeating: "a song in the queue ", count: 2000)
        host.publish(Data(long.utf8))
        guest.publish(Data("hello".utf8))
        try await wait { hostInbox.all.count == 1 && guestInbox.all.count == 1 }
        XCTAssertEqual(hostInbox.all, ["hello"])
        XCTAssertEqual(guestInbox.all, [long])
        try await wait { guest.hostClockOffset() != nil }
        XCTAssertEqual(try XCTUnwrap(guest.hostClockOffset()), 0, accuracy: 0.05)
    }

    func testAPhoneWithoutTheKeyGetsNowhere() async throws {
        let hostInbox = Inbox()
        let host = make("Host", isHost: true, key: JamSealer.newKey(), inbox: hostInbox)
        let stranger = make("Stranger", isHost: false, key: JamSealer.newKey(), inbox: Inbox())
        defer { host.stop(); stranger.stop() }
        try await wait { !host.invite(isReply: false).endpoints.isEmpty }
        stranger.add(host.invite(isReply: false))
        stranger.publish(Data("let me in".utf8))
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(hostInbox.all, [])
    }

    func testSealedPacketsCannotBeReadOrChanged() throws {
        let sealer = JamSealer(key: JamSealer.newKey())
        let packet = try XCTUnwrap(sealer.seal(Data("song".utf8)))
        XCTAssertNil(packet.range(of: Data("song".utf8)))
        XCTAssertEqual(sealer.open(packet), Data("song".utf8))
        var changed = packet
        changed[changed.startIndex + 14] ^= 1
        XCTAssertNil(sealer.open(changed))
        XCTAssertNil(JamSealer(key: JamSealer.newKey()).open(packet))
    }
}
