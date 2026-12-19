@preconcurrency import BackgroundTasks
import Foundation
import Network
import os
import OSLog
import UIKit
import UserNotifications
import WisimiCore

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
        maxAttempts: Int = 3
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
                let backoffSeconds = Int64(1 << (attempt - 1))
                try await Task.sleep(for: .seconds(backoffSeconds))
            }
        }
        preconditionFailure("Unreachable retry state")
    }

    static func isTransientTransportError(_ error: Error) -> Bool {
        if let aiError = error as? AISubtitleError,
           case .transientNetworkInterrupted = aiError {
            return true
        }
        let nsError = error as NSError
        let urlCode: Int? = (nsError.domain == NSURLErrorDomain) ? nsError.code : nil
        let posixCode: Int32? = (nsError.domain == NSPOSIXErrorDomain) ? Int32(nsError.code) : nil
        if AISubtitleFailureClassifier.isTransientTransportError(
            urlErrorCodeRaw: urlCode,
            posixErrorCodeRaw: posixCode
        ) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isTransientTransportError(underlying)
        }
        return false
    }

    static func waitForNetworkReadiness(timeout: Duration = .seconds(3)) async -> Bool {
        await NetworkPathWaiter.waitUntilSatisfied(timeout: timeout)
    }
}

private nonisolated enum NetworkPathWaiter {
    static func waitUntilSatisfied(timeout: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                let monitor = NWPathMonitor()
                let stream = AsyncStream<Bool> { continuation in
                    monitor.pathUpdateHandler = { path in
                        if path.status == .satisfied {
                            continuation.yield(true)
                            continuation.finish()
                        }
                    }
                    continuation.onTermination = { _ in
                        monitor.cancel()
                    }
                    monitor.start(queue: DispatchQueue(label: "com.wsmbsbbz.wisimi.aiSubtitle.networkReady"))
                }
                for await ready in stream where ready {
                    return true
                }
                return false
            }
            group.addTask {
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return false
                }
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }
}

@MainActor
protocol AISubtitleBackgroundExecuting: AnyObject {
    var hasContinuedTask: Bool { get }
    func preparePermissionIfNeeded()
    func beginRun(
        title: String,
        subtitle: String,
        isAudioPlaybackActive: @escaping @MainActor () -> Bool,
        shouldSuspendOnExpire: @escaping @MainActor () -> Bool,
        onExpire: @escaping @MainActor () -> Void
    )
    func ensureGraceWindowIfNeeded()
    func updateProgress(fraction: Double, title: String, subtitle: String)
    func endRun(success: Bool)
    func notifyCompletionIfBackgrounded(workTitle: String, trackTitle: String, completedCount: Int) async
}

@MainActor
final class IOSAISubtitleBackgroundExecutor: AISubtitleBackgroundExecuting {
    private final class BackgroundTaskIDHolder: @unchecked Sendable {
        var id: UIBackgroundTaskIdentifier = .invalid
    }

    private nonisolated static let logger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "AISubtitleBackground")

    var hasContinuedTask: Bool { activeContinuedTask != nil }
    private var activeContinuedTask: BGContinuedProcessingTask?
    private var pendingTaskIdentifier: String?
    private var submission: Task<Void, Never>?
    private var currentTitle = ""
    private var currentSubtitle = ""
    private var currentFraction = 0.0
    private var isRunActive = false
    private var activeRunToken: UUID?
    private var uiBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var onExpire: (@MainActor () -> Void)?
    private var isAudioPlaybackActive: (@MainActor () -> Bool)?
    private var shouldSuspendOnExpire: (@MainActor () -> Bool)?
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
        shouldSuspendOnExpire: @escaping @MainActor () -> Bool,
        onExpire: @escaping @MainActor () -> Void
    ) {
        if isRunActive {
            endRun(success: false)
        }

        let runToken = UUID()
        isRunActive = true
        activeRunToken = runToken
        self.isAudioPlaybackActive = isAudioPlaybackActive
        self.shouldSuspendOnExpire = shouldSuspendOnExpire
        self.onExpire = onExpire

        startUIBackgroundGraceTask(for: runToken)
        guard UIApplication.shared.applicationState == .active else { return }
        updateProgress(fraction: 0, title: title, subtitle: subtitle)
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
        activeRunToken = nil
        onExpire = nil
        isAudioPlaybackActive = nil
        shouldSuspendOnExpire = nil
        submission?.cancel()
        submission = nil
        if let pendingTaskIdentifier {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: pendingTaskIdentifier)
            self.pendingTaskIdentifier = nil
        }
        if let task = activeContinuedTask {
            activeContinuedTask = nil
            task.expirationHandler = nil
            if success { task.progress.completedUnitCount = task.progress.totalUnitCount }
            task.setTaskCompleted(success: success)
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
                // Keep running when audio playback is keeping the app alive, or when a
                // background-managed OpenRouter URLSession task is waiting for nsurlsessiond wakeup.
                if self.hasContinuedTask || (self.isAudioPlaybackActive?() ?? false) || !(self.shouldSuspendOnExpire?() ?? true) {
                    Self.logger.debug("Grace window expired; keeping background-managed or playback-active work alive")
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

    private func scheduleContinuedProcessingTask(for token: UUID, title: String, subtitle: String) {
        guard let bundle = Bundle.main.bundleIdentifier else { return }
        let identifier = "\(bundle).aiSubtitle.\(token.uuidString)"
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, self.activeRunToken == token, let continued = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.pendingTaskIdentifier = nil
                self.activeContinuedTask = continued
                continued.expirationHandler = { [weak self] in
                    Task { @MainActor in
                        guard let self, self.activeRunToken == token else { return }
                        let expire = self.onExpire
                        self.endRun(success: false)
                        expire?()
                    }
                }
                self.updateProgress(fraction: self.currentFraction, title: self.currentTitle, subtitle: self.currentSubtitle)
                self.endUIBackgroundTask()
            }
        }
        guard registered else { return }
        pendingTaskIdentifier = identifier
        submission = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
            request.strategy = .fail
            do {
                try await BGTaskScheduler.shared.submitTaskRequest(request)
                if Task.isCancelled { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
            } catch {
                if self?.pendingTaskIdentifier == identifier { self?.pendingTaskIdentifier = nil }
                Self.logger.notice("持续处理不可用，沿用后台宽限期：\(error.localizedDescription)")
            }
        }
    }
}
