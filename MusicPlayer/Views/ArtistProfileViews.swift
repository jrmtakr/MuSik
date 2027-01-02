import SwiftUI
import UIKit

struct ArtistProfileView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(WebMediaDownloader.self) private var downloader
    @Environment(TrendingArtistsService.self) private var trendingService

    let artistName: String
    var seedITunesID: Int? = nil
    var seedDeezerID: Int? = nil
    var seedImageURL: URL? = nil
    var showPlayerSheet: Binding<Bool>? = nil

    @State private var profile: ArtistProfileBundle?
    @State private var isLoading = true
    @State private var reloadToken = UUID()
    @State private var downloadingKeys: Set<String> = []
    @State private var busyStreamKey: String?
    @State private var localPlayerSheet = false
    @State private var songQuery = ""
    @State private var songSearch = ArtistSongSearchModel()
    @State private var offlineArtistTracks: [MediaItem] = []
    @State private var songLocalMatches: [String: MediaItem] = [:]
    @State private var resolvedArtistBySongID: [String: String] = [:]
    @State private var matchRefreshTask: Task<Void, Never>?
    @FocusState private var isSongSearchFocused: Bool

    private static let songSearchAnchor = "artistSongSearch"

    private var isSearchingSongs: Bool {
        !songQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var playerSheetBinding: Binding<Bool> {
        showPlayerSheet ?? $localPlayerSheet
    }

    private var loadTaskID: String {
        "\(artistName)|\(reloadToken.uuidString)"
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    if let profile {
                        ArtistHeroBannerView(
                            profile: profile,
                            offlineCount: offlineArtistTracks.count,
                            canPlay: !offlineArtistTracks.isEmpty || !profile.topSongs.isEmpty,
                            onPlayTop: { Task { await playArtistHero(profile: profile, shuffled: false) } },
                            onShuffleTop: { Task { await playArtistHero(profile: profile, shuffled: true) } }
                        )

                        songSearchBar(profile: profile)
                            .padding(.horizontal, 16)
                            .id(Self.songSearchAnchor)

                        if isSearchingSongs {
                            songSearchResults(profile: profile)
                                .padding(.horizontal, 16)
                                // Keeps the page tall enough for the search bar to stay at the top while results change.
                                .frame(minHeight: 560, alignment: .top)
                        } else {
                            profileSections(profile: profile)
                        }
                    } else if isLoading {
                        VStack(spacing: 14) {
                            ProgressView()
                                .scaleEffect(1.2)
                            Text("Loading artist profile & releases...")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 90)
                    } else {
                        ContentUnavailableView {
                            Label(
                                NetworkStatus.shared.isConnected ? "Artist Profile Unavailable" : "You're Offline",
                                systemImage: NetworkStatus.shared.isConnected ? "music.mic" : "wifi.slash"
                            )
                        } description: {
                            Text("Check your internet connection to load \(artistName)'s catalog.")
                        } actions: {
                            Button("Try Again") {
                                reloadToken = UUID()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.vertical, 60)
                    }
                }
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: isSongSearchFocused) { _, focused in
                guard focused else { return }
                if let profile { songSearch.prepare(for: profile) }
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(Self.songSearchAnchor, anchor: .top)
                }
            }
        }
        .onChange(of: songQuery) { _, newValue in
            if let profile { songSearch.search(newValue, in: profile) }
        }
        .onChange(of: songSearch.results) { _, _ in
            scheduleLocalMatchesRefresh()
        }
        .onChange(of: mediaManager.libraryRevision) { _, _ in
            refreshOfflineArtistTracks()
            scheduleLocalMatchesRefresh()
        }
        .onChange(of: artistName) {
            songQuery = ""
        }
        .onDisappear {
            songSearch.cancel()
            matchRefreshTask?.cancel()
            matchRefreshTask = nil
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    isSongSearchFocused = false
                    UIApplication.shared.dismissKeyboard()
                }
                .font(.subheadline.weight(.semibold))
            }
        }
        .miniPlayerInset(showPlayerSheet: playerSheetBinding)
        .catalogNewPlaylistHost()
        .navigationTitle(profile?.canonicalName ?? artistName)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: loadTaskID) {
            profile = nil
            songLocalMatches = [:]
            resolvedArtistBySongID = [:]
            isLoading = true
            refreshOfflineArtistTracks()
            let loaded = await trendingService.loadArtistProfile(
                artistName: artistName,
                seedITunesID: seedITunesID,
                seedDeezerID: seedDeezerID,
                seedImageURL: seedImageURL
            )
            guard !Task.isCancelled else { return }
            profile = loaded
            isLoading = false
            refreshOfflineArtistTracks()
            scheduleLocalMatchesRefresh()
        }
        .sheet(isPresented: $localPlayerSheet) {
            if showPlayerSheet == nil {
                NowPlayingView()
            }
        }
    }

    @ViewBuilder
    private func profileSections(profile: ArtistProfileBundle) -> some View {
        ArtistPersonalStatsCard(
            canonicalArtistName: profile.canonicalName,
            offlineTrackCount: offlineArtistTracks.count
        )
        .padding(.horizontal, 16)

        if let latest = profile.latestRelease {
            LatestReleaseBannerView(release: latest, showPlayerSheet: playerSheetBinding)
                .padding(.horizontal, 16)
        }

        if !profile.topSongs.isEmpty {
            topSongsSection(songs: profile.topSongs)
                .padding(.horizontal, 16)
        }

        if !profile.albums.isEmpty {
            ArtistReleasesShelfView(
                title: "Albums",
                releases: profile.albums,
                showPlayerSheet: playerSheetBinding
            )
        }

        if !profile.singlesAndEPs.isEmpty {
            ArtistReleasesShelfView(
                title: "Singles & EPs",
                releases: profile.singlesAndEPs,
                showPlayerSheet: playerSheetBinding
            )
        }

        if !profile.musicVideos.isEmpty {
            ArtistMusicVideosShelfView(
                videos: profile.musicVideos,
                busyVideoID: busyStreamKey,
                onPlayVideo: { mv in
                    Task { await playMusicVideo(mv) }
                }
            )
        }

        if !profile.similarArtists.isEmpty {
            SimilarArtistsShelfView(
                artists: profile.similarArtists,
                showPlayerSheet: playerSheetBinding
            )
        }
    }

    private func songSearchBar(profile: ArtistProfileBundle) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search \(profile.canonicalName) songs", text: $songQuery)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($isSongSearchFocused)
                    .onSubmit { isSongSearchFocused = false }
                    .accessibilityIdentifier("artistSongSearchField")
                if !songQuery.isEmpty {
                    Button {
                        songQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            if isSongSearchFocused || !songQuery.isEmpty {
                Button("Cancel") {
                    songQuery = ""
                    isSongSearchFocused = false
                }
                .font(.subheadline.weight(.medium))
            }
        }
    }

    @ViewBuilder
    private func songSearchResults(profile: ArtistProfileBundle) -> some View {
        let trimmed = songQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 10) {
            if !songSearch.results.isEmpty {
                HStack(spacing: 8) {
                    Text("Songs")
                        .font(.title3.weight(.bold))
                    if songSearch.isSearching {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                LazyVStack(spacing: 8) {
                    ForEach(Array(songSearch.results.enumerated()), id: \.element.id) { idx, song in
                        let resolvedArtist = resolvedArtistBySongID[song.id] ?? song.artistName
                        songRow(song, number: idx + 1, artist: resolvedArtist)
                    }
                }
            } else if songSearch.isSearching {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Searching \(profile.canonicalName) songs…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: songSearch.couldNotLoad ? "wifi.slash" : "magnifyingglass")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(songSearch.couldNotLoad ? "Couldn't load songs" : "No songs match \"\(trimmed)\"")
                        .font(.subheadline.weight(.semibold))
                    Text(songSearch.couldNotLoad
                        ? "Check your connection and try again."
                        : "Only official releases show up here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if songSearch.couldNotLoad {
                        Button("Try Again") {
                            songSearch.search(songQuery, in: profile)
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .padding(.top, 4)
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
            }
        }
    }

    private func topSongsSection(songs: [ArtistTopSongItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Top Songs")
                .font(.title3.weight(.bold))

            LazyVStack(spacing: 8) {
                ForEach(Array(songs.prefix(12).enumerated()), id: \.element.id) { idx, song in
                    songRow(song, number: idx + 1, artist: profile?.canonicalName ?? song.artistName)
                }
            }
            .onAppear {
                let toWarm = songs.prefix(2).map { ($0.title, $0.artistName, $0.durationSeconds) }
                trendingService.prewarmTopTracks(toWarm)
            }
        }
    }

    /// `artist` is the name used to find the recording, which can differ from the credit on the song.
    private func songRow(_ song: ArtistTopSongItem, number: Int, artist: String) -> some View {
        let isDownloading = downloadingKeys.contains(song.id)
        let isPlayingThis = busyStreamKey == song.id
        let localMatch = songLocalMatches[song.id]

        return HStack(spacing: 12) {
            Button {
                isSongSearchFocused = false
                if let localMatch {
                    mediaManager.playFromRow(localMatch, showPlayerSheet: playerSheetBinding) {
                        mediaManager.play(localMatch)
                    }
                } else {
                    if busyStreamKey == song.id {
                        playerSheetBinding.wrappedValue = true
                        return
                    }
                    Task { await streamSongAdFree(song, artist: artist) }
                }
            } label: {
                HStack(spacing: 12) {
                    RemoteArtworkImage(
                        url: song.artworkURL,
                        targetSize: CGSize(width: 46, height: 46)
                    ) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.accentColor.opacity(0.14))
                            .overlay {
                                Text("\(number)")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(Color.accentColor)
                            }
                    }
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            if localMatch != nil {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            }
                            Text(song.albumTitle ?? song.artistName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if let d = song.durationSeconds, d > 0 {
                                Text("• \(MediaTimeFormatter.format(d))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            CatalogSongMenuButton(
                title: song.title,
                artist: artist,
                artworkURL: song.artworkURL,
                durationSeconds: song.durationSeconds,
                localMatch: localMatch,
                isBusy: isPlayingThis || isDownloading,
                onStartRadio: {
                    guard busyStreamKey != song.id else {
                        playerSheetBinding.wrappedValue = true
                        return
                    }
                    playerSheetBinding.wrappedValue = true
                    busyStreamKey = song.id
                    Task {
                        _ = await trendingService.startRadioFromCatalogTrack(
                            title: song.title,
                            artist: artist,
                            artworkURL: song.artworkURL,
                            durationSeconds: song.durationSeconds
                        )
                        if busyStreamKey == song.id {
                            busyStreamKey = nil
                        }
                    }
                },
                onGoToArtist: nil,
                onSaveOffline: {
                    Task { await saveSongOffline(song, artist: artist) }
                }
            )
        }
        .padding(.vertical, 2)
    }

    @MainActor
    private func refreshOfflineArtistTracks() {
        let canonical = ArtistDatabase.canonicalizeSingle(profile?.canonicalName ?? artistName)
        let targetKey = ArtistDatabase.normalizeLookupKey(canonical)
        guard !targetKey.isEmpty else {
            offlineArtistTracks = []
            return
        }
        let metadataByPath = mediaManager.customMetadataByPath
        let wrapped = ListeningWrappedService.shared
        offlineArtistTracks = mediaManager.items.filter { item in
            let assessment = wrapped.assessItem(item, metadataByPath: metadataByPath)
            let assessedKey = ArtistDatabase.normalizeLookupKey(ArtistDatabase.canonicalizeSingle(assessment.artist))
            return assessedKey == targetKey
        }
    }

    @MainActor
    private func scheduleLocalMatchesRefresh() {
        matchRefreshTask?.cancel()
        let canonicalName = profile?.canonicalName ?? artistName
        let topSongs = Array((profile?.topSongs ?? []).prefix(12))
        let searchedSongs = songSearch.results
        guard !topSongs.isEmpty || !searchedSongs.isEmpty else {
            songLocalMatches = [:]
            resolvedArtistBySongID = [:]
            return
        }
        let snapshot = LocalLibraryMatchEngine.snapshotLibrary(from: mediaManager)
        matchRefreshTask = Task { @MainActor in
            let (artistMap, queries): ([String: String], [CatalogTrackMatchQuery]) = await Task.detached(priority: .userInitiated) {
                var artistByID: [String: String] = [:]
                var queryList: [CatalogTrackMatchQuery] = []
                var seenIDs = Set<String>()

                for song in topSongs where seenIDs.insert(song.id).inserted {
                    artistByID[song.id] = canonicalName
                    queryList.append(CatalogTrackMatchQuery(
                        id: song.id,
                        title: song.title,
                        artist: canonicalName,
                        expectedDuration: song.durationSeconds
                    ))
                }
                for song in searchedSongs where seenIDs.insert(song.id).inserted {
                    let resolvedArtist = ArtistDatabase.areArtistsCompatible(song.artistName, canonicalName)
                        ? canonicalName
                        : song.artistName
                    artistByID[song.id] = resolvedArtist
                    queryList.append(CatalogTrackMatchQuery(
                        id: song.id,
                        title: song.title,
                        artist: resolvedArtist,
                        expectedDuration: song.durationSeconds
                    ))
                }
                return (artistByID, queryList)
            }.value
            guard !Task.isCancelled else { return }

            let candidatePathsByID = await LocalLibraryMatchEngine.shared.matchCatalogQueries(
                queries,
                revision: snapshot.revision,
                entries: snapshot.entries
            )
            guard !Task.isCancelled else { return }
            let resolved = LocalLibraryMatchEngine.resolvePlayableMatches(
                candidatePathsByID: candidatePathsByID,
                itemsByPath: snapshot.itemsByPath,
                mediaManager: mediaManager
            )
            resolvedArtistBySongID = artistMap
            songLocalMatches = resolved
        }
    }

    private func playArtistHero(profile: ArtistProfileBundle, shuffled: Bool) async {
        if !offlineArtistTracks.isEmpty {
            let scope = MediaManager.OfflinePlaybackScope.customPaths(
                title: profile.canonicalName,
                paths: offlineArtistTracks.map(\.relativePath)
            )
            mediaManager.playOfflineCollection(
                scope,
                startingAt: shuffled ? nil : offlineArtistTracks.first,
                shuffled: shuffled
            )
            playerSheetBinding.wrappedValue = true
            return
        }
        let targetSong = shuffled ? profile.topSongs.randomElement() : profile.topSongs.first
        if let targetSong {
            await streamSongAdFree(targetSong)
        } else {
            mediaManager.statusMessage = "No playable tracks available right now."
        }
    }

    private func streamSongAdFree(_ song: ArtistTopSongItem, artist: String? = nil) async {
        guard busyStreamKey != song.id else {
            playerSheetBinding.wrappedValue = true
            return
        }
        let artistName = artist ?? profile?.canonicalName ?? song.artistName
        mediaManager.preparePendingRemoteTrack(
            title: song.title,
            artist: artistName,
            artworkURL: song.artworkURL,
            durationSeconds: song.durationSeconds
        )
        playerSheetBinding.wrappedValue = true
        busyStreamKey = song.id
        _ = await trendingService.playArtistTrackAdFree(
            title: song.title,
            artist: artistName,
            isVideo: false,
            artworkURL: song.artworkURL,
            expectedDurationSeconds: song.durationSeconds
        )
        if busyStreamKey == song.id {
            busyStreamKey = nil
        }
    }

    private func playMusicVideo(_ video: ArtistMusicVideoItem) async {
        let key = "mv-\(video.trackId)"
        guard busyStreamKey != key else {
            playerSheetBinding.wrappedValue = true
            return
        }
        let artistName = profile?.canonicalName ?? video.artistName
        mediaManager.preparePendingRemoteTrack(
            title: video.title,
            artist: artistName,
            artworkURL: video.artworkURL,
            durationSeconds: video.durationSeconds
        )
        playerSheetBinding.wrappedValue = true
        busyStreamKey = key
        _ = await trendingService.playArtistTrackAdFree(
            title: video.title,
            artist: artistName,
            isVideo: true,
            artworkURL: video.artworkURL,
            expectedDurationSeconds: video.durationSeconds
        )
        if busyStreamKey == key {
            busyStreamKey = nil
        }
    }

    private func saveSongOffline(_ song: ArtistTopSongItem, artist: String) async {
        downloadingKeys.insert(song.id)
        _ = await trendingService.downloadArtistTrackOffline(
            title: song.title,
            artist: artist,
            downloader: downloader,
            expectedDurationSeconds: song.durationSeconds
        )
        downloadingKeys.remove(song.id)
    }
}

/// Isolated child view so `wrapped.lastUpdatedTick` playback heartbeats only redraw this compact
/// personal stats banner instead of re-rendering all of `ArtistProfileView`.
private struct ArtistPersonalStatsCard: View {
    @Environment(ListeningWrappedService.self) private var wrapped

    let canonicalArtistName: String
    let offlineTrackCount: Int

    var body: some View {
        let _ = wrapped.lastUpdatedTick
        let year = Calendar.current.component(.year, from: .now)
        let targetKey = ArtistDatabase.normalizeLookupKey(ArtistDatabase.canonicalizeSingle(canonicalArtistName))
        let stats = targetKey.isEmpty ? nil : wrapped.report(forYear: year).allArtists.first {
            $0.normalizedKey == targetKey
                || ArtistDatabase.normalizeLookupKey(ArtistDatabase.canonicalizeSingle($0.canonicalName)) == targetKey
        }

        if stats != nil || offlineTrackCount > 0 {
            VStack(alignment: .leading, spacing: 8) {
                if let stats {
                    HStack(spacing: 10) {
                        Image(systemName: "crown.fill")
                            .foregroundStyle(.yellow)
                        Text("Your \(String(year)) Listening: \(ListeningWrappedService.formatHoursMinutes(stats.totalSeconds)) • \(stats.playCount) streams")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                    .padding(10)
                    .background(Color.purple.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                if offlineTrackCount > 0 {
                    Text("\(offlineTrackCount) Offline \(offlineTrackCount == 1 ? "Track" : "Tracks") in Your Library")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Apple Music-Style Section Views

private struct ArtistHeroBannerView: View {
    let profile: ArtistProfileBundle
    let offlineCount: Int
    let canPlay: Bool
    let onPlayTop: () -> Void
    let onShuffleTop: () -> Void

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            RemoteArtworkImage(
                url: profile.heroImageURL,
                targetSize: CGSize(width: 400, height: 290)
            ) {
                LinearGradient(
                    colors: [Color(red: 0.35, green: 0.14, blue: 0.65), Color(red: 0.85, green: 0.22, blue: 0.45)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay {
                    Image(systemName: "music.mic")
                        .font(.system(size: 72, weight: .bold))
                        .foregroundStyle(.white.opacity(0.25))
                }
            }
            .frame(height: 290)
            .frame(maxWidth: .infinity)
            .clipped()
            .overlay {
                LinearGradient(
                    colors: [.clear, .black.opacity(0.25), .black.opacity(0.84)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }

            VStack(alignment: .leading, spacing: 8) {
                if !profile.trendSources.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(profile.trendSources.prefix(3), id: \.self) { src in
                            Label(src.rawValue, systemImage: src.systemImage)
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(src.badgeColor.opacity(0.9), in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                }

                Text(profile.canonicalName)
                    .font(.system(size: 32, weight: .heavy))
                    .foregroundStyle(.white)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    if let g = profile.genre {
                        Text(g)
                    }
                    if let fans = profile.fanCount, fans > 0 {
                        Text("• \(Self.formattedFans(fans)) fans")
                    }
                    if !profile.albums.isEmpty || !profile.singlesAndEPs.isEmpty {
                        Text("• \(profile.albums.count + profile.singlesAndEPs.count) releases")
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.86))

                HStack(spacing: 12) {
                    Button(action: onPlayTop) {
                        Label(offlineCount > 0 ? "Play Offline" : "Play Top Song", systemImage: "play.fill")
                            .font(.subheadline.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(.red, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canPlay)
                    .opacity(canPlay ? 1 : 0.45)

                    Button(action: onShuffleTop) {
                        Label("Shuffle", systemImage: "shuffle")
                            .font(.subheadline.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canPlay)
                    .opacity(canPlay ? 1 : 0.45)
                }
                .padding(.top, 4)
            }
            .padding(16)
        }
    }

    private static func formattedFans(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return "\(count / 1_000)K"
        }
        return "\(count)"
    }
}

private struct LatestReleaseBannerView: View {
    let release: ArtistReleaseItem
    var showPlayerSheet: Binding<Bool>

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Latest Release")
                .font(.title3.weight(.bold))

            NavigationLink {
                ArtistReleaseDetailView(release: release, showPlayerSheet: showPlayerSheet)
            } label: {
                HStack(spacing: 14) {
                    RemoteArtworkImage(
                        url: release.artworkURL,
                        targetSize: CGSize(width: 92, height: 92)
                    ) {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.secondary.opacity(0.2))
                            .overlay { Image(systemName: "opticaldisc") }
                    }
                    .frame(width: 92, height: 92)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                    VStack(alignment: .leading, spacing: 4) {
                        Text(release.releaseYearText.isEmpty ? "NEW RELEASE" : "RELEASED \(release.releaseYearText)")
                            .font(.caption2.weight(.heavy))
                            .foregroundStyle(.red)
                        Text(release.title)
                            .font(.headline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        let kindLabel = release.isSingleOrEP ? "Single / EP" : "Album"
                        let countLabel = release.trackCount > 0
                            ? " • \(release.trackCount) \(release.trackCount == 1 ? "song" : "songs")"
                            : ""
                        Text("\(kindLabel)\(countLabel)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.tertiary)
                }
                .padding(12)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }
}

private struct ArtistReleasesShelfView: View {
    let title: String
    let releases: [ArtistReleaseItem]
    var showPlayerSheet: Binding<Bool>

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(.title3.weight(.bold))
                Spacer()
                Text("\(releases.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(releases) { rel in
                        NavigationLink {
                            ArtistReleaseDetailView(release: rel, showPlayerSheet: showPlayerSheet)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                RemoteArtworkImage(
                                    url: rel.artworkURL,
                                    targetSize: CGSize(width: 146, height: 146)
                                ) {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(Color.secondary.opacity(0.2))
                                        .overlay { Image(systemName: "square.stack") }
                                }
                                .frame(width: 146, height: 146)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                                Text(rel.title)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)

                                let metaParts = [
                                    rel.releaseYearText.isEmpty ? nil : rel.releaseYearText,
                                    rel.trackCount > 0 ? "\(rel.trackCount) \(rel.trackCount == 1 ? "track" : "tracks")" : nil
                                ].compactMap { $0 }
                                if !metaParts.isEmpty {
                                    Text(metaParts.joined(separator: " • "))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(width: 146, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }
}

private struct ArtistMusicVideosShelfView: View {
    let videos: [ArtistMusicVideoItem]
    let busyVideoID: String?
    let onPlayVideo: (ArtistMusicVideoItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Music Videos")
                .font(.title3.weight(.bold))
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(videos) { mv in
                        let isBusy = busyVideoID == "mv-\(mv.trackId)"
                        Button {
                            onPlayVideo(mv)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                ZStack {
                                    RemoteArtworkImage(
                                        url: mv.artworkURL,
                                        targetSize: CGSize(width: 210, height: 120)
                                    ) {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(Color.secondary.opacity(0.25))
                                    }
                                    .frame(width: 210, height: 120)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                                    if isBusy {
                                        ProgressView()
                                            .tint(.white)
                                            .padding(10)
                                            .background(.black.opacity(0.6), in: Circle())
                                    } else {
                                        Image(systemName: "play.circle.fill")
                                            .font(.largeTitle)
                                            .foregroundStyle(.white.opacity(0.92))
                                            .shadow(radius: 4)
                                    }
                                }

                                Text(mv.title)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                if let dur = mv.durationSeconds, dur > 0 {
                                    Text(MediaTimeFormatter.format(dur))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(width: 210, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }
}

private struct SimilarArtistsShelfView: View {
    let artists: [SimilarArtistItem]
    var showPlayerSheet: Binding<Bool>

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Similar Artists")
                .font(.title3.weight(.bold))
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(artists) { sim in
                        NavigationLink {
                            ArtistProfileView(
                                artistName: sim.name,
                                seedDeezerID: sim.deezerArtistID,
                                seedImageURL: sim.imageURL,
                                showPlayerSheet: showPlayerSheet
                            )
                        } label: {
                            VStack(spacing: 8) {
                                RemoteArtworkImage(
                                    url: sim.imageURL,
                                    targetSize: CGSize(width: 96, height: 96)
                                ) {
                                    Circle()
                                        .fill(Color.secondary.opacity(0.2))
                                        .overlay { Image(systemName: "person.fill") }
                                }
                                .frame(width: 96, height: 96)
                                .clipShape(Circle())

                                Text(sim.name)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(width: 100)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }
}

// MARK: - Album / Single / EP Detail View

struct ArtistReleaseDetailView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(WebMediaDownloader.self) private var downloader
    @Environment(TrendingArtistsService.self) private var trendingService

    let release: ArtistReleaseItem
    var showPlayerSheet: Binding<Bool>? = nil

    @State private var tracks: [ArtistReleaseTrackItem] = []
    @State private var isLoadingTracks = true
    @State private var reloadToken = UUID()
    @State private var busyStreamID: String?
    @State private var downloadingIDs: Set<String> = []
    @State private var trackLocalMatches: [String: MediaItem] = [:]
    @State private var matchRefreshTask: Task<Void, Never>?
    @State private var navigateToArtistName: String?
    @State private var localPlayerSheet = false

    private var playerSheetBinding: Binding<Bool> {
        showPlayerSheet ?? $localPlayerSheet
    }

    private var trackLoadTaskID: String {
        "\(release.collectionId)|\(reloadToken.uuidString)"
    }

    private func goToArtist(_ name: String) -> (() -> Void)? {
        guard let page = SongMenuArtist.pageName(for: name) else { return nil }
        return { navigateToArtistName = page }
    }

    var body: some View {
        let saveState = trendingService.releaseSaveState(for: release.collectionId)

        List {
            Section {
                VStack(spacing: 12) {
                    RemoteArtworkImage(
                        url: release.artworkURL,
                        targetSize: CGSize(width: 190, height: 190)
                    ) {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.secondary.opacity(0.2))
                            .overlay {
                                Image(systemName: "square.stack")
                                    .font(.largeTitle)
                                    .foregroundStyle(.secondary)
                            }
                    }
                    .frame(width: 190, height: 190)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.2), radius: 14, y: 6)

                    Text(release.title)
                        .font(.title3.weight(.heavy))
                        .multilineTextAlignment(.center)

                    NavigationLink {
                        ArtistProfileView(
                            artistName: release.artistName,
                            showPlayerSheet: showPlayerSheet
                        )
                    } label: {
                        Text("\(release.artistName)\(release.releaseYearText.isEmpty ? "" : " • \(release.releaseYearText)")")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)

                    let displayedTrackCount = tracks.isEmpty ? release.trackCount : tracks.count
                    let detailMeta = [
                        release.genre,
                        displayedTrackCount > 0 ? "\(displayedTrackCount) \(displayedTrackCount == 1 ? "Track" : "Tracks")" : nil
                    ].compactMap { $0 }
                    if !detailMeta.isEmpty {
                        Text(detailMeta.joined(separator: " • "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let saveState {
                        HStack(spacing: 10) {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text(saveState.progressText)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                            Button(role: .destructive) {
                                trendingService.cancelReleaseOfflineSave(collectionId: release.collectionId)
                            } label: {
                                Text("Cancel")
                                    .font(.caption.weight(.bold))
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
                        Button {
                            trendingService.startReleaseOfflineSave(
                                release: release,
                                tracks: tracks,
                                downloader: downloader
                            )
                        } label: {
                            Label("Save Release to Offline Playlist", systemImage: "arrow.down.circle.fill")
                                .font(.subheadline.weight(.bold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .disabled(tracks.isEmpty)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }

            Section("Tracklist") {
                if isLoadingTracks {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Loading tracks...")
                            .foregroundStyle(.secondary)
                    }
                } else if tracks.isEmpty {
                    VStack(spacing: 10) {
                        Text(NetworkStatus.shared.isConnected
                             ? "No tracklist metadata available."
                             : "You're offline — connect to load this tracklist.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Retry") {
                            reloadToken = UUID()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                } else {
                    ForEach(Array(tracks.enumerated()), id: \.offset) { _, track in
                        let localMatch = trackLocalMatches[track.id]
                        let isBusyRow = busyStreamID == track.id || downloadingIDs.contains(track.id)
                        let resolvedTrackArtist = track.artistName.isEmpty ? release.artistName : track.artistName

                        HStack(spacing: 12) {
                            Button {
                                if let localMatch {
                                    mediaManager.playFromRow(localMatch, showPlayerSheet: playerSheetBinding) {
                                        mediaManager.play(localMatch)
                                    }
                                    return
                                }
                                if busyStreamID == track.id {
                                    playerSheetBinding.wrappedValue = true
                                    return
                                }
                                mediaManager.preparePendingRemoteTrack(
                                    title: track.title,
                                    artist: resolvedTrackArtist,
                                    artworkURL: release.artworkURL,
                                    durationSeconds: track.durationSeconds
                                )
                                playerSheetBinding.wrappedValue = true
                                busyStreamID = track.id
                                Task {
                                    _ = await trendingService.playArtistTrackAdFree(
                                        title: track.title,
                                        artist: resolvedTrackArtist,
                                        artworkURL: release.artworkURL,
                                        expectedDurationSeconds: track.durationSeconds
                                    )
                                    if busyStreamID == track.id {
                                        busyStreamID = nil
                                    }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Text("\(track.trackNumber)")
                                        .font(.caption.weight(.bold).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 24)

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 5) {
                                            Text(track.title)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            if localMatch != nil {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.caption2)
                                                    .foregroundStyle(.green)
                                            }
                                        }
                                        if let d = track.durationSeconds, d > 0 {
                                            Text(MediaTimeFormatter.format(d))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            CatalogSongMenuButton(
                                title: track.title,
                                artist: resolvedTrackArtist,
                                artworkURL: release.artworkURL,
                                durationSeconds: track.durationSeconds,
                                localMatch: localMatch,
                                isBusy: isBusyRow,
                                onStartRadio: {
                                    guard busyStreamID != track.id else {
                                        playerSheetBinding.wrappedValue = true
                                        return
                                    }
                                    playerSheetBinding.wrappedValue = true
                                    busyStreamID = track.id
                                    Task {
                                        _ = await trendingService.startRadioFromCatalogTrack(
                                            title: track.title,
                                            artist: resolvedTrackArtist,
                                            artworkURL: release.artworkURL,
                                            durationSeconds: track.durationSeconds
                                        )
                                        if busyStreamID == track.id {
                                            busyStreamID = nil
                                        }
                                    }
                                },
                                onGoToArtist: goToArtist(resolvedTrackArtist),
                                onSaveOffline: {
                                    Task {
                                        downloadingIDs.insert(track.id)
                                        mediaManager.statusMessage = "Saving Offline: \(track.title)"
                                        _ = await trendingService.downloadArtistTrackOffline(
                                            title: track.title,
                                            artist: resolvedTrackArtist,
                                            downloader: downloader,
                                            expectedDurationSeconds: track.durationSeconds
                                        )
                                        downloadingIDs.remove(track.id)
                                    }
                                }
                            )
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .miniPlayerInset(showPlayerSheet: playerSheetBinding)
        .catalogNewPlaylistHost()
        .navigationTitle(release.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $navigateToArtistName) { name in
            ArtistProfileView(artistName: name, showPlayerSheet: playerSheetBinding)
        }
        .sheet(isPresented: $localPlayerSheet) {
            if showPlayerSheet == nil {
                NowPlayingView()
            }
        }
        .onChange(of: mediaManager.libraryRevision) { _, _ in
            scheduleTrackMatchesRefresh()
        }
        .onDisappear {
            matchRefreshTask?.cancel()
            matchRefreshTask = nil
        }
        .task(id: trackLoadTaskID) {
            isLoadingTracks = true
            let loadedTracks = await trendingService.fetchReleaseTracks(for: release)
            guard !Task.isCancelled else { return }
            tracks = loadedTracks
            isLoadingTracks = false
            scheduleTrackMatchesRefresh()
            let toWarm = loadedTracks.prefix(2).map {
                ($0.title, $0.artistName.isEmpty ? release.artistName : $0.artistName, $0.durationSeconds)
            }
            trendingService.prewarmTopTracks(toWarm)
        }
    }

    @MainActor
    private func scheduleTrackMatchesRefresh() {
        matchRefreshTask?.cancel()
        let currentTracks = tracks
        guard !currentTracks.isEmpty else {
            trackLocalMatches = [:]
            return
        }
        let releaseArtist = release.artistName
        let queries = currentTracks.map { track in
            CatalogTrackMatchQuery(
                id: track.id,
                title: track.title,
                artist: track.artistName.isEmpty ? releaseArtist : track.artistName,
                expectedDuration: track.durationSeconds
            )
        }
        let snapshot = LocalLibraryMatchEngine.snapshotLibrary(from: mediaManager)
        matchRefreshTask = Task { @MainActor in
            let candidatePathsByID = await LocalLibraryMatchEngine.shared.matchCatalogQueries(
                queries,
                revision: snapshot.revision,
                entries: snapshot.entries
            )
            guard !Task.isCancelled else { return }
            trackLocalMatches = LocalLibraryMatchEngine.resolvePlayableMatches(
                candidatePathsByID: candidatePathsByID,
                itemsByPath: snapshot.itemsByPath,
                mediaManager: mediaManager
            )
        }
    }
}

// MARK: - Monthly Trending Artists Hub

struct TrendingArtistsHubView: View {
    @Environment(TrendingArtistsService.self) private var trendingService
    var showPlayerSheet: Binding<Bool>? = nil

    private enum FeedFilter: String, CaseIterable, Identifiable {
        case all = "All Trending"
        case newOnly = "New Artists"
        case tiktok = "TikTok"
        case instagram = "IG Reels"
        case charts = "Charts"
        var id: String { rawValue }
    }

    @State private var filter: FeedFilter = .all
    @State private var searchText = ""
    @State private var cachedFilteredRecords: [DiscoveredArtistRecord] = []
    @State private var localPlayerSheet = false

    private var playerSheetBinding: Binding<Bool> {
        showPlayerSheet ?? $localPlayerSheet
    }

    private func refreshFilteredRecords() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        cachedFilteredRecords = trendingService.artists.filter { rec in
            switch filter {
            case .all:
                break
            case .newOnly:
                if !rec.isNewSinceStaticCatalog { return false }
            case .tiktok:
                if !rec.trendSources.contains(.tiktok) { return false }
            case .instagram:
                if !rec.trendSources.contains(.instagram) { return false }
            case .charts:
                if !rec.trendSources.contains(.appleCharts) && !rec.trendSources.contains(.deezerCharts) { return false }
            }
            guard !trimmed.isEmpty else { return true }
            return rec.canonicalName.localizedCaseInsensitiveContains(trimmed) ||
                rec.genre.localizedCaseInsensitiveContains(trimmed) ||
                (rec.viralTrackTitle?.localizedCaseInsensitiveContains(trimmed) ?? false)
        }
    }

    var body: some View {
        @Bindable var trendingService = trendingService

        List {
            refreshStatusSection(autoToggle: $trendingService.autoMonthlyRefresh)

            Section {
                Picker("Filter", selection: $filter) {
                    ForEach(FeedFilter.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.menu)
            }

            if trendingService.artists.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label(
                            NetworkStatus.shared.isConnected ? "No Trending Artists Yet" : "You're Offline",
                            systemImage: NetworkStatus.shared.isConnected ? "sparkles" : "wifi.slash"
                        )
                    } description: {
                        Text(NetworkStatus.shared.isConnected
                             ? "Tap Refresh Now to scan TikTok, Instagram Reels & Charts and build profiles."
                             : "Connect to the internet to load trending artists from TikTok, Reels & Charts.")
                    } actions: {
                        Button(NetworkStatus.shared.isConnected ? "Refresh Trending Now" : "Try Again") {
                            Task { await trendingService.refreshTrendingArtists(force: true) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(trendingService.isRefreshing)
                    }
                    .listRowBackground(Color.clear)
                }
            } else if cachedFilteredRecords.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No Matching Artists", systemImage: "magnifyingglass")
                    } description: {
                        Text("No trending artists match your current filter or search.")
                    } actions: {
                        Button("Clear Filters") {
                            filter = .all
                            searchText = ""
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .listRowBackground(Color.clear)
                }
            } else {
                Section("Trending & Discovered Profiles (\(cachedFilteredRecords.count))") {
                    ForEach(cachedFilteredRecords) { rec in
                        NavigationLink {
                            ArtistProfileView(
                                artistName: rec.canonicalName,
                                seedITunesID: rec.iTunesArtistID,
                                seedDeezerID: rec.deezerArtistID,
                                seedImageURL: rec.imageURL,
                                showPlayerSheet: playerSheetBinding
                            )
                        } label: {
                            HStack(spacing: 12) {
                                RemoteArtworkImage(
                                    url: rec.imageURL,
                                    targetSize: CGSize(width: 50, height: 50)
                                ) {
                                    Circle()
                                        .fill(Color.pink.opacity(0.15))
                                        .overlay { Image(systemName: "person.fill").foregroundStyle(.pink) }
                                }
                                .frame(width: 50, height: 50)
                                .clipShape(Circle())

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(rec.canonicalName)
                                            .font(.subheadline.weight(.bold))
                                            .lineLimit(1)
                                        if rec.isNewSinceStaticCatalog {
                                            Text("NEW")
                                                .font(.caption2.weight(.heavy))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.pink.opacity(0.18), in: Capsule())
                                                .foregroundStyle(.pink)
                                        }
                                    }

                                    Text(
                                        rec.viralTrackTitle.map { "Viral with: \($0) • \(rec.genre)" } ?? rec.genre
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)

                                    HStack(spacing: 5) {
                                        ForEach(rec.trendSources.prefix(3), id: \.self) { src in
                                            Text(src.rawValue)
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(src.badgeColor.opacity(0.14), in: Capsule())
                                                .foregroundStyle(src.badgeColor)
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .miniPlayerInset(showPlayerSheet: playerSheetBinding)
        .navigationTitle("Trending Artists")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search trending artists or songs")
        .sheet(isPresented: $localPlayerSheet) {
            if showPlayerSheet == nil {
                NowPlayingView()
            }
        }
        .onAppear {
            refreshFilteredRecords()
        }
        .onChange(of: filter) { _, _ in
            refreshFilteredRecords()
        }
        .onChange(of: searchText) { _, _ in
            refreshFilteredRecords()
        }
        .onChange(of: trendingService.artists) { _, _ in
            refreshFilteredRecords()
        }
        .task {
            refreshFilteredRecords()
            await trendingService.refreshIfDue()
        }
    }

    private func refreshStatusSection(autoToggle: Binding<Bool>) -> some View {
        Section {
            Toggle("Auto-Refresh Daily (12:00 AM)", isOn: autoToggle)

            Button {
                Task { await trendingService.refreshTrendingArtists(force: true) }
            } label: {
                HStack {
                    if trendingService.isRefreshing {
                        ProgressView()
                            .padding(.trailing, 6)
                        Text(trendingService.lastStatusMessage ?? "Refreshing from Viral Hits, Indie & Charts...")
                    } else {
                        Label("Refresh Trending Artists Now", systemImage: "arrow.triangle.2.circlepath")
                            .fontWeight(.semibold)
                    }
                }
            }
            .disabled(trendingService.isRefreshing)
        } footer: {
            let lastText = trendingService.lastRefreshedAt.map {
                "Last updated \($0.formatted(date: .abbreviated, time: .shortened))."
            } ?? "Waiting for first sync."
            let nextText = trendingService.nextScheduledRefreshDate.map {
                " Next auto-refresh: 12:00 AM (\($0.formatted(date: .abbreviated, time: .omitted)))."
            } ?? ""
            Text("\(lastText)\(nextText) Big chart stars and emerging indie/underground artists discovered daily at 12:00 AM are automatically added to your Artist Database (\(ArtistDatabase.totalCatalogCount) total).")
        }
    }
}

// MARK: - Middle Tab: Artist, Album & Song Lookup

struct LookupTabView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(TrendingArtistsService.self) private var trendingService
    @Environment(WebMediaDownloader.self) private var downloader
    @Binding var showPlayerSheet: Bool

    @State private var query = ""
    @State private var activeQuery = ""
    @State private var results = LookupCatalogResults(artists: [], albums: [], songs: [])
    @State private var otherSections: [LookupOtherSection] = []
    @State private var isSearchingOther = false
    /// Saved songs that match the search, best first. Rows already shown under Songs are filtered off-main-thread.
    @State private var savedMatches: [LookupSavedSongs.Match] = []
    /// By official song id: the paths of saved songs that share its name but are another recording.
    @State private var otherSavedVersions: [String: Set<String>] = [:]
    @State private var versionCheckTask: Task<Void, Never>?
    /// The search the "Other" section belongs to; nil while it doesn't apply (no search, or a genre search).
    @State private var otherQuery: String?
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var searchWasInterrupted = false
    @State private var searchFailedOffline = false
    @State private var busyStreamID: String?
    @State private var downloadingIDs: Set<String> = []
    @State private var isStartingRadio = false
    @State private var displayedGenreTracks: [LookupSongMatch] = []
    @State private var navigateToArtistName: String?
    @State private var searchHistory = SongSearchHistoryStore.shared
    @FocusState private var isSearchFocused: Bool

    // Precomputed off-main-thread local matches & derived state (zero regex/disk I/O inside body).
    @State private var songLocalMatches: [String: MediaItem] = [:]
    @State private var otherLocalMatches: [String: MediaItem] = [:]
    @State private var otherLabelsByID: [String: LookupUploadLabels] = [:]
    @State private var visibleSavedSongs: [MediaItem] = []
    @State private var savedSharesOfficialPaths: Set<String> = []
    @State private var filteredOtherUploadsBySource: [LookupOtherSource: [LookupOtherUpload]] = [:]
    @State private var isOtherQueryVersionSearch = false
    @State private var matchRefreshTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            let historyMatches = isSearchFocused ? Array(searchHistory.filtered(matching: query).prefix(6)) : []
            let showHistoryDropdown = isSearchFocused && !historyMatches.isEmpty

            VStack(spacing: 0) {
                searchBar
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 10)

                ZStack(alignment: .top) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.count < 2 {
                                emptyQueryContent
                            } else if isSearching && results.isEmpty {
                                HStack(spacing: 10) {
                                    ProgressView()
                                    Text("Searching artists, albums & songs…")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 40)
                            } else if results.isEmpty && otherSections.isEmpty && !isSearchingOther
                                && visibleSavedSongs.isEmpty {
                                let isOfflineEmpty = !NetworkStatus.shared.isConnected || searchFailedOffline
                                VStack(spacing: 10) {
                                    Image(systemName: isOfflineEmpty ? "wifi.slash" : "magnifyingglass")
                                        .font(.title2)
                                        .foregroundStyle(.secondary)
                                    Text(isOfflineEmpty ? "You're Offline" : "No matches for \"\(trimmed)\"")
                                        .font(.subheadline.weight(.semibold))
                                    if isOfflineEmpty {
                                        Text("No saved songs matched \"\(trimmed)\". Connect to the internet to search the online catalog.")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .multilineTextAlignment(.center)
                                    }
                                    HStack(spacing: 10) {
                                        Button {
                                            dismissKeyboard()
                                            scheduleSearch(for: trimmed, immediate: true)
                                        } label: {
                                            Label("Retry Search", systemImage: "arrow.clockwise")
                                                .font(.subheadline.weight(.semibold))
                                        }
                                        .buttonStyle(.borderedProminent)

                                        if !isOfflineEmpty {
                                            NavigationLink {
                                                ArtistProfileView(artistName: trimmed, showPlayerSheet: $showPlayerSheet)
                                            } label: {
                                                Label("Artist Profile", systemImage: "person.crop.circle")
                                                    .font(.subheadline.weight(.semibold))
                                            }
                                            .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
                                            .buttonStyle(.bordered)
                                        }
                                    }
                                    if isOfflineEmpty {
                                        NavigationLink {
                                            ArtistProfileView(artistName: trimmed, showPlayerSheet: $showPlayerSheet)
                                        } label: {
                                            Label("Open \"\(trimmed)\" Artist Profile", systemImage: "person.crop.circle")
                                                .font(.caption.weight(.semibold))
                                        }
                                        .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
                                        .buttonStyle(.bordered)
                                    }
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 36)
                                lookupOtherSection
                            } else {
                                liveResultsContent
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .padding(.bottom, 12)
                    }
                    .scrollDismissesKeyboard(.interactively)

                    if showHistoryDropdown {
                        SearchHistoryDropdownView(
                            entries: historyMatches,
                            onSelect: { pastQuery in
                                query = pastQuery
                                dismissKeyboard()
                                searchHistory.record(pastQuery)
                                scheduleSearch(for: pastQuery, immediate: true)
                            },
                            onDelete: { pastQuery in
                                searchHistory.remove(pastQuery)
                            }
                        )
                        .shadow(color: .black.opacity(0.14), radius: 12, y: 6)
                        .padding(.horizontal, 16)
                        .padding(.top, 2)
                        .transition(.opacity)
                        .zIndex(10)
                    }
                }
                .animation(.easeOut(duration: 0.16), value: showHistoryDropdown)
            }
            .navigationTitle("Lookup")
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        dismissKeyboard()
                    }
                    .font(.subheadline.weight(.semibold))
                }
            }
            .miniPlayerInset(showPlayerSheet: $showPlayerSheet)
            .catalogNewPlaylistHost()
            .task {
                if trendingService.artists.isEmpty {
                    _ = await trendingService.refreshTrendingArtists(force: false)
                }
            }
            .onAppear {
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                if (searchWasInterrupted || activeQuery.isEmpty) && trimmed.count >= 2 {
                    searchWasInterrupted = false
                    scheduleSearch(for: trimmed, immediate: true)
                } else {
                    searchWasInterrupted = false
                    if !results.isEmpty || !otherSections.isEmpty || !savedMatches.isEmpty {
                        scheduleMatchRefresh()
                    }
                }
            }
            .onChange(of: query) { _, newValue in
                scheduleSearch(for: newValue)
            }
            .onChange(of: mediaManager.libraryRevision) { _, _ in
                scheduleMatchRefresh()
            }
            .onChange(of: otherSavedVersions) { _, _ in
                scheduleMatchRefresh()
            }
            .onChange(of: displayedGenreTracks) { _, _ in
                scheduleMatchRefresh()
            }
            .onChange(of: showPlayerSheet) { _, _ in
                dismissKeyboard()
            }
            .onChange(of: navigateToArtistName) { _, newName in
                if newName != nil {
                    dismissKeyboard()
                }
            }
            .onDisappear {
                searchTask?.cancel()
                searchTask = nil
                versionCheckTask?.cancel()
                versionCheckTask = nil
                matchRefreshTask?.cancel()
                matchRefreshTask = nil
                if isSearching || isSearchingOther {
                    isSearching = false
                    isSearchingOther = false
                    activeQuery = ""
                    searchWasInterrupted = true
                }
                dismissKeyboard()
            }
            .songMenuHost(openArtistPage: { navigateToArtistName = $0 })
            .navigationDestination(item: $navigateToArtistName) { artistName in
                ArtistProfileView(artistName: artistName, showPlayerSheet: $showPlayerSheet)
                    .onAppear { trendingService.recordLookupArtist(artistName) }
            }
        }
    }

    private func dismissKeyboard() {
        isSearchFocused = false
        UIApplication.shared.dismissKeyboard()
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search artist, album, song, or genre (e.g. Rock)", text: $query)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($isSearchFocused)
                    .onSubmit {
                        dismissKeyboard()
                        searchHistory.record(query)
                        scheduleSearch(for: query, immediate: true)
                    }
                if !query.isEmpty {
                    Button {
                        clearSearchState()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            if isSearchFocused || !query.isEmpty {
                Button("Cancel") {
                    clearSearchState()
                    dismissKeyboard()
                }
                .font(.subheadline.weight(.medium))
            }
        }
    }

    private func clearSearchState() {
        query = ""
        activeQuery = ""
        searchWasInterrupted = false
        searchFailedOffline = false
        results = LookupCatalogResults(artists: [], albums: [], songs: [])
        displayedGenreTracks = []
        otherSections = []
        otherQuery = nil
        savedMatches = []
        otherSavedVersions = [:]
        songLocalMatches = [:]
        otherLocalMatches = [:]
        otherLabelsByID = [:]
        visibleSavedSongs = []
        savedSharesOfficialPaths = []
        filteredOtherUploadsBySource = [:]
        isOtherQueryVersionSearch = false
    }

    @ViewBuilder
    private var emptyQueryContent: some View {
        if !trendingService.recentLookupArtists.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Recent Lookups")
                        .font(.headline)
                    Spacer()
                    Button("Clear") {
                        trendingService.clearRecentLookups()
                    }
                    .font(.caption.weight(.semibold))
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(trendingService.recentLookupArtists, id: \.self) { name in
                            NavigationLink {
                                ArtistProfileView(artistName: name, showPlayerSheet: $showPlayerSheet)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Text(name)
                                        .font(.subheadline.weight(.medium))
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Color(.secondarySystemBackground), in: Capsule())
                                .foregroundStyle(.primary)
                            }
                            .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }

        VStack(alignment: .leading, spacing: 10) {
            Text("Genres & Radio")
                .font(.headline)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(LookupGenreCatalog.quickBrowseGenres) { genre in
                        Button {
                            AppHaptics.selection()
                            query = genre.displayName
                            dismissKeyboard()
                            scheduleSearch(for: genre.displayName, immediate: true)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: genre.systemImage)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(genreAccentColor(genre.accentName))
                                Text(genre.displayName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                genreAccentColor(genre.accentName).opacity(0.14),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    genreAccentColor(genre.accentName).opacity(0.28),
                                    lineWidth: 0.8
                                )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }

        VStack(alignment: .leading, spacing: 12) {
            Text("Trending Artists")
                .font(.headline)

            if trendingService.artists.isEmpty {
                VStack(spacing: 10) {
                    if trendingService.isRefreshing {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Loading trending artists…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Image(systemName: NetworkStatus.shared.isConnected ? "flame.fill" : "wifi.slash")
                            .font(.title3)
                            .foregroundStyle(NetworkStatus.shared.isConnected ? .pink : .secondary)
                        Text(NetworkStatus.shared.isConnected
                             ? "Trending artists haven't loaded yet"
                             : "You're offline — connect to browse trending artists")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button(NetworkStatus.shared.isConnected ? "Load Trending Artists" : "Retry") {
                            Task { _ = await trendingService.refreshTrendingArtists(force: true) }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                LazyVStack(spacing: 0) {
                    let featuredArtists = Array(trendingService.artists.prefix(15))
                    ForEach(Array(featuredArtists.enumerated()), id: \.element.id) { idx, artist in
                        NavigationLink {
                            ArtistProfileView(
                                artistName: artist.canonicalName,
                                seedITunesID: artist.iTunesArtistID,
                                seedDeezerID: artist.deezerArtistID,
                                seedImageURL: artist.imageURL,
                                showPlayerSheet: $showPlayerSheet
                            )
                            .onAppear { trendingService.recordLookupArtist(artist.canonicalName) }
                        } label: {
                            HStack(spacing: 12) {
                                artistAvatar(url: artist.imageURL, name: artist.canonicalName)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(artist.canonicalName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if !artist.genre.isEmpty {
                                        Text(artist.genre)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
                        .buttonStyle(.plain)

                        if idx < featuredArtists.count - 1 {
                            Divider().padding(.leading, 68)
                        }
                    }
                }
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    @ViewBuilder
    private var liveResultsContent: some View {
        if let genre = results.genreMatch, !displayedGenreTracks.isEmpty {
            genreRadioHeroCard(genre: genre, tracks: displayedGenreTracks)
            genrePopularSongsSection(genre: genre, tracks: displayedGenreTracks)
        }

        ForEach(results.sectionOrder, id: \.self) { section in
            switch section {
            case .artists:
                lookupArtistsSection
            case .songs:
                lookupSongsSection
                savedSongsSection
            case .albums:
                lookupAlbumsSection
            }
        }

        lookupOtherSection
    }

    // MARK: On your phone & Off-Main-Thread Local Matching

    /// Used strictly from background version-checking tasks (never inside `body`).
    @MainActor
    private func savedCopyForVersionCheck(of song: LookupSongMatch) -> MediaItem? {
        if let upload = song.exactUpload, let copy = LookupOtherResultsService.savedCopy(of: upload) {
            return copy
        }
        return mediaManager.findVerifiedLocalMatch(
            title: song.title,
            artist: song.artistName,
            expectedDuration: TrendingArtistsService.trustworthyExpectedTrackDuration(song.durationSeconds),
            excluding: otherSavedVersions[song.id] ?? []
        )
    }

    @MainActor
    private func scheduleMatchRefresh() {
        matchRefreshTask?.cancel()
        let officialSongs = results.songs
        let genreTracks = displayedGenreTracks
        let sections = otherSections
        let saved = savedMatches
        let otherVersions = otherSavedVersions
        let currentOtherQuery = otherQuery
        let isResultsEmpty = results.isEmpty

        if officialSongs.isEmpty && genreTracks.isEmpty && sections.isEmpty && saved.isEmpty {
            songLocalMatches = [:]
            otherLocalMatches = [:]
            otherLabelsByID = [:]
            visibleSavedSongs = []
            savedSharesOfficialPaths = []
            filteredOtherUploadsBySource = [:]
            isOtherQueryVersionSearch = currentOtherQuery.map { LookupOtherResultsService.isVersionSearch($0) } ?? false
            return
        }

        let snapshot = LocalLibraryMatchEngine.snapshotLibrary(from: mediaManager)
        matchRefreshTask = Task { @MainActor in
            let batch = await LocalLibraryMatchEngine.shared.computeLookupBatch(
                officialSongs: officialSongs,
                genreTracks: genreTracks,
                otherSections: sections,
                savedMatches: saved,
                otherSavedVersions: otherVersions,
                otherQuery: currentOtherQuery,
                resultsIsEmpty: isResultsEmpty,
                revision: snapshot.revision,
                entries: snapshot.entries
            )
            guard !Task.isCancelled else { return }

            let resolvedSongs = LocalLibraryMatchEngine.resolvePlayableMatches(
                candidatePathsByID: batch.songCandidatePathsByID,
                itemsByPath: snapshot.itemsByPath,
                mediaManager: mediaManager
            )
            let resolvedOther = LocalLibraryMatchEngine.resolvePlayableMatches(
                candidatePathsByID: batch.otherCandidatePathsByID,
                itemsByPath: snapshot.itemsByPath,
                mediaManager: mediaManager
            )

            var visibleSaved: [MediaItem] = []
            for path in batch.savedCandidatePaths {
                guard let item = snapshot.itemsByPath[path] else { continue }
                let matchesOfficial = batch.savedMatchesOfficialPaths.contains(path)
                    && mediaManager.isPlayableCachedMediaItem(item)
                if !matchesOfficial {
                    visibleSaved.append(item)
                    if visibleSaved.count >= LookupSavedSongs.maxRows { break }
                }
            }

            let shownAbove = Set(visibleSaved.map(\.relativePath))
            var filteredBySource: [LookupOtherSource: [LookupOtherUpload]] = [:]
            for section in sections {
                filteredBySource[section.source] = section.uploads.filter { upload in
                    guard !shownAbove.isEmpty else { return true }
                    guard let local = resolvedOther[upload.id] else { return true }
                    return !shownAbove.contains(local.relativePath)
                }
            }

            songLocalMatches = resolvedSongs
            otherLocalMatches = resolvedOther
            otherLabelsByID = batch.otherLabelsByID
            visibleSavedSongs = visibleSaved
            savedSharesOfficialPaths = batch.savedSharesOfficialPaths
            filteredOtherUploadsBySource = filteredBySource
            isOtherQueryVersionSearch = batch.isOtherQueryVersionSearch
        }
    }

    @ViewBuilder
    private var savedSongsSection: some View {
        let songs = visibleSavedSongs
        if !songs.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("On your phone")
                    .font(.headline)

                LazyVStack(spacing: 0) {
                    ForEach(songs, id: \.relativePath) { item in
                        savedSongRow(item)
                        if item.relativePath != songs.last?.relativePath {
                            Divider().padding(.leading, 68)
                        }
                    }
                }
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    private func savedSongRow(_ item: MediaItem) -> some View {
        let sharesOfficialName = savedSharesOfficialPaths.contains(item.relativePath)
        let isThisYear = Calendar.current.isDate(item.dateAdded, equalTo: .now, toGranularity: .year)
        let day = Date.FormatStyle.dateTime.month(.abbreviated).day()
        let details = [
            item.hasKnownArtist ? item.displayArtist : item.uploaderName,
            item.formattedDuration,
            "Saved \(item.dateAdded.formatted(isThisYear ? day : day.year()))"
        ].compactMap { $0 }.joined(separator: " • ")
        func play() {
            dismissKeyboard()
            recordCurrentQueryInHistory()
            mediaManager.playFromRow(item, showPlayerSheet: $showPlayerSheet) {
                mediaManager.play(item)
            }
        }

        return HStack(spacing: 8) {
            Button(action: play) {
                HStack(spacing: 12) {
                    MediaArtworkView(
                        item: item,
                        cornerRadius: 8,
                        iconSize: 18
                    )
                    .frame(width: 44, height: 44)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(item.displayTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.green)
                            if sharesOfficialName {
                                Text("Your version")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.green.opacity(0.16), in: Capsule())
                                    .fixedSize()
                            }
                        }
                        Text(details)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            LocalSongMenuButton(item: item, onPlay: play)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    @MainActor
    private func findSavedSongs(for query: String) async -> [LookupSavedSongs.Match] {
        let candidates = mediaManager.items.map(LookupSavedSongs.Candidate.init)
        let search = Task.detached(priority: .userInitiated) {
            LookupSavedSongs.matches(candidates, query: query)
        }
        return await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
    }

    /// Other recordings already known from an earlier search, so both versions show right away.
    @MainActor
    private func knownOtherVersions(for songs: [LookupSongMatch]) -> [String: Set<String>] {
        var known: [String: Set<String>] = [:]
        for song in songs {
            var excluded = Set<String>()
            while let copy = mediaManager.findVerifiedLocalMatch(
                title: song.title,
                artist: song.artistName,
                expectedDuration: TrendingArtistsService.trustworthyExpectedTrackDuration(song.durationSeconds),
                excluding: excluded
            ) {
                let key = LookupSavedSongs.verdictKey(saved: copy, song: song)
                guard let verdict = LookupSavedSongs.knownVerdict(forKey: key), verdict != .same else { break }
                excluded.insert(copy.relativePath)
            }
            if !excluded.isEmpty { known[song.id] = excluded }
        }
        return known
    }

    /// Compares saved copies with the official songs on screen, one at a time. Until a copy is known to be another
    /// recording it counts as the same song, so ordinary results don't jump around.
    @MainActor
    private func checkSavedVersions(of songs: [LookupSongMatch]) {
        versionCheckTask?.cancel()
        guard NetworkStatus.shared.isConnected, !NetworkStatus.shared.isConstrained else { return }
        versionCheckTask = Task(priority: .utility) { @MainActor in
            // Leaves the connection to the first tap and to "Other".
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            for song in songs {
                while !Task.isCancelled, let copy = savedCopyForVersionCheck(of: song) {
                    let verdict = await LookupSavedSongs.compare(saved: copy, with: song)
                    guard !Task.isCancelled else { return }
                    guard verdict != .same,
                          otherSavedVersions[song.id, default: []].insert(copy.relativePath).inserted else { break }
                }
            }
        }
    }

    /// Unofficial uploads, always below the official results and grouped by where they were posted.
    @ViewBuilder
    private var lookupOtherSection: some View {
        // Without a connection there is nothing to find and nowhere for "More" to go.
        if let otherQuery, NetworkStatus.shared.isConnected || !otherSections.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text("Other")
                            .font(.headline)
                        if isSearchingOther {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    Text(isOtherQueryVersionSearch
                        ? "Slowed, sped up and nightcore versions"
                        : "Unofficial and unreleased uploads")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // YouTube and SoundCloud always offer their full search; other sources appear only with a match.
                ForEach(LookupOtherSource.allCases, id: \.self) { source in
                    let uploads = filteredOtherUploadsBySource[source] ?? []
                    if !uploads.isEmpty || source != .internetArchive {
                        lookupOtherSourceCard(source: source, uploads: uploads, query: otherQuery)
                    }
                }
            }
        }
    }

    private func otherSourceColor(_ source: LookupOtherSource) -> Color {
        switch source {
        case .youtube: return .red
        case .soundcloud: return .orange
        case .internetArchive: return .teal
        }
    }

    private func lookupOtherSourceCard(source: LookupOtherSource, uploads: [LookupOtherUpload], query: String) -> some View {
        let tint = otherSourceColor(source)
        return LazyVStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: source.systemImage)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(tint)
                    .frame(width: 26, height: 26)
                    .background(tint.opacity(0.16), in: Circle())
                Text(source.displayName)
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 6)

            ForEach(uploads) { upload in
                lookupOtherRow(upload)
                Divider().padding(.leading, 68)
            }

            Button {
                AppHaptics.selection()
                dismissKeyboard()
                recordCurrentQueryInHistory()
                SystemActionRouter.shared.pendingBrowserURLString = source.searchPageURL(for: query)?.absoluteString
            } label: {
                HStack(spacing: 6) {
                    Text(uploads.isEmpty ? "Search \(source.displayName)" : "More on \(source.displayName)")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.caption.weight(.bold))
                }
                .foregroundStyle(tint)
                .padding(.horizontal, 12)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the full search in the browser")
        }
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func lookupOtherRow(_ upload: LookupOtherUpload) -> some View {
        let precomputedLabels = otherLabelsByID[upload.id]
        let labelTitle = precomputedLabels?.title ?? upload.rawTitle
        let labelArtist = precomputedLabels?.artist ?? upload.uploader
        let localMatch = otherLocalMatches[upload.id]
        let isBusyRow = busyStreamID == upload.id || downloadingIDs.contains(upload.id)
        let details = [
            upload.uploader.isEmpty ? nil : upload.uploader,
            upload.durationSeconds.map { MediaTimeFormatter.format($0) },
            LookupOtherResultsService.playCountText(upload.playCount)
        ].compactMap { $0 }.joined(separator: " • ")

        return HStack(spacing: 8) {
            Button {
                dismissKeyboard()
                recordCurrentQueryInHistory()
                if let localMatch {
                    mediaManager.playFromRow(localMatch, showPlayerSheet: $showPlayerSheet) {
                        mediaManager.play(localMatch)
                    }
                    return
                }
                if busyStreamID == upload.id {
                    showPlayerSheet = true
                    return
                }
                mediaManager.preparePendingRemoteTrack(
                    title: labelTitle,
                    artist: labelArtist,
                    artworkURL: upload.artworkURL,
                    durationSeconds: upload.durationSeconds
                )
                showPlayerSheet = true
                busyStreamID = upload.id
                Task {
                    _ = await trendingService.playArtistTrackAdFree(
                        title: labelTitle,
                        artist: labelArtist,
                        artworkURL: upload.artworkURL,
                        expectedDurationSeconds: upload.durationSeconds,
                        exactUpload: upload
                    )
                    if busyStreamID == upload.id { busyStreamID = nil }
                }
            } label: {
                HStack(spacing: 12) {
                    RemoteArtworkImage(
                        url: upload.artworkURL,
                        targetSize: CGSize(width: 44, height: 44)
                    ) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.secondary.opacity(0.2))
                            .overlay {
                                Image(systemName: "music.note")
                                    .foregroundStyle(.secondary)
                            }
                    }
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(upload.rawTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if localMatch != nil {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            }
                        }
                        Text(details)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            CatalogSongMenuButton(
                title: labelTitle,
                artist: labelArtist,
                artworkURL: upload.artworkURL,
                durationSeconds: upload.durationSeconds,
                localMatch: localMatch,
                isBusy: isBusyRow,
                exactUpload: upload,
                onStartRadio: {
                    dismissKeyboard()
                    guard busyStreamID != upload.id else {
                        showPlayerSheet = true
                        return
                    }
                    showPlayerSheet = true
                    busyStreamID = upload.id
                    Task {
                        _ = await trendingService.startRadioFromCatalogTrack(
                            title: labelTitle,
                            artist: labelArtist,
                            artworkURL: upload.artworkURL,
                            durationSeconds: upload.durationSeconds,
                            exactUpload: upload
                        )
                        if busyStreamID == upload.id { busyStreamID = nil }
                    }
                },
                onGoToArtist: SongMenuArtist.pageName(for: labelArtist).map { page in
                    { navigateToArtistName = page }
                },
                onSaveOffline: {
                    Task {
                        downloadingIDs.insert(upload.id)
                        mediaManager.statusMessage = "Saving Offline: \(labelTitle)"
                        _ = await trendingService.downloadArtistTrackOffline(
                            title: labelTitle,
                            artist: labelArtist,
                            downloader: downloader,
                            expectedDurationSeconds: upload.durationSeconds,
                            exactUpload: upload
                        )
                        downloadingIDs.remove(upload.id)
                    }
                }
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private var lookupArtistsSection: some View {
        if !results.artists.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Artists")
                    .font(.headline)

                LazyVStack(spacing: 0) {
                    ForEach(Array(results.artists.enumerated()), id: \.element.id) { idx, artist in
                        NavigationLink {
                            ArtistProfileView(
                                artistName: artist.name,
                                seedITunesID: artist.iTunesArtistID,
                                seedImageURL: artist.artworkURL,
                                showPlayerSheet: $showPlayerSheet
                            )
                            .onAppear {
                                recordCurrentQueryInHistory()
                                trendingService.recordLookupArtist(artist.name)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                artistAvatar(url: artist.artworkURL, name: artist.name)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(artist.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if let genre = artist.genre, !genre.isEmpty {
                                        Text(genre)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
                        .buttonStyle(.plain)

                        if idx < results.artists.count - 1 {
                            Divider().padding(.leading, 68)
                        }
                    }
                }
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    @ViewBuilder
    private var lookupAlbumsSection: some View {
        if !results.albums.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Albums")
                    .font(.headline)

                LazyVStack(spacing: 0) {
                    ForEach(Array(results.albums.enumerated()), id: \.element.id) { idx, album in
                        NavigationLink {
                            ArtistReleaseDetailView(release: album, showPlayerSheet: $showPlayerSheet)
                                .onAppear { recordCurrentQueryInHistory() }
                        } label: {
                            HStack(spacing: 12) {
                                RemoteArtworkImage(
                                    url: album.artworkURL,
                                    targetSize: CGSize(width: 48, height: 48)
                                ) {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.secondary.opacity(0.2))
                                        .overlay {
                                            Image(systemName: "square.stack")
                                                .foregroundStyle(.secondary)
                                        }
                                }
                                .frame(width: 48, height: 48)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(album.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    let metaParts = [
                                        album.artistName,
                                        album.releaseYearText.isEmpty ? nil : album.releaseYearText,
                                        album.trackCount > 0 ? "\(album.trackCount) songs" : nil
                                    ].compactMap { $0 }
                                    Text(metaParts.joined(separator: " • "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
                        .buttonStyle(.plain)

                        if idx < results.albums.count - 1 {
                            Divider().padding(.leading, 72)
                        }
                    }
                }
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    @ViewBuilder
    private var lookupSongsSection: some View {
        if !results.songs.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Songs")
                    .font(.headline)

                LazyVStack(spacing: 0) {
                    ForEach(Array(results.songs.enumerated()), id: \.element.id) { idx, song in
                        let localMatch = songLocalMatches[song.id]
                        let otherVersions = otherSavedVersions[song.id] ?? []
                        let isBusyRow = busyStreamID == song.id || downloadingIDs.contains(song.id)

                        HStack(spacing: 8) {
                            Button {
                                dismissKeyboard()
                                recordCurrentQueryInHistory()
                                if let localMatch {
                                    mediaManager.playFromRow(localMatch, showPlayerSheet: $showPlayerSheet) {
                                        mediaManager.play(localMatch)
                                    }
                                    return
                                }
                                if busyStreamID == song.id {
                                    showPlayerSheet = true
                                    return
                                }
                                mediaManager.preparePendingRemoteTrack(
                                    title: song.title,
                                    artist: song.artistName,
                                    artworkURL: song.artworkURL,
                                    durationSeconds: song.durationSeconds
                                )
                                showPlayerSheet = true
                                busyStreamID = song.id
                                Task {
                                    _ = await trendingService.playArtistTrackAdFree(
                                        title: song.title,
                                        artist: song.artistName,
                                        artworkURL: song.artworkURL,
                                        expectedDurationSeconds: song.durationSeconds,
                                        exactUpload: song.exactUpload,
                                        otherSavedVersions: otherVersions
                                    )
                                    if busyStreamID == song.id {
                                        busyStreamID = nil
                                    }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    RemoteArtworkImage(
                                        url: song.artworkURL,
                                        targetSize: CGSize(width: 44, height: 44)
                                    ) {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(Color.secondary.opacity(0.2))
                                            .overlay {
                                                Image(systemName: "music.note")
                                                    .foregroundStyle(.secondary)
                                            }
                                    }
                                    .frame(width: 44, height: 44)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 5) {
                                            Text(song.title)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            if localMatch != nil {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.caption2)
                                                    .foregroundStyle(.green)
                                            }
                                        }
                                        let durText = song.durationSeconds.flatMap { $0 > 0 ? MediaTimeFormatter.format($0) : nil }
                                        let sub = [song.artistName, durText].compactMap { $0 }.joined(separator: " • ")
                                        Text(sub)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            CatalogSongMenuButton(
                                title: song.title,
                                artist: song.artistName,
                                artworkURL: song.artworkURL,
                                durationSeconds: song.durationSeconds,
                                localMatch: localMatch,
                                isBusy: isBusyRow,
                                exactUpload: song.exactUpload,
                                otherSavedVersions: otherVersions,
                                onPlayOfficial: { playOfficialVersion(song) },
                                onStartRadio: {
                                    dismissKeyboard()
                                    guard busyStreamID != song.id else {
                                        showPlayerSheet = true
                                        return
                                    }
                                    showPlayerSheet = true
                                    busyStreamID = song.id
                                    Task {
                                        _ = await trendingService.startRadioFromCatalogTrack(
                                            title: song.title,
                                            artist: song.artistName,
                                            artworkURL: song.artworkURL,
                                            durationSeconds: song.durationSeconds,
                                            exactUpload: song.exactUpload
                                        )
                                        if busyStreamID == song.id {
                                            busyStreamID = nil
                                        }
                                    }
                                },
                                onGoToArtist: SongMenuArtist.pageName(for: song.artistName).map { page in
                                    { navigateToArtistName = page }
                                },
                                onSaveOffline: {
                                    Task {
                                        downloadingIDs.insert(song.id)
                                        mediaManager.statusMessage = "Saving Offline: \(song.title)"
                                        _ = await trendingService.downloadArtistTrackOffline(
                                            title: song.title,
                                            artist: song.artistName,
                                            downloader: downloader,
                                            expectedDurationSeconds: song.durationSeconds,
                                            exactUpload: song.exactUpload
                                        )
                                        downloadingIDs.remove(song.id)
                                    }
                                }
                            )
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)

                        if idx < results.songs.count - 1 {
                            Divider().padding(.leading, 68)
                        }
                    }
                }
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    /// Plays what is online now even though a saved copy exists. The saved copy stays as it is.
    private func playOfficialVersion(_ song: LookupSongMatch) {
        dismissKeyboard()
        guard busyStreamID != song.id else {
            showPlayerSheet = true
            return
        }
        let otherVersions = otherSavedVersions[song.id] ?? []
        mediaManager.preparePendingRemoteTrack(
            title: song.title,
            artist: song.artistName,
            artworkURL: song.artworkURL,
            durationSeconds: song.durationSeconds
        )
        showPlayerSheet = true
        busyStreamID = song.id
        Task {
            _ = await trendingService.playArtistTrackAdFree(
                title: song.title,
                artist: song.artistName,
                artworkURL: song.artworkURL,
                expectedDurationSeconds: song.durationSeconds,
                exactUpload: song.exactUpload,
                otherSavedVersions: otherVersions
            )
            if busyStreamID == song.id { busyStreamID = nil }
        }
    }

    private func genreAccentColor(_ name: String) -> Color {
        switch name {
        case "red": return .red
        case "orange": return .orange
        case "purple": return .purple
        case "pink": return .pink
        case "indigo": return .indigo
        case "teal": return .teal
        case "mint": return .mint
        case "cyan": return .cyan
        case "green": return .green
        case "brown": return .brown
        default: return .blue
        }
    }

    private func genreRadioHeroCard(genre: LookupGenreMatch, tracks: [LookupSongMatch]) -> some View {
        let tint = genreAccentColor(genre.accentName)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.white.opacity(0.18))
                        .frame(width: 54, height: 54)
                    Image(systemName: genre.systemImage)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.caption.weight(.bold))
                        Text("GENRE RADIO")
                            .font(.caption2.weight(.heavy))
                            .tracking(0.8)
                    }
                    .foregroundStyle(.white.opacity(0.85))

                    Text("\(genre.displayName) Radio")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Text("\(tracks.count) popular tracks • Endless auto-queue")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                }

                Spacer()
            }

            HStack(spacing: 10) {
                Button {
                    guard !isStartingRadio else { return }
                    dismissKeyboard()
                    AppHaptics.light()
                    recordCurrentQueryInHistory()
                    isStartingRadio = true
                    showPlayerSheet = true
                    let snapshot = tracks
                    Task {
                        _ = await DiscoverQueueService.shared.startGenreRadio(genre: genre, tracks: snapshot)
                        isStartingRadio = false
                    }
                } label: {
                    HStack(spacing: 7) {
                        if isStartingRadio {
                            ProgressView()
                                .tint(tint)
                                .scaleEffect(0.85)
                        } else {
                            Image(systemName: "play.fill")
                        }
                        Text("Play \(genre.displayName) Radio")
                            .font(.subheadline.weight(.bold))
                    }
                    .foregroundStyle(tint)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isStartingRadio)

                Button {
                    dismissKeyboard()
                    AppHaptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        displayedGenreTracks.shuffle()
                    }
                } label: {
                    Image(systemName: "shuffle")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Shuffle Genre Songs")
            }
        }
        .padding(16)
        .background(
            LinearGradient(
                colors: [tint, tint.opacity(0.72), Color.black.opacity(0.65)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .shadow(color: tint.opacity(0.28), radius: 12, y: 5)
    }

    private func genrePopularSongsSection(genre: LookupGenreMatch, tracks: [LookupSongMatch]) -> some View {
        let previewTracks = Array(tracks.prefix(20))
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Popular \(genre.displayName) Songs")
                    .font(.headline)
                Spacer()
                Button {
                    dismissKeyboard()
                    AppHaptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        displayedGenreTracks.shuffle()
                    }
                } label: {
                    Label("Mix", systemImage: "shuffle")
                        .font(.caption.weight(.semibold))
                }
            }

            LazyVStack(spacing: 0) {
                ForEach(Array(previewTracks.enumerated()), id: \.element.id) { idx, song in
                    let localMatch = songLocalMatches[song.id]
                    let isBusyRow = busyStreamID == song.id || downloadingIDs.contains(song.id)

                    HStack(spacing: 8) {
                        Button {
                            dismissKeyboard()
                            AppHaptics.selection()
                            recordCurrentQueryInHistory()
                            if busyStreamID == song.id {
                                showPlayerSheet = true
                                return
                            }
                            showPlayerSheet = true
                            busyStreamID = song.id
                            let snapshot = tracks
                            Task {
                                _ = await DiscoverQueueService.shared.startGenreRadio(
                                    genre: genre,
                                    tracks: snapshot,
                                    startAt: idx
                                )
                                if busyStreamID == song.id {
                                    busyStreamID = nil
                                }
                            }
                        } label: {
                            HStack(spacing: 12) {
                                RemoteArtworkImage(
                                    url: song.artworkURL,
                                    targetSize: CGSize(width: 44, height: 44)
                                ) {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.secondary.opacity(0.2))
                                        .overlay {
                                            Image(systemName: "music.note")
                                                .foregroundStyle(.secondary)
                                        }
                                }
                                .frame(width: 44, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 5) {
                                        Text(song.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        if localMatch != nil {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.caption2)
                                                .foregroundStyle(.green)
                                        }
                                    }
                                    let durText = song.durationSeconds.flatMap { $0 > 0 ? MediaTimeFormatter.format($0) : nil }
                                    let sub = [song.artistName, durText].compactMap { $0 }.joined(separator: " • ")
                                    Text(sub)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        CatalogSongMenuButton(
                            title: song.title,
                            artist: song.artistName,
                            artworkURL: song.artworkURL,
                            durationSeconds: song.durationSeconds,
                            localMatch: localMatch,
                            isBusy: isBusyRow,
                            onStartRadio: {
                                dismissKeyboard()
                                guard busyStreamID != song.id else {
                                    showPlayerSheet = true
                                    return
                                }
                                showPlayerSheet = true
                                busyStreamID = song.id
                                Task {
                                    _ = await trendingService.startRadioFromCatalogTrack(
                                        title: song.title,
                                        artist: song.artistName,
                                        artworkURL: song.artworkURL,
                                        durationSeconds: song.durationSeconds
                                    )
                                    if busyStreamID == song.id {
                                        busyStreamID = nil
                                    }
                                }
                            },
                            onGoToArtist: SongMenuArtist.pageName(for: song.artistName).map { page in
                                { navigateToArtistName = page }
                            },
                            onSaveOffline: {
                                Task {
                                    downloadingIDs.insert(song.id)
                                    mediaManager.statusMessage = "Saving Offline: \(song.title)"
                                    _ = await trendingService.downloadArtistTrackOffline(
                                        title: song.title,
                                        artist: song.artistName,
                                        downloader: downloader,
                                        expectedDurationSeconds: song.durationSeconds
                                    )
                                    downloadingIDs.remove(song.id)
                                }
                            }
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)

                    if idx < previewTracks.count - 1 {
                        Divider().padding(.leading, 68)
                    }
                }
            }
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func artistAvatar(url: URL?, name: String) -> some View {
        RemoteArtworkImage(
            url: url,
            targetSize: CGSize(width: 44, height: 44)
        ) {
            Circle()
                .fill(Color.accentColor.opacity(0.18))
                .overlay {
                    Text(String(name.prefix(1)).uppercased())
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Color.accentColor)
                }
        }
        .frame(width: 44, height: 44)
        .clipShape(Circle())
    }

    private func recordCurrentQueryInHistory() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2 {
            searchHistory.record(trimmed)
        }
    }

    private func scheduleSearch(for text: String, immediate: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNoResults = results.isEmpty && otherSections.isEmpty && visibleSavedSongs.isEmpty
        if trimmed == activeQuery && !trimmed.isEmpty {
            guard immediate && (hasNoResults || searchFailedOffline) else {
                return
            }
        }
        searchTask?.cancel()
        searchTask = nil
        versionCheckTask?.cancel()
        versionCheckTask = nil
        isSearchingOther = false
        searchWasInterrupted = false
        guard trimmed.count >= 2 else {
            activeQuery = ""
            isSearching = false
            searchFailedOffline = false
            results = LookupCatalogResults(artists: [], albums: [], songs: [])
            displayedGenreTracks = []
            otherSections = []
            otherQuery = nil
            savedMatches = []
            otherSavedVersions = [:]
            songLocalMatches = [:]
            otherLocalMatches = [:]
            otherLabelsByID = [:]
            visibleSavedSongs = []
            savedSharesOfficialPaths = []
            filteredOtherUploadsBySource = [:]
            isOtherQueryVersionSearch = false
            return
        }
        activeQuery = trimmed
        searchFailedOffline = false
        isSearching = true
        searchTask = Task {
            if !immediate {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard !Task.isCancelled else { return }
            // "blinding lights slowed" gets "Other" on its own; official results return only if that finds nothing.
            let isVersionSearch = LookupOtherResultsService.isVersionSearch(trimmed)
            async let savedSearch = findSavedSongs(for: trimmed)
            if isVersionSearch {
                let saved = await savedSearch
                guard !Task.isCancelled else { return }
                savedMatches = saved
                results = LookupCatalogResults(artists: [], albums: [], songs: [])
                displayedGenreTracks = []
                scheduleMatchRefresh()
                await searchOther(query: trimmed, officialSongs: [])
                guard !Task.isCancelled, otherSections.isEmpty else { return }
                isSearching = true
            }
            let found = await trendingService.searchCatalog(query: trimmed)
            let saved = await savedSearch
            guard !Task.isCancelled else { return }
            savedMatches = saved
            otherSavedVersions = knownOtherVersions(for: found.songs)
            results = found
            displayedGenreTracks = found.genreTracks
            searchFailedOffline = found.isEmpty && !NetworkStatus.shared.isConnected
            isSearching = false
            // A genre name such as "Rock" isn't a song search, so unofficial uploads would only be noise.
            let showsOther = found.genreMatch == nil
            otherSections = []
            otherQuery = showsOther ? trimmed : nil
            isSearchingOther = showsOther && !isVersionSearch
            scheduleMatchRefresh()
            // Speculatively pre-warm the top 2 visible Lookup / Genre songs so tapping them is nearly instant on 5G.
            let warmSource = !found.genreTracks.isEmpty ? found.genreTracks : found.songs
            let toWarm = warmSource.prefix(2).map { ($0.title, $0.artistName, $0.durationSeconds) }
            trendingService.prewarmTopTracks(toWarm)
            checkSavedVersions(of: found.songs)

            guard isSearchingOther else { return }
            // Runs only after the official results are on screen, and waits out further typing.
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await searchOther(query: trimmed, officialSongs: found.songs)
        }
    }

    @MainActor
    private func searchOther(query: String, officialSongs: [LookupSongMatch]) async {
        otherSections = []
        otherQuery = query
        isSearchingOther = true
        isSearching = false
        scheduleMatchRefresh()
        await LookupOtherResultsService.search(query: query, officialSongs: officialSongs, onOfficialSongs: { songs in
            guard !Task.isCancelled else { return }
            results = results.addingOfficialUploads(songs, query: query)
            scheduleMatchRefresh()
            checkSavedVersions(of: results.songs)
        }) { sections in
            guard !Task.isCancelled else { return }
            otherSections = sections
            scheduleMatchRefresh()
        }
        guard !Task.isCancelled else { return }
        isSearchingOther = false
        if results.isEmpty && otherSections.isEmpty && !NetworkStatus.shared.isConnected {
            searchFailedOffline = true
        }
    }
}

// MARK: - Hoisted Screen-Level "New Playlist" Alert Presenter for CatalogSongMenuButton

struct CatalogNewPlaylistRequest: Identifiable {
    let id = UUID()
    let title: String
    let artist: String
    let durationSeconds: Double?
    let localMatch: MediaItem?
    let exactUpload: LookupOtherUpload?
}

@Observable
final class CatalogNewPlaylistPresenter {
    var pendingRequest: CatalogNewPlaylistRequest?
    var playlistName: String = ""

    func present(_ request: CatalogNewPlaylistRequest) {
        playlistName = ""
        pendingRequest = request
    }

    static func commitCreateAndAdd(
        name rawName: String,
        request: CatalogNewPlaylistRequest,
        mediaManager: MediaManager,
        trendingService: TrendingArtistsService,
        downloader: WebMediaDownloader
    ) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if let localMatch = request.localMatch {
            mediaManager.createPlaylist(name: name, initialPaths: [localMatch.relativePath])
            return
        }
        guard NetworkStatus.shared.isConnected else {
            mediaManager.errorMessage = "You're offline. Connect to save \"\(request.title)\" into a new playlist."
            return
        }
        if let created = mediaManager.createPlaylist(name: name) {
            mediaManager.statusMessage = "Adding to \"\(created.name)\": \(request.title)"
            Task { @MainActor in
                _ = await trendingService.downloadArtistTrackOffline(
                    title: request.title,
                    artist: request.artist,
                    downloader: downloader,
                    targetPlaylistID: created.id,
                    expectedDurationSeconds: request.durationSeconds,
                    exactUpload: request.exactUpload
                )
            }
        }
    }

    /// Fallback alert presenter used only when `CatalogSongMenuButton` is rendered inside a screen
    /// that did not mount `.catalogNewPlaylistHost()` (e.g. external sheet views).
    static func presentFallbackAlert(
        for request: CatalogNewPlaylistRequest,
        mediaManager: MediaManager,
        trendingService: TrendingArtistsService,
        downloader: WebMediaDownloader
    ) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
              let rootVC = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
            return
        }
        var topVC = rootVC
        while let presented = topVC.presentedViewController {
            topVC = presented
        }
        let alert = UIAlertController(
            title: "New Playlist",
            message: "Enter a name for your new offline playlist.",
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.placeholder = "Playlist name"
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Create & Add", style: .default) { [weak alert] _ in
            let entered = alert?.textFields?.first?.text ?? ""
            Self.commitCreateAndAdd(
                name: entered,
                request: request,
                mediaManager: mediaManager,
                trendingService: trendingService,
                downloader: downloader
            )
        })
        topVC.present(alert, animated: true)
    }
}

private struct CatalogNewPlaylistHostModifier: ViewModifier {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(TrendingArtistsService.self) private var trendingService
    @Environment(WebMediaDownloader.self) private var downloader

    @State private var presenter = CatalogNewPlaylistPresenter()

    private var isPresented: Binding<Bool> {
        Binding(
            get: { presenter.pendingRequest != nil },
            set: { if !$0 { presenter.pendingRequest = nil } }
        )
    }

    func body(content: Content) -> some View {
        content
            .environment(presenter)
            .alert("New Playlist", isPresented: isPresented, presenting: presenter.pendingRequest) { request in
                TextField("Playlist name", text: $presenter.playlistName)
                Button("Cancel", role: .cancel) {
                    presenter.playlistName = ""
                }
                Button("Create & Add") {
                    let entered = presenter.playlistName
                    presenter.playlistName = ""
                    CatalogNewPlaylistPresenter.commitCreateAndAdd(
                        name: entered,
                        request: request,
                        mediaManager: mediaManager,
                        trendingService: trendingService,
                        downloader: downloader
                    )
                }
            } message: { _ in
                Text("Enter a name for your new offline playlist.")
            }
    }
}

extension View {
    /// Mounts a single screen-level `"New Playlist"` alert host for all `CatalogSongMenuButton` rows within this view.
    func catalogNewPlaylistHost() -> some View {
        modifier(CatalogNewPlaylistHostModifier())
    }
}

/// Reusable Apple Music-style 3-dot (`...`) menu for online catalog songs in Lookup, Genre Radio,
/// Artist Profile Top Songs, and Album Tracklists.
struct CatalogSongMenuButton: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(TrendingArtistsService.self) private var trendingService
    @Environment(WebMediaDownloader.self) private var downloader
    @Environment(CatalogNewPlaylistPresenter.self) private var newPlaylistPresenter: CatalogNewPlaylistPresenter?

    let title: String
    let artist: String
    let artworkURL: URL?
    let durationSeconds: Double?
    let localMatch: MediaItem?
    let isBusy: Bool
    /// Set for uploads in Lookup's "Other" section, so every action uses that upload and not a lookalike.
    var exactUpload: LookupOtherUpload? = nil
    /// Saved songs with this name that are another recording, so no action here picks one of them.
    var otherSavedVersions: Set<String> = []
    var onPlayOfficial: (() -> Void)? = nil
    let onStartRadio: () -> Void
    let onGoToArtist: (() -> Void)?
    let onSaveOffline: () -> Void

    private var resolvedVideoID: String? {
        exactUpload?.source == .youtube ? exactUpload?.uploadID : nil
    }

    private var resolvedArtworkURLString: String? {
        (artworkURL ?? exactUpload?.artworkURL)?.absoluteString
    }

    var body: some View {
        Group {
            if isBusy {
                ProgressView()
                    .scaleEffect(0.8)
                    .frame(width: 34, height: 34)
            } else {
                Menu {
                    if localMatch != nil, let onPlayOfficial {
                        Button {
                            AppHaptics.selection()
                            onPlayOfficial()
                        } label: {
                            Text("Play the official version")
                            Text("Tapping the song plays your saved copy")
                            Image(systemName: "play.circle")
                        }
                        Divider()
                    }

                    Button {
                        AppHaptics.selection()
                        trendingService.queueCatalogTrack(
                            title: title,
                            artist: artist,
                            playNext: true,
                            downloader: downloader,
                            expectedDurationSeconds: durationSeconds,
                            exactUpload: exactUpload,
                            otherSavedVersions: otherSavedVersions,
                            artworkURL: artworkURL
                        )
                    } label: {
                        Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }

                    Button {
                        AppHaptics.selection()
                        trendingService.queueCatalogTrack(
                            title: title,
                            artist: artist,
                            playNext: false,
                            downloader: downloader,
                            expectedDurationSeconds: durationSeconds,
                            exactUpload: exactUpload,
                            otherSavedVersions: otherSavedVersions,
                            artworkURL: artworkURL
                        )
                    } label: {
                        Label("Add to Queue", systemImage: "text.append")
                    }

                    Button {
                        AppHaptics.selection()
                        onStartRadio()
                    } label: {
                        Label("Start Radio", systemImage: "dot.radiowaves.left.and.right")
                    }

                    Divider()

                    if let localMatch {
                        let isFav = mediaManager.isFavorite(localMatch)
                        Button {
                            AppHaptics.selection()
                            mediaManager.toggleFavorite(localMatch)
                        } label: {
                            Label(isFav ? "Remove Favorite" : "Favorite", systemImage: isFav ? "heart.slash" : "heart")
                        }
                    } else {
                        let isLiked = mediaManager.isStreamLiked(
                            title: title,
                            artist: artist,
                            videoID: resolvedVideoID
                        )
                        Button {
                            AppHaptics.selection()
                            mediaManager.toggleStreamLike(
                                title: title,
                                artist: artist,
                                videoID: resolvedVideoID,
                                durationSeconds: durationSeconds,
                                artworkURLString: resolvedArtworkURLString
                            )
                        } label: {
                            Label(isLiked ? "Remove Favorite" : "Favorite", systemImage: isLiked ? "heart.slash" : "heart")
                        }
                    }

                    if localMatch != nil {
                        Label("Saved Offline", systemImage: "checkmark.circle.fill")
                    } else {
                        Button {
                            AppHaptics.selection()
                            onSaveOffline()
                        } label: {
                            Label("Save Offline", systemImage: "arrow.down.circle")
                        }
                    }

                    Menu {
                        Button {
                            AppHaptics.selection()
                            let request = CatalogNewPlaylistRequest(
                                title: title,
                                artist: artist,
                                durationSeconds: durationSeconds,
                                localMatch: localMatch,
                                exactUpload: exactUpload
                            )
                            if let presenter = newPlaylistPresenter {
                                presenter.present(request)
                            } else {
                                CatalogNewPlaylistPresenter.presentFallbackAlert(
                                    for: request,
                                    mediaManager: mediaManager,
                                    trendingService: trendingService,
                                    downloader: downloader
                                )
                            }
                        } label: {
                            Label("New Playlist...", systemImage: "plus")
                        }

                        if !mediaManager.playlists.isEmpty {
                            Divider()
                            ForEach(mediaManager.playlists) { playlist in
                                let alreadyIn = localMatch.map { mediaManager.playlistContains($0, in: playlist) } ?? false
                                Button {
                                    if let localMatch {
                                        if alreadyIn {
                                            mediaManager.remove(localMatch, from: playlist)
                                        } else {
                                            mediaManager.add(localMatch, to: playlist)
                                        }
                                    } else {
                                        mediaManager.statusMessage = "Adding to \"\(playlist.name)\": \(title)"
                                        Task {
                                            _ = await trendingService.downloadArtistTrackOffline(
                                                title: title,
                                                artist: artist,
                                                downloader: downloader,
                                                targetPlaylistID: playlist.id,
                                                expectedDurationSeconds: durationSeconds,
                                                exactUpload: exactUpload
                                            )
                                        }
                                    }
                                } label: {
                                    Label(playlist.name, systemImage: alreadyIn ? "checkmark" : "plus")
                                }
                            }
                        }
                    } label: {
                        Label("Add to Playlist", systemImage: "text.badge.plus")
                    }

                    if let onGoToArtist {
                        Divider()
                        Button {
                            AppHaptics.selection()
                            onGoToArtist()
                        } label: {
                            Label("Go to Artist", systemImage: "person.crop.circle")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("More options for \(title)")
            }
        }
    }
}
