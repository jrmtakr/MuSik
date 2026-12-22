import Foundation

/// Saved lyrics are filed under a name that includes the song's length in whole seconds. When a repaired song's length
/// changes, its lyrics are copied to the new name so they aren't lost.
enum LyricsLengthMigration {
    static var cacheDirectoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LyricsCache", isDirectory: true)
    }

    /// Runs right away on the main thread, so the copy exists before the lyrics view asks for the new name.
    static func keepLyrics(for item: MediaItem, trueDuration: Double) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { copyLyrics(for: item, trueDuration: trueDuration) }
        } else {
            Task { @MainActor in copyLyrics(for: item, trueDuration: trueDuration) }
        }
    }

    @MainActor
    private static func copyLyrics(for item: MediaItem, trueDuration: Double) {
        func key(_ seconds: Double) -> String {
            var copy = item
            copy.durationSeconds = seconds
            return SyncedLyricsService.shared.cacheKey(for: copy)
        }
        let newKey = key(trueDuration)
        // The rewritten file can round to the neighboring second: keep any lyrics.
        let sameLength = [key(trueDuration - 1), key(trueDuration + 1)]
        // Lyrics found while the song looked twice as long may belong to another version, so only the user's own are kept.
        let doubled = (-2 ... 2).map { key(trueDuration * 2 + Double($0)) }
        copyFirst(from: doubled, to: newKey, customOnly: true, in: cacheDirectoryURL)
        copyFirst(from: sameLength, to: newKey, customOnly: false, in: cacheDirectoryURL)
    }

    static func copyFirst(from oldKeys: [String], to newKey: String, customOnly: Bool, in directory: URL) {
        let destination = directory.appendingPathComponent("\(newKey).json")
        guard !FileManager.default.fileExists(atPath: destination.path) else { return }
        for oldKey in oldKeys where oldKey != newKey {
            let source = directory.appendingPathComponent("\(oldKey).json")
            guard let data = try? Data(contentsOf: source),
                  var lyrics = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            let isCustom = (lyrics["sourceLabel"] as? String)?.localizedCaseInsensitiveContains("Custom") == true
            if customOnly && !isCustom { continue }
            lyrics["cacheKey"] = newKey
            guard let updated = try? JSONSerialization.data(withJSONObject: lyrics) else { continue }
            try? updated.write(to: destination, options: .atomic)
            return
        }
    }
}
