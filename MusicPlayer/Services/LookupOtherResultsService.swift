import Foundation

/// Where an unofficial upload in Lookup's "Other" section comes from. Declaration order is display order.
enum LookupOtherSource: String, CaseIterable, Hashable, Sendable {
    case youtube
    case soundcloud
    case internetArchive

    var displayName: String {
        switch self {
        case .youtube: return "YouTube"
        case .soundcloud: return "SoundCloud"
        case .internetArchive: return "Internet Archive"
        }
    }

    var systemImage: String {
        switch self {
        case .youtube: return "play.rectangle.fill"
        case .soundcloud: return "waveform"
        case .internetArchive: return "building.columns.fill"
        }
    }

    /// The site's own search page for `query`, opened in the in-app browser by the "More" row.
    func searchPageURL(for query: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let encoded = LookupOtherResultsService.queryEncoded(trimmed) else { return nil }
        switch self {
        case .youtube: return URL(string: "https://m.youtube.com/results?search_query=\(encoded)")
        case .soundcloud: return URL(string: "https://soundcloud.com/search/sounds?q=\(encoded)")
        case .internetArchive: return URL(string: "https://archive.org/search?query=\(encoded)&and%5B%5D=mediatype%3A%22audio%22")
        }
    }
}

/// One specific upload. Playing or saving it always uses this upload, never a similar one.
struct LookupOtherUpload: Identifiable, Hashable, Sendable {
    var id: String { "\(source.rawValue):\(uploadID)" }
    let source: LookupOtherSource
    let uploadID: String
    /// Title exactly as uploaded, so version notes such as "v2" or "OG" stay visible.
    let rawTitle: String
    let uploader: String
    let durationSeconds: Double?
    let playCount: Int
    let artworkURL: URL?
    let pageURL: URL
    /// Set only when the source hands out a permanent file link (Internet Archive).
    let directAudioURL: URL?
    /// Posted by the artist or their label, so it isn't an unofficial upload.
    let isOfficial: Bool

    var youTubeVideoID: String? { source == .youtube ? uploadID : nil }

    /// Title and artist used for playback, saving and lyrics.
    var trackLabels: (title: String, artist: String) {
        let cleanTitle = rawTitle.replacingOccurrences(
            of: #"(?i)\s*\.(?:mp3|wav|m4a|flac)\s*$"#,
            with: "",
            options: .regularExpression
        )
        let labels = ArtistDatabase.sanitizeYouTubeTrackLabels(
            rawTitle: cleanTitle,
            rawAuthor: uploader.isEmpty ? nil : uploader
        )
        var title = labels.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { title = cleanTitle }
        // Name cleanup drops these tags, but a saved copy must never pass for the released song.
        for edit in LookupOtherResultsService.speedEdits(in: rawTitle).subtracting(LookupOtherResultsService.speedEdits(in: title)) {
            title += " (\(edit.tag))"
        }
        if LookupOtherResultsService.saysUnreleased(rawTitle), !LookupOtherResultsService.saysUnreleased(title) {
            title += " (Unreleased)"
        }
        let artist = (labels.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (title, artist.isEmpty ? uploader : artist)
    }
}

struct LookupOtherSection: Identifiable, Hashable, Sendable {
    var id: LookupOtherSource { source }
    let source: LookupOtherSource
    let uploads: [LookupOtherUpload]
}

/// Finds unofficial uploads (unreleased songs, leaks, loose tracks) for the bottom of Lookup.
/// Official results stay in Songs; only a few of the most played matches per source are shown here.
enum LookupOtherResultsService {
    /// Ordinary searches show a few uploads per source under the official results. A search for a slowed or
    /// sped-up version has the screen to itself and shows up to 20 in all.
    static func maxUploads(from source: LookupOtherSource, query: String) -> Int {
        guard isVersionSearch(query) else { return 3 }
        return source == .internetArchive ? 4 : 8
    }

    /// "blinding lights slowed": a song plus a slowed, sped-up or nightcore version of it. Such versions are
    /// fan edits, so Lookup shows only the "Other" section. "Speed up" alone is an ordinary title search.
    static func isVersionSearch(_ query: String) -> Bool {
        !speedEdits(in: query).isEmpty && !removingSpeedEditWords(from: query).isEmpty
    }

    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"

    // MARK: - Search

    /// Searches every source at once and reports the sections again as each source answers,
    /// so one slow site never holds back the others.
    static func search(
        query: String,
        officialSongs: [LookupSongMatch],
        onOfficialSongs: @MainActor @escaping ([LookupSongMatch]) -> Void = { _ in },
        onUpdate: @MainActor @escaping ([LookupOtherSection]) -> Void
    ) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return }
        var bySource: [LookupOtherSource: [LookupOtherUpload]] = [:]
        var officialSongs = officialSongs
        await withTaskGroup(of: (LookupOtherSource, [LookupOtherUpload]).self) { group in
            for source in LookupOtherSource.allCases {
                group.addTask {
                    let found: [LookupOtherUpload]
                    switch source {
                    case .youtube: found = await searchYouTube(query: trimmed)
                    case .soundcloud: found = await searchSoundCloud(query: trimmed)
                    case .internetArchive: found = await searchInternetArchive(query: trimmed)
                    }
                    return (source, found)
                }
            }
            for await (source, found) in group {
                guard !Task.isCancelled else { return }
                // A song that is only on the artist's own channel is official, so it moves up into Songs.
                let promoted = OfficialCatalogSearch.songsFromOfficialUploads(found, query: trimmed, existing: officialSongs)
                if !promoted.isEmpty {
                    officialSongs += promoted
                    await onOfficialSongs(promoted)
                }
                bySource[source] = selectUploads(
                    found,
                    query: trimmed,
                    officialSongs: officialSongs,
                    limit: maxUploads(from: source, query: trimmed)
                )
                let current = sections(from: bySource)
                await onUpdate(current)
            }
        }
    }

    static func sections(from bySource: [LookupOtherSource: [LookupOtherUpload]]) -> [LookupOtherSection] {
        LookupOtherSource.allCases.compactMap { source in
            guard let uploads = bySource[source], !uploads.isEmpty else { return nil }
            return LookupOtherSection(source: source, uploads: uploads)
        }
    }

    // MARK: - Choosing what to show

    /// Keeps uploads that match the search and aren't already covered by Songs, most played first.
    static func selectUploads(
        _ uploads: [LookupOtherUpload],
        query: String,
        officialSongs: [LookupSongMatch],
        limit: Int = 3
    ) -> [LookupOtherUpload] {
        let queryWords = Set(words(query))
        // Someone who types "unreleased" or "demo" wants that version even when the song is also out officially.
        let wantsAlternateRelease = !queryWords.isDisjoint(with: unreleasedWords)

        let isVersionSearch = Self.isVersionSearch(query)
        let wantedEdits = isVersionSearch ? speedEdits(in: query) : []
        let searchedArtist = artistNamed(in: isVersionSearch ? removingSpeedEditWords(from: query) : query)

        var kept: [(upload: LookupOtherUpload, rank: Int, offset: Int)] = []
        for (offset, upload) in uploads.enumerated() {
            if let duration = upload.durationSeconds, duration < 45 || duration > 20 * 60 { continue }
            if hasUnwantedKind(title: upload.rawTitle, uploader: upload.uploader, query: query) { continue }
            // "blinding lights slowed" is asking for that edit, so the normal version isn't an answer.
            guard wantedEdits.isEmpty || !wantedEdits.isDisjoint(with: speedEdits(in: upload.rawTitle)) else { continue }
            let text = "\(upload.uploader) \(upload.rawTitle)"
            var coverage = queryCoverage(query: query, text: text)
            let isBySearchedArtist = searchedArtist?.isMentioned(in: text) ?? false
            if isBySearchedArtist, let searchedArtist { coverage = max(coverage, searchedArtist.coverage(in: text)) }
            let rank: Int
            if isVersionSearch {
                // "heartless ye slowed" is compared as "heartless kanye west" when the upload says Kanye West.
                let wanted = searchedArtist?.query(as: text) ?? query
                guard let versionRank = versionMatchRank(upload, query: wanted, coverage: coverage) else { continue }
                rank = versionRank
            } else {
                guard coverage >= 0.75 else { continue }
                rank = coverage >= 0.999 ? 2 : (isBySearchedArtist ? 1 : 0)
            }
            if !wantsAlternateRelease,
               officialSongs.contains(where: { isReupload(upload, of: $0) }) {
                continue
            }
            kept.append((upload, rank, offset))
        }

        kept.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank > rhs.rank }
            // The artist's own uploads that Songs is missing only fill leftover places, so that searching a big
            // artist's name doesn't bury the unofficial uploads under music videos.
            if !isVersionSearch, lhs.upload.isOfficial != rhs.upload.isOfficial { return rhs.upload.isOfficial }
            if lhs.upload.playCount != rhs.upload.playCount { return lhs.upload.playCount > rhs.upload.playCount }
            return lhs.offset < rhs.offset
        }

        // Every slowed or sped-up edit is a different edit, so those all stay.
        if isVersionSearch { return Array(kept.prefix(limit).map(\.upload)) }

        // Several people often post the same leak; keep the most played copy.
        var seenTitles = Set<String>()
        var out: [LookupOtherUpload] = []
        for entry in kept {
            let labels = entry.upload.trackLabels
            let key = comparableTitle(entry.upload.rawTitle, removingArtist: labels.artist)
            guard seenTitles.insert(key.isEmpty ? entry.upload.id : key).inserted else { continue }
            out.append(entry.upload)
            if out.count >= limit { break }
        }
        return out
    }

    /// How well an upload answers "<song> slowed": 2 is that song, 1 names only the song and leaves out the artist
    /// searched for, 0 is a mashup or medley that includes it. Nil is something else.
    private static func versionMatchRank(_ upload: LookupOtherUpload, query: String, coverage: Double) -> Int? {
        guard queryCoverage(query: query, text: upload.rawTitle) > 0 else { return nil }
        let queryWords = words(removingSpeedEditWords(from: query)).filter { !fillerQueryWords.contains($0) }
        let titleWords = words(removingSpeedEditWords(from: upload.rawTitle)).filter {
            !fillerQueryWords.contains($0) && !uploadLabelWords.contains($0)
        }
        guard !titleWords.isEmpty else { return nil }
        let extraWords = titleWords.filter { !queryWords.contains($0) }.count
        if coverage >= 0.999 { return extraWords <= 2 ? 2 : 0 }
        // Fan edits are often titled with just the song name, so the artist's name may be missing.
        return extraWords == 0 ? 1 : (coverage >= 0.75 ? 0 : nil)
    }

    /// An artist named at the start or end of a search, under any of the names they go by.
    struct SearchedArtist {
        /// Normalized names, such as "ye" and "kanye west".
        let names: Set<String>
        let nameWordCount: Int
        let otherWords: String

        func isMentioned(in text: String) -> Bool { mentionedName(in: text) != nil }

        /// The search rewritten with the name that `text` uses; nil when it doesn't mention the artist.
        func query(as text: String) -> String? {
            mentionedName(in: text).map { "\(otherWords) \($0)" }
        }

        /// Whole words only, so "ye" never matches "yes".
        private func mentionedName(in text: String) -> String? {
            let padded = " \(ArtistDatabase.normalizeLookupKey(text)) "
            return names.sorted { $0.count > $1.count }.first {
                padded.contains(" \($0) ") || padded.contains(" \($0.replacingOccurrences(of: " ", with: "")) ")
            }
        }

        /// Like `queryCoverage`, for a text that names the artist, possibly under another name than the one typed.
        func coverage(in text: String) -> Double {
            let otherCount = Double(otherWords.split(separator: " ").count)
            let covered = LookupOtherResultsService.queryCoverage(query: otherWords, text: text) * otherCount
            return (covered + Double(nameWordCount)) / (otherCount + Double(nameWordCount))
        }
    }

    /// "see you again ye" names Ye, whose uploads are usually titled "Kanye West". Nil when the search is only a
    /// name or names nobody known.
    static func artistNamed(in query: String) -> SearchedArtist? {
        let tokens = words(query).filter { !fillerQueryWords.contains($0) && !unreleasedWords.contains($0) }
        guard tokens.count >= 2, ArtistDatabase.lookup(tokens.joined(separator: " ")) == nil else { return nil }
        for count in stride(from: min(4, tokens.count - 1), through: 1, by: -1) {
            for (name, others) in [(tokens.suffix(count), tokens.dropLast(count)), (tokens.prefix(count), tokens.dropFirst(count))] {
                let typed = name.joined(separator: " ")
                guard let entry = ArtistDatabase.lookup(typed) else { continue }
                let names = ([typed, entry.canonicalName] + entry.aliases)
                    .map { ArtistDatabase.normalizeLookupKey($0) }
                    .filter { !$0.isEmpty }
                return SearchedArtist(names: Set(names), nameWordCount: count, otherWords: others.joined(separator: " "))
            }
        }
        return nil
    }

    /// Share of the meaningful search words found in `text`, tolerating split or joined words
    /// ("no stylist" and "NOSTYLIST"), half-typed words and single-letter typos.
    static func queryCoverage(query: String, text: String) -> Double {
        let withoutEdits = removingSpeedEditWords(from: query)
        let allTokens = words(withoutEdits.isEmpty ? query : withoutEdits)
        let meaningful = allTokens.filter { !fillerQueryWords.contains($0) && !unreleasedWords.contains($0) }
        let tokens = meaningful.isEmpty ? allTokens : meaningful
        guard !tokens.isEmpty else { return 0 }

        let textWords = words(text)
        var available = Set(textWords)
        for (a, b) in zip(textWords, textWords.dropFirst()) {
            available.insert(a + b)
        }
        let compact = textWords.joined()

        var covered = Array(repeating: false, count: tokens.count)
        for i in tokens.indices {
            let token = tokens[i]
            if available.contains(token) {
                covered[i] = true
            } else if token.unicodeScalars.contains(where: { $0.value > 0x2E7F }) {
                // Japanese, Chinese and Korean titles have no reliable word breaks.
                covered[i] = compact.contains(token)
            } else if token.count >= 4, textWords.contains(where: { $0.hasPrefix(token) }) {
                covered[i] = true
            } else if token.count >= 5, textWords.contains(where: { isWithinOneEdit($0, token) }) {
                covered[i] = true
            }
            if i + 1 < tokens.count, available.contains(token + tokens[i + 1]) {
                covered[i] = true
                covered[i + 1] = true
            }
        }
        return Double(covered.filter { $0 }.count) / Double(tokens.count)
    }

    /// True when the upload is just a copy of a song already listed under Songs.
    static func isReupload(_ upload: LookupOtherUpload, of song: LookupSongMatch) -> Bool {
        // Songs may credit "Ye" while the upload says "Kanye West", or the other way round.
        let credited = [song.artistName] + ArtistDatabase.splitAndCanonicalize(song.artistName)
        let otherNames = credited.compactMap { ArtistDatabase.lookup($0) }.flatMap { [$0.canonicalName] + $0.aliases }
        let artistKeys = (credited + otherNames)
            .map { ArtistDatabase.normalizeLookupKey($0) }
            .filter { !$0.isEmpty }
        let haystack = " \(ArtistDatabase.normalizeLookupKey("\(upload.uploader) \(upload.rawTitle)")) "
        guard artistKeys.contains(where: {
            // Channel names often drop the space: "Destroylonely".
            haystack.contains(" \($0) ") || haystack.contains(" \($0.replacingOccurrences(of: " ", with: "")) ")
        }) else { return false }

        let officialTitle = comparableTitle(
            TrendingArtistsService.splitCoreTitleAndSuffix(song.title).core,
            removingArtist: ""
        )
        guard !officialTitle.isEmpty else { return false }
        return artistKeys.contains { comparableTitle(upload.rawTitle, removingArtist: $0) == officialTitle }
    }

    /// The title without the artist, guest credits and upload labels. Version notes such as "v2" stay,
    /// so a different version is never mistaken for the released song.
    static func comparableTitle(_ rawTitle: String, removingArtist artist: String) -> String {
        let withoutCredits = rawTitle.replacingOccurrences(
            of: #"(?i)[\(\[]?\s*\b(?:feat\.?|ft\.?|featuring|prod\.?(?:\s+by)?)\s[^\)\]\-–|]*[\)\]]?"#,
            with: " ",
            options: .regularExpression
        )
        var padded = " \(ArtistDatabase.normalizeLookupKey(withoutCredits)) "
        let artistKey = ArtistDatabase.normalizeLookupKey(artist)
        for name in [artistKey, artistKey.replacingOccurrences(of: " ", with: "")]
        where !name.isEmpty && padded != " \(name) " {
            padded = padded.replacingOccurrences(of: " \(name) ", with: " ")
        }
        let titleWords = padded.split(separator: " ").map(String.init)
        let core = titleWords.filter { !uploadLabelWords.contains($0) }
        return (core.isEmpty ? titleWords : core).joined()
    }

    /// Covers, karaoke, reactions, sped-up edits, live recordings and so on, unless the search asks for them.
    static func hasUnwantedKind(title: String, uploader: String, query: String) -> Bool {
        let paddedTitle = " \(ArtistDatabase.normalizeLookupKey(title)) "
        let paddedQuery = " \(ArtistDatabase.normalizeLookupKey(query)) "
        let asksForCover = [" cover ", " covers ", " karaoke ", " tribute "].contains { paddedQuery.contains($0) }
        if TrendingArtistsService.isUnofficialCoverOrTribute(
            title: title,
            artist: uploader,
            queryAllowsCover: asksForCover
        ) {
            return true
        }
        if !speedEdits(in: title).isSubset(of: speedEdits(in: query)) { return true }
        for phrase in unwantedKinds where paddedTitle.contains(" \(phrase) ") {
            let firstWord = phrase.split(separator: " ").first.map(String.init) ?? phrase
            if !paddedQuery.contains(" \(firstWord) ") { return true }
        }
        // "live" is common in real titles, so it only counts inside a version note.
        if !paddedQuery.contains(" live ") {
            let suffix = TrendingArtistsService.splitCoreTitleAndSuffix(title).suffix
            let paddedSuffix = " \(ArtistDatabase.normalizeLookupKey(suffix)) "
            if paddedSuffix.hasPrefix(" live ") || paddedSuffix.hasSuffix(" live ") { return true }
        }
        return false
    }

    static func saysUnreleased(_ title: String) -> Bool {
        !Set(words(title)).isDisjoint(with: ["unreleased", "leak", "leaked", "snippet"])
    }

    private static let unreleasedWords: Set<String> = [
        "unreleased", "leak", "leaked", "leaks", "snippet", "demo", "og", "alt", "alternate"
    ]

    private static let fillerQueryWords: Set<String> = [
        "the", "a", "an", "by", "of", "and", "feat", "ft", "featuring", "song", "songs", "official", "audio",
        "youtube", "soundcloud"
    ]

    private static let uploadLabelWords: Set<String> = [
        "official", "audio", "video", "music", "lyrics", "lyric", "visualizer", "visualiser", "hd", "hq", "4k",
        "explicit", "clean", "unreleased", "leak", "leaked", "new", "full", "song", "with", "cdq", "wav", "mp3"
    ]

    private static let unwantedKinds: [String] = [
        "reaction", "reacts", "reacting", "tutorial", "lesson", "how to", "type beat", "1 hour", "one hour",
        "10 hours", "loop", "looped", "8d",
        "bass boosted", "instrumental", "remix", "mashup", "megamix", "interview", "podcast", "trailer",
        "review", "ranking", "behind the scenes", "full album", "playlist", "live at", "live from", "live in",
        "live on", "concert", "ringtone", "acapella", "piano version", "guitar lesson"
    ]

    enum SpeedEdit: CaseIterable {
        case slowed, spedUp

        var tag: String { self == .slowed ? "Slowed" : "Sped Up" }

        /// The different names people use for the same edit, longest first.
        var names: [String] {
            switch self {
            case .slowed: return ["slowed and reverb", "slowed down", "slowed reverb", "slow version", "slowed", "reverb"]
            case .spedUp: return ["sped up", "speed up", "speeded up", "night core", "nightcore", "spedup"]
            }
        }
    }

    /// False when only one of two titles is marked as a slowed or sped-up edit or as unreleased.
    static func isSameRelease(_ lhs: String, _ rhs: String) -> Bool {
        speedEdits(in: lhs) == speedEdits(in: rhs) && saysUnreleased(lhs) == saysUnreleased(rhs)
    }

    static func speedEdits(in text: String) -> Set<SpeedEdit> {
        let padded = " \(ArtistDatabase.normalizeLookupKey(text)) "
        return Set(SpeedEdit.allCases.filter { edit in edit.names.contains { padded.contains(" \($0) ") } })
    }

    private static func removingSpeedEditWords(from text: String) -> String {
        var padded = " \(ArtistDatabase.normalizeLookupKey(text)) "
        for name in SpeedEdit.allCases.flatMap(\.names) {
            padded = padded.replacingOccurrences(of: " \(name) ", with: " ")
        }
        return padded.trimmingCharacters(in: .whitespaces)
    }

    private static func words(_ text: String) -> [String] {
        ArtistDatabase.normalizeLookupKey(text).split(separator: " ").map(String.init)
    }

    static func isWithinOneEdit(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs), b = Array(rhs)
        guard abs(a.count - b.count) <= 1 else { return false }
        var i = 0
        while i < min(a.count, b.count), a[i] == b[i] { i += 1 }
        if a.count == b.count { return a.dropFirst(i + 1).elementsEqual(b.dropFirst(i + 1)) }
        return a.count > b.count
            ? a.dropFirst(i + 1).elementsEqual(b.dropFirst(i))
            : a.dropFirst(i).elementsEqual(b.dropFirst(i + 1))
    }

    static func queryEncoded(_ text: String) -> String? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    /// "1.2M plays" style label; nil when the source gave no count.
    static func playCountText(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        func short(_ value: Double, _ unit: String) -> String {
            let rounded = (value * 10).rounded(.down) / 10
            return rounded >= 100 || rounded == rounded.rounded()
                ? "\(Int(rounded))\(unit) plays"
                : "\(rounded)\(unit) plays"
        }
        if count >= 1_000_000_000 { return short(Double(count) / 1_000_000_000, "B") }
        if count >= 1_000_000 { return short(Double(count) / 1_000_000, "M") }
        if count >= 1_000 { return short(Double(count) / 1_000, "K") }
        return count == 1 ? "1 play" : "\(count) plays"
    }

    // MARK: - YouTube

    private static func searchYouTube(query: String) async -> [LookupOtherUpload] {
        await searchIncludingUnreleased(query: query) { await fetchYouTubeUploads(query: $0) }
    }

    private static func searchSoundCloud(query: String) async -> [LookupOtherUpload] {
        await searchIncludingUnreleased(query: query) { await YouTubeStreamResolver.searchSoundCloudUploads(query: $0) }
    }

    /// Also asks for "<query> unreleased", since a plain search for a known artist returns mostly official uploads.
    private static func searchIncludingUnreleased(
        query: String,
        fetch: @escaping @Sendable (String) async -> [LookupOtherUpload]
    ) async -> [LookupOtherUpload] {
        guard Set(words(query)).isDisjoint(with: unreleasedWords), speedEdits(in: query).isEmpty else {
            return await fetch(query)
        }
        async let plain = fetch(query)
        async let unreleased = fetch("\(query) unreleased")
        var seen = Set<String>()
        let combined = await plain + unreleased
        return combined.filter { seen.insert($0.uploadID).inserted }
    }

    private static func fetchYouTubeUploads(query: String) async -> [LookupOtherUpload] {
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/search?prettyPrint=false") else { return [] }
        let clientVersion = "2.20260301.01.00"
        let body: [String: Any] = [
            "context": ["client": ["clientName": "WEB", "clientVersion": clientVersion, "hl": "en", "gl": "US"]],
            "query": query
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return [] }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = bodyData
        request.timeoutInterval = 7
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("1", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        guard let root = await fetchJSON(request) else { return [] }
        return parseYouTubeUploads(from: root)
    }

    static func parseYouTubeUploads(from root: Any) -> [LookupOtherUpload] {
        var out: [LookupOtherUpload] = []
        var seen = Set<String>()
        func walk(_ node: Any, depth: Int) {
            guard depth < 22 else { return }
            if let array = node as? [Any] {
                for item in array { walk(item, depth: depth + 1) }
                return
            }
            guard let dict = node as? [String: Any] else { return }
            if let video = dict["videoRenderer"] as? [String: Any] {
                if let upload = youTubeUpload(from: video), seen.insert(upload.uploadID).inserted {
                    out.append(upload)
                }
                return
            }
            for value in dict.values where value is [String: Any] || value is [Any] {
                walk(value, depth: depth + 1)
            }
        }
        walk(root, depth: 0)
        return out
    }

    private static func youTubeUpload(from video: [String: Any]) -> LookupOtherUpload? {
        guard let videoID = video["videoId"] as? String, !videoID.isEmpty,
              let title = youTubeText(video["title"]), !title.isEmpty,
              // Live streams and premieres have no length.
              let duration = youTubeText(video["lengthText"]).flatMap({ PlaylistURLImporter.parseDurationSeconds($0) }),
              let pageURL = URL(string: "https://www.youtube.com/watch?v=\(videoID)") else {
            return nil
        }
        let uploader = youTubeText(video["ownerText"]) ?? youTubeText(video["longBylineText"]) ?? ""
        let badges = (video["ownerBadges"] as? [[String: Any]]) ?? []
        let hasArtistBadge = badges.contains {
            (($0["metadataBadgeRenderer"] as? [String: Any])?["style"] as? String) == "BADGE_STYLE_TYPE_VERIFIED_ARTIST"
        }
        let lowerUploader = uploader.lowercased()
        let views = (youTubeText(video["viewCountText"]) ?? "").filter(\.isNumber)
        return LookupOtherUpload(
            source: .youtube,
            uploadID: videoID,
            rawTitle: title,
            uploader: uploader,
            durationSeconds: duration,
            playCount: Int(views) ?? 0,
            artworkURL: URL(string: "https://i.ytimg.com/vi/\(videoID)/mqdefault.jpg"),
            pageURL: pageURL,
            directAudioURL: nil,
            // Fan accounts can carry an artist badge too, so a title that says "unreleased" wins.
            isOfficial: !saysUnreleased(title)
                && (hasArtistBadge || lowerUploader.hasSuffix(" - topic") || lowerUploader.hasSuffix("vevo"))
        )
    }

    private static func youTubeText(_ node: Any?) -> String? {
        guard let dict = node as? [String: Any] else { return nil }
        if let simple = dict["simpleText"] as? String { return simple }
        guard let runs = dict["runs"] as? [[String: Any]] else { return nil }
        let joined = runs.compactMap { $0["text"] as? String }.joined()
        return joined.isEmpty ? nil : joined
    }

    // MARK: - Internet Archive

    private static func searchInternetArchive(query: String) async -> [LookupOtherUpload] {
        // Every word must appear, and letters and digits only, so nothing is read as search syntax.
        let terms = words(query)
            .filter { !fillerQueryWords.contains($0) }
            .map { $0.filter { $0.isLetter || $0.isNumber } }
            .filter { !$0.isEmpty }
        guard !terms.isEmpty,
              let encoded = queryEncoded(
                  // The default search also reads reviews and full text, which matches unrelated radio shows.
                  terms.map { "(title:\($0) OR creator:\($0) OR description:\($0))" }.joined(separator: " AND ")
                      + " AND mediatype:(audio)"
              ),
              let url = URL(string: "https://archive.org/advancedsearch.php?q=\(encoded)&fl%5B%5D=identifier&fl%5B%5D=downloads&sort%5B%5D=downloads+desc&rows=3&page=1&output=json") else {
            return []
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        guard let root = await fetchJSON(request) as? [String: Any],
              let docs = (root["response"] as? [String: Any])?["docs"] as? [[String: Any]] else {
            return []
        }
        return await withTaskGroup(of: [LookupOtherUpload].self) { group in
            for doc in docs {
                guard let identifier = doc["identifier"] as? String,
                      let encodedID = queryEncoded(identifier),
                      let metadataURL = URL(string: "https://archive.org/metadata/\(encodedID)") else { continue }
                let downloads = (doc["downloads"] as? NSNumber)?.intValue ?? 0
                group.addTask {
                    var request = URLRequest(url: metadataURL)
                    request.timeoutInterval = 4
                    guard let item = await fetchJSON(request) as? [String: Any] else { return [] }
                    return parseInternetArchiveItem(item, identifier: identifier, downloads: downloads, query: query)
                }
            }
            var out: [LookupOtherUpload] = []
            for await uploads in group { out += uploads }
            return out
        }
    }

    /// The best-matching MP3 in an Archive item. One per item, because an item is usually a whole collection.
    static func parseInternetArchiveItem(
        _ item: [String: Any],
        identifier: String,
        downloads: Int,
        query: String
    ) -> [LookupOtherUpload] {
        func text(_ value: Any?) -> String {
            (value as? String) ?? (value as? [String])?.first ?? ""
        }
        let metadata = (item["metadata"] as? [String: Any]) ?? [:]
        let creator = text(metadata["creator"])
        let files = (item["files"] as? [[String: Any]]) ?? []
        guard let pageURL = URL(string: "https://archive.org/details/\(identifier)") else { return [] }

        var best: (upload: LookupOtherUpload, coverage: Double)?
        for file in files {
            guard let name = file["name"] as? String, name.lowercased().hasSuffix(".mp3"),
                  let path = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let audioURL = URL(string: "https://archive.org/download/\(identifier)/\(path)") else { continue }
            let fileName = ((name as NSString).lastPathComponent as NSString).deletingPathExtension
            let tagTitle = text(file["title"])
            let title = tagTitle.isEmpty ? fileName : tagTitle
            let tagArtist = text(file["artist"])
            let artist = tagArtist.isEmpty ? creator : tagArtist
            let coverage = queryCoverage(query: query, text: "\(artist) \(title)")
            guard coverage > (best?.coverage ?? 0) else { continue }
            let length = text(file["length"])
            best = (LookupOtherUpload(
                source: .internetArchive,
                uploadID: "\(identifier)/\(name)",
                rawTitle: title,
                uploader: artist,
                durationSeconds: Double(length) ?? PlaylistURLImporter.parseDurationSeconds(length),
                playCount: downloads,
                artworkURL: URL(string: "https://archive.org/services/img/\(identifier)"),
                pageURL: pageURL,
                directAudioURL: audioURL,
                isOfficial: false
            ), coverage)
        }
        return best.map { [$0.upload] } ?? []
    }

    private static func fetchJSON(_ request: URLRequest) async -> Any? {
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data)
    }

    // MARK: - Playing the exact upload

    /// Stream links for this upload only. Never swaps in another upload: with unreleased songs, a lookalike is
    /// usually a different version or a different song.
    static func resolveStreams(
        for upload: LookupOtherUpload,
        fresh: Bool = false,
        interactive: Bool = true
    ) async -> YouTubeResolvedResult? {
        let labels = upload.trackLabels
        switch upload.source {
        case .youtube:
            return await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                for: upload.pageURL,
                videoID: upload.uploadID,
                titleHint: labels.title,
                authorHint: labels.artist,
                durationHint: upload.durationSeconds,
                bypassCache: fresh,
                interactiveFast: interactive,
                preferAudio: true,
                preferAlternateClients: fresh,
                allowAlternateUploadFallback: false
            )
        case .soundcloud:
            let streams = await YouTubeStreamResolver.resolveSoundCloudUpload(
                trackID: upload.uploadID,
                title: labels.title,
                artist: labels.artist
            )
            return result(for: upload, streams: streams)
        case .internetArchive:
            guard let audioURL = upload.directAudioURL else { return nil }
            return result(for: upload, streams: [
                DetectedBrowserMedia(
                    url: audioURL,
                    isHLS: false,
                    isAudio: true,
                    title: labels.title,
                    author: labels.artist,
                    qualityLabel: "MP3 Audio",
                    referer: upload.pageURL.absoluteString,
                    durationSeconds: upload.durationSeconds
                )
            ])
        }
    }

    private static func result(for upload: LookupOtherUpload, streams: [DetectedBrowserMedia]) -> YouTubeResolvedResult? {
        guard !streams.isEmpty else { return nil }
        let labels = upload.trackLabels
        return YouTubeResolvedResult(
            videoID: upload.youTubeVideoID ?? "",
            title: labels.title,
            author: labels.artist,
            durationSeconds: streams.first?.durationSeconds ?? upload.durationSeconds,
            streams: streams,
            errorReason: nil
        )
    }

    @MainActor private static var cachedItemsByNormTitle: [String: [MediaItem]] = [:]
    @MainActor private static var cachedTitleIndexRevision: Int = -1
    @MainActor private static var cachedTitleIndexCount: Int = -1

    @MainActor
    private static func itemsMatchingNormalizedTitle(_ titleKey: String, mediaManager: MediaManager) -> [MediaItem] {
        let revision = mediaManager.libraryRevision
        let count = mediaManager.items.count
        if cachedTitleIndexRevision != revision || cachedTitleIndexCount != count {
            var map: [String: [MediaItem]] = [:]
            map.reserveCapacity(count)
            for item in mediaManager.items {
                let key = ArtistDatabase.normalizeLookupKey(item.displayTitle)
                if !key.isEmpty {
                    map[key, default: []].append(item)
                }
            }
            cachedItemsByNormTitle = map
            cachedTitleIndexRevision = revision
            cachedTitleIndexCount = count
        }
        return cachedItemsByNormTitle[titleKey] ?? []
    }

    /// The saved copy of this exact upload, if there is one.
    @MainActor
    static func savedCopy(of upload: LookupOtherUpload) -> MediaItem? {
        let mediaManager = MediaManager.shared
        if let videoID = upload.youTubeVideoID {
            if let existing = mediaManager.existingMediaItem(forVideoID: videoID),
               mediaManager.isPlayableCachedMediaItem(existing) {
                return existing
            }
            return nil
        }
        let labels = upload.trackLabels
        let titleKey = ArtistDatabase.normalizeLookupKey(labels.title)
        guard !titleKey.isEmpty, let expected = upload.durationSeconds else { return nil }
        let candidates = itemsMatchingNormalizedTitle(titleKey, mediaManager: mediaManager)
        return candidates.first { item in
            guard let duration = item.durationSeconds, abs(duration - expected) <= 3 else { return false }
            let artist = item.artist ?? ""
            return (artist.isEmpty || ArtistDatabase.areArtistsCompatible(artist, labels.artist))
                && mediaManager.isPlayableCachedMediaItem(item)
        }
    }
}

// MARK: - Off-Main-Thread Local Library Matching

struct LocalTrackIndexEntry: Sendable {
    let relativePath: String
    let displayTitle: String
    let name: String
    let artist: String?
    let durationSeconds: Double?
    let sourceVideoID: String?
}

struct CatalogTrackMatchQuery: Sendable {
    let id: String
    let title: String
    let artist: String?
    let expectedDuration: Double?
    let videoID: String?
    let excluding: Set<String>

    init(
        id: String,
        title: String,
        artist: String?,
        expectedDuration: Double? = nil,
        videoID: String? = nil,
        excluding: Set<String> = []
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.expectedDuration = expectedDuration
        self.videoID = videoID
        self.excluding = excluding
    }
}

struct LookupUploadLabels: Sendable, Hashable {
    let title: String
    let artist: String
}

struct LookupDerivedMatchBatch: Sendable {
    let songCandidatePathsByID: [String: [String]]
    let otherCandidatePathsByID: [String: [String]]
    let otherLabelsByID: [String: LookupUploadLabels]
    let savedCandidatePaths: [String]
    let savedMatchesOfficialPaths: Set<String>
    let savedSharesOfficialPaths: Set<String>
    let isOtherQueryVersionSearch: Bool
}

/// Performs all catalog-to-local-library regex and normalization matching off the main thread,
/// caching the normalized library index per `libraryRevision` so scrolling stays at 60-120 FPS.
actor LocalLibraryMatchEngine {
    static let shared = LocalLibraryMatchEngine()

    private struct BuiltIndex {
        let revision: Int
        let entries: [LocalTrackIndexEntry]
        let entryIndexByPath: [String: Int]
        let indicesByCoreTitle: [String: [Int]]
        let indicesByNormDisplayTitle: [String: [Int]]
        let indicesByVideoID: [String: [Int]]
    }

    private var cachedIndex: BuiltIndex?

    @MainActor
    static func snapshotLibrary(from mediaManager: MediaManager) -> (
        revision: Int,
        entries: [LocalTrackIndexEntry],
        itemsByPath: [String: MediaItem]
    ) {
        let items = mediaManager.items
        let meta = mediaManager.customMetadataByPath
        var entries: [LocalTrackIndexEntry] = []
        entries.reserveCapacity(items.count)
        var itemsByPath: [String: MediaItem] = [:]
        itemsByPath.reserveCapacity(items.count)
        for item in items {
            itemsByPath[item.relativePath] = item
            entries.append(LocalTrackIndexEntry(
                relativePath: item.relativePath,
                displayTitle: item.displayTitle,
                name: item.name,
                artist: item.artist,
                durationSeconds: item.durationSeconds,
                sourceVideoID: meta[item.relativePath]?.sourceVideoID
            ))
        }
        return (mediaManager.libraryRevision, entries, itemsByPath)
    }

    @MainActor
    static func resolvePlayableMatches(
        candidatePathsByID: [String: [String]],
        itemsByPath: [String: MediaItem],
        mediaManager: MediaManager
    ) -> [String: MediaItem] {
        var resolved: [String: MediaItem] = [:]
        resolved.reserveCapacity(candidatePathsByID.count)
        for (id, paths) in candidatePathsByID {
            for path in paths {
                if let item = itemsByPath[path], mediaManager.isPlayableCachedMediaItem(item) {
                    resolved[id] = item
                    break
                }
            }
        }
        return resolved
    }

    private func buildOrReuseIndex(revision: Int, entries: [LocalTrackIndexEntry]) -> BuiltIndex {
        if let cachedIndex, cachedIndex.revision == revision, cachedIndex.entries.count == entries.count {
            return cachedIndex
        }
        var entryIndexByPath: [String: Int] = [:]
        entryIndexByPath.reserveCapacity(entries.count)
        var byCoreTitle: [String: [Int]] = [:]
        var byNormDisplayTitle: [String: [Int]] = [:]
        var byVideoID: [String: [Int]] = [:]

        for (idx, entry) in entries.enumerated() {
            entryIndexByPath[entry.relativePath] = idx
            if let vid = entry.sourceVideoID?.trimmingCharacters(in: .whitespacesAndNewlines), !vid.isEmpty {
                byVideoID[vid, default: []].append(idx)
            }
            let normDisplay = ArtistDatabase.normalizeLookupKey(entry.displayTitle)
            if !normDisplay.isEmpty {
                byNormDisplayTitle[normDisplay, default: []].append(idx)
            }

            var coreKeys = Set<String>()
            let titleCore = ArtistDatabase.normalizedMatchCoreTitle(entry.displayTitle)
            if !titleCore.isEmpty { coreKeys.insert(titleCore) }
            let fileCore = ArtistDatabase.normalizedMatchCoreTitle(entry.name)
            if !fileCore.isEmpty { coreKeys.insert(fileCore) }

            let cleanArtist = entry.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parsed = ArtistDatabase.sanitizeLocalFileTrackDetails(
                rawTitle: entry.name,
                rawArtistTag: cleanArtist.isEmpty ? nil : cleanArtist,
                fileName: entry.name
            )
            let parsedCore = ArtistDatabase.normalizedMatchCoreTitle(parsed.title)
            if !parsedCore.isEmpty { coreKeys.insert(parsedCore) }

            for key in coreKeys {
                byCoreTitle[key, default: []].append(idx)
            }
        }

        let built = BuiltIndex(
            revision: revision,
            entries: entries,
            entryIndexByPath: entryIndexByPath,
            indicesByCoreTitle: byCoreTitle,
            indicesByNormDisplayTitle: byNormDisplayTitle,
            indicesByVideoID: byVideoID
        )
        cachedIndex = built
        return built
    }

    private func candidatePaths(
        for query: CatalogTrackMatchQuery,
        in index: BuiltIndex
    ) -> [String] {
        var paths: [String] = []
        var seen = Set<String>()

        if let vid = query.videoID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !vid.isEmpty,
           let indices = index.indicesByVideoID[vid] {
            for idx in indices {
                let path = index.entries[idx].relativePath
                if !query.excluding.contains(path), seen.insert(path).inserted {
                    paths.append(path)
                }
            }
        }

        let cleanTitle = query.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return paths }
        let wantedCore = ArtistDatabase.normalizedMatchCoreTitle(cleanTitle)
        guard !wantedCore.isEmpty, let candidateIndices = index.indicesByCoreTitle[wantedCore] else {
            return paths
        }

        let expected = TrendingArtistsService.trustworthyExpectedTrackDuration(query.expectedDuration)
        for idx in candidateIndices {
            let entry = index.entries[idx]
            guard !query.excluding.contains(entry.relativePath), !seen.contains(entry.relativePath) else {
                continue
            }
            guard ArtistDatabase.matchesOfflineCatalogTrack(
                itemTitle: entry.displayTitle,
                itemArtist: entry.artist,
                itemFileName: entry.name,
                targetTitle: cleanTitle,
                targetArtist: query.artist
            ) else {
                continue
            }
            if !matchesDuration(localDuration: entry.durationSeconds, expected: expected) {
                continue
            }
            if seen.insert(entry.relativePath).inserted {
                paths.append(entry.relativePath)
            }
        }
        return paths
    }

    private func candidatePaths(
        for upload: LookupOtherUpload,
        labels: (title: String, artist: String),
        in index: BuiltIndex
    ) -> [String] {
        if let videoID = upload.youTubeVideoID, !videoID.isEmpty {
            return (index.indicesByVideoID[videoID] ?? []).map { index.entries[$0].relativePath }
        }
        let titleKey = ArtistDatabase.normalizeLookupKey(labels.title)
        guard !titleKey.isEmpty, let expected = upload.durationSeconds,
              let candidateIndices = index.indicesByNormDisplayTitle[titleKey] else {
            return []
        }
        var paths: [String] = []
        for idx in candidateIndices {
            let entry = index.entries[idx]
            guard let duration = entry.durationSeconds, abs(duration - expected) <= 3 else { continue }
            let artist = entry.artist ?? ""
            if artist.isEmpty || ArtistDatabase.areArtistsCompatible(artist, labels.artist) {
                paths.append(entry.relativePath)
            }
        }
        return paths
    }

    private func matchesDuration(localDuration: Double?, expected: Double?) -> Bool {
        guard let expected, expected > 45.0,
              let localDur = localDuration, localDur > 0 else {
            return true
        }
        if expected >= 60.0 && localDur <= 35.0 { return false }
        if expected < 420.0 && localDur < expected * 0.65 { return false }
        if localDur > expected * 1.50 && (localDur - expected) > 25.0 { return false }
        return true
    }

    private func matchesSingleEntry(
        _ entry: LocalTrackIndexEntry,
        officialSong: LookupSongMatch,
        excludedPaths: Set<String>
    ) -> Bool {
        if let upload = officialSong.exactUpload {
            if let vid = upload.youTubeVideoID, !vid.isEmpty {
                return entry.sourceVideoID?.trimmingCharacters(in: .whitespacesAndNewlines) == vid
            }
            let labels = upload.trackLabels
            let titleKey = ArtistDatabase.normalizeLookupKey(labels.title)
            guard !titleKey.isEmpty, let expected = upload.durationSeconds,
                  let duration = entry.durationSeconds, abs(duration - expected) <= 3 else {
                return false
            }
            let artist = entry.artist ?? ""
            return ArtistDatabase.normalizeLookupKey(entry.displayTitle) == titleKey
                && (artist.isEmpty || ArtistDatabase.areArtistsCompatible(artist, labels.artist))
        }

        guard !excludedPaths.contains(entry.relativePath) else { return false }
        let cleanTitle = officialSong.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return false }
        guard ArtistDatabase.matchesOfflineCatalogTrack(
            itemTitle: entry.displayTitle,
            itemArtist: entry.artist,
            itemFileName: entry.name,
            targetTitle: cleanTitle,
            targetArtist: officialSong.artistName
        ) else {
            return false
        }
        let expected = TrendingArtistsService.trustworthyExpectedTrackDuration(officialSong.durationSeconds)
        return matchesDuration(localDuration: entry.durationSeconds, expected: expected)
    }

    func matchCatalogQueries(
        _ queries: [CatalogTrackMatchQuery],
        revision: Int,
        entries: [LocalTrackIndexEntry]
    ) -> [String: [String]] {
        guard !queries.isEmpty, !entries.isEmpty else { return [:] }
        let index = buildOrReuseIndex(revision: revision, entries: entries)
        var result: [String: [String]] = [:]
        result.reserveCapacity(queries.count)
        for query in queries {
            if Task.isCancelled { return [:] }
            let paths = candidatePaths(for: query, in: index)
            if !paths.isEmpty {
                result[query.id] = paths
            }
        }
        return result
    }

    func computeLookupBatch(
        officialSongs: [LookupSongMatch],
        genreTracks: [LookupSongMatch],
        otherSections: [LookupOtherSection],
        savedMatches: [LookupSavedSongs.Match],
        otherSavedVersions: [String: Set<String>],
        otherQuery: String?,
        resultsIsEmpty: Bool,
        revision: Int,
        entries: [LocalTrackIndexEntry]
    ) -> LookupDerivedMatchBatch {
        let index = buildOrReuseIndex(revision: revision, entries: entries)

        var songCandidatePathsByID: [String: [String]] = [:]
        for song in officialSongs {
            if Task.isCancelled { break }
            let excluded = otherSavedVersions[song.id] ?? []
            var paths: [String] = []
            var seen = Set<String>()
            if let upload = song.exactUpload {
                for p in candidatePaths(for: upload, labels: upload.trackLabels, in: index) {
                    if seen.insert(p).inserted { paths.append(p) }
                }
            }
            let query = CatalogTrackMatchQuery(
                id: song.id,
                title: song.title,
                artist: song.artistName,
                expectedDuration: song.durationSeconds,
                videoID: nil,
                excluding: excluded
            )
            for p in candidatePaths(for: query, in: index) {
                if seen.insert(p).inserted { paths.append(p) }
            }
            if !paths.isEmpty {
                songCandidatePathsByID[song.id] = paths
            }
        }

        for song in genreTracks.prefix(20) {
            if Task.isCancelled { break }
            guard songCandidatePathsByID[song.id] == nil else { continue }
            let query = CatalogTrackMatchQuery(
                id: song.id,
                title: song.title,
                artist: song.artistName,
                expectedDuration: song.durationSeconds
            )
            let paths = candidatePaths(for: query, in: index)
            if !paths.isEmpty {
                songCandidatePathsByID[song.id] = paths
            }
        }

        var otherLabelsByID: [String: LookupUploadLabels] = [:]
        var otherCandidatePathsByID: [String: [String]] = [:]
        for section in otherSections {
            for upload in section.uploads {
                if Task.isCancelled { break }
                let labels = upload.trackLabels
                otherLabelsByID[upload.id] = LookupUploadLabels(title: labels.title, artist: labels.artist)
                let paths = candidatePaths(for: upload, labels: labels, in: index)
                if !paths.isEmpty {
                    otherCandidatePathsByID[upload.id] = paths
                }
            }
        }

        var savedCandidatePaths: [String] = []
        var savedMatchesOfficialPaths = Set<String>()
        var savedSharesOfficialPaths = Set<String>()
        if !savedMatches.isEmpty, genreTracks.isEmpty {
            let filteredPaths = savedMatches.filter { $0.isNamedByTitle || resultsIsEmpty }.map(\.path)
            for path in filteredPaths {
                if Task.isCancelled { break }
                guard let idx = index.entryIndexByPath[path] else { continue }
                let entry = index.entries[idx]
                savedCandidatePaths.append(path)
                if officialSongs.contains(where: {
                    matchesSingleEntry(entry, officialSong: $0, excludedPaths: otherSavedVersions[$0.id] ?? [])
                }) {
                    savedMatchesOfficialPaths.insert(path)
                }
                if officialSongs.contains(where: {
                    LookupSavedSongs.sharesName(savedTitle: entry.displayTitle, savedArtist: entry.artist, with: $0)
                }) {
                    savedSharesOfficialPaths.insert(path)
                }
            }
        }

        let isVersion = otherQuery.map { LookupOtherResultsService.isVersionSearch($0) } ?? false

        return LookupDerivedMatchBatch(
            songCandidatePathsByID: songCandidatePathsByID,
            otherCandidatePathsByID: otherCandidatePathsByID,
            otherLabelsByID: otherLabelsByID,
            savedCandidatePaths: savedCandidatePaths,
            savedMatchesOfficialPaths: savedMatchesOfficialPaths,
            savedSharesOfficialPaths: savedSharesOfficialPaths,
            isOtherQueryVersionSearch: isVersion
        )
    }
}
