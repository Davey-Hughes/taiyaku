#if canImport(UIKit)
import CoreModels
import SwiftUI
import Testing
import TestSupport
import UIKit
@testable import AppUI

/// What the app shows of the sources it has: in the list of Sources, in Info, and in Library when a refresh failed.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct SourceListTests {
    @Test("The list shows each source's address, last result and problem, and its button reads that server alone")
    func listShowsEachSource() async throws {
        let library = try await OPDSLibrary()
        let (_, taiyaku) = try await library.addTaiyakuSource()
        library.server["/opds"] = .status(500)
        taiyaku.listTaiyakuSeries("Harbour")
        let screen = HostedScreen.sources(of: library.environment)
        defer { screen.close() }
        await screen.expectToShow("https://\(library.server.host)")
        #expect(screen.labels().contains("https://\(taiyaku.host)"))

        try await screen.press("Refresh Komga")
        await screen.expectToShow("“Komga” could not be read. Nothing was added.")
        #expect(taiyaku.requests.isEmpty)
        #expect(!screen.labels().contains { $0.hasPrefix("Synced ") })

        let before = library.server.requests.count
        try await screen.press("Refresh Taiyaku")
        await screen.expectToShow("Synced ")
        #expect(taiyaku.requestCount(for: "/api/library/series") == 1)
        #expect(library.server.requests.count == before)
    }

    @Test("Info shows what is known of the server, and Cancel Refresh ends a full read")
    func infoCancelsAFullRead() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["Harbour"])
        try await library.refresh()
        let screen = HostedScreen(
            OPDSSourceInfoView(source: library.source).environment(library.environment), size: HostedScreen.tallSize
        )
        defer { screen.close() }
        await screen.expectToShow("OPDS version, 2.0")
        await screen.expectToShow("Page counts, Yes")

        let gate = library.server.hold("/opds")
        defer { gate.open() }
        try await screen.press("Read Everything")
        await screen.expectToShow("Cancel Refresh")
        #expect(library.environment.isReadingEverything(of: library.source))
        #expect(isDimmed("Read Everything", on: screen) == true)

        try await screen.press("Cancel Refresh")
        await screen.expectToShow("Cancelled ")
        #expect(!library.environment.isRefreshing(library.source))
        #expect(isDimmed("Read Everything", on: screen) == false)
    }

    @Test("Read Everything in Info also reads a series that a refresh leaves out, because nothing in it has changed")
    func infoReadsEverything() async throws {
        let library = try await OPDSLibrary()
        library.serveSeriesWithCounts(["Attic", "Harbour", "Moon"])
        // The second read finds that the counts can be trusted.
        for _ in 1...2 { try await library.refresh() }
        func reads() -> Int { library.server.requestCount(for: "/series/Harbour") }
        try await library.refresh()
        try #require(reads() == 2, "An ordinary refresh reads everything too")
        let screen = HostedScreen(
            OPDSSourceInfoView(source: library.source).environment(library.environment), size: HostedScreen.tallSize
        )
        defer { screen.close() }

        try await screen.press("Read Everything")
        _ = await comes { reads() > 2 }
        #expect(reads() == 3)
    }

    @Test("A failed refresh shows a notice in Library, which Close removes")
    func closeRemovesTheNotice() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["Harbour"])
        try await library.refresh()
        library.server["/opds"] = .status(500)
        await library.environment.refreshSourceReportingError(library.source)
        let screen = HostedScreen(
            NavigationStack { LibraryView() }.environment(library.environment), size: HostedScreen.tallSize
        )
        defer { screen.close() }

        await screen.expectToShow("“Komga” could not be refreshed, The library shown may be out of date.")
        try await screen.press("Close")
        await screen.expectGone("“Komga” could not", beside: "Harbour")
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    private func isDimmed(_ label: String, on screen: HostedScreen) -> Bool? {
        screen.element(label)?.accessibilityTraits.contains(.notEnabled)
    }
}

private extension OPDSLibrary {
    /// A list of these series, with one book in each, that says of each how many books it has.
    func serveSeriesWithCounts(_ names: [String]) {
        server["/opds"] = CatalogServer.atom([CatalogServer.atomList("All Series", "/opds/series")])
        server["/opds/series"] = CatalogServer.atom(names.map { name in
            """
            <entry><title>\(name)</title><id>\(name)</id><content>1 books</content>
             <link rel="subsection" type="application/atom+xml;profile=opds-catalog" href="/series/\(name)"/></entry>
            """
        })
        for name in names { server["/series/\(name)"] = CatalogServer.atom([CatalogServer.atomBook("\(name)-1")]) }
    }
}
#endif
