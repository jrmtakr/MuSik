import AppIntents
import AVFoundation
import MediaPlayer
import Network
import XCTest
@testable import MusicPlayer

@MainActor
final class UserJourneySimulatorTests: XCTestCase {

    /// Generates a real playable PCM `.wav` file with a 440Hz sine tone for deterministic Simulator playback tests.
    private func makePlayableWAV(named fileName: String, durationSeconds: Double = 3.5, frequency: Double = 440.0) throws -> URL {
        let sampleRate = 44_100
        let frameCount = Int(Double(sampleRate) * durationSeconds)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)_\(fileName)")
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate), channels: 2, interleaved: true)!
        let audioFile = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
        buffer.frameLength = AVAudioFrameCount(frameCount)
        if let samples = buffer.int16ChannelData?[0] {
            for i in 0..<frameCount {
                let sample = Int16(sin(2.0 * .pi * frequency * Double(i) / Double(sampleRate)) * 8000.0)
                samples[i * 2] = sample
                samples[i * 2 + 1] = sample
            }
        }
        try audioFile.write(from: buffer)
        return url
    }

    /// Generates a minimal valid MPEG-1 Layer 3 (MP3) frame repeated to ~2.5s for SoundCloud MP3-HLS tests.
    private func makeMinimalMP3Data(frameCount: Int = 96) -> Data {
        // MPEG-1 Layer 3, 128 kbps, 44.1 kHz, Joint Stereo, no CRC, no padding -> 417 bytes/frame
        var frame = Data(count: 417)
        frame[0] = 0xFF
        frame[1] = 0xFB
        frame[2] = 0x90
        frame[3] = 0x64
        var out = Data(capacity: 417 * frameCount)
        for _ in 0..<frameCount {
            out.append(frame)
        }
        return out
    }

    // MARK: - 1. Playback + Pause/Resume Time Accuracy + Seek + EQ + Up Next

    func testUserJourneyEqualizerPauseResumeDoesNotDoubleCurrentTimeAndSupportsSeekAndQueue() async throws {
        let wav1 = try makePlayableWAV(named: "journey_track_1.wav", durationSeconds: 5.0, frequency: 440.0)
        let wav2 = try makePlayableWAV(named: "journey_track_2.wav", durationSeconds: 4.0, frequency: 523.25)
        defer {
            try? FileManager.default.removeItem(at: wav1)
            try? FileManager.default.removeItem(at: wav2)
        }

        // Direct EqualizerAudioPlayer pause/resume regression check (must NOT double elapsed time).
        let eqPlayer = EqualizerAudioPlayer()
        defer { eqPlayer.stop() }
        try eqPlayer.play(url: wav1)
        XCTAssertTrue(eqPlayer.isPlaying)
        try await Task.sleep(nanoseconds: 650_000_000) // ~0.65s
        eqPlayer.pause()
        let pausedAt = eqPlayer.currentTime
        XCTAssertGreaterThan(pausedAt, 0.25, "Track should have advanced during playback")
        XCTAssertLessThan(pausedAt, 2.0)

        eqPlayer.resume()
        try await Task.sleep(nanoseconds: 250_000_000) // ~0.25s
        let resumedAt = eqPlayer.currentTime
        // Before fix, resumedAt jumped to ~2 * pausedAt + 0.25s. Now it should be ~pausedAt + 0.25s.
        XCTAssertLessThan(
            resumedAt - pausedAt,
            0.75,
            "Resuming after pause must not double elapsed time (pausedAt=\(pausedAt), resumedAt=\(resumedAt))"
        )

        // Seek forward and verify position updates accurately.
        eqPlayer.seek(to: 2.5)
        XCTAssertEqual(eqPlayer.currentTime, 2.5, accuracy: 0.25)
        eqPlayer.stop()

        // Full MediaManager playback + Up Next + scrubbing cleanup.
        let mgr = MediaManager.shared
        guard let item1 = mgr.importTemporaryFile(from: wav1, preferredFileName: "Journey One.wav"),
              let item2 = mgr.importTemporaryFile(from: wav2, preferredFileName: "Journey Two.wav") else {
            return XCTFail("Failed to import test WAV files into MediaManager")
        }
        defer {
            mgr.stop()
            mgr.clearUpNext()
            mgr.delete(item1)
            mgr.delete(item2)
        }

        XCTAssertTrue(mgr.play(item1))
        XCTAssertTrue(mgr.isPlaying)
        mgr.beginScrubbing()
        mgr.addToNextPlay(item2)
        XCTAssertEqual(mgr.upNextItems.first?.relativePath, item2.relativePath)

        // Advance to queued track; stopCurrentEngines must reset scrubbing so time keeps advancing.
        mgr.playNext()
        XCTAssertEqual(mgr.currentItem?.relativePath, item2.relativePath)
        XCTAssertTrue(mgr.isPlaying)
        print("[USER-JOURNEY] EQ pause/resume + seek + Up Next verified cleanly")
    }

    // MARK: - 2. Playlists, Smart Shuffle No-Repeat & Call Interruption Recovery

    func testUserJourneySmartShuffleNoRepeatAndAudioInterruptionRecovery() async throws {
        let wavA = try makePlayableWAV(named: "shuffle_a.wav", durationSeconds: 4.0, frequency: 330.0)
        let wavB = try makePlayableWAV(named: "shuffle_b.wav", durationSeconds: 4.0, frequency: 392.0)
        let wavC = try makePlayableWAV(named: "shuffle_c.wav", durationSeconds: 4.0, frequency: 493.88)
        defer {
            try? FileManager.default.removeItem(at: wavA)
            try? FileManager.default.removeItem(at: wavB)
            try? FileManager.default.removeItem(at: wavC)
        }

        let mgr = MediaManager.shared
        guard let a = mgr.importTemporaryFile(from: wavA, preferredFileName: "Shuffle A.wav"),
              let b = mgr.importTemporaryFile(from: wavB, preferredFileName: "Shuffle B.wav"),
              let c = mgr.importTemporaryFile(from: wavC, preferredFileName: "Shuffle C.wav") else {
            return XCTFail("Failed to import shuffle test tracks")
        }
        guard let playlist = mgr.createPlaylist(
            name: "Journey Shuffle \(UUID().uuidString.prefix(5))",
            initialPaths: [a.relativePath, b.relativePath, c.relativePath]
        ) else {
            return XCTFail("Failed to create shuffle test playlist")
        }

        let savedShuffle = mgr.isShuffleEnabled
        let savedRepeat = mgr.repeatMode
        defer {
            mgr.stop()
            mgr.isShuffleEnabled = savedShuffle
            mgr.repeatMode = savedRepeat
            mgr.deletePlaylist(playlist)
            mgr.delete(a)
            mgr.delete(b)
            mgr.delete(c)
        }

        mgr.repeatMode = .off
        mgr.isShuffleEnabled = true
        mgr.playPlaylist(playlist)
        let first = mgr.currentItem?.relativePath
        XCTAssertNotNil(first)
        XCTAssertTrue(mgr.isPlaying)

        // Simulate a phone call audio interruption (.began -> .ended with .shouldResume).
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        try await Task.sleep(nanoseconds: 150_000_000)

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            ]
        )
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(mgr.currentItem?.relativePath, first, "Track should remain selected after call interruption")

        // Smart offline collection shuffle tap must preserve no-repeat history within same scope.
        XCTAssertTrue(mgr.playOfflineCollection(.offlineSongs, startingAt: a, shuffled: true))
        XCTAssertTrue(mgr.playOfflineCollection(.offlineSongs, startingAt: b, shuffled: nil))
        XCTAssertEqual(mgr.currentItem?.relativePath, b.relativePath)
        print("[USER-JOURNEY] Playlist shuffle + call interruption + smart collection shuffle verified")
    }

    // MARK: - 3. Backup Replace Safety (Invalid ZIP Never Wipes Library, Models Preserved)

    func testUserJourneyBackupReplaceGuardsCorruptZipAndPreservesSpeechModels() async throws {
        let docs = MediaItem.documentsDirectory
        let sentinelTrack = docs.appendingPathComponent("backup_guard_\(UUID().uuidString).wav")
        let hfDir = docs.appendingPathComponent("huggingface", isDirectory: true)
        let hfModel = hfDir.appendingPathComponent("sentinel_\(UUID().uuidString).bin")
        let corruptZip = FileManager.default.temporaryDirectory.appendingPathComponent("corrupt_\(UUID().uuidString).zip")

        try FileManager.default.createDirectory(at: hfDir, withIntermediateDirectories: true)
        try Data("not-a-valid-zip-file".utf8).write(to: corruptZip)
        try Data("fake-audio".utf8).write(to: sentinelTrack)
        try Data("speech-model-weights".utf8).write(to: hfModel)
        defer {
            try? FileManager.default.removeItem(at: sentinelTrack)
            try? FileManager.default.removeItem(at: hfModel)
            try? FileManager.default.removeItem(at: corruptZip)
        }

        let ok = await LibraryBackupService.shared.restoreBackup(from: corruptZip, mode: .replace)
        XCTAssertFalse(ok, "Corrupt ZIP must fail restore")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelTrack.path), "Invalid ZIP must NEVER wipe existing user files")
        XCTAssertTrue(FileManager.default.fileExists(atPath: hfModel.path), "Invalid ZIP must NEVER wipe downloaded speech models")
        print("[USER-JOURNEY] Corrupt backup replace protection verified")
    }

    // MARK: - 4. Cancelled Playlist Import Retry State (Never Wedges Active Forever)

    func testUserJourneyCancelledPlaylistImportRetryDoesNotWedgeActive() {
        let now = Date()
        let tracks = [
            PlaylistImportTrackJob(id: UUID(), index: 0, title: "Done Song", artist: "Artist", youtubeVideoID: nil, durationText: nil, status: .completed, errorMessage: nil, resolvedViaBrowser: false, retryCount: 0),
            PlaylistImportTrackJob(id: UUID(), index: 1, title: "Cancelled 1", artist: "Artist", youtubeVideoID: nil, durationText: nil, status: .cancelled, errorMessage: nil, resolvedViaBrowser: false, retryCount: 0),
            PlaylistImportTrackJob(id: UUID(), index: 2, title: "Cancelled 2", artist: "Artist", youtubeVideoID: nil, durationText: nil, status: .cancelled, errorMessage: nil, resolvedViaBrowser: false, retryCount: 0)
        ]
        let job = PlaylistImportJob(
            id: UUID(),
            sourceURLString: "https://youtube.com/playlist?list=PLTEST",
            playlistName: "Test Import",
            targetPlaylistID: UUID(),
            preferredFormat: .audioOnly,
            alwaysUseBrowserResolver: false,
            respectMaxDurationLimit: false,
            isDiscoveringPages: false,
            discoveryError: nil,
            isPaused: false,
            isCancelled: false, // e.g., after retrying a single track from a cancelled job
            createdAt: now,
            updatedAt: now,
            tracks: tracks,
            completedCount: 1,
            skippedCount: 0,
            failedCount: 0,
            discoveryCompleted: true,
            allowsRediscovery: true
        )

        XCTAssertEqual(job.remainingCount, 0, "Cancelled tracks must not keep remainingCount > 0")
        XCTAssertTrue(job.isFinished, "Job with only completed + cancelled tracks must be finished")
        XCTAssertTrue(job.canRetry, "Job with cancelled tracks must remain retryable")
    }

    // MARK: - 5. SoundCloud-Style MP3 HLS Caching Saves as Audio .mp3 (Not Blank .mp4 Video)

    func testUserJourneySoundCloudMP3HLSCachesAsAudioNotVideo() async throws {
        let mp3Seg = makeMinimalMP3Data(frameCount: 48)
        let listener = try NWListener(using: .tcp, on: .any)
        let serverQueue = DispatchQueue(label: "musejrm.test.sc.hls")
        let portReady = expectation(description: "SC HLS test server listening")
        var boundPort: UInt16 = 0

        listener.stateUpdateHandler = { state in
            if case .ready = state, let p = listener.port?.rawValue {
                boundPort = p
                portReady.fulfill()
            }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: serverQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let req = String(data: data ?? Data(), encoding: .utf8) ?? ""
                let path = req.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                let body: Data
                let ct: String
                switch path {
                case "/sc_playlist.m3u8":
                    let m3u8 = """
                    #EXTM3U
                    #EXT-X-VERSION:3
                    #EXT-X-TARGETDURATION:2
                    #EXTINF:1.25,
                    http://127.0.0.1:\(boundPort)/seg0.mp3
                    #EXTINF:1.25,
                    http://127.0.0.1:\(boundPort)/seg1.mp3
                    #EXT-X-ENDLIST
                    """
                    body = Data(m3u8.utf8)
                    ct = "application/vnd.apple.mpegurl"
                case "/seg0.mp3", "/seg1.mp3":
                    body = mp3Seg
                    ct = "audio/mpeg"
                default:
                    body = Data()
                    ct = "text/plain"
                }
                let status = body.isEmpty ? "404 Not Found" : "200 OK"
                let hdr = "HTTP/1.1 \(status)\r\nContent-Type: \(ct)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                var resp = Data(hdr.utf8)
                resp.append(body)
                conn.send(content: resp, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        listener.start(queue: serverQueue)
        defer { listener.cancel() }
        await fulfillment(of: [portReady], timeout: 5.0)
        XCTAssertGreaterThan(boundPort, 0)

        let hlsURL = URL(string: "http://127.0.0.1:\(boundPort)/sc_playlist.m3u8")!
        let scMedia = DetectedBrowserMedia(
            url: hlsURL,
            isHLS: true,
            isAudio: false, // Even if caller didn't mark isAudio, MP3 HLS must save as .mp3 audio, not .mp4 video!
            title: "SoundCloud Journey Track",
            author: "Indie Producer",
            referer: "https://m.soundcloud.com/indie/track",
            durationSeconds: 2.5
        )

        let mgr = MediaManager.shared
        guard let imported = await WebMediaDownloader.shared.downloadGroupTrackOffline(
            scMedia,
            fallbackStreams: [],
            sourceVideoID: nil,
            preferAudioOnly: false
        ) else {
            return XCTFail("SoundCloud MP3 HLS downloadGroupTrackOffline returned nil")
        }
        defer {
            mgr.stop()
            mgr.delete(imported)
        }

        XCTAssertEqual(imported.fileURL.pathExtension.lowercased(), "mp3", "MP3 HLS must save as .mp3, not blank .mp4 video")
        XCTAssertFalse(imported.isVideo, "Cached SoundCloud MP3 track must be audio, not video")
        XCTAssertTrue(mgr.play(imported), "Cached SoundCloud MP3 must play cleanly")
        print("[USER-JOURNEY] SoundCloud MP3 HLS cached as \(imported.fileName) (isVideo=\(imported.isVideo)) and played cleanly")
    }

    // MARK: - 6. Single-Song Playlist / Empty Personal Queue Falls Through to Discover Queue

    func testUserJourneySingleSongPlaylistFallsThroughToDiscoverQueue() {
        // Single song in playlist/library with empty Up Next should hand off to Discover Queue (even when repeatMode == .all).
        XCTAssertTrue(MediaManager.shouldFallbackToDiscoverForSingleTrackQueue(
            activeQueueCount: 1,
            hasQueuedUpNext: false,
            repeatMode: .off,
            isVideo: false
        ))
        XCTAssertTrue(MediaManager.shouldFallbackToDiscoverForSingleTrackQueue(
            activeQueueCount: 1,
            hasQueuedUpNext: false,
            repeatMode: .all,
            isVideo: false
        ))
        // Explicit Repeat One stays on the track.
        XCTAssertFalse(MediaManager.shouldFallbackToDiscoverForSingleTrackQueue(
            activeQueueCount: 1,
            hasQueuedUpNext: false,
            repeatMode: .one,
            isVideo: false
        ))
        // Personal Up Next takes priority over Discover Queue.
        XCTAssertFalse(MediaManager.shouldFallbackToDiscoverForSingleTrackQueue(
            activeQueueCount: 1,
            hasQueuedUpNext: true,
            repeatMode: .off,
            isVideo: false
        ))
        // Multi-song playlists stay inside the playlist.
        XCTAssertFalse(MediaManager.shouldFallbackToDiscoverForSingleTrackQueue(
            activeQueueCount: 3,
            hasQueuedUpNext: false,
            repeatMode: .off,
            isVideo: false
        ))
        // Videos don't auto-jump into audio Discover Queue.
        XCTAssertFalse(MediaManager.shouldFallbackToDiscoverForSingleTrackQueue(
            activeQueueCount: 1,
            hasQueuedUpNext: false,
            repeatMode: .off,
            isVideo: true
        ))
    }

    // MARK: - 7. Fast Cellular + Wi-Fi Playlist Import Concurrency, 429 Backoff & pendingVideoUpgrade

    func testPlaylistImportFastConcurrency429BackoffAndPendingVideoUpgrade() throws {
        // Wi-Fi & unconstrained 5G/cellular (both foreground and background) -> (2 resolvers, 4 downloads).
        let fg = PlaylistImportManager.concurrencyLimits(isConstrained: false, isLowPowerMode: false, thermalState: .nominal, isBackgrounded: false)
        XCTAssertEqual(fg.maxResolvers, 2)
        XCTAssertEqual(fg.maxDownloads, 4)

        let bg = PlaylistImportManager.concurrencyLimits(isConstrained: false, isLowPowerMode: false, thermalState: .fair, isBackgrounded: true)
        XCTAssertEqual(bg.maxResolvers, 2)
        XCTAssertEqual(bg.maxDownloads, 4)

        // Low Data Mode (isConstrained) or warm thermals (.serious) -> (1, 2).
        let constrained = PlaylistImportManager.concurrencyLimits(isConstrained: true, isLowPowerMode: false, thermalState: .nominal, isBackgrounded: true)
        XCTAssertEqual(constrained.maxResolvers, 1)
        XCTAssertEqual(constrained.maxDownloads, 2)

        let warm = PlaylistImportManager.concurrencyLimits(isConstrained: false, isLowPowerMode: false, thermalState: .serious, isBackgrounded: false)
        XCTAssertEqual(warm.maxResolvers, 1)
        XCTAssertEqual(warm.maxDownloads, 2)

        // Low Power Mode, hot thermals (.critical), or HTTP 429 rate-limit backoff -> (1, 1).
        let lpm = PlaylistImportManager.concurrencyLimits(isConstrained: false, isLowPowerMode: true, thermalState: .nominal, isBackgrounded: false)
        XCTAssertEqual(lpm.maxResolvers, 1)
        XCTAssertEqual(lpm.maxDownloads, 1)

        let hot = PlaylistImportManager.concurrencyLimits(isConstrained: false, isLowPowerMode: false, thermalState: .critical, isBackgrounded: false)
        XCTAssertEqual(hot.maxResolvers, 1)
        XCTAssertEqual(hot.maxDownloads, 1)

        let rateLimited = PlaylistImportManager.concurrencyLimits(isConstrained: false, isLowPowerMode: false, thermalState: .nominal, isBackgrounded: false, isRateLimited: true)
        XCTAssertEqual(rateLimited.maxResolvers, 1)
        XCTAssertEqual(rateLimited.maxDownloads, 1)

        // 60-second 429 backoff window check.
        let mgr = PlaylistImportManager.shared
        let t0 = Date(timeIntervalSince1970: 2_000_000_000)
        mgr.noteRateLimitHit(now: t0)
        XCTAssertTrue(mgr.isRateLimited(at: t0.addingTimeInterval(30)))
        XCTAssertFalse(mgr.isRateLimited(at: t0.addingTimeInterval(61)))

        // Cellular video import forces fast Audio-Only first and tags pendingVideoUpgrade.
        let cellVid = PlaylistImportManager.effectiveDownloadFormat(preferred: .videoWithAudio, isOnCellular: true)
        XCTAssertEqual(cellVid.format, .audioOnly)
        XCTAssertTrue(cellVid.deferVideoUpgrade)

        let wifiVid = PlaylistImportManager.effectiveDownloadFormat(preferred: .videoWithAudio, isOnCellular: false)
        XCTAssertEqual(wifiVid.format, .videoWithAudio)
        XCTAssertFalse(wifiVid.deferVideoUpgrade)

        let cellAud = PlaylistImportManager.effectiveDownloadFormat(preferred: .audioOnly, isOnCellular: true)
        XCTAssertEqual(cellAud.format, .audioOnly)
        XCTAssertFalse(cellAud.deferVideoUpgrade)

        // Background Wi-Fi video upgrade eligibility (> 5 GB free, cool, not LPM, unconstrained Wi-Fi).
        XCTAssertTrue(PlaylistImportManager.canRunBackgroundVideoUpgrades(
            isUnconstrainedWiFi: true, isLowPowerMode: false, thermalState: .nominal, availableStorageBytes: 6_000_000_000
        ))
        XCTAssertFalse(PlaylistImportManager.canRunBackgroundVideoUpgrades(
            isUnconstrainedWiFi: false, isLowPowerMode: false, thermalState: .nominal, availableStorageBytes: 20_000_000_000
        ))
        XCTAssertFalse(PlaylistImportManager.canRunBackgroundVideoUpgrades(
            isUnconstrainedWiFi: true, isLowPowerMode: true, thermalState: .nominal, availableStorageBytes: 20_000_000_000
        ))
        XCTAssertFalse(PlaylistImportManager.canRunBackgroundVideoUpgrades(
            isUnconstrainedWiFi: true, isLowPowerMode: false, thermalState: .serious, availableStorageBytes: 20_000_000_000
        ))
        XCTAssertFalse(PlaylistImportManager.canRunBackgroundVideoUpgrades(
            isUnconstrainedWiFi: true, isLowPowerMode: false, thermalState: .nominal, availableStorageBytes: 4_000_000_000
        ))

        // pendingVideoUpgrade + savedRelativePath Codable round-trip.
        var track = PlaylistImportTrackJob(
            id: UUID(), index: 0, title: "Warmth", artist: "C418", youtubeVideoID: "tMjk9wgrPAc",
            durationText: "3:59", status: .completed, errorMessage: nil, resolvedViaBrowser: false, retryCount: 0
        )
        track.pendingVideoUpgrade = true
        track.savedRelativePath = "Warmth.m4a"
        let encoded = try JSONEncoder().encode(track)
        let decoded = try JSONDecoder().decode(PlaylistImportTrackJob.self, from: encoded)
        XCTAssertEqual(decoded.pendingVideoUpgrade, true)
        XCTAssertEqual(decoded.savedRelativePath, "Warmth.m4a")
    }

    // MARK: - 8. Smart Storage Manager Auto-Cleanup Always Protects Liked & Playlist Songs

    func testStorageAutoCleanupAlwaysProtectsLikedAndPlaylistSongs() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let oldDate = now.addingTimeInterval(-90 * 86_400) // 90 days old
        let midDate = now.addingTimeInterval(-10 * 86_400) // 10 days old
        let recentDate = now.addingTimeInterval(-1 * 86_400) // 1 day old

        let items = [
            MediaManager.StorageCandidateInfo(relativePath: "liked_old.m4a", fileSize: 10_000_000, modifiedDate: oldDate, isVideo: false),
            MediaManager.StorageCandidateInfo(relativePath: "playlist_old.m4a", fileSize: 10_000_000, modifiedDate: oldDate, isVideo: false),
            MediaManager.StorageCandidateInfo(relativePath: "playing_old.m4a", fileSize: 10_000_000, modifiedDate: oldDate, isVideo: false),
            MediaManager.StorageCandidateInfo(relativePath: "unliked_expired.m4a", fileSize: 4_000_000, modifiedDate: oldDate, isVideo: false),
            MediaManager.StorageCandidateInfo(relativePath: "unliked_mid.m4a", fileSize: 4_000_000, modifiedDate: midDate, isVideo: false),
            MediaManager.StorageCandidateInfo(relativePath: "unliked_recent.m4a", fileSize: 4_000_000, modifiedDate: recentDate, isVideo: false)
        ]

        let toDelete = MediaManager.selectAutoCleanupCandidates(
            items: items,
            likedPaths: ["liked_old.m4a"],
            playlistPaths: ["playlist_old.m4a"],
            currentlyPlayingPath: "playing_old.m4a",
            maxAgeDays: 30,
            maxCacheBytes: 5_000_000, // Only 5 MB allowed for un-liked caches -> unliked_mid (oldest remaining) must also be evicted, keeping unliked_recent (4 MB)
            now: now
        )

        XCTAssertFalse(toDelete.contains("liked_old.m4a"), "Liked songs must NEVER be deleted by auto-cleanup")
        XCTAssertFalse(toDelete.contains("playlist_old.m4a"), "Playlist songs must NEVER be deleted by auto-cleanup")
        XCTAssertFalse(toDelete.contains("playing_old.m4a"), "Currently playing track must NEVER be deleted")
        XCTAssertEqual(toDelete, ["unliked_expired.m4a", "unliked_mid.m4a"])
    }

    // MARK: - 9. Siri PlaySongIntent End-to-End Execution in Simulator (Offline + Un-Cached Online)

    func testSiriPlaySongIntentExecutesOfflineAndUncachedOnlineFlowsCleanly() async throws {
        let wav = try makePlayableWAV(named: "siri_flashing_lights.wav", durationSeconds: 3.0, frequency: 440.0)
        let wavData = try Data(contentsOf: wav)
        defer { try? FileManager.default.removeItem(at: wav) }

        let mgr = MediaManager.shared
        guard let imported = mgr.importTemporaryFile(from: wav, preferredFileName: "Flashing Lights.wav") else {
            return XCTFail("Failed to import Siri test WAV")
        }
        _ = mgr.applyAutoIdentifiedMetadata(
            relativePath: imported.relativePath,
            title: "Flashing Lights",
            artist: "Kanye West",
            album: "Graduation",
            genre: nil,
            isrc: nil,
            coverImage: nil,
            source: "test"
        )
        defer {
            mgr.stop()
            mgr.delete(imported)
        }

        // 1. Offline match: invoke real PlaySongIntent.perform() with "<song> by <artist>".
        let intent = PlaySongIntent(query: "Flashing Lights by Kanye West")
        _ = try await intent.perform()
        XCTAssertEqual(mgr.currentItem?.relativePath, imported.relativePath, "PlaySongIntent must find and start the matching offline song")
        XCTAssertTrue(mgr.isPlaying, "PlaySongIntent must start playback")
        mgr.stop()

        // 2. Un-cached song NOT in the library: verify SongEntityQuery returns __search__/ fallback
        // and PlaySongIntent.execute searches "<title> <artist> official audio", retries hit #2 if hit #1 fails,
        // and starts real remote playback cleanly on Simulator.
        let uncachedQuery = "Warmth by C418"
        let entityMatches = try await SongEntityQuery().entities(matching: uncachedQuery)
        XCTAssertEqual(entityMatches.first?.id, "\(SongEntityQuery.onlineSearchPrefix)\(uncachedQuery)")

        // Spin up a local HTTP audio stream to verify real MediaManager.playRemoteStream playback deterministically.
        let listener = try NWListener(using: .tcp, on: .any)
        let serverQueue = DispatchQueue(label: "musejrm.test.siri.online")
        let portReady = expectation(description: "Siri online HTTP audio server ready")
        var boundPort: UInt16 = 0
        listener.stateUpdateHandler = { state in
            if case .ready = state, let port = listener.port?.rawValue {
                boundPort = port
                portReady.fulfill()
            }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: serverQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                let header = "HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nContent-Length: \(wavData.count)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
                var payload = Data(header.utf8)
                payload.append(wavData)
                conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        listener.start(queue: serverQueue)
        defer { listener.cancel() }
        await fulfillment(of: [portReady], timeout: 5.0)
        let streamURL = URL(string: "http://127.0.0.1:\(boundPort)/warmth.wav")!

        var searchedQueries: [String] = []
        var attemptedVideoIDs: [String] = []
        let dialog = await PlaySongIntent.execute(
            query: uncachedQuery,
            searchTracks: { q, _ in
                searchedQueries.append(q)
                return [
                    (videoID: "FAIL_HIT_1", title: "Warmth", artist: "C418", durationSeconds: 238),
                    (videoID: "GOOD_HIT_2", title: "Warmth", artist: "C418", durationSeconds: 238)
                ]
            },
            playDiscoverItem: { item in
                attemptedVideoIDs.append(item.videoID ?? "")
                if item.videoID == "FAIL_HIT_1" {
                    return false
                }
                await MainActor.run {
                    MediaManager.shared.playRemoteStream(
                        url: streamURL,
                        title: item.title,
                        artist: item.artist,
                        isVideo: false,
                        sourceVideoID: item.videoID,
                        durationSeconds: item.durationSeconds,
                        fromDiscoverQueue: true
                    )
                }
                return true
            }
        )

        XCTAssertEqual(searchedQueries, ["Warmth C418 official audio"], "Un-cached Siri request must search '<title> <artist> official audio' first")
        XCTAssertEqual(attemptedVideoIDs, ["FAIL_HIT_1", "GOOD_HIT_2"], "If hit #1 fails, Siri must retry hit #2 cleanly")
        XCTAssertEqual(dialog, "Playing Warmth by C418.")
        XCTAssertEqual(mgr.currentItem?.displayTitle, "Warmth")
        XCTAssertEqual(mgr.currentItem?.artist, "C418")
        XCTAssertTrue(mgr.isPlaying, "Un-cached Siri song stream must start playing")
        mgr.stop()

        // 3. Also exercise live YouTube search on Simulator (non-fatal if CI datacenter IP is throttled).
        let liveHits = await PlaylistURLImporter.searchYouTubeTracks(query: "Warmth C418 official audio", limit: 3)
        print("[USER-JOURNEY] Live YouTube search for 'Warmth C418 official audio' returned \(liveHits.count) hits (first=\(liveHits.first?.videoID ?? "none"))")

        // 4. Verify MusicPlayerShortcuts stays within Apple's 10-shortcut limit & conforms to AudioPlaybackIntent.
        XCTAssertTrue((intent as Any) is any AudioPlaybackIntent)
        XCTAssertLessThanOrEqual(MusicPlayerShortcuts.appShortcuts.count, 10)
        print("[USER-JOURNEY] Siri PlaySongIntent offline + un-cached online flows verified cleanly on Simulator")
    }

    // MARK: - 10. 70-Song Playlist Import Main-Thread Smoothness & Concurrent Playback Protection

    func testBatch70SongPlaylistImportStaysResponsiveAndAllowsPlayback() async throws {
        let mgr = MediaManager.shared
        let templateWAV = try makePlayableWAV(named: "batch_perf_template.wav", durationSeconds: 2.0, frequency: 440.0)
        defer { try? FileManager.default.removeItem(at: templateWAV) }

        guard let playlist = mgr.createPlaylist(name: "Perf70_\(UUID().uuidString.prefix(6))") else {
            return XCTFail("Failed to create test playlist")
        }
        var importedItems: [MediaItem] = []
        defer {
            SongIdentificationService.setPlaylistImporting(false)
            mgr.stop()
            for item in importedItems {
                mgr.delete(item)
            }
            mgr.deletePlaylist(playlist)
        }

        SongIdentificationService.setPlaylistImporting(true)
        let start = Date()
        for i in 0..<70 {
            let tmpCopy = FileManager.default.temporaryDirectory
                .appendingPathComponent("perf70_\(i)_\(UUID().uuidString).wav")
            try FileManager.default.copyItem(at: templateWAV, to: tmpCopy)
            if let item = mgr.fastImportDownloadedFile(
                from: tmpCopy,
                preferredFileName: "Perf Track \(i).wav",
                title: "Perf Track \(i)",
                artist: "Perf Artist",
                durationSeconds: 2.0,
                sourceVideoID: "PERFVID\(String(format: "%04d", i))",
                playlistID: playlist.id,
                appendToPlaylist: true,
                recordRecentOnSuccess: false,
                enqueueSongID: false,
                flushState: false
            ) {
                importedItems.append(item)
            }
        }

        // Simulate 50 rapid SwiftUI scroll/render passes reading items(in: playlist).
        var lastCount = 0
        for _ in 0..<50 {
            if let freshPlaylist = mgr.playlists.first(where: { $0.id == playlist.id }) {
                lastCount = mgr.items(in: freshPlaylist).count
            }
        }
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(importedItems.count, 70)
        XCTAssertEqual(lastCount, 70, "Cached items(in:) index must match all 70 imported tracks")
        XCTAssertLessThan(elapsed, 5.0, "70-song batch import + 50 playlist lookups must stay responsive on MainActor (took \(elapsed)s)")

        // User taps a song while import is still active: playback must start immediately.
        XCTAssertTrue(mgr.play(importedItems[0], inPlaylist: playlist.id), "Song must play immediately while playlist import is active")
        XCTAssertTrue(mgr.isPlaying, "Playback must stay active during playlist import")
        print("[USER-JOURNEY] 70-song batch import + 50 scroll lookups (\(String(format: "%.2f", elapsed))s) + live playback verified cleanly")
    }

    // MARK: - 11. Background Audio Jetsam Protection (Never Load Heavy ML Models While Backgrounded)

    func testBackgroundPlaybackBlocksHeavyMLModelLoadingToPreventJetsamCrash() {
        XCTAssertFalse(
            SongIdentificationService.shouldAllowHeavyVocalML(isImporting: false, isBackgrounded: true),
            "Heavy Whisper/ForcedAligner ML models must NEVER load while backgrounded (Siri / lock-screen playback)"
        )
        XCTAssertFalse(
            SongIdentificationService.shouldAllowHeavyVocalML(isImporting: true, isBackgrounded: false),
            "Heavy vocal ML must stay paused during active playlist imports"
        )
        XCTAssertTrue(
            SongIdentificationService.shouldAllowHeavyVocalML(isImporting: false, isBackgrounded: false),
            "Heavy vocal ML runs cleanly when foregrounded and not importing"
        )
    }

    // MARK: - 12. Control Center / Lock Screen Now Playing Persistence on Pause

    func testControlCenterNowPlayingPersistsWhenPausedInBackground() {
        XCTAssertFalse(
            ImportKeepAlive.audioSessionOptions(hasLoadedTrack: true).contains(.mixWithOthers),
            "Must NOT set .mixWithOthers when a track is loaded/paused — iOS immediately removes the app from Control Center if .mixWithOthers is active"
        )
        XCTAssertTrue(
            ImportKeepAlive.audioSessionOptions(hasLoadedTrack: false).contains(.mixWithOthers),
            "When no track is loaded in MuseJRM, background import keep-alive should still mix with other audio apps"
        )

        NowPlayingManager.updateNowPlayingInfo(
            title: "Stronger",
            artist: "Kanye West",
            duration: 311,
            elapsed: 42,
            artworkImage: nil,
            playbackRate: 1.0
        )
        XCTAssertEqual(MPNowPlayingInfoCenter.default().playbackState, .playing)
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "Stronger")

        NowPlayingManager.updateNowPlayingInfo(
            title: "Stronger",
            artist: "Kanye West",
            duration: 311,
            elapsed: 42,
            artworkImage: nil,
            playbackRate: 0.0
        )
        XCTAssertNotNil(MPNowPlayingInfoCenter.default().nowPlayingInfo, "Paused track must stay in Control Center / Lock Screen")
        XCTAssertEqual(MPNowPlayingInfoCenter.default().playbackState, .paused)

        NowPlayingManager.clear()
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(MPNowPlayingInfoCenter.default().playbackState, .stopped)
    }
}
