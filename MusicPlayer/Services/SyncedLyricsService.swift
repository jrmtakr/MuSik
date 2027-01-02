import AVFoundation
import Foundation
import Observation
import os
@preconcurrency import Speech
import UIKit

struct LyricWordTiming: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let text: String
    let startTime: Double
    let endTime: Double
    var hasTrailingSpace: Bool

    enum CodingKeys: String, CodingKey {
        case id, text, startTime, endTime, hasTrailingSpace
    }

    init(
        id: UUID = UUID(),
        text: String,
        startTime: Double,
        endTime: Double,
        hasTrailingSpace: Bool = true
    ) {
        self.id = id
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
        self.hasTrailingSpace = hasTrailingSpace
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        text = try c.decode(String.self, forKey: .text)
        startTime = try c.decode(Double.self, forKey: .startTime)
        endTime = try c.decode(Double.self, forKey: .endTime)
        hasTrailingSpace = try c.decodeIfPresent(Bool.self, forKey: .hasTrailingSpace) ?? true
    }
}

struct SyncedLyricLine: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let startTime: Double
    var endTime: Double
    let text: String
    var words: [LyricWordTiming]
    let isInstrumentalBreak: Bool
    var hasNativeWordTimings: Bool = false
    var isSpokenDialogue: Bool = false
    var isUnsure: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, startTime, endTime, text, words, isInstrumentalBreak, hasNativeWordTimings, isSpokenDialogue, isUnsure
    }

    init(
        id: UUID = UUID(),
        startTime: Double,
        endTime: Double,
        text: String,
        words: [LyricWordTiming] = [],
        isInstrumentalBreak: Bool = false,
        hasNativeWordTimings: Bool = false,
        isSpokenDialogue: Bool = false,
        isUnsure: Bool = false
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.words = words
        self.isInstrumentalBreak = isInstrumentalBreak
        self.hasNativeWordTimings = hasNativeWordTimings
        self.isSpokenDialogue = isSpokenDialogue
        self.isUnsure = isUnsure
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        startTime = try c.decode(Double.self, forKey: .startTime)
        endTime = try c.decode(Double.self, forKey: .endTime)
        text = try c.decode(String.self, forKey: .text)
        words = try c.decodeIfPresent([LyricWordTiming].self, forKey: .words) ?? []
        isInstrumentalBreak = try c.decodeIfPresent(Bool.self, forKey: .isInstrumentalBreak) ?? false
        hasNativeWordTimings = try c.decodeIfPresent(Bool.self, forKey: .hasNativeWordTimings) ?? false
        isSpokenDialogue = try c.decodeIfPresent(Bool.self, forKey: .isSpokenDialogue) ?? false
        isUnsure = try c.decodeIfPresent(Bool.self, forKey: .isUnsure) ?? false
    }
}

struct ResolvedTrackLyrics: Codable, Sendable {
    let cacheKey: String
    let trackTitle: String
    let artistName: String
    let isTimeSynced: Bool
    let sourceLabel: String
    let attributionText: String?
    var syncedOffsetSeconds: Double
    var tempoScale: Double = 1.0
    var expectedDurationSeconds: Double? = nil
    var alignmentVersion: Int = 1
    var lyricsModelVersion: String? = nil
    var alignerVersion: String? = nil
    var matchScore: Double? = nil
    var usedWhisperText: Bool = false
    /// For lyrics the app wrote itself: true when the lyrics model did the listening. Missing on ones saved before this
    /// was tracked, which may be the backup's few wrong words.
    var heardByModel: Bool? = nil
    /// Local audio file signature captured when saved so replacing/re-downloading the audio file invalidates cache.
    var audioFileSize: Int64? = nil
    var audioFileModTime: TimeInterval? = nil
    let lines: [SyncedLyricLine]

    enum CodingKeys: String, CodingKey {
        case cacheKey, trackTitle, artistName, isTimeSynced, sourceLabel, attributionText
        case syncedOffsetSeconds, tempoScale, expectedDurationSeconds, alignmentVersion
        case lyricsModelVersion, alignerVersion, matchScore, usedWhisperText, heardByModel
        case audioFileSize, audioFileModTime, lines
    }

    init(
        cacheKey: String,
        trackTitle: String,
        artistName: String,
        isTimeSynced: Bool,
        sourceLabel: String,
        attributionText: String?,
        syncedOffsetSeconds: Double,
        tempoScale: Double = 1.0,
        expectedDurationSeconds: Double? = nil,
        alignmentVersion: Int = 1,
        lyricsModelVersion: String? = nil,
        alignerVersion: String? = nil,
        matchScore: Double? = nil,
        usedWhisperText: Bool = false,
        heardByModel: Bool? = nil,
        audioFileSize: Int64? = nil,
        audioFileModTime: TimeInterval? = nil,
        lines: [SyncedLyricLine]
    ) {
        self.cacheKey = cacheKey
        self.trackTitle = trackTitle
        self.artistName = artistName
        self.isTimeSynced = isTimeSynced
        self.sourceLabel = sourceLabel
        self.attributionText = attributionText
        self.syncedOffsetSeconds = syncedOffsetSeconds
        self.tempoScale = tempoScale
        self.expectedDurationSeconds = expectedDurationSeconds
        self.alignmentVersion = alignmentVersion
        self.lyricsModelVersion = lyricsModelVersion
        self.alignerVersion = alignerVersion
        self.matchScore = matchScore
        self.usedWhisperText = usedWhisperText
        self.heardByModel = heardByModel
        self.audioFileSize = audioFileSize
        self.audioFileModTime = audioFileModTime
        self.lines = lines
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cacheKey = try c.decode(String.self, forKey: .cacheKey)
        trackTitle = try c.decode(String.self, forKey: .trackTitle)
        artistName = try c.decode(String.self, forKey: .artistName)
        isTimeSynced = try c.decode(Bool.self, forKey: .isTimeSynced)
        sourceLabel = try c.decode(String.self, forKey: .sourceLabel)
        attributionText = try c.decodeIfPresent(String.self, forKey: .attributionText)
        syncedOffsetSeconds = try c.decode(Double.self, forKey: .syncedOffsetSeconds)
        tempoScale = try c.decodeIfPresent(Double.self, forKey: .tempoScale) ?? 1.0
        expectedDurationSeconds = try c.decodeIfPresent(Double.self, forKey: .expectedDurationSeconds)
        alignmentVersion = try c.decodeIfPresent(Int.self, forKey: .alignmentVersion) ?? 1
        lyricsModelVersion = try c.decodeIfPresent(String.self, forKey: .lyricsModelVersion)
        alignerVersion = try c.decodeIfPresent(String.self, forKey: .alignerVersion)
        matchScore = try c.decodeIfPresent(Double.self, forKey: .matchScore)
        usedWhisperText = try c.decodeIfPresent(Bool.self, forKey: .usedWhisperText) ?? false
        heardByModel = try c.decodeIfPresent(Bool.self, forKey: .heardByModel)
        audioFileSize = try c.decodeIfPresent(Int64.self, forKey: .audioFileSize)
        audioFileModTime = try c.decodeIfPresent(TimeInterval.self, forKey: .audioFileModTime)
        lines = try c.decode([SyncedLyricLine].self, forKey: .lines)
    }
}

struct AIRecognizedTrackInfo: Equatable, Sendable {
    let cacheKey: String
    let relativePath: String
    let songTitle: String
    let artistName: String
    let genre: String?
    let isHighConfidence: Bool
    let isInArtistDatabase: Bool
    let transcriptSnippet: String
    let wasAutoSaved: Bool
}

@MainActor
@Observable
final class SyncedLyricsService {
    static let shared = SyncedLyricsService()
    nonisolated private static let logger = Logger(subsystem: "com.personal.musicplayer.offline", category: "SyncedLyricsService")
    nonisolated static let currentAlignmentVersion = 18
    /// Lyrics shown before the models finished timing them; they're timed again the next time the song plays.
    nonisolated static let pendingAlignmentVersion = currentAlignmentVersion - 1

    nonisolated static let maxLRCLIBDurationDiffSeconds: Double = 3.0
    nonisolated static let minimumHeardWordsForCoverageCheck = 30
    nonisolated static let minimumLyricsCoverage = 0.50
    /// Allow ~30–40% word differences on a single line (Whisper misses ~1 in 5 words on hard songs).
    nonisolated static let lineWordMatchThreshold = 0.60
    /// Keep downloaded text on isolated mismatches unless this many lines in a row fail.
    nonisolated static let consecutiveMismatchRunThreshold = 3
    /// Fall back to Whisper's text for the whole song only when fewer than 35% of evaluated lines match.
    nonisolated static let wholeSongFallbackThreshold = 0.35
    /// Finalized songs below this match score (or using Whisper text) are re-checked once when a newer model ships.
    nonisolated static let lowMatchScoreThreshold = 0.70

    struct LineByLineEvaluation: Sendable {
        let lyrics: ResolvedTrackLyrics
        let matchedLines: Int
        let evaluatedLines: Int
        let matchScore: Double
        let unsureLineCount: Int
        let maxConsecutiveMismatches: Int
        let shouldFallbackToWhisper: Bool
    }

    /// Normalizes a lyric or transcript line into lowercase alphanumeric words, ignoring parenthetical text
    /// like `(yeah)`, `(x2)`, `[Chorus]`, or `（背景）` and stripping punctuation.
    nonisolated static func normalizeWordsForLineMatch(_ text: String) -> [String] {
        var stripped = text
        for pattern in [#"\([^)]*\)"#, #"\[[^\]]*\]"#, #"（[^）]*）"#] {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(stripped.startIndex..<stripped.endIndex, in: stripped)
                stripped = regex.stringByReplacingMatches(in: stripped, range: range, withTemplate: " ")
            }
        }
        let lowered = stripped.lowercased()
        var words: [String] = []
        var current = ""
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if scalar == "'" || scalar == "\u{2019}" {
                // Keep contractions together (e.g. "don't" -> "dont").
                continue
            } else if !current.isEmpty {
                words.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            words.append(current)
        }
        return words
    }

    /// Fraction of normalized words in `lineText` that appear in `heardWords` (0.0...1.0).
    nonisolated static func lineWordMatchRatio(lineText: String, heardWords: [String]) -> Double {
        let expected = normalizeWordsForLineMatch(lineText)
        guard !expected.isEmpty else { return 1.0 }
        var heardBag: [String: Int] = [:]
        for raw in heardWords {
            for token in normalizeWordsForLineMatch(raw) {
                heardBag[token, default: 0] += 1
            }
        }
        guard !heardBag.isEmpty else { return 0.0 }
        var matched = 0
        for word in expected {
            if let count = heardBag[word], count > 0 {
                heardBag[word] = count - 1
                matched += 1
            } else if word.count >= 4,
                      let fuzzyKey = heardBag.keys.first(where: { key in
                          (heardBag[key] ?? 0) > 0 && key.count >= 4 && (key.hasPrefix(word) || word.hasPrefix(key))
                      }) {
                heardBag[fuzzyKey] = (heardBag[fuzzyKey] ?? 1) - 1
                matched += 1
            }
        }
        return Double(matched) / Double(expected.count)
    }

    /// Compares downloaded lyrics line-by-line against what Whisper heard around each line's timestamp:
    /// - Matching line (>= 60% normalized words): kept as-is (`isUnsure = false`).
    /// - Isolated mismatch (1–2 lines): marked `isUnsure = true`, downloaded text kept.
    /// - Several mismatched lines in a row (>= 3): marked `isUnsure = true`; replaced with Whisper's heard text
    ///   for that span if Whisper heard real words there (only when the overall song still matches).
    /// - Most of the song fails (< 35% lines match): `shouldFallbackToWhisper = true`.
    nonisolated static func evaluateLineByLine(
        lyrics: ResolvedTrackLyrics,
        heard: [HeardWord],
        audioDuration: Double? = nil
    ) -> LineByLineEvaluation {
        guard !heard.isEmpty else {
            return LineByLineEvaluation(
                lyrics: lyrics,
                matchedLines: 0,
                evaluatedLines: 0,
                matchScore: 1.0,
                unsureLineCount: 0,
                maxConsecutiveMismatches: 0,
                shouldFallbackToWhisper: false
            )
        }

        // Support sped-up / slowed uploads by scaling line windows when audio duration differs from expected.
        var scale = lyrics.tempoScale
        if abs(scale - 1.0) < 0.01,
           let expected = lyrics.expectedDurationSeconds, expected > 15,
           let actual = audioDuration, actual > 15 {
            let ratio = actual / expected
            if ratio >= 0.55 && ratio <= 1.65 && abs(ratio - 1.0) >= 0.04 {
                scale = ratio
            }
        }
        let offset = lyrics.syncedOffsetSeconds

        var lineMatched: [Bool?] = Array(repeating: nil, count: lyrics.lines.count)
        var heardInLineWindow: [[HeardWord]] = Array(repeating: [], count: lyrics.lines.count)
        var matchedLines = 0
        var evaluatedLines = 0

        for (idx, line) in lyrics.lines.enumerated() {
            if line.isInstrumentalBreak || line.isSpokenDialogue { continue }
            let expectedWords = normalizeWordsForLineMatch(line.text)
            guard !expectedWords.isEmpty else { continue }

            let winStart: Double
            let winEnd: Double
            if lyrics.isTimeSynced && line.startTime >= 0 {
                let scaledStart = line.startTime * scale + offset
                let rawEnd = max(line.endTime, line.startTime + 2.5)
                let scaledEnd = rawEnd * scale + offset
                winStart = scaledStart - 2.5
                winEnd = scaledEnd + 2.5
            } else {
                // Unsynced fallback: search whole transcript.
                winStart = -Double.greatestFiniteMagnitude
                winEnd = Double.greatestFiniteMagnitude
            }

            let windowHeard = heard.filter { $0.time >= winStart && $0.time <= winEnd }
            heardInLineWindow[idx] = windowHeard
            let windowTokens = windowHeard.map { $0.rawText.isEmpty ? $0.token : $0.rawText }
            let ratio = lineWordMatchRatio(lineText: line.text, heardWords: windowTokens)
            let isMatch = ratio >= lineWordMatchThreshold
            lineMatched[idx] = isMatch
            evaluatedLines += 1
            if isMatch {
                matchedLines += 1
            }
        }

        let matchScore = evaluatedLines > 0 ? Double(matchedLines) / Double(evaluatedLines) : 1.0
        let shouldFallback = evaluatedLines >= 4 && matchScore < wholeSongFallbackThreshold

        // Measure consecutive mismatch runs across evaluated lines.
        var runLengthAt: [Int] = Array(repeating: 0, count: lyrics.lines.count)
        var maxConsecutive = 0
        var currentRunIndices: [Int] = []
        func flushRun() {
            let count = currentRunIndices.count
            if count > maxConsecutive { maxConsecutive = count }
            for idx in currentRunIndices {
                runLengthAt[idx] = count
            }
            currentRunIndices.removeAll(keepingCapacity: true)
        }
        for idx in lyrics.lines.indices {
            if let matched = lineMatched[idx] {
                if !matched {
                    currentRunIndices.append(idx)
                } else {
                    flushRun()
                }
            }
        }
        flushRun()

        var updatedLines = lyrics.lines
        var unsureCount = 0
        for idx in updatedLines.indices {
            guard let matched = lineMatched[idx] else { continue }
            if matched {
                updatedLines[idx].isUnsure = false
            } else {
                unsureCount += 1
                let inLongFailureRun = runLengthAt[idx] >= consecutiveMismatchRunThreshold
                if inLongFailureRun && !shouldFallback {
                    let tightHeard = heardInLineWindow[idx].filter {
                        let lineStart = updatedLines[idx].startTime * scale + offset
                        let lineEnd = max(updatedLines[idx].endTime, updatedLines[idx].startTime + 2.0) * scale + offset
                        return $0.time >= (lineStart - 0.5) && $0.time <= (lineEnd + 0.5)
                    }
                    let heardText = tightHeard.map(\.rawText).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    if tightHeard.count >= 2 && !heardText.isEmpty {
                        let old = updatedLines[idx]
                        updatedLines[idx] = SyncedLyricLine(
                            id: old.id,
                            startTime: old.startTime,
                            endTime: old.endTime,
                            text: heardText,
                            words: [],
                            isInstrumentalBreak: false,
                            hasNativeWordTimings: false,
                            isSpokenDialogue: false,
                            isUnsure: true
                        )
                        continue
                    }
                }
                updatedLines[idx].isUnsure = true
            }
        }

        let updatedLyrics = ResolvedTrackLyrics(
            cacheKey: lyrics.cacheKey,
            trackTitle: lyrics.trackTitle,
            artistName: lyrics.artistName,
            isTimeSynced: lyrics.isTimeSynced,
            sourceLabel: lyrics.sourceLabel,
            attributionText: lyrics.attributionText,
            syncedOffsetSeconds: lyrics.syncedOffsetSeconds,
            tempoScale: lyrics.tempoScale,
            expectedDurationSeconds: lyrics.expectedDurationSeconds,
            alignmentVersion: lyrics.alignmentVersion,
            lyricsModelVersion: WhisperTranscriptionEngine.currentModelVersion,
            alignerVersion: lyrics.alignerVersion,
            matchScore: matchScore,
            usedWhisperText: lyrics.usedWhisperText,
            heardByModel: lyrics.heardByModel,
            audioFileSize: lyrics.audioFileSize,
            audioFileModTime: lyrics.audioFileModTime,
            lines: updatedLines
        )

        return LineByLineEvaluation(
            lyrics: updatedLyrics,
            matchedLines: matchedLines,
            evaluatedLines: evaluatedLines,
            matchScore: matchScore,
            unsureLineCount: unsureCount,
            maxConsecutiveMismatches: maxConsecutive,
            shouldFallbackToWhisper: shouldFallback
        )
    }

    private final class AudioSignatureCache: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String: (size: Int64, modTime: TimeInterval)] = [:]
        private var order: [String] = []
        private let maxEntries = 1000

        func get(_ path: String) -> (size: Int64, modTime: TimeInterval)? {
            lock.lock()
            defer { lock.unlock() }
            guard let sig = storage[path] else { return nil }
            if order.last != path {
                if let idx = order.firstIndex(of: path) {
                    order.remove(at: idx)
                }
                order.append(path)
            }
            return sig
        }

        func set(_ path: String, signature: (size: Int64, modTime: TimeInterval)) {
            lock.lock()
            defer { lock.unlock() }
            if storage[path] != nil {
                if order.last != path {
                    if let idx = order.firstIndex(of: path) {
                        order.remove(at: idx)
                    }
                    order.append(path)
                }
            } else {
                order.append(path)
            }
            storage[path] = signature
            while order.count > maxEntries {
                let evicted = order.removeFirst()
                storage.removeValue(forKey: evicted)
            }
        }

        func invalidate(_ path: String) {
            lock.lock()
            defer { lock.unlock() }
            storage.removeValue(forKey: path)
            if let idx = order.firstIndex(of: path) {
                order.remove(at: idx)
            }
        }
    }

    nonisolated private static let signatureCache = AudioSignatureCache()

    /// Invalidates the in-memory cached file signature for `fileURL`.
    nonisolated static func invalidateAudioFileSignature(for fileURL: URL) {
        signatureCache.invalidate(fileURL.path)
    }

    /// Reads the current on-disk file size and modification time (rounded to whole seconds) for local audio change detection.
    /// Results are cached in memory per path so repeat checks avoid synchronous disk `stat`s.
    nonisolated static func audioFileSignature(for fileURL: URL, bypassCache: Bool = false) -> (size: Int64, modTime: TimeInterval)? {
        let path = fileURL.path
        if !bypassCache, let cached = signatureCache.get(path) {
            return cached
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let modDate = attrs[.modificationDate] as? Date else {
            return nil
        }
        let sig = (size: size, modTime: modDate.timeIntervalSince1970.rounded())
        signatureCache.set(path, signature: sig)
        return sig
    }

    /// Returns true if a finalized song should be re-checked in the background because:
    /// (a) alignment / model / aligner version changed, OR
    /// (b) the local audio file's size or modification timestamp changed on disk.
    /// Custom/user-edited lyrics are never overwritten or re-checked.
    nonisolated static func needsModelUpgradeRecheck(
        _ lyrics: ResolvedTrackLyrics,
        for item: MediaItem? = nil,
        currentLyricsModelVersion: String = WhisperTranscriptionEngine.currentModelVersion,
        currentAlignerVersion: String = ForcedAligner.currentAlignerVersion,
        modelCanListen: Bool = WhisperTranscriptionEngine.primaryModelOnPhone && AppSettings.isLyricAnalysisEnabled
    ) -> Bool {
        needsModelUpgradeRecheck(
            lyrics,
            relativePath: item?.relativePath,
            fileURL: item?.fileURL,
            currentLyricsModelVersion: currentLyricsModelVersion,
            currentAlignerVersion: currentAlignerVersion,
            modelCanListen: modelCanListen
        )
    }

    nonisolated private static func needsModelUpgradeRecheck(
        _ lyrics: ResolvedTrackLyrics,
        relativePath: String?,
        fileURL: URL?,
        currentLyricsModelVersion: String = WhisperTranscriptionEngine.currentModelVersion,
        currentAlignerVersion: String = ForcedAligner.currentAlignerVersion,
        modelCanListen: Bool = WhisperTranscriptionEngine.primaryModelOnPhone && AppSettings.isLyricAnalysisEnabled
    ) -> Bool {
        if lyrics.sourceLabel.localizedCaseInsensitiveContains("Custom") {
            return false
        }
        if lyrics.alignmentVersion < Self.currentAlignmentVersion {
            return true
        }
        if let relativePath,
           let fileURL,
           !relativePath.hasPrefix("__remote__/"),
           (lyrics.audioFileSize != nil || lyrics.audioFileModTime != nil),
           let sig = Self.audioFileSignature(for: fileURL) {
            if let savedSize = lyrics.audioFileSize, savedSize != sig.size {
                return true
            }
            if let savedMod = lyrics.audioFileModTime, abs(savedMod - sig.modTime) > 1.5 {
                return true
            }
        }
        // Written by the app without the lyrics model having listened: listened to once more, properly.
        if modelCanListen, lyrics.heardByModel != true,
           isTranscriptBuilt(lyrics)
            || (isDotsOnlyLyrics(lyrics) && !SongAudioListener.hasInstrumentalFilenameHint(lyrics.trackTitle)) {
            return true
        }
        let modelChanged = (lyrics.lyricsModelVersion != nil && lyrics.lyricsModelVersion != currentLyricsModelVersion)
            || (lyrics.alignerVersion != nil && lyrics.alignerVersion != currentAlignerVersion)
        guard modelChanged else { return false }
        let usedWhisper = lyrics.usedWhisperText || lyrics.sourceLabel.localizedCaseInsensitiveContains("Transcribed")
        let lowConfidence = (lyrics.matchScore ?? 1.0) < Self.lowMatchScoreThreshold
        return usedWhisper || lowConfidence
    }

    /// Lyrics the app wrote from its own listening, not ones found online.
    nonisolated static func isTranscriptBuilt(_ lyrics: ResolvedTrackLyrics) -> Bool {
        lyrics.sourceLabel.hasPrefix("Vocal Adlibs") || lyrics.sourceLabel.hasPrefix("Full-Song Lyrics")
    }

    /// Clears the finalized cache for `item` and re-runs the lyrics + timing check fresh.
    func reportLyricsOrTimingWrong(for item: MediaItem) {
        let key = cacheKey(for: item)
        let legacyKey = legacyMetadataCacheKey(for: item)
        activeFetchTask?.cancel()
        activeRefinementTask?.cancel()
        removeCachedLyrics(forKey: key)
        if legacyKey != key {
            removeCachedLyrics(forKey: legacyKey)
        }
        clearNegativeOnlineCache(forKey: key)
        Self.invalidateAudioFileSignature(for: item.fileURL)
        autoAttemptedKeys.remove(key)
        syncCheckedPaths.remove(item.relativePath)
        let diskURL = Self.cacheDirectoryURL.appendingPathComponent("\(key).json")
        try? FileManager.default.removeItem(at: diskURL)
        if legacyKey != key {
            let legacyURL = Self.cacheDirectoryURL.appendingPathComponent("\(legacyKey).json")
            try? FileManager.default.removeItem(at: legacyURL)
        }
        if currentLyrics?.cacheKey == key {
            currentLyrics = nil
        }
        lastError = nil
        loadLyricsIfNeeded(for: item, forceReload: true)
    }

    private func beginRefinement(_ key: String) {
        refiningKey = key
        finalizingKey = key
    }

    /// The models are done with `key` (or were stopped for another song). When they finished, the lyrics are final:
    /// kept as they are if nothing better was found, and not timed again on the next play.
    /// `keepPending`: the model couldn't listen, so what's saved is shown as it is and listened to another time.
    private func finishRefinement(_ key: String, item: MediaItem? = nil, completed: Bool, keepPending: Bool = false) {
        if refiningKey == key { refiningKey = nil }
        if keepPending {
            if finalizingKey == key { finalizingKey = nil }
            return
        }
        if completed {
            let existing: ResolvedTrackLyrics? = cachedLyrics(forKey: key)
                ?? (item.flatMap { loadFromDisk(for: $0, key: key) })
                ?? Self.loadFromDiskSync(key: key)
            if var lyrics = existing,
               !lyrics.sourceLabel.localizedCaseInsensitiveContains("Custom") {
                let sig: (size: Int64, modTime: TimeInterval)? = {
                    guard let item, !item.relativePath.hasPrefix("__remote__/") else { return nil }
                    return Self.audioFileSignature(for: item.fileURL, bypassCache: true)
                }()
                let currentModel = WhisperTranscriptionEngine.currentModelVersion
                let currentAligner = ForcedAligner.currentAlignerVersion
                let needsUpdate = lyrics.alignmentVersion < Self.currentAlignmentVersion
                    || lyrics.lyricsModelVersion != currentModel
                    || lyrics.alignerVersion != currentAligner
                    || (sig != nil && (lyrics.audioFileSize != sig?.size || lyrics.audioFileModTime != sig?.modTime))
                if needsUpdate {
                    lyrics.alignmentVersion = Self.currentAlignmentVersion
                    lyrics.lyricsModelVersion = currentModel
                    lyrics.alignerVersion = currentAligner
                    if let sig {
                        lyrics.audioFileSize = sig.size
                        lyrics.audioFileModTime = sig.modTime
                    }
                    if memoryCache[key] != nil || currentLyrics?.cacheKey == key {
                        setCachedLyrics(lyrics, forKey: key)
                    }
                    saveFinalizedToDisk(lyrics)
                    if currentLyrics?.cacheKey == key { currentLyrics = lyrics }
                }
            }
        }
        // Always clear finalizingKey when leaving (even on cancel) so the "Syncing Lyrics..." spinner never gets wedged.
        if finalizingKey == key { finalizingKey = nil }
        // Free per-song separated vocals and any orphaned temp audio files once alignment finishes.
        Task(priority: .utility) {
            await VocalSeparator.shared.clearCache()
            SyncedLyricsService.sweepOrphanedTempAudioFiles()
        }
    }

    var currentLyrics: ResolvedTrackLyrics?
    var currentLoadingKey: String?
    /// Lyrics for this key are still being timed by the models; they're shown only once that's done.
    var finalizingKey: String?
    @ObservationIgnored private var refiningKey: String?
    /// Songs the lyrics model couldn't listen to because the app was in the background.
    @ObservationIgnored private(set) var waitingForModelKeys: Set<String> = []
    var lastError: String?
    var isAIRecognizing: Bool = false
    var aiStatusMessage: String?
    var aiErrorMessage: String?
    var aiStatusRelativePath: String?
    var lastRecognizedTrackInfo: AIRecognizedTrackInfo?

    private static let maxMemoryCacheEntries = 50
    private static let negativeCacheTTL: TimeInterval = 10 * 60
    private static let maxNegativeCacheEntries = 500
    @ObservationIgnored private var memoryCache: [String: ResolvedTrackLyrics] = [:]
    @ObservationIgnored private var memoryCacheOrder: [String] = []
    @ObservationIgnored private var preloadingKeys: Set<String> = []
    @ObservationIgnored private var inFlightCandidateRequests: [String: (id: UUID, task: Task<(candidates: [ResolvedTrackLyrics], shouldNegativeCache: Bool), Never>)] = [:]
    @ObservationIgnored private var negativeOnlineCache: [String: Date] = [:]
    @ObservationIgnored private var activeFetchTask: Task<Void, Never>?
    @ObservationIgnored private var activeFetchToken = UUID()
    @ObservationIgnored private var activeRefinementTask: Task<Void, Never>?
    @ObservationIgnored private var activeAITask: Task<Void, Never>?
    @ObservationIgnored private var activeAITaskKey: String?
    @ObservationIgnored private var autoAttemptedKeys: Set<String> = []
    @ObservationIgnored private var syncCheckedPaths: Set<String> = []
    @ObservationIgnored private var activeSyncCheckTask: Task<Void, Never>?
    @ObservationIgnored private var geniusArtworkURLByKey: [String: URL] = [:]

    private func cachedLyrics(forKey key: String) -> ResolvedTrackLyrics? {
        guard let lyrics = memoryCache[key] else { return nil }
        if memoryCacheOrder.last != key {
            memoryCacheOrder.removeAll { $0 == key }
            memoryCacheOrder.append(key)
        }
        return lyrics
    }

    private func setCachedLyrics(_ lyrics: ResolvedTrackLyrics, forKey key: String) {
        memoryCache[key] = lyrics
        if memoryCacheOrder.last != key {
            memoryCacheOrder.removeAll { $0 == key }
            memoryCacheOrder.append(key)
        }
        while memoryCacheOrder.count > Self.maxMemoryCacheEntries {
            let activeKey = currentLyrics?.cacheKey
            if let evictIndex = memoryCacheOrder.firstIndex(where: { $0 != activeKey && $0 != key }) {
                let evicted = memoryCacheOrder.remove(at: evictIndex)
                memoryCache.removeValue(forKey: evicted)
            } else {
                break
            }
        }
    }

    private func removeCachedLyrics(forKey key: String) {
        memoryCache.removeValue(forKey: key)
        memoryCacheOrder.removeAll { $0 == key }
    }

    private func clearNegativeOnlineCache(forKey key: String) {
        let prefix = "\(key)|"
        negativeOnlineCache = negativeOnlineCache.filter { !$0.key.hasPrefix(prefix) }
    }

    nonisolated private static func rekeyed(_ lyrics: ResolvedTrackLyrics, cacheKey: String) -> ResolvedTrackLyrics {
        guard lyrics.cacheKey != cacheKey else { return lyrics }
        return ResolvedTrackLyrics(
            cacheKey: cacheKey,
            trackTitle: lyrics.trackTitle,
            artistName: lyrics.artistName,
            isTimeSynced: lyrics.isTimeSynced,
            sourceLabel: lyrics.sourceLabel,
            attributionText: lyrics.attributionText,
            syncedOffsetSeconds: lyrics.syncedOffsetSeconds,
            tempoScale: lyrics.tempoScale,
            expectedDurationSeconds: lyrics.expectedDurationSeconds,
            alignmentVersion: lyrics.alignmentVersion,
            lyricsModelVersion: lyrics.lyricsModelVersion,
            alignerVersion: lyrics.alignerVersion,
            matchScore: lyrics.matchScore,
            usedWhisperText: lyrics.usedWhisperText,
            heardByModel: lyrics.heardByModel,
            audioFileSize: lyrics.audioFileSize,
            audioFileModTime: lyrics.audioFileModTime,
            lines: lyrics.lines
        )
    }

    /// Migrates any existing memory or disk cached lyrics from `oldItem` (e.g. a remote stream)
    /// to `newItem` (e.g. an adopted local download) so `currentLyrics` stays visible without blanking
    /// while background refinement still runs silently against the local audio file.
    func migrateCachedLyrics(from oldItem: MediaItem, to newItem: MediaItem) {
        let oldKey = cacheKey(for: oldItem)
        let newKey = cacheKey(for: newItem)
        guard oldKey != newKey else { return }
        if let existingMem = cachedLyrics(forKey: newKey) {
            if currentLyrics?.cacheKey == oldKey {
                currentLyrics = existingMem
            }
            return
        }
        if let existingDisk = loadFromDisk(for: newItem, key: newKey),
           existingDisk.alignmentVersion >= Self.currentAlignmentVersion,
           !Self.needsModelUpgradeRecheck(existingDisk, for: newItem) {
            setCachedLyrics(existingDisk, forKey: newKey)
            if currentLyrics?.cacheKey == oldKey || currentLyrics?.cacheKey == newKey {
                currentLyrics = existingDisk
            }
            return
        }
        guard let source = cachedLyrics(forKey: oldKey)
            ?? (currentLyrics?.cacheKey == oldKey ? currentLyrics : nil)
            ?? loadFromDisk(for: oldItem, key: oldKey) else {
            return
        }
        let isCustom = source.sourceLabel.localizedCaseInsensitiveContains("Custom")
        let sig: (size: Int64, modTime: TimeInterval)? = newItem.relativePath.hasPrefix("__remote__/")
            ? nil
            : Self.audioFileSignature(for: newItem.fileURL, bypassCache: true)
        let migrated = ResolvedTrackLyrics(
            cacheKey: newKey,
            trackTitle: source.trackTitle,
            artistName: source.artistName,
            isTimeSynced: source.isTimeSynced,
            sourceLabel: source.sourceLabel,
            attributionText: source.attributionText,
            syncedOffsetSeconds: source.syncedOffsetSeconds,
            tempoScale: source.tempoScale,
            expectedDurationSeconds: newItem.durationSeconds ?? source.expectedDurationSeconds,
            alignmentVersion: isCustom ? Self.currentAlignmentVersion : Self.pendingAlignmentVersion,
            lyricsModelVersion: source.lyricsModelVersion,
            alignerVersion: source.alignerVersion,
            matchScore: source.matchScore,
            usedWhisperText: source.usedWhisperText,
            heardByModel: source.heardByModel,
            audioFileSize: sig?.size ?? source.audioFileSize,
            audioFileModTime: sig?.modTime ?? source.audioFileModTime,
            lines: source.lines
        )
        setCachedLyrics(migrated, forKey: newKey)
        saveToDisk(migrated)
        if currentLyrics?.cacheKey == oldKey {
            currentLyrics = migrated
        }
    }

    /// Preloads disk-cached lyrics for the next 1-2 upcoming queue items off the main thread
    /// and populates `memoryCache` (plus warms audio file signatures) for 0ms lyrics on song switch.
    func preloadCachedLyrics(for items: [MediaItem]) {
        let candidates = Array(items.prefix(2))
        guard !candidates.isEmpty else { return }
        var jobs: [(key: String, fileURL: URL, relativePath: String, legacyKey: String?)] = []
        for item in candidates {
            let key = cacheKey(for: item)
            guard memoryCache[key] == nil, !preloadingKeys.contains(key) else { continue }
            preloadingKeys.insert(key)
            let legacyKey = item.relativePath.hasPrefix("__remote__/") ? nil : legacyMetadataCacheKey(for: item)
            jobs.append((key: key, fileURL: item.fileURL, relativePath: item.relativePath, legacyKey: legacyKey))
        }
        guard !jobs.isEmpty else { return }
        let pendingJobs = jobs
        Task(priority: .utility) { [weak self] in
            let loaded = await Task.detached(priority: .utility) { () -> [(key: String, lyrics: ResolvedTrackLyrics?)] in
                var results: [(key: String, lyrics: ResolvedTrackLyrics?)] = []
                results.reserveCapacity(pendingJobs.count)
                for job in pendingJobs {
                    if !job.relativePath.hasPrefix("__remote__/") {
                        _ = Self.audioFileSignature(for: job.fileURL)
                    }
                    let disk = Self.loadFromDiskSync(
                        fileURL: job.fileURL,
                        relativePath: job.relativePath,
                        key: job.key,
                        legacyKey: job.legacyKey
                    )
                    results.append((key: job.key, lyrics: disk))
                }
                return results
            }.value
            guard let self else { return }
            for entry in loaded {
                self.preloadingKeys.remove(entry.key)
                if let lyrics = entry.lyrics, self.memoryCache[entry.key] == nil {
                    self.setCachedLyrics(lyrics, forKey: entry.key)
                }
            }
        }
    }

    nonisolated private static var cacheDirectoryURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LyricsCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private init() {}

    func cacheKey(for item: MediaItem, artistOverride: String? = nil, titleOverride: String? = nil) -> String {
        if !item.relativePath.hasPrefix("__remote__/") {
            let normalizedPath = item.relativePath
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return "local_\(Self.stableFNV1aHex(normalizedPath))"
        }
        return remoteStreamCacheKey(for: item, artistOverride: artistOverride, titleOverride: titleOverride)
    }

    /// Stable cache key for `__remote__/` streamed items: keyed by `sourceVideoID` when known,
    /// otherwise normalized `artist|title|version|durBucket` WITHOUT ephemeral signed URL query params.
    private func remoteStreamCacheKey(for item: MediaItem, artistOverride: String? = nil, titleOverride: String? = nil) -> String {
        if titleOverride == nil && artistOverride == nil,
           let videoID = MediaManager.shared.sourceVideoID(for: item)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !videoID.isEmpty {
            return "remote_vid_\(Self.stableFNV1aHex(videoID))"
        }
        let rawTitle = (titleOverride?.isEmpty == false ? titleOverride! : item.displayTitle)
        let rawArtist = (artistOverride?.isEmpty == false ? artistOverride! : (item.artist ?? ""))
        let cleaned = ArtistDatabase.cleanSongTitleForSearch(rawTitle: rawTitle, rawArtistTag: rawArtist)
        let versionTag = Self.canonicalVersionGroups(in: rawTitle).sorted().joined(separator: ",")
        let durBucket: String = {
            guard let dur = item.durationSeconds, dur.isFinite, dur > 0 else { return "0" }
            return String(Int((dur / 5.0).rounded()) * 5)
        }()
        let artistPart = (cleaned.artistHint ?? rawArtist).trimmingCharacters(in: .whitespacesAndNewlines)
        let titlePart = cleaned.songOnly.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawBase = "\(artistPart)|\(titlePart)|v:\(versionTag)|d:\(durBucket)".lowercased()
        let keyBase = rawBase
            .replacingOccurrences(of: "[^a-z0-9]+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let hash = Self.stableFNV1aHex(rawBase)
        let prefix = keyBase.isEmpty ? "remote" : "remote_\(String(keyBase.prefix(64)))"
        return "\(prefix)_\(hash)"
    }

    /// Legacy metadata/duration-based cache key, used as a one-time read-fallback/migration path for
    /// previously cached local files.
    private func legacyMetadataCacheKey(for item: MediaItem, artistOverride: String? = nil, titleOverride: String? = nil) -> String {
        let rawTitle = (titleOverride?.isEmpty == false ? titleOverride! : item.displayTitle)
        let rawArtist = (artistOverride?.isEmpty == false ? artistOverride! : (item.artist ?? ""))
        let cleaned = ArtistDatabase.cleanSongTitleForSearch(rawTitle: rawTitle, rawArtistTag: rawArtist)
        let versionTag = Self.canonicalVersionGroups(in: rawTitle).sorted().joined(separator: ",")
        let durTag = item.durationSeconds.map { String(Int(round($0))) } ?? "0"
        let scopeTag = (titleOverride == nil && artistOverride == nil) ? item.relativePath : item.fileName
        let rawBase = "\(cleaned.artistHint ?? rawArtist)|\(cleaned.songOnly)|v:\(versionTag)|d:\(durTag)|\(scopeTag)".lowercased()
        let keyBase = rawBase
            .replacingOccurrences(of: "[^a-z0-9]+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let hasNonASCII = rawBase.utf8.contains { $0 > 127 }
        if keyBase.isEmpty || hasNonASCII {
            let hash = Self.stableFNV1aHex(rawBase)
            let prefix = keyBase.isEmpty ? "track" : String(keyBase.prefix(72))
            return "\(prefix)_\(hash)"
        }
        return String(keyBase.prefix(100))
    }

    /// Returns true if `item` already has a finalized, up-to-date lyrics cache on disk (or in memory)
    /// whose audio file signature and model/aligner versions still match.
    func hasFinalizedDiskCache(for item: MediaItem) -> Bool {
        let key = cacheKey(for: item)
        if let inMem = cachedLyrics(forKey: key),
           inMem.alignmentVersion >= Self.currentAlignmentVersion,
           !Self.needsModelUpgradeRecheck(inMem, for: item) {
            return true
        }
        guard let disk = loadFromDisk(for: item, key: key) else { return false }
        return disk.alignmentVersion >= Self.currentAlignmentVersion
            && !Self.needsModelUpgradeRecheck(disk, for: item)
    }

    private static func stableFNV1aHex(_ input: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(hash, radix: 16, uppercase: false)
    }

    /// The app is open again: the playing song is listened to now if the model couldn't while in the background.
    func resumeModelListenIfWaiting() {
        guard !SongIdentificationService.isImportInProgress(),
              let current = MediaManager.shared.currentItem,
              !current.relativePath.hasPrefix("__remote__/"),
              !current.isHLS else { return }
        let key = cacheKey(for: current)
        guard waitingForModelKeys.contains(key), activeFetchTask == nil, refiningKey != key else { return }
        waitingForModelKeys.remove(key)
        let hasLyrics = currentLyrics?.cacheKey == key
        // Saved lyrics are loaded again from the phone, which starts the listen; the rest are looked up again.
        if hasLyrics { currentLyrics = nil }
        loadLyricsIfNeeded(for: current, forceReload: !hasLyrics)
    }

    func resumeDeferredAnalysisIfNeeded() {
        if let current = MediaManager.shared.currentItem, waitingForModelKeys.contains(cacheKey(for: current)) {
            resumeModelListenIfWaiting()
            return
        }
        guard !SongIdentificationService.isImportInProgress(),
              let current = MediaManager.shared.currentItem,
              !current.relativePath.hasPrefix("__remote__/"),
              !current.isHLS,
              activeFetchTask == nil else {
            return
        }
        let key = cacheKey(for: current)
        let needsRetry = currentLyrics?.cacheKey != key
            || lastError == "Analyzing Lyrics"
            || (currentLyrics?.alignmentVersion ?? 0) < Self.currentAlignmentVersion
        guard needsRetry else { return }
        if currentLyrics?.cacheKey == key,
           let cur = currentLyrics,
           cur.alignmentVersion >= Self.currentAlignmentVersion,
           lastError != "Analyzing Lyrics" {
            return
        }
        loadLyricsIfNeeded(for: current, forceReload: lastError != nil && lastError != "Analyzing Lyrics")
    }

    func loadLyricsIfNeeded(for item: MediaItem, forceReload: Bool = false, customTitle: String? = nil, customArtist: String? = nil) {
        let key = cacheKey(for: item, artistOverride: customArtist, titleOverride: customTitle)

        if forceReload {
            clearNegativeOnlineCache(forKey: key)
        } else {
            if let cur = currentLyrics, cur.cacheKey == key {
                let needsRecheck = Self.needsModelUpgradeRecheck(cur, for: item)
                if !needsRecheck || refiningKey == key || (currentLoadingKey == key && activeFetchTask != nil) {
                    return
                }
                if !item.relativePath.hasPrefix("__remote__/"),
                   !item.isHLS,
                   !cur.sourceLabel.localizedCaseInsensitiveContains("Custom") {
                    startCachedLyricsRecheckRefinement(for: item, key: key, cached: cur)
                }
                return
            }
            if currentLyrics?.cacheKey != key {
                currentLyrics = nil
            }
            if aiStatusRelativePath != item.relativePath {
                aiStatusRelativePath = nil
                aiStatusMessage = nil
                aiErrorMessage = nil
                lastRecognizedTrackInfo = nil
            }
            if currentLoadingKey == key && activeFetchTask != nil { return }
            if let inMem = cachedLyrics(forKey: key) {
                let needsRecheck = Self.needsModelUpgradeRecheck(inMem, for: item)
                activeFetchTask?.cancel()
                currentLoadingKey = nil
                currentLyrics = inMem
                lastError = nil
                recordCachedLyricsPlaybackDiagnostics(for: item, lyrics: inMem)
                if needsRecheck,
                   !item.relativePath.hasPrefix("__remote__/"),
                   !item.isHLS,
                   !inMem.sourceLabel.localizedCaseInsensitiveContains("Custom") {
                    startCachedLyricsRecheckRefinement(for: item, key: key, cached: inMem)
                } else {
                    scheduleSyncAccuracyCheckIfNeeded(item: item, lyrics: inMem)
                }
                return
            }
        }

        activeFetchTask?.cancel()
        activeRefinementTask?.cancel()
        if activeAITaskKey != key {
            activeAITask?.cancel()
            activeAITaskKey = nil
            isAIRecognizing = false
            aiStatusRelativePath = nil
            aiStatusMessage = nil
            aiErrorMessage = nil
            lastRecognizedTrackInfo = nil
        }

        let fetchToken = UUID()
        activeFetchToken = fetchToken
        currentLoadingKey = key
        lastError = nil
        if forceReload || currentLyrics?.cacheKey != key {
            currentLyrics = nil
        }
        if item.relativePath.hasPrefix("__remote__/"), finalizingKey == key {
            finalizingKey = nil
        }

        activeFetchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeFetchToken == fetchToken {
                    self.activeFetchTask = nil
                    if self.currentLoadingKey == key {
                        self.currentLoadingKey = nil
                    }
                    // Clear finalizing spinner if no refinement is running.
                    if self.refiningKey != key, self.finalizingKey == key {
                        self.finalizingKey = nil
                    }
                }
            }

            if !forceReload,
               let diskResult = await self.loadFromDiskAndCheckRecheckOffMain(for: item, key: key) {
                guard !Task.isCancelled, self.activeFetchToken == fetchToken else { return }
                let disk = diskResult.lyrics
                let needsRecheck = diskResult.needsRecheck
                self.currentLoadingKey = nil
                self.setCachedLyrics(disk, forKey: key)
                self.currentLyrics = disk
                self.lastError = nil
                self.recordCachedLyricsPlaybackDiagnostics(for: item, lyrics: disk)
                if needsRecheck,
                   !item.relativePath.hasPrefix("__remote__/"),
                   !item.isHLS,
                   !disk.sourceLabel.localizedCaseInsensitiveContains("Custom") {
                    self.startCachedLyricsRecheckRefinement(for: item, key: key, cached: disk)
                } else {
                    self.scheduleSyncAccuracyCheckIfNeeded(item: item, lyrics: disk)
                }
                return
            }

            // Lyrics found now are shown only after the models have timed them (or right away when nothing is
            // left to time). Remote streams skip on-device refinement, so never set finalizingKey for them.
            if !item.relativePath.hasPrefix("__remote__/") {
                self.finalizingKey = key
            }

            let unknownFirstListen = WholeSongAIService.shared.shouldDeferOnlineLyricsForFirstListen(item)
            let importAnalysisPending = SongIdentificationService.shared.isIdentifying(item)
            if !forceReload,
               customTitle == nil,
               customArtist == nil,
               !item.relativePath.hasPrefix("__remote__/"),
               unknownFirstListen {
                let offline = await loadOfflineEmbeddedOrSidecarLyrics(
                    item: item,
                    cacheKey: key,
                    title: item.displayTitle,
                    artist: item.artist ?? ""
                )
                guard !Task.isCancelled, self.activeFetchToken == fetchToken else { return }
                if var offline {
                    let sig = Self.audioFileSignature(for: item.fileURL, bypassCache: true)
                    offline.alignmentVersion = Self.currentAlignmentVersion
                    offline.lyricsModelVersion = WhisperTranscriptionEngine.currentModelVersion
                    offline.alignerVersion = ForcedAligner.currentAlignerVersion
                    offline.audioFileSize = sig?.size
                    offline.audioFileModTime = sig?.modTime
                    setCachedLyrics(offline, forKey: key)
                    saveFinalizedToDisk(offline)
                    currentLyrics = offline
                    lastError = nil
                } else {
                    if !importAnalysisPending && !SongIdentificationService.isImportInProgress() {
                        WholeSongAIService.shared.triggerIfFirstTimeUnknown(item: item)
                    }
                    lastError = "Analyzing Lyrics"
                }
                return
            }

            let rawTitle = (customTitle?.isEmpty == false ? customTitle! : item.displayTitle)
            let rawArtist = (customArtist?.isEmpty == false ? customArtist! : (item.artist ?? ""))

            if !item.relativePath.hasPrefix("__remote__/") {
                let split = splitArtistAndSong(rawTitle: rawTitle, rawArtist: rawArtist)
                if let offline = await loadOfflineEmbeddedOrSidecarLyrics(item: item, cacheKey: key, title: split.song, artist: split.artist) {
                    guard !Task.isCancelled, self.activeFetchToken == fetchToken else { return }
                    // Publish immediately with published line timings (<1s) instead of blocking on ForcedAligner;
                    // word-level refinement runs silently in `scheduleBackgroundLyricsRefinement` with the
                    // "Refining timing..." pill.
                    var alignedOffline = SongAudioListener.uncensoredLyrics(offline)
                    let sig = Self.audioFileSignature(for: item.fileURL, bypassCache: true)
                    alignedOffline.audioFileSize = sig?.size
                    alignedOffline.audioFileModTime = sig?.modTime
                    let willRefine = AppSettings.isLyricAnalysisEnabled && !item.isHLS
                    alignedOffline.alignmentVersion = willRefine ? Self.pendingAlignmentVersion : Self.currentAlignmentVersion
                    if !willRefine {
                        alignedOffline.lyricsModelVersion = WhisperTranscriptionEngine.currentModelVersion
                        alignedOffline.alignerVersion = ForcedAligner.currentAlignerVersion
                    }
                    setCachedLyrics(alignedOffline, forKey: key)
                    if willRefine {
                        saveToDisk(alignedOffline)
                    } else {
                        saveFinalizedToDisk(alignedOffline)
                    }
                    currentLyrics = alignedOffline
                    lastError = nil
                    currentLoadingKey = nil

                    if willRefine {
                        self.scheduleBackgroundLyricsRefinement(
                            item: item,
                            cacheKey: key,
                            rawTitle: rawTitle,
                            rawArtist: rawArtist,
                            candidates: [offline],
                            vocalCurve: nil,
                            skipAlignerFastPath: false
                        )
                    }
                    return
                }
            }

            let resolved: ResolvedTrackLyrics?
            var resolvedHeard: [HeardWord]? = nil
            var persistResolved = true
            var vocalRescueCandidates: [ResolvedTrackLyrics]?
            var scheduleRescue = false
            var listenedByModel = false
            if !item.relativePath.hasPrefix("__remote__/") && !item.isHLS {
                // Phase 1: Fetch lyric candidates + on-device vocal curve concurrently without blocking on ASR downloads.
                async let candidatesTask = collectAllCandidateLyrics(
                    item: item,
                    cacheKey: key,
                    title: rawTitle,
                    artist: rawArtist,
                    duration: item.durationSeconds,
                    rawTitleOverride: customTitle
                )
                async let curveTask = Self.extractVocalCurveBounded(for: item.fileURL, timeoutSeconds: 5.0)
                let (candidates, vocalCurve) = await (candidatesTask, curveTask)
                guard !Task.isCancelled, self.activeFetchToken == fetchToken else { return }

                let langCtx = SongAudioListener.detectLanguageContext(
                    title: rawTitle,
                    artist: rawArtist.isEmpty ? nil : rawArtist
                )

                if !candidates.isEmpty,
                   var initialChosen = await selectVerifiedLyrics(
                       from: candidates,
                       targetTitle: rawTitle,
                       targetArtist: rawArtist,
                       targetDuration: item.durationSeconds,
                       heard: nil,
                       isNonEnglish: langCtx.isNonEnglish,
                       englishASROnForeignTrack: false,
                       vocalCurve: vocalCurve
                   ) {
                    // Publish immediately with published line timings (<1s) instead of blocking on ForcedAligner;
                    // Phase 2 runs ForcedAligner / Whisper silently in the background with the "Refining timing..." pill.
                    initialChosen = SongAudioListener.uncensoredLyrics(initialChosen)
                    initialChosen.alignmentVersion = Self.pendingAlignmentVersion
                    setCachedLyrics(initialChosen, forKey: key)
                    saveToDisk(initialChosen)
                    currentLyrics = initialChosen
                    lastError = nil
                    currentLoadingKey = nil

                    // Phase 2: Refine version choice and word timestamps silently in the background.
                    self.scheduleBackgroundLyricsRefinement(
                        item: item,
                        cacheKey: key,
                        rawTitle: rawTitle,
                        rawArtist: rawArtist,
                        candidates: candidates,
                        vocalCurve: vocalCurve,
                        skipAlignerFastPath: false
                    )
                    return
                }

                // Fallback when no candidate immediately matched or zero candidates exist: bounded audio transcription.
                // With the speech model loaded, separating the vocals and listening to the whole song takes about
                // 20-40 seconds; 20 seconds used to cut it off just before the words arrived (so it "heard nothing"
                // and the whole song was listened to again).
                let modelLoaded = await WhisperTranscriptionEngine.shared.isModelReadyInMemory
                let summary = await Self.listenSummaryBounded(
                    to: item.fileURL,
                    titleHint: rawTitle,
                    artistHint: rawArtist.isEmpty ? nil : rawArtist,
                    maxSeconds: 15 * 60,
                    timeoutSeconds: modelLoaded ? 60.0 : 20.0
                )
                guard !Task.isCancelled, self.activeFetchToken == fetchToken else { return }
                if summary.listenedBy == .waitingForModel {
                    // Nothing is made up or saved: the song is listened to when the app is open.
                    waitingForModelKeys.insert(key)
                    lastError = "Analyzing Lyrics"
                    return
                }
                listenedByModel = summary.listenedBy == .model

                let heard: [HeardWord]? = summary.words.isEmpty ? nil : summary.words
                // When the full speech model was not used, an empty result says nothing about whether the track has vocals.
                let fullModelListened = listenedByModel
                let mayHaveUnheardVocals = !SongAudioListener.hasInstrumentalFilenameHint(rawTitle)
                    && (SongAudioListener.curveIndicatesVocals(vocalCurve) || !fullModelListened)
                let isNonEnglish = langCtx.isNonEnglish || {
                    guard let lang = summary.detectedLanguage?.lowercased(), !lang.isEmpty else { return false }
                    return !lang.hasPrefix("en")
                }()
                let englishASROnForeignTrack = isNonEnglish && (summary.detectedLanguage?.lowercased().hasPrefix("en") ?? false)

                var chosen = await selectVerifiedLyrics(
                    from: candidates,
                    targetTitle: rawTitle,
                    targetArtist: rawArtist,
                    targetDuration: item.durationSeconds,
                    heard: heard,
                    isNonEnglish: isNonEnglish,
                    englishASROnForeignTrack: englishASROnForeignTrack,
                    vocalCurve: vocalCurve
                )
                if chosen == nil, let heard, heard.count >= Self.minimumHeardWordsForCoverageCheck {
                    chosen = await findVerifiedLRCLIBCandidateFromHeard(
                        cacheKey: key,
                        song: rawTitle,
                        artist: rawArtist,
                        duration: item.durationSeconds,
                        heard: heard
                    )
                }
                if var matched = chosen {
                    matched = await SongAudioListener.autoAlign(
                        lyrics: matched,
                        heard: heard,
                        fileURL: item.fileURL,
                        precomputedCurve: vocalCurve
                    )
                    guard !Task.isCancelled, self.activeFetchToken == fetchToken else { return }
                    chosen = matched
                } else if let heard, !heard.isEmpty, (!englishASROnForeignTrack || heard.count >= Self.minimumHeardWordsForCoverageCheck) {
                    let split = splitArtistAndSong(rawTitle: rawTitle, rawArtist: rawArtist)
                    if let transcribed = SongAudioListener.buildSyncedLyricsFromHeard(
                        heard,
                        trackTitle: split.song.isEmpty ? item.displayTitle : split.song,
                        artistName: split.artist.isEmpty ? item.displayArtist : split.artist,
                        cacheKey: key,
                        duration: item.durationSeconds
                    ) {
                        chosen = await SongAudioListener.recheckedWithWordTiming(transcribed, fileURL: item.fileURL)
                    }
                } else if summary.isMostlyInstrumental || SongAudioListener.hasInstrumentalFilenameHint(rawTitle) {
                    let split = splitArtistAndSong(rawTitle: rawTitle, rawArtist: rawArtist)
                    chosen = SongAudioListener.buildInstrumentalLyricsIfNeeded(
                        trackTitle: split.song.isEmpty ? item.displayTitle : split.song,
                        artistName: split.artist.isEmpty ? item.displayArtist : split.artist,
                        cacheKey: key,
                        duration: item.durationSeconds,
                        curve: vocalCurve
                    )
                    // Vocal adlib tracks (e.g. datfootdive "stay") often yield no words from the short, download-free
                    // listen above. Show the dots for now, but never cache them while the vocal curve shows singing:
                    // run a full-model transcription in the background so the adlibs replace the dots.
                    if chosen != nil, mayHaveUnheardVocals {
                        persistResolved = false
                        scheduleRescue = true
                        vocalRescueCandidates = candidates
                    }
                }
                if chosen == nil, heard?.isEmpty ?? true, mayHaveUnheardVocals {
                    // The bounded listen timed out or heard nothing on a track that clearly has vocals.
                    scheduleRescue = true
                    vocalRescueCandidates = candidates
                }
                Self.recordLyricsSelection(
                    item: item,
                    candidates: candidates,
                    targetArtist: rawArtist,
                    heardWordCount: heard?.count ?? 0,
                    fallback: chosen.map { $0.sourceLabel } ?? "none",
                    rescueNote: scheduleRescue ? "playback listen heard no words; full-model rescue scheduled" : nil
                )
                resolved = chosen
                resolvedHeard = heard
            } else {
                resolved = await fetchBestLyrics(
                    item: item,
                    cacheKey: key,
                    customTitle: customTitle,
                    customArtist: customArtist
                )
            }

            guard !Task.isCancelled, self.activeFetchToken == fetchToken else { return }
            if var resolved {
                resolved.alignmentVersion = Self.currentAlignmentVersion
                resolved.heardByModel = listenedByModel
                if persistResolved {
                    storeAlignedLyrics(resolved, for: item, heard: resolvedHeard)
                } else {
                    currentLyrics = resolved
                    lastError = nil
                }
            }
            if scheduleRescue {
                self.scheduleVocalTranscriptionRescue(
                    item: item,
                    rawTitle: rawTitle,
                    rawArtist: rawArtist,
                    candidates: vocalRescueCandidates ?? []
                )
            }
            if resolved == nil {
                lastError = "Lyrics not found yet. Tap Retry or Genius Search below."
                if customTitle == nil && customArtist == nil && !item.relativePath.hasPrefix("__remote__/") && !importAnalysisPending {
                    WholeSongAIService.shared.triggerIfFirstTimeUnknown(item: item)
                }
            }
        }
    }

    /// Runs the verified `ForcedAligner` fast path through `SongAudioListener.autoAlign(..., wordTimingWithoutListening: true)`
    /// so every fast path consistently applies:
    /// `stripCreditHeaderLines` + `uncensoredLyrics` -> `ForcedAligner` -> `SongAudioListener.alignerPublishedVerdict`
    /// -> `insertSpokenDialogueAndBreaks` + `addingHeldEnding`.
    /// Returns finalized `ResolvedTrackLyrics` only when `ForcedAligner` succeeded AND passed `alignerPublishedVerdict`;
    /// returns `nil` otherwise so callers cleanly fall through to Whisper.
    private func runVerifiedAlignerFastPath(
        candidate: ResolvedTrackLyrics,
        item: MediaItem,
        cacheKey key: String,
        vocalCurve: VocalEnvelope?,
        expectedDuration: Double?,
        matchScore: Double?,
        logTag: String
    ) async -> ResolvedTrackLyrics? {
        guard !item.isHLS, !item.relativePath.hasPrefix("__remote__/") else { return nil }
        let cleanedAttr: String? = candidate.attributionText?
            .replacingOccurrences(of: " · word timing model", with: "")
            .replacingOccurrences(of: " · published timing locked", with: "")
        let prepared = ResolvedTrackLyrics(
            cacheKey: key,
            trackTitle: candidate.trackTitle,
            artistName: candidate.artistName,
            isTimeSynced: candidate.isTimeSynced,
            sourceLabel: candidate.sourceLabel,
            attributionText: cleanedAttr,
            syncedOffsetSeconds: candidate.syncedOffsetSeconds,
            tempoScale: candidate.tempoScale,
            expectedDurationSeconds: candidate.expectedDurationSeconds,
            alignmentVersion: candidate.alignmentVersion,
            lyricsModelVersion: candidate.lyricsModelVersion,
            alignerVersion: nil,
            matchScore: candidate.matchScore,
            usedWhisperText: false,
            heardByModel: candidate.heardByModel,
            audioFileSize: candidate.audioFileSize,
            audioFileModTime: candidate.audioFileModTime,
            lines: candidate.lines
        )
        let aligned = await SongAudioListener.autoAlign(
            lyrics: prepared,
            heard: nil,
            fileURL: item.fileURL,
            precomputedCurve: vocalCurve,
            wordTimingWithoutListening: true
        )
        guard !Task.isCancelled else { return nil }
        let attr = aligned.attributionText ?? ""
        let acceptedByAligner = attr.contains("word timing model") && !attr.contains("published timing locked")
        guard acceptedByAligner else { return nil }
        DebugLogBuffer.shared.append("MJRM \(logTag) fast-path ForcedAligner verified (skipped Whisper)")
        return ResolvedTrackLyrics(
            cacheKey: key,
            trackTitle: aligned.trackTitle,
            artistName: aligned.artistName,
            isTimeSynced: aligned.isTimeSynced,
            sourceLabel: aligned.sourceLabel,
            attributionText: aligned.attributionText,
            syncedOffsetSeconds: aligned.syncedOffsetSeconds,
            tempoScale: aligned.tempoScale,
            expectedDurationSeconds: expectedDuration ?? aligned.expectedDurationSeconds,
            alignmentVersion: Self.currentAlignmentVersion,
            lyricsModelVersion: WhisperTranscriptionEngine.currentModelVersion,
            alignerVersion: ForcedAligner.currentAlignerVersion,
            matchScore: matchScore ?? 1.0,
            usedWhisperText: false,
            heardByModel: true,
            audioFileSize: aligned.audioFileSize,
            audioFileModTime: aligned.audioFileModTime,
            lines: aligned.lines
        )
    }

    private nonisolated static func canRunHeavyLyricsPass() async -> Bool {
        guard ProcessInfo.processInfo.thermalState != .critical else { return false }
        if BGProcessingMLAllowance.isActive { return true }
        return await MainActor.run { UIApplication.shared.applicationState != .background }
    }

    private func startCachedLyricsRecheckRefinement(
        for item: MediaItem,
        key: String,
        cached disk: ResolvedTrackLyrics
    ) {
        // Lyric timing turned off in Settings: never loop "Refining timing..." on cached lyrics.
        guard AppSettings.isLyricAnalysisEnabled,
              ProcessInfo.processInfo.thermalState != .critical,
              UIApplication.shared.applicationState != .background || BGProcessingMLAllowance.isActive else { return }
        activeRefinementTask?.cancel()
        beginRefinement(key)
        activeRefinementTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            var keepPending = false
            defer { self.finishRefinement(key, item: item, completed: !Task.isCancelled, keepPending: keepPending) }
            await PlaybackStartGate.waitForPlaybackToStart()
            await SongIdentificationService.waitUntilImportsFinish()
            guard !Task.isCancelled, await Self.canRunHeavyLyricsPass() else { return }
            let rebuild = Self.isTranscriptBuilt(disk)
            let isLegacyStudioCache = disk.sourceLabel.contains("Studio")
                || disk.attributionText?.contains("Kugou") == true
                || disk.attributionText?.contains("NetEase") == true
            let needsFreshCandidates = rebuild || Self.cachedLyricsNeedFreshCandidates(disk, title: item.displayTitle)
            let isDotsOnly = Self.isDotsOnlyLyrics(disk)
            // Fast-path for already-fetched duration-locked published lyrics: verify title/artist via
            // `selectVerifiedLyrics` then word-time through `SongAudioListener.autoAlign` (~5-10s).
            if !rebuild && !isLegacyStudioCache && !needsFreshCandidates && !isDotsOnly,
               !disk.sourceLabel.contains("Transcribed"),
               !disk.sourceLabel.contains("Full-Song") {
                let fastLangCtx = SongAudioListener.detectLanguageContext(title: item.displayTitle, artist: item.artist)
                if let verified = await self.selectVerifiedLyrics(
                    from: [disk],
                    targetTitle: item.displayTitle,
                    targetArtist: item.artist ?? "",
                    targetDuration: item.durationSeconds,
                    heard: nil,
                    isNonEnglish: fastLangCtx.isNonEnglish,
                    englishASROnForeignTrack: false,
                    vocalCurve: nil
                ),
                   let locked = Self.lyricsMadeForThisRecording([verified], duration: item.durationSeconds) {
                    if let finalized = await self.runVerifiedAlignerFastPath(
                        candidate: locked,
                        item: item,
                        cacheKey: key,
                        vocalCurve: nil,
                        expectedDuration: locked.expectedDurationSeconds,
                        matchScore: disk.matchScore ?? 1.0,
                        logTag: "disk-recheck"
                    ) {
                        if self.cachedLyrics(forKey: key)?.sourceLabel.localizedCaseInsensitiveContains("Custom") == true {
                            return
                        }
                        self.storeAlignedLyrics(finalized, for: item)
                        return
                    }
                    guard !Task.isCancelled else { return }
                }
            }
            let summary = await SongAudioListener.listenWithSummary(
                to: item.fileURL,
                titleHint: item.displayTitle,
                artistHint: item.artist,
                allowModelDownload: false,
                skipBackupWhenModelCanListenLater: true
            )
            guard !Task.isCancelled else { return }
            // Lyrics the app wrote itself are written again from what the model hears now. Without the
            // model, what's saved stays.
            if summary.listenedBy == .waitingForModel {
                self.waitingForModelKeys.insert(key)
                keepPending = true
                return
            }
            if rebuild, summary.listenedBy != .model {
                keepPending = true
                return
            }
            let heard: [HeardWord]? = summary.words.isEmpty ? nil : summary.words
            let langCtx = SongAudioListener.detectLanguageContext(title: item.displayTitle, artist: item.artist)
            let isNonEnglish = langCtx.isNonEnglish || {
                guard let lang = summary.detectedLanguage?.lowercased(), !lang.isEmpty else { return false }
                return !lang.hasPrefix("en")
            }()
            var workingDisk = disk
            var isContradicted = false
            if let heard, !rebuild, !disk.sourceLabel.contains("Transcribed"),
               !disk.sourceLabel.contains("Full-Song"),
               !disk.sourceLabel.contains("Custom") {
                let eval = Self.evaluateLineByLine(
                    lyrics: disk,
                    heard: heard,
                    audioDuration: item.durationSeconds
                )
                workingDisk = eval.lyrics
                if eval.shouldFallbackToWhisper {
                    Self.logRejectedLyricsMatch(
                        title: disk.trackTitle,
                        artist: disk.artistName,
                        durationDifference: Self.durationDifference(
                            candidateDuration: disk.expectedDurationSeconds,
                            audioDuration: item.durationSeconds
                        ),
                        coverage: eval.matchScore,
                        reason: String(format: "line-by-line match %.2f < %.2f", eval.matchScore, Self.wholeSongFallbackThreshold)
                    )
                    isContradicted = true
                } else if !isNonEnglish, eval.evaluatedLines < 4,
                          case .contradicted = await SongAudioListener.verdictOffMain(heard: heard, lyrics: disk) {
                    isContradicted = true
                }
            }
            if !isContradicted && !isLegacyStudioCache && !needsFreshCandidates && (workingDisk.isTimeSynced || workingDisk.lines.count >= 4) {
                let reAligned = await SongAudioListener.autoAlign(lyrics: workingDisk, heard: heard, fileURL: item.fileURL)
                guard !Task.isCancelled else { return }
                self.storeAlignedLyrics(reAligned, for: item, heard: heard)
            } else {
                let updatedOk = await self.fetchAndAlignDuringImport(
                    item: item,
                    title: item.displayTitle,
                    artist: item.artist ?? "",
                    duration: item.durationSeconds,
                    heard: heard,
                    listenedBy: summary.listenedBy
                )
                if !updatedOk && !Task.isCancelled {
                    if self.waitingForModelKeys.contains(key)
                        || (isDotsOnly && summary.listenedBy != .model && SongIdentificationService.isImportInProgress()) {
                        keepPending = true
                    } else if rebuild || isDotsOnly {
                        // Nothing better came out of it (and we are not waiting for the model):
                        // keep what's saved and mark it checked so it doesn't loop on every play.
                        var kept = disk
                        kept.heardByModel = true
                        kept.lyricsModelVersion = WhisperTranscriptionEngine.currentModelVersion
                        kept.alignerVersion = ForcedAligner.currentAlignerVersion
                        self.storeAlignedLyrics(kept, for: item)
                    } else if !isContradicted && (workingDisk.isTimeSynced || workingDisk.lines.count >= 4) {
                        let reAligned = await SongAudioListener.autoAlign(lyrics: workingDisk, heard: heard, fileURL: item.fileURL)
                        guard !Task.isCancelled else { return }
                        self.storeAlignedLyrics(reAligned, for: item, heard: heard)
                    }
                }
            }
        }
    }

    /// Full-song transcription with the on-device speech model allowed to load (or download once), used when the
    /// vocal curve shows singing but the quick playback listen heard nothing. Replaces the temporary dots with
    /// synced vocal/adlib lines, or settles on the instrumental timeline once transcription is genuinely empty.
    private func scheduleVocalTranscriptionRescue(
        item: MediaItem,
        rawTitle: String,
        rawArtist: String,
        candidates: [ResolvedTrackLyrics]
    ) {
        guard AppSettings.isLyricAnalysisEnabled,
              ProcessInfo.processInfo.thermalState != .critical,
              UIApplication.shared.applicationState != .background || BGProcessingMLAllowance.isActive else { return }
        activeRefinementTask?.cancel()
        let refineKey = cacheKey(for: item)
        beginRefinement(refineKey)
        activeRefinementTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            var keepPending = false
            defer { self.finishRefinement(refineKey, item: item, completed: !Task.isCancelled, keepPending: keepPending) }
            await PlaybackStartGate.waitForPlaybackToStart()
            guard !Task.isCancelled, await Self.canRunHeavyLyricsPass() else { return }
            if !candidates.isEmpty {
                let fastLangCtx = SongAudioListener.detectLanguageContext(
                    title: rawTitle,
                    artist: rawArtist.isEmpty ? nil : rawArtist
                )
                if let verified = await self.selectVerifiedLyrics(
                    from: candidates,
                    targetTitle: rawTitle,
                    targetArtist: rawArtist,
                    targetDuration: item.durationSeconds,
                    heard: nil,
                    isNonEnglish: fastLangCtx.isNonEnglish,
                    englishASROnForeignTrack: false,
                    vocalCurve: nil
                ),
                   let locked = Self.lyricsMadeForThisRecording([verified], duration: item.durationSeconds) {
                    if let finalized = await self.runVerifiedAlignerFastPath(
                        candidate: locked,
                        item: item,
                        cacheKey: refineKey,
                        vocalCurve: nil,
                        expectedDuration: locked.expectedDurationSeconds,
                        matchScore: 1.0,
                        logTag: "vocal-rescue"
                    ) {
                        if self.cachedLyrics(forKey: refineKey)?.sourceLabel.localizedCaseInsensitiveContains("Custom") == true {
                            return
                        }
                        self.storeAlignedLyrics(finalized, for: item)
                        return
                    }
                    guard !Task.isCancelled else { return }
                }
            }
            let summary = await SongAudioListener.listenWithSummary(
                to: item.fileURL,
                titleHint: rawTitle,
                artistHint: rawArtist.isEmpty ? nil : rawArtist,
                allowModelDownload: true,
                skipBackupWhenModelCanListenLater: true
            )
            guard !Task.isCancelled else { return }
            if summary.listenedBy == .waitingForModel {
                waitingForModelKeys.insert(refineKey)
                keepPending = true
                return
            }
            let langCtx = SongAudioListener.detectLanguageContext(
                title: rawTitle,
                artist: rawArtist.isEmpty ? nil : rawArtist
            )
            let isNonEnglish = langCtx.isNonEnglish || {
                guard let lang = summary.detectedLanguage?.lowercased(), !lang.isEmpty else { return false }
                return !lang.hasPrefix("en")
            }()
            let englishASROnForeignTrack = isNonEnglish && (summary.detectedLanguage?.lowercased().hasPrefix("en") ?? false)
            _ = await self.fetchAndAlignDuringImport(
                item: item,
                title: rawTitle,
                artist: rawArtist,
                duration: item.durationSeconds,
                heard: summary.words.isEmpty ? nil : summary.words,
                prefetchedCandidates: candidates.isEmpty ? nil : candidates,
                isNonEnglish: isNonEnglish,
                englishASROnForeignTrack: englishASROnForeignTrack,
                allowTranscriptionRescue: false,
                listenedBy: summary.listenedBy
            )
        }
    }

    /// Cached lyrics made only of instrumental-break dots (no text lines).
    nonisolated static func isDotsOnlyLyrics(_ lyrics: ResolvedTrackLyrics) -> Bool {
        !lyrics.lines.isEmpty && lyrics.lines.allSatisfy {
            $0.isInstrumentalBreak || $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Whether a stale cached entry must be rebuilt from freshly fetched candidates rather than re-aligned in place.
    nonisolated static func cachedLyricsNeedFreshCandidates(_ lyrics: ResolvedTrackLyrics, title: String) -> Bool {
        if lyrics.sourceLabel.localizedCaseInsensitiveContains("Custom") { return false }
        if isDotsOnlyLyrics(lyrics) {
            return !SongAudioListener.hasInstrumentalFilenameHint(title)
        }
        // Before version 12, published lyrics could have whole verses swapped for speech-model guesses
        // ("A (e) A (e)" on Hot); rebuild them once from the original lyrics.
        if lyrics.alignmentVersion < 12 && isScorableSyncedLyrics(lyrics) {
            return true
        }
        // Lines built from speech-model junk ("[Music]", "hhhhhh…", Telugu loops on an English song) must be redone.
        if SongAudioListener.lyricsContainTranscriptJunk(lyrics) {
            return true
        }
        let attribution = (lyrics.attributionText ?? "").lowercased()
        return attribution.contains("section-dtw") || lyrics.sourceLabel.lowercased().contains("auto-aligned")
    }

    /// Plain-language reasons each candidate lost, for the Sync & Song ID diagnostics export.
    nonisolated static func rejectionReasons(for candidates: [ResolvedTrackLyrics], targetArtist: String) -> [String] {
        let cleanTarget = targetArtist
            .replacingOccurrences(of: #"(?i)\s*-\s*topic$|vevo$|\s+official$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return candidates.prefix(8).map { cand in
            let who = "\(cand.trackTitle) — \(cand.artistName)"
            if !cleanTarget.isEmpty && !areArtistsCompatible(target: cleanTarget, candidate: cand.artistName) {
                return "\(who): artist mismatch vs \(cleanTarget)"
            }
            return "\(who): not confirmed by audio/timing"
        }
    }

    private static func recordLyricsSelection(
        item: MediaItem,
        candidates: [ResolvedTrackLyrics],
        targetArtist: String,
        heardWordCount: Int,
        fallback: String,
        rescueNote: String?
    ) {
        SyncDiagnosticsService.shared.updateTrack(relativePath: item.relativePath, fileName: item.fileName) { diag in
            if !candidates.isEmpty {
                diag.rejectedLyricsReasons = rejectionReasons(for: candidates, targetArtist: targetArtist)
            }
            diag.heardWordCount = heardWordCount
            diag.lyricsFallback = fallback
            if let rescueNote { diag.transcriptionRescue = rescueNote }
        }
    }

    /// Lyrics whose timing came from a published/aligned source (not built from the transcript itself),
    /// so comparing them with what the speech model heard is a meaningful accuracy check.
    nonisolated static func isScorableSyncedLyrics(_ lyrics: ResolvedTrackLyrics) -> Bool {
        guard lyrics.isTimeSynced, !isDotsOnlyLyrics(lyrics) else { return false }
        let label = lyrics.sourceLabel.lowercased()
        return !(label.contains("full-song") || label.contains("adlib") || label.contains("instrumental") || label.contains("transcribed"))
    }

    private static func recordSyncAccuracy(item: MediaItem, lyrics: ResolvedTrackLyrics, heard: [HeardWord], source: String) async {
        let report = await Task.detached(priority: .utility) {
            SongAudioListener.syncAccuracyReport(lyrics: lyrics, heard: heard)
        }.value
        SyncDiagnosticsService.shared.updateTrack(relativePath: item.relativePath, fileName: item.fileName) { diag in
            diag.syncMatchedLines = "\(report.matchedLines)/\(report.totalLines)"
            diag.syncMedianOffsetSeconds = report.medianOffsetSeconds.map { ($0 * 100).rounded() / 100 }
            diag.syncP90OffsetSeconds = report.p90AbsOffsetSeconds.map { ($0 * 100).rounded() / 100 }
            diag.syncScoreSource = source
            diag.heardWordCount = heard.count
        }
    }

    /// One background listen per song (when the speech model is already on the phone) to score how well the
    /// cached lyrics line up, so every song gets a measured sync error in the diagnostics export.
    /// The first synced candidate published for this exact recording (length within 1.5 s), if any.
    nonisolated static func lyricsMadeForThisRecording(_ candidates: [ResolvedTrackLyrics], duration: Double?) -> ResolvedTrackLyrics? {
        candidates.first { SongAudioListener.isDurationMatchedSyncedLyrics($0, audioDuration: duration) }
    }

    private func scheduleSyncAccuracyCheckIfNeeded(item: MediaItem, lyrics: ResolvedTrackLyrics) {
        guard Self.isScorableSyncedLyrics(lyrics),
              !item.isHLS,
              !item.relativePath.hasPrefix("__remote__/"),
              !syncCheckedPaths.contains(item.relativePath),
              SyncDiagnosticsService.shared.entry(for: item.relativePath)?.syncMatchedLines == nil else {
            return
        }
        syncCheckedPaths.insert(item.relativePath)
        activeSyncCheckTask?.cancel()
        activeSyncCheckTask = Task {
            // A debug measurement only: it never runs the speech model just for itself (that heated the phone on
            // every replay); it uses a listen that already happened.
            guard await WhisperTranscriptionEngine.shared.hasRecentTranscript(for: item.fileURL) else { return }
            let summary = await SongAudioListener.listenWithSummary(
                to: item.fileURL,
                titleHint: item.displayTitle,
                artistHint: item.artist,
                allowModelDownload: false
            )
            guard !Task.isCancelled, !summary.words.isEmpty else { return }
            await Self.recordSyncAccuracy(item: item, lyrics: lyrics, heard: summary.words, source: "playback check")
        }
    }

    private func scheduleBackgroundLyricsRefinement(
        item: MediaItem,
        cacheKey key: String,
        rawTitle: String,
        rawArtist: String,
        candidates: [ResolvedTrackLyrics],
        vocalCurve: VocalEnvelope?,
        skipAlignerFastPath: Bool = false
    ) {
        // Lyric timing turned off in Settings: the song stays as it is and gets timed once it's back on.
        guard AppSettings.isLyricAnalysisEnabled else { return }
        activeRefinementTask?.cancel()
        beginRefinement(key)
        activeRefinementTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            var keepPending = false
            defer { self.finishRefinement(key, item: item, completed: !Task.isCancelled, keepPending: keepPending) }
            await PlaybackStartGate.waitForPlaybackToStart()
            await SongIdentificationService.waitUntilImportsFinish()
            guard !Task.isCancelled else { return }

            // Avoid running duplicate Whisper/Aligner jobs while SongIdentificationService is already analyzing this track.
            if SongIdentificationService.shared.isIdentifying(item) && !SongIdentificationService.shared.isPausedForHeat {
                for _ in 0..<20 {
                    guard !Task.isCancelled else { return }
                    if !SongIdentificationService.shared.isIdentifying(item) { break }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                guard !Task.isCancelled else { return }
                if let existing = cachedLyrics(forKey: key),
                   existing.alignmentVersion >= Self.currentAlignmentVersion,
                   !Self.needsModelUpgradeRecheck(existing, for: item) {
                    if currentLyrics?.cacheKey == key { currentLyrics = existing }
                    return
                }
            }

            // Fast-path for exact duration-locked published lyrics: verify via `selectVerifiedLyrics` then
            // word-time directly with `ForcedAligner` through `SongAudioListener.autoAlign` (~5-10s) and
            // only run the 632 MB Whisper pass if alignment disagrees or isn't ready.
            if !skipAlignerFastPath, !candidates.isEmpty {
                let fastLangCtx = SongAudioListener.detectLanguageContext(
                    title: rawTitle,
                    artist: rawArtist.isEmpty ? nil : rawArtist
                )
                if let verified = await selectVerifiedLyrics(
                    from: candidates,
                    targetTitle: rawTitle,
                    targetArtist: rawArtist,
                    targetDuration: item.durationSeconds,
                    heard: nil,
                    isNonEnglish: fastLangCtx.isNonEnglish,
                    englishASROnForeignTrack: false,
                    vocalCurve: vocalCurve
                ),
                   let locked = Self.lyricsMadeForThisRecording([verified], duration: item.durationSeconds) {
                    if let finalized = await runVerifiedAlignerFastPath(
                        candidate: locked,
                        item: item,
                        cacheKey: key,
                        vocalCurve: vocalCurve,
                        expectedDuration: locked.expectedDurationSeconds,
                        matchScore: 1.0,
                        logTag: "bg-refinement"
                    ) {
                        let existing = cachedLyrics(forKey: key)
                        if existing?.sourceLabel.localizedCaseInsensitiveContains("Custom") == true {
                            return
                        }
                        storeAlignedLyrics(finalized, for: item)
                        return
                    }
                    guard !Task.isCancelled else { return }
                }
            }

            let summary = await Self.listenSummaryBounded(
                to: item.fileURL,
                titleHint: rawTitle,
                artistHint: rawArtist.isEmpty ? nil : rawArtist,
                maxSeconds: 15 * 60,
                timeoutSeconds: 40.0
            )
            guard !Task.isCancelled else { return }
            if summary.listenedBy == .waitingForModel {
                // The published lyrics show as they are; the models check and time them when the app is open.
                waitingForModelKeys.insert(key)
                keepPending = true
                return
            }

            if summary.words.isEmpty {
                let lockedCandidates = candidates.filter {
                    SongAudioListener.isDurationMatchedSyncedLyrics($0, audioDuration: item.durationSeconds)
                }
                if !lockedCandidates.isEmpty,
                   let chosen = await selectVerifiedLyrics(
                       from: lockedCandidates,
                       targetTitle: rawTitle,
                       targetArtist: rawArtist,
                       targetDuration: item.durationSeconds,
                       heard: nil,
                       isNonEnglish: SongAudioListener.detectLanguageContext(
                           title: rawTitle, artist: rawArtist.isEmpty ? nil : rawArtist).isNonEnglish,
                       englishASROnForeignTrack: false,
                       vocalCurve: vocalCurve
                   ),
                   let locked = Self.lyricsMadeForThisRecording([chosen], duration: item.durationSeconds) {
                    DebugLogBuffer.shared.append("MJRM lyrics fit this recording (no heard words): word timing only")
                    let timed = await SongAudioListener.autoAlign(
                        lyrics: locked,
                        heard: nil,
                        fileURL: item.fileURL,
                        precomputedCurve: vocalCurve,
                        wordTimingWithoutListening: true
                    )
                    guard !Task.isCancelled else { return }
                    if let existing = cachedLyrics(forKey: key), existing.sourceLabel.localizedCaseInsensitiveContains("Custom") {
                        return
                    }
                    storeAlignedLyrics(timed, for: item)
                }
                return
            }

            let heard = summary.words
            let langCtx = SongAudioListener.detectLanguageContext(
                title: rawTitle,
                artist: rawArtist.isEmpty ? nil : rawArtist
            )
            let isNonEnglish = langCtx.isNonEnglish || {
                guard let lang = summary.detectedLanguage?.lowercased(), !lang.isEmpty else { return false }
                return !lang.hasPrefix("en")
            }()
            let englishASROnForeignTrack = isNonEnglish && (summary.detectedLanguage?.lowercased().hasPrefix("en") ?? false)

            var refinedCandidate = await selectVerifiedLyrics(
                from: candidates,
                targetTitle: rawTitle,
                targetArtist: rawArtist,
                targetDuration: item.durationSeconds,
                heard: heard,
                isNonEnglish: isNonEnglish,
                englishASROnForeignTrack: englishASROnForeignTrack,
                vocalCurve: vocalCurve
            )
            if refinedCandidate == nil, heard.count >= Self.minimumHeardWordsForCoverageCheck {
                refinedCandidate = await findVerifiedLRCLIBCandidateFromHeard(
                    cacheKey: key,
                    song: rawTitle,
                    artist: rawArtist,
                    duration: item.durationSeconds,
                    heard: heard
                )
            }

            // Line-by-line check on the best downloaded candidate (even if a remix/sped-up upload had a
            // lower global coverage score) before ever falling back to Whisper's text for the whole song.
            var finalHeard = heard
            var fallbackMatchScore: Double? = nil
            if refinedCandidate == nil, let bestDownloaded = candidates.first(where: { !$0.lines.isEmpty }) {
                var eval = Self.evaluateLineByLine(
                    lyrics: bestDownloaded,
                    heard: finalHeard,
                    audioDuration: item.durationSeconds
                )
                if eval.shouldFallbackToWhisper {
                    // Re-transcribe once with the downloaded lines before each 30 s window as the hint
                    // (see LyricHint) so remixes / sped-up takes / different mixes get a fair second pass.
                    let hintLines = bestDownloaded.lines
                        .filter { !$0.isInstrumentalBreak && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                        .map { LyricHint.Line(text: $0.text, time: $0.startTime) }
                    let hintedSummary = await Self.listenSummaryBounded(
                        to: item.fileURL,
                        titleHint: rawTitle,
                        artistHint: rawArtist.isEmpty ? nil : rawArtist,
                        maxSeconds: 15 * 60,
                        timeoutSeconds: 40.0,
                        lyricHintLines: bestDownloaded.isTimeSynced ? hintLines : nil
                    )
                    guard !Task.isCancelled else { return }
                    if !hintedSummary.words.isEmpty {
                        finalHeard = hintedSummary.words
                        eval = Self.evaluateLineByLine(
                            lyrics: bestDownloaded,
                            heard: finalHeard,
                            audioDuration: item.durationSeconds
                        )
                    }
                }
                if !eval.shouldFallbackToWhisper {
                    refinedCandidate = eval.lyrics
                } else {
                    fallbackMatchScore = eval.matchScore
                }
            } else if let candidate = refinedCandidate {
                let eval = Self.evaluateLineByLine(
                    lyrics: candidate,
                    heard: finalHeard,
                    audioDuration: item.durationSeconds
                )
                if !eval.shouldFallbackToWhisper {
                    refinedCandidate = eval.lyrics
                } else {
                    fallbackMatchScore = eval.matchScore
                    refinedCandidate = nil
                }
            }

            if var refined = refinedCandidate {
                refined = await SongAudioListener.autoAlign(
                    lyrics: refined,
                    heard: finalHeard,
                    fileURL: item.fileURL,
                    precomputedCurve: vocalCurve
                )
                guard !Task.isCancelled else { return }
                if let existing = cachedLyrics(forKey: key),
                   existing.sourceLabel.localizedCaseInsensitiveContains("Custom") {
                    return
                }
                storeAlignedLyrics(refined, for: item, heard: finalHeard)
                return
            }

            if finalHeard.count >= Self.minimumHeardWordsForCoverageCheck || !englishASROnForeignTrack {
                let split = splitArtistAndSong(rawTitle: rawTitle, rawArtist: rawArtist)
                if let heardLines = SongAudioListener.buildSyncedLyricsFromHeard(
                    finalHeard,
                    trackTitle: split.song.isEmpty ? item.displayTitle : split.song,
                    artistName: split.artist.isEmpty ? item.displayArtist : split.artist,
                    cacheKey: key,
                    duration: item.durationSeconds
                ) {
                    var transcribed = await SongAudioListener.recheckedWithWordTiming(heardLines, fileURL: item.fileURL)
                    transcribed.usedWhisperText = true
                    transcribed.heardByModel = summary.listenedBy == .model
                    transcribed.matchScore = fallbackMatchScore ?? 0.25
                    transcribed.lyricsModelVersion = WhisperTranscriptionEngine.currentModelVersion
                    guard !Task.isCancelled else { return }
                    if let existing = cachedLyrics(forKey: key),
                       existing.sourceLabel.localizedCaseInsensitiveContains("Custom") {
                        return
                    }
                    storeAlignedLyrics(transcribed, for: item, heard: finalHeard)
                }
            }
        }
    }

    private static func extractVocalCurveBounded(for fileURL: URL, timeoutSeconds: Double) async -> VocalEnvelope? {
        let curveTask = Task {
            await SongAudioListener.extractVocalCurve(for: fileURL)
        }
        let timerTask = Task {
            let ns = UInt64(max(0.5, timeoutSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            curveTask.cancel()
        }
        let curve = await curveTask.value
        timerTask.cancel()
        return curve
    }

    private static func listenSummaryBounded(
        to fileURL: URL,
        titleHint: String?,
        artistHint: String?,
        maxSeconds: Double,
        timeoutSeconds: Double,
        lyricHintLines: [LyricHint.Line]? = nil
    ) async -> SongAudioListener.ListenSummary {
        final class SummaryGate: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            private var stored: SongAudioListener.ListenSummary?
            private var cont: CheckedContinuation<SongAudioListener.ListenSummary, Never>?
            private var lastProgressAt = Date()

            func noteProgress() {
                lock.lock()
                lastProgressAt = Date()
                lock.unlock()
            }

            func secondsSinceLastProgress() -> TimeInterval {
                lock.lock()
                defer { lock.unlock() }
                return Date().timeIntervalSince(lastProgressAt)
            }

            func isDone() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return done
            }

            func wait(_ c: CheckedContinuation<SongAudioListener.ListenSummary, Never>) {
                lock.lock()
                if done, let s = stored {
                    stored = nil
                    lock.unlock()
                    c.resume(returning: s)
                    return
                }
                cont = c
                lock.unlock()
            }

            func resolve(_ s: SongAudioListener.ListenSummary) {
                lock.lock()
                guard !done else {
                    lock.unlock()
                    return
                }
                done = true
                let c = cont
                cont = nil
                if c == nil { stored = s }
                lock.unlock()
                c?.resume(returning: s)
            }
        }

        let emptyFallback = SongAudioListener.ListenSummary(words: [], detectedLanguage: nil, isMostlyInstrumental: false)
        if await SongIdentificationService.isImportInProgress() {
            return emptyFallback
        }
        let gate = SummaryGate()
        let workTask = Task {
            let summary = await SongAudioListener.listenWithSummary(
                to: fileURL,
                titleHint: titleHint,
                artistHint: artistHint,
                maxSeconds: maxSeconds,
                allowModelDownload: false,
                lyricHintLines: lyricHintLines,
                skipBackupWhenModelCanListenLater: true,
                onProgress: { _, _, _ in
                    gate.noteProgress()
                }
            )
            gate.resolve(summary)
        }
        let timerTask = Task {
            // Inactivity-based timeout: never cut off active alignment at 40s while chunk progress is advancing;
            // only abort if stalled with no progress for `timeoutSeconds` or exceeding a generous hard ceiling.
            let stallLimit = max(1.0, timeoutSeconds)
            let hardCeiling = max(stallLimit * 4.0, 240.0)
            let started = Date()
            while !Task.isCancelled && !gate.isDone() {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled && !gate.isDone() else { return }
                if gate.secondsSinceLastProgress() >= stallLimit || Date().timeIntervalSince(started) >= hardCeiling {
                    workTask.cancel()
                    gate.resolve(emptyFallback)
                    return
                }
            }
        }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<SongAudioListener.ListenSummary, Never>) in
                gate.wait(c)
            }
        } onCancel: {
            timerTask.cancel()
            workTask.cancel()
            gate.resolve(emptyFallback)
        }
        timerTask.cancel()
        return result
    }

    func installLyrics(_ lyrics: ResolvedTrackLyrics, for item: MediaItem) {
        let key = cacheKey(for: item)
        let sig: (size: Int64, modTime: TimeInterval)? = item.relativePath.hasPrefix("__remote__/")
            ? nil
            : Self.audioFileSignature(for: item.fileURL, bypassCache: true)
        let normalized = ResolvedTrackLyrics(
            cacheKey: key,
            trackTitle: lyrics.trackTitle,
            artistName: lyrics.artistName,
            isTimeSynced: lyrics.isTimeSynced,
            sourceLabel: lyrics.sourceLabel,
            attributionText: lyrics.attributionText,
            syncedOffsetSeconds: lyrics.syncedOffsetSeconds,
            tempoScale: lyrics.tempoScale,
            expectedDurationSeconds: lyrics.expectedDurationSeconds,
            alignmentVersion: Self.currentAlignmentVersion,
            lyricsModelVersion: lyrics.lyricsModelVersion ?? WhisperTranscriptionEngine.currentModelVersion,
            alignerVersion: lyrics.alignerVersion ?? ForcedAligner.currentAlignerVersion,
            matchScore: lyrics.matchScore,
            usedWhisperText: lyrics.usedWhisperText,
            heardByModel: lyrics.heardByModel,
            audioFileSize: lyrics.audioFileSize ?? sig?.size,
            audioFileModTime: lyrics.audioFileModTime ?? sig?.modTime,
            lines: lyrics.lines
        )
        setCachedLyrics(normalized, forKey: key)
        saveToDisk(normalized)
        if finalizingKey == key {
            finalizingKey = nil
        }
        if MediaManager.shared.currentItem?.relativePath == item.relativePath {
            currentLoadingKey = nil
            currentLyrics = normalized
            lastError = nil
        }
        applyGeniusArtworkIfMissing(for: item, lyrics: normalized)
    }

    /// Collects candidates from all lyrics sources and picks the version-verified match for this audio.
    func fetchVerifiedLyricsCandidate(
        item: MediaItem,
        title: String,
        artist: String,
        duration: Double?,
        heard: [HeardWord]?,
        isNonEnglish: Bool = false,
        englishASROnForeignTrack: Bool = false
    ) async -> (lyrics: ResolvedTrackLyrics, confirmedByAudio: Bool)? {
        let candidates = await prefetchCandidatesForImport(
            item: item,
            title: title,
            artist: artist,
            duration: duration
        )
        guard !candidates.isEmpty else { return nil }
        return await selectVerifiedCandidateOffMain(
            from: candidates,
            targetTitle: title,
            targetArtist: artist,
            targetDuration: duration,
            heard: heard,
            isNonEnglish: isNonEnglish,
            englishASROnForeignTrack: englishASROnForeignTrack
        )
    }

    func fetchOfficialLyricsCandidate(
        cacheKey: String,
        song: String,
        artist: String,
        duration: Double?
    ) async -> ResolvedTrackLyrics? {
        if let lrclib = await fetchFromLRCLIB(
            cacheKey: cacheKey,
            song: song,
            artist: artist,
            rawTitle: song,
            duration: duration
        ) {
            return lrclib
        }
        return await fetchFromGenius(cacheKey: cacheKey, song: song, artist: artist)
    }

    func adjustTimingOffset(by delta: Double) {
        guard var lyrics = currentLyrics, lyrics.isTimeSynced else { return }
        lyrics.syncedOffsetSeconds = (delta == 0) ? 0 : (lyrics.syncedOffsetSeconds + delta)
        currentLyrics = lyrics
        setCachedLyrics(lyrics, forKey: lyrics.cacheKey)
        saveToDisk(lyrics)
    }

    func resetTimingOffset() {
        guard var lyrics = currentLyrics, lyrics.isTimeSynced else { return }
        lyrics.syncedOffsetSeconds = 0
        lyrics.tempoScale = 1.0
        currentLyrics = lyrics
        setCachedLyrics(lyrics, forKey: lyrics.cacheKey)
        saveToDisk(lyrics)
        aiStatusMessage = "Timing reset to default"
    }

    func toggleDurationTempoFit(for item: MediaItem) {
        guard var lyrics = currentLyrics, lyrics.isTimeSynced,
              let trackDur = item.durationSeconds, trackDur > 15,
              let lrcDur = lyrics.expectedDurationSeconds, lrcDur > 15 else {
            return
        }
        if abs(lyrics.tempoScale - 1.0) > 0.02 {
            lyrics.tempoScale = 1.0
            lyrics.syncedOffsetSeconds = 0
            aiStatusMessage = "Reset tempo speed fit (1.0x)"
        } else {
            let ratio = lrcDur / trackDur
            let clampedRatio = min(1.45, max(0.65, ratio))
            lyrics.tempoScale = clampedRatio
            aiStatusMessage = String(format: "Matched speed (%.2fx)", clampedRatio)
        }
        currentLyrics = lyrics
        setCachedLyrics(lyrics, forKey: lyrics.cacheKey)
        saveToDisk(lyrics)
    }

    func recognizeAndAlignWithAI(
        for item: MediaItem,
        playbackTime: Double,
        equalizerPlayer: EqualizerAudioPlayer,
        isEQPlaying: Bool,
        playbackRate: Float,
        forceReidentify: Bool = false
    ) {
        guard !isAIRecognizing else { return }
        let key = cacheKey(for: item)
        activeAITask?.cancel()
        activeRefinementTask?.cancel()
        activeAITaskKey = key
        isAIRecognizing = true
        aiStatusRelativePath = item.relativePath
        aiErrorMessage = nil
        aiStatusMessage = "Listening across full song..."

        let existingLyrics = (currentLyrics?.cacheKey == key) ? currentLyrics : nil

        activeAITask = Task {
            let outcome = await LiveAudioLyricsAI.recognizeAndAlign(
                item: item,
                cacheKey: key,
                playbackTime: playbackTime,
                currentLyrics: existingLyrics,
                equalizerPlayer: equalizerPlayer,
                isEQPlaying: isEQPlaying,
                playbackRate: playbackRate,
                forceReidentify: forceReidentify
            ) { [weak self] stepText in
                guard let self, MediaManager.shared.currentItem?.relativePath == item.relativePath else { return }
                self.aiStatusRelativePath = item.relativePath
                self.aiStatusMessage = stepText
            }
            guard !Task.isCancelled else {
                if self.activeAITaskKey == key {
                    self.activeAITaskKey = nil
                }
                return
            }
            isAIRecognizing = false
            activeAITaskKey = nil

            let isStillCurrentTrack = MediaManager.shared.currentItem?.relativePath == item.relativePath
            if isStillCurrentTrack {
                aiStatusRelativePath = item.relativePath
                aiStatusMessage = outcome.statusMessage
                aiErrorMessage = outcome.errorMessage
            }

            var effectiveItem = item
            var effectiveKey = key

            if let rawTitle = outcome.identifiedTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawTitle.isEmpty,
               let rawArtist = outcome.identifiedArtist?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawArtist.isEmpty {
                let extracted = ArtistDatabase.extractArtists(
                    rawArtistTag: rawArtist,
                    rawTitle: rawTitle,
                    isArtistVerified: true
                )
                let canonicalArtist = ArtistDatabase.canonicalizeSingle(
                    extracted.primaryArtist.isEmpty ? rawArtist : extracted.primaryArtist
                )
                let cleanTitle = ArtistDatabase.cleanSongTitleForSearch(
                    rawTitle: rawTitle,
                    rawArtistTag: canonicalArtist
                ).songOnly
                let finalTitle = cleanTitle.isEmpty ? rawTitle : cleanTitle
                let inCatalogBefore = ArtistDatabase.lookup(canonicalArtist) != nil
                let resolvedGenre = outcome.identifiedGenre
                    ?? ArtistDatabase.genre(forArtist: canonicalArtist)
                    ?? extracted.genre

                if outcome.isHighConfidence && !inCatalogBefore && !canonicalArtist.isEmpty {
                    ArtistDatabase.registerDynamicArtists([
                        ArtistCatalogEntry(
                            canonicalName: canonicalArtist,
                            genre: resolvedGenre ?? "Pop",
                            aliases: canonicalArtist != rawArtist ? [rawArtist] : [],
                            requiresSeparatedContext: false
                        )
                    ])
                }

                var autoSaved = false
                let existingArtist = item.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let needsArtistFill = ArtistDatabase.isUnknownArtistPlaceholder(existingArtist)
                if outcome.isHighConfidence && (forceReidentify || (!MediaManager.shared.isArtistVerified(for: item) && needsArtistFill)) {
                    MediaManager.shared.confirmVerifiedArtist(
                        for: item,
                        artistName: canonicalArtist,
                        updatedTitle: finalTitle,
                        albumName: outcome.identifiedAlbum,
                        genre: resolvedGenre
                    )
                    autoSaved = true
                    if let refreshed = MediaManager.shared.items.first(where: { $0.relativePath == item.relativePath }) {
                        effectiveItem = refreshed
                        effectiveKey = cacheKey(for: refreshed)
                    }
                }

                lastRecognizedTrackInfo = AIRecognizedTrackInfo(
                    cacheKey: effectiveKey,
                    relativePath: effectiveItem.relativePath,
                    songTitle: finalTitle,
                    artistName: canonicalArtist,
                    genre: resolvedGenre,
                    isHighConfidence: outcome.isHighConfidence,
                    isInArtistDatabase: ArtistDatabase.lookup(canonicalArtist) != nil,
                    transcriptSnippet: outcome.transcriptSnippet,
                    wasAutoSaved: autoSaved
                )
            }

            if let updated = outcome.alignedLyrics {
                if effectiveKey != key {
                    removeCachedLyrics(forKey: key)
                }
                storeAlignedLyrics(updated, for: effectiveItem)
                if isStillCurrentTrack, let saved = cachedLyrics(forKey: effectiveKey) {
                    currentLyrics = saved
                    lastError = nil
                }
            }
        }
    }

    func applyRecognizedMetadata(_ info: AIRecognizedTrackInfo, to item: MediaItem) {
        let canonical = ArtistDatabase.canonicalizeSingle(info.artistName)
        if ArtistDatabase.lookup(canonical) == nil && !canonical.isEmpty {
            ArtistDatabase.registerDynamicArtists([
                ArtistCatalogEntry(
                    canonicalName: canonical,
                    genre: info.genre ?? "Pop",
                    aliases: [],
                    requiresSeparatedContext: false
                )
            ])
        }
        MediaManager.shared.confirmVerifiedArtist(
            for: item,
            artistName: canonical,
            updatedTitle: info.songTitle,
            genre: info.genre
        )
        lastRecognizedTrackInfo = AIRecognizedTrackInfo(
            cacheKey: info.cacheKey,
            relativePath: info.relativePath,
            songTitle: info.songTitle,
            artistName: canonical,
            genre: info.genre,
            isHighConfidence: info.isHighConfidence,
            isInArtistDatabase: true,
            transcriptSnippet: info.transcriptSnippet,
            wasAutoSaved: true
        )
        aiStatusMessage = "Saved to Library & Artist Database: \(canonical) — \(info.songTitle)"
    }

    func autoRecognizeIfAuthorizedAndNeeded(
        for item: MediaItem,
        playbackTime: Double,
        equalizerPlayer: EqualizerAudioPlayer,
        isEQPlaying: Bool,
        playbackRate: Float
    ) {
        guard AppSettings.isLyricAnalysisEnabled, // Settings → Voice Recognition off: never listen on our own
              !SongIdentificationService.isImportInProgress(),
              SFSpeechRecognizer.authorizationStatus() == .authorized,
              !isAIRecognizing,
              currentLoadingKey == nil,
              !SongIdentificationService.shared.isBlockedPendingAI(item),
              !WholeSongAIService.shared.isListening(to: item) else {
            return
        }
        let key = cacheKey(for: item)
        guard !autoAttemptedKeys.contains(key), !waitingForModelKeys.contains(key) else { return }

        let shouldAutoRun: Bool = {
            guard let cur = currentLyrics, cur.cacheKey == key else {
                return true // No lyrics found for current track
            }
            if !cur.isTimeSynced { return true }
            if abs(cur.syncedOffsetSeconds) > 0.01 { return false } // Already synced
            if let lrcDur = cur.expectedDurationSeconds,
               let fileDur = item.durationSeconds,
               abs(lrcDur - fileDur) > 15.0 {
                return true // Duration differs strongly (intro skit / wrong edit / remux)
            }
            return false
        }()

        guard shouldAutoRun else { return }
        autoAttemptedKeys.insert(key)
        recognizeAndAlignWithAI(
            for: item,
            playbackTime: playbackTime,
            equalizerPlayer: equalizerPlayer,
            isEQPlaying: isEQPlaying,
            playbackRate: playbackRate,
            forceReidentify: false
        )
    }

    /// Exact lyrics for a known song, used by import-time song ID to confirm the name by listening.
    /// Doesn't touch what's on screen.
    func fetchLyricsForVerification(title: String, artist: String, duration: Double?) async -> ResolvedTrackLyrics? {
        let candidates = await fetchTopLRCLIBCandidates(
            cacheKey: "verify",
            song: title,
            artist: artist,
            rawTitle: title,
            duration: duration,
            maxResults: 3
        )
        let targetText = "\(title) \(artist)"
        return candidates.first { cand in
            Self.versionCompatibilityScore(
                targetText: targetText,
                candidateText: "\(cand.trackTitle) \(cand.artistName)",
                targetDuration: duration,
                candidateDuration: cand.expectedDurationSeconds
            ) >= 0
        } ?? candidates.first
    }

    /// Starts fetching version candidates from all lyrics providers simultaneously while audio analysis runs.
    func prefetchCandidatesForImport(
        item: MediaItem,
        title: String,
        artist: String,
        duration: Double?
    ) async -> [ResolvedTrackLyrics] {
        let key = cacheKey(for: item, artistOverride: artist, titleOverride: title)
        return await collectAllCandidateLyrics(
            item: item,
            cacheKey: key,
            title: title,
            artist: artist,
            duration: duration,
            rawTitleOverride: title
        )
    }

    private struct ProviderFetchOutcome: Sendable {
        let candidates: [ResolvedTrackLyrics]
        let respondedCleanly: Bool
    }

    private enum ProviderRaceResult: Sendable {
        case studio(ProviderFetchOutcome)
        case lrclib(ProviderFetchOutcome)
        case genius([ResolvedTrackLyrics])
        case youtube(ResolvedTrackLyrics?)
        case timeout
    }

    nonisolated private static func hasHighConfidenceSyncedMatch(
        _ candidates: [ResolvedTrackLyrics],
        targetTitle: String,
        targetArtist: String,
        targetDuration: Double?
    ) -> Bool {
        let cleanArtist = targetArtist
            .replacingOccurrences(of: #"(?i)\s*-\s*topic$|vevo$|\s+official$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normArtist = normalizeComparable(cleanArtist)
        let artistKnown = !normArtist.isEmpty
            && normArtist != "unknown artist"
            && normArtist != "various artists"
            && !ArtistDatabase.looksLikeUploaderChannel(targetArtist)

        return candidates.contains { cand in
            guard cand.isTimeSynced,
                  cand.lines.filter({ !$0.isInstrumentalBreak && !$0.text.isEmpty }).count >= 4 else {
                return false
            }
            guard candidateTitleMatches(target: targetTitle, candidate: cand.trackTitle) else {
                return false
            }
            if artistKnown && !areArtistsCompatible(target: cleanArtist, candidate: cand.artistName) {
                return false
            }
            if let targetDuration, targetDuration > 15 {
                return SongAudioListener.isDurationMatchedSyncedLyrics(cand, audioDuration: targetDuration)
                    || isWithinLRCLIBDurationLimit(candidateDuration: cand.expectedDurationSeconds, audioDuration: targetDuration)
            }
            return true
        }
    }

    /// Tiered online provider race with in-flight deduplication and a 10-minute negative cache:
    /// returns immediately once a high-confidence synced provider (LRCLIB / Studio Karaoke) produces
    /// a valid synced match instead of waiting for slow Genius/YouTube caption scrapes.
    private func collectAllCandidateLyrics(
        item: MediaItem,
        cacheKey key: String,
        title: String,
        artist: String,
        duration: Double?,
        rawTitleOverride: String? = nil
    ) async -> [ResolvedTrackLyrics] {
        let rawTitle = (rawTitleOverride?.isEmpty == false ? rawTitleOverride! : title)
        let inFlightKey = "\(Self.normalizeComparable(rawTitle))|\(Self.normalizeComparable(artist))|\(duration.map { Int(round($0)) } ?? 0)"
        let negativeKey = "\(key)|\(inFlightKey)"

        if let failedAt = negativeOnlineCache[negativeKey] {
            if Date().timeIntervalSince(failedAt) < Self.negativeCacheTTL {
                return []
            }
            negativeOnlineCache.removeValue(forKey: negativeKey)
        }

        if let existing = inFlightCandidateRequests[inFlightKey] {
            let shared = await existing.task.value
            return shared.candidates.map { Self.rekeyed($0, cacheKey: key) }
        }

        let split = splitArtistAndSong(rawTitle: title, rawArtist: artist)
        let token = UUID()
        let sharedTask = Task<(candidates: [ResolvedTrackLyrics], shouldNegativeCache: Bool), Never> { [weak self] in
            guard let self else { return ([], false) }
            var studio: [ResolvedTrackLyrics] = []
            var lrclib: [ResolvedTrackLyrics] = []
            var genius: [ResolvedTrackLyrics] = []
            var ytCaptions: ResolvedTrackLyrics?
            var primaryRespondedCleanly = false
            var timedOut = false

            await withTaskGroup(of: ProviderRaceResult.self) { group in
                group.addTask {
                    let outcome = await self.fetchTopLRCLIBCandidatesWithStatus(
                        cacheKey: key,
                        song: split.song,
                        artist: split.artist,
                        rawTitle: rawTitle,
                        duration: duration,
                        maxResults: 8
                    )
                    return .lrclib(outcome)
                }
                group.addTask {
                    let outcome = await self.fetchStudioKaraokeCandidatesWithStatus(
                        cacheKey: key,
                        song: split.song,
                        artist: split.artist,
                        duration: duration
                    )
                    return .studio(outcome)
                }
                group.addTask {
                    let results = await self.fetchTopGeniusCandidates(
                        cacheKey: key,
                        song: split.song,
                        artist: split.artist,
                        maxResults: 2
                    )
                    return .genius(results)
                }
                group.addTask {
                    let result = await self.fetchFromYouTubeCreatorSubtitles(
                        item: item,
                        cacheKey: key,
                        song: split.song,
                        artist: split.artist
                    )
                    return .youtube(result)
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    return .timeout
                }

                var completedProviders = 0
                for await result in group {
                    switch result {
                    case .lrclib(let outcome):
                        lrclib = outcome.candidates
                        if outcome.respondedCleanly { primaryRespondedCleanly = true }
                        completedProviders += 1
                        if Self.hasHighConfidenceSyncedMatch(outcome.candidates, targetTitle: rawTitle, targetArtist: artist, targetDuration: duration) {
                            group.cancelAll()
                            return
                        }
                    case .studio(let outcome):
                        studio = outcome.candidates
                        if outcome.respondedCleanly { primaryRespondedCleanly = true }
                        completedProviders += 1
                        if Self.hasHighConfidenceSyncedMatch(outcome.candidates, targetTitle: rawTitle, targetArtist: artist, targetDuration: duration) {
                            group.cancelAll()
                            return
                        }
                    case .genius(let cands):
                        genius = cands
                        completedProviders += 1
                    case .youtube(let cand):
                        ytCaptions = cand
                        completedProviders += 1
                    case .timeout:
                        timedOut = true
                        group.cancelAll()
                        return
                    }
                    if completedProviders >= 4 {
                        group.cancelAll()
                        return
                    }
                }
            }

            var combined = studio + lrclib + genius
            if let ytCaptions {
                combined.append(ytCaptions)
            }

            var deduped: [ResolvedTrackLyrics] = []
            var seen = Set<String>()
            for cand in combined {
                let sig = "\(Self.normalizeComparable(cand.trackTitle))|\(Self.normalizeComparable(cand.artistName))|\(cand.sourceLabel)|\(cand.lines.count)"
                if seen.insert(sig).inserted {
                    deduped.append(cand)
                    if deduped.count >= 12 { break }
                }
            }
            let shouldNegativeCache = deduped.isEmpty && !timedOut && primaryRespondedCleanly
            return (deduped, shouldNegativeCache)
        }

        inFlightCandidateRequests[inFlightKey] = (id: token, task: sharedTask)
        let outcome = await sharedTask.value
        if inFlightCandidateRequests[inFlightKey]?.id == token {
            inFlightCandidateRequests.removeValue(forKey: inFlightKey)
        }
        let results = outcome.candidates.map { Self.rekeyed($0, cacheKey: key) }
        if results.isEmpty && outcome.shouldNegativeCache && !Task.isCancelled {
            if negativeOnlineCache.count >= Self.maxNegativeCacheEntries {
                let now = Date()
                negativeOnlineCache = negativeOnlineCache.filter { now.timeIntervalSince($0.value) < Self.negativeCacheTTL }
                if negativeOnlineCache.count >= Self.maxNegativeCacheEntries {
                    negativeOnlineCache.removeAll(keepingCapacity: true)
                }
            }
            negativeOnlineCache[negativeKey] = Date()
        } else if !results.isEmpty {
            negativeOnlineCache.removeValue(forKey: negativeKey)
        }
        return results
    }

    nonisolated private static func containsNonLatinScript(_ lyrics: ResolvedTrackLyrics) -> Bool {
        for line in lyrics.lines.prefix(12) {
            for scalar in line.text.unicodeScalars {
                let v = scalar.value
                if (0x0400...0x04FF).contains(v) ||
                    (0x0600...0x06FF).contains(v) ||
                    (0x3040...0x30FF).contains(v) ||
                    (0x4E00...0x9FFF).contains(v) ||
                    (0xAC00...0xD7AF).contains(v) {
                    return true
                }
            }
        }
        return false
    }

    nonisolated static func areArtistsCompatible(target: String, candidate: String) -> Bool {
        func stripChannelSuffix(_ s: String) -> String {
            s.replacingOccurrences(of: #"(?i)\s*-\s*topic$|vevo$|\s+official$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func aliasForms(_ s: String) -> Set<String> {
            let stripped = stripChannelSuffix(s)
            var out = Set<String>()
            let fullNorm = normalizeComparable(ArtistDatabase.canonicalizeSingle(stripped))
            if !fullNorm.isEmpty { out.insert(fullNorm) }
            // Preserve base + parenthesized bilingual aliases (e.g. "BTS (방탄소년단)" & "방탄소년단(BTS)" -> {"bts", "방탄소년단"})
            if let parenRegex = try? NSRegularExpression(pattern: #"[\(\[]([^\)\]]+)[\)\]]"#) {
                let ns = stripped as NSString
                for m in parenRegex.matches(in: stripped, range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges > 1 {
                    let inner = normalizeComparable(ns.substring(with: m.range(at: 1)))
                    if !inner.isEmpty { out.insert(inner) }
                }
                let outer = parenRegex.stringByReplacingMatches(in: stripped, range: NSRange(location: 0, length: ns.length), withTemplate: " ")
                let outerNorm = normalizeComparable(ArtistDatabase.canonicalizeSingle(outer))
                if !outerNorm.isEmpty { out.insert(outerNorm) }
            }
            for sep in [",", "/", "&", " x ", " × "] {
                for part in stripped.components(separatedBy: sep) {
                    let pn = normalizeComparable(ArtistDatabase.canonicalizeSingle(part))
                    if !pn.isEmpty { out.insert(pn) }
                }
            }
            return out
        }

        let nTarget = normalizeComparable(ArtistDatabase.canonicalizeSingle(stripChannelSuffix(target)))
        let nCand = normalizeComparable(ArtistDatabase.canonicalizeSingle(stripChannelSuffix(candidate)))
        let genericArtists: Set<String> = ["", "unknown artist", "unknown", "various artists", "topic"]
        if genericArtists.contains(nTarget) || genericArtists.contains(nCand) {
            return true
        }

        let derivativeMarkers: Set<String> = [
            "piano", "trio", "quartet", "quintet", "ensemble", "orchestra", "symphony",
            "philharmonic", "choir", "tribute", "lullaby", "karaoke", "backing", "8bit",
            "chiptune", "musicbox", "cover", "strings"
        ]
        let tAliases = aliasForms(target)
        let cAliases = aliasForms(candidate)
        let tTokens = Set(tAliases.flatMap { $0.split(separator: " ").map(String.init) })
        let cTokens = Set(cAliases.flatMap { $0.split(separator: " ").map(String.init) })
        if !cTokens.subtracting(tTokens).intersection(derivativeMarkers).isEmpty {
            return false
        }
        if nTarget == nCand || !tAliases.intersection(cAliases).isEmpty {
            return true
        }
        if tTokens.count == 1, let single = tTokens.first {
            // A 1-word artist like "Coda" or "Datfootdive" must match identically or via collaborator connectors (&, feat, x).
            let connectors: Set<String> = ["feat", "ft", "featuring", "and", "with", "x"]
            let extras = cTokens.subtracting(tTokens)
            return cTokens.contains(single) && (extras.isEmpty || !extras.intersection(connectors).isEmpty)
        }
        return !tTokens.intersection(cTokens).isEmpty && (nCand.contains(nTarget) || nTarget.contains(nCand))
    }

    nonisolated static func containsCJKCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0x31F0...0x31FF).contains(v)
                || (0xFF66...0xFF9F).contains(v)
                || (0xAC00...0xD7AF).contains(v)
                || (0x1100...0x11FF).contains(v)
                || (0x3130...0x318F).contains(v)
        }
    }

    /// Lowercase NFKC distinct 3+ char alphanumeric words, or distinct adjacent character pairs (no spaces/punctuation) for CJK text.
    nonisolated static func transcriptWords(for text: String) -> Set<String> {
        let normalized = text.precomposedStringWithCompatibilityMapping.lowercased()
        if containsCJKCharacters(normalized) {
            let chars = Array(normalized.filter { $0.isLetter || $0.isNumber })
            guard chars.count >= 2 else { return [] }
            var pairs = Set<String>()
            pairs.reserveCapacity(chars.count)
            for i in 0..<(chars.count - 1) {
                pairs.insert(String([chars[i], chars[i + 1]]))
            }
            return pairs
        }
        var out = Set<String>()
        var current = ""
        for ch in normalized {
            if ch.isLetter || ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                if current.count >= 3 {
                    out.insert(current)
                }
                current.removeAll(keepingCapacity: true)
            }
        }
        if current.count >= 3 {
            out.insert(current)
        }
        return out
    }

    nonisolated static func lyricsPlainText(_ lyrics: ResolvedTrackLyrics) -> String {
        lyrics.lines
            .filter { !$0.isInstrumentalBreak && !$0.isSpokenDialogue }
            .map(\.text)
            .joined(separator: "\n")
    }

    nonisolated static func heardPlainText(_ heard: [HeardWord]) -> String {
        heard.map(\.rawText).joined(separator: " ")
    }

    nonisolated static func heardWordsCoverage(lyricsText: String, heardText: String) -> Double {
        let lWords = transcriptWords(for: lyricsText)
        guard !lWords.isEmpty else { return 0 }
        let hWords = transcriptWords(for: heardText)
        return Double(lWords.intersection(hWords).count) / Double(lWords.count)
    }

    nonisolated static func heardWordsCoverage(lyrics: ResolvedTrackLyrics, heard: [HeardWord]) -> Double {
        heardWordsCoverage(lyricsText: lyricsPlainText(lyrics), heardText: heardPlainText(heard))
    }

    nonisolated static func durationDifference(candidateDuration: Double?, audioDuration: Double?) -> Double? {
        guard let candidateDuration, let audioDuration, audioDuration > 5 else { return nil }
        return abs(candidateDuration - audioDuration)
    }

    nonisolated static func isWithinLRCLIBDurationLimit(candidateDuration: Double?, audioDuration: Double?) -> Bool {
        guard let audioDuration, audioDuration > 5 else { return true }
        guard let candidateDuration else { return false }
        return abs(candidateDuration - audioDuration) <= maxLRCLIBDurationDiffSeconds
    }

    nonisolated static func isLRCLIBCandidate(_ cand: ResolvedTrackLyrics) -> Bool {
        (cand.attributionText ?? "").localizedCaseInsensitiveContains("LRCLIB")
            || cand.sourceLabel.localizedCaseInsensitiveContains("LRCLIB")
    }

    nonisolated static func logRejectedLyricsMatch(
        title: String,
        artist: String,
        durationDifference: Double?,
        coverage: Double?,
        reason: String
    ) {
        let durText = durationDifference.map { String(format: "%.2fs", $0) } ?? "nil"
        let covText = coverage.map { String(format: "%.3f", $0) } ?? "skipped"
        let message = "Rejected lyrics match [\(reason)]: title=\"\(title)\" artist=\"\(artist)\" durDiff=\(durText) coverage=\(covText)"
        logger.notice("\(message, privacy: .public)")
        DebugLogBuffer.shared.append(message)
    }

    /// Evaluates candidate versions against duration limits, metadata compatibility, acoustic phrase alignment, AND Whisper coverage verification.
    func selectVerifiedCandidateWithConfidence(
        from candidates: [ResolvedTrackLyrics],
        targetTitle: String,
        targetArtist: String,
        targetDuration: Double?,
        heard: [HeardWord]?,
        isNonEnglish: Bool,
        englishASROnForeignTrack: Bool,
        vocalCurve: VocalEnvelope? = nil,
        precomputed: [PrecomputedCandidateScore]? = nil
    ) -> (lyrics: ResolvedTrackLyrics, confirmedByAudio: Bool)? {
        guard !candidates.isEmpty else { return nil }
        let targetText = "\(targetTitle) \(targetArtist)"
        let cleanTargetArtist = targetArtist
            .replacingOccurrences(of: #"(?i)\s*-\s*topic$|vevo$|\s+official$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normTargetArtist = Self.normalizeComparable(cleanTargetArtist)
        let artistIsKnown = !normTargetArtist.isEmpty
            && normTargetArtist != "unknown artist"
            && normTargetArtist != "various artists"
            && !ArtistDatabase.looksLikeUploaderChannel(targetArtist)

        let heardCount = heard?.count ?? 0
        let runCoverageCheck = heardCount >= Self.minimumHeardWordsForCoverageCheck

        var bestCandidate: ResolvedTrackLyrics?
        var bestConfirmed = false
        var bestScore = -Double.infinity

        for (candIndex, cand) in candidates.enumerated() {
            let durDiff = Self.durationDifference(candidateDuration: cand.expectedDurationSeconds, audioDuration: targetDuration)
            if Self.isLRCLIBCandidate(cand),
               !Self.isWithinLRCLIBDurationLimit(candidateDuration: cand.expectedDurationSeconds, audioDuration: targetDuration) {
                Self.logRejectedLyricsMatch(
                    title: cand.trackTitle,
                    artist: cand.artistName,
                    durationDifference: durDiff,
                    coverage: nil,
                    reason: "LRCLIB duration > 3s"
                )
                continue
            }

            let coverage: Double? = {
                guard runCoverageCheck, let heard else { return nil }
                return Self.heardWordsCoverage(lyrics: cand, heard: heard)
            }()
            if let coverage, coverage < Self.minimumLyricsCoverage {
                Self.logRejectedLyricsMatch(
                    title: cand.trackTitle,
                    artist: cand.artistName,
                    durationDifference: durDiff,
                    coverage: coverage,
                    reason: "Whisper coverage < 0.50"
                )
                continue
            }

            let pre = (precomputed?.count == candidates.count) ? precomputed?[candIndex] : nil
            let hasNativeWords = cand.lines.contains { $0.hasNativeWordTimings && !$0.words.isEmpty }
            var score = hasNativeWords ? 0.30 : (cand.isTimeSynced ? 0.25 : 0.0)
            let compat = Self.versionCompatibilityScore(
                targetText: targetText,
                candidateText: "\(cand.trackTitle) \(cand.artistName)",
                targetDuration: targetDuration,
                candidateDuration: cand.expectedDurationSeconds
            )
            score += Double(compat) * 0.015

            if let durDiff, Self.isLRCLIBCandidate(cand) {
                score += max(0, (Self.maxLRCLIBDurationDiffSeconds - durDiff)) * 0.35
            }

            let artistMatch = Self.areArtistsCompatible(target: cleanTargetArtist, candidate: cand.artistName)
            if artistIsKnown {
                score += artistMatch ? 0.45 : -0.35
            }

            if let vocalCurve, cand.isTimeSynced {
                let acousticScore = pre?.acoustic ?? SongAudioListener.acousticTimingScore(for: cand, curve: vocalCurve)
                score += acousticScore * 1.4
            }

            var confirmed = false
            var rejected = false

            if let coverage {
                // Coverage >= 0.50 with >= 30 Whisper words confirms this candidate even under a different title/artist.
                confirmed = true
                score += 2.2 + coverage * 2.5
                if let preReport = pre?.report, case .confirmed = preReport.verdict {
                    score += preReport.compositeScore * 1.2
                }
            } else if let heard, !heard.isEmpty {
                let report = pre?.report ?? SongAudioListener.versionAlignmentConfidence(heard: heard, lyrics: cand)
                let foreignMismatch = englishASROnForeignTrack || (isNonEnglish && Self.containsNonLatinScript(cand))
                if !foreignMismatch {
                    score += report.globalMatchRatio * 1.5
                }
                switch report.verdict {
                case .confirmed:
                    confirmed = true
                    score += 2.2 + report.compositeScore * 1.8
                case .inconclusive:
                    if artistIsKnown && !artistMatch {
                        rejected = true
                    } else {
                        score += 0.1 + (foreignMismatch ? 0 : report.globalMatchRatio * 0.5)
                    }
                case .contradicted:
                    if foreignMismatch && compat >= 0 && (!artistIsKnown || artistMatch) {
                        score -= 0.1
                    } else {
                        rejected = true
                        score -= 4.5
                    }
                }
            } else if artistIsKnown && !artistMatch {
                rejected = true
            }

            if !artistIsKnown && !confirmed, let report = pre?.report, report.totalActiveWindows >= 2 {
                rejected = true
            }
            if !artistIsKnown && !confirmed, let targetDuration, let candDur = cand.expectedDurationSeconds,
               targetDuration > 20, candDur > 20, abs(targetDuration - candDur) > 30 {
                rejected = true
            }
            if !confirmed && !Self.candidateTitleMatches(target: targetTitle, candidate: cand.trackTitle) {
                rejected = true
            }

            if rejected {
                Self.logRejectedLyricsMatch(
                    title: cand.trackTitle,
                    artist: cand.artistName,
                    durationDifference: durDiff,
                    coverage: coverage,
                    reason: artistIsKnown && !artistMatch ? "artist mismatch" : "metadata/audio check rejected"
                )
                continue
            }

            if score > bestScore {
                bestScore = score
                bestCandidate = cand
                bestConfirmed = confirmed
            }
        }

        guard let selected = bestCandidate, bestScore > -0.65 else { return nil }
        return (selected, bestConfirmed)
    }

    /// False when a candidate is clearly a different song title. Only judged for Latin-script titles, since a
    /// romanized file name can legitimately match lyrics titled in Japanese, Korean or Chinese.
    nonisolated static func candidateTitleMatches(target: String, candidate: String) -> Bool {
        func isLatin(_ text: String) -> Bool {
            text.unicodeScalars.allSatisfy { $0.value < 0x0250 || !CharacterSet.letters.contains($0) }
        }
        guard isLatin(target), isLatin(candidate) else { return true }
        let t = SongIdentificationService.stripVersionNoise(target, keepVersionTags: false)
        let c = SongIdentificationService.stripVersionNoise(candidate, keepVersionTags: false)
        let tKey = normalizeComparable(t)
        let cKey = normalizeComparable(c)
        guard !tKey.isEmpty, !cKey.isEmpty else { return true }
        if tKey == cKey { return true }
        return SongIdentificationService.similarity(t, c) >= 0.5
    }

    struct PrecomputedCandidateScore: Sendable {
        let acoustic: Double?
        let report: SongAudioListener.VersionAlignmentReport?
    }

    /// Same as `selectVerifiedCandidateWithConfidence`, but the expensive per-candidate audio checks (comparing
    /// hundreds of heard words against every candidate) run on a background thread. Running them on the main
    /// thread froze playback controls for seconds at the start of long songs (Hot, Ikasuze! Positive Thinking).
    func selectVerifiedCandidateOffMain(
        from candidates: [ResolvedTrackLyrics],
        targetTitle: String,
        targetArtist: String,
        targetDuration: Double?,
        heard: [HeardWord]?,
        isNonEnglish: Bool,
        englishASROnForeignTrack: Bool,
        vocalCurve: VocalEnvelope? = nil
    ) async -> (lyrics: ResolvedTrackLyrics, confirmedByAudio: Bool)? {
        guard !candidates.isEmpty else { return nil }
        let pre = await Self.precomputeCandidateScores(candidates: candidates, heard: heard, vocalCurve: vocalCurve)
        return selectVerifiedCandidateWithConfidence(
            from: candidates,
            targetTitle: targetTitle,
            targetArtist: targetArtist,
            targetDuration: targetDuration,
            heard: heard,
            isNonEnglish: isNonEnglish,
            englishASROnForeignTrack: englishASROnForeignTrack,
            vocalCurve: vocalCurve,
            precomputed: pre
        )
    }

    nonisolated static func precomputeCandidateScores(
        candidates: [ResolvedTrackLyrics],
        heard: [HeardWord]?,
        vocalCurve: VocalEnvelope?
    ) async -> [PrecomputedCandidateScore] {
        await Task.detached(priority: Task.currentPriority) {
            candidates.map { cand in
                let acoustic: Double? = {
                    guard let vocalCurve, cand.isTimeSynced else { return nil }
                    return SongAudioListener.acousticTimingScore(for: cand, curve: vocalCurve)
                }()
                let report: SongAudioListener.VersionAlignmentReport? = {
                    guard let heard, !heard.isEmpty else { return nil }
                    return SongAudioListener.versionAlignmentConfidence(heard: heard, lyrics: cand)
                }()
                return PrecomputedCandidateScore(acoustic: acoustic, report: report)
            }
        }.value
    }

    private func selectVerifiedLyrics(
        from candidates: [ResolvedTrackLyrics],
        targetTitle: String,
        targetArtist: String,
        targetDuration: Double?,
        heard: [HeardWord]?,
        isNonEnglish: Bool,
        englishASROnForeignTrack: Bool,
        vocalCurve: VocalEnvelope? = nil
    ) async -> ResolvedTrackLyrics? {
        await selectVerifiedCandidateOffMain(
            from: candidates,
            targetTitle: targetTitle,
            targetArtist: targetArtist,
            targetDuration: targetDuration,
            heard: heard,
            isNonEnglish: isNonEnglish,
            englishASROnForeignTrack: englishASROnForeignTrack,
            vocalCurve: vocalCurve
        )?.lyrics
    }

    /// Checks all candidate lyric sources during upload/import against the actual audio (heard words +
    /// acoustic vocal energy), selects the verified matching lyrics, converts even plain lyrics into
    /// real-time synced line & word timings, and saves them offline ready before playback starts.
    /// When `verifiedWithoutHeard` is true and `heard == nil`, enforces strict duration (±2s) + title/artist
    /// agreement and runs `ForcedAligner` first; returns `false` if aligner fit `< -4.5` (or rejected) so
    /// callers such as `LyricsBackgroundPreprocessor` can fall through to Tier B (Whisper).
    @discardableResult
    func fetchAndAlignDuringImport(
        item: MediaItem,
        title: String,
        artist: String,
        duration: Double?,
        heard: [HeardWord]?,
        prefetchedCandidates: [ResolvedTrackLyrics]? = nil,
        isNonEnglish: Bool = false,
        englishASROnForeignTrack: Bool = false,
        allowTranscriptionRescue: Bool = true,
        listenedBy: SongAudioListener.Listener = .backup,
        verifiedWithoutHeard: Bool = false
    ) async -> Bool {
        guard await Self.canRunHeavyLyricsPass() else { return false }

        func cleanupAfterAlignment() async {
            await VocalSeparator.shared.clearCache()
            SyncedLyricsService.sweepOrphanedTempAudioFiles()
        }

        func flushStoredLyricsToDisk() async {
            let currentKey = cacheKey(for: item)
            if let saved = cachedLyrics(forKey: currentKey) ?? cachedLyrics(forKey: key) {
                await saveToDiskImmediately(saved)
            }
        }

        var listenedBy = listenedBy
        // The backup's words never judge or replace lyrics when the model can listen later.
        let waitingForModel = listenedBy == .waitingForModel
        let heard = waitingForModel ? nil : heard
        let key = cacheKey(for: item, artistOverride: artist, titleOverride: title)
        let split = splitArtistAndSong(rawTitle: title, rawArtist: artist)

        let extractCurve = !item.isHLS && !item.relativePath.hasPrefix("__remote__/")
        let targetFileURL = item.fileURL
        let deferCurveForVerifiedFastPath = verifiedWithoutHeard && heard == nil
        async let curveTask: VocalEnvelope? = {
            guard extractCurve && !deferCurveForVerifiedFastPath else { return nil }
            return await SongAudioListener.extractVocalCurve(for: targetFileURL)
        }()

        let candidates: [ResolvedTrackLyrics]
        if let prefetchedCandidates {
            candidates = prefetchedCandidates.map { cand in
                ResolvedTrackLyrics(
                    cacheKey: key,
                    trackTitle: cand.trackTitle,
                    artistName: cand.artistName,
                    isTimeSynced: cand.isTimeSynced,
                    sourceLabel: cand.sourceLabel,
                    attributionText: cand.attributionText,
                    syncedOffsetSeconds: cand.syncedOffsetSeconds,
                    tempoScale: cand.tempoScale,
                    expectedDurationSeconds: cand.expectedDurationSeconds,
                    alignmentVersion: cand.alignmentVersion,
                    lines: cand.lines
                )
            }
        } else {
            candidates = await collectAllCandidateLyrics(
                item: item,
                cacheKey: key,
                title: title,
                artist: artist,
                duration: duration,
                rawTitleOverride: title
            )
        }
        let vocalCurve = await curveTask

        let langHintNonEnglish = isNonEnglish || SongAudioListener.detectLanguageContext(title: title, artist: artist.isEmpty ? nil : artist).isNonEnglish

        // Don't lock in clearly wrong version lyrics if the audio contradicted all candidates.
        var verifiedSelection = await selectVerifiedLyrics(
            from: candidates,
            targetTitle: title,
            targetArtist: artist,
            targetDuration: duration,
            heard: heard,
            isNonEnglish: langHintNonEnglish,
            englishASROnForeignTrack: englishASROnForeignTrack,
            vocalCurve: vocalCurve
        )

        if verifiedWithoutHeard && heard == nil {
            guard !item.isHLS,
                  !item.relativePath.hasPrefix("__remote__/"),
                  let selected = verifiedSelection,
                  selected.isTimeSynced,
                  selected.lines.filter({ !$0.isInstrumentalBreak && !$0.text.isEmpty }).count >= 4 else {
                return false
            }
            let effectiveDuration = duration ?? item.durationSeconds
            guard let effectiveDuration, effectiveDuration > 15,
                  let expectedDur = selected.expectedDurationSeconds, expectedDur > 15,
                  abs(effectiveDuration - expectedDur) <= 2.0 else {
                return false
            }
            guard Self.candidateTitleMatches(target: title, candidate: selected.trackTitle) else {
                return false
            }
            let cleanTargetArtist = artist
                .replacingOccurrences(of: #"(?i)\s*-\s*topic$|vevo$|\s+official$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normTargetArtist = Self.normalizeComparable(cleanTargetArtist)
            let artistKnown = !normTargetArtist.isEmpty
                && normTargetArtist != "unknown artist"
                && normTargetArtist != "various artists"
                && !ArtistDatabase.looksLikeUploaderChannel(artist)
            guard artistKnown && Self.areArtistsCompatible(target: cleanTargetArtist, candidate: selected.artistName) else {
                return false
            }

            // Deferred vocal curve extraction: only decode audio after strict metadata & duration guards pass.
            let deferredCurve = await SongAudioListener.extractVocalCurve(for: targetFileURL)
            guard !Task.isCancelled else { return false }
            if let finalized = await runVerifiedAlignerFastPath(
                candidate: selected,
                item: item,
                cacheKey: key,
                vocalCurve: deferredCurve,
                expectedDuration: effectiveDuration,
                matchScore: 1.0,
                logTag: "import (verifiedWithoutHeard)"
            ) {
                storeAlignedLyrics(finalized, for: item, isFinal: true)
                await flushStoredLyricsToDisk()
                await cleanupAfterAlignment()
                return true
            }
            // Leave separated vocals intact so the caller can immediately fall through to Tier B (Whisper).
            return false
        }

        if verifiedSelection == nil, let heard, heard.count >= Self.minimumHeardWordsForCoverageCheck {
            verifiedSelection = await findVerifiedLRCLIBCandidateFromHeard(
                cacheKey: key,
                song: split.song.isEmpty ? title : split.song,
                artist: split.artist.isEmpty ? artist : split.artist,
                duration: duration,
                heard: heard
            )
        }
        if var selected = verifiedSelection {
            if !item.isHLS {
                let isDurationMatched = heard == nil
                    && SongAudioListener.isDurationMatchedSyncedLyrics(selected, audioDuration: duration ?? item.durationSeconds)
                selected = await SongAudioListener.autoAlign(
                    lyrics: selected,
                    heard: heard,
                    fileURL: item.fileURL,
                    precomputedCurve: vocalCurve,
                    wordTimingWithoutListening: isDurationMatched
                )
            }
            storeAlignedLyrics(selected, for: item, heard: heard, isFinal: !waitingForModel)
            await flushStoredLyricsToDisk()
            if waitingForModel { waitingForModelKeys.insert(cacheKey(for: item)) }
            await cleanupAfterAlignment()
            return true
        }

        // Unreleased / instrumental-adlib / alternate-version song fallback: build synced lyrics from speech transcription.
        let splitFinal = splitArtistAndSong(rawTitle: title, rawArtist: artist)
        let trackFinalTitle = splitFinal.song.isEmpty ? item.displayTitle : splitFinal.song
        let trackFinalArtist = splitFinal.artist.isEmpty ? item.displayArtist : splitFinal.artist
        let titleIsInstrumental = SongAudioListener.hasInstrumentalFilenameHint(title)
        if waitingForModel, !titleIsInstrumental {
            waitingForModelKeys.insert(cacheKey(for: item))
            Self.recordLyricsSelection(
                item: item,
                candidates: candidates,
                targetArtist: artist,
                heardWordCount: 0,
                fallback: "none",
                rescueNote: "waiting for the app to be open so the lyrics model can listen"
            )
            await cleanupAfterAlignment()
            return false
        }

        // Rescue: no lyrics matched and nothing was heard, yet the vocal curve shows singing (adlibs/hooks).
        // Earlier listens ran without the full speech model (allowModelDownload: false when metadata was already
        // known), so give it one full-model pass before giving up on words.
        var heardForFallback = heard
        var rescueNote: String?
        let importingNow = SongIdentificationService.isImportInProgress()
        if allowTranscriptionRescue,
           !importingNow,
           (heardForFallback?.isEmpty ?? true),
           !englishASROnForeignTrack,
           extractCurve,
           !titleIsInstrumental,
           listenedBy != .model,
           SongAudioListener.curveIndicatesVocals(vocalCurve) || vocalCurve == nil {
            let rescue = await SongAudioListener.listenWithSummary(
                to: item.fileURL,
                titleHint: title,
                artistHint: artist.isEmpty ? nil : artist,
                allowModelDownload: true,
                skipBackupWhenModelCanListenLater: true
            )
            if rescue.listenedBy == .waitingForModel {
                waitingForModelKeys.insert(cacheKey(for: item))
                await cleanupAfterAlignment()
                return false
            }
            listenedBy = rescue.listenedBy
            if !rescue.words.isEmpty {
                heardForFallback = rescue.words
            }
            rescueNote = "full-model listen heard \(rescue.words.count) words"
        }

        if let words = heardForFallback, !words.isEmpty,
           (!englishASROnForeignTrack || words.count >= Self.minimumHeardWordsForCoverageCheck) {
            if let heardLines = SongAudioListener.buildSyncedLyricsFromHeard(
                words,
                trackTitle: trackFinalTitle,
                artistName: trackFinalArtist,
                cacheKey: cacheKey(for: item),
                duration: duration ?? item.durationSeconds
            ) {
                var transcribed = await SongAudioListener.recheckedWithWordTiming(heardLines, fileURL: item.fileURL)
                transcribed.heardByModel = listenedBy == .model
                Self.recordLyricsSelection(
                    item: item,
                    candidates: candidates,
                    targetArtist: artist,
                    heardWordCount: words.count,
                    fallback: transcribed.sourceLabel,
                    rescueNote: rescueNote
                )
                storeAlignedLyrics(transcribed, for: item)
                await flushStoredLyricsToDisk()
                await cleanupAfterAlignment()
                return true
            }
        }

        // Once the full speech model has actually listened and still found no usable words, the dots timeline is final.
        let transcriptionExhausted = !englishASROnForeignTrack && listenedBy == .model
        if titleIsInstrumental || (heardForFallback?.isEmpty ?? true) || transcriptionExhausted {
            if var inst = SongAudioListener.buildInstrumentalLyricsIfNeeded(
                trackTitle: trackFinalTitle,
                artistName: trackFinalArtist,
                cacheKey: cacheKey(for: item),
                duration: duration ?? item.durationSeconds,
                curve: vocalCurve,
                onlyIfMostlyInstrumental: !transcriptionExhausted
            ) {
                Self.recordLyricsSelection(
                    item: item,
                    candidates: candidates,
                    targetArtist: artist,
                    heardWordCount: heardForFallback?.count ?? 0,
                    fallback: inst.sourceLabel,
                    rescueNote: rescueNote
                )
                inst.heardByModel = (listenedBy == .model) || titleIsInstrumental
                storeAlignedLyrics(inst, for: item)
                await flushStoredLyricsToDisk()
                await cleanupAfterAlignment()
                return true
            }
        }
        Self.recordLyricsSelection(
            item: item,
            candidates: candidates,
            targetArtist: artist,
            heardWordCount: heardForFallback?.count ?? 0,
            fallback: "none",
            rescueNote: rescueNote
        )
        await cleanupAfterAlignment()
        return false
    }

    private func recordCachedLyricsPlaybackDiagnostics(for item: MediaItem, lyrics: ResolvedTrackLyrics) {
        guard !item.relativePath.hasPrefix("__remote__/") else { return }
        SyncDiagnosticsService.shared.updateTrack(relativePath: item.relativePath, fileName: item.fileName) { diag in
            diag.durationSeconds = item.durationSeconds
            if diag.selectedLyricsSource == nil, !lyrics.sourceLabel.isEmpty {
                diag.selectedLyricsSource = lyrics.sourceLabel
            }
            if diag.selectedLyricsTitle == nil, !lyrics.trackTitle.isEmpty {
                diag.selectedLyricsTitle = lyrics.trackTitle
            }
            if diag.selectedLyricsArtist == nil, !lyrics.artistName.isEmpty {
                diag.selectedLyricsArtist = lyrics.artistName
            }
            if diag.alignmentNote == nil {
                diag.alignmentNote = lyrics.attributionText
            }
            diag.alignmentVersion = lyrics.alignmentVersion
            diag.lineCount = lyrics.lines.count
        }
    }

    private static let unreleasedMetadataMarkers: Set<String> = [
        "unreleased", "leak", "leaked", "demo", "og", "v1", "v2", "v3",
        "alt", "alternate", "snippet", "ref", "reference", "freestyle", "unfinished"
    ]

    private static func isUnreleasedOrAlternateTrack(
        item: MediaItem,
        meta: MediaManager.CustomTrackMetadata?
    ) -> Bool {
        if SongIdentificationService.isUnreleasedFolder(relativePath: item.relativePath) {
            return true
        }
        if meta?.autoIdentifiedSource?.localizedCaseInsensitiveContains("Unreleased") == true {
            return true
        }
        let candidates = [item.displayTitle, item.name, item.fileName, item.artist ?? ""]
        if SongIdentificationService.hasUnreleasedOrAlternateMarker(smallLabels: [], rawTitles: candidates) {
            return true
        }
        for raw in candidates where !raw.isEmpty {
            let tokens = Set(
                raw.lowercased()
                    .components(separatedBy: CharacterSet.alphanumerics.inverted)
                    .filter { !$0.isEmpty }
            )
            if !tokens.isDisjoint(with: unreleasedMetadataMarkers) {
                return true
            }
        }
        return false
    }

    /// Saves lyrics that were already re-timed against this exact file, so playback uses them as-is
    /// (and the play-time auto-sync doesn't shift them a second time).
    func storeAlignedLyrics(_ lyrics: ResolvedTrackLyrics, for item: MediaItem, heard: [HeardWord]? = nil, isFinal: Bool = true) {
        let oldKey = cacheKey(for: item)
        var effectiveItem = item
        if let heard, heard.count >= Self.minimumHeardWordsForCoverageCheck {
            let src = lyrics.sourceLabel.lowercased()
            let isOnlineLyricMatch = !(src.contains("transcribed") || src.contains("full-song") || src.contains("instrumental") || src.contains("adlib") || src.contains("custom"))
            let candTitle = lyrics.trackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let candArtist = lyrics.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
            if isOnlineLyricMatch, !candTitle.isEmpty, !candArtist.isEmpty {
                let titleChanged = Self.normalizeComparable(candTitle) != Self.normalizeComparable(item.displayTitle)
                let artistChanged = !Self.areArtistsCompatible(target: item.artist ?? "", candidate: candArtist)
                if titleChanged || artistChanged {
                    let meta = MediaManager.shared.customMetadata(forRelativePath: item.relativePath)
                    let userLocked = meta?.userEditedAt != nil
                        || (meta?.isArtistVerified == true && meta?.autoIdentifiedSource == nil)
                    let isUnreleased = Self.isUnreleasedOrAlternateTrack(item: item, meta: meta)
                    if !userLocked && !isUnreleased {
                        _ = MediaManager.shared.applyAutoIdentifiedMetadata(
                            relativePath: item.relativePath,
                            title: candTitle,
                            artist: candArtist,
                            album: meta?.album,
                            genre: meta?.genre ?? ArtistDatabase.genre(forArtist: candArtist),
                            isrc: meta?.isrc,
                            coverImage: nil,
                            source: "Whisper + LRCLIB Match",
                            forceOverwriteVerified: true
                        )
                        if let updated = MediaManager.shared.items.first(where: { $0.relativePath == item.relativePath }) {
                            effectiveItem = updated
                        }
                    }
                }
            }
        }
        let key = cacheKey(for: effectiveItem)
        if oldKey != key {
            removeCachedLyrics(forKey: oldKey)
        }
        let usedWhisper = lyrics.usedWhisperText || lyrics.sourceLabel.localizedCaseInsensitiveContains("Transcribed")
        let computedMatchScore: Double? = lyrics.matchScore ?? {
            guard let heard, !heard.isEmpty else { return nil }
            return Self.evaluateLineByLine(lyrics: lyrics, heard: heard, audioDuration: effectiveItem.durationSeconds).matchScore
        }()
        let sig: (size: Int64, modTime: TimeInterval)? = effectiveItem.relativePath.hasPrefix("__remote__/")
            ? nil
            : Self.audioFileSignature(for: effectiveItem.fileURL, bypassCache: true)
        let stampedModelVersion: String? = isFinal
            ? WhisperTranscriptionEngine.currentModelVersion
            : lyrics.lyricsModelVersion
        let stampedAlignerVersion: String? = isFinal
            ? ForcedAligner.currentAlignerVersion
            : lyrics.alignerVersion
        let stored = ResolvedTrackLyrics(
            cacheKey: key,
            trackTitle: lyrics.trackTitle,
            artistName: lyrics.artistName,
            isTimeSynced: lyrics.isTimeSynced,
            sourceLabel: lyrics.sourceLabel,
            attributionText: lyrics.attributionText,
            syncedOffsetSeconds: lyrics.syncedOffsetSeconds,
            tempoScale: lyrics.tempoScale,
            expectedDurationSeconds: effectiveItem.durationSeconds,
            alignmentVersion: isFinal ? Self.currentAlignmentVersion : Self.pendingAlignmentVersion,
            lyricsModelVersion: stampedModelVersion,
            alignerVersion: stampedAlignerVersion,
            matchScore: computedMatchScore,
            usedWhisperText: usedWhisper,
            heardByModel: lyrics.heardByModel,
            audioFileSize: sig?.size ?? lyrics.audioFileSize,
            audioFileModTime: sig?.modTime ?? lyrics.audioFileModTime,
            lines: lyrics.lines
        )
        setCachedLyrics(stored, forKey: key)
        if isFinal {
            saveFinalizedToDisk(stored)
        } else {
            saveToDisk(stored)
        }
        SyncDiagnosticsService.shared.updateTrack(relativePath: effectiveItem.relativePath, fileName: effectiveItem.fileName) { diag in
            diag.durationSeconds = effectiveItem.durationSeconds
            diag.selectedLyricsSource = stored.sourceLabel
            diag.selectedLyricsTitle = stored.trackTitle
            diag.selectedLyricsArtist = stored.artistName
            diag.selectedLyricsDuration = stored.expectedDurationSeconds
            diag.alignmentVersion = stored.alignmentVersion
            diag.alignmentNote = stored.attributionText
            diag.lineCount = stored.lines.count
            if let heard, !heard.isEmpty {
                diag.heardWordCount = heard.count
                diag.heardWordsCoverage = Self.heardWordsCoverage(lyrics: stored, heard: heard)
            }
            diag.sampleTimingLines = stored.lines.filter { !$0.isInstrumentalBreak && $0.startTime >= 0 }.prefix(6).map {
                String(format: "[%.2f..%.2f] %@", $0.startTime, $0.endTime, String($0.text.prefix(40)))
            }
        }
        if let heard, !heard.isEmpty, Self.isScorableSyncedLyrics(stored) {
            Task(priority: .utility) { await Self.recordSyncAccuracy(item: effectiveItem, lyrics: stored, heard: heard, source: "alignment listen") }
            syncCheckedPaths.insert(effectiveItem.relativePath)
        }
        autoAttemptedKeys.insert(key)
        let isCurrentlyPlayingItem = MediaManager.shared.currentItem?.relativePath == effectiveItem.relativePath
        if currentLyrics?.cacheKey == oldKey || currentLyrics?.cacheKey == key || isCurrentlyPlayingItem {
            currentLyrics = stored
            if currentLoadingKey == oldKey || currentLoadingKey == key {
                currentLoadingKey = nil
            }
            if finalizingKey == oldKey || finalizingKey == key {
                finalizingKey = nil
            }
            lastError = nil
        }
        applyGeniusArtworkIfMissing(for: effectiveItem, lyrics: stored, oldKey: oldKey)
    }

    @discardableResult
    func saveCustomLyrics(
        for item: MediaItem,
        text: String,
        titleOverride: String? = nil,
        artistOverride: String? = nil
    ) -> Bool {
        let cleanedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedText.isEmpty else { return false }

        let parsed = Self.parseLRCOrPlain(text: cleanedText, duration: item.durationSeconds)
        guard !parsed.lines.isEmpty else { return false }

        let key = cacheKey(for: item, artistOverride: artistOverride, titleOverride: titleOverride)
        let title = (titleOverride?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? titleOverride!.trimmingCharacters(in: .whitespacesAndNewlines)
            : item.displayTitle
        let artist = (artistOverride?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? artistOverride!.trimmingCharacters(in: .whitespacesAndNewlines)
            : (item.artist ?? "")

        let sig: (size: Int64, modTime: TimeInterval)? = item.relativePath.hasPrefix("__remote__/")
            ? nil
            : Self.audioFileSignature(for: item.fileURL, bypassCache: true)
        let custom = ResolvedTrackLyrics(
            cacheKey: key,
            trackTitle: title,
            artistName: artist,
            isTimeSynced: parsed.isSynced,
            sourceLabel: parsed.isSynced ? "Custom .LRC Synced" : "Custom Lyrics",
            attributionText: "Saved manually by you",
            syncedOffsetSeconds: 0,
            alignmentVersion: Self.currentAlignmentVersion,
            audioFileSize: sig?.size,
            audioFileModTime: sig?.modTime,
            lines: parsed.lines
        )
        setCachedLyrics(custom, forKey: key)
        saveFinalizedToDisk(custom)
        currentLyrics = custom
        lastError = nil
        return true
    }

    // MARK: - Multi-Source Fetching

    private func fetchBestLyrics(
        item: MediaItem,
        cacheKey: String,
        customTitle: String?,
        customArtist: String?
    ) async -> ResolvedTrackLyrics? {
        let rawTitle = (customTitle?.isEmpty == false ? customTitle! : item.displayTitle)
        let rawArtist = (customArtist?.isEmpty == false ? customArtist! : (item.artist ?? ""))

        let split = splitArtistAndSong(rawTitle: rawTitle, rawArtist: rawArtist)
        let song = split.song
        let artist = split.artist
        let duration = item.durationSeconds

        // 1. Offline: Sidecar .lrc or Embedded metadata lyrics inside file
        if !item.relativePath.hasPrefix("__remote__/") {
            if let offline = await loadOfflineEmbeddedOrSidecarLyrics(item: item, cacheKey: cacheKey, title: song, artist: artist) {
                return offline
            }
        }

        // 2. Fetch Studio Karaoke, LRCLIB, Genius, and YouTube captions concurrently and rank by version/duration match.
        let candidates = await collectAllCandidateLyrics(
            item: item,
            cacheKey: cacheKey,
            title: rawTitle,
            artist: rawArtist,
            duration: duration,
            rawTitleOverride: customTitle
        )
        return await selectVerifiedLyrics(
            from: candidates,
            targetTitle: rawTitle,
            targetArtist: rawArtist,
            targetDuration: duration,
            heard: nil,
            isNonEnglish: false,
            englishASROnForeignTrack: false
        )
    }

    private func loadOfflineEmbeddedOrSidecarLyrics(
        item: MediaItem,
        cacheKey: String,
        title: String,
        artist: String
    ) async -> ResolvedTrackLyrics? {
        // Check sidecar .lrc file
        let lrcURL = item.fileURL.deletingPathExtension().appendingPathExtension("lrc")
        if let lrcText = try? String(contentsOf: lrcURL, encoding: .utf8),
           !lrcText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = Self.parseLRCOrPlain(text: lrcText, duration: item.durationSeconds)
            if !parsed.lines.isEmpty {
                return ResolvedTrackLyrics(
                    cacheKey: cacheKey,
                    trackTitle: title,
                    artistName: artist,
                    isTimeSynced: parsed.isSynced,
                    sourceLabel: parsed.isSynced ? "Local .LRC Synced" : "Local .LRC",
                    attributionText: "Loaded from offline .lrc file",
                    syncedOffsetSeconds: 0,
                    expectedDurationSeconds: parsed.isSynced ? item.durationSeconds : nil,
                    lines: parsed.lines
                )
            }
        }

        // Check AVURLAsset embedded lyrics
        let asset = AVURLAsset(url: item.fileURL)
        if let embedded = try? await asset.load(.lyrics),
           !embedded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = Self.parseLRCOrPlain(text: embedded, duration: item.durationSeconds)
            if !parsed.lines.isEmpty {
                return ResolvedTrackLyrics(
                    cacheKey: cacheKey,
                    trackTitle: title,
                    artistName: artist,
                    isTimeSynced: parsed.isSynced,
                    sourceLabel: parsed.isSynced ? "Embedded Synced" : "Embedded Lyrics",
                    attributionText: "Embedded in audio file",
                    syncedOffsetSeconds: 0,
                    expectedDurationSeconds: parsed.isSynced ? item.durationSeconds : nil,
                    lines: parsed.lines
                )
            }
        }
        return nil
    }

    // MARK: - LRCLIB Synced Lyrics

    private struct LRCLIBCandidate {
        let trackName: String
        let artistName: String
        let albumName: String?
        let duration: Double?
        let syncedLyrics: String?
        let plainLyrics: String?
        let score: Int
    }

    private func fetchFromLRCLIB(
        cacheKey: String,
        song: String,
        artist: String,
        rawTitle: String,
        duration: Double?
    ) async -> ResolvedTrackLyrics? {
        await fetchTopLRCLIBCandidates(
            cacheKey: cacheKey,
            song: song,
            artist: artist,
            rawTitle: rawTitle,
            duration: duration,
            maxResults: 1
        ).first
    }

    private func fetchTopLRCLIBCandidates(
        cacheKey: String,
        song: String,
        artist: String,
        rawTitle: String,
        duration: Double?,
        maxResults: Int = 4
    ) async -> [ResolvedTrackLyrics] {
        await fetchTopLRCLIBCandidatesWithStatus(
            cacheKey: cacheKey,
            song: song,
            artist: artist,
            rawTitle: rawTitle,
            duration: duration,
            maxResults: maxResults
        ).candidates
    }

    private func fetchTopLRCLIBCandidatesWithStatus(
        cacheKey: String,
        song: String,
        artist: String,
        rawTitle: String,
        duration: Double?,
        maxResults: Int = 4
    ) async -> ProviderFetchOutcome {
        let querySong = Self.normalizeSmartPunctuation(song)
        let queryArtist = Self.normalizeSmartPunctuation(artist)
        let coreSong = Self.extractCoreSongTitle(querySong)

        var allCandidates: [LRCLIBCandidate] = []
        var exactQuickMatch: ResolvedTrackLyrics?
        var anyCleanResponse = false

        // Run fast /api/get and primary /api/search queries concurrently instead of sequentially.
        var getURL: URL?
        if !queryArtist.isEmpty, let dur = duration, dur > 5 {
            var comps = URLComponents(string: "https://lrclib.net/api/get")
            comps?.queryItems = [
                URLQueryItem(name: "track_name", value: querySong),
                URLQueryItem(name: "artist_name", value: queryArtist),
                URLQueryItem(name: "duration", value: String(Int(round(dur))))
            ]
            getURL = comps?.url
        }

        var primaryQueries: [URL] = []
        if !queryArtist.isEmpty {
            var c1 = URLComponents(string: "https://lrclib.net/api/search")
            c1?.queryItems = [
                URLQueryItem(name: "track_name", value: querySong),
                URLQueryItem(name: "artist_name", value: queryArtist)
            ]
            if let u = c1?.url { primaryQueries.append(u) }
        }
        let combined = [queryArtist, querySong].filter { !$0.isEmpty }.joined(separator: " ")
        if !combined.isEmpty {
            var c2 = URLComponents(string: "https://lrclib.net/api/search")
            c2?.queryItems = [URLQueryItem(name: "q", value: combined)]
            if let u = c2?.url { primaryQueries.append(u) }
        }
        let cleanedRaw = Self.normalizeSmartPunctuation(Self.stripNoisyTitleTokens(rawTitle))
        if !cleanedRaw.isEmpty && cleanedRaw.lowercased() != combined.lowercased() {
            var c3 = URLComponents(string: "https://lrclib.net/api/search")
            c3?.queryItems = [URLQueryItem(name: "q", value: cleanedRaw)]
            if let u = c3?.url { primaryQueries.append(u) }
        }

        let capturedGetURL = getURL
        async let getRowTask: (json: [String: Any]?, respondedCleanly: Bool) = {
            guard let capturedGetURL else { return (nil, false) }
            return await fetchSingleLRCLIBObjectWithStatus(url: capturedGetURL)
        }()
        let capturedPrimary = primaryQueries
        async let searchRowsTask: (rows: [[String: Any]], respondedCleanly: Bool) = withTaskGroup(of: ([[String: Any]], Bool).self) { group in
            for url in capturedPrimary {
                group.addTask {
                    await self.fetchLRCLIBSearchArrayWithStatus(url: url)
                }
            }
            var collected: [[String: Any]] = []
            var clean = false
            for await (rows, ok) in group {
                if ok { clean = true }
                collected.append(contentsOf: rows)
            }
            return (collected, clean)
        }

        let (getOutcome, searchOutcome) = await (getRowTask, searchRowsTask)
        if getOutcome.respondedCleanly || searchOutcome.respondedCleanly {
            anyCleanResponse = true
        }
        let getRow = getOutcome.json
        let searchRows = searchOutcome.rows

        if let getRow {
            let scoredGet = scoreLRCLIBRow(
                getRow,
                targetSong: querySong,
                coreSong: coreSong,
                targetArtist: queryArtist,
                targetDuration: duration,
                strictArtistlessGuard: false
            )
            let durOK = Self.isWithinLRCLIBDurationLimit(candidateDuration: scoredGet.duration, audioDuration: duration)
            if !durOK {
                if scoredGet.score > -100 {
                    Self.logRejectedLyricsMatch(
                        title: scoredGet.trackName,
                        artist: scoredGet.artistName,
                        durationDifference: Self.durationDifference(candidateDuration: scoredGet.duration, audioDuration: duration),
                        coverage: nil,
                        reason: "LRCLIB /api/get duration > 3s"
                    )
                }
            } else {
                let compat = Self.versionCompatibilityScore(
                    targetText: "\(rawTitle) \(querySong)",
                    candidateText: "\(scoredGet.trackName) \(scoredGet.albumName ?? "")",
                    targetDuration: duration,
                    candidateDuration: scoredGet.duration,
                    includeDurationScore: false
                )
                if maxResults == 1 && (duration ?? 0) <= 5 && scoredGet.score >= 85 && compat >= 0,
                   let built = buildLyricsFromLRCLIBCandidate(scoredGet, cacheKey: cacheKey, duration: duration) {
                    exactQuickMatch = built
                } else if scoredGet.score > 10 {
                    allCandidates.append(scoredGet)
                }
            }
        }
        if let exactQuickMatch {
            return ProviderFetchOutcome(candidates: [exactQuickMatch], respondedCleanly: true)
        }

        for row in searchRows {
            let candidate = scoreLRCLIBRow(
                row,
                targetSong: querySong,
                coreSong: coreSong,
                targetArtist: queryArtist,
                targetDuration: duration,
                strictArtistlessGuard: false
            )
            if !Self.isWithinLRCLIBDurationLimit(candidateDuration: candidate.duration, audioDuration: duration) {
                if candidate.score > -100 {
                    Self.logRejectedLyricsMatch(
                        title: candidate.trackName,
                        artist: candidate.artistName,
                        durationDifference: Self.durationDifference(candidateDuration: candidate.duration, audioDuration: duration),
                        coverage: nil,
                        reason: "LRCLIB search duration > 3s"
                    )
                }
                continue
            }
            if candidate.score > 10 {
                allCandidates.append(candidate)
            }
        }

        // Fallback queries when primary results lack an exact-title + compatible-artist synced match within 3s.
        let hasStrongMatch = allCandidates.contains { cand in
            !(cand.syncedLyrics?.isEmpty ?? true)
                && Self.normalizeComparable(cand.trackName) == Self.normalizeComparable(querySong)
                && (queryArtist.isEmpty || Self.areArtistsCompatible(target: queryArtist, candidate: cand.artistName))
        }
        if !hasStrongMatch {
            var fallbackQueries: [(url: URL, artistless: Bool)] = []

            if !coreSong.isEmpty && coreSong.lowercased() != querySong.lowercased() {
                var cCore = URLComponents(string: "https://lrclib.net/api/search")
                if !queryArtist.isEmpty {
                    cCore?.queryItems = [
                        URLQueryItem(name: "track_name", value: coreSong),
                        URLQueryItem(name: "artist_name", value: queryArtist)
                    ]
                } else {
                    cCore?.queryItems = [URLQueryItem(name: "q", value: coreSong)]
                }
                if let u = cCore?.url { fallbackQueries.append((u, queryArtist.isEmpty)) }
            }

            // Title-only fallback in case artist tag was a re-upload channel or mis-tagged
            if !queryArtist.isEmpty {
                let lookupTitle = coreSong.isEmpty ? querySong : coreSong
                var cTitleOnly = URLComponents(string: "https://lrclib.net/api/search")
                cTitleOnly?.queryItems = [URLQueryItem(name: "track_name", value: lookupTitle)]
                if let u = cTitleOnly?.url { fallbackQueries.append((u, true)) }
            }

            let capturedFallback = fallbackQueries
            let fallbackBatches: [(artistless: Bool, rows: [[String: Any]], respondedCleanly: Bool)] = await withTaskGroup(
                of: (Bool, [[String: Any]], Bool).self
            ) { group in
                for entry in capturedFallback {
                    group.addTask {
                        let res = await self.fetchLRCLIBSearchArrayWithStatus(url: entry.url)
                        return (entry.artistless, res.rows, res.respondedCleanly)
                    }
                }
                var out: [(Bool, [[String: Any]], Bool)] = []
                for await pair in group {
                    out.append(pair)
                }
                return out
            }
            for batch in fallbackBatches {
                if batch.respondedCleanly { anyCleanResponse = true }
                for row in batch.rows {
                    let candidate = scoreLRCLIBRow(
                        row,
                        targetSong: querySong,
                        coreSong: coreSong,
                        targetArtist: queryArtist,
                        targetDuration: duration,
                        strictArtistlessGuard: batch.artistless
                    )
                    if !Self.isWithinLRCLIBDurationLimit(candidateDuration: candidate.duration, audioDuration: duration) {
                        if candidate.score > -100 {
                            Self.logRejectedLyricsMatch(
                                title: candidate.trackName,
                                artist: candidate.artistName,
                                durationDifference: Self.durationDifference(candidateDuration: candidate.duration, audioDuration: duration),
                                coverage: nil,
                                reason: "LRCLIB fallback duration > 3s"
                            )
                        }
                        continue
                    }
                    if candidate.score > 15 {
                        allCandidates.append(candidate)
                    }
                }
            }
        }

        let sorted = allCandidates.sorted { a, b in
            if let duration, duration > 5 {
                let diffA = abs((a.duration ?? Double.greatestFiniteMagnitude) - duration)
                let diffB = abs((b.duration ?? Double.greatestFiniteMagnitude) - duration)
                if abs(diffA - diffB) > 0.05 {
                    return diffA < diffB
                }
            }
            return a.score > b.score
        }
        var builtResults: [ResolvedTrackLyrics] = []
        var seenSignatures = Set<String>()
        for cand in sorted {
            let sig = "\(Self.normalizeComparable(cand.trackName))|\(Self.normalizeComparable(cand.artistName))|\(cand.duration.map { Int(round($0)) } ?? 0)|\(!(cand.syncedLyrics?.isEmpty ?? true))"
            guard seenSignatures.insert(sig).inserted else { continue }
            if let built = buildLyricsFromLRCLIBCandidate(cand, cacheKey: cacheKey, duration: duration) {
                builtResults.append(built)
                if builtResults.count >= maxResults { break }
            }
        }
        return ProviderFetchOutcome(candidates: builtResults, respondedCleanly: anyCleanResponse)
    }

    /// Searches LRCLIB by title-only and Whisper's heard phrases when earlier candidates failed duration or coverage checks.
    private func findVerifiedLRCLIBCandidateFromHeard(
        cacheKey: String,
        song: String,
        artist: String,
        duration: Double?,
        heard: [HeardWord]
    ) async -> ResolvedTrackLyrics? {
        guard heard.count >= Self.minimumHeardWordsForCoverageCheck else { return nil }
        var urls: [URL] = []
        let cleanSong = Self.normalizeSmartPunctuation(song).trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSong.isEmpty {
            var comps = URLComponents(string: "https://lrclib.net/api/search")
            comps?.queryItems = [URLQueryItem(name: "track_name", value: cleanSong)]
            if let u = comps?.url { urls.append(u) }
        }

        // Pick up to 3 evenly spaced multi-word vocal phrases transcribed by Whisper to rescue wrong titles.
        let cleanTokens = heard.map { $0.rawText.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if cleanTokens.count >= 6 {
            let offsets = [cleanTokens.count / 5, cleanTokens.count / 2, (cleanTokens.count * 3) / 4]
            var seenPhrases = Set<String>()
            for start in offsets {
                let end = min(cleanTokens.count, start + 5)
                guard end - start >= 3 else { continue }
                let phrase = cleanTokens[start..<end].joined(separator: " ")
                if seenPhrases.insert(phrase.lowercased()).inserted {
                    var comps = URLComponents(string: "https://lrclib.net/api/search")
                    comps?.queryItems = [URLQueryItem(name: "q", value: phrase)]
                    if let u = comps?.url { urls.append(u) }
                }
            }
        }
        guard !urls.isEmpty else { return nil }

        let capturedURLs = urls
        let allRows: [[String: Any]] = await withTaskGroup(of: [[String: Any]].self) { group in
            for u in capturedURLs {
                group.addTask { await self.fetchLRCLIBSearchArray(url: u) }
            }
            var merged: [[String: Any]] = []
            for await rows in group { merged.append(contentsOf: rows) }
            return merged
        }

        // Order rows by closest audio duration first, synced before plain on ties.
        let orderedRows = allRows.sorted { a, b in
            let durA = (a["duration"] as? NSNumber)?.doubleValue
            let durB = (b["duration"] as? NSNumber)?.doubleValue
            if let duration, duration > 5 {
                let diffA = durA.map { abs($0 - duration) } ?? Double.greatestFiniteMagnitude
                let diffB = durB.map { abs($0 - duration) } ?? Double.greatestFiniteMagnitude
                if abs(diffA - diffB) > 0.05 { return diffA < diffB }
            }
            let syncA = !((a["syncedLyrics"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let syncB = !((b["syncedLyrics"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return syncA && !syncB
        }

        var seen = Set<String>()
        for row in orderedRows {
            guard (row["instrumental"] as? Bool) != true else { continue }
            let trackName = (row["trackName"] as? String) ?? ""
            let artistName = (row["artistName"] as? String) ?? ""
            let dur = (row["duration"] as? NSNumber)?.doubleValue
            let sig = "\(Self.normalizeComparable(trackName))|\(Self.normalizeComparable(artistName))|\(dur.map { Int(round($0)) } ?? 0)"
            guard seen.insert(sig).inserted else { continue }

            let durDiff = Self.durationDifference(candidateDuration: dur, audioDuration: duration)
            guard Self.isWithinLRCLIBDurationLimit(candidateDuration: dur, audioDuration: duration) else {
                Self.logRejectedLyricsMatch(
                    title: trackName,
                    artist: artistName,
                    durationDifference: durDiff,
                    coverage: nil,
                    reason: "LRCLIB heard-search duration > 3s"
                )
                continue
            }
            guard let built = buildLyricsFromLRCLIBRow(row, cacheKey: cacheKey, duration: duration) else { continue }
            let cov = Self.heardWordsCoverage(lyrics: built, heard: heard)
            guard cov >= Self.minimumLyricsCoverage else {
                Self.logRejectedLyricsMatch(
                    title: trackName,
                    artist: artistName,
                    durationDifference: durDiff,
                    coverage: cov,
                    reason: "LRCLIB heard-search coverage < 0.50"
                )
                continue
            }
            return built
        }
        return nil
    }

    private func buildLyricsFromLRCLIBCandidate(
        _ best: LRCLIBCandidate,
        cacheKey: String,
        duration: Double?
    ) -> ResolvedTrackLyrics? {
        if let synced = best.syncedLyrics, !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = Self.parseLRCOrPlain(text: synced, duration: duration ?? best.duration)
            if !parsed.lines.isEmpty {
                return ResolvedTrackLyrics(
                    cacheKey: cacheKey,
                    trackTitle: best.trackName,
                    artistName: best.artistName,
                    isTimeSynced: parsed.isSynced,
                    sourceLabel: parsed.isSynced ? "Synced Lyrics" : "Lyrics",
                    attributionText: "Time-synced via LRCLIB",
                    syncedOffsetSeconds: 0,
                    tempoScale: 1.0,
                    expectedDurationSeconds: best.duration,
                    lines: parsed.lines
                )
            }
        }

        if let plain = best.plainLyrics, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = Self.parseLRCOrPlain(text: plain, duration: duration ?? best.duration)
            if !parsed.lines.isEmpty {
                return ResolvedTrackLyrics(
                    cacheKey: cacheKey,
                    trackTitle: best.trackName,
                    artistName: best.artistName,
                    isTimeSynced: false,
                    sourceLabel: "Plain Lyrics",
                    attributionText: "Lyrics via LRCLIB",
                    syncedOffsetSeconds: 0,
                    tempoScale: 1.0,
                    expectedDurationSeconds: best.duration,
                    lines: parsed.lines
                )
            }
        }

        return nil
    }

    private func fetchSingleLRCLIBObject(url: URL) async -> [String: Any]? {
        await fetchSingleLRCLIBObjectWithStatus(url: url).json
    }

    private func fetchSingleLRCLIBObjectWithStatus(url: URL) async -> (json: [String: Any]?, respondedCleanly: Bool) {
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        req.setValue("MuseJRM/2.0 (iOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else {
            return (nil, false)
        }
        if http.statusCode == 404 {
            return (nil, true)
        }
        guard (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, false)
        }
        return (json, true)
    }

    private func fetchLRCLIBSearchArray(url: URL) async -> [[String: Any]] {
        await fetchLRCLIBSearchArrayWithStatus(url: url).rows
    }

    private func fetchLRCLIBSearchArrayWithStatus(url: URL) async -> (rows: [[String: Any]], respondedCleanly: Bool) {
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        req.setValue("MuseJRM/2.0 (iOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return ([], false)
        }
        return (Array(rows.prefix(15)), true)
    }

    private func buildLyricsFromLRCLIBRow(_ row: [String: Any], cacheKey: String, duration: Double?) -> ResolvedTrackLyrics? {
        let track = (row["trackName"] as? String) ?? ""
        let artist = (row["artistName"] as? String) ?? ""
        let dur = (row["duration"] as? NSNumber)?.doubleValue
        if let synced = row["syncedLyrics"] as? String, !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = Self.parseLRCOrPlain(text: synced, duration: duration ?? dur)
            if !parsed.lines.isEmpty {
                return ResolvedTrackLyrics(
                    cacheKey: cacheKey,
                    trackTitle: track,
                    artistName: artist,
                    isTimeSynced: parsed.isSynced,
                    sourceLabel: parsed.isSynced ? "Synced Lyrics" : "Lyrics",
                    attributionText: "Time-synced via LRCLIB",
                    syncedOffsetSeconds: 0,
                    tempoScale: 1.0,
                    expectedDurationSeconds: dur,
                    lines: parsed.lines
                )
            }
        }
        if let plain = row["plainLyrics"] as? String, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = Self.parseLRCOrPlain(text: plain, duration: duration ?? dur)
            if !parsed.lines.isEmpty {
                return ResolvedTrackLyrics(
                    cacheKey: cacheKey,
                    trackTitle: track,
                    artistName: artist,
                    isTimeSynced: false,
                    sourceLabel: "Plain Lyrics",
                    attributionText: "Lyrics via LRCLIB",
                    syncedOffsetSeconds: 0,
                    tempoScale: 1.0,
                    expectedDurationSeconds: dur,
                    lines: parsed.lines
                )
            }
        }
        return nil
    }

    private func scoreLRCLIBRow(
        _ row: [String: Any],
        targetSong: String,
        coreSong: String,
        targetArtist: String,
        targetDuration: Double?,
        strictArtistlessGuard: Bool
    ) -> LRCLIBCandidate {
        let trackName = (row["trackName"] as? String) ?? ""
        let artistName = (row["artistName"] as? String) ?? ""
        let synced = row["syncedLyrics"] as? String
        let plain = row["plainLyrics"] as? String
        let dur = (row["duration"] as? NSNumber)?.doubleValue
        let isInstrumental = (row["instrumental"] as? Bool) == true

        var score = 0
        if let synced, !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            score += 65
        } else if let plain, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            score += 20
        } else if isInstrumental {
            return LRCLIBCandidate(trackName: trackName, artistName: artistName, albumName: nil, duration: dur, syncedLyrics: nil, plainLyrics: nil, score: -100)
        }

        let normTargetSong = Self.normalizeComparable(targetSong)
        let normCoreSong = Self.normalizeComparable(coreSong)
        let normHitSong = Self.normalizeComparable(trackName)

        let exactTitleMatch = !normHitSong.isEmpty && (
            normHitSong == normTargetSong || (!normCoreSong.isEmpty && normHitSong == normCoreSong)
        )
        if !normHitSong.isEmpty {
            if normHitSong == normTargetSong {
                score += 45
            } else if !normCoreSong.isEmpty && normHitSong == normCoreSong {
                score += 36
            } else if !normTargetSong.isEmpty && (normHitSong.contains(normTargetSong) || normTargetSong.contains(normHitSong)) {
                score += 25
            } else if !normCoreSong.isEmpty && (normHitSong.contains(normCoreSong) || normCoreSong.contains(normHitSong)) {
                score += 18
            }
        }

        let normTargetArtist = Self.normalizeComparable(targetArtist)
        let normHitArtist = Self.normalizeComparable(artistName)
        var artistMatched = false
        if !normTargetArtist.isEmpty && !normHitArtist.isEmpty {
            if normHitArtist == normTargetArtist {
                score += 40
                artistMatched = true
            } else if normHitArtist.contains(normTargetArtist) || normTargetArtist.contains(normHitArtist) {
                score += 22
                artistMatched = true
            } else {
                score -= 15
            }
        }

        var durationClose = false
        if let targetDuration, let dur, targetDuration > 5 {
            let diff = abs(targetDuration - dur)
            if diff <= 2.5 {
                score += 50
                durationClose = true
            } else if diff <= 7.0 {
                score += 25
                durationClose = true
            } else if diff > 12.0 {
                score -= diff > 22.0 ? 60 : 35
            }
        }

        // Score bidirectional version compatibility (clean vs explicit, remix, live, slowed, demo, v1/v2, pt2, etc.)
        let hitCombined = "\(trackName) \((row["albumName"] as? String) ?? "")"
        score += Self.versionCompatibilityScore(
            targetText: targetSong,
            candidateText: hitCombined,
            targetDuration: targetDuration,
            candidateDuration: dur,
            includeDurationScore: false
        )

        // Prefer clean monolingual LRC over bilingual duplicate-timestamp LRCs (same [mm:ss.xx] used for JP + Romaji/EN).
        if let synced, !synced.isEmpty {
            let linesWithTags = synced.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            var timestamps: [String] = []
            timestamps.reserveCapacity(linesWithTags.count)
            for l in linesWithTags {
                if let r = l.range(of: #"^\[\d{1,3}:\d{2}(?:[\.:]\d{1,3})?\]"#, options: .regularExpression) {
                    timestamps.append(String(l[r]))
                }
            }
            if timestamps.count >= 8 {
                let uniqueCount = Set(timestamps).count
                if Double(uniqueCount) / Double(timestamps.count) < 0.72 {
                    score -= 28
                }
            }
        }

        // Prevent false positives when retrying title-only or mismatched uploader channel tags
        if strictArtistlessGuard && !artistMatched {
            let wordCount = normTargetSong.split(separator: " ").count
            guard exactTitleMatch, (durationClose || wordCount >= 2) else {
                return LRCLIBCandidate(trackName: trackName, artistName: artistName, albumName: nil, duration: dur, syncedLyrics: nil, plainLyrics: nil, score: -100)
            }
        }

        return LRCLIBCandidate(
            trackName: trackName,
            artistName: artistName,
            albumName: row["albumName"] as? String,
            duration: dur,
            syncedLyrics: synced,
            plainLyrics: plain,
            score: score
        )
    }

    // MARK: - Studio Word-Level Karaoke Lyrics (NetEase YRC + Kugou KRC)

    private func fetchFromStudioKaraoke(
        cacheKey: String,
        song: String,
        artist: String,
        duration: Double?
    ) async -> ResolvedTrackLyrics? {
        await fetchStudioKaraokeCandidates(
            cacheKey: cacheKey,
            song: song,
            artist: artist,
            duration: duration
        ).first
    }

    private func fetchStudioKaraokeCandidates(
        cacheKey: String,
        song: String,
        artist: String,
        duration: Double?
    ) async -> [ResolvedTrackLyrics] {
        await fetchStudioKaraokeCandidatesWithStatus(
            cacheKey: cacheKey,
            song: song,
            artist: artist,
            duration: duration
        ).candidates
    }

    private func fetchStudioKaraokeCandidatesWithStatus(
        cacheKey: String,
        song: String,
        artist: String,
        duration: Double?
    ) async -> ProviderFetchOutcome {
        let querySong = Self.normalizeSmartPunctuation(song).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !querySong.isEmpty else { return ProviderFetchOutcome(candidates: [], respondedCleanly: false) }
        let rawArtist = Self.normalizeSmartPunctuation(artist)
        let canonArtist = ArtistDatabase.canonicalizeSingle(rawArtist)
        let queryArtist = canonArtist.isEmpty ? rawArtist : canonArtist

        async let neteaseTask = fetchTopNetEaseKaraokeCandidatesWithStatus(
            cacheKey: cacheKey,
            song: querySong,
            artist: queryArtist,
            duration: duration,
            maxResults: 2
        )
        async let kugouTask = fetchTopKugouKaraokeCandidatesWithStatus(
            cacheKey: cacheKey,
            song: querySong,
            artist: queryArtist,
            duration: duration,
            maxResults: 2
        )
        let (netease, kugou) = await (neteaseTask, kugouTask)
        return ProviderFetchOutcome(
            candidates: netease.candidates + kugou.candidates,
            respondedCleanly: netease.respondedCleanly || kugou.respondedCleanly
        )
    }

    private func fetchFromNetEaseKaraoke(
        cacheKey: String,
        song: String,
        artist: String,
        duration: Double?
    ) async -> ResolvedTrackLyrics? {
        await fetchTopNetEaseKaraokeCandidates(
            cacheKey: cacheKey,
            song: song,
            artist: artist,
            duration: duration,
            maxResults: 1
        ).first
    }

    private func fetchTopNetEaseKaraokeCandidates(
        cacheKey: String,
        song: String,
        artist: String,
        duration: Double?,
        maxResults: Int = 2
    ) async -> [ResolvedTrackLyrics] {
        await fetchTopNetEaseKaraokeCandidatesWithStatus(
            cacheKey: cacheKey,
            song: song,
            artist: artist,
            duration: duration,
            maxResults: maxResults
        ).candidates
    }

    private func fetchTopNetEaseKaraokeCandidatesWithStatus(
        cacheKey: String,
        song: String,
        artist: String,
        duration: Double?,
        maxResults: Int = 2
    ) async -> ProviderFetchOutcome {
        guard let searchURL = URL(string: "https://music.163.com/api/search/get") else {
            return ProviderFetchOutcome(candidates: [], respondedCleanly: false)
        }
        let fullQuery = [artist, song].filter { !$0.isEmpty }.joined(separator: " ")
        let coreSong = Self.extractCoreSongTitle(song)
        let coreQuery = [artist, coreSong].filter { !$0.isEmpty }.joined(separator: " ")
        var respondedCleanly = false

        func searchSongs(query: String) async -> (songs: [[String: Any]], clean: Bool) {
            guard !query.isEmpty else { return ([], false) }
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._* ")
            let encodedQuery = (query.addingPercentEncoding(withAllowedCharacters: allowed) ?? query)
                .replacingOccurrences(of: " ", with: "+")
            var req = URLRequest(url: searchURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 5
            req.httpBody = "s=\(encodedQuery)&type=1&limit=6".data(using: .utf8)
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X)", forHTTPHeaderField: "User-Agent")
            req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return ([], false)
            }
            let resultObj = json["result"] as? [String: Any]
            let songs = (resultObj?["songs"] as? [[String: Any]]) ?? []
            return (songs, true)
        }

        let firstSearch = await searchSongs(query: fullQuery)
        if firstSearch.clean { respondedCleanly = true }
        var songs = firstSearch.songs
        if songs.isEmpty && !coreQuery.isEmpty && coreQuery.lowercased() != fullQuery.lowercased() {
            let secondSearch = await searchSongs(query: coreQuery)
            if secondSearch.clean { respondedCleanly = true }
            songs = secondSearch.songs
        }
        guard !songs.isEmpty else {
            return ProviderFetchOutcome(candidates: [], respondedCleanly: respondedCleanly)
        }

        var scoredHits: [(id: Int, title: String, artist: String, durationSec: Double?, score: Int)] = []
        let normSong = Self.normalizeComparable(song)
        let normCore = Self.normalizeComparable(coreSong)
        let normArtist = Self.normalizeComparable(artist)
        let targetText = "\(song) \(artist)"

        for row in songs {
            guard let sid = row["id"] as? Int,
                  let rTitle = row["name"] as? String else { continue }
            let rArtists = ((row["artists"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
            let rArtist = rArtists.first ?? ""
            let rDur = (row["duration"] as? Double).map { $0 / 1000.0 } ?? (row["duration"] as? Int).map { Double($0) / 1000.0 }

            let nTitle = Self.normalizeComparable(rTitle)
            let nArtist = Self.normalizeComparable(rArtist)
            var score = 0
            if nTitle == normSong || (!normCore.isEmpty && nTitle == normCore) { score += 50 }
            else if nTitle.contains(normCore) || (!nTitle.isEmpty && normCore.contains(nTitle)) { score += 26 }
            else { continue }

            if !normArtist.isEmpty {
                if nArtist == normArtist || rArtists.contains(where: { Self.normalizeComparable($0) == normArtist }) {
                    score += 40
                } else if !nArtist.isEmpty && (nArtist.contains(normArtist) || normArtist.contains(nArtist)) {
                    score += 24
                } else {
                    score -= 20
                }
            }

            if let duration, let rDur, duration > 5 {
                let diff = abs(duration - rDur)
                if diff <= 3.0 { score += 35 }
                else if diff <= 9.0 { score += 18 }
                else if diff > 18.0 { score -= 45 }
            }

            score += Self.versionCompatibilityScore(
                targetText: targetText,
                candidateText: "\(rTitle) \(rArtist)",
                targetDuration: duration,
                candidateDuration: rDur,
                includeDurationScore: false
            )

            if score >= 50 {
                scoredHits.append((sid, rTitle, rArtist, rDur, score))
            }
        }

        let topHits = Array(scoredHits.sorted { $0.score > $1.score }.prefix(maxResults))
        guard !topHits.isEmpty else {
            return ProviderFetchOutcome(candidates: [], respondedCleanly: respondedCleanly)
        }

        let results: [ResolvedTrackLyrics] = await withTaskGroup(of: ResolvedTrackLyrics?.self) { group in
            for chosen in topHits {
                group.addTask {
                    guard let lyrURL = URL(string: "https://music.163.com/api/song/lyric/v1?id=\(chosen.id)&lv=1&kv=1&tv=-1&yv=1") else {
                        return nil
                    }
                    var lyrReq = URLRequest(url: lyrURL)
                    lyrReq.timeoutInterval = 5
                    lyrReq.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X)", forHTTPHeaderField: "User-Agent")
                    lyrReq.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")

                    guard let (lData, lResp) = try? await URLSession.shared.data(for: lyrReq),
                          let lHttp = lResp as? HTTPURLResponse, (200...299).contains(lHttp.statusCode),
                          let lJson = try? JSONSerialization.jsonObject(with: lData) as? [String: Any],
                          let yrcObj = lJson["yrc"] as? [String: Any],
                          let yrcText = yrcObj["lyric"] as? String, !yrcText.isEmpty else {
                        return nil
                    }

                    let lines = Self.parseKaraokeTimedLines(
                        text: yrcText,
                        isKugouKRC: false,
                        song: chosen.title,
                        artist: chosen.artist,
                        duration: duration ?? chosen.durationSec
                    )
                    guard lines.filter({ !$0.isInstrumentalBreak }).count >= 6 else { return nil }
                    return ResolvedTrackLyrics(
                        cacheKey: cacheKey,
                        trackTitle: chosen.title,
                        artistName: chosen.artist,
                        isTimeSynced: true,
                        sourceLabel: "Word-Synced Lyrics · Studio",
                        attributionText: "Word-by-word karaoke sync via NetEase",
                        syncedOffsetSeconds: 0,
                        expectedDurationSeconds: chosen.durationSec ?? duration,
                        lines: lines
                    )
                }
            }
            var out: [ResolvedTrackLyrics] = []
            for await item in group {
                if let item { out.append(item) }
            }
            return out
        }
        return ProviderFetchOutcome(candidates: results, respondedCleanly: respondedCleanly)
    }

    private func fetchFromKugouKaraoke(
        cacheKey: String,
        song: String,
        artist: String,
        duration: Double?
    ) async -> ResolvedTrackLyrics? {
        await fetchTopKugouKaraokeCandidates(
            cacheKey: cacheKey,
            song: song,
            artist: artist,
            duration: duration,
            maxResults: 1
        ).first
    }

    private func fetchTopKugouKaraokeCandidates(
        cacheKey: String,
        song: String,
        artist: String,
        duration: Double?,
        maxResults: Int = 2
    ) async -> [ResolvedTrackLyrics] {
        await fetchTopKugouKaraokeCandidatesWithStatus(
            cacheKey: cacheKey,
            song: song,
            artist: artist,
            duration: duration,
            maxResults: maxResults
        ).candidates
    }

    private func fetchTopKugouKaraokeCandidatesWithStatus(
        cacheKey: String,
        song: String,
        artist: String,
        duration: Double?,
        maxResults: Int = 2
    ) async -> ProviderFetchOutcome {
        let fullKeyword = [artist, song].filter { !$0.isEmpty }.joined(separator: " - ")
        let coreSong = Self.extractCoreSongTitle(song)
        let coreKeyword = [artist, coreSong].filter { !$0.isEmpty }.joined(separator: " - ")
        guard !fullKeyword.isEmpty else {
            return ProviderFetchOutcome(candidates: [], respondedCleanly: false)
        }
        var respondedCleanly = false

        func searchKugou(keyword: String) async -> (candidates: [[String: Any]], clean: Bool) {
            guard !keyword.isEmpty else { return ([], false) }
            var comps = URLComponents(string: "https://lyrics.kugou.com/search")
            var items = [
                URLQueryItem(name: "ver", value: "1"),
                URLQueryItem(name: "man", value: "yes"),
                URLQueryItem(name: "client", value: "pc"),
                URLQueryItem(name: "keyword", value: keyword)
            ]
            if let duration, duration > 5 {
                items.append(URLQueryItem(name: "duration", value: String(Int((duration * 1000.0).rounded()))))
            }
            comps?.queryItems = items
            guard let searchURL = comps?.url else { return ([], false) }

            var req = URLRequest(url: searchURL)
            req.timeoutInterval = 5
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X)", forHTTPHeaderField: "User-Agent")

            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return ([], false)
            }
            let candidates = (json["candidates"] as? [[String: Any]]) ?? []
            return (candidates, true)
        }

        let firstSearch = await searchKugou(keyword: fullKeyword)
        if firstSearch.clean { respondedCleanly = true }
        var candidates = firstSearch.candidates
        if candidates.isEmpty && !coreKeyword.isEmpty && coreKeyword.lowercased() != fullKeyword.lowercased() {
            let secondSearch = await searchKugou(keyword: coreKeyword)
            if secondSearch.clean { respondedCleanly = true }
            candidates = secondSearch.candidates
        }
        guard !candidates.isEmpty else {
            return ProviderFetchOutcome(candidates: [], respondedCleanly: respondedCleanly)
        }

        let normSong = Self.normalizeComparable(song)
        let normCore = Self.normalizeComparable(coreSong)
        let normArtist = Self.normalizeComparable(artist)
        let targetText = "\(song) \(artist)"

        var scored: [(id: String, accesskey: String, song: String, singer: String, durSec: Double?, score: Int)] = []
        for cand in candidates.prefix(8) {
            guard let cid = cand["id"] as? String,
                  let key = cand["accesskey"] as? String,
                  let cSong = cand["song"] as? String else { continue }
            let cSinger = (cand["singer"] as? String) ?? ""
            let cDur = (cand["duration"] as? Double).map { $0 / 1000.0 } ?? (cand["duration"] as? Int).map { Double($0) / 1000.0 }
            let nTitle = Self.normalizeComparable(cSong)
            let nSinger = Self.normalizeComparable(cSinger)

            var score = 0
            if nTitle == normSong || (!normCore.isEmpty && nTitle == normCore) { score += 50 }
            else if nTitle.contains(normCore) || (!nTitle.isEmpty && normCore.contains(nTitle)) { score += 26 }
            else { continue }

            if !normArtist.isEmpty {
                if nSinger == normArtist { score += 40 }
                else if !nSinger.isEmpty && (nSinger.contains(normArtist) || normArtist.contains(nSinger)) { score += 25 }
                else { score -= 20 }
            }
            if let duration, let cDur, duration > 5 {
                let diff = abs(duration - cDur)
                if diff <= 3.0 { score += 35 }
                else if diff <= 9.0 { score += 18 }
                else if diff > 18.0 { score -= 45 }
            }

            score += Self.versionCompatibilityScore(
                targetText: targetText,
                candidateText: "\(cSong) \(cSinger)",
                targetDuration: duration,
                candidateDuration: cDur,
                includeDurationScore: false
            )

            if score >= 50 {
                scored.append((cid, key, cSong, cSinger, cDur, score))
            }
        }

        let topHits = Array(scored.sorted { $0.score > $1.score }.prefix(maxResults))
        guard !topHits.isEmpty else {
            return ProviderFetchOutcome(candidates: [], respondedCleanly: respondedCleanly)
        }

        let results: [ResolvedTrackLyrics] = await withTaskGroup(of: ResolvedTrackLyrics?.self) { group in
            for chosen in topHits {
                group.addTask {
                    var dlComps = URLComponents(string: "https://lyrics.kugou.com/download")
                    dlComps?.queryItems = [
                        URLQueryItem(name: "ver", value: "1"),
                        URLQueryItem(name: "client", value: "pc"),
                        URLQueryItem(name: "id", value: chosen.id),
                        URLQueryItem(name: "accesskey", value: chosen.accesskey),
                        URLQueryItem(name: "fmt", value: "krc"),
                        URLQueryItem(name: "charset", value: "utf8")
                    ]
                    guard let dlURL = dlComps?.url else { return nil }

                    var dlReq = URLRequest(url: dlURL)
                    dlReq.timeoutInterval = 5
                    dlReq.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X)", forHTTPHeaderField: "User-Agent")

                    guard let (dlData, dlResp) = try? await URLSession.shared.data(for: dlReq),
                          let dlHttp = dlResp as? HTTPURLResponse, (200...299).contains(dlHttp.statusCode),
                          let dlJson = try? JSONSerialization.jsonObject(with: dlData) as? [String: Any],
                          let b64 = dlJson["content"] as? String,
                          let rawData = Data(base64Encoded: b64),
                          let krcText = Self.decodeKugouKRC(rawData), !krcText.isEmpty else {
                        return nil
                    }

                    let lines = Self.parseKaraokeTimedLines(
                        text: krcText,
                        isKugouKRC: true,
                        song: chosen.song,
                        artist: chosen.singer,
                        duration: duration ?? chosen.durSec
                    )
                    guard lines.filter({ !$0.isInstrumentalBreak }).count >= 6 else { return nil }
                    return ResolvedTrackLyrics(
                        cacheKey: cacheKey,
                        trackTitle: chosen.song,
                        artistName: chosen.singer,
                        isTimeSynced: true,
                        sourceLabel: "Word-Synced Lyrics · Studio",
                        attributionText: "Word-by-word karaoke sync via Kugou",
                        syncedOffsetSeconds: 0,
                        expectedDurationSeconds: chosen.durSec ?? duration,
                        lines: lines
                    )
                }
            }
            var out: [ResolvedTrackLyrics] = []
            for await item in group {
                if let item { out.append(item) }
            }
            return out
        }
        return ProviderFetchOutcome(candidates: results, respondedCleanly: respondedCleanly)
    }

    nonisolated private static func decodeKugouKRC(_ data: Data) -> String? {
        guard data.count > 10, data.prefix(4) == Data([0x6B, 0x72, 0x63, 0x31]) else {
            return nil
        }
        let key: [UInt8] = [0x40, 0x47, 0x61, 0x77, 0x5E, 0x32, 0x74, 0x47, 0x51, 0x36, 0x31, 0x2D, 0xCE, 0xD2, 0x6E, 0x69]
        var xorBytes = Data(capacity: data.count - 4)
        for (i, byte) in data.dropFirst(4).enumerated() {
            xorBytes.append(byte ^ key[i % 16])
        }
        // Zlib RFC 1950 header (2 bytes, e.g. 0x78 0x9c) + raw deflate payload + 4-byte adler32 trailer
        guard xorBytes.count > 6 else { return nil }
        let rawDeflate = Data(xorBytes.dropFirst(2).dropLast(4))
        guard let decompressed = try? (rawDeflate as NSData).decompressed(using: .zlib) as Data else {
            return nil
        }
        return String(data: decompressed, encoding: .utf8)
    }

    nonisolated private static func parseKaraokeTimedLines(
        text: String,
        isKugouKRC: Bool,
        song: String,
        artist: String,
        duration: Double?
    ) -> [SyncedLyricLine] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        let rawLines = normalized.components(separatedBy: "\n")

        guard let lineRegex = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\](.*)$"#),
              let tokenRegex = try? NSRegularExpression(
                  pattern: isKugouKRC ? #"<(\d+),(\d+),\d+>([^<]*)"# : #"\((\d+),(\d+),\d+\)([^\(]*)"#
              ) else {
            return []
        }

        let normSongArtist = normalizeComparable("\(song) \(artist)")
        var rawBuilt: [(start: Double, end: Double, text: String, words: [LyricWordTiming])] = []

        for rawLine in rawLines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("{"),
                  trimmed.hasPrefix("[") else { continue }
            let nsLine = trimmed as NSString
            guard let lm = lineRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: nsLine.length)),
                  lm.numberOfRanges > 3,
                  let startMs = Double(nsLine.substring(with: lm.range(at: 1))),
                  let durMs = Double(nsLine.substring(with: lm.range(at: 2))) else {
                continue
            }
            let body = nsLine.substring(with: lm.range(at: 3))
            let lineStart = startMs / 1000.0
            let lineEnd = max(lineStart + 0.35, (startMs + max(durMs, 350.0)) / 1000.0)

            let nsBody = body as NSString
            let matches = tokenRegex.matches(in: body, range: NSRange(location: 0, length: nsBody.length))
            var segments: [(text: String, start: Double, end: Double)] = []
            for m in matches where m.numberOfRanges > 3 {
                guard let tRaw = Double(nsBody.substring(with: m.range(at: 1))),
                      let dRaw = Double(nsBody.substring(with: m.range(at: 2))) else { continue }
                let tok = nsBody.substring(with: m.range(at: 3))
                let wStart = isKugouKRC ? (lineStart + tRaw / 1000.0) : (tRaw / 1000.0)
                let wEnd = max(wStart + 0.05, wStart + (dRaw / 1000.0))
                segments.append((tok, max(lineStart, wStart), min(lineEnd + 0.5, wEnd)))
            }

            // Preserve syllable-level CJK timings (without adding spaces) while keeping clean ASCII words.
            func isCJKScalar(_ s: UnicodeScalar) -> Bool {
                let v = s.value
                return (0x3040...0x30FF).contains(v)
                    || (0x4E00...0x9FFF).contains(v)
                    || (0x3400...0x4DBF).contains(v)
                    || (0xAC00...0xD7AF).contains(v)
            }
            func isSmallKanaOrPunct(_ ch: Character) -> Bool {
                let attachSet: Set<Character> = [
                    "ぁ","ぃ","ぅ","ぇ","ぉ","ゃ","ゅ","ょ","っ","ゎ","ゐ","ゑ",
                    "ァ","ィ","ゥ","ェ","ォ","ャ","ュ","ョ","ッ","ヮ","ヶ","ヵ","ー",
                    "！","？","。","、","・","!", "?", ".", ",", ";", ":", "'", "’", "-", "…", "~"
                ]
                return attachSet.contains(ch)
            }

            var mergedWords: [LyricWordTiming] = []
            var curText = ""
            var curStart: Double?
            var curEnd: Double = lineStart
            var curIsCJK = false

            func flushWord(trailingSpace: Bool) {
                let clean = curText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty, let s = curStart {
                    mergedWords.append(
                        LyricWordTiming(
                            text: clean,
                            startTime: s,
                            endTime: max(s + 0.05, curEnd),
                            hasTrailingSpace: trailingSpace
                        )
                    )
                }
                curText = ""
                curStart = nil
                curIsCJK = false
            }

            for seg in segments {
                let rawTok = seg.text
                let hasLeadingSpace = rawTok.first?.isWhitespace == true
                if hasLeadingSpace && !curText.isEmpty {
                    flushWord(trailingSpace: true)
                }
                let trimmedTok = rawTok.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasTrailingSpace = rawTok.last?.isWhitespace == true

                guard !trimmedTok.isEmpty else {
                    if hasTrailingSpace && !curText.isEmpty {
                        flushWord(trailingSpace: true)
                    }
                    continue
                }

                let tokHasCJK = trimmedTok.unicodeScalars.contains(where: isCJKScalar)
                let isAttachOnly = trimmedTok.allSatisfy(isSmallKanaOrPunct)

                if !curText.isEmpty && !isAttachOnly {
                    if tokHasCJK != curIsCJK || (curIsCJK && tokHasCJK) {
                        flushWord(trailingSpace: false)
                    }
                }

                if curStart == nil { curStart = seg.start }
                curText += trimmedTok
                curEnd = max(curEnd, seg.end)
                curIsCJK = curIsCJK || tokHasCJK

                if hasTrailingSpace {
                    flushWord(trailingSpace: true)
                }
            }
            flushWord(trailingSpace: true)

            let plainText = mergedWords.enumerated().map { idx, w in
                (idx + 1 < mergedWords.count && w.hasTrailingSpace) ? "\(w.text) " : w.text
            }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !plainText.isEmpty else { continue }

            if SongAudioListener.isCreditOrHeaderLine(plainText, isIntroRegion: rawBuilt.count < 4) {
                continue
            }
            if rawBuilt.isEmpty, !normSongArtist.isEmpty, normalizeComparable(plainText) == normSongArtist {
                continue
            }

            rawBuilt.append((lineStart, max(lineEnd, mergedWords.last?.endTime ?? lineEnd), plainText, mergedWords))
        }

        var output: [SyncedLyricLine] = []
        for i in 0..<rawBuilt.count {
            let cur = rawBuilt[i]
            let nextStart = (i + 1 < rawBuilt.count) ? rawBuilt[i + 1].start : max(cur.end + 1.0, duration ?? (cur.end + 4.0))
            if i == 0 && cur.start > 5.0 {
                output.append(SyncedLyricLine(
                    startTime: 0.4,
                    endTime: max(1.0, cur.start - 0.35),
                    text: "",
                    words: [],
                    isInstrumentalBreak: true,
                    hasNativeWordTimings: false
                ))
            }
            let vocalGap = nextStart - cur.start
            let boundedEnd = vocalGap > 8.5 ? cur.end : min(cur.end, max(cur.start + 0.35, nextStart - 0.05))
            let wordDeadline = max(cur.start + 0.25, boundedEnd - 0.015)
            let lastWordEnd = cur.words.last?.endTime ?? boundedEnd
            let boundedWords: [LyricWordTiming] = {
                guard !cur.words.isEmpty else { return [] }
                if lastWordEnd <= wordDeadline { return cur.words }
                let origSpan = max(0.25, lastWordEnd - cur.start)
                let newSpan = max(0.20, wordDeadline - cur.start)
                let scale = newSpan / origSpan
                return cur.words.map { w in
                    let ws = cur.start + max(0, w.startTime - cur.start) * scale
                    let we = cur.start + max(0.04, w.endTime - cur.start) * scale
                    return LyricWordTiming(
                        id: w.id,
                        text: w.text,
                        startTime: min(wordDeadline - 0.04, ws),
                        endTime: min(wordDeadline, max(ws + 0.04, we)),
                        hasTrailingSpace: w.hasTrailingSpace
                    )
                }
            }()
            output.append(SyncedLyricLine(
                startTime: cur.start,
                endTime: boundedEnd,
                text: cur.text,
                words: boundedWords,
                isInstrumentalBreak: false,
                hasNativeWordTimings: true
            ))
            if vocalGap > 8.5 && i + 1 < rawBuilt.count {
                let breakStart = cur.end + 0.3
                let breakEnd = max(breakStart + 1.0, nextStart - 0.35)
                if breakEnd > breakStart + 1.0 {
                    output.append(SyncedLyricLine(
                        startTime: breakStart,
                        endTime: breakEnd,
                        text: "",
                        words: [],
                        isInstrumentalBreak: true,
                        hasNativeWordTimings: false
                    ))
                }
            }
        }
        return output
    }

    // MARK: - Genius Clean Plain Lyrics Fallback

    private func fetchFromGenius(
        cacheKey: String,
        song: String,
        artist: String
    ) async -> ResolvedTrackLyrics? {
        await fetchGeniusTrackDetails(cacheKey: cacheKey, song: song, artist: artist)?.lyrics
    }

    private func fetchTopGeniusCandidates(
        cacheKey: String,
        song: String,
        artist: String,
        maxResults: Int = 2
    ) async -> [ResolvedTrackLyrics] {
        let querySong = Self.normalizeSmartPunctuation(song)
        let rawArtist = Self.normalizeSmartPunctuation(artist)
        let canonicalArtist = ArtistDatabase.canonicalizeSingle(rawArtist)
        let queryArtist = canonicalArtist.isEmpty ? rawArtist : canonicalArtist
        let coreSong = Self.extractCoreSongTitle(querySong)

        let combined = [queryArtist, querySong].filter { !$0.isEmpty }.joined(separator: " ")
        var hits = await findTopGeniusHits(
            query: combined,
            targetSong: querySong,
            coreSong: coreSong,
            targetArtist: queryArtist,
            maxResults: maxResults
        ).filter { $0.score >= 35 }

        if hits.isEmpty {
            let titleQuery = coreSong.isEmpty ? querySong : coreSong
            if !queryArtist.isEmpty, !titleQuery.isEmpty, titleQuery.lowercased() != combined.lowercased() {
                hits = await findTopGeniusHits(
                    query: titleQuery,
                    targetSong: querySong,
                    coreSong: coreSong,
                    targetArtist: queryArtist,
                    maxResults: maxResults
                ).filter { $0.score >= 42 }
            }
        }
        guard !hits.isEmpty else { return [] }

        return await withTaskGroup(of: ResolvedTrackLyrics?.self) { group in
            for hit in hits {
                group.addTask {
                    await self.loadGeniusPage(hit: hit, cacheKey: cacheKey)
                }
            }
            var out: [ResolvedTrackLyrics] = []
            for await item in group {
                if let item { out.append(item) }
            }
            return out
        }
    }

    nonisolated static func isUsableGeniusArtworkURL(_ urlString: String) -> Bool {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return false
        }
        let lower = trimmed.lowercased()
        if lower.contains("default_cover_image")
            || lower.contains("default_avatar")
            || lower.contains("default_cover_art") {
            return false
        }
        return true
    }

    nonisolated private static func geniusArtworkLookupKey(title: String, artist: String) -> String {
        "genius_art::\(normalizeComparable(title))|\(normalizeComparable(artist))"
    }

    func cachedGeniusArtworkURL(for cacheKey: String, title: String? = nil, artist: String? = nil) -> URL? {
        if let direct = geniusArtworkURLByKey[cacheKey] {
            return direct
        }
        if let title, let artist, !title.isEmpty {
            let lookupKey = Self.geniusArtworkLookupKey(title: title, artist: artist)
            if let byMeta = geniusArtworkURLByKey[lookupKey] {
                return byMeta
            }
        }
        return nil
    }

    private func applyGeniusArtworkIfMissing(for item: MediaItem, lyrics: ResolvedTrackLyrics, oldKey: String? = nil) {
        guard !item.relativePath.hasPrefix("__remote__/"),
              lyrics.attributionText?.localizedCaseInsensitiveContains("Genius") == true else {
            return
        }
        let path = item.relativePath
        let existingMeta = MediaManager.shared.customMetadata(forRelativePath: path)
        guard existingMeta?.coverFileName == nil,
              MediaManager.shared.thumbnails[path] == nil else {
            return
        }
        let artworkURL = cachedGeniusArtworkURL(for: lyrics.cacheKey, title: lyrics.trackTitle, artist: lyrics.artistName)
            ?? oldKey.flatMap { cachedGeniusArtworkURL(for: $0) }
        guard let artworkURL else { return }

        let fallbackTitle = item.displayTitle
        let fallbackArtist = item.artist ?? ""
        let fallbackAlbum = existingMeta?.album ?? item.album
        let fallbackGenre = existingMeta?.genre
        let fallbackISRC = existingMeta?.isrc
        let fallbackSource = existingMeta?.autoIdentifiedSource ?? "Genius Cover Art"

        Task(priority: .utility) {
            var req = URLRequest(url: artworkURL)
            req.timeoutInterval = 12
            req.setValue(WebMediaDownloader.browserUserAgent, forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let image = UIImage(data: data),
                  image.size.width >= 60,
                  image.size.height >= 60 else {
                return
            }
            await MainActor.run {
                let latestMeta = MediaManager.shared.customMetadata(forRelativePath: path)
                guard latestMeta?.coverFileName == nil,
                      MediaManager.shared.thumbnails[path] == nil else {
                    return
                }
                _ = MediaManager.shared.applyAutoIdentifiedMetadata(
                    relativePath: path,
                    title: latestMeta?.title ?? fallbackTitle,
                    artist: latestMeta?.artist ?? fallbackArtist,
                    album: latestMeta?.album ?? fallbackAlbum,
                    genre: latestMeta?.genre ?? fallbackGenre,
                    isrc: latestMeta?.isrc ?? fallbackISRC,
                    coverImage: image,
                    source: latestMeta?.autoIdentifiedSource ?? fallbackSource,
                    forceOverwriteVerified: false
                )
            }
        }
    }

    func fetchGeniusTrackDetails(
        cacheKey: String = "genius_lookup",
        song: String,
        artist: String
    ) async -> (title: String, artist: String, album: String?, artworkURL: URL?, lyrics: ResolvedTrackLyrics)? {
        let querySong = Self.normalizeSmartPunctuation(song)
        let rawArtist = Self.normalizeSmartPunctuation(artist)
        let canonicalArtist = ArtistDatabase.canonicalizeSingle(rawArtist)
        let queryArtist = canonicalArtist.isEmpty ? rawArtist : canonicalArtist
        let coreSong = Self.extractCoreSongTitle(querySong)

        let combined = [queryArtist, querySong].filter { !$0.isEmpty }.joined(separator: " ")
        if let primaryHit = await findBestGeniusHit(query: combined, targetSong: querySong, coreSong: coreSong, targetArtist: queryArtist),
           primaryHit.score >= 35 {
            if let loaded = await loadGeniusPageWithAlbum(hit: primaryHit, cacheKey: cacheKey) {
                return loaded
            }
        }

        // Obscure / YouTube-channel rescue query: search Genius by song title cleanly if combined query missed
        let titleQuery = coreSong.isEmpty ? querySong : coreSong
        if !queryArtist.isEmpty, !titleQuery.isEmpty, titleQuery.lowercased() != combined.lowercased(),
           let rescueHit = await findBestGeniusHit(query: titleQuery, targetSong: querySong, coreSong: coreSong, targetArtist: queryArtist),
           rescueHit.score >= 42 {
            if let loaded = await loadGeniusPageWithAlbum(hit: rescueHit, cacheKey: cacheKey) {
                return loaded
            }
        }

        return nil
    }

    private func findBestGeniusHit(
        query: String,
        targetSong: String,
        coreSong: String,
        targetArtist: String
    ) async -> (url: URL, title: String, artist: String, artworkURL: URL?, score: Int)? {
        await findTopGeniusHits(
            query: query,
            targetSong: targetSong,
            coreSong: coreSong,
            targetArtist: targetArtist,
            maxResults: 1
        ).first
    }

    private func findTopGeniusHits(
        query: String,
        targetSong: String,
        coreSong: String,
        targetArtist: String,
        maxResults: Int = 2
    ) async -> [(url: URL, title: String, artist: String, artworkURL: URL?, score: Int)] {
        guard !query.isEmpty,
              let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let searchURL = URL(string: "https://genius.com/api/search/multi?q=\(encoded)&per_page=6") else {
            return []
        }

        var req = URLRequest(url: searchURL)
        req.timeoutInterval = 5
        req.setValue(WebMediaDownloader.browserUserAgent, forHTTPHeaderField: "User-Agent")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sections = (json["response"] as? [String: Any])?["sections"] as? [[String: Any]] else {
            return []
        }

        var scoredHits: [(url: URL, title: String, artist: String, artworkURL: URL?, score: Int)] = []
        var seenURLs = Set<URL>()
        let normSong = Self.normalizeComparable(targetSong)
        let normCore = Self.normalizeComparable(coreSong)
        let normArtist = Self.normalizeComparable(targetArtist)
        let targetText = "\(targetSong) \(targetArtist)"

        for section in sections {
            let sType = (section["type"] as? String) ?? ""
            guard sType == "song" || sType == "top_hit",
                  let hits = section["hits"] as? [[String: Any]] else { continue }
            for hit in hits {
                guard (hit["type"] as? String) == "song",
                      let result = hit["result"] as? [String: Any],
                      let urlStr = result["url"] as? String,
                      let url = URL(string: urlStr),
                      seenURLs.insert(url).inserted else { continue }
                let hTitle = (result["title"] as? String) ?? ""
                let hArtist = (result["artist_names"] as? String) ?? ""
                let rawArtwork = [
                    result["song_art_image_url"] as? String,
                    result["header_image_url"] as? String
                ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                 .first { Self.isUsableGeniusArtworkURL($0) }
                let artworkURL = rawArtwork.flatMap { URL(string: $0) }
                let normHitSong = Self.normalizeComparable(hTitle)
                let normHitArtist = Self.normalizeComparable(hArtist)

                var s = 0
                if !normHitSong.isEmpty {
                    if normHitSong == normSong { s += 50 }
                    else if !normCore.isEmpty && normHitSong == normCore { s += 42 }
                    else if !normSong.isEmpty && (normHitSong.contains(normSong) || normSong.contains(normHitSong)) { s += 25 }
                    else if !normCore.isEmpty && (normHitSong.contains(normCore) || normCore.contains(normHitSong)) { s += 18 }
                }
                if !normArtist.isEmpty && !normHitArtist.isEmpty {
                    if normHitArtist == normArtist { s += 40 }
                    else if normHitArtist.contains(normArtist) || normArtist.contains(normHitArtist) { s += 28 }
                }
                s += Self.versionCompatibilityScore(
                    targetText: targetText,
                    candidateText: "\(hTitle) \(hArtist)",
                    includeDurationScore: false
                )
                scoredHits.append((url, hTitle, hArtist, artworkURL, s))
            }
        }

        return Array(scoredHits.sorted { $0.score > $1.score }.prefix(maxResults))
    }

    private func loadGeniusPage(
        hit: (url: URL, title: String, artist: String, artworkURL: URL?, score: Int),
        cacheKey: String
    ) async -> ResolvedTrackLyrics? {
        await loadGeniusPageWithAlbum(hit: hit, cacheKey: cacheKey)?.lyrics
    }

    private func loadGeniusPageWithAlbum(
        hit: (url: URL, title: String, artist: String, artworkURL: URL?, score: Int),
        cacheKey: String
    ) async -> (title: String, artist: String, album: String?, artworkURL: URL?, lyrics: ResolvedTrackLyrics)? {
        var pageReq = URLRequest(url: hit.url)
        pageReq.timeoutInterval = 5
        pageReq.setValue(WebMediaDownloader.browserUserAgent, forHTTPHeaderField: "User-Agent")

        guard let (htmlData, pageResp) = try? await URLSession.shared.data(for: pageReq),
              let pageHTTP = pageResp as? HTTPURLResponse,
              (200...299).contains(pageHTTP.statusCode),
              let html = String(data: htmlData, encoding: .utf8) else {
            return nil
        }

        guard let plain = Self.extractGeniusLyricsText(fromHTML: html),
              !plain.isEmpty else {
            return nil
        }

        let parsed = Self.parseLRCOrPlain(text: plain, duration: nil)
        guard !parsed.lines.isEmpty else { return nil }

        let extractedAlbum: String? = {
            let patterns = [
                #"\\"(?:primaryAlbum|album)\\"\s*:\s*\{[^}]*\\"name\\"\s*:\s*\\"([^"\\]+)\\""#,
                #""(?:primaryAlbum|album)"\s*:\s*\{[^}]*"name"\s*:\s*"([^"]+)""#
            ]
            let fullRange = NSRange(location: 0, length: (html as NSString).length)
            for pat in patterns {
                if let regex = try? NSRegularExpression(pattern: pat),
                   let m = regex.firstMatch(in: html, range: fullRange),
                   m.numberOfRanges > 1 {
                    let raw = (html as NSString).substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !raw.isEmpty {
                        return Self.decodeHTMLEntities(raw)
                    }
                }
            }
            return nil
        }()

        let cleanTitle = hit.title.replacingOccurrences(of: #"\*+$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = ArtistDatabase.canonicalizeSingle(hit.artist)

        let resolved = ResolvedTrackLyrics(
            cacheKey: cacheKey,
            trackTitle: cleanTitle.isEmpty ? hit.title : cleanTitle,
            artistName: cleanArtist.isEmpty ? hit.artist : cleanArtist,
            isTimeSynced: false,
            sourceLabel: "Plain Lyrics",
            attributionText: "Lyrics via Genius",
            syncedOffsetSeconds: 0,
            lines: parsed.lines
        )
        if let artworkURL = hit.artworkURL {
            geniusArtworkURLByKey[cacheKey] = artworkURL
            geniusArtworkURLByKey[Self.geniusArtworkLookupKey(title: resolved.trackTitle, artist: resolved.artistName)] = artworkURL
        }
        return (resolved.trackTitle, resolved.artistName, extractedAlbum, hit.artworkURL, resolved)
    }

    // MARK: - YouTube Creator-Uploaded Timed Subtitles Fallback (Non-ASR)

    func fetchFromYouTubeCreatorSubtitles(
        item: MediaItem,
        cacheKey: String,
        song: String,
        artist: String
    ) async -> ResolvedTrackLyrics? {
        guard let videoID = MediaManager.shared.sourceVideoID(for: item),
              !videoID.isEmpty else {
            return nil
        }

        let captionTracks = await YouTubeStreamResolver.fetchCreatorCaptionTracks(videoID: videoID)
        guard !captionTracks.isEmpty else { return nil }

        let preferredLang = Locale.current.language.languageCode?.identifier.lowercased() ?? "en"
        let selectedTrack = captionTracks.first(where: { $0.languageCode.lowercased().hasPrefix(preferredLang) })
            ?? captionTracks.first(where: { $0.languageCode.lowercased().hasPrefix("en") })
            ?? captionTracks[0]

        guard var comps = URLComponents(url: selectedTrack.baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var items = comps.queryItems ?? []
        items.removeAll { $0.name.lowercased() == "fmt" }
        items.append(URLQueryItem(name: "fmt", value: "json3"))
        comps.queryItems = items
        guard let jsonURL = comps.url else { return nil }

        var req = URLRequest(url: jsonURL)
        req.timeoutInterval = 5
        req.setValue(WebMediaDownloader.browserUserAgent, forHTTPHeaderField: "User-Agent")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = dict["events"] as? [[String: Any]] else {
            return nil
        }

        var timedLines: [(start: Double, end: Double, text: String)] = []
        for evt in events {
            guard let tStartMs = (evt["tStartMs"] as? NSNumber)?.doubleValue,
                  let segs = evt["segs"] as? [[String: Any]] else { continue }
            let joined = segs.compactMap { $0["utf8"] as? String }.joined()
            let clean = joined
                .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }

            let lower = clean.lowercased()
            if lower == "[music]" || lower == "(music)" || lower == "[applause]" || lower == "♪" {
                continue
            }

            let startSec = max(0, tStartMs / 1000.0)
            let durMs = (evt["dDurationMs"] as? NSNumber)?.doubleValue ?? 3200.0
            let endSec = startSec + max(0.8, durMs / 1000.0)
            timedLines.append((startSec, endSec, Self.decodeHTMLEntities(clean)))
        }

        // Require at least a handful of lines so single title-card annotations aren't treated as full lyrics
        guard timedLines.count >= 4 else { return nil }

        var built: [SyncedLyricLine] = []
        if let first = timedLines.first, first.start > 5.5 {
            built.append(SyncedLyricLine(startTime: 0.4, endTime: first.start - 0.3, text: "", isInstrumentalBreak: true))
        }
        for i in 0..<timedLines.count {
            let cur = timedLines[i]
            let nextStart = (i + 1 < timedLines.count) ? timedLines[i + 1].start : cur.end
            let boundedEnd = min(nextStart, max(cur.start + 0.6, cur.end))
            let words = Self.synthesizeProportionalWordTimings(text: cur.text, lineStart: cur.start, lineEnd: boundedEnd)
            built.append(SyncedLyricLine(startTime: cur.start, endTime: boundedEnd, text: cur.text, words: words))
        }

        return ResolvedTrackLyrics(
            cacheKey: cacheKey,
            trackTitle: song,
            artistName: artist,
            isTimeSynced: true,
            sourceLabel: "YouTube Subtitles Synced",
            attributionText: "Timed captions (\(selectedTrack.name))",
            syncedOffsetSeconds: 0,
            lines: built
        )
    }

    // MARK: - LRC + Word Timing Parser

    nonisolated static func parseLRCOrPlain(text: String, duration: Double?) -> (isSynced: Bool, lines: [SyncedLyricLine]) {
        let normalizedText = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalizedText.components(separatedBy: "\n")

        let timestampRegex = try? NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{2})(?:[\.:](\d{1,3}))?\]"#)
        let enhancedWordRegex = try? NSRegularExpression(pattern: #"<(\d{1,3}):(\d{2})(?:[\.:](\d{1,3}))?>([^<]*)"#)
        let metaTagRegex = try? NSRegularExpression(pattern: #"^\[(ti|ar|al|au|by|re|ve|length|offset):([^\]]*)\]$"#, options: .caseInsensitive)

        var offsetMs: Double = 0
        var timedEntries: [(time: Double, rawBody: String)] = []

        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            if let metaTagRegex,
               let m = metaTagRegex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
               let tagRange = Range(m.range(at: 1), in: trimmed),
               let valRange = Range(m.range(at: 2), in: trimmed) {
                if trimmed[tagRange].lowercased() == "offset",
                   let parsedOffset = Double(trimmed[valRange].trimmingCharacters(in: .whitespaces)) {
                    offsetMs = parsedOffset
                }
                continue
            }

            guard let timestampRegex else { continue }
            let nsRange = NSRange(trimmed.startIndex..., in: trimmed)
            let matches = timestampRegex.matches(in: trimmed, range: nsRange)
            guard let lastMatch = matches.last else { continue }
            let lastEnd = lastMatch.range.upperBound
            let bodyStartIdx = trimmed.index(trimmed.startIndex, offsetBy: lastEnd)
            let bodyText = String(trimmed[bodyStartIdx...]).trimmingCharacters(in: .whitespaces)

            for m in matches {
                if let t = parseTimestampMatch(m, in: trimmed) {
                    timedEntries.append((max(0, t - offsetMs / 1000.0), bodyText))
                }
            }
        }

        if !timedEntries.isEmpty {
            timedEntries.sort { $0.time < $1.time }

            // Deduplicate bilingual dual-timestamp lines (same [mm:ss.xx] repeated for Native + Romaji/Translation).
            var dedupedEntries: [(time: Double, rawBody: String)] = []
            dedupedEntries.reserveCapacity(timedEntries.count)
            for entry in timedEntries {
                let cleanCurr = stripEnhancedTimestamps(entry.rawBody)
                if let last = dedupedEntries.last,
                   abs(entry.time - last.time) <= 0.05,
                   !cleanCurr.isEmpty {
                    let cleanPrev = stripEnhancedTimestamps(last.rawBody)
                    if !cleanPrev.isEmpty {
                        let prevNonLatin = cleanPrev.unicodeScalars.contains {
                            (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value)
                        }
                        let currNonLatin = cleanCurr.unicodeScalars.contains {
                            (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value)
                        }
                        // Prefer native non-Latin line when paired with a Latin/Romaji duplicate at the exact same timestamp.
                        if !prevNonLatin && currNonLatin {
                            dedupedEntries[dedupedEntries.count - 1] = entry
                        }
                        continue
                    }
                }
                dedupedEntries.append(entry)
            }
            timedEntries = dedupedEntries

            var built: [SyncedLyricLine] = []

            // Optional intro interlude dots when first lyric starts > 5.5s into the song
            if let first = timedEntries.first, first.time > 5.5, !first.rawBody.isEmpty {
                built.append(
                    SyncedLyricLine(
                        startTime: 0.4,
                        endTime: max(1.0, first.time - 0.35),
                        text: "",
                        words: [],
                        isInstrumentalBreak: true
                    )
                )
            }

            for i in 0..<timedEntries.count {
                let entry = timedEntries[i]
                let nextTime: Double = {
                    if let nextIdx = ((i + 1)..<timedEntries.count).first(where: { timedEntries[$0].time > entry.time + 0.05 }) {
                        return max(entry.time + 0.4, timedEntries[nextIdx].time)
                    }
                    if let duration, duration > entry.time + 0.5 {
                        return duration
                    }
                    return entry.time + 4.0
                }()

                let cleanPlain = stripEnhancedTimestamps(entry.rawBody)
                if cleanPlain.isEmpty {
                    // Explicit blank instrumental line in LRC if gap >= 3.2s
                    if nextTime - entry.time >= 3.2,
                       !(built.last?.isInstrumentalBreak ?? false) {
                        built.append(
                            SyncedLyricLine(
                                startTime: entry.time,
                                endTime: max(entry.time + 0.6, nextTime - 0.25),
                                text: "",
                                words: [],
                                isInstrumentalBreak: true
                            )
                        )
                    }
                    continue
                }

                let wordTimings: [LyricWordTiming]
                let hasNativeWords: Bool
                if let enhancedWordRegex,
                   let parsedEnhanced = parseEnhancedWords(
                       in: entry.rawBody,
                       lineStart: entry.time,
                       lineEnd: nextTime,
                       regex: enhancedWordRegex
                   ),
                   !parsedEnhanced.isEmpty {
                    wordTimings = parsedEnhanced
                    hasNativeWords = true
                } else {
                    wordTimings = synthesizeProportionalWordTimings(
                        text: cleanPlain,
                        lineStart: entry.time,
                        lineEnd: min(nextTime, entry.time + max(2.2, Double(cleanPlain.count) * 0.085))
                    )
                    hasNativeWords = false
                }

                // Cap vocal highlight end slightly before long pauses and inject Apple Music instrumental break dots
                let vocalGap = nextTime - entry.time
                let lineEndTime = vocalGap > 8.5 ? entry.time + min(5.5, max(2.8, Double(cleanPlain.count) * 0.08)) : nextTime

                built.append(
                    SyncedLyricLine(
                        startTime: entry.time,
                        endTime: lineEndTime,
                        text: cleanPlain,
                        words: wordTimings,
                        isInstrumentalBreak: false,
                        hasNativeWordTimings: hasNativeWords
                    )
                )

                if vocalGap > 8.5 && i + 1 < timedEntries.count {
                    let breakStart = lineEndTime + 0.3
                    let breakEnd = max(breakStart + 1.0, nextTime - 0.35)
                    if breakEnd > breakStart + 1.0 {
                        built.append(
                            SyncedLyricLine(
                                startTime: breakStart,
                                endTime: breakEnd,
                                text: "",
                                words: [],
                                isInstrumentalBreak: true
                            )
                        )
                    }
                }
            }

            return (true, built)
        }

        // Plain / Unsynced fallback
        let plainLines = rawLines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map {
                SyncedLyricLine(startTime: -1, endTime: -1, text: $0, words: [], isInstrumentalBreak: false)
            }
        return (false, plainLines)
    }

    nonisolated private static func parseTimestampMatch(_ match: NSTextCheckingResult, in text: String) -> Double? {
        guard let minRange = Range(match.range(at: 1), in: text),
              let secRange = Range(match.range(at: 2), in: text),
              let mins = Double(text[minRange]),
              let secs = Double(text[secRange]) else {
            return nil
        }
        var frac = 0.0
        if match.range(at: 3).location != NSNotFound,
           let fracRange = Range(match.range(at: 3), in: text) {
            let digits = String(text[fracRange])
            if let raw = Double(digits) {
                frac = digits.count >= 3 ? raw / 1000.0 : raw / 100.0
            }
        }
        return mins * 60.0 + secs + frac
    }

    nonisolated private static func stripEnhancedTimestamps(_ raw: String) -> String {
        raw.replacingOccurrences(
            of: #"<\d{1,3}:\d{2}(?:[\.:]\d{1,3})?>"#,
            with: "",
            options: .regularExpression
        )
        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func parseEnhancedWords(
        in raw: String,
        lineStart: Double,
        lineEnd: Double,
        regex: NSRegularExpression
    ) -> [LyricWordTiming]? {
        let matches = regex.matches(in: raw, range: NSRange(raw.startIndex..., in: raw))
        guard !matches.isEmpty else { return nil }

        var rawItems: [(time: Double, word: String)] = []
        for m in matches {
            guard let t = parseTimestampMatch(m, in: raw),
                  let textRange = Range(m.range(at: 4), in: raw) else { continue }
            let token = String(raw[textRange]).trimmingCharacters(in: .whitespaces)
            if !token.isEmpty {
                rawItems.append((max(lineStart, t), token))
            }
        }
        guard !rawItems.isEmpty else { return nil }

        var words: [LyricWordTiming] = []
        for i in 0..<rawItems.count {
            let start = rawItems[i].time
            let end = (i + 1 < rawItems.count) ? max(start + 0.08, rawItems[i + 1].time) : max(start + 0.25, lineEnd)
            words.append(LyricWordTiming(text: rawItems[i].word, startTime: start, endTime: end))
        }
        return words
    }

    nonisolated private static func synthesizeProportionalWordTimings(
        text: String,
        lineStart: Double,
        lineEnd: Double
    ) -> [LyricWordTiming] {
        let tokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return [] }
        let span = max(0.35, lineEnd - lineStart)

        let weights: [Double] = tokens.map { token in
            var w = Double(max(2, token.count))
            if token.hasSuffix(",") || token.hasSuffix(";") { w += 1.5 }
            if token.hasSuffix(".") || token.hasSuffix("!") || token.hasSuffix("?") { w += 2.2 }
            return w
        }
        let totalWeight = max(1.0, weights.reduce(0, +))
        var cursor = lineStart
        var result: [LyricWordTiming] = []

        for (idx, token) in tokens.enumerated() {
            let dur = span * (weights[idx] / totalWeight)
            let wordEnd = (idx == tokens.count - 1) ? lineEnd : (cursor + dur)
            result.append(LyricWordTiming(text: token, startTime: cursor, endTime: wordEnd))
            cursor = wordEnd
        }
        return result
    }

    // MARK: - Helpers & Genius HTML Extraction

    private func splitArtistAndSong(rawTitle: String, rawArtist: String) -> (song: String, artist: String) {
        let ytDetails = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: rawTitle,
            rawAuthor: rawArtist.isEmpty ? nil : rawArtist
        )
        var song = Self.stripNoisyTitleTokens(ytDetails.title)
        var artist = Self.stripNoisyArtistTokens(ytDetails.artist ?? "")

        if artist.isEmpty {
            let cleaned = ArtistDatabase.cleanSongTitleForSearch(rawTitle: rawTitle, rawArtistTag: rawArtist)
            let fallbackSong = Self.stripNoisyTitleTokens(cleaned.songOnly)
            if !fallbackSong.isEmpty { song = fallbackSong }
            artist = Self.stripNoisyArtistTokens(cleaned.artistHint ?? "")
        }

        for sep in [" - ", " — ", " – ", " | "] {
            if artist.isEmpty, let range = song.range(of: sep) {
                let left = String(song[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = String(song[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !left.isEmpty && !right.isEmpty {
                    artist = Self.stripNoisyArtistTokens(left)
                    song = Self.stripNoisyTitleTokens(right)
                    break
                }
            }
        }
        return (song.isEmpty ? rawTitle : song, artist)
    }

    private static func stripNoisyTitleTokens(_ text: String) -> String {
        ArtistDatabase.stripSmallLabelsAndNoiseForSearch(text)
            .replacingOccurrences(
                of: #"(?:\s*[\(\[]\s*(?:official|lyrics?|lyric video|audio|video|visualizer|mv|m/v|video\s+oficial|audio\s+oficial|clip\s+officiel|videoclip|letra|paroles|hd|4k|explicit|clean|mixed|dj\s*mix|remaster(?:ed)?(?:\s*\d{4})?)[^\)\]]*[\)\]]|【[^】]*(?:lyric|official|mv|sub|audio|full|hd|4k|和訳|歌詞)[^】]*】|\s+(?:official\s+(?:music\s+)?video|official\s+(?:audio|mv)|video\s+oficial|clip\s+officiel)\s*$)"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            .replacingOccurrences(of: #"\s*[\(\[]\s*(?:feat|ft|featuring)\.?\s+[^\)\]]*[\)\]]"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripNoisyArtistTokens(_ text: String) -> String {
        var s = text
            .replacingOccurrences(of: " - Topic", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "VEVO", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let comma = s.firstIndex(of: ","), !s[..<comma].isEmpty {
            s = String(s[..<comma]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    nonisolated private static func normalizeSmartPunctuation(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
            .replacingOccurrences(of: "\u{2013}", with: "-")
            .replacingOccurrences(of: "\u{2014}", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips remix/version/edit modifiers to uncover base song titles when an alternate upload has no dedicated entry.
    private static func extractCoreSongTitle(_ title: String) -> String {
        var s = normalizeSmartPunctuation(title)
        s = s.replacingOccurrences(
            of: #"\s*[\(\[]\s*(?:slowed(?:\s*(?:\+|&|and)?\s*reverb)?|sped\s*up|speed\s*up|nightcore|reverb|bass\s*boosted|acoustic(?:\s*version)?|unplugged|live(?:\s*at\s*[^\)\]]*)?|remix|rework|vip|edit|version|radio\s*edit|clean|explicit|dirty|uncensored|mixed|mix|dj\s*mix|demo|og|extended|alternate|alt\.?\s*version|v\d+|part\s*\w+|pt\.?\s*\w+|8d(?:\s*audio)?|cover)[^\)\]]*[\)\]]"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        s = s.replacingOccurrences(
            of: #"\s*[-–—]\s*(?:slowed(?:\s*(?:\+|&|and)?\s*reverb)?|sped\s*up|speed\s*up|nightcore|acoustic|unplugged|live|remix|radio\s*edit|clean|explicit|demo|extended)\s*$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static let versionTagRegexes: [(regex: NSRegularExpression, tag: String)] = {
        let specs: [(String, String)] = [
            (#"\b(?:clean(?:\s+version)?|edited\s+version)\b|(?:[\(\[\-–—]\s*edited\b)"#, "clean"),
            (#"\b(?:explicit|dirty|uncensored)\b"#, "explicit"),
            (#"\b(?:remix|rework|bootleg|flip)\b"#, "remix"),
            (#"\bvip\b"#, "vip"),
            (#"\b(?:radio\s+edit|studio\s+edit)\b|(?:[\(\[\-–—]\s*edit\b)"#, "edit"),
            (#"\blive\s+(?:at|in|from|version|session|performance|recording)\b|(?:[\(\[\-–—]\s*live\b)"#, "live"),
            (#"\b(?:acoustic|unplugged)\b"#, "acoustic"),
            (#"\bslowed\b"#, "slowed"),
            (#"\b(?:sped\s*up|speed\s*up|nightcore)\b"#, "sped_up"),
            (#"\b(?:instrumental|karaoke|8d(?:\s*audio)?)\b|伴奏"#, "instrumental"),
            (#"\bdemo\b"#, "demo"),
            (#"(?:[\(\[\-–—]\s*(?:og|original)\b)|\b(?:og\s+version|original\s+version)\b"#, "og"),
            (#"\bextended\b"#, "extended"),
            (#"\b(?:alternate|alt\.?\s+version)\b"#, "alternate"),
            (#"\bcover\s+version\b|(?:[\(\[\-–—]\s*cover\b)"#, "cover")
        ]
        return specs.compactMap { pattern, tag in
            guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
            return (rx, tag)
        }
    }()

    private nonisolated static let numberedVersionRegex = try? NSRegularExpression(
        pattern: #"\bv(?:er(?:sion)?)?[\s._-]*([1-9])\b"#,
        options: [.caseInsensitive]
    )

    private nonisolated static let numberedPartRegex = try? NSRegularExpression(
        pattern: #"\b(?:part|pt\.?)[\s._-]*([1-9]|ii|iii|iv)\b"#,
        options: [.caseInsensitive]
    )

    /// Extracts canonical version tags (clean, explicit, remix, live, acoustic, slowed, sped_up, demo, v1/v2, pt2, etc.)
    /// so different editions/versions of the same song title never silently substitute for one another.
    nonisolated static func canonicalVersionGroups(in text: String) -> Set<String> {
        let normalized = normalizeSmartPunctuation(text).lowercased()
        guard !normalized.isEmpty else { return [] }
        let range = NSRange(normalized.startIndex..., in: normalized)
        var tags = Set<String>()

        for entry in versionTagRegexes {
            if entry.regex.firstMatch(in: normalized, options: [], range: range) != nil {
                tags.insert(entry.tag)
            }
        }
        if let numberedVersionRegex {
            for match in numberedVersionRegex.matches(in: normalized, options: [], range: range) {
                if match.numberOfRanges >= 2, let r = Range(match.range(at: 1), in: normalized) {
                    tags.insert("v\(normalized[r])")
                }
            }
        }
        if let numberedPartRegex {
            for match in numberedPartRegex.matches(in: normalized, options: [], range: range) {
                if match.numberOfRanges >= 2, let r = Range(match.range(at: 1), in: normalized) {
                    let raw = String(normalized[r])
                    let mapped: String
                    switch raw {
                    case "ii": mapped = "2"
                    case "iii": mapped = "3"
                    case "iv": mapped = "4"
                    default: mapped = raw
                    }
                    tags.insert("pt\(mapped)")
                }
            }
        }
        return tags
    }

    /// Computes bidirectional version & duration compatibility between the target track metadata and a lyric candidate.
    nonisolated static func versionCompatibilityScore(
        targetText: String,
        candidateText: String,
        targetDuration: Double? = nil,
        candidateDuration: Double? = nil,
        includeDurationScore: Bool = true
    ) -> Int {
        let targetTags = canonicalVersionGroups(in: targetText)
        let candTags = canonicalVersionGroups(in: candidateText)
        var score = 0

        if (targetTags.contains("clean") && candTags.contains("explicit")) ||
            (targetTags.contains("explicit") && candTags.contains("clean")) {
            score -= 75
        }

        let matched = targetTags.intersection(candTags)
        score += min(60, matched.count * 35)

        // Penalize alternate version tags present on the candidate that the target track doesn't have
        // (normal unmarked tracks allow `[Explicit]` metadata on album entries).
        for tag in candTags where !targetTags.contains(tag) {
            if tag == "explicit" && !targetTags.contains("clean") { continue }
            score -= 55
        }

        // Penalize missing required version modifiers when the target track specifically asks for one.
        for tag in targetTags where !candTags.contains(tag) {
            if tag == "explicit" && !candTags.contains("clean") { continue }
            score -= 50
        }

        if includeDurationScore, let targetDuration, let candidateDuration, targetDuration > 5, candidateDuration > 5 {
            let diff = abs(targetDuration - candidateDuration)
            if diff <= 3.0 {
                score += 35
            } else if diff <= 7.0 {
                score += 18
            } else if diff > 22.0 {
                score -= 60
            } else if diff > 12.0 {
                score -= 35
            }
        }

        return score
    }

    nonisolated static func normalizeComparable(_ text: String) -> String {
        let stripped = normalizeSmartPunctuation(text)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .replacingOccurrences(
                of: #"(?<=\s)[\(\[][^\)\]]*(?:feat\.?|ft\.?|featuring|with|prod|official|video|audio|lyric|visualizer|mv|live|remix|rework|remaster|acoustic|unplugged|slowed|sped|nightcore|version|ver\.|edit|demo|clean|explicit|deluxe|bonus|radio|mono|stereo|instrumental|karaoke|tribute|piano|lullaby|cover|\d{4})[^\)\]]*[\)\]]"#,
                with: " ",
                options: .regularExpression
            )
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(stripped.unicodeScalars.count)
        var lastWasSpace = true
        for scalar in stripped.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                scalars.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace {
                scalars.append(" ")
                lastWasSpace = true
            }
        }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func extractGeniusLyricsText(fromHTML html: String) -> String? {
        guard let openTagRegex = try? NSRegularExpression(
            pattern: #"<div\b[^>]*data-lyrics-container\s*=\s*"true"[^>]*>"#,
            options: .caseInsensitive
        ),
              let divTokenRegex = try? NSRegularExpression(
                  pattern: #"<div\b[^>]*>|</div>"#,
                  options: .caseInsensitive
              ) else {
            return nil
        }

        let nsHTML = html as NSString
        let containerMatches = openTagRegex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))
        var chunks: [String] = []

        for match in containerMatches {
            let contentStart = match.range.upperBound
            var depth = 1
            var contentEnd = nsHTML.length

            let tokens = divTokenRegex.matches(
                in: html,
                range: NSRange(location: contentStart, length: nsHTML.length - contentStart)
            )
            for token in tokens {
                let tokenText = nsHTML.substring(with: token.range)
                if tokenText.lowercased().hasPrefix("</div") {
                    depth -= 1
                    if depth == 0 {
                        contentEnd = token.range.location
                        break
                    }
                } else {
                    depth += 1
                }
            }

            guard contentEnd > contentStart else { continue }
            var snippet = nsHTML.substring(with: NSRange(location: contentStart, length: contentEnd - contentStart))
            // Remove nested Genius non-lyric header/contributor blocks marked data-exclude-from-selection
            snippet = removeExcludedDivs(in: snippet)
            snippet = snippet
                .replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"</(?:div|p|li)>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            snippet = decodeHTMLEntities(snippet)
            let cleaned = snippet
                .replacingOccurrences(of: #"(?im)^\s*\d+\s+Contributors?.*$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(?im)^\s*\[(?:intro|verse|chorus|pre-?chorus|post-?chorus|bridge|outro|hook|refrain|interlude|skit|instrumental|break|part\s+\w+)[^\]]*\]\s*$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                chunks.append(cleaned)
            }
        }

        let joined = chunks.joined(separator: "\n\n")
            .replacingOccurrences(of: #"[ \t]+\n"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    nonisolated private static func removeExcludedDivs(in html: String) -> String {
        guard let exclRegex = try? NSRegularExpression(
            pattern: #"<div\b[^>]*data-exclude-from-selection\s*=\s*"true"[^>]*>"#,
            options: .caseInsensitive
        ),
              let divTokenRegex = try? NSRegularExpression(
                  pattern: #"<div\b[^>]*>|</div>"#,
                  options: .caseInsensitive
              ) else {
            return html
        }

        var working = html
        while let match = exclRegex.firstMatch(in: working, range: NSRange(location: 0, length: (working as NSString).length)) {
            let nsWorking = working as NSString
            var depth = 1
            var closeEnd = nsWorking.length
            let tokens = divTokenRegex.matches(
                in: working,
                range: NSRange(location: match.range.upperBound, length: nsWorking.length - match.range.upperBound)
            )
            for token in tokens {
                let txt = nsWorking.substring(with: token.range)
                if txt.lowercased().hasPrefix("</div") {
                    depth -= 1
                    if depth == 0 {
                        closeEnd = token.range.upperBound
                        break
                    }
                } else {
                    depth += 1
                }
            }
            working = nsWorking.replacingCharacters(
                in: NSRange(location: match.range.location, length: closeEnd - match.range.location),
                with: ""
            )
        }
        return working
    }

    nonisolated private static func decodeHTMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }

    // MARK: - Disk Persistence & Temp Cleanup

    nonisolated private static let diskWriteQueue = DispatchQueue(
        label: "com.personal.musicplayer.lyrics.diskWrite",
        qos: .utility
    )

    nonisolated private static func loadFromDiskSync(key: String) -> ResolvedTrackLyrics? {
        let url = cacheDirectoryURL.appendingPathComponent("\(key).json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ResolvedTrackLyrics.self, from: data)
    }

    nonisolated private static func loadFromDiskSync(
        fileURL: URL,
        relativePath: String,
        key: String,
        legacyKey: String?
    ) -> ResolvedTrackLyrics? {
        if let direct = loadFromDiskSync(key: key) {
            return direct
        }
        guard !relativePath.hasPrefix("__remote__/"),
              let legacyKey,
              legacyKey != key,
              let legacy = loadFromDiskSync(key: legacyKey) else {
            return nil
        }
        let sig = audioFileSignature(for: fileURL)
        let migrated = ResolvedTrackLyrics(
            cacheKey: key,
            trackTitle: legacy.trackTitle,
            artistName: legacy.artistName,
            isTimeSynced: legacy.isTimeSynced,
            sourceLabel: legacy.sourceLabel,
            attributionText: legacy.attributionText,
            syncedOffsetSeconds: legacy.syncedOffsetSeconds,
            tempoScale: legacy.tempoScale,
            expectedDurationSeconds: legacy.expectedDurationSeconds,
            alignmentVersion: legacy.alignmentVersion,
            lyricsModelVersion: legacy.lyricsModelVersion,
            alignerVersion: legacy.alignerVersion,
            matchScore: legacy.matchScore,
            usedWhisperText: legacy.usedWhisperText,
            heardByModel: legacy.heardByModel,
            audioFileSize: legacy.audioFileSize ?? sig?.size,
            audioFileModTime: legacy.audioFileModTime ?? sig?.modTime,
            lines: legacy.lines
        )
        diskWriteQueue.async {
            writeLyricsToDiskSync(migrated)
        }
        return migrated
    }

    /// Loads cached lyrics for `item` at its stable key, falling back once to the legacy metadata-based
    /// key for local files and auto-migrating to the stable `local_<hash>` key so existing songs stay instant.
    private func loadFromDisk(for item: MediaItem, key: String) -> ResolvedTrackLyrics? {
        let legacyKey = item.relativePath.hasPrefix("__remote__/") ? nil : legacyMetadataCacheKey(for: item)
        return Self.loadFromDiskSync(
            fileURL: item.fileURL,
            relativePath: item.relativePath,
            key: key,
            legacyKey: legacyKey
        )
    }

    /// Off-main-thread disk cache read + `needsModelUpgradeRecheck` so switching songs never blocks `@MainActor`
    /// on `Data(contentsOf:)`, `JSONDecoder`, or `FileManager.attributesOfItem`.
    private func loadFromDiskAndCheckRecheckOffMain(
        for item: MediaItem,
        key: String
    ) async -> (lyrics: ResolvedTrackLyrics, needsRecheck: Bool)? {
        let fileURL = item.fileURL
        let relativePath = item.relativePath
        let legacyKey = relativePath.hasPrefix("__remote__/") ? nil : legacyMetadataCacheKey(for: item)
        return await Task.detached(priority: .userInitiated) {
            guard let disk = Self.loadFromDiskSync(
                fileURL: fileURL,
                relativePath: relativePath,
                key: key,
                legacyKey: legacyKey
            ) else {
                return nil
            }
            let needsRecheck = Self.needsModelUpgradeRecheck(
                disk,
                relativePath: relativePath,
                fileURL: fileURL
            )
            return (disk, needsRecheck)
        }.value
    }

    private nonisolated static func writeLyricsToDiskSync(_ lyrics: ResolvedTrackLyrics) {
        let url = cacheDirectoryURL.appendingPathComponent("\(lyrics.cacheKey).json")
        guard let data = try? JSONEncoder().encode(lyrics) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func saveToDisk(_ lyrics: ResolvedTrackLyrics) {
        Self.diskWriteQueue.async {
            Self.writeLyricsToDiskSync(lyrics)
        }
    }

    /// Flushes finalized lyrics atomically and synchronously on `diskWriteQueue` under a short
    /// `UIApplication` background-task assertion so force-closing right after alignment never drops the v18 file.
    private func saveFinalizedToDisk(_ lyrics: ResolvedTrackLyrics) {
        let taskBox = OSAllocatedUnfairLock<UIBackgroundTaskIdentifier>(initialState: .invalid)
        let endTask: @Sendable () -> Void = {
            let id = taskBox.withLock { current -> UIBackgroundTaskIdentifier in
                let prev = current
                current = .invalid
                return prev
            }
            guard id != .invalid else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    UIApplication.shared.endBackgroundTask(id)
                }
            } else {
                DispatchQueue.main.async {
                    UIApplication.shared.endBackgroundTask(id)
                }
            }
        }
        let startedID = UIApplication.shared.beginBackgroundTask(withName: "MuseJRM.FlushFinalizedLyrics") {
            endTask()
        }
        taskBox.withLock { $0 = startedID }
        Self.diskWriteQueue.sync {
            Self.writeLyricsToDiskSync(lyrics)
        }
        endTask()
    }

    /// Awaits the serialized atomic disk write so background processing tasks never lose completed songs.
    func saveToDiskImmediately(_ lyrics: ResolvedTrackLyrics) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.diskWriteQueue.async {
                Self.writeLyricsToDiskSync(lyrics)
                continuation.resume()
            }
        }
    }

    /// Deletes orphaned temporary audio files (`audio_remux_*`, `audio_dec_*`, `listen_*`) left in the temp directory.
    nonisolated static func sweepOrphanedTempAudioFiles() {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
        guard let entries = try? fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) else { return }
        let prefixes = ["audio_remux_", "audio_dec_", "listen_"]
        for url in entries {
            let name = url.lastPathComponent
            if prefixes.contains(where: { name.hasPrefix($0) }) {
                try? fm.removeItem(at: url)
            }
        }
    }
}

// MARK: - Offline Sing-Along Pronunciation (Pinyin / Romaji / Romanization)

enum LyricsPronunciationHelper {
    enum ScriptKind: String, Sendable, Equatable {
        case chinese
        case japanese
        case korean
        case otherNonLatin

        var toggleLabel: String {
            switch self {
            case .chinese: return "Pinyin"
            case .japanese: return "Romaji"
            case .korean: return "Romanized"
            case .otherNonLatin: return "Pronunciation"
            }
        }
    }

    nonisolated static func detectSongScript(in lines: [SyncedLyricLine]) -> ScriptKind? {
        var hasKana = false
        var hasHangul = false
        var hasCJK = false
        var hasOtherNonLatin = false

        for line in lines where !line.isInstrumentalBreak {
            for scalar in line.text.unicodeScalars {
                let v = scalar.value
                if (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v) || (0x31F0...0x31FF).contains(v) {
                    hasKana = true
                } else if (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v) || (0x3130...0x318F).contains(v) {
                    hasHangul = true
                } else if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v) {
                    hasCJK = true
                } else if isOtherNonLatinScalar(v) {
                    hasOtherNonLatin = true
                }
            }
        }

        if hasKana { return .japanese }
        if hasHangul { return .korean }
        if hasCJK { return .chinese }
        if hasOtherNonLatin { return .otherNonLatin }
        return nil
    }

    nonisolated static func detectLineScript(_ text: String, songScript: ScriptKind?) -> ScriptKind? {
        var hasKana = false
        var hasHangul = false
        var hasCJK = false
        var hasOtherNonLatin = false

        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v) || (0x31F0...0x31FF).contains(v) {
                hasKana = true
            } else if (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v) || (0x3130...0x318F).contains(v) {
                hasHangul = true
            } else if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v) {
                hasCJK = true
            } else if isOtherNonLatinScalar(v) {
                hasOtherNonLatin = true
            }
        }

        if hasKana { return .japanese }
        if hasHangul { return .korean }
        if hasCJK {
            // Kanji-only line inside a Japanese song should use Japanese Romaji, not Mandarin Pinyin.
            return songScript == .japanese ? .japanese : .chinese
        }
        if hasOtherNonLatin { return .otherNonLatin }
        return nil
    }

    nonisolated private static func isOtherNonLatinScalar(_ v: UInt32) -> Bool {
        // Cyrillic, Greek, Hebrew, Arabic, Devanagari, Bengali, Gurmukhi, Gujarati, Tamil, Telugu, Thai, Lao, Georgian, Armenian
        (0x0370...0x03FF).contains(v) ||
        (0x0400...0x052F).contains(v) ||
        (0x0530...0x058F).contains(v) ||
        (0x0590...0x05FF).contains(v) ||
        (0x0600...0x06FF).contains(v) ||
        (0x0900...0x0DFF).contains(v) ||
        (0x0E00...0x0EFF).contains(v) ||
        (0x10A0...0x10FF).contains(v)
    }

    nonisolated static func pronunciation(for text: String, songScript: ScriptKind? = nil) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let lineScript = detectLineScript(trimmed, songScript: songScript) else {
            return nil
        }

        let raw: String?
        switch lineScript {
        case .japanese:
            raw = japaneseToRomaji(trimmed)
        case .chinese:
            raw = trimmed.applyingTransform(.mandarinToLatin, reverse: false)
        case .korean, .otherNonLatin:
            raw = trimmed.applyingTransform(.toLatin, reverse: false)
        }

        guard let raw else { return nil }
        let cleaned = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+([,.;:!?])"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleaned.isEmpty, cleaned.lowercased() != trimmed.lowercased() else {
            return nil
        }
        return cleaned
    }

    nonisolated private static func japaneseToRomaji(_ text: String) -> String {
        let cfText = text as CFString
        let range = CFRangeMake(0, CFStringGetLength(cfText))
        let locale = Locale(identifier: "ja_JP") as CFLocale
        guard let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            cfText,
            range,
            kCFStringTokenizerUnitWord,
            locale
        ) else {
            return text.applyingTransform(.toLatin, reverse: false) ?? text
        }

        var tokens: [String] = []
        var tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        while !tokenType.isEmpty {
            if let latin = CFStringTokenizerCopyCurrentTokenAttribute(
                tokenizer,
                kCFStringTokenizerAttributeLatinTranscription
            ) as? String, !latin.isEmpty {
                tokens.append(latin)
            } else {
                let tokenRange = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                if tokenRange.location != kCFNotFound, tokenRange.length > 0,
                   let sub = CFStringCreateWithSubstring(kCFAllocatorDefault, cfText, tokenRange) as String? {
                    let piece = sub.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !piece.isEmpty {
                        tokens.append(piece.applyingTransform(.toLatin, reverse: false) ?? piece)
                    }
                }
            }
            tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        }

        if tokens.isEmpty {
            return text.applyingTransform(.toLatin, reverse: false) ?? text
        }
        return tokens.joined(separator: " ")
    }

    nonisolated static func buildPronunciationMap(
        for lyrics: ResolvedTrackLyrics
    ) -> (script: ScriptKind?, byLineID: [UUID: String]) {
        let script = detectSongScript(in: lyrics.lines)
        guard let script else { return (nil, [:]) }
        var map: [UUID: String] = [:]
        map.reserveCapacity(lyrics.lines.count)
        for line in lyrics.lines where !line.isInstrumentalBreak {
            if let phonetic = pronunciation(for: line.text, songScript: script) {
                map[line.id] = phonetic
            }
        }
        return (map.isEmpty ? nil : script, map)
    }
}
