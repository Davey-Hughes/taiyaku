#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
@testable import ReaderEngine

/// Nobody turns a page by changing the reading direction, whether or not the pages are laid out again for it.
/// The reader's place, and everything that waits for a turn, must stay as it was.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MangaReaderDirectionTests {
    private nonisolated static let portrait = CGSize(width: 80, height: 120)
    private nonisolated static let landscape = CGSize(width: 160, height: 110)
    private nonisolated static let strip = CGSize(width: 80, height: 400)

    /// Outlasts the rest that sets one gesture apart from the next.
    private func rest() async throws {
        try await Task.sleep(for: .milliseconds(600))
    }

    /// Page 12 is the second of its spread.
    @Test(arguments: [PageLayoutMode.vertical, .single, .doubleSpread], [0, 12, 29])
    func changingTheDirectionIsNotATurn(mode: PageLayoutMode, page: Int) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 30),
            initialPage: page,
            cachedPages: 0...29,
            layoutMode: mode,
            readingDirection: .rtl
        )
        func showing() -> [Int] {
            (0..<30).filter { reader.controller.isShowing(editionKey: "raw", pageIndex: $0) }
        }
        try await rest()
        let shown = showing()
        for direction in [ReadingDirection.ltr, .rtl] {
            reader.controller.setReadingDirection(direction)
            reader.collectionView.layoutIfNeeded()
            #expect(reader.display(of: page) == .image)
            try await rest()
            #expect(reader.controller.currentSnapshot.readingDirection == direction)
            #expect(reader.page == page)
            #expect(showing() == shown)
        }
        #expect(!reader.controller.hasBeenScrolled)
        #expect(reader.saved.isEmpty)
        #expect(reader.boundaries.isEmpty)
    }

    @Test(arguments: [PageLayoutMode.vertical, .single, .doubleSpread])
    func aFinishIsNeitherRepeatedNorTakenBack(mode: PageLayoutMode) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 30),
            initialPage: 26,
            cachedPages: 20...29,
            layoutMode: mode,
            readingDirection: .rtl
        )
        try reader.step(.forward) { $0.saved.last?.isCompleted == true }
        let saves = reader.saved
        let page = reader.page
        for direction in [ReadingDirection.ltr, .rtl] {
            reader.controller.setReadingDirection(direction)
            try await rest()
        }
        #expect(reader.saved == saves)
        #expect(reader.page == page)
        #expect(reader.boundaries.isEmpty)

        reader.step(.forward)
        #expect(reader.saved == saves)
        #expect(reader.boundaries == [.next])
    }

    /// The turn after it is a turn like any other, the opposite way.
    @Test(arguments: [PageLayoutMode.single, .doubleSpread])
    func theNextTapTurnsThePageInTheNewDirection(mode: PageLayoutMode) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 30),
            initialPage: 11,
            cachedPages: 5...20,
            layoutMode: mode,
            readingDirection: .rtl
        )
        reader.controller.instantPageTurns = true
        try await rest()
        reader.controller.setReadingDirection(.ltr)
        try await rest()
        let before = ProcessInfo.processInfo.systemUptime
        let cell = try #require(reader.cell(of: 11) as? MangaPageCell)
        cell.onSingleTapPoint?(0.95, .zero)
        #expect(reader.savedPages == [mode == .single ? 12 : 13])
        #expect(try #require(reader.savedBegan.last) >= before)
    }

    /// The end of the animation is reported once the pages lie the other way.
    @Test func aTurnStillUnderWayIsSavedOnce() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 30),
            initialPage: 10,
            cachedPages: 5...20,
            layoutMode: .single,
            readingDirection: .rtl
        )
        reader.controller.stepForward(animated: true)
        reader.controller.setReadingDirection(.ltr)
        reader.controller.scrollViewDidEndScrollingAnimation(reader.collectionView)
        try await rest()
        #expect(reader.page == 11)
        #expect(reader.savedPages == [11])
        #expect(reader.display(of: 11) == .image)
    }

    /// A strip runs downwards in either direction.
    @Test func thePlaceInsideATallPageStays() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            cachedPages: 22...28
        )
        try await reader.waitForHeights(of: 22...28)
        reader.controller.scrollViewWillBeginDragging(reader.collectionView)
        reader.scroll(by: 900)
        let top = reader.top(of: 25)
        reader.controller.setReadingDirection(.rtl)
        try await rest()
        #expect(reader.page == 25)
        #expect(abs(reader.top(of: 25) - top) < 1)
        #expect(reader.saved.isEmpty)
    }

    /// The strip looks the same in either direction, and the pairs it is changed for do not.
    @Test(arguments: [ReadingDirection.ltr, .rtl])
    func thePairsFollowADirectionChosenInTheStrip(direction: ReadingDirection) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 60),
            initialPage: 26,
            cachedPages: 20...32,
            readingDirection: direction == .ltr ? .rtl : .ltr
        )
        reader.controller.setReadingDirection(direction)
        reader.controller.setLayoutMode(.doubleSpread)
        try await reader.wait { $0.display(of: 26) == .image }

        let cell = try #require(reader.cell(of: 26) as? MangaPageCell)
        #expect(reader.collectionView.bounds.intersects(cell.frame))
        let first = try place(of: 25, in: cell)
        let second = try place(of: 26, in: cell)
        #expect(direction == .ltr ? first.maxX <= second.minX : second.maxX <= first.minX)

        let width = reader.collectionView.bounds.width
        reader.controller.scrollViewWillBeginDragging(reader.collectionView)
        reader.collectionView.contentOffset.x += direction == .ltr ? width : -width
        reader.controller.scrollViewDidEndDecelerating(reader.collectionView)
        #expect(reader.savedPages == [27])
    }

    /// Where a page of a pair is drawn.
    private func place(of page: Int, in cell: MangaPageCell) throws -> CGRect {
        func imageViews(in view: UIView) -> [UIImageView] {
            view.subviews.flatMap { [$0 as? UIImageView].compactMap { $0 } + imageViews(in: $0) }
        }
        let image = try #require(cell.image(forPage: page))
        let view = try #require(imageViews(in: cell.contentView).first { $0.image === image })
        return view.convert(view.bounds, to: cell)
    }

    /// The last page is reached, but whether its end is too is known only once it has loaded.
    @Test func aFinishThatWaitsForTheLastPageToLoadIsStillSaved() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 8) + [Self.landscape, Self.landscape],
            initialPage: 7,
            heldPages: [9]
        )
        try await reader.waitForHeights(of: 4...8)
        reader.controller.beginTurn(at: 5)
        reader.step(.forward)
        #expect(reader.savedPages == [8])

        reader.controller.setReadingDirection(.rtl)
        reader.release([9])
        try await reader.waitForHeights(of: 9...9)
        #expect(reader.savedPages == [8, 9])
        #expect(reader.saved.map(\.isCompleted) == [false, true])
        #expect(reader.savedBegan == [5, 5])
    }
}
#endif
