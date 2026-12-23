import Foundation

/// Tells whether two saved files are the same recording, so Shuffle All doesn't play one song twice. Artists reuse
/// titles, and an old version saved next to a new one has to keep its own place, so only the sound decides.
enum SavedSongCopies {
    struct Pair {
        let copy: MediaItem
        let kept: MediaItem
    }

    /// Files that could be the same recording as another file in `items`: same title and artist, lengths within 2 s.
    /// Remixes, live takes, sped-up edits and clean versions have other titles, so they never pair up.
    static func lookalikes(
        in items: [MediaItem],
        duration: (MediaItem) -> Double?,
        rank: (MediaItem) -> Int
    ) -> [Pair] {
        let maxLengthGap = 2.0
        typealias Song = (item: MediaItem, seconds: Double)
        var byArtist: [String: [Song]] = [:]
        for item in items {
            guard let artist = item.artist, !ArtistDatabase.isUnknownArtistPlaceholder(artist),
                  let seconds = duration(item), seconds.isFinite, seconds > 0 else { continue }
            let key = ArtistDatabase.normalizeLookupKey(artist)
            if !key.isEmpty { byArtist[key, default: []].append((item, seconds)) }
        }

        var result: [Pair] = []
        for group in byArtist.values where group.count > 1 {
            // Cleaning titles is slow, so only songs with a near-identical length to another one are compared.
            let sorted = group.sorted { $0.seconds < $1.seconds }
            let close = sorted.indices.filter { i in
                (i > 0 && sorted[i].seconds - sorted[i - 1].seconds <= maxLengthGap)
                    || (i + 1 < sorted.count && sorted[i + 1].seconds - sorted[i].seconds <= maxLengthGap)
            }.map { sorted[$0] }

            var keptByTitle: [String: [Song]] = [:]
            for song in close.sorted(by: { rank($0.item) > rank($1.item) }) {
                let core = ArtistDatabase.normalizedMatchCoreTitle(song.item.displayTitle)
                guard !core.isEmpty else { continue }
                let words = ArtistDatabase.normalizeLookupKey(song.item.displayTitle).split(separator: " ")
                let title = words.contains("clean") ? core + "|clean" : core
                if let kept = keptByTitle[title]?.first(where: { abs($0.seconds - song.seconds) <= maxLengthGap }) {
                    result.append(Pair(copy: song.item, kept: kept.item))
                } else {
                    keptByTitle[title, default: []].append(song)
                }
            }
        }
        return result
    }

    // MARK: - Same recording or not

    /// Uses a few seconds of processing for a pair it hasn't compared before. False when it can't tell.
    @MainActor
    static func compare(_ pair: Pair) async -> Bool {
        if let known = knownAnswer(for: pair) { return known }
        let copyURL = pair.copy.fileURL, keptURL = pair.kept.fileURL
        let answer = await Task.detached(priority: .utility) { () -> Bool? in
            guard let copy = ShazamFingerprintEngine.decodeMono11kSamples(from: copyURL),
                  let kept = ShazamFingerprintEngine.decodeMono11kSamples(from: keptURL) else { return nil }
            return RecordingComparison.isSameThroughout(copy, kept)
        }.value
        if let answer { remember(answer, for: pair) }
        return answer ?? false
    }

    private static let storageKey = "musicplayer.savedSongCopies.comparisons"
    private static let maxRemembered = 1000

    /// Includes the file sizes, so a file that was replaced is compared again.
    static func answerKey(for pair: Pair) -> String {
        [pair.copy, pair.kept].map { "\($0.relativePath)|\($0.fileSize)" }.sorted().joined(separator: "||")
    }

    static func knownAnswer(for pair: Pair) -> Bool? {
        (UserDefaults.standard.dictionary(forKey: storageKey) as? [String: Bool])?[answerKey(for: pair)]
    }

    static func remember(_ isSame: Bool, for pair: Pair) {
        var stored = (UserDefaults.standard.dictionary(forKey: storageKey) as? [String: Bool]) ?? [:]
        while stored.count >= maxRemembered, let any = stored.keys.first { stored.removeValue(forKey: any) }
        stored[answerKey(for: pair)] = isSame
        UserDefaults.standard.set(stored, forKey: storageKey)
    }
}
