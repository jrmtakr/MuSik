#if DEBUG
import Foundation

/// Lets a UI test open the app on a library that's in a certain state. Only in test builds, never in the app file.
@MainActor
enum LaunchTestData {
    /// The last song is one the app hasn't identified yet, and a playlist import finished earlier.
    static let unidentifiedSongArgument = "-UITestUnidentifiedLastSong"

    /// Has to run before the app loads anything.
    static func applyIfAsked() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: unidentifiedSongArgument), arguments.indices.contains(flag + 1) else { return }
        let fileName = arguments[flag + 1] + ".wav"
        do {
            let support = PlaylistImportManager.jobsFileURL.deletingLastPathComponent()
            try ImportKeepAlive.silentWAV(seconds: 20)
                .write(to: MediaItem.documentsDirectory.appendingPathComponent(fileName))
            try JSONEncoder().encode(MediaManager.LibraryPersistedState(lastPlayedRelativePath: fileName))
                .write(to: support.appendingPathComponent("library_state.json"))
            try JSONEncoder().encode([finishedImport]).write(to: PlaylistImportManager.jobsFileURL)
        } catch {
            fatalError("Couldn't prepare the test library: \(error)")
        }
    }

    private static var finishedImport: PlaylistImportJob {
        PlaylistImportJob(
            id: UUID(), sourceURLString: "https://example.com/playlist", playlistName: "Finished import",
            targetPlaylistID: UUID(), preferredFormat: .audioOnly, alwaysUseBrowserResolver: false,
            respectMaxDurationLimit: true, isDiscoveringPages: false, discoveryError: nil, isPaused: false,
            isCancelled: false, createdAt: .now, updatedAt: .now, tracks: [], discoveryCompleted: true
        )
    }
}
#endif
