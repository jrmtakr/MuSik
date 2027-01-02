import Foundation
import Observation

/// One released song in an artist's catalog, with its search keys worked out once up front.
struct ArtistCatalogSong: Sendable {
    let song: ArtistTopSongItem
    /// Same song, same key: ignores features, remaster and explicit tags, but keeps "Pt. 2", "Live" and "Remix" apart.
    let identityKey: String
    let titleWords: [String]
    let compactTitle: String
    let compactCore: String
    /// Apple tags songs cut out of a DJ set "(Mixed)". They start and end mid-blend.
    let isDJMixCut: Bool

    init?(song: ArtistTopSongItem) {
        let normTitle = ArtistDatabase.normalizeLookupKey(song.title)
        guard !normTitle.isEmpty else { return nil }
        let core = TrendingArtistsService.splitCoreTitleAndSuffix(song.title).core
        isDJMixCut = song.title.range(of: #"(?i)[\(\[]mixed[\)\]]"#, options: .regularExpression) != nil
        let withoutBonusTag = song.title.replacingOccurrences(
            of: #"(?i)\s*[\(\[]\s*bonus(?:\s+track)?\s*[\)\]]"#, with: "", options: .regularExpression
        )
        let identity = ArtistDatabase.normalizedMatchCoreTitle(withoutBonusTag)

        self.song = song
        identityKey = identity.isEmpty ? normTitle : identity
        titleWords = normTitle.split(separator: " ").map(String.init)
        compactTitle = normTitle.replacingOccurrences(of: " ", with: "")
        compactCore = ArtistDatabase.normalizeLookupKey(core).replacingOccurrences(of: " ", with: "")
    }
}

/// The artist whose songs are being searched.
struct ArtistSongSearchTarget: Equatable, Sendable {
    let name: String
    let iTunesID: Int?
    let deezerID: Int?
}

/// Finds an artist's released songs by title. The artist page only lists a handful of songs, and neither store's
/// search returns every album track, so this reads the tracklists of the artist's releases as well.
enum ArtistSongSearch {
    // MARK: Matching

    /// Songs whose title fits `query`, best match first. Official studio versions only, unless the query asks for
    /// another version or the artist released nothing else under that title.
    static func search(
        _ catalog: [ArtistCatalogSong],
        query: String,
        artistName: String,
        limit: Int = 40
    ) -> [ArtistTopSongItem] {
        for words in queryVariants(query, artistName: artistName) {
            var matches = catalog.enumerated().compactMap { index, entry -> (entry: ArtistCatalogSong, score: Int, index: Int)? in
                let score = matchScore(entry, words: words)
                return score > 0 ? (entry, score, index) : nil
            }
            if matches.isEmpty { continue }
            // The catalog is ordered by popularity, so it breaks ties.
            matches.sort { ($0.score, $1.index) > ($1.score, $0.index) }

            let studio = matches.filter {
                !TrendingArtistsService.hasDisallowedAlternateVersion(
                    title: $0.entry.song.title,
                    artist: $0.entry.song.artistName,
                    album: $0.entry.song.albumTitle,
                    query: query
                ) && ($0.entry.isDJMixCut == false || words.contains("mixed"))
            }
            var seen = Set<String>()
            return (studio.isEmpty ? matches : studio)
                .filter { seen.insert($0.entry.identityKey).inserted }
                .prefix(limit)
                .map(\.entry.song)
        }
        return []
    }

    /// True when the catalog holds a song with exactly the title that was typed.
    static func hasExactTitle(_ catalog: [ArtistCatalogSong], query: String, artistName: String) -> Bool {
        let titles = queryVariants(query, artistName: artistName).map { $0.joined() }
        return catalog.contains { titles.contains($0.compactCore) || titles.contains($0.compactTitle) }
    }

    /// The query as typed, then without the artist's name if it was typed too ("no stylist destroy").
    static func queryVariants(_ query: String, artistName: String) -> [[String]] {
        let words = ArtistDatabase.normalizeLookupKey(query).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [] }
        let compactArtist = ArtistDatabase.normalizeLookupKey(artistName).replacingOccurrences(of: " ", with: "")

        func namesArtist(_ part: ArraySlice<String>) -> Bool {
            let compact = (part.first == "by" ? part.dropFirst() : part).joined()
            return compact.count >= 3 && compactArtist.hasPrefix(compact)
        }
        var variants = [words]
        for split in 1..<max(1, words.count) {
            if namesArtist(words[split...]) { variants.append(Array(words[..<split])) }
            if namesArtist(words[..<split]) { variants.append(Array(words[split...])) }
        }
        return variants
    }

    static func matchScore(_ entry: ArtistCatalogSong, words: [String]) -> Int {
        let compact = words.joined()
        guard !compact.isEmpty else { return 0 }
        if entry.compactCore == compact || entry.compactTitle == compact { return 100 }
        if entry.compactCore.hasPrefix(compact) { return 80 }
        // One letter would otherwise match nearly every song.
        guard compact.count >= 2 else { return 0 }
        if words.allSatisfy({ word in entry.titleWords.contains { $0.hasPrefix(word) } }) { return 60 }
        guard compact.count >= 3 else { return 0 }
        if entry.compactTitle.contains(compact) { return 40 }
        // Small typos: one wrong letter, or two in a longer title.
        guard compact.count >= 5 else { return 0 }
        let allowed = compact.count >= 9 ? 2 : 1
        return isWithinEdits(allowed, typed: Array(compact), title: Array(entry.compactCore)) ? 20 : 0
    }

    /// Whether `typed` turns into `title`, or into the beginning of it, with at most `allowed` letter edits.
    private static func isWithinEdits(_ allowed: Int, typed: [Character], title: [Character]) -> Bool {
        guard title.count + allowed >= typed.count else { return false }
        let title = Array(title.prefix(typed.count + allowed))
        var previous = Array(0...title.count)
        for (i, letter) in typed.enumerated() {
            var current = [i + 1]
            for (j, other) in title.enumerated() {
                current.append(min(previous[j] + (letter == other ? 0 : 1), previous[j + 1] + 1, current[j] + 1))
            }
            guard (current.min() ?? 0) <= allowed else { return false }
            previous = current
        }
        return (previous.min() ?? .max) <= allowed
    }

    // MARK: Reading store results

    /// Keeps a song only if it is really by, or features, this artist, and isn't a cover or karaoke version.
    static func isOfficialSong(
        title: String,
        artist: String,
        album: String?,
        isListedUnderArtistID: Bool,
        hasDifferentArtistID: Bool,
        target: ArtistSongSearchTarget
    ) -> Bool {
        if isListedUnderArtistID {
            // Their own album can be called "Covers" or "Tribute"; only karaoke is never the real recording.
            let words = ArtistDatabase.normalizeLookupKey(title + " " + (album ?? "")).split(separator: " ")
            return !words.contains("karaoke")
        }
        if TrendingArtistsService.isUnofficialCoverOrTribute(title: title, artist: artist, album: album) { return false }
        if isFeatured(target.name, inTitle: title) { return true }
        // Another artist who happens to use the same name.
        if hasDifferentArtistID,
           ArtistDatabase.normalizeLookupKey(artist) == ArtistDatabase.normalizeLookupKey(target.name) {
            return false
        }
        return ArtistDatabase.areArtistsCompatible(artist, target.name)
    }

    static func isFeatured(_ artistName: String, inTitle title: String) -> Bool {
        guard let credit = title.range(
            of: #"(?i)(?:\b(?:feat\.?|ft\.?|featuring)\s+|[\(\[]with\s+).+$"#, options: .regularExpression
        ) else { return false }
        let name = ArtistDatabase.normalizeLookupKey(artistName)
        return !name.isEmpty && " \(ArtistDatabase.normalizeLookupKey(String(title[credit]))) ".contains(" \(name) ")
    }

    static func parseITunesRows(_ rows: [[String: Any]], target: ArtistSongSearchTarget) -> [ArtistCatalogSong] {
        rows.compactMap { row in
            guard (row["kind"] as? String)?.lowercased() == "song",
                  let title = row["trackName"] as? String else { return nil }
            let artist = (row["artistName"] as? String) ?? target.name
            let album = row["collectionName"] as? String
            let artistID = (row["artistId"] as? NSNumber)?.intValue
            let idsKnown = artistID != nil && target.iTunesID != nil
            guard isOfficialSong(
                title: title,
                artist: artist,
                album: album,
                isListedUnderArtistID: idsKnown && artistID == target.iTunesID,
                hasDifferentArtistID: idsKnown && artistID != target.iTunesID,
                target: target
            ) else { return nil }
            let artwork = (row["artworkUrl100"] as? String)?.replacingOccurrences(of: "100x100bb", with: "600x600bb")
            return ArtistCatalogSong(song: ArtistTopSongItem(
                title: title,
                artistName: artist,
                albumTitle: album,
                durationSeconds: TrendingArtistsService.validITunesMillisDuration(from: row["trackTimeMillis"]),
                artworkURL: artwork.flatMap { URL(string: $0) },
                previewURL: nil
            ))
        }
    }

    static func parseDeezerRows(_ rows: [[String: Any]], target: ArtistSongSearchTarget) -> [ArtistCatalogSong] {
        rows.compactMap { row in
            guard let title = row["title"] as? String,
                  let artistDict = row["artist"] as? [String: Any],
                  let artist = artistDict["name"] as? String, !artist.isEmpty else { return nil }
            let albumDict = row["album"] as? [String: Any]
            let album = albumDict?["title"] as? String
            let artistID = (artistDict["id"] as? NSNumber)?.intValue
            let contributorIDs = ((row["contributors"] as? [[String: Any]]) ?? [])
                .compactMap { ($0["id"] as? NSNumber)?.intValue }
            let idsKnown = artistID != nil && target.deezerID != nil
            let isListed = target.deezerID.map { artistID == $0 || contributorIDs.contains($0) } ?? false
            guard isOfficialSong(
                title: title,
                artist: artist,
                album: album,
                isListedUnderArtistID: isListed,
                hasDifferentArtistID: idsKnown && !isListed,
                target: target
            ) else { return nil }
            let artwork = (albumDict?["cover_big"] as? String) ?? (albumDict?["cover_medium"] as? String)
            return ArtistCatalogSong(song: ArtistTopSongItem(
                title: title,
                artistName: artist,
                albumTitle: album,
                durationSeconds: TrendingArtistsService.validDeezerDuration(from: row),
                artworkURL: artwork.flatMap { URL(string: $0) },
                previewURL: nil
            ))
        }
    }

    // MARK: Fetching

    /// The artist's most popular songs from both stores. Nil when neither store answered.
    static func fetchPopularSongs(target: ArtistSongSearchTarget) async -> [ArtistCatalogSong]? {
        async let deezerRows = target.deezerID.asyncRows { id in
            await fetchRows("https://api.deezer.com/artist/\(id)/top?limit=100", key: "data")
        }
        async let iTunesRows = target.iTunesID.asyncRows { id in
            await fetchRows("https://itunes.apple.com/lookup?id=\(id)&entity=song&limit=200", key: "results")
        }
        let (deezer, iTunes) = await (deezerRows, iTunesRows)
        guard deezer != nil || iTunes != nil else { return nil }
        return parseDeezerRows(deezer ?? [], target: target) + parseITunesRows(iTunes ?? [], target: target)
    }

    /// Groups positive iTunes release IDs so each lookup stays under `limit=200` (default cumulative `trackCount <= 160`
    /// or 8 albums per batch) and never silently truncates tracks.
    static func iTunesReleaseBatches(
        from releases: [ArtistReleaseItem],
        maxTracksPerBatch: Int = 160,
        maxAlbumsPerBatch: Int = 8
    ) -> [[Int]] {
        var batches: [[Int]] = []
        var currentBatch: [Int] = []
        var currentTracks = 0
        for release in releases where release.collectionId > 0 {
            let estimatedTracks = release.trackCount > 0 ? release.trackCount : (release.isSingleOrEP ? 3 : 12)
            if !currentBatch.isEmpty && (currentTracks + estimatedTracks > maxTracksPerBatch || currentBatch.count >= maxAlbumsPerBatch) {
                batches.append(currentBatch)
                currentBatch = []
                currentTracks = 0
            }
            currentBatch.append(release.collectionId)
            currentTracks += estimatedTracks
        }
        if !currentBatch.isEmpty {
            batches.append(currentBatch)
        }
        return batches
    }

    /// Every track on the given releases. Positive IDs are batched for iTunes Lookup (capped by track count and
    /// concurrency); negative IDs are Deezer releases fetched via `OfficialCatalogSearch.tracks(for:)`.
    /// Not complete when an iTunes batch request failed, so the caller can try again later.
    static func fetchReleaseSongs(
        iTunesReleases: [ArtistReleaseItem],
        deezerReleases: [ArtistReleaseItem],
        target: ArtistSongSearchTarget
    ) async -> (songs: [ArtistCatalogSong], isComplete: Bool) {
        let iTunesBatches = iTunesReleaseBatches(from: iTunesReleases)
        async let iTunesResult: (songs: [ArtistCatalogSong], succeededBatches: Int) = {
            guard !iTunesBatches.isEmpty else { return ([], 0) }
            return await withTaskGroup(of: (Int, [ArtistCatalogSong]?).self) { group in
                let maxConcurrent = 4
                var nextIndex = 0
                func enqueueNext() {
                    guard nextIndex < iTunesBatches.count else { return }
                    let index = nextIndex
                    let batch = iTunesBatches[index]
                    nextIndex += 1
                    group.addTask {
                        let ids = batch.map(String.init).joined(separator: ",")
                        let rows = await fetchRows("https://itunes.apple.com/lookup?id=\(ids)&entity=song&limit=200", key: "results")
                        return (index, rows.map { parseITunesRows($0, target: target) })
                    }
                }
                for _ in 0..<min(maxConcurrent, iTunesBatches.count) { enqueueNext() }
                var byBatch: [Int: [ArtistCatalogSong]] = [:]
                for await (index, songs) in group {
                    if let songs { byBatch[index] = songs }
                    enqueueNext()
                }
                return (iTunesBatches.indices.flatMap { byBatch[$0] ?? [] }, byBatch.count)
            }
        }()

        async let deezerResult: (songs: [ArtistCatalogSong], succeededReleases: Int) = {
            guard !deezerReleases.isEmpty else { return ([], 0) }
            return await withTaskGroup(of: (Int, [ArtistCatalogSong], Bool).self) { group in
                let maxConcurrent = 4
                var nextIndex = 0
                func enqueueNext() {
                    guard nextIndex < deezerReleases.count else { return }
                    let index = nextIndex
                    let release = deezerReleases[index]
                    nextIndex += 1
                    group.addTask {
                        let tracks = await OfficialCatalogSearch.tracks(for: release)
                        let converted = tracks.compactMap { track -> ArtistCatalogSong? in
                            let artist = track.artistName.isEmpty ? release.artistName : track.artistName
                            guard isOfficialSong(
                                title: track.title,
                                artist: artist,
                                album: release.title,
                                isListedUnderArtistID: true,
                                hasDifferentArtistID: false,
                                target: target
                            ) else { return nil }
                            return ArtistCatalogSong(song: ArtistTopSongItem(
                                title: track.title,
                                artistName: artist,
                                albumTitle: release.title,
                                durationSeconds: track.durationSeconds,
                                artworkURL: release.artworkURL,
                                previewURL: nil
                            ))
                        }
                        return (index, converted, !tracks.isEmpty)
                    }
                }
                for _ in 0..<min(maxConcurrent, deezerReleases.count) { enqueueNext() }
                var byIndex: [Int: [ArtistCatalogSong]] = [:]
                var succeeded = 0
                for await (index, songs, didFetch) in group {
                    byIndex[index] = songs
                    if didFetch { succeeded += 1 }
                    enqueueNext()
                }
                return (deezerReleases.indices.flatMap { byIndex[$0] ?? [] }, succeeded)
            }
        }()

        let (iTunes, deezer) = await (iTunesResult, deezerResult)
        let allITunesBatchesSucceeded = iTunes.succeededBatches == iTunesBatches.count
        let hadNetworkSuccess = iTunes.succeededBatches > 0 || deezer.succeededReleases > 0
        return (iTunes.songs + deezer.songs, allITunesBatchesSucceeded && hadNetworkSuccess)
    }

    /// Asks both stores for one song by this artist. Covers releases the artist page didn't load.
    static func fetchSongs(named query: String, target: ArtistSongSearchTarget) async -> [ArtistCatalogSong]? {
        guard let term = LookupOtherResultsService.queryEncoded("\(query) \(target.name)") else { return nil }
        async let iTunesRows = fetchRows("https://itunes.apple.com/search?media=music&entity=song&limit=50&term=\(term)", key: "results")
        async let deezerRows = fetchRows("https://api.deezer.com/search/track?limit=50&q=\(term)", key: "data")
        let (iTunes, deezer) = await (iTunesRows, deezerRows)
        guard iTunes != nil || deezer != nil else { return nil }
        return parseITunesRows(iTunes ?? [], target: target) + parseDeezerRows(deezer ?? [], target: target)
    }

    private static func fetchRows(_ address: String, key: String) async -> [[String: Any]]? {
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return root[key] as? [[String: Any]]
    }
}

private extension Optional where Wrapped == Int {
    func asyncRows(_ fetch: (Int) async -> [[String: Any]]?) async -> [[String: Any]]? {
        guard let self else { return nil }
        return await fetch(self)
    }
}

/// Drives the search bar on an artist page. Nothing is fetched until the bar is used.
@MainActor
@Observable
final class ArtistSongSearchModel {
    private(set) var results: [ArtistTopSongItem] = []
    private(set) var isSearching = false
    /// The stores couldn't be reached, so an empty result doesn't mean the song is missing.
    private(set) var couldNotLoad = false

    @ObservationIgnored private var target: ArtistSongSearchTarget?
    @ObservationIgnored private var releases: [ArtistReleaseItem] = []
    @ObservationIgnored private var catalog: [ArtistCatalogSong] = []
    @ObservationIgnored private var query = ""
    @ObservationIgnored private var hasPopularSongs = false
    @ObservationIgnored private var hasReleaseSongs = false
    @ObservationIgnored private var lookedUpQueries: Set<String> = []
    @ObservationIgnored private var lastLoadStart: Date?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    deinit {
        loadTask?.cancel()
        searchTask?.cancel()
    }

    func cancel() {
        loadTask?.cancel()
        searchTask?.cancel()
        loadTask = nil
        searchTask = nil
        if !(hasPopularSongs && hasReleaseSongs) {
            lastLoadStart = nil
        }
        isSearching = false
    }

    /// Starts loading the artist's songs, so they are usually ready by the time a title has been typed.
    func prepare(for profile: ArtistProfileBundle) {
        let newTarget = ArtistSongSearchTarget(
            name: profile.canonicalName,
            iTunesID: profile.iTunesArtistID,
            deezerID: profile.deezerArtistID
        )
        if newTarget != target {
            reset()
            target = newTarget
        }
        releases = profile.albums + profile.singlesAndEPs
        guard loadTask == nil, !(hasPopularSongs && hasReleaseSongs) else { return }
        let needsPopularSongs = !hasPopularSongs
        let iTunesReleases = !hasReleaseSongs ? releases.filter { $0.collectionId > 0 } : []
        let deezerReleases = !hasReleaseSongs ? releases.filter { $0.collectionId < 0 } : []
        let needsReleaseSongs = !iTunesReleases.isEmpty || !deezerReleases.isEmpty
        guard needsPopularSongs || needsReleaseSongs else { return }
        // This runs on every keystroke, and Apple blocks apps that retry too eagerly.
        if let lastLoadStart, Date.now.timeIntervalSince(lastLoadStart) < 15 { return }
        lastLoadStart = .now
        loadTask = Task { [weak self] in
            async let popularTask = needsPopularSongs ? ArtistSongSearch.fetchPopularSongs(target: newTarget) : nil
            async let releasesTask: (songs: [ArtistCatalogSong], isComplete: Bool)? = needsReleaseSongs
                ? ArtistSongSearch.fetchReleaseSongs(
                    iTunesReleases: iTunesReleases,
                    deezerReleases: deezerReleases,
                    target: newTarget
                )
                : nil

            let popular = await popularTask
            guard !Task.isCancelled else { return }
            let popularSucceeded = popular != nil
            if let popular {
                await self?.applyPopularSongs(popular, for: newTarget)
            }

            let releasesResult = await releasesTask
            guard !Task.isCancelled else { return }
            await self?.applyReleaseSongs(
                releasesResult,
                popularAttempted: needsPopularSongs,
                popularSucceeded: popularSucceeded,
                releaseAttempted: needsReleaseSongs,
                for: newTarget
            )
        }
    }

    func search(_ text: String, in profile: ArtistProfileBundle) {
        prepare(for: profile)
        searchTask?.cancel()
        query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let target else {
            results = []
            isSearching = false
            return
        }
        isSearching = true
        let text = query
        searchTask = Task { [weak self] in
            await self?.runSearch(text, target: target)
        }
    }

    private func reset() {
        loadTask?.cancel()
        searchTask?.cancel()
        loadTask = nil
        searchTask = nil
        lastLoadStart = nil
        catalog = []
        results = []
        query = ""
        lookedUpQueries = []
        hasPopularSongs = false
        hasReleaseSongs = false
        isSearching = false
        couldNotLoad = false
    }

    private func applyPopularSongs(_ popular: [ArtistCatalogSong], for target: ArtistSongSearchTarget) async {
        guard !Task.isCancelled, self.target == target else { return }
        hasPopularSongs = true
        // Popular songs go first because catalog order breaks ties.
        catalog = popular + catalog
        await showMatches()
    }

    private func applyReleaseSongs(
        _ releases: (songs: [ArtistCatalogSong], isComplete: Bool)?,
        popularAttempted: Bool,
        popularSucceeded: Bool,
        releaseAttempted: Bool,
        for target: ArtistSongSearchTarget
    ) async {
        guard !Task.isCancelled, self.target == target else { return }
        if let releases {
            if releases.isComplete {
                hasReleaseSongs = true
            }
            var seen = Set(catalog.map { "\($0.song.id)|\($0.song.albumTitle ?? "")" })
            for entry in releases.songs {
                let key = "\(entry.song.id)|\(entry.song.albumTitle ?? "")"
                if seen.insert(key).inserted {
                    catalog.append(entry)
                }
            }
        }
        let popularFailed = popularAttempted && !popularSucceeded
        let releaseFailed = releaseAttempted && !(releases?.isComplete ?? false)
        if popularFailed || releaseFailed || (!hasPopularSongs && !hasReleaseSongs) {
            lastLoadStart = nil
        }
        await showMatches()
        loadTask = nil
    }

    private func runSearch(_ text: String, target: ArtistSongSearchTarget) async {
        await showMatches()
        // Wait for a pause in typing before asking the stores.
        try? await Task.sleep(nanoseconds: 450_000_000)
        await loadTask?.value
        guard !Task.isCancelled else { return }

        var storesAnswered = hasPopularSongs || hasReleaseSongs
        let key = ArtistDatabase.normalizeLookupKey(text)
        if key.count >= 2, !lookedUpQueries.contains(key),
           !ArtistSongSearch.hasExactTitle(catalog, query: text, artistName: target.name) {
            let found = await ArtistSongSearch.fetchSongs(named: text, target: target)
            guard !Task.isCancelled else { return }
            if let found {
                storesAnswered = true
                lookedUpQueries.insert(key)
                catalog += found
            } else {
                storesAnswered = false
            }
        }
        await showMatches()
        guard !Task.isCancelled else { return }
        couldNotLoad = !storesAnswered
        isSearching = false
    }

    private func showMatches() async {
        guard let target, !query.isEmpty else { return }
        let (catalog, text) = (catalog, query)
        let found = await Task.detached(priority: .userInitiated) {
            ArtistSongSearch.search(catalog, query: text, artistName: target.name)
        }.value
        // Drop the answer if the text or the catalog has moved on; a newer pass is on its way.
        guard text == query, catalog.count == self.catalog.count, target == self.target else { return }
        results = found
    }
}
