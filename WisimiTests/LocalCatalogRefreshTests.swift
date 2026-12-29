import Foundation
import Testing
import WisimiCore
@testable import Wisimi

@MainActor
struct LocalCatalogRefreshTests {
    @Test func downloadNotificationsInvalidateBeforeTheNextReadAndCoalesce() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: directory) }
        let library = LocalWorkLibrary(directory: directory, requiresSecurityScope: false)
        let downloads = DownloadStore(directory: directory, library: library, configuration: .ephemeral)
        defer { downloads.closeForCheck() }
        try await waitUntil({ downloads.isReady }, maxAttempts: 1000)
        let empty = try await library.page(1, pageSize: 12, refresh: false)
        #expect(empty.works.isEmpty)

        let id = UUID()
        let folder = directory.appendingPathComponent(id.uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let entry = LocalWorkEntry(id: id, importedAt: Date(), folderName: "作品", metadata: LocalWorkMetadata(),
                                   hasSubtitle: false, metadataWarning: nil)
        try LocalWorkLibrary.writeManifest(LocalWorkManifest(entry: entry, tracks: []), in: directory)
        let unchanged = try await library.page(1, pageSize: 12, refresh: false)
        #expect(unchanged.works.isEmpty)
        downloads.notifyCatalogChanged()
        downloads.notifyCatalogChanged()
        let updated = try await library.page(1, pageSize: 12, refresh: false)
        #expect(updated.works.map(\.id) == [.local(id)])

        try files.removeItem(at: folder)
        let cached = try await library.page(1, pageSize: 12, refresh: false)
        #expect(cached.works.map(\.id) == [.local(id)])
        downloads.notifyCatalogChanged()
        let titles = try await library.workTitles(for: [id])
        #expect(titles.isEmpty)
    }

    @Test func subtitleAndDeletionMutationsReuseTheCatalogAndClampTheLastPage() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: directory) }
        let library = LocalWorkLibrary(directory: directory, requiresSecurityScope: false)
        let ids = (0...12).map { _ in UUID() }
        for (offset, id) in ids.enumerated() {
            try files.createDirectory(at: directory.appendingPathComponent(id.uuidString), withIntermediateDirectories: true)
            let entry = LocalWorkEntry(id: id, importedAt: Date(timeIntervalSince1970: Double(offset)), folderName: "作品",
                                       metadata: LocalWorkMetadata(), hasSubtitle: true, metadataWarning: nil)
            try LocalWorkLibrary.writeManifest(LocalWorkManifest(entry: entry, tracks: []), in: directory)
        }
        let second = try await library.page(2, pageSize: 12, refresh: false)
        #expect(second.works.map(\.id) == [.local(ids[0])])
        #expect(second.works.first?.hasSubtitle == true)

        try files.createDirectory(at: directory.appendingPathComponent(UUID().uuidString), withIntermediateDirectories: true)
        await library.refreshSubtitleAvailability(for: ids[0], storage: AISubtitleStorage(directory: directory))
        let updated = try await library.page(2, pageSize: 12, refresh: false)
        #expect(updated.works.first?.hasSubtitle == false)
        #expect(updated.unreadableCount == 0)

        try await library.remove(ids[0])
        let remaining = try await library.page(2, pageSize: 12, refresh: false)
        #expect(remaining.pagination.currentPage == 1)
        #expect(remaining.works.count == 12)
        #expect(remaining.unreadableCount == 0)
        let refreshed = try await library.page(1, pageSize: 12, refresh: true)
        #expect(refreshed.unreadableCount == 1)
    }
}
