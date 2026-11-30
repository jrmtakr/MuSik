import Foundation
import Network

/// Whether the phone is on a metered connection (cellular, or Low Data Mode), so background downloads can stay small
/// and wait for the song that's playing.
final class NetworkStatus: @unchecked Sendable {
    static let shared = NetworkStatus()

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var metered = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.lock()
            self.metered = path.isExpensive || path.isConstrained
            self.lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "musejrm.network-status"))
    }

    /// True on cellular data (or Low Data Mode).
    var isOnCellular: Bool {
        lock.lock()
        defer { lock.unlock() }
        return metered
    }

    /// How long a background save waits on cellular so the stream that's playing gets the connection first.
    static let cellularSaveDelaySeconds: UInt64 = 15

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
