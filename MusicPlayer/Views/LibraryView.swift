import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum MediaFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case songs = "Songs"
    case videos = "Videos"
    case pictures = "Pictures"
    case documents = "Documents"

    var id: String { rawValue }
}

enum MediaSortOrder: String, CaseIterable, Identifiable {
    case `default` = "Sort by Default"
    case newest = "Sort by Date"
    case name = "Sort by Name"
    case artist = "Sort by Artist"
    case duration = "Sort by Duration"
    case size = "Sort by Size"
    case type = "Sort by Type"

    var id: String { rawValue }
}

private enum RenameTarget: Identifiable {
    case media(MediaItem)
    case file(LocalFile)
    case folder(LocalFolder)

    var id: UUID {
        switch self {
        case .media(let item): return item.id
        case .file(let file): return file.id
        case .folder(let folder): return folder.id
        }
    }

    var label: String {
        switch self {
        case .media(let item): return item.fileName
        case .file(let file): return file.fileName
        case .folder(let folder): return folder.name
        }
    }
}

private struct MoveTarget: Identifiable {
    let id = UUID()
    let mediaItems: [MediaItem]
    let otherFiles: [LocalFile]
}

private enum SingleDeleteTarget: Identifiable {
    case media(MediaItem)
    case file(LocalFile)

    var id: String {
        switch self {
        case .media(let item): return "media-\(item.relativePath)"
        case .file(let file): return "file-\(file.relativePath)"
        }
    }

    var title: String {
        switch self {
        case .media(let item): return item.displayTitle
        case .file(let file): return file.name
        }
    }
}

private enum LibrarySheet: Identifiable {
    case wifi
    case equalizer
    case mangaLibrary
    case editInfo(MediaItem)
    case move(MoveTarget)
    case batchPlaylist([MediaItem])

    var id: String {
        switch self {
        case .wifi: return "wifi"
        case .equalizer: return "equalizer"
        case .mangaLibrary: return "manga"
        case .editInfo(let item): return "edit-\(item.relativePath)"
        case .move(let target): return "move-\(target.id.uuidString)"
        case .batchPlaylist: return "batch-playlist"
        }
    }
}

private enum LibraryFullScreenCover: Identifiable {
    case imageReader(ImageReaderTarget)
    case textReader(LocalFile)

    var id: String {
        switch self {
        case .imageReader(let target): return "img-\(target.id.uuidString)"
        case .textReader(let file): return "txt-\(file.relativePath)"
        }
    }
}

private struct LibraryFilterKey: Equatable {
    let libraryRevision: Int
    let currentFolderPath: String
    let filter: MediaFilter
    let sortOrder: MediaSortOrder
    let searchText: String
}

private struct PendingImportItem: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let folderPath: String
    let didAccessSecurityScope: Bool
}

private struct BackgroundImportBatchResult: Sendable {
    let importedRelativePaths: [String]
    let importedFolderPrefixes: [String]
    let savedNames: [String]
    let copiedFileCount: Int
    let firstError: String?
}

private struct LibraryActiveDownloadsBanner: View {
    @Environment(WebMediaDownloader.self) private var downloader

    var body: some View {
        if !downloader.activeDownloads.isEmpty {
            VStack(spacing: 6) {
                ForEach(downloader.activeDownloads) { dl in
                    HStack(spacing: 10) {
                        ProgressView(value: dl.progress)
                            .progressViewStyle(.linear)
                            .frame(maxWidth: .infinity)
                        Text("\(dl.title) (\(Int(dl.progress * 100))%)")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Button {
                            downloader.cancelDownload(id: dl.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.accentColor.opacity(0.12))
        }
    }
}

private struct LibraryWiFiToolbarButton: View {
    @Environment(WiFiTransferServer.self) private var wifiServer
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: wifiServer.isRunning ? "wifi.circle.fill" : "wifi")
                .foregroundStyle(wifiServer.isRunning ? .green : .accentColor)
        }
    }
}

struct LibraryView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Binding var showPlayerSheet: Bool
    @Binding var quickLookTarget: QuickLookTarget?

    @State private var filter: MediaFilter = .all
    @State private var sortOrder: MediaSortOrder = .newest
    @State private var searchText = ""
    @State private var currentFolderPath = ""

    @State private var cachedVisibleFolders: [LocalFolder] = []
    @State private var cachedFilteredMediaItems: [MediaItem] = []
    @State private var cachedFilteredOtherFiles: [LocalFile] = []
    @State private var cachedCurrentFolderImages: [LocalFile] = []
    @State private var cachedFoldersWithImages: Set<String> = []
    @State private var cachedHasAnyStoredItems = false
    @State private var hasComputedCache = false

    @State private var showFileImporter = false
    @State private var showFolderImporter = false
    @State private var showPhotosPicker = false
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var selectedPhotoItems: [PhotosPickerItem] = []

    @State private var renameTarget: RenameTarget?
    @State private var renameText = ""
    @State private var folderToDelete: LocalFolder?
    @State private var singleDeleteTarget: SingleDeleteTarget?
    @State private var activeSheet: LibrarySheet?
    @State private var activeFullScreenCover: LibraryFullScreenCover?

    @State private var activeConflict: PendingImportItem?
    @State private var pendingConflicts: [PendingImportItem] = []
    @State private var handledConflictIDs: Set<UUID> = []
    @State private var conflictAdvanceTask: Task<Void, Never>?

    @State private var isSelecting = false
    @State private var selectedMediaPaths: Set<String> = []
    @State private var selectedOtherPaths: Set<String> = []
    @State private var showBatchDeleteConfirm = false

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var showsFolderHierarchy: Bool {
        (filter == .all || filter == .pictures || filter == .documents) && trimmedSearch.isEmpty
    }

    private var libraryFilterKey: LibraryFilterKey {
        LibraryFilterKey(
            libraryRevision: mediaManager.libraryRevision,
            currentFolderPath: currentFolderPath,
            filter: filter,
            sortOrder: sortOrder,
            searchText: searchText
        )
    }

    private var navigationTitleText: String {
        if !currentFolderPath.isEmpty && showsFolderHierarchy {
            return (currentFolderPath as NSString).lastPathComponent
        }
        switch filter {
        case .songs: return "Songs"
        case .videos: return "Videos"
        case .all, .pictures, .documents: return "This iPhone"
        }
    }

    private var activePlaybackScope: MediaManager.OfflinePlaybackScope {
        if !trimmedSearch.isEmpty {
            return .customPaths(title: "Search", paths: cachedFilteredMediaItems.map(\.relativePath))
        }
        if !currentFolderPath.isEmpty && showsFolderHierarchy {
            let folderTitle = (currentFolderPath as NSString).lastPathComponent
            return .customPaths(title: folderTitle, paths: cachedFilteredMediaItems.map(\.relativePath))
        }
        switch filter {
        case .songs: return .offlineSongs
        case .videos: return .offlineVideos
        case .all, .pictures, .documents: return .allOfflineMedia
        }
    }

    private var breadcrumbSegments: [(label: String, path: String)] {
        guard !currentFolderPath.isEmpty else { return [] }
        let parts = currentFolderPath.split(separator: "/").map(String.init)
        var result: [(String, String)] = [("This iPhone", "")]
        var running = ""
        for part in parts {
            running = running.isEmpty ? part : "\(running)/\(part)"
            result.append((part, running))
        }
        return result
    }

    private func recomputeLibraryLists() {
        let search = trimmedSearch
        let hierarchyVisible = (filter == .all || filter == .pictures || filter == .documents) && search.isEmpty

        let nextFolders: [LocalFolder]
        if hierarchyVisible {
            nextFolders = mediaManager.folders
                .filter { $0.parentRelativePath == currentFolderPath }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } else {
            nextFolders = []
        }

        let nextMedia: [MediaItem]
        if filter == .all || filter == .songs || filter == .videos {
            let sourceItems: [MediaItem]
            switch filter {
            case .songs:
                sourceItems = mediaManager.items.filter { !$0.isVideo }
            case .videos:
                sourceItems = mediaManager.items.filter { $0.isVideo }
            case .all:
                if search.isEmpty {
                    sourceItems = mediaManager.items.filter { $0.folderRelativePath == currentFolderPath }
                } else {
                    sourceItems = mediaManager.items
                }
            case .pictures, .documents:
                sourceItems = []
            }

            let matched = search.isEmpty ? sourceItems : sourceItems.filter { item in
                item.displayTitle.localizedCaseInsensitiveContains(search) ||
                    item.name.localizedCaseInsensitiveContains(search) ||
                    (item.artist?.localizedCaseInsensitiveContains(search) ?? false) ||
                    item.fileExtension.localizedCaseInsensitiveContains(search)
            }
            nextMedia = sortMedia(matched)
        } else {
            nextMedia = []
        }

        let nextOther: [LocalFile]
        if filter == .all || filter == .pictures || filter == .documents {
            let base = mediaManager.otherFiles.filter { file in
                let matchesCategory: Bool
                switch filter {
                case .pictures: matchesCategory = file.isImage
                case .documents: matchesCategory = !file.isImage
                case .all: matchesCategory = true
                case .songs, .videos: matchesCategory = false
                }

                let matchesFolder = !search.isEmpty || !hierarchyVisible || file.folderRelativePath == currentFolderPath
                let matchesSearch = search.isEmpty ||
                    file.name.localizedCaseInsensitiveContains(search) ||
                    file.fileExtension.localizedCaseInsensitiveContains(search)
                return matchesCategory && matchesFolder && matchesSearch
            }
            nextOther = sortOtherFiles(base)
        } else {
            nextOther = []
        }

        var nextFoldersWithImages = Set<String>()
        for file in mediaManager.otherFiles where file.isImage {
            var dir = file.folderRelativePath
            while !dir.isEmpty {
                if !nextFoldersWithImages.insert(dir).inserted {
                    break
                }
                let parent = (dir as NSString).deletingLastPathComponent
                dir = (parent == "." ? "" : parent)
            }
        }

        cachedHasAnyStoredItems = !mediaManager.items.isEmpty || !mediaManager.otherFiles.isEmpty || !mediaManager.folders.isEmpty
        cachedVisibleFolders = nextFolders
        cachedFilteredMediaItems = nextMedia
        cachedFilteredOtherFiles = nextOther
        cachedCurrentFolderImages = hierarchyVisible ? mediaManager.images(inFolder: currentFolderPath) : []
        cachedFoldersWithImages = nextFoldersWithImages
        hasComputedCache = true

        if isSelecting {
            let visibleMediaSet = Set(nextMedia.map(\.relativePath))
            let visibleOtherSet = Set(nextOther.map(\.relativePath))
            selectedMediaPaths.formIntersection(visibleMediaSet)
            selectedOtherPaths.formIntersection(visibleOtherSet)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                LibraryActiveDownloadsBanner()

                if cachedHasAnyStoredItems {
                    filterStrip
                }

                if showsFolderHierarchy && !currentFolderPath.isEmpty {
                    breadcrumbBar
                }

                libraryListContent

                if isSelecting {
                    batchSelectionBar
                }
            }
            .navigationTitle(navigationTitleText)
            .searchable(text: $searchText, prompt: "Search on Library")
            .onAppear {
                recomputeLibraryLists()
            }
            .onChange(of: filter) { _, newFilter in
                if (newFilter == .songs || newFilter == .videos) && !currentFolderPath.isEmpty {
                    currentFolderPath = ""
                }
            }
            .onChange(of: libraryFilterKey) { oldKey, newKey in
                if oldKey.currentFolderPath != newKey.currentFolderPath
                    || oldKey.filter != newKey.filter
                    || oldKey.searchText != newKey.searchText {
                    selectedMediaPaths.removeAll()
                    selectedOtherPaths.removeAll()
                }
                recomputeLibraryLists()
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 12) {
                        if !currentFolderPath.isEmpty && showsFolderHierarchy {
                            Button {
                                currentFolderPath = parentPath(of: currentFolderPath)
                            } label: {
                                Image(systemName: "chevron.backward")
                            }
                        }

                        Menu {
                            Picker("Sort", selection: $sortOrder) {
                                ForEach(MediaSortOrder.allCases) { order in
                                    Text(order.rawValue).tag(order)
                                }
                            }
                        } label: {
                            Label("Sort", systemImage: "arrow.up.arrow.down.circle")
                        }
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    if cachedHasAnyStoredItems {
                        Button(isSelecting ? "Done" : "Select") {
                            isSelecting.toggle()
                            if !isSelecting {
                                selectedMediaPaths.removeAll()
                                selectedOtherPaths.removeAll()
                            }
                        }
                    }

                    LibraryWiFiToolbarButton {
                        activeSheet = .wifi
                    }

                    Menu {
                        Button {
                            newFolderName = ""
                            showNewFolderAlert = true
                        } label: {
                            Label("New Folder", systemImage: "folder.badge.plus")
                        }

                        Button {
                            showFileImporter = true
                        } label: {
                            Label("Add Files (Files App)", systemImage: "doc.badge.plus")
                        }

                        Button {
                            showFolderImporter = true
                        } label: {
                            Label("Add Folder (Files App)", systemImage: "folder.badge.plus")
                        }

                        Button {
                            showPhotosPicker = true
                        } label: {
                            Label("Import from Photos", systemImage: "photo.on.rectangle.angled")
                        }

                        Button {
                            activeSheet = .mangaLibrary
                        } label: {
                            Label("Manga & Story Reader", systemImage: "book.pages")
                        }

                        Button {
                            activeSheet = .wifi
                        } label: {
                            Label("Wi-Fi Transfer", systemImage: "antenna.radiowaves.left.and.right")
                        }

                        Button {
                            activeSheet = .equalizer
                        } label: {
                            Label("Audio Equalizer", systemImage: "slider.vertical.3")
                        }

                        Divider()

                        Button {
                            mediaManager.loadLocalFiles()
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                    }
                }
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .wifi:
                    WiFiTransferView()
                case .equalizer:
                    EqualizerView()
                case .mangaLibrary:
                    MangaLibrarySheetView()
                case .editInfo(let item):
                    EditTrackInfoSheet(item: item)
                case .move(let target):
                    MoveToFolderSheet(
                        target: target,
                        onComplete: {
                            isSelecting = false
                            selectedMediaPaths.removeAll()
                            selectedOtherPaths.removeAll()
                        }
                    )
                case .batchPlaylist(let items):
                    BatchAddToPlaylistSheet(
                        items: items,
                        onDone: {
                            isSelecting = false
                            selectedMediaPaths.removeAll()
                            selectedOtherPaths.removeAll()
                        }
                    )
                }
            }
            .fullScreenCover(item: $activeFullScreenCover) { cover in
                switch cover {
                case .imageReader(let target):
                    ImageReaderView(target: target)
                case .textReader(let file):
                    TextStoryReaderView(file: file)
                }
            }
            .miniPlayerInset(showPlayerSheet: $showPlayerSheet, isHidden: isSelecting)
            .songMenuHost(showPlayerSheet: $showPlayerSheet)
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.item, .folder],
                allowsMultipleSelection: true
            ) { result in
                handleImporterResult(result)
            }
            .photosPicker(
                isPresented: $showPhotosPicker,
                selection: $selectedPhotoItems,
                maxSelectionCount: 10,
                matching: .any(of: [.videos, .images])
            )
            .onChange(of: selectedPhotoItems) { _, newItems in
                guard !newItems.isEmpty else { return }
                let picked = newItems
                let targetFolder = showsFolderHierarchy ? currentFolderPath : ""
                selectedPhotoItems = []
                Task {
                    for pickedItem in picked {
                        let isVideo = pickedItem.supportedContentTypes.contains(where: { $0.conforms(to: .movie) })
                        if isVideo, let movie = try? await pickedItem.loadTransferable(type: MovieTransferable.self) {
                            await MainActor.run {
                                mediaManager.importTemporaryFile(
                                    from: movie.url,
                                    preferredFileName: movie.suggestedFileName,
                                    inFolder: targetFolder
                                )
                            }
                        } else if let data = try? await pickedItem.loadTransferable(type: Data.self) {
                            let ext = pickedItem.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                            let fileName = "Photo_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(4)).\(ext)"
                            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
                            if (try? data.write(to: tempURL)) != nil {
                                await MainActor.run {
                                    mediaManager.importTemporaryFile(
                                        from: tempURL,
                                        preferredFileName: fileName,
                                        inFolder: targetFolder
                                    )
                                }
                            }
                        }
                    }
                }
            }
            .confirmationDialog(
                "\"\(activeConflict?.url.lastPathComponent ?? "")\" already exists, how to do with it?",
                isPresented: Binding(
                    get: { activeConflict != nil },
                    set: { isPresented in
                        if !isPresented {
                            dismissActiveConflictAndAdvance()
                        }
                    }
                ),
                titleVisibility: .visible,
                presenting: activeConflict
            ) { conflict in
                conflictDialogActions(conflict)
            }
            .alert("New Folder", isPresented: $showNewFolderAlert) {
                TextField("Folder name", text: $newFolderName)
                Button("Cancel", role: .cancel) { newFolderName = "" }
                Button("Create") {
                    let parent = showsFolderHierarchy ? currentFolderPath : ""
                    mediaManager.createFolder(named: newFolderName, inParentFolder: parent)
                    newFolderName = ""
                }
            } message: {
                Text("Enter a name for the new folder.")
            }
            .alert(
                "Rename",
                isPresented: Binding(
                    get: { renameTarget != nil },
                    set: { if !$0 { renameTarget = nil } }
                )
            ) {
                TextField("New name", text: $renameText)
                Button("Cancel", role: .cancel) {
                    renameTarget = nil
                }
                Button("Save") {
                    if let renameTarget {
                        switch renameTarget {
                        case .media(let item):
                            mediaManager.rename(item, to: renameText)
                        case .file(let file):
                            mediaManager.renameOtherFile(file, to: renameText)
                        case .folder(let folder):
                            if currentFolderPath == folder.relativePath {
                                currentFolderPath = ""
                            }
                            mediaManager.renameFolder(folder, to: renameText)
                        }
                    }
                    renameTarget = nil
                }
            } message: {
                if let renameTarget {
                    Text("Enter a new name for \"\(renameTarget.label)\".")
                }
            }
        }
        .fileImporter(
            isPresented: $showFolderImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: true
        ) { result in
            handleImporterResult(result)
        }
        .onDisappear {
            clearPendingConflicts()
        }
    }

    @ViewBuilder
    private var libraryListContent: some View {
        Group {
            if !hasComputedCache {
                Color.clear
            } else if !cachedHasAnyStoredItems {
                emptyLibraryView
            } else if cachedVisibleFolders.isEmpty && cachedFilteredMediaItems.isEmpty && cachedFilteredOtherFiles.isEmpty {
                if !trimmedSearch.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    ContentUnavailableView(
                        currentFolderPath.isEmpty ? "Nothing in \(filter.rawValue)" : "Folder is Empty",
                        systemImage: filter == .documents ? "doc" : (currentFolderPath.isEmpty ? "music.note" : "folder"),
                        description: Text("Import files, create a subfolder, or transfer over Wi-Fi.")
                    )
                }
            } else {
                List {
                    if showsFolderHierarchy && cachedCurrentFolderImages.count > 1 {
                        Section {
                            Button {
                                let title = currentFolderPath.isEmpty ? "Pictures" : (currentFolderPath as NSString).lastPathComponent
                                activeFullScreenCover = .imageReader(
                                    ImageReaderTarget(
                                        title: title,
                                        files: cachedCurrentFolderImages,
                                        initialIndex: 0
                                    )
                                )
                            } label: {
                                Label("Read Gallery / Comic (\(cachedCurrentFolderImages.count) images)", systemImage: "book.pages")
                                    .font(.subheadline.weight(.semibold))
                            }
                        }
                    }

                    if !cachedVisibleFolders.isEmpty {
                        Section("Folders") {
                            ForEach(cachedVisibleFolders) { folder in
                                folderRow(folder)
                            }
                        }
                    }

                    if !cachedFilteredMediaItems.isEmpty {
                        Section {
                            ForEach(cachedFilteredMediaItems) { item in
                                mediaRowItem(item)
                            }
                        } header: {
                            if !cachedVisibleFolders.isEmpty || !cachedFilteredOtherFiles.isEmpty {
                                Text("Media")
                            }
                        }
                    }

                    if !cachedFilteredOtherFiles.isEmpty {
                        Section {
                            ForEach(cachedFilteredOtherFiles) { file in
                                otherFileRowItem(file)
                            }
                        } header: {
                            if !cachedVisibleFolders.isEmpty || !cachedFilteredMediaItems.isEmpty {
                                Text("Documents & Files")
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    mediaManager.loadLocalFiles()
                }
            }
        }
        .confirmationDialog(
            "Delete Folder \"\(folderToDelete?.name ?? "")\"?",
            isPresented: Binding(
                get: { folderToDelete != nil },
                set: { if !$0 { folderToDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let folder = folderToDelete {
                Button("Delete Folder & Contents", role: .destructive) {
                    if currentFolderPath == folder.relativePath || currentFolderPath.hasPrefix("\(folder.relativePath)/") {
                        currentFolderPath = folder.parentRelativePath
                    }
                    mediaManager.deleteFolder(folder)
                    folderToDelete = nil
                }
            }
            Button("Cancel", role: .cancel) { folderToDelete = nil }
        } message: {
            Text("All files inside this folder will be permanently deleted.")
        }
        .alert(
            singleDeleteTarget.map { "Delete \"\($0.title)\" from device?" } ?? "Delete File?",
            isPresented: Binding(
                get: { singleDeleteTarget != nil },
                set: { if !$0 { singleDeleteTarget = nil } }
            ),
            presenting: singleDeleteTarget
        ) { target in
            Button("Delete Permanently", role: .destructive) {
                switch target {
                case .media(let item):
                    mediaManager.delete(item)
                case .file(let file):
                    mediaManager.deleteOtherFile(file)
                }
                singleDeleteTarget = nil
            }
            Button("Cancel", role: .cancel) {
                singleDeleteTarget = nil
            }
        } message: { target in
            switch target {
            case .media:
                Text("This removes the file from your library and all playlists.")
            case .file:
                Text("This permanently removes the file from your device.")
            }
        }
    }

    @ViewBuilder
    private func conflictDialogActions(_ conflict: PendingImportItem) -> some View {
        Button("Overwrite", role: .destructive) {
            resolveConflict(conflict, action: .overwrite)
        }
        Button("Keep Both") {
            resolveConflict(conflict, action: .keepBoth)
        }
        if !pendingConflicts.isEmpty {
            Button("Cancel All (\(pendingConflicts.count + 1))", role: .destructive) {
                clearPendingConflicts(activeItem: conflict)
            }
        }
        Button("Cancel", role: .cancel) {
            resolveConflict(conflict, action: nil)
        }
    }

    private func sortMedia(_ list: [MediaItem]) -> [MediaItem] {
        switch sortOrder {
        case .default, .newest:
            return list.sorted { $0.dateAdded > $1.dateAdded }
        case .name:
            return list.sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
        case .artist:
            return list.sorted { ($0.artist ?? "zzz").localizedStandardCompare($1.artist ?? "zzz") == .orderedAscending }
        case .duration:
            return list.sorted { ($0.durationSeconds ?? 0) > ($1.durationSeconds ?? 0) }
        case .size:
            return list.sorted { $0.fileSize > $1.fileSize }
        case .type:
            return list.sorted { $0.fileExtension.localizedStandardCompare($1.fileExtension) == .orderedAscending }
        }
    }

    private func sortOtherFiles(_ list: [LocalFile]) -> [LocalFile] {
        switch sortOrder {
        case .default, .newest:
            return list.sorted { $0.dateAdded > $1.dateAdded }
        case .name, .artist:
            return list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .size, .duration:
            return list.sorted { $0.fileSize > $1.fileSize }
        case .type:
            return list.sorted { $0.fileExtension.localizedStandardCompare($1.fileExtension) == .orderedAscending }
        }
    }

    private var filterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(MediaFilter.allCases) { option in
                    let isSelected = filter == option
                    Button {
                        if option == .songs || option == .videos {
                            currentFolderPath = ""
                        }
                        filter = option
                    } label: {
                        Text(option.rawValue)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                Capsule()
                                    .fill(isSelected ? Color.accentColor : Color(.secondarySystemBackground))
                            )
                            .foregroundStyle(isSelected ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(breadcrumbSegments.enumerated()), id: \.offset) { index, segment in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        currentFolderPath = segment.path
                    } label: {
                        Text(segment.label)
                            .font(.caption.weight(index == breadcrumbSegments.count - 1 ? .bold : .medium))
                            .foregroundStyle(index == breadcrumbSegments.count - 1 ? Color.primary : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
        }
    }

    private func folderRow(_ folder: LocalFolder) -> some View {
        let hasImages = cachedFoldersWithImages.contains(folder.relativePath)
        return HStack(spacing: 12) {
            Button {
                currentFolderPath = folder.relativePath
            } label: {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.blue.opacity(0.16))
                            .frame(width: 54, height: 54)
                        Image(systemName: "folder.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(.blue)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(folder.name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("\(folder.itemCount) \(folder.itemCount == 1 ? "item" : "items")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if hasImages {
                Button {
                    let folderImages = mediaManager.imagesRecursive(inFolder: folder.relativePath)
                    guard !folderImages.isEmpty else { return }
                    activeFullScreenCover = .imageReader(
                        ImageReaderTarget(
                            title: folder.name,
                            files: folderImages,
                            initialIndex: 0
                        )
                    )
                } label: {
                    Label("Read", systemImage: "book.pages")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button {
                let folderImages = mediaManager.imagesRecursive(inFolder: folder.relativePath)
                if !folderImages.isEmpty {
                    activeFullScreenCover = .imageReader(
                        ImageReaderTarget(title: folder.name, files: folderImages, initialIndex: 0)
                    )
                }
            } label: {
                Label("Read in Manga / Comic Reader", systemImage: "book.pages")
            }
            .disabled(!hasImages)

            Button {
                renameText = folder.name
                renameTarget = .folder(folder)
            } label: {
                Label("Rename Folder", systemImage: "pencil")
            }

            Button(role: .destructive) {
                folderToDelete = folder
            } label: {
                Label("Delete Folder", systemImage: "trash")
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                folderToDelete = folder
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func mediaRowItem(_ item: MediaItem) -> some View {
        HStack(spacing: 10) {
            if isSelecting {
                let checked = selectedMediaPaths.contains(item.relativePath)
                Button {
                    if checked {
                        selectedMediaPaths.remove(item.relativePath)
                    } else {
                        selectedMediaPaths.insert(item.relativePath)
                    }
                } label: {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(checked ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
            }

            MediaRowView(
                item: item,
                onPlay: {
                    if isSelecting {
                        if selectedMediaPaths.contains(item.relativePath) {
                            selectedMediaPaths.remove(item.relativePath)
                        } else {
                            selectedMediaPaths.insert(item.relativePath)
                        }
                        return
                    }
                    UIApplication.shared.dismissKeyboard()
                    mediaManager.playFromRow(item, showPlayerSheet: $showPlayerSheet) {
                        mediaManager.play(item, offlineScope: activePlaybackScope)
                    }
                },
                onQuickLook: {
                    quickLookTarget = QuickLookTarget(title: item.displayTitle, fileURL: item.fileURL)
                },
                onRename: {
                    renameText = item.name
                    renameTarget = .media(item)
                },
                onEditInfo: {
                    activeSheet = .editInfo(item)
                },
                onMove: {
                    activeSheet = .move(MoveTarget(mediaItems: [item], otherFiles: []))
                },
                showMenu: !isSelecting
            )
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button {
                mediaManager.addToQueue(item)
            } label: {
                Label("Queue", systemImage: "text.append")
            }
            .tint(.blue)

            Button {
                mediaManager.addToNextPlay(item)
            } label: {
                Label("Next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            .tint(.teal)

            if item.isVideo && !item.isHLS && item.fileExtension.lowercased() != "mp4" {
                Button {
                    Task {
                        await mediaManager.convertToMP4(item: item)
                    }
                } label: {
                    Label("MP4", systemImage: "film.stack")
                }
                .tint(.indigo)
                .disabled(mediaManager.convertingItemID != nil)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                singleDeleteTarget = .media(item)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func otherFileRowItem(_ file: LocalFile) -> some View {
        HStack(spacing: 10) {
            if isSelecting {
                let checked = selectedOtherPaths.contains(file.relativePath)
                Button {
                    if checked {
                        selectedOtherPaths.remove(file.relativePath)
                    } else {
                        selectedOtherPaths.insert(file.relativePath)
                    }
                } label: {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(checked ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
            }

            LocalFileRowView(
                file: file,
                onPreview: {
                    if isSelecting {
                        if selectedOtherPaths.contains(file.relativePath) {
                            selectedOtherPaths.remove(file.relativePath)
                        } else {
                            selectedOtherPaths.insert(file.relativePath)
                        }
                        return
                    }
                    openOtherFile(file)
                },
                onRename: {
                    renameText = file.name
                    renameTarget = .file(file)
                },
                onMove: {
                    activeSheet = .move(MoveTarget(mediaItems: [], otherFiles: [file]))
                },
                onDelete: {
                    singleDeleteTarget = .file(file)
                },
                showMenu: !isSelecting
            )
            .contextMenu {
                if file.isArchive {
                    Button {
                        mediaManager.extractArchive(file)
                    } label: {
                        Label("Unzip Archive", systemImage: "archivebox")
                    }
                }
                if file.isImage {
                    Button {
                        let imgs = mediaManager.images(inFolder: file.folderRelativePath)
                        let idx = imgs.firstIndex(where: { $0.relativePath == file.relativePath }) ?? 0
                        activeFullScreenCover = .imageReader(
                            ImageReaderTarget(
                                title: file.folderRelativePath.isEmpty ? "Pictures" : (file.folderRelativePath as NSString).lastPathComponent,
                                files: imgs.isEmpty ? [file] : imgs,
                                initialIndex: idx
                            )
                        )
                    } label: {
                        Label("Open in Image Reader", systemImage: "book.pages")
                    }
                }
                if file.isReadableText {
                    Button {
                        activeFullScreenCover = .textReader(file)
                    } label: {
                        Label("Open in Story Reader", systemImage: "doc.text")
                    }
                }
                Button {
                    quickLookTarget = QuickLookTarget(title: file.name, fileURL: file.fileURL)
                } label: {
                    Label("Quick Look", systemImage: "eye")
                }
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if file.isArchive {
                Button {
                    mediaManager.extractArchive(file)
                } label: {
                    Label("Unzip", systemImage: "archivebox")
                }
                .tint(.orange)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                singleDeleteTarget = .file(file)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func openOtherFile(_ file: LocalFile) {
        if file.fileURL.pathExtension.lowercased() == "musegroup" {
            importGroupSyncFile(at: file.fileURL)
            return
        }
        if file.isArchive {
            if let extractedFolder = mediaManager.extractArchive(file) {
                let imgs = mediaManager.imagesRecursive(inFolder: extractedFolder)
                if !imgs.isEmpty {
                    activeFullScreenCover = .imageReader(
                        ImageReaderTarget(
                            title: file.name,
                            files: imgs,
                            initialIndex: 0
                        )
                    )
                }
            }
        } else if file.isImage {
            let imgs = mediaManager.images(inFolder: file.folderRelativePath)
            let idx = imgs.firstIndex(where: { $0.relativePath == file.relativePath }) ?? 0
            activeFullScreenCover = .imageReader(
                ImageReaderTarget(
                    title: file.folderRelativePath.isEmpty ? "Pictures" : (file.folderRelativePath as NSString).lastPathComponent,
                    files: imgs.isEmpty ? [file] : imgs,
                    initialIndex: idx
                )
            )
        } else if file.isReadableText {
            activeFullScreenCover = .textReader(file)
        } else {
            quickLookTarget = QuickLookTarget(title: file.name, fileURL: file.fileURL)
        }
    }

    private var batchSelectionBar: some View {
        let visibleMediaPathSet = Set(cachedFilteredMediaItems.map(\.relativePath))
        let visibleOtherPathSet = Set(cachedFilteredOtherFiles.map(\.relativePath))
        let selectedVisibleMedia = selectedMediaPaths.intersection(visibleMediaPathSet)
        let selectedVisibleOther = selectedOtherPaths.intersection(visibleOtherPathSet)
        let totalSelected = selectedVisibleMedia.count + selectedVisibleOther.count
        let totalVisible = cachedFilteredMediaItems.count + cachedFilteredOtherFiles.count
        let allSelected = totalVisible > 0 &&
            selectedVisibleMedia.count == cachedFilteredMediaItems.count &&
            selectedVisibleOther.count == cachedFilteredOtherFiles.count
        let deleteCountLabel = totalSelected == 1 ? "1 item" : "\(totalSelected) items"

        return HStack(spacing: 12) {
            Button(allSelected ? "Deselect" : "Select All") {
                if allSelected {
                    selectedMediaPaths.removeAll()
                    selectedOtherPaths.removeAll()
                } else {
                    selectedMediaPaths = visibleMediaPathSet
                    selectedOtherPaths = visibleOtherPathSet
                }
            }
            .font(.subheadline.weight(.medium))
            .disabled(totalVisible == 0)

            Spacer()

            Button {
                let items = cachedFilteredMediaItems.filter { selectedVisibleMedia.contains($0.relativePath) }
                let files = cachedFilteredOtherFiles.filter { selectedVisibleOther.contains($0.relativePath) }
                activeSheet = .move(MoveTarget(mediaItems: items, otherFiles: files))
            } label: {
                Label("Move", systemImage: "folder")
                    .font(.subheadline.weight(.medium))
            }
            .disabled(totalSelected == 0)

            Menu {
                Button {
                    let selected = cachedFilteredMediaItems.filter { selectedVisibleMedia.contains($0.relativePath) }
                    mediaManager.addMultipleToQueue(selected, playNext: true)
                    selectedMediaPaths.removeAll()
                    selectedOtherPaths.removeAll()
                    isSelecting = false
                } label: {
                    Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                }
                Button {
                    let selected = cachedFilteredMediaItems.filter { selectedVisibleMedia.contains($0.relativePath) }
                    mediaManager.addMultipleToQueue(selected, playNext: false)
                    selectedMediaPaths.removeAll()
                    selectedOtherPaths.removeAll()
                    isSelecting = false
                } label: {
                    Label("Add to Queue", systemImage: "text.append")
                }
            } label: {
                Label("Queue", systemImage: "list.bullet")
                    .font(.subheadline.weight(.medium))
            }
            .disabled(selectedVisibleMedia.isEmpty)

            Button {
                let selected = cachedFilteredMediaItems.filter { selectedVisibleMedia.contains($0.relativePath) }
                activeSheet = .batchPlaylist(selected)
            } label: {
                Label("Playlist", systemImage: "text.badge.plus")
                    .font(.subheadline.weight(.medium))
            }
            .disabled(selectedVisibleMedia.isEmpty)

            Button(role: .destructive) {
                showBatchDeleteConfirm = true
            } label: {
                Label("Delete", systemImage: "trash")
                    .font(.subheadline.weight(.medium))
            }
            .disabled(totalSelected == 0)
            .confirmationDialog(
                "Delete \(deleteCountLabel) permanently?",
                isPresented: $showBatchDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("Delete \(deleteCountLabel)", role: .destructive) {
                    let selectedItems = cachedFilteredMediaItems.filter { selectedVisibleMedia.contains($0.relativePath) }
                    let selectedOthers = cachedFilteredOtherFiles.filter { selectedVisibleOther.contains($0.relativePath) }
                    if !selectedItems.isEmpty {
                        mediaManager.deleteItems(selectedItems)
                    }
                    if !selectedOthers.isEmpty {
                        mediaManager.deleteOtherFiles(selectedOthers)
                    }
                    selectedMediaPaths.removeAll()
                    selectedOtherPaths.removeAll()
                    isSelecting = false
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Selected files will be permanently removed from your device and all playlists.")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private func parentPath(of path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent == "." ? "" : parent
    }

    private var emptyLibraryView: some View {
        ContentUnavailableView {
            Label("No Local Files Yet", systemImage: "play.square.stack")
        } description: {
            Text("Import songs, videos, folders, ZIPs, or photos from Files, Photos, Wi-Fi Transfer, or Discovery.")
        } actions: {
            HStack(spacing: 10) {
                Button {
                    showFileImporter = true
                } label: {
                    Label("Add Files", systemImage: "doc.badge.plus")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    showFolderImporter = true
                } label: {
                    Label("Folder", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.bordered)

                Button {
                    showPhotosPicker = true
                } label: {
                    Label("Photos", systemImage: "photo.on.rectangle")
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func importGroupSyncFile(at url: URL) {
        if let group = GroupPlaylistService.shared.importSyncFile(at: url) {
            mediaManager.statusMessage = "Updated Group Playlist \"\(group.name)\""
            SystemActionRouter.shared.requestedTab = .playlists
        } else {
            mediaManager.errorMessage = GroupPlaylistService.shared.lastSyncError
                ?? "That file isn't a valid MuseJRM Group Playlist update."
        }
    }

    private func handleImporterResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            let folder = showsFolderHierarchy ? currentFolderPath : ""
            var directImports: [PendingImportItem] = []
            for url in urls {
                if url.pathExtension.lowercased() == "musegroup" {
                    importGroupSyncFile(at: url)
                } else if mediaManager.fileExists(named: url.lastPathComponent, inFolder: folder) {
                    let didAccess = url.startAccessingSecurityScopedResource()
                    pendingConflicts.append(PendingImportItem(url: url, folderPath: folder, didAccessSecurityScope: didAccess))
                } else {
                    let didAccess = url.startAccessingSecurityScopedResource()
                    directImports.append(PendingImportItem(url: url, folderPath: folder, didAccessSecurityScope: didAccess))
                }
            }
            if !directImports.isEmpty {
                let docsURL = MediaItem.documentsDirectory
                let hadPriorItems = !mediaManager.items.isEmpty
                Task { @MainActor in
                    await performBackgroundImports(directImports, docsURL: docsURL, hadPriorItems: hadPriorItems)
                }
            }
            advanceNextConflict()
        case .failure(let error):
            mediaManager.errorMessage = "File picker failed: \(error.localizedDescription)"
        }
    }

    @MainActor
    private func performBackgroundImports(
        _ entries: [PendingImportItem],
        docsURL: URL,
        hadPriorItems: Bool
    ) async {
        let batchResult = await Task.detached(priority: .userInitiated) {
            Self.copyImportBatchOffMain(entries: entries, docsURL: docsURL)
        }.value

        let importedAnything = !batchResult.importedRelativePaths.isEmpty || !batchResult.importedFolderPrefixes.isEmpty
        if importedAnything {
            mediaManager.loadLocalFiles()

            if !hadPriorItems {
                let exactPaths = Set(batchResult.importedRelativePaths)
                let folderPrefixes = batchResult.importedFolderPrefixes
                let newlyAddedMedia = mediaManager.items.filter { item in
                    guard !item.isHLS else { return false }
                    if exactPaths.contains(item.relativePath) { return true }
                    return folderPrefixes.contains { item.relativePath.hasPrefix($0) }
                }
                for (index, item) in newlyAddedMedia.enumerated() {
                    if !mediaManager.isAIAnalysisPending(for: item) {
                        mediaManager.markAIAnalysisPendingIfNeeded(
                            for: item,
                            flushState: index == newlyAddedMedia.count - 1
                        )
                    }
                }
            }

            if batchResult.savedNames.count == 1, let onlyName = batchResult.savedNames.first {
                if !batchResult.importedFolderPrefixes.isEmpty {
                    let count = batchResult.copiedFileCount
                    mediaManager.statusMessage = "Saved folder \"\(onlyName)\" (\(count) \(count == 1 ? "file" : "files"))"
                } else {
                    mediaManager.statusMessage = "Saved \(onlyName)"
                }
            } else if batchResult.savedNames.count > 1 {
                mediaManager.statusMessage = "Saved \(batchResult.savedNames.count) items"
            }
        } else if let firstError = batchResult.firstError {
            mediaManager.errorMessage = firstError
        }
    }

    private nonisolated static func uniqueDestinationURL(for fileName: String, inDirectory baseFolder: URL) -> URL {
        let nsName = fileName as NSString
        let baseName = nsName.deletingPathExtension
        let ext = nsName.pathExtension

        var candidate = baseFolder.appendingPathComponent(fileName)
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let nextName = ext.isEmpty ? "\(baseName) (\(counter))" : "\(baseName) (\(counter)).\(ext)"
            candidate = baseFolder.appendingPathComponent(nextName)
            counter += 1
        }
        return candidate
    }

    private nonisolated static func copyDirectoryContentsOffMain(
        from sourceFolderURL: URL,
        to destFolderURL: URL
    ) throws -> Int {
        let fm = FileManager.default
        try fm.createDirectory(at: destFolderURL, withIntermediateDirectories: true)

        let baseComponents = sourceFolderURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard let enumerator = fm.enumerator(
            at: sourceFolderURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var copiedCount = 0
        while let childURL = enumerator.nextObject() as? URL {
            if childURL.lastPathComponent == "__MACOSX" {
                enumerator.skipDescendants()
                continue
            }

            let childComponents = childURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            guard childComponents.count > baseComponents.count,
                  Array(childComponents.prefix(baseComponents.count)) == baseComponents else {
                continue
            }

            let relComponents = childComponents.dropFirst(baseComponents.count)
            let targetChildURL = relComponents.reduce(destFolderURL) { $0.appendingPathComponent($1) }
            let values = try? childURL.resourceValues(forKeys: [.isDirectoryKey])
            let isChildDir = values?.isDirectory == true

            if isChildDir && childURL.pathExtension.lowercased() != "movpkg" {
                try fm.createDirectory(at: targetChildURL, withIntermediateDirectories: true)
            } else {
                let childDidAccess = childURL.startAccessingSecurityScopedResource()
                defer {
                    if childDidAccess {
                        childURL.stopAccessingSecurityScopedResource()
                    }
                }
                try fm.createDirectory(
                    at: targetChildURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                if fm.fileExists(atPath: targetChildURL.path) {
                    try fm.removeItem(at: targetChildURL)
                }
                try fm.copyItem(at: childURL, to: targetChildURL)
                _ = MediaManager.ensureLockScreenReadableProtection(at: targetChildURL)
                copiedCount += 1
                if childURL.pathExtension.lowercased() == "movpkg" {
                    enumerator.skipDescendants()
                }
            }
        }

        return copiedCount
    }

    private nonisolated static func copyImportBatchOffMain(
        entries: [PendingImportItem],
        docsURL: URL
    ) -> BackgroundImportBatchResult {
        let fm = FileManager.default
        var importedRelativePaths: [String] = []
        var importedFolderPrefixes: [String] = []
        var savedNames: [String] = []
        var copiedFileCount = 0
        var firstError: String?

        for entry in entries {
            defer {
                if entry.didAccessSecurityScope {
                    entry.url.stopAccessingSecurityScopedResource()
                }
            }

            let sourceURL = entry.url
            let folderPath = entry.folderPath
            let targetDir = folderPath.isEmpty
                ? docsURL
                : docsURL.appendingPathComponent(folderPath, isDirectory: true)
            let resourceValues = try? sourceURL.resourceValues(forKeys: [.isDirectoryKey])
            let isDirectory = (resourceValues?.isDirectory == true) && sourceURL.pathExtension.lowercased() != "movpkg"

            if sourceURL.standardizedFileURL.deletingLastPathComponent() == targetDir.standardizedFileURL {
                let rel = folderPath.isEmpty ? sourceURL.lastPathComponent : "\(folderPath)/\(sourceURL.lastPathComponent)"
                if isDirectory {
                    importedFolderPrefixes.append(rel + "/")
                } else {
                    importedRelativePaths.append(rel)
                }
                savedNames.append(sourceURL.lastPathComponent)
                continue
            }

            let destURL = uniqueDestinationURL(for: sourceURL.lastPathComponent, inDirectory: targetDir)

            do {
                try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

                if isDirectory {
                    let sourceBase = sourceURL.resolvingSymlinksInPath().standardizedFileURL
                    let destBase = destURL.resolvingSymlinksInPath().standardizedFileURL
                    guard destBase != sourceBase,
                          !destBase.path.hasPrefix(sourceBase.path + "/") else {
                        if firstError == nil {
                            firstError = "Cannot import a folder into itself."
                        }
                        continue
                    }

                    let copied = try copyDirectoryContentsOffMain(from: sourceURL, to: destURL)
                    let relFolder = folderPath.isEmpty ? destURL.lastPathComponent : "\(folderPath)/\(destURL.lastPathComponent)"
                    importedFolderPrefixes.append(relFolder + "/")
                    savedNames.append(destURL.lastPathComponent)
                    copiedFileCount += copied
                    continue
                }

                let srcExt = sourceURL.pathExtension.lowercased()
                if MediaItem.allSupportedExtensions.contains(srcExt) && !["m3u8", "movpkg"].contains(srcExt) {
                    let srcSize = (try? fm.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                    guard srcSize > 0 else {
                        if firstError == nil {
                            firstError = "Cannot import an empty media file."
                        }
                        continue
                    }
                    if let fh = try? FileHandle(forReadingFrom: sourceURL) {
                        defer { try? fh.close() }
                        if let head = try? fh.read(upToCount: 512),
                           WebMediaDownloader.isInvalidMediaPayloadHeader(head) {
                            if firstError == nil {
                                firstError = "File appears to be corrupted or not valid media."
                            }
                            continue
                        }
                    }
                }

                try fm.copyItem(at: sourceURL, to: destURL)
                _ = MediaManager.ensureLockScreenReadableProtection(at: destURL)
                let rel = folderPath.isEmpty ? destURL.lastPathComponent : "\(folderPath)/\(destURL.lastPathComponent)"
                importedRelativePaths.append(rel)
                savedNames.append(destURL.lastPathComponent)
                copiedFileCount += 1
            } catch {
                if firstError == nil {
                    firstError = "Import failed: \(error.localizedDescription)"
                }
            }
        }

        return BackgroundImportBatchResult(
            importedRelativePaths: importedRelativePaths,
            importedFolderPrefixes: importedFolderPrefixes,
            savedNames: savedNames,
            copiedFileCount: copiedFileCount,
            firstError: firstError
        )
    }

    private func releaseSecurityScope(for item: PendingImportItem) {
        if item.didAccessSecurityScope {
            item.url.stopAccessingSecurityScopedResource()
        }
    }

    private func advanceNextConflict() {
        guard activeConflict == nil, !pendingConflicts.isEmpty else { return }
        activeConflict = pendingConflicts.removeFirst()
    }

    private func resolveConflict(_ conflict: PendingImportItem, action: DuplicateConflictAction?) {
        guard handledConflictIDs.insert(conflict.id).inserted else { return }
        if activeConflict?.id == conflict.id {
            activeConflict = nil
        }
        conflictAdvanceTask?.cancel()
        let dismissedAt = DispatchTime.now().uptimeNanoseconds
        let docsURL = MediaItem.documentsDirectory
        let hadPriorItems = !mediaManager.items.isEmpty
        conflictAdvanceTask = Task { @MainActor in
            if let action {
                switch action {
                case .keepBoth:
                    // Pass ownership of security scope to the background batch copy helper (releases in defer).
                    await performBackgroundImports([conflict], docsURL: docsURL, hadPriorItems: hadPriorItems)
                case .overwrite:
                    mediaManager.importAnyFile(from: conflict.url, inFolder: conflict.folderPath, conflictAction: .overwrite)
                    releaseSecurityScope(for: conflict)
                }
            } else {
                releaseSecurityScope(for: conflict)
            }

            let elapsed = DispatchTime.now().uptimeNanoseconds &- dismissedAt
            let minDismissDelay: UInt64 = 380_000_000
            if elapsed < minDismissDelay {
                try? await Task.sleep(nanoseconds: minDismissDelay - elapsed)
            }
            handledConflictIDs.remove(conflict.id)
            guard !Task.isCancelled else { return }
            advanceNextConflict()
        }
    }

    private func dismissActiveConflictAndAdvance() {
        guard let current = activeConflict else { return }
        activeConflict = nil
        let dismissedAt = DispatchTime.now().uptimeNanoseconds
        conflictAdvanceTask?.cancel()
        conflictAdvanceTask = Task { @MainActor in
            // Wait briefly so any button action on the same tap can claim `current.id` in `handledConflictIDs`.
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard !handledConflictIDs.contains(current.id) else { return }
            guard handledConflictIDs.insert(current.id).inserted else { return }
            releaseSecurityScope(for: current)

            let elapsed = DispatchTime.now().uptimeNanoseconds &- dismissedAt
            let minDismissDelay: UInt64 = 380_000_000
            if elapsed < minDismissDelay {
                try? await Task.sleep(nanoseconds: minDismissDelay - elapsed)
            }
            handledConflictIDs.remove(current.id)
            guard !Task.isCancelled else { return }
            advanceNextConflict()
        }
    }

    private func clearPendingConflicts(activeItem: PendingImportItem? = nil) {
        conflictAdvanceTask?.cancel()
        conflictAdvanceTask = nil
        if let activeItem, handledConflictIDs.insert(activeItem.id).inserted {
            releaseSecurityScope(for: activeItem)
        }
        if let current = activeConflict {
            activeConflict = nil
            if handledConflictIDs.insert(current.id).inserted {
                releaseSecurityScope(for: current)
            }
        }
        for conflict in pendingConflicts {
            releaseSecurityScope(for: conflict)
        }
        pendingConflicts.removeAll()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                handledConflictIDs.removeAll()
            }
        }
    }
}

private struct MoveToFolderSheet: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(\.dismiss) private var dismiss

    let target: MoveTarget
    let onComplete: () -> Void

    @State private var showCreateFolder = false
    @State private var newFolderName = ""

    var body: some View {
        NavigationStack {
            List {
                Button {
                    moveAll(to: "")
                } label: {
                    Label("This iPhone (Root)", systemImage: "house")
                }

                if !mediaManager.folders.isEmpty {
                    Section("Folders") {
                        ForEach(mediaManager.folders) { folder in
                            Button {
                                moveAll(to: folder.relativePath)
                            } label: {
                                HStack {
                                    Label(folder.relativePath, systemImage: "folder.fill")
                                    Spacer()
                                    Text("\(folder.itemCount)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Move to Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        newFolderName = ""
                        showCreateFolder = true
                    } label: {
                        Image(systemName: "folder.badge.plus")
                    }
                }
            }
            .alert("New Folder", isPresented: $showCreateFolder) {
                TextField("Folder name", text: $newFolderName)
                Button("Cancel", role: .cancel) { newFolderName = "" }
                Button("Create & Move") {
                    if let folder = mediaManager.createFolder(named: newFolderName) {
                        moveAll(to: folder.relativePath)
                    }
                    newFolderName = ""
                }
            }
        }
    }

    private func moveAll(to destinationFolder: String) {
        if !target.mediaItems.isEmpty {
            mediaManager.moveItems(target.mediaItems, toFolder: destinationFolder)
        }
        for file in target.otherFiles {
            mediaManager.moveOtherFile(file, toFolder: destinationFolder)
        }
        onComplete()
        dismiss()
    }
}

private struct BatchAddToPlaylistSheet: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(\.dismiss) private var dismiss

    let items: [MediaItem]
    let onDone: () -> Void

    @State private var showNewPlaylist = false
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                if mediaManager.playlists.isEmpty {
                    Text("No playlists yet. Tap + to create one.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(mediaManager.playlists) { playlist in
                        Button {
                            mediaManager.add(items, to: playlist)
                            onDone()
                            dismiss()
                        } label: {
                            Label(playlist.name, systemImage: "music.note.list")
                        }
                    }
                }
            }
            .navigationTitle("Add \(items.count) to Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        newName = ""
                        showNewPlaylist = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .alert("New Playlist", isPresented: $showNewPlaylist) {
                TextField("Playlist name", text: $newName)
                Button("Cancel", role: .cancel) { newName = "" }
                Button("Create & Add") {
                    if let playlist = mediaManager.createPlaylist(name: newName, initialPaths: items.map(\.relativePath)) {
                        mediaManager.statusMessage = "Added \(items.count) to \"\(playlist.name)\""
                        onDone()
                        dismiss()
                    }
                    newName = ""
                }
            }
        }
    }
}
