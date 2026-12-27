import SwiftUI
import WisimiCore

struct PlayerQueueSheet: View {
    let player: WorkAudioPlayer
    var palette: AmbientPalette = .duskFallback

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var editMode: EditMode = .inactive

    private var currentItem: PlaybackQueueItem? {
        player.currentQueueItem
    }

    private var upcomingStartIndex: Int {
        guard player.queueItems.indices.contains(player.currentIndex) else {
            return player.queueItems.count
        }
        return min(player.currentIndex + 1, player.queueItems.count)
    }

    private var upcomingItems: [PlaybackQueueItem] {
        guard upcomingStartIndex < player.queueItems.count else { return [] }
        return Array(player.queueItems[upcomingStartIndex...])
    }

    private var historyItems: [PlaybackQueueItem] {
        guard player.currentIndex > 0, !player.queueItems.isEmpty else { return [] }
        return Array(player.queueItems.prefix(min(player.currentIndex, player.queueItems.count)))
    }

    private var hasUpcomingItems: Bool {
        player.currentIndex + 1 < player.queueItems.count
    }

    private var canEditQueue: Bool {
        !upcomingItems.isEmpty || !historyItems.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            sheetHeader

            if player.queueItems.isEmpty {
                emptyState
            } else {
                queueList
                bottomActionBar
            }
        }
        .background { sheetBackground }
        .environment(\.editMode, $editMode)
        .onChange(of: player.queueItems.isEmpty) { _, isEmpty in
            if isEmpty {
                editMode = .inactive
            }
        }
        .onChange(of: canEditQueue) { _, editable in
            if !editable {
                editMode = .inactive
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var sheetBackground: some View {
        ZStack {
            Color(palette.base)
            LinearGradient(
                colors: [
                    Color(palette.primary).opacity(reduceTransparency ? 0.85 : 0.45),
                    Color(palette.base)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if !reduceTransparency {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .opacity(0.32)
            }
        }
        .ignoresSafeArea()
    }

    private var sheetHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            Text("播放列表")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)

            Spacer(minLength: 8)

            Button {
                dismiss()
            } label: {
                Text("完成")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.white.opacity(0.14), in: Capsule())
                    .overlay {
                        Capsule()
                            .stroke(Color.white.opacity(0.2), lineWidth: 1)
                    }
            }
            .buttonStyle(PressFeedbackButtonStyle())
            .accessibilityLabel("完成")
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 12)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("播放列表为空", systemImage: "list.bullet")
                .foregroundStyle(.white)
        } description: {
            Text("长按任意作品中的音轨或文件夹，可选择「下一首播放」或「加入播放列表」。")
                .foregroundStyle(Color.white.opacity(0.68))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var queueList: some View {
        let upcoming = upcomingItems
        let history = historyItems
        return List {
            if let currentItem {
                Section {
                    nowPlayingCard(for: currentItem)
                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 8, trailing: 20))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .deleteDisabled(true)
                        .moveDisabled(true)
                } header: {
                    Text("正在播放")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.white.opacity(0.65))
                        .textCase(nil)
                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                }
            }

            Section {
                if upcoming.isEmpty {
                    Text("暂无待播曲目")
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(0.45))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 10)
                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 8, trailing: 20))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .deleteDisabled(true)
                        .moveDisabled(true)
                } else {
                    ForEach(upcoming) { item in
                        queueTrackRow(item: item, isHistory: false)
                            .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                    .onMove { offsets, destination in
                        moveUpcomingItems(fromOffsets: offsets, toOffset: destination, in: upcoming)
                    }
                    .onDelete { offsets in
                        deleteItems(at: offsets, from: upcoming)
                    }
                }
            } header: {
                upcomingSectionHeader(count: upcoming.count)
                    .textCase(nil)
                    .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 6, trailing: 20))
            }

            if !history.isEmpty {
                Section {
                    ForEach(history) { item in
                        queueTrackRow(item: item, isHistory: true)
                            .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                    .onDelete { offsets in
                        deleteItems(at: offsets, from: history)
                    }
                } header: {
                    Text("已播过（\(history.count)）")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.white.opacity(0.5))
                        .textCase(nil)
                        .listRowInsets(EdgeInsets(top: 10, leading: 20, bottom: 6, trailing: 20))
                }
            }
        }
        .listStyle(.grouped)
        .listSectionSpacing(8)
        .contentMargins(.top, 0, for: .scrollContent)
        .scrollContentBackground(.hidden)
    }

    private func nowPlayingCard(for item: PlaybackQueueItem) -> some View {
        HStack(spacing: 12) {
            CoverImage(url: item.coverURL, cornerRadius: 8, size: CGSize(width: 56, height: 42))

            VStack(alignment: .leading, spacing: 3) {
                Text(item.track.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)

                let subtitle = nowPlayingSubtitle(for: item)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.72))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            QueueWaveformIcon(
                color: Color(palette.accent),
                isAnimating: player.playbackState == .playing
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            Color(palette.accent).opacity(0.14),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color(palette.accent).opacity(0.32), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("正在播放：\(item.track.title)")
    }

    private func upcomingSectionHeader(count: Int) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text("接下来播放（\(count)）")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(Color.white.opacity(0.68))

            Spacer(minLength: 8)

            repeatModeTogglePill
        }
    }

    private var repeatModeTogglePill: some View {
        let isSingleTrack = player.repeatMode == .singleTrack
        return Button {
            player.cycleRepeatMode()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: player.repeatMode.systemImageName)
                    .font(.caption.weight(.semibold))
                Text(player.repeatMode.displayName)
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(isSingleTrack ? Color(palette.accent) : Color.white.opacity(0.84))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                isSingleTrack ? Color(palette.accent).opacity(0.18) : Color.white.opacity(0.10),
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .stroke(
                        isSingleTrack ? Color(palette.accent).opacity(0.42) : Color.white.opacity(0.16),
                        lineWidth: 1
                    )
            }
        }
        .buttonStyle(PressFeedbackButtonStyle())
        .sensoryFeedback(.selection, trigger: player.repeatMode)
        .accessibilityLabel("循环模式：\(player.repeatMode.displayName)")
        .accessibilityHint("点击切换顺序播放或单曲循环")
    }

    private func queueTrackRow(item: PlaybackQueueItem, isHistory: Bool) -> some View {
        Button {
            guard !editMode.isEditing else { return }
            player.jumpToQueueItem(id: item.id)
        } label: {
            HStack(spacing: 12) {
                CoverImage(url: item.coverURL, cornerRadius: 8, size: CGSize(width: 56, height: 42))
                    .opacity(isHistory ? 0.72 : 1)

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.track.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.white.opacity(isHistory ? 0.68 : 0.94))
                        .lineLimit(2)

                    Text(item.workTitle)
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(isHistory ? 0.48 : 0.6))
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if let duration = item.track.duration {
                    Text(PlayerTimelineIndex.formatPlaybackTime(duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.white.opacity(isHistory ? 0.45 : 0.58))
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private var bottomActionBar: some View {
        let coralTint = Color.red.mix(with: .orange, by: 0.25).mix(with: .white, by: 0.16)
        let isEditing = editMode.isEditing

        return HStack(spacing: 12) {
            Button {
                withAnimation {
                    editMode = isEditing ? .inactive : .active
                }
            } label: {
                Label(isEditing ? "完成编辑" : "编辑顺序", systemImage: isEditing ? "checkmark" : "arrow.up.arrow.down")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(
                        (canEditQueue || isEditing) ? .white : Color.white.opacity(0.38)
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(
                        Color.white.opacity(isEditing ? 0.22 : (canEditQueue ? 0.12 : 0.06)),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.white.opacity(isEditing ? 0.34 : 0.16), lineWidth: 1)
                    }
            }
            .buttonStyle(PressFeedbackButtonStyle())
            .disabled(!canEditQueue && !isEditing)

            Button(role: .destructive) {
                withAnimation {
                    player.clearUpcomingQueueItems()
                }
            } label: {
                Label("清空待播", systemImage: "trash")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(hasUpcomingItems ? coralTint : coralTint.opacity(0.36))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(
                        coralTint.opacity(hasUpcomingItems ? 0.16 : 0.06),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(coralTint.opacity(hasUpcomingItems ? 0.34 : 0.12), lineWidth: 1)
                    }
            }
            .buttonStyle(PressFeedbackButtonStyle())
            .disabled(!hasUpcomingItems)
            .accessibilityHint("保留当前正在播放的曲目，清空后续待播列表")
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 16)
        .background {
            Color(palette.base).opacity(reduceTransparency ? 1 : 0.86)
                .ignoresSafeArea(edges: .bottom)
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 1)
        }
    }

    private func nowPlayingSubtitle(for item: PlaybackQueueItem) -> String {
        [item.workTitle, item.circleName]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private func moveUpcomingItems(
        fromOffsets offsets: IndexSet,
        toOffset destination: Int,
        in snapshot: [PlaybackQueueItem]
    ) {
        let base = upcomingStartIndex
        let queue = player.queueItems
        guard base < queue.count else { return }

        let movedIDs = offsets.compactMap { snapshot.indices.contains($0) ? snapshot[$0].id : nil }
        guard !movedIDs.isEmpty else { return }

        let liveOffsets = IndexSet(movedIDs.compactMap { id in
            guard let index = queue.firstIndex(where: { $0.id == id }), index >= base else { return nil }
            return index
        })
        guard !liveOffsets.isEmpty else { return }

        let liveDestination: Int
        if destination < snapshot.count,
           let anchorIndex = queue.firstIndex(where: { $0.id == snapshot[destination].id }),
           anchorIndex >= base {
            liveDestination = anchorIndex
        } else {
            liveDestination = queue.count
        }
        player.moveQueueItems(fromOffsets: liveOffsets, toOffset: liveDestination)
    }

    private func deleteItems(at offsets: IndexSet, from items: [PlaybackQueueItem]) {
        let ids = offsets.compactMap { items.indices.contains($0) ? items[$0].id : nil }
        for id in ids {
            player.removeQueueItem(id: id)
        }
    }
}

private struct QueueWaveformIcon: View {
    let color: Color
    let isAnimating: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false

    private var shouldAnimate: Bool {
        isAnimating && !reduceMotion
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 2.5) {
            bar(restingHeight: 7, activeHeight: 14, duration: 0.48)
            bar(restingHeight: 14, activeHeight: 7, duration: 0.62)
            bar(restingHeight: 10, activeHeight: 16, duration: 0.54)
        }
        .frame(width: 16, height: 16, alignment: .bottom)
        .onAppear {
            isPulsing = shouldAnimate
        }
        .onChange(of: shouldAnimate) { _, active in
            isPulsing = active
        }
        .accessibilityHidden(true)
    }

    private func bar(restingHeight: CGFloat, activeHeight: CGFloat, duration: Double) -> some View {
        Capsule()
            .fill(color)
            .frame(width: 3, height: isPulsing ? activeHeight : restingHeight)
            .animation(
                shouldAnimate
                    ? .easeInOut(duration: duration).repeatForever(autoreverses: true)
                    : .easeOut(duration: 0.2),
                value: isPulsing
            )
    }
}
