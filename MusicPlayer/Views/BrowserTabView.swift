import Observation
import SwiftUI
import UIKit
import WebKit

@Observable
final class BrowserController {
    weak var webView: WKWebView?
    var currentURL: URL?
    var pageTitle: String = ""
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    var estimatedProgress: Double = 0
    var detectedStreams: [DetectedBrowserMedia] = []

    var detectedMedia: DetectedBrowserMedia? {
        detectedStreams.first(where: { $0.qualityLabel != nil && !$0.isAudio })
            ?? detectedStreams.last(where: { $0.isActivelyPlaying })
            ?? detectedStreams.last
    }

    func addDetectedStream(_ media: DetectedBrowserMedia) {
        if let idx = detectedStreams.firstIndex(where: { $0.url == media.url }) {
            let existing = detectedStreams[idx]
            let mergedActive = existing.isActivelyPlaying || media.isActivelyPlaying
            let mergedDur = media.durationSeconds ?? existing.durationSeconds
            let mergedTitle = (media.title?.isEmpty == false ? media.title : existing.title)
            detectedStreams[idx] = DetectedBrowserMedia(
                url: media.url,
                pairedAudioURL: media.pairedAudioURL ?? existing.pairedAudioURL,
                isHLS: media.isHLS || existing.isHLS,
                isAudio: media.isAudio || existing.isAudio,
                title: mergedTitle,
                author: media.author ?? existing.author,
                qualityLabel: media.qualityLabel ?? existing.qualityLabel,
                referer: media.referer ?? existing.referer,
                customHeaders: media.customHeaders ?? existing.customHeaders,
                durationSeconds: mergedDur,
                isActivelyPlaying: mergedActive
            )
            return
        }
        detectedStreams.append(media)
    }

    func mergeResolvedYouTubeStreams(_ resolved: [DetectedBrowserMedia]) {
        guard !resolved.isEmpty else { return }
        detectedStreams.removeAll { item in
            let host = item.url.host?.lowercased() ?? ""
            return host.contains("googlevideo.com") && item.qualityLabel == nil
        }
        for stream in resolved {
            addDetectedStream(stream)
        }
    }

    func clearDetectedStreams() {
        detectedStreams.removeAll()
    }

    func goBack() {
        webView?.goBack()
    }

    func goForward() {
        webView?.goForward()
    }

    func reloadOrStop() {
        if isLoading {
            webView?.stopLoading()
        } else {
            webView?.reload()
        }
    }

    func load(_ url: URL) {
        clearDetectedStreams()
        webView?.load(URLRequest(url: url))
    }

    func pausePageMedia() {
        webView?.evaluateJavaScript(
            "window.__mpAllowWebVideoID = null; window.__mpPauseWebVideo = true; document.querySelectorAll('video,audio').forEach(function(m){try{m.muted=true;m.pause();}catch(e){}});"
        )
    }

    func stopAndLeaveYouTubeWatchPage() {
        pausePageMedia()
        guard let wv = webView else { return }
        if let current = wv.url, YouTubeStreamResolver.extractVideoID(from: current) != nil {
            if let nonWatchBack = wv.backForwardList.backList.last(where: {
                YouTubeStreamResolver.extractVideoID(from: $0.url) == nil
            }) {
                wv.go(to: nonWatchBack)
            } else if let home = URL(string: "https://m.youtube.com") {
                wv.load(URLRequest(url: home))
            }
        }
    }

    func resumePageMediaControl(startPlayback: Bool = false, allowVideoID: String? = nil) {
        let allowPart: String
        if let allowVideoID, !allowVideoID.isEmpty {
            let escaped = allowVideoID.replacingOccurrences(of: "'", with: "\\'")
            allowPart = "window.__mpAllowWebVideoID = '\(escaped)';"
        } else {
            allowPart = "window.__mpAllowWebVideoID = null;"
        }
        let playPart = startPlayback
            ? "document.querySelectorAll('video').forEach(function(m){try{m.muted=false;m.play();}catch(e){}});"
            : "document.querySelectorAll('video,audio').forEach(function(m){try{m.muted=false;}catch(e){}});"
        webView?.evaluateJavaScript("\(allowPart) window.__mpPauseWebVideo = false; \(playPart)")
    }
}

struct WebViewWrapper: UIViewRepresentable {
    let url: URL
    let tabID: UUID
    let isPrivate: Bool
    let darkModeEnabled: Bool
    let adBlockEnabled: Bool
    let interceptYouTubePlayback: Bool
    var controller: BrowserController? = nil
    var contentBlocker: ContentBlockerManager? = nil
    var onURLChange: (URL, String?) -> Void = { _, _ in }
    var onPageTitleChange: (URL?, String) -> Void = { _, _ in }
    var onMediaDetected: (DetectedBrowserMedia) -> Void = { _ in }
    var onYouTubeVideoChanged: (String, URL, String?) -> Void = { _, _, _ in }
    var onYouTubePlayRequested: (String, URL, String?, String?) -> Void = { _, _, _, _ in }
    var onYouTubePlayerJSON: (String, Data, URL?, String?) -> Void = { _, _, _, _ in }
    var onBlobCaptured: (Data, String, String) -> Void = { _, _, _ in }
    var onBlobCaptureFailed: () -> Void = {}
    var onWKDownloadImported: (URL, String) -> Void = { _, _ in }
    var onWKDownloadFailed: (Error) -> Void = { _ in }
    var onDownloadTriggered: (URL) -> Void = { _ in }

    private static let documentStartMediaJS = """
    (function() {
        if (window.__musicPlayerHookInstalled) return;
        window.__musicPlayerHookInstalled = true;
        var seen = new Map();
        var blobMap = new Map();
        window.__mpBlobMap = blobMap;

        var adHostPattern = /(doubleclick\\.net|googlesyndication|googleadservices|adnxs|exoclick|popads|popcash|propellerads|juicyads|trafficjunky|adsterra|taboola|outbrain)/i;

        function isSegmentChunk(lower) {
            if (/\\.m3u8(\\?|#|$|&)/i.test(lower)) return false;
            if (/\\/(seg|chunk|frag|part)[-_]?\\d+\\.(ts|m4s|mp4)(\\?|$)/i.test(lower)) return true;
            if (/\\.ts(\\?|$)/i.test(lower) && (seenHasHLS())) return true;
            if (/\\.m4s(\\?|$)/i.test(lower)) return true;
            return false;
        }

        function seenHasHLS() {
            var found = false;
            seen.forEach(function(kind) { if (kind === 'hls') found = true; });
            return found;
        }

        function normalizeMediaURL(src) {
            if (!src || /^blob:/i.test(src)) return src;
            try {
                var u = new URL(src, window.location.href);
                if (u.hostname.indexOf('googlevideo.com') !== -1) {
                    if (u.searchParams.get('ump') === '1' || u.searchParams.get('sabr') === '1') return null;
                    u.searchParams.delete('range');
                    u.searchParams.delete('rn');
                    u.searchParams.delete('rbuf');
                    u.searchParams.delete('ump');
                    u.searchParams.delete('srfvp');
                }
                return u.toString();
            } catch (e) {
                return src;
            }
        }

        function isYTHost() {
            try {
                var h = window.location.hostname.toLowerCase();
                return h === 'youtu.be' || h === 'youtube.com' || h.endsWith('.youtube.com');
            } catch (e) { return false; }
        }

        function getYTVisitorData() {
            try {
                if (window.ytcfg && typeof window.ytcfg.get === 'function') {
                    return window.ytcfg.get('VISITOR_DATA') || '';
                }
                if (window.ytcfg && window.ytcfg.data_ && window.ytcfg.data_.VISITOR_DATA) {
                    return window.ytcfg.data_.VISITOR_DATA || '';
                }
            } catch (e) {}
            return '';
        }

        function extractYTVideoIdFromURL(rawHref) {
            if (!rawHref) return null;
            try {
                var u = new URL(rawHref, window.location.href);
                var h = u.hostname.toLowerCase();
                if ((h === 'google.com' || h.endsWith('.google.com') || h.indexOf('.google.') !== -1) && u.pathname === '/url') {
                    var unwrapped = u.searchParams.get('q') || u.searchParams.get('url') || u.searchParams.get('u');
                    if (unwrapped) {
                        u = new URL(unwrapped, window.location.href);
                        h = u.hostname.toLowerCase();
                    }
                }
                if (h === 'youtu.be') {
                    var seg = u.pathname.replace(/^\\/+/, '').split('/')[0];
                    return seg && seg.length >= 8 ? seg : null;
                }
                if (h !== 'youtube.com' && !h.endsWith('.youtube.com')) return null;
                // Keep playlist browse & account/sign-in pages navigable unless clicking an actual watch/shorts video.
                if (u.pathname.indexOf('/playlist') === 0 && !u.searchParams.get('v')) { return null; }
                if (u.pathname.indexOf('/signin') === 0 || u.pathname.indexOf('/ServiceLogin') === 0 || u.pathname.indexOf('/account') === 0) { return null; }
                var v = u.searchParams.get('v');
                if (v) return v;
                var m = u.pathname.match(/\\/(shorts|embed|live|v)\\/([a-zA-Z0-9_-]{8,16})/);
                if (m) return m[2];
                return null;
            } catch (e) { return null; }
        }

        function resolveAbsoluteYTURL(rawHref) {
            if (!rawHref) return '';
            try {
                var u = new URL(rawHref, window.location.href);
                var h = u.hostname.toLowerCase();
                if ((h === 'google.com' || h.endsWith('.google.com') || h.indexOf('.google.') !== -1) && u.pathname === '/url') {
                    var unwrapped = u.searchParams.get('q') || u.searchParams.get('url') || u.searchParams.get('u');
                    if (unwrapped) {
                        return new URL(unwrapped, window.location.href).toString();
                    }
                }
                return u.toString();
            } catch (e) { return rawHref; }
        }

        function currentYTVideoId() {
            return extractYTVideoIdFromURL(window.location.href);
        }

        var ytCardSelector = 'ytm-video-with-context-renderer, ytm-compact-video-renderer, ytm-compact-radio-renderer, ytm-radio-renderer, ytm-rich-item-renderer, ytm-grid-video-renderer, ytm-playlist-video-renderer, ytm-playlist-panel-video-renderer, ytm-compact-playlist-renderer, ytm-media-item, ytm-video-card-renderer, ytm-reel-item-renderer, ytm-shorts-lockup-view-model, ytm-lockup-view-model, ytm-reel-shelf-renderer, ytm-compact-show-renderer, ytd-video-renderer, ytd-compact-video-renderer, ytd-radio-renderer, ytd-compact-radio-renderer, ytd-rich-item-renderer, ytd-grid-video-renderer, yt-lockup-view-model';

        function extractCardTitle(el) {
            try {
                var card = el && el.closest ? el.closest(ytCardSelector) : null;
                var scope = card || el;
                if (scope && scope.querySelector) {
                    var titleEl = scope.querySelector('h3, h4, #video-title, .media-item-headline, .compact-media-item-headline, .reel-item-headline, [role="heading"]');
                    if (titleEl && titleEl.textContent) {
                        var t = titleEl.textContent.replace(/\\s+/g, ' ').trim();
                        if (t.length > 0) return t;
                    }
                }
                if (el && el.getAttribute) {
                    var aria = el.getAttribute('aria-label') || el.getAttribute('title') || '';
                    aria = aria.replace(/\\s+/g, ' ').trim();
                    if (aria.length > 0) return aria;
                }
            } catch (e) {}
            return '';
        }

        var lastYTVideoId = null;
        var lastYTPlayRequestAt = 0;
        var lastYTNavInterceptAt = 0;
        var lastUserGestureAt = 0;
        var lastGestureTitle = '';
        var touchStartPoint = null;
        var sentYTPayloads = new Set();

        function noteUserGesture(e) {
            lastUserGestureAt = Date.now();
            try {
                var info = findYTVideoTargetFromEvent(e);
                if (info && info.title) {
                    lastGestureTitle = info.title;
                }
            } catch (err) {}
        }
        window.addEventListener('pointerdown', noteUserGesture, true);
        window.addEventListener('touchstart', function(e) {
            try {
                if (e && e.touches && e.touches[0]) {
                    touchStartPoint = { x: e.touches[0].clientX, y: e.touches[0].clientY };
                }
            } catch (err) {}
            noteUserGesture(e);
        }, true);
        window.addEventListener('touchend', noteUserGesture, true);
        window.addEventListener('click', noteUserGesture, true);

        function shouldBlockYTWebPlayback(el) {
            if (window.__mpPauseWebVideo || window.__mpAppMusicPlaying) return true;
            var vid = currentYTVideoId();
            if (vid) {
                if (window.__mpAllowWebVideoID && window.__mpAllowWebVideoID === vid) return false;
                return !!window.__mpInterceptYouTubePlayback;
            }
            if (window.__mpInterceptYouTubePlayback) {
                if (!el) return !isYTHost();
                var tag = el.tagName ? el.tagName.toLowerCase() : '';
                if (tag === 'audio') return true;
                if (isYTHost()) {
                    return true;
                }
                if (!(el.muted && el.loop && el.duration > 0 && el.duration < 3)) {
                    return true;
                }
            }
            return false;
        }

        function notifyYTPlayRequest(force, overrideVideoId, overrideURL, overrideTitle) {
            try {
                if (!force) return;
                var vid = overrideVideoId || currentYTVideoId();
                if (!vid) return;
                var now = Date.now();
                if (now - lastYTPlayRequestAt < 350) return;
                lastYTPlayRequestAt = now;
                window.webkit.messageHandlers.ytDetected.postMessage({
                    type: 'playRequested',
                    videoId: vid,
                    pageURL: overrideURL || ('https://m.youtube.com/watch?v=' + vid),
                    visitorData: getYTVisitorData(),
                    title: overrideTitle || ''
                });
            } catch (e) {}
        }

        function isYTAdPlayingNow() {
            try {
                var mp = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
                return !!(mp && mp.classList && (mp.classList.contains('ad-showing') || mp.classList.contains('ad-interrupting')));
            } catch (e) { return false; }
        }

        function emitYTPayload(obj) {
            try {
                if (!obj || !obj.videoDetails || !obj.streamingData) return;
                if (isYTAdPlayingNow()) return;
                var curVid = currentYTVideoId();
                if (isYTHost() && !curVid) return;
                if (curVid && obj.videoDetails.videoId && obj.videoDetails.videoId !== curVid) return;
                var vid = obj.videoDetails.videoId || curVid;
                if (!vid || sentYTPayloads.has(vid + '_' + !!obj.streamingData.hlsManifestUrl)) return;
                sentYTPayloads.add(vid + '_' + !!obj.streamingData.hlsManifestUrl);
                window.webkit.messageHandlers.ytDetected.postMessage({
                    type: 'playerJSON',
                    videoId: vid,
                    pageURL: window.location.href,
                    visitorData: getYTVisitorData(),
                    json: JSON.stringify({
                        videoDetails: obj.videoDetails,
                        streamingData: obj.streamingData,
                        playabilityStatus: obj.playabilityStatus || null
                    })
                });
            } catch (e) {}
        }

        function checkYouTubeState() {
            try {
                var vid = currentYTVideoId();
                if (!vid && lastYTVideoId !== null) {
                    lastYTVideoId = null;
                    lastYTPlayRequestAt = 0;
                    window.__mpPauseWebVideo = false;
                    window.__mpAllowWebVideoID = null;
                }
                if (vid && vid !== lastYTVideoId) {
                    lastYTVideoId = vid;
                    lastYTPlayRequestAt = 0;
                    window.__mpAllowWebVideoID = null;
                    seen.clear();
                    window.webkit.messageHandlers.ytDetected.postMessage({
                        type: 'videoChanged',
                        videoId: vid,
                        pageURL: window.location.href,
                        visitorData: getYTVisitorData()
                    });
                }
                if (vid) {
                    if (window.ytInitialPlayerResponse) emitYTPayload(window.ytInitialPlayerResponse);
                    var mp = document.getElementById('movie_player');
                    if (mp && typeof mp.getPlayerResponse === 'function') {
                        emitYTPayload(mp.getPlayerResponse());
                    }
                }
            } catch (e) {}
        }

        function classify(src, forcedKind) {
            if (!src) return null;
            if (/^blob:/i.test(src)) {
                return blobMap.has(src) ? (forcedKind || 'video') : null;
            }
            if (!/^https?:\\/\\//i.test(src)) return null;
            var lower = src.toLowerCase();
            if (adHostPattern.test(lower)) return null;
            if (isSegmentChunk(lower)) return null;
            if (forcedKind) return forcedKind;
            if (/\\.m3u8(\\?|#|$|&)/i.test(lower) || /\\/(hls|manifest)\\/.*m3u8/i.test(lower) || /type=m3u8/i.test(lower)) return 'hls';
            if (/\\.(mp3|m4a|wav|aac|flac|ogg|opus|wma|ape|ac3|dts|amr|alac)(\\?|#|$)/i.test(lower) || /mime=audio(%2f|\\/)?/i.test(lower)) return 'audio';
            if (/\\.(mp4|mov|m4v|mkv|avi|webm|flv|wmv|ts|m2ts|3gp|ogv|mpg|mpeg)(\\?|#|$)/i.test(lower) || /mime=video(%2f|\\/)?/i.test(lower)) return 'video';
            return null;
        }

        function report(rawSrc, forcedKind, dur, active) {
            var src = normalizeMediaURL(rawSrc);
            if (!src) return;
            if (isYTHost() && (/googlevideo\\.com/i.test(src) || /^blob:/i.test(src))) return;
            var kind = classify(src, forcedKind);
            if (!kind) return;
            var prev = seen.get(src);
            if (prev === kind && !active && !(dur > 0)) return;
            if (seen.has(src) && prev === kind + '|1' && !active) return;
            seen.set(src, kind + (active ? '|1' : ''));
            try {
                window.webkit.messageHandlers.mediaDetected.postMessage({
                    url: src,
                    kind: kind,
                    title: (window.top && window.top !== window ? '' : document.title) || document.title || '',
                    duration: (typeof dur === 'number' && isFinite(dur) && dur > 0) ? dur : 0,
                    active: !!active
                });
            } catch (e) {}
        }

        try {
            var origCreateObjectURL = URL.createObjectURL;
            URL.createObjectURL = function(obj) {
                var u = origCreateObjectURL.apply(URL, arguments);
                try {
                    if (obj && typeof Blob !== 'undefined' && obj instanceof Blob) {
                        var t = (obj.type || '').toLowerCase();
                        if (t.indexOf('video/') === 0 || t.indexOf('audio/') === 0 || obj.size > 262144) {
                            blobMap.set(u, obj);
                        }
                    }
                } catch (e) {}
                return u;
            };
        } catch (e) {}

        if (window.fetch) {
            var origFetch = window.fetch;
            window.fetch = function(input) {
                var reqUrl = '';
                try {
                    reqUrl = typeof input === 'string' ? input : (input && input.url) || '';
                    if (reqUrl) report(new URL(reqUrl, window.location.href).toString(), null, 0, false);
                } catch (e) {}
                var p = origFetch.apply(this, arguments);
                if (p && typeof p.then === 'function') {
                    p.then(function(resp) {
                        try {
                            var ct = (resp.headers && resp.headers.get('content-type') || '').toLowerCase();
                            var finalUrl = resp.url || reqUrl;
                            if (!finalUrl) return;
                            var abs = new URL(finalUrl, window.location.href).toString();
                            if (abs.indexOf('/youtubei/v1/player') !== -1 && resp.clone) {
                                resp.clone().json().then(emitYTPayload).catch(function() {});
                            }
                            if (ct.indexOf('mpegurl') !== -1) report(abs, 'hls', 0, false);
                            else if (ct.indexOf('audio/') === 0) report(abs, 'audio', 0, false);
                            else if (ct.indexOf('video/') === 0 || ct.indexOf('matroska') !== -1) report(abs, 'video', 0, false);
                            else if ((ct.indexOf('text/plain') === 0 || ct.indexOf('octet-stream') !== -1) && resp.clone) {
                                var cl = parseInt((resp.headers && resp.headers.get('content-length')) || '0', 10);
                                if (!cl || cl < 2097152) {
                                    resp.clone().text().then(function(txt) {
                                        if (txt && txt.slice(0, 32).indexOf('#EXTM3U') !== -1) {
                                            report(abs, 'hls', 0, false);
                                        }
                                    }).catch(function() {});
                                }
                            }
                        } catch (e) {}
                    }).catch(function() {});
                }
                return p;
            };
        }

        var origOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function(method, url) {
            try {
                this.__mpReqUrl = url ? new URL(url, window.location.href).toString() : '';
                if (this.__mpReqUrl) report(this.__mpReqUrl, null, 0, false);
                if (!this.__mpLoadHooked) {
                    this.__mpLoadHooked = true;
                    this.addEventListener('loadend', function() {
                        try {
                            var ct = (this.getResponseHeader('Content-Type') || '').toLowerCase();
                            var finalUrl = this.responseURL || this.__mpReqUrl;
                            if (!finalUrl) return;
                            var abs = new URL(finalUrl, window.location.href).toString();
                            if (abs.indexOf('/youtubei/v1/player') !== -1 && typeof this.responseText === 'string') {
                                try { emitYTPayload(JSON.parse(this.responseText)); } catch (e) {}
                            }
                            if (ct.indexOf('mpegurl') !== -1) report(abs, 'hls', 0, false);
                            else if (ct.indexOf('audio/') === 0) report(abs, 'audio', 0, false);
                            else if (ct.indexOf('video/') === 0 || ct.indexOf('matroska') !== -1) report(abs, 'video', 0, false);
                            else if ((ct.indexOf('text/plain') === 0 || ct.indexOf('octet-stream') !== -1) &&
                                     (!this.responseType || this.responseType === 'text') &&
                                     typeof this.responseText === 'string' &&
                                     this.responseText.slice(0, 32).indexOf('#EXTM3U') !== -1) {
                                report(abs, 'hls', 0, false);
                            }
                        } catch (e) {}
                    });
                }
            } catch (e) {}
            return origOpen.apply(this, arguments);
        };

        try {
            var origAudio = window.Audio;
            window.Audio = function(src) {
                var a = new origAudio(src);
                if (src) {
                    try { report(new URL(src, window.location.href).toString(), 'audio', 0, true); } catch (e) {}
                }
                return a;
            };
            window.Audio.prototype = origAudio.prototype;
        } catch (e) {}

        function inspectMediaElement(el, isActivePlay) {
            if (!el) return;
            try {
                var skipYTReport = isYTHost() && (!currentYTVideoId() || isYTAdPlayingNow());
                var src = el.currentSrc || el.src || (el.getAttribute && (el.getAttribute('src') || el.getAttribute('data-src')));
                if (src && !skipYTReport) {
                    if (!(el.muted && el.loop && el.duration > 0 && el.duration < 3 && !isActivePlay)) {
                        var abs = /^blob:/i.test(src) ? src : new URL(src, window.location.href).toString();
                        var isAudioTag = (el.tagName && el.tagName.toLowerCase() === 'audio') ||
                            (el.parentElement && el.parentElement.tagName && el.parentElement.tagName.toLowerCase() === 'audio');
                        var kind = /\\.m3u8/i.test(abs) ? 'hls' : (isAudioTag ? 'audio' : 'video');
                        report(abs, kind, el.duration, !!isActivePlay);
                    }
                }
                if (shouldBlockYTWebPlayback(el)) {
                    try { el.autoplay = false; el.removeAttribute('autoplay'); } catch (err) {}
                    if (typeof el.pause === 'function' && !el.paused) {
                        el.muted = true;
                        el.pause();
                    }
                }
            } catch (e) {}
        }

        try {
            var desc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
            if (desc && desc.set) {
                Object.defineProperty(HTMLMediaElement.prototype, 'src', {
                    configurable: true,
                    enumerable: desc.enumerable,
                    get: desc.get,
                    set: function(val) {
                        desc.set.call(this, val);
                        inspectMediaElement(this, !this.paused);
                    }
                });
            }
        } catch (e) {}

        var origPlay = HTMLMediaElement.prototype.play;
        HTMLMediaElement.prototype.play = function() {
            inspectMediaElement(this, true);
            if (shouldBlockYTWebPlayback(this)) {
                try {
                    this.autoplay = false;
                    this.removeAttribute('autoplay');
                    this.muted = true;
                    this.pause();
                } catch (e) {}
                return Promise.resolve();
            }
            return origPlay.apply(this, arguments);
        };

        var origLoad = HTMLMediaElement.prototype.load;
        HTMLMediaElement.prototype.load = function() {
            inspectMediaElement(this, !this.paused);
            return origLoad.apply(this, arguments);
        };

        document.addEventListener('loadedmetadata', function(e) { inspectMediaElement(e.target, false); }, true);
        document.addEventListener('durationchange', function(e) { inspectMediaElement(e.target, false); }, true);
        document.addEventListener('canplay', function(e) { inspectMediaElement(e.target, !e.target.paused); }, true);
        document.addEventListener('play', function(e) {
            inspectMediaElement(e.target, true);
            if (shouldBlockYTWebPlayback(e.target)) {
                try { e.target.muted = true; e.target.pause(); } catch (err) {}
            }
        }, true);
        document.addEventListener('playing', function(e) {
            inspectMediaElement(e.target, true);
            if (shouldBlockYTWebPlayback(e.target)) {
                try { e.target.muted = true; e.target.pause(); } catch (err) {}
            }
        }, true);

        function isMenuControlElement(node) {
            try {
                if (!node || !node.closest) return false;
                return !!node.closest('ytm-menu-renderer, ytd-menu-renderer, ytm-subscribe-button-renderer, ytd-subscribe-button-renderer, button[aria-label*="Action" i], button[aria-label*="More" i], button[aria-label*="Menu" i], button[aria-label*="Save" i], button[aria-label*="Subscribe" i], yt-icon-button.dropdown-trigger');
            } catch (e) { return false; }
        }

        function findYTVideoTargetFromEvent(e) {
            try {
                if (!e) return null;
                var path = (typeof e.composedPath === 'function') ? e.composedPath() : [];
                if ((!path || !path.length) && e.target) path = [e.target];
                for (var i = 0; i < path.length; i++) {
                    var node = path[i];
                    if (!node || node.nodeType !== 1) continue;
                    if (isMenuControlElement(node)) return null;
                    if (node.tagName && node.tagName.toLowerCase() === 'a' && node.getAttribute) {
                        var rawHref = node.getAttribute('href') || node.href || '';
                        var vid = extractYTVideoIdFromURL(rawHref);
                        if (vid) {
                            return { videoId: vid, url: resolveAbsoluteYTURL(rawHref), title: extractCardTitle(node) };
                        }
                    }
                    if (node.matches && node.matches(ytCardSelector) && node.querySelector) {
                        var inner = node.querySelector('a[href*="/watch"], a[href*="/shorts/"], a[href*="youtu.be/"], a[href*="/v/"], a[href*="/embed/"], a[href*="/live/"]');
                        if (inner) {
                            var iHref = inner.getAttribute('href') || inner.href || '';
                            var iVid = extractYTVideoIdFromURL(iHref);
                            if (iVid) {
                                return { videoId: iVid, url: resolveAbsoluteYTURL(iHref), title: extractCardTitle(node) };
                            }
                        }
                    }
                }
                var t = e.target;
                if (t && t.closest) {
                    if (isMenuControlElement(t)) return null;
                    var a = t.closest('a[href]');
                    if (a) {
                        var aHref = a.getAttribute('href') || a.href || '';
                        var aVid = extractYTVideoIdFromURL(aHref);
                        if (aVid) {
                            return { videoId: aVid, url: resolveAbsoluteYTURL(aHref), title: extractCardTitle(a) };
                        }
                    }
                    var card = t.closest(ytCardSelector);
                    if (card && card.querySelector) {
                        var cLink = card.querySelector('a[href*="/watch"], a[href*="/shorts/"], a[href*="youtu.be/"], a[href*="/v/"], a[href*="/embed/"], a[href*="/live/"]');
                        if (cLink) {
                            var cHref = cLink.getAttribute('href') || cLink.href || '';
                            var cVid = extractYTVideoIdFromURL(cHref);
                            if (cVid) {
                                return { videoId: cVid, url: resolveAbsoluteYTURL(cHref), title: extractCardTitle(card) };
                            }
                        }
                    }
                }
            } catch (err) {}
            return null;
        }

        window.addEventListener('click', function(e) {
            try {
                lastUserGestureAt = Date.now();
                var hit = findYTVideoTargetFromEvent(e);
                if (hit && window.__mpInterceptYouTubePlayback && (!window.__mpAllowWebVideoID || window.__mpAllowWebVideoID !== hit.videoId)) {
                    e.preventDefault();
                    e.stopPropagation();
                    if (typeof e.stopImmediatePropagation === 'function') e.stopImmediatePropagation();
                    document.querySelectorAll('video,audio').forEach(function(m) {
                        try { m.muted = true; m.pause(); } catch (err) {}
                    });
                    notifyYTPlayRequest(true, hit.videoId, hit.url, hit.title);
                    return;
                }

                if (!currentYTVideoId() || !shouldBlockYTWebPlayback(e.target)) return;
                var t = e.target;
                if (!t || !t.closest) return;
                if (t.closest('a[href]')) return;
                if (t.closest('#movie_player, ytm-player, .html5-video-player, video, .ytp-cued-thumbnail-overlay, .ytp-large-play-button, .ytp-play-button, .player-controls-content, .player-control-play-pause-icon, .ytm-custom-control-play-button, button[aria-label*="Play" i]')) {
                    e.preventDefault();
                    e.stopPropagation();
                    document.querySelectorAll('video,audio').forEach(function(m) {
                        try { m.muted = true; m.pause(); } catch (err) {}
                    });
                    notifyYTPlayRequest(true);
                }
            } catch (err) {}
        }, true);

        function scanMediaElements(root) {
            if (!root) return;
            if (root.nodeType === 1) {
                var tag = root.tagName ? root.tagName.toLowerCase() : '';
                if (tag === 'video' || tag === 'audio' || tag === 'source') {
                    inspectMediaElement(root, !root.paused);
                }
                if (root.shadowRoot) scanMediaElements(root.shadowRoot);
            }
            if (root.querySelectorAll) {
                root.querySelectorAll('video, video source, audio, audio source').forEach(function(el) {
                    inspectMediaElement(el, !el.paused);
                });
            }
        }

        function scanPerformance() {
            try {
                if (!window.performance || !performance.getEntriesByType) return;
                performance.getEntriesByType('resource').forEach(function(entry) {
                    if (!entry || !entry.name) return;
                    if (entry.initiatorType === 'video' || entry.initiatorType === 'audio') {
                        report(entry.name, entry.initiatorType, 0, false);
                    } else {
                        report(entry.name, null, 0, false);
                    }
                });
            } catch (e) {}
        }

        try {
            if (window.PerformanceObserver) {
                var po = new PerformanceObserver(function(list) {
                    list.getEntries().forEach(function(entry) {
                        if (!entry || !entry.name) return;
                        if (entry.initiatorType === 'video' || entry.initiatorType === 'audio') {
                            report(entry.name, entry.initiatorType, 0, false);
                        } else {
                            report(entry.name, null, 0, false);
                        }
                    });
                });
                po.observe({ entryTypes: ['resource'] });
            }
        } catch (e) {}

        function scan() {
            checkYouTubeState();
            scanMediaElements(document);
        }

        function hookHistoryMethod(name, isReplace) {
            try {
                var orig = history[name];
                if (typeof orig === 'function') {
                    history[name] = function() {
                        try {
                            var targetArg = arguments.length >= 3 ? arguments[2] : null;
                            if (targetArg && window.__mpInterceptYouTubePlayback && isYTHost()) {
                                var targetVid = extractYTVideoIdFromURL(String(targetArg));
                                if (targetVid && (!window.__mpAllowWebVideoID || window.__mpAllowWebVideoID !== targetVid)) {
                                    var now = Date.now();
                                    var absTarget = resolveAbsoluteYTURL(String(targetArg));
                                    if (!isReplace && (now - lastUserGestureAt) < 8000 && (now - lastYTNavInterceptAt) > 400) {
                                        lastYTNavInterceptAt = now;
                                        notifyYTPlayRequest(true, targetVid, absTarget, lastGestureTitle || '');
                                    }
                                    return undefined;
                                }
                            }
                        } catch (e) {}
                        var res = orig.apply(this, arguments);
                        setTimeout(scan, 0);
                        return res;
                    };
                }
            } catch (e) {}
        }
        hookHistoryMethod('pushState', false);
        hookHistoryMethod('replaceState', true);

        window.addEventListener('yt-navigate-start', function(e) {
            try {
                if (!window.__mpInterceptYouTubePlayback || !isYTHost()) return;
                var ep = e && e.detail && e.detail.endpoint ? e.detail.endpoint : null;
                var rawURL = (ep && ep.commandMetadata && ep.commandMetadata.webCommandMetadata && ep.commandMetadata.webCommandMetadata.url) || '';
                var vid = (ep && ep.watchEndpoint && ep.watchEndpoint.videoId) || extractYTVideoIdFromURL(rawURL);
                if (vid && (!window.__mpAllowWebVideoID || window.__mpAllowWebVideoID !== vid)) {
                    if (typeof e.preventDefault === 'function') e.preventDefault();
                    e.stopPropagation();
                    if (typeof e.stopImmediatePropagation === 'function') e.stopImmediatePropagation();
                    if ((Date.now() - lastUserGestureAt) < 8000) {
                        var fullURL = rawURL ? resolveAbsoluteYTURL(rawURL) : ('https://m.youtube.com/watch?v=' + vid);
                        notifyYTPlayRequest(true, vid, fullURL, lastGestureTitle || '');
                    }
                }
            } catch (err) {}
        }, true);

        try {
            if (window.navigation && typeof window.navigation.addEventListener === 'function') {
                window.navigation.addEventListener('navigate', function(e) {
                    try {
                        if (!window.__mpInterceptYouTubePlayback || !isYTHost()) return;
                        var destURL = e && e.destination && e.destination.url ? e.destination.url : '';
                        var targetVid = extractYTVideoIdFromURL(destURL);
                        if (targetVid && (!window.__mpAllowWebVideoID || window.__mpAllowWebVideoID !== targetVid)) {
                            if (e.cancelable && typeof e.preventDefault === 'function') {
                                e.preventDefault();
                            }
                            if ((Date.now() - lastUserGestureAt) < 8000) {
                                notifyYTPlayRequest(true, targetVid, resolveAbsoluteYTURL(destURL), lastGestureTitle || '');
                            }
                        }
                    } catch (err) {}
                });
            }
        } catch (err) {}

        window.addEventListener('yt-navigate-finish', function() {
            setTimeout(scan, 50);
        });
        window.addEventListener('popstate', function() {
            setTimeout(scan, 50);
        });

        function installImmediateMutationObserver() {
            var root = document.documentElement || document;
            if (!root || window.__mpMediaObserverInstalled) return;
            window.__mpMediaObserverInstalled = true;
            var pendingNodes = new Set();
            var mutationTimer = null;
            function flushMutations() {
                mutationTimer = null;
                var nodes = Array.from(pendingNodes);
                pendingNodes.clear();
                nodes.forEach(function(n) { scanMediaElements(n); });
            }
            try {
                new MutationObserver(function(mutations) {
                    for (var i = 0; i < mutations.length; i++) {
                        var m = mutations[i];
                        if (m.type === 'attributes' && m.target) {
                            pendingNodes.add(m.target);
                        } else if (m.addedNodes && m.addedNodes.length) {
                            for (var j = 0; j < m.addedNodes.length; j++) {
                                var node = m.addedNodes[j];
                                if (node && node.nodeType === 1) pendingNodes.add(node);
                            }
                        }
                    }
                    if (pendingNodes.size > 0 && !mutationTimer) {
                        mutationTimer = setTimeout(flushMutations, 300);
                    }
                }).observe(root, {
                    childList: true,
                    subtree: true,
                    attributes: true,
                    attributeFilter: ['src', 'data-src', 'autoplay']
                });
            } catch (e) {}
        }
        installImmediateMutationObserver();

        window.addEventListener('DOMContentLoaded', function() {
            installImmediateMutationObserver();
            scanPerformance();
            scan();
            setInterval(checkYouTubeState, 1000);
        });
    })();
    """

    private static let darkModeCSSScript = """
    (function() {
        var style = document.getElementById('__musicplayer_dark_css');
        if (!style) {
            style = document.createElement('style');
            style.id = '__musicplayer_dark_css';
            style.textContent = 'html { filter: invert(90%) hue-rotate(180deg); background: #111 !important; } img, video, picture, canvas, svg { filter: invert(100%) hue-rotate(180deg); }';
            (document.head || document.documentElement).appendChild(style);
        }
    })();
    """

    func makeCoordinator() -> Coordinator {
        Coordinator(
            controller: controller,
            contentBlocker: contentBlocker,
            onURLChange: onURLChange,
            onPageTitleChange: onPageTitleChange,
            onMediaDetected: onMediaDetected,
            onYouTubeVideoChanged: onYouTubeVideoChanged,
            onYouTubePlayRequested: onYouTubePlayRequested,
            onYouTubePlayerJSON: onYouTubePlayerJSON,
            onBlobCaptured: onBlobCaptured,
            onBlobCaptureFailed: onBlobCaptureFailed,
            onWKDownloadImported: onWKDownloadImported,
            onWKDownloadFailed: onWKDownloadFailed,
            onDownloadTriggered: onDownloadTriggered
        )
    }

    private final class WeakBrowserScriptProxy: NSObject, WKScriptMessageHandler {
        weak var target: Coordinator?
        init(_ target: Coordinator) { self.target = target }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(userContentController, didReceive: message)
        }
    }

    func makeUIView(context: Context) -> WKWebView {
        let userController = WKUserContentController()
        let proxy = WeakBrowserScriptProxy(context.coordinator)
        userController.add(proxy, name: "mediaDetected")
        userController.add(proxy, name: "ytDetected")
        userController.add(proxy, name: "blobCaptured")
        Self.installUserScripts(
            on: userController,
            interceptYouTubePlayback: interceptYouTubePlayback,
            adBlockEnabled: adBlockEnabled,
            appMusicPlaying: MediaManager.shared.hasActiveOrInterruptedPlayback
        )

        let config = WKWebViewConfiguration()
        config.userContentController = userController
        config.websiteDataStore = isPrivate ? .nonPersistent() : .default()
        // Require user gesture for web media playback so autoplaying webpage videos/ads NEVER hijack
        // AVAudioSession and pause active MuseJRM music!
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = WebMediaDownloader.browserUserAgent
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true

        context.coordinator.controller = controller
        context.coordinator.contentBlocker = contentBlocker
        context.coordinator.darkModeEnabled = darkModeEnabled
        context.coordinator.lastBlockingState = adBlockEnabled
        context.coordinator.lastInterceptYouTubePlayback = interceptYouTubePlayback
        context.coordinator.lastRequestedURL = url
        context.coordinator.lastTabID = tabID
        context.coordinator.observe(webView)
        controller?.webView = webView

        if let contentBlocker {
            contentBlocker.isBlockingEnabled = adBlockEnabled
            if adBlockEnabled, let cached = contentBlocker.cachedRuleList {
                webView.configuration.userContentController.add(cached)
            } else if adBlockEnabled {
                Task { @MainActor in
                    await contentBlocker.applyRules(to: webView.configuration)
                }
            }
        }

        webView.load(URLRequest(url: url))
        return webView
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.invalidateObservations()
        webView.evaluateJavaScript("document.querySelectorAll('video,audio').forEach(function(m){try{m.muted=true;m.pause();}catch(e){}});", completionHandler: nil)
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        let ucc = webView.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: "mediaDetected")
        ucc.removeScriptMessageHandler(forName: "ytDetected")
        ucc.removeScriptMessageHandler(forName: "blobCaptured")
        if coordinator.controller?.webView === webView {
            coordinator.controller?.webView = nil
        }
        webView.loadHTMLString("", baseURL: nil)
    }

    private static func installUserScripts(
        on userController: WKUserContentController,
        interceptYouTubePlayback: Bool,
        adBlockEnabled: Bool,
        appMusicPlaying: Bool
    ) {
        userController.removeAllUserScripts()
        let configJS = "window.__mpInterceptYouTubePlayback = \(interceptYouTubePlayback ? "true" : "false"); window.__mpAppMusicPlaying = \(appMusicPlaying ? "true" : "false");"
        userController.addUserScript(
            WKUserScript(source: configJS, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        )
        userController.addUserScript(
            WKUserScript(source: documentStartMediaJS, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        )
        if adBlockEnabled {
            userController.addUserScript(
                WKUserScript(source: ContentBlockerManager.cosmeticAdBlockScript, injectionTime: .atDocumentStart, forMainFrameOnly: false)
            )
        }
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.controller = controller
        context.coordinator.contentBlocker = contentBlocker
        context.coordinator.onURLChange = onURLChange
        context.coordinator.onPageTitleChange = onPageTitleChange
        context.coordinator.onMediaDetected = onMediaDetected
        context.coordinator.onYouTubeVideoChanged = onYouTubeVideoChanged
        context.coordinator.onYouTubePlayRequested = onYouTubePlayRequested
        context.coordinator.onYouTubePlayerJSON = onYouTubePlayerJSON
        context.coordinator.onBlobCaptured = onBlobCaptured
        context.coordinator.onBlobCaptureFailed = onBlobCaptureFailed
        context.coordinator.onWKDownloadImported = onWKDownloadImported
        context.coordinator.onWKDownloadFailed = onWKDownloadFailed
        context.coordinator.onDownloadTriggered = onDownloadTriggered

        if controller?.webView !== webView {
            controller?.webView = webView
        }

        let appMusicPlaying = MediaManager.shared.hasActiveOrInterruptedPlayback
        if context.coordinator.lastAppMusicPlaying != appMusicPlaying {
            context.coordinator.lastAppMusicPlaying = appMusicPlaying
            let pauseJS = appMusicPlaying
                ? "document.querySelectorAll('video,audio').forEach(function(m){try{m.muted=true;m.pause();}catch(e){}});"
                : ""
            webView.evaluateJavaScript("window.__mpAppMusicPlaying = \(appMusicPlaying ? "true" : "false"); \(pauseJS)", completionHandler: nil)
        }

        if context.coordinator.lastInterceptYouTubePlayback != interceptYouTubePlayback {
            context.coordinator.lastInterceptYouTubePlayback = interceptYouTubePlayback
            Self.installUserScripts(
                on: webView.configuration.userContentController,
                interceptYouTubePlayback: interceptYouTubePlayback,
                adBlockEnabled: adBlockEnabled,
                appMusicPlaying: appMusicPlaying
            )
            let jsFlag = interceptYouTubePlayback ? "true" : "false"
            let pauseIfBlocked = interceptYouTubePlayback
                ? "document.querySelectorAll('video,audio').forEach(function(m){try{m.muted=true;m.pause();}catch(e){}});"
                : ""
            webView.evaluateJavaScript("window.__mpInterceptYouTubePlayback = \(jsFlag); \(pauseIfBlocked)")
        }

        if let contentBlocker, context.coordinator.lastBlockingState != adBlockEnabled {
            context.coordinator.lastBlockingState = adBlockEnabled
            contentBlocker.isBlockingEnabled = adBlockEnabled
            Self.installUserScripts(
                on: webView.configuration.userContentController,
                interceptYouTubePlayback: interceptYouTubePlayback,
                adBlockEnabled: adBlockEnabled,
                appMusicPlaying: appMusicPlaying
            )
            Task { @MainActor in
                await contentBlocker.applyRules(to: webView.configuration)
                webView.reload()
            }
        }

        if context.coordinator.darkModeEnabled != darkModeEnabled {
            context.coordinator.darkModeEnabled = darkModeEnabled
            if darkModeEnabled {
                webView.evaluateJavaScript(Self.darkModeCSSScript)
            } else {
                webView.evaluateJavaScript("document.getElementById('__musicplayer_dark_css')?.remove();")
            }
        }

        if context.coordinator.lastTabID != tabID || context.coordinator.lastRequestedURL != url {
            context.coordinator.lastTabID = tabID
            context.coordinator.lastRequestedURL = url
            controller?.clearDetectedStreams()
            webView.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler {
        static let directDocumentExtensions: Set<String> = [
            "pdf", "zip", "cbz", "png", "jpg", "jpeg", "webp", "gif", "txt", "md", "rtf"
        ]

        var controller: BrowserController?
        var contentBlocker: ContentBlockerManager?
        var onURLChange: (URL, String?) -> Void
        var onPageTitleChange: (URL?, String) -> Void
        var onMediaDetected: (DetectedBrowserMedia) -> Void
        var onYouTubeVideoChanged: (String, URL, String?) -> Void
        var onYouTubePlayRequested: (String, URL, String?, String?) -> Void
        var onYouTubePlayerJSON: (String, Data, URL?, String?) -> Void
        var onBlobCaptured: (Data, String, String) -> Void
        var onBlobCaptureFailed: () -> Void
        var onWKDownloadImported: (URL, String) -> Void
        var onWKDownloadFailed: (Error) -> Void
        var onDownloadTriggered: (URL) -> Void
        var lastRequestedURL: URL?
        var lastTabID: UUID?
        var lastBlockingState: Bool?
        var lastInterceptYouTubePlayback = true
        var lastAppMusicPlaying: Bool?
        var darkModeEnabled = false

        private var observations: [NSKeyValueObservation] = []
        private var activeDownloads: [ObjectIdentifier: (tempURL: URL, fileName: String)] = [:]

        func invalidateObservations() {
            observations.forEach { $0.invalidate() }
            observations.removeAll()
        }

        init(
            controller: BrowserController?,
            contentBlocker: ContentBlockerManager?,
            onURLChange: @escaping (URL, String?) -> Void,
            onPageTitleChange: @escaping (URL?, String) -> Void,
            onMediaDetected: @escaping (DetectedBrowserMedia) -> Void,
            onYouTubeVideoChanged: @escaping (String, URL, String?) -> Void,
            onYouTubePlayRequested: @escaping (String, URL, String?, String?) -> Void,
            onYouTubePlayerJSON: @escaping (String, Data, URL?, String?) -> Void,
            onBlobCaptured: @escaping (Data, String, String) -> Void,
            onBlobCaptureFailed: @escaping () -> Void,
            onWKDownloadImported: @escaping (URL, String) -> Void,
            onWKDownloadFailed: @escaping (Error) -> Void,
            onDownloadTriggered: @escaping (URL) -> Void
        ) {
            self.controller = controller
            self.contentBlocker = contentBlocker
            self.onURLChange = onURLChange
            self.onPageTitleChange = onPageTitleChange
            self.onMediaDetected = onMediaDetected
            self.onYouTubeVideoChanged = onYouTubeVideoChanged
            self.onYouTubePlayRequested = onYouTubePlayRequested
            self.onYouTubePlayerJSON = onYouTubePlayerJSON
            self.onBlobCaptured = onBlobCaptured
            self.onBlobCaptureFailed = onBlobCaptureFailed
            self.onWKDownloadImported = onWKDownloadImported
            self.onWKDownloadFailed = onWKDownloadFailed
            self.onDownloadTriggered = onDownloadTriggered
        }

        func observe(_ webView: WKWebView) {
            observations = [
                webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                    guard let current = view.url else { return }
                    let currentTitle = view.title
                    DispatchQueue.main.async {
                        self?.controller?.currentURL = current
                        self?.lastRequestedURL = current
                        self?.onURLChange(current, currentTitle)
                    }
                },
                webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                    let title = view.title ?? ""
                    let current = view.url
                    DispatchQueue.main.async {
                        self?.controller?.pageTitle = title
                        self?.onPageTitleChange(current, title)
                    }
                },
                webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                    let value = view.canGoBack
                    DispatchQueue.main.async {
                        self?.controller?.canGoBack = value
                    }
                },
                webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                    let value = view.canGoForward
                    DispatchQueue.main.async {
                        self?.controller?.canGoForward = value
                    }
                },
                webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                    let value = view.isLoading
                    DispatchQueue.main.async {
                        self?.controller?.isLoading = value
                    }
                },
                webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                    let value = view.estimatedProgress
                    DispatchQueue.main.async {
                        self?.controller?.estimatedProgress = value
                    }
                }
            ]
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            DispatchQueue.main.async {
                if let navURL = webView.url {
                    self.lastRequestedURL = navURL
                }
                self.controller?.clearDetectedStreams()
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let jsFlag = lastInterceptYouTubePlayback ? "true" : "false"
            webView.evaluateJavaScript("window.__mpInterceptYouTubePlayback = \(jsFlag);")
            if darkModeEnabled {
                webView.evaluateJavaScript(WebViewWrapper.darkModeCSSScript)
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "ytDetected",
               let dict = message.body as? [String: Any],
               let msgType = dict["type"] as? String {
                let videoID = (dict["videoId"] as? String) ?? ""
                let pageURLStr = (dict["pageURL"] as? String) ?? ""
                let pageURL = URL(string: pageURLStr)
                let visitorData = dict["visitorData"] as? String
                if msgType == "videoChanged", let pageURL, !videoID.isEmpty {
                    DispatchQueue.main.async {
                        self.onYouTubeVideoChanged(videoID, pageURL, visitorData)
                    }
                } else if msgType == "playRequested", let pageURL, !videoID.isEmpty {
                    let cardTitle = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    DispatchQueue.main.async {
                        self.onYouTubePlayRequested(videoID, pageURL, visitorData, cardTitle?.isEmpty == false ? cardTitle : nil)
                    }
                } else if msgType == "playerJSON",
                          let jsonStr = dict["json"] as? String,
                          let data = jsonStr.data(using: .utf8),
                          !videoID.isEmpty {
                    DispatchQueue.main.async {
                        self.onYouTubePlayerJSON(videoID, data, pageURL, visitorData)
                    }
                }
                return
            }

            if message.name == "blobCaptured",
               let dict = message.body as? [String: Any] {
                if dict["failed"] as? Bool == true {
                    DispatchQueue.main.async {
                        self.onBlobCaptureFailed()
                    }
                    return
                }
                if let base64 = dict["data"] as? String,
                   let data = Data(base64Encoded: base64) {
                    let fileName = (dict["name"] as? String) ?? "WebMedia"
                    let mime = (dict["mime"] as? String) ?? "video/mp4"
                    DispatchQueue.main.async {
                        self.onBlobCaptured(data, fileName, mime)
                    }
                } else {
                    DispatchQueue.main.async {
                        self.onBlobCaptureFailed()
                    }
                }
                return
            }

            guard message.name == "mediaDetected",
                  let dict = message.body as? [String: Any],
                  let urlString = dict["url"] as? String,
                  let url = URL(string: urlString) else {
                return
            }

            let kind = dict["kind"] as? String ?? "video"
            let title = dict["title"] as? String
            let rawDur = dict["duration"] as? Double
            let durationSeconds = (rawDur != nil && rawDur!.isFinite && rawDur! > 0) ? rawDur : nil
            let isActivelyPlaying = (dict["active"] as? Bool) ?? false
            let referer = controller?.currentURL?.absoluteString

            DispatchQueue.main.async {
                let lowerHost = url.host?.lowercased() ?? ""
                let lowerRef = referer?.lowercased() ?? ""
                let isSoundCloudAudioHLS = kind == "hls"
                    && (lowerHost.contains("sndcdn.com") || lowerHost.contains("soundcloud.com") || lowerRef.contains("soundcloud.com"))
                let media = DetectedBrowserMedia(
                    url: url,
                    isHLS: kind == "hls",
                    isAudio: kind == "audio" || isSoundCloudAudioHLS,
                    title: title,
                    referer: referer,
                    durationSeconds: durationSeconds,
                    isActivelyPlaying: isActivelyPlaying
                )
                let wasKnown = self.controller?.detectedStreams.contains(where: { $0.url == media.url }) ?? false
                self.controller?.addDetectedStream(media)
                if !wasKnown || isActivelyPlaying {
                    self.onMediaDetected(media)
                }
            }
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil {
                let blocking = lastBlockingState ?? true
                if navigationAction.navigationType == .linkActivated || !blocking {
                    webView.load(navigationAction.request)
                }
            }
            return nil
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            let isMainOrBlank = navigationAction.targetFrame?.isMainFrame ?? true
            if isMainOrBlank, let rawTargetURL = navigationAction.request.url {
                let targetURL = YouTubeStreamResolver.unwrapGoogleRedirectIfNeeded(rawTargetURL)
                if lastInterceptYouTubePlayback,
                   let authWrapped = YouTubeStreamResolver.unwrapLoginContinueYouTubeVideoURL(targetURL) {
                    DispatchQueue.main.async {
                        self.onYouTubePlayRequested(authWrapped.videoID, authWrapped.watchURL, nil, nil)
                    }
                    decisionHandler(.cancel)
                    return
                }
                if lastInterceptYouTubePlayback,
                   YouTubeStreamResolver.isYouTubeURL(targetURL),
                   !(targetURL.path.hasPrefix("/playlist") && !(targetURL.query?.contains("v=") ?? false)),
                   !(targetURL.path.hasPrefix("/signin") || targetURL.path.hasPrefix("/ServiceLogin") || targetURL.path.hasPrefix("/account")),
                   let vid = YouTubeStreamResolver.extractVideoID(from: targetURL) {
                    DispatchQueue.main.async {
                        self.onYouTubePlayRequested(vid, targetURL, nil, nil)
                    }
                    decisionHandler(.cancel)
                    return
                }

                let ext = targetURL.pathExtension.lowercased()
                if Self.directDocumentExtensions.contains(ext) {
                    DispatchQueue.main.async {
                        self.onDownloadTriggered(targetURL)
                    }
                    decisionHandler(.cancel)
                    return
                }
                if MediaItem.allSupportedExtensions.contains(ext) || ext == "m3u8" {
                    let isHLS = ext == "m3u8"
                    let isAudio = MediaItem.allAudioExtensions.contains(ext)
                    let media = DetectedBrowserMedia(
                        url: targetURL,
                        isHLS: isHLS,
                        isAudio: isAudio,
                        title: controller?.pageTitle,
                        referer: controller?.currentURL?.absoluteString,
                        isActivelyPlaying: true
                    )
                    DispatchQueue.main.async {
                        self.controller?.addDetectedStream(media)
                        self.onMediaDetected(media)
                    }
                    if lastInterceptYouTubePlayback || MediaItem.ffmpegVideoExtensions.contains(ext) || MediaItem.ffmpegAudioExtensions.contains(ext) {
                        decisionHandler(.cancel)
                        return
                    }
                }
            }
            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            let mime = navigationResponse.response.mimeType?.lowercased() ?? ""
            if let respURL = navigationResponse.response.url {
                if mime.contains("mpegurl") || mime.hasPrefix("video/") || mime.hasPrefix("audio/") {
                    let isHLS = mime.contains("mpegurl")
                    let isAudio = mime.hasPrefix("audio/")
                    let media = DetectedBrowserMedia(
                        url: respURL,
                        isHLS: isHLS,
                        isAudio: isAudio,
                        title: controller?.pageTitle,
                        referer: controller?.currentURL?.absoluteString,
                        isActivelyPlaying: true
                    )
                    DispatchQueue.main.async {
                        self.controller?.addDetectedStream(media)
                        self.onMediaDetected(media)
                    }
                }
            }
            if !navigationResponse.canShowMIMEType {
                decisionHandler(.download)
                return
            }
            if let httpResponse = navigationResponse.response as? HTTPURLResponse,
               let disposition = httpResponse.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(),
               disposition.contains("attachment") {
                decisionHandler(.download)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = self
        }

        func download(
            _ download: WKDownload,
            decideDestinationUsing response: URLResponse,
            suggestedFilename: String,
            completionHandler: @escaping (URL?) -> Void
        ) {
            let resolvedName = BrowserTabView.resolvedMediaFileName(
                suggestedName: suggestedFilename,
                sourceURL: response.url,
                mimeType: response.mimeType?.lowercased() ?? ""
            )
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString)_\(resolvedName)")
            activeDownloads[ObjectIdentifier(download)] = (tempURL, resolvedName)
            completionHandler(tempURL)
        }

        func downloadDidFinish(_ download: WKDownload) {
            guard let info = activeDownloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
            DispatchQueue.main.async {
                self.onWKDownloadImported(info.tempURL, info.fileName)
            }
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            if let info = activeDownloads.removeValue(forKey: ObjectIdentifier(download)) {
                try? FileManager.default.removeItem(at: info.tempURL)
            }
            DispatchQueue.main.async {
                self.onWKDownloadFailed(error)
            }
        }
    }
}

struct BrowserTabView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(AppSettings.self) private var settings
    @Environment(BrowserStore.self) private var browserStore
    @Environment(WebMediaDownloader.self) private var downloader
    @Environment(PlaylistImportManager.self) private var playlistImportManager
    @Environment(\.dismiss) private var dismiss

    @Binding var showPlayerSheet: Bool
    var isModal: Bool = false
    @State private var showLocalPlayerSheet = false
    @State private var showQueueSheet = false
    @State private var pendingOpenPlayerAfterQueueDismiss = false

    private func openPlayerSheet() {
        if isModal {
            showLocalPlayerSheet = true
        } else {
            showPlayerSheet = true
        }
    }

    @State private var urlString = ""
    @State private var activeURL = URL(string: "https://www.google.com")!
    @State private var loadedTabID: UUID?
    @State private var browser = BrowserController()
    @State private var contentBlocker = ContentBlockerManager()
    @State private var isDownloading = false
    @State private var downloadStatus: String?
    @State private var autoCachedURLs: Set<String> = []
    @State private var promptedURLsThisPage: Set<String> = []
    @State private var currentYouTubeVideoID: String?
    @State private var inFlightYouTubeResolveID: String?
    @State private var startedYouTubeCacheIDs: Set<String> = []
    @State private var autoStreamedYouTubeIDs: Set<String> = []
    @State private var cachedMediaByYouTubeID: [String: UUID] = [:]

    private var shouldInterceptYouTubePlayback: Bool {
        true
    }
    @State private var latestYouTubeVisitorData: String?
    @State private var activeCacheVideoID: String?
    @State private var activeYouTubeResolveToken: UUID?
    @State private var activeYouTubeResolveTask: Task<Void, Never>?
    @State private var activeYouTubeWatchdogTask: Task<Void, Never>?
    @State private var isResolvingYouTubeCache = false
    @State private var resolvingStepLabel: String?
    @State private var cachingOverlayTitle: String?
    @State private var awaitingAutoOpenPlayer = false
    @State private var offlineReadyItem: MediaItem?
    @State private var songIDService = SongIdentificationService.shared
    @FocusState private var isAddressFieldFocused: Bool

    @State private var pendingMediaPrompt: DetectedBrowserMedia?
    @State private var hlsQualityRequest: DetectedBrowserMedia?
    @State private var hlsVariants: [HLSQualityVariant] = []
    @State private var loadingVariants = false
    @State private var browserMangaReaderTarget: ImageReaderTarget?

    @State private var showingTabsSheet = false
    @State private var showingBookmarksSheet = false
    @State private var showingStreamsSheet = false
    @State private var showingPlaylistImportSheet = false
    @State private var playlistImportSheetURL = ""
    @State private var playlistBannerFormat: PlaylistImportPreferredFormat = .audioOnly

    private var detectedBrowserYouTubePlaylist: ParsedExternalPlaylistURL? {
        guard let url = browser.currentURL,
              let parsed = PlaylistURLImporter.parsePlaylistURL(url.absoluteString),
              parsed.platform == .youtubeMusic else {
            return nil
        }
        return parsed
    }

    private var isDownloadPipelineActive: Bool {
        isResolvingYouTubeCache
            || !downloader.activeDownloads.isEmpty
            || downloader.isResolvingFallback
            || downloader.isFinalizingDownload
    }

    private var showCachingOverlay: Bool {
        isResolvingYouTubeCache
            || (cachingOverlayTitle != nil && isDownloadPipelineActive)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                addressBar

                if browser.isLoading {
                    ProgressView(value: max(browser.estimatedProgress, 0.05))
                        .progressViewStyle(.linear)
                        .tint(.accentColor)
                }

                if let offlineReadyItem {
                    offlineReadyBanner(offlineReadyItem)
                }

                if let ytPlaylist = detectedBrowserYouTubePlaylist, !showCachingOverlay {
                    detectedYouTubePlaylistBanner(ytPlaylist)
                }

                if let activeJob = playlistImportManager.primaryActiveJob, !showCachingOverlay {
                    activePlaylistJobBanner(activeJob)
                }

                if let status = downloadStatus {
                    statusBanner(status)
                }

                if !downloader.activeDownloads.isEmpty && !showCachingOverlay {
                    activeDownloadsStrip
                }

                ZStack {
                    WebViewWrapper(
                        url: activeURL,
                        tabID: browserStore.activeTab.id,
                        isPrivate: browserStore.activeTab.isPrivate,
                        darkModeEnabled: settings.webDarkModeEnabled,
                        adBlockEnabled: settings.adBlockEnabled,
                        interceptYouTubePlayback: shouldInterceptYouTubePlayback,
                        controller: browser,
                        contentBlocker: contentBlocker,
                        onURLChange: { newURL, newTitle in
                            activeURL = newURL
                            if !isAddressFieldFocused {
                                urlString = newURL.absoluteString
                            }
                            browserStore.updateActiveTab(urlString: newURL.absoluteString, title: newTitle)
                            if YouTubeStreamResolver.isYouTubeURL(newURL) || newURL.host?.lowercased().contains("google.com") == true {
                                Task { @MainActor in
                                    _ = await BrowserYouTubeResolver.youtubeCookieHeader(forceRefresh: true, timeoutSeconds: 0.8)
                                }
                            }
                            if let vid = YouTubeStreamResolver.extractVideoID(from: newURL) {
                                handleYouTubeVideoNavigation(
                                    videoID: vid,
                                    url: newURL,
                                    visitorData: latestYouTubeVisitorData
                                )
                            } else if !YouTubeStreamResolver.isYouTubeURL(newURL),
                                      !isResolvingYouTubeCache,
                                      activeCacheVideoID == nil,
                                      downloader.activeDownloads.isEmpty {
                                clearActiveYouTubeWatchSession()
                            }
                        },
                        onPageTitleChange: { pageURL, newTitle in
                            let targetURL = pageURL ?? activeURL
                            browserStore.updateActiveTab(urlString: targetURL.absoluteString, title: newTitle)
                        },
                        onMediaDetected: { media in
                            handleIncomingDetectedMedia(media)
                        },
                        onYouTubeVideoChanged: { videoID, pageURL, visitorData in
                            handleYouTubeVideoNavigation(videoID: videoID, url: pageURL, visitorData: visitorData)
                        },
                        onYouTubePlayRequested: { videoID, pageURL, visitorData, cardTitle in
                            handleYouTubePlayRequest(videoID: videoID, url: pageURL, visitorData: visitorData, hintTitle: cardTitle)
                        },
                        onYouTubePlayerJSON: { videoID, jsonData, pageURL, visitorData in
                            handleYouTubePlayerJSON(videoID: videoID, jsonData: jsonData, pageURL: pageURL, visitorData: visitorData)
                        },
                        onBlobCaptured: { data, fileName, mimeType in
                            isResolvingYouTubeCache = false
                            downloader.saveBlobData(
                                data,
                                fileName: fileName,
                                mimeType: mimeType,
                                maxDurationMinutes: settings.maxCacheDurationMinutes
                            )
                        },
                        onBlobCaptureFailed: {
                            isResolvingYouTubeCache = false
                            cachingOverlayTitle = nil
                            awaitingAutoOpenPlayer = false
                            browser.resumePageMediaControl()
                            downloadStatus = "Stream cannot be cached directly (DRM or oversized buffer)."
                        },
                        onWKDownloadImported: { tempURL, fileName in
                            let baseName = (fileName as NSString).deletingPathExtension
                            let sanitizedName = ArtistDatabase.sanitizeLocalFileTrackDetails(
                                rawTitle: baseName,
                                rawArtistTag: nil,
                                fileName: fileName
                            )
                            if let imported = mediaManager.importTemporaryFile(from: tempURL, preferredFileName: fileName) {
                                let updated = mediaManager.applyDownloadedMetadataAndPlaylist(
                                    for: imported,
                                    title: sanitizedName.title.isEmpty ? nil : sanitizedName.title,
                                    artist: sanitizedName.artist
                                )
                                offlineReadyItem = updated
                            }
                            downloadStatus = "Saved: \(sanitizedName.title.isEmpty ? fileName : sanitizedName.title)"
                        },
                        onWKDownloadFailed: { error in
                            downloadStatus = "Download failed."
                            mediaManager.errorMessage = "Download failed: \(error.localizedDescription)"
                        },
                        onDownloadTriggered: { fileURL in
                            Task { await downloadFile(from: fileURL) }
                        }
                    )
                    .id(browserStore.activeTab.id.uuidString)

                    if showCachingOverlay {
                        Color.black.opacity(0.45)
                            .ignoresSafeArea()
                        cachingOverlayView(title: cachingOverlayTitle ?? "Loading Video...")
                            .transition(.scale(scale: 0.95).combined(with: .opacity))
                    }
                }

                if mediaManager.currentItem != nil || !mediaManager.upNextPaths.isEmpty {
                    MiniPlayerBar(
                        onExpand: {
                            UIApplication.shared.dismissKeyboard()
                            openPlayerSheet()
                        },
                        onQueueTap: {
                            UIApplication.shared.dismissKeyboard()
                            showQueueSheet = true
                        }
                    )
                    .padding(.top, 4)
                    .background(.bar)
                }
            }
            .onAppear {
                if loadedTabID != browserStore.activeTabID {
                    syncTabState()
                }
            }
            .onDisappear {
                activeYouTubeResolveTask?.cancel()
                activeYouTubeResolveTask = nil
                activeYouTubeWatchdogTask?.cancel()
                activeYouTubeWatchdogTask = nil
                activeYouTubeResolveToken = nil
                inFlightYouTubeResolveID = nil
                isResolvingYouTubeCache = false
                downloader.setResolvingBrowserStream(false)
            }
            .onChange(of: browserStore.activeTabID) { _, _ in
                syncTabState()
            }
            .onChange(of: browserStore.navigationRequestNonce) { _, _ in
                syncTabState(forceReload: true)
            }
            .onChange(of: downloader.lastCompletedCacheEvent) { _, event in
                guard let event else { return }
                let cachedItem = event.item
                isResolvingYouTubeCache = false
                if let vid = activeCacheVideoID ?? currentYouTubeVideoID {
                    cachedMediaByYouTubeID[vid] = cachedItem.id
                    // Another download can finish while this page is open; it keeps the ID it was saved with.
                    if mediaManager.sourceVideoID(for: cachedItem) == nil {
                        mediaManager.setSourceVideoID(vid, for: cachedItem)
                    }
                }
                activeCacheVideoID = nil
                cachingOverlayTitle = nil
                let shouldTakeOverPlayback = awaitingAutoOpenPlayer
                    || (settings.autoOpenPlayerAfterCache && !mediaManager.isPlaying)
                if shouldTakeOverPlayback {
                    awaitingAutoOpenPlayer = false
                    offlineReadyItem = nil
                    browser.pausePageMedia()
                    isAddressFieldFocused = false
                    UIApplication.shared.dismissKeyboard()
                    if songIDService.isBlockedPendingAI(cachedItem) {
                        songIDService.prioritize(cachedItem)
                    }
                    if mediaManager.play(cachedItem) {
                        openPlayerSheet()
                    }
                } else {
                    awaitingAutoOpenPlayer = false
                    offlineReadyItem = cachedItem
                }
            }
            .onChange(of: isDownloadPipelineActive) { _, active in
                guard !active else { return }
                if cachingOverlayTitle != nil {
                    cachingOverlayTitle = nil
                }
                if awaitingAutoOpenPlayer {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        if !isDownloadPipelineActive {
                            awaitingAutoOpenPlayer = false
                        }
                    }
                }
            }
            .onChange(of: isResolvingYouTubeCache) { _, resolving in
                downloader.setResolvingBrowserStream(resolving)
            }
            .onChange(of: downloader.lastFailedCacheEvent) { _, event in
                guard let event else { return }
                if let failedURL = event.sourceURL?.absoluteString {
                    autoCachedURLs.remove(failedURL)
                }
                if downloader.activeDownloads.isEmpty && !downloader.isResolvingFallback {
                    let wasAwaitingPlay = awaitingAutoOpenPlayer
                    let failedVideoID = activeCacheVideoID ?? currentYouTubeVideoID
                    if let failedVideoID {
                        startedYouTubeCacheIDs.remove(failedVideoID)
                    }
                    isResolvingYouTubeCache = false
                    cachingOverlayTitle = nil
                    awaitingAutoOpenPlayer = false
                    activeCacheVideoID = nil
                    if wasAwaitingPlay,
                       let failedVideoID,
                       !autoStreamedYouTubeIDs.contains(failedVideoID),
                       let liveHLS = browser.detectedStreams.first(where: {
                           $0.isHLS && YouTubeStreamResolver.isStreamURLUnexpired($0.url)
                       }) {
                        autoStreamedYouTubeIDs.insert(failedVideoID)
                        mediaManager.errorMessage = nil
                        downloadStatus = "Streaming live (offline cache unavailable)"
                        browser.pausePageMedia()
                        streamDetectedMedia(liveHLS)
                    } else if shouldInterceptYouTubePlayback {
                        browser.pausePageMedia()
                    } else {
                        browser.resumePageMediaControl()
                    }
                }
            }
            .task(id: offlineReadyItem?.id) {
                guard offlineReadyItem != nil else { return }
                try? await Task.sleep(for: .seconds(8.0))
                if !Task.isCancelled {
                    offlineReadyItem = nil
                }
            }
            .task(id: downloadStatus) {
                guard downloadStatus != nil, !isDownloading else { return }
                try? await Task.sleep(for: .seconds(3.5))
                if !Task.isCancelled && !isDownloading {
                    downloadStatus = nil
                }
            }
            .navigationTitle(browserStore.activeTab.isPrivate ? "Private Tab" : (browser.pageTitle.isEmpty ? "Browser" : browser.pageTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    if isModal {
                        Button("Done") { dismiss() }
                    }

                    Button {
                        browser.goBack()
                    } label: {
                        Image(systemName: "chevron.backward")
                    }
                    .disabled(!browser.canGoBack)

                    Button {
                        browser.goForward()
                    } label: {
                        Image(systemName: "chevron.forward")
                    }
                    .disabled(!browser.canGoForward)
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        if browser.detectedStreams.count > 1 {
                            showingStreamsSheet = true
                        } else if let latest = browser.detectedMedia {
                            handleDetectedMedia(latest, autoMode: false)
                        } else {
                            let target = targetDownloadURL
                            Task { await downloadFile(from: target) }
                        }
                    } label: {
                        if isDownloading {
                            ProgressView()
                        } else {
                            Image(systemName: browser.detectedStreams.isEmpty ? "arrow.down.circle" : "arrow.down.circle.fill")
                                .foregroundStyle(browser.detectedStreams.isEmpty ? .primary : Color.accentColor)
                        }
                    }

                    Button {
                        let current = browser.currentURL?.absoluteString ?? activeURL.absoluteString
                        browserStore.toggleBookmark(title: browser.pageTitle, urlString: current)
                    } label: {
                        let current = browser.currentURL?.absoluteString ?? activeURL.absoluteString
                        Image(systemName: browserStore.isBookmarked(current) ? "bookmark.fill" : "bookmark")
                    }

                    Button {
                        showingTabsSheet = true
                    } label: {
                        Image(systemName: "square.on.square")
                    }

                    Menu {
                        Button {
                            browser.reloadOrStop()
                        } label: {
                            Label(browser.isLoading ? "Stop" : "Reload",
                                  systemImage: browser.isLoading ? "xmark" : "arrow.clockwise")
                        }

                        Button {
                            showingBookmarksSheet = true
                        } label: {
                            Label("Bookmarks & History", systemImage: "book")
                        }

                        if !browser.detectedStreams.isEmpty {
                            Button {
                                showingStreamsSheet = true
                            } label: {
                                Label("Detected Media (\(browser.detectedStreams.count))", systemImage: "waveform.path.ecg")
                            }
                        }

                        Divider()

                        Button {
                            settings.adBlockEnabled.toggle()
                            mediaManager.statusMessage = settings.adBlockEnabled
                                ? "Ad & popup blocker enabled"
                                : "Ad & popup blocker paused"
                        } label: {
                            Label(
                                settings.adBlockEnabled ? "Ad-Block: On" : "Ad-Block: Off",
                                systemImage: settings.adBlockEnabled ? "shield.checkered" : "shield.slash"
                            )
                        }

                        Button {
                            settings.webDarkModeEnabled.toggle()
                        } label: {
                            Label(
                                settings.webDarkModeEnabled ? "Web Dark Mode: On" : "Web Dark Mode: Off",
                                systemImage: settings.webDarkModeEnabled ? "moon.fill" : "moon"
                            )
                        }

                        Button {
                            settings.inlineVideoPlayback.toggle()
                            mediaManager.statusMessage = settings.inlineVideoPlayback
                                ? "Inline video player enabled"
                                : "Inline video player disabled"
                        } label: {
                            Label(
                                settings.inlineVideoPlayback ? "Inline Player: On" : "Inline Player: Off",
                                systemImage: "play.rectangle"
                            )
                        }

                        Menu {
                            ForEach(CacheAudioOnlyMode.allCases) { mode in
                                Button {
                                    settings.cacheAudioOnlyMode = mode
                                } label: {
                                    Label(
                                        mode.label,
                                        systemImage: settings.cacheAudioOnlyMode == mode ? "checkmark" : "waveform"
                                    )
                                }
                            }
                        } label: {
                            Label("Cache Audio Only: \(settings.cacheAudioOnlyMode.label)", systemImage: "waveform")
                        }

                        Menu {
                            Button {
                                settings.autoAddDownloadsToPlaylist = true
                                settings.targetDownloadPlaylistIDString = ""
                            } label: {
                                Label(
                                    "Auto (\"Last Played\")",
                                    systemImage: (settings.autoAddDownloadsToPlaylist && settings.targetDownloadPlaylistIDString.isEmpty) ? "checkmark" : "arrow.down.circle"
                                )
                            }

                            ForEach(mediaManager.playlists) { pl in
                                Button {
                                    settings.autoAddDownloadsToPlaylist = true
                                    settings.targetDownloadPlaylistIDString = pl.id.uuidString
                                } label: {
                                    Label(
                                        pl.name,
                                        systemImage: (settings.autoAddDownloadsToPlaylist && settings.targetDownloadPlaylistID == pl.id) ? "checkmark" : "music.note.list"
                                    )
                                }
                            }

                            Divider()

                            Button {
                                settings.autoAddDownloadsToPlaylist = false
                            } label: {
                                Label(
                                    "Don't Add to Playlist",
                                    systemImage: !settings.autoAddDownloadsToPlaylist ? "checkmark" : "xmark.circle"
                                )
                            }
                        } label: {
                            Label("Save Downloads to Playlist", systemImage: "text.badge.plus")
                        }

                        Divider()

                        Button {
                            extractAndSavePageImages(openInReader: true)
                        } label: {
                            Label("Read Page in Manga Reader", systemImage: "book.pages")
                        }

                        Button {
                            extractAndSavePageImages(openInReader: false)
                        } label: {
                            Label("Download Images", systemImage: "photo.stack")
                        }

                        Button {
                            let target = targetDownloadURL
                            Task { await downloadFile(from: target) }
                        } label: {
                            Label("Save Page / Media Link", systemImage: "arrow.down.circle")
                        }
                        .disabled(isDownloading)

                        Button {
                            if let pasted = UIPasteboard.general.string,
                               let pastedURL = resolvedURL(from: pasted) {
                                urlString = pastedURL.absoluteString
                                activeURL = pastedURL
                                Task { await downloadFile(from: pastedURL) }
                            } else {
                                mediaManager.errorMessage = "No valid URL found on your clipboard."
                            }
                        } label: {
                            Label("Paste & Save URL", systemImage: "doc.on.clipboard")
                        }

                        Button {
                            UIApplication.shared.open(browser.currentURL ?? activeURL)
                        } label: {
                            Label("Open in Safari", systemImage: "safari")
                        }
                    } label: {
                        Image(systemName: settings.adBlockEnabled ? "shield.checkered" : "ellipsis.circle")
                            .foregroundStyle(settings.adBlockEnabled ? Color.accentColor : .primary)
                    }
                }
            }
            .applyAppTheme()
            .fullScreenCover(item: $browserMangaReaderTarget) { target in
                ImageReaderView(target: target)
            }
            .confirmationDialog(
                "\(pendingMediaPrompt?.kindLabel ?? "Media") Detected",
                isPresented: Binding(
                    get: { pendingMediaPrompt != nil },
                    set: { if !$0 { pendingMediaPrompt = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let media = pendingMediaPrompt {
                    Button(media.isHLS ? "Select Video Quality" : "Cache Offline") {
                        pendingMediaPrompt = nil
                        handleDetectedMedia(media, autoMode: false)
                    }
                    if !media.isAudio,
                       let audioTrack = browser.detectedStreams.first(where: { $0.isAudio }) {
                        Button("Cache Audio Only (.m4a)") {
                            pendingMediaPrompt = nil
                            handleDetectedMedia(audioTrack, autoMode: false)
                        }
                    }
                    Button("Stream Online (Cached)") {
                        pendingMediaPrompt = nil
                        streamDetectedMedia(media)
                    }
                    Button("Always Auto-Cache") {
                        settings.setAutoCacheDetectedMedia(true)
                        pendingMediaPrompt = nil
                        handleDetectedMedia(media, autoMode: true)
                    }
                    if let host = browser.currentURL?.host ?? media.url.host {
                        Button("Don't Remind for \(host)") {
                            settings.suppressCachingPrompts(forHost: host)
                            pendingMediaPrompt = nil
                        }
                    }
                }
                Button("Ignore", role: .cancel) {
                    pendingMediaPrompt = nil
                }
            } message: {
                let durText = pendingMediaPrompt?.formattedDuration.map { " (\($0))" } ?? ""
                Text("\(pendingMediaPrompt?.title ?? pendingMediaPrompt?.url.lastPathComponent ?? "")\(durText)\n\(pendingMediaPrompt?.url.absoluteString ?? "")")
            }
            .sheet(isPresented: $showingStreamsSheet) {
                NavigationStack {
                    List(browser.detectedStreams) { stream in
                        HStack(spacing: 12) {
                            Image(systemName: stream.isAudio ? "music.note" : "film")
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(stream.kindLabel)
                                        .font(.subheadline.weight(.semibold))
                                    Text(stream.fileExtensionHint)
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                                    if let dur = stream.formattedDuration {
                                        Text(dur)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                if let title = stream.title, !title.isEmpty {
                                    Text(title)
                                        .font(.caption)
                                        .lineLimit(1)
                                }
                                Text(stream.url.absoluteString)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                            if stream.url.scheme?.lowercased() != "blob" {
                                Button {
                                    showingStreamsSheet = false
                                    streamDetectedMedia(stream)
                                } label: {
                                    Image(systemName: "play.circle")
                                        .font(.title3)
                                }
                                .buttonStyle(.borderless)
                            }
                            Button {
                                showingStreamsSheet = false
                                handleDetectedMedia(stream, autoMode: false)
                            } label: {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.title3)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .navigationTitle("Detected Streams")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { showingStreamsSheet = false }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(item: $hlsQualityRequest) { media in
                NavigationStack {
                    List {
                        if loadingVariants {
                            HStack(spacing: 12) {
                                ProgressView()
                                Text("Loading stream qualities...")
                            }
                        } else {
                            ForEach(hlsVariants) { variant in
                                Button {
                                    hlsQualityRequest = nil
                                    Task {
                                        let headers = await resolvedHeaders(for: media)
                                        downloader.startHLSDownload(
                                            from: media.url,
                                            selectedVariantURL: variant.variantURL,
                                            title: media.title ?? browser.pageTitle,
                                            artist: media.author,
                                            minimumBitrate: variant.peakBitrate > 0 ? variant.peakBitrate : nil,
                                            headers: headers,
                                            maxDurationMinutes: settings.maxCacheDurationMinutes,
                                            audioOnly: media.isAudio
                                        )
                                    }
                                } label: {
                                    HStack {
                                        Text(variant.label)
                                        Spacer()
                                        Image(systemName: "arrow.down.circle")
                                    }
                                }
                            }
                        }
                    }
                    .navigationTitle("Select Quality")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { hlsQualityRequest = nil }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
            .sheet(isPresented: $showingTabsSheet) {
                BrowserTabsSheet(
                    onSelectTab: { tabID in
                        browserStore.activeTabID = tabID
                        showingTabsSheet = false
                    },
                    onAddTab: { isPrivate in
                        browserStore.addTab(isPrivate: isPrivate)
                        showingTabsSheet = false
                    }
                )
            }
            .sheet(isPresented: $showingBookmarksSheet) {
                BookmarksAndHistorySheet { selectedURLString in
                    showingBookmarksSheet = false
                    if let resolved = resolvedURL(from: selectedURLString) {
                        urlString = resolved.absoluteString
                        activeURL = resolved
                        browser.load(resolved)
                    }
                }
            }
            .sheet(isPresented: $showingPlaylistImportSheet) {
                ImportPlaylistSheetView(initialURL: playlistImportSheetURL)
            }
            .sheet(isPresented: $showLocalPlayerSheet) {
                NowPlayingView()
            }
        }
        .sheet(isPresented: $showQueueSheet, onDismiss: {
            if pendingOpenPlayerAfterQueueDismiss {
                pendingOpenPlayerAfterQueueDismiss = false
                openPlayerSheet()
            }
        }) {
            UserQueueSheetView(onOpenPlayer: {
                pendingOpenPlayerAfterQueueDismiss = true
                showQueueSheet = false
            })
        }
        .actionFeedbackHUD()
    }

    private func syncTabState(forceReload: Bool = false) {
        let tab = browserStore.activeTab
        loadedTabID = tab.id
        promptedURLsThisPage.removeAll()
        autoStreamedYouTubeIDs.removeAll()
        activeYouTubeResolveTask?.cancel()
        activeYouTubeResolveTask = nil
        activeYouTubeWatchdogTask?.cancel()
        activeYouTubeWatchdogTask = nil
        activeYouTubeResolveToken = nil
        currentYouTubeVideoID = nil
        inFlightYouTubeResolveID = nil
        isResolvingYouTubeCache = false
        cachingOverlayTitle = nil
        awaitingAutoOpenPlayer = false
        activeCacheVideoID = nil
        urlString = tab.urlString
        if let parsed = resolvedURL(from: tab.urlString) {
            let safeURL: URL
            if YouTubeStreamResolver.isYouTubeURL(parsed),
               YouTubeStreamResolver.extractVideoID(from: parsed) != nil,
               let ytHome = URL(string: "https://m.youtube.com") {
                safeURL = ytHome
                urlString = ytHome.absoluteString
                browserStore.updateActiveTab(urlString: ytHome.absoluteString, title: "YouTube")
            } else {
                safeURL = parsed
            }
            if activeURL == safeURL {
                if forceReload {
                    browser.load(safeURL)
                }
            } else {
                activeURL = safeURL
            }
        }
    }

    private func cachingOverlayView(title: String) -> some View {
        let currentDownload = downloader.activeDownloads.first
        return VStack(spacing: 14) {
            HStack(spacing: 12) {
                ProgressView()
                    .tint(.orange)
                    .controlSize(.large)
                VStack(alignment: .leading, spacing: 3) {
                    Text(
                        currentDownload != nil
                        ? "Caching Video..."
                        : (downloader.isFinalizingDownload ? "Finishing Cache..." : (resolvingStepLabel ?? "Fetching Video Stream..."))
                    )
                    .font(.subheadline.weight(.semibold))
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }

            if let dl = currentDownload {
                VStack(spacing: 6) {
                    ProgressView(value: dl.progress)
                        .progressViewStyle(.linear)
                        .tint(.orange)
                    HStack {
                        Text(dl.isHLS ? "Downloading & muxing HD stream" : "Caching offline media")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int(dl.progress * 100))%")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("Opening in player when ready")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .destructive) {
                    cancelBrowserCaching(resumeWebPlayback: false)
                }
                .font(.caption.weight(.medium))
                .buttonStyle(.bordered)
            }
        }
        .padding(16)
        .frame(maxWidth: 340)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.28), radius: 18, y: 6)
        .padding(.horizontal, 20)
    }

    private func offlineReadyBanner(_ item: MediaItem) -> some View {
        let isAnalyzingInBg = songIDService.isBlockedPendingAI(item)
        let bgStep = songIDService.analysisStatusText(for: item)
        return Button {
            if isAnalyzingInBg {
                songIDService.prioritize(item)
            }
            offlineReadyItem = nil
            isAddressFieldFocused = false
            UIApplication.shared.dismissKeyboard()
            if mediaManager.play(item) {
                openPlayerSheet()
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 1) {
                    Text("👉 Tap to playback offline!")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.primary)
                    Text(isAnalyzingInBg ? (bgStep ?? "Syncing song info & lyrics in background...") : item.displayTitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text("Play")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.green, in: Capsule())
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.green.opacity(0.14))
        }
        .buttonStyle(.plain)
    }

    private func statusBanner(_ status: String) -> some View {
        HStack(spacing: 8) {
            if isDownloading {
                ProgressView()
                    .controlSize(.small)
            }
            Text(status)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            Spacer()
            Button {
                downloadStatus = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(Color.accentColor.opacity(0.14))
    }

    private var activeDownloadsStrip: some View {
        VStack(spacing: 4) {
            ForEach(downloader.activeDownloads) { dl in
                HStack(spacing: 8) {
                    ProgressView(value: dl.progress)
                        .progressViewStyle(.linear)
                    Text("\(dl.title) \(Int(dl.progress * 100))%")
                        .font(.caption2.monospacedDigit())
                        .lineLimit(1)
                    Button {
                        downloader.cancelDownload(id: dl.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground))
    }

    private func detectedYouTubePlaylistBanner(_ parsed: ParsedExternalPlaylistURL) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "music.note.list")
                .foregroundStyle(.red)

            Picker("Format", selection: $playlistBannerFormat) {
                Text("Audio").tag(PlaylistImportPreferredFormat.audioOnly)
                Text("Video").tag(PlaylistImportPreferredFormat.videoWithAudio)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 130)

            Spacer()

            Button(playlistBannerFormat == .audioOnly ? "Download All Songs" : "Download All Videos") {
                enqueueCurrentBrowserPlaylist(parsed: parsed, format: playlistBannerFormat)
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.red.opacity(0.10))
    }

    private func activePlaylistJobBanner(_ job: PlaylistImportJob) -> some View {
        HStack(spacing: 8) {
            ProgressView(value: job.progressFraction)
                .progressViewStyle(.circular)
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(job.playlistName) (\(job.processedCount)/\(job.totalCount))")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(job.isPaused ? "Paused in background queue" : "Caching playlist videos in background...")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(job.isPaused ? "Resume" : "Pause") {
                if job.isPaused {
                    playlistImportManager.resumeJob(id: job.id)
                } else {
                    playlistImportManager.pauseJob(id: job.id)
                }
            }
            .font(.caption2.weight(.semibold))
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground))
    }

    private func enqueueCurrentBrowserPlaylist(
        parsed: ParsedExternalPlaylistURL,
        format: PlaylistImportPreferredFormat
    ) {
        let currentPageURL = browser.currentURL?.absoluteString ?? parsed.originalURL?.absoluteString ?? ""
        guard !currentPageURL.isEmpty else { return }

        Task { @MainActor in
            var capturedInitialJSON: [String: Any]?
            if let webView = browser.webView,
               let rawJSON = try? await webView.evaluateJavaScript(
                   "(window.ytInitialData && typeof window.ytInitialData === 'object') ? JSON.stringify(window.ytInitialData) : ''"
               ) as? String,
               !rawJSON.isEmpty,
               (rawJSON.contains("playlistVideoRenderer")
                || rawJSON.contains("playlistPanelVideoRenderer")
                || rawJSON.contains("musicResponsiveListItemRenderer")
                || rawJSON.contains("lockupViewModel")),
               let data = rawJSON.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                capturedInitialJSON = dict
            }

            let rawTitle = browser.pageTitle
                .replacingOccurrences(of: " - YouTube Music", with: "")
                .replacingOccurrences(of: " - YouTube", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isGenericTitle = rawTitle.isEmpty || rawTitle == "YouTube" || rawTitle == "YouTube Music"
            let playlistName = isGenericTitle ? "YouTube Playlist" : rawTitle
            let created = mediaManager.createPlaylist(name: playlistName)
            guard let targetPlaylistID = created?.id ?? mediaManager.playlists.first?.id else { return }

            playlistImportManager.enqueueURLImport(
                sourceURLString: currentPageURL,
                playlistName: created?.name ?? playlistName,
                targetPlaylistID: targetPlaylistID,
                preferredFormat: format,
                alwaysUseBrowserResolver: false,
                respectMaxDurationLimit: false,
                initialInitialDataJSON: capturedInitialJSON,
                listIDForInitialData: parsed.playlistID,
                skipDiscoveryIfComplete: false
            )
            downloadStatus = "Background caching started for \"\(created?.name ?? playlistName)\""
        }
    }

    private var addressBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Menu {
                    Picker("Search Engine", selection: Bindable(settings).searchEngine) {
                        ForEach(SearchEngineOption.allCases) { engine in
                            Label(engine.rawValue, systemImage: engine.systemIcon).tag(engine)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: browserStore.activeTab.isPrivate ? "eye.slash.fill" : settings.searchEngine.systemIcon)
                            .font(.caption2.weight(.bold))
                        Text(settings.searchEngine.shortBadge)
                            .font(.caption2.weight(.heavy))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        (browserStore.activeTab.isPrivate ? Color.purple : (settings.searchEngine == .youtube ? Color.red : Color.accentColor)).opacity(0.16),
                        in: Capsule()
                    )
                    .foregroundStyle(
                        browserStore.activeTab.isPrivate
                            ? Color.purple
                            : (settings.searchEngine == .youtube ? Color.red : Color.accentColor)
                    )
                }

                TextField("Search \(settings.searchEngine.rawValue) or enter web address", text: $urlString)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused($isAddressFieldFocused)
                    .onSubmit(navigateToInput)

                if !urlString.isEmpty && isAddressFieldFocused {
                    Button {
                        urlString = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            Button("Go", action: navigateToInput)
                .font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var targetDownloadURL: URL {
        if isAddressFieldFocused, let typed = resolvedURL(from: urlString) {
            return typed
        }
        return browser.currentURL ?? activeURL
    }

    private func navigateToInput() {
        isAddressFieldFocused = false
        guard let validURL = resolvedURL(from: urlString) else {
            mediaManager.errorMessage = "Please enter a valid website address."
            return
        }
        urlString = validURL.absoluteString
        promptedURLsThisPage.removeAll()
        if activeURL == validURL {
            browser.load(validURL)
        } else {
            activeURL = validURL
        }
    }

    private func resolvedURL(from rawInput: String) -> URL? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return URL(string: trimmed)
        }

        if trimmed.contains("."), !trimmed.contains(" ") {
            return URL(string: "https://\(trimmed)")
        }

        return settings.searchEngine.searchURL(for: trimmed)
    }

    private func buildRequestHeaders(
        for url: URL,
        referer: String?,
        cookieTimeoutSeconds: Double = 0.8
    ) async -> [String: String] {
        var headers: [String: String] = [
            "User-Agent": WebMediaDownloader.browserUserAgent
        ]
        if let referer, !referer.isEmpty {
            headers["Referer"] = referer
            if let refURL = URL(string: referer), let scheme = refURL.scheme, let host = refURL.host {
                headers["Origin"] = "\(scheme)://\(host)"
            }
        }
        if let store = browser.webView?.configuration.websiteDataStore.httpCookieStore {
            let host = url.host?.lowercased() ?? ""
            let gate = ResumeOnceGate()
            let cookieHeader: String? = await withCheckedContinuation { continuation in
                Task { @MainActor in
                    let cookies = await store.allCookies()
                    let matching = cookies.filter { cookie in
                        let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                        return host == domain || host.hasSuffix("." + domain)
                    }
                    let joined = matching.isEmpty ? nil : matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                    if gate.claim() {
                        continuation.resume(returning: joined)
                    }
                }
                Task { @MainActor in
                    let ns = UInt64(max(0.2, cookieTimeoutSeconds) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: ns)
                    if gate.claim() {
                        continuation.resume(returning: nil)
                    }
                }
            }
            if let cookieHeader, !cookieHeader.isEmpty {
                headers["Cookie"] = cookieHeader
            }
        }
        return headers
    }

    private func handleIncomingDetectedMedia(_ media: DetectedBrowserMedia) {
        let key = media.url.absoluteString
        let currentHost = browser.currentURL?.host ?? media.url.host
        let isYouTubePage = browser.currentURL.map { YouTubeStreamResolver.isYouTubeURL($0) } ?? false

        // YouTube must never auto-cache from passive feed/preview <video> elements until user clicks a specific video.
        if isYouTubePage {
            return
        }

        if settings.autoCacheDetectedMedia || (media.isActivelyPlaying && !mediaManager.hasActiveOrInterruptedPlayback) {
            guard !autoCachedURLs.contains(key) else { return }
            if let dur = media.durationSeconds, dur > 0, dur < 3, !media.isActivelyPlaying {
                return
            }
            if !mediaManager.hasActiveOrInterruptedPlayback && (media.isActivelyPlaying || settings.autoOpenPlayerAfterCache) {
                awaitingAutoOpenPlayer = settings.autoOpenPlayerAfterCache || media.isActivelyPlaying
                cachingOverlayTitle = media.title ?? (browser.pageTitle.isEmpty ? "Caching Video..." : browser.pageTitle)
                if media.isActivelyPlaying {
                    browser.pausePageMedia()
                }
            } else if media.isActivelyPlaying {
                browser.pausePageMedia()
            }
            autoCachedURLs.insert(key)
            handleDetectedMedia(media, autoMode: true)
            return
        }

        if settings.askBeforeCaching,
           !settings.isPromptSuppressed(forHost: currentHost),
           pendingMediaPrompt == nil,
           !promptedURLsThisPage.contains(key) {
            if let dur = media.durationSeconds, dur > 0, dur < 3, !media.isActivelyPlaying {
                return
            }
            promptedURLsThisPage.insert(key)
            pendingMediaPrompt = media
        }
    }

    private func extractAndSavePageImages(openInReader: Bool = false) {
        guard let webView = browser.webView else { return }
        let script = """
        Array.from(document.images || [])
          .filter(img => (img.naturalWidth || 0) >= 80 && (img.naturalHeight || 0) >= 80)
          .map(img => img.currentSrc || img.src)
          .filter(u => /^https?:\\/\\//i.test(u));
        """
        let pageTitle = browser.pageTitle.isEmpty ? (browser.currentURL?.host ?? "Web Images") : browser.pageTitle
        let referer = browser.currentURL?.absoluteString

        webView.evaluateJavaScript(script) { result, _ in
            let rawStrings = (result as? [String]) ?? []
            var seen = Set<String>()
            let urls = rawStrings.compactMap { s -> URL? in
                guard seen.insert(s).inserted else { return nil }
                return URL(string: s)
            }
            Task { @MainActor in
                let savedFiles = await mediaManager.saveImagesFromWeb(urls, folderName: pageTitle, referer: referer)
                if openInReader && !savedFiles.isEmpty {
                    browserMangaReaderTarget = ImageReaderTarget(
                        title: pageTitle,
                        files: savedFiles,
                        initialIndex: 0
                    )
                }
            }
        }
    }

    private func captureBlobFromWebView(blobURLString: String, title: String?) {
        guard let webView = browser.webView else {
            cachingOverlayTitle = nil
            awaitingAutoOpenPlayer = false
            return
        }
        let escaped = blobURLString.replacingOccurrences(of: "'", with: "\\'")
        let js = """
        (function() {
            var b = window.__mpBlobMap && window.__mpBlobMap.get('\(escaped)');
            if (!b || b.size > 33554432) {
                try { window.webkit.messageHandlers.blobCaptured.postMessage({ failed: true }); } catch (e) {}
                return;
            }
            var r = new FileReader();
            r.onloadend = function() {
                try {
                    var res = r.result || '';
                    var comma = res.indexOf(',');
                    if (comma !== -1) {
                        window.webkit.messageHandlers.blobCaptured.postMessage({
                            data: res.slice(comma + 1),
                            name: document.title || 'WebMedia',
                            mime: b.type || 'video/mp4'
                        });
                    } else {
                        window.webkit.messageHandlers.blobCaptured.postMessage({ failed: true });
                    }
                } catch (e) {
                    try { window.webkit.messageHandlers.blobCaptured.postMessage({ failed: true }); } catch (err) {}
                }
            };
            r.onerror = function() {
                try { window.webkit.messageHandlers.blobCaptured.postMessage({ failed: true }); } catch (e) {}
            };
            r.readAsDataURL(b);
        })();
        """
        _ = title
        webView.evaluateJavaScript(js)
    }

    private func clearActiveYouTubeWatchSession() {
        activeYouTubeResolveTask?.cancel()
        activeYouTubeResolveTask = nil
        activeYouTubeResolveToken = nil
        currentYouTubeVideoID = nil
        inFlightYouTubeResolveID = nil
        isResolvingYouTubeCache = false
        resolvingStepLabel = nil
        cachingOverlayTitle = nil
        awaitingAutoOpenPlayer = false
        activeCacheVideoID = nil
        promptedURLsThisPage.removeAll()
        browser.clearDetectedStreams()
        browser.resumePageMediaControl()
    }

    private func cancelBrowserCaching(resumeWebPlayback: Bool) {
        let targetVideoID = activeCacheVideoID ?? currentYouTubeVideoID
        activeYouTubeResolveTask?.cancel()
        activeYouTubeResolveTask = nil
        activeYouTubeResolveToken = nil
        if playlistImportManager.primaryActiveJob == nil {
            BrowserYouTubeResolver.shared.cancelPendingOperations()
        }
        let overlayTitle = cachingOverlayTitle?.lowercased()
        let hasBackgroundImport = playlistImportManager.primaryActiveJob != nil
        for dl in downloader.activeDownloads {
            if hasBackgroundImport, let overlayTitle, !overlayTitle.isEmpty {
                if dl.title.lowercased() == overlayTitle {
                    downloader.cancelDownload(id: dl.id)
                }
            } else {
                downloader.cancelDownload(id: dl.id)
            }
        }
        isResolvingYouTubeCache = false
        resolvingStepLabel = nil
        cachingOverlayTitle = nil
        awaitingAutoOpenPlayer = false
        activeCacheVideoID = nil
        inFlightYouTubeResolveID = nil
        if resumeWebPlayback {
            browser.resumePageMediaControl(startPlayback: true, allowVideoID: targetVideoID)
        } else {
            if let targetVideoID {
                startedYouTubeCacheIDs.remove(targetVideoID)
                autoStreamedYouTubeIDs.remove(targetVideoID)
            }
            if shouldInterceptYouTubePlayback {
                browser.pausePageMedia()
            } else {
                browser.resumePageMediaControl(startPlayback: false)
            }
        }
    }

    private func handleYouTubePlayRequest(videoID: String, url: URL, visitorData: String?, hintTitle: String? = nil) {
        if let visitorData, !visitorData.isEmpty {
            latestYouTubeVisitorData = visitorData
        }
        browser.pausePageMedia()

        if let cachedID = cachedMediaByYouTubeID[videoID] ?? mediaManager.existingMediaItem(forVideoID: videoID)?.id,
           let existingItem = mediaManager.items.first(where: { $0.id == cachedID }) {
            activeYouTubeResolveTask?.cancel()
            activeYouTubeResolveTask = nil
            activeYouTubeResolveToken = nil
            inFlightYouTubeResolveID = nil
            isResolvingYouTubeCache = false
            awaitingAutoOpenPlayer = false
            offlineReadyItem = existingItem
            if songIDService.isBlockedPendingAI(existingItem) {
                songIDService.prioritize(existingItem)
            }
            cachingOverlayTitle = nil
            isAddressFieldFocused = false
            UIApplication.shared.dismissKeyboard()
            if mediaManager.play(existingItem) {
                openPlayerSheet()
            }
            return
        }

        // If already downloading or actively resolving this exact clicked video, keep the overlay active.
        if activeCacheVideoID == videoID && (!downloader.activeDownloads.isEmpty || downloader.isResolvingFallback) {
            isResolvingYouTubeCache = false
            awaitingAutoOpenPlayer = true
            if cachingOverlayTitle == nil {
                cachingOverlayTitle = hintTitle ?? (browser.pageTitle.isEmpty ? "Caching video..." : browser.pageTitle)
            }
            return
        }
        if activeCacheVideoID == videoID,
           activeYouTubeResolveToken != nil,
           activeYouTubeResolveTask != nil,
           inFlightYouTubeResolveID == videoID {
            isResolvingYouTubeCache = true
            awaitingAutoOpenPlayer = true
            if cachingOverlayTitle == nil {
                cachingOverlayTitle = hintTitle ?? (browser.pageTitle.isEmpty ? "Loading video..." : browser.pageTitle)
            }
            return
        }

        activeYouTubeResolveTask?.cancel()
        activeYouTubeResolveTask = nil
        activeYouTubeWatchdogTask?.cancel()
        activeYouTubeWatchdogTask = nil
        startedYouTubeCacheIDs.remove(videoID)
        autoStreamedYouTubeIDs.remove(videoID)
        if currentYouTubeVideoID != videoID {
            browser.clearDetectedStreams()
            promptedURLsThisPage.removeAll()
        }
        currentYouTubeVideoID = videoID
        activeCacheVideoID = videoID
        inFlightYouTubeResolveID = videoID

        let resolveToken = UUID()
        activeYouTubeResolveToken = resolveToken
        isResolvingYouTubeCache = true
        resolvingStepLabel = "Fetching Video Stream..."
        awaitingAutoOpenPlayer = true
        cachingOverlayTitle = hintTitle ?? (browser.pageTitle.isEmpty ? "Loading Video..." : browser.pageTitle)

        let watchdogTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 65_000_000_000)
            guard !Task.isCancelled, activeYouTubeResolveToken == resolveToken else { return }
            activeYouTubeResolveTask?.cancel()
            activeYouTubeResolveTask = nil
            activeYouTubeWatchdogTask = nil
            activeYouTubeResolveToken = nil
            if inFlightYouTubeResolveID == videoID {
                inFlightYouTubeResolveID = nil
            }
            isResolvingYouTubeCache = false
            resolvingStepLabel = nil
            cachingOverlayTitle = nil
            awaitingAutoOpenPlayer = false
            activeCacheVideoID = nil
            if shouldInterceptYouTubePlayback {
                browser.pausePageMedia()
            } else {
                browser.resumePageMediaControl()
            }
            let msg = "Timed out fetching video stream. Tap again to retry."
            downloadStatus = msg
            mediaManager.errorMessage = msg
        }
        activeYouTubeWatchdogTask = watchdogTask

        activeYouTubeResolveTask = Task {
            var handedOffToCache = false
            defer {
                watchdogTask.cancel()
                if activeYouTubeResolveToken == resolveToken {
                    if inFlightYouTubeResolveID == videoID {
                        inFlightYouTubeResolveID = nil
                    }
                    activeYouTubeResolveTask = nil
                    isResolvingYouTubeCache = false
                    resolvingStepLabel = nil
                    activeYouTubeResolveToken = nil
                    if !handedOffToCache && !isDownloadPipelineActive {
                        cachingOverlayTitle = nil
                        awaitingAutoOpenPlayer = false
                        if activeCacheVideoID == videoID {
                            activeCacheVideoID = nil
                        }
                    }
                }
            }

            let preResolvedFromPage: YouTubeResolvedResult? = {
                guard currentYouTubeVideoID == videoID else { return nil }
                let qualified = browser.detectedStreams.filter { stream in
                    stream.qualityLabel != nil
                        && YouTubeStreamResolver.isStreamURLUnexpired(stream.url)
                        && (stream.pairedAudioURL.map { YouTubeStreamResolver.isStreamURLUnexpired($0) } ?? true)
                }
                guard !qualified.isEmpty else { return nil }
                let firstTitle = qualified.compactMap(\.title).first(where: { !$0.isEmpty })
                    ?? hintTitle
                    ?? (browser.pageTitle.isEmpty ? "YouTube Video" : browser.pageTitle)
                let firstAuthor = qualified.compactMap(\.author).first
                let firstDur = qualified.compactMap(\.durationSeconds).first(where: { $0.isFinite && $0 > 0 })
                return YouTubeResolvedResult(
                    videoID: videoID,
                    title: firstTitle,
                    author: firstAuthor,
                    durationSeconds: firstDur,
                    streams: qualified,
                    errorReason: nil
                )
            }()

            var resolved: YouTubeResolvedResult?
            if let preResolvedFromPage {
                resolved = preResolvedFromPage
            } else {
                let cachedCookies: String?
                if let memCookies = BrowserYouTubeResolver.cachedYouTubeCookieHeader(), !memCookies.isEmpty {
                    cachedCookies = memCookies
                } else {
                    cachedCookies = await BrowserYouTubeResolver.youtubeCookieHeader(forceRefresh: true, timeoutSeconds: 0.4)
                }
                resolved = await YouTubeStreamResolver.resolveStreams(
                    for: url,
                    cookiesHeader: cachedCookies,
                    referer: url.absoluteString,
                    visitorData: latestYouTubeVisitorData,
                    interactiveFast: false
                )
            }

            if !Task.isCancelled,
               activeYouTubeResolveToken == resolveToken,
               (resolved == nil || resolved?.streams.isEmpty == true) {
                resolvingStepLabel = "Trying in-app resolver..."
                if let browserResolved = await BrowserYouTubeResolver.shared.resolveStreamsInBrowser(
                    videoID: videoID,
                    priorityLockTimeout: 3.0,
                    highPriority: true
                ) {
                    if !browserResolved.result.streams.isEmpty {
                        resolved = browserResolved.result
                    } else if resolved == nil || resolved?.title == "YouTube Video" {
                        let mergedTitle = (browserResolved.result.title != "YouTube Video")
                            ? browserResolved.result.title
                            : (resolved?.title ?? "YouTube Video")
                        resolved = YouTubeResolvedResult(
                            videoID: videoID,
                            title: mergedTitle,
                            author: browserResolved.result.author ?? resolved?.author,
                            durationSeconds: browserResolved.result.durationSeconds ?? resolved?.durationSeconds,
                            streams: [],
                            errorReason: browserResolved.result.errorReason ?? resolved?.errorReason
                        )
                    }
                }
                if (resolved == nil || resolved?.streams.isEmpty == true),
                   currentYouTubeVideoID == videoID {
                    let qualifiedDetected = browser.detectedStreams.filter {
                        $0.qualityLabel != nil
                            && YouTubeStreamResolver.isStreamURLUnexpired($0.url)
                            && ($0.pairedAudioURL.map { YouTubeStreamResolver.isStreamURLUnexpired($0) } ?? true)
                    }
                    if !qualifiedDetected.isEmpty {
                        let passiveReachable = await YouTubeStreamResolver.filterReachableStreams(qualifiedDetected)
                        if !passiveReachable.isEmpty {
                            let fallbackTitle = hintTitle ?? (browser.pageTitle.isEmpty ? "YouTube Video" : browser.pageTitle)
                            resolved = YouTubeResolvedResult(
                                videoID: videoID,
                                title: fallbackTitle,
                                author: resolved?.author,
                                durationSeconds: resolved?.durationSeconds,
                                streams: passiveReachable,
                                errorReason: nil
                            )
                        }
                    }
                }
            }

            guard !Task.isCancelled, activeYouTubeResolveToken == resolveToken else {
                return
            }

            watchdogTask.cancel()
            activeYouTubeResolveToken = nil
            if inFlightYouTubeResolveID == videoID {
                inFlightYouTubeResolveID = nil
            }
            isResolvingYouTubeCache = false
            resolvingStepLabel = nil

            if let result = resolved, !result.streams.isEmpty {
                handedOffToCache = true
                currentYouTubeVideoID = videoID
                browser.mergeResolvedYouTubeStreams(result.streams)
                beginYouTubeCacheIfNeeded(videoID: videoID, result: result, forcePlayerOpen: true)
            } else {
                cachingOverlayTitle = nil
                awaitingAutoOpenPlayer = false
                activeCacheVideoID = nil
                if shouldInterceptYouTubePlayback {
                    browser.pausePageMedia()
                } else {
                    browser.resumePageMediaControl()
                }
                let reason = YouTubeStreamResolver.userFacingStreamErrorMessage(
                    resolved?.errorReason,
                    fallback: "Could not load stream for this video."
                )
                downloadStatus = reason
                mediaManager.errorMessage = reason
            }
        }
    }

    private func handleYouTubeVideoNavigation(
        videoID: String,
        url: URL,
        visitorData: String?
    ) {
        if let visitorData, !visitorData.isEmpty {
            latestYouTubeVisitorData = visitorData
        }
        // Never allow YouTube watch/player pages to stay visible in the browser tab (e.g. via SPA routing):
        // immediately navigate back to the feed/browse page and resolve/cache natively.
        browser.stopAndLeaveYouTubeWatchPage()
        let alreadyHandled = (activeCacheVideoID == videoID)
            || (inFlightYouTubeResolveID == videoID)
            || startedYouTubeCacheIDs.contains(videoID)
        if currentYouTubeVideoID != videoID {
            currentYouTubeVideoID = videoID
            browser.clearDetectedStreams()
            promptedURLsThisPage.removeAll()
        }
        if !alreadyHandled {
            handleYouTubePlayRequest(videoID: videoID, url: url, visitorData: visitorData)
        }
    }

    private func handleYouTubePlayerJSON(videoID: String, jsonData: Data, pageURL: URL?, visitorData: String?) {
        if let visitorData, !visitorData.isEmpty {
            latestYouTubeVisitorData = visitorData
        }
        // Passively collect streams for the active watch page without starting downloads/caches until the user clicks.
        guard currentYouTubeVideoID == videoID else { return }
        let rawTargetURL = pageURL ?? activeURL
        let targetURL = YouTubeStreamResolver.extractVideoID(from: rawTargetURL) != nil
            ? rawTargetURL
            : (URL(string: "https://m.youtube.com/watch?v=\(videoID)") ?? rawTargetURL)

        Task {
            var baseHeaders = await buildRequestHeaders(for: targetURL, referer: targetURL.absoluteString)
            baseHeaders["Referer"] = pageURL?.absoluteString ?? "https://m.youtube.com/"
            guard let parsed = YouTubeStreamResolver.parsePlayerResponseJSON(
                jsonData,
                videoID: videoID,
                sourcePageURL: pageURL,
                headers: baseHeaders
            ), !parsed.streams.isEmpty else {
                return
            }

            let reachableStreams = await YouTubeStreamResolver.filterReachableStreams(parsed.streams)
            guard !reachableStreams.isEmpty else { return }
            if currentYouTubeVideoID == videoID {
                browser.mergeResolvedYouTubeStreams(reachableStreams)
            }
        }
    }

    private func beginYouTubeCacheIfNeeded(
        videoID: String,
        result: YouTubeResolvedResult,
        forcePlayerOpen: Bool = false
    ) {
        let ordered = YouTubeStreamResolver.orderedCacheStreams(from: result.streams)
        guard let rawPrimary = ordered.first else {
            isResolvingYouTubeCache = false
            cachingOverlayTitle = nil
            awaitingAutoOpenPlayer = false
            activeCacheVideoID = nil
            return
        }
        let rawChannelForSanitize = result.author ?? rawPrimary.author
        let sanitized = ArtistDatabase.sanitizeYouTubeTrackDetails(
            rawTitle: result.title,
            rawAuthor: rawChannelForSanitize,
            shortDescription: result.shortDescription,
            isTopicChannel: rawChannelForSanitize?.lowercased().hasSuffix("- topic") == true
        )
        let primary = DetectedBrowserMedia(
            url: rawPrimary.url,
            pairedAudioURL: rawPrimary.pairedAudioURL,
            isHLS: rawPrimary.isHLS,
            isAudio: rawPrimary.isAudio,
            title: sanitized.title,
            author: sanitized.artist,
            uploader: sanitized.uploader,
            releaseTags: sanitized.smallLabels.isEmpty ? nil : sanitized.smallLabels,
            qualityLabel: rawPrimary.qualityLabel,
            referer: rawPrimary.referer,
            customHeaders: rawPrimary.customHeaders,
            durationSeconds: rawPrimary.durationSeconds ?? result.durationSeconds,
            isActivelyPlaying: rawPrimary.isActivelyPlaying
        )

        if settings.autoCacheDetectedMedia || forcePlayerOpen {
            guard !startedYouTubeCacheIDs.contains(videoID) else {
                if !isDownloadPipelineActive {
                    isResolvingYouTubeCache = false
                    cachingOverlayTitle = nil
                    awaitingAutoOpenPlayer = false
                    activeCacheVideoID = nil
                }
                return
            }
            if settings.maxCacheDurationMinutes > 0,
               let dur = result.durationSeconds, dur.isFinite, dur > 0,
               dur > Double(settings.maxCacheDurationMinutes * 60) {
                isResolvingYouTubeCache = false
                cachingOverlayTitle = nil
                awaitingAutoOpenPlayer = false
                activeCacheVideoID = nil
                browser.pausePageMedia()
                if forcePlayerOpen {
                    streamDetectedMedia(primary)
                    return
                }
                downloadStatus = "Skipped \"\(result.title)\" (exceeds \(settings.maxCacheDurationMinutes) min limit)."
                mediaManager.errorMessage = "Skipped \"\(result.title)\" (exceeds \(settings.maxCacheDurationMinutes) min limit)."
                return
            }

            startedYouTubeCacheIDs.insert(videoID)
            autoCachedURLs.insert(primary.url.absoluteString)
            activeCacheVideoID = videoID
            isResolvingYouTubeCache = false
            if forcePlayerOpen || awaitingAutoOpenPlayer || settings.autoOpenPlayerAfterCache {
                cachingOverlayTitle = primary.title ?? result.title
                awaitingAutoOpenPlayer = true
                browser.pausePageMedia()
            } else {
                cachingOverlayTitle = nil
                awaitingAutoOpenPlayer = false
            }

            downloader.cacheMediaStream(
                primary,
                fallbackStreams: Array(ordered.dropFirst()),
                maxDurationMinutes: settings.maxCacheDurationMinutes,
                youTubeVideoID: videoID,
                allowAlternateFallback: false
            )
            if !isDownloadPipelineActive {
                cachingOverlayTitle = nil
                awaitingAutoOpenPlayer = false
                activeCacheVideoID = nil
            }
            return
        }

        if !settings.inlineVideoPlayback || forcePlayerOpen {
            guard autoStreamedYouTubeIDs.insert(videoID).inserted else {
                isResolvingYouTubeCache = false
                cachingOverlayTitle = nil
                awaitingAutoOpenPlayer = false
                return
            }
            isResolvingYouTubeCache = false
            cachingOverlayTitle = nil
            awaitingAutoOpenPlayer = false
            browser.pausePageMedia()
            streamDetectedMedia(primary)
            return
        }

        isResolvingYouTubeCache = false
        cachingOverlayTitle = nil
        awaitingAutoOpenPlayer = false
    }

    private func resolvedHeaders(for media: DetectedBrowserMedia) async -> [String: String] {
        if let custom = media.customHeaders {
            return custom
        }
        return await buildRequestHeaders(for: media.url, referer: media.referer)
    }

    private func streamDetectedMedia(_ media: DetectedBrowserMedia) {
        Task {
            let headers = await resolvedHeaders(for: media)
            let otherDetected = browser.detectedStreams.filter { $0.url != media.url }
            var fallbacks: [RemoteStreamCandidate] = []
            for other in otherDetected {
                let h = await resolvedHeaders(for: other)
                fallbacks.append(RemoteStreamCandidate(url: other.url, headers: h, isVideo: !other.isAudio))
            }
            let ytVID = currentYouTubeVideoID ?? media.url.host.flatMap { _ in YouTubeStreamResolver.extractVideoID(from: browser.currentURL ?? media.url) }
            let preferVideo = !media.isAudio
            mediaManager.playRemoteStream(
                url: media.url,
                title: media.title ?? (browser.pageTitle.isEmpty ? media.url.lastPathComponent : browser.pageTitle),
                artist: media.author,
                headers: headers,
                isVideo: !media.isAudio,
                sourceVideoID: ytVID,
                durationSeconds: media.durationSeconds,
                fallbackCandidates: fallbacks,
                onRetryResolve: ytVID.flatMap { vid in
                    let watchURL = URL(string: "https://www.youtube.com/watch?v=\(vid)")
                    let rawTitle = media.title ?? browser.pageTitle
                    let rawAuthor = media.uploader ?? media.author
                    return {
                        guard let watchURL,
                              let fresh = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                                  for: watchURL,
                                  videoID: vid,
                                  titleHint: rawTitle,
                                  authorHint: rawAuthor,
                                  durationHint: media.durationSeconds,
                                  bypassCache: true,
                                  interactiveFast: true,
                                  preferAudio: !preferVideo,
                                  preferAlternateClients: true,
                                  allowAlternateUploadFallback: false
                              ) else { return nil }
                        return DiscoverQueueService.prioritizedPlayableStreams(from: fresh.streams, preferVideo: preferVideo).map {
                            RemoteStreamCandidate(
                                url: $0.url,
                                headers: $0.customHeaders,
                                isVideo: DiscoverQueueService.candidateIsVideo($0, preferVideo: preferVideo)
                            )
                        }
                    }
                }
            )
            openPlayerSheet()
        }
    }

    private func handleDetectedMedia(_ media: DetectedBrowserMedia, autoMode: Bool) {
        if media.url.scheme?.lowercased() == "blob" {
            captureBlobFromWebView(blobURLString: media.url.absoluteString, title: media.title ?? browser.pageTitle)
            return
        }

        if media.isHLS && !autoMode {
            hlsQualityRequest = media
            loadingVariants = true
            hlsVariants = []
            Task {
                let headers = await resolvedHeaders(for: media)
                hlsVariants = await downloader.fetchHLSVariants(
                    for: media.url,
                    headers: headers
                )
                loadingVariants = false
            }
            return
        }

        Task {
            let headers = await resolvedHeaders(for: media)
            let title = media.title ?? (browser.pageTitle.isEmpty ? nil : browser.pageTitle)
            if settings.autoOpenPlayerAfterCache || awaitingAutoOpenPlayer {
                awaitingAutoOpenPlayer = true
                if cachingOverlayTitle == nil {
                    cachingOverlayTitle = title ?? "Caching Media..."
                }
            }
            let resolvedMedia = DetectedBrowserMedia(
                url: media.url,
                pairedAudioURL: media.pairedAudioURL,
                isHLS: media.isHLS,
                isAudio: media.isAudio,
                title: title,
                author: media.author,
                qualityLabel: media.qualityLabel,
                referer: media.referer,
                customHeaders: headers,
                durationSeconds: media.durationSeconds,
                isActivelyPlaying: media.isActivelyPlaying
            )
            downloader.cacheMediaStream(
                resolvedMedia,
                maxDurationMinutes: settings.maxCacheDurationMinutes
            )
        }
    }

    @MainActor
    private func downloadFile(from url: URL) async {
        let headers = await buildRequestHeaders(for: url, referer: browser.currentURL?.absoluteString)

        if YouTubeStreamResolver.isYouTubeURL(url),
           YouTubeStreamResolver.extractVideoID(from: url) != nil {
            downloadStatus = "Resolving YouTube stream..."
            isDownloading = true
            await downloader.resolveAndDownload(
                inputURLString: url.absoluteString,
                title: browser.pageTitle,
                headers: headers,
                maxDurationMinutes: settings.maxCacheDurationMinutes
            )
            isDownloading = false
            downloadStatus = nil
            return
        }

        if url.pathExtension.lowercased() == "m3u8" || url.absoluteString.lowercased().contains(".m3u8") {
            let media = DetectedBrowserMedia(
                url: url,
                isHLS: true,
                isAudio: false,
                title: browser.pageTitle,
                referer: browser.currentURL?.absoluteString
            )
            handleDetectedMedia(media, autoMode: false)
            return
        }

        let ext = url.pathExtension.lowercased()
        if MediaItem.allSupportedExtensions.contains(ext) {
            downloader.downloadDirectMedia(
                from: url,
                title: browser.pageTitle,
                headers: headers,
                maxDurationMinutes: settings.maxCacheDurationMinutes
            )
            return
        }

        if !Self.isDirectDownloadExtension(ext) {
            downloadStatus = "Checking page for media..."
            isDownloading = true
            await downloader.resolveAndDownload(
                inputURLString: url.absoluteString,
                title: browser.pageTitle,
                headers: headers,
                maxDurationMinutes: settings.maxCacheDurationMinutes
            )
            isDownloading = false
            downloadStatus = nil
            return
        }

        let displayName = url.lastPathComponent.isEmpty ? "file" : url.lastPathComponent
        downloadStatus = "Downloading \(displayName)..."
        isDownloading = true
        defer { isDownloading = false }

        do {
            var request = URLRequest(url: url)
            headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
            let (tempURL, response) = try await downloader.browserSession.download(for: request)

            if let httpResponse = response as? HTTPURLResponse,
               !(200...299).contains(httpResponse.statusCode) {
                try? FileManager.default.removeItem(at: tempURL)
                downloadStatus = "Download failed."
                mediaManager.errorMessage = "Download failed with HTTP status \(httpResponse.statusCode)."
                return
            }

            let mimeType = response.mimeType?.lowercased() ?? ""
            if mimeType.contains("mpegurl") {
                try? FileManager.default.removeItem(at: tempURL)
                downloadStatus = nil
                let media = DetectedBrowserMedia(
                    url: url,
                    isHLS: true,
                    isAudio: false,
                    title: browser.pageTitle,
                    referer: browser.currentURL?.absoluteString
                )
                handleDetectedMedia(media, autoMode: false)
                return
            }

            if mimeType == "text/html" || mimeType == "application/xhtml+xml" {
                try? FileManager.default.removeItem(at: tempURL)
                downloadStatus = nil
                await downloader.resolveAndDownload(
                    inputURLString: url.absoluteString,
                    title: browser.pageTitle,
                    headers: headers,
                    maxDurationMinutes: settings.maxCacheDurationMinutes
                )
                return
            }

            let resolvedFileName = Self.resolvedMediaFileName(
                suggestedName: response.suggestedFilename,
                sourceURL: url,
                mimeType: mimeType
            )

            let baseName = (resolvedFileName as NSString).deletingPathExtension
            let sanitizedName = ArtistDatabase.sanitizeLocalFileTrackDetails(
                rawTitle: baseName,
                rawArtistTag: nil,
                fileName: resolvedFileName
            )
            if let saved = mediaManager.importTemporaryFile(from: tempURL, preferredFileName: resolvedFileName) {
                let updated = mediaManager.applyDownloadedMetadataAndPlaylist(
                    for: saved,
                    title: sanitizedName.title.isEmpty ? nil : sanitizedName.title,
                    artist: sanitizedName.artist
                )
                offlineReadyItem = updated
            }
            downloadStatus = "Saved: \(sanitizedName.title.isEmpty ? resolvedFileName : sanitizedName.title)"
        } catch {
            downloadStatus = "Download failed."
            mediaManager.errorMessage = "Download failed: \(error.localizedDescription)"
        }
    }

    private static func isDirectDownloadExtension(_ ext: String) -> Bool {
        MediaItem.allSupportedExtensions.contains(ext)
            || WebViewWrapper.Coordinator.directDocumentExtensions.contains(ext)
    }

    fileprivate static func resolvedMediaFileName(
        suggestedName: String?,
        sourceURL: URL?,
        mimeType: String
    ) -> String {
        let rawCandidate: String
        if let suggestedName, !suggestedName.isEmpty, suggestedName != "Unknown" {
            rawCandidate = suggestedName
        } else if let sourceURL, !sourceURL.lastPathComponent.isEmpty, sourceURL.lastPathComponent != "/" {
            rawCandidate = sourceURL.lastPathComponent
        } else {
            rawCandidate = "media_\(Int(Date().timeIntervalSince1970))"
        }

        let nsCandidate = rawCandidate as NSString
        let currentExt = nsCandidate.pathExtension.lowercased()
        if MediaItem.allSupportedExtensions.contains(currentExt) ||
            WebViewWrapper.Coordinator.directDocumentExtensions.contains(currentExt) {
            return rawCandidate
        }

        if let inferredExt = extensionForMIMEType(mimeType) {
            let base = nsCandidate.deletingPathExtension
            let cleanBase = base.isEmpty ? rawCandidate : base
            return "\(cleanBase).\(inferredExt)"
        }

        return rawCandidate
    }

    private static func extensionForMIMEType(_ mimeType: String) -> String? {
        switch mimeType {
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/mp4", "audio/x-m4a", "audio/m4a": return "m4a"
        case "audio/wav", "audio/x-wav", "audio/wave": return "wav"
        case "audio/aac", "audio/aacp": return "aac"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/aiff", "audio/x-aiff": return "aiff"
        case "audio/x-caf": return "caf"
        case "audio/ogg": return "ogg"
        case "audio/opus": return "opus"
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        case "video/x-m4v": return "m4v"
        case "video/x-matroska": return "mkv"
        case "video/webm", "audio/webm": return "webm"
        case "video/x-msvideo": return "avi"
        case "video/x-flv": return "flv"
        case "video/mp2t": return "ts"
        case "application/pdf": return "pdf"
        case "image/png": return "png"
        case "image/jpeg": return "jpg"
        case "image/webp": return "webp"
        case "image/gif": return "gif"
        case "text/plain": return "txt"
        case "application/zip": return "zip"
        case "application/json": return "json"
        default: return nil
        }
    }
}

private struct BrowserTabsSheet: View {
    @Environment(BrowserStore.self) private var browserStore
    @Environment(\.dismiss) private var dismiss

    let onSelectTab: (UUID) -> Void
    let onAddTab: (Bool) -> Void

    var body: some View {
        NavigationStack {
            List {
                ForEach(browserStore.tabs) { tab in
                    Button {
                        onSelectTab(tab.id)
                    } label: {
                        HStack(spacing: 10) {
                            if tab.isPrivate {
                                Image(systemName: "eye.slash.fill")
                                    .foregroundStyle(.purple)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tab.title)
                                    .font(.body.weight(.medium))
                                    .lineLimit(1)
                                Text(tab.urlString)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if tab.id == browserStore.activeTabID {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            browserStore.closeTab(tab.id)
                        } label: {
                            Label("Close", systemImage: "xmark")
                        }
                    }
                }
            }
            .navigationTitle("Tabs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        onAddTab(true)
                    } label: {
                        Label("Private Tab", systemImage: "eye.slash")
                    }
                    Button {
                        onAddTab(false)
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
    }
}

private struct BookmarksAndHistorySheet: View {
    @Environment(BrowserStore.self) private var browserStore
    @Environment(\.dismiss) private var dismiss

    let onOpenURL: (String) -> Void

    @State private var showAddBookmark = false
    @State private var editingBookmark: BookmarkItem?
    @State private var siteTitle = ""
    @State private var siteURL = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Bookmarks") {
                    if browserStore.bookmarks.isEmpty {
                        Text("No bookmarks yet. Tap + to add a website or tap the bookmark icon while browsing.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(browserStore.bookmarks) { bm in
                            Button {
                                onOpenURL(bm.urlString)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bm.title)
                                        .font(.body.weight(.medium))
                                        .lineLimit(1)
                                    Text(bm.urlString)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .contextMenu {
                                Button {
                                    editingBookmark = bm
                                    siteTitle = bm.title
                                    siteURL = bm.urlString
                                } label: {
                                    Label("Modify Website", systemImage: "pencil")
                                }
                            }
                        }
                        .onDelete { offsets in
                            browserStore.deleteBookmarks(at: offsets)
                        }
                    }
                }

                Section("History") {
                    if browserStore.history.isEmpty {
                        Text("No browsing history.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(browserStore.history) { entry in
                            Button {
                                onOpenURL(entry.urlString)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.title)
                                        .lineLimit(1)
                                    Text(entry.urlString)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Bookmarks & History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !browserStore.history.isEmpty {
                        Button("Clear History") {
                            browserStore.clearHistory()
                        }
                    }
                    Button {
                        siteTitle = ""
                        siteURL = ""
                        showAddBookmark = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .alert("New Website", isPresented: $showAddBookmark) {
                TextField("Website title", text: $siteTitle)
                TextField("Website address (https://...)", text: $siteURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    browserStore.addOrUpdateBookmark(title: siteTitle, urlString: siteURL)
                }
            }
            .alert(
                "Modify Website",
                isPresented: Binding(
                    get: { editingBookmark != nil },
                    set: { if !$0 { editingBookmark = nil } }
                )
            ) {
                TextField("Website title", text: $siteTitle)
                TextField("Website address", text: $siteURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                Button("Cancel", role: .cancel) { editingBookmark = nil }
                Button("Save") {
                    if let bm = editingBookmark {
                        browserStore.addOrUpdateBookmark(id: bm.id, title: siteTitle, urlString: siteURL)
                    }
                    editingBookmark = nil
                }
            }
        }
    }
}