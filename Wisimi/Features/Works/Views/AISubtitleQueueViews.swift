import OSLog
import SwiftUI
import WisimiCore

struct AISubtitleCompactBanner: View {
    let summary: AISubtitleSummary
    var localWorkID: UUID?
    var store: AISubtitleStore = .shared
    var style: DetailBannerStyle = .card
    let onOpenQueue: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let banner = summary.bannerState {
            let bannerShape = RoundedRectangle(
                cornerRadius: DetailBannerStyle.flatStripCornerRadius,
                style: .continuous
            )
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Button(action: onOpenQueue) {
                        HStack(spacing: 8) {
                            Image(systemName: iconName(for: banner.tone))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(iconColor(for: banner.tone))

                            Text(banner.headline)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .monospacedDigit()

                            Spacer(minLength: 4)

                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("查看字幕任务队列，\(banner.headline)")

                    primaryActionButton(for: banner)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 4)

                if let progress = banner.progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .tint(style == .flatStrip ? .secondary : .accentColor)
                        .scaleEffect(x: 1, y: 0.65, anchor: .bottom)
                        .accessibilityLabel("AI 字幕总进度 \(Int((progress * 100).rounded()))%")
                }
            }
            .background(bannerBackground(in: bannerShape))
            .clipShape(bannerShape)
            .overlay {
                if style == .card {
                    bannerShape
                        .strokeBorder(.quaternary, lineWidth: 0.5)
                }
            }
        }
    }

    @ViewBuilder
    private func bannerBackground(in shape: RoundedRectangle) -> some View {
        if style == .flatStrip {
            shape.fill(DetailBannerStyle.flatStripBackground(for: colorScheme))
        } else {
            shape.fill(.regularMaterial)
        }
    }

    @ViewBuilder
    private func primaryActionButton(for banner: AISubtitleQueueBannerState) -> some View {
        if style == .flatStrip {
            Button {
                performPrimaryAction(banner.primaryAction)
            } label: {
                Text(banner.actionButtonTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        DetailBannerStyle.flatStripActionFill(for: colorScheme),
                        in: .capsule
                    )
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(PressFeedbackButtonStyle())
        } else {
            Button {
                performPrimaryAction(banner.primaryAction)
            } label: {
                Text(banner.actionButtonTitle)
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .frame(minHeight: 34)
        }
    }

    private func iconName(for tone: AISubtitleQueueBannerState.Tone) -> String {
        switch tone {
        case .active: "captions.bubble"
        case .paused: "pause.circle"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private func iconColor(for tone: AISubtitleQueueBannerState.Tone) -> Color {
        switch tone {
        case .active: style == .flatStrip ? .secondary : .accentColor
        case .paused: .secondary
        case .failed: .red
        }
    }

    private func performPrimaryAction(_ action: AISubtitleQueueBannerState.PrimaryAction) {
        switch action {
        case .pauseAll:
            store.pauseAll(localWorkID: localWorkID)
        case .resumeAll:
            store.resumeAll(localWorkID: localWorkID)
        case .retryFailed:
            store.retryFailed(localWorkID: localWorkID)
        }
    }
}

nonisolated enum AISubtitleQueueBulkAction: String, CaseIterable, Identifiable, Equatable, Sendable {
    case pauseAll
    case retryFailed
    case resumeAll
    case clearFinished

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pauseAll: "全部暂停"
        case .retryFailed: "重试失败"
        case .resumeAll: "全部继续"
        case .clearFinished: "清除已完成"
        }
    }

    var systemImage: String {
        switch self {
        case .pauseAll: "pause.fill"
        case .retryFailed: "arrow.clockwise"
        case .resumeAll: "play.fill"
        case .clearFinished: "xmark.circle"
        }
    }

    var isRecoveryAction: Bool {
        switch self {
        case .retryFailed, .resumeAll: true
        case .pauseAll, .clearFinished: false
        }
    }

    static func available(for summary: AISubtitleSummary) -> [AISubtitleQueueBulkAction] {
        var actions: [AISubtitleQueueBulkAction] = []
        if let primary = summary.bannerState?.primaryAction {
            switch primary {
            case .pauseAll: actions.append(.pauseAll)
            case .retryFailed: actions.append(.retryFailed)
            case .resumeAll: actions.append(.resumeAll)
            }
        } else if summary.queuedCount > 0 {
            actions.append(.pauseAll)
        }
        if summary.completedCount > 0 {
            actions.append(.clearFinished)
        }
        return actions
    }

    @MainActor
    func perform(on store: AISubtitleStore, localWorkID: UUID?) {
        switch self {
        case .pauseAll:
            store.pauseAll(localWorkID: localWorkID)
        case .retryFailed:
            store.retryFailed(localWorkID: localWorkID)
        case .resumeAll:
            store.resumeAll(localWorkID: localWorkID)
        case .clearFinished:
            store.clearFinished(localWorkID: localWorkID)
        }
    }
}

struct AISubtitleQueueSheet: View {
    var localWorkID: UUID?
    var store: AISubtitleStore = .shared

    let library: LocalWorkLibrary
    var selectWork: ((UUID) -> Void)?

    @State private var titles: [UUID: String] = [:]
    @Environment(\.dismiss) private var dismiss

    static func workTitle(saved: String, local: String?) -> String {
        let title = saved.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? (local ?? "未知作品") : title
    }

    private var scopedJobs: [AISubtitleJob] {
        store.jobs(forLocalWork: localWorkID)
    }

    private var summary: AISubtitleSummary {
        AISubtitleSummary(jobs: scopedJobs)
    }

    private var bulkActions: [AISubtitleQueueBulkAction] {
        AISubtitleQueueBulkAction.available(for: summary)
    }

    var body: some View {
        NavigationStack {
            List {
                @Bindable var store = store
                Toggle("生成字幕时保持屏幕常亮", isOn: $store.keepScreenAwake)
                if scopedJobs.isEmpty {
                    ContentUnavailableView("暂无 AI 字幕任务", systemImage: "captions.bubble")
                } else {
                    Section {
                        ForEach(scopedJobs) { job in
                            let openWork: (() -> Void)? = selectWork.map { select in
                                {
                                    select(job.localWorkID)
                                    dismiss()
                                }
                            }
                            AISubtitleQueueJobRow(job: job, store: store, localTitle: titles[job.localWorkID], openWork: openWork)
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !bulkActions.isEmpty {
                    bulkActionBar(actions: bulkActions)
                }
            }
            .task(id: Set(scopedJobs.map(\.localWorkID))) {
                do {
                    let result = try await library.workTitles(for: Set(scopedJobs.map(\.localWorkID)))
                    try Task.checkCancellation()
                    titles = result
                } catch is CancellationError {
                    return
                } catch {
                    LocalWorkLibrary.logger.error("字幕队列读取作品失败：\(error.localizedDescription, privacy: .public)")
                }
            }
            .navigationTitle("AI 字幕队列")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func bulkActionBar(actions: [AISubtitleQueueBulkAction]) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                ForEach(actions) { action in
                    Button {
                        action.perform(on: store, localWorkID: localWorkID)
                    } label: {
                        Label(action.title, systemImage: action.systemImage)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .tint(action.isRecoveryAction ? .accentColor : .primary)
                    .accessibilityLabel(action.title)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(.bar)
    }
}

private struct AISubtitleQueueJobRow: View {
    let job: AISubtitleJob
    let store: AISubtitleStore
    let localTitle: String?
    let openWork: (() -> Void)?

    var body: some View {
        let headerTitle = AISubtitleQueueSheet.workTitle(saved: job.workTitle, local: localTitle)
        VStack(alignment: .leading, spacing: 6) {
            if let openWork {
                Button(action: openWork) {
                    Label(headerTitle, systemImage: localTitle == nil ? "books.vertical" : "chevron.right")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                }
                .buttonStyle(.borderless)
                .disabled(localTitle == nil)
            } else {
                Text(headerTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(job.trackTitle)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)

                Spacer(minLength: 8)

                Text(job.displayState.shortStatusText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(statusColor)
                    .monospacedDigit()
            }

            if job.status.isActive && job.status != .queued {
                ProgressView(value: job.progress)
            }

            if let stageDetail = job.activeStageDetail {
                Text(stageDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }

            if let detail = job.displayState.detailMessage {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                if job.status.isActive {
                    Button("暂停") { store.pause(jobID: job.id) }
                        .font(.caption)
                } else if job.status == .paused || job.status == .failed {
                    Button(job.status == .failed ? "重试" : "继续") {
                        store.resume(jobID: job.id)
                    }
                    .font(.caption)
                }

                if job.status == .failed, job.canSkipFailedUnit {
                    Button(job.skipFailedUnitTitle) {
                        store.skipFailedSegmentAndResume(jobID: job.id)
                    }
                    .font(.caption)
                }

                if !job.status.isFinished {
                    Button("取消", role: .destructive) {
                        store.cancel(jobID: job.id)
                    }
                    .font(.caption)
                }
            }
            .lineLimit(1)
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.vertical, 4)
    }

    private var statusColor: Color {
        switch job.displayState {
        case .running: .accentColor
        case .failed: .red
        case .completed: .green
        case .queued, .paused: .secondary
        }
    }
}
