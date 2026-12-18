#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
@testable import ReaderEngine

/// A page's load can be cancelled while its cell lives on, so these follow a page until its cell shows
/// the image or the error.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MangaPageLoadingTests {
    private nonisolated static let portrait = CGSize(width: 80, height: 120)
    private nonisolated static let landscape = CGSize(width: 160, height: 120)
    private nonisolated static let strip = CGSize(width: 80, height: 400)

    struct Paging: Sendable {
        let mode: PageLayoutMode
        var direction: ReadingDirection = .ltr
        /// How far the reader goes back. Cells one step away are kept, farther ones are reused.
        var stepsAway = 1
        /// Whether the page loads while the reader is away from it, or only once they are back.
        var loadsWhileAway = false
        var memoryRunsLow = false
    }

    // MARK: - Leaving a page before it has loaded

    @Test(arguments: [
        Paging(mode: .single),
        Paging(mode: .single, direction: .rtl),
        Paging(mode: .doubleSpread, direction: .rtl),
        Paging(mode: .single, loadsWhileAway: true),
        Paging(mode: .doubleSpread, direction: .rtl, loadsWhileAway: true),
        Paging(mode: .single, stepsAway: 5),
        Paging(mode: .single, memoryRunsLow: true),
        Paging(mode: .doubleSpread, direction: .rtl, loadsWhileAway: true, memoryRunsLow: true),
    ])
    func pageLeftWhileLoadingShowsItsImageOnReturn(paging: Paging) async throws {
        let later = Set(6..<20)
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 4,
            heldPages: later,
            layoutMode: paging.mode,
            readingDirection: paging.direction
        )
        try await reader.wait { $0.display(of: 4) == .image }
        try reader.step(.forward) { $0.page >= 6 }
        let target = reader.page
        try await Task.sleep(for: .milliseconds(50))
        #expect(reader.display(of: target) == .spinner)

        for _ in 0..<paging.stepsAway {
            reader.step(.backward)
            try await Task.sleep(for: .milliseconds(50))
        }
        if paging.loadsWhileAway {
            reader.release(later)
            try await Task.sleep(for: .milliseconds(200))
        }
        if paging.memoryRunsLow {
            NotificationCenter.default.post(
                name: UIApplication.didReceiveMemoryWarningNotification,
                object: UIApplication.shared
            )
            await reader.cache.clearAll()
            try await Task.sleep(for: .milliseconds(50))
        }
        for _ in 0..<paging.stepsAway { reader.step(.forward) }
        #expect(reader.page == target)
        reader.release(later)

        try await reader.wait { $0.display(of: target) == .image }
    }

    /// The half that had loaded is still in the cell, whatever the cache has dropped since.
    @Test func halfASpreadStaysWhileTheOtherIsAskedForAgain() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 3,
            heldPages: Set(5..<20),
            layoutMode: .doubleSpread
        )
        reader.step(.forward)
        let pair = [5, 6]
        #expect(reader.controller.currentSnapshot.slots.contains(.pair(leading: 5, trailing: 6)))
        #expect(pair.contains(reader.page))
        reader.release([5])
        try await reader.wait { $0.images(of: 6).count == 1 }

        reader.step(.backward)
        try await Task.sleep(for: .milliseconds(50))
        await reader.cache.clearAll()
        reader.step(.forward)
        #expect(reader.images(of: 6).count == 1)
        reader.release([6])
        try await reader.wait { $0.display(of: 6) == .image }
    }

    @Test func pageScrolledAwayWhileLoadingShowsItsImageOnReturn() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 60),
            initialPage: 20,
            heldPages: [22]
        )
        try await reader.waitForHeights(of: 17...21)
        for _ in 0..<3 {
            reader.scroll(by: reader.top(of: 22) - 400)
            try await Task.sleep(for: .milliseconds(50))
            #expect(reader.display(of: 22) == .spinner)
            reader.scroll(by: reader.top(of: 22) - 900)
            try await Task.sleep(for: .milliseconds(50))
        }
        reader.scroll(by: reader.top(of: 22) - 400)
        reader.release([22])

        try await reader.wait { $0.display(of: 22) == .image }
    }

    /// The current page grows as it loads and pushes the next one off the screen with its load under way.
    @Test func pagePushedOffScreenByTheCurrentOneStillLoads() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            heldPages: [25, 26]
        )
        try await Task.sleep(for: .milliseconds(100))
        #expect(reader.display(of: 26) == .spinner)
        reader.release([25])
        try await reader.waitForHeights(of: 25...25)
        #expect(reader.top(of: 26) > 852)
        try await Task.sleep(for: .milliseconds(50))

        reader.release([26])
        try await reader.waitForHeights(of: 26...26)
        #expect(reader.savedPages == [])
        reader.scroll(by: reader.top(of: 26))
        #expect(reader.display(of: 26) == .image)
    }

    /// The cell asks for the page first here, and the prefetch window comes to it later.
    @Test func pageAskedForBeforeThePrefetchStillLoadsWhenItsCellLeaves() async throws {
        let provider = StripProvider(sizes: Array(repeating: Self.portrait, count: 10), held: [5])
        let cache = PagePrefetchCache()
        let cell = Task { try await cache.image(for: 5, editionKey: "raw", provider: provider) }
        try await waitUntil("page 5 was asked for") { provider.requestedPages.contains(5) }
        await cache.prefetch(around: 4, pageCount: 10, editionKey: "raw", provider: provider)
        cell.cancel()
        _ = try await outcome(of: cell, "the cell let go of the page")
        try await Task.sleep(for: .milliseconds(50))

        provider.release([5])
        for _ in 0..<100 where cache.cachedImage(editionKey: "raw", pageIndex: 5) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(cache.cachedImage(editionKey: "raw", pageIndex: 5) != nil)
    }

    // MARK: - A load cancelled under a page on screen

    @Test func pageWhoseLoadIsCancelledUnderItIsAskedForAgain() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 4,
            heldPages: [4],
            layoutMode: .single
        )
        try await Task.sleep(for: .milliseconds(100))
        await reader.cache.cancelAll()
        try await Task.sleep(for: .milliseconds(50))
        reader.release([4])

        try await reader.wait { $0.display(of: 4) == .image }
    }

    @Test func pageWhoseLoadIsAlwaysCancelledShowsItsError() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 4,
            heldPages: Set(0..<20),
            layoutMode: .single
        )
        reader.provider.fail(with: URLError(.cancelled))
        reader.release(Set(0..<20))

        try await reader.wait { $0.display(of: 4) == .error }
    }

    // MARK: - O918: Double-spread persistence, non-disruptive discovery, retry, and half-spread error UI

    @Test func reopenPreservesDoubleSpreadPairingFromPersistedLandscapePagesAndOPDSMetadata() async throws {
        var sizes = Array(repeating: Self.portrait, count: 8)
        sizes[2] = Self.landscape

        // First open discovers landscape page 2 and emits it through onLandscapePagesChange.
        let first = try await Reader(
            pages: sizes,
            initialPage: 1,
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            readingDirection: .rtl
        )
        try await first.wait("landscape page 2 discovered and reported") {
            $0.savedLandscapePages.contains { $0.editionKey == "raw" && $0.pages.contains(2) }
        }
        let persisted = try #require(first.savedLandscapePages.last?.pages)
        #expect(persisted == [2])

        // Reopening with persisted landscape pages preserves pairing before page 2 decodes.
        let reopened = try await Reader(
            pages: sizes,
            initialPage: 3,
            heldPages: [2],
            initialLandscapePagesByEdition: ["raw": persisted],
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            readingDirection: .rtl
        )
        #expect(reopened.controller.currentSnapshot.slots == [
            .single(0),
            .single(1),
            .single(2),
            .pair(leading: 3, trailing: 4),
            .pair(leading: 5, trailing: 6),
            .single(7),
        ])

        // Opening an OPDS volume whose readingOrder declares width > height seeds pairing before decoding.
        let baseURL = try #require(URL(string: "https://opds.example.com/p"))
        let opdsMetadata = OPDSStreamMetadata(readingOrder: sizes.enumerated().map { index, size in
            OPDSReadingOrderLink(
                url: baseURL.appendingPathComponent("\(index)"),
                width: Int(size.width),
                height: Int(size.height)
            )
        })
        let opdsReader = try await Reader(
            pages: sizes,
            initialPage: 3,
            heldPages: [2],
            streamMetadata: opdsMetadata,
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            readingDirection: .rtl
        )
        #expect(opdsReader.controller.currentSnapshot.slots == reopened.controller.currentSnapshot.slots)
    }

    @Test(arguments: [ReadingDirection.ltr, ReadingDirection.rtl])
    func aheadLandscapeDiscoveryPreservesCellZoomAndOffset(direction: ReadingDirection) async throws {
        var sizes = Array(repeating: Self.portrait, count: 8)
        sizes[4] = Self.landscape

        let viewport = CGSize(width: 800, height: 600)
        let reader = try await Reader(
            pages: sizes,
            initialPage: 1,
            heldPages: [4],
            viewport: viewport,
            layoutMode: .doubleSpread,
            readingDirection: direction
        )
        try await reader.wait("initial spread loaded") { $0.display(of: 1) == .image }

        let zoomView = try #require(reader.zoomView(of: 1))
        zoomView.setZoomScale(2.5, animated: false)
        zoomView.layoutIfNeeded()
        zoomView.contentOffset = CGPoint(x: 120, y: 80)

        // Release ahead landscape page 4 so prefetch discovers it while the reader is zoomed into (1, 2).
        reader.release([4])
        try await reader.wait("ahead landscape page 4 updated slots") {
            $0.controller.currentSnapshot.slots.contains(.single(4))
        }

        let updatedSlots = reader.controller.currentSnapshot.slots
        #expect(updatedSlots == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .single(3),
            .single(4),
            .pair(leading: 5, trailing: 6),
            .single(7),
        ])

        let expectedDisplayIndex = SpreadLayoutCalculator.displayIndex(
            forSlot: 1,
            slotCount: updatedSlots.count,
            direction: direction,
            mode: .doubleSpread
        )
        #expect(abs(reader.collectionView.contentOffset.x - CGFloat(expectedDisplayIndex) * viewport.width) < 1)

        let postZoomView = try #require(reader.zoomView(of: 1))
        #expect(abs(postZoomView.zoomScale - 2.5) < 0.01)
        #expect(abs(postZoomView.contentOffset.x - 120) < 1)
        #expect(abs(postZoomView.contentOffset.y - 80) < 1)
    }

    @Test(arguments: [ReadingDirection.ltr, ReadingDirection.rtl])
    func aheadLandscapeDiscoveryDefersRelayoutDuringActiveSwipeAndFlushesWhenScrollingEnds(
        direction: ReadingDirection
    ) async throws {
        var sizes = Array(repeating: Self.portrait, count: 8)
        sizes[4] = Self.landscape

        let viewport = CGSize(width: 800, height: 600)
        let reader = try await Reader(
            pages: sizes,
            initialPage: 1,
            heldPages: [4],
            viewport: viewport,
            layoutMode: .doubleSpread,
            readingDirection: direction
        )
        try await reader.wait("initial spread loaded") { $0.display(of: 1) == .image }
        let slotsBefore = reader.controller.currentSnapshot.slots
        #expect(slotsBefore.count == 5)

        let startX = reader.collectionView.contentOffset.x
        let stepSign: CGFloat = direction == .ltr ? 1 : -1
        let midSwipeX = startX + stepSign * (viewport.width * 0.4)

        // Simulate an active user drag partway toward the next spread.
        reader.controller.scrollViewWillBeginDragging(reader.collectionView)
        reader.collectionView.contentOffset.x = midSwipeX

        reader.release([4])
        try await reader.wait("landscape page 4 discovered during swipe") {
            $0.controller.currentSnapshot.landscapePages.contains(4)
        }

        // Relayout must stay deferred while dragging so slots and contentOffset do not snap mid-swipe.
        #expect(reader.controller.currentSnapshot.slots == slotsBefore)
        #expect(abs(reader.collectionView.contentOffset.x - midSwipeX) < 1)

        // Decelerating must keep the relayout deferred until scrolling completely ends.
        reader.collectionView.contentOffset.x = startX + stepSign * viewport.width
        reader.controller.scrollViewDidEndDragging(reader.collectionView, willDecelerate: true)
        #expect(reader.controller.currentSnapshot.slots == slotsBefore)

        // Ending deceleration settles the new page and flushes the deferred relayout.
        reader.controller.scrollViewDidEndDecelerating(reader.collectionView)
        #expect(reader.page == 3)
        #expect(reader.controller.currentSnapshot.slots == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .single(3),
            .single(4),
            .pair(leading: 5, trailing: 6),
            .single(7),
        ])
    }

    @Test(arguments: [ReadingDirection.ltr, ReadingDirection.rtl])
    func aheadLandscapeDiscoveryDefersDuringAnimatedHorizontalTurnAndLandsOnTargetSlot(
        direction: ReadingDirection
    ) async throws {
        var sizes = Array(repeating: Self.portrait, count: 10)
        sizes[6] = Self.landscape

        let viewport = CGSize(width: 800, height: 600)
        let reader = try await Reader(
            pages: sizes,
            initialPage: 1,
            heldPages: [6],
            viewport: viewport,
            layoutMode: .doubleSpread,
            readingDirection: direction
        )
        try await reader.wait("initial spread loaded") { $0.display(of: 1) == .image }
        let slotsBefore = reader.controller.currentSnapshot.slots
        #expect(slotsBefore.count == 6)

        let startX = reader.collectionView.contentOffset.x
        let stepSign: CGFloat = direction == .ltr ? 1 : -1

        // Begin an animated forward turn from (1, 2) to (3, 4) and position mid-animation.
        reader.controller.stepForward(animated: true)
        #expect(reader.page == 3)
        let midAnimationX = startX + stepSign * (viewport.width * 0.45)
        reader.collectionView.contentOffset.x = midAnimationX

        // Discover ahead landscape page 6 while the animated turn is still in flight.
        reader.release([6])
        try await reader.wait("landscape page 6 discovered mid-animation") {
            $0.controller.currentSnapshot.landscapePages.contains(6)
        }

        // Relayout must wait for the animation to end instead of snapping from the mid-animation offset.
        #expect(reader.controller.currentSnapshot.slots == slotsBefore)
        #expect(abs(reader.collectionView.contentOffset.x - midAnimationX) < 1)

        // Complete the scrolling animation on the target slot (3, 4); deferred relayout flushes cleanly.
        reader.collectionView.contentOffset.x = startX + stepSign * viewport.width
        reader.controller.scrollViewDidEndScrollingAnimation(reader.collectionView)

        let updatedSlots = reader.controller.currentSnapshot.slots
        #expect(updatedSlots == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .pair(leading: 3, trailing: 4),
            .single(5),
            .single(6),
            .pair(leading: 7, trailing: 8),
            .single(9),
        ])
        #expect(reader.page == 3)
        let expectedDisplayIndex = SpreadLayoutCalculator.displayIndex(
            forSlot: 2,
            slotCount: updatedSlots.count,
            direction: direction,
            mode: .doubleSpread
        )
        #expect(abs(reader.collectionView.contentOffset.x - CGFloat(expectedDisplayIndex) * viewport.width) < 1)
    }

    @Test(arguments: [ReadingDirection.ltr, ReadingDirection.rtl])
    func deferredDoubleSpreadRelayoutRecoversAfterResizeInterruptsActiveScrollSession(
        direction: ReadingDirection
    ) async throws {
        var sizes = Array(repeating: Self.portrait, count: 10)
        // Both pages 3 and 4 sit ahead of (1, 2) and within the default ±3 prefetch window around page 1.
        sizes[3] = Self.landscape
        sizes[4] = Self.landscape

        let viewport = CGSize(width: 800, height: 600)
        let reader = try await Reader(
            pages: sizes,
            initialPage: 1,
            heldPages: [3, 4],
            viewport: viewport,
            layoutMode: .doubleSpread,
            readingDirection: direction
        )
        try await reader.wait("initial spread loaded") { $0.display(of: 1) == .image }
        let slotsBefore = reader.controller.currentSnapshot.slots
        #expect(slotsBefore.count == 6)

        // Start a drag that ends with deceleration, without ever receiving scrollViewDidEndDecelerating.
        reader.controller.scrollViewWillBeginDragging(reader.collectionView)
        reader.controller.scrollViewDidEndDragging(reader.collectionView, willDecelerate: true)

        reader.release([3])
        try await reader.wait("landscape page 3 discovered during interrupted deceleration") {
            $0.controller.currentSnapshot.landscapePages.contains(3)
        }
        #expect(reader.controller.currentSnapshot.slots == slotsBefore)

        // Bounds resize interrupts deceleration; scroll session flag clears and deferred relayout flushes.
        reader.resize(to: CGSize(width: 900, height: 600))
        #expect(reader.controller.currentSnapshot.slots.contains(.single(3)))

        // A subsequent ahead landscape discovery must also apply immediately instead of staying stuck deferred.
        reader.release([4])
        try await reader.wait("landscape page 4 applied after resize recovery") {
            $0.controller.currentSnapshot.slots.contains(.single(4))
        }
        #expect(reader.controller.currentSnapshot.slots == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .single(3),
            .single(4),
            .pair(leading: 5, trailing: 6),
            .pair(leading: 7, trailing: 8),
            .single(9),
        ])
    }

    @Test func singlePageFailedShowsRetryButtonAndPreservesEdgeAndCenterTapZones() async throws {
        let viewport = CGSize(width: 400, height: 600)
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 10),
            initialPage: 4,
            failedPages: [4: URLError(.timedOut)],
            viewport: viewport,
            layoutMode: .single,
            readingDirection: .rtl
        )
        try await reader.wait("single page error shown") {
            ($0.cell(of: 4) as? MangaPageCell)?.showsError(forPage: 4) == true
        }

        let cell = try #require(reader.cell(of: 4) as? MangaPageCell)
        let retryButton = try #require(cell.retryButton(forPage: 4))
        #expect(cell.errorMessage(forPage: 4) == "Unable to load page 5.")

        // Tapping the Retry button hits the button directly; taps on edge and center zones outside it pass through.
        let retryCenter = retryButton.convert(
            CGPoint(x: retryButton.bounds.midX, y: retryButton.bounds.midY),
            to: cell
        )
        #expect(cell.hitTest(retryCenter, with: nil)?.isDescendant(of: retryButton) == true)
        #expect(cell.excludesGestureRecognition(for: retryButton) == true)
        #expect(cell.excludesGestureRecognition(for: retryButton.titleLabel) == true)
        #expect(cell.excludesGestureRecognition(for: cell.contentView) == false)

        let leftEdgeHit = cell.hitTest(CGPoint(x: 20, y: viewport.height / 2), with: nil)
        let rightEdgeHit = cell.hitTest(CGPoint(x: viewport.width - 20, y: viewport.height / 2), with: nil)
        let centerOutsideButtonHit = cell.hitTest(CGPoint(x: viewport.width / 2, y: 40), with: nil)
        #expect(leftEdgeHit?.isDescendant(of: retryButton) == false)
        #expect(rightEdgeHit?.isDescendant(of: retryButton) == false)
        #expect(centerOutsideButtonHit?.isDescendant(of: retryButton) == false)

        // Clearing the error and tapping Retry reloads only page 4 and removes the error UI.
        reader.provider.fail(pages: [4], with: nil)
        retryButton.sendActions(for: .touchUpInside)

        try await reader.wait("single page recovered after retry") {
            $0.display(of: 4) == .image
        }
        #expect(!cell.showsError(forPage: 4))
        #expect(cell.retryButton(forPage: 4) == nil)
    }

    @Test(arguments: [ReadingDirection.ltr, ReadingDirection.rtl])
    func halfSpreadFailureShowsPerSideErrorWhenSiblingLoadsFirstAndRetriesIsolated(
        direction: ReadingDirection
    ) async throws {
        let viewport = CGSize(width: 800, height: 600)
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 10),
            initialPage: 1,
            heldPages: [2],
            failedPages: [2: URLError(.timedOut)],
            viewport: viewport,
            layoutMode: .doubleSpread,
            readingDirection: direction
        )

        try await reader.wait("sibling page 1 loaded") {
            ($0.cell(of: 1) as? MangaPageCell)?.image(forPage: 1) != nil
        }
        let cell = try #require(reader.cell(of: 1) as? MangaPageCell)
        let originalSiblingImage = try #require(cell.image(forPage: 1))
        #expect(cell.isLoading(forPage: 2))

        // Release page 2 to fail while page 1 is already loaded.
        reader.release([2])
        try await reader.wait("page 2 error displayed beside loaded sibling") {
            ($0.cell(of: 1) as? MangaPageCell)?.showsError(forPage: 2) == true
        }

        #expect(cell.image(forPage: 1) === originalSiblingImage)
        #expect(!cell.showsError(forPage: 1))
        #expect(cell.errorMessage(forPage: 2) == "Unable to load page 3.")

        let overlayFrame = try #require(cell.errorOverlayFrame(forPage: 2))
        if direction == .ltr {
            #expect(overlayFrame.minX >= viewport.width / 2 - 1)
        } else {
            #expect(overlayFrame.maxX <= viewport.width / 2 + 1)
        }

        // Retrying page 2 reloads only page 2 without clearing or re-requesting page 1.
        let siblingRequestsBefore = reader.provider.requestLog.filter { $0 == 1 }.count
        let retryButton = try #require(cell.retryButton(forPage: 2))
        reader.provider.fail(pages: [2], with: nil)
        retryButton.sendActions(for: .touchUpInside)

        try await reader.wait("failed half recovered") {
            $0.display(of: 1) == .image
        }
        #expect(cell.image(forPage: 1) === originalSiblingImage)
        #expect(cell.image(forPage: 2) != nil)
        #expect(!cell.showsError(forPage: 2))
        #expect(reader.provider.requestLog.filter { $0 == 1 }.count == siblingRequestsBefore)
    }

    @Test(arguments: [ReadingDirection.ltr, ReadingDirection.rtl])
    func halfSpreadFailureKeepsErrorVisibleWhenSiblingLoadsAfterFailure(
        direction: ReadingDirection
    ) async throws {
        let viewport = CGSize(width: 800, height: 600)
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 10),
            initialPage: 1,
            heldPages: [1],
            failedPages: [2: URLError(.timedOut)],
            viewport: viewport,
            layoutMode: .doubleSpread,
            readingDirection: direction
        )

        try await reader.wait("page 2 failed first") {
            ($0.cell(of: 1) as? MangaPageCell)?.showsError(forPage: 2) == true
        }
        let cell = try #require(reader.cell(of: 1) as? MangaPageCell)

        // Sibling page 1 finishes after page 2 already failed: applying page 1 must NOT hide page 2's error.
        reader.release([1])
        try await reader.wait("sibling page 1 loaded after page 2 failed") {
            ($0.cell(of: 1) as? MangaPageCell)?.image(forPage: 1) != nil
        }

        #expect(cell.showsError(forPage: 2))
        #expect(!cell.showsError(forPage: 1))
        let retryButton = try #require(cell.retryButton(forPage: 2))

        // Retrying page 2 recovers cleanly while keeping page 1 intact.
        let originalSiblingImage = try #require(cell.image(forPage: 1))
        reader.provider.fail(pages: [2], with: nil)
        retryButton.sendActions(for: .touchUpInside)

        try await reader.wait("both halves loaded after retry") {
            $0.display(of: 1) == .image
        }
        #expect(cell.image(forPage: 1) === originalSiblingImage)
        #expect(cell.image(forPage: 2) != nil)
        #expect(!cell.showsError(forPage: 2))
    }
}
#endif
