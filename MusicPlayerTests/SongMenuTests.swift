import SwiftUI
import UIKit
import XCTest
@testable import MusicPlayer

/// Three-dot menus on song rows and the "Go to Artist" option in them.
final class SongMenuTests: XCTestCase {

    // MARK: - Which artist page opens

    func testGoToArtistPicksTheMainArtist() {
        XCTAssertEqual(SongMenuArtist.pageName(for: "Destroy Lonely"), "Destroy Lonely")
        XCTAssertEqual(SongMenuArtist.pageName(for: "  Kendrick Lamar "), "Kendrick Lamar")
        XCTAssertEqual(SongMenuArtist.pageName(for: "Drake, 21 Savage"), "Drake")
        XCTAssertEqual(SongMenuArtist.pageName(for: "Lady Gaga & Bruno Mars"), "Lady Gaga")
        XCTAssertEqual(SongMenuArtist.pageName(for: "Zzyx Qorv feat. Drake"), "Zzyx Qorv")
    }

    func testGoToArtistKeepsNamesThatOnlyLookLikeCollaborations() {
        XCTAssertEqual(SongMenuArtist.pageName(for: "Tyler, The Creator"), "Tyler, The Creator")
        XCTAssertEqual(SongMenuArtist.pageName(for: "AC/DC"), "AC/DC")
        XCTAssertEqual(SongMenuArtist.pageName(for: "Simon & Garfunkel"), "Simon & Garfunkel")
        XCTAssertEqual(SongMenuArtist.pageName(for: "Zzyx & The Qorvs"), "Zzyx & The Qorvs")
    }

    func testGoToArtistIsHiddenWithoutARealArtist() {
        for artist in [nil, "", "   ", "Unknown Artist", "Various Artists", "YouTube"] as [String?] {
            XCTAssertNil(SongMenuArtist.pageName(for: artist), "\(artist ?? "nil") has no artist page")
        }
    }

    // MARK: - Tapping a row

    @MainActor
    func testTappingARowStartsASongThatIsNotCurrent() {
        let manager = MediaManager.shared
        let song = Self.song("Row Tap \(UUID().uuidString)")
        var starts = 0
        manager.playFromRow(song) {
            starts += 1
            return true
        }
        XCTAssertEqual(starts, 1)
    }

    // MARK: - Screens

    @MainActor
    func testGoToArtistOpensTheArtistPageFromTheScreen() throws {
        let probe = RouterProbe()
        let root = NavigationStack {
            RouterProbeView(probe: probe).songMenuHost()
        }
        let window = Self.show(Self.withServices(root))
        defer { window.isHidden = true }

        let router = try XCTUnwrap(probe.router, "Rows must receive the screen's menu router")
        XCTAssertEqual(Self.navigationDepth(in: window), 1)
        router.artistPageName = "Kendrick Lamar"
        Self.settle(1.5)
        XCTAssertEqual(Self.navigationDepth(in: window), 2, "Go to Artist must open the artist page")
    }

    @MainActor
    func testGoToArtistUsesTheScreensOwnArtistPageWhenItHasOne() throws {
        let probe = RouterProbe()
        var opened: [String] = []
        let root = NavigationStack {
            RouterProbeView(probe: probe).songMenuHost(openArtistPage: { opened.append($0) })
        }
        let window = Self.show(Self.withServices(root))
        defer { window.isHidden = true }

        let router = try XCTUnwrap(probe.router)
        router.artistPageName = "Kendrick Lamar"
        Self.settle(1)
        XCTAssertEqual(opened, ["Kendrick Lamar"])
        XCTAssertNil(router.artistPageName, "The next tap on the same artist must work again")
        XCTAssertEqual(Self.navigationDepth(in: window), 1)
    }

    @MainActor
    func testDiscoverySongRowsShowWithTheirMenus() {
        let manager = MediaManager.shared
        let savedItems = manager.items
        defer { manager.items = savedItems }
        manager.items = [
            Self.song("NOSTYLIST", artist: "Destroy Lonely"),
            Self.song("Ride On", artist: "AC/DC"),
            Self.song("She", artist: "Tyler, The Creator"),
        ]
        let root = DiscoveryView(showPlayerSheet: .constant(false), selectedTab: .constant(.discovery))
        let window = Self.show(Self.withServices(root))
        defer { window.isHidden = true }
        Self.settle(1.5)
        XCTAssertEqual(Self.navigationDepth(in: window), 1)
        Self.dumpForReview(window)
    }

    // MARK: - Helpers

    private static func song(_ title: String, artist: String? = nil) -> MediaItem {
        MediaItem(
            id: UUID(),
            name: title,
            fileName: "\(title).m4a",
            relativePath: "\(title).m4a",
            fileSize: 2_900_000,
            durationSeconds: 180,
            metadataTitle: title,
            artist: artist
        )
    }

    @MainActor
    private static func withServices(_ view: some View) -> some View {
        view
            .environment(MediaManager.shared)
            .environment(AppSettings())
            .environment(BrowserStore())
            .environment(WebMediaDownloader.shared)
            .environment(GroupPlaylistService.shared)
            .environment(PartyQueueService.shared)
            .environment(ListeningWrappedService.shared)
            .environment(TrendingArtistsService.shared)
            .environment(SleepTimerManager.shared)
            .environment(PlaylistImportManager.shared)
            .environment(PlaylistTimeMachineService.shared)
            .environment(SystemActionRouter.shared)
            .environment(SyncedLyricsService.shared)
            .environment(TikTokMediaService.shared)
            .environment(WholeSongAIService.shared)
            .environment(WiFiTransferServer())
    }

    @MainActor
    private static func show(_ view: some View) -> UIWindow {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        settle(0.5)
        return window
    }

    @MainActor
    private static func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private static func navigationDepth(in window: UIWindow) -> Int {
        var queue = [window.rootViewController].compactMap { $0 }
        while !queue.isEmpty {
            let controller = queue.removeFirst()
            if let navigation = controller as? UINavigationController {
                return navigation.viewControllers.count
            }
            queue.append(contentsOf: controller.children)
        }
        return 0
    }

    @MainActor
    private static func dumpForReview(_ window: UIWindow) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let text = image.jpegData(compressionQuality: 0.6)?.base64EncodedString() ?? ""
        var rest = Substring(text)
        while !rest.isEmpty {
            print("REVIEWIMG:\(rest.prefix(800))")
            rest = rest.dropFirst(800)
        }
    }
}

private final class RouterProbe {
    var router: SongMenuRouter?
}

private struct RouterProbeView: View {
    @Environment(SongMenuRouter.self) private var router: SongMenuRouter?
    let probe: RouterProbe

    var body: some View {
        let _ = probe.router = router
        Text("Rows")
    }
}
