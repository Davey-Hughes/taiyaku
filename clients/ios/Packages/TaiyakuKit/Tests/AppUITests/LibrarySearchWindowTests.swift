#if canImport(UIKit)
import CoreModels
import Storage
import SwiftUI
import Testing
import UIKit
@testable import AppUI

/// What stands where while a search is typed in Library.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct LibrarySearchWindowTests {
    @Test("The results keep their place from one letter to the next, and through a slow answer")
    func resultsKeepTheirPlace() async throws {
        let library = try await SearchedLibrary()
        defer { library.close() }
        library.answer("fo", with: [1, 2, 3])
        library.answer("for", with: [1, 2])
        library.type("fo")
        try await eventually("The first search does not end") { !library.isSearching && library.resultsTop != nil }
        let place = try #require(library.resultsTop)
        // At 285 it would be the page's own colour that is taken for the heading.
        try #require(place > 285)

        let gate = library.hold("for")
        var places: [Int?] = []
        func look() -> Bool {
            places.append(library.resultsTop)
            return true
        }
        library.type("for")
        try await eventually("The server is not asked") { look() && library.hasAsked("for") }
        try await eventually("There is no loading indicator") { look() && library.spinner != nil }
        gate.open()
        try await eventually("The search does not end") { look() && !library.isSearching }
        try await eventually("The loading indicator stays") { look() && library.spinner == nil }
        #expect(Set(places) == [place])
    }

    @Test("The search field tells of a slow search where its magnifying glass stands, and moves nothing")
    func indicatorTakesTheGlassesPlace() async throws {
        let library = try await SearchedLibrary()
        defer { library.close() }
        let field = try #require(library.field)
        let text = field.textRect(forBounds: field.bounds).minX
        let glass = try #require(field.leftView)
        let place = glass.convert(CGPoint(x: glass.bounds.midX, y: glass.bounds.midY), to: nil)
        library.answer("fo", with: [1, 2, 3])
        let gate = library.hold("fo")
        let typed = ContinuousClock.now
        library.type("fo")
        try await eventually("There is no loading indicator") { library.spinner != nil }
        #expect(ContinuousClock.now - typed >= LibrarySearchBarLink.delay)
        let spinner = try #require(library.spinner)
        #expect(abs(spinner.midX - place.x) <= 1 && abs(spinner.midY - place.y) <= 1, "\(spinner), \(place)")
        #expect(field.textRect(forBounds: field.bounds).minX == text)
        gate.open()
        try await eventually("The loading indicator stays") { library.spinner == nil }
        #expect(field.leftView === glass)
    }

    @Test("The indicator does not blink when a letter follows a slow search")
    func indicatorDoesNotBlink() async throws {
        let library = try await SearchedLibrary()
        defer { library.close() }
        library.answer("fo", with: [1, 2, 3])
        library.answer("for", with: [1, 2])
        let first = library.hold("fo")
        let second = library.hold("for")
        library.type("fo")
        try await eventually("There is no loading indicator") { library.spinner != nil }
        first.open()
        try await eventually("The first search does not end") { !library.isSearching }
        func watch(for duration: Duration) async throws {
            let end = ContinuousClock.now + duration
            while ContinuousClock.now < end {
                try #require(library.spinner != nil, "The indicator went away")
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        // The pause of someone who types slowly.
        try await watch(for: LibrarySearchBarLink.linger / 3)
        library.type("for")
        try await watch(for: LibrarySearchBarLink.delay + LibrarySearchBarLink.linger)
        second.open()
        try await eventually("The loading indicator stays") { library.spinner == nil }
    }

    @Test("A cleared search takes its indicator with it, and the next waits its own time for one")
    func clearedSearchLeavesNoIndicator() async throws {
        let library = try await SearchedLibrary()
        defer { library.close() }
        let gates = [library.hold("fo"), library.hold("f")]
        defer { gates.forEach { $0.open() } }
        library.type("fo")
        try await eventually("There is no loading indicator") { library.spinner != nil }
        library.type("")
        try await eventually("The loading indicator stays") { library.spinner == nil }
        let typed = ContinuousClock.now
        library.type("f")
        try await eventually("There is no loading indicator") { library.spinner != nil }
        #expect(ContinuousClock.now - typed >= LibrarySearchBarLink.delay)
    }

    @Test("With several sources the rows show each letter's results, and wait for no server")
    func rowsFollowTheTyping() async throws {
        let library = try await SearchedLibrary(hasSecondSource: true, crowd: 200)
        defer { library.close() }
        let counts = [("f", [203, 201]), ("fo", [3, 1]), ("for", [2, 1]), ("fores", [2, 1]), ("fa", [200, 200])]
        let gates = counts.map { library.hold($0.0) }
        defer { gates.forEach { $0.open() } }
        for (query, count) in counts {
            library.type(query)
            try await eventually("The rows are not those of \(query)") {
                library.rows.map { $0.contentSize.width } == count.map(SearchedLibrary.width)
            }
        }
    }

    @Test("A row of results goes back to its start with the next results, and is not made anew")
    func rowsStartAgain() async throws {
        let library = try await SearchedLibrary(hasSecondSource: true, crowd: 200)
        defer { library.close() }
        let gates = ["f", "fa"].map { library.hold($0) }
        defer { gates.forEach { $0.open() } }
        library.type("f")
        try await eventually("There is no row") { library.rows.first?.contentSize.width == SearchedLibrary.width(203) }
        let row = try #require(library.rows.first)
        let start = row.contentOffset.x
        row.contentOffset.x = 3000
        try await Task.sleep(for: .milliseconds(100))
        try #require(row.contentOffset.x == 3000)
        library.type("fa")
        try await eventually("The next results do not come") {
            library.rows.first?.contentSize.width == SearchedLibrary.width(200)
        }
        try await eventually("The row stays scrolled") { library.rows.first?.contentOffset.x == start }
        // New rows would load their covers again, which flashes.
        #expect(library.rows.first === row)
    }

    @Test("A row that waits for its server goes back to its start only when its own next results come")
    func heldRowStartsAgainWithItsOwnResults() async throws {
        let library = try await SearchedLibrary(hasSecondSource: true, crowd: 200)
        defer { library.close() }
        // Only "Forest Tales" on the device matches by its title, so the server's row has only what it answers.
        library.answer("tale", with: Array(4...40))
        library.answer("tales", with: Array(4...39))
        let gate = library.hold("tales")
        defer { gate.open() }
        library.type("tale")
        try await eventually("There are no rows") {
            library.rows.map { $0.contentSize.width } == [37, 1].map(SearchedLibrary.width)
        }
        let row = try #require(library.rows.first)
        let start = row.contentOffset.x
        row.contentOffset.x = 2000
        try await Task.sleep(for: .milliseconds(100))
        try #require(row.contentOffset.x == 2000)

        library.type("tales")
        try await eventually("The device's own hits do not come") { library.resultsQuery == "tales" }
        try await Task.sleep(for: .milliseconds(100))
        #expect(row.contentOffset.x == 2000)
        gate.open()
        try await eventually("The server's next results do not come") {
            library.rows.first?.contentSize.width == SearchedLibrary.width(36)
        }
        try await eventually("The row stays scrolled") { library.rows.first?.contentOffset.x == start }
        #expect(library.rows.first === row)
    }

    @Test("A page that is scrolled down goes to its top when another library's results take its place at once")
    func pageStartsAgainInAnotherLibrary() async throws {
        let library = try await SearchedLibrary(hasSecondSource: true, crowd: 200)
        defer { library.close() }
        let gate = library.hold("f")
        defer { gate.open() }
        library.environment.selectedLibraryScope = .source(sourceID: "device")
        library.type("f")
        try await eventually("The device's results do not come") {
            library.resultsQuery == "f" && !library.isSearching && (library.page?.contentSize.height ?? 0) > 5000
        }
        library.environment.selectedLibraryScope = .source(sourceID: "server")
        try await eventually("The server's results do not come") {
            library.resultsQuery == "f" && (library.page?.contentSize.height ?? 0) > 5000
        }
        let page = try #require(library.page)
        page.contentOffset.y = 3000
        try await eventually("Library does not count as scrolled down") { library.environment.isLibraryScrolledDown }
        library.environment.selectedLibraryScope = .source(sourceID: "device")
        // The device's results are still known, so no blank page comes between.
        #expect(library.resultsQuery == "f")
        try await eventually("The page is not at its top") {
            library.page.map { $0.contentOffset.y == -$0.adjustedContentInset.top } ?? false
        }
    }

    @Test("A page with nothing on it yet has the loading indicator itself, and the search field has none")
    func blankPageHasTheIndicator() async throws {
        let library = try await SearchedLibrary()
        defer { library.close() }
        let gate = library.hold("zz")
        #expect(library.pageSpinner == nil)
        library.type("zz")
        try await eventually("The page has no loading indicator") { library.pageSpinner != nil }
        let end = ContinuousClock.now + LibrarySearchBarLink.delay * 2
        while ContinuousClock.now < end {
            try #require(library.spinner == nil && library.pageSpinner != nil)
            try await Task.sleep(for: .milliseconds(20))
        }
        gate.open()
        try await eventually("The loading indicator stays") { library.pageSpinner == nil }
    }

    @Test("When results give way to a blank page, the field's indicator goes as the page's comes")
    func onlyOneIndicator() async throws {
        let library = try await SearchedLibrary()
        defer { library.close() }
        let gates = [library.hold("fo"), library.hold("zz")]
        defer { gates.forEach { $0.open() } }
        library.type("fo")
        try await eventually("There is no loading indicator") { library.spinner != nil }
        library.type("zz")
        try await eventually("The page has no loading indicator") { library.pageSpinner != nil }
        #expect(library.spinner == nil)
    }

    @Test("A page that is scrolled down goes back to its top with the next results, and not with another answer")
    func pageStartsAgain() async throws {
        let library = try await SearchedLibrary(crowd: 200)
        defer { library.close() }
        library.answer("fa", with: Array(4...150))
        let gates = [library.hold("fa"), library.hold("fo")]
        defer { gates.forEach { $0.open() } }
        library.type("fo")
        try await eventually("There are no results") { library.resultsTop != nil }
        let height = try #require(library.page?.contentSize.height)
        library.type("fa")
        try await eventually("The long list does not come") { (library.page?.contentSize.height ?? 0) > 5000 }
        let page = try #require(library.page)
        page.contentOffset.y = 3000
        try await eventually("Library does not count as scrolled down") { library.environment.isLibraryScrolledDown }
        gates[0].open()
        try await eventually("The search does not end") { !library.isSearching }
        try await Task.sleep(for: .milliseconds(100))
        #expect(page.contentOffset.y > 2000)

        library.type("fo")
        // Left far down, the lazy stack keeps a height that it only estimates, and the window can be blank. The inset is
        // smaller than at first, because the large title stays closed.
        try await eventually("The page is not at its top") {
            page.contentOffset.y == -page.adjustedContentInset.top && page.contentSize.height == height
        }
    }
}

/// Library in a window, over a Taiyaku server whose answers to a search a test sets and holds back.
@MainActor
private final class SearchedLibrary {
    let environment: AppEnvironment
    private let server = CatalogServer()
    private let defaults = EphemeralUserDefaults()
    private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))

    /// `crowd` is how many more series each source has that "f" and "fa" find, and "fo" does not.
    init(hasSecondSource: Bool = false, crowd: Int = 0) async throws {
        environment = try AppEnvironment(
            database: .inMemory(), userDefaults: defaults.defaults, urlSession: CatalogServer.session()
        )
        await environment.storedPathRewrite?.value
        let source = Source(id: "server", kind: .taiyaku, name: "Server", baseURL: server.url(""))
        try environment.catalogStore.upsertSources([source])
        try environment.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: (["Forest", "Forest Guide", "Foam"] + (0..<crowd).map { "Fable \($0)" }).enumerated().map { index, title in
                Series(id: "server:series:\(index + 1)", sourceID: source.id, title: title, volumeCount: 1)
            },
            volumes: []
        )
        if hasSecondSource {
            let device = Source(id: "device", kind: .local, name: "On this device")
            try environment.catalogStore.upsertSources([source, device])
            try environment.catalogStore.upsertCatalog(
                sourceID: device.id,
                series: [Series(id: "device:forest", sourceID: device.id, title: "Forest Tales", volumeCount: 1)]
                    + (0..<crowd).map {
                        Series(id: "device:\($0)", sourceID: device.id, title: "Fable \($0)", volumeCount: 1)
                    },
                volumes: []
            )
        }
        environment.reloadFromStore()
        window.rootViewController = UIHostingController(
            rootView: NavigationStack { LibraryView() }.environment(environment)
        )
        // The heading is looked for in black.
        window.overrideUserInterfaceStyle = .light
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }

    func type(_ query: String) {
        environment.librarySearchText = query
    }

    func answer(_ query: String, with ids: [Int]) {
        let cards = ids.map {
            #"{"id":\#($0),"title":"\#($0)","works":1,"editions":1,"aligned":0,"added":1,"unread":1}"#
        }
        server[Self.path(query)] = .feed(#"{"series":[\#(cards.joined(separator: ","))],"unfiled":[],"searchVersion":2}"#)
    }

    func hold(_ query: String) -> CatalogServer.Gate {
        server.hold(Self.path(query))
    }

    func hasAsked(_ query: String) -> Bool {
        server.requests.contains { $0.url?.query == "q=\(query)" }
    }

    var isSearching: Bool {
        environment.librarySearch.presentation(for: environment.librarySearchRequest).isSearching
    }

    /// The query that found what the page shows.
    var resultsQuery: String {
        environment.librarySearch.presentation(for: environment.librarySearchRequest).query
    }

    /// The row of the window in which the heading over the results begins, and nil while there are none.
    var resultsTop: Int? {
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image {
            window.layer.render(in: $0.cgContext)
        }
        guard let drawn = image.cgImage, let pixels = try? Pixels(drawn) else { return nil }
        // Below the chips, whose row the image leaves empty, only the heading is black at the left edge.
        return (285..<pixels.height).first { y in
            (16..<40).contains { x in
                let color = pixels.rgb(x, y)
                return max(color.red, color.green, color.blue) < 60
            }
        }
    }

    /// How wide a source's row is with this many cards of 132 pt, 14 pt apart.
    static func width(_ cards: Int) -> CGFloat {
        CGFloat(cards * 132 + (cards - 1) * 14)
    }

    /// Each source's row of results, which is a list inside Library's own.
    var rows: [UIScrollView] {
        // The chips above are such a list too.
        lists(depth: 1).filter { $0.bounds.height > 100 }
    }

    /// Library's own list, with everything on its page.
    var page: UIScrollView? { lists(depth: 0).first }

    /// The lists that are in this many others.
    private func lists(depth wanted: Int) -> [UIScrollView] {
        func lists(in view: UIView, depth: Int) -> [UIScrollView] {
            let list = view as? UIScrollView
            let inside = view.subviews.flatMap { lists(in: $0, depth: depth + (list == nil ? 0 : 1)) }
            return (depth == wanted ? [list].compactMap { $0 } : []) + inside
        }
        window.layoutIfNeeded()
        return lists(in: window, depth: 0)
    }

    var field: UISearchTextField? {
        func find(in view: UIView) -> UISearchTextField? {
            (view as? UISearchTextField) ?? view.subviews.lazy.compactMap(find).first
        }
        window.layoutIfNeeded()
        return find(in: window)
    }

    /// Where the search field's loading indicator stands in the window, and nil while there is none.
    var spinner: CGRect? {
        field.flatMap { indicator(in: $0) }.map { $0.convert($0.bounds, to: window) }
    }

    /// The loading indicator on the page itself.
    var pageSpinner: UIView? {
        window.layoutIfNeeded()
        return indicator(in: window)
    }

    private func indicator(in view: UIView) -> UIView? {
        // SwiftUI keeps the view of an indicator that it no longer shows.
        guard !view.isHidden, view.alpha > 0.01 else { return nil }
        return (view as? UIActivityIndicatorView) ?? view.subviews.lazy
            .filter { view is UISearchTextField || !($0 is UISearchTextField) }
            .compactMap { self.indicator(in: $0) }.first
    }

    private static func path(_ query: String) -> String {
        "/api/library/search?q=\(query)"
    }
}
#endif
