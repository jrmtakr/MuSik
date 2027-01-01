import AVFoundation
import CommonCrypto
import Foundation
import Observation
import UIKit

final class MediaInterceptURLProtocol: URLProtocol, URLSessionDataDelegate {
    private static let handledKey = "MusicPlayerURLProtocolHandled"
    private var dataTask: URLSessionDataTask?
    private var receivedData = Data()
    private var currentResponse: URLResponse?
    private var overflowedCacheLimit = false

    static let sharedCache = URLCache(
        memoryCapacity: 48 * 1024 * 1024,
        diskCapacity: 512 * 1024 * 1024,
        diskPath: "MusicPlayerMediaURLCache"
    )

    private static let interceptExtensions: Set<String> = [
        "mp4", "mov", "m4v", "m3u8", "ts", "mkv", "avi", "webm", "flv", "wmv",
        "mp3", "m4a", "wav", "aac", "flac", "ogg", "opus", "wma"
    ]

    private lazy var internalSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = Self.sharedCache
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    override class func canInit(with request: URLRequest) -> Bool {
        guard URLProtocol.property(forKey: handledKey, in: request) == nil,
              let scheme = request.url?.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return false
        }
        let ext = request.url?.pathExtension.lowercased() ?? ""
        return interceptExtensions.contains(ext)
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let cached = Self.sharedCache.cachedResponse(for: request) {
            client?.urlProtocol(self, didReceive: cached.response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: cached.data)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        guard let mutable = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else { return }
        URLProtocol.setProperty(true, forKey: Self.handledKey, in: mutable)
        dataTask = internalSession.dataTask(with: mutable as URLRequest)
        dataTask?.resume()
    }

    override func stopLoading() {
        dataTask?.cancel()
        dataTask = nil
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        currentResponse = response
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if !overflowedCacheLimit && receivedData.count + data.count <= 32 * 1024 * 1024 {
            receivedData.append(data)
        } else {
            overflowedCacheLimit = true
            receivedData.removeAll(keepingCapacity: false)
        }
        client?.urlProtocol(self, didLoad: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        if !overflowedCacheLimit,
           let httpResp = currentResponse as? HTTPURLResponse,
           httpResp.statusCode == 200,
           !receivedData.isEmpty,
           receivedData.count <= 32 * 1024 * 1024 {
            let mime = httpResp.mimeType?.lowercased() ?? ""
            let badMime = mime.contains("html") || mime.contains("json") || mime.contains("xml") || mime.contains("yt-ump") || mime.contains("sabr")
            let expectedLen = httpResp.expectedContentLength
            let lengthMatches = expectedLen <= 0 || Int64(receivedData.count) == expectedLen
            if !badMime && lengthMatches && !WebMediaDownloader.isInvalidMediaPayloadHeader(receivedData) {
                let cached = CachedURLResponse(response: httpResp, data: receivedData)
                Self.sharedCache.storeCachedResponse(cached, for: request)
            }
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

struct CompletedCacheEvent: Equatable {
    let eventID: UUID
    let item: MediaItem
    let sourceURL: URL

    static func == (lhs: CompletedCacheEvent, rhs: CompletedCacheEvent) -> Bool {
        lhs.eventID == rhs.eventID
    }
}

struct FailedCacheEvent: Equatable {
    let eventID: UUID
    let sourceURL: URL?
    let message: String

    static func == (lhs: FailedCacheEvent, rhs: FailedCacheEvent) -> Bool {
        lhs.eventID == rhs.eventID
    }
}

@MainActor
@Observable
final class WebMediaDownloader {
    private(set) var activeDownloads: [BrowserDownloadItem] = [] {
        didSet {
            if oldValue.isEmpty != activeDownloads.isEmpty {
                handlePendingWorkChanged()
            }
        }
    }
    private(set) var isResolvingFallback: Bool = false {
        didSet { handlePendingWorkChanged() }
    }
    private(set) var pendingFinalizationCount: Int = 0 {
        didSet { handlePendingWorkChanged() }
    }
    private(set) var isResolvingURL: Bool = false {
        didSet { handlePendingWorkChanged() }
    }
    private(set) var isResolvingBrowserStream: Bool = false {
        didSet { handlePendingWorkChanged() }
    }
    var isFinalizingDownload: Bool { pendingFinalizationCount > 0 }
    var hasPendingWork: Bool {
        !activeDownloads.isEmpty || isResolvingFallback || isFinalizingDownload || isResolvingURL || isResolvingBrowserStream
    }
    private func handlePendingWorkChanged() {
        BackgroundWorkCoordinator.shared.refreshBackgroundState()
        let active = hasPendingWork
        SongIdentificationService.setDownloaderActive(active)
        if !active {
            SongIdentificationService.shared.notifyImportStateChanged()
        }
    }
    var lastCompletedMediaItem: MediaItem?
    var lastCompletedCacheEvent: CompletedCacheEvent?
    var lastFailedCacheEvent: FailedCacheEvent?

    func setResolvingBrowserStream(_ resolving: Bool) {
        if isResolvingBrowserStream != resolving {
            isResolvingBrowserStream = resolving
        }
    }

    private func beginFinalization() {
        pendingFinalizationCount += 1
    }

    private func endFinalization() {
        if pendingFinalizationCount > 0 {
            pendingFinalizationCount -= 1
        }
    }

    private struct YouTubeFallbackContext {
        let videoID: String
        let title: String?
        let author: String?
        let durationSeconds: Double?
        let allowAlternateFallback: Bool
        var isVerifiedCatalogMetadata: Bool = false
        var didTryAlternate: Bool = false
        var didRetryAlternateClients: Bool = false
        var didRetryBrowserResolver: Bool = false
        var attemptedURLs: Set<String> = []
        /// Song name lookup still running while the audio downloads; read just before the file is saved.
        var nameTask: Task<SongIdentificationService.ResolvedYouTubeName, Never>?
    }

    struct ImportNames: Equatable {
        let title: String?
        let artist: String?
        let uploader: String?
        let releaseTags: [String]?
    }

    /// The names to save a finished download under: the looked-up ones when a lookup was started, else the given ones.
    nonisolated static func importNames(
        from nameTask: Task<SongIdentificationService.ResolvedYouTubeName, Never>?,
        otherwise given: ImportNames
    ) async -> ImportNames {
        guard let nameTask else { return given }
        let name = await nameTask.value
        return ImportNames(
            title: name.title.isEmpty ? given.title : name.title,
            artist: name.artist,
            uploader: name.uploader,
            releaseTags: name.smallLabels.isEmpty ? nil : name.smallLabels
        )
    }

    @ObservationIgnored private var taskToDownloadID: [Int: UUID] = [:]
    @ObservationIgnored private var downloadMeta: [UUID: DownloadMeta] = [:]
    @ObservationIgnored private var activeURLTasks: [UUID: URLSessionTask] = [:]
    @ObservationIgnored private var activeAsyncTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var youtubeFallbackContextByURL: [URL: YouTubeFallbackContext] = [:]
    @ObservationIgnored private var activeVideoIDByDownloadID: [UUID: String] = [:]
    @ObservationIgnored private var activeTrackKeyByDownloadID: [UUID: String] = [:]

    func isDownloadAlreadyActive(url: URL, videoID: String? = nil, title: String? = nil) -> Bool {
        let cleanURL = cleanedStreamURLIfRangeFragment(url)
        if activeDownloads.contains(where: { $0.sourceURL == url || $0.sourceURL == cleanURL }) {
            return true
        }
        if let vid = videoID?.trimmingCharacters(in: .whitespacesAndNewlines), !vid.isEmpty,
           activeVideoIDByDownloadID.values.contains(vid) {
            return true
        }
        if let title, !title.isEmpty {
            let trackKey = ArtistDatabase.normalizeLookupKey(title)
            if trackKey.count >= 3, activeTrackKeyByDownloadID.values.contains(trackKey) {
                return true
            }
        }
        return false
    }

    private func registerActiveDownloadTracking(id: UUID, videoID: String?, title: String?) {
        if let vid = videoID?.trimmingCharacters(in: .whitespacesAndNewlines), !vid.isEmpty {
            activeVideoIDByDownloadID[id] = vid
        }
        if let title, !title.isEmpty {
            let trackKey = ArtistDatabase.normalizeLookupKey(title)
            if trackKey.count >= 3 {
                activeTrackKeyByDownloadID[id] = trackKey
            }
        }
    }

    private func clearActiveDownloadTracking(id: UUID) {
        activeVideoIDByDownloadID.removeValue(forKey: id)
        activeTrackKeyByDownloadID.removeValue(forKey: id)
    }

    @ObservationIgnored private lazy var delegateProxy = DownloadDelegateProxy(owner: self)

    @ObservationIgnored lazy var browserSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.httpShouldSetCookies = true
        return URLSession(configuration: config, delegate: delegateProxy, delegateQueue: nil)
    }()

    nonisolated static func makeCookieIsolatedSessionConfiguration(
        timeoutRequest: TimeInterval,
        timeoutResource: TimeInterval,
        maxConnections: Int,
        waitsForConnectivity: Bool = true,
        backgroundNetwork: Bool = false
    ) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.waitsForConnectivity = waitsForConnectivity
        config.timeoutIntervalForRequest = timeoutRequest
        config.timeoutIntervalForResource = timeoutResource
        config.httpMaximumConnectionsPerHost = maxConnections
        if backgroundNetwork {
            config.networkServiceType = .background
        }
        return config
    }

    /// The same session the first request of every download uses, so follow-up requests (more pieces, HLS playlists
    /// and segments) go out on the already-open connection instead of paying for a second DNS + TCP + TLS setup.
    @ObservationIgnored private var ephemeralDataSession: URLSession { Self.streamingProbeSession }

    nonisolated private static let streamingProbeRelay = StreamingTempMultiplexer()
    nonisolated static let streamingProbeSession: URLSession = {
        let config = makeCookieIsolatedSessionConfiguration(
            timeoutRequest: 25,
            timeoutResource: 900,
            maxConnections: WebMediaDownloader.piecesAtOnce * 2
        )
        return URLSession(configuration: config, delegate: streamingProbeRelay, delegateQueue: nil)
    }()

    nonisolated static let downloadPieceBytes: Int64 = 1_048_576
    nonisolated static let piecesAtOnce = 6
    /// Song segments fetched at once on the first, quick pass. Audio segments are tiny, so the time goes on round
    /// trips; anything refused is fetched again at the older, gentler pace of `piecesAtOnce`.
    nonisolated static let audioSegmentsAtOnce = 12
    /// Largest single request made to googlevideo. A whole song fits in one, so it needs one round trip instead of
    /// five or more. Kept under 10 MiB, the request size yt-dlp stays within because YouTube slows larger ones.
    nonisolated static let wholeSongPieceBytes: Int64 = 8 * 1_048_576

    nonisolated static let hlsBackgroundSessionIdentifier = "com.personal.musicplayer.hls.bg"
    @ObservationIgnored private var backgroundHLSEventsCompletionHandler: (() -> Void)?

    @ObservationIgnored private lazy var hlsSession: AVAssetDownloadURLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.hlsBackgroundSessionIdentifier)
        config.urlCache = MediaInterceptURLProtocol.sharedCache
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        return AVAssetDownloadURLSession(configuration: config, assetDownloadDelegate: delegateProxy, delegateQueue: nil)
    }()

    func handleBackgroundHLSEvents(completionHandler: @escaping () -> Void) {
        backgroundHLSEventsCompletionHandler = completionHandler
        _ = hlsSession
    }

    fileprivate func handleBackgroundHLSSessionFinishedAllEvents() {
        let handler = backgroundHLSEventsCompletionHandler
        backgroundHLSEventsCompletionHandler = nil
        handler?()
    }

    nonisolated static let browserUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    private struct DownloadMeta {
        let title: String
        let artist: String?
        let sourceURL: URL
        let knownDurationSeconds: Double?
        let maxDurationSeconds: Double?
        let maxDurationMinutes: Int
        let isHLS: Bool
        let destinationFolder: String
        let fallbackStreams: [DetectedBrowserMedia]
        let userAgent: String
        let hadRefererOrCookie: Bool
        let didRetryHeaderless: Bool
        let isVerifiedCatalogMetadata: Bool
    }

    private struct ParsedHLSMedia {
        struct Segment {
            let url: URL
            let duration: Double
            let sequence: Int
            let keyMethod: String?
            let keyURI: URL?
            let ivData: Data?
            let byteRangeLength: Int64?
            let byteRangeOffset: Int64?
        }

        let isMaster: Bool
        let variants: [HLSQualityVariant]
        let audioGroupURLs: [String: URL]
        let mapURL: URL?
        let mapByteRangeLength: Int64?
        let mapByteRangeOffset: Int64?
        let segments: [Segment]
        let totalDuration: Double
        let hasUnsupportedEncryption: Bool
        let isLiveWithoutEndList: Bool
    }

    static let shared = WebMediaDownloader()

    init() {}

    // MARK: - Public API

    func fetchHLSVariants(for url: URL, headers: [String: String]? = nil) async -> [HLSQualityVariant] {
        var merged = enrichedHeaders(headers, for: url)

        if let text = await fetchText(from: url, headers: merged) {
            let parsed = parseM3U8(text: text, baseURL: url)
            if parsed.isMaster && !parsed.variants.isEmpty {
                var list = [HLSQualityVariant(id: "auto", label: "Auto (Best Available)", width: 0, height: 0, peakBitrate: 0, variantURL: nil)]
                list.append(contentsOf: parsed.variants)
                return list
            }
        }

        merged["User-Agent"] = merged["User-Agent"] ?? Self.browserUserAgent
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": merged])
        var list = [HLSQualityVariant(id: "auto", label: "Auto (Best Available)", width: 0, height: 0, peakBitrate: 0, variantURL: nil)]
        guard let variants = try? await asset.load(.variants) else { return list }

        var seen = Set<String>()
        for (idx, variant) in variants.enumerated() {
            let bitrate = variant.peakBitRate ?? variant.averageBitRate ?? 0
            let size = variant.videoAttributes?.presentationSize ?? .zero
            let width = Int(size.width)
            let height = Int(size.height)
            let mbps = bitrate > 0 ? String(format: "%.1f Mbps", bitrate / 1_000_000.0) : ""
            let res = height > 0 ? "\(height)p" : "Quality \(idx + 1)"
            let label = mbps.isEmpty ? res : "\(res) • \(mbps)"
            let key = "\(width)x\(height)-\(Int(bitrate))"
            if seen.insert(key).inserted {
                list.append(
                    HLSQualityVariant(
                        id: "v\(idx)",
                        label: label,
                        width: width,
                        height: height,
                        peakBitrate: bitrate,
                        variantURL: nil
                    )
                )
            }
        }
        return list
    }

    /// Selects the fastest audio-only stream when `preferAudioOnly` is active (e.g. `CacheAudioOnlyMode.always`
    /// or `.onCellular` while on 5G/LTE), avoiding huge video downloads and FFmpeg muxing.
    nonisolated static func preferredStreamForCaching(
        primary: DetectedBrowserMedia,
        fallbacks: [DetectedBrowserMedia],
        preferAudioOnly: Bool
    ) -> (media: DetectedBrowserMedia, fallbacks: [DetectedBrowserMedia], audioOnly: Bool) {
        guard preferAudioOnly else {
            return (primary, fallbacks, primary.isAudio)
        }
        if primary.isAudio {
            return (primary, fallbacks, true)
        }
        if let audioFallbackIdx = fallbacks.firstIndex(where: { $0.isAudio }) {
            let chosen = fallbacks[audioFallbackIdx]
            var remaining = fallbacks
            remaining.remove(at: audioFallbackIdx)
            remaining.append(primary)
            return (chosen, remaining, true)
        }
        if let pairedAudio = primary.pairedAudioURL {
            let audioMedia = DetectedBrowserMedia(
                url: pairedAudio,
                pairedAudioURL: nil,
                isHLS: false,
                isAudio: true,
                title: primary.title,
                author: primary.author,
                uploader: primary.uploader,
                releaseTags: primary.releaseTags,
                qualityLabel: "Audio Only",
                referer: primary.referer,
                customHeaders: primary.customHeaders,
                durationSeconds: primary.durationSeconds,
                isActivelyPlaying: primary.isActivelyPlaying
            )
            return (audioMedia, [primary] + fallbacks, true)
        }
        return (primary, fallbacks, true)
    }

    func cacheMediaStream(
        _ media: DetectedBrowserMedia,
        fallbackStreams: [DetectedBrowserMedia] = [],
        maxDurationMinutes: Int = 0,
        destinationFolder: String = "",
        youTubeVideoID: String? = nil,
        allowAlternateFallback: Bool = false,
        isFallbackAttempt: Bool = false,
        isVerifiedCatalogMetadata: Bool = false,
        nameTask: Task<SongIdentificationService.ResolvedYouTubeName, Never>? = nil
    ) {
        let preferAudioOnly = AppSettings.shouldCacheAudioOnly(isOnCellular: NetworkStatus.shared.isOnCellular)
        let resolvedChoice = Self.preferredStreamForCaching(
            primary: media,
            fallbacks: fallbackStreams,
            preferAudioOnly: preferAudioOnly
        )
        let media = resolvedChoice.media
        let fallbackStreams = resolvedChoice.fallbacks
        let useAudioOnly = resolvedChoice.audioOnly

        let cleanMainURL = cleanedStreamURLIfRangeFragment(media.url)
        let extractedID = youTubeVideoID
            ?? media.referer.flatMap(URL.init(string:)).flatMap { YouTubeStreamResolver.extractVideoID(from: $0) }
        if !isFallbackAttempt && isDownloadAlreadyActive(url: media.url, videoID: extractedID, title: media.title) {
            return
        }
        if let vid = extractedID, !vid.isEmpty {
            var ctx = youtubeFallbackContextByURL[media.url]
                ?? youtubeFallbackContextByURL[cleanMainURL]
                ?? YouTubeFallbackContext(
                    videoID: vid,
                    title: media.title,
                    author: media.author,
                    durationSeconds: media.durationSeconds,
                    allowAlternateFallback: allowAlternateFallback,
                    isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
                )
            if isVerifiedCatalogMetadata {
                ctx.isVerifiedCatalogMetadata = true
            }
            if let nameTask {
                ctx.nameTask = nameTask
            }
            ctx.attemptedURLs.insert(media.url.absoluteString)
            ctx.attemptedURLs.insert(cleanMainURL.absoluteString)
            youtubeFallbackContextByURL[media.url] = ctx
            youtubeFallbackContextByURL[cleanMainURL] = ctx
        }
        var reqHeaders = media.customHeaders ?? [:]
        let isNativeGoogleClient = reqHeaders["User-Agent"]?.hasPrefix("com.google.") ?? false
        if !isNativeGoogleClient, let ref = media.referer, !ref.isEmpty, reqHeaders["Referer"] == nil {
            reqHeaders["Referer"] = ref
        }
        let explicitPageURL = media.referer.flatMap(URL.init(string:))
        if media.isHLS {
            startHLSDownload(
                from: media.url,
                title: media.title,
                artist: media.author,
                uploaderName: media.uploader,
                releaseTags: media.releaseTags,
                headers: reqHeaders,
                knownDurationSeconds: media.durationSeconds,
                maxDurationMinutes: maxDurationMinutes,
                destinationFolder: destinationFolder,
                fallbackStreams: fallbackStreams,
                audioOnly: useAudioOnly,
                isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
            )
        } else if let pairedAudio = media.pairedAudioURL {
            downloadMuxedVideoAndAudio(
                videoURL: media.url,
                audioURL: pairedAudio,
                title: media.title,
                artist: media.author,
                uploaderName: media.uploader,
                releaseTags: media.releaseTags,
                headers: reqHeaders,
                knownDurationSeconds: media.durationSeconds,
                maxDurationMinutes: maxDurationMinutes,
                destinationFolder: destinationFolder,
                fallbackStreams: fallbackStreams,
                pageURL: explicitPageURL,
                isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
            )
        } else {
            downloadDirectMedia(
                from: media.url,
                title: media.title,
                artist: media.author,
                uploaderName: media.uploader,
                releaseTags: media.releaseTags,
                headers: reqHeaders,
                knownDurationSeconds: media.durationSeconds,
                maxDurationMinutes: maxDurationMinutes,
                destinationFolder: destinationFolder,
                fallbackStreams: fallbackStreams,
                pageURL: explicitPageURL,
                isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
            )
        }
    }

    func startHLSDownload(
        from url: URL,
        selectedVariantURL: URL? = nil,
        title: String? = nil,
        artist: String? = nil,
        uploaderName: String? = nil,
        releaseTags: [String]? = nil,
        minimumBitrate: Double? = nil,
        headers: [String: String]? = nil,
        knownDurationSeconds: Double? = nil,
        maxDurationMinutes: Int = 0,
        destinationFolder: String = "",
        fallbackStreams: [DetectedBrowserMedia] = [],
        audioOnly: Bool = false,
        isVerifiedCatalogMetadata: Bool = false
    ) {
        let targetURL = selectedVariantURL ?? url
        guard !activeDownloads.contains(where: { $0.sourceURL == url || $0.sourceURL == targetURL }) else {
            MediaManager.shared.statusMessage = "Download already in progress"
            return
        }

        let downloadID = UUID()
        let cleanTitle = sanitizedTitle(title, fallbackURL: url, defaultTitle: "Stream Video")
        let mergedHeaders = enrichedHeaders(headers, for: targetURL)
        let maxSec = maxDurationMinutes > 0 ? Double(maxDurationMinutes * 60) : nil

        activeDownloads.append(BrowserDownloadItem(id: downloadID, title: cleanTitle, sourceURL: url, progress: 0, isHLS: true))
        let hlsVID = youtubeFallbackContextByURL[url]?.videoID ?? youtubeFallbackContextByURL[targetURL]?.videoID
        registerActiveDownloadTracking(id: downloadID, videoID: hlsVID, title: title ?? cleanTitle)
        MediaManager.shared.statusMessage = "Downloading \(cleanTitle)..."

        let asyncTask = Task {
            let handledBySegmentPipeline = await downloadHLSWithSegments(
                downloadID: downloadID,
                playlistURL: targetURL,
                cleanTitle: cleanTitle,
                artist: artist,
                uploaderName: uploaderName,
                releaseTags: releaseTags,
                minimumBitrate: minimumBitrate,
                headers: mergedHeaders,
                knownDurationSeconds: knownDurationSeconds,
                maxDurationSeconds: maxSec,
                destinationFolder: destinationFolder,
                audioOnly: audioOnly,
                isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
            )
            activeAsyncTasks.removeValue(forKey: downloadID)
            clearActiveDownloadTracking(id: downloadID)

            if !handledBySegmentPipeline && !Task.isCancelled {
                // Keep finalization active while handing off placeholder to AVAssetDownloadURLSession fallback
                beginFinalization()
                defer { endFinalization() }
                let names = await Self.importNames(
                    from: (youtubeFallbackContextByURL[url] ?? youtubeFallbackContextByURL[targetURL])?.nameTask,
                    otherwise: ImportNames(title: cleanTitle, artist: artist, uploader: uploaderName, releaseTags: releaseTags)
                )
                let saveTitle = sanitizedTitle(names.title, fallbackURL: url, defaultTitle: "Stream Video")
                activeDownloads.removeAll { $0.id == downloadID }
                startAppleAVAssetHLSDownload(
                    from: targetURL,
                    cleanTitle: saveTitle,
                    artist: names.artist,
                    minimumBitrate: minimumBitrate,
                    headers: mergedHeaders,
                    knownDurationSeconds: knownDurationSeconds,
                    maxDurationSeconds: maxSec,
                    maxDurationMinutes: maxDurationMinutes,
                    destinationFolder: destinationFolder,
                    fallbackStreams: fallbackStreams,
                    isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
                )
            }
        }
        activeAsyncTasks[downloadID] = asyncTask
    }

    func downloadMuxedVideoAndAudio(
        videoURL: URL,
        audioURL: URL,
        title: String? = nil,
        artist: String? = nil,
        uploaderName: String? = nil,
        releaseTags: [String]? = nil,
        headers: [String: String]? = nil,
        knownDurationSeconds: Double? = nil,
        maxDurationMinutes: Int = 0,
        destinationFolder: String = "",
        fallbackStreams: [DetectedBrowserMedia] = [],
        pageURL: URL? = nil,
        isVerifiedCatalogMetadata: Bool = false
    ) {
        let cleanVideo = cleanedStreamURLIfRangeFragment(videoURL)
        let cleanAudio = cleanedStreamURLIfRangeFragment(audioURL)
        let cleanTitle = sanitizedTitle(title, fallbackURL: cleanVideo, defaultTitle: "Video")

        if let maxMin = maxDurationMinutes > 0 ? maxDurationMinutes : nil,
           let known = knownDurationSeconds, known.isFinite, known > 0,
           known > Double(maxMin * 60) {
            recordFailedDownload(
                sourceURL: cleanVideo,
                message: "Skipped \"\(cleanTitle)\" (exceeds \(maxMin) min limit)."
            )
            return
        }

        guard !activeDownloads.contains(where: { $0.sourceURL == cleanVideo }) else {
            MediaManager.shared.statusMessage = "Download already in progress"
            return
        }

        let downloadID = UUID()
        let mergedHeaders = enrichedHeaders(headers, for: cleanVideo)
        activeDownloads.append(BrowserDownloadItem(id: downloadID, title: cleanTitle, sourceURL: cleanVideo, progress: 0.02, isHLS: false))
        let muxVID = youtubeFallbackContextByURL[cleanVideo]?.videoID ?? youtubeFallbackContextByURL[videoURL]?.videoID
        registerActiveDownloadTracking(id: downloadID, videoID: muxVID, title: title ?? cleanTitle)
        MediaManager.shared.statusMessage = "Downloading HD \(cleanTitle)..."

        let session = ephemeralDataSession
        let asyncTask = Task {
            defer {
                beginFinalization()
                activeAsyncTasks.removeValue(forKey: downloadID)
                activeDownloads.removeAll { $0.id == downloadID }
                clearActiveDownloadTracking(id: downloadID)
                endFinalization()
            }

            let tracker = AdaptiveProgressTracker()
            let pageRef = pageURL ?? headers?["Referer"].flatMap(URL.init(string:))
            async let videoData = fetchTempFile(from: cleanVideo, ext: "mp4", headers: mergedHeaders, using: session, pageURL: pageRef, hasOtherStreams: !fallbackStreams.isEmpty) { frac in
                let combined = tracker.update(video: frac)
                Task { @MainActor [weak self] in
                    self?.updateProgress(downloadID: downloadID, fraction: combined)
                }
            }
            async let audioData = fetchTempFile(from: cleanAudio, ext: "m4a", headers: mergedHeaders, using: session, pageURL: pageRef, hasOtherStreams: !fallbackStreams.isEmpty) { frac in
                let combined = tracker.update(audio: frac)
                Task { @MainActor [weak self] in
                    self?.updateProgress(downloadID: downloadID, fraction: combined)
                }
            }

            guard let tempVideo = await videoData else {
                if !Task.isCancelled {
                    tryNextFallbackOrFail(
                        fallbacks: fallbackStreams,
                        maxDurationMinutes: maxDurationMinutes,
                        destinationFolder: destinationFolder,
                        sourceURL: cleanVideo,
                        failureMessage: "Could not download HD video track."
                    )
                }
                return
            }
            guard let tempAudio = await audioData else {
                try? FileManager.default.removeItem(at: tempVideo)
                if !Task.isCancelled {
                    tryNextFallbackOrFail(
                        fallbacks: fallbackStreams,
                        maxDurationMinutes: maxDurationMinutes,
                        destinationFolder: destinationFolder,
                        sourceURL: cleanVideo,
                        failureMessage: "Could not download audio track."
                    )
                }
                return
            }
            defer {
                try? FileManager.default.removeItem(at: tempVideo)
                try? FileManager.default.removeItem(at: tempAudio)
            }
            if Task.isCancelled { return }

            updateProgress(downloadID: downloadID, fraction: 0.91)
            MediaManager.shared.statusMessage = "Muxing HD video & audio for \(cleanTitle)..."
            let muxedTemp = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
            let ok = await Task.detached(priority: .userInitiated) {
                FFmpegMediaService.muxVideoAndAudioToMP4(videoURL: tempVideo, audioURL: tempAudio, outputURL: muxedTemp)
            }.value
            updateProgress(downloadID: downloadID, fraction: 0.96)

            if ok {
                guard let validated = await validateDownloadedFileForImport(
                    at: muxedTemp,
                    expectedDurationSeconds: knownDurationSeconds,
                    requireAudio: true
                ) else {
                    try? FileManager.default.removeItem(at: muxedTemp)
                    tryNextFallbackOrFail(
                        fallbacks: fallbackStreams,
                        maxDurationMinutes: maxDurationMinutes,
                        destinationFolder: destinationFolder,
                        sourceURL: cleanVideo,
                        failureMessage: "Muxed video failed integrity verification."
                    )
                    return
                }
                let cleanVID = youtubeFallbackContextByURL[cleanVideo]?.videoID
                    ?? youtubeFallbackContextByURL[videoURL]?.videoID
                let names = await Self.importNames(
                    from: (youtubeFallbackContextByURL[cleanVideo] ?? youtubeFallbackContextByURL[videoURL])?.nameTask,
                    otherwise: ImportNames(title: title ?? cleanTitle, artist: artist, uploader: uploaderName, releaseTags: releaseTags)
                )
                let saveTitle = sanitizedTitle(names.title, fallbackURL: cleanVideo, defaultTitle: "Video")
                if let saved = MediaManager.shared.fastImportDownloadedFile(
                    from: muxedTemp,
                    preferredFileName: "\(saveTitle).mp4",
                    title: names.title ?? cleanTitle,
                    artist: names.artist,
                    uploaderName: names.uploader,
                    releaseTags: names.releaseTags,
                    durationSeconds: validated.durationSeconds > 0 ? validated.durationSeconds : knownDurationSeconds,
                    sourceVideoID: cleanVID,
                    playlistID: nil,
                    inFolder: destinationFolder,
                    recordRecentOnSuccess: true,
                    autoAddTargetPlaylist: true,
                    enqueueSongID: true,
                    flushState: true,
                    isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
                ) {
                    recordCompletedDownload(saved, sourceURL: cleanVideo)
                } else {
                    try? FileManager.default.removeItem(at: muxedTemp)
                    tryNextFallbackOrFail(
                        fallbacks: fallbackStreams,
                        maxDurationMinutes: maxDurationMinutes,
                        destinationFolder: destinationFolder,
                        sourceURL: cleanVideo,
                        failureMessage: "Could not save muxed video."
                    )
                }
            } else {
                try? FileManager.default.removeItem(at: muxedTemp)
                tryNextFallbackOrFail(
                    fallbacks: fallbackStreams,
                    maxDurationMinutes: maxDurationMinutes,
                    destinationFolder: destinationFolder,
                    sourceURL: cleanVideo,
                    failureMessage: "Could not mux video & audio tracks into MP4."
                )
            }
        }
        activeAsyncTasks[downloadID] = asyncTask
    }

    private final class AdaptiveProgressTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var videoFraction: Double = 0
        private var audioFraction: Double = 0

        func update(video: Double) -> Double {
            lock.lock()
            defer { lock.unlock() }
            videoFraction = min(max(video, 0), 1)
            return 0.02 + 0.70 * videoFraction + 0.18 * audioFraction
        }

        func update(audio: Double) -> Double {
            lock.lock()
            defer { lock.unlock() }
            audioFraction = min(max(audio, 0), 1)
            return 0.02 + 0.70 * videoFraction + 0.18 * audioFraction
        }
    }

    nonisolated static func isSABROrUMPURL(_ url: URL) -> Bool {
        let lower = url.absoluteString.lowercased()
        if lower.contains("ump=1") || lower.contains("sabr=1")
            || lower.contains("ump%3d1") || lower.contains("sabr%3d1") {
            return true
        }
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            for item in items {
                let name = item.name.lowercased()
                if (name == "ump" || name == "sabr") && item.value == "1" {
                    return true
                }
            }
        }
        return false
    }

    nonisolated static func isInvalidMediaPayloadHeader(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        let slice = data.prefix(512)
        let raw = String(decoding: slice, as: UTF8.self)
        let lower = raw.lowercased()
        if lower.contains("sabr.") || lower.contains("malformed_config") {
            return true
        }
        let trimmed = lower.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<!doctype html")
            || trimmed.hasPrefix("<html")
            || trimmed.hasPrefix("{\"error\"")
            || trimmed.hasPrefix("{\"")
            || trimmed.hasPrefix("#extm3u")
            || trimmed.hasPrefix("403 forbidden")
            || trimmed.hasPrefix("access denied")
            || trimmed.hasPrefix("<error>")
            || (trimmed.hasPrefix("<?xml") && trimmed.contains("<error")) {
            return true
        }
        return false
    }

    nonisolated private func fetchTempFile(
        from url: URL,
        ext: String,
        headers: [String: String],
        using session: URLSession,
        pageURL: URL? = nil,
        hasOtherStreams: Bool = false,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> URL? {
        if Self.isSABROrUMPURL(url) {
            return nil
        }
        let verdict = StreamVerdict()
        if let first = await performTempDownload(
            from: url, ext: ext, headers: headers, using: session,
            verdict: hasOtherStreams ? verdict : nil, onProgress: onProgress
        ) {
            return first
        }
        // YouTube serves only the first 1 MB of this stream. Retrying can't help, so go straight to the next stream.
        if verdict.isLocked { return nil }
        let minimalHeaders: [String: String] = [
            "User-Agent": headers["User-Agent"] ?? Self.browserUserAgent,
            "Accept": "*/*"
        ]
        if minimalHeaders != headers {
            if let second = await performTempDownload(from: url, ext: ext, headers: minimalHeaders, using: session, onProgress: onProgress) {
                return second
            }
        }
        // Native InnerTube URLs bound to a com.google.* client UA always get 403 in Safari WKWebView;
        // do not stall ~10s per stream opening an embed page only to capture a SABR stream.
        let isNativeAndroidOrIOSURL = headers["User-Agent"]?.hasPrefix("com.google.") == true
        let isBackgrounded = await MainActor.run { UIApplication.shared.applicationState == .background }
        if !isBackgrounded,
           !isNativeAndroidOrIOSURL,
           url.host?.lowercased().contains("googlevideo.com") == true || pageURL != nil {
            return await BrowserYouTubeResolver.shared.downloadMediaInBrowser(
                url: url,
                pageURL: pageURL ?? headers["Referer"].flatMap(URL.init(string:)),
                ext: ext,
                onProgress: onProgress
            )
        }
        return nil
    }

    nonisolated static func queryContentLength(from url: URL) -> Int64? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let clen = comps.queryItems?.first(where: { $0.name.lowercased() == "clen" })?.value,
              let val = Int64(clen), val > 0 else {
            return nil
        }
        return val
    }

    nonisolated private static func parseTotalLength(fromContentRange header: String?) -> Int64? {
        guard let header, let slash = header.lastIndex(of: "/") else { return nil }
        let suffix = header[header.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let total = Int64(suffix), total > 0 else { return nil }
        return total
    }

    private final class LockedRangeFileWriter: @unchecked Sendable {
        private let lock = NSLock()
        private let handle: FileHandle
        private var bytesWritten: Int64 = 0

        nonisolated init(handle: FileHandle, initialBytes: Int64) {
            self.handle = handle
            self.bytesWritten = initialBytes
        }

        nonisolated func write(_ data: Data, at offset: Int64) throws -> Int64 {
            lock.lock()
            defer { lock.unlock() }
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: data)
            bytesWritten += Int64(data.count)
            return bytesWritten
        }
    }

    nonisolated private static func fetchRangeSliceWithRetry(
        from url: URL,
        start: Int64,
        end: Int64,
        isGooglevideo: Bool,
        headers: [String: String],
        using session: URLSession
    ) async -> Data? {
        let needed = end - start + 1
        guard needed > 0 else { return nil }

        @Sendable
        func fetchSingle(_ s: Int64, _ e: Int64) async -> (data: Data?, status: Int) {
            for attempt in 0..<3 {
                if Task.isCancelled { return (nil, 0) }
                var req = URLRequest(url: url)
                headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
                req.httpShouldHandleCookies = false
                req.timeoutInterval = 22
                req.setValue("bytes=\(s)-\(e)", forHTTPHeaderField: "Range")
                do {
                    let (data, resp) = try await session.data(for: req)
                    guard let http = resp as? HTTPURLResponse else { continue }
                    // Strictly require HTTP 206 Partial Content for range slices so a server that ignores Range
                    // and returns a full 200 OK body can never overwrite the middle of the file from byte 0.
                    if http.statusCode == 206 {
                        let mime = http.mimeType?.lowercased() ?? ""
                        if mime.contains("html") || mime.contains("json") || mime.contains("xml")
                            || mime.contains("mpegurl") || mime.contains("yt-ump") || mime.contains("sabr") {
                            return (nil, 415)
                        }
                        if s == 0 && Self.isInvalidMediaPayloadHeader(data) {
                            return (nil, 415)
                        }
                        return (data, 206)
                    }
                    if http.statusCode == 200 || http.statusCode == 403 || http.statusCode == 404 || http.statusCode == 416 {
                        return (nil, http.statusCode)
                    }
                } catch {
                    if attempt < 2 {
                        try? await Task.sleep(for: .milliseconds(250 * (attempt + 1)))
                    }
                }
            }
            return (nil, 0)
        }

        let res = await fetchSingle(start, end)
        if let d = res.data, !d.isEmpty {
            if Int64(d.count) == needed {
                return d
            }
            if Int64(d.count) > needed {
                return nil
            }
            // Server capped the Range reply size; fetch remaining sub-ranges until the exact slice is assembled.
            var combined = Data()
            combined.reserveCapacity(Int(needed))
            combined.append(d)
            var cur = start + Int64(d.count)
            while cur <= end {
                if Task.isCancelled { return nil }
                let sub = await fetchSingle(cur, end)
                guard let sd = sub.data, !sd.isEmpty else { return nil }
                combined.append(sd)
                cur += Int64(sd.count)
            }
            return Int64(combined.count) == needed ? combined : nil
        }
        // If YouTube CDN throttled a 1 MB range with 403, split into smaller 192 KB slices and retry sequentially.
        if res.status == 403 && isGooglevideo && needed > 200_000 {
            var combined = Data()
            combined.reserveCapacity(Int(needed))
            var cur = start
            let subSize: Int64 = 196_608
            while cur <= end {
                if Task.isCancelled { return nil }
                let subEnd = min(cur + subSize - 1, end)
                let sub = await fetchSingle(cur, subEnd)
                guard let sd = sub.data, !sd.isEmpty else { return nil }
                combined.append(sd)
                cur += Int64(sd.count)
            }
            return Int64(combined.count) == needed ? combined : nil
        }
        return nil
    }

    nonisolated static func googlevideoQueryRangeURL(_ url: URL, start: Int64, end: Int64) -> URL {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            let sep = url.absoluteString.contains("?") ? "&" : "?"
            return URL(string: "\(url.absoluteString)\(sep)range=\(start)-\(end)") ?? url
        }
        var items = (comps.queryItems ?? []).filter { $0.name.lowercased() != "range" }
        items.append(URLQueryItem(name: "range", value: "\(start)-\(end)"))
        comps.queryItems = items
        return comps.url ?? url
    }

    nonisolated private func downloadFullGetToTemp(
        from url: URL,
        dest: URL,
        handle: FileHandle,
        headers: [String: String],
        using session: URLSession,
        expectedTotal: Int64? = nil
    ) async -> Bool {
        var fullReq = URLRequest(url: url)
        headers.forEach { fullReq.setValue($0.value, forHTTPHeaderField: $0.key) }
        fullReq.httpShouldHandleCookies = false
        fullReq.timeoutInterval = 35
        guard let (tempURL, fullResp) = try? await session.download(for: fullReq),
              let fullHTTP = fullResp as? HTTPURLResponse,
              (200...299).contains(fullHTTP.statusCode) else {
            return false
        }
        let fullMime = fullResp.mimeType?.lowercased() ?? ""
        if fullMime.contains("html") || fullMime.contains("json") || fullMime.contains("xml")
            || fullMime.contains("mpegurl") || fullMime.contains("yt-ump") || fullMime.contains("sabr") {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
        let downloadedSize = (try? FileManager.default.attributesOfItem(atPath: tempURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let expectedFloor = max(expectedTotal ?? 0, fullHTTP.expectedContentLength)
        guard downloadedSize >= 1024, (expectedFloor <= 0 || downloadedSize >= expectedFloor) else {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
        if let fh = try? FileHandle(forReadingFrom: tempURL),
           let head = try? fh.read(upToCount: 512) {
            try? fh.close()
            if Self.isInvalidMediaPayloadHeader(head) {
                try? FileManager.default.removeItem(at: tempURL)
                return false
            }
        }
        try? handle.close()
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: tempURL, to: dest)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
    }

    /// Streams `url` to `handle` from byte 0 in pieces of up to `wholeSongPieceBytes`, one after another. Stops at the
    /// first refused or cut-off piece; `written` is then the length of the good beginning of the file.
    nonisolated static func streamLargePieces(
        from url: URL,
        headers: [String: String],
        handle: FileHandle,
        expectedTotal: Int64?,
        pieceBytes: Int64 = WebMediaDownloader.wholeSongPieceBytes,
        onProgress: (@Sendable (Double) -> Void)?
    ) async -> (written: Int64, total: Int64?, requests: Int, status: Int) {
        var written: Int64 = 0
        var status = 0
        var total = expectedTotal
        var requests = 0
        while !Task.isCancelled {
            if let total, written >= total { break }
            let end = min(written + pieceBytes, total ?? Int64.max) - 1
            var req = URLRequest(url: url)
            headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
            req.httpShouldHandleCookies = false
            req.timeoutInterval = 25
            req.setValue("bytes=\(written)-\(end)", forHTTPHeaderField: "Range")
            requests += 1
            let piece = await streamingProbeRelay.streamRange(
                request: req, session: streamingProbeSession, handle: handle,
                start: written, end: end, knownTotal: total, onProgress: onProgress
            )
            written += piece.written
            total = piece.total ?? total
            status = piece.status
            guard piece.finished, piece.written > 0, (total ?? .max) <= 45_000_000 else { break }
        }
        return (written, total, requests, status)
    }

    /// True when YouTube refuses a small read past the first 1 MB: the same check the stream resolver uses to rule a
    /// stream out. Costs one round trip.
    nonisolated static func isLockedPastFirstMegabyte(_ url: URL, headers: [String: String], total: Int64) async -> Bool {
        guard let mid = YouTubeStreamResolver.reachabilityProbeMidOffset(forContentLength: total) else { return false }
        var req = URLRequest(url: url)
        headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        req.httpShouldHandleCookies = false
        req.timeoutInterval = 4.5
        req.setValue("bytes=\(mid)-\(mid + 1023)", forHTTPHeaderField: "Range")
        guard let (_, resp) = try? await streamingProbeSession.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 403
    }

    /// Set when YouTube refuses the middle of a file, so callers with another stream to try don't retry this one.
    private final class StreamVerdict: @unchecked Sendable {
        private let lock = NSLock()
        private var locked = false
        var isLocked: Bool {
            lock.lock()
            defer { lock.unlock() }
            return locked
        }
        func markLocked() {
            lock.lock()
            locked = true
            lock.unlock()
        }
    }

    nonisolated private func performTempDownload(
        from url: URL,
        ext: String,
        headers: [String: String],
        using session: URLSession,
        verdict: StreamVerdict? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> URL? {
        // 1 MB pieces, six at a time: twice the old size and half again as many at once, so a song downloads
        // about three times as fast. A piece YouTube refuses with 403 is split into smaller ones and retried.
        if Self.isSABROrUMPURL(url) {
            return nil
        }
        let isGooglevideo = url.host?.lowercased().contains("googlevideo.com") == true
        var chunkSize: Int64 = Self.downloadPieceBytes
        var expectedTotal: Int64? = Self.queryContentLength(from: url)

        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(ext)")
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: dest) else {
            try? FileManager.default.removeItem(at: dest)
            return nil
        }
        var succeeded = false
        defer {
            try? handle.close()
            if !succeeded {
                try? FileManager.default.removeItem(at: dest)
            }
        }

        // First request: ask for small initial 64 KB Range probe so Range-capable servers (including googlevideo.com)
        // stream chunk-by-chunk at native speed, while 200-only servers stream continuously to disk in multi-KB blocks.
        let initialProbeSize: Int64 = 65_536
        var offset: Int64 = 0
        var useQueryRange = false
        var skipConcurrentPool = false
        let firstEnd = expectedTotal.map { min(initialProbeSize - 1, $0 - 1) } ?? (initialProbeSize - 1)
        var firstReq = URLRequest(url: url)
        headers.forEach { firstReq.setValue($0.value, forHTTPHeaderField: $0.key) }
        firstReq.httpShouldHandleCookies = false
        firstReq.timeoutInterval = 25
        firstReq.setValue("bytes=0-\(firstEnd)", forHTTPHeaderField: "Range")

        // Fast lane: ask googlevideo for the whole song (up to 8 MB) in one streamed request. Any refusal or cut-off
        // keeps the bytes that arrived and hands over to the careful piece-by-piece path below.
        let startedAt = Date()
        if isGooglevideo, (expectedTotal ?? 0) <= 45_000_000 {
            let lane = await Self.streamLargePieces(
                from: url, headers: headers, handle: handle, expectedTotal: expectedTotal, onProgress: onProgress
            )
            if Task.isCancelled { return nil }
            offset = lane.written
            expectedTotal = lane.total ?? expectedTotal
            DebugLogBuffer.shared.append(
                "MJRM dl fast lane got=\(offset) of=\(expectedTotal ?? -1) requests=\(lane.requests) status=\(lane.status) ms=\(Int(Date().timeIntervalSince(startedAt) * 1000))"
            )
            if let verdict, lane.status == 403, let total = expectedTotal,
               await Self.isLockedPastFirstMegabyte(url, headers: headers, total: total) {
                DebugLogBuffer.shared.append("MJRM dl locked past 1 MB, trying the next stream")
                verdict.markLocked()
                return nil
            }
            do {
                try handle.truncate(atOffset: UInt64(offset))
                try handle.seek(toOffset: UInt64(offset))
            } catch {
                return nil
            }
        }

        if offset == 0 {
            let probeOutcome = await Self.streamingProbeRelay.probeOrStreamToFile(
                request: firstReq,
                session: Self.streamingProbeSession,
                handle: handle,
                expectedTotal: expectedTotal,
                onProgress: onProgress
            )

            switch probeOutcome {
            case .rejectedMIME:
                DebugLogBuffer.shared.append("MJRM dl probe rejected MIME host=\(url.host ?? "-")")
                return nil
            case .failed:
                DebugLogBuffer.shared.append("MJRM dl probe failed host=\(url.host ?? "-")")
                if isGooglevideo {
                    useQueryRange = true
                    skipConcurrentPool = true
                } else {
                    return nil
                }
            case .streamed200(let written):
                guard written >= 1024 else { return nil }
                if let expectedTotal, expectedTotal > 0, written < expectedTotal {
                    return nil
                }
                if let rf = try? FileHandle(forReadingFrom: dest),
                   let head = try? rf.read(upToCount: 512) {
                    try? rf.close()
                    if Self.isInvalidMediaPayloadHeader(head) {
                        DebugLogBuffer.shared.append("MJRM dl rejected streamed200 payload host=\(url.host ?? "-") bytes=\(written)")
                        return nil
                    }
                }
                if ["mp4", "m4a", "m4v", "mov"].contains(ext.lowercased()),
                   !FFmpegMediaService.isMP4BoxStructureComplete(at: dest) {
                    DebugLogBuffer.shared.append("MJRM dl rejected incomplete MP4 streamed200 host=\(url.host ?? "-") bytes=\(written)")
                    return nil
                }
                onProgress?(1.0)
                succeeded = true
                return dest
            case .otherStatus(let statusCode):
                DebugLogBuffer.shared.append("MJRM dl probe status=\(statusCode) host=\(url.host ?? "-")")
                if isGooglevideo && statusCode == 403 {
                    useQueryRange = true
                    skipConcurrentPool = true
                } else if !isGooglevideo || (statusCode != 403 && statusCode != 404) {
                    if await downloadFullGetToTemp(from: url, dest: dest, handle: handle, headers: headers, using: session, expectedTotal: expectedTotal) {
                        onProgress?(1.0)
                        succeeded = true
                        return dest
                    }
                    return nil
                } else {
                    return nil
                }
            case .probe206(let firstChunkData, let contentRange):
                if let parsedTotal = Self.parseTotalLength(fromContentRange: contentRange) {
                    expectedTotal = parsedTotal
                }
                guard !firstChunkData.isEmpty, !Self.isInvalidMediaPayloadHeader(firstChunkData) else {
                    DebugLogBuffer.shared.append("MJRM dl rejected probe206 payload host=\(url.host ?? "-")")
                    return nil
                }
                do {
                    try handle.write(contentsOf: firstChunkData)
                } catch {
                    return nil
                }
                offset += Int64(firstChunkData.count)
                if let expectedTotal, expectedTotal > 0 {
                    onProgress?(min(0.99, Double(offset) / Double(expectedTotal)))
                }
            }

        }

        // Concurrent Range worker pool for non-googlevideo or very large assets (> 45 MB).
        // Googlevideo CDN throttles 6x concurrent Range bursts on normal audio tracks with 403s,
        // so single-stream sequential requests avoid throttling and finish faster without throwaway bytes.
        let allowConcurrentPool = !skipConcurrentPool && (!isGooglevideo || (expectedTotal ?? 0) > 45_000_000)
        if allowConcurrentPool, let expectedTotal, expectedTotal > offset {
            let writer = LockedRangeFileWriter(handle: handle, initialBytes: offset)
            var slices: [(start: Int64, end: Int64)] = []
            var cursor = offset
            while cursor < expectedTotal {
                let end = min(cursor + chunkSize - 1, expectedTotal - 1)
                slices.append((cursor, end))
                cursor = end + 1
            }

            let concurrency = min(Self.piecesAtOnce, slices.count)
            var nextSliceIndex = 0
            var allSucceeded = true

            await withTaskGroup(of: Bool.self) { group in
                while nextSliceIndex < concurrency {
                    let slice = slices[nextSliceIndex]
                    nextSliceIndex += 1
                    group.addTask {
                        guard let chunkData = await Self.fetchRangeSliceWithRetry(
                            from: url,
                            start: slice.start,
                            end: slice.end,
                            isGooglevideo: isGooglevideo,
                            headers: headers,
                            using: session
                        ), !chunkData.isEmpty else {
                            return false
                        }
                        guard let totalWritten = try? writer.write(chunkData, at: slice.start) else {
                            return false
                        }
                        onProgress?(min(0.99, Double(totalWritten) / Double(expectedTotal)))
                        return true
                    }
                }
                for await ok in group {
                    if !ok {
                        allSucceeded = false
                        group.cancelAll()
                        break
                    }
                    if !Task.isCancelled && nextSliceIndex < slices.count {
                        let slice = slices[nextSliceIndex]
                        nextSliceIndex += 1
                        group.addTask {
                            guard let chunkData = await Self.fetchRangeSliceWithRetry(
                                from: url,
                                start: slice.start,
                                end: slice.end,
                                isGooglevideo: isGooglevideo,
                                headers: headers,
                                using: session
                            ), !chunkData.isEmpty else {
                                return false
                            }
                            guard let totalWritten = try? writer.write(chunkData, at: slice.start) else {
                                return false
                            }
                            onProgress?(min(0.99, Double(totalWritten) / Double(expectedTotal)))
                            return true
                        }
                    }
                }
            }

            if allSucceeded {
                let diskSize = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value ?? 0
                if diskSize == expectedTotal {
                    if !["mp4", "m4a", "m4v", "mov"].contains(ext.lowercased())
                        || FFmpegMediaService.isMP4BoxStructureComplete(at: dest) {
                        onProgress?(1.0)
                        succeeded = true
                        return dest
                    }
                }
            }
            if Task.isCancelled {
                return nil
            }
            // Fall back from parallel Range bursts to sequential Range fetches when a CDN throttles or caps parallel requests.
            do {
                try handle.truncate(atOffset: 0)
                try handle.seek(toOffset: 0)
                offset = 0
            } catch {
                return nil
            }
        }

        // Fetch remaining chunks sequentially with 1 MB pieces for googlevideo so normal songs take 4-8 requests,
        // and switch to ?range= or plain full GET at ANY offset (including mid-stream 403 throttling).
        var seqChunkSize: Int64 = isGooglevideo ? 1_048_576 : chunkSize
        var triedFullGetFallback = false
        while true {
            if Task.isCancelled { return nil }
            if let expectedTotal, offset >= expectedTotal {
                break
            }

            var chunkWritten = false
            var hitEOF = false
            for attempt in 0..<4 {
                if Task.isCancelled { return nil }
                let endByte: Int64
                if let expectedTotal {
                    endByte = min(offset + seqChunkSize - 1, expectedTotal - 1)
                } else {
                    endByte = offset + seqChunkSize - 1
                }
                if endByte < offset {
                    hitEOF = true
                    chunkWritten = true
                    break
                }
                let targetChunkURL = (useQueryRange && isGooglevideo)
                    ? Self.googlevideoQueryRangeURL(url, start: offset, end: endByte)
                    : url
                var chunkReq = URLRequest(url: targetChunkURL)
                headers.forEach { chunkReq.setValue($0.value, forHTTPHeaderField: $0.key) }
                chunkReq.httpShouldHandleCookies = false
                chunkReq.timeoutInterval = 25
                if !useQueryRange {
                    chunkReq.setValue("bytes=\(offset)-\(endByte)", forHTTPHeaderField: "Range")
                }

                do {
                    let (data, resp) = try await session.data(for: chunkReq)
                    guard let http = resp as? HTTPURLResponse else { continue }
                    if http.statusCode == 416 {
                        hitEOF = true
                        chunkWritten = true
                        break
                    }
                    guard http.statusCode == 206 || http.statusCode == 200 else {
                        if http.statusCode == 403 && isGooglevideo {
                            DebugLogBuffer.shared.append("MJRM dl seq403 offset=\(offset) qr=\(useQueryRange)")
                            if !useQueryRange {
                                // Switch to ?range= mid-stream without discarding already-downloaded bytes.
                                useQueryRange = true
                                continue
                            }
                            if seqChunkSize > 262_144 {
                                seqChunkSize = max(262_144, seqChunkSize / 2)
                                continue
                            }
                        }
                        if http.statusCode == 403 || http.statusCode == 404 {
                            if http.statusCode == 403 && isGooglevideo && !triedFullGetFallback && (expectedTotal ?? 0) <= 50_000_000 {
                                triedFullGetFallback = true
                                if await downloadFullGetToTemp(from: url, dest: dest, handle: handle, headers: headers, using: session, expectedTotal: expectedTotal) {
                                    onProgress?(1.0)
                                    succeeded = true
                                    return dest
                                }
                            }
                            // CDN token expired or blocked — fail fast so fallback stream takes over cleanly.
                            return nil
                        }
                        if attempt < 3 {
                            try? await Task.sleep(for: .milliseconds(300 * (attempt + 1)))
                        }
                        continue
                    }
                    let chunkMime = http.mimeType?.lowercased() ?? ""
                    if chunkMime.contains("html") || chunkMime.contains("json") || chunkMime.contains("xml")
                        || chunkMime.contains("mpegurl") || chunkMime.contains("yt-ump") || chunkMime.contains("sabr") {
                        DebugLogBuffer.shared.append("MJRM dl rejected seq mime=\(chunkMime)")
                        return nil
                    }
                    if data.isEmpty {
                        hitEOF = true
                        chunkWritten = true
                        break
                    }
                    if offset == 0 && Self.isInvalidMediaPayloadHeader(data) {
                        DebugLogBuffer.shared.append("MJRM dl rejected seq offset0 payload host=\(url.host ?? "-")")
                        return nil
                    }
                    if expectedTotal == nil {
                        if let parsedTotal = Self.parseTotalLength(fromContentRange: http.value(forHTTPHeaderField: "Content-Range")) {
                            expectedTotal = parsedTotal
                        }
                    }
                    // If the server ignored our Range header and returned a full 200 OK payload from byte 0
                    // (not YouTube's `?range=` query slices, which always return HTTP 200 for a requested slice),
                    // verify its full Content-Length, replace the file cleanly from byte 0, and mark EOF.
                    if http.statusCode == 200 && !useQueryRange {
                        let fullFloor = max(expectedTotal ?? 0, http.expectedContentLength)
                        if fullFloor > 0 && Int64(data.count) < fullFloor {
                            DebugLogBuffer.shared.append("MJRM dl truncated seq200 got=\(data.count) expected=\(fullFloor)")
                            return nil
                        }
                        if Self.isInvalidMediaPayloadHeader(data) {
                            return nil
                        }
                        try handle.truncate(atOffset: 0)
                        try handle.seek(toOffset: 0)
                        try handle.write(contentsOf: data)
                        offset = Int64(data.count)
                        chunkWritten = true
                        hitEOF = true
                        onProgress?(0.99)
                        break
                    }
                    try handle.write(contentsOf: data)
                    offset += Int64(data.count)
                    chunkWritten = true
                    if let expectedTotal, expectedTotal > 0 {
                        onProgress?(min(0.99, Double(offset) / Double(expectedTotal)))
                    } else {
                        let mb = Double(offset) / (1024.0 * 1024.0)
                        onProgress?(min(0.92, mb / (mb + 8.0)))
                    }
                    break
                } catch {
                    if attempt < 3 {
                        try? await Task.sleep(for: .milliseconds(300 * (attempt + 1)))
                    }
                }
            }

            if !chunkWritten {
                return nil
            }
            if hitEOF {
                break
            }
        }

        guard offset >= 1024 else { return nil }
        if let expectedTotal, expectedTotal > 0, offset < expectedTotal {
            DebugLogBuffer.shared.append("MJRM dl truncated final host=\(url.host ?? "-") got=\(offset) expected=\(expectedTotal)")
            return nil
        }
        let actualDiskSize = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard actualDiskSize >= offset else { return nil }
        if let rf = try? FileHandle(forReadingFrom: dest),
           let head = try? rf.read(upToCount: 512) {
            try? rf.close()
            if Self.isInvalidMediaPayloadHeader(head) {
                DebugLogBuffer.shared.append("MJRM dl rejected final payload host=\(url.host ?? "-") bytes=\(offset)")
                return nil
            }
        }
        if ["mp4", "m4a", "m4v", "mov"].contains(ext.lowercased()),
           !FFmpegMediaService.isMP4BoxStructureComplete(at: dest) {
            DebugLogBuffer.shared.append("MJRM dl rejected incomplete MP4 boxes host=\(url.host ?? "-") bytes=\(offset)")
            return nil
        }
        onProgress?(1.0)
        succeeded = true
        return dest
    }

    func downloadDirectMedia(
        from url: URL,
        title: String? = nil,
        artist: String? = nil,
        uploaderName: String? = nil,
        releaseTags: [String]? = nil,
        headers: [String: String]? = nil,
        knownDurationSeconds: Double? = nil,
        maxDurationMinutes: Int = 0,
        destinationFolder: String = "",
        fallbackStreams: [DetectedBrowserMedia] = [],
        pageURL: URL? = nil,
        isVerifiedCatalogMetadata: Bool = false
    ) {
        if let maxMin = maxDurationMinutes > 0 ? maxDurationMinutes : nil,
           let known = knownDurationSeconds, known.isFinite, known > 0,
           known > Double(maxMin * 60) {
            let clean = sanitizedTitle(title, fallbackURL: url, defaultTitle: "Media")
            recordFailedDownload(
                sourceURL: url,
                message: "Skipped \"\(clean)\" (exceeds \(maxMin) min limit)."
            )
            return
        }

        if isHLSURL(url) {
            startHLSDownload(
                from: url,
                title: title,
                artist: artist,
                uploaderName: uploaderName,
                releaseTags: releaseTags,
                headers: headers,
                knownDurationSeconds: knownDurationSeconds,
                maxDurationMinutes: maxDurationMinutes,
                destinationFolder: destinationFolder,
                fallbackStreams: fallbackStreams,
                isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
            )
            return
        }

        let normalizedURL = cleanedStreamURLIfRangeFragment(url)

        guard !activeDownloads.contains(where: { $0.sourceURL == normalizedURL || $0.sourceURL == url }) else {
            MediaManager.shared.statusMessage = "Download already in progress"
            return
        }

        let downloadID = UUID()
        let cleanTitle = sanitizedTitle(title, fallbackURL: normalizedURL, defaultTitle: "Media")
        let maxSec = maxDurationMinutes > 0 ? Double(maxDurationMinutes * 60) : nil
        let mergedHeaders = enrichedHeaders(headers, for: normalizedURL)

        if let cachedProxy = LocalMediaCacheProxy.cachedMetadata(for: normalizedURL) ?? LocalMediaCacheProxy.cachedMetadata(for: url) {
            let inferredExt = Self.extensionFor(mimeType: cachedProxy.mimeType ?? "", fallbackName: normalizedURL.lastPathComponent)
            let tempCopy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(inferredExt)")
            if (try? FileManager.default.copyItem(at: cachedProxy.dataURL, to: tempCopy)) != nil {
                activeDownloads.append(BrowserDownloadItem(id: downloadID, title: cleanTitle, sourceURL: normalizedURL, progress: 0.9, isHLS: false))
                let cleanVID = youtubeFallbackContextByURL[normalizedURL]?.videoID ?? youtubeFallbackContextByURL[url]?.videoID
                registerActiveDownloadTracking(id: downloadID, videoID: cleanVID, title: title ?? cleanTitle)
                let asyncTask = Task {
                    var shouldFallbackToFreshDownload = false
                    defer {
                        beginFinalization()
                        activeAsyncTasks.removeValue(forKey: downloadID)
                        activeDownloads.removeAll { $0.id == downloadID }
                        clearActiveDownloadTracking(id: downloadID)
                        endFinalization()
                        if shouldFallbackToFreshDownload && !Task.isCancelled {
                            downloadDirectMedia(
                                from: url,
                                title: title,
                                artist: artist,
                                uploaderName: uploaderName,
                                releaseTags: releaseTags,
                                headers: headers,
                                knownDurationSeconds: knownDurationSeconds,
                                maxDurationMinutes: maxDurationMinutes,
                                destinationFolder: destinationFolder,
                                fallbackStreams: fallbackStreams,
                                pageURL: pageURL,
                                isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
                            )
                        }
                    }
                    guard let validated = await validateDownloadedFileForImport(
                        at: tempCopy,
                        expectedDurationSeconds: knownDurationSeconds,
                        requireAudio: true
                    ) else {
                        try? FileManager.default.removeItem(at: tempCopy)
                        LocalMediaCacheProxy.removeCachedEntry(for: normalizedURL)
                        LocalMediaCacheProxy.removeCachedEntry(for: url)
                        shouldFallbackToFreshDownload = true
                        return
                    }
                    if let maxSec, validated.durationSeconds > maxSec {
                        try? FileManager.default.removeItem(at: tempCopy)
                        recordFailedDownload(
                            sourceURL: normalizedURL,
                            message: "Skipped \"\(cleanTitle)\" (exceeds \(maxDurationMinutes) min limit)."
                        )
                        return
                    }
                    let names = await Self.importNames(
                        from: (youtubeFallbackContextByURL[normalizedURL] ?? youtubeFallbackContextByURL[url])?.nameTask,
                        otherwise: ImportNames(title: title ?? cleanTitle, artist: artist, uploader: uploaderName, releaseTags: releaseTags)
                    )
                    let saveTitle = sanitizedTitle(names.title, fallbackURL: normalizedURL, defaultTitle: "Media")
                    if let saved = MediaManager.shared.fastImportDownloadedFile(
                        from: tempCopy,
                        preferredFileName: "\(saveTitle).\(inferredExt)",
                        title: names.title ?? cleanTitle,
                        artist: names.artist,
                        uploaderName: names.uploader,
                        releaseTags: names.releaseTags,
                        durationSeconds: validated.durationSeconds > 0 ? validated.durationSeconds : knownDurationSeconds,
                        sourceVideoID: cleanVID,
                        playlistID: nil,
                        inFolder: destinationFolder,
                        recordRecentOnSuccess: true,
                        autoAddTargetPlaylist: true,
                        enqueueSongID: true,
                        flushState: true,
                        isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
                    ) {
                        recordCompletedDownload(saved, sourceURL: normalizedURL)
                    } else {
                        try? FileManager.default.removeItem(at: tempCopy)
                        LocalMediaCacheProxy.removeCachedEntry(for: normalizedURL)
                        LocalMediaCacheProxy.removeCachedEntry(for: url)
                        shouldFallbackToFreshDownload = true
                    }
                }
                activeAsyncTasks[downloadID] = asyncTask
                return
            }
        }

        if normalizedURL.host?.lowercased().contains("googlevideo.com") == true {
            let lowerQ = normalizedURL.absoluteString.lowercased()
            let inferredExt = (lowerQ.contains("mime=audio") || lowerQ.contains("mime%3daudio")) ? "m4a" : "mp4"
            activeDownloads.append(BrowserDownloadItem(id: downloadID, title: cleanTitle, sourceURL: normalizedURL, progress: 0.02, isHLS: false))
            let directVID = youtubeFallbackContextByURL[normalizedURL]?.videoID ?? youtubeFallbackContextByURL[url]?.videoID
            registerActiveDownloadTracking(id: downloadID, videoID: directVID, title: title ?? cleanTitle)
            MediaManager.shared.statusMessage = "Downloading \(cleanTitle)..."
            let session = ephemeralDataSession
            let asyncTask = Task {
                defer {
                    beginFinalization()
                    activeAsyncTasks.removeValue(forKey: downloadID)
                    activeDownloads.removeAll { $0.id == downloadID }
                    clearActiveDownloadTracking(id: downloadID)
                    endFinalization()
                }
                let pageRef = pageURL ?? headers?["Referer"].flatMap(URL.init(string:))
                guard let tempFile = await fetchTempFile(from: normalizedURL, ext: inferredExt, headers: mergedHeaders, using: session, pageURL: pageRef, hasOtherStreams: !fallbackStreams.isEmpty, onProgress: { frac in
                    Task { @MainActor [weak self] in
                        self?.updateProgress(downloadID: downloadID, fraction: min(0.95, 0.02 + frac * 0.93))
                    }
                }) else {
                    if !Task.isCancelled {
                        tryNextFallbackOrFail(
                            fallbacks: fallbackStreams,
                            maxDurationMinutes: maxDurationMinutes,
                            destinationFolder: destinationFolder,
                            sourceURL: normalizedURL,
                            failureMessage: "Could not download stream for \(cleanTitle)."
                        )
                    }
                    return
                }
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: tempFile)
                    return
                }
                guard let validated = await validateDownloadedFileForImport(
                    at: tempFile,
                    expectedDurationSeconds: knownDurationSeconds,
                    requireAudio: true
                ) else {
                    try? FileManager.default.removeItem(at: tempFile)
                    tryNextFallbackOrFail(
                        fallbacks: fallbackStreams,
                        maxDurationMinutes: maxDurationMinutes,
                        destinationFolder: destinationFolder,
                        sourceURL: normalizedURL,
                        failureMessage: "Downloaded stream for \(cleanTitle) failed integrity check."
                    )
                    return
                }
                if let maxSec, validated.durationSeconds > maxSec {
                    try? FileManager.default.removeItem(at: tempFile)
                    recordFailedDownload(
                        sourceURL: normalizedURL,
                        message: "Skipped \"\(cleanTitle)\" (exceeds \(maxDurationMinutes) min limit)."
                    )
                    return
                }
                updateProgress(downloadID: downloadID, fraction: 0.98)
                let cleanVID = youtubeFallbackContextByURL[normalizedURL]?.videoID
                    ?? youtubeFallbackContextByURL[url]?.videoID
                let names = await Self.importNames(
                    from: (youtubeFallbackContextByURL[normalizedURL] ?? youtubeFallbackContextByURL[url])?.nameTask,
                    otherwise: ImportNames(title: title ?? cleanTitle, artist: artist, uploader: uploaderName, releaseTags: releaseTags)
                )
                let saveTitle = sanitizedTitle(names.title, fallbackURL: normalizedURL, defaultTitle: "Media")
                if let saved = MediaManager.shared.fastImportDownloadedFile(
                    from: tempFile,
                    preferredFileName: "\(saveTitle).\(inferredExt)",
                    title: names.title ?? cleanTitle,
                    artist: names.artist,
                    uploaderName: names.uploader,
                    releaseTags: names.releaseTags,
                    durationSeconds: validated.durationSeconds > 0 ? validated.durationSeconds : knownDurationSeconds,
                    sourceVideoID: cleanVID,
                    playlistID: nil,
                    inFolder: destinationFolder,
                    recordRecentOnSuccess: true,
                    autoAddTargetPlaylist: true,
                    enqueueSongID: true,
                    flushState: true,
                    isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
                ) {
                    recordCompletedDownload(saved, sourceURL: normalizedURL)
                } else {
                    try? FileManager.default.removeItem(at: tempFile)
                    tryNextFallbackOrFail(
                        fallbacks: fallbackStreams,
                        maxDurationMinutes: maxDurationMinutes,
                        destinationFolder: destinationFolder,
                        sourceURL: normalizedURL,
                        failureMessage: "Could not save cached media."
                    )
                }
                LocalMediaCacheProxy.shared.refreshCacheSize()
            }
            activeAsyncTasks[downloadID] = asyncTask
            return
        }

        if let maxSec, knownDurationSeconds == nil {
            let probeTask = Task {
                let probedDuration: Double? = await Task.detached(priority: .utility) {
                    if let info = FFmpegMediaService.probeMetadata(for: normalizedURL, headers: mergedHeaders),
                       let dur = info.durationSeconds, dur > 0 {
                        return dur
                    }
                    let asset = AVURLAsset(url: normalizedURL, options: ["AVURLAssetHTTPHeaderFieldsKey": mergedHeaders])
                    if let dur = try? await asset.load(.duration) {
                        let sec = CMTimeGetSeconds(dur)
                        if sec.isFinite, sec > 0 { return sec }
                    }
                    return nil
                }.value

                if Task.isCancelled { return }
                if let probedDuration, probedDuration > maxSec {
                    activeDownloads.removeAll { $0.id == downloadID }
                    activeAsyncTasks.removeValue(forKey: downloadID)
                    recordFailedDownload(
                        sourceURL: normalizedURL,
                        message: "Skipped \"\(cleanTitle)\" (exceeds \(maxDurationMinutes) min limit)."
                    )
                    return
                }
                activeAsyncTasks.removeValue(forKey: downloadID)
                enqueueDirectDownloadTask(
                    downloadID: downloadID,
                    url: normalizedURL,
                    cleanTitle: cleanTitle,
                    artist: artist,
                    headers: mergedHeaders,
                    knownDurationSeconds: probedDuration ?? knownDurationSeconds,
                    maxDurationSeconds: maxSec,
                    maxDurationMinutes: maxDurationMinutes,
                    destinationFolder: destinationFolder,
                    fallbackStreams: fallbackStreams,
                    isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
                )
            }
            activeAsyncTasks[downloadID] = probeTask
            activeDownloads.append(BrowserDownloadItem(id: downloadID, title: cleanTitle, sourceURL: normalizedURL, progress: 0, isHLS: false))
            MediaManager.shared.statusMessage = "Checking \(cleanTitle)..."
            return
        }

        activeDownloads.append(BrowserDownloadItem(id: downloadID, title: cleanTitle, sourceURL: normalizedURL, progress: 0, isHLS: false))
        enqueueDirectDownloadTask(
            downloadID: downloadID,
            url: normalizedURL,
            cleanTitle: cleanTitle,
            artist: artist,
            headers: mergedHeaders,
            knownDurationSeconds: knownDurationSeconds,
            maxDurationSeconds: maxSec,
            maxDurationMinutes: maxDurationMinutes,
            destinationFolder: destinationFolder,
            fallbackStreams: fallbackStreams,
            isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
        )
    }

    func saveBlobData(
        _ data: Data,
        fileName: String,
        mimeType: String,
        maxDurationMinutes: Int = 0,
        destinationFolder: String = ""
    ) {
        guard !data.isEmpty else { return }
        let ext = Self.extensionFor(mimeType: mimeType, fallbackName: fileName)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).\(ext)")
        do {
            try data.write(to: tempURL, options: [.atomic])
            Task {
                if maxDurationMinutes > 0 {
                    let dur = await resolveLocalDuration(at: tempURL)
                    if let dur, dur > Double(maxDurationMinutes * 60) {
                        try? FileManager.default.removeItem(at: tempURL)
                        MediaManager.shared.errorMessage = "Skipped \"\(fileName)\" (exceeds \(maxDurationMinutes) min limit)."
                        return
                    }
                }
                let baseName = sanitizedTitle((fileName as NSString).deletingPathExtension, fallbackURL: tempURL, defaultTitle: "WebMedia")
                let preferredName = "\(baseName).\(ext)"
                if let saved = MediaManager.shared.importTemporaryFile(
                    from: tempURL,
                    preferredFileName: preferredName,
                    inFolder: destinationFolder
                ) {
                    let updated = MediaManager.shared.applyDownloadedMetadataAndPlaylist(for: saved, title: baseName, artist: nil)
                    recordCompletedDownload(updated, sourceURL: tempURL)
                }
            }
        } catch {
            recordFailedDownload(sourceURL: tempURL, message: "Could not save media: \(error.localizedDescription)")
        }
    }

    func resolveAndDownload(
        inputURLString: String,
        title: String? = nil,
        headers: [String: String]? = nil,
        maxDurationMinutes: Int = 0,
        destinationFolder: String = ""
    ) async {
        var normalized = inputURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalized.contains("://") {
            normalized = "https://\(normalized)"
        }
        guard let url = URL(string: normalized), url.scheme?.hasPrefix("http") == true else {
            recordFailedDownload(sourceURL: nil, message: "Please enter the correct link")
            return
        }
        isResolvingURL = true
        defer { isResolvingURL = false }

        if YouTubeStreamResolver.isYouTubeURL(url),
           let videoID = YouTubeStreamResolver.extractVideoID(from: url) {
            MediaManager.shared.statusMessage = "Resolving YouTube stream..."
            let cookieHeader: String?
            if let explicitCookie = headers?["Cookie"], !explicitCookie.isEmpty {
                cookieHeader = explicitCookie
            } else {
                cookieHeader = await BrowserYouTubeResolver.youtubeCookieHeader()
            }

            let ytResult = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                for: url,
                videoID: videoID,
                titleHint: title,
                cookiesHeader: cookieHeader,
                referer: headers?["Referer"] ?? url.absoluteString,
                allowAlternateUploadFallback: false
            )

            if let ytResult, !ytResult.streams.isEmpty {
                let ordered = YouTubeStreamResolver.orderedCacheStreams(from: ytResult.streams)
                if let primary = ordered.first {
                    let rawYTTitle: String = {
                        if !ytResult.title.isEmpty && ytResult.title != "YouTube Video" {
                            return ytResult.title
                        }
                        if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                            return t
                        }
                        return primary.title ?? "YouTube Video"
                    }()
                    // The name lookup (up to several web requests) runs while the audio downloads instead of before
                    // it. The name is only needed when the finished file is saved.
                    let rawChannel = ytResult.author ?? primary.author
                    let songDuration = ytResult.durationSeconds ?? primary.durationSeconds
                    let shortDescription = ytResult.shortDescription
                    let nameTask = Task.detached(priority: .userInitiated) {
                        await SongIdentificationService.resolveYouTubeTrackName(
                            rawTitle: rawYTTitle,
                            rawChannel: rawChannel,
                            shortDescription: shortDescription,
                            durationSeconds: songDuration,
                            videoID: videoID,
                            allowNetwork: true
                        )
                    }
                    let patchedPrimary = DetectedBrowserMedia(
                        url: primary.url,
                        pairedAudioURL: primary.pairedAudioURL,
                        isHLS: primary.isHLS,
                        isAudio: primary.isAudio,
                        title: rawYTTitle,
                        author: rawChannel,
                        uploader: nil,
                        releaseTags: nil,
                        qualityLabel: primary.qualityLabel,
                        referer: primary.referer,
                        customHeaders: primary.customHeaders,
                        durationSeconds: ytResult.durationSeconds ?? primary.durationSeconds,
                        isActivelyPlaying: primary.isActivelyPlaying
                    )
                    cacheMediaStream(
                        patchedPrimary,
                        fallbackStreams: Array(ordered.dropFirst()),
                        maxDurationMinutes: maxDurationMinutes,
                        destinationFolder: destinationFolder,
                        youTubeVideoID: videoID,
                        allowAlternateFallback: false,
                        nameTask: nameTask
                    )
                    return
                }
            }

            let errMsg = YouTubeStreamResolver.userFacingStreamErrorMessage(
                ytResult?.errorReason,
                fallback: "Could not resolve YouTube stream. Try opening the video in the Browser tab."
            )
            recordFailedDownload(sourceURL: url, message: errMsg)
            return
        }

        let mergedHeaders = enrichedHeaders(headers, for: url)
        if isHLSURL(url) {
            startHLSDownload(
                from: url,
                title: title,
                headers: mergedHeaders,
                maxDurationMinutes: maxDurationMinutes,
                destinationFolder: destinationFolder
            )
            return
        }

        var getReq = URLRequest(url: url)
        mergedHeaders.forEach { getReq.setValue($0.value, forHTTPHeaderField: $0.key) }

        guard let sniffed = await Self.streamingProbeRelay.sniffURL(
            request: getReq,
            session: Self.streamingProbeSession,
            maxInspectBytes: 2 * 1024 * 1024
        ) else {
            downloadDirectMedia(
                from: url,
                title: title,
                headers: mergedHeaders,
                maxDurationMinutes: maxDurationMinutes,
                destinationFolder: destinationFolder
            )
            return
        }

        let mime = sniffed.mime
        if mime.contains("mpegurl") {
            startHLSDownload(
                from: url,
                title: title,
                headers: mergedHeaders,
                maxDurationMinutes: maxDurationMinutes,
                destinationFolder: destinationFolder
            )
            return
        }

        if !mime.isEmpty && !mime.contains("html") && !mime.contains("text/plain") && !mime.contains("json") && !mime.contains("xml") && !mime.contains("xhtml") {
            downloadDirectMedia(
                from: url,
                title: title,
                headers: mergedHeaders,
                maxDurationMinutes: maxDurationMinutes,
                destinationFolder: destinationFolder
            )
            return
        }

        let buffered = sniffed.data
        let prefix = String(data: buffered.prefix(256), encoding: .utf8) ?? ""
        if mime.contains("mpegurl") || prefix.contains("#EXTM3U") {
            startHLSDownload(
                from: url,
                title: title,
                headers: mergedHeaders,
                maxDurationMinutes: maxDurationMinutes,
                destinationFolder: destinationFolder
            )
            return
        }

        if !mime.contains("html") && !mime.contains("xhtml") && !mime.contains("xml") {
            downloadDirectMedia(
                from: url,
                title: title,
                headers: mergedHeaders,
                maxDurationMinutes: maxDurationMinutes,
                destinationFolder: destinationFolder
            )
            return
        }

        let data = buffered

        guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            MediaManager.shared.errorMessage = "Could not read webpage HTML."
            return
        }

        let base = sniffed.finalURL
        if let extracted = extractMediaURL(from: html, baseURL: base) {
            let pageTitle = (title?.isEmpty == false ? title : nil) ?? extractTitle(from: html)
            var nextHeaders = enrichedHeaders(headers, for: extracted)
            nextHeaders["Referer"] = base.absoluteString
            if isHLSURL(extracted) {
                startHLSDownload(
                    from: extracted,
                    title: pageTitle,
                    headers: nextHeaders,
                    maxDurationMinutes: maxDurationMinutes,
                    destinationFolder: destinationFolder
                )
            } else {
                downloadDirectMedia(
                    from: extracted,
                    title: pageTitle,
                    headers: nextHeaders,
                    maxDurationMinutes: maxDurationMinutes,
                    destinationFolder: destinationFolder
                )
            }
        } else {
            MediaManager.shared.errorMessage = "No direct media URL found in page HTML. Open the page in Browser and press Play so the live stream detector picks it up."
        }
    }

    func cancelDownload(id: UUID) {
        activeAsyncTasks[id]?.cancel()
        activeAsyncTasks.removeValue(forKey: id)
        activeURLTasks[id]?.cancel()
        activeURLTasks.removeValue(forKey: id)
        downloadMeta.removeValue(forKey: id)
        activeDownloads.removeAll { $0.id == id }
        clearActiveDownloadTracking(id: id)
    }

    // MARK: - Private HLS Segment Downloader + FFmpeg Remuxer

    private func downloadHLSWithSegments(
        downloadID: UUID,
        playlistURL: URL,
        cleanTitle: String,
        artist: String?,
        uploaderName: String? = nil,
        releaseTags: [String]? = nil,
        minimumBitrate: Double?,
        headers: [String: String],
        knownDurationSeconds: Double? = nil,
        maxDurationSeconds: Double?,
        destinationFolder: String,
        audioOnly: Bool = false,
        isVerifiedCatalogMetadata: Bool = false
    ) async -> Bool {
        guard let output = await downloadHLSToTempFile(
            downloadID: downloadID,
            playlistURL: playlistURL,
            cleanTitle: cleanTitle,
            minimumBitrate: minimumBitrate,
            headers: headers,
            maxDurationSeconds: maxDurationSeconds,
            audioOnly: audioOnly
        ) else {
            return Task.isCancelled
        }
        if output.tooLong {
            return true
        }
        guard let tempURL = output.tempURL else { return false }

        guard let validated = await validateDownloadedFileForImport(
            at: tempURL,
            expectedDurationSeconds: knownDurationSeconds,
            requireAudio: true
        ) else {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }

        beginFinalization()
        defer { endFinalization() }
        let names = await Self.importNames(
            from: youtubeFallbackContextByURL[playlistURL]?.nameTask,
            otherwise: ImportNames(title: cleanTitle, artist: artist, uploader: uploaderName, releaseTags: releaseTags)
        )
        let saveTitle = sanitizedTitle(names.title, fallbackURL: playlistURL, defaultTitle: "Stream Video")
        activeDownloads.removeAll { $0.id == downloadID }
        let cleanVID = youtubeFallbackContextByURL[playlistURL]?.videoID
        if let saved = MediaManager.shared.fastImportDownloadedFile(
            from: tempURL,
            preferredFileName: "\(saveTitle).\(output.ext)",
            title: saveTitle,
            artist: names.artist,
            uploaderName: names.uploader,
            releaseTags: names.releaseTags,
            durationSeconds: validated.durationSeconds > 0 ? validated.durationSeconds : knownDurationSeconds,
            sourceVideoID: cleanVID,
            playlistID: nil,
            inFolder: destinationFolder,
            recordRecentOnSuccess: true,
            autoAddTargetPlaylist: true,
            enqueueSongID: true,
            flushState: true,
            isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
        ) {
            recordCompletedDownload(saved, sourceURL: playlistURL)
        } else {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
        LocalMediaCacheProxy.shared.refreshCacheSize()
        return true
    }

    private func downloadHLSToTempFile(
        downloadID: UUID,
        playlistURL: URL,
        cleanTitle: String,
        minimumBitrate: Double?,
        headers: [String: String],
        maxDurationSeconds: Double?,
        audioOnly: Bool
    ) async -> (tempURL: URL?, ext: String, tooLong: Bool)? {
        guard let initialText = await fetchText(from: playlistURL, headers: headers) else {
            return nil
        }

        let initialParsed = parseM3U8(text: initialText, baseURL: playlistURL)
        var parsedVideo = initialParsed
        var separateAudioURL: URL?

        if initialParsed.isMaster {
            guard let chosenVariant = Self.selectPreferredHLSVariant(
                from: initialParsed.variants,
                minimumBitrate: minimumBitrate,
                preferAudioOnly: audioOnly
            ) else { return nil }
            separateAudioURL = Self.preferredHLSAudioGroupURL(
                for: chosenVariant,
                variants: initialParsed.variants,
                audioGroupURLs: initialParsed.audioGroupURLs,
                audioOnly: audioOnly
            )
            // When downloading audio-only and a separate audio rendition exists, skip fetching the video playlist!
            if !(audioOnly && separateAudioURL != nil) {
                guard let chosenURL = chosenVariant.variantURL else { return nil }
                guard let subText = await fetchText(from: chosenURL, headers: headers) else { return nil }
                parsedVideo = parseM3U8(text: subText, baseURL: chosenURL)
            }
        }

        var parsedAudio: ParsedHLSMedia?
        if let separateAudioURL {
            guard let audioText = await fetchText(from: separateAudioURL, headers: headers) else {
                // Separate audio group was declared in master manifest — NEVER fall back to silent video-only!
                return nil
            }
            let candidate = parseM3U8(text: audioText, baseURL: separateAudioURL)
            guard !candidate.hasUnsupportedEncryption && !candidate.isLiveWithoutEndList && !candidate.segments.isEmpty else {
                return nil
            }
            parsedAudio = candidate
        }

        if audioOnly, let parsedAudio {
            if let maxDurationSeconds, parsedAudio.totalDuration > maxDurationSeconds {
                activeDownloads.removeAll { $0.id == downloadID }
                recordFailedDownload(
                    sourceURL: playlistURL,
                    message: "Skipped \"\(cleanTitle)\" (exceeds \(Int(maxDurationSeconds / 60)) min limit)."
                )
                return (nil, "m4a", true)
            }
        } else {
            if parsedVideo.hasUnsupportedEncryption || parsedVideo.isLiveWithoutEndList || parsedVideo.segments.isEmpty {
                return nil
            }
            if let maxDurationSeconds, parsedVideo.totalDuration > maxDurationSeconds {
                activeDownloads.removeAll { $0.id == downloadID }
                recordFailedDownload(
                    sourceURL: playlistURL,
                    message: "Skipped \"\(cleanTitle)\" (exceeds \(Int(maxDurationSeconds / 60)) min limit)."
                )
                return (nil, "mp4", true)
            }
        }

        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("hls_\(downloadID.uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        if audioOnly, let parsedAudio {
            guard let audioJoined = await downloadHLSSegmentSet(
                parsed: parsedAudio,
                workDir: workDir,
                filePrefix: "audio",
                headers: headers,
                downloadID: downloadID,
                progressBase: 0,
                progressSpan: 0.9,
                quickConcurrency: Self.audioSegmentsAtOnce
            ) else {
                // Separate audio download failed — abort instead of falling through to silent video-only!
                return nil
            }
            if audioJoined.ext == "mp3" {
                let movedMP3 = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp3")
                try? FileManager.default.moveItem(at: audioJoined.url, to: movedMP3)
                return (movedMP3, "mp3", false)
            }
            let m4aOut = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
            let remuxed = await Task.detached(priority: .userInitiated) {
                FFmpegMediaService.remuxAudioTrackToM4A(inputURL: audioJoined.url, outputURL: m4aOut)
            }.value
            if remuxed {
                return (m4aOut, "m4a", false)
            }
            try? FileManager.default.removeItem(at: m4aOut)
            // Never save unremuxed raw .ts transport stream as an audio track; fail cleanly so fallbacks run.
            if audioJoined.ext == "ts" {
                return nil
            }
            let movedAudio = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(audioJoined.ext)")
            try? FileManager.default.moveItem(at: audioJoined.url, to: movedAudio)
            return (movedAudio, audioJoined.ext, false)
        }

        let hasSeparateAudio = parsedAudio != nil
        var videoJoined: (url: URL, ext: String)?
        var audioJoined: (url: URL, ext: String)?

        if !audioOnly, let parsedAudio {
            let tracker = AdaptiveProgressTracker()
            async let videoTask = downloadHLSSegmentSet(
                parsed: parsedVideo,
                workDir: workDir,
                filePrefix: "video",
                headers: headers,
                downloadID: downloadID,
                progressBase: 0,
                progressSpan: 0.72,
                concurrency: 4,
                onFractionProgress: { [weak self] frac in
                    let combined = min(0.95, max(0, (tracker.update(video: frac) - 0.02) * (0.95 / 0.88)))
                    Task { @MainActor [weak self] in
                        self?.updateProgress(downloadID: downloadID, fraction: combined)
                    }
                }
            )
            async let audioTask = downloadHLSSegmentSet(
                parsed: parsedAudio,
                workDir: workDir,
                filePrefix: "audio",
                headers: headers,
                downloadID: downloadID,
                progressBase: 0,
                progressSpan: 0.23,
                concurrency: 4,
                onFractionProgress: { [weak self] frac in
                    let combined = min(0.95, max(0, (tracker.update(audio: frac) - 0.02) * (0.95 / 0.88)))
                    Task { @MainActor [weak self] in
                        self?.updateProgress(downloadID: downloadID, fraction: combined)
                    }
                }
            )
            videoJoined = await videoTask
            audioJoined = await audioTask
            if videoJoined == nil || audioJoined == nil {
                return nil
            }
        } else {
            videoJoined = await downloadHLSSegmentSet(
                parsed: parsedVideo,
                workDir: workDir,
                filePrefix: "video",
                headers: headers,
                downloadID: downloadID,
                progressBase: 0,
                progressSpan: hasSeparateAudio ? 0.72 : 0.95
            )
            guard videoJoined != nil else {
                return nil
            }
        }

        guard let videoJoined else { return nil }

        if videoJoined.ext == "mp3" && audioJoined == nil {
            let movedMP3 = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp3")
            try? FileManager.default.moveItem(at: videoJoined.url, to: movedMP3)
            return (movedMP3, "mp3", false)
        }

        if audioOnly {
            let m4aOut = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
            let remuxed = await Task.detached(priority: .userInitiated) {
                FFmpegMediaService.remuxAudioTrackToM4A(inputURL: videoJoined.url, outputURL: m4aOut)
            }.value
            if remuxed {
                return (m4aOut, "m4a", false)
            }
            try? FileManager.default.removeItem(at: m4aOut)
            if videoJoined.ext == "ts" {
                return nil
            }
        }

        let finalMP4URL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        let finalOK: Bool
        if let audioJoined {
            let muxOK = await Task.detached(priority: .userInitiated) {
                FFmpegMediaService.muxVideoAndAudioToMP4(videoURL: videoJoined.url, audioURL: audioJoined.url, outputURL: finalMP4URL)
            }.value
            if muxOK {
                finalOK = true
            } else {
                try? FileManager.default.removeItem(at: finalMP4URL)
                return nil
            }
        } else {
            finalOK = await Task.detached(priority: .userInitiated) {
                FFmpegMediaService.remuxToMP4(inputURL: videoJoined.url, outputURL: finalMP4URL)
            }.value
        }

        if finalOK {
            return (finalMP4URL, "mp4", false)
        }
        try? FileManager.default.removeItem(at: finalMP4URL)
        if videoJoined.ext == "ts" {
            return nil
        }
        let moved = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(videoJoined.ext)")
        try? FileManager.default.moveItem(at: videoJoined.url, to: moved)
        return (moved, videoJoined.ext, false)
    }

    nonisolated private static func downloadSingleHLSSegment(
        index i: Int,
        seg: ParsedHLSMedia.Segment,
        keyData: Data?,
        workDir: URL,
        filePrefix: String,
        headers: [String: String],
        session: URLSession,
        fallbackPageURL: URL?,
        quick: Bool = false
    ) async -> (Int, URL?) {
        let requestedByteRange: (start: Int64, end: Int64)? = {
            guard let len = seg.byteRangeLength, len > 0, let off = seg.byteRangeOffset, off >= 0 else { return nil }
            return (off, off + len - 1)
        }()
        for attempt in 0..<2 {
            var req = URLRequest(url: seg.url)
            headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
            if let br = requestedByteRange {
                req.setValue("bytes=\(br.start)-\(br.end)", forHTTPHeaderField: "Range")
            }
            req.timeoutInterval = 22
            var fetchedData: Data?
            if let (data, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               !data.isEmpty {
                let mime = http.mimeType?.lowercased() ?? ""
                let badMime = mime.contains("html") || mime.contains("json") || mime.contains("xml")
                    || mime.contains("mpegurl") || mime.contains("yt-ump") || mime.contains("sabr")
                let expectedLen = http.expectedContentLength
                let lenOK = expectedLen <= 0 || Int64(data.count) == expectedLen
                let byteRangeOK: Bool = {
                    guard let br = requestedByteRange else { return true }
                    let expectedSlice = br.end - br.start + 1
                    return http.statusCode == 206 && Int64(data.count) == expectedSlice
                }()
                if !badMime && lenOK && byteRangeOK && !Self.isInvalidMediaPayloadHeader(data) {
                    fetchedData = data
                }
            } else if !quick, requestedByteRange == nil, seg.url.host?.lowercased().contains("googlevideo.com") == true {
                let isBackgrounded = await MainActor.run { UIApplication.shared.applicationState == .background }
                if !isBackgrounded,
                   let browserData = await BrowserYouTubeResolver.shared.fetchDataInBrowser(url: seg.url, pageURL: fallbackPageURL),
                   !browserData.isEmpty,
                   !Self.isInvalidMediaPayloadHeader(browserData) {
                    fetchedData = browserData
                }
            }
            guard let rawData = fetchedData, !rawData.isEmpty else {
                if attempt == 0, !quick {
                    try? await Task.sleep(for: .milliseconds(200))
                    continue
                }
                return (i, nil)
            }
            let plainData: Data
            if seg.keyMethod == "AES-128", let keyData {
                let iv = seg.ivData ?? Self.defaultHLSIV(sequence: seg.sequence)
                guard let decrypted = Self.decryptAES128CBC(rawData, key: keyData, iv: iv) else {
                    return (i, nil)
                }
                plainData = decrypted
            } else {
                plainData = rawData
            }
            let partURL = workDir.appendingPathComponent(String(format: "%@_seg_%05d.bin", filePrefix, i))
            do {
                try plainData.write(to: partURL)
                return (i, partURL)
            } catch {
                return (i, nil)
            }
        }
        return (i, nil)
    }

    private func downloadHLSSegmentSet(
        parsed: ParsedHLSMedia,
        workDir: URL,
        filePrefix: String,
        headers: [String: String],
        downloadID: UUID,
        progressBase: Double,
        progressSpan: Double,
        concurrency maxConcurrency: Int = 6,
        quickConcurrency: Int = 0,
        onFractionProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> (url: URL, ext: String)? {
        var initData: Data?
        if let mapURL = parsed.mapURL {
            let mapRange: (start: Int64, end: Int64)? = {
                guard let len = parsed.mapByteRangeLength, len > 0, let off = parsed.mapByteRangeOffset, off >= 0 else { return nil }
                return (off, off + len - 1)
            }()
            initData = await fetchBinary(from: mapURL, headers: headers, byteRange: mapRange, allowText: false)
            if initData == nil { return nil }
        }

        var keyCache: [URL: Data] = [:]
        for seg in parsed.segments {
            if Task.isCancelled { return nil }
            if let keyURI = seg.keyURI, seg.keyMethod == "AES-128", keyCache[keyURI] == nil {
                guard let k = await fetchBinary(from: keyURI, headers: headers, allowText: true), k.count == 16 else {
                    return nil
                }
                keyCache[keyURI] = k
            }
        }

        let segments = parsed.segments
        let totalCount = segments.count
        var segmentFiles = Array<URL?>(repeating: nil, count: totalCount)
        var completedCount = 0
        let session = ephemeralDataSession

        var lastReportedCompleted = 0
        let fallbackPageURL = headers["Referer"].flatMap(URL.init(string:))

        /// Fetches every segment still missing. A quick pass stops asking for more at the first refusal.
        func runPass(width: Int, quick: Bool) async -> Bool {
            let missing = segmentFiles.indices.filter { segmentFiles[$0] == nil }
            guard !missing.isEmpty else { return true }
            return await withTaskGroup(of: (Int, URL?).self) { group -> Bool in
                var next = 0
                var allOK = true
                func addNext() {
                    guard next < missing.count else { return }
                    let i = missing[next]
                    next += 1
                    let seg = segments[i]
                    let keyData = seg.keyURI.flatMap { keyCache[$0] }
                    group.addTask {
                        await Self.downloadSingleHLSSegment(
                            index: i,
                            seg: seg,
                            keyData: keyData,
                            workDir: workDir,
                            filePrefix: filePrefix,
                            headers: headers,
                            session: session,
                            fallbackPageURL: fallbackPageURL,
                            quick: quick
                        )
                    }
                }
                for _ in 0..<max(1, width) { addNext() }
                for await (idx, fileURL) in group {
                    if Task.isCancelled {
                        activeDownloads.removeAll { $0.id == downloadID }
                        group.cancelAll()
                        return false
                    }
                    guard let fileURL else {
                        allOK = false
                        if quick { continue }
                        group.cancelAll()
                        return false
                    }
                    segmentFiles[idx] = fileURL
                    completedCount += 1
                    if completedCount - lastReportedCompleted >= 2 || completedCount == totalCount {
                        lastReportedCompleted = completedCount
                        let rawFrac = Double(completedCount) / Double(max(1, totalCount))
                        if let onFractionProgress {
                            onFractionProgress(rawFrac)
                        } else {
                            updateProgress(downloadID: downloadID, fraction: progressBase + rawFrac * progressSpan)
                        }
                    }
                    if allOK { addNext() }
                }
                return allOK
            }
        }

        var allSegmentsOK = false
        if quickConcurrency > 0 {
            allSegmentsOK = await runPass(width: quickConcurrency, quick: true)
            if Task.isCancelled { return nil }
        }
        if !allSegmentsOK {
            allSegmentsOK = await runPass(width: maxConcurrency, quick: false)
        }

        if !allSegmentsOK {
            return nil
        }

        let orderedParts = segmentFiles.compactMap { $0 }
        guard orderedParts.count == totalCount else { return nil }

        let isFMP4 = initData != nil || segments.first?.url.pathExtension.lowercased() == "m4s"
        let isMP3Segs = segments.first?.url.path.lowercased().contains(".mp3") == true
        let joinedExt = isFMP4 ? "mp4" : (isMP3Segs ? "mp3" : "ts")
        let joinedURL = workDir.appendingPathComponent("\(filePrefix)_joined.\(joinedExt)")

        let joinedOK = await Task.detached(priority: .userInitiated) { () -> Bool in
            FileManager.default.createFile(atPath: joinedURL.path, contents: nil)
            guard let writeHandle = try? FileHandle(forWritingTo: joinedURL) else { return false }
            defer { try? writeHandle.close() }
            var expectedBytes: Int64 = 0
            do {
                if let initData {
                    try writeHandle.write(contentsOf: initData)
                    expectedBytes += Int64(initData.count)
                }
                for partURL in orderedParts {
                    let partData = try Data(contentsOf: partURL, options: [.mappedIfSafe])
                    guard !partData.isEmpty else { return false }
                    try writeHandle.write(contentsOf: partData)
                    expectedBytes += Int64(partData.count)
                }
            } catch {
                return false
            }
            let diskSize = (try? FileManager.default.attributesOfItem(atPath: joinedURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            return expectedBytes > 0 && diskSize == expectedBytes
        }.value
        guard joinedOK else { return nil }
        return (joinedURL, joinedExt)
    }

    private func startAppleAVAssetHLSDownload(
        from url: URL,
        cleanTitle: String,
        artist: String?,
        minimumBitrate: Double?,
        headers: [String: String],
        knownDurationSeconds: Double? = nil,
        maxDurationSeconds: Double?,
        maxDurationMinutes: Int = 0,
        destinationFolder: String,
        fallbackStreams: [DetectedBrowserMedia] = [],
        isVerifiedCatalogMetadata: Bool = false
    ) {
        let downloadID = UUID()
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        var taskOptions: [String: Any] = [:]
        if let minimumBitrate, minimumBitrate > 0 {
            taskOptions[AVAssetDownloadTaskMinimumRequiredMediaBitrateKey] = NSNumber(value: minimumBitrate)
        }

        guard let task = hlsSession.makeAssetDownloadTask(
            asset: asset,
            assetTitle: cleanTitle,
            assetArtworkData: nil,
            options: taskOptions.isEmpty ? nil : taskOptions
        ) else {
            tryNextFallbackOrFail(
                fallbacks: fallbackStreams,
                maxDurationMinutes: maxDurationMinutes,
                destinationFolder: destinationFolder,
                sourceURL: url,
                failureMessage: "Could not start HLS download."
            )
            return
        }

        downloadMeta[downloadID] = DownloadMeta(
            title: cleanTitle,
            artist: artist,
            sourceURL: url,
            knownDurationSeconds: knownDurationSeconds,
            maxDurationSeconds: maxDurationSeconds,
            maxDurationMinutes: maxDurationMinutes,
            isHLS: true,
            destinationFolder: destinationFolder,
            fallbackStreams: fallbackStreams,
            userAgent: headers["User-Agent"] ?? Self.browserUserAgent,
            hadRefererOrCookie: false,
            didRetryHeaderless: false,
            isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
        )
        taskToDownloadID[task.taskIdentifier] = downloadID
        activeURLTasks[downloadID] = task
        activeDownloads.append(BrowserDownloadItem(id: downloadID, title: cleanTitle, sourceURL: url, progress: 0, isHLS: true))
        task.resume()
        MediaManager.shared.statusMessage = "Downloading \(cleanTitle)..."
    }

    private func enqueueDirectDownloadTask(
        downloadID: UUID,
        url: URL,
        cleanTitle: String,
        artist: String?,
        headers: [String: String],
        knownDurationSeconds: Double? = nil,
        maxDurationSeconds: Double?,
        maxDurationMinutes: Int = 0,
        destinationFolder: String,
        fallbackStreams: [DetectedBrowserMedia] = [],
        didRetryHeaderless: Bool = false,
        isVerifiedCatalogMetadata: Bool = false
    ) {
        downloadMeta[downloadID] = DownloadMeta(
            title: cleanTitle,
            artist: artist,
            sourceURL: url,
            knownDurationSeconds: knownDurationSeconds,
            maxDurationSeconds: maxDurationSeconds,
            maxDurationMinutes: maxDurationMinutes,
            isHLS: false,
            destinationFolder: destinationFolder,
            fallbackStreams: fallbackStreams,
            userAgent: headers["User-Agent"] ?? Self.browserUserAgent,
            hadRefererOrCookie: headers["Referer"] != nil || headers["Cookie"] != nil || headers["Origin"] != nil,
            didRetryHeaderless: didRetryHeaderless,
            isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
        )

        var request = URLRequest(url: url)
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }

        let task = browserSession.downloadTask(with: request)
        taskToDownloadID[task.taskIdentifier] = downloadID
        activeURLTasks[downloadID] = task
        task.resume()
        MediaManager.shared.statusMessage = "Downloading \(cleanTitle)..."
    }

    // MARK: - M3U8 Parser & Crypto

    private func fetchText(from url: URL, headers: [String: String]) async -> String? {
        guard let data = await fetchBinary(from: url, headers: headers, allowText: true) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    private func fetchBinary(
        from url: URL,
        headers: [String: String],
        byteRange: (start: Int64, end: Int64)? = nil,
        allowText: Bool = false
    ) async -> Data? {
        var req = URLRequest(url: url)
        headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        if let br = byteRange {
            req.setValue("bytes=\(br.start)-\(br.end)", forHTTPHeaderField: "Range")
        }
        req.timeoutInterval = 20
        if let (data, resp) = try? await ephemeralDataSession.data(for: req),
           let http = resp as? HTTPURLResponse,
           (200...299).contains(http.statusCode),
           !data.isEmpty {
            let expectedLen = http.expectedContentLength
            let lenOK = expectedLen <= 0 || Int64(data.count) == expectedLen
            let byteRangeOK: Bool = {
                guard let br = byteRange else { return true }
                return http.statusCode == 206 && Int64(data.count) == (br.end - br.start + 1)
            }()
            if lenOK && byteRangeOK {
                if !allowText {
                    let mime = http.mimeType?.lowercased() ?? ""
                    if mime.contains("html") || mime.contains("json") || mime.contains("xml") || mime.contains("mpegurl") || mime.contains("sabr") {
                        return nil
                    }
                    if Self.isInvalidMediaPayloadHeader(data) {
                        return nil
                    }
                }
                return data
            }
        }
        if UIApplication.shared.applicationState != .background,
           byteRange == nil,
           url.host?.lowercased().contains("googlevideo.com") == true || headers["Referer"] != nil {
            if let browserData = await BrowserYouTubeResolver.shared.fetchDataInBrowser(
                url: url,
                pageURL: headers["Referer"].flatMap(URL.init(string:))
            ), !browserData.isEmpty {
                if !allowText && Self.isInvalidMediaPayloadHeader(browserData) {
                    return nil
                }
                return browserData
            }
        }
        return nil
    }

    private func parseM3U8(text: String, baseURL: URL) -> ParsedHLSMedia {
        Self.parseM3U8Static(text: text, baseURL: baseURL)
    }

    nonisolated private static func parseByteRangeSpec(_ raw: String, previousEnd: Int64) -> (length: Int64, offset: Int64)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "@", maxSplits: 1)
        guard let length = Int64(parts[0]), length > 0 else { return nil }
        if parts.count == 2 {
            guard let offset = Int64(parts[1]), offset >= 0 else { return nil }
            return (length, offset)
        }
        return (length, max(0, previousEnd))
    }

    nonisolated private static func parseM3U8Static(text: String, baseURL: URL) -> ParsedHLSMedia {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }) {
            var audioGroupURLs: [String: URL] = [:]
            var audioGroupBestPriority: [String: Int] = [:]
            for line in lines where line.hasPrefix("#EXT-X-MEDIA:") {
                let attrs = Self.parseM3U8Attributes(String(line.dropFirst("#EXT-X-MEDIA:".count)))
                guard attrs["TYPE"]?.uppercased() == "AUDIO",
                      let groupID = attrs["GROUP-ID"], !groupID.isEmpty,
                      let rawURI = attrs["URI"],
                      let resolvedAudio = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL else {
                    continue
                }
                let isDefault = attrs["DEFAULT"]?.uppercased() == "YES"
                let isAutoSelect = attrs["AUTOSELECT"]?.uppercased() == "YES"
                let characteristics = (attrs["CHARACTERISTICS"] ?? "").lowercased()
                let isDescriptive = characteristics.contains("describes-video") || characteristics.contains("accessibility")
                let priority = (isDefault ? 4 : 0) + (isAutoSelect ? 2 : 0) + (isDescriptive ? 0 : 1)
                if priority > (audioGroupBestPriority[groupID] ?? -1) {
                    audioGroupURLs[groupID] = resolvedAudio
                    audioGroupBestPriority[groupID] = priority
                }
            }

            var variants: [HLSQualityVariant] = []
            var seen = Set<String>()
            var idx = 0
            while idx < lines.count {
                let line = lines[idx]
                if line.hasPrefix("#EXT-X-STREAM-INF:") {
                    let attrs = Self.parseM3U8Attributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                    var j = idx + 1
                    while j < lines.count && (lines[j].isEmpty || lines[j].hasPrefix("#")) {
                        j += 1
                    }
                    if j < lines.count, let resolved = URL(string: lines[j], relativeTo: baseURL)?.absoluteURL {
                        let bandwidth = Double(attrs["BANDWIDTH"] ?? attrs["AVERAGE-BANDWIDTH"] ?? "") ?? 0
                        var w = 0
                        var h = 0
                        if let res = attrs["RESOLUTION"] {
                            let dims = res.lowercased().split(separator: "x")
                            if dims.count == 2 {
                                w = Int(dims[0]) ?? 0
                                h = Int(dims[1]) ?? 0
                            }
                        }
                        let mbps = bandwidth > 0 ? String(format: "%.1f Mbps", bandwidth / 1_000_000.0) : ""
                        let resLabel = h > 0 ? "\(h)p" : (attrs["NAME"] ?? "Quality \(variants.count + 1)")
                        let label = mbps.isEmpty ? resLabel : "\(resLabel) • \(mbps)"
                        let audioGroupID = attrs["AUDIO"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let codecsAttr = attrs["CODECS"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        // Include audioGroupID and codecs in the dedup key: YouTube's HLS master playlist emits
                        // the SAME video URL twice — first paired with HE-AAC (group 233, mp4a.40.5, 48kbps)
                        // and second paired with AAC-LC (group 234, mp4a.40.2, 128kbps). Deduping by URL alone
                        // silently dropped every AAC-LC variant and forced HE-AAC SBR downloads!
                        let dedupKey = "\(resolved.absoluteString)|\(audioGroupID ?? "")|\(codecsAttr.lowercased())"
                        if seen.insert(dedupKey).inserted {
                            variants.append(
                                HLSQualityVariant(
                                    id: "m\(variants.count)",
                                    label: label,
                                    width: w,
                                    height: h,
                                    peakBitrate: bandwidth,
                                    variantURL: resolved,
                                    audioGroupID: audioGroupID?.isEmpty == false ? audioGroupID : nil,
                                    codecs: codecsAttr.isEmpty ? nil : codecsAttr
                                )
                            )
                        }
                    }
                    idx = j + 1
                    continue
                }
                idx += 1
            }
            variants.sort {
                if $0.height != $1.height { return $0.height > $1.height }
                return $0.peakBitrate > $1.peakBitrate
            }
            return ParsedHLSMedia(
                isMaster: true,
                variants: variants,
                audioGroupURLs: audioGroupURLs,
                mapURL: nil,
                mapByteRangeLength: nil,
                mapByteRangeOffset: nil,
                segments: [],
                totalDuration: 0,
                hasUnsupportedEncryption: false,
                isLiveWithoutEndList: false
            )
        }

        var segments: [ParsedHLSMedia.Segment] = []
        var mapURL: URL?
        var mapByteRangeLength: Int64?
        var mapByteRangeOffset: Int64?
        var mediaSequence = 0
        var hasEndList = false
        var hasUnsupportedEncryption = false
        var currentKeyMethod: String?
        var currentKeyURI: URL?
        var currentIVData: Data?
        var totalDuration = 0.0
        var pendingDuration = 0.0
        var pendingByteRange: (length: Int64, offset: Int64)?
        var lastByteRangeEnd: Int64 = 0
        var hasPendingSegment = false

        for line in lines {
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                mediaSequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
            } else if line == "#EXT-X-ENDLIST" {
                hasEndList = true
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = Self.parseM3U8Attributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let rawURI = attrs["URI"], let url = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL {
                    mapURL = url
                    if let rawBR = attrs["BYTERANGE"], let br = Self.parseByteRangeSpec(rawBR, previousEnd: 0) {
                        mapByteRangeLength = br.length
                        mapByteRangeOffset = br.offset
                    }
                }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let rawBR = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                if let br = Self.parseByteRangeSpec(rawBR, previousEnd: lastByteRangeEnd) {
                    pendingByteRange = br
                    lastByteRangeEnd = br.offset + br.length
                }
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = Self.parseM3U8Attributes(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = attrs["METHOD"]?.uppercased() ?? "NONE"
                if method == "NONE" {
                    currentKeyMethod = nil
                    currentKeyURI = nil
                    currentIVData = nil
                } else if method == "AES-128" {
                    currentKeyMethod = method
                    currentKeyURI = attrs["URI"].flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }
                    currentIVData = attrs["IV"].flatMap { Self.parseHexData($0) }
                } else {
                    hasUnsupportedEncryption = true
                }
            } else if line.hasPrefix("#EXTINF:") {
                let rawDur = line.dropFirst("#EXTINF:".count).split(separator: ",").first.map(String.init) ?? "0"
                pendingDuration = Double(rawDur) ?? 0
                hasPendingSegment = true
            } else if line.hasPrefix("#") {
                continue
            } else if hasPendingSegment {
                hasPendingSegment = false
                let segByteRange = pendingByteRange
                pendingByteRange = nil
                if let segURL = URL(string: line, relativeTo: baseURL)?.absoluteURL {
                    let seq = mediaSequence + segments.count
                    segments.append(
                        ParsedHLSMedia.Segment(
                            url: segURL,
                            duration: pendingDuration,
                            sequence: seq,
                            keyMethod: currentKeyMethod,
                            keyURI: currentKeyURI,
                            ivData: currentIVData,
                            byteRangeLength: segByteRange?.length,
                            byteRangeOffset: segByteRange?.offset
                        )
                    )
                    totalDuration += pendingDuration
                }
            }
        }

        return ParsedHLSMedia(
            isMaster: false,
            variants: [],
            audioGroupURLs: [:],
            mapURL: mapURL,
            mapByteRangeLength: mapByteRangeLength,
            mapByteRangeOffset: mapByteRangeOffset,
            segments: segments,
            totalDuration: totalDuration,
            hasUnsupportedEncryption: hasUnsupportedEncryption,
            isLiveWithoutEndList: !hasEndList
        )
    }

    nonisolated private static func isDeprioritizedHLSAudioCodec(_ rawCodecs: String?) -> Bool {
        let lower = rawCodecs?.lowercased() ?? ""
        return lower.contains("mp4a.40.5")
            || lower.contains("mp4a.40.29")
            || lower.contains("ec-3")
            || lower.contains("ac-3")
    }

    nonisolated static func isMP4CompatibleHLSVideoVariant(_ variant: HLSQualityVariant) -> Bool {
        guard let rawCodecs = variant.codecs?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawCodecs.isEmpty else {
            return true
        }
        if rawCodecs.contains("vp09") || rawCodecs.contains("vp9") || rawCodecs.contains("vp08") || rawCodecs.contains("av01") {
            return false
        }
        return rawCodecs.contains("avc1") || rawCodecs.contains("hvc1") || rawCodecs.contains("hev1") || rawCodecs.contains("mp4v") || rawCodecs.contains("mp4a")
    }

    nonisolated static func selectPreferredHLSVariant(
        from variants: [HLSQualityVariant],
        minimumBitrate: Double? = nil,
        preferAudioOnly: Bool = false
    ) -> HLSQualityVariant? {
        guard !variants.isEmpty else { return nil }
        if let minimumBitrate, minimumBitrate > 0 {
            return variants.min { abs($0.peakBitrate - minimumBitrate) < abs($1.peakBitrate - minimumBitrate) }
        }
        let capped = variants.filter { $0.height == 0 || $0.height <= 1080 }
        let basePool = capped.isEmpty ? variants : capped
        let compatible = basePool.filter { isMP4CompatibleHLSVideoVariant($0) }
        let pool = compatible.isEmpty ? basePool : compatible
        return pool.max { lhs, rhs in
            let lhsAACLC = !isDeprioritizedHLSAudioCodec(lhs.codecs)
            let rhsAACLC = !isDeprioritizedHLSAudioCodec(rhs.codecs)
            if preferAudioOnly && lhsAACLC != rhsAACLC {
                return !lhsAACLC && rhsAACLC
            }
            if lhs.height != rhs.height {
                return lhs.height < rhs.height
            }
            if lhsAACLC != rhsAACLC {
                return !lhsAACLC && rhsAACLC
            }
            return lhs.peakBitrate < rhs.peakBitrate
        }
    }

    /// Selects the highest-compatibility AAC-LC separate audio group URL from a master HLS manifest,
    /// avoiding HE-AAC SBR (group 233 / mp4a.40.5 / mp4a.40.29 / ec-3 / ac-3) whenever an AAC-LC group exists.
    nonisolated static func preferredHLSAudioGroupURL(
        for chosenVariant: HLSQualityVariant,
        variants: [HLSQualityVariant],
        audioGroupURLs: [String: URL],
        audioOnly: Bool
    ) -> URL? {
        guard !audioGroupURLs.isEmpty else { return nil }
        let chosenIsDeprioritized = isDeprioritizedHLSAudioCodec(chosenVariant.codecs)
        if !chosenIsDeprioritized, let groupID = chosenVariant.audioGroupID, let url = audioGroupURLs[groupID] {
            return url
        }
        // If chosen variant uses HE-AAC/AC-3 or has no audioGroupID, look for an AAC-LC variant's group.
        if let aacLCVariant = variants.first(where: { variant in
            guard let gid = variant.audioGroupID, audioGroupURLs[gid] != nil else { return false }
            let codecs = variant.codecs?.lowercased() ?? ""
            return codecs.contains("mp4a.40.2") || (!codecs.isEmpty && !isDeprioritizedHLSAudioCodec(codecs))
        }), let gid = aacLCVariant.audioGroupID, let url = audioGroupURLs[gid] {
            if audioOnly || chosenVariant.audioGroupID == nil || chosenIsDeprioritized {
                return url
            }
        }
        if let groupID = chosenVariant.audioGroupID, let url = audioGroupURLs[groupID] {
            return url
        }
        // Deterministic fallback: prefer non-233 / higher numeric group IDs (e.g. "234" over "233", "1000" over "99").
        let sortedKeys = audioGroupURLs.keys.sorted { lhs, rhs in
            let lIs233 = lhs == "233" || lhs.hasPrefix("233")
            let rIs233 = rhs == "233" || rhs.hasPrefix("233")
            if lIs233 != rIs233 { return !lIs233 }
            if let li = Int(lhs), let ri = Int(rhs), li != ri {
                return li > ri
            }
            return lhs > rhs
        }
        return sortedKeys.first.flatMap { audioGroupURLs[$0] }
    }

    /// Testable helper that parses a master M3U8 manifest and returns the chosen variant + separate audio URL.
    nonisolated static func resolveMasterHLSAudioSelection(
        manifestText: String,
        baseURL: URL,
        audioOnly: Bool
    ) -> (variant: HLSQualityVariant?, audioURL: URL?) {
        let parsed = parseM3U8Static(text: manifestText, baseURL: baseURL)
        guard parsed.isMaster,
              let chosen = selectPreferredHLSVariant(from: parsed.variants, preferAudioOnly: audioOnly) else {
            return (nil, nil)
        }
        let audioURL = preferredHLSAudioGroupURL(
            for: chosen,
            variants: parsed.variants,
            audioGroupURLs: parsed.audioGroupURLs,
            audioOnly: audioOnly
        )
        return (chosen, audioURL)
    }

    nonisolated private static func parseM3U8Attributes(_ input: String) -> [String: String] {
        var dict: [String: String] = [:]
        let pattern = #"([A-Z0-9-]+)=("[^"]*"|[^,]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return dict }
        let matches = regex.matches(in: input, range: NSRange(input.startIndex..., in: input))
        for m in matches {
            guard let kRange = Range(m.range(at: 1), in: input),
                  let vRange = Range(m.range(at: 2), in: input) else { continue }
            let key = String(input[kRange]).uppercased()
            var val = String(input[vRange])
            if val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2 {
                val = String(val.dropFirst().dropLast())
            }
            dict[key] = val
        }
        return dict
    }

    nonisolated private static func defaultHLSIV(sequence: Int) -> Data {
        var iv = Data(count: 16)
        var bigEndianSeq = UInt64(max(0, sequence)).bigEndian
        withUnsafeBytes(of: &bigEndianSeq) { bytes in
            iv.replaceSubrange(8..<16, with: bytes)
        }
        return iv
    }

    nonisolated private static func parseHexData(_ raw: String) -> Data? {
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.lowercased().hasPrefix("0x") { hex = String(hex.dropFirst(2)) }
        if hex.count < 32 { hex = String(repeating: "0", count: 32 - hex.count) + hex }
        guard hex.count == 32 else { return nil }
        var data = Data()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data
    }

    nonisolated private static func decryptAES128CBC(_ encrypted: Data, key: Data, iv: Data) -> Data? {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128 else { return nil }
        let outLength = encrypted.count + kCCBlockSizeAES128
        var outData = Data(count: outLength)
        var numBytesDecrypted: size_t = 0

        let status = outData.withUnsafeMutableBytes { outPtr in
            encrypted.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress,
                            kCCKeySizeAES128,
                            ivPtr.baseAddress,
                            inPtr.baseAddress,
                            encrypted.count,
                            outPtr.baseAddress,
                            outLength,
                            &numBytesDecrypted
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        outData.removeSubrange(numBytesDecrypted..<outData.count)
        return outData
    }

    // MARK: - Helpers

    private func isHLSURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        let lower = url.absoluteString.lowercased()
        return ext == "m3u8" || lower.contains(".m3u8") || lower.contains("/manifest/hls")
    }

    private func cleanedStreamURLIfRangeFragment(_ url: URL) -> URL {
        if url.host?.lowercased().contains("googlevideo.com") == true {
            return YouTubeStreamResolver.cleanGooglevideoURL(url)
        }
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems, !items.isEmpty else {
            return url
        }
        let filtered = items.filter { item in
            let name = item.name.lowercased()
            return name != "bytestart" && name != "byteend"
        }
        guard filtered.count != items.count else { return url }
        comps.queryItems = filtered.isEmpty ? nil : filtered
        return comps.url ?? url
    }

    private func enrichedHeaders(_ headers: [String: String]?, for url: URL) -> [String: String] {
        var merged = headers ?? [:]
        let existingUAKey = merged.keys.first { $0.caseInsensitiveCompare("User-Agent") == .orderedSame }
        let uaValue = existingUAKey.flatMap { merged[$0] } ?? Self.browserUserAgent
        if existingUAKey == nil {
            merged["User-Agent"] = uaValue
        }
        if uaValue.hasPrefix("com.google.") {
            // Native InnerTube client streams (IOS / ANDROID) must not receive browser Referer/Origin/Cookie headers.
            for k in Array(merged.keys) where k.caseInsensitiveCompare("Referer") == .orderedSame
                || k.caseInsensitiveCompare("Origin") == .orderedSame
                || k.caseInsensitiveCompare("Cookie") == .orderedSame {
                merged.removeValue(forKey: k)
            }
        }
        if !merged.keys.contains(where: { $0.caseInsensitiveCompare("Accept") == .orderedSame }) {
            merged["Accept"] = "*/*"
        }
        _ = url
        return merged
    }

    private func validateDownloadedFileForImport(
        at url: URL,
        expectedDurationSeconds: Double?,
        requireAudio: Bool = true
    ) async -> FFmpegMediaService.ValidatedMediaResult? {
        await Task.detached(priority: .userInitiated) {
            FFmpegMediaService.validateDownloadedMedia(
                at: url,
                expectedDurationSeconds: expectedDurationSeconds,
                requireAudio: requireAudio,
                autoRepairInflatedAAC: true
            )
        }.value
    }

    private func resolveLocalDuration(at url: URL) async -> Double? {
        if let ffDur = await Task.detached(priority: .utility, operation: {
            FFmpegMediaService.probeMetadata(for: url)?.durationSeconds
        }).value, ffDur.isFinite, ffDur > 0 {
            return ffDur
        }
        let asset = AVURLAsset(url: url)
        if let dur = try? await asset.load(.duration) {
            let sec = CMTimeGetSeconds(dur)
            if sec.isFinite, sec > 0 { return sec }
        }
        return nil
    }

    private func updateProgress(downloadID: UUID, fraction: Double) {
        guard let idx = activeDownloads.firstIndex(where: { $0.id == downloadID }) else { return }
        activeDownloads[idx].progress = min(max(fraction, 0), 1)
    }

    private func extractTitle(from html: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "<title[^>]*>([\\s\\S]*?)</title>", options: [.caseInsensitive]),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html) else {
            return nil
        }
        return html[range].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func extractMediaURL(from html: String, baseURL: URL) -> URL? {
        let patterns = [
            "<meta[^>]+(?:property|name)=[\"'](?:og:video(?::secure_url|:url)?|og:audio(?::url)?|twitter:player:stream)[\"'][^>]+content=[\"']([^\"']+)[\"']",
            "<(?:video|audio|source)[^>]+(?:src|data-src)=[\"']([^\"']+)[\"']",
            "\"(?:hlsUrl|hls_url|video_url|videoUrl|stream_url|streamUrl|playUrl|mp4|src|file)\"\\s*:\\s*\"((?:https?:\\\\?/\\\\?/|/)[^\"']+)\"",
            "https?://[^\\s\"'<>\\\\]+\\.(?:m3u8|mp4|mov|m4v|mkv|webm|avi|flv|ts|mp3|m4a|aac|wav|flac|ogg|opus)(?:\\?[^\\s\"'<>\\\\]*)?"
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
            for match in matches {
                let groupIdx = match.numberOfRanges > 1 ? 1 : 0
                guard let range = Range(match.range(at: groupIdx), in: html) else { continue }
                let raw = String(html[range])
                    .replacingOccurrences(of: "\\/", with: "/")
                    .replacingOccurrences(of: "\\u002F", with: "/", options: .caseInsensitive)
                    .replacingOccurrences(of: "\\u0026", with: "&", options: .caseInsensitive)
                if raw.hasPrefix("blob:") || raw.hasPrefix("data:") { continue }
                if let resolved = URL(string: raw, relativeTo: baseURL)?.absoluteURL {
                    return resolved
                }
            }
        }
        return nil
    }

    private func sanitizedTitle(_ raw: String?, fallbackURL: URL, defaultTitle: String) -> String {
        let candidate = (raw?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? (fallbackURL.deletingPathExtension().lastPathComponent.isEmpty
                ? defaultTitle
                : fallbackURL.deletingPathExtension().lastPathComponent)
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = candidate.components(separatedBy: invalid).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? defaultTitle : String(cleaned.prefix(80))
    }

    fileprivate func updateProgress(taskIdentifier: Int, fraction: Double) {
        guard let id = taskToDownloadID[taskIdentifier],
              let idx = activeDownloads.firstIndex(where: { $0.id == id }) else { return }
        activeDownloads[idx].progress = min(max(fraction, 0), 1)
    }

    private func recordCompletedDownload(_ item: MediaItem, sourceURL: URL) {
        youtubeFallbackContextByURL.removeValue(forKey: sourceURL)
        youtubeFallbackContextByURL.removeValue(forKey: cleanedStreamURLIfRangeFragment(sourceURL))
        lastCompletedMediaItem = item
        lastCompletedCacheEvent = CompletedCacheEvent(eventID: UUID(), item: item, sourceURL: sourceURL)
    }

    private func recordFailedDownload(sourceURL: URL?, message: String) {
        DebugLogBuffer.shared.append("MJRM dl failed: \(message)")
        if let sourceURL {
            youtubeFallbackContextByURL.removeValue(forKey: sourceURL)
            youtubeFallbackContextByURL.removeValue(forKey: cleanedStreamURLIfRangeFragment(sourceURL))
        }
        MediaManager.shared.errorMessage = message
        lastFailedCacheEvent = FailedCacheEvent(eventID: UUID(), sourceURL: sourceURL, message: message)
    }

    private func tryNextFallbackOrFail(
        fallbacks: [DetectedBrowserMedia],
        maxDurationMinutes: Int,
        destinationFolder: String,
        sourceURL: URL?,
        failureMessage: String
    ) {
        let ctx: YouTubeFallbackContext? = sourceURL.flatMap { url in
            let clean = cleanedStreamURLIfRangeFragment(url)
            return youtubeFallbackContextByURL.removeValue(forKey: url)
                ?? youtubeFallbackContextByURL.removeValue(forKey: clean)
        }
        if let ctx {
            let vid = ctx.videoID
            Task { await YouTubeStreamResolver.invalidateCachedStreams(for: vid) }
        }
        if let next = fallbacks.first {
            let rest = Array(fallbacks.dropFirst())
            if let ctx {
                let cleanNext = cleanedStreamURLIfRangeFragment(next.url)
                youtubeFallbackContextByURL[next.url] = ctx
                youtubeFallbackContextByURL[cleanNext] = ctx
            }
            MediaManager.shared.statusMessage = "Trying alternate stream for \(next.title ?? "video")..."
            cacheMediaStream(
                next,
                fallbackStreams: rest,
                maxDurationMinutes: maxDurationMinutes,
                destinationFolder: destinationFolder,
                youTubeVideoID: ctx?.videoID,
                allowAlternateFallback: ctx?.allowAlternateFallback ?? false,
                isFallbackAttempt: true,
                isVerifiedCatalogMetadata: ctx?.isVerifiedCatalogMetadata ?? false
            )
            return
        }
        if let ctx, (!ctx.didRetryAlternateClients || !ctx.didRetryBrowserResolver), !ctx.videoID.isEmpty,
           let watchURL = URL(string: "https://www.youtube.com/watch?v=\(ctx.videoID)") {
            isResolvingFallback = true
            Task { @MainActor in
                defer { self.isResolvingFallback = false }
                MediaManager.shared.statusMessage = "Retrying alternate stream for \(ctx.title ?? "video")..."
                let attempted = ctx.attemptedURLs
                var nextDidAltClients = ctx.didRetryAlternateClients
                var nextDidBrowser = ctx.didRetryBrowserResolver
                var pickedResult: YouTubeResolvedResult?

                if !nextDidAltClients {
                    nextDidAltClients = true
                    if let apiResolved = await YouTubeStreamResolver.resolveStreams(
                        for: watchURL,
                        referer: watchURL.absoluteString,
                        bypassCache: true,
                        interactiveFast: false,
                        preferAlternateClients: true
                    ) {
                        let freshAPI = apiResolved.streams.filter { stream in
                            let clean = self.cleanedStreamURLIfRangeFragment(stream.url).absoluteString
                            return !attempted.contains(stream.url.absoluteString) && !attempted.contains(clean)
                        }
                        if !freshAPI.isEmpty {
                            pickedResult = YouTubeResolvedResult(
                                videoID: apiResolved.videoID,
                                title: apiResolved.title,
                                author: apiResolved.author,
                                durationSeconds: apiResolved.durationSeconds,
                                streams: freshAPI,
                                errorReason: nil
                            )
                        }
                    }
                }

                if pickedResult == nil, !nextDidBrowser {
                    nextDidBrowser = true
                    if let browserResolved = await BrowserYouTubeResolver.shared.resolveStreamsInBrowser(
                        videoID: ctx.videoID,
                        priorityLockTimeout: 4.0,
                        highPriority: true
                    ) {
                        let freshBrowser = browserResolved.result.streams.filter { stream in
                            let clean = self.cleanedStreamURLIfRangeFragment(stream.url).absoluteString
                            return !attempted.contains(stream.url.absoluteString) && !attempted.contains(clean)
                        }
                        if !freshBrowser.isEmpty {
                            pickedResult = YouTubeResolvedResult(
                                videoID: browserResolved.result.videoID,
                                title: browserResolved.result.title,
                                author: browserResolved.result.author,
                                durationSeconds: browserResolved.result.durationSeconds,
                                streams: freshBrowser,
                                errorReason: nil
                            )
                        }
                    }
                }

                if let resolved = pickedResult, !resolved.streams.isEmpty {
                    let ordered = YouTubeStreamResolver.orderedCacheStreams(from: resolved.streams)
                    if let rawFirst = ordered.first {
                        let first = DetectedBrowserMedia(
                            url: rawFirst.url,
                            pairedAudioURL: rawFirst.pairedAudioURL,
                            isHLS: rawFirst.isHLS,
                            isAudio: rawFirst.isAudio,
                            title: ctx.title ?? resolved.title,
                            author: ctx.author ?? resolved.author,
                            uploader: rawFirst.uploader,
                            releaseTags: rawFirst.releaseTags,
                            qualityLabel: rawFirst.qualityLabel,
                            referer: rawFirst.referer,
                            customHeaders: rawFirst.customHeaders,
                            durationSeconds: ctx.durationSeconds ?? resolved.durationSeconds,
                            isActivelyPlaying: rawFirst.isActivelyPlaying
                        )
                        let cleanFirst = self.cleanedStreamURLIfRangeFragment(first.url)
                        var updatedAttempted = attempted
                        updatedAttempted.insert(first.url.absoluteString)
                        updatedAttempted.insert(cleanFirst.absoluteString)
                        let marked = YouTubeFallbackContext(
                            videoID: ctx.videoID,
                            title: first.title,
                            author: first.author,
                            durationSeconds: first.durationSeconds,
                            allowAlternateFallback: ctx.allowAlternateFallback,
                            isVerifiedCatalogMetadata: ctx.isVerifiedCatalogMetadata,
                            didTryAlternate: ctx.didTryAlternate,
                            didRetryAlternateClients: nextDidAltClients,
                            didRetryBrowserResolver: nextDidBrowser,
                            attemptedURLs: updatedAttempted,
                            nameTask: ctx.nameTask
                        )
                        self.youtubeFallbackContextByURL[first.url] = marked
                        self.youtubeFallbackContextByURL[cleanFirst] = marked
                        self.cacheMediaStream(
                            first,
                            fallbackStreams: Array(ordered.dropFirst()),
                            maxDurationMinutes: maxDurationMinutes,
                            destinationFolder: destinationFolder,
                            youTubeVideoID: ctx.videoID,
                            allowAlternateFallback: ctx.allowAlternateFallback,
                            isFallbackAttempt: true,
                            isVerifiedCatalogMetadata: ctx.isVerifiedCatalogMetadata
                        )
                        return
                    }
                }
                if ctx.allowAlternateFallback, !ctx.didTryAlternate {
                    let altCtx = YouTubeFallbackContext(
                        videoID: ctx.videoID,
                        title: ctx.title,
                        author: ctx.author,
                        durationSeconds: ctx.durationSeconds,
                        allowAlternateFallback: true,
                        isVerifiedCatalogMetadata: ctx.isVerifiedCatalogMetadata,
                        didTryAlternate: false,
                        didRetryAlternateClients: nextDidAltClients,
                        didRetryBrowserResolver: nextDidBrowser,
                        attemptedURLs: attempted,
                        nameTask: ctx.nameTask
                    )
                    let syntheticKey = URL(string: "https://www.youtube.com/watch?v=\(ctx.videoID)") ?? sourceURL
                    if let key = syntheticKey {
                        self.youtubeFallbackContextByURL[key] = altCtx
                    }
                    self.tryNextFallbackOrFail(
                        fallbacks: [],
                        maxDurationMinutes: maxDurationMinutes,
                        destinationFolder: destinationFolder,
                        sourceURL: syntheticKey,
                        failureMessage: failureMessage
                    )
                    return
                }
                self.recordFailedDownload(sourceURL: sourceURL, message: failureMessage)
            }
            return
        }
        if let ctx, ctx.allowAlternateFallback, !ctx.didTryAlternate {
            isResolvingFallback = true
            Task { @MainActor in
                defer { self.isResolvingFallback = false }
                MediaManager.shared.statusMessage = "Finding unrestricted match for \(ctx.title ?? "video")..."
                if let alt = await YouTubeStreamResolver.resolveAgeRestrictedFallback(
                    videoID: ctx.videoID,
                    title: ctx.title,
                    author: ctx.author,
                    durationSeconds: ctx.durationSeconds
                ), let firstAlt = alt.streams.first {
                    let cleanAlt = self.cleanedStreamURLIfRangeFragment(firstAlt.url)
                    let marked = YouTubeFallbackContext(
                        videoID: ctx.videoID,
                        title: ctx.isVerifiedCatalogMetadata ? (ctx.title ?? alt.title) : alt.title,
                        author: ctx.isVerifiedCatalogMetadata ? (ctx.author ?? alt.author) : (alt.author ?? ctx.author),
                        durationSeconds: alt.durationSeconds ?? ctx.durationSeconds,
                        allowAlternateFallback: false,
                        isVerifiedCatalogMetadata: ctx.isVerifiedCatalogMetadata,
                        didTryAlternate: true
                    )
                    self.youtubeFallbackContextByURL[firstAlt.url] = marked
                    self.youtubeFallbackContextByURL[cleanAlt] = marked
                    self.cacheMediaStream(
                        firstAlt,
                        fallbackStreams: Array(alt.streams.dropFirst()),
                        maxDurationMinutes: maxDurationMinutes,
                        destinationFolder: destinationFolder,
                        youTubeVideoID: ctx.videoID,
                        allowAlternateFallback: false,
                        isVerifiedCatalogMetadata: ctx.isVerifiedCatalogMetadata
                    )
                    return
                }
                self.recordFailedDownload(sourceURL: sourceURL, message: failureMessage)
            }
            return
        }
        recordFailedDownload(sourceURL: sourceURL, message: failureMessage)
    }

    fileprivate func handleFinishedDownload(
        taskIdentifier: Int,
        tempFileURL: URL,
        suggestedExtension: String,
        mimeType: String,
        statusCode: Int,
        expectedContentLength: Int64 = -1,
        isHLS: Bool
    ) {
        guard let id = taskToDownloadID.removeValue(forKey: taskIdentifier),
              let meta = downloadMeta.removeValue(forKey: id) else {
            try? FileManager.default.removeItem(at: tempFileURL)
            return
        }
        activeURLTasks.removeValue(forKey: id)
        beginFinalization()
        activeDownloads.removeAll { $0.id == id }

        if !isHLS {
            if !(200...299).contains(statusCode) && statusCode != 0 {
                defer { endFinalization() }
                try? FileManager.default.removeItem(at: tempFileURL)
                if statusCode == 403 && !meta.didRetryHeaderless && meta.hadRefererOrCookie {
                    let cleanID = UUID()
                    let minimalHeaders = [
                        "User-Agent": meta.userAgent,
                        "Accept": "*/*"
                    ]
                    activeDownloads.append(BrowserDownloadItem(id: cleanID, title: meta.title, sourceURL: meta.sourceURL, progress: 0, isHLS: false))
                    enqueueDirectDownloadTask(
                        downloadID: cleanID,
                        url: meta.sourceURL,
                        cleanTitle: meta.title,
                        artist: meta.artist,
                        headers: minimalHeaders,
                        knownDurationSeconds: meta.knownDurationSeconds,
                        maxDurationSeconds: meta.maxDurationSeconds,
                        maxDurationMinutes: meta.maxDurationMinutes,
                        destinationFolder: meta.destinationFolder,
                        fallbackStreams: meta.fallbackStreams,
                        didRetryHeaderless: true,
                        isVerifiedCatalogMetadata: meta.isVerifiedCatalogMetadata
                    )
                    return
                }
                tryNextFallbackOrFail(
                    fallbacks: meta.fallbackStreams,
                    maxDurationMinutes: meta.maxDurationMinutes,
                    destinationFolder: meta.destinationFolder,
                    sourceURL: meta.sourceURL,
                    failureMessage: "Download blocked (HTTP \(statusCode)). Try playing the video in Browser first."
                )
                return
            }
            let lowerMime = mimeType.lowercased()
            if lowerMime.contains("html") || lowerMime.contains("json") || lowerMime.contains("xml")
                || lowerMime.contains("yt-ump") || lowerMime.contains("sabr") {
                defer { endFinalization() }
                try? FileManager.default.removeItem(at: tempURLOrFallback(tempFileURL))
                tryNextFallbackOrFail(
                    fallbacks: meta.fallbackStreams,
                    maxDurationMinutes: meta.maxDurationMinutes,
                    destinationFolder: meta.destinationFolder,
                    sourceURL: meta.sourceURL,
                    failureMessage: "Server returned a webpage instead of media. Try playing inside the Browser."
                )
                return
            }
            let fileSize = (try? FileManager.default.attributesOfItem(atPath: tempFileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            if fileSize < 2048 || (expectedContentLength > 0 && fileSize < expectedContentLength) {
                defer { endFinalization() }
                try? FileManager.default.removeItem(at: tempFileURL)
                tryNextFallbackOrFail(
                    fallbacks: meta.fallbackStreams,
                    maxDurationMinutes: meta.maxDurationMinutes,
                    destinationFolder: meta.destinationFolder,
                    sourceURL: meta.sourceURL,
                    failureMessage: "Download was incomplete or empty."
                )
                return
            }
        }

        Task { @MainActor in
            defer { self.endFinalization() }
            var verifiedDuration: Double? = meta.knownDurationSeconds
            if !isHLS {
                guard let validated = await validateDownloadedFileForImport(
                    at: tempFileURL,
                    expectedDurationSeconds: meta.knownDurationSeconds,
                    requireAudio: true
                ) else {
                    try? FileManager.default.removeItem(at: tempFileURL)
                    tryNextFallbackOrFail(
                        fallbacks: meta.fallbackStreams,
                        maxDurationMinutes: meta.maxDurationMinutes,
                        destinationFolder: meta.destinationFolder,
                        sourceURL: meta.sourceURL,
                        failureMessage: "Downloaded media failed integrity verification."
                    )
                    return
                }
                if validated.durationSeconds > 0 {
                    verifiedDuration = validated.durationSeconds
                }
                if let limit = meta.maxDurationSeconds, validated.durationSeconds > limit {
                    try? FileManager.default.removeItem(at: tempFileURL)
                    recordFailedDownload(
                        sourceURL: meta.sourceURL,
                        message: "Skipped \"\(meta.title)\" (exceeds \(Int(limit / 60)) min limit)."
                    )
                    return
                }
            }

            let ext = isHLS ? "movpkg" : suggestedExtension
            let preferredName = ext.isEmpty ? meta.title : "\(meta.title).\(ext)"
            let cleanVID = youtubeFallbackContextByURL[meta.sourceURL]?.videoID
            if let saved = MediaManager.shared.fastImportDownloadedFile(
                from: tempFileURL,
                preferredFileName: preferredName,
                title: meta.title,
                artist: meta.artist,
                durationSeconds: verifiedDuration,
                sourceVideoID: cleanVID,
                playlistID: nil,
                inFolder: meta.destinationFolder,
                recordRecentOnSuccess: true,
                autoAddTargetPlaylist: true,
                enqueueSongID: true,
                flushState: true,
                isVerifiedCatalogMetadata: meta.isVerifiedCatalogMetadata
            ) {
                recordCompletedDownload(saved, sourceURL: meta.sourceURL)
            } else {
                try? FileManager.default.removeItem(at: tempFileURL)
                tryNextFallbackOrFail(
                    fallbacks: meta.fallbackStreams,
                    maxDurationMinutes: meta.maxDurationMinutes,
                    destinationFolder: meta.destinationFolder,
                    sourceURL: meta.sourceURL,
                    failureMessage: "Could not import cached media file."
                )
            }
            LocalMediaCacheProxy.shared.refreshCacheSize()
        }
    }

    private func tempURLOrFallback(_ url: URL) -> URL { url }

    fileprivate func handleFailedDownload(taskIdentifier: Int, error: Error) {
        beginFinalization()
        defer { endFinalization() }
        let removedMeta: DownloadMeta?
        if let id = taskToDownloadID.removeValue(forKey: taskIdentifier) {
            removedMeta = downloadMeta.removeValue(forKey: id)
            activeURLTasks.removeValue(forKey: id)
            activeDownloads.removeAll { $0.id == id }
        } else {
            removedMeta = nil
        }
        let nsErr = error as NSError
        if nsErr.code != NSURLErrorCancelled {
            tryNextFallbackOrFail(
                fallbacks: removedMeta?.fallbackStreams ?? [],
                maxDurationMinutes: removedMeta?.maxDurationMinutes ?? 0,
                destinationFolder: removedMeta?.destinationFolder ?? "",
                sourceURL: removedMeta?.sourceURL,
                failureMessage: "Download failed: \(error.localizedDescription)"
            )
        }
    }

    nonisolated static func extensionFor(mimeType: String, fallbackName: String) -> String {
        let nameExt = (fallbackName as NSString).pathExtension.lowercased()
        if MediaItem.allSupportedExtensions.contains(nameExt) {
            return nameExt
        }
        switch mimeType.lowercased() {
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/mp4", "audio/x-m4a", "audio/m4a": return "m4a"
        case "audio/wav", "audio/x-wav", "audio/wave": return "wav"
        case "audio/aac", "audio/aacp": return "aac"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/ogg": return "ogg"
        case "audio/opus": return "opus"
        case "video/quicktime": return "mov"
        case "video/x-m4v": return "m4v"
        case "video/webm", "audio/webm": return "webm"
        case "video/x-matroska": return "mkv"
        case "video/x-msvideo": return "avi"
        case "video/x-flv": return "flv"
        case "video/mp2t": return "ts"
        default: return "mp4"
        }
    }

    /// Reorders stream candidates for audio-only imports without discarding fallbacks:
    /// direct audio -> paired DASH audio -> non-HLS video/muxed -> HLS.
    /// Filters out unsupported `video/webm` streams whenever usable formats exist.
    nonisolated static func prioritizeCandidatesForImport(
        _ candidates: [DetectedBrowserMedia],
        preferAudioOnly: Bool
    ) -> [DetectedBrowserMedia] {
        let supported = candidates.filter { !YouTubeStreamResolver.isUnsupportedWebMURL($0.url) }
        let pool = supported.isEmpty ? candidates : supported
        guard preferAudioOnly, pool.count > 1 else { return pool }
        let tier: (DetectedBrowserMedia) -> Int = { cand in
            if cand.isHLS { return 3 }
            if cand.isAudio && cand.pairedAudioURL == nil { return 0 }
            if cand.pairedAudioURL != nil { return 1 }
            return 2
        }
        return pool
            .enumerated()
            .sorted { lhs, rhs in
                let lt = tier(lhs.element)
                let rt = tier(rhs.element)
                if lt != rt { return lt < rt }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    func downloadTrackIntoPlaylist(
        _ media: DetectedBrowserMedia,
        fallbackStreams: [DetectedBrowserMedia] = [],
        targetPlaylistID: UUID,
        maxDurationMinutes: Int = 0,
        sourceVideoID: String? = nil,
        preferAudioOnly: Bool = false,
        flushState: Bool = true,
        publishToActiveDownloads: Bool = true,
        isVerifiedCatalogMetadata: Bool = false,
        namesTask: Task<ImportNames, Never>? = nil
    ) async -> MediaItem? {
        await downloadResolvedToLibrary(
            media,
            fallbackStreams: fallbackStreams,
            targetPlaylistID: targetPlaylistID,
            maxDurationMinutes: maxDurationMinutes,
            sourceVideoID: sourceVideoID,
            preferAudioOnly: preferAudioOnly,
            flushState: flushState,
            publishToActiveDownloads: publishToActiveDownloads,
            isVerifiedCatalogMetadata: isVerifiedCatalogMetadata,
            namesTask: namesTask
        )
    }

    func downloadGroupTrackOffline(
        _ media: DetectedBrowserMedia,
        fallbackStreams: [DetectedBrowserMedia] = [],
        sourceVideoID: String? = nil,
        preferAudioOnly: Bool = false,
        isVerifiedCatalogMetadata: Bool = false
    ) async -> MediaItem? {
        await downloadResolvedToLibrary(
            media,
            fallbackStreams: fallbackStreams,
            targetPlaylistID: nil,
            maxDurationMinutes: 0,
            sourceVideoID: sourceVideoID,
            preferAudioOnly: preferAudioOnly,
            flushState: true,
            publishToActiveDownloads: false,
            isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
        )
    }

    private func downloadResolvedToLibrary(
        _ media: DetectedBrowserMedia,
        fallbackStreams: [DetectedBrowserMedia],
        targetPlaylistID: UUID?,
        maxDurationMinutes: Int,
        sourceVideoID: String?,
        preferAudioOnly: Bool,
        flushState: Bool,
        allowAlternateFallback: Bool = false,
        publishToActiveDownloads: Bool = true,
        isVerifiedCatalogMetadata: Bool = false,
        namesTask: Task<ImportNames, Never>? = nil
    ) async -> MediaItem? {
        var seenCandidateKeys = Set<String>()
        var rawCandidates: [DetectedBrowserMedia] = []
        for s in ([media] + fallbackStreams) {
            let key = "\(s.url.absoluteString)|\(s.pairedAudioURL?.absoluteString ?? "")|\(s.isHLS)"
            if seenCandidateKeys.insert(key).inserted {
                rawCandidates.append(s)
            }
        }
        let candidates = Self.prioritizeCandidatesForImport(rawCandidates, preferAudioOnly: preferAudioOnly)
        let maxSec = maxDurationMinutes > 0 ? Double(maxDurationMinutes * 60) : nil
        // The name lookup runs while the audio downloads; it is only needed when the finished file is saved.
        let nameTask: Task<SongIdentificationService.ResolvedYouTubeName, Never>?
        if !isVerifiedCatalogMetadata, namesTask == nil,
           let vid = sourceVideoID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !vid.isEmpty,
           targetPlaylistID == nil || (media.uploader == nil && media.releaseTags == nil && (media.author.map { ArtistDatabase.looksLikeUploaderChannel($0) } ?? false)) {
            nameTask = Task.detached(priority: .userInitiated) {
                await SongIdentificationService.resolveYouTubeTrackName(
                    rawTitle: media.title ?? (media.url.deletingPathExtension().lastPathComponent),
                    rawChannel: media.uploader ?? media.author,
                    durationSeconds: media.durationSeconds,
                    videoID: vid,
                    allowNetwork: true
                )
            }
        } else {
            nameTask = nil
        }
        defer { nameTask?.cancel() }
        let cleanTitle = sanitizedTitle(media.title, fallbackURL: media.url, defaultTitle: "Track")

        if let maxSec,
           let known = media.durationSeconds,
           known.isFinite, known > 0,
           known > maxSec {
            return nil
        }

        let downloadID = UUID()
        if publishToActiveDownloads {
            activeDownloads.append(
                BrowserDownloadItem(
                    id: downloadID,
                    title: cleanTitle,
                    sourceURL: candidates.first?.url ?? media.url,
                    progress: 0.05,
                    isHLS: candidates.first?.isHLS ?? media.isHLS
                )
            )
        }
        defer {
            if publishToActiveDownloads {
                activeDownloads.removeAll { $0.id == downloadID }
            }
        }

        func finalNames() async -> (names: ImportNames, file: String) {
            var names = ImportNames(title: media.title, artist: media.author, uploader: media.uploader, releaseTags: media.releaseTags)
            if let namesTask {
                names = await namesTask.value
            } else if let looked = await nameTask?.value {
                names = ImportNames(
                    title: looked.title,
                    artist: looked.artist,
                    uploader: looked.uploader ?? media.uploader,
                    releaseTags: looked.smallLabels.isEmpty ? media.releaseTags : looked.smallLabels
                )
            }
            return (names, sanitizedTitle(names.title, fallbackURL: media.url, defaultTitle: "Track"))
        }

        func attemptCandidate(
            _ candidate: DetectedBrowserMedia,
            hasOtherStreams: Bool = false,
            mayUseStreamedCopy: Bool = true
        ) async -> (item: MediaItem?, exceedMax: Bool) {
            if Task.isCancelled { return (nil, false) }
            let primaryHeaders = enrichedHeaders(candidate.customHeaders, for: candidate.url)
            let expectedDur = candidate.durationSeconds ?? media.durationSeconds

            if candidate.isHLS {
                if let hlsOut = await downloadHLSToTempFile(
                    downloadID: downloadID,
                    playlistURL: candidate.url,
                    cleanTitle: cleanTitle,
                    minimumBitrate: nil,
                    headers: primaryHeaders,
                    maxDurationSeconds: maxSec,
                    audioOnly: preferAudioOnly
                ), !hlsOut.tooLong, let tempURL = hlsOut.tempURL {
                    guard let validated = await validateDownloadedFileForImport(
                        at: tempURL,
                        expectedDurationSeconds: expectedDur,
                        requireAudio: true
                    ) else {
                        try? FileManager.default.removeItem(at: tempURL)
                        return (nil, false)
                    }
                    if let maxSec, validated.durationSeconds > maxSec {
                        try? FileManager.default.removeItem(at: tempURL)
                        return (nil, true)
                    }
                    let names = await finalNames()
                    if let saved = MediaManager.shared.fastImportDownloadedFile(
                        from: tempURL,
                        preferredFileName: "\(names.file).\(hlsOut.ext)",
                        title: names.names.title ?? candidate.title ?? cleanTitle,
                        artist: names.names.artist,
                        uploaderName: names.names.uploader,
                        releaseTags: names.names.releaseTags,
                        durationSeconds: validated.durationSeconds > 0 ? validated.durationSeconds : expectedDur,
                        sourceVideoID: sourceVideoID,
                        playlistID: targetPlaylistID,
                        appendToPlaylist: true,
                        recordRecentOnSuccess: targetPlaylistID == nil,
                        enqueueSongID: targetPlaylistID == nil,
                        flushState: flushState,
                        isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
                    ) {
                        return (saved, false)
                    }
                    try? FileManager.default.removeItem(at: tempURL)
                }
                return (nil, false)
            }

            let pageRef = candidate.referer.flatMap(URL.init(string:))
            if let pairedAudio = candidate.pairedAudioURL {
                if preferAudioOnly {
                    let cleanAudio = cleanedStreamURLIfRangeFragment(pairedAudio)
                    guard let aURL = await fetchTempFile(from: cleanAudio, ext: "m4a", headers: primaryHeaders, using: ephemeralDataSession, pageURL: pageRef, hasOtherStreams: hasOtherStreams) else {
                        return (nil, false)
                    }
                    guard let validated = await validateDownloadedFileForImport(
                        at: aURL,
                        expectedDurationSeconds: expectedDur,
                        requireAudio: true
                    ) else {
                        try? FileManager.default.removeItem(at: aURL)
                        return (nil, false)
                    }
                    if let maxSec, validated.durationSeconds > maxSec {
                        try? FileManager.default.removeItem(at: aURL)
                        return (nil, true)
                    }
                    let names = await finalNames()
                    if let saved = MediaManager.shared.fastImportDownloadedFile(
                        from: aURL,
                        preferredFileName: "\(names.file).m4a",
                        title: names.names.title ?? candidate.title ?? cleanTitle,
                        artist: names.names.artist ?? candidate.author,
                        uploaderName: names.names.uploader ?? candidate.uploader,
                        releaseTags: names.names.releaseTags ?? candidate.releaseTags,
                        durationSeconds: validated.durationSeconds > 0 ? validated.durationSeconds : expectedDur,
                        sourceVideoID: sourceVideoID,
                        playlistID: targetPlaylistID,
                        appendToPlaylist: true,
                        recordRecentOnSuccess: targetPlaylistID == nil,
                        enqueueSongID: targetPlaylistID == nil,
                        flushState: flushState,
                        isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
                    ) {
                        return (saved, false)
                    }
                    try? FileManager.default.removeItem(at: aURL)
                    return (nil, false)
                }

                let cleanVideo = cleanedStreamURLIfRangeFragment(candidate.url)
                let cleanAudio = cleanedStreamURLIfRangeFragment(pairedAudio)
                async let videoTemp = fetchTempFile(from: cleanVideo, ext: "mp4", headers: primaryHeaders, using: ephemeralDataSession, pageURL: pageRef, hasOtherStreams: hasOtherStreams)
                async let audioTemp = fetchTempFile(from: cleanAudio, ext: "m4a", headers: primaryHeaders, using: ephemeralDataSession, pageURL: pageRef, hasOtherStreams: hasOtherStreams)
                let resolvedV = await videoTemp
                let resolvedA = await audioTemp
                guard let vURL = resolvedV, let aURL = resolvedA else {
                    if let v = resolvedV { try? FileManager.default.removeItem(at: v) }
                    if let a = resolvedA { try? FileManager.default.removeItem(at: a) }
                    return (nil, false)
                }
                defer {
                    try? FileManager.default.removeItem(at: vURL)
                    try? FileManager.default.removeItem(at: aURL)
                }
                if Task.isCancelled { return (nil, false) }
                updateProgress(downloadID: downloadID, fraction: 0.75)

                let muxedTemp = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
                let muxOK = await Task.detached(priority: .utility) {
                    FFmpegMediaService.muxVideoAndAudioToMP4(videoURL: vURL, audioURL: aURL, outputURL: muxedTemp)
                }.value
                guard muxOK else {
                    try? FileManager.default.removeItem(at: muxedTemp)
                    return (nil, false)
                }
                guard let validated = await validateDownloadedFileForImport(
                    at: muxedTemp,
                    expectedDurationSeconds: expectedDur,
                    requireAudio: true
                ) else {
                    try? FileManager.default.removeItem(at: muxedTemp)
                    return (nil, false)
                }
                if let maxSec, validated.durationSeconds > maxSec {
                    try? FileManager.default.removeItem(at: muxedTemp)
                    return (nil, true)
                }
                updateProgress(downloadID: downloadID, fraction: 0.95)
                let names = await finalNames()
                if let saved = MediaManager.shared.fastImportDownloadedFile(
                    from: muxedTemp,
                    preferredFileName: "\(names.file).mp4",
                    title: names.names.title ?? candidate.title ?? cleanTitle,
                    artist: names.names.artist,
                    uploaderName: names.names.uploader,
                    releaseTags: names.names.releaseTags,
                    durationSeconds: validated.durationSeconds > 0 ? validated.durationSeconds : expectedDur,
                    sourceVideoID: sourceVideoID,
                    playlistID: targetPlaylistID,
                    appendToPlaylist: true,
                    recordRecentOnSuccess: targetPlaylistID == nil,
                    enqueueSongID: targetPlaylistID == nil,
                    flushState: flushState,
                    isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
                ) {
                    return (saved, false)
                }
                try? FileManager.default.removeItem(at: muxedTemp)
            } else {
                let cleanURL = cleanedStreamURLIfRangeFragment(candidate.url)
                let isMP3Audio = candidate.isAudio && (
                    cleanURL.pathExtension.lowercased() == "mp3"
                        || cleanURL.absoluteString.lowercased().contains(".mp3")
                        || candidate.qualityLabel?.lowercased().contains("mp3") == true
                )
                let ext = candidate.isAudio ? (isMP3Audio ? "mp3" : "m4a") : "mp4"
                // A song that's playing is already being downloaded by the player, so that copy is saved when it can be.
                var streamedCopy: URL?
                if mayUseStreamedCopy {
                    streamedCopy = await LocalMediaCacheProxy.takeStreamedCopy(of: candidate.url, ext: ext)
                }
                var freshDownload: URL?
                if streamedCopy == nil {
                    freshDownload = await fetchTempFile(from: cleanURL, ext: ext, headers: primaryHeaders, using: ephemeralDataSession, pageURL: pageRef, hasOtherStreams: hasOtherStreams)
                }
                guard let downloadedURL = streamedCopy ?? freshDownload else {
                    return (nil, false)
                }
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: downloadedURL)
                    return (nil, false)
                }

                var finalTemp = downloadedURL
                var finalExt = ext
                if preferAudioOnly && !candidate.isAudio {
                    let m4aURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
                    let remuxed = await Task.detached(priority: .utility) {
                        FFmpegMediaService.remuxAudioTrackToM4A(inputURL: downloadedURL, outputURL: m4aURL)
                    }.value
                    if remuxed {
                        try? FileManager.default.removeItem(at: downloadedURL)
                        finalTemp = m4aURL
                        finalExt = "m4a"
                    } else {
                        try? FileManager.default.removeItem(at: m4aURL)
                    }
                }

                guard let validated = await validateDownloadedFileForImport(
                    at: finalTemp,
                    expectedDurationSeconds: expectedDur,
                    requireAudio: true
                ) else {
                    try? FileManager.default.removeItem(at: finalTemp)
                    if streamedCopy != nil, !Task.isCancelled {
                        LocalMediaCacheProxy.removeCachedEntry(for: candidate.url)
                        return await attemptCandidate(candidate, hasOtherStreams: hasOtherStreams, mayUseStreamedCopy: false)
                    }
                    return (nil, false)
                }
                if let maxSec, validated.durationSeconds > maxSec {
                    try? FileManager.default.removeItem(at: finalTemp)
                    return (nil, true)
                }

                updateProgress(downloadID: downloadID, fraction: 0.92)
                let names = await finalNames()
                if let saved = MediaManager.shared.fastImportDownloadedFile(
                    from: finalTemp,
                    preferredFileName: "\(names.file).\(finalExt)",
                    title: names.names.title ?? candidate.title ?? cleanTitle,
                    artist: names.names.artist,
                    uploaderName: names.names.uploader,
                    releaseTags: names.names.releaseTags,
                    durationSeconds: validated.durationSeconds > 0 ? validated.durationSeconds : expectedDur,
                    sourceVideoID: sourceVideoID,
                    playlistID: targetPlaylistID,
                    appendToPlaylist: true,
                    recordRecentOnSuccess: targetPlaylistID == nil,
                    enqueueSongID: targetPlaylistID == nil,
                    flushState: flushState,
                    isVerifiedCatalogMetadata: isVerifiedCatalogMetadata
                ) {
                    return (saved, false)
                }
                try? FileManager.default.removeItem(at: finalTemp)
            }
            return (nil, false)
        }

        for (index, candidate) in candidates.enumerated() {
            let outcome = await attemptCandidate(candidate, hasOtherStreams: index < candidates.count - 1)
            if outcome.exceedMax || Task.isCancelled { return nil }
            if let item = outcome.item { return item }
        }

        if allowAlternateFallback,
           let resolvedVideoID = sourceVideoID, !resolvedVideoID.isEmpty, !Task.isCancelled,
           let alt = await YouTubeStreamResolver.resolveAgeRestrictedFallback(
               videoID: resolvedVideoID,
               title: media.title,
               author: media.author,
               durationSeconds: media.durationSeconds
           ) {
            for altCandidate in alt.streams {
                let outcome = await attemptCandidate(altCandidate)
                if outcome.exceedMax || Task.isCancelled { return nil }
                if let item = outcome.item { return item }
            }
        }
        return nil
    }
}

private final class DownloadDelegateProxy: NSObject, AVAssetDownloadDelegate, URLSessionDownloadDelegate {
    weak var owner: WebMediaDownloader?
    private let progressLock = NSLock()
    private var lastProgressEmitByTaskID: [Int: TimeInterval] = [:]

    init(owner: WebMediaDownloader) {
        self.owner = owner
    }

    private func shouldEmitProgress(taskID: Int, fraction: Double) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        progressLock.lock()
        defer { progressLock.unlock() }
        let last = lastProgressEmitByTaskID[taskID] ?? 0
        if fraction >= 0.99 || (now - last) >= 0.20 {
            lastProgressEmitByTaskID[taskID] = now
            return true
        }
        return false
    }

    private func clearProgressThrottle(taskID: Int) {
        progressLock.lock()
        lastProgressEmitByTaskID.removeValue(forKey: taskID)
        progressLock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        assetDownloadTask: AVAssetDownloadTask,
        didLoad timeRange: CMTimeRange,
        totalTimeRangesLoaded loadedTimeRanges: [NSValue],
        timeRangeExpectedToLoad: CMTimeRange
    ) {
        let total = CMTimeGetSeconds(timeRangeExpectedToLoad.duration)
        guard total.isFinite, total > 0 else { return }
        let loaded = loadedTimeRanges.reduce(0.0) { $0 + CMTimeGetSeconds($1.timeRangeValue.duration) }
        let fraction = min(max(loaded / total, 0), 1)
        let tid = assetDownloadTask.taskIdentifier
        guard shouldEmitProgress(taskID: tid, fraction: fraction) else { return }
        Task(priority: .utility) { @MainActor [weak owner] in
            owner?.updateProgress(taskIdentifier: tid, fraction: fraction)
        }
    }

    func urlSession(
        _ session: URLSession,
        assetDownloadTask: AVAssetDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let tid = assetDownloadTask.taskIdentifier
        clearProgressThrottle(taskID: tid)
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).movpkg")
        do {
            try FileManager.default.moveItem(at: location, to: staged)
            MediaManager.ensureLockScreenReadableProtection(at: staged)
            Task { @MainActor [weak owner] in
                owner?.handleFinishedDownload(
                    taskIdentifier: tid,
                    tempFileURL: staged,
                    suggestedExtension: "movpkg",
                    mimeType: "application/vnd.apple.mpegurl",
                    statusCode: 200,
                    isHLS: true
                )
            }
        } catch {
            Task { @MainActor [weak owner] in
                owner?.handleFailedDownload(taskIdentifier: tid, error: error)
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let fraction: Double
        if totalBytesExpectedToWrite > 0 {
            fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        } else {
            let mbWritten = Double(totalBytesWritten) / (1024.0 * 1024.0)
            fraction = min(0.92, mbWritten / (mbWritten + 8.0))
        }
        let tid = downloadTask.taskIdentifier
        guard shouldEmitProgress(taskID: tid, fraction: fraction) else { return }
        Task(priority: .utility) { @MainActor [weak owner] in
            owner?.updateProgress(taskIdentifier: tid, fraction: fraction)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let tid = downloadTask.taskIdentifier
        clearProgressThrottle(taskID: tid)
        let responseExt = Self.extensionFrom(response: downloadTask.response, url: downloadTask.originalRequest?.url)
        let mime = downloadTask.response?.mimeType?.lowercased() ?? ""
        let statusCode = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        let expectedLen = downloadTask.response?.expectedContentLength ?? -1
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).\(responseExt)")
        do {
            try FileManager.default.moveItem(at: location, to: staged)
            MediaManager.ensureLockScreenReadableProtection(at: staged)
            Task { @MainActor [weak owner] in
                owner?.handleFinishedDownload(
                    taskIdentifier: tid,
                    tempFileURL: staged,
                    suggestedExtension: responseExt,
                    mimeType: mime,
                    statusCode: statusCode,
                    expectedContentLength: expectedLen,
                    isHLS: false
                )
            }
        } catch {
            Task { @MainActor [weak owner] in
                owner?.handleFailedDownload(taskIdentifier: tid, error: error)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let tid = task.taskIdentifier
        clearProgressThrottle(taskID: tid)
        guard let error else { return }
        Task(priority: .utility) { @MainActor [weak owner] in
            owner?.handleFailedDownload(taskIdentifier: tid, error: error)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor [weak owner] in
            owner?.handleBackgroundHLSSessionFinishedAllEvents()
        }
    }

    private static func extensionFrom(response: URLResponse?, url: URL?) -> String {
        if let suggested = response?.suggestedFilename as NSString? {
            let ext = suggested.pathExtension.lowercased()
            if !ext.isEmpty && ext.count <= 6 && ext != "html" && ext != "php" {
                return ext
            }
        }
        if let urlExt = url?.pathExtension.lowercased(), !urlExt.isEmpty, urlExt.count <= 6, urlExt != "html", urlExt != "php" {
            return urlExt
        }
        if let url, let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let mimeQuery = comps.queryItems?.first(where: { $0.name.lowercased() == "mime" })?.value {
            return WebMediaDownloader.extensionFor(mimeType: mimeQuery, fallbackName: "")
        }
        return WebMediaDownloader.extensionFor(mimeType: response?.mimeType ?? "", fallbackName: "")
    }
}

private enum TempProbeOutcome: Sendable {
    case streamed200(written: Int64)
    case probe206(data: Data, contentRange: String?)
    case rejectedMIME
    case otherStatus(Int)
    case failed
}

private struct RangeStreamOutcome: Sendable {
    let written: Int64
    let total: Int64?
    let finished: Bool
    let status: Int
}

private struct URLSniffOutcome: Sendable {
    let mime: String
    let finalURL: URL
    let data: Data
}

private final class StreamingTempMultiplexer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private protocol TaskState: AnyObject {
        func didReceive(response: URLResponse, task: URLSessionDataTask) -> URLSession.ResponseDisposition
        func didReceive(data: Data, task: URLSessionDataTask)
        func didComplete(error: Error?)
        func markCancelledByCaller()
    }

    private final class ProbeTaskState: TaskState {
        private let lock = NSLock()
        private let handle: FileHandle
        private let expectedTotal: Int64?
        private let onProgress: (@Sendable (Double) -> Void)?
        private var continuation: CheckedContinuation<TempProbeOutcome, Never>?
        private var didResume = false
        private var cancelledByCaller = false

        private enum Mode {
            case pending
            case stream200(expected: Int64)
            case buffer206(contentRange: String?)
            case finished(TempProbeOutcome)
        }

        private var mode: Mode = .pending
        private var written200: Int64 = 0
        private var lastReported200: Int64 = 0
        private var buffer206 = Data()

        init(
            handle: FileHandle,
            expectedTotal: Int64?,
            onProgress: (@Sendable (Double) -> Void)?,
            continuation: CheckedContinuation<TempProbeOutcome, Never>
        ) {
            self.handle = handle
            self.expectedTotal = expectedTotal
            self.onProgress = onProgress
            self.continuation = continuation
        }

        func markCancelledByCaller() {
            lock.lock()
            cancelledByCaller = true
            lock.unlock()
        }

        func didReceive(response: URLResponse, task: URLSessionDataTask) -> URLSession.ResponseDisposition {
            lock.lock()
            defer { lock.unlock() }
            if cancelledByCaller {
                mode = .finished(.failed)
                return .cancel
            }
            guard let http = response as? HTTPURLResponse else {
                mode = .finished(.failed)
                return .cancel
            }
            let mime = response.mimeType?.lowercased() ?? ""
            if mime.contains("html") || mime.contains("json") || mime.contains("yt-ump") || mime.contains("sabr") {
                mode = .finished(.rejectedMIME)
                return .cancel
            }
            if http.statusCode == 200 {
                let total = expectedTotal ?? (response.expectedContentLength > 0 ? response.expectedContentLength : 0)
                mode = .stream200(expected: total)
                return .allow
            }
            if http.statusCode == 206 {
                buffer206.reserveCapacity(65_536)
                mode = .buffer206(contentRange: http.value(forHTTPHeaderField: "Content-Range"))
                return .allow
            }
            mode = .finished(.otherStatus(http.statusCode))
            return .cancel
        }

        func didReceive(data: Data, task: URLSessionDataTask) {
            var progressToReport: Double?
            lock.lock()
            if cancelledByCaller {
                lock.unlock()
                task.cancel()
                return
            }
            switch mode {
            case .stream200(let expected):
                do {
                    try handle.write(contentsOf: data)
                    written200 += Int64(data.count)
                    if written200 - lastReported200 >= 131_072 {
                        lastReported200 = written200
                        if expected > 0 {
                            progressToReport = min(0.99, Double(written200) / Double(expected))
                        } else {
                            let mb = Double(written200) / (1024.0 * 1024.0)
                            progressToReport = min(0.92, mb / (mb + 8.0))
                        }
                    }
                } catch {
                    mode = .finished(.failed)
                    lock.unlock()
                    task.cancel()
                    return
                }
            case .buffer206:
                buffer206.append(data)
            default:
                break
            }
            lock.unlock()

            if let progressToReport {
                onProgress?(progressToReport)
            }
        }

        func didComplete(error: Error?) {
            lock.lock()
            let outcome: TempProbeOutcome
            if cancelledByCaller {
                outcome = .failed
            } else {
                switch mode {
                case .finished(let preset):
                    outcome = preset
                case .stream200(let expected):
                    let complete = (expected <= 0 || written200 >= expected)
                        && !(expected > 65_536 && written200 == 65_536)
                    outcome = (error == nil && written200 > 0 && complete) ? .streamed200(written: written200) : .failed
                case .buffer206(let cr):
                    outcome = (error == nil && !buffer206.isEmpty) ? .probe206(data: buffer206, contentRange: cr) : .failed
                case .pending:
                    outcome = .failed
                }
            }
            guard !didResume, let cont = continuation else {
                lock.unlock()
                return
            }
            didResume = true
            continuation = nil
            lock.unlock()
            cont.resume(returning: outcome)
        }
    }

    /// Writes one 206 reply straight to disk as it arrives. Anything but the exact range asked for is refused.
    private final class RangeStreamState: TaskState {
        private let lock = NSLock()
        private let handle: FileHandle
        private let start: Int64
        private let end: Int64
        private var total: Int64?
        private let onProgress: (@Sendable (Double) -> Void)?
        private var continuation: CheckedContinuation<RangeStreamOutcome, Never>?
        private var written: Int64 = 0
        private var lastReported: Int64 = 0
        private var refused = false
        private var status = 0

        init(
            handle: FileHandle, start: Int64, end: Int64, total: Int64?,
            onProgress: (@Sendable (Double) -> Void)?,
            continuation: CheckedContinuation<RangeStreamOutcome, Never>
        ) {
            self.handle = handle
            self.start = start
            self.end = end
            self.total = total
            self.onProgress = onProgress
            self.continuation = continuation
        }

        func markCancelledByCaller() {
            lock.lock()
            refused = true
            lock.unlock()
        }

        func didReceive(response: URLResponse, task: URLSessionDataTask) -> URLSession.ResponseDisposition {
            lock.lock()
            defer { lock.unlock() }
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let mime = response.mimeType?.lowercased() ?? ""
            let range = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range")?.lowercased() ?? ""
            guard !refused, status == 206,
                  range.replacingOccurrences(of: "bytes", with: "").trimmingCharacters(in: .whitespaces).hasPrefix("\(start)-"),
                  !["html", "json", "xml", "mpegurl", "yt-ump", "sabr"].contains(where: { mime.contains($0) }) else {
                refused = true
                return .cancel
            }
            if let slash = range.lastIndex(of: "/"), let parsed = Int64(range[range.index(after: slash)...]), parsed > 0 {
                total = parsed
            }
            return .allow
        }

        func didReceive(data: Data, task: URLSessionDataTask) {
            var report: Double?
            lock.lock()
            if !refused {
                if (start == 0 && written == 0 && WebMediaDownloader.isInvalidMediaPayloadHeader(data))
                    || start + written + Int64(data.count) > end + 1
                    || (try? handle.write(contentsOf: data)) == nil {
                    refused = true
                } else {
                    written += Int64(data.count)
                    if let total, written - lastReported >= 131_072 {
                        lastReported = written
                        report = min(0.99, Double(start + written) / Double(total))
                    }
                }
            }
            let stop = refused
            lock.unlock()
            if stop { task.cancel() }
            if let report { onProgress?(report) }
        }

        func didComplete(error: Error?) {
            lock.lock()
            let expected = min(end + 1, total ?? (end + 1)) - start
            let outcome = RangeStreamOutcome(
                written: written, total: total, finished: error == nil && !refused && written == expected,
                status: status
            )
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(returning: outcome)
        }
    }

    private final class SniffTaskState: TaskState {
        private let lock = NSLock()
        private let fallbackURL: URL
        private let maxInspectBytes: Int
        private var continuation: CheckedContinuation<URLSniffOutcome?, Never>?
        private var didResume = false
        private var cancelledByCaller = false
        private var earlyFinished = false
        private var mime = ""
        private var finalURL: URL
        private var buffer = Data()

        init(fallbackURL: URL, maxInspectBytes: Int, continuation: CheckedContinuation<URLSniffOutcome?, Never>) {
            self.fallbackURL = fallbackURL
            self.maxInspectBytes = maxInspectBytes
            self.finalURL = fallbackURL
            self.continuation = continuation
        }

        func markCancelledByCaller() {
            lock.lock()
            cancelledByCaller = true
            lock.unlock()
        }

        func didReceive(response: URLResponse, task: URLSessionDataTask) -> URLSession.ResponseDisposition {
            lock.lock()
            defer { lock.unlock() }
            if cancelledByCaller {
                return .cancel
            }
            mime = response.mimeType?.lowercased() ?? ""
            finalURL = response.url ?? fallbackURL
            if mime.contains("mpegurl")
                || (!mime.isEmpty && !mime.contains("html") && !mime.contains("text/plain") && !mime.contains("json") && !mime.contains("xml") && !mime.contains("xhtml")) {
                earlyFinished = true
                return .cancel
            }
            return .allow
        }

        func didReceive(data: Data, task: URLSessionDataTask) {
            lock.lock()
            if cancelledByCaller || earlyFinished {
                lock.unlock()
                return
            }
            let remaining = max(0, maxInspectBytes - buffer.count)
            if remaining > 0 {
                buffer.append(data.prefix(remaining))
            }
            let prefix = String(data: buffer.prefix(256), encoding: .utf8) ?? ""
            let shouldStop = prefix.contains("#EXTM3U") || buffer.count >= maxInspectBytes
            if shouldStop {
                earlyFinished = true
            }
            lock.unlock()
            if shouldStop {
                task.cancel()
            }
        }

        func didComplete(error: Error?) {
            lock.lock()
            let result: URLSniffOutcome?
            if cancelledByCaller {
                result = nil
            } else if earlyFinished || error == nil {
                result = URLSniffOutcome(mime: mime, finalURL: finalURL, data: buffer)
            } else {
                result = nil
            }
            guard !didResume, let cont = continuation else {
                lock.unlock()
                return
            }
            didResume = true
            continuation = nil
            lock.unlock()
            cont.resume(returning: result)
        }
    }

    private final class CancelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionDataTask?
        private weak var state: TaskState?
        private var cancelled = false

        func attach(task: URLSessionDataTask, state: TaskState) {
            lock.lock()
            self.task = task
            self.state = state
            let alreadyCancelled = cancelled
            lock.unlock()
            if alreadyCancelled {
                state.markCancelledByCaller()
                task.cancel()
            }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let task = self.task
            let state = self.state
            lock.unlock()
            state?.markCancelledByCaller()
            task?.cancel()
        }
    }

    private let lock = NSLock()
    private var statesByTaskID: [Int: TaskState] = [:]

    func probeOrStreamToFile(
        request: URLRequest,
        session: URLSession,
        handle: FileHandle,
        expectedTotal: Int64?,
        onProgress: (@Sendable (Double) -> Void)?
    ) async -> TempProbeOutcome {
        let cancelBox = CancelBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let task = session.dataTask(with: request)
                let state = ProbeTaskState(
                    handle: handle,
                    expectedTotal: expectedTotal,
                    onProgress: onProgress,
                    continuation: continuation
                )
                lock.lock()
                statesByTaskID[task.taskIdentifier] = state
                lock.unlock()
                cancelBox.attach(task: task, state: state)
                task.resume()
            }
        } onCancel: {
            cancelBox.cancel()
        }
    }

    func streamRange(
        request: URLRequest,
        session: URLSession,
        handle: FileHandle,
        start: Int64,
        end: Int64,
        knownTotal: Int64?,
        onProgress: (@Sendable (Double) -> Void)?
    ) async -> RangeStreamOutcome {
        let cancelBox = CancelBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let task = session.dataTask(with: request)
                let state = RangeStreamState(
                    handle: handle, start: start, end: end, total: knownTotal,
                    onProgress: onProgress, continuation: continuation
                )
                lock.lock()
                statesByTaskID[task.taskIdentifier] = state
                lock.unlock()
                cancelBox.attach(task: task, state: state)
                task.resume()
            }
        } onCancel: {
            cancelBox.cancel()
        }
    }

    func sniffURL(
        request: URLRequest,
        session: URLSession,
        maxInspectBytes: Int
    ) async -> URLSniffOutcome? {
        guard let reqURL = request.url else { return nil }
        let cancelBox = CancelBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let task = session.dataTask(with: request)
                let state = SniffTaskState(
                    fallbackURL: reqURL,
                    maxInspectBytes: maxInspectBytes,
                    continuation: continuation
                )
                lock.lock()
                statesByTaskID[task.taskIdentifier] = state
                lock.unlock()
                cancelBox.attach(task: task, state: state)
                task.resume()
            }
        } onCancel: {
            cancelBox.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        let state = statesByTaskID[dataTask.taskIdentifier]
        lock.unlock()
        guard let state else {
            // A plain `data(for:)` request sharing this session: let it run.
            completionHandler(.allow)
            return
        }
        completionHandler(state.didReceive(response: response, task: dataTask))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let state = statesByTaskID[dataTask.taskIdentifier]
        lock.unlock()
        state?.didReceive(data: data, task: dataTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let state = statesByTaskID.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        state?.didComplete(error: error)
    }
}