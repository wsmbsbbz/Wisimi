import Foundation
import Testing
@testable import Wisimi
import WisimiCore

@Suite("AISubtitleQueueBulkAction")
struct AISubtitleQueueToolbarTests {
    private static func makeJob(
        localWorkID: UUID = UUID(),
        trackID: String = UUID().uuidString,
        status: AISubtitleJobStatus,
        pauseReason: AISubtitlePauseReason? = nil,
        errorMessage: String? = nil
    ) -> AISubtitleJob {
        AISubtitleJob(
            id: UUID(),
            localWorkID: localWorkID,
            workTitle: "测试作品",
            trackID: trackID,
            trackKey: "key-\(trackID)",
            trackTitle: "01.mp3",
            audioURLString: "file:///tmp/01.mp3",
            existingSubtitleURLString: nil,
            duration: 60,
            mode: .transcribeAudio,
            sourceLanguage: .japanese,
            translateToChinese: true,
            asrEngine: .appleOffline,
            translationEngine: .appleOffline,
            status: status,
            pauseReason: pauseReason,
            progress: status == .completed ? 1 : 0.4,
            errorMessage: errorMessage,
            degradedCueCount: 0,
            hasIntermediateTranscript: false,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    private static func makeIsolatedStore(root: URL) -> AISubtitleStore {
        AISubtitleStore(
            storage: AISubtitleStorage(directory: root.appendingPathComponent("Subtitles")),
            backgroundExecutor: NoOpSubtitleBackgroundExecutor(),
            queueURL: root.appendingPathComponent("AISubtitleQueue.json"),
            isAppBackgroundedProvider: { false },
            networkReadinessProvider: { true },
            activeProviderIDProvider: { .openRouter }
        )
    }

    @Test("Resolves zero, one, or two bulk actions across all queue states with active > failed > paused > queued priority")
    func availableActionsAcrossStates() {
        #expect(AISubtitleQueueBulkAction.available(for: AISubtitleSummary(jobs: [])).isEmpty)

        for runningStatus in [AISubtitleJobStatus.preparing, .transcribing, .translating] {
            let runningOnly = AISubtitleSummary(jobs: [Self.makeJob(status: runningStatus)])
            #expect(AISubtitleQueueBulkAction.available(for: runningOnly) == [.pauseAll])
        }

        let activeAndCompleted = AISubtitleSummary(jobs: [
            Self.makeJob(status: .transcribing),
            Self.makeJob(status: .completed)
        ])
        #expect(AISubtitleQueueBulkAction.available(for: activeAndCompleted) == [.pauseAll, .clearFinished])

        let mixedAll = AISubtitleSummary(jobs: [
            Self.makeJob(status: .preparing),
            Self.makeJob(status: .queued),
            Self.makeJob(status: .failed, errorMessage: "失败"),
            Self.makeJob(status: .paused, pauseReason: .userInitiated),
            Self.makeJob(status: .completed)
        ])
        #expect(AISubtitleQueueBulkAction.available(for: mixedAll) == [.pauseAll, .clearFinished])

        let failedOnly = AISubtitleSummary(jobs: [Self.makeJob(status: .failed, errorMessage: "失败")])
        #expect(AISubtitleQueueBulkAction.available(for: failedOnly) == [.retryFailed])

        let failedAndPaused = AISubtitleSummary(jobs: [
            Self.makeJob(status: .failed, errorMessage: "失败"),
            Self.makeJob(status: .paused, pauseReason: .userInitiated)
        ])
        #expect(AISubtitleQueueBulkAction.available(for: failedAndPaused) == [.retryFailed])

        let failedAndCompleted = AISubtitleSummary(jobs: [
            Self.makeJob(status: .failed, errorMessage: "失败"),
            Self.makeJob(status: .completed)
        ])
        #expect(AISubtitleQueueBulkAction.available(for: failedAndCompleted) == [.retryFailed, .clearFinished])

        let pausedOnly = AISubtitleSummary(jobs: [
            Self.makeJob(status: .paused, pauseReason: .userInitiated),
            Self.makeJob(status: .paused, pauseReason: .systemSuspended)
        ])
        #expect(AISubtitleQueueBulkAction.available(for: pausedOnly) == [.resumeAll])

        let pausedAndCompleted = AISubtitleSummary(jobs: [
            Self.makeJob(status: .paused, pauseReason: .systemSuspended),
            Self.makeJob(status: .completed)
        ])
        #expect(AISubtitleQueueBulkAction.available(for: pausedAndCompleted) == [.resumeAll, .clearFinished])

        let queuedOnly = AISubtitleSummary(jobs: [Self.makeJob(status: .queued)])
        #expect(AISubtitleQueueBulkAction.available(for: queuedOnly) == [.pauseAll])

        let queuedAndCompleted = AISubtitleSummary(jobs: [
            Self.makeJob(status: .queued),
            Self.makeJob(status: .completed)
        ])
        #expect(AISubtitleQueueBulkAction.available(for: queuedAndCompleted) == [.pauseAll, .clearFinished])

        let completedOnly = AISubtitleSummary(jobs: [Self.makeJob(status: .completed)])
        #expect(AISubtitleQueueBulkAction.available(for: completedOnly) == [.clearFinished])
    }

    @Test("Preserves user-facing accessibility labels, SF Symbols, and recovery emphasis")
    func metadataAndAccessibilityLabels() {
        #expect(AISubtitleQueueBulkAction.pauseAll.title == "全部暂停")
        #expect(AISubtitleQueueBulkAction.retryFailed.title == "重试失败")
        #expect(AISubtitleQueueBulkAction.resumeAll.title == "全部继续")
        #expect(AISubtitleQueueBulkAction.clearFinished.title == "清除已完成")

        #expect(!AISubtitleQueueBulkAction.pauseAll.isRecoveryAction)
        #expect(!AISubtitleQueueBulkAction.clearFinished.isRecoveryAction)
        #expect(AISubtitleQueueBulkAction.retryFailed.isRecoveryAction)
        #expect(AISubtitleQueueBulkAction.resumeAll.isRecoveryAction)

        for action in AISubtitleQueueBulkAction.allCases {
            #expect(!action.systemImage.isEmpty)
        }
    }

    private static func stopProcessing(_ store: AISubtitleStore) {
        store.activeRunID = nil
        store.activeJobID = nil
        store.processingTask?.cancel()
        store.processingTask = nil
    }

    @Test("Executes each bulk action scoped to localWorkID without mutating unrelated works")
    func performScopedAndGlobalActions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workA = UUID()
        let workB = UUID()
        let store = Self.makeIsolatedStore(root: root)
        defer { Self.stopProcessing(store) }

        store.jobs = [
            Self.makeJob(localWorkID: workA, trackID: "a-queued", status: .queued),
            Self.makeJob(localWorkID: workA, trackID: "a-done", status: .completed),
            Self.makeJob(localWorkID: workB, trackID: "b-queued", status: .queued),
            Self.makeJob(localWorkID: workB, trackID: "b-done", status: .completed)
        ]

        #expect(AISubtitleQueueBulkAction.available(for: store.summary(forLocalWork: workA)) == [.pauseAll, .clearFinished])

        AISubtitleQueueBulkAction.pauseAll.perform(on: store, localWorkID: workA)
        #expect(store.jobs.first(where: { $0.trackID == "a-queued" })?.status == .paused)
        #expect(store.jobs.first(where: { $0.trackID == "b-queued" })?.status == .queued)
        #expect(AISubtitleQueueBulkAction.available(for: store.summary(forLocalWork: workA)) == [.resumeAll, .clearFinished])

        AISubtitleQueueBulkAction.clearFinished.perform(on: store, localWorkID: workA)
        #expect(store.jobs.contains(where: { $0.trackID == "a-done" }) == false)
        #expect(store.jobs.contains(where: { $0.trackID == "b-done" }) == true)
        #expect(AISubtitleQueueBulkAction.available(for: store.summary(forLocalWork: workA)) == [.resumeAll])

        AISubtitleQueueBulkAction.resumeAll.perform(on: store, localWorkID: workA)
        Self.stopProcessing(store)
        #expect(store.jobs.first(where: { $0.trackID == "a-queued" })?.status == .queued)

        store.jobs = [
            Self.makeJob(localWorkID: workA, trackID: "a-failed", status: .failed, errorMessage: "网络错误"),
            Self.makeJob(localWorkID: workB, trackID: "b-failed", status: .failed, errorMessage: "网络错误")
        ]
        AISubtitleQueueBulkAction.retryFailed.perform(on: store, localWorkID: workA)
        Self.stopProcessing(store)
        #expect(store.jobs.first(where: { $0.trackID == "a-failed" })?.status == .queued)
        #expect(store.jobs.first(where: { $0.trackID == "b-failed" })?.status == .failed)

        AISubtitleQueueBulkAction.retryFailed.perform(on: store, localWorkID: nil)
        Self.stopProcessing(store)
        #expect(store.jobs.first(where: { $0.trackID == "b-failed" })?.status == .queued)
    }
}

private final class NoOpSubtitleBackgroundExecutor: AISubtitleBackgroundExecuting {
    var hasContinuedTask: Bool { false }
    func preparePermissionIfNeeded() {}
    func beginRun(
        title: String,
        subtitle: String,
        isAudioPlaybackActive: @escaping @MainActor () -> Bool,
        shouldSuspendOnExpire: @escaping @MainActor () -> Bool,
        onExpire: @escaping @MainActor () -> Void
    ) {}
    func ensureGraceWindowIfNeeded() {}
    func updateProgress(fraction: Double, title: String, subtitle: String) {}
    func endRun(success: Bool) {}
    func notifyCompletionIfBackgrounded(workTitle: String, trackTitle: String, completedCount: Int) async {}
}
