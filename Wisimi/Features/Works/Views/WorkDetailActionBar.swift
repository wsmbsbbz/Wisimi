import SwiftUI

enum WorkDetailActionMetrics {
    static let controlHeight: CGFloat = 46

    static func secondarySurfaceFill(for colorScheme: ColorScheme) -> Color {
        Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.06)
    }
}

struct WorkDetailPlayerActionBar<TrailingActions: View>: View {
    let player: WorkAudioPlayer
    let work: WorkPresentation
    let onlineWorkID: Int?
    let localWorkID: UUID?
    let tracks: [TrackNode]
    let currentItems: [TrackNode]
    @ViewBuilder let trailingActions: () -> TrailingActions

    var body: some View {
        let isActiveWork = player.isActiveWork(onlineWorkID: onlineWorkID, localWorkID: localWorkID)
        let resumeProgress = player.savedWorkProgress(onlineWorkID: onlineWorkID, localWorkID: localWorkID)
        let initialTarget = WorkDetailPlayTarget.resolve(currentItems: currentItems, tracks: tracks)
        let playState = WorkDetailPrimaryPlayState.resolve(
            isActiveWork: isActiveWork,
            isPlaying: isActiveWork && player.playbackState.wantsPlayback,
            activePosition: isActiveWork ? player.position : 0,
            resumeProgress: resumeProgress,
            hasPlayableTracks: initialTarget != nil
        )

        WorkDetailActionBar(
            playState: playState,
            onPrimaryAction: {
                handlePrimaryAction(state: playState, initialTarget: initialTarget)
            },
            onClearResume: {
                player.clearWorkProgress(onlineWorkID: onlineWorkID, localWorkID: localWorkID)
            },
            trailingActions: trailingActions
        )
    }

    private func handlePrimaryAction(
        state: WorkDetailPrimaryPlayState,
        initialTarget: WorkDetailPlayTarget?
    ) {
        switch state {
        case .active:
            player.togglePlayback()
        case .resume(let progress):
            let didResume = player.resumeWork(
                tracks: tracks,
                work: work,
                onlineWorkID: onlineWorkID,
                progress: progress
            )
            if !didResume, let initialTarget {
                player.play(
                    queue: initialTarget.queue,
                    start: initialTarget.start,
                    siblings: initialTarget.siblings,
                    work: work,
                    onlineWorkID: onlineWorkID
                )
            }
        case .playFromStart:
            if let initialTarget {
                player.play(
                    queue: initialTarget.queue,
                    start: initialTarget.start,
                    siblings: initialTarget.siblings,
                    work: work,
                    onlineWorkID: onlineWorkID
                )
            }
        }
    }
}

struct WorkDetailActionBar<TrailingActions: View>: View {
    let playState: WorkDetailPrimaryPlayState
    let onPrimaryAction: () -> Void
    let onClearResume: () -> Void
    @ViewBuilder let trailingActions: () -> TrailingActions

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 10) {
            primaryPlayButton
            trailingActions()
        }
    }

    private var primaryPlayButton: some View {
        Button(action: onPrimaryAction) {
            HStack(spacing: 6) {
                Image(systemName: playState.symbolName)
                    .font(.subheadline.weight(.semibold))
                    .contentTransition(.identity)

                Text(playState.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)

                if let timestamp = playState.timestampText {
                    Text(timestamp)
                        .font(.subheadline.monospacedDigit())
                        .opacity(0.86)
                        .lineLimit(1)
                }
            }
            .minimumScaleFactor(0.9)
            .foregroundStyle(playState.isEnabled ? .white : .secondary)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: WorkDetailActionMetrics.controlHeight)
            .background(
                playState.isEnabled
                    ? Color.accentColor
                    : WorkDetailActionMetrics.secondarySurfaceFill(for: colorScheme),
                in: .capsule
            )
            .contentShape(.capsule)
        }
        .buttonStyle(PressFeedbackButtonStyle())
        .disabled(!playState.isEnabled)
        .accessibilityLabel(playState.accessibilityLabel)
        .contextMenu {
            if playState.canClearResume {
                Button("清除收听记录", systemImage: "xmark.circle", role: .destructive, action: onClearResume)
            }
        }
    }
}

struct WorkDetailSecondaryPillButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.semibold))

                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .frame(minHeight: WorkDetailActionMetrics.controlHeight)
            .background(
                WorkDetailActionMetrics.secondarySurfaceFill(for: colorScheme),
                in: .capsule
            )
            .contentShape(.capsule)
        }
        .buttonStyle(PressFeedbackButtonStyle())
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(title)
    }
}
