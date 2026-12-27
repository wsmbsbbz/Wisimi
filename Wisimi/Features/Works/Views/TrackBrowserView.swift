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
    var batchSubtitleActionTitle: String?
    var onOpenBatchAISubtitle: (() -> Void)?

    @State private var activePreview: TrackPreview?
    @State private var downloads = DownloadStore.shared
    @State private var aiSubtitles = AISubtitleStore.shared
    @State private var isSelecting = false
    @State private var selection: Set<String> = []
    @State private var submissionMessage: String?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    private var support: TrackBrowserSupport {
        TrackBrowserSupport(
            tracks: tracks,
            currentPath: currentPath,
            onlineWork: onlineWork,
            localWorkID: localWorkID,
            downloadManagedWorkID: downloadManagedWorkID,
            downloads: downloads,
            aiSubtitles: aiSubtitles
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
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
        let rows = support.itemRows
        let dividerLeadingInset: CGFloat = isSelecting ? 96 : 44

        return LazyVStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                if index > 0 {
                    Rectangle()
                        .fill(DetailBannerStyle.hairlineColor)
                        .frame(height: 0.5)
                        .padding(.leading, dividerLeadingInset)
                }
                trackRowView(for: item)
            }
        }
    }

    @ViewBuilder
    private func trackRowView(for item: TrackDisplayItem) -> some View {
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
            }
        } else if let localEntry, let transferAction {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    row
                    localTransferButton(transferAction, title: localEntry.track.title)
                }
            } else {
                HStack(alignment: .center, spacing: 8) {
                    row
                    localTransferButton(transferAction, title: localEntry.track.title)
                }
            }
        } else {
            row
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 6) {
            Button {
                isPathMenuExpanded.toggle()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Label(support.currentTitle, systemImage: "folder")
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    Text("\(support.currentItems.count)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .fixedSize()

                    Image(systemName: isPathMenuExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(PressFeedbackButtonStyle())
            .copyContextMenu(support.currentTitle, label: "文件夹名称")

            Spacer(minLength: 8)

            if !isSelecting, let batchSubtitleActionTitle, let onOpenBatchAISubtitle {
                Button(batchSubtitleActionTitle, systemImage: "captions.bubble", action: onOpenBatchAISubtitle)
                    .font(.subheadline)
                    .labelStyle(.titleAndIcon)
                    .frame(minHeight: 44)
            }

            if onlineWork != nil || (downloadManagedWorkID != nil && onDeleteEntries != nil) {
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
        let foreground: Color = switch transferAction.kind {
        case .pause, .resume:
            .primary
        case .retry:
            if colorScheme == .dark {
                Color.orange.opacity(0.9)
            } else {
                Color.orange.mix(with: .brown, by: 0.22)
            }
        }

        return Button(action: transferAction.perform) {
            Label(transferAction.shortTitle, systemImage: transferAction.symbol)
                .labelStyle(.iconOnly)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(foreground)
                .frame(
                    minWidth: 36,
                    minHeight: 44,
                    alignment: typeSize.isAccessibilitySize ? .leading : .trailing
                )
                .contentShape(.rect)
        }
        .buttonStyle(PressFeedbackButtonStyle())
        .disabled(!downloads.isReady)
        .opacity(downloads.isReady ? 1 : 0.45)
        .accessibilityLabel("\(transferAction.shortTitle)：\(title)")
    }

    private var selectionControls: some View {
        let folderKeys = support.keys(for: support.currentItems)
        let selectedFiles = support.selectedFiles(selection: selection)
        let selectedEntries = support.selectedEntries(selection: selection)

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
                Text("已选 \(selectedFiles.count) 个文件 · \(selectedFiles.reduce(Int64(0)) { $0 + Int64($1.size ?? 0) }.formattedFileSize)\(selectedFiles.contains { $0.size == nil } ? "（部分大小未知）" : "")")
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    guard let onlineWork, !selectedFiles.isEmpty else { return }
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
                .disabled(selectedFiles.isEmpty || !downloads.isReady)
            } else if downloadManagedWorkID != nil {
                Text("已选 \(selectedEntries.count) 个文件 · \(selectedEntries.reduce(Int64(0)) { $0 + max($1.received, 0) }.formattedFileSize)")
                    .font(.caption).foregroundStyle(.secondary)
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
                            .foregroundStyle(.primary)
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
        .background(
            DetailBannerStyle.flatStripBackground(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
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
