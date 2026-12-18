import Foundation
import WisimiCore

struct TrackPathItem: Identifiable {
    let id: String
    let title: String
    let depth: Int
}

struct TrackDisplayItem: Identifiable {
    let id: String
    let node: TrackNode
}

enum TrackPreview: Identifiable {
    case image(id: String, title: String, url: URL)
    case text(id: String, title: String, url: URL)

    var id: String {
        switch self {
        case .image(let id, _, _): "image-\(id)"
        case .text(let id, _, _): "text-\(id)"
        }
    }
}

struct TrackTransferAction {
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
        case .failed:
            shortTitle = "重试"
            menuTitle = "重试下载"
            symbol = "arrow.clockwise"
            perform = { downloads.retry(entry.id) }
        case .completed where isMissing:
            shortTitle = "重试"
            menuTitle = "重试下载"
            symbol = "arrow.clockwise"
            perform = { downloads.retry(entry.id) }
        case .completed:
            return nil
        }
    }
}

@MainActor
struct TrackBrowserSupport {
    let tracks: [TrackNode]
    let currentPath: [TrackNode]
    let onlineWork: WorkDetail?
    let localWorkID: UUID?
    let downloadManagedWorkID: UUID?
    let hasBatchAISubtitleSelection: Bool
    let downloads: DownloadStore
    let aiSubtitles: AISubtitleStore

    var isSingleRootFolder: Bool {
        tracks.count == 1 && tracks[0].isFolder
    }

    var currentTitle: String {
        currentPath.last?.title ?? "/"
    }

    var currentItems: [TrackNode] {
        currentPath.last?.children ?? tracks
    }

    var playableItems: [TrackNode] {
        currentItems.playableTracks
    }

    var currentPathID: String {
        guard !currentPath.isEmpty else { return "root" }
        return currentPath.enumerated().map { "\($0.offset)-\($0.element.id)" }.joined(separator: "/")
    }

    var itemRows: [TrackDisplayItem] {
        currentItems.enumerated().map { index, node in
            TrackDisplayItem(id: "\(currentPathID)/\(index)-\(node.id)", node: node)
        }
    }

    var visiblePath: [TrackPathItem] {
        var items: [TrackPathItem] = []
        if !isSingleRootFolder {
            items.append(TrackPathItem(id: "root", title: "/", depth: 0))
        }
        for (index, node) in currentPath.enumerated() {
            items.append(TrackPathItem(id: pathID(through: index), title: node.title, depth: index + 1))
        }
        return items
    }

    func pathID(through index: Int) -> String {
        currentPath.prefix(index + 1).enumerated().map { "\($0.offset)-\($0.element.id)" }.joined(separator: "/")
    }

    func isAlreadyDownloaded(_ node: TrackNode) -> Bool {
        guard let onlineWork else { return false }
        return downloads.localURL(for: node, workID: onlineWork.id) != nil
    }

    func collectPlayableTracks(in nodes: [TrackNode]) -> [TrackNode] {
        nodes.flatMap { node in
            node.isFolder
                ? collectPlayableTracks(in: node.children ?? [])
                : (node.isPlayable && node.playbackURL != nil ? [node] : [])
        }
    }

    func selectableFiles(in nodes: [TrackNode]) -> [TrackNode] {
        if onlineWork != nil {
            return nodes.downloadableFiles.filter { !isAlreadyDownloaded($0) }
        }
        if downloadManagedWorkID != nil {
            return nodes.downloadableFiles.filter { downloadEntry(for: $0) != nil }
        }
        if localWorkID != nil && hasBatchAISubtitleSelection {
            return collectPlayableTracks(in: nodes)
        }
        return []
    }

    func selectedFiles(selection: Set<String>) -> [TrackNode] {
        guard let onlineWork else { return [] }
        return selectableFiles(in: tracks).filter { selection.contains(DownloadStore.key(for: $0, workID: onlineWork.id)) }
    }

    func selectedEntries(selection: Set<String>) -> [DownloadEntry] {
        guard downloadManagedWorkID != nil else { return [] }
        return selectableFiles(in: tracks).compactMap { downloadEntry(for: $0) }.filter { selection.contains($0.id.uuidString) }
    }

    func selectedPlayableTracks(selection: Set<String>) -> [TrackNode] {
        if downloadManagedWorkID != nil {
            return selectedEntries(selection: selection).map(\.track).filter { $0.isPlayable && $0.playbackURL != nil }
        }
        if localWorkID != nil {
            return collectPlayableTracks(in: tracks).filter { selection.contains($0.id) }
        }
        return []
    }

    func keys(for nodes: [TrackNode]) -> Set<String> {
        if let onlineWork {
            return Set(selectableFiles(in: nodes).map { DownloadStore.key(for: $0, workID: onlineWork.id) })
        }
        if downloadManagedWorkID != nil {
            return Set(selectableFiles(in: nodes).compactMap { downloadEntry(for: $0)?.id.uuidString })
        }
        if localWorkID != nil && hasBatchAISubtitleSelection {
            return Set(collectPlayableTracks(in: nodes).map(\.id))
        }
        return []
    }

    func toggleSelection(_ nodes: [TrackNode], selection: inout Set<String>) {
        let ids = keys(for: nodes)
        guard !ids.isEmpty else { return }
        if ids.isSubset(of: selection) { selection.subtract(ids) } else { selection.formUnion(ids) }
    }

    func downloadEntry(for node: TrackNode) -> DownloadEntry? {
        if let onlineWork {
            return downloads.entry(for: node, workID: onlineWork.id)
        }
        if let downloadManagedWorkID, !node.isFolder {
            return downloads.entry(for: node, localWorkID: downloadManagedWorkID)
        }
        return nil
    }

    func rowStatus(for node: TrackNode) -> TrackRowActivityStatus? {
        if let entry = downloadEntry(for: node), let downloadStatus = downloadRowStatus(for: entry) {
            return downloadStatus
        }

        guard let localWorkID, node.isPlayable || node.isSubtitle,
              let job = aiSubtitles.activeJob(localWorkID: localWorkID, track: node) else {
            return nil
        }
        let display = job.displayState
        switch display {
        case .queued:
            return TrackRowActivityStatus(
                title: display.shortStatusText,
                symbol: "captions.bubble",
                tone: .neutral
            )
        case .running(_, let progress):
            return TrackRowActivityStatus(
                title: display.shortStatusText,
                symbol: "captions.bubble",
                tone: .active,
                progress: progress,
                progressAccessibilityLabel: "AI 字幕生成进度",
                sizeText: job.activeStageDetail
            )
        case .paused:
            return TrackRowActivityStatus(
                title: display.shortStatusText,
                symbol: "pause.circle",
                tone: .neutral
            )
        case .failed:
            return TrackRowActivityStatus(
                title: display.shortStatusText,
                symbol: "exclamationmark.circle",
                tone: .failed,
                errorMessage: display.detailMessage
            )
        case .completed:
            return nil
        }
    }

    private func downloadRowStatus(for entry: DownloadEntry) -> TrackRowActivityStatus? {
        let isMissing = entry.state == .completed && downloads.localURL(for: entry) == nil
        let isLocalDetail = downloadManagedWorkID != nil
        switch entry.state {
        case .completed:
            if isMissing {
                return TrackRowActivityStatus(
                    title: "文件缺失",
                    symbol: "exclamationmark.circle",
                    tone: .failed,
                    errorMessage: isLocalDetail ? "本地文件已丢失，请重新下载" : nil
                )
            }
            if !isLocalDetail {
                return TrackRowActivityStatus(title: "已下载", symbol: "checkmark.circle.fill", tone: .completed)
            }
            return nil
        case .downloading:
            let title = entry.progress.map { "下载中 \(Int(($0 * 100).rounded()))%" } ?? entry.displayStatus
            return TrackRowActivityStatus(
                title: title,
                symbol: entry.state.symbol,
                tone: .active,
                progress: isLocalDetail ? entry.progress : nil,
                progressAccessibilityLabel: "文件下载进度",
                sizeText: isLocalDetail ? entry.sizeText : nil
            )
        case .paused:
            return TrackRowActivityStatus(
                title: "已暂停",
                symbol: entry.state.symbol,
                tone: .neutral,
                sizeText: isLocalDetail ? entry.sizeText : nil
            )
        case .failed:
            return TrackRowActivityStatus(
                title: "失败",
                symbol: entry.state.symbol,
                tone: .failed,
                errorMessage: isLocalDetail ? entry.error : nil,
                sizeText: isLocalDetail ? entry.sizeText : nil
            )
        }
    }

    func subtitleBadge(for node: TrackNode) -> String? {
        if node.isSubtitle {
            return SubtitleFileNaming.parse(fileName: node.title)?.aiBadgeText
        }
        guard let localWorkID, node.isPlayable else { return nil }
        let matched = currentItems.matchingSubtitles(for: node)
        if let aiNode = matched.preferredAI {
            return SubtitleFileNaming.parse(fileName: aiNode.title)?.aiBadgeText ?? "AI 字幕"
        }
        if let record = aiSubtitles.record(localWorkID: localWorkID, track: node) {
            return record.badgeText
        }
        if matched.bundled != nil {
            return "原配字幕"
        }
        return nil
    }

    func preview(for item: TrackDisplayItem, localEntry: DownloadEntry?) -> TrackPreview? {
        let localURL = localEntry.flatMap { downloads.localURL(for: $0) }
            ?? onlineWork.flatMap { downloads.localURL(for: item.node, workID: $0.id) }
        if item.node.isImage, let url = localURL ?? item.node.imagePreviewURL {
            return .image(id: item.id, title: item.node.title, url: url)
        }
        if item.node.isReadableText, let url = localURL ?? item.node.textPreviewURL {
            return .text(id: item.id, title: item.node.title, url: url)
        }
        return nil
    }
}
