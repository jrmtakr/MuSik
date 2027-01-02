import SwiftUI
import UIKit

private enum WrappedDashboardModal: Identifiable {
    case player
    case verifySong(MediaItem)
    case sharePoster(URL)

    var id: String {
        switch self {
        case .player:
            return "wrapped-player"
        case .verifySong(let item):
            return "wrapped-verify-\(item.relativePath)"
        case .sharePoster(let url):
            return "wrapped-share-\(url.absoluteString)"
        }
    }
}

private struct WrappedShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct WrappedDashboardSheet: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(ListeningWrappedService.self) private var wrapped
    @Environment(TrendingArtistsService.self) private var trendingService
    @Environment(\.dismiss) private var dismiss

    var initialStartStory: Bool = false

    @State private var selectedYear: Int? = ListeningWrappedService.shared.defaultSelectedYear
    @State private var didApplyInitialYear = false
    @State private var searchText = ""
    @State private var showStoryPresentation = false
    @State private var isPremiereMode = false
    @State private var didAutoLaunchStory = false
    @State private var editingArtist: WrappedArtistRanking?
    @State private var renameArtistInput = ""
    @State private var activeModal: WrappedDashboardModal?
    @State private var cachedArtistImages: [String: UIImage] = [:]
    @State private var isPreparingSharePoster = false

    private var currentGregorianYear: Int {
        Calendar(identifier: .gregorian).component(.year, from: .now)
    }

    private var verifiedFilePaths: Set<String> {
        Set(
            mediaManager.customMetadataByPath.compactMap { path, meta in
                (meta.isArtistVerified == true && !(meta.artist?.isEmpty ?? true)) ? path : nil
            }
        )
    }

    private var report: WrappedSummaryReport {
        _ = wrapped.lastUpdatedTick
        return wrapped.report(forYear: selectedYear, verifiedPaths: verifiedFilePaths)
    }

    private var filteredArtists: [WrappedArtistRanking] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return report.allArtists }
        return report.allArtists.filter {
            $0.canonicalName.localizedCaseInsensitiveContains(trimmed) ||
                ($0.genre?.localizedCaseInsensitiveContains(trimmed) ?? false)
        }
    }

    private var showLocalPlayerSheetBinding: Binding<Bool> {
        Binding(
            get: {
                if case .player = activeModal { return true }
                return false
            },
            set: { isPresented in
                if isPresented {
                    activeModal = .player
                } else if case .player = activeModal {
                    activeModal = nil
                }
            }
        )
    }

    var body: some View {
        @Bindable var wrapped = wrapped

        NavigationStack {
            List {
                yearPickerAndHeroSection
                statsGridSection

                if !report.allArtists.isEmpty {
                    topArtistsSection
                }

                if !report.topSongs.isEmpty {
                    topSongsSection
                }

                if !report.topGenres.isEmpty || report.totalSeconds > 0 {
                    genresAndMonthsSection
                }

                settingsAndDatabaseSection(notificationsOn: $wrapped.notificationsEnabled)
            }
            .listStyle(.insetGrouped)
            .applyAppTheme()
            .navigationTitle("Listening Wrapped")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Filter tracked artists")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        prepareAndSharePoster()
                    } label: {
                        if isPreparingSharePoster {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                    .disabled(isPreparingSharePoster)
                    .accessibilityLabel("Share Wrapped Poster")
                }
            }
            .modifier(
                WrappedDashboardPresentationModifier(
                    selectedYear: $selectedYear,
                    didApplyInitialYear: $didApplyInitialYear,
                    showStoryPresentation: $showStoryPresentation,
                    isPremiereMode: $isPremiereMode,
                    didAutoLaunchStory: $didAutoLaunchStory,
                    editingArtist: $editingArtist,
                    renameArtistInput: $renameArtistInput,
                    cachedArtistImages: $cachedArtistImages,
                    initialStartStory: initialStartStory,
                    report: report
                )
            )
            .songMenuHost(showPlayerSheet: showLocalPlayerSheetBinding)
        }
        .sheet(item: $activeModal) { modal in
            switch modal {
            case .player:
                NowPlayingView()
            case .verifySong(let target):
                VerifyTrackArtistSheet(item: target)
            case .sharePoster(let url):
                WrappedShareActivitySheet(url: url)
            }
        }
        .actionFeedbackHUD()
    }

    private func prepareAndSharePoster() {
        guard !isPreparingSharePoster else { return }
        isPreparingSharePoster = true
        let snapshotReport = report
        Task { @MainActor in
            defer { isPreparingSharePoster = false }
            await trendingService.ensureArtistPhotos(for: snapshotReport.allArtists.prefix(12).map(\.canonicalName))
            let images = await WrappedPosterExporter.loadArtistImages(
                for: snapshotReport,
                existingImages: cachedArtistImages
            )
            cachedArtistImages.merge(images) { _, new in new }
            if let url = WrappedPosterExporter.renderPosterURL(for: snapshotReport, artistImages: cachedArtistImages) {
                activeModal = .sharePoster(url)
            }
        }
    }

    // MARK: - Sections

    private var yearPickerAndHeroSection: some View {
        Section {
            if wrapped.availableYears.count <= 2 {
                Picker("Scope", selection: $selectedYear) {
                    ForEach(wrapped.availableYears, id: \.self) { yr in
                        Text("\(String(yr)) Wrapped").tag(Int?.some(yr))
                    }
                    Text("All Time").tag(Int?.none)
                }
                .pickerStyle(.segmented)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(wrapped.availableYears, id: \.self) { yr in
                            WrappedScopePillButton(
                                title: "\(String(yr))",
                                isSelected: selectedYear == yr
                            ) {
                                selectedYear = yr
                            }
                        }
                        WrappedScopePillButton(
                            title: "All Time",
                            isSelected: selectedYear == nil
                        ) {
                            selectedYear = nil
                        }
                    }
                    .padding(.vertical, 2)
                }
                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
            }

            WrappedHeroCardView(
                report: report,
                currentYear: currentGregorianYear,
                daysUntilDec1: ListeningWrappedService.daysUntilDecemberFirst(),
                isDecRevealActive: ListeningWrappedService.isDecemberRevealActive(),
                onPlayStory: {
                    isPremiereMode = (selectedYear == currentGregorianYear) && ListeningWrappedService.isDecemberRevealActive()
                    showStoryPresentation = true
                },
                onPreviewPremiere: {
                    isPremiereMode = true
                    showStoryPresentation = true
                }
            )
            .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
        }
    }

    private var statsGridSection: some View {
        @Bindable var wrapped = wrapped
        let auditCount = wrapped.auditItems(
            libraryItems: mediaManager.items,
            metadataByPath: mediaManager.customMetadataByPath
        ).count
        let overviewTitle = selectedYear.map { "\($0) Overview" } ?? "All-Time Overview"

        return Section(overviewTitle) {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                WrappedStatTile(
                    title: "Time Listened",
                    value: report.formattedDurationHero,
                    icon: "clock.fill",
                    tint: .purple
                )
                WrappedStatTile(
                    title: "Total Streams",
                    value: "\(report.totalPlays)",
                    icon: "play.circle.fill",
                    tint: .pink
                )
                WrappedStatTile(
                    title: "Artists Heard",
                    value: "\(report.namedArtists.count)",
                    icon: "music.mic",
                    tint: .blue
                )
                WrappedStatTile(
                    title: "Longest Streak",
                    value: "\(report.longestStreakDays)d (\(report.activeDaysCount)d active)",
                    icon: "flame.fill",
                    tint: .orange
                )
            }
            .padding(.vertical, 4)

            NavigationLink {
                WrappedAuditQueueView()
            } label: {
                HStack {
                    Label("Confirm Artists & Check Channels", systemImage: "checkmark.seal.fill")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(auditCount > 0 ? "\(auditCount) To Review" : "All Clear")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background((auditCount > 0 ? Color.orange : Color.green).opacity(0.15), in: Capsule())
                        .foregroundStyle(auditCount > 0 ? .orange : .green)
                }
            }

            Toggle(isOn: $wrapped.countConfirmedFilesOnly) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Strict Mode: Confirmed Files Only")
                        .font(.subheadline.weight(.medium))
                    if report.strictConfirmedOnly {
                        Text(
                            report.excludedUnconfirmedSeconds > 0
                                ? "Excluding \(ListeningWrappedService.formatHoursMinutes(report.excludedUnconfirmedSeconds)) from unconfirmed files"
                                : "Only files with a confirmed artist count toward Wrapped"
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    } else {
                        Text("Hide unconfirmed downloads until you confirm their artist")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.indigo.opacity(0.16))
                        .frame(width: 42, height: 42)
                    Image(systemName: report.personaSystemImage)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.indigo)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(report.personaTitle)
                        .font(.subheadline.weight(.bold))
                    Text(report.personaSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var topArtistsSection: some View {
        Section("Top Artists") {
            let maxSec = max(1, report.allArtists.first?.totalSeconds ?? 1)
            ForEach(Array(filteredArtists.enumerated()), id: \.element.id) { index, artist in
                let actualRank = (report.allArtists.firstIndex(where: { $0.id == artist.id }) ?? index) + 1
                NavigationLink {
                    WrappedArtistDetailView(
                        artistKey: artist.normalizedKey,
                        initialArtist: artist,
                        selectedYear: selectedYear,
                        yearLabel: report.scopeLabel,
                        showPlayerSheet: showLocalPlayerSheetBinding
                    )
                } label: {
                    WrappedArtistRowView(
                        rank: actualRank,
                        artist: artist,
                        progress: artist.totalSeconds / maxSec
                    )
                }
                .contextMenu {
                    Button {
                        renameArtistInput = artist.canonicalName == "Unknown Artist" ? "" : artist.canonicalName
                        editingArtist = artist
                    } label: {
                        Label("Assign / Merge Artist Name", systemImage: "pencil")
                    }

                    if artist.normalizedKey != "unknown artist" {
                        Button(role: .destructive) {
                            let moved = wrapped.markAsUploaderChannel(
                                artist.normalizedKey,
                                libraryItems: mediaManager.items,
                                metadataByPath: mediaManager.customMetadataByPath
                            )
                            mediaManager.statusMessage = moved > 0
                                ? "Marked \"\(artist.canonicalName)\" as uploader channel (\(moved) tracks rescanned)"
                                : "Marked \"\(artist.canonicalName)\" as uploader channel"
                        } label: {
                            Label("Not an Artist (Uploader Channel)", systemImage: "tv.slash")
                        }
                    }
                }
            }
        }
    }

    private var topSongsSection: some View {
        Section("Top Songs") {
            ForEach(Array(report.topSongs.prefix(15).enumerated()), id: \.element.id) { idx, song in
                let localItem = song.relativePath.flatMap { rel in
                    mediaManager.items.first(where: { $0.relativePath == rel })
                }
                HStack(spacing: 12) {
                    WrappedSongTapArea(item: localItem, showPlayerSheet: showLocalPlayerSheetBinding) {
                        Text("#\(idx + 1)")
                            .font(.subheadline.weight(.bold).monospacedDigit())
                            .foregroundStyle(idx < 3 ? Color.orange : Color.secondary)
                            .frame(width: 28, alignment: .leading)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text("\(song.primaryArtist) • \(song.playCount) streams • \(ListeningWrappedService.formatHoursMinutes(song.totalSeconds))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    if let localItem {
                        let verified = mediaManager.isArtistVerified(for: localItem)
                        Button {
                            activeModal = .verifySong(localItem)
                        } label: {
                            Image(systemName: verified ? "checkmark.seal.fill" : "checkmark.seal")
                                .font(.body)
                                .foregroundStyle(verified ? .green : .orange)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(verified ? "Confirmed Artist" : "Confirm Artist")

                        LocalSongMenuButton(item: localItem, onPlay: {
                            mediaManager.playFromRow(localItem, showPlayerSheet: showLocalPlayerSheetBinding) {
                                mediaManager.play(localItem)
                            }
                        })
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var genresAndMonthsSection: some View {
        Section("Genres & Monthly Activity") {
            if !report.topGenres.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Top Genres")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                    ForEach(report.topGenres.prefix(5), id: \.genre) { item in
                        let fraction = item.percentage.isFinite ? min(1.0, max(0, item.percentage / 100.0)) : 0
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(item.genre)
                                    .font(.caption.weight(.semibold))
                                Spacer()
                                Text("\(Int(item.percentage.rounded()))%")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            ProgressView(value: fraction)
                                .tint(.purple)
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            WrappedMonthlyBarChart(
                monthlyBreakdown: report.monthlyBreakdown,
                peakMonthName: report.peakMonth?.name,
                peakHourLabel: report.peakHourLabel
            )
            .padding(.vertical, 4)
        }
    }

    private func settingsAndDatabaseSection(notificationsOn: Binding<Bool>) -> some View {
        Section("December 1st Drop & Artist Database") {
            Toggle(isOn: notificationsOn) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("December 1st Wrapped Reminder")
                        .font(.subheadline.weight(.medium))
                    Text("Notifies you every Dec 1st at 9 AM with your #1 Artist of the Year")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            NavigationLink {
                ArtistCatalogBrowserView(showPlayerSheet: showLocalPlayerSheetBinding)
            } label: {
                HStack {
                    Label("Major Artists Database", systemImage: "music.note.house.fill")
                    Spacer()
                    Text("\(ArtistDatabase.totalCatalogCount) Artists")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }

            NavigationLink {
                TrendingArtistsHubView()
            } label: {
                HStack {
                    Label("Trending & Rising Artists", systemImage: "flame.fill")
                    Spacer()
                    Text("Daily 12 AM")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.pink)
                }
            }
        }
    }
}

// MARK: - Dashboard Subviews

private struct WrappedScopePillButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.bold))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    isSelected ? Color.accentColor : Color(.tertiarySystemFill),
                    in: Capsule()
                )
                .foregroundStyle(isSelected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct WrappedHeroCardView: View {
    let report: WrappedSummaryReport
    let currentYear: Int
    let daysUntilDec1: Int
    let isDecRevealActive: Bool
    let onPlayStory: () -> Void
    let onPreviewPremiere: () -> Void

    private var isAllTime: Bool { report.year == nil }
    private var isCurrentYear: Bool { report.year == currentYear }
    private var isPastYear: Bool {
        if let yr = report.year { return yr < currentYear }
        return false
    }

    private var topRightBadgeText: String {
        if isAllTime { return "ALL-TIME ARCHIVE" }
        if let yr = report.year, yr < currentYear { return "\(yr) REPLAY" }
        return isDecRevealActive ? "DEC 1 REVEAL UNLOCKED" : "DEC 1 IN \(daysUntilDec1)D"
    }

    private var heroArtistKicker: String {
        if isAllTime { return "Your #1 Artist of All Time" }
        if let yr = report.year, yr < currentYear { return "Your #1 Artist of \(yr)" }
        return isDecRevealActive ? "Your #1 Most Listened Artist" : "Currently #1 This Year"
    }

    private var emptySubtitle: String {
        if isAllTime {
            return "Play songs or music videos in the app to build your all-time listening archive."
        }
        if let yr = report.year, yr < currentYear {
            return "No listening history was recorded for \(yr)."
        }
        return "Play songs or music videos in the app to track your favorite artists live toward the December 1st reveal."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(report.scopeLabel.uppercased())
                    .font(.caption.weight(.heavy))
                    .tracking(1.2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.white.opacity(0.22), in: Capsule())

                Spacer()

                Text(topRightBadgeText)
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.25), in: Capsule())
            }
            .foregroundStyle(.white)

            if let hero = report.heroTopArtist {
                HStack(spacing: 14) {
                    WrappedArtistAvatarView(
                        artistName: hero.canonicalName,
                        trackPaths: hero.trackEntries.compactMap(\.relativePath),
                        size: 64,
                        borderColor: .white.opacity(0.45)
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        Text(heroArtistKicker)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                        Text(hero.canonicalName)
                            .font(.title.weight(.black))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Text("\(ListeningWrappedService.formatHoursMinutes(hero.totalSeconds)) • \(hero.playCount) streams • \(Int(hero.sharePercentage.rounded()))% of your listening")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.92))
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(isPastYear ? "No Plays Logged" : "Your Music Story Starts Here")
                        .font(.title3.weight(.heavy))
                        .foregroundStyle(.white)
                    Text(emptySubtitle)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.9))
                }
            }

            HStack(spacing: 10) {
                Button(action: onPlayStory) {
                    Label("Play Wrapped Story", systemImage: "sparkles")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(.purple)
                }
                .buttonStyle(.plain)

                if isCurrentYear && !isDecRevealActive {
                    Button(action: onPreviewPremiere) {
                        Label("Preview Dec 1", systemImage: "calendar.badge.clock")
                            .font(.caption.weight(.bold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(16)
        .background(
            LinearGradient(
                colors: [Color(red: 0.42, green: 0.12, blue: 0.78), Color(red: 0.90, green: 0.19, blue: 0.50), Color.orange],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }
}

private struct WrappedStatTile: View {
    let title: String
    let value: String
    let icon: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.subheadline.weight(.bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

private struct WrappedArtistAvatarView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(TrendingArtistsService.self) private var trendingService

    let artistName: String
    var trackPaths: [String] = []
    var size: CGFloat = 46
    var borderColor: Color = .white.opacity(0.28)
    var placeholderImage: UIImage? = nil

    private var remoteURL: URL? {
        _ = trendingService.artistPhotoVersion
        return trendingService.cachedArtistImageURL(for: artistName)
    }

    private var fallbackLocalArt: UIImage? {
        if let placeholderImage { return placeholderImage }
        for path in trackPaths {
            if let img = mediaManager.thumbnails[path] {
                return img
            }
        }
        return nil
    }

    private var initials: String {
        let parts = artistName.split(whereSeparator: { $0.isWhitespace })
        let letters = parts.prefix(2).compactMap(\.first).map { String($0).uppercased() }.joined()
        return letters.isEmpty ? "♫" : letters
    }

    var body: some View {
        ZStack {
            if let placeholderImage {
                Image(uiImage: placeholderImage)
                    .resizable()
                    .scaledToFill()
            } else if let remoteURL {
                RemoteArtworkImage(
                    url: remoteURL,
                    targetSize: CGSize(width: size, height: size),
                    contentMode: .fill
                ) {
                    fallbackContent
                }
            } else {
                fallbackContent
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(
            Circle().strokeBorder(borderColor, lineWidth: max(1.0, size * 0.035))
        )
        .shadow(color: .black.opacity(0.22), radius: 5, y: 2)
    }

    @ViewBuilder
    private var fallbackContent: some View {
        if let fallbackLocalArt {
            Image(uiImage: fallbackLocalArt)
                .resizable()
                .scaledToFill()
        } else {
            Circle()
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.45, green: 0.16, blue: 0.80), Color(red: 0.90, green: 0.22, blue: 0.52)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay {
                    Text(initials)
                        .font(.system(size: max(11, size * 0.36), weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                }
        }
    }
}

private struct WrappedArtistRowView: View {
    let rank: Int
    let artist: WrappedArtistRanking
    let progress: Double

    var body: some View {
        let safeProgress = progress.isFinite ? min(1.0, max(0.02, progress)) : 0.02
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Text("#\(rank)")
                    .font(.headline.weight(.heavy).monospacedDigit())
                    .foregroundStyle(rankColor)
                    .frame(width: 30, alignment: .leading)

                WrappedArtistAvatarView(
                    artistName: artist.canonicalName,
                    trackPaths: artist.trackEntries.compactMap(\.relativePath),
                    size: 46,
                    borderColor: rankColor.opacity(0.45)
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(artist.canonicalName)
                            .font(.subheadline.weight(.bold))
                            .lineLimit(1)
                        if let genre = artist.genre {
                            Text(genre)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.purple.opacity(0.14), in: Capsule())
                                .foregroundStyle(.purple)
                                .lineLimit(1)
                        }
                    }

                    Text("\(ListeningWrappedService.formatHoursMinutes(artist.totalSeconds)) • \(artist.playCount) streams (\(Int(artist.sharePercentage.rounded()))%)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }

            ProgressView(value: safeProgress)
                .tint(rankColor)
        }
        .padding(.vertical, 3)
    }

    private var rankColor: Color {
        switch rank {
        case 1: return .yellow
        case 2: return .orange
        case 3: return .pink
        default: return .accentColor
        }
    }
}

private struct WrappedMonthlyBarChart: View {
    let monthlyBreakdown: [(month: Int, label: String, seconds: Double)]
    let peakMonthName: String?
    let peakHourLabel: String

    var body: some View {
        let peakVal = max(1, monthlyBreakdown.map(\.seconds).max() ?? 1)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Monthly Listening")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(peakHourLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.indigo)
            }

            HStack(alignment: .bottom, spacing: 4) {
                ForEach(monthlyBreakdown, id: \.month) { entry in
                    let heightFrac = entry.seconds > 0 ? max(0.1, min(1.0, entry.seconds / peakVal)) : 0.04
                    VStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(entry.seconds > 0 ? Color.pink : Color.secondary.opacity(0.2))
                            .frame(height: 54 * heightFrac)
                        Text(String(entry.label.prefix(1)))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 74, alignment: .bottom)

            if let peakMonthName {
                Text("Biggest Month: \(peakMonthName)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.pink)
            }
        }
    }
}

// MARK: - Artist Detail & Merge

/// The part of a Wrapped song row that plays the song. Songs no longer saved on the phone just show their text.
private struct WrappedSongTapArea<Content: View>: View {
    @Environment(MediaManager.self) private var mediaManager

    let item: MediaItem?
    let showPlayerSheet: Binding<Bool>
    @ViewBuilder let content: Content

    var body: some View {
        let label = HStack(spacing: 12) {
            content
            Spacer(minLength: 4)
        }
        if let item {
            Button {
                mediaManager.playFromRow(item, showPlayerSheet: showPlayerSheet) {
                    mediaManager.play(item)
                }
            } label: {
                label.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            label
        }
    }
}

private struct WrappedArtistTrackRowModel: Identifiable {
    let id: String
    let rank: Int
    let title: String
    let seconds: Double
    let plays: Int
    let relativePath: String?
}

private struct WrappedArtistDetailView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(ListeningWrappedService.self) private var wrapped
    @Environment(TrendingArtistsService.self) private var trendingService
    @Environment(\.dismiss) private var dismiss

    let artistKey: String
    let initialArtist: WrappedArtistRanking
    let selectedYear: Int?
    let yearLabel: String
    let showPlayerSheet: Binding<Bool>

    @State private var showMergeAlert = false
    @State private var mergedName = ""
    @State private var verifyTargetItem: MediaItem?

    private var verifiedFilePaths: Set<String> {
        Set(
            mediaManager.customMetadataByPath.compactMap { path, meta in
                (meta.isArtistVerified == true && !(meta.artist?.isEmpty ?? true)) ? path : nil
            }
        )
    }

    private var liveArtist: WrappedArtistRanking {
        _ = wrapped.lastUpdatedTick
        let liveReport = wrapped.report(forYear: selectedYear, verifiedPaths: verifiedFilePaths)
        return liveReport.allArtists.first(where: { $0.normalizedKey == artistKey }) ?? initialArtist
    }

    private var trackRows: [WrappedArtistTrackRowModel] {
        var seenIDs = Set<String>()
        return liveArtist.trackEntries.enumerated().map { idx, entry in
            let baseID = entry.relativePath.map { "\($0)::\(entry.title)" } ?? entry.title
            let stableID = seenIDs.insert(baseID).inserted ? baseID : "\(baseID)#\(idx)"
            return WrappedArtistTrackRowModel(
                id: stableID,
                rank: idx + 1,
                title: entry.title,
                seconds: entry.seconds,
                plays: entry.plays,
                relativePath: entry.relativePath
            )
        }
    }

    private var canSaveMergedName: Bool {
        !mergedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let artist = liveArtist

        List {
            Section {
                HStack(spacing: 14) {
                    WrappedArtistAvatarView(
                        artistName: artist.canonicalName,
                        trackPaths: artist.trackEntries.compactMap(\.relativePath),
                        size: 72,
                        borderColor: Color.accentColor.opacity(0.45)
                    )

                    VStack(alignment: .leading, spacing: 6) {
                        Text(artist.canonicalName)
                            .font(.title2.weight(.heavy))
                        if let genre = artist.genre {
                            Text(genre)
                                .font(.caption.weight(.bold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.purple.opacity(0.16), in: Capsule())
                                .foregroundStyle(.purple)
                        }
                        Text("\(ListeningWrappedService.formatHoursMinutes(artist.totalSeconds)) across \(artist.playCount) streams in \(yearLabel)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                .task(id: artist.canonicalName) {
                    await trendingService.ensureArtistPhotos(for: [artist.canonicalName])
                }

                if artist.normalizedKey != "unknown artist" {
                    NavigationLink {
                        ArtistProfileView(artistName: artist.canonicalName, showPlayerSheet: showPlayerSheet)
                    } label: {
                        Label("Open Artist Profile & All Releases", systemImage: "music.mic")
                            .fontWeight(.semibold)
                    }
                }

                Button {
                    mergedName = artist.canonicalName == "Unknown Artist" ? "" : artist.canonicalName
                    showMergeAlert = true
                } label: {
                    Label("Assign or Merge Artist Name", systemImage: "pencil.and.outline")
                }

                if artist.normalizedKey != "unknown artist" {
                    Button(role: .destructive) {
                        _ = wrapped.markAsUploaderChannel(
                            artist.normalizedKey,
                            libraryItems: mediaManager.items,
                            metadataByPath: mediaManager.customMetadataByPath
                        )
                        dismiss()
                    } label: {
                        Label("Not an Artist (Uploader Channel)", systemImage: "tv.slash")
                    }
                }
            }

            Section("Songs Listened By \(artist.canonicalName)") {
                ForEach(trackRows) { entry in
                    let localItem = entry.relativePath.flatMap { rel in
                        mediaManager.items.first(where: { $0.relativePath == rel })
                    }
                    HStack(spacing: 12) {
                        WrappedSongTapArea(item: localItem, showPlayerSheet: showPlayerSheet) {
                            Text("#\(entry.rank)")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.title)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                Text("\(ListeningWrappedService.formatHoursMinutes(entry.seconds)) • \(entry.plays) streams")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let localItem {
                            Button {
                                verifyTargetItem = localItem
                            } label: {
                                Image(systemName: mediaManager.isArtistVerified(for: localItem) ? "checkmark.seal.fill" : "checkmark.seal")
                                    .font(.body)
                                    .foregroundStyle(mediaManager.isArtistVerified(for: localItem) ? .green : .orange)
                            }
                            .buttonStyle(.plain)

                            LocalSongMenuButton(item: localItem, onPlay: {
                                mediaManager.playFromRow(localItem, showPlayerSheet: showPlayerSheet) {
                                    mediaManager.play(localItem)
                                }
                            })
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .applyAppTheme()
        .navigationTitle(artist.canonicalName)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $verifyTargetItem) { target in
            VerifyTrackArtistSheet(item: target)
        }
        .alert("Assign or Merge Artist", isPresented: $showMergeAlert) {
            TextField("Artist name (e.g. Drake)", text: $mergedName)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let trimmed = mergedName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                wrapped.renameOrMergeArtist(oldKey: artist.normalizedKey, to: trimmed)
                dismiss()
            }
            .disabled(!canSaveMergedName)
        } message: {
            Text("Moves all listening time from \"\(artist.canonicalName)\" to the specified artist.")
        }
    }
}

// MARK: - Built-in Major Artist Catalog Browser

private struct ArtistCatalogBrowserView: View {
    @Environment(TrendingArtistsService.self) private var trendingService
    var showPlayerSheet: Binding<Bool>? = nil
    @State private var query = ""

    private var entries: [ArtistCatalogEntry] {
        ArtistDatabase.searchCatalog(query: query, limit: 150)
    }

    var body: some View {
        List(entries, id: \.canonicalName) { entry in
            let dynRec = trendingService.record(forArtistName: entry.canonicalName)
            NavigationLink {
                ArtistProfileView(
                    artistName: entry.canonicalName,
                    seedITunesID: dynRec?.iTunesArtistID,
                    seedDeezerID: dynRec?.deezerArtistID,
                    seedImageURL: dynRec?.imageURL,
                    showPlayerSheet: showPlayerSheet
                )
            } label: {
                HStack(spacing: 12) {
                    WrappedArtistAvatarView(
                        artistName: entry.canonicalName,
                        size: 40,
                        borderColor: Color.accentColor.opacity(0.28)
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(entry.canonicalName)
                                .font(.subheadline.weight(.semibold))
                            if dynRec?.isNewSinceStaticCatalog == true {
                                Text("TRENDING")
                                    .font(.caption2.weight(.heavy))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.pink.opacity(0.18), in: Capsule())
                                    .foregroundStyle(.pink)
                            }
                        }
                        if !entry.aliases.isEmpty {
                            Text("Also matches: \(entry.aliases.joined(separator: ", "))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    Text(entry.genre)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
        .listStyle(.plain)
        .applyAppTheme()
        .navigationTitle("Artist Catalog (\(ArtistDatabase.totalCatalogCount))")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Search artists or genres")
        .task(id: query) {
            await trendingService.ensureArtistPhotos(for: Array(entries.prefix(40)).map(\.canonicalName))
        }
    }
}

// MARK: - Full-Screen Story Wrapped Experience

struct WrappedStoryView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(ListeningWrappedService.self) private var wrapped
    @Environment(TrendingArtistsService.self) private var trendingService

    let year: Int?
    let isDecemberPremiere: Bool
    @Binding var isPresented: Bool

    @State private var currentSlide = 0
    @State private var posterArtistImages: [String: UIImage] = [:]
    @State private var shareItem: WrappedShareItem?
    @State private var isPreparingSharePoster = false

    private let slideCount = 6

    private var currentGregorianYear: Int {
        Calendar(identifier: .gregorian).component(.year, from: .now)
    }

    private var isAllTime: Bool { year == nil }

    private var verifiedFilePaths: Set<String> {
        Set(
            mediaManager.customMetadataByPath.compactMap { path, meta in
                (meta.isArtistVerified == true && !(meta.artist?.isEmpty ?? true)) ? path : nil
            }
        )
    }

    private var report: WrappedSummaryReport {
        _ = wrapped.lastUpdatedTick
        return wrapped.report(forYear: year, verifiedPaths: verifiedFilePaths)
    }

    private var introHeadline: String {
        if isDecemberPremiere {
            return "December 1st\nHas Arrived."
        }
        if isAllTime {
            return "Your All-Time\nSoundtrack."
        }
        if let yr = year, yr < currentGregorianYear {
            return "Your \(yr)\nin Sound."
        }
        return "Your Year\nin Sound."
    }

    private var topArtistKicker: String {
        if isAllTime {
            return "YOUR #1 ARTIST OF ALL TIME"
        }
        if let yr = year, yr < currentGregorianYear {
            return "YOUR #1 ARTIST OF \(yr)"
        }
        return "YOUR #1 ARTIST OF THE YEAR"
    }

    private var topArtistEmptySubtitle: String {
        if isAllTime {
            return "Play songs or videos offline to crown your #1 Artist of All Time."
        }
        if let yr = year, yr < currentGregorianYear {
            return "No tracks were recorded for \(yr)."
        }
        return "Play songs or videos offline to crown your #1 Artist on December 1st."
    }

    var body: some View {
        ZStack {
            slideGradient(for: currentSlide)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                HStack(spacing: 6) {
                    ForEach(0..<slideCount, id: \.self) { idx in
                        Capsule()
                            .fill(idx <= currentSlide ? Color.white : Color.white.opacity(0.3))
                            .frame(height: 4)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)

                HStack {
                    Text(isDecemberPremiere ? "DECEMBER 1 PREMIERE" : report.scopeLabel.uppercased())
                        .font(.caption.weight(.black))
                        .tracking(1.1)
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                    Button {
                        finishStory()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white.opacity(0.88))
                    }
                }
                .padding(.horizontal, 18)

                TabView(selection: $currentSlide) {
                    introSlide.tag(0)
                    topArtistCrownSlide.tag(1)
                    topFiveArtistsSlide.tag(2)
                    topSongsAndGenreSlide.tag(3)
                    rhythmAndPersonaSlide.tag(4)
                    finalPosterSlide.tag(5)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))

                HStack {
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            currentSlide = max(0, currentSlide - 1)
                        }
                    } label: {
                        Image(systemName: "chevron.left.circle.fill")
                            .font(.title)
                            .foregroundStyle(.white.opacity(currentSlide == 0 ? 0.25 : 0.9))
                    }
                    .disabled(currentSlide == 0)

                    Spacer()

                    Text("\(currentSlide + 1) / \(slideCount)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.85))

                    Spacer()

                    Button {
                        if currentSlide < slideCount - 1 {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                currentSlide += 1
                            }
                        } else {
                            finishStory()
                        }
                    } label: {
                        Image(systemName: currentSlide < slideCount - 1 ? "chevron.right.circle.fill" : "checkmark.circle.fill")
                            .font(.title)
                            .foregroundStyle(.white)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }
        }
        .task(id: year.map(String.init) ?? "all") {
            await trendingService.ensureArtistPhotos(for: report.allArtists.prefix(12).map(\.canonicalName))
            let imgs = await WrappedPosterExporter.loadArtistImages(for: report, existingImages: posterArtistImages)
            posterArtistImages.merge(imgs) { _, new in new }
        }
        .sheet(item: $shareItem) { item in
            WrappedShareActivitySheet(url: item.url)
        }
    }

    private func shareStoryPoster() {
        guard !isPreparingSharePoster else { return }
        isPreparingSharePoster = true
        let snapshotReport = report
        Task { @MainActor in
            defer { isPreparingSharePoster = false }
            let imgs = await WrappedPosterExporter.loadArtistImages(for: snapshotReport, existingImages: posterArtistImages)
            posterArtistImages.merge(imgs) { _, new in new }
            if let url = WrappedPosterExporter.renderPosterURL(for: snapshotReport, artistImages: posterArtistImages) {
                shareItem = WrappedShareItem(url: url)
            }
        }
    }

    private func finishStory() {
        let yr = year ?? currentGregorianYear
        if isDecemberPremiere {
            wrapped.markPremiereViewed(for: yr)
        }
        isPresented = false
    }

    private var introSlide: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer()
            Text(introHeadline)
                .font(.system(size: 40, weight: .black))
                .foregroundStyle(.white)

            Text("You pressed play \(report.totalPlays) times across \(report.activeDaysCount) days.")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white.opacity(0.92))

            VStack(alignment: .leading, spacing: 6) {
                Text(report.formattedDurationHero)
                    .font(.system(size: 52, weight: .black))
                    .foregroundStyle(.yellow)
                Text("Total listening time in \(report.scopeLabel)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .padding(.top, 8)

            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 28)
    }

    private var topArtistCrownSlide: some View {
        VStack(spacing: 18) {
            Spacer()
            if let hero = report.heroTopArtist {
                ZStack(alignment: .topTrailing) {
                    WrappedArtistAvatarView(
                        artistName: hero.canonicalName,
                        trackPaths: hero.trackEntries.compactMap(\.relativePath),
                        size: 132,
                        borderColor: .yellow
                    )
                    Image(systemName: "crown.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.yellow)
                        .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                        .offset(x: 6, y: -12)
                }

                Text(topArtistKicker)
                    .font(.caption.weight(.black))
                    .tracking(1.6)
                    .foregroundStyle(.white.opacity(0.85))

                Text(hero.canonicalName)
                    .font(.system(size: 42, weight: .black))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                    .minimumScaleFactor(0.6)

                if let genre = hero.genre {
                    Text(genre)
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(.white.opacity(0.22), in: Capsule())
                        .foregroundStyle(.white)
                }

                VStack(spacing: 6) {
                    Text("\(Int(hero.sharePercentage.rounded()))% of your total listening")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.yellow)
                    Text("\(ListeningWrappedService.formatHoursMinutes(hero.totalSeconds)) • \(hero.playCount) streams")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                    if let topSong = hero.topTrackTitle {
                        Text("Top Song: \"\(topSong)\"")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.top, 4)
                    }
                }
            } else {
                Text("No Tracks Played Yet")
                    .font(.title.weight(.black))
                    .foregroundStyle(.white)
                Text(topArtistEmptySubtitle)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white.opacity(0.85))
            }
            Spacer()
        }
        .padding(.horizontal, 28)
    }

    private var topFiveArtistsSlide: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer()
            Text("Your Top 5 Artists")
                .font(.system(size: 32, weight: .black))
                .foregroundStyle(.white)

            if report.namedArtists.isEmpty {
                Text("Keep listening to populate your Top 5 leaderboard.")
                    .foregroundStyle(.white.opacity(0.85))
            } else {
                let topList = Array(report.namedArtists.prefix(5))
                let maxSec = max(1, topList.first?.totalSeconds ?? 1)
                ForEach(Array(topList.enumerated()), id: \.element.id) { idx, artist in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 12) {
                            WrappedArtistAvatarView(
                                artistName: artist.canonicalName,
                                trackPaths: artist.trackEntries.compactMap(\.relativePath),
                                size: 42,
                                borderColor: .white.opacity(0.42)
                            )

                            Text("\(idx + 1). \(artist.canonicalName)")
                                .font(.title3.weight(.heavy))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Spacer()
                            Text(ListeningWrappedService.formatHoursMinutes(artist.totalSeconds))
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.yellow)
                        }
                        GeometryReader { geo in
                            Capsule()
                                .fill(.white.opacity(0.24))
                                .overlay(alignment: .leading) {
                                    Capsule()
                                        .fill(.white)
                                        .frame(width: max(12, geo.size.width * CGFloat(min(1.0, max(0, artist.totalSeconds / maxSec)))))
                                }
                        }
                        .frame(height: 8)
                    }
                }
            }
            Spacer()
        }
        .padding(.horizontal, 28)
    }

    private var topSongsAndGenreSlide: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer()
            Text("Your Top Songs")
                .font(.system(size: 32, weight: .black))
                .foregroundStyle(.white)

            if let topGenre = report.topGenres.first {
                Text("Top Sound: \(topGenre.genre) (\(Int(topGenre.percentage.rounded()))%)")
                    .font(.subheadline.weight(.bold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.white.opacity(0.2), in: Capsule())
                    .foregroundStyle(.yellow)
            }

            if report.topSongs.isEmpty {
                Text("No played songs recorded yet.")
                    .foregroundStyle(.white.opacity(0.85))
            } else {
                ForEach(Array(report.topSongs.prefix(5).enumerated()), id: \.element.id) { idx, song in
                    HStack(spacing: 12) {
                        Text("\(idx + 1)")
                            .font(.title2.weight(.black).monospacedDigit())
                            .foregroundStyle(.yellow)
                            .frame(width: 28, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.title)
                                .font(.headline.weight(.bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text("\(song.primaryArtist) • \(song.playCount) streams")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.85))
                        }
                    }
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 28)
    }

    private var rhythmAndPersonaSlide: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer()
            Image(systemName: report.personaSystemImage)
                .font(.system(size: 48))
                .foregroundStyle(.yellow)

            Text("LISTENING PERSONA")
                .font(.caption.weight(.black))
                .tracking(1.4)
                .foregroundStyle(.white.opacity(0.85))

            Text(report.personaTitle)
                .font(.system(size: 34, weight: .black))
                .foregroundStyle(.white)

            Text(report.personaSubtitle)
                .font(.headline.weight(.medium))
                .foregroundStyle(.white.opacity(0.9))

            Divider().background(.white.opacity(0.3))

            VStack(alignment: .leading, spacing: 6) {
                Text("Peak Listening Window: \(report.peakHourLabel)")
                if let peak = report.peakMonth {
                    Text("Biggest Music Month: \(peak.name) (\(ListeningWrappedService.formatHoursMinutes(peak.seconds)))")
                }
                Text("Longest Listening Streak: \(report.longestStreakDays) days")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)

            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 28)
    }

    private var finalPosterSlide: some View {
        VStack(spacing: 14) {
            GeometryReader { geo in
                let cardWidth: CGFloat = 360
                let cardHeight: CGFloat = 490
                let scale = min(
                    1.0,
                    min(
                        max(140, geo.size.width - 8) / cardWidth,
                        max(180, geo.size.height - 8) / cardHeight
                    )
                )
                WrappedPosterRenderCard(report: report, artistImages: posterArtistImages)
                    .scaleEffect(scale)
                    .frame(width: cardWidth * scale, height: cardHeight * scale)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 12) {
                Button {
                    shareStoryPoster()
                } label: {
                    HStack(spacing: 6) {
                        if isPreparingSharePoster {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.purple)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                        }
                        Text("Share Wrapped Card")
                    }
                    .font(.subheadline.weight(.bold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.white, in: Capsule())
                    .foregroundStyle(.purple)
                }
                .buttonStyle(.plain)
                .disabled(isPreparingSharePoster)

                Button("Finish") {
                    finishStory()
                }
                .font(.subheadline.weight(.bold))
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(.white.opacity(0.22), in: Capsule())
                .foregroundStyle(.white)
            }
            .padding(.bottom, 4)
        }
        .padding(.horizontal, 16)
    }

    private func slideGradient(for slide: Int) -> LinearGradient {
        let palettes: [[Color]] = [
            [Color(red: 0.12, green: 0.08, blue: 0.35), Color(red: 0.56, green: 0.14, blue: 0.65)],
            [Color(red: 0.72, green: 0.10, blue: 0.42), Color(red: 0.96, green: 0.44, blue: 0.14)],
            [Color(red: 0.08, green: 0.25, blue: 0.52), Color(red: 0.14, green: 0.62, blue: 0.56)],
            [Color(red: 0.35, green: 0.10, blue: 0.55), Color(red: 0.85, green: 0.20, blue: 0.45)],
            [Color(red: 0.10, green: 0.12, blue: 0.25), Color(red: 0.36, green: 0.22, blue: 0.72)],
            [Color(red: 0.16, green: 0.06, blue: 0.32), Color(red: 0.78, green: 0.16, blue: 0.48)]
        ]
        let cols = palettes[slide % palettes.count]
        return LinearGradient(colors: cols, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

// MARK: - Shareable Poster Card & Renderer

private struct WrappedShareActivitySheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.permittedArrowDirections = []
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct WrappedPosterRenderCard: View {
    let report: WrappedSummaryReport
    var artistImages: [String: UIImage] = [:]

    @ViewBuilder
    private func posterAvatar(for artist: WrappedArtistRanking, size: CGFloat) -> some View {
        if let uiImg = artistImages[artist.normalizedKey] {
            Image(uiImage: uiImg)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.42), lineWidth: 1))
        } else {
            let initials = artist.canonicalName
                .split(whereSeparator: { $0.isWhitespace })
                .prefix(2)
                .compactMap(\.first)
                .map { String($0).uppercased() }
                .joined()
            Circle()
                .fill(.white.opacity(0.22))
                .frame(width: size, height: size)
                .overlay {
                    Text(initials.isEmpty ? "♫" : initials)
                        .font(.system(size: max(8, size * 0.40), weight: .bold))
                        .foregroundStyle(.white)
                }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(report.scopeLabel.uppercased())
                    .font(.caption.weight(.black))
                    .tracking(1.5)
                    .foregroundStyle(.yellow)
                Spacer()
                Text("MuseJRM")
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(.white.opacity(0.75))
            }

            if let hero = report.heroTopArtist {
                HStack(spacing: 12) {
                    posterAvatar(for: hero, size: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("#1 TOP ARTIST")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white.opacity(0.75))
                        Text(hero.canonicalName)
                            .font(.title.weight(.black))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                }
            }

            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("TOP ARTISTS")
                        .font(.caption2.weight(.black))
                        .foregroundStyle(.yellow)
                    ForEach(Array(report.namedArtists.prefix(5).enumerated()), id: \.element.id) { idx, a in
                        HStack(spacing: 6) {
                            posterAvatar(for: a, size: 18)
                            Text("\(idx + 1). \(a.canonicalName)")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                    }
                    if report.namedArtists.isEmpty {
                        Text("Press play to track")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 5) {
                    Text("TOP SONGS")
                        .font(.caption2.weight(.black))
                        .foregroundStyle(.yellow)
                    ForEach(Array(report.topSongs.prefix(5).enumerated()), id: \.element.id) { idx, s in
                        Text("\(idx + 1). \(s.title)")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    if report.topSongs.isEmpty {
                        Text("No streams yet")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider().background(.white.opacity(0.25))

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("MINUTES LISTENED")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white.opacity(0.7))
                    Text("\(report.totalMinutes)")
                        .font(.title2.weight(.black))
                        .foregroundStyle(.yellow)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    Text("TOP GENRE")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white.opacity(0.7))
                    Text(report.topGenres.first?.genre ?? report.personaTitle)
                        .font(.subheadline.weight(.heavy))
                        .foregroundStyle(.white)
                }
            }
        }
        .padding(22)
        .frame(width: 360)
        .background(
            LinearGradient(
                colors: [Color(red: 0.16, green: 0.08, blue: 0.38), Color(red: 0.78, green: 0.16, blue: 0.48), Color.orange],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 24, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(.white.opacity(0.25), lineWidth: 1)
        }
    }
}

private enum WrappedPosterExporter {
    @MainActor
    static func loadArtistImages(
        for report: WrappedSummaryReport,
        existingImages: [String: UIImage] = [:]
    ) async -> [String: UIImage] {
        var targets: [WrappedArtistRanking] = []
        if let hero = report.heroTopArtist { targets.append(hero) }
        for a in report.namedArtists.prefix(5) {
            if !targets.contains(where: { $0.normalizedKey == a.normalizedKey }) {
                targets.append(a)
            }
        }

        var result = existingImages
        var remotePairs: [(key: String, url: URL)] = []

        for artist in targets where result[artist.normalizedKey] == nil {
            if let url = TrendingArtistsService.shared.cachedArtistImageURL(for: artist.canonicalName) {
                remotePairs.append((artist.normalizedKey, url))
            } else {
                for relPath in artist.trackEntries.compactMap(\.relativePath) {
                    if let localImg = MediaManager.shared.thumbnails[relPath] {
                        result[artist.normalizedKey] = localImg
                        break
                    }
                }
            }
        }

        if !remotePairs.isEmpty {
            let downloaded = await withTaskGroup(of: (String, UIImage?).self) { group in
                for pair in remotePairs {
                    group.addTask {
                        var req = URLRequest(url: pair.url)
                        req.timeoutInterval = 8
                        guard let (data, resp) = try? await URLSession.shared.data(for: req),
                              let http = resp as? HTTPURLResponse,
                              (200...299).contains(http.statusCode),
                              let img = UIImage(data: data) else {
                            return (pair.key, nil)
                        }
                        return (pair.key, img)
                    }
                }
                var dict: [String: UIImage] = [:]
                for await (k, img) in group {
                    if let img { dict[k] = img }
                }
                return dict
            }
            for (k, img) in downloaded {
                result[k] = img
            }
        }
        return result
    }

    @MainActor
    static func renderPosterURL(for report: WrappedSummaryReport, artistImages: [String: UIImage] = [:]) -> URL? {
        let poster = WrappedPosterRenderCard(report: report, artistImages: artistImages)
        let renderer = ImageRenderer(content: poster)
        renderer.scale = 3.0
        guard let image = renderer.uiImage,
              let data = image.pngData() else {
            return nil
        }
        let fileName = report.year.map { "MuseJRM-Wrapped-\($0).png" } ?? "MuseJRM-AllTime-Wrapped.png"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        try? data.write(to: url, options: [.atomic])
        return url
    }
}

private struct WrappedDashboardPresentationModifier: ViewModifier {
    @Environment(ListeningWrappedService.self) private var wrapped
    @Environment(TrendingArtistsService.self) private var trendingService

    @Binding var selectedYear: Int?
    @Binding var didApplyInitialYear: Bool
    @Binding var showStoryPresentation: Bool
    @Binding var isPremiereMode: Bool
    @Binding var didAutoLaunchStory: Bool
    @Binding var editingArtist: WrappedArtistRanking?
    @Binding var renameArtistInput: String
    @Binding var cachedArtistImages: [String: UIImage]

    let initialStartStory: Bool
    let report: WrappedSummaryReport

    private var canApplyRename: Bool {
        !renameArtistInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                if !didApplyInitialYear {
                    didApplyInitialYear = true
                    selectedYear = wrapped.defaultSelectedYear
                }
                if initialStartStory && !didAutoLaunchStory {
                    didAutoLaunchStory = true
                    let currentYear = Calendar(identifier: .gregorian).component(.year, from: .now)
                    isPremiereMode = (selectedYear == currentYear) && ListeningWrappedService.isDecemberRevealActive()
                    showStoryPresentation = true
                }
            }
            .task(id: "\(selectedYear.map(String.init) ?? "all")-\(report.allArtists.count)") {
                await trendingService.ensureArtistPhotos(for: report.allArtists.prefix(20).map(\.canonicalName))
                let imgs = await WrappedPosterExporter.loadArtistImages(
                    for: report,
                    existingImages: cachedArtistImages
                )
                cachedArtistImages.merge(imgs) { _, new in new }
            }
            .fullScreenCover(isPresented: $showStoryPresentation) {
                WrappedStoryView(
                    year: selectedYear,
                    isDecemberPremiere: isPremiereMode,
                    isPresented: $showStoryPresentation
                )
            }
            .alert("Rename or Merge Artist", isPresented: Binding(
                get: { editingArtist != nil },
                set: { if !$0 { editingArtist = nil } }
            )) {
                TextField("Correct artist name", text: $renameArtistInput)
                Button("Cancel", role: .cancel) { editingArtist = nil }
                Button("Apply") {
                    let trimmed = renameArtistInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, let target = editingArtist else { return }
                    wrapped.renameOrMergeArtist(oldKey: target.normalizedKey, to: trimmed)
                    editingArtist = nil
                }
                .disabled(!canApplyRename)
            } message: {
                Text("Standardizes past plays and merges future plays under this artist name across Wrapped.")
            }
    }
}
