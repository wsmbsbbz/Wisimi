import SwiftUI
import Testing
import UIKit
@testable import Wisimi

@MainActor
@Suite("Work context preview")
struct WorkContextPreviewTests {
    @Test("A long title and many chips fit the iPhone 16 Pro preview area without scaling the card")
    func boundedPreview() {
        let longName = String(repeating: "长标题和标签", count: 12)
        let items = (0 ..< 18).map { NameItem(id: FlexibleID("item-\($0)"), name: longName) }
        let work = WorkPresentation(
            reference: .asmrOne(1), title: longName, circle: longName,
            duration: 7200, rating: 4.8, sales: nil, catalogCode: nil,
            hasSubtitle: true, coverURL: nil, tags: items, voiceActors: items
        )
        let host = UIHostingController(rootView: WorkContextPreviewCard(work: work).dynamicTypeSize(.large))
        let size = host.sizeThatFits(in: CGSize(width: 402, height: 874))
        #expect(size.height > size.width)
        #expect(size.height <= 526)
    }

    @Test("A preview gets the decoded row image synchronously and does not decode again")
    func reuseCover() async throws {
        let cache = RemoteCoverCache()
        let url = try #require(URL(string: "https://example.org/cover.jpg"))
        let other = try #require(URL(string: "https://example.org/other.jpg"))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { _ in }
        let row = try await cache.load(url) { image }
        #expect(row === image)
        #expect(cache.image(for: url) === image)
        #expect(cache.image(for: other) == nil)
        let preview = try await cache.load(url) {
            Issue.record("Decoded the same cover twice")
            return nil
        }
        #expect(preview === image)
    }

    @Test("A preview joins a pending cover even if its row disappears")
    func concurrentPreview() async throws {
        let cache = RemoteCoverCache()
        let url = try #require(URL(string: "https://example.org/slow.jpg"))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { _ in }
        var resume: CheckedContinuation<UIImage?, Never>?
        let row = Task {
            try await cache.load(url) {
                let result = await withCheckedContinuation { resume = $0 }
                try Task.checkCancellation()
                return result
            }
        }
        try await waitUntil { resume != nil }
        var started = false
        let preview = Task {
            started = true
            return try await cache.load(url) {
                Issue.record("Started a second decode for a pending image")
                return nil
            }
        }
        try await waitUntil { started }
        row.cancel()
        resume?.resume(returning: image)
        _ = await row.result
        let result = try await preview.value
        #expect(result === image)
        #expect(cache.image(for: url) === image)
    }

    @Test("A failed decode can be retried")
    func retryCover() async throws {
        let cache = RemoteCoverCache()
        let url = try #require(URL(string: "https://example.org/cover.jpg"))
        let failed = try await cache.load(url) { nil }
        #expect(failed == nil)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { _ in }
        let retried = try await cache.load(url) { image }
        #expect(retried === image)
    }
}
