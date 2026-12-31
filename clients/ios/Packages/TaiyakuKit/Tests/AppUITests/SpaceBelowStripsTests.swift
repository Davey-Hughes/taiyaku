#if canImport(UIKit)
import CoreModels
import Storage
import SwiftUI
import Testing
import UIKit
@testable import AppUI

/// How far below the chips the list of a server begins.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct SpaceBelowStripsTests {
    enum First: CaseIterable { case row, waiting, failure, nothingFound, status }

    @Test("Whatever is first without a header stands 20 points below the chips", arguments: First.allCases)
    func withoutAHeader(first: First) async throws {
        let isWithoutList = first == .waiting || first == .failure
        let shelf = try await ServedList(
            isWithoutList ? nil : CatalogServer.volumes(first == .nothingFound ? [] : ["a"])
        )
        if first == .status {
            shelf.server["/opds"] = .status(500)
            await shelf.page.reload()
            try #require(shelf.page.statusMessage != nil)
        }
        let contents = first == .waiting ? .waiting : shelf.page.contents
        let stage = ListStage(shelf, contents: contents, hasStrip: true, hasFirstRow: first == .row)
        defer { stage.close() }
        try await stage.settles { stage.space == PinnedStrip.spaceAboveRow - PinnedStrip.margin }
    }

    @Test("A strip with more space of its own below the chips leaves less to the list")
    func stripWithMoreSpace() async throws {
        let shelf = try await ServedList(CatalogServer.volumes(["a"]))
        let stage = ListStage(shelf, spaceBelowChips: 12, hasStrip: true, hasFirstRow: true)
        defer { stage.close() }
        try await stage.settles { stage.space == PinnedStrip.spaceAboveRow - 12 }
    }

    @Test("Also below the tabs, which the list has itself")
    func belowTabs() async throws {
        let feed = CatalogServer.volumes(["a"], links: [("New", "/new"), ("Old", "/old")])
        let shelf = try await ServedList(feed, isRoot: true)
        try #require(shelf.page.tabs.count >= 2)
        let stage = ListStage(shelf, hasStrip: false, hasFirstRow: true)
        defer { stage.close() }
        try await stage.settles { stage.spaceBelowScrollingStrip == PinnedStrip.spaceAboveRow - PinnedStrip.margin }
    }

    /// The list is drawn once before its page has loaded, without a strip. The title is inline, as on a list of a
    /// server, under which iOS's own margin is not zero.
    @Test("A list whose tabs come with its first load keeps its first row 20 points below the chips")
    func tabsWithTheFirstLoad() async throws {
        let feed = CatalogServer.volumes(["a"], links: [("New", "/new"), ("Old", "/old")])
        let shelf = try await ServedList(feed, isRoot: true, isLoaded: false)
        try #require(shelf.page.feed == nil)
        let stage = ListStage(
            NavigationStack { OPDSFeedView(page: shelf.page, initialTitle: "Shelf") }, in: shelf.environment
        )
        defer { stage.close() }
        try await stage.settles { shelf.page.tabs.count >= 2 && stage.sections == 1 }

        shelf.page.show(status: "Queued")
        try await stage.settles { stage.sections == 2 }
        try await stage.settles { stage.spaceBelowScrollingStrip == PinnedStrip.spaceAboveRow - PinnedStrip.margin }
    }

    @Test("Saved in Library stands 20 points below the chips of the sources")
    func savedRowOfALiveSource() async throws {
        let shelf = try await ServedList(CatalogServer.volumes(["a"]))
        try shelf.saveABook()
        let catalog = try await shelf.liveCatalog()
        try #require(catalog.root.tabs.isEmpty)
        try #require(catalog.rows(in: shelf.environment) == LiveCatalogRows(savedSeries: 1, below: .list))
        let stage = ListStage(LiveCatalogPage(catalog: catalog, query: "", showsChips: true), in: shelf.environment)
        defer { stage.close() }
        // The row of chips has a margin of its own inside its scroll view.
        try await stage.settles { stage.spaceBelowScrollingStrip == PinnedStrip.spaceAboveRow - ChipRow.verticalMargin }
    }

    /// Without animations, because a test window does not run the one that would take the list away.
    @Test("Rows that come in above a list that is scrolled down move it by their height", arguments: [false, true])
    func rowsAboveAScrolledList(isLive: Bool) async throws {
        let books = CatalogServer.volumes((1...12).map { "Book \($0)" }, links: [("New", "/new"), ("Old", "/old")])
        let shelf = try await ServedList(books, isRoot: true)
        let catalog = try await shelf.liveCatalog()
        try #require(shelf.page.tabs.count >= 2 && catalog.root.tabs.count >= 2)
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }
        let stage = isLive
            ? ListStage(LiveCatalogPage(catalog: catalog, query: "", showsChips: false), in: shelf.environment)
            : ListStage(shelf, hasStrip: false, hasFirstRow: false)
        defer { stage.close() }
        try await stage.settles { stage.sections == 1 }
        try await stage.scrollDown(by: 600)
        let (row, height) = (try #require(stage.firstBookInView), try #require(stage.height))
        let place = try #require(stage.place(ofBook: row))

        if isLive { try shelf.saveABook() }
        (isLive ? catalog.root : shelf.page).show(status: "Queued")
        try await stage.settles { stage.sections == (isLive ? 3 : 2) }
        #expect(stage.distanceFromTop == 600)
        // With them comes the space above a first row that has no header.
        let comesIn = try #require(stage.height) - height + PinnedStrip.spaceAboveRow - PinnedStrip.margin
        #expect(abs(try #require(stage.place(ofBook: row)) - place - comesIn) < 1)
    }

    /// Without animations, for the same reason.
    @Test("A list that is scrolled down does not go to its top when a reload brings the first tabs")
    func firstTabsAboveAScrolledList() async throws {
        let books = (1...12).map { "Book \($0)" }
        let shelf = try await ServedList(CatalogServer.volumes(books), isRoot: true)
        try #require(shelf.page.tabs.isEmpty)
        shelf.page.show(status: "Refresh failed")
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }
        let stage = ListStage(shelf, hasStrip: false, hasFirstRow: false)
        defer { stage.close() }
        try await stage.settles { stage.sections == 2 }
        try await stage.scrollDown(by: 600)

        shelf.server["/opds"] = .feed(CatalogServer.volumes(books, links: [("New", "/new"), ("Old", "/old")]))
        await shelf.page.reload()
        try #require(shelf.page.tabs.count >= 2)
        try await stage.settles { stage.sections == 1 && stage.spaceBelowScrollingStrip != nil }
        #expect(stage.distanceFromTop == 600)
    }

    @Test("Without a strip, a row that is first has the margin that iOS gives a list")
    func withoutAStrip() async throws {
        let shelf = try await ServedList(CatalogServer.volumes(["a"]))
        let stage = ListStage(shelf, hasStrip: false, hasFirstRow: true)
        defer { stage.close() }
        try await stage.settles { (stage.space ?? 0) > PinnedStrip.spaceAboveRow }
    }

    @Test("A header that is first keeps the space that it has without chips")
    func header() async throws {
        let shelf = try await ServedList(CatalogServer.volumes(["a"]))
        let (plain, below) = (
            ListStage(shelf, hasStrip: false, hasFirstRow: false), ListStage(shelf, hasStrip: true, hasFirstRow: false)
        )
        defer {
            plain.close()
            below.close()
        }
        try await below.settles { plain.space != nil && below.space == plain.space }
    }
}

@MainActor
private struct ServedList {
    let server = CatalogServer()
    let environment: AppEnvironment
    let page: OPDSFeedPage

    /// Without a feed, the server answers with an error.
    init(_ feed: String?, isRoot: Bool = false, isLoaded: Bool = true) async throws {
        environment = AppEnvironment(
            database: try DatabaseManager.inMemory(), credentials: InMemoryCredentialProvider(),
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test.\(UUID().uuidString)"),
            urlSession: CatalogServer.session()
        )
        let source = try await environment.saveSource(
            kind: .opds, name: "Shelf", baseURL: server.url("/opds"), sourceCredentials: nil, browsesLive: true
        )
        server["/opds"] = feed.map { .feed($0) } ?? .status(500)
        page = OPDSFeedPage(environment: environment, source: source, url: server.url("/opds"), isRoot: isRoot)
        if isLoaded { await page.loadIfNeeded() }
    }

    /// The lists of the source as Library shows them, with the first one loaded.
    func liveCatalog() async throws -> LiveCatalog {
        environment.selectedLibraryScope = .source(sourceID: page.source.id)
        let catalog = try #require(LiveCatalog(environment: environment, source: page.source))
        await catalog.root.loadIfNeeded()
        return catalog
    }

    func saveABook() throws {
        let source = page.source
        try environment.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "b", sourceID: source.id, title: "B", volumeCount: 1, unreadCount: 1)],
            volumes: [Volume(id: "b1", sourceID: source.id, seriesID: "b", title: "B 1", editions: [])]
        )
        environment.reloadFromStore()
    }
}

/// A window with the list, below a strip or not.
@MainActor
private final class ListStage {
    private static let stripTag = 7
    private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))

    init(_ page: some View, in environment: AppEnvironment) {
        window.rootViewController = UIHostingController(rootView: page.environment(environment))
        window.isHidden = false
        window.layoutIfNeeded()
    }

    convenience init(
        _ shelf: ServedList, contents: OPDSFeedPage.ListState? = nil,
        spaceBelowChips: CGFloat = PinnedStrip.margin, hasStrip: Bool, hasFirstRow: Bool
    ) {
        let list = OPDSFeedList(page: shelf.page, contents: contents, hasFirstRows: hasFirstRow) {
            if hasFirstRow { Section { Text("Saved") } }
        }
        let page = list.pinnedStrip(isShown: hasStrip, spaceBelowChips: spaceBelowChips) {
            Strip(tag: Self.stripTag).frame(height: 48)
        }
        self.init(page, in: shelf.environment)
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }

    func settles(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        try await eventually("The list does not come to rest as expected", sourceLocation: sourceLocation) {
            window.layoutIfNeeded()
            return condition()
        }
    }

    /// From the lower edge of the strip, or that of the safe area without one, to the first row.
    var space: CGFloat? {
        let top = window.viewWithTag(Self.stripTag).map { $0.convert($0.bounds, to: nil).maxY }
            ?? window.rootViewController?.view.safeAreaInsets.top
        return top.flatMap(space(below:))
    }

    private var list: UICollectionView? { views(UICollectionView.self).first }

    var sections: Int? { list?.numberOfSections }

    /// Of all rows and headers, without the space that the list keeps clear above them.
    var height: CGFloat? { list?.contentSize.height }

    /// The books are the last section.
    var firstBookInView: Int? {
        list.flatMap { list in
            list.indexPathsForVisibleItems.filter { $0.section == list.numberOfSections - 1 }.map(\.item).min()
        }
    }

    func place(ofBook item: Int) -> CGFloat? {
        list.flatMap { $0.cellForItem(at: IndexPath(item: item, section: $0.numberOfSections - 1)) }
            .map { $0.convert($0.bounds, to: nil).minY }
    }

    var distanceFromTop: CGFloat? { list.map { $0.contentOffset.y + $0.adjustedContentInset.top } }

    /// Again until it stays there, because the list learns how high its rows are when they come into view.
    func scrollDown(by distance: CGFloat) async throws {
        try await settles {
            guard let list, distanceFromTop != distance else { return list != nil }
            list.contentOffset.y = distance - list.adjustedContentInset.top
            return false
        }
    }

    /// From the lower edge of the scroll view of chips or tabs to the first row.
    var spaceBelowScrollingStrip: CGFloat? {
        views(UIScrollView.self).first { !($0 is UICollectionView) && $0.safeAreaLayoutGuide.layoutFrame.height < 90 }
            .flatMap { space(below: $0.convert($0.bounds, to: nil).maxY) }
    }

    private func space(below top: CGFloat) -> CGFloat? {
        views(UICollectionView.self).first?.visibleCells.map { $0.convert($0.bounds, to: nil).minY }.min()
            .map { (($0 - top) * 100).rounded() / 100 }
    }

    private func views<V: UIView>(_ type: V.Type) -> [V] {
        func all(in view: UIView) -> [V] { ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap(all) }
        return all(in: window)
    }

    private struct Strip: UIViewRepresentable {
        let tag: Int

        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.tag = tag
            return view
        }

        func updateUIView(_ uiView: UIView, context: Context) {}
    }
}
#endif
