#if canImport(UIKit)
import CoreModels
import Testing
import UIKit

@testable import ReaderEngine

/// How a cell draws a page lined up with another: docs/superpowers/specs/2026-12-21-page-matching-design.md.
@MainActor
struct MangaPageMatchCellTests {
    private static let portrait = CGSize(width: 300, height: 400)
    private static let sideways = CGSize(width: 400, height: 300)
    private static let open = CGSize(width: 800, height: 600)
    private static let compare = PageSlot.compare(activePage: 4, companion: .aligned(pageIndex: 4, label: "Raw"))

    private static func image(_ width: CGFloat, _ height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: width, height: height)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.gray.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    private static func correction(
        s: Double, dx: Double, dy: Double = 0, anchorAspect: Double
    ) -> PageCorrection {
        PageCorrection(fit: PageFit(s: s, dx: dx, dy: dy, aspectA: anchorAspect), anchorAspect: anchorAspect)
    }

    private static func cell(_ size: CGSize) -> MangaPageCell {
        MangaPageCell(frame: CGRect(origin: .zero, size: size))
    }

    /// A single page on the left side, the only side it has.
    private static func singleCell(
        _ size: CGSize, _ image: UIImage, correction: PageCorrection?
    ) -> MangaPageCell {
        let cell = cell(size)
        cell.configure(
            slot: .single(0),
            readingDirection: .rtl,
            leadingImage: image,
            trailingImage: nil,
            corrections: correction.map { [.left: $0] } ?? [:]
        )
        return cell
    }

    private static func resize(_ cell: MangaPageCell, to size: CGSize) {
        cell.frame.size = size
        cell.layoutIfNeeded()
    }

    /// The view that draws `side`'s image, and the pane it is in.
    private static func views(
        _ cell: MangaPageCell, _ side: MangaPageSide
    ) throws -> (image: UIImageView, pane: UIView) {
        func imageViews(in view: UIView) -> [UIImageView] {
            view.subviews.flatMap { [$0 as? UIImageView].compactMap { $0 } + imageViews(in: $0) }
        }
        let image = try #require(cell.image(forSide: side))
        let view = try #require(imageViews(in: cell.contentView).first { $0.image === image })
        return (view, try #require(view.superview))
    }

    private static func expect(
        _ got: CGRect?, _ wanted: CGRect, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard let got else {
            Issue.record("no frame, wanted \(wanted)", sourceLocation: sourceLocation)
            return
        }
        let apart = [
            got.minX - wanted.minX, got.minY - wanted.minY, got.width - wanted.width, got.height - wanted.height,
        ]
        #expect(apart.allSatisfy { abs($0) < 0.01 }, "got \(got), wanted \(wanted)", sourceLocation: sourceLocation)
    }

    @Test func aCorrectedSinglePageIsPaintedAtTheAnchorsHeight() throws {
        let cell = Self.singleCell(
            Self.portrait, Self.image(225, 300), correction: Self.correction(s: 1, dx: 0.02, anchorAspect: 0.8)
        )
        Self.expect(cell.artFrame(forSide: .left), CGRect(x: 1.875, y: 12.5, width: 281.25, height: 375))
        // The page has the cell's shape, so its view is where its art is.
        Self.expect(cell.imageFrame(forSide: .left), CGRect(x: 1.875, y: 12.5, width: 281.25, height: 375))
        #expect(try Self.views(cell, .left).pane.clipsToBounds)
    }

    @Test func aLinedUpPageStaysLinedUpWhenItsCellIsLaidOutZoomed() throws {
        let cell = Self.singleCell(
            Self.portrait, Self.image(225, 300), correction: Self.correction(s: 1, dx: 0.02, anchorAspect: 0.8)
        )
        let zoomView = try #require(cell.contentView.subviews.lazy.compactMap { $0 as? UIScrollView }.first)
        zoomView.setZoomScale(2.5, animated: false)
        cell.setNeedsLayout()
        cell.layoutIfNeeded()
        #expect(zoomView.zoomScale == 2.5)
        Self.expect(cell.artFrame(forSide: .left), CGRect(x: 1.875, y: 12.5, width: 281.25, height: 375))
    }

    @Test func aLinedUpPageStaysLinedUpWhenItsCellIsResized() {
        let image = Self.image(225, 300)
        let correction = Self.correction(s: 1, dx: 0.02, anchorAspect: 0.8)
        let cell = Self.singleCell(Self.portrait, image, correction: correction)

        Self.resize(cell, to: Self.sideways)
        Self.expect(cell.artFrame(forSide: .left), CGRect(x: 81.5, y: 0, width: 225, height: 300))
        for size in [Self.portrait, Self.sideways] {
            Self.resize(cell, to: size)
            #expect(cell.artFrame(forSide: .left)
                == Self.singleCell(size, image, correction: correction).artFrame(forSide: .left))
        }
    }

    @Test(arguments: [ReadingDirection.rtl, .ltr])
    func aLinedUpCompanionStaysLinedUpWhenItsCellIsResized(direction: ReadingDirection) {
        let active = Self.image(200, 300)
        let companion = Self.image(192, 300)
        let side: MangaPageSide = direction == .rtl ? .left : .right
        func compareCell(_ size: CGSize) -> MangaPageCell {
            let cell = Self.cell(size)
            cell.configure(
                slot: Self.compare,
                readingDirection: direction,
                leadingImage: active,
                trailingImage: companion,
                corrections: [side: Self.correction(s: 1.1, dx: 0, dy: 0.01, anchorAspect: 2.0 / 3)]
            )
            return cell
        }
        let cell = compareCell(Self.open)
        for (size, art) in [
            (CGSize(width: 600, height: 800), CGRect(x: 300, y: 148, width: 316.8, height: 495)),
            (Self.open, CGRect(x: 400, y: -36, width: 422.4, height: 660)),
        ] {
            Self.resize(cell, to: size)
            Self.expect(
                cell.artFrame(forSide: side),
                side == .left ? art.offsetBy(dx: -art.width, dy: 0) : art
            )
            #expect(cell.artFrame(forSide: side) == compareCell(size).artFrame(forSide: side))
        }
    }

    @Test(arguments: [ReadingDirection.rtl, .ltr])
    func aCompanionStaysAtTheSeamAndInItsPane(direction: ReadingDirection) throws {
        let active = Self.image(200, 300)
        let companion = Self.image(192, 300)
        let activeSide: MangaPageSide = direction == .rtl ? .right : .left
        let companionSide: MangaPageSide = direction == .rtl ? .left : .right
        let cell = Self.cell(Self.open)
        let plain = Self.cell(Self.open)
        for (cell, corrections) in [
            (cell, [companionSide: Self.correction(s: 1.1, dx: 0.02, dy: 0.01, anchorAspect: 2.0 / 3)]),
            (plain, [:]),
        ] {
            cell.configure(
                slot: Self.compare,
                readingDirection: direction,
                leadingImage: active,
                trailingImage: companion,
                corrections: corrections
            )
        }

        // Taller and wider than its half, so it would cover the read page or leave the cell without the clip.
        Self.expect(
            cell.artFrame(forSide: companionSide),
            CGRect(x: direction == .rtl ? 400 - 422.4 : 400, y: -36, width: 422.4, height: 660)
        )
        let (_, pane) = try Self.views(cell, companionSide)
        #expect(pane.clipsToBounds)
        #expect(pane.frame == CGRect(x: direction == .rtl ? 0 : 400, y: 0, width: 400, height: 600))

        #expect(cell.artFrame(forSide: activeSide) == plain.artFrame(forSide: activeSide))
        #expect(try !Self.views(cell, activeSide).pane.clipsToBounds)
    }

    @Test func withoutACorrectionNothingIsClippedOrMoved() throws {
        let first = Self.image(200, 300)
        let second = Self.image(150, 300)
        let left = CGRect(x: 100, y: 0, width: 300, height: 600)
        let right = CGRect(x: 400, y: 0, width: 400, height: 600)
        let cases: [(PageSlot, UIImage?, [MangaPageSide: CGRect])] = [
            (.single(0), nil, [.left: CGRect(x: 0, y: 0, width: 800, height: 600)]),
            (.pair(leading: 0, trailing: 1), second, [.left: left, .right: right]),
            (Self.compare, second, [.left: left, .right: right]),
        ]
        for (slot, trailing, frames) in cases {
            let cell = Self.cell(Self.open)
            cell.configure(slot: slot, readingDirection: .rtl, leadingImage: first, trailingImage: trailing)
            for (side, frame) in frames {
                Self.expect(cell.imageFrame(forSide: side), frame)
                let (image, pane) = try Self.views(cell, side)
                #expect(image.transform == .identity)
                #expect(!pane.clipsToBounds)
            }
        }
    }

    @Test func aLandscapePageIsDrawnPlainUnderACorrection() throws {
        let cell = Self.singleCell(
            Self.portrait, Self.image(400, 300), correction: Self.correction(s: 1.1, dx: 0.02, anchorAspect: 0.8)
        )
        Self.expect(cell.artFrame(forSide: .left), CGRect(x: 0, y: 87.5, width: 300, height: 225))
        #expect(try !Self.views(cell, .left).pane.clipsToBounds)
    }

    @Test func aReusedCellForgetsItsCorrection() throws {
        let image = Self.image(225, 300)
        let correction = Self.correction(s: 1, dx: 0.02, anchorAspect: 0.8)
        let cell = Self.singleCell(Self.portrait, image, correction: correction)
        #expect(cell.correction(forSide: .left) == correction)
        cell.prepareForReuse()
        #expect(cell.correction(forSide: .left) == nil)

        // A cell on screen is configured again without being reused.
        for reused in [cell, Self.singleCell(Self.portrait, image, correction: correction)] {
            reused.configure(slot: .single(1), readingDirection: .rtl, leadingImage: image, trailingImage: nil)
            #expect(reused.correction(forSide: .left) == nil)
            Self.expect(reused.artFrame(forSide: .left), CGRect(x: 0, y: 0, width: 300, height: 400))
            #expect(try !Self.views(reused, .left).pane.clipsToBounds)
        }
    }

    @Test func theTurnCoverKeepsTheCorrection() throws {
        let cell = Self.singleCell(
            Self.portrait, Self.image(225, 300), correction: Self.correction(s: 1, dx: 0.02, anchorAspect: 0.8)
        )
        let cover = Self.cell(Self.portrait)
        cover.show(try #require(cell.contents))
        Self.expect(cover.artFrame(forSide: .left), CGRect(x: 1.875, y: 12.5, width: 281.25, height: 375))
        #expect(cover.artFrame(forSide: .left) == cell.artFrame(forSide: .left))
    }

    /// The correction is chosen with the picture it is for, so a picture without one drops the last one's.
    @Test func aPageThatLoadsLaterIsDrawnWithTheCorrectionItCameWith() {
        let image = Self.image(225, 300)
        let correction = Self.correction(s: 1, dx: 0.02, anchorAspect: 0.8)
        let cell = Self.cell(Self.portrait)
        let token = cell.configure(slot: .single(0), readingDirection: .rtl, leadingImage: nil, trailingImage: nil)

        cell.setImage(image, forSide: .left, token: UUID(), correction: correction)
        #expect(cell.correction(forSide: .left) == nil)

        cell.setImage(image, forSide: .left, token: token, correction: correction)
        Self.expect(cell.artFrame(forSide: .left), CGRect(x: 1.875, y: 12.5, width: 281.25, height: 375))

        cell.setImage(image, forSide: .left, token: token)
        Self.expect(cell.artFrame(forSide: .left), CGRect(x: 0, y: 0, width: 300, height: 400))
    }

    /// How a single page that was not at hand arrives: its correction was chosen when the cell was configured.
    @Test func aPageAppliedLaterKeepsTheCorrectionItsCellWasConfiguredWith() {
        let correction = Self.correction(s: 1, dx: 0.02, anchorAspect: 0.8)
        let cell = Self.cell(Self.portrait)
        let token = cell.configure(
            slot: .single(0),
            readingDirection: .rtl,
            leadingImage: nil,
            trailingImage: nil,
            corrections: [.left: correction]
        )
        cell.applyImage(Self.image(225, 300), forPage: 0, expectedToken: token)
        #expect(cell.correction(forSide: .left) == correction)
        Self.expect(cell.artFrame(forSide: .left), CGRect(x: 1.875, y: 12.5, width: 281.25, height: 375))
    }

    @Test func aCorrectionSetOnItsOwnMovesThePageAtOnce() {
        let cell = Self.singleCell(Self.portrait, Self.image(225, 300), correction: nil)
        cell.setCorrection(Self.correction(s: 1, dx: 0.02, anchorAspect: 0.8), forSide: .left)
        Self.expect(cell.artFrame(forSide: .left), CGRect(x: 1.875, y: 12.5, width: 281.25, height: 375))
        cell.setCorrection(nil, forSide: .left)
        Self.expect(cell.artFrame(forSide: .left), CGRect(x: 0, y: 0, width: 300, height: 400))
    }
}
#endif
