import SwiftUI
import WisimiCore

struct TrackBrowserView: View {
    let work: WorkPresentation
    var onlineWork: WorkDetail?
    let tracks: [TrackNode]
    @Binding var currentPath: [TrackNode]
    @Binding var isPathMenuExpanded: Bool
    let player: WorkAudioPlayer
    var localWorkID: UUID?
    var downloadManagedWorkID: UUID?
    var resolvedOnlineWorkID: Int?
    var resumedProgress: WorkPlaybackProgress?
    var onOpenLocalLibrary: (() -> Void)?
    var onDeleteEntries: (([DownloadEntry]) -> Void)?
    var onRequestAISubtitle: ((TrackNode, AISubtitleTaskMode?) -> Void)?
    var onBatchAISubtitleSelection: (([TrackNode]) -> Void)?
    var batchSubtitleActionTitle: String?
    var onOpenBatchAISubtitle: (() -> Void)?

    @State private var activePreview: TrackPreview?
    @State private var downloads = DownloadStore.shared
    @State private var aiSubtitles = AISubtitleStore.shared
    @State private var isSelecting = false
    @State private var selection: Set<String> = []
    @State private var submissionMessage: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    init(
        work: WorkPresentation,
        onlineWork: WorkDetail? = nil,
        tracks: [TrackNode],
        currentPath: Binding<[TrackNode]>,
        isPathMenuExpanded: Binding<Bool>,
        player: WorkAudioPlayer,
        localWorkID: UUID? = nil,
        downloadManagedWorkID: UUID? = nil,
        resolvedOnlineWorkID: Int? = nil,
        resumedProgress: WorkPlaybackProgress? = nil,
        onOpenLocalLibrary: (() -> Void)? = nil,
        onDeleteEntries: (([DownloadEntry]) -> Void)? = nil,
        onRequestAISubtitle: ((TrackNode, AISubtitleTaskMode?) -> Void)? = nil,
        onBatchAISubtitleSelection: (([TrackNode]) -> Void)? = nil,
        batchSubtitleActionTitle: String? = nil,
        onOpenBatchAISubtitle: (() -> Void)? = nil
    ) {
        self.work = work
        self.onlineWork = onlineWork
        self.tracks = tracks
        self._currentPath = currentPath
        self._isPathMenuExpanded = isPathMenuExpanded
        self.player = player
        self.localWorkID = localWorkID
        self.downloadManagedWorkID = downloadManagedWorkID
        self.resolvedOnlineWorkID = resolvedOnlineWorkID
        self.resumedProgress = resumedProgress
        self.onOpenLocalLibrary = onOpenLocalLibrary
        self.onDeleteEntries = onDeleteEntries
        self.onRequestAISubtitle = onRequestAISubtitle
        self.onBatchAISubtitleSelection = onBatchAISubtitleSelection
        self.batchSubtitleActionTitle = batchSubtitleActionTitle
        self.onOpenBatchAISubtitle = onOpenBatchAISubtitle
    }

    private var support: TrackBrowserSupport {
        TrackBrowserSupport(
            tracks: tracks,
            currentPath: currentPath,
            onlineWork: onlineWork,
            localWorkID: localWorkID,
            downloadManagedWorkID: downloadManagedWorkID,
            hasBatchAISubtitleSelection: onBatchAISubtitleSelection != nil,
            downloads: downloads,
            aiSubtitles: aiSubtitles
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if isSelecting {
                selectionControls
            }
            if let submissionMessage {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text(submissionMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let onOpenLocalLibrary {
                            Button("前往本地", action: onOpenLocalLibrary)
                                .font(.caption.weight(.semibold))
                                .frame(minHeight: 44)
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(submissionMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let onOpenLocalLibrary {
                            Button("前往本地", action: onOpenLocalLibrary)
                                .font(.caption.weight(.semibold))
                                .frame(minHeight: 44)
                        }
                    }
                }
            }
            if onlineWork != nil || downloadManagedWorkID != nil, let message = downloads.message {
                HStack(spacing: 8) {
                    Text(message).font(.caption).foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("关闭") { downloads.message = nil }
                        .font(.caption)
                        .frame(minHeight: 44)
                }
            }

            if isPathMenuExpanded {
                pathStack
            }

            if support.currentItems.isEmpty {
                Text("暂无文件")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                trackRows
            }
        }
        .sheet(item: $activePreview) { preview in
            switch preview {
            case .image(_, let title, let url):
                ImagePreviewSheet(title: title, url: url)
            case .text(_, let title, let url):
                TextReaderSheet(title: title, url: url)
            }
        }
    }

    private var trackRows: some View {
        LazyVStack(spacing: 8) {
            ForEach(support.itemRows) { item in
                let localEntry = downloadManagedWorkID != nil ? support.downloadEntry(for: item.node) : nil
                let transferAction = localEntry.flatMap { TrackTransferAction(entry: $0, downloads: downloads) }
                let matchedSubtitles = support.currentItems.matchingSubtitles(for: item.node)
                let aiRecord = localWorkID.flatMap { aiSubtitles.record(localWorkID: $0, track: item.node) }
                let hasAISubtitle = matchedSubtitles.preferredAI != nil || aiRecord != nil
                let aiJob = localWorkID.flatMap { aiSubtitles.activeJob(localWorkID: $0, track: item.node) }
                let resumeTimestampText: String? = {
                    guard let resumedProgress,
                          item.node.isPlayable,
                          item.node.id == resumedProgress.trackID || item.node.title == resumedProgress.trackTitle else {
                        return nil
                    }
                    return resumedProgress.formattedPosition
                }()
                let row = TrackBrowserNode(
                    item: item,
                    status: support.rowStatus(for: item.node),
                    subtitleBadge: support.subtitleBadge(for: item.node),
                    resumeTimestampText: resumeTimestampText,
                    localEntry: localEntry,
                    localWorkID: localWorkID,
                    hasAISubtitle: hasAISubtitle,
                    aiJob: aiJob,
                    downloads: downloads,
                    aiSubtitles: aiSubtitles,
                    onDeleteEntries: onDeleteEntries,
                    onRequestAISubtitle: onRequestAISubtitle,
                    onDeleteAISubtitle: deleteAISubtitle,
                    onEnqueueNext: { node in
                        player.enqueueNext(
                            nodes: [node],
                            siblings: support.currentItems,
                            work: work,
                            onlineWorkID: onlineWork?.id ?? resolvedOnlineWorkID
                        )
                    },
                    onAppendToQueue: { node in
                        player.appendToQueue(
                            nodes: [node],
                            siblings: support.currentItems,
                            work: work,
                            onlineWorkID: onlineWork?.id ?? resolvedOnlineWorkID
                        )
                    },
                    openFolder: openFolder,
                    previewItem: { previewItem in
                        if isSelecting {
                            var updatedSelection = selection
                            support.toggleSelection([previewItem.node], selection: &updatedSelection)
                            selection = updatedSelection
                        } else {
                            activePreview = support.preview(for: previewItem, localEntry: localEntry)
                        }
                    }
                ) { node in
                    if isSelecting {
                        var updatedSelection = selection
                        support.toggleSelection([node], selection: &updatedSelection)
                        selection = updatedSelection
                    } else {
                        player.play(
                            queue: support.playableItems,
                            start: node,
                            siblings: support.currentItems,
                            work: work,
                            onlineWorkID: onlineWork?.id ?? resolvedOnlineWorkID
                        )
                    }
                }

                if isSelecting {
                    HStack(spacing: 8) {
                        selectionIndicator(for: item.node)
                        row
                            .background(.background.opacity(0.65), in: .rect(cornerRadius: 12))
                    }
                } else if let localEntry, let transferAction {
                    Group {
                        if typeSize.isAccessibilitySize {
                            VStack(alignment: .leading, spacing: 4) {
                                row
                                localTransferButton(transferAction, title: localEntry.track.title)
                            }
                        } else {
                            HStack(spacing: 0) {
                                row
                                localTransferButton(transferAction, title: localEntry.track.title)
                                    .padding(.trailing, 4)
                            }
                        }
                    }
                    .background(.background.opacity(0.65), in: .rect(cornerRadius: 12))
                } else {
                    row
                        .background(.background.opacity(0.65), in: .rect(cornerRadius: 12))
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Button {
                isPathMenuExpanded.toggle()
            } label: {
                Label(support.currentTitle, systemImage: "folder")
                    .font(.headline)
                    .lineLimit(2)
            }
            .buttonStyle(PressFeedbackButtonStyle())
            .copyContextMenu(support.currentTitle, label: "文件夹名称")

            Image(systemName: isPathMenuExpanded ? "chevron.up" : "chevron.down")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Spacer()

            if !isSelecting, let batchSubtitleActionTitle, let onOpenBatchAISubtitle {
                Button(batchSubtitleActionTitle, systemImage: "captions.bubble", action: onOpenBatchAISubtitle)
                    .font(.subheadline)
                    .labelStyle(.titleAndIcon)
                    .frame(minHeight: 44)
            }

            if onlineWork != nil || (downloadManagedWorkID != nil && onDeleteEntries != nil) || (localWorkID != nil && onBatchAISubtitleSelection != nil) {
                Button(isSelecting ? "完成" : "选择") {
                    isSelecting.toggle()
                    if !isSelecting { selection.removeAll() }
                    submissionMessage = nil
                }
                .font(.subheadline)
                .frame(minHeight: 44)
                .disabled(!isSelecting && support.selectableFiles(in: tracks).isEmpty)
            }
        }
    }

    @ViewBuilder
    private func selectionIndicator(for node: TrackNode) -> some View {
        let ids = support.keys(for: [node])
        let allAlreadyDownloaded = onlineWork != nil && ids.isEmpty && !([node].downloadableFiles.isEmpty)
        if allAlreadyDownloaded {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.green)
                .frame(width: 44, height: 44)
                .accessibilityLabel("选择 \(node.title)")
                .accessibilityValue("已下载")
        } else if ids.isEmpty {
            Color.clear
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
        } else {
            Button {
                var updatedSelection = selection
                support.toggleSelection([node], selection: &updatedSelection)
                selection = updatedSelection
            } label: {
                Image(systemName: !ids.isEmpty && ids.isSubset(of: selection) ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(PressFeedbackButtonStyle())
            .disabled(ids.isEmpty)
            .accessibilityLabel("选择 \(node.title)")
            .accessibilityValue(ids.isSubset(of: selection) ? "已选中" : "未选中")
        }
    }

    private func localTransferButton(_ transferAction: TrackTransferAction, title: String) -> some View {
        Button(action: transferAction.perform) {
            Label(transferAction.shortTitle, systemImage: transferAction.symbol)
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.borderless)
        .disabled(!downloads.isReady)
        .accessibilityLabel("\(transferAction.shortTitle)：\(title)")
    }

    private var selectionControls: some View {
        let folderKeys = support.keys(for: support.currentItems)
        let selectedFiles = support.selectedFiles(selection: selection)
        let selectedEntries = support.selectedEntries(selection: selection)
        let selectedPlayableTracks = support.selectedPlayableTracks(selection: selection)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(!folderKeys.isEmpty && folderKeys.isSubset(of: selection) ? "取消当前文件夹全选" : "全选当前文件夹") {
                    var updatedSelection = selection
                    support.toggleSelection(support.currentItems, selection: &updatedSelection)
                    selection = updatedSelection
                }
                .disabled(folderKeys.isEmpty)
                Spacer()
                Button("清空") { selection.removeAll() }.disabled(selection.isEmpty)
            }
            .font(.subheadline)

            if onlineWork != nil {
                Text("已选 \(selectedFiles.count) 个文件 · \(ByteCountFormatter.string(fromByteCount: selectedFiles.reduce(0) { $0 + Int64($1.size ?? 0) }, countStyle: .file))\(selectedFiles.contains { $0.size == nil } ? "（部分大小未知）" : "")")
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    guard let onlineWork else { return }
                    let files = DownloadSelection.includingSubtitles(selectedFiles, in: tracks, workID: onlineWork.id)
                    if downloads.enqueue(files, work: onlineWork, tracks: tracks) {
                        submissionMessage = "已加入下载，匹配字幕会一并缓存。可在「本地」中查看进度。"
                        selection.removeAll()
                        isSelecting = false
                    }
                } label: {
                    Label("下载所选文件", systemImage: "arrow.down.to.line")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selection.isEmpty || !downloads.isReady)
            } else if downloadManagedWorkID != nil {
                Text("已选 \(selectedEntries.count) 个文件 · \(ByteCountFormatter.string(fromByteCount: selectedEntries.reduce(0) { $0 + max($1.received, 0) }, countStyle: .file))")
                    .font(.caption).foregroundStyle(.secondary)
                if let onBatchAISubtitleSelection, !selectedPlayableTracks.isEmpty {
                    Button {
                        selection.removeAll()
                        isSelecting = false
                        onBatchAISubtitleSelection(selectedPlayableTracks)
                    } label: {
                        Label("AI 字幕（\(selectedPlayableTracks.count) 轨）", systemImage: "captions.bubble")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button(role: .destructive) {
                    onDeleteEntries?(selectedEntries)
                    selection.removeAll()
                    isSelecting = false
                } label: {
                    Label("删除所选文件", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(selectedEntries.isEmpty || !downloads.isReady)
            } else {
                Text("已选 \(selectedPlayableTracks.count) 条音轨")
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    selection.removeAll()
                    isSelecting = false
                    onBatchAISubtitleSelection?(selectedPlayableTracks)
                } label: {
                    Label("AI 字幕（\(selectedPlayableTracks.count) 轨）", systemImage: "captions.bubble")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedPlayableTracks.isEmpty)
            }
        }
    }

    private var pathStack: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(support.visiblePath) { item in
                Button {
                    jump(to: item.depth)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "folder")
                            .foregroundStyle(.secondary)
                        Text(item.title)
                            .lineLimit(2)
                        Spacer()
                    }
                    .font(.subheadline)
                    .padding(.leading, CGFloat(item.depth * 14))
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(PressFeedbackButtonStyle())
                .copyContextMenu(item.title, label: "文件夹名称")
            }
        }
        .padding(10)
        .background(.background.opacity(0.45), in: .rect(cornerRadius: 12))
    }

    private func jump(to depth: Int) {
        currentPath = Array(currentPath.prefix(depth))
        isPathMenuExpanded = false
    }

    private func openFolder(_ node: TrackNode) {
        currentPath.append(node)
        isPathMenuExpanded = false
    }

    private func deleteAISubtitle(localWorkID: UUID, node: TrackNode) {
        Task {
            do {
                try await aiSubtitles.deleteSubtitle(localWorkID: localWorkID, track: node)
            } catch {
                submissionMessage = error.userFacingMessage
            }
        }
    }
}
