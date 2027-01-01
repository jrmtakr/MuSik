import Foundation
import Network

/// Whether the phone is on a metered connection (cellular, or Low Data Mode), so background downloads can stay small
/// and wait for the song that's playing.
final class NetworkStatus: @unchecked Sendable {
    static let shared = NetworkStatus()
    static let didChangeNotification = Notification.Name("musejrm.networkStatusDidChange")
    static let pathDidChangeNotification = Notification.Name("musejrm.networkPathDidChange")

    private static let trackedInterfaceTypes: [NWInterface.InterfaceType] = [
        .wifi, .cellular, .wiredEthernet, .other
    ]

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var metered = false
    private var constrained = false
    private var satisfied = true
    private var hasReceivedInitialPath = false
    private var activeInterfaceTypes: [NWInterface.InterfaceType] = []
    private var generation: UInt64 = 0

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.lock()
            let hadPriorPath = self.hasReceivedInitialPath
            let wasWiFi = self.satisfied && !self.metered && !self.constrained
            let wasSatisfied = self.satisfied
            let previousInterfaceTypes = self.activeInterfaceTypes
            self.hasReceivedInitialPath = true
            self.satisfied = (path.status == .satisfied)
            self.metered = path.isExpensive || path.isConstrained
            self.constrained = path.isConstrained
            let isNowWiFi = self.satisfied && !self.metered && !self.constrained
            let isNowSatisfied = self.satisfied
            let currentInterfaceTypes = Self.trackedInterfaceTypes.filter { path.usesInterfaceType($0) }
            self.activeInterfaceTypes = currentInterfaceTypes
            let interfaceTypesChanged = hadPriorPath && currentInterfaceTypes != previousInterfaceTypes
            let effectivePathChanged = hadPriorPath && (
                isNowWiFi != wasWiFi || isNowSatisfied != wasSatisfied || interfaceTypesChanged
            )
            if effectivePathChanged {
                self.generation &+= 1
            }
            self.lock.unlock()
            if isNowWiFi && !wasWiFi {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
                }
            }
            if effectivePathChanged && isNowSatisfied {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: Self.pathDidChangeNotification, object: nil)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "musejrm.network-status"))
    }

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return satisfied
    }

    /// True on cellular data (or Low Data Mode).
    var isOnCellular: Bool {
        lock.lock()
        defer { lock.unlock() }
        return metered
    }

    /// True when the user enabled iOS Low Data Mode.
    var isConstrained: Bool {
        lock.lock()
        defer { lock.unlock() }
        return constrained
    }

    /// True on unconstrained Wi-Fi (not cellular, not Low Data Mode, and connected).
    var isUnconstrainedWiFi: Bool {
        lock.lock()
        defer { lock.unlock() }
        return satisfied && !metered && !constrained
    }

    /// Increments whenever the active network path changes (used to avoid stale IP-bound stream caches).
    var pathGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    /// The longest a background save waits on cellular so the stream that's playing gets the connection first.
    static let cellularSaveDelaySeconds: UInt64 = 15

    /// Seconds of the playing song that must be loaded before a cellular save starts.
    static let cellularHeadStartSeconds = 20.0

    /// On cellular, waits until the playing stream has a head start (20 s loaded ahead), at most 15 s, then lets the
    /// save begin. It used to always wait the full 15 s, which made saving on cellular much slower than on Wi-Fi.
    @MainActor
    static func waitForPlaybackHeadStart() async {
        let deadline = Date().addingTimeInterval(TimeInterval(cellularSaveDelaySeconds))
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        while Date() < deadline {
            if saveMayStart(bufferedAhead: MediaManager.shared.bufferedAheadSeconds) { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// On Wi-Fi, lets the save begin the moment the song is audible, or after `limit` seconds if it isn't by then.
    @MainActor
    static func waitUntilSongIsPlaying(
        limit: TimeInterval = 2.2,
        position: @MainActor () -> Double = { MediaManager.shared.currentTime }
    ) async {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline, !Task.isCancelled {
            if position() > 0.05 { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    static func saveMayStart(bufferedAhead: Double) -> Bool {
        bufferedAhead >= cellularHeadStartSeconds
    }

    /// The order to try streams in when saving a copy of the song that's playing. On Wi-Fi the playing stream comes
    /// first (the same file, video included). On cellular only audio streams are used, so the
    /// save doesn't fight the playing stream for the connection; a song with no audio stream isn't saved on cellular.
    static func saveOrder<T>(_ streams: [T], playing: Int?, isAudio: (T) -> Bool, cellular: Bool) -> [T] {
        if cellular {
            return streams.filter(isAudio)
        }
        guard let playing, streams.indices.contains(playing) else { return streams }
        var ordered = streams
        let first = ordered.remove(at: playing)
        return [first] + ordered
    }
}
