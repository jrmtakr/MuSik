import Foundation

// A friend who has a song passes it on, and this phone plays it while it's still arriving. The receiving phone asks for
// every piece itself, so nothing is sent that nobody wants, a skip stops it at once, and the part the player needs right
// now always comes first.

/// A song on its way from a friend's phone. Stored in a temporary file that is removed as soon as the song ends,
/// so even a large track never spikes app RAM in the background.
final class JamIncomingSong: @unchecked Sendable {
    static let piece = 1000
    static let maxBytes = 80_000_000

    let id: UUID
    let size: Int
    let fileExtension: String
    private let lock = NSLock()
    private let tempURL: URL?
    private var fileHandle: FileHandle?
    private var fallbackBytes: Data?
    private var has: [Bool]
    private var missing: Int
    private var waiting: [(offset: Int, limit: Int, done: (Data?) -> Void)] = []
    /// Where the player is reading. Pieces are fetched from here on, then from the start.
    private var readAt = 0
    private var isClosed = false

    init(id: UUID, size: Int, fileExtension: String) {
        let sanitizedExt = String(fileExtension.filter { $0.isASCII && ($0.isLetter || $0.isNumber) })
        let safeExt = sanitizedExt.isEmpty ? "m4a" : sanitizedExt
        let validSize = (size > 0 && size <= Self.maxBytes) ? size : 0

        self.id = id
        self.size = validSize
        self.fileExtension = safeExt

        if validSize > 0 {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("jamsong_\(id.uuidString)_\(UUID().uuidString.prefix(8)).\(safeExt)")
            if FileManager.default.createFile(atPath: url.path, contents: nil),
               let handle = try? FileHandle(forUpdating: url) {
                try? handle.truncate(atOffset: UInt64(validSize))
                self.tempURL = url
                self.fileHandle = handle
                self.fallbackBytes = nil
            } else {
                self.tempURL = nil
                self.fileHandle = nil
                self.fallbackBytes = Data(count: validSize)
            }
            self.has = Array(repeating: false, count: (validSize + Self.piece - 1) / Self.piece)
            self.missing = self.has.count
        } else {
            self.tempURL = nil
            self.fileHandle = nil
            self.fallbackBytes = nil
            self.has = []
            self.missing = 0
            self.isClosed = true
        }
    }

    deinit {
        try? fileHandle?.close()
        if let tempURL { try? FileManager.default.removeItem(at: tempURL) }
    }

    /// The address the player uses. LocalMediaCacheProxy answers it.
    var url: URL {
        var components = URLComponents()
        components.scheme = "jamsong"
        components.host = id.uuidString
        components.path = "/song.\(fileExtension)"
        if let built = components.url {
            return built
        }
        return URL(fileURLWithPath: "/song.\(fileExtension)")
    }
    var isComplete: Bool { lock.withLock { missing == 0 } }

    /// Hands over the bytes from `offset` as soon as the first of them are here. Nil when the song is gone.
    func read(at offset: Int, limit: Int, done: @escaping (Data?) -> Void) {
        lock.lock()
        guard !isClosed, offset < size else {
            lock.unlock()
            return done(nil)
        }
        readAt = offset
        if let data = available(at: offset, limit: limit) {
            lock.unlock()
            return done(data)
        }
        waiting.append((offset, limit, done))
        lock.unlock()
    }

    func close() {
        lock.lock()
        isClosed = true
        let left = waiting
        waiting = []
        let handle = fileHandle
        fileHandle = nil
        fallbackBytes = nil
        lock.unlock()
        try? handle?.close()
        if let tempURL { try? FileManager.default.removeItem(at: tempURL) }
        left.forEach { $0.done(nil) }
    }

    fileprivate func add(_ data: Data, index: Int) {
        lock.lock()
        let start = index * Self.piece
        guard !isClosed, has.indices.contains(index), !has[index], data.count == min(Self.piece, size - start) else {
            return lock.unlock()
        }
        if let handle = fileHandle {
            do {
                try handle.seek(toOffset: UInt64(start))
                try handle.write(contentsOf: data)
            } catch {
                lock.unlock()
                return
            }
        } else if fallbackBytes != nil {
            fallbackBytes!.replaceSubrange(start..<start + data.count, with: data)
        } else {
            lock.unlock()
            return
        }
        has[index] = true
        missing -= 1
        var ready: [((Data?) -> Void, Data)] = []
        waiting.removeAll { reader in
            guard let data = available(at: reader.offset, limit: reader.limit) else { return false }
            ready.append((reader.done, data))
            return true
        }
        lock.unlock()
        ready.forEach { $0.0($0.1) }
    }

    /// The next pieces to ask for that aren't on their way already.
    fileprivate func wanted(_ count: Int, except asked: (Int) -> Bool) -> [Int] {
        lock.withLock {
            guard !isClosed, missing > 0, count > 0 else { return [] }
            var list: [Int] = []
            var picked = Set<Int>()

            // Round-robin across distinct active waiting reader offsets so non-faststart MP4/M4A `moov` tail probes
            // progress alongside sequential offset-0 reads without starving either reader.
            if !waiting.isEmpty {
                var cursors: [Int] = []
                var seenPieces = Set<Int>()
                for reader in waiting {
                    let startPiece = max(0, min(has.count - 1, reader.offset / Self.piece))
                    if seenPieces.insert(startPiece).inserted {
                        cursors.append(startPiece)
                    }
                }
                var advanced = true
                while list.count < count && advanced {
                    advanced = false
                    for i in cursors.indices where list.count < count {
                        var idx = cursors[i]
                        while idx < has.count && (has[idx] || asked(idx) || picked.contains(idx)) {
                            idx += 1
                        }
                        if idx < has.count {
                            list.append(idx)
                            picked.insert(idx)
                            cursors[i] = idx + 1
                            advanced = true
                        } else {
                            cursors[i] = has.count
                        }
                    }
                }
            }

            if list.count < count {
                let targetOffset = waiting.map(\.offset).min() ?? readAt
                let first = max(0, min(has.count - 1, targetOffset / Self.piece))
                for index in Array(first..<has.count) + Array(0..<first) where list.count < count {
                    if !has[index], !asked(index), !picked.contains(index) {
                        list.append(index)
                        picked.insert(index)
                    }
                }
            }
            return list
        }
    }

    private func available(at offset: Int, limit: Int) -> Data? {
        var index = offset / Self.piece
        guard has.indices.contains(index), has[index] else { return nil }
        while index + 1 < has.count, has[index + 1], (index + 1) * Self.piece < offset + limit { index += 1 }
        let end = min(size, (index + 1) * Self.piece, offset + limit)
        let length = end - offset
        guard length > 0 else { return nil }
        if let handle = fileHandle {
            guard (try? handle.seek(toOffset: UInt64(offset))) != nil,
                  let chunk = try? handle.read(upToCount: length) else { return nil }
            return chunk
        }
        return fallbackBytes?.subdata(in: offset..<end)
    }
}

/// Both sides of passing songs on. Runs on the Jam engine's queue and leaves the sending to it.
final class JamSongShare {
    struct Saved {
        let url: URL
        let size: Int
        let fileExtension: String
    }

    private enum Kind {
        static let who: UInt8 = 0
        static let have: UInt8 = 1
        static let want: UInt8 = 2
        static let piece: UInt8 = 3
    }

    private struct Receiving {
        let song: JamIncomingSong
        let from: JamPeerID
        let most: Double
        var window: Double
        var asked: [Int: TimeInterval] = [:]
        var trip = 0.15
        var lastPiece: TimeInterval
    }

    var send: (JamPeerID, Data) -> Void = { _, _ in }
    /// How long a packet takes there and back, and whether it goes over Bluetooth. Nil when there's no direct link.
    var link: (JamPeerID) -> (trip: TimeInterval, isBluetooth: Bool)? = { _ in nil }
    /// The saved file for a song of the Jam, if this phone has one and is fit to send it.
    var saved: (UUID) -> Saved? = { _ in nil }

    /// One phone never serves more than this many friends at the same time.
    static let mostFriends = 3
    private var receiving: [UUID: Receiving] = [:]
    private var asking: [UUID: (until: TimeInterval, found: (JamIncomingSong?) -> Void)] = [:]
    private var serving: [JamPeerID: TimeInterval] = [:]
    private var open: (id: UUID, handle: FileHandle)?
    private(set) var bytesSent = 0

    /// Asks friends for a song. `found` gets the first answer, or nil when nobody has it.
    func ask(for id: UUID, friends: [JamPeerID], now: TimeInterval, found: @escaping (JamIncomingSong?) -> Void) {
        if let running = receiving[id] { return found(running.song) }
        guard !friends.isEmpty else { return found(nil) }
        asking[id]?.found(nil)
        asking[id] = (now + 1.2, found)
        friends.forEach { send($0, packet(Kind.who, id).data) }
    }

    func stop(_ id: UUID) {
        asking.removeValue(forKey: id)?.found(nil)
        receiving.removeValue(forKey: id)?.song.close()
    }

    func stopAll() {
        for id in Array(asking.keys) + Array(receiving.keys) { stop(id) }
        open = nil
    }

    /// Call a few times a second.
    func tick(now: TimeInterval) {
        for (id, ask) in asking where now > ask.until { asking.removeValue(forKey: id)?.found(nil) }
        serving = serving.filter { now - $0.value < 4 }
        if serving.isEmpty { open = nil }
        for id in receiving.keys {
            // The friend left or can't send any more.
            if now - receiving[id]!.lastPiece > 8, !receiving[id]!.song.isComplete { stop(id) } else { pull(id, now: now) }
        }
    }

    func received(_ body: Data, from friend: JamPeerID, now: TimeInterval) {
        var r = JamReader(body)
        guard let kind = r.u8(), let raw = r.raw(16) else { return }
        let id = raw.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        switch kind {
        case Kind.who:
            guard let file = saved(id), file.size > 0, serving[friend] != nil || serving.count < Self.mostFriends else { return }
            var w = packet(Kind.have, id)
            w.u32(UInt32(clamping: file.size))
            w.text(file.fileExtension)
            send(friend, w.data)
        case Kind.have:
            guard let size = r.u32(), size > 0, size < 80_000_000, let type = r.text(),
                  !type.isEmpty, type.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }), let how = link(friend),
                  let ask = asking.removeValue(forKey: id) else { return }
            let song = JamIncomingSong(id: id, size: Int(size), fileExtension: type)
            receiving[id] = Receiving(song: song, from: friend, most: how.isBluetooth ? 10 : 96, window: 8,
                                      trip: how.trip, lastPiece: now)
            ask.found(song)
            pull(id, now: now)
        case Kind.want:
            guard let file = saved(id), serving[friend] != nil || serving.count < Self.mostFriends,
                  let count = r.u8() else { return }
            serving[friend] = now
            for _ in 0..<count {
                guard let index = r.u32(), let data = read(file, id: id, index: Int(index)) else { return }
                var w = packet(Kind.piece, id)
                w.u32(index)
                w.raw(data)
                bytesSent += data.count
                send(friend, w.data)
            }
        case Kind.piece:
            guard let index = r.u32().map(Int.init), receiving[id]?.from == friend else { return }
            receiving[id]!.song.add(r.rest(), index: index)
            receiving[id]!.lastPiece = now
            if let at = receiving[id]!.asked.removeValue(forKey: index) {
                receiving[id]!.trip += (now - at - receiving[id]!.trip) / 8
                receiving[id]!.window = min(receiving[id]!.most, receiving[id]!.window + 0.5)
            }
            // Asking in small groups keeps the number of packets down, and with it the work for both phones.
            if Double(receiving[id]!.asked.count) <= receiving[id]!.window * 0.75 { pull(id, now: now) }
        default:
            break
        }
    }

    private func pull(_ id: UUID, now: TimeInterval) {
        guard var r = receiving[id] else { return }
        let patience = max(0.3, r.trip * 3)
        let lost = r.asked.filter { now - $0.value > patience }.map(\.key)
        if !lost.isEmpty {
            lost.forEach { r.asked[$0] = nil }
            r.window = max(4, r.window / 2)
        }
        let room = Int(r.window) - r.asked.count
        let wanted = room > 0 ? r.song.wanted(room, except: { r.asked[$0] != nil }) : []
        wanted.forEach { r.asked[$0] = now }
        receiving[id] = r
        for start in stride(from: 0, to: wanted.count, by: 100) {
            let some = wanted[start..<min(start + 100, wanted.count)]
            var w = packet(Kind.want, id)
            w.u8(UInt8(some.count))
            some.forEach { w.u32(UInt32($0)) }
            send(r.from, w.data)
        }
    }

    private func read(_ file: Saved, id: UUID, index: Int) -> Data? {
        if open?.id != id {
            guard let handle = try? FileHandle(forReadingFrom: file.url) else { return nil }
            open = (id, handle)
        }
        let start = index * JamIncomingSong.piece
        guard index >= 0, start < file.size, let handle = open?.handle,
              (try? handle.seek(toOffset: UInt64(start))) != nil else { return nil }
        return try? handle.read(upToCount: min(JamIncomingSong.piece, file.size - start))
    }

    private func packet(_ kind: UInt8, _ id: UUID) -> JamWriter {
        var w = JamWriter()
        w.u8(kind)
        w.raw(withUnsafeBytes(of: id.uuid) { Data($0) })
        return w
    }
}
