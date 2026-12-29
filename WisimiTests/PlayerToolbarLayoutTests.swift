import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Wisimi
import WisimiCore

@Suite("Player Toolbar Layout")
@MainActor
struct PlayerToolbarLayoutTests {
    private static func makeIsolatedPlayer() throws -> (player: WorkAudioPlayer, defaults: UserDefaults, suite: String) {
        let suite = "wisimi.player-toolbar-test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let snapshotStore = PlaybackSnapshotStore(defaults: defaults, key: "snapshot")
        let source = WorkSource(client: ASMRClient(), library: .shared)
        let player = WorkAudioPlayer(
            source: source,
            narrationSettings: AINarrationSettings(),
            snapshotStore: snapshotStore
        )
        return (player, defaults, suite)
    }

    @Test("Twelve-character CJK circle name fits inside iPhone 16 Pro two-button trailing slot without truncation")
    func twelveCharCircleNameFitsTwoButtonSlotWithoutTruncation() {
        let twelveCharCircleName = "深夜声音艺术制作工坊社团"
        #expect(twelveCharCircleName.count == 12)

        let fullBarProposal = CGSize(width: 402, height: 44)
        let twoButtonPrincipalProposal = CGSize(width: 210, height: 44)
        let legacyThreeButtonPrincipalWidth: CGFloat = 150

        let host = UIHostingController(rootView: PlayerToolbarTitle(circleName: twelveCharCircleName))
        let intrinsic = host.sizeThatFits(in: fullBarProposal)
        let inTwoButtonSlot = host.sizeThatFits(in: twoButtonPrincipalProposal)

        #expect(intrinsic.width > legacyThreeButtonPrincipalWidth)
        #expect(inTwoButtonSlot.width <= twoButtonPrincipalProposal.width)
        #expect(abs(inTwoButtonSlot.width - intrinsic.width) < 1)
        #expect(inTwoButtonSlot.height > 0)
        #expect(inTwoButtonSlot.height <= 44)
    }

    @Test("Toolbar title hugs compact intrinsic width for short names and clamps long names on one line")
    func titleHugsShortNamesAndClampsLongNamesWithoutWrapping() {
        let fullBarProposal = CGSize(width: 402, height: 44)
        let constrainedProposal = CGSize(width: 210, height: 44)

        let shortHost = UIHostingController(rootView: PlayerToolbarTitle(circleName: "静夜工坊"))
        let shortSize = shortHost.sizeThatFits(in: fullBarProposal)

        let longName = String(repeating: "深夜声音艺术制作工坊", count: 4)
        let longHost = UIHostingController(rootView: PlayerToolbarTitle(circleName: longName))
        let longSize = longHost.sizeThatFits(in: constrainedProposal)

        #expect(shortSize.width > 0)
        #expect(shortSize.width < 120)
        #expect(shortSize.height > 0)
        #expect(shortSize.height <= 44)
        #expect(longSize.width <= constrainedProposal.width)
        #expect(longSize.height > 0)
        #expect(longSize.height <= 44)
        #expect(abs(longSize.height - shortSize.height) < 1)
    }

    @Test("Toolbar title trims whitespace and falls back to default player label when empty")
    func titleTrimsWhitespaceAndFallsBack() {
        #expect(PlayerToolbarTitle(circleName: "").displayTitle == "播放器")
        #expect(PlayerToolbarTitle(circleName: "   \n\t  ").displayTitle == "播放器")
        #expect(PlayerToolbarTitle(circleName: " 静夜工坊 ").displayTitle == "静夜工坊")
    }

    @Test("Consolidated options menu updates icon and accessibility value for repeat and sleep timer states")
    func optionsMenuReflectsRepeatAndSleepTimerStates() {
        #expect(PlayerToolbarOptionsMenu.iconName(repeatMode: .sequential, sleepTimer: .off) == "ellipsis")
        #expect(PlayerToolbarOptionsMenu.iconName(repeatMode: .singleTrack, sleepTimer: .off) == "repeat.1")
        #expect(PlayerToolbarOptionsMenu.iconName(repeatMode: .singleTrack, sleepTimer: .endOfTrack) == "moon.zzz.fill")

        let deadline = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(PlayerToolbarOptionsMenu.iconName(repeatMode: .sequential, sleepTimer: .deadline(deadline)) == "moon.zzz.fill")

        #expect(
            PlayerToolbarOptionsMenu.accessibilityStatus(repeatMode: .sequential, sleepTimer: .off) == "顺序播放，未定时"
        )
        #expect(
            PlayerToolbarOptionsMenu.accessibilityStatus(repeatMode: .singleTrack, sleepTimer: .endOfTrack) == "单曲循环，本曲结束时停止"
        )
        let deadlineStatus = PlayerToolbarOptionsMenu.accessibilityStatus(
            repeatMode: .sequential,
            sleepTimer: .deadline(deadline)
        )
        #expect(deadlineStatus.hasPrefix("顺序播放，将在 "))
        #expect(deadlineStatus.hasSuffix(" 停止"))
    }

    @Test("Toolbar accessibility handles are distinct and keep verify-wisimi contracts intact")
    func toolbarAccessibilityHandlesRemainUnambiguous() {
        let identifiers = [
            PlayerView.ToolbarAccessibility.titleIdentifier,
            PlayerView.ToolbarAccessibility.subtitlesIdentifier,
            PlayerView.ToolbarAccessibility.optionsIdentifier
        ]
        #expect(Set(identifiers).count == identifiers.count)
        #expect(identifiers.allSatisfy { !$0.isEmpty })
        #expect(PlayerView.ToolbarAccessibility.subtitlesIdentifier == "player-subtitles")
        #expect(PlayerView.ToolbarAccessibility.optionsLabel == "播放选项")

        #expect(PlayerView.subtitleToggleTitle(isShowingSubtitles: false) == "字幕")
        #expect(PlayerView.subtitleToggleIcon(isShowingSubtitles: false) == "captions.bubble")
        #expect(PlayerView.subtitleToggleTitle(isShowingSubtitles: true) == "返回画面")
        #expect(PlayerView.subtitleToggleIcon(isShowingSubtitles: true) == "rectangle.on.rectangle")
    }

    @Test("Consolidated options menu renders as a compact icon control")
    func optionsMenuStaysCompactIconSized() throws {
        let (player, defaults, suite) = try Self.makeIsolatedPlayer()
        defer { defaults.removePersistentDomain(forName: suite) }

        let proposal = CGSize(width: 200, height: 44)
        let iconMenuHost = UIHostingController(
            rootView: PlayerToolbarOptionsMenu(
                player: player,
                openWorkDetail: {},
                openAISettings: {}
            )
        )
        let textMenuHost = UIHostingController(
            rootView: Menu("播放选项") {
                Button("作品详情") {}
            }
        )
        let iconSize = iconMenuHost.sizeThatFits(in: proposal)
        let textSize = textMenuHost.sizeThatFits(in: proposal)

        #expect(iconSize.width > 0)
        #expect(iconSize.width < textSize.width)
        #expect(iconSize.height > 0)
        #expect(iconSize.height <= 44)
    }
}
