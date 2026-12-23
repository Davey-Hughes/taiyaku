import CoreGraphics
import Foundation
import Testing

@testable import ReaderEngine

/// `docs/contracts/page-match.json`: the thresholds both clients use and the generated pairs they must measure alike.
struct PageMatchContract: Decodable, Sendable {
    struct Tolerance: Decodable, Sendable {
        let s, dx, dy: Double
    }

    /// Shapes are in units of the art's height, from the art's top-left.
    struct Shape: Decodable, Sendable {
        let rect: [Double]?
        let disc: [Double]?
        let ink: Float

        func holds(_ u: Double, _ v: Double) -> Bool {
            if let rect { return u >= rect[0] && u < rect[2] && v >= rect[1] && v < rect[3] }
            guard let disc else { return false }
            return (u - disc[0]) * (u - disc[0]) + (v - disc[1]) * (v - disc[1]) <= disc[2] * disc[2]
        }
    }

    struct Scene: Decodable, Sendable {
        let shapes: [Shape]
    }

    struct Page: Decodable, Sendable {
        let width, height: Int
        let scene: String?
        /// Left, top and height of the scene on the page, in pixels.
        let art: [Double]?
    }

    struct Expectation: Decodable, Sendable {
        let kind: String
        let s, dx, dy: Double?
    }

    struct Case: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let a, b: Page
        let expect: Expectation

        var testDescription: String { name }
    }

    let matchScore, blankDeviation, landscapeAspect: Double
    let grayHeight: Int
    let tolerance: Tolerance
    let scenes: [String: Scene]
    let cases: [Case]

    static func load(filePath: String = #filePath) throws -> PageMatchContract {
        var cursor = URL(fileURLWithPath: filePath).deletingLastPathComponent()
        while cursor.path != "/" {
            let candidate = cursor.appendingPathComponent("docs/contracts/page-match.json")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return try JSONDecoder().decode(PageMatchContract.self, from: Data(contentsOf: candidate))
            }
            cursor = cursor.deletingLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }

    func named(_ name: String) throws -> Case {
        try #require(cases.first { $0.name == name }, "No case named \(name)")
    }

    /// The page the contract describes: grey 255, then at each pixel centre the ink of the last shape holding it.
    func gray(_ page: Page) throws -> PageGray {
        var data = [Float](repeating: 255, count: page.width * page.height)
        if let name = page.scene, let art = page.art {
            let shapes = try #require(scenes[name], "No scene named \(name)").shapes
            for y in 0..<page.height {
                for x in 0..<page.width {
                    let u = (Double(x) + 0.5 - art[0]) / art[2]
                    let v = (Double(y) + 0.5 - art[1]) / art[2]
                    if let shape = shapes.last(where: { $0.holds(u, v) }) {
                        data[y * page.width + x] = shape.ink
                    }
                }
            }
        }
        return PageGray(width: page.width, height: page.height, data: data)
    }
}

extension PageGray {
    /// The page as a grey image file decodes.
    func cgImage() throws -> CGImage {
        let provider = try #require(CGDataProvider(data: Data(data.map { UInt8($0) }) as CFData))
        return try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ))
    }
}
