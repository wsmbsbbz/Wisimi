import Foundation
import Testing
@testable import WisimiCore

@Suite("Diagnostic Redactor and Ring Log Store")
struct DiagnosticLogTests {
    @Test("Redacts Bearer tokens, Authorization headers, and API key headers")
    func redactsHeadersAndBearerTokens() {
        let raw = """
        Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload12345.signature12345
        authorization="Basic dXNlcjpwYXNz"
        x-api-key: super-secret-key-value
        Standalone Bearer tok_abc123.def456
        """
        let redacted = DiagnosticRedactor.redact(raw)

        #expect(!redacted.contains("eyJhbGciOiJIUzI1NiJ9"))
        #expect(!redacted.contains("dXNlcjpwYXNz"))
        #expect(!redacted.contains("super-secret-key-value"))
        #expect(!redacted.contains("tok_abc123.def456"))
        #expect(redacted.contains(DiagnosticRedactor.redactedToken))
    }

    @Test("Redacts quoted headers, arbitrary Authorization schemes, and escaped JSON secrets")
    func redactsEdgeCaseCredentialFormats() {
        let raw = """
        x-api-key="quoted-secret-key"
        api-key: 'single-quoted-secret'
        Authorization: ApiKey arbitrary-scheme-secret
        authorization="Digest username=user, response=digest-secret"
        nested="{\\"api_key\\":\\"escaped-json-secret\\",\\"token\\":\\"escaped-tok\\"}"
        """
        let redacted = DiagnosticRedactor.redact(raw)

        #expect(!redacted.contains("quoted-secret-key"))
        #expect(!redacted.contains("single-quoted-secret"))
        #expect(!redacted.contains("arbitrary-scheme-secret"))
        #expect(!redacted.contains("digest-secret"))
        #expect(!redacted.contains("escaped-json-secret"))
        #expect(!redacted.contains("escaped-tok"))
    }

    @Test func redactsPrefixedAuthorizationAndTruncatedCredentials() {
        let header = DiagnosticRedactor.redact(#"HTTP_AUTHORIZATION="Basic QWxhZGRpbjpUb2tlbg==""#)
        #expect(!header.contains("QWxhZGRpbjpUb2tlbg=="))
        let truncated = DiagnosticRedactor.redact(#"x-api-key="raw-secret\"#)
        #expect(!truncated.contains("raw-secret"))
    }

    @Test("Redacts quoted API key headers containing whitespace")
    func redactsQuotedAPIKeyWithSpaces() {
        let raw = """
        x-api-key="alpha'privateSuffix"
        api-key='alpha"otherSuffix'
        x-api-key="my secret token"
        api-key: 'another secret value'
        x-api-key="part1 \\"part2\\" part3"
        """
        let redacted = DiagnosticRedactor.redact(raw)

        #expect(!redacted.contains("privateSuffix"))
        #expect(!redacted.contains("otherSuffix"))
        #expect(!redacted.contains("my"))
        #expect(!redacted.contains("secret"))
        #expect(!redacted.contains("token"))
        #expect(!redacted.contains("another"))
        #expect(!redacted.contains("value"))
        #expect(!redacted.contains("part1"))
        #expect(!redacted.contains("part2"))
        #expect(!redacted.contains("part3"))
    }

    @Test("Preserves valid log lines when a segment contains a corrupt UTF-8 byte")
    func preservesValidLinesAroundCorruptUTF8() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-diag-utf8-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DiagnosticRingFileStore(directoryURL: dir, maxSegmentBytes: 4096)
        let logURL = dir.appendingPathComponent("wisimi-diagnostic.log")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var bytes = Data("good-before\n".utf8)
        bytes.append(contentsOf: [0xFF, 0xFE, 0x0A])
        bytes.append(contentsOf: "good-after\n".utf8)
        try bytes.write(to: logURL, options: .atomic)

        let combined = await store.readCombinedText()
        #expect(combined.contains("good-before"))
        #expect(combined.contains("good-after"))
        #expect(combined.contains("invalid utf-8 line skipped"))
    }

    @Test("Redacts provider key prefixes, JSON secrets, and URL query credentials")
    func redactsKeysJSONAndQueryParams() {
        let openRouter = "sk-or-v1-1234567890abcdef1234567890abcdef"
        let openAI = "sk-proj-abcdef1234567890abcdef"
        let google = "AIzaSyD1234567890abcdefghij12345"
        let github = "ghp_1234567890abcdefghij1234567890"
        let raw = """
        failed with \(openRouter) and \(openAI) and \(google) and \(github)
        payload={"api_key":"json-secret-val","access_token":"tok-val","password":"pw-val"}
        url=https://example.com/v1/chat?api_key=querySecret&token=queryToken&key=shortKey&monkey=ok
        """
        let redacted = DiagnosticRedactor.redact(raw)

        #expect(!redacted.contains(openRouter))
        #expect(!redacted.contains(openAI))
        #expect(!redacted.contains(google))
        #expect(!redacted.contains(github))
        #expect(!redacted.contains("json-secret-val"))
        #expect(!redacted.contains("tok-val"))
        #expect(!redacted.contains("pw-val"))
        #expect(!redacted.contains("querySecret"))
        #expect(!redacted.contains("queryToken"))
        #expect(!redacted.contains("shortKey"))
        #expect(redacted.contains("monkey=ok"))
    }

    @Test("Redacts local sandbox and user home paths while preserving diagnostics")
    func redactsLocalPathsAndPreservesSafeFields() {
        let raw = "chunk=2/5 status=429 input=1200 path=/private/var/mobile/Containers/Data/Application/12345678-1234-1234-1234-1234567890AB/Documents/work.mp3 dev=/Users/alice/project/file.swift"
        let redacted = DiagnosticRedactor.redact(raw)

        #expect(redacted.contains("chunk=2/5 status=429 input=1200"))
        #expect(redacted.contains("<app>/Documents/work.mp3"))
        #expect(redacted.contains("<user>/project/file.swift"))
        #expect(!redacted.contains("12345678-1234-1234-1234-1234567890AB"))
        #expect(!redacted.contains("/Users/alice"))
    }

    @Test("shortHash is deterministic and hides original title text")
    func hashesTrackTitlesDeterministically() {
        let title = "秘密の囁き_track01.mp3"
        let first = DiagnosticRedactor.shortHash(title)
        let second = DiagnosticRedactor.shortHash(title)
        let other = DiagnosticRedactor.shortHash("different_track02.mp3")

        #expect(first == second)
        #expect(first != other)
        #expect(first.hasPrefix("h:"))
        #expect(first.count == 10)
        #expect(!first.contains("秘密"))
    }

    @Test("Formats single-line redacted entries and truncates UTF-8 safely")
    func formatsAndTruncatesEntries() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let longMessage = String(repeating: "あ", count: 80) + " Bearer secret123"
        let formatted = DiagnosticLogFormatter.formatEntry(
            timestamp: date,
            level: .warning,
            category: "AISubtitle",
            message: "line1\n" + longMessage,
            maxEntryBytes: 120
        )

        #expect(!formatted.contains("\n"))
        #expect(!formatted.contains("secret123"))
        #expect(formatted.utf8.count <= 120)
        #expect(formatted.hasSuffix("...(truncated)"))
    }

    @Test("Ring file store rotates segments within capacity budget and clears cleanly")
    func ringFileStoreRotatesAndClears() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-diag-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DiagnosticRingFileStore(directoryURL: dir, maxSegmentBytes: 256, maxEntryBytes: 96)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        for idx in 1...12 {
            await store.append(
                timestamp: baseDate.addingTimeInterval(TimeInterval(idx)),
                level: .info,
                category: "Test",
                message: "event-\(idx) token=secret-\(idx)"
            )
        }

        let totalBytes = await store.totalByteCount()
        let combined = await store.readCombinedText()

        #expect(totalBytes > 0)
        #expect(totalBytes <= 512)
        #expect(!combined.contains("secret-"))
        #expect(combined.contains("event-12"))
        // Oldest entries should have rotated out once two 256-byte segments overflowed.
        #expect(!combined.contains("event-1 "))

        await store.clear()
        let afterClear = await store.totalByteCount()
        let textAfterClear = await store.readCombinedText()
        #expect(afterClear == 0)
        #expect(textAfterClear.isEmpty)
    }

    @Test("buildExportReport merges sections and re-redacts defense-in-depth")
    func buildsRedactedExportReport() {
        let header = DiagnosticLogFormatter.formatEnvironmentHeader(
            appName: "Wisimi",
            version: "1.12.0",
            build: "33",
            osVersion: "27.0",
            deviceModel: "iPhone17,1",
            activeProvider: "OpenRouter",
            generatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let report = DiagnosticLogFormatter.buildExportReport(
            header: header,
            persistedLog: "persisted api_key=leak1",
            liveLogLines: ["live Authorization: Bearer leak2"]
        )

        #expect(report.contains("App: Wisimi 1.12.0 (33)"))
        #expect(report.contains("Active AI Provider: OpenRouter"))
        #expect(report.contains("--- Persistent Diagnostic Log ---"))
        #expect(report.contains("--- Current Process OSLog ---"))
        #expect(!report.contains("leak1"))
        #expect(!report.contains("leak2"))
    }
}
