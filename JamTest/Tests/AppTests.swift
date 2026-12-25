#if os(iOS)
import XCTest
@testable import JamTest

/// Two whole phones in one simulator, over real sockets.
@MainActor
final class AppTests: XCTestCase {
    private var names: [String] = []

    private func phone(_ name: String) -> JamRoom {
        let suite = "test.\(UUID().uuidString)"
        names.append(suite)
        let room = JamRoom(defaults: UserDefaults(suiteName: suite)!)
        room.name = name
        return room
    }

    override func tearDown() async throws {
        for name in names { UserDefaults().removePersistentDomain(forName: name) }
    }

    private func wait(_ seconds: Double, for check: () -> Bool) async -> Bool {
        for _ in 0..<Int(seconds * 10) {
            if check() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return check()
    }

    func testTextsAnswerEachOtherAndTheFriendComesBackWithoutALink() async throws {
        let host = phone("Alex"), guest = phone("Sam")
        host.host()
        let invite = await host.inviteText()
        let reply = try await guest.answer(XCTUnwrap(invite))
        let last = try await host.answer(reply)
        XCTAssertEqual(last, JamText.ready)
        XCTAssertNotNil(guest.lastAnswer)
        guest.join(try XCTUnwrap(JamText.find(in: invite!)))
        let isIn = await wait(10) { host.isLinked && guest.isLinked }
        XCTAssertTrue(isIn)
        let isRemembered = await wait(5) { host.memory.guests.map(\.name) == ["Sam"] && guest.memory.hosts.map(\.name) == ["Alex"] }
        XCTAssertTrue(isRemembered)

        guest.leave()
        try await Task.sleep(for: .seconds(6))
        guest.join(try XCTUnwrap(guest.memory.hosts.first?.invite), hostName: "Alex")
        let isBack = await wait(10) { host.isLinked && guest.isLinked }
        XCTAssertTrue(isBack)
        guest.leave()
        host.leave()
    }

    func testRefusesTextsThatAreNotForThisPhone() async throws {
        let host = phone("Alex"), other = phone("Kim")
        host.host()
        let invite = await host.inviteText()
        do { _ = try await host.answer(XCTUnwrap(invite)); XCTFail("answered its own link") } catch {}
        do { _ = try await other.answer("is musejam good?"); XCTFail("answered an ordinary text") } catch {}
        XCTAssertNil(other.lastAnswer)
        host.leave()
    }

    func testTheTuneLoopsTheShortWayAround() throws {
        XCTAssertEqual(JamBeat.gap(15.9, 0.1), -0.2, accuracy: 0.0001)
        XCTAssertEqual(JamBeat.gap(0.1, 15.9), 0.2, accuracy: 0.0001)
        XCTAssertEqual(JamBeat.tune.count, 44 + 16 * 22_050 * 2)
    }
}
#endif
