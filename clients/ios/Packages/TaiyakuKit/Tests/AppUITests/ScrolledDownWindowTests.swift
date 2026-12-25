#if canImport(UIKit)
import Observation
import OPDSClient
import SwiftUI
import Testing
import UIKit
@testable import AppUI

/// What a list in a window tells of its place. The package's test windows run no scroll animation, so the tests put the
/// list where it is to stand.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ScrolledDownWindowTests {
    @Test("A list tells once that it is scrolled down, and once that it is back at its top")
    func scrollDownAndBack() async throws {
        let list = try WatchedList()
        defer { list.close() }
        list.scrollView.stand(at: 30)
        await letLooksPass()
        #expect(list.told == [])
        list.scrollView.stand(at: 300)
        try await eventually("The list does not count as scrolled down") { list.told == [true] }
        for distance in [900, 30] as [CGFloat] {
            list.scrollView.stand(at: distance)
            await letLooksPass()
            #expect(list.told == [true])
        }
        list.scrollView.stand(at: 0)
        try await eventually("The list does not count as back") { list.told == [true, false] }
        await letLooksPass()
        #expect(list.told == [true, false])
    }

    @Test("A list that still moves at its top is back when it rests, though its offset does not change any more",
          arguments: MovingList.Motion.allCases)
    func restAfterTheLastChange(motion: MovingList.Motion) async throws {
        let list = MovingList()
        defer { list.close() }
        list.motion = motion
        list.contentOffset.y = 200
        try await eventually("The list does not count as scrolled down") { list.told == [true] }
        list.contentOffset.y = -100
        await letLooksPass()
        #expect(list.told == [true])
        list.motion = nil
        try await eventually("The list does not count as back") { list.told == [true, false] }
    }

    @Test("A list that comes to its top because the inset changes after the offset counts as back")
    func insetAfterTheOffset() async throws {
        let list = MovingList()
        defer { list.close() }
        list.contentOffset.y = 200
        try await eventually("The list does not count as scrolled down") { list.told == [true] }
        list.contentOffset.y = -30
        list.insetOfTheBars = 30
        try await eventually("The list does not count as back") { list.told == [true, false] }
    }

    @Test("A list that gets so short that it fits is back without a touch")
    func shorterList() async throws {
        let list = try WatchedList()
        defer { list.close() }
        list.scrollView.stand(at: 900)
        try await eventually("The list does not count as scrolled down") { list.told == [true] }
        list.content.height = 100
        try await eventually("The list does not count as back") { list.told == [true, false] }
    }

    @Test("A list that is taken out for good counts as back", arguments: Removal.allCases)
    func removedList(removal: Removal) async throws {
        let list = try WatchedList()
        defer { list.close() }
        list.scrollView.stand(at: 300)
        try await eventually("The list does not count as scrolled down") { list.told == [true] }
        switch removal {
        case .replaced: list.content.number += 1
        case .gone: list.content.hasList = false
        }
        try await eventually("The list does not count as back") { list.told == [true, false] }
        await letLooksPass()
        #expect(list.told == [true, false])
    }

    enum Removal: CaseIterable { case replaced, gone }

    @Test("A list that is out of sight for a while stays scrolled down", arguments: Absence.allCases)
    func listOutOfSight(absence: Absence) async throws {
        let list = try WatchedList()
        defer { list.close() }
        if absence == .otherTabWhileSearching { try await list.search() }
        list.scrollView.stand(at: 300)
        try await eventually("The list does not count as scrolled down") { list.told == [true] }
        try await list.leave(for: absence)
        await letLooksPass()
        #expect(list.told == [true])
        try await list.comeBack(from: absence)
        await letLooksPass()
        #expect(list.told == [true])
        list.scrollView.stand(at: 0)
        try await eventually("The list does not count as back") { list.told == [true, false] }
    }

    @Test("A list that was moved while it was out of sight tells so when it comes back", arguments: [false, true])
    func listMovedOutOfSight(isMovedToTheTop: Bool) async throws {
        let list = try WatchedList()
        defer { list.close() }
        let top = list.scrollView.contentOffset.y
        let toldBefore = isMovedToTheTop ? [true] : []
        if isMovedToTheTop { list.scrollView.stand(at: 300) }
        try await eventually("The list does not count as scrolled down") { list.told == toldBefore }
        try await list.leave(for: .otherTab)
        list.scrollView.contentOffset.y = isMovedToTheTop ? top : top + 300
        await letLooksPass()
        #expect(list.told == toldBefore)
        try await list.comeBack(from: .otherTab)
        try await eventually("The new place is not told") { list.told == toldBefore + [!isMovedToTheTop] }
    }

    @Test("After SwiftUI has dismantled the watcher only the end is told", arguments: [false, true])
    func dismantledWatcher(wasTold: Bool) async throws {
        let list = MovingList()
        defer { list.close() }
        let watcher = try #require(firstView(ScrolledDownReader.Watcher.self, in: list))
        list.contentOffset.y = 200
        if wasTold { try await eventually("The list does not count as scrolled down") { list.told == [true] } }
        ScrolledDownReader.dismantleUIView(watcher, coordinator: ())
        list.contentOffset.y = -100
        list.contentOffset.y = 300
        if wasTold { try await eventually("The end is not told") { list.told == [true, false] } }
        await letLooksPass()
        list.removeFromSuperview()
        await letLooksPass()
        #expect(list.told == (wasTold ? [true, false] : []))
    }

    @Test("Library holds a batch back while it is scrolled down, also in another tab, and shows it at its top",
          arguments: [false, true])
    func libraryHoldsABatchBack(isInAnotherTab: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, server) = (library.environment, library.server)
        environment.firstReadBatchSleep = { _ in try Task.checkCancellation() }
        // Enough to scroll.
        let first = (10..<50).map { "a\($0)" }
        let all = first + ["next", "last"]
        server.listOPDSSeries(all)
        server["/opds"] = .feed(CatalogServer.navigation([], links: [("Series", "/series")]))
        server["/series"] = .feed(CatalogServer.navigation(all))
        let (next, last) = (server.hold("/series/next"), server.hold("/series/last"))
        defer {
            next.open()
            last.open()
        }
        let refresh = RefreshUnderWay { try await library.refresh() }
        try await eventually("The first series are not shown") { library.seriesTitles == first }

        let tabs = LibraryTabs.Selection()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: LibraryTabs(selection: tabs).environment(environment))
        UIView.setAnimationsEnabled(false)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        defer {
            UIView.setAnimationsEnabled(true)
            window.isHidden = true
            window.rootViewController = nil
        }
        let watcher = try #require(firstView(ScrolledDownReader.Watcher.self, in: window))
        let scrollView = try #require(watcher.enclosingScrollView)
        try await eventually("Library cannot scroll") { scrollView.contentSize.height > 2000 }
        await letLooksPass()
        #expect(!environment.isLibraryScrolledDown)
        scrollView.stand(at: 500)
        try await eventually("Library does not count as scrolled down") { environment.isLibraryScrolledDown }

        if isInAnotherTab {
            tabs.isAtLibrary = false
            window.layoutIfNeeded()
            try await eventually("Library is still in sight") { watcher.window == nil }
        }
        next.open()
        let batches = try #require(environment.firstReadBatches[library.source.id])
        try await eventually("The batch is not saved") { batches.hasUnshownSeries && !batches.isRunning }
        await letLooksPass()
        #expect(library.seriesTitles == first)
        if isInAnotherTab {
            tabs.isAtLibrary = true
            window.layoutIfNeeded()
            try await eventually("Library does not come back") { watcher.window != nil }
            await letLooksPass()
            #expect(library.seriesTitles == first)
        }
        #expect(environment.isLibraryScrolledDown)

        scrollView.stand(at: 0)
        try await eventually("The batch is not shown") { library.seriesTitles == first + ["next"] }
        #expect(!environment.isLibraryScrolledDown)
        #expect(refresh.result == nil)
        last.open()
        try await refresh.end().get()
    }
}

/// Library beside another tab, as on an iPhone.
private struct LibraryTabs: View {
    @Observable
    final class Selection {
        var isAtLibrary = true
    }

    @Bindable var selection: Selection

    var body: some View {
        TabView(selection: $selection.isAtLibrary) {
            NavigationStack { LibraryView() }
                .tabItem { Text("Library") }
                .tag(true)
            Text("Nothing")
                .tabItem { Text("Other") }
                .tag(false)
        }
    }
}

/// What puts a list out of sight for a while.
enum Absence: CaseIterable { case page, fullScreenCover, otherTab, otherTabWhileSearching }

/// Returns once the main thread has come to rest three times, however long that takes, for tests that expect nothing to
/// be told. A look that is due is made at the first rest, and what it tells is told before the second. The third is for
/// a look that comes from work done until then, such as a layout.
@MainActor
private func letLooksPass() async {
    for _ in 0..<3 {
        await withCheckedContinuation { continuation in
            let observer = CFRunLoopObserverCreateWithHandler(
                nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max
            ) { _, _ in
                continuation.resume()
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
    }
}

@MainActor
private func firstView<V: UIView>(_ type: V.Type, in view: UIView) -> V? {
    (view as? V) ?? view.subviews.lazy.compactMap { firstView(type, in: $0) }.first
}

private extension UIScrollView {
    func stand(at distance: CGFloat) {
        contentOffset.y = distance - adjustedContentInset.top
    }
}

/// A SwiftUI list on the first page of the first of two tabs, as Library is on an iPhone.
@MainActor
private final class WatchedList {
    @Observable
    final class Content {
        var height: CGFloat = 5000
        var hasList = true
        /// Another number is another scroll view.
        var number = 0
        @ObservationIgnored var told: [Bool] = []
    }

    struct ListView: View {
        let content: Content

        var body: some View {
            if content.hasList {
                ScrollView {
                    Color.clear
                        .frame(height: content.height)
                        .onScrolledDownChange { content.told.append($0) }
                }
                .id(content.number)
            } else {
                Text("Nothing")
            }
        }
    }

    let content = Content()
    private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
    private let tabs = UITabBarController()
    private let navigation: UINavigationController
    let scrollView: UIScrollView
    private let controller: UIViewController
    private let watcher: ScrolledDownReader.Watcher

    var told: [Bool] { content.told }

    init() throws {
        controller = UIHostingController(rootView: ListView(content: content))
        navigation = UINavigationController(rootViewController: controller)
        tabs.viewControllers = [navigation, UIViewController()]
        window.rootViewController = tabs
        UIView.setAnimationsEnabled(false)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        watcher = try #require(firstView(ScrolledDownReader.Watcher.self, in: window))
        scrollView = try #require(watcher.enclosingScrollView)
    }

    func search() async throws {
        let search = UISearchController(searchResultsController: nil)
        controller.definesPresentationContext = true
        controller.navigationItem.searchController = search
        window.layoutIfNeeded()
        search.isActive = true
        try await eventually("The search is not active") { search.presentingViewController != nil }
    }

    func leave(for absence: Absence) async throws {
        switch absence {
        case .page:
            navigation.pushViewController(UIViewController(), animated: false)
        case .fullScreenCover:
            // As UIKit does it under a cover, which a test window does not get to show.
            tabs.view.removeFromSuperview()
        case .otherTab, .otherTabWhileSearching:
            tabs.selectedIndex = 1
        }
        window.layoutIfNeeded()
        try await eventually("The list is still in sight") { watcher.window == nil }
    }

    func comeBack(from absence: Absence) async throws {
        switch absence {
        case .page: navigation.popViewController(animated: false)
        case .fullScreenCover: window.addSubview(tabs.view)
        case .otherTab, .otherTabWhileSearching: tabs.selectedIndex = 0
        }
        window.layoutIfNeeded()
        try await eventually("The list does not come back") { watcher.window != nil }
    }

    /// The window and its controllers hold each other until then.
    func close() {
        UIView.setAnimationsEnabled(true)
        window.isHidden = true
        window.rootViewController = nil
    }
}

/// A list whose top is at -100, and whose motion a test sets.
final class MovingList: UIScrollView {
    enum Motion: CaseIterable { case tracking, dragging, decelerating, animating }

    var motion: Motion?
    override var isTracking: Bool { motion == .tracking }
    override var isDragging: Bool { motion == .dragging }
    override var isDecelerating: Bool { motion == .decelerating }
    override var isScrollAnimating: Bool { motion == .animating }

    /// Set by itself, because UIKit sets the offset again with each change of `contentInset`.
    var insetOfTheBars: CGFloat = 100
    override var adjustedContentInset: UIEdgeInsets { UIEdgeInsets(top: insetOfTheBars, left: 0, bottom: 0, right: 0) }

    private(set) var told: [Bool] = []
    private let stage = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
    private var content: UIViewController?

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        contentInsetAdjustmentBehavior = .never
        contentInset.top = 100
        contentSize = CGSize(width: 400, height: 5000)
        let content = UIHostingController(rootView: Color.clear.onScrolledDownChange { [weak self] in
            self?.told.append($0)
        })
        self.content = content
        content.view.frame = CGRect(x: 0, y: 0, width: 400, height: 5000)
        addSubview(content.view)
        stage.addSubview(self)
        stage.isHidden = false
        stage.layoutIfNeeded()
        contentOffset.y = -100
    }

    /// The window and the list hold each other until then.
    func close() {
        stage.isHidden = true
        removeFromSuperview()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
#endif
