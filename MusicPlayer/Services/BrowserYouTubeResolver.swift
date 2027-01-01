import Foundation
import UIKit
import WebKit

/// Built-in WKWebView-backed YouTube finder & player resolver.
/// Shares `.default()` cookies with `BrowserTabView` so playlists and videos resolve inside
/// the user's real browser session when unauthenticated InnerTube requests fail or return bots/403,
/// and supports locating exact track videos inside the built-in browser.
@MainActor
final class BrowserYouTubeResolver: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    static let shared = BrowserYouTubeResolver()

    @MainActor
    private final class WeakScriptProxy: NSObject, WKScriptMessageHandler {
        weak var target: WKScriptMessageHandler?
        init(_ target: WKScriptMessageHandler) { self.target = target }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(userContentController, didReceive: message)
        }
    }

    private var webView: WKWebView?
    private weak var hostContainerView: UIView?
    private var isBusy = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    private var activeVideoID: String?
    private var activeWatchURL: URL?
    private var activeResolveContinuation: CheckedContinuation<YouTubeResolvedResult?, Never>?
    private var activeTimeoutTask: Task<Void, Never>?
    private var fallbackStreamURLs: [DetectedBrowserMedia] = []
    private var pendingJSONResult: YouTubeResolvedResult?
    private var activeResolveGeneration: UUID = UUID()
    private var domAuthGateReason: String?
    private var domAuthGateConfirmCount = 0
    private var idleCleanupTask: Task<Void, Never>?
    private var lastStreamContextByURL: [String: URL] = [:]

    private var activePageFinishContinuation: CheckedContinuation<Void, Never>?
    private var activePageFinishToken: UUID?
    private var memoryWarningObserver: NSObjectProtocol?

    private override init() {
        super.init()
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.releaseIdleWebView()
            }
        }
    }

    private static var cachedCookieState: (value: String?, fetchedAt: Date)?

    static func cachedYouTubeCookieHeader() -> String? {
        cachedCookieState?.value
    }

    static func hasSignedInYouTubeCookies(timeoutSeconds: Double = 0.5) async -> Bool {
        let header = await youtubeCookieHeader(timeoutSeconds: timeoutSeconds)
        return YouTubeStreamResolver.hasSignedInCookies(header)
    }

    /// Reads current YouTube & Google session cookies from the shared built-in browser data store,
    /// caching in memory for 60s and bounding WebKit IPC wait so interactive taps never hang.
    static func youtubeCookieHeader(forceRefresh: Bool = false, timeoutSeconds: Double = 1.0) async -> String? {
        if !forceRefresh,
           let cached = cachedCookieState,
           Date().timeIntervalSince(cached.fetchedAt) < 60 {
            return cached.value
        }
        let fallback = cachedCookieState?.value
        let gate = ResumeOnceGate()
        return await withCheckedContinuation { continuation in
            Task { @MainActor in
                let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
                let now = Date()
                let pairs = cookies.compactMap { cookie -> String? in
                    let domain = cookie.domain.lowercased()
                    let matchesYouTube = domain.hasSuffix("youtube.com")
                        || domain.hasSuffix("youtu.be")
                        || domain.hasSuffix("google.com")
                        || domain == "youtube.com"
                    guard matchesYouTube else { return nil }
                    if let exp = cookie.expiresDate, exp <= now { return nil }
                    return "\(cookie.name)=\(cookie.value)"
                }
                let header = pairs.isEmpty ? nil : pairs.joined(separator: "; ")
                cachedCookieState = (header, now)
                if gate.claim() {
                    continuation.resume(returning: header)
                }
            }
            Task { @MainActor in
                let ns = UInt64(max(0.2, timeoutSeconds) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
                if gate.claim() {
                    continuation.resume(returning: fallback)
                }
            }
        }
    }

    /// Releases the internal offscreen WKWebView once a batch queue finishes to reclaim memory.
    func releaseIdleWebView() {
        guard !isBusy else { return }
        idleCleanupTask?.cancel()
        idleCleanupTask = nil
        webView?.stopLoading()
        webView?.loadHTMLString("", baseURL: nil)
        webView?.removeFromSuperview()
        webView = nil
        hostContainerView = nil
    }

    private func scheduleIdleWebViewCleanup(afterSeconds seconds: Double = 120.0) {
        idleCleanupTask?.cancel()
        idleCleanupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.isBusy else { return }
            self.releaseIdleWebView()
        }
    }

    /// Cancels any currently running browser resolve/page load so Stop -> Retry starts immediately.
    func cancelPendingOperations() {
        idleCleanupTask?.cancel()
        idleCleanupTask = nil
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        resumePageFinishIfPending()
        resumeActiveResolve(with: nil)
        webView?.stopLoading()
    }

    /// Finds an exact YouTube video ID inside the built-in browser search page when InnerTube search fails.
    func findVideoIDInBrowser(title: String, artist: String) async -> String? {
        let query = [artist, title]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !query.isEmpty,
              let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let searchURL = URL(string: "https://m.youtube.com/results?search_query=\(encoded)") else {
            return nil
        }

        guard await acquireLock(timeoutSeconds: 15.0) else { return nil }
        defer { releaseLock() }

        guard let wv = ensureWebView() else { return nil }
        await loadAndWait(url: searchURL, in: wv, timeoutSeconds: 8)

        let jsTokens = (title + " " + artist)
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 2 }
        let tokensJSON = (try? String(data: JSONSerialization.data(withJSONObject: Array(Set(jsTokens).prefix(8))), encoding: .utf8)) ?? "[]"
        let js = """
        (function() {
            var wanted = \(tokensJSON);
            var links = Array.prototype.slice.call(document.querySelectorAll('a[href*="/watch?v="]'));
            var fallbackId = '';
            for (var i = 0; i < links.length; i++) {
                var a = links[i];
                if (a.closest('ytm-promoted-video-renderer, ytd-ad-slot-renderer, [data-ad], ad-slot-renderer')) continue;
                var href = a.getAttribute('href') || '';
                if (href.indexOf('/shorts/') !== -1) continue;
                var m = href.match(/[?&]v=([A-Za-z0-9_-]{11})/);
                if (!m || !m[1]) continue;
                if (!fallbackId) fallbackId = m[1];
                var card = a.closest('ytm-video-with-context-renderer, ytm-compact-video-renderer, ytd-video-renderer') || a;
                var txt = (card.innerText || a.innerText || a.getAttribute('aria-label') || '').toLowerCase();
                if (!wanted.length) return m[1];
                for (var t = 0; t < wanted.length; t++) {
                    if (txt.indexOf(wanted[t]) !== -1) return m[1];
                }
            }
            return fallbackId;
        })();
        """
        for attempt in 0..<7 {
            if Task.isCancelled { return nil }
            if let raw = await evaluateJS(js, in: wv), !raw.isEmpty {
                return raw
            }
            if attempt < 6 {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        return nil
    }

    /// Resolves playable streams for a YouTube video inside the built-in browser WKWebView,
    /// capturing `ytInitialPlayerResponse`, `/youtubei/v1/player`, and `#movie_player.getPlayerResponse()`.
    func resolveStreamsInBrowser(
        videoID: String,
        priorityLockTimeout: Double = 3.0,
        highPriority: Bool = false,
        maxWaitSeconds: Double? = nil
    ) async -> (result: YouTubeResolvedResult, cookiesHeader: String?)? {
        let cleanID = videoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty,
              let watchURL = URL(string: "https://m.youtube.com/watch?v=\(cleanID)") else {
            return nil
        }

        // Skip WKWebView immediately while backgrounded/locked so frozen WebContent processes
        // never stall for 11-12.5s holding the global serial lock.
        if UIApplication.shared.applicationState == .background {
            return nil
        }

        guard await acquireLock(timeoutSeconds: priorityLockTimeout, highPriority: highPriority) else { return nil }
        defer { releaseLock() }

        if UIApplication.shared.applicationState == .background {
            return nil
        }

        idleCleanupTask?.cancel()
        idleCleanupTask = nil

        guard let wv = ensureWebView() else { return nil }
        // Start loading immediately without blocking on WKHTTPCookieStore IPC; cookies are refreshed after resolution.
        let cookiesHeader = Self.cachedYouTubeCookieHeader()

        activeVideoID = cleanID
        activeWatchURL = watchURL
        fallbackStreamURLs = []
        pendingJSONResult = nil
        domAuthGateReason = nil
        domAuthGateConfirmCount = 0
        activeResolveGeneration = UUID()

        let result: YouTubeResolvedResult? = await withCheckedContinuation { continuation in
            self.activeResolveContinuation = continuation
            let isBackground = UIApplication.shared.applicationState == .background
            let defaultMs = isBackground ? 6_000 : 9_000
            let maxWaitMs = maxWaitSeconds.map { max(1_500, min(defaultMs, Int($0 * 1000))) } ?? defaultMs
            let stepMs = 250
            let autoplayFlag = MediaManager.shared.hasActiveOrInterruptedPlayback ? "0" : "1"
            let embedURL = URL(string: "https://www.youtube.com/embed/\(cleanID)?autoplay=\(autoplayFlag)&playsinline=1&enablejsapi=1")

            var deadline = Date().addingTimeInterval(Double(maxWaitMs) / 1000)
            self.activeTimeoutTask = Task { [weak self] in
                var triedEmbedFallback = false
                var stepIdx = 0
                while Date() < deadline, stepIdx < 48 {
                    try? await Task.sleep(nanoseconds: UInt64(stepMs) * 1_000_000)
                    guard !Task.isCancelled else { return }
                    if self?.activeResolveContinuation == nil { return }
                    await self?.pollPlayerResponseFromDOM()
                    if self?.activeResolveContinuation == nil { return }
                    // If /watch hits a bot-check or login gate while signed out, pivot once to /embed/ which often deciphers cleanly.
                    if let self,
                       stepIdx >= 3,
                       self.domAuthGateConfirmCount >= 2,
                       self.fallbackStreamURLs.isEmpty,
                       (self.pendingJSONResult?.streams.isEmpty ?? true) {
                        if !triedEmbedFallback, let embedURL {
                            triedEmbedFallback = true
                            DebugLogBuffer.shared.append("MJRM yt browser vid=\(cleanID) pivot=/embed/")
                            self.domAuthGateReason = nil
                            self.domAuthGateConfirmCount = 0
                            self.activeWatchURL = embedURL
                            self.webView?.load(URLRequest(url: embedURL))
                            let extended = Date().addingTimeInterval(isBackground ? 2.5 : 3.5)
                            if extended > deadline { deadline = extended }
                            stepIdx += 1
                            continue
                        }
                        break
                    }
                    stepIdx += 1
                }
                guard !Task.isCancelled else { return }
                await self?.finishActiveResolveWithFallback()
            }

            // Outer failsafe if evaluateJS in pollPlayerResponseFromDOM stalls past the deadline.
            let gen = self.activeResolveGeneration
            Task { @MainActor [weak self] in
                let failsafeNs = UInt64(maxWaitMs + 5_000) * 1_000_000
                try? await Task.sleep(nanoseconds: failsafeNs)
                guard let self, self.activeResolveGeneration == gen, self.activeResolveContinuation != nil else { return }
                self.resumeActiveResolve(with: nil)
            }

            wv.load(URLRequest(url: watchURL))
        }

        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        let resolvedContextURL = activeWatchURL ?? watchURL
        activeVideoID = nil
        activeWatchURL = nil
        fallbackStreamURLs = []
        pendingJSONResult = nil
        let capturedAuthReason = domAuthGateReason
        domAuthGateReason = nil
        domAuthGateConfirmCount = 0

        guard let result, !result.streams.isEmpty else {
            wv.stopLoading()
            wv.loadHTMLString("", baseURL: nil)
            if let capturedAuthReason, !capturedAuthReason.isEmpty {
                let errRes = YouTubeResolvedResult(
                    videoID: cleanID,
                    title: result?.title ?? "YouTube Video",
                    author: result?.author,
                    durationSeconds: result?.durationSeconds,
                    streams: [],
                    errorReason: YouTubeStreamResolver.userFacingStreamErrorMessage(
                        capturedAuthReason,
                        fallback: "Could not load stream for this video."
                    )
                )
                return (errRes, cookiesHeader)
            }
            return nil
        }

        // Keep live watch/embed page warm for 120s so follow-up resolves/downloads skip cold WebView boot (torn down on memory warning).
        scheduleIdleWebViewCleanup(afterSeconds: 120.0)

        let updatedCookies = await Self.youtubeCookieHeader(forceRefresh: true, timeoutSeconds: 0.6) ?? cookiesHeader
        let patchedStreams = result.streams.compactMap { stream -> DetectedBrowserMedia? in
            if WebMediaDownloader.isSABROrUMPURL(stream.url) {
                return nil
            }
            let cleanedMainURL = stream.isHLS ? stream.url : YouTubeStreamResolver.cleanGooglevideoURL(stream.url)
            let cleanedPairedURL: URL?
            if let paired = stream.pairedAudioURL {
                guard !WebMediaDownloader.isSABROrUMPURL(paired) else {
                    // Never keep an orphaned silent video-only stream when its paired audio URL was SABR/UMP.
                    return nil
                }
                cleanedPairedURL = YouTubeStreamResolver.cleanGooglevideoURL(paired)
            } else {
                cleanedPairedURL = nil
            }
            let streamReferer = stream.referer.flatMap(URL.init(string:)) ?? resolvedContextURL
            lastStreamContextByURL[cleanedMainURL.absoluteString] = streamReferer
            if let paired = cleanedPairedURL {
                lastStreamContextByURL[paired.absoluteString] = streamReferer
            }
            var mergedHeaders = stream.customHeaders ?? [:]
            if let updatedCookies, !updatedCookies.isEmpty, mergedHeaders["Cookie"] == nil {
                mergedHeaders["Cookie"] = updatedCookies
            }
            if mergedHeaders["User-Agent"] == nil {
                mergedHeaders["User-Agent"] = WebMediaDownloader.browserUserAgent
            }
            if mergedHeaders["Referer"] == nil {
                mergedHeaders["Referer"] = streamReferer.absoluteString
            }
            return DetectedBrowserMedia(
                url: cleanedMainURL,
                pairedAudioURL: cleanedPairedURL,
                isHLS: stream.isHLS,
                isAudio: stream.isAudio,
                title: stream.title,
                author: stream.author,
                qualityLabel: stream.qualityLabel,
                referer: streamReferer.absoluteString,
                customHeaders: mergedHeaders,
                durationSeconds: stream.durationSeconds,
                isActivelyPlaying: false
            )
        }
        let patched = YouTubeResolvedResult(
            videoID: result.videoID,
            title: result.title,
            author: result.author,
            durationSeconds: result.durationSeconds,
            streams: patchedStreams,
            errorReason: result.errorReason
        )
        return (patched, updatedCookies)
    }

    /// Loads a YouTube playlist URL in the built-in browser and extracts `window.ytInitialData`
    /// (supports private / Watch Later / Liked Music / age-restricted playlists when logged into the browser).
    func extractPlaylistInitialDataInBrowser(url: URL) async -> (json: [String: Any], cookiesHeader: String?)? {
        guard await acquireLock(timeoutSeconds: 15.0) else { return nil }
        defer { releaseLock() }

        guard let wv = ensureWebView() else { return nil }
        await loadAndWait(url: url, in: wv, timeoutSeconds: 12)

        let pollJS = """
        (function() {
            try {
                var docTitle = (document.title || '')
                    .replace(/\\s*-\\s*YouTube Music\\s*$/i, '')
                    .replace(/\\s*-\\s*YouTube\\s*$/i, '')
                    .trim();

                var data = (window.ytInitialData && typeof window.ytInitialData === 'object')
                    ? window.ytInitialData : null;
                if (data) {
                    var serialized = JSON.stringify(data);
                    if (serialized.indexOf('playlistVideoRenderer') !== -1 ||
                        serialized.indexOf('playlistPanelVideoRenderer') !== -1 ||
                        serialized.indexOf('musicResponsiveListItemRenderer') !== -1 ||
                        serialized.indexOf('lockupViewModel') !== -1) {
                        return serialized;
                    }
                }

                var items = [];
                var seen = {};
                var selectors = [
                    'ytm-playlist-video-renderer',
                    'ytd-playlist-video-renderer',
                    'ytm-compact-video-renderer',
                    'ytmusic-responsive-list-item-renderer',
                    'yt-lockup-view-model'
                ];
                var nodes = document.querySelectorAll(selectors.join(','));
                for (var i = 0; i < nodes.length; i++) {
                    var node = nodes[i];
                    var link = node.querySelector('a[href*="watch?v="], a[href*="v="]');
                    if (!link) continue;
                    var href = link.getAttribute('href') || '';
                    var m = href.match(/[?&]v=([A-Za-z0-9_-]{11})/);
                    if (!m) continue;
                    var vid = m[1];
                    if (seen[vid]) continue;
                    seen[vid] = true;

                    var titleEl = node.querySelector('#video-title, h3, h4, .media-item-headline, .title, yt-formatted-string');
                    var title = (titleEl ? titleEl.textContent : link.textContent) || '';
                    title = title.replace(/\\s+/g, ' ').trim();
                    if (!title || title === '[Deleted video]' || title === '[Private video]') continue;

                    var bylineEl = node.querySelector('#byline, .media-item-byline, .secondary-flex-columns, ytd-channel-name, .subtitle');
                    var artist = bylineEl ? (bylineEl.textContent || '').replace(/\\s+/g, ' ').trim() : '';

                    var durEl = node.querySelector('ytd-thumbnail-overlay-time-status-renderer, ytm-thumbnail-overlay-time-status-renderer, .badge-shape-wiz__text');
                    var duration = durEl ? (durEl.textContent || '').trim() : '';

                    items.push({ videoId: vid, title: title, artist: artist, duration: duration });
                }

                if (items.length === 0) {
                    var listMatch = (window.location.href || '').match(/[?&]list=([^&]+)/);
                    var links = document.querySelectorAll('a[href*="/watch?v="]');
                    for (var j = 0; j < links.length; j++) {
                        var a = links[j];
                        var h = a.getAttribute('href') || '';
                        if (listMatch && h.indexOf('list=') === -1 &&
                            !a.closest('ytm-playlist-video-list-renderer, ytd-playlist-video-list-renderer, ytm-section-list-renderer, ytmusic-playlist-shelf-renderer')) {
                            continue;
                        }
                        var vm = h.match(/[?&]v=([A-Za-z0-9_-]{11})/);
                        if (!vm || seen[vm[1]]) continue;
                        var label = (a.getAttribute('aria-label') || a.textContent || '').replace(/\\s+/g, ' ').trim();
                        if (!label || label.length < 2) continue;
                        seen[vm[1]] = true;
                        items.push({ videoId: vm[1], title: label, artist: '', duration: '' });
                    }
                }

                if (items.length > 0) {
                    return JSON.stringify({
                        '__domFallback': items,
                        '__domTitle': docTitle
                    });
                }
            } catch (e) {}
            return '';
        })();
        """
        var capturedJSON: [String: Any]?
        var domCandidate: [String: Any]?
        for attempt in 0..<18 {
            if attempt == 3 || attempt == 8 {
                _ = await evaluateJS("window.scrollBy(0, 600);", in: wv, timeoutSeconds: 3.0)
            }
            if let raw = await evaluateJS(pollJS, in: wv, timeoutSeconds: 4.0) as? String,
               !raw.isEmpty,
               let data = raw.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if dict["__domFallback"] != nil {
                    domCandidate = dict
                    if attempt >= 5 { break }
                } else {
                    capturedJSON = dict
                    break
                }
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
        }

        let finalJSON = capturedJSON ?? domCandidate
        let cookies = await Self.youtubeCookieHeader(forceRefresh: true)
        wv.stopLoading()
        wv.loadHTMLString("", baseURL: nil)

        guard let finalJSON else { return nil }
        return (finalJSON, cookies)
    }

    // MARK: - Lock & WebView Setup

    @discardableResult
    private func acquireLock(timeoutSeconds: Double? = nil, highPriority: Bool = false) async -> Bool {
        if !isBusy {
            isBusy = true
            return true
        }
        let waiterID = UUID()
        return await withCheckedContinuation { continuation in
            let waiter = (id: waiterID, continuation: continuation)
            if highPriority {
                waiters.insert(waiter, at: 0)
            } else {
                waiters.append(waiter)
            }
            if let timeoutSeconds {
                Task { @MainActor [weak self] in
                    let ns = UInt64(max(0.2, timeoutSeconds) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: ns)
                    guard let self else { return }
                    if let idx = self.waiters.firstIndex(where: { $0.id == waiterID }) {
                        let expired = self.waiters.remove(at: idx)
                        expired.continuation.resume(returning: false)
                    }
                }
            }
        }
    }

    private func releaseLock() {
        isBusy = false
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            isBusy = true
            next.continuation.resume(returning: true)
        }
    }

    private func ensureWebView() -> WKWebView? {
        if let existing = webView {
            attachToKeyWindowIfNeeded(existing)
            return existing
        }

        let ucc = WKUserContentController()
        let proxy = WeakScriptProxy(self)
        ucc.add(proxy, name: "ytResolverPlayerJSON")
        ucc.add(proxy, name: "ytResolverMediaURL")
        ucc.addUserScript(WKUserScript(
            source: Self.resolverBootstrapJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))

        let config = WKWebViewConfiguration()
        config.userContentController = ucc
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = false
        config.allowsPictureInPictureMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = .all

        let wv = WKWebView(frame: CGRect(x: -400, y: -400, width: 320, height: 180), configuration: config)
        wv.customUserAgent = WebMediaDownloader.browserUserAgent
        wv.alpha = 0.01
        wv.isUserInteractionEnabled = false
        wv.isHidden = false
        wv.navigationDelegate = self
        attachToKeyWindowIfNeeded(wv)
        self.webView = wv
        return wv
    }

    private func attachToKeyWindowIfNeeded(_ wv: WKWebView) {
        if wv.superview != nil { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.flatMap(\.windows).first
        if let keyWindow {
            keyWindow.insertSubview(wv, at: 0)
            hostContainerView = keyWindow
        }
    }

    private func loadAndWait(url: URL, in wv: WKWebView, timeoutSeconds: Double) async {
        let token = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.activePageFinishContinuation = continuation
            self.activePageFinishToken = token
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                // Only time out the load that scheduled this timer, not a later one.
                guard let self, self.activePageFinishToken == token else { return }
                self.resumePageFinishIfPending()
            }
            wv.load(URLRequest(url: url))
        }
    }

    private func resumePageFinishIfPending() {
        guard let cont = activePageFinishContinuation else { return }
        activePageFinishContinuation = nil
        activePageFinishToken = nil
        cont.resume()
    }

    /// `evaluateJavaScript` can stay unanswered forever when WebKit suspends the web content process
    /// (app in background, memory pressure). Because every browser operation holds `isBusy`, one hung
    /// call used to block ALL later browser resolves — after Stop → Retry nothing would ever download.
    /// This bounds every JS call with a timeout.
    private func evaluateJS(_ js: String, in wv: WKWebView, timeoutSeconds: Double = 4) async -> String? {
        let gate = ResumeOnceGate()
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            wv.evaluateJavaScript(js) { result, _ in
                let text = result as? String
                if gate.claim() { continuation.resume(returning: text) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                if gate.claim() { continuation.resume(returning: nil) }
            }
        }
    }

    /// WebKit's content process can be killed by iOS. Drop the dead web view and unblock any waiter.
    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in
            self.resumePageFinishIfPending()
            self.resumeActiveResolve(with: nil)
            if self.webView === webView {
                self.webView?.removeFromSuperview()
                self.webView = nil
                self.hostContainerView = nil
            }
        }
    }

    private func pollPlayerResponseFromDOM() async {
        guard let wv = webView, activeResolveContinuation != nil || activeWatchURL != nil else { return }
        let js = """
        (function() {
            try {
                // 1. Auto-confirm viewer-discretion / content-warning / consent dialogs ("I understand and wish to proceed"),
                //    strictly skipping account "Sign in" or identity verification prompts so auth flows are never clicked.
                var proceedRe = /understand|wish to proceed|proceed|confirm your age|continue watching|accept all|i agree/i;
                var errScopes = document.querySelectorAll('ytm-player-error-message-renderer, #player-error-message-renderer, yt-player-error-message-renderer, .ytp-error-content-wrap, .ytm-player-error-message-renderer, ytm-confirm-dialog-renderer, yt-confirm-dialog-renderer, .yt-spec-dialog-layout, #player-container-id, tp-yt-paper-dialog, ytd-player-error-message-renderer');
                for (var s = 0; s < errScopes.length; s++) {
                    var btns = errScopes[s].querySelectorAll('button, [role="button"], a');
                    for (var b = 0; b < btns.length; b++) {
                        var btn = btns[b];
                        var btxt = ((btn.innerText || btn.textContent || btn.getAttribute('aria-label') || '') + '').trim();
                        if (btxt && proceedRe.test(btxt) && !/sign\\s*in|log\\s*in|create\\s*account|switch\\s*account|verify\\s*your\\s*identity/i.test(btxt)) {
                            try { btn.click(); } catch (err) {}
                        }
                    }
                }

                // 2. Wake YouTube player & <video> silently ONLY when MuseJRM has no active or interrupted playback,
                // so a background playlist fallback NEVER triggers WebKit audio session interruptions or hijacks NowPlaying.
                var allowSilentVideoWake = \(MediaManager.shared.hasActiveOrInterruptedPlayback ? "false" : "true");
                window.__mpBlockMediaPlay = !allowSilentVideoWake;
                var p = document.getElementById('movie_player') || document.querySelector('#movie_player') || document.querySelector('.html5-video-player');
                var isAdShowing = !!(p && p.classList && (p.classList.contains('ad-showing') || p.classList.contains('ad-interrupting')));
                var expectedVid = '\(activeVideoID?.replacingOccurrences(of: "'", with: "\\'") ?? "")';
                var v = document.querySelector('video');
                if (v) {
                    v.defaultMuted = true;
                    v.muted = true;
                    v.volume = 0;
                    try { v.setAttribute('muted', ''); v.setAttribute('playsinline', ''); } catch (e) {}
                    if (allowSilentVideoWake && v.paused) {
                        var pPromise = v.play();
                        if (pPromise && typeof pPromise.catch === 'function') pPromise.catch(function(){});
                    }
                    if (!isAdShowing && (v.currentSrc || v.src)) {
                        var src = v.currentSrc || v.src;
                        if ((src.indexOf('googlevideo.com/videoplayback') !== -1 || src.indexOf('.m3u8') !== -1 || src.indexOf('/manifest/hls') !== -1) && src.indexOf('ump=1') === -1) {
                            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.ytResolverMediaURL) {
                                window.webkit.messageHandlers.ytResolverMediaURL.postMessage({ url: src });
                            }
                        }
                    }
                }
                if (p) {
                    try { if (typeof p.mute === 'function') p.mute(); } catch (e) {}
                    if (allowSilentVideoWake) {
                        try { if (typeof p.playVideo === 'function') p.playVideo(); } catch (e) {}
                    }
                }
                if (allowSilentVideoWake && (!v || !(v.currentSrc || v.src))) {
                    document.querySelectorAll('.ytp-large-play-button, .ytm-custom-control-play-button, button[aria-label="Play"], button[aria-label*="Play video" i]').forEach(function(playBtn) {
                        try { playBtn.click(); } catch (e) {}
                    });
                }

                var pr = null;
                if (p && typeof p.getPlayerResponse === 'function') {
                    pr = p.getPlayerResponse();
                }
                if (!pr && window.ytInitialPlayerResponse) {
                    pr = window.ytInitialPlayerResponse;
                }
                if (pr) {
                    var prVid = (pr.videoDetails && pr.videoDetails.videoId) ? String(pr.videoDetails.videoId) : '';
                    if (expectedVid && prVid && prVid !== expectedVid) {
                        pr = null;
                    }
                }
                if (pr) {
                    if (pr.streamingData) return JSON.stringify(pr);
                    if (document.readyState === 'complete' && pr.playabilityStatus && pr.playabilityStatus.status === 'LOGIN_REQUIRED') {
                        return JSON.stringify({
                            __mpAuthGate: true,
                            reason: pr.playabilityStatus.reason || 'Sign in to confirm your age',
                            title: (pr.videoDetails && pr.videoDetails.title) || ''
                        });
                    }
                }
            } catch (e) {}
            return '';
        })();
        """
        guard let raw = await evaluateJS(js, in: wv), !raw.isEmpty else { return }
        if raw.contains("\"__mpAuthGate\""),
           let data = raw.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           obj["__mpAuthGate"] as? Bool == true {
            domAuthGateReason = (obj["reason"] as? String) ?? "Sign in to confirm your age"
            domAuthGateConfirmCount += 1
            return
        }
        handleCapturedPlayerJSON(raw, visitorData: nil)
    }

    private func handleCapturedPlayerJSON(_ rawJSON: String, visitorData: String?, completeImmediately: Bool = false) {
        guard let videoID = activeVideoID,
              let watchURL = activeWatchURL,
              let data = rawJSON.data(using: .utf8) else {
            return
        }
        if let visitorData, !visitorData.isEmpty {
            Task { await YouTubeStreamResolver.cacheVisitorData(visitorData) }
        }
        let headers = [
            "User-Agent": WebMediaDownloader.browserUserAgent,
            "Referer": watchURL.absoluteString
        ]
        guard let parsed = YouTubeStreamResolver.parsePlayerResponseJSON(
            data,
            videoID: videoID,
            sourcePageURL: watchURL,
            headers: headers
        ), !parsed.streams.isEmpty else {
            return
        }
        if let vd = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["responseContext"] as? [String: Any],
           let respVD = vd["visitorData"] as? String {
            Task { await YouTubeStreamResolver.cacheVisitorData(respVD) }
        }

        self.pendingJSONResult = parsed
        if completeImmediately {
            self.resumeActiveResolve(with: parsed)
            return
        }
        let gen = self.activeResolveGeneration
        Task { @MainActor [weak self] in
            let reachable = await YouTubeStreamResolver.filterReachableStreams(parsed.streams)
            guard let self,
                  self.activeResolveGeneration == gen,
                  self.activeVideoID == videoID,
                  self.activeResolveContinuation != nil else {
                return
            }
            if !reachable.isEmpty {
                let verified = YouTubeResolvedResult(
                    videoID: parsed.videoID,
                    title: parsed.title,
                    author: parsed.author,
                    durationSeconds: parsed.durationSeconds,
                    streams: reachable,
                    errorReason: parsed.errorReason
                )
                self.resumeActiveResolve(with: verified)
            }
        }
    }

    private func resumeActiveResolve(with result: YouTubeResolvedResult?) {
        guard let cont = activeResolveContinuation else { return }
        activeResolveContinuation = nil
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        webView?.evaluateJavaScript(
            "document.querySelectorAll('video,audio').forEach(function(m){try{m.muted=true;m.volume=0;m.pause();}catch(e){}});"
        )
        cont.resume(returning: result)
    }

    private func finishActiveResolveWithFallback() async {
        await pollPlayerResponseFromDOM()
        guard activeResolveContinuation != nil else { return }
        let jsonMeta = pendingJSONResult
        let expectedDur = jsonMeta?.durationSeconds
        let filteredFallbacks = fallbackStreamURLs.filter { stream in
            guard let expectedDur, expectedDur >= 45 else { return true }
            if let comps = URLComponents(url: stream.url, resolvingAgainstBaseURL: false),
               let durStr = comps.queryItems?.first(where: { $0.name.lowercased() == "dur" })?.value,
               let urlDur = Double(durStr), urlDur.isFinite, urlDur > 0 {
                // Reject short pre-roll ad videoplayback streams (e.g. 5s/15s/30s ads on a 3+ min song).
                if urlDur <= 35 && expectedDur >= 60 { return false }
                if urlDur < expectedDur * 0.55 { return false }
            }
            return true
        }
        if !filteredFallbacks.isEmpty, let vid = activeVideoID {
            var enriched = filteredFallbacks.map { stream in
                DetectedBrowserMedia(
                    url: stream.url,
                    pairedAudioURL: stream.pairedAudioURL,
                    isHLS: stream.isHLS,
                    isAudio: stream.isAudio,
                    title: stream.title ?? jsonMeta?.title,
                    author: stream.author ?? jsonMeta?.author,
                    qualityLabel: stream.qualityLabel,
                    referer: stream.referer,
                    customHeaders: stream.customHeaders,
                    durationSeconds: stream.durationSeconds ?? jsonMeta?.durationSeconds,
                    isActivelyPlaying: stream.isActivelyPlaying
                )
            }
            var pairedItem: DetectedBrowserMedia?
            if let audioCandidate = enriched.first(where: { $0.isAudio && !$0.isHLS }),
               let videoCandidate = enriched.first(where: { !$0.isAudio && !$0.isHLS }) {
                pairedItem = DetectedBrowserMedia(
                    url: videoCandidate.url,
                    pairedAudioURL: audioCandidate.url,
                    isHLS: false,
                    isAudio: false,
                    title: videoCandidate.title,
                    author: videoCandidate.author,
                    qualityLabel: videoCandidate.qualityLabel,
                    referer: videoCandidate.referer,
                    customHeaders: videoCandidate.customHeaders,
                    durationSeconds: videoCandidate.durationSeconds,
                    isActivelyPlaying: false
                )
            }
            var prioritized: [DetectedBrowserMedia] = []
            if let pairedItem {
                prioritized.append(pairedItem)
            }
            if let extraJSON = jsonMeta?.streams {
                for s in extraJSON where !prioritized.contains(where: { $0.url == s.url }) {
                    prioritized.append(s)
                }
            }
            for s in enriched where !prioritized.contains(where: { $0.url == s.url }) {
                prioritized.append(s)
            }
            enriched = prioritized
            let rawTitle = webView?.title?
                .replacingOccurrences(of: " - YouTube", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackTitle = (rawTitle?.isEmpty == false) ? rawTitle! : "YouTube Video"
            let title = jsonMeta?.title ?? fallbackTitle
            let fallback = YouTubeResolvedResult(
                videoID: vid,
                title: title,
                author: jsonMeta?.author,
                durationSeconds: jsonMeta?.durationSeconds,
                streams: enriched,
                errorReason: nil
            )
            resumeActiveResolve(with: fallback)
        } else if let jsonMeta, !jsonMeta.streams.isEmpty {
            resumeActiveResolve(with: jsonMeta)
        } else {
            resumeActiveResolve(with: nil)
        }
    }

    /// Downloads a media stream inside the built-in logged-in `WKWebView` origin when external `URLSession`
    /// gets HTTP 403 on age-restricted, BotGuard, or cookie-bound videos (such as `m.youtube.com` streams).
    func downloadMediaInBrowser(
        url: URL,
        pageURL: URL?,
        ext: String = "mp4",
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> URL? {
        guard !Task.isCancelled else { return nil }
        guard await acquireLock(timeoutSeconds: 6.0) else { return nil }
        defer { releaseLock() }

        idleCleanupTask?.cancel()
        idleCleanupTask = nil

        guard let wv = ensureWebView() else { return nil }
        let resolvedPageURL = pageURL ?? lastStreamContextByURL[url.absoluteString]
        let contextURL: URL? = {
            if let resolvedPageURL, let scheme = resolvedPageURL.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                return resolvedPageURL
            }
            if url.host?.lowercased().contains("googlevideo.com") == true {
                return URL(string: "https://m.youtube.com/")
            }
            return nil
        }()

        if let contextURL {
            let targetVID = YouTubeStreamResolver.extractVideoID(from: contextURL)
            let currentVID = wv.url.flatMap { YouTubeStreamResolver.extractVideoID(from: $0) }
            let sameWatchPage = (targetVID != nil && targetVID == currentVID)
                || (wv.url?.absoluteString == contextURL.absoluteString)
            let sameHost = wv.url?.host?.lowercased() == contextURL.host?.lowercased()
            let needsLoad = targetVID != nil ? !sameWatchPage : !sameHost
            if needsLoad {
                await loadAndWait(url: contextURL, in: wv, timeoutSeconds: 8)
                for attempt in 0..<5 {
                    if Task.isCancelled { return nil }
                    let ready = await evaluateJS("document.readyState === 'complete' ? '1' : ''", in: wv)
                    if ready == "1" { break }
                    if attempt < 4 {
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                }
            }
        }

        guard !Task.isCancelled else { return nil }

        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("wv_dl_\(UUID().uuidString).\(ext)")
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: dest) else {
            try? FileManager.default.removeItem(at: dest)
            return nil
        }
        var succeeded = false
        defer {
            try? handle.close()
            wv.stopLoading()
            wv.loadHTMLString("", baseURL: nil)
            if !succeeded {
                try? FileManager.default.removeItem(at: dest)
            }
        }

        // Never throw an unhandled Promise rejection inside callAsyncJavaScript; always return a result object.
        let fetchChunkJS = """
        const res = await (async function() {
            async function tryFetch(urlToFetch, reqHeaders, cred) {
                const controller = new AbortController();
                const timer = setTimeout(() => controller.abort(), 18000);
                try {
                    const opts = { credentials: cred, signal: controller.signal };
                    if (reqHeaders && Object.keys(reqHeaders).length > 0) opts.headers = reqHeaders;
                    const r = await fetch(urlToFetch, opts);
                    clearTimeout(timer);
                    return r;
                } catch (e) {
                    clearTimeout(timer);
                    return null;
                }
            }
            const reqHeaders = (!useQueryRange && rangeHeader) ? { 'Range': rangeHeader } : null;
            const r = await tryFetch(targetUrl, reqHeaders, useCred ? 'include' : 'omit');
            if (!r) return { ok: false, status: 0, contentType: '' };
            if (!r.ok && r.status !== 206) {
                return { ok: false, status: r.status, contentType: (r.headers.get('content-type') || '') };
            }
            const ct = (r.headers.get('content-type') || '').toLowerCase();
            if (ct.indexOf('html') !== -1 || ct.indexOf('json') !== -1 || ct.indexOf('yt-ump') !== -1 || ct.indexOf('sabr') !== -1) {
                return { ok: false, status: 415, contentType: ct };
            }
            const cr = r.headers.get('content-range') || '';
            const cl = r.headers.get('content-length') || '';
            try {
                const buf = await r.arrayBuffer();
                const bytes = new Uint8Array(buf);
                if (bytes.length === 0) {
                    return { ok: true, status: r.status, contentRange: cr, contentLength: cl, b64: '', count: 0 };
                }
                let bin = '';
                const slice = 0x8000;
                for (let i = 0; i < bytes.length; i += slice) {
                    bin += String.fromCharCode.apply(null, bytes.subarray(i, i + slice));
                }
                return { ok: true, status: r.status, contentRange: cr, contentLength: cl, b64: btoa(bin), count: bytes.length };
            } catch (e) {
                return { ok: false, status: 0, contentType: ct };
            }
        })();
        return res;
        """

        // Also allow discovering a fresh in-page <video> / PerformanceObserver URL if initial URL was 403/expired.
        var activeURL = url
        if WebMediaDownloader.isSABROrUMPURL(activeURL) {
            return nil
        }
        let isGooglevideo = url.host?.lowercased().contains("googlevideo.com") == true
        var useCred = true
        var useQueryRange = false
        var offset: Int64 = 0
        let chunkSize: Int64 = 262_144
        var expectedTotal: Int64? = nil
        var clenTotal: Int64? = nil
        var contentRangeTotal: Int64? = nil
        if let comps = URLComponents(url: activeURL, resolvingAgainstBaseURL: false),
           let clenStr = comps.queryItems?.first(where: { $0.name.lowercased() == "clen" })?.value,
           let clen = Int64(clenStr), clen > 0 {
            expectedTotal = clen
            clenTotal = clen
        }

        if contextURL.flatMap({ YouTubeStreamResolver.extractVideoID(from: $0) }) != nil {
            self.fallbackStreamURLs = []
            self.activeVideoID = contextURL.flatMap { YouTubeStreamResolver.extractVideoID(from: $0) }
            self.activeWatchURL = contextURL
            await pollPlayerResponseFromDOM()
        }
        defer {
            self.activeVideoID = nil
            self.activeWatchURL = nil
            self.fallbackStreamURLs = []
        }

        var swappedToLiveVideoURL = false
        while true {
            if Task.isCancelled { return nil }
            if let expectedTotal, offset >= expectedTotal { break }
            let endByte: Int64 = expectedTotal.map { min(offset + chunkSize - 1, $0 - 1) } ?? (offset + chunkSize - 1)
            if endByte < offset { break }

            let requestURLString: String
            if useQueryRange, isGooglevideo {
                let sep = activeURL.absoluteString.contains("?") ? "&" : "?"
                requestURLString = "\(activeURL.absoluteString)\(sep)range=\(offset)-\(endByte)"
            } else {
                requestURLString = activeURL.absoluteString
            }

            let args: [String: Any] = [
                "targetUrl": requestURLString,
                "rangeHeader": "bytes=\(offset)-\(endByte)",
                "useCred": useCred,
                "useQueryRange": useQueryRange
            ]
            let rawDict = await callAsyncJavaScriptWithTimeout(
                wv,
                functionBody: fetchChunkJS,
                arguments: args,
                timeoutSeconds: 22.0
            )

            guard let dict = rawDict else { return nil }
            let ok = dict["ok"] as? Bool ?? false
            let status = dict["status"] as? Int ?? 0

            if !ok {
                if offset == 0 {
                    if useCred {
                        useCred = false
                        continue
                    }
                    if isGooglevideo && !useQueryRange {
                        // Switch to googlevideo's simple-CORS `&range=` URL query parameter mode with fresh credentials.
                        useQueryRange = true
                        useCred = true
                        continue
                    }
                }
                if offset == 0 && !swappedToLiveVideoURL, let contextURL {
                    swappedToLiveVideoURL = true
                    var pivotedEmbed = false
                    for step in 0..<10 {
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        if Task.isCancelled { return nil }
                        await pollPlayerResponseFromDOM()
                        let embedAutoplay = MediaManager.shared.hasActiveOrInterruptedPlayback ? "0" : "1"
                        if self.domAuthGateConfirmCount >= 1, !pivotedEmbed,
                           let vid = YouTubeStreamResolver.extractVideoID(from: contextURL),
                           let embedURL = URL(string: "https://www.youtube.com/embed/\(vid)?autoplay=\(embedAutoplay)&playsinline=1&enablejsapi=1") {
                            pivotedEmbed = true
                            self.domAuthGateReason = nil
                            self.domAuthGateConfirmCount = 0
                            self.activeWatchURL = embedURL
                            await loadAndWait(url: embedURL, in: wv, timeoutSeconds: 6)
                            continue
                        }
                        if step >= 3, !pivotedEmbed, self.fallbackStreamURLs.isEmpty,
                           let vid = YouTubeStreamResolver.extractVideoID(from: contextURL),
                           !(wv.url?.path.hasPrefix("/embed/") ?? false),
                           let embedURL = URL(string: "https://www.youtube.com/embed/\(vid)?autoplay=\(embedAutoplay)&playsinline=1&enablejsapi=1") {
                            pivotedEmbed = true
                            self.activeWatchURL = embedURL
                            await loadAndWait(url: embedURL, in: wv, timeoutSeconds: 6)
                            continue
                        }
                        let wantsAudio = ["m4a", "mp3", "aac", "ogg", "opus", "wav", "flac"].contains(ext.lowercased())
                        let matchedLiveStream: DetectedBrowserMedia? = wantsAudio
                            ? (self.fallbackStreamURLs.first(where: { $0.isAudio && !$0.isHLS && !WebMediaDownloader.isSABROrUMPURL($0.url) })
                                ?? self.fallbackStreamURLs.first(where: { !$0.isHLS && $0.pairedAudioURL == nil && !WebMediaDownloader.isSABROrUMPURL($0.url) }))
                            : (self.fallbackStreamURLs.first(where: { !$0.isHLS && !$0.isAudio && !WebMediaDownloader.isSABROrUMPURL($0.url) })
                                ?? self.fallbackStreamURLs.first(where: { !$0.isHLS && !WebMediaDownloader.isSABROrUMPURL($0.url) }))
                        if let liveStream = matchedLiveStream {
                            activeURL = liveStream.url
                            let parsedClen = URLComponents(url: activeURL, resolvingAgainstBaseURL: false)?
                                .queryItems?.first(where: { $0.name.lowercased() == "clen" })?.value
                                .flatMap(Int64.init)
                            expectedTotal = parsedClen
                            clenTotal = parsedClen
                            contentRangeTotal = nil
                            useCred = true
                            useQueryRange = false
                            break
                        }
                    }
                    if activeURL != url { continue }
                }
                if status == 416 && offset > 0 { break }
                return nil
            }

            let count = dict["count"] as? Int ?? 0
            if count == 0 {
                if offset > 0 { break }
                return nil
            }
            guard let b64 = dict["b64"] as? String,
                  let chunkData = Data(base64Encoded: b64),
                  !chunkData.isEmpty else {
                return nil
            }
            if offset == 0 && WebMediaDownloader.isInvalidMediaPayloadHeader(chunkData) {
                return nil
            }

            if let cr = dict["contentRange"] as? String, let slash = cr.lastIndex(of: "/") {
                let tail = cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if let totalParsed = Int64(tail), totalParsed > 0 {
                    contentRangeTotal = totalParsed
                    if expectedTotal == nil {
                        expectedTotal = totalParsed
                    }
                }
            }
            if status == 200 && !useQueryRange {
                if let clStr = dict["contentLength"] as? String, let cl = Int64(clStr), cl > 0, Int64(chunkData.count) < cl {
                    return nil
                }
                if let expectedTotal, expectedTotal > 0, Int64(chunkData.count) < expectedTotal {
                    return nil
                }
                if WebMediaDownloader.isInvalidMediaPayloadHeader(chunkData) {
                    return nil
                }
                do {
                    if offset > 0 {
                        try handle.truncate(atOffset: 0)
                        try handle.seek(toOffset: 0)
                    }
                    try handle.write(contentsOf: chunkData)
                } catch {
                    return nil
                }
                offset = Int64(chunkData.count)
                onProgress?(0.99)
                // Server ignored HTTP Range and returned the full payload in one response.
                break
            }
            do {
                try handle.write(contentsOf: chunkData)
            } catch {
                return nil
            }
            offset += Int64(chunkData.count)

            if let expectedTotal, expectedTotal > 0 {
                onProgress?(min(0.99, Double(offset) / Double(expectedTotal)))
            } else {
                let mb = Double(offset) / (1024.0 * 1024.0)
                onProgress?(min(0.92, mb / (mb + 8.0)))
            }

            let expectedSliceLen = endByte - (offset - Int64(chunkData.count)) + 1
            if expectedTotal == nil && Int64(chunkData.count) < expectedSliceLen {
                break
            }
        }

        guard offset > 0 else { return nil }
        try? handle.synchronize()
        let actualSize = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value ?? offset
        guard actualSize > 0, actualSize == offset else { return nil }
        if let expectedTotal, expectedTotal > 0, actualSize != expectedTotal {
            return nil
        }
        if let clenTotal, clenTotal > 0, actualSize != clenTotal {
            return nil
        }
        if let contentRangeTotal, contentRangeTotal > 0, actualSize != contentRangeTotal {
            return nil
        }
        onProgress?(1.0)
        succeeded = true
        return dest
    }

    /// Fetches a single manifest/playlist or HLS media segment inside the logged-in `WKWebView` origin
    /// when external `URLSession` receives HTTP 403/401.
    func fetchDataInBrowser(url: URL, pageURL: URL?) async -> Data? {
        guard !Task.isCancelled else { return nil }
        guard await acquireLock(timeoutSeconds: 6.0) else { return nil }
        defer { releaseLock() }

        idleCleanupTask?.cancel()
        idleCleanupTask = nil

        guard let wv = ensureWebView() else { return nil }
        let resolvedPageURL = pageURL ?? lastStreamContextByURL[url.absoluteString]
        let contextURL: URL? = {
            if let resolvedPageURL, let scheme = resolvedPageURL.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                return resolvedPageURL
            }
            if url.host?.lowercased().contains("googlevideo.com") == true {
                return URL(string: "https://m.youtube.com/")
            }
            return nil
        }()

        if let contextURL, wv.url?.host?.lowercased() != contextURL.host?.lowercased() {
            await loadAndWait(url: contextURL, in: wv, timeoutSeconds: 8)
            try? await Task.sleep(nanoseconds: 350_000_000)
        }

        let fetchSingleJS = """
        const res = await (async function() {
            async function run(cred) {
                const controller = new AbortController();
                const timer = setTimeout(() => controller.abort(), 15000);
                try {
                    const r = await fetch(targetUrl, { credentials: cred, signal: controller.signal });
                    clearTimeout(timer);
                    return r;
                } catch (e) {
                    clearTimeout(timer);
                    return null;
                }
            }
            let r = await run('include');
            if (!r || (!r.ok && r.status !== 206)) {
                r = await run('omit');
            }
            if (!r || !r.ok) return { ok: false };
            try {
                const buf = await r.arrayBuffer();
                const bytes = new Uint8Array(buf);
                let bin = '';
                const slice = 0x8000;
                for (let i = 0; i < bytes.length; i += slice) {
                    bin += String.fromCharCode.apply(null, bytes.subarray(i, i + slice));
                }
                return { ok: true, b64: btoa(bin) };
            } catch (e) {
                return { ok: false };
            }
        })();
        return res;
        """
        guard let dict = await callAsyncJavaScriptWithTimeout(
            wv,
            functionBody: fetchSingleJS,
            arguments: ["targetUrl": url.absoluteString],
            timeoutSeconds: 22.0
        ),
              dict["ok"] as? Bool == true,
              let b64 = dict["b64"] as? String else {
            return nil
        }
        return Data(base64Encoded: b64)
    }

    @MainActor
    private final class JSContinuationGate {
        private var continuation: CheckedContinuation<[String: Any]?, Never>?

        init(_ continuation: CheckedContinuation<[String: Any]?, Never>) {
            self.continuation = continuation
        }

        func resume(with value: [String: Any]?) {
            guard let cont = continuation else { return }
            continuation = nil
            cont.resume(returning: value)
        }
    }

    private func callAsyncJavaScriptWithTimeout(
        _ webView: WKWebView,
        functionBody: String,
        arguments: [String: Any],
        timeoutSeconds: Double = 22.0
    ) async -> [String: Any]? {
        await withCheckedContinuation { (continuation: CheckedContinuation<[String: Any]?, Never>) in
            let gate = JSContinuationGate(continuation)
            let timeoutTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                gate.resume(with: nil)
            }
            Task { @MainActor in
                let value = try? await webView.callAsyncJavaScript(
                    functionBody,
                    arguments: arguments,
                    in: nil,
                    contentWorld: .page
                )
                timeoutTask.cancel()
                gate.resume(with: value as? [String: Any])
            }
        }
    }

    // MARK: - WKNavigationDelegate & WKScriptMessageHandler

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.resumePageFinishIfPending()
            if self.activeResolveContinuation != nil {
                await self.pollPlayerResponseFromDOM()
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.resumePageFinishIfPending()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.resumePageFinishIfPending()
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        if message.name == "ytResolverPlayerJSON" {
            let raw = body["json"] as? String ?? ""
            let vd = body["visitorData"] as? String
            if !raw.isEmpty {
                self.handleCapturedPlayerJSON(raw, visitorData: vd, completeImmediately: true)
            }
        } else if message.name == "ytResolverMediaURL" {
            guard let urlStr = body["url"] as? String,
                  let rawStreamURL = URL(string: urlStr),
                  !WebMediaDownloader.isSABROrUMPURL(rawStreamURL),
                  !YouTubeStreamResolver.isUnsupportedWebMURL(rawStreamURL),
                  let watchURL = self.activeWatchURL else { return }
            let lower = urlStr.lowercased()
            let isHLS = lower.contains(".m3u8") || lower.contains("/manifest/hls")
            let isAudio = lower.contains("mime=audio") || lower.contains("mime%3daudio")
            let streamURL = isHLS ? rawStreamURL : YouTubeStreamResolver.cleanGooglevideoURL(rawStreamURL)
            let media = DetectedBrowserMedia(
                url: streamURL,
                isHLS: isHLS,
                isAudio: isAudio,
                title: nil,
                author: nil,
                qualityLabel: isHLS ? "HLS Stream" : (isAudio ? "Audio" : "Video"),
                referer: watchURL.absoluteString,
                customHeaders: [
                    "User-Agent": WebMediaDownloader.browserUserAgent,
                    "Referer": watchURL.absoluteString
                ],
                durationSeconds: nil,
                isActivelyPlaying: false
            )
            if !self.fallbackStreamURLs.contains(where: { $0.url == streamURL }) {
                self.fallbackStreamURLs.append(media)
            }
        }
    }

    // MARK: - Silent Bootstrap JS

    private static let resolverBootstrapJS = #"""
    (function() {
        if (window.__mpResolverInstalled) return;
        window.__mpResolverInstalled = true;

        function postPlayerJSON(jsonStr, visitorData) {
            try {
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.ytResolverPlayerJSON) {
                    window.webkit.messageHandlers.ytResolverPlayerJSON.postMessage({
                        json: jsonStr,
                        visitorData: visitorData || ''
                    });
                }
            } catch (e) {}
        }

        function isAdShowingNow() {
            try {
                var p = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
                return !!(p && p.classList && (p.classList.contains('ad-showing') || p.classList.contains('ad-interrupting')));
            } catch (e) { return false; }
        }

        function postMediaURL(url) {
            try {
                if (!url || typeof url !== 'string') return;
                if (isAdShowingNow()) return;
                var lower = url.toLowerCase();
                if (lower.indexOf('ump=1') !== -1 || lower.indexOf('ump%3d1') !== -1 || lower.indexOf('sabr=1') !== -1 || lower.indexOf('sabr%3d1') !== -1 || /mime(?:=|%3d)(?:video|audio)(?:\/|%2f)webm/.test(lower)) return;
                if (url.indexOf('googlevideo.com/videoplayback') === -1 && url.indexOf('.m3u8') === -1 && url.indexOf('/manifest/hls') === -1) return;
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.ytResolverMediaURL) {
                    window.webkit.messageHandlers.ytResolverMediaURL.postMessage({ url: url });
                }
            } catch (e) {}
        }

        var origPlay = HTMLMediaElement.prototype.play;
        HTMLMediaElement.prototype.play = function() {
            try {
                this.defaultMuted = true;
                this.muted = true;
                this.volume = 0;
                this.setAttribute('muted', '');
                this.setAttribute('playsinline', '');
                if (this.currentSrc || this.src) postMediaURL(this.currentSrc || this.src);
            } catch (e) {}
            if (window.__mpBlockMediaPlay !== false) {
                try { this.pause(); } catch (e) {}
                return Promise.resolve();
            }
            try {
                return origPlay.apply(this, arguments);
            } catch (e) {
                return Promise.resolve();
            }
        };

        try {
            var srcDesc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
            if (srcDesc && srcDesc.set) {
                Object.defineProperty(HTMLMediaElement.prototype, 'src', {
                    configurable: true,
                    enumerable: srcDesc.enumerable,
                    get: srcDesc.get,
                    set: function(val) {
                        this.defaultMuted = true;
                        this.muted = true;
                        this.volume = 0;
                        try { this.setAttribute('muted', ''); this.setAttribute('playsinline', ''); } catch (e) {}
                        if (val) postMediaURL(String(val));
                        return srcDesc.set.call(this, val);
                    }
                });
            }
        } catch (e) {}

        if (window.PerformanceObserver) {
            try {
                var perfObs = new PerformanceObserver(function(list) {
                    var entries = list.getEntries();
                    for (var i = 0; i < entries.length; i++) {
                        if (entries[i] && entries[i].name) postMediaURL(entries[i].name);
                    }
                });
                perfObs.observe({ entryTypes: ['resource'] });
            } catch (e) {}
        }

        if (window.fetch) {
            var origFetch = window.fetch;
            window.fetch = function(input) {
                var urlStr = '';
                try { urlStr = typeof input === 'string' ? input : (input && input.url ? input.url : ''); } catch (e) {}
                if (urlStr) postMediaURL(urlStr);
                return origFetch.apply(this, arguments).then(function(resp) {
                    try {
                        if (urlStr.indexOf('/youtubei/v1/player') !== -1 && resp && resp.clone) {
                            resp.clone().text().then(function(txt) {
                                if (txt && txt.indexOf('streamingData') !== -1) postPlayerJSON(txt, '');
                            });
                        }
                    } catch (e) {}
                    return resp;
                });
            };
        }

        if (window.XMLHttpRequest) {
            var origOpen = XMLHttpRequest.prototype.open;
            var origSend = XMLHttpRequest.prototype.send;
            XMLHttpRequest.prototype.open = function(method, url) {
                this.__mpUrl = url ? String(url) : '';
                if (this.__mpUrl) postMediaURL(this.__mpUrl);
                return origOpen.apply(this, arguments);
            };
            XMLHttpRequest.prototype.send = function() {
                var xhr = this;
                if (xhr.__mpUrl && xhr.__mpUrl.indexOf('/youtubei/v1/player') !== -1) {
                    xhr.addEventListener('load', function() {
                        try {
                            if (xhr.responseText && xhr.responseText.indexOf('streamingData') !== -1) {
                                postPlayerJSON(xhr.responseText, '');
                            }
                        } catch (e) {}
                    });
                }
                return origSend.apply(this, arguments);
            };
        }

        document.addEventListener('DOMContentLoaded', function() {
            try {
                if (window.ytInitialPlayerResponse && window.ytInitialPlayerResponse.streamingData) {
                    var vd = '';
                    try { vd = window.ytInitialPlayerResponse.responseContext.visitorData || ''; } catch (e) {}
                    postPlayerJSON(JSON.stringify(window.ytInitialPlayerResponse), vd);
                }
            } catch (e) {}
        });
    })();
    """#
}

/// Thread-safe "first caller wins" flag so a continuation is resumed exactly once
/// when racing a completion handler against a timeout.
final class ResumeOnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
