import MediaPlayer
import UIKit

final class NowPlayingManager {
    private static let artworkCacheLock = NSLock()
    private static var cachedArtworkEntry: (imageID: ObjectIdentifier, artwork: MPMediaItemArtwork)?
    /// Lock-screen play/pause used to wait for the next main-thread turn, so a busy moment delayed the pause by
    /// a second. Remote commands already arrive on the main thread, so they now act right away.
    static func runOnMainNow(_ action: @escaping () -> Void) {
        if Thread.isMainThread {
            action()
        } else {
            DispatchQueue.main.async { action() }
        }
    }

    static func setupRemoteCommands(
        onPlay: @escaping () -> Void,
        onPause: @escaping () -> Void,
        onNext: @escaping () -> Void,
        onPrev: @escaping () -> Void,
        onTogglePlayPause: (() -> Void)? = nil,
        onSeek: ((TimeInterval) -> Void)? = nil,
        onLikeToggle: (() -> Void)? = nil,
        onChangeRate: ((Float) -> Void)? = nil
    ) {
        let commandCenter = MPRemoteCommandCenter.shared()

        commandCenter.playCommand.removeTarget(nil)
        commandCenter.playCommand.isEnabled = true
        commandCenter.playCommand.addTarget { _ in
            runOnMainNow(onPlay)
            return .success
        }

        commandCenter.pauseCommand.removeTarget(nil)
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.pauseCommand.addTarget { _ in
            guard MediaManager.shared.currentItem != nil else { return .noActionableNowPlayingItem }
            runOnMainNow(onPause)
            return .success
        }

        commandCenter.nextTrackCommand.removeTarget(nil)
        commandCenter.nextTrackCommand.isEnabled = true
        commandCenter.nextTrackCommand.addTarget { _ in
            guard MediaManager.shared.currentItem != nil else { return .noActionableNowPlayingItem }
            runOnMainNow(onNext)
            return .success
        }

        commandCenter.previousTrackCommand.removeTarget(nil)
        commandCenter.previousTrackCommand.isEnabled = true
        commandCenter.previousTrackCommand.addTarget { _ in
            guard MediaManager.shared.currentItem != nil else { return .noActionableNowPlayingItem }
            runOnMainNow(onPrev)
            return .success
        }

        commandCenter.togglePlayPauseCommand.removeTarget(nil)
        if let onTogglePlayPause {
            commandCenter.togglePlayPauseCommand.isEnabled = true
            commandCenter.togglePlayPauseCommand.addTarget { _ in
                if MediaManager.shared.currentItem == nil {
                    guard MediaManager.shared.isAutoPlayOnBluetoothEnabled else {
                        return .noActionableNowPlayingItem
                    }
                    runOnMainNow(onPlay)
                    return .success
                }
                runOnMainNow(onTogglePlayPause)
                return .success
            }
        } else {
            commandCenter.togglePlayPauseCommand.isEnabled = false
        }

        commandCenter.changePlaybackPositionCommand.removeTarget(nil)
        if let onSeek {
            commandCenter.changePlaybackPositionCommand.isEnabled = true
            commandCenter.changePlaybackPositionCommand.addTarget { event in
                guard MediaManager.shared.currentItem != nil else { return .noActionableNowPlayingItem }
                guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                    return .commandFailed
                }
                DispatchQueue.main.async { onSeek(positionEvent.positionTime) }
                return .success
            }
        } else {
            commandCenter.changePlaybackPositionCommand.isEnabled = false
        }

        commandCenter.likeCommand.removeTarget(nil)
        if let onLikeToggle {
            commandCenter.likeCommand.isEnabled = true
            commandCenter.likeCommand.localizedTitle = "Favorite"
            commandCenter.likeCommand.addTarget { _ in
                guard MediaManager.shared.currentItem != nil else { return .noActionableNowPlayingItem }
                DispatchQueue.main.async { onLikeToggle() }
                return .success
            }
        } else {
            commandCenter.likeCommand.isEnabled = false
        }

        commandCenter.changePlaybackRateCommand.removeTarget(nil)
        if let onChangeRate {
            commandCenter.changePlaybackRateCommand.isEnabled = true
            commandCenter.changePlaybackRateCommand.supportedPlaybackRates = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
            commandCenter.changePlaybackRateCommand.addTarget { event in
                guard MediaManager.shared.currentItem != nil else { return .noActionableNowPlayingItem }
                guard let rateEvent = event as? MPChangePlaybackRateCommandEvent else {
                    return .commandFailed
                }
                DispatchQueue.main.async { onChangeRate(rateEvent.playbackRate) }
                return .success
            }
        } else {
            commandCenter.changePlaybackRateCommand.isEnabled = false
        }
    }

    static func updateNowPlayingInfo(
        title: String,
        artist: String,
        album: String? = nil,
        duration: TimeInterval,
        elapsed: TimeInterval,
        artworkImage: UIImage?,
        playbackRate: Double = 1.0,
        mediaType: MPMediaType = .music,
        isFavorite: Bool = false,
        queueIndex: Int? = nil,
        queueCount: Int? = nil
    ) {
        let safeElapsed = elapsed.isFinite ? max(0, elapsed) : 0
        let hasValidDuration = duration.isFinite && duration > 0
        let clampedElapsed = hasValidDuration ? min(safeElapsed, duration) : safeElapsed

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyMediaType: mediaType.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: clampedElapsed,
            MPNowPlayingInfoPropertyPlaybackRate: playbackRate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]

        if let album, !album.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = album
        }

        if hasValidDuration {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }

        if let queueIndex, let queueCount, queueCount > 0 {
            info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = queueIndex
            info[MPNowPlayingInfoPropertyPlaybackQueueCount] = queueCount
        }

        if let artworkImage {
            let imgID = ObjectIdentifier(artworkImage)
            artworkCacheLock.lock()
            let artwork: MPMediaItemArtwork
            if let existing = cachedArtworkEntry, existing.imageID == imgID {
                artwork = existing.artwork
            } else {
                artwork = MPMediaItemArtwork(boundsSize: artworkImage.size) { _ in artworkImage }
                cachedArtworkEntry = (imgID, artwork)
            }
            artworkCacheLock.unlock()
            info[MPMediaItemPropertyArtwork] = artwork
        }

        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = playbackRate > 0 ? .playing : .paused
        MPRemoteCommandCenter.shared().likeCommand.isActive = isFavorite
    }

    static func clear() {
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}
