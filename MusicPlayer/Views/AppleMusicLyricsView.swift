import AVFoundation
import SwiftUI
#if canImport(Translation)
import Translation
#endif
import UIKit

// MARK: - Artwork Dominant Palette Extractor & Cached Apple Music Living Backdrop

private final class CachedPaletteEntry: NSObject {
    let uiColors: [UIColor]
    let swiftUIColors: [Color]

    init(uiColors: [UIColor]) {
        self.uiColors = uiColors
        self.swiftUIColors = uiColors.map { Color(uiColor: $0) }
    }
}

enum AppleMusicPaletteExtractor {
    private static let paletteCache: NSCache<NSString, CachedPaletteEntry> = {
        let cache = NSCache<NSString, CachedPaletteEntry>()
        cache.countLimit = 32
        return cache
    }()

    static let defaultUIColors: [UIColor] = [
        UIColor(red: 0.45, green: 0.14, blue: 0.28, alpha: 1),
        UIColor(red: 0.15, green: 0.22, blue: 0.50, alpha: 1),
        UIColor(red: 0.30, green: 0.12, blue: 0.42, alpha: 1),
        UIColor(red: 0.10, green: 0.32, blue: 0.38, alpha: 1)
    ]

    static let defaultPalette: [Color] = defaultUIColors.map { Color(uiColor: $0) }

    static func cacheIdentity(for image: UIImage?, artworkKey: String = "") -> String {
        guard let image else {
            return artworkKey.isEmpty ? "default" : "default#\(artworkKey)"
        }
        let cgToken = image.cgImage.map { "\(ObjectIdentifier($0).hashValue)" } ?? "nocg"
        return "\(artworkKey)#\(ObjectIdentifier(image).hashValue)#\(cgToken)"
    }

    static func colors(from image: UIImage?) -> [Color] {
        guard let image, let cgImage = image.cgImage else {
            return defaultPalette
        }
        let key = cacheIdentity(for: image) as NSString
        if let hit = paletteCache.object(forKey: key) {
            return hit.swiftUIColors
        }
        let extracted = extractUIColors(from: cgImage)
        let entry = CachedPaletteEntry(uiColors: extracted)
        paletteCache.setObject(entry, forKey: key)
        return entry.swiftUIColors
    }

    static func uiColors(from cgImage: CGImage?, cacheKey: String) -> [UIColor] {
        guard let cgImage else { return defaultUIColors }
        let key = cacheKey as NSString
        if let hit = paletteCache.object(forKey: key) {
            return hit.uiColors
        }
        let extracted = extractUIColors(from: cgImage)
        let entry = CachedPaletteEntry(uiColors: extracted)
        paletteCache.setObject(entry, forKey: key)
        return extracted
    }

    private static func extractUIColors(from cgImage: CGImage) -> [UIColor] {
        let width = 4
        let height = 4
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return defaultUIColors
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let indices = [0, 3, 10, 15]
        var extracted: [UIColor] = []
        extracted.reserveCapacity(4)
        for idx in indices {
            let off = idx * 4
            let r = CGFloat(pixels[off]) / 255.0
            let g = CGFloat(pixels[off + 1]) / 255.0
            let b = CGFloat(pixels[off + 2]) / 255.0
            let uiColor = UIColor(red: r, green: g, blue: b, alpha: 1)

            var h: CGFloat = 0
            var s: CGFloat = 0
            var br: CGFloat = 0
            var a: CGFloat = 0
            if uiColor.getHue(&h, saturation: &s, brightness: &br, alpha: &a) {
                let boostedSat = min(0.92, max(0.32, s * 1.35))
                let balancedBr = min(0.68, max(0.22, br * 0.92))
                extracted.append(UIColor(hue: h, saturation: boostedSat, brightness: balancedBr, alpha: 1))
            } else {
                extracted.append(UIColor(red: r * 0.65, green: g * 0.65, blue: b * 0.65, alpha: 1))
            }
        }
        return extracted.count >= 3 ? extracted : defaultUIColors
    }
}

private final class AppleMusicLivingBackdropCache: @unchecked Sendable {
    static let shared = AppleMusicLivingBackdropCache()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 20
        c.totalCostLimit = 4 * 1024 * 1024
        return c
    }()

    private init() {}

    func cachedBackdrop(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func storeBackdrop(_ image: UIImage, forKey key: String) {
        let cost = (image.cgImage.map { $0.bytesPerRow * $0.height }) ?? (96 * 192 * 4)
        cache.setObject(image, forKey: key as NSString, cost: max(1, cost))
    }

    /// Renders a soft 96x192 living ambient mesh off-main-thread; GPU bilinear upscaling stretches it smoothly
    /// across the viewport with zero live full-screen blur passes.
    static func renderBackdropImage(cgImage: CGImage?, cacheKey: String) -> UIImage? {
        let width = 96
        let height = 192
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let w = CGFloat(width)
        let h = CGFloat(height)
        ctx.translateBy(x: 0, y: h)
        ctx.scaleBy(x: 1, y: -1)

        // Base charcoal fill
        ctx.setFillColor(UIColor(red: 0.05, green: 0.05, blue: 0.07, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        let colors = AppleMusicPaletteExtractor.uiColors(from: cgImage, cacheKey: cacheKey)
        let c0 = colors.indices.contains(0) ? colors[0] : AppleMusicPaletteExtractor.defaultUIColors[0]
        let c1 = colors.indices.contains(1) ? colors[1] : AppleMusicPaletteExtractor.defaultUIColors[1]
        let c2 = colors.indices.contains(2) ? colors[2] : c0

        func drawSoftOrb(color: UIColor, center: CGPoint, radius: CGFloat, peakAlpha: CGFloat) {
            let gradColors = [
                color.withAlphaComponent(peakAlpha).cgColor,
                color.withAlphaComponent(peakAlpha * 0.45).cgColor,
                color.withAlphaComponent(0.0).cgColor
            ] as CFArray
            let locations: [CGFloat] = [0.0, 0.55, 1.0]
            guard let gradient = CGGradient(colorsSpace: colorSpace, colors: gradColors, locations: locations) else { return }
            ctx.drawRadialGradient(
                gradient,
                startCenter: center,
                startRadius: 0,
                endCenter: center,
                endRadius: radius,
                options: [.drawsAfterEndLocation]
            )
        }

        drawSoftOrb(color: c0, center: CGPoint(x: w * 0.64, y: h * 0.36), radius: w * 0.95, peakAlpha: 0.85)
        drawSoftOrb(color: c1, center: CGPoint(x: w * 0.32, y: h * 0.54), radius: w * 0.90, peakAlpha: 0.80)
        drawSoftOrb(color: c2, center: CGPoint(x: w * 0.72, y: h * 0.74), radius: w * 0.82, peakAlpha: 0.75)

        if let cgImage {
            // Prefilter artwork to a tiny 16x32 buffer for a silky blur wash without CoreImage overhead.
            let tinyW = 16
            let tinyH = 32
            if let tinyCtx = CGContext(
                data: nil,
                width: tinyW,
                height: tinyH,
                bitsPerComponent: 8,
                bytesPerRow: tinyW * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                tinyCtx.interpolationQuality = .low
                let srcW = CGFloat(max(1, cgImage.width))
                let srcH = CGFloat(max(1, cgImage.height))
                let scale = max(CGFloat(tinyW) / srcW, CGFloat(tinyH) / srcH)
                let drawW = srcW * scale
                let drawH = srcH * scale
                let drawRect = CGRect(
                    x: (CGFloat(tinyW) - drawW) * 0.5,
                    y: (CGFloat(tinyH) - drawH) * 0.5,
                    width: drawW,
                    height: drawH
                )
                tinyCtx.draw(cgImage, in: drawRect)
                if let blurredWash = tinyCtx.makeImage() {
                    ctx.saveGState()
                    ctx.setAlpha(0.28)
                    ctx.interpolationQuality = .high
                    ctx.draw(blurredWash, in: CGRect(x: 0, y: 0, width: w, height: h))
                    ctx.restoreGState()
                }
            }
        }

        // Vertical contrast scrim for lyric legibility
        let scrimColors = [
            UIColor.black.withAlphaComponent(0.25).cgColor,
            UIColor.black.withAlphaComponent(0.32).cgColor,
            UIColor.black.withAlphaComponent(0.55).cgColor
        ] as CFArray
        let scrimLocations: [CGFloat] = [0.0, 0.5, 1.0]
        if let scrim = CGGradient(colorsSpace: colorSpace, colors: scrimColors, locations: scrimLocations) {
            ctx.drawLinearGradient(
                scrim,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: 0, y: h),
                options: []
            )
        }

        guard let outCG = ctx.makeImage() else { return nil }
        return UIImage(cgImage: outCG)
    }
}

struct AppleMusicLivingBackground: View {
    let artwork: UIImage?
    var artworkKey: String = ""
    var isPlaying: Bool = true

    @State private var renderedBackdrop: UIImage?
    @State private var renderedKey: String = ""

    var body: some View {
        let renderKey = AppleMusicPaletteExtractor.cacheIdentity(for: artwork, artworkKey: artworkKey)
        let activeBackdrop: UIImage? = {
            if let hit = AppleMusicLivingBackdropCache.shared.cachedBackdrop(forKey: renderKey) {
                return hit
            }
            if renderedKey == renderKey {
                return renderedBackdrop
            }
            return renderedBackdrop
        }()

        Color(red: 0.05, green: 0.05, blue: 0.07)
            .overlay {
                if let activeBackdrop {
                    Image(uiImage: activeBackdrop)
                        .resizable()
                        .scaledToFill()
                } else {
                    LinearGradient(
                        colors: [
                            AppleMusicPaletteExtractor.defaultPalette[0].opacity(0.65),
                            AppleMusicPaletteExtractor.defaultPalette[1].opacity(0.55),
                            Color(red: 0.05, green: 0.05, blue: 0.07)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }
            .clipped()
            .ignoresSafeArea()
            .animation(.easeInOut(duration: 0.5), value: renderKey)
            .task(id: renderKey) {
                if let hit = AppleMusicLivingBackdropCache.shared.cachedBackdrop(forKey: renderKey) {
                    if renderedKey != renderKey || renderedBackdrop !== hit {
                        renderedBackdrop = hit
                        renderedKey = renderKey
                    }
                    return
                }
                let sourceCG = artwork?.cgImage
                let keyCopy = renderKey
                let rendered = await Task.detached(priority: .userInitiated) {
                    AppleMusicLivingBackdropCache.renderBackdropImage(cgImage: sourceCG, cacheKey: keyCopy)
                }.value
                guard !Task.isCancelled else { return }
                if let rendered {
                    AppleMusicLivingBackdropCache.shared.storeBackdrop(rendered, forKey: keyCopy)
                    renderedBackdrop = rendered
                    renderedKey = keyCopy
                }
            }
    }
}

// MARK: - 1:1 Apple Music Time-Synced Lyrics View

struct AppleMusicLyricsView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(SyncedLyricsService.self) private var lyricsService
    @Environment(AppSettings.self) private var settings
    @Environment(\.scenePhase) private var scenePhase

    let item: MediaItem
    let onOpenGeniusWeb: (String, String) -> Void

    @State private var tiktokMedia = TikTokMediaService.shared
    @State private var wholeSongAI = WholeSongAIService.shared
    @State private var songIDService = SongIdentificationService.shared
    @State private var pinnedSeekIndex: Int?
    @State private var pinnedSeekEffectiveMin: Double = 0
    @State private var pinnedSeekExpiresAt: Date = .distantPast
    @State private var currentActiveIndex: Int?
    @State private var isUserScrolling = false
    @State private var resumeAutoScrollTask: Task<Void, Never>?
    @State private var lastScrollMarkUptime: TimeInterval = 0
    @State private var copiedBannerText: String?
    @State private var randomGifURL: URL?
    @AppStorage("showLyricsPronunciation") private var showPronunciation = true
    @AppStorage("showLyricsTranslation") private var showTranslation = false
    @State private var songForeignScript: LyricsPronunciationHelper.ScriptKind?
    @State private var pronunciationByLineID: [UUID: String] = [:]
    @State private var adLibPiecesByLineID: [UUID: [PrecomputedLyricPiece]] = [:]
    @State private var adLibWordFlagsByLineID: [UUID: [Bool]] = [:]
    @State private var pronunciationCacheToken: String = ""
    @State private var translationByLineID: [UUID: String] = [:]
    @State private var isTranslatingLyrics = false

    var body: some View {
        let expectedKey = lyricsService.cacheKey(for: item)
        let isFinalizing = !item.relativePath.hasPrefix("__remote__/") && lyricsService.finalizingKey == expectedKey
        let displayedLyrics: ResolvedTrackLyrics? = {
            guard let lyrics = lyricsService.currentLyrics,
                  lyrics.cacheKey == expectedKey,
                  !lyrics.lines.isEmpty else { return nil }
            return lyrics
        }()
        let isLiveAnimating = mediaManager.isPlaying && scenePhase == .active
        let activeTrackingKey = "\(displayedLyrics?.cacheKey ?? "")|\(displayedLyrics?.lines.count ?? 0)|\(displayedLyrics?.isTimeSynced == true)|\(displayedLyrics?.syncedOffsetSeconds ?? 0)|\(displayedLyrics?.tempoScale ?? 1)|\(isLiveAnimating)"
        let pausedTimeTick: Double = mediaManager.isPlaying ? 0 : mediaManager.currentTime

        return VStack(spacing: 0) {
            aiStatusHeaderBar

            ZStack(alignment: .bottom) {
                if let lyrics = displayedLyrics {
                    lyricsScrollContent(
                        lyrics: lyrics,
                        activeIndex: lyrics.isTimeSynced ? currentActiveIndex : nil,
                        isLiveAnimating: isLiveAnimating,
                        pausedTimeTick: pausedTimeTick
                    )
                } else if isFinalizing {
                    VStack(spacing: 14) {
                        ProgressView()
                            .tint(.white)
                            .controlSize(.large)
                        Text("Syncing Lyrics to This Song...")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                        Text("Lyrics appear once every line is timed")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if lyricsService.currentLoadingKey == expectedKey {
                    VStack(spacing: 14) {
                        ProgressView()
                            .tint(.white)
                            .controlSize(.large)
                        Text("Finding Synced Lyrics...")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                        Text(item.displayTitle)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    emptyOrErrorLyricsView
                }

                VStack(spacing: 8) {
                    if isFinalizing, displayedLyrics != nil {
                        HStack(spacing: 6) {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(0.65)
                            Text("Refining timing...")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.20), lineWidth: 0.8))
                        .transition(.opacity)
                    }

                    if let copiedBannerText {
                        Text(copiedBannerText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(.ultraThinMaterial, in: Capsule())
                            .transition(.opacity)
                    }

                    HStack(spacing: 8) {
                        if let script = songForeignScript, displayedLyrics != nil {
                            Button {
                                AppHaptics.selection()
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    showPronunciation.toggle()
                                }
                            } label: {
                                Label(
                                    showPronunciation ? "\(script.toggleLabel) On" : "\(script.toggleLabel) Off",
                                    systemImage: showPronunciation ? "character.book.closed.fill" : "character.book.closed"
                                )
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(showPronunciation ? 0.96 : 0.72))
                                .padding(.horizontal, 13)
                                .padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule())
                                .overlay(
                                    Capsule().strokeBorder(
                                        .white.opacity(showPronunciation ? 0.32 : 0.16),
                                        lineWidth: 0.8
                                    )
                                )
                            }
                            .buttonStyle(.plain)
                        }

                        if #available(iOS 18.0, *),
                           displayedLyrics != nil {
                            Button {
                                AppHaptics.selection()
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    showTranslation.toggle()
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    if isTranslatingLyrics {
                                        ProgressView()
                                            .tint(.white)
                                            .scaleEffect(0.65)
                                    } else {
                                        Image(systemName: showTranslation ? "globe.americas.fill" : "globe")
                                    }
                                    Text(showTranslation ? "English On" : "Translate")
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(showTranslation ? 0.96 : 0.72))
                                .padding(.horizontal, 13)
                                .padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule())
                                .overlay(
                                    Capsule().strokeBorder(
                                        .white.opacity(showTranslation ? 0.32 : 0.16),
                                        lineWidth: 0.8
                                    )
                                )
                            }
                            .buttonStyle(.plain)
                        }

                        if isUserScrolling, lyricsService.currentLyrics?.isTimeSynced == true {
                            Button {
                                AppHaptics.selection()
                                isUserScrolling = false
                                resumeAutoScrollTask?.cancel()
                            } label: {
                                Label("Back to Current Line", systemImage: "arrow.up.and.down.text.horizontal")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .task(id: activeTrackingKey) {
            guard let lyrics = displayedLyrics, lyrics.isTimeSynced else {
                if currentActiveIndex != nil { currentActiveIndex = nil }
                return
            }
            func syncActiveLine() {
                let now = Date()
                let eff = liveEffectivePlaybackTime(
                    at: now,
                    offset: lyrics.syncedOffsetSeconds,
                    tempoScale: lyrics.tempoScale
                )
                let newIdx = activeLineIndex(in: lyrics.lines, at: eff, now: now)
                if currentActiveIndex != newIdx {
                    currentActiveIndex = newIdx
                }
            }
            syncActiveLine()
            guard isLiveAnimating else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 80_000_000)
                guard !Task.isCancelled else { break }
                syncActiveLine()
            }
        }
        .task(id: "\(lyricsService.currentLyrics?.cacheKey ?? "")|\(lyricsService.currentLyrics?.lines.count ?? 0)|\(lyricsService.currentLyrics?.lines.first?.id.uuidString ?? "")|\(lyricsService.currentLyrics?.lines.last?.id.uuidString ?? "")") {
            guard let lyrics = lyricsService.currentLyrics, lyrics.cacheKey == expectedKey else {
                songForeignScript = nil
                pronunciationByLineID = [:]
                adLibPiecesByLineID = [:]
                adLibWordFlagsByLineID = [:]
                pronunciationCacheToken = ""
                return
            }
            let token = "\(lyrics.cacheKey)|\(lyrics.lines.count)|\(lyrics.lines.first?.id.uuidString ?? "")|\(lyrics.lines.last?.id.uuidString ?? "")"
            guard token != pronunciationCacheToken else { return }
            if let cached = LyricsPrecomputeLRUCache.shared.get(cacheKey: lyrics.cacheKey, token: token) {
                songForeignScript = cached.script
                pronunciationByLineID = cached.pronunciationByLineID
                adLibPiecesByLineID = cached.adLibPiecesByLineID
                adLibWordFlagsByLineID = cached.adLibWordFlagsByLineID
                pronunciationCacheToken = token
                translationByLineID = [:]
                return
            }
            let computed = await Task.detached(priority: .userInitiated) { () -> PrecomputedLyricsData in
                let pron = LyricsPronunciationHelper.buildPronunciationMap(for: lyrics)
                var piecesMap: [UUID: [PrecomputedLyricPiece]] = [:]
                var flagsMap: [UUID: [Bool]] = [:]
                piecesMap.reserveCapacity(lyrics.lines.count)
                for line in lyrics.lines where !line.isInstrumentalBreak {
                    piecesMap[line.id] = AdLibs.pieces(line.text).map {
                        PrecomputedLyricPiece(text: $0.text, isAdLib: $0.isAdLib)
                    }
                    if !line.words.isEmpty {
                        flagsMap[line.id] = AdLibs.flags(line.words)
                    }
                }
                return PrecomputedLyricsData(
                    token: token,
                    script: pron.script,
                    pronunciationByLineID: pron.byLineID,
                    adLibPiecesByLineID: piecesMap,
                    adLibWordFlagsByLineID: flagsMap
                )
            }.value
            if !Task.isCancelled {
                LyricsPrecomputeLRUCache.shared.set(computed, for: lyrics.cacheKey)
                songForeignScript = computed.script
                pronunciationByLineID = computed.pronunciationByLineID
                adLibPiecesByLineID = computed.adLibPiecesByLineID
                adLibWordFlagsByLineID = computed.adLibWordFlagsByLineID
                pronunciationCacheToken = token
                translationByLineID = [:]
            }
        }
        .modifier(
            LyricsTranslationBridgeModifier(
                isEnabled: showTranslation,
                lyrics: lyricsService.currentLyrics?.cacheKey == expectedKey ? lyricsService.currentLyrics : nil,
                translations: $translationByLineID,
                isTranslating: $isTranslatingLyrics
            )
        )
        .onAppear {
            recordPlaybackDiagnostics()
            tiktokMedia.refreshIfDue()
            pickRandomTikTokGif()
            lyricsService.loadLyricsIfNeeded(for: item)
        }
        .onChange(of: pausedTimeTick) { _, _ in
            guard !mediaManager.isPlaying, let lyrics = displayedLyrics, lyrics.isTimeSynced else { return }
            let now = Date()
            let eff = liveEffectivePlaybackTime(
                at: now,
                offset: lyrics.syncedOffsetSeconds,
                tempoScale: lyrics.tempoScale
            )
            let newIdx = activeLineIndex(in: lyrics.lines, at: eff, now: now)
            if currentActiveIndex != newIdx {
                currentActiveIndex = newIdx
            }
        }
        .onChange(of: expectedKey) { _, _ in
            isUserScrolling = false
            pinnedSeekIndex = nil
            pinnedSeekExpiresAt = .distantPast
            currentActiveIndex = nil
            lyricsService.loadLyricsIfNeeded(for: item)
        }
        .onChange(of: item.relativePath) { _, _ in
            isUserScrolling = false
            pinnedSeekIndex = nil
            pinnedSeekExpiresAt = .distantPast
            currentActiveIndex = nil
            recordPlaybackDiagnostics()
            pickRandomTikTokGif()
            lyricsService.loadLyricsIfNeeded(for: item)
        }
        .onChange(of: lyricsService.currentLoadingKey) { oldKey, newKey in
            if oldKey != nil, newKey == nil, settings.autoAISyncLyrics {
                lyricsService.autoRecognizeIfAuthorizedAndNeeded(
                    for: item,
                    playbackTime: mediaManager.currentTime,
                    equalizerPlayer: mediaManager.equalizerPlayer,
                    isEQPlaying: mediaManager.equalizerPlayer.isPlaying,
                    playbackRate: mediaManager.playbackRate
                )
            }
        }
        .onChange(of: songIDService.completedRevision) { _, _ in
            guard songIDService.lastCompletedRelativePath == item.relativePath else {
                return
            }
            let latest = mediaManager.currentItem?.relativePath == item.relativePath ? (mediaManager.currentItem ?? item) : item
            let latestKey = lyricsService.cacheKey(for: latest)
            if lyricsService.currentLyrics?.cacheKey != latestKey,
               lyricsService.currentLoadingKey != latestKey {
                lyricsService.loadLyricsIfNeeded(for: latest, forceReload: false)
            }
        }
        .onChange(of: wholeSongAI.activeTrackPath) { oldPath, newPath in
            if oldPath == item.relativePath, newPath != item.relativePath {
                let latest = mediaManager.currentItem?.relativePath == item.relativePath ? (mediaManager.currentItem ?? item) : item
                let latestKey = lyricsService.cacheKey(for: latest)
                if lyricsService.currentLyrics?.cacheKey != latestKey,
                   lyricsService.currentLoadingKey != latestKey {
                    lyricsService.loadLyricsIfNeeded(for: latest, forceReload: false)
                }
            }
        }
    }

    // MARK: - Top AI Status Banner (Passive Only)

    @ViewBuilder
    private var aiStatusHeaderBar: some View {
        let isSameTrackStatus = lyricsService.aiStatusRelativePath == nil
            || lyricsService.aiStatusRelativePath == item.relativePath
        let statusMsg = isSameTrackStatus ? (lyricsService.aiErrorMessage ?? lyricsService.aiStatusMessage) : nil
        let savedInfo = lyricsService.lastRecognizedTrackInfo
        let showSavedBanner = savedInfo?.relativePath == item.relativePath && savedInfo?.wasAutoSaved == true

        if (statusMsg != nil && !(statusMsg?.isEmpty ?? true)) || showSavedBanner {
            VStack(spacing: 6) {
                if let msg = statusMsg, !msg.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: lyricsService.aiErrorMessage != nil ? "exclamationmark.triangle.fill" : "sparkles")
                            .font(.caption2)
                            .foregroundStyle(lyricsService.aiErrorMessage != nil ? .orange : .green)
                        Text(msg)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .lineLimit(2)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.26), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                if showSavedBanner, let info = savedInfo {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.caption2)
                            .foregroundStyle(.green)
                        Text("Artist DB & Wrapped Confirmed: \(info.artistName) — \(info.songTitle)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.green.opacity(0.18), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 6)
        }
    }

    // MARK: - Main Lyrics Scroll View

    private func lyricsScrollContent(
        lyrics: ResolvedTrackLyrics,
        activeIndex: Int?,
        isLiveAnimating: Bool,
        pausedTimeTick: Double
    ) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: lyrics.isTimeSynced ? 22 : 16) {
                    Color.clear
                        .frame(height: 28)
                        .id("lyrics-top")

                    ForEach(lyrics.lines.indices, id: \.self) { idx in
                        let line = lyrics.lines[idx]
                        let isActive = (activeIndex == idx)
                        let distance = activeIndex.map { abs(idx - $0) } ?? 0
                        let isPast = activeIndex.map { idx < $0 } ?? false

                        Group {
                            if line.isInstrumentalBreak {
                                instrumentalDotsRow(
                                    line: line,
                                    lyrics: lyrics,
                                    isActive: isActive,
                                    isPast: isPast,
                                    isLiveAnimating: isLiveAnimating
                                )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    seekToLine(
                                        line,
                                        index: idx,
                                        in: lyrics.lines,
                                        offset: lyrics.syncedOffsetSeconds,
                                        tempoScale: lyrics.tempoScale
                                    )
                                }
                            } else {
                                LyricLineRow(
                                    line: line,
                                    isTimeSynced: lyrics.isTimeSynced,
                                    isActive: isActive,
                                    isPast: isPast,
                                    distance: distance,
                                    isUserScrolling: isUserScrolling,
                                    isPlaying: isLiveAnimating,
                                    pausedTimeTick: isActive ? pausedTimeTick : 0,
                                    cachedPieces: adLibPiecesByLineID[line.id] ?? [PrecomputedLyricPiece(text: line.text, isAdLib: false)],
                                    adLibWordFlags: isActive ? (adLibWordFlagsByLineID[line.id] ?? []) : [],
                                    phoneticText: showPronunciation ? pronunciationByLineID[line.id] : nil,
                                    translatedText: showTranslation ? translationByLineID[line.id] : nil,
                                    liveEffectiveTime: { date in
                                        liveEffectivePlaybackTime(
                                            at: date,
                                            offset: lyrics.syncedOffsetSeconds,
                                            tempoScale: lyrics.tempoScale
                                        )
                                    },
                                    onTapSeek: {
                                        if lyrics.isTimeSynced {
                                            seekToLine(
                                                line,
                                                index: idx,
                                                in: lyrics.lines,
                                                offset: lyrics.syncedOffsetSeconds,
                                                tempoScale: lyrics.tempoScale
                                            )
                                        }
                                    },
                                    onCopyLine: {
                                        UIPasteboard.general.string = line.text
                                        showCopiedToast("Copied lyric line")
                                    },
                                    onCopyFullLyrics: {
                                        let fullText = lyrics.lines
                                            .filter { !$0.isInstrumentalBreak && !$0.text.isEmpty }
                                            .map(\.text)
                                            .joined(separator: "\n")
                                        UIPasteboard.general.string = fullText
                                        showCopiedToast("Copied full lyrics")
                                    },
                                    onReportWrong: {
                                        AppHaptics.light()
                                        lyricsService.reportLyricsOrTimingWrong(for: item)
                                        showCopiedToast("Re-checking lyrics & timing…")
                                    }
                                )
                                .equatable()
                            }
                        }
                        .id(line.id)
                    }

                    lyricsFooterView(lyrics: lyrics)
                        .padding(.top, 24)
                        .padding(.bottom, 70)
                }
                .padding(.horizontal, 24)
            }
            .mask(
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: 26)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 36)
                }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { _ in
                        markUserScrolling(fromEnded: false)
                    }
                    .onEnded { _ in
                        markUserScrolling(fromEnded: true)
                    }
            )
            .onChange(of: activeIndex) { _, newIdx in
                guard lyrics.isTimeSynced, !isUserScrolling, let newIdx,
                      lyrics.lines.indices.contains(newIdx) else { return }
                let targetID = lyrics.lines[newIdx].id
                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                    proxy.scrollTo(targetID, anchor: UnitPoint(x: 0.5, y: 0.28))
                }
            }
            .onChange(of: isUserScrolling) { _, scrolling in
                guard !scrolling, lyrics.isTimeSynced, let activeIndex,
                      lyrics.lines.indices.contains(activeIndex) else { return }
                let targetID = lyrics.lines[activeIndex].id
                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                    proxy.scrollTo(targetID, anchor: UnitPoint(x: 0.5, y: 0.28))
                }
            }
            .onAppear {
                if lyrics.isTimeSynced, let activeIndex, lyrics.lines.indices.contains(activeIndex) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        proxy.scrollTo(lyrics.lines[activeIndex].id, anchor: UnitPoint(x: 0.5, y: 0.28))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func instrumentalDotsRow(
        line: SyncedLyricLine,
        lyrics: ResolvedTrackLyrics,
        isActive: Bool,
        isPast: Bool,
        isLiveAnimating: Bool
    ) -> some View {
        if isActive {
            ActiveInstrumentalDotsView(
                line: line,
                isPlaying: isLiveAnimating,
                isUserScrolling: isUserScrolling,
                liveEffectiveTime: { date in
                    liveEffectivePlaybackTime(
                        at: date,
                        offset: lyrics.syncedOffsetSeconds,
                        tempoScale: lyrics.tempoScale
                    )
                }
            )
        } else {
            HStack(spacing: 10) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle()
                        .fill(.white.opacity(isPast ? 0.22 : 0.35))
                        .frame(width: 10, height: 10)
                }
                Spacer()
            }
            .padding(.vertical, 4)
            .opacity(isPast && !isUserScrolling ? 0.35 : 1.0)
            .animation(.easeInOut(duration: 0.25), value: isActive)
        }
    }

    private func lyricsFooterView(lyrics: ResolvedTrackLyrics) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
                .overlay(.white.opacity(0.18))

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(lyrics.sourceLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                    let candTitle = lyrics.trackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    let candArtist = lyrics.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let titleDiff = !candTitle.isEmpty && SyncedLyricsService.normalizeComparable(candTitle) != SyncedLyricsService.normalizeComparable(item.displayTitle)
                    let artistDiff = !candArtist.isEmpty && !SyncedLyricsService.areArtistsCompatible(target: item.artist ?? "", candidate: candArtist)
                    if titleDiff || artistDiff {
                        let displayMeta = candArtist.isEmpty ? candTitle : "\(candTitle) — \(candArtist)"
                        Text(displayMeta)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    if let attr = lyrics.attributionText, !attr.isEmpty {
                        Text(attr)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    if lyrics.isTimeSynced && abs(lyrics.syncedOffsetSeconds) > 0.01 {
                        Text(String(format: "Timing offset: %+.2fs", lyrics.syncedOffsetSeconds))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.65))
                    }
                }
                Spacer()
                Button {
                    AppHaptics.light()
                    lyricsService.reportLyricsOrTimingWrong(for: item)
                    showCopiedToast("Re-checking lyrics & timing…")
                } label: {
                    Label("Lyrics or timing wrong", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.82))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func pickRandomTikTokGif() {
        randomGifURL = tiktokMedia.randomGifURL(excluding: randomGifURL)
    }

    private var emptyOrErrorLyricsView: some View {
        let isAnalyzing = wholeSongAI.isListening(to: item)
            || songIDService.isIdentifying(item)
            || lyricsService.isAIRecognizing

        return VStack(spacing: 16) {
            Text(isAnalyzing ? "Analyzing Lyrics" : "No Lyrics Found")
                .font(.title3.weight(.bold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            if let gifURL = randomGifURL ?? tiktokMedia.randomGifURL() {
                AnimatedTikTokImageView(url: gifURL, contentMode: .scaleAspectFit)
                    .frame(width: 220, height: 170)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
                    .onTapGesture {
                        AppHaptics.light()
                        pickRandomTikTokGif()
                    }
            }

            if wholeSongAI.isListening(to: item) {
                VStack(spacing: 6) {
                    ProgressView(value: max(0.02, wholeSongAI.progressFraction))
                        .tint(.white)
                        .frame(maxWidth: 220)
                    Text(wholeSongAI.statusMessage ?? "Listening to whole song...")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 2)
            } else if songIDService.isIdentifying(item) {
                VStack(spacing: 6) {
                    if let prog = songIDService.analysisProgress(for: item) {
                        ProgressView(value: max(0.05, prog))
                            .tint(.white)
                            .frame(maxWidth: 220)
                    } else {
                        ProgressView()
                            .tint(.white)
                    }
                    Text(songIDService.analysisStatusText(for: item) ?? "Matching song & syncing lyrics in background...")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 2)
            } else if lyricsService.isAIRecognizing {
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(.white)
                    Text(lyricsService.aiStatusMessage ?? "Analyzing audio and syncing lyrics...")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .padding(.top, 2)
            } else {
                HStack(spacing: 12) {
                    Button {
                        AppHaptics.light()
                        lyricsService.loadLyricsIfNeeded(for: item, forceReload: true)
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(.white.opacity(0.18), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        AppHaptics.light()
                        onOpenGeniusWeb(item.displayTitle, item.displayArtist)
                    } label: {
                        Label("Search Genius", systemImage: "magnifyingglass")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Live Audio Clock & Helpers

    private func liveEffectivePlaybackTime(at now: Date, offset: Double, tempoScale: Double = 1.0) -> Double {
        let rawTime = max(0, mediaManager.liveLyricsTime())
        var effective = rawTime * tempoScale + offset
        if now < pinnedSeekExpiresAt {
            effective = max(effective, pinnedSeekEffectiveMin)
        }
        return effective
    }

    /// AVPlayer and the FFmpeg player already subtract the audio route's output latency from their clocks;
    /// only the equalizer (AVAudioEngine) backend reports render time, so Bluetooth delay is subtracted here.
    private func equalizerLatencyCompensation() -> Double {
        guard mediaManager.isUsingEqualizerBackend else { return 0.0 }
        let session = AVAudioSession.sharedInstance()
        let isBuiltIn = session.currentRoute.outputs.allSatisfy {
            $0.portType == .builtInSpeaker || $0.portType == .builtInReceiver
        }
        if isBuiltIn || session.outputLatency <= 0.05 { return 0.0 }
        return min(0.5, session.outputLatency)
    }

    private func activeLineIndex(in lines: [SyncedLyricLine], at effectiveTime: Double, now: Date = .now) -> Int? {
        var bestIdx: Int?
        if !lines.isEmpty {
            let threshold = effectiveTime + 0.06
            var lo = 0
            var hi = lines.count - 1
            var candidate: Int?
            while lo <= hi {
                let mid = lo + (hi - lo) / 2
                if lines[mid].startTime <= threshold {
                    candidate = mid
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            if var idx = candidate {
                while idx >= 0 && lines[idx].startTime < 0 {
                    idx -= 1
                }
                if idx >= 0 {
                    bestIdx = idx
                }
            }
        }
        if now < pinnedSeekExpiresAt,
           let pinnedIdx = pinnedSeekIndex,
           lines.indices.contains(pinnedIdx) {
            let pinnedStart = lines[pinnedIdx].startTime
            if bestIdx == nil || bestIdx! < pinnedIdx || effectiveTime < pinnedStart + 0.12 {
                return pinnedIdx
            }
        }
        return bestIdx
    }

    private func seekToLine(
        _ line: SyncedLyricLine,
        index lineIndex: Int,
        in lines: [SyncedLyricLine],
        offset: Double,
        tempoScale: Double = 1.0
    ) {
        AppHaptics.light()
        let nextStart: Double? = (lineIndex + 1 < lines.count && lines[lineIndex + 1].startTime > line.startTime)
            ? lines[lineIndex + 1].startTime
            : nil
        let maxInside = nextStart.map { max(line.startTime, $0 - 0.06) } ?? max(line.startTime, line.endTime - 0.06)
        let entryEffective = min(maxInside, line.startTime + 0.06)
        let target = max(0, (entryEffective - offset) / max(0.25, tempoScale))

        pinnedSeekIndex = lineIndex
        pinnedSeekEffectiveMin = line.startTime
        pinnedSeekExpiresAt = Date().addingTimeInterval(0.85)
        currentActiveIndex = lineIndex
        isUserScrolling = false
        resumeAutoScrollTask?.cancel()

        mediaManager.seek(to: target)
        if !mediaManager.isPlaying {
            mediaManager.resume()
        }
    }

    private func recordPlaybackDiagnostics() {
        let session = AVAudioSession.sharedInstance()
        let routeDesc = session.currentRoute.outputs.map { "\($0.portType.rawValue)(\($0.portName))" }.joined(separator: ", ")
        SyncDiagnosticsService.shared.updateTrack(relativePath: item.relativePath, fileName: item.fileName) { diag in
            diag.audioOutputRoute = routeDesc.isEmpty ? "unknown" : routeDesc
            diag.isUsingEqualizerBackend = mediaManager.isUsingEqualizerBackend
            diag.outputLatencySeconds = session.outputLatency
            diag.playbackBackend = mediaManager.isUsingFFmpegBackend
                ? "FFmpeg (player compensates latency)"
                : (mediaManager.isUsingEqualizerBackend ? "Equalizer (lyrics view compensates latency)" : "AVPlayer (player compensates latency)")
            diag.latencyCompensationSeconds = equalizerLatencyCompensation()
        }
    }

    private func markUserScrolling(fromEnded: Bool = false) {
        if !isUserScrolling {
            isUserScrolling = true
        }
        let now = ProcessInfo.processInfo.systemUptime
        if !fromEnded && (now - lastScrollMarkUptime) < 0.5 {
            return
        }
        lastScrollMarkUptime = now
        resumeAutoScrollTask?.cancel()
        resumeAutoScrollTask = Task {
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled else { return }
            isUserScrolling = false
        }
    }

    private func showCopiedToast(_ text: String) {
        withAnimation { copiedBannerText = text }
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            withAnimation {
                if copiedBannerText == text { copiedBannerText = nil }
            }
        }
    }
}

private struct LyricLineRow: View, Equatable {
    let line: SyncedLyricLine
    let isTimeSynced: Bool
    let isActive: Bool
    let isPast: Bool
    let distance: Int
    let isUserScrolling: Bool
    let isPlaying: Bool
    let pausedTimeTick: Double
    let cachedPieces: [PrecomputedLyricPiece]
    let adLibWordFlags: [Bool]
    let phoneticText: String?
    let translatedText: String?
    let liveEffectiveTime: (Date) -> Double
    let onTapSeek: () -> Void
    let onCopyLine: () -> Void
    let onCopyFullLyrics: () -> Void
    let onReportWrong: () -> Void

    static func == (lhs: LyricLineRow, rhs: LyricLineRow) -> Bool {
        guard lhs.line.id == rhs.line.id,
              lhs.line.text == rhs.line.text,
              lhs.line.isSpokenDialogue == rhs.line.isSpokenDialogue,
              lhs.isTimeSynced == rhs.isTimeSynced,
              lhs.isActive == rhs.isActive,
              lhs.isPast == rhs.isPast,
              lhs.isUserScrolling == rhs.isUserScrolling,
              lhs.phoneticText == rhs.phoneticText,
              lhs.translatedText == rhs.translatedText,
              lhs.cachedPieces == rhs.cachedPieces else {
            return false
        }
        // Only future lines distinguish distance == 1 vs >= 2 for opacity.
        if !lhs.isActive && !lhs.isPast {
            let lhsNext = lhs.distance == 1
            let rhsNext = rhs.distance == 1
            if lhsNext != rhsNext { return false }
        }
        if lhs.isActive {
            return lhs.isPlaying == rhs.isPlaying
                && lhs.pausedTimeTick == rhs.pausedTimeTick
                && lhs.line.words == rhs.line.words
                && lhs.adLibWordFlags == rhs.adLibWordFlags
        }
        return true
    }

    var body: some View {
        let baseOpacity: Double = {
            if !isTimeSynced { return 0.90 }
            if isActive { return 1.0 }
            if isUserScrolling { return 0.72 }
            if isPast { return 0.30 }
            return distance == 1 ? 0.50 : 0.34
        }()

        let scale: CGFloat = (!isTimeSynced || isActive) ? 1.0 : 0.94
        let fontSize: CGFloat = line.isSpokenDialogue ? (isTimeSynced ? 22 : 19) : (isTimeSynced ? 29 : 23)
        let adLibFont = Font.system(size: fontSize * AdLibs.sizeScale, weight: .semibold)

        Button(action: onTapSeek) {
            VStack(alignment: .leading, spacing: 3) {
                Group {
                    if isTimeSynced && isActive && !line.words.isEmpty {
                        ActiveWordHighlightLineView(
                            words: line.words,
                            adLibFlags: adLibWordFlags,
                            adLibFont: adLibFont,
                            isPlaying: isPlaying,
                            pausedTimeTick: pausedTimeTick,
                            liveEffectiveTime: liveEffectiveTime
                        )
                    } else {
                        cachedPieces.reduce(Text("")) { partial, piece in
                            let text = Text(piece.text)
                                .foregroundColor(.white.opacity(piece.isAdLib ? baseOpacity * AdLibs.opacityScale : baseOpacity))
                            return partial + (piece.isAdLib ? text.font(adLibFont) : text)
                        }
                    }
                }
                .font(.system(
                    size: fontSize,
                    weight: line.isSpokenDialogue ? .semibold : .bold,
                    design: .default
                ))
                .italic(line.isSpokenDialogue)
                .lineSpacing(4)
                .multilineTextAlignment(.leading)

                if let phonetic = phoneticText, !phonetic.isEmpty {
                    Text(phonetic)
                        .font(.system(
                            size: isTimeSynced ? 15 : 13.5,
                            weight: isActive ? .medium : .regular,
                            design: .default
                        ))
                        .foregroundColor(.white.opacity(isActive ? 0.78 : max(0.22, baseOpacity * 0.72)))
                        .lineSpacing(2)
                        .multilineTextAlignment(.leading)
                        .padding(.top, 1)
                }

                if let translated = translatedText, !translated.isEmpty {
                    Text(translated)
                        .font(.system(
                            size: isTimeSynced ? 15 : 13.5,
                            weight: isActive ? .semibold : .regular,
                            design: .default
                        ))
                        .italic()
                        .foregroundColor(.white.opacity(isActive ? 0.88 : max(0.24, baseOpacity * 0.74)))
                        .lineSpacing(2)
                        .multilineTextAlignment(.leading)
                        .padding(.top, 1)
                }
            }
            .scaleEffect(scale, anchor: .leading)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .animation(.spring(response: 0.24, dampingFraction: 0.86), value: isActive)
            .animation(.easeOut(duration: 0.2), value: isUserScrolling)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if isTimeSynced {
                Button(action: onTapSeek) {
                    Label("Play from Here", systemImage: "play.fill")
                }
            }
            Button(action: onCopyLine) {
                Label("Copy Line", systemImage: "doc.on.doc")
            }
            Button(action: onCopyFullLyrics) {
                Label("Copy Full Lyrics", systemImage: "text.alignleft")
            }
            Divider()
            Button(action: onReportWrong) {
                Label("Lyrics or timing wrong", systemImage: "arrow.triangle.2.circlepath")
            }
        }
    }
}


private struct PrecomputedLyricPiece: Equatable, Sendable {
    let text: String
    let isAdLib: Bool
}

private struct PrecomputedLyricsData: Sendable {
    let token: String
    let script: LyricsPronunciationHelper.ScriptKind?
    let pronunciationByLineID: [UUID: String]
    let adLibPiecesByLineID: [UUID: [PrecomputedLyricPiece]]
    let adLibWordFlagsByLineID: [UUID: [Bool]]
}

@MainActor
private final class LyricsPrecomputeLRUCache {
    static let shared = LyricsPrecomputeLRUCache()
    private let capacity = 8
    private var entries: [String: PrecomputedLyricsData] = [:]
    private var accessOrder: [String] = []

    func get(cacheKey: String, token: String) -> PrecomputedLyricsData? {
        guard let cached = entries[cacheKey], cached.token == token else { return nil }
        if let idx = accessOrder.firstIndex(of: cacheKey) {
            accessOrder.remove(at: idx)
        }
        accessOrder.append(cacheKey)
        return cached
    }

    func set(_ data: PrecomputedLyricsData, for cacheKey: String) {
        entries[cacheKey] = data
        if let idx = accessOrder.firstIndex(of: cacheKey) {
            accessOrder.remove(at: idx)
        }
        accessOrder.append(cacheKey)
        while accessOrder.count > capacity {
            let evicted = accessOrder.removeFirst()
            entries.removeValue(forKey: evicted)
        }
    }
}

private struct ActiveWordHighlightLineView: View {
    let words: [LyricWordTiming]
    let adLibFlags: [Bool]
    let adLibFont: Font
    let isPlaying: Bool
    let pausedTimeTick: Double
    let liveEffectiveTime: (Date) -> Double

    var body: some View {
        let _ = pausedTimeTick
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlaying)) { timeline in
            wordHighlightedText(effectiveTime: liveEffectiveTime(timeline.date))
        }
    }

    private func wordHighlightedText(effectiveTime: Double) -> Text {
        let visualTime = isPlaying ? (effectiveTime + 0.04) : effectiveTime
        return words.enumerated().reduce(Text("")) { partial, pair in
            let (idx, word) = pair
            let prefixSpace = (idx > 0 && words[idx - 1].hasTrailingSpace) ? " " : ""
            let progress: Double
            if visualTime >= word.endTime {
                progress = 1.0
            } else if visualTime <= word.startTime {
                progress = 0.0
            } else {
                let span = max(0.04, word.endTime - word.startTime)
                let norm = min(1.0, max(0.0, (visualTime - word.startTime) / span))
                progress = 1.0 - pow(1.0 - norm, 2.5)
            }
            let isAdLib = idx < adLibFlags.count && adLibFlags[idx]
            let wordOpacity = 0.36 + 0.64 * progress
            let text = Text(prefixSpace + word.text)
                .foregroundColor(.white.opacity(isAdLib ? wordOpacity * AdLibs.opacityScale : wordOpacity))
            return partial + (isAdLib ? text.font(adLibFont) : text)
        }
    }
}

private struct ActiveInstrumentalDotsView: View {
    let line: SyncedLyricLine
    let isPlaying: Bool
    let isUserScrolling: Bool
    let liveEffectiveTime: (Date) -> Double

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlaying)) { timeline in
            let effectiveTime = liveEffectiveTime(timeline.date)
            let span = max(0.5, line.endTime - line.startTime)
            let frac = min(1.0, max(0.0, (effectiveTime - line.startTime) / span))
            HStack(spacing: 10) {
                ForEach(0..<3, id: \.self) { dotIdx in
                    let threshold = Double(dotIdx) / 3.0
                    let dotLevel = min(1.0, max(0.28, (frac - threshold) * 3.0 + 0.35))
                    let dotScale = (frac >= threshold && frac < threshold + 0.40) ? 1.25 : 1.0
                    Circle()
                        .fill(.white.opacity(dotLevel))
                        .frame(width: 10, height: 10)
                        .scaleEffect(dotScale)
                }
                Spacer()
            }
            .padding(.vertical, 10)
            .opacity(1.0)
        }
    }
}

enum LyricsClock {
    /// Drift larger than this is a seek, stall or real slip and is applied at once.
    static let snapThresholdSeconds = 0.15

    static func anchor(predicted: Double, reported: Double) -> Double {
        let drift = reported - predicted
        if abs(drift) >= snapThresholdSeconds { return reported }
        return predicted + drift * 0.2
    }

    /// The clock is re-anchored to the player about five times a second, or at once on a jump. (It runs on its
    /// own for at most 0.25 s between anchors.)
    static func needsReanchor(sinceLast: Double, predicted: Double, reported: Double) -> Bool {
        sinceLast >= 0.2 || abs(reported - predicted) >= snapThresholdSeconds
    }
}

/// Bridges Apple's built-in on-device iOS 18 Translation framework safely so older iOS versions stay untouched.
private struct LyricsTranslationBridgeModifier: ViewModifier {
    let isEnabled: Bool
    let lyrics: ResolvedTrackLyrics?
    @Binding var translations: [UUID: String]
    @Binding var isTranslating: Bool

    func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            content.modifier(
                IOS18LyricsTranslationModifier(
                    isEnabled: isEnabled,
                    lyrics: lyrics,
                    translations: $translations,
                    isTranslating: $isTranslating
                )
            )
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if canImport(Translation)
@available(iOS 18.0, *)
private struct IOS18LyricsTranslationModifier: ViewModifier {
    let isEnabled: Bool
    let lyrics: ResolvedTrackLyrics?
    @Binding var translations: [UUID: String]
    @Binding var isTranslating: Bool

    @State private var config: TranslationSession.Configuration?

    private var triggerKey: String {
        guard isEnabled, let lyrics else { return "off" }
        return "on|\(lyrics.cacheKey)|\(lyrics.lines.count)|\(lyrics.lines.first?.id.uuidString ?? "")"
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: triggerKey, initial: true) { _, newValue in
                guard isEnabled, let lyrics, !lyrics.lines.isEmpty else {
                    config = nil
                    isTranslating = false
                    return
                }
                if !translations.isEmpty && newValue.contains(lyrics.cacheKey) {
                    return
                }
                if config == nil {
                    config = TranslationSession.Configuration(
                        source: nil,
                        target: Locale.Language(identifier: "en")
                    )
                } else {
                    config?.invalidate()
                }
            }
            .translationTask(config) { session in
                guard isEnabled, let lyrics else { return }
                let requests: [TranslationSession.Request] = lyrics.lines.compactMap { line in
                    guard !line.isInstrumentalBreak else { return nil }
                    let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return nil }
                    return TranslationSession.Request(sourceText: text, clientIdentifier: line.id.uuidString)
                }
                guard !requests.isEmpty else { return }
                await MainActor.run { isTranslating = true }
                defer {
                    Task { @MainActor in isTranslating = false }
                }
                do {
                    let responses = try await session.translations(from: requests)
                    var mapped: [UUID: String] = [:]
                    mapped.reserveCapacity(responses.count)
                    for resp in responses {
                        if let idStr = resp.clientIdentifier,
                           let uuid = UUID(uuidString: idStr) {
                            let target = resp.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !target.isEmpty && target.lowercased() != resp.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                                mapped[uuid] = target
                            }
                        }
                    }
                    await MainActor.run {
                        translations = mapped
                    }
                } catch {
                    // User cancelled language download or language pack unavailable; leave original lyrics cleanly visible.
                }
            }
    }
}
#endif
