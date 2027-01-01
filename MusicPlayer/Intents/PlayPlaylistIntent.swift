import AppIntents
import Foundation
import UIKit

struct PlaylistNameOptionsProvider: DynamicOptionsProvider {
    func results() async throws -> [String] {
        await MainActor.run {
            MediaManager.shared.playlists.map(\.name)
        }
    }
}

struct SongTitleOptionsProvider: DynamicOptionsProvider {
    func results() async throws -> [String] {
        await MainActor.run {
            var seen = Set<String>()
            return MediaManager.shared.items
                .map(\.displayTitle)
                .filter { seen.insert($0.lowercased()).inserted }
        }
    }
}

enum SkipTrackDirection: String, AppEnum {
    case next
    case previous

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Track Direction"
    static var caseDisplayRepresentations: [SkipTrackDirection: DisplayRepresentation] = [
        .next: "Next Track",
        .previous: "Previous Track"
    ]
}

enum EqualizerPresetAppOption: String, AppEnum {
    case flat
    case bassBoost
    case vocal
    case treble
    case electronic
    case rock
    case acoustic

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Equalizer Preset"
    static var caseDisplayRepresentations: [EqualizerPresetAppOption: DisplayRepresentation] = [
        .flat: "Flat",
        .bassBoost: "Bass Boost",
        .vocal: "Vocal",
        .treble: "Treble",
        .electronic: "Electronic",
        .rock: "Rock",
        .acoustic: "Acoustic"
    ]

    var preset: EqualizerPreset {
        switch self {
        case .flat: return .flat
        case .bassBoost: return .bassBoost
        case .vocal: return .vocal
        case .treble: return .treble
        case .electronic: return .electronic
        case .rock: return .rock
        case .acoustic: return .acoustic
        }
    }
}

// MARK: - Playlists for Siri

/// A MuseJRM playlist, so Siri can understand "Play <playlist name> in MuseJRM" in one sentence.
struct PlaylistEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Playlist"
    static var defaultQuery = PlaylistEntityQuery()

    let id: UUID
    let name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }
}

struct PlaylistEntityQuery: EntityStringQuery {
    func entities(for identifiers: [UUID]) async throws -> [PlaylistEntity] {
        await MainActor.run {
            MediaManager.shared.playlistsForSiri()
                .filter { identifiers.contains($0.id) }
                .map { PlaylistEntity(id: $0.id, name: $0.name) }
        }
    }

    func entities(matching string: String) async throws -> [PlaylistEntity] {
        let all = await MainActor.run {
            MediaManager.shared.playlistsForSiri().map { PlaylistEntity(id: $0.id, name: $0.name) }
        }
        return Self.bestMatches(for: string, in: all)
    }

    func suggestedEntities() async throws -> [PlaylistEntity] {
        await MainActor.run {
            MediaManager.shared.playlistsForSiri().map { PlaylistEntity(id: $0.id, name: $0.name) }
        }
    }

    /// Siri hears names loosely ("gym mix" for "Gym Mix 💪", "chill" for "Chill Vibes"), so compare letters and
    /// numbers only: exact first, then starts-with, then contains.
    static func bestMatches(for spoken: String, in playlists: [PlaylistEntity]) -> [PlaylistEntity] {
        let query = normalized(spoken)
        guard !query.isEmpty else { return [] }
        let exact = playlists.filter { normalized($0.name) == query }
        if !exact.isEmpty { return exact }
        let prefix = playlists.filter { normalized($0.name).hasPrefix(query) }
        if !prefix.isEmpty { return prefix }
        return playlists.filter {
            let name = normalized($0.name)
            return !name.isEmpty && (name.contains(query) || query.contains(name))
        }
    }

    static func normalized(_ text: String) -> String {
        let withoutApostrophes = text
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
        let folded = withoutApostrophes.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let kept = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    /// Normalizes a song title while stripping featured-artist annotations (`feat.`, `ft.`, `featuring`)
    /// so `"Flashing Lights (feat. Dwele)"` matches `"Flashing Lights"`.
    static func normalizedTitle(_ text: String) -> String {
        var stripped = text.replacingOccurrences(
            of: #"[\(\[]\s*(?:feat\.?|ft\.?|featuring)\b[^\)\]]*[\)\]]"#,
            with: " ",
            options: [.regularExpression, .caseInsensitive]
        )
        stripped = stripped.replacingOccurrences(
            of: #"\s+(?:feat\.?|ft\.?|featuring)\s+.*$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        let result = normalized(stripped)
        return result.isEmpty ? normalized(text) : result
    }
}

struct PlayPlaylistIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play Playlist"
    static var description = IntentDescription("Plays one of your MuseJRM playlists.")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Playlist")
    var playlist: PlaylistEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$playlist)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriPlaybackStarter.shared.run {
            MediaManager.shared.playPlaylistFromSiri(id: playlist.id, shuffle: nil)
        }
        return .result(dialog: Self.dialog(for: outcome, spokenName: playlist.name, shuffled: false))
    }

    static func dialog(for outcome: MediaManager.PlaylistIntentOutcome, spokenName: String, shuffled: Bool) -> IntentDialog {
        let text: String
        switch outcome {
        case .playing(let name, let count):
            text = "\(shuffled ? "Shuffling" : "Playing") \(name), \(count) \(count == 1 ? "song" : "songs")."
        case .empty(let name):
            text = "\(name) is empty. Add songs in MuseJRM first."
        case .notFound:
            text = "I couldn't find a playlist called \(spokenName)."
        }
        return IntentDialog(stringLiteral: text)
    }
}

struct ShufflePlaylistIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Shuffle Playlist"
    static var description = IntentDescription("Shuffles one of your MuseJRM playlists.")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Playlist")
    var playlist: PlaylistEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Shuffle \(\.$playlist)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriPlaybackStarter.shared.run {
            MediaManager.shared.playPlaylistFromSiri(id: playlist.id, shuffle: true)
        }
        return .result(dialog: PlayPlaylistIntent.dialog(for: outcome, spokenName: playlist.name, shuffled: true))
    }
}

// MARK: - Songs for Siri

/// An offline MuseJRM song, so Siri can understand "Play <song> from JRM" in one sentence.
struct SongEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Song"
    static var defaultQuery = SongEntityQuery()

    let id: String // relativePath
    let title: String
    let artist: String

    var displayRepresentation: DisplayRepresentation {
        if artist.isEmpty {
            return DisplayRepresentation(title: "\(title)")
        }
        return DisplayRepresentation(title: "\(title)", subtitle: "\(artist)")
    }
}

struct SongEntityQuery: EntityStringQuery {
    static let onlineSearchPrefix = "__search__/"

    func entities(for identifiers: [String]) async throws -> [SongEntity] {
        let idSet = Set(identifiers)
        var matched = await MainActor.run {
            MediaManager.shared.items
                .filter { idSet.contains($0.relativePath) }
                .map {
                    SongEntity(
                        id: $0.relativePath,
                        title: $0.displayTitle,
                        artist: $0.artist ?? ""
                    )
                }
        }
        // Preserve virtual online search entities if Siri re-fetches by identifier.
        for id in identifiers where id.hasPrefix(Self.onlineSearchPrefix) {
            if !matched.contains(where: { $0.id == id }) {
                let rawQuery = String(id.dropFirst(Self.onlineSearchPrefix.count))
                if let fallback = Self.onlineFallbackEntity(for: rawQuery) {
                    matched.append(fallback)
                }
            }
        }
        return matched
    }

    func entities(matching string: String) async throws -> [SongEntity] {
        let all = await MainActor.run {
            MediaManager.shared.items.map {
                SongEntity(
                    id: $0.relativePath,
                    title: $0.displayTitle,
                    artist: $0.artist ?? ""
                )
            }
        }
        let offlineMatches = Self.bestMatches(for: string, in: all)
        if !offlineMatches.isEmpty {
            return offlineMatches
        }
        // Not in offline library yet: return an online search entity so PlaySongIntent
        // can immediately stream it from YouTube (with SoundCloud fallback) and cache it.
        if let online = Self.onlineFallbackEntity(for: string) {
            return [online]
        }
        return []
    }

    func suggestedEntities() async throws -> [SongEntity] {
        await MainActor.run {
            MediaManager.shared.items.prefix(50).map {
                SongEntity(
                    id: $0.relativePath,
                    title: $0.displayTitle,
                    artist: $0.artist ?? ""
                )
            }
        }
    }

    /// Splits spoken queries like "Flashing Lights by Kanye West" into (title, artist),
    /// strips common voice filler ("put on ", "stream ", "listen to ", "find ", trailing "in MuseJRM" / "please"),
    /// and refuses to split song title prepositions ("Stand by Me", "Step by Step", "Down by the River").
    static func parseSpokenQuery(_ spoken: String) -> (title: String, artist: String) {
        var cleaned = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return ("", "") }

        // Strip trailing app/politeness suffixes (e.g. "in MuseJRM", "please").
        let trailingFillers = [" in musejrm", " in muse jrm", " on musejrm", " please"]
        var strippedTrailing = true
        while strippedTrailing {
            strippedTrailing = false
            let lower = cleaned.lowercased()
            for suffix in trailingFillers {
                if lower.hasSuffix(suffix) {
                    let candidate = String(cleaned.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !candidate.isEmpty {
                        cleaned = candidate
                        strippedTrailing = true
                        break
                    }
                }
            }
        }

        // Strip leading voice filler. Only strip "play " when followed by " by " so titles like "Play Date" aren't mangled.
        let leadingFillers = ["put on ", "stream ", "listen to ", "find "]
        let lowerLeading = cleaned.lowercased()
        for prefix in leadingFillers {
            if lowerLeading.hasPrefix(prefix) {
                let candidate = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    cleaned = candidate
                    break
                }
            }
        }
        if cleaned.lowercased().hasPrefix("play ") {
            let candidate = String(cleaned.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty && candidate.range(of: " by ", options: .caseInsensitive) != nil {
                cleaned = candidate
            }
        }

        if let range = cleaned.range(of: " by ", options: [.caseInsensitive, .backwards]) {
            let left = String(cleaned[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(cleaned[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty && !right.isEmpty {
                let lowRight = right.lowercased()
                let lowLeft = left.lowercased()
                let prepositionPronouns: Set<String> = [
                    "me", "you", "us", "him", "her", "them", "it", "myself", "yourself", "ourselves",
                    "night", "day", "fire", "water", "heart", "hand", "chance", "design", "mistake", "default"
                ]
                let startsWithArticle = lowRight.hasPrefix("the ") || lowRight.hasPrefix("a ")
                    || lowRight.hasPrefix("an ") || lowRight.hasPrefix("my ") || lowRight.hasPrefix("your ")
                let isSymmetricIdiom = (lowLeft == lowRight) && ArtistDatabase.lookup(right) == nil
                let isPrepositionTitle = (prepositionPronouns.contains(lowRight) || startsWithArticle || isSymmetricIdiom)
                    && ArtistDatabase.lookup(right) == nil
                if !isPrepositionTitle {
                    return (left, right)
                }
            }
        }

        if let range = cleaned.range(of: " from ", options: [.caseInsensitive, .backwards]) {
            let left = String(cleaned[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(cleaned[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty && !right.isEmpty && ArtistDatabase.lookup(right) != nil {
                return (left, right)
            }
        }

        return (cleaned, "")
    }

    static func onlineFallbackEntity(for spoken: String) -> SongEntity? {
        let trimmed = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parsed = parseSpokenQuery(trimmed)
        return SongEntity(
            id: "\(onlineSearchPrefix)\(trimmed)",
            title: parsed.title,
            artist: parsed.artist
        )
    }

    /// Word-boundary and length-ratio guard so short offline titles ("Run", "Star", "One")
    /// never hijack longer queries ("Runaway Train", "Starboy", "One Dance").
    private static func looseTitleMatches(candidate: String, query: String) -> Bool {
        guard !candidate.isEmpty, !query.isEmpty else { return false }
        if candidate == query { return true }
        let paddedCandidate = " \(candidate) "
        let paddedQuery = " \(query) "
        // Forward: candidate contains query (e.g. "warmth c418" contains "c418", "showtime" contains "show").
        if query.count >= 3 && paddedCandidate.contains(paddedQuery) {
            return true
        }
        if query.count >= 4 && candidate.contains(query) && Double(query.count) / Double(candidate.count) >= 0.5 {
            return true
        }
        // Reverse: query contains candidate — require word boundary, >= 4 chars, and high length ratio.
        if candidate.count >= 4
            && paddedQuery.contains(paddedCandidate)
            && Double(candidate.count) / Double(query.count) >= 0.6 {
            return true
        }
        return false
    }

    static func bestMatches(for spoken: String, in songs: [SongEntity]) -> [SongEntity] {
        let parsed = parseSpokenQuery(spoken)
        let titleQuery = PlaylistEntityQuery.normalizedTitle(parsed.title)
        let artistQuery = PlaylistEntityQuery.normalized(parsed.artist)
        guard !titleQuery.isEmpty else { return [] }

        if !artistQuery.isEmpty {
            // When user says "<song> by <artist>", match BOTH title and artist to avoid wrong covers/homonyms.
            let bothExact = songs.filter {
                let t = PlaylistEntityQuery.normalizedTitle($0.title)
                let a = PlaylistEntityQuery.normalized($0.artist)
                let artistOK = !a.isEmpty && (
                    ArtistDatabase.areArtistsCompatible($0.artist, parsed.artist)
                        || a == artistQuery
                        || (artistQuery.count >= 3 && a.contains(artistQuery))
                        || (a.count >= 3 && artistQuery.contains(a))
                )
                return t == titleQuery && artistOK
            }
            if !bothExact.isEmpty { return bothExact }

            let bothLoose = songs.filter {
                let t = PlaylistEntityQuery.normalizedTitle($0.title)
                let a = PlaylistEntityQuery.normalized($0.artist)
                let titleOK = looseTitleMatches(candidate: t, query: titleQuery)
                let artistOK = !a.isEmpty && (
                    ArtistDatabase.areArtistsCompatible($0.artist, parsed.artist)
                        || a == artistQuery
                        || (artistQuery.count >= 3 && a.contains(artistQuery))
                        || (a.count >= 3 && artistQuery.contains(a))
                )
                return titleOK && artistOK
            }
            return bothLoose
        }

        let exact = songs.filter { PlaylistEntityQuery.normalizedTitle($0.title) == titleQuery }
        if !exact.isEmpty { return exact }
        let prefix = songs.filter {
            let t = PlaylistEntityQuery.normalizedTitle($0.title)
            guard !t.isEmpty, t.hasPrefix(titleQuery) else { return false }
            return t.hasPrefix(titleQuery + " ")
                || (titleQuery.count >= 4 && Double(titleQuery.count) / Double(t.count) >= 0.45)
        }
        if !prefix.isEmpty { return prefix }
        let titleContains = songs.filter {
            let t = PlaylistEntityQuery.normalizedTitle($0.title)
            return looseTitleMatches(candidate: t, query: titleQuery)
        }
        if !titleContains.isEmpty { return titleContains }
        return songs.filter {
            let combined = PlaylistEntityQuery.normalized("\(PlaylistEntityQuery.normalizedTitle($0.title)) \($0.artist)")
            return looseTitleMatches(candidate: combined, query: titleQuery)
        }
    }
}

struct StartCachedSongIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Start Saved Song"
    static var description = IntentDescription("Plays a saved offline song in MuseJRM in one phrase.")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Song")
    var song: SongEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Start \(\.$song)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let dialog = await SiriPlaybackStarter.shared.run { await Self.start(song) }
        return .result(dialog: IntentDialog(stringLiteral: dialog))
    }

    private static func start(_ song: SongEntity) async -> String {
        if song.id.hasPrefix(SongEntityQuery.onlineSearchPrefix) {
            let rawQuery = String(song.id.dropFirst(SongEntityQuery.onlineSearchPrefix.count))
            return await PlaySongIntent.execute(query: rawQuery, siriTimeBudgetSeconds: PlaySongIntent.siriAnswerSeconds)
        }
        let playedTitle: String? = await MainActor.run {
            MediaManager.shared.loadLocalFiles()
            if let exact = MediaManager.shared.items.first(where: { $0.relativePath == song.id }) {
                return MediaManager.shared.play(exact) ? exact.displayTitle : nil
            }
            if MediaManager.shared.playSong(named: song.title) {
                return MediaManager.shared.currentItem?.displayTitle ?? song.title
            }
            return nil
        }
        if let playedTitle { return "Playing \(playedTitle)." }
        let fallbackQuery = song.artist.isEmpty ? song.title : "\(song.title) by \(song.artist)"
        return await PlaySongIntent.execute(query: fallbackQuery, siriTimeBudgetSeconds: PlaySongIntent.siriAnswerSeconds)
    }
}

struct PlaySongIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Find & Stream Song"
    static var description = IntentDescription("Plays a matching offline song, or streams and caches it from YouTube if not downloaded yet.")
    static var openAppWhenRun: Bool = false

    @Parameter(
        title: "Song",
        requestValueDialog: IntentDialog("What song would you like to hear?")
    )
    var query: String

    static var parameterSummary: some ParameterSummary {
        Summary("Start \(\.$query)")
    }

    /// Siri gives up on an app that takes much longer than this to answer.
    static let siriAnswerSeconds = 8.0

    init() {}

    init(query: String) {
        self.query = query
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let dialog = await SiriPlaybackStarter.shared.run {
            await Self.execute(query: query, siriTimeBudgetSeconds: Self.siriAnswerSeconds)
        }
        return .result(dialog: IntentDialog(stringLiteral: dialog))
    }

    typealias YouTubeSearchHit = (videoID: String, title: String, artist: String, durationSeconds: Double?)

    /// Detects lyric-snippet or soundtrack queries like "Step Up to the Plate from Persona 4" where
    /// appending "official audio" hurts YouTube search results.
    static func isLyricOrSoundtrackQuery(_ rawQuery: String, parsedArtist: String) -> Bool {
        let lower = rawQuery.lowercased()
        if lower.contains(" ost") || lower.contains(" soundtrack") || lower.contains(" theme") {
            return true
        }
        if let fromRange = rawQuery.range(of: " from ", options: [.caseInsensitive, .backwards]) {
            let rhs = String(rawQuery[fromRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if parsedArtist.isEmpty && (rhs.isEmpty || ArtistDatabase.lookup(rhs) == nil) {
                return true
            }
        }
        let wordCount = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).count
        return parsedArtist.isEmpty && wordCount >= 5
    }

    static func buildSearchQueries(rawQuery: String, parsedTitle: String, parsedArtist: String) -> [String] {
        let baseQuery = parsedArtist.isEmpty ? parsedTitle : "\(parsedTitle) \(parsedArtist)"
        if isLyricOrSoundtrackQuery(rawQuery, parsedArtist: parsedArtist) {
            let cleaned = rawQuery
                .replacingOccurrences(of: " from ", with: " ", options: .caseInsensitive)
                .split(separator: " ")
                .joined(separator: " ")
            return [cleaned, "\(cleaned) song"]
        }
        return ["\(baseQuery) official audio", baseQuery]
    }

    static func execute(
        query: String,
        siriTimeBudgetSeconds: Double? = nil,
        retryPauses: [Double] = [2, 4, 6],
        searchTracks: @escaping (String, Int) async -> [YouTubeSearchHit] = { q, limit in
            await PlaylistURLImporter.searchYouTubeTracks(query: q, limit: limit)
        },
        playDiscoverItem: @escaping (DiscoverQueueItem) async -> Bool = { item in
            await DiscoverQueueService.shared.playItem(
                item,
                userTapped: true,
                autoAdvanceOnFailure: false,
                reseedDiscoverQueue: true,
                allowDuringInterruption: true
            )
        },
        playFromAnywhere: @escaping (String, String) async -> String? = { title, artist in
            await PlaySongIntent.playFromAnywhere(title: title, artist: artist)
        }
    ) async -> String {
        // NOTE: Do NOT eagerly call AVAudioSession.setActive(true) before search/playback starts.
        // Calling setActive(true) while Siri + Apple Maps navigation are active causes iOS to abort the Siri session.
        YouTubeStreamResolver.warmYouTubeAPIIfNeeded()
        let startedAt = Date()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Tell me which song you want to hear."
        }
        let parsed = SongEntityQuery.parseSpokenQuery(trimmed)

        // 1. Offline library first (instant 0ms playback, supports "<song> by <artist>").
        let playedOffline: String? = await MainActor.run {
            MediaManager.shared.loadLocalFiles()
            let allEntities = MediaManager.shared.items.map {
                SongEntity(id: $0.relativePath, title: $0.displayTitle, artist: $0.artist ?? "")
            }
            if let best = SongEntityQuery.bestMatches(for: trimmed, in: allEntities).first,
               let item = MediaManager.shared.items.first(where: { $0.relativePath == best.id }) {
                return MediaManager.shared.play(item) ? item.displayTitle : nil
            }
            if parsed.artist.isEmpty, MediaManager.shared.playSong(named: parsed.title) {
                return MediaManager.shared.currentItem?.displayTitle ?? parsed.title
            }
            return nil
        }
        if let playedOffline {
            return "Playing \(playedOffline)."
        }

        // 2. Not saved: find it online and stream it.
        let label = parsed.artist.isEmpty ? parsed.title : "\(parsed.title) by \(parsed.artist)"
        guard let siriTimeBudgetSeconds else {
            return await playOnline(
                trimmed, parsed: parsed, searchTracks: searchTracks,
                playDiscoverItem: playDiscoverItem, playFromAnywhere: playFromAnywhere
            )
                .dialog(label: label)
        }

        // Siri waits only so long for an answer, so finding the song goes on after it if it has to.
        // "Playing" is said only once the song is heard.
        let deadline = startedAt.addingTimeInterval(siriTimeBudgetSeconds)
        let answer = OnlineAnswer()
        let initialGen = await MainActor.run { MediaManager.shared.playbackIntentGeneration }
        await SiriPlaybackStarter.shared.search {
            var result = OnlineResult.failed
            // A dropped signal on the road often comes back within seconds.
            for pause in [0.0] + retryPauses {
                guard Date().timeIntervalSince(startedAt) < 30 else { break }
                if pause > 0 { try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
                guard !Task.isCancelled else { return }
                let currentGen = await MainActor.run { MediaManager.shared.playbackIntentGeneration }
                if currentGen != initialGen {
                    result = .pickedSomethingElse
                    break
                }
                result = await playOnline(
                    trimmed, parsed: parsed, searchTracks: searchTracks,
                    playDiscoverItem: playDiscoverItem, playFromAnywhere: playFromAnywhere
                )
                if !result.isWorthRetrying { break }
            }
            guard !Task.isCancelled else { return }
            let finalGen = await MainActor.run { MediaManager.shared.playbackIntentGeneration }
            if finalGen != initialGen && result.isWorthRetrying {
                answer.result = .pickedSomethingElse
                return
            }
            DebugLogBuffer.shared.append("MJRM Siri song \(result) after \(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s")
            if result.isWorthRetrying {
                await SiriPlaybackStarter.shared.playSavedInstead(of: label, artist: parsed.artist, expectedGeneration: initialGen)
            } else {
                answer.result = result
            }
        }
        while Date() < deadline {
            if let result = await answer.result {
                guard case .playing(let found) = result else { return "OK." }
                return await SiriPlaybackStarter.waitUntilHeard(until: deadline)
                    ? result.dialog(label: label)
                    : "\(found) is loading. It'll start in a moment."
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return "Finding \(label). Music will start in a moment."
    }

    @MainActor
    private final class OnlineAnswer {
        var result: OnlineResult?
        nonisolated init() {}
    }

    private enum OnlineResult {
        case playing(String), notFound, failed, pickedSomethingElse

        var isWorthRetrying: Bool {
            switch self {
            case .playing, .pickedSomethingElse: return false
            case .notFound, .failed: return true
            }
        }

        func dialog(label: String) -> String {
            switch self {
            case .playing(let found): return "Playing \(found)."
            case .notFound: return "Couldn't find \"\(label)\" right now."
            case .failed, .pickedSomethingElse: return "Couldn't play \"\(label)\" right now. Check your connection and try again."
            }
        }
    }

    private static func playOnline(
        _ trimmed: String,
        parsed: (title: String, artist: String),
        searchTracks: (String, Int) async -> [YouTubeSearchHit],
        playDiscoverItem: (DiscoverQueueItem) async -> Bool,
        playFromAnywhere: (String, String) async -> String?
    ) async -> OnlineResult {
        let initialGen = await MainActor.run { MediaManager.shared.playbackIntentGeneration }
        // Smart query selection (lyric/OST queries skip "official audio" so YouTube finds them #1).
        let isLyricOST = Self.isLyricOrSoundtrackQuery(trimmed, parsedArtist: parsed.artist)
        let searchQueries = Self.buildSearchQueries(rawQuery: trimmed, parsedTitle: parsed.title, parsedArtist: parsed.artist)
        var hits: [YouTubeSearchHit] = []
        for q in searchQueries {
            guard !Task.isCancelled else { return .failed }
            let genBefore = await MainActor.run { MediaManager.shared.playbackIntentGeneration }
            if genBefore != initialGen { return .pickedSomethingElse }
            hits = await searchTracks(q, 8)
            guard !Task.isCancelled else { return .failed }
            let genAfter = await MainActor.run { MediaManager.shared.playbackIntentGeneration }
            if genAfter != initialGen { return .pickedSomethingElse }
            if !hits.isEmpty { break }
        }
        let rankedHits = Self.rankSearchHits(hits, parsedTitle: parsed.title, parsedArtist: parsed.artist)
        let normParsedTitle = PlaylistEntityQuery.normalizedTitle(parsed.title)

        let candidateItems: [(item: DiscoverQueueItem, spokenLabel: String)] = rankedHits.prefix(5).map { hit in
            let artworkURL = URL(string: "https://i.ytimg.com/vi/\(hit.videoID)/hqdefault.jpg")
            let cleanHitTitle = hit.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let normHitTitle = PlaylistEntityQuery.normalizedTitle(cleanHitTitle)
            let hitMatchesRequestedTitle = !normHitTitle.isEmpty && !normParsedTitle.isEmpty
                && (normHitTitle == normParsedTitle || normHitTitle.contains(normParsedTitle) || normParsedTitle.contains(normHitTitle))
            // Keep the matched YouTube title when it matches or when the user searched by a lyric/OST phrase.
            let displayTitle = (!cleanHitTitle.isEmpty && (isLyricOST || normParsedTitle.isEmpty || hitMatchesRequestedTitle))
                ? cleanHitTitle
                : parsed.title
            let cleanHitArtist = hit.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayArtist = !cleanHitArtist.isEmpty ? cleanHitArtist : parsed.artist
            let item = DiscoverQueueItem(
                id: "siri_\(hit.videoID)",
                videoID: hit.videoID,
                title: displayTitle,
                artist: displayArtist,
                album: nil,
                artworkURL: artworkURL,
                durationSeconds: hit.durationSeconds,
                durationText: nil,
                kind: .song,
                localRelativePath: nil,
                relationReason: "Siri request"
            )
            let spokenLabel = displayArtist.isEmpty ? displayTitle : "\(displayTitle) by \(displayArtist)"
            return (item, spokenLabel)
        }

        for candidate in candidateItems {
            guard !Task.isCancelled else { return .failed }
            let alreadyTakenOver = await MainActor.run { MediaManager.shared.playbackIntentGeneration != initialGen }
            if alreadyTakenOver { return .pickedSomethingElse }
            if await playDiscoverItem(candidate.item) {
                guard !Task.isCancelled else { return .failed }
                return .playing(candidate.spokenLabel)
            }
            // The user picked something else (in-app, Lock Screen, CarPlay, or AirPods) while this was loading.
            guard !Task.isCancelled else { return .failed }
            let isTakenOver = await MainActor.run {
                MediaManager.shared.playbackIntentGeneration != initialGen
            }
            if isTakenOver { return .pickedSomethingElse }
        }
        guard !Task.isCancelled else { return .failed }
        let takenOverBeforeFallback = await MainActor.run { MediaManager.shared.playbackIntentGeneration != initialGen }
        if takenOverBeforeFallback { return .pickedSomethingElse }
        if let found = await playFromAnywhere(parsed.title, parsed.artist) {
            guard !Task.isCancelled else { return .failed }
            return .playing(found)
        }
        guard !Task.isCancelled else { return .failed }
        let takenOverAfterFallback = await MainActor.run { MediaManager.shared.playbackIntentGeneration != initialGen }
        if takenOverAfterFallback { return .pickedSomethingElse }
        return candidateItems.isEmpty ? .notFound : .failed
    }

    /// Looks everywhere Lookup does: the official song first, then uploads on YouTube, SoundCloud and Internet Archive.
    @MainActor
    private static func playFromAnywhere(title: String, artist: String) async -> String? {
        let player = TrendingArtistsService.shared
        let initialGen = MediaManager.shared.playbackIntentGeneration
        let label = artist.isEmpty ? title : "\(title) by \(artist)"
        if !artist.isEmpty {
            let started = await player.playArtistTrackAdFree(
                title: title,
                artist: artist,
                allowDuringInterruption: true,
                stagePendingPlaceholder: false
            )
            if started { return !Task.isCancelled ? label : nil }
            guard !Task.isCancelled, MediaManager.shared.playbackIntentGeneration == initialGen else { return nil }
        }
        guard !Task.isCancelled, MediaManager.shared.playbackIntentGeneration == initialGen else { return nil }
        let query = artist.isEmpty ? title : "\(title) \(artist)"
        var official: [LookupSongMatch] = []
        var sections: [LookupOtherSection] = []
        await LookupOtherResultsService.search(
            query: query,
            officialSongs: [],
            onOfficialSongs: { official += $0 },
            onUpdate: { sections = $0 }
        )
        guard !Task.isCancelled, MediaManager.shared.playbackIntentGeneration == initialGen else { return nil }
        if let song = official.first {
            let started = await player.playArtistTrackAdFree(
                title: song.title,
                artist: song.artistName,
                allowDuringInterruption: true,
                stagePendingPlaceholder: false
            )
            if started { return !Task.isCancelled ? "\(song.title) by \(song.artistName)" : nil }
            guard !Task.isCancelled, MediaManager.shared.playbackIntentGeneration == initialGen else { return nil }
        }
        for upload in sections.flatMap(\.uploads).prefix(4) {
            guard !Task.isCancelled, MediaManager.shared.playbackIntentGeneration == initialGen else { return nil }
            let (title, artist) = upload.trackLabels
            let started = await player.playArtistTrackAdFree(
                title: title,
                artist: artist,
                exactUpload: upload,
                allowDuringInterruption: true,
                stagePendingPlaceholder: false
            )
            if started {
                return !Task.isCancelled ? (artist.isEmpty ? title : "\(title) by \(artist)") : nil
            }
            guard !Task.isCancelled, MediaManager.shared.playbackIntentGeneration == initialGen else { return nil }
        }
        return nil
    }

    private static let unwantedSearchTags = [
        "slowed", "reverb", "sped up", "nightcore", "8d", "1 hour", "10 hours",
        "extended", "loop", "cover", "karaoke", "reaction", "remix", "mashup",
        "tutorial", "piano", "ambient", "live", "acoustic", "instrumental",
        "tribute", "acapella", "lullaby", "chopped", "screwed", "bass boosted",
        "demo", "interview"
    ]

    private static let clipSearchTags = [
        "snippet", "clip", "shorts", "short", "teaser", "preview", "trailer", "tiktok"
    ]

    /// Word-boundary phrase match inside normalized text so "eclipse" never triggers "clip",
    /// "shorty" never triggers "short", and "discover"/"recovery" never trigger "cover".
    private static func containsTagWord(_ normText: String, tag: String) -> Bool {
        " \(normText) ".contains(" \(tag) ")
    }

    /// Computes a relevance score for a single YouTube search hit against the requested `(parsedTitle, parsedArtist)`.
    static func scoreSearchHit(
        _ hit: YouTubeSearchHit,
        parsedTitle: String,
        parsedArtist: String,
        hasFullLengthCandidate: Bool
    ) -> Int {
        let normQueryTitleRaw = PlaylistEntityQuery.normalized(parsedTitle)
        let normQueryTitle = PlaylistEntityQuery.normalizedTitle(parsedTitle)
        let normQueryArtist = PlaylistEntityQuery.normalized(parsedArtist)
        let queryWantsLong = containsTagWord(normQueryTitleRaw, tag: "extended")
            || containsTagWord(normQueryTitleRaw, tag: "hour")
            || containsTagWord(normQueryTitleRaw, tag: "mix")
            || containsTagWord(normQueryTitleRaw, tag: "album")

        let normHitTitleRaw = PlaylistEntityQuery.normalized(hit.title)
        let normHitTitle = PlaylistEntityQuery.normalizedTitle(hit.title)
        let normHitArtist = PlaylistEntityQuery.normalized(hit.artist)
        var score = 0

        let reverseTitleMatches = normHitTitle.count >= 3 && containsTagWord(normQueryTitle, tag: normHitTitle)
        if normHitTitle == normQueryTitle {
            score += 60
        } else if !normHitTitle.isEmpty && (normHitTitle.contains(normQueryTitle) || reverseTitleMatches) {
            score += 25
            // Penalize sequels like "moog city 2" when the user asked for "moog city".
            if normHitTitle.hasPrefix(normQueryTitle + " ") {
                let suffix = String(normHitTitle.dropFirst(normQueryTitle.count + 1))
                if let firstTok = suffix.split(separator: " ").first,
                   firstTok.allSatisfy(\.isNumber) {
                    score -= 40
                }
            }
        }

        if !normQueryArtist.isEmpty {
            if normHitArtist == normQueryArtist {
                score += 35
            } else if !normHitArtist.isEmpty && (
                ArtistDatabase.areArtistsCompatible(hit.artist, parsedArtist)
                    || (normQueryArtist.count >= 3 && normHitArtist.contains(normQueryArtist))
                    || (normHitArtist.count >= 3 && normQueryArtist.contains(normHitArtist))
            ) {
                score += 25
            } else if !normHitArtist.isEmpty {
                score -= 75
            } else {
                score -= 25
            }
        }

        for tag in unwantedSearchTags {
            if containsTagWord(normHitTitleRaw, tag: tag) && !containsTagWord(normQueryTitleRaw, tag: tag) {
                score -= 45
            }
        }
        for tag in clipSearchTags {
            if containsTagWord(normHitTitleRaw, tag: tag) && !containsTagWord(normQueryTitleRaw, tag: tag) {
                score -= 95
            }
        }

        if let dur = hit.durationSeconds {
            if dur > 1800 && !queryWantsLong {
                score -= 45
            } else if dur < 25 {
                score -= 130
            } else if hasFullLengthCandidate {
                if dur < 65 {
                    score -= 130
                } else if dur < 95 {
                    score -= 55
                } else if dur >= 105 && dur <= 1800 {
                    score += 45
                }
            } else {
                if dur < 40 {
                    score -= 95
                } else if dur >= 45 && dur <= 1800 {
                    // Legitimately short song (e.g. ~1 minute track with no longer full version).
                    score += 25
                }
            }
        } else {
            score -= 80
        }

        return score
    }

    /// Ranks YouTube search hits for a spoken Siri request so exact song/artist matches win over
    /// sequels ("Moog City 2"), ambient/slowed edits, covers, or 1-hour loops.
    static func rankSearchHits(
        _ hits: [YouTubeSearchHit],
        parsedTitle: String,
        parsedArtist: String
    ) -> [YouTubeSearchHit] {
        let normQueryTitleRaw = PlaylistEntityQuery.normalized(parsedTitle)
        let normQueryTitle = PlaylistEntityQuery.normalizedTitle(parsedTitle)
        guard !normQueryTitle.isEmpty, hits.count > 1 else { return hits }

        // Only count a hit as a full-length studio candidate if it matches the requested title and isn't a
        // reaction/clip/remix/hour-loop, so genuine 45s-90s tracks (e.g. "Fertilizer", "I Love Kanye") stay protected.
        let hasFullLengthCandidate = hits.contains { hit in
            guard let dur = hit.durationSeconds, dur >= 105, dur <= 1800 else { return false }
            let normTRaw = PlaylistEntityQuery.normalized(hit.title)
            let normT = PlaylistEntityQuery.normalizedTitle(hit.title)
            let titleMatches = normT == normQueryTitle
                || normT.contains(normQueryTitle)
                || (normT.count >= 3 && containsTagWord(normQueryTitle, tag: normT))
            guard titleMatches else { return false }
            if clipSearchTags.contains(where: { containsTagWord(normTRaw, tag: $0) && !containsTagWord(normQueryTitleRaw, tag: $0) }) {
                return false
            }
            if unwantedSearchTags.contains(where: { containsTagWord(normTRaw, tag: $0) && !containsTagWord(normQueryTitleRaw, tag: $0) }) {
                return false
            }
            return true
        }

        let scored = hits.enumerated().map { index, hit -> (score: Int, index: Int, hit: YouTubeSearchHit) in
            let score = scoreSearchHit(
                hit,
                parsedTitle: parsedTitle,
                parsedArtist: parsedArtist,
                hasFullLengthCandidate: hasFullLengthCandidate
            )
            return (score, index, hit)
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.index < rhs.index
            }
            .map(\.hit)
    }
}

struct PlayDiscoverQueueIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play Discover Queue"
    static var description = IntentDescription("Starts playing fresh recommended music from MuseJRM's Discover Queue.")
    static var openAppWhenRun: Bool = false

    @MainActor
    private final class DiscoverOutcome {
        var done = false
        var started = false
        var title: String?
        nonisolated init() {}
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let dialog: String = await SiriPlaybackStarter.shared.run {
            let deadline = Date().addingTimeInterval(PlaySongIntent.siriAnswerSeconds)
            let outcome = DiscoverOutcome()
            let mm = MediaManager.shared
            if mm.items.isEmpty {
                mm.loadLocalFiles()
            }
            var seed = mm.currentItem
            if seed == nil && DiscoverQueueService.shared.seedKey.isEmpty,
               let fallbackSeed = mm.recentItems.first ?? mm.items.first {
                DiscoverQueueService.shared.refreshIfNeeded(for: fallbackSeed, force: true)
                seed = fallbackSeed
            }
            let effectiveSeed = seed
            SiriPlaybackStarter.shared.search {
                let ok = await DiscoverQueueService.shared.playNextAutoDiscover(
                    after: effectiveSeed,
                    forceAdvance: true,
                    allowDuringInterruption: true
                )
                guard !Task.isCancelled else { return }
                outcome.started = ok
                outcome.title = ok ? MediaManager.shared.currentItem?.displayTitle : nil
                outcome.done = true
            }
            while Date() < deadline {
                if outcome.done {
                    if outcome.started {
                        if let title = outcome.title {
                            return "Playing \(title) from Discover Queue."
                        }
                        return "Starting Discover Queue."
                    }
                    return "Couldn't load Discover Queue right now. Check your connection and try again."
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return "Starting Discover Queue. Music will begin in a moment."
        }
        return .result(dialog: IntentDialog(stringLiteral: dialog))
    }
}

struct ShuffleOfflineMusicIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Shuffle Offline Music"
    static var description = IntentDescription("Shuffles and plays your offline music library.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let startedTitle: String? = await SiriPlaybackStarter.shared.run {
            MediaManager.shared.shuffleAllOfflineMusic()
            return MediaManager.shared.currentItem?.displayTitle
        }
        if let startedTitle {
            return .result(dialog: "Shuffling offline music, starting with \(startedTitle).")
        }
        return .result(dialog: "Your offline library has no playable audio tracks yet.")
    }
}

struct ResumeLastPlayedIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Resume Last Played"
    static var description = IntentDescription("Resumes the current track or your most recently played song.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let playingTitle: String? = await SiriPlaybackStarter.shared.run {
            MediaManager.shared.resumeOrPlayMostRecent()
            return MediaManager.shared.currentItem?.displayTitle
        }
        if let playingTitle {
            return .result(dialog: "Playing \(playingTitle).")
        }
        return .result(dialog: "No recently played track found.")
    }
}

struct LikeCurrentSongIntent: AppIntent {
    static var title: LocalizedStringResource = "Favorite Current Song"
    static var description = IntentDescription("Toggles favorite on the currently playing track in MuseJRM.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let message: String = await MainActor.run {
            guard let item = MediaManager.shared.currentItem else {
                return "Nothing is playing right now."
            }
            MediaManager.shared.toggleFavorite(item)
            let liked = MediaManager.shared.isFavorite(item)
            return liked ? "Added \(item.displayTitle) to Favorites." : "Removed \(item.displayTitle) from Favorites."
        }
        return .result(dialog: "\(message)")
    }
}

struct SkipTrackIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Skip Track"
    static var description = IntentDescription("Skips to the next or previous track in MuseJRM.")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Direction", default: .next)
    var direction: SkipTrackDirection

    @MainActor
    private final class SkipOutcome {
        var done = false
        var title: String?
        var errorDialog: String?
        nonisolated init() {}
    }

    private static let pendingRemotePrefix = "__remote__/https://music.youtube.com/pending/"

    @MainActor
    private static func waitForSkipOutcome(
        _ outcome: SkipOutcome,
        deadline: Date,
        inProgressFallback: String,
        emptyFallback: String = "Nothing is currently queued."
    ) async -> String {
        while Date() < deadline {
            if outcome.done {
                if let errorDialog = outcome.errorDialog {
                    return errorDialog
                }
                if let title = outcome.title {
                    return "Now playing \(title)."
                }
                return emptyFallback
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return inProgressFallback
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let dialog: String = await SiriPlaybackStarter.shared.run {
            let mm = MediaManager.shared
            let inProgressDialog = direction == .next
                ? "Skipping to the next song."
                : "Going back to the previous song."

            // 1. Jam playback: check guest permissions & empty queue explicitly, and resolve async FIFO skips via search().
            if mm.isPlayingJam {
                let partyService = PartyQueueService.shared
                guard let partyID = partyService.activePartyID,
                      let party = partyService.activeJamSession else {
                    return "The Jam has ended."
                }
                guard partyService.canControlPlayback(in: partyID) else {
                    return "Only the Jam host can skip tracks right now."
                }
                if direction == .previous {
                    await partyService.seekJam(to: 0, in: partyID)
                    if let title = mm.currentItem?.displayTitle {
                        return "Restarting \(title)."
                    }
                    return "Restarting track."
                }
                guard !party.upNext.isEmpty else {
                    return "The Jam queue is empty."
                }
                let nextQueuedTitle = party.upNext.first?.title
                let deadline = Date().addingTimeInterval(PlaySongIntent.siriAnswerSeconds)
                let outcome = SkipOutcome()
                SiriPlaybackStarter.shared.search {
                    let started = await partyService.startOrAdvanceFIFOPlayback(
                        in: partyID,
                        downloader: WebMediaDownloader.shared
                    )
                    guard !Task.isCancelled else { return }
                    if started {
                        outcome.title = MediaManager.shared.currentItem?.displayTitle
                            ?? partyService.activeJamSession?.nowPlayingEntry?.title
                            ?? nextQueuedTitle
                    } else {
                        outcome.errorDialog = "Couldn't skip to the next Jam song right now."
                    }
                    outcome.done = true
                }
                return await Self.waitForSkipOutcome(
                    outcome,
                    deadline: deadline,
                    inProgressFallback: inProgressDialog,
                    emptyFallback: "The Jam queue is empty."
                )
            }

            // 2. Queued remote track at head of active queue (manualQueuePaths in Discover/external mode, upNextPaths in personal mode).
            let inDiscoverOrExternalMode = DiscoverQueueService.shared.isPlayingFromDiscoverQueue
                || mm.externalQueueNextHandler != nil
            let nextQueuedPath = inDiscoverOrExternalMode
                ? mm.manualQueuePaths.first
                : mm.upNextPaths.first
            if direction == .next,
               nextQueuedPath?.hasPrefix(MediaManager.queuedRemotePathPrefix) == true {
                let deadline = Date().addingTimeInterval(PlaySongIntent.siriAnswerSeconds)
                let outcome = SkipOutcome()
                SiriPlaybackStarter.shared.search {
                    MediaManager.shared.playNext()
                    let resolveDeadline = Date().addingTimeInterval(25)
                    while Date() < resolveDeadline, !Task.isCancelled, !MediaManager.shared.isUserPaused {
                        let isPending = MediaManager.shared.currentItem?.relativePath.hasPrefix(Self.pendingRemotePrefix) == true
                        if !isPending { break }
                        try? await Task.sleep(nanoseconds: 150_000_000)
                    }
                    guard !Task.isCancelled else { return }
                    outcome.title = MediaManager.shared.currentItem?.displayTitle
                    outcome.done = true
                }
                return await Self.waitForSkipOutcome(
                    outcome,
                    deadline: deadline,
                    inProgressFallback: inProgressDialog
                )
            }

            // 3. Discover Queue active OR async Discover rollover (shouldAutoContinueWithDiscover / single-track / end-of-queue).
            let shouldFallbackSingleTrack = MediaManager.shouldFallbackToDiscoverForSingleTrackQueue(
                activeQueueCount: mm.activeQueue.count,
                hasQueuedUpNext: !mm.upNextPaths.isEmpty,
                repeatMode: mm.repeatMode,
                isVideo: mm.currentItem?.isVideo ?? false
            )
            let isAtEndOfLinearQueueToDiscover = !mm.isShuffleEnabled
                && mm.repeatMode == .off
                && !(mm.currentItem?.isVideo ?? false)
                && DiscoverQueueService.isAutoPlayEnabledSync
                && mm.activeQueue.count > 1
                && mm.activeQueue.last?.relativePath == mm.currentItem?.relativePath
            let isDiscoverRolloverNext = direction == .next
                && mm.externalQueueNextHandler == nil
                && mm.upNextPaths.isEmpty
                && (mm.shouldAutoContinueWithDiscover || shouldFallbackSingleTrack || isAtEndOfLinearQueueToDiscover)
            let isDiscoverNext = direction == .next
                && mm.manualQueuePaths.isEmpty
                && DiscoverQueueService.shared.isPlayingFromDiscoverQueue
            let isDiscoverPrevious = direction == .previous
                && mm.currentTime <= 3
                && DiscoverQueueService.shared.isPlayingFromDiscoverQueue

            if isDiscoverNext || isDiscoverRolloverNext || isDiscoverPrevious {
                let deadline = Date().addingTimeInterval(PlaySongIntent.siriAnswerSeconds)
                let outcome = SkipOutcome()
                var seed = mm.currentItem
                if seed == nil && DiscoverQueueService.shared.seedKey.isEmpty {
                    if mm.items.isEmpty { mm.loadLocalFiles() }
                    if let fallbackSeed = mm.recentItems.first ?? mm.items.first {
                        DiscoverQueueService.shared.refreshIfNeeded(for: fallbackSeed, force: true)
                        seed = fallbackSeed
                    }
                }
                let effectiveSeed = seed
                let advanceDiscover = isDiscoverNext || isDiscoverRolloverNext
                SiriPlaybackStarter.shared.search {
                    if advanceDiscover {
                        let started = await DiscoverQueueService.shared.playNextAutoDiscover(
                            after: effectiveSeed,
                            forceAdvance: true,
                            allowDuringInterruption: true
                        )
                        guard !Task.isCancelled else { return }
                        if !started {
                            MediaManager.shared.playNext(fromQueueOnly: true)
                        }
                    } else {
                        let handled = await DiscoverQueueService.shared.playPreviousDiscoverItem(
                            allowDuringInterruption: true
                        )
                        guard !Task.isCancelled else { return }
                        if !handled {
                            MediaManager.shared.seek(to: 0)
                        }
                    }
                    outcome.title = MediaManager.shared.currentItem?.displayTitle
                    outcome.done = true
                }
                return await Self.waitForSkipOutcome(
                    outcome,
                    deadline: deadline,
                    inProgressFallback: inProgressDialog
                )
            }

            // 4. Group Playlist async skip (externalQueueNextHandler / PreviousHandler backed by GroupPlaylistService).
            let isGroupNext = direction == .next
                && mm.manualQueuePaths.isEmpty
                && mm.externalQueueNextHandler != nil
                && GroupPlaylistService.shared.activeGroupID != nil
            let isGroupPrevious = direction == .previous
                && mm.currentTime <= 3
                && mm.externalQueuePreviousHandler != nil
                && GroupPlaylistService.shared.activeGroupID != nil
            if isGroupNext || isGroupPrevious {
                let deadline = Date().addingTimeInterval(PlaySongIntent.siriAnswerSeconds)
                let outcome = SkipOutcome()
                let skipDirection = direction
                SiriPlaybackStarter.shared.search {
                    let genBefore = MediaManager.shared.playbackIntentGeneration
                    switch skipDirection {
                    case .next:
                        MediaManager.shared.playNext()
                    case .previous:
                        MediaManager.shared.playPrevious()
                    }
                    let resolveDeadline = Date().addingTimeInterval(25)
                    let settleDeadline = Date().addingTimeInterval(1.0)
                    var sawResolving = false
                    while Date() < resolveDeadline, !Task.isCancelled, !MediaManager.shared.isUserPaused {
                        let resolving = GroupPlaylistService.shared.resolvingTrackID != nil
                            || MediaManager.shared.currentItem?.relativePath.hasPrefix(Self.pendingRemotePrefix) == true
                        if resolving { sawResolving = true }
                        if MediaManager.shared.playbackIntentGeneration != genBefore && !resolving {
                            break
                        }
                        if !resolving && (sawResolving || Date() >= settleDeadline) {
                            break
                        }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                    guard !Task.isCancelled else { return }
                    outcome.title = MediaManager.shared.currentItem?.displayTitle
                    outcome.done = true
                }
                return await Self.waitForSkipOutcome(
                    outcome,
                    deadline: deadline,
                    inProgressFallback: inProgressDialog
                )
            }

            // 5. Synchronous local / offline queue skip (or previous > 3s restart).
            switch direction {
            case .next:
                mm.playNext()
            case .previous:
                mm.playPrevious()
            }
            if let title = mm.currentItem?.displayTitle {
                return "Now playing \(title)."
            }
            return "Nothing is currently queued."
        }
        return .result(dialog: IntentDialog(stringLiteral: dialog))
    }
}

struct SetSleepTimerIntent: AppIntent {
    static var title: LocalizedStringResource = "Set Sleep Timer"
    static var description = IntentDescription("Pauses MuseJRM automatically after the chosen number of minutes (0 turns it off).")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Minutes", default: 30)
    var minutes: Int

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let clampedMinutes = min(max(minutes, 0), 240)
        let dialogText: String = await MainActor.run {
            if clampedMinutes <= 0 {
                SleepTimerManager.shared.cancelTimer()
                return "Turned off sleep timer."
            }
            SleepTimerManager.shared.startTimer(minutes: clampedMinutes) {
                MediaManager.shared.pause()
                MediaManager.shared.statusMessage = "Sleep timer paused playback"
            }
            return "Sleep timer set for \(clampedMinutes) \(clampedMinutes == 1 ? "minute" : "minutes")."
        }
        return .result(dialog: "\(dialogText)")
    }
}

struct SetEqualizerPresetIntent: AppIntent {
    static var title: LocalizedStringResource = "Set Equalizer Preset"
    static var description = IntentDescription("Applies an audio equalizer preset in MuseJRM.")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Preset", default: .bassBoost)
    var presetOption: EqualizerPresetAppOption

    func perform() async throws -> some IntentResult & ProvidesDialog {
        await MainActor.run {
            MediaManager.shared.equalizerPlayer.setEnabled(true)
            MediaManager.shared.equalizerPlayer.applyPreset(presetOption.preset)
        }
        return .result(dialog: "Applied \(presetOption.preset.rawValue) equalizer preset.")
    }
}

struct AutoPlayRandomPlaylistIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Auto-Play Random Playlist"
    static var description = IntentDescription("Starts a random shuffled playlist in MuseJRM (ideal for Bluetooth / Car Shortcuts Automations) and takes audio priority over Apple Music. Rolls into Discover Queue after the last song.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let dialog: String = await SiriPlaybackStarter.shared.run {
            let manager = MediaManager.shared
            if manager.startBluetoothAutoPlay(forceTakeover: true),
               let playing = manager.currentItem {
                return "Playing \(playing.displayTitle) on MuseJRM."
            }
            return "Add a song to your playlists in MuseJRM first."
        }
        return .result(dialog: IntentDialog(stringLiteral: dialog))
    }
}

struct QueueNextSongIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Queue Song Up Next"
    static var description = IntentDescription("Queues a song to play right after the current song finishes while keeping your current Discover Queue vibe.")
    static var openAppWhenRun: Bool = false

    @Parameter(
        title: "Song",
        requestValueDialog: IntentDialog("What song would you like to queue next?")
    )
    var query: String

    static var parameterSummary: some ParameterSummary {
        Summary("Queue \(\.$query) up next")
    }

    init() {}
    init(query: String) { self.query = query }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let dialog = await Self.executeQueue(query: query, switchDiscoverVibe: false)
        return .result(dialog: IntentDialog(stringLiteral: dialog))
    }

    @MainActor
    private final class QueueBackgroundTaskHolder {
        private var taskID: UIBackgroundTaskIdentifier = .invalid

        func begin(name: String) {
            guard taskID == .invalid else { return }
            taskID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
                MainActor.assumeIsolated {
                    self?.end()
                }
            }
        }

        func end() {
            guard taskID != .invalid else { return }
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }
    }

    static func executeQueue(
        query: String,
        switchDiscoverVibe: Bool,
        searchTracks: (String, Int) async -> [PlaySongIntent.YouTubeSearchHit] = { q, limit in
            await PlaylistURLImporter.searchYouTubeTracks(query: q, limit: limit)
        }
    ) async -> String {
        let bgTask = await MainActor.run { () -> QueueBackgroundTaskHolder in
            let holder = QueueBackgroundTaskHolder()
            holder.begin(name: "MuseJRM.QueueNextSongIntent")
            return holder
        }
        let outcome = await executeQueueBody(
            query: query,
            switchDiscoverVibe: switchDiscoverVibe,
            searchTracks: searchTracks
        )
        if let prewarmItem = outcome.prewarmItem {
            await prewarmQueuedTrackBounded(prewarmItem, timeoutSeconds: 4.0)
        }
        await MainActor.run {
            bgTask.end()
        }
        return outcome.dialog
    }

    private static func prewarmQueuedTrackBounded(_ item: DiscoverQueueItem, timeoutSeconds: Double) async {
        guard let vid = item.videoID, !vid.isEmpty,
              let watchURL = URL(string: "https://www.youtube.com/watch?v=\(vid)") else {
            return
        }
        let safeDur = TrendingArtistsService.trustworthyExpectedTrackDuration(item.durationSeconds)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                guard let resolved = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                    for: watchURL,
                    videoID: vid,
                    titleHint: item.title,
                    authorHint: item.artist,
                    durationHint: safeDur,
                    preferAudio: item.kind != .video
                ), !resolved.streams.isEmpty else {
                    return
                }
                guard !Task.isCancelled else { return }
                let isConstrained = await MainActor.run { NetworkStatus.shared.isConstrained }
                guard !isConstrained else { return }
                let audioStreams = DiscoverQueueService.prioritizedPlayableStreams(from: resolved.streams, preferVideo: false)
                if let nextAudio = audioStreams.first(where: {
                    LocalMediaCacheProxy.isCacheableAudioPrefetchCandidate(
                        url: $0.url,
                        isVideo: DiscoverQueueService.candidateIsVideo($0, preferVideo: false),
                        isHLS: $0.isHLS
                    )
                }) {
                    await LocalMediaCacheProxy.prepareOpening(
                        of: nextAudio.url,
                        headers: nextAudio.customHeaders,
                        bytes: JamSongs.openingBytes,
                        imminent: true
                    )
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private static func executeQueueBody(
        query: String,
        switchDiscoverVibe: Bool,
        searchTracks: (String, Int) async -> [PlaySongIntent.YouTubeSearchHit]
    ) async -> (dialog: String, prewarmItem: DiscoverQueueItem?) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ("Tell me which song you want to queue next.", nil)
        }
        let parsed = SongEntityQuery.parseSpokenQuery(trimmed)

        // 1. Check offline library first.
        let queuedOffline: String? = await MainActor.run {
            MediaManager.shared.loadLocalFiles()
            let allEntities = MediaManager.shared.items.map {
                SongEntity(id: $0.relativePath, title: $0.displayTitle, artist: $0.artist ?? "")
            }
            if let best = SongEntityQuery.bestMatches(for: trimmed, in: allEntities).first,
               let item = MediaManager.shared.items.first(where: { $0.relativePath == best.id }) {
                if !switchDiscoverVibe {
                    MediaManager.shared.addToNextPlay(item)
                    return item.displayTitle
                }
                let dItem = DiscoverQueueItem(
                    id: "siri_queue_\(item.relativePath)",
                    videoID: MediaManager.shared.sourceVideoID(for: item),
                    title: item.displayTitle,
                    artist: item.artist ?? "",
                    album: item.album,
                    artworkURL: nil,
                    durationSeconds: item.durationSeconds,
                    durationText: nil,
                    kind: item.isVideo ? .video : .song,
                    localRelativePath: item.relativePath,
                    relationReason: "Up Next + New Radio",
                    reseedDiscoverQueueOnPlay: true
                )
                DiscoverQueueService.shared.queueUpNext(dItem, switchDiscoverVibe: true)
                DiscoverQueueService.shared.enterDiscoverPlaybackMode(
                    preservingPlaylistID: MediaManager.shared.activePlaylistID
                )
                return item.displayTitle
            }
            return nil
        }
        if let queuedOffline {
            let dialog = switchDiscoverVibe
                ? "Queued \(queuedOffline) up next, then switching Discover radio to match."
                : "Queued \(queuedOffline) up next."
            return (dialog, nil)
        }

        // 2. Online YouTube lookup.
        let isLyricOST = PlaySongIntent.isLyricOrSoundtrackQuery(trimmed, parsedArtist: parsed.artist)
        let searchQueries = PlaySongIntent.buildSearchQueries(rawQuery: trimmed, parsedTitle: parsed.title, parsedArtist: parsed.artist)
        var hits: [PlaySongIntent.YouTubeSearchHit] = []
        for q in searchQueries {
            hits = await searchTracks(q, 8)
            if !hits.isEmpty { break }
        }
        let ranked = PlaySongIntent.rankSearchHits(hits, parsedTitle: parsed.title, parsedArtist: parsed.artist)
        guard let top = ranked.first else {
            return ("Couldn't find \"\(trimmed)\" to queue right now.", nil)
        }

        let cleanTitle = top.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let normParsed = PlaylistEntityQuery.normalizedTitle(parsed.title)
        let normHit = PlaylistEntityQuery.normalizedTitle(cleanTitle)
        let titleMatches = !normHit.isEmpty && !normParsed.isEmpty && (normHit == normParsed || normHit.contains(normParsed) || normParsed.contains(normHit))
        let displayTitle = (!cleanTitle.isEmpty && (isLyricOST || normParsed.isEmpty || titleMatches)) ? cleanTitle : parsed.title
        let cleanArtist = top.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayArtist = !cleanArtist.isEmpty ? cleanArtist : parsed.artist

        let discoverItem = DiscoverQueueItem(
            id: "siri_queue_\(top.videoID)",
            videoID: top.videoID,
            title: displayTitle,
            artist: displayArtist,
            album: nil,
            artworkURL: URL(string: "https://i.ytimg.com/vi/\(top.videoID)/hqdefault.jpg"),
            durationSeconds: top.durationSeconds,
            durationText: nil,
            kind: .song,
            localRelativePath: nil,
            relationReason: switchDiscoverVibe ? "Up Next + New Radio" : "Queued Up Next",
            reseedDiscoverQueueOnPlay: switchDiscoverVibe
        )
        await MainActor.run {
            DiscoverQueueService.shared.queueUpNext(discoverItem, switchDiscoverVibe: switchDiscoverVibe)
            if switchDiscoverVibe || !DiscoverQueueService.shared.isPlayingFromDiscoverQueue {
                DiscoverQueueService.shared.enterDiscoverPlaybackMode(
                    preservingPlaylistID: MediaManager.shared.activePlaylistID
                )
            }
        }
        let spoken = displayArtist.isEmpty ? displayTitle : "\(displayTitle) by \(displayArtist)"
        let dialog = switchDiscoverVibe
            ? "Queued \(spoken) up next, then switching Discover radio to match."
            : "Queued \(spoken) up next."
        return (dialog, discoverItem)
    }
}

struct QueueRadioSongIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Queue Song & Switch Discover Radio"
    static var description = IntentDescription("Queues a song to play right after the current song finishes, then switches Discover Queue to that song's vibe.")
    static var openAppWhenRun: Bool = false

    @Parameter(
        title: "Song",
        requestValueDialog: IntentDialog("What song should play next and start the new radio?")
    )
    var query: String

    static var parameterSummary: some ParameterSummary {
        Summary("Queue \(\.$query) then switch radio")
    }

    init() {}
    init(query: String) { self.query = query }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let dialog = await QueueNextSongIntent.executeQueue(query: query, switchDiscoverVibe: true)
        return .result(dialog: IntentDialog(stringLiteral: dialog))
    }
}

struct SaveMediaLinkIntent: AppIntent {
    static var title: LocalizedStringResource = "Save URL in MuseJRM"
    static var description = IntentDescription("Downloads a direct video/audio/YouTube URL or opens the Playlist Importer for Spotify/Apple Music links.")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Media or Playlist URL")
    var urlString: String

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .result(dialog: "Provide a valid URL.")
        }
        await MainActor.run {
            if PlaylistURLImporter.parsePlaylistURL(trimmed) != nil {
                SystemActionRouter.shared.pendingPlaylistImportURL = trimmed
                SystemActionRouter.shared.requestedTab = .playlists
            } else {
                SystemActionRouter.shared.pendingDownloadURLString = trimmed
                SystemActionRouter.shared.requestedTab = .files
            }
        }
        return .result(dialog: "Opening link in MuseJRM.")
    }
}

struct MusicPlayerShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        // Avoid leading with "Play ..." because iOS Siri's built-in Media domain hijacks
        // "Play <anything> in/from <App>" and rejects apps without INPlayMediaIntent.
        // Leading with "Start", "Open", "Find", "Shuffle", "Discover", "Resume", "Set", "Like"
        // routes straight to MuseJRM AppShortcuts 100% reliably on sideloaded IPAs.
        AppShortcut(
            intent: PlayPlaylistIntent(),
            phrases: [
                "Start \(\.$playlist) playlist in \(.applicationName)",
                "Open \(\.$playlist) playlist in \(.applicationName)",
                "Start playlist \(\.$playlist) in \(.applicationName)",
                "Start playlist in \(.applicationName)",
                "Start a playlist in \(.applicationName)",
                "Open playlist in \(.applicationName)"
            ],
            shortTitle: "Start Playlist",
            systemImageName: "music.note.list"
        )

        AppShortcut(
            intent: ShufflePlaylistIntent(),
            phrases: [
                "Shuffle \(\.$playlist) in \(.applicationName)",
                "Shuffle \(\.$playlist) from \(.applicationName)",
                "Shuffle my \(\.$playlist) playlist in \(.applicationName)",
                "Shuffle a playlist in \(.applicationName)",
                "Shuffle playlist in \(.applicationName)"
            ],
            shortTitle: "Shuffle Playlist",
            systemImageName: "shuffle"
        )

        AppShortcut(
            intent: StartCachedSongIntent(),
            phrases: [
                "Start \(\.$song) in \(.applicationName)",
                "Start \(\.$song) from \(.applicationName)",
                "Spin \(\.$song) in \(.applicationName)"
            ],
            shortTitle: "Start Saved Song",
            systemImageName: "music.note"
        )

        AppShortcut(
            intent: PlaySongIntent(),
            phrases: [
                "Ask \(.applicationName)",
                "Find song in \(.applicationName)",
                "Find a song in \(.applicationName)",
                "New song in \(.applicationName)",
                "Stream song in \(.applicationName)",
                "Search song in \(.applicationName)",
                "\(.applicationName) song"
            ],
            shortTitle: "Find & Stream Song",
            systemImageName: "magnifyingglass.circle.fill"
        )

        AppShortcut(
            intent: PlayDiscoverQueueIntent(),
            phrases: [
                "Discover music in \(.applicationName)",
                "Discover music from \(.applicationName)",
                "Start Discover in \(.applicationName)",
                "Start Discover Queue in \(.applicationName)",
                "DJ \(.applicationName)",
                "Find new music in \(.applicationName)"
            ],
            shortTitle: "Discover Queue",
            systemImageName: "sparkles"
        )

        AppShortcut(
            intent: ShuffleOfflineMusicIntent(),
            phrases: [
                "Start music in \(.applicationName)",
                "Start music from \(.applicationName)",
                "Start my music in \(.applicationName)",
                "Shuffle music in \(.applicationName)",
                "Shuffle my music in \(.applicationName)",
                "\(.applicationName) shuffle"
            ],
            shortTitle: "Start / Shuffle Music",
            systemImageName: "shuffle"
        )

        AppShortcut(
            intent: ResumeLastPlayedIntent(),
            phrases: [
                "Resume music in \(.applicationName)",
                "Resume in \(.applicationName)",
                "Continue music in \(.applicationName)"
            ],
            shortTitle: "Resume Music",
            systemImageName: "play.fill"
        )

        AppShortcut(
            intent: QueueNextSongIntent(),
            phrases: [
                "Queue next in \(.applicationName)",
                "Queue a song in \(.applicationName)",
                "Up next in \(.applicationName)",
                "Line up a song in \(.applicationName)"
            ],
            shortTitle: "Queue Song Next",
            systemImageName: "text.badge.plus"
        )

        AppShortcut(
            intent: QueueRadioSongIntent(),
            phrases: [
                "Queue radio in \(.applicationName)",
                "Switch radio in \(.applicationName)",
                "Switch next in \(.applicationName)",
                "New radio next in \(.applicationName)"
            ],
            shortTitle: "Queue & Switch Radio",
            systemImageName: "dot.radiowaves.left.and.right"
        )

        AppShortcut(
            intent: LikeCurrentSongIntent(),
            phrases: [
                "Like this song in \(.applicationName)",
                "Favorite this song in \(.applicationName)"
            ],
            shortTitle: "Favorite Song",
            systemImageName: "heart.fill"
        )
    }
}

/// Standalone Shortcuts action (deliberately outside `MusicPlayerShortcuts` so it never uses a Siri slot)
/// used by the one-time Messages Personal Automation (`When I get a message containing "MJRM1."`).
struct ImportGroupSyncIntent: AppIntent {
    static var title: LocalizedStringResource = "Import Group Playlist Update"
    static var description = IntentDescription("Applies a MuseJRM Group Playlist sync message received in Messages without opening the app.")
    static var openAppWhenRun: Bool = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "Message Text")
    var messageText: String

    static var parameterSummary: some ParameterSummary {
        Summary("Import Group Playlist update from \(\.$messageText)")
    }

    init() {}
    init(messageText: String) { self.messageText = messageText }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        UserDefaults.standard.set(true, forKey: "groupPlaylistAutoSyncSetupDone")
        let result = await MainActor.run {
            GroupPlaylistService.shared.ingestSyncTextFromIntent(messageText)
        }
        if result.spooledOffline {
            return .result(dialog: "Saved Group Playlist update to apply when iPhone unlocks.")
        }
        if result.appliedCount > 0 {
            let names = result.groupNames.joined(separator: ", ")
            return .result(dialog: "Updated \(names) in MuseJRM.")
        }
        return .result(dialog: "No MuseJRM Group Playlist update found in that message.")
    }
}
