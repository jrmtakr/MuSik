import SwiftUI
import UIKit
import XCTest
@testable import MusicPlayer

/// End-to-end tests for Jams (serverless peer-to-peer), Group Playlists (Messages + Shortcuts sync),
/// paused Lock Screen keep-alive, and AI analysis gate cancellation.
@MainActor
final class CollabQueueTests: XCTestCase {
    private var savedParties: [PartyQueueSession] = []
    private var savedGroups: [GroupPlaylist] = []
    private var savedActivePartyID: UUID?

    private var jams: PartyQueueService { PartyQueueService.shared }
    private var groups: GroupPlaylistService { GroupPlaylistService.shared }

    override func setUp() async throws {
        savedParties = jams.parties
        savedGroups = groups.groups
        savedActivePartyID = jams.activePartyID
        jams.activePartyID = nil
    }

    override func tearDown() async throws {
        jams.stopObservingParty(immediately: true)
        groups.stopObservingGroup()
        jams.parties = savedParties
        groups.groups = savedGroups
        jams.activePartyID = savedActivePartyID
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

    private func localItem() -> MediaItem {
        let item = MediaItem(
            id: UUID(),
            name: "Local Song",
            fileName: "collab-test.m4a",
            relativePath: "collab-test.m4a",
            durationSeconds: 180,
            artist: "Test Artist"
        )
        MediaManager.shared.setSourceVideoID("vid-local", for: item)
        return item
    }

    private func waitUntil(_ done: () -> Bool) async throws {
        for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(done())
    }

    private func friendSends(_ event: [String: Any], to id: UUID, senderID: String = "friend") throws {
        let all: [String: Any] = [
            "id": UUID().uuidString,
            "senderID": senderID,
            "senderName": "Friend",
            "timestamp": Date().timeIntervalSince1970
        ]
        let data = try JSONSerialization.data(withJSONObject: all.merging(event) { $1 })
        jams.receiveForTesting(data, partyID: id)
    }

    // MARK: - Paused Lock Screen Keep-Alive Fix

    func testPausedLockScreenNeverRunsSilentKeepAlive() {
        XCTAssertFalse(
            ImportKeepAlive.shouldRunSilentKeepAlive(hasLoadedTrack: true, isPlaying: false, isWaitingForJamSong: false),
            "Silent keep-alive must NEVER run when a song is loaded and paused, or iOS Lock Screen shows ||"
        )
        XCTAssertFalse(
            ImportKeepAlive.shouldRunSilentKeepAlive(hasLoadedTrack: true, isPlaying: true, isWaitingForJamSong: false),
            "Active music playback already keeps the app alive without silent audio"
        )
        XCTAssertTrue(
            ImportKeepAlive.shouldRunSilentKeepAlive(hasLoadedTrack: true, isPlaying: false, isWaitingForJamSong: true),
            "Waiting for the next Jam track on a locked phone may run silent keep-alive"
        )
        XCTAssertTrue(
            ImportKeepAlive.shouldRunSilentKeepAlive(hasLoadedTrack: false, isPlaying: false, isWaitingForJamSong: false),
            "Background imports with no track loaded may run silent keep-alive"
        )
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

        for body in sent + sent { jams.receiveForTesting(body, partyID: hostID, evenOwn: true) }
        XCTAssertEqual(try jam(hostID).upNext.map(\.title), ["Keep"])

        let friendID = makeJam()
        for body in sent.reversed() { jams.receiveForTesting(body, partyID: friendID, evenOwn: true) }
        XCTAssertEqual(try jam(friendID).upNext.map(\.title), ["Keep"])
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

    func testJamPermissionEnforcementAndKickedSenderRejection() throws {
        let id = makeJam()
        addToJam("One", id)
        addToJam("Two", id)

        // A non-host cannot end the Jam or kick someone.
        try friendSends(["kind": "endJam"], to: id, senderID: "guest-1")
        XCTAssertNotEqual(try jam(id).isEnded, true)
        try friendSends(["kind": "kickMember", "targetSenderID": jams.localSenderID], to: id, senderID: "guest-1")
        XCTAssertNotEqual(try jam(id).isEnded, true)

        // Once the host kicks guest-1, subsequent events from guest-1 are ignored.
        jams.kickParticipant("guest-1", from: id)
        let countBefore = try jam(id).upNext.count
        let fakeEntry: [String: Any] = [
            "id": UUID().uuidString,
            "title": "Blocked Track",
            "artist": "Bad Actor",
            "queuedBy": "Friend",
            "queuedBySenderID": "guest-1",
            "localQueuedAt": Date().timeIntervalSince1970
        ]
        try friendSends(["kind": "enqueueTrack", "entry": fakeEntry], to: id, senderID: "guest-1")
        XCTAssertEqual(try jam(id).upNext.count, countBefore)
    }

    func testJamBluetoothOutboxHandlesLargeSnapshotsAndPreservesInProgressShortPackets() {
        var outbox = JamFraming.Outbox()
        var inbox = JamFraming.Inbox()

        // Queue 30 long packets (>30 KB snapshot) — old limit of 12 dropped packets 13..30 and deadlocked.
        let expected: [Data] = (0..<30).map { i in
            Data(repeating: UInt8(i & 0xff), count: 1050)
        }
        expected.forEach { outbox.add($0) }

        var received: [Data] = []
        while let piece = outbox.next(size: 185) {
            outbox.sent(piece)
            if let whole = inbox.add(piece) {
                received.append(whole)
            }
        }
        XCTAssertEqual(received.count, expected.count)
        XCTAssertEqual(received, expected)

        // Ensure an in-progress multi-piece short packet is not evicted when 12+ short packets flood in.
        var shortOut = JamFraming.Outbox()
        var shortIn = JamFraming.Inbox()
        let firstShort = Data(repeating: 0xAA, count: 200)
        shortOut.add(firstShort)
        let firstPiece = shortOut.next(size: 80)!
        shortOut.sent(firstPiece)
        XCTAssertNil(shortIn.add(firstPiece))

        for i in 0..<20 {
            shortOut.add(Data(repeating: UInt8(i), count: 40))
        }
        var firstReassembled: Data?
        while let piece = shortOut.next(size: 80) {
            shortOut.sent(piece)
            if let done = shortIn.add(piece), done == firstShort {
                firstReassembled = done
                break
            }
        }
        XCTAssertEqual(firstReassembled, firstShort)
    }

    func testJamBeaconCompactsLargeInviteUnder512Bytes() throws {
        let eps = (1...8).compactMap { JamEndpoint(bytes: [192, 0, 2, UInt8($0)], port: UInt16(50000 + $0)) }
        let others = (1...4).map { idx in
            JamInvite.Friend(id: UInt64(idx), endpoints: Array(eps.prefix(4)))
        }
        let hugeInvite = JamInvite(key: JamSealer.newKey(), peerID: 99, isReply: false, endpoints: eps, others: others)
        let beacon = JamBeacon(
            code: "ABCD1234",
            name: String(repeating: "LongJamName", count: 8),
            host: String(repeating: "LongHostName", count: 8),
            link: hugeInvite.encoded
        )
        let data = beacon.encoded
        XCTAssertFalse(data.isEmpty)
        XCTAssertLessThanOrEqual(data.count, 512)
        let decoded = try XCTUnwrap(JamBeacon(encoded: data))
        XCTAssertEqual(decoded.code, "ABCD1234")
        XCTAssertNotNil(JamInvite(encoded: decoded.link))
    }

    func testJamUnicodeTitlesNormalizeWithoutColliding() {
        let jpA = PartyQueueService.normalizedComparable("夜に駆ける")
        let jpB = PartyQueueService.normalizedComparable("アイドル")
        XCTAssertFalse(jpA.isEmpty)
        XCTAssertNotEqual(jpA, jpB)
        XCTAssertEqual(PartyQueueService.inviteSender(in: "musejrm://jam?code=AABB-CCDD&from=Maya"), "Maya")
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

    // MARK: - Group Playlist (Messages + Shortcuts Sync, Zero ntfy)

    func testAddingSongsToGroupPlaylistDoesNotCrash() throws {
        let id = makeGroup()
        addToGroup("One", id)
        addToGroup("Two", id, note: "listen to this")
        groups.sendLocalItem(localItem(), to: id)
        XCTAssertEqual(Set(try group(id).tracks.map(\.title)), ["One", "Two", "Local Song"])
        XCTAssertEqual(try group(id).messages.map(\.text), ["listen to this"])

        groups.sendMessage(text: "hello", sticker: nil, to: id)
        XCTAssertEqual(try group(id).messages.count, 2)
        XCTAssertEqual(try group(id).pendingOutbox.count, 4)
    }

    func testGroupSyncCodecRoundTripTapbackExtractionAndCorruptionRejection() throws {
        let track = GroupPlaylistTrack(
            id: UUID(),
            title: "Stronger",
            artist: "Kanye West",
            youtubeVideoID: "PsO6ZnUZI0g",
            durationSeconds: 312,
            addedBy: "Alex",
            addedAt: 1_700_000_000
        )
        let event = GroupPlaylistEventPayload(
            id: UUID(),
            senderID: "sender-a",
            senderName: "Alex",
            timestamp: 1_700_000_000,
            kind: .addTrack,
            track: track
        )
        let envelope = GroupSyncEnvelope(
            code: "ABCD1234",
            name: "Road Trip",
            senderID: "sender-a",
            senderName: "Alex",
            seq: 1,
            digest: "deadbeef",
            events: [event]
        )
        let token = try XCTUnwrap(GroupSyncCodec.encode(envelope))
        XCTAssertTrue(token.hasPrefix(GroupSyncCodec.prefix))
        XCTAssertTrue(token.hasSuffix(GroupSyncCodec.suffix))

        // Simulate an iMessage Tapback wrapping the token in smart quotes.
        let tapback = "Liked “🎵 Road Trip: Added \"Stronger\"\n\(token)”"
        let extracted = GroupSyncCodec.extractTokens(from: tapback)
        XCTAssertEqual(extracted, [token])
        XCTAssertEqual(GroupSyncCodec.decode(token: extracted[0]), envelope)

        // Flip a character inside the token and verify CRC32 rejects corruption.
        var chars = Array(token)
        let mid = chars.count / 2
        chars[mid] = (chars[mid] == "A") ? "B" : "A"
        XCTAssertNil(GroupSyncCodec.decode(token: String(chars)))
    }

    func testGroupSongsReachAFriendOverMessagesSyncAndRemovedOnesStayRemoved() throws {
        let ownerID = makeGroup()
        let code = try group(ownerID).code

        addToGroup("Keep", ownerID)
        addToGroup("Drop", ownerID)
        let dropID = try XCTUnwrap(try group(ownerID).tracks.first { $0.title == "Drop" }?.id)
        groups.removeTrack(dropID, from: ownerID)

        // Outbox holds all 3 edits until Messages confirms `.sent`.
        let payload = try XCTUnwrap(groups.prepareOutgoingSync(for: ownerID))
        XCTAssertEqual(payload.eventIDs.count, 3)
        XCTAssertEqual(try group(ownerID).pendingOutbox.count, 3, "Outbox must not clear before send confirmation")

        groups.markOutgoingEventsSent(payload.eventIDs, for: ownerID)
        XCTAssertTrue(try group(ownerID).pendingOutbox.isEmpty)

        // Remove owner's copy to simulate a brand-new friend receiving the Messages text via Shortcuts.
        groups.groups.removeAll { $0.id == ownerID }
        let ingest = groups.ingestSyncText("Liked “\(payload.text)”")
        XCTAssertEqual(ingest.appliedCount, 1)
        let friendGroup = try XCTUnwrap(groups.groups.first { $0.code == code })
        XCTAssertEqual(friendGroup.tracks.map(\.title), ["Keep"])

        // Verify parseInviteInput supports musejrm:// and MJRM1 tokens.
        XCTAssertEqual(GroupPlaylistService.parseInviteInput("musejrm://group?code=ABCD-EFGH&name=Road")?.code, "ABCDEFGH")
        XCTAssertEqual(GroupPlaylistService.parseInviteInput(payload.text)?.code, code)
    }

    func testGroupCausalTombstoneBeatsClockSkewedAdd() throws {
        let id = makeGroup()
        let futureTrack = GroupPlaylistTrack(
            id: UUID(),
            title: "Future Track",
            artist: "Skewed Clock",
            addedBy: "Friend",
            addedAt: Date().timeIntervalSince1970 + 3600 // 1 hour ahead!
        )
        if let idx = groups.groups.firstIndex(where: { $0.id == id }) {
            groups.groups[idx].tracks.append(futureTrack)
        }
        groups.removeTrack(futureTrack.id, from: id)
        XCTAssertTrue(try group(id).tracks.isEmpty)
        let tombstone = try XCTUnwrap(try group(id).removedTrackTimestamps[futureTrack.id])
        XCTAssertGreaterThan(tombstone, futureTrack.addedAt)
    }

    // MARK: - AI Gate Cancellation & Siri Shortcut Limits

    func testAnalysisGateCancellationRemovesWaiterCleanly() async {
        let gate = AnalysisGate()
        let first = await gate.acquire(path: "/song1.m4a")
        XCTAssertTrue(first)

        let cancelledWaiter = Task {
            await gate.acquire(path: "/song2.m4a")
        }
        try? await Task.sleep(for: .milliseconds(50))
        cancelledWaiter.cancel()
        let second = await cancelledWaiter.value
        XCTAssertFalse(second, "Cancelled waiter must return false and not block the gate")

        await gate.release()
        let third = await gate.acquire(path: "/song3.m4a")
        XCTAssertTrue(third)
        await gate.release()
    }

    func testSiriAppShortcutsStayWithinAppleLimitAndIntentsStayBackground() {
        XCTAssertLessThanOrEqual(MusicPlayerShortcuts.appShortcuts.count, 10)
        XCTAssertFalse(PlaySongIntent.openAppWhenRun)
        XCTAssertFalse(ImportGroupSyncIntent.openAppWhenRun)
    }

    // MARK: - On screen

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

    func testTrendingArtistsPrunesLeakedLocalAndUnknownEntries() {
        let leakedLocal = DiscoveredArtistRecord(
            normalizedKey: "son in the red hat",
            canonicalName: "Son in the Red Hat",
            genre: "Pop & Viral",
            trendSources: [.indieUnderground],
            viralTrackTitle: "Son in the Red Hat",
            imageURLString: nil,
            iTunesArtistID: nil,
            deezerArtistID: nil,
            discoveredAt: .now,
            lastSeenTrendingAt: .now,
            isNewSinceStaticCatalog: true
        )
        let unknown = DiscoveredArtistRecord(
            normalizedKey: "unknown artist",
            canonicalName: "Unknown Artist",
            genre: "Pop & Viral",
            trendSources: [.appleCharts],
            viralTrackTitle: nil,
            imageURLString: "https://example.com/a.jpg",
            iTunesArtistID: 123,
            deezerArtistID: nil,
            discoveredAt: .now,
            lastSeenTrendingAt: .now,
            isNewSinceStaticCatalog: true
        )
        let realChartArtist = DiscoveredArtistRecord(
            normalizedKey: "kendrick lamar",
            canonicalName: "Kendrick Lamar",
            genre: "Hip-Hop",
            trendSources: [.appleCharts],
            viralTrackTitle: "tv off",
            imageURLString: "https://example.com/k.jpg",
            iTunesArtistID: 368183298,
            deezerArtistID: 525046,
            discoveredAt: .now,
            lastSeenTrendingAt: .now,
            isNewSinceStaticCatalog: false
        )
        XCTAssertTrue(TrendingArtistsService.shouldPrunePersistedArtist(leakedLocal))
        XCTAssertTrue(TrendingArtistsService.shouldPrunePersistedArtist(unknown))
        XCTAssertFalse(TrendingArtistsService.shouldPrunePersistedArtist(realChartArtist))
    }

    func testImportIDGuardsUnreleasedTagsTitleOnlyGuessesAndID3Artists() {
        XCTAssertTrue(SongIdentificationService.isTitleOnlyGuess(seedArtist: "", source: "iTunes + LRCLIB"))
        XCTAssertTrue(SongIdentificationService.isTitleOnlyGuess(seedArtist: "", source: "Video title + iTunes"))
        XCTAssertFalse(SongIdentificationService.isTitleOnlyGuess(seedArtist: "", source: "Spotify playlist + iTunes"))
        XCTAssertFalse(SongIdentificationService.isTitleOnlyGuess(seedArtist: "Kanye West", source: "iTunes + LRCLIB"))

        let tags = SongIdentificationService.versionTags("Life of the Party (OG Unreleased V1)")
        XCTAssertTrue(tags.contains("og"))
        XCTAssertTrue(tags.contains("unreleased"))
        XCTAssertTrue(tags.contains("v1"))

        let preserved = ArtistDatabase.sanitizeLocalFileTrackDetails(
            rawTitle: "Midnight Echo",
            rawArtistTag: "Vibes Radio",
            fileName: "Midnight Echo.m4a"
        )
        XCTAssertEqual(preserved.artist, "Vibes Radio")
        XCTAssertEqual(preserved.title, "Midnight Echo")
    }

    func testLocalMediaCacheProxyRangeAndMIMEValidation() {
        XCTAssertTrue(LocalMediaCacheProxy.isBlockedCacheMIME("text/html"))
        XCTAssertTrue(LocalMediaCacheProxy.isBlockedCacheMIME("application/vnd.yt-ump"))
        XCTAssertTrue(LocalMediaCacheProxy.isBlockedCacheMIME("application/vnd.apple.mpegurl"))
        XCTAssertFalse(LocalMediaCacheProxy.isBlockedCacheMIME("audio/mp4"))

        let parsed = LocalMediaCacheProxy.parseContentRange("bytes 0-163839/300000")
        XCTAssertEqual(parsed?.start, 0)
        XCTAssertEqual(parsed?.end, 163_839)
        XCTAssertEqual(parsed?.total, 300_000)
        XCTAssertNil(LocalMediaCacheProxy.parseContentRange("bytes 500-100/300000"))
        XCTAssertNil(LocalMediaCacheProxy.parseContentRange("invalid"))
    }

    func testGroupPlaylistFullSnapshotClearsOutOfSync() throws {
        let groupID = makeGroup()
        let idx = try XCTUnwrap(groups.groups.firstIndex { $0.id == groupID })
        groups.groups[idx].isOutOfSync = true
        let payload = try XCTUnwrap(groups.prepareOutgoingSync(for: groupID, includeFullSnapshot: true))
        XCTAssertTrue(payload.includesFullSnapshot)
        groups.markOutgoingEventsSent(payload.eventIDs, for: groupID, clearOutOfSync: payload.includesFullSnapshot)
        XCTAssertFalse(try group(groupID).isOutOfSync)
    }

    func testPlaylistURLParsingSupportsSoundCloudAndLocalizedSpotify() {
        let sc = PlaylistURLImporter.parsePlaylistURL("https://soundcloud.com/kanyewest/sets/donda-favorites")
        XCTAssertEqual(sc?.platform, .soundcloud)
        XCTAssertEqual(sc?.playlistID, "kanyewest/sets/donda-favorites")

        let scShort = PlaylistURLImporter.parsePlaylistURL("https://on.soundcloud.com/AbCdEf123")
        XCTAssertEqual(scShort?.platform, .soundcloud)
        XCTAssertEqual(scShort?.playlistID, "__shortlink__")

        let intlSpotify = PlaylistURLImporter.parsePlaylistURL("https://open.spotify.com/intl-es/playlist/37i9dQZF1DXcBWIGoYBM5M?si=abc")
        XCTAssertEqual(intlSpotify?.platform, .spotify)
        XCTAssertEqual(intlSpotify?.playlistID, "37i9dQZF1DXcBWIGoYBM5M")

        XCTAssertTrue(PlaylistImportManager.shouldAllowAlternateUploadFallback(for: .soundcloud))
    }

    func testPlaylistFileParserHandlesUnlimitedCSV_M3U_AndTextLists() {
        // Exportify-style CSV with >200 rows, UTF-8 BOM, quoted commas, and semicolon multi-artists
        var csvLines = ["\u{FEFF}Track Name,Artist Name(s),Duration (ms)"]
        csvLines.append("\"Hello, World\",Kendrick Lamar;SZA,215000")
        for i in 1...250 {
            csvLines.append("Song \(i),Artist \(i),180000")
        }
        let csvTracks = PlaylistFileParser.parseCSV(csvLines.joined(separator: "\n"))
        XCTAssertEqual(csvTracks.count, 251)
        XCTAssertEqual(csvTracks.first?.title, "Hello, World")
        XCTAssertEqual(csvTracks.first?.artist, "Kendrick Lamar, SZA")
        XCTAssertEqual(csvTracks.first?.durationText, "3:35")

        let m3u = """
        #EXTM3U
        #EXTINF:245,Frank Ocean - Nights
        /music/nights.mp3
        #EXTINF:198,MF DOOM - ALL CAPS
        /music/allcaps.mp3
        """
        let m3uTracks = PlaylistFileParser.parseM3U(m3u)
        XCTAssertEqual(m3uTracks.count, 2)
        XCTAssertEqual(m3uTracks[0].title, "Nights")
        XCTAssertEqual(m3uTracks[0].artist, "Frank Ocean")
        XCTAssertEqual(m3uTracks[0].durationText, "4:05")

        let pasted = """
        1. Kanye West - Flashing Lights
        2) Pyramids by Frank Ocean
        1. Kanye West - Flashing Lights
        """
        let textTracks = PlaylistFileParser.parseText(pasted)
        XCTAssertEqual(textTracks.count, 2)
        XCTAssertEqual(textTracks[0].title, "Flashing Lights")
        XCTAssertEqual(textTracks[0].artist, "Kanye West")
        XCTAssertEqual(textTracks[1].title, "Pyramids")
        XCTAssertEqual(textTracks[1].artist, "Frank Ocean")
    }

    func testUnreleasedFolderContextAndNumberedFilenameSanitization() {
        XCTAssertTrue(SongIdentificationService.isUnreleasedFolder(relativePath: "Kanye Unreleased/Yandhi/01 - Chakras.mp3"))
        XCTAssertFalse(SongIdentificationService.isUnreleasedFolder(relativePath: "Downloads/Official/Track.mp3"))

        let ctx = SongIdentificationService.folderContext(forRelativePath: "Kanye Unreleased/Yandhi/01 - Chakras.mp3")
        XCTAssertTrue(ctx.isUnreleasedFolder)
        XCTAssertEqual(ctx.albumHint, "Yandhi")

        XCTAssertTrue(ArtistDatabase.isJunkArtistString("01"))
        let numbered = ArtistDatabase.sanitizeLocalFileTrackDetails(
            rawTitle: "01 - Chakras.mp3",
            rawArtistTag: nil,
            fileName: "01 - Chakras.mp3"
        )
        XCTAssertNotEqual(numbered.artist, "01")
        XCTAssertEqual(numbered.title, "Chakras")

        let leakTrack = ArtistDatabase.detectCompilation(
            rawTitle: "Chakras",
            rawArtistTag: "Kanye West",
            fileName: "01 - Chakras.mp3",
            embeddedAlbum: "Yandhi Comp",
            durationSeconds: 185
        )
        XCTAssertNil(leakTrack)
    }

    func testGroupPlaylistReplayedTokenDoesNotFlagOutOfSync() throws {
        let groupID = makeGroup()
        let first = try XCTUnwrap(groups.prepareOutgoingSync(for: groupID, includeFullSnapshot: true))
        groups.markOutgoingEventsSent(first.eventIDs, for: groupID, clearOutOfSync: true)
        let _ = groups.ingestSyncText("Liked “\(first.text)”")
        XCTAssertFalse(try group(groupID).isOutOfSync)
    }

    func testGroupPlaylistIdentityUnseenAndSortOrder() throws {
        groups.updateDisplayName("Alex", broadcast: false)
        XCTAssertFalse(groups.needsDisplayNameSetup)

        let groupID = makeGroup()
        addToGroup("Older Song", groupID)
        let idx = try XCTUnwrap(groups.groups.firstIndex { $0.id == groupID })
        let localTrack = try XCTUnwrap(groups.groups[idx].tracks.first)
        XCTAssertTrue(groups.resolvedAdder(for: localTrack, in: groups.groups[idx]).isYou)
        XCTAssertEqual(groups.resolvedAdder(for: localTrack, in: groups.groups[idx]).label, "Added by You")

        let remoteTrack = GroupPlaylistTrack(
            title: "Friend Song",
            artist: "MF DOOM",
            addedBy: "Sam",
            addedBySenderID: "remote-sam-id",
            addedAt: localTrack.addedAt + 120
        )
        groups.groups[idx].tracks.append(remoteTrack)
        groups.groups[idx].unseenTrackIDs.append(remoteTrack.id)
        XCTAssertEqual(groups.unseenCount(for: groups.groups[idx]), 1)
        XCTAssertEqual(groups.resolvedAdder(for: remoteTrack, in: groups.groups[idx]).label, "Added by Sam")

        groups.trackSortOrder = .mostRecent
        XCTAssertEqual(groups.orderedTracks(for: groups.groups[idx]).first?.title, "Friend Song")
        groups.trackSortOrder = .playlistOrder
        XCTAssertEqual(groups.orderedTracks(for: groups.groups[idx]).first?.title, "Older Song")

        groups.markGroupViewed(id: groupID)
        XCTAssertEqual(groups.unseenCount(for: try group(groupID)), 0)
    }

    func testLocalLyricsCacheKeyIsStableAcrossDurationAndTitleDrift() {
        let baseURL = URL(fileURLWithPath: "/tmp/ThatsThat.m4a")
        let coldLaunch = MediaItem(
            id: UUID(),
            fileURL: baseURL,
            relativePath: "MF DOOM/ThatsThat.m4a",
            fileName: "ThatsThat.m4a",
            isVideo: false,
            fileSize: 4_000_000,
            modifiedAt: Date(),
            metadataTitle: "That's That",
            artist: "MF DOOM",
            durationSeconds: nil
        )
        let probed = MediaItem(
            id: UUID(),
            fileURL: baseURL,
            relativePath: "MF DOOM/ThatsThat.m4a",
            fileName: "ThatsThat.m4a",
            isVideo: false,
            fileSize: 4_000_000,
            modifiedAt: Date(),
            metadataTitle: "That’s That",
            artist: "MF DOOM",
            durationSeconds: 135.4
        )
        let jittered = MediaItem(
            id: UUID(),
            fileURL: baseURL,
            relativePath: "MF DOOM/ThatsThat.m4a",
            fileName: "ThatsThat.m4a",
            isVideo: false,
            fileSize: 4_000_000,
            modifiedAt: Date(),
            metadataTitle: "That's That",
            artist: "MF DOOM",
            durationSeconds: 136.1
        )
        let k1 = SyncedLyricsService.shared.cacheKey(for: coldLaunch)
        let k2 = SyncedLyricsService.shared.cacheKey(for: probed)
        let k3 = SyncedLyricsService.shared.cacheKey(for: jittered)
        XCTAssertEqual(k1, k2)
        XCTAssertEqual(k2, k3)
        XCTAssertTrue(k1.hasPrefix("local_"))
    }
}
