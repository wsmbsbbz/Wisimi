import CoreGraphics
import Foundation
import ImageIO
import Observation
import OSLog
import SwiftUI
import UIKit

@Observable
@MainActor
final class LocalCoverImageLoader {
    enum Phase: Equatable {
        case idle
        case loading(URL)
        case loaded(URL, UIImage, maxPixelSize: Int)
        case failed(URL)
    }

    nonisolated static let defaultMaxBytes = 12_000_000
    nonisolated static let defaultFallbackPointDimension: CGFloat = 420

    private nonisolated static let logger = Logger(
        subsystem: "com.wsmbsbbz.wisimi",
        category: "CoverImage"
    )

    private(set) var phase: Phase = .idle

    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var activeTask: Task<UIImage?, Error>?
    @ObservationIgnored private let imageLoader: @Sendable (URL, Int, CGFloat) async throws -> UIImage?

    var loadedImage: UIImage? {
        guard case .loaded(_, let image, _) = phase else { return nil }
        return image
    }

    var loadedURL: URL? {
        guard case .loaded(let url, _, _) = phase else { return nil }
        return url
    }

    init(
        maxBytes: Int = LocalCoverImageLoader.defaultMaxBytes,
        imageLoader: (@Sendable (URL, Int, CGFloat) async throws -> UIImage?)? = nil
    ) {
        self.imageLoader = imageLoader ?? { url, maxPixelSize, scale in
            try await Self.loadDownsampledImage(
                from: url,
                maxPixelSize: maxPixelSize,
                scale: scale,
                maxBytes: maxBytes
            )
        }
    }

    isolated deinit {
        activeTask?.cancel()
    }

    func cancel() {
        generation &+= 1
        activeTask?.cancel()
        activeTask = nil
        if case .idle = phase {
            return
        }
        phase = .idle
    }

    func load(
        url: URL?,
        targetSize: CGSize?,
        displayScale: CGFloat,
        onImageLoaded: ((URL, UIImage) -> Void)? = nil
    ) async {
        guard let url, url.isFileURL else {
            cancel()
            return
        }

        let maxPixelSize = Self.targetMaxPixelSize(for: targetSize, displayScale: displayScale)
        let scale = Self.normalizedDisplayScale(displayScale)

        if case .loaded(let loadedURL, _, let loadedMaxPixelSize) = phase,
           loadedURL == url,
           loadedMaxPixelSize >= maxPixelSize {
            return
        }

        generation &+= 1
        let activeGeneration = generation
        activeTask?.cancel()
        activeTask = nil

        guard !Task.isCancelled else {
            phase = .idle
            return
        }

        phase = .loading(url)

        let loader = imageLoader
        let decodeTask = Task.detached(priority: .userInitiated) { () async throws -> UIImage? in
            try Task.checkCancellation()
            return try await loader(url, maxPixelSize, scale)
        }
        activeTask = decodeTask

        do {
            let image = try await withTaskCancellationHandler {
                try await decodeTask.value
            } onCancel: {
                decodeTask.cancel()
            }
            guard !Task.isCancelled, generation == activeGeneration else {
                clearIfCurrent(generation: activeGeneration)
                return
            }
            activeTask = nil
            if let image {
                phase = .loaded(url, image, maxPixelSize: maxPixelSize)
                onImageLoaded?(url, image)
            } else {
                Self.logger.warning(
                    "Failed to decode local cover image for \(url.lastPathComponent, privacy: .public)"
                )
                phase = .failed(url)
            }
        } catch is CancellationError {
            clearIfCurrent(generation: activeGeneration)
        } catch {
            if Task.isCancelled || generation != activeGeneration {
                clearIfCurrent(generation: activeGeneration)
                return
            }
            activeTask = nil
            Self.logger.warning(
                "Failed to load local cover image for \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            phase = .failed(url)
        }
    }

    private func clearIfCurrent(generation activeGeneration: UInt64) {
        guard generation == activeGeneration else { return }
        activeTask = nil
        phase = .idle
    }

    nonisolated static func normalizedDisplayScale(_ displayScale: CGFloat) -> CGFloat {
        displayScale.isFinite && displayScale > 0 ? displayScale : 1
    }

    nonisolated static func targetMaxPixelSize(
        for size: CGSize?,
        displayScale: CGFloat
    ) -> Int {
        let scale = normalizedDisplayScale(displayScale)
        let pointDimension: CGFloat
        if let size,
           size.width.isFinite, size.height.isFinite,
           size.width > 0, size.height > 0 {
            pointDimension = max(size.width, size.height)
        } else {
            pointDimension = defaultFallbackPointDimension
        }
        return max(1, Int(ceil(pointDimension * scale)))
    }

    nonisolated static func downsampleImage(
        from data: Data,
        maxPixelSize: Int,
        scale: CGFloat = 1
    ) -> UIImage? {
        guard !data.isEmpty, maxPixelSize > 0 else { return nil }
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage, scale: normalizedDisplayScale(scale), orientation: .up)
    }

    nonisolated static func loadDownsampledImage(
        from url: URL,
        maxPixelSize: Int,
        scale: CGFloat,
        maxBytes: Int = defaultMaxBytes
    ) async throws -> UIImage? {
        try Task.checkCancellation()
        let normalizedScale = normalizedDisplayScale(scale)
        let task = Task.detached(priority: .userInitiated) { () async throws -> UIImage? in
            try Task.checkCancellation()
            let data = try await Data.load(from: url, maxBytes: maxBytes)
            try Task.checkCancellation()
            return downsampleImage(from: data, maxPixelSize: maxPixelSize, scale: normalizedScale)
        }
        return try await withTaskCancellationHandler {
            do {
                let image = try await task.value
                try Task.checkCancellation()
                return image
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            task.cancel()
        }
    }
}

@MainActor
final class RemoteCoverCache {
    private let images = NSCache<NSURL, UIImage>()

    init() {
        images.totalCostLimit = 48 * 1024 * 1024
        images.countLimit = 64
    }

    func image(for url: URL) -> UIImage? {
        images.object(forKey: url as NSURL)
    }

    private struct Request {
        let task: Task<UIImage?, Error>
        var consumers: Set<UUID> = []
    }

    private var pending: [URL: Request] = [:]

    func load(_ url: URL, decode: @escaping @MainActor () async throws -> UIImage?) async throws -> UIImage? {
        try Task.checkCancellation()
        if let cached = image(for: url) { return cached }
        let consumer = UUID()
        var request = pending[url] ?? Request(task: Task { try await decode() })
        request.consumers.insert(consumer)
        pending[url] = request
        defer { release(consumer, for: url) }

        let image = try await withTaskCancellationHandler {
            try await request.task.value
        } onCancel: {
            Task { @MainActor in self.release(consumer, for: url) }
        }
        try Task.checkCancellation()
        guard let image, let pixels = image.cgImage else { return nil }
        images.setObject(image, forKey: url as NSURL, cost: pixels.bytesPerRow * pixels.height)
        return image
    }

    func loadFirst(
        _ urls: [URL],
        decode: @escaping @MainActor (URL) async throws -> UIImage?
    ) async throws -> UIImage? {
        var lastError: Error?
        for url in urls {
            try Task.checkCancellation()
            do {
                if let image = try await load(url, decode: { try await decode(url) }) {
                    return image
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
        }
        if let lastError { throw lastError }
        return nil
    }

    private func release(_ consumer: UUID, for url: URL) {
        guard pending[url]?.consumers.remove(consumer) != nil, pending[url]?.consumers.isEmpty == true else { return }
        pending.removeValue(forKey: url)?.task.cancel()
    }
}

private struct RemoteCoverCacheKey: EnvironmentKey {
    static let defaultValue = RemoteCoverCache()
}

extension EnvironmentValues {
    var remoteCoverCache: RemoteCoverCache {
        get { self[RemoteCoverCacheKey.self] }
        set { self[RemoteCoverCacheKey.self] = newValue }
    }
}

struct CoverImage: View {
    @Environment(\.remoteCoverCache) private var remoteCache
    private static let logger = Logger(subsystem: "com.wsmbsbbz.wisimi", category: "RemoteCover")

    enum ContentMode {
        case fill
        case fit
    }

    private struct LocalLoadKey: Equatable {
        let url: URL
        let maxPixelSize: Int
    }

    let url: URL?
    let cornerRadius: CGFloat
    var size: CGSize?
    var contentMode: ContentMode = .fill
    var onImageLoaded: ((URL, UIImage) -> Void)?
    var fallbackURL: URL?

    @Environment(\.displayScale) private var displayScale
    @State private var localLoader = LocalCoverImageLoader()
    @State private var remoteResult: (urls: [URL], image: UIImage?)?

    private var localLoadKey: LocalLoadKey? {
        guard let url, url.isFileURL else { return nil }
        return LocalLoadKey(
            url: url,
            maxPixelSize: LocalCoverImageLoader.targetMaxPixelSize(for: size, displayScale: displayScale)
        )
    }

    var body: some View {
        Group {
            if let url, url.isFileURL {
                localCoverContent(for: url)
            } else if let url {
                let urls = [url] + (fallbackURL.map { [$0] } ?? [])
                remoteCoverContent(for: url, candidates: urls)
                    .task(id: urls) { await loadRemoteCover(urls) }
            } else {
                placeholder
            }
        }
        .task(id: localLoadKey) {
            guard let localLoadKey else {
                localLoader.cancel()
                return
            }
            await localLoader.load(
                url: localLoadKey.url,
                targetSize: size,
                displayScale: displayScale,
                onImageLoaded: onImageLoaded
            )
        }
        .frame(width: size?.width, height: size?.height)
        .frame(maxWidth: size == nil ? .infinity : nil, maxHeight: size == nil ? .infinity : nil)
        .background(.quaternary)
        .clipShape(.rect(cornerRadius: cornerRadius))
        .clipped()
    }

    @ViewBuilder
    private func remoteCoverContent(for url: URL, candidates: [URL]) -> some View {
        if let image = remoteCache.image(for: url) {
            artwork(Image(uiImage: image))
        } else if let remoteResult, remoteResult.urls == candidates, let image = remoteResult.image {
            artwork(Image(uiImage: image))
        } else if let fallbackURL, let image = remoteCache.image(for: fallbackURL) {
            artwork(Image(uiImage: image))
        } else if remoteResult?.urls == candidates {
            placeholder
        } else {
            ProgressView()
        }
    }

    private func loadRemoteCover(_ urls: [URL]) async {
        let image: UIImage?
        let scale = displayScale
        do {
            image = try await remoteCache.loadFirst(urls) { url in
                try await LocalCoverImageLoader.loadDownsampledImage(
                    from: url,
                    maxPixelSize: LocalCoverImageLoader.targetMaxPixelSize(for: nil, displayScale: scale),
                    scale: scale
                )
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            Self.logger.warning("Remote cover load failed: \(error.localizedDescription, privacy: .private)")
            image = nil
        }
        guard !Task.isCancelled else { return }
        remoteResult = (urls, image)
    }

    @ViewBuilder
    private func localCoverContent(for url: URL) -> some View {
        switch localLoader.phase {
        case .loaded(let loadedURL, let image, _) where loadedURL == url:
            artwork(Image(uiImage: image))
        case .failed(let failedURL) where failedURL == url:
            placeholder
        case .idle, .loading, .loaded, .failed:
            Color.clear
        }
    }

    private var placeholderFont: Font {
        if let size, min(size.width, size.height) < 60 {
            return .title3
        }
        return .largeTitle
    }

    private var placeholder: some View {
        Image(systemName: "photo")
            .font(placeholderFont)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityHidden(true)
    }

    private func artwork(_ image: Image) -> some View {
        image.resizable().aspectRatio(contentMode: contentMode == .fill ? .fill : .fit)
    }
}
