import AVKit
import SwiftUI

private struct IdentifiableUUID: Identifiable {
    let id: UUID
}

private enum NowPlayingDisplayMode {
    case player
    case lyrics
    case messages
    case queue
    case driving
}

struct NowPlayingView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(SleepTimerManager.self) private var sleepTimer
    @Environment(WebMediaDownloader.self) private var downloader
    @Environment(SyncedLyricsService.self) private var lyricsService
    @State private var songIDService = SongIdentificationService.shared
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(\.dismiss) private var dismiss

    @State private var displayMode: NowPlayingDisplayMode = .player
    @State private var showCustomSleepAlert = false
    @State private var customSleepMinutes = ""
    @State private var showEqualizerSheet = false
    @State private var showQueueSheet = false
    @State private var showAddToQueuePicker = false
    @State private var queueEditMode: EditMode = .inactive
    @State private var discoverQueue = DiscoverQueueService.shared
    @State private var showFullscreenFFmpegVideo = false
    @State private var editingInfoItem: MediaItem?
    @State private var verifyArtistItem: MediaItem?
    @State private var selectedArtistProfileName: String?
    @State private var lyricsTarget: GeniusLyricsTarget?
    @State private var collabSendTarget: CollabSongNoteTarget?
    @State private var collabAddSongsGroupID: IdentifiableUUID?
    @State private var showNewPlaylistAlert = false
    @State private var newPlaylistName = ""
    @State private var partyService = PartyQueueService.shared
    @State private var showJamSheet = false

    private let speedOptions: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    private let sleepPresets = [5, 10, 15, 30, 45, 60]

    var body: some View {
        NavigationStack {
            Group {
                if let item = mediaManager.currentItem {
                    if displayMode == .player {
                        GeometryReader { proxy in
                            let availableHeight = proxy.size.height
                            let isCompactHeight = availableHeight < 700
                            let artworkSize = min(
                                max(210, min(260, availableHeight * 0.34)),
                                max(210, proxy.size.width - 72)
                            )
                            let videoHeight: CGFloat = isCompactHeight ? 210 : 240

                            ScrollView {
                                VStack(spacing: isCompactHeight ? 14 : 20) {
                                    if item.isVideo {
                                        videoPlayerSection(height: videoHeight)
                                    } else {
                                        audioArtworkSection(item: item, size: artworkSize, isCompactHeight: isCompactHeight)
                                    }

                                    titleAndMetadata(item: item)

                                    if sleepTimer.isActive {
                                        activeSleepTimerBadge
                                    }

                                    if mediaManager.convertingItemID == item.id {
                                        conversionBanner
                                    }

                                    if !item.isVideo || mediaManager.isUsingFFmpegBackend {
                                        scrubberSection
                                    }

                                    transportControls(item: item, isCompactHeight: isCompactHeight)

                                    appleMusicBottomDock(item: item, darkGlass: false)

                                    secondaryActions(item: item)
                                }
                                .padding(.horizontal, 20)
                                .padding(.vertical, isCompactHeight ? 8 : 14)
                            }
                            .applyAppTheme()
                        }
                    } else if displayMode == .driving {
                        drivingModeView(item: item)
                    } else {
                        appleMusicFocusedModeView(item: item)
                    }
                } else {
                    ContentUnavailableView(
                        "Nothing Playing",
                        systemImage: "play.slash",
                        description: Text("Select an audio or video file from your library.")
                    )
                    .applyAppTheme()
                }
            }
            .onChange(of: mediaManager.currentItem?.relativePath) { _, _ in
                if let current = mediaManager.currentItem {
                    lyricsService.loadLyricsIfNeeded(for: current)
                }
            }
            .onChange(of: songIDService.completedRevision) { _, _ in
                guard let current = mediaManager.currentItem,
                      songIDService.lastCompletedRelativePath == current.relativePath else {
                    return
                }
                let expectedKey = lyricsService.cacheKey(for: current)
                if lyricsService.currentLyrics?.cacheKey != expectedKey,
                   lyricsService.currentLoadingKey != expectedKey {
                    lyricsService.loadLyricsIfNeeded(for: current, forceReload: false)
                }
            }
            .onChange(of: displayMode) { _, newMode in
                if newMode != .queue && queueEditMode != .inactive {
                    queueEditMode = .inactive
                }
            }
            .onChange(of: discoverQueue.isPlayingFromDiscoverQueue) { _, isDiscover in
                if isDiscover && queueEditMode != .inactive {
                    queueEditMode = .inactive
                }
            }
            .onChange(of: mediaManager.upNextPaths.isEmpty) { _, isEmpty in
                if isEmpty && queueEditMode != .inactive {
                    queueEditMode = .inactive
                }
            }
            .onAppear {
                UIApplication.shared.dismissKeyboard()
                mediaManager.ensureAutoPlayWhenPlayerOpens()
                if let current = mediaManager.currentItem {
                    lyricsService.loadLyricsIfNeeded(for: current)
                }
            }
            .onDisappear {
                UIApplication.shared.dismissKeyboard()
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(displayMode == .player ? .visible : .hidden, for: .navigationBar)
            .alert("New Playlist", isPresented: $showNewPlaylistAlert) {
                TextField("Playlist name", text: $newPlaylistName)
                Button("Cancel", role: .cancel) {
                    newPlaylistName = ""
                }
                Button("Create & Add") {
                    if let current = mediaManager.currentItem, !current.relativePath.hasPrefix("__remote__/") {
                        mediaManager.createPlaylist(name: newPlaylistName, initialPaths: [current.relativePath])
                    }
                    newPlaylistName = ""
                }
            } message: {
                Text("Enter a name for your new offline playlist.")
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.down.circle.fill")
                            .font(.title3)
                            .symbolRenderingMode(.hierarchical)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Dismiss Player")
                }

                ToolbarItem(placement: .principal) {
                    Text(mediaManager.currentItem?.isVideo == true ? "Video Player" : "Now Playing")
                        .font(.subheadline.weight(.semibold))
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    if mediaManager.currentItem != nil {
                        Button {
                            AppHaptics.selection()
                            withAnimation(.easeOut(duration: 0.18)) {
                                displayMode = .driving
                            }
                        } label: {
                            Image(systemName: "car.fill")
                                .foregroundStyle(.primary)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Driving & Gym Mode")
                    }

                    sleepTimerMenu
                }
            }
            .sheet(isPresented: $showEqualizerSheet) {
                EqualizerView()
            }
            .sheet(isPresented: $showJamSheet) {
                JamSessionSheet(showPlayerSheet: Binding(
                    get: { false },
                    set: { if $0 { showJamSheet = false } }
                ))
            }
            .sheet(isPresented: $showQueueSheet) {
                UserQueueSheetView(onOpenPlayer: {
                    showQueueSheet = false
                })
            }
            .sheet(isPresented: $showAddToQueuePicker) {
                QueueSongPickerSheet()
            }
            .sheet(item: $editingInfoItem) { item in
                EditTrackInfoSheet(item: item)
            }
            .sheet(item: $verifyArtistItem) { item in
                VerifyTrackArtistSheet(item: item)
            }
            .sheet(isPresented: Binding(
                get: { selectedArtistProfileName != nil },
                set: { if !$0 { selectedArtistProfileName = nil } }
            )) {
                if let name = selectedArtistProfileName {
                    NavigationStack {
                        ArtistProfileView(
                            artistName: name,
                            showPlayerSheet: Binding(
                                get: { false },
                                set: { if $0 { selectedArtistProfileName = nil } }
                            )
                        )
                            .toolbar {
                                ToolbarItem(placement: .topBarLeading) {
                                    Button("Done") { selectedArtistProfileName = nil }
                                }
                            }
                    }
                    .actionFeedbackHUD()
                }
            }
            .sheet(item: $lyricsTarget) { target in
                GeniusLyricsSheetView(target: target)
            }
            .sheet(item: $collabSendTarget) { target in
                CollabSongNoteComposerSheet(target: target)
            }
            .sheet(item: $collabAddSongsGroupID) { selection in
                GroupAddSongsSheet(groupID: selection.id)
            }
            .fullScreenCover(isPresented: $showFullscreenFFmpegVideo) {
                ZStack(alignment: .topTrailing) {
                    Color.black.ignoresSafeArea()
                    FFmpegVideoPlayerView(renderView: mediaManager.ffmpegPlayer?.view)
                        .ignoresSafeArea()
                    Button {
                        showFullscreenFFmpegVideo = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title)
                            .foregroundStyle(.white.opacity(0.85))
                            .padding()
                    }
                }
            }
            .alert("Custom Sleep Timer", isPresented: $showCustomSleepAlert) {
                TextField("Minutes (e.g. 20)", text: $customSleepMinutes)
                    .keyboardType(.numberPad)
                Button("Cancel", role: .cancel) {
                    customSleepMinutes = ""
                }
                Button("Start") {
                    let trimmed = customSleepMinutes.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let mins = Int(trimmed), mins > 0 {
                        startSleepTimer(minutes: mins)
                    }
                    customSleepMinutes = ""
                }
            } message: {
                Text("Pause playback automatically after how many minutes?")
            }
            .alert(
                "Notice",
                isPresented: Binding(
                    get: { mediaManager.errorMessage != nil },
                    set: { if !$0 { mediaManager.errorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) {
                    mediaManager.errorMessage = nil
                }
            } message: {
                Text(mediaManager.errorMessage ?? "")
            }
            .onChange(of: mediaManager.currentItem?.relativePath) { _, newPath in
                if newPath == nil {
                    displayMode = .player
                    showFullscreenFFmpegVideo = false
                } else if !mediaManager.isUsingFFmpegBackend {
                    showFullscreenFFmpegVideo = false
                }
            }
        }
        .actionFeedbackHUD()
        .presentationDragIndicator(.visible)
    }

    private var sleepTimerMenu: some View {
        Menu {
            ForEach(sleepPresets, id: \.self) { minutes in
                Button {
                    startSleepTimer(minutes: minutes)
                } label: {
                    Label("\(minutes) minutes", systemImage: "moon")
                }
            }

            Button {
                customSleepMinutes = ""
                showCustomSleepAlert = true
            } label: {
                Label("Custom...", systemImage: "slider.horizontal.3")
            }

            if sleepTimer.isActive {
                Divider()
                Button(role: .destructive) {
                    sleepTimer.cancelTimer()
                } label: {
                    Label("Turn Off Timer (\(sleepTimer.formattedRemaining))", systemImage: "xmark.circle")
                }
            }
        } label: {
            Image(systemName: sleepTimer.isActive ? "moon.zzz.fill" : "moon.zzz")
                .foregroundStyle(sleepTimer.isActive ? Color.accentColor : .primary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Sleep Timer")
    }

    private var activeSleepTimerBadge: some View {
        HStack(spacing: 8) {
            Image(systemName: "moon.zzz.fill")
                .foregroundStyle(Color.accentColor)
            Text("Sleep timer: \(sleepTimer.formattedRemaining)")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
            Button {
                sleepTimer.cancelTimer()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.14), in: Capsule())
    }

    private func startSleepTimer(minutes: Int) {
        sleepTimer.startTimer(minutes: minutes) {
            mediaManager.pause()
            mediaManager.statusMessage = "Sleep timer paused playback"
        }
        mediaManager.statusMessage = "Sleep timer set for \(minutes)m"
    }

    @ViewBuilder
    private func videoPlayerSection(height: CGFloat) -> some View {
        if mediaManager.isUsingFFmpegBackend {
            ZStack(alignment: .bottomTrailing) {
                FFmpegVideoPlayerView(renderView: showFullscreenFFmpegVideo ? nil : mediaManager.ffmpegPlayer?.view)
                    .frame(height: height)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.2), radius: 14, y: 6)

                HStack(spacing: 8) {
                    if let pip = mediaManager.ffmpegPlayer?.pipController,
                       AVPictureInPictureController.isPictureInPictureSupported() {
                        Button {
                            if pip.isPictureInPictureActive {
                                pip.stopPictureInPicture()
                            } else {
                                pip.startPictureInPicture()
                            }
                        } label: {
                            Image(systemName: "pip.enter")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(8)
                                .background(.black.opacity(0.55), in: Circle())
                        }
                    }

                    Button {
                        showFullscreenFFmpegVideo = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(8)
                            .background(.black.opacity(0.55), in: Circle())
                    }
                }
                .padding(10)
            }
        } else if let player = mediaManager.player {
            PiPVideoPlayer(player: player)
                .frame(height: height)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: .black.opacity(0.2), radius: 14, y: 6)
        } else {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemBackground))
                .frame(height: height)
        }
    }

    private func audioArtworkSection(item: MediaItem, size: CGFloat, isCompactHeight: Bool) -> some View {
        MediaArtworkView(
            item: item,
            cornerRadius: 24,
            iconSize: isCompactHeight ? 60 : 72
        )
        .frame(width: size, height: size)
        .scaleEffect(mediaManager.isPlaying ? 1.0 : 0.94)
        .shadow(color: .black.opacity(mediaManager.isPlaying ? 0.25 : 0.12), radius: 20, y: 10)
        .animation(.spring(response: 0.35, dampingFraction: 0.75), value: mediaManager.isPlaying)
        .padding(.top, isCompactHeight ? 2 : 6)
    }

    private func titleAndMetadata(item: MediaItem) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Text(item.displayTitle)
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)

                Button {
                    mediaManager.toggleFavorite(item)
                } label: {
                    Image(systemName: mediaManager.isFavorite(item) ? "heart.fill" : "heart")
                        .font(.title3)
                        .foregroundStyle(mediaManager.isFavorite(item) ? .pink : .secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mediaManager.isFavorite(item) ? "Remove Favorite" : "Favorite")
            }

            if let tags = item.releaseTags, !tags.isEmpty {
                HStack(spacing: 6) {
                    ForEach(tags, id: \.self) { tag in
                        Text(tag)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            if !item.relativePath.hasPrefix("__remote__/") {
                let verified = mediaManager.isArtistVerified(for: item)
                let artistLabel = item.displayArtist
                HStack(spacing: 2) {
                    Button {
                        if artistLabel.lowercased() != "unknown artist" && !artistLabel.isEmpty {
                            selectedArtistProfileName = artistLabel
                        } else {
                            verifyArtistItem = item
                        }
                    } label: {
                        Text(artistLabel)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        verifyArtistItem = item
                    } label: {
                        Image(systemName: verified ? "checkmark.seal.fill" : "checkmark.seal")
                            .font(.subheadline)
                            .foregroundStyle(verified ? .green : .orange)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(verified ? "Verified Artist" : "Verify Artist")
                }
            } else {
                let artistLabel = item.displayArtist
                Button {
                    if artistLabel.lowercased() != "unknown artist" && !artistLabel.isEmpty {
                        selectedArtistProfileName = artistLabel
                    }
                } label: {
                    Text(artistLabel)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if let uploader = item.uploaderName, !uploader.isEmpty {
                Text(uploader)
                    .font(.caption2)
                    .foregroundStyle(.secondary.opacity(0.85))
                    .lineLimit(1)
            }

            if let album = item.album, !album.isEmpty {
                Text(album)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary.opacity(0.85))
                    .lineLimit(1)
            }

            HStack(spacing: 8) {
                Text(item.isHLS ? "HLS" : item.fileExtension.uppercased())
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))

                if !item.relativePath.hasPrefix("__remote__/") && item.fileSize > 0 {
                    Text(item.formattedFileSize)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                if mediaManager.duration > 0 {
                    Text("• \(MediaTimeFormatter.format(mediaManager.duration))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
    }

    private var conversionBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(mediaManager.conversionLabel, systemImage: mediaManager.conversionLabel.contains("Audio") ? "music.note" : "film.stack")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text("\(Int(mediaManager.conversionProgress * 100))%")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: mediaManager.conversionProgress)
                .progressViewStyle(.linear)
        }
        .padding(12)
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var scrubberSection: some View {
        TrackProgressSliderView(
            tintColor: .accentColor,
            labelFont: .caption.monospacedDigit(),
            labelColor: .secondary
        )
    }

    private func transportControls(item: MediaItem, isCompactHeight: Bool) -> some View {
        VStack(spacing: isCompactHeight ? 12 : 18) {
            HStack(spacing: 0) {
                Button {
                    mediaManager.isShuffleEnabled.toggle()
                } label: {
                    Image(systemName: "shuffle")
                        .font(.title3)
                        .foregroundStyle(mediaManager.isShuffleEnabled ? Color.accentColor : .secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mediaManager.isShuffleEnabled ? "Shuffle On" : "Shuffle Off")

                Spacer(minLength: 4)

                Button {
                    mediaManager.playPrevious()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.title2)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Previous Track")

                Spacer(minLength: 4)

                Button {
                    mediaManager.togglePlayPause()
                } label: {
                    Image(systemName: mediaManager.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: isCompactHeight ? 62 : 68))
                        .foregroundStyle(Color.accentColor)
                        .frame(minWidth: 64, minHeight: 64)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mediaManager.isPlaying ? "Pause" : "Play")

                Spacer(minLength: 4)

                Button {
                    mediaManager.playNext()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.title2)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next Track")

                Spacer(minLength: 4)

                Button {
                    mediaManager.cycleRepeatMode()
                } label: {
                    Image(systemName: mediaManager.repeatMode.systemImage)
                        .font(.title3)
                        .foregroundStyle(mediaManager.repeatMode == .off ? .secondary : Color.accentColor)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mediaManager.repeatMode.label)
            }
            .foregroundStyle(.primary)

            HStack(spacing: 12) {
                Button {
                    mediaManager.skip(by: -30)
                } label: {
                    Label("30s", systemImage: "gobackward.30")
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 40)
                        .padding(.horizontal, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 2)

                Menu {
                    ForEach(speedOptions, id: \.self) { rate in
                        Button {
                            mediaManager.setPlaybackRate(rate)
                        } label: {
                            HStack {
                                Text(rate == 1.0 ? "1x (Normal)" : "\(rate.formatted())x")
                                if abs(mediaManager.playbackRate - rate) < 0.01 {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Text("\(mediaManager.playbackRate.formatted())x")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.secondary.opacity(0.15)))
                        .frame(minHeight: 40)
                        .contentShape(Capsule())
                }

                Spacer(minLength: 2)

                Button {
                    showEqualizerSheet = true
                } label: {
                    Label("EQ", systemImage: "slider.vertical.3")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            Capsule()
                                .fill(mediaManager.equalizerPlayer.isEnabled && mediaManager.equalizerPlayer.selectedPreset != .flat
                                      ? Color.accentColor.opacity(0.18)
                                      : Color.secondary.opacity(0.15))
                        )
                        .foregroundStyle(mediaManager.equalizerPlayer.isEnabled && mediaManager.equalizerPlayer.selectedPreset != .flat
                                         ? Color.accentColor
                                         : .primary)
                        .frame(minHeight: 40)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 2)

                Button {
                    mediaManager.skip(by: 30)
                } label: {
                    Label("30s", systemImage: "goforward.30")
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 40)
                        .padding(.horizontal, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .foregroundStyle(.primary)
        }
    }

    private func secondaryActions(item: MediaItem) -> some View {
        let isRemote = item.relativePath.hasPrefix("__remote__/")
        return VStack(spacing: 10) {
            Button {
                showAddToQueuePicker = true
            } label: {
                Label("Add to Queue", systemImage: "text.badge.plus")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if isRemote {
                Button {
                    mediaManager.saveCurrentRemoteStreamOffline(using: downloader)
                } label: {
                    Label("Cache Stream Offline to Files", systemImage: "arrow.down.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .foregroundStyle(Color.accentColor)
                }
            }

            if item.isVideo {
                HStack(spacing: 10) {
                    Button {
                        Task {
                            await mediaManager.saveVideoScreenshot(from: item, at: mediaManager.currentTime)
                        }
                    } label: {
                        Label("Screenshot", systemImage: "camera.viewfinder")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    if !item.isHLS && !isRemote {
                        Button {
                            Task {
                                await mediaManager.extractAudioToM4A(item: item)
                            }
                        } label: {
                            Label("Extract Audio", systemImage: "music.note")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .disabled(mediaManager.convertingItemID != nil)
                    }
                }
            }

            if !isRemote {
                HStack(spacing: 10) {
                    Button {
                        editingInfoItem = item
                    } label: {
                        Label("Edit Info", systemImage: "pencil.and.outline")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    if item.isVideo && !item.isHLS && item.fileExtension.lowercased() != "mp4" {
                        Button {
                            Task {
                                await mediaManager.convertToMP4(item: item)
                            }
                        } label: {
                            Label("To MP4", systemImage: "film.stack")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .disabled(mediaManager.convertingItemID != nil)
                    }

                    if !item.isHLS {
                        ShareLink(item: item.fileURL) {
                            Label("Share", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }

                Menu {
                    Button {
                        newPlaylistName = ""
                        showNewPlaylistAlert = true
                    } label: {
                        Label("New Playlist...", systemImage: "plus")
                    }

                    if !mediaManager.playlists.isEmpty {
                        Divider()
                        ForEach(mediaManager.playlists) { playlist in
                            let isInPlaylist = mediaManager.playlistContains(item, in: playlist)
                            Button {
                                if isInPlaylist {
                                    mediaManager.remove(item, from: playlist)
                                } else {
                                    mediaManager.add(item, to: playlist)
                                }
                            } label: {
                                Label(
                                    playlist.name,
                                    systemImage: isInPlaylist ? "checkmark" : "plus"
                                )
                            }
                        }
                    }

                    if !GroupPlaylistService.shared.groups.isEmpty {
                        Divider()
                        ForEach(GroupPlaylistService.shared.groups) { group in
                            Button {
                                collabSendTarget = CollabSongNoteTarget(
                                    groupID: group.id,
                                    songTitle: item.displayTitle,
                                    songArtist: item.artist ?? "",
                                    localItem: item,
                                    youtubeVideoID: MediaManager.shared.sourceVideoID(for: item),
                                    durationSeconds: item.durationSeconds
                                )
                            } label: {
                                Label("Send to Group: \(group.name)", systemImage: "person.2.wave.2")
                            }
                        }
                    }

                    let activeParties = PartyQueueService.shared.parties.filter { $0.isEnded != true }
                    if !activeParties.isEmpty {
                        Divider()
                        ForEach(activeParties) { party in
                            Button {
                                PartyQueueService.shared.queueLocalItem(item, to: party.id)
                            } label: {
                                Label("Queue in Party: \(party.name)", systemImage: "radio")
                            }
                        }
                    }
                } label: {
                    Label("Add to Playlist", systemImage: "text.badge.plus")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
        .foregroundStyle(.primary)
        .padding(.top, 4)
    }

    // MARK: - 1:1 Apple Music Focused Lyrics, Collab Messages & Playing Next Surface

    @ViewBuilder
    private func drivingModeView(item: MediaItem) -> some View {
        let isFavorite = mediaManager.isFavorite(item)
        return ZStack {
            TrackLivingBackground(
                relativePath: item.relativePath,
                isPlaying: mediaManager.isPlaying
            )
            Color.black.opacity(0.42).ignoresSafeArea()

            VStack(spacing: 24) {
                HStack {
                    Label("Driving & Gym Mode", systemImage: "car.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())

                    Spacer()

                    Button {
                        AppHaptics.selection()
                        withAnimation(.easeOut(duration: 0.18)) {
                            displayMode = .player
                        }
                    } label: {
                        Label("Exit", systemImage: "xmark")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .frame(minHeight: 44)
                            .background(.white.opacity(0.22), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 8)

                VStack(spacing: 10) {
                    Text(item.displayTitle)
                        .font(.system(size: 32, weight: .heavy))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)

                    if let artist = item.artist, !artist.isEmpty {
                        Text(artist)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.78))
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 12)

                Spacer(minLength: 8)

                HStack(spacing: 26) {
                    Button {
                        AppHaptics.light()
                        mediaManager.playPrevious()
                    } label: {
                        Image(systemName: "backward.fill")
                            .font(.system(size: 36, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 86, height: 86)
                            .background(.white.opacity(0.18), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Previous Track")

                    Button {
                        AppHaptics.light()
                        mediaManager.togglePlayPause()
                    } label: {
                        Image(systemName: mediaManager.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 48, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 116, height: 116)
                            .background(.white, in: Circle())
                            .shadow(color: .black.opacity(0.28), radius: 14, y: 4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(mediaManager.isPlaying ? "Pause" : "Play")

                    Button {
                        AppHaptics.light()
                        mediaManager.playNext()
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 36, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 86, height: 86)
                            .background(.white.opacity(0.18), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Next Track")
                }

                Spacer(minLength: 8)

                HStack(spacing: 14) {
                    Button {
                        AppHaptics.light()
                        mediaManager.toggleFavorite(item)
                    } label: {
                        Label(isFavorite ? "Liked" : "Like", systemImage: isFavorite ? "heart.fill" : "heart")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(isFavorite ? .pink : .white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 18)
                            .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        AppHaptics.selection()
                        withAnimation(.easeOut(duration: 0.15)) {
                            displayMode = .queue
                        }
                    } label: {
                        Label("Queue", systemImage: "list.bullet")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 18)
                            .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 16)
            .padding(.bottom, 26)
        }
        .preferredColorScheme(.dark)
    }

    private func appleMusicFocusedModeView(item: MediaItem) -> some View {
        ZStack {
            TrackLivingBackground(
                relativePath: item.relativePath,
                isPlaying: mediaManager.isPlaying
            )

            VStack(spacing: 0) {
                compactAppleMusicHeader(item: item)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 8)

                switch displayMode {
                case .lyrics:
                    AppleMusicLyricsView(
                        item: item,
                        onOpenGeniusWeb: { t, a in
                            lyricsTarget = GeniusLyricsTarget(rawTitle: t, rawArtist: a)
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .messages:
                    CollabMessagesView(
                        isEmbeddedDarkGlass: true,
                        onAddSongRequested: { groupID in
                            collabAddSongsGroupID = IdentifiableUUID(id: groupID)
                        },
                        onDismissParentForVideo: {
                            withAnimation(.easeOut(duration: 0.15)) {
                                displayMode = .player
                            }
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .queue:
                    UserQueueContentView(
                        isEmbeddedDarkGlass: true,
                        onAddSongs: { showAddToQueuePicker = true },
                        onOpenPlayer: {
                            withAnimation(.easeOut(duration: 0.15)) {
                                displayMode = .player
                            }
                        }
                    )
                    .environment(\.editMode, $queueEditMode)
                    .songMenuHost(openArtistPage: { selectedArtistProfileName = $0 })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .player, .driving:
                    EmptyView()
                }

                compactAppleMusicFooter(item: item)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 16)
            }
        }
        .preferredColorScheme(.dark)
    }

    /// The header picture: a small live video while a video plays (tap to go back to it), otherwise the artwork.
    @ViewBuilder
    private func compactHeaderPicture(item: MediaItem) -> some View {
        if item.isVideo, mediaManager.isUsingFFmpegBackend, let renderView = mediaManager.ffmpegPlayer?.view {
            miniVideoFrame { FFmpegVideoPlayerView(renderView: renderView) }
        } else if item.isVideo, !mediaManager.isUsingFFmpegBackend, let player = mediaManager.player {
            miniVideoFrame { MiniPlayerLayerView(player: player) }
        } else {
            MediaArtworkView(
                item: item,
                cornerRadius: 10,
                iconSize: 20
            )
            .frame(width: 50, height: 50)
        }
    }

    private func miniVideoFrame<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .allowsHitTesting(false)
            .frame(width: 89, height: 50)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(.black.opacity(0.6), in: Circle())
                    .padding(4)
            }
            .contentShape(Rectangle())
            .accessibilityLabel("Back to video")
    }

    private func compactAppleMusicHeader(item: MediaItem) -> some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    displayMode = .player
                }
            } label: {
                HStack(spacing: 12) {
                    compactHeaderPicture(item: item)
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.displayTitle)
                            .font(.headline.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        let subtitle = [Optional(item.displayArtist), item.album]
                            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                            .joined(separator: " • ")
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)

                        if let tags = item.releaseTags, !tags.isEmpty {
                            HStack(spacing: 4) {
                                ForEach(tags.prefix(3), id: \.self) { tag in
                                    Text(tag)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white.opacity(0.84))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(.white.opacity(0.16)))
                                        .lineLimit(1)
                                }
                            }
                        } else if let uploader = item.uploaderName, !uploader.isEmpty {
                            Text(uploader)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.6))
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back to Now Playing")

            HStack(spacing: 0) {
                Button {
                    mediaManager.toggleFavorite(item)
                } label: {
                    Image(systemName: mediaManager.isFavorite(item) ? "heart.circle.fill" : "heart.circle")
                        .font(.title2)
                        .foregroundStyle(mediaManager.isFavorite(item) ? .pink : .white.opacity(0.75))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mediaManager.isFavorite(item) ? "Remove Favorite" : "Favorite")

                if displayMode == .queue {
                    if !mediaManager.upNextPaths.isEmpty && !discoverQueue.isPlayingFromDiscoverQueue {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                queueEditMode = (queueEditMode == .active) ? .inactive : .active
                            }
                        } label: {
                            Text(queueEditMode == .active ? "Done" : "Edit")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.white.opacity(0.16), in: Capsule())
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    Menu {
                        Button {
                            lyricsTarget = GeniusLyricsTarget(
                                rawTitle: item.displayTitle,
                                rawArtist: item.artist ?? ""
                            )
                        } label: {
                            Label("Open on Genius Web", systemImage: "safari")
                        }

                        Button {
                            withAnimation(.easeOut(duration: 0.15)) {
                                displayMode = .player
                            }
                        } label: {
                            Label("Back to Artwork", systemImage: "photo")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white.opacity(0.78))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("More Options")
                }

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.down.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Player")
            }
        }
    }

    private func compactAppleMusicFooter(item: MediaItem) -> some View {
        VStack(spacing: 14) {
            TrackProgressSliderView(
                tintColor: .white,
                labelFont: .caption2.monospacedDigit().weight(.medium),
                labelColor: .white.opacity(0.65),
                spacing: 4
            )

            HStack(spacing: 32) {
                Button {
                    mediaManager.playPrevious()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.title2)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Previous Track")

                Button {
                    mediaManager.togglePlayPause()
                } label: {
                    Image(systemName: mediaManager.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 56))
                        .frame(minWidth: 56, minHeight: 56)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mediaManager.isPlaying ? "Pause" : "Play")

                Button {
                    mediaManager.playNext()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.title2)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next Track")
            }
            .foregroundStyle(.white)

            appleMusicBottomDock(item: item, darkGlass: true)
        }
    }

    private func appleMusicBottomDock(item: MediaItem, darkGlass: Bool) -> some View {
        let inactiveFill = darkGlass ? Color.white.opacity(0.12) : Color.secondary.opacity(0.14)
        let activeFill = darkGlass ? Color.white : Color.accentColor
        let inactiveText = darkGlass ? Color.white.opacity(0.86) : Color.primary
        let activeText = darkGlass ? Color.black : Color.white
        let messageCount = groupService.defaultMessageGroup?.messages.count ?? groupService.totalMessagesCount
        let upNextCount = mediaManager.upNextPaths.count
        let pillShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        return HStack(spacing: 6) {
            Button {
                AppHaptics.selection()
                lyricsService.loadLyricsIfNeeded(for: item)
                withAnimation(.easeOut(duration: 0.15)) {
                    displayMode = (displayMode == .lyrics) ? .player : .lyrics
                }
            } label: {
                let active = displayMode == .lyrics
                VStack(spacing: 2) {
                    Image(systemName: active ? "quote.bubble.fill" : "quote.bubble")
                        .font(.subheadline.weight(.semibold))
                    Text("Lyrics")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .foregroundStyle(active ? activeText : inactiveText)
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, minHeight: 42)
                .background(pillShape.fill(active ? activeFill : inactiveFill))
                .contentShape(pillShape)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Synced Lyrics")

            Button {
                AppHaptics.selection()
                showJamSheet = true
            } label: {
                let jamActive = partyService.activeJamSession != nil
                let listenerCount = partyService.activeJamSession?.activeParticipantsList.count ?? 0
                VStack(spacing: 2) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.subheadline.weight(.semibold))
                    Text(jamActive && listenerCount > 1 ? "Jam \(listenerCount)" : "Jam")
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .foregroundStyle(jamActive ? .white : inactiveText)
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, minHeight: 42)
                .background(pillShape.fill(jamActive ? Color.green : inactiveFill))
                .contentShape(pillShape)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Start or Open Jam")

            ZStack {
                pillShape.fill(inactiveFill)
                AirPlayRoutePickerView(
                    prioritizesVideoDevices: item.isVideo,
                    tintColor: darkGlass ? .white : .label
                )
                .frame(width: 44, height: 42)
            }
            .frame(maxWidth: .infinity, minHeight: 42)
            .accessibilityLabel("AirPlay")

            Button {
                AppHaptics.selection()
                withAnimation(.easeOut(duration: 0.15)) {
                    displayMode = (displayMode == .messages) ? .player : .messages
                }
            } label: {
                let active = displayMode == .messages
                VStack(spacing: 2) {
                    HStack(spacing: 3) {
                        Image(systemName: active ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
                            .font(.subheadline.weight(.semibold))
                        if messageCount > 0 {
                            Text("\(min(messageCount, 99))")
                                .font(.caption2.weight(.bold))
                                .monospacedDigit()
                        }
                    }
                    Text("Messages")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .foregroundStyle(active ? activeText : inactiveText)
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, minHeight: 42)
                .background(pillShape.fill(active ? activeFill : inactiveFill))
                .contentShape(pillShape)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Collab Playlist Messages")

            Button {
                AppHaptics.selection()
                withAnimation(.easeOut(duration: 0.15)) {
                    displayMode = (displayMode == .queue) ? .player : .queue
                }
            } label: {
                let active = displayMode == .queue
                VStack(spacing: 2) {
                    HStack(spacing: 3) {
                        Image(systemName: "list.bullet")
                            .font(.subheadline.weight(.semibold))
                        if upNextCount > 0 {
                            Text("\(min(upNextCount, 99))")
                                .font(.caption2.weight(.bold))
                                .monospacedDigit()
                        }
                    }
                    Text("Queue")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .foregroundStyle(active ? activeText : inactiveText)
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, minHeight: 42)
                .background(pillShape.fill(active ? activeFill : inactiveFill))
                .contentShape(pillShape)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Playing Next Queue")
        }
    }
}

private struct TrackLivingBackground: View {
    @Environment(MediaManager.self) private var mediaManager
    let relativePath: String
    let isPlaying: Bool

    var body: some View {
        AppleMusicLivingBackground(
            artwork: mediaManager.thumbnailSlot(for: relativePath).image,
            artworkKey: relativePath,
            isPlaying: isPlaying
        )
    }
}

private struct TrackProgressSliderView: View {
    @Environment(MediaManager.self) private var mediaManager

    let tintColor: Color
    let labelFont: Font
    let labelColor: Color
    var spacing: CGFloat = 6

    @State private var scrubPosition: Double = 0
    @State private var isEditingScrubber = false
    @State private var hasPendingScrubValue = false

    var body: some View {
        let hasValidDuration = mediaManager.duration > 0
        let total = max(mediaManager.duration, 1)
        let clampedLiveTime = min(max(mediaManager.currentTime, 0), total)
        let displayedTime = isEditingScrubber ? min(max(scrubPosition, 0), total) : clampedLiveTime
        let remaining = max(mediaManager.duration - displayedTime, 0)

        let sliderBinding = Binding<Double>(
            get: { displayedTime },
            set: { newValue in
                scrubPosition = min(max(newValue, 0), total)
                hasPendingScrubValue = true
            }
        )

        VStack(spacing: spacing) {
            Slider(
                value: sliderBinding,
                in: 0...total
            ) { editing in
                guard hasValidDuration else {
                    if isEditingScrubber {
                        isEditingScrubber = false
                        hasPendingScrubValue = false
                        mediaManager.cancelScrubbing()
                    }
                    return
                }
                if editing {
                    if !hasPendingScrubValue {
                        scrubPosition = clampedLiveTime
                    }
                    isEditingScrubber = true
                    mediaManager.beginScrubbing()
                } else if isEditingScrubber {
                    let target = min(max(scrubPosition, 0), total)
                    isEditingScrubber = false
                    hasPendingScrubValue = false
                    mediaManager.endScrubbing(at: target)
                }
            }
            .tint(tintColor)
            .disabled(!hasValidDuration)

            HStack {
                Text(MediaTimeFormatter.format(displayedTime))
                Spacer()
                Text("-\(MediaTimeFormatter.format(remaining))")
            }
            .font(labelFont)
            .foregroundStyle(labelColor)
        }
        .onDisappear {
            if isEditingScrubber {
                let target = min(max(scrubPosition, 0), max(mediaManager.duration, 1))
                isEditingScrubber = false
                hasPendingScrubValue = false
                mediaManager.endScrubbing(at: target)
            } else {
                hasPendingScrubValue = false
                mediaManager.cancelScrubbing()
            }
        }
        .onChange(of: mediaManager.playbackIntentGeneration) { _, _ in
            // Only reset scrubbing when a genuinely new track starts (never on same-track adoptSavedCopy!).
            if isEditingScrubber {
                isEditingScrubber = false
                mediaManager.cancelScrubbing()
            }
            hasPendingScrubValue = false
            scrubPosition = min(max(mediaManager.currentTime, 0), max(mediaManager.duration, 1))
        }
    }
}
