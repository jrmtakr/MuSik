import AppIntents
import Foundation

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
    func entities(for identifiers: [String]) async throws -> [SongEntity] {
        let idSet = Set(identifiers)
        return await MainActor.run {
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
        return Self.bestMatches(for: string, in: all)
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

    static func bestMatches(for spoken: String, in songs: [SongEntity]) -> [SongEntity] {
        let query = PlaylistEntityQuery.normalized(spoken)
        guard !query.isEmpty else { return [] }
        let exact = songs.filter { PlaylistEntityQuery.normalized($0.title) == query }
        if !exact.isEmpty { return exact }
        let prefix = songs.filter { PlaylistEntityQuery.normalized($0.title).hasPrefix(query) }
        if !prefix.isEmpty { return prefix }
        let titleContains = songs.filter {
            let t = PlaylistEntityQuery.normalized($0.title)
            return !t.isEmpty && (t.contains(query) || query.contains(t))
        }
        if !titleContains.isEmpty { return titleContains }
        return songs.filter {
            let combined = PlaylistEntityQuery.normalized("\($0.title) \($0.artist)")
            return !combined.isEmpty && (combined.contains(query) || query.contains(combined))
        }
    }
}

struct PlaySongIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play Offline Song"
    static var description = IntentDescription("Plays a matching offline song or video in MuseJRM.")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Song")
    var song: SongEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$song)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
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
        return .result(dialog: "Could not find \"\(song.title)\" in your offline library.")
    }
}

struct PlayDiscoverQueueIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play Discover Queue"
    static var description = IntentDescription("Starts playing fresh recommended music from MuseJRM's Discover Queue.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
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
        AppShortcut(
            intent: PlayPlaylistIntent(),
            phrases: [
                "Play \(\.$playlist) playlist in \(.applicationName)",
                "Play \(\.$playlist) playlist from \(.applicationName)",
                "Play my \(\.$playlist) playlist in \(.applicationName)",
                "Play my \(\.$playlist) playlist from \(.applicationName)",
                "Play playlist \(\.$playlist) in \(.applicationName)",
                "Play playlist \(\.$playlist) from \(.applicationName)",
                "Play playlist from \(.applicationName)",
                "Play playlist in \(.applicationName)",
                "Play a playlist in \(.applicationName)",
                "Play a playlist from \(.applicationName)"
            ],
            shortTitle: "Play Playlist",
            systemImageName: "music.note.list"
        )

        AppShortcut(
            intent: ShufflePlaylistIntent(),
            phrases: [
                "Shuffle \(\.$playlist) in \(.applicationName)",
                "Shuffle \(\.$playlist) on \(.applicationName)",
                "Shuffle \(\.$playlist) from \(.applicationName)",
                "Shuffle my \(\.$playlist) playlist in \(.applicationName)",
                "Shuffle a playlist in \(.applicationName)"
            ],
            shortTitle: "Shuffle Playlist",
            systemImageName: "shuffle"
        )

        AppShortcut(
            intent: PlaySongIntent(),
            phrases: [
                "Play \(\.$song) in \(.applicationName)",
                "Play \(\.$song) from \(.applicationName)",
                "Play \(\.$song) on \(.applicationName)",
                "Play song \(\.$song) in \(.applicationName)",
                "Play song \(\.$song) from \(.applicationName)",
                "Play song in \(.applicationName)",
                "Play song from \(.applicationName)",
                "Play track in \(.applicationName)"
            ],
            shortTitle: "Play Song",
            systemImageName: "music.note"
        )

        AppShortcut(
            intent: PlayDiscoverQueueIntent(),
            phrases: [
                "Play Discover Queue in \(.applicationName)",
                "Play Discover Queue from \(.applicationName)",
                "Play new music from \(.applicationName)",
                "Play new music in \(.applicationName)",
                "Discover music in \(.applicationName)"
            ],
            shortTitle: "Discover Queue",
            systemImageName: "sparkles"
        )

        AppShortcut(
            intent: ShuffleOfflineMusicIntent(),
            phrases: [
                "Play music from \(.applicationName)",
                "Play music in \(.applicationName)",
                "Play music on \(.applicationName)",
                "Play my music from \(.applicationName)",
                "Play my music in \(.applicationName)",
                "Shuffle my music in \(.applicationName)",
                "Shuffle my music from \(.applicationName)",
                "Shuffle offline songs in \(.applicationName)"
            ],
            shortTitle: "Shuffle Music",
            systemImageName: "shuffle"
        )

        AppShortcut(
            intent: ResumeLastPlayedIntent(),
            phrases: [
                "Resume music in \(.applicationName)",
                "Continue playing in \(.applicationName)"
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
                "Favorite current track in \(.applicationName)"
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
