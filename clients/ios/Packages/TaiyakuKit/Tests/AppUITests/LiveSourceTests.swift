import CoreModels
import Foundation
import Observation
import OPDSClient
import Storage
import Testing
@testable import AppUI

/// A source that is browsed live, whose catalog the app never reads in full.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct LiveSourceTests {
    enum Way: CaseIterable {
        case refreshOfAll, refreshOfItsPage, pullThere, pullInAll, refreshOfTheSource,
             refreshOfTheSourceAsItWas, readingEverythingFromItsRow, returnToTheApp
    }

    private static func environment() throws -> AppEnvironment {
        let environment = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            credentials: InMemoryCredentialProvider(),
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test.\(UUID().uuidString)"),
            urlSession: CatalogServer.session()
        )
        environment.opdsCrawlPatience = .withoutPauses
        return environment
    }

    private static func addSource(
        to environment: AppEnvironment, on server: CatalogServer, browsesLive: Bool
    ) async throws -> Source {
        server.listOPDSSeries(["a"])
        return try await environment.saveSource(
            kind: .opds,
            name: "Komga",
            baseURL: server.url("/opds"),
            sourceCredentials: .basic(username: "reader", password: "hunter2"),
            browsesLive: browsesLive
        )
    }

    @Test("Adding a live source asks its server for nothing")
    func adding() async throws {
        let environment = try Self.environment()
        let server = CatalogServer()
        let source = try await environment.saveAndRefresh {
            try await Self.addSource(to: environment, on: server, browsesLive: true)
        }
        #expect(source.browsesLive)
        #expect(!environment.isRefreshing)
        #expect(!environment.isRefreshing(source))
        #expect(environment.unfinishedFirstReads.isEmpty)
        #expect(server.requests.isEmpty)
    }

    @Test("No refresh reads a live source", arguments: Way.allCases)
    func noRefresh(way: Way) async throws {
        let environment = try Self.environment()
        let server = CatalogServer()
        let source = try await Self.addSource(to: environment, on: server, browsesLive: true)

        let coversShown = environment.coverRefreshToken

        switch way {
        case .refreshOfAll:
            await environment.refresh(scope: .all)
        case .refreshOfItsPage:
            await environment.refresh(scope: .source(sourceID: source.id))
        case .pullThere:
            environment.selectedLibraryScope = .source(sourceID: source.id)
            await environment.refreshCurrentScopeForPull()
        case .pullInAll:
            environment.selectedLibraryScope = .all
            await environment.refreshCurrentScopeForPull()
        case .refreshOfTheSource:
            try await environment.refreshSource(source)
        case .refreshOfTheSourceAsItWas:
            var earlier = source
            earlier.browsesLive = false
            try await environment.refreshSource(earlier)
        case .readingEverythingFromItsRow:
            await environment.refreshForRow(of: source, everything: true)
        case .returnToTheApp:
            await environment.handleForegroundActivation()
        }

        #expect(server.requests.isEmpty)
        // As for a local source, the covers of its page are asked for again.
        if way == .refreshOfItsPage { #expect(environment.coverRefreshToken != coversShown) }
        // A refresh that counts would hold up the next one of the other sources. A caller with the source as it was
        // cannot know that there is nothing to read.
        if way != .refreshOfTheSourceAsItWas { #expect(environment.lastAutoRefreshDate == nil) }
    }

    @Test("A refresh of all still reads the other sources")
    func otherSources() async throws {
        let environment = try Self.environment()
        let (live, other) = (CatalogServer(), CatalogServer())
        _ = try await Self.addSource(to: environment, on: live, browsesLive: true)
        let usual = try await Self.addSource(to: environment, on: other, browsesLive: false)

        await environment.refresh(scope: .all)

        #expect(environment.series.map(\.sourceID) == [usual.id])
        #expect(live.requests.isEmpty)
    }

    @Test("The row of a live source offers no refresh")
    func rowActions() {
        func actions(_ kind: SourceKind, live: Bool = false) -> [Bool] {
            let actions = SourceRowActions(source: Source(id: "a", kind: kind, name: "A", browsesLive: live))
            return [actions.refreshes, actions.readsEverything, actions.showsInfo]
        }
        #expect(actions(.opds, live: true) == [false, false, true])
        #expect(actions(.opds) == [true, true, true])
        #expect(actions(.taiyaku) == [true, false, false])
        #expect(actions(.local) == [false, false, false])
    }

    @Test("The row of a live source says that it is browsed live, also after a refresh of the row")
    func rowLine() async throws {
        let environment = try Self.environment()
        let server = CatalogServer()
        let source = try await Self.addSource(to: environment, on: server, browsesLive: true)
        #expect(environment.rowState(of: source).text == "Browsed live")

        await environment.refreshForRow(of: source)

        #expect(environment.rowState(of: source).text == "Browsed live")
        let mark = environment.connectionTestMark(of: source)
        environment.noteResult(.message("Connected"), of: source, testedSince: mark)
        #expect(environment.rowState(of: source).text == "Connected")
    }

    @Test(
        "The result of a connection test leaves the row once the first list has loaded",
        arguments: ["Connected", "Connection failed: Timed out"], [true, false]
    )
    func resultOfATest(result: String, loads: Bool) async throws {
        let environment = try Self.environment()
        let server = CatalogServer()
        let source = try await Self.addSource(to: environment, on: server, browsesLive: true)
        environment.noteResult(.message(result), of: source, testedSince: environment.connectionTestMark(of: source))
        #expect(environment.rowState(of: source).text == result)

        if !loads { server["/opds"] = .status(500) }
        await LiveCatalog(environment: environment, source: source)?.root.loadIfNeeded()

        #expect(environment.rowState(of: source).text == (loads ? "Browsed live" : result))
    }

    @Test("Only an OPDS source can be browsed live", arguments: [SourceKind.opds, .taiyaku, .local])
    func kinds(kind: SourceKind) async throws {
        let environment = try Self.environment()
        let address = CatalogServer().url("/opds")
        let source = try await environment.saveSource(
            kind: kind, name: "Shelf", baseURL: address, sourceCredentials: nil, browsesLive: true
        )
        #expect(source.browsesLive == (kind == .opds))
    }

    @Test("Info of a live source says that there is nothing to refresh, and names neither it nor its server")
    func info() async throws {
        let environment = try Self.environment()
        let server = CatalogServer()
        let source = try await Self.addSource(to: environment, on: server, browsesLive: true)

        let info = environment.opdsSourceInfo(of: source)

        #expect(info.note != nil)
        #expect(!info.offersReadEverything)
        let report = info.text(app: "1.2 (3)", system: "iOS 27.0")
        #expect(!report.contains(source.name))
        #expect(!report.contains(try #require(server.url("/opds").host)))
    }

    @Test("An edit of a live source's name keeps it live and asks nothing")
    func edit() async throws {
        let environment = try Self.environment()
        let server = CatalogServer()
        let source = try await Self.addSource(to: environment, on: server, browsesLive: true)

        let edited = try await environment.saveAndRefresh {
            try await environment.saveSource(
                existingID: source.id, kind: .opds, name: "Shelf", baseURL: source.baseURL,
                sourceCredentials: nil, replaceCredentials: false
            )
        }

        #expect(edited.name == "Shelf")
        #expect(edited.browsesLive)
        #expect(environment.source(id: source.id)?.browsesLive == true)
        #expect(!environment.isRefreshing)
        #expect(!environment.isRefreshing(edited))
        #expect(environment.unfinishedFirstReads.isEmpty)
        #expect(server.requests.isEmpty)
    }

    // MARK: - Its page in Library

    enum Edit: CaseIterable {
        case name, password, address
    }

    /// Opens a book of the source's first feed, which saves it.
    private static func openBook(
        _ name: String, of source: Source, on server: CatalogServer, in environment: AppEnvironment
    ) async throws {
        server["/opds"] = .feed(CatalogServer.feed(volumes: [CatalogServer.epub(name)]))
        let page = OPDSFeedPage(environment: environment, source: source, url: server.url("/opds"), isRoot: true)
        await page.loadIfNeeded()
        try await environment.openOPDSPublication(try #require(page.publications.first), source: source)
    }

    private static func save(_ edit: Edit, of source: Source, in environment: AppEnvironment) async throws {
        _ = try await environment.saveSource(
            existingID: source.id, kind: .opds, name: edit == .name ? "Shelf" : source.name,
            baseURL: edit == .address ? CatalogServer().url("/opds") : source.baseURL,
            sourceCredentials: edit == .password ? .basic(username: "reader", password: "new") : nil,
            replaceCredentials: edit == .password
        )
    }

    @Test("Library shows the page of a live source, and of no other")
    func sourceOnScreen() async throws {
        let environment = try Self.environment()
        let live = try await Self.addSource(to: environment, on: CatalogServer(), browsesLive: true)
        let usual = try await Self.addSource(to: environment, on: CatalogServer(), browsesLive: false)
        let kept = KeptLiveCatalog()
        #expect(kept.onScreen(in: environment) == nil)

        environment.selectedLibraryScope = .source(sourceID: usual.id)
        #expect(environment.liveSourceOnScreen == nil)
        environment.selectedLibraryScope = .source(sourceID: live.id)
        #expect(environment.liveSourceOnScreen == live)
        let catalog = try #require(kept.onScreen(in: environment))
        #expect(catalog.source == live)

        environment.librarySearchText = "moon"
        environment.searchAllLibraries = true
        #expect(environment.liveSourceOnScreen == nil)
        #expect(kept.onScreen(in: environment) == nil)
        // It stays below the answer, for the way back.
        #expect(kept.chosen(in: environment) === catalog)
        environment.selectedLibraryScope = .source(sourceID: usual.id)
        #expect(kept.chosen(in: environment) == nil)
    }

    @Test("The page counts the series that are saved")
    func savedSeries() async throws {
        let environment = try Self.environment()
        let (server, other) = (CatalogServer(), CatalogServer())
        let source = try await Self.addSource(to: environment, on: server, browsesLive: true)
        let otherSource = try await Self.addSource(to: environment, on: other, browsesLive: true)
        try await Self.openBook("b", of: otherSource, on: other, in: environment)
        #expect(environment.savedSeriesCount(ofSourceID: source.id) == 0)

        try await Self.openBook("a", of: source, on: server, in: environment)

        #expect(environment.savedSeriesCount(ofSourceID: source.id) == 1)
    }

    @Test("A server that cannot be reached leaves the saved row")
    func serverOutOfReach() async throws {
        let environment = try Self.environment()
        let server = CatalogServer()
        let source = try await Self.addSource(to: environment, on: server, browsesLive: true)
        try await Self.openBook("a", of: source, on: server, in: environment)
        environment.selectedLibraryScope = .source(sourceID: source.id)
        server["/opds"] = nil
        server.dropRequests(for: "/opds", count: 8)

        let catalog = try #require(KeptLiveCatalog().onScreen(in: environment))
        await catalog.root.loadIfNeeded()

        let message = try #require(catalog.root.errorMessage)
        #expect(catalog.rows(in: environment) == LiveCatalogRows(savedSeries: 1, below: .failed(message)))
    }

    @Test("The first list is before the person when neither a search, a book nor another app covers it")
    func firstListInView() async throws {
        let environment = try Self.environment()
        let server = CatalogServer()
        let source = try await Self.addSource(to: environment, on: server, browsesLive: true)
        let catalog = try #require(LiveCatalog(environment: environment, source: source))
        func isInView(query: String? = "", isAppActive: Bool = true) -> Bool {
            catalog.isFirstListInView(query: query, isAppActive: isAppActive, in: environment)
        }
        #expect(isInView())
        #expect(!isInView(query: "moon"))
        // A search of everything covers the page.
        #expect(!isInView(query: nil))
        #expect(!isInView(isAppActive: false))

        try await Self.openBook("a", of: source, on: server, in: environment)
        #expect(!isInView())
        environment.activeReaderSession = nil
        #expect(isInView())
    }

    @Test("The saved row does not depend on what comes of the server", arguments: [false, true])
    func rowsOfThePage(isSaved: Bool) async throws {
        let environment = try Self.environment()
        let server = CatalogServer()
        let source = try await Self.addSource(to: environment, on: server, browsesLive: true)
        if isSaved { try await Self.openBook("a", of: source, on: server, in: environment) }
        let savedSeries = isSaved ? 1 : nil
        let group = #"{"metadata":{"title":"New"},"publications":[\#(CatalogServer.volume("b"))]}"#
        let catalog = try #require(LiveCatalog(environment: environment, source: source))
        #expect(catalog.rows(in: environment) == LiveCatalogRows(savedSeries: savedSeries, below: .waiting))

        for (feed, below) in [
            (#"{"metadata":{"title":"Shelf"},"links":[],"publications":[]}"#, .empty),
            (CatalogServer.volumes(["b"]), .list),
            (CatalogServer.navigation(["b"]), .list),
            (#"{"metadata":{"title":"Shelf"},"groups":[\#(group)]}"#, .list),
        ] as [(String, OPDSFeedPage.ListState)] {
            server["/opds"] = .feed(feed)
            await catalog.root.reload()
            #expect(catalog.rows(in: environment) == LiveCatalogRows(savedSeries: savedSeries, below: below))
        }
    }

    @Test("What was typed on another page is not searched on one without the field")
    func typedQuery() async throws {
        let environment = try Self.environment()
        let source = try await Self.addSource(to: environment, on: CatalogServer(), browsesLive: true)
        environment.librarySearchText = "moon"
        let saved = environment.searchOfPage(savedSeriesOf: source.id)
        #expect(!saved.hasField)
        #expect(saved.request.query.isEmpty)
        #expect(saved.request.scope == .source(sourceID: source.id))

        environment.selectedLibraryScope = .source(sourceID: source.id)
        // The server is not known to have a search, so choosing its source ends this one.
        #expect(environment.librarySearchText.isEmpty)
    }

    @Test("Showing a source in Library ends a search of All and changes the tab", arguments: [false, true])
    func showing(isAlreadyChosen: Bool) async throws {
        let environment = try Self.environment()
        let source = try await Self.addSource(to: environment, on: CatalogServer(), browsesLive: true)
        environment.selectedLibraryScope = isAlreadyChosen ? .source(sourceID: source.id) : .all
        environment.librarySearchText = "moon"
        environment.searchAllLibraries = isAlreadyChosen
        environment.selectedTab = .sources
        let showings = environment.libraryShowings

        environment.showInLibrary(source)

        #expect(environment.liveSourceOnScreen == source)
        #expect(environment.librarySearchText.isEmpty)
        #expect(environment.selectedDestination == .library(.source(sourceID: source.id)))
        // What is open on top of Library closes also when the source was chosen before.
        #expect(environment.libraryShowings != showings)
    }

    @Test("A page is made anew after an edit of its source, and kept otherwise", arguments: Edit.allCases)
    func pageAfterAnEdit(edit: Edit) async throws {
        let environment = try Self.environment()
        let server = CatalogServer()
        let source = try await Self.addSource(to: environment, on: server, browsesLive: true)
        environment.selectedLibraryScope = .source(sourceID: source.id)
        let kept = KeptLiveCatalog()
        let first = try #require(kept.onScreen(in: environment))

        try await Self.openBook("a", of: source, on: server, in: environment)
        #expect(kept.onScreen(in: environment) === first)
        environment.selectedLibraryScope = .all
        #expect(kept.onScreen(in: environment) == nil)
        environment.selectedLibraryScope = .source(sourceID: source.id)
        #expect(kept.onScreen(in: environment) === first)

        try await Self.save(edit, of: source, in: environment)
        let second = try #require(kept.onScreen(in: environment))
        #expect(second !== first)
        #expect(second.root !== first.root)
        #expect(second.source == environment.source(id: source.id))
        #expect(second.root.activeURL == second.source.baseURL)
        #expect(kept.onScreen(in: environment) === second)
    }

    @Test("A live source without an address has no page")
    func pageWithoutAnAddress() throws {
        let environment = try Self.environment()
        let source = Source(id: "shelf", kind: .opds, name: "Shelf", browsesLive: true)
        try environment.catalogStore.upsertSources([source])
        environment.reloadFromStore()
        environment.selectedLibraryScope = .source(sourceID: source.id)
        #expect(LiveCatalog(environment: environment, source: source) == nil)
        #expect(KeptLiveCatalog().onScreen(in: environment) == nil)
    }

    @Test("Another live source has a page of its own")
    func pageOfAnotherSource() async throws {
        let environment = try Self.environment()
        let kept = KeptLiveCatalog()
        for _ in 0..<2 {
            let source = try await Self.addSource(to: environment, on: CatalogServer(), browsesLive: true)
            environment.selectedLibraryScope = .source(sourceID: source.id)
            #expect(kept.onScreen(in: environment)?.source == source)
        }
    }

    @Test("After a new name the page tells the search and the version of its server again")
    func serverIsKnownAgain() async throws {
        let environment = try Self.environment()
        let server = CatalogServer()
        let source = try await Self.addSource(to: environment, on: server, browsesLive: true)
        server["/opds"] = .feed(#"""
        {"metadata":{"title":"Shelf"},"publications":[],
         "links":[{"rel":"search","href":"/search{?query}","type":"application/opds+json","templated":true}]}
        """#)
        environment.selectedLibraryScope = .source(sourceID: source.id)
        let kept = KeptLiveCatalog()
        await kept.onScreen(in: environment)?.root.loadIfNeeded()
        let search = try #require(environment.opdsSearchSupport[source.id])

        try await Self.save(.name, of: source, in: environment)
        #expect(environment.opdsSearchSupport.isEmpty)
        await kept.onScreen(in: environment)?.root.loadIfNeeded()

        #expect(environment.opdsSearchSupport == [source.id: search])
        #expect(environment.opdsVersions == [source.id: .v2])
    }

    @Test("Whoever draws the page is told of an edit", arguments: Edit.allCases)
    func editIsTold(edit: Edit) async throws {
        let environment = try Self.environment()
        let source = try await Self.addSource(to: environment, on: CatalogServer(), browsesLive: true)
        environment.selectedLibraryScope = .source(sourceID: source.id)
        let isTold = AppUITestBox(false)
        withObservationTracking {
            _ = KeptLiveCatalog().onScreen(in: environment)
        } onChange: {
            isTold.set(true)
        }

        try await Self.save(edit, of: source, in: environment)

        #expect(isTold.get())
    }

    @Test("Library offers a refresh only where a source is read")
    func refreshableScopes() async throws {
        let environment = try Self.environment()
        let live = try await Self.addSource(to: environment, on: CatalogServer(), browsesLive: true)
        #expect(!environment.canRefresh(.all))
        #expect(!environment.canRefresh(.source(sourceID: live.id)))

        let usual = try await Self.addSource(to: environment, on: CatalogServer(), browsesLive: false)
        #expect(environment.canRefresh(.all))
        #expect(environment.canRefresh(.source(sourceID: usual.id)))
        #expect(environment.canRefresh(.opdsLibrary(sourceID: usual.id, libraryID: "a")))
        #expect(!environment.canRefresh(.source(sourceID: live.id)))
    }

    @Test("A page with only live sources has no refresh button, and any other has the one it always had")
    func refreshButton() async throws {
        let environment = try Self.environment()
        #expect(environment.hasRefreshButton(.all))

        let live = try await Self.addSource(to: environment, on: CatalogServer(), browsesLive: true)
        #expect(!environment.hasRefreshButton(.all))
        #expect(!environment.hasRefreshButton(.source(sourceID: live.id)))

        let usual = try await Self.addSource(to: environment, on: CatalogServer(), browsesLive: false)
        #expect(environment.hasRefreshButton(.all))
        #expect(environment.hasRefreshButton(.source(sourceID: usual.id)))
        #expect(environment.hasRefreshButton(.opdsLibrary(sourceID: usual.id, libraryID: "a")))
        #expect(!environment.hasRefreshButton(.source(sourceID: live.id)))
    }

    @Test("Local files alone have the button in All and not on their own page")
    func refreshButtonOfLocalFiles() throws {
        let environment = try Self.environment()
        try environment.catalogStore.upsertSources([Source(id: "device", kind: .local, name: "On this device")])
        environment.reloadFromStore()
        #expect(environment.hasRefreshButton(.all))
        #expect(!environment.hasRefreshButton(.source(sourceID: "device")))
    }

    @Test("All with a live source and local files has no refresh button")
    func refreshButtonOfLocalFilesBesideALiveSource() async throws {
        let environment = try Self.environment()
        _ = try await Self.addSource(to: environment, on: CatalogServer(), browsesLive: true)
        try environment.catalogStore.upsertSources([Source(id: "device", kind: .local, name: "On this device")])
        environment.reloadFromStore()
        try #require(environment.sources.count == 2)
        #expect(!environment.hasRefreshButton(.all))
    }
}
