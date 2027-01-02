import CoreGraphics
import Foundation
import ImageIO
import Observation
import OSLog
import SwiftUI
import UIKit
import WisimiCore

@Observable
@MainActor
final class AmbientArtworkPaletteStore {
    private nonisolated static let logger = Logger(
        subsystem: "com.wsmbsbbz.wisimi",
        category: "AmbientArtworkPaletteStore"
    )
    private nonisolated static let sampleDimension = 16
    private nonisolated static let thumbnailMaxPixelSize = 64
    private nonisolated static let defaultMaxImageBytes = 12_000_000

    private(set) var currentPalette: AmbientPalette = .duskFallback
    private(set) var currentURL: URL?

    @ObservationIgnored private let maxCacheCount: Int
    @ObservationIgnored private let pixelSampler: @Sendable (Data) -> [RGBColor]
    @ObservationIgnored private let dataLoader: @Sendable (URL) async throws -> Data
    @ObservationIgnored private var cache: [URL: AmbientPalette] = [:]
    @ObservationIgnored private var cacheOrder: [URL] = []
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    var cachedCount: Int {
        cache.count
    }

    init(
        maxCacheCount: Int = 64,
        pixelSampler: @escaping @Sendable (Data) -> [RGBColor] = {
            AmbientArtworkPaletteStore.samplePixels(from: $0)
        },
        dataLoader: @escaping @Sendable (URL) async throws -> Data = {
            try await Data.load(from: $0, maxBytes: AmbientArtworkPaletteStore.defaultMaxImageBytes)
        }
    ) {
        self.maxCacheCount = max(0, maxCacheCount)
        self.pixelSampler = pixelSampler
        self.dataLoader = dataLoader
    }

    isolated deinit {
        loadTask?.cancel()
    }

    func cachedPalette(for url: URL) -> AmbientPalette? {
        cache[url]
    }

    func loadPalette(for url: URL?) {
        guard let url else {
            generation &+= 1
            loadTask?.cancel()
            loadTask = nil
            if currentURL != nil {
                currentURL = nil
            }
            if currentPalette != .duskFallback {
                currentPalette = .duskFallback
            }
            return
        }

        if let cached = cache[url] {
            generation &+= 1
            loadTask?.cancel()
            loadTask = nil
            touchLRU(url)
            if currentURL != url {
                currentURL = url
            }
            if currentPalette != cached {
                currentPalette = cached
            }
            return
        }

        if currentURL == url, loadTask != nil {
            return
        }

        generation &+= 1
        let activeGeneration = generation
        loadTask?.cancel()
        currentURL = url

        let dataLoader = self.dataLoader
        let pixelSampler = self.pixelSampler

        loadTask = Task.detached(priority: .utility) { [weak self] in
            do {
                let data = try await dataLoader(url)
                guard !Task.isCancelled else { return }
                let pixels = pixelSampler(data)
                guard !Task.isCancelled else { return }
                let palette: AmbientPalette? = pixels.isEmpty ? nil : AmbientPalette.extract(from: pixels)
                guard !Task.isCancelled else { return }
                await self?.finishLoad(url: url, generation: activeGeneration, palette: palette)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                await self?.handleLoadFailure(url: url, generation: activeGeneration, error: error)
            }
        }
    }

    func ingestImage(_ image: UIImage, for url: URL) {
        if let cached = cache[url] {
            generation &+= 1
            loadTask?.cancel()
            loadTask = nil
            touchLRU(url)
            if currentURL != url {
                currentURL = url
            }
            if currentPalette != cached {
                currentPalette = cached
            }
            return
        }

        let cgImage = image.cgImage
        let fallbackData = cgImage == nil ? image.jpegData(compressionQuality: 0.85) : nil

        generation &+= 1
        let activeGeneration = generation
        loadTask?.cancel()
        currentURL = url

        guard cgImage != nil || fallbackData != nil else {
            loadTask = nil
            Self.logger.warning(
                "Unable to extract pixel buffer from UIImage for \(url.lastPathComponent, privacy: .public); using fallback palette"
            )
            currentPalette = .duskFallback
            return
        }

        let pixelSampler = self.pixelSampler
        loadTask = Task.detached(priority: .utility) { [weak self] in
            let pixels: [RGBColor]
            if let cgImage {
                pixels = Self.samplePixels(from: cgImage)
            } else if let fallbackData {
                pixels = pixelSampler(fallbackData)
            } else {
                pixels = []
            }
            guard !Task.isCancelled else { return }
            let palette: AmbientPalette? = pixels.isEmpty ? nil : AmbientPalette.extract(from: pixels)
            guard !Task.isCancelled else { return }
            await self?.finishLoad(url: url, generation: activeGeneration, palette: palette)
        }
    }

    nonisolated static func samplePixels(from data: Data) -> [RGBColor] {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return []
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailMaxPixelSize
        ]
        let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
        guard let cgImage else { return [] }
        return samplePixels(from: cgImage)
    }

    nonisolated static func samplePixels(from cgImage: CGImage) -> [RGBColor] {
        let width = sampleDimension
        let height = sampleDimension
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            return []
        }

        var buffer = [UInt8](repeating: 0, count: width * height * bytesPerPixel)
        let drawn = buffer.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return [] }

        var pixels: [RGBColor] = []
        pixels.reserveCapacity(width * height)
        for index in stride(from: 0, to: buffer.count, by: bytesPerPixel) {
            let alphaByte = buffer[index + 3]
            guard alphaByte > 0 else { continue }
            let invAlpha = 1.0 / Double(alphaByte)
            let r = Double(buffer[index]) * invAlpha
            let g = Double(buffer[index + 1]) * invAlpha
            let b = Double(buffer[index + 2]) * invAlpha
            pixels.append(RGBColor(r: r, g: g, b: b))
        }
        return pixels
    }

    private func finishLoad(url: URL, generation activeGeneration: UInt64, palette: AmbientPalette?) {
        guard !Task.isCancelled, generation == activeGeneration, currentURL == url else { return }
        loadTask = nil
        guard let palette else {
            Self.logger.warning(
                "Decoded ambient artwork had no opaque pixels for \(url.lastPathComponent, privacy: .public); using fallback palette"
            )
            currentPalette = .duskFallback
            return
        }
        storeInCache(palette, for: url)
        currentPalette = palette
    }

    private func handleLoadFailure(url: URL, generation activeGeneration: UInt64, error: Error) {
        guard !Task.isCancelled, !(error is CancellationError) else { return }
        Self.logger.warning(
            "Failed to load ambient artwork for \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
        )
        guard generation == activeGeneration, currentURL == url else { return }
        loadTask = nil
        currentPalette = .duskFallback
    }

    private func touchLRU(_ url: URL) {
        if let index = cacheOrder.firstIndex(of: url) {
            cacheOrder.remove(at: index)
        }
        cacheOrder.append(url)
    }

    private func storeInCache(_ palette: AmbientPalette, for url: URL) {
        guard maxCacheCount > 0 else { return }
        cache[url] = palette
        touchLRU(url)
        while cacheOrder.count > maxCacheCount {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }
}

struct AmbientArtworkBackdrop: View {
    let palette: AmbientPalette

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Group {
            if reduceTransparency {
                LinearGradient(
                    colors: [
                        Color(palette.primary),
                        Color(palette.base)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                ZStack {
                    Color(palette.base)

                    ZStack {
                        RadialGradient(
                            colors: [
                                Color(palette.primary).opacity(0.92),
                                Color(palette.primary).opacity(0.35),
                                .clear
                            ],
                            center: UnitPoint(x: 0.18, y: 0.16),
                            startRadius: 12,
                            endRadius: 360
                        )

                        RadialGradient(
                            colors: [
                                Color(palette.secondary).opacity(0.82),
                                Color(palette.secondary).opacity(0.28),
                                .clear
                            ],
                            center: UnitPoint(x: 0.85, y: 0.48),
                            startRadius: 12,
                            endRadius: 340
                        )

                        RadialGradient(
                            colors: [
                                Color(palette.base).opacity(0.94),
                                Color(palette.base).opacity(0.45),
                                .clear
                            ],
                            center: UnitPoint(x: 0.5, y: 0.96),
                            startRadius: 12,
                            endRadius: 320
                        )
                    }
                    .blur(radius: 32)
                }
                .clipped()
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.55), value: palette)
    }
}

extension Color {
    init(_ rgb: RGBColor) {
        self.init(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: 1)
    }
}
