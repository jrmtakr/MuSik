import XCTest
@testable import MusicPlayer

/// Backup and restore, run on folders made for each test, never on the app's own library.
final class LibraryBackupTests: XCTestCase {
    private var root: URL!
    private var restore: LibraryRestore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("backup_test_\(UUID().uuidString)")
        restore = LibraryRestore(documents: root.appendingPathComponent("Documents"), appSupport: root.appendingPathComponent("Support"))
        try FileManager.default.createDirectory(at: restore.documents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: restore.appSupport, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func put(_ text: String, _ path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func text(_ path: String) -> String? {
        (try? Data(contentsOf: root.appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Every file under the test's Documents and Support folders with its contents.
    private func library() -> [String: String] {
        var all: [String: String] = [:]
        for folder in ["Documents", "Support"] {
            for path in LibraryRestore.files(in: root.appendingPathComponent(folder), includingHidden: true) {
                all["\(folder)/\(path)"] = text("\(folder)/\(path)")
            }
        }
        return all
    }

    private func archive(_ files: KeyValuePairs<String, String>, zip64Threshold: UInt64 = UInt64(UInt32.max)) throws -> URL {
        var sources: [BackupArchive.Source] = []
        for (index, file) in files.enumerated() {
            let url = root.appendingPathComponent("source_\(index)")
            try Data(file.value.utf8).write(to: url)
            sources.append(.init(diskURL: url, archivePath: file.key, byteSize: Int64(file.value.utf8.count)))
        }
        let url = root.appendingPathComponent("backup_\(UUID().uuidString).zip")
        XCTAssertEqual(try BackupArchive.write(sources, to: url, zip64Threshold: zip64Threshold) { _, _, _ in }, [])
        return url
    }

    private func prepare(_ url: URL, replacing: Bool) throws -> LibraryRestore.Prepared {
        try restore.prepare(archiveURL: url, replacing: replacing, isReadable: { _, data in
            (try? JSONSerialization.jsonObject(with: data)) != nil
        }, progress: { _, _, _, _ in })
    }

    func testChecksumMatchesTheZipStandard() {
        var crc = CRC32()
        crc.update(Data("123456789".utf8))
        XCTAssertEqual(crc.value, 0xCBF4_3926)
        var pieces = CRC32()
        pieces.update(Data("1234".utf8))
        pieces.update(Data("56789".utf8))
        XCTAssertEqual(pieces.value, 0xCBF4_3926)
    }

    func testBackupsOver4GBCanBeReadBack() throws {
        // A low limit makes the archive use the same 64-bit fields a library over 4 GB does.
        for limit in [UInt64(0), 40, 200] {
            let url = try archive(["metadata/playlists.json": "[]", "media/A.m4a": "first", "media/B.m4a": "second"], zip64Threshold: limit)
            let contents = try BackupArchive.readContents(of: url)
            XCTAssertFalse(contents.isMissingFiles)
            XCTAssertEqual(contents.entries.map(\.path), ["metadata/playlists.json", "media/A.m4a", "media/B.m4a"])
            let handle = try FileHandle(forReadingFrom: url)
            let out = root.appendingPathComponent("out")
            try BackupArchive.extract(contents.entries[2], from: handle, to: out)
            XCTAssertEqual(text("out"), "second")
        }
    }

    func testUnreadableSongIsReportedAndTheRestIsKept() throws {
        let good = root.appendingPathComponent("good")
        try Data("good".utf8).write(to: good)
        let url = root.appendingPathComponent("partial.zip")
        let missing = try BackupArchive.write([
            .init(diskURL: root.appendingPathComponent("gone"), archivePath: "media/Gone.m4a", byteSize: 10),
            .init(diskURL: good, archivePath: "media/Good.m4a", byteSize: 4)
        ], to: url) { _, _, _ in }
        XCTAssertEqual(missing, ["media/Gone.m4a"])
        XCTAssertEqual(try BackupArchive.readContents(of: url).entries.map(\.path), ["media/Good.m4a"])
    }

    func testReplaceGivesBackExactlyTheBackup() throws {
        try put("same", "Documents/Kept.m4a")
        try put("newer", "Documents/Changed.m4a")
        try put("extra", "Documents/Folder/Extra.m4a")
        try put("model", "Documents/huggingface/model.bin")
        try put("[1]", "Support/playlists.json")
        try put("old cover", "Support/Covers/old.jpg")
        try put("other", "Support/browser.json")
        let url = try archive([
            "metadata/playlists.json": "[2]", "metadata/Covers/new.jpg": "new cover",
            "media/Kept.m4a": "same", "media/Changed.m4a": "older", "media/Wait... What.m4a": "dots"
        ])

        try restore.install(try prepare(url, replacing: true))

        XCTAssertEqual(library(), [
            "Documents/Kept.m4a": "same", "Documents/Changed.m4a": "older", "Documents/Wait... What.m4a": "dots",
            "Documents/huggingface/model.bin": "model",
            "Support/playlists.json": "[2]", "Support/Covers/new.jpg": "new cover", "Support/browser.json": "other"
        ])
        XCTAssertFalse(FileManager.default.fileExists(atPath: restore.documents.appendingPathComponent("Folder").path))
    }

    func testReplaceChangesNothingWhenOneSongIsDamaged() throws {
        try put("mine", "Documents/Mine.m4a")
        try put("[1]", "Support/playlists.json")
        let before = library()
        let url = try archive(["metadata/playlists.json": "[2]", "media/A.m4a": "healthy", "media/B.m4a": "tobedamaged"])
        var bytes = try Data(contentsOf: url)
        let range = try XCTUnwrap(bytes.range(of: Data("tobedamaged".utf8)))
        bytes[range.lowerBound] = 0
        try bytes.write(to: url)

        XCTAssertThrowsError(try prepare(url, replacing: true))
        XCTAssertEqual(library(), before)

        // Merging takes what's healthy and names the rest.
        let merge = try prepare(url, replacing: false)
        XCTAssertEqual(merge.damaged, ["B.m4a"])
        try restore.install(merge)
        XCTAssertEqual(text("Documents/A.m4a"), "healthy")
        XCTAssertEqual(text("Documents/Mine.m4a"), "mine")
    }

    func testReplaceIsRefusedForACutOffOrUnreadableBackup() throws {
        try put("mine", "Documents/Mine.m4a")
        let before = library()
        let short = try archive(["media/A.m4a": "a", "metadata/manifest.json": #"{"mediaCount": 2}"#])
        XCTAssertThrowsError(try prepare(short, replacing: true)) {
            XCTAssertEqual($0 as? LibraryRestore.RestoreError, .incompleteBackup)
        }
        let badRecords = try archive(["metadata/playlists.json": "not json", "media/A.m4a": "a"])
        XCTAssertThrowsError(try prepare(badRecords, replacing: true))

        // What older versions wrote for a library over 4 GB: the position of the file list capped at 32 bits.
        let old = try archive(["media/A.m4a": "a"])
        var bytes = try Data(contentsOf: old)
        bytes.replaceSubrange(bytes.count - 6..<bytes.count - 2, with: [0xFF, 0xFF, 0xFF, 0xFF])
        try bytes.write(to: old)
        XCTAssertThrowsError(try prepare(old, replacing: true))
        XCTAssertEqual(library(), before)
        try restore.install(try prepare(old, replacing: false))
        XCTAssertEqual(text("Documents/A.m4a"), "a", "the songs in an old backup can still be merged in")
    }

    func testMergeHandsOverPlaylistsAndLikesInsteadOfSkippingThem() throws {
        try put("mine", "Documents/A.m4a")
        try put("[1]", "Support/playlists.json")
        let url = try archive([
            "metadata/playlists.json": "[2]", "metadata/library_state.json": "{}", "metadata/Covers/c.jpg": "cover",
            "media/A.m4a": "theirs", "media/B.m4a": "b", "metadata/../../escape": "no", "metadata/unknown.json": "no"
        ])
        let prepared = try prepare(url, replacing: false)
        XCTAssertEqual(prepared.recordsToMerge.mapValues { String(decoding: $0, as: UTF8.self) },
                       ["playlists.json": "[2]", "library_state.json": "{}"])
        try restore.install(prepared)
        XCTAssertEqual(library(), [
            "Documents/A.m4a": "mine", "Documents/B.m4a": "b",
            "Support/playlists.json": "[1]", "Support/Covers/c.jpg": "cover"
        ])
    }

    /// Closes the app after every possible step of a Replace and checks the next launch puts everything back.
    func testReplaceCutOffPartwayIsUndoneAtTheNextLaunch() throws {
        try put("one", "Documents/One.m4a")
        try put("two", "Documents/Two.m4a")
        try put("[1]", "Support/playlists.json")
        let before = library()
        let url = try archive(["metadata/playlists.json": "[2]", "media/One.m4a": "ONE", "media/Three.m4a": "three"])
        let fm = FileManager.default
        let work = restore.appSupport.appendingPathComponent("RestoreInProgress")
        let staged = ["metadata/playlists.json", "media/One.m4a", "media/Three.m4a"]
        let steps: [(String, String)] = [
            ("Documents/Two.m4a", "old/media/Two.m4a"),
            ("Support/playlists.json", "old/metadata/playlists.json"),
            ("new/metadata/playlists.json", "Support/playlists.json"),
            ("Documents/One.m4a", "old/media/One.m4a"),
            ("new/media/One.m4a", "Documents/One.m4a"),
            ("new/media/Three.m4a", "Documents/Three.m4a")
        ]
        func place(_ path: String) -> URL {
            path.hasPrefix("old/") || path.hasPrefix("new/") ? work.appendingPathComponent(path) : root.appendingPathComponent(path)
        }
        for count in 0...steps.count {
            _ = try prepare(url, replacing: true)
            try JSONEncoder().encode(["staged": staged]).write(to: work.appendingPathComponent("plan.json"))
            for (from, to) in steps.prefix(count) {
                try fm.createDirectory(at: place(to).deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: place(from), to: place(to))
            }
            XCTAssertTrue(restore.recoverIfInterrupted())
            XCTAssertEqual(library(), before, "after \(count) steps")
        }
    }

    func testFailureWhileMovingPutsEverythingBack() throws {
        try put("one", "Documents/One.m4a")
        try put("keep", "Documents/Blocked")
        let before = library()
        // "Blocked" is a file, so nothing can be moved to a folder with that name.
        let prepared = try prepare(try archive(["media/One.m4a": "ONE", "media/Blocked/Song.m4a": "x"]), replacing: false)
        XCTAssertThrowsError(try restore.install(prepared))
        XCTAssertEqual(library(), before)
    }

    func testCancelledUnpackingLeavesNothingBehind() async throws {
        try put("mine", "Documents/Mine.m4a")
        let before = library()
        let url = try archive(["media/A.m4a": "a"])
        let restore = self.restore!
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try restore.prepare(archiveURL: url, replacing: true, isReadable: { _, _ in true }, progress: { _, _, _, _ in })
        }
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(library(), before)
    }

    #if canImport(Compression)
    func testBackupZippedAgainOnAComputerCanBeRead() throws {
        // media/Song.m4a with "la " 200 times, compressed by an ordinary ZIP tool.
        let zip = "UEsDBBQAAAAIAOVbl11tzMw6CwAAAFgCAAAOAAAAbWVkaWEvU29uZy5tNGHLSVTIGUWjiNoIAFBLAQIUAxQAAAAIAOVbl11tzMw6CwAAAFgCAAAOAAAA"
            + "AAAAAAAAAACAAQAAAABtZWRpYS9Tb25nLm00YVBLBQYAAAAAAQABADwAAAA3AAAAAAA="
        let url = root.appendingPathComponent("compressed.zip")
        try XCTUnwrap(Data(base64Encoded: zip)).write(to: url)
        try restore.install(try prepare(url, replacing: false))
        XCTAssertEqual(text("Documents/Song.m4a"), String(repeating: "la ", count: 200))
    }
    #endif
}
