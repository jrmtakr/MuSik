import Foundation

/// Which of the user's own trained models the app should use. A small `current.json` in the model repository names
/// them, so a newer model reaches the phone without rebuilding the app. Written by the "Convert models" workflow.
/// Until it has been read once (or when it can't be), the app keeps using the stock models.
struct ModelCatalog: Codable, Equatable, Sendable {
    struct Lyrics: Codable, Equatable, Sendable {
        /// Folder in the repository holding the WhisperKit model, e.g. "musejrm-lyrics-v59".
        var variant: String
        /// True only for models trained with hints (v57 soup and newer). Older models get worse with them.
        var hints: Bool
    }

    struct PackageFile: Codable, Equatable, Sendable {
        var path: String
        var bytes: Int64
    }

    struct Aligner: Codable, Equatable, Sendable {
        /// e.g. "musejrm-aligner-v56"
        var version: String
        /// Path of the .mlpackage in the repository.
        var package: String
        var files: [PackageFile]
    }

    var lyrics: Lyrics?
    var aligner: Aligner?

    static let repoID = "phantomthief3/musejrm-coreml"
    private static let defaultsKey = "musejrm.modelCatalog.v1"
    private static let store = Store()

    private final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var loaded = false
        private var value: ModelCatalog?

        func get() -> ModelCatalog? {
            lock.lock()
            defer { lock.unlock() }
            if !loaded {
                loaded = true
                value = UserDefaults.standard.data(forKey: ModelCatalog.defaultsKey).flatMap(ModelCatalog.parse)
            }
            return value
        }

        func set(_ catalog: ModelCatalog, data: Data) {
            lock.lock()
            defer { lock.unlock() }
            loaded = true
            value = catalog
            UserDefaults.standard.set(data, forKey: ModelCatalog.defaultsKey)
        }
    }

    static var current: ModelCatalog? { store.get() }

    /// Nil when the data isn't a catalog, or names something that could point outside the model folders.
    static func parse(_ data: Data) -> ModelCatalog? {
        guard let catalog = try? JSONDecoder().decode(ModelCatalog.self, from: data) else { return nil }
        if let lyrics = catalog.lyrics, !isSafeName(lyrics.variant) { return nil }
        if let aligner = catalog.aligner {
            guard isSafeName(aligner.version), isSafePath(aligner.package), !aligner.files.isEmpty,
                  aligner.files.allSatisfy({ isSafePath($0.path) && $0.bytes > 0 }) else { return nil }
        }
        return catalog
    }

    private static func isSafeName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil
    }

    private static func isSafePath(_ path: String) -> Bool {
        let parts = path.components(separatedBy: "/")
        return !parts.isEmpty && parts.allSatisfy(isSafeName)
    }

    // MARK: Access key
    //
    // The model repository is private. The user pastes a read-only Hugging Face key into Settings once; it's kept in
    // the keychain and only ever sent to that repository.

    private static let accessKeyName = "huggingFaceReadKey"

    static var hasAccessKey: Bool { KeychainStore.data(accessKeyName) != nil }

    static var accessKey: String? {
        KeychainStore.data(accessKeyName).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func setAccessKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            KeychainStore.remove(accessKeyName)
        } else {
            KeychainStore.set(Data(trimmed.utf8), for: accessKeyName)
        }
    }

    /// True only for addresses inside the user's own model repository, so the key can't go anywhere else.
    static func needsKey(_ url: URL) -> Bool {
        guard url.scheme == "https", url.host == "huggingface.co" else { return false }
        return url.path.hasPrefix("/\(repoID)/") || url.path.hasPrefix("/api/models/\(repoID)/")
    }

    static func request(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        if needsKey(url), let accessKey {
            request.setValue("Bearer \(accessKey)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// Reads the newest catalog. Keeps the last one when offline. Returns whether it could be read.
    @discardableResult
    static func refresh() async -> Bool {
        guard hasAccessKey, let url = URL(string: "https://huggingface.co/\(repoID)/resolve/main/current.json") else { return false }
        var request = Self.request(for: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 10
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let catalog = parse(data) else { return false }
        guard catalog != current else { return true }
        store.set(catalog, data: data)
        DebugLogBuffer.shared.append("MJRM modelCatalog lyrics=\(catalog.lyrics?.variant ?? "stock") aligner=\(catalog.aligner?.version ?? "stock")")
        return true
    }
}

/// Builds the hint exactly the way the lyrics model was trained (train_lora.py, hint_text / hint_ids):
/// " Artist - Title." followed by the last 2 lyric lines of the 30 seconds before the window, last 120 tokens kept.
/// WhisperKit puts <|startofprev|> in front of it.
enum LyricHint {
    struct Line: Equatable, Sendable {
        let text: String
        let time: Double
    }

    static let maxTokens = 120
    static let lineCount = 2
    static let lookBackSeconds = 30.0

    /// Nil unless both artist and title are known, since the model never saw a hint without them.
    static func header(title: String?, artist: String?) -> String? {
        let title = SongAudioListener.cleanedHintTitle(title)
        let artist = SongAudioListener.cleanedHintArtist(artist)
        guard !title.isEmpty, !artist.isEmpty else { return nil }
        return "\(artist) - \(title)."
    }

    /// The lines that start in the 30 seconds before `windowStart`, at most the last two.
    static func previousLines(_ lines: [Line], before windowStart: Double) -> [String] {
        lines.filter { $0.time < windowStart && $0.time >= windowStart - lookBackSeconds }
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .suffix(lineCount)
    }

    static func text(header: String, previous: [String]) -> String {
        " " + ([header] + previous).joined(separator: " ")
    }

    static func trimmed(_ tokens: [Int]) -> [Int] { Array(tokens.suffix(maxTokens)) }
}
