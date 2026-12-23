import CoreGraphics
import CoreModels
import Testing

@testable import ReaderEngine

struct PageCorrectionTests {
    private static func expect(
        _ got: CGAffineTransform?,
        scale: Double, tx: Double, ty: Double,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let got = try #require(got, sourceLocation: sourceLocation)
        #expect(abs(got.a - scale) < 1e-5, sourceLocation: sourceLocation)
        #expect(abs(got.d - scale) < 1e-5, sourceLocation: sourceLocation)
        #expect(got.b == 0 && got.c == 0, sourceLocation: sourceLocation)
        #expect(abs(got.tx - tx) < 1e-3, sourceLocation: sourceLocation)
        #expect(abs(got.ty - ty) < 1e-3, sourceLocation: sourceLocation)
    }

    @Test func flippingScalesAboutTheCentre() throws {
        let correction = PageCorrection(
            fit: PageFit(s: 1.02, dx: 0.01, dy: -0.005, aspectA: nil),
            anchorAspect: 0.8
        )
        let transform = correction.transform(
            box: CGSize(width: 1032, height: 1376), drawnAspect: 0.75, hug: .centre
        )
        try Self.expect(transform, scale: 0.95625, tx: -12.9, ty: 6.45)
    }

    @Test func comparingKeepsTheSeam() throws {
        let correction = PageCorrection(
            fit: PageFit(s: 1, dx: 0.02, dy: 0.01, aspectA: nil),
            anchorAspect: 0.7
        )
        let box = CGSize(width: 688, height: 1032)
        try Self.expect(
            correction.transform(box: box, drawnAspect: 0.64, hug: .rightEdge),
            scale: 0.952381, tx: 15.7257, ty: -9.82857
        )
        try Self.expect(
            correction.transform(box: box, drawnAspect: 0.64, hug: .leftEdge),
            scale: 0.952381, tx: -15.7257, ty: -9.82857
        )
    }

    @Test(arguments: [(1.0, 0.7), (0.7, 1.0)])
    func aLandscapePageOnEitherSideIsNotMoved(anchorAspect: Double, drawnAspect: Double) {
        let correction = PageCorrection(
            fit: PageFit(s: 1.02, dx: 0.01, dy: 0.01, aspectA: nil),
            anchorAspect: anchorAspect
        )
        let box = CGSize(width: 1032, height: 1376)
        for hug in [PageCorrection.Hug.centre, .leftEdge, .rightEdge] {
            #expect(correction.transform(box: box, drawnAspect: drawnAspect, hug: hug) == nil)
        }
    }

    @Test(arguments: [CGSize(width: 0, height: 1376), CGSize(width: 1032, height: 0)])
    func anEmptyBoxMovesNothing(box: CGSize) {
        let correction = PageCorrection(
            fit: PageFit(s: 1, dx: 0.01, dy: 0.01, aspectA: nil),
            anchorAspect: 0.7
        )
        #expect(correction.transform(box: box, drawnAspect: 0.7, hug: .centre) == nil)
    }
}
