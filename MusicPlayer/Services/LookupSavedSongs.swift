import Foundation

/// Lookup's "On your phone" section: saved songs that match a search, and whether a saved copy is really the same
/// recording as the official song now online. Artists sometimes replace a song without renaming it.
enum LookupSavedSongs {
    static let maxRows = 3

    // MARK: - Finding saved songs

    struct Candidate: Sendable {
        let path: String
        let title: String
        /// Everything else worth matching: artist, uploader, file name and labels such as "(unreleased)".
        let details: String
        let dateAdded: Date

        init(path: String, title: String, details: String, dateAdded: Date) {
            self.path = path
            self.title = title
            self.details = details
            self.dateAdded = dateAdded
        }

        init(_ item: MediaItem) {
            self.init(
                path: item.relativePath,
                title: item.displayTitle,
                details: ([item.artist, item.uploaderName, item.name].compactMap { $0 } + (item.releaseTags ?? []))
                    .joined(separator: " "),
                dateAdded: item.dateAdded
            )
        }
    }

    struct Match: Equatable, Sendable {
        let path: String
        /// False when the search names only the artist. Those songs would clutter an ordinary artist search.
        let isNamedByTitle: Bool
    }

    /// Saved songs that every word of the search fits, best first.
    static func matches(_ candidates: [Candidate], query: String, limit: Int = 12) -> [Match] {
        let wantedEdits = LookupOtherResultsService.speedEdits(in: query)
        let searchedArtist = LookupOtherResultsService.artistNamed(in: query)
        let queryKey = ArtistDatabase.normalizeLookupKey(query)

        var found: [(match: Match, isExact: Bool, date: Date)] = []
        for candidate in candidates {
            if Task.isCancelled { return [] }
            let text = "\(candidate.title) \(candidate.details)"
            var coverage = LookupOtherResultsService.queryCoverage(query: query, text: text)
            if coverage < 0.999, let searchedArtist, searchedArtist.isMentioned(in: text) {
                coverage = max(coverage, searchedArtist.coverage(in: text))
            }
            guard coverage >= 0.999,
                  wantedEdits.isEmpty || !wantedEdits.isDisjoint(with: LookupOtherResultsService.speedEdits(in: text))
            else { continue }
            let titleKey = ArtistDatabase.normalizeLookupKey(candidate.title)
            found.append((
                Match(
                    path: candidate.path,
                    isNamedByTitle: LookupOtherResultsService.queryCoverage(query: query, text: candidate.title) > 0
                ),
                titleKey == queryKey || titleKey == searchedArtist?.otherWords,
                candidate.dateAdded
            ))
        }
        found.sort { lhs, rhs in
            if lhs.match.isNamedByTitle != rhs.match.isNamedByTitle { return lhs.match.isNamedByTitle }
            if lhs.isExact != rhs.isExact { return lhs.isExact }
            return lhs.date > rhs.date
        }
        return found.prefix(limit).map(\.match)
    }

    /// True when a saved song has the title and artist of an official result, whatever the recording.
    static func sharesName(savedTitle: String, savedArtist: String?, with song: LookupSongMatch) -> Bool {
        guard let savedArtist, !savedArtist.isEmpty else { return false }
        return TrendingArtistsService.lookupCompactCore(savedTitle) == TrendingArtistsService.lookupCompactCore(song.title)
            && ArtistDatabase.areArtistsCompatible(savedArtist, song.artistName)
    }

    // MARK: - Same recording or not

    enum Verdict: Equatable, Sendable {
        case same
        case different
        /// Nothing to compare with. Lookup shows both, so neither version is hidden by mistake.
        case unsure
    }

    /// Different uploads of one recording differ by a few seconds of silence, not more.
    static let maxLengthDifference = 10.0

    /// What can be told without listening. YouTube never swaps the audio of an upload for a new recording, so the
    /// same upload is the same recording. Nil when only the sound can tell.
    static func quickVerdict(
        savedVideoID: String?,
        onlineVideoID: String?,
        savedDuration: Double?,
        onlineDuration: Double?
    ) -> Verdict? {
        if let savedVideoID, let onlineVideoID, !savedVideoID.isEmpty, savedVideoID == onlineVideoID { return .same }
        if let savedDuration, let onlineDuration, savedDuration > 0, onlineDuration > 0,
           abs(savedDuration - onlineDuration) > maxLengthDifference {
            return .different
        }
        return nil
    }

    /// Compares a saved copy with the official song now online. Uses the network, so call it in the background.
    @MainActor
    static func compare(saved: MediaItem, with song: LookupSongMatch) async -> Verdict {
        let key = verdictKey(saved: saved, song: song)
        if let known = knownVerdict(forKey: key) { return known }

        let onlineVideoID: String?
        if let exactUpload = song.exactUpload {
            onlineVideoID = exactUpload.youTubeVideoID
        } else {
            onlineVideoID = await TrendingArtistsService.shared.findAudioUpload(
                title: song.title, artist: song.artistName, expectedDurationSeconds: song.durationSeconds
            )?.videoID
        }
        guard !Task.isCancelled else { return .unsure }

        var verdict = quickVerdict(
            savedVideoID: MediaManager.shared.confirmedVideoID(forPath: saved.relativePath),
            onlineVideoID: onlineVideoID,
            savedDuration: saved.durationSeconds,
            onlineDuration: song.durationSeconds
        )
        if verdict == nil, let sampleURL = song.sampleURL {
            verdict = await compareSound(fileURL: saved.fileURL, sampleURL: sampleURL)
        }
        guard !Task.isCancelled else { return .unsure }
        remember(verdict ?? .unsure, forKey: key)
        return verdict ?? .unsure
    }

    private static func compareSound(fileURL: URL, sampleURL: URL) async -> Verdict? {
        var request = URLRequest(url: sampleURL)
        request.timeoutInterval = 10
        guard let (downloaded, response) = try? await URLSession.shared.download(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        // The decoder picks the format from the file's extension.
        let sampleFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("lookup_sample_\(UUID().uuidString).\(sampleURL.pathExtension)")
        guard (try? FileManager.default.moveItem(at: downloaded, to: sampleFile)) != nil else { return nil }
        return await Task.detached(priority: .utility) { () -> Verdict? in
            defer { try? FileManager.default.removeItem(at: sampleFile) }
            guard let sample = ShazamFingerprintEngine.decodeMono11kSamples(from: sampleFile),
                  let song = ShazamFingerprintEngine.decodeMono11kSamples(from: fileURL),
                  let isSame = RecordingComparison.isSameRecording(sample: sample, song: song) else { return nil }
            return isSame ? .same : .different
        }.value
    }

    // MARK: - Remembered answers

    private static let storageKey = "musicplayer.lookup.recordingComparisons"
    private static let maxRemembered = 500
    @MainActor private static var unsureKeys = Set<String>()

    /// Includes the sample's address, so an official song that gets new audio is compared again.
    static func verdictKey(saved: MediaItem, song: LookupSongMatch) -> String {
        // Deezer signs its addresses, so everything after "?" changes on every search.
        "\(saved.relativePath)|\(saved.fileSize)|\(song.sampleURL?.path ?? song.id)|\(Int(song.durationSeconds ?? 0))"
    }

    @MainActor
    static func knownVerdict(forKey key: String) -> Verdict? {
        if unsureKeys.contains(key) { return .unsure }
        let stored = UserDefaults.standard.dictionary(forKey: storageKey) as? [String: Bool]
        return stored?[key].map { $0 ? .same : .different }
    }

    @MainActor
    private static func remember(_ verdict: Verdict, forKey key: String) {
        // An unclear answer may only be a bad connection, so it is kept until the app restarts and no longer.
        guard verdict != .unsure else {
            unsureKeys.insert(key)
            return
        }
        var stored = (UserDefaults.standard.dictionary(forKey: storageKey) as? [String: Bool]) ?? [:]
        while stored.count >= maxRemembered, let any = stored.keys.first { stored.removeValue(forKey: any) }
        stored[key] = verdict == .same
        UserDefaults.standard.set(stored, forKey: storageKey)
    }
}

/// Tells whether a short official sample was cut from the same recording as a song.
///
/// Two encodes of one recording line up wave for wave once shifted into place. New vocals over the same beat still
/// find that place, because the beat matches, but the waves there differ.
enum RecordingComparison {
    static let sampleRate = 11_025
    /// Aligning needs only the low notes, at an eighth of the rate, which keeps a whole song quick to search.
    private static let coarseStep = 8
    static let secondMatches = 0.8
    static let matchingShareNeeded = 0.9

    /// Both inputs are mono at `sampleRate`. Nil when either is too short or silent to judge.
    static func isSameRecording(sample: [Float], song: [Float]) -> Bool? {
        guard sample.count >= sampleRate * 5, song.count >= sample.count else { return nil }
        guard let offset = bestOffset(of: sample, in: song) else { return nil }

        var judged = 0
        var matching = 0
        for start in stride(from: 0, through: sample.count - sampleRate, by: sampleRate) {
            guard let similarity = bestSimilarity(sample, start, song, start + offset) else { continue }
            judged += 1
            if similarity >= secondMatches { matching += 1 }
        }
        guard judged >= 5 else { return nil }
        return Double(matching) >= Double(judged) * matchingShareNeeded
    }

    /// Stricter check for two whole songs, second by second, so one changed verse or line makes them different.
    /// Uncertain cases count as different. Nil when there's too little sound to judge.
    static func isSameThroughout(_ a: [Float], _ b: [Float]) -> Bool? {
        let sampleLength = min(sampleRate * 30, a.count / 2)
        guard sampleLength >= sampleRate * 5, b.count >= sampleLength else { return nil }
        let sampleStart = (a.count - sampleLength) / 2
        guard let found = bestOffset(of: Array(a[sampleStart..<sampleStart + sampleLength]), in: b) else { return nil }
        let shift = found - sampleStart

        var judged = 0
        for start in stride(from: max(0, -shift), through: min(a.count, b.count - shift) - sampleRate, by: sampleRate) {
            guard let similarity = bestSimilarity(a, start, b, start + shift) else {
                // Quiet in one song only, such as vocals added over a pause.
                if loudness(b, start + shift) > 1e-5 { return false }
                continue
            }
            judged += 1
            if similarity < 0.95 { return false }
        }
        return judged >= 10 ? true : nil
    }

    private static func loudness(_ samples: [Float], _ start: Int) -> Double {
        var energy = 0.0
        for i in start..<start + sampleRate { energy += Double(samples[i] * samples[i]) }
        return energy / Double(sampleRate)
    }

    /// Similarity of one second of audio, from 0 to 1, allowing for the coarse alignment being slightly off.
    private static func bestSimilarity(_ a: [Float], _ aStart: Int, _ b: [Float], _ bStart: Int) -> Double? {
        let count = sampleRate
        var energyA = 0.0
        for i in 0..<count { energyA += Double(a[aStart + i] * a[aStart + i]) }
        guard energyA / Double(count) > 1e-6 else { return nil }

        var best = 0.0
        for shift in -(coarseStep * 2)...(coarseStep * 2) {
            let from = bStart + shift
            guard from >= 0, from + count <= b.count else { continue }
            var dot = 0.0, energyB = 0.0
            for i in 0..<count {
                let x = a[aStart + i], y = b[from + i]
                dot += Double(x * y)
                energyB += Double(y * y)
            }
            guard energyB > 0 else { continue }
            best = max(best, dot / (energyA * energyB).squareRoot())
        }
        return best
    }

    /// Where in the song the sample fits best, in full-rate samples.
    private static func bestOffset(of sample: [Float], in song: [Float]) -> Int? {
        let a = coarse(sample), b = coarse(song)
        guard !a.isEmpty, b.count >= a.count else { return nil }
        var size = 1
        while size < a.count + b.count { size *= 2 }

        var ar = a + [Float](repeating: 0, count: size - a.count), ai = [Float](repeating: 0, count: size)
        var br = b + [Float](repeating: 0, count: size - b.count), bi = [Float](repeating: 0, count: size)
        fourier(&ar, &ai)
        fourier(&br, &bi)
        // conj(A)·B, conjugated so that a second forward transform gives the inverse.
        for i in 0..<size {
            let re = ar[i] * br[i] + ai[i] * bi[i]
            let im = ar[i] * bi[i] - ai[i] * br[i]
            ar[i] = re
            ai[i] = -im
        }
        fourier(&ar, &ai)

        // Divide by how loud the song is there, or the loudest part would always win.
        var energy = [Double](repeating: 0, count: b.count + 1)
        for i in b.indices { energy[i + 1] = energy[i] + Double(b[i] * b[i]) }
        guard energy[b.count] > 0 else { return nil }
        let floor = energy[b.count] / Double(b.count) * Double(a.count) * 0.01
        var best: (score: Double, offset: Int)?
        for offset in 0...(b.count - a.count) {
            let local = max(energy[offset + a.count] - energy[offset], floor)
            let score = Double(ar[offset]) / local.squareRoot()
            if score > (best?.score ?? 0) { best = (score, offset) }
        }
        return best.map { $0.offset * coarseStep }
    }

    private static func coarse(_ samples: [Float]) -> [Float] {
        (0..<samples.count / coarseStep).map { i in
            var sum: Float = 0
            for j in 0..<coarseStep { sum += samples[i * coarseStep + j] }
            return sum
        }
    }

    /// In-place radix-2 Fourier transform; the count must be a power of two.
    private static func fourier(_ re: inout [Float], _ im: inout [Float]) {
        let n = re.count
        var j = 0
        for i in 1..<max(n, 2) where i < n {
            var bit = n >> 1
            while j & bit != 0 {
                j ^= bit
                bit >>= 1
            }
            j ^= bit
            if i < j {
                re.swapAt(i, j)
                im.swapAt(i, j)
            }
        }
        let cosines = (0..<n / 2).map { Float(cos(-2 * Double.pi * Double($0) / Double(n))) }
        let sines = (0..<n / 2).map { Float(sin(-2 * Double.pi * Double($0) / Double(n))) }
        re.withUnsafeMutableBufferPointer { re in
            im.withUnsafeMutableBufferPointer { im in
                var length = 2
                while length <= n {
                    let half = length / 2, step = n / length
                    for start in stride(from: 0, to: n, by: length) {
                        for k in 0..<half {
                            let wr = cosines[k * step], wi = sines[k * step]
                            let p = start + k, q = p + half
                            let tr = re[q] * wr - im[q] * wi
                            let ti = re[q] * wi + im[q] * wr
                            re[q] = re[p] - tr
                            im[q] = im[p] - ti
                            re[p] += tr
                            im[p] += ti
                        }
                    }
                    length *= 2
                }
            }
        }
    }
}
