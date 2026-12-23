import CoreGraphics
import CoreModels

/// Draws a page so that its art lands on another page's, the anchor's. Kept as measured, not in points, so that
/// each new size of the box works it out again: docs/superpowers/specs/2026-12-21-page-matching-design.md.
struct PageCorrection: Equatable, Sendable {
    let fit: PageFit
    let anchorAspect: Double

    /// The edge of the art that stays where it is: in a pair, the one at the seam.
    enum Hug { case centre, leftEdge, rightEdge }

    /// About the centre of a view whose centre is the art's. `nil` for a landscape page on either side, which has
    /// no single page of art to line up, and for an empty box.
    func transform(box: CGSize, drawnAspect: Double, hug: Hug) -> CGAffineTransform? {
        guard box.width > 0, box.height > 0,
              anchorAspect > 0, anchorAspect < PageMatch.landscapeAspect,
              drawnAspect > 0, drawnAspect < PageMatch.landscapeAspect
        else { return nil }
        let anchorHeight = Self.artHeight(in: box, aspect: anchorAspect)
        let drawnHeight = Self.artHeight(in: box, aspect: drawnAspect)
        let scale = fit.s * anchorHeight / drawnHeight

        // Undoes what the scale does to the edge. The pages meet there, so the sideways shift is left out.
        let edge = drawnHeight * drawnAspect / 2 * (1 - scale)
        let x = switch hug {
        case .centre: -fit.dx * anchorHeight
        case .leftEdge: -edge
        case .rightEdge: edge
        }
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: x, ty: -fit.dy * anchorHeight)
    }

    /// The height a page takes, aspect-fitted in the box.
    private static func artHeight(in box: CGSize, aspect: Double) -> Double {
        min(box.height, box.width / aspect)
    }
}
