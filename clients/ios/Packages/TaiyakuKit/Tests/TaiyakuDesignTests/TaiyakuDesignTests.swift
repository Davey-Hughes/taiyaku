import CoreGraphics
import TaiyakuDesign
import Testing

@Suite("TaiyakuDesignTests")
struct TaiyakuDesignTests {
    @Test("Chrome metrics match validated iPad and iPhone concentric float geometry")
    func chromeMetricsMatchValidatedGeometry() {
        #expect(TaiyakuChromeMetrics.horizontalFloatMargin == 14)
        #expect(TaiyakuChromeMetrics.regularBottomFloatMargin == 12)
        #expect(TaiyakuChromeMetrics.compactBottomFloatMargin == 20)
        #expect(TaiyakuChromeMetrics.hudCornerRadius == 24)
        #expect(TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: true) == 12)
        #expect(TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: false) == 20)
    }

    @Test("Glass surface roles select clear glass for media overlays and clamp tint opacity")
    func glassSurfaceRolesClampOpacity() {
        let defaultMedia = TaiyakuGlassSurfaceRole.mediaOverlay()
        #expect(defaultMedia.usesClearGlass == true)
        #expect(defaultMedia.clampedTintOpacity == 0.42)

        #expect(TaiyakuGlassSurfaceRole.mediaOverlay(tintOpacity: -0.5).clampedTintOpacity == 0.0)
        #expect(TaiyakuGlassSurfaceRole.mediaOverlay(tintOpacity: 1.8).clampedTintOpacity == 1.0)
        #expect(TaiyakuGlassSurfaceRole.mediaOverlay(tintOpacity: 0.50).clampedTintOpacity == 0.50)

        let chrome = TaiyakuGlassSurfaceRole.regularChrome
        #expect(chrome.usesClearGlass == false)
        #expect(chrome.clampedTintOpacity == 0.0)
    }

    @Test("Palette RGB tokens match Paper/Ink/Vermilion-Coral values")
    func paletteRGBValuesMatchSpec() {
        #expect(TaiyakuPalette.inkRGB == TaiyakuRGB(red: 21, green: 19, blue: 15))
        #expect(TaiyakuPalette.textRGB == TaiyakuRGB(red: 236, green: 228, blue: 212))
        #expect(TaiyakuPalette.mutedRGB == TaiyakuRGB(red: 166, green: 155, blue: 135))
        #expect(TaiyakuPalette.lineRGB == TaiyakuRGB(red: 53, green: 49, blue: 42))
        #expect(TaiyakuPalette.readerAccentRGB == TaiyakuRGB(red: 232, green: 113, blue: 90))
    }
}
