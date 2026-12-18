import Testing
@testable import ReaderEngine

struct ReaderTurnClockTests {
    @Test func scrollKeepsTheStartOfItsDrag() {
        var clock = ReaderTurnClock()
        clock.begin(at: 100, now: 100.1)
        // The finger rests on the page, moves on, and lifts. The page goes on alone.
        clock.scroll(now: 102, isDriven: true)
        clock.scroll(now: 102.02, isDriven: true)
        clock.scroll(now: 102.04, isDriven: false)
        #expect(clock.began == 100)

        clock.begin(at: 103, now: 103.1)
        #expect(clock.began == 103)
    }

    @Test func stepKeepsItsStartWhileThePageMoves() {
        var clock = ReaderTurnClock()
        clock.begin(at: 100, now: 100.3)
        clock.scroll(now: 100.35, isDriven: false)
        clock.scroll(now: 100.8, isDriven: false)
        #expect(clock.began == 100)
    }

    @Test func heldKeyIsOnePress() {
        var clock = ReaderTurnClock()
        clock.pressKey(now: 100)
        // The first repeat comes after 0.4 s, the rest faster.
        clock.pressKey(now: 100.4)
        clock.pressKey(now: 100.5)
        clock.pressKey(now: 100.6)
        #expect(clock.began == 100)

        clock.pressKey(now: 101.2)
        #expect(clock.began == 101.2)
    }

    @Test func scrollNobodyDroveFromRestIsAGestureOfItsOwn() {
        var clock = ReaderTurnClock()
        clock.begin(at: 100, now: 100)
        clock.scroll(now: 110, isDriven: false)
        clock.scroll(now: 110.02, isDriven: false)
        #expect(clock.began == 110)

        clock.scroll(now: 120, isDriven: true)
        #expect(clock.began == 110)
    }

    @Test func singlePageCompletionTrackerOnlyTriggersAfterDisplayForOnePageComic() {
        var tracker = SinglePageComicCompletionTracker()
        // Never triggers before page 0 actually displays.
        #expect(tracker.shouldRecordCompletion(pageCount: 1) == false)

        // Multi-page comic displaying page 0 does not arm single-page completion.
        tracker.markPageDisplayed(pageIndex: 0, pageCount: 20)
        #expect(tracker.shouldRecordCompletion(pageCount: 20) == false)
        #expect(tracker.shouldRecordCompletion(pageCount: 1) == false)

        // Single-page comic displaying page 0 arms completion once.
        tracker.markPageDisplayed(pageIndex: 0, pageCount: 1)
        #expect(tracker.shouldRecordCompletion(pageCount: 1) == true)
        #expect(tracker.shouldRecordCompletion(pageCount: 2) == false)

        // Emitting progress disarms it so subsequent dismiss does not double-emit.
        tracker.markProgressEmitted()
        #expect(tracker.shouldRecordCompletion(pageCount: 1) == false)

        // Switching editions resets display/emitted state.
        tracker.resetForEditionChange()
        #expect(tracker.shouldRecordCompletion(pageCount: 1) == false)
        tracker.markPageDisplayed(pageIndex: 0, pageCount: 1)
        #expect(tracker.shouldRecordCompletion(pageCount: 1) == true)
    }
}
