import SwiftUI

struct StorageManagerView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(AppSettings.self) private var settings

    var showPlayerSheet: Binding<Bool>? = nil

    @State private var localPlayerSheet = false
    @State private var breakdown = MediaManager.StorageBreakdown(
        likedCount: 0, likedBytes: 0,
        playlistProtectedCount: 0, playlistProtectedBytes: 0,
        cleanableUnlikedCount: 0, cleanableUnlikedBytes: 0,
        videoCount: 0, videoBytes: 0,
        totalBytes: 0
    )
    @State private var isShrinkingVideos = false
    @State private var shrinkProgressText: String?
    @State private var downloadedVideoCount = 0
    @State private var downloadedVideoBytes: Int64 = 0
    @State private var allShrinkableVideoCount = 0
    @State private var allShrinkableVideoBytes: Int64 = 0
    @State private var clearableDownloads: [MediaItem] = []
    @State private var clearableSongs: [MediaItem] = []
    @State private var showClearDownloadsConfirm = false
    @State private var showClearEverythingConfirm = false
    @State private var showShrinkDownloadedConfirm = false
    @State private var showShrinkAllVideosConfirm = false
    @State private var lastActionSummary: String?

    private var effectivePlayerSheet: Binding<Bool> {
        showPlayerSheet ?? $localPlayerSheet
    }

    private let ageOptions: [(label: String, days: Int)] = [
        ("7 days", 7),
        ("14 days", 14),
        ("30 days", 30),
        ("60 days", 60),
        ("Never by age", 0)
    ]

    private let capOptions: [(label: String, gb: Int)] = [
        ("1 GB", 1),
        ("2 GB", 2),
        ("5 GB", 5),
        ("10 GB", 10),
        ("Unlimited", 0)
    ]

    var body: some View {
        @Bindable var settings = settings

        Form {
            Section {
                HStack {
                    Label("Liked Songs (Protected)", systemImage: "heart.fill")
                        .foregroundStyle(.pink)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(formatBytes(breakdown.likedBytes))
                            .font(.subheadline.weight(.semibold))
                        Text("\(breakdown.likedCount) songs • Never auto-deleted")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Label("Playlist Songs (Protected)", systemImage: "music.note.list")
                        .foregroundStyle(.blue)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(formatBytes(breakdown.playlistProtectedBytes))
                            .font(.subheadline.weight(.semibold))
                        Text("\(breakdown.playlistProtectedCount) songs • Never auto-deleted")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Label("Un-liked Songs", systemImage: "sparkles")
                        .foregroundStyle(.orange)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(formatBytes(breakdown.cleanableUnlikedBytes))
                            .font(.subheadline.weight(.semibold))
                        Text("\(breakdown.cleanableUnlikedCount) songs • Not protected")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Label("Total Offline Media", systemImage: "internaldrive")
                    Spacer()
                    Text(formatBytes(breakdown.totalBytes))
                        .font(.subheadline.weight(.bold))
                }
            } header: {
                Text("Storage Breakdown")
            } footer: {
                Text("Press the Like (heart) button on any song in the player to permanently protect it from auto-cleanup. Songs in your playlists are also always protected.")
            }

            Section("Automatic Cleanup") {
                Toggle(isOn: $settings.autoCleanUnlikedEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Auto-Clean Un-liked Caches")
                        Text("Keeps Liked songs & Playlists forever; removes old un-liked Discover/browser caches automatically.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if settings.autoCleanUnlikedEnabled {
                    Picker("Remove un-liked songs older than", selection: $settings.autoCleanUnlikedAgeDays) {
                        ForEach(ageOptions, id: \.days) { opt in
                            Text(opt.label).tag(opt.days)
                        }
                    }

                    Picker("Max un-liked cache size", selection: $settings.autoCleanUnlikedMaxGB) {
                        ForEach(capOptions, id: \.gb) { opt in
                            Text(opt.label).tag(opt.gb)
                        }
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    refresh()
                    showClearDownloadsConfirm = true
                } label: {
                    HStack {
                        Label("Clear All Un-liked Caches Now", systemImage: "trash")
                        Spacer()
                        Text(formatBytes(totalBytes(clearableDownloads)))
                            .font(.caption.weight(.semibold))
                    }
                }
                .disabled(clearableDownloads.isEmpty)
                .confirmationDialog(
                    "Delete \(songCount(clearableDownloads.count)) (\(formatBytes(totalBytes(clearableDownloads))))?",
                    isPresented: $showClearDownloadsConfirm,
                    titleVisibility: .visible
                ) {
                    Button("Delete \(songCount(clearableDownloads.count))", role: .destructive) {
                        clear(clearableDownloads, includingPossibleImports: false)
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Only songs MuseJRM knows it downloaded. Liked, playlist and queued songs stay, and so does anything that might be your own import.")
                }

                if possibleImportCount > 0 {
                    Button(role: .destructive) {
                        refresh()
                        showClearEverythingConfirm = true
                    } label: {
                        HStack {
                            Label("Clear Un-liked Songs, Including Possible Imports", systemImage: "exclamationmark.triangle")
                            Spacer()
                            Text(formatBytes(totalBytes(clearableSongs)))
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .confirmationDialog(
                        "Delete \(songCount(clearableSongs.count)) (\(formatBytes(totalBytes(clearableSongs)))), including possible imports?",
                        isPresented: $showClearEverythingConfirm,
                        titleVisibility: .visible
                    ) {
                        Button("Delete \(songCount(clearableSongs.count))", role: .destructive) {
                            clear(clearableSongs, includingPossibleImports: true)
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("\(possibleImportCount) of these might be files you imported yourself. MuseJRM can't get those back. Liked, playlist and queued songs stay.")
                    }
                }

                if downloadedVideoCount > 0 || isShrinkingVideos {
                    Button {
                        refresh()
                        guard downloadedVideoCount > 0 else { return }
                        showShrinkDownloadedConfirm = true
                    } label: {
                        HStack {
                            Label(
                                isShrinkingVideos ? (shrinkProgressText ?? "Shrinking videos...") : "Shrink Downloaded Videos to Audio-Only (.m4a)",
                                systemImage: "film.stack"
                            )
                            Spacer()
                            if isShrinkingVideos {
                                ProgressView()
                            } else {
                                Text("\(downloadedVideoCount) • \(formatBytes(downloadedVideoBytes))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(isShrinkingVideos || downloadedVideoCount == 0)
                    .confirmationDialog(
                        "Shrink \(videoCount(downloadedVideoCount)) (\(formatBytes(downloadedVideoBytes))) to Audio-Only?",
                        isPresented: $showShrinkDownloadedConfirm,
                        titleVisibility: .visible
                    ) {
                        Button("Shrink \(videoCount(downloadedVideoCount)) to Audio-Only", role: .destructive) {
                            Task { await runShrinkVideos(includePersonalImports: false) }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Original video streams will be permanently converted to audio-only (.m4a) files. Your personal or imported Photos/Files videos will NOT be touched. Likes, playlists & artwork are preserved.")
                    }
                }

                if personalVideoCount > 0 {
                    Button(role: .destructive) {
                        refresh()
                        guard allShrinkableVideoCount > 0 else { return }
                        showShrinkAllVideosConfirm = true
                    } label: {
                        HStack {
                            Label("Shrink Videos, Including Personal Imports", systemImage: "exclamationmark.triangle")
                            Spacer()
                            Text("\(allShrinkableVideoCount) • \(formatBytes(allShrinkableVideoBytes))")
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .disabled(isShrinkingVideos)
                    .confirmationDialog(
                        "Shrink \(videoCount(allShrinkableVideoCount)) (\(formatBytes(allShrinkableVideoBytes))), including personal videos?",
                        isPresented: $showShrinkAllVideosConfirm,
                        titleVisibility: .visible
                    ) {
                        Button("Shrink All \(videoCount(allShrinkableVideoCount)) to Audio-Only", role: .destructive) {
                            Task { await runShrinkVideos(includePersonalImports: true) }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("\(videoCount(personalVideoCount)) of these may be personal videos imported from Photos or Files. Their video streams will be permanently destroyed and converted to audio-only (.m4a) — MuseJRM cannot restore the original video. Likes, playlists & artwork are preserved.")
                    }
                }

                if let lastActionSummary {
                    Text(lastActionSummary)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            } header: {
                Text("Quick Cleanup")
            } footer: {
                if possibleImportCount > 0 || personalVideoCount > 0 {
                    Text("Songs and videos downloaded by older versions of MuseJRM look the same as files you imported yourself, so they are protected as possible personal imports unless explicitly included.")
                }
            }
        }
        .navigationTitle("Storage & Auto-Cleanup")
        .navigationBarTitleDisplayMode(.inline)
        .miniPlayerInset(showPlayerSheet: effectivePlayerSheet)
        .sheet(isPresented: $localPlayerSheet) {
            if showPlayerSheet == nil {
                NowPlayingView()
            }
        }
        .onAppear { refresh() }
        .onChange(of: mediaManager.libraryRevision) { _, _ in
            if !isShrinkingVideos {
                refresh()
            }
        }
    }

    private var possibleImportCount: Int {
        max(0, clearableSongs.count - clearableDownloads.count)
    }

    private var personalVideoCount: Int {
        max(0, allShrinkableVideoCount - downloadedVideoCount)
    }

    private func clear(_ songs: [MediaItem], includingPossibleImports: Bool) {
        let result = mediaManager.clearUnlikedItems(songs, includingPossibleImports: includingPossibleImports)
        lastActionSummary = "Deleted \(songCount(result.removedCount)), freed \(formatBytes(result.freedBytes)). Liked, playlist and queued songs kept."
        refresh()
    }

    private func songCount(_ count: Int) -> String {
        count == 1 ? "1 song" : "\(count) songs"
    }

    private func videoCount(_ count: Int) -> String {
        count == 1 ? "1 video" : "\(count) videos"
    }

    private func totalBytes(_ songs: [MediaItem]) -> Int64 {
        songs.reduce(0) { $0 + $1.fileSize }
    }

    private func refresh() {
        breakdown = mediaManager.storageBreakdown()
        clearableDownloads = mediaManager.clearableUnlikedItems(includingPossibleImports: false)
        clearableSongs = mediaManager.clearableUnlikedItems(includingPossibleImports: true)
        downloadedVideoCount = mediaManager.shrinkableVideoCount(includePersonalImports: false)
        downloadedVideoBytes = mediaManager.shrinkableVideoBytes(includePersonalImports: false)
        allShrinkableVideoCount = mediaManager.shrinkableVideoCount(includePersonalImports: true)
        allShrinkableVideoBytes = mediaManager.shrinkableVideoBytes(includePersonalImports: true)
    }

    private func runShrinkVideos(includePersonalImports: Bool) async {
        isShrinkingVideos = true
        let targetCount = includePersonalImports ? allShrinkableVideoCount : downloadedVideoCount
        shrinkProgressText = targetCount > 0 ? "Shrinking \(videoCount(targetCount))..." : "Shrinking videos..."
        let beforeBytes = mediaManager.storageBreakdown().totalBytes
        defer {
            isShrinkingVideos = false
            shrinkProgressText = nil
            refresh()
        }
        let converted = await mediaManager.shrinkAllVideos(includePersonalImports: includePersonalImports)
        let afterBytes = mediaManager.storageBreakdown().totalBytes
        let savedBytes = max(0, beforeBytes - afterBytes)
        if converted > 0 {
            lastActionSummary = "Shrunk \(videoCount(converted)) to audio-only, freed \(formatBytes(savedBytes)). Likes, playlists & artwork preserved."
        } else {
            lastActionSummary = "No eligible videos were shrunk (currently playing or queued videos are protected)."
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
