import SwiftUI
import WisimiCore

struct WorkResumeSection: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let progress: WorkPlaybackProgress?
    let isActiveWork: Bool
    let onResume: (WorkPlaybackProgress) -> Void
    let onClear: () -> Void

    static func containerAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.34, bounce: 0)
    }

    @ViewBuilder
    var body: some View {
        if !isActiveWork, let progress {
            WorkResumeCard(
                progress: progress,
                onResume: { onResume(progress) },
                onClear: onClear
            )
            .transition(
                reduceMotion
                    ? .opacity
                    : .opacity.combined(with: .scale(scale: 0.98, anchor: .top))
            )
        }
    }
}

struct WorkResumeCard: View {
    let progress: WorkPlaybackProgress
    let onResume: () -> Void
    let onClear: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(progress.trackTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(progress.formattedSummary)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: onResume) {
                    Label("继续", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .accessibilityLabel("继续播放 \(progress.trackTitle)，\(progress.formattedSummary)")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            GeometryReader { proxy in
                Rectangle()
                    .fill(.quaternary)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(.tint)
                            .frame(width: proxy.size.width * progress.progressFraction)
                    }
            }
            .frame(height: 3)
            .accessibilityHidden(true)
        }
        .background(.thinMaterial, in: .rect(cornerRadius: 16))
        .clipShape(.rect(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .stroke(.quaternary, lineWidth: 1)
        }
        .contextMenu {
            Button("清除收听记录", systemImage: "xmark.circle", role: .destructive, action: onClear)
        }
    }
}

extension View {
    func workResumeToolbarMenu(isVisible: Bool, onClear: @escaping () -> Void) -> some View {
        toolbar {
            if isVisible {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("清除收听记录", systemImage: "xmark.circle", role: .destructive, action: onClear)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .accessibilityLabel("更多操作")
                    }
                }
            }
        }
    }
}
