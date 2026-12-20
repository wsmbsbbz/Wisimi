import Foundation
import Testing
@testable import Wisimi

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
}
