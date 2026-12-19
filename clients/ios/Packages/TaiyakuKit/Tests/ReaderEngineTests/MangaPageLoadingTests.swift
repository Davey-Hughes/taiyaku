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

    // MARK: - A pair's two pages shown together

    @Test(arguments: [ReadingDirection.ltr, .rtl], [1, 2])
    func pairShowsNeitherPageUntilBothHaveLoaded(direction: ReadingDirection, late: Int) async throws {
        let early = 3 - late
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 10),
            initialPage: 1,
            heldPages: [late],
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            readingDirection: direction
        )
        try await reader.wait("page \(early) loaded") {
            ($0.cell(of: 1) as? MangaPageCell)?.image(forPage: early) != nil
        }
        #expect(reader.visibleImages(of: 1).isEmpty)

        reader.release([late])
        try await reader.wait("both pages loaded") { $0.display(of: 1) == .image }
        #expect(reader.visibleImages(of: 1).count == 2)
    }

    /// The prefetch can have one page of the next pair ready and the other still on its way.
    @Test(arguments: [ReadingDirection.ltr, .rtl], [5, 6])
    func turnToAPairWithOnePageCachedShowsNeitherUntilBothHaveLoaded(
        direction: ReadingDirection,
        late: Int
    ) async throws {
        let early = 11 - late
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 10),
            initialPage: 3,
            heldPages: [late],
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            readingDirection: direction
        )
        try await reader.wait("page \(early) was prefetched") {
            $0.display(of: 3) == .image && $0.cache.cachedPage(editionKey: "raw", pageIndex: early) != nil
        }

        reader.step(.forward)
        #expect(reader.page == 5)
        #expect((reader.cell(of: 5) as? MangaPageCell)?.image(forPage: early) != nil)
        #expect(reader.visibleImages(of: 5).isEmpty)

        reader.release([late])
        try await reader.wait("both pages loaded") { $0.display(of: 5) == .image }
        #expect(reader.visibleImages(of: 5).count == 2)
    }

    @Test(arguments: [ReadingDirection.ltr, .rtl])
    func pageWhosePartnerFailsIsShownAndStaysThroughTheRetry(direction: ReadingDirection) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 10),
            initialPage: 1,
            heldPages: [2],
            failedPages: [2: URLError(.timedOut)],
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            readingDirection: direction
        )
        try await reader.wait("page 1 loaded") {
            ($0.cell(of: 1) as? MangaPageCell)?.image(forPage: 1) != nil
        }
        #expect(reader.visibleImages(of: 1).isEmpty)

        reader.release([2])
        try await reader.wait("page 2 failed") {
            ($0.cell(of: 1) as? MangaPageCell)?.showsError(forPage: 2) == true
        }
        #expect(reader.visibleImages(of: 1).count == 1)

        reader.provider.fail(pages: [2], with: nil)
        reader.provider.hold([2])
        let cell = try #require(reader.cell(of: 1) as? MangaPageCell)
        try #require(cell.retryButton(forPage: 2)).sendActions(for: .touchUpInside)
        #expect(cell.isLoading(forPage: 2))
        #expect(reader.visibleImages(of: 1).count == 1)

        reader.release([2])
        try await reader.wait("page 2 loaded") { $0.display(of: 1) == .image }
        #expect(reader.visibleImages(of: 1).count == 2)
    }

    /// Only the drawing of a pair waits for its pages. The turn does not, nor does the pair turned to for
    /// those left behind.
    @Test(arguments: [ReadingDirection.ltr, .rtl])
    func turnsGoOnPastPairsThatAreStillLoading(direction: ReadingDirection) async throws {
        let later = Set(5..<20)
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 3,
            heldPages: later,
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            readingDirection: direction
        )
        try await reader.wait("the first pair loaded") { $0.display(of: 3) == .image }

        for page in [5, 7, 9, 11] {
            reader.step(.forward)
            #expect(reader.page == page)
            #expect(reader.cell(of: page) != nil)
        }

        reader.release([11, 12])
        try await reader.wait("the pair turned to loaded") { $0.display(of: 11) == .image }
        #expect(reader.page == 11)
        #expect(reader.visibleImages(of: 11).count == 2)
    }

    /// One pair ahead is all the page window reaches, and quick turns overtake it. The cache is the app's own
    /// by default, since the harness's has room for that window alone.
    @Test(arguments: [ReadingDirection.ltr, .rtl])
    func twoPairsAheadAreLoadedBeforeTheyAreTurnedTo(direction: ReadingDirection) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 3,
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            readingDirection: direction,
            cache: PagePrefetchCache(config: PageDecodeConfig(preferences: ReaderPreferences()))
        )
        try await reader.wait("pages 5 to 8 loaded") { reader in
            (5...8).allSatisfy { reader.cache.cachedPage(editionKey: "raw", pageIndex: $0) != nil }
        }
        #expect(reader.page == 3)
    }

    /// Asked for again, a page that failed may take its whole timeout to fail again.
    @Test(arguments: [ReadingDirection.ltr, .rtl], [1, 4])
    func pageWhosePartnerFailedIsShownAtOnceOnReturn(direction: ReadingDirection, stepsAway: Int) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 1,
            heldPages: [2],
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            readingDirection: direction
        )
        // The one failure is for the cell. The prefetch would use it up if it were first.
        try await reader.wait("page 1 loaded") {
            ($0.cell(of: 1) as? MangaPageCell)?.image(forPage: 1) != nil
        }
        try await Task.sleep(for: .milliseconds(50))
        reader.provider.failOnceThenHold([2], with: URLError(.timedOut))
        reader.release([2])
        try await reader.wait("page 2 failed beside page 1") {
            ($0.cell(of: 1) as? MangaPageCell)?.showsError(forPage: 2) == true && $0.visibleImages(of: 1).count == 1
        }

        for _ in 0..<stepsAway { reader.step(.forward) }
        try await reader.wait("the pair turned to loaded") { $0.display(of: $0.page) == .image }
        for _ in 0..<stepsAway { reader.step(.backward) }
        #expect(reader.page == 1)
        #expect((reader.cell(of: 1) as? MangaPageCell)?.isLoading(forPage: 2) == true)
        #expect(reader.visibleImages(of: 1).count == 1)
    }

    @Test(arguments: [ReadingDirection.ltr, .rtl])
    func editionSwitchedToShowsItsPageWhenTheOtherHalfFailed(direction: ReadingDirection) async throws {
        let pages = Array(repeating: Self.portrait, count: 20)
        let reader = try await Reader(
            pages: pages,
            otherEditionPages: pages,
            initialPage: 5,
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            readingDirection: direction
        )
        try await reader.wait("the first pair loaded") { $0.display(of: 5) == .image }
        reader.otherProvider.failOnceThenHold([6], with: URLError(.timedOut))

        reader.controller.switchEdition(to: "en")
        try await reader.wait("the edition changed") { $0.edition == "en" }
        #expect((reader.cell(of: 5) as? MangaPageCell)?.isLoading(forPage: 6) == true)
        #expect(reader.visibleImages(of: 5).count == 1)
    }

    /// Strips fill the memory, and a page loaded past the window would push out others, to be asked for again.
    @Test func besideStripsNothingPastTheWindowIsLoaded() async throws {
        let reader = try await Reader(
            pages: Array(repeating: CGSize(width: 400, height: 6000), count: 40),
            initialPage: 9,
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            cache: PagePrefetchCache(
                config: PageDecodeConfig(preferences: ReaderPreferences()),
                notificationCenter: NotificationCenter()
            )
        )
        func waitUntilNothingIsAskedFor() async throws {
            var asked: [Int]
            repeat {
                asked = reader.provider.requestLog
                try await Task.sleep(for: .milliseconds(150))
            } while reader.provider.requestLog != asked
        }
        try await reader.wait("the strips were held") { $0.cache.holdsStrips && $0.display(of: 9) == .image }
        try await waitUntilNothingIsAskedFor()

        // The window around page 11 ends at 14, and the second pair ahead is 15 and 16.
        reader.step(.forward)
        #expect(reader.page == 11)
        try await reader.wait("the window loaded") { $0.provider.requestedPages.contains(14) }
        try await waitUntilNothingIsAskedFor()
        #expect(reader.provider.requestedPages.isDisjoint(with: [15, 16]))
    }

    /// Its original proves no wider than the page shown, so it is no strip after all.
    @Test func aTallPageThatIsNoStripLeavesTheSecondPairAheadLoading() async throws {
        var sizes = Array(repeating: Self.portrait, count: 20)
        sizes[4] = CGSize(width: 22, height: PageServer.longEdge)
        let server = PageServer(sizes: sizes)
        let reader = try await Reader(
            pages: sizes,
            initialPage: 3,
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            cache: PagePrefetchCache(
                config: PageDecodeConfig(preferences: ReaderPreferences()),
                notificationCenter: NotificationCenter()
            ),
            server: server
        )
        try await reader.wait("the original was asked for") { _ in server.originalsRequested == [4] }
        try await reader.wait("nothing was held for it") { !$0.cache.holdsStrips }

        // The window around page 5 ends at 8, and the second pair ahead is 9 and 10.
        reader.step(.forward)
        #expect(reader.page == 5)
        try await reader.wait("the second pair ahead was asked for") { _ in
            Set(server.requests).isSuperset(of: ["9w", "10w"])
        }
    }

    /// The copy held for it can be the only one, since the cache beside it drops pages of its own choosing.
    @Test func aTallPageThatIsNoStripIsNotAskedForAgain() async throws {
        var sizes = Array(repeating: Self.portrait, count: 20)
        sizes[4] = CGSize(width: 22, height: PageServer.longEdge)
        let server = PageServer(sizes: sizes, heldOriginals: [4])
        let reader = try await Reader(
            pages: sizes,
            initialPage: 3,
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            cache: PagePrefetchCache(notificationCenter: NotificationCenter()),
            server: server
        )
        try await reader.wait("the tall page was held") { $0.cache.holdsStrips && $0.display(of: 3) == .image }
        reader.cache.dropPagesNotHeld()
        #expect(reader.cache.cachedPage(editionKey: "raw", pageIndex: 4) != nil)

        server.releaseOriginals([4])
        try await reader.wait("nothing was held for it") { !$0.cache.holdsStrips }
        #expect(reader.cache.cachedPage(editionKey: "raw", pageIndex: 4) != nil)
        for _ in 0..<2 {
            reader.step(.forward)
            reader.step(.backward)
        }
        #expect(server.requests.filter { $0 == "4w" }.count == 1)
    }

    // MARK: - The pages kept in view through a turn

    /// A reader on the first slot that has its pages, with every page after that slot held back.
    private func readerBeforeLatePages(
        mode: PageLayoutMode,
        direction: ReadingDirection = .rtl
    ) async throws -> (reader: Reader, first: [Int], later: [[Int]]) {
        let first = mode == .doubleSpread ? [3, 4] : [3]
        let later = mode == .doubleSpread ? [[5, 6], [7, 8], [9, 10]] : [[4], [5], [6]]
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 3,
            heldPages: Set((first.last! + 1)..<20),
            viewport: CGSize(width: 800, height: 600),
            layoutMode: mode,
            readingDirection: direction
        )
        try await reader.wait("the first pages loaded") { $0.display(of: 3) == .image }
        return (reader, first, later)
    }

    @Test(arguments: [PageLayoutMode.single, .doubleSpread], [ReadingDirection.ltr, .rtl])
    func pagesStayInViewUntilTheOnesTurnedToHaveLoaded(mode: PageLayoutMode, direction: ReadingDirection) async throws {
        let (reader, first, later) = try await readerBeforeLatePages(mode: mode, direction: direction)

        // The reader goes on at once, and as often as they like.
        for pages in later {
            reader.step(.forward)
            #expect(reader.page == pages[0])
            #expect(reader.controller.turnCover?.pages == first)
        }
        #expect(reader.savedPages == later.map { $0[0] })

        // Pages passed on the way do not take its place.
        reader.release(Set(later[0]))
        try await Task.sleep(for: .milliseconds(100))
        #expect(reader.controller.turnCover?.pages == first)

        reader.release(Set(later[2]))
        try await reader.wait("the pages turned to loaded") { $0.display(of: later[2][0]) == .image }
        #expect(reader.controller.turnCover == nil)
        #expect(reader.visibleImages(of: later[2][0]).count == later[2].count)
    }

    @Test(arguments: [PageLayoutMode.single, .doubleSpread])
    func nothingCoversPagesThatHaveLoaded(mode: PageLayoutMode) async throws {
        let (reader, first, later) = try await readerBeforeLatePages(mode: mode)
        reader.step(.forward)
        #expect(reader.controller.turnCover?.pages == first)
        reader.step(.backward)
        #expect(reader.controller.turnCover == nil)

        reader.release(Set(later[0]))
        try await reader.wait("the next pages were in the cache") { reader in
            later[0].allSatisfy { reader.cache.cachedPage(editionKey: "raw", pageIndex: $0) != nil }
        }
        reader.step(.forward)
        #expect(reader.controller.turnCover == nil)
        #expect(reader.visibleImages(of: later[0][0]).count == later[0].count)
    }

    @Test(arguments: [PageLayoutMode.single, .doubleSpread])
    func aFailedPageShowsItsErrorAndNotThePagesBefore(mode: PageLayoutMode) async throws {
        let (reader, _, later) = try await readerBeforeLatePages(mode: mode)
        reader.provider.fail(pages: Set(later[0]), with: URLError(.timedOut))
        reader.step(.forward)
        #expect(reader.controller.turnCover != nil)
        reader.release(Set(later[0]))
        try await reader.wait("the error was shown") { $0.display(of: later[0][0]) == .error }
        try await reader.wait("the cover was gone") { $0.controller.turnCover == nil }
    }

    /// Each of these moves or replaces the pages under the cover, which would then hide them.
    @Test func theCoverGoesWhenThePagesUnderItMove() async throws {
        let (reader, first, _) = try await readerBeforeLatePages(mode: .doubleSpread)
        let ways: [(String, (Reader) -> Void)] = [
            ("a swipe", {
                $0.controller.scrollViewWillBeginDragging($0.collectionView)
                $0.controller.scrollViewDidEndDragging($0.collectionView, willDecelerate: false)
            }),
            ("a turn that slides", { $0.controller.stepForward(animated: true) }),
            ("another size", { $0.resize(to: CGSize(width: 900, height: 600)) }),
            ("the strip", { $0.controller.setLayoutMode(.vertical) }),
            ("the reader closing", { $0.controller.cancelAllWork() }),
        ]
        for (name, way) in ways {
            reader.controller.setLayoutMode(.doubleSpread)
            reader.controller.jumpToPage(3)
            reader.collectionView.layoutIfNeeded()
            try await reader.wait("back on the first pair before \(name)") { $0.display(of: 3) == .image }
            #expect(reader.controller.turnCover == nil, "before \(name)")
            reader.step(.forward)
            #expect(reader.controller.turnCover?.pages == first, "before \(name)")
            way(reader)
            #expect(reader.controller.turnCover == nil, "after \(name)")
        }
    }

    /// A pair found to be two wide pages is laid out again while it loads.
    @Test func pagesStayInViewWhileThePairTurnedToIsSplit() async throws {
        var sizes = Array(repeating: Self.portrait, count: 20)
        sizes[6] = Self.landscape
        let reader = try await Reader(
            pages: sizes,
            initialPage: 3,
            heldPages: Set(5..<20),
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread
        )
        try await reader.wait("the first pair loaded") { $0.display(of: 3) == .image }
        reader.step(.forward)
        reader.release([6])
        try await reader.wait("the pair was split") { $0.controller.currentSnapshot.slots.contains(.single(5)) }
        #expect(reader.page == 5)
        #expect(reader.controller.turnCover?.pages == [3, 4])

        reader.release([5])
        try await reader.wait("page 5 loaded") { $0.display(of: 5) == .image }
        #expect(reader.controller.turnCover == nil)
    }

    /// A wide page found before it moves every pair after it on by one.
    @Test func pageInViewStaysWhenItGetsAnotherPartner() async throws {
        var sizes = Array(repeating: Self.portrait, count: 20)
        sizes[3] = Self.landscape
        let reader = try await Reader(
            pages: sizes,
            initialPage: 5,
            heldPages: [3, 4],
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread
        )
        try await reader.wait("the pair loaded") { $0.display(of: 5) == .image }
        reader.release([3])
        try await reader.wait("page 5 had another partner") {
            $0.controller.currentSnapshot.slots.contains(.pair(leading: 4, trailing: 5))
        }
        #expect(reader.controller.turnCover?.pages == [5, 6])

        reader.release([4])
        try await reader.wait("the new pair loaded") { $0.display(of: 5) == .image }
        #expect(reader.controller.turnCover == nil)
        #expect(reader.visibleImages(of: 5).count == 2)
    }

    @Test func pageBesideAFailedOneStaysInViewThroughATurn() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 3,
            heldPages: Set(5..<20),
            failedPages: [4: URLError(.timedOut)],
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread
        )
        try await reader.wait("page 3 was shown beside the error") {
            $0.display(of: 3) == .error && $0.visibleImages(of: 3).count == 1
        }
        reader.step(.forward)
        let cover = try #require(reader.controller.turnCover)
        #expect(cover.pages == [3, 4])

        // A tap on its Retry button would go to the pages below and turn them.
        func buttons(in view: UIView) -> [UIView] {
            view.subviews.filter { !$0.isHidden }.flatMap { ($0 is UIButton ? [$0] : []) + buttons(in: $0) }
        }
        #expect(buttons(in: cover).isEmpty)
    }

    /// The pair decoded before the switch is not the one shown after it, once a page of it turns out wide.
    @Test func outgoingEditionStaysInViewUntilTheNewPairHasLoaded() async throws {
        var other = Array(repeating: Self.portrait, count: 20)
        other[5] = Self.landscape
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            otherEditionPages: other,
            initialPage: 5,
            heldOtherPages: [7],
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            editionMapper: { _, page, _ in page + 1 }
        )
        try await reader.wait("the pair loaded") { $0.display(of: 5) == .image }
        reader.controller.switchEdition(to: "en")
        try await reader.wait("the edition changed") { $0.edition == "en" }
        #expect(reader.controller.currentSnapshot.slots.contains(.pair(leading: 6, trailing: 7)))
        #expect(reader.controller.turnCover?.pages == [5, 6])

        reader.otherProvider.release([7])
        try await reader.wait("the new pair loaded") { $0.display(of: 6) == .image }
        #expect(reader.controller.turnCover == nil)
    }

    /// The cache can cancel a load that the switch still waits for.
    @Test func aSwitchAsksAgainForAPartnerWhoseLoadWasCancelled() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            otherEditionPages: Array(repeating: Self.portrait, count: 20),
            initialPage: 5,
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread
        )
        try await reader.wait("the pair loaded") { $0.display(of: 5) == .image }
        reader.otherProvider.failOnceThenHold([6], with: URLError(.cancelled))
        reader.controller.switchEdition(to: "en")
        try await reader.wait("page 6 was asked for again") { reader in
            reader.otherProvider.requestLog.filter { $0 == 6 }.count == 2
        }
        #expect(reader.edition == "raw")

        reader.otherProvider.fail(pages: [6], with: nil)
        reader.otherProvider.release([6])
        try await reader.wait("the edition changed") { $0.edition == "en" }
        #expect(reader.visibleImages(of: 5).count == 2)
    }

    /// VoiceOver scrolls a page on without a drag.
    @Test func theCoverGoesWhenTheReaderScrollsToLoadedPagesWithoutADrag() async throws {
        let (reader, _, _) = try await readerBeforeLatePages(mode: .doubleSpread, direction: .ltr)
        reader.step(.forward)
        #expect(reader.controller.turnCover != nil)
        reader.collectionView.contentOffset.x -= 800
        reader.collectionView.layoutIfNeeded()
        reader.controller.scrollViewDidEndScrollingAnimation(reader.collectionView)
        #expect(reader.page == 3)
        try await reader.wait("the cover was gone") { $0.controller.turnCover == nil }
    }

    @Test func theCoverGoesWhenTheEditionMovedToIsNotAvailable() async throws {
        let pages = Array(repeating: Self.portrait, count: 20)
        let reader = try await Reader(
            pages: pages,
            otherEditionPages: pages,
            initialPage: 3,
            heldPages: Set(5..<20),
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            isOtherEditionAvailable: false
        )
        try await reader.wait("the first pair loaded") { $0.display(of: 3) == .image }
        reader.step(.forward)
        #expect(reader.controller.turnCover != nil)
        reader.controller.applyReconciledPosition(editionKey: "en", pageIndex: 3)
        #expect(reader.controller.turnCover == nil)
    }

    /// The prefetch loads it, and no cell hears of that.
    @Test func aPageThatFailedOnceAndLoadedSinceIsWaitedForAgain() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 30),
            initialPage: 5,
            failedPages: [6: URLError(.timedOut)],
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread
        )
        try await reader.wait("page 6 failed") { $0.display(of: 5) == .error }
        reader.provider.fail(pages: [6], with: nil)
        reader.step(.forward)
        try await reader.wait("the prefetch had loaded page 6") {
            $0.cache.cachedPage(editionKey: "raw", pageIndex: 6) != nil
        }
        reader.step(.backward)
        try await reader.wait("the pair was shown") { $0.display(of: 5) == .image }

        reader.controller.jumpToPage(21)
        reader.collectionView.layoutIfNeeded()
        try await reader.wait("the far pair loaded") { $0.display(of: 21) == .image }
        await reader.cache.clearAll()
        reader.provider.hold([6])
        reader.controller.jumpToPage(5)
        reader.collectionView.layoutIfNeeded()
        try await reader.wait("page 5 loaded") { ($0.cell(of: 5) as? MangaPageCell)?.image(forPage: 5) != nil }
        #expect(reader.visibleImages(of: 5).isEmpty)
    }

    /// A wide page found before the pair moves its cell, and its load is started again.
    @Test func aPageThatFailsAfterItsLoadWasRestartedIsNotWaitedForAgain() async throws {
        var sizes = Array(repeating: Self.portrait, count: 20)
        sizes[4] = Self.landscape
        let reader = try await Reader(
            pages: sizes,
            initialPage: 1,
            heldPages: [4, 6],
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            cache: PagePrefetchCache(config: PageDecodeConfig(preferences: ReaderPreferences()))
        )
        // Page 4 has to be on its way before the turn, since nothing is prefetched while page 6 is waited for.
        try await reader.wait("pages 4 and 6 were asked for, and 5 loaded") {
            $0.provider.requestedPages.isSuperset(of: [4, 6])
                && $0.cache.cachedPage(editionKey: "raw", pageIndex: 5) != nil
        }
        for _ in 0..<2 { reader.step(.forward) }
        #expect(reader.page == 5)
        reader.release([4])
        try await reader.wait("the wide page was found") { $0.controller.currentSnapshot.slots.contains(.single(4)) }
        try await Task.sleep(for: .milliseconds(50))
        reader.provider.failOnceThenHold([6], with: URLError(.timedOut))
        reader.release([6])
        try await reader.wait("page 6 failed") { $0.display(of: 5) == .error }

        reader.step(.forward)
        try await reader.wait("the next pair loaded") { $0.display(of: 7) == .image }
        reader.step(.backward)
        #expect(reader.visibleImages(of: 5).count == 1)
    }

    /// Touches go through the cover to the cell under it, where the reader cannot see what they do.
    @Test func aDoubleTapZoomsOnlyOnceTheCoverIsGone() async throws {
        let (reader, _, later) = try await readerBeforeLatePages(mode: .doubleSpread)
        reader.step(.forward)
        let cell = try #require(reader.cell(of: 5) as? MangaPageCell)
        let zoomView = try #require(reader.zoomView(of: 5))
        let pinch = try #require(zoomView.pinchGestureRecognizer)
        func doubleTap() {
            cell.perform(NSSelectorFromString("handleDoubleTap:"), with: cell.doubleTapRecognizer)
        }
        doubleTap()
        #expect(zoomView.zoomScale == 1)
        #expect(!pinch.isEnabled)

        reader.release(Set(later[0]))
        try await reader.wait("the new pair loaded") { $0.controller.turnCover == nil }
        #expect(pinch.isEnabled)
        doubleTap()
        #expect(zoomView.zoomScale > 1)
    }

    @Test func aFailedHalfShowsItsErrorOnlyOnceTheOtherHasLoaded() async throws {
        let (reader, _, _) = try await readerBeforeLatePages(mode: .doubleSpread, direction: .ltr)
        reader.provider.fail(pages: [5], with: URLError(.timedOut))
        reader.step(.forward)
        reader.release([5])
        try await reader.wait("page 5 failed") { ($0.cell(of: 5) as? MangaPageCell)?.showsError(forPage: 5) == true }
        // Its Retry button would take a tap meant to turn the page.
        #expect(reader.display(of: 5) == .spinner)
        #expect(reader.controller.turnCover != nil)

        reader.release([6])
        try await reader.wait("the error was shown") { $0.display(of: 5) == .error }
        #expect(reader.controller.turnCover == nil)
        #expect(reader.visibleImages(of: 5).count == 1)
    }

    /// As after a lost connection, when neither page is more likely to come than the other.
    @Test func pairWhosePagesBothFailedIsShownTogetherWhenItIsLoadedAgain() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 5,
            failedPages: [5: URLError(.timedOut), 6: URLError(.timedOut)],
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread
        )
        try await reader.wait("both pages failed") {
            guard let cell = $0.cell(of: 5) as? MangaPageCell else { return false }
            return cell.showsError(forPage: 5) && cell.showsError(forPage: 6)
        }
        reader.provider.hold([5, 6])
        reader.provider.fail(pages: [5, 6], with: nil)
        reader.step(.forward)
        try await reader.wait("the next pair loaded") { $0.display(of: 7) == .image }
        reader.step(.backward)
        reader.release([5])
        try await reader.wait("page 5 loaded") { ($0.cell(of: 5) as? MangaPageCell)?.image(forPage: 5) != nil }
        #expect(reader.visibleImages(of: 5).isEmpty)

        reader.release([6])
        try await reader.wait("page 6 loaded") { $0.display(of: 5) == .image }
        #expect(reader.visibleImages(of: 5).count == 2)
    }

    @Test func aPageWaitsOnlySoLongForAStalledPartner() async throws {
        let (reader, _, _) = try await readerBeforeLatePages(mode: .doubleSpread)
        reader.step(.forward)
        reader.release([5])
        try await reader.wait("page 5 loaded") { ($0.cell(of: 5) as? MangaPageCell)?.image(forPage: 5) != nil }
        #expect(reader.controller.turnCover != nil)
        #expect(reader.visibleImages(of: 5).isEmpty)

        try await reader.wait("page 5 was shown alone") { $0.visibleImages(of: 5).count == 1 }
        #expect(reader.controller.turnCover == nil)
        #expect((reader.cell(of: 5) as? MangaPageCell)?.isLoading(forPage: 6) == true)

        // Nor does it wait again each time the reader comes back to it.
        reader.step(.backward)
        reader.step(.forward)
        #expect(reader.page == 5)
        #expect(reader.visibleImages(of: 5).count == 1)
        #expect(reader.controller.turnCover == nil)
    }

    /// The cell of a pair one step away is kept, and that of one farther away is reused.
    @Test(arguments: [3, 15])
    func timeAwayFromAPairIsNotTimeWaited(awayPage: Int) async throws {
        let (reader, _, _) = try await readerBeforeLatePages(mode: .doubleSpread)
        reader.step(.forward)
        reader.release([5, 15, 16])
        try await reader.wait("page 5 loaded") { ($0.cell(of: 5) as? MangaPageCell)?.image(forPage: 5) != nil }

        reader.controller.jumpToPage(awayPage)
        reader.collectionView.layoutIfNeeded()
        try await reader.wait("the pages jumped to were shown") { $0.display(of: awayPage) == .image }
        try await Task.sleep(for: MangaPageCell.longestWaitForPartner + .milliseconds(300))

        reader.controller.jumpToPage(5)
        reader.collectionView.layoutIfNeeded()
        #expect((reader.cell(of: 5) as? MangaPageCell)?.image(forPage: 5) != nil)
        #expect(reader.visibleImages(of: 5).isEmpty)
        #expect(reader.controller.turnCover != nil)
    }

    /// The collection view can fill a cell well before the reader gets to it.
    @Test func aPageWaitsForItsPartnerOnlyInView() async throws {
        let cell = MangaPageCell(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        var latePages: [Int]?
        cell.onStopWaitingForPartner = { latePages = $0 }
        let image = UIGraphicsImageRenderer(size: Self.portrait).image { _ in }
        cell.configure(slot: .pair(leading: 5, trailing: 6), readingDirection: .ltr, leadingImage: image, trailingImage: nil)
        try await Task.sleep(for: MangaPageCell.longestWaitForPartner + .milliseconds(300))
        #expect(latePages == nil)
        #expect(!cell.showsSomething)

        cell.isInView = true
        try await waitUntil("page 5 was shown alone") { cell.showsSomething }
        #expect(latePages == [6])
    }

    /// UIKit can report that a cell left once it is in view again for another slot.
    @Test func aLateReportThatACellLeftDoesNotEndItsWait() async throws {
        let (reader, _, _) = try await readerBeforeLatePages(mode: .doubleSpread)
        reader.step(.forward)
        reader.release([5])
        try await reader.wait("page 5 loaded") { ($0.cell(of: 5) as? MangaPageCell)?.image(forPage: 5) != nil }
        let cell = try #require(reader.cell(of: 5) as? MangaPageCell)
        reader.controller.collectionView(
            reader.collectionView,
            didEndDisplaying: cell,
            forItemAt: IndexPath(item: 0, section: 0)
        )

        try await reader.wait("page 5 was shown alone") { $0.visibleImages(of: 5).count == 1 }
    }

    /// What UIKit can report of the cell while the app is in the background.
    enum BackgroundReport: CaseIterable {
        case nothing
        case displayedAgain
        case goneThoughInView
    }

    /// A suspended app loads nothing, and time passes all the same.
    @Test(arguments: BackgroundReport.allCases)
    func timeInTheBackgroundIsNotTimeWaited(report: BackgroundReport) async throws {
        let center = NotificationCenter()
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 3,
            heldPages: [6],
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .doubleSpread,
            notificationCenter: center
        )
        try await reader.wait("the first pair loaded") { $0.display(of: 3) == .image }
        reader.step(.forward)
        try await reader.wait("page 5 loaded") { ($0.cell(of: 5) as? MangaPageCell)?.image(forPage: 5) != nil }

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        switch report {
        case .nothing:
            break
        case .displayedAgain:
            reader.step(.backward)
            reader.step(.forward)
        case .goneThoughInView:
            let cell = try #require(reader.cell(of: 5))
            reader.controller.collectionView(
                reader.collectionView,
                didEndDisplaying: cell,
                forItemAt: IndexPath(item: 0, section: 0)
            )
        }
        try await Task.sleep(for: MangaPageCell.longestWaitForPartner + .milliseconds(300))
        #expect(reader.visibleImages(of: 5).isEmpty)

        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(reader.visibleImages(of: 5).isEmpty)
        try await reader.wait("page 5 was shown alone") { $0.visibleImages(of: 5).count == 1 }
    }

    @Test func anErrorWaitsOnlySoLongForAStalledPartner() async throws {
        let (reader, _, _) = try await readerBeforeLatePages(mode: .doubleSpread)
        reader.provider.fail(pages: [5], with: URLError(.timedOut))
        reader.step(.forward)
        reader.release([5])
        try await reader.wait("page 5 failed") { ($0.cell(of: 5) as? MangaPageCell)?.showsError(forPage: 5) == true }
        #expect(reader.controller.turnCover != nil)

        try await reader.wait("the error was shown") { $0.display(of: 5) == .error }
        #expect(reader.controller.turnCover == nil)
    }

    @Test func theStripsPageStaysInViewWhenItBecomesHalfOfAPair() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 5,
            heldPages: [6],
            viewport: CGSize(width: 800, height: 600),
            layoutMode: .vertical
        )
        try await reader.wait("page 5 loaded") { $0.display(of: 5) == .image }
        reader.controller.setLayoutMode(.doubleSpread)
        #expect(reader.controller.turnCover?.pages == [5])

        reader.release([6])
        try await reader.wait("the pair loaded") { $0.display(of: 5) == .image }
        #expect(reader.controller.turnCover == nil)
        #expect(reader.visibleImages(of: 5).count == 2)
    }

    @Test func pagesStayInViewThroughAJumpMadeInTheMiddleOfASlide() async throws {
        let (reader, first, _) = try await readerBeforeLatePages(mode: .doubleSpread, direction: .ltr)
        reader.collectionView.contentOffset.x += 800 * 0.4
        reader.collectionView.layoutIfNeeded()
        reader.controller.jumpToPage(9)
        #expect(reader.page == 9)
        #expect(reader.controller.turnCover?.pages == first)
    }
}
#endif
