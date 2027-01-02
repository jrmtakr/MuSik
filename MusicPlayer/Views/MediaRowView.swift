import SwiftUI

struct MediaRowView: View {
    @Environment(MediaManager.self) private var mediaManager

    let item: MediaItem
    let onPlay: () -> Void
    let onQuickLook: () -> Void
    let onRename: () -> Void
    var onEditInfo: (() -> Void)? = nil
    var onMove: (() -> Void)? = nil
    var onRemoveFromPlaylist: (() -> Void)? = nil
    var showMenu: Bool = true

    @State private var songIDService = SongIdentificationService.shared

    private var isCurrent: Bool {
        mediaManager.currentItem?.relativePath == item.relativePath
    }

    private var isConvertingThis: Bool {
        mediaManager.convertingItemID == item.id
    }

    private var isPendingAIAnalysis: Bool {
        songIDService.isBlockedPendingAI(item)
    }

    private var isFavorite: Bool {
        mediaManager.isFavorite(item)
    }

    var body: some View {
        HStack(spacing: 14) {
            Button {
                if isPendingAIAnalysis {
                    songIDService.prioritize(item)
                }
                onPlay()
            } label: {
                HStack(spacing: 14) {
                    ZStack {
                        MediaArtworkView(
                            item: item,
                            image: nil,
                            cornerRadius: 10,
                            iconSize: 20
                        )
                        .frame(width: 54, height: 54)

                        if isPendingAIAnalysis {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(.black.opacity(0.55))
                                .frame(width: 54, height: 54)
                            VStack(spacing: 3) {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                                Text("SYNC")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.9))
                            }
                        } else if isCurrent {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(.black.opacity(0.42))
                                .frame(width: 54, height: 54)
                            Image(systemName: mediaManager.isPlaying ? "waveform" : "pause.fill")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.white)
                                .symbolEffect(.variableColor.iterative, isActive: mediaManager.isPlaying)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Text(item.displayTitle)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                                .lineLimit(1)

                            if let tags = item.releaseTags, !tags.isEmpty {
                                ForEach(tags, id: \.self) { tag in
                                    Text(tag)
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.secondary.opacity(0.14)))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }

                            if isFavorite {
                                Image(systemName: "heart.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.pink)
                            }
                        }

                        HStack(spacing: 4) {
                            Text(item.displayArtist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if mediaManager.isArtistVerified(for: item) {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            }
                        }

                        if let uploader = item.uploaderName, !uploader.isEmpty {
                            Text(uploader)
                                .font(.caption2)
                                .foregroundStyle(.secondary.opacity(0.85))
                                .lineLimit(1)
                        }

                        HStack(spacing: 6) {
                            Text(item.isHLS ? "HLS" : item.fileExtension.uppercased())
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill(item.isVideo ? Color.purple.opacity(0.16) : Color.accentColor.opacity(0.16))
                                )
                                .foregroundStyle(item.isVideo ? .purple : Color.accentColor)

                            if let durationText = item.formattedDuration {
                                Text(durationText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }

                            Text("• \(item.formattedFileSize)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if isPendingAIAnalysis {
                            let stepLabel = songIDService.analysisStatusText(for: item) ?? "Analyzing whole song..."
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Image(systemName: "waveform.and.magnifyingglass")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.purple)
                                    Text(stepLabel)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.purple)
                                        .lineLimit(1)
                                }
                                if let prog = songIDService.analysisProgress(for: item), prog > 0.01 {
                                    ProgressView(value: prog)
                                        .progressViewStyle(.linear)
                                        .tint(.purple)
                                }
                            }
                            .padding(.top, 2)
                        } else if isConvertingThis {
                            HStack(spacing: 8) {
                                ProgressView(value: mediaManager.conversionProgress)
                                    .progressViewStyle(.linear)
                                Text("\(Int(mediaManager.conversionProgress * 100))%")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.top, 2)
                        }
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showMenu {
                LocalSongMenuButton(
                    item: item,
                    onPlay: onPlay,
                    onQuickLook: onQuickLook,
                    onRename: onRename,
                    onEditInfo: onEditInfo,
                    onMove: onMove,
                    onRemoveFromPlaylist: onRemoveFromPlaylist
                )
            }
        }
        .padding(.vertical, 4)
    }
}

struct LocalFileRowView: View {
    @Environment(SongMenuRouter.self) private var router: SongMenuRouter?

    let file: LocalFile
    let onPreview: () -> Void
    let onRename: () -> Void
    var onMove: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var showMenu: Bool = true

    var body: some View {
        HStack(spacing: 14) {
            Button(action: onPreview) {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.teal.opacity(0.16))
                            .frame(width: 54, height: 54)
                        Image(systemName: file.systemImage)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.teal)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(file.name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        HStack(spacing: 6) {
                            Text(file.fileExtension.isEmpty ? "FILE" : file.fileExtension.uppercased())
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.teal.opacity(0.16)))
                                .foregroundStyle(.teal)

                            Text("• \(file.formattedFileSize)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showMenu {
                Menu {
                    Button {
                        onPreview()
                    } label: {
                        Label("Quick Look", systemImage: "eye")
                    }

                    if let onMove {
                        Button(action: onMove) {
                            Label("Move to Folder", systemImage: "folder")
                        }
                    }

                    Button {
                        onRename()
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }

                    ShareLink(item: file.fileURL) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }

                    Divider()

                    Button(role: .destructive) {
                        if let onDelete {
                            onDelete()
                        } else {
                            router?.deleteFileTarget = file
                        }
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
            }
        }
        .padding(.vertical, 4)
    }
}
