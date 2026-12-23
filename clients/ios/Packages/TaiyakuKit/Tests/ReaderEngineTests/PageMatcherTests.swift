import CoreGraphics
import CoreModels
import Foundation
import Testing

@testable import ReaderEngine

// Each case is a full search in an unoptimised build.
@Suite("PageMatcherTests", .timeLimit(.minutes(5)))
struct PageMatcherTests {
    @Test func thresholdsMatchTheContract() throws {
        let contract = try PageMatchContract.load()
        #expect(PageMatch.matchScore == contract.matchScore)
        #expect(PageMatch.blankDeviation == contract.blankDeviation)
        #expect(PageMatch.landscapeAspect == contract.landscapeAspect)
        #expect(PageMatch.grayHeight == contract.grayHeight)
    }

    @Test(arguments: try PageMatchContract.load().cases)
    func recoversTheContractsPairs(_ pair: PageMatchContract.Case) throws {
        let contract = try PageMatchContract.load()
        let got = PageMatcher.measure(try contract.gray(pair.a), try contract.gray(pair.b))
        let aspects: (Double, Double)
        switch got {
        case let .matched(_, s, dx, dy, a, b):
            try #require(pair.expect.kind == "matched", "got \(got)")
            try expect(s: s, dx: dx, dy: dy, within: contract.tolerance, of: pair.expect)
            aspects = (a, b)
        case let .weak(_, a, b):
            #expect(pair.expect.kind == "weak", "got \(got)")
            aspects = (a, b)
        case let .blank(a, b):
            #expect(pair.expect.kind == "blank", "got \(got)")
            aspects = (a, b)
        case let .landscape(a, b):
            #expect(pair.expect.kind == "landscape", "got \(got)")
            aspects = (a, b)
        }
        #expect(aspects.0 == Double(pair.a.width) / Double(pair.a.height))
        #expect(aspects.1 == Double(pair.b.width) / Double(pair.b.height))
    }

    // The contract's tolerance is wide enough to pass other pixel positions than the web's.
    @Test func picksTheSamePixelPositionsAsTheWeb() throws {
        let contract = try PageMatchContract.load()
        let pair = try contract.named("b printed smaller and lower")
        let got = PageMatcher.measure(try contract.gray(pair.a), try contract.gray(pair.b))
        guard case let .matched(score, s, dx, dy, _, _) = got else {
            Issue.record("got \(got)")
            return
        }
        #expect(abs(score - 0.9528) < 5e-5)
        #expect(abs(s - 1.055) < 5e-5)
        #expect(abs(dx - 0.5 / 480) < 5e-7)
        #expect(abs(dy - 10.0 / 480) < 5e-7)
    }

    @Test func aWeakPairKeepsEachPagesAspect() throws {
        let contract = try PageMatchContract.load()
        let pair = try contract.named("art only outside the middle")
        let wide = PageMatchContract.Page(width: 372, height: 480, scene: pair.b.scene, art: pair.b.art)
        let got = PageMatcher.measure(try contract.gray(pair.a), try contract.gray(wide))
        #expect(got == .weak(score: -1, aspectA: 340.0 / 480, aspectB: 372.0 / 480))
    }

    @Test func anEmptyLandscapePageIsLandscape() throws {
        let contract = try PageMatchContract.load()
        let panels = try contract.gray(contract.named("the same page").a)
        let empty = PageGray(width: 700, height: 480, data: [Float](repeating: 255, count: 700 * 480))
        let got = PageMatcher.measure(panels, empty)
        guard case .landscape = got else {
            Issue.record("got \(got)")
            return
        }
    }

    @Test func aPageWithNoPixelsIsBlankWithNoShape() throws {
        let contract = try PageMatchContract.load()
        let page = try contract.gray(contract.named("the same page").a)
        let aspect = Double(page.width) / Double(page.height)
        #expect(
            PageMatcher.measure(page, PageGray(width: 340, height: 0, data: []))
                == .blank(aspectA: aspect, aspectB: 0)
        )
        #expect(
            PageMatcher.measure(PageGray(width: 0, height: 0, data: []), page)
                == .blank(aspectA: 0, aspectB: aspect)
        )
    }

    @Test func theInverseOfAPairIsThePairTheOtherWay() throws {
        let contract = try PageMatchContract.load()
        let pair = try contract.named("b printed smaller and lower")
        let other = try contract.named("the same pair the other way")
        let measured = PageMatcher.measure(try contract.gray(pair.a), try contract.gray(pair.b))
        guard case let .matched(_, s, dx, dy, _, _) = measured.inverted else {
            Issue.record("got \(measured)")
            return
        }
        try expect(s: s, dx: dx, dy: dy, within: contract.tolerance, of: other.expect)
    }

    @Test func invertingSwapsTheAspects() {
        let matched = PageMeasurement.matched(score: 0.9, s: 1.25, dx: 0.02, dy: -0.01, aspectA: 0.7, aspectB: 0.68)
        guard case let .matched(score, s, dx, dy, aspectA, aspectB) = matched.inverted else {
            Issue.record("got \(matched.inverted)")
            return
        }
        #expect(score == 0.9)
        #expect(abs(s - 0.8) < 1e-12)
        #expect(abs(dx + 0.016) < 1e-12)
        #expect(abs(dy - 0.008) < 1e-12)
        #expect(aspectA == 0.68)
        #expect(aspectB == 0.7)
        #expect(
            PageMeasurement.weak(score: 0.3, aspectA: 0.7, aspectB: 0.68).inverted
                == .weak(score: 0.3, aspectA: 0.68, aspectB: 0.7)
        )
        #expect(
            PageMeasurement.blank(aspectA: 0.7, aspectB: 0.68).inverted == .blank(aspectA: 0.68, aspectB: 0.7)
        )
        #expect(
            PageMeasurement.landscape(aspectA: 0.7, aspectB: 1.4).inverted == .landscape(aspectA: 1.4, aspectB: 0.7)
        )
    }

    @Test func aBlankReadPageIsBlank() throws {
        let contract = try PageMatchContract.load()
        let panels = try contract.gray(contract.named("the same page").a)
        let empty = try contract.gray(contract.named("an empty read page").a)
        let got = PageMatcher.measure(empty, panels)
        guard case .blank = got else {
            Issue.record("got \(got)")
            return
        }
    }

    @Test func greyFromAnImageMeasuresTheSame() throws {
        let contract = try PageMatchContract.load()
        let page = try contract.named("the same page").a
        let art = try #require(page.art)
        let doubled = PageMatchContract.Page(
            width: page.width * 2, height: page.height * 2, scene: page.scene, art: art.map { $0 * 2 }
        )
        let image = try contract.gray(doubled).cgImage()
        let drawn = try #require(PageGray(image))
        #expect(drawn.width == page.width)
        #expect(drawn.height == page.height)

        let got = PageMatcher.measure(try contract.gray(page), drawn)
        guard case let .matched(_, s, dx, dy, _, _) = got else {
            Issue.record("got \(got)")
            return
        }
        #expect(abs(s - 1) <= contract.tolerance.s)
        #expect(abs(dx) <= contract.tolerance.dx)
        #expect(abs(dy) <= contract.tolerance.dy)
    }

    // The values are `toGray`'s in `web/src/pageMatch/matcher.ts`.
    @Test(arguments: [
        (CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), Float(76.245)),
        (CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1), Float(149.685)),
        (CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1), Float(29.07)),
        (CGColor(srgbRed: 128 / 255, green: 128 / 255, blue: 128 / 255, alpha: 1), Float(128)),
        // A canvas reads a translucent pixel's colour back unscaled by its alpha, over nothing.
        (CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 128 / 255), Float(255)),
        (CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0), Float(0)),
    ])
    func coloursAreWeighedAsTheWebWeighsThem(_ colour: CGColor, _ grey: Float) throws {
        let drawn = try #require(PageGray(try solid(colour)))
        #expect(drawn.data.allSatisfy { abs($0 - grey) < 1e-3 }, "got \(drawn.data[0])")
    }

    // Most pages are grey files, which a browser reads with no change of tone.
    @Test func aGreyImageKeepsItsTones() throws {
        let tones = (0...255).map { Float($0) }
        let page = PageGray(width: 256, height: 480, data: (0..<480).flatMap { _ in tones })
        let drawn = try #require(PageGray(try page.cgImage()))
        let worst = zip(drawn.data, page.data).map { abs($0 - $1) }.max()
        #expect((worst ?? 255) < 1e-3, "off by \(worst ?? 255)")
    }

    private func solid(_ colour: CGColor) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: 340,
            height: 480,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(colour)
        context.fill(CGRect(x: 0, y: 0, width: 340, height: 480))
        return try #require(context.makeImage())
    }

    private func expect(
        s: Double,
        dx: Double,
        dy: Double,
        within tolerance: PageMatchContract.Tolerance,
        of expected: PageMatchContract.Expectation
    ) throws {
        #expect(abs(s - (try #require(expected.s))) <= tolerance.s)
        #expect(abs(dx - (try #require(expected.dx))) <= tolerance.dx)
        #expect(abs(dy - (try #require(expected.dy))) <= tolerance.dy)
    }
}
