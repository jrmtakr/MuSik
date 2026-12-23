import Foundation
#if canImport(Compression)
import Compression
#endif

/// Reads and writes the `.zip` files used for library backups. Files are streamed in small pieces, so the size of the
/// library doesn't matter for memory, and the ZIP64 format is used where a plain ZIP can't hold the numbers (over
/// 4 GB, or over 65,535 files).
enum BackupArchive {
    enum ArchiveError: LocalizedError, Equatable {
        case notABackup
        case damaged(String)
        case unsupported(String)
        case notEnoughSpace(needed: Int64, available: Int64)

        var errorDescription: String? {
            switch self {
            case .notABackup:
                return "This file isn't a readable backup. It may be incomplete or damaged."
            case .damaged(let name):
                return "\"\(name)\" is damaged in this backup."
            case .unsupported(let name):
                return "\"\(name)\" is stored in a way this app can't read."
            case .notEnoughSpace(let needed, let available):
                let need = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
                let have = ByteCountFormatter.string(fromByteCount: max(0, available), countStyle: .file)
                return "Not enough free space. This needs \(need), and \(have) is free."
            }
        }
    }

    struct Source: Sendable {
        let diskURL: URL
        let archivePath: String
        let byteSize: Int64
    }

    struct Entry: Sendable, Equatable {
        let path: String
        let method: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
    }

    struct Contents: Sendable {
        let entries: [Entry]
        /// Made by an older version that left out everything past 4 GB, playlists and likes included.
        let isMissingFiles: Bool
    }

    private static let chunkSize = 262_144
    private static let limit32 = UInt64(UInt32.max)

    // MARK: - Free space

    static func availableBytes(at url: URL) -> Int64? {
        #if canImport(Darwin)
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let bytes = values?.volumeAvailableCapacityForImportantUsage, bytes > 0 { return bytes }
        #endif
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
    }

    static func requireFreeSpace(_ bytes: Int64, at url: URL) throws {
        // A little is kept free, because a completely full phone breaks other things.
        let needed = bytes + 100_000_000
        if let available = availableBytes(at: url), available < needed {
            throw ArchiveError.notEnoughSpace(needed: needed, available: available)
        }
    }

    // MARK: - Writing

    /// Writes every source and returns the archive paths of files that couldn't be read. Those are left out, and the
    /// rest of the archive is still complete. A failure to write the archive itself is thrown.
    /// - Parameters:
    ///   - zip64Threshold: only lowered by tests, to use ZIP64 without gigabytes of data.
    ///   - last: one more file that goes at the end, once it's known what was left out.
    static func write(
        _ sources: [Source],
        to destinationURL: URL,
        zip64Threshold: UInt64 = UInt64(UInt32.max),
        last: (([String]) throws -> Source?)? = nil,
        progress: (Int, Int64, String) -> Void
    ) throws -> [String] {
        let fm = FileManager.default
        try? fm.removeItem(at: destinationURL)
        guard fm.createFile(atPath: destinationURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let out = try FileHandle(forWritingTo: destinationURL)
        defer { try? out.close() }

        var offset: UInt64 = 0
        var written: [Entry] = []
        var unreadable: [String] = []
        var bytesDone: Int64 = 0

        for index in 0...sources.count {
            try Task.checkCancellation()
            guard let source = index < sources.count ? sources[index] : try last?(unreadable) else { break }
            let name = source.diskURL.lastPathComponent
            progress(index, bytesDone, name)

            guard let input = try? FileHandle(forReadingFrom: source.diskURL) else {
                unreadable.append(source.archivePath)
                continue
            }
            defer { try? input.close() }

            // Room for 64-bit sizes is set aside up front when the file is, or could grow to be, too big for 32 bits.
            let usesZip64 = UInt64(max(0, source.byteSize)) + UInt64(chunkSize) >= zip64Threshold
            try out.write(contentsOf: localHeader(path: source.archivePath, crc: 0, size: 0, zip64: usesZip64))
            let headerSize = UInt64(localHeader(path: source.archivePath, crc: 0, size: 0, zip64: usesZip64).count)

            var crc = CRC32()
            var size: UInt64 = 0
            var readFailed = false
            while true {
                try Task.checkCancellation()
                let chunk: Data
                do {
                    chunk = try autoreleased { try input.read(upToCount: chunkSize) ?? Data() }
                } catch {
                    readFailed = true
                    break
                }
                if chunk.isEmpty { break }
                try out.write(contentsOf: chunk)
                crc.update(chunk)
                size += UInt64(chunk.count)
                bytesDone += Int64(chunk.count)
                progress(index, bytesDone, name)
            }
            if readFailed || (!usesZip64 && size >= limit32) {
                try out.truncate(atOffset: offset)
                try out.seek(toOffset: offset)
                bytesDone -= Int64(size)
                unreadable.append(source.archivePath)
                continue
            }

            // The checksum and size are only known now, so the header is written again with them filled in.
            try out.seek(toOffset: offset)
            try out.write(contentsOf: localHeader(path: source.archivePath, crc: crc.value, size: size, zip64: usesZip64))
            let end = offset + headerSize + size
            try out.seek(toOffset: end)
            written.append(Entry(
                path: source.archivePath, method: 0, crc32: crc.value,
                compressedSize: size, uncompressedSize: size, localHeaderOffset: offset
            ))
            offset = end
        }

        var directory = Data()
        for entry in written {
            directory.append(centralHeader(entry, zip64Threshold: zip64Threshold))
        }
        try out.write(contentsOf: directory)
        try out.write(contentsOf: endRecords(
            count: written.count, directorySize: UInt64(directory.count), directoryOffset: offset,
            zip64Threshold: zip64Threshold
        ))
        try out.synchronize()
        return unreadable
    }

    private static func localHeader(path: String, crc: UInt32, size: UInt64, zip64: Bool) -> Data {
        let name = Data(path.utf8)
        var data = Data()
        data.append32(0x0403_4b50)
        data.append16(zip64 ? 45 : 20)
        data.append16(0x0800) // UTF-8 names
        data.append16(0) // stored, not compressed
        data.append16(0) // time
        data.append16(0x0021) // date: 1 Jan 1980
        data.append32(crc)
        data.append32(zip64 ? .max : UInt32(size))
        data.append32(zip64 ? .max : UInt32(size))
        data.append16(UInt16(name.count))
        data.append16(zip64 ? 20 : 0)
        data.append(name)
        if zip64 {
            data.append16(0x0001)
            data.append16(16)
            data.append64(size)
            data.append64(size)
        }
        return data
    }

    private static func centralHeader(_ entry: Entry, zip64Threshold: UInt64) -> Data {
        let name = Data(entry.path.utf8)
        let bigSize = entry.uncompressedSize >= zip64Threshold
        let bigOffset = entry.localHeaderOffset >= zip64Threshold
        var extra = Data()
        if bigSize || bigOffset {
            extra.append16(0x0001)
            extra.append16((bigSize ? 16 : 0) + (bigOffset ? 8 : 0))
            if bigSize {
                extra.append64(entry.uncompressedSize)
                extra.append64(entry.compressedSize)
            }
            if bigOffset { extra.append64(entry.localHeaderOffset) }
        }
        var data = Data()
        data.append32(0x0201_4b50)
        data.append16(45)
        data.append16(extra.isEmpty ? 20 : 45)
        data.append16(0x0800)
        data.append16(0)
        data.append16(0)
        data.append16(0x0021)
        data.append32(entry.crc32)
        data.append32(bigSize ? .max : UInt32(entry.compressedSize))
        data.append32(bigSize ? .max : UInt32(entry.uncompressedSize))
        data.append16(UInt16(name.count))
        data.append16(UInt16(extra.count))
        data.append16(0) // comment
        data.append16(0) // disk
        data.append16(0) // internal attributes
        data.append32(0) // external attributes
        data.append32(bigOffset ? .max : UInt32(entry.localHeaderOffset))
        data.append(name)
        data.append(extra)
        return data
    }

    private static func endRecords(
        count: Int, directorySize: UInt64, directoryOffset: UInt64, zip64Threshold: UInt64
    ) -> Data {
        let bigCount = count >= Int(UInt16.max)
        let bigSize = directorySize >= zip64Threshold
        let bigOffset = directoryOffset >= zip64Threshold
        var data = Data()
        if bigCount || bigSize || bigOffset {
            data.append32(0x0606_4b50)
            data.append64(44)
            data.append16(45)
            data.append16(45)
            data.append32(0)
            data.append32(0)
            data.append64(UInt64(count))
            data.append64(UInt64(count))
            data.append64(directorySize)
            data.append64(directoryOffset)
            data.append32(0x0706_4b50)
            data.append32(0)
            data.append64(directoryOffset + directorySize)
            data.append32(1)
        }
        data.append32(0x0605_4b50)
        data.append16(0)
        data.append16(0)
        data.append16(bigCount ? .max : UInt16(count))
        data.append16(bigCount ? .max : UInt16(count))
        data.append32(bigSize ? .max : UInt32(directorySize))
        data.append32(bigOffset ? .max : UInt32(directoryOffset))
        data.append16(0)
        return data
    }

    // MARK: - Reading

    static func readContents(of archiveURL: URL) throws -> Contents {
        let handle = try FileHandle(forReadingFrom: archiveURL)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard fileSize >= 22 else { throw ArchiveError.notABackup }

        let tailStart = fileSize - min(fileSize, 66_000)
        let tail = try read(handle, at: tailStart, count: Int(fileSize - tailStart))
        guard let endIndex = stride(from: tail.count - 22, through: 0, by: -1).first(where: {
            tail.u32($0) == 0x0605_4b50
        }) else { throw ArchiveError.notABackup }
        let endOffset = tailStart + UInt64(endIndex)

        var count = UInt64(tail.u16(endIndex + 10))
        var directorySize = UInt64(tail.u32(endIndex + 12))
        var directoryOffset = UInt64(tail.u32(endIndex + 16))
        var isMissingFiles = false

        if endOffset >= 20,
           case let locator = try read(handle, at: endOffset - 20, count: 20), locator.u32(0) == 0x0706_4b50 {
            let recordOffset = locator.u64(8)
            guard recordOffset < endOffset, endOffset - recordOffset >= 56,
                  case let record = try read(handle, at: recordOffset, count: 56), record.u32(0) == 0x0606_4b50 else {
                throw ArchiveError.notABackup
            }
            count = record.u64(32)
            directorySize = record.u64(40)
            directoryOffset = record.u64(48)
        } else if directoryOffset == limit32, directorySize <= endOffset {
            // Older versions wrote this when a backup went over 4 GB. The list of files is still there, right before
            // the end record, so the songs that made it in can be read.
            directoryOffset = endOffset - directorySize
            isMissingFiles = true
        }
        guard directorySize <= endOffset, directoryOffset <= endOffset - directorySize else {
            throw ArchiveError.notABackup
        }

        let directory = try read(handle, at: directoryOffset, count: Int(directorySize))
        var entries: [Entry] = []
        var cursor = 0
        for _ in 0..<count {
            guard cursor + 46 <= directory.count, directory.u32(cursor) == 0x0201_4b50 else {
                throw ArchiveError.notABackup
            }
            let nameLength = Int(directory.u16(cursor + 28))
            let extraLength = Int(directory.u16(cursor + 30))
            let commentLength = Int(directory.u16(cursor + 32))
            let nameStart = cursor + 46
            let extraStart = nameStart + nameLength
            guard extraStart + extraLength + commentLength <= directory.count else { throw ArchiveError.notABackup }

            var compressed = UInt64(directory.u32(cursor + 20))
            var uncompressed = UInt64(directory.u32(cursor + 24))
            var localOffset = UInt64(directory.u32(cursor + 42))
            var field = extraStart
            while field + 4 <= extraStart + extraLength {
                let id = directory.u16(field)
                let end = field + 4 + Int(directory.u16(field + 2))
                guard end <= extraStart + extraLength else { break }
                if id == 0x0001 {
                    var value = field + 4
                    func next(_ target: inout UInt64) {
                        guard target == limit32, value + 8 <= end else { return }
                        target = directory.u64(value)
                        value += 8
                    }
                    next(&uncompressed)
                    next(&compressed)
                    next(&localOffset)
                }
                field = end
            }

            let nameData = directory.subdata(in: nameStart..<extraStart)
            let path = String(data: nameData, encoding: .utf8) ?? String(decoding: nameData, as: UTF8.self)
            let method = directory.u16(cursor + 10)
            let crc = directory.u32(cursor + 16)
            cursor = extraStart + extraLength + commentLength
            if path.isEmpty || path.hasSuffix("/") || path.hasPrefix("__MACOSX/") { continue }
            entries.append(Entry(
                path: path, method: method, crc32: crc,
                compressedSize: compressed, uncompressedSize: uncompressed, localHeaderOffset: localOffset
            ))
        }
        guard !entries.isEmpty else { throw ArchiveError.notABackup }
        return Contents(entries: entries, isMissingFiles: isMissingFiles)
    }

    /// Writes one file out of the archive and checks it against its size and checksum. Nothing is left behind on failure.
    static func extract(
        _ entry: Entry, from archive: FileHandle, to destinationURL: URL, progress: (Int64) -> Void = { _ in }
    ) throws {
        let name = (entry.path as NSString).lastPathComponent
        let header: Data
        do { header = try read(archive, at: entry.localHeaderOffset, count: 30) } catch { throw ArchiveError.damaged(name) }
        guard header.u32(0) == 0x0403_4b50 else { throw ArchiveError.damaged(name) }
        try archive.seek(toOffset: entry.localHeaderOffset + 30 + UInt64(header.u16(26)) + UInt64(header.u16(28)))

        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard fm.createFile(atPath: destinationURL.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let out = try FileHandle(forWritingTo: destinationURL)
        var succeeded = false
        defer {
            try? out.close()
            if !succeeded { try? fm.removeItem(at: destinationURL) }
        }

        var crc = CRC32()
        var size: UInt64 = 0
        func save(_ data: Data) throws {
            try out.write(contentsOf: data)
            crc.update(data)
            size += UInt64(data.count)
            progress(Int64(size))
        }
        func eachChunk(_ body: (Data) throws -> Void) throws {
            var remaining = entry.compressedSize
            while remaining > 0 {
                try Task.checkCancellation()
                let chunk = try autoreleased { try archive.read(upToCount: Int(min(remaining, UInt64(chunkSize)))) ?? Data() }
                guard !chunk.isEmpty else { throw ArchiveError.damaged(name) }
                try body(chunk)
                remaining -= UInt64(chunk.count)
            }
        }

        switch entry.method {
        case 0:
            try eachChunk(save)
        case 8:
            #if canImport(Compression)
            // Used when a backup was unpacked and zipped again on a computer.
            var unpacked: [Data] = []
            func damagedOnFailure(_ body: () throws -> Void) throws {
                do { try body() } catch { throw ArchiveError.damaged(name) }
            }
            func saveUnpacked() throws {
                for piece in unpacked { try save(piece) }
                unpacked.removeAll()
            }
            let filter = try OutputFilter(.decompress, using: .zlib) { piece in
                if let piece { unpacked.append(piece) }
            }
            try eachChunk { chunk in
                try damagedOnFailure { try filter.write(chunk) }
                try saveUnpacked()
            }
            try damagedOnFailure { try filter.finalize() }
            try saveUnpacked()
            #else
            throw ArchiveError.unsupported(name)
            #endif
        default:
            throw ArchiveError.unsupported(name)
        }
        guard size == entry.uncompressedSize, crc.value == entry.crc32 else { throw ArchiveError.damaged(name) }
        succeeded = true
    }

    static func checksum(of url: URL) throws -> UInt32 {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var crc = CRC32()
        while case let chunk = try autoreleased({ try handle.read(upToCount: chunkSize) ?? Data() }), !chunk.isEmpty {
            try Task.checkCancellation()
            crc.update(chunk)
        }
        return crc.value
    }

    private static func read(_ handle: FileHandle, at offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        var data = Data()
        while data.count < count, let more = try handle.read(upToCount: count - data.count), !more.isEmpty {
            data.append(more)
        }
        guard data.count == count else { throw ArchiveError.notABackup }
        return data
    }
}

/// Frees each piece of a big file as soon as it's used, instead of when the whole file is done.
private func autoreleased<T>(_ body: () throws -> T) rethrows -> T {
    #if canImport(ObjectiveC)
    return try autoreleasepool(invoking: body)
    #else
    return try body()
    #endif
}

struct CRC32 {
    private var state: UInt32 = .max

    var value: UInt32 { state ^ .max }

    /// Eight tables of 256 values in a row, so eight bytes are handled at a time.
    private static let tables: [UInt32] = {
        var all = (0..<256).map { index -> UInt32 in
            var c = UInt32(index)
            for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
            return c
        }
        for index in 256..<2048 {
            let previous = all[index - 256]
            all.append((previous >> 8) ^ all[Int(previous & 0xFF)])
        }
        return all
    }()

    mutating func update(_ data: Data) {
        data.withUnsafeBytes { bytes in update(bytes) }
    }

    private mutating func update(_ bytes: UnsafeRawBufferPointer) {
        var c = state
        Self.tables.withUnsafeBufferPointer { (table: UnsafeBufferPointer<UInt32>) in
            var i = 0
            while i + 8 <= bytes.count {
                var word = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt64.self)) ^ UInt64(c)
                c = 0
                for row in stride(from: 1792, through: 0, by: -256) {
                    c ^= table[row + Int(word & 0xFF)]
                    word >>= 8
                }
                i += 8
            }
            while i < bytes.count {
                c = (c >> 8) ^ table[Int((c ^ UInt32(bytes[i])) & 0xFF)]
                i += 1
            }
        }
        state = c
    }
}

private extension Data {
    mutating func append16(_ value: UInt16) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
    mutating func append32(_ value: UInt32) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
    mutating func append64(_ value: UInt64) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }

    func u16(_ offset: Int) -> UInt16 { UInt16(self[startIndex + offset]) | UInt16(self[startIndex + offset + 1]) << 8 }
    func u32(_ offset: Int) -> UInt32 { UInt32(u16(offset)) | UInt32(u16(offset + 2)) << 16 }
    func u64(_ offset: Int) -> UInt64 { UInt64(u32(offset)) | UInt64(u32(offset + 4)) << 32 }
}
