import CoreModels
import Foundation
import OPDSClient
import Storage
import TaiyakuAPI
import Testing
@testable import AppUI

/// How often a server was asked for each query.
private actor AskedQueries {
    private(set) var counts: [String: Int] = [:]

    func note(_ query: String) {
        counts[query, default: 0] += 1
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct LibrarySearchEdgeTests {
    private nonisolated static let device = Source(id: "device", kind: .local, name: "On Device")

    /// The titles that a search shows for these entries of the device. The first is the one added last.
    private func titlesFound(_ query: String, among entries: [Series]) async throws -> [String] {
        let store = CatalogStore(database: try DatabaseManager.inMemory())
        try store.upsertSources([Self.device])
        try store.upsertCatalog(sourceID: Self.device.id, series: entries, volumes: [])
        let request = LibrarySearch.Request(query: query, scope: .all, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)
        await search.run(request, load: {
            try LibrarySearchLookup(scope: .all, sources: [Self.device], libraries: [], catalog: store)
        }, fetch: { _, _ in nil })
        return search.presentation(for: request).items.map(\.title)
    }

    private func entry(_ title: String, _ kind: CatalogItemKind = .series, added: Int, author: String? = nil) -> Series {
        Series(
            id: "device:\(added)", sourceID: Self.device.id, title: title,
            updatedAt: Date(timeIntervalSince1970: Double(added)), itemKind: kind, author: author
        )
    }

    // MARK: - Numbers and letters in titles

    private nonisolated static func power(_ exponent: Int, times digit: Int = 1) -> String {
        "\(digit)" + String(repeating: "0", count: exponent)
    }

    @Test(arguments: [
        ("20000000000000000000", "100000000000000000000"),
        ("99999999999999999999999", "100000000000000000000000000"),
        (power(307, times: 2), power(308)),
        (power(308), power(309)),
        (String(repeating: "0", count: 30) + "7", "12"),
    ])
    func numbersOfAnyLengthOrderTheResultsByTheirValue(smaller: String, larger: String) async throws {
        let titles = try await titlesFound("moon", among: [
            entry("Moon \(larger)", added: 2), entry("Moon \(smaller)", added: 1),
        ])
        #expect(titles == ["Moon \(smaller)", "Moon \(larger)"])
    }

    /// The server compares such numbers as the nearest 64-bit floating-point values, and lists a series before a book
    /// of the same number. From 2^64 on these values are 4096 apart, and a number halfway goes to the even one.
    @Test(arguments: [
        ("18446744073709551616", "18446744073709553664", true),
        ("18446744073709551616", "18446744073709553665", false),
        ("18446744073709555712", "18446744073709557759", true),
        ("18446744073709557759", "18446744073709559808", false),
        ("18446744073709557760", "18446744073709559808", true),
        (power(309), power(310), true),
    ])
    func longNumbersAreTheSameWhenTheyAreForTheServer(smaller: String, larger: String, areSame: Bool) async throws {
        let titles = try await titlesFound("moon", among: [
            entry("Moon \(smaller)", .book, added: 2), entry("Moon \(larger)", .series, added: 1),
        ])
        let inOrder = ["Moon \(smaller)", "Moon \(larger)"]
        #expect(titles == (areSame ? inOrder.reversed() : inOrder))
    }

    /// Titles that differ in case alone count as the same, so the series comes before the book. The final letter orders
    /// before the other, so the capitals are in the title that the wrong one of the two would move.
    @Test(arguments: [("ΟΔΟΣ", "οδος"), ("ΟΔΟΣ 2", "οδος 2"), ("οδοσα", "ΟΔΟΣΑ"), ("οδο σ", "ΟΔΟ Σ")])
    func aCapitalSigmaIsTheSmallLetterOfItsPlaceInTheWord(series: String, book: String) async throws {
        let titles = try await titlesFound("οδο", among: [
            entry(book, .book, added: 2), entry(series, .series, added: 1),
        ])
        #expect(titles == [series, book])
    }

    @Test func anAuthorWhoMatchesBetterThanTheTitleMovesTheSeriesUp() async throws {
        let titles = try await titlesFound("oshi", among: [
            entry("Hoshi", added: 2), entry("Kino - Shiori", added: 1, author: "Oshi"),
        ])
        #expect(titles == ["Kino - Shiori", "Hoshi"])
    }

    // MARK: - What a server has and the device lacks

    @Test(arguments: [
        (OPDSSearchHit.series(OPDSLink(href: URL(string: "https://books.example/series/1")!, title: "Moon Harbour")), "1 series"),
        (.book(OPDSPublication(
            id: "b", title: "Moon Harbour",
            links: [OPDSLink(href: URL(string: "https://books.example/b.epub")!, type: "application/epub+zip", rels: ["http://opds-spec.org/acquisition"])]
        )), "1 book"),
    ])
    func aHitOfAServerIsCountedAsWhatItIs(hit: OPDSSearchHit, summary: String) async throws {
        let store = CatalogStore(database: try DatabaseManager.inMemory())
        let komga = Source(id: "komga", kind: .opds, name: "Komga")
        try store.upsertSources([Self.device, komga])
        try store.upsertCatalog(sourceID: komga.id, series: [
            Series(id: "komga:tide", sourceID: komga.id, title: "Moon Tide"),
        ], volumes: [])
        let request = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)
        await search.run(request, load: {
            try LibrarySearchLookup(scope: .all, sources: [Self.device, komga], libraries: [], catalog: store)
        }, fetch: { _, _ in nil }, fetchOPDS: { _, _ in OPDSSearchAnswer(hits: [hit], savedSeriesIDs: [:]) })

        let page = search.presentation(for: request)
        #expect(BrowseLabelFormatter.gridCountSummary(ofKinds: page.serverHits.map(\.itemKind)) == summary)
        // The row says how many it holds, those that the device has and those that it lacks.
        let row = try #require(page.sourceRows(scope: .all, sources: [Self.device, komga])?.first)
        #expect(row.items.map(\.title) == ["Moon Tide"])
        #expect(row.count == 2)
    }

    // MARK: - Searches that fail, and searches from before

    @Test func aLibraryThatCannotBeReadIsNotOneWithoutMatches() async throws {
        let store = CatalogStore(database: try DatabaseManager.inMemory())
        try store.upsertSources([Self.device])
        try store.upsertCatalog(sourceID: Self.device.id, series: [entry("Moon Tide", added: 1)], volumes: [])
        let search = LibrarySearch(debounce: .zero)
        func run(_ request: LibrarySearch.Request, fails: Bool) async -> LibrarySearch.Presentation {
            await search.run(request, load: {
                if fails { throw CocoaError(.fileReadCorruptFile) }
                return try LibrarySearchLookup(scope: .all, sources: [Self.device], libraries: [], catalog: store)
            }, fetch: { _, _ in nil })
            return search.presentation(for: request)
        }

        let before = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        #expect(await run(before, fails: false).items.map(\.title) == ["Moon Tide"])

        let request = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 1)
        let failed = await run(request, fails: true)
        #expect(!failed.hasResults && !failed.isSearching)
        #expect(failed.emptyState() == .searchUnavailable(query: "moon"))

        #expect(await run(request, fails: false).items.map(\.title) == ["Moon Tide"])
    }

    @Test func onlyTheLatestSearchesAreKeptWithoutAskingTheServerAgain() async throws {
        let store = CatalogStore(database: try DatabaseManager.inMemory())
        let server = Source(id: "home", kind: .taiyaku, name: "Home")
        try store.upsertSources([server])
        let asked = AskedQueries()
        let search = LibrarySearch(debounce: .zero)
        func run(_ query: String) async {
            await search.run(.init(query: query, scope: .all, dataVersion: 0), load: {
                try LibrarySearchLookup(scope: .all, sources: [server], libraries: [], catalog: store)
            }, fetch: { _, query in
                await asked.note(query)
                return TaiyakuLibraryGridDTO(series: [], unfiled: [], searchVersion: 2)
            })
        }
        let queries = (1...60).map { "moon \($0)" }
        for query in queries { await run(query) }

        await run(queries[58])
        await run(queries[0])
        let counts = await asked.counts
        #expect(counts[queries[58]] == 1)
        #expect(counts[queries[0]] == 2)
    }
}
