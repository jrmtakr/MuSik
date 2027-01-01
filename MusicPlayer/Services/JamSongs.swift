import Foundation
import Network

/// Finds the songs of a Jam fast, and keeps the first seconds of the queue ready so that a skip plays right away.
/// Everything here lives in memory and is gone when the Jam ends. Nothing is saved to the library.
@MainActor
final class JamSongs {
    struct Song: Equatable {
        let videoID: String
        let title: String
        let artist: String
        let duration: Double?
    }

    private struct Found {
        let result: YouTubeResolvedResult
        let at: Date
        let network: UInt64

        /// Addresses belong to the network they were asked for on, and expire after a few hours.
        var isGood: Bool {
            network == NetworkStatus.shared.pathGeneration && Date().timeIntervalSince(at) < 3 * 3600
                && result.streams.contains { YouTubeStreamResolver.isStreamURLUnexpired($0.url) }
        }
    }

    /// How many songs of the queue have their opening ready. More doesn't help: ten quick skips take several seconds,
    /// and the queue behind them fills up in the meantime.
    nonisolated static let songsReady = 15
    /// About 8 seconds of a song at YouTube's usual quality.
    nonisolated static let openingBytes = 160 * 1024

    private var found: [String: Found] = [:]
    private var searches: [String: Task<YouTubeResolvedResult?, Never>] = [:]
    private var preparing: Task<Void, Never>?

    /// The streams of a song that's about to play. Ready at once if it was prepared, otherwise the fastest search there is.
    func streams(for song: Song) async -> YouTubeResolvedResult? {
        if let ready = found[song.videoID], ready.isGood {
            let unexpired = ready.result.streams.filter { YouTubeStreamResolver.isStreamURLUnexpired($0.url) }
            if !unexpired.isEmpty {
                let r = ready.result
                return YouTubeResolvedResult(
                    videoID: r.videoID,
                    title: r.title,
                    author: r.author,
                    durationSeconds: r.durationSeconds,
                    streams: unexpired,
                    errorReason: r.errorReason,
                    shortDescription: r.shortDescription,
                    channelID: r.channelID
                )
            }
            found[song.videoID] = nil
        }
        return await search(song)
    }

    /// Whether this song can start without asking anyone anything.
    func isReady(_ videoID: String) -> Bool { found[videoID]?.isGood == true }

    /// A stream didn't play, so its address is no good.
    func forget(_ videoID: String) { found[videoID] = nil }

    private func search(_ song: Song) async -> YouTubeResolvedResult? {
        if let running = searches[song.videoID] { return await running.value }
        guard let page = URL(string: "https://www.youtube.com/watch?v=\(song.videoID)") else { return nil }
        let network = NetworkStatus.shared.pathGeneration
        let task = Task {
            await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                for: page,
                videoID: song.videoID,
                titleHint: song.title,
                authorHint: song.artist,
                durationHint: song.duration,
                interactiveFast: true,
                preferAudio: true
            )
        }
        searches[song.videoID] = task
        let result = await task.value
        searches[song.videoID] = nil
        if let result, !result.streams.isEmpty {
            found[song.videoID] = Found(result: result, at: .now, network: network)
        }
        return result
    }

    /// Fewer songs when the phone is warm or saving power, so a Jam never makes that worse.
    nonisolated static func countToPrepare(thermalState: ProcessInfo.ThermalState, isLowPower: Bool) -> Int {
        switch thermalState {
        case .nominal, .fair: isLowPower ? 3 : songsReady
        case .serious: 1
        default: 0
        }
    }

    /// Call whenever the queue changes. One song at a time, the next one first.
    func prepare(_ queue: [Song]) {
        let process = ProcessInfo.processInfo
        let wanted = Array(queue.prefix(Self.countToPrepare(thermalState: process.thermalState,
                                                            isLowPower: process.isLowPowerModeEnabled)))
        preparing?.cancel()
        preparing = Task { [weak self] in
            // Several songs added at once, or several quick skips, make one round instead of many.
            try? await Task.sleep(for: .seconds(0.2))
            for song in wanted {
                guard !Task.isCancelled, let self else { return }
                guard let result = await self.streams(for: song), !Task.isCancelled else { continue }
                guard !NetworkStatus.shared.isConstrained else { continue }
                guard let stream = Self.playable(result).first, !stream.isHLS else { continue }
                await LocalMediaCacheProxy.prepareOpening(of: stream.url, headers: stream.customHeaders,
                                                          bytes: Self.openingBytes)
            }
        }
        let keep = Set(queue.prefix(Self.songsReady * 2).map(\.videoID))
        if found.count > Self.songsReady * 4 { found = found.filter { keep.contains($0.key) && $0.value.isGood } }
    }

    func stop() {
        preparing?.cancel()
        preparing = nil
        found = [:]
        LocalMediaCacheProxy.dropOpenings()
    }

    static func playable(_ result: YouTubeResolvedResult) -> [DetectedBrowserMedia] {
        DiscoverQueueService.prioritizedPlayableStreams(from: result.streams, preferVideo: false)
    }
}

/// Hands a friend's song to the player while it's still arriving.
enum JamSongServer {
    static let scheme = "jamsong"
    private final class Songs: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String: JamIncomingSong] = [:]
        subscript(id: String) -> JamIncomingSong? {
            get { lock.withLock { list[id] } }
            set { lock.withLock { list[id] = newValue } }
        }
    }
    private static let songs = Songs()

    static func add(_ song: JamIncomingSong) { songs[song.id.uuidString] = song }
    static func remove(_ id: UUID) { songs[id.uuidString] = nil }

    static func answer(_ url: URL, range: String?, isHead: Bool, on connection: NWConnection) {
        guard let id = url.host?.uppercased(), let song = songs[id] else {
            return finish(connection, sending: "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        }
        let size = Int64(song.size)
        let part = range.map { LocalMediaCacheProxy.parseByteRange($0, totalLength: size) } ?? (start: 0, end: size - 1)
        guard let part else {
            return finish(connection, sending: "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\n"
                          + "Content-Length: 0\r\nConnection: close\r\n\r\n")
        }
        var header = "HTTP/1.1 \(range == nil ? "200 OK" : "206 Partial Content")\r\n"
        header += "Content-Type: \(LocalMediaCacheProxy.inferredMIME(for: url))\r\nContent-Length: \(part.end - part.start + 1)\r\n"
        if range != nil { header += "Content-Range: bytes \(part.start)-\(part.end)/\(size)\r\n" }
        header += "Accept-Ranges: bytes\r\nConnection: close\r\n\r\n"
        if isHead { return finish(connection, sending: header) }
        connection.send(content: Data(header.utf8), completion: .idempotent)
        pass(song, from: Int(part.start), to: Int(part.end), on: connection)
    }

    /// One piece after the other, each only once the player took the last one, so nothing piles up.
    private static func pass(_ song: JamIncomingSong, from offset: Int, to end: Int, on connection: NWConnection) {
        guard offset <= end else { return finish(connection, sending: nil) }
        if case .cancelled = connection.state { return }
        if case .failed = connection.state { return }
        song.read(at: offset, limit: min(65_536, end - offset + 1)) { data in
            guard let data else { return connection.cancel() }
            if case .cancelled = connection.state { return }
            if case .failed = connection.state { return }
            connection.send(content: data, completion: .contentProcessed { error in
                if error == nil { pass(song, from: offset + data.count, to: end, on: connection) } else { connection.cancel() }
            })
        }
    }

    private static func finish(_ connection: NWConnection, sending header: String?) {
        connection.send(content: header.map { Data($0.utf8) }, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// The songs of the Jam that this phone has saved and can pass on. The Jam engine asks from its own queue.
final class JamShelf: @unchecked Sendable {
    private let lock = NSLock()
    private var songs: [UUID: JamSongShare.Saved] = [:]

    func set(_ new: [UUID: JamSongShare.Saved]) { lock.withLock { songs = new } }

    /// A phone that's warm or saving power leaves the sending to others.
    func song(_ id: UUID) -> JamSongShare.Saved? {
        let process = ProcessInfo.processInfo
        guard !process.isLowPowerModeEnabled, process.thermalState == .nominal || process.thermalState == .fair else { return nil }
        return lock.withLock { songs[id] }
    }
}

/// Waits for the first of several searches that finds something.
@MainActor
final class FirstFound<Value> {
    private var waiting: CheckedContinuation<Value?, Never>?
    private var left = 0

    func of(_ searches: [@MainActor () async -> Value?]) async -> Value? {
        guard !searches.isEmpty else { return nil }
        left = searches.count
        return await withCheckedContinuation { continuation in
            waiting = continuation
            for search in searches {
                Task { @MainActor in
                    let value = await search()
                    self.left -= 1
                    guard value != nil || self.left == 0 else { return }
                    self.waiting?.resume(returning: value)
                    self.waiting = nil
                }
            }
        }
    }
}
