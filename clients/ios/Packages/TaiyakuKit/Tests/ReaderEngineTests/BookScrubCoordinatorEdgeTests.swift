import CoreModels
import Testing
@testable import ReaderEngine

@Suite(.timeLimit(.minutes(1)))
struct BookScrubCoordinatorEdgeTests {
    /// A coordinator that holds back a preview at 0.4 of chapter 2, as the one before it is 10 ms old.
    private func holdingBack() -> BookScrubCoordinator {
        var coordinator = BookScrubCoordinator(sameChapterPreviewInterval: 0.04)
        for (progress, now) in [(0.2, 10.0), (0.4, 10.01)] {
            _ = coordinator.preview(
                target: BookScrubTarget(chapterIndex: 2, chapterProgress: progress),
                currentChapterIndex: 2,
                isChapterReady: true,
                now: now
            )
        }
        return coordinator
    }

    @Test func aPreviewHeldBackWaitsForAChapterThatIsLoadingAgain() {
        var coordinator = holdingBack()
        #expect(coordinator.flushThrottledPreview(currentChapterIndex: 2, isChapterReady: false, now: 10.05)
            == .deferUntilReady)
        #expect(coordinator.chapterDidBecomeReady(loadedChapterIndex: 2)
            == .jumpInCurrentChapter(progress: 0.4, emitProgress: false))
        #expect(!coordinator.hasPendingTarget)
    }

    @Test func aPreviewHeldBackLoadsItsChapterWhenAnotherIsOnScreen() {
        var coordinator = holdingBack()
        #expect(coordinator.flushThrottledPreview(currentChapterIndex: 3, isChapterReady: true, now: 10.05)
            == .loadChapter(index: 2, progress: 0.4, emitProgressOnReady: false))
        // The chapter just loaded shows its first preview at once.
        #expect(coordinator.preview(
            target: BookScrubTarget(chapterIndex: 2, chapterProgress: 0.6),
            currentChapterIndex: 2,
            isChapterReady: true,
            now: 10.02
        ) == .jumpInCurrentChapter(progress: 0.6, emitProgress: false))
    }

    private func emits(
        _ gate: inout BookProgressReportGate,
        _ layout: BookLayoutMode,
        progress: Double = 0.5,
        page: Int = 4
    ) -> Bool {
        gate.shouldEmit(
            editionKey: "en",
            chapterIndex: 1,
            chapterProgress: progress,
            isCompleted: false,
            layoutMode: layout,
            pageInChapter: page
        )
    }

    @Test func aPlaceIsReportedAgainOnlyAfterAReset() {
        var gate = BookProgressReportGate()
        #expect(emits(&gate, .paged))
        #expect(!emits(&gate, .paged))
        gate.reset()
        #expect(emits(&gate, .paged))
    }

    @Test func goingFromScrollToPagesAtTheSamePlaceReportsNothing() {
        var gate = BookProgressReportGate()
        #expect(emits(&gate, .scroll))
        #expect(!emits(&gate, .paged))
        #expect(emits(&gate, .paged, progress: 0.6, page: 5))
    }

    private func metrics(_ width: Double) -> BookViewportMetrics {
        BookViewportMetrics(width: width, height: 800)
    }

    @Test func aResizeCalledOffLaysNothingOut() {
        var state = BookResizeDebounceState()
        state.recordApplied(metrics(1000))
        #expect(state.noteLayoutMetrics(metrics(700)).shouldScheduleDebounce)
        state.cancelPending()
        #expect(state.consumePendingFlush() == nil)
        #expect(state.lastAppliedMetrics == metrics(1000))
    }

    @Test func aSizeLaidOutByOtherMeansIsNotLaidOutTwice() {
        var state = BookResizeDebounceState()
        state.recordApplied(metrics(1000))
        #expect(state.noteLayoutMetrics(metrics(700)).shouldScheduleDebounce)
        state.recordApplied(metrics(700))
        // The resize is over, so a step this small does not go on with it.
        #expect(!state.noteLayoutMetrics(metrics(700.5)).shouldScheduleDebounce)
        #expect(state.consumePendingFlush() == nil)
    }
}
