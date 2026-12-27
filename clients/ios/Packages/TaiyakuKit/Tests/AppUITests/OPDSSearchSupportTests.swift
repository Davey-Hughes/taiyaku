import CoreModels
import Foundation
import OPDSClient
import Storage
import Testing
@testable import AppUI

@MainActor
struct OPDSSearchSupportTests {
    @Test("A refresh learns how the server is searched, and the next launch knows it")
    func refreshLearnsTheSearch() async throws {
        let library = try await OPDSLibrary()
        library.serveSearchable()
        try await library.refresh()
        let expected = [library.source.id: library.template]
        #expect(library.environment.opdsSearchSupport == expected)

        let relaunched = AppEnvironment(database: library.environment.database, userDefaults: library.defaults)
        #expect(relaunched.opdsSearchSupport == expected)
    }

    @Test("A search learns it when no refresh has, and only once")
    func searchLearnsItWithoutARefresh() async throws {
        let library = try await OPDSLibrary()
        library.serveSearchable()
        library.server["/search?query=moon"] = .feed(CatalogServer.volumes(["moon"]))

        for _ in 1...2 {
            let answer = try #require(try await library.search("moon"))
            #expect(answer.publicationIDs == ["moon"])
        }
        #expect(library.server.requestCount(for: "/opds") == 1)
        #expect(library.environment.opdsSearchSupport == [library.source.id: library.template])
    }

    @Test("A server without a search gives no answer and no error, and is asked once")
    func noSearchIsNoError() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a"])

        #expect(try await library.search("a")?.hits == nil)
        #expect(library.environment.opdsSearchSupport == [library.source.id: OPDSSearchSupport.none])
        let asked = library.server.requests.count
        #expect(try await library.search("b")?.hits == nil)
        #expect(library.server.requests.count == asked)
    }

    @Test("An OpenSearch file is read once, and the address it names is stored in its place")
    func descriptionIsReadOnce() async throws {
        let library = try await OPDSLibrary()
        library.serveDescribed()
        try await library.refresh()
        #expect(library.environment.opdsSearchSupport == [library.source.id: .description(library.server.url("/osd"))])

        library.server["/osd"] = .page(#"""
        <OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
         <Url type="application/atom+xml" template="/find?q={searchTerms}"/>
        </OpenSearchDescription>
        """#, type: "application/opensearchdescription+xml")
        library.server["/find?q=moon"] = .feed(CatalogServer.volumes(["moon"]))
        for _ in 1...2 {
            let answer = try #require(try await library.search("moon"))
            #expect(answer.publicationIDs == ["moon"])
        }
        #expect(library.server.requestCount(for: "/osd") == 1)
        #expect(library.environment.opdsSearchSupport == [
            library.source.id: .template("\(library.server.url("/find"))?q={searchTerms}"),
        ])
    }

    @Test("An edit and a removal clear what was learned")
    func editAndRemovalClearIt() async throws {
        let library = try await OPDSLibrary()
        library.serveSearchable()
        try await library.refresh()
        try await library.edit(path: "/opds")
        #expect(library.environment.opdsSearchSupport.isEmpty)

        try await library.refresh()
        #expect(!library.environment.opdsSearchSupport.isEmpty)
        try library.environment.deleteSource(library.source)
        #expect(library.environment.opdsSearchSupport.isEmpty)
    }

    @Test(
        "A search that an edit or a removal overtakes stores nothing and gives no answer",
        arguments: [false, true], [false, true]
    )
    func overtakenWhileLearning(isRemoved: Bool, hasSearch: Bool) async throws {
        let library = try await OPDSLibrary()
        if hasSearch {
            library.serveSearchable()
        } else {
            library.serveSeries(["a"])
        }
        library.server["/search?query=moon"] = .feed(CatalogServer.volumes(["moon"]))
        let gate = library.server.hold("/opds")
        let search = Task { try await library.search("moon") }
        await gate.reached()

        if isRemoved {
            try library.environment.deleteSource(library.source)
        } else {
            try await library.edit(path: "/opds")
        }
        gate.open()
        await #expect(throws: CancellationError.self) { try await search.value }
        #expect(library.environment.opdsSearchSupport.isEmpty)
    }

    @Test("A search from before an edit does not clear what was learned after it")
    func overtakenByAGoneAddress() async throws {
        let library = try await OPDSLibrary()
        library.serveSearchable()
        try await library.refresh()
        let gate = library.server.hold("/search?query=moon")
        let search = Task { try await library.search("moon") }
        await gate.reached()

        try await library.edit(path: "/opds")
        try await library.refresh()
        gate.open()
        await #expect(throws: CancellationError.self) { try await search.value }
        #expect(library.environment.opdsSearchSupport == [library.source.id: library.template])
    }

    @Test("A search that an edit overtakes is cancelled, also when the saved books cannot be read")
    func overtakenBeforeAFailedLookUp() async throws {
        let library = try await OPDSLibrary()
        library.serveSearchable()
        library.server["/search?query=moon"] = .feed(CatalogServer.volumes(["moon"]))
        try await library.refresh()
        let gate = library.server.hold("/search?query=moon")
        let search = Task { try await library.search("moon") }
        await gate.reached()

        try await library.edit(path: "/opds")
        try await library.environment.database.dbQueue.write { db in
            try db.execute(sql: "ALTER TABLE editions RENAME TO unreadable")
        }
        gate.open()
        await #expect(throws: CancellationError.self) { try await search.value }
    }

    @Test("A search from before a refresh does not clear what the refresh learned")
    func overtakenByARefresh() async throws {
        let library = try await OPDSLibrary()
        library.serveSearchable()
        try await library.refresh()
        let gate = library.server.hold("/search?query=moon")
        let search = Task { try await library.search("moon") }
        await gate.reached()

        library.serve(searchLink: CatalogServer.searchLink.replacingOccurrences(of: "/search", with: "/find"))
        try await library.refresh()
        gate.open()
        await #expect(throws: OPDSError.self) { try await search.value }
        #expect(library.environment.opdsSearchSupport == [
            library.source.id: .template("\(library.server.url("/find")){?query}"),
        ])
    }

    @Test("A search address that is gone is looked up again", arguments: [404, 410])
    func goneAddressIsLookedUpAgain(status: Int) async throws {
        let library = try await OPDSLibrary()
        library.serveSearchable()
        try await library.refresh()
        library.server["/search?query=moon"] = .status(status)
        await #expect(throws: OPDSError.self) { try await library.search("moon") }
        #expect(library.environment.opdsSearchSupport.isEmpty)

        library.server["/search?query=moon"] = .feed(CatalogServer.volumes(["moon"]))
        let asked = library.server.requestCount(for: "/opds")
        _ = try #require(try await library.search("moon"))
        #expect(library.server.requestCount(for: "/opds") == asked + 1)
    }

    @Test("An OpenSearch file that is gone is looked up again", arguments: [404, 410])
    func goneDescriptionIsLookedUpAgain(status: Int) async throws {
        let library = try await OPDSLibrary()
        library.serveDescribed()
        try await library.refresh()
        library.server["/osd"] = .status(status)
        await #expect(throws: OPDSError.self) { try await library.search("moon") }
        #expect(library.environment.opdsSearchSupport.isEmpty)
    }

    @Test("A server that fails keeps what was learned")
    func failingServerKeepsIt() async throws {
        let library = try await OPDSLibrary()
        library.serveSearchable()
        try await library.refresh()
        library.server["/search?query=moon"] = .status(500)
        await #expect(throws: OPDSError.self) { try await library.search("moon") }
        #expect(library.environment.opdsSearchSupport == [library.source.id: library.template])
    }

    @Test("A sign-in page in place of an answer is an error, and keeps what was learned")
    func signInPageThrows() async throws {
        let library = try await OPDSLibrary()
        library.serveSearchable()
        try await library.refresh()
        library.server["/search?query=moon"] = .page("<html><body>Sign in</body></html>", type: "text/html")
        await #expect(throws: OPDSError.self) { try await library.search("moon") }
        #expect(library.environment.opdsSearchSupport == [library.source.id: library.template])
    }

    @Test("A sign-in page in place of the first feed is an error, and leaves the source unchecked")
    func signInPageAsTheFirstFeedThrows() async throws {
        let library = try await OPDSLibrary()
        library.server["/opds"] = .page("<html><body>Sign in</body></html>", type: "text/html")
        await #expect(throws: OPDSError.self) { try await library.search("moon") }
        #expect(library.environment.opdsSearchSupport.isEmpty)
    }

    @Test("A book that is saved names its series")
    func savedBooksNameTheirSeries() async throws {
        let library = try await OPDSLibrary()
        library.serveSearchable()
        try await library.refresh()
        library.server["/search?query=a"] = .feed(CatalogServer.volumes(["a-1", "new"]))

        let answer = try #require(try await library.search("a"))
        #expect(answer.publicationIDs == ["a-1", "new"])
        let saved = try #require(library.series("a")).id
        #expect(answer.savedSeriesIDs == ["a-1": saved])
    }

    @Test("A book that a server move gave another address names its series too")
    func savedBooksNameTheirSeriesAfterAMove() async throws {
        let library = try await MovingLibrary()
        let book = Book(1, "Single")
        library.server.serve([book])
        try await library.refresh()
        let savedSeries = try #require(library.environment.series.first)
        let server = try await library.moveServer()
        let root = """
        {"metadata":{"title":"Feed"},"links":[\(CatalogServer.searchLink)],"publications":[\(book.entry(below: ""))]}
        """
        server["/opds"] = .feed(root)
        server["/search?query=single"] = .feed(root)
        try await library.refresh()

        let answer = try #require(
            try await library.environment.searchOPDS(sourceID: library.source.id, query: "single")
        )
        let id = try #require(answer.publicationIDs.first)
        // Saved under the ID from before the move, so only its listing leads to it.
        let volume = try #require(
            try library.environment.catalogStore.fetchVolumes(seriesID: savedSeries.id, includeEPUB: true).first
        )
        #expect(volume.id != "\(library.source.id):vol:\(id)")
        #expect(answer.savedSeriesIDs == [id: savedSeries.id])
    }
}

extension CatalogServer {
    fileprivate static let searchLink =
        #"{"rel":"search","href":"/search{?query}","templated":true,"type":"application/opds+json"}"#
}

extension OPDSLibrary {
    fileprivate var template: OPDSSearchSupport {
        .template("\(server.url("/search")){?query}")
    }

    /// One series with one volume, below a root that has this search link.
    fileprivate func serve(searchLink: String) {
        serveSeries(["a"])
        server["/opds"] = .feed(#"""
        {"metadata":{"title":"Feed"},"links":[\#(searchLink)],
         "navigation":[{"title":"a","href":"/series/a","type":"application/opds+json"}]}
        """#)
    }

    fileprivate func serveSearchable() {
        serve(searchLink: CatalogServer.searchLink)
    }

    fileprivate func serveDescribed() {
        serve(searchLink: #"{"rel":"search","href":"/osd","type":"application/opensearchdescription+xml"}"#)
    }

    fileprivate func search(_ query: String) async throws -> OPDSSearchAnswer? {
        try await environment.searchOPDS(sourceID: source.id, query: query)
    }

    fileprivate func edit(path: String) async throws {
        _ = try await environment.saveSource(
            existingID: source.id, kind: .opds, name: source.name, baseURL: server.url(path),
            sourceCredentials: nil, replaceCredentials: false
        )
    }
}

extension OPDSSearchAnswer {
    fileprivate var publicationIDs: [String] {
        hits.compactMap { hit in
            guard case .book(let publication) = hit else { return nil }
            return publication.id
        }
    }
}
