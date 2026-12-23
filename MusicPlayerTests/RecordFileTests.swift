import XCTest
@testable import MusicPlayer

final class RecordFileTests: XCTestCase {
    private var folder: URL!
    private var url: URL { folder.appendingPathComponent("list.json") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("record_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func file() -> RecordFile<[String]> { RecordFile(url: url) }
    private func saved() throws -> [String] { try JSONDecoder().decode([String].self, from: Data(contentsOf: url)) }

    func testNewFileCanBeSavedAndReadBack() throws {
        let first = file()
        XCTAssertFalse(first.save(["too early"]), "nothing is written before the first load")
        guard case .none = first.load() else { return XCTFail("expected no file") }
        XCTAssertTrue(first.save(["a"]))
        guard case .value(["a"]) = file().load() else { return XCTFail("expected the saved list") }
    }

    func testDamagedFileComesBackFromTheSpareCopy() throws {
        try Data(#"["a","b"]"#.utf8).write(to: url)
        _ = file().load()
        try Data(#"["a","b","#.utf8).write(to: url)

        let next = file()
        guard case .spareCopy(["a", "b"]) = next.load() else { return XCTFail("expected the spare copy") }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(names.filter { $0.contains("damaged") }.count, 1, "the damaged file is kept")
        XCTAssertTrue(next.save(["a", "b", "c"]))
        XCTAssertEqual(try saved(), ["a", "b", "c"])
    }

    func testDamagedFileWithoutASpareCopyIsSetAside() throws {
        try Data("junk".utf8).write(to: url)
        let only = file()
        guard case .lost = only.load() else { return XCTFail("expected lost") }
        let aside = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: folder.path).first { $0.contains("damaged") })
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(aside)), Data("junk".utf8))
        XCTAssertTrue(only.save(["new"]))
    }

    func testFileThatCannotBeOpenedIsNeverSavedOver() throws {
        // A folder in the file's place can't be read as a file, like a file on a phone that's still locked.
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let locked = file()
        guard case .unavailable = locked.load() else { return XCTFail("expected unavailable") }
        XCTAssertFalse(locked.isLoaded)
        XCTAssertFalse(locked.save([]))

        try FileManager.default.removeItem(at: url)
        try Data(#"["mine"]"#.utf8).write(to: url)
        guard case .value(["mine"]) = locked.load() else { return XCTFail("expected the list once it can be read") }
        XCTAssertTrue(locked.save(["mine", "more"]))
    }

    func testSpareCopyIsRefreshedNowAndThen() throws {
        let often = RecordFile<[String]>(url: url, spareInterval: 0)
        _ = often.load()
        often.save(["1"])
        often.save(["1", "2"])
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(contentsOf: often.spareURL)), ["1"])
    }
}
