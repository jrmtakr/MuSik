import SwiftUI
import UIKit
import XCTest
@testable import MusicPlayer

/// Draws every Jam screen with a busy Jam in it. Each picture is attached to the test result, and saved to
/// /tmp/jam-shots when that folder exists.
@MainActor
final class JamScreenTests: XCTestCase {
    private var jams: PartyQueueService { .shared }
    private let hostID = "host-phone", mayaID = "maya-phone", dreID = "dre-phone", samID = "sam-phone"

    override func tearDown() async throws {
        jams.stopObservingParty()
        jams.parties.removeAll { $0.name == "Friday Mix" }
        jams.activePartyID = nil
    }

    private func cover(_ colors: [UIColor], _ name: String) throws -> String {
        let size = CGSize(width: 400, height: 400)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            let gradient = CGGradient(colorsSpace: nil, colors: colors.map(\.cgColor) as CFArray, locations: nil)!
            context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 400, y: 400), options: [])
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("jam-cover-\(name).png")
        try XCTUnwrap(image.pngData()).write(to: url)
        return url.absoluteString
    }

    private func entry(_ title: String, _ artist: String, by name: String, _ id: String, _ colors: [UIColor]) throws -> PartyQueueEntry {
        PartyQueueEntry(
            id: UUID(), title: title, artist: artist, youtubeVideoID: nil, durationSeconds: 204,
            artworkURLString: try cover(colors, title.filter(\.isLetter)), queuedBy: name, queuedBySenderID: id,
            localQueuedAt: Date().timeIntervalSince1970, serverQueuedAt: nil
        )
    }

    private func busyJam() throws -> PartyQueueSession {
        let now = Date().timeIntervalSince1970
        let playing = try entry("Night Drive", "Coral Avenue", by: "Maya", mayaID, [.systemPurple, .systemPink, .systemOrange])
        return PartyQueueSession(
            id: UUID(), code: "QWERTYUP", name: "Friday Mix",
            upNext: [
                try entry("Slow Tide", "Harbor Kids", by: "Dre", dreID, [.systemTeal, .systemBlue]),
                try entry("Paper Suns With a Very Long Name That Runs On", "Lena Vale", by: "JRM", jams.localSenderID, [.systemYellow, .systemRed]),
                try entry("Greenhouse", "Otis Fern", by: "Maya", mayaID, [.systemMint, .systemGreen]),
                try entry("Velvet Hour", "Nova Reyes", by: "Sam", samID, [.systemIndigo, .systemPink])
            ],
            nowPlayingEntry: playing,
            playedHistory: [try entry("Static Love", "The Lanterns", by: "Dre", dreID, [.darkGray, .systemBlue])],
            hostSenderID: hostID, hostName: "Alex", guestsCanControlPlayback: true,
            participants: [
                JamParticipant(id: hostID, name: "Alex", isHost: true, lastSeenAt: now),
                JamParticipant(id: jams.localSenderID, name: "JRM", isHost: false, lastSeenAt: now),
                JamParticipant(id: mayaID, name: "Maya", isHost: false, lastSeenAt: now),
                JamParticipant(id: dreID, name: "Dre", isHost: false, lastSeenAt: now)
            ],
            livePlayback: JamPlaybackState(
                entryID: playing.id, title: playing.title, artist: playing.artist, youtubeVideoID: nil, durationSeconds: 204,
                isPlaying: false, positionSeconds: 86, playbackRate: 1, updatedAt: now, updatedBy: "Alex"
            ),
            isEnded: false, linkKey: JamSealer.newKey()
        )
    }

    private func draw(
        _ name: String, dark: Bool = true, scrollBy: CGFloat = 0, _ screen: some View, ready: () -> Void = {}
    ) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = UIHostingController(rootView: screen
            .environment(MediaManager.shared)
            .environment(SleepTimerManager.shared)
            .environment(AppSettings())
            .environment(WebMediaDownloader.shared)
            .environment(GroupPlaylistService.shared)
            .environment(PartyQueueService.shared)
            .environment(TrendingArtistsService.shared)
            .environment(TikTokMediaService.shared))
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(500))
        ready()
        try await Task.sleep(for: .milliseconds(700))
        if scrollBy > 0 {
            let list = try XCTUnwrap(Self.scrollView(in: window))
            list.setContentOffset(CGPoint(x: 0, y: list.contentOffset.y + scrollBy), animated: true)
            try await Task.sleep(for: .milliseconds(900))
        }

        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.8))
        let attachment = XCTAttachment(data: jpeg, uniformTypeIdentifier: "public.jpeg")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        try? jpeg.write(to: URL(fileURLWithPath: "/tmp/jam-shots/\(name).jpg"))
    }

    private static func scrollView(in view: UIView) -> UIScrollView? {
        if let list = view as? UICollectionView { return list }
        return view.subviews.lazy.compactMap(scrollView).first
    }

    private func jamScreen(_ id: UUID) -> some View {
        NavigationStack { PartyQueueDetailView(partyID: id, showPlayerSheet: .constant(false)) }
    }

    func testJamPlayerDrawsWithFriendsAndAQueue() async throws {
        let jam = try busyJam()
        jams.parties.insert(jam, at: 0)
        jams.activePartyID = jam.id
        let maya = try XCTUnwrap(JamLinkID.make(from: mayaID))
        let peers = [
            JamLinkedPeer(id: try XCTUnwrap(JamLinkID.make(from: hostID)), name: "Alex", reach: .direct),
            JamLinkedPeer(id: maya, name: "Maya", reach: .direct),
            JamLinkedPeer(id: try XCTUnwrap(JamLinkID.make(from: dreID)), name: "Dre", reach: .through(maya))
        ]
        let link = { self.jams.setPeersForTesting(peers, partyID: jam.id) }

        try await draw("1-player", jamScreen(jam.id), ready: link)
        XCTAssertEqual(jams.reachedFriends(in: jam.id), 3)
        try await draw("2-scrolled", scrollBy: 640, jamScreen(jam.id), ready: link)
        try await draw("3-light", dark: false, jamScreen(jam.id), ready: link)
        try await draw("4-cut-off", jamScreen(jam.id)) { self.jams.setPeersForTesting([], partyID: jam.id) }
    }

    func testNewJamAndInviteDraw() async throws {
        var jam = PartyQueueSession(id: UUID(), code: "QWERTYUP", name: "Friday Mix")
        jam.hostSenderID = jams.localSenderID
        jam.participants = [JamParticipant(id: jams.localSenderID, name: "JRM", isHost: true, lastSeenAt: Date().timeIntervalSince1970)]
        jam.linkKey = JamSealer.newKey()
        jams.parties.insert(jam, at: 0)
        jams.activePartyID = jam.id
        try await draw("5-new-jam", jamScreen(jam.id))
        try await draw("6-invite", JamInviteSheet(party: jam))
        try await draw("7-add-music", CollaborativeAddSongsSheet(
            navigationTitle: "Add music", actionTitle: "Add", onSendLocal: { _ in },
            onSendSearched: { _, _, _, _, _ in }, jamStyle: true
        ))
    }

    func testJoiningStepsDraw() async throws {
        var jam = PartyQueueSession(id: UUID(), code: "QWERTYUP", name: "Friday Mix")
        jam.hostName = "Alex"
        jam.linkKey = JamSealer.newKey()
        jams.parties.insert(jam, at: 0)
        jams.activePartyID = jam.id
        XCTAssertTrue(jams.isStillJoining(jam))
        try await draw("8-joining", jamScreen(jam.id))
        try await draw("9-reply", NavigationStack { JamConnectView(party: jam, step: .reply) })
        try await draw("10-stuck", NavigationStack { JamConnectView(party: jam, step: .stuck) })
    }
}
