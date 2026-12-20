import Foundation
import OSLog
import WisimiCore

nonisolated final class DiagnosticLogService: Sendable {
    static let subsystem = "com.wsmbsbbz.wisimi"
    static let shared = DiagnosticLogService()

    private enum Event: Sendable {
        case entry(timestamp: Date, level: DiagnosticLogLevel, category: String, message: String)
        case flush(CheckedContinuation<Void, Never>)
    }

    private let store: DiagnosticRingFileStore
    private let continuation: AsyncStream<Event>.Continuation

    static var defaultDirectoryURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("WisimiDiagnostics", isDirectory: true)
    }

    init(
        directoryURL: URL = DiagnosticLogService.defaultDirectoryURL,
        maxSegmentBytes: Int = DiagnosticRingFileStore.defaultMaxSegmentBytes
    ) {
        let store = DiagnosticRingFileStore(
            directoryURL: directoryURL,
            maxSegmentBytes: maxSegmentBytes
        )
        self.store = store
        var streamContinuation: AsyncStream<Event>.Continuation?
        let stream = AsyncStream<Event> { cont in
            streamContinuation = cont
        }
        guard let continuation = streamContinuation else {
            preconditionFailure("AsyncStream continuation failed to initialize")
        }
        self.continuation = continuation
        Task.detached(priority: .utility) {
            for await event in stream {
                switch event {
                case let .entry(timestamp, level, category, message):
                    await store.append(
                        timestamp: timestamp,
                        level: level,
                        category: category,
                        message: message
                    )
                case let .flush(waiter):
                    waiter.resume()
                }
            }
        }
    }

    deinit {
        continuation.finish()
    }

    func record(
        level: DiagnosticLogLevel,
        category: String,
        message: String,
        timestamp: Date = Date()
    ) {
        continuation.yield(
            .entry(timestamp: timestamp, level: level, category: category, message: message)
        )
    }

    func flush() async {
        await withCheckedContinuation { waiter in
            continuation.yield(.flush(waiter))
        }
    }

    func persistedByteCount() async -> Int {
        await flush()
        return await store.totalByteCount()
    }

    func clearLogs() async {
        await flush()
        await store.clear()
    }

    func exportReport(
        appName: String,
        version: String,
        build: String,
        activeProvider: String,
        generatedAt: Date = Date(),
        includeLiveOSLog: Bool = true
    ) async -> String {
        await flush()
        let persisted = await store.readCombinedText()
        let liveLines = includeLiveOSLog ? Self.readLiveOSLogLines(since: generatedAt.addingTimeInterval(-86_400)) : []
        let header = DiagnosticLogFormatter.formatEnvironmentHeader(
            appName: appName,
            version: version,
            build: build,
            osVersion: Self.osVersionString(),
            deviceModel: Self.deviceModelIdentifier(),
            activeProvider: activeProvider,
            generatedAt: generatedAt
        )
        return DiagnosticLogFormatter.buildExportReport(
            header: header,
            persistedLog: persisted,
            liveLogLines: liveLines
        )
    }

    func prepareExportFile(
        appName: String,
        version: String,
        build: String,
        activeProvider: String,
        generatedAt: Date = Date()
    ) async throws -> URL {
        let report = await exportReport(
            appName: appName,
            version: version,
            build: build,
            activeProvider: activeProvider,
            generatedAt: generatedAt
        )
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "Wisimi-Diagnostic-\(formatter.string(from: generatedAt)).log"
        let exportURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try Data(report.utf8).write(to: exportURL, options: .atomic)
        return exportURL
    }

    static func feedbackIssueURL(
        repositoryURLString: String = "https://github.com/wsmbsbbz/Wisimi",
        appName: String,
        version: String,
        build: String,
        activeProvider: String,
        osVersion: String = osVersionString(),
        deviceModel: String = deviceModelIdentifier()
    ) -> URL? {
        guard var components = URLComponents(string: "\(repositoryURLString)/issues/new") else {
            return nil
        }
        let body = """
        ### 问题描述
        <!-- 请简述发生的问题及复现步骤 -->

        ### 运行环境
        - App: \(appName) \(version) (\(build))
        - System: iOS \(osVersion) (\(deviceModel))
        - Active AI Provider: \(DiagnosticRedactor.redact(activeProvider))

        ### 排障日志（可选）
        <!-- 如需协助排查，可在「关于 Wisimi → 导出排障日志」生成脱敏文件后拖入此处 -->
        """
        components.queryItems = [
            URLQueryItem(name: "body", value: body)
        ]
        return components.url
    }

    static func osVersionString() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    static func deviceModelIdentifier() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafePointer(to: &systemInfo.machine) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) { cString in
                String(cString: cString)
            }
        }
        return machine.isEmpty ? "unknown" : machine
    }

    private static func readLiveOSLogLines(since startDate: Date, limit: Int = 500) -> [String] {
        do {
            let logStore = try OSLogStore(scope: .currentProcessIdentifier)
            let position = logStore.position(date: startDate)
            let predicate = NSPredicate(format: "subsystem == %@", subsystem)
            let entries = try logStore.getEntries(at: position, matching: predicate)
            let safeLimit = max(1, limit)
            var recent: [OSLogEntryLog] = []
            recent.reserveCapacity(safeLimit)
            var writeIndex = 0
            for entry in entries {
                guard let log = entry as? OSLogEntryLog else { continue }
                if recent.count < safeLimit {
                    recent.append(log)
                } else {
                    recent[writeIndex] = log
                }
                writeIndex = (writeIndex + 1) % safeLimit
            }
            let ordered: [OSLogEntryLog]
            if recent.count < safeLimit || writeIndex == 0 {
                ordered = recent
            } else {
                ordered = Array(recent[writeIndex...]) + Array(recent[..<writeIndex])
            }
            return ordered.map { log in
                DiagnosticLogFormatter.formatEntry(
                    timestamp: log.date,
                    level: mapOSLogLevel(log.level),
                    category: log.category,
                    message: log.composedMessage
                )
            }
        } catch {
            return ["(OSLogStore unavailable: \(DiagnosticRedactor.redact(error.localizedDescription)))"]
        }
    }

    private static func mapOSLogLevel(_ level: OSLogEntryLog.Level) -> DiagnosticLogLevel {
        switch level {
        case .debug:
            return .debug
        case .info:
            return .info
        case .notice:
            return .notice
        case .error, .fault:
            return .error
        default:
            return .info
        }
    }
}
