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
            var tracks: [ExternalPlaylistTrack] = []
            tracks.reserveCapacity(playlist.items.count)
            for item in playlist.items {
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
            if !tracks.isEmpty {
                results.append(DevicePlaylist(id: pid, name: name, tracks: tracks))
            }
        }
        return results.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

struct AppleMusicLibraryPickerSheet: View {
    @Environment(\.dismiss) private var dismiss

    let onSelect: (AppleMusicLibraryImporter.DevicePlaylist) -> Void

    @State private var authStatus: MPMediaLibraryAuthorizationStatus = AppleMusicLibraryImporter.authorizationStatus()
    @State private var playlists: [AppleMusicLibraryImporter.DevicePlaylist] = []
    @State private var isLoading = false
    @State private var searchText = ""

    private var filteredPlaylists: [AppleMusicLibraryImporter.DevicePlaylist] {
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
                                onSelect(pl)
                                dismiss()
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
                                    Image(systemName: "arrow.down.circle")
                                        .foregroundStyle(.tint)
                                }
                            }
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
        }
    }

    private func loadIfAuthorized() async {
        if authStatus == .notDetermined {
            authStatus = await AppleMusicLibraryImporter.requestAuthorization()
        }
        guard authStatus == .authorized else { return }
        isLoading = true
        let loaded = await Task.detached(priority: .userInitiated) {
            AppleMusicLibraryImporter.loadDevicePlaylists()
        }.value
        playlists = loaded
        isLoading = false
    }
}
