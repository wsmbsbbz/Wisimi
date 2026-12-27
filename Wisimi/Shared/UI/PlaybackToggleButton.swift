import SwiftUI
import WisimiCore

struct PlaybackToggleButton: View {
    let state: PlaybackState
    var isCompact = false
    let action: () -> Void

    private static let darkSlateIcon = RGBColor(r: 18.0 / 255.0, g: 32.0 / 255.0, b: 42.0 / 255.0)

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(circleFill)
                    .frame(width: diameter, height: diameter)
                    .shadow(
                        color: isCompact ? .clear : .black.opacity(0.28),
                        radius: isCompact ? 0 : 14,
                        y: isCompact ? 0 : 6
                    )

                Image(systemName: symbol)
                    .font(isCompact ? .subheadline.weight(.semibold) : .title.weight(.semibold))
                    .foregroundStyle(iconStyle)
                    .contentTransition(.identity)
                    .offset(x: opticalOffsetX)
            }
            .frame(minWidth: max(diameter, 44), minHeight: max(diameter, 44))
            .contentShape(.circle)
        }
        .buttonStyle(PressFeedbackButtonStyle())
        .accessibilityLabel(state.wantsPlayback ? "暂停" : "播放")
        .accessibilityValue(state == .preparing ? "正在准备播放" : "")
    }

    private var diameter: CGFloat {
        isCompact ? 34 : 68
    }

    private var circleFill: Color {
        isCompact
            ? Color.white.opacity(0.18)
            : Color(RGBColor.foregroundLight).opacity(0.94)
    }

    private var iconStyle: Color {
        isCompact ? .white : Color(Self.darkSlateIcon)
    }

    private var symbol: String {
        state.wantsPlayback ? "pause.fill" : "play.fill"
    }

    private var opticalOffsetX: CGFloat {
        guard !state.wantsPlayback else { return 0 }
        return isCompact ? 1 : 2
    }
}

struct PressFeedbackButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .opacity(configuration.isPressed && reduceMotion ? 0.7 : 1)
            .animation(
                reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.22, bounce: 0.15),
                value: configuration.isPressed
            )
    }
}
