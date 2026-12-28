import CoreGraphics
import Foundation
import Testing
import UIKit
@testable import Wisimi

nonisolated private func isRunningOnMainThread() -> Bool {
    Thread.isMainThread
}

private actor SlowImageGate {
    private var continuation: CheckedContinuation<UIImage?, Error>?
    private var started = false
    private var cancelled = false

    func waitForRelease() async throws -> UIImage? {
        started = true
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
            }
        } onCancel: {
            Task { await self.markCancelled() }
        }
    }

    func markCancelled() {
        cancelled = true
    }

    func hasStarted() -> Bool {
        started
    }

    func wasCancelled() -> Bool {
        cancelled
    }

    func release(returning image: UIImage?) {
        continuation?.resume(returning: image)
        continuation = nil
    }
}

@Suite("Cover Image Downsample and Lifecycle")
struct CoverImageDownsampleTests {
    @Test("targetMaxPixelSize scales valid dimensions and falls back for missing or invalid sizes")
    func targetMaxPixelSizeCalculation() {
        #expect(
            LocalCoverImageLoader.targetMaxPixelSize(
                for: CGSize(width: 120, height: 90),
                displayScale: 3
            ) == 360
        )
        #expect(
            LocalCoverImageLoader.targetMaxPixelSize(
                for: CGSize(width: 48, height: 64.5),
                displayScale: 3
            ) == 194
        )
        #expect(
            LocalCoverImageLoader.targetMaxPixelSize(for: nil, displayScale: 3)
                == Int(ceil(LocalCoverImageLoader.defaultFallbackPointDimension * 3))
        )
        #expect(
            LocalCoverImageLoader.targetMaxPixelSize(for: .zero, displayScale: 2)
                == Int(ceil(LocalCoverImageLoader.defaultFallbackPointDimension * 2))
        )
        #expect(
            LocalCoverImageLoader.targetMaxPixelSize(
                for: CGSize(width: -10, height: 100),
                displayScale: 2
            ) == Int(ceil(LocalCoverImageLoader.defaultFallbackPointDimension * 2))
        )
        #expect(
            LocalCoverImageLoader.targetMaxPixelSize(
                for: CGSize(width: 100, height: 80),
                displayScale: 0
            ) == 100
        )
    }

    @Test("maxBytes guard rejects oversized local cover files and allows files within the cap")
    func maxBytesGuardEnforced() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coverURL = tempDir.appendingPathComponent("cover.png")
        let pngData = try makePNGData(width: 400, height: 300, r: 0.85, g: 0.25, b: 0.20)
        try pngData.write(to: coverURL, options: .atomic)
        #expect(pngData.count > 16)

        let tooSmallLimit = pngData.count - 1
        do {
            _ = try await LocalCoverImageLoader.loadDownsampledImage(
                from: coverURL,
                maxPixelSize: 300,
                scale: 2,
                maxBytes: tooSmallLimit
            )
            Issue.record("Expected DataLoadError.fileTooLarge when cover exceeds maxBytes")
        } catch let error as DataLoadError {
            #expect(error == .fileTooLarge(limitBytes: tooSmallLimit))
        }

        let rejectingLoader = LocalCoverImageLoader(maxBytes: tooSmallLimit)
        var rejectingCallbacks: [URL] = []
        await rejectingLoader.load(
            url: coverURL,
            targetSize: CGSize(width: 150, height: 112),
            displayScale: 2,
            onImageLoaded: { url, _ in rejectingCallbacks.append(url) }
        )
        #expect(rejectingLoader.phase == .failed(coverURL))
        #expect(rejectingLoader.loadedImage == nil)
        #expect(rejectingCallbacks.isEmpty)

        let acceptingLoader = LocalCoverImageLoader(maxBytes: pngData.count)
        var acceptedCallbacks: [URL] = []
        await acceptingLoader.load(
            url: coverURL,
            targetSize: CGSize(width: 150, height: 112),
            displayScale: 2,
            onImageLoaded: { url, _ in acceptedCallbacks.append(url) }
        )
        #expect(acceptingLoader.loadedURL == coverURL)
        #expect(acceptingLoader.loadedImage != nil)
        #expect(acceptedCallbacks == [coverURL])
    }

    @Test("Downsampling caps pixel dimensions to target times displayScale and runs off main thread")
    func downsamplingCapsDimensionsAndRunsOffMainThread() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let landscapeURL = tempDir.appendingPathComponent("landscape.png")
        try makePNGData(width: 1200, height: 900, r: 0.20, g: 0.55, b: 0.85)
            .write(to: landscapeURL, options: .atomic)

        let portraitURL = tempDir.appendingPathComponent("portrait.png")
        try makePNGData(width: 900, height: 1200, r: 0.20, g: 0.75, b: 0.35)
            .write(to: portraitURL, options: .atomic)

        let smallURL = tempDir.appendingPathComponent("small.png")
        try makePNGData(width: 64, height: 48, r: 0.90, g: 0.65, b: 0.15)
            .write(to: smallURL, options: .atomic)

        let corruptURL = tempDir.appendingPathComponent("corrupt.png")
        try Data("not-a-valid-image".utf8).write(to: corruptURL, options: .atomic)

        var ranOnMainThread: Bool?
        let loader = LocalCoverImageLoader(
            imageLoader: { url, maxPixelSize, scale in
                let onMain = isRunningOnMainThread()
                await MainActor.run { ranOnMainThread = onMain }
                return try await LocalCoverImageLoader.loadDownsampledImage(
                    from: url,
                    maxPixelSize: maxPixelSize,
                    scale: scale
                )
            }
        )

        let targetSize = CGSize(width: 120, height: 90)
        let displayScale: CGFloat = 3
        let expectedMaxPixels = 360

        await loader.load(url: landscapeURL, targetSize: targetSize, displayScale: displayScale)
        let landscapeImage = try #require(loader.loadedImage)
        let landscapeCG = try #require(landscapeImage.cgImage)
        #expect(ranOnMainThread == false)
        #expect(landscapeCG.width == expectedMaxPixels)
        #expect(landscapeCG.height == 270)
        #expect(landscapeImage.scale == displayScale)

        await loader.load(url: portraitURL, targetSize: targetSize, displayScale: displayScale)
        let portraitCG = try #require(loader.loadedImage?.cgImage)
        #expect(portraitCG.width == 270)
        #expect(portraitCG.height == expectedMaxPixels)

        await loader.load(url: smallURL, targetSize: targetSize, displayScale: displayScale)
        let smallCG = try #require(loader.loadedImage?.cgImage)
        #expect(smallCG.width == 64)
        #expect(smallCG.height == 48)

        await loader.load(url: corruptURL, targetSize: targetSize, displayScale: displayScale)
        #expect(loader.phase == .failed(corruptURL))
        #expect(loader.loadedImage == nil)
    }

    @Test("Rapid URL switch clears previous image immediately and drops stale slow completion")
    func rapidURLSwitchDropsStaleSlowLoad() async throws {
        let urlA = URL(fileURLWithPath: "/tmp/cover-a.png")
        let urlB = URL(fileURLWithPath: "/tmp/cover-b-slow.png")
        let urlC = URL(fileURLWithPath: "/tmp/cover-c-fast.png")

        let imageA = try makeSolidUIImage(width: 40, height: 30, r: 0.9, g: 0.1, b: 0.1)
        let imageB = try makeSolidUIImage(width: 60, height: 45, r: 0.1, g: 0.9, b: 0.1)
        let imageC = try makeSolidUIImage(width: 80, height: 60, r: 0.1, g: 0.2, b: 0.9)

        let gate = SlowImageGate()
        let loader = LocalCoverImageLoader(
            imageLoader: { url, _, _ in
                switch url {
                case urlA:
                    return imageA
                case urlB:
                    return try await gate.waitForRelease()
                case urlC:
                    return imageC
                default:
                    return nil
                }
            }
        )

        var loadedCallbacks: [URL] = []
        let recordCallback: (URL, UIImage) -> Void = { url, _ in
            loadedCallbacks.append(url)
        }

        await loader.load(url: urlA, targetSize: CGSize(width: 80, height: 60), displayScale: 2, onImageLoaded: recordCallback)
        #expect(loader.loadedURL == urlA)
        #expect(loader.loadedImage === imageA)
        #expect(loadedCallbacks == [urlA])

        let slowTask = Task {
            await loader.load(url: urlB, targetSize: CGSize(width: 80, height: 60), displayScale: 2, onImageLoaded: recordCallback)
        }
        while await !gate.hasStarted() {
            await Task.yield()
        }

        #expect(loader.phase == .loading(urlB))
        #expect(loader.loadedImage == nil)

        await loader.load(url: urlC, targetSize: CGSize(width: 80, height: 60), displayScale: 2, onImageLoaded: recordCallback)
        #expect(loader.loadedURL == urlC)
        #expect(loader.loadedImage === imageC)
        #expect(loadedCallbacks == [urlA, urlC])
        while await !gate.wasCancelled() {
            await Task.yield()
        }

        await gate.release(returning: imageB)
        await slowTask.value

        #expect(loader.loadedURL == urlC)
        #expect(loader.loadedImage === imageC)
        #expect(loadedCallbacks == [urlA, urlC])
    }

    @Test("Cancelling an in-flight load clears stale image and never writes cancelled result")
    func cancellationClearsStaleImageAndIgnoresLateResult() async throws {
        let urlA = URL(fileURLWithPath: "/tmp/cancel-a.png")
        let urlB = URL(fileURLWithPath: "/tmp/cancel-b.png")
        let remoteURL = try #require(URL(string: "https://example.com/remote-cover.jpg"))

        let imageA = try makeSolidUIImage(width: 40, height: 30, r: 0.8, g: 0.3, b: 0.2)
        let imageB = try makeSolidUIImage(width: 60, height: 45, r: 0.2, g: 0.8, b: 0.4)

        let gate = SlowImageGate()
        let loader = LocalCoverImageLoader(
            imageLoader: { url, _, _ in
                if url == urlA {
                    return imageA
                }
                return try await gate.waitForRelease()
            }
        )

        var loadedCallbacks: [URL] = []
        let recordCallback: (URL, UIImage) -> Void = { url, _ in
            loadedCallbacks.append(url)
        }

        await loader.load(url: urlA, targetSize: CGSize(width: 80, height: 60), displayScale: 2, onImageLoaded: recordCallback)
        #expect(loader.loadedImage === imageA)

        let cancelledTask = Task {
            await loader.load(url: urlB, targetSize: CGSize(width: 80, height: 60), displayScale: 2, onImageLoaded: recordCallback)
        }
        while await !gate.hasStarted() {
            await Task.yield()
        }
        #expect(loader.phase == .loading(urlB))
        #expect(loader.loadedImage == nil)

        cancelledTask.cancel()
        while await !gate.wasCancelled() {
            await Task.yield()
        }
        await gate.release(returning: imageB)
        await cancelledTask.value

        #expect(loader.phase == .idle)
        #expect(loader.loadedImage == nil)
        #expect(loader.loadedURL == nil)
        #expect(loadedCallbacks == [urlA])

        await loader.load(url: urlA, targetSize: CGSize(width: 80, height: 60), displayScale: 2, onImageLoaded: recordCallback)
        #expect(loader.loadedImage === imageA)

        await loader.load(url: remoteURL, targetSize: CGSize(width: 80, height: 60), displayScale: 2, onImageLoaded: recordCallback)
        #expect(loader.phase == .idle)
        #expect(loader.loadedImage == nil)

        await loader.load(url: urlA, targetSize: CGSize(width: 80, height: 60), displayScale: 2, onImageLoaded: recordCallback)
        #expect(loader.loadedImage === imageA)

        await loader.load(url: nil, targetSize: CGSize(width: 80, height: 60), displayScale: 2, onImageLoaded: recordCallback)
        #expect(loader.phase == .idle)
        #expect(loader.loadedImage == nil)

        let preCancelledTask = Task<Void, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await Data.load(from: urlA, maxBytes: LocalCoverImageLoader.defaultMaxBytes)
        }
        await #expect(throws: CancellationError.self) {
            try await preCancelledTask.value
        }
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cover-image-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSolidUIImage(
        width: Int,
        height: Int,
        r: Double,
        g: Double,
        b: Double
    ) throws -> UIImage {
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
        context.setFillColor(red: r, green: g, blue: b, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = try #require(context.makeImage())
        return UIImage(cgImage: cgImage)
    }

    private func makePNGData(
        width: Int,
        height: Int,
        r: Double,
        g: Double,
        b: Double
    ) throws -> Data {
        let image = try makeSolidUIImage(width: width, height: height, r: r, g: g, b: b)
        return try #require(image.pngData())
    }
}
