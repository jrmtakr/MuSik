import Foundation

/// Measures how well the models time lyrics, using songs in the library whose published synced lyrics were made for
/// the same recording (LRCLIB's duration matches the file). The published timing is hidden from the models: they
/// get plain lyrics, listen to the song and time it themselves, and each line's start is compared with the published
/// one. Started from the debug page (/debug → "Run lyric accuracy test"); results go to the debug log and
/// /debug/accuracy.txt. Nothing is saved and the library isn't changed.
actor LyricAccuracyTest {
    static let shared = LyricAccuracyTest()

    struct Score: Sendable, Equatable {
        var referenceLines: Int
        var matchedLines: Int
        var withinHalfSecond: Int
        var withinOneSecond: Int
        var medianAbsoluteError: Double?
        /// Positive when lines show late, negative when early.
        var medianSignedError: Double?

        var shareWithinHalfSecond: Double {
            referenceLines == 0 ? 0 : Double(withinHalfSecond) / Double(referenceLines)
        }
    }

    private(set) var isRunning = false
    private var report: [String] = []
    private var runTask: Task<Void, Never>?

    var reportText: String {
        if report.isEmpty {
            return isRunning ? "Lyric accuracy test starting…\n" : "No lyric accuracy test has run yet. Start one from /debug.\n"
        }
        return report.joined(separator: "\n") + "\n" + (isRunning ? "(still running…)\n" : "")
    }

    /// Starts a run over up to `limit` songs; does nothing while one is already running.
    func start(limit: Int = 20) {
        guard !isRunning else { return }
        isRunning = true
        report = []
        runTask = Task.detached(priority: .utility) { [limit] in
            await LyricAccuracyTest.shared.run(limit: limit)
        }
    }

    func stop() {
        runTask?.cancel()
    }

    private func note(_ line: String) {
        report.append(line)
        DebugLogBuffer.shared.append("MJRM accuracy " + line)
    }

    private func run(limit: Int) async {
        defer { isRunning = false; runTask = nil }
        note("started: looking for up to \(limit) songs with published timing for the same recording")
        let candidates = await MainActor.run {
            MediaManager.shared.items.filter { item in
                !item.isVideo && !(item.artist ?? "").trimmingCharacters(in: .whitespaces).isEmpty
                    && (item.durationSeconds ?? 0) > 60
            }
        }
        var scores: [Score] = []
        var untimed = 0
        for item in candidates {
            if Task.isCancelled || scores.count + untimed >= limit { break }
            // Wait for a cool phone, the same as background analysis.
            while ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                if Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: 20_000_000_000)
            }
            guard FileManager.default.fileExists(atPath: item.fileURL.path),
                  let duration = item.durationSeconds,
                  let reference = await Self.publishedTiming(title: item.displayTitle, artist: item.artist ?? "", duration: duration),
                  reference.filter({ !$0.text.isEmpty }).count >= 8 else { continue }

            let started = Date()
            let plain = ResolvedTrackLyrics(
                cacheKey: "accuracy-test|\(item.id.uuidString)",
                trackTitle: item.displayTitle,
                artistName: item.artist ?? "",
                isTimeSynced: false,
                sourceLabel: "Lyrics",
                attributionText: nil,
                syncedOffsetSeconds: 0,
                lines: reference.filter { !$0.text.isEmpty }.map { SyncedLyricLine(startTime: 0, endTime: 0, text: $0.text) }
            )
            let summary = await SongAudioListener.listenWithSummary(
                to: item.fileURL, titleHint: item.displayTitle, artistHint: item.artist, allowModelDownload: false
            )
            if Task.isCancelled { break }
            let timed = await SongAudioListener.autoAlign(
                lyrics: plain, heard: summary.words.isEmpty ? nil : summary.words, fileURL: item.fileURL
            )
            let seconds = Date().timeIntervalSince(started)
            let name = "\(item.artist ?? "") – \(item.displayTitle)"
            guard timed.isTimeSynced else {
                untimed += 1
                note(String(format: "%@: left untimed (heard %ld words) in %.0fs", name, summary.words.count, seconds))
                continue
            }
            let score = Self.score(reference: reference, timed: timed.lines)
            scores.append(score)
            note(String(
                format: "%@: %ld/%ld lines within 0.5s, %ld within 1s, %ld/%ld placed, median error %@ (bias %@) in %.0fs",
                name, score.withinHalfSecond, score.referenceLines, score.withinOneSecond, score.matchedLines,
                score.referenceLines, Self.seconds(score.medianAbsoluteError), Self.seconds(score.medianSignedError), seconds
            ))
        }
        let total = scores.reduce(0) { $0 + $1.referenceLines }
        let half = scores.reduce(0) { $0 + $1.withinHalfSecond }
        let one = scores.reduce(0) { $0 + $1.withinOneSecond }
        let pct = { (n: Int) -> String in total == 0 ? "–" : String(format: "%.0f%%", 100 * Double(n) / Double(total)) }
        note("done: \(scores.count) songs timed, \(untimed) left untimed; lines within 0.5s \(pct(half)), within 1s \(pct(one))"
             + (Task.isCancelled ? " (stopped early)" : ""))
    }

    private static func seconds(_ value: Double?) -> String {
        value.map { String(format: "%+.2fs", $0) } ?? "–"
    }

    // MARK: - Published timing (the answer key)

    /// LRCLIB's synced lyrics for this recording: only returned when its duration is within 2 seconds of the file.
    static func publishedTiming(title: String, artist: String, duration: Double) async -> [SyncedLyricLine]? {
        let song = ArtistDatabase.cleanSongTitleForSearch(rawTitle: title, rawArtistTag: artist).songOnly
        var comps = URLComponents(string: "https://lrclib.net/api/get")
        comps?.queryItems = [
            URLQueryItem(name: "track_name", value: song.isEmpty ? title : song),
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "duration", value: String(Int(duration.rounded())))
        ]
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.setValue("MuseJRM (accuracy test)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let synced = obj["syncedLyrics"] as? String, !synced.isEmpty else { return nil }
        if let published = obj["duration"] as? Double, abs(published - duration) > 2 { return nil }
        let parsed = SyncedLyricsService.parseLRCOrPlain(text: synced, duration: duration)
        return parsed.isSynced ? parsed.lines.filter { !$0.isInstrumentalBreak } : nil
    }

    // MARK: - Scoring

    /// The words of a line for pairing. One-letter pieces are left out so a masked word ("f**k") still pairs with
    /// the written-out one.
    static func matchKey(_ text: String) -> [String] {
        let tokens = text.lowercased()
            .folding(options: .diacriticInsensitive, locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
        let longer = tokens.filter { $0.count > 1 }
        return longer.isEmpty ? tokens : longer
    }

    /// Pairs each published line with the timed line showing the same words, in order (the models may leave lines
    /// out or reword masked words), and compares start times.
    static func score(reference: [SyncedLyricLine], timed: [SyncedLyricLine]) -> Score {
        let refLines = reference.filter { !$0.isInstrumentalBreak && !matchKey($0.text).isEmpty }
        let shown = timed.filter { !$0.isInstrumentalBreak && !matchKey($0.text).isEmpty }
        var errors: [Double] = []
        var next = 0
        for ref in refLines {
            let wanted = Set(matchKey(ref.text))
            var found: Int?
            var j = next
            while j < shown.count && j < next + 4 {
                let have = Set(matchKey(shown[j].text))
                let overlap = Double(wanted.intersection(have).count) / Double(max(wanted.union(have).count, 1))
                if overlap >= 0.6 { found = j; break }
                j += 1
            }
            guard let found else { continue }
            errors.append(shown[found].startTime - ref.startTime)
            next = found + 1
        }
        func median(_ values: [Double]) -> Double? {
            guard !values.isEmpty else { return nil }
            let s = values.sorted()
            return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
        }
        return Score(
            referenceLines: refLines.count,
            matchedLines: errors.count,
            withinHalfSecond: errors.filter { abs($0) <= 0.5 }.count,
            withinOneSecond: errors.filter { abs($0) <= 1.0 }.count,
            medianAbsoluteError: median(errors.map(abs)),
            medianSignedError: median(errors)
        )
    }
}
