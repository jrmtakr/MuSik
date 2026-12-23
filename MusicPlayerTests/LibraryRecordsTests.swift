import XCTest
@testable import MusicPlayer

/// Playlists and likes: restoring them from a backup, and keeping them when their file can't be read.
@MainActor
final class LibraryRecordsTests: XCTestCase {
    private let manager = MediaManager.shared

    private func playlist(_ name: String, _ songs: [String], id: UUID = UUID()) -> Playlist {
        Playlist(id: id, name: name, itemFileNames: songs)
    }

    func testMergingPlaylistsAddsWhatIsMissingAndTakesNothingOut() {
        let shared = UUID()
        let merged = MediaManager.merging(
            [
                playlist("Gym old name", ["a.m4a", "b.m4a"], id: shared),
                playlist("ROAD TRIP", ["Folder/c.m4a", "d.m4a"]),
                playlist("Only in backup", ["e.m4a"])
            ],
            into: [
                playlist("Gym", ["z.m4a", "a.m4a"], id: shared),
                playlist("Road Trip", ["Folder/d.m4a"])
            ]
        )
        XCTAssertEqual(merged.map(\.name), ["Gym", "Road Trip", "Only in backup"])
        XCTAssertEqual(merged.map(\.itemFileNames), [
            ["z.m4a", "a.m4a", "b.m4a"], ["Folder/d.m4a", "Folder/c.m4a"], ["e.m4a"]
        ])
    }

    func testMergingLikesKeepsBothAndPrefersCurrentDetails() {
        var current = MediaManager.LibraryPersistedState(likedPaths: ["a.m4a"], recentPaths: ["a.m4a"], upNextPaths: ["q.m4a"])
        current.customMetadataByPath["a.m4a"] = .init(title: "Edited")
        var backup = MediaManager.LibraryPersistedState(likedPaths: ["a.m4a", "b.m4a"], recentPaths: ["b.m4a", "a.m4a"], upNextPaths: ["old.m4a"])
        backup.customMetadataByPath["a.m4a"] = .init(title: "Before")
        backup.customMetadataByPath["b.m4a"] = .init(title: "B")
        let merged = MediaManager.merging(backup, into: current)
        XCTAssertEqual(Set(merged.likedPaths), ["a.m4a", "b.m4a"])
        XCTAssertEqual(merged.recentPaths, ["a.m4a", "b.m4a"])
        XCTAssertEqual(merged.upNextPaths, ["q.m4a"])
        XCTAssertEqual(merged.customMetadataByPath["a.m4a"]?.title, "Edited")
        XCTAssertEqual(merged.customMetadataByPath["b.m4a"]?.title, "B")
    }

    /// Makes a real backup of the app's library, loses things, and gets them back both ways.
    func testBackupBringsBackSongsPlaylistsAndLikes() async throws {
        let service = LibraryBackupService.shared
        let song = "backup \(UUID().uuidString)... live.m4a"
        let extra = "extra \(UUID().uuidString).m4a"
        let docs = MediaItem.documentsDirectory
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: docs.appendingPathComponent(name).path) }
        try Data("song".utf8).write(to: docs.appendingPathComponent(song))
        let mine = playlist("Backup test", [song])
        defer {
            for name in [song, extra] { try? FileManager.default.removeItem(at: docs.appendingPathComponent(name)) }
            manager.playlists.removeAll { $0.id == mine.id }
            manager.likedPaths.remove(song)
            manager.loadLocalFiles()
            manager.flushStateBeforeTermination()
        }
        manager.loadLocalFiles()
        manager.playlists.append(mine)
        manager.likedPaths.insert(song)

        let made = await service.createFullBackup()
        let backup = try XCTUnwrap(made, service.lastError ?? "")
        XCTAssertNil(service.lastWarning)
        XCTAssertEqual(service.latestBackupURL, backup)

        for mode in [BackupRestoreMode.merge, .replace] {
            try? FileManager.default.removeItem(at: docs.appendingPathComponent(song))
            try Data("extra".utf8).write(to: docs.appendingPathComponent(extra))
            manager.playlists.removeAll { $0.id == mine.id }
            manager.likedPaths.remove(song)
            manager.loadLocalFiles()
            manager.flushStateBeforeTermination()

            let restored = await service.restoreBackup(from: backup, mode: mode)
            XCTAssertTrue(restored, service.lastError ?? "")
            XCTAssertTrue(exists(song), mode.rawValue)
            XCTAssertEqual(exists(extra), mode == .merge, mode.rawValue)
            XCTAssertEqual(manager.playlists.first { $0.id == mine.id }?.itemFileNames, [song], mode.rawValue)
            XCTAssertTrue(manager.likedPaths.contains(song), mode.rawValue)
            XCTAssertTrue(manager.items.contains { $0.relativePath == song }, mode.rawValue)
            XCTAssertFalse(service.isWorking)
        }
    }

    func testDamagedPlaylistFileDoesNotWipePlaylists() throws {
        let mine = playlist("Survives", ["a.m4a"])
        let liked = "liked \(UUID().uuidString).m4a"
        manager.playlists.append(mine)
        manager.likedPaths.insert(liked)
        defer {
            manager.playlists.removeAll { $0.id == mine.id }
            manager.likedPaths.remove(liked)
            manager.flushStateBeforeTermination()
        }
        manager.flushStateBeforeTermination()
        manager.reloadAllFromDisk() // A normal launch, which also refreshes the spare copies.

        let folder = LibraryRestore.appLibrary.appSupport
        for name in ["playlists.json", "library_state.json"] {
            try Data("{ damaged".utf8).write(to: folder.appendingPathComponent(name))
        }
        manager.playlists = []
        manager.likedPaths = []
        manager.reloadAllFromDisk()

        XCTAssertTrue(manager.hasLoadedLibraryRecords)
        XCTAssertEqual(manager.playlists.first { $0.id == mine.id }?.itemFileNames, ["a.m4a"])
        XCTAssertTrue(manager.likedPaths.contains(liked))
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) where name.contains(".damaged-") {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    // MARK: - Likes on songs that are streaming

    private func stream(_ title: String, artist: String, videoID: String?, seconds: Double? = 180) -> MediaItem {
        let path = "__remote__/https://media.example/\(UUID().uuidString)"
        if let videoID { manager.customMetadataByPath[path] = .init(sourceVideoID: videoID) }
        return MediaItem(
            id: UUID(), name: title, fileName: "\(title).m4a", relativePath: path, fileSize: 0, dateAdded: .now,
            durationSeconds: seconds, metadataTitle: title, artist: artist
        )
    }

    private func save(_ title: String, artist: String, videoID: String?, seconds: Double = 180) throws -> MediaItem {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("like_\(UUID().uuidString).m4a")
        try Data("audio".utf8).write(to: url)
        return try XCTUnwrap(manager.fastImportDownloadedFile(
            from: url, preferredFileName: "Like_\(UUID().uuidString).m4a", title: title, artist: artist,
            durationSeconds: seconds, sourceVideoID: videoID, playlistID: nil
        ))
    }

    private func cleanUpLikes(after streams: [MediaItem], saved: [MediaItem] = []) {
        for item in streams { manager.customMetadataByPath[item.relativePath] = nil }
        for item in saved { manager.delete(item) }
        manager.likedStreams = []
        manager.flushStateBeforeTermination()
    }

    func testLikeOnAStreamSurvivesANewLinkAndMovesToTheSavedSong() throws {
        let videoID = "like\(UUID().uuidString)"
        let first = stream("Night Drive", artist: "Test Artist", videoID: videoID)
        let sameSongLater = stream("Night Drive", artist: "Test Artist", videoID: videoID)
        manager.likedStreams = []
        manager.toggleFavorite(first)
        XCTAssertTrue(manager.isFavorite(first))
        XCTAssertTrue(manager.isFavorite(sameSongLater), "a new link for the same song is still liked")
        XCTAssertEqual(manager.unsavedLikes.map(\.title), ["Night Drive"])
        XCTAssertFalse(manager.likedPaths.contains { $0.hasPrefix("__remote__/") })

        manager.flushStateBeforeTermination()
        manager.reloadAllFromDisk()
        XCTAssertEqual(manager.unsavedLikes.map(\.title), ["Night Drive"], "it's still there after reopening the app")

        let saved = try save("Night Drive", artist: "Test Artist", videoID: videoID)
        defer { cleanUpLikes(after: [first, sameSongLater], saved: [saved]) }
        XCTAssertTrue(manager.favoriteItems.contains { $0.relativePath == saved.relativePath })
        XCTAssertTrue(manager.unsavedLikes.isEmpty)
        XCTAssertTrue(manager.isFavorite(sameSongLater))

        manager.toggleFavorite(sameSongLater)
        XCTAssertFalse(manager.isFavorite(saved), "unliking the stream unlikes the saved song")
        XCTAssertFalse(manager.isFavorite(sameSongLater))
    }

    func testLikeDoesNotMoveToAnotherVersion() throws {
        let playing = stream("Circles Test", artist: "Test Artist", videoID: "new\(UUID().uuidString)", seconds: 200)
        manager.likedStreams = []
        manager.toggleFavorite(playing)
        let other = try save("Circles Test", artist: "Test Artist", videoID: "old\(UUID().uuidString)", seconds: 150)
        defer { cleanUpLikes(after: [playing], saved: [other]) }
        XCTAssertFalse(manager.isFavorite(other))
        XCTAssertTrue(manager.isFavorite(playing))
    }

    func testOldLikesOnTemporaryLinksAreRecovered() {
        var state = MediaManager.LibraryPersistedState(likedPaths: ["mine.m4a", "__remote__/a", "__remote__/b", "__remote__/c"])
        state.customMetadataByPath = [
            "__remote__/a": .init(sourceVideoID: "saved"),
            "__remote__/b": .init(sourceVideoID: "streamed"),
            "Saved.m4a": .init(sourceVideoID: "saved", downloadedVideoID: "saved")
        ]
        state.listeningHistory = [ListeningHistoryEntry(title: "Streamed", artist: "Artist", sourceVideoID: "streamed")]
        let recovered = MediaManager.recoveringStreamLikes(in: state)
        XCTAssertEqual(Set(recovered.likedPaths), ["mine.m4a", "Saved.m4a"])
        XCTAssertEqual(recovered.likedStreams?.map(\.videoID), ["streamed"])
        XCTAssertEqual(recovered.likedStreams?.first?.title, "Streamed")
    }
}
