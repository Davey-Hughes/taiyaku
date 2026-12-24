#if canImport(UIKit)
import CoreModels
import Testing
import UIKit
@testable import ReaderEngine

/// What a turn of the device animates. UIKit slides the strip and each cell from where they were to where they go, all
/// at the same pace, so pages that start and end in their places are in place all the way.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MangaReaderRotationTests {
    private nonisolated static let pad = CGSize(width: 1032, height: 1376)
    private nonisolated static let padSideways = CGSize(width: 1376, height: 1032)
    private nonisolated static let phone = CGSize(width: 393, height: 852)
    private nonisolated static let phoneSideways = CGSize(width: 852, height: 393)
    private nonisolated static let page = CGSize(width: 80, height: 120)
    /// So wide that a phone held upright shows it taller than its shape asks for.
    private nonisolated static let panorama = CGSize(width: 480, height: 120)

    struct Turn: CustomTestStringConvertible {
        var mode: PageLayoutMode
        var page = 30
        var direction = ReadingDirection.ltr
        var from: CGSize
        /// Pages beside the one being read that come into view, or leave it.
        var neighbours: Set<Int> = []

        var testDescription: String { "\(mode) page \(page) \(direction) from \(from.width)x\(from.height)" }
    }

    private nonisolated static let turns: [Turn] = [PageLayoutMode.single, .doubleSpread, .compare, .vertical]
        .flatMap { mode in [pad, padSideways].map { Turn(mode: mode, from: $0) } } + [
            Turn(mode: .single, direction: .rtl, from: pad),
            Turn(mode: .single, direction: .rtl, from: padSideways),
            // The strip has yet to grow to the width at which its last pages have their places.
            Turn(mode: .single, page: 59, from: pad),
            Turn(mode: .single, page: 59, from: padSideways),
            Turn(mode: .single, page: 0, direction: .rtl, from: pad),
            Turn(mode: .vertical, page: 59, from: pad),
            // A phone held upright is too narrow to compare on, and shows the page alone.
            Turn(mode: .compare, from: phone),
            Turn(mode: .compare, from: phoneSideways),
            // The first page stays at the start of the strip, whatever the size.
            Turn(mode: .single, page: 0, from: pad),
            Turn(mode: .single, page: 0, from: padSideways, neighbours: [1]),
            // A page in the strip leaves room under it upright.
            Turn(mode: .vertical, from: phone, neighbours: [31]),
            Turn(mode: .vertical, from: phoneSideways, neighbours: [31]),
        ]

    @Test(arguments: turns)
    func thePagesTurnWithTheDevice(turn: Turn) async throws {
        var pages = Array(repeating: Self.page, count: 60)
        // Near enough to the page being read for their heights to be known.
        for wide in [28, 29] where turn.mode == .vertical { pages[wide] = Self.panorama }
        let reader = try await Reader(
            pages: pages,
            otherEditionPages: Array(repeating: Self.page, count: 60),
            initialPage: turn.page,
            cachedPages: 0...59,
            viewport: turn.from,
            layoutMode: turn.mode,
            readingDirection: turn.direction
        )
        let strip = reader.collectionView
        let layout = strip.collectionViewLayout
        let offsetBefore = strip.contentOffset
        let framesBefore = try frames(in: layout, of: strip)

        // Longer than the test, which looks at it before it has moved.
        UIView.animate(withDuration: 600) {
            // SwiftUI reports the width before it lays the reader out, so Compare Editions comes and goes at the old size.
            reader.controller.setViewportWidth(turn.from.height)
            reader.resize(to: CGSize(width: turn.from.height, height: turn.from.width))
        }

        let framesAfter = try frames(in: layout, of: strip)
        let start = CGRect(origin: movement(of: strip.layer).boundsOrigin, size: turn.from)
        #expect(isClose(start, CGRect(origin: offsetBefore, size: turn.from)))
        // The cells in view at either end, and the ones at its edge.
        let cells = strip.subviews.compactMap { $0 as? MangaPageCell }.filter { cell in
            !cell.isHidden && (
                movement(of: cell.layer).frame.intersects(start.insetBy(dx: -1, dy: -1))
                    || cell.frame.intersects(strip.bounds.insetBy(dx: -1, dy: -1))
            )
        }
        #expect(cells.filter { $0.pages.contains(turn.page) }.count == 1)
        #expect(turn.neighbours.isSubset(of: Set(cells.flatMap(\.pages))))
        for cell in cells {
            let item = try #require(framesAfter.firstIndex { isClose($0, cell.frame) }, "pages \(cell.pages) end at \(cell.frame)")
            let movement = movement(of: cell.layer)
            #expect(isClose(movement.frame, framesBefore[item]), "pages \(cell.pages) start at \(movement.frame), not \(framesBefore[item])")
            #expect(cell.alpha == 1 && movement.opacity == 1, "pages \(cell.pages) fade")
        }
    }

    private func frames(in layout: UICollectionViewLayout, of strip: UICollectionView) throws -> [CGRect] {
        try (0..<strip.numberOfItems(inSection: 0)).map {
            try #require(layout.layoutAttributesForItem(at: IndexPath(item: $0, section: 0))).frame
        }
    }

    /// Where the animations of a layer start it. They hold how far that is from where it ends.
    private func movement(of layer: CALayer) -> (frame: CGRect, boundsOrigin: CGPoint, opacity: Float) {
        var center = layer.position
        var bounds = layer.bounds
        var transform = layer.affineTransform()
        var opacity = layer.opacity
        for key in layer.animationKeys() ?? [] {
            guard let animation = layer.animation(forKey: key) as? CABasicAnimation, let from = animation.fromValue as? NSValue
            else { continue }
            switch animation.keyPath {
            case "position":
                center.x += from.cgPointValue.x
                center.y += from.cgPointValue.y
            case "bounds.size":
                bounds.size.width += from.cgSizeValue.width
                bounds.size.height += from.cgSizeValue.height
            case "bounds.origin":
                bounds.origin.x += from.cgPointValue.x
                bounds.origin.y += from.cgPointValue.y
            case "transform":
                transform = transform.concatenating(CATransform3DGetAffineTransform(from.caTransform3DValue))
            case "opacity":
                opacity = (from as? NSNumber)?.floatValue ?? opacity
            default:
                break
            }
        }
        let size = bounds.size.applying(transform)
        let frame = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
        return (frame, bounds.origin, opacity)
    }

    private func isClose(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.5 && abs(a.minY - b.minY) < 0.5
            && abs(a.width - b.width) < 0.5 && abs(a.height - b.height) < 0.5
    }
}
#endif
