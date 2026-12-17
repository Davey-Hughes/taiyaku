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
}
