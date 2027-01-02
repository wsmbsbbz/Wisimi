import CoreGraphics
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Wisimi
import WisimiCore

private enum TestArtworkLoadError: Error {
    case simulatedFailure
}

private actor LoadCounter {
    private var counts: [URL: Int] = [:]

    func record(_ url: URL) {
        counts[url, default: 0] += 1
    }

    func count(for url: URL) -> Int {
        counts[url, default: 0]
    }
}

private nonisolated final class EmptyWorksURLProtocol: URLProtocol, @unchecked Sendable {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let json = #"{"works":[],"pagination":{"currentPage":1,"pageSize":12,"totalCount":0}}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor SlowLoadGate {
    private var continuation: CheckedContinuation<Data, Error>?
    private var started = false

    func waitForRelease() async throws -> Data {
        started = true
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }

    func hasStarted() -> Bool {
        started
    }

    func release(returning data: Data) {
        continuation?.resume(returning: data)
        continuation = nil
    }

    func release(throwing error: Error) {
        continuation?.resume(throwing: error)
        continuation = nil
    }
}

@Suite("Ambient Artwork Palette Store")
struct AmbientArtworkPaletteStoreTests {
    @Test("Nil URL resets current palette and URL to dusk fallback")
    func nilURLResetsToDuskFallback() async throws {
        let url = try #require(URL(string: "https://example.com/cover-red.jpg"))
        let pixels = [RGBColor(r: 0.88, g: 0.22, b: 0.18)]
        let expected = AmbientPalette.extract(from: pixels)

        let store = AmbientArtworkPaletteStore(
            pixelSampler: { _ in pixels },
            dataLoader: { _ in Data([1]) }
        )

        store.loadPalette(for: url)
        try await waitUntil { store.currentPalette == expected }
        #expect(store.currentURL == url)

        store.loadPalette(for: nil)
        #expect(store.currentURL == nil)
        #expect(store.currentPalette == .duskFallback)
    }

    @Test("Cache hit skips data loader and respects LRU eviction at maxCacheCount")
    func cacheHitAvoidsReloadAndEnforcesLRUEviction() async throws {
        let urlA = try #require(URL(string: "https://example.com/cover-a.jpg"))
        let urlB = try #require(URL(string: "https://example.com/cover-b.jpg"))
        let urlC = try #require(URL(string: "https://example.com/cover-c.jpg"))

        let colorA = RGBColor(r: 0.90, g: 0.20, b: 0.20)
        let colorB = RGBColor(r: 0.20, g: 0.80, b: 0.30)
        let colorC = RGBColor(r: 0.20, g: 0.35, b: 0.90)

        let paletteA = AmbientPalette.extract(from: [colorA])
        let paletteB = AmbientPalette.extract(from: [colorB])
        let paletteC = AmbientPalette.extract(from: [colorC])

        let counter = LoadCounter()
        let store = AmbientArtworkPaletteStore(
            maxCacheCount: 2,
            pixelSampler: { data in
                switch data.first {
                case 1: [colorA]
                case 2: [colorB]
                case 3: [colorC]
                default: []
                }
            },
            dataLoader: { url in
                await counter.record(url)
                switch url {
                case urlA: return Data([1])
                case urlB: return Data([2])
                default: return Data([3])
                }
            }
        )

        store.loadPalette(for: urlA)
        try await waitUntil { store.cachedPalette(for: urlA) == paletteA }
        #expect(store.cachedCount == 1)
        #expect(await counter.count(for: urlA) == 1)

        store.loadPalette(for: urlB)
        try await waitUntil { store.cachedPalette(for: urlB) == paletteB }
        #expect(store.cachedCount == 2)
        #expect(await counter.count(for: urlB) == 1)

        // Touch urlA via cache hit so urlB becomes least-recently-used.
        store.loadPalette(for: urlA)
        #expect(store.currentURL == urlA)
        #expect(store.currentPalette == paletteA)
        #expect(await counter.count(for: urlA) == 1)

        // Loading urlC must evict urlB while retaining urlA and urlC.
        store.loadPalette(for: urlC)
        try await waitUntil { store.cachedPalette(for: urlC) == paletteC }
        #expect(store.cachedCount == 2)
        #expect(store.cachedPalette(for: urlB) == nil)
        #expect(store.cachedPalette(for: urlA) == paletteA)
        #expect(store.cachedPalette(for: urlC) == paletteC)
    }

    @Test("Rapid track switch ignores stale slow load completion")
    func rapidTrackSwitchIgnoresStaleSlowLoad() async throws {
        let slowURL = try #require(URL(string: "https://example.com/slow.jpg"))
        let fastURL = try #require(URL(string: "https://example.com/fast.jpg"))

        let slowColor = RGBColor(r: 0.92, g: 0.20, b: 0.15)
        let fastColor = RGBColor(r: 0.15, g: 0.45, b: 0.90)
        let expectedFast = AmbientPalette.extract(from: [fastColor])

        let gate = SlowLoadGate()
        let store = AmbientArtworkPaletteStore(
            pixelSampler: { data in
                data.first == 1 ? [slowColor] : [fastColor]
            },
            dataLoader: { url in
                if url == slowURL {
                    return try await gate.waitForRelease()
                }
                return Data([2])
            }
        )

        store.loadPalette(for: slowURL)
        while await !gate.hasStarted() {
            await Task.yield()
        }

        store.loadPalette(for: fastURL)
        try await waitUntil { store.currentPalette == expectedFast && store.currentURL == fastURL }

        await gate.release(returning: Data([1]))
        try await Task.sleep(for: .milliseconds(50))

        #expect(store.currentURL == fastURL)
        #expect(store.currentPalette == expectedFast)
        #expect(store.cachedPalette(for: slowURL) == nil)
    }

    @Test("Loader error falls back cleanly without overwriting a newer track")
    func loaderErrorFallsBackWithoutOverwritingNewerTrack() async throws {
        let goodURL = try #require(URL(string: "https://example.com/good.jpg"))
        let failURL = try #require(URL(string: "https://example.com/fail.jpg"))
        let slowFailURL = try #require(URL(string: "https://example.com/slow-fail.jpg"))
        let newerURL = try #require(URL(string: "https://example.com/newer.jpg"))

        let goodColor = RGBColor(r: 0.85, g: 0.35, b: 0.20)
        let newerColor = RGBColor(r: 0.25, g: 0.70, b: 0.85)
        let expectedGood = AmbientPalette.extract(from: [goodColor])
        let expectedNewer = AmbientPalette.extract(from: [newerColor])

        let gate = SlowLoadGate()
        let store = AmbientArtworkPaletteStore(
            pixelSampler: { data in
                data.first == 1 ? [goodColor] : [newerColor]
            },
            dataLoader: { url in
                switch url {
                case goodURL:
                    return Data([1])
                case newerURL:
                    return Data([2])
                case slowFailURL:
                    return try await gate.waitForRelease()
                default:
                    throw TestArtworkLoadError.simulatedFailure
                }
            }
        )

        store.loadPalette(for: goodURL)
        try await waitUntil { store.currentPalette == expectedGood }

        store.loadPalette(for: failURL)
        try await waitUntil { store.currentPalette == .duskFallback }
        #expect(store.currentURL == failURL)
        #expect(store.cachedPalette(for: failURL) == nil)

        store.loadPalette(for: slowFailURL)
        while await !gate.hasStarted() {
            await Task.yield()
        }

        store.loadPalette(for: newerURL)
        try await waitUntil { store.currentPalette == expectedNewer && store.currentURL == newerURL }

        await gate.release(throwing: TestArtworkLoadError.simulatedFailure)
        try await Task.sleep(for: .milliseconds(50))

        #expect(store.currentURL == newerURL)
        #expect(store.currentPalette == expectedNewer)
    }

    @Test("samplePixels decodes solid color CGImage and PNG Data accurately")
    func samplePixelsDecodesSolidColorCGImageAndPNGData() throws {
        let targetR = 204.0 / 255.0
        let targetG = 102.0 / 255.0
        let targetB = 51.0 / 255.0

        let opaqueCGImage = try makeSolidCGImage(
            width: 32,
            height: 32,
            r: targetR,
            g: targetG,
            b: targetB,
            a: 1.0
        )

        let cgPixels = AmbientArtworkPaletteStore.samplePixels(from: opaqueCGImage)
        #expect(cgPixels.count == 256)
        for pixel in cgPixels {
            #expect(abs(pixel.r - targetR) < 0.02)
            #expect(abs(pixel.g - targetG) < 0.02)
            #expect(abs(pixel.b - targetB) < 0.02)
        }

        let pngData = try #require(UIImage(cgImage: opaqueCGImage).pngData())
        let pngPixels = AmbientArtworkPaletteStore.samplePixels(from: pngData)
        #expect(pngPixels.count == 256)
        for pixel in pngPixels {
            #expect(abs(pixel.r - targetR) < 0.02)
            #expect(abs(pixel.g - targetG) < 0.02)
            #expect(abs(pixel.b - targetB) < 0.02)
        }

        let translucentCGImage = try makeSolidCGImage(
            width: 32,
            height: 32,
            r: targetR,
            g: targetG,
            b: targetB,
            a: 0.5
        )
        let translucentPixels = AmbientArtworkPaletteStore.samplePixels(from: translucentCGImage)
        #expect(translucentPixels.count == 256)
        for pixel in translucentPixels {
            #expect(abs(pixel.r - targetR) < 0.03)
            #expect(abs(pixel.g - targetG) < 0.03)
            #expect(abs(pixel.b - targetB) < 0.03)
        }

        let transparentCGImage = try makeSolidCGImage(width: 32, height: 32, r: 1, g: 0, b: 0, a: 0)
        #expect(AmbientArtworkPaletteStore.samplePixels(from: transparentCGImage).isEmpty)
        #expect(AmbientArtworkPaletteStore.samplePixels(from: Data()).isEmpty)
        #expect(AmbientArtworkPaletteStore.samplePixels(from: Data("not-an-image".utf8)).isEmpty)
    }

    @Test("ingestImage extracts palette directly and populates cache without invoking dataLoader")
    func ingestImagePopulatesCacheWithoutDataLoader() async throws {
        let url = try #require(URL(string: "file:///tmp/local-cover.png"))
        let cgImage = try makeSolidCGImage(width: 32, height: 32, r: 0.2, g: 0.55, b: 0.85, a: 1.0)
        let expected = AmbientPalette.extract(from: AmbientArtworkPaletteStore.samplePixels(from: cgImage))
        let image = UIImage(cgImage: cgImage)

        let counter = LoadCounter()
        let store = AmbientArtworkPaletteStore(
            dataLoader: { requestedURL in
                await counter.record(requestedURL)
                throw TestArtworkLoadError.simulatedFailure
            }
        )

        store.ingestImage(image, for: url)
        try await waitUntil { store.cachedPalette(for: url) == expected }

        #expect(store.currentURL == url)
        #expect(store.currentPalette == expected)
        #expect(store.cachedCount == 1)

        store.loadPalette(for: url)
        #expect(store.currentPalette == expected)
        #expect(await counter.count(for: url) == 0)
    }

    @Test("In-flight loadPalette for the same URL reuses the pending task without starting a duplicate fetch")
    func inFlightLoadDeduplicatesConcurrentFetch() async throws {
        let url = try #require(URL(string: "https://example.com/shared-inflight.jpg"))
        let color = RGBColor(r: 0.78, g: 0.32, b: 0.56)
        let expected = AmbientPalette.extract(from: [color])

        let counter = LoadCounter()
        let gate = SlowLoadGate()
        let store = AmbientArtworkPaletteStore(
            pixelSampler: { _ in [color] },
            dataLoader: { requestedURL in
                await counter.record(requestedURL)
                return try await gate.waitForRelease()
            }
        )

        store.loadPalette(for: url)
        while await !gate.hasStarted() {
            await Task.yield()
        }

        // Simulate PlayerView opening while WorksListView's load is still in flight.
        store.loadPalette(for: url)
        #expect(await counter.count(for: url) == 1)

        await gate.release(returning: Data([1]))
        try await waitUntil { store.currentPalette == expected }

        #expect(store.currentURL == url)
        #expect(store.cachedPalette(for: url) == expected)
        #expect(await counter.count(for: url) == 1)
    }

    @Test("ingestImage after cache hit skips resampling and preserves cached palette")
    func ingestImageAfterCacheHitSkipsResampling() async throws {
        let url = try #require(URL(string: "file:///tmp/already-cached-cover.png"))
        let cachedColor = RGBColor(r: 0.15, g: 0.65, b: 0.45)
        let cachedPalette = AmbientPalette.extract(from: [cachedColor])

        let counter = LoadCounter()
        let store = AmbientArtworkPaletteStore(
            pixelSampler: { _ in [cachedColor] },
            dataLoader: { requestedURL in
                await counter.record(requestedURL)
                return Data([1])
            }
        )

        store.loadPalette(for: url)
        try await waitUntil { store.cachedPalette(for: url) == cachedPalette }

        // Pass an image with a distinct color; cache hit must preserve the cached palette without resampling.
        let differentCGImage = try makeSolidCGImage(width: 32, height: 32, r: 0.90, g: 0.15, b: 0.15, a: 1.0)
        let differentImage = UIImage(cgImage: differentCGImage)
        store.ingestImage(differentImage, for: url)
        try await Task.sleep(for: .milliseconds(30))

        #expect(store.currentPalette == cachedPalette)
        #expect(store.cachedPalette(for: url) == cachedPalette)
        #expect(await counter.count(for: url) == 1)
    }

    @MainActor
    @Test("WorksListView and PlayerView share runtime playerPaletteStore without fallback flash or duplicate reads")
    func worksListAndPlayerSharePaletteStore() async throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-shared-palette-\(UUID().uuidString).png")
        let cgImage = try makeSolidCGImage(width: 64, height: 64, r: 0.85, g: 0.25, b: 0.30, a: 1.0)
        let pngData = try #require(UIImage(cgImage: cgImage).pngData())
        try pngData.write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let expected = AmbientPalette.extract(from: AmbientArtworkPaletteStore.samplePixels(from: pngData))
        let counter = LoadCounter()
        let sharedStore = AmbientArtworkPaletteStore(
            dataLoader: { requestedURL in
                await counter.record(requestedURL)
                return try await Data.load(from: requestedURL, maxBytes: 12_000_000)
            }
        )

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [EmptyWorksURLProtocol.self]
        let stubClient = ASMRClient(session: URLSession(configuration: sessionConfig))

        let suite = "wisimi.shared-palette-test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let snapshotStore = PlaybackSnapshotStore(defaults: defaults, key: "snapshot")
        let source = WorkSource(client: stubClient, library: .shared)
        let player = WorkAudioPlayer(
            source: source,
            narrationSettings: AINarrationSettings(),
            snapshotStore: snapshotStore
        )
        defer { player.clearCurrentPlaybackState() }

        let trackJSON = #"{"id":"track-1","title":"01 晚安","type":"audio","mediaStreamUrl":"\#(TestFixtures.silenceMP3URL.absoluteString)","duration":30}"#
        let track = try JSONDecoder().decode(TrackNode.self, from: Data(trackJSON.utf8))
        let work = WorkPresentation(
            reference: .asmrOne(4242),
            title: "共享色板测试",
            circle: "Wisimi",
            duration: 30,
            rating: nil,
            sales: nil,
            catalogCode: nil,
            hasSubtitle: false,
            coverURL: tempURL,
            tags: [],
            voiceActors: []
        )
        player.applyRestoredPlayback(
            context: (queue: [track], siblings: [track], index: 0),
            work: work,
            coverURL: tempURL,
            resumePosition: 0
        )

        let runtime = WisimiAppRuntime(
            client: stubClient,
            player: player,
            playerPaletteStore: sharedStore
        )
        #expect(runtime.playerPaletteStore === sharedStore)

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let host = UIHostingController(rootView: AnyView(WorksListView(runtime: runtime)))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true }

        try await waitUntil { sharedStore.currentPalette == expected }
        #expect(await counter.count(for: tempURL) == 1)

        let playerView = PlayerView(
            player: runtime.player,
            paletteStore: runtime.playerPaletteStore,
            openWorkDetail: {}
        )
        #expect(playerView.paletteStore === sharedStore)
        #expect(playerView.paletteStore.currentPalette == expected)
        #expect(playerView.paletteStore.currentPalette != .duskFallback)

        host.rootView = AnyView(NavigationStack { playerView })
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))

        #expect(sharedStore.currentPalette == expected)
        #expect(sharedStore.currentURL == tempURL)
        #expect(await counter.count(for: tempURL) == 1)
    }

    private func makeSolidCGImage(
        width: Int,
        height: Int,
        r: Double,
        g: Double,
        b: Double,
        a: Double
    ) throws -> CGImage {
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        context.setFillColor(red: r, green: g, blue: b, alpha: a)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }
}
