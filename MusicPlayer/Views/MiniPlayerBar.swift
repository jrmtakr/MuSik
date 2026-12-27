import SwiftUI

struct MiniPlayerBar: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(SleepTimerManager.self) private var sleepTimer
    let onExpand: () -> Void
    var onQueueTap: (() -> Void)? = nil

    @GestureState private var dragTranslationX: CGFloat = 0
    @State private var swipeOffsetX: CGFloat = 0
    @State private var isDismissing = false
    @State private var dismissWorkItem: DispatchWorkItem?

    private var effectiveOffsetX: CGFloat {
        isDismissing ? swipeOffsetX : dragTranslationX
    }

    private func cancelPendingDismiss() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        swipeOffsetX = 0
        isDismissing = false
    }

    private func dismissMiniPlayer(direction: CGFloat, itemPath: String) {
        guard !isDismissing else { return }
        isDismissing = true
        AppHaptics.light()
        withAnimation(.easeOut(duration: 0.2)) {
            swipeOffsetX = direction >= 0 ? 420 : -420
        }
        dismissWorkItem?.cancel()
        let work = DispatchWorkItem {
            guard isDismissing, mediaManager.currentItem?.relativePath == itemPath else {
                swipeOffsetX = 0
                isDismissing = false
                return
            }
            mediaManager.stop()
            swipeOffsetX = 0
            isDismissing = false
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    var body: some View {
        if let item = mediaManager.currentItem {
            VStack(spacing: 0) {
                MiniPlayerProgressLine()
                    .frame(height: 3)

                HStack(spacing: 12) {
                    MediaArtworkView(
                        item: item,
                        image: mediaManager.thumbnails[item.relativePath],
                        cornerRadius: 8,
                        iconSize: 16
                    )
                    .frame(width: 44, height: 44)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.displayTitle)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)

                        HStack(spacing: 4) {
                            let artistText = (item.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            Text(artistText.isEmpty ? (item.isVideo ? "Video" : "Audio") : artistText)
                                .lineLimit(1)
                            Text("•")
                            MiniPlayerTimeText()
                            if sleepTimer.isActive {
                                Text("•")
                                Image(systemName: "moon.zzz.fill")
                                Text(sleepTimer.formattedRemaining)
                                    .monospacedDigit()
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        mediaManager.togglePlayPause()
                    } label: {
                        Image(systemName: mediaManager.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3)
                            .frame(width: 34, height: 38)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        mediaManager.playNext()
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.body)
                            .frame(width: 30, height: 38)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if let onQueueTap {
                        Button {
                            onQueueTap()
                        } label: {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: "list.bullet")
                                    .font(.body)
                                    .foregroundStyle(mediaManager.upNextPaths.isEmpty ? Color.primary : Color.accentColor)
                                    .frame(width: 32, height: 38)
                                if !mediaManager.upNextPaths.isEmpty {
                                    Text("\(min(mediaManager.upNextPaths.count, 99))")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.accentColor, in: Capsule())
                                        .offset(x: 4, y: 2)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Playing Next Queue")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .offset(x: effectiveOffsetX)
            .opacity(max(0.15, 1.0 - min(abs(effectiveOffsetX) / 220.0, 0.85)))
            .contentShape(Rectangle())
            .onTapGesture {
                guard !isDismissing else { return }
                onExpand()
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 24, coordinateSpace: .local)
                    .updating($dragTranslationX) { value, state, _ in
                        guard !isDismissing else { return }
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if abs(dx) > abs(dy) * 1.15 {
                            state = dx
                        }
                    }
                    .onEnded { value in
                        guard !isDismissing else { return }
                        let dx = value.translation.width
                        let dy = value.translation.height
                        let predicted = value.predictedEndTranslation.width
                        let isHorizontal = abs(dx) > abs(dy) * 1.15
                        if isHorizontal && (abs(dx) > 90 || abs(predicted) > 150) {
                            swipeOffsetX = dx
                            dismissMiniPlayer(direction: dx != 0 ? dx : predicted, itemPath: item.relativePath)
                        }
                    }
            )
            .onAppear {
                cancelPendingDismiss()
            }
            .onChange(of: item.relativePath) { _, _ in
                cancelPendingDismiss()
            }
        } else if !mediaManager.upNextItems.isEmpty, let onQueueTap {
            let queued = mediaManager.upNextItems
            HStack(spacing: 12) {
                Image(systemName: "list.bullet.rectangle.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text("\(queued.count) Ready in Queue")
                        .font(.subheadline.weight(.semibold))
                    if let first = queued.first {
                        Text("Up Next: \(first.displayTitle)\(first.isVideo ? " (Video)" : "")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                Button {
                    mediaManager.playQueuedItem(at: 0)
                    if mediaManager.currentItem?.isVideo == true {
                        onExpand()
                    }
                } label: {
                    Image(systemName: "play.fill")
                        .font(.body)
                        .padding(8)
                        .background(Color.accentColor, in: Circle())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Button {
                    onQueueTap()
                } label: {
                    Text("Queue")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .onTapGesture(perform: onQueueTap)
        }
    }
}

/// The time and progress line are their own small views: the time changes twenty times a second, and only these
/// redraw for it instead of the whole bar (artwork, title, buttons).
private struct MiniPlayerProgressLine: View {
    @Environment(MediaManager.self) private var mediaManager

    var body: some View {
        let progress = mediaManager.duration > 0
            ? min(max(mediaManager.currentTime / mediaManager.duration, 0), 1) : 0
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.2))
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: proxy.size.width * progress)
            }
        }
    }
}

private struct MiniPlayerTimeText: View {
    @Environment(MediaManager.self) private var mediaManager

    var body: some View {
        Text("\(MediaTimeFormatter.format(mediaManager.currentTime)) / \(MediaTimeFormatter.format(mediaManager.duration))")
            .monospacedDigit()
    }
}
