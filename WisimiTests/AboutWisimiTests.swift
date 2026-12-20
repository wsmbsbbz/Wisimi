import Foundation
import Testing
@testable import Wisimi
import WisimiCore

@Suite("About Wisimi Metadata")
struct AboutWisimiTests {
    @Test("Reads display name, version, build, and repository URL dynamically")
    func readsBundleMetadata() {
        let info: [String: Any] = [
            "CFBundleDisplayName": "Wisimi Preview",
            "CFBundleName": "Wisimi",
            "CFBundleShortVersionString": "1.12.0",
            "CFBundleVersion": "33"
        ]
        let metadata = WisimiAppMetadata(infoDictionary: info)

        #expect(metadata.name == "Wisimi Preview")
        #expect(metadata.version == "1.12.0")
        #expect(metadata.build == "33")
        #expect(metadata.versionDescription == "1.12.0 (33)")
        #expect(metadata.repositoryURL == URL(string: "https://github.com/wsmbsbbz/Wisimi"))
    }

    @Test("Falls back cleanly when metadata fields are missing or blank")
    func fallsBackForMissingFields() {
        let info: [String: Any] = [
            "CFBundleDisplayName": "   ",
            "CFBundleName": "",
            "CFBundleShortVersionString": " ",
            "CFBundleVersion": ""
        ]
        let metadata = WisimiAppMetadata(infoDictionary: info, repositoryURLString: "")

        #expect(metadata.name == "Wisimi")
        #expect(metadata.version == "—")
        #expect(metadata.build == "—")
        #expect(metadata.versionDescription == "— (—)")
        #expect(metadata.repositoryURL == nil)
    }

    @Test("Uses CFBundleName when CFBundleDisplayName is absent")
    func fallsBackToBundleName() {
        let metadata = WisimiAppMetadata(infoDictionary: [
            "CFBundleName": "Wisimi Dev",
            "CFBundleShortVersionString": "2.0.0",
            "CFBundleVersion": "100"
        ])

        #expect(metadata.name == "Wisimi Dev")
        #expect(metadata.versionDescription == "2.0.0 (100)")
    }

    @Test("Feedback URL includes non-sensitive environment summary and redacts secrets")
    func buildsSanitizedFeedbackURL() throws {
        let url = try #require(
            DiagnosticLogService.feedbackIssueURL(
                appName: "Wisimi",
                version: "1.12.0",
                build: "33",
                activeProvider: "OpenRouter sk-or-v1-1234567890abcdef123456",
                osVersion: "27.0.0",
                deviceModel: "iPhone17,1"
            )
        )
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let body = components.queryItems?.first(where: { $0.name == "body" })?.value ?? ""

        #expect(url.host == "github.com")
        #expect(url.path == "/wsmbsbbz/Wisimi/issues/new")
        #expect(body.contains("Wisimi 1.12.0 (33)"))
        #expect(body.contains("iOS 27.0.0 (iPhone17,1)"))
        #expect(!body.contains("sk-or-v1-1234567890abcdef123456"))
    }

    @Test("DiagnosticLogService records, exports redacted report, and clears")
    func exportsRedactedDiagnosticReport() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-diag-service-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let service = DiagnosticLogService(directoryURL: tempDir, maxSegmentBytes: 4096)
        service.record(
            level: .error,
            category: "Test",
            message: "request failed Authorization: Bearer secretToken123"
        )
        let report = await service.exportReport(
            appName: "Wisimi",
            version: "1.12.0",
            build: "33",
            activeProvider: "OpenRouter",
            includeLiveOSLog: false
        )

        #expect(report.contains("App: Wisimi 1.12.0 (33)"))
        #expect(report.contains("request failed"))
        #expect(!report.contains("secretToken123"))

        let beforeClear = await service.persistedByteCount()
        #expect(beforeClear > 0)

        await service.clearLogs()
        let afterClear = await service.persistedByteCount()
        #expect(afterClear == 0)
    }
}
