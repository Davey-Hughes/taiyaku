import CoreGraphics
import Foundation
import SwiftUI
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
    let readLine: ReadLineGeometry

    struct ReadLineGeometry: Decodable {
        let height: Int
        let edge: Int
        let minFill: Int
        let trackMix: Int
    }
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

    @Test("Sidebar column widths stay narrower than iPadOS default and ordered")
    func sidebarColumnWidthsAreBoundedAndOrdered() {
        #expect(TaiyakuChromeMetrics.sidebarMinWidth == 200)
        #expect(TaiyakuChromeMetrics.sidebarIdealWidth == 268)
        #expect(TaiyakuChromeMetrics.sidebarMaxWidth == 292)
        #expect(TaiyakuChromeMetrics.sidebarMinWidth < TaiyakuChromeMetrics.sidebarIdealWidth)
        #expect(TaiyakuChromeMetrics.sidebarIdealWidth < TaiyakuChromeMetrics.sidebarMaxWidth)
        #expect(TaiyakuChromeMetrics.sidebarMaxWidth < 300)
    }

    @Test("Pad layout requires both regular width and regular height so landscape large iPhones stay in phone layout")
    func usesPadLayoutRequiresRegularInBothAxes() {
        #expect(TaiyakuChromeMetrics.usesPadLayout(isRegularWidth: true, isRegularHeight: true) == true)
        #expect(TaiyakuChromeMetrics.usesPadLayout(isRegularWidth: true, isRegularHeight: false) == false)
        #expect(TaiyakuChromeMetrics.usesPadLayout(isRegularWidth: false, isRegularHeight: true) == false)
        #expect(TaiyakuChromeMetrics.usesPadLayout(isRegularWidth: false, isRegularHeight: false) == false)
    }

    @Test("QR viewfinder side caps at 240pt on roomy screens and shrinks on compact landscape phones")
    func qrViewfinderSideAdaptsToContainer() {
        #expect(TaiyakuChromeMetrics.qrViewfinderSide(for: CGSize(width: 402, height: 750)) == 240)
        #expect(TaiyakuChromeMetrics.qrViewfinderSide(for: CGSize(width: 1024, height: 1250)) == 240)

        let landscapePhone = TaiyakuChromeMetrics.qrViewfinderSide(for: CGSize(width: 852, height: 320))
        #expect(landscapePhone >= 120 && landscapePhone <= 160)

        let narrowColumn = TaiyakuChromeMetrics.qrViewfinderSide(for: CGSize(width: 200, height: 600))
        #expect(narrowColumn == 130)

        let tiny = TaiyakuChromeMetrics.qrViewfinderSide(for: CGSize(width: 140, height: 140))
        #expect(tiny > 0 && tiny < 140)
        #expect(TaiyakuChromeMetrics.qrViewfinderSide(for: .zero) == 0)
        #expect(TaiyakuChromeMetrics.qrViewfinderSide(for: CGSize(width: -10, height: 100)) == 0)
        #expect(TaiyakuChromeMetrics.qrViewfinderSide(for: CGSize(width: 100, height: -10)) == 0)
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

    @Test("A try colour is read only from #rrggbb")
    func tryColourParsing() {
        #expect(TaiyakuRGB(hex: "#14897d") == TaiyakuRGB(red: 20, green: 137, blue: 125))
        for bad in ["14897d", "#14897", "#14897dd", "#14897g", "#+4897d", ""] {
            #expect(TaiyakuRGB(hex: bad) == nil, "accepted \(bad)")
        }
    }

    @Test("Try colours need both keys, and a build without them keeps the regular accents")
    func tryAppColors() {
        let both = ["TaiyakuTryAccent": "#14897d", "TaiyakuTryReaderAccent": "#6fdccb"]
        #expect(TryAppColors(infoDictionary: both)?.accent == TaiyakuRGB(red: 20, green: 137, blue: 125))
        #expect(TryAppColors(infoDictionary: both)?.readerAccent == TaiyakuRGB(red: 111, green: 220, blue: 203))
        #expect(TryAppColors(infoDictionary: ["TaiyakuTryAccent": "#14897d"]) == nil)
        #expect(TryAppColors(infoDictionary: ["TaiyakuTryReaderAccent": "#6fdccb"]) == nil)
        #expect(TryAppColors(infoDictionary: nil) == nil)
        // A test bundle has no try keys.
        #expect(TaiyakuPalette.appAccent == Color(red: 0.85, green: 0.34, blue: 0.24))
        #expect(TaiyakuPalette.readerAccent == TaiyakuPalette.readerAccentRGB.color)
    }

    @Test("The accents take a try app's colours when there are some")
    func accentsFollowTryColours() throws {
        let colors = try #require(
            TryAppColors(infoDictionary: ["TaiyakuTryAccent": "#14897d", "TaiyakuTryReaderAccent": "#6fdccb"])
        )
        #expect(TaiyakuPalette.appColor(for: colors) == colors.accent.color)
        #expect(TaiyakuPalette.readerColor(for: colors) == colors.readerAccent.color)
        #expect(TaiyakuPalette.appColor(for: nil) == Color(red: 0.85, green: 0.34, blue: 0.24))
        #expect(TaiyakuPalette.readerColor(for: nil) == TaiyakuPalette.readerAccentRGB.color)
    }

    @Test("Cover geometry matches docs/contracts/cover-geometry.json")
    func coverGeometryMatchesContract() throws {
        let contract = try loadDesignContract("cover-geometry", as: CoverGeometryContract.self)
        let expectedAspect = CGFloat(contract.aspectRatio.numerator) / CGFloat(contract.aspectRatio.denominator)
        #expect(TaiyakuTheme.coverAspectRatio == expectedAspect)
        #expect(TaiyakuTheme.coverLongEdges == contract.longEdges)
        #expect(TaiyakuTheme.readLineHeight == CGFloat(contract.readLine.height))
        #expect(TaiyakuTheme.readLineEdge == CGFloat(contract.readLine.edge))
        #expect(TaiyakuTheme.readLineMinFill == CGFloat(contract.readLine.minFill))
        #expect(TaiyakuTheme.readLineTrackMix == contract.readLine.trackMix)
    }
}
