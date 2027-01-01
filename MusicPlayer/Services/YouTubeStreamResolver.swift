import CryptoKit
import Foundation
import UIKit

struct YouTubeResolvedResult: Sendable {
    let videoID: String
    let title: String
    let author: String?
    let durationSeconds: Double?
    let streams: [DetectedBrowserMedia]
    let errorReason: String?
    var shortDescription: String? = nil
    var channelID: String? = nil
}

enum YouTubeStreamResolver {
    static let iosClientVersion = "20.11.6"
    static let iosClientUserAgent =
        "com.google.ios.youtube/\(iosClientVersion) (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X; en_US)"
    static let androidClientVersion = "20.12.4"
    static let androidClientUserAgent =
        "com.google.android.youtube/\(androidClientVersion) (Linux; U; Android 14; en_US) gzip"
    static let androidVRClientVersion = "1.65.10"
    static let androidVRUserAgent =
        "com.google.android.apps.youtube.vr.oculus/\(androidVRClientVersion) (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip"
    static let visionOSClientVersion = "0.1"
    static let visionOSUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    private enum ProbeBucket: Hashable {
        case progressive(String)
        case adaptiveMux(String)
        case hls(String)
        case audio(String)

        init(media: DetectedBrowserMedia) {
            let ua = media.customHeaders?["User-Agent"] ?? ""
            if media.isHLS {
                self = .hls(ua)
            } else if media.isAudio {
                self = .audio(ua)
            } else if media.pairedAudioURL != nil {
                self = .adaptiveMux(ua)
            } else {
                self = .progressive(ua)
            }
        }
    }

    static func isYouTubeURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "youtu.be"
            || host == "youtube.com"
            || host.hasSuffix(".youtube.com")
    }

    static func extractVideoID(from url: URL) -> String? {
        guard isYouTubeURL(url) else { return nil }
        let host = url.host?.lowercased() ?? ""
        let pathParts = url.pathComponents.filter { $0 != "/" }

        if host == "youtu.be", let first = pathParts.first, !first.isEmpty {
            return sanitizedVideoID(first)
        }
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            if let v = comps.queryItems?.first(where: { $0.name == "v" })?.value,
               !v.isEmpty {
                return sanitizedVideoID(v)
            }
            if let uParam = comps.queryItems?.first(where: { $0.name == "u" })?.value,
               let innerURL = URL(string: uParam, relativeTo: url)?.absoluteURL,
               let innerComps = URLComponents(url: innerURL, resolvingAgainstBaseURL: false),
               let v = innerComps.queryItems?.first(where: { $0.name == "v" })?.value,
               !v.isEmpty {
                return sanitizedVideoID(v)
            }
        }
        if pathParts.count >= 2, ["shorts", "embed", "live", "v"].contains(pathParts[0]) {
            return sanitizedVideoID(pathParts[1])
        }
        return nil
    }

    static func unwrapGoogleRedirectIfNeeded(_ url: URL) -> URL {
        guard let host = url.host?.lowercased(),
              host == "google.com" || host.hasSuffix(".google.com") || host.contains(".google."),
              url.path == "/url",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        for name in ["q", "url", "u"] {
            if let raw = comps.queryItems?.first(where: { $0.name == name })?.value,
               let target = URL(string: raw),
               isYouTubeURL(target) {
                return target
            }
        }
        return url
    }

    /// Extracts a wrapped YouTube watch/shorts video target when YouTube or Google Account
    /// redirects a video click through `/signin?next=...` or `/ServiceLogin?continue=...` while signed out.
    static func unwrapLoginContinueYouTubeVideoURL(_ url: URL) -> (videoID: String, watchURL: URL)? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems else {
            return nil
        }
        let pathLower = url.path.lowercased()
        let isAuthRoute = pathLower.hasPrefix("/signin")
            || pathLower.hasPrefix("/v3/signin")
            || pathLower.hasPrefix("/servicelogin")
            || pathLower.hasPrefix("/account")
        guard isAuthRoute else { return nil }

        for name in ["next", "continue", "u", "url", "q"] {
            guard let raw = items.first(where: { $0.name.lowercased() == name })?.value,
                  !raw.isEmpty else { continue }
            let candidateURL: URL?
            if raw.hasPrefix("/") {
                candidateURL = URL(string: "https://m.youtube.com\(raw)")
            } else {
                candidateURL = URL(string: raw)
            }
            if let candidateURL,
               isYouTubeURL(candidateURL),
               let vid = extractVideoID(from: candidateURL) {
                return (vid, candidateURL)
            }
        }
        return nil
    }

    private static func sanitizedVideoID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 8 else { return nil }
        return String(trimmed.prefix(16))
    }

    static func cleanGooglevideoURL(_ url: URL) -> URL {
        guard let host = url.host?.lowercased(), host.contains("googlevideo.com"),
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rawQuery = comps.percentEncodedQuery, !rawQuery.isEmpty else {
            return url
        }
        let dropParams: Set<String> = ["range", "rn", "rbuf", "ump", "srfvp"]
        let pairs = rawQuery.split(separator: "&", omittingEmptySubsequences: false)
        let filtered = pairs.filter { pair in
            let rawName = pair.split(separator: "=", maxSplits: 1).first.map(String.init) ?? String(pair)
            let name = (rawName.removingPercentEncoding ?? rawName).lowercased()
            return !dropParams.contains(name)
        }
        guard filtered.count != pairs.count else { return url }
        comps.percentEncodedQuery = filtered.isEmpty ? nil : filtered.joined(separator: "&")
        return comps.url ?? url
    }

    static func streamExpiryEpoch(_ url: URL) -> TimeInterval? {
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let expStr = comps.queryItems?.first(where: {
               let k = $0.name.lowercased()
               return k == "expire" || k == "expires"
           })?.value,
           let val = TimeInterval(expStr),
           val > 1_000_000_000 {
            return val
        }
        // YouTube HLS manifests (e.g. VISIONOS) encode expiry in the path: `/expire/<epoch>/`
        let parts = url.pathComponents
        if let idx = parts.firstIndex(where: { $0.lowercased() == "expire" }),
           idx + 1 < parts.count,
           let val = TimeInterval(parts[idx + 1]),
           val > 1_000_000_000 {
            return val
        }
        return nil
    }

    static func requiredRemainingSeconds(forDuration duration: Double?) -> TimeInterval {
        let safeDuration = (duration?.isFinite == true) ? max(0, duration ?? 0) : 0
        return max(300, safeDuration + 60)
    }

    static func isStreamURLUnexpired(_ url: URL, minRemainingSeconds: TimeInterval = 120, now: Date = .now) -> Bool {
        guard let expEpoch = streamExpiryEpoch(url) else { return true }
        return expEpoch - now.timeIntervalSince1970 >= minRemainingSeconds
    }

    private actor VisitorDataCache {
        private static let defaultsValueKey = "musicplayer.yt.visitorData.value"
        private static let defaultsDateKey = "musicplayer.yt.visitorData.date"
        private static let ttlSeconds: TimeInterval = 6 * 3600 // 6 hours
        private var cached: (value: String, date: Date)?

        init() {
            let defaults = UserDefaults.standard
            if let val = defaults.string(forKey: Self.defaultsValueKey),
               !val.isEmpty,
               let ts = defaults.object(forKey: Self.defaultsDateKey) as? Double {
                let dt = Date(timeIntervalSince1970: ts)
                if Date().timeIntervalSince(dt) < Self.ttlSeconds {
                    cached = (val, dt)
                }
            }
        }

        func current() -> String? {
            guard let cached, Date().timeIntervalSince(cached.date) < Self.ttlSeconds else { return nil }
            return cached.value
        }

        func store(_ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let now = Date()
            cached = (trimmed, now)
            let defaults = UserDefaults.standard
            defaults.set(trimmed, forKey: Self.defaultsValueKey)
            defaults.set(now.timeIntervalSince1970, forKey: Self.defaultsDateKey)
        }

        func clear() {
            cached = nil
            let defaults = UserDefaults.standard
            defaults.removeObject(forKey: Self.defaultsValueKey)
            defaults.removeObject(forKey: Self.defaultsDateKey)
        }
    }

    private actor ResolvedStreamCache {
        private struct Entry {
            let result: YouTubeResolvedResult
            let cachedAt: Date
            let expiresAt: Date
            let pathGen: UInt64
        }
        private var entries: [String: Entry] = [:]

        private func lookupValidEntry(forKey key: String, pathGen: UInt64) -> YouTubeResolvedResult? {
            guard let entry = entries[key] else { return nil }
            let now = Date()
            guard entry.pathGen == pathGen, now < entry.expiresAt else {
                entries.removeValue(forKey: key)
                return nil
            }
            let minRemaining = YouTubeStreamResolver.requiredRemainingSeconds(forDuration: entry.result.durationSeconds)
            let validStreams = entry.result.streams.filter { stream in
                !WebMediaDownloader.isSABROrUMPURL(stream.url)
                    && YouTubeStreamResolver.isStreamURLUnexpired(stream.url, minRemainingSeconds: minRemaining, now: now)
                    && (stream.pairedAudioURL.map {
                        !WebMediaDownloader.isSABROrUMPURL($0)
                            && YouTubeStreamResolver.isStreamURLUnexpired($0, minRemainingSeconds: minRemaining, now: now)
                    } ?? true)
            }
            guard !validStreams.isEmpty else {
                entries.removeValue(forKey: key)
                return nil
            }
            if validStreams.count == entry.result.streams.count {
                return entry.result
            }
            return YouTubeResolvedResult(
                videoID: entry.result.videoID,
                title: entry.result.title,
                author: entry.result.author,
                durationSeconds: entry.result.durationSeconds,
                streams: validStreams,
                errorReason: nil,
                shortDescription: entry.result.shortDescription,
                channelID: entry.result.channelID
            )
        }

        func get(
            videoID: String,
            hasCookies: Bool,
            pathGen: UInt64,
            interactiveFast: Bool = false,
            preferAudio: Bool = false
        ) -> YouTubeResolvedResult? {
            let probedKey = "\(videoID)|\(hasCookies)"
            if let probed = lookupValidEntry(forKey: probedKey, pathGen: pathGen) {
                return probed
            }
            if interactiveFast {
                let fastKey = "\(videoID)|\(preferAudio ? "audio" : "media")|fast"
                if let fast = lookupValidEntry(forKey: fastKey, pathGen: pathGen) {
                    return fast
                }
            }
            return nil
        }

        func store(
            _ result: YouTubeResolvedResult,
            hasCookies: Bool,
            pathGen: UInt64,
            interactiveFast: Bool = false,
            preferAudio: Bool = false
        ) {
            guard !result.streams.isEmpty else { return }
            let now = Date()
            let key = interactiveFast
                ? "\(result.videoID)|\(preferAudio ? "audio" : "media")|fast"
                : "\(result.videoID)|\(hasCookies)"
            let earliestExpire = result.streams.compactMap { stream -> TimeInterval? in
                let mainExp = YouTubeStreamResolver.streamExpiryEpoch(stream.url)
                let pairedExp = stream.pairedAudioURL.flatMap { YouTubeStreamResolver.streamExpiryEpoch($0) }
                switch (mainExp, pairedExp) {
                case let (a?, b?): return min(a, b)
                case let (a?, nil): return a
                case let (nil, b?): return b
                case (nil, nil): return nil
                }
            }.min()
            let urlBoundExpiry = earliestExpire.map { Date(timeIntervalSince1970: $0 - 300) }
            let expiresAt: Date
            if interactiveFast {
                expiresAt = urlBoundExpiry ?? now.addingTimeInterval(1800)
            } else {
                let defaultExpiry = now.addingTimeInterval(900)
                expiresAt = urlBoundExpiry.map { min($0, defaultExpiry) } ?? defaultExpiry
            }
            guard expiresAt > now else { return }
            entries[key] = Entry(result: result, cachedAt: now, expiresAt: expiresAt, pathGen: pathGen)
            if entries.count > 64 {
                let oldest = entries.sorted { $0.value.cachedAt < $1.value.cachedAt }.prefix(entries.count - 64)
                for (k, _) in oldest {
                    entries.removeValue(forKey: k)
                }
            }
        }

        func invalidate(videoID: String) {
            entries.removeValue(forKey: "\(videoID)|true")
            entries.removeValue(forKey: "\(videoID)|false")
            entries.removeValue(forKey: "\(videoID)|audio|fast")
            entries.removeValue(forKey: "\(videoID)|media|fast")
        }
    }

    private static let visitorCache = VisitorDataCache()
    private static let resolvedStreamCache = ResolvedStreamCache()

    static func invalidateCachedStreams(for videoID: String) async {
        await resolvedStreamCache.invalidate(videoID: videoID)
    }

    static func cacheVisitorData(_ value: String?) async {
        guard let value, !value.isEmpty else { return }
        await visitorCache.store(value)
    }

    private static func fetchFreshVisitorData() async -> String? {
        guard let apiURL = URL(string: "https://www.youtube.com/youtubei/v1/visitor_id?prettyPrint=false") else {
            return nil
        }
        let body: [String: Any] = [
            "context": [
                "client": [
                    "clientName": "WEB",
                    "clientVersion": "2.20260301.01.00",
                    "hl": "en",
                    "gl": "US"
                ]
            ]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = makeYouTubeAPIRequest(url: apiURL, timeout: 3.5)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(visionOSUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        guard let (data, resp) = try? await youtubeAPISession.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rc = json["responseContext"] as? [String: Any],
              let vd = (rc["visitorData"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !vd.isEmpty else {
            return nil
        }
        await visitorCache.store(vd)
        return vd
    }

    static func resolveStreams(
        for url: URL,
        cookiesHeader: String? = nil,
        referer: String? = nil,
        visitorData: String? = nil,
        skipReachabilityProbe: Bool = false,
        bypassCache: Bool = false,
        interactiveFast: Bool = false,
        preferAudio: Bool = false,
        preferAlternateClients: Bool = false
    ) async -> YouTubeResolvedResult? {
        apiWarmupController.ensureStarted()
        guard let videoID = extractVideoID(from: url) else { return nil }
        let hasCookies = hasSignedInCookies(cookiesHeader)
        let startPathGen = NetworkStatus.shared.pathGeneration
        if bypassCache || preferAlternateClients {
            await resolvedStreamCache.invalidate(videoID: videoID)
        } else if !skipReachabilityProbe,
                  let cached = await resolvedStreamCache.get(
                      videoID: videoID,
                      hasCookies: hasCookies,
                      pathGen: startPathGen,
                      interactiveFast: interactiveFast,
                      preferAudio: preferAudio
                  ) {
            return cached
        }

        enum ResolveRaceOutcome {
            case resolved(YouTubeResolvedResult?)
            case timedOut
        }

        let isBackground = await MainActor.run { UIApplication.shared.applicationState == .background }
        let raceTimeoutNs: UInt64 = interactiveFast ? (isBackground ? 9_500_000_000 : 5_500_000_000) : 14_000_000_000
        return await withTaskGroup(of: ResolveRaceOutcome.self) { group in
            group.addTask {
                let result = await performResolveStreams(
                    videoID: videoID,
                    url: url,
                    cookiesHeader: cookiesHeader,
                    referer: referer,
                    visitorData: visitorData,
                    skipReachabilityProbe: skipReachabilityProbe,
                    interactiveFast: interactiveFast,
                    preferAudio: preferAudio,
                    preferAlternateClients: preferAlternateClients,
                    isBackground: isBackground
                )
                return .resolved(result)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: raceTimeoutNs)
                return .timedOut
            }
            while let outcome = await group.next() {
                switch outcome {
                case .resolved(let res):
                    group.cancelAll()
                    // Cache interactiveFast results under their dedicated `videoID|audio|fast` key (never polluting
                    // the probed download cache) with TTL tied to URL `expire - 300s`.
                    let storePathGen = NetworkStatus.shared.pathGeneration
                    if let res, !res.streams.isEmpty, !skipReachabilityProbe, storePathGen == startPathGen {
                        await resolvedStreamCache.store(
                            res,
                            hasCookies: hasCookies,
                            pathGen: storePathGen,
                            interactiveFast: interactiveFast,
                            preferAudio: preferAudio
                        )
                    }
                    return res
                case .timedOut:
                    group.cancelAll()
                    return YouTubeResolvedResult(
                        videoID: videoID,
                        title: "YouTube Video",
                        author: nil,
                        durationSeconds: nil,
                        streams: [],
                        errorReason: "Timed out resolving YouTube stream."
                    )
                }
            }
            return nil
        }
    }

    private static func performResolveStreams(
        videoID: String,
        url: URL,
        cookiesHeader: String?,
        referer: String?,
        visitorData: String?,
        skipReachabilityProbe: Bool,
        interactiveFast: Bool,
        preferAudio: Bool,
        preferAlternateClients: Bool = false,
        isBackground: Bool = false
    ) async -> YouTubeResolvedResult? {
        var resolvedVisitorData: String?
        if let visitorData, !visitorData.isEmpty {
            resolvedVisitorData = visitorData
            await visitorCache.store(visitorData)
        } else if let cached = await visitorCache.current() {
            resolvedVisitorData = cached
        } else {
            // Do not block ANDROID/IOS Stage-1 requests on a cold visitorData round-trip; refresh in background.
            Task(priority: .utility) { _ = await fetchFreshVisitorData() }
        }

        let visitorDataForRequests = resolvedVisitorData
        let clientTimeout: TimeInterval = interactiveFast ? (isBackground ? 6.0 : 4.0) : 8.0
        var workingResults: [YouTubeResolvedResult] = []
        var fallbackResults: [YouTubeResolvedResult] = []
        var lastErrorReason: String?
        var fallbackMeta: YouTubeResolvedResult?
        let cachedSTS = await stsCache.current()

        @Sendable
        func evaluateCandidate(
            _ candidate: YouTubeResolvedResult?,
            forceSkipProbe: Bool = false,
            probed: [DetectedBrowserMedia]? = nil
        ) async -> Bool {
            guard !Task.isCancelled, let candidate else { return false }
            if fallbackMeta == nil { fallbackMeta = candidate }
            if let reason = candidate.errorReason, !reason.isEmpty {
                lastErrorReason = reason
                if isBotCheckReason(reason) || isLoginOrAgeGateReason(reason) {
                    await visitorCache.clear()
                }
            }
            guard !candidate.streams.isEmpty else { return false }

            if skipReachabilityProbe || forceSkipProbe {
                workingResults.append(candidate)
                return true
            }
            let reachable: [DetectedBrowserMedia]
            if let probed {
                reachable = probed
            } else {
                reachable = await filterReachableStreams(
                    candidate.streams,
                    interactiveFast: interactiveFast,
                    preferAudio: preferAudio
                )
            }
            if !reachable.isEmpty {
                workingResults.append(
                    YouTubeResolvedResult(
                        videoID: candidate.videoID,
                        title: candidate.title,
                        author: candidate.author,
                        durationSeconds: candidate.durationSeconds,
                        streams: reachable,
                        errorReason: candidate.errorReason,
                        shortDescription: candidate.shortDescription,
                        channelID: candidate.channelID
                    )
                )
                return true
            }
            fallbackResults.append(candidate)
            return false
        }

        // 1. Race VISIONOS (delivers non-SABR, non-1MB-throttled H.264/AAC HLS) alongside ANDROID, IOS & ANDROID_VR.
        //    When retrying after playback failure (`preferAlternateClients`), prioritize VISIONOS + alternate clients.
        if !preferAlternateClients {
            let stage1Count = 4
            let shouldProbeStage1 = !interactiveFast && !skipReachabilityProbe
            await withTaskGroup(of: (Int, YouTubeResolvedResult?, [DetectedBrowserMedia]?).self) { stage1 in
                @Sendable
                func finishStage1Client(_ idx: Int, _ res: YouTubeResolvedResult?) async -> (Int, YouTubeResolvedResult?, [DetectedBrowserMedia]?) {
                    guard shouldProbeStage1, let res, !res.streams.isEmpty else {
                        return (idx, res, nil)
                    }
                    let probed = await filterReachableStreams(
                        res.streams,
                        interactiveFast: false,
                        preferAudio: preferAudio
                    )
                    return (idx, res, probed)
                }

                stage1.addTask {
                    let res = await fetchInnerTube(
                        videoID: videoID,
                        sourcePageURL: url,
                        clientName: "VISIONOS",
                        clientHeaderID: "101",
                        clientVersion: visionOSClientVersion,
                        userAgent: visionOSUserAgent,
                        extraClientFields: [:],
                        visitorData: visitorDataForRequests,
                        cookiesHeader: nil,
                        signatureTimestamp: cachedSTS,
                        requestTimeout: clientTimeout
                    )
                    return await finishStage1Client(0, res)
                }
                stage1.addTask {
                    let res = await fetchInnerTube(
                        videoID: videoID,
                        sourcePageURL: url,
                        clientName: "ANDROID",
                        clientHeaderID: "3",
                        clientVersion: androidClientVersion,
                        userAgent: androidClientUserAgent,
                        extraClientFields: [
                            "osName": "Android",
                            "osVersion": "14",
                            "androidSdkVersion": 34
                        ],
                        visitorData: nil,
                        cookiesHeader: nil,
                        requestTimeout: clientTimeout
                    )
                    return await finishStage1Client(1, res)
                }
                stage1.addTask {
                    let res = await fetchInnerTube(
                        videoID: videoID,
                        sourcePageURL: url,
                        clientName: "IOS",
                        clientHeaderID: "5",
                        clientVersion: iosClientVersion,
                        userAgent: iosClientUserAgent,
                        extraClientFields: [
                            "deviceMake": "Apple",
                            "deviceModel": "iPhone16,2",
                            "osName": "iPhone",
                            "osVersion": "18.3.2"
                        ],
                        visitorData: nil,
                        cookiesHeader: nil,
                        requestTimeout: clientTimeout
                    )
                    return await finishStage1Client(2, res)
                }
                stage1.addTask {
                    let res = await fetchInnerTube(
                        videoID: videoID,
                        sourcePageURL: url,
                        clientName: "ANDROID_VR",
                        clientHeaderID: "28",
                        clientVersion: androidVRClientVersion,
                        userAgent: androidVRUserAgent,
                        extraClientFields: [
                            "deviceMake": "Oculus",
                            "deviceModel": "Quest 3",
                            "osName": "Android",
                            "osVersion": "12L",
                            "androidSdkVersion": 32
                        ],
                        visitorData: nil,
                        cookiesHeader: nil,
                        requestTimeout: clientTimeout
                    )
                    return await finishStage1Client(3, res)
                }
                var resultsByIndex: [(Int, YouTubeResolvedResult, [DetectedBrowserMedia]?)] = []
                if interactiveFast {
                    // Race to the first working stream on interactive taps instead of blocking on the slowest client.
                    var scheduledGrace = false
                    var completed = 0
                    for await (idx, res, probed) in stage1 {
                        if idx == -1 {
                            stage1.cancelAll()
                            break
                        }
                        completed += 1
                        if let res {
                            resultsByIndex.append((idx, res, probed))
                            if !res.streams.isEmpty {
                                // VISIONOS (idx 0) responded with fresh streams; take immediately or allow 180ms grace for VISIONOS.
                                if idx == 0 || completed >= stage1Count {
                                    stage1.cancelAll()
                                    break
                                } else if !scheduledGrace {
                                    scheduledGrace = true
                                    stage1.addTask {
                                        try? await Task.sleep(nanoseconds: 180_000_000)
                                        return (-1, nil, nil)
                                    }
                                }
                            }
                        }
                        if completed >= stage1Count {
                            stage1.cancelAll()
                            break
                        }
                    }
                    for (_, res, _) in resultsByIndex.sorted(by: { $0.0 < $1.0 }) {
                        // Skip the extra HEAD/Range RTT on freshly signed Stage-1 InnerTube streams;
                        // AVPlayer starts streaming on the very first round-trip and falls back automatically if needed.
                        _ = await evaluateCandidate(res, forceSkipProbe: true)
                    }
                } else {
                    // Early-exit Stage 1 once the first reachable client returns valid streams (+350ms grace).
                    var scheduledGrace = false
                    var completed = 0
                    for await (idx, res, probed) in stage1 {
                        if idx == -1 {
                            stage1.cancelAll()
                            break
                        }
                        completed += 1
                        if let res {
                            resultsByIndex.append((idx, res, probed))
                            let hasReachableStreams = !res.streams.isEmpty
                                && (skipReachabilityProbe || !(probed ?? []).isEmpty)
                            if hasReachableStreams {
                                if completed >= stage1Count {
                                    stage1.cancelAll()
                                    break
                                } else if !scheduledGrace {
                                    scheduledGrace = true
                                    stage1.addTask {
                                        try? await Task.sleep(nanoseconds: 350_000_000)
                                        return (-1, nil, nil)
                                    }
                                }
                            }
                        }
                        if completed >= stage1Count {
                            stage1.cancelAll()
                            break
                        }
                    }
                    for (_, res, probed) in resultsByIndex.sorted(by: { $0.0 < $1.0 }) {
                        _ = await evaluateCandidate(res, probed: probed)
                    }
                }
            }
        } else {
            let freshVD = await fetchFreshVisitorData() ?? visitorDataForRequests
            let sts: Int?
            if let cachedSTS {
                sts = cachedSTS
            } else {
                sts = await currentSignatureTimestamp()
            }
            let retryVision = await fetchInnerTube(
                videoID: videoID,
                sourcePageURL: url,
                clientName: "VISIONOS",
                clientHeaderID: "101",
                clientVersion: visionOSClientVersion,
                userAgent: visionOSUserAgent,
                extraClientFields: [:],
                visitorData: freshVD,
                cookiesHeader: nil,
                signatureTimestamp: sts,
                requestTimeout: clientTimeout
            )
            _ = await evaluateCandidate(retryVision)
        }

        // 2A. Clean native mobile/VR clients + refreshed-visitorData VISIONOS retry in parallel (no WKWebView cookie IPC here).
        if workingResults.isEmpty, !Task.isCancelled {
            let phase2AGraceNs: UInt64 = interactiveFast ? 500_000_000 : 1_100_000_000

            func collectPhaseCandidates(
                in group: inout TaskGroup<(Int, YouTubeResolvedResult?)>,
                expectedTasks: Int,
                graceNs: UInt64
            ) async {
                var collected: [(Int, YouTubeResolvedResult)] = []
                var scheduledGrace = false
                var completed = 0
                for await (priority, candidate) in group {
                    guard !Task.isCancelled else { break }
                    if priority == -1 {
                        group.cancelAll()
                        break
                    }
                    completed += 1
                    if let candidate {
                        if candidate.streams.isEmpty {
                            _ = await evaluateCandidate(candidate)
                        } else {
                            collected.append((priority, candidate))
                            if !scheduledGrace && completed < expectedTasks {
                                scheduledGrace = true
                                group.addTask {
                                    try? await Task.sleep(nanoseconds: graceNs)
                                    return (-1, nil)
                                }
                            }
                        }
                    }
                    if completed >= expectedTasks {
                        group.cancelAll()
                        break
                    }
                }
                for (_, cand) in collected.sorted(by: { $0.0 < $1.0 }) {
                    _ = await evaluateCandidate(cand)
                }
            }

            await withTaskGroup(of: (Int, YouTubeResolvedResult?).self) { group in
                var expectedTasks = 3
                if !preferAlternateClients {
                    expectedTasks += 1
                    group.addTask {
                        guard let refreshedVD = await fetchFreshVisitorData(),
                              refreshedVD != visitorDataForRequests else {
                            return (0, nil)
                        }
                        let sts: Int?
                        if let cachedSTS {
                            sts = cachedSTS
                        } else {
                            sts = await currentSignatureTimestamp()
                        }
                        return (0, await fetchInnerTube(
                            videoID: videoID,
                            sourcePageURL: url,
                            clientName: "VISIONOS",
                            clientHeaderID: "101",
                            clientVersion: visionOSClientVersion,
                            userAgent: visionOSUserAgent,
                            extraClientFields: [:],
                            visitorData: refreshedVD,
                            cookiesHeader: nil,
                            signatureTimestamp: sts,
                            requestTimeout: clientTimeout
                        ))
                    }
                }
                if !preferAlternateClients, interactiveFast, visitorDataForRequests != nil {
                    expectedTasks += 1
                    group.addTask {
                        (1, await fetchInnerTube(
                            videoID: videoID,
                            sourcePageURL: url,
                            clientName: "ANDROID",
                            clientHeaderID: "3",
                            clientVersion: androidClientVersion,
                            userAgent: androidClientUserAgent,
                            extraClientFields: [
                                "osName": "Android",
                                "osVersion": "14",
                                "androidSdkVersion": 34
                            ],
                            visitorData: nil,
                            cookiesHeader: nil,
                            requestTimeout: clientTimeout
                        ))
                    }
                }
                group.addTask {
                    (2, await fetchInnerTube(
                        videoID: videoID,
                        sourcePageURL: url,
                        clientName: "ANDROID_VR",
                        clientHeaderID: "28",
                        clientVersion: androidVRClientVersion,
                        userAgent: androidVRUserAgent,
                        extraClientFields: [
                            "deviceMake": "Oculus",
                            "deviceModel": "Quest 3",
                            "osName": "Android",
                            "osVersion": "12L",
                            "androidSdkVersion": 32
                        ],
                        visitorData: nil,
                        cookiesHeader: nil,
                        requestTimeout: clientTimeout
                    ))
                }
                if !preferAlternateClients, visitorDataForRequests != nil {
                    expectedTasks += 1
                    group.addTask {
                        (3, await fetchInnerTube(
                            videoID: videoID,
                            sourcePageURL: url,
                            clientName: "IOS",
                            clientHeaderID: "5",
                            clientVersion: iosClientVersion,
                            userAgent: iosClientUserAgent,
                            extraClientFields: [
                                "deviceMake": "Apple",
                                "deviceModel": "iPhone16,2",
                                "osName": "iPhone",
                                "osVersion": "18.3.2"
                            ],
                            visitorData: nil,
                            cookiesHeader: nil,
                            requestTimeout: clientTimeout
                        ))
                    }
                }
                group.addTask {
                    (4, await fetchInnerTube(
                        videoID: videoID,
                        sourcePageURL: url,
                        clientName: "IOS",
                        clientHeaderID: "5",
                        clientVersion: iosClientVersion,
                        userAgent: iosClientUserAgent,
                        extraClientFields: [
                            "deviceMake": "Apple",
                            "deviceModel": "iPhone16,2",
                            "osName": "iPhone",
                            "osVersion": "18.3.2"
                        ],
                        visitorData: preferAlternateClients ? nil : visitorDataForRequests,
                        cookiesHeader: nil,
                        requestTimeout: clientTimeout
                    ))
                }
                group.addTask {
                    (5, await fetchInnerTube(
                        videoID: videoID,
                        sourcePageURL: url,
                        clientName: "IOS_MUSIC",
                        clientHeaderID: "26",
                        clientVersion: "8.12.2",
                        userAgent: "com.google.ios.youtubemusic/8.12.2 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X; en_US)",
                        extraClientFields: [
                            "deviceMake": "Apple",
                            "deviceModel": "iPhone16,2",
                            "osName": "iPhone",
                            "osVersion": "18.3.2"
                        ],
                        visitorData: nil,
                        cookiesHeader: nil,
                        requestTimeout: clientTimeout
                    ))
                }

                await collectPhaseCandidates(in: &group, expectedTasks: expectedTasks, graceNs: phase2AGraceNs)
            }

            // 2B. Embed / TV / authenticated web clients only if native mobile/VR clients yielded no reachable streams.
            //     Read WKWebView cookies here (not before 2A) so native clients never wait on WebKit IPC.
            var resolvedCookies: String?
            if workingResults.isEmpty, !Task.isCancelled {
                if let cookiesHeader, !cookiesHeader.isEmpty {
                    resolvedCookies = cookiesHeader
                } else {
                    resolvedCookies = await BrowserYouTubeResolver.youtubeCookieHeader(timeoutSeconds: 0.7)
                }
                let signedIn = hasSignedInCookies(resolvedCookies)
                let cookiesFor2B = resolvedCookies
                let sts = await currentSignatureTimestamp()
                let embedPageURL = URL(string: "https://www.youtube.com/embed/\(videoID)") ?? url
                let tvPageURL = URL(string: "https://www.youtube.com/") ?? url

                await withTaskGroup(of: (Int, YouTubeResolvedResult?).self) { group in
                    var expectedTasks = 3
                    group.addTask {
                        (0, await fetchInnerTube(
                            videoID: videoID,
                            sourcePageURL: embedPageURL,
                            clientName: "WEB_EMBEDDED_PLAYER",
                            clientHeaderID: "56",
                            clientVersion: "1.20260301.01.00",
                            userAgent: desktopBrowserUserAgent,
                            extraClientFields: [:],
                            extraContextFields: ["thirdParty": ["embedUrl": "https://www.youtube.com/"]],
                            visitorData: nil,
                            cookiesHeader: signedIn ? cookiesFor2B : nil,
                            signatureTimestamp: sts,
                            requestTimeout: clientTimeout
                        ))
                    }
                    group.addTask {
                        (1, await fetchInnerTube(
                            videoID: videoID,
                            sourcePageURL: tvPageURL,
                            clientName: "TVHTML5_SIMPLY",
                            clientHeaderID: "75",
                            clientVersion: "1.0",
                            userAgent: "Mozilla/5.0 (ChromiumStylePlatform) Cobalt/Version",
                            extraClientFields: [:],
                            visitorData: nil,
                            cookiesHeader: signedIn ? cookiesFor2B : nil,
                            signatureTimestamp: sts,
                            requestTimeout: clientTimeout
                        ))
                    }
                    group.addTask {
                        (2, await fetchInnerTube(
                            videoID: videoID,
                            sourcePageURL: tvPageURL,
                            clientName: "TVHTML5",
                            clientHeaderID: "7",
                            clientVersion: "7.20250311.13.00",
                            userAgent: "Mozilla/5.0 (ChromiumStylePlatform) Cobalt/Version",
                            extraClientFields: [:],
                            visitorData: nil,
                            cookiesHeader: signedIn ? cookiesFor2B : nil,
                            signatureTimestamp: sts,
                            requestTimeout: clientTimeout
                        ))
                    }
                    if signedIn {
                        expectedTasks += 3
                        group.addTask {
                            (3, await fetchInnerTube(
                                videoID: videoID,
                                sourcePageURL: url,
                                clientName: "MWEB",
                                clientHeaderID: "2",
                                clientVersion: "2.20260301.01.00",
                                userAgent: WebMediaDownloader.browserUserAgent,
                                extraClientFields: ["platform": "MOBILE"],
                                visitorData: visitorDataForRequests,
                                cookiesHeader: cookiesFor2B,
                                signatureTimestamp: sts,
                                requestTimeout: clientTimeout
                            ))
                        }
                        group.addTask {
                            (4, await fetchInnerTube(
                                videoID: videoID,
                                sourcePageURL: url,
                                clientName: "WEB",
                                clientHeaderID: "1",
                                clientVersion: "2.20260301.01.00",
                                userAgent: desktopBrowserUserAgent,
                                extraClientFields: [:],
                                visitorData: visitorDataForRequests,
                                cookiesHeader: cookiesFor2B,
                                signatureTimestamp: sts,
                                requestTimeout: clientTimeout
                            ))
                        }
                        group.addTask {
                            (5, await fetchInnerTube(
                                videoID: videoID,
                                sourcePageURL: url,
                                clientName: "WEB_CREATOR",
                                clientHeaderID: "62",
                                clientVersion: "1.20260301.01.00",
                                userAgent: desktopBrowserUserAgent,
                                extraClientFields: [:],
                                visitorData: visitorDataForRequests,
                                cookiesHeader: cookiesFor2B,
                                signatureTimestamp: sts,
                                requestTimeout: clientTimeout
                            ))
                        }
                    }

                    await collectPhaseCandidates(in: &group, expectedTasks: expectedTasks, graceNs: 500_000_000)
                    if workingResults.isEmpty && signedIn {
                        await stsCache.clear()
                    }
                }
            }

            // 3. Mobile web watch + embed HTML fallback (never skip signed-out playback on bot/login messages).
            if workingResults.isEmpty, !Task.isCancelled {
                let mobileHTML = await fetchMobileWebHTML(
                    videoID: videoID,
                    sourcePageURL: url,
                    cookiesHeader: resolvedCookies,
                    referer: referer
                )
                if let vd = mobileHTML.visitorData, !vd.isEmpty {
                    await visitorCache.store(vd)
                }
                _ = await evaluateCandidate(mobileHTML.result)
            }
            if workingResults.isEmpty, !Task.isCancelled {
                let embedHTML = await fetchEmbedWebHTML(
                    videoID: videoID,
                    sourcePageURL: url,
                    cookiesHeader: resolvedCookies
                )
                _ = await evaluateCandidate(embedHTML)
            }
        }

        let chosen = !workingResults.isEmpty ? workingResults : (skipReachabilityProbe ? fallbackResults : [])
        if !chosen.isEmpty {
            let mergedStreams = orderedMergedStreams(from: chosen)
            let primaryMeta = chosen[0]
            DebugLogBuffer.shared.append("MJRM yt resolve vid=\(videoID) ok streams=\(mergedStreams.count)")
            return YouTubeResolvedResult(
                videoID: videoID,
                title: primaryMeta.title,
                author: primaryMeta.author ?? chosen.compactMap(\.author).first,
                durationSeconds: primaryMeta.durationSeconds ?? chosen.compactMap(\.durationSeconds).first,
                streams: mergedStreams,
                errorReason: nil,
                shortDescription: primaryMeta.shortDescription ?? chosen.compactMap(\.shortDescription).first,
                channelID: primaryMeta.channelID ?? chosen.compactMap(\.channelID).first
            )
        }

        DebugLogBuffer.shared.append("MJRM yt resolve vid=\(videoID) empty reason=\(lastErrorReason ?? "none")")
        return YouTubeResolvedResult(
            videoID: videoID,
            title: fallbackMeta?.title ?? "YouTube Video",
            author: fallbackMeta?.author,
            durationSeconds: fallbackMeta?.durationSeconds,
            streams: [],
            errorReason: lastErrorReason ?? "Could not resolve direct YouTube stream for this video.",
            shortDescription: fallbackMeta?.shortDescription,
            channelID: fallbackMeta?.channelID
        )
    }

    /// Checks every client's streams at the same time (they used to be checked one client after another).
    /// Results keep the order of `lists`.
    static func probeAll(
        _ lists: [[DetectedBrowserMedia]],
        preferAudio: Bool,
        check: @escaping @Sendable ([DetectedBrowserMedia], Bool) async -> [DetectedBrowserMedia] = {
            await YouTubeStreamResolver.filterReachableStreams($0, preferAudio: $1)
        }
    ) async -> [[DetectedBrowserMedia]] {
        await withTaskGroup(of: (Int, [DetectedBrowserMedia]).self) { group in
            for (i, list) in lists.enumerated() {
                group.addTask { (i, await check(list, preferAudio)) }
            }
            var out = Array(repeating: [DetectedBrowserMedia](), count: lists.count)
            for await (i, reachable) in group { out[i] = reachable }
            return out
        }
    }

    static func filterReachableStreams(
        _ streams: [DetectedBrowserMedia],
        interactiveFast: Bool = false,
        preferAudio: Bool = false
    ) async -> [DetectedBrowserMedia] {
        guard !streams.isEmpty else { return [] }

        var representativeByBucket: [ProbeBucket: DetectedBrowserMedia] = [:]
        for s in streams {
            let bucket = ProbeBucket(media: s)
            if preferAudio {
                switch bucket {
                case .adaptiveMux, .progressive:
                    continue
                case .audio, .hls:
                    break
                }
            }
            if representativeByBucket[bucket] == nil {
                representativeByBucket[bucket] = s
            }
        }
        if representativeByBucket.isEmpty {
            for s in streams {
                let bucket = ProbeBucket(media: s)
                if representativeByBucket[bucket] == nil {
                    representativeByBucket[bucket] = s
                }
            }
        }

        enum ProbeEvent {
            case outcome(ProbeBucket, Bool)
            case timeout
        }

        let probes = Array(representativeByBucket)
        var allowedBuckets = Set<ProbeBucket>()
        let maxWaitNs: UInt64 = interactiveFast ? 3_200_000_000 : 5_500_000_000
        let firstSuccessGraceNs: UInt64 = interactiveFast ? 350_000_000 : 900_000_000

        await withTaskGroup(of: ProbeEvent.self) { group in
            for (bucket, sample) in probes {
                group.addTask {
                    if let paired = sample.pairedAudioURL {
                        async let mainTask = isURLReachable(sample.url, headers: sample.customHeaders)
                        async let audioTask = isURLReachable(paired, headers: sample.customHeaders)
                        let mainOK = await mainTask
                        let audioOK = await audioTask
                        return .outcome(bucket, mainOK && audioOK)
                    }
                    let mainOK = await isURLReachable(sample.url, headers: sample.customHeaders)
                    return .outcome(bucket, mainOK)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: maxWaitNs)
                return .timeout
            }
            var completedProbes = 0
            var scheduledGrace = false
            for await event in group {
                switch event {
                case .timeout:
                    group.cancelAll()
                    return
                case .outcome(let bucket, let ok):
                    completedProbes += 1
                    if ok {
                        allowedBuckets.insert(bucket)
                        if !scheduledGrace && completedProbes < probes.count {
                            scheduledGrace = true
                            group.addTask {
                                try? await Task.sleep(nanoseconds: firstSuccessGraceNs)
                                return .timeout
                            }
                        }
                    }
                    if completedProbes >= probes.count {
                        group.cancelAll()
                        return
                    }
                }
            }
        }

        guard !allowedBuckets.isEmpty else { return [] }
        return streams.filter { allowedBuckets.contains(ProbeBucket(media: $0)) }
    }

    private static func orderedMergedStreams(from results: [YouTubeResolvedResult]) -> [DetectedBrowserMedia] {
        var progressiveHD: [DetectedBrowserMedia] = []
        var adaptiveMux: [DetectedBrowserMedia] = []
        var hls: [DetectedBrowserMedia] = []
        var progressiveSD: [DetectedBrowserMedia] = []
        var audioOnly: [DetectedBrowserMedia] = []
        var seenKeys = Set<String>()

        for res in results {
            for s in res.streams {
                let key = "\(s.url.absoluteString)|\(s.pairedAudioURL?.absoluteString ?? "")|\(s.customHeaders?["User-Agent"] ?? "")"
                guard seenKeys.insert(key).inserted else { continue }
                if s.isAudio {
                    audioOnly.append(s)
                } else if s.isHLS {
                    hls.append(s)
                } else if s.pairedAudioURL != nil {
                    adaptiveMux.append(s)
                } else if (s.qualityLabel?.contains("720p") == true) || (s.qualityLabel?.contains("1080p") == true) {
                    progressiveHD.append(s)
                } else {
                    progressiveSD.append(s)
                }
            }
        }

        return progressiveHD + adaptiveMux + hls + progressiveSD + audioOnly
    }

    static func orderedCacheStreams(from streams: [DetectedBrowserMedia]) -> [DetectedBrowserMedia] {
        let filtered = streams.filter { stream in
            guard !isUnsupportedWebMURL(stream.url),
                  !WebMediaDownloader.isSABROrUMPURL(stream.url),
                  isStreamURLUnexpired(stream.url, minRemainingSeconds: 60) else {
                return false
            }
            if let paired = stream.pairedAudioURL,
               (isUnsupportedWebMURL(paired) || WebMediaDownloader.isSABROrUMPURL(paired) || !isStreamURLUnexpired(paired, minRemainingSeconds: 60)) {
                return false
            }
            return true
        }
        let pool = filtered.isEmpty ? streams : filtered
        let videos = pool.filter { !$0.isAudio }
        let audios = pool.filter { $0.isAudio }
        return videos.isEmpty ? pool : (videos + audios)
    }

    static func isUnsupportedWebMURL(_ url: URL) -> Bool {
        let lower = url.absoluteString.lowercased()
        let decoded = (lower.removingPercentEncoding ?? lower).lowercased()
        return decoded.contains("mime=video/webm") || decoded.contains("mime=audio/webm")
    }

    /// Shared YouTube InnerTube API session (used by both `/player` and `/search`) with HTTP/3 enabled
    /// and automatic lightweight warm-up on launch, foreground, and network path changes.
    static let youtubeAPISession: URLSession = {
        let config = WebMediaDownloader.makeCookieIsolatedSessionConfiguration(
            timeoutRequest: 8,
            timeoutResource: 15,
            maxConnections: 8,
            waitsForConnectivity: true
        )
        return URLSession(configuration: config)
    }()

    static func makeYouTubeAPIRequest(url: URL, timeout: TimeInterval = 8) -> URLRequest {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.assumesHTTP3Capable = true
        return req
    }

    private final class APIWarmupController: @unchecked Sendable {
        private let lock = NSLock()
        private var started = false
        private var lastWarmAt: Date = .distantPast
        private var lastWarmPathGen: UInt64 = .max
        private var observers: [NSObjectProtocol] = []

        func ensureStarted() {
            lock.lock()
            let needsStart = !started
            if needsStart { started = true }
            lock.unlock()
            guard needsStart else { return }

            let fgObs = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.triggerWarmup(force: false)
            }
            let netObs = NotificationCenter.default.addObserver(
                forName: NetworkStatus.pathDidChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.triggerWarmup(force: true)
            }
            lock.lock()
            observers = [fgObs, netObs]
            lock.unlock()
            triggerWarmup(force: true)
        }

        func triggerWarmup(force: Bool) {
            let now = Date()
            let pathGen = NetworkStatus.shared.pathGeneration
            lock.lock()
            let shouldRun = force
                || pathGen != lastWarmPathGen
                || now.timeIntervalSince(lastWarmAt) >= 15
            if shouldRun {
                lastWarmAt = now
                lastWarmPathGen = pathGen
            }
            lock.unlock()
            guard shouldRun else { return }

            Task(priority: .utility) {
                if let url = URL(string: "https://www.youtube.com/generate_204") {
                    var req = YouTubeStreamResolver.makeYouTubeAPIRequest(url: url, timeout: 3.0)
                    req.httpMethod = "HEAD"
                    _ = try? await YouTubeStreamResolver.youtubeAPISession.data(for: req)
                }
                if await YouTubeStreamResolver.visitorCache.current() == nil {
                    _ = await YouTubeStreamResolver.fetchFreshVisitorData()
                }
                if await YouTubeStreamResolver.stsCache.current() == nil {
                    _ = await YouTubeStreamResolver.currentSignatureTimestamp()
                }
            }
        }
    }

    private static let apiWarmupController = APIWarmupController()

    static func warmYouTubeAPIIfNeeded() {
        apiWarmupController.ensureStarted()
    }

    /// Probes share the downloader's session, so the connection a probe opens is reused by the download that follows.
    private static var ephemeralProbeSession: URLSession { WebMediaDownloader.streamingProbeSession }

    static func reachabilityProbeMidOffset(forContentLength clen: Int64) -> Int64? {
        guard clen > 1_050_000 else { return nil }
        let midOffset = min(clen - 1024, max(1_150_000, clen / 2))
        return (midOffset + 1023 < clen) ? midOffset : nil
    }

    private static func isURLReachable(_ url: URL, headers: [String: String]?) async -> Bool {
        // Probe byte 0 and a past-1MiB offset (`>= 1,150,000` when `clen` allows, or `1200000-1200100` when `clen` is absent)
        // with bounded requests: YouTube CDN lets un-PO-tokened ANDROID/IOS adaptive streams read up to 1,048,575 bytes (206)
        // then hard-blocks bytes >= 1,048,576 (403), while HLS manifests (.m3u8) and unlocked streams succeed through EOF.
        if WebMediaDownloader.isSABROrUMPURL(url) {
            return false
        }
        let lower = url.absoluteString.lowercased()
        let isPlaylist = url.pathExtension.lowercased() == "m3u8" || lower.contains(".m3u8") || lower.contains("/manifest/hls")

        @Sendable
        func probeRange(_ rangeHeader: String?, allow416: Bool = false) async -> Bool {
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 4.5
            headers?.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
            if let rangeHeader {
                req.setValue(rangeHeader, forHTTPHeaderField: "Range")
            }
            do {
                let (data, resp) = try await ephemeralProbeSession.data(for: req)
                guard let http = resp as? HTTPURLResponse else { return false }
                if allow416 && http.statusCode == 416 {
                    return true
                }
                guard (200...299).contains(http.statusCode), !data.isEmpty else {
                    return false
                }
                if WebMediaDownloader.isInvalidMediaPayloadHeader(data) {
                    return false
                }
                if isPlaylist {
                    let prefix = String(data: data.prefix(512), encoding: .utf8) ?? ""
                    return prefix.contains("#EXTM3U")
                }
                return true
            } catch {
                return false
            }
        }

        let initialRange: String? = isPlaylist ? nil : "bytes=0-1023"
        if !isPlaylist, url.host?.lowercased().contains("googlevideo.com") == true {
            let clen = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name.lowercased() == "clen" })?.value
                .flatMap(Int64.init)
            if let clen {
                if let midOffset = reachabilityProbeMidOffset(forContentLength: clen) {
                    async let firstOK = probeRange(initialRange)
                    async let midOK = probeRange("bytes=\(midOffset)-\(midOffset + 1023)")
                    let head = await firstOK
                    let mid = await midOK
                    return head && mid
                }
            } else {
                // No `clen` query parameter: probe past 1 MiB to catch 1 MiB 403 cutoffs (416 is OK for <1.2 MB clips).
                async let firstOK = probeRange(initialRange)
                async let past1MiBOK = probeRange("bytes=1200000-1200100", allow416: true)
                let head = await firstOK
                let past = await past1MiBOK
                return head && past
            }
        }

        return await probeRange(initialRange)
    }

    static func parsePlayerResponseJSON(
        _ data: Data,
        videoID: String,
        sourcePageURL: URL?,
        headers: [String: String]?
    ) -> YouTubeResolvedResult? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return parsePlayerResponse(
            dict: json,
            videoID: videoID,
            sourcePageURL: sourcePageURL,
            headers: headers
        )
    }

    private static let desktopBrowserUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    static func hasSignedInCookies(_ cookiesHeader: String?) -> Bool {
        guard let cookiesHeader, !cookiesHeader.isEmpty else { return false }
        return cookiesHeader.contains("SAPISID=")
            || cookiesHeader.contains("__Secure-3PAPISID=")
            || cookiesHeader.contains("__Secure-1PAPISID=")
    }

    static func isBotCheckReason(_ reason: String?) -> Bool {
        guard let raw = reason?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        let normalized = raw
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .lowercased()
        return normalized.contains("not a bot")
            || normalized.contains("confirm you're not")
            || normalized.contains("unusual traffic")
            || normalized.contains("automated")
            || normalized.contains("captcha")
    }

    static func userFacingStreamErrorMessage(
        _ rawReason: String?,
        fallback: String = "Could not load stream for this video."
    ) -> String {
        guard let trimmed = rawReason?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return fallback
        }
        if isBotCheckReason(trimmed) || isLoginOrAgeGateReason(trimmed) || isAgeOrLoginRestrictedReason(trimmed) {
            return fallback
        }
        let normalized = trimmed
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .lowercased()
        if normalized.contains("sign in") || normalized.contains("login") || normalized.contains("age") || normalized.contains("bot") {
            return fallback
        }
        return trimmed
    }

    static func isLoginOrAgeGateReason(_ reason: String?) -> Bool {
        guard let lower = reason?.lowercased(), !lower.isEmpty else { return false }
        return lower.contains("sign in")
            || lower.contains("inappropriate")
            || lower.contains("confirm your age")
            || lower.contains("age")
            || lower.contains("login")
    }

    private static func sapisidAuthHeaders(cookiesHeader: String?, origin: String) -> [String: String] {
        guard let cookiesHeader, !cookiesHeader.isEmpty else { return [:] }
        var cookiesByName: [String: String] = [:]
        for pair in cookiesHeader.split(separator: ";") {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let name = pair[..<eq].trimmingCharacters(in: .whitespacesAndNewlines)
            let val = pair[pair.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !val.isEmpty {
                cookiesByName[name] = val
            }
        }

        let ts = Int(Date().timeIntervalSince1970)
        var tokens: [String] = []
        let mappings: [(cookie: String, scheme: String)] = [
            ("SAPISID", "SAPISIDHASH"),
            ("__Secure-1PAPISID", "SAPISID1PHASH"),
            ("__Secure-3PAPISID", "SAPISID3PHASH")
        ]
        for entry in mappings {
            guard let secret = cookiesByName[entry.cookie], !secret.isEmpty else { continue }
            let input = "\(ts) \(secret) \(origin)"
            let digest = Insecure.SHA1.hash(data: Data(input.utf8))
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            tokens.append("\(entry.scheme) \(ts)_\(hex)")
        }
        if tokens.isEmpty, let fallback = cookiesByName["__Secure-3PAPISID"] ?? cookiesByName["SAPISID"] {
            let input = "\(ts) \(fallback) \(origin)"
            let digest = Insecure.SHA1.hash(data: Data(input.utf8))
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            tokens.append("SAPISIDHASH \(ts)_\(hex)")
        }
        guard !tokens.isEmpty else { return [:] }
        return [
            "Authorization": tokens.joined(separator: " "),
            "X-Origin": origin,
            "X-Goog-AuthUser": "0"
        ]
    }

    private actor SignatureTimestampCache {
        private static let defaultsValueKey = "musicplayer.yt.sts.value"
        private static let defaultsDateKey = "musicplayer.yt.sts.date"
        private static let ttlSeconds: TimeInterval = 48 * 3600 // 48 hours
        private var cached: (sts: Int, fetchedAt: Date)?

        init() {
            let defaults = UserDefaults.standard
            let val = defaults.integer(forKey: Self.defaultsValueKey)
            if val > 10000, let ts = defaults.object(forKey: Self.defaultsDateKey) as? Double {
                let dt = Date(timeIntervalSince1970: ts)
                if Date().timeIntervalSince(dt) < Self.ttlSeconds {
                    cached = (val, dt)
                }
            }
        }

        func current() -> Int? {
            guard let cached, Date().timeIntervalSince(cached.fetchedAt) < Self.ttlSeconds else { return nil }
            return cached.sts
        }

        func store(_ sts: Int) {
            let now = Date()
            cached = (sts, now)
            let defaults = UserDefaults.standard
            defaults.set(sts, forKey: Self.defaultsValueKey)
            defaults.set(now.timeIntervalSince1970, forKey: Self.defaultsDateKey)
        }

        func clear() {
            cached = nil
            let defaults = UserDefaults.standard
            defaults.removeObject(forKey: Self.defaultsValueKey)
            defaults.removeObject(forKey: Self.defaultsDateKey)
        }
    }

    private static let stsCache = SignatureTimestampCache()

    private static func currentSignatureTimestamp() async -> Int? {
        if let existing = await stsCache.current() {
            return existing
        }
        guard let embedURL = URL(string: "https://www.youtube.com/embed/dQw4w9WgXcQ") else { return nil }
        var req = makeYouTubeAPIRequest(url: embedURL, timeout: 4.0)
        req.setValue(desktopBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (htmlData, _) = try? await youtubeAPISession.data(for: req),
              let html = String(data: htmlData, encoding: .utf8),
              let jsMatch = html.range(of: #""jsUrl"\s*:\s*"([^"]+)""#, options: .regularExpression) else {
            return nil
        }
        let quoted = String(html[jsMatch])
        guard let lastQuote = quoted.dropLast().lastIndex(of: "\"") else { return nil }
        let rawPath = String(quoted[quoted.index(after: lastQuote)..<quoted.index(before: quoted.endIndex)])
            .replacingOccurrences(of: "\\/", with: "/")
        let jsURLString = rawPath.hasPrefix("http") ? rawPath : "https://www.youtube.com\(rawPath)"
        guard let jsURL = URL(string: jsURLString) else { return nil }
        var jsReq = makeYouTubeAPIRequest(url: jsURL, timeout: 5.0)
        jsReq.setValue(desktopBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (jsData, _) = try? await youtubeAPISession.data(for: jsReq),
              let jsText = String(data: jsData, encoding: .utf8),
              let stsRange = jsText.range(of: #"signatureTimestamp\s*:\s*(\d+)"#, options: .regularExpression) else {
            return nil
        }
        let digits = jsText[stsRange].components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
        if let val = Int(digits), val > 10000 {
            await stsCache.store(val)
            return val
        }
        return nil
    }

    private static func fetchInnerTubeIfEnabled(
        _ enabled: Bool,
        videoID: String,
        sourcePageURL: URL,
        clientName: String,
        clientHeaderID: String,
        clientVersion: String,
        userAgent: String,
        extraClientFields: [String: Any],
        visitorData: String?,
        cookiesHeader: String?,
        signatureTimestamp: Int? = nil
    ) async -> YouTubeResolvedResult? {
        guard enabled else { return nil }
        return await fetchInnerTube(
            videoID: videoID,
            sourcePageURL: sourcePageURL,
            clientName: clientName,
            clientHeaderID: clientHeaderID,
            clientVersion: clientVersion,
            userAgent: userAgent,
            extraClientFields: extraClientFields,
            visitorData: visitorData,
            cookiesHeader: cookiesHeader,
            signatureTimestamp: signatureTimestamp
        )
    }

    private static func fetchInnerTube(
        videoID: String,
        sourcePageURL: URL,
        clientName: String,
        clientHeaderID: String,
        clientVersion: String,
        userAgent: String,
        extraClientFields: [String: Any],
        extraContextFields: [String: Any] = [:],
        visitorData: String?,
        cookiesHeader: String?,
        signatureTimestamp: Int? = nil,
        requestTimeout: TimeInterval = 8
    ) async -> YouTubeResolvedResult? {
        guard let dict = await fetchInnerTubePlayerDict(
            videoID: videoID,
            clientName: clientName,
            clientHeaderID: clientHeaderID,
            clientVersion: clientVersion,
            userAgent: userAgent,
            extraClientFields: extraClientFields,
            extraContextFields: extraContextFields,
            visitorData: visitorData,
            cookiesHeader: cookiesHeader,
            signatureTimestamp: signatureTimestamp,
            requestTimeout: requestTimeout
        ) else {
            return nil
        }

        let isWebClient = clientName == "WEB"
            || clientName == "MWEB"
            || clientName == "WEB_REMIX"
            || clientName == "TVHTML5"
            || clientName == "WEB_EMBEDDED_PLAYER"
            || clientName == "TVHTML5_SIMPLY_EMBEDDED_PLAYER"
        var headers = ["User-Agent": userAgent]
        if isWebClient, let cookiesHeader, !cookiesHeader.isEmpty {
            headers["Cookie"] = cookiesHeader
        }
        return parsePlayerResponse(
            dict: dict,
            videoID: videoID,
            sourcePageURL: sourcePageURL,
            headers: headers,
            includeReferer: isWebClient
        )
    }

    private static func fetchInnerTubePlayerDict(
        videoID: String,
        clientName: String,
        clientHeaderID: String,
        clientVersion: String,
        userAgent: String,
        extraClientFields: [String: Any],
        extraContextFields: [String: Any] = [:],
        visitorData: String?,
        cookiesHeader: String?,
        signatureTimestamp: Int? = nil,
        requestTimeout: TimeInterval = 8
    ) async -> [String: Any]? {
        let baseHost = clientName == "MWEB" ? "https://m.youtube.com" : ((clientName == "WEB_REMIX" || clientName == "IOS_MUSIC") ? "https://music.youtube.com" : "https://www.youtube.com")
        guard let apiURL = URL(string: "\(baseHost)/youtubei/v1/player?prettyPrint=false") else {
            return nil
        }

        var clientObj: [String: Any] = [
            "clientName": clientName,
            "clientVersion": clientVersion,
            "hl": "en",
            "gl": "US"
        ]
        if let visitorData, !visitorData.isEmpty {
            clientObj["visitorData"] = visitorData
        }
        extraClientFields.forEach { clientObj[$0.key] = $0.value }

        var contextObj: [String: Any] = ["client": clientObj]
        extraContextFields.forEach { contextObj[$0.key] = $0.value }

        var bodyDict: [String: Any] = [
            "videoId": videoID,
            "context": contextObj,
            "contentCheckOk": true,
            "racyCheckOk": true
        ]
        if let signatureTimestamp {
            bodyDict["playbackContext"] = [
                "contentPlaybackContext": [
                    "html5Preference": "HTML5_PREF_WANTS",
                    "signatureTimestamp": signatureTimestamp
                ]
            ]
        }
        guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyDict) else {
            return nil
        }

        var req = makeYouTubeAPIRequest(url: apiURL, timeout: requestTimeout)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(baseHost, forHTTPHeaderField: "Origin")
        req.setValue("\(baseHost)/", forHTTPHeaderField: "Referer")
        req.setValue(clientHeaderID, forHTTPHeaderField: "X-YouTube-Client-Name")
        req.setValue(clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        if let visitorData, !visitorData.isEmpty {
            req.setValue(visitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
        }
        if let cookiesHeader, !cookiesHeader.isEmpty {
            req.setValue(cookiesHeader, forHTTPHeaderField: "Cookie")
            let authHeaders = sapisidAuthHeaders(cookiesHeader: cookiesHeader, origin: baseHost)
            authHeaders.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        }

        guard let (data, resp) = try? await youtubeAPISession.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return dict
    }

    struct CaptionTrack {
        let baseURL: URL
        let languageCode: String
        let name: String
    }

    /// Fetches creator-uploaded (non-ASR) timed subtitle tracks from YouTube player metadata.
    static func fetchCreatorCaptionTracks(videoID: String) async -> [CaptionTrack] {
        let trimmedID = videoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return [] }

        let visitorData = await visitorCache.current()
        let iosDict = await fetchInnerTubePlayerDict(
            videoID: trimmedID,
            clientName: "IOS",
            clientHeaderID: "5",
            clientVersion: iosClientVersion,
            userAgent: iosClientUserAgent,
            extraClientFields: [
                "deviceMake": "Apple",
                "deviceModel": "iPhone16,2",
                "osName": "iPhone",
                "osVersion": "18.3.2"
            ],
            visitorData: visitorData,
            cookiesHeader: nil
        )
        let dict: [String: Any]?
        if let iosDict,
           ((iosDict["captions"] as? [String: Any])?["playerCaptionsTracklistRenderer"] as? [String: Any]) != nil {
            dict = iosDict
        } else {
            dict = await fetchInnerTubePlayerDict(
                videoID: trimmedID,
                clientName: "ANDROID",
                clientHeaderID: "3",
                clientVersion: androidClientVersion,
                userAgent: androidClientUserAgent,
                extraClientFields: ["androidSdkVersion": 34],
                visitorData: visitorData,
                cookiesHeader: nil
            )
        }

        let captions = (dict?["captions"] as? [String: Any])?["playerCaptionsTracklistRenderer"] as? [String: Any]
        guard let rawTracks = captions?["captionTracks"] as? [[String: Any]] else {
            return []
        }

        return rawTracks.compactMap { entry in
            // Skip auto-generated speech recognition ("asr") to avoid misheard lyrics
            if (entry["kind"] as? String)?.lowercased() == "asr" {
                return nil
            }
            guard let urlStr = entry["baseUrl"] as? String,
                  let url = URL(string: urlStr) else {
                return nil
            }
            let lang = (entry["languageCode"] as? String) ?? ""
            let nameDict = entry["name"] as? [String: Any]
            let runs = nameDict?["runs"] as? [[String: Any]]
            let name = (nameDict?["simpleText"] as? String)
                ?? (runs?.first?["text"] as? String)
                ?? lang
            return CaptionTrack(baseURL: url, languageCode: lang, name: name)
        }
    }

    private static func fetchMobileWebHTML(
        videoID: String,
        sourcePageURL: URL,
        cookiesHeader: String?,
        referer: String?
    ) async -> (result: YouTubeResolvedResult?, visitorData: String?) {
        guard let watchURL = URL(string: "https://m.youtube.com/watch?v=\(videoID)") else {
            return (nil, nil)
        }
        var req = makeYouTubeAPIRequest(url: watchURL, timeout: 8)
        req.setValue(WebMediaDownloader.browserUserAgent, forHTTPHeaderField: "User-Agent")
        let effectiveCookies: String
        if let cookiesHeader, !cookiesHeader.isEmpty {
            effectiveCookies = cookiesHeader
        } else {
            effectiveCookies = "CONSENT=YES+cb.20210328-17-p0.en+FX+299; SOCS=CAESEwgDEgk0ODE3Nzk3MjQaAmVuIAEaBgiA_LyaBg"
        }
        req.setValue(effectiveCookies, forHTTPHeaderField: "Cookie")
        if let referer, !referer.isEmpty {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }

        guard let (data, resp) = try? await youtubeAPISession.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return (nil, nil)
        }

        let extractedVD = extractVisitorData(fromHTML: html)
        guard let playerDict = extractPlayerResponseFromHTML(html) else {
            return (nil, extractedVD)
        }

        var headers = ["User-Agent": WebMediaDownloader.browserUserAgent, "Referer": watchURL.absoluteString]
        if let cookiesHeader, !cookiesHeader.isEmpty {
            headers["Cookie"] = cookiesHeader
        }
        let parsed = parsePlayerResponse(
            dict: playerDict,
            videoID: videoID,
            sourcePageURL: sourcePageURL,
            headers: headers
        )
        let responseVD = ((playerDict["responseContext"] as? [String: Any])?["visitorData"] as? String) ?? extractedVD
        return (parsed, responseVD)
    }

    private static func fetchEmbedWebHTML(
        videoID: String,
        sourcePageURL: URL,
        cookiesHeader: String?
    ) async -> YouTubeResolvedResult? {
        guard let embedURL = URL(string: "https://www.youtube.com/embed/\(videoID)") else {
            return nil
        }
        var req = makeYouTubeAPIRequest(url: embedURL, timeout: 7)
        req.setValue(desktopBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
        if let cookiesHeader, !cookiesHeader.isEmpty {
            req.setValue(cookiesHeader, forHTTPHeaderField: "Cookie")
        } else {
            req.setValue("CONSENT=YES+cb.20210328-17-p0.en+FX+299; SOCS=CAESEwgDEgk0ODE3Nzk3MjQaAmVuIAEaBgiA_LyaBg", forHTTPHeaderField: "Cookie")
        }
        guard let (data, resp) = try? await youtubeAPISession.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
              let playerDict = extractPlayerResponseFromHTML(html) else {
            return nil
        }
        var headers = ["User-Agent": desktopBrowserUserAgent, "Referer": embedURL.absoluteString]
        if let cookiesHeader, !cookiesHeader.isEmpty {
            headers["Cookie"] = cookiesHeader
        }
        return parsePlayerResponse(
            dict: playerDict,
            videoID: videoID,
            sourcePageURL: sourcePageURL,
            headers: headers
        )
    }

    private static func extractVisitorData(fromHTML html: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #""visitorData"\s*:\s*"([^"]+)""#),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html) else {
            return nil
        }
        return String(html[range])
    }

    private static func extractPlayerResponseFromHTML(_ html: String) -> [String: Any]? {
        let markers = ["ytInitialPlayerResponse = ", "var ytInitialPlayerResponse = "]
        for marker in markers {
            guard let range = html.range(of: marker) else { continue }
            guard let jsonStart = html[range.upperBound...].firstIndex(of: "{") else { continue }
            if let slice = balancedJSONObject(in: html, startingAt: jsonStart),
               let data = slice.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return dict
            }
        }
        return nil
    }

    private static func balancedJSONObject(in text: String, startingAt start: String.Index) -> String? {
        var depth = 0
        var inString = false
        var escaped = false
        var idx = start
        while idx < text.endIndex {
            let ch = text[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" && inString {
                escaped = true
            } else if ch == "\"" {
                inString.toggle()
            } else if !inString {
                if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return String(text[start...idx])
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func parsePlayerResponse(
        dict: [String: Any],
        videoID: String,
        sourcePageURL: URL?,
        headers: [String: String]?,
        includeReferer: Bool = true
    ) -> YouTubeResolvedResult {
        let videoDetails = dict["videoDetails"] as? [String: Any]
        if let payloadVideoID = (videoDetails?["videoId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !payloadVideoID.isEmpty,
           payloadVideoID != videoID {
            return YouTubeResolvedResult(
                videoID: videoID,
                title: "YouTube Video",
                author: nil,
                durationSeconds: nil,
                streams: [],
                errorReason: "Mismatched video payload (\(payloadVideoID))."
            )
        }
        let rawTitle = (videoDetails?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false ? rawTitle! : "YouTube Video")
        let author = (videoDetails?["author"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let shortDescription = (videoDetails?["shortDescription"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let channelID = (videoDetails?["channelId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let durStr = videoDetails?["lengthSeconds"] as? String
        let durNum = videoDetails?["lengthSeconds"] as? NSNumber
        let rawDur = durNum?.doubleValue ?? durStr.flatMap(Double.init)
        let durationSeconds: Double? = (rawDur?.isFinite == true && (rawDur ?? 0) > 0) ? rawDur : nil

        let playability = dict["playabilityStatus"] as? [String: Any]
        let status = playability?["status"] as? String
        let reason = playability?["reason"] as? String
        let isPlayableStatus = (status == nil || status == "OK")

        guard isPlayableStatus, let streamingData = dict["streamingData"] as? [String: Any] else {
            return YouTubeResolvedResult(
                videoID: videoID,
                title: title,
                author: author,
                durationSeconds: durationSeconds,
                streams: [],
                errorReason: (status != "OK" ? reason : nil) ?? "No playable streams exposed for this video.",
                shortDescription: shortDescription,
                channelID: channelID
            )
        }

        var progressiveHD: [DetectedBrowserMedia] = []
        var progressiveSD: [DetectedBrowserMedia] = []
        var adaptiveHD: [DetectedBrowserMedia] = []
        var hlsStreams: [DetectedBrowserMedia] = []
        var audioOnlyStreams: [DetectedBrowserMedia] = []
        let refererStr: String? = includeReferer ? (sourcePageURL?.absoluteString ?? "https://m.youtube.com/watch?v=\(videoID)") : nil

        // Progressive muxed MP4s (Video + Audio together: e.g. 720p, 360p)
        if let formats = streamingData["formats"] as? [[String: Any]] {
            let parsed = formats.compactMap { fmt -> (height: Int, bitrate: Int, url: URL, label: String)? in
                guard let urlStr = fmt["url"] as? String,
                      let streamURL = URL(string: urlStr),
                      !WebMediaDownloader.isSABROrUMPURL(streamURL) else {
                    return nil
                }
                let height = (fmt["height"] as? NSNumber)?.intValue ?? 0
                let bitrate = (fmt["bitrate"] as? NSNumber)?.intValue ?? 0
                let qLabel = (fmt["qualityLabel"] as? String) ?? (height > 0 ? "\(height)p" : "MP4")
                return (height, bitrate, streamURL, "\(qLabel) MP4")
            }.sorted {
                if $0.height != $1.height { return $0.height > $1.height }
                return $0.bitrate > $1.bitrate
            }

            for item in parsed {
                let media = DetectedBrowserMedia(
                    url: item.url,
                    pairedAudioURL: nil,
                    isHLS: false,
                    isAudio: false,
                    title: title,
                    author: author,
                    qualityLabel: item.label,
                    referer: refererStr,
                    customHeaders: headers,
                    durationSeconds: durationSeconds,
                    isActivelyPlaying: true
                )
                if item.height >= 720 {
                    progressiveHD.append(media)
                } else {
                    progressiveSD.append(media)
                }
            }
        }

        // HLS multi-quality manifest (may include separate #EXT-X-MEDIA audio groups)
        if let hlsStr = streamingData["hlsManifestUrl"] as? String,
           let hlsURL = URL(string: hlsStr),
           !WebMediaDownloader.isSABROrUMPURL(hlsURL) {
            hlsStreams.append(
                DetectedBrowserMedia(
                    url: hlsURL,
                    pairedAudioURL: nil,
                    isHLS: true,
                    isAudio: false,
                    title: title,
                    author: author,
                    qualityLabel: "HLS Multi-Quality",
                    referer: refererStr,
                    customHeaders: headers,
                    durationSeconds: durationSeconds,
                    isActivelyPlaying: true
                )
            )
        }

        // Adaptive H.264/HEVC Video + Best Original Stereo AAC-LC M4A Audio
        if let adaptive = streamingData["adaptiveFormats"] as? [[String: Any]] {
            let sortedAudio = adaptive.compactMap { fmt -> (isOriginalDefault: Bool, isStereo: Bool, isAACLC: Bool, isAAC: Bool, bitrate: Int, url: URL, ext: String, label: String)? in
                guard let mime = (fmt["mimeType"] as? String)?.lowercased(),
                      mime.contains("audio/mp4"),
                      let urlStr = fmt["url"] as? String,
                      let audioURL = URL(string: urlStr),
                      !WebMediaDownloader.isSABROrUMPURL(audioURL) else {
                    return nil
                }
                // Check multi-language / auto-dubbed audioTrack metadata so we always pick the original song
                // rather than an AI foreign dub or Audio Description track.
                let audioTrack = fmt["audioTrack"] as? [String: Any]
                let trackDisplay = (audioTrack?["displayName"] as? String)?.lowercased() ?? ""
                let trackID = (audioTrack?["id"] as? String)?.lowercased() ?? ""
                let isDescriptive = trackDisplay.contains("descriptive") || trackDisplay.contains("description") || trackID.contains(".2")
                let isExplicitDefault = (audioTrack?["audioIsDefault"] as? Bool) == true
                let isOriginalDefault: Bool = {
                    if isDescriptive { return false }
                    if audioTrack == nil { return true }
                    return isExplicitDefault || trackDisplay.contains("original")
                }()

                let channels = (fmt["audioChannels"] as? NSNumber)?.intValue ?? 2
                let isStereo = channels <= 2
                let isDolby = mime.contains("ec-3") || mime.contains("ac-3")
                let isAAC = !isDolby && (mime.contains("mp4a") || !mime.contains("codecs="))
                // Prefer AAC-LC (mp4a.40.2, e.g. itag 140) over HE-AAC v1/v2 SBR (mp4a.40.5 / mp4a.40.29)
                // and over 5.1 Dolby EC-3/AC-3 for full fidelity and native AVAudioFile accuracy.
                let isAACLC = isAAC && !mime.contains("mp4a.40.5") && !mime.contains("mp4a.40.29")
                let bitrate = (fmt["bitrate"] as? NSNumber)?.intValue ?? 0
                let kbps = bitrate > 0 ? "\(bitrate / 1000)kbps" : ""
                let label = kbps.isEmpty ? "Audio (.m4a)" : "Audio .m4a (\(kbps))"
                return (isOriginalDefault, isStereo, isAACLC, isAAC, bitrate, audioURL, "m4a", label)
            }.sorted {
                if $0.isOriginalDefault != $1.isOriginalDefault { return $0.isOriginalDefault && !$1.isOriginalDefault }
                if $0.isAAC != $1.isAAC { return $0.isAAC && !$1.isAAC }
                if $0.isStereo != $1.isStereo { return $0.isStereo && !$1.isStereo }
                if $0.isAACLC != $1.isAACLC { return $0.isAACLC && !$1.isAACLC }
                return $0.bitrate > $1.bitrate
            }
            let bestAudio = sortedAudio.first

            let adaptiveVideos = adaptive.compactMap { fmt -> (height: Int, isAVC: Bool, bitrate: Int, url: URL, label: String)? in
                guard let mime = (fmt["mimeType"] as? String)?.lowercased(),
                      mime.contains("video/mp4"),
                      !mime.contains("av01"),
                      !mime.contains("vp09"),
                      !mime.contains("vp9"),
                      !mime.contains("vp08"),
                      let urlStr = fmt["url"] as? String,
                      let videoURL = URL(string: urlStr),
                      !WebMediaDownloader.isSABROrUMPURL(videoURL) else {
                    return nil
                }
                let height = (fmt["height"] as? NSNumber)?.intValue ?? 0
                let bitrate = (fmt["bitrate"] as? NSNumber)?.intValue ?? 0
                let isAVC = mime.contains("avc1")
                let qLabel = (fmt["qualityLabel"] as? String) ?? (height > 0 ? "\(height)p" : "HD")
                return (height, isAVC, bitrate, videoURL, "\(qLabel) MP4 (Muxed HD)")
            }.sorted {
                if $0.height != $1.height {
                    // Prefer resolutions <= 1080p first (hardware H.264 & fast offline cache), highest first
                    let lhsCap = $0.height <= 1080 ? $0.height : (1080 - ($0.height / 100))
                    let rhsCap = $1.height <= 1080 ? $1.height : (1080 - ($1.height / 100))
                    if lhsCap != rhsCap { return lhsCap > rhsCap }
                }
                if $0.isAVC != $1.isAVC { return $0.isAVC && !$1.isAVC }
                return $0.bitrate > $1.bitrate
            }

            if let bestAudio {
                // Pair top H.264/MP4 adaptive streams with best M4A audio (including 360p/240p videos)
                for v in adaptiveVideos.prefix(3) {
                    adaptiveHD.append(
                        DetectedBrowserMedia(
                            url: v.url,
                            pairedAudioURL: bestAudio.url,
                            isHLS: false,
                            isAudio: false,
                            title: title,
                            author: author,
                            qualityLabel: v.label,
                            referer: refererStr,
                            customHeaders: headers,
                            durationSeconds: durationSeconds,
                            isActivelyPlaying: true
                        )
                    )
                }

                // Standalone M4A audio options (primary high-bitrate + backup lower-bitrate M4A for cellular resilience)
                for audioItem in sortedAudio.prefix(2) {
                    audioOnlyStreams.append(
                        DetectedBrowserMedia(
                            url: audioItem.url,
                            pairedAudioURL: nil,
                            isHLS: false,
                            isAudio: true,
                            title: title,
                            author: author,
                            qualityLabel: audioItem.label,
                            referer: refererStr,
                            customHeaders: headers,
                            durationSeconds: durationSeconds,
                            isActivelyPlaying: false
                        )
                    )
                }
            }
        }

        let streams = progressiveHD + adaptiveHD + hlsStreams + progressiveSD + audioOnlyStreams

        return YouTubeResolvedResult(
            videoID: videoID,
            title: title,
            author: author,
            durationSeconds: durationSeconds,
            streams: streams,
            errorReason: streams.isEmpty ? reason : nil,
            shortDescription: shortDescription,
            channelID: channelID
        )
    }

    // MARK: - Age-Restricted / Confirm-Age Resilient Alternate Resolution

    static func isAgeOrLoginRestrictedReason(_ reason: String?) -> Bool {
        guard let lower = reason?.lowercased(), !lower.isEmpty else { return false }
        return lower.contains("confirm your age")
            || lower.contains("sign in")
            || lower.contains("inappropriate")
            || lower.contains("age")
            || lower.contains("login_required")
    }

    private actor SoundCloudClientIDCache {
        private var cached: (id: String, fetchedAt: Date)?

        func current() -> String? {
            guard let cached, Date().timeIntervalSince(cached.fetchedAt) < 3600 else { return nil }
            return cached.id
        }

        func store(_ id: String) {
            cached = (id, Date())
        }

        func clear() {
            cached = nil
        }
    }

    private static let scClientCache = SoundCloudClientIDCache()

    /// Unified signed-out-friendly resolver:
    /// 1) Direct InnerTube clients -> 2) Built-in WKWebView only when cookies exist or gate isn't a signed-out login wall
    /// -> 3) Verified unrestricted YouTube/SoundCloud alternate match.
    static func resolveStreamsWithUnrestrictedFallback(
        for watchURL: URL,
        videoID: String,
        titleHint: String? = nil,
        authorHint: String? = nil,
        durationHint: Double? = nil,
        cookiesHeader: String? = nil,
        referer: String? = nil,
        visitorData: String? = nil,
        skipReachabilityProbe: Bool = false,
        allowBrowserResolver: Bool = true,
        bypassCache: Bool = false,
        interactiveFast: Bool = false,
        preferAudio: Bool = false,
        preferAlternateClients: Bool = false,
        allowAlternateUploadFallback: Bool = true
    ) async -> YouTubeResolvedResult? {
        var resolved = await resolveStreams(
            for: watchURL,
            cookiesHeader: cookiesHeader,
            referer: referer,
            visitorData: visitorData,
            skipReachabilityProbe: skipReachabilityProbe,
            bypassCache: bypassCache,
            interactiveFast: interactiveFast,
            preferAudio: preferAudio,
            preferAlternateClients: preferAlternateClients
        )
        if let res = resolved, !res.streams.isEmpty {
            return res
        }

        if allowBrowserResolver,
           let browserResolved = await BrowserYouTubeResolver.shared.resolveStreamsInBrowser(
               videoID: videoID,
               priorityLockTimeout: interactiveFast ? 1.5 : 3.0,
               highPriority: interactiveFast,
               maxWaitSeconds: interactiveFast ? 7.5 : nil
           ) {
            if !browserResolved.result.streams.isEmpty {
                return browserResolved.result
            }
            if resolved == nil || resolved?.title == "YouTube Video" {
                resolved = browserResolved.result
            }
        }

        if allowAlternateUploadFallback,
           let unrestricted = await resolveAgeRestrictedFallback(
               videoID: videoID,
               title: resolved?.title ?? titleHint,
               author: resolved?.author ?? authorHint,
               durationSeconds: resolved?.durationSeconds ?? durationHint
           ), !unrestricted.streams.isEmpty {
            return unrestricted
        }
        return resolved
    }

    /// Resolves a verified equivalent public stream (alternate non-restricted upload or SoundCloud match)
    /// when YouTube blocks a track behind an age-restriction / sign-in wall so playback & caching proceed signed out.
    static func resolveAgeRestrictedFallback(
        videoID: String,
        title: String?,
        author: String?,
        durationSeconds: Double?
    ) async -> YouTubeResolvedResult? {
        let publicMeta = await fetchPublicVideoMetadata(videoID: videoID)
        let effectiveTitle: String = {
            if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines),
               !t.isEmpty,
               t.caseInsensitiveCompare("YouTube Video") != .orderedSame {
                return t
            }
            return publicMeta.title ?? "YouTube Video"
        }()
        let effectiveAuthor = (author?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? author
            : publicMeta.author
        let effectiveDuration = durationSeconds ?? publicMeta.durationSeconds

        guard effectiveTitle.caseInsensitiveCompare("YouTube Video") != .orderedSame,
              !effectiveTitle.isEmpty else {
            return nil
        }

        let queries = buildAlternateSearchQueries(rawTitle: effectiveTitle, author: effectiveAuthor)
        guard !queries.isEmpty else { return nil }

        let targetArtistTokens = expectedArtistTokens(rawTitle: effectiveTitle, author: effectiveAuthor)

        // Race unrestricted YouTube reuploads & SoundCloud catalog concurrently for speed.
        async let altYTTask = resolveNonRestrictedYouTubeAlternative(
            excludingVideoID: videoID,
            queries: queries,
            targetTitle: effectiveTitle,
            targetArtistTokens: targetArtistTokens,
            targetDuration: effectiveDuration
        )
        async let scTask = resolveSoundCloudAlternateStream(
            queries: queries,
            targetTitle: effectiveTitle,
            targetAuthor: effectiveAuthor,
            targetArtistTokens: targetArtistTokens,
            targetDuration: effectiveDuration
        )

        if let altYT = await altYTTask, !altYT.streams.isEmpty {
            return YouTubeResolvedResult(
                videoID: videoID,
                title: effectiveTitle,
                author: effectiveAuthor ?? altYT.author,
                durationSeconds: altYT.durationSeconds ?? effectiveDuration,
                streams: altYT.streams,
                errorReason: nil
            )
        }

        if let scStreams = await scTask, !scStreams.isEmpty {
            return YouTubeResolvedResult(
                videoID: videoID,
                title: effectiveTitle,
                author: effectiveAuthor,
                durationSeconds: scStreams.first?.durationSeconds ?? effectiveDuration,
                streams: scStreams,
                errorReason: nil
            )
        }

        return nil
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstRegexCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    private static func fetchPublicVideoMetadata(videoID: String) async -> (title: String?, author: String?, durationSeconds: Double?) {
        async let oembedTask: (title: String?, author: String?) = {
            let endpoints = [
                "https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=\(videoID)&format=json",
                "https://noembed.com/embed?url=https://www.youtube.com/watch?v=\(videoID)"
            ]
            for endpoint in endpoints {
                guard let oembedURL = URL(string: endpoint) else { continue }
                var req = URLRequest(url: oembedURL)
                req.timeoutInterval = 3.5
                req.setValue(desktopBrowserUserAgent, forHTTPHeaderField: "User-Agent")
                guard let (data, resp) = try? await URLSession.shared.data(for: req),
                      let http = resp as? HTTPURLResponse,
                      (200...299).contains(http.statusCode),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawTitle = (obj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawTitle.isEmpty else {
                    continue
                }
                let t = decodeHTMLEntities(rawTitle)
                let a = (obj["author_name"] as? String).map(decodeHTMLEntities)
                return (t, a?.isEmpty == false ? a : nil)
            }
            return (nil, nil)
        }()

        async let htmlTask: (title: String?, durationSeconds: Double?) = {
            guard let watchURL = URL(string: "https://www.youtube.com/watch?v=\(videoID)") else {
                return (nil, nil)
            }
            var req = URLRequest(url: watchURL)
            req.timeoutInterval = 4.5
            req.setValue(desktopBrowserUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("CONSENT=YES+cb.20210328-17-p0.en+FX+299", forHTTPHeaderField: "Cookie")
            guard let (data, _) = try? await URLSession.shared.data(for: req),
                  let html = String(data: data, encoding: .utf8) else {
                return (nil, nil)
            }
            var dur: Double?
            if let digits = firstRegexCapture(#""lengthSeconds"\s*:\s*"(\d+)""#, in: html),
               let sec = Double(digits), sec > 0 {
                dur = sec
            }
            var fallbackTitle: String? = firstRegexCapture(#"<meta\s+property="og:title"\s+content="([^"]+)""#, in: html)
                ?? firstRegexCapture(#"<meta\s+name="title"\s+content="([^"]+)""#, in: html)
                ?? firstRegexCapture(#""title"\s*:\s*"([^"]+)""#, in: html)
            if fallbackTitle == nil,
               let docTitle = firstRegexCapture(#"<title>([^<]+)</title>"#, in: html) {
                let stripped = docTitle.replacingOccurrences(of: " - YouTube", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !stripped.isEmpty, stripped.caseInsensitiveCompare("YouTube") != .orderedSame {
                    fallbackTitle = stripped
                }
            }
            return (fallbackTitle.map(decodeHTMLEntities), dur)
        }()

        let (oe, hm) = await (oembedTask, htmlTask)
        let title = (oe.title?.isEmpty == false) ? oe.title : hm.title
        return (title, oe.author, hm.durationSeconds)
    }

    private static func normalizedWordTokens(_ text: String) -> [String] {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        let replaced = folded.replacingOccurrences(of: "$", with: "s")
        let stopWords: Set<String> = [
            "the", "and", "with", "feat", "ft", "featuring", "official", "video", "audio",
            "music", "lyrics", "lyric", "visualizer", "hd", "hq", "4k", "prod", "by", "full", "stream",
            "explicit", "unrated", "uncensored", "dirty", "clean", "version", "ver", "edition",
            "topic", "vevo", "channel", "original", "remaster", "remastered", "short", "film",
            "directors", "director", "cut", "mv", "listen", "online", "for", "free", "on", "soundcloud"
        ]
        let rawTokens = replaced.components(separatedBy: CharacterSet.alphanumerics.inverted)
        return rawTokens.filter { !$0.isEmpty && !stopWords.contains($0) && $0.count >= 2 }
    }

    private static let titleUploadNoiseTokens: Set<String> = [
        "official", "video", "audio", "music", "lyrics", "lyric", "mv", "hd", "4k", "visualizer",
        "explicit", "clean", "feat", "ft", "featuring", "prod"
    ]

    private static let weakArtistStopWords: Set<String> = [
        "the", "a", "an", "and", "of", "dj", "mc", "lil", "big", "young", "baby", "mr", "ms", "dr"
    ]

    static func titleTokenOverlap(_ a: String, _ b: String) -> Double {
        let ta = Set(normalizedWordTokens(a).filter { !titleUploadNoiseTokens.contains($0) })
        let tb = Set(normalizedWordTokens(b).filter { !titleUploadNoiseTokens.contains($0) })
        let lhs = ta.isEmpty ? Set(normalizedWordTokens(a)) : ta
        let rhs = tb.isEmpty ? Set(normalizedWordTokens(b)) : tb
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        let inter = Double(lhs.intersection(rhs).count)
        return (2.0 * inter) / Double(lhs.count + rhs.count)
    }

    private static func cleanAuthorName(_ rawAuthor: String?) -> String {
        guard let rawAuthor else { return "" }
        var a = rawAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
        a = a.replacingOccurrences(of: #"\s*-\s*Topic$"#, with: "", options: [.regularExpression, .caseInsensitive])
        a = a.replacingOccurrences(of: #"(?:vevo|official|channel|music|records)$"#, with: "", options: [.regularExpression, .caseInsensitive])
        a = a.replacingOccurrences(of: #"(?<=[a-z])(?=[A-Z])"#, with: " ", options: .regularExpression)
        a = a.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return a.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func expectedArtistTokens(rawTitle: String, author: String?) -> Set<String> {
        if let sepRange = rawTitle.range(of: #"\s(?:[-–—]|\|)\s"#, options: .regularExpression) {
            let left = String(rawTitle[..<sepRange.lowerBound])
            let toks = Set(normalizedWordTokens(left))
            if !toks.isEmpty { return toks }
        }
        // Without "Artist - Track" in title, trust Topic / VEVO / catalog-verified official artist channels,
        // while keeping random fan uploaders unconstrained.
        let lowerAuthor = author?.lowercased() ?? ""
        if lowerAuthor.contains("- topic") || lowerAuthor.contains("vevo") {
            let cleanedA = cleanAuthorName(author)
            let toks = Set(normalizedWordTokens(cleanedA))
            if !toks.isEmpty { return toks }
        }
        if let verifiedArtist = ArtistDatabase.classifyYouTubeChannel(author, parsedTitleArtist: nil).artist {
            let toks = Set(normalizedWordTokens(verifiedArtist))
            if !toks.isEmpty { return toks }
        }
        return []
    }

    static func artistMatchesTarget(
        expectedTokens: Set<String>,
        candidateTitle: String,
        candidateArtist: String?
    ) -> Bool {
        guard !expectedTokens.isEmpty else { return true }
        let distinctive = expectedTokens.subtracting(weakArtistStopWords)
        let requiredTokens = distinctive.isEmpty ? expectedTokens : distinctive
        let titleToks = Set(normalizedWordTokens(candidateTitle))
        let cleanedCandA = cleanAuthorName(candidateArtist)
        let candArtistToks = Set(normalizedWordTokens(cleanedCandA))
        let combinedCandToks = titleToks.union(candArtistToks)
        let matchedCount = requiredTokens.intersection(combinedCandToks).count
        let minNeeded = requiredTokens.count >= 2 ? Int(ceil(Double(requiredTokens.count) * 0.5)) : 1
        if matchedCount >= minNeeded { return true }
        let joinedCandA = normalizedWordTokens(candidateArtist ?? "").joined()
        let joinedCandT = normalizedWordTokens(candidateTitle).joined()
        return requiredTokens.contains { tok in
            tok.count >= 4 && (joinedCandA.contains(tok) || joinedCandT.contains(tok))
        }
    }

    private static func buildAlternateSearchQueries(rawTitle: String, author: String?) -> [String] {
        var cleaned = rawTitle
            .replacingOccurrences(of: #"\s*[\(\[]\s*(?:official\s*(?:music\s*)?(?:video|audio)|lyrics?|lyric\s*video|visualizer|hd|hq|4k|explicit|unrated|uncensored|director'?s?\s*cut|short\s*film)[^\)\]]*[\)\]]"#, with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s*(?:ft\.?|feat\.?)\s+"#, with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "$", with: "s")
        let strippedShortParens = cleaned
            .replacingOccurrences(of: #"\s*[\(\[][^\)\]]{1,24}[\)\]]"#, with: " ", options: .regularExpression)
        cleaned = cleaned
            .replacingOccurrences(of: #"[^\p{L}\p{N}\s-]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let core = strippedShortParens
            .replacingOccurrences(of: #"[^\p{L}\p{N}\s-]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let hasArtistSep = rawTitle.range(of: #"\s(?:[-–—]|\|)\s"#, options: .regularExpression) != nil
        let cleanedA = cleanAuthorName(author)
        let lowerAuthor = author?.lowercased() ?? ""
        let isOfficialArtistChannel = lowerAuthor.contains("- topic") || lowerAuthor.contains("vevo")
        var queries: [String] = []
        let normalizeSpace: (String) -> String = { s in
            s.lowercased().replacingOccurrences(of: " - ", with: " ").replacingOccurrences(of: " | ", with: " ")
        }
        var seenNorm = Set<String>()
        func appendUnique(_ q: String) {
            let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = normalizeSpace(trimmed)
            guard !trimmed.isEmpty, seenNorm.insert(key).inserted else { return }
            queries.append(trimmed)
        }

        let noDashCore = core.replacingOccurrences(of: #"\s(?:[-–—]|\|)\s"#, with: " ", options: .regularExpression)
        let tokenCore = normalizedWordTokens(core).joined(separator: " ")

        if !hasArtistSep, !cleanedA.isEmpty {
            let aToks = Set(normalizedWordTokens(cleanedA))
            let tToks = Set(normalizedWordTokens(core))
            let baseCore = tokenCore.isEmpty ? noDashCore : tokenCore
            if !aToks.isEmpty && aToks.isDisjoint(with: tToks) {
                if isOfficialArtistChannel {
                    appendUnique("\(cleanedA) \(baseCore)")
                    appendUnique(baseCore)
                } else {
                    appendUnique(baseCore)
                    appendUnique("\(cleanedA) \(baseCore)")
                }
            }
        }
        appendUnique(noDashCore)
        if cleaned != core {
            appendUnique(cleaned)
        }
        if !tokenCore.isEmpty {
            appendUnique(tokenCore)
        }
        return Array(queries.prefix(2))
    }

    private static let alternateExcludeNoiseTokens: Set<String> = [
        "reaction", "review", "parody", "parodie", "tutorial", "karaoke", "instrumental",
        "slowed", "sped", "nightcore", "8d", "cover", "remix", "teaser", "trailer",
        "live", "edit", "mashup", "acapella", "chopped", "screwed", "bootleg",
        "reverb", "snippet", "interview", "remake", "tribute", "concert", "tour",
        "festival", "iheartradio", "coachella", "flip", "unreleased"
    ]

    private static func hasDisallowedNoiseTokens(targetTitle: String, candidateTitle: String) -> Bool {
        let targetSet = Set(normalizedWordTokens(targetTitle))
        let candSet = Set(normalizedWordTokens(candidateTitle))
        return !candSet.intersection(alternateExcludeNoiseTokens).subtracting(targetSet).isEmpty
    }

    static func matchesDurationOrStudioAudio(
        candidateDuration: Double?,
        targetDuration: Double?,
        overlap: Double,
        strictTier: Bool
    ) -> Bool {
        if strictTier {
            guard overlap >= 0.72 else { return false }
            if let targetDuration, targetDuration > 15,
               let candDur = candidateDuration, candDur > 0 {
                let tol = max(12.0, targetDuration * 0.08)
                return abs(candDur - targetDuration) <= tol
            }
            // Never accept a 30s preview/clip when targetDuration is unknown.
            if let candDur = candidateDuration, candDur > 0, candDur <= 35.0 {
                return false
            }
            return true
        } else {
            // Tier 2: cinematic Music Video (e.g. 7+ min film cut) matched to its exact unrestricted studio audio/lyrics upload.
            // For normal-length songs (<= 7 min), never accept a completely unrelated duration.
            guard overlap >= 0.72, let candDur = candidateDuration else { return false }
            if let targetDuration, targetDuration > 15, targetDuration < 420 {
                let tol = max(18.0, targetDuration * 0.10)
                return overlap >= 0.85 && abs(candDur - targetDuration) <= tol
            }
            return candDur >= 90 && candDur <= 600
        }
    }

    private static func fetchPlayableYouTubeAlternative(videoID: String, altURL: URL) async -> YouTubeResolvedResult? {
        if let android = await fetchInnerTube(
            videoID: videoID,
            sourcePageURL: altURL,
            clientName: "ANDROID",
            clientHeaderID: "3",
            clientVersion: androidClientVersion,
            userAgent: androidClientUserAgent,
            extraClientFields: ["osName": "Android", "osVersion": "14", "androidSdkVersion": 34],
            visitorData: nil,
            cookiesHeader: nil
        ), !android.streams.isEmpty {
            return android
        }
        async let iosTask = fetchInnerTube(
            videoID: videoID,
            sourcePageURL: altURL,
            clientName: "IOS",
            clientHeaderID: "5",
            clientVersion: iosClientVersion,
            userAgent: iosClientUserAgent,
            extraClientFields: ["deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.3.2"],
            visitorData: nil,
            cookiesHeader: nil
        )
        async let vrTask = fetchInnerTube(
            videoID: videoID,
            sourcePageURL: altURL,
            clientName: "ANDROID_VR",
            clientHeaderID: "28",
            clientVersion: androidVRClientVersion,
            userAgent: androidVRUserAgent,
            extraClientFields: ["deviceMake": "Oculus", "deviceModel": "Quest 3", "osName": "Android", "osVersion": "12L", "androidSdkVersion": 32],
            visitorData: nil,
            cookiesHeader: nil
        )
        let (ios, vr) = await (iosTask, vrTask)
        if let ios, !ios.streams.isEmpty { return ios }
        if let vr, !vr.streams.isEmpty { return vr }
        return nil
    }

    private static func resolveNonRestrictedYouTubeAlternative(
        excludingVideoID: String,
        queries: [String],
        targetTitle: String,
        targetArtistTokens: Set<String>,
        targetDuration: Double?
    ) async -> YouTubeResolvedResult? {
        var testedIDs = Set<String>([excludingVideoID])
        for query in queries {
            if Task.isCancelled { return nil }
            let hits = await PlaylistURLImporter.searchYouTubeTracks(query: query, limit: 10)
            for strictTier in [true, false] {
                for hit in hits {
                    if Task.isCancelled { return nil }
                    guard !testedIDs.contains(hit.videoID) else { continue }
                    guard !hasDisallowedNoiseTokens(targetTitle: targetTitle, candidateTitle: hit.title) else { continue }
                    guard artistMatchesTarget(
                        expectedTokens: targetArtistTokens,
                        candidateTitle: hit.title,
                        candidateArtist: hit.artist
                    ) else {
                        continue
                    }
                    let cleanCandArtist = cleanAuthorName(hit.artist)
                    let combinedHit = cleanCandArtist.isEmpty ? hit.title : "\(cleanCandArtist) \(hit.title)"
                    let overlap = max(titleTokenOverlap(targetTitle, hit.title), titleTokenOverlap(targetTitle, combinedHit))
                    guard matchesDurationOrStudioAudio(
                        candidateDuration: hit.durationSeconds,
                        targetDuration: targetDuration,
                        overlap: overlap,
                        strictTier: strictTier
                    ) else {
                        continue
                    }
                    // Only mark as tested AFTER passing duration-tier filter so Tier 2 can evaluate
                    // studio audio alternatives whose length differed from a longer MV in Tier 1.
                    testedIDs.insert(hit.videoID)
                    guard let altURL = URL(string: "https://www.youtube.com/watch?v=\(hit.videoID)"),
                          let resolvedAlt = await fetchPlayableYouTubeAlternative(videoID: hit.videoID, altURL: altURL) else {
                        continue
                    }
                    let cleanResolvedArtist = cleanAuthorName(resolvedAlt.author ?? hit.artist)
                    let combinedResolved = cleanResolvedArtist.isEmpty ? resolvedAlt.title : "\(cleanResolvedArtist) \(resolvedAlt.title)"
                    let realOverlap = max(overlap, titleTokenOverlap(targetTitle, resolvedAlt.title), titleTokenOverlap(targetTitle, combinedResolved))
                    guard !hasDisallowedNoiseTokens(targetTitle: targetTitle, candidateTitle: resolvedAlt.title),
                          artistMatchesTarget(
                              expectedTokens: targetArtistTokens,
                              candidateTitle: resolvedAlt.title,
                              candidateArtist: resolvedAlt.author ?? hit.artist
                          ),
                          matchesDurationOrStudioAudio(
                              candidateDuration: resolvedAlt.durationSeconds ?? hit.durationSeconds,
                              targetDuration: targetDuration,
                              overlap: realOverlap,
                              strictTier: strictTier
                          ),
                          !resolvedAlt.streams.isEmpty else {
                        continue
                    }
                    let reachable = await filterReachableStreams(resolvedAlt.streams)
                    if !reachable.isEmpty {
                        return YouTubeResolvedResult(
                            videoID: hit.videoID,
                            title: resolvedAlt.title != "YouTube Video" ? resolvedAlt.title : hit.title,
                            author: resolvedAlt.author ?? hit.artist,
                            durationSeconds: resolvedAlt.durationSeconds ?? hit.durationSeconds,
                            streams: reachable,
                            errorReason: nil
                        )
                    }
                }
            }
        }
        return nil
    }

    private struct SoundCloudTrackCandidate {
        let title: String
        let artist: String
        let permalinkURL: URL
        let durationSeconds: Double?
        let trackAuth: String
        let transcodings: [(urlString: String, isHLS: Bool, isProgressive: Bool, isAAC: Bool)]
    }

    static func isPlayableSoundCloudTranscoding(urlString: String, protocolName: String, mimeType: String, snipped: Bool) -> Bool {
        if snipped { return false }
        let lowerURL = urlString.lowercased()
        let lowerProto = protocolName.lowercased()
        let lowerMime = mimeType.lowercased()
        // Reject 30-second SoundCloud Go+ preview transcodings (`/preview/progressive`, `/preview/hls`, `/snip`).
        if lowerURL.contains("/preview") || lowerURL.contains("/snip") || lowerURL.contains("preview_") || lowerURL.contains("preview-media") {
            return false
        }
        if lowerProto.contains("encrypted") || lowerURL.contains("encrypted-hls") || lowerURL.contains("/cbc-encrypted") || lowerURL.contains("/ctr-encrypted") {
            return false
        }
        if lowerMime.contains("opus") || lowerURL.contains("/opus") {
            return false
        }
        return lowerProto == "progressive" || lowerProto == "hls" || lowerURL.contains("/progressive") || lowerURL.contains("/hls")
    }

    /// Sums `#EXTINF:` segment durations in an HLS playlist to catch 30-second preview manifests.
    static func sumHLSExtInfDuration(_ m3uText: String) -> Double {
        var total = 0.0
        for rawLine in m3uText.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXTINF:") {
                let numPart = line.dropFirst("#EXTINF:".count).split(separator: ",").first.map(String.init) ?? ""
                if let sec = Double(numPart), sec.isFinite, sec > 0 {
                    total += sec
                }
            }
        }
        return total
    }

    private static func resolveSoundCloudStream(
        from candidate: SoundCloudTrackCandidate,
        clientID: String,
        targetTitle: String,
        targetAuthor: String?,
        targetDuration: Double?
    ) async -> [DetectedBrowserMedia]? {
        let hdrs = ["User-Agent": desktopBrowserUserAgent, "Referer": candidate.permalinkURL.absoluteString]
        let ordered = candidate.transcodings.sorted { a, b in
            if a.isProgressive != b.isProgressive { return a.isProgressive && !b.isProgressive }
            if a.isAAC != b.isAAC { return a.isAAC && !b.isAAC }
            return false
        }

        for trans in ordered {
            if Task.isCancelled { return nil }
            let sep = trans.urlString.contains("?") ? "&" : "?"
            var resolveStr = "\(trans.urlString)\(sep)client_id=\(clientID)"
            if !candidate.trackAuth.isEmpty,
               let encAuth = candidate.trackAuth.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                resolveStr += "&track_authorization=\(encAuth)"
            }
            guard let resolveURL = URL(string: resolveStr) else { continue }
            var apiReq = URLRequest(url: resolveURL)
            apiReq.timeoutInterval = 4.5
            apiReq.setValue(desktopBrowserUserAgent, forHTTPHeaderField: "User-Agent")
            guard let (aData, aResp) = try? await URLSession.shared.data(for: apiReq),
                  let aHTTP = aResp as? HTTPURLResponse,
                  (200...299).contains(aHTTP.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: aData) as? [String: Any],
                  let streamStr = json["url"] as? String,
                  let streamURL = URL(string: streamStr) else {
                continue
            }
            let lowerStream = streamStr.lowercased()
            if lowerStream.contains("/opus") || lowerStream.contains("preview") || lowerStream.contains("/snip") {
                continue
            }

            let isHLS = trans.isHLS || lowerStream.contains(".m3u8")
            var verifiedDuration = candidate.durationSeconds
            if isHLS {
                // Verify the .m3u8 playlist is reachable, DRM-free, AND not a 30s Go+ preview manifest.
                var mReq = URLRequest(url: streamURL)
                mReq.timeoutInterval = 4.5
                hdrs.forEach { mReq.setValue($0.value, forHTTPHeaderField: $0.key) }
                guard let (mData, mResp) = try? await ephemeralProbeSession.data(for: mReq),
                      let mHTTP = mResp as? HTTPURLResponse,
                      (200...299).contains(mHTTP.statusCode),
                      let m3uText = String(data: mData, encoding: .utf8),
                      !m3uText.contains("SAMPLE-AES"),
                      !m3uText.contains("skd://") else {
                    continue
                }
                let playlistDuration = Self.sumHLSExtInfDuration(m3uText)
                if playlistDuration > 0 {
                    let expectedDur = candidate.durationSeconds ?? targetDuration
                    if let expectedDur, expectedDur > 55.0, (playlistDuration <= 35.0 || playlistDuration < expectedDur * 0.70) {
                        continue
                    }
                    if expectedDur == nil && playlistDuration <= 35.0 {
                        continue
                    }
                    verifiedDuration = playlistDuration
                }
            } else {
                guard await isURLReachable(streamURL, headers: hdrs) else {
                    continue
                }
            }

            let isMP3 = lowerStream.contains(".mp3") || (!isHLS && !trans.isAAC)
            let media = DetectedBrowserMedia(
                url: streamURL,
                pairedAudioURL: nil,
                isHLS: isHLS,
                isAudio: true,
                title: targetTitle,
                author: targetAuthor ?? candidate.artist,
                qualityLabel: isHLS ? "HLS Audio" : (isMP3 ? "MP3 Audio" : "M4A Audio"),
                referer: candidate.permalinkURL.absoluteString,
                customHeaders: hdrs,
                durationSeconds: verifiedDuration ?? targetDuration,
                isActivelyPlaying: true
            )
            return [media]
        }
        return nil
    }

    private static func resolveSoundCloudAlternateStream(
        queries: [String],
        targetTitle: String,
        targetAuthor: String?,
        targetArtistTokens: Set<String>,
        targetDuration: Double?
    ) async -> [DetectedBrowserMedia]? {
        var clientID = await scClientCache.current()
        for query in queries {
            if Task.isCancelled { return nil }
            guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { continue }

            if clientID == nil,
               let searchHTMLURL = URL(string: "https://soundcloud.com/search/sounds?q=\(encoded)") {
                var sReq = URLRequest(url: searchHTMLURL)
                sReq.timeoutInterval = 4.5
                sReq.setValue(desktopBrowserUserAgent, forHTTPHeaderField: "User-Agent")
                if let (sData, _) = try? await URLSession.shared.data(for: sReq),
                   let sHTML = String(data: sData, encoding: .utf8) {
                    clientID = await resolveSoundCloudClientID(fromHTML: sHTML)
                }
            }

            // Fast path: SoundCloud API v2 JSON returns all track metadata + non-DRM transcodings in 1 call.
            if let cid = clientID,
               let apiSearchURL = URL(string: "https://api-v2.soundcloud.com/search/tracks?q=\(encoded)&client_id=\(cid)&limit=12") {
                var apiReq = URLRequest(url: apiSearchURL)
                apiReq.timeoutInterval = 5.0
                apiReq.setValue(desktopBrowserUserAgent, forHTTPHeaderField: "User-Agent")
                if let (data, resp) = try? await URLSession.shared.data(for: apiReq),
                   let http = resp as? HTTPURLResponse,
                   (200...299).contains(http.statusCode),
                   let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let collection = root["collection"] as? [[String: Any]] {
                    var parsedCandidates: [(cand: SoundCloudTrackCandidate, overlap: Double)] = []
                    for item in collection {
                        if let policy = (item["policy"] as? String)?.uppercased(),
                           !policy.isEmpty && policy != "ALLOW" {
                            continue
                        }
                        if let monetization = (item["monetization_model"] as? String)?.uppercased(),
                           monetization.contains("SUB_HIGH_TIER") {
                            continue
                        }
                        let fullMs = (item["full_duration"] as? NSNumber)?.doubleValue ?? 0
                        let durMs = (item["duration"] as? NSNumber)?.doubleValue ?? fullMs
                        let fullDur = fullMs > 0 ? fullMs / 1000.0 : nil
                        if fullMs > 0, durMs > 0, abs((durMs - fullMs) / 1000.0) > 5.0 { continue }
                        if fullMs == 0 && durMs > 0 && durMs <= 35_000 { continue }

                        let title = ((item["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let username = (((item["user"] as? [String: Any])?["username"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !title.isEmpty,
                              let permalinkStr = item["permalink_url"] as? String,
                              let permalinkURL = URL(string: permalinkStr),
                              !hasDisallowedNoiseTokens(targetTitle: targetTitle, candidateTitle: title),
                              artistMatchesTarget(expectedTokens: targetArtistTokens, candidateTitle: title, candidateArtist: username) else {
                            continue
                        }
                        let combinedText = username.isEmpty ? title : "\(username) \(title)"
                        let overlap = max(titleTokenOverlap(targetTitle, title), titleTokenOverlap(targetTitle, combinedText))
                        guard overlap >= 0.55 else { continue }

                        let trackAuth = (item["track_authorization"] as? String) ?? ""
                        let rawTrans = ((item["media"] as? [String: Any])?["transcodings"] as? [[String: Any]]) ?? []
                        let trans: [(urlString: String, isHLS: Bool, isProgressive: Bool, isAAC: Bool)] = rawTrans.compactMap { t in
                            guard let u = t["url"] as? String else { return nil }
                            let fmt = t["format"] as? [String: Any]
                            let proto = (fmt?["protocol"] as? String) ?? ""
                            let mime = (fmt?["mime_type"] as? String) ?? ""
                            let snipped = (t["snipped"] as? Bool) ?? false
                            if let transDurMs = (t["duration"] as? NSNumber)?.doubleValue, transDurMs > 0 {
                                if fullMs > 0 && abs(transDurMs - fullMs) > 5_000 { return nil }
                                if transDurMs <= 35_000 && ((targetDuration ?? fullDur ?? 60) > 45) { return nil }
                            }
                            guard isPlayableSoundCloudTranscoding(urlString: u, protocolName: proto, mimeType: mime, snipped: snipped) else {
                                return nil
                            }
                            return (u, proto.lowercased() == "hls" || u.contains("/hls"), proto.lowercased() == "progressive" || u.contains("/progressive"), mime.lowercased().contains("mp4"))
                        }
                        guard !trans.isEmpty else { continue }
                        parsedCandidates.append((SoundCloudTrackCandidate(
                            title: title,
                            artist: username,
                            permalinkURL: permalinkURL,
                            durationSeconds: fullDur ?? (durMs > 0 ? durMs / 1000.0 : nil),
                            trackAuth: trackAuth,
                            transcodings: trans
                        ), overlap))
                    }

                    for strictTier in [true, false] {
                        for entry in parsedCandidates {
                            guard matchesDurationOrStudioAudio(
                                candidateDuration: entry.cand.durationSeconds,
                                targetDuration: targetDuration,
                                overlap: entry.overlap,
                                strictTier: strictTier
                            ) else { continue }
                            if let streams = await resolveSoundCloudStream(
                                from: entry.cand,
                                clientID: cid,
                                targetTitle: targetTitle,
                                targetAuthor: targetAuthor,
                                targetDuration: targetDuration
                            ) {
                                return streams
                            }
                        }
                    }
                }
            }

            // HTML fallback path if SoundCloud search API returned nothing.
            guard let searchURL = URL(string: "https://soundcloud.com/search/sounds?q=\(encoded)") else { continue }
            var sReq = URLRequest(url: searchURL)
            sReq.timeoutInterval = 5.0
            sReq.setValue(desktopBrowserUserAgent, forHTTPHeaderField: "User-Agent")
            guard let (sData, sResp) = try? await URLSession.shared.data(for: sReq),
                  let sHTTP = sResp as? HTTPURLResponse,
                  (200...299).contains(sHTTP.statusCode),
                  let searchHTML = String(data: sData, encoding: .utf8) else {
                continue
            }

            let bannedRoots: Set<String> = [
                "search", "discover", "you", "settings", "terms-of-use", "pages", "charts",
                "popular", "upload", "jobs", "people", "pro", "go", "signin", "signup",
                "stream", "stations", "mobile", "imprint", "messages", "notifications", "sets"
            ]
            guard let pathRegex = try? NSRegularExpression(pattern: #"href="(/[a-zA-Z0-9_-]{2,60}/[a-zA-Z0-9_-]{2,80})""#) else {
                continue
            }
            let matches = pathRegex.matches(in: searchHTML, range: NSRange(searchHTML.startIndex..., in: searchHTML))
            var seenPaths = Set<String>()
            var candidateURLs: [(url: URL, slugScore: Double)] = []
            for m in matches {
                guard let r = Range(m.range(at: 1), in: searchHTML) else { continue }
                let path = String(searchHTML[r])
                let parts = path.split(separator: "/").map(String.init)
                guard parts.count == 2,
                      !bannedRoots.contains(parts[0].lowercased()),
                      !bannedRoots.contains(parts[1].lowercased()),
                      seenPaths.insert(path).inserted,
                      let fullURL = URL(string: "https://soundcloud.com\(path)") else {
                    continue
                }
                let slugText = parts[1].replacingOccurrences(of: "-", with: " ")
                if hasDisallowedNoiseTokens(targetTitle: targetTitle, candidateTitle: slugText) {
                    continue
                }
                candidateURLs.append((fullURL, titleTokenOverlap(targetTitle, slugText)))
            }
            candidateURLs.sort { $0.slugScore > $1.slugScore }

            var fetchedTracks: [(cand: SoundCloudTrackCandidate, overlap: Double)] = []
            for entry in candidateURLs.prefix(6) {
                if Task.isCancelled { return nil }
                var tReq = URLRequest(url: entry.url)
                tReq.timeoutInterval = 4.5
                tReq.setValue(desktopBrowserUserAgent, forHTTPHeaderField: "User-Agent")
                guard let (tData, tResp) = try? await URLSession.shared.data(for: tReq),
                      let tHTTP = tResp as? HTTPURLResponse,
                      (200...299).contains(tHTTP.statusCode),
                      let html = String(data: tData, encoding: .utf8),
                      !html.contains("\"policy\":\"SNIP\""),
                      !html.contains("\"policy\":\"BLOCK\""),
                      !html.contains("\"snipped\":true"),
                      !html.contains("SUB_HIGH_TIER") else {
                    continue
                }

                // Prefer parsing SoundCloud's exact hydrated `sound` object so we never accidentally grab
                // Go+ preview transcodings or sidebar/related track URLs from raw page HTML.
                var hydratedSound: [String: Any]?
                if let hRange = html.range(of: "window.__sc_hydration = ") {
                    let tail = html[hRange.upperBound...]
                    if let endRange = tail.range(of: ";</script>") {
                        let jsonStr = String(tail[..<endRange.lowerBound])
                        if let arr = try? JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [[String: Any]],
                           let soundBlock = arr.first(where: { ($0["hydratable"] as? String) == "sound" }),
                           let soundData = soundBlock["data"] as? [String: Any] {
                            hydratedSound = soundData
                        }
                    }
                }
                if let sound = hydratedSound {
                    if let policy = (sound["policy"] as? String)?.uppercased(), !policy.isEmpty && policy != "ALLOW" {
                        continue
                    }
                    let fullMs = (sound["full_duration"] as? NSNumber)?.doubleValue ?? 0
                    let durMs = (sound["duration"] as? NSNumber)?.doubleValue ?? fullMs
                    if fullMs > 0, durMs > 0, abs((durMs - fullMs) / 1000.0) > 5.0 { continue }
                    if fullMs == 0 && durMs > 0 && durMs <= 35_000 { continue }
                    let sTitle = ((sound["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let sArtist = (((sound["user"] as? [String: Any])?["username"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !sTitle.isEmpty,
                          !hasDisallowedNoiseTokens(targetTitle: targetTitle, candidateTitle: sTitle),
                          artistMatchesTarget(expectedTokens: targetArtistTokens, candidateTitle: sTitle, candidateArtist: sArtist) else {
                        continue
                    }
                    let overlap = max(entry.slugScore, titleTokenOverlap(targetTitle, "\(sTitle) \(sArtist)"))
                    guard overlap >= 0.55 else { continue }
                    let rawTrans = ((sound["media"] as? [String: Any])?["transcodings"] as? [[String: Any]]) ?? []
                    let trans: [(urlString: String, isHLS: Bool, isProgressive: Bool, isAAC: Bool)] = rawTrans.compactMap { t in
                        guard let u = t["url"] as? String else { return nil }
                        let fmt = t["format"] as? [String: Any]
                        let proto = (fmt?["protocol"] as? String) ?? ""
                        let mime = (fmt?["mime_type"] as? String) ?? ""
                        let snipped = (t["snipped"] as? Bool) ?? false
                        if let transDurMs = (t["duration"] as? NSNumber)?.doubleValue, transDurMs > 0 {
                            if fullMs > 0 && abs(transDurMs - fullMs) > 5_000 { return nil }
                            if transDurMs <= 35_000 { return nil }
                        }
                        guard isPlayableSoundCloudTranscoding(urlString: u, protocolName: proto, mimeType: mime, snipped: snipped) else {
                            return nil
                        }
                        return (u, proto.lowercased() == "hls" || u.contains("/hls"), proto.lowercased() == "progressive" || u.contains("/progressive"), mime.lowercased().contains("mp4"))
                    }
                    guard !trans.isEmpty else { continue }
                    if clientID == nil {
                        clientID = await resolveSoundCloudClientID(fromHTML: html)
                    }
                    let trackAuth = (sound["track_authorization"] as? String) ?? ""
                    fetchedTracks.append((SoundCloudTrackCandidate(
                        title: sTitle,
                        artist: sArtist,
                        permalinkURL: entry.url,
                        durationSeconds: fullMs > 0 ? fullMs / 1000.0 : (durMs > 0 ? durMs / 1000.0 : nil),
                        trackAuth: trackAuth,
                        transcodings: trans
                    ), overlap))
                    continue
                }

                var trackDur: Double?
                if let digits = firstRegexCapture(#""full_duration"\s*:\s*(\d+)"#, in: html),
                   let ms = Double(digits), ms > 0 {
                    trackDur = ms / 1000.0
                }
                if let fullD = trackDur,
                   let actualDigits = firstRegexCapture(#""duration"\s*:\s*(\d+)"#, in: html),
                   let ms = Double(actualDigits), ms > 0, abs((ms / 1000.0) - fullD) > 5.0 {
                    continue
                }

                var pageTitle = ""
                var pageArtist = ""
                if let rawTitle = firstRegexCapture(#"<title>([^<]+)</title>"#, in: html) {
                    let cleanedTitle = decodeHTMLEntities(rawTitle)
                        .replacingOccurrences(of: "Stream ", with: "")
                        .replacingOccurrences(of: #"\s*\|\s*Listen online.*$"#, with: "", options: .regularExpression)
                    if let byRange = cleanedTitle.range(of: " by ", options: .backwards) {
                        pageTitle = String(cleanedTitle[..<byRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                        pageArtist = String(cleanedTitle[byRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    } else {
                        pageTitle = cleanedTitle
                    }
                }
                guard !hasDisallowedNoiseTokens(targetTitle: targetTitle, candidateTitle: pageTitle),
                      artistMatchesTarget(expectedTokens: targetArtistTokens, candidateTitle: pageTitle, candidateArtist: pageArtist) else {
                    continue
                }
                let overlap = max(entry.slugScore, titleTokenOverlap(targetTitle, "\(pageTitle) \(pageArtist)"))
                guard overlap >= 0.55 else { continue }

                var transcodings: [(urlString: String, isHLS: Bool, isProgressive: Bool, isAAC: Bool)] = []
                if let transRegex = try? NSRegularExpression(pattern: #""url"\s*:\s*"(https://api-v2\.soundcloud\.com/media/[^"]+)""#) {
                    let tm = transRegex.matches(in: html, range: NSRange(html.startIndex..., in: html))
                    for m in tm {
                        if let rr = Range(m.range(at: 1), in: html) {
                            let u = String(html[rr])
                            if isPlayableSoundCloudTranscoding(urlString: u, protocolName: "", mimeType: "", snipped: false) {
                                transcodings.append((u, u.contains("/hls"), u.contains("/progressive"), false))
                            }
                        }
                    }
                }
                guard !transcodings.isEmpty else { continue }
                if clientID == nil {
                    clientID = await resolveSoundCloudClientID(fromHTML: html)
                }
                let trackAuth = firstRegexCapture(#""track_authorization"\s*:\s*"([^"]+)""#, in: html) ?? ""
                fetchedTracks.append((SoundCloudTrackCandidate(
                    title: pageTitle,
                    artist: pageArtist,
                    permalinkURL: entry.url,
                    durationSeconds: trackDur,
                    trackAuth: trackAuth,
                    transcodings: transcodings
                ), overlap))
            }

            guard let cid = clientID else { continue }
            for strictTier in [true, false] {
                for item in fetchedTracks {
                    guard matchesDurationOrStudioAudio(
                        candidateDuration: item.cand.durationSeconds,
                        targetDuration: targetDuration,
                        overlap: item.overlap,
                        strictTier: strictTier
                    ) else { continue }
                    if let streams = await resolveSoundCloudStream(
                        from: item.cand,
                        clientID: cid,
                        targetTitle: targetTitle,
                        targetAuthor: targetAuthor,
                        targetDuration: targetDuration
                    ) {
                        return streams
                    }
                }
            }
        }
        return nil
    }

    private static func resolveSoundCloudClientID(fromHTML html: String) async -> String? {
        if let cached = await scClientCache.current() {
            return cached
        }
        guard let jsRegex = try? NSRegularExpression(pattern: #"src="(https://a-v2\.sndcdn\.com/assets/[^"]+\.js)""#) else {
            return nil
        }
        let matches = jsRegex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        var urls: [URL] = []
        for m in matches {
            if let r = Range(m.range(at: 1), in: html), let u = URL(string: String(html[r])) {
                urls.append(u)
            }
        }
        for jsURL in urls.reversed().prefix(4) {
            var req = URLRequest(url: jsURL)
            req.timeoutInterval = 4.0
            req.setValue(desktopBrowserUserAgent, forHTTPHeaderField: "User-Agent")
            guard let (data, _) = try? await URLSession.shared.data(for: req),
                  let jsText = String(data: data, encoding: .utf8),
                  let cidRegex = try? NSRegularExpression(pattern: #"client_id\s*[:=]\s*"([A-Za-z0-9]{20,40})""#),
                  let match = cidRegex.firstMatch(in: jsText, range: NSRange(jsText.startIndex..., in: jsText)),
                  let idRange = Range(match.range(at: 1), in: jsText) else {
                continue
            }
            let cid = String(jsText[idRange])
            await scClientCache.store(cid)
            return cid
        }
        return nil
    }
}

// MARK: - SoundCloud uploads for Lookup's "Other" section

extension YouTubeStreamResolver {
    /// Public, fully playable SoundCloud tracks for a search, with play counts.
    static func searchSoundCloudUploads(query: String, limit: Int = 30) async -> [LookupOtherUpload] {
        guard let encoded = LookupOtherResultsService.queryEncoded(query),
              let root = await fetchSoundCloudAPI(path: "search/tracks?q=\(encoded)&limit=\(limit)") as? [String: Any],
              let collection = root["collection"] as? [[String: Any]] else {
            return []
        }
        return collection.compactMap(soundCloudUpload(from:))
    }

    /// Stream links for one exact SoundCloud track.
    static func resolveSoundCloudUpload(trackID: String, title: String, artist: String) async -> [DetectedBrowserMedia] {
        // Track details are fetched again on every play because their stream permission expires.
        guard let track = await fetchSoundCloudAPI(path: "tracks/\(trackID)") as? [String: Any],
              let candidate = playableSoundCloudCandidate(from: track),
              let clientID = await scClientCache.current() else {
            return []
        }
        return await resolveSoundCloudStream(
            from: candidate,
            clientID: clientID,
            targetTitle: title,
            targetAuthor: artist,
            targetDuration: candidate.durationSeconds
        ) ?? []
    }

    static func soundCloudUpload(from track: [String: Any]) -> LookupOtherUpload? {
        guard let trackID = (track["id"] as? NSNumber)?.stringValue,
              let candidate = playableSoundCloudCandidate(from: track) else {
            return nil
        }
        let user = track["user"] as? [String: Any]
        let publisher = track["publisher_metadata"] as? [String: Any]
        let isrc = (publisher?["isrc"] as? String) ?? ""
        let artwork = (track["artwork_url"] as? String) ?? (user?["avatar_url"] as? String)
        return LookupOtherUpload(
            source: .soundcloud,
            uploadID: trackID,
            rawTitle: candidate.title,
            uploader: candidate.artist,
            durationSeconds: candidate.durationSeconds,
            playCount: (track["playback_count"] as? NSNumber)?.intValue ?? 0,
            artworkURL: artwork.flatMap { URL(string: $0.replacingOccurrences(of: "-large.", with: "-t300x300.")) },
            pageURL: candidate.permalinkURL,
            directAudioURL: nil,
            // Only released recordings carry an ISRC.
            isOfficial: !isrc.isEmpty && !LookupOtherResultsService.saysUnreleased(candidate.title)
        )
    }

    /// Nil for paid, blocked and preview-only tracks, which would stop after 30 seconds.
    private static func playableSoundCloudCandidate(from track: [String: Any]) -> SoundCloudTrackCandidate? {
        // MONETIZE is an ordinary full-length track with ads on the site; SNIP and BLOCK are the unplayable ones.
        if let policy = (track["policy"] as? String)?.uppercased(), ["SNIP", "BLOCK"].contains(policy) { return nil }
        if let model = (track["monetization_model"] as? String)?.uppercased(), model.contains("SUB_HIGH_TIER") { return nil }
        let fullMs = (track["full_duration"] as? NSNumber)?.doubleValue ?? 0
        let durationMs = (track["duration"] as? NSNumber)?.doubleValue ?? fullMs
        if fullMs > 0, durationMs > 0, abs(durationMs - fullMs) > 5_000 { return nil }
        let title = ((track["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let username = (((track["user"] as? [String: Any])?["username"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty,
              let permalinkURL = (track["permalink_url"] as? String).flatMap(URL.init(string:)) else {
            return nil
        }
        let rawTranscodings = ((track["media"] as? [String: Any])?["transcodings"] as? [[String: Any]]) ?? []
        let transcodings: [(urlString: String, isHLS: Bool, isProgressive: Bool, isAAC: Bool)] = rawTranscodings.compactMap { entry in
            guard let urlString = entry["url"] as? String else { return nil }
            let format = entry["format"] as? [String: Any]
            let proto = ((format?["protocol"] as? String) ?? "").lowercased()
            let mime = ((format?["mime_type"] as? String) ?? "").lowercased()
            if let ms = (entry["duration"] as? NSNumber)?.doubleValue, ms > 0, fullMs > 0, abs(ms - fullMs) > 5_000 {
                return nil
            }
            guard isPlayableSoundCloudTranscoding(
                urlString: urlString,
                protocolName: proto,
                mimeType: mime,
                snipped: (entry["snipped"] as? Bool) ?? false
            ) else {
                return nil
            }
            return (
                urlString,
                proto == "hls" || urlString.contains("/hls"),
                proto == "progressive" || urlString.contains("/progressive"),
                mime.contains("mp4")
            )
        }
        guard !transcodings.isEmpty else { return nil }
        let lengthMs = fullMs > 0 ? fullMs : durationMs
        return SoundCloudTrackCandidate(
            title: title,
            artist: username,
            permalinkURL: permalinkURL,
            durationSeconds: lengthMs > 0 ? lengthMs / 1000.0 : nil,
            trackAuth: (track["track_authorization"] as? String) ?? "",
            transcodings: transcodings
        )
    }

    /// Calls SoundCloud's web API, fetching a new site key once if the saved one was refused.
    private static func fetchSoundCloudAPI(path: String) async -> Any? {
        for attempt in 0..<2 {
            guard !Task.isCancelled, let clientID = await soundCloudClientID() else { return nil }
            let separator = path.contains("?") ? "&" : "?"
            guard let url = URL(string: "https://api-v2.soundcloud.com/\(path)\(separator)client_id=\(clientID)") else { return nil }
            var request = URLRequest(url: url)
            request.timeoutInterval = 6
            request.setValue(desktopBrowserUserAgent, forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse else {
                return nil
            }
            if (200...299).contains(http.statusCode) {
                return try? JSONSerialization.jsonObject(with: data)
            }
            guard attempt == 0, http.statusCode == 401 || http.statusCode == 403 else { return nil }
            await scClientCache.clear()
        }
        return nil
    }

    private static func soundCloudClientID() async -> String? {
        if let cached = await scClientCache.current() { return cached }
        guard let url = URL(string: "https://soundcloud.com/search/sounds?q=music") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue(desktopBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let html = String(data: data, encoding: .utf8) else {
            return nil
        }
        // The page carries its own key; reading it saves downloading the site's scripts.
        if let clientID = soundCloudPageClientID(in: html) {
            await scClientCache.store(clientID)
            return clientID
        }
        return await resolveSoundCloudClientID(fromHTML: html)
    }

    static func soundCloudPageClientID(in html: String) -> String? {
        guard let regex = try? NSRegularExpression(
                  pattern: #""hydratable"\s*:\s*"apiClient"\s*,\s*"data"\s*:\s*\{\s*"id"\s*:\s*"([A-Za-z0-9]{20,40})""#
              ),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html) else {
            return nil
        }
        return String(html[range])
    }
}
