import SwiftUI
import WisimiCore

struct AISubtitleCandidate: Identifiable {
    let track: TrackNode
    let existingSubtitleURL: URL?
    let aiRecord: AISubtitleTrackRecord?
    let siblingAITrack: TrackNode?

    init(
        track: TrackNode,
        existingSubtitleURL: URL?,
        aiRecord: AISubtitleTrackRecord?,
        siblingAITrack: TrackNode? = nil
    ) {
        self.track = track
        self.existingSubtitleURL = existingSubtitleURL
        self.aiRecord = aiRecord
        self.siblingAITrack = siblingAITrack
    }

    var id: String { track.id }

    var recommendedMode: AISubtitleTaskMode {
        track.isSubtitle ? .translateExistingSubtitle : .transcribeAudio
    }

    var statusBadgeText: String? {
        if let siblingAITrack {
            return SubtitleFileNaming.parse(fileName: siblingAITrack.title)?.aiBadgeText ?? "AI 字幕"
        }
        if let aiRecord {
            return aiRecord.badgeText
        }
        if existingSubtitleURL != nil {
            return "原配字幕"
        }
        return nil
    }

    var needsCompletion: Bool {
        if let siblingAITrack {
            return SubtitleFileNaming.parse(fileName: siblingAITrack.title)?.isChinese != true
        }
        guard let aiRecord else { return true }
        return !aiRecord.bilingual
    }

    static func collect(
        in nodes: [TrackNode],
        records: [String: AISubtitleTrackRecord]
    ) -> [AISubtitleCandidate] {
        var result: [AISubtitleCandidate] = []
        collectRecursive(nodes: nodes, records: records, into: &result)
        return result
    }

    private static func collectRecursive(
        nodes: [TrackNode],
        records: [String: AISubtitleTrackRecord],
        into result: inout [AISubtitleCandidate]
    ) {
        for node in nodes {
            if let children = node.children {
                collectRecursive(nodes: children, records: records, into: &result)
            } else if node.isPlayable, node.playbackURL != nil {
                let matched = nodes.matchingSubtitles(for: node)
                let key = AISubtitleKey.trackKey(for: node)
                result.append(AISubtitleCandidate(
                    track: node,
                    existingSubtitleURL: matched.bundled?.downloadSourceURL,
                    aiRecord: records[key],
                    siblingAITrack: matched.preferredAI
                ))
            }
        }
    }
}

struct AISubtitleSheetContext: Identifiable {
    let id = UUID()
    let localWorkID: UUID
    let workTitle: String
    let candidates: [AISubtitleCandidate]
    let preselectedTrackIDs: Set<String>
    let isBatchMode: Bool
    let forcedMode: AISubtitleTaskMode?
}

struct AISubtitleSheet: View {
    let context: AISubtitleSheetContext
    var store: AISubtitleStore = .shared
    var accountStore: OpenRouterAccountStore = .shared
    var preferences: AISubtitlePreferences = .shared
    var onSubmitted: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var selectedTrackIDs: Set<String>
    @State private var sourceLanguage: AISubtitleLanguage
    @State private var translateToChinese: Bool
    @State private var serviceMode: AISubtitleServiceMode
    @State private var modelCatalog: [OpenRouterModelInfo] = []
    @State private var isConfirmingLongPaidTask = false
    @State private var isSubmitting = false
    @State private var isShowingCredentials = false
    @State private var isShowingAdvancedSettings = false

    init(
        context: AISubtitleSheetContext,
        store: AISubtitleStore? = nil,
        accountStore: OpenRouterAccountStore? = nil,
        preferences: AISubtitlePreferences? = nil,
        onSubmitted: (() -> Void)? = nil
    ) {
        let resolvedStore = store ?? .shared
        let resolvedAccountStore = accountStore ?? .shared
        let resolvedPreferences = preferences ?? .shared
        self.context = context
        self.store = resolvedStore
        self.accountStore = resolvedAccountStore
        self.preferences = resolvedPreferences
        self.onSubmitted = onSubmitted
        _selectedTrackIDs = State(initialValue: context.preselectedTrackIDs)
        let isTranslation = context.forcedMode == .translateExistingSubtitle
        _sourceLanguage = State(
            initialValue: Self.initialSourceLanguage(
                isTranslationOnly: isTranslation,
                candidates: context.candidates,
                preselectedIDs: context.preselectedTrackIDs,
                defaultLanguage: resolvedPreferences.defaultSourceLanguage
            )
        )
        _translateToChinese = State(initialValue: isTranslation ? true : resolvedPreferences.defaultTranslateToChinese)
        _serviceMode = State(initialValue: resolvedPreferences.defaultServiceMode)
    }

    private static func initialSourceLanguage(
        isTranslationOnly: Bool,
        candidates: [AISubtitleCandidate],
        preselectedIDs: Set<String>,
        defaultLanguage: AISubtitleLanguage
    ) -> AISubtitleLanguage {
        guard isTranslationOnly else { return defaultLanguage }
        if let first = candidates.first(where: { preselectedIDs.contains($0.id) }),
           let code = SubtitleFileNaming.parse(fileName: first.track.title)?.languageCode?.lowercased() {
            switch code {
            case "ja", "jp": return .japanese
            case "en": return .english
            case "ko": return .korean
            default: break
            }
        }
        return .auto
    }

    private var selectedCandidates: [AISubtitleCandidate] {
        context.candidates.filter { selectedTrackIDs.contains($0.id) }
    }

    private var totalDuration: TimeInterval {
        selectedCandidates.reduce(0) { $0 + ($1.track.duration ?? 0) }
    }

    private var hasUnknownDuration: Bool {
        selectedCandidates.contains { $0.track.duration == nil }
    }

    private var hasTranscodeCandidates: Bool {
        selectedCandidates.contains { effectiveMode(for: $0) == .transcribeAudio }
    }

    private var hasExistingSubtitleCandidates: Bool {
        selectedCandidates.contains { effectiveMode(for: $0) == .translateExistingSubtitle }
    }

    private var isTranslationOnlyMode: Bool {
        context.forcedMode == .translateExistingSubtitle
            || (!selectedCandidates.isEmpty && !hasTranscodeCandidates && hasExistingSubtitleCandidates)
    }

    private var usesCloudService: Bool {
        serviceMode == .cloudOpenRouter
    }

    private var needsOpenRouterToken: Bool {
        usesCloudService && !accountStore.isConfigured
    }

    private var shouldConfirmLongPaidTask: Bool {
        guard usesCloudService else { return false }
        return isTranslationOnlyMode ? totalDuration > 1800 : totalDuration > 900
    }

    private var estimatedCostDescription: String? {
        guard totalDuration > 0 else { return nil }
        if isTranslationOnlyMode {
            return AIModelCatalog.estimatedCostText(
                slug: preferences.effectiveTranslationModelID,
                durationSeconds: totalDuration,
                in: modelCatalog
            )
        }
        return AIModelCatalog.estimatedMultimodalCostText(
            slug: preferences.effectiveMultimodalModelID,
            durationSeconds: totalDuration,
            in: modelCatalog
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                if needsOpenRouterToken {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("云端 AI 需要配置 OpenRouter API Key", systemImage: "exclamationmark.triangle.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.orange)

                            Text("配置后可获得更准确的听译与中文润色效果，也可先切换为本地离线免费生成。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            HStack(spacing: 10) {
                                Button("去配置 Key") {
                                    isShowingCredentials = true
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                Button("改用本地离线") {
                                    serviceMode = .onDeviceOffline
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if context.isBatchMode {
                    trackSelectionSection
                } else if let single = selectedCandidates.first {
                    Section(isTranslationOnlyMode ? "目标字幕" : "目标音轨") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(single.track.title)
                                .font(.subheadline.weight(.medium))
                                .fixedSize(horizontal: false, vertical: true)
                            if let duration = single.track.duration {
                                Text("时长 \(duration.formattedDuration) · \(effectiveMode(for: single).displayName)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(effectiveMode(for: single).displayName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section {
                    ForEach(AISubtitleServiceMode.allCases) { mode in
                        ServiceModeOptionRow(
                            mode: mode,
                            isTranslationOnly: isTranslationOnlyMode,
                            isSelected: serviceMode == mode,
                            estimatedCost: mode == .cloudOpenRouter ? estimatedCostDescription : nil
                        ) {
                            serviceMode = mode
                        }
                    }
                } header: {
                    Text(isTranslationOnlyMode ? "选择翻译方式" : "选择生成方式")
                } footer: {
                    if usesCloudService {
                        Text("当前预设：\(preferences.translationStyle.displayName) · 可在右上角「AI 设置」调整模型与高级参数。")
                    } else if isTranslationOnlyMode {
                        Text("需已在系统「设置 > 翻译」中下载对应语言包。")
                    }
                }

                if isTranslationOnlyMode {
                    Section("字幕语言") {
                        Picker("源字幕语言", selection: $sourceLanguage) {
                            ForEach(AISubtitleLanguage.allCases.filter { !$0.isChinese }) { lang in
                                Text(lang.displayName).tag(lang)
                            }
                        }
                    }
                } else {
                    Section("识别选项") {
                        Picker("原声语言", selection: $sourceLanguage) {
                            ForEach(AISubtitleLanguage.allCases) { lang in
                                Text(lang.displayName).tag(lang)
                            }
                        }

                        if !sourceLanguage.isChinese {
                            Toggle("同步生成中文双语", isOn: $translateToChinese)
                        }
                    }
                }

                Section {
                    if needsOpenRouterToken {
                        Button {
                            isShowingCredentials = true
                        } label: {
                            Text("去配置 OpenRouter Key")
                                .frame(maxWidth: .infinity)
                                .fontWeight(.semibold)
                        }
                        .buttonStyle(.borderedProminent)
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                    } else {
                        Button {
                            if shouldConfirmLongPaidTask {
                                isConfirmingLongPaidTask = true
                            } else {
                                submitAndDismiss()
                            }
                        } label: {
                            Text(isTranslationOnlyMode ? "开始翻译" : "开始生成字幕")
                                .frame(maxWidth: .infinity)
                                .fontWeight(.semibold)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(selectedCandidates.isEmpty || isSubmitting)
                        .sensoryFeedback(.impact(weight: .light), trigger: isSubmitting)
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                    }
                }
            }
            .navigationTitle(isTranslationOnlyMode ? "翻译字幕" : "AI 字幕")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                modelCatalog = await OpenRouterCatalogService.shared.loadModels()
                await accountStore.refreshKeyInfoIfConfigured()
            }
            .navigationDestination(isPresented: $isShowingCredentials) {
                OpenRouterCredentialsView(accountStore: accountStore) {
                    isShowingCredentials = false
                }
            }
            .navigationDestination(isPresented: $isShowingAdvancedSettings) {
                AISubtitleAdvancedSettingsView(preferences: preferences, catalog: modelCatalog)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("模型与参数", systemImage: "gearshape") {
                        isShowingAdvancedSettings = true
                    }
                }
            }
            .alert("确认批量使用 OpenRouter？", isPresented: $isConfirmingLongPaidTask) {
                Button("取消", role: .cancel) {}
                Button("继续生成") { submitAndDismiss() }
            } message: {
                let modelID = isTranslationOnlyMode
                    ? preferences.effectiveTranslationModelID
                    : preferences.effectiveMultimodalModelID
                let modeLabel = isTranslationOnlyMode ? "翻译" : "云端听译"
                Text("本次共选中 \(selectedCandidates.count) 项（约 \(totalDuration.formattedDuration)），将通过你的 OpenRouter 账户调用 \(modeLabel)（\(modelID)）。")
            }
        }
    }

    private var trackSelectionSection: some View {
        Section {
            ForEach(context.candidates) { candidate in
                let isSelected = selectedTrackIDs.contains(candidate.id)
                Button {
                    if isSelected {
                        selectedTrackIDs.remove(candidate.id)
                    } else {
                        selectedTrackIDs.insert(candidate.id)
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                            .font(.title3)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(candidate.track.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)

                            HStack(spacing: 6) {
                                if candidate.track.duration != nil {
                                    Text(candidate.track.durationText)
                                }
                                Text(effectiveMode(for: candidate).displayName)
                                if let badge = candidate.statusBadgeText {
                                    Text("· \(badge)")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        } header: {
            HStack {
                Text("选择音轨")
                Spacer()
                Button(selectedTrackIDs.count == context.candidates.count ? "全不选" : "全选") {
                    if selectedTrackIDs.count == context.candidates.count {
                        selectedTrackIDs.removeAll()
                    } else {
                        selectedTrackIDs = Set(context.candidates.map(\.id))
                    }
                }
                .font(.caption)
            }
        } footer: {
            let durationText = totalDuration > 0 ? totalDuration.formattedDuration : "未知"
            let unknownNote = hasUnknownDuration ? "（含部分未知时长）" : ""
            Text("已选 \(selectedCandidates.count) 条音轨 · 总时长约 \(durationText)\(unknownNote)")
                .monospacedDigit()
        }
    }

    private func effectiveMode(for candidate: AISubtitleCandidate) -> AISubtitleTaskMode {
        if let forced = context.forcedMode { return forced }
        return candidate.recommendedMode
    }

    private func submitAndDismiss() {
        guard !isSubmitting else { return }
        isSubmitting = true

        let items = selectedCandidates.map { candidate in
            AISubtitleRequestItem(
                localWorkID: context.localWorkID,
                workTitle: context.workTitle,
                track: candidate.track,
                existingSubtitleURL: candidate.existingSubtitleURL,
                mode: effectiveMode(for: candidate)
            )
        }
        store.enqueue(
            items: items,
            sourceLanguage: sourceLanguage,
            translateToChinese: isTranslationOnlyMode ? true : translateToChinese,
            asrEngine: serviceMode.asrEngine,
            multimodalOptions: preferences.multimodalOptions,
            translationEngine: serviceMode.translationEngine,
            translationOptions: preferences.translationOptions
        )
        onSubmitted?()
        dismiss()
    }
}

private struct ServiceModeOptionRow: View {
    let mode: AISubtitleServiceMode
    let isTranslationOnly: Bool
    let isSelected: Bool
    let estimatedCost: String?
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(isTranslationOnly ? mode.translationTitle : mode.displayTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)

                        if let estimatedCost {
                            Text(estimatedCost)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }

                    Text(isTranslationOnly ? mode.translationDescription : mode.subtitleDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct AISubtitleCompactBanner: View {
    let summary: AISubtitleSummary
    var localWorkID: UUID? = nil
    var store: AISubtitleStore = .shared
    let onOpenQueue: () -> Void

    var body: some View {
        if let banner = summary.bannerState {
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

                    Button {
                        performPrimaryAction(banner.primaryAction)
                    } label: {
                        Label(banner.actionButtonTitle, systemImage: banner.actionButtonSymbol)
                            .labelStyle(.titleOnly)
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .frame(minHeight: 34)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 4)

                if let progress = banner.progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .scaleEffect(x: 1, y: 0.65, anchor: .bottom)
                        .accessibilityLabel("AI 字幕总进度 \(Int((progress * 100).rounded()))%")
                }
            }
            .background(.regularMaterial, in: .rect(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(.quaternary, lineWidth: 0.5)
            }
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
        case .active: .accentColor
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

struct AISubtitleQueueSheet: View {
    var localWorkID: UUID? = nil
    var store: AISubtitleStore = .shared

    @Environment(\.dismiss) private var dismiss

    private var scopedJobs: [AISubtitleJob] {
        store.jobs(forLocalWork: localWorkID)
    }

    private var summary: AISubtitleSummary {
        AISubtitleSummary(jobs: scopedJobs)
    }

    var body: some View {
        NavigationStack {
            List {
                if scopedJobs.isEmpty {
                    ContentUnavailableView("暂无 AI 字幕任务", systemImage: "captions.bubble")
                } else {
                    Section {
                        ForEach(scopedJobs) { job in
                            AISubtitleQueueJobRow(job: job, store: store)
                        }
                    }
                }
            }
            .navigationTitle("AI 字幕队列")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if summary.activeCount > 0 {
                        Button("全部暂停") { store.pauseAll(localWorkID: localWorkID) }
                    } else if summary.failedCount > 0 {
                        Button("重试失败") {
                            store.retryFailed(localWorkID: localWorkID)
                        }
                    } else if summary.pausedCount > 0 {
                        Button("全部继续") { store.resumeAll(localWorkID: localWorkID) }
                    }
                    if summary.completedCount > 0 {
                        Button("清除已完成") { store.clearFinished(localWorkID: localWorkID) }
                    }
                }
            }
        }
    }
}

private struct AISubtitleQueueJobRow: View {
    let job: AISubtitleJob
    let store: AISubtitleStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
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

            if let detail = job.displayState.detailMessage {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 12) {
                if job.status.isActive {
                    Button("暂停") { store.pause(jobID: job.id) }
                        .font(.caption)
                } else if job.status == .paused || job.status == .failed {
                    Button(job.status == .failed ? "重试" : "继续") {
                        store.resume(jobID: job.id)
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
