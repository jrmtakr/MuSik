import Foundation

/// Finds officially released music live on the web, so no single company's catalog decides what Lookup can find.
/// Apple and Deezer are asked first. YouTube Music's album tracks are asked only when neither has the song, and
/// uploads from an artist's own YouTube channel can fill what is left. Nothing is stored between searches.
enum OfficialCatalogSearch {
    // MARK: - Songs

    /// Combines the sources for one search. `apple` is nil when Apple didn't answer, which is different from
    /// Apple answering "no songs": then Deezer's list takes its place instead of leaving Songs nearly empty.
    static func officialSongs(
        query: String,
        apple: [LookupSongMatch]?,
        deezer: [LookupSongMatch],
        ranks: [String: Int],
        deezerAlbumIDs: [String: Int]
    ) async -> (songs: [LookupSongMatch], addedCount: Int) {
        let base = apple ?? deezer
        let baseSongs = TrendingArtistsService.filterOfficialSongs(base, query: query, popularityRanks: ranks)
        let baseIDs = Set(baseSongs.map(\.id))
        let merged = TrendingArtistsService.mergeOfficialSongs(
            iTunes: base, deezer: deezer, query: query, popularityRanks: ranks
        )
        let albumIDsToCheck = Set(merged.compactMap { song -> Int? in
            guard apple == nil || !baseIDs.contains(song.id) else { return nil }
            return deezerAlbumIDs[song.id]
        })
        let bootlegAlbumIDs: Set<Int>
        if albumIDsToCheck.isEmpty {
            bootlegAlbumIDs = []
        } else {
            bootlegAlbumIDs = await withTaskGroup(of: (Int, Bool).self) { group in
                for albumID in albumIDsToCheck {
                    group.addTask { (albumID, await isBootlegCompilation(albumID)) }
                }
                var found = Set<Int>()
                for await (albumID, isBootleg) in group where isBootleg {
                    found.insert(albumID)
                }
                return found
            }
        }
        var songs = merged.filter { song in
            guard apple == nil || !baseIDs.contains(song.id),
                  let albumID = deezerAlbumIDs[song.id] else { return true }
            return !bootlegAlbumIDs.contains(albumID)
        }
        if shouldAskYouTubeMusic(query: query, songs: songs, ranks: ranks) {
            let tracks = await searchYouTubeMusic(query: query)
            let candidates = missingTracks(tracks, from: songs, query: query, ranks: ranks)
            if !candidates.isEmpty {
                let verified = await withTaskGroup(of: (Int, LookupSongMatch?).self) { group in
                    for (index, track) in candidates.enumerated() {
                        group.addTask {
                            await isOnArtistsOwnRelease(track) ? (index, track.song) : (index, nil)
                        }
                    }
                    var byIndex: [Int: LookupSongMatch] = [:]
                    for await (index, song) in group {
                        if let song { byIndex[index] = song }
                    }
                    return candidates.indices.compactMap { byIndex[$0] }
                }
                songs.append(contentsOf: verified)
            }
        }
        return (songs, max(0, songs.count - baseSongs.count))
    }

    /// Leaked songs do get onto the stores under the real artist's name, inside "Various Artists" bootlegs such as
    /// "Exclusive Tunes S.G. 44". Only the few songs being added are checked, and only a clear answer removes one.
    private static func isBootlegCompilation(_ albumID: Int) async -> Bool {
        guard let url = URL(string: "https://api.deezer.com/album/\(albumID)") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4.5
        guard let album = await fetchJSON(request) as? [String: Any] else { return false }
        return isVariousArtistsCompilation(album)
    }

    static func isVariousArtistsCompilation(_ album: [String: Any]) -> Bool {
        let kind = ((album["record_type"] as? String) ?? "").lowercased()
        let owner = ((album["artist"] as? [String: Any])?["name"] as? String) ?? ""
        return kind.hasPrefix("compil") && ArtistDatabase.normalizeLookupKey(owner) == "various artists"
    }

    /// Only a search that names a song and its artist, and that nothing answered so far, goes to YouTube Music.
    /// Asking on every keystroke could get the phone rate-limited by YouTube, which would hurt playback.
    static func shouldAskYouTubeMusic(query: String, songs: [LookupSongMatch], ranks: [String: Int]) -> Bool {
        guard ArtistDatabase.normalizeLookupKey(query).split(separator: " ").count >= 2,
              ArtistDatabase.lookup(query) == nil else { return false }
        let queryKey = ArtistDatabase.normalizeLookupKey(query)
        guard !songs.contains(where: { ArtistDatabase.normalizeLookupKey($0.artistName) == queryKey }) else { return false }
        return TrendingArtistsService.lookupQueryMatches(songs, query: query, popularityRanks: ranks)
            .allSatisfy { $0 == .none }
    }

    struct YouTubeMusicTrack: Sendable {
        let song: LookupSongMatch
        let albumBrowseID: String
    }

    /// Tracks whose title and artist are both named by the search and that no other source had.
    static func missingTracks(
        _ tracks: [YouTubeMusicTrack],
        from songs: [LookupSongMatch],
        query: String,
        ranks: [String: Int]
    ) -> [YouTubeMusicTrack] {
        let official = TrendingArtistsService.filterOfficialSongs(tracks.map(\.song), query: query)
        let matches = TrendingArtistsService.lookupQueryMatches(official, query: query, popularityRanks: ranks)
        let wanted = zip(official, matches).filter { song, match in
            match == .titleAndArtist && !songs.contains { isSameSong($0, song) }
        }.map(\.0)
        return wanted.prefix(2).compactMap { song in tracks.first { $0.song.id == song.id } }
    }

    static func isSameSong(_ lhs: LookupSongMatch, _ rhs: LookupSongMatch) -> Bool {
        TrendingArtistsService.lookupCompactCore(lhs.title) == TrendingArtistsService.lookupCompactCore(rhs.title)
            && ArtistDatabase.areArtistsCompatible(lhs.artistName, rhs.artistName)
    }

    // MARK: - Official uploads from the artist's own channel

    /// Songs that exist only on the artist's own YouTube channel. The search has to name both the song and the
    /// artist, and the channel has to be that artist's, so a cover or a clip never moves up into Songs.
    static func songsFromOfficialUploads(
        _ uploads: [LookupOtherUpload],
        query: String,
        existing: [LookupSongMatch]
    ) -> [LookupSongMatch] {
        guard ArtistDatabase.lookup(query) == nil, !LookupOtherResultsService.isVersionSearch(query) else { return [] }
        let queryWords = Set(ArtistDatabase.normalizeLookupKey(query).split(separator: " ").map(String.init))

        var found: [LookupSongMatch] = []
        for upload in uploads.sorted(by: { $0.playCount > $1.playCount }) {
            // "Topic" channels are generated from the same store catalogs that were already checked, bootlegs included.
            guard upload.isOfficial, upload.source == .youtube, !upload.uploader.lowercased().hasSuffix("- topic"),
                  let duration = upload.durationSeconds, (45...1200).contains(duration) else { continue }
            let labels = upload.trackLabels
            guard isChannel(upload.uploader, ofArtist: labels.artist) else { continue }

            let titleWords = Set(ArtistDatabase.normalizeLookupKey(upload.rawTitle).split(separator: " ").map(String.init))
            let versionWords = titleWords.intersection(PlaylistURLImporter.otherVersionWords)
            guard versionWords.isSubset(of: queryWords),
                  !LookupOtherResultsService.hasUnwantedKind(title: upload.rawTitle, uploader: upload.uploader, query: query)
            else { continue }

            let song = LookupSongMatch(
                id: upload.id,
                title: labels.title,
                artistName: labels.artist,
                albumName: nil,
                durationSeconds: duration,
                artworkURL: upload.artworkURL,
                exactUpload: upload
            )
            if !(existing + found).contains(where: { isSameSong($0, song) }) { found.append(song) }
        }
        let matches = TrendingArtistsService.lookupQueryMatches(existing + found, query: query, popularityRanks: [:])
            .suffix(found.count)
        return Array(zip(found, matches).filter { $0.1 == .titleAndArtist }.map(\.0).prefix(2))
    }

    /// "Frank Ocean" and "FrankOceanVEVO" are both Frank Ocean's channels.
    static func isChannel(_ channel: String, ofArtist artist: String) -> Bool {
        let name = channel.replacingOccurrences(
            of: #"(?i)(\s*vevo|\s+official)\s*$"#, with: "", options: .regularExpression
        )
        func compact(_ text: String) -> String {
            ArtistDatabase.normalizeLookupKey(text).replacingOccurrences(of: " ", with: "")
        }
        guard !compact(name).isEmpty, !compact(artist).isEmpty else { return false }
        return compact(name) == compact(artist) || ArtistDatabase.areArtistsCompatible(name, artist)
    }

    // MARK: - Albums

    /// Deezer albums that the search names and Apple's results lack. A search for just a well-known artist's name
    /// adds that artist's own albums, because Apple often answers it with other people's singles.
    static func missingAlbums(
        _ deezer: [DeezerRelease],
        from apple: [ArtistReleaseItem],
        query: String,
        isArtistSearch: Bool,
        deezerSongs: [LookupSongMatch],
        ranks: [String: Int]
    ) -> [ArtistReleaseItem] {
        func asSong(_ album: ArtistReleaseItem) -> LookupSongMatch {
            LookupSongMatch(
                id: String(album.collectionId), title: album.title, artistName: album.artistName,
                albumName: nil, durationSeconds: nil, artworkURL: nil
            )
        }
        /// Many people reuse a famous album title. The real one is by a known artist or has a popular song on it.
        func isWellKnown(_ album: ArtistReleaseItem) -> Bool {
            if ArtistDatabase.lookup(album.artistName) != nil { return true }
            let core = TrendingArtistsService.lookupCompactCore(album.title)
            return deezerSongs.contains { song in
                TrendingArtistsService.lookupCompactCore(song.albumName ?? "") == core
                    && ArtistDatabase.areArtistsCompatible(song.artistName, album.artistName)
                    && TrendingArtistsService.lookupPopularity(of: song, in: ranks) >= 200_000
            }
        }
        let queryKey = ArtistDatabase.normalizeLookupKey(query)
        let queryWords = queryKey.split(separator: " ").map(String.init)
        /// The search has to spell out the whole title and part of the artist's own name, not a guest credit.
        func isNamedInFull(_ album: ArtistReleaseItem) -> Bool {
            let artistWords = ArtistDatabase.normalizeLookupKey(album.artistName).split(separator: " ")
            return queryWords.joined().contains(TrendingArtistsService.lookupCompactCore(album.title))
                && queryWords.contains { word in artistWords.contains { $0 == word || (word.count >= 3 && $0.hasPrefix(word)) } }
        }

        let songs = deezer.map { asSong($0.item) }
        let matches = TrendingArtistsService.lookupQueryMatches(songs + apple.map(asSong), query: query, popularityRanks: [:])
        let wanted = zip(deezer, matches).filter { release, match in
            let item = release.item
            guard !TrendingArtistsService.isUnofficialCoverOrTribute(title: item.title, artist: item.artistName),
                  !TrendingArtistsService.hasDisallowedAlternateVersion(
                      title: item.title, artist: item.artistName, album: nil, query: query
                  ),
                  ArtistDatabase.normalizeLookupKey(item.artistName) != "various artists" else { return false }
            if isArtistSearch {
                return !item.isSingleOrEP && ArtistDatabase.normalizeLookupKey(item.artistName) == queryKey
            }
            switch match {
            case .titleAndArtist: return isNamedInFull(item) && (!item.isSingleOrEP || isWellKnown(item))
            case .titleOnly: return !item.isSingleOrEP && isWellKnown(item)
            case .none: return false
            }
        }.map(\.0)
        return Array(missingReleases(wanted, from: apple).prefix(4))
    }

    /// Releases not already in `existing`, one per title. An album is still missing when only a single of the
    /// same name is listed.
    static func missingReleases(_ candidates: [DeezerRelease], from existing: [ArtistReleaseItem]) -> [ArtistReleaseItem] {
        var out: [ArtistReleaseItem] = []
        for candidate in candidates where !candidate.isCompilation {
            let item = candidate.item
            let core = TrendingArtistsService.lookupCompactCore(item.title)
            guard !core.isEmpty else { continue }
            let isListed = (existing + out).contains { other in
                TrendingArtistsService.lookupCompactCore(other.title) == core
                    && ArtistDatabase.areArtistsCompatible(other.artistName, item.artistName)
                    && (item.isSingleOrEP || !other.isSingleOrEP || other.trackCount > 3)
            }
            if !isListed { out.append(item) }
        }
        return out
    }

    /// Adds Deezer's releases to Apple's for an artist page, newest first. Two artists can share a name, so
    /// Deezer's list is used only when it shares a release with Apple's, or when Apple has nothing.
    static func mergeArtistReleases(apple: [ArtistReleaseItem], deezer: [DeezerRelease]) -> [ArtistReleaseItem] {
        if !apple.isEmpty {
            let appleTitles = Set(apple.map { TrendingArtistsService.lookupCompactCore($0.title) }.filter { !$0.isEmpty })
            guard deezer.contains(where: { appleTitles.contains(TrendingArtistsService.lookupCompactCore($0.item.title)) }) else {
                return apple
            }
        }
        // Live takes and remixes that Apple doesn't list would only bury the real releases.
        let added = missingReleases(deezer.filter {
            apple.isEmpty || !TrendingArtistsService.hasDisallowedAlternateVersion(
                title: $0.item.title, artist: $0.item.artistName, album: nil, query: ""
            )
        }, from: apple)
        guard !added.isEmpty else { return apple }
        return (apple + added).enumerated().sorted { lhs, rhs in
            let left = lhs.element.releaseDate ?? .distantPast
            let right = rhs.element.releaseDate ?? .distantPast
            return left == right ? lhs.offset < rhs.offset : left > right
        }.map(\.element)
    }

    // MARK: - Artists

    struct DeezerArtist {
        let match: LookupArtistMatch
        let fanCount: Int
    }

    /// True when the whole search is a well-known artist's name. "Purple Rain" is also a small band's name, but
    /// people who search for it want the Prince album.
    static func isArtistSearch(_ query: String, deezerArtists: [DeezerArtist]) -> Bool {
        let queryKey = ArtistDatabase.normalizeLookupKey(query)
        return ArtistDatabase.lookup(query) != nil || deezerArtists.contains {
            $0.fanCount >= 10_000 && ArtistDatabase.normalizeLookupKey($0.match.name) == queryKey
        }
    }

    /// Artists the search names that Apple didn't return. If Apple didn't answer, Deezer's list stands in.
    static func missingArtists(
        _ deezer: [DeezerArtist],
        from apple: [LookupArtistMatch]?,
        query: String
    ) -> [LookupArtistMatch] {
        guard let apple else { return deezer.filter { $0.fanCount >= 1_000 }.map(\.match) }
        let queryKey = ArtistDatabase.normalizeLookupKey(query)
        let listed = Set(apple.map { ArtistDatabase.normalizeLookupKey($0.name) })
        let missing = deezer.first { artist in
            let key = ArtistDatabase.normalizeLookupKey(artist.match.name)
            return key == queryKey && !listed.contains(key) && artist.fanCount >= 500
        }
        return missing.map { [$0.match] } ?? []
    }

    // MARK: - Deezer

    /// Deezer releases travel through the app as `ArtistReleaseItem`s with a negative id, which can never clash
    /// with Apple's ids and tells `tracks(for:)` where the tracklist lives.
    struct DeezerRelease {
        let item: ArtistReleaseItem
        let isCompilation: Bool
    }

    static func deezerAlbumID(of release: ArtistReleaseItem) -> Int? {
        release.collectionId < 0 ? -release.collectionId : nil
    }

    static func searchDeezerAlbums(encoded: String) async -> [DeezerRelease] {
        deezerReleases(from: await deezerRows("search/album?q=\(encoded)&limit=15"), defaultArtist: nil)
    }

    static func deezerReleases(ofArtist artistID: Int?, named name: String) async -> [DeezerRelease] {
        guard let artistID else { return [] }
        return deezerReleases(from: await deezerRows("artist/\(artistID)/albums?limit=100", timeout: 8), defaultArtist: name)
    }

    static func searchDeezerArtists(encoded: String) async -> [DeezerArtist] {
        await deezerRows("search/artist?q=\(encoded)&limit=8").compactMap { row in
            guard let name = row["name"] as? String, !name.isEmpty else { return nil }
            let picture = (row["picture_big"] as? String) ?? (row["picture_medium"] as? String)
            return DeezerArtist(
                match: LookupArtistMatch(
                    name: name,
                    genre: ArtistDatabase.genre(forArtist: name),
                    iTunesArtistID: nil,
                    artworkURL: picture.flatMap(URL.init(string:))
                ),
                fanCount: (row["nb_fan"] as? NSNumber)?.intValue ?? 0
            )
        }
    }

    private static let isoDateFormatter = ISO8601DateFormatter()

    static func deezerReleases(from rows: [[String: Any]], defaultArtist: String?) -> [DeezerRelease] {
        rows.compactMap { row in
            guard let id = (row["id"] as? NSNumber)?.intValue, id > 0,
                  let title = row["title"] as? String, !title.isEmpty,
                  let artist = ((row["artist"] as? [String: Any])?["name"] as? String) ?? defaultArtist,
                  !artist.isEmpty else { return nil }
            let cover = (row["cover_xl"] as? String) ?? (row["cover_big"] as? String) ?? (row["cover_medium"] as? String)
            let day = (row["release_date"] as? String) ?? ""
            let date = isoDateFormatter.date(from: "\(day)T00:00:00Z")
            let kind = ((row["record_type"] as? String) ?? "album").lowercased()
            return DeezerRelease(
                item: ArtistReleaseItem(
                    collectionId: -id,
                    title: title,
                    artistName: artist,
                    releaseDate: date,
                    releaseYearText: date == nil ? "" : String(day.prefix(4)),
                    artworkURL: cover.flatMap(URL.init(string:)),
                    trackCount: (row["nb_tracks"] as? NSNumber)?.intValue ?? 0,
                    genre: nil,
                    isSingleOrEP: kind == "single" || kind == "ep"
                ),
                isCompilation: kind.hasPrefix("compil")
            )
        }
    }

    /// The tracklist from Deezer: directly for a Deezer release, or through the same album on Deezer when
    /// Apple's tracklist didn't load.
    static func tracks(for release: ArtistReleaseItem) async -> [ArtistReleaseTrackItem] {
        if let albumID = deezerAlbumID(of: release) {
            return await deezerTracks(albumID: albumID)
        }
        let title = TrendingArtistsService.splitCoreTitleAndSuffix(release.title).core
        guard let encoded = LookupOtherResultsService.queryEncoded("\(release.artistName) \(title)"),
              let match = sameRelease(as: release, in: await searchDeezerAlbums(encoded: encoded)),
              let albumID = deezerAlbumID(of: match) else { return [] }
        return await deezerTracks(albumID: albumID)
    }

    static func sameRelease(as release: ArtistReleaseItem, in candidates: [DeezerRelease]) -> ArtistReleaseItem? {
        let core = TrendingArtistsService.lookupCompactCore(release.title)
        let same = candidates.map(\.item).filter {
            !core.isEmpty && TrendingArtistsService.lookupCompactCore($0.title) == core
                && ArtistDatabase.areArtistsCompatible($0.artistName, release.artistName)
        }
        // A different track count is a different edition, and showing the wrong tracklist is worse than none.
        guard release.trackCount > 0 else { return same.first }
        return same.first { $0.trackCount == release.trackCount }
    }

    private static func deezerTracks(albumID: Int) async -> [ArtistReleaseTrackItem] {
        parseDeezerTracks(await deezerRows("album/\(albumID)/tracks?limit=200", timeout: 8))
    }

    static func parseDeezerTracks(_ rows: [[String: Any]]) -> [ArtistReleaseTrackItem] {
        rows.enumerated().compactMap { offset, row -> ArtistReleaseTrackItem? in
            guard let title = row["title"] as? String, !title.isEmpty else { return nil }
            return ArtistReleaseTrackItem(
                discNumber: (row["disk_number"] as? NSNumber)?.intValue ?? 1,
                trackNumber: (row["track_position"] as? NSNumber)?.intValue ?? offset + 1,
                title: title,
                artistName: ((row["artist"] as? [String: Any])?["name"] as? String) ?? "",
                durationSeconds: TrendingArtistsService.validDeezerDuration(from: row)
            )
        }
        .sorted { ($0.discNumber, $0.trackNumber) < ($1.discNumber, $1.trackNumber) }
    }

    private static func deezerRows(_ path: String, timeout: TimeInterval = 4.5) async -> [[String: Any]] {
        guard let url = URL(string: "https://api.deezer.com/\(path)") else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        let root = await fetchJSON(request) as? [String: Any]
        return (root?["data"] as? [[String: Any]]) ?? []
    }

    // MARK: - YouTube Music

    private static func searchYouTubeMusic(query: String) async -> [YouTubeMusicTrack] {
        guard let root = await youTubeMusic("search", ["query": query, "params": PlaylistURLImporter.songsOnlySearchParams]) else {
            return []
        }
        return parseYouTubeMusicTracks(from: root)
    }

    static func parseYouTubeMusicTracks(from root: Any) -> [YouTubeMusicTrack] {
        dictionaries(named: "musicResponsiveListItemRenderer", in: root).compactMap { item in
            let columns = ((item["flexColumns"] as? [[String: Any]]) ?? []).map { column in
                runs((column["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any])?["text"])
            }
            guard columns.count >= 2, let titleRun = columns[0].first,
                  let title = titleRun["text"] as? String, !title.isEmpty,
                  let watch = (titleRun["navigationEndpoint"] as? [String: Any])?["watchEndpoint"] as? [String: Any],
                  let videoID = watch["videoId"] as? String,
                  let config = (watch["watchEndpointMusicSupportedConfigs"] as? [String: Any])?["watchEndpointMusicConfig"] as? [String: Any],
                  // An album track delivered by a label or distributor, not somebody's video.
                  config["musicVideoType"] as? String == "MUSIC_VIDEO_TYPE_ATV",
                  let album = columns[1].first(where: { browseID(of: $0)?.hasPrefix("MPREb") == true }),
                  let albumID = browseID(of: album) else { return nil }

            var parts = columns[1].compactMap { $0["text"] as? String }.joined().components(separatedBy: " • ")
            if parts.first == "Song" { parts.removeFirst() }
            guard let artist = parts.first, !artist.isEmpty else { return nil }

            let thumbnails = dictionaries(named: "musicThumbnailRenderer", in: item["thumbnail"] ?? [:]).first
            let images = ((thumbnails?["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]]) ?? []
            let image = (images.last?["url"] as? String)?.replacingOccurrences(
                of: #"=w\d+-h\d+"#, with: "=w544-h544", options: .regularExpression
            )
            return YouTubeMusicTrack(
                song: LookupSongMatch(
                    id: "ytm-search-\(videoID)",
                    title: title,
                    artistName: artist,
                    albumName: album["text"] as? String,
                    durationSeconds: parts.last.flatMap { PlaylistURLImporter.parseDurationSeconds($0) },
                    artworkURL: image.flatMap(URL.init(string:))
                ),
                albumBrowseID: albumID
            )
        }
    }

    /// The same bootlegs are on YouTube Music, so a song counts as official only when the release it sits on is
    /// the artist's own.
    private static func isOnArtistsOwnRelease(_ track: YouTubeMusicTrack) async -> Bool {
        guard let root = await youTubeMusic("browse", ["browseId": track.albumBrowseID]),
              let owner = releaseOwner(from: root) else { return false }
        return ArtistDatabase.areArtistsCompatible(owner, track.song.artistName)
    }

    static func releaseOwner(from root: Any) -> String? {
        guard let header = dictionaries(named: "musicResponsiveHeaderRenderer", in: root).first else { return nil }
        let owner = runs(header["straplineTextOne"]).compactMap { $0["text"] as? String }.joined()
        return owner.isEmpty ? nil : owner
    }

    private static func youTubeMusic(_ endpoint: String, _ parameters: [String: Any]) async -> Any? {
        guard let url = URL(string: "https://music.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false") else { return nil }
        let version = PlaylistURLImporter.remixClientVersion
        var body = parameters
        body["context"] = ["client": ["clientName": "WEB_REMIX", "clientVersion": version, "hl": "en", "gl": "US"]]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = bodyData
        request.timeoutInterval = 4.5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("67", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(version, forHTTPHeaderField: "X-YouTube-Client-Version")
        return await fetchJSON(request)
    }

    private static func runs(_ text: Any?) -> [[String: Any]] {
        ((text as? [String: Any])?["runs"] as? [[String: Any]]) ?? []
    }

    private static func browseID(of run: [String: Any]) -> String? {
        ((run["navigationEndpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any])?["browseId"] as? String
    }

    /// Every dictionary stored under `key`, in document order within each list.
    private static func dictionaries(named key: String, in root: Any) -> [[String: Any]] {
        var out: [[String: Any]] = []
        func walk(_ node: Any, depth: Int) {
            guard depth < 40 else { return }
            if let array = node as? [Any] {
                array.forEach { walk($0, depth: depth + 1) }
            } else if let dict = node as? [String: Any] {
                if let hit = dict[key] as? [String: Any] {
                    out.append(hit)
                    return
                }
                for value in dict.values where value is [String: Any] || value is [Any] { walk(value, depth: depth + 1) }
            }
        }
        walk(root, depth: 0)
        return out
    }

    private static func fetchJSON(_ request: URLRequest) async -> Any? {
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }
}

extension LookupCatalogResults {
    /// Puts songs found on an artist's own channel at the top of Songs. They only get here when the search names
    /// both the song and the artist and Songs doesn't have it.
    func addingOfficialUploads(_ uploads: [LookupSongMatch], query: String) -> LookupCatalogResults {
        let new = uploads.filter { upload in !songs.contains { OfficialCatalogSearch.isSameSong($0, upload) } }
        guard !new.isEmpty else { return self }
        let updatedSongs = new + songs
        let updatedOrder: [LookupResultSection]
        if songs.isEmpty {
            let updated = LookupCatalogResults(
                artists: artists, albums: albums, songs: updatedSongs, genreMatch: genreMatch, genreTracks: genreTracks
            )
            updatedOrder = TrendingArtistsService.preferredLookupSectionOrder(query: query, results: updated)
        } else {
            updatedOrder = sectionOrder
        }
        return LookupCatalogResults(
            artists: artists,
            albums: albums,
            songs: updatedSongs,
            genreMatch: genreMatch,
            genreTracks: genreTracks,
            sectionOrder: updatedOrder
        )
    }
}
