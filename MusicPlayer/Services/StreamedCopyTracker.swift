import Foundation

/// Knows which songs the player is loading right now, so saving a playing song can wait for the copy the player is
/// already downloading instead of downloading the same song a second time.
final class StreamedCopyTracker: @unchecked Sendable {
    static let shared = StreamedCopyTracker()

    struct Transfer {
        var written: Int64 = 0
        let expected: Int64
        let startedAt: Date
        var lastByteAt: Date
    }

    private let lock = NSLock()
    private var transfers: [String: [UUID: Transfer]] = [:]
    private var savesWaiting: [String: Int] = [:]

    func began(_ id: UUID, key: String, expected: Int64) {
        lock.withLock {
            transfers[key, default: [:]][id] = Transfer(expected: expected, startedAt: .now, lastByteAt: .now)
        }
    }

    func progressed(_ id: UUID, key: String, written: Int64) {
        lock.withLock {
            transfers[key]?[id]?.written = written
            transfers[key]?[id]?.lastByteAt = .now
        }
    }

    func ended(_ id: UUID, key: String) {
        lock.withLock {
            transfers[key]?.removeValue(forKey: id)
            if transfers[key]?.isEmpty == true { transfers.removeValue(forKey: key) }
        }
    }

    func isLoading(key: String) -> Bool {
        lock.withLock { transfers[key]?.isEmpty == false }
    }

    func isSaveWaiting(key: String) -> Bool {
        lock.withLock { (savesWaiting[key] ?? 0) > 0 }
    }

    private func furthestTransfer(key: String) -> Transfer? {
        lock.withLock { transfers[key]?.values.max { $0.written < $1.written } }
    }

    private func countSave(key: String, by change: Int) {
        lock.withLock {
            let count = (savesWaiting[key] ?? 0) + change
            savesWaiting[key] = count > 0 ? count : nil
        }
    }

    /// Whether the player's copy will be done soon enough. It isn't when nothing has arrived for 6 seconds, or when
    /// it would take more than another minute, as when YouTube slows a long stream down to playing speed.
    static func isWorthWaiting(for transfer: Transfer, now: Date = .now) -> Bool {
        guard now.timeIntervalSince(transfer.lastByteAt) <= 6 else { return false }
        let elapsed = now.timeIntervalSince(transfer.startedAt)
        guard elapsed > 3 else { return true }
        guard transfer.expected > 0, transfer.written > 0 else { return elapsed <= 60 }
        let left = Double(max(0, transfer.expected - transfer.written))
        return elapsed * left / Double(transfer.written) <= 60
    }

    /// Waits for the player's copy of a song to be complete. False when there is none on its way, or it's too slow.
    func waitForCopy(key: String, exists: @Sendable () -> Bool) async -> Bool {
        countSave(key: key, by: 1)
        defer { countSave(key: key, by: -1) }
        while !Task.isCancelled {
            // Read before looking for the file: a finished copy is in place before its transfer is taken off the list.
            let transfer = furthestTransfer(key: key)
            if exists() { return true }
            guard let transfer, Self.isWorthWaiting(for: transfer) else { return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }
}

extension LocalMediaCacheProxy {
    /// Waits for the copy the player is downloading of this address, if it is downloading one.
    @discardableResult
    nonisolated static func waitForStreamedCopy(of remoteURL: URL) async -> Bool {
        let key = cacheKey(for: remoteURL.absoluteString)
        let file = proxyCacheDirectory.appendingPathComponent("\(key).bin")
        return await StreamedCopyTracker.shared.waitForCopy(key: key) {
            FileManager.default.fileExists(atPath: file.path)
        }
    }

    /// A temporary file holding the copy the player downloaded of this address, or nil when it has none.
    nonisolated static func takeStreamedCopy(of remoteURL: URL, ext: String) async -> URL? {
        guard await waitForStreamedCopy(of: remoteURL),
              let cached = cachedMetadata(for: remoteURL) else { return nil }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(ext)")
        do {
            try FileManager.default.copyItem(at: cached.dataURL, to: copy)
            return copy
        } catch {
            return nil
        }
    }
}
