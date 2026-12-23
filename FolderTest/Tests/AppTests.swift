#if os(iOS)
import XCTest
@testable import FolderTest

final class AppTests: XCTestCase {
    private var place: URL!

    override func setUpWithError() throws {
        place = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: place) }

    func testATextCarriesItsInvite() throws {
        let song = GroupSong(id: UUID(), title: "One", fileExtension: "m4a", size: 1, checks: [1], addedAt: .now, addedBy: "a")
        let address = try XCTUnwrap(JamEndpoint(bytes: [192, 168, 1, 7], port: 50000))
        let invite = JamInvite(key: JamSealer.newKey(), peerID: 9, isReply: false, endpoints: [address])
        let note = TextNote(songs: Array(repeating: song, count: 5), invite: invite.encoded)
        XCTAssertTrue(note.body.hasPrefix("MuseSong: One, One, One and 2 more\n"))
        XCTAssertEqual(TextNote.invite(note.body + "\nsee you").flatMap(JamInvite.init(encoded:)), invite)
        XCTAssertNil(TextNote.invite("MuseSong: hello"))
    }

    func testReadsFilesThatAreNotOnThePhoneYet() {
        XCTAssertEqual(ICloudFolder.realName(".a.json.icloud").name, "a.json")
        XCTAssertTrue(ICloudFolder.realName(".a.json.icloud").isPlaceholder)
        XCTAssertFalse(ICloudFolder.realName("a.json").isPlaceholder)
        XCTAssertTrue(ICloudFolder.isFull(NSError(domain: NSCocoaErrorDomain, code: NSUbiquitousFileNotUploadedDueToQuotaError)))
    }

    /// Two whole phones through one real folder and Apple's own file coordination, with the app's own encryption.
    func testTwoPhonesShareARealFolder() async throws {
        let shared = place.appendingPathComponent("Shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let bookmark = UserDefaults.standard.data(forKey: "folder.bookmark")
        defer { UserDefaults.standard.set(bookmark, forKey: "folder.bookmark") }
        _ = shared.startAccessingSecurityScopedResource()
        UserDefaults.standard.set(try shared.bookmarkData(), forKey: "folder.bookmark")
        guard let one = ICloudFolder.remembered(), let two = ICloudFolder.remembered() else {
            throw XCTSkip("the simulator didn't hand out the folder")
        }
        defer { one.close(); two.close() }
        let a = try GroupEngine(directory: place.appendingPathComponent("a"), name: "a", sealer: { JamSealer(key: $0) })
        let b = try GroupEngine(directory: place.appendingPathComponent("b"), name: "b", sealer: { JamSealer(key: $0) })
        await a.use(one)
        await b.use(two)
        await a.start(.opened)
        await b.start(.opened)
        let file = try TestSong.make(named: "Test", pitch: 440)
        let song = try await a.add(file, title: "Test")
        XCTAssertGreaterThan(song.size, 3_000_000)
        for _ in 0..<300 where !(await b.state.me.have.contains(song.id)) { try await Task.sleep(for: .seconds(0.1)) }
        XCTAssertEqual(try Data(contentsOf: b.url(song)), try Data(contentsOf: file))
        for engine in [a, b] {
            await engine.change(EngineSettings(usesFolder: false, usesDirect: false))
            await engine.stop()
        }
    }
}
#endif
