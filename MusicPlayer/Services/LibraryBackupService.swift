import Foundation
import Observation
import UIKit

struct LibraryBackupSummary: Sendable {
    var mediaCount: Int
    var audioCount: Int
    var videoCount: Int
    var playlistCount: Int
    var otherFileCount: Int
    var totalBytes: Int64

    var formattedTotalSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}

struct LibraryBackupManifest: Codable, Sendable {
    let formatVersion: Int
    let appName: String
    let createdAt: Date
    let mediaCount: Int
    let playlistCount: Int
    let totalBytes: Int64
}

enum BackupRestoreMode: String, CaseIterable, Identifiable {
    case merge = "Merge (Keep Existing)"
    case replace = "Replace Library"

    var id: String { rawValue }
}

@MainActor
@Observable
final class LibraryBackupService {
    static let shared = LibraryBackupService()

    var isWorking = false
    var isBackingUp = false
    var isRestoring = false
    var progress: Double = 0
    var statusText: String = ""
    var completedFiles = 0
    var totalFiles = 0
    var processedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var lastError: String?
    /// Files that were left out of the last backup or restore, for the person to know about.
    var lastWarning: String?
    /// Whether `lastError` and `lastWarning` are about a restore instead of a backup.
    private(set) var lastRunWasRestore = false
    var latestBackupURL: URL?

    var lastBackupDate: Date? {
        get {
            let ts = UserDefaults.standard.double(forKey: Self.lastBackupDateKey)
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.timeIntervalSince1970, forKey: Self.lastBackupDateKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.lastBackupDateKey)
            }
        }
    }

    var lastBackupDetails: String? {
        get { UserDefaults.standard.string(forKey: Self.lastBackupDetailsKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.lastBackupDetailsKey) }
    }

    @ObservationIgnored private var cancelActiveBlock: (() -> Void)?
    private var isInstalling = false

    private static let lastBackupDateKey = "musicplayer.backup.lastDate"
    private static let lastBackupDetailsKey = "musicplayer.backup.lastDetails"

    private init() {
        Self.removeOldBackupFiles(olderThan: 24 * 3600)
    }

    // MARK: - Current Library Stats

    func currentSummary() -> LibraryBackupSummary {
        let mm = MediaManager.shared
        let total = mm.items.reduce(Int64(0)) { $0 + $1.fileSize }
            + mm.otherFiles.reduce(Int64(0)) { $0 + $1.fileSize }
        let videos = mm.items.filter(\.isVideo).count
        let audios = mm.items.count - videos
        return LibraryBackupSummary(
            mediaCount: mm.items.count,
            audioCount: audios,
            videoCount: videos,
            playlistCount: mm.playlists.count,
            otherFileCount: mm.otherFiles.count,
            totalBytes: total
        )
    }

    /// Asks the running backup or restore to stop. It ends by itself a moment later, with the library unchanged.
    func cancelActiveOperation() {
        guard let cancel = cancelActiveBlock else { return }
        cancelActiveBlock = nil
        cancel()
        statusText = "Cancelling..."
    }

    var canCancel: Bool { isWorking && !isInstalling }

    private func begin(restoring: Bool, status: String) {
        isWorking = true
        UIApplication.shared.isIdleTimerDisabled = true
        BackgroundWorkCoordinator.shared.refreshBackgroundState()
        isBackingUp = !restoring
        isRestoring = restoring
        lastRunWasRestore = restoring
        progress = 0
        completedFiles = 0
        totalFiles = 0
        processedBytes = 0
        totalBytes = 0
        lastError = nil
        lastWarning = nil
        statusText = status
    }

    private func end(status: String) {
        isWorking = false
        UIApplication.shared.isIdleTimerDisabled = false
        BackgroundWorkCoordinator.shared.refreshBackgroundState()
        isBackingUp = false
        isRestoring = false
        isInstalling = false
        cancelActiveBlock = nil
        statusText = status
    }

    private static func leftOutWarning(_ names: [String], _ reason: String) -> String? {
        guard !names.isEmpty else { return nil }
        let shown = names.prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        let more = names.count > 3 ? " and \(names.count - 3) more" : ""
        return "\(names.count) \(names.count == 1 ? "file" : "files") \(reason): \(shown)\(more)."
    }

    // MARK: - Backup

    /// Creates a `.zip` backup with every song, video, folder, playlist, like, cover, synced lyric and Shazam
    /// fingerprint, in a temporary file to share or save to Files, a USB drive or a cloud drive.
    @discardableResult
    func createFullBackup() async -> URL? {
        guard !isWorking else { return nil }
        begin(restoring: false, status: "Scanning songs, videos & metadata...")
        latestBackupURL = nil

        // The backup is made from the files on disk, so the latest changes have to be there.
        MediaManager.shared.flushStateBeforeTermination()
        PlaylistTimeMachineService.shared.flushDiskSave()
        ListeningWrappedService.shared.flushDiskSave()

        let playlistCount = MediaManager.shared.playlists.count
        let throttle = ProgressThrottle()
        let task = Task.detached(priority: .userInitiated) { () throws -> (url: URL, fileCount: Int, leftOut: [String]) in
            try Self.buildArchive(playlistCount: playlistCount) { [weak self] done, total, bytesDone, bytesAll, name in
                guard throttle.isDue() else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.isBackingUp, self.cancelActiveBlock != nil else { return }
                    self.completedFiles = done
                    self.totalFiles = total
                    self.processedBytes = bytesDone
                    self.totalBytes = bytesAll
                    self.statusText = "Backing up \(name)..."
                    self.progress = bytesAll > 0 ? min(1, max(0, Double(bytesDone) / Double(bytesAll))) : 0
                }
            }
        }
        cancelActiveBlock = { task.cancel() }

        do {
            let made = try await task.value
            latestBackupURL = made.url
            lastBackupDate = .now
            let size = (try? made.url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                .map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? ""
            completedFiles = made.fileCount
            lastBackupDetails = "\(made.fileCount) files • \(size)"
            lastWarning = Self.leftOutWarning(made.leftOut, "couldn't be read and aren't in this backup")
            progress = 1
            end(status: "Backup ready (\(lastBackupDetails ?? ""))")
            AppHaptics.success()
            return made.url
        } catch is CancellationError {
            end(status: "Cancelled")
        } catch {
            lastError = "The backup wasn't made. \(error.localizedDescription)"
            end(status: "Backup failed")
        }
        return nil
    }

    // MARK: - Restore

    /// Merge adds what's missing, playlists and likes included. Replace makes the library match the backup, and only
    /// starts changing anything once the whole backup has been unpacked and checked.
    func restoreBackup(from archiveURL: URL, mode: BackupRestoreMode) async -> Bool {
        guard !isWorking else { return false }
        begin(restoring: true, status: "Reading backup archive...")
        let didAccess = archiveURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { archiveURL.stopAccessingSecurityScopedResource() }
        }

        let restore = LibraryRestore.appLibrary
        let throttle = ProgressThrottle()
        let task = Task.detached(priority: .userInitiated) {
            try restore.prepare(
                archiveURL: archiveURL,
                replacing: mode == .replace,
                isReadable: Self.canLoadRecord,
                log: { DebugLogBuffer.shared.append($0) },
                progress: { [weak self] done, total, fraction, label in
                    guard throttle.isDue() else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.isRestoring, self.cancelActiveBlock != nil else { return }
                        self.completedFiles = done
                        self.totalFiles = total
                        self.statusText = label
                        self.progress = min(1, max(0, fraction))
                    }
                }
            )
        }
        cancelActiveBlock = { task.cancel() }

        do {
            let prepared = try await task.value
            guard !task.isCancelled else {
                restore.discard(prepared)
                throw CancellationError()
            }
            // The rest is quick, and stopping halfway would leave a mix of both libraries.
            isInstalling = true
            statusText = "Putting everything in place..."
            await Task.yield()
            try install(prepared, with: restore, replacing: mode == .replace)
            lastWarning = Self.leftOutWarning(prepared.damaged, "in this backup are damaged and were left out")
            progress = 1
            end(status: "Restored \(prepared.fileCount) files")
            MediaManager.shared.statusMessage = "Restored \(prepared.fileCount) backup files"
            AppHaptics.success()
            return true
        } catch is CancellationError {
            end(status: "Cancelled")
        } catch {
            lastError = "Nothing was restored. \(error.localizedDescription)"
            end(status: "Restore failed")
        }
        return false
    }

    private func install(_ prepared: LibraryRestore.Prepared, with restore: LibraryRestore, replacing: Bool) throws {
        let groups = GroupPlaylistService.shared
        let timeMachine = PlaylistTimeMachineService.shared
        let wrapped = ListeningWrappedService.shared
        if replacing {
            MediaManager.shared.stop()
            MediaManager.shared.activePlaylistID = nil
        }
        timeMachine.flushDiskSave()
        let wrappedURL = restore.appSupport.appendingPathComponent("listening_wrapped.json")
        if replacing || FileManager.default.fileExists(atPath: wrappedURL.path) {
            wrapped.flushDiskSave()
        }
        try MediaManager.shared.installRestoredLibrary(replacing: replacing, records: prepared.recordsToMerge) {
            try restore.install(prepared)
        }
        if replacing {
            groups.reloadFromDisk()
            timeMachine.reloadFromDisk()
            wrapped.reloadFromDisk()
        } else {
            if let data = prepared.recordsToMerge["group_playlists.json"] { groups.addMissing(fromBackup: data) }
            if let data = prepared.recordsToMerge["playlist_snapshots.json"] { timeMachine.addMissing(fromBackup: data) }
            if let data = prepared.recordsToMerge["listening_wrapped.json"] { _ = wrapped.merge(fromBackupData: data) }
        }
        if prepared.installs("shazam_fingerprints.json") { ShazamFingerprintEngine.shared.reloadFromDisk() }
        if prepared.installs("whole_song_ai_state.json") { WholeSongAIService.shared.reloadFromDisk() }
    }

    /// Whether the app can load one of the backup's record files, so a restore never puts an unusable one in place.
    private nonisolated static func canLoadRecord(name: String, data: Data) -> Bool {
        switch name {
        case "playlists.json", "library_state.json": return MediaManager.canLoadRecord(name: name, data: data)
        case "group_playlists.json": return (try? JSONDecoder().decode([GroupPlaylist].self, from: data)) != nil
        case "playlist_snapshots.json": return PlaylistTimeMachineService.decodeSnapshots(data) != nil
        case "listening_wrapped.json": return (try? JSONDecoder().decode(WrappedPersistedDatabase.self, from: data)) != nil
        default: return (try? JSONSerialization.jsonObject(with: data)) != nil
        }
    }

    // MARK: - Building the archive

    private nonisolated static var backupFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("MuseJRMBackups", isDirectory: true)
    }

    /// A finished backup is as big as the whole library, so it isn't kept around once it's had time to be saved.
    private nonisolated static func removeOldBackupFiles(olderThan age: TimeInterval) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: backupFolder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(date) >= age { try? fm.removeItem(at: file) }
        }
    }

    private nonisolated static func buildArchive(
        playlistCount: Int,
        progress: (Int, Int, Int64, Int64, String) -> Void
    ) throws -> (url: URL, fileCount: Int, leftOut: [String]) {
        let fm = FileManager.default
        removeOldBackupFiles(olderThan: 0)
        try fm.createDirectory(at: backupFolder, withIntermediateDirectories: true)

        // Playlists, likes, covers and lyrics go in first.
        let library = LibraryRestore.appLibrary
        var sources: [BackupArchive.Source] = []
        func add(_ url: URL, as path: String) {
            let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
            sources.append(.init(diskURL: url, archivePath: path, byteSize: size))
        }
        for name in LibraryRestore.recordFiles {
            let url = library.appSupport.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) { add(url, as: "metadata/\(name)") }
        }
        for folder in LibraryRestore.recordFolders {
            let url = library.appSupport.appendingPathComponent(folder, isDirectory: true)
            for path in LibraryRestore.files(in: url) {
                add(url.appendingPathComponent(path), as: "metadata/\(folder)/\(path)")
            }
        }
        for path in LibraryRestore.files(in: library.documents) {
            let top = path.split(separator: "/", maxSplits: 1).first.map(String.init) ?? path
            if LibraryRestore.ignoredFolders.contains(top) { continue }
            add(library.documents.appendingPathComponent(path), as: "media/\(path)")
        }

        let total = sources.reduce(Int64(0)) { $0 + $1.byteSize }
        try BackupArchive.requireFreeSpace(total, at: backupFolder)

        let unfinished = backupFolder.appendingPathComponent("unfinished-\(UUID().uuidString)")
        let manifestURL = backupFolder.appendingPathComponent("manifest-\(UUID().uuidString).json")
        defer {
            try? fm.removeItem(at: unfinished)
            try? fm.removeItem(at: manifestURL)
        }
        let leftOut = try BackupArchive.write(sources, to: unfinished, last: { leftOut in
            let manifest = LibraryBackupManifest(
                formatVersion: 2,
                appName: "MuseJRM",
                createdAt: .now,
                mediaCount: sources.filter { $0.archivePath.hasPrefix("media/") }.count
                    - leftOut.filter { $0.hasPrefix("media/") }.count,
                playlistCount: playlistCount,
                totalBytes: total
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(manifest)
            try data.write(to: manifestURL)
            return .init(diskURL: manifestURL, archivePath: LibraryRestore.manifestPath, byteSize: Int64(data.count))
        }) { index, bytesDone, name in
            progress(index, sources.count, bytesDone, total, name)
        }

        // Read it back before calling it ready.
        let contents = try BackupArchive.readContents(of: unfinished)
        let fileCount = sources.count - leftOut.count
        guard !contents.isMissingFiles, contents.entries.count == fileCount + 1 else {
            throw BackupArchive.ArchiveError.notABackup
        }

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd_HHmmss"
        let finished = backupFolder.appendingPathComponent("MuseJRM-Backup-\(df.string(from: .now)).zip")
        try fm.moveItem(at: unfinished, to: finished)
        return (finished, fileCount, leftOut)
    }
}

extension LibraryRestore {
    static let appLibrary = LibraryRestore(
        documents: MediaItem.documentsDirectory,
        appSupport: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    )

    /// Runs once, before anything that belongs to the library is read.
    static let recoverAtLaunch: Bool = {
        let didUndo = appLibrary.recoverIfInterrupted()
        if didUndo { DebugLogBuffer.shared.append("MJRM a restore was cut off, the previous library was put back") }
        return didUndo
    }()
}

/// Lets a progress update through at most ten times a second.
private final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast

    func isDue() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(last) >= 0.1 else { return false }
        last = now
        return true
    }
}
