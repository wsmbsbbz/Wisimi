import SwiftUI
import Testing
import WisimiCore
@testable import Wisimi

@Suite("WorkRow CoverCornerBadge")
@MainActor
struct WorkRowCornerBadgeTests {
    private static func compositedOverWhite(_ resolved: Color.Resolved) -> RGBColor {
        let alpha = Double(resolved.opacity)
        return RGBColor(
            r: Double(resolved.red) * alpha + (1 - alpha),
            g: Double(resolved.green) * alpha + (1 - alpha),
            b: Double(resolved.blue) * alpha + (1 - alpha)
        )
    }

    @Test("Uses high-contrast 68% black translucent background when Reduce Transparency is off")
    func standardBackgroundIsHighContrastDarkTranslucent() {
        let resolved = CoverCornerBadge.backgroundColor(reduceTransparency: false).resolve(in: EnvironmentValues())
        let white = RGBColor(r: 1, g: 1, b: 1)

        #expect(resolved.red == 0)
        #expect(resolved.green == 0)
        #expect(resolved.blue == 0)
        #expect(abs(Double(resolved.opacity) - 0.68) < 0.001)
        #expect(AmbientPalette.contrastRatio(white, Self.compositedOverWhite(resolved)) >= 7.0)
    }

    @Test("Degrades to opaque black background when Reduce Transparency is on")
    func reduceTransparencyBackgroundIsOpaqueBlack() {
        let resolved = CoverCornerBadge.backgroundColor(reduceTransparency: true).resolve(in: EnvironmentValues())
        let white = RGBColor(r: 1, g: 1, b: 1)

        #expect(resolved.red == 0)
        #expect(resolved.green == 0)
        #expect(resolved.blue == 0)
        #expect(resolved.opacity == 1)
        #expect(AmbientPalette.contrastRatio(white, Self.compositedOverWhite(resolved)) == 21.0)
    }
}
