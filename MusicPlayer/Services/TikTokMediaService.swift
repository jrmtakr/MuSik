import Foundation
import ImageIO
import Observation
import SwiftUI
import UIKit

enum TikTokAssetKind: String, Codable, Hashable {
    case sticker
    case gif
}

struct TikTokMediaAsset: Identifiable, Hashable, Codable {
    let id: String
    let kind: TikTokAssetKind
    let title: String
    let urlString: String
    let sourceName: String
    let discoveredAt: TimeInterval

    var mediaURL: URL? {
        URL(string: urlString)
    }
}

private struct TikTokCatalogCacheFile: Codable {
    var stickers: [TikTokMediaAsset]
    var gifs: [TikTokMediaAsset]
    var lastRefreshedAt: TimeInterval
}

@MainActor
@Observable
final class TikTokMediaService {
    static let shared = TikTokMediaService()

    private static let desktopUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    private static let refreshIntervalSeconds: TimeInterval = 4 * 3600

    private var defaultStickers: [TikTokMediaAsset] = []
    private var defaultGifs: [TikTokMediaAsset] = []
    private var searchStickers: [TikTokMediaAsset] = []
    private var searchGifs: [TikTokMediaAsset] = []

    var defaultCatalogStickers: [TikTokMediaAsset] { defaultStickers }
    var defaultCatalogGifs: [TikTokMediaAsset] { defaultGifs }

    var stickers: [TikTokMediaAsset] {
        activeSearchQuery.isEmpty ? defaultStickers : searchStickers
    }
    var gifs: [TikTokMediaAsset] {
        activeSearchQuery.isEmpty ? defaultGifs : searchGifs
    }
    var isRefreshing: Bool = false
    var lastRefreshedAt: Date?
    var lastAddedCount: Int = 0
    var activeSearchQuery: String = ""
    var statusText: String?

    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    private var catalogFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("tiktok_media_catalog.json")
    }

    private init() {
        loadFromDiskOrSeed()
    }

    func refreshIfDue() {
        let now = Date()
        if let lastRefreshedAt,
           now.timeIntervalSince(lastRefreshedAt) < Self.refreshIntervalSeconds,
           !defaultStickers.isEmpty,
           !defaultGifs.isEmpty {
            return
        }
        refreshCatalog(query: "", force: false)
    }

    func clearSearch() {
        guard !activeSearchQuery.isEmpty || !searchStickers.isEmpty || !searchGifs.isEmpty else { return }
        if !activeSearchQuery.isEmpty {
            refreshTask?.cancel()
            isRefreshing = false
        }
        activeSearchQuery = ""
        searchStickers = []
        searchGifs = []
        statusText = nil
    }

    /// Runs a view-scoped search without mutating the shared singleton's `activeSearchQuery`,
    /// preventing search results in one sheet/composer from leaking into another view.
    func searchCatalog(query: String) async -> (stickers: [TikTokMediaAsset], gifs: [TikTokMediaAsset], statusText: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (defaultStickers, defaultGifs, statusText ?? "")
        }
        let fetched = await Self.fetchLiveFeeds(query: trimmed)
        let mergedStickers = Self.mergeUnique(incoming: fetched.stickers, existing: Self.seededStickers)
        let mergedGifs = Self.mergeUnique(incoming: fetched.gifs, existing: Self.seededGifs)
        let status: String
        if !fetched.stickers.isEmpty || !fetched.gifs.isEmpty {
            status = "Found \(fetched.stickers.count) stickers, \(fetched.gifs.count) GIFs"
        } else {
            status = "No results for \"\(trimmed)\""
        }
        return (mergedStickers, mergedGifs, status)
    }

    func refreshCatalog(query: String? = nil, force: Bool = true) {
        let trimmedQuery = (query ?? activeSearchQuery).trimmingCharacters(in: .whitespacesAndNewlines)
        activeSearchQuery = trimmedQuery

        if !force, isRefreshing { return }
        refreshTask?.cancel()
        isRefreshing = true
        lastAddedCount = 0

        refreshTask = Task {
            let fetched = await Self.fetchLiveFeeds(query: trimmedQuery)
            guard !Task.isCancelled else { return }

            if trimmedQuery.isEmpty {
                let mergedStickers = Self.mergeUnique(
                    incoming: fetched.stickers,
                    existing: defaultStickers
                )
                let mergedGifs = Self.mergeUnique(
                    incoming: fetched.gifs,
                    existing: defaultGifs
                )

                let existingIDs = Set(defaultStickers.map(\.id) + defaultGifs.map(\.id))
                let newDiscoveries = (fetched.stickers + fetched.gifs).filter { !existingIDs.contains($0.id) }.count

                defaultStickers = mergedStickers
                defaultGifs = mergedGifs
                lastAddedCount = newDiscoveries
                lastRefreshedAt = .now
                isRefreshing = false

                if newDiscoveries > 0 {
                    statusText = "Refreshed • +\(newDiscoveries) new"
                } else if !fetched.stickers.isEmpty || !fetched.gifs.isEmpty {
                    statusText = "Up to date • \(mergedStickers.count) stickers, \(mergedGifs.count) GIFs"
                } else {
                    statusText = "Showing cached Stickers & GIFs"
                }

                saveToDisk()
            } else {
                let mergedStickers = Self.mergeUnique(
                    incoming: fetched.stickers,
                    existing: Self.seededStickers
                )
                let mergedGifs = Self.mergeUnique(
                    incoming: fetched.gifs,
                    existing: Self.seededGifs
                )

                searchStickers = mergedStickers
                searchGifs = mergedGifs
                lastAddedCount = fetched.stickers.count + fetched.gifs.count
                isRefreshing = false

                if !fetched.stickers.isEmpty || !fetched.gifs.isEmpty {
                    statusText = "Found \(fetched.stickers.count) stickers, \(fetched.gifs.count) GIFs"
                } else {
                    statusText = "No results for \"\(trimmedQuery)\""
                }
            }
        }
    }

    // MARK: - Live TikTok Feed Scraping (Official @TikTok Channel + GIPHY + Tenor)

    nonisolated private static func fetchLiveFeeds(query: String) async -> (stickers: [TikTokMediaAsset], gifs: [TikTokMediaAsset]) {
        let slug = query
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))

        var targetTasks: [(urlString: String, defaultKind: TikTokAssetKind, source: String, parser: FeedSourceKind)] = []

        if slug.isEmpty {
            targetTasks = [
                ("https://giphy.com/tiktok", .sticker, "@TikTok Official", .giphyHTML),
                ("https://giphy.com/tiktok/stickers", .sticker, "@TikTok Official", .giphyHTML),
                ("https://giphy.com/search/tiktok-stickers", .sticker, "GIPHY TikTok", .giphyHTML),
                ("https://giphy.com/search/tiktok-gifs", .gif, "GIPHY TikTok", .giphyHTML),
                ("https://tenor.com/search/tiktok-gifs", .gif, "Tenor TikTok", .tenorHTML)
            ]
        } else {
            targetTasks = [
                ("https://giphy.com/search/\(slug)-stickers", .sticker, "GIPHY", .giphyHTML),
                ("https://giphy.com/search/\(slug)-gifs", .gif, "GIPHY", .giphyHTML),
                ("https://giphy.com/search/\(slug)", .gif, "GIPHY", .giphyHTML),
                ("https://tenor.com/search/\(slug)-gifs", .gif, "Tenor", .tenorHTML)
            ]
        }

        var allStickers: [TikTokMediaAsset] = []
        var allGifs: [TikTokMediaAsset] = []

        await withTaskGroup(of: (stickers: [TikTokMediaAsset], gifs: [TikTokMediaAsset]).self) { group in
            for spec in targetTasks {
                group.addTask {
                    guard let url = URL(string: spec.urlString) else { return ([], []) }
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 12
                    req.setValue(desktopUA, forHTTPHeaderField: "User-Agent")
                    req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

                    guard let (data, resp) = try? await URLSession.shared.data(for: req),
                          let http = resp as? HTTPURLResponse,
                          (200...299).contains(http.statusCode),
                          let html = String(data: data, encoding: .utf8) else {
                        return ([], [])
                    }

                    switch spec.parser {
                    case .giphyHTML:
                        return parseGiphyHTML(html, defaultKind: spec.defaultKind, sourceName: spec.source)
                    case .tenorHTML:
                        return ([], parseTenorHTML(html, sourceName: spec.source))
                    }
                }
            }

            for await batch in group {
                allStickers.append(contentsOf: batch.stickers)
                allGifs.append(contentsOf: batch.gifs)
            }
        }

        return (deduplicate(allStickers), deduplicate(allGifs))
    }

    private enum FeedSourceKind {
        case giphyHTML
        case tenorHTML
    }

    nonisolated private static func parseGiphyHTML(
        _ html: String,
        defaultKind: TikTokAssetKind,
        sourceName: String
    ) -> (stickers: [TikTokMediaAsset], gifs: [TikTokMediaAsset]) {
        var stickers: [TikTokMediaAsset] = []
        var gifs: [TikTokMediaAsset] = []
        let nowTS = Date().timeIntervalSince1970

        // 1. Parse structured anchor cards (<a href=".../stickers/..." data-giphy-id="ID" ...><img alt="TITLE">)
        if let anchorRegex = try? NSRegularExpression(
            pattern: #"<a\b[^>]*href="([^"]*giphy\.com/(stickers|gifs)/[^"]*)"[^>]*data-giphy-id="([A-Za-z0-9]+)"[^>]*>(.*?)</a>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) {
            let altRegex = try? NSRegularExpression(pattern: #"alt="([^"]*)""#, options: [.caseInsensitive])
            let nsHTML = html as NSString
            for m in anchorRegex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length)) {
                guard m.numberOfRanges >= 5 else { continue }
                let hrefType = nsHTML.substring(with: m.range(at: 2)).lowercased()
                let giphyID = nsHTML.substring(with: m.range(at: 3))
                let inner = nsHTML.substring(with: m.range(at: 4))
                var title = "TikTok \(hrefType == "stickers" ? "Sticker" : "GIF")"
                if let altRegex,
                   let altMatch = altRegex.firstMatch(in: inner, range: NSRange(location: 0, length: (inner as NSString).length)),
                   altMatch.numberOfRanges >= 2 {
                    let parsedTitle = (inner as NSString).substring(with: altMatch.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !parsedTitle.isEmpty {
                        title = parsedTitle
                    }
                }
                let kind: TikTokAssetKind = (hrefType == "stickers") ? .sticker : .gif
                let asset = TikTokMediaAsset(
                    id: "giphy_\(giphyID)",
                    kind: kind,
                    title: title,
                    urlString: "https://media0.giphy.com/media/\(giphyID)/200w.gif",
                    sourceName: sourceName,
                    discoveredAt: nowTS
                )
                if kind == .sticker { stickers.append(asset) } else { gifs.append(asset) }
            }
        }

        // 2. Also pick up remaining media URLs embedded in Next Flight scripts
        if let mediaRegex = try? NSRegularExpression(
            pattern: #"https://media[0-9]*\.giphy\.com/media/(?:(v1\.[^/"']+)/)?([A-Za-z0-9]{10,24})/(?:200w|giphy)\.gif"#,
            options: []
        ) {
            let nsHTML = html as NSString
            for m in mediaRegex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length)) {
                guard m.numberOfRanges >= 3 else { continue }
                let tokenPart = m.range(at: 1).location != NSNotFound ? nsHTML.substring(with: m.range(at: 1)) : ""
                let giphyID = nsHTML.substring(with: m.range(at: 2))
                // Base64 "ct=cw" encodes as Y3Q9cw inside GIPHY v1 paths for transparent stickers
                let kind: TikTokAssetKind = tokenPart.contains("Y3Q9cw") ? .sticker : defaultKind
                let asset = TikTokMediaAsset(
                    id: "giphy_\(giphyID)",
                    kind: kind,
                    title: kind == .sticker ? "TikTok Sticker" : "TikTok GIF",
                    urlString: "https://media0.giphy.com/media/\(giphyID)/200w.gif",
                    sourceName: sourceName,
                    discoveredAt: nowTS
                )
                if kind == .sticker { stickers.append(asset) } else { gifs.append(asset) }
            }
        }

        return (stickers, gifs)
    }

    nonisolated private static func parseTenorHTML(_ html: String, sourceName: String) -> [TikTokMediaAsset] {
        guard let regex = try? NSRegularExpression(
            pattern: #"https://media\.tenor\.com/([A-Za-z0-9_-]+)AAAAM/([A-Za-z0-9_-]+)\.gif"#,
            options: []
        ) else {
            return []
        }

        let nsHTML = html as NSString
        let nowTS = Date().timeIntervalSince1970
        var results: [TikTokMediaAsset] = []

        for m in regex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length)) {
            guard m.numberOfRanges >= 3 else { continue }
            let urlStr = nsHTML.substring(with: m.range(at: 0))
            let tenorID = nsHTML.substring(with: m.range(at: 1))
            let rawSlug = nsHTML.substring(with: m.range(at: 2))
                .replacingOccurrences(of: "-", with: " ")
                .capitalized
            results.append(
                TikTokMediaAsset(
                    id: "tenor_\(tenorID)",
                    kind: .gif,
                    title: rawSlug.isEmpty ? "TikTok Reaction" : rawSlug,
                    urlString: urlStr,
                    sourceName: sourceName,
                    discoveredAt: nowTS
                )
            )
        }
        return Array(deduplicate(results).prefix(30))
    }

    nonisolated private static func deduplicate(_ list: [TikTokMediaAsset]) -> [TikTokMediaAsset] {
        var seen: Set<String> = []
        var out: [TikTokMediaAsset] = []
        for item in list {
            if seen.insert(item.id).inserted {
                out.append(item)
            }
        }
        return out
    }

    nonisolated private static func mergeUnique(incoming: [TikTokMediaAsset], existing: [TikTokMediaAsset]) -> [TikTokMediaAsset] {
        var seen: Set<String> = []
        var merged: [TikTokMediaAsset] = []
        for item in incoming + existing {
            if seen.insert(item.id).inserted {
                merged.append(item)
            }
        }
        return Array(merged.prefix(60))
    }

    // MARK: - Persistence & Instant Seed

    private func loadFromDiskOrSeed() {
        if let data = try? Data(contentsOf: catalogFileURL),
           let decoded = try? JSONDecoder().decode(TikTokCatalogCacheFile.self, from: data),
           (!decoded.stickers.isEmpty || !decoded.gifs.isEmpty) {
            defaultStickers = decoded.stickers
            defaultGifs = decoded.gifs
            lastRefreshedAt = Date(timeIntervalSince1970: decoded.lastRefreshedAt)
            return
        }
        defaultStickers = Self.seededStickers
        defaultGifs = Self.seededGifs
    }

    private func saveToDisk() {
        let payload = TikTokCatalogCacheFile(
            stickers: defaultStickers,
            gifs: defaultGifs,
            lastRefreshedAt: (lastRefreshedAt ?? .now).timeIntervalSince1970
        )
        let url = catalogFileURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(payload) {
                try? data.write(to: url, options: [.atomic])
            }
        }
    }

    private static let seededStickers: [TikTokMediaAsset] = [
        TikTokMediaAsset(id: "giphy_YkXIgPhR444jKUxbdl", kind: .sticker, title: "Arizona Baddie by TikTok", urlString: "https://media0.giphy.com/media/YkXIgPhR444jKUxbdl/200w.gif", sourceName: "@TikTok Official", discoveredAt: 0),
        TikTokMediaAsset(id: "giphy_elmOKf1oDu0H8RXYiP", kind: .sticker, title: "Thank You by TikTok", urlString: "https://media0.giphy.com/media/elmOKf1oDu0H8RXYiP/200w.gif", sourceName: "@TikTok Official", discoveredAt: 0),
        TikTokMediaAsset(id: "giphy_bGI74WsJNKkGc1zBcr", kind: .sticker, title: "Summer Sunglasses by TikTok", urlString: "https://media0.giphy.com/media/bGI74WsJNKkGc1zBcr/200w.gif", sourceName: "@TikTok Official", discoveredAt: 0),
        TikTokMediaAsset(id: "giphy_grpz5guG22hDKQPR3Z", kind: .sticker, title: "Singer by TikTok", urlString: "https://media0.giphy.com/media/grpz5guG22hDKQPR3Z/200w.gif", sourceName: "@TikTok Official", discoveredAt: 0),
        TikTokMediaAsset(id: "giphy_9pNOI8kvFQjLVzZyVc", kind: .sticker, title: "Spanish Chile by TikTok", urlString: "https://media0.giphy.com/media/9pNOI8kvFQjLVzZyVc/200w.gif", sourceName: "@TikTok Official", discoveredAt: 0),
        TikTokMediaAsset(id: "giphy_qZFMpMWTZMzIroHc69", kind: .sticker, title: "Free To Be Rainbow by TikTok", urlString: "https://media0.giphy.com/media/qZFMpMWTZMzIroHc69/200w.gif", sourceName: "@TikTok Official", discoveredAt: 0),
        TikTokMediaAsset(id: "giphy_l7ebWVz4mINbriGuCe", kind: .sticker, title: "TikTok Spark Sticker", urlString: "https://media0.giphy.com/media/l7ebWVz4mINbriGuCe/200w.gif", sourceName: "GIPHY TikTok", discoveredAt: 0),
        TikTokMediaAsset(id: "giphy_2xDatoOo8UIFOqRlOw", kind: .sticker, title: "Game On by TikTok", urlString: "https://media0.giphy.com/media/2xDatoOo8UIFOqRlOw/200w.gif", sourceName: "@TikTok Official", discoveredAt: 0)
    ]

    private static let seededGifs: [TikTokMediaAsset] = [
        TikTokMediaAsset(id: "giphy_LzpTazDmfT9IvGTZOf", kind: .gif, title: "TikTok Vibe Reaction", urlString: "https://media0.giphy.com/media/LzpTazDmfT9IvGTZOf/200w.gif", sourceName: "GIPHY TikTok", discoveredAt: 0),
        TikTokMediaAsset(id: "giphy_jS2pgTIhhTuAqneaF0", kind: .gif, title: "TikTok Dance Mood", urlString: "https://media0.giphy.com/media/jS2pgTIhhTuAqneaF0/200w.gif", sourceName: "GIPHY TikTok", discoveredAt: 0),
        TikTokMediaAsset(id: "giphy_sZrIqPw81LHEyCyn2q", kind: .gif, title: "TikTok Hype Moment", urlString: "https://media0.giphy.com/media/sZrIqPw81LHEyCyn2q/200w.gif", sourceName: "GIPHY TikTok", discoveredAt: 0),
        TikTokMediaAsset(id: "giphy_43wR1f8QU9KApWKjYt", kind: .gif, title: "Please / Pleading Reaction", urlString: "https://media0.giphy.com/media/43wR1f8QU9KApWKjYt/200w.gif", sourceName: "GIPHY TikTok", discoveredAt: 0),
        TikTokMediaAsset(id: "tenor_jm1-sKpAykQ", kind: .gif, title: "Bruh Really", urlString: "https://media.tenor.com/jm1-sKpAykQAAAAM/bruh-really.gif", sourceName: "Tenor TikTok", discoveredAt: 0),
        TikTokMediaAsset(id: "tenor_Y_LH4fKgpqA", kind: .gif, title: "TikTok Dance Meme", urlString: "https://media.tenor.com/Y_LH4fKgpqAAAAAM/tiktok-meme-tiktok.gif", sourceName: "Tenor TikTok", discoveredAt: 0)
    ]

    static var fallbackGifURLs: [URL] {
        seededGifs.compactMap(\.mediaURL)
    }

    func randomGifURL(excluding previousURL: URL? = nil) -> URL? {
        let candidates = (defaultGifs.isEmpty ? Self.seededGifs : defaultGifs).compactMap(\.mediaURL)
        guard !candidates.isEmpty else { return nil }
        if candidates.count > 1, let previousURL {
            let filtered = candidates.filter { $0 != previousURL }
            if let pick = filtered.randomElement() { return pick }
        }
        return candidates.randomElement()
    }
}

// MARK: - Native 60fps Animated GIF/WebP Disk + Memory Cache View

private final class AnimatedImageCache: @unchecked Sendable {
    static let shared = AnimatedImageCache()
    private static let maxDiskBytes: Int = 60 * 1024 * 1024
    private static let maxPixelSize: Int = 280
    private static let maxFrames: Int = 36

    let memory: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 24
        cache.totalCostLimit = 40 * 1024 * 1024
        return cache
    }()

    private let inFlightLock = NSLock()
    private var inFlightTasks: [String: Task<UIImage?, Never>] = [:]

    private init() {}

    func cachedImage(for url: URL) -> UIImage? {
        memory.object(forKey: url.absoluteString as NSString)
    }

    func loadImage(for url: URL) async -> UIImage? {
        let key = url.absoluteString
        let nsKey = key as NSString
        if let cached = memory.object(forKey: nsKey) {
            return cached
        }

        let task: Task<UIImage?, Never>
        inFlightLock.lock()
        if let existing = inFlightTasks[key] {
            task = existing
            inFlightLock.unlock()
        } else {
            let newTask = Task.detached(priority: .userInitiated) { [weak self] () -> UIImage? in
                guard let self else { return nil }
                defer {
                    self.inFlightLock.lock()
                    self.inFlightTasks.removeValue(forKey: key)
                    self.inFlightLock.unlock()
                }

                let diskURL = self.diskFileURL(for: key)
                if let diskData = try? Data(contentsOf: diskURL),
                   let decoded = self.decodeAnimatedImage(from: diskData) {
                    let cost = self.bitmapCost(of: decoded)
                    self.memory.setObject(decoded, forKey: nsKey, cost: cost)
                    return decoded
                }

                var req = URLRequest(url: url)
                req.timeoutInterval = 12
                req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X)", forHTTPHeaderField: "User-Agent")
                guard let (data, resp) = try? await URLSession.shared.data(for: req),
                      let http = resp as? HTTPURLResponse,
                      (200...299).contains(http.statusCode) else {
                    return nil
                }

                Task.detached(priority: .utility) { [weak self] in
                    self?.storeOnDisk(data, at: diskURL)
                }

                guard let decoded = self.decodeAnimatedImage(from: data) else { return nil }
                let cost = self.bitmapCost(of: decoded)
                self.memory.setObject(decoded, forKey: nsKey, cost: cost)
                return decoded
            }
            inFlightTasks[key] = newTask
            task = newTask
            inFlightLock.unlock()
        }

        return await task.value
    }

    private var diskDir: URL {
        let base = (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("TikTokAnimatedMedia", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    func diskFileURL(for urlString: String) -> URL {
        let safe = urlString
            .replacingOccurrences(of: "[^a-zA-Z0-9]", with: "_", options: .regularExpression)
        return diskDir.appendingPathComponent(String(safe.suffix(80)) + ".dat")
    }

    func bitmapCost(of image: UIImage) -> Int {
        if let frames = image.images, !frames.isEmpty {
            return frames.reduce(0) { sum, frame in
                if let cg = frame.cgImage {
                    return sum + cg.bytesPerRow * cg.height
                }
                let w = Int(frame.size.width * frame.scale)
                let h = Int(frame.size.height * frame.scale)
                return sum + max(1, w * h * 4)
            }
        }
        if let cg = image.cgImage {
            return cg.bytesPerRow * cg.height
        }
        let w = Int(image.size.width * image.scale)
        let h = Int(image.size.height * image.scale)
        return max(1, w * h * 4)
    }

    func storeOnDisk(_ data: Data, at url: URL) {
        try? data.write(to: url, options: [.atomic])
        trimDiskCacheIfNeeded()
    }

    private func trimDiskCacheIfNeeded() {
        let fm = FileManager.default
        let dir = diskDir
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: .skipsHiddenFiles) else {
            return
        }
        var entries: [(url: URL, size: Int, modified: Date)] = []
        var totalBytes = 0
        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            let size = vals.fileSize ?? 0
            totalBytes += size
            entries.append((url, size, vals.contentModificationDate ?? .distantPast))
        }
        guard totalBytes > Self.maxDiskBytes else { return }
        entries.sort { $0.modified < $1.modified }
        for entry in entries {
            guard totalBytes > Self.maxDiskBytes else { break }
            try? fm.removeItem(at: entry.url)
            totalBytes -= entry.size
        }
    }

    func decodeAnimatedImage(from data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]

        if count == 1 {
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            return UIImage(cgImage: cg)
        }

        let strideStep = max(1, Int(ceil(Double(count) / Double(Self.maxFrames))))
        var frames: [UIImage] = []
        frames.reserveCapacity(min(count, Self.maxFrames))
        var totalDuration: Double = 0
        for idx in 0..<count {
            let delay = frameDelay(source: source, index: idx)
            totalDuration += delay
            guard idx % strideStep == 0 else { continue }
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, idx, thumbOptions as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, idx, nil) else { continue }
            frames.append(UIImage(cgImage: cg))
        }
        guard !frames.isEmpty else { return nil }
        return UIImage.animatedImage(with: frames, duration: max(0.3, totalDuration))
    }

    private func frameDelay(source: CGImageSource, index: Int) -> Double {
        let defaultDelay = 0.08
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return defaultDelay
        }
        if let gifDict = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            let val = (gifDict[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                ?? (gifDict[kCGImagePropertyGIFDelayTime] as? Double)
            if let val, val > 0.015 { return val }
        }
        if let webpDict = props[kCGImagePropertyWebPDictionary] as? [CFString: Any] {
            let val = (webpDict[kCGImagePropertyWebPUnclampedDelayTime] as? Double)
                ?? (webpDict[kCGImagePropertyWebPDelayTime] as? Double)
            if let val, val > 0.015 { return val }
        }
        return defaultDelay
    }
}

struct AnimatedTikTokImageView: View {
    let url: URL
    var contentMode: UIView.ContentMode = .scaleAspectFit

    @State private var animatedImage: UIImage?
    @State private var loadFailed = false

    var body: some View {
        let displayImage = animatedImage ?? AnimatedImageCache.shared.cachedImage(for: url)
        Group {
            if let displayImage {
                UIKitAnimatedImageRepresentable(image: displayImage, contentMode: contentMode)
            } else if loadFailed {
                GeometryReader { geo in
                    Group {
                        if geo.size.height < 48 {
                            Image(systemName: "photo")
                                .font(.system(size: max(10, min(geo.size.height * 0.55, 16)), weight: .semibold))
                                .foregroundStyle(.secondary)
                        } else {
                            VStack(spacing: 6) {
                                Image(systemName: "music.note.tv.fill")
                                    .font(.system(size: 28, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Text("GIF")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.secondary.opacity(0.12))
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .tint(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url.absoluteString) {
            await loadIfNeeded()
        }
    }

    private func loadIfNeeded() async {
        if let cached = AnimatedImageCache.shared.cachedImage(for: url) {
            animatedImage = cached
            loadFailed = false
            return
        }

        animatedImage = nil
        loadFailed = false

        guard !Task.isCancelled else { return }
        if let img = await AnimatedImageCache.shared.loadImage(for: url) {
            guard !Task.isCancelled else { return }
            animatedImage = img
            return
        }
        guard !Task.isCancelled else { return }
        loadFailed = true
    }
}

private struct UIKitAnimatedImageRepresentable: UIViewRepresentable {
    let image: UIImage
    let contentMode: UIView.ContentMode

    func makeUIView(context: Context) -> UIImageView {
        let iv = UIImageView()
        iv.clipsToBounds = true
        iv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        iv.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        iv.contentMode = contentMode
        iv.image = image
        return iv
    }

    func updateUIView(_ uiView: UIImageView, context: Context) {
        uiView.contentMode = contentMode
        if uiView.image !== image {
            uiView.image = image
        }
    }
}
