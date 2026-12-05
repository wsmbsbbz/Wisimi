import BackgroundTasks
import Foundation
import OSLog
import UIKit
import UserNotifications

nonisolated enum AISubtitleNetworkSession {
    static let openRouterSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 600
        config.allowsCellularAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.allowsExpensiveNetworkAccess = true
        return URLSession(configuration: config)
    }()

    static func performWithTransientRetry(
        using session: URLSession,
        request: URLRequest,
        maxAttempts: Int = 2
    ) async throws -> (Data, URLResponse) {
        let attempts = max(1, maxAttempts)
        for attempt in 1...attempts {
            try Task.checkCancellation()
            do {
                return try await session.data(for: request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard attempt < attempts, isTransientTransportError(error) else {
                    throw error
                }
                try await Task.sleep(for: .seconds(1))
            }
        }
        preconditionFailure("Unreachable retry state")
    }

    private static func isTransientTransportError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .networkConnectionLost,
             .timedOut,
             .notConnectedToInternet,
             .cannotConnectToHost,
             .dnsLookupFailed:
            return true
        default:
            return false
        }
    }
}

@MainActor
protocol AISubtitleBackgroundExecuting: AnyObject {
    func preparePermissionIfNeeded()
    func beginRun(
        title: String,
        subtitle: String,
        isAudioPlaybackActive: @escaping @MainActor () -> Bool,
        onExpire: @escaping @MainActor () -> Void
    )
    func ensureGraceWindowIfNeeded()
    func updateProgress(fraction: Double, title: String, subtitle: String)
    func endRun(success: Bool)
    func notifyCompletionIfBackgrounded(workTitle: String, trackTitle: String, completedCount: Int) async
}

@MainActor
final class IOSAISubtitleBackgroundExecutor: AISubtitleBackgroundExecuting {
    private final class ContinuedTaskBox: @unchecked Sendable {
        let task: BGContinuedProcessingTask
        init(_ task: BGContinuedProcessingTask) {
            self.task = task
        }
    }

    private final class BackgroundTaskIDHolder: @unchecked Sendable {
        var id: UIBackgroundTaskIdentifier = .invalid
    }

    private nonisolated static let logger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "AISubtitleBackground")
    private static let identifierPrefix = "\(Bundle.main.bundleIdentifier ?? "com.wsmbsbbz.wisimi").aiSubtitle"

    private var isRunActive = false
    private var activeRunToken: UUID?
    private var lastRunSucceeded = false
    private var activeContinuedTask: BGContinuedProcessingTask?
    private var pendingTaskIdentifier: String?
    private var uiBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var currentTitle = "AI 字幕"
    private var currentSubtitle = "正在准备…"
    private var currentFraction: Double = 0
    private var onExpire: (@MainActor () -> Void)?
    private var isAudioPlaybackActive: (@MainActor () -> Bool)?
    private var didCheckNotificationPermission = false

    func preparePermissionIfNeeded() {
        guard !didCheckNotificationPermission else { return }
        didCheckNotificationPermission = true
        Task.detached(priority: .utility) {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .notDetermined else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }

    func beginRun(
        title: String,
        subtitle: String,
        isAudioPlaybackActive: @escaping @MainActor () -> Bool,
        onExpire: @escaping @MainActor () -> Void
    ) {
        if isRunActive {
            endRun(success: false)
        }

        let runToken = UUID()
        isRunActive = true
        activeRunToken = runToken
        lastRunSucceeded = false
        currentTitle = title
        currentSubtitle = subtitle
        currentFraction = 0
        self.isAudioPlaybackActive = isAudioPlaybackActive
        self.onExpire = onExpire

        startUIBackgroundGraceTask(for: runToken)

        guard UIApplication.shared.applicationState == .active else { return }
        scheduleContinuedProcessingTask(for: runToken, title: title, subtitle: subtitle)
    }

    func ensureGraceWindowIfNeeded() {
        guard isRunActive,
              let runToken = activeRunToken,
              activeContinuedTask == nil,
              uiBackgroundTaskID == .invalid,
              UIApplication.shared.applicationState != .active else {
            return
        }
        startUIBackgroundGraceTask(for: runToken)
    }

    func updateProgress(fraction: Double, title: String, subtitle: String) {
        let clamped = min(max(fraction, 0), 1)
        currentFraction = clamped
        currentTitle = title
        currentSubtitle = subtitle

        guard let task = activeContinuedTask else { return }
        if task.progress.totalUnitCount != 1000 {
            task.progress.totalUnitCount = 1000
        }
        task.progress.completedUnitCount = Int64((clamped * 1000).rounded())
        task.updateTitle(title, subtitle: subtitle)
    }

    func endRun(success: Bool) {
        guard isRunActive else { return }
        isRunActive = false
        lastRunSucceeded = success
        activeRunToken = nil
        onExpire = nil
        isAudioPlaybackActive = nil

        if let task = activeContinuedTask {
            if success {
                if task.progress.totalUnitCount != 1000 {
                    task.progress.totalUnitCount = 1000
                }
                task.progress.completedUnitCount = 1000
            }
            task.setTaskCompleted(success: success)
            activeContinuedTask = nil
            pendingTaskIdentifier = nil
        } else if let pendingID = pendingTaskIdentifier {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: pendingID)
            pendingTaskIdentifier = nil
        }

        endUIBackgroundTask()
    }

    func notifyCompletionIfBackgrounded(workTitle: String, trackTitle: String, completedCount: Int) async {
        guard UIApplication.shared.applicationState != .active else { return }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        default:
            return
        }

        let content = UNMutableNotificationContent()
        content.title = "AI 字幕已生成"
        if completedCount > 1 {
            let label = workTitle.isEmpty ? "\(completedCount) 条音轨" : "「\(workTitle)」等 \(completedCount) 条音轨"
            content.body = "\(label)已完成字幕生成，可随时播放查看。"
        } else {
            let label = trackTitle.isEmpty ? "所选音轨" : "「\(trackTitle)」"
            content.body = "\(label)字幕已就绪。"
        }
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "wisimi.aiSubtitle.completed.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        try? await center.add(request)
    }

    private func startUIBackgroundGraceTask(for runToken: UUID) {
        endUIBackgroundTask()
        let holder = BackgroundTaskIDHolder()
        holder.id = UIApplication.shared.beginBackgroundTask(withName: "WisimiAISubtitle") { [weak self] in
            Task { @MainActor [weak self] in
                let expiredID = holder.id
                guard let self else {
                    if expiredID != .invalid {
                        UIApplication.shared.endBackgroundTask(expiredID)
                    }
                    return
                }
                guard self.isRunActive, self.activeRunToken == runToken else {
                    if expiredID != .invalid {
                        UIApplication.shared.endBackgroundTask(expiredID)
                        if self.uiBackgroundTaskID == expiredID {
                            self.uiBackgroundTaskID = .invalid
                        }
                    }
                    return
                }
                if self.activeContinuedTask != nil || (self.isAudioPlaybackActive?() ?? false) {
                    self.endUIBackgroundTask()
                    return
                }
                let expire = self.onExpire
                self.endRun(success: false)
                expire?()
            }
        }
        uiBackgroundTaskID = holder.id
    }

    private func endUIBackgroundTask() {
        guard uiBackgroundTaskID != .invalid else { return }
        let id = uiBackgroundTaskID
        uiBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    private func scheduleContinuedProcessingTask(for runToken: UUID, title: String, subtitle: String) {
        let identifier = "\(Self.identifierPrefix).\(runToken.uuidString.prefix(8))"
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { [weak self] bgTask in
            guard let continuedTask = bgTask as? BGContinuedProcessingTask else {
                bgTask.setTaskCompleted(success: false)
                return
            }
            continuedTask.progress.totalUnitCount = 1000
            continuedTask.expirationHandler = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleContinuedTaskExpiration(for: runToken)
                }
            }
            let box = ContinuedTaskBox(continuedTask)
            Task { @MainActor [weak self] in
                self?.attachContinuedTask(box, for: runToken)
            }
        }

        guard registered else {
            Self.logger.notice("BGContinuedProcessingTask registration rejected for \(identifier, privacy: .public)")
            return
        }

        pendingTaskIdentifier = identifier
        Task.detached(priority: .utility) { [weak self] in
            let request = BGContinuedProcessingTaskRequest(
                identifier: identifier,
                title: title,
                subtitle: subtitle
            )
            request.strategy = .queue
            do {
                try await BGTaskScheduler.shared.submitTaskRequest(request)
                Self.logger.debug("Submitted BGContinuedProcessingTask \(identifier, privacy: .public)")
            } catch {
                await MainActor.run { [weak self] in
                    if self?.pendingTaskIdentifier == identifier {
                        self?.pendingTaskIdentifier = nil
                    }
                }
                Self.logger.notice("BGContinuedProcessingTask submit fell back to grace task: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func attachContinuedTask(_ box: ContinuedTaskBox, for runToken: UUID) {
        guard isRunActive, activeRunToken == runToken else {
            box.task.setTaskCompleted(success: lastRunSucceeded)
            if pendingTaskIdentifier == box.task.identifier {
                pendingTaskIdentifier = nil
            }
            return
        }

        activeContinuedTask = box.task
        pendingTaskIdentifier = nil
        updateProgress(fraction: currentFraction, title: currentTitle, subtitle: currentSubtitle)
        endUIBackgroundTask()
    }

    private func handleContinuedTaskExpiration(for runToken: UUID) {
        guard isRunActive, activeRunToken == runToken else {
            activeContinuedTask?.setTaskCompleted(success: false)
            activeContinuedTask = nil
            return
        }
        let expire = onExpire
        endRun(success: false)
        expire?()
    }
}
