import CoreModels
import Foundation
import OPDSClient
import Storage
import Testing
@testable import AppUI

/// The search of a source that is browsed live, which its server answers.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct LiveCatalogSearchTests {
    // MARK: - The answer

    @Test("The answer is shown whole")
    func wholeAnswer() async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.server["/search?query=moon"] = .feed(CatalogServer.feed(
            volumes: [CatalogServer.volume("Moon 1")],
            links: [
                ("Moon Shelf", "/opds/v2/collections/C1"), ("Moon Order", "/opds/v2/readlists/R1"),
                ("Moon", "/opds/v2/series/S1"),
            ]
        ))
        let search = shelf.search()

        await search.run("moon")

        let results = try #require(search.results)
        #expect(results.navigation.map(\.title) == ["Moon Shelf", "Moon Order", "Moon"])
        #expect(results.publications.map(\.title) == ["Moon 1"])
        #expect(!results.isRoot && results.tabs.isEmpty)
        #expect(!search.isSearching)
        #expect(search.errorMessage == nil)
        let hits = try await shelf.environment.searchOPDS(sourceID: shelf.source.id, query: "moon")?.hits
        #expect(hits?.count == 2)
    }

    @Test("The answer to an earlier query changes nothing")
    func lateAnswer() async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.serveAnswers(["moon", "star"])
        let gate = shelf.server.hold("/search?query=moon")
        defer { gate.open() }
        let search = shelf.search()
        let first = RefreshUnderWay { await search.run("moon") }
        await gate.reached()
        #expect(search.isSearching)
        #expect(search.contents(for: "moon") == .waiting)

        await search.run("star")
        #expect(search.titles == ["star"])
        gate.open()
        _ = try await first.end()

        #expect(search.titles == ["star"])
        #expect(!search.isSearching)
    }

    @Test("Another query ends the request of the one before", arguments: ["star", ""])
    func anotherQuery(next: String) async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.serveAnswers(["moon", "star"])
        let gate = shelf.server.hold("/search?query=moon")
        defer { gate.open() }
        let search = shelf.search()
        let first = RefreshUnderWay { await search.run("moon") }
        await gate.reached()
        #expect(shelf.server.requestsEndedEarly.isEmpty)

        await search.run(next)
        try await eventually("The request goes on") { !shelf.server.requestsEndedEarly.isEmpty }
        _ = try await first.end()

        #expect(shelf.server.requestsEndedEarly.map(\.url) == [shelf.server.url("/search?query=moon")])
        #expect(search.titles == (next.isEmpty ? nil : [next]))
        #expect(search.errorMessage == nil)
        #expect(!search.isSearching)
    }

    @Test("What was found stands until the next answer, and only the last of several queries is asked")
    func typing() async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.serveAnswers(["m", "mo", "moon"])
        let pauses = HeldWaits()
        let search = shelf.search(pause: pauses.sleep)
        let first = RefreshUnderWay { await search.run("m") }
        try await eventually("The first search does not wait for a pause") { pauses.asked.count == 1 }
        pauses.end()
        _ = try await first.end()
        let gate = shelf.server.hold("/search?query=moon")
        defer { gate.open() }

        let overtaken = RefreshUnderWay { await search.run("mo") }
        try await eventually("The second search does not wait for a pause") { pauses.asked.count == 2 }
        let last = RefreshUnderWay { await search.run("moon") }
        try await eventually("The last search does not wait for a pause") { pauses.asked.count == 3 }
        pauses.end()
        await gate.reached()
        #expect(search.titles == ["m"])
        #expect(search.contents(for: "moon") == search.results.map(LiveCatalogSearch.AnswerState.answer))
        gate.open()
        _ = try await overtaken.end()
        _ = try await last.end()

        #expect(search.titles == ["moon"])
        #expect(shelf.queriesAsked == ["m", "moon"])
    }

    @Test("The answer goes on with Load More")
    func loadMore() async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.server["/search?query=moon"] = .feed(CatalogServer.volumes(["a"], next: "/search?query=moon&page=2"))
        shelf.server["/search?query=moon&page=2"] = .feed(CatalogServer.volumes(["b"]))
        let search = shelf.search()
        await search.run("moon")
        #expect(search.results?.nextPageURL != nil)

        await search.results?.loadMore()

        #expect(search.titles == ["a", "b"])
        #expect(search.results?.nextPageURL == nil)
    }

    @Test("A search that fails has a message, and the next one clears it")
    func failure() async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.serveAnswers(["moon", "star"])
        let search = shelf.search()
        await search.run("moon")
        shelf.server["/search?query=star"] = .status(500)

        await search.run("star")
        let message = try #require(search.errorMessage)
        #expect(search.results == nil)
        #expect(!search.isSearching)
        #expect(search.contents(for: "star") == .failed(message))

        // Try Again asks for the same words.
        shelf.serveAnswers(["star"])
        await search.run("star")
        #expect(search.errorMessage == nil)
        #expect(search.titles == ["star"])
    }

    @Test("The first list is shown while nothing is searched, and not while a search of everything covers the page")
    func firstListAndSearch() async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.serveAnswers(["moon"])
        shelf.server["/search?query=star"] = .status(500)
        let catalog = try #require(LiveCatalog(environment: shelf.environment, source: shelf.source))
        #expect(catalog.showsFirstList(for: ""))
        #expect(!catalog.showsFirstList(for: nil))

        let gate = shelf.server.hold("/search?query=moon")
        defer { gate.open() }
        let search = RefreshUnderWay { await catalog.search.run("moon") }
        await gate.reached()
        #expect(!catalog.showsFirstList(for: "moon"))
        #expect(!catalog.showsFirstList(for: nil))
        gate.open()
        _ = try await search.end()
        #expect(!catalog.showsFirstList(for: "moon"))
        #expect(!catalog.showsFirstList(for: nil))
        // Before the search has taken note that the words are gone.
        #expect(catalog.showsFirstList(for: ""))

        await catalog.search.run("star")
        #expect(catalog.search.errorMessage != nil)
        #expect(!catalog.showsFirstList(for: "star"))
        #expect(!catalog.showsFirstList(for: nil))
    }

    @Test("An empty query clears the results and asks nothing", arguments: ["", "  "])
    func emptyQuery(query: String) async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.serveAnswers(["moon"])
        let search = shelf.search()
        await search.run("moon")
        let asked = shelf.server.requests.count

        await search.run(query)
        #expect(search.results == nil)
        #expect(search.contents(for: "") == nil)
        #expect(!search.isSearching)

        shelf.server["/search?query=moon"] = .status(500)
        await search.run("moon")
        #expect(search.errorMessage != nil)
        await search.run(query)
        #expect(search.errorMessage == nil)
        #expect(shelf.server.requests.count == asked + 1)
    }

    @Test("A query that is answered is not asked again, as after a look at a book")
    func answeredQuery() async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.serveAnswers(["moon", "moons"])
        let search = shelf.search()
        await search.run("moon")
        let results = try #require(search.results)

        await search.run("moon ")
        #expect(search.results === results)

        // A letter more, which is deleted before the server has answered.
        let gate = shelf.server.hold("/search?query=moons")
        defer { gate.open() }
        let overtaken = RefreshUnderWay { await search.run("moons") }
        await gate.reached()
        await search.run("moon")
        #expect(!search.isSearching)
        gate.open()
        _ = try await overtaken.end()
        #expect(search.results === results)
        #expect(shelf.queriesAsked == ["moon", "moons"])
    }

    enum Waiting: CaseIterable { case first, second }

    @Test(
        "A search that several wait for is one request, and goes on when some of them are cancelled",
        arguments: [[], [.first], [.second], [.first, .second]] as [[Waiting]]
    )
    func searchUnderWay(cancelled: [Waiting]) async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.serveAnswers(["moon"])
        let search = shelf.search()
        let gate = shelf.server.hold("/search?query=moon")
        defer { gate.open() }
        let first = Task { await search.run("moon") }
        await gate.reached()
        let second = Task { await search.run("moon ") }
        try await Task.sleep(for: .milliseconds(50))

        for waiting in cancelled { (waiting == .first ? first : second).cancel() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(search.isSearching)
        #expect(shelf.server.requestsEndedEarly.isEmpty)
        gate.open()

        try await eventually("The search does not end") { !search.isSearching }
        #expect(search.titles == ["moon"])
        #expect(shelf.queriesAsked == ["moon"])
    }

    @Test(
        "A search that the system ends is a failure, so that it can be tried again",
        arguments: ["/search?query=moon", "/opds"]
    )
    func searchThatTheSystemEnds(path: String) async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.server[path] = .failure(.cancelled)
        let search = shelf.search()
        await search.run("moon")
        #expect(search.errorMessage != nil)
        #expect(!search.isSearching)
    }

    // MARK: - How the server is searched

    @Test("A server with an OpenSearch file is read for it once")
    func openSearchFile() async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot(search: #"{"rel":"search","href":"/osd","type":"application/opensearchdescription+xml"}"#)
        shelf.server["/osd"] = .page(
            """
            <OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
            <Url type="application/opds+json" template="/search?query={searchTerms}"/></OpenSearchDescription>
            """,
            type: "application/opensearchdescription+xml"
        )
        shelf.serveAnswers(["moon", "star"])
        let catalog = try #require(LiveCatalog(environment: shelf.environment, source: shelf.source))
        await catalog.root.loadIfNeeded()

        for query in ["moon", "star"] {
            await catalog.search.run(query)
            #expect(catalog.search.titles == [query])
        }

        #expect(shelf.server.requestCount(for: "/osd") == 1)
        #expect(shelf.server.requestCount(for: "/opds") == 1)
    }

    @Test(
        "A search address that is gone is looked for again by the next search, for which the field stays",
        arguments: [404, 410]
    )
    func goneAddress(status: Int) async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.environment.selectedLibraryScope = .source(sourceID: shelf.source.id)
        await shelf.show()
        shelf.server["/search?query=moon"] = .status(status)
        shelf.environment.librarySearchText = "moon"
        await shelf.show()
        #expect(shelf.catalog?.search.errorMessage != nil)
        #expect(shelf.environment.opdsSearchSupport.isEmpty)
        #expect(shelf.page.hasField)
        #expect(shelf.page.liveQuery == "moon")
        #expect(!shelf.page.runsLibrarySearch)

        shelf.serveRoot(search: LiveShelf.searchLink.replacingOccurrences(of: "/search", with: "/find"))
        shelf.server["/find?query=moon"] = .feed(CatalogServer.volumes(["moon"]))
        await shelf.show()
        #expect(shelf.catalog?.search.titles == ["moon"])
        #expect(shelf.server.requestCount(for: "/opds") == 2)
    }

    @Test(
        "A source that has a search is chosen with the words after a search of All found the address gone",
        arguments: [404, 410], [true, false]
    )
    func goneAddressInAll(status: Int, hasSearch: Bool) async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot(search: hasSearch ? LiveShelf.searchLink : nil)
        shelf.environment.selectedLibraryScope = .source(sourceID: shelf.source.id)
        await shelf.show()
        #expect(shelf.page.hasField == hasSearch)
        shelf.server["/search?query=moon"] = .status(status)

        // The list stays as it is while All is searched.
        shelf.environment.selectedLibraryScope = .all
        shelf.environment.librarySearchText = "moon"
        await shelf.show()
        #expect(shelf.environment.opdsSearchSupport[shelf.source.id] == (hasSearch ? nil : OPDSSearchSupport.none))
        shelf.environment.selectedLibraryScope = .source(sourceID: shelf.source.id)

        #expect(shelf.page.hasField == hasSearch)
        #expect(shelf.environment.librarySearchText == (hasSearch ? "moon" : ""))
        #expect(shelf.page.liveQuery == (hasSearch ? "moon" : ""))

        // Of the server after an edit nothing is known.
        try await shelf.rename()
        #expect(!shelf.page.hasField)
    }

    @Test("The field and the words stay when the server's OpenSearch file is gone", arguments: [404, 410])
    func goneSearchFile(status: Int) async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot(search: #"{"rel":"search","href":"/osd","type":"application/opensearchdescription+xml"}"#)
        shelf.server["/osd"] = .status(status)
        shelf.environment.selectedLibraryScope = .source(sourceID: shelf.source.id)
        await shelf.show()
        shelf.environment.librarySearchText = "moon"
        await shelf.show()

        #expect(shelf.catalog?.search.errorMessage != nil)
        #expect(shelf.environment.opdsSearchSupport.isEmpty)
        #expect(shelf.page.hasField)
        #expect(shelf.page.liveQuery == "moon")
    }

    @Test("A server that was never known to have a search is chosen without the words when its first list is gone")
    func goneFirstList() async throws {
        let shelf = try await LiveShelf()
        shelf.server["/opds"] = .status(404)
        shelf.environment.librarySearchText = "moon"
        await shelf.show()
        #expect(shelf.server.requestCount(for: "/opds") == 1)

        shelf.environment.selectedLibraryScope = .source(sourceID: shelf.source.id)
        #expect(!shelf.page.hasField)
        #expect(shelf.environment.librarySearchText.isEmpty)
    }

    @Test("A pull on an answer whose address is gone keeps it, and the next search looks for the address again",
          arguments: [404, 410, 500])
    func pullOnAGoneAnswer(status: Int) async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.serveAnswers(["moon"])
        shelf.environment.selectedLibraryScope = .source(sourceID: shelf.source.id)
        await shelf.show()
        shelf.environment.librarySearchText = "moon"
        await shelf.show()
        let search = try #require(shelf.catalog?.search)
        await search.reload()
        #expect(shelf.queriesAsked == ["moon", "moon"])
        #expect(shelf.environment.opdsSearchSupport[shelf.source.id]?.canSearch == true)

        shelf.server["/search?query=moon"] = .status(status)
        await search.reload()

        #expect(search.titles == ["moon"])
        #expect(search.results?.statusMessage != nil)
        #expect(shelf.page.hasField)

        // Only a server that has nothing there any more is read again for its address.
        shelf.serveRoot(search: LiveShelf.searchLink.replacingOccurrences(of: "/search", with: "/find"))
        for path in ["/search", "/find"] {
            shelf.server["\(path)?query=star"] = .feed(CatalogServer.volumes([path]))
        }
        shelf.environment.librarySearchText = "star"
        await shelf.show()
        #expect(search.titles == [status == 500 ? "/search" : "/find"])
        #expect(shelf.server.requestCount(for: "/opds") == (status == 500 ? 1 : 2))
    }

    @Test("A server that has no search any more ends the search")
    func searchIsGone() async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.environment.selectedLibraryScope = .source(sourceID: shelf.source.id)
        await shelf.show()
        shelf.environment.librarySearchText = "moon"
        await shelf.show()
        #expect(shelf.page.hasField)

        shelf.serveRoot(search: nil)
        await shelf.show()

        #expect(shelf.environment.librarySearchText.isEmpty)
        #expect(!shelf.page.hasField)
        #expect(shelf.catalog?.search.contents(for: shelf.page.liveQuery) == nil)
    }

    // MARK: - The query of Library

    @Test("The query of All goes to the live source that is chosen")
    func queryOfAll() async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.serveAnswers(["moon"])
        await LiveCatalog(environment: shelf.environment, source: shelf.source)?.root.loadIfNeeded()
        shelf.environment.librarySearchText = "moon"

        shelf.environment.selectedLibraryScope = .source(sourceID: shelf.source.id)
        await shelf.show()
        #expect(shelf.environment.librarySearchText == "moon")
        #expect(shelf.page.hasField)
        #expect(shelf.page.request.query.isEmpty)
        #expect(shelf.catalog?.search.titles == ["moon"])
        #expect(shelf.queriesAsked == ["moon"])

        // Widened to All, and back to what is there already.
        shelf.environment.searchAllLibraries = true
        #expect(shelf.page.request == shelf.environment.librarySearchRequest)
        #expect(shelf.page.liveQuery.isEmpty)
        shelf.environment.searchAllLibraries = false
        await shelf.show()
        #expect(shelf.environment.librarySearchText == "moon")
        #expect(shelf.catalog?.search.titles == ["moon"])
        #expect(shelf.queriesAsked == ["moon"])
    }

    enum Unsearchable: CaseIterable {
        case hasNoSearch, isNotKnown
    }

    @Test("One without a search is chosen without the query", arguments: Unsearchable.allCases, [false, true])
    func queryOfAllWithoutASearch(source: Unsearchable, isNarrowed: Bool) async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot(search: nil)
        if source == .hasNoSearch {
            await LiveCatalog(environment: shelf.environment, source: shelf.source)?.root.loadIfNeeded()
        }
        let asked = shelf.server.requests.count
        if isNarrowed { shelf.environment.selectedLibraryScope = .source(sourceID: shelf.source.id) }
        shelf.environment.searchAllLibraries = isNarrowed
        shelf.environment.librarySearchText = "moon"

        if isNarrowed {
            shelf.environment.searchAllLibraries = false
        } else {
            shelf.environment.selectedLibraryScope = .source(sourceID: shelf.source.id)
        }
        #expect(shelf.environment.librarySearchText.isEmpty)
        #expect(!shelf.page.hasField)
        await shelf.show()

        #expect(shelf.queriesAsked.isEmpty)
        #expect(shelf.server.requests.count == asked + 1)
    }

    @Test("A widened search goes on in the source that is chosen next, whatever the one before can do")
    func narrowedToAnotherSource() async throws {
        let shelf = try await LiveShelf()
        let other = try await shelf.environment.saveSource(
            kind: .opds, name: "Usual", baseURL: CatalogServer().url("/opds"), sourceCredentials: nil
        )
        // Its server is not known to have a search, so its page would end this one.
        shelf.environment.selectedLibraryScope = .source(sourceID: shelf.source.id)
        shelf.environment.searchAllLibraries = true
        shelf.environment.librarySearchText = "moon"

        shelf.environment.narrowSearch(to: .source(sourceID: other.id))

        #expect(shelf.environment.displayedLibraryScope == .source(sourceID: other.id))
        #expect(shelf.environment.librarySearchText == "moon")
        #expect(shelf.page.runsLibrarySearch)
    }

    @Test("Choosing a source that is not live keeps the query")
    func usualSource() async throws {
        let shelf = try await LiveShelf(isLive: false)
        shelf.environment.librarySearchText = "moon"
        shelf.environment.selectedLibraryScope = .source(sourceID: shelf.source.id)
        #expect(shelf.environment.librarySearchText == "moon")
        shelf.environment.searchAllLibraries = true
        shelf.environment.searchAllLibraries = false
        #expect(shelf.environment.librarySearchText == "moon")
        #expect(shelf.page.hasField)
        #expect(shelf.page.request == shelf.environment.librarySearchRequest)
        #expect(shelf.page.liveQuery.isEmpty)
    }

    @Test("All still asks a live source")
    func searchOfAll() async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.server["/search?query=moon"] = .feed(CatalogServer.feed(volumes: [CatalogServer.epub("moon")]))
        shelf.environment.librarySearchText = "moon"

        await shelf.show()

        let found = shelf.environment.librarySearch.presentation(for: shelf.page.request)
        #expect(found.serverHits.map(\.title) == ["moon"])
        #expect(found.serverHits.map(\.sourceID) == [shelf.source.id])
        #expect(shelf.queriesAsked == ["moon"])
    }

    // MARK: - An edit of the source

    @Test(
        "A query that is shown waits after an edit for the new first list, and is asked once then",
        arguments: [true, false]
    )
    func queryAfterAnEdit(hasSearch: Bool) async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        shelf.serveAnswers(["moon"])
        shelf.environment.selectedLibraryScope = .source(sourceID: shelf.source.id)
        await shelf.show()
        shelf.environment.librarySearchText = "moon"
        await shelf.show()
        let before = try #require(shelf.catalog)
        #expect(before.search.results != nil)
        if !hasSearch { shelf.serveRoot(search: nil) }

        try await shelf.rename()
        #expect(!shelf.page.hasField)
        #expect(shelf.page.liveQuery.isEmpty)
        #expect(shelf.catalog !== before)
        #expect(shelf.catalog?.search.results == nil)
        await shelf.show()
        #expect(shelf.page.hasField == hasSearch)
        #expect(shelf.environment.librarySearchText == (hasSearch ? "moon" : ""))
        await shelf.show()

        #expect(shelf.catalog?.search.titles == (hasSearch ? ["moon"] : nil))
        #expect(shelf.server.requestCount(for: "/opds") == 2)
        #expect(shelf.queriesAsked == (hasSearch ? ["moon", "moon"] : ["moon"]))
    }

    @Test("A search from before an edit does not ask the server after it")
    func searchFromBeforeAnEdit() async throws {
        let shelf = try await LiveShelf()
        shelf.serveRoot()
        let pauses = HeldWaits()
        let search = shelf.search(pause: pauses.sleep)
        let overtaken = RefreshUnderWay { await search.run("moon") }
        try await eventually("The search does not wait for a pause") { pauses.asked.count == 1 }

        try await shelf.rename()
        pauses.end()
        _ = try await overtaken.end()

        #expect(shelf.server.requests.isEmpty)
        #expect(search.contents(for: "moon") == .waiting)
    }
}

/// A source that is browsed live, and Library's page of it.
@MainActor
private struct LiveShelf {
    static let searchLink =
        #"{"rel":"search","href":"/search{?query}","templated":true,"type":"application/opds+json"}"#

    let server = CatalogServer()
    let environment: AppEnvironment
    let source: Source
    private let kept = KeptLiveCatalog()

    init(isLive: Bool = true) async throws {
        environment = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            credentials: InMemoryCredentialProvider(),
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test.\(UUID().uuidString)"),
            urlSession: CatalogServer.session()
        )
        environment.opdsCrawlPatience = .withoutPauses
        source = try await environment.saveSource(
            kind: .opds, name: "Komga", baseURL: server.url("/opds"),
            sourceCredentials: .basic(username: "reader", password: "hunter2"), browsesLive: isLive
        )
    }

    func rename() async throws {
        _ = try await environment.saveSource(
            existingID: source.id, kind: .opds, name: "Shelf", baseURL: source.baseURL,
            sourceCredentials: nil, replaceCredentials: false
        )
    }

    func serveRoot(search link: String? = Self.searchLink) {
        server["/opds"] = .feed(
            #"{"metadata":{"title":"Shelf"},"links":[\#(link ?? "")],"publications":[\#(CatalogServer.volume("a"))]}"#
        )
    }

    /// Answers each query with a book of that name.
    func serveAnswers(_ queries: [String]) {
        for query in queries {
            server["/search?query=\(query)"] = .feed(CatalogServer.volumes([query]))
        }
    }

    var queriesAsked: [String] {
        server.requests.compactMap { request in
            guard let url = request.url, url.path == "/search" else { return nil }
            return url.query?.replacingOccurrences(of: "query=", with: "")
        }
    }

    func search(pause: @escaping @Sendable (Duration) async throws -> Void = { _ in }) -> LiveCatalogSearch {
        LiveCatalogSearch(environment: environment, source: source, pause: pause)
    }

    var catalog: LiveCatalog? { kept.onScreen(in: environment) }
    var page: SearchOfPage { environment.searchOfPage() }

    /// Runs what the page begins when it is drawn as things are now.
    func show() async {
        let (catalog, page) = (catalog, page)
        if page.runsLibrarySearch {
            await environment.librarySearch.run(page.request, load: {
                [scope = page.request.scope, sources = environment.sources, catalog = environment.catalogStore] in
                try LibrarySearchLookup(scope: scope, sources: sources, libraries: [], catalog: catalog)
            }, fetch: { _, _ in nil }, fetchOPDS: { [environment] sourceID, query in
                try await environment.searchOPDS(sourceID: sourceID, query: query)
            })
        }
        await catalog?.root.loadIfNeeded()
        await catalog?.search.run(page.liveQuery)
    }
}

extension LiveCatalogSearch.AnswerState: Equatable {
    public static func == (one: Self, other: Self) -> Bool {
        switch (one, other) {
        case (.waiting, .waiting): true
        case (.failed(let message), .failed(let otherMessage)): message == otherMessage
        case (.answer(let page), .answer(let otherPage)): page === otherPage
        default: false
        }
    }
}

extension LiveCatalogSearch {
    /// The books that are shown. Nil without an answer.
    fileprivate var titles: [String]? { results?.publications.map(\.title) }
}
