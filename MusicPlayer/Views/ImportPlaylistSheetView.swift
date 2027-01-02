import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ImportPlaylistSheetView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(PlaylistImportManager.self) private var playlistImportManager
    @Environment(\.dismiss) private var dismiss

    var initialURL: String? = nil
    var onPlaylistImported: ((UUID) -> Void)? = nil

    private enum ActiveSheet: Identifiable {
        case issues(UUID)
        case appleMusicPicker
        case pasteText

        var id: String {
            switch self {
            case .issues(let jobID): return "issues-\(jobID.uuidString)"
            case .appleMusicPicker: return "apple-music-picker"
            case .pasteText: return "paste-text"
            }
        }
    }

    @State private var playlistURL = ""
    @State private var preferredFormat: PlaylistImportPreferredFormat = .audioOnly
    @State private var inputError: String?
    @State private var activeSheet: ActiveSheet?
    @State private var showFileImporter = false
    @State private var isParsingFile = false
    @State private var fileParseTask: Task<Void, Never>?
    @State private var pendingImportedPlaylistID: UUID?

    init(initialURL: String? = nil, onPlaylistImported: ((UUID) -> Void)? = nil) {
        self.initialURL = initialURL
        self.onPlaylistImported = onPlaylistImported
    }

    private var parsedInput: ParsedExternalPlaylistURL? {
        PlaylistURLImporter.parsePlaylistURL(playlistURL)
    }

    var body: some View {
        NavigationStack {
            List {
                if !playlistImportManager.jobs.isEmpty {
                    activeBackgroundJobsSection
                }

                urlImportSection
                moreWaysSection
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Import Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .sheet(item: $activeSheet, onDismiss: {
                if pendingImportedPlaylistID != nil {
                    dismiss()
                }
            }) { sheet in
                switch sheet {
                case .issues(let jobID):
                    ImportIssuesView(jobID: jobID)
                case .appleMusicPicker:
                    AppleMusicLibraryPickerSheet { devicePlaylist in
                        startPreloadedImport(
                            name: devicePlaylist.name,
                            sourceID: "apple-library://playlist/\(devicePlaylist.id)",
                            tracks: devicePlaylist.tracks
                        )
                    }
                case .pasteText:
                    PastePlaylistTextSheet { name, tracks in
                        startPreloadedImport(
                            name: name,
                            sourceID: "text-import://\(UUID().uuidString)",
                            tracks: tracks
                        )
                    }
                }
            }
            .task {
                if let initialURL, !initialURL.isEmpty, playlistURL.isEmpty {
                    playlistURL = initialURL
                }
            }
            .onDisappear {
                fileParseTask?.cancel()
                fileParseTask = nil
                isParsingFile = false
                if let importedID = pendingImportedPlaylistID {
                    pendingImportedPlaylistID = nil
                    onPlaylistImported?(importedID)
                }
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: Self.supportedPlaylistFileTypes,
            allowsMultipleSelection: false
        ) { result in
            handlePlaylistFileImport(result)
        }
    }

    private static var supportedPlaylistFileTypes: [UTType] {
        var types: [UTType] = [.commaSeparatedText, .plainText]
        if let m3u = UTType(filenameExtension: "m3u") { types.append(m3u) }
        if let m3u8 = UTType(filenameExtension: "m3u8") { types.append(m3u8) }
        return types
    }

    // MARK: - URL Section

    private var urlImportSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    TextField("Paste URL (YouTube, Spotify, Apple, SoundCloud)", text: $playlistURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .onChange(of: playlistURL) { _, _ in
                            inputError = nil
                        }

                    Button {
                        if let clip = UIPasteboard.general.string {
                            playlistURL = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                            inputError = nil
                        }
                    } label: {
                        Image(systemName: "doc.on.clipboard")
                            .font(.body)
                    }
                    .buttonStyle(.bordered)
                }

                if let parsed = parsedInput {
                    Label(parsed.platform.rawValue, systemImage: parsed.platform.systemImage)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }

                Picker("Download As", selection: $preferredFormat) {
                    ForEach(PlaylistImportPreferredFormat.allCases) { fmt in
                        Text(fmt == .audioOnly ? "Audio" : "Video").tag(fmt)
                    }
                }
                .pickerStyle(.segmented)

                if let inputError {
                    Label(inputError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Button {
                    startDownloadAll()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title3)
                        Text(preferredFormat == .audioOnly ? "Download All Songs" : "Download All Videos")
                            .font(.headline.weight(.bold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .disabled(playlistURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.vertical, 4)
        } header: {
            Text("Import Playlist Link")
        } footer: {
            Text("Supports unlimited playlist sizes. Page 1 starts downloading right away while remaining songs load in the background.")
        }
    }

    // MARK: - More Ways Section (Unlimited & Forever-Proof)

    private var moreWaysSection: some View {
        Section {
            Button {
                inputError = nil
                activeSheet = .appleMusicPicker
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("From Apple Music Library")
                            .foregroundStyle(.primary)
                        Text("Reads playlists directly from your iPhone")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "music.note.list")
                        .foregroundStyle(.pink)
                }
            }

            Button {
                inputError = nil
                showFileImporter = true
            } label: {
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("From Playlist File (.csv, .m3u, .txt)")
                                .foregroundStyle(.primary)
                            Text("Works with Exportify, Soundiiz, TuneMyMusic & text files")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "doc.text.fill")
                            .foregroundStyle(.blue)
                    }
                    if isParsingFile {
                        Spacer()
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(isParsingFile)

            Button {
                inputError = nil
                activeSheet = .pasteText
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Paste Song List")
                            .foregroundStyle(.primary)
                        Text("One song per line (Artist - Song)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "text.alignleft")
                        .foregroundStyle(.green)
                }
            }
        } header: {
            Text("More Ways to Import (Unlimited)")
        }
    }

    // MARK: - Queue Section

    private var activeBackgroundJobsSection: some View {
        Section("Downloads") {
            ForEach(playlistImportManager.jobs.prefix(5)) { job in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(job.playlistName)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(jobStatusSubtitle(job))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !job.isFinished {
                            if job.isPaused {
                                Button("Resume") {
                                    playlistImportManager.resumeJob(id: job.id)
                                }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            } else {
                                Button("Pause") {
                                    playlistImportManager.pauseJob(id: job.id)
                                }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            Button(role: .destructive) {
                                playlistImportManager.cancelJob(id: job.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.plain)
                        } else {
                            if job.canRetry {
                                Button(
                                    job.failedCount > 0
                                        ? "Retry (\(job.failedCount))"
                                        : (job.discoveryError != nil ? "Retry" : "Restart")
                                ) {
                                    playlistImportManager.retryFailedTracks(inJobID: job.id)
                                }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            Button("Clear") {
                                playlistImportManager.clearFinishedJob(id: job.id)
                            }
                            .font(.caption)
                            .buttonStyle(.borderless)
                        }
                    }

                    if job.isDiscoveringPages && job.totalCount == 0 {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .tint(.accentColor)
                    } else {
                        ProgressView(value: job.progressFraction)
                            .progressViewStyle(.linear)
                            .tint(jobProgressTint(job))
                    }

                    if let discoveryError = job.discoveryError, !discoveryError.isEmpty {
                        Text(discoveryError)
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }

                    HStack(spacing: 10) {
                        Text("\(job.processedCount) / \(job.totalCount)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                        if job.isDiscoveringPages {
                            Label("Finding tracks...", systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                        Text("\(job.completedCount) saved\(job.skippedCount > 0 ? " • \(job.skippedCount) already in library" : "")\(job.failedCount > 0 ? " • \(job.failedCount) failed" : "")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    ImportJobActiveTracksView(job: job)

                    ImportJobIssuesBar(job: job) {
                        activeSheet = .issues(job.id)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - Actions

    private func startDownloadAll() {
        let trimmed = playlistURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = PlaylistURLImporter.parsePlaylistURL(trimmed) else {
            inputError = PlaylistImportError.invalidURL.localizedDescription
            return
        }

        let initialPlaylistTitle = parsed.platform == .youtubeMusic
            ? "YouTube Playlist"
            : "\(parsed.platform.rawValue) Playlist"

        guard let created = mediaManager.createPlaylist(name: initialPlaylistTitle) else {
            inputError = "Could not create playlist."
            return
        }

        playlistImportManager.enqueueURLImport(
            sourceURLString: parsed.originalURL?.absoluteString ?? trimmed,
            playlistName: created.name,
            targetPlaylistID: created.id,
            preferredFormat: preferredFormat,
            alwaysUseBrowserResolver: false,
            respectMaxDurationLimit: false,
            skipDiscoveryIfComplete: false
        )

        completeImportAndDismiss(playlistID: created.id)
    }

    private func startPreloadedImport(name: String, sourceID: String, tracks: [ExternalPlaylistTrack]) {
        guard !tracks.isEmpty else {
            inputError = "No songs were found to import."
            return
        }
        guard let created = mediaManager.createPlaylist(name: name) else {
            inputError = "Could not create playlist."
            return
        }
        playlistImportManager.enqueueURLImport(
            sourceURLString: sourceID,
            playlistName: created.name,
            targetPlaylistID: created.id,
            preferredFormat: preferredFormat,
            alwaysUseBrowserResolver: false,
            respectMaxDurationLimit: false,
            alreadyDiscoveredTracks: tracks,
            skipDiscoveryIfComplete: true,
            allowsRediscovery: false
        )
        completeImportAndDismiss(playlistID: created.id)
    }

    private func completeImportAndDismiss(playlistID: UUID) {
        let hadChildSheet = activeSheet != nil
        playlistURL = ""
        inputError = nil
        pendingImportedPlaylistID = playlistID
        UIApplication.shared.dismissKeyboard()
        if hadChildSheet {
            activeSheet = nil
        } else {
            dismiss()
        }
    }

    private func handlePlaylistFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            inputError = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            inputError = nil
            isParsingFile = true
            fileParseTask?.cancel()
            fileParseTask = Task {
                let parsed = await Task.detached(priority: .userInitiated) { () -> (playlistName: String, tracks: [ExternalPlaylistTrack])? in
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    return PlaylistFileParser.parseFile(at: url)
                }.value
                guard !Task.isCancelled else { return }
                isParsingFile = false
                fileParseTask = nil
                guard let parsed else {
                    inputError = "Could not find any songs in that file. Supported formats: .csv, .m3u, .m3u8, and .txt."
                    return
                }
                startPreloadedImport(
                    name: parsed.playlistName,
                    sourceID: "file-import://\(url.lastPathComponent)",
                    tracks: parsed.tracks
                )
            }
        }
    }

    private func jobProgressTint(_ job: PlaylistImportJob) -> Color {
        if let err = job.discoveryError, !err.isEmpty {
            return job.totalCount == 0 ? .red : .orange
        }
        if job.isCancelled { return .orange }
        if job.isFinished && job.failedCount == 0 { return .green }
        return .accentColor
    }

    private func jobStatusSubtitle(_ job: PlaylistImportJob) -> String {
        if job.isCancelled { return "Cancelled • \(job.cancelledCount) not downloaded" }
        if let err = job.discoveryError, !err.isEmpty {
            return job.totalCount == 0
                ? "Discovery failed"
                : "Discovery failed • \(job.completedCount + job.skippedCount) saved"
        }
        if job.isFinished { return "Completed • \(job.preferredFormat == .audioOnly ? "Audio" : "Video")" }
        if job.isPaused { return "Paused • \(job.remainingCount) remaining" }
        if job.isDiscoveringPages && job.totalCount == 0 { return "Discovering playlist tracks..." }
        return "Downloading \(job.preferredFormat == .audioOnly ? "Audio" : "Video")"
    }
}

private struct PastePlaylistTextSheet: View {
    @Environment(\.dismiss) private var dismiss

    let onImport: (_ playlistName: String, _ tracks: [ExternalPlaylistTrack]) -> Void

    @State private var playlistName = ""
    @State private var rawText = ""
    @State private var errorMessage: String?
    @State private var previewCount = 0
    @State private var parseDebounceTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                Section("Playlist Name") {
                    TextField("My Imported Playlist", text: $playlistName)
                }

                Section {
                    TextEditor(text: $rawText)
                        .frame(minHeight: 220)
                        .autocorrectionDisabled()
                        .onChange(of: rawText) { _, newValue in
                            schedulePreviewCountUpdate(for: newValue)
                        }
                } header: {
                    HStack {
                        Text("Songs (one per line)")
                        Spacer()
                        Button("Paste") {
                            if let clip = UIPasteboard.general.string {
                                rawText = clip
                                errorMessage = nil
                            }
                        }
                        .font(.caption.weight(.semibold))
                    }
                } footer: {
                    Text("Paste lines like \"Artist - Song\", CSV rows, or M3U text. Unlimited songs.")
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Paste Song List")
            .navigationBarTitleDisplayMode(.inline)
            .onDisappear {
                parseDebounceTask?.cancel()
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(previewCount > 0 ? "Import (\(previewCount))" : "Import") {
                        let parsed = PlaylistFileParser.parseText(rawText)
                        guard !parsed.isEmpty else {
                            errorMessage = "Paste at least one song line first."
                            return
                        }
                        let cleanName = playlistName.trimmingCharacters(in: .whitespacesAndNewlines)
                        onImport(cleanName.isEmpty ? "Imported Playlist" : cleanName, parsed)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func schedulePreviewCountUpdate(for text: String) {
        parseDebounceTask?.cancel()
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            previewCount = 0
            return
        }
        parseDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            let count = await Task.detached(priority: .userInitiated) {
                PlaylistFileParser.parseText(text).count
            }.value
            guard !Task.isCancelled else { return }
            previewCount = count
        }
    }
}
