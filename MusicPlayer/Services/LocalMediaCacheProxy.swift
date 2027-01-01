import CryptoKit
import Foundation
import Network
import Observation
import UIKit

private final class ProxyRuntimeState: @unchecked Sendable {
    private let lock = NSLock()
    var port: UInt16?
    var activePlaybackCacheKey: String?
    var storedHeadersByKey: [String: [String: String]] = [:]
    var upstreamFailuresByKey: [String: (statusCode: Int, at: Date)] = [:]
    var openingInFlightKeys: Set<String> = []
    /// The first seconds of songs that are likely to play next, in memory only. Oldest first.
    private var openings: [(key: String, opening: LocalMediaCacheProxy.Opening)] = []
    /// In-memory index of complete `.bin` disk cache entries so range requests skip per-request filesystem metadata I/O.
    private var diskCacheIndex: [String: (size: Int64, mime: String)] = [:]
    private var diskCacheIndexLoaded = false
    private var indexGeneration: UInt64 = 0
    private var touchedMtimeKeys: Set<String> = []
    private var runningCachedBytes: Int64 = 0

    func currentIndexGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return indexGeneration
    }

    func cachedEntry(forKey key: String) -> (size: Int64, mime: String)? {
        lock.lock()
        defer { lock.unlock() }
        return diskCacheIndex[key]
    }

    func setCachedEntry(forKey key: String, size: Int64, mime: String) {
        lock.lock()
        let previousSize = diskCacheIndex[key]?.size ?? 0
        diskCacheIndex[key] = (size, mime)
        runningCachedBytes = max(0, runningCachedBytes - previousSize + size)
        indexGeneration &+= 1
        lock.unlock()
    }

    func removeCachedEntry(forKey key: String) {
        lock.lock()
        if let removed = diskCacheIndex.removeValue(forKey: key) {
            runningCachedBytes = max(0, runningCachedBytes - removed.size)
        }
        touchedMtimeKeys.remove(key)
        indexGeneration &+= 1
        lock.unlock()
    }

    func replaceDiskCacheIndex(
        _ entries: [String: (size: Int64, mime: String)],
        totalBytes: Int64,
        expectedGeneration: UInt64
    ) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard indexGeneration == expectedGeneration else {
            diskCacheIndexLoaded = true
            return runningCachedBytes
        }
        diskCacheIndex = entries
        diskCacheIndexLoaded = true
        runningCachedBytes = max(0, totalBytes)
        return runningCachedBytes
    }

    func isDiskCacheIndexLoaded() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return diskCacheIndexLoaded
    }

    func markMtimeTouchedIfNeeded(forKey key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return touchedMtimeKeys.insert(key).inserted
    }

    func currentCachedBytes() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return runningCachedBytes
    }

    func clearDiskCacheIndex(preservingKey activeKey: String?) {
        lock.lock()
        if let activeKey, let kept = diskCacheIndex[activeKey] {
            diskCacheIndex = [activeKey: kept]
            runningCachedBytes = kept.size
            touchedMtimeKeys = touchedMtimeKeys.contains(activeKey) ? [activeKey] : []
        } else {
            diskCacheIndex.removeAll()
            runningCachedBytes = 0
            touchedMtimeKeys.removeAll()
        }
        diskCacheIndexLoaded = true
        indexGeneration &+= 1
        lock.unlock()
    }

    func opening(forKey key: String) -> LocalMediaCacheProxy.Opening? {
        lock.lock()
        defer { lock.unlock() }
        return openings.first { $0.key == key }?.opening
    }

    func storeOpening(_ opening: LocalMediaCacheProxy.Opening, forKey key: String, limit: Int) {
        lock.lock()
        openings.removeAll { $0.key == key }
        openings.append((key, opening))
        if openings.count > limit { openings.removeFirst(openings.count - limit) }
        lock.unlock()
    }

    func removeOpening(forKey key: String) {
        lock.lock()
        openings.removeAll { $0.key == key }
        lock.unlock()
    }

    func dropOpenings(preservingKey activeKey: String? = nil) {
        lock.lock()
        if let activeKey {
            openings.removeAll { $0.key != activeKey }
        } else {
            openings.removeAll()
        }
        lock.unlock()
    }

    private var portOwner: ObjectIdentifier?

    func setPort(_ port: UInt16, owner: ObjectIdentifier) {
        lock.lock()
        self.port = port
        portOwner = owner
        lock.unlock()
    }

    /// A listener that was replaced says goodbye after the new one is up, and must not take the new port with it.
    func clearPort(owner: ObjectIdentifier) {
        lock.lock()
        if portOwner == owner {
            port = nil
            portOwner = nil
        }
        lock.unlock()
    }

    func getPort() -> UInt16? {
        lock.lock()
        defer { lock.unlock() }
        return port
    }

    func setActivePlaybackKey(_ key: String?) {
        lock.lock()
        self.activePlaybackCacheKey = key
        lock.unlock()
    }

    func getActivePlaybackKey() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return activePlaybackCacheKey
    }

    func setHeaders(_ headers: [String: String], forKey key: String) {
        lock.lock()
        storedHeadersByKey[key] = headers
        lock.unlock()
    }

    func headers(forKey key: String) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return storedHeadersByKey[key] ?? [:]
    }

    func recordUpstreamFailure(statusCode: Int, forKey key: String) {
        lock.lock()
        upstreamFailuresByKey[key] = (statusCode, Date())
        if upstreamFailuresByKey.count > 256 {
            let cutoff = Date().addingTimeInterval(-90)
            upstreamFailuresByKey = upstreamFailuresByKey.filter { $0.value.at > cutoff }
        }
        lock.unlock()
    }

    func upstreamFailureStatus(forKey key: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = upstreamFailuresByKey[key] else { return nil }
        if Date().timeIntervalSince(entry.at) > 90 {
            upstreamFailuresByKey.removeValue(forKey: key)
            return nil
        }
        return entry.statusCode
    }

    func clearUpstreamFailure(forKey key: String) {
        lock.lock()
        upstreamFailuresByKey.removeValue(forKey: key)
        lock.unlock()
    }

    func clearHeaders(preservingKey activeKey: String? = nil) {
        lock.lock()
        if let activeKey, let kept = storedHeadersByKey[activeKey] {
            storedHeadersByKey = [activeKey: kept]
        } else {
            storedHeadersByKey.removeAll()
        }
        upstreamFailuresByKey.removeAll()
        lock.unlock()
    }

    func beginOpeningPrefetch(forKey key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return openingInFlightKeys.insert(key).inserted
    }

    func endOpeningPrefetch(forKey key: String) {
        lock.lock()
        openingInFlightKeys.remove(key)
        lock.unlock()
    }
}

@MainActor
@Observable
final class LocalMediaCacheProxy {
    static let shared = LocalMediaCacheProxy()

    private(set) var port: UInt16?
    private(set) var cachedBytes: Int64 = 0

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var lastBoundPort: UInt16?
    @ObservationIgnored private var consecutiveRestartAttempts = 0
    @ObservationIgnored private var pendingRestartTask: Task<Void, Never>?
    @ObservationIgnored private var memoryWarningObserver: NSObjectProtocol?
    @ObservationIgnored private var foregroundObserver: NSObjectProtocol?
    @ObservationIgnored private var networkPathObserver: NSObjectProtocol?
    @ObservationIgnored private var readyContinuations: [UUID: CheckedContinuation<UInt16?, Never>] = [:]
    private nonisolated static let runtimeState = ProxyRuntimeState()
    private nonisolated static let upstreamRelay = ProxyUpstreamRelay()
    private nonisolated static let diskCacheCapBytes: Int64 = 180 * 1024 * 1024
    private nonisolated static let upstreamSession: URLSession = {
        let config = WebMediaDownloader.makeCookieIsolatedSessionConfiguration(
            timeoutRequest: 12,
            timeoutResource: 900,
            maxConnections: 8,
            waitsForConnectivity: false
        )
        return URLSession(configuration: config, delegate: upstreamRelay, delegateQueue: nil)
    }()

    nonisolated static var currentPort: UInt16? {
        runtimeState.getPort()
    }

    nonisolated static func setActivePlaybackURL(_ url: URL?) {
        runtimeState.setActivePlaybackKey(url.map { cacheKey(for: $0.absoluteString) })
    }

    nonisolated static func shouldAllowBackgroundPrefetch(
        thermalState: ProcessInfo.ThermalState,
        lowPowerModeEnabled: Bool,
        isImportingOnCellular: Bool
    ) -> Bool {
        guard !lowPowerModeEnabled, !isImportingOnCellular else { return false }
        return thermalState == .nominal || thermalState == .fair
    }

    nonisolated static func isCacheableAudioPrefetchCandidate(
        url: URL,
        isVideo: Bool,
        isHLS: Bool
    ) -> Bool {
        guard !isVideo, !isHLS else { return false }
        let scheme = url.scheme?.lowercased() ?? ""
        return scheme == "http" || scheme == "https"
    }

    nonisolated static func enforceDiskCacheCap(maxTotalBytes: Int64 = diskCacheCapBytes) {
        let fm = FileManager.default
        let dir = proxyCacheDirectory
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        struct CachedEntry {
            let binURL: URL
            let key: String
            let size: Int64
            let modifiedAt: Date
        }

        var entries: [CachedEntry] = []
        var totalSize: Int64 = 0
        for file in urls {
            let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = Int64(vals?.fileSize ?? 0)
            totalSize += sz
            if file.pathExtension == "bin" {
                let key = file.deletingPathExtension().lastPathComponent
                entries.append(CachedEntry(
                    binURL: file,
                    key: key,
                    size: sz,
                    modifiedAt: vals?.contentModificationDate ?? .distantPast
                ))
            }
        }
        guard totalSize > maxTotalBytes else { return }
        let pinnedKey = runtimeState.getActivePlaybackKey()
        for oldest in entries.sorted(by: { $0.modifiedAt < $1.modifiedAt }) where totalSize > maxTotalBytes {
            if let pinnedKey, oldest.key == pinnedKey { continue }
            try? fm.removeItem(at: oldest.binURL)
            try? fm.removeItem(at: dir.appendingPathComponent("\(oldest.key).meta"))
            runtimeState.removeCachedEntry(forKey: oldest.key)
            totalSize -= oldest.size
        }
    }

    // MARK: - Openings

    /// The start of a song, so it can play before anything more has arrived.
    struct Opening: Sendable {
        let data: Data
        let totalLength: Int64
        let mime: String
        let pathGeneration: UInt64
    }

    /// Fetches the start of a stream and keeps it in memory. The rest is fetched only once the song really plays.
    nonisolated static func prepareOpening(
        of remoteURL: URL,
        headers: [String: String]?,
        bytes: Int,
        imminent: Bool = false
    ) async {
        _ = imminent
        guard bytes > 0 else { return }
        let scheme = remoteURL.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return }
        guard YouTubeStreamResolver.isStreamURLUnexpired(remoteURL) else { return }
        let key = cacheKey(for: remoteURL.absoluteString)
        guard runtimeState.opening(forKey: key) == nil, cachedDataURL(for: remoteURL) == nil else { return }
        guard runtimeState.beginOpeningPrefetch(forKey: key) else { return }
        defer { runtimeState.endOpeningPrefetch(forKey: key) }
        guard runtimeState.opening(forKey: key) == nil, cachedDataURL(for: remoteURL) == nil else { return }
        let pathGenBefore = NetworkStatus.shared.pathGeneration
        var request = URLRequest(url: remoteURL)
        let extra = sanitizedRequestHeaders(headers)
        if !extra.isEmpty { runtimeState.setHeaders(extra, forKey: key) }
        extra.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        request.setValue("bytes=0-\(bytes - 1)", forHTTPHeaderField: "Range")
        // Always use the fast non-background `upstreamSession` so 160 KB RAM openings share the pooled
        // TCP/TLS/H2 connection with continuation requests and are never deferred on 5G / Lock Screen.
        guard let (data, response) = try? await upstreamSession.data(for: request),
              NetworkStatus.shared.pathGeneration == pathGenBefore,
              let http = response as? HTTPURLResponse, http.statusCode == 206,
              let contentRange = parseContentRange(http.value(forHTTPHeaderField: "Content-Range")),
              contentRange.start == 0 else { return }
        let expectedCount = Int(min(Int64(bytes), contentRange.total))
        guard data.count == expectedCount,
              contentRange.end == Int64(expectedCount - 1),
              !WebMediaDownloader.isInvalidMediaPayloadHeader(data.prefix(512)) else { return }
        let mime = http.mimeType ?? inferredMIME(for: remoteURL)
        guard !isBlockedCacheMIME(mime) else { return }
        let opening = Opening(data: data, totalLength: contentRange.total, mime: mime, pathGeneration: pathGenBefore)
        runtimeState.storeOpening(opening, forKey: key, limit: 24)
    }

    nonisolated static func dropOpenings() { runtimeState.dropOpenings() }

    nonisolated static func isBlockedCacheMIME(_ mime: String) -> Bool {
        let lower = mime.lowercased()
        return lower.hasPrefix("text/")
            || lower.contains("html")
            || lower.contains("json")
            || lower.contains("xml")
            || lower.contains("mpegurl")
            || lower.contains("yt-ump")
            || lower.contains("sabr")
    }

    nonisolated static func parseContentRange(_ value: String?) -> (start: Int64, end: Int64, total: Int64)? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        guard lower.hasPrefix("bytes ") else { return nil }
        let spec = lower.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let splitSlash = spec.split(separator: "/")
        guard splitSlash.count == 2,
              let total = Int64(splitSlash[1]), total > 0 else { return nil }
        let rangeParts = splitSlash[0].split(separator: "-")
        guard rangeParts.count == 2,
              let start = Int64(rangeParts[0]),
              let end = Int64(rangeParts[1]),
              start >= 0, end >= start, end < total else { return nil }
        return (start, end, total)
    }

    nonisolated static func totalLength(inContentRange value: String?) -> Int64? {
        guard let last = value?.split(separator: "/").last, let total = Int64(last), total > 0 else { return nil }
        return total
    }

    /// Splits what the player asked for into the part that's in memory and where the network has to take over.
    nonisolated static func split(start: Int64, end: Int64, opening: Int64) -> (ready: Range<Int64>, restFrom: Int64?)? {
        guard start < opening, start <= end else { return nil }
        return (start..<min(opening, end + 1), end >= opening ? opening : nil)
    }

    /// Answers from the opening in memory. Returns the byte offset where the network has to take over, or nil when nothing more is needed.
    nonisolated private static func answer(
        from opening: Opening, range: (start: Int64, end: Int64), isWholeFile: Bool, on connection: NWConnection
    ) -> (handled: Bool, restFrom: Int64?) {
        guard let parts = split(start: range.start, end: range.end, opening: Int64(opening.data.count)) else {
            return (false, nil)
        }
        var header = "HTTP/1.1 \(isWholeFile ? "200 OK" : "206 Partial Content")\r\nContent-Type: \(opening.mime)\r\n"
        header += "Content-Length: \(range.end - range.start + 1)\r\nAccept-Ranges: bytes\r\n"
        if !isWholeFile { header += "Content-Range: bytes \(range.start)-\(range.end)/\(opening.totalLength)\r\n" }
        header += "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(opening.data[Int(parts.ready.lowerBound)..<Int(parts.ready.upperBound)])
        guard let restFrom = parts.restFrom else {
            connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
            return (true, nil)
        }
        connection.send(content: payload, completion: .idempotent)
        return (true, restFrom)
    }

    nonisolated static var proxyCacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("ProxyMediaCache", isDirectory: true)
    }

    private init() {
        try? FileManager.default.createDirectory(at: Self.proxyCacheDirectory, withIntermediateDirectories: true)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            Self.dropOpenings()
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.consecutiveRestartAttempts = 0
                if self.port == nil {
                    self.start()
                }
            }
        }
        networkPathObserver = NotificationCenter.default.addObserver(
            forName: NetworkStatus.pathDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Self.dropOpenings()
        }
        refreshCacheSize()
    }

    private func resumeReadyContinuations(with port: UInt16?) {
        guard !readyContinuations.isEmpty else { return }
        let pending = readyContinuations
        readyContinuations.removeAll()
        for continuation in pending.values {
            continuation.resume(returning: port)
        }
    }

    func ensureStarted(timeoutMs: Int = 500) async -> UInt16? {
        if let activePort = Self.currentPort ?? port {
            return activePort
        }
        start()
        if let activePort = Self.currentPort ?? port {
            return activePort
        }
        guard timeoutMs > 0 else { return nil }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let activePort = Self.currentPort ?? self.port {
                    continuation.resume(returning: activePort)
                    return
                }
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                self.readyContinuations[waiterID] = continuation
                let timeoutNs = UInt64(timeoutMs) * 1_000_000
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: timeoutNs)
                    guard let self, let pending = self.readyContinuations.removeValue(forKey: waiterID) else { return }
                    pending.resume(returning: Self.currentPort ?? self.port)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let pending = self.readyContinuations.removeValue(forKey: waiterID) else { return }
                pending.resume(returning: Self.currentPort ?? self.port)
            }
        }
    }

    private static func makeLoopbackListener(preferredPort: UInt16?) throws -> NWListener {
        if let preferredPort, let nwPort = NWEndpoint.Port(rawValue: preferredPort) {
            let preferredParams = NWParameters.tcp
            preferredParams.allowLocalEndpointReuse = true
            preferredParams.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
            if let reused = try? NWListener(using: preferredParams) {
                return reused
            }
        }
        let fallbackParams = NWParameters.tcp
        fallbackParams.allowLocalEndpointReuse = true
        fallbackParams.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        return try NWListener(using: fallbackParams)
    }

    func start() {
        startListener(resetRestartAttempts: true)
    }

    private func startListener(resetRestartAttempts: Bool) {
        if resetRestartAttempts {
            consecutiveRestartAttempts = 0
        }
        // If an existing listener is wedged in `.waiting` (port == nil) after background suspension, tear it down first.
        if let existing = listener, port == nil {
            switch existing.state {
            case .setup, .ready:
                return // On its way.
            default:
                existing.cancel()
                listener = nil
            }
        }
        guard listener == nil else { return }
        pendingRestartTask?.cancel()
        pendingRestartTask = nil
        do {
            let newListener = try Self.makeLoopbackListener(preferredPort: lastBoundPort)
            let owner = ObjectIdentifier(newListener)
            newListener.newConnectionHandler = { connection in
                Self.handle(connection: connection)
            }
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                switch state {
                case .ready:
                    if let actualPort = newListener?.port?.rawValue {
                        Self.runtimeState.setPort(actualPort, owner: owner)
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.port = actualPort
                            self.lastBoundPort = actualPort
                            self.consecutiveRestartAttempts = 0
                            self.resumeReadyContinuations(with: actualPort)
                        }
                    }
                case .waiting:
                    Self.runtimeState.clearPort(owner: owner)
                    Task { @MainActor [weak self, weak newListener] in
                        guard let self, self.listener === newListener else { return }
                        self.port = nil
                        self.scheduleRestartIfNeeded()
                    }
                case .failed, .cancelled:
                    Self.runtimeState.clearPort(owner: owner)
                    Task { @MainActor [weak self, weak newListener] in
                        guard let self else { return }
                        if self.listener === newListener {
                            self.listener = nil
                            self.port = nil
                            if case .failed = state {
                                self.lastBoundPort = nil
                                self.scheduleRestartIfNeeded()
                            }
                        }
                    }
                default:
                    break
                }
            }
            newListener.start(queue: DispatchQueue.global(qos: .userInitiated))
            listener = newListener
        } catch {
            print("Proxy listener error: \(error)")
        }
    }

    private func scheduleRestartIfNeeded() {
        guard MediaManager.shared.isPlaybackTransitioningOrInterrupted else { return }
        guard consecutiveRestartAttempts < 3 else { return }
        consecutiveRestartAttempts += 1
        pendingRestartTask?.cancel()
        let attempt = consecutiveRestartAttempts
        pendingRestartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(attempt) * 300_000_000)
            guard !Task.isCancelled, let self else { return }
            self.listener?.cancel()
            self.listener = nil
            self.port = nil
            self.startListener(resetRestartAttempts: false)
        }
    }

    nonisolated static func sanitizedRequestHeaders(
        _ headers: [String: String]?,
        userAgentFallback: String = WebMediaDownloader.browserUserAgent
    ) -> [String: String] {
        let preferredNames: [String: String] = [
            "user-agent": "User-Agent",
            "referer": "Referer",
            "origin": "Origin",
            "cookie": "Cookie",
            "accept": "Accept"
        ]
        var sanitized: [String: String] = [:]
        if let headers {
            // Process sorted keys so canonical-cased keys deterministically win if duplicates exist.
            for rawKey in headers.keys.sorted() {
                guard let rawVal = headers[rawKey] else { continue }
                let trimmedKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
                let val = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedKey.isEmpty, !val.isEmpty else { continue }
                let lower = trimmedKey.lowercased()
                let canonical = preferredNames[lower] ?? trimmedKey
                if sanitized[canonical] == nil || trimmedKey == canonical {
                    sanitized[canonical] = val
                }
            }
        }
        if sanitized["User-Agent"] == nil {
            sanitized["User-Agent"] = userAgentFallback
        }
        let effectiveUA = sanitized["User-Agent"] ?? userAgentFallback
        // Native YouTube Android/iOS InnerTube CDN URLs reject browser Cookie/Referer/Origin headers with 403.
        if effectiveUA.hasPrefix("com.google.") {
            sanitized.removeValue(forKey: "Cookie")
            sanitized.removeValue(forKey: "Referer")
            sanitized.removeValue(forKey: "Origin")
        }
        if sanitized["Accept"] == nil {
            sanitized["Accept"] = "*/*"
        }
        return sanitized
    }

    nonisolated static func httpStatusLine(for statusCode: Int) -> String {
        switch statusCode {
        case 206: return "206 Partial Content"
        case 200...299: return "\(statusCode) OK"
        default:
            let reason = HTTPURLResponse.localizedString(forStatusCode: statusCode)
            let cleanReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleanReason.isEmpty ? "\(statusCode)" : "\(statusCode) \(cleanReason)"
        }
    }

    nonisolated static func proxiedURL(for remoteURL: URL, headers: [String: String]? = nil) -> URL {
        let sanitized = sanitizedRequestHeaders(headers)
        if !sanitized.isEmpty {
            let key = cacheKey(for: remoteURL.absoluteString)
            runtimeState.setHeaders(sanitized, forKey: key)
        }
        guard let port = runtimeState.getPort() else {
            Task { @MainActor in LocalMediaCacheProxy.shared.start() }
            return remoteURL
        }
        guard var comps = URLComponents(string: "http://127.0.0.1:\(port)/proxy") else {
            return remoteURL
        }
        comps.queryItems = [URLQueryItem(name: "url", value: remoteURL.absoluteString)]
        return comps.url ?? remoteURL
    }

    nonisolated func proxiedURL(for remoteURL: URL, headers: [String: String]? = nil) -> URL {
        Self.proxiedURL(for: remoteURL, headers: headers)
    }

    nonisolated static func cachedDataURL(for remoteURL: URL) -> URL? {
        cachedMetadata(for: remoteURL)?.dataURL
    }

    nonisolated static func upstreamFailureStatus(for remoteURL: URL) -> Int? {
        let key = cacheKey(for: remoteURL.absoluteString)
        return runtimeState.upstreamFailureStatus(forKey: key)
    }

    nonisolated static func clearUpstreamFailure(for remoteURL: URL) {
        let key = cacheKey(for: remoteURL.absoluteString)
        runtimeState.clearUpstreamFailure(forKey: key)
    }

    nonisolated static func recordUpstreamFailure(statusCode: Int, forKey key: String) {
        runtimeState.recordUpstreamFailure(statusCode: statusCode, forKey: key)
    }

    nonisolated static func removeCachedEntry(for remoteURL: URL) {
        let key = cacheKey(for: remoteURL.absoluteString)
        if runtimeState.getActivePlaybackKey() == key {
            return
        }
        let bin = proxyCacheDirectory.appendingPathComponent("\(key).bin")
        let meta = proxyCacheDirectory.appendingPathComponent("\(key).meta")
        try? FileManager.default.removeItem(at: bin)
        try? FileManager.default.removeItem(at: meta)
        runtimeState.removeCachedEntry(forKey: key)
    }

    nonisolated fileprivate static func recordCommittedCacheEntry(key: String, size: Int64, mime: String) {
        runtimeState.setCachedEntry(forKey: key, size: size, mime: mime)
        let currentTotal = runtimeState.currentCachedBytes()
        if currentTotal > diskCacheCapBytes {
            DispatchQueue.global(qos: .utility).async {
                enforceDiskCacheCap()
                let updatedTotal = runtimeState.currentCachedBytes()
                Task { @MainActor in LocalMediaCacheProxy.shared.cachedBytes = updatedTotal }
            }
        } else {
            Task { @MainActor in LocalMediaCacheProxy.shared.cachedBytes = currentTotal }
        }
    }

    nonisolated static func cachedMetadata(for remoteURL: URL) -> (dataURL: URL, mimeType: String?)? {
        let key = cacheKey(for: remoteURL.absoluteString)
        let bin = proxyCacheDirectory.appendingPathComponent("\(key).bin")
        let meta = proxyCacheDirectory.appendingPathComponent("\(key).meta")
        guard FileManager.default.fileExists(atPath: bin.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: bin.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size >= 2048 else {
            if FileManager.default.fileExists(atPath: bin.path) {
                try? FileManager.default.removeItem(at: bin)
                try? FileManager.default.removeItem(at: meta)
                runtimeState.removeCachedEntry(forKey: key)
            }
            return nil
        }
        if let fh = try? FileHandle(forReadingFrom: bin),
           let head = try? fh.read(upToCount: 512) {
            try? fh.close()
            if WebMediaDownloader.isInvalidMediaPayloadHeader(head) {
                try? FileManager.default.removeItem(at: bin)
                try? FileManager.default.removeItem(at: meta)
                runtimeState.removeCachedEntry(forKey: key)
                return nil
            }
        }
        let savedMime = (try? String(contentsOf: meta, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let lowerMime = savedMime?.lowercased(),
           lowerMime.hasPrefix("text/") || lowerMime.contains("html") || lowerMime.contains("json") || lowerMime.contains("xml") || lowerMime.contains("mpegurl") || lowerMime.contains("sabr") || lowerMime.contains("yt-ump") {
            try? FileManager.default.removeItem(at: bin)
            try? FileManager.default.removeItem(at: meta)
            runtimeState.removeCachedEntry(forKey: key)
            return nil
        }
        return (bin, savedMime?.isEmpty == false ? savedMime : nil)
    }

    func refreshCacheSize() {
        let dir = Self.proxyCacheDirectory
        Task.detached(priority: .utility) {
            let genBefore = Self.runtimeState.currentIndexGeneration()
            var total: Int64 = 0
            var index: [String: (size: Int64, mime: String)] = [:]
            if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                for file in files {
                    let sz = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    total += sz
                    if file.pathExtension == "bin", sz >= 2048 {
                        let key = file.deletingPathExtension().lastPathComponent
                        let metaURL = dir.appendingPathComponent("\(key).meta")
                        let savedMime = (try? String(contentsOf: metaURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let mime = (savedMime?.isEmpty == false ? savedMime! : "video/mp4")
                        if !Self.isBlockedCacheMIME(mime) {
                            index[key] = (size: sz, mime: mime)
                        }
                    }
                }
            }
            let finalTotal = Self.runtimeState.replaceDiskCacheIndex(
                index,
                totalBytes: total,
                expectedGeneration: genBefore
            )
            await MainActor.run { [weak self] in
                self?.cachedBytes = finalTotal
            }
        }
    }

    nonisolated static func removeOpening(forKey key: String) {
        runtimeState.removeOpening(forKey: key)
    }

    func clearCache() {
        let fm = FileManager.default
        let dir = Self.proxyCacheDirectory
        let activeKey = Self.runtimeState.getActivePlaybackKey()
        var preservedBytes: Int64 = 0
        if let files = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for file in files {
                if let activeKey,
                   file.deletingPathExtension().lastPathComponent == activeKey,
                   (file.pathExtension == "bin" || file.pathExtension == "meta") {
                    preservedBytes += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    continue
                }
                try? fm.removeItem(at: file)
            }
        }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        Self.runtimeState.clearHeaders(preservingKey: activeKey)
        Self.runtimeState.dropOpenings(preservingKey: activeKey)
        Self.runtimeState.clearDiskCacheIndex(preservingKey: activeKey)
        cachedBytes = preservedBytes
    }

    nonisolated static func cacheKey(for urlString: String) -> String {
        let digest = SHA256.hash(data: Data(urlString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func storedHeaders(for key: String) -> [String: String] {
        runtimeState.headers(forKey: key)
    }

    nonisolated private static func readHTTPRequestHeader(
        from connection: NWConnection,
        accumulated: Data = Data(),
        completion: @escaping (String?) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { data, _, isComplete, error in
            if let error {
                _ = error
                completion(nil)
                return
            }
            var buffer = accumulated
            if let data {
                buffer.append(data)
            }
            if let sep = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let headerText = String(data: buffer[..<sep.lowerBound], encoding: .utf8)
                completion(headerText)
                return
            }
            if isComplete || buffer.count > 128_000 {
                completion(String(data: buffer, encoding: .utf8))
                return
            }
            readHTTPRequestHeader(from: connection, accumulated: buffer, completion: completion)
        }
    }

    nonisolated private static func handle(connection: NWConnection) {
        connection.start(queue: DispatchQueue.global(qos: .userInitiated))
        readHTTPRequestHeader(from: connection) { reqText in
            guard let reqText,
                  let firstLine = reqText.components(separatedBy: "\r\n").first else {
                connection.cancel()
                return
            }

            let parts = firstLine.split(separator: " ")
            guard parts.count >= 2,
                  let comps = URLComponents(string: "http://localhost\(parts[1])"),
                  let targetStr = comps.queryItems?.first(where: { $0.name == "url" })?.value,
                  let targetURL = URL(string: targetStr) else {
                sendSimpleResponse(connection: connection, status: "400 Bad Request", body: Data("Invalid proxy request".utf8))
                return
            }

            let method = String(parts[0]).uppercased()
            let key = cacheKey(for: targetURL.absoluteString)
            let cacheBin = proxyCacheDirectory.appendingPathComponent("\(key).bin")
            let cacheMeta = proxyCacheDirectory.appendingPathComponent("\(key).meta")

            let rangeHeader = reqText
                .components(separatedBy: "\r\n")
                .first(where: { $0.lowercased().hasPrefix("range:") })?
                .dropFirst(6)
                .trimmingCharacters(in: .whitespaces)

            if targetURL.scheme == JamSongServer.scheme {
                JamSongServer.answer(targetURL, range: rangeHeader, isHead: method == "HEAD", on: connection)
                return
            }

            // Serve from complete disk cache using the in-memory index (avoids per-range filesystem metadata & mtime writes).
            var indexedCacheEntry = runtimeState.cachedEntry(forKey: key)
            if indexedCacheEntry == nil && !runtimeState.isDiskCacheIndexLoaded() {
                if FileManager.default.fileExists(atPath: cacheBin.path),
                   let attrs = try? FileManager.default.attributesOfItem(atPath: cacheBin.path),
                   let totalSize = (attrs[.size] as? NSNumber)?.int64Value,
                   totalSize >= 2048 {
                    let savedMime = (try? String(contentsOf: cacheMeta, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let lowerSaved = savedMime?.lowercased(), isBlockedCacheMIME(lowerSaved) {
                        try? FileManager.default.removeItem(at: cacheBin)
                        try? FileManager.default.removeItem(at: cacheMeta)
                    } else {
                        let mime = (savedMime?.isEmpty == false ? savedMime! : inferredMIME(for: targetURL))
                        runtimeState.setCachedEntry(forKey: key, size: totalSize, mime: mime)
                        indexedCacheEntry = (totalSize, mime)
                    }
                } else if FileManager.default.fileExists(atPath: cacheBin.path) {
                    try? FileManager.default.removeItem(at: cacheBin)
                    try? FileManager.default.removeItem(at: cacheMeta)
                }
            }

            if let cachedEntry = indexedCacheEntry {
                let totalSize = cachedEntry.size
                let mime = cachedEntry.mime.isEmpty ? inferredMIME(for: targetURL) : cachedEntry.mime
                if runtimeState.markMtimeTouchedIfNeeded(forKey: key) {
                    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cacheBin.path)
                }

                if method == "HEAD" {
                    if FileManager.default.fileExists(atPath: cacheBin.path) {
                        sendHeaderOnly(
                            connection: connection,
                            status: "200 OK",
                            contentType: mime,
                            contentLength: totalSize,
                            extraHeaders: ["Accept-Ranges": "bytes"]
                        )
                        return
                    } else {
                        runtimeState.removeCachedEntry(forKey: key)
                    }
                } else if let rangeHeader {
                    guard let slice = parseByteRange(rangeHeader, totalLength: totalSize) else {
                        sendHeaderOnly(
                            connection: connection,
                            status: "416 Range Not Satisfiable",
                            contentType: "text/plain",
                            contentLength: 0,
                            extraHeaders: ["Content-Range": "bytes */\(totalSize)", "Accept-Ranges": "bytes"]
                        )
                        return
                    }
                    if let fh = try? FileHandle(forReadingFrom: cacheBin) {
                        let count = slice.end - slice.start + 1
                        if count <= 262_144 {
                            defer { try? fh.close() }
                            try? fh.seek(toOffset: UInt64(slice.start))
                            let bodyData = (try? fh.read(upToCount: Int(count))) ?? Data()
                            guard !bodyData.isEmpty else {
                                sendHeaderOnly(
                                    connection: connection,
                                    status: "416 Range Not Satisfiable",
                                    contentType: "text/plain",
                                    contentLength: 0,
                                    extraHeaders: ["Content-Range": "bytes */\(totalSize)", "Accept-Ranges": "bytes"]
                                )
                                return
                            }
                            sendHTTP(
                                connection: connection,
                                status: "206 Partial Content",
                                contentType: mime,
                                body: bodyData,
                                extraHeaders: [
                                    "Content-Range": "bytes \(slice.start)-\(slice.start + Int64(bodyData.count) - 1)/\(totalSize)",
                                    "Accept-Ranges": "bytes"
                                ]
                            )
                            return
                        }
                        streamFileRange(
                            handle: fh,
                            startOffset: slice.start,
                            length: count,
                            connection: connection,
                            status: "206 Partial Content",
                            contentType: mime,
                            extraHeaders: [
                                "Content-Range": "bytes \(slice.start)-\(slice.end)/\(totalSize)",
                                "Accept-Ranges": "bytes"
                            ]
                        )
                        return
                    } else {
                        runtimeState.removeCachedEntry(forKey: key)
                    }
                } else if let fh = try? FileHandle(forReadingFrom: cacheBin) {
                    streamFileRange(
                        handle: fh,
                        startOffset: 0,
                        length: totalSize,
                        connection: connection,
                        status: "200 OK",
                        contentType: mime,
                        extraHeaders: ["Accept-Ranges": "bytes"]
                    )
                    return
                } else {
                    runtimeState.removeCachedEntry(forKey: key)
                }
            }

            var upstreamRange = rangeHeader
            var startedFromOpening = false
            var expectedContinuationStart: Int64?
            var expectedContinuationEnd: Int64?
            var openingTotalLength: Int64?
            var openingForCache: Opening?
            if method != "HEAD", let opening = runtimeState.opening(forKey: key) {
                if !YouTubeStreamResolver.isStreamURLUnexpired(targetURL)
                    || opening.pathGeneration != NetworkStatus.shared.pathGeneration {
                    runtimeState.removeOpening(forKey: key)
                } else {
                    let range = rangeHeader.map { parseByteRange($0, totalLength: opening.totalLength) }
                        ?? (start: 0, end: opening.totalLength - 1)
                    if let range {
                        let served = answer(from: opening, range: range, isWholeFile: rangeHeader == nil, on: connection)
                        if served.handled {
                            guard let restFrom = served.restFrom else { return }
                            upstreamRange = "bytes=\(restFrom)-\(range.end)"
                            startedFromOpening = true
                            expectedContinuationStart = restFrom
                            expectedContinuationEnd = range.end
                            openingTotalLength = opening.totalLength
                            if range.start == 0 && range.end == opening.totalLength - 1 {
                                openingForCache = opening
                            }
                        }
                    }
                }
            }

            var request = URLRequest(url: targetURL)
            request.httpMethod = method == "HEAD" ? "HEAD" : "GET"
            let extra = sanitizedRequestHeaders(storedHeaders(for: key))
            for (hKey, hVal) in extra {
                request.setValue(hVal, forHTTPHeaderField: hKey)
            }
            if let upstreamRange {
                request.setValue(upstreamRange, forHTTPHeaderField: "Range")
            }

            if method == "HEAD" {
                upstreamSession.dataTask(with: request) { _, response, error in
                    guard let httpResp = response as? HTTPURLResponse, error == nil else {
                        sendSimpleResponse(connection: connection, status: "502 Bad Gateway", body: Data())
                        return
                    }
                    if httpResp.statusCode < 400 {
                        runtimeState.clearUpstreamFailure(forKey: key)
                    }
                    let mime = httpResp.mimeType ?? inferredMIME(for: targetURL)
                    sendHeaderOnly(
                        connection: connection,
                        status: httpStatusLine(for: httpResp.statusCode),
                        contentType: mime,
                        contentLength: httpResp.expectedContentLength >= 0 ? httpResp.expectedContentLength : nil,
                        extraHeaders: ["Accept-Ranges": httpResp.value(forHTTPHeaderField: "Accept-Ranges") ?? "bytes"]
                    )
                }.resume()
                return
            }

            let task = upstreamSession.dataTask(with: request)
            let context = ProxyStreamContext(
                connection: connection,
                targetURL: targetURL,
                cacheKey: key,
                cacheBin: cacheBin,
                cacheMeta: cacheMeta,
                dataTask: task
            )
            context.didSendHeader = startedFromOpening
            context.expectedContinuationStart = expectedContinuationStart
            context.expectedContinuationEnd = expectedContinuationEnd
            context.openingTotalLength = openingTotalLength
            if !startedFromOpening, let rangeHeader {
                context.requestedRangeStart = parseRequestedRangeStart(rangeHeader)
            }
            if let openingForCache {
                context.seedOpeningCacheIfEligible(openingForCache)
            }
            upstreamRelay.register(task: task, context: context)
            connection.stateUpdateHandler = { [weak context] state in
                switch state {
                case .cancelled, .failed:
                    context?.playerDidLeave()
                default:
                    break
                }
            }
            noticeWhenPlayerLeaves(connection, context: context)
            task.resume()
        }
    }

    /// A closed connection is only reported to someone who is reading from it. Without this, a skipped song keeps its
    /// download slot until the internet answers, and a few quick skips leave the next song waiting for a free one.
    nonisolated private static func noticeWhenPlayerLeaves(_ connection: NWConnection, context: ProxyStreamContext) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { [weak context] _, _, isComplete, error in
            guard let context else { return }
            if error != nil || isComplete {
                context.playerDidLeave()
            } else {
                noticeWhenPlayerLeaves(connection, context: context)
            }
        }
    }

    nonisolated static func parseRequestedRangeStart(_ header: String) -> Int64? {
        let lower = header.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard lower.hasPrefix("bytes=") else { return nil }
        let spec = String(lower.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, let start = Int64(parts[0]), start >= 0 else { return nil }
        return start
    }

    nonisolated static func isCompleteRangeFromZero(statusCode: Int, contentRange: String?) -> Bool {
        guard statusCode == 206, let contentRange else { return false }
        let cleaned = contentRange.replacingOccurrences(of: "bytes ", with: "")
        let splitSlash = cleaned.split(separator: "/")
        guard splitSlash.count == 2,
              let total = Int64(splitSlash[1]),
              let rangePart = splitSlash.first?.split(separator: "-"),
              rangePart.count == 2,
              let start = Int64(rangePart[0]),
              let end = Int64(rangePart[1]) else {
            return false
        }
        return start == 0 && (end + 1) == total
    }

    nonisolated private static func streamFileRange(
        handle: FileHandle,
        startOffset: Int64,
        length: Int64,
        connection: NWConnection,
        status: String,
        contentType: String,
        extraHeaders: [String: String]
    ) {
        let queue = DispatchQueue(label: "com.personal.musicplayer.proxy.filestream", qos: .userInitiated)
        queue.async {
            do {
                try handle.seek(toOffset: UInt64(max(0, startOffset)))
            } catch {
                try? handle.close()
                sendSimpleResponse(connection: connection, status: "500 Internal Server Error", body: Data())
                return
            }

            var header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(length)\r\nConnection: close\r\n"
            for (k, v) in extraHeaders {
                header += "\(k): \(v)\r\n"
            }
            header += "\r\n"

            final class PumpState: @unchecked Sendable {
                let handle: FileHandle
                var remaining: Int64
                var cancelled = false
                init(handle: FileHandle, remaining: Int64) {
                    self.handle = handle
                    self.remaining = remaining
                }
            }
            let pump = PumpState(handle: handle, remaining: length)
            connection.stateUpdateHandler = { state in
                switch state {
                case .cancelled, .failed:
                    queue.async { pump.cancelled = true }
                default:
                    break
                }
            }

            @Sendable
            func sendNextChunk() {
                queue.async {
                    if pump.cancelled || pump.remaining <= 0 {
                        try? pump.handle.close()
                        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                            connection.cancel()
                        })
                        return
                    }
                    let chunkCount = Int(min(262_144, pump.remaining))
                    let chunk = (try? pump.handle.read(upToCount: chunkCount)) ?? Data()
                    if chunk.isEmpty {
                        try? pump.handle.close()
                        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                            connection.cancel()
                        })
                        return
                    }
                    pump.remaining -= Int64(chunk.count)
                    connection.send(content: chunk, completion: .contentProcessed { error in
                        if error != nil {
                            queue.async { try? pump.handle.close() }
                            connection.cancel()
                            return
                        }
                        sendNextChunk()
                    })
                }
            }

            connection.send(content: Data(header.utf8), completion: .contentProcessed { error in
                if error != nil {
                    queue.async { try? pump.handle.close() }
                    connection.cancel()
                    return
                }
                sendNextChunk()
            })
        }
    }

    nonisolated static func parseByteRange(_ header: String, totalLength: Int64) -> (start: Int64, end: Int64)? {
        let lower = header.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard lower.hasPrefix("bytes=") else { return nil }
        let spec = String(lower.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }

        if parts[0].isEmpty, let suffixLen = Int64(parts[1]), suffixLen > 0 {
            let start = max(0, totalLength - suffixLen)
            return (start, totalLength - 1)
        }
        guard let start = Int64(parts[0]), start >= 0, start < totalLength else { return nil }
        if parts[1].isEmpty {
            return (start, totalLength - 1)
        }
        guard let reqEnd = Int64(parts[1]) else { return nil }
        let end = min(reqEnd, totalLength - 1)
        guard end >= start else { return nil }
        return (start, end)
    }

    nonisolated static func inferredMIME(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "m3u8": return "application/vnd.apple.mpegurl"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "flac": return "audio/flac"
        case "ogg", "opus": return "audio/ogg"
        case "webm": return "video/webm"
        case "mkv": return "video/x-matroska"
        case "avi": return "video/x-msvideo"
        case "mov": return "video/quicktime"
        case "mp4", "m4v": return "video/mp4"
        default: break
        }
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let rawMime = comps.queryItems?.first(where: { $0.name.lowercased() == "mime" })?.value?
               .split(separator: ";").first.map({ String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }),
           rawMime.contains("/") {
            return rawMime
        }
        return "video/mp4"
    }

    nonisolated fileprivate static func sendSimpleResponse(connection: NWConnection, status: String, body: Data) {
        sendHTTP(connection: connection, status: status, contentType: "text/plain", body: body)
    }

    nonisolated private static func sendHeaderOnly(
        connection: NWConnection,
        status: String,
        contentType: String,
        contentLength: Int64?,
        extraHeaders: [String: String] = [:]
    ) {
        var header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\n"
        if let contentLength {
            header += "Content-Length: \(contentLength)\r\n"
        }
        header += "Connection: close\r\n"
        for (k, v) in extraHeaders {
            header += "\(k): \(v)\r\n"
        }
        header += "\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    nonisolated private static func sendHTTP(
        connection: NWConnection,
        status: String,
        contentType: String,
        body: Data,
        extraHeaders: [String: String] = [:]
    ) {
        var header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        for (k, v) in extraHeaders {
            header += "\(k): \(v)\r\n"
        }
        header += "\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

private final class ProxyStreamContext: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.personal.musicplayer.proxy.upstream", qos: .userInitiated)
    let connection: NWConnection
    let targetURL: URL
    let cacheKey: String
    let cacheBin: URL
    let cacheMeta: URL
    weak var dataTask: URLSessionDataTask?

    var didSendHeader = false
    var sentTerminalResponse = false
    var expectedContinuationStart: Int64?
    var expectedContinuationEnd: Int64?
    var openingTotalLength: Int64?
    var requestedRangeStart: Int64?
    var mime = "video/mp4"
    var canCache = false
    var expectedLength: Int64 = -1
    var upstreamExpectedLength: Int64 = -1
    var upstreamReceivedBytes: Int64 = 0
    var tempCacheURL: URL?
    var tempHandle: FileHandle?
    var writtenBytes: Int64 = 0
    private var lastReportedProgressBytes: Int64 = 0
    private var inFlightSendBytes: Int64 = 0
    private var taskSuspendedForBackpressure = false
    private let transferID = UUID()
    private var playerLeft = false
    private var aborted = false
    private static let maxCacheBytes: Int64 = 250 * 1024 * 1024
    private static let progressThrottleBytes: Int64 = 262_144
    private static let backpressureHighWaterBytes: Int64 = 2 * 1024 * 1024
    private static let backpressureLowWaterBytes: Int64 = 512 * 1024

    init(
        connection: NWConnection,
        targetURL: URL,
        cacheKey: String,
        cacheBin: URL,
        cacheMeta: URL,
        dataTask: URLSessionDataTask? = nil
    ) {
        self.connection = connection
        self.targetURL = targetURL
        self.cacheKey = cacheKey
        self.cacheBin = cacheBin
        self.cacheMeta = cacheMeta
        self.dataTask = dataTask
    }

    /// Seeds the temporary disk cache from the in-RAM opening once playback actually starts for a full-file request,
    /// so appending the upstream continuation produces a complete `.bin` cache without a second full download.
    func seedOpeningCacheIfEligible(_ opening: LocalMediaCacheProxy.Opening) {
        let lowerURL = targetURL.absoluteString.lowercased()
        let isRangeFragmentURL = lowerURL.contains("range=") || lowerURL.contains("bytestart=") || lowerURL.contains("byteend=")
        guard !isRangeFragmentURL,
              !LocalMediaCacheProxy.isBlockedCacheMIME(opening.mime),
              opening.totalLength > 0,
              opening.totalLength <= Self.maxCacheBytes,
              !FileManager.default.fileExists(atPath: cacheBin.path) else {
            return
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("proxy_\(UUID().uuidString).tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: tmp) else {
            try? FileManager.default.removeItem(at: tmp)
            return
        }
        do {
            try handle.write(contentsOf: opening.data)
            self.mime = opening.mime
            self.expectedLength = opening.totalLength
            self.tempCacheURL = tmp
            self.tempHandle = handle
            self.writtenBytes = Int64(opening.data.count)
            self.canCache = true
            StreamedCopyTracker.shared.began(self.transferID, key: self.cacheKey, expected: opening.totalLength)
            StreamedCopyTracker.shared.progressed(self.transferID, key: self.cacheKey, written: self.writtenBytes)
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    /// The player closed its connection (it has enough for now, or another song started). The download stops too,
    /// unless the song is being saved: then it carries on, so the save doesn't start over from the beginning.
    func playerDidLeave() {
        queue.async {
            guard !self.playerLeft else { return }
            self.playerLeft = true
            if self.taskSuspendedForBackpressure {
                self.taskSuspendedForBackpressure = false
                self.dataTask?.resume()
            }
            self.stopUnlessSaving()
        }
    }

    private func stopUnlessSaving() {
        // Everything has arrived: let it finish, so the copy is kept.
        if canCache, expectedLength > 0, writtenBytes >= expectedLength { return }
        // Before the answer arrives it isn't known yet whether this download can be saved.
        let canStillBeSaved = canCache || !didSendHeader
        if !canStillBeSaved || !StreamedCopyTracker.shared.isSaveWaiting(key: cacheKey) {
            dataTask?.cancel()
        }
    }

    func handleResponse(_ httpResp: HTTPURLResponse) -> URLSession.ResponseDisposition {
        queue.sync {
            if self.didSendHeader {
                // The opening is already playing. Verify the upstream 206 continues at the exact expected byte offset
                // so misaligned bytes are never spliced into the active audio or disk cache.
                let cr = LocalMediaCacheProxy.parseContentRange(httpResp.value(forHTTPHeaderField: "Content-Range"))
                let expectedStart = self.expectedContinuationStart
                let expectedEnd = self.expectedContinuationEnd
                let expectedTotal = self.openingTotalLength
                let validContinuation: Bool
                if httpResp.statusCode == 206,
                   let cr,
                   let expectedStart,
                   let expectedEnd,
                   cr.start == expectedStart,
                   cr.end >= cr.start,
                   cr.end <= expectedEnd,
                   (expectedTotal == nil || cr.total == expectedTotal) {
                    validContinuation = true
                } else {
                    validContinuation = false
                }
                let respMime = httpResp.mimeType ?? self.mime
                if !validContinuation || LocalMediaCacheProxy.isBlockedCacheMIME(respMime) || httpResp.statusCode >= 400 {
                    self.aborted = true
                    self.discardTempCache()
                    LocalMediaCacheProxy.removeOpening(forKey: self.cacheKey)
                    if httpResp.statusCode != 206 || httpResp.statusCode >= 400 {
                        LocalMediaCacheProxy.recordUpstreamFailure(statusCode: httpResp.statusCode, forKey: self.cacheKey)
                    }
                    self.connection.cancel()
                    return .cancel
                }
                LocalMediaCacheProxy.clearUpstreamFailure(for: self.targetURL)
                if let cr, let expectedEnd, cr.end < expectedEnd {
                    self.expectedContinuationEnd = cr.end
                    self.discardTempCache()
                    let chunkLength = cr.end - cr.start + 1
                    self.upstreamExpectedLength = httpResp.expectedContentLength >= 0
                        ? min(httpResp.expectedContentLength, chunkLength)
                        : chunkLength
                    self.expectedLength = self.upstreamExpectedLength
                } else {
                    self.upstreamExpectedLength = httpResp.expectedContentLength >= 0
                        ? httpResp.expectedContentLength
                        : (cr.map { $0.end - $0.start + 1 } ?? -1)
                }
                return .allow
            }
            // If the client requested `Range: bytes=N-` (N > 0) and upstream ignored Range by returning 200 OK from byte 0,
            // reject cleanly with 502 instead of splicing byte 0 into offset N and corrupting AVPlayer's buffer.
            if let reqStart = self.requestedRangeStart, reqStart > 0, httpResp.statusCode == 200 {
                self.aborted = true
                self.didSendHeader = true
                self.sentTerminalResponse = true
                LocalMediaCacheProxy.recordUpstreamFailure(statusCode: 502, forKey: self.cacheKey)
                LocalMediaCacheProxy.sendSimpleResponse(connection: self.connection, status: "502 Bad Gateway", body: Data())
                return .cancel
            }
            self.didSendHeader = true
            let resolvedMime = httpResp.mimeType ?? LocalMediaCacheProxy.inferredMIME(for: self.targetURL)
            self.mime = resolvedMime
            let contentRange = httpResp.value(forHTTPHeaderField: "Content-Range")
            let isCompleteZero = LocalMediaCacheProxy.isCompleteRangeFromZero(statusCode: httpResp.statusCode, contentRange: contentRange)
            let expected = httpResp.expectedContentLength
            self.expectedLength = expected
            self.upstreamExpectedLength = expected >= 0
                ? expected
                : (LocalMediaCacheProxy.parseContentRange(contentRange).map { $0.end - $0.start + 1 } ?? -1)

            if httpResp.statusCode >= 400 {
                LocalMediaCacheProxy.recordUpstreamFailure(statusCode: httpResp.statusCode, forKey: self.cacheKey)
            } else if (200...299).contains(httpResp.statusCode) {
                LocalMediaCacheProxy.clearUpstreamFailure(for: self.targetURL)
                let lowerURL = self.targetURL.absoluteString.lowercased()
                let isRangeFragmentURL = lowerURL.contains("range=") || lowerURL.contains("bytestart=") || lowerURL.contains("byteend=")
                let isBlockedCacheMIME = LocalMediaCacheProxy.isBlockedCacheMIME(resolvedMime)
                if (httpResp.statusCode == 200 || isCompleteZero),
                   !isRangeFragmentURL,
                   !isBlockedCacheMIME,
                   expected <= Self.maxCacheBytes,
                   !FileManager.default.fileExists(atPath: self.cacheBin.path) {
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("proxy_\(UUID().uuidString).tmp")
                    FileManager.default.createFile(atPath: tmp.path, contents: nil)
                    if let handle = try? FileHandle(forWritingTo: tmp) {
                        self.tempCacheURL = tmp
                        self.tempHandle = handle
                        self.canCache = true
                        StreamedCopyTracker.shared.began(self.transferID, key: self.cacheKey, expected: expected)
                    } else {
                        try? FileManager.default.removeItem(at: tmp)
                    }
                }
            }

            let statusStr = LocalMediaCacheProxy.httpStatusLine(for: httpResp.statusCode)
            var header = "HTTP/1.1 \(statusStr)\r\nContent-Type: \(resolvedMime)\r\n"
            if expected >= 0 {
                header += "Content-Length: \(expected)\r\n"
            }
            header += "Accept-Ranges: bytes\r\n"
            if let cr = contentRange {
                header += "Content-Range: \(cr)\r\n"
            }
            header += "Connection: close\r\n\r\n"
            self.connection.send(content: Data(header.utf8), completion: .idempotent)
            return .allow
        }
    }

    func handleData(_ data: Data) {
        queue.async {
            guard !self.aborted else { return }
            self.upstreamReceivedBytes += Int64(data.count)
            // Send chunk to AVPlayer BEFORE writing to temp disk file so playback is never stalled behind disk I/O.
            if !self.playerLeft {
                let chunkSize = Int64(data.count)
                self.inFlightSendBytes += chunkSize
                if !self.taskSuspendedForBackpressure,
                   self.inFlightSendBytes > Self.backpressureHighWaterBytes,
                   (!self.canCache || !StreamedCopyTracker.shared.isSaveWaiting(key: self.cacheKey)) {
                    self.taskSuspendedForBackpressure = true
                    self.dataTask?.suspend()
                }
                self.connection.send(content: data, completion: .contentProcessed { [weak self] sendError in
                    guard let self else { return }
                    self.queue.async {
                        self.inFlightSendBytes = max(0, self.inFlightSendBytes - chunkSize)
                        if self.taskSuspendedForBackpressure,
                           self.inFlightSendBytes < Self.backpressureLowWaterBytes {
                            self.taskSuspendedForBackpressure = false
                            self.dataTask?.resume()
                        }
                    }
                    if sendError != nil {
                        self.playerDidLeave()
                        self.connection.cancel()
                    }
                })
            }
            if self.canCache, let handle = self.tempHandle {
                if self.writtenBytes + Int64(data.count) <= Self.maxCacheBytes {
                    do {
                        try handle.write(contentsOf: data)
                        self.writtenBytes += Int64(data.count)
                        if self.writtenBytes - self.lastReportedProgressBytes >= Self.progressThrottleBytes
                            || (self.expectedLength > 0 && self.writtenBytes >= self.expectedLength) {
                            self.lastReportedProgressBytes = self.writtenBytes
                            StreamedCopyTracker.shared.progressed(self.transferID, key: self.cacheKey, written: self.writtenBytes)
                        }
                    } catch {
                        self.discardTempCache()
                    }
                } else {
                    self.discardTempCache()
                }
            }
            if self.playerLeft {
                self.stopUnlessSaving()
            }
        }
    }

    func handleCompletion(error: Error?) {
        queue.async {
            defer { StreamedCopyTracker.shared.ended(self.transferID, key: self.cacheKey) }
            let tmp = self.tempCacheURL
            let wasCaching = self.canCache
            let endedShort = (self.upstreamExpectedLength > 0 && self.upstreamReceivedBytes < self.upstreamExpectedLength)
                || (wasCaching && self.expectedLength > 0 && self.writtenBytes < self.expectedLength)
            let expectedFromQuery = WebMediaDownloader.queryContentLength(from: self.targetURL)
            let lengthMatches: Bool = {
                if let clen = expectedFromQuery, clen > 0, self.writtenBytes != clen {
                    return false
                }
                if self.expectedLength > 0 {
                    return self.writtenBytes == self.expectedLength
                }
                // Unknown/chunked upstream Content-Length: only allow commit if container validates cleanly below.
                return self.writtenBytes >= 2048
            }()
            var canCommit = wasCaching && !self.aborted && error == nil && self.writtenBytes >= 2048 && lengthMatches
            try? self.tempHandle?.close()
            self.tempHandle = nil
            self.tempCacheURL = nil
            self.canCache = false

            if canCommit, let tmp {
                if let readFH = try? FileHandle(forReadingFrom: tmp),
                   let head = try? readFH.read(upToCount: 512) {
                    try? readFH.close()
                    if WebMediaDownloader.isInvalidMediaPayloadHeader(head) {
                        canCommit = false
                    }
                } else {
                    canCommit = false
                }
            }
            if canCommit, let tmp {
                let lowerMime = self.mime.lowercased()
                if lowerMime.contains("mp4") || lowerMime.contains("m4a") || lowerMime.contains("quicktime") {
                    if !FFmpegMediaService.isMP4BoxStructureComplete(at: tmp) {
                        canCommit = false
                    }
                } else if self.expectedLength <= 0 {
                    // Chunked/unknown-length non-MP4 stream: verify FFmpeg sees valid complete packets before committing.
                    if FFmpegMediaService.validateDownloadedMedia(at: tmp, expectedDurationSeconds: nil, requireAudio: false, autoRepairInflatedAAC: false) == nil {
                        canCommit = false
                    }
                }
            }

            if canCommit, let tmp {
                try? FileManager.default.createDirectory(at: LocalMediaCacheProxy.proxyCacheDirectory, withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: self.cacheBin.path) {
                    do {
                        // Write .meta BEFORE moving .bin into place so concurrent readers never observe missing MIME.
                        try? self.mime.write(to: self.cacheMeta, atomically: true, encoding: .utf8)
                        try FileManager.default.moveItem(at: tmp, to: self.cacheBin)
                        MediaManager.ensureLockScreenReadableProtection(at: self.cacheBin)
                        LocalMediaCacheProxy.recordCommittedCacheEntry(
                            key: self.cacheKey,
                            size: self.writtenBytes,
                            mime: self.mime
                        )
                    } catch {
                        try? FileManager.default.removeItem(at: tmp)
                    }
                } else {
                    try? FileManager.default.removeItem(at: tmp)
                }
            } else if let tmp {
                try? FileManager.default.removeItem(at: tmp)
            }

            self.taskSuspendedForBackpressure = false
            if self.sentTerminalResponse {
                // Terminal HTTP error response already queued on connection; its contentProcessed handler will cancel.
            } else if !self.didSendHeader {
                // A song that was skipped didn't fail: going back to it has to work.
                if error != nil, !self.playerLeft {
                    LocalMediaCacheProxy.recordUpstreamFailure(statusCode: 502, forKey: self.cacheKey)
                }
                LocalMediaCacheProxy.sendSimpleResponse(connection: self.connection, status: "502 Bad Gateway", body: Data())
            } else if self.aborted || error != nil || endedShort {
                // Do not send `.finalMessage, isComplete: true` on upstream error or short body so AVPlayer retries instead of seeing fake EOF.
                self.connection.cancel()
            } else {
                self.connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    self.connection.cancel()
                })
            }
        }
    }

    private func discardTempCache() {
        canCache = false
        StreamedCopyTracker.shared.ended(transferID, key: cacheKey)
        try? tempHandle?.close()
        tempHandle = nil
        if let tmp = tempCacheURL {
            try? FileManager.default.removeItem(at: tmp)
            tempCacheURL = nil
        }
    }
}

private final class ProxyUpstreamRelay: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var contextsByTaskID: [Int: ProxyStreamContext] = [:]

    func register(task: URLSessionDataTask, context: ProxyStreamContext) {
        lock.lock()
        contextsByTaskID[task.taskIdentifier] = context
        lock.unlock()
    }

    private func context(for taskIdentifier: Int, remove: Bool = false) -> ProxyStreamContext? {
        lock.lock()
        defer { lock.unlock() }
        return remove ? contextsByTaskID.removeValue(forKey: taskIdentifier) : contextsByTaskID[taskIdentifier]
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let httpResp = response as? HTTPURLResponse,
              let ctx = context(for: dataTask.taskIdentifier) else {
            completionHandler(.cancel)
            return
        }
        completionHandler(ctx.handleResponse(httpResp))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        context(for: dataTask.taskIdentifier)?.handleData(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        context(for: task.taskIdentifier, remove: true)?.handleCompletion(error: error)
    }
}