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
    @State private var asrEngine: AISubtitleASREngineKind
    @State private var multimodalModelPreset: AIMultimodalAudioModelPreset
    @State private var customMultimodalModelID: String
    @State private var translationEngine: AISubtitleTranslationEngineKind
    @State private var modelPreset: AITranslationModelPreset
    @State private var customModelID: String
    @State private var translationStyle: AITranslationStylePreset
    @State private var temperature: Double
    @State private var providerSort: OpenRouterProviderSort
    @State private var modelCatalog: [OpenRouterModelInfo] = []
    @State private var isConfirmingLongPaidTask = false
    @State private var forceAudioRetranscribe = false
    @State private var isSubmitting = false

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
        _sourceLanguage = State(initialValue: resolvedPreferences.defaultSourceLanguage)
        _translateToChinese = State(initialValue: context.forcedMode == .translateExistingSubtitle ? true : resolvedPreferences.defaultTranslateToChinese)
        _asrEngine = State(initialValue: resolvedPreferences.defaultASREngine)
        _multimodalModelPreset = State(initialValue: resolvedPreferences.multimodalModelPreset)
        _customMultimodalModelID = State(initialValue: resolvedPreferences.customMultimodalModelID)
        _translationEngine = State(initialValue: resolvedPreferences.defaultTranslationEngine)
        _modelPreset = State(initialValue: resolvedPreferences.translationModelPreset)
        _customModelID = State(initialValue: resolvedPreferences.customTranslationModelID)
        _translationStyle = State(initialValue: resolvedPreferences.translationStyle)
        _temperature = State(initialValue: resolvedPreferences.temperature)
        _providerSort = State(initialValue: resolvedPreferences.providerSort)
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

    private var hasOfflineTranscodeCandidates: Bool {
        selectedCandidates.contains { effectiveMode(for: $0) == .transcribeAudio } && asrEngine == .appleOffline
    }

    private var hasExistingSubtitleCandidates: Bool {
        selectedCandidates.contains { effectiveMode(for: $0) == .translateExistingSubtitle }
    }

    private var hasOriginalSubtitleCandidates: Bool {
        selectedCandidates.contains { $0.existingSubtitleURL != nil }
    }

    private var needsSeparateTranslationSection: Bool {
        if hasExistingSubtitleCandidates { return true }
        return hasOfflineTranscodeCandidates && translateToChinese && !sourceLanguage.isChinese
    }

    private var usesCloudMultimodal: Bool {
        hasTranscodeCandidates && asrEngine == .openRouter
    }

    private var usesCloudTranslation: Bool {
        needsSeparateTranslationSection && translationEngine == .openRouter
    }

    private var usesAnyOpenRouter: Bool {
        usesCloudMultimodal || usesCloudTranslation
    }

    private var needsOpenRouterToken: Bool {
        usesAnyOpenRouter && !accountStore.isConfigured
    }

    private var effectiveMultimodalModelID: String {
        multimodalModelPreset.resolvedModelID(custom: customMultimodalModelID)
    }

    private var shouldConfirmLongPaidTask: Bool {
        (usesCloudMultimodal && totalDuration > 900) || (usesCloudTranslation && totalDuration > 1800)
    }

    private var effectiveModelID: String {
        modelPreset.resolvedModelID(custom: customModelID)
    }

    var body: some View {
        NavigationStack {
            Form {
                if context.isBatchMode {
                    trackSelectionSection
                } else if let single = selectedCandidates.first {
                    Section("目标音轨") {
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
                    Picker("原声语言", selection: $sourceLanguage) {
                        ForEach(AISubtitleLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }

                    if hasTranscodeCandidates {
                        Picker("生成引擎", selection: $asrEngine) {
                            ForEach(AISubtitleASREngineKind.allCases) { engine in
                                Text(engine.displayName).tag(engine)
                            }
                        }

                        if asrEngine == .openRouter {
                            AIMultimodalAudioConfigurationRows(
                                preset: $multimodalModelPreset,
                                customModelID: $customMultimodalModelID,
                                style: $translationStyle,
                                temperature: $temperature,
                                providerSort: $providerSort,
                                catalog: modelCatalog,
                                durationForEstimate: totalDuration > 0 ? totalDuration : nil
                            )
                        }
                    }

                    if context.forcedMode == nil && hasOriginalSubtitleCandidates {
                        Toggle("忽略现有字幕，重新音频听译", isOn: $forceAudioRetranscribe)
                    }

                    if !sourceLanguage.isChinese || hasExistingSubtitleCandidates {
                        Toggle("同步翻译为中文双语", isOn: $translateToChinese)
                            .disabled(!hasTranscodeCandidates && !selectedCandidates.isEmpty && selectedCandidates.allSatisfy { effectiveMode(for: $0) == .translateExistingSubtitle })
                    }
                } header: {
                    Text("识别与语言")
                } footer: {
                    if usesCloudMultimodal && totalDuration > 900 {
                        Text("所选音频超过 15 分钟，将按 OpenRouter 账户额度计费。")
                    }
                }

                if needsSeparateTranslationSection {
                    Section {
                        Picker("翻译引擎", selection: $translationEngine) {
                            ForEach(AISubtitleTranslationEngineKind.allCases) { engine in
                                Text(engine.displayName).tag(engine)
                            }
                        }

                        if translationEngine == .openRouter {
                            AITranslationConfigurationRows(
                                preset: $modelPreset,
                                customModelID: $customModelID,
                                style: $translationStyle,
                                temperature: $temperature,
                                providerSort: $providerSort,
                                catalog: modelCatalog,
                                durationForEstimate: totalDuration > 0 ? totalDuration : nil
                            )
                        }
                    } header: {
                        Text("翻译设置")
                    } footer: {
                        if translationEngine == .appleOffline {
                            Text("需已在系统「翻译」中下载对应语言包。")
                        } else if totalDuration > 1800 {
                            Text("所选音频超过 30 分钟，将消耗个人 OpenRouter 账户额度。")
                        }
                    }
                }

                if usesAnyOpenRouter {
                    Section {
                        NavigationLink {
                            OpenRouterCredentialsView(accountStore: accountStore)
                        } label: {
                            HStack {
                                Label("OpenRouter 凭据",
                                      systemImage: accountStore.isConfigured ? "checkmark.shield" : "exclamationmark.shield")
                                Spacer()
                                Text(accountStore.isConfigured ? (accountStore.keyInfo?.summaryText ?? "已配置") : "未配置")
                                    .font(.caption)
                                    .foregroundStyle(accountStore.isConfigured ? .green : .secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
            .navigationTitle("AI 字幕")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                modelCatalog = await OpenRouterCatalogService.shared.loadModels()
                await accountStore.refreshKeyInfoIfConfigured()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("开始生成") {
                        if shouldConfirmLongPaidTask {
                            isConfirmingLongPaidTask = true
                        } else {
                            submitAndDismiss()
                        }
                    }
                    .disabled(selectedCandidates.isEmpty || needsOpenRouterToken || isSubmitting)
                    .sensoryFeedback(.impact(weight: .light), trigger: isSubmitting)
                }
            }
            .alert("确认批量使用 OpenRouter？", isPresented: $isConfirmingLongPaidTask) {
                Button("取消", role: .cancel) {}
                Button("继续生成") { submitAndDismiss() }
            } message: {
                let multimodalDesc = usesCloudMultimodal ? "云端听译（\(effectiveMultimodalModelID)）" : ""
                let transDesc = usesCloudTranslation ? "翻译（\(effectiveModelID)）" : ""
                let usedDesc = [multimodalDesc, transDesc].filter { !$0.isEmpty }.joined(separator: " + ")
                Text("本次共选中 \(selectedCandidates.count) 条音轨（约 \(totalDuration.formattedDuration)），将通过你的 OpenRouter 账户调用 \(usedDesc)。")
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
        if forceAudioRetranscribe { return .transcribeAudio }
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
        let multimodalOptions = AIMultimodalSubtitleOptions(
            modelID: effectiveMultimodalModelID,
            style: translationStyle,
            temperature: temperature,
            providerSort: providerSort
        )
        let translationOptions = AITranslationOptions(
            modelID: effectiveModelID,
            style: translationStyle,
            temperature: temperature,
            providerSort: providerSort
        )
        store.enqueue(
            items: items,
            sourceLanguage: sourceLanguage,
            translateToChinese: translateToChinese,
            asrEngine: asrEngine,
            multimodalOptions: multimodalOptions,
            translationEngine: translationEngine,
            translationOptions: translationOptions
        )
        onSubmitted?()
        dismiss()
    }
}

struct AISubtitleStatusCard: View {
    let summary: AISubtitleSummary
    var localWorkID: UUID? = nil
    var store: AISubtitleStore = .shared

    var body: some View {
        InfoCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Label(localWorkID == nil ? "AI 字幕后台任务" : "AI 字幕进度", systemImage: "captions.bubble")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 8)
                    if summary.activeCount + summary.queuedCount > 0 {
                        Text("剩余 \(summary.activeCount + summary.queuedCount) 项")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }

                let firstError = store.jobs(forLocalWork: localWorkID).first(where: { $0.status == .failed })?.errorMessage
                if let currentTitle = summary.currentTitle {
                    Text(summary.statusLine.map { "\(currentTitle) · \($0)" } ?? currentTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if summary.failedCount > 0 {
                    let message = firstError.map {
                        summary.failedCount > 1 ? "\(summary.failedCount) 条失败 · \($0)" : $0
                    } ?? "有 \(summary.failedCount) 条音轨生成失败。"
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                } else if summary.pausedCount > 0 {
                    Text(summary.systemSuspendedCount == summary.pausedCount
                         ? "\(summary.pausedCount) 条等待自动继续"
                         : "\(summary.pausedCount) 条已暂停")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if summary.currentTitle != nil, let firstError {
                    Text(firstError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let progress = summary.progress, summary.activeCount > 0 {
                    ProgressView(value: progress)
                        .accessibilityLabel("AI 字幕生成进度 \(Int((progress * 100).rounded()))%")
                }

                ChipFlowLayout(spacing: 8) {
                    if summary.activeCount > 0 {
                        Button("暂停全部", systemImage: "pause") {
                            store.pauseAll(localWorkID: localWorkID)
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                    }
                    if summary.pausedCount > 0 {
                        Button("继续全部", systemImage: "play") {
                            store.resumeAll(localWorkID: localWorkID)
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                    }
                    if summary.failedCount > 0 {
                        Button("重试失败", systemImage: "arrow.clockwise") {
                            store.retryFailed(
                                localWorkID: localWorkID,
                                updatedMultimodalOptions: AISubtitlePreferences.shared.multimodalOptions
                            )
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                    }
                }
            }
        }
    }
}
