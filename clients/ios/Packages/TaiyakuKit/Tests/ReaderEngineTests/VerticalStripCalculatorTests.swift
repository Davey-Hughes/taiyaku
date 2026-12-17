import Testing
@testable import ReaderEngine

struct VerticalStripCalculatorTests {
    /// Pages stacked with the reader's 4 pt gap.
    private struct Strip {
        let spans: [VerticalStripSpan]
        let screen: Double

        init(_ heights: [Double], guessed: Set<Int> = [], failed: Set<Int> = [], screen: Double = 852) {
            var minY = 0.0
            spans = heights.enumerated().map { item, height in
                defer { minY += height + 4 }
                return VerticalStripSpan(
                    minY: minY,
                    height: height,
                    isGuess: guessed.contains(item) || failed.contains(item),
                    hasFailed: failed.contains(item)
                )
            }
            self.screen = screen
        }

        func viewport(at offsetY: Double) -> VerticalStripViewport {
            VerticalStripViewport(offsetY: offsetY, height: screen, contentHeight: spans.last?.maxY ?? 0)
        }

        func span(_ item: Int) -> VerticalStripSpan? {
            spans.indices.contains(item) ? spans[item] : nil
        }

        func step(_ direction: MangaNavigationStep, from item: Int, at offsetY: Double) -> VerticalStripStep? {
            VerticalStripCalculator.step(
                direction,
                from: item,
                itemCount: spans.count,
                viewport: viewport(at: offsetY),
                span: span
            )
        }

        func offset(of place: VerticalStripPlace) -> Double {
            VerticalStripCalculator.offsetY(for: place, span: spans[place.item], viewport: viewport(at: 0))
        }

        func reader(center: Int, held: Int? = nil, at offsetY: Double) -> (item: Int, isHeld: Bool) {
            VerticalStripCalculator.readerItem(
                centerItem: center,
                heldItem: held,
                heldSpan: held.flatMap(span),
                itemCount: spans.count,
                viewport: viewport(at: offsetY)
            )
        }
    }

    // MARK: - Reader's page

    @Test func pageAtTheMiddleIsTheReaders() {
        let strip = Strip(Array(repeating: 590, count: 8))
        #expect(strip.reader(center: 3, at: 1700) == (3, false))
    }

    @Test func bottomOfTheStripIsTheLastPageHoweverShort() {
        let strip = Strip(Array(repeating: 590, count: 7) + [270])
        let bottom = strip.viewport(at: 0).maxOffsetY
        #expect(strip.reader(center: 6, at: bottom) == (7, true))
        #expect(strip.reader(center: 6, at: bottom + 60) == (7, true))
        #expect(strip.reader(center: 6, at: bottom - 25) == (6, false))
    }

    @Test func shortPageTheReaderWasPutOnKeepsItsClaimUntilHalfOfItIsGone() {
        let strip = Strip(Array(repeating: 270, count: 60))
        let top = strip.spans[25].minY
        #expect(strip.reader(center: 26, held: 25, at: top + 2) == (25, true))
        #expect(strip.reader(center: 26, held: 25, at: top + 135) == (25, true))
        #expect(strip.reader(center: 27, held: 25, at: top + 136) == (27, false))
        #expect(strip.reader(center: 26, at: top + 2) == (26, false))
    }

    @Test func claimEndsOnceThePageReachesTheMiddle() {
        let strip = Strip(Array(repeating: 270, count: 60))
        let top = strip.spans[25].minY
        #expect(strip.reader(center: 25, held: 25, at: top - 300) == (25, false))
        #expect(strip.reader(center: 24, held: 25, at: top - 500) == (24, false))
    }

    @Test func lastPageIsHeldFromBelowTheMiddle() {
        let strip = Strip(Array(repeating: 590, count: 7) + [270])
        let bottom = strip.viewport(at: 0).maxOffsetY
        #expect(strip.reader(center: 6, held: 7, at: bottom - 130) == (7, true))
        #expect(strip.reader(center: 6, held: 7, at: bottom - 140) == (6, false))
    }

    // MARK: - Places

    @Test func placesResolveAgainstThePageAndStayInsideTheStrip() {
        let strip = Strip([2000, 590, 2000, 590])
        #expect(strip.offset(of: .start(item: 2)) == 2598)
        #expect(strip.offset(of: .end(item: 2)) == 2598 + 2000 - 852)
        #expect(strip.offset(of: .end(item: 1)) == 2004)
        #expect(strip.offset(of: .within(item: 2, fraction: 0.25)) == 2598 + 500)
        #expect(strip.offset(of: .start(item: 3)) == strip.viewport(at: 0).maxOffsetY)
        #expect(Strip([300, 300]).offset(of: .start(item: 1)) == 0)
    }

    /// On the share of a page alone, a page could end up beside a screen of another shape.
    @Test func aPageHeldByItsShareReachesPastTheMiddle() {
        let strip = Strip([2000, 2000, 2000, 150, 2000], screen: 1000)
        let tall = strip.spans[2]
        #expect(strip.offset(of: .within(item: 2, fraction: 0.6)) == tall.minY + 1200)
        #expect(strip.offset(of: .within(item: 2, fraction: 0.9)) == tall.maxY - 600)
        #expect(strip.offset(of: .within(item: 2, fraction: -0.1)) == tall.minY - 200)
        #expect(strip.offset(of: .within(item: 2, fraction: -0.9)) == tall.minY - 400)
        let short = strip.spans[3]
        #expect(strip.offset(of: .within(item: 3, fraction: 0)) == short.minY + 75 - 500)
        #expect(strip.offset(of: .within(item: 3, fraction: -9)) == short.minY + 75 - 500)
    }

    // MARK: - Changing the screen's size

    @Test func placeThroughAResizeIsTheShareOfThePageAboveTheScreen() {
        let span = VerticalStripSpan(minY: 1000, height: 2000)
        func place(_ held: VerticalStripPlace?, at offsetY: Double, known: Bool = true) -> VerticalStripPlace {
            VerticalStripCalculator.place(in: 4, held: held, offsetY: offsetY, span: known ? span : nil)
        }
        #expect(place(nil, at: 1500) == .within(item: 4, fraction: 0.25))
        #expect(place(nil, at: 800) == .within(item: 4, fraction: -0.1))
        #expect(place(.start(item: 4), at: 900) == .start(item: 4))
        #expect(place(.within(item: 4, fraction: 0.7), at: 2200) == .within(item: 4, fraction: 0.7))
        #expect(place(.end(item: 4), at: 2000) == .within(item: 4, fraction: 0.5))
        #expect(place(.start(item: 3), at: 1500) == .within(item: 4, fraction: 0.25))
        #expect(place(.end(item: 4), at: 2000, known: false) == .end(item: 4))
        #expect(place(nil, at: 1500, known: false) == .start(item: 4))
    }

    @Test func aPageNotYetLoadedIsPlacedByTheSideTheReaderCameFrom() {
        func place(_ held: VerticalStripPlace?) -> VerticalStripPlace {
            VerticalStripCalculator.place(in: 4, held: held, offsetY: 1500, span: nil, isFromBelow: true)
        }
        #expect(place(nil) == .end(item: 4))
        #expect(place(.start(item: 4)) == .start(item: 4))
    }

    // MARK: - Where the reader came from

    @Test func pagesAreComeToFromTheSideTheyAppearOn() {
        func next(_ item: Int, _ onScreen: ClosedRange<Int>) -> Int {
            VerticalStripCalculator.firstItemFromAbove(item, onScreen: onScreen)
        }
        // Down from page 25, up over it onto 24 and 23, down again without 23 leaving, and back to 25.
        #expect(next(25, 25...26) == 25)
        #expect(next(25, 24...25) == 25)
        #expect(next(25, 23...24) == 25)
        #expect(next(25, 23...25) == 25)
        #expect(next(25, 25...26) == 25)
        // Past 25 and back onto it, it is come to from below.
        #expect(next(25, 26...27) == 26)
        #expect(next(26, 25...26) == 26)
        // Up until 24 has left at the bottom, it is come to from above again.
        #expect(next(25, 22...23) == 24)
        #expect(next(24, 23...24) == 24)
    }

    @Test func aPageBeingReadIsTheOneThatStays() {
        func fixed(_ readerItem: Int?, shown: Set<Int>, from firstItemFromAbove: Int) -> Int {
            VerticalStripCalculator.fixedItem(
                readerItem: readerItem,
                firstItemFromAbove: firstItemFromAbove,
                onScreen: 4...6,
                isShown: shown.contains
            )
        }
        #expect(fixed(5, shown: [4, 5, 6], from: 4) == 5)
        #expect(fixed(5, shown: [4, 5, 6], from: 7) == 5)
        // With nothing to read on the reader's own page, what they can read above it stays.
        #expect(fixed(6, shown: [4, 5], from: 7) == 4)
        #expect(fixed(6, shown: [5], from: 4) == 5)
        #expect(fixed(6, shown: [5], from: 7) == 5)
        // With nothing to read there either, it is down to where the reader came from.
        #expect(fixed(5, shown: [6], from: 4) == 4)
        #expect(fixed(5, shown: [6], from: 7) == 7)
        #expect(fixed(5, shown: [3], from: 7) == 7)
        // On the way to a page further down, what is on screen stays.
        #expect(fixed(40, shown: [4, 5, 6, 40], from: 40) == 7)
        #expect(fixed(nil, shown: [], from: 2) == 4)
    }

    @Test func aPlaceSaysWhichPagesAreComeToFromAbove() {
        #expect(VerticalStripPlace.start(item: 4).firstItemFromAbove == 4)
        #expect(VerticalStripPlace.within(item: 4, fraction: 0.5).firstItemFromAbove == 4)
        #expect(VerticalStripPlace.end(item: 4).firstItemFromAbove == 5)
    }

    // MARK: - Holding the page

    @Test func pagesAboveChangingHeightMoveTheOffsetByAsMuch() {
        let before = Strip([570, 570, 570, 590, 570])
        let after = Strip([1965, 270, 570, 590, 570])
        let delta = after.spans[3].minY - before.spans[3].minY
        for distance in [-400.0, 0, 200] {
            let offset = before.spans[3].minY + distance
            for edge in [VerticalStripEdge.top, .bottom] {
                let kept = VerticalStripCalculator.offsetY(
                    keeping: edge,
                    of: before.spans[3],
                    movedTo: after.spans[3],
                    viewport: before.viewport(at: offset),
                    newContentHeight: 10_000
                )
                #expect(kept == offset + delta)
            }
        }
    }

    /// A page at 1000 with a guessed height of 570, on a screen of 852 from `offset`.
    private func kept(_ edge: VerticalStripEdge, height: Double = 570, newHeight: Double, at offset: Double) -> Double {
        VerticalStripCalculator.offsetY(
            keeping: edge,
            of: VerticalStripSpan(minY: 1000, height: height),
            movedTo: VerticalStripSpan(minY: 1000, height: newHeight),
            viewport: VerticalStripViewport(offsetY: offset, height: 852, contentHeight: 20_000),
            newContentHeight: 21_395
        )
    }

    @Test(arguments: [300.0, 900, 1000, 1100, 1500])
    func aPageComeToFromAboveGrowsDownwards(offset: Double) {
        #expect(kept(.top, newHeight: 1965, at: offset) == offset)
        #expect(kept(.top, height: 1500, newHeight: 1965, at: offset) == offset)
    }

    @Test(arguments: [300.0, 900, 1000, 1100, 1500])
    func aPageComeToFromBelowGrowsUpwards(offset: Double) {
        #expect(kept(.bottom, newHeight: 1965, at: offset) == offset + 1395)
        #expect(kept(.bottom, height: 1500, newHeight: 1965, at: offset) == offset + 465)
    }

    @Test func aPageThatTurnsOutShorterStaysOnScreen() {
        // Beside other pages: what is hidden of it comes in first, and the rest shifts only then.
        #expect(kept(.top, newHeight: 270, at: 900) == 900)
        #expect(kept(.top, newHeight: 270, at: 1100) == 1000)
        #expect(kept(.top, newHeight: 270, at: 1500) == 1200)
        #expect(kept(.bottom, newHeight: 270, at: 700) == 418)
        #expect(kept(.bottom, newHeight: 270, at: 600) == 418)
        #expect(kept(.bottom, newHeight: 270, at: 200) == 200)
        // Covering the screen: it moves no further than it takes to go on covering it.
        #expect(kept(.top, height: 2000, newHeight: 1900, at: 1400) == 1400)
        #expect(kept(.top, height: 2000, newHeight: 1200, at: 1400) == 1348)
        #expect(kept(.top, height: 2000, newHeight: 500, at: 1400) == 1000)
        #expect(kept(.bottom, height: 2000, newHeight: 1200, at: 1400) == 1000)
    }

    @Test func aPulledStripStaysPulledAndOneAtRestStaysInside() {
        let first = VerticalStripSpan(minY: 0, height: 570)
        let pulledDown = VerticalStripCalculator.offsetY(
            keeping: .top,
            of: first,
            movedTo: VerticalStripSpan(minY: 0, height: 1965),
            viewport: VerticalStripViewport(offsetY: -60, height: 852, contentHeight: 5000),
            newContentHeight: 6395
        )
        #expect(pulledDown == -60)

        let last = VerticalStripSpan(minY: 4410, height: 590)
        let pulledUp = VerticalStripCalculator.offsetY(
            keeping: .top,
            of: last,
            movedTo: VerticalStripSpan(minY: 5805, height: 590),
            viewport: VerticalStripViewport(offsetY: 4148 + 40, height: 852, contentHeight: 5000),
            newContentHeight: 6395
        )
        #expect(pulledUp == 6395 - 852 + 40)

        let shrunkBelow = VerticalStripCalculator.offsetY(
            keeping: .top,
            of: VerticalStripSpan(minY: 4000, height: 270),
            movedTo: VerticalStripSpan(minY: 4000, height: 270),
            viewport: VerticalStripViewport(offsetY: 4000, height: 852, contentHeight: 5000),
            newContentHeight: 4544
        )
        #expect(shrunkBelow == 4544 - 852)
    }

    // MARK: - Steps

    @Test func pagesThatFitAreSteppedOneByOne() {
        let strip = Strip(Array(repeating: 590, count: 8))
        #expect(strip.step(.forward, from: 3, at: strip.spans[3].minY) == .move(to: .start(item: 4), item: 4))
        #expect(strip.step(.backward, from: 3, at: strip.spans[3].minY) == .move(to: .end(item: 2), item: 2))
        #expect(strip.offset(of: .end(item: 2)) == strip.spans[2].minY)
    }

    /// Walks a strip end to end and back, and checks that no step moves further than one screen, but for
    /// the gap between two pages and the sliver of a page that counts as read.
    @Test(arguments: [
        [2000.0, 2000, 2000],
        [590, 3000, 270, 270, 900],
        [880, 1500, 590, 5000],
        [270, 270, 2000, 270],
    ])
    func stepsShowEveryPartOfTheStripBothWays(heights: [Double]) {
        let strip = Strip(heights)
        for direction in [MangaNavigationStep.forward, .backward] {
            var item = direction == .forward ? 0 : heights.count - 1
            var offset = direction == .forward ? 0 : strip.viewport(at: 0).maxOffsetY
            var steps = 0
            while case let .move(place, next) = strip.step(direction, from: item, at: offset), steps < 100 {
                let target = strip.offset(of: place)
                let moved = direction == .forward ? target - offset : offset - target
                #expect(moved >= 0)
                #expect(moved <= strip.screen + 4 + VerticalStripCalculator.edgeTolerance)
                offset = target
                item = next
                steps += 1
            }
            #expect(strip.step(direction, from: item, at: offset) == .boundary)
            #expect(offset == (direction == .forward ? strip.viewport(at: 0).maxOffsetY : 0))
            #expect(item == (direction == .forward ? heights.count - 1 : 0))
        }
    }

    @Test func tallPageStepsStopAtItsEdges() throws {
        let strip = Strip([2000, 2000, 2000])
        let start = strip.spans[1].minY
        let step = try #require(strip.step(.forward, from: 1, at: start))
        guard case let .move(place, item) = step else {
            Issue.record("expected a move, got \(step)")
            return
        }
        #expect(item == 1)
        #expect(abs(strip.offset(of: place) - (start + 766.8)) < 0.01)
        #expect(strip.step(.forward, from: 1, at: start + 766.8) == .move(to: .end(item: 1), item: 1))
        #expect(strip.step(.forward, from: 1, at: start + 1148) == .move(to: .start(item: 2), item: 2))
        #expect(strip.step(.backward, from: 1, at: start + 766) == .move(to: .start(item: 1), item: 1))
        #expect(strip.step(.backward, from: 1, at: start) == .move(to: .end(item: 0), item: 0))
    }

    @Test func steppingToTheBottomReachesTheLastPage() {
        let strip = Strip(Array(repeating: 270, count: 10))
        let secondScreen = strip.spans[6].minY
        #expect(strip.step(.forward, from: 6, at: secondScreen) == .move(to: .start(item: 7), item: 9))
        #expect(strip.step(.forward, from: 9, at: strip.viewport(at: 0).maxOffsetY) == .boundary)
    }

    @Test(arguments: [[8], [9], [8, 9]])
    func steppingToAGuessedBottomReachesOnlyTheNextPage(guessed: Set<Int>) {
        let strip = Strip(Array(repeating: 270, count: 10), guessed: guessed)
        let secondScreen = strip.spans[6].minY
        #expect(strip.step(.forward, from: 6, at: secondScreen) == .move(to: .start(item: 7), item: 7))
    }

    @Test func aFailedPageIsTakenAtTheHeightItShows() {
        let secondScreen = Strip(Array(repeating: 270, count: 10)).spans[6].minY
        let failed = Strip(Array(repeating: 270, count: 10), failed: [8, 9])
        #expect(failed.step(.forward, from: 6, at: secondScreen) == .move(to: .start(item: 7), item: 9))
        let alsoLoading = Strip(Array(repeating: 270, count: 10), guessed: [8], failed: [9])
        #expect(alsoLoading.step(.forward, from: 6, at: secondScreen) == .move(to: .start(item: 7), item: 7))
    }

    @Test func aGuessBehindTheReaderDoesNotHideTheEnd() {
        let strip = Strip(Array(repeating: 270, count: 10), guessed: [2, 6])
        let secondScreen = strip.spans[6].minY
        #expect(strip.step(.forward, from: 6, at: secondScreen) == .move(to: .start(item: 7), item: 9))
    }

    @Test func steppingBackPassesOverPagesAlreadyWhereTheyWouldBePut() {
        let strip = Strip(Array(repeating: 270, count: 10))
        let bottom = strip.viewport(at: 0).maxOffsetY
        #expect(strip.step(.backward, from: 9, at: bottom) == .move(to: .end(item: 6), item: 6))
        #expect(strip.step(.backward, from: 9, at: bottom + 60) == .move(to: .end(item: 6), item: 6))
        #expect(strip.step(.backward, from: 6, at: strip.spans[6].minY) == .move(to: .end(item: 5), item: 5))
        #expect(strip.step(.backward, from: 2, at: 0) == .boundary)
    }

    /// Page 8 starts 12 pt above the bottom screen, from where the strip still counts as at its bottom.
    @Test func steppingBackFromTheEndLeavesTheEnd() {
        let strip = Strip(Array(repeating: 590, count: 9) + [270])
        let bottom = strip.viewport(at: 0).maxOffsetY
        #expect(bottom - strip.spans[8].minY == 12)
        #expect(strip.step(.forward, from: 7, at: strip.spans[7].minY) == .move(to: .start(item: 8), item: 9))
        #expect(strip.step(.backward, from: 9, at: bottom) == .move(to: .end(item: 7), item: 7))
    }

    /// On a short screen the guess is taller than the screen, and there is still nothing to step through.
    @Test func aPageNotYetLoadedIsOneStop() {
        let strip = Strip([2000, 1235, 2000], guessed: [1], screen: 393)
        let start = strip.spans[1].minY
        let end = strip.spans[1].maxY - 393
        #expect(strip.step(.forward, from: 1, at: start) == .move(to: .start(item: 2), item: 2))
        #expect(strip.step(.forward, from: 1, at: start + 100) == .move(to: .start(item: 2), item: 2))
        #expect(strip.step(.backward, from: 1, at: end) == .move(to: .start(item: 1), item: 1))
        #expect(strip.step(.backward, from: 1, at: start) == .move(to: .end(item: 0), item: 0))
    }

    /// The fourth page shows 30 pt at the bottom, and then the first 135 pt at the top.
    @Test func everyShortPageOnScreenIsInView() {
        let strip = Strip(Array(repeating: 270, count: 10))
        func inView(at offsetY: Double) -> [Int] {
            strip.spans.indices.filter {
                VerticalStripCalculator.isInView(strip.spans[$0], viewport: strip.viewport(at: offsetY))
            }
        }
        #expect(inView(at: 0) == [0, 1, 2])
        #expect(inView(at: 135) == [0, 1, 2, 3])
        #expect(inView(at: 136) == [1, 2, 3])
    }

    @Test func aTallPageIsInViewOverHalfOfTheScreen() {
        let strip = Strip([2000, 2000])
        #expect(VerticalStripCalculator.isInView(strip.spans[0], viewport: strip.viewport(at: 800)))
        #expect(!VerticalStripCalculator.isInView(strip.spans[1], viewport: strip.viewport(at: 1500)))
        #expect(!VerticalStripCalculator.isInView(strip.spans[0], viewport: strip.viewport(at: 1600)))
        #expect(VerticalStripCalculator.isInView(strip.spans[1], viewport: strip.viewport(at: 1600)))
    }

    /// Only the far page's own height does not matter: the edge it turns to the reader is in place without it.
    @Test func theDistanceToAPageIsKnownOnceThePagesUpToItHaveLoaded() {
        func known(from item: Int, guessed: Set<Int> = [], failed: Set<Int> = []) -> [Int] {
            let strip = Strip(Array(repeating: 270, count: 7), guessed: guessed, failed: failed)
            return strip.spans.indices.filter {
                VerticalStripCalculator.isDistanceKnown(from: item, to: $0, span: strip.span)
            }
        }
        #expect(known(from: 3) == [0, 1, 2, 3, 4, 5, 6])
        #expect(known(from: 3, guessed: [1, 5]) == [1, 2, 3, 4, 5])
        #expect(known(from: 3, failed: [1, 5]) == [1, 2, 3, 4, 5])
        #expect(known(from: 3, guessed: [3]) == [3])
    }

    @Test func thereIsNoStepWithoutALayout() {
        let strip = Strip([590, 590], screen: 0)
        #expect(strip.step(.forward, from: 0, at: 0) == nil)
        #expect(Strip([590]).step(.forward, from: 4, at: 0) == nil)
    }
}
