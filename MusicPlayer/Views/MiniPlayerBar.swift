import SwiftUI

struct MiniPlayerBar: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(SleepTimerManager.self) private var sleepTimer
    let onExpand: () -> Void
    var onQueueTap: (() -> Void)? = nil

    private enum DragDirection: Equatable {
        case none
        case horizontal
        case verticalUp
    }

    @GestureState private var isGestureActive = false
    @State private var dragDirection: DragDirection = .none
    @State private var dragOffsetX: CGFloat = 0
    @State private var dragOffsetY: CGFloat = 0
    @State private var isDragging = false
    @State private var barWidth: CGFloat = 0
    @State private var isDismissing = false
    @State private var dismissWorkItem: DispatchWorkItem?

    private func isInTrailingControlsArea(_ startLocation: CGPoint) -> Bool {
        guard barWidth > 0 else { return false }
        let trailingControlsWidth: CGFloat = onQueueTap != nil ? 148 : 104
        return startLocation.x >= (barWidth - trailingControlsWidth)
    }

    private func isIgnoredDragStart(_ startLocation: CGPoint) -> Bool {
        // Leave the leading edge free so NavigationStack interactive back-swipe is never hijacked.
        startLocation.x < 24 || isInTrailingControlsArea(startLocation)
    }

    private func resetDragWithSpring() {
        guard dragOffsetX != 0 || dragOffsetY != 0 || dragDirection != .none || isDragging else { return }
        withAnimation(.interactiveSpring(response: 0.25, dampingFraction: 0.85)) {
            dragOffsetX = 0
            dragOffsetY = 0
            dragDirection = .none
            isDragging = false
        }
    }

    private func cancelPendingDismiss() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        dragDirection = .none
        dragOffsetX = 0
        dragOffsetY = 0
        isDragging = false
        isDismissing = false
    }

    private func dismissMiniPlayer(direction: CGFloat, itemPath: String) {
        guard !isDismissing else { return }
        isDismissing = true
        isDragging = false
        dragDirection = .none
        dragOffsetY = 0
        AppHaptics.light()
        withAnimation(.easeOut(duration: 0.2)) {
            dragOffsetX = direction >= 0 ? 420 : -420
        }
        dismissWorkItem?.cancel()
        let work = DispatchWorkItem {
            guard isDismissing, mediaManager.currentItem?.relativePath == itemPath else {
                dragOffsetX = 0
                dragOffsetY = 0
                isDismissing = false
                return
            }
            mediaManager.stop()
            dragOffsetX = 0
            dragOffsetY = 0
            isDismissing = false
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    var body: some View {
        if let item = mediaManager.currentItem {
            let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
            VStack(spacing: 0) {
                MiniPlayerProgressLine()
                    .frame(height: 3)

                HStack(spacing: 6) {
                    HStack(spacing: 10) {
                        MediaArtworkView(
                            item: item,
                            cornerRadius: 10,
                            iconSize: 18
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
                                    .layoutPriority(0)
                                Text("•")
                                MiniPlayerTimeText(compact: sleepTimer.isActive)
                                    .fixedSize(horizontal: true, vertical: false)
                                if sleepTimer.isActive {
                                    HStack(spacing: 2) {
                                        Text("•")
                                        Image(systemName: "moon.zzz.fill")
                                        Text(sleepTimer.formattedRemaining)
                                            .monospacedDigit()
                                    }
                                    .fixedSize(horizontal: true, vertical: false)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard !isDismissing else { return }
                        onExpand()
                    }

                    HStack(spacing: 2) {
                        Button {
                            mediaManager.togglePlayPause()
                        } label: {
                            Image(systemName: mediaManager.isPlaying ? "pause.fill" : "play.fill")
                                .font(.title3)
                                .frame(width: 42, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(mediaManager.isPlaying ? "Pause" : "Play")

                        Button {
                            mediaManager.playNext()
                        } label: {
                            Image(systemName: "forward.fill")
                                .font(.body)
                                .frame(width: 42, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Next Track")

                        if let onQueueTap {
                            Button {
                                onQueueTap()
                            } label: {
                                ZStack(alignment: .topTrailing) {
                                    Image(systemName: "list.bullet")
                                        .font(.body)
                                        .foregroundStyle(mediaManager.upNextPaths.isEmpty ? Color.primary : Color.accentColor)
                                        .frame(width: 42, height: 44)
                                    if !mediaManager.upNextPaths.isEmpty {
                                        Text("\(min(mediaManager.upNextPaths.count, 99))")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Color.accentColor, in: Capsule())
                                            .offset(x: -2, y: 4)
                                    }
                                }
                                .frame(width: 42, height: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Playing Next Queue")
                        }
                    }
                }
                .padding(.leading, 10)
                .padding(.trailing, 6)
                .padding(.vertical, 8)
            }
            .clipShape(cardShape)
            .background {
                cardShape
                    .fill(.ultraThinMaterial)
                    .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
            }
            .overlay(
                cardShape
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear { barWidth = geo.size.width }
                        .onChange(of: geo.size.width) { _, newWidth in
                            barWidth = newWidth
                        }
                }
            )
            .offset(x: dragOffsetX, y: dragOffsetY)
            .opacity(max(0.15, 1.0 - min(abs(dragOffsetX) / 220.0, 0.85)))
            .contentShape(cardShape)
            .simultaneousGesture(
                DragGesture(minimumDistance: 16, coordinateSpace: .local)
                    .updating($isGestureActive) { _, state, _ in
                        state = true
                    }
                    .onChanged { value in
                        guard !isDismissing else { return }
                        if isIgnoredDragStart(value.startLocation) {
                            if dragDirection != .none {
                                resetDragWithSpring()
                            }
                            return
                        }
                        let dx = value.translation.width
                        let dy = value.translation.height

                        if dragDirection == .none {
                            if abs(dx) > abs(dy) * 1.15 {
                                dragDirection = .horizontal
                            } else if abs(dy) > abs(dx), dy < 0 {
                                dragDirection = .verticalUp
                            }
                        }

                        switch dragDirection {
                        case .horizontal:
                            isDragging = true
                            dragOffsetX = dx
                            dragOffsetY = 0
                        case .verticalUp:
                            isDragging = true
                            dragOffsetX = 0
                            dragOffsetY = max(-28, min(0, dy) * 0.45)
                        case .none:
                            break
                        }
                    }
                    .onEnded { value in
                        let direction = dragDirection
                        guard !isDismissing, !isIgnoredDragStart(value.startLocation) else {
                            resetDragWithSpring()
                            return
                        }
                        let dx = value.translation.width
                        let dy = value.translation.height
                        let predictedX = value.predictedEndTranslation.width
                        let predictedY = value.predictedEndTranslation.height

                        switch direction {
                        case .horizontal:
                            if abs(dx) > 90 || (abs(dx) > 40 && abs(predictedX) > 250) {
                                dragOffsetX = dx
                                dismissMiniPlayer(direction: dx != 0 ? dx : predictedX, itemPath: item.relativePath)
                            } else {
                                resetDragWithSpring()
                            }
                        case .verticalUp:
                            resetDragWithSpring()
                            if dy < -24 || (dy < 0 && predictedY < -40) {
                                AppHaptics.light()
                                onExpand()
                            }
                        case .none:
                            resetDragWithSpring()
                        }
                    }
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .onChange(of: isGestureActive) { _, active in
                if !active && !isDismissing {
                    resetDragWithSpring()
                }
            }
            .onAppear {
                cancelPendingDismiss()
            }
            .onChange(of: item.relativePath) { _, _ in
                cancelPendingDismiss()
            }
        } else if !mediaManager.upNextPaths.isEmpty, let onQueueTap {
            let queued = mediaManager.upNextItems
            if !queued.isEmpty {
                let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
                HStack(spacing: 12) {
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
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onQueueTap)

                    Button {
                        mediaManager.playQueuedItem(at: 0)
                        if mediaManager.currentItem != nil {
                            onExpand()
                        }
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.body)
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.accentColor, in: Circle())
                            .frame(width: 42, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Play First Queued Track")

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
                .padding(.vertical, 8)
                .clipShape(cardShape)
                .background {
                    cardShape
                        .fill(.ultraThinMaterial)
                        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
                }
                .overlay(
                    cardShape
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
        }
    }
}

/// The time and progress line are their own small views: the progress line updates smoothly via GPU scaleEffect
/// while the time readout updates at 1Hz from `currentTimeSecond`.
private struct MiniPlayerProgressLine: View {
    @Environment(MediaManager.self) private var mediaManager

    var body: some View {
        let progress = mediaManager.duration > 0
            ? min(max(mediaManager.currentTime / mediaManager.duration, 0), 1) : 0
        ZStack(alignment: .leading) {
            Rectangle()
                .fill(Color.secondary.opacity(0.2))
            Rectangle()
                .fill(Color.accentColor)
                .scaleEffect(x: CGFloat(progress), y: 1, anchor: .leading)
        }
    }
}

private struct MiniPlayerTimeText: View {
    @Environment(MediaManager.self) private var mediaManager
    var compact: Bool = false

    var body: some View {
        let elapsed = Double(max(0, mediaManager.currentTimeSecond))
        Group {
            if compact || mediaManager.duration <= 0 {
                Text(MediaTimeFormatter.format(elapsed))
            } else {
                Text("\(MediaTimeFormatter.format(elapsed)) / \(MediaTimeFormatter.format(mediaManager.duration))")
            }
        }
        .monospacedDigit()
        .lineLimit(1)
    }
}
