import SwiftUI
import UniformTypeIdentifiers
import WisimiCore

struct LocalWorksView: View {
    let library: LocalWorkLibrary
    let catalog: any WorkCatalog
    let refreshID: Int?
    var importTrigger: Int = 0
    let openWork: (WorkReference) -> Void

    @State private var downloads = DownloadStore.shared
    @State private var aiSubtitles = AISubtitleStore.shared
    @State private var pageState = PagedState<WorkCardSummary>()
    @State private var unreadableCount = 0
    @State private var totalBytes: Int64 = 0
    @State private var scrollPosition = ScrollPosition()
    @State private var showsPicker = false
    @State private var confirmsImport = false
    @State private var plan: LocalImportPlan?
    @State private var importTask: Task<Void, Never>?
    @State private var syncTask: Task<Void, Never>?
    @State private var importStatus: String?
    @State private var importError: String?
    @State private var isShowingAIQueueSheet = false

    var body: some View {
        let globalSummary = DownloadSummary(entries: downloads.entries)
        let aiSummary = aiSubtitles.summary()
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                storageSummary

                if let importStatus {
                    HStack {
                        ProgressView(importStatus)
                        Spacer()
                        Button("取消") { importTask?.cancel() }
                            .frame(minHeight: 44)
                    }
                }

                if globalSummary.hasUnfinished {
                    LocalDownloadStatusCard(summary: globalSummary, downloads: downloads)
                }

                if aiSummary.hasVisibleActivity {
                    AISubtitleCompactBanner(summary: aiSummary, store: aiSubtitles) {
                        isShowingAIQueueSheet = true
                    }
                }

                if let aiNotice = aiSubtitles.noticeMessage {
                    DismissibleNoticeCard(message: aiNotice, autoDismissSeconds: 4) {
                        aiSubtitles.noticeMessage = nil
                    }
                }

                if let downloadMessage = downloads.message {
                    DismissibleNoticeCard(message: downloadMessage, isError: true) {
                        downloads.message = nil
                    }
                }

                if unreadableCount > 0 {
                    Text("有 \(unreadableCount) 部作品无法读取。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                PagedWorksContent(
                    works: pageState.items,
                    pagination: pageState.pagination,
                    currentPage: pageState.currentPage,
                    isLoading: pageState.isLoading || (pageState.pagination == nil && pageState.errorMessage == nil),
                    errorMessage: pageState.errorMessage,
                    loadingTitle: "读取本地作品…",
                    onRetry: { await load(pageState.requestedPage, refresh: true) },
                    onPageChanged: { number in await load(number, scrollToTop: true) },
                    onSelect: openWork,
                    emptyContent: {
                        if unreadableCount == 0 {
                            ContentUnavailableView(
                                "还没有本地作品",
                                systemImage: "folder",
                                description: Text("从「文件」导入，或在在线作品详情中选择文件下载。")
                            )
                        }
                    }
                )
                .id(pageState.currentPage)
            }
            .padding(16)
        }
        .miniPlayerScrollInset()
        .scrollPosition($scrollPosition)
        .task(id: refreshID) {
            if refreshID != nil {
                await load(pageState.currentPage, refresh: pageState.pagination != nil)
                triggerPendingDLsiteSync()
            }
        }
        .onChange(of: downloads.catalogRevision) {
            Task { await load(pageState.currentPage, refresh: true) }
        }
        .onChange(of: aiSubtitles.revision) {
            Task { await load(pageState.currentPage, refresh: true) }
        }
        .onChange(of: importTrigger) {
            if importTask == nil {
                showsPicker = true
            }
        }
        .refreshable {
            await load(pageState.currentPage, refresh: true)
            triggerPendingDLsiteSync()
        }
        .fileImporter(isPresented: $showsPicker, allowedContentTypes: [.folder], onCompletion: inspectSelection)
        .alert("导入作品副本", isPresented: $confirmsImport, presenting: plan) { plan in
            Button("复制并导入") { runImportTask("正在复制作品…") { try await importWork(plan) } }
            Button("取消", role: .cancel) { self.plan = nil }
        } message: { plan in
            let size = ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file)
            Text("\(plan.title)预计占用 \(size)。导入后可离线播放，原文件会保留。")
        }
        .alert("导入失败", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(importError ?? "")
        }
        .sheet(isPresented: $isShowingAIQueueSheet) {
            AISubtitleQueueSheet(store: aiSubtitles)
        }
    }

    @ViewBuilder
    private var storageSummary: some View {
        if let pagination = pageState.pagination, pagination.totalCount > 0 {
            let sizeText = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            Text("共 \(pagination.totalCount) 部 · 占用 \(sizeText)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func load(_ number: Int, refresh: Bool = false, scrollToTop: Bool = false) async {
        var loadedResult: WorkCatalogPage?
        let didApply = await pageState.load(page: number) {
            let result = try await catalog.page(number, pageSize: 12, refresh: refresh)
            loadedResult = result
            return PagedResponse(items: result.works, pagination: result.pagination)
        }
        guard didApply, let loadedResult else { return }
        unreadableCount = loadedResult.unreadableCount
        totalBytes = loadedResult.totalBytes
        if scrollToTop || pageState.currentPage != number {
            scrollPosition.scrollTo(edge: .top)
        }
    }

    private func inspectSelection(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            runImportTask("正在读取文件夹…") {
                plan = try await library.inspect(url)
                try Task.checkCancellation()
                confirmsImport = true
            }
        case .failure(let error):
            importError = error.userFacingMessage
        }
    }

    private func importWork(_ plan: LocalImportPlan) async throws {
        _ = try await library.importWork(plan)
        await load(1, scrollToTop: true)
        triggerPendingDLsiteSync()
    }

    private func triggerPendingDLsiteSync() {
        guard syncTask == nil else { return }
        syncTask = Task {
            defer { syncTask = nil }
            let updated = await library.syncPendingDLsiteMetadataIfNeeded()
            guard updated, !Task.isCancelled else { return }
            await load(pageState.currentPage)
        }
    }

    private func runImportTask(_ status: String, operation: @escaping @MainActor () async throws -> Void) {
        guard importTask == nil else { return }
        importStatus = status
        importTask = Task {
            defer { importTask = nil; importStatus = nil }
            do {
                try await operation()
            } catch is CancellationError {
            } catch {
                importError = error.userFacingMessage
            }
        }
    }
}

private struct LocalDownloadStatusCard: View {
    let summary: DownloadSummary
    let downloads: DownloadStore
    var localWorkID: UUID?

    private var isWorkScoped: Bool { localWorkID != nil }

    var body: some View {
        InfoCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Label(isWorkScoped ? "文件下载" : "后台下载", systemImage: "arrow.down.circle")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 8)
                    Text(isWorkScoped ? summary.completionText : "\(summary.unfinishedWorkCount) 部未完成")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if !summary.statusText.isEmpty {
                    Text(summary.statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let progress = summary.progress {
                    ProgressView(value: progress)
                        .accessibilityLabel("\(isWorkScoped ? "作品下载进度" : "总下载进度") \(Int((progress * 100).rounded()))%")
                } else if summary.count(.downloading) > 0 {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("部分文件大小未知")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                ChipFlowLayout(spacing: 8) {
                    if summary.count(.downloading) > 0 {
                        Button(isWorkScoped ? "暂停全部" : "全部暂停", systemImage: "pause") {
                            downloads.pauseAll(localWorkID: localWorkID)
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                    }
                    if summary.count(.paused) > 0 {
                        Button(isWorkScoped ? "继续全部" : "全部继续", systemImage: "play") {
                            downloads.resumeAll(localWorkID: localWorkID)
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                    }
                    if summary.count(.failed) > 0 {
                        Button(isWorkScoped ? "重试失败项" : "重试失败", systemImage: "arrow.clockwise") {
                            downloads.retryFailed(localWorkID: localWorkID)
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                    }
                }
                .disabled(!downloads.isReady)
            }
        }
    }
}

struct LocalWorkDetailView: View {
    let id: UUID
    let source: WorkSource
    let player: WorkAudioPlayer
    var onOpenOnlineWork: ((Int) -> Void)?
    let onDeleted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var downloads = DownloadStore.shared
    @State private var aiSubtitles = AISubtitleStore.shared
    @State private var loaded: SourceWork?
    @State private var currentPath: [TrackNode] = []
    @State private var isPathMenuExpanded = false
    @State private var loadError: String?
    @State private var deleteError: String?
    @State private var confirmsRemoval = false
    @State private var isRemoving = false
    @State private var pendingEntriesDeletion: [DownloadEntry] = []
    @State private var subtitleSheetContext: AISubtitleSheetContext?
    @State private var isShowingAIQueueSheet = false

    private var onlineWorkID: Int? {
        loaded?.onlineWorkID ?? downloads.savedWork(localWorkID: id)?.work.id
    }

    var body: some View {
        Group {
            if let loaded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        DetailHero(work: loaded.work)
                        if let onlineID = onlineWorkID {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 12) {
                                    onlineSourceLabel(onlineID)
                                    Spacer(minLength: 8)
                                    onlineDetailButton(onlineID)
                                }
                                VStack(alignment: .leading, spacing: 8) {
                                    onlineSourceLabel(onlineID)
                                    onlineDetailButton(onlineID)
                                }
                            }
                            .padding(.horizontal, 4)
                        }
                        if let warning = loaded.metadataWarning {
                            Text(warning).font(.footnote).foregroundStyle(.secondary)
                        }
                        if let summary = downloads.summary(forLocalWork: id), summary.hasUnfinished {
                            LocalDownloadStatusCard(summary: summary, downloads: downloads, localWorkID: id)
                        }
                        let aiSummary = aiSubtitles.summary(forLocalWork: id)
                        let visibleIDs = Set((currentPath.last?.children ?? loaded.tracks).map(\.id))
                        if aiSummary.shouldShowWorkDetailBanner(visibleTrackIDs: visibleIDs) {
                            AISubtitleCompactBanner(summary: aiSummary, localWorkID: id, store: aiSubtitles) {
                                isShowingAIQueueSheet = true
                            }
                        }
                        let candidates = playableCandidates(in: loaded.tracks)
                        let incompleteCount = candidates.filter(\.needsCompletion).count
                        let subtitleActionTitle: String? = candidates.isEmpty
                            ? nil
                            : (incompleteCount > 0 ? "AI 字幕" : "管理字幕")
                        InfoCard {
                            TrackBrowserView(
                                work: loaded.work,
                                tracks: loaded.tracks,
                                currentPath: $currentPath,
                                isPathMenuExpanded: $isPathMenuExpanded,
                                player: player,
                                localWorkID: id,
                                downloadManagedWorkID: onlineWorkID != nil ? id : nil,
                                onDeleteEntries: { entries in pendingEntriesDeletion = entries },
                                onRequestAISubtitle: { track, forcedMode in
                                    openSubtitleSheet(for: loaded, selectedTracks: [track], forcedMode: forcedMode)
                                },
                                onBatchAISubtitleSelection: { selectedTracks in
                                    openSubtitleSheet(for: loaded, selectedTracks: selectedTracks, forcedMode: nil)
                                },
                                batchSubtitleActionTitle: subtitleActionTitle,
                                onOpenBatchAISubtitle: subtitleActionTitle == nil ? nil : {
                                    openSubtitleSheet(for: loaded, selectedTracks: nil, forcedMode: nil)
                                }
                            )
                        }
                    }
                    .padding()
                }
                .miniPlayerScrollInset()
            } else if let loadError {
                RetryView(message: loadError) { await load() }
            } else {
                ProgressView("加载详情中…")
            }
        }
        .navigationTitle("本地作品")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("删除本地副本", systemImage: "trash", role: .destructive) { confirmsRemoval = true }
                } label: {
                    Label("作品操作", systemImage: "ellipsis.circle")
                }
                .disabled(loaded == nil || isRemoving)
            }
        }
        .confirmationDialog("删除本地副本？", isPresented: $confirmsRemoval, titleVisibility: .visible) {
            Button("删除本地副本", role: .destructive) { Task { await remove() } }
        } message: {
            Text(onlineWorkID != nil
                 ? "将取消未完成的下载并删除已下载的文件，可在在线详情中重新下载。"
                 : "将删除 Wisimi 中导入的文件，原文件会保留。")
        }
        .confirmationDialog(
            pendingEntriesDeletion.count == 1
                ? "删除文件「\(pendingEntriesDeletion[0].track.title)」？"
                : "删除所选的 \(pendingEntriesDeletion.count) 个文件？",
            isPresented: Binding(
                get: { !pendingEntriesDeletion.isEmpty },
                set: { if !$0 { pendingEntriesDeletion = [] } }
            ),
            titleVisibility: .visible
        ) {
            Button(pendingEntriesDeletion.count == 1 ? "删除文件" : "删除 \(pendingEntriesDeletion.count) 个文件", role: .destructive) {
                let entries = pendingEntriesDeletion
                pendingEntriesDeletion = []
                Task { await deleteEntries(entries) }
            }
        } message: {
            Text("将取消下载或删除本地文件；如已无剩余文件，作品也会一并移除。")
        }
        .alert("删除失败", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
        .task {
            await aiSubtitles.loadRecordsIfNeeded(for: id)
            if loaded == nil { await load() }
            #if DEBUG
            if ProcessInfo.processInfo.environment["WISIMI_DEBUG_SCREEN"] == "ai-subtitle-sheet",
               let loaded,
               subtitleSheetContext == nil {
                openSubtitleSheet(for: loaded, selectedTracks: nil, forcedMode: nil)
            }
            #endif
        }
        .onChange(of: downloads.catalogRevision) {
            guard loaded != nil, !isRemoving else { return }
            Task { await reloadPreservingPath() }
        }
        .onChange(of: aiSubtitles.revision) {
            guard loaded != nil, !isRemoving else { return }
            Task {
                await aiSubtitles.loadRecordsIfNeeded(for: id)
                await reloadPreservingPath()
            }
        }
        .sheet(item: $subtitleSheetContext) { context in
            AISubtitleSheet(context: context, store: aiSubtitles)
                .presentationDetents([.large])
        }
        .sheet(isPresented: $isShowingAIQueueSheet) {
            AISubtitleQueueSheet(localWorkID: id, store: aiSubtitles)
        }
    }

    private func onlineSourceLabel(_ onlineID: Int) -> some View {
        Label("来自 asmr.one · RJ\(String(onlineID))", systemImage: "arrow.down.circle")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func onlineDetailButton(_ onlineID: Int) -> some View {
        if let onOpenOnlineWork {
            Button("查看在线详情") { onOpenOnlineWork(onlineID) }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
    }

    private func load() async {
        loadError = nil
        do {
            let work = try await source.loadWork(.local(id))
            try Task.checkCancellation()
            currentPath = work.tracks.defaultDirectoryPath
            loaded = work
        } catch is CancellationError {
        } catch {
            loadError = error.userFacingMessage
        }
    }

    private func reloadPreservingPath() async {
        if onlineWorkID != nil, downloads.savedWork(localWorkID: id) == nil {
            return
        }
        do {
            let previousIDs = currentPath.map(\.id)
            let work = try await source.loadWork(.local(id))
            try Task.checkCancellation()
            currentPath = work.tracks.resolvingDirectoryPath(ids: previousIDs) ?? work.tracks.defaultDirectoryPath
            loaded = work
        } catch {}
    }

    private func playableCandidates(in tracks: [TrackNode]) -> [AISubtitleCandidate] {
        let records = aiSubtitles.recordsByWork[id] ?? [:]
        return AISubtitleCandidate.collect(in: tracks, records: records)
    }

    private func openSubtitleSheet(
        for work: SourceWork,
        selectedTracks: [TrackNode]?,
        forcedMode: AISubtitleTaskMode?
    ) {
        let subtitleSelection = selectedTracks?.filter(\.isSubtitle) ?? []
        let candidates: [AISubtitleCandidate]
        if forcedMode == .translateExistingSubtitle, !subtitleSelection.isEmpty {
            candidates = subtitleSelection.map {
                AISubtitleCandidate(track: $0, existingSubtitleURL: $0.downloadSourceURL, aiRecord: nil)
            }
        } else {
            candidates = playableCandidates(in: work.tracks)
        }
        guard !candidates.isEmpty else { return }
        let preselected: Set<String>
        let isBatchMode: Bool
        if let selectedTracks {
            preselected = Set(selectedTracks.map(\.id))
            isBatchMode = selectedTracks.count > 1
        } else {
            let incomplete = Set(candidates.filter(\.needsCompletion).map(\.id))
            preselected = incomplete.isEmpty ? [] : incomplete
            isBatchMode = true
        }
        subtitleSheetContext = AISubtitleSheetContext(
            localWorkID: id,
            workTitle: work.work.title,
            candidates: candidates,
            preselectedTrackIDs: preselected,
            isBatchMode: isBatchMode,
            forcedMode: forcedMode
        )
    }

    private func deleteEntries(_ entries: [DownloadEntry]) async {
        guard !entries.isEmpty else { return }
        downloads.message = nil
        downloads.remove(Set(entries.map(\.id)))
        if let error = downloads.message {
            deleteError = error
            downloads.message = nil
            return
        }
        await aiSubtitles.removeSubtitlesForDeletedTracks(localWorkID: id, tracks: entries.map(\.track))
        for entry in entries {
            player.removeLocalWorkFromPlayback(id, trackID: entry.trackID)
        }
        if downloads.savedWork(localWorkID: id) == nil {
            do {
                try await source.library.remove(id)
                onDeleted()
                dismiss()
            } catch {
                deleteError = error.userFacingMessage
            }
        } else {
            await source.library.refreshSubtitleAvailability(for: id)
            await source.library.invalidateCatalog()
            await reloadPreservingPath()
        }
    }

    private func remove() async {
        guard !isRemoving else { return }
        isRemoving = true
        defer { isRemoving = false }
        do {
            aiSubtitles.cancelJobs(forLocalWork: id)
            if downloads.savedWork(localWorkID: id) != nil {
                downloads.removeWork(localWorkID: id)
            }
            try await source.library.remove(id)
            player.removeLocalWorkFromPlayback(id)
            onDeleted()
            dismiss()
        } catch {
            deleteError = error.userFacingMessage
        }
    }
}
