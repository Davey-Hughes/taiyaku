#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
@testable import ReaderEngine

/// The outgoing edition stays readable until the incoming page is decoded, so the reader can move on
/// while a switch is under way.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MangaEditionSwitchTests {
    private nonisolated static let portrait = CGSize(width: 80, height: 120)
    private nonisolated static let strip = CGSize(width: 80, height: 400)

    /// Maps each page to the one after it, which tells a mapped page from one carried over.
    private func makeReader(
        mode: PageLayoutMode,
        direction: ReadingDirection = .ltr,
        initialPage: Int = 10,
        pageSize: CGSize = portrait
    ) async throws -> Reader {
        let reader = try await Reader(
            pages: Array(repeating: pageSize, count: 40),
            otherEditionPages: Array(repeating: pageSize, count: 41),
            initialPage: initialPage,
            heldOtherPages: Set(0..<41),
            layoutMode: mode,
            readingDirection: direction,
            editionMapper: { _, page, _ in page + 1 }
        )
        try await reader.wait { $0.display(of: initialPage) == .image }
        return reader
    }

    @Test(arguments: [
        (PageLayoutMode.single, ReadingDirection.ltr),
        (.single, .rtl),
        (.doubleSpread, .rtl),
        (.vertical, .ltr),
    ])
    func pageTurnsMadeWhileAnEditionLoadsAreKept(mode: PageLayoutMode, direction: ReadingDirection) async throws {
        let reader = try await makeReader(mode: mode, direction: direction)
        reader.controller.switchEdition(to: "en")
        try await Task.sleep(for: .milliseconds(50))
        for _ in 0..<4 { reader.step(.forward) }
        let reached = reader.page
        #expect(reached > 12)
        #expect(reader.edition == "raw")

        reader.otherProvider.release(Set(0..<41))
        try await reader.wait { $0.edition == "en" }

        #expect(reader.page == reached + 1)
        #expect(reader.display(of: reached + 1) == .image)
        #expect(reader.saved.filter { $0.editionKey == "en" }.map(\.pageIndex) == [reached + 1])
    }

    @Test func turnsMadeWhileTheLaterPageLoadsAreKeptToo() async throws {
        let reader = try await makeReader(mode: .single)
        reader.controller.switchEdition(to: "en")
        for _ in 0..<4 { reader.step(.forward) }
        reader.otherProvider.release([11])
        try await Task.sleep(for: .milliseconds(200))
        #expect(reader.edition == "raw")

        reader.step(.backward)
        reader.otherProvider.release([15])
        try await Task.sleep(for: .milliseconds(200))
        #expect(reader.edition == "raw")
        #expect(reader.controller.currentSnapshot.isSwappingEdition)

        reader.otherProvider.release([14])
        try await reader.wait { $0.edition == "en" }
        #expect(reader.page == 14)
        #expect(reader.savedPages == [11, 12, 13, 14, 13, 14])
    }

    @Test func scrollingOnWhileAnEditionLoadsIsKeptInVerticalMode() async throws {
        let reader = try await makeReader(mode: .vertical, initialPage: 36, pageSize: Self.strip)
        try await reader.waitForHeights(of: 33...39)
        reader.controller.switchEdition(to: "en")
        reader.scroll(by: reader.top(of: 38) + 500)
        #expect(reader.page == 38)

        reader.otherProvider.release(Set(0..<41))
        try await reader.wait { $0.edition == "en" }
        try await reader.waitForHeights(of: 36...40)

        #expect(reader.page == 39)
        #expect(abs(reader.top(of: 39)) < 1)
        #expect(reader.savedPages == [38, 39])
        #expect(reader.saved.allSatisfy { !$0.isCompleted })
    }

    @Test func aSwipeUnderWayEndsBeforeTheEditionChanges() async throws {
        let reader = try await makeReader(mode: .single)
        object_setClass(reader.collectionView, DeceleratingCollectionView.self)
        reader.controller.switchEdition(to: "en")
        reader.collectionView.contentOffset.x = 393 * 10.6
        reader.otherProvider.release(Set(0..<41))
        try await Task.sleep(for: .milliseconds(200))
        #expect(reader.edition == "raw")
        #expect(abs(reader.collectionView.contentOffset.x - 393 * 10.6) < 1)

        reader.collectionView.contentOffset.x = 393 * 11
        object_setClass(reader.collectionView, UICollectionView.self)
        reader.controller.scrollViewDidEndDecelerating(reader.collectionView)
        #expect(reader.page == 11)
        try await reader.wait { $0.edition == "en" }
        #expect(reader.page == 12)
    }
}

/// Stands in for a collection view still moving after a swipe, which no test can make by hand.
private final class DeceleratingCollectionView: UICollectionView {
    override var isDecelerating: Bool { true }
}
#endif
