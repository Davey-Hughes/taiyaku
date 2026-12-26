import Testing
@testable import ReaderEngine

@Suite("BookPagedRestTests")
struct BookPagedRestTests {
    /// Ten pages of an iPad's width.
    private func action(
        offsetX: Double,
        contentWidth: Double = 10320,
        page: Int = 3,
        pageCount: Int = 10,
        isRTL: Bool = false,
        isDragging: Bool = false,
        isDecelerating: Bool = false,
        isTurningByTap: Bool = false
    ) -> BookPagedRest.Action {
        BookPagedRest.action(
            offsetX: offsetX, viewportWidth: 1032, contentWidth: contentWidth,
            currentPage: page, pageCount: pageCount, isRTL: isRTL,
            isDragging: isDragging, isDecelerating: isDecelerating, isTurningByTap: isTurningByTap
        )
    }

    private func isCaught(offsetX: Double) -> Bool {
        BookPagedRest.isCaughtInFlight(offsetX: offsetX, viewportWidth: 1032, contentWidth: 10320)
    }

    private func pull(
        offsetX: Double,
        velocityX: Double = 0,
        contentWidth: Double = 10320,
        isRTL: Bool = false
    ) -> Bool? {
        BookPagedRest.pullPastEnd(
            offsetX: offsetX, velocityX: velocityX,
            viewportWidth: 1032, contentWidth: contentWidth, isRTL: isRTL
        )
    }

    @Test("A book at its page's place is left alone")
    func restsAtAPlace() {
        #expect(action(offsetX: 3096) == .leave)
    }

    @Test("A move that is neither a finger's nor a run to a page is put back")
    func putsBackAMoveThatIsNobodys() {
        #expect(action(offsetX: 2838) == .putBack(toX: 3096))
    }

    @Test("A book is put back at the current page, though another page's place is nearer")
    func putsBackToTheCurrentPage() {
        #expect(action(offsetX: 2300) == .putBack(toX: 3096))
    }

    @Test("A finger moves the page freely")
    func leavesAFinger() {
        #expect(action(offsetX: 2838, isDragging: true) == .leave)
    }

    @Test("A scroll view running to a page is left to run")
    func leavesARunToAPage() {
        #expect(action(offsetX: 2838, isDecelerating: true) == .leave)
    }

    @Test("A run passing another page's place is not stopped there")
    func leavesARunPastAnotherPage() {
        #expect(action(offsetX: 4128, isDecelerating: true) == .leave)
    }

    @Test("A run that has arrived is stopped, so the next tap is not spent stopping it")
    func stopsARunThatHasArrived() {
        #expect(action(offsetX: 3096.3, isDecelerating: true) == .stop(atX: 3096))
    }

    @Test("A tap's turn is not stopped short")
    func doesNotStopATapsTurn() {
        #expect(action(offsetX: 3096.3, isDecelerating: true, isTurningByTap: true) == .leave)
    }

    @Test("A jump to another page's place stands")
    func letsAJumpToAnotherPageStand() {
        #expect(action(offsetX: 4128) == .leave)
    }

    @Test("Half a point from a place counts as at it, and more does not")
    func withinHalfAPointIsAtRest() {
        #expect(action(offsetX: 3096.4) == .leave)
        #expect(action(offsetX: 3096.6) == .putBack(toX: 3096))
    }

    @Test("A vertical book's pages count from the right")
    func verticalBookCountsFromTheRight() {
        #expect(action(offsetX: 7000, page: 2, isRTL: true) == .putBack(toX: 7224))
    }

    @Test("A book of one page rests at its left edge")
    func onePageBook() {
        #expect(action(offsetX: 30, contentWidth: 1032, page: 0, pageCount: 1) == .putBack(toX: 0))
    }

    @Test("The end of content that is no whole number of pages is a place")
    func endOfContentIsAPlace() {
        #expect(action(offsetX: 9788, contentWidth: 10820, page: 10, pageCount: 11) == .leave)
        #expect(action(offsetX: 9600, contentWidth: 10820, page: 10, pageCount: 11) == .putBack(toX: 9788))
    }

    @Test("A page is caught in flight more than 15% of the width from a place")
    func caughtInFlight() {
        #expect(isCaught(offsetX: 3256))
        #expect(!isCaught(offsetX: 3246))
    }

    @Test("A swipe reaches two pages from the reader's page and no further", arguments: [0, 40, 99])
    func swipeReach(_ currentPage: Int) {
        // The book has a hundred pages, and a page past either end is none.
        for page in 0..<100 {
            #expect(
                BookPagedRest.isInReachOfASwipe(page: page, currentPage: currentPage)
                    == (currentPage - 2...currentPage + 2).contains(page),
                "page \(page)"
            )
        }
    }

    @Test("A page next to the reader's is left alone, and one further off is not", arguments: [0, 1, 40, 99])
    func astray(_ currentPage: Int) {
        for page in 0..<100 {
            #expect(
                BookPagedRest.isAstray(page: page, currentPage: currentPage)
                    == !(currentPage - 1...currentPage + 1).contains(page),
                "page \(page)"
            )
        }
    }

    @Test("A pull or a flick past the start asks for the previous volume")
    func pullPastTheStart() {
        #expect(pull(offsetX: -104) == false)
        #expect(pull(offsetX: -103) == nil)
        #expect(pull(offsetX: -50, velocityX: -0.36) == false)
        #expect(pull(offsetX: -50, velocityX: -0.34) == nil)
    }

    @Test("A pull or a flick past the end asks for the next volume")
    func pullPastTheEnd() {
        #expect(pull(offsetX: 9288 + 104) == true)
        #expect(pull(offsetX: 9288 + 50, velocityX: 0.36) == true)
    }

    @Test("A vertical book's next volume lies past its left end")
    func pullInAVerticalBook() {
        #expect(pull(offsetX: 9288 + 104, isRTL: true) == false)
        #expect(pull(offsetX: -104, isRTL: true) == true)
    }

    @Test("A book of one page has both ends on it")
    func pullInAOnePageBook() {
        #expect(pull(offsetX: 104, contentWidth: 1032) == true)
        #expect(pull(offsetX: -104, contentWidth: 1032) == false)
    }

    @Test("A flick asks for a volume only from more than half a point past an end")
    func flickAtAnEnd() {
        #expect(pull(offsetX: 9288.3, velocityX: 1) == nil)
        #expect(pull(offsetX: -0.3, velocityX: -1) == nil)
    }

    @Test("A flick inside the book asks for no volume")
    func noPullInsideTheBook() {
        #expect(pull(offsetX: 3000, velocityX: 2) == nil)
    }
}
