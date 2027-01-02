import Foundation

/// A file the app can't afford to lose, such as the playlists. It keeps a spare copy of the last version that could be
/// read, and refuses to save over a file it hasn't managed to read, so a failed load never turns into an empty library.
final class RecordFile<Value: Codable>: @unchecked Sendable {
    enum Loaded {
        /// There's no file yet, as after installing the app.
        case none
        case value(Value)
        /// The file was damaged or gone, and this is the spare copy.
        case spareCopy(Value)
        /// The file is damaged and there's no spare copy. It was set aside, not deleted.
        case lost
        /// The file is there but can't be opened now, for example before the phone's first unlock. Saving is off until
        /// a later `load` works.
        case unavailable
    }

    let url: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let lock = NSLock()
    private var mayOverwrite = false
    private var lastSpareAt: Date?
    private let spareInterval: TimeInterval

    init(
        url: URL, encoder: JSONEncoder = JSONEncoder(), decoder: JSONDecoder = JSONDecoder(),
        spareInterval: TimeInterval = 6 * 3600
    ) {
        self.url = url
        self.encoder = encoder
        self.decoder = decoder
        self.spareInterval = spareInterval
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    var spareURL: URL { url.deletingPathExtension().appendingPathExtension("spare.json") }

    var sizeOnDisk: Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Whether the file was read, or is known not to exist, so that saving can't wipe anything.
    var isLoaded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return mayOverwrite
    }

    func load() -> Loaded {
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        let hasFile = fm.fileExists(atPath: url.path)
        guard hasFile || fm.fileExists(atPath: spareURL.path) else {
            mayOverwrite = true
            return .none
        }
        if hasFile {
            guard let data = try? Data(contentsOf: url) else {
                // Once loaded, the app's own copy is the newest one, so saving can go on.
                return .unavailable
            }
            if let value = try? decoder.decode(Value.self, from: data) {
                mayOverwrite = true
                updateSpare()
                return .value(value)
            }
            let aside = url.deletingPathExtension()
                .appendingPathExtension("damaged-\(Int(Date().timeIntervalSince1970)).json")
            guard (try? fm.moveItem(at: url, to: aside)) != nil else { return .unavailable }
        }
        guard fm.fileExists(atPath: spareURL.path) else {
            mayOverwrite = true
            return .lost
        }
        guard let data = try? Data(contentsOf: spareURL) else { return .unavailable }
        mayOverwrite = true
        guard let value = try? decoder.decode(Value.self, from: data) else { return .lost }
        return .spareCopy(value)
    }

    /// Returns false, and writes nothing, while the file hasn't been read.
    @discardableResult
    func save(_ value: Value) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard mayOverwrite, let data = try? encoder.encode(value) else { return false }
        if lastSpareAt.map({ Date().timeIntervalSince($0) >= spareInterval }) ?? true { updateSpare() }
        return (try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
    }

    /// Copies the file as it is on disk, which is a version that was loaded or saved by the app.
    private func updateSpare() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        let fresh = spareURL.appendingPathExtension("new")
        try? fm.removeItem(at: fresh)
        guard (try? fm.copyItem(at: url, to: fresh)) != nil else { return }
        if fm.fileExists(atPath: spareURL.path) {
            guard (try? fm.replaceItemAt(spareURL, withItemAt: fresh)) != nil else { return }
        } else {
            guard (try? fm.moveItem(at: fresh, to: spareURL)) != nil else { return }
        }
        try? fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: spareURL.path
        )
        lastSpareAt = Date()
    }
}
