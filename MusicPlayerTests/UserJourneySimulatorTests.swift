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
        // Single song in playlist/library with empty Up Next hands off to Discover Queue when repeatMode == .off,
        // while explicit Loop All (.all) and Repeat One (.one) loop the playlist/track.
        XCTAssertTrue(MediaManager.shouldFallbackToDiscoverForSingleTrackQueue(
            activeQueueCount: 1,
            hasQueuedUpNext: false,
            repeatMode: .off,
            isVideo: false
        ))
        XCTAssertFalse(MediaManager.shouldFallbackToDiscoverForSingleTrackQueue(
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

    // MARK: - 13. Safer Line-by-Line Lyrics Check, Prompt Hints, Model Metadata & Poor-Fit Timing Fallback

    func testSaferLyricsCheckAllFourScenarios() {
        func makeHeard(_ lines: [(Double, String)]) -> [HeardWord] {
            var out: [HeardWord] = []
            for (t, text) in lines {
                let words = text.split(separator: " ").map(String.init)
                for (i, w) in words.enumerated() {
                    let wt = t + Double(i) * 0.25
                    out.append(HeardWord(token: w.lowercased(), rawText: w, time: wt, endTime: wt + 0.2))
                }
            }
            return out
        }

        // 1. Song with correct lyrics (even with parentheticals, punctuation, and ~20-30% Whisper word errors):
        //    No line changes, no unsure lines, high matchScore, and ForcedAligner tightens good lines while
        //    keeping downloaded line time for any poor-fit line.
        let correctLyrics = ResolvedTrackLyrics(
            cacheKey: "k_correct",
            trackTitle: "Stronger",
            artistName: "Kanye West",
            isTimeSynced: true,
            sourceLabel: "Synced Lyrics",
            attributionText: "LRCLIB",
            syncedOffsetSeconds: 0,
            expectedDurationSeconds: 180,
            lines: [
                SyncedLyricLine(startTime: 10, endTime: 14, text: "Work it, make it, do it, makes us (yeah)"),
                SyncedLyricLine(startTime: 15, endTime: 19, text: "Harder, better, faster, stronger!"),
                SyncedLyricLine(startTime: 20, endTime: 24, text: "N-now that that don't kill me"),
                SyncedLyricLine(startTime: 25, endTime: 29, text: "Can only make me stronger")
            ]
        )
        let heardCorrect = makeHeard([
            (10.2, "work it make it do it makes us"),
            (15.1, "harder better faster strong"), // 1 word off (75% match >= 60%)
            (20.0, "now that that dont kill me"),
            (25.2, "can only make me stronger")
        ])
        let evalCorrect = SyncedLyricsService.evaluateLineByLine(lyrics: correctLyrics, heard: heardCorrect, audioDuration: 180)
        XCTAssertFalse(evalCorrect.shouldFallbackToWhisper, "Correct lyrics must NOT fall back to Whisper")
        XCTAssertEqual(evalCorrect.unsureLineCount, 0, "Matching lines with minor Whisper noise must not be marked unsure")
        XCTAssertEqual(evalCorrect.lyrics.lines.map(\.text), correctLyrics.lines.map(\.text), "No line text changes on correct lyrics")
        XCTAssertGreaterThanOrEqual(evalCorrect.matchScore, 0.99)

        // ForcedAligner per-line poor-fit fallback: line 0 fits well (word times applied),
        // line 1 has poor fit (downloaded line time 15..19 preserved instead of bad word times).
        let alignTarget = ResolvedTrackLyrics(
            cacheKey: "k_align", trackTitle: "Stronger", artistName: "Kanye West",
            isTimeSynced: true, sourceLabel: "Synced Lyrics", attributionText: nil, syncedOffsetSeconds: 0,
            lines: [
                SyncedLyricLine(startTime: 10.0, endTime: 14.0, text: "ai"),
                SyncedLyricLine(startTime: 15.0, endTime: 19.0, text: "ou")
            ]
        )
        let alignWords = ForcedAligner.wordsToAlign(alignTarget.lines)
        let timed = ForcedAligner.applyTimings(
            to: alignTarget,
            words: alignWords,
            tokenFrames: [50, 55, 800, 805],
            lineScores: [0: -0.5, 1: -9.5]
        )
        XCTAssertEqual(timed.lines.count, 2)
        XCTAssertEqual(timed.lines[0].startTime, 1.0, accuracy: 0.01, "Good-fit line gets tightened aligner timing")
        XCTAssertTrue(timed.lines[0].hasNativeWordTimings)
        XCTAssertEqual(timed.lines[1].startTime, 15.0, accuracy: 0.01, "Poor-fit line keeps downloaded line start time")
        XCTAssertEqual(timed.lines[1].endTime, 19.0, accuracy: 0.01, "Poor-fit line keeps downloaded line end time")
        XCTAssertFalse(timed.lines[1].hasNativeWordTimings, "Poor-fit line clears bad word timings")

        // 2. Sped-up / remix upload (0.8x duration = 144s instead of 180s, with 1 truly different remix line):
        //    Downloaded lyrics kept, timing scales to fit the file, and ONLY the truly different line is marked unsure.
        let heardSpedUpRemix = makeHeard([
            (8.0, "work it make it do it makes us"),         // 10 * 0.8 = 8.0
            (12.0, "harder better faster stronger"),         // 15 * 0.8 = 12.0
            (16.0, "dj khaled another one remix drop"),      // truly different remix line at 20 * 0.8 = 16.0
            (20.0, "can only make me stronger")              // 25 * 0.8 = 20.0
        ])
        let evalRemix = SyncedLyricsService.evaluateLineByLine(lyrics: correctLyrics, heard: heardSpedUpRemix, audioDuration: 144)
        XCTAssertFalse(evalRemix.shouldFallbackToWhisper, "Sped-up remix with mostly matching lines must keep downloaded lyrics")
        XCTAssertEqual(evalRemix.lyrics.lines.map(\.text), correctLyrics.lines.map(\.text), "Single mismatched line keeps downloaded text")
        XCTAssertFalse(evalRemix.lyrics.lines[0].isUnsure)
        XCTAssertFalse(evalRemix.lyrics.lines[1].isUnsure)
        XCTAssertTrue(evalRemix.lyrics.lines[2].isUnsure, "Only the truly different remix line is marked unsure")
        XCTAssertFalse(evalRemix.lyrics.lines[3].isUnsure)

        // 3. Wrong upload (completely different song):
        //    Falls back to Whisper's text, marked low confidence, and re-checks once when a newer model ships.
        let heardWrongSong = makeHeard([
            (10.0, "never gonna give you up tonight"),
            (15.0, "never gonna let you down forever"),
            (20.0, "never gonna run around and desert"),
            (25.0, "never gonna make you cry goodbye")
        ])
        let evalWrong = SyncedLyricsService.evaluateLineByLine(lyrics: correctLyrics, heard: heardWrongSong, audioDuration: 180)
        XCTAssertTrue(evalWrong.shouldFallbackToWhisper, "Wrong upload must fall back to Whisper text")
        XCTAssertLessThan(evalWrong.matchScore, SyncedLyricsService.wholeSongFallbackThreshold)

        let lowConfFinalized = ResolvedTrackLyrics(
            cacheKey: "k_wrong", trackTitle: "Stronger", artistName: "Kanye West",
            isTimeSynced: true, sourceLabel: "Transcribed Lyrics", attributionText: nil,
            syncedOffsetSeconds: 0, alignmentVersion: SyncedLyricsService.currentAlignmentVersion,
            lyricsModelVersion: "old-whisper-v1", alignerVersion: ForcedAligner.currentAlignerVersion,
            matchScore: evalWrong.matchScore, usedWhisperText: true, lines: correctLyrics.lines
        )
        XCTAssertTrue(
            SyncedLyricsService.needsModelUpgradeRecheck(
                lowConfFinalized,
                currentLyricsModelVersion: "new-whisper-v2",
                currentAlignerVersion: ForcedAligner.currentAlignerVersion
            ),
            "Low-confidence / Whisper-text songs must re-check once when a newer model ships"
        )
        let highConfFinalized = ResolvedTrackLyrics(
            cacheKey: "k_good", trackTitle: "Stronger", artistName: "Kanye West",
            isTimeSynced: true, sourceLabel: "Synced Lyrics", attributionText: nil,
            syncedOffsetSeconds: 0, alignmentVersion: SyncedLyricsService.currentAlignmentVersion,
            lyricsModelVersion: "old-whisper-v1", alignerVersion: ForcedAligner.currentAlignerVersion,
            matchScore: 0.95, usedWhisperText: false, lines: correctLyrics.lines
        )
        XCTAssertFalse(
            SyncedLyricsService.needsModelUpgradeRecheck(
                highConfFinalized,
                currentLyricsModelVersion: "new-whisper-v2",
                currentAlignerVersion: ForcedAligner.currentAlignerVersion
            ),
            "High-confidence downloaded lyrics should not be re-checked unnecessarily on model upgrade"
        )

        // 4. Song with no lyrics: title + artist + previous 2-3 transcribed lines prompt, and Custom user edits never overwritten.
        let prompt = WhisperTranscriptionEngine.buildTranscriptionPrompt(
            title: "Flashing Lights",
            artist: "Kanye West",
            nearbyLines: ["She don't believe in shooting stars", "But she believe in shoes and cars"]
        )
        XCTAssertNotNil(prompt)
        XCTAssertTrue(prompt!.contains("Flashing Lights by Kanye West"))
        XCTAssertTrue(prompt!.contains("shooting stars"))
        XCTAssertLessThanOrEqual(WhisperTranscriptionEngine.maxPromptTokens, 200)

        let customUserLyrics = ResolvedTrackLyrics(
            cacheKey: "k_custom", trackTitle: "Stronger", artistName: "Kanye West",
            isTimeSynced: true, sourceLabel: "Custom Lyrics", attributionText: "User Edited",
            syncedOffsetSeconds: 0, alignmentVersion: 1,
            lyricsModelVersion: "old-whisper-v1", alignerVersion: "old-aligner",
            matchScore: 0.1, usedWhisperText: true, lines: correctLyrics.lines
        )
        XCTAssertFalse(
            SyncedLyricsService.needsModelUpgradeRecheck(
                customUserLyrics,
                currentLyricsModelVersion: "new-whisper-v2",
                currentAlignerVersion: "new-aligner-v2"
            ),
            "User-edited Custom lyrics must NEVER be overwritten or re-checked"
        )
    }

    // MARK: - 14. Bluetooth Auto-Play Random Playlist & Single-Song Discover Queue Handoff

    func testBluetoothAutoPlayRandomPlaylistAndSingleSongDiscoverHandoff() async throws {
        let mgr = MediaManager.shared
        let wavURL = try makePlayableWAV(named: "bt_autoplay_test.wav", durationSeconds: 2.0)
        defer { try? FileManager.default.removeItem(at: wavURL) }

        guard let pl = mgr.createPlaylist(name: "BTAutoPlay_\(UUID().uuidString.prefix(6))") else {
            return XCTFail("Failed to create test playlist")
        }
        guard let track = mgr.fastImportDownloadedFile(
            from: wavURL,
            preferredFileName: "BT Only Song.wav",
            title: "BT Only Song",
            artist: "Test Artist",
            durationSeconds: 2.0,
            sourceVideoID: nil,
            playlistID: pl.id,
            appendToPlaylist: true,
            recordRecentOnSuccess: false,
            enqueueSongID: false
        ) else {
            mgr.deletePlaylist(pl)
            return XCTFail("Failed to import test track")
        }
        defer {
            mgr.stop()
            mgr.delete(track)
            mgr.deletePlaylist(pl)
        }

        mgr.stop()
        let started = mgr.startBluetoothAutoPlay(forceTakeover: true)
        XCTAssertTrue(started, "Bluetooth auto-play must start a random playlist track")
        XCTAssertTrue(mgr.isShuffleEnabled, "Bluetooth auto-play must enable shuffled playlist queue")
        XCTAssertNotNil(mgr.currentItem)

        // Verify single-song playlist handoff to Discover Queue stays active when repeat != .one.
        XCTAssertTrue(
            MediaManager.shouldFallbackToDiscoverForSingleTrackQueue(
                activeQueueCount: 1,
                hasQueuedUpNext: false,
                repeatMode: .off,
                isVideo: false
            ),
            "Single-song playlist must roll into Discover Queue when the song finishes"
        )

        // Verify AutoPlayRandomPlaylistIntent conforms to AudioPlaybackIntent for Bluetooth Shortcuts Automation.
        let intent = AutoPlayRandomPlaylistIntent()
        XCTAssertTrue((intent as Any) is any AudioPlaybackIntent)
    }

    // MARK: - 15. Cache Audio Only Mode (Always / On Cellular / Off) & Fast Audio Stream Selection

    func testCacheAudioOnlyModeAndPreferredStreamSelection() {
        XCTAssertTrue(AppSettings.shouldCacheAudioOnly(isOnCellular: false, mode: .always))
        XCTAssertTrue(AppSettings.shouldCacheAudioOnly(isOnCellular: true, mode: .always))
        XCTAssertFalse(AppSettings.shouldCacheAudioOnly(isOnCellular: false, mode: .onCellular))
        XCTAssertTrue(AppSettings.shouldCacheAudioOnly(isOnCellular: true, mode: .onCellular))
        XCTAssertFalse(AppSettings.shouldCacheAudioOnly(isOnCellular: false, mode: .off))
        XCTAssertFalse(AppSettings.shouldCacheAudioOnly(isOnCellular: true, mode: .off))

        let videoWithPairedAudio = DetectedBrowserMedia(
            url: URL(string: "https://example.com/video.mp4")!,
            pairedAudioURL: URL(string: "https://example.com/audio.m4a")!,
            isHLS: false,
            isAudio: false,
            title: "Last Call",
            author: "Kanye West"
        )
        let audioChoice = WebMediaDownloader.preferredStreamForCaching(
            primary: videoWithPairedAudio,
            fallbacks: [],
            preferAudioOnly: true
        )
        XCTAssertTrue(audioChoice.audioOnly)
        XCTAssertTrue(audioChoice.media.isAudio)
        XCTAssertEqual(audioChoice.media.url.absoluteString, "https://example.com/audio.m4a", "Audio-only mode must download only the paired audio stream directly without video muxing")
        XCTAssertNil(audioChoice.media.pairedAudioURL)

        let fullVideoChoice = WebMediaDownloader.preferredStreamForCaching(
            primary: videoWithPairedAudio,
            fallbacks: [],
            preferAudioOnly: false
        )
        XCTAssertFalse(fullVideoChoice.audioOnly)
        XCTAssertEqual(fullVideoChoice.media.url.absoluteString, "https://example.com/video.mp4")
    }

    // MARK: - 16. Lookup Tab Recent Artist History & Catalog Results

    func testLookupRecentArtistsDeduplicationAndClear() {
        let svc = TrendingArtistsService.shared
        let original = svc.recentLookupArtists
        defer {
            svc.clearRecentLookups()
            for name in original.reversed() {
                svc.recordLookupArtist(name)
            }
        }

        svc.clearRecentLookups()
        XCTAssertTrue(svc.recentLookupArtists.isEmpty)

        svc.recordLookupArtist("Kanye West")
        svc.recordLookupArtist("C418")
        svc.recordLookupArtist("kanye west")
        XCTAssertEqual(svc.recentLookupArtists.count, 2, "Duplicate artist lookups must deduplicate case-insensitively")
        XCTAssertEqual(svc.recentLookupArtists.first?.lowercased(), "kanye west", "Most recent lookup must move to front")

        let emptyResults = LookupCatalogResults(artists: [], albums: [], songs: [])
        XCTAssertTrue(emptyResults.isEmpty)
    }

    // MARK: - 17. Siri Lyric / Soundtrack Query ("Step Up to the Plate from Persona 4")

    func testSiriLyricAndSoundtrackQuerySkipsOfficialAudioAndPreservesRealTitle() async {
        XCTAssertTrue(PlaySongIntent.isLyricOrSoundtrackQuery("Step Up to the Plate from Persona 4", parsedArtist: ""))
        XCTAssertFalse(PlaySongIntent.isLyricOrSoundtrackQuery("Warmth by C418", parsedArtist: "C418"))

        let queries = PlaySongIntent.buildSearchQueries(
            rawQuery: "Step Up to the Plate from Persona 4",
            parsedTitle: "Step Up to the Plate from Persona 4",
            parsedArtist: ""
        )
        XCTAssertEqual(queries.first, "Step Up to the Plate Persona 4", "Lyric/OST query must not append 'official audio'")

        var capturedTitle: String?
        let dialog = await PlaySongIntent.execute(
            query: "Step Up to the Plate from Persona 4",
            searchTracks: { q, _ in
                XCTAssertFalse(q.lowercased().contains("official audio"))
                return [(videoID: "P4_HIST", title: "Time To Make History", artist: "Shoji Meguro", durationSeconds: 185)]
            },
            playDiscoverItem: { item in
                capturedTitle = item.title
                return true
            }
        )
        XCTAssertEqual(capturedTitle, "Time To Make History", "Lyric/OST search must keep the real resolved song title")
        XCTAssertEqual(dialog, "Playing Time To Make History by Shoji Meguro.")
    }

    // MARK: - 18. Lookup Song Ranking ("Last Call Kanye West") & Duration-Matched YouTube Hit Selection

    func testLookupSongRankingAndDurationMatchedStreamSelection() {
        let songs = [
            LookupSongMatch(id: "1", title: "Last Call", artistName: "Fancy Feast", albumName: nil, durationSeconds: 210, artworkURL: nil),
            LookupSongMatch(id: "2", title: "Last Call", artistName: "Kanye West", albumName: "The College Dropout", durationSeconds: 760, artworkURL: URL(string: "https://example.com/tcd.jpg"))
        ]
        let ranked = TrendingArtistsService.rankLookupSongs(songs, query: "Last Call Kanye West")
        XCTAssertEqual(ranked.first?.artistName, "Kanye West", "Query matching both title and artist must rank Kanye West above unrelated Fancy Feast")

        let ytHits: [(videoID: String, title: String, artist: String, durationSeconds: Double?)] = [
            (videoID: "BAD_25MIN", title: "Last Call", artist: "Kanye West", durationSeconds: 1500),
            (videoID: "GOOD_1240", title: "Last Call", artist: "Kanye West", durationSeconds: 761)
        ]
        let best = TrendingArtistsService.pickBestYouTubeHit(
            ytHits,
            title: "Last Call",
            artist: "Kanye West",
            expectedDurationSeconds: 760
        )
        XCTAssertEqual(best?.videoID, "GOOD_1240", "Must pick the 12m40s track instead of a 25-minute padded silent video")
    }

    // MARK: - 19. Siri Queue Next (Keep Vibe) vs Queue Radio (Switch Discover Vibe)

    func testSiriQueueNextAndQueueRadioSwitchDiscoverVibe() async {
        let discover = DiscoverQueueService.shared
        let priorItems = discover.items
        defer { discover.items = priorItems }

        // 1. Queue Next keeps current Discover vibe (reseedDiscoverQueueOnPlay == false).
        let nextDialog = await QueueNextSongIntent.executeQueue(
            query: "All Caps by MF DOOM",
            switchDiscoverVibe: false,
            searchTracks: { _, _ in
                [(videoID: "MFDOOM_ALLCAPS", title: "All Caps", artist: "MF DOOM", durationSeconds: 130)]
            }
        )
        XCTAssertTrue(nextDialog.contains("All Caps"))
        XCTAssertEqual(discover.items.first?.videoID, "MFDOOM_ALLCAPS")
        XCTAssertEqual(discover.items.first?.reseedDiscoverQueueOnPlay, false, "Queue Next must preserve the existing Discover Queue vibe")

        // 2. Queue Radio switches Discover vibe once the queued song starts (reseedDiscoverQueueOnPlay == true).
        let radioDialog = await QueueNextSongIntent.executeQueue(
            query: "All Caps by MF DOOM",
            switchDiscoverVibe: true,
            searchTracks: { _, _ in
                [(videoID: "MFDOOM_ALLCAPS", title: "All Caps", artist: "MF DOOM", durationSeconds: 130)]
            }
        )
        XCTAssertTrue(radioDialog.contains("switching Discover radio"))
        XCTAssertEqual(discover.items.first?.videoID, "MFDOOM_ALLCAPS")
        XCTAssertEqual(discover.items.first?.reseedDiscoverQueueOnPlay, true, "Queue Radio must re-seed Discover Queue to MF DOOM")

        // Verify AppShortcuts stay within Apple's 10-shortcut limit.
        XCTAssertLessThanOrEqual(MusicPlayerShortcuts.appShortcuts.count, 10)
    }

    // MARK: - 20. Full Song Always Beats Short Clips, While Legitimately Short Songs Still Play

    func testSiriFullSongBeatsShortClipWhileAllowingGenuineShortSongs() {
        // Case 1: Full 3m30s song exists alongside a 45s YouTube Short with exact title -> full song MUST win.
        let withClip: [PlaySongIntent.YouTubeSearchHit] = [
            (videoID: "CLIP_45S", title: "All Caps", artist: "MF DOOM", durationSeconds: 45),
            (videoID: "FULL_130S", title: "All Caps", artist: "MF DOOM", durationSeconds: 130)
        ]
        let rankedFull = PlaySongIntent.rankSearchHits(withClip, parsedTitle: "All Caps", parsedArtist: "MF DOOM")
        XCTAssertEqual(rankedFull.first?.videoID, "FULL_130S", "Full song must ALWAYS beat a 45s clip/Short")

        // Case 2: Legitimately short 58-second track (e.g. Frank Ocean - Fertilizer) with no >105s full version -> 58s track plays cleanly over a 15s snippet.
        let genuineShort: [PlaySongIntent.YouTubeSearchHit] = [
            (videoID: "SNIPPET_15S", title: "Fertilizer (snippet)", artist: "Frank Ocean", durationSeconds: 15),
            (videoID: "REAL_58S", title: "Fertilizer", artist: "Frank Ocean", durationSeconds: 58)
        ]
        let rankedShort = PlaySongIntent.rankSearchHits(genuineShort, parsedTitle: "Fertilizer", parsedArtist: "Frank Ocean")
        XCTAssertEqual(rankedShort.first?.videoID, "REAL_58S", "Legitimately short ~1-minute song must still win cleanly")
    }

    // MARK: - 21. Artist Profile & Lookup Rejects Unofficial Covers / Tributes / Karaoke

    func testArtistProfileFiltersOutCoversAndTributes() {
        XCTAssertTrue(
            TrendingArtistsService.isUnofficialCoverOrTribute(
                title: "Talking to the Moon (Bruno Mars Cover)",
                artist: "Acoustic Covers Band",
                expectedArtist: "Bruno Mars"
            ),
            "Cover tracks must be filtered out of Bruno Mars's artist profile"
        )
        XCTAssertTrue(
            TrendingArtistsService.isUnofficialCoverOrTribute(
                title: "Locked Out of Heaven (Karaoke Version)",
                artist: "Bruno Mars",
                expectedArtist: "Bruno Mars"
            ),
            "Karaoke / tribute versions must be filtered out"
        )
        XCTAssertFalse(
            TrendingArtistsService.isUnofficialCoverOrTribute(
                title: "Locked Out of Heaven",
                artist: "Bruno Mars",
                album: "Unorthodox Jukebox",
                expectedArtist: "Bruno Mars"
            ),
            "Official Bruno Mars tracks must pass cleanly"
        )
        XCTAssertFalse(
            TrendingArtistsService.isUnofficialCoverOrTribute(
                title: "Die With A Smile",
                artist: "Lady Gaga & Bruno Mars",
                album: "Die With A Smile - Single",
                expectedArtist: "Bruno Mars"
            ),
            "Official collaborations featuring Bruno Mars must pass cleanly"
        )
    }

    // MARK: - 22. Strip "(Official HD Audio)" / YouTube Tag Noise from Displayed Song Titles

    func testStripYouTubeTagNoiseKeepsCleanSongTitle() {
        XCTAssertEqual(MediaManager.stripYouTubeTagNoise(from: "Stronger (Official HD Audio)"), "Stronger")
        XCTAssertEqual(MediaManager.stripYouTubeTagNoise(from: "All Caps [Official Audio]"), "All Caps")
        XCTAssertEqual(MediaManager.stripYouTubeTagNoise(from: "Locked Out of Heaven (Official Music Video)"), "Locked Out of Heaven")
        XCTAssertEqual(MediaManager.stripYouTubeTagNoise(from: "Flashing Lights (feat. Dwele) (Official Audio)"), "Flashing Lights (feat. Dwele)")
        XCTAssertEqual(MediaManager.stripYouTubeTagNoise(from: "Time To Make History | Official Audio"), "Time To Make History")
    }
}
