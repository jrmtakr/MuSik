import SwiftUI
import UIKit
import XCTest
@testable import MusicPlayer

/// Stands in for the ntfy.sh relay so these tests never post to the real one.
/// Whatever the app publishes is stored and served back on the next poll, like the real relay does.
private final class FakeRelayProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var storage: [String: [String]] = [:]

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        storage.removeAll()
    }

    static func messages(topic: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return storage[topic] ?? []
    }

    static func append(_ message: String, topic: String) {
        lock.lock(); defer { lock.unlock() }
        storage[topic, default: []].append(message)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "ntfy.sh" && ["http", "https"].contains(request.url?.scheme ?? "")
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let topic = url.pathComponents.dropFirst().first ?? ""
        var responseBody = Data()
        if request.httpMethod == "POST" {
            Self.append(String(decoding: Self.readBody(of: request), as: UTF8.self), topic: topic)
        } else {
            let lines = Self.messages(topic: topic).compactMap { message -> String? in
                let envelope: [String: Any] = [
                    "event": "message",
                    "time": Int(Date().timeIntervalSince1970),
                    "message": message
                ]
                guard let data = try? JSONSerialization.data(withJSONObject: envelope) else { return nil }
                return String(decoding: data, as: UTF8.self)
            }
            responseBody = Data(lines.joined(separator: "\n").utf8)
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: responseBody)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBody(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer[0..<count])
        }
        return data
    }
}

/// Adding a song to a Jam or a Group Playlist used to abort the app: the clean-up step at the end of
/// `applyEvent` read the observed array from inside a closure that was mutating it.
@MainActor
final class CollabQueueTests: XCTestCase {
    private var savedParties: [PartyQueueSession] = []
    private var savedGroups: [GroupPlaylist] = []
    private var savedActivePartyID: UUID?

    private var jams: PartyQueueService { PartyQueueService.shared }
    private var groups: GroupPlaylistService { GroupPlaylistService.shared }

    override func setUp() async throws {
        FakeRelayProtocol.reset()
        URLProtocol.registerClass(FakeRelayProtocol.self)
        savedParties = jams.parties
        savedGroups = groups.groups
        savedActivePartyID = jams.activePartyID
        jams.activePartyID = nil
    }

    override func tearDown() async throws {
        jams.stopObservingParty()
        groups.stopObservingGroup()
        // Let any publish that is still in flight reach the fake relay, not the real one.
        try await Task.sleep(for: .milliseconds(300))
        jams.parties = savedParties
        groups.groups = savedGroups
        jams.activePartyID = savedActivePartyID
        URLProtocol.unregisterClass(FakeRelayProtocol.self)
    }

    // MARK: - Helpers

    private func makeJam(code: String = GroupPlaylistService.normalizeCode(GroupPlaylistService.generateRoomCode())) -> UUID {
        let jam = PartyQueueSession(id: UUID(), code: code, name: "Test Jam", hostSenderID: jams.localSenderID)
        jams.parties.insert(jam, at: 0)
        return jam.id
    }

    private func makeGroup(code: String = GroupPlaylistService.normalizeCode(GroupPlaylistService.generateRoomCode())) -> UUID {
        let group = GroupPlaylist(id: UUID(), code: code, name: "Test Group")
        groups.groups.insert(group, at: 0)
        return group.id
    }

    private func jam(_ id: UUID) throws -> PartyQueueSession {
        try XCTUnwrap(jams.parties.first { $0.id == id })
    }

    private func group(_ id: UUID) throws -> GroupPlaylist {
        try XCTUnwrap(groups.groups.first { $0.id == id })
    }

    private func addToJam(_ title: String, _ id: UUID) {
        jams.queueSearchedSong(
            title: title,
            artist: "Test Artist",
            youtubeVideoID: "vid-\(title)",
            durationSeconds: 200,
            artworkURLString: nil,
            to: id
        )
    }

    private func addToGroup(_ title: String, _ id: UUID, note: String? = nil) {
        groups.sendSearchedSong(
            title: title,
            artist: "Test Artist",
            youtubeVideoID: "vid-\(title)",
            durationSeconds: 200,
            to: id,
            note: note
        )
    }

    private func waitForMessages(_ count: Int, topic: String) async throws {
        for _ in 0..<100 where FakeRelayProtocol.messages(topic: topic).count < count {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThanOrEqual(FakeRelayProtocol.messages(topic: topic).count, count)
    }

    private func localItem() -> MediaItem {
        let item = MediaItem(
            id: UUID(),
            name: "Local Song",
            fileName: "collab-test.m4a",
            relativePath: "collab-test.m4a",
            durationSeconds: 180,
            artist: "Test Artist"
        )
        // A known video ID keeps the add from starting an online lookup.
        MediaManager.shared.setSourceVideoID("vid-local", for: item)
        return item
    }

    // MARK: - Jam

    func testStartingAJamAndAddingSongsDoesNotCrash() async throws {
        let created = await jams.createParty(name: "Test Jam")
        XCTAssertTrue(jams.isHost(of: created.id))

        for title in ["One", "Two", "Three"] { addToJam(title, created.id) }
        XCTAssertEqual(Set(try jam(created.id).upNext.map(\.title)), ["One", "Two", "Three"])

        jams.leaveParty(id: created.id)
        XCTAssertNil(jams.parties.first { $0.id == created.id })
    }

    func testAddingLibrarySongToJam() throws {
        let id = makeJam()
        jams.queueLocalItem(localItem(), to: id)
        XCTAssertEqual(try jam(id).upNext.map(\.title), ["Local Song"])
    }

    func testJamRemoveAndReorder() throws {
        let id = makeJam()
        for title in ["One", "Two", "Three"] { addToJam(title, id) }

        let before = try jam(id).upNext.map(\.id)
        jams.moveUpNext(from: IndexSet(integer: 2), to: 0, in: id)
        XCTAssertEqual(try jam(id).upNext.map(\.id), [before[2], before[0], before[1]])

        jams.removeEntry(before[0], from: id)
        XCTAssertEqual(try jam(id).upNext.map(\.id), [before[2], before[1]])
    }

    func testJamSongsReachAFriendAndRemovedOnesStayRemoved() async throws {
        let hostID = makeJam()
        var sent: [Data] = []
        jams.onPublishForTesting = { body, id in if id == hostID { sent.append(body) } }
        defer { jams.onPublishForTesting = nil }

        addToJam("Keep", hostID)
        addToJam("Drop", hostID)
        let dropID = try XCTUnwrap(try jam(hostID).upNext.first { $0.title == "Drop" }?.id)
        try await waitUntil { sent.count >= 2 }
        jams.removeEntry(dropID, from: hostID)
        XCTAssertEqual(sent.count, 3)

        // Hearing its own messages back must not duplicate or resurrect anything.
        for body in sent + sent { jams.receiveForTesting(body, partyID: hostID, evenOwn: true) }
        XCTAssertEqual(try jam(hostID).upNext.map(\.title), ["Keep"])

        // A friend's phone only knows what came over the link, in whatever order.
        let friendID = makeJam()
        for body in sent.reversed() { jams.receiveForTesting(body, partyID: friendID, evenOwn: true) }
        XCTAssertEqual(try jam(friendID).upNext.map(\.title), ["Keep"])
    }

    private func waitUntil(_ done: () -> Bool) async throws {
        for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(done())
    }

    private func friendSends(_ event: [String: Any], to id: UUID) throws {
        let all: [String: Any] = [
            "id": UUID().uuidString,
            "senderID": "friend",
            "senderName": "Friend",
            "timestamp": Date().timeIntervalSince1970
        ]
        let data = try JSONSerialization.data(withJSONObject: all.merging(event) { $1 })
        jams.receiveForTesting(data, partyID: id)
    }

    func testJamAdvancesToNextSongFromAFriendsMessage() throws {
        let id = makeJam()
        addToJam("One", id)
        addToJam("Two", id)
        let first = try XCTUnwrap(try jam(id).upNext.first)

        try friendSends(["kind": "startPlaybackEntry", "entryID": first.id.uuidString], to: id)

        XCTAssertEqual(try jam(id).nowPlayingEntry?.id, first.id)
        XCTAssertEqual(try jam(id).upNext.count, 1)
        XCTAssertFalse(try jam(id).upNext.contains { $0.id == first.id })
    }

    func testJamReorderMessageWithRepeatedSongDoesNotCrash() throws {
        let id = makeJam()
        addToJam("One", id)
        addToJam("Two", id)
        let ids = try jam(id).upNext.map(\.id.uuidString)

        try friendSends(["kind": "reorderBlendEntries", "orderedEntryIDs": [ids[1], ids[0], ids[1]]], to: id)
        XCTAssertEqual(Set(try jam(id).upNext.map(\.id.uuidString)), Set(ids))
    }

    // MARK: - Joining a Jam

    func testInviteLinkOpensTheRightJamWithTheRightKey() async throws {
        let key = JamSealer.newKey()
        let invite = JamInvite(key: key, peerID: 42, isReply: false,
                               endpoints: [try XCTUnwrap(JamEndpoint(bytes: [192, 0, 2, 7], port: 50000))])
        let text = "Join my Jam \"Friday\" in MuseJRM:\nmusicplayer://jam?code=QQWW-EERR&name=Friday&from=Dana%20Lee&link=\(invite.encoded)\n\nIf the link doesn't open, copy this."
        XCTAssertEqual(PartyQueueService.jamInvite(in: text), invite)

        let joined = await jams.joinParty(input: text)
        let id = try XCTUnwrap(joined?.id)
        XCTAssertEqual(try jam(id).name, "Friday")
        XCTAssertEqual(try jam(id).linkKey, key)
        XCTAssertFalse(jams.isHost(of: id))
        XCTAssertEqual(jams.activePartyID, id)
        XCTAssertEqual(try jam(id).hostName, "Dana Lee")
        XCTAssertTrue(jams.isStillJoining(try jam(id)))

        // Tapping a newer link for the same Jam doesn't make a second one.
        let again = await jams.joinParty(input: text)
        XCTAssertEqual(again?.id, id)
        XCTAssertEqual(jams.parties.filter { $0.code == "QQWWEERR" }.count, 1)
    }

    func testJoiningWithNothingToConnectToExplainsWhy() async {
        let byCode = await jams.joinParty(input: "ZZXX-CCVV")
        XCTAssertNil(byCode)
        XCTAssertNotNil(jams.lastSyncError)

        let reply = JamInvite(key: JamSealer.newKey(), peerID: 42, isReply: true, endpoints: [])
        let byReply = await jams.joinParty(input: "musicplayer://jam?code=ZZXX-CCVV&link=\(reply.encoded)")
        XCTAssertNil(byReply)
        XCTAssertFalse(jams.parties.contains { $0.code == "ZZXXCCVV" })
        jams.lastSyncError = nil
    }

    func testAnOldJamCannotTakeOverTheOneThatIsPlaying() async throws {
        let playing = await jams.createParty(name: "Playing")
        let old = makeJam()
        jams.startObservingParty(id: old)
        XCTAssertEqual(jams.liveConnectedPartyID, playing.id)
        jams.leaveParty(id: playing.id)
        XCTAssertNil(jams.liveConnectedPartyID)
    }

    // MARK: - Group Playlist

    func testAddingSongsToGroupPlaylistDoesNotCrash() throws {
        let id = makeGroup()
        addToGroup("One", id)
        addToGroup("Two", id, note: "listen to this")
        groups.sendLocalItem(localItem(), to: id)
        XCTAssertEqual(Set(try group(id).tracks.map(\.title)), ["One", "Two", "Local Song"])
        XCTAssertEqual(try group(id).messages.map(\.text), ["listen to this"])

        // Messages run through the same clean-up step once the group holds a song.
        groups.sendMessage(text: "hello", sticker: nil, to: id)
        XCTAssertEqual(try group(id).messages.count, 2)
    }

    func testGroupSongsReachAFriendAndRemovedOnesStayRemoved() async throws {
        let ownerID = makeGroup()
        let code = try group(ownerID).code
        let topic = GroupPlaylistService.topicName(forCode: code)

        addToGroup("Keep", ownerID)
        addToGroup("Drop", ownerID)
        let dropID = try XCTUnwrap(try group(ownerID).tracks.first { $0.title == "Drop" }?.id)
        try await waitForMessages(2, topic: topic)
        groups.removeTrack(dropID, from: ownerID)
        try await waitForMessages(3, topic: topic)

        await groups.refreshGroup(id: ownerID)
        XCTAssertEqual(try group(ownerID).tracks.map(\.title), ["Keep"])

        let friendID = makeGroup(code: code)
        await groups.refreshGroup(id: friendID)
        XCTAssertEqual(try group(friendID).tracks.map(\.title), ["Keep"])
    }

    // MARK: - On screen

    /// Adds songs while the real screens are showing, so the song rows get drawn too.
    func testJamAndGroupScreensDrawSongsAsTheyAreAdded() async throws {
        let jamID = makeJam()
        let groupID = makeGroup()
        let screens: [AnyView] = [
            AnyView(NavigationStack { PartyQueueDetailView(partyID: jamID, showPlayerSheet: .constant(false)) }),
            AnyView(NavigationStack { GroupPlaylistDetailView(groupID: groupID, showPlayerSheet: .constant(false)) }),
            AnyView(GroupAddSongsSheet(groupID: groupID))
        ]
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)

        for screen in screens {
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(
                rootView: screen
                    .environment(MediaManager.shared)
                    .environment(SleepTimerManager.shared)
                    .environment(AppSettings())
                    .environment(WebMediaDownloader.shared)
                    .environment(GroupPlaylistService.shared)
                    .environment(PartyQueueService.shared)
                    .environment(TrendingArtistsService.shared)
                    .environment(TikTokMediaService.shared)
            )
            window.isHidden = false
            try await Task.sleep(for: .milliseconds(400))
            addToJam("Song \(UUID().uuidString.prefix(4))", jamID)
            addToGroup("Song \(UUID().uuidString.prefix(4))", groupID)
            try await Task.sleep(for: .milliseconds(600))
            window.isHidden = true
            window.rootViewController = nil
        }

        XCTAssertEqual(try jam(jamID).upNext.count, screens.count)
        XCTAssertEqual(try group(groupID).tracks.count, screens.count)
    }
}
