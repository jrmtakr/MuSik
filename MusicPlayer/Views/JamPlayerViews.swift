import SwiftUI
import UIKit

enum JamStyle {
    /// Dark text reads better than white on the bright green.
    static let onGreen = Color(red: 0.02, green: 0.13, blue: 0.05)

    static func color(for senderID: String) -> Color {
        let palette: [Color] = [.indigo, .orange, .teal, .pink, .blue, .brown, .purple, .mint]
        return palette[Int((JamLinkID.make(from: senderID) ?? 0) % UInt64(palette.count))]
    }
}

struct JamAvatar: View {
    let id: String
    let name: String
    var size: CGFloat = 32

    var body: some View {
        Text(String(name.prefix(1)).uppercased())
            .font(.system(size: size * 0.42, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(JamStyle.color(for: id).gradient, in: Circle())
            .accessibilityHidden(true)
    }
}

/// Cover art for a Jam song: from this phone if it has the song, otherwise from the web.
struct JamArtwork: View {
    @Environment(MediaManager.self) private var mediaManager

    let entry: PartyQueueEntry?
    var item: MediaItem?
    var cornerRadius: CGFloat = 8
    var targetSize: CGSize = CGSize(width: 120, height: 120)

    private var url: URL? {
        if let text = entry?.artworkURLString, let url = URL(string: text) { return url }
        guard let id = entry?.youtubeVideoID, !id.isEmpty else { return nil }
        return URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")
    }

    var body: some View {
        Color(.tertiarySystemFill)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let item, let image = mediaManager.thumbnailSlot(for: item.relativePath).image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else if let url {
                    RemoteArtworkImage(url: url, targetSize: targetSize, contentMode: .fill) {
                        note
                    }
                } else {
                    note
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .task(id: item?.relativePath) {
                if let item, !item.relativePath.hasPrefix("__remote__/") {
                    mediaManager.ensureThumbnailLoaded(for: item)
                }
            }
            .accessibilityHidden(true)
    }

    private var note: some View {
        GeometryReader { proxy in
            Image(systemName: "music.note")
                .font(.system(size: proxy.size.width * 0.34, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Position in the song. The host reads its own player; everyone else works it out from the host's last update.
struct JamScrubber: View {
    @Environment(MediaManager.self) private var mediaManager

    let state: JamPlaybackState?
    let isHost: Bool
    let canSeek: Bool
    let onSeek: (Double) -> Void

    @State private var dragged: Double?
    @State private var isDragging = false

    private var isActivelyPlaying: Bool {
        isHost ? mediaManager.isPlaying : (state?.isPlaying == true)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.5, paused: !isActivelyPlaying)) { context in
            let length = max(1, state?.durationSeconds ?? (isHost ? mediaManager.duration : 0))
            let live = isHost ? mediaManager.currentTime : (state?.estimatedPosition(at: context.date) ?? 0)
            let shown = min(max(dragged ?? live, 0), length)

            VStack(spacing: 2) {
                if canSeek {
                    Slider(
                        value: Binding(get: { shown }, set: { dragged = $0 }),
                        in: 0...length
                    ) { editing in
                        isDragging = editing
                        if !editing, let target = dragged {
                            onSeek(target)
                            if isHost { dragged = nil }
                        }
                    }
                    .tint(.green)
                    .accessibilityLabel("Position in song")
                } else {
                    ProgressView(value: shown / length)
                        .tint(.green)
                        .padding(.vertical, 12)
                }
                HStack {
                    Text(MediaTimeFormatter.format(shown))
                    Spacer()
                    Text(MediaTimeFormatter.format(length))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        // A guest's jump shows once the host answers, so hold the thumb where it was dropped until then.
        .onChange(of: state?.updatedAt) { _, _ in
            if !isDragging { dragged = nil }
        }
        .task(id: isDragging) {
            guard !isDragging, dragged != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { dragged = nil }
        }
    }
}

/// The song stays in reach at the bottom once the big player is scrolled away.
struct JamMiniBar: View {
    @Environment(MediaManager.self) private var mediaManager

    let entry: PartyQueueEntry?
    let item: MediaItem?
    let state: JamPlaybackState?
    let title: String
    let artist: String
    let isHost: Bool
    let isPlaying: Bool
    let canControl: Bool
    let canSkip: Bool
    let onTogglePlay: () -> Void
    let onSkip: () -> Void
    let onAdd: () -> Void
    var onTap: (() -> Void)? = nil

    private var leadingTrackContent: some View {
        HStack(spacing: 14) {
            JamArtwork(entry: entry, item: item)
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    var body: some View {
        HStack(spacing: 14) {
            if let onTap {
                Button(action: onTap) {
                    leadingTrackContent
                }
                .accessibilityLabel("Open the full player")
            } else {
                leadingTrackContent
            }
            if canControl {
                Button(action: onTogglePlay) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .frame(width: 32, height: 40)
                }
                .accessibilityLabel(isPlaying ? "Pause" : "Play")
                Button(action: onSkip) {
                    Image(systemName: "forward.end.fill")
                        .font(.title3)
                        .frame(width: 32, height: 40)
                }
                .disabled(!canSkip)
                .opacity(canSkip ? 1 : 0.35)
                .accessibilityLabel("Next song")
            }
            Button(action: onAdd) {
                Image(systemName: "plus")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(JamStyle.onGreen)
                    .frame(width: 38, height: 38)
                    .background(Color.green, in: Circle())
            }
            .accessibilityLabel("Add music")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.regularMaterial)
        .overlay(alignment: .top) {
            TimelineView(.animation(minimumInterval: 1.0, paused: !isPlaying)) { context in
                let length = max(1, state?.durationSeconds ?? (isHost ? mediaManager.duration : 0))
                let position = isHost ? mediaManager.currentTime : (state?.estimatedPosition(at: context.date) ?? 0)
                Rectangle()
                    .fill(.green)
                    .scaleEffect(x: min(1, max(0, position / length)), anchor: .leading)
            }
            .frame(height: 3)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }
}

struct JamBigButton: View {
    let title: String
    let systemImage: String

    var body: some View {
        // Not a Label: inside a List those spread the icon away from the text and tint it.
        HStack(spacing: 8) {
            Image(systemName: systemImage)
            Text(title)
        }
        .font(.headline)
        .foregroundStyle(JamStyle.onGreen)
        .frame(maxWidth: .infinity, minHeight: 52)
        .background(Color.green, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }
}

struct JamSmallButton: View {
    let title: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: systemImage)
            Text(title)
        }
        .font(.subheadline.weight(.semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .frame(maxWidth: .infinity, minHeight: 46)
        .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
    }
}
