import Testing
@testable import ReaderEngine

struct BookWayBackTests {
    @Test func theFirstPlaceIsKept() {
        var wayBack = BookWayBack<Int>()
        wayBack.noteSearchStart(1)
        wayBack.push(1)
        wayBack.noteSearchStart(5)
        wayBack.push(5)
        #expect(wayBack.searchStart == 1)
    }

    @Test func returningDropsWhatCameSince() {
        var wayBack = BookWayBack<Int>()
        wayBack.push(0)
        wayBack.noteSearchStart(1)
        wayBack.push(1)
        wayBack.push(5)
        wayBack.push(7)
        #expect(wayBack.returnToSearchStart() == 1)
        #expect(wayBack.places == [0])
        #expect(wayBack.searchStart == nil)
    }

    /// A reader that does not push a place twice has the start among the places from before the search.
    @Test func aRepeatedPlaceGoesToo() {
        var wayBack = BookWayBack<Int>()
        wayBack.push(1)
        wayBack.noteSearchStart(1)
        wayBack.push(5)
        #expect(wayBack.returnToSearchStart() == 1)
        #expect(wayBack.places == [])
    }

    @Test func backToTheStartForgetsIt() {
        var wayBack = BookWayBack<Int>()
        wayBack.noteSearchStart(1)
        wayBack.push(1)
        #expect(wayBack.pop() == 1)
        #expect(wayBack.searchStart == nil)
    }

    @Test func backFromLaterKeepsIt() {
        var wayBack = BookWayBack<Int>()
        wayBack.noteSearchStart(1)
        wayBack.push(1)
        wayBack.push(5)
        #expect(wayBack.pop() == 5)
        #expect(wayBack.searchStart == 1)
    }

    /// A search can begin without a push of its own, and Back then leads past its start, to a place saved before.
    @Test func backPastTheStartForgetsIt() {
        var wayBack = BookWayBack<Int>()
        wayBack.push(1)
        wayBack.noteSearchStart(2)
        #expect(wayBack.pop() == 1)
        #expect(wayBack.searchStart == nil)
    }

    @Test func theStartOutlastsTheLimit() {
        var wayBack = BookWayBack<Int>()
        wayBack.push(0)
        wayBack.noteSearchStart(1)
        wayBack.push(1)
        for place in 2...30 {
            wayBack.push(place)
        }
        #expect(wayBack.places.count == 20)
        #expect(wayBack.returnToSearchStart() == 1)
        #expect(wayBack.places == [])
    }

    @Test func nothingToReturnTo() {
        var wayBack = BookWayBack<Int>()
        wayBack.push(1)
        #expect(wayBack.returnToSearchStart() == nil)
        #expect(wayBack.places == [1])
    }
}
