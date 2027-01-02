import Foundation
import MediaPlayer
import SwiftUI
import UIKit

/// Official iOS MediaPlayer importer for reading unlimited-size playlists directly from the user's
/// Apple Music / iPhone Music app library (free, zero API keys, zero paid developer account, never breaks).
enum AppleMusicLibraryImporter {
    struct DevicePlaylist: Identifiable, Sendable {
        let id: String
        let name: String
        let tracks: [ExternalPlaylistTrack]
        var trackCount: Int { tracks.count }
    }

    struct DevicePlaylistSummary: Identifiable, Sendable {
        let id: String
        let persistentID: MPMediaEntityPersistentID
        let name: String
        let trackCount: Int
    }

    enum PlaylistLoadResult: Sendable {
        case loaded([DevicePlaylistSummary])
        case timedOut
    }

    enum PlaylistTracksLoadResult: Sendable {
        case loaded([ExternalPlaylistTrack])
        case timedOut
    }

    private final class OneShotContinuationGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Never>?
        private var resolvedValue: T?
        private var isFinished = false

        var isResolved: Bool {
            lock.lock()
            defer { lock.unlock() }
            return isFinished
        }

        func attach(_ continuation: CheckedContinuation<T, Never>) {
            lock.lock()
            if isFinished, let value = resolvedValue {
                lock.unlock()
                continuation.resume(returning: value)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        @discardableResult
        func resume(returning value: T) -> Bool {
            lock.lock()
            guard !isFinished else {
                lock.unlock()
                return false
            }
            isFinished = true
            let cont = continuation
            continuation = nil
            if cont == nil {
                resolvedValue = value
            }
            lock.unlock()
            cont?.resume(returning: value)
            return true
        }
    }

    static func authorizationStatus() -> MPMediaLibraryAuthorizationStatus {
        MPMediaLibrary.authorizationStatus()
    }

    /// Requests Apple Music / Media Library authorization with a thread-safe one-shot gate and timeout.
    /// Prevents infinite hangs when iOS drops or stalls the TCC permission prompt (e.g. sideloaded builds / iOS 26).
    static func requestAuthorization(timeoutSeconds: Double = 12.0) async -> MPMediaLibraryAuthorizationStatus {
        let current = MPMediaLibrary.authorizationStatus()
        guard current == .notDetermined else { return current }

        let clampedTimeout = max(timeoutSeconds, 0.5)
        let gate = OneShotContinuationGate<MPMediaLibraryAuthorizationStatus>()
        let timeoutWorkItem = DispatchWorkItem {
            gate.resume(returning: MPMediaLibrary.authorizationStatus())
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.attach(continuation)
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + clampedTimeout,
                    execute: timeoutWorkItem
                )
                DispatchQueue.main.async {
                    guard !gate.isResolved else { return }
                    MPMediaLibrary.requestAuthorization { status in
                        timeoutWorkItem.cancel()
                        gate.resume(returning: status)
                    }
                }
            }
        } onCancel: {
            timeoutWorkItem.cancel()
            gate.resume(returning: MPMediaLibrary.authorizationStatus())
        }
    }

    /// Async wrapper around `loadDevicePlaylistSummaries()` with a timeout guard so a stalled
    /// iOS MediaLibrary XPC call can never leave the playlist loader spinning forever.
    static func loadDevicePlaylistSummaries(timeoutSeconds: Double = 15.0) async -> PlaylistLoadResult {
        guard MPMediaLibrary.authorizationStatus() == .authorized else {
            return .loaded([])
        }

        let clampedTimeout = max(timeoutSeconds, 1.0)
        let gate = OneShotContinuationGate<PlaylistLoadResult>()
        let timeoutWorkItem = DispatchWorkItem {
            gate.resume(returning: .timedOut)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.attach(continuation)
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + clampedTimeout,
                    execute: timeoutWorkItem
                )
                DispatchQueue.global(qos: .userInitiated).async {
                    guard !gate.isResolved else { return }
                    let summaries = loadDevicePlaylistSummaries()
                    timeoutWorkItem.cancel()
                    gate.resume(returning: .loaded(summaries))
                }
            }
        } onCancel: {
            timeoutWorkItem.cancel()
            gate.resume(returning: .loaded([]))
        }
    }

    /// Loads lightweight playlist metadata using `playlist.count` (instant even for 10,000+ song libraries).
    static func loadDevicePlaylistSummaries() -> [DevicePlaylistSummary] {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return [] }
        let query = MPMediaQuery.playlists()
        guard let collections = query.collections as? [MPMediaPlaylist] else { return [] }

        var results: [DevicePlaylistSummary] = []
        var seenIDs = Set<String>()
        for playlist in collections {
            let count = playlist.count
            guard count > 0 else { continue }
            let persistentID = playlist.persistentID
            let pid = String(persistentID)
            guard seenIDs.insert(pid).inserted else { continue }
            let rawName = playlist.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = rawName.isEmpty ? "Apple Music Playlist" : rawName
            results.append(DevicePlaylistSummary(id: pid, persistentID: persistentID, name: name, trackCount: count))
        }
        return results.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Async wrapper around `loadTracks(forPlaylistPersistentID:)` with a timeout guard so a stalled
    /// iOS MediaLibrary XPC call can never leave a playlist row spinning forever.
    static func loadTracks(
        forPlaylistPersistentID persistentID: MPMediaEntityPersistentID,
        timeoutSeconds: Double = 25.0
    ) async -> PlaylistTracksLoadResult {
        guard MPMediaLibrary.authorizationStatus() == .authorized else {
            return .loaded([])
        }

        let clampedTimeout = max(timeoutSeconds, 1.0)
        let gate = OneShotContinuationGate<PlaylistTracksLoadResult>()
        let timeoutWorkItem = DispatchWorkItem {
            gate.resume(returning: .timedOut)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.attach(continuation)
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + clampedTimeout,
                    execute: timeoutWorkItem
                )
                DispatchQueue.global(qos: .userInitiated).async {
                    guard !gate.isResolved else { return }
                    let tracks = loadTracks(forPlaylistPersistentID: persistentID)
                    timeoutWorkItem.cancel()
                    gate.resume(returning: .loaded(tracks))
                }
            }
        } onCancel: {
            timeoutWorkItem.cancel()
            gate.resume(returning: .loaded([]))
        }
    }

    /// Extracts tracks only for the selected playlist.
    static func loadTracks(forPlaylistPersistentID persistentID: MPMediaEntityPersistentID) -> [ExternalPlaylistTrack] {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return [] }
        let query = MPMediaQuery.playlists()
        query.addFilterPredicate(
            MPMediaPropertyPredicate(
                value: NSNumber(value: persistentID),
                forProperty: MPMediaPlaylistPropertyPersistentID
            )
        )
        guard let playlist = (query.collections as? [MPMediaPlaylist])?.first else { return [] }
        return extractTracks(from: playlist)
    }

    private static func extractTracks(from playlist: MPMediaPlaylist) -> [ExternalPlaylistTrack] {
        let items = playlist.items
        var tracks: [ExternalPlaylistTrack] = []
        tracks.reserveCapacity(items.count)
        for item in items {
            guard let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { continue }
            let artist = (item.artist ?? item.albumArtist ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let durText: String? = {
                let secs = Int(item.playbackDuration.rounded())
                guard secs > 0 else { return nil }
                return String(format: "%d:%02d", secs / 60, secs % 60)
            }()
            tracks.append(
                ExternalPlaylistTrack(
                    title: title,
                    artist: artist,
                    youtubeVideoID: nil,
                    durationText: durText
                )
            )
        }
        return tracks
    }

    /// Loads every non-empty playlist from the iPhone's Music app with zero track cap.
    static func loadDevicePlaylists() -> [DevicePlaylist] {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return [] }
        let query = MPMediaQuery.playlists()
        guard let collections = query.collections as? [MPMediaPlaylist] else { return [] }

        var results: [DevicePlaylist] = []
        var seenIDs = Set<String>()
        for playlist in collections {
            let pid = String(playlist.persistentID)
            guard seenIDs.insert(pid).inserted else { continue }
            let rawName = playlist.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = rawName.isEmpty ? "Apple Music Playlist" : rawName
            let tracks = extractTracks(from: playlist)
            if !tracks.isEmpty {
                results.append(DevicePlaylist(id: pid, name: name, tracks: tracks))
            }
        }
        return results.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

struct AppleMusicLibraryPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    let onSelect: (AppleMusicLibraryImporter.DevicePlaylist) -> Void

    @State private var authStatus: MPMediaLibraryAuthorizationStatus = AppleMusicLibraryImporter.authorizationStatus()
    @State private var playlists: [AppleMusicLibraryImporter.DevicePlaylistSummary] = []
    @State private var isLoading = false
    @State private var loadTimedOut = false
    @State private var isRequestingPermission = false
    @State private var hasAttemptedPermissionRequest = false
    @State private var loadingPlaylistID: String?
    @State private var selectionError: String?
    @State private var selectPlaylistTask: Task<Void, Never>?
    @State private var searchText = ""

    private var filteredPlaylists: [AppleMusicLibraryImporter.DevicePlaylistSummary] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return playlists }
        return playlists.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        NavigationStack {
            Group {
                switch authStatus {
                case .authorized:
                    if isLoading {
                        ProgressView("Loading Apple Music playlists...")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if loadTimedOut {
                        ContentUnavailableView {
                            Label("Couldn't Load Playlists", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text("Apple Music took too long to respond on this device. Try again, or paste an Apple Music playlist link directly to import.")
                        } actions: {
                            Button("Try Again") {
                                Task {
                                    await loadPlaylists()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    } else if playlists.isEmpty {
                        ContentUnavailableView(
                            "No Apple Music Playlists Found",
                            systemImage: "music.note.list",
                            description: Text("Add playlists to the Apple Music app on this iPhone to import them here.")
                        )
                    } else {
                        List {
                            if let selectionError {
                                Section {
                                    Label(selectionError, systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                            ForEach(filteredPlaylists) { pl in
                                Button {
                                    selectPlaylist(pl)
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(pl.name)
                                                .font(.body.weight(.medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text("\(pl.trackCount) \(pl.trackCount == 1 ? "song" : "songs")")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if loadingPlaylistID == pl.id {
                                            ProgressView()
                                        } else {
                                            Image(systemName: "arrow.down.circle")
                                                .foregroundStyle(.tint)
                                        }
                                    }
                                }
                                .disabled(loadingPlaylistID != nil)
                            }
                        }
                        .scrollDismissesKeyboard(.interactively)
                        .searchable(text: $searchText, prompt: "Search playlists")
                    }
                case .denied, .restricted:
                    ContentUnavailableView {
                        Label("Media Library Access Needed", systemImage: "lock.shield")
                    } description: {
                        Text("Allow MuseJRM to read Media & Apple Music in Settings to import playlists of any size directly from your iPhone.")
                    } actions: {
                        Button("Open Settings") {
                            openAppSettings()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                case .notDetermined:
                    if isRequestingPermission || !hasAttemptedPermissionRequest {
                        ProgressView("Requesting Apple Music permission...")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView {
                            Label("Permission Prompt Unavailable", systemImage: "lock.shield")
                        } description: {
                            Text("iOS didn't show the Media & Apple Music permission prompt. This can happen on sideloaded apps or if Apple Music isn't enabled. You can also paste an Apple Music playlist link directly to import.")
                        } actions: {
                            Button("Try Again") {
                                Task {
                                    await loadIfAuthorized(isInitialAppearance: false)
                                }
                            }
                            .buttonStyle(.borderedProminent)

                            Button("Open Settings") {
                                openAppSettings()
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                @unknown default:
                    ContentUnavailableView("Unavailable", systemImage: "music.note.list")
                }
            }
            .navigationTitle("Apple Music Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task {
                await loadIfAuthorized(isInitialAppearance: true)
            }
            .onDisappear {
                selectPlaylistTask?.cancel()
                selectPlaylistTask = nil
                loadingPlaylistID = nil
            }
            .onChange(of: scenePhase) { _, newPhase in
                guard newPhase == .active else { return }
                let latest = AppleMusicLibraryImporter.authorizationStatus()
                if latest != authStatus {
                    authStatus = latest
                }
                if latest != .notDetermined {
                    isRequestingPermission = false
                }
                if latest == .authorized && playlists.isEmpty && !isLoading {
                    Task {
                        await loadPlaylists()
                    }
                }
            }
        }
    }

    private func openAppSettings() {
        if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(settingsURL)
        }
    }

    private func selectPlaylist(_ summary: AppleMusicLibraryImporter.DevicePlaylistSummary) {
        guard loadingPlaylistID == nil else { return }
        selectionError = nil
        loadingPlaylistID = summary.id
        selectPlaylistTask?.cancel()
        selectPlaylistTask = Task {
            defer {
                loadingPlaylistID = nil
                selectPlaylistTask = nil
            }
            let result = await AppleMusicLibraryImporter.loadTracks(
                forPlaylistPersistentID: summary.persistentID,
                timeoutSeconds: 25.0
            )
            guard !Task.isCancelled else { return }
            switch result {
            case .timedOut:
                selectionError = "\"\(summary.name)\" took too long to load from Apple Music. Tap again to retry."
            case .loaded(let tracks):
                let devicePlaylist = AppleMusicLibraryImporter.DevicePlaylist(
                    id: summary.id,
                    name: summary.name,
                    tracks: tracks
                )
                onSelect(devicePlaylist)
                dismiss()
            }
        }
    }

    @MainActor
    private func loadIfAuthorized(isInitialAppearance: Bool) async {
        authStatus = AppleMusicLibraryImporter.authorizationStatus()
        if authStatus == .notDetermined {
            guard !isRequestingPermission else { return }
            isRequestingPermission = true
            if isInitialAppearance {
                // Allow the sheet presentation transition to finish before triggering the system TCC dialog.
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
            if !Task.isCancelled {
                let refreshed = AppleMusicLibraryImporter.authorizationStatus()
                if refreshed == .notDetermined {
                    authStatus = await AppleMusicLibraryImporter.requestAuthorization(timeoutSeconds: 12.0)
                } else {
                    authStatus = refreshed
                }
            }
            hasAttemptedPermissionRequest = true
            isRequestingPermission = false
        }
        guard !Task.isCancelled, authStatus == .authorized else { return }
        await loadPlaylists()
    }

    @MainActor
    private func loadPlaylists() async {
        guard !isLoading else { return }
        isLoading = true
        loadTimedOut = false
        defer { isLoading = false }

        let result = await AppleMusicLibraryImporter.loadDevicePlaylistSummaries(timeoutSeconds: 15.0)
        guard !Task.isCancelled else { return }
        switch result {
        case .loaded(let loaded):
            playlists = loaded
            loadTimedOut = false
        case .timedOut:
            loadTimedOut = true
        }
    }
}
