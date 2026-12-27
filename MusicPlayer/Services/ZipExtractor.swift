import Compression
import Foundation

enum ZipExtractorError: LocalizedError {
    case unreadableFile
    case invalidArchive
    case unsupportedCompression(UInt16)
    case decompressionFailed
    case entryTooLarge

    var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return "Could not read archive file."
        case .invalidArchive:
            return "This file is not a valid ZIP archive."
        case .unsupportedCompression(let method):
            return "Unsupported ZIP compression method (\(method))."
        case .decompressionFailed:
            return "Failed to decompress entry inside ZIP archive."
        case .entryTooLarge:
            return "An entry inside the ZIP archive exceeds the maximum supported size."
        }
    }
}

enum ZipExtractor {
    private static let maxEntryUncompressedBytes: UInt64 = 512 * 1024 * 1024 // 512 MB
    private static let maxCentralDirectoryBytes: UInt64 = 64 * 1024 * 1024   // 64 MB
    private static let streamChunkSize = 65_536

    static func extract(archiveURL: URL, to destinationFolder: URL) throws -> Int {
        guard let fh = try? FileHandle(forReadingFrom: archiveURL) else {
            throw ZipExtractorError.unreadableFile
        }
        defer { try? fh.close() }

        let fileSize: UInt64
        do {
            fileSize = try fh.seekToEnd()
        } catch {
            throw ZipExtractorError.unreadableFile
        }
        guard fileSize >= 22 else {
            throw ZipExtractorError.invalidArchive
        }

        let tailLength = Int(min(fileSize, 65_557))
        let tailStart = fileSize - UInt64(tailLength)
        try fh.seek(toOffset: tailStart)
        guard let tailData = try fh.read(upToCount: tailLength), tailData.count >= 22,
              let eocdOffset = findEndOfCentralDirectory(in: tailData) else {
            throw ZipExtractorError.invalidArchive
        }

        let totalEntries = Int(readUInt16(tailData, at: eocdOffset + 10))
        let centralDirSize = UInt64(readUInt32(tailData, at: eocdOffset + 12))
        let centralDirOffset = UInt64(readUInt32(tailData, at: eocdOffset + 16))
        guard centralDirOffset < fileSize,
              centralDirSize <= fileSize - centralDirOffset,
              centralDirSize <= maxCentralDirectoryBytes else {
            throw ZipExtractorError.invalidArchive
        }

        try fh.seek(toOffset: centralDirOffset)
        guard let centralDir = try fh.read(upToCount: Int(centralDirSize)),
              UInt64(centralDir.count) == centralDirSize else {
            throw ZipExtractorError.invalidArchive
        }

        try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
        let rootPath = destinationFolder.standardizedFileURL.path

        var cursor = 0
        var extractedCount = 0

        for _ in 0..<totalEntries {
            guard cursor + 46 <= centralDir.count, readUInt32(centralDir, at: cursor) == 0x02014b50 else {
                break
            }

            let method = readUInt16(centralDir, at: cursor + 10)
            let compressedSize = UInt64(readUInt32(centralDir, at: cursor + 20))
            let uncompressedSize = UInt64(readUInt32(centralDir, at: cursor + 24))
            let nameLen = Int(readUInt16(centralDir, at: cursor + 28))
            let extraLen = Int(readUInt16(centralDir, at: cursor + 30))
            let commentLen = Int(readUInt16(centralDir, at: cursor + 32))
            let localHeaderOffset = UInt64(readUInt32(centralDir, at: cursor + 42))

            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd <= centralDir.count else { break }

            let rawName = String(data: centralDir[nameStart..<nameEnd], encoding: .utf8)
                ?? String(data: centralDir[nameStart..<nameEnd], encoding: .isoLatin1)
                ?? ""

            cursor = nameEnd + extraLen + commentLen

            if rawName.isEmpty || rawName.hasSuffix("/") || rawName.hasPrefix("__MACOSX/") || rawName.contains("..") {
                continue
            }

            let sanitizedParts = rawName
                .replacingOccurrences(of: "\\", with: "/")
                .split(separator: "/")
                .map(String.init)
                .filter { !$0.isEmpty && $0 != "." && $0 != ".." }

            guard !sanitizedParts.isEmpty else { continue }
            let targetURL = sanitizedParts.reduce(destinationFolder) { partial, part in
                partial.appendingPathComponent(part)
            }.standardizedFileURL

            guard targetURL.path.hasPrefix(rootPath + "/") else { continue }

            guard uncompressedSize <= maxEntryUncompressedBytes,
                  compressedSize <= maxEntryUncompressedBytes else {
                throw ZipExtractorError.entryTooLarge
            }

            guard localHeaderOffset <= fileSize, 30 <= fileSize - localHeaderOffset else {
                continue
            }
            try fh.seek(toOffset: localHeaderOffset)
            guard let localHeader = try fh.read(upToCount: 30),
                  localHeader.count == 30,
                  readUInt32(localHeader, at: 0) == 0x04034b50 else {
                continue
            }

            let localNameLen = UInt64(readUInt16(localHeader, at: 26))
            let localExtraLen = UInt64(readUInt16(localHeader, at: 28))
            let payloadStart = localHeaderOffset + 30 + localNameLen + localExtraLen
            guard payloadStart <= fileSize, compressedSize <= fileSize - payloadStart else {
                continue
            }

            try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try extractEntry(
                from: fh,
                payloadStart: payloadStart,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                method: method,
                to: targetURL
            )
            extractedCount += 1
        }

        return extractedCount
    }

    private static func extractEntry(
        from fh: FileHandle,
        payloadStart: UInt64,
        compressedSize: UInt64,
        uncompressedSize: UInt64,
        method: UInt16,
        to targetURL: URL
    ) throws {
        let fm = FileManager.default
        let tempURL = targetURL.deletingLastPathComponent()
            .appendingPathComponent(".zip-extract-\(UUID().uuidString)")
        fm.createFile(atPath: tempURL.path, contents: nil)
        var succeeded = false
        defer {
            if !succeeded {
                try? fm.removeItem(at: tempURL)
            }
        }

        let outHandle = try FileHandle(forWritingTo: tempURL)
        defer { try? outHandle.close() }

        try fh.seek(toOffset: payloadStart)

        switch method {
        case 0:
            var remaining = compressedSize
            while remaining > 0 {
                let toRead = Int(min(UInt64(streamChunkSize), remaining))
                guard let chunk = try fh.read(upToCount: toRead), !chunk.isEmpty else {
                    throw ZipExtractorError.invalidArchive
                }
                try outHandle.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }

        case 8:
            if compressedSize > 0 || uncompressedSize > 0 {
                var writtenBytes: UInt64 = 0
                var callbackError: Error?
                let filter = try OutputFilter(.decompress, using: .zlib, bufferCapacity: streamChunkSize) { chunk in
                    guard callbackError == nil, let chunk, !chunk.isEmpty else { return }
                    writtenBytes += UInt64(chunk.count)
                    if writtenBytes > maxEntryUncompressedBytes {
                        callbackError = ZipExtractorError.entryTooLarge
                        return
                    }
                    do {
                        try outHandle.write(contentsOf: chunk)
                    } catch {
                        callbackError = error
                    }
                }

                var remaining = compressedSize
                while remaining > 0 {
                    if let callbackError { throw callbackError }
                    let toRead = Int(min(UInt64(streamChunkSize), remaining))
                    guard let chunk = try fh.read(upToCount: toRead), !chunk.isEmpty else {
                        throw ZipExtractorError.decompressionFailed
                    }
                    do {
                        try filter.write(chunk)
                    } catch {
                        throw ZipExtractorError.decompressionFailed
                    }
                    remaining -= UInt64(chunk.count)
                }

                do {
                    try filter.finalize()
                } catch {
                    throw ZipExtractorError.decompressionFailed
                }
                if let callbackError { throw callbackError }
            }

        default:
            throw ZipExtractorError.unsupportedCompression(method)
        }

        try outHandle.close()
        if fm.fileExists(atPath: targetURL.path) {
            try fm.removeItem(at: targetURL)
        }
        try fm.moveItem(at: tempURL, to: targetURL)
        succeeded = true
    }

    private static func findEndOfCentralDirectory(in data: Data) -> Int? {
        guard data.count >= 22 else { return nil }
        let minOffset = max(0, data.count - 65_557)
        for offset in stride(from: data.count - 22, through: minOffset, by: -1) {
            if readUInt32(data, at: offset) == 0x06054b50 {
                return offset
            }
        }
        return nil
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
