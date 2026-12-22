import CoreGraphics
import SwiftUI
import TaiyakuDesign
import Testing
@testable import AppUI

@MainActor
struct ReadLineTests {
    @Test(
        "The fill is the fraction of the cover, at least 4 pt and never wider than the cover",
        arguments: [
            (0.0, 100.0, 4.0),
            (0.01, 100.0, 4.0),
            (0.5, 100.0, 50.0),
            (1.0, 100.0, 100.0),
            (1.5, 100.0, 100.0),
            (-0.5, 100.0, 4.0),
            (Double.nan, 100.0, 4.0),
            (Double.infinity, 100.0, 4.0),
            (0.5, 3.0, 3.0),
        ]
    )
    func fillWidth(fraction: Double, coverWidth: CGFloat, expected: CGFloat) {
        #expect(ReadLine.fillWidth(fraction: fraction, coverWidth: coverWidth, cornerRadius: 0) == expected)
    }

    @Test(
        "A rounded corner adds its inset at the fill's mid-height to the minimum, and to nothing wider",
        arguments: [
            (0.0, 0.0, 4.0),
            (0.0, 0.5, 4.0),
            (0.0, 6.0, 4.0 + 6.0 - 11.0.squareRoot()),
            (0.0, 8.0, 4.0 + 8.0 - 15.0.squareRoot()),
            (0.07, 6.0, 7.0),
            (0.5, 8.0, 50.0),
        ]
    )
    func fillWidthAtACorner(fraction: Double, cornerRadius: CGFloat, expected: Double) {
        let width = ReadLine.fillWidth(fraction: fraction, coverWidth: 100, cornerRadius: cornerRadius)
        #expect(abs(Double(width) - expected) < 0.000_1)
    }

    @Test("Nothing is drawn outside a rounded cover, and a volume just begun shows 4 pt", arguments: [6.0, 8.0])
    func keptInsideRoundedCorners(cornerRadius: CGFloat) throws {
        let line = try Pixels(
            of: Color.clear
                .frame(width: 100, height: 150)
                .overlay { ReadLine(fraction: 0.001, spoken: true, cornerRadius: cornerRadius) },
            scale: 4
        )
        let cover = try Pixels(
            of: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.black)
                .frame(width: 100, height: 150),
            scale: 4
        )
        #expect(line.width == cover.width && line.height == cover.height)
        var outside = 0
        for y in 0..<line.height {
            for x in 0..<line.width where Int(line.alpha(x: x, y: y)) > Int(cover.alpha(x: x, y: y)) + 8 {
                outside += 1
            }
        }
        #expect(outside == 0)
        // The row 1 pt above the foot, the middle of the fill.
        let row = line.height - 5
        let visible = (0..<line.width / 2).filter { line.isAccent(x: $0, y: row) && line.alpha(x: $0, y: row) > 127 }
        #expect((3.25...4.75).contains(Double(visible.count) / 4), "visible: \(Double(visible.count) / 4) pt")
    }

    @Test(
        "The spoken words give the rounded percent",
        arguments: [(0.0, "0% read"), (0.426, "43% read"), (1.5, "100% read"), (Double.nan, "0% read")]
    )
    func spokenWords(fraction: Double, expected: String) {
        #expect(ReadLine.spokenWords(fraction: fraction) == expected)
    }

    @Test(
        "The line lies at the foot inside the cover, filled from the left, under its edge",
        arguments: [LayoutDirection.leftToRight, .rightToLeft], [ColorScheme.light, .dark]
    )
    func drawnAtTheFoot(direction: LayoutDirection, scheme: ColorScheme) throws {
        let cover = Color(red: 0, green: 0, blue: 1)
            .frame(width: 100, height: 150)
            .overlay { ReadLine(fraction: 0.5, spoken: true, cornerRadius: 0) }
            .environment(\.layoutDirection, direction)
            .environment(\.colorScheme, scheme)
        let pixels = try Pixels(of: cover)
        let isTrack = { (x: Int, y: Int) in
            scheme == .light ? pixels.isLightTrack(x: x, y: y) : pixels.isDarkTrack(x: x, y: y)
        }
        #expect(pixels.width == 100)
        #expect(pixels.height == 150)
        // The two rows of the fill, from the left as far as the fraction.
        for row in [148, 149] {
            #expect(pixels.isAccent(x: 2, y: row))
            #expect(pixels.isAccent(x: 47, y: row))
            #expect(isTrack(53, row))
            #expect(isTrack(97, row))
        }
        // The edge across the whole width, then the cover alone.
        #expect(isTrack(2, 147))
        #expect(isTrack(97, 147))
        #expect(pixels.isCover(x: 2, y: 146))
        #expect(pixels.isCover(x: 97, y: 146))
    }
}

/// An sRGB bitmap of a view, its first row at the top.
struct Pixels: Equatable {
    let width: Int
    let height: Int
    private let bytes: [UInt8]

    @MainActor
    init(of view: some View, scale: CGFloat = 1) throws {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        try self.init(#require(renderer.cgImage))
    }

    init(_ image: CGImage) throws {
        width = image.width
        height = image.height
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        self.bytes = bytes
    }

    func alpha(x: Int, y: Int) -> UInt8 {
        bytes[(y * width + x) * 4 + 3]
    }

    func rgb(_ x: Int, _ y: Int) -> (red: Int, green: Int, blue: Int) {
        let start = (y * width + x) * 4
        return (Int(bytes[start]), Int(bytes[start + 1]), Int(bytes[start + 2]))
    }

    /// The vermilion fill: red well above green and blue.
    func isAccent(x: Int, y: Int) -> Bool {
        let c = rgb(x, y)
        return c.red > 180 && c.green < 130 && c.blue < 110
    }

    /// The light page colour at 80 % over the blue cover: pale, with blue kept highest.
    func isLightTrack(x: Int, y: Int) -> Bool {
        let c = rgb(x, y)
        return c.red > 160 && c.green > 160 && c.blue > c.red
    }

    /// The dark page colour at 80 % over the blue cover: dim, with blue kept highest.
    func isDarkTrack(x: Int, y: Int) -> Bool {
        let c = rgb(x, y)
        return c.red < 80 && c.green < 80 && c.blue > c.red && c.blue < 160
    }

    func isCover(x: Int, y: Int) -> Bool {
        let c = rgb(x, y)
        return c.red < 40 && c.green < 40 && c.blue > 220
    }
}
