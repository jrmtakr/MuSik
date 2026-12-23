import Foundation

/// A song that was liked while streaming and isn't saved on the phone yet. It's remembered by what it is, because the
/// link it played from stops working after a few hours. Once the song is saved, the like moves to the saved file.
struct LikedStream: Codable, Hashable, Identifiable, Sendable {
    var videoID: String?
    var title: String
    var artist: String
    var durationSeconds: Double?
    var artworkURLString: String?
    var isVideo: Bool?
    var likedAt: Date = .now

    var id: String { videoID ?? "\(title)|\(artist)" }
    var artworkURL: URL? { artworkURLString.flatMap(URL.init(string:)) }

    /// The same upload, or the same title and artist at the same length. A version with another length is another song.
    func isSameSong(videoID otherID: String?, title otherTitle: String, artist otherArtist: String?, durationSeconds otherDuration: Double?) -> Bool {
        if let videoID, !videoID.isEmpty, videoID == otherID { return true }
        let titleKey = ArtistDatabase.normalizeLookupKey(title)
        guard !titleKey.isEmpty,
              titleKey == ArtistDatabase.normalizeLookupKey(otherTitle),
              ArtistDatabase.normalizeLookupKey(artist) == ArtistDatabase.normalizeLookupKey(otherArtist ?? "") else { return false }
        if let durationSeconds, let otherDuration, durationSeconds > 1, otherDuration > 1 {
            return abs(durationSeconds - otherDuration) <= 2
        }
        return true
    }
}
