import Accelerate
import CoreGraphics
import CoreModels

/// A greyscale page, row by row from the top: 0 is black, 255 white.
struct PageGray: Sendable {
    let width: Int
    let height: Int
    var data: [Float]

    /// Resampled across then down with a triangle filter; the page itself when the size is unchanged.
    func resized(width newWidth: Int, height newHeight: Int) -> PageGray {
        if width == newWidth, height == newHeight { return self }
        var out = [Float](repeating: 0, count: newWidth * newHeight)
        // An empty array need not have a base address to offset from.
        guard !out.isEmpty else { return PageGray(width: newWidth, height: newHeight, data: out) }
        let across = Self.taps(from: width, to: newWidth)
        let down = Self.taps(from: height, to: newHeight)
        var rows = [Float](repeating: 0, count: newWidth * height)
        data.withUnsafeBufferPointer { source in
            rows.withUnsafeMutableBufferPointer { rows in
                for (x, tap) in across.enumerated() {
                    for y in 0..<height {
                        vDSP_dotpr(
                            source.baseAddress! + y * width + tap.first, 1,
                            tap.weights, 1,
                            rows.baseAddress! + y * newWidth + x,
                            vDSP_Length(tap.weights.count)
                        )
                    }
                }
            }
        }
        rows.withUnsafeBufferPointer { rows in
            out.withUnsafeMutableBufferPointer { out in
                for (y, tap) in down.enumerated() {
                    let line = out.baseAddress! + y * newWidth
                    for (i, weight) in tap.weights.enumerated() {
                        var weight = weight
                        vDSP_vsma(
                            rows.baseAddress! + (tap.first + i) * newWidth, 1,
                            &weight,
                            line, 1,
                            line, 1,
                            vDSP_Length(newWidth)
                        )
                    }
                }
            }
        }
        return PageGray(width: newWidth, height: newHeight, data: out)
    }

    private struct Taps {
        let first: Int
        let weights: [Float]
    }

    /// Shrinking widens the triangle to the ratio, so every source sample counts
    /// and a downscale does not alias; each output's taps sum to one.
    private static func taps(from: Int, to: Int) -> [Taps] {
        let ratio = Double(from) / Double(to)
        let reach = max(1, ratio)
        return (0..<to).map { out in
            let centre = (Double(out) + 0.5) * ratio
            let first = max(0, Int(centre - reach + 0.5))
            let end = min(from, Int(centre + reach + 0.5))
            var weights: [Float] = []
            var total = 0.0
            for i in first..<end {
                let weight = max(0, 1 - abs((Double(i) - centre + 0.5) / reach))
                weights.append(Float(weight))
                total += weight
            }
            return Taps(first: first, weights: weights.map { Float(Double($0) / total) })
        }
    }
}

extension PageGray {
    /// `image` at `PageMatch.grayHeight`, in grey as `toGray` in `web/src/pageMatch/matcher.ts` has it:
    /// sRGB over nothing, a translucent pixel's colour unscaled by its alpha, as a canvas reads it back.
    init?(_ image: CGImage) {
        let height = PageMatch.grayHeight
        let width = max(1, PageMatcher.round(Double(image.width * height) / Double(image.height)))
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer in
            guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: buffer.baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width * 4,
                      space: sRGB,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  )
            else { return false }
            // Not `.high`, which the web's matcher asks of its canvas: Core Graphics then draws a strongly reduced page
            // slightly too small, and a full page would measure differently from a small copy of itself.
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var data = [Float](repeating: 0, count: width * height)
        for i in data.indices {
            let alpha = Int(rgba[i * 4 + 3])
            if alpha == 0 { continue }
            var red = Int(rgba[i * 4]), green = Int(rgba[i * 4 + 1]), blue = Int(rgba[i * 4 + 2])
            if alpha < 255 {
                red = min(255, (red * 255 + alpha / 2) / alpha)
                green = min(255, (green * 255 + alpha / 2) / alpha)
                blue = min(255, (blue * 255 + alpha / 2) / alpha)
            }
            data[i] = Float(0.299 * Double(red) + 0.587 * Double(green) + 0.114 * Double(blue))
        }
        self.init(width: width, height: height, data: data)
    }
}
