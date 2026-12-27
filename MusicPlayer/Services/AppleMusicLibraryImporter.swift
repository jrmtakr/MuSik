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

    static func authorizationStatus() -> MPMediaLibraryAuthorizationStatus {
        MPMediaLibrary.authorizationStatus()
    }

    static func requestAuthorization() async -> MPMediaLibraryAuthorizationStatus {
        await withCheckedContinuation { continuation in
            MPMediaLibrary.requestAuthorization { status in
                continuation.resume(returning: status)
            }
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
    @State private var loadingPlaylistID: String?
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
                    } else if playlists.isEmpty {
                        ContentUnavailableView(
                            "No Apple Music Playlists Found",
                            systemImage: "music.note.list",
                            description: Text("Add playlists to the Apple Music app on this iPhone to import them here.")
                        )
                    } else {
                        List(filteredPlaylists) { pl in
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
                        .searchable(text: $searchText, prompt: "Search playlists")
                    }
                case .denied, .restricted:
                    ContentUnavailableView {
                        Label("Media Library Access Needed", systemImage: "lock.shield")
                    } description: {
                        Text("Allow MuseJRM to read Media & Apple Music in Settings to import playlists of any size directly from your iPhone.")
                    } actions: {
                        Button("Open Settings") {
                            if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(settingsURL)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                case .notDetermined:
                    ProgressView("Requesting Apple Music permission...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                await loadIfAuthorized()
            }
            .onChange(of: scenePhase) { _, newPhase in
                guard newPhase == .active else { return }
                let latest = AppleMusicLibraryImporter.authorizationStatus()
                if latest != authStatus {
                    authStatus = latest
                }
                if latest == .authorized && playlists.isEmpty && !isLoading {
                    Task {
                        await loadIfAuthorized()
                    }
                }
            }
        }
    }

    private func selectPlaylist(_ summary: AppleMusicLibraryImporter.DevicePlaylistSummary) {
        guard loadingPlaylistID == nil else { return }
        loadingPlaylistID = summary.id
        Task {
            let tracks = await Task.detached(priority: .userInitiated) {
                AppleMusicLibraryImporter.loadTracks(forPlaylistPersistentID: summary.persistentID)
            }.value
            loadingPlaylistID = nil
            let devicePlaylist = AppleMusicLibraryImporter.DevicePlaylist(
                id: summary.id,
                name: summary.name,
                tracks: tracks
            )
            onSelect(devicePlaylist)
            dismiss()
        }
    }

    private func loadIfAuthorized() async {
        authStatus = AppleMusicLibraryImporter.authorizationStatus()
        if authStatus == .notDetermined {
            authStatus = await AppleMusicLibraryImporter.requestAuthorization()
        }
        guard authStatus == .authorized else { return }
        isLoading = true
        let loaded = await Task.detached(priority: .userInitiated) {
            AppleMusicLibraryImporter.loadDevicePlaylistSummaries()
        }.value
        playlists = loaded
        isLoading = false
    }
}
