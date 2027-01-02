import SwiftUI

struct DiscoveryView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(AppSettings.self) private var settings
    @Environment(BrowserStore.self) private var browserStore
    @Environment(WebMediaDownloader.self) private var downloader
    @Environment(TrendingArtistsService.self) private var trendingService

    @Binding var showPlayerSheet: Bool
    @Binding var selectedTab: AppTab

    private enum DiscoverySheet: Identifiable {
        case mangaReaderHub
        case onlineManga(OnlineMangaSeries)
        case wrapped

        var id: String {
            switch self {
            case .mangaReaderHub: return "manga-reader-hub"
            case .onlineManga(let manga): return "online-manga-\(manga.id)"
            case .wrapped: return "wrapped"
            }
        }
    }

    @State private var searchInput = ""
    @FocusState private var isSearchFocused: Bool
    @State private var activeSheet: DiscoverySheet?
    @State private var mangaService = MangaDexService.shared

    enum TrendingFilterOption: String, CaseIterable, Identifiable {
        case all = "All"
        case youtube = "YouTube"
        case tiktok = "TikTok"
        var id: String { rawValue }
    }
    @State private var trendingFilter: TrendingFilterOption = .all
    @State private var showAllTrendingSongs = false

    // Cached derived arrays so body never filters/slices repeatedly on every redraw.
    @State private var cachedFilteredTrendingSongs: [TrendingSongItem] = []
    @State private var cachedOfflineSongs: [MediaItem] = []
    @State private var cachedRecentItems: [MediaItem] = []
    @State private var cachedMangaChapterCount: Int = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    searchBarSection

                    if !cachedOfflineSongs.isEmpty {
                        shelfSection(
                            title: "Offline Songs",
                            items: cachedOfflineSongs,
                            actionTitle: "More",
                            offlineScope: .offlineSongs
                        ) {
                            dismissKeyboard()
                            selectedTab = .files
                        }
                    }

                    if !cachedRecentItems.isEmpty {
                        shelfSection(
                            title: "Last Played",
                            items: cachedRecentItems,
                            actionTitle: "More",
                            offlineScope: .lastPlayed
                        ) {
                            dismissKeyboard()
                            selectedTab = .playlists
                        }
                    }

                    mangaShelfSection

                    trendingSongsSection

                    buzzingAlbumsSection

                    DiscoveryWrappedBannerCard {
                        dismissKeyboard()
                        activeSheet = .wrapped
                    }

                    trendingArtistsShelfSection

                    if !browserStore.bookmarks.isEmpty {
                        bookmarksSection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Discovery")
            .refreshable {
                await refreshDiscoveryFeeds(force: true)
            }
            .task {
                refreshCachedLibraryDerivedState()
                refreshCachedTrendingSongs()
                await refreshDiscoveryFeeds(force: false)
            }
            .onAppear {
                refreshCachedLibraryDerivedState()
                refreshCachedTrendingSongs()
            }
            .onChange(of: trendingFilter) { _, _ in
                refreshCachedTrendingSongs()
            }
            .onChange(of: trendingService.trendingSongs) { _, _ in
                refreshCachedTrendingSongs()
            }
            .onChange(of: mediaManager.libraryRevision) { _, _ in
                refreshCachedLibraryDerivedState()
            }
            .onChange(of: mediaManager.recentPaths) { _, _ in
                cachedRecentItems = Array(mediaManager.recentItems.prefix(8))
            }
            .onChange(of: showPlayerSheet) { _, _ in
                dismissKeyboard()
            }
            .onChange(of: selectedTab) { _, _ in
                dismissKeyboard()
            }
            .onDisappear {
                dismissKeyboard()
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        dismissKeyboard()
                        activeSheet = .wrapped
                    } label: {
                        Label("Wrapped", systemImage: "sparkles")
                    }

                    Button {
                        dismissKeyboard()
                        activeSheet = .mangaReaderHub
                    } label: {
                        Label("Manga Reader", systemImage: "book.pages")
                    }

                    Button {
                        dismissKeyboard()
                        selectedTab = .browser
                    } label: {
                        Label("Browser", systemImage: "globe")
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        dismissKeyboard()
                    }
                    .font(.subheadline.weight(.semibold))
                }
            }
            .miniPlayerInset(showPlayerSheet: $showPlayerSheet)
            .songMenuHost(showPlayerSheet: $showPlayerSheet)
            .catalogNewPlaylistHost()
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .mangaReaderHub:
                    MangaLibrarySheetView()
                case .onlineManga(let manga):
                    OnlineMangaDetailView(manga: manga)
                case .wrapped:
                    WrappedDashboardSheet()
                }
            }
        }
    }

    private func refreshCachedTrendingSongs() {
        let all = trendingService.trendingSongs
        switch trendingFilter {
        case .all:
            cachedFilteredTrendingSongs = all
        case .youtube:
            cachedFilteredTrendingSongs = all.filter { $0.platform == .youtube || $0.platform == .combined }
        case .tiktok:
            cachedFilteredTrendingSongs = all.filter { $0.platform == .tiktok || $0.platform == .combined }
        }
    }

    private func refreshCachedLibraryDerivedState() {
        cachedOfflineSongs = Array(mediaManager.items.filter { !$0.isVideo }.prefix(8))
        cachedRecentItems = Array(mediaManager.recentItems.prefix(8))
        cachedMangaChapterCount = mediaManager.mangaImageChapters().count
            + mediaManager.otherFiles.filter { $0.isArchive || $0.isReadableText }.count
    }

    private func engineAccentColor(_ engine: SearchEngineOption) -> Color {
        switch engine {
        case .youtube: return .red
        case .soundcloud: return .orange
        default: return .accentColor
        }
    }

    private var searchBarSection: some View {
        let activeColor = engineAccentColor(settings.searchEngine)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Menu {
                    Picker("Search Engine", selection: Bindable(settings).searchEngine) {
                        ForEach([SearchEngineOption.youtube, .soundcloud, .google]) { engine in
                            Label(engine.rawValue, systemImage: engine.systemIcon).tag(engine)
                        }
                    }
                } label: {
                    Text(settings.searchEngine.shortBadge)
                        .font(.caption.weight(.bold))
                        .frame(width: 28, height: 28)
                        .background(activeColor.opacity(0.18), in: Circle())
                        .foregroundStyle(activeColor)
                }

                TextField("Search \(settings.searchEngine.rawValue) or enter web address", text: $searchInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($isSearchFocused)
                    .onSubmit(submitSearch)

                if isSearchFocused || !searchInput.isEmpty {
                    Button {
                        if !searchInput.isEmpty {
                            searchInput = ""
                        } else {
                            dismissKeyboard()
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                Button(action: submitSearch) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(searchInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .secondary : activeColor)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            HStack(spacing: 8) {
                let featuredEngines: [SearchEngineOption] = [.youtube, .soundcloud, .google]
                ForEach(featuredEngines) { engine in
                    let selected = settings.searchEngine == engine
                    let color = engineAccentColor(engine)
                    Button {
                        AppHaptics.selection()
                        if selected && searchInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            openURLInBrowser(engine.homeURLString, title: engine.rawValue)
                        } else {
                            settings.searchEngine = engine
                            if !searchInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                submitSearch()
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: engine.systemIcon)
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(color)
                            Text(engine.rawValue)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            selected ? color.opacity(0.18) : Color(.secondarySystemBackground),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                selected ? color.opacity(0.55) : Color.clear,
                                lineWidth: 1
                            )
                        )
                        .foregroundStyle(selected ? color : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var trendingArtistsShelfSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Trending New Artists")
                        .font(.headline)
                    Text("TikTok • IG Reels • Daily 12 AM Auto-Refresh")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                NavigationLink {
                    TrendingArtistsHubView(showPlayerSheet: $showPlayerSheet)
                } label: {
                    Text("See All")
                        .font(.caption.weight(.semibold))
                }
            }

            if trendingService.artists.isEmpty {
                Button {
                    Task { await trendingService.refreshTrendingArtists(force: true) }
                } label: {
                    HStack(spacing: 10) {
                        if trendingService.isRefreshing {
                            ProgressView()
                        } else {
                            Image(systemName: NetworkStatus.shared.isConnected ? "flame.fill" : "wifi.slash")
                                .foregroundStyle(NetworkStatus.shared.isConnected ? .pink : .secondary)
                        }
                        Text(trendingService.isRefreshing
                             ? "Discovering viral artists..."
                             : (NetworkStatus.shared.isConnected
                                ? "Load Trending Artists from TikTok & Reels"
                                : "You're offline — tap to retry loading artists"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                    .padding(12)
                    .background(
                        settings.hasCustomBackground ? settings.themedRowBackgroundColor : Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(trendingService.isRefreshing)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(Array(trendingService.artists.prefix(15))) { rec in
                            NavigationLink {
                                ArtistProfileView(
                                    artistName: rec.canonicalName,
                                    seedITunesID: rec.iTunesArtistID,
                                    seedDeezerID: rec.deezerArtistID,
                                    seedImageURL: rec.imageURL,
                                    showPlayerSheet: $showPlayerSheet
                                )
                            } label: {
                                VStack(spacing: 6) {
                                    ZStack(alignment: .topTrailing) {
                                        RemoteArtworkImage(
                                            url: rec.imageURL,
                                            targetSize: CGSize(width: 72, height: 72)
                                        ) {
                                            Circle()
                                                .fill(Color.pink.opacity(0.16))
                                                .overlay {
                                                    Image(systemName: "music.mic")
                                                        .foregroundStyle(.pink)
                                                }
                                        }
                                        .frame(width: 72, height: 72)
                                        .clipShape(Circle())

                                        if rec.isNewSinceStaticCatalog {
                                            Text("NEW")
                                                .font(.system(size: 8, weight: .black))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 2)
                                                .background(Color.pink, in: Capsule())
                                                .foregroundStyle(.white)
                                        }
                                    }

                                    Text(rec.canonicalName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)

                                    if let src = rec.trendSources.first {
                                        Text(src.rawValue)
                                            .font(.caption2)
                                            .foregroundStyle(src.badgeColor)
                                            .lineLimit(1)
                                    }
                                }
                                .frame(width: 78)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private var mangaShelfSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Manga")
                    .font(.headline)
                Spacer()
                Button("More") {
                    dismissKeyboard()
                    activeSheet = .mangaReaderHub
                }
                .font(.subheadline.weight(.medium))
            }

            if mangaService.popularManga.isEmpty {
                Button {
                    dismissKeyboard()
                    activeSheet = .mangaReaderHub
                } label: {
                    HStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: [Color.orange.opacity(0.85), Color.pink.opacity(0.85)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .frame(width: 48, height: 48)
                            Image(systemName: "book.pages.fill")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.white)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text("Manga, Comic & Story Reader")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.primary)
                            Text(
                                cachedMangaChapterCount > 0
                                    ? "\(cachedMangaChapterCount) \(cachedMangaChapterCount == 1 ? "item" : "items") ready • Browse Free Manga Server & Offline Reader"
                                    : "Read popular manga free in-app or import .CBZ/.ZIP offline"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }

                        Spacer()
                        if mangaService.isLoadingCatalog {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(12)
                    .background(
                        settings.hasCustomBackground ? settings.themedRowBackgroundColor : Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(mangaService.popularManga.prefix(18)) { manga in
                            Button {
                                dismissKeyboard()
                                activeSheet = .onlineManga(manga)
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    ZStack(alignment: .bottomLeading) {
                                        RemoteArtworkImage(
                                            url: manga.thumbnailURL,
                                            targetSize: CGSize(width: 112, height: 158)
                                        ) {
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .fill(Color.orange.opacity(0.16))
                                                .overlay {
                                                    Image(systemName: "book.pages.fill")
                                                        .foregroundStyle(.orange)
                                                }
                                        }
                                        .frame(width: 112, height: 158)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                                        HStack(spacing: 4) {
                                            Image(systemName: "book.pages.fill")
                                                .font(.system(size: 9, weight: .bold))
                                            Text("Read")
                                                .font(.system(size: 10, weight: .bold))
                                        }
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(.black.opacity(0.68), in: Capsule())
                                        .padding(6)
                                    }

                                    Text(manga.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                        .frame(width: 112, alignment: .leading)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private var trendingSongsSection: some View {
        let filteredSongs = cachedFilteredTrendingSongs
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("Trending")
                    .font(.headline)

                HStack(spacing: 6) {
                    ForEach(TrendingFilterOption.allCases) { option in
                        let isSelected = trendingFilter == option
                        Button {
                            AppHaptics.selection()
                            trendingFilter = option
                        } label: {
                            Text(option.rawValue)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    isSelected ? Color.accentColor : Color(.secondarySystemBackground),
                                    in: Capsule()
                                )
                                .foregroundStyle(isSelected ? .white : .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer()

                if trendingService.isLoadingSongs {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button {
                        Task { await trendingService.refreshTrendingSongsIfNeeded(force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline.weight(.medium))
                    }
                }
            }

            if filteredSongs.isEmpty {
                VStack(spacing: 10) {
                    if trendingService.isLoadingSongs {
                        ProgressView()
                        Text("Loading trending songs from TikTok & YouTube...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Image(systemName: NetworkStatus.shared.isConnected ? "music.note.list" : "wifi.slash")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        Text(NetworkStatus.shared.isConnected
                             ? "Tap to load trending songs from TikTok & YouTube"
                             : "You're offline — connect to load trending songs")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button(NetworkStatus.shared.isConnected ? "Load Trending Songs" : "Retry") {
                            Task { await trendingService.refreshTrendingSongsIfNeeded(force: true) }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            } else {
                let visibleSongs = showAllTrendingSongs
                    ? filteredSongs
                    : Array(filteredSongs.prefix(4))
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(visibleSongs) { song in
                        trendingSongRow(song)
                    }
                }
                if filteredSongs.count > 4 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showAllTrendingSongs.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(showAllTrendingSongs
                                 ? "Show Less"
                                 : "Load More (\(filteredSongs.count - 4) more)")
                                .font(.caption.weight(.semibold))
                            Image(systemName: showAllTrendingSongs ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.bold))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                        .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)
                }
            }
        }
    }

    @ViewBuilder
    private var buzzingAlbumsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("New & Buzzing Albums")
                        .font(.headline)
                    Text("Tap any album to browse tracks, lengths & play")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if trendingService.isLoadingBuzzingAlbums {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button {
                        Task { await trendingService.refreshBuzzingAlbumsIfNeeded(force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline.weight(.medium))
                    }
                }
            }

            if trendingService.buzzingAlbums.isEmpty {
                VStack(spacing: 8) {
                    if trendingService.isLoadingBuzzingAlbums {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Loading buzzing albums…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Image(systemName: NetworkStatus.shared.isConnected ? "square.stack" : "wifi.slash")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        Text(NetworkStatus.shared.isConnected
                             ? "Couldn't load new & buzzing albums"
                             : "You're offline — connect to load buzzing albums")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Retry") {
                            Task { await trendingService.refreshBuzzingAlbumsIfNeeded(force: true) }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(
                    settings.hasCustomBackground ? settings.themedRowBackgroundColor : Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 14) {
                        ForEach(trendingService.buzzingAlbums) { album in
                            NavigationLink {
                                ArtistReleaseDetailView(release: album, showPlayerSheet: $showPlayerSheet)
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    RemoteArtworkImage(
                                        url: album.artworkURL,
                                        targetSize: CGSize(width: 132, height: 132)
                                    ) {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(Color.secondary.opacity(0.2))
                                            .overlay {
                                                Image(systemName: "square.stack")
                                                    .foregroundStyle(.secondary)
                                            }
                                    }
                                    .frame(width: 132, height: 132)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                                    Text(album.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(album.artistName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(width: 132, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func trendingSongRow(_ song: TrendingSongItem) -> some View {
        let isResolving = trendingService.resolvingSongID == song.id
        return HStack(spacing: 8) {
            Button {
                dismissKeyboard()
                Task {
                    let played = await trendingService.playTrendingSong(song, isVideo: song.videoID != nil)
                    if played {
                        dismissKeyboard()
                        showPlayerSheet = true
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RemoteArtworkImage(
                            url: song.artworkURL,
                            targetSize: CGSize(width: 124, height: 70)
                        ) {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(song.platform.badgeColor.opacity(0.16))
                                .overlay {
                                    Image(systemName: song.videoID != nil ? "play.rectangle.fill" : "music.note")
                                        .foregroundStyle(song.platform.badgeColor)
                                }
                        }
                        .frame(width: 124, height: 70)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                        if isResolving {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(.black.opacity(0.5))
                                .frame(width: 124, height: 70)
                            ProgressView()
                                .tint(.white)
                        }
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        Text(song.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        HStack(spacing: 6) {
                            Text(song.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            Text(song.platform.rawValue)
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(song.platform.badgeColor.opacity(0.15), in: Capsule())
                                .foregroundStyle(song.platform.badgeColor)
                        }
                    }

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            TrendingSongMenuButton(song: song, showPlayerSheet: $showPlayerSheet)
        }
        .contextMenu {
            Button {
                dismissKeyboard()
                Task {
                    let played = await trendingService.playTrendingSong(song, isVideo: song.videoID != nil)
                    if played {
                        dismissKeyboard()
                        showPlayerSheet = true
                    }
                }
            } label: {
                Label("Play Now", systemImage: "play.fill")
            }

            Button {
                dismissKeyboard()
                Task {
                    let played = await trendingService.playTrendingSong(song, isVideo: false)
                    if played {
                        dismissKeyboard()
                        showPlayerSheet = true
                    }
                }
            } label: {
                Label("Play Audio Only", systemImage: "headphones")
            }

            Button {
                Task {
                    _ = await trendingService.cacheTrendingSongOffline(song, downloader: downloader)
                }
            } label: {
                Label("Cache Offline", systemImage: "arrow.down.circle")
            }

            if song.videoID != nil {
                Button {
                    let q = LookupOtherResultsService.queryEncoded("\(song.artist) \(song.title)") ?? ""
                    openURLInBrowser("https://m.youtube.com/results?search_query=\(q)", title: song.title)
                } label: {
                    Label("Search on YouTube", systemImage: "magnifyingglass")
                }
            }
        }
    }

    private func shelfSection(
        title: String,
        items: [MediaItem],
        actionTitle: String,
        offlineScope: MediaManager.OfflinePlaybackScope? = nil,
        onAction: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(.headline)
                Spacer()
                Button(actionTitle, action: onAction)
                    .font(.subheadline.weight(.medium))
            }

            LazyVStack(spacing: 8) {
                ForEach(items) { item in
                    shelfRow(item, offlineScope: offlineScope)
                }
            }
        }
    }

    private func shelfRow(_ item: MediaItem, offlineScope: MediaManager.OfflinePlaybackScope?) -> some View {
        let isCurrent = mediaManager.currentItem?.relativePath == item.relativePath
        let play: () -> Void = {
            dismissKeyboard()
            mediaManager.playFromRow(item, showPlayerSheet: $showPlayerSheet) {
                mediaManager.play(item, offlineScope: offlineScope)
            }
        }
        return HStack(spacing: 4) {
            Button(action: play) {
                HStack(spacing: 12) {
                    MediaArtworkView(
                        item: item,
                        cornerRadius: 8,
                        iconSize: 16
                    )
                    .frame(width: 46, height: 46)
                    .overlay {
                        if isCurrent {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(.black.opacity(0.42))
                            Image(systemName: mediaManager.isPlaying ? "waveform" : "pause.fill")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.displayTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                            .lineLimit(1)
                        Text(shelfSubtitle(for: item))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .padding(.vertical, 8)
                .padding(.leading, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            LocalSongMenuButton(item: item, onPlay: play)
                .padding(.trailing, 8)
        }
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var bookmarksSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Bookmarks")
                .font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(browserStore.bookmarks.prefix(10)) { bm in
                        Button {
                            openURLInBrowser(bm.urlString, title: bm.title)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "bookmark.fill")
                                    .font(.caption)
                                    .foregroundStyle(Color.accentColor)
                                Text(bm.title)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemBackground), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func dismissKeyboard() {
        isSearchFocused = false
        UIApplication.shared.dismissKeyboard()
    }

    private func submitSearch() {
        dismissKeyboard()
        guard let target = resolvedInputURL(searchInput) else { return }
        openURLInBrowser(target.absoluteString, title: searchInput)
        searchInput = ""
    }

    private static let knownWebTLDs: Set<String> = [
        // Generic & common web TLDs
        "com", "org", "net", "edu", "gov", "mil", "int", "io", "co", "me", "tv", "fm",
        "ai", "app", "dev", "gg", "ly", "to", "cc", "sh", "so", "xyz", "info", "biz",
        "site", "online", "store", "tech", "music", "audio", "video", "stream", "media",
        "news", "blog", "wiki", "cloud", "live", "club", "pro", "page", "link", "top",
        "art", "band", "radio", "sound", "world", "today", "space", "fun", "one", "mobi",
        "name", "tel", "jobs", "travel", "museum", "aero", "coop", "watch", "play",
        // Country-code TLDs
        "us", "uk", "ca", "au", "de", "fr", "jp", "kr", "cn", "br", "in", "ru", "es",
        "it", "nl", "se", "no", "fi", "dk", "pl", "ch", "at", "be", "ie", "nz", "mx",
        "ar", "cl", "za", "ng", "sg", "hk", "tw", "id", "ph", "th", "vn", "my", "tr",
        "sa", "ae", "il", "eg", "ua", "cz", "ro", "hu", "gr", "pt", "eu", "is", "la",
        "im", "vc", "st", "ms", "sc", "ws", "nu", "ag", "bz", "mn", "cx", "gs", "tc",
        "vg", "ac", "am", "as", "dj", "ec", "ee", "gl", "hn", "ht", "kz", "lc", "li",
        "lt", "lu", "lv", "md", "mk", "mu", "pe", "pk", "pr", "pw", "rs", "si", "sk",
        "su", "sx", "tk", "tl", "tm", "uy", "uz", "ve", "vu", "wf", "yt"
    ]

    private static func isValidWebHost(_ host: String) -> Bool {
        guard !host.isEmpty,
              !host.hasPrefix("."),
              !host.hasSuffix("."),
              !host.contains("..") else {
            return false
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty, label.count <= 63 else { return false }
            guard !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
            let validChars = label.allSatisfy { ch in
                ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-")
            }
            guard validChars else { return false }
        }
        let tld = String(labels.last ?? "").lowercased()
        if tld.hasPrefix("xn--"), tld.count >= 6 {
            return true
        }
        guard tld.count >= 2, tld.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return false
        }
        return knownWebTLDs.contains(tld)
    }

    private func resolvedInputURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            if let direct = URL(string: trimmed), let host = direct.host, !host.isEmpty {
                return direct
            }
            if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
               let encodedURL = URL(string: encoded),
               let host = encodedURL.host, !host.isEmpty {
                return encodedURL
            }
        } else if !trimmed.contains(where: \.isWhitespace), trimmed.contains(".") {
            let candidateString = "https://\(trimmed)"
            let parsedURL: URL? = URL(string: candidateString)
                ?? candidateString.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
            if let parsedURL,
               let host = parsedURL.host,
               Self.isValidWebHost(host) {
                return parsedURL
            }
        }

        if let searchURL = settings.searchEngine.searchURL(for: trimmed) {
            return searchURL
        }
        if let fallbackQuery = LookupOtherResultsService.queryEncoded(trimmed) {
            return URL(string: "https://www.google.com/search?q=\(fallbackQuery)")
        }
        return nil
    }

    private func openURLInBrowser(_ urlString: String, title: String? = nil) {
        dismissKeyboard()
        browserStore.openInActiveTab(urlString: urlString, title: title)
        selectedTab = .browser
    }

    private func refreshDiscoveryFeeds(force: Bool) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await MangaDexService.shared.loadCatalogIfNeeded(force: force)
            }
            group.addTask {
                await TrendingArtistsService.shared.refreshTrendingSongsIfNeeded(force: force)
            }
            group.addTask {
                await TrendingArtistsService.shared.refreshBuzzingAlbumsIfNeeded(force: force)
            }
            group.addTask {
                if force {
                    _ = await TrendingArtistsService.shared.refreshTrendingArtists(force: true)
                } else {
                    await TrendingArtistsService.shared.refreshIfDue()
                }
            }
        }
    }

    private func shelfSubtitle(for item: MediaItem) -> String {
        var parts: [String] = []
        if let artist = item.artist, !artist.isEmpty {
            parts.append(artist)
        } else {
            parts.append(item.fileExtension.uppercased())
        }
        if let duration = item.formattedDuration {
            parts.append(duration)
        }
        parts.append(item.formattedFileSize)
        return parts.joined(separator: " • ")
    }
}

/// Isolated child view so `wrapped.lastUpdatedTick` playback heartbeats only redraw this card
/// rather than re-evaluating the entire `DiscoveryView` scroll tree.
private struct DiscoveryWrappedBannerCard: View {
    @Environment(ListeningWrappedService.self) private var wrapped
    @Environment(AppSettings.self) private var settings

    let onTap: () -> Void

    var body: some View {
        let _ = wrapped.lastUpdatedTick
        let year = Calendar.current.component(.year, from: .now)
        let report = wrapped.report(forYear: year)
        let isDec = ListeningWrappedService.isDecemberRevealActive()
        let daysLeft = ListeningWrappedService.daysUntilDecemberFirst()

        Button(action: onTap) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.45, green: 0.14, blue: 0.85), Color.pink],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 48, height: 48)
                    Image(systemName: isDec ? "crown.fill" : "sparkles")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(isDec ? .yellow : .white)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(isDec ? "\(String(year)) Wrapped Drop Is Ready!" : "\(String(year)) Listening Wrapped")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.primary)
                    Text(
                        report.heroTopArtist.map { hero in
                            isDec
                                ? "#1 Artist of the Year: \(hero.canonicalName) • \(ListeningWrappedService.formatHoursMinutes(hero.totalSeconds))"
                                : "Dec 1 Drop in \(daysLeft)d • Leading: \(hero.canonicalName)"
                        } ?? "Tracks your top artists for the Dec 1st Year-End Reveal"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(12)
            .background(
                settings.hasCustomBackground ? settings.themedRowBackgroundColor : Color(.secondarySystemBackground),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }
}
