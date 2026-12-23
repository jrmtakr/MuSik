import XCTest
@testable import MusicPlayer

/// A song shows once across the queue: Shuffle All, Continue Playing, streamed songs and Discover More.
final class QueueRepeatTests: XCTestCase {

    // MARK: - Two saved copies of one song

    func testCopiesOfTheSameSongAreFoundAndTheBestOneIsKept() {
        let video = Self.song("Espresso (Official Video)", artist: "Sabrina Carpenter", seconds: 175.4)
        let audio = Self.song("Espresso", artist: "Sabrina Carpenter", seconds: 175)
        let pairs = SavedSongCopies.lookalikes(
            in: [video, audio],
            duration: { $0.durationSeconds },
            rank: { $0.relativePath == audio.relativePath ? 1 : 0 }
        )
        XCTAssertEqual(pairs.map(\.copy), [video])
        XCTAssertEqual(pairs.map(\.kept), [audio])
    }

    func testDifferentVersionsAndDifferentSongsAreNotCopies() {
        let songs = [
            Self.song("Hello", artist: "Adele", seconds: 295),
            Self.song("Hello", artist: "Lionel Richie", seconds: 295),
            Self.song("Hello (Live)", artist: "Adele", seconds: 295),
            Self.song("Hello (Remix)", artist: "Adele", seconds: 295),
            Self.song("Hello (Clean)", artist: "Adele", seconds: 295),
            Self.song("Hello", artist: "Adele", seconds: 340),
            Self.song("Hello", artist: nil, seconds: 295),
            Self.song("Hello", artist: "Unknown Artist", seconds: 295),
            Self.song("Hello", artist: "Adele", seconds: nil)
        ]
        let pairs = SavedSongCopies.lookalikes(in: songs, duration: { $0.durationSeconds }, rank: { _ in 0 })
        XCTAssertTrue(pairs.isEmpty, "\(pairs)")
    }

    func testOneChangedLineMakesTwoRecordingsDifferent() {
        let rate = RecordingComparison.sampleRate
        // Eight random notes a second, so that no two seconds sound alike.
        func melody(seconds: Int, seed: UInt64) -> [Float] {
            var state = seed
            var pitch = 220.0, phase = 0.0
            return (0..<seconds * rate).map { i in
                if i % (rate / 8) == 0 {
                    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    pitch = 150 + Double((state >> 33) % 350)
                }
                phase += 2 * .pi * pitch / Double(rate)
                return Float(0.2 * sin(phase))
            }
        }
        let song = melody(seconds: 40, seed: 7)
        let laterAndQuieter = [Float](repeating: 0, count: rate / 2) + song.map { $0 * 0.6 }
        XCTAssertEqual(RecordingComparison.isSameThroughout(song, laterAndQuieter), true)

        var newLine = song
        newLine.replaceSubrange(rate * 4..<rate * 7, with: melody(seconds: 3, seed: 8))
        XCTAssertEqual(RecordingComparison.isSameThroughout(song, newLine), false)
        XCTAssertNil(RecordingComparison.isSameThroughout([Float](repeating: 0, count: rate * 40), song))
    }

    // MARK: - Playing Next and Continue Playing

    @MainActor
    func testShuffleAllKeepsBothVersionsUnlessTheyAreTheSameRecording() throws {
        let manager = MediaManager.shared
        let restore = Self.saveState(of: manager)
        var imported: [MediaItem] = []
        defer {
            for item in imported { manager.delete(item) }
            restore()
        }
        let artist = "Queue Artist \(UUID().uuidString)"
        for title in ["First Song", "Second Song", "Second Song"] {
            imported.append(try Self.importSong(title, artist: artist, into: manager))
        }
        let paths = Set(imported.map(\.relativePath))
        XCTAssertEqual(paths.count, 3)
        manager.activePlaylistID = nil
        manager.activeOfflineScope = nil
        manager.isShuffleEnabled = false
        manager.currentItem = nil

        // Same title, artist and length, but nothing shows that they're the same recording: both play.
        manager.reshuffleQueueWithAllCachedMedia()
        XCTAssertEqual(manager.upNextPaths.filter(paths.contains).count, 3)
        XCTAssertTrue(manager.continuePlayingItems.allSatisfy { !paths.contains($0.relativePath) })

        SavedSongCopies.remember(true, for: SavedSongCopies.Pair(copy: imported[1], kept: imported[2]))
        manager.reshuffleQueueWithAllCachedMedia()
        XCTAssertEqual(manager.upNextPaths.filter(paths.contains).count, 2)
        XCTAssertTrue(manager.continuePlayingItems.allSatisfy { !paths.contains($0.relativePath) })

        manager.clearUpNext()
        XCTAssertEqual(manager.continuePlayingItems.filter { paths.contains($0.relativePath) }.count, 3)
    }

    @MainActor
    func testAQueuedSongIsLeftOutOfContinuePlaying() throws {
        let manager = MediaManager.shared
        let restore = Self.saveState(of: manager)
        var imported: [MediaItem] = []
        defer {
            for item in imported { manager.delete(item) }
            restore()
        }
        for title in ["One", "Two", "Three"] {
            imported.append(try Self.importSong(title, artist: "Queue Artist", into: manager))
        }
        manager.upNextPaths = []
        manager.manualQueuePaths = []
        manager.isShuffleEnabled = false
        manager.currentItem = imported[0]
        manager.activePlaylistID = nil
        manager.activeOfflineScope = .customPaths(title: "Queue Test", paths: imported.map(\.relativePath))
        XCTAssertEqual(manager.continuePlayingItems.map(\.relativePath), [imported[1].relativePath, imported[2].relativePath])

        manager.addToQueue(imported[1])
        XCTAssertEqual(manager.continuePlayingItems.map(\.relativePath), [imported[2].relativePath])
    }

    // MARK: - Streamed songs

    @MainActor
    func testSavedCopyOfAStreamedSongIsNotQueued() throws {
        let manager = MediaManager.shared
        let restore = Self.saveState(of: manager)
        let savedHistory = manager.listeningHistory
        var imported: [MediaItem] = []
        defer {
            for item in imported { manager.delete(item) }
            manager.listeningHistory = savedHistory
            restore()
        }
        DiscoverQueueService.syncModeForNewTrack(fromDiscoverQueue: false)
        manager.activePlaylistID = nil
        manager.activeOfflineScope = nil
        manager.currentItem = nil
        // Adding a song by hand undoes an earlier Clear, which would also stop saved songs from being queued.
        let other = try Self.importSong("Other", artist: "Queue Artist", into: manager)
        imported.append(other)
        manager.addToQueue(other)

        let streamedID = "streamed-\(UUID().uuidString)"
        manager.recordListeningHistory(title: "Streamed \(streamedID)", artist: "Queue Artist", sourceVideoID: streamedID)
        XCTAssertTrue(manager.wasJustStreamed(videoID: streamedID))
        XCTAssertFalse(manager.wasJustStreamed(videoID: "another"))
        XCTAssertFalse(manager.wasJustStreamed(videoID: nil))

        let streamed = try Self.importSong("Streamed", artist: "Queue Artist", videoID: streamedID, queues: true, into: manager)
        let downloaded = try Self.importSong("Downloaded", artist: "Queue Artist", videoID: UUID().uuidString, queues: true, into: manager)
        imported += [streamed, downloaded]
        XCTAssertFalse(manager.upNextPaths.contains(streamed.relativePath))
        XCTAssertTrue(manager.upNextPaths.contains(downloaded.relativePath))
    }

    // MARK: - Discover More

    func testDiscoverMoreLeavesOutSongsAlreadyListed() {
        let listed = Self.discover("a", videoID: "vid-a", title: "Espresso", artist: "Sabrina Carpenter")
        let sameUpload = Self.discover("b", videoID: "vid-a", title: "Something Else", artist: "Sabrina Carpenter")
        let otherUpload = Self.discover("c", videoID: "vid-c", title: "Espresso", artist: "Sabrina Carpenter")
        let savedCopy = Self.discover("d", videoID: nil, title: "Taste", artist: "Sabrina Carpenter", local: "Taste.m4a")
        let new = Self.discover("e", videoID: "vid-e", title: "Please Please Please", artist: "Sabrina Carpenter")
        let result = DiscoverQueueService.newSongs(
            in: [listed, sameUpload, otherUpload, savedCopy, new],
            shownIDs: DiscoverQueueService.shownKeys(for: listed).union(["local:Taste.m4a"]),
            shownNorms: [DiscoverQueueService.normalizedTrackKey(title: listed.title, artist: listed.artist)]
        )
        XCTAssertEqual(result.map(\.id), ["e"])
    }

    // MARK: - Guessed video IDs

    @MainActor
    func testAutoCleanupNeverDeletesAFileWhoseVideoIDIsOnlyAGuess() throws {
        let manager = MediaManager.shared
        let restore = Self.saveState(of: manager)
        // Cleanup looks at the whole library, so songs from other tests are protected while it runs.
        let savedLikes = manager.likedPaths
        manager.likedPaths = Set(manager.items.map(\.relativePath))
        var imported: [MediaItem] = []
        defer {
            for item in imported where manager.items.contains(where: { $0.relativePath == item.relativePath }) {
                manager.delete(item)
            }
            manager.likedPaths = savedLikes
            restore()
        }
        manager.upNextPaths = []
        manager.manualQueuePaths = []
        manager.currentItem = nil
        let guessedID = UUID().uuidString, downloadedID = UUID().uuidString
        let own = try Self.importSong("Own File", artist: "Queue Artist", into: manager)
        let download = try Self.importSong("Download", artist: "Queue Artist", videoID: downloadedID, into: manager)
        imported = [own, download]
        manager.setSourceVideoID(guessedID, for: own)
        XCTAssertNil(manager.confirmedVideoID(forPath: own.relativePath))
        XCTAssertEqual(manager.confirmedVideoID(forPath: download.relativePath), downloadedID)

        _ = manager.cleanUnlikedStorage(olderThanDays: 0, maxBytes: 1, automaticOnly: true)
        XCTAssertTrue(manager.items.contains { $0.relativePath == own.relativePath })
        XCTAssertFalse(manager.items.contains { $0.relativePath == download.relativePath })
    }

    @MainActor
    func testManualClearNeverDeletesAPossibleImportUnlessAsked() throws {
        let manager = MediaManager.shared
        let restore = Self.saveState(of: manager)
        let savedLikes = manager.likedPaths
        manager.likedPaths = Set(manager.items.map(\.relativePath))
        var imported: [MediaItem] = []
        defer {
            for item in imported where manager.items.contains(where: { $0.relativePath == item.relativePath }) {
                manager.delete(item)
            }
            manager.likedPaths = savedLikes
            restore()
        }
        func isSaved(_ item: MediaItem) -> Bool {
            manager.items.contains { $0.relativePath == item.relativePath }
        }
        manager.upNextPaths = []
        manager.manualQueuePaths = []
        manager.currentItem = nil
        let own = try Self.importSong("Own File", artist: "Clear Artist", into: manager)
        let guessed = try Self.importSong("Guessed File", artist: "Clear Artist", into: manager)
        let download = try Self.importSong("Download", artist: "Clear Artist", videoID: UUID().uuidString, into: manager)
        let queued = try Self.importSong("Queued", artist: "Clear Artist", videoID: UUID().uuidString, into: manager)
        let liked = try Self.importSong("Liked", artist: "Clear Artist", videoID: UUID().uuidString, into: manager)
        imported = [own, guessed, download, queued, liked]
        manager.setSourceVideoID(UUID().uuidString, for: guessed)
        manager.upNextPaths = [queued.relativePath]
        manager.likedPaths.insert(liked.relativePath)

        // What the person is told will be deleted.
        let downloads = manager.clearableUnlikedItems(includingPossibleImports: false)
        XCTAssertEqual(downloads.map(\.relativePath), [download.relativePath])
        let everything = manager.clearableUnlikedItems(includingPossibleImports: true)
        XCTAssertEqual(
            Set(everything.map(\.relativePath)),
            [own.relativePath, guessed.relativePath, download.relativePath]
        )

        // Even handed the full list, the main choice leaves out possible imports.
        XCTAssertEqual(manager.clearUnlikedItems(everything, includingPossibleImports: false).removedCount, 1)
        XCTAssertFalse(isSaved(download))
        for item in [own, guessed, queued, liked] { XCTAssertTrue(isSaved(item)) }

        // A song that wasn't in the count the person saw stays.
        XCTAssertEqual(manager.clearUnlikedItems([own], includingPossibleImports: true).removedCount, 1)
        XCTAssertFalse(isSaved(own))
        for item in [guessed, queued, liked] { XCTAssertTrue(isSaved(item)) }
    }

    func testAnUnconfirmedIDDoesNotCountOnFormatsYouTubeNeverServes() {
        var entry = MediaManager.CustomTrackMetadata()
        entry.title = "Circles"
        entry.sourceVideoID = "guess"
        XCTAssertFalse(MediaManager.canStandIn(path: "Circles.mp3", entry: entry))
        XCTAssertTrue(MediaManager.canStandIn(path: "Circles.m4a", entry: entry))
        entry.downloadedVideoID = "guess"
        XCTAssertTrue(MediaManager.canStandIn(path: "Circles.mp3", entry: entry))
        entry.sourceVideoID = "another"
        XCTAssertNil(MediaManager.confirmedVideoID(in: entry))
    }

    // MARK: - Helpers

    private static func song(_ title: String, artist: String?, seconds: Double?) -> MediaItem {
        let file = "\(UUID().uuidString).m4a"
        return MediaItem(
            id: UUID(),
            name: title,
            fileName: file,
            relativePath: file,
            fileSize: 1,
            dateAdded: .now,
            durationSeconds: seconds,
            metadataTitle: title,
            artist: artist
        )
    }

    private static func discover(
        _ id: String, videoID: String?, title: String, artist: String, local: String? = nil
    ) -> DiscoverQueueItem {
        DiscoverQueueItem(
            id: id, videoID: videoID, title: title, artist: artist, album: nil, artworkURL: nil,
            durationSeconds: nil, durationText: nil, kind: .song, localRelativePath: local, relationReason: ""
        )
    }

    @MainActor
    private static func importSong(
        _ title: String, artist: String, videoID: String? = nil, queues: Bool = false, into manager: MediaManager
    ) throws -> MediaItem {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("queue_\(UUID().uuidString).m4a")
        try Data("audio".utf8).write(to: url)
        return try XCTUnwrap(manager.fastImportDownloadedFile(
            from: url,
            preferredFileName: "Queue_\(UUID().uuidString).m4a",
            title: title,
            artist: artist,
            durationSeconds: 180,
            sourceVideoID: videoID,
            playlistID: nil,
            recordRecentOnSuccess: queues,
            enqueueSongID: false,
            flushState: false
        ))
    }

    @MainActor
    private static func saveState(of manager: MediaManager) -> () -> Void {
        let upNext = manager.upNextPaths
        let manual = manager.manualQueuePaths
        let current = manager.currentItem
        let playlistID = manager.activePlaylistID
        let scope = manager.activeOfflineScope
        let shuffle = manager.isShuffleEnabled
        let playingDiscover = DiscoverQueueService.isPlayingFromDiscoverQueueSync
        return {
            manager.upNextPaths = upNext
            manager.manualQueuePaths = manual
            manager.currentItem = current
            manager.activePlaylistID = playlistID
            manager.activeOfflineScope = scope
            manager.isShuffleEnabled = shuffle
            DiscoverQueueService.syncModeForNewTrack(fromDiscoverQueue: playingDiscover)
        }
    }
}
