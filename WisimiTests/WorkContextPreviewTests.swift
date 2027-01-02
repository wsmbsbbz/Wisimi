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

    @Test("A cold or warm main cover does not request the thumbnail")
    func mainCover() async throws {
        let cache = RemoteCoverCache()
        let main = try #require(URL(string: "https://example.org/main.jpg"))
        let thumbnail = try #require(URL(string: "https://example.org/thumbnail.jpg"))
        let mainImage = UIGraphicsImageRenderer(size: CGSize(width: 560, height: 420)).image { _ in }
        var requests: [URL] = []
        for _ in 0 ..< 2 {
            let image = try await cache.loadFirst([main, thumbnail]) { url in
                requests.append(url)
                return mainImage
            }
            #expect(image === mainImage)
        }
        #expect(requests == [main])
    }

    @Test("A failed main cover uses the thumbnail without caching it as the main cover", arguments: [true, false])
    func thumbnailFallback(httpError: Bool) async throws {
        let cache = RemoteCoverCache()
        let main = try #require(URL(string: "https://example.org/main.jpg"))
        let thumbnail = try #require(URL(string: "https://example.org/thumbnail.jpg"))
        let thumbnailImage = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 180)).image { _ in }
        var requests: [URL] = []
        for _ in 0 ..< 2 {
            let image = try await cache.loadFirst([main, thumbnail]) { url in
                requests.append(url)
                if url == thumbnail { return thumbnailImage }
                if httpError { throw URLError(.badServerResponse) }
                return LocalCoverImageLoader.downsampleImage(from: Data("bad image".utf8), maxPixelSize: 1260)
            }
            #expect(image === thumbnailImage)
        }
        #expect(requests == [main, thumbnail, main])
        #expect(cache.image(for: main) == nil)
    }

    @Test("A cancelled card does not load its thumbnail or replace another card's cover")
    func cancelledCover() async throws {
        let cache = RemoteCoverCache()
        let main = try #require(URL(string: "https://example.org/main.jpg"))
        let thumbnail = try #require(URL(string: "https://example.org/thumbnail.jpg"))
        let next = try #require(URL(string: "https://example.org/next.jpg"))
        let nextImage = UIGraphicsImageRenderer(size: CGSize(width: 560, height: 420)).image { _ in }
        var finishMain: CheckedContinuation<Void, Never>?
        let old = Task {
            try await cache.loadFirst([main, thumbnail]) { url in
                #expect(url == main)
                await withCheckedContinuation { finishMain = $0 }
                return nil
            }
        }
        try await waitUntil { finishMain != nil }
        old.cancel()
        let newImage = try await cache.loadFirst([next]) { _ in nextImage }
        finishMain?.resume()
        await #expect(throws: CancellationError.self) { try await old.value }
        #expect(newImage === nextImage)
        #expect(cache.image(for: thumbnail) == nil)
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

    @Test("Preview and quick-filter metadata trims whitespace, drops blanks, and deduplicates duplicate NameItem IDs")
    func trimmedMetadataAndDeduplicatedIDsInPreview() {
        let work = WorkPresentation(
            reference: .asmrOne(42),
            title: "测试作品",
            circle: "  夜风社团 \n",
            duration: 1800,
            rating: 4.5,
            sales: nil,
            catalogCode: nil,
            hasSubtitle: true,
            coverURL: nil,
            tags: [
                NameItem(id: FlexibleID("t1"), name: "  耳かき \n"),
                NameItem(id: FlexibleID("t1"), name: "重复标签"),
                NameItem(id: FlexibleID("t2"), name: "  \t\n "),
                NameItem(id: FlexibleID("t3"), name: "  ASMR/囁き ")
            ],
            voiceActors: [
                NameItem(id: FlexibleID("v1"), name: " \n声优A  "),
                NameItem(id: FlexibleID("v1"), name: "重复声优"),
                NameItem(id: FlexibleID("v2"), name: "A$B")
            ]
        )

        #expect(work.trimmedCircleName == "夜风社团")
        #expect(work.trimmedTags == [
            NameItem(id: FlexibleID("t1"), name: "耳かき"),
            NameItem(id: FlexibleID("t3"), name: "ASMR/囁き")
        ])
        #expect(work.trimmedVoiceActors == [
            NameItem(id: FlexibleID("v1"), name: "声优A"),
            NameItem(id: FlexibleID("v2"), name: "A$B")
        ])

        let host = UIHostingController(rootView: WorkContextPreviewCard(work: work).dynamicTypeSize(.large))
        let size = host.sizeThatFits(in: CGSize(width: 402, height: 874))
        #expect(size.height > 0 && size.height <= 526)
    }
}
