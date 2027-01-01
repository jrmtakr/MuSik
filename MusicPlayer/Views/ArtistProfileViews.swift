import SwiftUI

struct ArtistProfileView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(WebMediaDownloader.self) private var downloader
    @Environment(ListeningWrappedService.self) private var wrapped
    @Environment(TrendingArtistsService.self) private var trendingService

    let artistName: String
    var seedITunesID: Int? = nil
    var seedDeezerID: Int? = nil
    var seedImageURL: URL? = nil
    var showPlayerSheet: Binding<Bool>? = nil

    @State private var profile: ArtistProfileBundle?
    @State private var isLoading = true
    @State private var downloadingKeys: Set<String> = []
    @State private var busyStreamKey: String?
    @State private var localPlayerSheet = false
    @State private var songQuery = ""
    @State private var songSearch = ArtistSongSearchModel()
    @FocusState private var isSongSearchFocused: Bool

    private static let songSearchAnchor = "artistSongSearch"

    private var isSearchingSongs: Bool {
        !songQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var playerSheetBinding: Binding<Bool> {
        showPlayerSheet ?? $localPlayerSheet
    }

    private var offlineArtistTracks: [MediaItem] {
        let targetKey = ArtistDatabase.normalizeLookupKey(profile?.canonicalName ?? artistName)
        guard !targetKey.isEmpty else { return [] }
        return mediaManager.items.filter { item in
            let assessment = wrapped.assessItem(item, metadataByPath: mediaManager.customMetadataByPath)
            return ArtistDatabase.normalizeLookupKey(assessment.artist) == targetKey
        }
    }

    private var currentYearStats: WrappedArtistRanking? {
        let _ = wrapped.lastUpdatedTick
        let year = Calendar.current.component(.year, from: .now)
        let targetKey = ArtistDatabase.normalizeLookupKey(profile?.canonicalName ?? artistName)
        return wrapped.report(forYear: year).allArtists.first { $0.normalizedKey == targetKey }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if let profile {
                        ArtistHeroBannerView(
                            profile: profile,
                            offlineCount: offlineArtistTracks.count,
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
                        ContentUnavailableView(
                            "Artist Profile Unavailable",
                            systemImage: "music.mic",
                            description: Text("Check your internet connection to load \(artistName)'s catalog.")
                        )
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
        .onChange(of: artistName) {
            songQuery = ""
        }
        .onDisappear {
            songSearch.cancel()
        }
        .applyAppTheme()
        .navigationTitle(profile?.canonicalName ?? artistName)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: artistName) {
            isLoading = true
            profile = await trendingService.loadArtistProfile(
                artistName: artistName,
                seedITunesID: seedITunesID,
                seedDeezerID: seedDeezerID,
                seedImageURL: seedImageURL
            )
            isLoading = false
        }
        .sheet(isPresented: $localPlayerSheet) {
            if showPlayerSheet == nil {
                NowPlayingView()
            }
        }
    }

    @ViewBuilder
    private func profileSections(profile: ArtistProfileBundle) -> some View {
        personalStatsSection(profile: profile)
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
                        // Songs that only feature this artist are found under the main artist's name.
                        songRow(
                            song,
                            number: idx + 1,
                            artist: ArtistDatabase.areArtistsCompatible(song.artistName, profile.canonicalName)
                                ? profile.canonicalName
                                : song.artistName
                        )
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
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
            }
        }
    }

    @ViewBuilder
    private func personalStatsSection(profile: ArtistProfileBundle) -> some View {
        if currentYearStats != nil || !offlineArtistTracks.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if let stats = currentYearStats {
                    let year = Calendar.current.component(.year, from: .now)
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

                if !offlineArtistTracks.isEmpty {
                    Text("\(offlineArtistTracks.count) Offline \(offlineArtistTracks.count == 1 ? "Track" : "Tracks") in Your Library")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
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
        let localMatch = offlineMatch(
            title: song.title,
            artist: artist,
            expectedDuration: song.durationSeconds
        )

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
                    AsyncImage(url: song.artworkURL) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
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

    private func offlineMatch(title: String, artist: String?, expectedDuration: Double?) -> MediaItem? {
        mediaManager.findVerifiedLocalMatch(
            title: title,
            artist: artist,
            expectedDuration: TrendingArtistsService.trustworthyExpectedTrackDuration(expectedDuration)
        )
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
            return
        }
        let targetSong = shuffled ? profile.topSongs.randomElement() : profile.topSongs.first
        if let targetSong {
            await streamSongAdFree(targetSong)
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

// MARK: - Apple Music-Style Section Views

private struct ArtistHeroBannerView: View {
    let profile: ArtistProfileBundle
    let offlineCount: Int
    let onPlayTop: () -> Void
    let onShuffleTop: () -> Void

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            AsyncImage(url: profile.heroImageURL) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFill()
                default:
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

                    Button(action: onShuffleTop) {
                        Label("Shuffle", systemImage: "shuffle")
                            .font(.subheadline.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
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
                    AsyncImage(url: release.artworkURL) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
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
                HStack(alignment: .top, spacing: 14) {
                    ForEach(releases) { rel in
                        NavigationLink {
                            ArtistReleaseDetailView(release: rel, showPlayerSheet: showPlayerSheet)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                AsyncImage(url: rel.artworkURL) { img in
                                    img.resizable().scaledToFill()
                                } placeholder: {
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
                HStack(alignment: .top, spacing: 14) {
                    ForEach(videos) { mv in
                        let isBusy = busyVideoID == "mv-\(mv.trackId)"
                        Button {
                            onPlayVideo(mv)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                ZStack {
                                    AsyncImage(url: mv.artworkURL) { img in
                                        img.resizable().scaledToFill()
                                    } placeholder: {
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
                HStack(alignment: .top, spacing: 16) {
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
                                AsyncImage(url: sim.imageURL) { img in
                                    img.resizable().scaledToFill()
                                } placeholder: {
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
    @State private var isSavingRelease = false
    @State private var saveProgressText = ""
    @State private var busyTrackKey: String?
    @State private var navigateToArtistName: String?
    @State private var localPlayerSheet = false

    private var playerSheetBinding: Binding<Bool> {
        showPlayerSheet ?? $localPlayerSheet
    }

    private func goToArtist(_ name: String) -> (() -> Void)? {
        guard let page = SongMenuArtist.pageName(for: name) else { return nil }
        return { navigateToArtistName = page }
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    AsyncImage(url: release.artworkURL) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.secondary.opacity(0.2))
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

                    Button {
                        Task { await saveEntireReleaseOffline() }
                    } label: {
                        HStack {
                            if isSavingRelease {
                                ProgressView()
                                    .padding(.trailing, 4)
                                Text(saveProgressText)
                            } else {
                                Label("Save Release to Offline Playlist", systemImage: "arrow.down.circle.fill")
                            }
                        }
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(isSavingRelease || tracks.isEmpty)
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
                    Text("No tracklist metadata available.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(tracks) { track in
                        let localMatch = offlineTrackMatch(for: track)
                        HStack(spacing: 12) {
                            Button {
                                if let localMatch {
                                    mediaManager.playFromRow(localMatch, showPlayerSheet: playerSheetBinding) {
                                        mediaManager.play(localMatch)
                                    }
                                    return
                                }
                                if busyTrackKey == track.id {
                                    playerSheetBinding.wrappedValue = true
                                    return
                                }
                                let trackArtist = track.artistName.isEmpty ? release.artistName : track.artistName
                                mediaManager.preparePendingRemoteTrack(
                                    title: track.title,
                                    artist: trackArtist,
                                    artworkURL: release.artworkURL,
                                    durationSeconds: track.durationSeconds
                                )
                                playerSheetBinding.wrappedValue = true
                                busyTrackKey = track.id
                                Task {
                                    _ = await trendingService.playArtistTrackAdFree(
                                        title: track.title,
                                        artist: trackArtist,
                                        artworkURL: release.artworkURL,
                                        expectedDurationSeconds: track.durationSeconds
                                    )
                                    if busyTrackKey == track.id {
                                        busyTrackKey = nil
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

                            let resolvedTrackArtist = track.artistName.isEmpty ? release.artistName : track.artistName
                            CatalogSongMenuButton(
                                title: track.title,
                                artist: resolvedTrackArtist,
                                artworkURL: release.artworkURL,
                                durationSeconds: track.durationSeconds,
                                localMatch: localMatch,
                                isBusy: busyTrackKey == track.id,
                                onStartRadio: {
                                    guard busyTrackKey != track.id else {
                                        playerSheetBinding.wrappedValue = true
                                        return
                                    }
                                    playerSheetBinding.wrappedValue = true
                                    busyTrackKey = track.id
                                    Task {
                                        _ = await trendingService.startRadioFromCatalogTrack(
                                            title: track.title,
                                            artist: resolvedTrackArtist,
                                            artworkURL: release.artworkURL,
                                            durationSeconds: track.durationSeconds
                                        )
                                        if busyTrackKey == track.id {
                                            busyTrackKey = nil
                                        }
                                    }
                                },
                                onGoToArtist: goToArtist(resolvedTrackArtist),
                                onSaveOffline: {
                                    Task {
                                        busyTrackKey = track.id
                                        mediaManager.statusMessage = "Saving Offline: \(track.title)"
                                        _ = await trendingService.downloadArtistTrackOffline(
                                            title: track.title,
                                            artist: resolvedTrackArtist,
                                            downloader: downloader,
                                            expectedDurationSeconds: track.durationSeconds
                                        )
                                        if busyTrackKey == track.id {
                                            busyTrackKey = nil
                                        }
                                    }
                                }
                            )
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .applyAppTheme()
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
        .task(id: release.collectionId) {
            isLoadingTracks = true
            tracks = await trendingService.fetchReleaseTracks(for: release)
            isLoadingTracks = false
            let toWarm = tracks.prefix(2).map {
                ($0.title, $0.artistName.isEmpty ? release.artistName : $0.artistName, $0.durationSeconds)
            }
            trendingService.prewarmTopTracks(toWarm)
        }
    }

    private func offlineTrackMatch(for track: ArtistReleaseTrackItem) -> MediaItem? {
        let trackArtist = track.artistName.isEmpty ? release.artistName : track.artistName
        return mediaManager.findVerifiedLocalMatch(
            title: track.title,
            artist: trackArtist,
            expectedDuration: TrendingArtistsService.trustworthyExpectedTrackDuration(track.durationSeconds)
        )
    }

    private func saveEntireReleaseOffline() async {
        guard !tracks.isEmpty else { return }
        isSavingRelease = true
        let playlistName = "\(release.artistName) - \(release.title)"
        let targetPlaylist = mediaManager.createPlaylist(name: playlistName)
        var saved = 0
        for (idx, tr) in tracks.enumerated() {
            saveProgressText = "Downloading \(idx + 1)/\(tracks.count): \(tr.title)"
            let item = await trendingService.downloadArtistTrackOffline(
                title: tr.title,
                artist: tr.artistName.isEmpty ? release.artistName : tr.artistName,
                downloader: downloader,
                targetPlaylistID: targetPlaylist?.id,
                expectedDurationSeconds: tr.durationSeconds
            )
            if item != nil { saved += 1 }
        }
        isSavingRelease = false
        saveProgressText = ""
        mediaManager.statusMessage = "Saved \(saved)/\(tracks.count) tracks to \"\(playlistName)\""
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

    private var filteredRecords: [DiscoveredArtistRecord] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trendingService.artists.filter { rec in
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

            if filteredRecords.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No Trending Artists Yet", systemImage: "sparkles")
                    } description: {
                        Text("Tap Refresh Now to scan TikTok, Instagram Reels & Charts and build profiles.")
                    } actions: {
                        Button("Refresh Trending Now") {
                            Task { await trendingService.refreshTrendingArtists(force: true) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .listRowBackground(Color.clear)
                }
            } else {
                Section("Trending & Discovered Profiles (\(filteredRecords.count))") {
                    ForEach(filteredRecords) { rec in
                        NavigationLink {
                            ArtistProfileView(
                                artistName: rec.canonicalName,
                                seedITunesID: rec.iTunesArtistID,
                                seedDeezerID: rec.deezerArtistID,
                                seedImageURL: rec.imageURL,
                                showPlayerSheet: showPlayerSheet
                            )
                        } label: {
                            HStack(spacing: 12) {
                                AsyncImage(url: rec.imageURL) { img in
                                    img.resizable().scaledToFill()
                                } placeholder: {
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
        .applyAppTheme()
        .navigationTitle("Trending Artists")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search trending artists or songs")
        .task {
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
    /// Saved songs that match the search, best first. Rows already shown under Songs are left out when drawing.
    @State private var savedMatches: [LookupSavedSongs.Match] = []
    /// By official song id: the paths of saved songs that share its name but are another recording.
    @State private var otherSavedVersions: [String: Set<String>] = [:]
    @State private var versionCheckTask: Task<Void, Never>?
    /// The search the "Other" section belongs to; nil while it doesn't apply (no search, or a genre search).
    @State private var otherQuery: String?
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var busySongID: String?
    @State private var isStartingRadio = false
    @State private var displayedGenreTracks: [LookupSongMatch] = []
    @State private var navigateToArtistName: String?
    @State private var searchHistory = SongSearchHistoryStore.shared
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(spacing: 8) {
                        searchBar

                        let historyMatches = searchHistory.filtered(matching: query)
                        if isSearchFocused && !historyMatches.isEmpty {
                            SearchHistoryDropdownView(
                                entries: Array(historyMatches.prefix(6)),
                                onSelect: { pastQuery in
                                    query = pastQuery
                                    isSearchFocused = false
                                    searchHistory.record(pastQuery)
                                    scheduleSearch(for: pastQuery, immediate: true)
                                },
                                onDelete: { pastQuery in
                                    searchHistory.remove(pastQuery)
                                }
                            )
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }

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
                        VStack(spacing: 10) {
                            Image(systemName: "magnifyingglass")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                            Text("No matches for \"\(trimmed)\"")
                                .font(.subheadline.weight(.semibold))
                            NavigationLink {
                                ArtistProfileView(artistName: trimmed, showPlayerSheet: $showPlayerSheet)
                            } label: {
                                Label("Open \"\(trimmed)\" Artist Profile", systemImage: "person.crop.circle")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 36)
                        lookupOtherSection
                    } else {
                        liveResultsContent
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Lookup")
            .miniPlayerInset(showPlayerSheet: $showPlayerSheet)
            .task {
                if trendingService.artists.isEmpty {
                    _ = await trendingService.refreshTrendingArtists(force: false)
                }
            }
            .onChange(of: query) { _, newValue in
                scheduleSearch(for: newValue)
            }
            .onDisappear {
                searchTask?.cancel()
                searchTask = nil
                versionCheckTask?.cancel()
                versionCheckTask = nil
                if isSearching || isSearchingOther {
                    isSearching = false
                    isSearchingOther = false
                    activeQuery = ""
                }
            }
            .songMenuHost(openArtistPage: { navigateToArtistName = $0 })
            .navigationDestination(item: $navigateToArtistName) { artistName in
                ArtistProfileView(artistName: artistName, showPlayerSheet: $showPlayerSheet)
                    .onAppear { trendingService.recordLookupArtist(artistName) }
            }
        }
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
                        isSearchFocused = false
                        searchHistory.record(query)
                        scheduleSearch(for: query, immediate: true)
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                        results = LookupCatalogResults(artists: [], albums: [], songs: [])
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
                    query = ""
                    results = LookupCatalogResults(artists: [], albums: [], songs: [])
                    isSearchFocused = false
                }
                .font(.subheadline.weight(.medium))
            }
        }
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
                    HStack(spacing: 8) {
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
                HStack(spacing: 8) {
                    ForEach(LookupGenreCatalog.quickBrowseGenres) { genre in
                        Button {
                            AppHaptics.selection()
                            query = genre.displayName
                            isSearchFocused = false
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

        if !trendingService.artists.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Trending Artists")
                    .font(.headline)

                VStack(spacing: 0) {
                    ForEach(Array(trendingService.artists.prefix(15).enumerated()), id: \.element.id) { idx, artist in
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
                        .buttonStyle(.plain)

                        if idx < min(trendingService.artists.count, 15) - 1 {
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

    // MARK: On your phone

    /// The saved copy that a tap on an official song plays. Copies found to be another recording don't count.
    private func savedCopy(of song: LookupSongMatch, in candidates: [MediaItem]? = nil) -> MediaItem? {
        if let upload = song.exactUpload, let copy = LookupOtherResultsService.savedCopy(of: upload),
           candidates?.contains(where: { $0.relativePath == copy.relativePath }) ?? true {
            return copy
        }
        return mediaManager.findVerifiedLocalMatch(
            title: song.title,
            artist: song.artistName,
            expectedDuration: TrendingArtistsService.trustworthyExpectedTrackDuration(song.durationSeconds),
            excluding: otherSavedVersions[song.id] ?? [],
            in: candidates
        )
    }

    /// Saved songs that the official results don't already show. An artist search that found something lists only
    /// the saved songs whose title fits, so it doesn't fill up with the artist's saved songs.
    private var visibleSavedSongs: [MediaItem] {
        guard !savedMatches.isEmpty, displayedGenreTracks.isEmpty else { return [] }
        let paths = savedMatches.filter { $0.isNamedByTitle || results.isEmpty }.map(\.path)
        guard !paths.isEmpty else { return [] }
        let itemsByPath = Dictionary(
            mediaManager.items.lazy.filter { paths.contains($0.relativePath) }.map { ($0.relativePath, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let missing = paths.compactMap { itemsByPath[$0] }.filter { item in
            !results.songs.contains { savedCopy(of: $0, in: [item]) != nil }
        }
        return Array(missing.prefix(LookupSavedSongs.maxRows))
    }

    @ViewBuilder
    private var savedSongsSection: some View {
        let songs = visibleSavedSongs
        if !songs.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("On your phone")
                    .font(.headline)

                VStack(spacing: 0) {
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
        let sharesOfficialName = results.songs.contains {
            LookupSavedSongs.sharesName(savedTitle: item.displayTitle, savedArtist: item.artist, with: $0)
        }
        let isThisYear = Calendar.current.isDate(item.dateAdded, equalTo: .now, toGranularity: .year)
        let day = Date.FormatStyle.dateTime.month(.abbreviated).day()
        let details = [
            item.hasKnownArtist ? item.displayArtist : item.uploaderName,
            item.formattedDuration,
            "Saved \(item.dateAdded.formatted(isThisYear ? day : day.year()))"
        ].compactMap { $0 }.joined(separator: " • ")
        func play() {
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
                        image: mediaManager.thumbnails[item.relativePath],
                        cornerRadius: 8,
                        iconSize: 18
                    )
                    .frame(width: 44, height: 44)
                    .onAppear { mediaManager.ensureThumbnailLoaded(for: item) }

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
                while !Task.isCancelled, let copy = savedCopy(of: song) {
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
            let shownAbove = Set(visibleSavedSongs.map(\.relativePath))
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
                    Text(LookupOtherResultsService.isVersionSearch(otherQuery)
                        ? "Slowed, sped up and nightcore versions"
                        : "Unofficial and unreleased uploads")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // YouTube and SoundCloud always offer their full search; other sources appear only with a match.
                ForEach(LookupOtherSource.allCases, id: \.self) { source in
                    let uploads = (otherSections.first { $0.source == source }?.uploads ?? []).filter { upload in
                        shownAbove.isEmpty
                            || !(LookupOtherResultsService.savedCopy(of: upload).map { shownAbove.contains($0.relativePath) } ?? false)
                    }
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
        return VStack(spacing: 0) {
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
                isSearchFocused = false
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
        let labels = upload.trackLabels
        let localMatch = LookupOtherResultsService.savedCopy(of: upload)
        let details = [
            upload.uploader.isEmpty ? nil : upload.uploader,
            upload.durationSeconds.map { MediaTimeFormatter.format($0) },
            LookupOtherResultsService.playCountText(upload.playCount)
        ].compactMap { $0 }.joined(separator: " • ")

        return HStack(spacing: 8) {
            Button {
                recordCurrentQueryInHistory()
                if let localMatch {
                    mediaManager.playFromRow(localMatch, showPlayerSheet: $showPlayerSheet) {
                        mediaManager.play(localMatch)
                    }
                    return
                }
                if busySongID == upload.id {
                    showPlayerSheet = true
                    return
                }
                mediaManager.preparePendingRemoteTrack(
                    title: labels.title,
                    artist: labels.artist,
                    artworkURL: upload.artworkURL,
                    durationSeconds: upload.durationSeconds
                )
                showPlayerSheet = true
                busySongID = upload.id
                Task {
                    _ = await trendingService.playArtistTrackAdFree(
                        title: labels.title,
                        artist: labels.artist,
                        artworkURL: upload.artworkURL,
                        expectedDurationSeconds: upload.durationSeconds,
                        exactUpload: upload
                    )
                    if busySongID == upload.id { busySongID = nil }
                }
            } label: {
                HStack(spacing: 12) {
                    AsyncImage(url: upload.artworkURL) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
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
                title: labels.title,
                artist: labels.artist,
                artworkURL: upload.artworkURL,
                durationSeconds: upload.durationSeconds,
                localMatch: localMatch,
                isBusy: busySongID == upload.id,
                exactUpload: upload,
                onStartRadio: {
                    guard busySongID != upload.id else {
                        showPlayerSheet = true
                        return
                    }
                    showPlayerSheet = true
                    busySongID = upload.id
                    Task {
                        _ = await trendingService.startRadioFromCatalogTrack(
                            title: labels.title,
                            artist: labels.artist,
                            artworkURL: upload.artworkURL,
                            durationSeconds: upload.durationSeconds,
                            exactUpload: upload
                        )
                        if busySongID == upload.id { busySongID = nil }
                    }
                },
                onGoToArtist: SongMenuArtist.pageName(for: labels.artist).map { page in
                    { navigateToArtistName = page }
                },
                onSaveOffline: {
                    Task {
                        busySongID = upload.id
                        mediaManager.statusMessage = "Saving Offline: \(labels.title)"
                        _ = await trendingService.downloadArtistTrackOffline(
                            title: labels.title,
                            artist: labels.artist,
                            downloader: downloader,
                            expectedDurationSeconds: upload.durationSeconds,
                            exactUpload: upload
                        )
                        if busySongID == upload.id { busySongID = nil }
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

                VStack(spacing: 0) {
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

                VStack(spacing: 0) {
                    ForEach(Array(results.albums.enumerated()), id: \.element.id) { idx, album in
                        NavigationLink {
                            ArtistReleaseDetailView(release: album, showPlayerSheet: $showPlayerSheet)
                                .onAppear { recordCurrentQueryInHistory() }
                        } label: {
                            HStack(spacing: 12) {
                                AsyncImage(url: album.artworkURL) { img in
                                    img.resizable().scaledToFill()
                                } placeholder: {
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

                VStack(spacing: 0) {
                    ForEach(Array(results.songs.enumerated()), id: \.element.id) { idx, song in
                        let localMatch = savedCopy(of: song)
                        let otherVersions = otherSavedVersions[song.id] ?? []
                        HStack(spacing: 8) {
                            Button {
                                recordCurrentQueryInHistory()
                                if let localMatch {
                                    mediaManager.playFromRow(localMatch, showPlayerSheet: $showPlayerSheet) {
                                        mediaManager.play(localMatch)
                                    }
                                    return
                                }
                                if busySongID == song.id {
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
                                busySongID = song.id
                                Task {
                                    _ = await trendingService.playArtistTrackAdFree(
                                        title: song.title,
                                        artist: song.artistName,
                                        artworkURL: song.artworkURL,
                                        expectedDurationSeconds: song.durationSeconds,
                                        exactUpload: song.exactUpload,
                                        otherSavedVersions: otherVersions
                                    )
                                    if busySongID == song.id {
                                        busySongID = nil
                                    }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    AsyncImage(url: song.artworkURL) { img in
                                        img.resizable().scaledToFill()
                                    } placeholder: {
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
                                isBusy: busySongID == song.id,
                                exactUpload: song.exactUpload,
                                otherSavedVersions: otherVersions,
                                onPlayOfficial: { playOfficialVersion(song) },
                                onStartRadio: {
                                    guard busySongID != song.id else {
                                        showPlayerSheet = true
                                        return
                                    }
                                    showPlayerSheet = true
                                    busySongID = song.id
                                    Task {
                                        _ = await trendingService.startRadioFromCatalogTrack(
                                            title: song.title,
                                            artist: song.artistName,
                                            artworkURL: song.artworkURL,
                                            durationSeconds: song.durationSeconds,
                                            exactUpload: song.exactUpload
                                        )
                                        if busySongID == song.id {
                                            busySongID = nil
                                        }
                                    }
                                },
                                onGoToArtist: SongMenuArtist.pageName(for: song.artistName).map { page in
                                    { navigateToArtistName = page }
                                },
                                onSaveOffline: {
                                    Task {
                                        busySongID = song.id
                                        mediaManager.statusMessage = "Saving Offline: \(song.title)"
                                        _ = await trendingService.downloadArtistTrackOffline(
                                            title: song.title,
                                            artist: song.artistName,
                                            downloader: downloader,
                                            expectedDurationSeconds: song.durationSeconds,
                                            exactUpload: song.exactUpload
                                        )
                                        if busySongID == song.id {
                                            busySongID = nil
                                        }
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
        guard busySongID != song.id else {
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
        busySongID = song.id
        Task {
            _ = await trendingService.playArtistTrackAdFree(
                title: song.title,
                artist: song.artistName,
                artworkURL: song.artworkURL,
                expectedDurationSeconds: song.durationSeconds,
                exactUpload: song.exactUpload,
                otherSavedVersions: otherVersions
            )
            if busySongID == song.id { busySongID = nil }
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
                    AppHaptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        displayedGenreTracks.shuffle()
                    }
                } label: {
                    Label("Mix", systemImage: "shuffle")
                        .font(.caption.weight(.semibold))
                }
            }

            VStack(spacing: 0) {
                ForEach(Array(previewTracks.enumerated()), id: \.element.id) { idx, song in
                    let localMatch = offlineSongMatch(title: song.title, artist: song.artistName, expectedDuration: song.durationSeconds)
                    HStack(spacing: 8) {
                        Button {
                            AppHaptics.selection()
                            recordCurrentQueryInHistory()
                            if busySongID == song.id {
                                showPlayerSheet = true
                                return
                            }
                            showPlayerSheet = true
                            busySongID = song.id
                            let snapshot = tracks
                            Task {
                                _ = await DiscoverQueueService.shared.startGenreRadio(
                                    genre: genre,
                                    tracks: snapshot,
                                    startAt: idx
                                )
                                if busySongID == song.id {
                                    busySongID = nil
                                }
                            }
                        } label: {
                            HStack(spacing: 12) {
                                AsyncImage(url: song.artworkURL) { img in
                                    img.resizable().scaledToFill()
                                } placeholder: {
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
                            isBusy: busySongID == song.id,
                            onStartRadio: {
                                guard busySongID != song.id else {
                                    showPlayerSheet = true
                                    return
                                }
                                showPlayerSheet = true
                                busySongID = song.id
                                Task {
                                    _ = await trendingService.startRadioFromCatalogTrack(
                                        title: song.title,
                                        artist: song.artistName,
                                        artworkURL: song.artworkURL,
                                        durationSeconds: song.durationSeconds
                                    )
                                    if busySongID == song.id {
                                        busySongID = nil
                                    }
                                }
                            },
                            onGoToArtist: SongMenuArtist.pageName(for: song.artistName).map { page in
                                { navigateToArtistName = page }
                            },
                            onSaveOffline: {
                                Task {
                                    busySongID = song.id
                                    mediaManager.statusMessage = "Saving Offline: \(song.title)"
                                    _ = await trendingService.downloadArtistTrackOffline(
                                        title: song.title,
                                        artist: song.artistName,
                                        downloader: downloader,
                                        expectedDurationSeconds: song.durationSeconds
                                    )
                                    if busySongID == song.id {
                                        busySongID = nil
                                    }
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
        AsyncImage(url: url) { img in
            img.resizable().scaledToFill()
        } placeholder: {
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

    private func offlineSongMatch(title: String, artist: String? = nil, expectedDuration: Double? = nil) -> MediaItem? {
        mediaManager.findVerifiedLocalMatch(
            title: title,
            artist: artist,
            expectedDuration: TrendingArtistsService.trustworthyExpectedTrackDuration(expectedDuration)
        )
    }

    private func recordCurrentQueryInHistory() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2 {
            searchHistory.record(trimmed)
        }
    }

    private func scheduleSearch(for text: String, immediate: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == activeQuery && !trimmed.isEmpty {
            return
        }
        searchTask?.cancel()
        searchTask = nil
        versionCheckTask?.cancel()
        versionCheckTask = nil
        isSearchingOther = false
        guard trimmed.count >= 2 else {
            activeQuery = ""
            isSearching = false
            results = LookupCatalogResults(artists: [], albums: [], songs: [])
            displayedGenreTracks = []
            otherSections = []
            otherQuery = nil
            savedMatches = []
            otherSavedVersions = [:]
            return
        }
        activeQuery = trimmed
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
            isSearching = false
            // A genre name such as "Rock" isn't a song search, so unofficial uploads would only be noise.
            let showsOther = found.genreMatch == nil
            otherSections = []
            otherQuery = showsOther ? trimmed : nil
            isSearchingOther = showsOther && !isVersionSearch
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
        await LookupOtherResultsService.search(query: query, officialSongs: officialSongs, onOfficialSongs: { songs in
            guard !Task.isCancelled else { return }
            results = results.addingOfficialUploads(songs, query: query)
            checkSavedVersions(of: results.songs)
        }) { sections in
            guard !Task.isCancelled else { return }
            otherSections = sections
        }
        guard !Task.isCancelled else { return }
        isSearchingOther = false
    }
}

/// Reusable Apple Music-style 3-dot (`...`) menu for online catalog songs in Lookup, Genre Radio,
/// Artist Profile Top Songs, and Album Tracklists.
struct CatalogSongMenuButton: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(TrendingArtistsService.self) private var trendingService
    @Environment(WebMediaDownloader.self) private var downloader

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

    @State private var showNewPlaylistAlert = false
    @State private var newPlaylistName = ""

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
                            newPlaylistName = ""
                            showNewPlaylistAlert = true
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
        .alert("New Playlist", isPresented: $showNewPlaylistAlert) {
            TextField("Playlist name", text: $newPlaylistName)
            Button("Cancel", role: .cancel) {
                newPlaylistName = ""
            }
            Button("Create & Add") {
                let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
                newPlaylistName = ""
                guard !name.isEmpty else { return }
                if let localMatch {
                    mediaManager.createPlaylist(name: name, initialPaths: [localMatch.relativePath])
                } else if let created = mediaManager.createPlaylist(name: name) {
                    mediaManager.statusMessage = "Adding to \"\(created.name)\": \(title)"
                    Task {
                        _ = await trendingService.downloadArtistTrackOffline(
                            title: title,
                            artist: artist,
                            downloader: downloader,
                            targetPlaylistID: created.id,
                            expectedDurationSeconds: durationSeconds,
                            exactUpload: exactUpload
                        )
                    }
                }
            }
        } message: {
            Text("Enter a name for your new offline playlist.")
        }
    }
}
