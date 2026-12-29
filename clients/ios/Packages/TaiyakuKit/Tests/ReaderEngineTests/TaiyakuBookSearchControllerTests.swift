import Testing
@testable import ReaderEngine
@testable import TaiyakuAPI

@MainActor
struct TaiyakuBookSearchControllerTests {
    @Test func testSearchControllerRespectsMinimumQueryLengthAndStepsHits() {
        let blocks = [
            TaiyakuBookBlock(text: "海が見える。海は広い。", heading: false),
            TaiyakuBookBlock(text: "Alpha beta gamma.", heading: false),
            TaiyakuBookBlock(text: "静かな海。", heading: false),
        ]
        let controller = TaiyakuBookSearchController(editionKey: "ja", blocks: blocks)

        controller.setQuery("海")
        controller.searchImmediately()
        #expect(controller.isQueryTooShort == false)
        #expect(controller.hits.count == 3)
        #expect(controller.hits.allSatisfy { $0.editionKey == "ja" })

        // 1-char Latin query must be rejected as too short and clear previous hits.
        controller.setQuery("a")
        controller.searchImmediately()
        #expect(controller.isQueryTooShort == true)
        #expect(controller.hits.isEmpty)
        #expect(controller.activeHitIndex == nil)
        #expect(controller.isSearching == false)

        // Single CJK punctuation should also require 2 characters.
        controller.setQuery("。")
        #expect(controller.isQueryTooShort == true)
        #expect(controller.hits.isEmpty)

        // 1-char Japanese letter is searchable and steps wrap in both directions.
        controller.setQuery("海")
        controller.searchImmediately()
        #expect(controller.isQueryTooShort == false)
        #expect(controller.hits.count == 3)
        #expect(controller.activeHitIndex == nil)

        #expect(controller.step(delta: 1)?.id == controller.hits[0].id)
        #expect(controller.activeHitIndex == 0)
        #expect(controller.step(delta: 1)?.id == controller.hits[1].id)
        #expect(controller.activeHitIndex == 1)
        #expect(controller.step(delta: 1)?.id == controller.hits[2].id)
        #expect(controller.activeHitIndex == 2)
        #expect(controller.step(delta: 1)?.id == controller.hits[0].id)
        #expect(controller.activeHitIndex == 0)

        #expect(controller.step(delta: -1)?.id == controller.hits[2].id)
        #expect(controller.activeHitIndex == 2)
        #expect(controller.step(delta: -1)?.id == controller.hits[1].id)
        #expect(controller.activeHitIndex == 1)

        #expect(controller.selectHit(at: 0)?.id == controller.hits[0].id)
        #expect(controller.activeHitIndex == 0)
        #expect(controller.selectHit(at: 99) == nil)
        #expect(controller.activeHitIndex == 0)

        controller.clear()
        #expect(controller.query.isEmpty)
        #expect(controller.hits.isEmpty)
        #expect(controller.activeHitIndex == nil)
        #expect(controller.isQueryTooShort == false)
        #expect(controller.isSearching == false)
        #expect(controller.step(delta: 1) == nil)
    }

    @Test func testSearchControllerReRunsOnEditionChange() {
        let editionABlocks = [
            TaiyakuBookBlock(text: "A faint light crossed the room.", heading: false),
        ]
        let editionBBlocks = [
            TaiyakuBookBlock(text: "No candle burned in the hall.", heading: false),
            TaiyakuBookBlock(text: "Morning light filled the harbor.", heading: false),
            TaiyakuBookBlock(text: "Bright light echoed on the water.", heading: false),
        ]
        let editionCBlocks = [
            TaiyakuBookBlock(text: "Only shadow remained.", heading: false),
        ]

        let controller = TaiyakuBookSearchController(editionKey: "en-a", blocks: editionABlocks)
        controller.setQuery("light")
        controller.searchImmediately()
        #expect(controller.hits.count == 1)
        #expect(controller.hits[0].editionKey == "en-a")
        #expect(controller.hits[0].blockIndex == 0)

        _ = controller.selectHit(at: 0)
        #expect(controller.activeHitIndex == 0)
        #expect(controller.hasRecordedBackStackForSession == true)

        controller.update(editionKey: "en-b", blocks: editionBBlocks)
        #expect(controller.activeHitIndex == nil)
        #expect(controller.hasRecordedBackStackForSession == false)
        #expect(controller.hits.count == 2)
        #expect(controller.hits.map(\.editionKey) == ["en-b", "en-b"])
        #expect(controller.hits.map(\.blockIndex) == [1, 2])

        controller.update(editionKey: "en-c", blocks: editionCBlocks)
        #expect(controller.hits.isEmpty)
        #expect(controller.isSearching == false)
        #expect(controller.isQueryTooShort == false)
    }

    @Test func testSearchControllerKeepsTheHitsOfAQueryAskedForAgain() {
        let blocks = [
            TaiyakuBookBlock(text: "No candle burned in the hall.", heading: false),
            TaiyakuBookBlock(text: "Morning light filled the harbor.", heading: false),
            TaiyakuBookBlock(text: "Bright light echoed on the water.", heading: false),
        ]
        let controller = TaiyakuBookSearchController(editionKey: "en", blocks: blocks)
        controller.setQuery("light")
        controller.searchImmediately()
        #expect(controller.hits.map(\.blockIndex) == [1, 2])
        _ = controller.selectHit(at: 1)

        // Asked for again, the query keeps its hits and still starts from the first of them.
        controller.searchImmediately()
        #expect(controller.hits.map(\.blockIndex) == [1, 2])
        #expect(controller.activeHitIndex == nil)
        #expect(controller.hasRecordedBackStackForSession == false)

        // Hits still on screen for an earlier query do not answer the one typed since.
        controller.setQuery("candle")
        #expect(controller.isSearching == true)
        controller.searchImmediately()
        #expect(controller.isSearching == false)
        #expect(controller.hits.map(\.blockIndex) == [0])

        // Typed away from and back to before either scan ran, the query's hits stand and nothing is left pending.
        controller.setQuery("light")
        controller.setQuery("candle")
        #expect(controller.isSearching == true)
        controller.searchImmediately()
        #expect(controller.isSearching == false)
        #expect(controller.hits.map(\.blockIndex) == [0])

        // The same query in other blocks is another search.
        controller.update(editionKey: "en", blocks: Array(blocks.prefix(2)))
        controller.setQuery("light")
        controller.searchImmediately()
        #expect(controller.hits.map(\.blockIndex) == [1])
    }

    /// A scan makes a new array, so hits in the same storage are hits that were not looked for again.
    @Test func testSearchControllerScansAgainOnlyForAnotherQueryOrOtherBlocks() async throws {
        func storage(_ hits: [TaiyakuBookSearchHit]) -> UnsafePointer<TaiyakuBookSearchHit>? {
            hits.withUnsafeBufferPointer(\.baseAddress)
        }
        let blocks = ["A lamp and a light.", "No lamp here.", "Light again."].map {
            TaiyakuBookBlock(text: $0, heading: false)
        }
        let controller = TaiyakuBookSearchController(editionKey: "en", blocks: blocks)

        // Hits that the scan after a pause in typing brought are as good as those Return would bring.
        controller.setQuery("light", debounceNanoseconds: 1)
        for _ in 0..<600 where controller.isSearching {
            try await Task.sleep(for: .milliseconds(25))
        }
        let first = controller.hits
        #expect(first.map(\.blockIndex) == [0, 2])
        controller.setQuery(" light ")
        controller.searchImmediately()
        #expect(storage(controller.hits) == storage(first))

        // A scan that was cut short has answered nothing.
        controller.setQuery("lamp")
        controller.cancelInFlightSearch()
        #expect(controller.hits == first)
        controller.searchImmediately()
        #expect(controller.hits.map(\.blockIndex) == [0, 1])

        // The query stands while the book under it changes: other blocks, then the same ones in another edition.
        controller.update(editionKey: "en", blocks: Array(blocks.suffix(2)))
        #expect(controller.hits.map(\.blockIndex) == [0])
        controller.update(editionKey: "fr", blocks: Array(blocks.suffix(2)))
        #expect(controller.hits.map(\.editionKey) == ["fr"])

        controller.clear()
        #expect(controller.hits.isEmpty)
        controller.setQuery("lamp")
        controller.searchImmediately()
        #expect(controller.hits.map(\.blockIndex) == [0])
    }

    @Test func testSearchControllerDebouncesQueriesAndKeepsLatestQuery() async throws {
        let blocks = [
            TaiyakuBookBlock(text: "Alpha appears once.", heading: false),
            TaiyakuBookBlock(text: "Beta appears here and beta again.", heading: false),
        ]
        let controller = TaiyakuBookSearchController(editionKey: "en", blocks: blocks)

        controller.setQuery("alpha")
        #expect(controller.isSearching == true)
        controller.setQuery("beta")

        for _ in 0..<40 {
            if !controller.isSearching && !controller.hits.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(controller.isSearching == false)
        #expect(controller.hits.count == 2)
        #expect(controller.hits.allSatisfy { $0.blockIndex == 1 })
    }
}
