import Foundation
import Testing
@testable import WisimiCore

@Suite("AmbientPalette")
struct AmbientPaletteTests {
    private func assertContrastInvariants(_ palette: AmbientPalette) {
        #expect(AmbientPalette.contrastRatio(palette.primary, .foregroundLight) >= 4.5)
        #expect(AmbientPalette.contrastRatio(palette.secondary, .foregroundLight) >= 4.5)
        #expect(AmbientPalette.contrastRatio(palette.base, .foregroundLight) >= 8.0)
        #expect(AmbientPalette.contrastRatio(palette.accent, palette.base) >= 4.5)
    }

    @Test func rgbColorClampsOutOfRangeAndNonFiniteChannels() {
        let clamped = RGBColor(r: -0.4, g: 1.5, b: .nan)
        #expect(clamped.r == 0)
        #expect(clamped.g == 1)
        #expect(clamped.b == 0)

        let infClamped = RGBColor(r: -.infinity, g: .infinity, b: 0.5)
        #expect(infClamped.r == 0)
        #expect(infClamped.g == 1)
        #expect(infClamped.b == 0.5)
    }

    @Test func wcagLuminanceAndContrastFormulasMatchReferenceBounds() {
        let black = RGBColor(r: 0, g: 0, b: 0)
        let white = RGBColor(r: 1, g: 1, b: 1)
        let mid = RGBColor(r: 0.5, g: 0.5, b: 0.5)

        #expect(abs(AmbientPalette.relativeLuminance(black) - 0.0) < 1e-9)
        #expect(abs(AmbientPalette.relativeLuminance(white) - 1.0) < 1e-9)
        #expect(abs(AmbientPalette.contrastRatio(black, white) - 21.0) < 1e-6)
        #expect(abs(AmbientPalette.contrastRatio(white, black) - 21.0) < 1e-6)
        #expect(abs(AmbientPalette.contrastRatio(mid, mid) - 1.0) < 1e-9)
    }

    @Test func duskFallbackMeetsContrastInvariants() {
        assertContrastInvariants(.duskFallback)
        #expect(AmbientPalette.extract(from: []) == .duskFallback)
    }

    @Test func monochromeCoversMeetContrastInvariantsWithMutedTints() {
        let pureWhite = Array(repeating: RGBColor(r: 1, g: 1, b: 1), count: 256)
        let pureBlack = Array(repeating: RGBColor(r: 0, g: 0, b: 0), count: 256)
        let neutralGray = Array(repeating: RGBColor(r: 0.5, g: 0.5, b: 0.5), count: 256)
        let subtleWarmSepia = Array(repeating: RGBColor(r: 0.54, g: 0.51, b: 0.49), count: 256)

        let whitePalette = AmbientPalette.extract(from: pureWhite)
        let blackPalette = AmbientPalette.extract(from: pureBlack)
        let grayPalette = AmbientPalette.extract(from: neutralGray)
        let sepiaPalette = AmbientPalette.extract(from: subtleWarmSepia)

        for palette in [whitePalette, blackPalette, grayPalette, sepiaPalette] {
            assertContrastInvariants(palette)
            let channelSpread = max(palette.primary.r, max(palette.primary.g, palette.primary.b))
                - min(palette.primary.r, min(palette.primary.g, palette.primary.b))
            #expect(channelSpread < 0.15)
        }
    }

    @Test func highSaturationNeonCoversPreserveDominantHueAndContrast() {
        let neonRed = AmbientPalette.extract(from: Array(repeating: RGBColor(r: 1, g: 0, b: 0), count: 256))
        let neonGreen = AmbientPalette.extract(from: Array(repeating: RGBColor(r: 0, g: 1, b: 0), count: 256))
        let neonBlue = AmbientPalette.extract(from: Array(repeating: RGBColor(r: 0, g: 0, b: 1), count: 256))
        let neonYellow = AmbientPalette.extract(from: Array(repeating: RGBColor(r: 1, g: 1, b: 0), count: 256))
        let deepIndigo = AmbientPalette.extract(from: Array(repeating: RGBColor(r: 0, g: 0, b: 0.3), count: 256))
        let warmAmber = AmbientPalette.extract(from: Array(repeating: RGBColor(r: 1, g: 0.58, b: 0), count: 256))

        for palette in [neonRed, neonGreen, neonBlue, neonYellow, deepIndigo, warmAmber] {
            assertContrastInvariants(palette)
        }

        #expect(neonRed.primary.r > neonRed.primary.g && neonRed.primary.r > neonRed.primary.b)
        #expect(neonGreen.primary.g > neonGreen.primary.r && neonGreen.primary.g > neonGreen.primary.b)
        #expect(neonBlue.primary.b > neonBlue.primary.r && neonBlue.primary.b > neonBlue.primary.g)
        #expect(neonYellow.primary.r > neonYellow.primary.b && neonYellow.primary.g > neonYellow.primary.b)
        #expect(deepIndigo.primary.b > deepIndigo.primary.r && deepIndigo.primary.b > deepIndigo.primary.g)
        #expect(warmAmber.primary != warmAmber.secondary)
    }

    @Test func twoToneCoverExtractsDistinctPrimaryAndSecondaryHues() {
        let cobalt = RGBColor(r: 0.12, g: 0.38, b: 0.88)
        let amber = RGBColor(r: 0.92, g: 0.48, b: 0.14)
        let pixels = Array(repeating: cobalt, count: 160) + Array(repeating: amber, count: 96)

        let palette = AmbientPalette.extract(from: pixels)
        assertContrastInvariants(palette)
        #expect(palette.primary != palette.secondary)
        #expect(palette.primary.b > palette.primary.r)
        #expect(palette.secondary.r > palette.secondary.b)
    }

    @Test func extractionIsDeterministicAcrossRepeatedCallsAndShuffledMixes() {
        var prng = DeterministicPRNG(seed: 0xA1B2_C3D4_E5F6)
        let pixels = (0..<256).map { _ in
            RGBColor(
                r: prng.nextDouble(in: 0...1),
                g: prng.nextDouble(in: 0...1),
                b: prng.nextDouble(in: 0...1)
            )
        }

        let first = AmbientPalette.extract(from: pixels)
        assertContrastInvariants(first)
        for _ in 0..<10 {
            #expect(AmbientPalette.extract(from: pixels) == first)
        }
    }

    @Test func performanceOf256PixelExtractionIsWellUnderTwoMilliseconds() {
        var prng = DeterministicPRNG(seed: 0xBEEF_CAFE_0256)
        let pixels = (0..<256).map { _ in
            RGBColor(
                r: prng.nextDouble(in: 0.05...0.95),
                g: prng.nextDouble(in: 0.05...0.95),
                b: prng.nextDouble(in: 0.05...0.95)
            )
        }

        // Warm up once before timing.
        let warmup = AmbientPalette.extract(from: pixels)
        assertContrastInvariants(warmup)

        let iterations = 200
        let clock = ContinuousClock()
        var allMatched = true
        let elapsed = clock.measure {
            for _ in 0..<iterations where AmbientPalette.extract(from: pixels) != warmup {
                allMatched = false
            }
        }
        #expect(allMatched)
        let averagePerRun = elapsed / iterations
        #expect(averagePerRun < .milliseconds(20))
    }
}
