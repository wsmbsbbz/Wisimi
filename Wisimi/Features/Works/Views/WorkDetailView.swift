import SwiftUI

struct WorkDetailView: View {
    let workID: Int
    let client: ASMRClient
    let auth: AuthSession
    let player: WorkAudioPlayer
    let onSearch: (String, String) -> Void
    let onLoginRequired: () -> Void
    let onOpenWork: (WorkReference) -> Void
    var onOpenLocalLibrary: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var downloads = DownloadStore.shared
    @State private var paletteStore = AmbientArtworkPaletteStore()
    @State private var pageState: WorkDetailPageState
    @State private var similarWorks: SimilarWorksState
    @State private var scrollPosition = ScrollPosition()

    init(workID: Int, client: ASMRClient, auth: AuthSession, player: WorkAudioPlayer,
         onSearch: @escaping (String, String) -> Void,
         onLoginRequired: @escaping () -> Void, onOpenWork: @escaping (WorkReference) -> Void,
         onOpenLocalLibrary: (() -> Void)? = nil) {
        self.workID = workID
        self.client = client
        self.auth = auth
        self.player = player
        self.onSearch = onSearch
        self.onLoginRequired = onLoginRequired
        self.onOpenWork = onOpenWork
        self.onOpenLocalLibrary = onOpenLocalLibrary
        _pageState = State(initialValue: WorkDetailPageState(client: client))
        _similarWorks = State(initialValue: SimilarWorksState(workID: workID, client: client))
    }

    var body: some View {
        Group {
            if pageState.isLoading && pageState.work == nil {
                ProgressView("加载详情中...")
            } else if let errorMessage = pageState.errorMessage, pageState.work == nil {
                RetryView(message: errorMessage) {
                    await loadDetail(force: true)
                }
            } else if let work = pageState.work {
                ScrollView {
                    let heroMetrics = DetailHeroMetrics(work: work.presentation)
                    let localSavedWork = downloads.savedWork(id: work.id)
                    let isActiveResumeWork = player.isActiveWork(
                        onlineWorkID: work.id,
                        localWorkID: localSavedWork?.localWorkID
                    )
                    let workResumeProgress = player.savedWorkProgress(
                        onlineWorkID: work.id,
                        localWorkID: localSavedWork?.localWorkID
                    )
                    let currentItems = pageState.currentPath.last?.children ?? pageState.tracks
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 12) {
                            DetailHero(
                                work: work.presentation,
                                metrics: heroMetrics,
                                onSearch: onSearch,
                                onImageLoaded: { url, image in
                                    paletteStore.ingestImage(image, for: url)
                                }
                            )

                            VStack(alignment: .leading, spacing: 6) {
                                WorkDetailPlayerActionBar(
                                    player: player,
                                    work: work.presentation,
                                    onlineWorkID: work.id,
                                    localWorkID: localSavedWork?.localWorkID,
                                    tracks: pageState.tracks,
                                    currentItems: currentItems
                                ) {
                                    reviewAction(for: work)
                                    playlistAction(for: work)
                                }

                                if let markMessage = pageState.markMessage {
                                    Text(markMessage)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
                            }

                            DetailTagsFlow(
                                tagNames: heroMetrics.tagNames,
                                onSearch: onSearch
                            )
                        }

                        if let saved = localSavedWork,
                           let summary = downloads.summary(forLocalWork: saved.localWorkID) {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 12) {
                                    localCopyStatus(summary: summary)
                                    Spacer(minLength: 8)
                                    openLocalCopyButton(localWorkID: saved.localWorkID)
                                }
                                VStack(alignment: .leading, spacing: 10) {
                                    localCopyStatus(summary: summary)
                                    openLocalCopyButton(localWorkID: saved.localWorkID)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                DetailBannerStyle.flatStripBackground(for: colorScheme),
                                in: RoundedRectangle(cornerRadius: DetailBannerStyle.flatStripCornerRadius, style: .continuous)
                            )
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Rectangle()
                                .fill(DetailBannerStyle.hairlineColor)
                                .frame(height: 0.5)

                            TrackBrowserView(
                                work: work.presentation,
                                onlineWork: work,
                                tracks: pageState.tracks,
                                currentPath: $pageState.currentPath,
                                isPathMenuExpanded: $pageState.isPathMenuExpanded,
                                player: player,
                                resumedProgress: isActiveResumeWork ? nil : workResumeProgress,
                                onOpenLocalLibrary: onOpenLocalLibrary
                            )
                        }

                        if let error = pageState.errorMessage {
                            Text("更新失败，保留已加载目录：\(error)")
                                .font(.caption).foregroundStyle(.secondary)
                        }

                        if similarWorks.shouldShowSection {
                            SimilarWorksSection(state: similarWorks, onSelect: onOpenWork, onReposition: {
                                scrollPosition.scrollTo(id: "similar-works", anchor: .top)
                            })
                            .id("similar-works")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 16)
                    .scrollTargetLayout()
                }
                .background {
                    DetailAmbientBackdrop(palette: paletteStore.currentPalette)
                }
                .miniPlayerScrollInset()
                .scrollPosition($scrollPosition)
            } else {
                EmptyStateView {
                    await loadDetail(force: true)
                }
            }
        }
        .navigationTitle("作品详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            let resolvedID = pageState.work?.id ?? workID
            let localWorkID = downloads.savedWork(id: resolvedID)?.localWorkID
            let canClearResume = !player.isActiveWork(onlineWorkID: resolvedID, localWorkID: localWorkID)
                && player.savedWorkProgress(onlineWorkID: resolvedID, localWorkID: localWorkID) != nil
            if canClearResume || localWorkID != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if let localWorkID {
                            Button("打开本地副本", systemImage: "folder") {
                                onOpenWork(.local(localWorkID))
                            }
                        }
                        if canClearResume {
                            Button("清除收听记录", systemImage: "xmark.circle", role: .destructive) {
                                player.clearWorkProgress(onlineWorkID: resolvedID, localWorkID: localWorkID)
                            }
                        }
                    } label: {
                        Label("作品操作", systemImage: "ellipsis.circle")
                    }
                }
            }
        }
        .task {
            await loadDetail(force: false)
        }
        .task(id: pageState.work?.id) {
            guard pageState.work?.id == workID else { return }
            await similarWorks.loadIfNeeded()
        }
        .task(id: pageState.work?.mainCoverURL) {
            paletteStore.loadPalette(for: pageState.work?.mainCoverURL)
        }
        #if DEBUG
        .onChange(of: similarWorks.shouldShowSection) {
            if similarWorks.shouldShowSection, ProcessInfo.processInfo.environment["WISIMI_DEBUG_SCREEN"]?.hasPrefix("similar") == true {
                similarWorks.isExpanded = ProcessInfo.processInfo.environment["WISIMI_DEBUG_SIMILAR_EXPANDED"] == "1"
                if ProcessInfo.processInfo.environment["WISIMI_DEBUG_SIMILAR_TOP"] != "1" {
                    scrollPosition.scrollTo(id: "similar-works", anchor: .top)
                }
            }
        }
        #endif
        .onChange(of: auth.token) {
            Task { await loadDetail(force: true) }
        }
    }

    private func loadDetail(force: Bool) async {
        await pageState.load(workID: workID, token: auth.token, force: force)
    }

    private func localCopyStatus(summary: DownloadSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("已下载 \(summary.completed)/\(summary.total) 个文件到本地", systemImage: "folder.fill")
                .font(.subheadline.weight(.medium))
            if summary.hasUnfinished, !summary.statusText.isEmpty {
                Text(summary.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func openLocalCopyButton(localWorkID: UUID) -> some View {
        Button {
            onOpenWork(.local(localWorkID))
        } label: {
            Text("打开本地作品")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    DetailBannerStyle.flatStripActionFill(for: colorScheme),
                    in: .capsule
                )
                .frame(minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(PressFeedbackButtonStyle())
    }

    private func mark(_ status: ReviewStatus?) {
        guard let token = auth.token else { return }
        Task { await pageState.mark(status, token: token) }
    }

    private func reviewAction(for work: WorkDetail) -> some View {
        ReviewActionButton(
            currentStatus: work.progress,
            isLoggedIn: auth.token != nil,
            isLoading: pageState.isUpdatingMark,
            message: nil,
            style: .compactCircle,
            onLoginRequired: onLoginRequired,
            onStatusSelected: mark
        )
    }

    private func playlistAction(for work: WorkDetail) -> some View {
        PlaylistActionButton(
            workID: work.id,
            client: client,
            token: auth.token,
            style: .compactCircle,
            onLoginRequired: onLoginRequired
        )
    }
}
