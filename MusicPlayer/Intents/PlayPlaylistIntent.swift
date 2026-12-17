import AppIntents
import AVFoundation
import Foundation
import UIKit

private func activateSiriAudioSession() {
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
    try? AVAudioSession.sharedInstance().setActive(true)
}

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
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let kept = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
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
        activateSiriAudioSession()
        let outcome = await MediaManager.shared.playPlaylistFromSiri(id: playlist.id, shuffle: nil)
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
        activateSiriAudioSession()
        let outcome = await MediaManager.shared.playPlaylistFromSiri(id: playlist.id, shuffle: true)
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

    /// Splits spoken queries like "Flashing Lights by Kanye West" into (title, artist).
    static func parseSpokenQuery(_ spoken: String) -> (title: String, artist: String) {
        let trimmed = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", "") }
        if let range = trimmed.range(of: " by ", options: [.caseInsensitive, .backwards]) {
            let left = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty && !right.isEmpty {
                return (left, right)
            }
        }
        return (trimmed, "")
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

    static func bestMatches(for spoken: String, in songs: [SongEntity]) -> [SongEntity] {
        let parsed = parseSpokenQuery(spoken)
        let titleQuery = PlaylistEntityQuery.normalized(parsed.title)
        let artistQuery = PlaylistEntityQuery.normalized(parsed.artist)
        guard !titleQuery.isEmpty else { return [] }

        if !artistQuery.isEmpty {
            // When user says "<song> by <artist>", match BOTH title and artist to avoid wrong covers/homonyms.
            let bothExact = songs.filter {
                let t = PlaylistEntityQuery.normalized($0.title)
                let a = PlaylistEntityQuery.normalized($0.artist)
                return t == titleQuery && !a.isEmpty && (a == artistQuery || a.contains(artistQuery) || artistQuery.contains(a))
            }
            if !bothExact.isEmpty { return bothExact }

            let bothLoose = songs.filter {
                let t = PlaylistEntityQuery.normalized($0.title)
                let a = PlaylistEntityQuery.normalized($0.artist)
                let titleOK = !t.isEmpty && (t.contains(titleQuery) || titleQuery.contains(t))
                let artistOK = !a.isEmpty && (a.contains(artistQuery) || artistQuery.contains(a))
                return titleOK && artistOK
            }
            return bothLoose
        }

        let exact = songs.filter { PlaylistEntityQuery.normalized($0.title) == titleQuery }
        if !exact.isEmpty { return exact }
        let prefix = songs.filter { PlaylistEntityQuery.normalized($0.title).hasPrefix(titleQuery) }
        if !prefix.isEmpty { return prefix }
        let titleContains = songs.filter {
            let t = PlaylistEntityQuery.normalized($0.title)
            return !t.isEmpty && (t.contains(titleQuery) || titleQuery.contains(t))
        }
        if !titleContains.isEmpty { return titleContains }
        return songs.filter {
            let combined = PlaylistEntityQuery.normalized("\($0.title) \($0.artist)")
            return !combined.isEmpty && (combined.contains(titleQuery) || titleQuery.contains(combined))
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
        activateSiriAudioSession()
        if song.id.hasPrefix(SongEntityQuery.onlineSearchPrefix) {
            let rawQuery = String(song.id.dropFirst(SongEntityQuery.onlineSearchPrefix.count))
            let dialog = await PlaySongIntent.execute(query: rawQuery)
            return .result(dialog: IntentDialog(stringLiteral: dialog))
        }
        let playedTitle: String? = await MainActor.run {
            MediaManager.shared.loadLocalFiles()
            if let exact = MediaManager.shared.items.first(where: { $0.relativePath == song.id }),
               MediaManager.shared.play(exact) {
                return exact.displayTitle
            }
            if MediaManager.shared.playSong(named: song.title) {
                return MediaManager.shared.currentItem?.displayTitle ?? song.title
            }
            return nil
        }
        if let playedTitle {
            return .result(dialog: "Playing \(playedTitle).")
        }
        let fallbackQuery = song.artist.isEmpty ? song.title : "\(song.title) by \(song.artist)"
        let dialog = await PlaySongIntent.execute(query: fallbackQuery)
        return .result(dialog: IntentDialog(stringLiteral: dialog))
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

    init() {}

    init(query: String) {
        self.query = query
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let bgTaskID: UIBackgroundTaskIdentifier = await MainActor.run {
            UIApplication.shared.beginBackgroundTask(withName: "MuseJRM.SiriPlaySong") {}
        }
        defer {
            Task { @MainActor in
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                }
            }
        }
        let dialog = await Self.execute(query: query)
        // Give the audio player up to 3.5s to start producing real sound before Siri releases the background process.
        let deadline = Date().addingTimeInterval(3.5)
        while Date() < deadline {
            let started: Bool = await MainActor.run {
                let mgr = MediaManager.shared
                return mgr.currentTime > 0.1 || mgr.isPlaying && mgr.currentItem?.relativePath.hasPrefix("__remote__/") == false
            }
            if started { break }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return .result(dialog: IntentDialog(stringLiteral: dialog))
    }

    typealias YouTubeSearchHit = (videoID: String, title: String, artist: String, durationSeconds: Double?)

    static func execute(
        query: String,
        searchTracks: (String, Int) async -> [YouTubeSearchHit] = { q, limit in
            await PlaylistURLImporter.searchYouTubeTracks(query: q, limit: limit)
        },
        playDiscoverItem: (DiscoverQueueItem) async -> Bool = { item in
            await DiscoverQueueService.shared.playItem(item, userTapped: true, autoAdvanceOnFailure: false)
        }
    ) async -> String {
        // Claim playback audio session immediately so cold-launch background Siri requests stay alive.
        activateSiriAudioSession()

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
               let item = MediaManager.shared.items.first(where: { $0.relativePath == best.id }),
               MediaManager.shared.play(item) {
                return item.displayTitle
            }
            if parsed.artist.isEmpty, MediaManager.shared.playSong(named: parsed.title) {
                return MediaManager.shared.currentItem?.displayTitle ?? parsed.title
            }
            return nil
        }
        if let playedOffline {
            return "Playing \(playedOffline)."
        }

        // 2. Fast online fallback: search YouTube (official audio first), pick best matching track, stream immediately, and cache in background.
        let baseQuery = parsed.artist.isEmpty ? parsed.title : "\(parsed.title) \(parsed.artist)"
        var hits = await searchTracks("\(baseQuery) official audio", 8)
        if hits.isEmpty {
            hits = await searchTracks(baseQuery, 8)
        }
        let rankedHits = Self.rankSearchHits(hits, parsedTitle: parsed.title, parsedArtist: parsed.artist)
        let normParsedTitle = PlaylistEntityQuery.normalized(parsed.title)

        for hit in rankedHits.prefix(3) {
            let artworkURL = URL(string: "https://i.ytimg.com/vi/\(hit.videoID)/hqdefault.jpg")
            let cleanHitTitle = hit.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let normHitTitle = PlaylistEntityQuery.normalized(cleanHitTitle)
            let hitMatchesRequestedTitle = !normHitTitle.isEmpty && !normParsedTitle.isEmpty
                && (normHitTitle == normParsedTitle || normHitTitle.contains(normParsedTitle) || normParsedTitle.contains(normHitTitle))
            // Keep the clean parsed YouTube title when it matches what was requested; if a quirky upload still
            // parsed into an album/soundtrack label, preserve the song title the user asked for.
            let displayTitle = (!cleanHitTitle.isEmpty && (normParsedTitle.isEmpty || hitMatchesRequestedTitle))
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
            if await playDiscoverItem(item) {
                let spokenLabel = displayArtist.isEmpty ? displayTitle : "\(displayTitle) by \(displayArtist)"
                return "Playing \(spokenLabel)."
            }
        }

        let label = parsed.artist.isEmpty ? parsed.title : "\(parsed.title) by \(parsed.artist)"
        return "Couldn't play \"\(label)\" right now. Check your connection and try again."
    }

    /// Ranks YouTube search hits for a spoken Siri request so exact song/artist matches win over
    /// sequels ("Moog City 2"), ambient/slowed edits, covers, or 1-hour loops.
    static func rankSearchHits(
        _ hits: [YouTubeSearchHit],
        parsedTitle: String,
        parsedArtist: String
    ) -> [YouTubeSearchHit] {
        let normQueryTitle = PlaylistEntityQuery.normalized(parsedTitle)
        let normQueryArtist = PlaylistEntityQuery.normalized(parsedArtist)
        guard !normQueryTitle.isEmpty, hits.count > 1 else { return hits }

        let unwantedTags = [
            "slowed", "reverb", "sped up", "nightcore", "8d", "1 hour", "10 hours",
            "extended", "loop", "cover", "karaoke", "reaction", "remix", "mashup",
            "tutorial", "piano", "ambient"
        ]
        let queryWantsLong = normQueryTitle.contains("extended") || normQueryTitle.contains("hour")
            || normQueryTitle.contains("mix") || normQueryTitle.contains("album")

        let scored = hits.enumerated().map { index, hit -> (score: Int, index: Int, hit: YouTubeSearchHit) in
            let normHitTitle = PlaylistEntityQuery.normalized(hit.title)
            let normHitArtist = PlaylistEntityQuery.normalized(hit.artist)
            var score = 0

            if normHitTitle == normQueryTitle {
                score += 60
            } else if !normHitTitle.isEmpty && (normHitTitle.contains(normQueryTitle) || normQueryTitle.contains(normHitTitle)) {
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
                } else if !normHitArtist.isEmpty && (normHitArtist.contains(normQueryArtist) || normQueryArtist.contains(normHitArtist)) {
                    score += 20
                } else if !normHitArtist.isEmpty {
                    score -= 10
                }
            }

            for tag in unwantedTags {
                if normHitTitle.contains(tag) && !normQueryTitle.contains(tag) {
                    score -= 40
                }
            }

            if let dur = hit.durationSeconds {
                if dur > 900 && !queryWantsLong {
                    score -= 30
                } else if dur < 30 {
                    score -= 20
                }
            }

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

    func perform() async throws -> some IntentResult & ProvidesDialog {
        activateSiriAudioSession()
        let seed = await MainActor.run { MediaManager.shared.currentItem }
        let started = await DiscoverQueueService.shared.playNextAutoDiscover(after: seed, forceAdvance: true)
        if started {
            let title = await MainActor.run { MediaManager.shared.currentItem?.displayTitle }
            if let title {
                return .result(dialog: "Playing \(title) from Discover Queue.")
            }
            return .result(dialog: "Starting Discover Queue.")
        }
        return .result(dialog: "Couldn't load Discover Queue right now. Check your connection and try again.")
    }
}

struct ShuffleOfflineMusicIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Shuffle Offline Music"
    static var description = IntentDescription("Shuffles and plays your offline music library.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        activateSiriAudioSession()
        let startedTitle: String? = await MainActor.run {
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
        activateSiriAudioSession()
        let playingTitle: String? = await MainActor.run {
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
            guard let item = MediaManager.shared.currentItem,
                  !item.relativePath.hasPrefix("__remote__/") else {
                return "No offline track is currently playing."
            }
            MediaManager.shared.toggleFavorite(item)
            let liked = MediaManager.shared.isFavorite(item)
            return liked ? "Added \(item.displayTitle) to Favorites." : "Removed \(item.displayTitle) from Favorites."
        }
        return .result(dialog: "\(message)")
    }
}

struct SkipTrackIntent: AppIntent {
    static var title: LocalizedStringResource = "Skip Track"
    static var description = IntentDescription("Skips to the next or previous track in MuseJRM.")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Direction", default: .next)
    var direction: SkipTrackDirection

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let title: String? = await MainActor.run {
            switch direction {
            case .next:
                MediaManager.shared.playNext()
            case .previous:
                MediaManager.shared.playPrevious()
            }
            return MediaManager.shared.currentItem?.displayTitle
        }
        if let title {
            return .result(dialog: "Now playing \(title).")
        }
        return .result(dialog: "Nothing is currently queued.")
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
        let dialog: String = await MainActor.run {
            activateSiriAudioSession()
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
                "Queue \(\.$song) in \(.applicationName)",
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
            intent: SetEqualizerPresetIntent(),
            phrases: [
                "Set \(\.$presetOption) equalizer in \(.applicationName)",
                "Turn on \(\.$presetOption) in \(.applicationName)",
                "Set equalizer in \(.applicationName)",
                "Change equalizer in \(.applicationName)"
            ],
            shortTitle: "Equalizer Preset",
            systemImageName: "slider.vertical.3"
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

        AppShortcut(
            intent: SetSleepTimerIntent(),
            phrases: [
                "Set sleep timer in \(.applicationName)"
            ],
            shortTitle: "Sleep Timer",
            systemImageName: "moon.zzz.fill"
        )
    }
}
