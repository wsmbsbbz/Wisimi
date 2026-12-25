import Foundation

public enum DiagnosticLogLevel: String, Sendable, CaseIterable {
    case debug
    case info
    case notice
    case warning
    case error

    public var label: String {
        rawValue.uppercased()
    }
}

public enum DiagnosticRedactor {
    static let redactedToken = "[REDACTED]"

    private struct Rule: Sendable {
        let regex: NSRegularExpression
        let template: String

        init?(pattern: String, template: String) {
            do {
                self.regex = try NSRegularExpression(pattern: pattern, options: [])
            } catch {
                assertionFailure("Invalid DiagnosticRedactor regex pattern: \(pattern) — \(error)")
                return nil
            }
            self.template = template
        }
    }

    private static let rules: [Rule] = [
        // Quoted Authorization headers (e.g. authorization="Digest username=a, response=b")
        Rule(
            pattern: #"(?i)(authorization\s*[:=]\s*["'])(?:[^"'\\]|\\.)+(["'])"#,
            template: "$1\(redactedToken)$2"
        ),
        // Unquoted Authorization headers (Bearer / Basic / ApiKey / arbitrary schemes)
        Rule(
            pattern: #"(?i)(authorization\s*[:=]\s*)(?:[A-Za-z][A-Za-z0-9_-]*\s+)?[^\s"',;\r\n]+"#,
            template: "$1\(redactedToken)"
        ),
        // Standalone Bearer tokens
        Rule(
            pattern: #"(?i)\b(bearer\s+)[A-Za-z0-9._~+/=-]+"#,
            template: "$1\(redactedToken)"
        ),
        // Explicit quoted API key headers (may contain whitespace or escaped quotes)
        Rule(
            pattern: #"(?i)\b(x-api-key|api-key)(\s*[:=]\s*["'])(?:[^"'\\]|\\.)+(["'])"#,
            template: "$1$2\(redactedToken)$3"
        ),
        // Explicit unquoted API key headers
        Rule(
            pattern: #"(?i)\b(x-api-key|api-key)\s*[:=]\s*["']?[^\s"',;\r\n]+"#,
            template: "$1: \(redactedToken)"
        ),
        // Escaped JSON string fields holding secrets (inside stringified payloads)
        Rule(
            pattern: #"(?i)(\\"(?:api[_-]?key|x-api-key|access[_-]?token|refresh[_-]?token|auth[_-]?token|token|secret|password|client[_-]?secret|authorization)\\"\s*:\s*\\")((?:(?!\\").)*)(\\")"#,
            template: "$1\(redactedToken)$3"
        ),
        // JSON string fields holding secrets
        Rule(
            pattern: #"(?i)("(?:api[_-]?key|x-api-key|access[_-]?token|refresh[_-]?token|auth[_-]?token|token|secret|password|client[_-]?secret|authorization)"\s*:\s*")([^"]*)(")"#,
            template: "$1\(redactedToken)$3"
        ),
        // URL query / key=value secret parameters (anchored away from words like "monkey=")
        Rule(
            pattern: #"(?i)((?:^|[^A-Za-z0-9_])(?:api[_-]?key|apikey|x-api-key|access[_-]?token|refresh[_-]?token|auth[_-]?token|token|key|secret|password)=)([^&\s;"',]+)"#,
            template: "$1\(redactedToken)"
        ),
        // Known provider key prefixes & JWTs
        Rule(pattern: #"\bsk-or-v1-[A-Za-z0-9_-]{8,}"#, template: redactedToken),
        Rule(pattern: #"\bsk-proj-[A-Za-z0-9_-]{8,}"#, template: redactedToken),
        Rule(pattern: #"\bsk-[A-Za-z0-9_-]{12,}"#, template: redactedToken),
        Rule(pattern: #"\bAIza[0-9A-Za-z_-]{20,}"#, template: redactedToken),
        Rule(pattern: #"\bgh[pousr]_[0-9A-Za-z]{20,}"#, template: redactedToken),
        Rule(pattern: #"\bxox[bpars]-[0-9A-Za-z-]{10,}"#, template: redactedToken),
        Rule(pattern: #"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"#, template: redactedToken),
        // Local device sandbox & developer home paths
        Rule(pattern: #"(?:/private)?/var/mobile/Containers/Data/Application/[0-9A-Fa-f-]+"#, template: "<app>"),
        Rule(pattern: #"(?:/private)?/var/containers/Bundle/Application/[0-9A-Fa-f-]+"#, template: "<bundle>"),
        Rule(pattern: #"/Users/[^/\s"']+"#, template: "<user>")
    ].compactMap { $0 }

    public static func redact(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        var output = input
        for rule in rules {
            let range = NSRange(output.startIndex..., in: output)
            output = rule.regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: rule.template)
        }
        return output
    }

    public static func shortHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        let value = UInt32(truncatingIfNeeded: hash >> 32 ^ hash)
        return String(format: "h:%08x", value)
    }
}

public enum DiagnosticLogFormatter {
    private static let truncationSuffix = "...(truncated)"

    public static func formatEntry(
        timestamp: Date,
        level: DiagnosticLogLevel,
        category: String,
        message: String,
        maxEntryBytes: Int = 4096
    ) -> String {
        let iso = formatTimestamp(timestamp)
        let singleLine = message
            .replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\n")
        let redacted = DiagnosticRedactor.redact(singleLine)
        let prefix = "[\(iso)] [\(level.label)] [\(category)] "
        let full = prefix + redacted
        return truncateUTF8(full, maxBytes: max(maxEntryBytes, 64))
    }

    public static func formatTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    public static func formatEnvironmentHeader(
        appName: String,
        version: String,
        build: String,
        osVersion: String,
        deviceModel: String,
        activeProvider: String,
        generatedAt: Date
    ) -> String {
        let lines = [
            "=== Wisimi Diagnostic Report ===",
            "Generated: \(formatTimestamp(generatedAt))",
            "App: \(appName) \(version) (\(build))",
            "System: iOS \(osVersion) (\(deviceModel))",
            "Active AI Provider: \(activeProvider)",
            "================================"
        ]
        return lines.map(DiagnosticRedactor.redact).joined(separator: "\n")
    }

    public static func buildExportReport(
        header: String,
        persistedLog: String,
        liveLogLines: [String]
    ) -> String {
        var sections: [String] = [DiagnosticRedactor.redact(header)]

        let trimmedPersisted = persistedLog.trimmingCharacters(in: .whitespacesAndNewlines)
        sections.append("--- Persistent Diagnostic Log ---")
        if trimmedPersisted.isEmpty {
            sections.append("(no persisted entries)")
        } else {
            sections.append(DiagnosticRedactor.redact(trimmedPersisted))
        }

        sections.append("--- Current Process OSLog ---")
        if liveLogLines.isEmpty {
            sections.append("(no live entries)")
        } else {
            sections.append(liveLogLines.map(DiagnosticRedactor.redact).joined(separator: "\n"))
        }

        return sections.joined(separator: "\n") + "\n"
    }

    static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        let suffixBytes = truncationSuffix.utf8.count
        let budget = max(0, maxBytes - suffixBytes)
        if budget == 0 {
            return String(bytes: truncationSuffix.utf8.prefix(maxBytes), encoding: .utf8) ?? ""
        }

        var used = 0
        var result = ""
        result.reserveCapacity(budget + suffixBytes)
        for char in text {
            let charBytes = String(char).utf8.count
            if used + charBytes > budget {
                break
            }
            result.append(char)
            used += charBytes
        }
        return result + truncationSuffix
    }
}

public actor DiagnosticRingFileStore {
    public static let defaultMaxSegmentBytes = 256 * 1024
    static let defaultMaxEntryBytes = 4096

    public let directoryURL: URL
    public let maxSegmentBytes: Int
    public let maxEntryBytes: Int

    private let currentLogURL: URL
    private let previousLogURL: URL
    private let fileManager = FileManager.default

    public init(
        directoryURL: URL,
        maxSegmentBytes: Int = DiagnosticRingFileStore.defaultMaxSegmentBytes,
        maxEntryBytes: Int = 4096
    ) {
        self.directoryURL = directoryURL
        self.maxSegmentBytes = max(128, maxSegmentBytes)
        self.maxEntryBytes = max(64, maxEntryBytes)
        self.currentLogURL = directoryURL.appendingPathComponent("wisimi-diagnostic.log")
        self.previousLogURL = directoryURL.appendingPathComponent("wisimi-diagnostic.prev.log")
    }

    public func append(
        timestamp: Date = Date(),
        level: DiagnosticLogLevel,
        category: String,
        message: String
    ) {
        let entryMaxBytes = min(maxEntryBytes, max(64, maxSegmentBytes - 1))
        let formatted = DiagnosticLogFormatter.formatEntry(
            timestamp: timestamp,
            level: level,
            category: category,
            message: message,
            maxEntryBytes: entryMaxBytes
        )
        let lineData = Data((formatted + "\n").utf8)

        do {
            try ensureDirectoryExists()
            let currentSize = fileSize(at: currentLogURL)
            let needsRotate = currentSize > 0 && currentSize + lineData.count > maxSegmentBytes
            var overwriteCurrent = !fileManager.fileExists(atPath: currentLogURL.path)
            if needsRotate {
                let rotated = rotateFiles()
                overwriteCurrent = !rotated || !fileManager.fileExists(atPath: currentLogURL.path)
            }
            if overwriteCurrent {
                try lineData.write(to: currentLogURL, options: .atomic)
            } else {
                let handle = try FileHandle(forWritingTo: currentLogURL)
                defer {
                    do {
                        try handle.close()
                    } catch {
                        fputs("[DiagnosticLog] failed to close handle: \(error.localizedDescription)\n", stderr)
                    }
                }
                try handle.seekToEnd()
                try handle.write(contentsOf: lineData)
            }
        } catch {
            fputs("[DiagnosticLog] failed to append: \(error.localizedDescription)\n", stderr)
        }
    }

    public func readCombinedText() -> String {
        var chunks: [String] = []
        for url in [previousLogURL, currentLogURL] {
            guard fileManager.fileExists(atPath: url.path) else { continue }
            do {
                let data = try Data(contentsOf: url)
                if !data.isEmpty {
                    chunks.append(Self.decodeLossyUTF8Lines(data))
                }
            } catch {
                fputs("[DiagnosticLog] failed to read \(url.lastPathComponent): \(error.localizedDescription)\n", stderr)
            }
        }
        return chunks.joined()
    }

    public func totalByteCount() -> Int {
        fileSize(at: previousLogURL) + fileSize(at: currentLogURL)
    }

    public func clear() {
        for url in [currentLogURL, previousLogURL] {
            guard fileManager.fileExists(atPath: url.path) else { continue }
            do {
                try fileManager.removeItem(at: url)
            } catch {
                fputs("[DiagnosticLog] failed to remove \(url.lastPathComponent): \(error.localizedDescription)\n", stderr)
            }
        }
    }

    private func ensureDirectoryExists() throws {
        if !fileManager.fileExists(atPath: directoryURL.path) {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = directoryURL
            do {
                try mutableURL.setResourceValues(values)
            } catch {
                fputs("[DiagnosticLog] failed to exclude directory from backup: \(error.localizedDescription)\n", stderr)
            }
        }
    }

    @discardableResult
    private func rotateFiles() -> Bool {
        if fileManager.fileExists(atPath: previousLogURL.path) {
            do {
                try fileManager.removeItem(at: previousLogURL)
            } catch {
                fputs("[DiagnosticLog] failed to remove rotated log: \(error.localizedDescription)\n", stderr)
                return false
            }
        }
        if fileManager.fileExists(atPath: currentLogURL.path) {
            do {
                try fileManager.moveItem(at: currentLogURL, to: previousLogURL)
            } catch {
                fputs("[DiagnosticLog] failed to rotate log: \(error.localizedDescription)\n", stderr)
                return false
            }
        }
        return true
    }

    private static func decodeLossyUTF8Lines(_ data: Data) -> String {
        if let whole = String(bytes: data, encoding: .utf8) {
            return whole
        }
        var lines: [String] = []
        for rawLine in data.split(separator: 0x0A, omittingEmptySubsequences: false) {
            if rawLine.isEmpty {
                lines.append("")
            } else if let text = String(bytes: rawLine, encoding: .utf8) {
                lines.append(text)
            } else {
                lines.append("...(invalid utf-8 line skipped)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func fileSize(at url: URL) -> Int {
        guard fileManager.fileExists(atPath: url.path) else { return 0 }
        do {
            let attrs = try fileManager.attributesOfItem(atPath: url.path)
            guard let number = attrs[.size] as? NSNumber else { return 0 }
            return number.intValue
        } catch {
            fputs("[DiagnosticLog] failed to stat \(url.lastPathComponent): \(error.localizedDescription)\n", stderr)
            return 0
        }
    }
}
