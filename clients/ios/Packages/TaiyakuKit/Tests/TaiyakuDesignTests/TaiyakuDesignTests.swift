import CoreGraphics
import Foundation
import TaiyakuDesign
import Testing

private struct ReaderPaletteContract: Decodable {
    let ink: [Int]
    let text: [Int]
    let muted: [Int]
    let line: [Int]
    let readerAccent: [Int]
}

private struct CoverGeometryContract: Decodable {
    struct AspectRatio: Decodable {
        let numerator: Int
        let denominator: Int
    }

    let aspectRatio: AspectRatio
    let longEdges: [Int]
}

private func loadDesignContract<T: Decodable>(
    _ name: String,
    as type: T.Type,
    filePath: StaticString = #filePath
) throws -> T {
    var cursor = URL(fileURLWithPath: "\(filePath)").deletingLastPathComponent()
    var foundURL: URL?
    for _ in 0..<12 {
        let candidate = cursor.appendingPathComponent("docs/contracts/\(name).json")
        if FileManager.default.fileExists(atPath: candidate.path) {
            foundURL = candidate
            break
        }
        let parent = cursor.deletingLastPathComponent()
        if parent.path == cursor.path {
            break
        }
        cursor = parent
    }
    let contractURL = try #require(
        foundURL,
        "Missing cross-client contract file docs/contracts/\(name).json"
    )
    let data = try Data(contentsOf: contractURL)
    return try JSONDecoder().decode(T.self, from: data)
}

private func rgbTuple(_ channels: [Int]) throws -> TaiyakuRGB {
    try #require(channels.count == 3, "Expected 3 RGB channels, got \(channels.count)")
    return TaiyakuRGB(red: channels[0], green: channels[1], blue: channels[2])
}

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

    @Test("Palette RGB tokens match docs/contracts/reader-palette.json")
    func paletteRGBValuesMatchContract() throws {
        let contract = try loadDesignContract("reader-palette", as: ReaderPaletteContract.self)
        #expect(TaiyakuPalette.inkRGB == (try rgbTuple(contract.ink)))
        #expect(TaiyakuPalette.textRGB == (try rgbTuple(contract.text)))
        #expect(TaiyakuPalette.mutedRGB == (try rgbTuple(contract.muted)))
        #expect(TaiyakuPalette.lineRGB == (try rgbTuple(contract.line)))
        #expect(TaiyakuPalette.readerAccentRGB == (try rgbTuple(contract.readerAccent)))
    }

    @Test("Cover geometry matches docs/contracts/cover-geometry.json")
    func coverGeometryMatchesContract() throws {
        let contract = try loadDesignContract("cover-geometry", as: CoverGeometryContract.self)
        let expectedAspect = CGFloat(contract.aspectRatio.numerator) / CGFloat(contract.aspectRatio.denominator)
        #expect(TaiyakuTheme.coverAspectRatio == expectedAspect)
        #expect(TaiyakuTheme.coverLongEdges == contract.longEdges)
    }
}
