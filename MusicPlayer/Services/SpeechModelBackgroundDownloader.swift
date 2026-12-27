import Foundation
import os

/// Downloads the speech model's files with an iOS background download session, so the download keeps going
/// when the app is on the home screen or frozen by iOS (a normal download pauses until the app is reopened).
/// All files are queued at once; iOS finishes them on its own and wakes the app when they're done.
/// Files land in the same folder layout WhisperKit uses, so the model loads from there with no extra step.
final class SpeechModelBackgroundDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = SpeechModelBackgroundDownloader()
    static let sessionIdentifier = "com.personal.musicplayer.offline.speechmodel"
    static let stockRepoID = "argmaxinc/whisperkit-coreml"

    /// The user's own models live in their own repository; everything else is a stock WhisperKit model.
    static func repoID(forVariant variant: String) -> String {
        variant.hasPrefix("musejrm-") ? ModelCatalog.repoID : stockRepoID
    }
    private static let logger = Logger(subsystem: "com.personal.musicplayer.offline", category: "SpeechModel")

    struct RemoteFile: Decodable, Equatable, Sendable {
        let type: String
        let path: String
        let size: Int64?
    }

    struct PlannedFile: Equatable, Sendable {
        let remotePath: String
        let destination: URL
        let size: Int64
    }

    /// Set by the app delegate when iOS wakes the app for finished background downloads.
    var backgroundEventsCompletionHandler: (() -> Void)?

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
        let progress: @Sendable (Double) -> Void
    }

    private struct QueuedStarter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    private let lock = NSLock()
    private var activeVariant: String?
    private var pending: Set<String> = []
    private var expectedBytes: [String: Int64] = [:]
    private var writtenBytes: [String: Int64] = [:]
    private var doneBytes: Int64 = 0
    private var totalBytes: Int64 = 0
    private var failed = false
    private var lastReportedFraction = -1.0
    private var waiters: [Waiter] = []
    private var queuedStarters: [QueuedStarter] = []

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        // All model files download side by side instead of one after another.
        config.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private override init() {}

    /// Re-attaches to downloads iOS kept running while the app was closed.
    func reconnect() {
        _ = session
    }

    static func variantFolder(base: URL, variant: String) -> URL {
        base.appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(repoID(forVariant: variant), isDirectory: true)
            .appendingPathComponent(variant, isDirectory: true)
    }

    static func remoteURL(for remotePath: String) -> URL? {
        let encoded = remotePath.split(separator: "/").map {
            String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
        }.joined(separator: "/")
        let variant = remotePath.split(separator: "/").first.map(String.init) ?? ""
        return URL(string: "https://huggingface.co/\(repoID(forVariant: variant))/resolve/main/\(encoded)")
    }

    /// The local file a finished download belongs at, worked out from its URL alone so downloads that finish
    /// after the app was relaunched still land in the right place.
    static func destination(forRemoteURL url: URL, base: URL) -> URL? {
        let marker = "/resolve/main/"
        let path = url.path
        guard let range = path.range(of: marker) else { return nil }
        let remotePath = String(path[range.upperBound...])
        let parts = remotePath.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        var dest = variantFolder(base: base, variant: parts[0])
        for part in parts.dropFirst() { dest.appendPathComponent(part) }
        return dest
    }

    /// Which files still need downloading: everything in the variant's folder that isn't already on disk at
    /// its full size (so a download interrupted halfway picks up where it left off, file by file).
    static func plan(listing: [RemoteFile], variant: String, base: URL, existingSize: (URL) -> Int64?) -> [PlannedFile] {
        let folder = variantFolder(base: base, variant: variant)
        let prefix = variant + "/"
        return listing.compactMap { file in
            guard file.type == "file", file.path.hasPrefix(prefix) else { return nil }
            let relative = String(file.path.dropFirst(prefix.count))
            guard !relative.isEmpty else { return nil }
            var dest = folder
            for part in relative.split(separator: "/") { dest.appendPathComponent(String(part)) }
            let size = file.size ?? 0
            if let have = existingSize(dest), size > 0, have == size { return nil }
            return PlannedFile(remotePath: file.path, destination: dest, size: size)
        }
    }

    static func fileSize(_ url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    /// Downloads every file of `variant` that's missing. Returns the model folder, or nil if the listing or any
    /// file failed (the caller then falls back to WhisperKit's own download).
    func download(variant: String, base: URL, progress: @escaping @Sendable (Double) -> Void) async -> URL? {
        guard !Task.isCancelled else { return nil }
        guard let listURL = URL(string: "https://huggingface.co/api/models/\(Self.repoID(forVariant: variant))/tree/main/\(variant)?recursive=true"),
              let fetched = try? await URLSession.shared.data(for: ModelCatalog.request(for: listURL)),
              (fetched.1 as? HTTPURLResponse)?.statusCode == 200,
              let listing = try? JSONDecoder().decode([RemoteFile].self, from: fetched.0) else {
            Self.logger.notice("MJRM speechModel background listing failed")
            return nil
        }
        guard !Task.isCancelled else { return nil }
        let folder = Self.variantFolder(base: base, variant: variant)
        let plan = Self.plan(listing: listing, variant: variant, base: base, existingSize: Self.fileSize)
        let allFiles = listing.filter { $0.type == "file" && $0.path.hasPrefix(variant + "/") }
        guard !allFiles.isEmpty else { return nil }
        if plan.isEmpty {
            progress(1)
            return folder
        }
        let total = allFiles.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
        let remaining = plan.reduce(Int64(0)) { $0 + $1.size }

        enum SlotAction {
            case start
            case join
            case waitForOther
        }

        while true {
            if Task.isCancelled { return nil }
            let action: SlotAction = {
                lock.lock()
                defer { lock.unlock() }
                if activeVariant == nil {
                    activeVariant = variant
                    return .start
                } else if activeVariant == variant {
                    return .join
                } else {
                    return .waitForOther
                }
            }()

            switch action {
            case .start:
                let running = await withCheckedContinuation { (cont: CheckedContinuation<[URLSessionTask], Never>) in
                    session.getAllTasks { cont.resume(returning: $0) }
                }
                let alreadyRunning = Set(
                    running.compactMap { task -> String? in
                        guard task.state == .running else { return nil }
                        return task.originalRequest?.url?.absoluteString
                    }
                )

                let waiterID = UUID()
                let ok = await withTaskCancellationHandler {
                    await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                        lock.lock()
                        if Task.isCancelled {
                            if waiters.isEmpty {
                                activeVariant = nil
                                let starters = queuedStarters
                                queuedStarters.removeAll()
                                lock.unlock()
                                for starter in starters { starter.continuation.resume() }
                                cont.resume(returning: false)
                                return
                            }
                            let (toStart, immediateResult) = setupPendingLocked(
                                plan: plan,
                                total: total,
                                remaining: remaining,
                                alreadyRunning: alreadyRunning
                            )
                            lock.unlock()
                            cont.resume(returning: false)
                            if let immediateResult {
                                finish(success: immediateResult)
                            } else {
                                for url in toStart {
                                    session.downloadTask(with: ModelCatalog.request(for: url)).resume()
                                }
                            }
                            return
                        }

                        waiters.append(Waiter(id: waiterID, continuation: cont, progress: progress))
                        let (toStart, immediateResult) = setupPendingLocked(
                            plan: plan,
                            total: total,
                            remaining: remaining,
                            alreadyRunning: alreadyRunning
                        )
                        lock.unlock()

                        if let immediateResult {
                            finish(success: immediateResult)
                            return
                        }
                        for url in toStart {
                            session.downloadTask(with: ModelCatalog.request(for: url)).resume()
                        }
                    }
                } onCancel: { [weak self] in
                    self?.cancelWaiter(id: waiterID)
                }
                return ok ? folder : nil

            case .join:
                let ok = await joinActiveDownload(variant: variant, progress: progress)
                if ok { return folder }
                if !Task.isCancelled,
                   Self.plan(listing: listing, variant: variant, base: base, existingSize: Self.fileSize).isEmpty {
                    progress(1)
                    return folder
                }
                return nil

            case .waitForOther:
                await waitForActiveDownloadToFinish()
            }
        }
    }

    /// Must be called while holding `lock`. Re-checks disk sizes before populating `pending` so files that
    /// completed while waiting on `getAllTasks` are never queued forever.
    private func setupPendingLocked(
        plan: [PlannedFile],
        total: Int64,
        remaining: Int64,
        alreadyRunning: Set<String>
    ) -> (toStart: [URL], immediateResult: Bool?) {
        var activePlan: [PlannedFile] = []
        var alreadyDoneBytes = total - remaining
        for file in plan {
            if let have = Self.fileSize(file.destination), file.size > 0, have == file.size {
                alreadyDoneBytes += file.size
                continue
            }
            activePlan.append(file)
        }
        if activePlan.isEmpty {
            return ([], true)
        }

        failed = false
        lastReportedFraction = -1
        totalBytes = max(1, total)
        doneBytes = max(0, alreadyDoneBytes)
        pending = []
        writtenBytes = [:]
        expectedBytes = [:]
        var toStart: [URL] = []
        for file in activePlan {
            guard let url = Self.remoteURL(for: file.remotePath) else { continue }
            pending.insert(url.absoluteString)
            expectedBytes[url.absoluteString] = file.size
            if !alreadyRunning.contains(url.absoluteString) {
                toStart.append(url)
            }
        }
        if pending.isEmpty {
            return ([], false)
        }
        return (toStart, nil)
    }

    private func joinActiveDownload(variant: String, progress: @escaping @Sendable (Double) -> Void) async -> Bool {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if Task.isCancelled || activeVariant != variant {
                    lock.unlock()
                    cont.resume(returning: false)
                    return
                }
                waiters.append(Waiter(id: waiterID, continuation: cont, progress: progress))
                lock.unlock()
            }
        } onCancel: { [weak self] in
            self?.cancelWaiter(id: waiterID)
        }
    }

    private func waitForActiveDownloadToFinish() async {
        let starterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                lock.lock()
                if Task.isCancelled || activeVariant == nil {
                    lock.unlock()
                    cont.resume()
                    return
                }
                queuedStarters.append(QueuedStarter(id: starterID, continuation: cont))
                lock.unlock()
            }
        } onCancel: { [weak self] in
            self?.cancelQueuedStarter(id: starterID)
        }
    }

    private func cancelWaiter(id: UUID) {
        lock.lock()
        guard let idx = waiters.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        let removed = waiters.remove(at: idx)
        lock.unlock()
        removed.continuation.resume(returning: false)
    }

    private func cancelQueuedStarter(id: UUID) {
        lock.lock()
        guard let idx = queuedStarters.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        let removed = queuedStarters.remove(at: idx)
        lock.unlock()
        removed.continuation.resume()
    }

    private static func baseFolderForCompletedDownloads() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhisperModels", isDirectory: true)
    }

    private func reportProgress() {
        lock.lock()
        let written = writtenBytes.values.reduce(0, +)
        let fraction = min(1, Double(doneBytes + written) / Double(max(1, totalBytes)))
        // Only pass on changes of half a percent or more, so the progress bar doesn't flood the screen with updates.
        let shouldReport = fraction - lastReportedFraction >= 0.005 || fraction >= 1
        if shouldReport { lastReportedFraction = fraction }
        let handlers = waiters.map(\.progress)
        lock.unlock()
        if shouldReport {
            for handler in handlers { handler(fraction) }
        }
    }

    private func finish(success: Bool) {
        lock.lock()
        let currentWaiters = waiters
        waiters.removeAll()
        let starters = queuedStarters
        queuedStarters.removeAll()
        activeVariant = nil
        pending.removeAll()
        writtenBytes.removeAll()
        expectedBytes.removeAll()
        lock.unlock()
        if success {
            for waiter in currentWaiters { waiter.progress(1) }
        }
        for waiter in currentWaiters { waiter.continuation.resume(returning: success) }
        for starter in starters { starter.continuation.resume() }
    }

    private func markDone(_ key: String, success: Bool) {
        lock.lock()
        guard pending.contains(key) else {
            lock.unlock()
            return
        }
        pending.remove(key)
        writtenBytes[key] = nil
        if success {
            doneBytes += expectedBytes[key] ?? 0
        } else {
            failed = true
        }
        let allDone = pending.isEmpty
        let anyFailed = failed
        lock.unlock()
        reportProgress()
        if allDone { finish(success: !anyFailed) }
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let url = downloadTask.originalRequest?.url else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status),
              let dest = Self.destination(forRemoteURL: url, base: Self.baseFolderForCompletedDownloads()) else {
            markDone(url.absoluteString, success: false)
            return
        }
        // The temporary file is deleted as soon as this method returns, so it must be moved now.
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.moveItem(at: location, to: dest)
            markDone(url.absoluteString, success: true)
        } catch {
            markDone(url.absoluteString, success: false)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let key = downloadTask.originalRequest?.url?.absoluteString else { return }
        lock.lock()
        let tracked = pending.contains(key)
        if tracked { writtenBytes[key] = totalBytesWritten }
        lock.unlock()
        if tracked { reportProgress() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard error != nil, let key = task.originalRequest?.url?.absoluteString else { return }
        markDone(key, success: false)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { [weak self] in
            let handler = self?.backgroundEventsCompletionHandler
            self?.backgroundEventsCompletionHandler = nil
            handler?()
        }
    }
}
