import SwiftUI
import WisimiCore

struct TrackBrowserNode: View {
    let item: TrackDisplayItem
    let status: TrackRowActivityStatus?
    let subtitleBadge: String?
    var resumeTimestampText: String?
    let localEntry: DownloadEntry?
    let localWorkID: UUID?
    let hasAISubtitle: Bool
    let aiJob: AISubtitleJob?
    let downloads: DownloadStore
    let aiSubtitles: AISubtitleStore
    let onDeleteEntries: (([DownloadEntry]) -> Void)?
    let onRequestAISubtitle: ((TrackNode, AISubtitleTaskMode?) -> Void)?
    let onDeleteAISubtitle: (UUID, TrackNode) -> Void
    var onEnqueueNext: ((TrackNode) -> Void)?
    var onAppendToQueue: ((TrackNode) -> Void)?
    let openFolder: (TrackNode) -> Void
    let previewItem: (TrackDisplayItem) -> Void
    let playMedia: (TrackNode) -> Void

    var body: some View {
        rowContent
            .modifier(TrackNodeMenuModifier(
                node: item.node,
                localEntry: localEntry,
                localWorkID: localWorkID,
                hasAISubtitle: hasAISubtitle,
                aiJob: aiJob,
                downloads: downloads,
                aiSubtitles: aiSubtitles,
                onDeleteEntries: onDeleteEntries,
                onRequestAISubtitle: onRequestAISubtitle,
                onDeleteAISubtitle: onDeleteAISubtitle,
                onEnqueueNext: onEnqueueNext,
                onAppendToQueue: onAppendToQueue
            ))
    }

    @ViewBuilder
    private var rowContent: some View {
        if let action {
            Button(action: action) {
                TrackNodeRow(
                    track: item.node,
                    status: status,
                    subtitleBadge: subtitleBadge,
                    resumeTimestampText: resumeTimestampText
                )
            }
            .buttonStyle(PressFeedbackButtonStyle())
        } else {
            TrackNodeRow(
                track: item.node,
                status: status,
                subtitleBadge: subtitleBadge,
                resumeTimestampText: resumeTimestampText
            )
        }
    }

    private var action: (() -> Void)? {
        if item.node.isFolder { return { openFolder(item.node) } }
        if item.node.isPlayable, item.node.playbackURL != nil { return { playMedia(item.node) } }
        if item.node.imagePreviewURL != nil || item.node.textPreviewURL != nil { return { previewItem(item) } }
        return nil
    }
}

private struct TrackNodeMenuModifier: ViewModifier {
    let node: TrackNode
    let localEntry: DownloadEntry?
    let localWorkID: UUID?
    let hasAISubtitle: Bool
    let aiJob: AISubtitleJob?
    let downloads: DownloadStore
    let aiSubtitles: AISubtitleStore
    let onDeleteEntries: (([DownloadEntry]) -> Void)?
    let onRequestAISubtitle: ((TrackNode, AISubtitleTaskMode?) -> Void)?
    let onDeleteAISubtitle: (UUID, TrackNode) -> Void
    let onEnqueueNext: ((TrackNode) -> Void)?
    let onAppendToQueue: ((TrackNode) -> Void)?

    private var canEnqueue: Bool {
        node.isFolder || (node.isPlayable && node.playbackURL != nil)
    }

    private var parsedSubtitle: ParsedSubtitleFileName? {
        guard node.isSubtitle else { return nil }
        return SubtitleFileNaming.parse(fileName: node.title)
    }

    private var showsContextMenu: Bool {
        localEntry != nil
            || (localWorkID != nil && node.isPlayable && node.playbackURL != nil)
            || (localWorkID != nil && node.isSubtitle)
            || (canEnqueue && (onEnqueueNext != nil || onAppendToQueue != nil))
    }

    func body(content: Content) -> some View {
        if showsContextMenu {
            content.contextMenu {
                if canEnqueue {
                    if let onEnqueueNext {
                        Button("下一首播放", systemImage: "text.insert") {
                            onEnqueueNext(node)
                        }
                    }
                    if let onAppendToQueue {
                        Button("加入播放列表", systemImage: "text.append") {
                            onAppendToQueue(node)
                        }
                    }
                }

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
                        if hasAISubtitle {
                            Button("重新生成 AI 字幕", systemImage: "arrow.clockwise") {
                                onRequestAISubtitle(node, .transcribeAudio)
                            }
                        } else {
                            Button("AI 生成字幕", systemImage: "captions.bubble") {
                                onRequestAISubtitle(node, .transcribeAudio)
                            }
                        }
                    }

                    if hasAISubtitle {
                        Button("删除 AI 字幕", systemImage: "trash", role: .destructive) {
                            onDeleteAISubtitle(localWorkID, node)
                        }
                    }
                } else if let localWorkID, node.isSubtitle {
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
                    } else if let onRequestAISubtitle, let parsedSubtitle, !parsedSubtitle.isChinese {
                        Button("翻译为中文", systemImage: "character.bubble") {
                            onRequestAISubtitle(node, .translateExistingSubtitle)
                        }
                    }

                    if parsedSubtitle?.origin == .ai {
                        Button("删除 AI 字幕", systemImage: "trash", role: .destructive) {
                            onDeleteAISubtitle(localWorkID, node)
                        }
                    }
                }

                Button("复制文件名", systemImage: "doc.on.doc") {
                    AppPasteboard.copy(node.title)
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
