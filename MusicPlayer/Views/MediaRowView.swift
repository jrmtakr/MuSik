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

    @State private var songIDService = SongIdentificationService.shared
    @State private var showVerifyArtistSheet = false
    @State private var showDeleteConfirmation = false
    @State private var collabSendTarget: CollabSongNoteTarget?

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
                            image: mediaManager.thumbnails[item.relativePath],
                            cornerRadius: 10,
                            iconSize: 20
                        )
                        .frame(width: 54, height: 54)
                        .onAppear {
                            mediaManager.ensureThumbnailLoaded(for: item)
                        }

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

            Menu {
                Button {
                    if isCurrent && mediaManager.isPlaying {
                        mediaManager.pause()
                    } else {
                        if isPendingAIAnalysis {
                            songIDService.prioritize(item)
                        }
                        onPlay()
                    }
                } label: {
                    Label(isCurrent && mediaManager.isPlaying ? "Pause" : "Play",
                          systemImage: isCurrent && mediaManager.isPlaying ? "pause.fill" : "play.fill")
                }

                Button {
                    mediaManager.addToNextPlay(item)
                } label: {
                    Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                }

                Button {
                    mediaManager.addToQueue(item)
                } label: {
                    Label("Add to Queue", systemImage: "text.append")
                }

                Button {
                    mediaManager.toggleFavorite(item)
                } label: {
                    Label(isFavorite ? "Remove Favorite" : "Favorite",
                          systemImage: isFavorite ? "heart.slash" : "heart")
                }

                Menu {
                    Button {
                        mediaManager.newPlaylistTargetItem = item
                    } label: {
                        Label("New Playlist...", systemImage: "plus")
                    }

                    if !mediaManager.playlists.isEmpty {
                        Divider()
                        ForEach(mediaManager.playlists) { playlist in
                            let isInPlaylist = mediaManager.playlistContains(item, in: playlist)
                            Button {
                                if isInPlaylist {
                                    mediaManager.remove(item, from: playlist)
                                } else {
                                    mediaManager.add(item, to: playlist)
                                }
                            } label: {
                                Label(
                                    playlist.name,
                                    systemImage: isInPlaylist ? "checkmark" : "plus"
                                )
                            }
                        }
                    }

                    if !GroupPlaylistService.shared.groups.isEmpty {
                        Divider()
                        ForEach(GroupPlaylistService.shared.groups) { group in
                            Button {
                                collabSendTarget = CollabSongNoteTarget(
                                    groupID: group.id,
                                    songTitle: item.displayTitle,
                                    songArtist: item.artist ?? "",
                                    localItem: item,
                                    youtubeVideoID: mediaManager.sourceVideoID(for: item),
                                    durationSeconds: item.durationSeconds
                                )
                            } label: {
                                Label("Send to Group: \(group.name)", systemImage: "person.2.wave.2")
                            }
                        }
                    }

                    let activeParties = PartyQueueService.shared.parties.filter { $0.isEnded != true }
                    if !activeParties.isEmpty {
                        Divider()
                        ForEach(activeParties) { party in
                            Button {
                                PartyQueueService.shared.queueLocalItem(item, to: party.id)
                            } label: {
                                Label("Queue in Party: \(party.name)", systemImage: "radio")
                            }
                        }
                    }
                } label: {
                    Label("Add to Playlist", systemImage: "text.badge.plus")
                }

                Divider()

                if let onEditInfo {
                    Button(action: onEditInfo) {
                        Label("Edit Info & Cover", systemImage: "music.note.list")
                    }
                }

                if !item.relativePath.hasPrefix("__remote__/") {
                    Button {
                        showVerifyArtistSheet = true
                    } label: {
                        Label("Verify Artist (Wrapped)", systemImage: "checkmark.seal")
                    }
                }

                if let onMove {
                    Button(action: onMove) {
                        Label("Move to Folder", systemImage: "folder")
                    }
                }

                if !item.isHLS && item.isVideo {
                    Button {
                        Task {
                            await mediaManager.extractAudioToM4A(item: item)
                        }
                    } label: {
                        Label("Extract Audio (.m4a)", systemImage: "music.note")
                    }
                    .disabled(mediaManager.convertingItemID != nil)

                    if item.fileExtension.lowercased() != "mp4" {
                        Button {
                            Task {
                                await mediaManager.convertToMP4(item: item)
                            }
                        } label: {
                            Label("Convert to MP4", systemImage: "film.stack")
                        }
                        .disabled(mediaManager.convertingItemID != nil)
                    }
                }

                if !item.isHLS {
                    Button {
                        if mediaManager.isPlaying {
                            mediaManager.pause()
                        }
                        onQuickLook()
                    } label: {
                        Label("Quick Look", systemImage: "eye")
                    }
                }

                Button {
                    onRename()
                } label: {
                    Label("Rename", systemImage: "pencil")
                }

                if !item.isHLS {
                    ShareLink(item: item.fileURL) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }

                Divider()

                if let onRemoveFromPlaylist {
                    Button(role: .destructive) {
                        onRemoveFromPlaylist()
                    } label: {
                        Label("Remove from Playlist", systemImage: "minus.circle")
                    }
                }

                Button(role: .destructive) {
                    showDeleteConfirmation = true
                } label: {
                    Label(onRemoveFromPlaylist != nil ? "Delete from Device" : "Delete", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
        }
        .padding(.vertical, 4)
        .confirmationDialog(
            "Delete \"\(item.displayTitle)\" from device?",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete Permanently", role: .destructive) {
                mediaManager.delete(item)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the file from your library and all playlists.")
        }
        .sheet(isPresented: $showVerifyArtistSheet) {
            VerifyTrackArtistSheet(item: item)
        }
        .sheet(item: $collabSendTarget) { target in
            CollabSongNoteComposerSheet(target: target)
        }
    }
}

struct LocalFileRowView: View {
    @Environment(MediaManager.self) private var mediaManager

    let file: LocalFile
    let onPreview: () -> Void
    let onRename: () -> Void
    var onMove: (() -> Void)? = nil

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
                    mediaManager.deleteOtherFile(file)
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
        .padding(.vertical, 4)
    }
}
