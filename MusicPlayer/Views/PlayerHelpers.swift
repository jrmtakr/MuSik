import AVKit
import CoreTransferable
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MovieTransferable: Transferable, Sendable {
    let url: URL
    let suggestedFileName: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let fileName = received.file.lastPathComponent
            let destURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString)_\(fileName)")
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.copyItem(at: received.file, to: destURL)
            return Self(url: destURL, suggestedFileName: fileName)
        }
    }
}

/// Subclass of AVPlayerViewController that detaches its AVPlayer right before disappearing
/// (e.g. when swiping down the Now Playing sheet) so UIKit never auto-pauses active playback.
final class NonPausingPlayerViewController: AVPlayerViewController {
    weak var detacher: BackgroundVideoDetacher?
    weak var targetPlayer: AVPlayer?

    override func willMove(toParent parent: UIViewController?) {
        if parent == nil,
           detacher?.pictureInPictureActive != true,
           detacher?.isFullScreenActive != true {
            MediaManager.shared.suppressExternalVideoPause(for: 0.45)
            self.player = nil
        }
        super.willMove(toParent: parent)
    }

    override func viewWillDisappear(_ animated: Bool) {
        let shouldDetach = detacher?.pictureInPictureActive != true
            && detacher?.isFullScreenActive != true
        let activePlayer = self.player ?? targetPlayer
        if shouldDetach {
            MediaManager.shared.suppressExternalVideoPause(for: 0.45)
            self.player = nil
        }
        super.viewWillDisappear(animated)
        if shouldDetach, let coordinator = transitionCoordinator {
            coordinator.animate(alongsideTransition: nil) { [weak self, weak activePlayer] context in
                guard let self, context.isCancelled, self.detacher?.isDetached != true else { return }
                self.player = activePlayer ?? self.targetPlayer
            }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if self.player == nil, detacher?.isDetached != true, let targetPlayer {
            self.player = targetPlayer
        }
    }
}

struct PiPVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeCoordinator() -> BackgroundVideoDetacher { BackgroundVideoDetacher() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = NonPausingPlayerViewController()
        controller.detacher = context.coordinator
        controller.targetPlayer = player
        if !context.coordinator.isDetached {
            controller.player = player
            if MediaManager.shared.shouldAutoPlayAttachedPlayer, player.timeControlStatus == .paused {
                player.playImmediately(atRate: MediaManager.effectivePlaybackRate(MediaManager.shared.playbackRate))
            }
        }
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = AppSettings.showsVideoWindowWhenLeavingApp
        controller.updatesNowPlayingInfoCenter = false
        controller.showsPlaybackControls = true
        controller.delegate = context.coordinator
        context.coordinator.attach(
            detach: { [weak controller] in controller?.player = nil },
            reattach: { [weak controller] in controller?.player = player }
        )
        context.coordinator.beforeLeaving = { [weak controller] in
            controller?.canStartPictureInPictureAutomaticallyFromInline = AppSettings.showsVideoWindowWhenLeavingApp
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if let nonPausing = uiViewController as? NonPausingPlayerViewController {
            nonPausing.detacher = context.coordinator
            nonPausing.targetPlayer = player
        }
        context.coordinator.attach(
            detach: { [weak uiViewController] in uiViewController?.player = nil },
            reattach: { [weak uiViewController] in uiViewController?.player = player }
        )
        if uiViewController.player !== player, !context.coordinator.isDetached {
            uiViewController.player = player
            if MediaManager.shared.shouldAutoPlayAttachedPlayer, player.timeControlStatus == .paused {
                player.playImmediately(atRate: MediaManager.effectivePlaybackRate(MediaManager.shared.playbackRate))
            }
        }
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: BackgroundVideoDetacher) {
        let activePlayer = uiViewController.player ?? (uiViewController as? NonPausingPlayerViewController)?.targetPlayer
        if !coordinator.pictureInPictureActive {
            MediaManager.shared.suppressExternalVideoPause(for: 0.45)
            uiViewController.player = nil
        }
        if MediaManager.shared.shouldAutoPlayAttachedPlayer,
           !MediaManager.shared.isAudioSessionInterrupted,
           let activePlayer {
            DispatchQueue.main.async {
                if MediaManager.shared.shouldAutoPlayAttachedPlayer,
                   !MediaManager.shared.isAudioSessionInterrupted,
                   MediaManager.shared.player === activePlayer,
                   activePlayer.timeControlStatus == .paused {
                    activePlayer.playImmediately(atRate: MediaManager.effectivePlaybackRate(MediaManager.shared.playbackRate))
                }
            }
        }
    }
}

/// iOS pauses a player that's showing video when the screen locks or the app goes to the background, which
/// stopped songs that were playing as music videos. Apple's way around it: take the player off the screen while in
/// the background (the sound keeps going) and put it back on return. Picture in Picture is left alone.
final class BackgroundVideoDetacher: NSObject, AVPlayerViewControllerDelegate {
    private var detach: (() -> Void)?
    private var reattach: (() -> Void)?
    private var observers: [NSObjectProtocol] = []
    private(set) var pictureInPictureActive = false
    private(set) var isFullScreenActive = false
    private(set) var isDetached = false
    /// Runs just before the app leaves the screen (the video window setting is applied then, so a change in
    /// Settings counts right away).
    var beforeLeaving: (() -> Void)?

    private static var isAppInBackground: Bool {
        Thread.isMainThread ? MainActor.assumeIsolated { UIApplication.shared.applicationState == .background } : false
    }

    override init() {
        super.init()
        self.isDetached = Self.isAppInBackground
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.beforeLeaving?()
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, !self.pictureInPictureActive else { return }
            self.isDetached = true
            MediaManager.shared.suppressExternalVideoPause(for: 0.45)
            self.detach?()
            // Immediately nudge playback on the next turn if iOS paused AVPlayer during background detach.
            if MediaManager.shared.shouldAutoPlayAttachedPlayer && !MediaManager.shared.isAudioSessionInterrupted {
                DispatchQueue.main.async {
                    if MediaManager.shared.shouldAutoPlayAttachedPlayer,
                       !MediaManager.shared.isAudioSessionInterrupted,
                       let player = MediaManager.shared.player,
                       player.timeControlStatus == .paused {
                        player.playImmediately(atRate: MediaManager.effectivePlaybackRate(MediaManager.shared.playbackRate))
                    }
                }
            }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.isDetached else { return }
            self.isDetached = false
            self.reattach?()
        })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.isDetached else { return }
            self.isDetached = false
            self.reattach?()
        })
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func attach(detach: @escaping () -> Void, reattach: @escaping () -> Void) {
        self.detach = detach
        self.reattach = reattach
    }

    func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        pictureInPictureActive = true
    }

    func playerViewController(_ playerViewController: AVPlayerViewController, failedToStartPictureInPictureWithError error: Error) {
        pictureInPictureActive = false
        if Self.isAppInBackground {
            isDetached = true
            detach?()
        }
    }

    func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        pictureInPictureActive = false
        if Self.isAppInBackground {
            isDetached = true
            detach?()
        }
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
    ) {
        isFullScreenActive = true
        MediaManager.shared.suppressExternalVideoPause(for: 0.6)
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
    ) {
        MediaManager.shared.suppressExternalVideoPause(for: 0.6)
        coordinator.animate(alongsideTransition: nil) { [weak self] context in
            if !context.isCancelled {
                self?.isFullScreenActive = false
            }
        }
    }
}

/// A small live picture of the playing video with no controls (the lyrics header uses it so it's clear the video is
/// still there and can be tapped to go back to it).
struct MiniPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeCoordinator() -> BackgroundVideoDetacher { BackgroundVideoDetacher() }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        view.playerLayer.videoGravity = .resizeAspectFill
        if !context.coordinator.isDetached {
            view.playerLayer.player = player
        }
        context.coordinator.attach(
            detach: { [weak view] in view?.playerLayer.player = nil },
            reattach: { [weak view] in view?.playerLayer.player = player }
        )
        return view
    }

    func updateUIView(_ uiView: LayerView, context: Context) {
        context.coordinator.attach(
            detach: { [weak uiView] in uiView?.playerLayer.player = nil },
            reattach: { [weak uiView] in uiView?.playerLayer.player = player }
        )
        if uiView.playerLayer.player !== player, !context.coordinator.isDetached {
            uiView.playerLayer.player = player
        }
    }

    static func dismantleUIView(_ uiView: LayerView, coordinator: BackgroundVideoDetacher) {
        uiView.playerLayer.player = nil
    }
}

struct FFmpegVideoPlayerView: UIViewRepresentable {
    let renderView: UIView?

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        container.clipsToBounds = true
        attachRenderView(renderView, to: container)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        attachRenderView(renderView, to: uiView)
    }

    private func attachRenderView(_ target: UIView?, to container: UIView) {
        guard let target else {
            container.subviews.forEach { $0.removeFromSuperview() }
            return
        }
        if target.superview !== container {
            container.subviews.forEach { $0.removeFromSuperview() }
            target.translatesAutoresizingMaskIntoConstraints = false
            target.contentMode = .scaleAspectFit
            container.addSubview(target)
            NSLayoutConstraint.activate([
                target.topAnchor.constraint(equalTo: container.topAnchor),
                target.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                target.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                target.trailingAnchor.constraint(equalTo: container.trailingAnchor)
            ])
        }
    }
}

struct AirPlayRoutePickerView: UIViewRepresentable {
    var prioritizesVideoDevices: Bool = false

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = prioritizesVideoDevices
        view.tintColor = UIColor.label
        view.activeTintColor = UIColor(Color.accentColor)
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.prioritizesVideoDevices = prioritizesVideoDevices
    }
}

struct MediaArtworkView: View {
    @Environment(AppSettings.self) private var settings
    let item: MediaItem
    let image: UIImage?
    var cornerRadius: CGFloat = 12
    var iconSize: CGFloat = 22

    private func shouldRequestThumbnail(for path: String) -> Bool {
        path.hasPrefix(MediaManager.queuedRemotePathPrefix) || !path.hasPrefix("__remote__/")
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else if settings.useCustomAppIcon, let customIcon = settings.customAppIconImage {
                Image(uiImage: customIcon)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: item.isVideo
                            ? [Color.indigo.opacity(0.85), Color.purple.opacity(0.85)]
                            : [Color.accentColor.opacity(0.85), Color.cyan.opacity(0.75)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: item.isVideo ? "film.fill" : "music.note")
                        .font(.system(size: iconSize, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .onAppear {
            if image == nil && shouldRequestThumbnail(for: item.relativePath) {
                MediaManager.shared.ensureThumbnailLoaded(for: item)
            }
        }
        .onChange(of: item.relativePath) { _, newPath in
            if image == nil && shouldRequestThumbnail(for: newPath) {
                MediaManager.shared.ensureThumbnailLoaded(for: item)
            }
        }
        .onChange(of: image == nil) { _, isMissing in
            if isMissing && shouldRequestThumbnail(for: item.relativePath) {
                MediaManager.shared.ensureThumbnailLoaded(for: item)
            }
        }
    }
}

struct EditTrackInfoSheet: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(\.dismiss) private var dismiss

    let item: MediaItem

    @State private var titleText: String
    @State private var artistText: String
    @State private var albumText: String
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var pickedCover: UIImage?
    @State private var removeCustomCover = false
    @State private var showVerifySheet = false

    init(item: MediaItem) {
        self.item = item
        self._titleText = State(initialValue: item.metadataTitle ?? item.name)
        self._artistText = State(initialValue: item.artist ?? "")
        self._albumText = State(initialValue: item.album ?? "")
    }

    private var previewImage: UIImage? {
        if removeCustomCover { return nil }
        return pickedCover ?? mediaManager.thumbnails[item.relativePath]
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Cover Art") {
                    HStack(spacing: 16) {
                        MediaArtworkView(
                            item: item,
                            image: previewImage,
                            cornerRadius: 14,
                            iconSize: 28
                        )
                        .frame(width: 84, height: 84)

                        VStack(alignment: .leading, spacing: 8) {
                            PhotosPicker(selection: $selectedPhoto, matching: .images) {
                                Label("Change Cover", systemImage: "photo")
                            }
                            .buttonStyle(.bordered)

                            if previewImage != nil {
                                Button(role: .destructive) {
                                    pickedCover = nil
                                    removeCustomCover = true
                                } label: {
                                    Text("Reset Cover")
                                        .font(.caption)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("Track Info") {
                    TextField("Title", text: $titleText)
                    TextField("Artist", text: $artistText)
                    TextField("Album", text: $albumText)

                    Button {
                        showVerifySheet = true
                    } label: {
                        Label("Auto-Verify via Lyrics & Catalog", systemImage: "checkmark.seal")
                            .font(.subheadline.weight(.semibold))
                    }
                }
            }
            .navigationTitle("Edit Info")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showVerifySheet) {
                VerifyTrackArtistSheet(item: item) { confirmedArtist, confirmedTitle in
                    artistText = confirmedArtist
                    titleText = confirmedTitle
                    if pickedCover != nil || removeCustomCover || !albumText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        mediaManager.updateTrackInfo(
                            for: item,
                            title: confirmedTitle,
                            artist: confirmedArtist,
                            album: albumText,
                            coverImage: pickedCover,
                            removeCustomCover: removeCustomCover
                        )
                    }
                    dismiss()
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        mediaManager.updateTrackInfo(
                            for: item,
                            title: titleText,
                            artist: artistText,
                            album: albumText,
                            coverImage: pickedCover,
                            removeCustomCover: removeCustomCover
                        )
                        dismiss()
                    }
                }
            }
            .onChange(of: selectedPhoto) { _, newValue in
                guard let newValue else { return }
                Task {
                    if let data = try? await newValue.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        await MainActor.run {
                            pickedCover = image
                            removeCustomCover = false
                        }
                    }
                }
            }
        }
    }
}

struct AppThemeBackgroundView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        if settings.hasCustomBackground {
            GeometryReader { proxy in
                ZStack {
                    if settings.useCustomBackgroundColor {
                        settings.customBackgroundColor
                    } else {
                        Color(.systemBackground)
                    }

                    if let bgImage = settings.customBackgroundImage {
                        Image(uiImage: bgImage)
                            .resizable()
                            .scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .clipped()
                            .blur(radius: settings.backgroundBlurEnabled ? 10 : 0)

                        if settings.useCustomBackgroundColor {
                            settings.customBackgroundColor
                                .opacity(settings.backgroundDimOpacity)
                        } else if settings.backgroundDimOpacity > 0 {
                            Color.black
                                .opacity(settings.backgroundDimOpacity)
                        }
                    }
                }
            }
            .ignoresSafeArea()
        }
    }
}

struct CustomTextStyleModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings

    func body(content: Content) -> some View {
        if settings.hasCustomTextColor {
            let color = settings.customTextColor
            content
                .foregroundStyle(color, color.opacity(0.76), color.opacity(0.52))
        } else {
            content
        }
    }
}

struct AppThemeContainerModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(settings.hasCustomBackground ? .hidden : .automatic)
            .background {
                AppThemeBackgroundView()
            }
            .modifier(CustomTextStyleModifier())
    }
}

struct ActionFeedbackHUDView: View {
    let message: String

    private var parsed: (icon: String, title: String, subtitle: String?) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        let icon: String
        if lower.hasPrefix("playing next") || lower.contains("to play next") {
            icon = "text.line.first.and.arrowtriangle.forward"
        } else if lower.hasPrefix("added to queue") || lower.contains("to queue") || lower.hasPrefix("queued") {
            icon = "text.append"
        } else if lower.contains("removed from favorites") {
            icon = "heart.slash.fill"
        } else if lower.contains("favorite") {
            icon = "heart.fill"
        } else if lower.hasPrefix("added to \"") || lower.hasPrefix("already in \"") {
            icon = "text.badge.checkmark"
        } else if lower.hasPrefix("removed from \"") {
            icon = "minus.circle.fill"
        } else if lower.hasPrefix("saving offline") || lower.hasPrefix("saved offline") || lower.hasPrefix("saved ") {
            icon = "arrow.down.circle.fill"
        } else if lower.hasPrefix("deleted") || lower.hasPrefix("removed ") {
            icon = "trash.fill"
        } else if lower.hasPrefix("sent ") {
            icon = "paperplane.fill"
        } else if lower.contains("sleep timer") {
            icon = "moon.zzz.fill"
        } else if lower.contains("repeat") {
            icon = "repeat"
        } else {
            icon = "checkmark.circle.fill"
        }

        if let colonRange = trimmed.range(of: ": ") {
            let head = String(trimmed[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = String(trimmed[colonRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty, !tail.isEmpty {
                return (icon, head, tail)
            }
        }
        return (icon, trimmed, nil)
    }

    var body: some View {
        let info = parsed
        VStack(spacing: 8) {
            Image(systemName: info.icon)
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(.primary)
                .symbolRenderingMode(.hierarchical)

            Text(info.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .lineLimit(2)

            if let subtitle = info.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .frame(minWidth: 156, maxWidth: 250)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
    }
}

struct ActionFeedbackHUDModifier: ViewModifier {
    @Environment(MediaManager.self) private var mediaManager

    func body(content: Content) -> some View {
        content
            .overlay {
                if let status = mediaManager.statusMessage, !status.isEmpty {
                    ActionFeedbackHUDView(message: status)
                        .id(mediaManager.statusMessageNonce)
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                        .allowsHitTesting(false)
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.82), value: mediaManager.statusMessage)
            .animation(.spring(response: 0.28, dampingFraction: 0.82), value: mediaManager.statusMessageNonce)
    }
}

struct MiniPlayerInsetModifier: ViewModifier {
    @Environment(MediaManager.self) private var mediaManager
    @Binding var showPlayerSheet: Bool
    @State private var showQueueSheet = false

    func body(content: Content) -> some View {
        content
            .modifier(AppThemeContainerModifier())
            .safeAreaInset(edge: .bottom) {
                MiniPlayerBar(
                    onExpand: {
                        UIApplication.shared.dismissKeyboard()
                        showPlayerSheet = true
                    },
                    onQueueTap: {
                        UIApplication.shared.dismissKeyboard()
                        showQueueSheet = true
                    }
                )
            }
            .sheet(isPresented: $showQueueSheet) {
                UserQueueSheetView()
            }
    }
}

extension View {
    func actionFeedbackHUD() -> some View {
        modifier(ActionFeedbackHUDModifier())
    }

    func miniPlayerInset(showPlayerSheet: Binding<Bool>) -> some View {
        modifier(MiniPlayerInsetModifier(showPlayerSheet: showPlayerSheet))
    }

    func applyAppTheme() -> some View {
        modifier(AppThemeContainerModifier())
    }

    func applyCustomTextStyle() -> some View {
        modifier(CustomTextStyleModifier())
    }
}

extension UIApplication {
    func dismissKeyboard() {
        sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
