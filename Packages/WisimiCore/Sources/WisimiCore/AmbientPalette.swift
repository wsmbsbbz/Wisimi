import Foundation

public struct RGBColor: Equatable, Sendable {
    public let r: Double
    public let g: Double
    public let b: Double

    public init(r: Double, g: Double, b: Double) {
        self.r = Self.clampUnit(r)
        self.g = Self.clampUnit(g)
        self.b = Self.clampUnit(b)
    }

    public static let foregroundLight = RGBColor(
        r: 247.0 / 255.0,
        g: 248.0 / 255.0,
        b: 250.0 / 255.0
    )

    private static func clampUnit(_ value: Double) -> Double {
        guard !value.isNaN else { return 0 }
        return min(max(value, 0), 1)
    }
}

public struct AmbientPalette: Equatable, Sendable {
    public let primary: RGBColor
    public let secondary: RGBColor
    public let base: RGBColor
    public let accent: RGBColor

    public init(
        primary: RGBColor,
        secondary: RGBColor,
        base: RGBColor,
        accent: RGBColor
    ) {
        self.primary = primary
        self.secondary = secondary
        self.base = base
        self.accent = accent
    }

    /// Direction B calm slate/amber dusk fallback palette when artwork is unavailable.
    public static let duskFallback = AmbientPalette(
        primary: RGBColor(r: 34.0 / 255.0, g: 67.0 / 255.0, b: 80.0 / 255.0),
        secondary: RGBColor(r: 77.0 / 255.0, g: 63.0 / 255.0, b: 51.0 / 255.0),
        base: RGBColor(r: 15.0 / 255.0, g: 25.0 / 255.0, b: 34.0 / 255.0),
        accent: RGBColor(r: 243.0 / 255.0, g: 196.0 / 255.0, b: 151.0 / 255.0)
    )

    private static let bucketCount = 24
    private static let twoPi = 2.0 * Double.pi
    private static let minSecondaryHueSeparation = 35.0 / 360.0
    private static let minSecondaryScoreRatio = 0.12
    private static let primaryMinContrast = 4.5
    private static let secondaryMinContrast = 4.5
    private static let baseMinContrast = 8.0
    private static let accentMinContrast = 4.5

    /// WCAG 2.x relative luminance for an sRGB color in `[0, 1]`.
    public static func relativeLuminance(_ color: RGBColor) -> Double {
        0.2126 * linearizeChannel(color.r)
            + 0.7152 * linearizeChannel(color.g)
            + 0.0722 * linearizeChannel(color.b)
    }

    /// WCAG 2.x contrast ratio between two sRGB colors in `[1, 21]`.
    public static func contrastRatio(_ a: RGBColor, _ b: RGBColor) -> Double {
        let lumA = relativeLuminance(a)
        let lumB = relativeLuminance(b)
        let lighter = max(lumA, lumB)
        let darker = min(lumA, lumB)
        return (lighter + 0.05) / (darker + 0.05)
    }

    /// Deterministically extracts a contrast-safe ambient palette from sampled artwork pixels.
    public static func extract(from pixels: [RGBColor]) -> AmbientPalette {
        guard !pixels.isEmpty else { return .duskFallback }

        var buckets = Array(repeating: HueBucket(), count: bucketCount)
        var chromaticCount = 0
        var totalR = 0.0
        var totalG = 0.0
        var totalB = 0.0

        for pixel in pixels {
            totalR += pixel.r
            totalG += pixel.g
            totalB += pixel.b

            let maxC = max(pixel.r, max(pixel.g, pixel.b))
            let minC = min(pixel.r, min(pixel.g, pixel.b))
            let delta = maxC - minC
            let lightness = (maxC + minC) * 0.5
            guard delta >= 0.06, lightness >= 0.08, lightness <= 0.92 else { continue }

            let saturation = lightness > 0.5
                ? delta / (2.0 - maxC - minC)
                : delta / (maxC + minC)
            guard saturation >= 0.12 else { continue }

            chromaticCount += 1
            let hue = computeHue(r: pixel.r, g: pixel.g, b: pixel.b, maxC: maxC, delta: delta)
            let lightnessWeight = max(0.15, 1.0 - abs(lightness - 0.5) * 1.6)
            let weight = (0.35 + 0.65 * saturation) * lightnessWeight
            let index = min(bucketCount - 1, max(0, Int(hue * Double(bucketCount))))
            let angle = hue * twoPi

            buckets[index].totalWeight += weight
            buckets[index].sumCos += weight * cos(angle)
            buckets[index].sumSin += weight * sin(angle)
            buckets[index].sumS += weight * saturation
            buckets[index].sumL += weight * lightness
        }

        let minChromaticPixels = max(1, pixels.count / 20)
        guard chromaticCount >= minChromaticPixels else {
            return extractMonochrome(
                totalR: totalR,
                totalG: totalG,
                totalB: totalB,
                count: pixels.count
            )
        }

        let smoothedScores = computeSmoothedScores(buckets)
        let primaryIndex = bestPrimaryBucket(buckets: buckets, scores: smoothedScores)
        let primaryCluster = clusterHSL(
            indices: neighborIndices(around: primaryIndex),
            buckets: buckets
        )

        let secondaryCluster: HSLColor
        if let secondaryIndex = bestSecondaryBucket(
            primaryIndex: primaryIndex,
            primaryHue: primaryCluster.h,
            primaryScore: smoothedScores[primaryIndex],
            buckets: buckets,
            scores: smoothedScores
        ) {
            let indices = neighborIndices(around: secondaryIndex).filter { idx in
                circularBucketDistance(idx, primaryIndex) >= 2
            }
            secondaryCluster = clusterHSL(indices: indices, buckets: buckets)
        } else {
            secondaryCluster = HSLColor(
                h: shiftedWarmComplement(from: primaryCluster.h),
                s: primaryCluster.s * 0.85,
                l: primaryCluster.l * 0.9
            )
        }

        let primarySeed = HSLColor(
            h: primaryCluster.h,
            s: clamp(primaryCluster.s, min: 0.32, max: 0.72),
            l: clamp(0.18 + primaryCluster.l * 0.24, min: 0.20, max: 0.36)
        )
        let secondarySeed = HSLColor(
            h: secondaryCluster.h,
            s: clamp(secondaryCluster.s, min: 0.26, max: 0.64),
            l: clamp(0.15 + secondaryCluster.l * 0.20, min: 0.17, max: 0.30)
        )
        let baseSeed = HSLColor(
            h: primaryCluster.h,
            s: clamp(primaryCluster.s * 0.65, min: 0.20, max: 0.50),
            l: clamp(0.07 + primaryCluster.l * 0.07, min: 0.07, max: 0.13)
        )
        let accentSeed = HSLColor(
            h: primaryCluster.h,
            s: clamp(primaryCluster.s, min: 0.35, max: 0.78),
            l: clamp(0.62 + primaryCluster.l * 0.16, min: 0.64, max: 0.78)
        )

        return buildContrastSafePalette(
            primarySeed: primarySeed,
            secondarySeed: secondarySeed,
            baseSeed: baseSeed,
            accentSeed: accentSeed
        )
    }

    // MARK: - Private Helpers

    private struct HSLColor {
        let h: Double
        let s: Double
        let l: Double
    }

    private struct HueBucket {
        var totalWeight: Double = 0
        var sumCos: Double = 0
        var sumSin: Double = 0
        var sumS: Double = 0
        var sumL: Double = 0
    }

    private static func extractMonochrome(
        totalR: Double,
        totalG: Double,
        totalB: Double,
        count: Int
    ) -> AmbientPalette {
        let invCount = 1.0 / Double(count)
        let average = RGBColor(
            r: totalR * invCount,
            g: totalG * invCount,
            b: totalB * invCount
        )
        let avgHSL = rgbToHSL(average)
        let hasSubtleTint = avgHSL.s > 0.03
        let baseHue = hasSubtleTint ? avgHSL.h : 210.0 / 360.0
        let primarySat = hasSubtleTint ? min(avgHSL.s * 0.7, 0.18) : 0.08
        let secondarySat = max(0.04, primarySat * 0.75)

        let primarySeed = HSLColor(
            h: baseHue,
            s: primarySat,
            l: clamp(0.15 + avgHSL.l * 0.15, min: 0.15, max: 0.30)
        )
        let secondarySeed = HSLColor(
            h: shiftedWarmComplement(from: baseHue),
            s: secondarySat,
            l: clamp(0.12 + avgHSL.l * 0.12, min: 0.12, max: 0.24)
        )
        let baseSeed = HSLColor(
            h: baseHue,
            s: max(0.04, primarySat * 0.7),
            l: clamp(0.06 + avgHSL.l * 0.05, min: 0.06, max: 0.11)
        )
        let accentSeed = HSLColor(
            h: baseHue,
            s: min(0.18, primarySat * 1.4),
            l: clamp(0.70 + avgHSL.l * 0.12, min: 0.70, max: 0.82)
        )

        return buildContrastSafePalette(
            primarySeed: primarySeed,
            secondarySeed: secondarySeed,
            baseSeed: baseSeed,
            accentSeed: accentSeed
        )
    }

    private static func buildContrastSafePalette(
        primarySeed: HSLColor,
        secondarySeed: HSLColor,
        baseSeed: HSLColor,
        accentSeed: HSLColor
    ) -> AmbientPalette {
        let primary = darkenForContrast(
            primarySeed,
            against: .foregroundLight,
            minimumContrast: primaryMinContrast
        )
        let secondary = darkenForContrast(
            secondarySeed,
            against: .foregroundLight,
            minimumContrast: secondaryMinContrast
        )
        let base = darkenForContrast(
            baseSeed,
            against: .foregroundLight,
            minimumContrast: baseMinContrast
        )
        let accent = brightenForContrast(
            accentSeed,
            against: base,
            minimumContrast: accentMinContrast
        )
        return AmbientPalette(primary: primary, secondary: secondary, base: base, accent: accent)
    }

    private static func computeSmoothedScores(_ buckets: [HueBucket]) -> [Double] {
        (0..<bucketCount).map { idx in
            let prev = (idx + bucketCount - 1) % bucketCount
            let next = (idx + 1) % bucketCount
            return 0.2 * buckets[prev].totalWeight
                + 0.6 * buckets[idx].totalWeight
                + 0.2 * buckets[next].totalWeight
        }
    }

    private static func bestPrimaryBucket(buckets: [HueBucket], scores: [Double]) -> Int {
        var bestIndex = 0
        var bestScore = -1.0
        for idx in 0..<bucketCount where buckets[idx].totalWeight > 0 {
            if scores[idx] > bestScore {
                bestScore = scores[idx]
                bestIndex = idx
            }
        }
        return bestIndex
    }

    private static func bestSecondaryBucket(
        primaryIndex: Int,
        primaryHue: Double,
        primaryScore: Double,
        buckets: [HueBucket],
        scores: [Double]
    ) -> Int? {
        let minimumScore = primaryScore * minSecondaryScoreRatio
        var bestIndex: Int?
        var bestScore = -1.0

        for idx in 0..<bucketCount where buckets[idx].totalWeight > 0 {
            guard circularBucketDistance(idx, primaryIndex) >= 2 else { continue }
            guard scores[idx] >= minimumScore else { continue }
            let candidateHue = bucketMeanHue(buckets[idx])
            guard circularHueDistance(primaryHue, candidateHue) >= minSecondaryHueSeparation else { continue }
            if scores[idx] > bestScore {
                bestScore = scores[idx]
                bestIndex = idx
            }
        }
        return bestIndex
    }

    private static func neighborIndices(around index: Int) -> [Int] {
        [
            (index + bucketCount - 1) % bucketCount,
            index,
            (index + 1) % bucketCount
        ]
    }

    private static func clusterHSL(indices: [Int], buckets: [HueBucket]) -> HSLColor {
        var totalWeight = 0.0
        var sumCos = 0.0
        var sumSin = 0.0
        var sumS = 0.0
        var sumL = 0.0

        for idx in indices {
            let bucket = buckets[idx]
            guard bucket.totalWeight > 0 else { continue }
            totalWeight += bucket.totalWeight
            sumCos += bucket.sumCos
            sumSin += bucket.sumSin
            sumS += bucket.sumS
            sumL += bucket.sumL
        }

        let angle = atan2(sumSin, sumCos)
        let hue = normalizedHue(angle / twoPi)
        return HSLColor(
            h: hue,
            s: sumS / totalWeight,
            l: sumL / totalWeight
        )
    }

    private static func bucketMeanHue(_ bucket: HueBucket) -> Double {
        normalizedHue(atan2(bucket.sumSin, bucket.sumCos) / twoPi)
    }

    private static func circularBucketDistance(_ a: Int, _ b: Int) -> Int {
        let diff = abs(a - b)
        return min(diff, bucketCount - diff)
    }

    private static func circularHueDistance(_ a: Double, _ b: Double) -> Double {
        let diff = abs(a - b)
        return min(diff, 1.0 - diff)
    }

    private static func shiftedWarmComplement(from hue: Double) -> Double {
        let warmAnchor = 35.0 / 360.0
        var signedDelta = warmAnchor - hue
        if signedDelta > 0.5 {
            signedDelta -= 1.0
        } else if signedDelta < -0.5 {
            signedDelta += 1.0
        }
        let shift = 42.0 / 360.0
        if abs(signedDelta) < 25.0 / 360.0 {
            return normalizedHue(hue - shift)
        }
        return normalizedHue(hue + (signedDelta >= 0 ? shift : -shift))
    }

    private static func darkenForContrast(
        _ hsl: HSLColor,
        against foreground: RGBColor,
        minimumContrast: Double
    ) -> RGBColor {
        let initial = hslToRGB(hsl)
        if contrastRatio(initial, foreground) >= minimumContrast {
            return initial
        }
        var low = 0.0
        var high = hsl.l
        for _ in 0..<20 {
            let mid = (low + high) * 0.5
            let candidate = hslToRGB(HSLColor(h: hsl.h, s: hsl.s, l: mid))
            if contrastRatio(candidate, foreground) >= minimumContrast {
                low = mid
            } else {
                high = mid
            }
        }
        return hslToRGB(HSLColor(h: hsl.h, s: hsl.s, l: low))
    }

    private static func brightenForContrast(
        _ hsl: HSLColor,
        against background: RGBColor,
        minimumContrast: Double
    ) -> RGBColor {
        let initial = hslToRGB(hsl)
        if contrastRatio(initial, background) >= minimumContrast {
            return initial
        }
        var low = hsl.l
        var high = 1.0
        for _ in 0..<20 {
            let mid = (low + high) * 0.5
            let candidate = hslToRGB(HSLColor(h: hsl.h, s: hsl.s, l: mid))
            if contrastRatio(candidate, background) >= minimumContrast {
                high = mid
            } else {
                low = mid
            }
        }
        return hslToRGB(HSLColor(h: hsl.h, s: hsl.s, l: high))
    }

    private static func linearizeChannel(_ channel: Double) -> Double {
        if channel <= 0.04045 {
            return channel / 12.92
        }
        return pow((channel + 0.055) / 1.055, 2.4)
    }

    private static func rgbToHSL(_ color: RGBColor) -> HSLColor {
        let maxC = max(color.r, max(color.g, color.b))
        let minC = min(color.r, min(color.g, color.b))
        let delta = maxC - minC
        let lightness = (maxC + minC) * 0.5
        guard delta > 1e-6 else {
            return HSLColor(h: 0, s: 0, l: lightness)
        }
        let saturation = lightness > 0.5
            ? delta / (2.0 - maxC - minC)
            : delta / (maxC + minC)
        let hue = computeHue(r: color.r, g: color.g, b: color.b, maxC: maxC, delta: delta)
        return HSLColor(h: hue, s: saturation, l: lightness)
    }

    private static func computeHue(
        r: Double,
        g: Double,
        b: Double,
        maxC: Double,
        delta: Double
    ) -> Double {
        let raw: Double
        if maxC == r {
            raw = (g - b) / delta + (g < b ? 6.0 : 0.0)
        } else if maxC == g {
            raw = (b - r) / delta + 2.0
        } else {
            raw = (r - g) / delta + 4.0
        }
        return normalizedHue(raw / 6.0)
    }

    private static func hslToRGB(_ hsl: HSLColor) -> RGBColor {
        guard hsl.s > 1e-6 else {
            return RGBColor(r: hsl.l, g: hsl.l, b: hsl.l)
        }
        let q = hsl.l < 0.5 ? hsl.l * (1.0 + hsl.s) : hsl.l + hsl.s - hsl.l * hsl.s
        let p = 2.0 * hsl.l - q
        let r = hueToChannel(p: p, q: q, t: hsl.h + 1.0 / 3.0)
        let g = hueToChannel(p: p, q: q, t: hsl.h)
        let b = hueToChannel(p: p, q: q, t: hsl.h - 1.0 / 3.0)
        return RGBColor(r: r, g: g, b: b)
    }

    private static func hueToChannel(p: Double, q: Double, t: Double) -> Double {
        let wrapped = normalizedHue(t)
        if wrapped < 1.0 / 6.0 {
            return p + (q - p) * 6.0 * wrapped
        }
        if wrapped < 0.5 {
            return q
        }
        if wrapped < 2.0 / 3.0 {
            return p + (q - p) * (2.0 / 3.0 - wrapped) * 6.0
        }
        return p
    }

    private static func normalizedHue(_ hue: Double) -> Double {
        let wrapped = hue.truncatingRemainder(dividingBy: 1.0)
        let positive = wrapped < 0 ? wrapped + 1.0 : wrapped
        return positive >= 1.0 ? 0 : positive
    }

    private static func clamp(_ value: Double, min lower: Double, max upper: Double) -> Double {
        Swift.min(Swift.max(value, lower), upper)
    }
}
