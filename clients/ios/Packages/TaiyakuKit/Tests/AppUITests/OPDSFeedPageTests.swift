import CoreModels
import Foundation
import Observation
import OPDSClient
import Storage
import Testing
@testable import AppUI

/// One list of a server as the catalog browser and Library keep it.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct OPDSFeedPageTests {
    // MARK: - What is shown, and when the server is asked

    @Test("Further pages come after the first, and stay when the page is shown again")
    func furtherPages() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"], next: "/opds?page=2"))
        shelf.server["/opds?page=2"] = .feed(CatalogServer.volumes(["b"], links: [("More", "/more")]))
        let page = shelf.page()
        await page.loadIfNeeded()
        #expect(page.publications.map(\.id) == ["a"])
        #expect(page.nextPageURL == shelf.server.url("/opds?page=2"))

        await page.loadMore()
        await page.loadIfNeeded()

        #expect(page.publications.map(\.id) == ["a", "b"])
        #expect(page.navigation.map(\.title) == ["More"])
        #expect(page.nextPageURL == nil)
        #expect(!page.isLoading && !page.isLoadingMore)
        #expect(shelf.server.requests.count == 2)
    }

    @Test("A reload that fails leaves the list and says so, and one that succeeds begins again at the first page")
    func reload() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"], next: "/opds?page=2"))
        shelf.server["/opds?page=2"] = .feed(CatalogServer.volumes(["b"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        await page.loadMore()

        shelf.server["/opds"] = .status(500)
        await page.reload()
        #expect(page.publications.map(\.id) == ["a", "b"])
        #expect(page.statusMessage?.hasPrefix("Refresh failed: ") == true)
        #expect(page.errorMessage == nil)
        #expect(!page.isLoading)

        shelf.server["/opds"] = .feed(CatalogServer.volumes(["c"], next: "/opds?page=2"))
        await page.reload()
        #expect(page.publications.map(\.id) == ["c"])
        #expect(page.nextPageURL == shelf.server.url("/opds?page=2"))
        #expect(page.statusMessage == nil)
    }

    @Test("A reload keeps what is shown until the answer is there, and a second one waits for the first")
    func reloadUnderWay() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["b"]))
        let gate = shelf.server.hold("/opds")
        defer { gate.open() }

        let first = RefreshUnderWay { await page.reload() }
        await gate.reached()
        #expect(page.publications.map(\.id) == ["a"])
        #expect(page.isLoading)
        let second = RefreshUnderWay { await page.reload() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(second.result == nil)
        gate.open()
        _ = try await first.end()
        _ = try await second.end()

        #expect(page.publications.map(\.id) == ["b"])
        #expect(shelf.server.requests.count == 2)
    }

    @Test("A reload after a new password does not wait for one with the old password, whose refusal is not told")
    func reloadAfterANewPassword() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        shelf.server["/opds"] = .status(401)
        let refusal = shelf.server.hold("/opds")
        defer { refusal.open() }
        let first = RefreshUnderWay { await page.reload() }
        await refusal.reached()

        try await shelf.edit(.password)
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["b"]))
        shelf.server.hold("/opds").open()
        let second = RefreshUnderWay { await page.reload() }
        _ = try await second.end()
        #expect(page.publications.map(\.id) == ["b"])
        refusal.open()
        _ = try await first.end()

        #expect(page.publications.map(\.id) == ["b"])
        #expect(page.statusMessage == nil)
        #expect(!page.isLoading)
        #expect(shelf.server.requests.count == 3)
    }

    @Test("A first load that fails has a message and no list, and the next try loads it")
    func firstLoadFails() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .status(500)
        let page = shelf.page()
        await page.loadIfNeeded()
        #expect(page.feed == nil)
        #expect(page.errorMessage?.isEmpty == false)
        #expect(page.statusMessage == nil)
        #expect(!page.isLoading)

        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        await page.loadIfNeeded()
        #expect(page.publications.map(\.id) == ["a"])
        #expect(page.errorMessage == nil)
    }

    enum Waiting: CaseIterable { case first, second }

    @Test(
        "A load that several wait for is one request, and goes on when some of them are cancelled",
        arguments: [[], [.first], [.second], [.first, .second]] as [[Waiting]]
    )
    func loadUnderWay(cancelled: [Waiting]) async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        let gate = shelf.server.hold("/opds")
        defer { gate.open() }
        let first = Task { await page.loadIfNeeded() }
        await gate.reached()
        let second = Task { await page.loadIfNeeded() }
        try await Task.sleep(for: .milliseconds(50))

        for waiting in cancelled { (waiting == .first ? first : second).cancel() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(page.isLoading)
        gate.open()

        try await eventually("The load does not end") { !page.isLoading }
        #expect(page.contents == .list)
        #expect(page.publications.map(\.id) == ["a"])
        #expect(shelf.server.requests.count == 1)
    }

    @Test("A first load waits for a reload that is under way")
    func firstLoadDuringAReload() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        let gate = shelf.server.hold("/opds")
        defer { gate.open() }
        let reload = RefreshUnderWay { await page.reload() }
        await gate.reached()
        let load = RefreshUnderWay { await page.loadIfNeeded() }
        try await Task.sleep(for: .milliseconds(50))
        gate.open()
        _ = try await reload.end()
        _ = try await load.end()
        #expect(page.publications.map(\.id) == ["a"])
        #expect(shelf.server.requests.count == 1)
    }

    @Test("A tab chosen during a reload does not keep the list of the tab before", arguments: [true, false])
    func tabDuringAReload(fails: Bool) async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.navigation([], links: [("Home", "/opds"), ("New", "/new")]))
        shelf.server["/new"] = fails ? .status(500) : .feed(CatalogServer.volumes(["new"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        let gate = shelf.server.hold("/new")
        defer { gate.open() }
        page.choose(tab: try #require(page.tabs.last))
        // A pull that comes before the tab's own load.
        let reload = RefreshUnderWay { await page.reload() }
        await gate.reached()
        #expect(page.feed != nil)

        let load = RefreshUnderWay { await page.loadIfNeeded() }
        try await eventually("The list of the tab before stays") { page.contents == .waiting }
        gate.open()
        _ = try await reload.end()
        _ = try await load.end()

        #expect(page.publications.map(\.id) == (fails ? [] : ["new"]))
        #expect((page.errorMessage != nil) == fails)
        #expect(page.statusMessage == nil)
        #expect(!page.isLoading)
    }

    @Test("A reload during a first load asks for itself, and its answer stands")
    func reloadDuringAFirstLoad() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        let gate = shelf.server.hold("/opds")
        defer { gate.open() }
        let load = RefreshUnderWay { await page.loadIfNeeded() }
        await gate.reached()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["b"]))
        shelf.server.hold("/opds").open()
        let reload = RefreshUnderWay { await page.reload() }
        _ = try await reload.end()
        #expect(page.publications.map(\.id) == ["b"])
        gate.open()
        _ = try await load.end()

        #expect(page.publications.map(\.id) == ["b"])
        #expect(!page.isLoading)
        #expect(shelf.server.requests.count == 2)
    }

    @Test("A load after an edit does not wait for one from before it", arguments: Edit.allCases)
    func loadAfterAnEdit(edit: Edit) async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .status(401)
        let page = shelf.page()
        let refusal = shelf.server.hold("/opds")
        defer { refusal.open() }
        let first = RefreshUnderWay { await page.loadIfNeeded() }
        await refusal.reached()

        try await shelf.edit(edit)
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["b"]))
        shelf.server.hold("/opds").open()
        let second = RefreshUnderWay { await page.loadIfNeeded() }
        _ = try await second.end()
        #expect(page.publications.map(\.id) == ["b"])
        refusal.open()
        _ = try await first.end()

        #expect(page.publications.map(\.id) == ["b"])
        #expect(page.errorMessage == nil)
        #expect(!page.isLoading)
        #expect(shelf.server.requests.count == 2)
    }

    @Test("A first load that the system ends is a failure, so that it can be tried again")
    func loadThatTheSystemEnds() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .failure(.cancelled)
        let page = shelf.page()
        await page.loadIfNeeded()
        #expect(page.errorMessage != nil)
        #expect(!page.isLoading)
    }

    @Test("A further page that fails leaves the list and says so, and can be asked for again")
    func furtherPageFails() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"], next: "/opds?page=2"))
        shelf.server["/opds?page=2"] = .status(500)
        let page = shelf.page()
        await page.loadIfNeeded()
        await page.loadMore()
        #expect(page.publications.map(\.id) == ["a"])
        #expect(page.statusMessage?.hasPrefix("Failed to load next page: ") == true)
        #expect(!page.isLoadingMore)

        shelf.server["/opds?page=2"] = .feed(CatalogServer.volumes(["b"]))
        await page.loadMore()
        #expect(page.publications.map(\.id) == ["a", "b"])
    }

    @Test(
        "A further page is asked for once at a time, and one from before a reload's answer is not added after it",
        arguments: [true, false]
    )
    func furtherPageDuringAReload(isAskedForFirst: Bool) async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"], next: "/opds?page=2"))
        shelf.server["/opds?page=2"] = .feed(CatalogServer.volumes(["b"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["c"], next: "/opds?page=2"))
        let (first, second) = (shelf.server.hold("/opds"), shelf.server.hold("/opds?page=2"))
        defer {
            first.open()
            second.open()
        }

        var works: [RefreshUnderWay] = []
        for isFurther in [isAskedForFirst, !isAskedForFirst] {
            works.append(RefreshUnderWay { isFurther ? await page.loadMore() : await page.reload() })
            await (isFurther ? second : first).reached()
        }
        let (further, reload) = isAskedForFirst ? (works[0], works[1]) : (works[1], works[0])
        #expect(page.isLoading && page.isLoadingMore)
        let again = RefreshUnderWay { await page.loadMore() }
        _ = try await again.end()
        #expect(shelf.server.requests.count == 3)

        first.open()
        _ = try await reload.end()
        #expect(!page.isLoadingMore)
        second.open()
        _ = try await further.end()
        #expect(page.publications.map(\.id) == ["c"])
        #expect(page.nextPageURL == shelf.server.url("/opds?page=2"))
        await page.loadMore()
        #expect(page.publications.map(\.id) == ["c", "b"])
    }

    @Test("A further page that is on its way during a reload is added when the reload fails")
    func furtherPageAndAFailedReload() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"], next: "/opds?page=2"))
        shelf.server["/opds?page=2"] = .feed(CatalogServer.volumes(["b"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        let gate = shelf.server.hold("/opds?page=2")
        defer { gate.open() }
        let further = RefreshUnderWay { await page.loadMore() }
        await gate.reached()
        shelf.server["/opds"] = .status(500)
        await page.reload()
        gate.open()
        _ = try await further.end()
        #expect(page.publications.map(\.id) == ["a", "b"])
    }

    @Test("An answer for the tab from before changes nothing")
    func answerForAnotherTab() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.navigation(
            [], links: [("Home", "/opds"), ("New", "/new"), ("All", "/all")]
        ))
        shelf.server["/new"] = .feed(CatalogServer.volumes(["new"], next: "/new?page=2"))
        shelf.server["/all"] = .feed(CatalogServer.volumes(["all"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        try #require(page.tabs.map(\.title) == ["Home", "New", "All"])
        let gate = shelf.server.hold("/new")
        defer { gate.open() }

        page.choose(tab: page.tabs[1])
        #expect(page.activeURL == shelf.server.url("/new"))
        let earlier = RefreshUnderWay { await page.loadIfNeeded() }
        await gate.reached()
        page.choose(tab: page.tabs[2])
        await page.loadIfNeeded()
        #expect(page.publications.map(\.id) == ["all"])
        gate.open()
        _ = try await earlier.end()

        #expect(page.publications.map(\.id) == ["all"])
        #expect(page.nextPageURL == nil)
        #expect(page.isActive(page.tabs[2]))
        #expect(!page.isLoading)
        #expect(page.tabs.map(\.title) == ["Home", "New", "All"])
    }

    @Test("The series of a page is that of its own list, and not of a tab's")
    func seriesOfBooks() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.navigation([], links: [("Home", "/opds"), ("New", "/new")]))
        shelf.server["/new"] = .feed(CatalogServer.volumes(["new"]))
        let series = OPDSSeriesContext(id: "s", title: "Moon Tide", coverURL: nil)
        let page = OPDSFeedPage(
            environment: shelf.environment, source: shelf.source, url: shelf.server.url("/opds"), series: series,
            isRoot: true
        )
        await page.loadIfNeeded()
        #expect(page.seriesOfBooks == series)
        page.choose(tab: try #require(page.tabs.last))
        await page.loadIfNeeded()
        #expect(page.seriesOfBooks == nil)
        #expect(!page.isOfSeries)
    }

    @Test("A page is known to be about a series before its books are there, and when they do not come")
    func pageOfASeriesWithoutItsBooks() async throws {
        let shelf = try await Shelf()
        shelf.server["/series/a"] = .status(500)
        let page = OPDSFeedPage(
            environment: shelf.environment, source: shelf.source, url: shelf.server.url("/series/a"),
            series: OPDSSeriesContext(id: "a", title: "Moon Tide", coverURL: nil), isRoot: false
        )
        #expect(page.isOfSeries)
        await page.loadIfNeeded()
        try #require(page.errorMessage != nil)
        #expect(page.isOfSeries)
        #expect(!shelf.page().isOfSeries)
    }

    @Test("Every list and book of a server that fits no pattern is shown", arguments: [true, false])
    func serverWithoutAPattern(isRoot: Bool) async throws {
        let shelf = try await Shelf(isLive: true)
        shelf.server["/opds"] = .feed("""
        {"metadata":{"title":"Shelf"},"navigation":[{"href":"/x/1"},{"href":"/y?z=2"}],
         "publications":[\(CatalogServer.volume("a"))]}
        """)
        let page = shelf.page(isRoot: isRoot)
        await page.loadIfNeeded()

        let lists = ["/x/1", "/y?z=2"].map(shelf.server.url)
        // The lists of a first feed that has books as well stand in its tabs, after the feed itself.
        #expect(page.tabs.map(\.href) == (isRoot ? [shelf.server.url("/opds")] + lists : []))
        #expect(page.navigation.map(\.href) == (isRoot ? [] : lists))
        #expect(page.publications.map(\.id) == ["a"])
    }

    @Test("A header is first where there is a list or a book, unless something is said above it")
    func header() async throws {
        let shelf = try await Shelf()
        let page = shelf.page(isRoot: false)
        #expect(!page.beginsWithHeader)
        let answers = [
            (CatalogServer.navigation(["a"]), true),
            (CatalogServer.volumes(["a"]), true),
            (#"{"metadata":{"title":"Shelf"},"groups":[{"metadata":{"title":"New"},"publications":[\#(CatalogServer.volume("a"))]}]}"#, true),
            (#"{"metadata":{"title":"Shelf"},"groups":[{"metadata":{"title":"New"},"publications":[]}]}"#, false),
            (CatalogServer.volumes([], next: "/opds?page=2"), false),
        ]
        for (answer, hasHeader) in answers {
            shelf.server["/opds"] = .feed(answer)
            await page.reload()
            #expect(page.beginsWithHeader == hasHeader, "\(answer)")
        }

        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        await page.reload()
        shelf.server["/opds"] = .status(500)
        await page.reload()
        #expect(page.publications.count == 1)
        #expect(!page.beginsWithHeader)
    }

    @Test("Lists that led to a page are not offered on it again")
    func ancestors() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.navigation(["a"]))
        shelf.server["/series/a"] = .feed(CatalogServer.volumes(["a-1"], links: [("Up", "/opds"), ("b", "/series/b")]))
        let root = shelf.page()
        await root.loadIfNeeded()
        let next = OPDSFeedPage(
            environment: shelf.environment, source: shelf.source, url: try #require(root.navigation.first).href,
            ancestorURLs: root.ancestorURLsOfNextList, isRoot: false
        )
        await next.loadIfNeeded()
        #expect(next.navigation.map(\.title) == ["b"])
        #expect(next.publications.map(\.id) == ["a-1"])
    }

    // MARK: - An edit or a deletion of the source

    enum Change: CaseIterable { case address, deletion }
    enum Request: CaseIterable { case first, again, further }

    @Test(
        "After a new address or a deletion of the source nothing is asked and nothing arrives",
        arguments: Change.allCases, Request.allCases
    )
    func lostSource(change: Change, request: Request) async throws {
        let shelf = try await Shelf(isLive: true)
        let elsewhere = CatalogServer()
        for server in [shelf.server, elsewhere] {
            server["/opds"] = .feed(CatalogServer.volumes(["a"], next: "/opds?page=2"))
            server["/opds?page=2"] = .feed(CatalogServer.volumes(["b"]))
        }
        let page = shelf.page()
        if request != .first {
            await page.loadIfNeeded()
            shelf.server["/opds"] = .feed(CatalogServer.volumes(["later"]))
        }
        let shown = page.publications.map(\.id)
        let gate = shelf.server.hold(request == .further ? "/opds?page=2" : "/opds")
        defer { gate.open() }
        let work = RefreshUnderWay {
            switch request {
            case .first: await page.loadIfNeeded()
            case .again: await page.reload()
            case .further: await page.loadMore()
            }
        }
        await gate.reached()
        #expect(!page.isStale)
        let asked = shelf.server.requests.count

        if change == .deletion {
            try shelf.environment.deleteSource(shelf.source)
        } else {
            try await shelf.environment.saveSource(
                existingID: shelf.source.id, kind: .opds, name: shelf.source.name, baseURL: elsewhere.url("/opds"),
                sourceCredentials: .basic(username: "reader", password: "new")
            )
        }
        #expect(page.isStale)
        gate.open()
        _ = try await work.end()
        #expect(page.publications.map(\.id) == shown)
        #expect(page.errorMessage == nil && page.statusMessage == nil)
        #expect(!page.isLoading && !page.isLoadingMore)

        await page.loadIfNeeded()
        await page.reload()
        await page.loadMore()
        #expect(shelf.server.requests.count == asked)
        #expect(elsewhere.requests.isEmpty)
        #expect(Set(shelf.server.requests.map { $0.value(forHTTPHeaderField: "Authorization") }).count == 1)
        #expect(shelf.environment.opdsVersions.isEmpty && shelf.environment.opdsSearchSupport.isEmpty)
    }

    enum Edit: CaseIterable { case name, password, firstPassword }

    @Test("After a new name or password the list stays, and a reload goes to the same address with the sign-in as it is now",
          arguments: Edit.allCases)
    func editThatKeepsTheAddress(edit: Edit) async throws {
        let shelf = try await Shelf(password: edit == .firstPassword ? nil : "hunter2")
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"], next: "/opds?page=2"))
        shelf.server["/opds?page=2"] = .feed(CatalogServer.volumes(["b"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        await page.loadMore()

        try await shelf.edit(edit)
        #expect(!page.isStale)
        await page.loadIfNeeded()
        #expect(page.publications.map(\.id) == ["a", "b"])
        #expect(shelf.server.requests.count == 2)

        shelf.server["/opds"] = .feed(CatalogServer.volumes(["c"]))
        await page.reload()
        #expect(page.publications.map(\.id) == ["c"])
        #expect(shelf.server.requests.count == 3)
        let last = try #require(shelf.server.requests.last)
        #expect(last.url == shelf.server.url("/opds"))
        let password = edit == .name ? "hunter2" : "new"
        #expect(last.value(forHTTPHeaderField: "Authorization")
            == "Basic " + Data("reader:\(password)".utf8).base64EncodedString())
    }

    @Test("A page that is made with a source from before an edit asks nothing")
    func earlierSource() async throws {
        let shelf = try await Shelf()
        let elsewhere = CatalogServer()
        _ = try await shelf.environment.saveSource(
            existingID: shelf.source.id, kind: .opds, name: shelf.source.name, baseURL: elsewhere.url("/opds"),
            sourceCredentials: .basic(username: "reader", password: "new")
        )
        let page = shelf.page()
        await page.loadIfNeeded()
        #expect(page.isStale)
        #expect(shelf.server.requests.isEmpty)
    }

    @Test("A source that is deleted after a load has begun, and before its request, is not asked")
    func deletionBeforeTheRequest() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        // The page is loading from the turn in which the load begins, and the request comes in a later one.
        withObservationTracking {
            _ = page.isLoading
        } onChange: {
            MainActor.assumeIsolated {
                #expect(throws: Never.self) { try shelf.environment.deleteSource(shelf.source) }
            }
        }

        await page.loadIfNeeded()

        #expect(page.loadGeneration == 1)
        #expect(page.isStale)
        #expect(shelf.server.requests.isEmpty)
        #expect(page.errorMessage == nil)
        #expect(!page.isLoading)
    }

    // MARK: - Asking again by itself

    /// When the answer that a page has now is older than the cooldown.
    private static var later: Date { Date().addingTimeInterval(61) }

    @Test("A list older than the cooldown is asked for again, and stands until the answer, without a sign of it")
    func oldList() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        let covers = page.loadGeneration
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["b"], next: "/opds?page=2"))
        let gate = shelf.server.hold("/opds")
        defer { gate.open() }

        let work = RefreshUnderWay { await page.reloadIfOld(now: Self.later) }
        await gate.reached()
        #expect(page.publications.map(\.id) == ["a"])
        #expect(!page.isLoading)
        gate.open()
        _ = try await work.end()

        #expect(page.publications.map(\.id) == ["b"])
        #expect(page.nextPageURL == shelf.server.url("/opds?page=2"))
        #expect(!page.isLoading)
        // The covers on screen would be asked for again with another number.
        #expect(page.loadGeneration == covers)
        await page.reloadIfOld(now: Date().addingTimeInterval(30))
        #expect(shelf.server.requests.count == 2)
    }

    @Test("It goes on when the caller is cancelled")
    func oldListOfACancelledCaller() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["b"]))
        let gate = shelf.server.hold("/opds")
        defer { gate.open() }
        let caller = Task { await page.reloadIfOld(now: Self.later) }
        await gate.reached()
        caller.cancel()
        gate.open()
        await caller.value
        #expect(page.publications.map(\.id) == ["b"])
    }

    @Test("The age counts from the answer, and an answer from the future is old")
    func ageOfAList() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        let gate = shelf.server.hold("/opds")
        defer { gate.open() }
        let begin = Date()
        let load = RefreshUnderWay { await page.loadIfNeeded() }
        await gate.reached()
        try await Task.sleep(for: .milliseconds(200))
        gate.open()
        _ = try await load.end()

        await page.reloadIfOld(now: begin.addingTimeInterval(60.19))
        #expect(shelf.server.requests.count == 1)
        await page.reloadIfOld(now: begin.addingTimeInterval(-1))
        #expect(shelf.server.requests.count == 2)
    }

    enum NoReload: CaseIterable { case noList, failedList, furtherPage, furtherPageOnItsWay, pull, otherTab, movedSource }

    @Test("It is not asked for without a list, with further pages, during a load or after a new address",
          arguments: NoReload.allCases)
    func noReload(_ reason: NoReload) async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.navigation(
            [], links: [("Home", "/opds"), ("New", "/new")], next: "/opds?page=2"
        ))
        shelf.server["/opds?page=2"] = .feed(CatalogServer.volumes(["b"]))
        if reason == .failedList { shelf.server["/opds"] = .status(500) }
        let page = shelf.page()
        if reason != .noList { await page.loadIfNeeded() }
        let gate = shelf.server.hold(reason == .pull ? "/opds" : "/opds?page=2")
        defer { gate.open() }
        var work: RefreshUnderWay?
        switch reason {
        case .noList, .failedList: break
        case .furtherPage:
            gate.open()
            await page.loadMore()
        case .furtherPageOnItsWay:
            work = RefreshUnderWay { await page.loadMore() }
            await gate.reached()
        case .pull:
            work = RefreshUnderWay { await page.reload() }
            await gate.reached()
        case .otherTab: page.choose(tab: try #require(page.tabs.last))
        case .movedSource:
            _ = try await shelf.environment.saveSource(
                existingID: shelf.source.id, kind: .opds, name: shelf.source.name,
                baseURL: CatalogServer().url("/opds"), sourceCredentials: nil, replaceCredentials: false
            )
        }
        let count = shelf.server.requests.count

        await page.reloadIfOld(now: Self.later)

        #expect(shelf.server.requests.count == count)
        gate.open()
        _ = try await work?.end()
    }

    @Test("When it fails, the list stays and nothing is said", arguments: [nil, "Queued Moon Tide for offline download."], [
        CatalogServer.Answer.status(500), .failure(.notConnectedToInternet), .failure(.cancelled),
    ])
    func oldListFails(status: String?, answer: CatalogServer.Answer) async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        if let status { page.show(status: status) }
        shelf.server["/opds"] = answer

        await page.reloadIfOld(now: Self.later)

        #expect(shelf.server.requests.count > 1)
        #expect(page.publications.map(\.id) == ["a"])
        #expect(page.statusMessage == status)
        #expect(page.reloadError == nil && page.errorMessage == nil)
        #expect(!page.isLoading)
        // It is as old as before, so it is asked for at the next occasion.
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["b"]))
        await page.reloadIfOld(now: Self.later)
        #expect(page.publications.map(\.id) == ["b"])
    }

    @Test("Its answer takes away only what was said of a load that failed")
    func statusAfterAReload() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"], next: "/opds?page=2"))
        shelf.server["/opds?page=2"] = .status(500)
        let page = shelf.page()
        await page.loadIfNeeded()
        let feed = shelf.server["/opds"]
        for isFurtherPage in [false, true] {
            if isFurtherPage {
                await page.loadMore()
            } else {
                shelf.server["/opds"] = .status(500)
                await page.reload()
                shelf.server["/opds"] = feed
            }
            try #require(page.statusMessage != nil)
            await page.reloadIfOld(now: Self.later)
            #expect(page.statusMessage == nil)
            #expect(page.reloadError == nil)
        }

        page.show(status: "Queued Moon Tide for offline download.")
        await page.reloadIfOld(now: Self.later)
        #expect(page.statusMessage == "Queued Moon Tide for offline download.")
        await page.reload()
        #expect(page.statusMessage == nil)
    }

    @Test("Two calls ask once")
    func oldListTwice() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        let gate = shelf.server.hold("/opds")
        defer { gate.open() }
        let first = RefreshUnderWay { await page.reloadIfOld(now: Self.later) }
        await gate.reached()
        let second = RefreshUnderWay { await page.reloadIfOld(now: Self.later) }
        _ = try await second.end()
        gate.open()
        _ = try await first.end()
        #expect(shelf.server.requests.count == 2)
    }

    @Test("The chosen tab is asked for, and the tabs stay")
    func oldListOfATab() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.navigation([], links: [("Home", "/opds"), ("New", "/new")]))
        shelf.server["/new"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        page.choose(tab: try #require(page.tabs.last))
        await page.loadIfNeeded()
        shelf.server["/new"] = .feed(CatalogServer.volumes(["b"]))

        await page.reloadIfOld(now: Self.later)

        #expect(page.publications.map(\.id) == ["b"])
        #expect(page.tabs.map(\.title) == ["Home", "New"])
        #expect(page.isActive(page.tabs[1]))
        #expect(shelf.server.requestCount(for: "/opds") == 1)
        #expect(shelf.server.requestCount(for: "/new") == 2)
    }

    @Test("A pull meanwhile waits for the same answer, and is told like any other", arguments: [false, true])
    func pullDuringAReloadByItself(fails: Bool) async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        page.show(status: "Queued Moon Tide for offline download.")
        let covers = page.loadGeneration
        shelf.server["/opds"] = fails ? .status(500) : .feed(CatalogServer.volumes(["b"]))
        let gate = shelf.server.hold("/opds")
        defer { gate.open() }
        let byItself = RefreshUnderWay { await page.reloadIfOld(now: Self.later) }
        await gate.reached()

        let pull = RefreshUnderWay { await page.reload() }
        try await eventually("The pull is not seen") { page.isLoading }
        #expect(page.loadGeneration == covers + 1)
        #expect(pull.result == nil)
        gate.open()
        _ = try await pull.end()
        _ = try await byItself.end()

        #expect(shelf.server.requests.count == 2)
        #expect(page.publications.map(\.id) == (fails ? ["a"] : ["b"]))
        #expect(page.statusMessage?.hasPrefix("Refresh failed: ") == (fails ? true : nil))
        #expect((page.reloadError != nil) == fails)
        #expect(!page.isLoading)
    }

    @Test("An answer that comes before the list of a tab that was chosen meanwhile is asked for changes nothing")
    func tabDuringAReloadByItself() async throws {
        let shelf = try await Shelf()
        let links = [("Home", "/opds"), ("New", "/new")]
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"], links: links))
        shelf.server["/new"] = .feed(CatalogServer.volumes(["new"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["b"], links: links))
        let gate = shelf.server.hold("/opds")
        defer { gate.open() }
        let byItself = RefreshUnderWay { await page.reloadIfOld(now: Self.later) }
        await gate.reached()

        page.choose(tab: try #require(page.tabs.last))
        gate.open()
        _ = try await byItself.end()
        #expect(page.publications.map(\.id) == ["a"])

        await page.loadIfNeeded()
        #expect(page.publications.map(\.id) == ["new"])
        #expect(!page.isLoading)
    }

    @Test("After another tab and back, the list is loaded anew, whatever comes of the reload from before",
          arguments: [false, true])
    func tabAndBackDuringAReloadByItself(fails: Bool) async throws {
        let shelf = try await Shelf()
        let links = [("Home", "/opds"), ("New", "/new")]
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"], links: links))
        shelf.server["/new"] = .feed(CatalogServer.volumes(["new"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        shelf.server["/opds"] = fails ? .status(500) : .feed(CatalogServer.volumes(["b"], links: links))
        let earlier = shelf.server.hold("/opds")
        defer { earlier.open() }
        let byItself = RefreshUnderWay { await page.reloadIfOld(now: Self.later) }
        await earlier.reached()

        page.choose(tab: page.tabs[1])
        await page.loadIfNeeded()
        #expect(page.publications.map(\.id) == ["new"])
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["c"], links: links))
        let later = shelf.server.hold("/opds")
        defer { later.open() }
        page.choose(tab: page.tabs[0])
        let load = RefreshUnderWay { await page.loadIfNeeded() }
        await later.reached()
        earlier.open()
        _ = try await byItself.end()
        #expect(page.contents == .waiting)
        #expect(page.isLoading)
        later.open()
        _ = try await load.end()

        #expect(page.publications.map(\.id) == ["c"])
        #expect(!page.isLoading)
    }

    /// Nil stands for a new address.
    @Test("After an edit meanwhile, its answer tells nothing of the server, and is not shown if the address is another",
          arguments: Edit.allCases.map(Optional.some) + [nil])
    func editDuringAReloadByItself(edit: Edit?) async throws {
        let shelf = try await Shelf(isLive: true, password: edit == .firstPassword ? nil : "hunter2")
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        shelf.serve(search: #"{"rel":"search","href":"/search{?query}","type":"application/opds+json","templated":true}"#)
        let gate = shelf.server.hold("/opds")
        defer { gate.open() }
        let byItself = RefreshUnderWay { await page.reloadIfOld(now: Self.later) }
        await gate.reached()

        if let edit {
            try await shelf.edit(edit)
        } else {
            _ = try await shelf.environment.saveSource(
                existingID: shelf.source.id, kind: .opds, name: shelf.source.name,
                baseURL: CatalogServer().url("/opds"), sourceCredentials: nil, replaceCredentials: false
            )
        }
        gate.open()
        _ = try await byItself.end()

        #expect(page.publications.map(\.id) == (edit == nil ? ["a"] : []))
        #expect(shelf.environment.opdsSearchSupport.isEmpty)
        #expect(shelf.environment.opdsVersions.isEmpty)
        #expect(page.statusMessage == nil)
        #expect(!page.isLoading)
    }

    @Test("A pull after a new password does not wait for it, and the refusal of the old password is not told")
    func pullAfterANewPasswordDuringAReloadByItself() async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        shelf.server["/opds"] = .status(401)
        let refusal = shelf.server.hold("/opds")
        defer { refusal.open() }
        let byItself = RefreshUnderWay { await page.reloadIfOld(now: Self.later) }
        await refusal.reached()

        try await shelf.edit(.password)
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["b"]))
        shelf.server.hold("/opds").open()
        let pull = RefreshUnderWay { await page.reload() }
        _ = try await pull.end()
        #expect(page.publications.map(\.id) == ["b"])
        refusal.open()
        _ = try await byItself.end()

        #expect(page.publications.map(\.id) == ["b"])
        #expect(page.statusMessage == nil)
        #expect(page.reloadError == nil)
        #expect(!page.isLoading)
    }

    enum FurtherPage: CaseIterable { case loaded, onItsWay, failed }

    @Test("A further page that is asked for meanwhile stays, and only a pull replaces it",
          arguments: FurtherPage.allCases, [false, true])
    func furtherPageDuringAReloadByItself(_ further: FurtherPage, isPulled: Bool) async throws {
        let shelf = try await Shelf()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["a"], next: "/opds?page=2"))
        shelf.server["/opds?page=2"] = further == .failed ? .status(500) : .feed(CatalogServer.volumes(["b"]))
        let page = shelf.page()
        await page.loadIfNeeded()
        shelf.server["/opds"] = .feed(CatalogServer.volumes(["c"]))
        let (first, second) = (shelf.server.hold("/opds"), shelf.server.hold("/opds?page=2"))
        defer {
            first.open()
            second.open()
        }
        let byItself = RefreshUnderWay { await page.reloadIfOld(now: Self.later) }
        await first.reached()
        let more = RefreshUnderWay { await page.loadMore() }
        await second.reached()
        if further != .onItsWay {
            second.open()
            _ = try await more.end()
        }
        let pull = isPulled ? RefreshUnderWay { await page.reload() } : nil
        if isPulled { try await eventually("The pull is not seen") { page.isLoading } }
        first.open()
        _ = try await byItself.end()
        _ = try await pull?.end()
        second.open()
        _ = try await more.end()

        #expect(page.publications.map(\.id) == (isPulled ? ["c"] : further == .failed ? ["a"] : ["a", "b"]))
        #expect((page.statusMessage != nil) == (further == .failed && !isPulled))
        #expect(!page.isLoading && !page.isLoadingMore)
    }

    // MARK: - What the first list says of its server

    @Test("The first list of a live source tells how it is searched, and its version, until the source is edited")
    func firstListOfALiveSource() async throws {
        let shelf = try await Shelf(isLive: true)
        #expect(shelf.versionInInfo == "Not checked yet")
        shelf.serve(search: #"{"rel":"search","href":"/search{?query}","type":"application/opds+json","templated":true}"#)
        await shelf.page().loadIfNeeded()

        let id = shelf.source.id
        let search = [id: OPDSSearchSupport.template(shelf.server.url("/search").absoluteString + "{?query}")]
        #expect(shelf.environment.opdsSearchSupport == search)
        #expect(shelf.environment.opdsVersions == [id: .v2])
        #expect(shelf.versionInInfo == "2.0")
        let relaunched = AppEnvironment(database: shelf.environment.database, userDefaults: shelf.defaults)
        #expect(relaunched.opdsSearchSupport == search)
        #expect(relaunched.opdsVersions == [id: .v2])

        _ = try await shelf.environment.saveSource(
            existingID: id, kind: .opds, name: "Shelf", baseURL: shelf.source.baseURL, sourceCredentials: nil,
            replaceCredentials: false
        )
        #expect(shelf.environment.opdsSearchSupport.isEmpty)
        #expect(shelf.versionInInfo == "Not checked yet")
    }

    @Test("An answer to a request from before any edit is shown, but tells nothing of the server", arguments: Edit.allCases)
    func answerFromBeforeAnEdit(edit: Edit) async throws {
        let shelf = try await Shelf(isLive: true, password: edit == .firstPassword ? nil : "hunter2")
        shelf.serve(search: #"{"rel":"search","href":"/search{?query}","type":"application/opds+json","templated":true}"#)
        let gate = shelf.server.hold("/opds")
        defer { gate.open() }
        let page = shelf.page()
        let work = RefreshUnderWay { await page.loadIfNeeded() }
        await gate.reached()
        try await shelf.edit(edit)
        gate.open()
        _ = try await work.end()
        #expect(page.feed != nil)
        #expect(shelf.environment.opdsSearchSupport.isEmpty)
        #expect(shelf.environment.opdsVersions.isEmpty)

        await page.reload()
        #expect(shelf.environment.opdsSearchSupport[shelf.source.id]?.canSearch == true)
        #expect(shelf.environment.opdsVersions == [shelf.source.id: .v2])
    }

    enum Other: CaseIterable { case sourceWithACopy, listThatIsNoRoot, rootAtAnotherAddress, tab }

    @Test("Any other list stores nothing", arguments: Other.allCases)
    func otherLists(other: Other) async throws {
        let shelf = try await Shelf(isLive: other != .sourceWithACopy)
        shelf.serve(search: #"{"rel":"search","href":"/search{?query}","type":"application/opds+json","templated":true}"#)
        shelf.server["/new"] = shelf.server["/opds"]
        let page = shelf.page(at: other == .rootAtAnotherAddress ? "/new" : "/opds", isRoot: other != .listThatIsNoRoot)
        if other == .tab { page.choose(tab: OPDSLink(href: shelf.server.url("/new"), title: "New")) }
        await page.loadIfNeeded()
        #expect(page.feed != nil)
        #expect(shelf.environment.opdsSearchSupport.isEmpty)
        #expect(shelf.environment.opdsVersions.isEmpty)
    }

    @Test("A reload that finds the same OpenSearch file leaves what was read from it, and one with another file does not")
    func openSearchFile() async throws {
        let shelf = try await Shelf(isLive: true)
        shelf.serve(searchFile: "/osd", template: "/find?q={searchTerms}")
        shelf.server["/find?q=moon"] = .feed(CatalogServer.volumes(["moon"]))
        let id = shelf.source.id
        let page = shelf.page()
        await page.loadIfNeeded()
        #expect(shelf.environment.opdsSearchSupport == [id: .description(shelf.server.url("/osd"))])
        _ = try await shelf.environment.searchOPDS(sourceID: id, query: "moon")
        let read = shelf.environment.opdsSearchSupport
        guard case .template = read[id] else {
            Issue.record("The search does not read the file")
            return
        }

        await page.reload()
        #expect(shelf.environment.opdsSearchSupport == read)

        shelf.serve(searchFile: "/other")
        await page.reload()
        #expect(shelf.environment.opdsSearchSupport == [id: .description(shelf.server.url("/other"))])
    }

    enum FileAfterALaunch: CaseIterable { case same, other }

    @Test(
        "After a launch the first list leaves what was read from its OpenSearch file, unless it names another",
        arguments: FileAfterALaunch.allCases, [true, false]
    )
    func openSearchFileAfterALaunch(file: FileAfterALaunch, hasTemplate: Bool) async throws {
        let shelf = try await Shelf(isLive: true)
        let id = shelf.source.id
        let template = hasTemplate ? "/find?q={searchTerms}" : nil
        shelf.serve(searchFile: "/osd", template: template)
        shelf.server["/find?q=moon"] = .feed(CatalogServer.volumes(["moon"]))
        await shelf.page().loadIfNeeded()
        _ = try await shelf.environment.searchOPDS(sourceID: id, query: "moon")
        let read = shelf.environment.opdsSearchSupport
        try #require(read[id]?.canSearch == hasTemplate)

        let environment = AppEnvironment(
            database: shelf.environment.database, credentials: InMemoryCredentialProvider(),
            userDefaults: shelf.defaults, urlSession: CatalogServer.session()
        )
        environment.selectedLibraryScope = .source(sourceID: id)
        if file == .other { shelf.serve(searchFile: "/other", template: template) }
        await LiveCatalog(environment: environment, source: shelf.source)?.root.loadIfNeeded()

        #expect(shelf.server.requestCount(for: "/opds") == 2)
        let unread = [id: OPDSSearchSupport.description(shelf.server.url("/other"))]
        #expect(environment.opdsSearchSupport == (file == .same ? read : unread))
        #expect(environment.searchOfPage().hasField == (hasTemplate || file == .other))
        let answer = try await environment.searchOPDS(sourceID: id, query: "moon")
        #expect(answer?.hits.count == (hasTemplate ? 1 : nil))
        #expect(shelf.server.requestCount(for: "/osd") == 1)
        #expect(shelf.server.requestCount(for: "/other") == (file == .same ? 0 : 1))
    }
}

/// An environment with one OPDS source that was never read.
@MainActor
private struct Shelf {
    let server = CatalogServer()
    let defaults = InMemoryUserDefaults(suiteName: "taiyaku.test.\(UUID().uuidString)")
    let environment: AppEnvironment
    let source: Source

    init(isLive: Bool = false, password: String? = "hunter2") async throws {
        environment = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            credentials: InMemoryCredentialProvider(),
            userDefaults: defaults,
            urlSession: CatalogServer.session()
        )
        environment.opdsCrawlPatience = .withoutPauses
        source = try await environment.saveSource(
            kind: .opds, name: "Komga", baseURL: server.url("/opds"),
            sourceCredentials: password.map { .basic(username: "reader", password: $0) }, browsesLive: isLive
        )
    }

    func edit(_ edit: OPDSFeedPageTests.Edit) async throws {
        _ = try await environment.saveSource(
            existingID: source.id, kind: .opds, name: edit == .name ? "Shelf" : source.name, baseURL: source.baseURL,
            sourceCredentials: edit == .name ? nil : .basic(username: "reader", password: "new"),
            replaceCredentials: edit != .name
        )
    }

    func page(at path: String = "/opds", isRoot: Bool = true) -> OPDSFeedPage {
        OPDSFeedPage(environment: environment, source: source, url: server.url(path), isRoot: isRoot)
    }

    /// Answers with a first feed that has this link for its search.
    func serve(search link: String) {
        server["/opds"] = .feed(#"{"metadata":{"title":"Shelf"},"links":[\#(link)],"publications":[]}"#)
    }

    /// Answers with a first feed that names this OpenSearch file for its search. Without a template for the query, the
    /// file names only a page for a browser.
    func serve(searchFile path: String, template: String? = nil) {
        serve(search: #"{"rel":"search","href":"\#(path)","type":"application/opensearchdescription+xml"}"#)
        let (type, address) = template.map { ("application/opds+json", $0) } ?? ("text/html", "/web?q={searchTerms}")
        server[path] = .page(
            """
            <OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
            <Url type="\(type)" template="\(address)"/></OpenSearchDescription>
            """,
            type: "application/opensearchdescription+xml"
        )
    }

    /// What Info says of the version.
    var versionInInfo: String? {
        environment.opdsSourceInfo(of: source).sections.flatMap(\.rows).first { $0.title == "OPDS version" }?.value.words
    }
}
