import Foundation
import WebKit

/// Dedicated offscreen WKWebView scraper for unlimited public playlists (Spotify, SoundCloud, Apple Music).
///
/// Runs completely independently from `BrowserYouTubeResolver.shared` so background playlist pagination
/// never contends with or stalls active YouTube stream resolution/downloads.
///
/// Uses a layered, zero-hardcoded-hash strategy:
///   1. Passively hooks `window.fetch` and `XMLHttpRequest` inside the real webpage so the site's own JS
///      handles authentication, tokens, and API versioning automatically.
///   2. Auto-scrolls the real webpage container from top to bottom and reads both intercepted JSON responses
///      and rendered DOM song rows, streaming newly discovered batches live via `onBatch`.
@MainActor
final class PlaylistWebScraper: NSObject, WKNavigationDelegate {
    struct ScrapedTrack: Sendable, Hashable {
        let title: String
        let artist: String
        let durationMs: Int?
    }

    struct ScrapeResult: Sendable {
        let playlistTitle: String?
        let tracks: [ScrapedTrack]
    }

    enum PlatformKind: String, Sendable {
        case spotify
        case soundcloud
        case appleMusic
    }

    private static let desktopChromeUA =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"

    private var webView: WKWebView?
    private var loadContinuation: CheckedContinuation<Void, Never>?

    deinit {
        loadContinuation?.resume()
        loadContinuation = nil
    }

    /// Loads a public playlist webpage offscreen, passively captures track JSON + scrolls through all rows,
    /// and streams newly found tracks in batches with zero song cap.
    static func scrapePlaylist(
        url: URL,
        platform: PlatformKind,
        alreadySeenKeys: Set<String> = [],
        onBatch: @escaping @Sendable (_ playlistTitle: String?, _ newTracks: [ScrapedTrack]) async -> Void
    ) async -> ScrapeResult {
        let scraper = PlaylistWebScraper()
        return await scraper.run(
            url: url,
            platform: platform,
            alreadySeenKeys: alreadySeenKeys,
            onBatch: onBatch
        )
    }

    private func run(
        url: URL,
        platform: PlatformKind,
        alreadySeenKeys: Set<String>,
        onBatch: @escaping @Sendable (_ playlistTitle: String?, _ newTracks: [ScrapedTrack]) async -> Void
    ) async -> ScrapeResult {
        defer { teardown() }

        let wv = makeWebView()
        self.webView = wv

        await loadAndWait(url: url, in: wv, timeoutSeconds: 14)
        guard !Task.isCancelled else {
            return ScrapeResult(playlistTitle: nil, tracks: [])
        }

        var seenKeys = alreadySeenKeys
        var collected: [ScrapedTrack] = []
        var bestTitle: String?
        var stagnantSteps = 0
        var lastTotalCount = 0

        // Allow SPA hydration + initial XHR/fetch responses to settle briefly.
        try? await Task.sleep(nanoseconds: 1_200_000_000)

        let maxScrollSteps = 320 // Supports 5,000+ track virtualized playlists cleanly
        for step in 0..<maxScrollSteps {
            if Task.isCancelled { break }

            let rawPayload = await evaluateJS(Self.harvestScript(for: platform), in: wv, timeoutSeconds: 5.0) as? String
            var newlyFound: [ScrapedTrack] = []
            var expectedTotal: Int?

            if let rawPayload,
               !rawPayload.isEmpty,
               let data = rawPayload.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let pageTitle = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !pageTitle.isEmpty {
                    bestTitle = pageTitle
                }
                if let exp = (dict["expectedTotal"] as? NSNumber)?.intValue, exp > 0 {
                    expectedTotal = exp
                }
                if let rows = dict["tracks"] as? [[String: Any]] {
                    for row in rows {
                        guard let rawT = row["title"] as? String else { continue }
                        let cleanT = rawT.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleanT.isEmpty else { continue }
                        let cleanA = ((row["artist"] as? String) ?? "")
                            .replacingOccurrences(of: "\u{00A0}", with: " ")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let durMs = (row["durationMs"] as? NSNumber)?.intValue
                        let key = Self.dedupKey(title: cleanT, artist: cleanA)
                        guard seenKeys.insert(key).inserted else { continue }
                        let track = ScrapedTrack(
                            title: cleanT,
                            artist: cleanA,
                            durationMs: (durMs ?? 0) > 0 ? durMs : nil
                        )
                        collected.append(track)
                        newlyFound.append(track)
                    }
                }
            }

            if !newlyFound.isEmpty {
                await onBatch(bestTitle, newlyFound)
            }

            let totalKnown = seenKeys.count
            if let expectedTotal, totalKnown >= expectedTotal, step >= 1 {
                break
            }

            if totalKnown == lastTotalCount {
                stagnantSteps += 1
            } else {
                stagnantSteps = 0
                lastTotalCount = totalKnown
            }

            // Wait slightly longer on the first few iterations for initial SPA boot, then stop promptly at bottom.
            let maxStagnant = step < 6 ? 8 : 5
            if stagnantSteps >= maxStagnant {
                break
            }

            // Scroll the playlist's actual scroll container (handles virtualized lists like Spotify & Apple Music).
            let scrolled = (await evaluateJS(Self.scrollScript(for: platform), in: wv, timeoutSeconds: 3.0) as? Bool) ?? false
            let delayNs: UInt64 = scrolled ? 420_000_000 : 650_000_000
            try? await Task.sleep(nanoseconds: delayNs)
        }

        return ScrapeResult(playlistTitle: bestTitle, tracks: collected)
    }

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.mediaTypesRequiringUserActionForPlayback = .all

        let hookScript = WKUserScript(
            source: Self.networkCaptureBootstrapJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(hookScript)

        // Desktop viewport dimensions ensure Spotify/SoundCloud/Apple Music render full scrollable tracklists.
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 1600), configuration: config)
        wv.customUserAgent = Self.desktopChromeUA
        wv.navigationDelegate = self
        return wv
    }

    private func teardown() {
        loadContinuation?.resume()
        loadContinuation = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.configuration.userContentController.removeAllUserScripts()
        webView?.loadHTMLString("", baseURL: nil)
        webView = nil
    }

    private func loadAndWait(url: URL, in wv: WKWebView, timeoutSeconds: Double) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.loadContinuation = continuation
            var req = URLRequest(url: url)
            req.timeoutInterval = timeoutSeconds
            req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
            wv.load(req)

            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard let self, let pending = self.loadContinuation else { return }
                self.loadContinuation = nil
                pending.resume()
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadContinuation?.resume()
        loadContinuation = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadContinuation?.resume()
        loadContinuation = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadContinuation?.resume()
        loadContinuation = nil
    }

    private func evaluateJS(_ js: String, in wv: WKWebView, timeoutSeconds: Double) async -> Any? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Any?, Never>) in
            var finished = false
            wv.evaluateJavaScript(js) { value, _ in
                guard !finished else { return }
                finished = true
                continuation.resume(returning: value)
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !finished else { return }
                finished = true
                continuation.resume(returning: nil)
            }
        }
    }

    nonisolated static func dedupKey(title: String, artist: String) -> String {
        let t = title.lowercased()
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
        let a = artist.lowercased()
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
        return "\(t)|\(a)"
    }

    // MARK: - Passive Network Interceptor + Multi-Platform Track Harvesters

    /// Injected at document start: passively mirrors JSON playlist responses fetched by the website's own JS.
    private static let networkCaptureBootstrapJS = """
    (function() {
        if (window.__museJRMNetHookInstalled) return;
        window.__museJRMNetHookInstalled = true;
        window.__museJRMTracks = [];
        window.__museJRMSeen = {};
        window.__museJRMExpectedTotal = 0;
        window.__museJRMPlaylistTitle = '';

        function pushTrack(title, artist, durationMs) {
            if (!title || typeof title !== 'string') return;
            var t = title.replace(/\\s+/g, ' ').trim();
            if (!t) return;
            var a = (typeof artist === 'string') ? artist.replace(/\\s+/g, ' ').trim() : '';
            var key = t.toLowerCase() + '|' + a.toLowerCase();
            if (window.__museJRMSeen[key]) return;
            window.__museJRMSeen[key] = true;
            window.__museJRMTracks.push({
                title: t,
                artist: a,
                durationMs: (typeof durationMs === 'number' && durationMs > 0) ? Math.round(durationMs) : 0
            });
        }

        function extractSpotifyArtists(obj) {
            if (!obj) return '';
            if (Array.isArray(obj)) {
                return obj.map(function(x) {
                    if (!x) return '';
                    if (typeof x === 'string') return x;
                    if (x.profile && x.profile.name) return x.profile.name;
                    if (x.name) return x.name;
                    return '';
                }).filter(Boolean).join(', ');
            }
            if (obj.items && Array.isArray(obj.items)) {
                return extractSpotifyArtists(obj.items);
            }
            return '';
        }

        function walkJSON(node, depth) {
            if (!node || typeof node !== 'object' || depth > 14) return;
            if (Array.isArray(node)) {
                for (var i = 0; i < node.length; i++) walkJSON(node[i], depth + 1);
                return;
            }

            // Capture playlist title & total count when present
            if (node.__typename === 'Playlist' || (node.type === 'playlist' && node.name)) {
                if (typeof node.name === 'string' && node.name.trim() && !window.__museJRMPlaylistTitle) {
                    window.__museJRMPlaylistTitle = node.name.trim();
                }
                if (node.content && typeof node.content.totalCount === 'number' && node.content.totalCount > window.__museJRMExpectedTotal) {
                    window.__museJRMExpectedTotal = node.content.totalCount;
                }
                if (node.tracks && typeof node.tracks.total === 'number' && node.tracks.total > window.__museJRMExpectedTotal) {
                    window.__museJRMExpectedTotal = node.tracks.total;
                }
            }
            if (typeof node.totalCount === 'number' && node.items && Array.isArray(node.items) && node.totalCount > window.__museJRMExpectedTotal) {
                window.__museJRMExpectedTotal = node.totalCount;
            }

            // Spotify Pathfinder Track / Episode shapes
            if (node.itemV2 && node.itemV2.data && typeof node.itemV2.data === 'object') {
                var d = node.itemV2.data;
                if (typeof d.name === 'string' && d.name.trim()) {
                    var art = extractSpotifyArtists(d.artists) || (d.podcastV2 && d.podcastV2.data && d.podcastV2.data.name) || '';
                    var dur = (d.trackDuration && d.trackDuration.totalMilliseconds) || (d.duration && d.duration.totalMilliseconds) || 0;
                    pushTrack(d.name, art, dur);
                    return;
                }
            }
            if (node.track && typeof node.track === 'object' && typeof node.track.name === 'string') {
                var tr = node.track;
                var trArt = extractSpotifyArtists(tr.artists);
                var trDur = tr.duration_ms || (tr.duration && tr.duration.totalMilliseconds) || 0;
                pushTrack(tr.name, trArt, trDur);
                return;
            }

            // SoundCloud api-v2 track shape
            if (node.kind === 'track' && typeof node.title === 'string' && node.user && typeof node.user.username === 'string') {
                var scArt = (node.publisher_metadata && node.publisher_metadata.artist) || node.user.username || '';
                pushTrack(node.title, scArt, node.duration || node.full_duration || 0);
                return;
            }

            // Apple Music amp-api song shape
            if ((node.type === 'songs' || node.type === 'music-videos') && node.attributes && typeof node.attributes.name === 'string') {
                pushTrack(node.attributes.name, node.attributes.artistName || '', node.attributes.durationInMillis || 0);
                return;
            }

            var keys = Object.keys(node);
            for (var k = 0; k < keys.length; k++) {
                var val = node[keys[k]];
                if (val && typeof val === 'object') walkJSON(val, depth + 1);
            }
        }

        function inspectText(url, text) {
            if (!text || text.length < 20 || text.length > 8000000) return;
            var u = (url || '').toLowerCase();
            if (u && u.indexOf('spotify') === -1 && u.indexOf('soundcloud') === -1 && u.indexOf('apple.com') === -1 && u.indexOf('playlist') === -1 && u.indexOf('tracks') === -1) {
                return;
            }
            var first = text.trimStart().charAt(0);
            if (first !== '{' && first !== '[') return;
            try {
                var parsed = JSON.parse(text);
                walkJSON(parsed, 0);
            } catch (e) {}
        }

        if (window.fetch) {
            var origFetch = window.fetch;
            window.fetch = function(input, init) {
                var reqUrl = (typeof input === 'string') ? input : (input && input.url ? input.url : '');
                return origFetch.apply(this, arguments).then(function(resp) {
                    try {
                        var ct = (resp.headers && resp.headers.get && resp.headers.get('content-type')) || '';
                        if (ct.indexOf('json') !== -1 || reqUrl.indexOf('pathfinder') !== -1 || reqUrl.indexOf('tracks') !== -1) {
                            resp.clone().text().then(function(txt) { inspectText(reqUrl, txt); }).catch(function() {});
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
                this.__museURL = url || '';
                return origOpen.apply(this, arguments);
            };
            XMLHttpRequest.prototype.send = function() {
                this.addEventListener('load', function() {
                    try {
                        if (typeof this.responseText === 'string') {
                            inspectText(this.__museURL || '', this.responseText);
                        }
                    } catch (e) {}
                });
                return origSend.apply(this, arguments);
            };
        }
    })();
    """

    private static func harvestScript(for platform: PlatformKind) -> String {
        let domExtractBlock: String
        switch platform {
        case .spotify:
            domExtractBlock = """
            var h1 = document.querySelector('h1, [data-testid="entityTitle"] h1');
            if (h1 && h1.textContent && !title) title = h1.textContent.trim();
            var rows = document.querySelectorAll('[data-testid="tracklist-row"], [role="row"][aria-rowindex]');
            for (var i = 0; i < rows.length; i++) {
                var row = rows[i];
                var tEl = row.querySelector('a[href*="/track/"] div, a[href*="/track/"], [dir="auto"]');
                var t = tEl ? (tEl.textContent || '').replace(/\\s+/g, ' ').trim() : '';
                if (!t) continue;
                var artLinks = row.querySelectorAll('a[href*="/artist/"]');
                var arts = [];
                for (var j = 0; j < artLinks.length; j++) {
                    var at = (artLinks[j].textContent || '').replace(/\\s+/g, ' ').trim();
                    if (at && arts.indexOf(at) === -1) arts.push(at);
                }
                var durMs = 0;
                var cells = row.querySelectorAll('[aria-colindex], div');
                for (var c = cells.length - 1; c >= 0; c--) {
                    var txt = (cells[c].textContent || '').trim();
                    var m = txt.match(/^(\\d{1,2}):(\\d{2})$/);
                    if (m) { durMs = (parseInt(m[1], 10) * 60 + parseInt(m[2], 10)) * 1000; break; }
                }
                add(t, arts.join(', '), durMs);
            }
            """
        case .soundcloud:
            domExtractBlock = """
            var h1 = document.querySelector('h1.soundTitle__title, h1');
            if (h1 && h1.textContent && !title) title = h1.textContent.trim();
            var rows = document.querySelectorAll('.trackItem, .trackList__item, li.trackList__item');
            for (var i = 0; i < rows.length; i++) {
                var row = rows[i];
                var tEl = row.querySelector('.trackItem__trackTitle, a[class*="trackTitle"]');
                var t = tEl ? (tEl.textContent || '').replace(/\\s+/g, ' ').trim() : '';
                if (!t) continue;
                var aEl = row.querySelector('.trackItem__username, a[class*="username"]');
                var a = aEl ? (aEl.textContent || '').replace(/\\s+/g, ' ').trim() : '';
                add(t, a, 0);
            }
            """
        case .appleMusic:
            domExtractBlock = """
            var h1 = document.querySelector('h1[data-testid="non-editable-product-title"], h1');
            if (h1 && h1.textContent && !title) title = h1.textContent.trim();
            var rows = document.querySelectorAll('.songs-list-row, [data-testid="track-list-item"]');
            for (var i = 0; i < rows.length; i++) {
                var row = rows[i];
                var tEl = row.querySelector('.songs-list-row__song-name, [data-testid="track-title"]');
                var t = tEl ? (tEl.textContent || '').replace(/\\s+/g, ' ').trim() : '';
                if (!t) continue;
                var artLinks = row.querySelectorAll('.songs-list-row__by-line a, [data-testid="track-column-secondary"] a');
                var arts = [];
                for (var j = 0; j < artLinks.length; j++) {
                    var at = (artLinks[j].textContent || '').replace(/\\s+/g, ' ').trim();
                    if (at && arts.indexOf(at) === -1) arts.push(at);
                }
                var durMs = 0;
                var timeEl = row.querySelector('time, .songs-list-row__length');
                if (timeEl) {
                    var tm = (timeEl.textContent || '').trim().match(/^(\\d{1,2}):(\\d{2})$/);
                    if (tm) durMs = (parseInt(tm[1], 10) * 60 + parseInt(tm[2], 10)) * 1000;
                }
                add(t, arts.join(', '), durMs);
            }
            """
        }

        return """
        (function() {
            try {
                var out = [];
                var seen = {};
                function add(t, a, durMs) {
                    if (!t) return;
                    var key = t.toLowerCase() + '|' + (a || '').toLowerCase();
                    if (seen[key]) return;
                    seen[key] = true;
                    out.push({ title: t, artist: a || '', durationMs: durMs || 0 });
                }
                var net = window.__museJRMTracks || [];
                for (var n = 0; n < net.length; n++) {
                    add(net[n].title, net[n].artist, net[n].durationMs);
                }
                var title = window.__museJRMPlaylistTitle || '';
                \(domExtractBlock)
                if (!title && document.title) {
                    title = document.title
                        .replace(/\\s*-\\s*playlist by.*$/i, '')
                        .replace(/\\s*\\|\\s*Spotify\\s*$/i, '')
                        .replace(/\\s*-\\s*Apple Music\\s*$/i, '')
                        .replace(/\\s*on SoundCloud\\s*$/i, '')
                        .trim();
                }
                return JSON.stringify({
                    title: title,
                    expectedTotal: window.__museJRMExpectedTotal || 0,
                    tracks: out
                });
            } catch (e) {
                return '';
            }
        })();
        """
    }

    private static func scrollScript(for platform: PlatformKind) -> String {
        let preferredSelectors: String
        switch platform {
        case .spotify:
            preferredSelectors = "['.main-view-container__scroll-node [data-overlayscrollbars-viewport]', '[data-overlayscrollbars-viewport]', '.main-view-container__scroll-node', 'main']"
        case .soundcloud:
            preferredSelectors = "['.trackList', 'main']"
        case .appleMusic:
            preferredSelectors = "['#scrollable-page', 'main']"
        }
        return """
        (function() {
            var moved = false;
            var sels = \(preferredSelectors);
            for (var i = 0; i < sels.length; i++) {
                var el = document.querySelector(sels[i]);
                if (el && el.scrollHeight > el.clientHeight + 40) {
                    var before = el.scrollTop;
                    el.scrollTop = Math.min(el.scrollHeight, before + Math.max(900, Math.floor(el.clientHeight * 0.85)));
                    if (el.scrollTop > before + 2) { moved = true; break; }
                }
            }
            if (!moved) {
                var wBefore = window.scrollY || document.documentElement.scrollTop || 0;
                window.scrollBy(0, 1200);
                var wAfter = window.scrollY || document.documentElement.scrollTop || 0;
                moved = wAfter > wBefore + 2;
            }
            return moved;
        })();
        """
    }
}
