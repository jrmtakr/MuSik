import Foundation

/// Puts a backup back into the library without ever leaving it half done.
///
/// Everything is first unpacked and checked in a separate folder. Only when all of it is there are the files moved into
/// place, and what was there before is kept aside until that has finished. If the app is closed in the middle of the
/// move, `recoverIfInterrupted` puts the old library back at the next launch.
struct LibraryRestore {
    enum RestoreError: LocalizedError, Equatable {
        case incompleteBackup
        case unreadableRecords(String)

        var errorDescription: String? {
            switch self {
            case .incompleteBackup:
                return "This backup is missing some songs or playlists, so replacing your library with it would lose them. Nothing was changed. Use Merge instead."
            case .unreadableRecords(let name):
                return "\"\(name)\" in this backup can't be read. Nothing was changed."
            }
        }
    }

    struct Prepared {
        fileprivate let folder: URL
        fileprivate let replacing: Bool
        fileprivate let hasRecords: Bool
        /// Files waiting in the work folder, by archive path.
        fileprivate let staged: [String]
        /// Files already in the library that are identical to the backup's.
        fileprivate let unchanged: Set<String>
        /// When merging: the backup's playlists, likes and so on, to be combined with the current ones.
        let recordsToMerge: [String: Data]
        /// When merging: files that were damaged in the backup and left out.
        let damaged: [String]

        var fileCount: Int { staged.count + unchanged.count + recordsToMerge.count }

        /// Whether a record file is replaced by the one from the backup.
        func installs(_ recordFile: String) -> Bool { staged.contains("metadata/\(recordFile)") }
    }

    private struct Plan: Codable {
        let staged: [String]
    }

    /// Records the app can combine with what's there now. Other files are only added when they're missing.
    static let mergeableRecords: Set<String> = [
        "playlists.json", "library_state.json", "group_playlists.json", "playlist_snapshots.json",
        "listening_wrapped.json"
    ]
    static let recordFiles = [
        "playlists.json", "library_state.json", "group_playlists.json", "playlist_snapshots.json",
        "shazam_fingerprints.json", "whole_song_ai_state.json", "listening_wrapped.json"
    ]
    static let recordFolders = ["Covers", "LyricsCache"]
    /// Folders in Documents that aren't part of the library.
    static let ignoredFolders: Set<String> = ["Inbox", "huggingface"]
    static let manifestPath = "metadata/manifest.json"

    let documents: URL
    let appSupport: URL

    private var workFolder: URL { appSupport.appendingPathComponent("RestoreInProgress", isDirectory: true) }

    // MARK: - Unpacking and checking

    /// Unpacks the backup next to the library. Nothing in the library changes here.
    /// - Parameter isReadable: whether the app can load one of the record files.
    func prepare(
        archiveURL: URL,
        replacing: Bool,
        isReadable: (String, Data) -> Bool,
        log: (String) -> Void = { _ in },
        progress: (Int, Int, Double, String) -> Void
    ) throws -> Prepared {
        let fm = FileManager.default
        let contents = try BackupArchive.readContents(of: archiveURL)
        let archive = try FileHandle(forReadingFrom: archiveURL)
        defer { try? archive.close() }

        try? fm.removeItem(at: workFolder)
        try fm.createDirectory(at: workFolder, withIntermediateDirectories: true)
        var finished = false
        defer { if !finished { try? fm.removeItem(at: workFolder) } }

        var entries: [(path: String, entry: BackupArchive.Entry)] = []
        var seen = Set<String>()
        var hasRecords = false
        for entry in contents.entries where entry.path != Self.manifestPath {
            guard let path = Self.libraryPath(forArchivePath: entry.path), seen.insert(path).inserted else { continue }
            if path.hasPrefix("metadata/") { hasRecords = true }
            entries.append((path, entry))
        }
        guard !entries.isEmpty else { throw BackupArchive.ArchiveError.notABackup }

        if replacing {
            var isIncomplete = contents.isMissingFiles
            if let manifestEntry = contents.entries.first(where: { $0.path == Self.manifestPath }) {
                let url = workFolder.appendingPathComponent("manifest.json")
                try BackupArchive.extract(manifestEntry, from: archive, to: url)
                struct Counts: Decodable { let mediaCount: Int }
                if let counts = try? JSONDecoder().decode(Counts.self, from: Data(contentsOf: url)),
                   counts.mediaCount > entries.filter({ $0.path.hasPrefix("media/") }).count {
                    isIncomplete = true
                }
            }
            guard !isIncomplete else { throw RestoreError.incompleteBackup }
        }

        // What's already here doesn't need unpacking.
        let total = max(1, entries.reduce(Int64(0)) { $0 + Int64($1.entry.uncompressedSize) })
        var done: Int64 = 0
        var unchanged = Set<String>()
        var needed: [(path: String, entry: BackupArchive.Entry)] = []
        for (index, item) in entries.enumerated() {
            try Task.checkCancellation()
            let current = destination(of: item.path)
            let name = current.lastPathComponent
            let size = Int64(item.entry.uncompressedSize)
            let isMerged = !replacing && item.path.hasPrefix("metadata/") && Self.mergeableRecords.contains(name)
            if !isMerged, fm.fileExists(atPath: current.path) {
                if replacing {
                    let currentSize = (try? fm.attributesOfItem(atPath: current.path)[.size] as? NSNumber)?.int64Value
                    if currentSize == size {
                        progress(index, entries.count, Double(done) / Double(total), "Checking \(name)...")
                        if (try? BackupArchive.checksum(of: current)) == item.entry.crc32 {
                            unchanged.insert(item.path)
                            done += size
                            continue
                        }
                        try Task.checkCancellation()
                    }
                } else {
                    done += size
                    continue
                }
            }
            needed.append(item)
        }

        try BackupArchive.requireFreeSpace(needed.reduce(Int64(0)) { $0 + Int64($1.entry.uncompressedSize) }, at: appSupport)

        var staged: [String] = []
        var records: [String: Data] = [:]
        var damaged: [String] = []
        for (index, item) in needed.enumerated() {
            try Task.checkCancellation()
            let name = (item.path as NSString).lastPathComponent
            let label = "Restoring \(name)..."
            progress(unchanged.count + index, entries.count, Double(done) / Double(total), label)
            let target = stagedURL(item.path)
            do {
                try BackupArchive.extract(item.entry, from: archive, to: target) { bytes in
                    progress(unchanged.count + index, entries.count, Double(done + bytes) / Double(total), label)
                }
                if item.path.hasPrefix("metadata/"), Self.recordFiles.contains(String(item.path.dropFirst("metadata/".count))) {
                    let data = try Data(contentsOf: target)
                    guard isReadable(name, data) else { throw RestoreError.unreadableRecords(name) }
                    if !replacing, Self.mergeableRecords.contains(name) {
                        records[name] = data
                        try? fm.removeItem(at: target)
                    } else {
                        staged.append(item.path)
                    }
                } else {
                    staged.append(item.path)
                }
            } catch let error as BackupArchive.ArchiveError where !replacing {
                damaged.append(name)
                log("MJRM restore skipped \(name): \(error.localizedDescription)")
            } catch let error as RestoreError where !replacing {
                damaged.append(name)
                log("MJRM restore skipped \(name): \(error.localizedDescription)")
                try? fm.removeItem(at: target)
            }
            done += Int64(item.entry.uncompressedSize)
        }
        finished = true
        return Prepared(
            folder: workFolder, replacing: replacing, hasRecords: hasRecords, staged: staged,
            unchanged: unchanged, recordsToMerge: records, damaged: damaged
        )
    }

    func discard(_ prepared: Prepared) {
        try? FileManager.default.removeItem(at: prepared.folder)
    }

    // MARK: - Moving into place

    /// Moves the unpacked files into the library. If anything goes wrong, the library is put back the way it was.
    func install(_ prepared: Prepared) throws {
        let fm = FileManager.default
        try JSONEncoder().encode(Plan(staged: prepared.staged)).write(to: planURL, options: .atomic)
        do {
            if prepared.replacing {
                let keep = prepared.unchanged.union(prepared.staged)
                var existing = Self.files(in: documents)
                    .filter { !Self.ignoredFolders.contains(Self.firstComponent($0)) }
                    .map { "media/\($0)" }
                if prepared.hasRecords {
                    for name in Self.recordFiles {
                        let url = appSupport.appendingPathComponent(name)
                        if fm.fileExists(atPath: url.path) {
                            existing.append("metadata/\(name)")
                        }
                    }
                    if let topLevel = try? fm.contentsOfDirectory(atPath: appSupport.path) {
                        for name in topLevel where name.hasSuffix(".spare.json") {
                            let metaPath = "metadata/\(name)"
                            if !existing.contains(metaPath) {
                                existing.append(metaPath)
                            }
                        }
                    }
                    for folder in Self.recordFolders {
                        existing += Self.files(in: appSupport.appendingPathComponent(folder)).map { "metadata/\(folder)/\($0)" }
                    }
                }
                for path in existing where !keep.contains(path) {
                    try move(destination(of: path), to: asideURL(path))
                }
            }
            for path in prepared.staged {
                let target = destination(of: path)
                if fm.fileExists(atPath: target.path) {
                    // Merging never replaces a file that turned up since the backup was unpacked.
                    guard prepared.replacing else { continue }
                    try move(target, to: asideURL(path))
                }
                try move(stagedURL(path), to: target)
            }
        } catch {
            // If even that fails, everything stays where it is and the next launch tries again.
            if rollBack(staged: prepared.staged) { try? fm.removeItem(at: workFolder) }
            throw error
        }
        // From here on the restore counts as done, even if the app is closed before the old files are deleted.
        try? fm.removeItem(at: planURL)
        try? fm.removeItem(at: workFolder)
        if prepared.replacing { removeEmptyFolders(in: documents) }
    }

    /// Call before the library is loaded. Undoes a restore that was cut off while files were being moved, and clears
    /// away one that was cut off earlier.
    @discardableResult
    func recoverIfInterrupted() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: workFolder.path) else { return false }
        var didRollBack = false
        if let data = try? Data(contentsOf: planURL), let plan = try? JSONDecoder().decode(Plan.self, from: data) {
            guard rollBack(staged: plan.staged) else { return false }
            didRollBack = true
        } else if fm.fileExists(atPath: planURL.path) {
            // The phone may still be locked. The old files stay where they are until the next launch.
            return false
        }
        try? fm.removeItem(at: workFolder)
        return didRollBack
    }

    @discardableResult
    private func rollBack(staged: [String]) -> Bool {
        let fm = FileManager.default
        var isComplete = true
        for path in staged {
            let target = destination(of: path)
            if !fm.fileExists(atPath: stagedURL(path).path), fm.fileExists(atPath: target.path),
               (try? move(target, to: stagedURL(path))) == nil {
                isComplete = false
            }
        }
        for path in Self.files(in: workFolder.appendingPathComponent("old"), includingHidden: true) {
            let target = destination(of: path)
            if !fm.fileExists(atPath: target.path), (try? move(asideURL(path), to: target)) == nil {
                isComplete = false
            }
        }
        return isComplete
    }

    // MARK: - Paths

    private var planURL: URL { workFolder.appendingPathComponent("plan.json") }
    private func stagedURL(_ path: String) -> URL { workFolder.appendingPathComponent("new").appendingPathComponent(path) }
    private func asideURL(_ path: String) -> URL { workFolder.appendingPathComponent("old").appendingPathComponent(path) }

    /// Where a file of the backup belongs: "media/..." in Documents, "metadata/..." in the app's own folder. Nil for
    /// anything that isn't part of a library.
    static func libraryPath(forArchivePath archivePath: String) -> String? {
        let parts = archivePath.split(separator: "/").map(String.init)
        guard let last = parts.last, !parts.contains(".."), !parts.contains("."), !last.hasPrefix("._"),
              last != ".DS_Store" else { return nil }
        if parts[0] == "metadata", parts.count > 1 {
            let isRecord = parts.count == 2 && recordFiles.contains(parts[1])
            let isInRecordFolder = parts.count > 2 && recordFolders.contains(parts[1])
            return isRecord || isInRecordFolder ? parts.joined(separator: "/") : nil
        }
        if parts[0] == "media", parts.count > 1 { return parts.joined(separator: "/") }
        // A plain ZIP of songs goes straight into the library.
        return "media/" + parts.joined(separator: "/")
    }

    private func destination(of path: String) -> URL {
        if path.hasPrefix("media/") { return documents.appendingPathComponent(String(path.dropFirst("media/".count))) }
        return appSupport.appendingPathComponent(String(path.dropFirst("metadata/".count)))
    }

    private func move(_ source: URL, to target: URL) throws {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: source, to: target)
    }

    private static func firstComponent(_ path: String) -> String {
        path.split(separator: "/", maxSplits: 1).first.map(String.init) ?? path
    }

    /// Every regular file below a folder, as paths relative to it.
    static func files(in folder: URL, includingHidden: Bool = false) -> [String] {
        guard let enumerator = FileManager.default.enumerator(atPath: folder.path) else { return [] }
        var found: [String] = []
        while let path = enumerator.nextObject() as? String {
            let type = enumerator.fileAttributes?[.type] as? FileAttributeType
            if !includingHidden, (path as NSString).lastPathComponent.hasPrefix(".") {
                if type == .typeDirectory { enumerator.skipDescendants() }
                continue
            }
            if type == .typeRegular { found.append(path) }
        }
        return found
    }

    private func removeEmptyFolders(in folder: URL) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: folder.path) else { return }
        var folders: [String] = []
        while let path = enumerator.nextObject() as? String {
            guard enumerator.fileAttributes?[.type] as? FileAttributeType == .typeDirectory else { continue }
            if Self.ignoredFolders.contains(Self.firstComponent(path)) || path.hasPrefix(".") {
                enumerator.skipDescendants()
            } else {
                folders.append(path)
            }
        }
        for path in folders.sorted(by: { $0.count > $1.count }) {
            let url = folder.appendingPathComponent(path)
            if (try? fm.contentsOfDirectory(atPath: url.path))?.isEmpty == true { try? fm.removeItem(at: url) }
        }
    }
}
