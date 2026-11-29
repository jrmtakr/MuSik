import Foundation
import os

/// Lightweight, thread-safe ring buffer of per-track Song ID, Lyrics selection, and Timing Alignment
/// diagnostics stored in Application Support (invisible in Files) for one-tap export in Settings.
final class SyncDiagnosticsService: @unchecked Sendable {
    static let shared = SyncDiagnosticsService()

    struct TrackEntry: Codable, Sendable {
        var relativePath: String
        var updatedAtISO: String
        var fileName: String
        var durationSeconds: Double?

        // Song ID
        var hintTitle: String?
        var hintArtist: String?
        var sourceVideoID: String?
        var sourcePlatform: String?
        var parsedSong: String?
        var parsedArtist: String?
        var parsedAlbum: String?
        var ytCaptionLanguage: String?
        var ytCards: [String] = []
        var catalogEvents: [String] = []
        var fastPathTaken: Bool?
        var finalTitle: String?
        var finalArtist: String?
        var finalAlbum: String?
        var finalSource: String?

        // Lyrics lookup & selection
        var lyricsCandidates: [String] = []
        var rejectedLyricsReasons: [String] = []
        var selectedLyricsSource: String?
        var selectedLyricsTitle: String?
        var selectedLyricsArtist: String?
        var selectedLyricsDuration: Double?
        var alignmentVersion: Int?
        var heardWordCount: Int?
        var lyricsFallback: String?
        var transcriptionRescue: String?

        // Sync accuracy: displayed lyric times vs where the speech model heard each line
        var syncMatchedLines: String?
        var syncMedianOffsetSeconds: Double?
        var syncP90OffsetSeconds: Double?
        var syncScoreSource: String?

        // Audio alignment & playback route
        var alignmentNote: String?
        var lineCount: Int?
        var sampleTimingLines: [String] = []
        var audioOutputRoute: String?
        var isUsingEqualizerBackend: Bool?
        var outputLatencySeconds: Double?
        var playbackBackend: String?
        var latencyCompensationSeconds: Double?
    }

    private struct ExportEnvelope: Codable {
        let exportedAtISO: String
        let appVersion: String
        let alignmentVersion: Int
        let trackCount: Int
        let tracks: [TrackEntry]
    }

    private let lock = NSLock()
    private let maxEntries = 50
    private var entries: [TrackEntry] = []

    private let storageURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("Diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("sync_diagnostics.json")
    }()

    private init() {
        loadFromDisk()
    }

    private static func nowISO() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    func updateTrack(relativePath: String, fileName: String? = nil, mutate: (inout TrackEntry) -> Void) {
        lock.lock()
        let idx = entries.firstIndex(where: { $0.relativePath == relativePath })
        var entry = idx.map { entries.remove(at: $0) } ?? TrackEntry(
            relativePath: relativePath,
            updatedAtISO: Self.nowISO(),
            fileName: fileName ?? (relativePath as NSString).lastPathComponent
        )
        if let fileName, !fileName.isEmpty {
            entry.fileName = fileName
        }
        entry.updatedAtISO = Self.nowISO()
        mutate(&entry)
        entries.insert(entry, at: 0)
        if entries.count > maxEntries {
            entries.removeLast(entries.count - maxEntries)
        }
        let snapshot = entries
        lock.unlock()
        saveSnapshot(snapshot)
        // Mirror every update to the device log so a USB log capture shows Song ID / lyrics / sync decisions live.
        let summary = Self.logSummary(for: entry)
        Self.logger.notice("\(summary, privacy: .public)")
        DebugLogBuffer.shared.append(summary)
    }

    private static let logger = Logger(subsystem: "com.personal.musicplayer.offline", category: "SyncDiag")

    /// One compact line per update (kept under ~900 characters so the unified log never truncates it).
    static func logSummary(for entry: TrackEntry) -> String {
        func fmt(_ value: Double?) -> String {
            guard let value else { return "-" }
            return String(format: "%.2f", value)
        }
        var parts: [String] = ["MJRM file=\(entry.fileName)"]
        if let title = entry.finalTitle {
            parts.append("id=\(title) — \(entry.finalArtist ?? "?") [\(entry.finalSource ?? "?")]")
        } else if let hint = entry.hintTitle {
            parts.append("hint=\(hint) — \(entry.hintArtist ?? "?")")
        }
        if let source = entry.selectedLyricsSource {
            parts.append("lyrics=\(source) '\(entry.selectedLyricsTitle ?? "?")' lines=\(entry.lineCount.map(String.init) ?? "-")")
        }
        if !entry.lyricsCandidates.isEmpty || !entry.rejectedLyricsReasons.isEmpty {
            parts.append("candidates=\(entry.lyricsCandidates.count) rejected=\(entry.rejectedLyricsReasons.count)")
        }
        if let fallback = entry.lyricsFallback { parts.append("fallback=\(fallback)") }
        if let heard = entry.heardWordCount { parts.append("heard=\(heard)") }
        if let matched = entry.syncMatchedLines {
            parts.append("sync=\(matched) med=\(fmt(entry.syncMedianOffsetSeconds)) p90=\(fmt(entry.syncP90OffsetSeconds)) via=\(entry.syncScoreSource ?? "?")")
        }
        if let note = entry.alignmentNote { parts.append("align=\(note)") }
        if let backend = entry.playbackBackend {
            parts.append("backend=\(backend) route=\(entry.audioOutputRoute ?? "?") lat=\(fmt(entry.outputLatencySeconds)) comp=\(fmt(entry.latencyCompensationSeconds))")
        }
        if let rescue = entry.transcriptionRescue { parts.append("rescue=\(rescue)") }
        let line = parts.joined(separator: " | ")
        return line.count > 900 ? String(line.prefix(900)) + "…" : line
    }

    func entry(for relativePath: String) -> TrackEntry? {
        lock.lock()
        defer { lock.unlock() }
        return entries.first(where: { $0.relativePath == relativePath })
    }

    func recordCount() -> Int {
        lock.lock()
        let c = entries.count
        lock.unlock()
        return c
    }

    func clearAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
        try? FileManager.default.removeItem(at: storageURL)
    }

    func exportDiagnosticsFileURL() -> URL? {
        lock.lock()
        let snapshot = entries
        lock.unlock()

        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        let envelope = ExportEnvelope(
            exportedAtISO: Self.nowISO(),
            appVersion: version,
            alignmentVersion: SyncedLyricsService.currentAlignmentVersion,
            trackCount: snapshot.count,
            tracks: snapshot
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(envelope) else { return nil }
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("musejrm-sync-diagnostics.json")
        do {
            try data.write(to: outURL, options: [.atomic])
            return outURL
        } catch {
            return nil
        }
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([TrackEntry].self, from: data) else { return }
        entries = Array(decoded.prefix(maxEntries))
    }

    private func saveSnapshot(_ snapshot: [TrackEntry]) {
        let url = storageURL
        DispatchQueue.global(qos: .utility).async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: [.atomic])
        }
    }
}

/// In-memory ring buffer of recent "MJRM ..." debug lines, served over the Wi-Fi Transfer server at /debug
/// so the log can be watched live from a computer on the same network (no USB or drivers needed).
final class DebugLogBuffer: @unchecked Sendable {
    static let shared = DebugLogBuffer()

    private let lock = NSLock()
    private var buffer: [(seq: Int, text: String)] = []
    private var nextSeq = 1
    private let maxLines = 3000

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    func append(_ text: String) {
        let stamped = "\(Self.timeFormatter.string(from: Date())) \(text)"
        lock.lock()
        buffer.append((nextSeq, stamped))
        nextSeq += 1
        if buffer.count > maxLines {
            buffer.removeFirst(buffer.count - maxLines)
        }
        lock.unlock()
    }

    /// Lines newer than `since` (sequence number) plus the latest sequence number to poll from next.
    func lines(since: Int) -> (text: String, lastSeq: Int) {
        lock.lock()
        defer { lock.unlock() }
        let newer = buffer.filter { $0.seq > since }.map { $0.text }
        return (newer.joined(separator: "\n"), nextSeq - 1)
    }
}
