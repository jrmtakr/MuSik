import Foundation

/// The group's songs on this phone, kept apart from the person's own library. They stay when the one who added a song
/// deletes theirs, and go when the song leaves the playlist.
struct SongStore: Sendable {
    enum Failure: Error { case empty }

    let root: URL
    private var inbox: URL { root.appendingPathComponent("Inbox", isDirectory: true) }

    init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Inbox"), withIntermediateDirectories: true)
    }

    func url(_ song: GroupSong) -> URL {
        root.appendingPathComponent(song.fileExtension.isEmpty ? song.id.uuidString : "\(song.id.uuidString).\(song.fileExtension)")
    }

    /// Copies a file in and gets it ready to share.
    func add(_ file: URL, title: String, by member: String, now: Date = Date()) throws -> GroupSong {
        let id = UUID()
        let type = file.pathExtension.lowercased()
        let copy = root.appendingPathComponent(type.isEmpty ? id.uuidString : "\(id.uuidString).\(type)")
        try FileManager.default.copyItem(at: file, to: copy)
        let handle = try FileHandle(forReadingFrom: copy)
        defer { try? handle.close() }
        var checks: [UInt64] = []
        var size = 0
        while let data = try handle.read(upToCount: GroupSong.pieceSize), !data.isEmpty {
            checks.append(GroupSong.check(data))
            size += data.count
        }
        guard size > 0 else {
            try? FileManager.default.removeItem(at: copy)
            throw Failure.empty
        }
        return GroupSong(id: id, title: title, fileExtension: type, size: size, checks: checks, addedAt: now, addedBy: member)
    }

    func read(_ song: GroupSong, _ index: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url(song))
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(index * GroupSong.pieceSize))
        return try handle.read(upToCount: song.pieceLength(index)) ?? Data()
    }

    /// False when the piece isn't the one that was sent.
    func write(_ data: Data, _ song: GroupSong, _ index: Int) throws -> Bool {
        guard song.checks.indices.contains(index), data.count == song.pieceLength(index),
              GroupSong.check(data) == song.checks[index] else { return false }
        let file = url(song)
        if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(index * GroupSong.pieceSize))
        try handle.write(contentsOf: data)
        return true
    }

    func remove(_ song: GroupSong) { try? FileManager.default.removeItem(at: url(song)) }

    // MARK: - Files that came inside a text

    /// The song's list entry may arrive after the text, so the file waits here until it does.
    func receive(_ file: URL, named name: String) throws {
        let place = inbox.appendingPathComponent(UUID().uuidString + "." + (name as NSString).pathExtension)
        try FileManager.default.copyItem(at: file, to: place)
    }

    /// The waiting files that are exactly one of these songs. Messages may rename a file, so its content decides.
    func claim(_ songs: [GroupSong]) -> [GroupSong] {
        let files = (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? []
        var found: [GroupSong] = []
        for file in files {
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)??.intValue
            guard let song = songs.first(where: { $0.size == size && matches(file, $0) }) else { continue }
            remove(song)
            if (try? FileManager.default.moveItem(at: file, to: url(song))) != nil { found.append(song) }
        }
        return found
    }

    private func matches(_ file: URL, _ song: GroupSong) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        return song.checks.allSatisfy { check in
            (try? handle.read(upToCount: GroupSong.pieceSize)).flatMap { $0 }.map(GroupSong.check) == check
        }
    }
}
