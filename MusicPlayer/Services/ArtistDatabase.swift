import Foundation

struct ArtistCatalogEntry: Hashable {
    let canonicalName: String
    let genre: String
    let aliases: [String]
    let requiresSeparatedContext: Bool
}

struct ArtistExtractionResult: Hashable {
    let primaryArtist: String
    let allArtists: [String]
    let genre: String?
    let matchedFromCatalog: Bool
}

enum ArtistDatabase {
    private static let store: CatalogStore = CatalogStore(raw: rawCatalogData)
    private static let dynamicLock = NSLock()
    private static var dynamicEntries: [ArtistCatalogEntry] = []
    private static var dynamicByKey: [String: ArtistCatalogEntry] = [:]

    static var totalCatalogCount: Int {
        dynamicLock.lock()
        let extra = dynamicEntries.count
        dynamicLock.unlock()
        return store.entries.count + extra
    }

    static var allEntries: [ArtistCatalogEntry] {
        dynamicLock.lock()
        let combined = store.entries + dynamicEntries
        dynamicLock.unlock()
        return combined
    }

    static func isInStaticCatalog(_ name: String) -> Bool {
        let key = normalizeLookupKey(name)
        guard !key.isEmpty else { return false }
        return store.byNormalizedKey[key] != nil
    }

    static func registerDynamicArtists(_ entries: [ArtistCatalogEntry]) {
        dynamicLock.lock()
        defer { dynamicLock.unlock() }
        for entry in entries {
            let key = normalizeLookupKey(entry.canonicalName)
            guard !key.isEmpty, store.byNormalizedKey[key] == nil else { continue }
            if dynamicByKey[key] == nil {
                dynamicEntries.append(entry)
            } else {
                if let idx = dynamicEntries.firstIndex(where: { normalizeLookupKey($0.canonicalName) == key }) {
                    dynamicEntries[idx] = entry
                }
            }
            dynamicByKey[key] = entry
            for alias in entry.aliases {
                let ak = normalizeLookupKey(alias)
                if !ak.isEmpty && store.byNormalizedKey[ak] == nil {
                    dynamicByKey[ak] = entry
                }
            }
        }
    }

    static func lookup(_ name: String) -> ArtistCatalogEntry? {
        let key = normalizeLookupKey(name)
        guard !key.isEmpty else { return nil }
        if let hit = store.byNormalizedKey[key] {
            return hit
        }
        dynamicLock.lock()
        let dynHit = dynamicByKey[key]
        dynamicLock.unlock()
        return dynHit
    }

    static func genre(forArtist name: String) -> String? {
        lookup(name)?.genre
    }

    static func searchCatalog(query: String, limit: Int = 50) -> [ArtistCatalogEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let pool = allEntries
        guard !trimmed.isEmpty else {
            return Array(pool.prefix(limit))
        }
        let normQuery = normalizeLookupKey(trimmed)
        return pool.filter { entry in
            normalizeLookupKey(entry.canonicalName).contains(normQuery) ||
                entry.genre.localizedCaseInsensitiveContains(trimmed) ||
                entry.aliases.contains { normalizeLookupKey($0).contains(normQuery) }
        }
        .prefix(limit)
        .map { $0 }
    }

    // MARK: - Uploader Channel Detection & Query Cleaning

    private static let builtInKnownChannels: Set<String> = [
        "7clouds", "trap nation", "chill nation", "trap city", "cloudkid", "mrsuicidesheep",
        "suicide sheep", "syrebralvibes", "proximity", "majestic casual", "lyrical lemonade",
        "colors", "colorsxstudios", "rap nation", "bass nation", "indie nation", "house nation",
        "nocopyrightsounds", "ncs", "taz network", "nightcore reality", "wave music",
        "selected", "koala kontrol", "future house music", "spinnin records", "monstercat",
        "worldstarhiphop", "genius", "vevo", "chillcity", "arctic empire", "david dean burkhart",
        "alexrainbirdmusic", "chilledcow", "lofi girl", "unique vibes", "royal bass", "cloud vibes",
        "hybe labels", "smtown", "jyp entertainment", "yg entertainment", "starship", "cube entertainment",
        "sony music", "sony music japan", "sony music india", "universal music", "warner music",
        "warner music japan", "universal music deutschland", "universal music japan",
        "avex", "aniplex", "toho animation", "king records", "lantis",
        "t series", "tseries", "tips official", "ultra bollywood", "superhit music", "superhit",
        "1thek", "1thek 원더케이", "dreamer music", "太合音樂", "太合音樂 taihe music 精選",
        "midas music", "웅키", "jaeguchi", "chaereve", "amoeba culture", "amoeba culture 아메바컬쳐",
        "stone music", "playlist bts", "pixion", "praezone", "tudor tudor", "spitzclips",
        "kendrick lamar spotlight", "top squad", "kishore kumar m rafi",
        "30praum", "racionais tv", "userunkn0wn", "dopuu", "maxed tunes", "lyric dot",
        "prod ocevn", "prod. ocevn"
    ]

    private static let channelKeywordTokens: [String] = [
        "lyrics", "lyric", "nightcore", "slowed", "reverb", "playlists", "playlist",
        "music channel", "top hits", "vibes", "mixes", "mixtape",
        "unofficial", "audio only", "karaoke", "instrumental", "covers", "cover",
        "fanpage", "fan page", "archive", "vault", "records", "promotions", "promo",
        "network", "radio", "bollywood", "spotlight"
    ]

    static func isUnknownArtistPlaceholder(_ raw: String?) -> Bool {
        guard let raw else { return true }
        let norm = normalizeLookupKey(raw)
        return norm.isEmpty || norm == "unknown" || norm == "unknown artist" || norm == "various" || norm == "various artists"
    }

    /// Canonicalizes known artist aliases while preserving distinct explicit stage mononyms such as `"Ye"`
    /// when written directly in the title (while still normalizing `"Xxxtentacion"` -> `"XXXTENTACION"`).
    static func canonicalizeYouTubeArtist(_ raw: String, customAliases: [String: String] = [:]) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.caseInsensitiveCompare("ye") == .orderedSame {
            return "Ye"
        }
        return canonicalizeSingle(trimmed, customAliases: customAliases)
    }

    private static let fanLeakOrGenericUploaderTokens: Set<String> = [
        "fan", "fans", "fanpage", "fanclub", "leak", "leaks", "leaked", "unreleased",
        "lover", "idk", "archive", "archives", "vault", "lyrics", "lyric", "nightcore",
        "slowed", "reverb", "promo", "promotions", "nation", "playlist", "playlists",
        "records", "recordings", "label", "labels", "entertainment", "updates", "daily",
        "news", "clips", "edits", "amv", "gmv", "uploads", "uploader", "reupload",
        "unofficial", "tribute", "covers", "karaoke",
        "unkn0wn", "bot", "vibes", "musicvideo",
        "musicchannel", "tophits", "bollywood", "superhit", "spotlight",
        "prod", "producer", "beats", "typebeat", "maxed"
    ]

    static func looksLikeFanOrGenericUploader(_ raw: String, customIgnoredChannels: Set<String> = []) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasMatch(trimmed, regex: CompiledRegex.leadingProdPrefix) {
            return true
        }
        let norm = normalizeLookupKey(raw)
        if norm.isEmpty { return true }
        if customIgnoredChannels.contains(norm) { return true }
        if builtInKnownChannels.contains(norm) { return true }
        if lookup(norm) != nil { return false }
        let tokens = norm.split(separator: " ").map(String.init)
        if tokens.contains(where: { fanLeakOrGenericUploaderTokens.contains($0) || $0 == "lover" || $0 == "idk" }) {
            return true
        }
        let compact = tokens.joined()
        for marker in ["fanpage", "fanclub", "leaks", "leak", "unreleased", "archive", "vault",
                       "lyrics", "promo", "promotions", "uploads", "uploader", "reupload",
                       "unofficial", "unkn0wn", "typebeat"] {
            if compact.contains(marker) { return true }
        }
        if compact.hasPrefix("idk") && compact.count <= 14 {
            return true
        }
        if compact.count >= 6 && (compact.hasSuffix("clips") || compact.hasSuffix("lyrics")) {
            return true
        }
        return false
    }

    static func isExactKnownChannel(_ raw: String, customIgnoredChannels: Set<String> = []) -> Bool {
        let norm = normalizeLookupKey(raw)
        if norm.isEmpty { return false }
        return builtInKnownChannels.contains(norm) || customIgnoredChannels.contains(norm)
    }

    static func looksLikeUploaderChannel(_ raw: String, customIgnoredChannels: Set<String> = []) -> Bool {
        let norm = normalizeLookupKey(raw)
        if norm.isEmpty { return false }
        if customIgnoredChannels.contains(norm) { return true }
        if builtInKnownChannels.contains(norm) { return true }
        if lookup(norm) != nil { return false }

        let tokens = norm.split(separator: " ").map(String.init)
        let padded = " \(norm) "
        for kw in channelKeywordTokens {
            if kw == "radio" && (padded.contains(" the radio ") || norm.hasSuffix(" the radio")) {
                continue
            }
            if padded.contains(" \(kw) ") {
                // Avoid flagging real artist names containing "news" or "tv" mid-name (e.g. "Huey Lewis & The News", "TV On The Radio")
                if (kw == "news" || kw == "tv") && tokens.count >= 3 {
                    continue
                }
                return true
            }
            if kw.count >= 4 && (norm.hasSuffix(kw) || norm.hasPrefix(kw)) {
                return true
            }
        }
        if looksLikeFanOrGenericUploader(raw, customIgnoredChannels: customIgnoredChannels) {
            return true
        }
        if tokens.contains("yt") || (norm.hasSuffix("yt") && norm.count <= 12 && !tokens.contains(where: { $0.hasSuffix("yt") && $0.count >= 5 })) {
            return true
        }
        return false
    }

    struct YouTubeTitleArtistCandidate: Equatable, Sendable {
        let title: String
        let artist: String?
    }

    struct YouTubeTrackMetadata: Equatable, Sendable {
        let title: String
        let artist: String?
        /// Uploader channel name when the channel is not `- Topic`, `VEVO`, or the artist's official channel.
        let uploader: String?
        /// Small UI labels extracted from the video title (e.g. `"(unreleased)"`, `"(leak)"`, `"[V1]"`).
        /// Always stripped from `title` and left out of LRCLIB searches.
        let smallLabels: [String]
        /// Ordered lookup pairs: `(artist, title)` candidates first, then title-only candidates.
        let candidates: [YouTubeTitleArtistCandidate]

        /// Display artist for no-match fallback: parsed artist from title if present, else `"Unknown artist"`.
        var displayArtist: String {
            if let artist, !artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return artist
            }
            return "Unknown artist"
        }
    }

    struct ParsedTrackHints: Sendable {
        let songTitle: String
        let artistHint: String?
        let allArtists: [String]
        let albumHint: String?
        let isExplicitSingle: Bool
        let alternatePair: (song: String, artist: String)?
    }

    /// Removes small release/version tags like `(unreleased)`, `(leak)`, `[V1]` as well as video noise
    /// so LRCLIB search queries stay pure.
    static func stripSmallLabelsAndNoiseForSearch(_ raw: String) -> String {
        cleanAndExtractYouTubeTitle(raw).cleanedTitle
    }

    private static func cleanAndExtractYouTubeTitle(_ rawTitle: String) -> (cleanedTitle: String, smallLabels: [String]) {
        var working = rawTitle
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "｜", with: " | ")
            .replacingOccurrences(of: "│", with: " | ")
            .replacingOccurrences(of: "（", with: "(")
            .replacingOccurrences(of: "）", with: ")")
            .replacingOccurrences(of: "［", with: "[")
            .replacingOccurrences(of: "］", with: "]")
            .replacingOccurrences(of: "⧸", with: " / ")
            .replacingOccurrences(of: "／", with: " / ")
            .replacingOccurrences(of: "：", with: ": ")
            .replacingOccurrences(of: "“", with: "\"")
            .replacingOccurrences(of: "”", with: "\"")
            .replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "｢", with: "「")
            .replacingOccurrences(of: "｣", with: "」")
        working = String(working.unicodeScalars.filter { scalar in
            let v = scalar.value
            if (0x1F000...0x1FAFF).contains(v) || (0x2600...0x27BF).contains(v) || v == 0xFE0F || v == 0x200D {
                return false
            }
            return true
        })
        working = replaceMatches(working, regex: CompiledRegex.hashtagToken, with: " ")
        working = replaceMatches(working, regex: CompiledRegex.whitespaceRun, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        working = stripBrowserPageTitleSuffix(working)

        // 1) Extract & remove small labels `(unreleased)`, `(leak)`, `[V1]`, `[v2]`, etc. anywhere in title.
        var extractedLabels: [String] = []
        var seenLabelKeys = Set<String>()
        if let regex = CompiledRegex.smallLabel {
            let ns = working as NSString
            let matches = regex.matches(in: working, range: NSRange(location: 0, length: ns.length))
            for m in matches {
                let rawTag = ns.substring(with: m.range).trimmingCharacters(in: .whitespacesAndNewlines)
                let key = rawTag.lowercased()
                if !rawTag.isEmpty && seenLabelKeys.insert(key).inserted {
                    extractedLabels.append(rawTag)
                }
            }
            working = regex.stringByReplacingMatches(in: working, range: NSRange(location: 0, length: ns.length), withTemplate: " ")
        }

        // 2) Drop leading prefix noise (`Full Audio:`, `[MV]`, `『MV』`, `【English Lyric Video】`, `[드라마 OST Part 4]`, etc.)
        //    while keeping artist brackets like `【Ado】` or `【imase】` untouched.
        for regex in CompiledRegex.leadingPrefixPatterns {
            working = replaceMatches(working, regex: regex, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // 3) Drop uploader credits after " - by ..." (or " — by ..." / " | by ...").
        working = replaceMatches(working, regex: CompiledRegex.uploaderBySuffix, with: "")

        // 3b) Drop collaboration / TV Anime promotional suffixes ("× TV Anime ... Music Video").
        working = replaceMatches(working, regex: CompiledRegex.tvAnimeSuffix, with: "")

        // 4) Drop trailing noise segments after a separator (`" - Lyrics"`, `"-Official Music Video"`, `": MUSIC VIDEO"`, `" - MUSiC CLiP-"`, `"-ディレクターズカットver.-"`).
        while true {
            let next = replaceMatches(working, regex: CompiledRegex.segmentNoise, with: "")
            if next == working { break }
            working = next.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // 5) Strip bracketed noise anywhere (`(Official Video)`, `[4K]`, `(Lyric Video)`, `(prod. ...)`, `[가사/Lyrics]`, `(華納official 官方完整版MV)`, `(電影《...》...)`),
        //    preserving parenthesized title parts with no noise keyword like `Luv(sic)`.
        working = replaceMatches(working, regex: CompiledRegex.bracketedNoise, with: " ")
        working = replaceMatches(working, regex: CompiledRegex.cgmvTag, with: "")
        let (withoutBracketNoise, _) = extractFeaturesAndStripNoise(from: working)
        working = withoutBracketNoise

        // 6) Strip unbracketed noise labels (`Lyrics`, `Lyric Video`, `HD`, `HQ`, `4K`, `Official Video`, `prod. ...`, `官方完整版 MV`, `ENG Sub`, `Cute Video`, `Dance Practice Video`)
        //    whether at the end of the title OR at the end of either side before `" - "` / `" — "` / `" – "` / `" | "`.
        var changed = true
        while changed {
            changed = false
            for regex in CompiledRegex.edgeNoisePatterns {
                let next = replaceMatches(working, regex: regex, with: "")
                if next != working {
                    working = next
                    changed = true
                }
            }
        }

        // 7) Clean trailing empty/dangling separator left by hash/noise removal (`Song -` / `Song - -` -> `Song`).
        working = replaceMatches(working, regex: CompiledRegex.danglingTrailingSep, with: "")
        working = replaceMatches(working, regex: CompiledRegex.whitespaceRun, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return (working, extractedLabels)
    }

    private static func isLikelyContextOrShowPrefix(_ side: String) -> Bool {
        let trimmed = side.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, lookup(trimmed) == nil else { return false }
        let lower = trimmed.lowercased()
        return CompiledRegex.contextShowPatterns.contains { hasMatch(lower, regex: $0) }
    }

    private static func isLikelyAlbumOrReleaseSegment(_ side: String) -> Bool {
        let trimmed = side.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, lookup(trimmed) == nil else { return false }
        if isLikelyContextOrShowPrefix(trimmed) { return true }
        let lower = trimmed.lowercased()
        return CompiledRegex.albumReleasePatterns.contains { hasMatch(lower, regex: $0) }
    }

    private static func isTrackNumberSegment(_ side: String) -> Bool {
        let trimmed = side.trimmingCharacters(in: .whitespacesAndNewlines)
        return hasMatch(trimmed, regex: CompiledRegex.trackNumberSegment)
    }

    private static func isLikelyTitleByArtistPrepositionFalsePositive(lhs: String, rhs: String) -> Bool {
        let normRHS = normalizeLookupKey(rhs)
        if normRHS.isEmpty || normRHS == normalizeLookupKey(lhs) { return true }
        // If RHS is an actual artist in our catalog, allow it.
        if lookup(rhs) != nil { return false }
        let nonArtistRHS: Set<String> = [
            "me", "you", "us", "her", "him", "them", "myself", "yourself", "himself", "herself",
            "themselves", "night", "day", "side", "piece", "step", "one", "inch", "mile", "all",
            "far", "chance", "heart", "name", "design", "dawn", "now", "then",
            "the way", "the sea", "the river", "the ocean", "the fire", "the phone", "the window"
        ]
        if nonArtistRHS.contains(normRHS) { return true }
        if looksLikeFanOrGenericUploader(rhs) || isJunkArtistString(rhs) { return true }
        return false
    }

    private static func containsCJKOrHangul(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            let v = s.value
            return (0xAC00...0xD7AF).contains(v)
                || (0x1100...0x11FF).contains(v)
                || (0x3130...0x318F).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0x4E00...0x9FFF).contains(v)
        }
    }

    private static func canonicalizeDualScriptArtist(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.caseInsensitiveCompare("ye") == .orderedSame {
            return "Ye"
        }
        if let hit = lookup(trimmed) {
            return hit.canonicalName
        }

        // Handle "Primary (Alias)" e.g. "YE (KANYE WEST)", "아이유(IU)", "(여자)아이들((G)I-DLE)", "크러쉬 (Crush)"
        if let regex = CompiledRegex.primaryAliasParens,
           let m = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)),
           let r1 = Range(m.range(at: 1), in: trimmed),
           let r2 = Range(m.range(at: 2), in: trimmed) {
            let outer = String(trimmed[r1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let inner = String(trimmed[r2]).trimmingCharacters(in: .whitespacesAndNewlines)
            if outer.caseInsensitiveCompare("ye") == .orderedSame {
                return "Ye"
            }
            if let hitOuter = lookup(outer) {
                return hitOuter.canonicalName
            }
            if let hitInner = lookup(inner) {
                return hitInner.canonicalName
            }
            // Prefer non-CJK/Latin form when scripts differ (e.g. "아이유(IU)" -> "IU")
            if containsCJKOrHangul(outer) && !containsCJKOrHangul(inner) {
                return canonicalizeYouTubeArtist(inner)
            }
            if !containsCJKOrHangul(outer) && containsCJKOrHangul(inner) {
                return canonicalizeYouTubeArtist(outer)
            }
        }

        // Handle "Artist / Alt" e.g. "なとり / natori", "ヨルシカ / n-buna"
        for sub in trimmed.components(separatedBy: " / ") {
            let cleanSub = sub.trimmingCharacters(in: .whitespacesAndNewlines)
            if let hit = lookup(cleanSub) {
                return hit.canonicalName
            }
        }

        // Handle concatenated dual-script without parens: "周杰倫 Jay Chou", "米津玄師 Kenshi Yonezu", "毛不易Mao Buyi"
        if containsCJKOrHangul(trimmed) {
            let tokens = trimmed.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
            if tokens.count >= 2 {
                for splitIdx in 1..<tokens.count {
                    let prefix = tokens[..<splitIdx].joined(separator: " ")
                    let suffix = tokens[splitIdx...].joined(separator: " ")
                    if let hit = lookup(suffix) { return hit.canonicalName }
                    if let hit = lookup(prefix) { return hit.canonicalName }
                }
            }
            if let m = firstMatchRange(trimmed, regex: CompiledRegex.trailingLatinTail) {
                let latin = String(trimmed[m]).trimmingCharacters(in: .whitespacesAndNewlines)
                let head = String(trimmed[..<m.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if let hit = lookup(latin) { return hit.canonicalName }
                if let hit = lookup(head) { return hit.canonicalName }
            }
        }

        return canonicalizeYouTubeArtist(trimmed)
    }

    private static func isDualScriptKnownArtist(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if lookup(trimmed) != nil || splitAndCanonicalize(trimmed).contains(where: { lookup($0) != nil }) {
            return true
        }
        let canon = canonicalizeDualScriptArtist(trimmed)
        return !canon.isEmpty && lookup(canon) != nil
    }

    private static func cleanDualScriptTitle(_ raw: String) -> String {
        var title = replaceMatches(raw, regex: CompiledRegex.whitespaceRun, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip matching outer single/double quotes when wrapping the whole title ('TOMBOY')
        if (title.hasPrefix("'") && title.hasSuffix("'")) || (title.hasPrefix("\"") && title.hasSuffix("\"")),
           title.count >= 3 {
            title = String(title.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Drop parenthetical bilingual translation/context at the end:
        // - Tight "Blueming(블루밍)" -> "Blueming"
        // - Spaced "Through the Night (밤편지)" / "Gangnam Style (강남스타일)" -> "밤편지" / "강남스타일"
        // - "봄날 (Spring Day)", "新時代 (ウタ from ONE PIECE FILM RED)" -> outer
        if let regex = CompiledRegex.trailingParens75,
           let m = regex.firstMatch(in: title, range: NSRange(location: 0, length: (title as NSString).length)),
           let r0 = Range(m.range, in: title),
           let r1 = Range(m.range(at: 1), in: title),
           let r2 = Range(m.range(at: 2), in: title) {
            let fullMatch = String(title[r0])
            let outer = String(title[r1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let inner = String(title[r2]).trimmingCharacters(in: .whitespacesAndNewlines)
            let outerHasCJK = containsCJKOrHangul(outer)
            let innerHasCJK = containsCJKOrHangul(inner)
            let lowerInner = inner.lowercased()
            if !outerHasCJK && innerHasCJK {
                let hadSpaceBeforeParen = fullMatch.contains(" (")
                let lowInnerNoise = lowerInner.contains("official") || lowerInner.contains("lyric") || lowerInner == "mv"
                    || lowerInner == "m/v" || lowerInner.contains("sub") || lowerInner.contains("audio") || lowerInner.contains("full")
                title = (hadSpaceBeforeParen && !lowInnerNoise) ? inner : outer
            } else if outerHasCJK && (!innerHasCJK || lowerInner.contains(" from ") || lowerInner.contains("ver")) {
                title = outer
            } else {
                let isDistinguishingVersion = lowerInner.contains("karaoke")
                    || lowerInner.contains("cover")
                    || lowerInner.contains("tribute")
                    || lowerInner.contains("live")
                    || lowerInner.contains("acoustic")
                    || lowerInner.contains("sped up")
                    || lowerInner.contains("slowed")
                    || lowerInner.contains("instrumental")
                    || lowerInner.contains("remix")
                    || lowerInner.contains("nightcore")
                    || lowerInner.contains("8d")
                    || hasMatch(lowerInner, regex: CompiledRegex.partNumberSuffix)
                if !isDistinguishingVersion && (
                    lowerInner == "explicit" || lowerInner == "clean"
                        || lowerInner == "re-recorded" || lowerInner.hasPrefix("cap.")
                        || lowerInner.hasPrefix("como sempre") || lowerInner.contains("radio edit")
                        || lowerInner.contains("edition") || lowerInner.contains("version")
                        || lowerInner.contains("sample:") || lowerInner.contains("participação")
                        || lowerInner.contains("ver.")
                ) {
                    if !outer.isEmpty { title = outer }
                }
            }
        }

        // Drop trailing English translation after CJK title: "稻香 Rice Field" -> "稻香", "神메뉴 God's Menu" -> "神메뉴"
        if containsCJKOrHangul(title),
           let regex = CompiledRegex.cjkWithEnglishTail,
           let m = regex.firstMatch(in: title, range: NSRange(location: 0, length: (title as NSString).length)),
           let r1 = Range(m.range(at: 1), in: title) {
            let cjkPart = String(title[r1]).trimmingCharacters(in: .whitespacesAndNewlines)
            if containsCJKOrHangul(cjkPart) && !cjkPart.isEmpty {
                title = cjkPart
            }
        }

        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let composerFirstFilter: Set<String> = ["Pritam", "Mithoon"]

    private static func findKnownArtistInBlurb(_ raw: String, rawChannel: String? = nil) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1) Prefer explicit "Feat. Artist" / "Ft. Artist" first
        if let regex = CompiledRegex.blurbFeatArtist,
           let m = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)),
           let r = Range(m.range(at: 1), in: trimmed) {
            let featName = String(trimmed[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !featName.isEmpty {
                return canonicalizeDualScriptArtist(featName)
            }
        }

        if let rawChannel, !rawChannel.isEmpty,
           !looksLikeFanOrGenericUploader(rawChannel),
           !builtInKnownChannels.contains(normalizeLookupKey(rawChannel)),
           normalizeLookupKey(trimmed) == normalizeLookupKey(rawChannel) {
            return canonicalizeDualScriptArtist(rawChannel)
        }

        // 2) Check comma-separated tokens, skipping pure Bollywood composers (Pritam/Mithoon) if a singer follows
        var composerFallback: String?
        for part in trimmed.components(separatedBy: ",") {
            let p = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !p.isEmpty else { continue }
            if p.caseInsensitiveCompare("King") == .orderedSame {
                return "King"
            }
            if isDualScriptKnownArtist(p) {
                let canon = canonicalizeDualScriptArtist(p)
                if !composerFirstFilter.contains(canon) {
                    return canon
                }
                if composerFallback == nil { composerFallback = canon }
            }
        }
        return composerFallback
    }

    static func classifyYouTubeChannel(
        _ rawChannel: String?,
        parsedTitleArtist: String?,
        isTopicChannel: Bool = false,
        isOfficialArtistChannel: Bool = false
    ) -> (artist: String?, uploader: String?) {
        guard let raw = rawChannel?
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return (nil, nil)
        }

        // Rule 3 / Rule 5: Channel is the artist ONLY if it is "<Artist> - Topic", a VEVO channel,
        // has YouTube's Official Artist badge, has an Official Channel suffix, is a known catalog artist
        // (and not a label/fan channel), or matches the artist parsed from the title.

        // 1) "<Artist> - Topic"
        if isTopicChannel || raw.lowercased().hasSuffix("- topic") {
            let body = replaceMatches(raw, regex: CompiledRegex.topicSuffix, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty && !isUnknownArtistPlaceholder(body) && !isJunkArtistString(body) && !looksLikeFanOrGenericUploader(body) {
                return (canonicalizeDualScriptArtist(body), nil)
            }
            if !isTopicChannel { return (nil, raw) }
        }

        // 2) VEVO channel (e.g. "FrankOceanVEVO", "HikaruUtadaVEVO", "Artist - VEVO")
        let lowerRaw = raw.lowercased()
        if lowerRaw.hasSuffix("vevo") && lowerRaw != "vevo" {
            let stripped = replaceMatches(raw, regex: CompiledRegex.vevoSuffix, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let spaced = stripped.contains(" ")
                ? stripped
                : replaceMatches(stripped, regex: CompiledRegex.camelCaseSplit, with: " ")
            if !spaced.isEmpty && !isJunkArtistString(spaced) && !looksLikeFanOrGenericUploader(spaced) {
                return (canonicalizeDualScriptArtist(spaced), nil)
            }
            return (nil, raw)
        }

        // 3) Explicit Official artist channel suffix or YouTube Official Artist badge (checked before channelKeywordTokens
        //    so "<Artist> Official Channel" is recognized, while labels/fan channels remain blocked).
        if !builtInKnownChannels.contains(normalizeLookupKey(raw)),
           let officialRegex = CompiledRegex.officialChannelSuffix,
           let match = officialRegex.firstMatch(in: raw, range: NSRange(location: 0, length: (raw as NSString).length)),
           let bodyRange = Range(match.range(at: 1), in: raw) {
            let body = String(raw[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty
                && !isUnknownArtistPlaceholder(body)
                && !isJunkArtistString(body)
                && !looksLikeFanOrGenericUploader(body)
                && !looksLikeUploaderChannel(body) {
                return (canonicalizeDualScriptArtist(body), nil)
            }
            return (nil, raw)
        }

        // Reject fan, leak, archive, lyrics, label, and generic uploader handles unconditionally.
        if isJunkArtistString(raw) || looksLikeFanOrGenericUploader(raw) || looksLikeUploaderChannel(raw) {
            return (nil, raw)
        }

        if isOfficialArtistChannel {
            return (canonicalizeDualScriptArtist(raw), nil)
        }

        // 4) Channel literally names a known catalog artist (including dual-script or "...Music") or matches title artist
        let directCanon = canonicalizeDualScriptArtist(raw)
        if !directCanon.isEmpty && (lookup(raw) != nil || lookup(directCanon) != nil) {
            return (directCanon, nil)
        }
        let cleanedNoMusicSuffix = replaceMatches(raw, regex: CompiledRegex.musicOrOfficialSuffix, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanedNoMusicSuffix.isEmpty, cleanedNoMusicSuffix != raw,
           let catalog = lookup(cleanedNoMusicSuffix),
           !looksLikeFanOrGenericUploader(cleanedNoMusicSuffix) {
            return (catalog.canonicalName, nil)
        }
        if let titleArtist = parsedTitleArtist, !titleArtist.isEmpty,
           (normalizeLookupKey(titleArtist) == normalizeLookupKey(raw)
            || normalizeLookupKey(canonicalizeDualScriptArtist(titleArtist)) == normalizeLookupKey(directCanon)) {
            return (canonicalizeDualScriptArtist(titleArtist), nil)
        }

        // Arbitrary user / fan / uploader channel (e.g. "dopuu", "userunkn0wn", "Maxed Tunes", "prod. OCEVN")
        return (nil, raw)
    }

    /// Full YouTube video title & channel sanitizer implementing Rules 1–5:
    /// cleans noise BEFORE splitting, extracts small labels like `(unreleased)` / `(leak)` / `[V1]`,
    /// builds ordered `(artist, title)` and title-only candidates, and strictly separates official channels from uploaders.
    static func parseProvidedToYouTubeDescription(_ description: String?) -> (title: String, artists: [String])? {
        guard let description, !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let lines = description
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let idx = lines.firstIndex(where: { $0.lowercased().hasPrefix("provided to youtube by ") }) else {
            return nil
        }
        for lineIdx in (idx + 1)..<min(lines.count, idx + 5) {
            let line = lines[lineIdx]
            guard line.contains("·") || line.contains("•") else { continue }
            let parts = line.components(separatedBy: CharacterSet(charactersIn: "·•"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard parts.count >= 2 else { continue }
            let title = parts[0]
            let artists = parts.dropFirst().filter {
                !isUnknownArtistPlaceholder($0) && !isJunkArtistString($0) && !looksLikeFanOrGenericUploader($0) && !builtInKnownChannels.contains(normalizeLookupKey($0))
            }
            if !title.isEmpty && !artists.isEmpty {
                return (title, artists.map { canonicalizeDualScriptArtist($0) })
            }
        }
        return nil
    }

    private static func isIndexInsideParensOrBrackets(_ string: String, index: String.Index) -> Bool {
        var round = 0
        var square = 0
        var i = string.startIndex
        while i < index {
            switch string[i] {
            case "(": round += 1
            case ")" where round > 0: round -= 1
            case "[": square += 1
            case "]" where square > 0: square -= 1
            default: break
            }
            i = string.index(after: i)
        }
        return round > 0 || square > 0
    }

    private static func lastSeparatorRangeOutsideParens(_ text: String, separators: [String]) -> Range<String.Index>? {
        for sep in separators {
            var searchEnd = text.endIndex
            while let r = text.range(of: sep, options: .backwards, range: text.startIndex..<searchEnd) {
                if !isIndexInsideParensOrBrackets(text, index: r.lowerBound) {
                    return r
                }
                searchEnd = r.lowerBound
            }
        }
        return nil
    }

    private static func splitDashSegmentsOutsideParens(_ text: String) -> [String] {
        var segments: [String] = []
        var round = 0
        var square = 0
        var segStart = text.startIndex
        var idx = text.startIndex
        let dashChars: Set<Character> = ["-", "–", "—"]
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "(" { round += 1 }
            else if ch == ")" && round > 0 { round -= 1 }
            else if ch == "[" { square += 1 }
            else if ch == "]" && square > 0 { square -= 1 }
            else if round == 0 && square == 0 && ch == " " {
                let next1 = text.index(after: idx)
                if next1 < text.endIndex, dashChars.contains(text[next1]) {
                    let next2 = text.index(after: next1)
                    if next2 < text.endIndex, text[next2] == " " {
                        let part = String(text[segStart..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                        segments.append(part)
                        segStart = text.index(after: next2)
                        idx = segStart
                        continue
                    }
                }
            }
            idx = text.index(after: idx)
        }
        segments.append(String(text[segStart...]).trimmingCharacters(in: .whitespacesAndNewlines))
        return segments.filter { !$0.isEmpty }
    }

    private static func stripTrailingArtistCreditsFromSongTitle(_ raw: String) -> String {
        let step1 = extractFeaturesAndStripNoise(from: raw).cleaned
        let step2 = replaceMatches(step1, regex: CompiledRegex.trailingFeatOrPart, with: "")
        return replaceMatches(step2, regex: CompiledRegex.trailingAoVivoOrFrom, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func canonicalizeSplitArtistName(_ raw: String, channelArtist: String? = nil) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.contains(",") {
            let first = trimmed.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? trimmed
            if let hit = lookup(first) { return hit.canonicalName }
            if let chA = channelArtist,
               normalizeLookupKey(canonicalizeDualScriptArtist(first)) == normalizeLookupKey(chA) {
                return canonicalizeDualScriptArtist(first)
            }
        }
        if let eRange = trimmed.range(of: " e ") {
            let first = String(trimmed[..<eRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let hit = lookup(first) { return hit.canonicalName }
        }
        if let fRange = firstMatchRange(trimmed, regex: CompiledRegex.inlineFeatSeparator) {
            let first = String(trimmed[..<fRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let hit = lookup(first) { return hit.canonicalName }
            return canonicalizeDualScriptArtist(first)
        }
        return canonicalizeDualScriptArtist(trimmed)
    }

    static func sanitizeYouTubeTrackDetails(
        rawTitle: String,
        rawAuthor: String?,
        shortDescription: String? = nil,
        isTopicChannel: Bool = false,
        isOfficialArtistChannel: Bool = false
    ) -> YouTubeTrackMetadata {
        let precleaned = cleanAndExtractYouTubeTitle(rawTitle)
        let working = precleaned.cleanedTitle
        let smallLabels = precleaned.smallLabels

        var resolvedTitle = working
        var resolvedArtist: String?
        var candidates: [YouTubeTitleArtistCandidate] = []
        var seenCandKeys = Set<String>()

        func appendCandidate(title: String, artist: String?) {
            let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let a = artist?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanA = (a?.isEmpty == false && !isUnknownArtistPlaceholder(a)) ? a : nil
            guard !t.isEmpty else { return }
            let key = t.lowercased() + "||" + (cleanA?.lowercased() ?? "")
            if seenCandKeys.insert(key).inserted {
                candidates.append(YouTubeTitleArtistCandidate(title: t, artist: cleanA))
            }
        }

        // Step 2: Check "Provided to YouTube by ..." Art-Track description first when supplied.
        let descArtTrack = parseProvidedToYouTubeDescription(shortDescription)
        let topicOrArtArtist = classifyYouTubeChannel(
            rawAuthor,
            parsedTitleArtist: descArtTrack?.artists.first,
            isTopicChannel: isTopicChannel || (descArtTrack != nil),
            isOfficialArtistChannel: isOfficialArtistChannel
        )
        if let descArt = descArtTrack, !descArt.title.isEmpty {
            let cTitle = cleanDualScriptTitle(stripTrailingArtistCreditsFromSongTitle(descArt.title))
            let cArtist = descArt.artists.first ?? topicOrArtArtist.artist
            resolvedTitle = cTitle.isEmpty ? descArt.title : cTitle
            resolvedArtist = cArtist
            for a in descArt.artists {
                appendCandidate(title: resolvedTitle, artist: a)
            }
            if let topicA = topicOrArtArtist.artist {
                appendCandidate(title: resolvedTitle, artist: topicA)
            }
            appendCandidate(title: resolvedTitle, artist: nil)
            return YouTubeTrackMetadata(
                title: resolvedTitle,
                artist: resolvedArtist,
                uploader: topicOrArtArtist.uploader,
                smallLabels: smallLabels,
                candidates: candidates
            )
        }

        // Check CJK brackets first:
        // - "【imase】NIGHT DANCER", "【Ado】うっせぇわ"
        // - "周杰倫 Jay Chou【稻香 Rice Field】", "G.E.M.【光年之外 LIGHT YEARS AWAY 】..."
        // - "YOASOBI「群青」", "LiSA 『炎』", "Mrs. GREEN APPLE – 「青と夏」"
        let lenticHandled: Bool = {
            if let regex = CompiledRegex.lenticLeft,
               let m = regex.firstMatch(in: working, range: NSRange(location: 0, length: (working as NSString).length)),
               let r1 = Range(m.range(at: 1), in: working),
               let r2 = Range(m.range(at: 2), in: working) {
                let left = String(working[r1]).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = String(working[r2]).trimmingCharacters(in: .whitespacesAndNewlines)
                let lowLeft = left.lowercased()
                let isNoise = lowLeft.contains("official") || lowLeft.contains("lyric") || lowLeft.contains("mv")
                    || lowLeft.contains("sub") || lowLeft.contains("audio") || lowLeft.contains("full")
                if !isNoise && !left.isEmpty && !right.isEmpty {
                    let cArtist = canonicalizeDualScriptArtist(left)
                    let cTitle = cleanDualScriptTitle(right)
                    resolvedTitle = cTitle
                    resolvedArtist = cArtist
                    appendCandidate(title: cTitle, artist: cArtist)
                    appendCandidate(title: left, artist: cTitle)
                    return true
                }
            }
            if let regex = CompiledRegex.lenticRight,
               let m = regex.firstMatch(in: working, range: NSRange(location: 0, length: (working as NSString).length)),
               let r1 = Range(m.range(at: 1), in: working),
               let r2 = Range(m.range(at: 2), in: working) {
                let left = replaceMatches(String(working[r1]), regex: CompiledRegex.trailingDashRun, with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let inside = String(working[r2]).trimmingCharacters(in: .whitespacesAndNewlines)
                let lowInside = inside.lowercased()
                let isNoise = lowInside.contains("official") || lowInside.contains("lyric") || lowInside == "mv"
                if !isNoise && !left.isEmpty && !inside.isEmpty {
                    let cArtist = canonicalizeDualScriptArtist(left)
                    let cTitle = cleanDualScriptTitle(inside)
                    resolvedTitle = cTitle
                    resolvedArtist = cArtist
                    appendCandidate(title: cTitle, artist: cArtist)
                    return true
                }
            }
            if let regex = CompiledRegex.cjkCornerBracketsYT,
               let m = regex.firstMatch(in: working, range: NSRange(location: 0, length: (working as NSString).length)),
               let r1 = Range(m.range(at: 1), in: working),
               let r2 = Range(m.range(at: 2), in: working) {
                let left = String(working[r1]).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = String(working[r2]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !left.isEmpty && !right.isEmpty {
                    let cArtist = canonicalizeDualScriptArtist(left)
                    let cTitle = cleanDualScriptTitle(right)
                    resolvedTitle = cTitle
                    resolvedArtist = cArtist
                    appendCandidate(title: cTitle, artist: cArtist)
                    return true
                }
            }
            return false
        }()

        // Check quoted pattern: Artist 'Title' / NewJeans (뉴진스) 'Super Shy' / Red Velvet 레드벨벳 'Feel My Rhythm' / aespa 에스파 'Next Level' aespa Company ver.
        let quoteHandled: Bool = {
            guard !lenticHandled, !working.contains(" - ") else { return false }
            for regex in CompiledRegex.quotedYTTitlePatterns {
                if let regex,
                   let m = regex.firstMatch(in: working, range: NSRange(location: 0, length: (working as NSString).length)),
                   let r1 = Range(m.range(at: 1), in: working),
                   let r2 = Range(m.range(at: 2), in: working) {
                    var qArtist = String(working[r1]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let qTokens = qArtist.split(separator: " ").map(String.init)
                    if qTokens.count >= 2,
                       let lastTok = qTokens.last,
                       containsCJKOrHangul(lastTok),
                       !containsCJKOrHangul(qTokens[0]) {
                        qArtist = qTokens.dropLast().joined(separator: " ")
                    }
                    let qTitle = cleanDualScriptTitle(String(working[r2]))
                    if !qArtist.isEmpty && !qTitle.isEmpty {
                        let cArtist = canonicalizeDualScriptArtist(qArtist)
                        resolvedTitle = qTitle
                        resolvedArtist = cArtist
                        appendCandidate(title: qTitle, artist: cArtist)
                        return true
                    }
                }
            }
            // Also handle `"Title" Artist` (e.g. `"Ainda Bem" Marisa Monte`) when trailing part is known or matches channel.
            if let trailRegex = CompiledRegex.quotedTitleThenArtist,
               let m = trailRegex.firstMatch(in: working, range: NSRange(location: 0, length: (working as NSString).length)),
               let r1 = Range(m.range(at: 1), in: working),
               let r2 = Range(m.range(at: 2), in: working) {
                let qTitle = cleanDualScriptTitle(String(working[r1]))
                let qTrail = String(working[r2]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !qTitle.isEmpty && !qTrail.isEmpty && !isJunkArtistString(qTrail) && !looksLikeUploaderChannel(qTrail) {
                    let chMatch = rawAuthor.map { normalizeLookupKey(qTrail) == normalizeLookupKey($0) } ?? false
                    if isDualScriptKnownArtist(qTrail) || chMatch {
                        let cArtist = canonicalizeDualScriptArtist(qTrail)
                        resolvedTitle = qTitle
                        resolvedArtist = cArtist
                        appendCandidate(title: qTitle, artist: cArtist)
                        return true
                    }
                }
            }
            return false
        }()

        var splitTitleOnlyPriority: [String] = []
        var pipeHandled = false

        // Check multi-segment pipe blurb BEFORE generic backwards separator:
        // e.g. "Tujhe Kitna Chahne Lage | Kabir Singh | Mithoon Feat. Arijit Singh | ..."
        //      "Bad Bunny - Tití Me Preguntó | Un Verano Sin Ti"
        //      "Tera Hone Laga Hoon - Ajab Prem Ki Ghazab Kahani | Atif Aslam | ..."
        //      "Maan Meri Jaan | Official Music Video | Champagne Talk | King"
        //      "Raataan Lambiyan – Official Video | Shershaah | Sidharth – Kiara | Tanishk B| Jubin Nautiyal |Asees"
        if !lenticHandled && !quoteHandled && working.contains("|") {
            let pipeSegs = replaceMatches(working, regex: CompiledRegex.pipeSeparator, with: "\u{001F}")
                .components(separatedBy: "\u{001F}")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if pipeSegs.count >= 2 {
                let head = cleanAndExtractYouTubeTitle(stripLeadingTrackNumber(pipeSegs[0])).cleanedTitle
                var tailArtist: String?
                var fallbackComposer: String?
                for seg in pipeSegs.dropFirst() {
                    if let found = findKnownArtistInBlurb(seg, rawChannel: rawAuthor) {
                        if composerFirstFilter.contains(found) {
                            if fallbackComposer == nil { fallbackComposer = found }
                        } else {
                            tailArtist = found
                            break
                        }
                    }
                }
                if tailArtist == nil { tailArtist = fallbackComposer }

                let dashSegs = splitDashSegmentsOutsideParens(head)
                if dashSegs.count >= 2 {
                    let hLeft = dashSegs[0]
                    let hRight = dashSegs[dashSegs.count - 1]
                    if isDualScriptKnownArtist(hLeft) && !isDualScriptKnownArtist(hRight) {
                        pipeHandled = true
                        resolvedArtist = canonicalizeDualScriptArtist(hLeft)
                        resolvedTitle = cleanDualScriptTitle(stripTrailingArtistCreditsFromSongTitle(hRight))
                        appendCandidate(title: resolvedTitle, artist: resolvedArtist)
                    } else if !isDualScriptKnownArtist(hLeft) && !isDualScriptKnownArtist(hRight), let ta = tailArtist {
                        pipeHandled = true
                        resolvedArtist = ta
                        resolvedTitle = cleanDualScriptTitle(stripTrailingArtistCreditsFromSongTitle(hLeft))
                        appendCandidate(title: resolvedTitle, artist: ta)
                        appendCandidate(title: resolvedTitle, artist: nil)
                    }
                } else if let ta = tailArtist, !head.isEmpty {
                    pipeHandled = true
                    resolvedArtist = ta
                    resolvedTitle = cleanDualScriptTitle(stripTrailingArtistCreditsFromSongTitle(head))
                    appendCandidate(title: resolvedTitle, artist: ta)
                    appendCandidate(title: resolvedTitle, artist: nil)
                }
            }
        }

        // Check "A - B" / "Artist - Album - Title" (outside parens, with " - ", " — ", " – ", " _ ", " | ", " / ", ": ", or tight hyphen)
        var dashHandled = false
        if !lenticHandled && !quoteHandled && !pipeHandled {
            var overridePair: (String, String)?
            // Dual-script repeated pair: "米津玄師 - 感電   Kenshi Yonezu - KANDEN"
            if let dupRegex = CompiledRegex.dualScriptRepeatedPair,
               let m = dupRegex.firstMatch(in: working, range: NSRange(location: 0, length: (working as NSString).length)),
               let r1 = Range(m.range(at: 1), in: working),
               let r2 = Range(m.range(at: 2), in: working),
               let r3 = Range(m.range(at: 3), in: working) {
                let a1 = String(working[r1]).trimmingCharacters(in: .whitespacesAndNewlines)
                let t1 = String(working[r2]).trimmingCharacters(in: .whitespacesAndNewlines)
                let a2 = String(working[r3]).trimmingCharacters(in: .whitespacesAndNewlines)
                if normalizeLookupKey(canonicalizeDualScriptArtist(a1)) == normalizeLookupKey(canonicalizeDualScriptArtist(a2)) {
                    overridePair = (a1, t1)
                }
            }

            // 3+ dash segments outside parens:
            // Handle "06 - Artist - Title", "Album - 6 - Title" (e.g. "Minecraft Volume Alpha - 6 - Moog City"),
            // "Artist - Title - Album/OST/Volume" (e.g. "C418 - Moog City - Minecraft Volume Alpha"),
            // and "Artist - Album - Title" (e.g. "Racionais - Sobrevivendo no Inferno - Diário de um Detento").
            if overridePair == nil {
                var segs = splitDashSegmentsOutsideParens(working)
                if segs.count >= 3, isTrackNumberSegment(segs[0]) {
                    segs.removeFirst()
                }
                if segs.count == 2 {
                    let firstSeg = stripLeadingTrackNumber(segs[0])
                    let secondSeg = segs[1]
                    if !firstSeg.isEmpty && !secondSeg.isEmpty {
                        overridePair = (firstSeg, secondSeg)
                    }
                } else if segs.count >= 3 {
                    let firstSeg = stripLeadingTrackNumber(segs[0])
                    let midSeg = segs[1]
                    let lastSeg = segs[segs.count - 1]
                    if segs.count == 3, isTrackNumberSegment(midSeg), !firstSeg.isEmpty, !lastSeg.isEmpty {
                        // e.g. "Minecraft Volume Alpha - 6 - Moog City" or "C418 - 06 - Moog City"
                        overridePair = (firstSeg, lastSeg)
                    } else if isLikelyAlbumOrReleaseSegment(lastSeg), !isLikelyAlbumOrReleaseSegment(midSeg), !firstSeg.isEmpty, !midSeg.isEmpty {
                        // e.g. "C418 - Moog City - Minecraft Volume Alpha", "Toby Fox - Megalovania - Undertale OST"
                        overridePair = (firstSeg, midSeg)
                    } else if !isLikelyContextOrShowPrefix(segs[0]),
                              !firstSeg.isEmpty && !lastSeg.isEmpty && (isDualScriptKnownArtist(firstSeg) || lookup(lastSeg) == nil) {
                        overridePair = (firstSeg, lastSeg)
                    }
                }
            }

            var leftSplitRaw: String?
            var rightSplitRaw: String?
            if let (l, r) = overridePair {
                leftSplitRaw = stripLeadingTrackNumber(l)
                rightSplitRaw = r
            } else {
                var matchedRange = lastSeparatorRangeOutsideParens(working, separators: [" - ", " — ", " – ", " _ ", " | "])
                if matchedRange == nil {
                    matchedRange = lastSeparatorRangeOutsideParens(working, separators: [" / "])
                }
                if matchedRange == nil, let colonRange = lastSeparatorRangeOutsideParens(working, separators: [": "]) {
                    let cLeft = String(working[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let cRight = String(working[colonRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cLeft.isEmpty && !cRight.isEmpty && (isDualScriptKnownArtist(cLeft) || (rawAuthor.map { normalizeLookupKey($0) == normalizeLookupKey(cLeft) } ?? false)) {
                        matchedRange = colonRange
                    }
                }
                if matchedRange == nil,
                   let tightRegex = CompiledRegex.tightDashSeparator,
                   let lastMatch = tightRegex.matches(in: working, range: NSRange(location: 0, length: (working as NSString).length))
                    .last(where: { m in
                        Range(m.range, in: working).map { !isIndexInsideParensOrBrackets(working, index: $0.lowerBound) } ?? false
                    }),
                   let r = Range(lastMatch.range, in: working) {
                    matchedRange = r
                }
                if let range = matchedRange {
                    leftSplitRaw = stripLeadingTrackNumber(String(working[..<range.lowerBound]))
                    var rRaw = String(working[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let pipeRange = lastSeparatorRangeOutsideParens(rRaw, separators: [" | "]) {
                        let beforePipe = String(rRaw[..<pipeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !beforePipe.isEmpty { rRaw = beforePipe }
                    }
                    rightSplitRaw = rRaw
                }
            }

            if let leftRaw = leftSplitRaw, let rightRaw = rightSplitRaw {
                let left = extractBracketedProjectTag(from: leftRaw).cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                let right = extractBracketedProjectTag(from: rightRaw).cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                if !left.isEmpty && !right.isEmpty {
                    dashHandled = true
                    let leftKnown = isDualScriptKnownArtist(left) || isDualScriptKnownArtist(canonicalizeSplitArtistName(left))
                    let rightKnown = isDualScriptKnownArtist(right) || isDualScriptKnownArtist(canonicalizeSplitArtistName(right))
                    let leftIsContext = isLikelyContextOrShowPrefix(left) || isLikelyAlbumOrReleaseSegment(left)
                    let rightIsContext = isLikelyContextOrShowPrefix(right) || isLikelyAlbumOrReleaseSegment(right)
                    let leftChannelArtist = classifyYouTubeChannel(
                        rawAuthor,
                        parsedTitleArtist: left,
                        isTopicChannel: isTopicChannel,
                        isOfficialArtistChannel: isOfficialArtistChannel
                    ).artist
                    let rightChannelArtist = classifyYouTubeChannel(
                        rawAuthor,
                        parsedTitleArtist: right,
                        isTopicChannel: isTopicChannel,
                        isOfficialArtistChannel: isOfficialArtistChannel
                    ).artist

                    let leftMatchesChannel = leftChannelArtist.map { normalizeLookupKey($0) == normalizeLookupKey(canonicalizeSplitArtistName(left, channelArtist: $0)) } ?? false
                    let rightMatchesChannel = rightChannelArtist.map { normalizeLookupKey($0) == normalizeLookupKey(canonicalizeSplitArtistName(right, channelArtist: $0)) } ?? false
                    let channelPrecheck = rightMatchesChannel ? rightChannelArtist : leftChannelArtist

                    let canonLeft = canonicalizeSplitArtistName(left, channelArtist: channelPrecheck)
                    let canonRight = canonicalizeSplitArtistName(right, channelArtist: channelPrecheck)
                    let cleanLeftSong = cleanDualScriptTitle(stripTrailingArtistCreditsFromSongTitle(left))
                    let cleanRightSong = cleanDualScriptTitle(stripTrailingArtistCreditsFromSongTitle(right))

                    if leftIsContext && !rightIsContext {
                        resolvedTitle = cleanRightSong
                        resolvedArtist = nil
                        appendCandidate(title: resolvedTitle, artist: left)
                        appendCandidate(title: left, artist: resolvedTitle)
                        splitTitleOnlyPriority = [resolvedTitle, left]
                    } else if rightIsContext && !leftIsContext {
                        resolvedTitle = cleanLeftSong
                        resolvedArtist = nil
                        appendCandidate(title: resolvedTitle, artist: right)
                        appendCandidate(title: right, artist: resolvedTitle)
                        splitTitleOnlyPriority = [resolvedTitle, right]
                    } else if !leftKnown && lookup(right) == nil && right.contains(","), let blurbArtist = findKnownArtistInBlurb(right, rawChannel: rawAuthor) {
                        resolvedTitle = cleanLeftSong
                        resolvedArtist = blurbArtist
                        appendCandidate(title: resolvedTitle, artist: blurbArtist)
                        splitTitleOnlyPriority = [resolvedTitle]
                    } else if (rightKnown && !leftKnown) || (rightMatchesChannel && !leftMatchesChannel) {
                        resolvedTitle = cleanLeftSong
                        resolvedArtist = canonRight
                        appendCandidate(title: resolvedTitle, artist: canonRight)
                        appendCandidate(title: cleanRightSong, artist: canonLeft)
                        splitTitleOnlyPriority = [resolvedTitle, cleanRightSong]
                    } else if (leftKnown && !rightKnown) || (leftMatchesChannel && !rightMatchesChannel) {
                        resolvedTitle = cleanRightSong
                        resolvedArtist = canonLeft
                        appendCandidate(title: resolvedTitle, artist: canonLeft)
                        appendCandidate(title: cleanLeftSong, artist: canonRight)
                        splitTitleOnlyPriority = [resolvedTitle, cleanLeftSong]
                    } else if looksLikeUploaderChannel(left) || isJunkArtistString(left) {
                        resolvedTitle = cleanRightSong
                        resolvedArtist = nil
                        appendCandidate(title: resolvedTitle, artist: left)
                        appendCandidate(title: left, artist: resolvedTitle)
                        splitTitleOnlyPriority = [resolvedTitle, left]
                    } else if looksLikeUploaderChannel(right) || isJunkArtistString(right) {
                        resolvedTitle = cleanLeftSong
                        resolvedArtist = nil
                        appendCandidate(title: resolvedTitle, artist: right)
                        appendCandidate(title: right, artist: resolvedTitle)
                        splitTitleOnlyPriority = [resolvedTitle, right]
                    } else if Self.looksReversedSongBeforeArtist(left: left, right: right) {
                        resolvedTitle = cleanLeftSong
                        resolvedArtist = canonRight
                        appendCandidate(title: resolvedTitle, artist: canonRight)
                        appendCandidate(title: cleanRightSong, artist: canonLeft)
                        splitTitleOnlyPriority = [resolvedTitle, cleanRightSong]
                    } else {
                        resolvedTitle = cleanRightSong
                        resolvedArtist = canonLeft
                        appendCandidate(title: resolvedTitle, artist: canonLeft)
                        appendCandidate(title: cleanLeftSong, artist: canonRight)
                        splitTitleOnlyPriority = [resolvedTitle, cleanLeftSong]
                    }
                }
            }
        }

        // Check "Title by Artist" when no dash/CJK/quote/pipe split matched.
        var byHandled = false
        if !lenticHandled && !quoteHandled && !pipeHandled && !dashHandled,
           let byRegex = CompiledRegex.titleByArtist,
           let match = byRegex.matches(in: working, range: NSRange(location: 0, length: (working as NSString).length)).last,
           let r1 = Range(match.range(at: 1), in: working),
           let r2 = Range(match.range(at: 2), in: working) {
            let lhs = extractBracketedProjectTag(from: String(working[r1])).cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            let rhs = extractBracketedProjectTag(from: String(working[r2])).cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            if !lhs.isEmpty && !rhs.isEmpty && !isLikelyTitleByArtistPrepositionFalsePositive(lhs: lhs, rhs: rhs) {
                byHandled = true
                let cArtist = canonicalizeDualScriptArtist(rhs)
                resolvedTitle = cleanDualScriptTitle(stripTrailingArtistCreditsFromSongTitle(lhs))
                resolvedArtist = cArtist
                appendCandidate(title: resolvedTitle, artist: cArtist)
                appendCandidate(title: working, artist: nil)
                appendCandidate(title: resolvedTitle, artist: nil)
            }
        }

        // Strip trailing project tags when nothing else split, or recover "Artist Title (Korean Title)" unseparated uploads
        // (e.g. "Red Velvet Red Flavor Lyrics (레드벨벳 빨간 맛 가사)", "Stray Kids Thunderous Lyrics (스트레이키즈 소리꾼 가사)").
        var parenCJKAlternateTitle: String?
        if !lenticHandled && !quoteHandled && !pipeHandled && !dashHandled && !byHandled {
            if let parenRegex = CompiledRegex.parenContent2To55,
               let pm = parenRegex.firstMatch(in: working, range: NSRange(location: 0, length: (working as NSString).length)),
               let pr = Range(pm.range(at: 1), in: working) {
                let inner = String(working[pr]).trimmingCharacters(in: .whitespacesAndNewlines)
                if containsCJKOrHangul(inner) {
                    var strippedInner = replaceMatches(inner, regex: CompiledRegex.cjkLyricsSuffix, with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let iWords = strippedInner.split(separator: " ").map(String.init)
                    if iWords.count >= 2 && lookup(iWords[0]) != nil {
                        strippedInner = iWords.dropFirst().joined(separator: " ")
                    }
                    if !strippedInner.isEmpty {
                        parenCJKAlternateTitle = strippedInner
                    }
                }
            }

            let strippedWhole = replaceMatches(
                extractBracketedProjectTag(from: working).cleaned,
                regex: CompiledRegex.leadingTwoDigitDot,
                with: ""
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            if !strippedWhole.isEmpty {
                resolvedTitle = cleanDualScriptTitle(stripTrailingArtistCreditsFromSongTitle(strippedWhole))
            }
            let chInfo = classifyYouTubeChannel(
                rawAuthor,
                parsedTitleArtist: nil,
                isTopicChannel: isTopicChannel,
                isOfficialArtistChannel: isOfficialArtistChannel
            )
            if chInfo.artist == nil {
                let words = resolvedTitle.split(separator: " ").map(String.init)
                if words.count >= 2 {
                    for prefixLen in stride(from: min(words.count - 1, 4), through: 1, by: -1) {
                        let prefix = words[..<prefixLen].joined(separator: " ")
                        let rest = words[prefixLen...].joined(separator: " ")
                        if let hit = lookup(prefix),
                           !hit.requiresSeparatedContext,
                           normalizeLookupKey(hit.canonicalName).count >= 4,
                           !rest.isEmpty {
                            resolvedArtist = hit.canonicalName
                            resolvedTitle = cleanDualScriptTitle(rest)
                            appendCandidate(title: resolvedTitle, artist: hit.canonicalName)
                            if let altCJK = parenCJKAlternateTitle {
                                appendCandidate(title: altCJK, artist: hit.canonicalName)
                            }
                            break
                        }
                    }
                }
            }
        }

        // Rule 3 / Rule 5: Classify channel (- Topic, VEVO, official artist badge/channel vs fan/leak/uploader).
        let channelInfo = classifyYouTubeChannel(
            rawAuthor,
            parsedTitleArtist: resolvedArtist,
            isTopicChannel: isTopicChannel,
            isOfficialArtistChannel: isOfficialArtistChannel
        )
        if resolvedArtist == nil, let channelArtist = channelInfo.artist, !channelArtist.isEmpty {
            resolvedArtist = channelArtist
            appendCandidate(title: resolvedTitle, artist: channelArtist)
            if let altCJK = parenCJKAlternateTitle {
                appendCandidate(title: altCJK, artist: channelArtist)
            }
        }

        if let artist = resolvedArtist, isUnknownArtistPlaceholder(artist) || isJunkArtistString(artist) {
            resolvedArtist = nil
        }

        if !splitTitleOnlyPriority.isEmpty {
            for t in splitTitleOnlyPriority {
                appendCandidate(title: t, artist: nil)
            }
        } else {
            appendCandidate(title: resolvedTitle, artist: resolvedArtist)
            if let altCJK = parenCJKAlternateTitle {
                appendCandidate(title: altCJK, artist: resolvedArtist)
                appendCandidate(title: altCJK, artist: nil)
            }
            appendCandidate(title: resolvedTitle, artist: nil)
        }

        if resolvedTitle.isEmpty {
            resolvedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return YouTubeTrackMetadata(
            title: resolvedTitle,
            artist: resolvedArtist,
            uploader: channelInfo.uploader,
            smallLabels: smallLabels,
            candidates: candidates
        )
    }

    /// Sanitizes raw YouTube video titles & uploader channel names into clean track metadata (`title`, `artist`).
    static func sanitizeYouTubeTrackLabels(rawTitle: String, rawAuthor: String?) -> (title: String, artist: String?) {
        let details = sanitizeYouTubeTrackDetails(rawTitle: rawTitle, rawAuthor: rawAuthor)
        return (details.title, details.artist)
    }

    /// Sanitizes tags and filenames for a locally imported audio/video file (Files, Wi-Fi Transfer, Photos, Inbox),
    /// trusting genuine embedded Artist tags instead of treating them as YouTube uploader channels and preserving
    /// `"Artist - Title"` ordering when neither side is in the offline catalog.
    static func sanitizeLocalFileTrackDetails(
        rawTitle: String,
        rawArtistTag: String?,
        fileName: String? = nil,
        ignoredChannels: Set<String> = []
    ) -> YouTubeTrackMetadata {
        let trimmedInputTitle = stripFileExtension(rawTitle.trimmingCharacters(in: .whitespacesAndNewlines))
        let fallbackBase = stripFileExtension((fileName ?? rawTitle).trimmingCharacters(in: .whitespacesAndNewlines))
        let workingRaw = trimmedInputTitle.isEmpty ? fallbackBase : trimmedInputTitle

        let cleanedTag: String? = {
            guard let rawA = rawArtistTag?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawA.isEmpty,
                  !isUnknownArtistPlaceholder(rawA),
                  !isJunkArtistString(rawA) else {
                return nil
            }
            var stripped = replaceMatches(rawA, regex: CompiledRegex.topicSuffix, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if lookup(stripped) == nil {
                let withoutLeakSuffix = replaceMatches(stripped, regex: CompiledRegex.leakVaultArchiveSuffix, with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !withoutLeakSuffix.isEmpty {
                    stripped = withoutLeakSuffix
                }
            }
            guard !stripped.isEmpty,
                  !isUnknownArtistPlaceholder(stripped),
                  !isJunkArtistString(stripped),
                  !isExactKnownChannel(stripped, customIgnoredChannels: ignoredChannels) else {
                return nil
            }
            return canonicalizeDualScriptArtist(stripped)
        }()

        // Strip leading disc/track prefix (`01. `, `04 - Artist - Song`, `01 - Chakras`) without mangling numbered song titles like `24 - Kanye West`.
        let stripFileTrackPrefix: (String) -> String = { text in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanedTag != nil {
                return stripLeadingTrackNumber(trimmed)
            }
            if let regex = CompiledRegex.fileLeadingTrackPrefix {
                let ns = NSRange(trimmed.startIndex..., in: trimmed)
                let cleaned = regex.stringByReplacingMatches(in: trimmed, range: ns, withTemplate: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { return cleaned }
            }
            if let dashNumRegex = CompiledRegex.fileLeadingDashNumber {
                let ns = NSRange(trimmed.startIndex..., in: trimmed)
                if let match = dashNumRegex.firstMatch(in: trimmed, range: ns),
                   let numRange = Range(match.range(at: 1), in: trimmed),
                   let rightRange = Range(match.range(at: 2), in: trimmed) {
                    let numStr = String(trimmed[numRange])
                    let right = String(trimmed[rightRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let rightBase = replaceMatches(right, regex: CompiledRegex.trailingBrackets, with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let isLeadingZeroTrackNum = numStr.count == 2 && numStr.hasPrefix("0")
                    if !right.isEmpty && (isLeadingZeroTrackNum || (lookup(right) == nil && lookup(rightBase) == nil)) {
                        return right
                    }
                }
            }
            return trimmed
        }

        let precleaned = cleanAndExtractYouTubeTitle(stripFileTrackPrefix(workingRaw))
        let smallLabels = precleaned.smallLabels
        var cleanTitle = stripBrowserPageTitleSuffix(precleaned.cleanedTitle)
        if cleanTitle.isEmpty {
            cleanTitle = precleaned.cleanedTitle.isEmpty ? workingRaw : precleaned.cleanedTitle
        }

        if let explicitArtist = cleanedTag {
            // Only strip redundant `"<Artist> - "` prefix / `" - <Artist>"` suffix when one side matches the tag;
            // never split valid titles like `"House of Balloons / Glass Table Girls"` into a fake artist.
            if let dashRange = lastSeparatorRangeOutsideParens(cleanTitle, separators: [" - ", " — ", " – ", " _ "]) {
                let left = String(cleanTitle[..<dashRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = String(cleanTitle[dashRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                let tagNorm = normalizeLookupKey(explicitArtist)
                if !left.isEmpty, !right.isEmpty {
                    if normalizeLookupKey(left) == tagNorm {
                        cleanTitle = right
                    } else if normalizeLookupKey(right) == tagNorm {
                        cleanTitle = left
                    }
                }
            }
            if cleanTitle.isEmpty { cleanTitle = workingRaw }
            return YouTubeTrackMetadata(
                title: cleanTitle,
                artist: explicitArtist,
                uploader: nil,
                smallLabels: smallLabels,
                candidates: [YouTubeTitleArtistCandidate(title: cleanTitle, artist: explicitArtist)]
            )
        }

        // Untagged file: use "<Artist> - <Title>" default ordering for local files while keeping swapped candidate for matching.
        let untagged = sanitizeYouTubeTrackDetails(rawTitle: cleanTitle, rawAuthor: nil)
        var mergedLabels = smallLabels
        var seenLabels = Set(smallLabels.map { $0.lowercased() })
        for label in untagged.smallLabels where seenLabels.insert(label.lowercased()).inserted {
            mergedLabels.append(label)
        }
        if untagged.artist == nil,
           let firstCand = untagged.candidates.first,
           let candArtist = firstCand.artist,
           !candArtist.isEmpty,
           !isJunkArtistString(candArtist) {
            return YouTubeTrackMetadata(
                title: firstCand.title,
                artist: candArtist,
                uploader: nil,
                smallLabels: mergedLabels,
                candidates: untagged.candidates
            )
        }
        if mergedLabels != untagged.smallLabels {
            return YouTubeTrackMetadata(
                title: untagged.title,
                artist: untagged.artist,
                uploader: untagged.uploader,
                smallLabels: mergedLabels,
                candidates: untagged.candidates
            )
        }
        return untagged
    }

    /// Parses filenames/tags like `"Always - Ye (Bully).mp4"`, `"Babe - HyunA.mp4"`, `"Crank That (Soulja Boy).webm"`,
    /// or `"LOVE SCENARIO- iKON.mp4"`, cleanly separating song title, canonical artist, featured artists, and project tags.
    static func parseTrackHints(
        rawTitle: String,
        rawArtistTag: String? = nil,
        fileName: String? = nil,
        ignoredChannels: Set<String> = [],
        trustArtistTag: Bool = false
    ) -> ParsedTrackHints {
        let baseRaw = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (fileName ?? rawTitle)
            : rawTitle
        let precleaned = cleanAndExtractYouTubeTitle(
            stripFileExtension(baseRaw).trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let trimmed = precleaned.cleanedTitle
        let (_, featuredFromBrackets) = extractFeaturesAndStripNoise(
            from: stripBrowserPageTitleSuffix(stripFileExtension(baseRaw).trimmingCharacters(in: .whitespacesAndNewlines))
        )
        let withoutNoise = trimmed
        let (wholeStripped, wholeAlbum, wholeExplicitSingle, wholeParenArtist) = extractBracketedProjectTag(from: withoutNoise)

        let cleanedArtistTag = rawArtistTag.flatMap { cleanChannelOrTagNoise($0) }
        let tagIsChannel = cleanedArtistTag.map {
            isJunkArtistString($0) || looksLikeUploaderChannel($0, customIgnoredChannels: ignoredChannels)
        } ?? false

        // Find last separator match (`" - "`, `" — "`, `" – "`, `" _ "`, `" | "`, `" / "`, `": "`, or tight hyphen) outside parens.
        var matchedSplitRange = lastSeparatorRangeOutsideParens(withoutNoise, separators: [" - ", " — ", " – ", " _ ", " | "])
        if matchedSplitRange == nil {
            matchedSplitRange = lastSeparatorRangeOutsideParens(withoutNoise, separators: [" / "])
        }
        if matchedSplitRange == nil, let colonRange = lastSeparatorRangeOutsideParens(withoutNoise, separators: [": "]) {
            let cLeft = String(withoutNoise[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cLeft.isEmpty && isDualScriptKnownArtist(cLeft) {
                matchedSplitRange = colonRange
            }
        }
        if matchedSplitRange == nil,
           let tightRegex = CompiledRegex.tightDashSeparator,
           let lastMatch = tightRegex.matches(
               in: withoutNoise,
               range: NSRange(location: 0, length: (withoutNoise as NSString).length)
           ).last(where: { m in
               Range(m.range, in: withoutNoise).map { !isIndexInsideParensOrBrackets(withoutNoise, index: $0.lowerBound) } ?? false
           }),
           let r = Range(lastMatch.range, in: withoutNoise) {
            matchedSplitRange = r
        }

        // CJK lenticular-bracket artist (`【Ado】うっせぇわ` OR `周杰倫 Jay Chou【稻香】`).
        if matchedSplitRange == nil,
           let lenticRegex = CompiledRegex.lenticLeft,
           let m = lenticRegex.firstMatch(in: withoutNoise, range: NSRange(location: 0, length: (withoutNoise as NSString).length)),
           let r1 = Range(m.range(at: 1), in: withoutNoise),
           let r2 = Range(m.range(at: 2), in: withoutNoise) {
            let lArtRaw = String(withoutNoise[r1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let lSong = cleanDualScriptTitle(String(withoutNoise[r2]))
            let lowLArt = lArtRaw.lowercased()
            let isNoiseTag = lowLArt.contains("official") || lowLArt.contains("lyric") || lowLArt.contains("mv")
                || lowLArt.contains("sub") || lowLArt.contains("audio") || lowLArt.contains("full")
                || lowLArt.contains("歌詞") || lowLArt.contains("和訳")
            if !isNoiseTag, !lArtRaw.isEmpty, !lSong.isEmpty {
                let cArt = canonicalizeDualScriptArtist(lArtRaw)
                return ParsedTrackHints(
                    songTitle: lSong,
                    artistHint: cArt,
                    allArtists: mergeUniqueArtists([cArt], featuredFromBrackets),
                    albumHint: wholeAlbum,
                    isExplicitSingle: wholeExplicitSingle,
                    alternatePair: nil
                )
            }
        }
        if matchedSplitRange == nil,
           let lenticRight = CompiledRegex.lenticRight,
           let m = lenticRight.firstMatch(in: withoutNoise, range: NSRange(location: 0, length: (withoutNoise as NSString).length)),
           let r1 = Range(m.range(at: 1), in: withoutNoise),
           let r2 = Range(m.range(at: 2), in: withoutNoise) {
            let lArtRaw = String(withoutNoise[r1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let inside = String(withoutNoise[r2]).trimmingCharacters(in: .whitespacesAndNewlines)
            let lowInside = inside.lowercased()
            let isNoiseTag = lowInside.contains("official") || lowInside.contains("lyric") || lowInside == "mv"
            if !isNoiseTag, !lArtRaw.isEmpty, !inside.isEmpty {
                let cArt = canonicalizeDualScriptArtist(lArtRaw)
                let lSong = cleanDualScriptTitle(inside)
                return ParsedTrackHints(
                    songTitle: lSong,
                    artistHint: cArt,
                    allArtists: mergeUniqueArtists([cArt], featuredFromBrackets),
                    albumHint: wholeAlbum,
                    isExplicitSingle: wholeExplicitSingle,
                    alternatePair: nil
                )
            }
        }

        // CJK corner-bracket split when no dash separator exists (e.g. `YOASOBI「アイドル」` or `米津玄師『Lemon』`).
        if matchedSplitRange == nil,
           let cjkRegex = CompiledRegex.cjkCornerBracketsHints,
           let m = cjkRegex.firstMatch(in: withoutNoise, range: NSRange(location: 0, length: (withoutNoise as NSString).length)),
           let r1 = Range(m.range(at: 1), in: withoutNoise),
           let r2 = Range(m.range(at: 2), in: withoutNoise) {
            let cjkArtist = canonicalizeYouTubeArtist(String(withoutNoise[r1]).trimmingCharacters(in: .whitespacesAndNewlines))
            let cjkSong = String(withoutNoise[r2]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cjkArtist.isEmpty && !cjkSong.isEmpty {
                return ParsedTrackHints(
                    songTitle: cjkSong,
                    artistHint: cjkArtist,
                    allArtists: mergeUniqueArtists([cjkArtist], featuredFromBrackets),
                    albumHint: nil,
                    isExplicitSingle: false,
                    alternatePair: nil
                )
            }
        }

        // K-Pop / quoted MV title format without dash (e.g. `NewJeans (뉴진스) 'Super Shy' Official MV` or `Ye 'Showtime'`).
        if matchedSplitRange == nil,
           let quoteRegex = CompiledRegex.quotedHintsTitle,
           let m = quoteRegex.firstMatch(in: withoutNoise, range: NSRange(location: 0, length: (withoutNoise as NSString).length)),
           let r1 = Range(m.range(at: 1), in: withoutNoise),
           let r2 = Range(m.range(at: 2), in: withoutNoise) {
            var qArtist = String(withoutNoise[r1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let qTokens = qArtist.split(separator: " ").map(String.init)
            if qTokens.count == 2,
               let second = qTokens.last,
               second.unicodeScalars.contains(where: { (0xAC00...0xD7AF).contains($0.value) || (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value) }) {
                qArtist = qTokens[0]
            }
            let cArtist = canonicalizeYouTubeArtist(qArtist)
            let qSong = String(withoutNoise[r2]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cArtist.isEmpty && !qSong.isEmpty {
                return ParsedTrackHints(
                    songTitle: qSong,
                    artistHint: cArtist,
                    allArtists: mergeUniqueArtists([cArtist], featuredFromBrackets),
                    albumHint: wholeAlbum,
                    isExplicitSingle: wholeExplicitSingle,
                    alternatePair: nil
                )
            }
        }

        if let range = matchedSplitRange {
            let leftRaw = stripLeadingTrackNumber(String(withoutNoise[..<range.lowerBound]))
            var rightRaw = String(withoutNoise[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            var trailingPipeAlbum: String?
            if let pipeRange = rightRaw.range(of: " | ", options: .backwards) {
                let afterPipe = String(rightRaw[pipeRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                let beforePipe = String(rightRaw[..<pipeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let lowAfter = afterPipe.lowercased()
                if !beforePipe.isEmpty, !afterPipe.isEmpty, afterPipe.count <= 60,
                   !lowAfter.contains("official"), !lowAfter.contains("lyric"), !lowAfter.contains("video") {
                    trailingPipeAlbum = afterPipe
                    rightRaw = beforePipe
                }
            }
            if !leftRaw.isEmpty && !rightRaw.isEmpty {
                let (left, leftAlbum, leftSingle, _) = extractBracketedProjectTag(from: leftRaw)
                let (right, rightAlbum, rightSingle, _) = extractBracketedProjectTag(from: rightRaw)
                let resolvedAlbum = trailingPipeAlbum ?? rightAlbum ?? leftAlbum ?? wholeAlbum
                let explicitSingle = leftSingle || rightSingle || wholeExplicitSingle

                let leftIsChannel = looksLikeUploaderChannel(left, customIgnoredChannels: ignoredChannels) ||
                    (cleanedArtistTag.map { normalizeLookupKey($0) == normalizeLookupKey(left) } ?? false)
                let rightIsChannel = looksLikeUploaderChannel(right, customIgnoredChannels: ignoredChannels) ||
                    (cleanedArtistTag.map { normalizeLookupKey($0) == normalizeLookupKey(right) } ?? false)

                if leftIsChannel && !rightIsChannel {
                    let tagArtists = (!tagIsChannel ? cleanedArtistTag.map { splitAndCanonicalize($0) } : nil) ?? []
                    return ParsedTrackHints(
                        songTitle: right,
                        artistHint: tagArtists.first,
                        allArtists: mergeUniqueArtists(tagArtists, featuredFromBrackets),
                        albumHint: resolvedAlbum,
                        isExplicitSingle: explicitSingle,
                        alternatePair: nil
                    )
                }
                if rightIsChannel && !leftIsChannel {
                    let tagArtists = (!tagIsChannel ? cleanedArtistTag.map { splitAndCanonicalize($0) } : nil) ?? []
                    return ParsedTrackHints(
                        songTitle: left,
                        artistHint: tagArtists.first,
                        allArtists: mergeUniqueArtists(tagArtists, featuredFromBrackets),
                        albumHint: resolvedAlbum,
                        isExplicitSingle: explicitSingle,
                        alternatePair: nil
                    )
                }

                if isLikelyContextOrShowPrefix(left) && !isLikelyContextOrShowPrefix(right) {
                    let tagArtists = (!tagIsChannel ? cleanedArtistTag.map { splitAndCanonicalize($0) } : nil) ?? []
                    return ParsedTrackHints(
                        songTitle: right,
                        artistHint: tagArtists.first,
                        allArtists: mergeUniqueArtists(tagArtists, featuredFromBrackets),
                        albumHint: resolvedAlbum,
                        isExplicitSingle: explicitSingle,
                        alternatePair: (song: left, artist: right)
                    )
                }
                if isLikelyContextOrShowPrefix(right) && !isLikelyContextOrShowPrefix(left) {
                    let tagArtists = (!tagIsChannel ? cleanedArtistTag.map { splitAndCanonicalize($0) } : nil) ?? []
                    return ParsedTrackHints(
                        songTitle: left,
                        artistHint: tagArtists.first,
                        allArtists: mergeUniqueArtists(tagArtists, featuredFromBrackets),
                        albumHint: resolvedAlbum,
                        isExplicitSingle: explicitSingle,
                        alternatePair: (song: right, artist: left)
                    )
                }

                let leftArtists = splitAndCanonicalize(left)
                let rightArtists = splitAndCanonicalize(right)
                let leftKnown = !left.isEmpty && (lookup(left) != nil || leftArtists.contains { lookup($0) != nil })
                let rightKnown = !right.isEmpty && (lookup(right) != nil || rightArtists.contains { lookup($0) != nil })

                if rightKnown && !leftKnown {
                    let all = mergeUniqueArtists(rightArtists, featuredFromBrackets)
                    let primary = (right.caseInsensitiveCompare("ye") == .orderedSame) ? "Ye" : (all.first ?? right)
                    return ParsedTrackHints(
                        songTitle: left,
                        artistHint: primary,
                        allArtists: all,
                        albumHint: resolvedAlbum,
                        isExplicitSingle: explicitSingle,
                        alternatePair: (song: right, artist: left)
                    )
                }
                if leftKnown && !rightKnown {
                    let all = mergeUniqueArtists(leftArtists, featuredFromBrackets)
                    let primary = (left.caseInsensitiveCompare("ye") == .orderedSame) ? "Ye" : (all.first ?? left)
                    return ParsedTrackHints(
                        songTitle: right,
                        artistHint: primary,
                        allArtists: all,
                        albumHint: resolvedAlbum,
                        isExplicitSingle: explicitSingle,
                        alternatePair: (song: left, artist: right)
                    )
                }

                if let cleanedArtistTag, !tagIsChannel,
                   normalizeLookupKey(cleanedArtistTag) == normalizeLookupKey(left) {
                    let tagArtists = splitAndCanonicalize(cleanedArtistTag)
                    let all = mergeUniqueArtists(tagArtists, featuredFromBrackets)
                    return ParsedTrackHints(
                        songTitle: right,
                        artistHint: all.first ?? canonicalizeYouTubeArtist(left),
                        allArtists: all,
                        albumHint: resolvedAlbum,
                        isExplicitSingle: explicitSingle,
                        alternatePair: nil
                    )
                }

                let resolvedArtist: String
                let resolvedSong: String
                let alt: (song: String, artist: String)?
                if let cleanedArtistTag, !tagIsChannel,
                   normalizeLookupKey(cleanedArtistTag) == normalizeLookupKey(right) {
                    resolvedSong = left
                    resolvedArtist = rightArtists.first ?? canonicalizeYouTubeArtist(cleanedArtistTag)
                    alt = nil
                } else if trustArtistTag, let cleanedArtistTag, !tagIsChannel {
                    // Valid embedded ID3 artist tag present: keep full title & explicit artist tag rather than
                    // splitting `"Title - Subtitle"` into a bogus artist.
                    let tagArtists = splitAndCanonicalize(cleanedArtistTag)
                    let tagAll = mergeUniqueArtists(tagArtists, featuredFromBrackets)
                    return ParsedTrackHints(
                        songTitle: wholeStripped.isEmpty ? trimmed : wholeStripped,
                        artistHint: tagAll.first ?? canonicalizeDualScriptArtist(cleanedArtistTag),
                        allArtists: tagAll,
                        albumHint: wholeAlbum,
                        isExplicitSingle: wholeExplicitSingle,
                        alternatePair: nil
                    )
                } else if trustArtistTag {
                    // Untagged local files default to "<Artist> - <Title>", EXCEPT when the left side clearly
                    // looks like a multi-word song phrase and the right side looks like a compact artist handle
                    // (e.g. "if only you knew - Datfootdive"). Always keep the opposite pair as alternatePair
                    // so catalog verification can confirm either orientation.
                    if Self.looksReversedSongBeforeArtist(left: left, right: right) {
                        resolvedSong = left
                        resolvedArtist = right.contains("&") || right.contains(",")
                            ? right
                            : (rightArtists.first ?? canonicalizeYouTubeArtist(right))
                        alt = (song: right, artist: left)
                    } else {
                        resolvedSong = right
                        resolvedArtist = left.contains("&") || left.contains(",")
                            ? left
                            : (leftArtists.first ?? canonicalizeYouTubeArtist(left))
                        alt = (leftArtists.count <= 1 && featuredFromBrackets.isEmpty) ? (song: left, artist: right) : nil
                    }
                } else {
                    let rightHasVersionTag = hasMatch(right, regex: CompiledRegex.rightSideVersionTag)
                    if Self.looksReversedSongBeforeArtist(left: left, right: right) && !rightHasVersionTag {
                        resolvedSong = left
                        resolvedArtist = right.contains("&") || right.contains(",")
                            ? right
                            : (rightArtists.first ?? canonicalizeYouTubeArtist(right))
                        alt = (rightArtists.count <= 1 && featuredFromBrackets.isEmpty) ? (song: right, artist: left) : nil
                    } else if rightHasVersionTag {
                        resolvedSong = right
                        resolvedArtist = left.contains("&") || left.contains(",")
                            ? left
                            : (leftArtists.first ?? canonicalizeYouTubeArtist(left))
                        alt = (leftArtists.count <= 1 && featuredFromBrackets.isEmpty) ? (song: left, artist: right) : nil
                    } else {
                        resolvedSong = left
                        resolvedArtist = right.contains("&") || right.contains(",")
                            ? right
                            : (rightArtists.first ?? canonicalizeYouTubeArtist(right))
                        alt = (rightArtists.count <= 1 && featuredFromBrackets.isEmpty) ? (song: right, artist: left) : nil
                    }
                }
                let pickedArtists = (resolvedSong == left) ? rightArtists : leftArtists
                let all = mergeUniqueArtists(pickedArtists, featuredFromBrackets)
                return ParsedTrackHints(
                    songTitle: resolvedSong,
                    artistHint: resolvedArtist,
                    allArtists: all,
                    albumHint: resolvedAlbum,
                    isExplicitSingle: explicitSingle,
                    alternatePair: alt
                )
            }
        }

        // Check "Title by Artist" when no dash/CJK/quote split matched.
        if let byRegex = CompiledRegex.titleByArtist,
           let match = byRegex.matches(in: withoutNoise, range: NSRange(location: 0, length: (withoutNoise as NSString).length)).last,
           let r1 = Range(match.range(at: 1), in: withoutNoise),
           let r2 = Range(match.range(at: 2), in: withoutNoise) {
            let lhs = extractBracketedProjectTag(from: String(withoutNoise[r1])).cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            let rhs = extractBracketedProjectTag(from: String(withoutNoise[r2])).cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            if !lhs.isEmpty && !rhs.isEmpty && !isLikelyTitleByArtistPrepositionFalsePositive(lhs: lhs, rhs: rhs) {
                let cArtist = canonicalizeYouTubeArtist(rhs)
                return ParsedTrackHints(
                    songTitle: lhs,
                    artistHint: cArtist,
                    allArtists: mergeUniqueArtists([cArtist], featuredFromBrackets),
                    albumHint: wholeAlbum,
                    isExplicitSingle: wholeExplicitSingle,
                    alternatePair: nil
                )
            }
        }

        let tagArtists = (!tagIsChannel ? cleanedArtistTag.map { splitAndCanonicalize($0) } : nil) ?? []
        let cleanTitle = stripLeadingTrackNumber(wholeStripped.isEmpty ? trimmed : wholeStripped)
        if tagArtists.isEmpty, let wholeParenArtist, !wholeParenArtist.isEmpty {
            let pArtists = splitAndCanonicalize(wholeParenArtist)
            let knownParen = lookup(wholeParenArtist) != nil || pArtists.contains { lookup($0) != nil }
            let primaryParen = pArtists.first ?? canonicalizeYouTubeArtist(wholeParenArtist)
            let allParen = mergeUniqueArtists(pArtists, featuredFromBrackets)
            return ParsedTrackHints(
                songTitle: cleanTitle.isEmpty ? trimmed : cleanTitle,
                artistHint: knownParen ? primaryParen : nil,
                allArtists: knownParen ? allParen : featuredFromBrackets,
                albumHint: knownParen ? wholeAlbum : wholeParenArtist,
                isExplicitSingle: wholeExplicitSingle,
                alternatePair: (song: cleanTitle.isEmpty ? trimmed : cleanTitle, artist: primaryParen)
            )
        }
        let all = mergeUniqueArtists(tagArtists, featuredFromBrackets)
        return ParsedTrackHints(
            songTitle: cleanTitle.isEmpty ? trimmed : cleanTitle,
            artistHint: all.first ?? (tagIsChannel ? nil : cleanedArtistTag),
            allArtists: all,
            albumHint: wholeAlbum,
            isExplicitSingle: wholeExplicitSingle,
            alternatePair: nil
        )
    }

    /// Heuristic tie-breaker for untagged filenames `"Left - Right"` when neither side is in the offline
    /// artist database: returns `true` when `left` reads like a multi-word song phrase/clause and `right`
    /// reads like a compact artist name/handle (e.g. `"if only you knew - Datfootdive"`).
    static func looksReversedSongBeforeArtist(left: String, right: String) -> Bool {
        let lTrim = left.trimmingCharacters(in: .whitespacesAndNewlines)
        let rTrim = right.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lTrim.isEmpty, !rTrim.isEmpty else { return false }

        // Collaboration markers on the left ("A & B - Song", "A, B - Song", "A x B - Song") mean left is Artist.
        if lTrim.contains("&") || lTrim.contains(",") || hasMatch(lTrim, regex: CompiledRegex.collabMarkerWord) {
            return false
        }
        // Collaboration markers on the right ("Song - A & B") strongly indicate right is Artist.
        if rTrim.contains("&") || rTrim.contains(",") {
            return true
        }

        let lWords = lTrim.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let rWords = rTrim.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !lWords.isEmpty, !rWords.isEmpty else { return false }

        // Strict lyric/sentence clause starters (excluding common band-name starters like "All", "We", "You", "They").
        let clauseStarters: Set<String> = [
            "if", "when", "where", "why", "how",
            "i", "i'm", "im", "i'll", "i've", "you're", "youre",
            "don't", "dont", "can't", "cant", "won't", "wont", "didn't", "didnt",
            "wish", "tell", "feel", "hold"
        ]
        let lFirst = lWords[0].lowercased().trimmingCharacters(in: .punctuationCharacters)
        let rFirst = rWords[0].lowercased().trimmingCharacters(in: .punctuationCharacters)

        // Never treat right as artist if right itself begins with a lyric clause word.
        if clauseStarters.contains(rFirst) { return false }

        let lIsAllLower = lTrim == lTrim.lowercased() && lTrim.contains(where: \.isLetter)
        let rStartsUpper = rTrim.first?.isUppercase == true
        let minorTitleWords: Set<String> = ["a", "an", "the", "and", "of", "in", "on", "at", "to", "for", "by", "with", "from"]
        let lIsTitleCased = lWords.allSatisfy { word in
            guard let firstLetter = word.first(where: \.isLetter) else { return true }
            return firstLetter.isUppercase || minorTitleWords.contains(word.lowercased())
        }
        let lIsSentenceCased = !lIsTitleCased && lWords.dropFirst().contains { $0.first?.isLowercase == true }

        // Pattern 1: Left is an all-lowercase multi-word phrase while Right is a capitalized single-word artist handle
        // (e.g. "if only you knew - Datfootdive").
        if lIsAllLower && lWords.count >= 2 && rWords.count == 1 && rStartsUpper {
            return true
        }

        // Pattern 2: Left is a non-Title-Case 3+ word sentence phrase (e.g. "If only you knew - Datfootdive")
        // while Right is a capitalized single-word artist handle. Protects 3+ word Title-Cased band names.
        if lIsSentenceCased && lWords.count >= 3 && rWords.count == 1 && rStartsUpper {
            if lFirst != "the" && !lTrim.lowercased().hasPrefix("the ") {
                return true
            }
        }

        // Pattern 3: Left begins with a strong verbal/contraction clause starter (e.g. "if only you knew", "don't let me go")
        // and is longer than a compact 1-2 word capitalized Right artist name.
        if clauseStarters.contains(lFirst) && lWords.count >= 3 && rWords.count <= 2 && lWords.count > rWords.count && rStartsUpper {
            return true
        }

        return false
    }

    /// Separates trailing bracketed project/album tags like `(Bully)`, `(Single)`, or `(Soulja Boy)` while preserving version markers.
    private static func extractBracketedProjectTag(from raw: String) -> (cleaned: String, albumHint: String?, isExplicitSingle: Bool, bracketedArtistCandidate: String?) {
        var working = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var detectedAlbum: String?
        var isSingle = false
        var artistCandidate: String?

        let versionKeywords: [String] = [
            "remix", "live", "acoustic", "instrumental", "karaoke", "cover",
            "slowed", "reverb", "sped", "nightcore", "demo", "unplugged", "8d",
            "version", "edit", "mix", "part", "pt.", "intro", "outro", "interlude",
            "skit", "explicit", "clean", "master", "leak", "v1", "v2", "v3", "v4", "v5",
            "produced by"
        ]
        let noiseOrQualityKeywords: [String] = [
            "official", "music video", "official video", "official audio", "visualizer",
            "lyric video", "lyrics", "cdq", "hq", "hd", "4k", "1080p", "720p", "snippet", "leaked"
        ]
        if let regex = CompiledRegex.trailingProjectBracket {
            while let match = regex.firstMatch(in: working, range: NSRange(location: 0, length: (working as NSString).length)),
                  match.numberOfRanges > 1 {
                let ns = working as NSString
                let inner = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                let lower = inner.lowercased()
                let before = ns.substring(with: NSRange(location: 0, length: match.range.location))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !before.isEmpty else { break }

                if lower == "single" || lower == "unreleased single" {
                    isSingle = true
                    working = before
                    continue
                }
                if noiseOrQualityKeywords.contains(where: { lower == $0 || lower.contains($0) }) ||
                    lower.hasPrefix("prod.") || lower.hasPrefix("prod ") {
                    working = before
                    continue
                }
                let looksLikeVersion = versionKeywords.contains { kw in
                    lower == kw || lower.contains(" \(kw)") || lower.hasPrefix("\(kw) ") || lower.hasSuffix(" \(kw)")
                } || inner.allSatisfy({ $0.isNumber || $0 == "." })
                if looksLikeVersion {
                    break
                }
                if lookup(inner) != nil || artistCandidate == nil && !inner.contains(" ") && !lower.contains("album") && !lower.contains("ep") && !lower.contains("playlist") {
                    artistCandidate = inner
                    working = before
                    continue
                }
                if detectedAlbum == nil {
                    detectedAlbum = inner
                }
                working = before
            }
        }
        return (working, detectedAlbum, isSingle, artistCandidate)
    }

    static func cleanSongTitleForSearch(
        rawTitle: String,
        rawArtistTag: String? = nil,
        ignoredChannels: Set<String> = []
    ) -> (songOnly: String, artistHint: String?) {
        let parsed = parseTrackHints(
            rawTitle: rawTitle,
            rawArtistTag: rawArtistTag,
            fileName: nil,
            ignoredChannels: ignoredChannels
        )
        return (parsed.songTitle, parsed.artistHint)
    }

    // MARK: - Smart Artist Recognition

    static func extractArtists(
        rawArtistTag: String?,
        rawTitle: String?,
        fileName: String? = nil,
        customAliases: [String: String] = [:],
        ignoredChannels: Set<String> = [],
        isArtistVerified: Bool = false
    ) -> ArtistExtractionResult {
        let cleanedTag = rawArtistTag.flatMap { cleanChannelOrTagNoise($0) }
        let tagBlocked = cleanedTag.map {
            isJunkArtistString($0) || looksLikeUploaderChannel($0, customIgnoredChannels: ignoredChannels)
        } ?? true

        if let cleanedTag, !isJunkArtistString(cleanedTag), isArtistVerified {
            let split = splitAndCanonicalize(cleanedTag, customAliases: customAliases)
            if let first = split.first, !isJunkArtistString(first) {
                let resolvedGenre = split.compactMap { lookup($0)?.genre }.first
                return ArtistExtractionResult(
                    primaryArtist: first,
                    allArtists: split,
                    genre: resolvedGenre,
                    matchedFromCatalog: true
                )
            }
        }

        let tagArtists: [String] = {
            guard let cleanedTag, !tagBlocked else { return [] }
            return splitAndCanonicalize(cleanedTag, customAliases: customAliases)
                .filter { !isJunkArtistString($0) }
        }()
        let tagMatchedCatalog = tagArtists.contains { lookup($0) != nil }

        if tagMatchedCatalog, let first = tagArtists.first {
            let resolvedGenre = tagArtists.compactMap { lookup($0)?.genre }.first
            return ArtistExtractionResult(
                primaryArtist: first,
                allArtists: tagArtists,
                genre: resolvedGenre,
                matchedFromCatalog: true
            )
        }

        // Parse title & filename: can override uncatalogued / channel artist tags when title names a real artist!
        let candidateSources = [rawTitle, fileName.map { stripFileExtension($0) }]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for source in candidateSources {
            let (withoutNoise, featuredFromBrackets) = extractFeaturesAndStripNoise(from: source)

            for separator in [" - ", " — ", " – ", " | "] {
                if let range = withoutNoise.range(of: separator) {
                    let leftClean = stripLeadingTrackNumber(String(withoutNoise[..<range.lowerBound]))
                    let rightClean = String(withoutNoise[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)

                    let leftIsBlocked = looksLikeUploaderChannel(leftClean, customIgnoredChannels: ignoredChannels)
                    let rightIsBlocked = looksLikeUploaderChannel(rightClean, customIgnoredChannels: ignoredChannels)

                    let leftArtists = leftIsBlocked ? [] : splitAndCanonicalize(leftClean, customAliases: customAliases)
                    let rightArtists = rightIsBlocked ? [] : splitAndCanonicalize(rightClean, customAliases: customAliases)

                    let leftKnown = !leftArtists.isEmpty && leftArtists.contains { lookup($0) != nil }
                    let rightKnown = !rightArtists.isEmpty && rightArtists.contains { lookup($0) != nil }

                    if rightKnown && !leftKnown {
                        let combined = mergeUniqueArtists(rightArtists, featuredFromBrackets, customAliases: customAliases)
                        if let primary = combined.first {
                            return ArtistExtractionResult(
                                primaryArtist: primary,
                                allArtists: combined,
                                genre: combined.compactMap { lookup($0)?.genre }.first,
                                matchedFromCatalog: true
                            )
                        }
                    }

                    if leftKnown {
                        let combined = mergeUniqueArtists(leftArtists, featuredFromBrackets, customAliases: customAliases)
                        if let primary = combined.first, !isJunkArtistString(primary) {
                            return ArtistExtractionResult(
                                primaryArtist: primary,
                                allArtists: combined,
                                genre: combined.compactMap { lookup($0)?.genre }.first,
                                matchedFromCatalog: true
                            )
                        }
                    }

                    // If tag itself was missing or looks like a channel, allow clean "Artist - Title" left side
                    // (rejecting demo/leak/version/unreleased tokens on the right side so "Song - Demo" never credits "Song").
                    if tagBlocked && !leftIsBlocked && !rightIsBlocked &&
                        !isVersionOrLeakRightSide(rightClean) &&
                        !leftClean.isEmpty && leftClean.count <= 48 && !isGenericTrackPrefix(leftClean) {
                        let baseArtists = leftArtists.isEmpty ? [leftClean] : leftArtists
                        let validBase = mergeUniqueArtists(baseArtists, [], customAliases: customAliases)
                        if let primary = validBase.first,
                           !isJunkArtistString(primary),
                           !looksLikeUploaderChannel(primary, customIgnoredChannels: ignoredChannels) {
                            let combined = mergeUniqueArtists(validBase, featuredFromBrackets, customAliases: customAliases)
                            return ArtistExtractionResult(
                                primaryArtist: primary,
                                allArtists: combined,
                                genre: combined.compactMap { lookup($0)?.genre }.first,
                                matchedFromCatalog: combined.contains { lookup($0) != nil }
                            )
                        }
                    }
                }
            }

            // Fallback: unspaced "-" splitting (e.g. "kanye_west-can_u_be"), protecting hyphenated catalog names
            // (like "Jay-Z", "Ne-Yo") and rejecting demo/leak/version/unreleased suffixes on the right side.
            if withoutNoise.contains("-"), lookup(withoutNoise) == nil {
                var searchIndex = withoutNoise.startIndex
                while let dashRange = withoutNoise[searchIndex...].range(of: "-") {
                    searchIndex = dashRange.upperBound
                    guard !isIndexInsideParensOrBrackets(withoutNoise, index: dashRange.lowerBound) else { continue }
                    let leftClean = stripLeadingTrackNumber(String(withoutNoise[..<dashRange.lowerBound]))
                    let rightClean = String(withoutNoise[dashRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !leftClean.isEmpty, !rightClean.isEmpty else { continue }

                    let leftIsBlocked = looksLikeUploaderChannel(leftClean, customIgnoredChannels: ignoredChannels)
                    let rightIsBlocked = looksLikeUploaderChannel(rightClean, customIgnoredChannels: ignoredChannels)
                    let leftArtists = leftIsBlocked ? [] : splitAndCanonicalize(leftClean, customAliases: customAliases)
                    let rightArtists = rightIsBlocked ? [] : splitAndCanonicalize(rightClean, customAliases: customAliases)
                    let leftKnown = !leftArtists.isEmpty && leftArtists.contains { lookup($0) != nil }
                    let rightKnown = !rightArtists.isEmpty && rightArtists.contains { lookup($0) != nil }

                    if rightKnown && !leftKnown && !isVersionOrLeakRightSide(rightClean) {
                        let validRight = mergeUniqueArtists(rightArtists, [], customAliases: customAliases)
                        if let primary = validRight.first, !isJunkArtistString(primary) {
                            let combined = mergeUniqueArtists(validRight, featuredFromBrackets, customAliases: customAliases)
                            return ArtistExtractionResult(
                                primaryArtist: primary,
                                allArtists: combined,
                                genre: combined.compactMap { lookup($0)?.genre }.first,
                                matchedFromCatalog: true
                            )
                        }
                    }

                    if leftKnown {
                        let validLeft = mergeUniqueArtists(leftArtists, [], customAliases: customAliases)
                        if let primary = validLeft.first, !isJunkArtistString(primary) {
                            let combined = mergeUniqueArtists(validLeft, featuredFromBrackets, customAliases: customAliases)
                            return ArtistExtractionResult(
                                primaryArtist: primary,
                                allArtists: combined,
                                genre: combined.compactMap { lookup($0)?.genre }.first,
                                matchedFromCatalog: true
                            )
                        }
                    }

                    // For uncatalogued snake_case filenames (e.g. "indie_artist-song_title"), allow unspaced "-"
                    // while avoiding false splits on ordinary English hyphenated titles like "Anti-Hero".
                    if tagBlocked && source.contains("_") && !leftIsBlocked && !rightIsBlocked &&
                        !isVersionOrLeakRightSide(rightClean) &&
                        leftClean.count <= 48 && !isGenericTrackPrefix(leftClean) {
                        let baseArtists = leftArtists.isEmpty ? [leftClean] : leftArtists
                        let validBase = mergeUniqueArtists(baseArtists, [], customAliases: customAliases)
                        if let primary = validBase.first,
                           !isJunkArtistString(primary),
                           !looksLikeUploaderChannel(primary, customIgnoredChannels: ignoredChannels) {
                            let combined = mergeUniqueArtists(validBase, featuredFromBrackets, customAliases: customAliases)
                            return ArtistExtractionResult(
                                primaryArtist: primary,
                                allArtists: combined,
                                genre: combined.compactMap { lookup($0)?.genre }.first,
                                matchedFromCatalog: combined.contains { lookup($0) != nil }
                            )
                        }
                    }
                }
            }

            // Never promote featuredFromBrackets.first to primaryArtist when no primary artist was found
            // (so "Sicko Mode (feat. Drake)" falls back to tag / "Unknown Artist" for Audit instead of crediting Drake 100%).
            let directScanMatches = scanUnseparatedTitleForKnownArtists(withoutNoise)
            if !directScanMatches.isEmpty {
                let combined = mergeUniqueArtists(directScanMatches, featuredFromBrackets, customAliases: customAliases)
                if let primary = combined.first, !isJunkArtistString(primary) {
                    return ArtistExtractionResult(
                        primaryArtist: primary,
                        allArtists: combined,
                        genre: combined.compactMap { lookup($0)?.genre }.first,
                        matchedFromCatalog: true
                    )
                }
            }
        }

        // Fall back to user-provided tag only if it didn't match channel heuristics/blocklist
        if let firstTag = tagArtists.first {
            return ArtistExtractionResult(
                primaryArtist: firstTag,
                allArtists: tagArtists,
                genre: nil,
                matchedFromCatalog: false
            )
        }

        return ArtistExtractionResult(
            primaryArtist: "Unknown Artist",
            allArtists: ["Unknown Artist"],
            genre: nil,
            matchedFromCatalog: false
        )
    }

    static func canonicalizeSingle(_ raw: String, customAliases: [String: String] = [:]) -> String {
        let trimmed = cleanChannelOrTagNoise(raw) ?? raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let norm = normalizeLookupKey(trimmed)
        if let custom = customAliases[norm], !custom.isEmpty {
            return lookup(custom)?.canonicalName ?? custom
        }
        if let catalogHit = lookup(trimmed) {
            return catalogHit.canonicalName
        }
        return trimmed
    }

    // MARK: - Compilation Detection & Genre Inference

    struct CompilationDetection: Sendable {
        let genre: String        // e.g. "Hip-Hop", "R&B", "Pop", or "Music"
        let albumLabel: String   // e.g. "Hip-Hop Compilation" or "Music Compilation"
        let cleanTitle: String
        let artistLabel: String  // e.g. "Kanye West" for single-artist comp, else "Various Artists"
    }

    static func normalizeGenreLabel(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let lower = trimmed.lowercased()
        if lower.contains("hip-hop") || lower.contains("hip hop") || lower == "rap" || lower.contains("trap") || lower.contains("drill") {
            return "Hip-Hop"
        }
        if lower.contains("r&b") || lower.contains("rnb") || lower.contains("neo-soul") || lower == "soul" {
            return "R&B"
        }
        if lower.contains("lo-fi") || lower.contains("lofi") || lower.contains("chillhop") {
            return "Lo-Fi"
        }
        if lower.contains("k-pop") || lower.contains("kpop") {
            return "K-Pop"
        }
        if lower.contains("afrobeat") || lower.contains("amapiano") || lower.contains("afropop") {
            return "Afrobeats"
        }
        if lower.contains("country") || lower.contains("americana") {
            return "Country"
        }
        if lower.contains("electronic") || lower.contains("edm") || lower.contains("dance") || lower.contains("house") || lower.contains("techno") || lower.contains("dubstep") || lower.contains("trance") {
            return "Electronic"
        }
        if lower.contains("rock") || lower.contains("alternative") || lower.contains("metal") || lower.contains("punk") || lower.contains("grunge") {
            return "Rock"
        }
        if lower.contains("latin") || lower.contains("reggaeton") || lower.contains("urbano") || lower.contains("corrido") || lower.contains("bachata") {
            return "Latin"
        }
        if lower.contains("jazz") {
            return "Jazz"
        }
        if lower.contains("reggae") || lower.contains("dancehall") {
            return "Reggae"
        }
        if lower.contains("gospel") || lower.contains("christian") || lower.contains("worship") {
            return "Gospel"
        }
        if lower.contains("classical") || lower.contains("soundtrack") {
            return "Classical"
        }
        if lower.contains("pop") {
            return "Pop"
        }
        if let first = trimmed.split(separator: "/").first {
            let cleaned = String(first).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }
        return trimmed
    }

    static func inferGenreFromText(_ text: String) -> String? {
        let lower = " " + text.lowercased() + " "
        for (regex, label) in CompiledRegex.genreInferenceRules {
            if hasMatch(lower, regex: regex) {
                return label
            }
        }
        return nil
    }

    static func detectCompilation(
        rawTitle: String,
        rawArtistTag: String? = nil,
        fileName: String? = nil,
        embeddedAlbum: String? = nil,
        durationSeconds: Double? = nil,
        youtubeSongs: [(title: String, artist: String, genre: String?)] = [],
        allowLongDurationFallback: Bool = false
    ) -> CompilationDetection? {
        let titleAndFile = [rawTitle, fileName ?? ""].joined(separator: " ")
        let titleAndFileLower = titleAndFile.lowercased()
        let combined = [rawTitle, fileName ?? "", embeddedAlbum ?? ""].joined(separator: " ")

        let singleSongMixGuard = hasMatch(titleAndFileLower, regex: CompiledRegex.singleSongMixGuard)
        let strongExplicitComp = hasMatch(titleAndFileLower, regex: CompiledRegex.strongExplicitComp)
        let broadExplicitComp = hasMatch(titleAndFileLower, regex: CompiledRegex.broadExplicitComp)
        let explicitComp = strongExplicitComp || (broadExplicitComp && (durationSeconds ?? 0) >= 480)
        let genreOrEraMix = !singleSongMixGuard && hasMatch(titleAndFileLower, regex: CompiledRegex.genreOrEraMix)

        let distinctYTSongs = Set(youtubeSongs.map { normalizeLookupKey($0.title) }.filter { !$0.isEmpty })
        let multiSongYT = !singleSongMixGuard && (
            distinctYTSongs.count >= 4 || (distinctYTSongs.count >= 3 && (durationSeconds ?? 0) >= 480)
        )
        let genericMixWithLongDuration = !singleSongMixGuard && (durationSeconds ?? 0) >= 540
            && hasMatch(titleAndFileLower, regex: CompiledRegex.wordMix)
        let longUnknownFallback = allowLongDurationFallback && (durationSeconds ?? 0) >= 1500 && !singleSongMixGuard

        guard explicitComp || genreOrEraMix || multiSongYT || genericMixWithLongDuration || longUnknownFallback else {
            return nil
        }

        // Infer dominant genre cleanly across text tags, catalog artists, and YouTube track cards.
        var genreCounts: [String: Int] = [:]
        func addGenreVote(_ raw: String?, weight: Int) {
            guard let norm = normalizeGenreLabel(raw), !norm.isEmpty else { return }
            genreCounts[norm, default: 0] += weight
        }

        addGenreVote(inferGenreFromText(combined), weight: 4)
        for item in youtubeSongs {
            addGenreVote(item.genre ?? genre(forArtist: item.artist), weight: 2)
        }

        // Split tight dashes too (`Minecraft Soundtrack Playlist- C418`, `Vultures 2 (Full Album)- Ye & Ty Dolla $ign`).
        let parsedHints = parseTrackHints(rawTitle: rawTitle, rawArtistTag: rawArtistTag, fileName: fileName)
        let extractedArtists = extractArtists(
            rawArtistTag: rawArtistTag ?? parsedHints.artistHint,
            rawTitle: rawTitle,
            fileName: fileName
        )
        for artistName in extractedArtists.allArtists where artistName != "Unknown Artist" {
            addGenreVote(genre(forArtist: artistName), weight: 3)
        }
        addGenreVote(extractedArtists.genre, weight: 3)

        let chosenGenre = genreCounts.max(by: { $0.value < $1.value })?.key ?? "Music"
        let albumLabel = "\(chosenGenre) Compilation"

        let ytDistinctArtists = Set(youtubeSongs.map { canonicalizeSingle($0.artist) }.filter { !$0.isEmpty })
        let resolvedArtistLabel: String = {
            if ytDistinctArtists.count == 1, let sole = ytDistinctArtists.first {
                return sole
            }
            if ytDistinctArtists.count >= 2 {
                return ytDistinctArtists.count == 2
                    ? ytDistinctArtists.sorted().joined(separator: " & ")
                    : "Various Artists"
            }
            if let hintArtist = parsedHints.artistHint, !hintArtist.isEmpty,
               !looksLikeUploaderChannel(hintArtist), !isJunkArtistString(hintArtist) {
                return canonicalizeSingle(hintArtist)
            }
            if extractedArtists.matchedFromCatalog && extractedArtists.allArtists.count == 1 {
                return extractedArtists.primaryArtist
            }
            if extractedArtists.allArtists.count == 2 {
                return extractedArtists.allArtists.joined(separator: " & ")
            }
            if extractedArtists.allArtists.count >= 3 {
                return "Various Artists"
            }
            if let tag = rawArtistTag?.trimmingCharacters(in: .whitespacesAndNewlines),
               !tag.isEmpty,
               !looksLikeUploaderChannel(tag) {
                return canonicalizeSingle(tag)
            }
            return "Various Artists"
        }()

        let cleanTitle = replaceMatches(rawTitle, regex: CompiledRegex.mediaExtensionSuffix, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return CompilationDetection(
            genre: chosenGenre,
            albumLabel: albumLabel,
            cleanTitle: cleanTitle.isEmpty ? rawTitle : cleanTitle,
            artistLabel: resolvedArtistLabel
        )
    }

    // MARK: - Parsing Internals

    private static func cleanChannelOrTagNoise(_ raw: String) -> String? {
        var text = raw
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        let exactSuffixes = [
            " - Topic", "- Topic", "-Topic",
            " Official Music", " Official Channel", " Official Audio",
            " Music Official", " Official", " Records"
        ]
        for suffix in exactSuffixes {
            if text.lowercased().hasSuffix(suffix.lowercased()) && text.count > suffix.count {
                text = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        if text.lowercased().hasSuffix("vevo") && text.count > 4 {
            let candidate = String(text.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty {
                text = candidate
            }
        }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isJunkArtistString(_ raw: String) -> Bool {
        let low = normalizeLookupKey(raw)
        if low.isEmpty { return true }
        if low.allSatisfy(\.isNumber) && lookup(low) == nil {
            return true
        }
        let junkSet: Set<String> = [
            "unknown", "unknown artist", "various", "various artists",
            "music player video", "musejrm video", "artist", "none", "n a", "na",
            "youtube", "youtube com", "m youtube com", "youtu be",
            "music youtube com", "spotify", "spotify com", "open spotify com",
            "soundcloud", "soundcloud com", "apple com", "music apple com",
            "googlevideo com", "track", "audio", "video", "download"
        ]
        if junkSet.contains(low) { return true }
        if low.hasSuffix(" com") || low.hasSuffix(" net") || low.hasSuffix(" org") {
            return true
        }
        return false
    }

    /// Removes browser / search-engine page-title suffixes that end up in saved or screen-recorded file names,
    /// e.g. `"crazy my beat - Google Search"` -> `"crazy my beat"` (otherwise "Google Search" is parsed as the artist).
    static func stripBrowserPageTitleSuffix(_ raw: String) -> String {
        var current = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<3 {
            let next = replaceMatches(current, regex: CompiledRegex.browserPageTitleSuffix, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if next == current || next.isEmpty { break }
            current = next
        }
        return current
    }

    private static func stripFileExtension(_ fileName: String) -> String {
        (fileName as NSString).deletingPathExtension
    }

    static func stripLeadingTrackNumber(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        // Never mangle numbered artist names ("50 Cent", "21 Savage", "2 Chainz", "3 Doors Down", "100 gecs").
        if lookup(trimmed) != nil {
            return trimmed
        }
        // Require explicit track-number punctuation (`01. `, `02) `, `03 - `) so numbered song titles
        // like "7 Rings", "99 Problems", "21 Guns", and "24K Magic" are never stripped.
        guard let regex = CompiledRegex.leadingTrackNumber else {
            return trimmed
        }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        let replaced = regex.stringByReplacingMatches(in: trimmed, range: range, withTemplate: "")
        let clean = replaced.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? trimmed : clean
    }

    private static func isGenericTrackPrefix(_ s: String) -> Bool {
        let low = normalizeLookupKey(s)
        return low.hasPrefix("track ") || low.hasPrefix("audio ") || low.hasPrefix("video ")
    }

    private static func isVersionOrLeakRightSide(_ right: String) -> Bool {
        let norm = normalizeLookupKey(right)
        guard !norm.isEmpty else { return true }
        let exactMarkers: Set<String> = [
            "demo", "leak", "leaked", "leaks", "unreleased", "version", "ver",
            "og", "snippet", "rough", "rough mix", "draft", "ref", "reference",
            "remix", "edit", "mix", "master", "remaster", "remastered",
            "instrumental", "acapella", "live", "acoustic", "slowed", "reverb",
            "sped up", "nightcore", "clean", "explicit", "radio edit",
            "extended", "extended mix", "bonus", "bonus track", "deluxe",
            "intro", "outro", "interlude", "skit", "hq", "hd", "cdq", "lq", "final"
        ]
        if exactMarkers.contains(norm) { return true }
        return hasMatch(norm, regex: CompiledRegex.versionOrLeakRightSide)
    }

    private static func extractFeaturesAndStripNoise(from raw: String) -> (cleaned: String, featured: [String]) {
        var text = replaceMatches(raw, regex: CompiledRegex.innerUnderscore, with: " ")
        var featured: [String] = []

        // Strip producer credits ("(prod. by ...)", "[prod. ...]", "(produced by ...)") as noise, NOT featured artists!
        text = replaceMatches(text, regex: CompiledRegex.bracketedProdCredit, with: " ")

        // Extract "(feat. Artist)" / "[ft. Artist]" / "(with Artist)"
        if let featRegex = CompiledRegex.bracketedFeat {
            let nsText = text as NSString
            let matches = featRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
            for match in matches where match.numberOfRanges > 1 {
                let rawGuests = nsText.substring(with: match.range(at: 1))
                featured.append(contentsOf: splitAndCanonicalize(rawGuests))
            }
            text = featRegex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: nsText.length), withTemplate: " ")
        }

        // Strip bracketed/CJK/multilingual release noise FIRST so trailing `feat. Artist` isn't blocked by `[Official Audio]`.
        if let noiseRegex = CompiledRegex.featureBracketNoise {
            text = noiseRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(location: 0, length: (text as NSString).length),
                withTemplate: " "
            ).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Strip trailing unbracketed "prod. by ..." / "produced by ..." as noise, NOT featured artists.
        text = replaceMatches(text, regex: CompiledRegex.inlineProdCredit, with: "")

        // Strip trailing "feat. Artist" or tight "feat.Artist" when unbracketed
        if let inlineFeatRegex = CompiledRegex.inlineFeat {
            let nsText = text as NSString
            let matches = inlineFeatRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
            for match in matches where match.numberOfRanges > 1 {
                let rawGuests = nsText.substring(with: match.range(at: 1))
                featured.append(contentsOf: splitAndCanonicalize(rawGuests))
            }
            text = inlineFeatRegex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: nsText.length), withTemplate: "")
        }

        while text.contains("  ") {
            text = text.replacingOccurrences(of: "  ", with: " ")
        }

        return (text.trimmingCharacters(in: .whitespacesAndNewlines), featured)
    }

    static func splitAndCanonicalize(_ raw: String, customAliases: [String: String] = [:]) -> [String] {
        var working = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return [] }

        // If the whole string itself matches a known artist or custom alias, return directly!
        let wholeNorm = normalizeLookupKey(working)
        if let custom = customAliases[wholeNorm], !custom.isEmpty {
            return [canonicalizeSingle(custom, customAliases: customAliases)]
        }
        if let exact = lookup(working) {
            return [exact.canonicalName]
        }

        // Temporarily shield protected punctuated names (e.g. "Tyler, The Creator", "Earth, Wind & Fire", "AC/DC")
        var restoredTokens: [String: String] = [:]
        for (idx, protected) in store.punctuatedProtectedNames.enumerated() {
            let token = "__PROTECTED_ARTIST_\(idx)__"
            if working.range(of: protected, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                restoredTokens[token] = lookup(protected)?.canonicalName ?? protected
                working = working.replacingOccurrences(
                    of: protected,
                    with: token,
                    options: [.caseInsensitive, .diacriticInsensitive]
                )
            }
        }

        // Normalize feature keywords & collaborator delimiters before splitting
        var delimiterNormalized = replaceMatches(working, regex: CompiledRegex.collabDelimiter, with: " ||| ")
        for sep in [", ", ",", " & ", " / ", "; "] {
            delimiterNormalized = delimiterNormalized.replacingOccurrences(of: sep, with: " ||| ")
        }

        var output: [String] = []
        var seen = Set<String>()
        for part in delimiterNormalized.components(separatedBy: " ||| ") {
            var restored = part.trimmingCharacters(in: .whitespacesAndNewlines)
            for (token, original) in restoredTokens {
                restored = restored.replacingOccurrences(of: token, with: original)
            }
            guard !restored.isEmpty else { continue }
            let canonical = canonicalizeSingle(restored, customAliases: customAliases)
            guard !isJunkArtistString(canonical) else { continue }
            let dedupKey = normalizeLookupKey(canonical)
            if seen.insert(dedupKey).inserted {
                output.append(canonical)
            }
        }
        return output
    }

    private static func mergeUniqueArtists(
        _ primaryList: [String],
        _ secondaryList: [String],
        customAliases: [String: String] = [:]
    ) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for item in primaryList + secondaryList {
            let canon = canonicalizeSingle(item, customAliases: customAliases)
            guard !isJunkArtistString(canon) else { continue }
            let k = normalizeLookupKey(canon)
            if seen.insert(k).inserted {
                result.append(canon)
            }
        }
        return result
    }

    private static func scanUnseparatedTitleForKnownArtists(_ text: String) -> [String] {
        let padded = " \(normalizeLookupKey(text)) "
        guard padded.count > 2 else { return [] }
        var found: [String] = []
        var seen = Set<String>()
        // Store.unseparatedSearchTerms is sorted longest-first so "Kendrick Lamar" beats shorter partial terms
        for term in store.unseparatedSearchTerms {
            if padded.contains(" \(term.normalizedKey) ") {
                let key = normalizeLookupKey(term.canonicalName)
                if seen.insert(key).inserted {
                    found.append(term.canonicalName)
                }
                if found.count >= 3 { break }
            }
        }
        return found
    }

    static func normalizeLookupKey(_ raw: String) -> String {
        let folded = raw
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "“", with: "\"")
            .replacingOccurrences(of: "”", with: "\"")
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))

        var scalars = String.UnicodeScalarView()
        var lastWasSpace = true
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "$" {
                scalars.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace {
                scalars.append(" ")
                lastWasSpace = true
            }
        }
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strict collaborator-aware artist compatibility check with ZERO substring collisions
    /// (e.g., `"Ye"` never matches `"Yes"`, `"Li"` never matches `"Linkin Park"`, `"Adele"` never matches `"Lionel Richie"`).
    static func areArtistsCompatible(_ lhs: String, _ rhs: String) -> Bool {
        let normA = normalizeLookupKey(lhs)
        let normB = normalizeLookupKey(rhs)
        guard !normA.isEmpty, !normB.isEmpty else { return false }
        if normA == normB { return true }

        func strippedThe(_ s: String) -> String {
            s.hasPrefix("the ") ? String(s.dropFirst(4)) : s
        }
        if strippedThe(normA) == strippedThe(normB) && !strippedThe(normA).isEmpty {
            return true
        }

        let setA = Set(splitAndCanonicalize(lhs).map { strippedThe(normalizeLookupKey($0)) }.filter { !$0.isEmpty })
        let setB = Set(splitAndCanonicalize(rhs).map { strippedThe(normalizeLookupKey($0)) }.filter { !$0.isEmpty })
        if !setA.isDisjoint(with: setB) {
            return true
        }
        if let canonA = lookup(lhs)?.canonicalName, let canonB = lookup(rhs)?.canonicalName,
           normalizeLookupKey(canonA) == normalizeLookupKey(canonB) {
            return true
        }
        return false
    }

    /// Normalizes a song title for strict offline matching while preserving sequel numbers (`2`, `II`, `Pt. 2`)
    /// and distinguishing version tags (`remix`, `live`, `acoustic`, `sped up`, `slowed`, `instrumental`, `karaoke`).
    static func normalizedMatchCoreTitle(_ raw: String) -> String {
        var s = replaceMatches(raw, regex: CompiledRegex.matchCoreBracketedFeat, with: " ")
        s = replaceMatches(s, regex: CompiledRegex.matchCoreTrailingFeat, with: "")
        s = replaceMatches(s, regex: CompiledRegex.matchCoreBracketedNoise, with: " ")
        s = replaceMatches(s, regex: CompiledRegex.matchCoreRemasterSuffix, with: "")
        return normalizeLookupKey(s)
    }

    // MARK: - Precompiled Regular Expressions

    private static func replaceMatches(_ text: String, regex: NSRegularExpression?, with template: String) -> String {
        guard let regex else { return text }
        return regex.stringByReplacingMatches(
            in: text,
            range: NSRange(location: 0, length: (text as NSString).length),
            withTemplate: template
        )
    }

    private static func hasMatch(_ text: String, regex: NSRegularExpression?) -> Bool {
        guard let regex else { return false }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    private static func firstMatchRange(_ text: String, regex: NSRegularExpression?) -> Range<String.Index>? {
        guard let regex,
              let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) else {
            return nil
        }
        return Range(match.range, in: text)
    }

    private enum CompiledRegex {
        static let leadingProdPrefix = try? NSRegularExpression(pattern: #"(?i)^prod\.?\s+"#)
        static let hashtagToken = try? NSRegularExpression(pattern: #"(?i)(?:^|\s)#[^\s]+"#)
        static let whitespaceRun = try? NSRegularExpression(pattern: #"\s+"#)
        static let smallLabel = try? NSRegularExpression(
            pattern: #"[\(\[]\s*(?:unreleased|leak(?:ed)?|og|snippet|rough(?:\s+(?:mix|draft))?|ref(?:erence)?(?:\s+track)?|v\d+(?:\.\d+)?|ver(?:sion)?\.?\s*\d+)(?:\s+(?:unreleased|leak(?:ed)?|v\d+(?:\.\d+)?|demo|mix|edit|master))?\s*[\)\]]"#,
            options: [.caseInsensitive]
        )
        static let leadingPrefixPatterns: [NSRegularExpression?] = [
            try? NSRegularExpression(pattern: #"(?i)^(?:full\s+(?:audio|video|song|mv)|official\s+(?:music\s+)?(?:video|audio|mv)|lyrical(?:\s+video)?|lyric\s+video)\s*:\s*"#),
            try? NSRegularExpression(pattern: #"(?i)^(?:[\[\(【『]\s*(?:mv|m/v|official(?:\s+(?:music\s+)?video|\s+audio|\s+mv)?|(?:english\s+|color\s+coded\s+)?lyric(?:s)?(?:\s+video)?|audio|visuali[sz]er|[^\]\)】』]*\bost(?:\s+part\.?\s*\d+)?[^\]\)】』]*|[^\]\)】』]*(?:紅白歌合戦|歌唱曲)[^\]\)】』]*)\s*[\]\)】』]\s*)+"#)
        ]
        static let uploaderBySuffix = try? NSRegularExpression(pattern: #"(?i)\s+[-–—|]\s+(?:uploaded\s+|reuploaded\s+|posted\s+)?by\s+.+$"#)
        static let tvAnimeSuffix = try? NSRegularExpression(pattern: #"(?i)\s*[×xX]\s*TV\s+Anime.+$"#)
        static let segmentNoise = try? NSRegularExpression(
            pattern: #"(?i)\s*[-–—|:]\s*(?:official\s+(?:music\s+|lyric\s+)?video|official\s+(?:audio|mv|visualizer)|music\s*clip|lyric\s+video|music\s+video|clipe\s+oficial|videoclipe\s+oficial|video\s+clipe|v[íi]deo\s+oficial|offizielles\s+(?:musik)?video|not\s+a\s+mv|lyrics?|audio(?:\s+only)?|visuali[sz]er|m/?v|hd|hq|4k|8k|1080p|720p|ディレクターズカットver\.?|prod\.?\s+.+)[-–—\s]*$"#
        )
        static let bracketedNoise = try? NSRegularExpression(
            pattern: #"(?i)[\(\[]\s*(?:(?:[^()\[\]]|\([^()]*\))*(?:official|clipe?\s+oficial|videoclipe|v[íi]deo\s+oficial|audio\s+oficial|offizielles\s+(?:musik)?video|not\s+a\s+mv|color\s+coded|eng\s+sub|가사|官方|music\s*video|ao\s+vivo|電影《[^》]+》)(?:[^()\[\]]|\([^()]*\))*|dvd\s+[^)\]]+|audio\s+preview|microfonado|re-recorded|explicit|clean|topic|full\s*ver\.?|original\s*ver\.?|video\s+clipe|from\s+"[^"]+"|aespa\s+Company\s+ver\.|G\.E\.M\.\s+Version|Willkommen[^)\]]*Version)\s*[\)\]]"#
        )
        static let cgmvTag = try? NSRegularExpression(pattern: #"(?i)\s*\bCGMV\b(?:\s*\([^\)]*\))?"#)
        static let edgeNoisePatterns: [NSRegularExpression?] = [
            try? NSRegularExpression(pattern: #"(?i)(?<=\S)\s+(?:official(?:\s+(?:music\s+|lyric\s+|hd\s+)?(?:video|audio|mv|m/?v|visualizer))?|official\s+hd\s+mv|(?:eng\s+)?lyric\s+video|lyrical|lyrcial|music\s+video|performance\s+video|dance\s+practice(?:\s+video)?|cute\s+video|color\s+coded\s+lyrics|not\s+a\s+mv|clipe\s+oficial|videoclipe\s+oficial|video\s+clipe|clip\s+officiel|v[íi]deo\s+oficial|offizielles\s+(?:musik)?video|eng\s+sub|lyrics?|audio\s+only|audio|visuali[sz]er|m/?v|hd|hq|4k|8k|1080p|720p|안무연습영상|官方完整版(?:\s*mv)?|官方高畫質)(?=\s*$|\s+[-–—|]\s+)"#),
            try? NSRegularExpression(pattern: #"(?i)(?<=\S)\s+[-–—]\s+(?:official\s+(?:music\s+|lyric\s+|hd\s+)?(?:video|audio|mv)|lyric\s+video)(?=\s*$|\s+\|\s+)"#),
            try? NSRegularExpression(pattern: #"(?i)(?<=\S)(?:\s+|[\(\[])prod(?:\.|uced)?(?:\s+by)?\s+[^\)\]\–\—\-|]+[\)\]]?(?=\s*$|\s+[-–—|]\s+)"#)
        ]
        static let danglingTrailingSep = try? NSRegularExpression(pattern: #"(?:\s+[-–—|])+\s*$"#)
        static let contextShowPatterns: [NSRegularExpression?] = [
            try? NSRegularExpression(pattern: #"\b(?:op|ed)\s*\d*\b"#),
            try? NSRegularExpression(pattern: #"\b(?:opening|ending)\s*\d*\b"#),
            try? NSRegularExpression(pattern: #"(?:^\s*ost\b|\bost\s*\d*\s*$|\bsoundtrack\b|\btheme\s+song\b|\bseason\s+\d+\b|\bepisode\s+\d+\b)"#),
            try? NSRegularExpression(pattern: #"^[^\-\/]+\s*/\s*(?:op|ed|opening|ending)\b"#)
        ]
        static let albumReleasePatterns: [NSRegularExpression?] = [
            try? NSRegularExpression(pattern: #"\b(?:volume|vol\.?)\s+(?:alpha|beta|gamma|delta|one|two|three|four|five|\d+|[ivx]+)\b"#),
            try? NSRegularExpression(pattern: #"\b(?:original\s+(?:motion\s+picture\s+)?soundtrack|game\s+soundtrack|official\s+soundtrack|film\s+score|full\s+album|deluxe\s+edition|expanded\s+edition|anniversary\s+edition|disc\s*\d+|cd\s*\d+)\b"#),
            try? NSRegularExpression(pattern: #"(?:^|\s)(?:soundtrack|album|mixtape)\s*$"#),
            try? NSRegularExpression(pattern: #"^from\s+(?:[\"\'\u201C]|the\s+(?:album|soundtrack|motion\s+picture|original|game|movie|film|series)\b)"#)
        ]
        static let trackNumberSegment = try? NSRegularExpression(pattern: #"^#?\d{1,3}\.?$"#)
        static let primaryAliasParens = try? NSRegularExpression(pattern: #"^(.+?)\s*\(([^()]{1,40})\)\s*$"#)
        static let trailingLatinTail = try? NSRegularExpression(pattern: #"[A-Za-z][A-Za-z0-9\s.&'-]{1,}$"#)
        static let trailingParens75 = try? NSRegularExpression(pattern: #"^(.+?)\s*\(([^()]{1,75})\)\s*$"#)
        static let partNumberSuffix = try? NSRegularExpression(pattern: #"(?:^|\b)(?:part|pt\.?)\s*(?:[2-9]|ii|iii|iv|v)\b"#)
        static let cjkWithEnglishTail = try? NSRegularExpression(pattern: #"^([^\x00-\x7F].*?)\s+([A-Za-z][A-Za-z0-9\s'!?.&,-]{2,})$"#)
        static let blurbFeatArtist = try? NSRegularExpression(pattern: #"(?i)\b(?:feat\.?|ft\.?|featuring)\s+([^,|()\[\]]+)"#)
        static let topicSuffix = try? NSRegularExpression(pattern: #"(?i)\s*-\s*topic$"#)
        static let vevoSuffix = try? NSRegularExpression(pattern: #"(?i)\s*[-–—]?\s*vevo$"#)
        static let camelCaseSplit = try? NSRegularExpression(pattern: #"(?<=[a-z0-9])(?=[A-Z])"#)
        static let officialChannelSuffix = try? NSRegularExpression(
            pattern: #"^(.+?)(?:\s*[-–—|]\s*|\s+)(?:official(?:\s+(?:artist|music|channel|youtube))+|official|ofici[ae]l)$"#,
            options: [.caseInsensitive]
        )
        static let musicOrOfficialSuffix = try? NSRegularExpression(pattern: #"(?i)(?:\s+|(?<=[a-z0-9]))(?:music|official|ofici[ae]l)$"#)
        static let trailingFeatOrPart = try? NSRegularExpression(pattern: #"(?i)\s+(?:feat\.?|ft\.?|featuring|part\.?|with)\s+[^\-\|\(\)\[\]]+$"#)
        static let trailingAoVivoOrFrom = try? NSRegularExpression(pattern: #"(?i)\s+[-–—]\s+(?:ao\s+vivo|from\s+"[^"]+")\s*$"#)
        static let inlineFeatSeparator = try? NSRegularExpression(pattern: #"\s+(?:feat\.?|ft\.?|featuring)\s+"#, options: [.caseInsensitive])
        static let lenticLeft = try? NSRegularExpression(pattern: #"^【([^】]{1,40})】\s*(.+)$"#)
        static let lenticRight = try? NSRegularExpression(pattern: #"^([^【】]{1,60})【([^】]{1,80})】"#)
        static let trailingDashRun = try? NSRegularExpression(pattern: #"\s*[-–—]\s*$"#)
        static let cjkCornerBracketsYT = try? NSRegularExpression(pattern: #"^([^「『]{1,60}?)[\s\-–—]*[「『]([^」』]{1,80})[」』]"#)
        static let quotedYTTitlePatterns: [NSRegularExpression?] = {
            let tail = #"(?:\s+(?:aespa\s+Company\s+ver\.|ver\.|Dance\s+Practice).*)?$"#
            return [
                try? NSRegularExpression(
                    pattern: #"^([^\s'\u2018"\u201C\(\[][^'\u2018"\u201C\(\[]{0,54}?)(?:\s*[\(\[][^\)\]]{1,30}[\)\]])?\s+['\u2018](.+?)['\u2019]"# + tail,
                    options: [.caseInsensitive]
                ),
                try? NSRegularExpression(
                    pattern: #"^([^\s'\u2018"\u201C\(\[][^'\u2018"\u201C\(\[]{0,54}?)(?:\s*[\(\[][^\)\]]{1,30}[\)\]])?\s+["\u201C](.+?)["\u201D]"# + tail,
                    options: [.caseInsensitive]
                )
            ]
        }()
        static let quotedTitleThenArtist = try? NSRegularExpression(pattern: #"^["\u201C]([^"\u201D]{1,80})["\u201D]\s+(.+)$"#)
        static let pipeSeparator = try? NSRegularExpression(pattern: #"\s*\|\s*"#)
        static let dualScriptRepeatedPair = try? NSRegularExpression(pattern: #"^(.+?)\s+[-–—]\s+(\S+)\s+(.+?)\s+[-–—]\s+(.+?)$"#)
        static let tightDashSeparator = try? NSRegularExpression(pattern: #"(?<=[^\s\-])[-–—]\s+|(?<=\S)\s+[-–—](?=[^\s\-])"#)
        static let titleByArtist = try? NSRegularExpression(pattern: #"^(.+?)\s+by\s+(.+?)$"#, options: [.caseInsensitive])
        static let parenContent2To55 = try? NSRegularExpression(pattern: #"\(([^()]{2,55})\)"#)
        static let cjkLyricsSuffix = try? NSRegularExpression(pattern: #"(?i)\s*(?:가사|lyrics?|와역|歌詞)$"#)
        static let leadingTwoDigitDot = try? NSRegularExpression(pattern: #"^\d{1,2}\.\s+"#)
        static let leakVaultArchiveSuffix = try? NSRegularExpression(pattern: #"(?i)\s+(unreleased|leaks?|vault|archive)$"#)
        static let fileLeadingTrackPrefix = try? NSRegularExpression(pattern: #"^(?:\d{1,2}\s*[\.\)]\s+|\d{1,2}\s*[-–—]\s*(?=.*\s[-–—]\s))"#)
        static let fileLeadingDashNumber = try? NSRegularExpression(pattern: #"^(\d{1,2})\s*[-–—]\s+(.+)$"#)
        static let trailingBrackets = try? NSRegularExpression(pattern: #"\s*[\(\[][^\)\]]*[\)\]]\s*$"#)
        static let cjkCornerBracketsHints = try? NSRegularExpression(pattern: #"^([^\「\『]{2,40})[\「\『]([^\」\』]{1,80})[\」\』]"#)
        static let quotedHintsTitle = try? NSRegularExpression(pattern: #"^([^\s'\u2018"\u201C\(\[][^'\u2018"\u201C\(\[]{0,54}?)(?:\s*[\(\[][^\)\]]{1,30}[\)\]])?\s+['\u2018"\u201C](.+?)['\u2019"\u201D](?:\s|$)"#)
        static let rightSideVersionTag = try? NSRegularExpression(pattern: #"(?i)(?:\(|\b)(?:remaster|live|remix|acoustic|edit|version|feat\.?|ft\.?|demo|instrumental)\b"#)
        static let collabMarkerWord = try? NSRegularExpression(pattern: #"\b(?:feat\.?|ft\.?|x)\b"#, options: [.caseInsensitive])
        static let trailingProjectBracket = try? NSRegularExpression(pattern: #"(?<=\s)[\(\[]([^\)\]]{2,48})[\)\]]\s*$"#)
        static let genreInferenceRules: [(NSRegularExpression?, String)] = [
            (try? NSRegularExpression(pattern: #"\b(hip[- ]?hop|rap|trap|drill|boom[- ]?bap|phonk|cypher)\b"#), "Hip-Hop"),
            (try? NSRegularExpression(pattern: #"\b(r&b|rnb|neo[- ]?soul|slow jams)\b"#), "R&B"),
            (try? NSRegularExpression(pattern: #"\b(lo[- ]?fi|lofi|chillhop)\b"#), "Lo-Fi"),
            (try? NSRegularExpression(pattern: #"\b(k[- ]?pop|kpop)\b"#), "K-Pop"),
            (try? NSRegularExpression(pattern: #"\b(city\s+pop|j[- ]?pop|jpop|japanese|anime)\b"#), "J-Pop"),
            (try? NSRegularExpression(pattern: #"\b(soundtrack|minecraft|c418|ost|bgm)\b"#), "Soundtrack"),
            (try? NSRegularExpression(pattern: #"\b(afrobeats?|afropop|amapiano)\b"#), "Afrobeats"),
            (try? NSRegularExpression(pattern: #"\b(edm|house|techno|dubstep|trance|dnb|drum\s*&?\s*bass|electronic|synthwave)\b"#), "Electronic"),
            (try? NSRegularExpression(pattern: #"\b(rock|metal|punk|grunge|indie\s+rock|alt\s+rock)\b"#), "Rock"),
            (try? NSRegularExpression(pattern: #"\b(country|americana|bluegrass)\b"#), "Country"),
            (try? NSRegularExpression(pattern: #"\b(latin|reggaeton|corridos|bachata|salsa|cumbia)\b"#), "Latin"),
            (try? NSRegularExpression(pattern: #"\b(jazz|bebop|swing)\b"#), "Jazz"),
            (try? NSRegularExpression(pattern: #"\b(reggae|dancehall)\b"#), "Reggae"),
            (try? NSRegularExpression(pattern: #"\b(gospel|worship|christian)\b"#), "Gospel"),
            (try? NSRegularExpression(pattern: #"\b(classical|orchestral|symphony)\b"#), "Classical"),
            (try? NSRegularExpression(pattern: #"\b(pop|synthpop)\b"#), "Pop")
        ]
        static let singleSongMixGuard = try? NSRegularExpression(pattern: #"\b(remix|club\s+mix|extended\s+mix|radio\s+mix|acoustic\s+mix|clean\s+mix|instrumental\s+mix|vocal\s+mix|dub\s+mix|vip\s+mix|slowed|reverb|sped\s+up)\b"#)
        static let strongExplicitComp = try? NSRegularExpression(pattern: #"\b(full\s+album|megamix|non[- ]?stop|\d+\s*(?:hr|hrs|hour|hours)\s*(?:of\s+)?(?:mix|music|songs|hits|beats)?)\b"#)
        static let broadExplicitComp = try? NSRegularExpression(pattern: #"\b(compilation|comp|medley|mashup|mixtape|full\s+ep|special\s+collection|collection|soundtrack\s+playlist|playlist|all\s+songs|best\s+of|greatest\s+hits|top\s+\d+|dj\s+set|live\s+set|jukebox|\d+\s*(?:min|mins|minute|minutes)\s*(?:of\s+)?(?:mix|music|songs|hits|beats)?)\b"#)
        static let genreOrEraMix = try? NSRegularExpression(pattern: #"\b(?:hip[- ]?hop|rap|trap|r&b|rnb|pop|rock|country|jazz|lofi|lo[- ]?fi|chill|study|workout|gym|summer|party|80s|90s|2000s|2010s|2020s|hits|throwback|unreleased|leaks?|songs|beats)\s+mix\b"#)
        static let wordMix = try? NSRegularExpression(pattern: #"\bmix\b"#)
        static let mediaExtensionSuffix = try? NSRegularExpression(pattern: #"\.(?:mp3|m4a|wav|flac|aac|ogg|opus|mp4|mov|mkv|webm)$"#, options: [.caseInsensitive])
        static let browserPageTitleSuffix = try? NSRegularExpression(pattern: #"(?i)(?:\s*[-–—|·:]\s*|\s+at\s+)(?:google(?:\s+search)?|bing|duckduckgo|yahoo(?:\s+search)?|search\s+results?|youtube(?:\s+music)?|google\s+chrome|microsoft\s*edge|mozilla\s+firefox)\s*$"#)
        static let leadingTrackNumber = try? NSRegularExpression(pattern: #"^(?:\d{1,3}\s*[\.\)]\s+|\d{1,2}\s*[-–—]\s+)"#)
        static let versionOrLeakRightSide = try? NSRegularExpression(
            pattern: #"^(?:v\d+(?:\.\d+)?|ver(?:sion)?\s*\d+(?:\.\d+)?|demo\s*\d*|leak(?:ed|s)?(?:\s+.*)?|unreleased(?:\s+.*)?|(?:rough|alt(?:ernate)?|final|early|og)\s+(?:mix|demo|ver(?:sion)?|draft|edit|master|take)|part\s*\d+|pt\s*\d+|\d{4}\s+remaster(?:ed)?)$"#
        )
        static let innerUnderscore = try? NSRegularExpression(pattern: #"(?<!\s)_(?!\s)"#)
        static let bracketedProdCredit = try? NSRegularExpression(
            pattern: #"[\(\[]\s*(?:prod\.?(?:\s+by)?|produced\s+by)\s+[^\)\]]+[\)\]]"#,
            options: [.caseInsensitive]
        )
        static let inlineProdCredit = try? NSRegularExpression(
            pattern: #"\s+(?:prod\.?(?:\s+by)?|produced\s+by)\s+[^-\|\(\)\[\]]+$"#,
            options: [.caseInsensitive]
        )
        static let bracketedFeat = try? NSRegularExpression(
            pattern: #"[\(\[]\s*(?:feat\.?|ft\.?|featuring|with)\s+([^\)\]]+)[\)\]]"#,
            options: [.caseInsensitive]
        )
        static let featureBracketNoise = try? NSRegularExpression(
            pattern: #"(?:[\(\[]\s*(?:(?:[^()\[\]]|\([^()]*\))*(?:official|lyric|visuali[sz]er|clipe?\s+oficial|videoclipe|v[íi]deo\s+oficial|audio\s+oficial|offizielles\s+musikvideo|not\s+a\s+mv|color\s+coded|eng\s+sub|가사|官方|music\s*video)(?:[^()\[\]]|\([^()]*\))*|audio|video|mv|m/v|letra|paroles|hd|4k|hq|explicit|clean|remaster(?:ed)?(?:\s*\d{4})?|live|acoustic|sped up|slowed(?:\s*\+\s*reverb)?|topic|full\s*ver\.?|original\s*ver\.?)\s*[\)\]]|【[^】]*(?:lyric|official|mv|sub|audio|full|hd|4k|和訳|歌詞)[^】]*】|\s+(?:official\s+(?:music\s+)?video|official\s+(?:audio|mv)|v[íi]deo\s+oficial|clipe\s+oficial|clip\s+officiel|m/v|mv)\s*$)"#,
            options: [.caseInsensitive]
        )
        static let inlineFeat = try? NSRegularExpression(
            pattern: #"\s+(?:feat|ft|featuring)(?:\.?\s+|\.)([^-\|\(\)\[\]]+)$"#,
            options: [.caseInsensitive]
        )
        static let collabDelimiter = try? NSRegularExpression(
            pattern: #"\s+(?:feat\.?|ft\.?|featuring|with|vs\.?|x)\s+"#,
            options: [.caseInsensitive]
        )
        static let matchCoreBracketedFeat = try? NSRegularExpression(
            pattern: #"(?i)[\(\[]\s*(?:feat\.?|ft\.?|featuring|with)\s+[^\)\]]+[\)\]]"#
        )
        static let matchCoreTrailingFeat = try? NSRegularExpression(
            pattern: #"(?i)\s+(?:feat\.?|ft\.?|featuring)\s+[^-\|\(\)\[\]]+$"#
        )
        static let matchCoreBracketedNoise = try? NSRegularExpression(
            pattern: #"(?i)[\(\[]\s*(?:official(?:\s+(?:music|lyric|audio|hd|4k))?(?:\s+(?:video|audio|mv|visualizer))?|audio|music\s+video|lyric\s+video|lyrics|visualizer|hd|4k|hq|explicit|clean|remaster(?:ed)?(?:\s*\d{4})?|\d{4}\s+remaster(?:ed)?|album\s+version|single\s+version|radio\s+edit)\s*[\)\]]"#
        )
        static let matchCoreRemasterSuffix = try? NSRegularExpression(
            pattern: #"(?i)\s*[-–—]\s*(?:\d{4}\s+)?remaster(?:ed)?(?:\s+\d{4})?\s*$"#
        )
    }

    /// Strictly checks whether a local library item matches a catalog track (`targetTitle`, `targetArtist`),
    /// preventing substring hijacks (`"Time"` vs `"Time to Make History"`) and cross-artist title collisions
    /// (`"Hello"` by Adele vs `"Hello"` by Lionel Richie).
    static func matchesOfflineCatalogTrack(
        itemTitle: String,
        itemArtist: String?,
        itemFileName: String,
        targetTitle: String,
        targetArtist: String?
    ) -> Bool {
        let wantedCore = normalizedMatchCoreTitle(targetTitle)
        guard !wantedCore.isEmpty else { return false }

        let localTitleCore = normalizedMatchCoreTitle(itemTitle)
        let localFileCore = normalizedMatchCoreTitle(itemFileName)
        let cleanTargetArtist = targetArtist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanLocalArtist = itemArtist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let titleExactMatch = (localTitleCore == wantedCore) || (localFileCore == wantedCore)
        if titleExactMatch {
            if cleanTargetArtist.isEmpty { return true }
            if !cleanLocalArtist.isEmpty {
                return areArtistsCompatible(cleanLocalArtist, cleanTargetArtist)
            }
            // Local file has no artist tag: check if filename encodes "<Artist> - <Title>" or "<Title> - <Artist>".
            let parsed = sanitizeLocalFileTrackDetails(rawTitle: itemFileName, rawArtistTag: nil, fileName: itemFileName)
            if let parsedArtist = parsed.artist, !parsedArtist.isEmpty {
                return areArtistsCompatible(parsedArtist, cleanTargetArtist)
            }
            return false
        }

        // Also handle unsplit filenames like "C418 - Moog City" when itemTitle was not split yet.
        if !cleanTargetArtist.isEmpty {
            let parsed = sanitizeLocalFileTrackDetails(rawTitle: itemFileName, rawArtistTag: cleanLocalArtist.isEmpty ? nil : cleanLocalArtist, fileName: itemFileName)
            if normalizedMatchCoreTitle(parsed.title) == wantedCore,
               let parsedArtist = parsed.artist, !parsedArtist.isEmpty,
               areArtistsCompatible(parsedArtist, cleanTargetArtist) {
                // Name parsing drops tags like "(Slowed)" and "(Unreleased)". Without this check, a saved edit or
                // leak would count as the released song and play in its place.
                return LookupOtherResultsService.isSameRelease(itemFileName, targetTitle)
            }
        }
        return false
    }

    // MARK: - Indexed Store

    private struct SearchTerm {
        let normalizedKey: String
        let canonicalName: String
    }

    private struct CatalogStore {
        let entries: [ArtistCatalogEntry]
        let byNormalizedKey: [String: ArtistCatalogEntry]
        let punctuatedProtectedNames: [String]
        let unseparatedSearchTerms: [SearchTerm]

        init(raw: String) {
            var parsedEntries: [ArtistCatalogEntry] = []
            var seenCanonicalKeys = Set<String>()
            var lookupMap: [String: ArtistCatalogEntry] = [:]
            var protectedNames: [String] = []
            var scanTerms: [SearchTerm] = []

            // Pass 1: parse all entries and claim EVERY canonical artist key first so no earlier artist's
            // alias can ever shadow another distinct canonical artist in the catalog.
            for line in raw.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                let cols = trimmed.components(separatedBy: "|")
                guard cols.count >= 2 else { continue }

                let name = cols[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let genre = cols[1].trimmingCharacters(in: .whitespacesAndNewlines)
                let flags = cols.count > 2 ? cols[2].uppercased() : ""
                let aliasesRaw = cols.count > 3 ? cols[3] : ""
                let aliases = aliasesRaw
                    .components(separatedBy: ";")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }

                let requiresSeparated = flags.contains("S")
                let canonicalKey = ArtistDatabase.normalizeLookupKey(name)
                guard !canonicalKey.isEmpty, seenCanonicalKeys.insert(canonicalKey).inserted else {
                    continue
                }

                let entry = ArtistCatalogEntry(
                    canonicalName: name,
                    genre: genre,
                    aliases: aliases,
                    requiresSeparatedContext: requiresSeparated
                )
                parsedEntries.append(entry)
                lookupMap[canonicalKey] = entry

                if name.contains(",") || name.contains("&") || name.contains("+") || name.contains("/") {
                    protectedNames.append(name)
                }

                if !requiresSeparated && canonicalKey.count >= 4 {
                    scanTerms.append(SearchTerm(normalizedKey: canonicalKey, canonicalName: name))
                }
            }

            // Pass 2: register aliases ONLY for keys not already claimed by a canonical artist entry.
            for entry in parsedEntries {
                for alias in entry.aliases {
                    let aliasKey = ArtistDatabase.normalizeLookupKey(alias)
                    if !aliasKey.isEmpty, lookupMap[aliasKey] == nil {
                        lookupMap[aliasKey] = entry
                    }
                }
            }

            protectedNames.sort { $0.count > $1.count }
            scanTerms.sort { $0.normalizedKey.count > $1.normalizedKey.count }

            self.entries = parsedEntries
            self.byNormalizedKey = lookupMap
            self.punctuatedProtectedNames = protectedNames
            self.unseparatedSearchTerms = scanTerms
        }
    }

    // Curated offline catalog of 540+ major global recording artists across Pop, Hip-Hop, R&B,
    // Rock, Electronic, Latin, K-Pop/J-Pop, Afrobeats, Country, and Film/Classical.
    // Format: CanonicalName|Genre|Flags(S = match only with tag/separator context)|alias1;alias2
    private static let rawCatalogData = """
Taylor Swift|Pop||tswift;taylor alison swift
The Weeknd|R&B & Soul||weeknd;abel tesfaye;the weekend
Drake|Hip-Hop & Rap||drizzy;aubrey graham;champagnepapi
Kendrick Lamar|Hip-Hop & Rap||kdot;k-dot;kung fu kenny
Kanye West|Hip-Hop & Rap||ye;yeezy
Billie Eilish|Pop||billie
Sabrina Carpenter|Pop||
Ariana Grande|Pop||ari;ariana
Chappell Roan|Pop||
Olivia Rodrigo|Pop||
Charli xcx|Pop||charli xcx
Dua Lipa|Pop||
Lady Gaga|Pop||gaga;stefani germanotta
Beyonce|Pop||beyoncé;queen bey
Rihanna|R&B & Soul||riri
SZA|R&B & Soul||solána rowe
Frank Ocean|R&B & Soul||christopher breaux
Tyler, The Creator|Hip-Hop & Rap||tyler the creator;tyler okonma
Travis Scott|Hip-Hop & Rap||la flame;cactus jack
Playboi Carti|Hip-Hop & Rap||carti;king vamp
Ken Carson|Hip-Hop & Rap||teen x
Destroy Lonely|Hip-Hop & Rap||
Don Toliver|Hip-Hop & Rap||
Metro Boomin|Hip-Hop & Rap||
Future|Hip-Hop & Rap|S|pluto;future hendrix
21 Savage|Hip-Hop & Rap||21
Lil Uzi Vert|Hip-Hop & Rap||uzi;symere woods
Young Thug|Hip-Hop & Rap||thugger;jeffery
Gunna|Hip-Hop & Rap||
J. Cole|Hip-Hop & Rap||j cole;jermaine cole
Eminem|Hip-Hop & Rap||slim shady;marshall mathers
Lil Wayne|Hip-Hop & Rap||lil' wayne;weezy;tunechi
Nicki Minaj|Hip-Hop & Rap||onikas;nicki;nicki m;nicki m.
Cardi B|Hip-Hop & Rap||
Megan Thee Stallion|Hip-Hop & Rap||
Doja Cat|Pop||doja
Post Malone|Pop||posty
Juice WRLD|Hip-Hop & Rap||jarad higgins
XXXTENTACION|Hip-Hop & Rap||xxxtentacion;jahseh onfroy
Lil Peep|Hip-Hop & Rap||gustav ahr
Mac Miller|Hip-Hop & Rap||malcolm mccormick;larry fisherman
A$AP Rocky|Hip-Hop & Rap||asap rocky;lord flacko
Kid Cudi|Hip-Hop & Rap||scott mescudi
Childish Gambino|Hip-Hop & Rap||donald glover
2Pac|Hip-Hop & Rap||tupac;tupac shakur;makaveli
The Notorious B.I.G.|Hip-Hop & Rap||biggie;biggie smalls;notorious big
Nas|Hip-Hop & Rap|S|nasir jones
JAY-Z|Hip-Hop & Rap||jay z;hov;shawn carter
Snoop Dogg|Hip-Hop & Rap||snoop
Dr. Dre|Hip-Hop & Rap||dr dre
Ice Cube|Hip-Hop & Rap||
50 Cent|Hip-Hop & Rap||fifty cent;curtis jackson
N.W.A|Hip-Hop & Rap||nwa
OutKast|Hip-Hop & Rap||andre 3000;big boi
MF DOOM|Hip-Hop & Rap||mf doom;viktor vaughn;madvillain
Denzel Curry|Hip-Hop & Rap||zeltron
JID|Hip-Hop & Rap|S|j.i.d;j i d;jidvevo
Joey Bada$$|Hip-Hop & Rap||joey badass
Freddie Gibbs|Hip-Hop & Rap||
Pusha T|Hip-Hop & Rap||king push
Chief Keef|Hip-Hop & Rap||sosa
Kodak Black|Hip-Hop & Rap||
NBA YoungBoy|Hip-Hop & Rap||youngboy never broke again
Lil Baby|Hip-Hop & Rap||
Roddy Ricch|Hip-Hop & Rap||
DaBaby|Hip-Hop & Rap||
Jack Harlow|Hip-Hop & Rap||
Central Cee|Hip-Hop & Rap||cench
Stormzy|Hip-Hop & Rap||
Skepta|Hip-Hop & Rap||
Dave|Hip-Hop & Rap|S|santan dave
Little Simz|Hip-Hop & Rap||
$uicideboy$|Hip-Hop & Rap||suicideboys
Yeat|Hip-Hop & Rap|S|
Nettspend|Hip-Hop & Rap||
OsamaSon|Hip-Hop & Rap||
Che|Hip-Hop & Rap|S|
Pop Smoke|Hip-Hop & Rap||
King Von|Hip-Hop & Rap||
Polo G|Hip-Hop & Rap||
Lil Durk|Hip-Hop & Rap||
A Boogie wit da Hoodie|Hip-Hop & Rap||a boogie
Trippie Redd|Hip-Hop & Rap||
Ski Mask the Slump God|Hip-Hop & Rap||
Baby Keem|Hip-Hop & Rap||
Vince Staples|Hip-Hop & Rap||
Earl Sweatshirt|Hip-Hop & Rap||
Danny Brown|Hip-Hop & Rap||
JPEGMAFIA|Hip-Hop & Rap||jpegmafia;peggy
Run The Jewels|Hip-Hop & Rap||rtj
Logic|Hip-Hop & Rap|S|bobby tarantino
NF|Hip-Hop & Rap|S|
Wiz Khalifa|Hip-Hop & Rap||
Mac DeMarco|Rock & Alternative||
Steve Lacy|R&B & Soul||
Daniel Caesar|R&B & Soul||
Brent Faiyaz|R&B & Soul||
Summer Walker|R&B & Soul||
Bryson Tiller|R&B & Soul||
PARTYNEXTDOOR|R&B & Soul||partynextdoor;pnd
6LACK|R&B & Soul||6lack
Kehlani|R&B & Soul||
H.E.R.|R&B & Soul|S|her
Tems|R&B & Soul|S|
Victoria Monet|R&B & Soul||victoria monét
Giveon|R&B & Soul||
Khalid|R&B & Soul|S|
Chris Brown|R&B & Soul||breezy
Usher|R&B & Soul|S|
Ne-Yo|R&B & Soul|S|neyo
Trey Songz|R&B & Soul||
Alicia Keys|R&B & Soul||
John Legend|R&B & Soul||
Bruno Mars|Pop||silk sonic
Anderson .Paak|R&B & Soul||anderson paak;nxworries
Miguel|R&B & Soul|S|
Jhene Aiko|R&B & Soul||jhené aiko
Solange|R&B & Soul||
Mary J. Blige|R&B & Soul||
Mariah Carey|Pop||mariah
Whitney Houston|Pop||
Michael Jackson|Pop||mj;king of pop
Janet Jackson|Pop||
Prince|Pop|S|
Stevie Wonder|R&B & Soul||
Marvin Gaye|R&B & Soul||
Aretha Franklin|R&B & Soul||
Otis Redding|R&B & Soul||
Sam Cooke|R&B & Soul||
Lauryn Hill|R&B & Soul||ms. lauryn hill
Erykah Badu|R&B & Soul||
D'Angelo|R&B & Soul||dangelo
Amy Winehouse|R&B & Soul||
Adele|Pop||
Sam Smith|Pop||
Ed Sheeran|Pop||
Justin Bieber|Pop||bieber
Harry Styles|Pop||
ZAYN|Pop|S|zayn malik
Niall Horan|Pop||
Louis Tomlinson|Pop||
Liam Payne|Pop||
One Direction|Pop||1d
Shawn Mendes|Pop||
Charlie Puth|Pop||
Camila Cabello|Pop||
Selena Gomez|Pop||
Miley Cyrus|Pop||
Demi Lovato|Pop||
Katy Perry|Pop||
P!nk|Pop|S|pink
Rihanna|R&B & Soul||
Britney Spears|Pop||
Christina Aguilera|Pop||xtina
Madonna|Pop|S|
Justin Timberlake|Pop||jt
Tate McRae|Pop||
Gracie Abrams|Pop||
Benson Boone|Pop||
Teddy Swims|Pop||
Hozier|Rock & Alternative||
Lana Del Rey|Pop||lana
Lorde|Pop||
Halsey|Pop||
Melanie Martinez|Pop||
Troye Sivan|Pop||
Conan Gray|Pop||
beabadoobee|Rock & Alternative||
clairo|Rock & Alternative||
Mitski|Rock & Alternative||
Phoebe Bridgers|Rock & Alternative||
FKA twigs|Electronic & Dance||
Caroline Polachek|Pop||
Carly Rae Jepsen|Pop||
Marina|Pop|S|marina and the diamonds
Sia|Pop|S|
Ava Max|Pop||
Bebe Rexha|Pop||
Zara Larsson|Pop||
Tyla|Afrobeats||
Kylie Minogue|Pop||
Ellie Goulding|Pop||
Kesha|Pop||ke$ha
Avril Lavigne|Pop||
Gwen Stefani|Pop||
Fergie|Pop||
The Black Eyed Peas|Pop||black eyed peas
Maroon 5|Pop||
Imagine Dragons|Pop||
OneRepublic|Pop||
AJR|Pop|S|
Twenty One Pilots|Rock & Alternative||tøp;21 pilots
Panic! At The Disco|Rock & Alternative||panic at the disco
Fall Out Boy|Rock & Alternative||fob
My Chemical Romance|Rock & Alternative||mcr
Paramore|Rock & Alternative||hayley williams
blink-182|Rock & Alternative||blink 182
Green Day|Rock & Alternative||
Sum 41|Rock & Alternative||
The Offspring|Rock & Alternative||
Weezer|Rock & Alternative||
Nirvana|Rock & Alternative||kurt cobain
Pearl Jam|Rock & Alternative||
Soundgarden|Rock & Alternative||
Alice In Chains|Rock & Alternative||
Foo Fighters|Rock & Alternative||dave grohl
Red Hot Chili Peppers|Rock & Alternative||rhcp
Linkin Park|Rock & Alternative||chester bennington
System Of A Down|Rock & Alternative||soad
Deftones|Rock & Alternative||
Korn|Rock & Alternative||
Slipknot|Rock & Alternative||
Metallica|Rock & Alternative||
Megadeth|Rock & Alternative||
Slayer|Rock & Alternative|S|
Anthrax|Rock & Alternative|S|
Iron Maiden|Rock & Alternative||
Black Sabbath|Rock & Alternative||ozzy osbourne
Judas Priest|Rock & Alternative||
Avenged Sevenfold|Rock & Alternative||a7x
Disturbed|Rock & Alternative|S|
Bring Me The Horizon|Rock & Alternative||bmth
Sleep Token|Rock & Alternative||
Bad Omens|Rock & Alternative||
Evanescence|Rock & Alternative||
Three Days Grace|Rock & Alternative||
Breaking Benjamin|Rock & Alternative||
Nickelback|Rock & Alternative||
Creed|Rock & Alternative|S|
Tool|Rock & Alternative|S|
A Perfect Circle|Rock & Alternative||
Nine Inch Nails|Rock & Alternative||nin
Rammstein|Rock & Alternative||
Ghost|Rock & Alternative|S|ghost bc
Queen|Rock & Alternative|S|freddie mercury
The Beatles|Rock & Alternative||beatles
The Rolling Stones|Rock & Alternative||rolling stones
Led Zeppelin|Rock & Alternative||
Pink Floyd|Rock & Alternative||
AC/DC|Rock & Alternative||acdc;ac dc;ac_dc
Guns N' Roses|Rock & Alternative||guns n roses
Aerosmith|Rock & Alternative||
Bon Jovi|Rock & Alternative||
Def Leppard|Rock & Alternative||
Van Halen|Rock & Alternative||
Kiss|Rock & Alternative|S|
Journey|Rock & Alternative|S|
Boston|Rock & Alternative|S|
Chicago|Rock & Alternative|S|
Toto|Rock & Alternative|S|
Fleetwood Mac|Rock & Alternative||stevie nicks
Eagles|Rock & Alternative|S|the eagles
Creedence Clearwater Revival|Rock & Alternative||ccr
The Doors|Rock & Alternative||jim morrison
Jimi Hendrix|Rock & Alternative||
Bob Dylan|Rock & Alternative||
David Bowie|Rock & Alternative||ziggy stardust
Elton John|Pop||
Billy Joel|Pop||
Bruce Springsteen|Rock & Alternative||
Tom Petty|Rock & Alternative||tom petty & the heartbreakers
U2|Rock & Alternative|S|
R.E.M.|Rock & Alternative||rem
Radiohead|Rock & Alternative||thom yorke
Coldplay|Rock & Alternative||
Muse|Rock & Alternative|S|
Oasis|Rock & Alternative|S|
Blur|Rock & Alternative|S|
Pulp|Rock & Alternative|S|
The Smiths|Rock & Alternative||morrissey
The Cure|Rock & Alternative||robert smith
Depeche Mode|Electronic & Dance||
New Order|Rock & Alternative||
Joy Division|Rock & Alternative||
Talking Heads|Rock & Alternative||
Tears For Fears|Pop||
Duran Duran|Pop||
a-ha|Pop|S|aha
Gorillaz|Rock & Alternative||
Arctic Monkeys|Rock & Alternative||alex turner
The Strokes|Rock & Alternative||julian casablancas
The Killers|Rock & Alternative||
Kings of Leon|Rock & Alternative||
Vampire Weekend|Rock & Alternative||
Tame Impala|Rock & Alternative||kevin parker
MGMT|Rock & Alternative||
Foster The People|Rock & Alternative||
Cage The Elephant|Rock & Alternative||
The Neighbourhood|Rock & Alternative||the nbhd
The 1975|Rock & Alternative||
Glass Animals|Rock & Alternative||
alt-J|Rock & Alternative||alt j
Two Door Cinema Club|Rock & Alternative||
Phoenix|Rock & Alternative|S|
M83|Electronic & Dance||
Empire of the Sun|Electronic & Dance||
Florence + The Machine|Rock & Alternative||florence and the machine
Mumford & Sons|Rock & Alternative||
The Lumineers|Rock & Alternative||
Of Monsters and Men|Rock & Alternative||
Cigarettes After Sex|Rock & Alternative||cas
Beach House|Rock & Alternative||
Slowdive|Rock & Alternative||
My Bloody Valentine|Rock & Alternative||mbv
Pavement|Rock & Alternative|S|
Pixies|Rock & Alternative|S|
Sonic Youth|Rock & Alternative||
Smashing Pumpkins|Rock & Alternative||the smashing pumpkins
Rage Against The Machine|Rock & Alternative||ratm
Audioslave|Rock & Alternative||chris cornell
Incubus|Rock & Alternative||
311|Rock & Alternative|S|
Sublime|Rock & Alternative|S|
No Doubt|Rock & Alternative||
Daft Punk|Electronic & Dance||thomas bangalter
Justice|Electronic & Dance|S|
Deadmau5|Electronic & Dance||deadmau5
Calvin Harris|Electronic & Dance||
Avicii|Electronic & Dance||tim bergling
David Guetta|Electronic & Dance||
Tiesto|Electronic & Dance||tiësto
Martin Garrix|Electronic & Dance||
Zedd|Electronic & Dance||
Marshmello|Electronic & Dance||
The Chainsmokers|Electronic & Dance||chainsmokers
Kygo|Electronic & Dance||
Alan Walker|Electronic & Dance||
Skrillex|Electronic & Dance||sonny moore
Diplo|Electronic & Dance||
Major Lazer|Electronic & Dance||
DJ Snake|Electronic & Dance||
Fred again..|Electronic & Dance||fred again
Disclosure|Electronic & Dance|S|
Kaytranada|Electronic & Dance||
ODESZA|Electronic & Dance||odesza
Flume|Electronic & Dance||
Illenium|Electronic & Dance||
Porter Robinson|Electronic & Dance||virtual self
Madeon|Electronic & Dance||
Kaskade|Electronic & Dance||
Swedish House Mafia|Electronic & Dance||shm
Alesso|Electronic & Dance||
Afrojack|Electronic & Dance||
Hardwell|Electronic & Dance||
Armin van Buuren|Electronic & Dance||
Above & Beyond|Electronic & Dance||
FISHER|Electronic & Dance|S|
John Summit|Electronic & Dance||
Dom Dolla|Electronic & Dance||
Peggy Gou|Electronic & Dance||
Charlotte de Witte|Electronic & Dance||
Aphex Twin|Electronic & Dance||richard d james
Boards of Canada|Electronic & Dance||
Four Tet|Electronic & Dance||
Caribou|Electronic & Dance|S|
Jamie xx|Electronic & Dance||
The xx|Rock & Alternative||
Bonobo|Electronic & Dance|S|
RÜFÜS DU SOL|Electronic & Dance||rufus du sol
Rufus Du Sol|Electronic & Dance||
Glass Beams|Electronic & Dance||
Bad Bunny|Latin & Reggaeton||benito
J Balvin|Latin & Reggaeton||
Daddy Yankee|Latin & Reggaeton||
Karol G|Latin & Reggaeton||la bichota
Shakira|Latin & Reggaeton||
Maluma|Latin & Reggaeton||
Ozuna|Latin & Reggaeton||
Rauw Alejandro|Latin & Reggaeton||
Feid|Latin & Reggaeton||ferxxo
Jhayco|Latin & Reggaeton||jhay cortez
Anuel AA|Latin & Reggaeton||
Rosalia|Latin & Reggaeton||rosalía
Peso Pluma|Latin & Reggaeton||doble p
Fuerza Regida|Latin & Reggaeton||
Grupo Frontera|Latin & Reggaeton||
Natanael Cano|Latin & Reggaeton||
Junior H|Latin & Reggaeton||
Eslabon Armado|Latin & Reggaeton||
Romeo Santos|Latin & Reggaeton||aventura
Enrique Iglesias|Latin & Reggaeton||
Luis Fonsi|Latin & Reggaeton||
Ricky Martin|Latin & Reggaeton||
Marc Anthony|Latin & Reggaeton||
Selena|Latin & Reggaeton|S|selena quintanilla
Becky G|Latin & Reggaeton||
Natti Natasha|Latin & Reggaeton||
Bizarrap|Latin & Reggaeton||bzrp
Quevedo|Latin & Reggaeton|S|
Myke Towers|Latin & Reggaeton||
Mora|Latin & Reggaeton|S|
Eladio Carrion|Latin & Reggaeton||eladio carrión
BTS|K-Pop & J-Pop||bangtan boys;bts official;방탄소년단
BLACKPINK|K-Pop & J-Pop||blackpink;블랙핑크
NewJeans|K-Pop & J-Pop||new jeans;njz;뉴진스
Stray Kids|K-Pop & J-Pop||skz;스트레이 키즈;스트레이키즈
TWICE|K-Pop & J-Pop|S|twice;트와이스
SEVENTEEN|K-Pop & J-Pop|S|svt;세븐틴
aespa|K-Pop & J-Pop|S|에스파
IVE|K-Pop & J-Pop|S|ive;아이브
LE SSERAFIM|K-Pop & J-Pop||le sserafim;르세라핌
ILLIT|K-Pop & J-Pop||
EXO|K-Pop & J-Pop||
NCT 127|K-Pop & J-Pop||nct;nct dream
ENHYPEN|K-Pop & J-Pop||
TOMORROW X TOGETHER|K-Pop & J-Pop||txt
ATEEZ|K-Pop & J-Pop||
KATSEYE|K-Pop & J-Pop||
BABYMONSTER|K-Pop & J-Pop||
BIGBANG|K-Pop & J-Pop||빅뱅
G-DRAGON|K-Pop & J-Pop||g dragon
IU|K-Pop & J-Pop|S|lee jieun;아이유
PSY|K-Pop & J-Pop|S|싸이
Red Velvet|K-Pop & J-Pop||레드벨벳
(G)I-DLE|K-Pop & J-Pop||gidle;gi dle;여자아이들;i-dle;아이들
ZICO|K-Pop & J-Pop|S|지코
AKMU|K-Pop & J-Pop||악뮤
Heize|K-Pop & J-Pop|S|헤이즈
Crush|K-Pop & J-Pop|S|크러쉬
Epik High|K-Pop & J-Pop||에픽하이
Dynamic Duo|K-Pop & J-Pop||dynamicduo;다이나믹 듀오
Jungkook|K-Pop & J-Pop||jung kook
Jimin|K-Pop & J-Pop||
V|K-Pop & J-Pop|S|kim taehyung
ROSE|K-Pop & J-Pop|S|rosé
LISA|K-Pop & J-Pop|S|lalisa
JENNIE|K-Pop & J-Pop|S|jennie kim
JISOO|K-Pop & J-Pop||
YOASOBI|K-Pop & J-Pop||ikura;ayase
Ado|K-Pop & J-Pop|S|
Kenshi Yonezu|K-Pop & J-Pop||hachi;米津玄師
Fujii Kaze|K-Pop & J-Pop||藤井風
Eve|K-Pop & J-Pop|S|
Creepy Nuts|K-Pop & J-Pop||
King Gnu|K-Pop & J-Pop||
LiSA|K-Pop & J-Pop|S|
Official HIGE DANdism|K-Pop & J-Pop||higedan
Mrs. GREEN APPLE|K-Pop & J-Pop||
Vaundy|K-Pop & J-Pop||
aimyon|K-Pop & J-Pop||
ONE OK ROCK|K-Pop & J-Pop||
BABYMETAL|K-Pop & J-Pop||
ATARASHII GAKKO!|K-Pop & J-Pop||atarashii gakko
RADWIMPS|K-Pop & J-Pop||
TK from Ling tosite sigure|K-Pop & J-Pop||ling tosite sigure
Nujabes|K-Pop & J-Pop||jun seba
Joe Hisaishi|Soundtrack & Classical||studio ghibli
Burna Boy|Afrobeats||
Wizkid|Afrobeats||
Davido|Afrobeats||
Rema|Afrobeats|S|
Asake|Afrobeats||
Ayra Starr|Afrobeats||
Tyla|Afrobeats||
Ckay|Afrobeats||
Omah Lay|Afrobeats||
Fireboy DML|Afrobeats||
Kizz Daniel|Afrobeats||
Black Sherif|Afrobeats||
Morgan Wallen|Country||
Zach Bryan|Country||
Luke Combs|Country||
Chris Stapleton|Country||
Shaboozey|Country||
Jelly Roll|Country||
Lainey Wilson|Country||
Dolly Parton|Country||
Johnny Cash|Country||
Willie Nelson|Country||
Garth Brooks|Country||
George Strait|Country||
Tim McGraw|Country||
Faith Hill|Country||
Shania Twain|Country||
Carrie Underwood|Country||
Keith Urban|Country||
Blake Shelton|Country||
Kane Brown|Country||
Bailey Zimmerman|Country||
Noah Kahan|Rock & Alternative||
Luke Bryan|Country||
Kacey Musgraves|Country||
Dan + Shay|Country||dan and shay
Florida Georgia Line|Country||
Jason Aldean|Country||
Eric Church|Country||
Hank Williams|Country||
Kool & The Gang|R&B & Soul||
Earth, Wind & Fire|R&B & Soul||earth wind and fire
Simon & Garfunkel|Rock & Alternative||
Hall & Oates|Pop||daryl hall & john oates
Huey Lewis & The News|Rock & Alternative||
Bob Marley & The Wailers|Rock & Alternative||bob marley
ABBA|Pop||abba
Bee Gees|Pop||
Donna Summer|Pop||
Diana Ross|R&B & Soul||the supremes
Whitney Houston|Pop||
Celine Dion|Pop||céline dion
George Michael|Pop||
Wham!|Pop||wham
Cyndi Lauper|Pop||
Cher|Pop|S|
Barbra Streisand|Pop||
Frank Sinatra|Jazz & Standards||sinatra
Dean Martin|Jazz & Standards||
Nat King Cole|Jazz & Standards||
Ella Fitzgerald|Jazz & Standards||
Louis Armstrong|Jazz & Standards||
Miles Davis|Jazz & Standards||
John Coltrane|Jazz & Standards||
Bill Evans|Jazz & Standards||
Nina Simone|Jazz & Standards||
Etta James|R&B & Soul||
Ray Charles|R&B & Soul||
Al Green|R&B & Soul||
James Brown|R&B & Soul||
Curtis Mayfield|R&B & Soul||
Sade|R&B & Soul|S|sade adu
Luther Vandross|R&B & Soul||
Janet Jackson|Pop||
TLC|R&B & Soul|S|
Destiny's Child|R&B & Soul||destinys child
Boyz II Men|R&B & Soul||
Aaliyah|R&B & Soul||
Missy Elliott|Hip-Hop & Rap||missy misdemeanor elliott
Timbaland|Hip-Hop & Rap||
Pharrell Williams|Hip-Hop & Rap||pharrell
N.E.R.D|Hip-Hop & Rap||nerd
Busta Rhymes|Hip-Hop & Rap||
Wu-Tang Clan|Hip-Hop & Rap||
Mobb Deep|Hip-Hop & Rap||
A Tribe Called Quest|Hip-Hop & Rap||q-tip
De La Soul|Hip-Hop & Rap||
Public Enemy|Hip-Hop & Rap||
Beastie Boys|Hip-Hop & Rap||
Cypress Hill|Hip-Hop & Rap||
DMX|Hip-Hop & Rap|S|
Ja Rule|Hip-Hop & Rap||
Nelly|Hip-Hop & Rap|S|
Ludacris|Hip-Hop & Rap||
T.I.|Hip-Hop & Rap|S|ti
Young Jeezy|Hip-Hop & Rap||jeezy
Gucci Mane|Hip-Hop & Rap||
2 Chainz|Hip-Hop & Rap||
Rick Ross|Hip-Hop & Rap||rozay
Meek Mill|Hip-Hop & Rap||
Big Sean|Hip-Hop & Rap||
Tyga|Hip-Hop & Rap|S|
Nicki Minaj|Hip-Hop & Rap||
A$AP Ferg|Hip-Hop & Rap||asap ferg
ScHoolboy Q|Hip-Hop & Rap||schoolboy q
Ab-Soul|Hip-Hop & Rap||
Isaiah Rashad|Hip-Hop & Rap||
Chance the Rapper|Hip-Hop & Rap||
Kehlani|R&B & Soul||
Kali Uchis|R&B & Soul||
Jorja Smith|R&B & Soul||
PinkPantheress|Pop||pink pantheress
Ice Spice|Hip-Hop & Rap||
GloRilla|Hip-Hop & Rap||
Sexyy Red|Hip-Hop & Rap||
Latto|Hip-Hop & Rap||
Flo Milli|Hip-Hop & Rap||
Doechii|Hip-Hop & Rap||
Tory Lanez|R&B & Soul||
The Kid LAROI|Pop||kid laroi
24kGoldn|Hip-Hop & Rap||
iann dior|Hip-Hop & Rap||
Dominic Fike|Rock & Alternative||
Omar Apollo|R&B & Soul||
d4vd|R&B & Soul||
Joji|R&B & Soul|S|filthy frank
Rich Brian|Hip-Hop & Rap||
NIKI|R&B & Soul|S|
Jackson Wang|K-Pop & J-Pop||
Shawn Desman|Pop||
Hans Zimmer|Soundtrack & Classical||
John Williams|Soundtrack & Classical||
Ludwig Goransson|Soundtrack & Classical||ludwig göransson
Ramin Djawadi|Soundtrack & Classical||
Howard Shore|Soundtrack & Classical||
Ennio Morricone|Soundtrack & Classical||
Alexandre Desplat|Soundtrack & Classical||
Trent Reznor & Atticus Ross|Soundtrack & Classical||
Yoko Shimomura|Soundtrack & Classical||
Nobuo Uematsu|Soundtrack & Classical||
Koji Kondo|Soundtrack & Classical||
Hiroyuki Sawano|Soundtrack & Classical||sawano hiroyuki
Yuki Hayashi|Soundtrack & Classical||
Ludwig van Beethoven|Soundtrack & Classical||beethoven
Wolfgang Amadeus Mozart|Soundtrack & Classical||mozart
Johann Sebastian Bach|Soundtrack & Classical||bach
Frederic Chopin|Soundtrack & Classical||chopin
Claude Debussy|Soundtrack & Classical||debussy
Pyotr Ilyich Tchaikovsky|Soundtrack & Classical||tchaikovsky
Antonio Vivaldi|Soundtrack & Classical||vivaldi
Max Richter|Soundtrack & Classical||
Ludovico Einaudi|Soundtrack & Classical||
Olafur Arnalds|Soundtrack & Classical||ólafur arnalds
Yiruma|Soundtrack & Classical||
Macklemore|Hip-Hop & Rap||ryan lewis
Pitbull|Pop||mr worldwide
Flo Rida|Pop||
Jason Derulo|Pop||
Akon|R&B & Soul||
T-Pain|R&B & Soul||tpain
Sean Paul|Latin & Reggaeton||
Shaggy|Latin & Reggaeton|S|
Sia|Pop|S|
Coldplay|Rock & Alternative||
Metallica|Rock & Alternative||
Sleepy Hallow|Hip-Hop & Rap||
Sheff G|Hip-Hop & Rap||
Lil Tjay|Hip-Hop & Rap||
A Boogie|Hip-Hop & Rap||
Fivio Foreign|Hip-Hop & Rap||
Ice-T|Hip-Hop & Rap||
Run-D.M.C.|Hip-Hop & Rap||run dmc
Grandmaster Flash|Hip-Hop & Rap||
Eric B. & Rakim|Hip-Hop & Rap||rakim
Big L|Hip-Hop & Rap||
Big Pun|Hip-Hop & Rap||
Mos Def|Hip-Hop & Rap||yasiin bey
Talib Kweli|Hip-Hop & Rap||
Common|Hip-Hop & Rap|S|
The Roots|Hip-Hop & Rap||questlove;black thought
Lupe Fiasco|Hip-Hop & Rap||
Kid Ink|Hip-Hop & Rap||
G-Eazy|Hip-Hop & Rap||geazy
Ty Dolla $ign|R&B & Soul||ty dolla sign
Swae Lee|Hip-Hop & Rap||
Rae Sremmurd|Hip-Hop & Rap||
Migos|Hip-Hop & Rap||
Quavo|Hip-Hop & Rap||
Offset|Hip-Hop & Rap|S|
Takeoff|Hip-Hop & Rap|S|
Lil Yachty|Hip-Hop & Rap||
Kodak Black|Hip-Hop & Rap||
NLE Choppa|Hip-Hop & Rap||
Key Glock|Hip-Hop & Rap||
Young Dolph|Hip-Hop & Rap||
Moneybagg Yo|Hip-Hop & Rap||
42 Dugg|Hip-Hop & Rap||
EST Gee|Hip-Hop & Rap||
Lucki|Hip-Hop & Rap|S|
Veeze|Hip-Hop & Rap||
Babyface Ray|Hip-Hop & Rap||
Smino|Hip-Hop & Rap||
Saba|Hip-Hop & Rap|S|
Noname|Hip-Hop & Rap||
Kelela|R&B & Soul||
Foushee|R&B & Soul||fousheé
Ravyn Lenae|R&B & Soul||
Lucky Daye|R&B & Soul||
Leon Bridges|R&B & Soul||
Khruangbin|Rock & Alternative||
Mac Miller|Hip-Hop & Rap||
Tame Impala|Rock & Alternative||
Kacey Musgraves|Country||
Benson Boone|Pop||
Teddy Swims|Pop||
Hozier|Rock & Alternative||
Djo|Rock & Alternative|S|joe keery
sombr|Rock & Alternative||
Alex Warren|Pop||
Myles Smith|Pop||
Lola Young|Pop||
Addison Rae|Pop||
Jennie|K-Pop & J-Pop|S|
Rosé|K-Pop & J-Pop|S|
Freddie Dredd|Hip-Hop & Rap||
Ghostemane|Hip-Hop & Rap||
Bones|Hip-Hop & Rap|S|teamsesh
HyunA|K-Pop & J-Pop||hyuna
iKON|K-Pop & J-Pop||
Mika Nakashima|K-Pop & J-Pop||中島美嘉;中島 美嘉
KAIWARE HUMMER|K-Pop & J-Pop||カイワレハンマー
Yasuha|K-Pop & J-Pop||泰葉
Yurie Kokubu|K-Pop & J-Pop||国分友里恵
Pearl Brothers|K-Pop & J-Pop||パール兄弟
ROUND TABLE|K-Pop & J-Pop|S|roundtable
FLOW|K-Pop & J-Pop|S|
Lacrim|Hip-Hop & Rap||
Soulja Boy|Hip-Hop & Rap||soulja boy tell em
DANGERDOOM|Hip-Hop & Rap||dangerdoom
Kankan|Hip-Hop & Rap||
Imogen Heap|Pop||
C418|Soundtrack & Classical||
# Expanded Big, Underground, Indie & Global Catalog
Lazer Dim 700|Hip-Hop & Rap||lazerdim700
1oneam|Hip-Hop & Rap|S|
Joeyy|Hip-Hop & Rap|S|
Molly Santana|Hip-Hop & Rap||
Fakemink|Hip-Hop & Rap||
EsDeeKid|Hip-Hop & Rap||esdeekid
Smokedope2016|Hip-Hop & Rap||smokedope
Glokk40Spaz|Hip-Hop & Rap||
Dom Corleo|Hip-Hop & Rap||
Rich Amiri|Hip-Hop & Rap||
Tana|Hip-Hop & Rap|S|babysantana
Hardrock|Hip-Hop & Rap|S|
Sematary|Hip-Hop & Rap||haunted mound
Bladee|Hip-Hop & Rap||drain gang
Ecco2k|Hip-Hop & Rap||
Thaiboy Digital|Hip-Hop & Rap||
Yung Lean|Hip-Hop & Rap||jonatan leandoer
Xaviersobased|Hip-Hop & Rap||xavier so based
phreshboyswag|Hip-Hop & Rap||
2hollis|Electronic & Hyperpop||
glaive|Electronic & Hyperpop|S|
ericdoa|Electronic & Hyperpop||eric doa
jane remover|Electronic & Hyperpop||
underscores|Electronic & Hyperpop|S|
brakence|Electronic & Hyperpop||
100 gecs|Electronic & Hyperpop||laura les;dylan brady
SOPHIE|Electronic & Hyperpop|S|
A. G. Cook|Electronic & Hyperpop||ag cook
Oklou|Electronic & Hyperpop||
Nine Vicious|Hip-Hop & Rap||
Yhapojj|Hip-Hop & Rap||
Iayze|Hip-Hop & Rap||jace
Summrs|Hip-Hop & Rap|S|
Autumn!|Hip-Hop & Rap|S|twinuzis
Izaya Tiji|Hip-Hop & Rap||
SoFaygo|Hip-Hop & Rap||faygo
Homixide Gang|Hip-Hop & Rap||
bktherula|Hip-Hop & Rap||
TiaCorine|Hip-Hop & Rap||
Cochise|Hip-Hop & Rap|S|
BabyTron|Hip-Hop & Rap||shittyboyz
Rio Da Yung OG|Hip-Hop & Rap||
RMC Mike|Hip-Hop & Rap||
Skilla Baby|Hip-Hop & Rap||
BossMan Dlow|Hip-Hop & Rap||
BigXthaPlug|Hip-Hop & Rap||bigx
That Mexican OT|Hip-Hop & Rap||mexican ot
Luh Tyler|Hip-Hop & Rap||
Anycia|Hip-Hop & Rap|S|
Karrahbooo|Hip-Hop & Rap||
Tierra Whack|Hip-Hop & Rap||
Samara Cyn|Hip-Hop & Rap||
MIKE|Hip-Hop & Rap|S|
billy woods|Hip-Hop & Rap||armand hammer
Mach-Hommy|Hip-Hop & Rap||
Westside Gunn|Hip-Hop & Rap||griselda
Conway the Machine|Hip-Hop & Rap||
Benny the Butcher|Hip-Hop & Rap||
Boldy James|Hip-Hop & Rap||
Roc Marciano|Hip-Hop & Rap||
Larry June|Hip-Hop & Rap||good job larry
Payroll Giovanni|Hip-Hop & Rap||
Curren$y|Hip-Hop & Rap||currensy;spitta
Action Bronson|Hip-Hop & Rap||
The Alchemist|Hip-Hop & Rap||alchemist
Madlib|Hip-Hop & Rap||quasimoto;lord quas
J Dilla|Hip-Hop & Rap||jay dee
KnXWLEDGE|Hip-Hop & Rap||knx
EarthGang|Hip-Hop & Rap||
Kenny Mason|Hip-Hop & Rap||
Redveil|Hip-Hop & Rap||
J Hus|Hip-Hop & Rap||
Headie One|Hip-Hop & Rap||
Knucks|Hip-Hop & Rap||
Nemzzz|Hip-Hop & Rap||
Pozer|Hip-Hop & Rap|S|
Faye Webster|Rock & Alternative||
Men I Trust|Rock & Alternative||
TV Girl|Rock & Alternative||
Alex G|Rock & Alternative||sandy alex g
Rex Orange County|Rock & Alternative||
Boygenius|Rock & Alternative||
Laufey|Jazz & Acoustic||
wave to earth|Rock & Alternative||wavetoearth
Malcolm Todd|Pop||
Role Model|Pop|S|
Sonder|R&B & Soul|S|
4batz|R&B & Soul||
Mariah the Scientist|R&B & Soul||
FLO|R&B & Soul|S|
Coco Jones|R&B & Soul||
Leon Thomas|R&B & Soul||
Destin Conrad|R&B & Soul||
Tinashe|R&B & Soul||
Victoria Monét|R&B & Soul||victoria monet
Snoh Aalegra|R&B & Soul||
Cleo Sol|R&B & Soul||
SiR|R&B & Soul|S|
Blood Orange|R&B & Soul||dev hynes
Sampha|R&B & Soul||
RAYE|Pop|S|
Gigi Perez|Pop||
Reneé Rapp|Pop||renee rapp
The Marías|Rock & Alternative||the marias
Alvvays|Rock & Alternative||
Magdalena Bay|Electronic & Hyperpop||
Title Fight|Rock & Alternative||
Whirr|Rock & Alternative|S|
Wisp|Rock & Alternative|S|
Julie|Rock & Alternative|S|
Fontaines D.C.|Rock & Alternative||fontaines dc
IDLES|Rock & Alternative|S|
Turnstile|Rock & Alternative|S|
Wallows|Rock & Alternative||
Overmono|Electronic & Hyperpop||
Bicep|Electronic & Hyperpop|S|
Amelie Lens|Electronic & Hyperpop||
Anyma|Electronic & Hyperpop|S|
Knock2|Electronic & Hyperpop||
ISOxo|Electronic & Hyperpop||isoxo
RL Grime|Electronic & Hyperpop||
Nia Archives|Electronic & Hyperpop||
Machine Girl|Electronic & Hyperpop||
Kordhell|Electronic & Hyperpop||
DVRST|Electronic & Hyperpop||
interworld|Electronic & Hyperpop|S|
MC Orsen|Electronic & Hyperpop||
Uncle Waffles|Afrobeats||
Olamide|Afrobeats||
Gabito Ballesteros|Latin & Reggaeton||
Tito Double P|Latin & Reggaeton||
Neton Vega|Latin & Reggaeton||
Oscar Maydon|Latin & Reggaeton||
Xavi|Latin & Reggaeton|S|
Cris Mj|Latin & Reggaeton||
FloyyMenor|Latin & Reggaeton||floyymenor
Young Miko|Latin & Reggaeton||
Eladio Carrión|Latin & Reggaeton||eladio carrion
ROSALÍA|Latin & Reggaeton||rosalia
Tokischa|Latin & Reggaeton||
Ichiko Aoba|Rock & Alternative||青葉市子
Lamp|Rock & Alternative|S|
Tatsuro Yamashita|K-Pop & J-Pop||山下達郎
Mariya Takeuchi|K-Pop & J-Pop||竹内まりや
Anri|K-Pop & J-Pop|S|杏里
Miki Matsubara|K-Pop & J-Pop||松原みき
Masayoshi Takanaka|Rock & Alternative||高中正義
Natori|K-Pop & J-Pop||なとり
imase|K-Pop & J-Pop|S|
XG|K-Pop & J-Pop|S|
KISS OF LIFE|K-Pop & J-Pop||
RIIZE|K-Pop & J-Pop||
BOYNEXTDOOR|K-Pop & J-Pop||
ITZY|K-Pop & J-Pop||
(G)I-DLE|K-Pop & J-Pop||gidle
NMIXX|K-Pop & J-Pop||
BIBI|K-Pop & J-Pop|S|
DEAN|R&B & Soul|S|
DPR IAN|K-Pop & J-Pop||dpr live
keshi|R&B & Soul||
Tyler Childers|Country||
Sturgill Simpson|Country||
Megan Moroney|Country||
Ella Langley|Country||
Riley Green|Country||
Sierra Ferrell|Country||
Billy Strings|Country||
Wyatt Flores|Country||
Treaty Oak Revival|Country||
cheRomani|Hip-Hop & Rap||
Protect|Hip-Hop & Rap|S|
Duwap Kaine|Hip-Hop & Rap||
Black Kray|Hip-Hop & Rap||sickboyrari
Spaceghostpurrp|Hip-Hop & Rap||sgp
Lil Shine|Hip-Hop & Rap||
Desire|Hip-Hop & Rap|S|
Jace!|Hip-Hop & Rap|S|
TDF|Hip-Hop & Rap|S|
Boolymon|Hip-Hop & Rap||
Jaydes|Hip-Hop & Rap||
Wifiskeleton|Hip-Hop & Rap||
Untiljapan|Hip-Hop & Rap||
Southsidesilhouette|Hip-Hop & Rap||
Ohsxnta|Hip-Hop & Rap||
Fluhkunxhkos|Hip-Hop & Rap||
Yung Bans|Hip-Hop & Rap||
Thouxanbanfauni|Hip-Hop & Rap||fauni
Unotheactivist|Hip-Hop & Rap||uno the activist
Madeintyo|Hip-Hop & Rap||
Maxo Kream|Hip-Hop & Rap||
Key!|Hip-Hop & Rap|S|
Mick Jenkins|Hip-Hop & Rap||
Jay Rock|Hip-Hop & Rap||
Reason|Hip-Hop & Rap|S|
Lancey Foux|Hip-Hop & Rap||
Fimi Guerrero|Hip-Hop & Rap||fimiguerrero
Len|Hip-Hop & Rap|S|
Yt|Hip-Hop & Rap|S|
Kyle Richh|Hip-Hop & Rap||41
Jenn Carter|Hip-Hop & Rap||
Tata|Hip-Hop & Rap|S|
DThang|Hip-Hop & Rap||dthang gz
Kay Flock|Hip-Hop & Rap||
Sha Ek|Hip-Hop & Rap||
Sugarhill Ddot|Hip-Hop & Rap||
Mabu|Hip-Hop & Rap|S|lil mabu
Dd Osama|Hip-Hop & Rap||
Notti Osama|Hip-Hop & Rap||
41|Hip-Hop & Rap|S|
Cash Cobain|Hip-Hop & Rap||slizzy
Chow Lee|Hip-Hop & Rap||
Bay Swag|Hip-Hop & Rap||
Vonte*|Hip-Hop & Rap|S|
Vonoff1700|Hip-Hop & Rap||
Chuckyy|Hip-Hop & Rap||
Screwly G|Hip-Hop & Rap||
Q50|Hip-Hop & Rap|S|
Lil Jeff|Hip-Hop & Rap||
Bloodhound Q50|Hip-Hop & Rap||
G Herbo|Hip-Hop & Rap||lil herb
Peejy|Hip-Hop & Rap||
Icewear Vezzo|Hip-Hop & Rap||
Krispylife Kidd|Hip-Hop & Rap||
YN Jay|Hip-Hop & Rap||
Louie Ray|Hip-Hop & Rap||
Enrgy Beats|Hip-Hop & Rap||
Ohgeesy|Hip-Hop & Rap||shoreline mafia
Fenix Flexin|Hip-Hop & Rap||
Blxst|R&B & Soul||
Bino Rideaux|Hip-Hop & Rap||
Kalan.FrFr|Hip-Hop & Rap||kalan frfr
Buddha Lovas|Hip-Hop & Rap||
YG|Hip-Hop & Rap|S|
Dom Kennedy|Hip-Hop & Rap||
Nipsey Hussle|Hip-Hop & Rap||
Mozzy|Hip-Hop & Rap||
EBK Jaaybo|Hip-Hop & Rap||
Remble|Hip-Hop & Rap|S|
Bluebucksclan|Hip-Hop & Rap||
Dxrt3all|Hip-Hop & Rap||
Mazzy Star|Rock & Alternative||hope sandoval
Cocteau Twins|Rock & Alternative||
Jeff Buckley|Rock & Alternative||
Elliott Smith|Rock & Alternative||
Fiona Apple|Rock & Alternative||
Björk|Electronic & Hyperpop||björk
Portishead|Electronic & Hyperpop||
Massive Attack|Electronic & Hyperpop||
Amaarae|R&B & Soul||
Sudan Archives|R&B & Soul||
Yves Tumor|Rock & Alternative||
King Krule|Rock & Alternative||
Panchiko|Rock & Alternative||
Duster|Rock & Alternative|S|
American Football|Rock & Alternative||
Sunny Day Real Estate|Rock & Alternative||
Lush|Rock & Alternative|S|
Ride|Rock & Alternative|S|
Julien Baker|Rock & Alternative||
Lucy Dacus|Rock & Alternative||
Adrianne Lenker|Rock & Alternative||
Big Thief|Rock & Alternative||
Japanese Breakfast|Rock & Alternative||michelle zauner
Soccer Mommy|Rock & Alternative||
Snail Mail|Rock & Alternative||
Mk.gee|Rock & Alternative||mkgee
Dijon|R&B & Soul|S|
Jai Paul|Electronic & Hyperpop||
Dean Blunt|Electronic & Hyperpop||babyfather
Bar Italia|Rock & Alternative||
Channel Tres|Electronic & Hyperpop||
Sam Gellaitry|Electronic & Hyperpop||
Montell Fish|R&B & Soul||
Sewerslvt|Electronic & Hyperpop||cynthoni
Femtanyl|Electronic & Hyperpop||
Snow Strippers|Electronic & Hyperpop||
Damon R|Electronic & Hyperpop||
Brothel|Electronic & Hyperpop||
Sidewalks And Skeletons|Electronic & Hyperpop||
Pastel Ghost|Electronic & Hyperpop||
Crystal Castles|Electronic & Hyperpop||
Salem|Electronic & Hyperpop|S|
White Ring|Electronic & Hyperpop||
Kamasi Washington|Jazz & Acoustic||
Robert Glasper|Jazz & Acoustic||
Thundercat|Jazz & Acoustic||stephen bruner
Flying Lotus|Electronic & Hyperpop||flylo;captain murphy
BADBADNOTGOOD|Jazz & Acoustic||bbng
Yussef Dayes|Jazz & Acoustic||
DOMi & JD BECK|Jazz & Acoustic||domi and jd beck
Tom Misch|R&B & Soul||
FKJ|Electronic & Hyperpop|S|french kiwi juice
Hiatus Kaiyote|R&B & Soul||
Free Nationals|R&B & Soul||
Masego|R&B & Soul||
Raveena|R&B & Soul||
Sabrina Claudio|R&B & Soul||
Alina Baraz|R&B & Soul||
Jay Chou|Mandopop & CJK||周杰倫;周杰伦;jay chou
Arijit Singh|Bollywood||
Mithoon|Bollywood||
Lata Mangeshkar|Bollywood||
Atif Aslam|Bollywood||
Jubin Nautiyal|Bollywood||
Mohit Chauhan|Bollywood||
Sonu Nigam|Bollywood||
Kishore Kumar|Bollywood||
Spitz|K-Pop & J-Pop||スピッツ
Joker Xue|Mandopop & CJK||薛之謙;薛之谦
JJ Lin|Mandopop & CJK||林俊傑;林俊杰
Mao Buyi|Mandopop & CJK||毛不易
G.E.M.|Mandopop & CJK||鄧紫棋;邓紫棋;gem;gem鄧紫棋;gem邓紫棋
Jolin Tsai|Mandopop & CJK||蔡依林;jolin
Wang Leehom|Mandopop & CJK||王力宏;leehom wang
Mayday|Mandopop & CJK||五月天
Eason Chan|Mandopop & CJK||陳奕迅;陈奕迅
Teresa Teng|Mandopop & CJK||鄧麗君;邓丽君;テレサ・テン
Faye Wong|Mandopop & CJK||王菲
Hoshino Gen|K-Pop & J-Pop||星野源;gen hoshino
Aimer|K-Pop & J-Pop|S|
Natori|K-Pop & J-Pop|S|なとり
ずっと真夜中でいいのに。|K-Pop & J-Pop||zutomayo;ずっと真夜中でいいのに
Yorushika|K-Pop & J-Pop|S|ヨルシカ;n-buna
Yuuri|K-Pop & J-Pop|S|優里
back number|K-Pop & J-Pop||
Hikaru Utada|K-Pop & J-Pop||宇多田ヒカル
Official髭男dism|K-Pop & J-Pop||official hige dandism
Epik High|K-Pop & J-Pop||에픽하이
Dynamic Duo|K-Pop & J-Pop||다이나믹 듀오;dynamicduo
(G)I-DLE|K-Pop & J-Pop||여자아이들;여자 아이들;gidle;i-dle
Heize|K-Pop & J-Pop|S|헤이즈
Crush|K-Pop & J-Pop|S|크러쉬
AKMU|K-Pop & J-Pop|S|악뮤
Tiago Iorc|Latin & Brazilian||
Jorge & Mateus|Latin & Brazilian||
Marisa Monte|Latin & Brazilian||
Gusttavo Lima|Latin & Brazilian||
Anitta|Latin & Brazilian|S|
Ludmilla|Latin & Brazilian|S|
Pitty|Latin & Brazilian|S|
Marília Mendonça|Latin & Brazilian||
Tim Maia|Latin & Brazilian||
Cássia Eller|Latin & Brazilian||
Legião Urbana|Latin & Brazilian||
Os Paralamas do Sucesso|Latin & Brazilian||
Charlie Brown Jr.|Latin & Brazilian||
Seu Jorge|Latin & Brazilian||
Racionais MC's|Latin & Brazilian||racionais
Matuê|Latin & Brazilian|S|
Jão|Latin & Brazilian|S|
Zé Neto & Cristiano|Latin & Brazilian||ze neto e cristiano
Natiruts|Latin & Brazilian|S|
Vitor Kley|Latin & Brazilian||
Jesse & Joy|Latin & Brazilian||
Peter Fox|European Pop & Hip-Hop||pierre baigorry
Mark Forster|European Pop & Hip-Hop||
AnnenMayKantereit|European Pop & Hip-Hop||
Tim Bendzko|European Pop & Hip-Hop||
Helene Fischer|European Pop & Hip-Hop||
Silbermond|European Pop & Hip-Hop|S|
Clueso|European Pop & Hip-Hop|S|
Philipp Poisel|European Pop & Hip-Hop||
Andreas Bourani|European Pop & Hip-Hop||
Tech N9ne|Hip-Hop & Rap||
Twista|Hip-Hop & Rap|S|
5050|K-Pop & J-Pop||
Soda Stereo|Latin & Reggaeton||sodastereovevo
Juanes|Latin & Reggaeton||juanesvevo
Maná|Latin & Reggaeton||mana
Camilo|Latin & Reggaeton||camilovevo
Joyner Lucas|Hip-Hop & Rap||
Herbert Grönemeyer|European Pop & Hip-Hop||herbert gronemeyer
Salvador Sobral|Pop||
"""
}
