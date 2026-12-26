import SwiftUI
import Testing
@testable import ReaderEngine

/// Where the guard lies. That a tap meets it takes a real touch (O1014).
@MainActor
struct TapGuardTests {
    private let bar = CGRect(x: 0, y: 0, width: 200, height: 44)
    private let left = CGRect(x: 10, y: 0, width: 80, height: 44)
    private let right = CGRect(x: 91, y: 0, width: 44, height: 44)
    /// Touches the one before it, as two buttons without a gap do.
    private let last = CGRect(x: 135, y: 0, width: 20, height: 44)

    @Test("The guard leaves all of a control to it, and takes what lies between and beside the controls")
    func theControlsKeepTheirTaps() {
        let path = AroundControls(glass: Capsule(), controls: [left, right, last]).path(in: bar)
        func isGuarded(_ x: CGFloat, _ y: CGFloat) -> Bool { path.contains(CGPoint(x: x, y: y), eoFill: true) }
        // Every height, the middle too: a path with curves is wrong about the middle alone.
        for y in stride(from: 0.5, through: 43.5, by: 0.5) {
            for control in [left, right, last] {
                for x in [control.minX + 0.2, control.midX, control.maxX - 0.2] {
                    #expect(!isGuarded(x, y), "x=\(x) y=\(y)")
                }
            }
            for x in [5, 90.5, 160, 195] {
                #expect(isGuarded(x, y), "x=\(x) y=\(y)")
            }
        }
        #expect(!isGuarded(160, -1) && !isGuarded(201, 22))
    }

    /// Three places of 40 pt, 10 apart, and 30 pt of glass after them: a control, a disabled one and a text.
    @Test("An enabled control leaves a hole where it is drawn, and a disabled one or a text leaves none",
          arguments: [LayoutDirection.leftToRight, .rightToLeft])
    func holesFollowTheControls(direction: LayoutDirection) throws {
        let place = Color.clear.frame(width: 40, height: 20)
        let glass = HStack(spacing: 10) {
            place.takesTaps()
            place.takesTaps().disabled(true)
            place
        }
        .padding(.trailing, 30)
        .covered(in: Rectangle()) { $0.fill(.red, style: FillStyle(eoFill: true)) }
        .environment(\.layoutDirection, direction)

        let renderer = ImageRenderer(content: glass)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        #expect(image.width == 170 && image.height == 20)
        var pixels = [UInt8](repeating: 0, count: 170 * 20 * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes in
            CGContext(
                data: bytes.baseAddress, width: 170, height: 20, bitsPerComponent: 8, bytesPerRow: 170 * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )?.draw(image, in: CGRect(x: 0, y: 0, width: 170, height: 20)) != nil
        }
        try #require(drawn)
        for (x, isCovered) in [(20, false), (2, false), (38, false), (45, true), (70, true), (120, true), (155, true)] {
            let column = direction == .leftToRight ? x : 169 - x
            #expect((pixels[(10 * 170 + column) * 4 + 3] > 127) == isCovered, "x=\(x)")
        }
    }
}
