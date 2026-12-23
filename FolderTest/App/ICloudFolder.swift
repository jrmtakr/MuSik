import Foundation

/// The folder picked in Files. Every read and write goes through the system's file coordination, which is what makes
/// iCloud Drive notice them.
final class ICloudFolder: NSObject, FolderAccess, NSFilePresenter, @unchecked Sendable {
    struct Sharing: Equatable {
        var isInICloud = false
        var isShared = false
        var isMine = true
        var canWrite = true
        var owner: String?
    }

    enum Failure: LocalizedError {
        case tooSlow
        var errorDescription: String? { "iCloud took too long. The app keeps trying." }
    }

    private static let bookmarkKey = "folder.bookmark"
    /// iCloud can hold a read for as long as the network is gone.
    private static let patience: TimeInterval = 20

    let url: URL
    var onChange: () -> Void = {}
    private let queue = DispatchQueue(label: "folder", qos: .userInitiated)
    private let timers = DispatchQueue(label: "folder.timers")
    private var lastLook = Date.distantPast

    var presentedItemURL: URL? { url }
    let presentedItemOperationQueue = OperationQueue()

    private init(_ url: URL) {
        self.url = url
        super.init()
        NSFileCoordinator.addFilePresenter(self)
    }

    static func remember(_ url: URL) throws -> ICloudFolder {
        guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
        UserDefaults.standard.set(try url.bookmarkData(), forKey: bookmarkKey)
        return ICloudFolder(url)
    }

    static func remembered() -> ICloudFolder? {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &isStale),
              url.startAccessingSecurityScopedResource() else { return nil }
        if isStale, let new = try? url.bookmarkData() { UserDefaults.standard.set(new, forKey: bookmarkKey) }
        return ICloudFolder(url)
    }

    func close() {
        NSFileCoordinator.removeFilePresenter(self)
        url.stopAccessingSecurityScopedResource()
    }

    var sharing: Sharing {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        guard let v = try? fresh.resourceValues(forKeys: [
            .isUbiquitousItemKey, .ubiquitousItemIsSharedKey, .ubiquitousSharedItemCurrentUserRoleKey,
            .ubiquitousSharedItemCurrentUserPermissionsKey, .ubiquitousSharedItemOwnerNameComponentsKey
        ]) else { return Sharing() }
        return Sharing(
            isInICloud: v.isUbiquitousItem == true,
            isShared: v.ubiquitousItemIsShared == true,
            isMine: v.ubiquitousSharedItemCurrentUserRole != .participant,
            canWrite: v.ubiquitousSharedItemCurrentUserPermissions != .readOnly,
            owner: v.ubiquitousSharedItemOwnerNameComponents.map { PersonNameComponentsFormatter().string(from: $0) }
        )
    }

    // MARK: - Changes

    func presentedItemDidChange() { onChange() }
    func presentedSubitemDidChange(at url: URL) { onChange() }
    func presentedSubitemDidAppear(at url: URL) { onChange() }

    // MARK: - FolderAccess

    func list(_ directory: String) async throws -> [FolderFile] {
        let place = url.appendingPathComponent(directory, isDirectory: true)
        return try await run { [self] coordinator in
            if !FileManager.default.fileExists(atPath: place.path) {
                try coordinator.write(place, options: []) {
                    try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true)
                }
            }
            // Looking into the folder itself makes iCloud ask Apple what's new in it.
            if Date().timeIntervalSince(lastLook) > 5 {
                lastLook = Date()
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                try? FileManager.default.startDownloadingUbiquitousItem(at: place)
            }
            let isInICloud = (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
            let files = try coordinator.read(place) {
                try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: Array(Self.keys))
            }
            return files.map { describe($0, isInICloud: isInICloud) }
        }
    }

    func ask(for path: String) async {
        try? FileManager.default.startDownloadingUbiquitousItem(at: url.appendingPathComponent(path))
    }

    func read(_ path: String) async throws -> Data {
        let file = url.appendingPathComponent(path)
        return try await run { coordinator in try coordinator.read(file) { try Data(contentsOf: $0) } }
    }

    func write(_ data: Data, to path: String) async throws {
        let file = url.appendingPathComponent(path)
        try await run { coordinator in
            // Written in place, so iCloud sees the same file with new contents.
            try coordinator.write(file, options: .forReplacing) { try data.write(to: $0) }
        }
    }

    func delete(_ path: String) async throws {
        let file = url.appendingPathComponent(path)
        try await run { coordinator in
            try coordinator.write(file, options: .forDeleting) { try FileManager.default.removeItem(at: $0) }
        }
    }

    // MARK: - Details

    private static let keys: Set<URLResourceKey> = [
        .fileSizeKey, .contentModificationDateKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsUploadedKey,
        .ubiquitousItemUploadingErrorKey, .ubiquitousItemDownloadingErrorKey
    ]

    private func describe(_ file: URL, isInICloud: Bool) -> FolderFile {
        var file = file
        file.removeAllCachedResourceValues()
        let v = try? file.resourceValues(forKeys: Self.keys)
        let (name, isPlaceholder) = Self.realName(file.lastPathComponent)
        let error = v?.ubiquitousItemUploadingError ?? v?.ubiquitousItemDownloadingError
        return FolderFile(
            name: name,
            size: isPlaceholder ? nil : v?.fileSize,
            modified: v?.contentModificationDate,
            isHere: !isInICloud || (!isPlaceholder && (v?.ubiquitousItemDownloadingStatus ?? .current) == .current),
            isUploaded: !isInICloud || v?.ubiquitousItemIsUploaded == true,
            isRefused: (v?.ubiquitousItemUploadingError).map(Self.isFull) ?? false,
            problem: error.map { "\($0.domain) \($0.code)" }
        )
    }

    static func isFull(_ error: NSError) -> Bool {
        error.domain == NSCocoaErrorDomain && error.code == NSUbiquitousFileNotUploadedDueToQuotaError
    }

    /// A file that isn't on this phone yet can show up as ".name.icloud".
    static func realName(_ name: String) -> (name: String, isPlaceholder: Bool) {
        guard name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > 8 else { return (name, false) }
        return (String(name.dropFirst().dropLast(7)), true)
    }

    private func run<T>(_ work: @escaping (NSFileCoordinator) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { done in
            queue.async { [self] in
                let coordinator = NSFileCoordinator(filePresenter: self)
                let timer = DispatchWorkItem { coordinator.cancel() }
                timers.asyncAfter(deadline: .now() + Self.patience, execute: timer)
                let result = Result { try work(coordinator) }
                timer.cancel()
                done.resume(with: result.mapError {
                    ($0 as? CocoaError)?.code == .userCancelled ? Failure.tooSlow : $0
                })
            }
        }
    }
}

private extension NSFileCoordinator {
    func read<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        var problem: NSError?
        var result: Result<T, Error>?
        coordinate(readingItemAt: url, options: [], error: &problem) { place in result = Result { try body(place) } }
        if let problem { throw problem }
        return try (result ?? .failure(CocoaError(.fileReadUnknown))).get()
    }

    func write(_ url: URL, options: WritingOptions, _ body: (URL) throws -> Void) throws {
        var problem: NSError?
        var result: Result<Void, Error>?
        coordinate(writingItemAt: url, options: options, error: &problem) { place in result = Result { try body(place) } }
        if let problem { throw problem }
        try (result ?? .failure(CocoaError(.fileWriteUnknown))).get()
    }
}
