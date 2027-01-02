import BackgroundTasks
import Foundation
import Observation
import SwiftUI

enum TrendSourceTag: String, Codable, CaseIterable, Hashable, Sendable {
    case tiktok = "TikTok Viral"
    case instagram = "Instagram Reels"
    case appleCharts = "Apple Charts"
    case deezerCharts = "Top Charts"
    case indieUnderground = "Indie & Rising"

    var badgeColor: Color {
        switch self {
        case .tiktok: return .pink
        case .instagram: return .purple
        case .appleCharts: return .red
        case .deezerCharts: return .blue
        case .indieUnderground: return .indigo
        }
    }

    var systemImage: String {
        switch self {
        case .tiktok: return "music.quarternote.3"
        case .instagram: return "sparkles.tv.fill"
        case .appleCharts: return "chart.line.uptrend.xyaxis"
        case .deezerCharts: return "flame.fill"
        case .indieUnderground: return "waveform.badge.magnifyingglass"
        }
    }
}

struct DiscoveredArtistRecord: Identifiable, Hashable, Codable, Sendable {
    var id: String { normalizedKey }
    let normalizedKey: String
    var canonicalName: String
    var genre: String
    var trendSources: [TrendSourceTag]
    var viralTrackTitle: String?
    var imageURLString: String?
    var iTunesArtistID: Int?
    var deezerArtistID: Int?
    var discoveredAt: Date
    var lastSeenTrendingAt: Date
    var isNewSinceStaticCatalog: Bool

    var imageURL: URL? {
        imageURLString.flatMap { URL(string: $0) }
    }
}

enum TrendingSongPlatform: String, Codable, Hashable, Sendable {
    case youtube = "YouTube"
    case tiktok = "TikTok"
    case combined = "TikTok • YouTube"

    var badgeColor: Color {
        switch self {
        case .youtube: return .red
        case .tiktok: return .pink
        case .combined: return .purple
        }
    }
}

struct TrendingSongItem: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let title: String
    let artist: String
    let videoID: String?
    let artworkURLString: String?
    let platform: TrendingSongPlatform
    let durationSeconds: Double?

    var artworkURL: URL? {
        if let artworkURLString, let url = URL(string: artworkURLString) {
            return url
        }
        if let videoID, !videoID.isEmpty {
            return URL(string: "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg")
        }
        return nil
    }
}

private struct TrendingArtistsPersistedState: Codable, Sendable {
    var artists: [DiscoveredArtistRecord] = []
    var lastRefreshedAt: Date?
    var autoMonthlyRefresh: Bool = true
    var autoDailyRefresh: Bool? = nil
    var artistImageURLByKey: [String: String]? = [:]
    var trendingSongs: [TrendingSongItem]? = nil
    var lastSongsRefreshedAt: Date? = nil
}

struct ArtistReleaseItem: Identifiable, Hashable, Sendable {
    var id: Int { collectionId }
    let collectionId: Int
    let title: String
    let artistName: String
    let releaseDate: Date?
    let releaseYearText: String
    let artworkURL: URL?
    let trackCount: Int
    let genre: String?
    let isSingleOrEP: Bool
}

struct ArtistTopSongItem: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let artistName: String
    let albumTitle: String?
    let durationSeconds: Double?
    let artworkURL: URL?
    let previewURL: URL?

    init(
        title: String,
        artistName: String,
        albumTitle: String?,
        durationSeconds: Double?,
        artworkURL: URL?,
        previewURL: URL?
    ) {
        self.id = "\(ArtistDatabase.normalizeLookupKey(title))|\(ArtistDatabase.normalizeLookupKey(artistName))"
        self.title = title
        self.artistName = artistName
        self.albumTitle = albumTitle
        self.durationSeconds = durationSeconds
        self.artworkURL = artworkURL
        self.previewURL = previewURL
    }
}

struct ArtistMusicVideoItem: Identifiable, Hashable {
    var id: Int { trackId }
    let trackId: Int
    let title: String
    let artistName: String
    let durationSeconds: Double?
    let artworkURL: URL?
    let releaseDate: Date?
}

struct ArtistReleaseTrackItem: Identifiable, Hashable {
    var id: String { "\(discNumber)-\(trackNumber)-\(title)" }
    let discNumber: Int
    let trackNumber: Int
    let title: String
    let artistName: String
    let durationSeconds: Double?

    init(
        discNumber: Int = 1,
        trackNumber: Int,
        title: String,
        artistName: String,
        durationSeconds: Double?
    ) {
        self.discNumber = discNumber
        self.trackNumber = trackNumber
        self.title = title
        self.artistName = artistName
        self.durationSeconds = durationSeconds
    }
}

struct SimilarArtistItem: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let imageURL: URL?
    let deezerArtistID: Int?
}

struct LookupArtistMatch: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let genre: String?
    let iTunesArtistID: Int?
    let artworkURL: URL?

    init(
        name: String,
        genre: String?,
        iTunesArtistID: Int?,
        artworkURL: URL?
    ) {
        self.id = "\(iTunesArtistID ?? 0)-\(ArtistDatabase.normalizeLookupKey(name))"
        self.name = name
        self.genre = genre
        self.iTunesArtistID = iTunesArtistID
        self.artworkURL = artworkURL
    }
}

struct LookupSongMatch: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let artistName: String
    let albumName: String?
    let durationSeconds: Double?
    let artworkURL: URL?
    /// Set when the song exists only as this official upload, so a tap plays it and never a lookalike.
    var exactUpload: LookupOtherUpload? = nil
    /// The store's 30-second sample. Never played: Lookup compares it with a saved copy to spot a replaced song.
    var sampleURL: URL? = nil
}

struct LookupGenreMatch: Identifiable, Hashable, Sendable {
    let id: String
    let displayName: String
    let subtitle: String
    let systemImage: String
    let accentName: String
    let iTunesGenreID: Int?
    let deezerGenreID: Int?
    let searchTerms: [String]
    let aliases: [String]
}

enum LookupGenreCatalog {
    static let allGenres: [LookupGenreMatch] = [
        LookupGenreMatch(
            id: "rock", displayName: "Rock", subtitle: "Popular & Classic Rock Hits",
            systemImage: "guitars.fill", accentName: "red",
            iTunesGenreID: 21, deezerGenreID: 152,
            searchTerms: ["popular rock hits", "classic rock anthems"],
            aliases: ["rock", "rock music", "rock radio", "rock songs", "rock hits"]
        ),
        LookupGenreMatch(
            id: "classic-rock", displayName: "Classic Rock", subtitle: "70s, 80s & 90s Rock Legends",
            systemImage: "guitars.fill", accentName: "orange",
            iTunesGenreID: 21, deezerGenreID: 152,
            searchTerms: ["classic rock", "queen led zeppelin fleetwood mac", "ac dc nirvana guns n roses"],
            aliases: ["classic rock", "70s rock", "80s rock", "90s rock", "dad rock"]
        ),
        LookupGenreMatch(
            id: "hip-hop", displayName: "Hip-Hop & Rap", subtitle: "Top Rap & Hip-Hop Anthems",
            systemImage: "waveform.path.ecg", accentName: "purple",
            iTunesGenreID: 18, deezerGenreID: 116,
            searchTerms: ["hip hop hits", "rap anthems"],
            aliases: ["hip hop", "hip-hop", "hiphop", "rap", "rap music", "hip hop radio", "rap radio", "trap", "drill"]
        ),
        LookupGenreMatch(
            id: "pop", displayName: "Pop", subtitle: "Chart-Topping Pop Hits",
            systemImage: "sparkles", accentName: "pink",
            iTunesGenreID: 14, deezerGenreID: 132,
            searchTerms: ["top pop hits", "pop radio"],
            aliases: ["pop", "pop music", "pop radio", "top 40", "pop hits"]
        ),
        LookupGenreMatch(
            id: "rnb", displayName: "R&B & Soul", subtitle: "Smooth R&B & Modern Soul",
            systemImage: "heart.fill", accentName: "indigo",
            iTunesGenreID: 15, deezerGenreID: 165,
            searchTerms: ["r&b hits", "soul music"],
            aliases: ["r&b", "rnb", "r and b", "soul", "r&b soul", "neo soul", "rnb radio"]
        ),
        LookupGenreMatch(
            id: "alternative", displayName: "Alternative", subtitle: "Alt-Rock & Modern Classics",
            systemImage: "bolt.fill", accentName: "teal",
            iTunesGenreID: 20, deezerGenreID: 85,
            searchTerms: ["alternative rock hits", "alt rock"],
            aliases: ["alternative", "alt", "alt rock", "alternative rock", "grunge", "punk", "punk rock"]
        ),
        LookupGenreMatch(
            id: "indie", displayName: "Indie", subtitle: "Indie Pop & Indie Rock Favorites",
            systemImage: "music.mic", accentName: "mint",
            iTunesGenreID: 20, deezerGenreID: 85,
            searchTerms: ["indie rock hits", "indie pop tame impala arctic monkeys", "mac demarco clairo"],
            aliases: ["indie", "indie rock", "indie pop", "indie music", "shoegaze"]
        ),
        LookupGenreMatch(
            id: "electronic", displayName: "Electronic & EDM", subtitle: "Dance, House & Electronic Bangers",
            systemImage: "dial.high.fill", accentName: "cyan",
            iTunesGenreID: 7, deezerGenreID: 106,
            searchTerms: ["edm hits", "electronic dance"],
            aliases: ["electronic", "edm", "dance", "house", "techno", "dubstep", "trance", "electro", "club"]
        ),
        LookupGenreMatch(
            id: "metal", displayName: "Metal", subtitle: "Heavy Metal & Hard Rock",
            systemImage: "flame.fill", accentName: "red",
            iTunesGenreID: 1153, deezerGenreID: 464,
            searchTerms: ["heavy metal hits", "metallica slipknot iron maiden", "hard rock metal"],
            aliases: ["metal", "heavy metal", "hard rock", "metalcore", "thrash metal", "nu metal"]
        ),
        LookupGenreMatch(
            id: "country", displayName: "Country", subtitle: "Top Country Hits & Classics",
            systemImage: "sun.max.fill", accentName: "orange",
            iTunesGenreID: 6, deezerGenreID: 84,
            searchTerms: ["country hits", "modern country"],
            aliases: ["country", "country music", "country radio", "americana", "folk"]
        ),
        LookupGenreMatch(
            id: "jazz", displayName: "Jazz", subtitle: "Timeless Jazz & Smooth Standards",
            systemImage: "music.quarternote.3", accentName: "brown",
            iTunesGenreID: 11, deezerGenreID: 129,
            searchTerms: ["jazz classics", "miles davis john coltrane"],
            aliases: ["jazz", "jazz music", "smooth jazz", "jazz radio", "bebop", "blues", "funk"]
        ),
        LookupGenreMatch(
            id: "latin", displayName: "Latin & Reggaeton", subtitle: "Reggaeton, Bachata & Latin Hits",
            systemImage: "flame", accentName: "orange",
            iTunesGenreID: 12, deezerGenreID: 197,
            searchTerms: ["reggaeton hits", "latin pop bad bunny"],
            aliases: ["latin", "reggaeton", "spanish", "salsa", "bachata", "corridos", "musica mexicana"]
        ),
        LookupGenreMatch(
            id: "kpop", displayName: "K-Pop", subtitle: "Global K-Pop Chart Hits",
            systemImage: "star.fill", accentName: "pink",
            iTunesGenreID: 51, deezerGenreID: 16,
            searchTerms: ["k-pop hits", "bts blackpink newjeans stray kids"],
            aliases: ["kpop", "k-pop", "k pop", "korean pop"]
        ),
        LookupGenreMatch(
            id: "jpop", displayName: "J-Pop & Anime", subtitle: "Japanese Pop & Anime Openings",
            systemImage: "sparkles.tv", accentName: "purple",
            iTunesGenreID: 27, deezerGenreID: 16,
            searchTerms: ["j-pop hits", "yoasobi kenshi yonezu ado", "anime opening hits"],
            aliases: ["jpop", "j-pop", "j pop", "anime", "anime music", "anime ost", "japanese"]
        ),
        LookupGenreMatch(
            id: "afrobeats", displayName: "Afrobeats", subtitle: "Afrobeats & Amapiano Anthems",
            systemImage: "globe.europe.africa.fill", accentName: "green",
            iTunesGenreID: 19, deezerGenreID: 2,
            searchTerms: ["afrobeats hits", "burna boy wizkid rema tems"],
            aliases: ["afrobeats", "afrobeat", "afropop", "amapiano", "african"]
        ),
        LookupGenreMatch(
            id: "lofi", displayName: "Lo-Fi & Chill", subtitle: "Chill Beats to Study & Relax",
            systemImage: "moon.stars.fill", accentName: "indigo",
            iTunesGenreID: nil, deezerGenreID: nil,
            searchTerms: ["lofi hip hop chill", "nujabes j dilla chillhop", "lo-fi study beats"],
            aliases: ["lofi", "lo-fi", "lo fi", "chill", "chillhop", "study music", "ambient"]
        ),
        LookupGenreMatch(
            id: "phonk", displayName: "Phonk", subtitle: "Drift Phonk & Brazilian Phonk",
            systemImage: "car.fill", accentName: "purple",
            iTunesGenreID: nil, deezerGenreID: nil,
            searchTerms: ["drift phonk", "kordhell dvrst phonk", "brazilian phonk"],
            aliases: ["phonk", "drift phonk", "brazilian phonk", "gym phonk"]
        ),
        LookupGenreMatch(
            id: "reggae", displayName: "Reggae", subtitle: "Roots Reggae & Dancehall",
            systemImage: "leaf.fill", accentName: "green",
            iTunesGenreID: 24, deezerGenreID: 144,
            searchTerms: ["reggae hits", "bob marley dancehall"],
            aliases: ["reggae", "dancehall", "dub", "ska"]
        ),
        LookupGenreMatch(
            id: "classical", displayName: "Classical", subtitle: "Orchestral & Piano Masterpieces",
            systemImage: "pianokeys", accentName: "blue",
            iTunesGenreID: 5, deezerGenreID: 98,
            searchTerms: ["classical piano masterpieces", "mozart beethoven chopin"],
            aliases: ["classical", "orchestra", "piano", "symphony", "instrumental"]
        ),
        LookupGenreMatch(
            id: "soundtrack", displayName: "Soundtrack & OST", subtitle: "Movie & Video Game Soundtracks",
            systemImage: "film.fill", accentName: "blue",
            iTunesGenreID: 16, deezerGenreID: 173,
            searchTerms: ["movie soundtrack hits", "video game soundtrack ost", "hans zimmer c418"],
            aliases: ["soundtrack", "ost", "video game", "video game music", "gaming", "movie soundtrack", "scores"]
        )
    ]

    static let quickBrowseGenres: [LookupGenreMatch] = {
        let featuredIDs = ["rock", "hip-hop", "pop", "rnb", "electronic", "indie", "metal", "country", "jazz", "latin", "kpop", "jpop", "lofi", "soundtrack"]
        return featuredIDs.compactMap { id in allGenres.first(where: { $0.id == id }) }
    }()

    nonisolated static func match(query: String) -> LookupGenreMatch? {
        let cleaned = query
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard cleaned.count >= 2 else { return nil }

        // Direct alias match first (e.g. "rock", "hip hop", "r&b", "kpop", "rock radio")
        if let exact = allGenres.first(where: { genre in
            genre.displayName.lowercased() == cleaned || genre.aliases.contains(cleaned)
        }) {
            return exact
        }

        // Strip trailing "radio", "songs", "music", "playlist", "mix", "hits" and check again
        let stripped = cleaned
            .replacingOccurrences(of: #"\s+(radio|songs|music|playlist|mix|hits|vibes|tracks)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped != cleaned, !stripped.isEmpty {
            if let match = allGenres.first(where: { genre in
                genre.displayName.lowercased() == stripped || genre.aliases.contains(stripped)
            }) {
                return match
            }
        }
        return nil
    }
}

enum LookupResultSection: String, CaseIterable, Hashable, Sendable {
    case artists
    case songs
    case albums
}

struct LookupCatalogResults: Sendable {
    let artists: [LookupArtistMatch]
    let albums: [ArtistReleaseItem]
    let songs: [LookupSongMatch]
    let genreMatch: LookupGenreMatch?
    let genreTracks: [LookupSongMatch]
    let sectionOrder: [LookupResultSection]

    init(
        artists: [LookupArtistMatch],
        albums: [ArtistReleaseItem],
        songs: [LookupSongMatch],
        genreMatch: LookupGenreMatch? = nil,
        genreTracks: [LookupSongMatch] = [],
        sectionOrder: [LookupResultSection] = [.artists, .songs, .albums]
    ) {
        self.artists = artists
        self.albums = albums
        self.songs = songs
        self.genreMatch = genreMatch
        self.genreTracks = genreTracks
        self.sectionOrder = sectionOrder
    }

    var isEmpty: Bool {
        artists.isEmpty && albums.isEmpty && songs.isEmpty && genreTracks.isEmpty
    }
}

struct ArtistProfileBundle {
    let canonicalName: String
    let genre: String?
    let heroImageURL: URL?
    let fanCount: Int?
    let appleMusicURL: URL?
    let iTunesArtistID: Int?
    let deezerArtistID: Int?
    let trendSources: [TrendSourceTag]
    let discoveredAt: Date?
    let latestRelease: ArtistReleaseItem?
    let topSongs: [ArtistTopSongItem]
    let albums: [ArtistReleaseItem]
    let singlesAndEPs: [ArtistReleaseItem]
    let musicVideos: [ArtistMusicVideoItem]
    let similarArtists: [SimilarArtistItem]
}

struct ReleaseOfflineSaveState: Equatable, Sendable {
    var progressText: String
    var completedCount: Int
    var totalCount: Int
}

@Observable
final class TrendingArtistsService {
    static let shared = TrendingArtistsService()
    static let dailyRefreshTaskIdentifier = "com.personal.musicplayer.artistdb.daily"

    private static let safariUA =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"

    // Split observable properties so background photo fetches and unrelated feed updates
    // never broadcast redraw storms across Lookup & Discovery.
    var artists: [DiscoveredArtistRecord] = []
    var trendingSongs: [TrendingSongItem] = []
    var buzzingAlbums: [ArtistReleaseItem] = []
    var lastRefreshedAt: Date? = nil
    private var _autoDailyRefresh: Bool = true

    var isRefreshing = false
    var isLoadingSongs = false
    var isLoadingBuzzingAlbums = false
    var recentLookupArtists: [String] = UserDefaults.standard.stringArray(forKey: "musicplayer.lookup.recentArtists") ?? []
    var resolvingSongID: String?
    var lastStatusMessage: String?
    var artistPhotoVersion: Int = 0
    var activeReleaseSaves: [Int: ReleaseOfflineSaveState] = [:]

    @ObservationIgnored private var artistImageURLByKey: [String: String] = [:]
    @ObservationIgnored private let artistImageLock = NSLock()
    @ObservationIgnored private var lastSongsRefreshedAt: Date? = nil
    @ObservationIgnored private var lastBuzzingAlbumsRefreshedAt: Date?
    @ObservationIgnored private var releaseSaveTasks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private let diskQueue = DispatchQueue(label: "com.personal.musicplayer.trending.disk", qos: .utility)

    @ObservationIgnored private var midnightRefreshTimer: Timer?
    @ObservationIgnored private var didRegisterBGTask = false
    @ObservationIgnored private var inFlightPhotoKeys: Set<String> = []
    @ObservationIgnored private var activePlayRequestGeneration: UInt64 = 0
    @ObservationIgnored private var activePlayRequestKey: String?

    private var storageFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("trending_artists.json")
    }

    var newlyAddedArtists: [DiscoveredArtistRecord] {
        artists.filter(\.isNewSinceStaticCatalog)
    }

    var autoDailyRefresh: Bool {
        get { _autoDailyRefresh }
        set {
            let apply: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                self._autoDailyRefresh = newValue
                self.saveToDisk()
                if newValue {
                    self.scheduleDailyMidnightRefresh()
                } else {
                    self.midnightRefreshTimer?.invalidate()
                    self.midnightRefreshTimer = nil
                }
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { apply() }
            } else {
                Task { @MainActor in apply() }
            }
        }
    }

    var autoMonthlyRefresh: Bool {
        get { autoDailyRefresh }
        set { autoDailyRefresh = newValue }
    }

    /// True once each calendar day has passed 12:00 AM local time since the previous catalog refresh.
    var needsDailyRefresh: Bool {
        guard autoDailyRefresh else { return false }
        guard let last = lastRefreshedAt else { return true }
        let todayMidnight = Calendar.current.startOfDay(for: .now)
        return last < todayMidnight
    }

    var needsMonthlyRefresh: Bool {
        needsDailyRefresh
    }

    var nextScheduledRefreshDate: Date? {
        guard autoDailyRefresh else { return nil }
        let todayMidnight = Calendar.current.startOfDay(for: .now)
        return Calendar.current.date(byAdding: .day, value: 1, to: todayMidnight)
    }

    private init() {
        loadFromDisk()
        registerDiscoveredIntoDatabase()
        Task { @MainActor [weak self] in
            self?.scheduleDailyMidnightRefresh()
        }
    }

    private final class BGTaskCompletionGuard: @unchecked Sendable {
        private let lock = NSLock()
        private var didComplete = false

        func tryClaim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !didComplete else { return false }
            didComplete = true
            return true
        }
    }

    nonisolated static func shouldPrunePersistedArtist(_ rec: DiscoveredArtistRecord) -> Bool {
        if ArtistDatabase.isUnknownArtistPlaceholder(rec.canonicalName)
            || ArtistDatabase.isJunkArtistString(rec.canonicalName)
            || ArtistDatabase.looksLikeUploaderChannel(rec.canonicalName) {
            return true
        }
        if rec.trendSources == [.indieUnderground],
           rec.iTunesArtistID == nil,
           rec.deezerArtistID == nil,
           (rec.imageURLString?.isEmpty ?? true) {
            return true
        }
        return false
    }

    func registerBackgroundRefresh() {
        guard !didRegisterBGTask else { return }
        didRegisterBGTask = true
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.dailyRefreshTaskIdentifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let completionGuard = BGTaskCompletionGuard()
            let bgWorker = Task {
                await TrendingArtistsService.shared.refreshIfDue()
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    TrendingArtistsService.shared.scheduleDailyMidnightRefresh()
                    if completionGuard.tryClaim() {
                        refreshTask.setTaskCompleted(success: true)
                    }
                }
            }
            refreshTask.expirationHandler = {
                bgWorker.cancel()
                if completionGuard.tryClaim() {
                    refreshTask.setTaskCompleted(success: false)
                }
            }
        }
        Task { @MainActor [weak self] in
            self?.scheduleDailyMidnightRefresh()
        }
    }

    @MainActor
    func scheduleDailyMidnightRefresh() {
        midnightRefreshTimer?.invalidate()
        midnightRefreshTimer = nil
        guard autoDailyRefresh else { return }

        let todayMidnight = Calendar.current.startOfDay(for: .now)
        guard let nextMidnight = Calendar.current.date(byAdding: .day, value: 1, to: todayMidnight) else { return }
        let delay = max(15.0, nextMidnight.timeIntervalSinceNow + 2.0)

        midnightRefreshTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshIfDue()
                self?.scheduleDailyMidnightRefresh()
            }
        }

        let request = BGAppRefreshTaskRequest(identifier: Self.dailyRefreshTaskIdentifier)
        request.earliestBeginDate = nextMidnight
        try? BGTaskScheduler.shared.submit(request)
    }

    func record(forArtistName name: String) -> DiscoveredArtistRecord? {
        let key = ArtistDatabase.normalizeLookupKey(name)
        guard !key.isEmpty else { return nil }
        return artists.first(where: { $0.normalizedKey == key })
    }

    // MARK: - Wrapped & Catalog Artist Artwork Cache

    private func cachedImageURLString(forNormalizedKey key: String) -> String? {
        artistImageLock.lock()
        defer { artistImageLock.unlock() }
        return artistImageURLByKey[key]
    }

    private func snapshotArtistImageURLs() -> [String: String] {
        artistImageLock.lock()
        defer { artistImageLock.unlock() }
        return artistImageURLByKey
    }

    private func mergeArtistImageURLs(_ additions: [String: String], overwriteExisting: Bool = true) {
        guard !additions.isEmpty else { return }
        artistImageLock.lock()
        for (key, value) in additions where !value.isEmpty {
            if overwriteExisting || artistImageURLByKey[key] == nil {
                artistImageURLByKey[key] = value
            }
        }
        artistImageLock.unlock()
    }

    func cachedArtistImageURL(for artistName: String) -> URL? {
        let key = ArtistDatabase.normalizeLookupKey(artistName)
        guard !key.isEmpty, key != "unknown artist" else { return nil }
        if let str = cachedImageURLString(forNormalizedKey: key), let url = URL(string: str) {
            return url
        }
        if Thread.isMainThread {
            return record(forArtistName: artistName)?.imageURL
        }
        return nil
    }

    @MainActor
    func ensureArtistPhotos(for artistNames: [String]) async {
        var pending: [(key: String, name: String)] = []
        var seenKeys = Set<String>()

        for raw in artistNames {
            let trimmed = ArtistDatabase.canonicalizeSingle(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            let key = ArtistDatabase.normalizeLookupKey(trimmed)
            guard !key.isEmpty,
                  key != "unknown artist",
                  seenKeys.insert(key).inserted,
                  cachedArtistImageURL(for: trimmed) == nil,
                  !inFlightPhotoKeys.contains(key) else {
                continue
            }
            inFlightPhotoKeys.insert(key)
            pending.append((key, trimmed))
        }
        guard !pending.isEmpty else { return }

        var resolvedMap: [String: String] = [:]

        // Process in batches of up to 4 concurrent lookups so Wrapped cards fill quickly.
        for batchStart in stride(from: 0, to: pending.count, by: 4) {
            let slice = Array(pending[batchStart..<min(pending.count, batchStart + 4)])
            await withTaskGroup(of: (key: String, urlStr: String?).self) { group in
                for target in slice {
                    group.addTask {
                        let dz = await Self.fetchDeezerArtistInfo(name: target.name, knownID: nil)
                        if let urlStr = dz.imageURL?.absoluteString, !urlStr.isEmpty {
                            return (target.key, urlStr)
                        }
                        // Fallback for small / independent artists not yet on Deezer: iTunes top track artwork.
                        let it = await Self.fetchITunesArtistInfo(name: target.name, knownID: nil)
                        let songs = await Self.fetchITunesArtistTopSongs(artistId: it.artistId, fallbackName: target.name)
                        if let artURL = songs.first?.artworkURL?.absoluteString {
                            return (target.key, artURL)
                        }
                        return (target.key, nil)
                    }
                }
                for await res in group {
                    inFlightPhotoKeys.remove(res.key)
                    if let urlStr = res.urlStr, !urlStr.isEmpty {
                        resolvedMap[res.key] = urlStr
                    }
                }
            }
        }

        if !resolvedMap.isEmpty {
            mergeArtistImageURLs(resolvedMap, overwriteExisting: true)
            artistPhotoVersion &+= 1
            saveToDisk()
        }
    }

    // MARK: - Daily 12:00 AM Social, Underground & Chart Refresh

    func refreshIfDue() async {
        let due = await MainActor.run { self.needsDailyRefresh }
        guard due else { return }
        await refreshTrendingArtists(force: false)
    }

    @discardableResult
    func refreshTrendingArtists(force: Bool = false) async -> Int {
        let existingSnapshot: [DiscoveredArtistRecord]? = await MainActor.run {
            guard !self.isRefreshing else { return nil }
            if !force && !self.needsDailyRefresh {
                return nil
            }
            self.isRefreshing = true
            self.lastStatusMessage = "Scanning viral hits, charts & emerging indie artists..."
            return self.artists
        }
        guard let existingSnapshot else { return 0 }

        let cal = Calendar.current
        let year = cal.component(.year, from: .now)
        let dayOfYear = cal.ordinality(of: .day, in: .year, for: .now) ?? 1

        // Daily rotating pockets discover small, indie, SoundCloud, and underground scenes alongside major charts.
        let risingQueries = [
            "Underground Rap", "Bedroom Pop", "Hyperpop", "SoundCloud Rap",
            "Phonk Viral", "Fresh Finds Indie", "Alt R&B Rising", "Afrobeats Rising",
            "Latin Urbana", "UK Underground", "PluggnB", "Indie Pop",
            "Electronic Rising", "J-Pop Indie", "K-R&B", "Shoegaze & Dream Pop"
        ]
        let qRising1 = risingQueries[dayOfYear % risingQueries.count]
        let qRising2 = risingQueries[(dayOfYear + 5) % risingQueries.count]
        let qRising3 = risingQueries[(dayOfYear + 11) % risingQueries.count]

        let chartCountries = ["us", "gb", "ca", "au", "jp", "kr", "br", "fr", "de", "ng"]
        let altCountry = chartCountries[dayOfYear % chartCountries.count]

        async let tiktokTask1 = fetchDeezerViralPlaylistArtists(query: "TikTok Trending \(year)", tag: .tiktok)
        async let tiktokTask2 = fetchDeezerViralPlaylistArtists(query: "Viral TikTok Hits \(year)", tag: .tiktok)
        async let reelsTask1 = fetchDeezerViralPlaylistArtists(query: "Instagram Reels \(year)", tag: .instagram)
        async let risingTask1 = fetchDeezerViralPlaylistArtists(query: qRising1, tag: .indieUnderground)
        async let risingTask2 = fetchDeezerViralPlaylistArtists(query: qRising2, tag: .indieUnderground)
        async let risingTask3 = fetchDeezerViralPlaylistArtists(query: qRising3, tag: .indieUnderground)
        async let appleUSTask = fetchAppleTopSongsArtists(country: "us", limit: 100)
        async let appleAltTask = fetchAppleTopSongsArtists(country: altCountry, limit: 50)
        async let deezerChartTask = fetchDeezerTopChartArtists()

        var rawDiscoveries: [RawDiscoveredCandidate] = []
        rawDiscoveries.append(contentsOf: await tiktokTask1)
        rawDiscoveries.append(contentsOf: await tiktokTask2)
        rawDiscoveries.append(contentsOf: await reelsTask1)
        rawDiscoveries.append(contentsOf: await risingTask1)
        rawDiscoveries.append(contentsOf: await risingTask2)
        rawDiscoveries.append(contentsOf: await risingTask3)
        rawDiscoveries.append(contentsOf: await appleUSTask)
        rawDiscoveries.append(contentsOf: await appleAltTask)
        rawDiscoveries.append(contentsOf: await deezerChartTask)

        if Task.isCancelled {
            await MainActor.run { self.isRefreshing = false }
            return 0
        }

        let cleanedExisting = existingSnapshot.filter { !Self.shouldPrunePersistedArtist($0) }
        let existingByKey: [String: DiscoveredArtistRecord] = Dictionary(
            cleanedExisting.map { ($0.normalizedKey, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let previouslyKnownKeys = Set(existingByKey.keys)

        var mergedByKey: [String: DiscoveredArtistRecord] = existingByKey
        var orderedKeys: [String] = []
        var newDiscoveryCount = 0

        for cand in rawDiscoveries {
            let splitNames = ArtistDatabase.splitAndCanonicalize(cand.artistName)
            for singleRaw in splitNames {
                let canonical = ArtistDatabase.canonicalizeSingle(singleRaw)
                let key = ArtistDatabase.normalizeLookupKey(canonical)
                guard !key.isEmpty,
                      key.count >= 2,
                      !ArtistDatabase.isUnknownArtistPlaceholder(canonical),
                      !ArtistDatabase.isJunkArtistString(canonical),
                      !ArtistDatabase.looksLikeUploaderChannel(canonical) else {
                    continue
                }

                if var existing = mergedByKey[key] {
                    if !existing.trendSources.contains(cand.source) {
                        existing.trendSources.append(cand.source)
                    }
                    if (existing.viralTrackTitle?.isEmpty ?? true), let vt = cand.trackTitle {
                        existing.viralTrackTitle = vt
                    }
                    if existing.imageURLString == nil, let img = cand.imageURLString {
                        existing.imageURLString = img
                    }
                    if existing.iTunesArtistID == nil, let aid = cand.iTunesArtistID {
                        existing.iTunesArtistID = aid
                    }
                    if existing.deezerArtistID == nil, let did = cand.deezerArtistID {
                        existing.deezerArtistID = did
                    }
                    existing.lastSeenTrendingAt = .now
                    mergedByKey[key] = existing
                } else {
                    let isNewArtist = !ArtistDatabase.isInStaticCatalog(canonical)
                    let record = DiscoveredArtistRecord(
                        normalizedKey: key,
                        canonicalName: canonical,
                        genre: ArtistDatabase.genre(forArtist: canonical) ?? "Pop & Viral",
                        trendSources: [cand.source],
                        viralTrackTitle: cand.trackTitle,
                        imageURLString: cand.imageURLString,
                        iTunesArtistID: cand.iTunesArtistID,
                        deezerArtistID: cand.deezerArtistID,
                        discoveredAt: .now,
                        lastSeenTrendingAt: .now,
                        isNewSinceStaticCatalog: isNewArtist
                    )
                    mergedByKey[key] = record
                    if !previouslyKnownKeys.contains(key) {
                        newDiscoveryCount += 1
                    }
                }
                if !orderedKeys.contains(key) {
                    orderedKeys.append(key)
                }
            }
        }

        // Prioritize new emerging artists and entries missing artwork/IDs for quick metadata hydration
        let hydrationTargets = orderedKeys
            .compactMap { mergedByKey[$0] }
            .filter { $0.imageURLString == nil || $0.iTunesArtistID == nil }
            .sorted { lhs, rhs in
                if lhs.isNewSinceStaticCatalog != rhs.isNewSinceStaticCatalog {
                    return lhs.isNewSinceStaticCatalog
                }
                return lhs.trendSources.count > rhs.trendSources.count
            }
            .prefix(60)

        await withTaskGroup(of: (key: String, genre: String?, imageURL: String?, iTunesID: Int?, deezerID: Int?).self) { group in
            for item in hydrationTargets {
                group.addTask {
                    let enriched = await Self.fetchQuickArtistMetadata(
                        name: item.canonicalName,
                        needsImage: item.imageURLString == nil,
                        needsITunes: item.iTunesArtistID == nil
                    )
                    return (item.normalizedKey, enriched.genre, enriched.imageURL, enriched.iTunesID, enriched.deezerID)
                }
            }
            for await patch in group {
                guard var rec = mergedByKey[patch.key] else { continue }
                if let g = patch.genre, !g.isEmpty { rec.genre = g }
                if let img = patch.imageURL, rec.imageURLString == nil { rec.imageURLString = img }
                if let iid = patch.iTunesID, rec.iTunesArtistID == nil { rec.iTunesArtistID = iid }
                if let did = patch.deezerID, rec.deezerArtistID == nil { rec.deezerArtistID = did }
                mergedByKey[patch.key] = rec
            }
        }

        let sortedFinal = mergedByKey.values.sorted { lhs, rhs in
            if lhs.isNewSinceStaticCatalog != rhs.isNewSinceStaticCatalog {
                return lhs.isNewSinceStaticCatalog
            }
            if lhs.lastSeenTrendingAt != rhs.lastSeenTrendingAt {
                return lhs.lastSeenTrendingAt > rhs.lastSeenTrendingAt
            }
            if lhs.trendSources.count != rhs.trendSources.count {
                return lhs.trendSources.count > rhs.trendSources.count
            }
            return lhs.canonicalName.localizedCaseInsensitiveCompare(rhs.canonicalName) == .orderedAscending
        }

        await MainActor.run {
            self.artists = Array(sortedFinal.prefix(2500))
            var imgAdditions: [String: String] = [:]
            for rec in self.artists {
                if let img = rec.imageURLString, !img.isEmpty {
                    imgAdditions[rec.normalizedKey] = img
                }
            }
            self.mergeArtistImageURLs(imgAdditions, overwriteExisting: false)
            self.artistPhotoVersion &+= 1
            self.lastRefreshedAt = .now
            self.isRefreshing = false
            self.lastStatusMessage = newDiscoveryCount > 0
                ? "Added \(newDiscoveryCount) new \(newDiscoveryCount == 1 ? "artist" : "artists") (big charts & indie/rising)"
                : "Artist database refreshed (\(ArtistDatabase.totalCatalogCount) total artists)"
            self.saveToDisk()
            self.registerDiscoveredIntoDatabase()
            self.scheduleDailyMidnightRefresh()
        }

        return newDiscoveryCount
    }

    private func registerDiscoveredIntoDatabase() {
        let entries = artists.map { rec in
            ArtistCatalogEntry(
                canonicalName: rec.canonicalName,
                genre: rec.genre,
                aliases: [],
                requiresSeparatedContext: rec.canonicalName.count <= 4
            )
        }
        ArtistDatabase.registerDynamicArtists(entries)
    }

    // MARK: - Apple Music-Style Artist Profile & Releases

    func loadArtistProfile(
        artistName: String,
        seedITunesID: Int? = nil,
        seedDeezerID: Int? = nil,
        seedImageURL: URL? = nil
    ) async -> ArtistProfileBundle? {
        let cachedRec: DiscoveredArtistRecord? = await MainActor.run {
            self.record(forArtistName: artistName)
        }
        let queryName = cachedRec?.canonicalName ?? ArtistDatabase.canonicalizeSingle(artistName)

        async let iTunesArtTask = Self.fetchITunesArtistInfo(name: queryName, knownID: seedITunesID ?? cachedRec?.iTunesArtistID)
        async let deezerArtTask = Self.fetchDeezerArtistInfo(name: queryName, knownID: seedDeezerID ?? cachedRec?.deezerArtistID)

        let itArtist = await iTunesArtTask
        let dzArtist = await deezerArtTask

        let resolvedITunesID = itArtist.artistId ?? seedITunesID ?? cachedRec?.iTunesArtistID
        let resolvedDeezerID = dzArtist.id ?? seedDeezerID ?? cachedRec?.deezerArtistID

        async let albumsTask = Self.fetchITunesArtistReleases(artistId: resolvedITunesID, fallbackName: queryName)
        async let iTunesSongsTask = Self.fetchITunesArtistTopSongs(artistId: resolvedITunesID, fallbackName: queryName)
        async let musicVideosTask = Self.fetchITunesArtistMusicVideos(artistId: resolvedITunesID)
        async let dzTopTask = Self.fetchDeezerArtistTopTracks(deezerId: resolvedDeezerID)
        async let dzRelatedTask = Self.fetchDeezerSimilarArtists(deezerId: resolvedDeezerID)
        async let dzReleasesTask = OfficialCatalogSearch.deezerReleases(ofArtist: resolvedDeezerID, named: dzArtist.name ?? queryName)

        let allReleases = OfficialCatalogSearch.mergeArtistReleases(apple: await albumsTask, deezer: await dzReleasesTask)
        let iTunesSongs = await iTunesSongsTask
        let musicVideos = await musicVideosTask
        let dzTopSongs = await dzTopTask
        let similarArtists = await dzRelatedTask

        let canonical = itArtist.name ?? dzArtist.name ?? queryName
        let genre = itArtist.genre ?? cachedRec?.genre ?? ArtistDatabase.genre(forArtist: canonical)
        let heroURL = dzArtist.imageURL ?? seedImageURL ?? cachedRec?.imageURL ?? allReleases.first?.artworkURL

        let topSongs = Self.mergeTopSongs(deezerSongs: dzTopSongs, iTunesSongs: iTunesSongs, defaultArtist: canonical)
        let albums = allReleases.filter { !$0.isSingleOrEP }
        let singlesAndEPs = allReleases.filter { $0.isSingleOrEP }
        let latestRelease = allReleases.first

        let hasRemoteCatalogData = itArtist.name != nil
            || dzArtist.name != nil
            || dzArtist.imageURL != nil
            || !allReleases.isEmpty
            || !topSongs.isEmpty
            || !musicVideos.isEmpty
            || !similarArtists.isEmpty

        if !hasRemoteCatalogData {
            let hasLocalOfflineTracks: Bool = await MainActor.run {
                let targetCanonical = ArtistDatabase.canonicalizeSingle(canonical)
                let targetKey = ArtistDatabase.normalizeLookupKey(targetCanonical)
                guard !targetKey.isEmpty else { return false }
                let mm = MediaManager.shared
                let wrapped = ListeningWrappedService.shared
                return mm.items.contains { item in
                    let assessment = wrapped.assessItem(item, metadataByPath: mm.customMetadataByPath)
                    let itemKey = ArtistDatabase.normalizeLookupKey(ArtistDatabase.canonicalizeSingle(assessment.artist))
                    return itemKey == targetKey
                }
            }
            guard hasLocalOfflineTracks else {
                return nil
            }
        }

        // Cache enriched IDs & artwork locally if this artist is in our trending catalog
        if var rec = cachedRec {
            if rec.iTunesArtistID == nil { rec.iTunesArtistID = resolvedITunesID }
            if rec.deezerArtistID == nil { rec.deezerArtistID = resolvedDeezerID }
            if rec.imageURLString == nil, let heroURL { rec.imageURLString = heroURL.absoluteString }
            if let g = genre, !g.isEmpty { rec.genre = g }
            let updatedRec = rec
            await MainActor.run {
                if let idx = self.artists.firstIndex(where: { $0.normalizedKey == updatedRec.normalizedKey }) {
                    self.artists[idx] = updatedRec
                    if let img = updatedRec.imageURLString, !img.isEmpty {
                        self.mergeArtistImageURLs([updatedRec.normalizedKey: img], overwriteExisting: false)
                    }
                    self.saveToDisk()
                }
            }
        }

        return ArtistProfileBundle(
            canonicalName: canonical,
            genre: genre,
            heroImageURL: heroURL,
            fanCount: dzArtist.fanCount,
            appleMusicURL: itArtist.linkURL,
            iTunesArtistID: resolvedITunesID,
            deezerArtistID: resolvedDeezerID,
            trendSources: cachedRec?.trendSources ?? [],
            discoveredAt: cachedRec?.discoveredAt,
            latestRelease: latestRelease,
            topSongs: topSongs,
            albums: albums,
            singlesAndEPs: singlesAndEPs,
            musicVideos: musicVideos,
            similarArtists: similarArtists
        )
    }

    /// The tracklist of a release, from whichever source has it.
    func fetchReleaseTracks(for release: ArtistReleaseItem) async -> [ArtistReleaseTrackItem] {
        if OfficialCatalogSearch.deezerAlbumID(of: release) == nil {
            let tracks = await fetchAppleReleaseTracks(collectionId: release.collectionId)
            if !tracks.isEmpty { return tracks }
        }
        return await OfficialCatalogSearch.tracks(for: release)
    }

    private func fetchAppleReleaseTracks(collectionId: Int) async -> [ArtistReleaseTrackItem] {
        guard let url = URL(string: "https://itunes.apple.com/lookup?id=\(collectionId)&entity=song&limit=200"),
              let dict = await Self.getJSON(url: url) as? [String: Any],
              let results = dict["results"] as? [[String: Any]] else {
            return []
        }

        return results.compactMap { row in
            guard (row["wrapperType"] as? String) == "track",
                  let title = row["trackName"] as? String else {
                return nil
            }
            if let kind = (row["kind"] as? String)?.lowercased(),
               !kind.isEmpty,
               kind != "song" {
                return nil
            }
            let artist = (row["artistName"] as? String) ?? ""
            let discNum = (row["discNumber"] as? Int) ?? 1
            let trackNum = (row["trackNumber"] as? Int) ?? 0
            let dur = Self.validITunesMillisDuration(from: row["trackTimeMillis"])
            return ArtistReleaseTrackItem(
                discNumber: discNum,
                trackNumber: trackNum,
                title: title,
                artistName: artist,
                durationSeconds: dur
            )
        }
        .sorted { lhs, rhs in
            if lhs.discNumber != rhs.discNumber {
                return lhs.discNumber < rhs.discNumber
            }
            return lhs.trackNumber < rhs.trackNumber
        }
    }

    // MARK: - Play & Save Offline Helpers

    /// Parses iTunes `trackTimeMillis` into valid seconds, rejecting 0/negative/sub-10s bogus values.
    nonisolated static func validITunesMillisDuration(from raw: Any?) -> Double? {
        guard let ms = (raw as? NSNumber)?.doubleValue, ms.isFinite, ms > 10_000 else { return nil }
        return ms / 1000.0
    }

    /// Parses Deezer `duration` into valid full-track seconds, rejecting `<= 0` and 30s preview-only tracks
    /// (`readable == false` with `duration == 30`).
    nonisolated static func validDeezerDuration(from row: [String: Any]) -> Double? {
        guard let rawDur = (row["duration"] as? NSNumber)?.doubleValue,
              rawDur.isFinite, rawDur > 0 else {
            return nil
        }
        let isReadable = (row["readable"] as? Bool) ?? true
        if !isReadable && abs(rawDur - 30.0) < 1.0 {
            return nil
        }
        return rawDur
    }

    /// Returns `expected` only when it represents a trustworthy full-track duration (> 45s),
    /// filtering out 30-second store preview clip lengths so they never cause YouTube stream matching
    /// to reject full-length official tracks or prefer 30-second clips/Shorts.
    nonisolated static func trustworthyExpectedTrackDuration(_ expected: Double?) -> Double? {
        guard let expected, expected.isFinite, expected > 45 else { return nil }
        return expected
    }

    /// Picks the best YouTube hit for a song, combining full title/artist relevance scoring with
    /// duration-fit scoring so neither wrong songs nor 25-minute padded uploads / 30s clips can win.
    nonisolated static func pickBestYouTubeHit(
        _ hits: [(videoID: String, title: String, artist: String, durationSeconds: Double?)],
        title: String,
        artist: String,
        expectedDurationSeconds: Double?
    ) -> (videoID: String, title: String, artist: String, durationSeconds: Double?)? {
        guard !hits.isEmpty else { return nil }
        let ranked = PlaySongIntent.rankSearchHits(hits, parsedTitle: title, parsedArtist: artist)
        guard let expected = trustworthyExpectedTrackDuration(expectedDurationSeconds) else {
            return ranked.first
        }
        let hasFullLength = expected >= 90
        return ranked.enumerated().max { lhs, rhs in
            let lRelevance = PlaySongIntent.scoreSearchHit(
                lhs.element,
                parsedTitle: title,
                parsedArtist: artist,
                hasFullLengthCandidate: hasFullLength
            )
            let rRelevance = PlaySongIntent.scoreSearchHit(
                rhs.element,
                parsedTitle: title,
                parsedArtist: artist,
                hasFullLengthCandidate: hasFullLength
            )
            let lScore = lRelevance + durationFitScore(hitDuration: lhs.element.durationSeconds, expected: expected) - (lhs.offset * 2)
            let rScore = rRelevance + durationFitScore(hitDuration: rhs.element.durationSeconds, expected: expected) - (rhs.offset * 2)
            return lScore < rScore
        }?.element
    }

    private nonisolated static func durationFitScore(hitDuration: Double?, expected: Double) -> Int {
        guard let d = hitDuration, d > 10 else { return 0 }
        if d <= 35 && expected >= 60 { return -220 }
        let diff = abs(d - expected)
        if diff <= 15 { return 100 }
        if diff <= 40 { return 65 }
        if diff <= 90 { return 20 }
        // Heavily penalize padded/silent uploads (e.g. 25 min video for a 12m40s song) or truncated clips.
        if d > expected * 1.45 || d > expected + 120 { return -180 }
        if d < expected * 0.65 { return -160 }
        return -40
    }

    /// Short-lived in-memory cache of pre-resolved streams for top Lookup/Artist/Album/Genre songs
    /// so tapping a song starts streaming in ~200ms without waiting for YouTube search + InnerTube resolution.
    private static let prewarmTTLSeconds: TimeInterval = 3 * 3600
    @ObservationIgnored private var prewarmedStreamsByTrackKey: [String: (result: YouTubeResolvedResult, at: Date, pathGen: UInt64)] = [:]
    @ObservationIgnored private var prewarmTask: Task<Void, Never>?

    private struct TrackUploadLRUEntry: Codable, Sendable {
        let videoID: String
        let durationSeconds: Double?
        var lastUsedAt: TimeInterval
    }

    private static let trackUploadLRUDefaultsKey = "musicplayer.trending.trackUploadLRU.v1"
    private static let trackUploadLRUCapacity = 500
    @ObservationIgnored private var trackUploadLRU: [String: TrackUploadLRUEntry] = {
        guard let data = UserDefaults.standard.data(forKey: "musicplayer.trending.trackUploadLRU.v1"),
              let decoded = try? JSONDecoder().decode([String: TrackUploadLRUEntry].self, from: data) else {
            return [:]
        }
        return decoded
    }()

    @MainActor
    private func cachedUploadFromLRU(key: String, expectedDurationSeconds: Double?) -> (videoID: String, durationSeconds: Double?)? {
        guard var entry = trackUploadLRU[key] else { return nil }
        if Self.isWrongLength(entry.durationSeconds, expected: expectedDurationSeconds) {
            return nil
        }
        entry.lastUsedAt = Date().timeIntervalSince1970
        trackUploadLRU[key] = entry
        return (entry.videoID, entry.durationSeconds)
    }

    @MainActor
    private func storeUploadInLRU(key: String, videoID: String, durationSeconds: Double?) {
        guard !key.isEmpty, !videoID.isEmpty else { return }
        trackUploadLRU[key] = TrackUploadLRUEntry(
            videoID: videoID,
            durationSeconds: durationSeconds,
            lastUsedAt: Date().timeIntervalSince1970
        )
        if trackUploadLRU.count > Self.trackUploadLRUCapacity {
            let overflow = trackUploadLRU.count - Self.trackUploadLRUCapacity
            let oldestKeys = trackUploadLRU.sorted { $0.value.lastUsedAt < $1.value.lastUsedAt }.prefix(overflow).map(\.key)
            for k in oldestKeys {
                trackUploadLRU.removeValue(forKey: k)
            }
        }
        if let encoded = try? JSONEncoder().encode(trackUploadLRU) {
            UserDefaults.standard.set(encoded, forKey: Self.trackUploadLRUDefaultsKey)
        }
    }

    private static func prewarmKey(title: String, artist: String) -> String {
        "\(ArtistDatabase.normalizeLookupKey(title))|\(ArtistDatabase.normalizeLookupKey(artist))"
    }

    /// Speculatively pre-resolves metadata + signed stream URLs (~2 KB JSON each, zero audio bytes downloaded to disk)
    /// for the top visible tracks concurrently (max 2 in flight) so tapping them feels instant on 5G & Wi-Fi.
    /// Automatically skipped on Low Data Mode or Low Power Mode.
    @MainActor
    func prewarmTopTracks(_ tracks: [(title: String, artist: String, durationSeconds: Double?)]) {
        guard !tracks.isEmpty,
              !NetworkStatus.shared.isConstrained,
              !ProcessInfo.processInfo.isLowPowerModeEnabled else {
            return
        }
        prewarmTask?.cancel()
        let candidates = Array(tracks.prefix(4))
        let currentGen = NetworkStatus.shared.pathGeneration
        prewarmTask = Task(priority: .utility) { [weak self] in
            // Tiny debounce so rapid typing doesn't launch wasted lookups.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self else { return }

            var workItems: [(index: Int, key: String, title: String, artist: String, durationSeconds: Double?)] = []
            for (index, track) in candidates.enumerated() {
                let key = Self.prewarmKey(title: track.title, artist: track.artist)
                if let existing = self.prewarmedStreamsByTrackKey[key],
                   existing.pathGen == currentGen,
                   Date().timeIntervalSince(existing.at) < Self.prewarmTTLSeconds {
                    let minRemaining = YouTubeStreamResolver.requiredRemainingSeconds(forDuration: existing.result.durationSeconds)
                    if existing.result.streams.contains(where: { YouTubeStreamResolver.isStreamURLUnexpired($0.url, minRemainingSeconds: minRemaining) }) {
                        continue
                    }
                }
                // Skip if already downloaded offline (already 0ms).
                let alreadyLocal = MediaManager.shared.findVerifiedLocalMatch(
                    title: track.title,
                    artist: track.artist,
                    expectedDuration: Self.trustworthyExpectedTrackDuration(track.durationSeconds)
                ) != nil
                if alreadyLocal { continue }
                workItems.append((index, key, track.title, track.artist, track.durationSeconds))
            }
            guard !workItems.isEmpty else { return }

            let maxConcurrent = 2
            await withTaskGroup(of: (Int, String, YouTubeResolvedResult?).self) { group in
                var nextItem = 0
                let initialCount = min(maxConcurrent, workItems.count)
                while nextItem < initialCount {
                    let item = workItems[nextItem]
                    nextItem += 1
                    group.addTask { @MainActor [weak self] in
                        guard let self, !Task.isCancelled else { return (item.index, item.key, nil) }
                        let resolved = await self.resolveFastTrackStream(
                            title: item.title,
                            artist: item.artist,
                            isVideo: false,
                            expectedDurationSeconds: item.durationSeconds
                        )
                        return (item.index, item.key, resolved)
                    }
                }

                for await (index, key, resolved) in group {
                    if !Task.isCancelled, let resolved {
                        self.prewarmedStreamsByTrackKey[key] = (resolved, Date(), NetworkStatus.shared.pathGeneration)
                        if index == 0,
                           let first = DiscoverQueueService.prioritizedPlayableStreams(from: resolved.streams, preferVideo: false).first,
                           !first.isHLS {
                            await LocalMediaCacheProxy.prepareOpening(
                                of: first.url,
                                headers: first.customHeaders,
                                bytes: JamSongs.openingBytes
                            )
                        }
                        if self.prewarmedStreamsByTrackKey.count > 24 {
                            let oldest = self.prewarmedStreamsByTrackKey.min(by: { $0.value.at < $1.value.at })?.key
                            if let oldest { self.prewarmedStreamsByTrackKey.removeValue(forKey: oldest) }
                        }
                    }
                    if nextItem < workItems.count, !Task.isCancelled {
                        let item = workItems[nextItem]
                        nextItem += 1
                        group.addTask { @MainActor [weak self] in
                            guard let self, !Task.isCancelled else { return (item.index, item.key, nil) }
                            let resolved = await self.resolveFastTrackStream(
                                title: item.title,
                                artist: item.artist,
                                isVideo: false,
                                expectedDurationSeconds: item.durationSeconds
                            )
                            return (item.index, item.key, resolved)
                        }
                    }
                }
            }
        }
    }

    /// A prewarmed stream address that is still good on this network, left in place for a later tap.
    @MainActor
    private func freshPrewarmedStream(title: String, artist: String) -> YouTubeResolvedResult? {
        let key = Self.prewarmKey(title: title, artist: artist)
        guard let cached = prewarmedStreamsByTrackKey[key],
              cached.pathGen == NetworkStatus.shared.pathGeneration,
              Date().timeIntervalSince(cached.at) < Self.prewarmTTLSeconds,
              !cached.result.streams.isEmpty else {
            return nil
        }
        let minRemaining = YouTubeStreamResolver.requiredRemainingSeconds(forDuration: cached.result.durationSeconds)
        guard cached.result.streams.allSatisfy({ YouTubeStreamResolver.isStreamURLUnexpired($0.url, minRemainingSeconds: minRemaining) }) else {
            return nil
        }
        return cached.result
    }

    /// Runs both lookups at once and returns as soon as the official one has a match, calling the search off. The
    /// search's answer is waited for only when there's no official match.
    nonisolated static func officialFirst<Official: Sendable, Hits: Sendable>(
        official: @escaping @Sendable () async -> Official?,
        search: @escaping @Sendable () async -> Hits
    ) async -> (official: Official?, hits: Hits?) {
        async let officialTask = official()
        async let searchTask = search()
        if let match = await officialTask { return (match, nil) }
        return (nil, await searchTask)
    }

    /// Whether an official upload is too long or too short to be the song that was asked for.
    nonisolated static func isWrongLength(_ found: Double?, expected: Double?) -> Bool {
        guard let expected, let found, found > 10 else { return false }
        return found > expected * 1.45 || found > expected + 120 || found < expected * 0.65
    }

    /// The YouTube upload that a tap on a song plays, found via persistent LRU or Official Audio lookup + YouTube search in parallel.
    @MainActor
    func findAudioUpload(
        title: String,
        artist: String,
        expectedDurationSeconds: Double?
    ) async -> (videoID: String, durationSeconds: Double?)? {
        let safeExpectedDuration = Self.trustworthyExpectedTrackDuration(expectedDurationSeconds)
        let lruKey = Self.prewarmKey(title: title, artist: artist)
        if let cached = cachedUploadFromLRU(key: lruKey, expectedDurationSeconds: safeExpectedDuration) {
            return cached
        }
        let (official, ytHits) = await Self.officialFirst(
            official: { () -> (videoID: String, durationSeconds: Double?)? in
                guard AppSettings.prefersOfficialAudio,
                      let hit = await PlaylistURLImporter.findOfficialAudio(
                          title: title,
                          artist: artist,
                          expectedDurationSeconds: safeExpectedDuration
                      ),
                      !Self.isWrongLength(hit.durationSeconds, expected: safeExpectedDuration) else { return nil }
                return hit
            },
            search: {
                await PlaylistURLImporter.searchYouTubeTracks(query: "\(artist) \(title) official audio", limit: 8)
            }
        )

        var chosenVideoID = official?.videoID
        var chosenDuration = official?.durationSeconds
        if chosenVideoID == nil,
           let best = Self.pickBestYouTubeHit(ytHits ?? [], title: title, artist: artist, expectedDurationSeconds: safeExpectedDuration) {
            chosenVideoID = best.videoID
            chosenDuration = best.durationSeconds
        }
        if chosenVideoID == nil {
            let fallbackHits = await PlaylistURLImporter.searchYouTubeTracks(query: "\(artist) \(title)", limit: 8)
            if let best = Self.pickBestYouTubeHit(fallbackHits, title: title, artist: artist, expectedDurationSeconds: safeExpectedDuration) {
                chosenVideoID = best.videoID
                chosenDuration = best.durationSeconds
            }
        }
        if let chosenVideoID {
            storeUploadInLRU(key: lruKey, videoID: chosenVideoID, durationSeconds: chosenDuration)
            return (chosenVideoID, chosenDuration)
        }
        return nil
    }

    /// Resolves a track as fast as possible by running Official Audio lookup and YouTube search in parallel.
    @MainActor
    private func resolveFastTrackStream(
        title: String,
        artist: String,
        isVideo: Bool,
        expectedDurationSeconds: Double?
    ) async -> YouTubeResolvedResult? {
        if !isVideo {
            if let upload = await findAudioUpload(title: title, artist: artist, expectedDurationSeconds: expectedDurationSeconds),
               let watchURL = URL(string: "https://www.youtube.com/watch?v=\(upload.videoID)") {
                let resolved = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                    for: watchURL,
                    videoID: upload.videoID,
                    titleHint: title,
                    authorHint: artist,
                    durationHint: upload.durationSeconds ?? Self.trustworthyExpectedTrackDuration(expectedDurationSeconds),
                    interactiveFast: true,
                    preferAudio: true
                )
                if let resolved, !resolved.streams.isEmpty {
                    return resolved
                }
            }
            return nil
        }

        let safeExpectedDuration = Self.trustworthyExpectedTrackDuration(expectedDurationSeconds)
        let query = "\(artist) \(title) official music video"
        let hits = await PlaylistURLImporter.searchYouTubeTracks(query: query, limit: 8)
        if let best = Self.pickBestYouTubeHit(hits, title: title, artist: artist, expectedDurationSeconds: safeExpectedDuration),
           let watchURL = URL(string: "https://www.youtube.com/watch?v=\(best.videoID)") {
            let resolved = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                for: watchURL,
                videoID: best.videoID,
                titleHint: title,
                authorHint: artist,
                durationHint: best.durationSeconds ?? safeExpectedDuration,
                interactiveFast: true,
                preferAudio: false
            )
            if let resolved, !resolved.streams.isEmpty {
                return resolved
            }
        }
        return nil
    }

    @MainActor
    func playArtistTrackAdFree(
        title: String,
        artist: String,
        isVideo: Bool = false,
        artworkURL: URL? = nil,
        expectedDurationSeconds: Double? = nil,
        fromDiscoverQueue: Bool = false,
        exactUpload: LookupOtherUpload? = nil,
        otherSavedVersions: Set<String> = [],
        allowDuringInterruption: Bool = false,
        stagePendingPlaceholder: Bool = true,
        onTerminalFailure: (@MainActor () -> Bool)? = nil
    ) async -> Bool {
        let requestKey = "\(ArtistDatabase.normalizeLookupKey(title))|\(ArtistDatabase.normalizeLookupKey(artist))|\(isVideo)|\(exactUpload?.id ?? "")"
        // Ignore duplicate rapid taps on the exact same song while it is already resolving/starting.
        if !fromDiscoverQueue && activePlayRequestKey == requestKey {
            return true
        }
        activePlayRequestGeneration &+= 1
        let myGeneration = activePlayRequestGeneration
        activePlayRequestKey = requestKey
        if !fromDiscoverQueue && stagePendingPlaceholder {
            MediaManager.shared.preparePendingRemoteTrack(
                title: title,
                artist: artist,
                artworkURL: artworkURL,
                durationSeconds: expectedDurationSeconds,
                userInitiated: true
            )
        }
        let initialPlaybackGen = MediaManager.shared.playbackIntentGeneration
        defer {
            if activePlayRequestGeneration == myGeneration {
                activePlayRequestKey = nil
            }
        }

        var found: YouTubeResolvedResult?
        let cacheKey = Self.prewarmKey(title: title, artist: artist)
        if let exactUpload {
            found = await LookupOtherResultsService.resolveStreams(for: exactUpload)
        } else if !isVideo, let cached = prewarmedStreamsByTrackKey[cacheKey] {
            let minRemaining = YouTubeStreamResolver.requiredRemainingSeconds(
                forDuration: cached.result.durationSeconds ?? expectedDurationSeconds
            )
            if cached.pathGen == NetworkStatus.shared.pathGeneration,
               Date().timeIntervalSince(cached.at) < Self.prewarmTTLSeconds {
                let liveStreams = cached.result.streams.filter {
                    YouTubeStreamResolver.isStreamURLUnexpired($0.url, minRemainingSeconds: minRemaining)
                }
                if !liveStreams.isEmpty {
                    found = YouTubeResolvedResult(
                        videoID: cached.result.videoID,
                        title: cached.result.title,
                        author: cached.result.author,
                        durationSeconds: cached.result.durationSeconds,
                        streams: liveStreams,
                        errorReason: cached.result.errorReason,
                        shortDescription: cached.result.shortDescription,
                        channelID: cached.result.channelID
                    )
                } else {
                    prewarmedStreamsByTrackKey.removeValue(forKey: cacheKey)
                }
            } else {
                prewarmedStreamsByTrackKey.removeValue(forKey: cacheKey)
            }
        }
        if found == nil, exactUpload == nil {
            found = await resolveFastTrackStream(
                title: title,
                artist: artist,
                isVideo: isVideo,
                expectedDurationSeconds: expectedDurationSeconds
            )
        }
        // If another song was tapped, or playback intent changed / user paused / audio interrupted while resolving, abort cleanly.
        guard !Task.isCancelled,
              activePlayRequestGeneration == myGeneration,
              MediaManager.shared.playbackIntentGeneration == initialPlaybackGen,
              !MediaManager.shared.isUserPaused,
              (allowDuringInterruption || !MediaManager.shared.isAudioSessionInterrupted) else {
            return false
        }
        guard let resolved = found, !resolved.streams.isEmpty else {
            if stagePendingPlaceholder && MediaManager.shared.currentItem?.relativePath.contains("/pending/") == true {
                MediaManager.shared.clearPendingRemotePlaceholder()
            }
            MediaManager.shared.errorMessage = exactUpload.map {
                "This \($0.source.displayName) upload of \"\(title)\" can't be played right now."
            } ?? "Could not find an ad-free stream for \"\(title)\"."
            return false
        }

        let ordered = DiscoverQueueService.prioritizedPlayableStreams(from: resolved.streams, preferVideo: isVideo)
        guard let stream = ordered.first else {
            if stagePendingPlaceholder && MediaManager.shared.currentItem?.relativePath.contains("/pending/") == true {
                MediaManager.shared.clearPendingRemotePlaceholder()
            }
            return false
        }
        let fallbackCandidates = ordered.dropFirst().map {
            RemoteStreamCandidate(
                url: $0.url,
                headers: $0.customHeaders,
                isVideo: DiscoverQueueService.candidateIsVideo($0, preferVideo: isVideo)
            )
        }
        let resolvedVID = resolved.videoID
        // SoundCloud and Internet Archive uploads have no YouTube ID, so none may be attached to them.
        let sourceVideoID: String? = resolvedVID.isEmpty ? nil : resolvedVID
        let watchURL = resolvedVID.isEmpty ? nil : URL(string: "https://www.youtube.com/watch?v=\(resolvedVID)")
        let resolvedArtwork = artworkURL ?? (resolvedVID.isEmpty ? nil : URL(string: "https://i.ytimg.com/vi/\(resolvedVID)/hqdefault.jpg"))
        let safeExpectedDuration = Self.trustworthyExpectedTrackDuration(expectedDurationSeconds)
        let playbackDuration = resolved.durationSeconds ?? safeExpectedDuration
        MediaManager.shared.playRemoteStream(
            url: stream.url,
            title: title,
            artist: artist,
            headers: stream.customHeaders,
            isVideo: DiscoverQueueService.candidateIsVideo(stream, preferVideo: isVideo),
            sourceVideoID: sourceVideoID,
            artworkURL: resolvedArtwork,
            durationSeconds: playbackDuration,
            fromDiscoverQueue: fromDiscoverQueue,
            fallbackCandidates: fallbackCandidates,
            onRetryResolve: {
                if let exactUpload {
                    guard let fresh = await LookupOtherResultsService.resolveStreams(for: exactUpload, fresh: true) else { return nil }
                    return DiscoverQueueService.prioritizedPlayableStreams(from: fresh.streams, preferVideo: isVideo).map {
                        RemoteStreamCandidate(
                            url: $0.url,
                            headers: $0.customHeaders,
                            isVideo: DiscoverQueueService.candidateIsVideo($0, preferVideo: isVideo)
                        )
                    }
                }
                guard let watchURL,
                      let fresh = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                          for: watchURL,
                          videoID: resolvedVID,
                          titleHint: title,
                          authorHint: artist,
                          durationHint: playbackDuration,
                          bypassCache: true,
                          interactiveFast: true,
                          preferAudio: !isVideo,
                          preferAlternateClients: true
                      ) else { return nil }
                return DiscoverQueueService.prioritizedPlayableStreams(from: fresh.streams, preferVideo: isVideo).map {
                    RemoteStreamCandidate(
                        url: $0.url,
                        headers: $0.customHeaders,
                        isVideo: DiscoverQueueService.candidateIsVideo($0, preferVideo: isVideo)
                    )
                }
            },
            onTerminalFailure: onTerminalFailure
        )
        // Without a YouTube ID, Smart Storage would treat an automatic copy as the user's own file and never
        // clean it up, so SoundCloud and Internet Archive uploads are only saved when the user asks.
        guard sourceVideoID != nil else { return true }
        // Automatically cache the Lookup / Artist track in the background AFTER AVPlayer has a healthy head start
        // so the background download never competes with 5G initial playback buffering.
        // An exact upload counts as saved only when that same upload is saved, not a song with a similar name.
        func isSavedOffline() -> Bool {
            if let exactUpload { return LookupOtherResultsService.savedCopy(of: exactUpload) != nil }
            return MediaManager.shared.findVerifiedLocalMatch(
                title: title,
                artist: artist,
                expectedDuration: safeExpectedDuration,
                videoID: resolvedVID,
                excluding: otherSavedVersions
            ) != nil
        }
        let postPlayGen = MediaManager.shared.playbackIntentGeneration
        let expectedRemotePath = "__remote__/\(stream.url.absoluteString)"
        let alreadyOffline = isSavedOffline()
        if !alreadyOffline {
            let cacheMedia = DetectedBrowserMedia(
                url: stream.url,
                pairedAudioURL: stream.pairedAudioURL,
                isHLS: stream.isHLS,
                isAudio: stream.isAudio,
                title: title,
                author: artist,
                qualityLabel: stream.qualityLabel,
                referer: watchURL?.absoluteString,
                customHeaders: stream.customHeaders,
                durationSeconds: playbackDuration
            )
            let cacheFallbacks = Array(ordered.dropFirst())
            Task(priority: .utility) { @MainActor in
                if NetworkStatus.shared.isOnCellular {
                    await NetworkStatus.waitForPlaybackHeadStart()
                } else {
                    await NetworkStatus.waitUntilSongIsPlaying()
                }
                // Verify this track is still active before launching a full background download.
                guard self.activePlayRequestGeneration == myGeneration,
                      MediaManager.shared.playbackIntentGeneration == postPlayGen,
                      let activeItem = MediaManager.shared.currentItem,
                      (activeItem.relativePath == expectedRemotePath || MediaManager.shared.sourceVideoID(for: activeItem) == resolvedVID) else {
                    return
                }
                // The player is already downloading this song; let it finish and save that copy.
                if stream.isAudio, !stream.isHLS, stream.pairedAudioURL == nil {
                    await LocalMediaCacheProxy.waitForStreamedCopy(of: stream.url)
                }
                guard self.activePlayRequestGeneration == myGeneration,
                      MediaManager.shared.playbackIntentGeneration == postPlayGen else {
                    return
                }
                // Re-check offline & in-flight download status after the head-start delay so duplicate taps never re-cache.
                let nowOffline = isSavedOffline()
                guard !nowOffline,
                      !WebMediaDownloader.shared.isDownloadAlreadyActive(url: cacheMedia.url, videoID: resolvedVID, title: title) else {
                    return
                }
                WebMediaDownloader.shared.cacheMediaStream(
                    cacheMedia,
                    fallbackStreams: cacheFallbacks,
                    youTubeVideoID: resolvedVID,
                    isVerifiedCatalogMetadata: true
                )
            }
        }
        return true
    }

    /// Queues a Lookup / Artist / Album / Genre track to Play Next or Add to Queue (or saves to a playlist).
    /// Immediately shows the transparent HUD popup and caches in the background if not already offline.
    @MainActor
    func queueCatalogTrack(
        title: String,
        artist: String,
        playNext: Bool,
        downloader: WebMediaDownloader,
        expectedDurationSeconds: Double? = nil,
        exactUpload: LookupOtherUpload? = nil,
        otherSavedVersions: Set<String> = [],
        artworkURL: URL? = nil
    ) {
        let mm = MediaManager.shared
        let safeExpected = Self.trustworthyExpectedTrackDuration(expectedDurationSeconds)
        let savedMatch: MediaItem?
        if let exactUpload {
            savedMatch = LookupOtherResultsService.savedCopy(of: exactUpload)
        } else {
            savedMatch = mm.findVerifiedLocalMatch(
                title: title, artist: artist, expectedDuration: safeExpected, excluding: otherSavedVersions
            )
        }
        if let local = savedMatch {
            if playNext {
                mm.addToNextPlay(local)
            } else {
                mm.addToQueue(local)
            }
            return
        }

        if let exactUpload, exactUpload.source != .youtube {
            mm.statusMessage = playNext ? "Playing Next: \(title)" : "Added to Queue: \(title)"
            Task { @MainActor in
                if let saved = await downloadArtistTrackOffline(
                    title: title,
                    artist: artist,
                    downloader: downloader,
                    expectedDurationSeconds: safeExpected,
                    exactUpload: exactUpload
                ) {
                    if playNext {
                        mm.addToNextPlay(saved)
                    } else {
                        mm.addToQueue(saved)
                    }
                }
            }
            return
        }

        mm.addRemoteToQueue(
            title: title,
            artist: artist,
            videoID: exactUpload?.source == .youtube ? exactUpload?.uploadID : nil,
            artworkURLString: (artworkURL ?? exactUpload?.artworkURL)?.absoluteString,
            durationSeconds: safeExpected,
            isVideo: false,
            otherSavedVersions: otherSavedVersions,
            playNext: playNext
        )
    }

    /// Starts Discover Radio seeded directly from a Lookup / Artist / Album track.
    @MainActor
    func startRadioFromCatalogTrack(
        title: String,
        artist: String,
        artworkURL: URL?,
        durationSeconds: Double?,
        exactUpload: LookupOtherUpload? = nil
    ) async -> Bool {
        let mm = MediaManager.shared
        let safeDuration = Self.trustworthyExpectedTrackDuration(durationSeconds)
        let localMatch: MediaItem?
        if let exactUpload {
            localMatch = LookupOtherResultsService.savedCopy(of: exactUpload)
        } else {
            localMatch = mm.findVerifiedLocalMatch(
                title: title,
                artist: artist,
                expectedDuration: safeDuration
            )
        }
        if let localMatch {
            let started: Bool
            if mm.currentItem?.relativePath == localMatch.relativePath {
                if Date().timeIntervalSince(mm.lastPlaybackStartAt) >= 0.6, !mm.isPlaying {
                    mm.resume()
                }
                started = true
            } else {
                started = mm.play(localMatch)
            }
            if started {
                DiscoverQueueService.shared.switchToDiscoverQueue(playNextNow: false)
                DiscoverQueueService.shared.refreshIfNeeded(for: localMatch, force: true)
                mm.statusMessage = "Started Radio: \(title)"
            }
            return started
        }

        let requestKey = "\(ArtistDatabase.normalizeLookupKey(title))|\(ArtistDatabase.normalizeLookupKey(artist))|false|\(exactUpload?.id ?? "")"
        if activePlayRequestKey != requestKey {
            mm.preparePendingRemoteTrack(
                title: title,
                artist: artist,
                artworkURL: artworkURL,
                durationSeconds: durationSeconds,
                userInitiated: true
            )
        }
        let started = await playArtistTrackAdFree(
            title: title,
            artist: artist,
            isVideo: false,
            artworkURL: artworkURL,
            expectedDurationSeconds: durationSeconds,
            fromDiscoverQueue: true,
            exactUpload: exactUpload,
            onTerminalFailure: {
                guard !MediaManager.shared.isUserPaused else { return true }
                Task { @MainActor in
                    _ = await DiscoverQueueService.shared.playNextAutoDiscover(after: nil, forceAdvance: true)
                }
                return true
            }
        )
        if started, let current = mm.currentItem {
            DiscoverQueueService.shared.switchToDiscoverQueue(playNextNow: false)
            DiscoverQueueService.shared.refreshIfNeeded(for: current, force: true)
            mm.statusMessage = "Started Radio: \(title)"
        }
        return started
    }

    // MARK: - Tracked Album / Release Offline Save

    func releaseSaveState(for collectionId: Int) -> ReleaseOfflineSaveState? {
        activeReleaseSaves[collectionId]
    }

    @MainActor
    func cancelReleaseOfflineSave(collectionId: Int) {
        releaseSaveTasks[collectionId]?.cancel()
        releaseSaveTasks.removeValue(forKey: collectionId)
        activeReleaseSaves.removeValue(forKey: collectionId)
    }

    @MainActor
    func startReleaseOfflineSave(
        release: ArtistReleaseItem,
        tracks: [ArtistReleaseTrackItem],
        downloader: WebMediaDownloader
    ) {
        guard !tracks.isEmpty else { return }
        let collectionId = release.collectionId
        guard activeReleaseSaves[collectionId] == nil else { return }

        let mm = MediaManager.shared
        let playlistName = "\(release.artistName) - \(release.title)"

        let existingMatches: [MediaItem?] = tracks.map { tr in
            let trackArtist = tr.artistName.isEmpty ? release.artistName : tr.artistName
            return mm.findVerifiedLocalMatch(
                title: tr.title,
                artist: trackArtist,
                expectedDuration: Self.trustworthyExpectedTrackDuration(tr.durationSeconds)
            )
        }
        let missingCount = existingMatches.filter { $0 == nil }.count

        // Fast path when every track is already downloaded locally — works completely offline.
        if missingCount == 0 {
            let localPaths = existingMatches.compactMap { $0?.relativePath }
            if !localPaths.isEmpty {
                _ = mm.createPlaylist(name: playlistName, initialPaths: localPaths)
                mm.statusMessage = "Saved \(localPaths.count)/\(tracks.count) tracks to \"\(playlistName)\""
            }
            return
        }

        // Prevent creating orphaned empty playlists when offline.
        guard NetworkStatus.shared.isConnected else {
            mm.errorMessage = "You're offline. Connect to the internet to save \"\(release.title)\"."
            return
        }

        activeReleaseSaves[collectionId] = ReleaseOfflineSaveState(
            progressText: "Preparing \(tracks.count) tracks...",
            completedCount: 0,
            totalCount: tracks.count
        )

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var targetPlaylistID: UUID?
            var saved = 0
            var wasCancelled = false

            defer {
                self.activeReleaseSaves.removeValue(forKey: collectionId)
                self.releaseSaveTasks.removeValue(forKey: collectionId)
            }

            for (idx, tr) in tracks.enumerated() {
                if Task.isCancelled {
                    wasCancelled = true
                    break
                }
                let trackArtist = tr.artistName.isEmpty ? release.artistName : tr.artistName
                // Re-check local library so already-downloaded tracks are reused directly instead of re-downloaded.
                if let local = mm.findVerifiedLocalMatch(
                    title: tr.title,
                    artist: trackArtist,
                    expectedDuration: Self.trustworthyExpectedTrackDuration(tr.durationSeconds)
                ) {
                    self.activeReleaseSaves[collectionId] = ReleaseOfflineSaveState(
                        progressText: "Adding \(idx + 1)/\(tracks.count): \(tr.title)",
                        completedCount: saved,
                        totalCount: tracks.count
                    )
                    if let pid = targetPlaylistID,
                       let livePlaylist = mm.playlists.first(where: { $0.id == pid }) {
                        if !mm.playlistContains(local, in: livePlaylist) {
                            mm.add(local, to: livePlaylist)
                        }
                    } else {
                        targetPlaylistID = mm.createPlaylist(name: playlistName, initialPaths: [local.relativePath])?.id
                    }
                    saved += 1
                    continue
                }

                guard NetworkStatus.shared.isConnected else { break }

                self.activeReleaseSaves[collectionId] = ReleaseOfflineSaveState(
                    progressText: "Downloading \(idx + 1)/\(tracks.count): \(tr.title)",
                    completedCount: saved,
                    totalCount: tracks.count
                )

                let downloaded = await self.downloadArtistTrackOffline(
                    title: tr.title,
                    artist: trackArtist,
                    downloader: downloader,
                    targetPlaylistID: targetPlaylistID,
                    expectedDurationSeconds: tr.durationSeconds
                )
                if Task.isCancelled {
                    wasCancelled = true
                    if let downloaded {
                        if targetPlaylistID == nil {
                            targetPlaylistID = mm.createPlaylist(name: playlistName, initialPaths: [downloaded.relativePath])?.id
                        }
                        saved += 1
                    }
                    break
                }
                if let downloaded {
                    if targetPlaylistID == nil {
                        targetPlaylistID = mm.createPlaylist(name: playlistName, initialPaths: [downloaded.relativePath])?.id
                    }
                    saved += 1
                }
            }

            if wasCancelled {
                mm.statusMessage = saved > 0
                    ? "Cancelled — saved \(saved)/\(tracks.count) tracks to \"\(playlistName)\""
                    : "Cancelled saving \"\(release.title)\""
            } else if saved > 0 {
                mm.statusMessage = "Saved \(saved)/\(tracks.count) tracks to \"\(playlistName)\""
            } else {
                mm.errorMessage = "Could not save \"\(release.title)\" offline. Check your connection and try again."
            }
        }
        releaseSaveTasks[collectionId] = task
    }

    @MainActor
    func downloadArtistTrackOffline(
        title: String,
        artist: String,
        downloader: WebMediaDownloader,
        targetPlaylistID: UUID? = nil,
        expectedDurationSeconds: Double? = nil,
        exactUpload: LookupOtherUpload? = nil
    ) async -> MediaItem? {
        let safeExpected = Self.trustworthyExpectedTrackDuration(expectedDurationSeconds)
        var found: YouTubeResolvedResult?
        if let exactUpload {
            found = await LookupOtherResultsService.resolveStreams(for: exactUpload, interactive: false)
        } else {
            // Same upload a tap would play: the address already looked up for the top results when there is one,
            // otherwise both searches at once instead of one after the other.
            found = freshPrewarmedStream(title: title, artist: artist)
            if found == nil {
                found = await resolveFastTrackStream(
                    title: title,
                    artist: artist,
                    isVideo: false,
                    expectedDurationSeconds: safeExpected
                )
            }
        }
        if found?.streams.isEmpty ?? true, exactUpload == nil {
            let hits = await PlaylistURLImporter.searchYouTubeTracks(query: "\(artist) \(title)", limit: 8)
            if let best = Self.pickBestYouTubeHit(hits, title: title, artist: artist, expectedDurationSeconds: safeExpected),
               let watchURL = URL(string: "https://www.youtube.com/watch?v=\(best.videoID)") {
                found = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                    for: watchURL,
                    videoID: best.videoID,
                    titleHint: title,
                    authorHint: artist,
                    durationHint: best.durationSeconds ?? safeExpected
                )
            }
        }
        guard let resolved = found, !resolved.streams.isEmpty else {
            MediaManager.shared.errorMessage = "Could not download \"\(title)\"."
            return nil
        }

        let audioOnlyPreferred = AppSettings.shouldCacheAudioOnly(isOnCellular: NetworkStatus.shared.isOnCellular)
        let audioOnly = resolved.streams.filter { $0.isAudio }
        let videoDirect = resolved.streams.filter { !$0.isHLS && !$0.isAudio }
        // Segmented streams go last: some songs have nothing else, and they used to fail here.
        let segmented = resolved.streams.filter { $0.isHLS && !$0.isAudio }
        let ordered = audioOnly + videoDirect + segmented
        guard let primary = ordered.first else { return nil }

        let sourceVideoID: String? = resolved.videoID.isEmpty ? nil : resolved.videoID
        let resolvedDur = (resolved.durationSeconds ?? 0) > 10 ? resolved.durationSeconds : nil
        let media = DetectedBrowserMedia(
            url: primary.url,
            pairedAudioURL: primary.pairedAudioURL,
            isHLS: primary.isHLS,
            isAudio: primary.isAudio,
            title: title,
            author: artist,
            qualityLabel: primary.qualityLabel,
            referer: primary.referer,
            customHeaders: primary.customHeaders,
            durationSeconds: resolvedDur ?? safeExpected ?? primary.durationSeconds,
            isActivelyPlaying: false
        )

        if let targetPlaylistID {
            return await downloader.downloadTrackIntoPlaylist(
                media,
                fallbackStreams: Array(ordered.dropFirst()),
                targetPlaylistID: targetPlaylistID,
                sourceVideoID: sourceVideoID,
                preferAudioOnly: audioOnlyPreferred,
                isVerifiedCatalogMetadata: true
            )
        } else {
            return await downloader.downloadGroupTrackOffline(
                media,
                fallbackStreams: Array(ordered.dropFirst()),
                sourceVideoID: sourceVideoID,
                preferAudioOnly: audioOnlyPreferred,
                isVerifiedCatalogMetadata: true
            )
        }
    }

    // MARK: - Feed Parsers

    private struct RawDiscoveredCandidate {
        let artistName: String
        let trackTitle: String?
        let source: TrendSourceTag
        let imageURLString: String?
        let iTunesArtistID: Int?
        let deezerArtistID: Int?
    }

    private func fetchDeezerViralPlaylistArtists(query: String, tag: TrendSourceTag) async -> [RawDiscoveredCandidate] {
        guard let encoded = LookupOtherResultsService.queryEncoded(query),
              let searchURL = URL(string: "https://api.deezer.com/search/playlist?q=\(encoded)&limit=8"),
              let json = await Self.getJSON(url: searchURL) as? [String: Any],
              let playlists = json["data"] as? [[String: Any]] else {
            return []
        }

        let yearStr = String(Calendar.current.component(.year, from: .now))
        let sorted = playlists
            .filter { ($0["nb_tracks"] as? Int ?? 0) >= 15 }
            .sorted { lhs, rhs in
                let lt = (lhs["title"] as? String ?? "").lowercased()
                let rt = (rhs["title"] as? String ?? "").lowercased()
                let lHasCurYear = lt.contains(yearStr)
                let rHasCurYear = rt.contains(yearStr)
                if lHasCurYear != rHasCurYear { return lHasCurYear }
                return (lhs["nb_tracks"] as? Int ?? 0) > (rhs["nb_tracks"] as? Int ?? 0)
            }

        var collected: [RawDiscoveredCandidate] = []
        for pl in sorted.prefix(3) {
            guard let pid = pl["id"] as? Int,
                  let tracksURL = URL(string: "https://api.deezer.com/playlist/\(pid)/tracks?limit=50"),
                  let tJSON = await Self.getJSON(url: tracksURL) as? [String: Any],
                  let rows = tJSON["data"] as? [[String: Any]] else {
                continue
            }
            for row in rows {
                guard let art = row["artist"] as? [String: Any],
                      let artistName = art["name"] as? String else {
                    continue
                }
                let dzID = art["id"] as? Int
                let title = row["title"] as? String
                let img = (art["picture_big"] as? String) ?? (art["picture_medium"] as? String)
                collected.append(
                    RawDiscoveredCandidate(
                        artistName: artistName,
                        trackTitle: title,
                        source: tag,
                        imageURLString: img,
                        iTunesArtistID: nil,
                        deezerArtistID: dzID
                    )
                )
            }
        }
        return collected
    }

    private func fetchAppleTopSongsArtists(country: String = "us", limit: Int = 100) async -> [RawDiscoveredCandidate] {
        guard let url = URL(string: "https://rss.marketingtools.apple.com/api/v2/\(country)/music/most-played/\(limit)/songs.json"),
              let json = await Self.getJSON(url: url) as? [String: Any],
              let feed = json["feed"] as? [String: Any],
              let results = feed["results"] as? [[String: Any]] else {
            return []
        }

        return results.compactMap { row in
            guard let name = row["artistName"] as? String else { return nil }
            let aid = (row["artistId"] as? String).flatMap { Int($0) }
            let songTitle = row["name"] as? String
            let art = (row["artworkUrl100"] as? String)?
                .replacingOccurrences(of: "100x100bb", with: "600x600bb")
            return RawDiscoveredCandidate(
                artistName: name,
                trackTitle: songTitle,
                source: .appleCharts,
                imageURLString: art,
                iTunesArtistID: aid,
                deezerArtistID: nil
            )
        }
    }

    private func fetchDeezerTopChartArtists() async -> [RawDiscoveredCandidate] {
        guard let url = URL(string: "https://api.deezer.com/chart/0?limit=100"),
              let json = await Self.getJSON(url: url) as? [String: Any] else {
            return []
        }

        var items: [RawDiscoveredCandidate] = []
        if let artistsDict = json["artists"] as? [String: Any],
           let rows = artistsDict["data"] as? [[String: Any]] {
            for row in rows {
                guard let name = row["name"] as? String else { continue }
                let did = row["id"] as? Int
                let img = (row["picture_xl"] as? String) ?? (row["picture_big"] as? String)
                items.append(
                    RawDiscoveredCandidate(
                        artistName: name,
                        trackTitle: nil,
                        source: .deezerCharts,
                        imageURLString: img,
                        iTunesArtistID: nil,
                        deezerArtistID: did
                    )
                )
            }
        }
        if let tracksDict = json["tracks"] as? [String: Any],
           let tRows = tracksDict["data"] as? [[String: Any]] {
            for row in tRows {
                guard let art = row["artist"] as? [String: Any],
                      let name = art["name"] as? String else { continue }
                let did = art["id"] as? Int
                let img = (art["picture_big"] as? String)
                items.append(
                    RawDiscoveredCandidate(
                        artistName: name,
                        trackTitle: row["title"] as? String,
                        source: .deezerCharts,
                        imageURLString: img,
                        iTunesArtistID: nil,
                        deezerArtistID: did
                    )
                )
            }
        }
        return items
    }

    private static func fetchQuickArtistMetadata(
        name: String,
        needsImage: Bool,
        needsITunes: Bool
    ) async -> (genre: String?, imageURL: String?, iTunesID: Int?, deezerID: Int?) {
        async let itTask: (name: String?, artistId: Int?, genre: String?, linkURL: URL?) =
            needsITunes ? fetchITunesArtistInfo(name: name, knownID: nil) : (nil, nil, nil, nil)
        async let dzTask: (id: Int?, name: String?, imageURL: URL?, fanCount: Int?) =
            needsImage ? fetchDeezerArtistInfo(name: name, knownID: nil) : (nil, nil, nil, nil)

        let it = await itTask
        let dz = await dzTask
        var imageStr = dz.imageURL?.absoluteString
        if needsImage && (imageStr?.isEmpty ?? true) {
            let songs = await fetchITunesArtistTopSongs(artistId: it.artistId, fallbackName: name)
            imageStr = songs.first?.artworkURL?.absoluteString
        }
        return (it.genre, imageStr, it.artistId, dz.id)
    }

    // MARK: - Artist Profile Network Helpers

    private static func fetchITunesArtistInfo(
        name: String,
        knownID: Int?
    ) async -> (name: String?, artistId: Int?, genre: String?, linkURL: URL?) {
        if let knownID,
           let url = URL(string: "https://itunes.apple.com/lookup?id=\(knownID)"),
           let dict = await getJSON(url: url) as? [String: Any],
           let first = (dict["results"] as? [[String: Any]])?.first,
           let artName = first["artistName"] as? String {
            return (
                artName,
                knownID,
                first["primaryGenreName"] as? String,
                (first["artistLinkUrl"] as? String).flatMap { URL(string: $0) }
            )
        }

        guard let encoded = LookupOtherResultsService.queryEncoded(name),
              let url = URL(string: "https://itunes.apple.com/search?media=music&entity=musicArtist&limit=5&term=\(encoded)"),
              let dict = await getJSON(url: url) as? [String: Any],
              let rows = dict["results"] as? [[String: Any]],
              !rows.isEmpty else {
            return (nil, knownID, nil, nil)
        }

        let targetNorm = ArtistDatabase.normalizeLookupKey(name)
        guard let match = rows.first(where: {
            ArtistDatabase.normalizeLookupKey(($0["artistName"] as? String) ?? "") == targetNorm
        }) ?? rows.first(where: {
            let cand = ($0["artistName"] as? String) ?? ""
            if ArtistDatabase.areArtistsCompatible(cand, name) { return true }
            let candNorm = ArtistDatabase.normalizeLookupKey(cand)
            return targetNorm.count >= 4 && !candNorm.isEmpty && (candNorm.hasPrefix(targetNorm) || targetNorm.hasPrefix(candNorm))
        }) else {
            return (nil, knownID, nil, nil)
        }

        return (
            match["artistName"] as? String,
            match["artistId"] as? Int,
            match["primaryGenreName"] as? String,
            (match["artistLinkUrl"] as? String).flatMap { URL(string: $0) }
        )
    }

    private static func fetchDeezerArtistInfo(
        name: String,
        knownID: Int?
    ) async -> (id: Int?, name: String?, imageURL: URL?, fanCount: Int?) {
        if let knownID,
           let url = URL(string: "https://api.deezer.com/artist/\(knownID)"),
           let dict = await getJSON(url: url) as? [String: Any],
           let artName = dict["name"] as? String {
            let imgStr = (dict["picture_xl"] as? String) ?? (dict["picture_big"] as? String)
            return (knownID, artName, imgStr.flatMap { URL(string: $0) }, dict["nb_fan"] as? Int)
        }

        guard let encoded = LookupOtherResultsService.queryEncoded(name),
              let url = URL(string: "https://api.deezer.com/search/artist?limit=5&q=\(encoded)"),
              let dict = await getJSON(url: url) as? [String: Any],
              let rows = dict["data"] as? [[String: Any]],
              !rows.isEmpty else {
            return (knownID, nil, nil, nil)
        }

        let targetNorm = ArtistDatabase.normalizeLookupKey(name)
        guard let match = rows.first(where: {
            ArtistDatabase.normalizeLookupKey(($0["name"] as? String) ?? "") == targetNorm
        }) ?? rows.first(where: {
            let cand = ($0["name"] as? String) ?? ""
            if ArtistDatabase.areArtistsCompatible(cand, name) { return true }
            let candNorm = ArtistDatabase.normalizeLookupKey(cand)
            return targetNorm.count >= 4 && !candNorm.isEmpty && (candNorm.hasPrefix(targetNorm) || targetNorm.hasPrefix(candNorm))
        }) else {
            return (knownID, nil, nil, nil)
        }
        let imgStr = (match["picture_xl"] as? String) ?? (match["picture_big"] as? String)
        return (
            match["id"] as? Int,
            match["name"] as? String,
            imgStr.flatMap { URL(string: $0) },
            match["nb_fan"] as? Int
        )
    }

    /// Rejects unofficial covers, karaoke versions, tribute bands, "in the style of", and compilation/non-artist
    /// tracks so Artist Profiles and Lookup only show official songs & releases by the actual artist.
    nonisolated static func isUnofficialCoverOrTribute(
        title: String,
        artist: String,
        album: String? = nil,
        expectedArtist: String? = nil,
        queryAllowsCover: Bool = false,
        isVerifiedArtistLookup: Bool = false
    ) -> Bool {
        let lowerTitle = title.lowercased()
        let lowerArtist = artist.lowercased()
        let lowerAlbum = (album ?? "").lowercased()
        let (_, suffix) = splitCoreTitleAndSuffix(title)
        let lowerSuffix = suffix.lowercased()

        if !queryAllowsCover {
            if isVerifiedArtistLookup {
                let allWords = (lowerTitle + " " + lowerArtist + " " + lowerAlbum)
                    .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                    .map(String.init)
                if lowerTitle.contains("karaoke") || lowerArtist.contains("karaoke") || lowerAlbum.contains("karaoke") || allWords.contains("karaoke") {
                    return true
                }
            } else {
                let phraseMarkers = [
                    "karaoke", "in the style of", "made famous by",
                    "originally performed by", "piano cover", "acoustic cover",
                    "guitar cover", "vocal cover", "drum cover", "cover version",
                    "lullaby rendition", "8-bit tribute", "instrumental tribute",
                    "tribute to", "tribute band", "tribute album",
                    "(cover)", "[cover]", "- cover"
                ]
                for marker in phraseMarkers {
                    if lowerTitle.contains(marker) || lowerArtist.contains(marker) || lowerAlbum.contains(marker) {
                        return true
                    }
                }
                // Check standalone cover/tribute/karaoke words in artist, album, and version suffix so real studio
                // song titles like "Tribute" (Tenacious D) or "Cover Me Up" (Jason Isbell) are never rejected.
                let titleWords = lowerTitle
                    .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                    .map(String.init)
                if titleWords.contains("karaoke") {
                    return true
                }
                let nonCoreWords = (lowerSuffix + " " + lowerArtist + " " + lowerAlbum)
                    .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                    .map(String.init)
                if nonCoreWords.contains("cover") || nonCoreWords.contains("covers") || nonCoreWords.contains("karaoke") || nonCoreWords.contains("tribute") {
                    return true
                }
            }
        }

        if let expectedArtist, !expectedArtist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if lowerArtist == "various artists" {
                return true
            }
            let normExpected = ArtistDatabase.normalizeLookupKey(expectedArtist)
            let normActual = ArtistDatabase.normalizeLookupKey(artist)
            if !normExpected.isEmpty && !normActual.isEmpty {
                if !ArtistDatabase.areArtistsCompatible(artist, expectedArtist) {
                    return true
                }
            }
        }
        return false
    }

    private static func fetchITunesArtistReleases(artistId: Int?, fallbackName: String) async -> [ArtistReleaseItem] {
        var rows: [[String: Any]] = []
        var isVerifiedArtistID = false
        if let artistId,
           let url = URL(string: "https://itunes.apple.com/lookup?id=\(artistId)&entity=album&limit=200"),
           let dict = await getJSON(url: url) as? [String: Any],
           let results = dict["results"] as? [[String: Any]] {
            isVerifiedArtistID = true
            rows = results.filter { ($0["wrapperType"] as? String) == "collection" }
        } else if let encoded = LookupOtherResultsService.queryEncoded(fallbackName),
                  let url = URL(string: "https://itunes.apple.com/search?media=music&entity=album&attribute=artistTerm&limit=40&term=\(encoded)"),
                  let dict = await getJSON(url: url) as? [String: Any],
                  let results = dict["results"] as? [[String: Any]] {
            let normTarget = ArtistDatabase.normalizeLookupKey(fallbackName)
            rows = results.filter {
                ArtistDatabase.normalizeLookupKey(($0["artistName"] as? String) ?? "").contains(normTarget)
            }
        }

        var items: [ArtistReleaseItem] = []
        var seenNormTitleYear = Set<String>()

        for row in rows {
            guard let cid = row["collectionId"] as? Int,
                  let title = row["collectionName"] as? String else {
                continue
            }
            let art = (row["artistName"] as? String) ?? fallbackName
            if isUnofficialCoverOrTribute(
                title: title,
                artist: art,
                expectedArtist: fallbackName,
                isVerifiedArtistLookup: isVerifiedArtistID
            ) {
                continue
            }
            let relStr = (row["releaseDate"] as? String) ?? ""
            let relDate = parseISODate(relStr)
            let yearText = relStr.count >= 4 ? String(relStr.prefix(4)) : ""
            let trackCount = (row["trackCount"] as? Int) ?? 0
            let genre = row["primaryGenreName"] as? String
            let artURL = ((row["artworkUrl100"] as? String)?
                .replacingOccurrences(of: "100x100bb", with: "600x600bb"))
                .flatMap { URL(string: $0) }
            let lowerTitle = title.lowercased()
            let isSingleOrEP = trackCount <= 6 || lowerTitle.hasSuffix("- single") || lowerTitle.hasSuffix("- ep")

            // Clean duplicate explicit/clean releases sharing exact normalized title + year
            let dedupKey = "\(ArtistDatabase.normalizeLookupKey(title))|\(yearText)|\(trackCount)"
            guard seenNormTitleYear.insert(dedupKey).inserted else { continue }

            items.append(
                ArtistReleaseItem(
                    collectionId: cid,
                    title: title,
                    artistName: art,
                    releaseDate: relDate,
                    releaseYearText: yearText,
                    artworkURL: artURL,
                    trackCount: trackCount,
                    genre: genre,
                    isSingleOrEP: isSingleOrEP
                )
            )
        }

        return items.sorted { lhs, rhs in
            (lhs.releaseDate ?? .distantPast) > (rhs.releaseDate ?? .distantPast)
        }
    }

    private static func fetchITunesArtistTopSongs(artistId: Int?, fallbackName: String) async -> [ArtistTopSongItem] {
        var rows: [[String: Any]] = []
        var isVerifiedArtistID = false
        if let artistId,
           let url = URL(string: "https://itunes.apple.com/lookup?id=\(artistId)&entity=song&limit=25"),
           let dict = await getJSON(url: url) as? [String: Any],
           let results = dict["results"] as? [[String: Any]] {
            isVerifiedArtistID = true
            rows = results.filter { ($0["wrapperType"] as? String) == "track" }
        } else if let encoded = LookupOtherResultsService.queryEncoded(fallbackName),
                  let url = URL(string: "https://itunes.apple.com/search?media=music&entity=song&limit=15&term=\(encoded)"),
                  let dict = await getJSON(url: url) as? [String: Any],
                  let results = dict["results"] as? [[String: Any]] {
            rows = results
        }

        return rows.compactMap { row in
            guard let title = row["trackName"] as? String else { return nil }
            let art = (row["artistName"] as? String) ?? fallbackName
            let album = row["collectionName"] as? String
            if isUnofficialCoverOrTribute(
                title: title,
                artist: art,
                album: album,
                expectedArtist: fallbackName,
                isVerifiedArtistLookup: isVerifiedArtistID
            ) {
                return nil
            }
            let dur = validITunesMillisDuration(from: row["trackTimeMillis"])
            let artURL = ((row["artworkUrl100"] as? String)?
                .replacingOccurrences(of: "100x100bb", with: "600x600bb"))
                .flatMap { URL(string: $0) }
            let prev = (row["previewUrl"] as? String).flatMap { URL(string: $0) }
            return ArtistTopSongItem(
                title: title,
                artistName: art,
                albumTitle: album,
                durationSeconds: dur,
                artworkURL: artURL,
                previewURL: prev
            )
        }
    }

    private static func fetchITunesArtistMusicVideos(artistId: Int?) async -> [ArtistMusicVideoItem] {
        guard let artistId,
              let url = URL(string: "https://itunes.apple.com/lookup?id=\(artistId)&entity=musicVideo&limit=15"),
              let dict = await getJSON(url: url) as? [String: Any],
              let results = dict["results"] as? [[String: Any]] else {
            return []
        }

        return results.compactMap { row in
            guard (row["wrapperType"] as? String) == "track",
                  let tid = row["trackId"] as? Int,
                  let title = row["trackName"] as? String else {
                return nil
            }
            let artist = (row["artistName"] as? String) ?? ""
            let dur = validITunesMillisDuration(from: row["trackTimeMillis"])
            let rel = (row["releaseDate"] as? String).flatMap { parseISODate($0) }
            let artURL = ((row["artworkUrl100"] as? String)?
                .replacingOccurrences(of: "100x100bb", with: "600x600bb"))
                .flatMap { URL(string: $0) }
            return ArtistMusicVideoItem(
                trackId: tid,
                title: title,
                artistName: artist,
                durationSeconds: dur,
                artworkURL: artURL,
                releaseDate: rel
            )
        }
        .sorted { ($0.releaseDate ?? .distantPast) > ($1.releaseDate ?? .distantPast) }
    }

    private static func fetchDeezerArtistTopTracks(deezerId: Int?) async -> [ArtistTopSongItem] {
        guard let deezerId,
              let url = URL(string: "https://api.deezer.com/artist/\(deezerId)/top?limit=15"),
              let dict = await getJSON(url: url) as? [String: Any],
              let rows = dict["data"] as? [[String: Any]] else {
            return []
        }

        return rows.compactMap { row in
            guard let title = row["title"] as? String else { return nil }
            let artist = (row["artist"] as? [String: Any])?["name"] as? String ?? ""
            let albumDict = row["album"] as? [String: Any]
            let albumTitle = albumDict?["title"] as? String
            if isUnofficialCoverOrTribute(title: title, artist: artist, album: albumTitle, isVerifiedArtistLookup: true) {
                return nil
            }
            let artURL = ((albumDict?["cover_big"] as? String) ?? (albumDict?["cover_medium"] as? String))
                .flatMap { URL(string: $0) }
            let dur = validDeezerDuration(from: row)
            let prev = (row["preview"] as? String).flatMap { URL(string: $0) }
            return ArtistTopSongItem(
                title: title,
                artistName: artist,
                albumTitle: albumTitle,
                durationSeconds: dur,
                artworkURL: artURL,
                previewURL: prev
            )
        }
    }

    private static func fetchDeezerSimilarArtists(deezerId: Int?) async -> [SimilarArtistItem] {
        guard let deezerId,
              let url = URL(string: "https://api.deezer.com/artist/\(deezerId)/related?limit=12"),
              let dict = await getJSON(url: url) as? [String: Any],
              let rows = dict["data"] as? [[String: Any]] else {
            return []
        }

        return rows.compactMap { row in
            guard let name = row["name"] as? String else { return nil }
            let imgURL = ((row["picture_big"] as? String) ?? (row["picture_medium"] as? String))
                .flatMap { URL(string: $0) }
            return SimilarArtistItem(
                name: name,
                imageURL: imgURL,
                deezerArtistID: row["id"] as? Int
            )
        }
    }

    private static func mergeTopSongs(
        deezerSongs: [ArtistTopSongItem],
        iTunesSongs: [ArtistTopSongItem],
        defaultArtist: String
    ) -> [ArtistTopSongItem] {
        var out: [ArtistTopSongItem] = []
        var indexByKey: [String: Int] = [:]
        for song in deezerSongs + iTunesSongs {
            let key = ArtistDatabase.normalizeLookupKey(ArtistDatabase.cleanSongTitleForSearch(rawTitle: song.title).songOnly)
            guard !key.isEmpty else { continue }
            if let existingIdx = indexByKey[key] {
                let prev = out[existingIdx]
                let upgradedDur = (prev.durationSeconds ?? 0) > 10 ? prev.durationSeconds : song.durationSeconds
                let upgradedArt = prev.artworkURL ?? song.artworkURL
                let upgradedAlbum = prev.albumTitle ?? song.albumTitle
                let upgradedPreview = prev.previewURL ?? song.previewURL
                out[existingIdx] = ArtistTopSongItem(
                    title: prev.title,
                    artistName: prev.artistName,
                    albumTitle: upgradedAlbum,
                    durationSeconds: upgradedDur,
                    artworkURL: upgradedArt,
                    previewURL: upgradedPreview
                )
                continue
            }
            guard out.count < 20 else { continue }
            indexByKey[key] = out.count
            out.append(
                ArtistTopSongItem(
                    title: song.title,
                    artistName: song.artistName.isEmpty ? defaultArtist : song.artistName,
                    albumTitle: song.albumTitle,
                    durationSeconds: song.durationSeconds,
                    artworkURL: song.artworkURL,
                    previewURL: song.previewURL
                )
            )
        }
        return out
    }

    private static func getJSON(url: URL) async -> Any? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue(safariUA, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json, */*", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private static func parseISODate(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        return isoFormatter.date(from: raw)
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    // MARK: - Combined TikTok + YouTube Trending Songs Feed

    func refreshTrendingSongsIfNeeded(force: Bool = false) async {
        // A list still holding songs from the old playlist source ("tt:") is replaced right away.
        let shouldLoad: Bool = await MainActor.run {
            if !force, !self.trendingSongs.isEmpty,
               !self.trendingSongs.contains(where: { $0.id.hasPrefix("tt:") }),
               let refreshed = self.lastSongsRefreshedAt,
               Date().timeIntervalSince(refreshed) < 4 * 3600 {
                return false
            }
            guard !self.isLoadingSongs else { return false }
            self.isLoadingSongs = true
            return true
        }
        guard shouldLoad else { return }

        let year = Calendar.current.component(.year, from: .now)
        async let ytExploreTask = Self.fetchYouTubeExploreTrendingSongs()
        async let ytSearchTask = Self.fetchYouTubeOfficialMVTrending(year: year)
        // Apple Music's daily most-played chart, newer releases only. (User-made "TikTok Viral Hits" playlists
        // were often old lists renamed, so 2024 songs kept showing up as trending.)
        async let ttPlaylistsTask = Self.fetchAppleRecentHitSongs()
        async let deezerChartTask = Self.fetchDeezerTopTrendingSongs()

        let ytExplore = await ytExploreTask
        let ytSearch = await ytSearchTask
        let ttSongs = await ttPlaylistsTask
        let dzCharts = await deezerChartTask

        let combined = Self.mergeTrendingSongs(
            youtubeExplore: ytExplore,
            youtubeSearch: ytSearch,
            tiktokTracks: ttSongs,
            chartTracks: dzCharts
        )

        await MainActor.run {
            if !combined.isEmpty {
                self.trendingSongs = combined
                self.lastSongsRefreshedAt = .now
                self.saveToDisk()
            }
            self.isLoadingSongs = false
        }
    }

    @MainActor
    @discardableResult
    func playTrendingSong(_ song: TrendingSongItem, isVideo: Bool = true) async -> Bool {
        let mm = MediaManager.shared
        let safeSongDuration = Self.trustworthyExpectedTrackDuration(song.durationSeconds)
        if let localMatch = mm.findVerifiedLocalMatch(
            title: song.title,
            artist: song.artist,
            expectedDuration: safeSongDuration,
            videoID: song.videoID
        ) {
            if mm.currentItem?.relativePath == localMatch.relativePath {
                if Date().timeIntervalSince(mm.lastPlaybackStartAt) >= 0.6, !mm.isPlaying {
                    mm.resume()
                }
                return true
            }
            return mm.play(localMatch)
        }

        let requestKey = "trending|\(song.id)|\(isVideo)"
        if activePlayRequestKey == requestKey {
            return true
        }
        activePlayRequestGeneration &+= 1
        let myGeneration = activePlayRequestGeneration
        activePlayRequestKey = requestKey
        mm.preparePendingRemoteTrack(
            title: song.title,
            artist: song.artist,
            artworkURL: song.artworkURL,
            durationSeconds: safeSongDuration,
            userInitiated: true
        )
        let initialPlaybackGen = mm.playbackIntentGeneration
        resolvingSongID = song.id
        defer {
            if activePlayRequestGeneration == myGeneration {
                activePlayRequestKey = nil
            }
            if resolvingSongID == song.id {
                resolvingSongID = nil
            }
        }

        guard let resolved = await resolvePlayableTrendingStream(for: song) else {
            if activePlayRequestGeneration == myGeneration && mm.playbackIntentGeneration == initialPlaybackGen {
                if mm.currentItem?.relativePath.contains("/pending/") == true {
                    mm.clearPendingRemotePlaceholder()
                }
                MediaManager.shared.errorMessage = "Could not load stream for \"\(song.title)\"."
            }
            return false
        }
        guard activePlayRequestGeneration == myGeneration,
              mm.playbackIntentGeneration == initialPlaybackGen,
              !mm.isUserPaused,
              !mm.isAudioSessionInterrupted else {
            return false
        }

        let candidateStreams = resolved.streams
        let videoProgressive = candidateStreams.filter { !$0.isHLS && !$0.isAudio && $0.pairedAudioURL == nil }
        let hlsStreams = candidateStreams.filter { $0.isHLS }
        let audioStreams = candidateStreams.filter { $0.isAudio && !$0.isHLS }
        let directAny = candidateStreams.filter { !$0.isHLS && $0.pairedAudioURL == nil }

        // With official audio preferred, the resolved upload may be the album version instead of the listed video.
        let usesListedVideo = song.videoID != nil && resolved.videoID == song.videoID
        let chosenStream: DetectedBrowserMedia?
        if isVideo && usesListedVideo {
            chosenStream = videoProgressive.first ?? hlsStreams.first ?? directAny.first ?? audioStreams.first ?? candidateStreams.first
        } else {
            chosenStream = audioStreams.first ?? videoProgressive.first ?? hlsStreams.first ?? directAny.first ?? candidateStreams.first
        }
        guard let stream = chosenStream else {
            if mm.currentItem?.relativePath.contains("/pending/") == true {
                mm.clearPendingRemotePlaceholder()
            }
            return false
        }

        let ordered = DiscoverQueueService.prioritizedPlayableStreams(
            from: candidateStreams,
            preferVideo: (isVideo && usesListedVideo)
        )
        let primaryStream = stream
        let fallbacks = ordered.filter { $0.url != primaryStream.url }.map {
            RemoteStreamCandidate(
                url: $0.url,
                headers: $0.customHeaders,
                isVideo: (usesListedVideo && !$0.isAudio)
            )
        }
        let resolvedVID = resolved.videoID
        let watchURL = URL(string: "https://www.youtube.com/watch?v=\(resolvedVID)")
        let verifiedResolvedDuration = (resolved.durationSeconds ?? 0) > 10 ? resolved.durationSeconds : nil
        let playbackDuration = verifiedResolvedDuration ?? safeSongDuration
        mm.playRemoteStream(
            url: primaryStream.url,
            title: song.title,
            artist: song.artist,
            headers: primaryStream.customHeaders,
            isVideo: (usesListedVideo && !primaryStream.isAudio),
            sourceVideoID: resolvedVID,
            artworkURL: song.artworkURL,
            durationSeconds: playbackDuration,
            fallbackCandidates: fallbacks,
            onRetryResolve: {
                guard let watchURL,
                      let fresh = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                          for: watchURL,
                          videoID: resolvedVID,
                          titleHint: song.title,
                          authorHint: song.artist,
                          durationHint: playbackDuration,
                          bypassCache: true,
                          interactiveFast: true,
                          preferAudio: !(isVideo && usesListedVideo),
                          preferAlternateClients: true
                      ) else { return nil }
                return DiscoverQueueService.prioritizedPlayableStreams(
                    from: fresh.streams,
                    preferVideo: (isVideo && usesListedVideo)
                ).map {
                    RemoteStreamCandidate(
                        url: $0.url,
                        headers: $0.customHeaders,
                        isVideo: (usesListedVideo && !$0.isAudio)
                    )
                }
            }
        )
        // Save a copy in the background, the way tapping a YouTube video does, without stopping the stream: the
        // song then shows up in Last Played, and its lyrics and timing are analysed from the saved file.
        let postPlayGen = mm.playbackIntentGeneration
        let remotePath = "__remote__/\(stream.url.absoluteString)"
        Task { @MainActor in
            // The same upload that's playing is saved (searching again sometimes found a different video). On
            // cellular the save waits for the stream to get going and then takes only the audio.
            let cellular = NetworkStatus.shared.isOnCellular
            if cellular {
                await NetworkStatus.waitForPlaybackHeadStart()
            }
            guard self.activePlayRequestGeneration == myGeneration,
                  MediaManager.shared.playbackIntentGeneration == postPlayGen,
                  let activeItem = MediaManager.shared.currentItem,
                  (activeItem.relativePath == remotePath || MediaManager.shared.sourceVideoID(for: activeItem) == resolvedVID) else {
                return
            }
            guard let saved = await self.cacheTrendingSongOffline(
                song, downloader: WebMediaDownloader.shared, showsProgress: false,
                alreadyResolved: resolved, cellular: cellular
            ) else { return }
            await MediaManager.shared.adoptSavedCopy(saved, forRemotePath: remotePath, sourceVideoID: resolvedVID)
        }
        return true
    }

    @MainActor
    func cacheTrendingSongOffline(
        _ song: TrendingSongItem,
        downloader: WebMediaDownloader,
        showsProgress: Bool = true,
        alreadyResolved: YouTubeResolvedResult? = nil,
        cellular: Bool = false
    ) async -> MediaItem? {
        // A quiet background save (while the song already plays) doesn't show the loading spinner on the song.
        if showsProgress { resolvingSongID = song.id }
        defer {
            if showsProgress, resolvingSongID == song.id {
                resolvingSongID = nil
            }
        }
        var found = alreadyResolved
        if found == nil { found = await resolvePlayableTrendingStream(for: song) }
        guard let resolved = found, !resolved.streams.isEmpty else {
            if showsProgress { MediaManager.shared.errorMessage = "Could not cache \"\(song.title)\"." }
            return nil
        }
        let audioOnlyPreferred = AppSettings.shouldCacheAudioOnly(isOnCellular: cellular || NetworkStatus.shared.isOnCellular)
        let videoStreams = resolved.streams.filter { !$0.isAudio }
        let usesListedVideo = song.videoID != nil && resolved.videoID == song.videoID
        let preferred = (!audioOnlyPreferred && usesListedVideo && !videoStreams.isEmpty)
            ? videoStreams + resolved.streams.filter(\.isAudio)
            : resolved.streams
        let ordered = NetworkStatus.saveOrder(
            preferred,
            playing: nil,
            isAudio: { $0.isAudio && !$0.isHLS },
            cellular: audioOnlyPreferred
        )
        guard let primary = ordered.first else { return nil }
        let verifiedResolvedDuration = (resolved.durationSeconds ?? 0) > 10 ? resolved.durationSeconds : nil
        let safeSongDuration = Self.trustworthyExpectedTrackDuration(song.durationSeconds)
        let media = DetectedBrowserMedia(
            url: primary.url,
            pairedAudioURL: primary.pairedAudioURL,
            isHLS: primary.isHLS,
            isAudio: primary.isAudio,
            title: song.title,
            author: song.artist,
            qualityLabel: primary.qualityLabel,
            referer: primary.referer,
            customHeaders: primary.customHeaders,
            durationSeconds: verifiedResolvedDuration ?? safeSongDuration ?? primary.durationSeconds,
            isActivelyPlaying: false
        )
        return await downloader.downloadGroupTrackOffline(
            media,
            fallbackStreams: Array(ordered.dropFirst()),
            sourceVideoID: resolved.videoID,
            preferAudioOnly: audioOnlyPreferred,
            isVerifiedCatalogMetadata: true
        )
    }

    /// The album version of a song resolved to streams, when "Official audio for YouTube search" is on and YouTube
    /// Music has one that clearly matches. nil otherwise, so callers fall back to the music video.
    private func resolveOfficialAudioStream(
        title: String,
        artist: String,
        expectedDurationSeconds: Double? = nil
    ) async -> YouTubeResolvedResult? {
        let safeExpected = Self.trustworthyExpectedTrackDuration(expectedDurationSeconds)
        guard AppSettings.prefersOfficialAudio,
              let official = await PlaylistURLImporter.findOfficialAudio(
                title: title,
                artist: artist,
                expectedDurationSeconds: safeExpected
              ) else {
            return nil
        }
        if let expected = safeExpected,
           let officialDur = official.durationSeconds, officialDur > 10,
           (officialDur > expected * 1.45 || officialDur > expected + 120 || officialDur < expected * 0.65) {
            // Skip mismatched official-audio durations (e.g. padded 25-min video vs 12m40s track).
            return nil
        }
        guard let watchURL = URL(string: "https://www.youtube.com/watch?v=\(official.videoID)"),
              let resolved = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                  for: watchURL,
                  videoID: official.videoID,
                  titleHint: title,
                  authorHint: artist,
                  durationHint: official.durationSeconds ?? safeExpected,
                  interactiveFast: true,
                  preferAudio: true
              ),
              !resolved.streams.isEmpty else { return nil }
        return resolved
    }

    private func resolvePlayableTrendingStream(for song: TrendingSongItem) async -> YouTubeResolvedResult? {
        let safeExpected = Self.trustworthyExpectedTrackDuration(song.durationSeconds)
        if let official = await resolveOfficialAudioStream(
            title: song.title,
            artist: song.artist,
            expectedDurationSeconds: safeExpected
        ) {
            return official
        }
        var targetVideoID = song.videoID
        if targetVideoID == nil || targetVideoID?.isEmpty == true {
            let clean = ArtistDatabase.cleanSongTitleForSearch(rawTitle: song.title)
            let q = [song.artist, clean.songOnly]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let hits = await PlaylistURLImporter.searchYouTubeTracks(query: q, limit: 8)
            targetVideoID = Self.pickBestYouTubeHit(
                hits,
                title: song.title,
                artist: song.artist,
                expectedDurationSeconds: safeExpected
            )?.videoID
        }

        guard let vid = targetVideoID,
              !vid.isEmpty,
              let watchURL = URL(string: "https://www.youtube.com/watch?v=\(vid)") else {
            return nil
        }

        return await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
            for: watchURL,
            videoID: vid,
            titleHint: song.title,
            authorHint: song.artist,
            durationHint: safeExpected
        )
    }

    // MARK: - Combined TikTok & YouTube Feed Fetchers

    private static let ytRemixClientVersion = "1.20250311.01.00"
    private static let ytWebClientVersion = "2.20250311.00.00"

    private static func isBlockedCompilationTitle(_ rawTitle: String) -> Bool {
        let lower = rawTitle.lowercased()
        let banned = ["playlist", "mashup", "megamix", "nonstop", "1 hour", "1hr", "compilation", "mix 202"]
        return banned.contains(where: { lower.contains($0) })
    }

    private static func fetchYouTubeExploreTrendingSongs() async -> [TrendingSongItem] {
        guard let url = URL(string: "https://music.youtube.com/youtubei/v1/browse?prettyPrint=false") else {
            return []
        }
        let bodyObj: [String: Any] = [
            "browseId": "FEmusic_explore",
            "context": [
                "client": [
                    "clientName": "WEB_REMIX",
                    "clientVersion": ytRemixClientVersion,
                    "hl": "en",
                    "gl": "US"
                ]
            ]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj) else { return [] }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(safariUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        req.setValue("67", forHTTPHeaderField: "X-YouTube-Client-Name")
        req.setValue(ytRemixClientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }

        func runsText(_ obj: Any?) -> String {
            guard let dict = obj as? [String: Any] else { return "" }
            if let s = dict["simpleText"] as? String { return s }
            if let runs = dict["runs"] as? [[String: Any]] {
                return runs.compactMap { $0["text"] as? String }.joined()
            }
            return ""
        }

        func extractArtistFromMetadataText(_ text: String) -> String {
            let ignoredChips: Set<String> = ["song", "video", "ep", "album", "single", "playlist", "podcast", "episode"]
            for segment in text.components(separatedBy: " • ") {
                let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                let lower = trimmed.lowercased()
                if trimmed.isEmpty || ignoredChips.contains(lower) { continue }
                if lower.hasSuffix(" plays") || lower.hasSuffix(" views") || lower.hasSuffix(" monthly listeners") { continue }
                if PlaylistURLImporter.parseDurationSeconds(trimmed) != nil { continue }
                return trimmed
            }
            return ""
        }

        var out: [TrendingSongItem] = []
        var seenVID = Set<String>()

        func walk(_ node: Any, depth: Int) {
            guard depth < 24, out.count < 55 else { return }
            if let arr = node as? [Any] {
                for item in arr { walk(item, depth: depth + 1) }
                return
            }
            guard let dict = node as? [String: Any] else { return }
            if let item = dict["musicResponsiveListItemRenderer"] as? [String: Any] {
                var vid = ((item["navigationEndpoint"] as? [String: Any])?["watchEndpoint"] as? [String: Any])?["videoId"] as? String
                if vid == nil,
                   let ov = item["overlay"] as? [String: Any],
                   let mt = ov["musicItemThumbnailOverlayRenderer"] as? [String: Any],
                   let cnt = mt["content"] as? [String: Any],
                   let btn = cnt["musicPlayButtonRenderer"] as? [String: Any],
                   let nav = btn["playNavigationEndpoint"] as? [String: Any] {
                    vid = (nav["watchEndpoint"] as? [String: Any])?["videoId"] as? String
                }
                let flexCols = item["flexColumns"] as? [[String: Any]] ?? []
                if vid == nil {
                    for col in flexCols {
                        let runs = ((col["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any])?["text"] as? [String: Any])?["runs"] as? [[String: Any]] ?? []
                        for r in runs {
                            if let v2 = ((r["navigationEndpoint"] as? [String: Any])?["watchEndpoint"] as? [String: Any])?["videoId"] as? String, !v2.isEmpty {
                                vid = v2
                                break
                            }
                        }
                        if vid != nil { break }
                    }
                }
                if let vid, !vid.isEmpty, seenVID.insert(vid).inserted {
                    let cols = flexCols.map { runsText(($0["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any])?["text"]) }
                    let rawTitle = (cols.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let artistPart = cols.count > 1 ? extractArtistFromMetadataText(cols[1]) : ""
                    if !rawTitle.isEmpty, !isBlockedCompilationTitle(rawTitle) {
                        out.append(TrendingSongItem(
                            id: "yt:\(vid)",
                            title: rawTitle,
                            artist: artistPart.isEmpty ? "YouTube Music" : artistPart,
                            videoID: vid,
                            artworkURLString: "https://i.ytimg.com/vi/\(vid)/hqdefault.jpg",
                            platform: .youtube,
                            durationSeconds: nil
                        ))
                    }
                }
                return
            }
            if let two = dict["musicTwoRowItemRenderer"] as? [String: Any] {
                var vid = ((two["navigationEndpoint"] as? [String: Any])?["watchEndpoint"] as? [String: Any])?["videoId"] as? String
                if vid == nil,
                   let ov = two["thumbnailOverlay"] as? [String: Any],
                   let mt = ov["musicItemThumbnailOverlayRenderer"] as? [String: Any],
                   let cnt = mt["content"] as? [String: Any],
                   let btn = cnt["musicPlayButtonRenderer"] as? [String: Any],
                   let nav = btn["playNavigationEndpoint"] as? [String: Any] {
                    vid = (nav["watchEndpoint"] as? [String: Any])?["videoId"] as? String
                }
                if let vid, !vid.isEmpty, seenVID.insert(vid).inserted {
                    let rawTitle = runsText(two["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let artistPart = extractArtistFromMetadataText(runsText(two["subtitle"]))
                    if !rawTitle.isEmpty, !isBlockedCompilationTitle(rawTitle) {
                        out.append(TrendingSongItem(
                            id: "yt:\(vid)",
                            title: rawTitle,
                            artist: artistPart.isEmpty ? "YouTube Music" : artistPart,
                            videoID: vid,
                            artworkURLString: "https://i.ytimg.com/vi/\(vid)/hqdefault.jpg",
                            platform: .youtube,
                            durationSeconds: nil
                        ))
                    }
                }
                return
            }
            for (_, v) in dict {
                if v is [String: Any] || v is [Any] {
                    walk(v, depth: depth + 1)
                }
            }
        }

        walk(json, depth: 0)
        return out
    }

    private static func fetchYouTubeOfficialMVTrending(year: Int) async -> [TrendingSongItem] {
        let hits = await PlaylistURLImporter.searchYouTubeTracks(query: "Official Music Video \(year)", limit: 25)
        return hits.compactMap { hit -> TrendingSongItem? in
            guard !hit.title.isEmpty, !isBlockedCompilationTitle(hit.title) else { return nil }
            if let dur = hit.durationSeconds, dur > 600 || dur < 30 { return nil }
            return TrendingSongItem(
                id: "yt:\(hit.videoID)",
                title: hit.title,
                artist: hit.artist.isEmpty ? "YouTube" : hit.artist,
                videoID: hit.videoID,
                artworkURLString: "https://i.ytimg.com/vi/\(hit.videoID)/hqdefault.jpg",
                platform: .youtube,
                durationSeconds: hit.durationSeconds
            )
        }
    }

    /// Songs on Apple Music's US most-played chart today that came out in the last 9 months.
    private static func fetchAppleRecentHitSongs(now: Date = .now) async -> [TrendingSongItem] {
        guard let url = URL(string: "https://rss.marketingtools.apple.com/api/v2/us/music/most-played/100/songs.json"),
              let json = await getJSON(url: url) as? [String: Any],
              let feed = json["feed"] as? [String: Any],
              let results = feed["results"] as? [[String: Any]] else {
            return []
        }
        return results.compactMap { row -> TrendingSongItem? in
            guard let title = row["name"] as? String, !title.isEmpty,
                  let artist = row["artistName"] as? String, !artist.isEmpty,
                  isRecentRelease(row["releaseDate"] as? String, now: now) else { return nil }
            let art = (row["artworkUrl100"] as? String)?.replacingOccurrences(of: "100x100bb", with: "600x600bb")
            let id = (row["id"] as? String) ?? "\(title)|\(artist)"
            return TrendingSongItem(
                id: "am:\(id)",
                title: title,
                artist: artist,
                videoID: nil,
                artworkURLString: art,
                platform: .tiktok,
                durationSeconds: nil
            )
        }
    }

    /// True for a "yyyy-MM-dd" release date within `maxDays` before `now` (an unknown date doesn't count as recent).
    static func isRecentRelease(_ dateString: String?, now: Date, maxDays: Int = 270) -> Bool {
        guard let dateString, dateString.count >= 10 else { return false }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: String(dateString.prefix(10))) else { return false }
        let days = now.timeIntervalSince(date) / 86_400
        return days >= -7 && days <= Double(maxDays)
    }

    private static func fetchTikTokTrendingSongTracks(year: Int) async -> [TrendingSongItem] {
        var collected: [TrendingSongItem] = []
        var seenKeys = Set<String>()
        for query in ["TikTok Viral Hits \(year)", "TikTok Trending Songs"] {
            guard let encoded = LookupOtherResultsService.queryEncoded(query),
                  let searchURL = URL(string: "https://api.deezer.com/search/playlist?q=\(encoded)&limit=5"),
                  let json = await getJSON(url: searchURL) as? [String: Any],
                  let playlists = json["data"] as? [[String: Any]] else {
                continue
            }
            for pl in playlists.filter({ ($0["nb_tracks"] as? Int ?? 0) >= 15 }).prefix(2) {
                guard let pid = pl["id"] as? Int,
                      let tracksURL = URL(string: "https://api.deezer.com/playlist/\(pid)/tracks?limit=35"),
                      let tJson = await getJSON(url: tracksURL) as? [String: Any],
                      let rows = tJson["data"] as? [[String: Any]] else {
                    continue
                }
                for row in rows {
                    guard let title = row["title"] as? String, !title.isEmpty else { continue }
                    let artist = (row["artist"] as? [String: Any])?["name"] as? String ?? ""
                    guard !artist.isEmpty else { continue }
                    let key = "\(ArtistDatabase.normalizeLookupKey(title))|\(ArtistDatabase.normalizeLookupKey(artist))"
                    guard seenKeys.insert(key).inserted else { continue }
                    let albumDict = row["album"] as? [String: Any]
                    let artStr = (albumDict?["cover_big"] as? String) ?? (albumDict?["cover_medium"] as? String)
                    let dur = validDeezerDuration(from: row)
                    let idNum = (row["id"] as? Int).map(String.init) ?? key
                    collected.append(TrendingSongItem(
                        id: "tt:\(idNum)",
                        title: title,
                        artist: artist,
                        videoID: nil,
                        artworkURLString: artStr,
                        platform: .tiktok,
                        durationSeconds: dur
                    ))
                }
            }
        }
        return collected
    }

    private static func fetchDeezerTopTrendingSongs() async -> [TrendingSongItem] {
        guard let url = URL(string: "https://api.deezer.com/chart/0/tracks?limit=35"),
              let dict = await getJSON(url: url) as? [String: Any],
              let rows = dict["data"] as? [[String: Any]] else {
            return []
        }
        return rows.compactMap { row -> TrendingSongItem? in
            guard let title = row["title"] as? String, !title.isEmpty else { return nil }
            let artist = (row["artist"] as? [String: Any])?["name"] as? String ?? ""
            guard !artist.isEmpty else { return nil }
            let albumDict = row["album"] as? [String: Any]
            let artStr = (albumDict?["cover_big"] as? String) ?? (albumDict?["cover_medium"] as? String)
            let dur = validDeezerDuration(from: row)
            let idNum = (row["id"] as? Int).map(String.init) ?? title
            return TrendingSongItem(
                id: "ttchart:\(idNum)",
                title: title,
                artist: artist,
                videoID: nil,
                artworkURLString: artStr,
                platform: .tiktok,
                durationSeconds: dur
            )
        }
    }

    private static func mergeTrendingSongs(
        youtubeExplore: [TrendingSongItem],
        youtubeSearch: [TrendingSongItem],
        tiktokTracks: [TrendingSongItem],
        chartTracks: [TrendingSongItem]
    ) -> [TrendingSongItem] {
        func songKey(_ item: TrendingSongItem) -> String {
            let clean = ArtistDatabase.cleanSongTitleForSearch(rawTitle: item.title)
            let songNorm = ArtistDatabase.normalizeLookupKey(clean.songOnly)
            let artistNorm = ArtistDatabase.normalizeLookupKey(item.artist)
            return "\(songNorm)|\(artistNorm)"
        }

        let ytPool = youtubeExplore + youtubeSearch
        let ttPool = tiktokTracks + chartTracks
        let ttKeys = Set(ttPool.map(songKey))

        var out: [TrendingSongItem] = []
        var indexByKey: [String: Int] = [:]
        var seenVID = Set<String>()

        func appendIfNew(_ item: TrendingSongItem) {
            if let vid = item.videoID, !seenVID.insert(vid).inserted { return }
            if Self.isUnofficialCoverOrTribute(title: item.title, artist: item.artist) {
                return
            }
            if Self.hasDisallowedAlternateVersion(title: item.title, artist: item.artist, album: nil, query: "") {
                return
            }
            let k = songKey(item)
            guard !k.isEmpty else { return }
            if let existingIdx = indexByKey[k] {
                let prev = out[existingIdx]
                let upgradedDur = (prev.durationSeconds ?? 0) > 10 ? prev.durationSeconds : item.durationSeconds
                let upgradedArt = prev.artworkURLString ?? item.artworkURLString
                let upgradedVID = prev.videoID ?? item.videoID
                let upgradedPlatform: TrendingSongPlatform = (prev.platform != item.platform) ? .combined : prev.platform
                out[existingIdx] = TrendingSongItem(
                    id: prev.id,
                    title: prev.title,
                    artist: prev.artist,
                    videoID: upgradedVID,
                    artworkURLString: upgradedArt,
                    platform: upgradedPlatform,
                    durationSeconds: upgradedDur
                )
                return
            }
            indexByKey[k] = out.count
            if item.platform == .youtube && ttKeys.contains(k) {
                out.append(TrendingSongItem(
                    id: item.id,
                    title: item.title,
                    artist: item.artist,
                    videoID: item.videoID,
                    artworkURLString: item.artworkURLString,
                    platform: .combined,
                    durationSeconds: item.durationSeconds
                ))
            } else {
                out.append(item)
            }
        }

        // Prioritize official licensed Apple Music + Deezer chart songs first, interleaved with verified YouTube releases.
        var yi = 0
        var ti = 0
        while out.count < 85 && (yi < ytPool.count || ti < ttPool.count) {
            for _ in 0..<2 where ti < ttPool.count && out.count < 85 {
                appendIfNew(ttPool[ti])
                ti += 1
            }
            for _ in 0..<2 where yi < ytPool.count && out.count < 85 {
                appendIfNew(ytPool[yi])
                yi += 1
            }
        }
        return out
    }

    // MARK: - Artist / Album / Song Catalog Lookup & Buzzing Albums

    func recordLookupArtist(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let key = ArtistDatabase.normalizeLookupKey(trimmed)
        var updated = recentLookupArtists.filter { ArtistDatabase.normalizeLookupKey($0) != key }
        updated.insert(trimmed, at: 0)
        if updated.count > 10 {
            updated = Array(updated.prefix(10))
        }
        recentLookupArtists = updated
        UserDefaults.standard.set(updated, forKey: "musicplayer.lookup.recentArtists")
    }

    func clearRecentLookups() {
        recentLookupArtists = []
        UserDefaults.standard.removeObject(forKey: "musicplayer.lookup.recentArtists")
    }

    @MainActor
    func refreshBuzzingAlbumsIfNeeded(force: Bool = false) async {
        if !force, !buzzingAlbums.isEmpty,
           let last = lastBuzzingAlbumsRefreshedAt,
           Date().timeIntervalSince(last) < 60 * 30 {
            return
        }
        guard !isLoadingBuzzingAlbums else { return }
        isLoadingBuzzingAlbums = true
        defer { isLoadingBuzzingAlbums = false }

        let fetched = await Self.fetchBuzzingAlbumsFeed()
        if !fetched.isEmpty {
            buzzingAlbums = fetched
            lastBuzzingAlbumsRefreshedAt = Date()
        }
    }

    nonisolated private static func fetchBuzzingAlbumsFeed() async -> [ArtistReleaseItem] {
        guard let url = URL(string: "https://rss.marketingtools.apple.com/api/v2/us/music/most-played/20/albums.json") else {
            return []
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let feed = root["feed"] as? [String: Any],
              let results = feed["results"] as? [[String: Any]] else {
            return []
        }

        let isoFmt = DateFormatter()
        isoFmt.dateFormat = "yyyy-MM-dd"
        isoFmt.locale = Locale(identifier: "en_US_POSIX")

        var out: [ArtistReleaseItem] = []
        var seenIDs = Set<Int>()
        for entry in results {
            guard let idStr = entry["id"] as? String,
                  let collectionId = Int(idStr),
                  seenIDs.insert(collectionId).inserted,
                  let title = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty,
                  let artist = (entry["artistName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !artist.isEmpty,
                  artist.lowercased() != "various artists",
                  !isBlockedCompilationTitle(title) else {
                continue
            }
            let artRaw = (entry["artworkUrl100"] as? String)?.replacingOccurrences(of: "100x100", with: "600x600")
            let releaseDateStr = entry["releaseDate"] as? String
            let parsedDate = releaseDateStr.flatMap { isoFmt.date(from: $0) }
            let yearText = releaseDateStr.map { String($0.prefix(4)) } ?? ""
            let genres = (entry["genres"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
            let primaryGenre = genres?.first(where: { $0.lowercased() != "music" }) ?? genres?.first

            out.append(ArtistReleaseItem(
                collectionId: collectionId,
                title: title,
                artistName: artist,
                releaseDate: parsedDate,
                releaseYearText: yearText,
                artworkURL: artRaw.flatMap(URL.init(string:)),
                trackCount: 0,
                genre: primaryGenre,
                isSingleOrEP: title.lowercased().contains(" - single")
            ))
            if out.count >= 12 { break }
        }
        return out
    }

    func searchCatalog(query: String) async -> LookupCatalogResults {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2,
              let encoded = LookupOtherResultsService.queryEncoded(trimmed) else {
            return LookupCatalogResults(artists: [], albums: [], songs: [])
        }

        let matchedGenre = LookupGenreCatalog.match(query: trimmed)

        async let artistsTask = Self.searchITunesArtists(encoded: encoded)
        async let albumsTask = Self.searchITunesAlbums(encoded: encoded)
        async let songsTask = Self.searchITunesSongs(encoded: encoded, limit: 25)
        async let deezerTask = Self.searchDeezerCatalog(encoded: encoded)
        async let deezerAlbumsTask = OfficialCatalogSearch.searchDeezerAlbums(encoded: encoded)
        async let deezerArtistsTask = OfficialCatalogSearch.searchDeezerArtists(encoded: encoded)
        async let genreTracksTask: [LookupSongMatch] = {
            if let matchedGenre {
                return await Self.fetchGenrePopularTracks(for: matchedGenre)
            }
            return []
        }()
        let (appleArtists, appleAlbums, appleSongs, deezer, genreTracks) = await (artistsTask, albumsTask, songsTask, deezerTask, genreTracksTask)
        let (deezerAlbums, deezerArtists) = await (deezerAlbumsTask, deezerArtistsTask)
        let addedArtists = OfficialCatalogSearch.missingArtists(deezerArtists, from: appleArtists, query: trimmed)
        let remoteArtists = addedArtists + (appleArtists ?? [])
        let isArtistSearch = OfficialCatalogSearch.isArtistSearch(trimmed, deezerArtists: deezerArtists)
        let addedAlbums = appleAlbums.map {
            OfficialCatalogSearch.missingAlbums(
                deezerAlbums, from: $0, query: trimmed,
                isArtistSearch: isArtistSearch, deezerSongs: deezer.songs, ranks: deezer.ranks
            )
        } ?? []
        let albums = appleAlbums.map { $0 + addedAlbums } ?? OfficialCatalogSearch.missingReleases(deezerAlbums, from: [])
        let songs = appleSongs ?? deezer.songs

        // Enrich artist matches with cached artist artwork or matching album/song artwork.
        var artByArtistKey: [String: URL] = [:]
        for album in albums {
            let k = ArtistDatabase.normalizeLookupKey(album.artistName)
            if artByArtistKey[k] == nil, let url = album.artworkURL {
                artByArtistKey[k] = url
            }
        }
        for song in songs {
            let k = ArtistDatabase.normalizeLookupKey(song.artistName)
            if artByArtistKey[k] == nil, let url = song.artworkURL {
                artByArtistKey[k] = url
            }
        }

        let (cachedArtistsSnapshot, cachedImageURLByKey) = await MainActor.run {
            (self.artists, self.snapshotArtistImageURLs())
        }

        var mergedArtists: [LookupArtistMatch] = []
        var seenArtistKeys = Set<String>()
        for a in remoteArtists {
            let k = ArtistDatabase.normalizeLookupKey(a.name)
            guard !k.isEmpty, seenArtistKeys.insert(k).inserted else { continue }
            let cachedArt = cachedImageURLByKey[k].flatMap(URL.init(string:))
            mergedArtists.append(LookupArtistMatch(
                name: a.name,
                genre: a.genre ?? ArtistDatabase.genre(forArtist: a.name),
                iTunesArtistID: a.iTunesArtistID,
                artworkURL: a.artworkURL ?? cachedArt ?? artByArtistKey[k]
            ))
        }
        // Also surface matching local trending artists if remote search missed them.
        let lowerQuery = trimmed.lowercased()
        for rec in cachedArtistsSnapshot where rec.canonicalName.lowercased().contains(lowerQuery) {
            let k = rec.normalizedKey
            guard seenArtistKeys.insert(k).inserted else { continue }
            mergedArtists.append(LookupArtistMatch(
                name: rec.canonicalName,
                genre: rec.genre,
                iTunesArtistID: rec.iTunesArtistID,
                artworkURL: rec.imageURL ?? cachedImageURLByKey[k].flatMap(URL.init(string:))
            ))
            if mergedArtists.count >= 10 { break }
        }

        let queryLower = trimmed.lowercased()
        let allowCovers = queryLower.contains("cover") || queryLower.contains("karaoke") || queryLower.contains("tribute")
        let filteredAlbums = albums.filter {
            !Self.isUnofficialCoverOrTribute(title: $0.title, artist: $0.artistName, queryAllowsCover: allowCovers)
        }
        let merged = await OfficialCatalogSearch.officialSongs(
            query: trimmed, apple: appleSongs, deezer: deezer.songs, ranks: deezer.ranks, deezerAlbumIDs: deezer.albumIDs
        )
        let rankedSongs = Self.rankLookupSongs(merged.songs, query: trimmed, popularityRanks: deezer.ranks)
        let rankedAlbums = Self.rankLookupAlbums(filteredAlbums, query: trimmed)

        // Additions get their own room, so they never push one of Apple's results off the list.
        let finalArtists = Array(mergedArtists.prefix(8 + addedArtists.count))
        let finalAlbums = Array(rankedAlbums.prefix(8 + addedAlbums.count))
        let finalSongs = Array(rankedSongs.prefix(8 + merged.addedCount))
        // Albums added to an artist search don't change which section comes first.
        let draft = LookupCatalogResults(
            artists: finalArtists,
            albums: isArtistSearch ? finalAlbums.filter { !addedAlbums.contains($0) } : finalAlbums,
            songs: finalSongs,
            genreMatch: matchedGenre,
            genreTracks: genreTracks
        )
        var deezerArtistFanCounts: [String: Int] = [:]
        for dzArtist in deezerArtists {
            let key = ArtistDatabase.normalizeLookupKey(dzArtist.match.name)
            if !key.isEmpty {
                deezerArtistFanCounts[key] = max(deezerArtistFanCounts[key] ?? 0, dzArtist.fanCount)
            }
        }
        let order = Self.preferredLookupSectionOrder(
            query: trimmed,
            results: draft,
            deezerArtistFanCounts: deezerArtistFanCounts
        )

        return LookupCatalogResults(
            artists: finalArtists,
            albums: finalAlbums,
            songs: finalSongs,
            genreMatch: matchedGenre,
            genreTracks: genreTracks,
            sectionOrder: order
        )
    }

    /// Infers whether the user's Lookup query is targeting an Artist, a Song, or an Album so the
    /// most relevant section automatically appears at the top of Lookup results.
    nonisolated static func preferredLookupSectionOrder(
        query: String,
        results: LookupCatalogResults,
        deezerArtistFanCounts: [String: Int] = [:]
    ) -> [LookupResultSection] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let normQuery = ArtistDatabase.normalizeLookupKey(trimmed)
        let qWords = normQuery.split(separator: " ").map(String.init)
        let qWordSet = Set(qWords)
        guard !normQuery.isEmpty, !qWordSet.isEmpty else {
            return [.artists, .songs, .albums]
        }

        let lowerRaw = trimmed.lowercased()
        let hasByClause = lowerRaw.range(of: #"\s+by\s+"#, options: .regularExpression) != nil
        let hasSongHint = hasByClause
            || qWordSet.contains("song")
            || qWordSet.contains("track")
            || qWordSet.contains("lyrics")
            || qWordSet.contains("feat")
            || qWordSet.contains("ft")
        let hasAlbumHint = qWordSet.contains("album")
            || qWordSet.contains("ep")
            || qWordSet.contains("lp")
            || qWordSet.contains("mixtape")
            || qWordSet.contains("soundtrack")
            || qWordSet.contains("ost")
        let stopWords: Set<String> = ["by", "song", "track", "album", "ep", "lp", "the", "a", "an", "of"]
        let directKnownArtistKey = ArtistDatabase.lookup(trimmed).map { ArtistDatabase.normalizeLookupKey($0.canonicalName) }

        // 1. Score Artist intent
        var artistScore = 0
        for (idx, artist) in results.artists.prefix(4).enumerated() {
            let normA = ArtistDatabase.normalizeLookupKey(artist.name)
            guard !normA.isEmpty else { continue }
            let aWords = Set(normA.split(separator: " ").map(String.init))
            let isKnown = ArtistDatabase.lookup(artist.name) != nil
            let fanCount = deezerArtistFanCounts[normA] ?? 0
            var candidateScore = 0

            if normA == normQuery {
                candidateScore = isKnown ? 200 : (fanCount >= 10_000 ? 190 : 175)
            } else if let directKnownArtistKey, normA == directKnownArtistKey {
                candidateScore = 190
            } else if normA.hasPrefix(normQuery + " ") {
                candidateScore = isKnown ? 175 : 145
            } else if normQuery.count >= 3 && normA.hasPrefix(normQuery) {
                candidateScore = isKnown ? 150 : (artist.artworkURL != nil ? 120 : 95)
            } else if qWordSet.isSubset(of: aWords) {
                candidateScore = isKnown ? 120 : 95
            } else if !aWords.isEmpty && aWords.isSubset(of: qWordSet) && qWordSet.count > aWords.count {
                // Query includes artist name PLUS extra words (usually a song or album title).
                candidateScore = 20
            }
            candidateScore = max(0, candidateScore - idx * 14)
            if candidateScore > artistScore {
                artistScore = candidateScore
            }
        }
        if let directKnownArtistKey, artistScore < 185, !results.artists.isEmpty,
           results.artists.contains(where: { ArtistDatabase.normalizeLookupKey($0.name) == directKnownArtistKey }) {
            artistScore = 185
        }

        // 2. Score Song intent
        var songScore = 0
        for (idx, song) in results.songs.prefix(6).enumerated() {
            let coreTitle = splitCoreTitleAndSuffix(song.title).core
            let normTitle = ArtistDatabase.normalizeLookupKey(coreTitle)
            let normFullTitle = ArtistDatabase.normalizeLookupKey(song.title)
            let normArtist = ArtistDatabase.normalizeLookupKey(song.artistName)
            guard !normTitle.isEmpty else { continue }
            let tWords = Set(normTitle.split(separator: " ").map(String.init))
            let aWords = Set(normArtist.split(separator: " ").map(String.init))
            let isKnownArtist = ArtistDatabase.lookup(song.artistName) != nil

            let nonArtistQ = qWordSet.subtracting(aWords).subtracting(stopWords)
            let nonArtistTitleHits = nonArtistQ.intersection(tWords).count
            let artistHits = qWordSet.intersection(aWords).count
            let titleHits = qWordSet.intersection(tWords).count
            let significantTitleWords = tWords.subtracting(stopWords)

            var candidateScore = 0
            if normTitle == normQuery || normFullTitle == normQuery {
                candidateScore = isKnownArtist ? 185 : 170
            } else if nonArtistTitleHits >= 1 && artistHits >= 1 {
                // Combined "<song> <artist>" or "<artist> <song>" query (e.g. "Get Em High Kanye", "Roundabout Yes").
                let coversWholeTitle = !significantTitleWords.isEmpty && significantTitleWords.isSubset(of: qWordSet)
                candidateScore = (coversWholeTitle || nonArtistTitleHits >= 2) ? 230 : 205
            } else if lookupQueryMatch(title: song.title, artist: song.artistName, query: trimmed) == .titleAndArtist {
                // Same intent, spaced differently from the real title (e.g. "no stylist destroy" for "NOSTYLIST").
                candidateScore = 230
            } else if normQuery.count >= 4 && normTitle.hasPrefix(normQuery) {
                candidateScore = isKnownArtist ? 145 : 135
            } else if qWords.count >= 2 && nonArtistTitleHits >= 2 &&
                        Double(titleHits) / Double(max(1, qWordSet.subtracting(stopWords).count)) >= 0.6 {
                candidateScore = isKnownArtist ? 150 : 135
            }
            if candidateScore > 0 {
                candidateScore = max(0, candidateScore - idx * 6)
                if candidateScore > songScore {
                    songScore = candidateScore
                }
            }
        }
        if hasSongHint && !results.songs.isEmpty {
            songScore += 35
        }

        // 3. Score Album intent (full albums only so "- Single" rows never steal top spot from Songs)
        var albumScore = 0
        for (idx, album) in results.albums.prefix(5).enumerated() {
            let isFullAlbum = !album.isSingleOrEP && (album.trackCount == 0 || album.trackCount >= 4)
            guard isFullAlbum else { continue }
            let coreAlbum = splitCoreTitleAndSuffix(album.title).core
            let normAlbum = ArtistDatabase.normalizeLookupKey(coreAlbum)
            let normArtist = ArtistDatabase.normalizeLookupKey(album.artistName)
            guard !normAlbum.isEmpty else { continue }
            let alWords = Set(normAlbum.split(separator: " ").map(String.init))
            let aWords = Set(normArtist.split(separator: " ").map(String.init))
            let isKnownArtist = ArtistDatabase.lookup(album.artistName) != nil

            let nonArtistQ = qWordSet.subtracting(aWords).subtracting(stopWords)
            let nonArtistAlbumHits = nonArtistQ.intersection(alWords).count
            let artistHits = qWordSet.intersection(aWords).count
            let significantAlbumWords = alWords.subtracting(stopWords)

            var candidateScore = 0
            if normAlbum == normQuery {
                candidateScore = isKnownArtist ? 185 : 175
            } else if nonArtistAlbumHits >= 1 && artistHits >= 1 {
                let coversWholeAlbum = !significantAlbumWords.isEmpty && significantAlbumWords.isSubset(of: qWordSet)
                candidateScore = (coversWholeAlbum || nonArtistAlbumHits >= 2) ? 225 : 200
            } else if normQuery.count >= 4 && normAlbum.hasPrefix(normQuery) {
                candidateScore = isKnownArtist ? 140 : 130
            }
            if candidateScore > 0 {
                candidateScore = max(0, candidateScore - idx * 8)
                if candidateScore > albumScore {
                    albumScore = candidateScore
                }
            }
        }
        if hasAlbumHint && !results.albums.isEmpty {
            albumScore += 40
        }

        let scored: [(section: LookupResultSection, score: Int, tieBreak: Int)] = [
            (.artists, artistScore, 3),
            (.songs, songScore, 2),
            (.albums, albumScore, 1)
        ]
        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return lhs.tieBreak > rhs.tieBreak
        }.map(\.section)
    }

    /// Searches official catalog releases (Apple iTunes cross-checked with Deezer licensed popularity)
    /// and filters out unofficial uploads, karaoke/covers, live bootlegs, remixes, obscure unmarked covers,
    /// and duplicate compilation copies unless explicitly requested in the user's query. Official remasters are always kept.
    func searchOfficialSongs(query: String, limit: Int = 15) async -> [LookupSongMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2,
              let encoded = LookupOtherResultsService.queryEncoded(trimmed) else {
            return []
        }
        async let rawTask = Self.searchITunesSongs(encoded: encoded, limit: max(25, limit * 2))
        async let deezerTask = Self.searchDeezerCatalog(encoded: encoded)
        let (raw, deezer) = await (rawTask, deezerTask)
        let merged = await OfficialCatalogSearch.officialSongs(
            query: trimmed, apple: raw, deezer: deezer.songs, ranks: deezer.ranks, deezerAlbumIDs: deezer.albumIDs
        )
        let ranked = Self.rankLookupSongs(merged.songs, query: trimmed, popularityRanks: deezer.ranks)
        return Array(ranked.prefix(limit))
    }

    /// Splits a track title into its core song name and any version/edition suffix
    /// (parentheticals, brackets, `- Suffix`, `| Suffix`, or trailing `1983 Video` / `Official Video`).
    /// This keeps legitimate titles like "Live Forever" (Oasis) or "Video Games" (Lana Del Rey) safe
    /// while still catching "(Live at the Apollo)", "| 2017 Induction", "(Early Rough Mix)", etc.
    nonisolated static func splitCoreTitleAndSuffix(_ title: String) -> (core: String, suffix: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var suffixParts: [String] = []
        var working = trimmed

        // 1. Extract all (...) and [...] segments as suffix metadata
        if let regex = try? NSRegularExpression(pattern: "\\s*[\\(\\[]([^\\)\\]]+)[\\)\\]]") {
            let ns = working as NSString
            let matches = regex.matches(in: working, range: NSRange(location: 0, length: ns.length))
            for m in matches {
                suffixParts.append(ns.substring(with: m.range))
            }
            working = regex.stringByReplacingMatches(in: working, range: NSRange(location: 0, length: ns.length), withTemplate: " ")
        }

        // 2. Extract "| ..." pipe suffix (e.g. `"Owner of a Lonely Heart" | 2017 Induction`)
        if let pipeIdx = working.firstIndex(of: "|") {
            suffixParts.append(String(working[pipeIdx...]))
            working = String(working[..<pipeIdx])
        }

        // 3. Extract " - ..." dash suffix (e.g. `Song - Live`, `Song - 2009 Remaster`, `Song - Radio Edit`)
        if let dashRange = working.range(of: " - ") {
            suffixParts.append(String(working[dashRange.lowerBound...]))
            working = String(working[..<dashRange.lowerBound])
        }

        // 4. Extract trailing video/live tag without parens (e.g. `Owner Of A Lonely Heart 1983 Video`)
        if let videoRegex = try? NSRegularExpression(
            pattern: "\\s+(?:\\d{4}\\s+)?(?:official\\s+|music\\s+)?video\\s*$",
            options: [.caseInsensitive]
        ) {
            let ns = working as NSString
            let range = NSRange(location: 0, length: ns.length)
            if let m = videoRegex.firstMatch(in: working, range: range) {
                suffixParts.append(ns.substring(with: m.range))
                working = videoRegex.stringByReplacingMatches(in: working, range: range, withTemplate: "")
            }
        }

        let cleanCore = working
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        let combinedSuffix = suffixParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleanCore.isEmpty ? trimmed : cleanCore, combinedSuffix)
    }

    private nonisolated static func isExplicitLiveAlbumName(_ albumLower: String) -> Bool {
        guard !albumLower.isEmpty else { return false }
        let markers = [
            "live at ", "live from ", "live in ", "live on ",
            "(live", "[live", " - live", ": live",
            "live album", "live concert", "in concert", "live sessions", "live session", "mtv unplugged"
        ]
        return albumLower == "live"
            || albumLower.hasSuffix(" live")
            || markers.contains(where: { albumLower.contains($0) })
    }

    /// Returns true if a song is a non-studio alternate version (live, remix, rough mix, video,
    /// instrumental, acoustic, induction, vs. mashup, etc.) that wasn't explicitly asked for in `query`.
    /// Checks ONLY the version suffix, explicit live-album titles, and artist collaboration credit —
    /// NEVER penalizing genuine studio titles/albums like "Live Forever", "LONG.LIVE.A$AP", or "Video Games".
    /// Official remasters always pass.
    nonisolated static func hasDisallowedAlternateVersion(
        title: String,
        artist: String,
        album: String?,
        query: String
    ) -> Bool {
        let qLower = query.lowercased()
        let qWords = Set(qLower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let (_, suffix) = splitCoreTitleAndSuffix(title)
        let suffixLower = suffix.lowercased()
        let artistLower = artist.lowercased()
        let albumLower = (album ?? "").lowercased()

        let suffixWords = Set(suffixLower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let albumWords = Set(albumLower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let artistWords = Set(artistLower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))

        // Reject DJ mashups / vs. credits in artist name (e.g. "Max Graham Vs Yes") unless asked for.
        if (artistWords.contains("vs") || artistWords.contains("versus")) &&
            !(qWords.contains("vs") || qWords.contains("versus") || qWords.contains("remix")) {
            return true
        }

        // Check live albums via explicit live-album phrasing so studio albums like "LONG.LIVE.A$AP"
        // or "Live Through This" are never rejected.
        let userRequestedLive = ["live", "concert", "tour", "unplugged", "apollo", "mtv"].contains { qWords.contains($0) }
        if !userRequestedLive && isExplicitLiveAlbumName(albumLower) {
            return true
        }

        let conditionalMarkers: [(marker: String, queryTokens: [String], checkAlbum: Bool)] = [
            ("live", ["live", "concert", "tour", "unplugged", "apollo", "mtv"], false),
            ("concert", ["live", "concert"], true),
            ("unplugged", ["unplugged", "acoustic", "live"], true),
            ("induction", ["induction", "live", "hall"], true),
            ("hall of fame", ["induction", "live", "hall"], true),
            ("prince's trust", ["trust", "live"], true),
            ("at the apollo", ["apollo", "live"], true),
            ("at the rainbow", ["rainbow", "live"], true),
            ("remix", ["remix", "mix", "club", "dj", "dub"], false),
            ("club mix", ["remix", "mix", "club"], true),
            ("extended", ["extended", "mix", "remix"], false),
            ("dub", ["dub", "remix", "mix"], false),
            ("radio edit", ["radio", "edit"], false),
            ("acoustic", ["acoustic", "unplugged", "folk", "country", "classical", "jazz", "lofi"], true),
            ("instrumental", ["instrumental", "karaoke", "backing", "classical", "soundtrack", "ost", "lofi", "lo-fi", "jazz", "ambient", "piano", "scores", "chill"], true),
            ("backing track", ["backing", "instrumental", "karaoke"], true),
            ("demo", ["demo", "rough", "early"], false),
            ("rough mix", ["rough", "demo", "early"], false),
            ("early mix", ["early", "demo", "rough"], false),
            ("alternate", ["alternate", "alt", "version"], false),
            ("sped up", ["sped", "nightcore", "fast"], true),
            ("slowed", ["slowed", "reverb", "chopped"], true),
            ("nightcore", ["nightcore", "sped"], true),
            ("8d", ["8d"], true),
            ("mashup", ["mashup", "medley"], true),
            ("medley", ["medley", "mashup"], false),
            ("commentary", ["commentary", "interview"], true),
            ("interview", ["interview", "commentary"], true),
            ("re-recorded", ["rerecorded", "recorded"], false),
            ("video", ["video"], false),
            ("orchestral", ["orchestral", "symphonic", "orchestra", "classical", "soundtrack", "ost", "scores"], false),
            ("symphonic", ["symphonic", "orchestral", "classical", "soundtrack", "ost", "scores"], false),
            ("lullaby", ["lullaby"], true),
            ("8-bit", ["8bit", "chiptune"], true),
            ("ringtone", ["ringtone"], true),
            ("acapella", ["acapella", "cappella"], true),
            ("a cappella", ["acapella", "cappella"], true)
        ]

        for rule in conditionalMarkers {
            let userRequested = rule.queryTokens.contains { tok in
                tok.contains(" ") || tok.contains("-") ? qLower.contains(tok) : qWords.contains(tok)
            }
            if userRequested { continue }

            if rule.marker.contains(" ") || rule.marker.contains("-") {
                if suffixLower.contains(rule.marker) { return true }
                if rule.checkAlbum && albumLower.contains(rule.marker) { return true }
            } else {
                if suffixWords.contains(rule.marker) { return true }
                if rule.checkAlbum && albumWords.contains(rule.marker) { return true }
            }
        }
        return false
    }

    /// Keeps only official studio songs & official remasters unless the user explicitly searched
    /// for an alternate version (e.g. "live", "remix", "acoustic", "instrumental", "cover").
    /// Uses suffix-aware checks (so "Live Forever" passes!), collapses duplicate compilation copies
    /// while upgrading missing duration/artwork metadata, and suppresses obscure unmarked indie covers
    /// when a dominant official artist owns that song title.
    nonisolated static func filterOfficialSongs(
        _ songs: [LookupSongMatch],
        query: String,
        popularityRanks: [String: Int] = [:]
    ) -> [LookupSongMatch] {
        let qLower = query.lowercased()
        let qWords = Set(qLower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let allowCovers = qWords.contains("cover") || qWords.contains("covers") || qWords.contains("karaoke") || qWords.contains("tribute")

        var stage1: [(song: LookupSongMatch, normCore: String, normArtist: String)] = []
        var indexByOfficialKey: [String: Int] = [:]

        for song in songs {
            if isUnofficialCoverOrTribute(
                title: song.title,
                artist: song.artistName,
                album: song.albumName,
                queryAllowsCover: allowCovers
            ) {
                continue
            }

            if hasDisallowedAlternateVersion(
                title: song.title,
                artist: song.artistName,
                album: song.albumName,
                query: query
            ) {
                continue
            }

            let (coreTitle, suffix) = splitCoreTitleAndSuffix(song.title)
            let suffixLower = suffix.lowercased()
            let albumLower = (song.albumName ?? "").lowercased()
            let normCore = ArtistDatabase.normalizeLookupKey(coreTitle)
            let normArtist = ArtistDatabase.normalizeLookupKey(song.artistName)
            let versionBucket: String
            if suffixLower.contains("remaster") || song.title.lowercased().contains("remaster") {
                versionBucket = "remaster"
            } else if suffixLower.contains("live") || isExplicitLiveAlbumName(albumLower) {
                versionBucket = "live"
            } else if suffixLower.contains("remix") || suffixLower.contains("mix") {
                versionBucket = "remix"
            } else if suffixLower.contains("acoustic") || suffixLower.contains("unplugged") {
                versionBucket = "acoustic"
            } else if suffixLower.contains("instrumental") {
                versionBucket = "instrumental"
            } else {
                versionBucket = "studio"
            }
            let dedupeKey = "\(normCore)|\(normArtist)|\(versionBucket)"
            guard !normCore.isEmpty else { continue }
            if let existingIdx = indexByOfficialKey[dedupeKey] {
                let prev = stage1[existingIdx].song
                let upgradedDur = (prev.durationSeconds ?? 0) > 10 ? prev.durationSeconds : song.durationSeconds
                let upgradedArt = prev.artworkURL ?? song.artworkURL
                let upgradedAlbum = prev.albumName ?? song.albumName
                stage1[existingIdx].song = LookupSongMatch(
                    id: prev.id,
                    title: prev.title,
                    artistName: prev.artistName,
                    albumName: upgradedAlbum,
                    durationSeconds: upgradedDur,
                    artworkURL: upgradedArt,
                    sampleURL: prev.sampleURL ?? song.sampleURL
                )
                continue
            }

            indexByOfficialKey[dedupeKey] = stage1.count
            stage1.append((song, normCore, normArtist))
        }

        // Stage 2: Dominant-artist unmarked cover suppression (using licensed Deezer popularity ranks).
        // When multiple artists share the exact same song title (e.g., "Owner of a Lonely Heart" by Yes
        // vs an unmarked indie cover), drop low/unranked covers unless the user searched for that artist
        // or the second artist ALSO has genuinely high official popularity (e.g., Adele "Hello" + Lionel Richie "Hello").
        guard !allowCovers, !popularityRanks.isEmpty, stage1.count > 1 else {
            return stage1.map(\.song)
        }

        func bestPopularityRank(normCore: String, normArtist: String, rawArtist: String) -> Int {
            let direct = popularityRanks["\(normCore)|\(normArtist)"] ?? 0
            if direct > 0 { return direct }
            var best = 0
            for primary in ArtistDatabase.splitAndCanonicalize(rawArtist) {
                let pk = ArtistDatabase.normalizeLookupKey(primary)
                let r = popularityRanks["\(normCore)|\(pk)"] ?? 0
                if r > best { best = r }
            }
            return best
        }

        var topRankByCoreTitle: [String: Int] = [:]
        for item in stage1 {
            let rank = bestPopularityRank(normCore: item.normCore, normArtist: item.normArtist, rawArtist: item.song.artistName)
            if rank > (topRankByCoreTitle[item.normCore] ?? 0) {
                topRankByCoreTitle[item.normCore] = rank
            }
        }

        let artistStopWords: Set<String> = [
            "the", "and", "of", "in", "a", "an", "to", "for", "on", "at", "by", "with", "from", "my", "your", "our", "is", "it", "be"
        ]
        return stage1.compactMap { item in
            let dominantRank = topRankByCoreTitle[item.normCore] ?? 0
            guard dominantRank >= 120_000 else { return item.song }

            let rank = bestPopularityRank(normCore: item.normCore, normArtist: item.normArtist, rawArtist: item.song.artistName)

            // Always keep if a non-stopword token of this artist (or its known aliases) was explicitly typed in the query.
            let artistTokens = Set(
                artistNameVariants(for: item.song.artistName)
                    .flatMap { $0.split(separator: " ").map(String.init) }
            ).subtracting(artistStopWords)
            let significantQWords = qWords.subtracting(artistStopWords)
            if !artistTokens.isEmpty && !artistTokens.intersection(significantQWords).isEmpty {
                return item.song
            }

            // Always keep genuinely popular independent songs with the same title (e.g. Adele & Lionel Richie "Hello").
            if rank >= 250_000 {
                return item.song
            }

            // Keep if this artist is at least 25% as popular as the dominant official release.
            let threshold = max(80_000, dominantRank / 4)
            return rank >= threshold ? item.song : nil
        }
    }

    /// How completely a search query names one specific song.
    enum LookupQueryMatch: Equatable {
        case none
        /// The whole query is the song title.
        case titleOnly
        /// The query is a title plus at least part of the artist's name, in either order.
        case titleAndArtist
    }

    /// Returns normalized forms of `artist`, its split credits, and any canonical name / aliases from `ArtistDatabase`.
    private nonisolated static func artistNameVariants(for artist: String) -> [String] {
        var variants: [String] = []
        var seen = Set<String>()
        func add(_ raw: String) {
            let norm = ArtistDatabase.normalizeLookupKey(raw)
            if !norm.isEmpty && seen.insert(norm).inserted {
                variants.append(norm)
            }
        }
        add(artist)
        if let entry = ArtistDatabase.lookup(artist) {
            add(entry.canonicalName)
            for alias in entry.aliases { add(alias) }
        }
        for part in ArtistDatabase.splitAndCanonicalize(artist) {
            add(part)
            if let entry = ArtistDatabase.lookup(part) {
                add(entry.canonicalName)
                for alias in entry.aliases { add(alias) }
            }
        }
        return variants
    }

    /// Matches a query to a song without caring where the spaces go or whether the artist's name is finished,
    /// so "no stylist destroy" finds "NOSTYLIST" by Destroy Lonely. Every word of the query has to be explained
    /// by the title or the artist; a song that only shares some words with the query is not a match.
    nonisolated static func lookupQueryMatch(title: String, artist: String, query: String) -> LookupQueryMatch {
        let words = ArtistDatabase.normalizeLookupKey(query).split(separator: " ").map(String.init)
        let (core, suffix) = splitCoreTitleAndSuffix(title)
        let compactTitle = ArtistDatabase.normalizeLookupKey(core).replacingOccurrences(of: " ", with: "")
        guard !words.isEmpty, !compactTitle.isEmpty else { return .none }
        // Checked first: "Acid Rap" is a whole title, not "Acid" by Chance the Rapper.
        if words.joined() == compactTitle { return .titleOnly }

        let artistVariants = artistNameVariants(for: artist)
        let compactArtists = artistVariants.map { $0.replacingOccurrences(of: " ", with: "") }
        // Featured artists are usually credited in the title: "President (feat. Ken Carson)".
        let creditWords = (artistVariants.joined(separator: " ") + " " + ArtistDatabase.normalizeLookupKey(suffix))
            .split(separator: " ").map(String.init)
        let connectors: Set<String> = ["by", "the", "and", "feat", "ft", "song"]

        func namesArtist(_ part: ArraySlice<String>) -> Bool {
            let significant = part.filter { !connectors.contains($0) }
            guard !significant.isEmpty else { return false }
            let compact = significant.joined()
            if compact.count >= 3, compactArtists.contains(where: { $0.hasPrefix(compact) }) { return true }
            if artistVariants.contains(significant.joined(separator: " ")) { return true }
            return significant.allSatisfy { word in
                creditWords.contains { $0 == word || (word.count >= 3 && $0.hasPrefix(word)) }
            }
        }
        func namesTitle(_ part: ArraySlice<String>) -> Bool {
            let compact = part.joined()
            return compact == compactTitle || (compact.count >= 4 && compactTitle.hasPrefix(compact))
        }

        for split in 1..<max(1, words.count) {
            let head = words[..<split]
            let tail = words[split...]
            if (namesTitle(head) && namesArtist(tail)) || (namesArtist(head) && namesTitle(tail)) {
                return .titleAndArtist
            }
        }
        return .none
    }

    /// `lookupQueryMatch` for a whole result list. A query that is really one name must not be split into a title
    /// and an artist: "Frank Ocean" is not "Frank" by Ocean Drive, and "Purple Rain" is not "Purple" by Rain.
    nonisolated static func lookupQueryMatches(
        _ songs: [LookupSongMatch],
        query: String,
        popularityRanks: [String: Int]
    ) -> [LookupQueryMatch] {
        let normQuery = ArtistDatabase.normalizeLookupKey(query)
        let compactQuery = normQuery.replacingOccurrences(of: " ", with: "")
        let isArtistName = ArtistDatabase.lookup(query) != nil
            || songs.contains { ArtistDatabase.normalizeLookupKey($0.artistName) == normQuery }

        // Popularity of the best-known song whose title is the entire query; nil when there is none.
        var wholeTitleRank: Int?
        for song in songs where lookupCompactCore(song.title) == compactQuery {
            wholeTitleRank = max(wholeTitleRank ?? 0, lookupPopularity(of: song, in: popularityRanks))
        }
        for (key, rank) in popularityRanks {
            let title = key.prefix { $0 != "|" }.replacingOccurrences(of: " ", with: "")
            if title == compactQuery { wholeTitleRank = max(wholeTitleRank ?? 0, rank) }
        }

        return songs.map { song in
            let match = lookupQueryMatch(title: song.title, artist: song.artistName, query: query)
            guard match == .titleAndArtist else { return match }
            if isArtistName { return .none }
            if let wholeTitleRank, lookupPopularity(of: song, in: popularityRanks) <= wholeTitleRank { return .none }
            return match
        }
    }

    nonisolated static func lookupCompactCore(_ title: String) -> String {
        ArtistDatabase.normalizeLookupKey(splitCoreTitleAndSuffix(title).core).replacingOccurrences(of: " ", with: "")
    }

    nonisolated static func lookupPopularity(of song: LookupSongMatch, in ranks: [String: Int]) -> Int {
        let core = ArtistDatabase.normalizeLookupKey(splitCoreTitleAndSuffix(song.title).core)
        return ranks["\(core)|\(ArtistDatabase.normalizeLookupKey(song.artistName))"] ?? 0
    }

    /// Adds official songs that Deezer found and Apple's search missed. Apple's search returns nothing for some
    /// released songs even when the title and artist are typed exactly, so it can't be the only source.
    /// Apple's own results are left exactly as `filterOfficialSongs` returns them.
    nonisolated static func mergeOfficialSongs(
        iTunes: [LookupSongMatch],
        deezer: [LookupSongMatch],
        query: String,
        popularityRanks: [String: Int]
    ) -> [LookupSongMatch] {
        let official = filterOfficialSongs(iTunes, query: query, popularityRanks: popularityRanks)
        let songs = filterOfficialSongs(deezer, query: query, popularityRanks: popularityRanks)
        let matches = lookupQueryMatches(songs, query: query, popularityRanks: popularityRanks)
        let candidates = zip(songs, matches).filter { $0.1 != .none }.map { song, match in
            (song: song, match: match, core: lookupCompactCore(song.title), rank: lookupPopularity(of: song, in: popularityRanks))
        }
        let topRankByTitle = Dictionary(candidates.map { ($0.core, $0.rank) }, uniquingKeysWith: max)

        let missing = candidates.filter { candidate in
            !official.contains {
                lookupCompactCore($0.title) == candidate.core
                    && ArtistDatabase.areArtistsCompatible($0.artistName, candidate.song.artistName)
            }
        }
        // Covers and lookalike uploads sit well below the real song of the same title.
        let named = missing.filter { $0.match == .titleAndArtist && $0.rank >= (topRankByTitle[$0.core] ?? 0) / 5 }
        // With only a title typed, many artists can share it: add just the two biggest hits by known artists.
        let titleOnly = missing
            .filter { candidate in
                candidate.match == .titleOnly
                    && candidate.rank >= max(200_000, (topRankByTitle[candidate.core] ?? 0) / 2)
                    && ArtistDatabase.lookup(candidate.song.artistName) != nil
            }
            .sorted { $0.rank > $1.rank }
            .prefix(2)
        let additions = (named + titleOnly).map(\.song)
        return official + additions
    }

    /// Searches Deezer's official licensed track catalog. Returns the songs themselves, plus exact popularity ranks
    /// (`"normCoreTitle|normArtist" -> rank`) used to suppress obscure unmarked covers and rank official hits #1.
    nonisolated private static func searchDeezerCatalog(
        encoded: String
    ) async -> (songs: [LookupSongMatch], ranks: [String: Int], albumIDs: [String: Int]) {
        guard let url = URL(string: "https://api.deezer.com/search/track?q=\(encoded)&limit=25") else {
            return ([], [:], [:])
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 4.5
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["data"] as? [[String: Any]] else {
            return ([], [:], [:])
        }
        let catalog = parseDeezerCatalogRows(rows)
        var albumIDs: [String: Int] = [:]
        for row in rows {
            guard let id = (row["id"] as? NSNumber)?.stringValue,
                  let albumID = ((row["album"] as? [String: Any])?["id"] as? NSNumber)?.intValue else { continue }
            albumIDs["\(deezerSearchIDPrefix)-\(id)"] = albumID
        }
        return (catalog.songs, catalog.ranks, albumIDs)
    }

    nonisolated static let deezerSearchIDPrefix = "dz-search"

    nonisolated static func parseDeezerCatalogRows(_ rows: [[String: Any]]) -> (songs: [LookupSongMatch], ranks: [String: Int]) {
        var ranks: [String: Int] = [:]
        for row in rows {
            guard let title = row["title"] as? String, !title.isEmpty,
                  let artist = (row["artist"] as? [String: Any])?["name"] as? String, !artist.isEmpty,
                  let rank = (row["rank"] as? NSNumber)?.intValue, rank > 0 else { continue }
            let (core, _) = splitCoreTitleAndSuffix(title)
            let key = "\(ArtistDatabase.normalizeLookupKey(core))|\(ArtistDatabase.normalizeLookupKey(artist))"
            if rank > (ranks[key] ?? 0) {
                ranks[key] = rank
            }
        }
        return (parseDeezerTracks(rows, idPrefix: deezerSearchIDPrefix), ranks)
    }

    /// Fetches a large randomized pool (40–80 tracks) of real popular songs in the matched genre
    /// by combining Apple iTunes Genre Top Songs RSS, Deezer Genre Charts, and curated iTunes queries.
    nonisolated static func fetchGenrePopularTracks(for genre: LookupGenreMatch) async -> [LookupSongMatch] {
        async let itunesRSS: [LookupSongMatch] = {
            guard let gid = genre.iTunesGenreID else { return [] }
            return await fetchITunesGenreRSSTracks(genreID: gid)
        }()
        async let deezerChart: [LookupSongMatch] = {
            guard let did = genre.deezerGenreID else { return [] }
            return await fetchDeezerGenreChartTracks(genreID: did)
        }()
        async let searchFallback: [LookupSongMatch] = {
            guard genre.iTunesGenreID == nil || genre.searchTerms.count >= 2 else { return [] }
            let terms = Array(genre.searchTerms.prefix(2))
            return await withTaskGroup(of: (Int, [LookupSongMatch]).self) { group in
                for (index, term) in terms.enumerated() {
                    group.addTask {
                        guard let enc = LookupOtherResultsService.queryEncoded(term) else { return (index, []) }
                        let hits = await searchITunesSongs(encoded: enc) ?? []
                        return (index, hits)
                    }
                }
                var byIndex: [Int: [LookupSongMatch]] = [:]
                for await (index, hits) in group {
                    byIndex[index] = hits
                }
                return terms.indices.flatMap { byIndex[$0] ?? [] }
            }
        }()

        let (rss, dz, fb) = await (itunesRSS, deezerChart, searchFallback)
        // Prefer Deezer & iTunes Search entries first (they always carry full-track durations) before RSS entries.
        let pool = dz + fb + rss
        var deduped = Self.filterOfficialSongs(pool, query: genre.displayName)
        deduped.shuffle()
        return Array(deduped.prefix(65))
    }

    nonisolated private static func fetchITunesGenreRSSTracks(genreID: Int) async -> [LookupSongMatch] {
        guard let url = URL(string: "https://itunes.apple.com/us/rss/topsongs/limit=50/genre=\(genreID)/json") else {
            return []
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 7
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let feed = json["feed"] as? [String: Any],
              let entries = feed["entry"] as? [[String: Any]] else {
            return []
        }

        // Apple's RSS feed only includes the 30-second Store preview clip duration (`im:duration = 30000`)
        // on enclosure links — NOT the real song length. Batch-resolve true full-track `trackTimeMillis`
        // for all 50 RSS track IDs in a single fast iTunes Lookup request.
        let numericTrackIDs: [String] = entries.compactMap { entry in
            guard let rawID = ((entry["id"] as? [String: Any])?["attributes"] as? [String: Any])?["im:id"] as? String,
                  !rawID.isEmpty,
                  rawID.allSatisfy(\.isNumber) else {
                return nil
            }
            return rawID
        }
        let realDurations = await fetchITunesBatchTrackDurations(trackIDs: numericTrackIDs)
        return parseITunesGenreRSSEntries(entries, realDurationsByTrackID: realDurations)
    }

    /// Batch-fetches true full-track durations (`trackTimeMillis / 1000`) from iTunes Lookup API
    /// for up to 50 track IDs in a single request.
    nonisolated private static func fetchITunesBatchTrackDurations(trackIDs: [String]) async -> [String: Double] {
        let uniqueIDs = Array(NSOrderedSet(array: trackIDs).array.compactMap { $0 as? String }.prefix(50))
        guard !uniqueIDs.isEmpty,
              let url = URL(string: "https://itunes.apple.com/lookup?id=\(uniqueIDs.joined(separator: ","))&entity=song") else {
            return [:]
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["results"] as? [[String: Any]] else {
            return [:]
        }
        var durationsByID: [String: Double] = [:]
        for row in rows {
            guard let tidNum = row["trackId"] as? NSNumber,
                  let dur = validITunesMillisDuration(from: row["trackTimeMillis"]) else {
                continue
            }
            durationsByID[tidNum.stringValue] = dur
        }
        return durationsByID
    }

    /// Parses Apple iTunes Genre RSS entries, strictly ignoring 30-second preview enclosure `im:duration`
    /// fields and using verified full-track durations from `realDurationsByTrackID` when available.
    nonisolated static func parseITunesGenreRSSEntries(
        _ entries: [[String: Any]],
        realDurationsByTrackID: [String: Double] = [:]
    ) -> [LookupSongMatch] {
        var out: [LookupSongMatch] = []
        for entry in entries {
            let title = (entry["im:name"] as? [String: Any])?["label"] as? String ?? ""
            let artist = (entry["im:artist"] as? [String: Any])?["label"] as? String ?? ""
            guard !title.isEmpty, !artist.isEmpty else { continue }
            let album = ((entry["im:collection"] as? [String: Any])?["im:name"] as? [String: Any])?["label"] as? String
            let rawTrackID = ((entry["id"] as? [String: Any])?["attributes"] as? [String: Any])?["im:id"] as? String
            let idVal = rawTrackID ?? "\(title)|\(artist)"
            let images = entry["im:image"] as? [[String: Any]] ?? []
            let rawArt = (images.last?["label"] as? String)
                .map { $0.replacingOccurrences(of: "170x170bb", with: "600x600bb").replacingOccurrences(of: "100x100bb", with: "600x600bb") }
            // Never read `entry["link"][*]["im:duration"]`: that field is Apple's 30-second Store preview clip length!
            let durationSecs = rawTrackID.flatMap { realDurationsByTrackID[$0] }
            out.append(LookupSongMatch(
                id: "itunes-rss-\(idVal)",
                title: title,
                artistName: artist,
                albumName: album,
                durationSeconds: durationSecs,
                artworkURL: rawArt.flatMap(URL.init(string:))
            ))
        }
        return out
    }

    nonisolated private static func fetchDeezerGenreChartTracks(genreID: Int) async -> [LookupSongMatch] {
        guard let url = URL(string: "https://api.deezer.com/chart/\(genreID)/tracks?limit=50") else {
            return []
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 7
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = json["data"] as? [[String: Any]] else {
            return []
        }

        return parseDeezerTracks(rows, idPrefix: "dz-genre")
    }

    nonisolated private static func parseDeezerTracks(_ rows: [[String: Any]], idPrefix: String) -> [LookupSongMatch] {
        var out: [LookupSongMatch] = []
        for row in rows {
            let title = row["title"] as? String ?? ""
            let artistDict = row["artist"] as? [String: Any]
            let artist = artistDict?["name"] as? String ?? ""
            guard !title.isEmpty, !artist.isEmpty else { continue }
            let albumDict = row["album"] as? [String: Any]
            let album = albumDict?["title"] as? String
            let artStr = (albumDict?["cover_xl"] as? String)
                ?? (albumDict?["cover_big"] as? String)
                ?? (albumDict?["cover_medium"] as? String)
            let dur = validDeezerDuration(from: row)
            let rowID = (row["id"] as? NSNumber)?.stringValue ?? "\(title)|\(artist)"
            out.append(LookupSongMatch(
                id: "\(idPrefix)-\(rowID)",
                title: title,
                artistName: artist,
                albumName: album,
                durationSeconds: dur,
                artworkURL: artStr.flatMap(URL.init(string:)),
                sampleURL: (row["preview"] as? String).flatMap(URL.init(string:))
            ))
        }
        return out
    }

    /// Ranks Lookup song matches so queries like "Last Call Kanye West" always put Kanye West's
    /// "Last Call" above unrelated artists who happen to share the song title (e.g. "Fancy Feast").
    nonisolated static func rankLookupSongs(
        _ songs: [LookupSongMatch],
        query: String,
        popularityRanks: [String: Int] = [:]
    ) -> [LookupSongMatch] {
        let normQuery = ArtistDatabase.normalizeLookupKey(query)
        let rawTokens = normQuery.split(separator: " ").map(String.init)
        let filteredTokens = rawTokens.filter { $0.count >= 2 }
        let queryTokens = Set(filteredTokens.isEmpty ? rawTokens : filteredTokens)
        guard !queryTokens.isEmpty, songs.count > 1 else { return songs }

        // A song the whole query names goes above songs that only share words with it.
        let matches = lookupQueryMatches(songs, query: query, popularityRanks: popularityRanks)
        let matchBonus = zip(songs, matches).map { song, match -> Int in
            switch match {
            case .titleAndArtist: return 200
            // lookupItemScore already rewards an exact title; this covers one that differs only in spacing.
            case .titleOnly:
                let core = ArtistDatabase.normalizeLookupKey(splitCoreTitleAndSuffix(song.title).core)
                return core == normQuery ? 0 : 60
            case .none: return 0
            }
        }

        return songs.enumerated().sorted { lhs, rhs in
            let lCore = splitCoreTitleAndSuffix(lhs.element.title).core
            let rCore = splitCoreTitleAndSuffix(rhs.element.title).core
            let lPop = popularityRanks["\(ArtistDatabase.normalizeLookupKey(lCore))|\(ArtistDatabase.normalizeLookupKey(lhs.element.artistName))"] ?? 0
            let rPop = popularityRanks["\(ArtistDatabase.normalizeLookupKey(rCore))|\(ArtistDatabase.normalizeLookupKey(rhs.element.artistName))"] ?? 0
            let lScore = lookupItemScore(title: lhs.element.title, artist: lhs.element.artistName, normQuery: normQuery, queryTokens: queryTokens, originalIndex: lhs.offset) + min(120, lPop / 8_000) + matchBonus[lhs.offset]
            let rScore = lookupItemScore(title: rhs.element.title, artist: rhs.element.artistName, normQuery: normQuery, queryTokens: queryTokens, originalIndex: rhs.offset) + min(120, rPop / 8_000) + matchBonus[rhs.offset]
            return lScore > rScore
        }.map(\.element)
    }

    nonisolated static func rankLookupAlbums(_ albums: [ArtistReleaseItem], query: String) -> [ArtistReleaseItem] {
        let normQuery = ArtistDatabase.normalizeLookupKey(query)
        let rawTokens = normQuery.split(separator: " ").map(String.init)
        let filteredTokens = rawTokens.filter { $0.count >= 2 }
        let queryTokens = Set(filteredTokens.isEmpty ? rawTokens : filteredTokens)
        guard !queryTokens.isEmpty, albums.count > 1 else { return albums }

        return albums.enumerated().sorted { lhs, rhs in
            let lScore = lookupItemScore(title: lhs.element.title, artist: lhs.element.artistName, normQuery: normQuery, queryTokens: queryTokens, originalIndex: lhs.offset)
            let rScore = lookupItemScore(title: rhs.element.title, artist: rhs.element.artistName, normQuery: normQuery, queryTokens: queryTokens, originalIndex: rhs.offset)
            return lScore > rScore
        }.map(\.element)
    }

    private nonisolated static func lookupItemScore(
        title: String,
        artist: String,
        normQuery: String,
        queryTokens: Set<String>,
        originalIndex: Int
    ) -> Int {
        let normCore = ArtistDatabase.normalizeLookupKey(splitCoreTitleAndSuffix(title).core)
        let normTitle = ArtistDatabase.normalizeLookupKey(title)
        let normArtist = ArtistDatabase.normalizeLookupKey(artist)
        let titleTokens = Set(normTitle.split(separator: " ").map(String.init))
        let artistTokens = Set(normArtist.split(separator: " ").map(String.init))
        let titleHits = queryTokens.intersection(titleTokens).count
        let artistHits = queryTokens.intersection(artistTokens).count
        var score = (titleHits * 25) + (artistHits * 45)
        if !normCore.isEmpty && (normCore == normQuery || normTitle == normQuery) {
            score += 40
        }
        // Huge bonus when BOTH song/album title AND artist match tokens from the user's query!
        if titleHits > 0 && artistHits > 0 {
            score += 100
        }
        // Bonus if every token of the artist name appears in the query (e.g. "kanye west").
        if !artistTokens.isEmpty && artistTokens.isSubset(of: queryTokens) {
            score += 60
        }
        if ArtistDatabase.genre(forArtist: artist) != nil {
            score += 15
        }
        score -= originalIndex * 2
        return score
    }

    // These three return nil when Apple didn't answer, so another source can stand in.

    private static func searchITunesArtists(encoded: String) async -> [LookupArtistMatch]? {
        guard let url = URL(string: "https://itunes.apple.com/search?term=\(encoded)&media=music&entity=musicArtist&limit=8") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]] else {
            return nil
        }
        return results.compactMap { row in
            guard let name = (row["artistName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { return nil }
            let id = row["artistId"] as? Int
            let genre = row["primaryGenreName"] as? String
            return LookupArtistMatch(name: name, genre: genre, iTunesArtistID: id, artworkURL: nil)
        }
    }

    private static func searchITunesAlbums(encoded: String) async -> [ArtistReleaseItem]? {
        guard let url = URL(string: "https://itunes.apple.com/search?term=\(encoded)&media=music&entity=album&limit=10") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]] else {
            return nil
        }
        let iso = ISO8601DateFormatter()
        var seen = Set<Int>()
        return results.compactMap { row in
            guard let cid = row["collectionId"] as? Int,
                  seen.insert(cid).inserted,
                  let title = (row["collectionName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty,
                  let artist = (row["artistName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !artist.isEmpty else { return nil }
            let art = (row["artworkUrl100"] as? String)?.replacingOccurrences(of: "100x100", with: "600x600")
            let dateStr = row["releaseDate"] as? String
            let parsedDate = dateStr.flatMap { iso.date(from: $0) }
            let yearText = dateStr.map { String($0.prefix(4)) } ?? ""
            let trackCount = row["trackCount"] as? Int ?? 0
            let genre = row["primaryGenreName"] as? String
            let isSingle = title.lowercased().contains("- single") || (trackCount > 0 && trackCount <= 3)
            return ArtistReleaseItem(
                collectionId: cid,
                title: title,
                artistName: artist,
                releaseDate: parsedDate,
                releaseYearText: yearText,
                artworkURL: art.flatMap(URL.init(string:)),
                trackCount: trackCount,
                genre: genre,
                isSingleOrEP: isSingle
            )
        }
    }

    private static func searchITunesSongs(encoded: String, limit: Int = 20) async -> [LookupSongMatch]? {
        guard let url = URL(string: "https://itunes.apple.com/search?term=\(encoded)&media=music&entity=song&limit=\(max(8, min(50, limit)))") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]] else {
            return nil
        }
        var seenTrackIDs = Set<String>()
        return results.compactMap { row in
            guard let title = (row["trackName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty,
                  let artist = (row["artistName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !artist.isEmpty else { return nil }
            let album = row["collectionName"] as? String
            let fallbackKey = "\(ArtistDatabase.normalizeLookupKey(title))|\(ArtistDatabase.normalizeLookupKey(artist))|\(ArtistDatabase.normalizeLookupKey(album ?? ""))"
            let tid = (row["trackId"] as? Int).map(String.init) ?? fallbackKey
            // Dedup only by trackId (or exact title+artist+album) so filterOfficialSongs sees studio rows
            // even when a live/compilation/karaoke row of the same title/artist appeared earlier in results.
            guard seenTrackIDs.insert(tid).inserted else { return nil }
            let dur = validITunesMillisDuration(from: row["trackTimeMillis"])
            let art = (row["artworkUrl100"] as? String)?.replacingOccurrences(of: "100x100", with: "600x600")
            return LookupSongMatch(
                id: tid,
                title: title,
                artistName: artist,
                albumName: album,
                durationSeconds: dur,
                artworkURL: art.flatMap(URL.init(string:)),
                sampleURL: (row["previewUrl"] as? String).flatMap(URL.init(string:))
            )
        }
    }

    // MARK: - Persistence

    private func saveToDisk() {
        let snapshot = TrendingArtistsPersistedState(
            artists: artists,
            lastRefreshedAt: lastRefreshedAt,
            autoMonthlyRefresh: _autoDailyRefresh,
            autoDailyRefresh: _autoDailyRefresh,
            artistImageURLByKey: snapshotArtistImageURLs(),
            trendingSongs: trendingSongs,
            lastSongsRefreshedAt: lastSongsRefreshedAt
        )
        let targetURL = storageFileURL
        diskQueue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(snapshot) else { return }
            try? data.write(to: targetURL, options: [.atomic])
        }
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storageFileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if var decoded = try? decoder.decode(TrendingArtistsPersistedState.self, from: data) {
            let originalCount = decoded.artists.count
            decoded.artists.removeAll { Self.shouldPrunePersistedArtist($0) }
            artists = decoded.artists
            lastRefreshedAt = decoded.lastRefreshedAt
            _autoDailyRefresh = decoded.autoDailyRefresh ?? decoded.autoMonthlyRefresh
            trendingSongs = decoded.trendingSongs ?? []
            lastSongsRefreshedAt = decoded.lastSongsRefreshedAt
            var loadedImages = decoded.artistImageURLByKey ?? [:]
            for rec in decoded.artists {
                if let img = rec.imageURLString, !img.isEmpty, loadedImages[rec.normalizedKey] == nil {
                    loadedImages[rec.normalizedKey] = img
                }
            }
            mergeArtistImageURLs(loadedImages, overwriteExisting: true)
            if decoded.artists.count != originalCount {
                saveToDisk()
            }
        }
    }
}

/// Persisted recent song search history shared across Lookup, Group Playlist Add Songs, and Jam Queue Add Songs.
@MainActor
@Observable
final class SongSearchHistoryStore {
    static let shared = SongSearchHistoryStore()

    private static let defaultsKey = "musicplayer.songSearchHistory.v1"
    private static let maxEntries = 15

    var entries: [String] = []

    private init() {
        if let saved = UserDefaults.standard.stringArray(forKey: Self.defaultsKey) {
            entries = saved
        }
    }

    func record(_ rawQuery: String) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return }
        entries.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        entries.insert(trimmed, at: 0)
        if entries.count > Self.maxEntries {
            entries = Array(entries.prefix(Self.maxEntries))
        }
        persist()
    }

    func remove(_ query: String) {
        entries.removeAll { $0.caseInsensitiveCompare(query) == .orderedSame }
        persist()
    }

    func clearAll() {
        entries.removeAll()
        persist()
    }

    func filtered(matching rawQuery: String) -> [String] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return entries }
        return entries.filter { $0.localizedCaseInsensitiveContains(trimmed) }
    }

    private func persist() {
        UserDefaults.standard.set(entries, forKey: Self.defaultsKey)
    }
}
