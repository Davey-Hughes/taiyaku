import Accelerate
import CoreModels

/// The uniform scale and shift that lay page B over page A, found by normalised
/// cross-correlation, coarse to fine. A port of `web/src/pageMatch/matcher.ts`:
/// both clients must pick the same pixel positions.
enum PageMatcher {
    /// A window of B flatter than this per pixel is not scored: its correlation would be noise over a spread near zero.
    private static let flatVariance = 25.0

    /// What lays `b` over `a`, or why nothing does; landscape is judged first, then blank.
    static func measure(_ a: PageGray, _ b: PageGray) -> PageMeasurement {
        let aspectA = aspect(of: a)
        let aspectB = aspect(of: b)
        if aspectA >= PageMatch.landscapeAspect || aspectB >= PageMatch.landscapeAspect {
            return .landscape(aspectA: aspectA, aspectB: aspectB)
        }
        // A page with no pixels has nothing to lock on to, nor a deviation to read.
        if aspectA == 0 || aspectB == 0
            || deviation(of: a) < PageMatch.blankDeviation || deviation(of: b) < PageMatch.blankDeviation {
            return .blank(aspectA: aspectA, aspectB: aspectB)
        }
        let best = match(a, b)
        if best.score >= PageMatch.matchScore {
            return .matched(score: best.score, s: best.s, dx: best.dx, dy: best.dy, aspectA: aspectA, aspectB: aspectB)
        }
        return .weak(score: best.score, aspectA: aspectA, aspectB: aspectB)
    }

    /// Halves go up, as JavaScript's `Math.round` has them.
    static func round(_ x: Double) -> Int {
        Int((x + 0.5).rounded(.down))
    }

    private struct Placement {
        /// -1 when no position could be scored.
        var score = -1.0
        var s = 1.0
        var dx = 0.0
        var dy = 0.0
    }

    /// A level that scores nothing ends the search.
    private static func match(_ a: PageGray, _ b: PageGray) -> Placement {
        // Levels 1 and 2 shrink B from one 240 px copy, level 3 from 480 px.
        let b240 = atHeight(b, 240)
        let one = searchLevel(
            atHeight(a, 120), b240, height: 120,
            scales: steps(1.02, 0.22, 0.02), from: Placement(), reach: 7
        )
        if one.score < 0 { return one }
        let two = searchLevel(
            atHeight(a, 240), b240, height: 240,
            scales: steps(one.s, 0.02, 0.005), from: one, reach: 2
        )
        if two.score < 0 { return two }
        return searchLevel(
            atHeight(a, 480), atHeight(b, 480), height: 480,
            scales: steps(two.s, 0.005, 0.0025), from: two, reach: 2
        )
    }

    private static func atHeight(_ page: PageGray, _ height: Int) -> PageGray {
        page.resized(width: round(Double(page.width * height) / Double(page.height)), height: height)
    }

    /// `centre` ± `half` in `step`s; the epsilon keeps the last step, which float addition can land a hair past.
    private static func steps(_ centre: Double, _ half: Double, _ step: Double) -> [Double] {
        var all: [Double] = []
        var s = centre - half
        while s <= centre + half + 1e-9 {
            all.append(s)
            s += step
        }
        return all
    }

    /// One level of the search. A's middle, 20% to 80% across and down, is the
    /// template, so margins that differ between scans do not count; it is matched
    /// against B scaled by each of `scales` at `height`, at every whole-pixel
    /// position within `reach` of `from`'s shift.
    private static func searchLevel(
        _ a: PageGray,
        _ b: PageGray,
        height: Int,
        scales: [Double],
        from: Placement,
        reach: Int
    ) -> Placement {
        let top = round(0.2 * Double(height))
        let left = round(0.2 * Double(a.width))
        let rows = round(0.8 * Double(height)) - top
        let cols = round(0.8 * Double(a.width)) - left
        let n = rows * cols
        var template: [Float] = []
        template.reserveCapacity(n)
        for y in 0..<rows {
            let start = (y + top) * a.width + left
            template.append(contentsOf: a.data[start..<start + cols])
        }
        // Summed in double, as the web matcher does: a float sum over a whole template rounds.
        let mean = template.reduce(0.0) { $0 + Double($1) } / Double(n)
        template = template.map { Float(Double($0) - mean) }
        let norm = template.reduce(0.0) { $0 + Double($1) * Double($1) }.squareRoot()
        var best = Placement()
        // A flat middle correlates with nothing, so nothing is scored.
        if norm < 1 { return best }
        let levelHeight = Double(height)
        let bWidth = Double(b.width * height) / Double(b.height)
        for s in scales {
            let w = round(bWidth * s)
            let h = round(levelHeight * s)
            let scaled = b.resized(width: w, height: h).data
            let cx = round(from.dx * levelHeight + Double(left) - Double(a.width) / 2 + Double(w) / 2)
            let cy = round(from.dy * levelHeight + Double(top) - levelHeight / 2 + Double(h) / 2)
            scaled.withUnsafeBufferPointer { scaled in
                template.withUnsafeBufferPointer { template in
                    for y0 in cy - reach...cy + reach where y0 >= 0 && y0 + rows <= h {
                        for x0 in cx - reach...cx + reach where x0 >= 0 && x0 + cols <= w {
                            var cross = 0.0
                            var sum = 0.0
                            var squares = 0.0
                            for y in 0..<rows {
                                let line = scaled.baseAddress! + (y0 + y) * w + x0
                                var rowCross: Float = 0
                                var rowSum: Float = 0
                                var rowSquares: Float = 0
                                vDSP_dotpr(line, 1, template.baseAddress! + y * cols, 1, &rowCross, vDSP_Length(cols))
                                vDSP_sve_svesq(line, 1, &rowSum, &rowSquares, vDSP_Length(cols))
                                cross += Double(rowCross)
                                sum += Double(rowSum)
                                squares += Double(rowSquares)
                            }
                            let spread = squares - sum * sum / Double(n)
                            if spread < flatVariance * Double(n) { continue }
                            let score = cross / (spread.squareRoot() * norm)
                            if score > best.score {
                                best = Placement(
                                    score: score,
                                    s: s,
                                    dx: (Double(x0) - Double(w) / 2 - (Double(left) - Double(a.width) / 2)) / levelHeight,
                                    dy: (Double(y0) - Double(h) / 2 - (Double(top) - levelHeight / 2)) / levelHeight
                                )
                            }
                        }
                    }
                }
            }
        }
        return best
    }

    /// The population standard deviation of a page's grey.
    private static func deviation(of page: PageGray) -> Double {
        let n = Double(page.data.count)
        let mean = page.data.reduce(0.0) { $0 + Double($1) } / n
        let squares = page.data.reduce(0.0) { $0 + (Double($1) - mean) * (Double($1) - mean) }
        return (squares / n).squareRoot()
    }

    /// Width over height, or 0 for a page with no pixels, which has no shape.
    private static func aspect(of page: PageGray) -> Double {
        page.width > 0 && page.height > 0 ? Double(page.width) / Double(page.height) : 0
    }
}
