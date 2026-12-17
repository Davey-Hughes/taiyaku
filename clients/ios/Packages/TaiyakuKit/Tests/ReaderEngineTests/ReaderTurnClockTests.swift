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
}
