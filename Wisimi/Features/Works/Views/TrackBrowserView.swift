import SwiftUI
import UIKit

struct TrackBrowserView: View {
    let work: WorkPresentation
    var onlineWork: WorkDetail? = nil
    let tracks: [TrackNode]
    @Binding var currentPath: [TrackNode]
    @Binding var isPathMenuExpanded: Bool
    let player: WorkAudioPlayer
    var localWorkID: UUID? = nil
    var downloadManagedWorkID: UUID? = nil
    var onOpenLocalLibrary: (() -> Void)? = nil
    var onDeleteEntries: (([DownloadEntry]) -> Void)? = nil
    var onRequestAISubtitle: ((TrackNode, AISubtitleTaskMode?) -> Void)? = nil
    var onBatchAISubtitleSelection: (([TrackNode]) -> Void)? = nil
    var batchSubtitleActionTitle: String? = nil
    var onOpenBatchAISubtitle: (() -> Void)? = nil
    @State private var activePreview: TrackPreview?
    @State private var downloads = DownloadStore.shared
    @State private var aiSubtitles = AISubtitleStore.shared
    @State private var isSelecting = false
    @State private var selection: Set<String> = []
    @State private var submissionMessage: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    private func isAlreadyDownloaded(_ node: TrackNode) -> Bool {
        guard let onlineWork else { return false }
        return downloads.localURL(for: node, workID: onlineWork.id) != nil
    }

    private func collectPlayableTracks(in nodes: [TrackNode]) -> [TrackNode] {
        nodes.flatMap { node in
            node.isFolder
                ? collectPlayableTracks(in: node.children ?? [])
                : (node.isPlayable && node.playbackURL != nil ? [node] : [])
        }
    }

    private func selectableFiles(in nodes: [TrackNode]) -> [TrackNode] {
        if onlineWork != nil {
            return nodes.downloadableFiles.filter { !isAlreadyDownloaded($0) }
        }
        if downloadManagedWorkID != nil {
            return nodes.downloadableFiles.filter { downloadEntry(for: $0) != nil }
        }
        if localWorkID != nil && onBatchAISubtitleSelection != nil {
            return collectPlayableTracks(in: nodes)
        }
        return []
    }

    private var selectedFiles: [TrackNode] {
        guard let onlineWork else { return [] }
        return selectableFiles(in: tracks).filter { selection.contains(DownloadStore.key(for: $0, workID: onlineWork.id)) }
    }

    private var selectedEntries: [DownloadEntry] {
        guard downloadManagedWorkID != nil else { return [] }
        return selectableFiles(in: tracks).compactMap { downloadEntry(for: $0) }.filter { selection.contains($0.id.uuidString) }
    }

    private var selectedPlayableTracks: [TrackNode] {
        if downloadManagedWorkID != nil {
            return selectedEntries.map(\.track).filter { $0.isPlayable && $0.playbackURL != nil }
        }
        if localWorkID != nil {
            return collectPlayableTracks(in: tracks).filter { selection.contains($0.id) }
        }
        return []
    }

    private func keys(for nodes: [TrackNode]) -> Set<String> {
        if let onlineWork {
            return Set(selectableFiles(in: nodes).map { DownloadStore.key(for: $0, workID: onlineWork.id) })
        }
        if downloadManagedWorkID != nil {
            return Set(selectableFiles(in: nodes).compactMap { downloadEntry(for: $0)?.id.uuidString })
        }
        if localWorkID != nil && onBatchAISubtitleSelection != nil {
            return Set(collectPlayableTracks(in: nodes).map(\.id))
        }
        return []
    }

    private func toggleSelection(_ nodes: [TrackNode]) {
        let ids = keys(for: nodes)
        guard !ids.isEmpty else { return }
        if ids.isSubset(of: selection) { selection.subtract(ids) } else { selection.formUnion(ids) }
    }

    private func downloadEntry(for node: TrackNode) -> DownloadEntry? {
        if let onlineWork {
            return downloads.entry(for: node, workID: onlineWork.id)
        }
        if let downloadManagedWorkID, !node.isFolder {
            return downloads.entry(for: node, localWorkID: downloadManagedWorkID)
        }
        return nil
    }

    private func rowStatus(for node: TrackNode) -> TrackDownloadStatus? {
        if let entry = downloadEntry(for: node) {
            let isMissing = entry.state == .completed && downloads.localURL(for: entry) == nil
            let isLocalDetail = downloadManagedWorkID != nil
            switch entry.state {
            case .completed:
                if isMissing {
                    return TrackDownloadStatus(
                        title: "文件缺失",
                        symbol: "exclamationmark.circle",
                        tone: .failed,
                        errorMessage: isLocalDetail ? "本地文件已丢失，请重新下载" : nil
                    )
                }
                if !isLocalDetail {
                    return TrackDownloadStatus(title: "已下载", symbol: "checkmark.circle.fill", tone: .completed)
                }
            case .downloading:
                let title = entry.progress.map { "下载中 \(Int(($0 * 100).rounded()))%" } ?? entry.displayStatus
                return TrackDownloadStatus(
                    title: title,
                    symbol: entry.state.symbol,
                    tone: .active,
                    progress: isLocalDetail ? entry.progress : nil,
                    sizeText: isLocalDetail ? entry.sizeText : nil
                )
            case .paused:
                return TrackDownloadStatus(
                    title: "已暂停",
                    symbol: entry.state.symbol,
                    tone: .neutral,
                    sizeText: isLocalDetail ? entry.sizeText : nil
                )
            case .failed:
                return TrackDownloadStatus(
                    title: "失败",
                    symbol: entry.state.symbol,
                    tone: .failed,
                    errorMessage: isLocalDetail ? entry.error : nil,
                    sizeText: isLocalDetail ? entry.sizeText : nil
                )
            }
        }

        guard let localWorkID, node.isPlayable,
              let job = aiSubtitles.activeJob(localWorkID: localWorkID, track: node) else {
            return nil
        }
        switch job.status {
        case .queued:
            return TrackDownloadStatus(title: "字幕排队中", symbol: "captions.bubble", tone: .neutral)
        case .preparing, .transcribing, .translating:
            return TrackDownloadStatus(
                title: job.statusLine,
                symbol: "captions.bubble",
                tone: .active,
                progress: job.progress
            )
        case .paused:
            return TrackDownloadStatus(
                title: "字幕已暂停",
                symbol: "pause.circle",
                tone: .neutral,
                errorMessage: job.errorMessage
            )
        case .failed:
            return TrackDownloadStatus(
                title: "字幕失败",
                symbol: "exclamationmark.circle",
                tone: .failed,
                errorMessage: job.errorMessage
            )
        case .completed:
            return nil
        }
    }

    private func subtitleBadge(for node: TrackNode) -> String? {
        guard let localWorkID, node.isPlayable else { return nil }
        if let record = aiSubtitles.record(localWorkID: localWorkID, track: node) {
            return record.badgeText
        }
        if currentItems.matchingSubtitle(for: node) != nil {
            return "原配字幕"
        }
        return nil
    }


    private var isSingleRootFolder: Bool {
        tracks.count == 1 && tracks[0].isFolder
    }

    private var currentTitle: String {
        currentPath.last?.title ?? "/"
    }

    private var currentItems: [TrackNode] {
        currentPath.last?.children ?? tracks
    }

    private var playableItems: [TrackNode] {
        currentItems.playableTracks
    }

    private var visiblePath: [TrackPathItem] {
        var items: [TrackPathItem] = []
        if !isSingleRootFolder {
            items.append(TrackPathItem(id: "root", title: "/", depth: 0))
        }

        for (index, node) in currentPath.enumerated() {
            items.append(TrackPathItem(id: pathID(through: index), title: node.title, depth: index + 1))
        }
        return items
    }

    private var itemRows: [TrackDisplayItem] {
        currentItems.enumerated().map { index, node in
            TrackDisplayItem(id: "\(currentPathID)/\(index)-\(node.id)", node: node)
        }
    }

    private var currentPathID: String {
        guard !currentPath.isEmpty else { return "root" }
        return currentPath.enumerated().map { "\($0.offset)-\($0.element.id)" }.joined(separator: "/")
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
            if (onlineWork != nil || downloadManagedWorkID != nil), let message = downloads.message {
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

            if currentItems.isEmpty {
                Text("暂无文件")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(itemRows) { item in
                        let localEntry = downloadManagedWorkID != nil ? downloadEntry(for: item.node) : nil
                        let transferAction = localEntry.flatMap { TrackTransferAction(entry: $0, downloads: downloads) }
                        let hasOriginalSub = currentItems.matchingSubtitle(for: item.node) != nil
                        let aiRecord = localWorkID.flatMap { aiSubtitles.record(localWorkID: $0, track: item.node) }
                        let aiJob = localWorkID.flatMap { aiSubtitles.activeJob(localWorkID: $0, track: item.node) }
                        let row = TrackBrowserNode(
                            item: item,
                            status: rowStatus(for: item.node),
                            subtitleBadge: subtitleBadge(for: item.node),
                            localEntry: localEntry,
                            localWorkID: localWorkID,
                            hasOriginalSubtitle: hasOriginalSub,
                            aiRecord: aiRecord,
                            aiJob: aiJob,
                            downloads: downloads,
                            aiSubtitles: aiSubtitles,
                            onDeleteEntries: onDeleteEntries,
                            onRequestAISubtitle: onRequestAISubtitle,
                            openFolder: openFolder,
                            previewItem: { item in
                                if isSelecting { toggleSelection([item.node]) }
                                else { previewItem(item, localEntry: localEntry) }
                            }
                        ) { node in
                            if isSelecting {
                                toggleSelection([node])
                            } else {
                                player.play(queue: playableItems, start: node, siblings: currentItems, work: work)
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

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Button {
                isPathMenuExpanded.toggle()
            } label: {
                Label(currentTitle, systemImage: "folder")
                    .font(.headline)
                    .lineLimit(2)
            }
            .buttonStyle(PressFeedbackButtonStyle())
            .copyContextMenu(currentTitle, label: "文件夹名称")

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
                .disabled(!isSelecting && selectableFiles(in: tracks).isEmpty)
            }
        }
    }

    @ViewBuilder
    private func selectionIndicator(for node: TrackNode) -> some View {
        let ids = keys(for: [node])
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
                toggleSelection([node])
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
        let folderKeys = keys(for: currentItems)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(!folderKeys.isEmpty && folderKeys.isSubset(of: selection) ? "取消当前文件夹全选" : "全选当前文件夹") {
                    toggleSelection(currentItems)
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
                        let tracks = selectedPlayableTracks
                        selection.removeAll()
                        isSelecting = false
                        onBatchAISubtitleSelection(tracks)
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
                    let tracks = selectedPlayableTracks
                    selection.removeAll()
                    isSelecting = false
                    onBatchAISubtitleSelection?(tracks)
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
            ForEach(visiblePath) { item in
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

    private func previewItem(_ item: TrackDisplayItem, localEntry: DownloadEntry?) {
        let localURL = localEntry.flatMap { downloads.localURL(for: $0) }
            ?? onlineWork.flatMap { downloads.localURL(for: item.node, workID: $0.id) }
        if item.node.isImage, let url = localURL ?? item.node.imagePreviewURL {
            activePreview = .image(id: item.id, title: item.node.title, url: url)
        } else if item.node.isReadableText, let url = localURL ?? item.node.textPreviewURL {
            activePreview = .text(id: item.id, title: item.node.title, url: url)
        }
    }

    private func pathID(through index: Int) -> String {
        currentPath.prefix(index + 1).enumerated().map { "\($0.offset)-\($0.element.id)" }.joined(separator: "/")
    }
}

private struct TrackBrowserNode: View {
    let item: TrackDisplayItem
    let status: TrackDownloadStatus?
    let subtitleBadge: String?
    let localEntry: DownloadEntry?
    let localWorkID: UUID?
    let hasOriginalSubtitle: Bool
    let aiRecord: AISubtitleTrackRecord?
    let aiJob: AISubtitleJob?
    let downloads: DownloadStore
    let aiSubtitles: AISubtitleStore
    let onDeleteEntries: (([DownloadEntry]) -> Void)?
    let onRequestAISubtitle: ((TrackNode, AISubtitleTaskMode?) -> Void)?
    let openFolder: (TrackNode) -> Void
    let previewItem: (TrackDisplayItem) -> Void
    let playMedia: (TrackNode) -> Void

    var body: some View {
        rowContent
            .modifier(TrackNodeMenuModifier(
                node: item.node,
                localEntry: localEntry,
                localWorkID: localWorkID,
                hasOriginalSubtitle: hasOriginalSubtitle,
                aiRecord: aiRecord,
                aiJob: aiJob,
                downloads: downloads,
                aiSubtitles: aiSubtitles,
                onDeleteEntries: onDeleteEntries,
                onRequestAISubtitle: onRequestAISubtitle
            ))
    }

    @ViewBuilder
    private var rowContent: some View {
        if let action {
            Button(action: action) {
                TrackNodeRow(track: item.node, status: status, subtitleBadge: subtitleBadge)
            }
            .buttonStyle(PressFeedbackButtonStyle())
        } else {
            TrackNodeRow(track: item.node, status: status, subtitleBadge: subtitleBadge)
        }
    }

    private var action: (() -> Void)? {
        if item.node.isFolder { return { openFolder(item.node) } }
        if item.node.isPlayable, item.node.playbackURL != nil { return { playMedia(item.node) } }
        if item.node.imagePreviewURL != nil || item.node.textPreviewURL != nil { return { previewItem(item) } }
        return nil
    }
}

private struct TrackTransferAction {
    let shortTitle: String
    let menuTitle: String
    let symbol: String
    let perform: () -> Void

    init?(entry: DownloadEntry, downloads: DownloadStore) {
        let isMissing = entry.state == .completed && downloads.localURL(for: entry) == nil
        switch entry.state {
        case .downloading:
            shortTitle = "暂停"
            menuTitle = "暂停下载"
            symbol = "pause"
            perform = { downloads.pause(entry.id) }
        case .paused:
            shortTitle = "继续"
            menuTitle = "继续下载"
            symbol = "play"
            perform = { downloads.resume(entry.id) }
        case .failed, .completed where isMissing:
            shortTitle = "重试"
            menuTitle = "重试下载"
            symbol = "arrow.clockwise"
            perform = { downloads.retry(entry.id) }
        case .completed:
            return nil
        }
    }
}

private struct TrackNodeMenuModifier: ViewModifier {
    let node: TrackNode
    let localEntry: DownloadEntry?
    let localWorkID: UUID?
    let hasOriginalSubtitle: Bool
    let aiRecord: AISubtitleTrackRecord?
    let aiJob: AISubtitleJob?
    let downloads: DownloadStore
    let aiSubtitles: AISubtitleStore
    let onDeleteEntries: (([DownloadEntry]) -> Void)?
    let onRequestAISubtitle: ((TrackNode, AISubtitleTaskMode?) -> Void)?

    private var showsLocalMenu: Bool {
        localEntry != nil || (localWorkID != nil && node.isPlayable && node.playbackURL != nil)
    }

    func body(content: Content) -> some View {
        if showsLocalMenu {
            content.contextMenu {
                if let localEntry, let transferAction = TrackTransferAction(entry: localEntry, downloads: downloads) {
                    Button(transferAction.menuTitle, systemImage: transferAction.symbol, action: transferAction.perform)
                        .disabled(!downloads.isReady)
                }

                if let localWorkID, node.isPlayable, node.playbackURL != nil {
                    if let aiJob {
                        if aiJob.status.isActive {
                            Button("暂停字幕任务", systemImage: "pause") {
                                aiSubtitles.pause(jobID: aiJob.id)
                            }
                        } else if aiJob.status == .paused || aiJob.status == .failed {
                            Button(aiJob.status == .failed ? "重试字幕任务" : "继续字幕任务", systemImage: "arrow.clockwise") {
                                aiSubtitles.resume(jobID: aiJob.id)
                            }
                        }
                        Button("取消字幕任务", systemImage: "xmark.circle", role: .destructive) {
                            aiSubtitles.cancel(jobID: aiJob.id)
                        }
                    } else if let onRequestAISubtitle {
                        if hasOriginalSubtitle && aiRecord == nil {
                            Button("翻译为中文双语", systemImage: "character.bubble") {
                                onRequestAISubtitle(node, .translateExistingSubtitle)
                            }
                            Button("语音重新生成字幕", systemImage: "waveform") {
                                onRequestAISubtitle(node, .transcribeAudio)
                            }
                        } else if aiRecord != nil {
                            Button("重新生成 AI 字幕", systemImage: "arrow.clockwise") {
                                onRequestAISubtitle(node, nil)
                            }
                        } else {
                            Button("AI 生成字幕", systemImage: "captions.bubble") {
                                onRequestAISubtitle(node, .transcribeAudio)
                            }
                        }
                    }

                    if aiRecord != nil {
                        Button("删除 AI 字幕", systemImage: "trash", role: .destructive) {
                            Task { try? await aiSubtitles.deleteSubtitle(localWorkID: localWorkID, track: node) }
                        }
                    }
                }

                Button("复制文件名", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = node.title
                }

                if let localEntry, let onDeleteEntries {
                    Button("删除文件", systemImage: "trash", role: .destructive) {
                        onDeleteEntries([localEntry])
                    }
                    .disabled(!downloads.isReady)
                }
            }
        } else {
            content.copyContextMenu(node.title, label: "文件名")
        }
    }
}

private struct TrackPathItem: Identifiable {
    let id: String
    let title: String
    let depth: Int
}

private struct TrackDisplayItem: Identifiable {
    let id: String
    let node: TrackNode
}

private enum TrackPreview: Identifiable {
    case image(id: String, title: String, url: URL)
    case text(id: String, title: String, url: URL)

    var id: String {
        switch self {
        case .image(let id, _, _): "image-\(id)"
        case .text(let id, _, _): "text-\(id)"
        }
    }
}
