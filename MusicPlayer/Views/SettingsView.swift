import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

private struct AppIconChoice: Identifiable {
    let id: String
    let title: String
    let iconName: String
    let previewColor: Color

    static let all: [AppIconChoice] = [
        AppIconChoice(id: "default", title: "Default", iconName: "", previewColor: .indigo),
        AppIconChoice(id: "dark", title: "Dark", iconName: "AppIcon-Dark", previewColor: Color(white: 0.15)),
        AppIconChoice(id: "light", title: "Light", iconName: "AppIcon-Light", previewColor: Color(red: 0.2, green: 0.45, blue: 0.9)),
        AppIconChoice(id: "midnight", title: "Midnight", iconName: "AppIcon-Midnight", previewColor: Color(red: 0.12, green: 0.22, blue: 0.55)),
        AppIconChoice(id: "amber", title: "Amber", iconName: "AppIcon-Amber", previewColor: .orange)
    ]
}

struct SettingsView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(AppSettings.self) private var settings
    @Environment(BrowserStore.self) private var browserStore
    @Environment(WiFiTransferServer.self) private var wifiServer
    @Binding var showPlayerSheet: Bool

    private enum SettingsSheet: Identifiable {
        case wifi
        case backup
        case equalizer
        case mangaReader
        case wrapped

        var id: Int { hashValue }
    }

    private enum DestructiveClearAction: Identifiable {
        case streamCache
        case browsingHistory
        case diagnosticsLog

        var id: Int { hashValue }

        var title: String {
            switch self {
            case .streamCache: return "Clear Stream Cache?"
            case .browsingHistory: return "Clear Browsing History?"
            case .diagnosticsLog: return "Clear Diagnostics Log?"
            }
        }

        var confirmTitle: String {
            switch self {
            case .streamCache: return "Clear Stream Cache"
            case .browsingHistory: return "Clear History & Cookies"
            case .diagnosticsLog: return "Clear Diagnostics Log"
            }
        }

        var message: String {
            switch self {
            case .streamCache:
                return "Removes temporary cached stream data. Your offline songs, videos, and playlists are not affected."
            case .browsingHistory:
                return "Removes browsing history, cookies, and cached website data from the in-app browser."
            case .diagnosticsLog:
                return "Deletes all saved sync and song identification diagnostic entries from this device."
            }
        }
    }

    @State private var activeSheet: SettingsSheet?
    @State private var pendingDestructiveClear: DestructiveClearAction?
    @State private var showClearedAlert = false
    @State private var diagnosticsCount = 0
    @State private var cachedStreamBytes: Int64 = 0

    @State private var selectedBackgroundPhoto: PhotosPickerItem?
    @State private var showBackgroundFileImporter = false

    private let durationOptions = [0, 10, 30, 60, 120]

    var body: some View {
        @Bindable var settings = settings

        NavigationStack {
            Form {
                Section("Appearance & Custom Theme") {
                    Picker("Theme", selection: $settings.appearanceMode) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    NavigationLink {
                        AppIconsPickerView(showPlayerSheet: $showPlayerSheet)
                    } label: {
                        HStack(spacing: 12) {
                            if settings.useCustomAppIcon, let customIcon = settings.customAppIconImage {
                                Image(uiImage: customIcon)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 28, height: 28)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            } else {
                                Image(systemName: "app.badge")
                                    .foregroundStyle(Color.accentColor)
                            }
                            Text("App Icon")
                            Spacer()
                            Text(currentIconLabel)
                                .foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 12) {
                            if let bgImage = settings.customBackgroundImage {
                                Image(uiImage: bgImage)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 48, height: 48)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            } else {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.accentColor.opacity(0.15))
                                    .frame(width: 48, height: 48)
                                    .overlay {
                                        Image(systemName: "photo.on.rectangle")
                                            .foregroundStyle(Color.accentColor)
                                    }
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text("App Background Picture")
                                    .font(.subheadline.weight(.semibold))
                                Text(settings.customBackgroundImage != nil ? "Custom background active" : "Upload a photo for the app background")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        HStack(spacing: 10) {
                            PhotosPicker(selection: $selectedBackgroundPhoto, matching: .images) {
                                Label("Photos", systemImage: "photo")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)

                            Button {
                                showBackgroundFileImporter = true
                            } label: {
                                Label("Files", systemImage: "folder")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)

                            if settings.customBackgroundImage != nil {
                                Button(role: .destructive) {
                                    settings.clearCustomBackgroundImage()
                                    mediaManager.statusMessage = "Removed background picture"
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                    .padding(.vertical, 4)

                    if settings.customBackgroundImage != nil {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Background Dimming")
                                    .font(.subheadline)
                                Spacer()
                                Text("\(Int(settings.backgroundDimOpacity * 100))%")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $settings.backgroundDimOpacity, in: 0.0...0.85, step: 0.05)
                        }

                        Toggle("Blur Background Picture", isOn: $settings.backgroundBlurEnabled)
                    }

                    Toggle("Custom Background Color", isOn: $settings.useCustomBackgroundColor)

                    if settings.useCustomBackgroundColor {
                        ColorPicker(
                            "App Background Color",
                            selection: Binding(
                                get: { settings.customBackgroundColor },
                                set: { settings.customBackgroundColor = $0 }
                            ),
                            supportsOpacity: false
                        )
                    }

                    Toggle("Custom Letters / Text Color", isOn: $settings.useCustomTextColor)

                    if settings.useCustomTextColor {
                        ColorPicker(
                            "Letters & Text Color",
                            selection: Binding(
                                get: { settings.customTextColor },
                                set: { settings.customTextColor = $0 }
                            ),
                            supportsOpacity: false
                        )
                    }

                    if settings.hasCustomBackground || settings.hasCustomTextColor {
                        Button(role: .destructive) {
                            settings.resetCustomTheme()
                            mediaManager.statusMessage = "Reset background & text colors to default"
                        } label: {
                            Label("Reset Background & Text Colors", systemImage: "arrow.counterclockwise")
                        }
                    }
                }

                Section("Player & Tools") {
                    Toggle("Quick access to Last Playlist", isOn: $settings.quickAccessLastPlaylist)

                    Toggle(isOn: $settings.autoPlayOnBluetoothConnect) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Auto-Play on Bluetooth Connect")
                            Text("Starts a shuffled playlist when Bluetooth headphones or car audio connect (rolls into Discover Queue after the last song). Tip: add a Shortcuts Automation for Bluetooth → \"Auto-Play Random Playlist\" to wake MuseJRM from closed and take priority over Apple Music.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $settings.officialAudioForYouTubeSearch) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Official audio for YouTube search")
                            Text("Better for lyrics")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $settings.lyricAnalysisEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Voice Recognition")
                            Text("Listens to songs after they cache to time lyrics word by word. Off = the app never listens on its own: faster caching and a cooler phone")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $settings.keepImportingWhenLocked) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Background Sync & Analysis Keep-Alive")
                            Text("Plays silence while downloads, caching, or song analysis run in the background and nothing else is playing, so iOS doesn't pause them. Never interrupts your music.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onChange(of: settings.keepImportingWhenLocked) { _, enabled in
                        if !enabled {
                            ImportKeepAlive.shared.stop()
                        } else {
                            BackgroundWorkCoordinator.shared.refreshBackgroundState()
                        }
                    }

                    Toggle(isOn: $settings.autoIdentifyImportedSongs) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Auto-Identify Imported Songs")
                            Text("Fixes each imported song's title, artist, album and cover art so lyrics match. Uses the playlist, YouTube's Music info and music catalogs; only renames when two sources agree")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            if let reason = SongIdentificationService.shared.engineUnavailableReason {
                                Text(reason)
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }

                    Toggle(isOn: $settings.autoAISyncLyrics) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Auto-Sync & Recognize Lyrics")
                            Text("Automatically identifies and aligns mismatched lyrics while playing")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $settings.crossfadeEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Fade Between Songs (Crossfade)")
                            Text(settings.crossfadeEnabled
                                 ? String(format: "Smoothly blends songs over %.1fs", settings.crossfadeDurationSeconds)
                                 : "Seamless transition between audio tracks")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if settings.crossfadeEnabled {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Fade Duration")
                                    .font(.subheadline)
                                Spacer()
                                Text(String(format: "%.1f sec", settings.crossfadeDurationSeconds))
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                            Slider(value: $settings.crossfadeDurationSeconds, in: 1...12, step: 0.5)
                            HStack {
                                Text("1s")
                                Spacer()
                                Text("6s")
                                Spacer()
                                Text("12s")
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }

                    Button {
                        activeSheet = .equalizer
                    } label: {
                        Label("5-Band Audio Equalizer", systemImage: "slider.vertical.3")
                    }

                    Button {
                        activeSheet = .wrapped
                    } label: {
                        Label("Listening Wrapped & Dec 1st Reveal", systemImage: "sparkles")
                    }

                    Button {
                        activeSheet = .wifi
                    } label: {
                        HStack {
                            Label("Wi-Fi Transfer", systemImage: "antenna.radiowaves.left.and.right")
                            Spacer()
                            if wifiServer.isRunning {
                                Text("Running")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.green)
                            }
                        }
                    }

                    Button {
                        activeSheet = .backup
                    } label: {
                        HStack {
                            Label("Backup & Restore All Songs/Videos", systemImage: "externaldrive.badge.icloud")
                            Spacer()
                            if let last = LibraryBackupService.shared.lastBackupDate {
                                Text(last, style: .relative)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    NavigationLink {
                        StorageManagerView()
                    } label: {
                        HStack {
                            Label("Storage & Auto-Cleanup", systemImage: "internaldrive")
                            Spacer()
                            Text(settings.autoCleanUnlikedEnabled ? "Auto On" : "Manual")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        MusicPlayerShortcuts.updateAppShortcutParameters()
                        mediaManager.statusMessage = "Refreshed Siri \"JRM\" shortcuts (try \"Hey Siri, ask JRM\")"
                    } label: {
                        HStack {
                            Label("Refresh Siri \"JRM\" Shortcuts", systemImage: "waveform.circle")
                            Spacer()
                            Text("Ask JRM")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Video Setting") {
                    VStack(alignment: .leading, spacing: 4) {
                        Picker("Cache Audio Only", selection: $settings.cacheAudioOnlyMode) {
                            ForEach(CacheAudioOnlyMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                        Text(settings.cacheAudioOnlyMode.summary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    Toggle(
                        "Ask before caching",
                        isOn: Binding(
                            get: { settings.askBeforeCaching },
                            set: { settings.setAskBeforeCaching($0) }
                        )
                    )

                    Toggle(
                        "Enable Automatic Caching",
                        isOn: Binding(
                            get: { settings.autoCacheDetectedMedia },
                            set: { settings.setAutoCacheDetectedMedia($0) }
                        )
                    )

                    Toggle("Open Player After Caching", isOn: $settings.autoOpenPlayerAfterCache)

                    Toggle("Save Cached Media to Playlist", isOn: $settings.autoAddDownloadsToPlaylist)

                    if settings.autoAddDownloadsToPlaylist {
                        Picker("Download Playlist", selection: $settings.targetDownloadPlaylistIDString) {
                            Text("Auto (\"Last Played\")").tag("")
                            ForEach(mediaManager.playlists) { playlist in
                                Text(playlist.name).tag(playlist.id.uuidString)
                            }
                        }
                    }

                    Picker("Only cache videos with duration less than", selection: $settings.maxCacheDurationMinutes) {
                        Text("No Limit").tag(0)
                        ForEach(durationOptions.filter { $0 > 0 }, id: \.self) { mins in
                            Text("\(mins) min").tag(mins)
                        }
                    }

                    Toggle("Inline video player", isOn: $settings.inlineVideoPlayback)
                    Toggle(isOn: $settings.videoWindowWhenLeavingApp) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Video window when leaving the app")
                            Text("Keeps the video on your Home Screen in a small window")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle("Web page dark mode", isOn: $settings.webDarkModeEnabled)
                    Toggle("Ad-Block", isOn: $settings.adBlockEnabled)

                    if !settings.suppressedCacheHosts.isEmpty {
                        Button("Reset \"Don't Remind\" Sites (\(settings.suppressedCacheHosts.count))") {
                            settings.clearSuppressedCacheHosts()
                            mediaManager.statusMessage = "Cleared muted prompt sites"
                        }
                    }
                }

                Section("Browser & Reader") {
                    Button {
                        activeSheet = .mangaReader
                    } label: {
                        Label("Open Manga & Story Reader", systemImage: "book.pages")
                    }

                    Picker("Search Engine", selection: $settings.searchEngine) {
                        ForEach(SearchEngineOption.allCases) { engine in
                            Text(engine.rawValue).tag(engine)
                        }
                    }

                    Picker("Reading Direction", selection: $settings.readingDirection) {
                        ForEach(ReadingDirection.allCases) { dir in
                            Text(dir.displayTitle).tag(dir)
                        }
                    }
                }

                Section("System & Privacy") {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label("Language", systemImage: "globe")
                    }

                    Button(role: .destructive) {
                        pendingDestructiveClear = .streamCache
                    } label: {
                        HStack {
                            Label("Clear Stream Cache", systemImage: "internaldrive")
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: cachedStreamBytes, countStyle: .file))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button(role: .destructive) {
                        pendingDestructiveClear = .browsingHistory
                    } label: {
                        Label("Clear History", systemImage: "trash")
                    }
                }

                Section {
                    SpeechModelSettingsRow()
                } header: {
                    Text("Lyrics Speech Model")
                } footer: {
                    Text("One-time download used to hear lyrics in songs with adlibs or no published lyrics, and to measure lyric timing. Use Wi-Fi.")
                }

                Section("Storage & About") {
                    LabeledContent("App Version", value: appVersionLabel)
                    LabeledContent("Stored Media", value: "\(mediaManager.items.count) items")
                    LabeledContent("Documents & Files", value: "\(mediaManager.otherFiles.count) files")
                    LabeledContent("Folders", value: "\(mediaManager.folders.count)")
                    LabeledContent("Total Size", value: mediaManager.formattedTotalStorage)
                    LabeledContent("Ads & Tracking", value: "None (100% Ad-Free)")

                    Button {
                        exportSyncDiagnostics()
                    } label: {
                        HStack {
                            Label("Export Sync & Song ID Diagnostics", systemImage: "square.and.arrow.up")
                            Spacer()
                            Text("\(diagnosticsCount) \(diagnosticsCount == 1 ? "track" : "tracks")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button(role: .destructive) {
                        pendingDestructiveClear = .diagnosticsLog
                    } label: {
                        Label("Clear Diagnostics Log", systemImage: "trash")
                    }
                }
            }
            .navigationTitle("Settings")
            .onAppear {
                syncTargetDownloadPlaylist()
                diagnosticsCount = SyncDiagnosticsService.shared.recordCount()
                cachedStreamBytes = LocalMediaCacheProxy.shared.cachedBytes
            }
            .onChange(of: mediaManager.playlists) { _, _ in
                syncTargetDownloadPlaylist()
            }
            .onChange(of: selectedBackgroundPhoto) { _, newItem in
                guard let newItem else { return }
                selectedBackgroundPhoto = nil
                Task {
                    if let data = try? await newItem.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        await MainActor.run {
                            settings.saveCustomBackgroundImage(image)
                            mediaManager.statusMessage = "Updated app background picture"
                        }
                    }
                }
            }
            .fileImporter(
                isPresented: $showBackgroundFileImporter,
                allowedContentTypes: [.image],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    let didAccess = url.startAccessingSecurityScopedResource()
                    defer {
                        if didAccess { url.stopAccessingSecurityScopedResource() }
                    }
                    if let data = try? Data(contentsOf: url),
                       let image = UIImage(data: data) {
                        settings.saveCustomBackgroundImage(image)
                        mediaManager.statusMessage = "Updated app background picture"
                    } else {
                        mediaManager.errorMessage = "Could not load selected image file."
                    }
                }
            }
            .miniPlayerInset(showPlayerSheet: $showPlayerSheet)
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .wifi:
                    WiFiTransferView()
                case .backup:
                    LibraryBackupSheet()
                case .equalizer:
                    EqualizerView()
                case .mangaReader:
                    MangaLibrarySheetView()
                case .wrapped:
                    WrappedDashboardSheet()
                }
            }
            .confirmationDialog(
                pendingDestructiveClear?.title ?? "",
                isPresented: Binding(
                    get: { pendingDestructiveClear != nil },
                    set: { if !$0 { pendingDestructiveClear = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDestructiveClear
            ) { action in
                Button(action.confirmTitle, role: .destructive) {
                    performDestructiveClear(action)
                }
                Button("Cancel", role: .cancel) {}
            } message: { action in
                Text(action.message)
            }
            .alert("History Cleared", isPresented: $showClearedAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Browsing history, cookies, and website caches have been removed.")
            }
        }
    }

    private func performDestructiveClear(_ action: DestructiveClearAction) {
        switch action {
        case .streamCache:
            LocalMediaCacheProxy.shared.clearCache()
            URLCache.shared.removeAllCachedResponses()
            MediaInterceptURLProtocol.sharedCache.removeAllCachedResponses()
            cachedStreamBytes = LocalMediaCacheProxy.shared.cachedBytes
            mediaManager.statusMessage = "Cleared media stream cache"
        case .browsingHistory:
            let startedAt = Date()
            browserStore.clearHistory()
            let dataStore = WKWebsiteDataStore.default()
            let allTypes = WKWebsiteDataStore.allWebsiteDataTypes()
            dataStore.fetchDataRecords(ofTypes: allTypes) { records in
                dataStore.removeData(ofTypes: allTypes, for: records) {
                    let remainingDelay = max(0, 0.35 - Date().timeIntervalSince(startedAt))
                    DispatchQueue.main.asyncAfter(deadline: .now() + remainingDelay) {
                        showClearedAlert = true
                    }
                }
            }
        case .diagnosticsLog:
            SyncDiagnosticsService.shared.clearAll()
            diagnosticsCount = 0
            mediaManager.statusMessage = "Cleared sync diagnostics log"
        }
    }

    private var appVersionLabel: String {
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let build = (info?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch (version, build) {
        case let (v?, b?) where !v.isEmpty && !b.isEmpty:
            return "v\(v) (Build \(b))"
        case let (v?, _) where !v.isEmpty:
            return "v\(v)"
        case let (_, b?) where !b.isEmpty:
            return "Build \(b)"
        default:
            return "Unknown"
        }
    }

    private var currentIconLabel: String {
        if settings.useCustomAppIcon && settings.customAppIconImage != nil {
            return "Custom Picture"
        }
        return AppIconChoice.all.first(where: { $0.iconName == settings.selectedAppIconName })?.title ?? "Default"
    }

    private func exportSyncDiagnostics() {
        guard let url = SyncDiagnosticsService.shared.exportDiagnosticsFileURL() else {
            mediaManager.errorMessage = "Could not export diagnostics log."
            return
        }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController ?? scene.windows.first?.rootViewController else {
            return
        }
        var presenter = root
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        if let pop = activity.popoverPresentationController {
            pop.sourceView = presenter.view
            pop.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
        }
        presenter.present(activity, animated: true)
    }

    private func syncTargetDownloadPlaylist() {
        guard !settings.targetDownloadPlaylistIDString.isEmpty else { return }
        if !mediaManager.playlists.contains(where: { $0.id.uuidString == settings.targetDownloadPlaylistIDString }) {
            settings.targetDownloadPlaylistIDString = ""
        }
    }
}

private struct AppIconsPickerView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(MediaManager.self) private var mediaManager
    @Binding var showPlayerSheet: Bool

    @State private var iconErrorMessage: String?
    @State private var selectedIconPhoto: PhotosPickerItem?
    @State private var showIconFileImporter = false

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 14) {
                        if let customIcon = settings.customAppIconImage {
                            Image(uiImage: customIcon)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                        } else {
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(Color.accentColor.opacity(0.16))
                                .frame(width: 56, height: 56)
                                .overlay {
                                    Image(systemName: "photo.badge.plus")
                                        .font(.title3)
                                        .foregroundStyle(Color.accentColor)
                                }
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text("Custom App Icon Picture")
                                .font(.body.weight(.semibold))
                            Text(
                                settings.customAppIconImage != nil
                                    ? "Used for in-app branding & default player artwork"
                                    : "Upload any picture from Photos or Files"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }

                        Spacer()

                        if settings.useCustomAppIcon && settings.customAppIconImage != nil {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.accentColor)
                        }
                    }

                    HStack(spacing: 10) {
                        PhotosPicker(selection: $selectedIconPhoto, matching: .images) {
                            Label("Upload Photo", systemImage: "photo")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            showIconFileImporter = true
                        } label: {
                            Label("From Files", systemImage: "folder")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }

                    if settings.customAppIconImage != nil {
                        HStack(spacing: 10) {
                            if !settings.useCustomAppIcon {
                                Button {
                                    settings.useCustomAppIcon = true
                                } label: {
                                    Label("Use Custom Picture", systemImage: "checkmark.circle")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                            }

                            Button(role: .destructive) {
                                settings.clearCustomAppIcon()
                                mediaManager.statusMessage = "Removed custom app icon picture"
                            } label: {
                                Label("Remove Custom Picture", systemImage: "trash")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("Custom Uploaded Picture")
            } footer: {
                Text("Your custom uploaded picture is displayed across the app and as default player artwork. You can also select one of the built-in iOS Home Screen icons below.")
            }

            Section("Home Screen Icons") {
                ForEach(AppIconChoice.all) { choice in
                    let isSelected = !settings.useCustomAppIcon && settings.selectedAppIconName == choice.iconName
                    Button {
                        applyIcon(choice)
                    } label: {
                        HStack(spacing: 14) {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(choice.previewColor.gradient)
                                .frame(width: 48, height: 48)
                                .overlay {
                                    Image(systemName: "play.circle.fill")
                                        .font(.title2)
                                        .foregroundStyle(.white)
                                }

                            Text(choice.title)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)

                            Spacer()

                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .miniPlayerInset(showPlayerSheet: $showPlayerSheet)
        .navigationTitle("App Icons")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: selectedIconPhoto) { _, newItem in
            guard let newItem else { return }
            selectedIconPhoto = nil
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    await MainActor.run {
                        settings.saveCustomAppIcon(image)
                        mediaManager.statusMessage = "Saved custom app icon picture"
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $showIconFileImporter,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                let didAccess = url.startAccessingSecurityScopedResource()
                defer {
                    if didAccess { url.stopAccessingSecurityScopedResource() }
                }
                if let data = try? Data(contentsOf: url),
                   let image = UIImage(data: data) {
                    settings.saveCustomAppIcon(image)
                    mediaManager.statusMessage = "Saved custom app icon picture"
                } else {
                    iconErrorMessage = "Could not load the selected image file."
                }
            }
        }
        .alert(
            "App Icon Notice",
            isPresented: Binding(
                get: { iconErrorMessage != nil },
                set: { if !$0 { iconErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { iconErrorMessage = nil }
        } message: {
            Text(iconErrorMessage ?? "")
        }
    }

    private func applyIcon(_ choice: AppIconChoice) {
        guard UIApplication.shared.supportsAlternateIcons else {
            iconErrorMessage = "Alternate app icons are not supported on this device."
            return
        }
        let target: String? = choice.iconName.isEmpty ? nil : choice.iconName
        UIApplication.shared.setAlternateIconName(target) { error in
            DispatchQueue.main.async {
                if let error {
                    iconErrorMessage = "Could not switch app icon: \(error.localizedDescription)"
                } else {
                    settings.useCustomAppIcon = false
                    settings.selectedAppIconName = choice.iconName
                }
            }
        }
    }
}

/// Download status, progress bar and manual download button for the on-device lyrics speech model.
private struct SpeechModelSettingsRow: View {
    private var status: SpeechModelStatus { SpeechModelStatus.shared }
    private var keeper: ModelKeeper { ModelKeeper.shared }

    private enum FolderPurpose { case save, restore }
    @State private var confirmStopKeeping = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Speech Model", systemImage: "waveform")
                Spacer()
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(status.phase == .failed ? Color.red : Color.secondary)
            }

            if status.phase == .ready && status.upgradeInProgress {
                Text("Lyrics already work. Finishing a faster setup in the background.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            separatorRow

            if status.phase == .downloading {
                ProgressView(value: status.fraction)
                Text("Downloading… \(Int((status.fraction * 100).rounded()))%")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if status.phase == .preparing {
                setupProgressView
            }

            if status.phase == .failed, let detail = status.detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            if status.phase == .notDownloaded || status.phase == .failed || status.phase == .downloaded {
                Button {
                    Task { await WhisperTranscriptionEngine.shared.downloadNow() }
                } label: {
                    Label(status.phase == .downloaded ? "Load Now" : (status.phase == .failed ? "Try Again" : "Download Now"),
                          systemImage: "arrow.down.circle")
                }
            }

            OwnModelsKeyRow()

            keepModelsSection
        }
        .padding(.vertical, 2)
        .confirmationDialog("Stop keeping the models?", isPresented: $confirmStopKeeping, titleVisibility: .visible) {
            Button("Delete Saved Copy", role: .destructive) { keeper.stopKeeping() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The saved copy is deleted. After deleting the app, the models will download again.")
        }
        .task {
            await WhisperTranscriptionEngine.shared.refreshStatus()
            await VocalSeparator.shared.refreshStatus()
            await ForcedAligner.shared.refreshStatus()
        }
    }

    /// Estimated progress for the one-time setup on the Neural Engine. iOS gives no real progress for this step, so
    /// the bar follows how long the last setup on this phone took.
    private var setupProgressView: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let started = status.preparingStartedAt ?? context.date
            let elapsed = max(0, context.date.timeIntervalSince(started))
            let expected = status.expectedSetupSeconds
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: SpeechModelStatus.setupProgress(elapsed: elapsed, expected: expected))
                Text(Self.setupText(elapsed: elapsed, expected: expected))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private static func setupText(elapsed: Double, expected: Double) -> String {
        let elapsedText = "\(Int(elapsed) / 60):" + String(format: "%02d", Int(elapsed) % 60)
        let left = expected - elapsed
        if left > 60 {
            return "Setting up for this iPhone, one time only · about \(Int((left / 60).rounded(.up))) min left (\(elapsedText) so far). Keep the app open."
        } else if left > 0 {
            return "Setting up for this iPhone, one time only · almost done (\(elapsedText) so far). Keep the app open."
        }
        return "Setting up for this iPhone, one time only · taking a bit longer than last time (\(elapsedText) so far). Keep the app open."
    }

    /// Asks for a folder, then saves the models there or restores them from it.
    private func pickFolder(_ purpose: FolderPurpose) {
        FolderPicker.present { url in
            guard let url else { return }
            Task {
                if purpose == .save {
                    await keeper.keep(in: url)
                } else if await keeper.restore(from: url) {
                    await WhisperTranscriptionEngine.shared.downloadNow()
                }
            }
        }
    }

    /// Keeps a copy of the models in a folder outside the app, so deleting and reinstalling skips the download.
    @ViewBuilder
    private var keepModelsSection: some View {
        Toggle(isOn: Binding(
            get: { keeper.keepEnabled },
            set: { on in
                if on {
                    pickFolder(.save)
                } else {
                    confirmStopKeeping = true
                }
            }
        )) {
            Label("Keep Models After Deleting App", systemImage: "externaldrive.badge.checkmark")
        }
        .font(.caption)
        .disabled(keeper.activity == .saving || keeper.activity == .restoring)
        Group {
            if keeper.keepEnabled {
                Text("Saved copy: \(keeper.savedLocation ?? "the \(ModelKeeper.copyFolderName) folder") in the Files app. After reinstalling, it's copied back instead of downloaded. Don't delete that folder.")
            } else {
                Text("Turn on, then in the picker tap Browse › On My iPhone › Downloads and tap Open. A \(ModelKeeper.copyFolderName) folder is saved there so reinstalling skips the download.")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        if status.phase != .ready {
            Button {
                pickFolder(.restore)
            } label: {
                Label("Restore Saved Models", systemImage: "arrow.uturn.backward.circle")
            }
            .font(.caption)
            .buttonStyle(.borderless)
            .disabled(keeper.activity == .saving || keeper.activity == .restoring)
        }
        switch keeper.activity {
        case .saving:
            ProgressView("Saving a copy…").font(.caption2)
        case .restoring:
            ProgressView("Restoring saved models…").font(.caption2)
        case .done(let message):
            Text(message).font(.caption2).foregroundStyle(.green)
        case .failed(let message):
            Text(message).font(.caption2).foregroundStyle(.red)
        case .idle:
            EmptyView()
        }
    }

    /// The vocal separator (downloaded with the speech model) on its own line, so it's clear when both are loaded.
    @ViewBuilder
    private var separatorRow: some View {
        HStack(spacing: 6) {
            Image(systemName: status.separatorPhase == .ready ? "checkmark.circle.fill" : "music.mic")
                .foregroundStyle(status.separatorPhase == .ready ? Color.green : (status.separatorPhase == .failed ? Color.red : Color.secondary))
            Text("Vocal Separator")
            Spacer()
            Text(separatorText)
                .foregroundStyle(status.separatorPhase == .failed ? Color.red : Color.secondary)
            if status.separatorPhase == .failed || (status.separatorPhase == .notDownloaded && status.phase == .ready) {
                Button("Try Again") {
                    Task { _ = await VocalSeparator.shared.loadedModel(retryNow: true) }
                }
                .buttonStyle(.borderless)
            }
        }
        .font(.caption)
        if status.separatorPhase == .downloading {
            ProgressView(value: status.separatorFraction)
        }
        HStack(spacing: 6) {
            Image(systemName: status.alignerPhase == .ready ? "checkmark.circle.fill" : "text.word.spacing")
                .foregroundStyle(status.alignerPhase == .ready ? Color.green : (status.alignerPhase == .failed ? Color.red : Color.secondary))
            Text("Word Timing")
            Spacer()
            Text(alignerText)
                .foregroundStyle(status.alignerPhase == .failed ? Color.red : Color.secondary)
            if status.alignerPhase == .failed || ((status.alignerPhase == .notDownloaded || status.alignerPhase == .downloaded) && status.phase == .ready) {
                Button("Try Again") {
                    Task {
                        await ForcedAligner.shared.retryDownloadAndSetup()
                    }
                }
                .buttonStyle(.borderless)
            }
        }
        .font(.caption)
        if status.alignerPhase == .downloading {
            ProgressView(value: status.alignerFraction)
        }
        if status.allReady {
            Label("Everything's loaded", systemImage: "checkmark.seal.fill")
                .font(.caption2)
                .foregroundStyle(.green)
        }
    }

    private var statusText: String {
        Self.text(for: status.phase)
    }

    private var alignerText: String {
        if status.alignerPhase == .downloading {
            return "Downloading \(Int((status.alignerFraction * 100).rounded()))%"
        }
        // Its files are on the phone; it sets up once the speech model is done ("Downloaded" read as still downloading).
        if status.alignerPhase == .downloaded && status.phase != .ready {
            return "On this iPhone · sets up after the Speech Model"
        }
        return Self.text(for: status.alignerPhase)
    }

    private var separatorText: String {
        if status.separatorPhase == .downloading {
            return "Downloading \(Int((status.separatorFraction * 100).rounded()))%"
        }
        return Self.text(for: status.separatorPhase)
    }

    private static func text(for phase: SpeechModelStatus.Phase) -> String {
        switch phase {
        case .notDownloaded: return "Not downloaded"
        case .downloading: return "Downloading"
        case .preparing: return "Setting up"
        case .downloaded: return "Downloaded"
        case .ready: return "Ready"
        case .failed: return "Failed"
        }
    }
}

/// Where the read-only Hugging Face key for the user's own trained models is pasted, once.
private struct OwnModelsKeyRow: View {
    @State private var key = ""
    @State private var saved = ModelCatalog.hasAccessKey
    @State private var checking = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("My Trained Models", systemImage: "key")
            if saved {
                HStack {
                    Text(ModelCatalog.current?.lyrics?.variant ?? "Key saved")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Remove Key", role: .destructive) {
                        ModelCatalog.setAccessKey("")
                        saved = false
                        message = nil
                    }
                    .buttonStyle(.borderless)
                }
            } else {
                HStack {
                    SecureField("Hugging Face read key", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Save") { save() }
                        .buttonStyle(.borderless)
                        .disabled(checking || key.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            if checking { ProgressView() }
            if let message {
                Text(message).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }

    private func save() {
        checking = true
        message = nil
        ModelCatalog.setAccessKey(key)
        Task {
            let works = await WhisperTranscriptionEngine.shared.useOwnModels()
            checking = false
            saved = works
            if works {
                key = ""
                message = "Key works. Your models are downloading; the current ones are used until they're ready."
            } else {
                ModelCatalog.setAccessKey("")
                message = "That key couldn't open your models. Check the key and your connection, then try again."
            }
        }
    }
}
