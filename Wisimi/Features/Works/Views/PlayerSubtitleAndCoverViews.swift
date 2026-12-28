import SwiftUI
import WisimiCore

struct PlayerMainContent: View {
    let player: WorkAudioPlayer
    @Binding var isShowingSubtitles: Bool
    var palette: AmbientPalette = .duskFallback
    var onImageLoaded: ((URL, UIImage) -> Void)?
    let openWorkDetail: () -> Void
    let openSubtitleSheet: (AISubtitleTaskMode) -> Void

    var body: some View {
        Group {
            if isShowingSubtitles {
                SubtitleListView(
                    player: player,
                    palette: palette,
                    hideSubtitles: { withAnimation(.easeOut(duration: 0.2)) { isShowingSubtitles = false } },
                    openWorkDetail: openWorkDetail,
                    openSubtitleSheet: openSubtitleSheet
                )
            } else {
                PlayerCoverContent(
                    player: player,
                    isShowingSubtitles: $isShowingSubtitles,
                    palette: palette,
                    onImageLoaded: onImageLoaded
                )
            }
        }
    }
}

struct PlayerCoverContent: View {
    let player: WorkAudioPlayer
    @Binding var isShowingSubtitles: Bool
    var palette: AmbientPalette = .duskFallback
    var onImageLoaded: ((URL, UIImage) -> Void)?

    private var subtitleChipLabel: String? {
        guard !player.subtitles.isEmpty else { return nil }
        if player.activeSubtitleSource == .aiGenerated {
            return player.hasBilingualSubtitles ? "AI 双语字幕" : "AI 字幕"
        }
        return player.hasBilingualSubtitles ? "双语字幕" : "内嵌字幕"
    }

    var body: some View {
        GeometryReader { proxy in
            let inset: CGFloat = 8
            let coverWidth = min(max(proxy.size.width - inset * 2, 0), max(proxy.size.height - 136, 0) * 4 / 3, 420)
            let coverSize = CGSize(width: coverWidth, height: coverWidth * 3 / 4)

            VStack(spacing: 20) {
                Spacer(minLength: 0)

                Button {
                    withAnimation(.easeOut(duration: 0.2)) { isShowingSubtitles = true }
                } label: {
                    CoverImage(url: player.coverURL, cornerRadius: 22, size: coverSize, onImageLoaded: onImageLoaded)
                        .shadow(color: .black.opacity(0.45), radius: 28, y: 14)
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 6) {
                    Text(player.currentTrack?.title ?? "未播放")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Color(RGBColor.foregroundLight))
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)
                        .copyContextMenu(player.currentTrack?.title ?? "未播放", label: "文件名")
                    if !player.circleName.isEmpty {
                        Text(player.circleName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.white.opacity(0.62))
                            .lineLimit(1)
                            .copyContextMenu(player.circleName, label: "社团名称")
                    }
                    if subtitleChipLabel != nil || player.queueItems.count > 1 {
                        HStack(spacing: 8) {
                            if let label = subtitleChipLabel {
                                Button {
                                    withAnimation(.easeOut(duration: 0.2)) { isShowingSubtitles = true }
                                } label: {
                                    Label(label, systemImage: "captions.bubble")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color(palette.accent))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color(palette.accent).opacity(0.14), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                            if player.queueItems.count > 1 {
                                Text("第 \(player.currentIndex + 1)/\(player.queueItems.count) 轨")
                                    .font(.caption2.weight(.medium)).monospacedDigit()
                                    .foregroundStyle(Color.white.opacity(0.68))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.08), in: Capsule())
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, inset)

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct SubtitleListView: View {
    let player: WorkAudioPlayer
    var palette: AmbientPalette = .duskFallback
    let hideSubtitles: () -> Void
    let openWorkDetail: () -> Void
    let openSubtitleSheet: (AISubtitleTaskMode) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var aiSubtitles = AISubtitleStore.shared
    @State private var isFollowingCurrentSubtitle = true
    @State private var returnToCurrentFeedbackToken = 0
    @State private var hitTestTracker = SubtitleListHitTestTracker()

    private var showsReturnToCurrentButton: Bool {
        SubtitleScrollPolicy.shouldShowReturnToCurrentButton(isFollowing: isFollowingCurrentSubtitle, isSubtitleListEmpty: player.subtitles.isEmpty)
    }

    private var localTrackJob: AISubtitleJob? {
        guard let localWorkID = player.workReference?.localID, let track = player.currentTrack else { return nil }
        return aiSubtitles.matchingUnfinishedJob(localWorkID: localWorkID, track: track)
    }

    private var showsToolbar: Bool {
        SubtitleToolbarView.shouldShow(for: player, hasActiveJob: localTrackJob != nil)
    }

    private var showsGenerationStrip: Bool {
        localTrackJob != nil && !player.subtitles.isEmpty
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                SubtitleToolbarView(
                    availableSources: player.availableSubtitleSources,
                    activeSource: player.activeSubtitleSource,
                    header: player.activeSubtitleHeader,
                    palette: palette,
                    canTranslateOriginal: !player.hasBilingualSubtitles
                        && player.activeSubtitleSource == .original
                        && localTrackJob == nil,
                    isVisible: showsToolbar,
                    onSelectSource: { player.selectSubtitleSource($0) },
                    onTranslate: { openSubtitleSheet(.translateExistingSubtitle) }
                )

                if let job = localTrackJob, showsGenerationStrip {
                    let matchingPreview = player.activeSubtitlePreview?.jobID == job.id ? player.activeSubtitlePreview : nil
                    SubtitleGenerationStrip(
                        job: job,
                        preview: matchingPreview,
                        isDisplayingPreview: player.isDisplayingActivePreview && matchingPreview != nil,
                        position: player.position,
                        palette: palette,
                        onPause: { aiSubtitles.pause(jobID: job.id) },
                        onResume: { aiSubtitles.resume(jobID: job.id) },
                        onSkip: { aiSubtitles.skipFailedSegmentAndResume(jobID: job.id) },
                        onCancel: { aiSubtitles.cancel(jobID: job.id) }
                    )
                }

                ZStack {
                    Color.clear

                    if player.subtitles.isEmpty {
                        emptySubtitleContent
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                let subtitles = player.subtitles
                                let activeIndex = player.currentSubtitleIndex.flatMap { subtitles.indices.contains($0) ? $0 : nil }
                                let currentID = activeIndex.map { subtitles[$0].id }
                                let previousID = activeIndex.flatMap { $0 > 0 ? subtitles[$0 - 1].id : nil }
                                let nextID = activeIndex.flatMap { $0 + 1 < subtitles.count ? subtitles[$0 + 1].id : nil }
                                ForEach(subtitles) { subtitle in
                                    SubtitleRow(
                                        subtitle: subtitle,
                                        displayMode: player.subtitleDisplayMode,
                                        isCurrent: subtitle.id == currentID,
                                        isNeighbor: subtitle.id == previousID || subtitle.id == nextID,
                                        hitTestTracker: hitTestTracker
                                    ) { player.seek(to: subtitle) }
                                }

                                if let job = localTrackJob, player.isDisplayingActivePreview,
                                   let preview = player.activeSubtitlePreview, preview.jobID == job.id {
                                    SubtitleFrontierFooterRow(job: job, preview: preview, position: player.position)
                                }
                            }
                            .padding(.top, 24)
                            .padding(.bottom, showsReturnToCurrentButton ? 64 : 32)
                        }
                        .id(player.activeSubtitleSource)
                        .transition(.opacity)
                        .mask {
                            VStack(spacing: 0) {
                                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 24)
                                Color.black
                                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 32)
                            }
                        }
                        .onScrollPhaseChange { oldPhase, newPhase in
                            let oldKind = Self.mapScrollPhase(oldPhase)
                            let newKind = Self.mapScrollPhase(newPhase)
                            hitTestTracker.recordScrollPhaseChange(from: oldKind, to: newKind)
                            let nextFollowing = SubtitleScrollPolicy.nextIsFollowing(isFollowing: isFollowingCurrentSubtitle, newPhase: newKind)
                            if nextFollowing != isFollowingCurrentSubtitle { isFollowingCurrentSubtitle = nextFollowing }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(.rect)
                .coordinateSpace(.named("subtitle-list"))
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.35)
                        .exclusively(before: SpatialTapGesture())
                        .onEnded { result in
                            guard case .second(let value) = result,
                                  hitTestTracker.shouldHideSubtitles(
                                      at: value.location,
                                      hasSubtitles: !player.subtitles.isEmpty,
                                      isActiveSubtitle: { id in player.subtitles.contains { $0.id == id } }
                                  ) else { return }
                            hideSubtitles()
                        }
                )
                .overlay(alignment: .bottom) {
                    if showsReturnToCurrentButton {
                        Button {
                            isFollowingCurrentSubtitle = true
                            returnToCurrentFeedbackToken += 1
                            scrollToCurrentSubtitle(with: proxy)
                        } label: {
                            Label("回到当前句", systemImage: "scope")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color(RGBColor.foregroundLight))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background { Capsule().fill(.ultraThinMaterial).overlay { Capsule().fill(Color.white.opacity(0.14)) } }
                                .overlay { Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1) }
                                .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
                        }
                        .buttonStyle(PressFeedbackButtonStyle())
                        .accessibilityIdentifier("player-return-to-current")
                        .padding(.bottom, 14)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                        .sensoryFeedback(.selection, trigger: returnToCurrentFeedbackToken)
                    }
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 1.0), value: showsReturnToCurrentButton)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: player.activeSubtitleSource)
            .task {
                isFollowingCurrentSubtitle = true
                await Task.yield()
                scrollToCurrentSubtitle(with: proxy, animated: false)
            }
            .onChange(of: player.currentTrack?.id) { resetAndScrollToCurrent(with: proxy) }
            .onChange(of: player.activeSubtitleSource) { resetAndScrollToCurrent(with: proxy) }
            .onChange(of: player.subtitles.isEmpty) { wasEmpty, isEmpty in
                if isEmpty {
                    hitTestTracker.clearSubtitleFrames()
                } else if wasEmpty {
                    resetAndScrollToCurrent(with: proxy, clearFrames: false)
                }
            }
            .onChange(of: player.currentSubtitleIndex) {
                guard isFollowingCurrentSubtitle else { return }
                scrollToCurrentSubtitle(with: proxy)
            }
        }
    }

    private func resetAndScrollToCurrent(with proxy: ScrollViewProxy, clearFrames: Bool = true) {
        isFollowingCurrentSubtitle = true
        if clearFrames { hitTestTracker.resetForSourceChange() }
        Task { @MainActor in
            await Task.yield()
            scrollToCurrentSubtitle(with: proxy, animated: false)
        }
    }

    @ViewBuilder
    private var emptySubtitleContent: some View {
        let errorColor = Color(RGBColor(r: 1, g: 142.0 / 255.0, b: 130.0 / 255.0))
        VStack(spacing: 14) {
            if player.workReference?.localID != nil, let track = player.currentTrack, track.playbackURL != nil {
                if let job = localTrackJob {
                    let display = job.displayState
                    Label(display.shortStatusText, systemImage: "captions.bubble")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(RGBColor.foregroundLight))
                    if job.status.isActive {
                        ProgressView(value: job.progress)
                            .tint(Color(palette.accent))
                            .frame(maxWidth: 220)
                    }
                    if let stageDetail = job.activeStageDetail {
                        Text(stageDetail)
                            .font(.caption)
                            .foregroundStyle(Color.white.opacity(0.62))
                            .monospacedDigit()
                            .multilineTextAlignment(.center)
                    }
                    if let error = display.detailMessage {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(errorColor)
                            .multilineTextAlignment(.center)
                    }
                    HStack(spacing: 10) {
                        if job.status.isActive {
                            emptyPillButton("暂停", tint: Color(RGBColor.foregroundLight)) { aiSubtitles.pause(jobID: job.id) }
                        } else if job.status == .paused || job.status == .failed {
                            emptyPillButton(job.status == .failed ? "重试" : "继续", tint: Color(palette.accent), emphasized: true) { aiSubtitles.resume(jobID: job.id) }
                        }
                        if job.status == .failed, job.canSkipFailedUnit {
                            emptyPillButton(job.skipFailedUnitTitle, tint: Color(RGBColor.foregroundLight)) { aiSubtitles.skipFailedSegmentAndResume(jobID: job.id) }
                        }
                        emptyPillButton("取消", tint: errorColor, role: .destructive) { aiSubtitles.cancel(jobID: job.id) }
                    }
                } else {
                    Text(player.isNarrationEnabled ? "暂无字幕，生成后将自动开启 AI 语音旁白" : "暂无字幕")
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(0.68))
                        .multilineTextAlignment(.center)
                    emptyPillButton("AI 生成字幕", systemImage: "captions.bubble", tint: Color(palette.accent), emphasized: true) { openSubtitleSheet(.transcribeAudio) }
                }
            } else {
                Text(player.isNarrationEnabled ? "暂无字幕，下载至本地后可生成 AI 字幕与旁白" : "暂无字幕")
                    .font(.subheadline)
                    .foregroundStyle(Color.white.opacity(0.68))
                    .multilineTextAlignment(.center)
                emptyPillButton("前往作品详情", systemImage: "arrow.down.circle", tint: Color(palette.accent), action: openWorkDetail)
            }
        }
        .padding(20)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("subtitle-list")) } action: { hitTestTracker.setEmptyActionFrame($0) }
        .onDisappear { hitTestTracker.setEmptyActionFrame(.null) }
    }

    private func emptyPillButton(_ title: String, systemImage: String? = nil, tint: Color, emphasized: Bool = false, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Group {
                if let systemImage { Label(title, systemImage: systemImage) } else { Text(title) }
            }
            .font(.subheadline.weight(emphasized ? .semibold : .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .background(tint.opacity(emphasized ? 0.16 : 0.10), in: Capsule())
            .overlay { Capsule().stroke(tint.opacity(emphasized ? 0.34 : 0.22), lineWidth: 1) }
            .contentShape(.capsule)
        }
        .buttonStyle(PressFeedbackButtonStyle())
    }

    private static func mapScrollPhase(_ phase: ScrollPhase) -> SubtitleScrollPhaseKind {
        switch phase {
        case .idle: .idle
        case .interacting: .interacting
        case .decelerating: .decelerating
        case .animating, .tracking: .animating
        @unknown default: .animating
        }
    }

    private func scrollToCurrentSubtitle(with proxy: ScrollViewProxy, animated: Bool = true) {
        guard let targetID = player.currentSubtitle?.id ?? SubtitleScrollPolicy.returnID(at: player.position, in: player.subtitles) else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(targetID, anchor: .center) }
        } else {
            proxy.scrollTo(targetID, anchor: .center)
        }
    }
}

struct SubtitleToolbarView: View {
    let availableSources: [SubtitleSourceKind]
    let activeSource: SubtitleSourceKind
    let header: AISubtitleVTTHeader?
    var palette: AmbientPalette = .duskFallback
    let canTranslateOriginal: Bool
    let isVisible: Bool
    let onSelectSource: (SubtitleSourceKind) -> Void
    let onTranslate: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var sourceIndicatorNamespace

    static func shouldShow(for player: WorkAudioPlayer, hasActiveJob: Bool = false) -> Bool {
        guard player.workReference?.localID != nil, !player.subtitles.isEmpty else { return false }
        return player.availableSubtitleSources.count > 1
            || player.activeSubtitleHeader != nil
            || (!hasActiveJob && !player.hasBilingualSubtitles && player.activeSubtitleSource == .original)
    }

    var body: some View {
        if isVisible {
            HStack(spacing: 8) {
                sourceControls
                Spacer(minLength: 4)
                if let header {
                    Text(header.badgeSummary)
                        .font(.caption2)
                        .foregroundStyle(Color.white.opacity(0.55))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityIdentifier("subtitle-vtt-metadata")
                }
                modeOrTranslateControls
            }
            .padding(.horizontal, 6)
            .padding(.top, 4)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var sourceControls: some View {
        if availableSources.count > 1 {
            HStack(spacing: 2) {
                ForEach(availableSources, id: \.self) { source in
                    let isSelected = activeSource == source
                    Button {
                        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 1.0)) {
                            onSelectSource(source)
                        }
                    } label: {
                        Text(source.displayName)
                            .font(.caption.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? Color(RGBColor.foregroundLight) : Color.white.opacity(0.62))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background {
                                if isSelected {
                                    Capsule()
                                        .fill(Color.white.opacity(0.24))
                                        .matchedGeometryEffect(id: "subtitle-source-pill", in: sourceIndicatorNamespace)
                                }
                            }
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(Color.white.opacity(0.10), in: Capsule())
            .sensoryFeedback(.selection, trigger: activeSource)
        } else {
            Text("原配字幕")
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.white.opacity(0.62))
        }
    }

    @ViewBuilder
    private var modeOrTranslateControls: some View {
        if canTranslateOriginal {
            Button(action: onTranslate) {
                Label("译为中文", systemImage: "character.bubble")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(palette.accent))
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 32)
                    .background(Color(palette.accent).opacity(0.15), in: Capsule())
                    .overlay { Capsule().stroke(Color(palette.accent).opacity(0.30), lineWidth: 1) }
                    .contentShape(.capsule)
            }
            .buttonStyle(PressFeedbackButtonStyle())
        }
    }
}

struct SubtitleRow: View {
    let subtitle: SubtitleLine
    let displayMode: SubtitleDisplayMode
    let isCurrent: Bool
    let isNeighbor: Bool
    let hitTestTracker: SubtitleListHitTestTracker
    let seek: () -> Void

    private var primaryFont: Font { isCurrent ? .title3.weight(.bold) : .headline.weight(.semibold) }
    private var primaryColor: Color { isCurrent ? Color(RGBColor.foregroundLight) : Color.white.opacity(isNeighbor ? 0.46 : 0.28) }
    private var originalColor: Color { isCurrent ? Color.white.opacity(0.76) : Color.white.opacity(isNeighbor ? 0.32 : 0.20) }

    var body: some View {
        let bilingualTranslated = displayMode == .bilingual ? subtitle.translatedText.flatMap { $0.isEmpty ? nil : $0 } : nil
        Button(action: seek) {
            VStack(alignment: .leading, spacing: 5) {
                Text(bilingualTranslated ?? subtitle.displayText(for: displayMode))
                    .font(primaryFont)
                    .foregroundStyle(primaryColor)
                    .shadow(color: isCurrent ? .black.opacity(0.25) : .clear, radius: isCurrent ? 12 : 0, y: isCurrent ? 2 : 0)
                if bilingualTranslated != nil {
                    Text(subtitle.originalText)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(originalColor)
                }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 10)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .copyContextMenu(subtitle.displayText(for: displayMode), label: "字幕")
        .accessibilityValue(isCurrent ? "当前字幕" : "")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("subtitle-list")) } action: { hitTestTracker.setSubtitleFrame($0, for: subtitle.id) }
        .onDisappear { hitTestTracker.removeSubtitleFrame(for: subtitle.id) }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor
final class SubtitleListHitTestTracker {
    static let scrollTapCooldown: TimeInterval = 0.15

    private var subtitleFrames: [UUID: CGRect] = [:]
    private var emptyActionFrame: CGRect = .null
    private(set) var isUserScrolling = false
    private var lastScrollEndedAt = Date.distantPast

    func setSubtitleFrame(_ frame: CGRect, for id: UUID) { subtitleFrames[id] = Self.isValidHitRect(frame) ? frame : nil }
    func removeSubtitleFrame(for id: UUID) { subtitleFrames.removeValue(forKey: id) }
    func clearSubtitleFrames() { subtitleFrames.removeAll() }
    func setEmptyActionFrame(_ frame: CGRect) { emptyActionFrame = Self.isValidHitRect(frame) ? frame : .null }

    func recordScrollPhaseChange(from oldPhase: SubtitleScrollPhaseKind, to newPhase: SubtitleScrollPhaseKind, now: Date = Date()) {
        isUserScrolling = SubtitleScrollPolicy.nextIsUserScrolling(wasUserScrolling: isUserScrolling, newPhase: newPhase)
        if oldPhase != .idle && newPhase == .idle { lastScrollEndedAt = now }
    }

    func resetForSourceChange() {
        subtitleFrames.removeAll()
        isUserScrolling = false
    }

    func shouldHideSubtitles(at location: CGPoint, hasSubtitles: Bool, isActiveSubtitle: (UUID) -> Bool = { _ in true }, now: Date = Date()) -> Bool {
        guard !isUserScrolling, now.timeIntervalSince(lastScrollEndedAt) > Self.scrollTapCooldown else { return false }
        guard hasSubtitles else { return !emptyActionFrame.contains(location) }
        var staleIDs: [UUID] = []
        var hitActiveRow = false
        for (id, frame) in subtitleFrames where frame.contains(location) {
            if isActiveSubtitle(id) {
                hitActiveRow = true
                break
            }
            staleIDs.append(id)
        }
        staleIDs.forEach { subtitleFrames.removeValue(forKey: $0) }
        return !hitActiveRow
    }

    private static func isValidHitRect(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isEmpty && !rect.isInfinite && rect.origin.x.isFinite && rect.origin.y.isFinite && rect.size.width.isFinite && rect.size.height.isFinite
    }
}
