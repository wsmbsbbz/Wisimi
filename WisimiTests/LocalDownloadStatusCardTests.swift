import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Wisimi
import WisimiCore

@Suite("LocalDownloadStatusCard")
@MainActor
struct LocalDownloadStatusCardTests {
    private static let cardWidth: CGFloat = 361

    private static func makeTrack(index: Int) -> TrackNode {
        TrackNode(
            type: "audio",
            title: "track-\(index).mp3",
            hash: "hash-\(index)",
            duration: nil,
            children: nil,
            mediaStreamUrl: nil,
            mediaDownloadUrl: nil,
            size: 1_024
        )
    }

    private static func makeSummary(
        downloading: Int = 0,
        paused: Int = 0,
        failed: Int = 0,
        completed: Int = 0,
        workCount: Int = 1,
        knownSize: Bool = true
    ) -> (summary: DownloadSummary, primaryWorkID: UUID) {
        let workIDs = (0..<max(workCount, 1)).map { _ in UUID() }
        var entries: [DownloadEntry] = []
        var nextIndex = 0

        func append(_ count: Int, state: DownloadEntry.State) {
            for _ in 0..<count {
                let workOffset = nextIndex % workIDs.count
                let expected: Int64 = knownSize ? 1_000 : 0
                let received: Int64 = switch state {
                case .completed: expected
                case .downloading: knownSize ? 400 : 200
                case .paused: knownSize ? 200 : 0
                case .failed: 0
                }
                entries.append(
                    DownloadEntry(
                        id: UUID(),
                        key: "key-\(nextIndex)",
                        workID: 1000 + workOffset,
                        localWorkID: workIDs[workOffset],
                        trackID: "track-\(nextIndex)",
                        track: makeTrack(index: nextIndex),
                        relativePath: "track-\(nextIndex).mp3",
                        state: state,
                        received: received,
                        expected: expected
                    )
                )
                nextIndex += 1
            }
        }

        append(completed, state: .completed)
        append(downloading, state: .downloading)
        append(paused, state: .paused)
        append(failed, state: .failed)

        return (DownloadSummary(entries: entries), workIDs[0])
    }

    private static func makeIsolatedStore(root: URL) -> DownloadStore {
        DownloadStore(directory: root, configuration: .ephemeral)
    }

    private static func measure<V: View>(_ view: V, in proposal: CGSize) -> CGSize {
        let host = UIHostingController(rootView: view.dynamicTypeSize(.large))
        return host.sizeThatFits(in: proposal)
    }

    @Test("Every action button hit target meets the 44x44pt minimum across 1, 2, and 3 buttons")
    func actionButtonsMeetMinimumHitTargets() {
        let proposal = CGSize(width: Self.cardWidth, height: 200)

        for style in [DetailBannerStyle.card, .flatStrip] {
            let pauseOnly = Self.measure(
                LocalDownloadStatusCard.ActionsRow(
                    isWorkScoped: false,
                    isDownloading: true,
                    hasPaused: false,
                    hasFailed: false,
                    style: style,
                    isReady: true,
                    onPauseAll: {},
                    onResumeAll: {},
                    onRetryFailed: {}
                ),
                in: proposal
            )
            let resumeOnly = Self.measure(
                LocalDownloadStatusCard.ActionsRow(
                    isWorkScoped: true,
                    isDownloading: false,
                    hasPaused: true,
                    hasFailed: false,
                    style: style,
                    isReady: true,
                    onPauseAll: {},
                    onResumeAll: {},
                    onRetryFailed: {}
                ),
                in: proposal
            )
            let retryOnly = Self.measure(
                LocalDownloadStatusCard.ActionsRow(
                    isWorkScoped: true,
                    isDownloading: false,
                    hasPaused: false,
                    hasFailed: true,
                    style: style,
                    isReady: true,
                    onPauseAll: {},
                    onResumeAll: {},
                    onRetryFailed: {}
                ),
                in: proposal
            )
            let twoButtons = Self.measure(
                LocalDownloadStatusCard.ActionsRow(
                    isWorkScoped: false,
                    isDownloading: true,
                    hasPaused: true,
                    hasFailed: false,
                    style: style,
                    isReady: true,
                    onPauseAll: {},
                    onResumeAll: {},
                    onRetryFailed: {}
                ),
                in: proposal
            )
            let threeButtons = Self.measure(
                LocalDownloadStatusCard.ActionsRow(
                    isWorkScoped: true,
                    isDownloading: true,
                    hasPaused: true,
                    hasFailed: true,
                    style: style,
                    isReady: true,
                    onPauseAll: {},
                    onResumeAll: {},
                    onRetryFailed: {}
                ),
                in: proposal
            )

            for single in [pauseOnly, resumeOnly, retryOnly] {
                #expect(single.width >= 44)
                #expect(single.height >= 44)
            }
            #expect(twoButtons.width >= 88)
            #expect(twoButtons.height >= 44)
            #expect(twoButtons.width - pauseOnly.width >= 44)
            #expect(threeButtons.width >= 132)
            #expect(threeButtons.height >= 44)
            #expect(threeButtons.width - twoButtons.width >= 44)
        }
    }

    @Test("Two-digit concurrent counts fit on 361pt card width without truncation alongside 3 action buttons")
    func twoDigitCountsFitWithoutTruncationOn361ptCard() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = Self.makeIsolatedStore(root: root)
        defer { store.closeForCheck() }

        let (mixedTwoDigit, workID) = Self.makeSummary(
            downloading: 12,
            paused: 10,
            failed: 15,
            completed: 12,
            workCount: 12
        )
        let (maxTwoDigit, _) = Self.makeSummary(
            downloading: 99,
            paused: 99,
            failed: 99,
            completed: 99,
            workCount: 99
        )

        #expect(mixedTwoDigit.statusText == "12 个下载中 · 10 个已暂停 · 15 个失败")
        #expect(mixedTwoDigit.completionText == "已下载 12/49 个文件")
        #expect(mixedTwoDigit.unfinishedWorkCount == 12)
        #expect(maxTwoDigit.statusText == "99 个下载中 · 99 个已暂停 · 99 个失败")

        let detailContentWidth = Self.cardWidth - 2 * LocalDownloadStatusCard.Layout.horizontalInset
        let unconstrainedProposal = CGSize(width: 1_000, height: 100)

        for summary in [mixedTwoDigit, maxTwoDigit] {
            let naturalStatusSize = Self.measure(
                LocalDownloadStatusCard.DetailBand.statusTextLabel(summary.statusText).fixedSize(),
                in: unconstrainedProposal
            )
            #expect(naturalStatusSize.width > 0)
            #expect(naturalStatusSize.width <= detailContentWidth)
        }

        let threeButtonsWidth = Self.measure(
            LocalDownloadStatusCard.ActionsRow(
                isWorkScoped: true,
                isDownloading: true,
                hasPaused: true,
                hasFailed: true,
                style: .card,
                isReady: true,
                onPauseAll: {},
                onResumeAll: {},
                onRetryFailed: {}
            ),
            in: CGSize(width: Self.cardWidth, height: 200)
        ).width

        for (style, isWorkScoped) in [(DetailBannerStyle.card, false), (.flatStrip, true)] {
            let iconWidth = LocalDownloadStatusCard.leadingIconSize(for: style)
            let availableHeaderTitleWidth = Self.cardWidth
                - LocalDownloadStatusCard.Layout.horizontalInset
                - LocalDownloadStatusCard.Layout.actionTrailingInset
                - iconWidth
                - 2 * LocalDownloadStatusCard.Layout.headerSpacing
                - threeButtonsWidth

            let naturalHeaderSize = Self.measure(
                LocalDownloadStatusCard.HeaderTitle(isWorkScoped: isWorkScoped, summary: mixedTwoDigit).fixedSize(),
                in: unconstrainedProposal
            )
            #expect(naturalHeaderSize.width > 0)
            #expect(naturalHeaderSize.width <= availableHeaderTitleWidth)

            let cardSize = Self.measure(
                LocalDownloadStatusCard(
                    summary: mixedTwoDigit,
                    downloads: store,
                    localWorkID: isWorkScoped ? workID : nil,
                    style: style
                ),
                in: CGSize(width: Self.cardWidth, height: 400)
            )
            let detailSize = Self.measure(
                LocalDownloadStatusCard.DetailBand(
                    summary: mixedTwoDigit,
                    isWorkScoped: isWorkScoped,
                    style: style
                ),
                in: CGSize(width: Self.cardWidth, height: 200)
            )
            #expect(abs(cardSize.width - Self.cardWidth) < 1)
            let minimumTwoBandHeight = LocalDownloadStatusCard.Layout.actionHitTarget
                + detailSize.height
                + LocalDownloadStatusCard.Layout.bandSpacing
                + LocalDownloadStatusCard.Layout.topInset
                + LocalDownloadStatusCard.Layout.bottomInsetWithDetail
                - 1
            #expect(cardSize.height >= minimumTwoBandHeight)
        }
    }

    @Test("Card height and detail band geometry stay stable across 1, 2, and 3 visible buttons")
    func layoutStaysStableAcrossOneTwoAndThreeButtons() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = Self.makeIsolatedStore(root: root)
        defer { store.closeForCheck() }

        let proposal = CGSize(width: Self.cardWidth, height: 400)
        let detailProposal = CGSize(width: Self.cardWidth, height: 200)

        for knownSize in [true, false] {
            let (oneButtonSummary, workID) = Self.makeSummary(
                downloading: 10,
                completed: 4,
                knownSize: knownSize
            )
            let (twoButtonSummary, _) = Self.makeSummary(
                downloading: 10,
                paused: 10,
                completed: 4,
                knownSize: knownSize
            )
            let (threeButtonSummary, _) = Self.makeSummary(
                downloading: 10,
                paused: 10,
                failed: 10,
                completed: 4,
                knownSize: knownSize
            )

            for (style, scopedWorkID) in [(DetailBannerStyle.card, nil as UUID?), (.flatStrip, workID)] {
                let cardSizes = [oneButtonSummary, twoButtonSummary, threeButtonSummary].map { summary in
                    Self.measure(
                        LocalDownloadStatusCard(
                            summary: summary,
                            downloads: store,
                            localWorkID: scopedWorkID,
                            style: style
                        ),
                        in: proposal
                    )
                }
                let detailSizes = [oneButtonSummary, twoButtonSummary, threeButtonSummary].map { summary in
                    Self.measure(
                        LocalDownloadStatusCard.DetailBand(
                            summary: summary,
                            isWorkScoped: scopedWorkID != nil,
                            style: style
                        ),
                        in: detailProposal
                    )
                }

                for size in cardSizes {
                    #expect(abs(size.width - Self.cardWidth) < 1)
                }
                #expect(abs(cardSizes[0].height - cardSizes[1].height) < 1)
                #expect(abs(cardSizes[1].height - cardSizes[2].height) < 1)

                for detail in detailSizes {
                    #expect(abs(detail.width - Self.cardWidth) < 1)
                }
                #expect(abs(detailSizes[0].height - detailSizes[1].height) < 1)
                #expect(abs(detailSizes[1].height - detailSizes[2].height) < 1)
            }
        }
    }

    @Test("Card lays out cleanly without actions when all entries are completed")
    func cardWithoutActionsMaintainsMinimumHeaderHeight() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = Self.makeIsolatedStore(root: root)
        defer { store.closeForCheck() }

        let (completedOnly, workID) = Self.makeSummary(completed: 5, knownSize: false)
        #expect(completedOnly.statusText.isEmpty)
        #expect(completedOnly.progress == nil)

        let size = Self.measure(
            LocalDownloadStatusCard(
                summary: completedOnly,
                downloads: store,
                localWorkID: workID,
                style: .flatStrip
            ),
            in: CGSize(width: Self.cardWidth, height: 400)
        )
        #expect(abs(size.width - Self.cardWidth) < 1)
        #expect(size.height >= LocalDownloadStatusCard.Layout.actionHitTarget)
    }
}
