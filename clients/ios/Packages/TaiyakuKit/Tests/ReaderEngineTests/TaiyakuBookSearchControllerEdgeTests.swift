import TaiyakuAPI
import Testing
@testable import ReaderEngine

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct TaiyakuBookSearchControllerEdgeTests {
    private let controller = TaiyakuBookSearchController(editionKey: "en", blocks: Self.blocks)

    private static let blocks = [
        TaiyakuBookBlock(text: "A light in the hall, and a light outside.", heading: false),
        TaiyakuBookBlock(text: "The light went out; one candle was left.", heading: false),
    ]

    private func search(_ query: String) {
        controller.setQuery(query, debounceNanoseconds: 0)
    }

    @Test func theStatusSaysHowTheSearchStands() {
        #expect(controller.statusText == "Search this book")
        search(" l ")
        #expect(controller.statusText == "Type at least 2 characters")
        search("light")
        #expect(controller.statusText == "3 matches")
        search("candle")
        #expect(controller.statusText == "1 match")
        search("lantern")
        #expect(controller.statusText == "No matches found")
        search("  ")
        #expect(controller.statusText == "Search this book")

        controller.setQuery("light")
        #expect(controller.statusText == "Searching…")
        controller.clear()
    }

    @Test func aSearchCutOffAtItsLimitSaysThatThereAreMore() {
        controller.update(
            editionKey: "en",
            blocks: [TaiyakuBookBlock(text: String(repeating: "light ", count: 501), heading: false)]
        )
        search("light")
        #expect(controller.hits.count == 500)
        #expect(controller.statusText == "500+ matches")
        controller.selectHit(at: 1)
        #expect(controller.stepperLabel == "2 / 500+")
    }

    @Test func theMatchChosenIsCountedAndLetGoOfWithoutLosingTheOthers() {
        search("light")
        #expect(controller.stepperLabel == nil)
        #expect(controller.activeHit == nil)
        #expect(!controller.hasActiveHighlight)

        controller.selectHit(at: 1)
        #expect(controller.stepperLabel == "2 / 3")
        #expect(controller.activeHit == controller.hits[1])
        #expect(controller.hasActiveHighlight)

        controller.clearActiveHit()
        #expect(controller.stepperLabel == nil)
        #expect(!controller.hasActiveHighlight)
        #expect(!controller.hasRecordedBackStackForSession)
        #expect(controller.query == "light")
        #expect(controller.hits.count == 3)
    }

    @Test func steppingBackFromNoMatchBeginsAtTheLast() {
        search("light")
        #expect(controller.step(delta: -1) == controller.hits.last)
        #expect(controller.activeHitIndex == 2)
    }

    @Test(arguments: ["", "  ", "l"])
    func aQueryTooShortToSearchForTakesTheMatchesAway(query: String) {
        search("light")
        controller.selectHit(at: 0)
        search(query)
        #expect(controller.hits.isEmpty)
        #expect(controller.activeHitIndex == nil)
        #expect(!controller.hasRecordedBackStackForSession)
        #expect(!controller.isSearching)
    }

    @Test func searchingAtOnceForNothingFindsNothing() {
        controller.searchImmediately()
        #expect(controller.hits.isEmpty)
        #expect(!controller.isQueryTooShort)
    }

    @Test func theSameTextAgainKeepsTheMatchChosen() {
        search("light")
        controller.selectHit(at: 1)
        controller.update(editionKey: "en", blocks: Self.blocks)
        #expect(controller.activeHitIndex == 1)
    }

    @Test func anotherEditionWithoutAQueryLeavesTheSearchReady() {
        controller.update(editionKey: "ja", blocks: [])
        #expect(controller.editionKey == "ja")
        #expect(controller.statusText == "Search this book")
        #expect(!controller.isSearching)
    }

    @Test func cancellingASearchEndsItAndKeepsTheMatchesOfOneThatIsDone() {
        search("light")
        controller.cancelInFlightSearch()
        #expect(controller.hits.count == 3)

        controller.setQuery("candle")
        #expect(controller.isSearching)
        controller.cancelInFlightSearch()
        #expect(!controller.isSearching)
    }
}
