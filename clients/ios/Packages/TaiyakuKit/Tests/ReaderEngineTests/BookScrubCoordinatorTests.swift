import CoreModels
import Foundation
import Testing
@testable import ReaderEngine

struct BookScrubCoordinatorTests {
    @Test func testPreviewWithinReadyChapterJumpsImmediatelyWithoutEmittingProgress() {
        var coordinator = BookScrubCoordinator()

        let action = coordinator.preview(
            target: BookScrubTarget(chapterIndex: 2, chapterProgress: 0.45),
            currentChapterIndex: 2,
            isChapterReady: true
        )

        #expect(action == .jumpInCurrentChapter(progress: 0.45, emitProgress: false))
        #expect(coordinator.hasPendingTarget == false)
    }

    @Test func testPreviewIntoDifferentReadyChapterLoadsWithoutEmittingProgress() {
        var coordinator = BookScrubCoordinator()

        let action = coordinator.preview(
            target: BookScrubTarget(chapterIndex: 5, chapterProgress: 0.25),
            currentChapterIndex: 2,
            isChapterReady: true
        )

        #expect(action == .loadChapter(index: 5, progress: 0.25, emitProgressOnReady: false))
        #expect(coordinator.hasPendingTarget == false)
    }

    @Test func testPreviewWhileLoadingCoalescesRapidCrossChapterUpdatesToLatestTarget() {
        var coordinator = BookScrubCoordinator()

        let first = coordinator.preview(
            target: BookScrubTarget(chapterIndex: 3, chapterProgress: 0.1),
            currentChapterIndex: 2,
            isChapterReady: true
        )
        #expect(first == .loadChapter(index: 3, progress: 0.1, emitProgressOnReady: false))

        // While chapter 3 is still loading, rapid drags across chapters 4, 5, and 6
        // defer instead of cancelling chapter 3 and retain only the newest destination.
        #expect(
            coordinator.preview(
                target: BookScrubTarget(chapterIndex: 4, chapterProgress: 0.2),
                currentChapterIndex: 3,
                isChapterReady: false
            ) == .deferUntilReady
        )
        #expect(
            coordinator.preview(
                target: BookScrubTarget(chapterIndex: 5, chapterProgress: 0.8),
                currentChapterIndex: 3,
                isChapterReady: false
            ) == .deferUntilReady
        )
        #expect(
            coordinator.preview(
                target: BookScrubTarget(chapterIndex: 6, chapterProgress: 0.35),
                currentChapterIndex: 3,
                isChapterReady: false
            ) == .deferUntilReady
        )
        #expect(coordinator.hasPendingTarget == true)

        // Pre-ready same-chapter check ignores a pending target for another chapter.
        #expect(coordinator.consumePreReadySameChapterUpdate(forLoadedChapter: 3) == nil)
        #expect(coordinator.hasPendingTarget == true)

        // Once chapter 3 paints and becomes ready, coordinator loads chapter 6 directly.
        let followUp = coordinator.chapterDidBecomeReady(loadedChapterIndex: 3)
        #expect(followUp == .loadChapter(index: 6, progress: 0.35, emitProgressOnReady: false))
        #expect(coordinator.hasPendingTarget == false)
    }

    @Test func testPreviewWithinLoadingChapterConsumesLatestProgressBeforeReady() {
        var coordinator = BookScrubCoordinator()

        #expect(
            coordinator.preview(
                target: BookScrubTarget(chapterIndex: 4, chapterProgress: 0.72),
                currentChapterIndex: 4,
                isChapterReady: false
            ) == .deferUntilReady
        )

        let preReady = coordinator.consumePreReadySameChapterUpdate(forLoadedChapter: 4)
        #expect(preReady?.progress == 0.72)
        #expect(preReady?.shouldCommit == false)
        #expect(coordinator.hasPendingTarget == false)
        #expect(coordinator.chapterDidBecomeReady(loadedChapterIndex: 4) == nil)
    }

    @Test func testPreviewWithinLoadingChapterAfterPreReadyAppliesOnBecomeReady() {
        var coordinator = BookScrubCoordinator()

        #expect(
            coordinator.preview(
                target: BookScrubTarget(chapterIndex: 4, chapterProgress: 0.6),
                currentChapterIndex: 4,
                isChapterReady: false
            ) == .deferUntilReady
        )

        let followUp = coordinator.chapterDidBecomeReady(loadedChapterIndex: 4)
        #expect(followUp == .jumpInCurrentChapter(progress: 0.6, emitProgress: false))
        #expect(coordinator.hasPendingTarget == false)
    }

    @Test func testCommitWithinReadyChapterJumpsAndEmitsProgress() {
        var coordinator = BookScrubCoordinator()

        let action = coordinator.commit(
            target: BookScrubTarget(chapterIndex: 2, chapterProgress: 0.9),
            currentChapterIndex: 2,
            isChapterReady: true
        )

        #expect(action == .jumpInCurrentChapter(progress: 0.9, emitProgress: true))
        #expect(coordinator.hasPendingTarget == false)
    }

    @Test func testCommitIntoDifferentChapterWhileLoadingLoadsImmediatelyWithProgress() {
        var coordinator = BookScrubCoordinator()

        // Queue an earlier preview target while chapter 3 is loading.
        #expect(
            coordinator.preview(
                target: BookScrubTarget(chapterIndex: 5, chapterProgress: 0.2),
                currentChapterIndex: 3,
                isChapterReady: false
            ) == .deferUntilReady
        )

        // Finger release on chapter 8 should supersede the in-flight preview immediately.
        let action = coordinator.commit(
            target: BookScrubTarget(chapterIndex: 8, chapterProgress: 0.55),
            currentChapterIndex: 3,
            isChapterReady: false
        )

        #expect(action == .loadChapter(index: 8, progress: 0.55, emitProgressOnReady: true))
        #expect(coordinator.hasPendingTarget == false)
    }

    @Test func testCommitWithinSameChapterWhileLoadingEmitsProgressWhenReady() {
        var coordinator = BookScrubCoordinator()

        // Finger released inside the chapter currently being loaded.
        let commitAction = coordinator.commit(
            target: BookScrubTarget(chapterIndex: 4, chapterProgress: 0.85),
            currentChapterIndex: 4,
            isChapterReady: false
        )
        #expect(commitAction == .deferUntilReady)

        // Pre-ready path surfaces both the final progress and commit intent.
        let preReady = coordinator.consumePreReadySameChapterUpdate(forLoadedChapter: 4)
        #expect(preReady?.progress == 0.85)
        #expect(preReady?.shouldCommit == true)
        #expect(coordinator.hasPendingTarget == false)

        // If release happened after ready started scrollToProgress, becomeReady also commits.
        #expect(
            coordinator.commit(
                target: BookScrubTarget(chapterIndex: 4, chapterProgress: 0.91),
                currentChapterIndex: 4,
                isChapterReady: false
            ) == .deferUntilReady
        )
        let followUp = coordinator.chapterDidBecomeReady(loadedChapterIndex: 4)
        #expect(followUp == .jumpInCurrentChapter(progress: 0.91, emitProgress: true))
    }

    @Test func testResetDiscardsQueuedPreviewTarget() {
        var coordinator = BookScrubCoordinator()
        _ = coordinator.preview(
            target: BookScrubTarget(chapterIndex: 7, chapterProgress: 0.4),
            currentChapterIndex: 3,
            isChapterReady: false
        )
        #expect(coordinator.hasPendingTarget == true)

        coordinator.reset()

        #expect(coordinator.hasPendingTarget == false)
        #expect(coordinator.chapterDidBecomeReady(loadedChapterIndex: 3) == nil)
    }

    @Test func testTargetClampsNonFiniteAndOutOfRangeValues() {
        #expect(BookScrubTarget(chapterIndex: -3, chapterProgress: .nan) == BookScrubTarget(chapterIndex: 0, chapterProgress: 0.0))
        #expect(BookScrubTarget(chapterIndex: 2, chapterProgress: .infinity) == BookScrubTarget(chapterIndex: 2, chapterProgress: 0.0))
        #expect(BookScrubTarget(chapterIndex: 2, chapterProgress: -0.5) == BookScrubTarget(chapterIndex: 2, chapterProgress: 0.0))
        #expect(BookScrubTarget(chapterIndex: 2, chapterProgress: 1.5) == BookScrubTarget(chapterIndex: 2, chapterProgress: 1.0))
    }

    @Test func testScrollOffsetCalculatorForHorizontalAndVerticalScrollModes() {
        // Horizontal writing mode scrolls vertically top-to-bottom.
        let hStart = BookScrubCoordinator.scrollOffset(
            forProgress: 0.0,
            viewportWidth: 390,
            viewportHeight: 800,
            contentWidth: 390,
            contentHeight: 2800,
            isVertical: false
        )
        #expect(hStart.x == 0)
        #expect(hStart.y == 0)

        let hMid = BookScrubCoordinator.scrollOffset(
            forProgress: 0.5,
            viewportWidth: 390,
            viewportHeight: 800,
            contentWidth: 390,
            contentHeight: 2800,
            isVertical: false
        )
        #expect(hMid.x == 0)
        #expect(hMid.y == 1000)

        // Vertical Japanese writing mode scrolls horizontally right-to-left (start = maxOffsetX, end = 0).
        let vStart = BookScrubCoordinator.scrollOffset(
            forProgress: 0.0,
            viewportWidth: 390,
            viewportHeight: 800,
            contentWidth: 2390,
            contentHeight: 800,
            isVertical: true
        )
        #expect(vStart.x == 2000)
        #expect(vStart.y == 0)

        let vQuarter = BookScrubCoordinator.scrollOffset(
            forProgress: 0.25,
            viewportWidth: 390,
            viewportHeight: 800,
            contentWidth: 2390,
            contentHeight: 800,
            isVertical: true
        )
        #expect(vQuarter.x == 1500)
        #expect(vQuarter.y == 0)

        let vEnd = BookScrubCoordinator.scrollOffset(
            forProgress: 1.0,
            viewportWidth: 390,
            viewportHeight: 800,
            contentWidth: 2390,
            contentHeight: 800,
            isVertical: true
        )
        #expect(vEnd.x == 0)
        #expect(vEnd.y == 0)

        // Short chapter that fits inside viewport stays at origin.
        let shortChapter = BookScrubCoordinator.scrollOffset(
            forProgress: 0.8,
            viewportWidth: 390,
            viewportHeight: 800,
            contentWidth: 390,
            contentHeight: 600,
            isVertical: false
        )
        #expect(shortChapter.x == 0)
        #expect(shortChapter.y == 0)
    }

    @Test func testProgressDisplayResolverHoldsCommittedScrubTargetUntilSnapshotUpdates() {
        // Live drag uses liveScrubProgress.
        #expect(
            BookProgressDisplayResolver.displayedBookProgress(
                isScrubbing: true,
                liveScrubProgress: 0.62,
                pendingCommitProgress: nil,
                snapshotBookProgress: 0.20
            ) == 0.62
        )

        // Right after finger release while destination chapter is loading, hold pendingCommitProgress
        // instead of flickering back to the previous chapter's snapshotBookProgress.
        #expect(
            BookProgressDisplayResolver.displayedBookProgress(
                isScrubbing: false,
                liveScrubProgress: 0.62,
                pendingCommitProgress: 0.62,
                snapshotBookProgress: 0.20
            ) == 0.62
        )

        // Once destination snapshot arrives and clears pendingCommitProgress, use snapshotBookProgress.
        #expect(
            BookProgressDisplayResolver.displayedBookProgress(
                isScrubbing: false,
                liveScrubProgress: 0.62,
                pendingCommitProgress: nil,
                snapshotBookProgress: 0.63
            ) == 0.63
        )
    }

    @Test func testProgressDisplayResolverFormatsReadoutWithoutStaleCrossChapterPageNumbers() {
        // Same chapter in paged mode shows Page X of Y • Z%.
        let sameChapter = BookProgressDisplayResolver.scrubPositionReadout(
            isPaged: true,
            isScrubbingOrPending: true,
            displayedBookProgress: 0.42,
            displayedChapterIndex: 3,
            snapshotChapterIndex: 3,
            pageInChapter: 4,
            pagesInChapter: 12
        )
        #expect(sameChapter == "Page 5 of 12 • 42%")

        // While scrubbing or holding a pending commit for another chapter, omit stale page numbers.
        let otherChapter = BookProgressDisplayResolver.scrubPositionReadout(
            isPaged: true,
            isScrubbingOrPending: true,
            displayedBookProgress: 0.78,
            displayedChapterIndex: 7,
            snapshotChapterIndex: 3,
            pageInChapter: 4,
            pagesInChapter: 12
        )
        #expect(otherChapter == "78%")

        // Settled single-page chapter shows percentage cleanly.
        let singlePage = BookProgressDisplayResolver.scrubPositionReadout(
            isPaged: true,
            isScrubbingOrPending: false,
            displayedBookProgress: 0.05,
            displayedChapterIndex: 0,
            snapshotChapterIndex: 0,
            pageInChapter: 0,
            pagesInChapter: 1
        )
        #expect(singlePage == "5%")
    }

    @Test func testPageIndexForProgressMatchesWhereAJumpLands() {
        #expect(BookScrubCoordinator.pageIndex(forProgress: 0.0, pagesInChapter: 12) == 0)
        #expect(BookScrubCoordinator.pageIndex(forProgress: 0.46, pagesInChapter: 12) == 5)
        #expect(BookScrubCoordinator.pageIndex(forProgress: 1.0, pagesInChapter: 12) == 11)
        #expect(BookScrubCoordinator.pageIndex(forProgress: .nan, pagesInChapter: 12) == 0)
        #expect(BookScrubCoordinator.pageIndex(forProgress: 0.9, pagesInChapter: 1) == 0)
    }

    @Test func testScrolledPositionIsInViewOnlyWithinTheCurrentScreen() {
        func isInView(_ progress: Double) -> Bool {
            BookScrubCoordinator.isInView(
                progress: progress,
                currentProgress: 0.5,
                scrollableLength: 8_000,
                viewportLength: 800
            )
        }
        #expect(isInView(0.5))
        #expect(isInView(0.59))
        #expect(!isInView(0.61))
        #expect(!isInView(0.49))
    }

    @Test func testServerPositionOfferNamesPageOrShareRead() {
        let comic = ReadingProgress(volumeID: "v", editionKey: "raw", pageIndex: 149, totalPages: 200)
        #expect(ServerPositionOffer.title(for: comic) == "Continue from page 150")

        let book = ReadingProgress(
            volumeID: "v",
            editionKey: "novel",
            pageIndex: 150,
            totalPages: 200,
            bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 150.0 / 199.0)
        )
        #expect(ServerPositionOffer.title(for: book) == "Continue from 75%")
    }

    @Test func testServerPositionOfferSaysWhenTheVolumeIsFinished() {
        let locator = BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 1)
        for bookLocator in [nil, locator] {
            let finished = ReadingProgress(
                volumeID: "v",
                editionKey: "raw",
                pageIndex: 199,
                totalPages: 200,
                isCompleted: true,
                bookLocator: bookLocator
            )
            #expect(ServerPositionOffer.title(for: finished) == "Finished on another device. Go to the last page")
        }
    }

    @Test func testProgressReportGateEmitsEveryPagedTurnInOver200PageChapter() {
        var gate = BookProgressReportGate()
        let totalPages = 250
        let lastIndex = totalPages - 1

        func emitPaged(_ page: Int) -> Bool {
            let progress = Double(page) / Double(lastIndex)
            return gate.shouldEmit(
                editionKey: "epub",
                chapterIndex: 0,
                chapterProgress: progress,
                isCompleted: page == lastIndex,
                layoutMode: .paged,
                pageInChapter: page
            )
        }

        // Delta per turn is 1/249 (~0.004016 < 0.005); every single-page turn must still emit.
        #expect(emitPaged(0) == true)
        #expect(emitPaged(0) == false)
        #expect(emitPaged(1) == true)
        #expect(emitPaged(246) == true)
        #expect(emitPaged(247) == true)
        #expect(emitPaged(248) == true)
        #expect(emitPaged(249) == true)
        #expect(emitPaged(249) == false)
        #expect(emitPaged(248) == true)

        // Scroll mode continues to suppress sub-0.005 jitter within the same chapter.
        var scrollGate = BookProgressReportGate()
        #expect(
            scrollGate.shouldEmit(
                editionKey: "epub",
                chapterIndex: 0,
                chapterProgress: 0.500,
                isCompleted: false,
                layoutMode: .scroll,
                pageInChapter: 0
            ) == true
        )
        #expect(
            scrollGate.shouldEmit(
                editionKey: "epub",
                chapterIndex: 0,
                chapterProgress: 0.503,
                isCompleted: false,
                layoutMode: .scroll,
                pageInChapter: 0
            ) == false
        )
        #expect(
            scrollGate.shouldEmit(
                editionKey: "epub",
                chapterIndex: 0,
                chapterProgress: 0.506,
                isCompleted: false,
                layoutMode: .scroll,
                pageInChapter: 0
            ) == true
        )
    }

    @Test func testSameChapterPreviewThrottlesRapidUpdatesAndFlushesOnCommit() {
        var coordinator = BookScrubCoordinator(sameChapterPreviewInterval: 0.04)

        // First preview in current chapter runs immediately.
        let first = coordinator.preview(
            target: BookScrubTarget(chapterIndex: 0, chapterProgress: 0.10),
            currentChapterIndex: 0,
            isChapterReady: true,
            now: 10.00
        )
        #expect(first == .jumpInCurrentChapter(progress: 0.10, emitProgress: false))
        #expect(coordinator.hasPendingTarget == false)

        // Rapid ticks inside the throttle window coalesce without firing intermediate jumps.
        let second = coordinator.preview(
            target: BookScrubTarget(chapterIndex: 0, chapterProgress: 0.25),
            currentChapterIndex: 0,
            isChapterReady: true,
            now: 10.01
        )
        if case let .throttleSameChapter(delay) = second {
            #expect(abs(delay - 0.03) < 1e-9)
        } else {
            Issue.record("Expected throttled action, got \(second)")
        }

        let third = coordinator.preview(
            target: BookScrubTarget(chapterIndex: 0, chapterProgress: 0.48),
            currentChapterIndex: 0,
            isChapterReady: true,
            now: 10.02
        )
        if case let .throttleSameChapter(delay) = third {
            #expect(abs(delay - 0.02) < 1e-9)
        } else {
            Issue.record("Expected throttled action, got \(third)")
        }
        #expect(coordinator.hasPendingTarget == true)

        // Flushing emits only the newest coalesced target.
        let flushed = coordinator.flushThrottledPreview(
            currentChapterIndex: 0,
            isChapterReady: true,
            now: 10.04
        )
        #expect(flushed == .jumpInCurrentChapter(progress: 0.48, emitProgress: false))
        #expect(coordinator.hasPendingTarget == false)

        // Queue another throttled preview, then release (commit) immediately.
        let queuedBeforeRelease = coordinator.preview(
            target: BookScrubTarget(chapterIndex: 0, chapterProgress: 0.60),
            currentChapterIndex: 0,
            isChapterReady: true,
            now: 10.05
        )
        if case .throttleSameChapter = queuedBeforeRelease {
            // Expected
        } else {
            Issue.record("Expected throttled action, got \(queuedBeforeRelease)")
        }

        let committed = coordinator.commit(
            target: BookScrubTarget(chapterIndex: 0, chapterProgress: 0.62),
            currentChapterIndex: 0,
            isChapterReady: true
        )
        #expect(committed == .jumpInCurrentChapter(progress: 0.62, emitProgress: true))
        #expect(coordinator.hasPendingTarget == false)
        #expect(coordinator.flushThrottledPreview(currentChapterIndex: 0, isChapterReady: true, now: 10.10) == nil)
    }

    @Test func testResizeDebounceStateCapturesPlaceOnceAndCoalescesRapidResizeFrames() {
        var state = BookResizeDebounceState()
        let initial = BookViewportMetrics(width: 400, height: 600)
        state.recordApplied(initial)

        // Frame 1 of resize sequence captures place and schedules debounce.
        let d1 = state.noteLayoutMetrics(BookViewportMetrics(width: 440, height: 600))
        #expect(d1.shouldCapturePlace == true)
        #expect(d1.shouldScheduleDebounce == true)

        // Subsequent frames keep the place captured on frame 1 and reschedule debounce.
        let d2 = state.noteLayoutMetrics(BookViewportMetrics(width: 500, height: 600))
        #expect(d2.shouldCapturePlace == false)
        #expect(d2.shouldScheduleDebounce == true)

        let d3 = state.noteLayoutMetrics(BookViewportMetrics(width: 600, height: 400))
        #expect(d3.shouldCapturePlace == false)
        #expect(d3.shouldScheduleDebounce == true)

        // Duplicate layout pass at the same pending size does not reschedule.
        let d4 = state.noteLayoutMetrics(BookViewportMetrics(width: 600, height: 400))
        #expect(d4.shouldCapturePlace == false)
        #expect(d4.shouldScheduleDebounce == false)

        // Flushing emits only the final settled metrics once.
        let flushed = state.consumePendingFlush()
        #expect(flushed == BookViewportMetrics(width: 600, height: 400))
        #expect(state.consumePendingFlush() == nil)

        // Resizing away and back to the last applied size before flush produces no style update.
        _ = state.noteLayoutMetrics(BookViewportMetrics(width: 520, height: 400))
        _ = state.noteLayoutMetrics(BookViewportMetrics(width: 600, height: 400))
        #expect(state.consumePendingFlush() == nil)
    }

    @Test("A resize that ends on a small step is flushed at the size it ends at", arguments: [1031.0, 1030.5])
    func resizeEndsOnASmallStep(_ last: Double) {
        var state = BookResizeDebounceState()
        state.recordApplied(BookViewportMetrics(width: 1024, height: 600))
        _ = state.noteLayoutMetrics(BookViewportMetrics(width: 1030, height: 600))

        let end = state.noteLayoutMetrics(BookViewportMetrics(width: last, height: 600))
        #expect(end.shouldCapturePlace == false)
        // A resize that goes on in small steps is still one resize.
        #expect(end.shouldScheduleDebounce == true)
        #expect(state.consumePendingFlush() == BookViewportMetrics(width: last, height: 600))
    }

    @Test("A resize that comes back to within a point is flushed only where the width has to be exact")
    func resizeComesBackToWithinAPoint() {
        for (needsExactWidth, last, isFlushed) in [
            (false, 1025.0, false), (true, 1025.0, true), (true, 1024.0, false),
        ] {
            var state = BookResizeDebounceState()
            state.recordApplied(BookViewportMetrics(width: 1024, height: 600))
            for width in [1027, last] {
                _ = state.noteLayoutMetrics(BookViewportMetrics(width: width, height: 600), needsExactWidth: needsExactWidth)
            }
            let expected = isFlushed ? BookViewportMetrics(width: last, height: 600) : nil
            #expect(state.consumePendingFlush() == expected, "exact \(needsExactWidth), back to \(last)")
        }
    }

    @Test("A small change of size starts no resize")
    func smallChangeStartsNoResize() {
        var state = BookResizeDebounceState()
        state.recordApplied(BookViewportMetrics(width: 1024, height: 600))
        let change = state.noteLayoutMetrics(BookViewportMetrics(width: 1025, height: 600))
        #expect(change.shouldCapturePlace == false)
        #expect(change.shouldScheduleDebounce == false)
        #expect(state.consumePendingFlush() == nil)
    }
}
