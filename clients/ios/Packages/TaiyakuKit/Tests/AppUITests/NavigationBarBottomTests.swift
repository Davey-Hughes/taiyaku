import CoreGraphics
import Testing
@testable import AppUI

/// Where the strips of chips and tabs are while a list is pulled down. The bar ends at 198 at rest, and a strip is 48
/// high.
struct PinnedStripTests {
    @Test("At rest a strip stays where it is, also below another one")
    func restsBelowTheBar() {
        #expect(PinnedStrip.shift(barBottom: 198, top: 198, stripsAbove: 0) == 0)
        #expect(PinnedStrip.shift(barBottom: 198, top: 246, stripsAbove: 48) == 0)
    }

    @Test("All strips move down as far as a pull has stretched the bar")
    func followsAPull() {
        #expect(PinnedStrip.shift(barBottom: 298, top: 198, stripsAbove: 0) == 100)
        #expect(PinnedStrip.shift(barBottom: 298, top: 246, stripsAbove: 48) == 100)
    }

    @Test("While a refresh holds the bar lower, the place of the strips has moved already")
    func staysDuringARefresh() {
        #expect(PinnedStrip.shift(barBottom: 258, top: 258, stripsAbove: 0) == 0)
        #expect(PinnedStrip.shift(barBottom: 300, top: 258, stripsAbove: 0) == 42)
    }

    @Test("A strip never moves up, and stays where the place of the bar is not known")
    func neverMovesUp() {
        #expect(PinnedStrip.shift(barBottom: 90, top: 198, stripsAbove: 0) == 0)
        #expect(PinnedStrip.shift(barBottom: 0, top: 246, stripsAbove: 48) == 0)
    }

    @Test("Space is added above a list only below a strip, and only where no header is first")
    func spaceAboveTheList() {
        #expect(PinnedStrip.spaceAboveList(spaceBelowChips: 8, beginsWithHeader: false) == 12)
        #expect(PinnedStrip.spaceAboveList(spaceBelowChips: 12, beginsWithHeader: false) == 8)
        #expect(PinnedStrip.spaceAboveList(spaceBelowChips: 24, beginsWithHeader: false) == 0)
        #expect(PinnedStrip.spaceAboveList(spaceBelowChips: 8, beginsWithHeader: true) == 0)
        #expect(PinnedStrip.spaceAboveList(spaceBelowChips: nil, beginsWithHeader: false) == 0)
        #expect(PinnedStrip.spaceAboveList(spaceBelowChips: nil, beginsWithHeader: true) == 0)
    }
}

#if canImport(UIKit)
import Observation
import SwiftUI
import UIKit

/// What a page is told of the navigation bar above it.
@MainActor
struct NavigationBarBottomTests {
    @Test("Each new height of the bar is told")
    func tellsHeights() {
        let stage = Stage()
        defer { stage.close() }
        stage.bar.frame.size.height += 100
        #expect(stage.told.last == stage.bar.frame.maxY)
        stage.bar.frame.size.height += 20
        #expect(stage.told.last == stage.bar.frame.maxY)
    }

    @Test("The end of the search field is told, not that of a bar which stayed higher")
    func tellsTheSearchField() throws {
        let search = UISearchController()
        let stage = Stage(search: search)
        defer { stage.close() }
        try #require(search.searchBar.isDescendant(of: stage.bar))
        stage.bar.frame.size.height += 60
        search.searchBar.frame.origin.y -= 20
        let end = search.searchBar.convert(search.searchBar.bounds, to: nil).maxY
        #expect(end < stage.bar.frame.maxY)
        #expect(stage.told.last == end)
    }

    @Test("On the way to another page the height of the bar is not told")
    func tellsNothingOnTheWay() {
        let stage = Stage()
        defer { stage.close() }
        stage.bar.frame.size.height += 100
        #expect(stage.told.last == stage.bar.frame.maxY)
        stage.navigation.pushViewController(UIViewController(), animated: true)
        stage.bar.frame.size.height += 60
        #expect(stage.told.last == 0)
    }

    @Test("A view that comes back into the window is told how high the bar has become, though it changes no more")
    func tellsAViewThatComesBack() async throws {
        let stage = WatcherStage()
        defer { stage.close() }
        let before = stage.bar.frame.maxY
        try await eventually("The bar's height is not told") { stage.told.last == before }
        stage.watcher.removeFromSuperview()
        stage.showLargeTitle()
        let end = stage.bar.frame.maxY
        try #require(end > before)
        stage.showWatcher()
        #expect(stage.told.last == before, "It is told at once, which can be in the middle of an update of SwiftUI")
        try await eventually("The bar's new height is not told") { stage.told.last == end }
    }

    @Test("What was told before a view left the window is told again when it is back")
    func tellsTheSameAgain() async throws {
        let stage = WatcherStage()
        defer { stage.close() }
        try await eventually("The bar's height is not told") { stage.told.last == stage.bar.frame.maxY }
        stage.watcher.removeFromSuperview()
        stage.told = []
        stage.showWatcher()
        try await eventually("The bar's height is not told") { stage.told.last == stage.bar.frame.maxY }
    }

    @Test("The steps of an animation are told, and nothing is asked for once the bar is at rest")
    func followsAnAnimation() async throws {
        let stage = WatcherStage()
        defer { stage.close() }
        try await eventually("The bar's height is not told") { stage.told.last == stage.bar.frame.maxY }
        stage.told = []
        UIView.animate(withDuration: 0.5) { stage.bar.frame.size.height += 100 }
        #expect(stage.watcher.steps != nil)
        try await eventually("The steps go on") { stage.watcher.steps == nil }
        #expect(stage.told.last == stage.bar.frame.maxY)
        // Without the steps, only the few moments are told at which UIKit sets the frame.
        #expect(Set(stage.told).count > 4)
    }

    @Test("A view that leaves the window while the bar moves stops asking for steps")
    func stopsWhenItLeaves() {
        let stage = WatcherStage()
        defer { stage.close() }
        UIView.animate(withDuration: 0.3) { stage.bar.frame.size.height += 100 }
        #expect(stage.watcher.steps != nil)
        stage.watcher.removeFromSuperview()
        #expect(stage.watcher.steps == nil)
    }

    @Test("Without a search field, the bar counts for no more than the list is pulled down")
    func followsTheListOnItsWayBack() async throws {
        let list = UIScrollView()
        list.alwaysBounceVertical = true
        let stage = WatcherStage(list: list)
        defer { stage.close() }
        let rest = stage.bar.frame.maxY
        try await eventually("The bar's height is not told") { stage.told.last == rest }
        list.contentOffset.y = -list.adjustedContentInset.top - 60
        stage.bar.stretch = 60
        #expect(stage.told.last == rest + 60)
        list.contentOffset.y = -list.adjustedContentInset.top - 20
        try await eventually("The way back of the list is not told") { stage.told.last == rest + 20 }
        list.contentOffset.y = -list.adjustedContentInset.top
        try await eventually("The bar still counts") { stage.told.last == rest }
        #expect(stage.bar.frame.maxY == rest + 60)
        #expect(stage.watcher.steps == nil)
    }

    /// A watcher on a page, without SwiftUI, so that a test says when it comes and goes.
    @MainActor
    private final class WatcherStage {
        var told: [CGFloat] = []
        let watcher = NavigationBarBottomReader.Watcher()
        private let navigation = UINavigationController(navigationBarClass: StretchedBar.self, toolbarClass: nil)
        private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        var bar: StretchedBar { navigation.navigationBar as! StretchedBar }

        init(list: UIScrollView? = nil) {
            watcher.action = { [weak self] in self?.told.append($0) }
            let page = UIViewController()
            if let list {
                list.frame = page.view.bounds
                list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                page.view.addSubview(list)
                page.setContentScrollView(list, for: .top)
            }
            navigation.viewControllers = [page]
            window.rootViewController = navigation
            window.isHidden = false
            window.layoutIfNeeded()
            showWatcher()
        }

        func showWatcher() {
            navigation.topViewController?.view.addSubview(watcher)
        }

        /// Makes the bar higher for good. UIKit takes back a frame that is set by hand.
        func showLargeTitle() {
            bar.prefersLargeTitles = true
            navigation.topViewController?.title = "Title"
            window.layoutIfNeeded()
        }

        func close() {
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    @MainActor
    private final class Stage {
        var told: [CGFloat] = []
        let navigation = UINavigationController()
        private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        var bar: UINavigationBar { navigation.navigationBar }

        init(search: UISearchController? = nil) {
            let page = UIHostingController(rootView: Color.clear.onNavigationBarBottomChange { [weak self] in
                self?.told.append($0)
            })
            page.navigationItem.searchController = search
            page.navigationItem.hidesSearchBarWhenScrolling = false
            page.navigationItem.preferredSearchBarPlacement = .stacked
            navigation.viewControllers = [page]
            window.rootViewController = navigation
            window.isHidden = false
            window.layoutIfNeeded()
        }

        /// The window and its controller hold each other until then.
        func close() {
            window.isHidden = true
            window.rootViewController = nil
        }
    }
}

/// Where the strips of a page are drawn, below a bar that a test stretches as a pull does.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PinnedStripPlaceTests {
    @Test("Two strips move down with the bar, one below the other, and are touched where they are shown")
    func followTheBar() async throws {
        let page = StripPage()
        defer { page.close() }
        let rest = page.bar.frame.maxY
        try await eventually("The strips do not lie below the bar") { page.places == [rest, rest + StripPage.height] }
        page.bar.stretch = 100
        try await eventually("The strips do not follow the bar") {
            page.places == [rest + 100, rest + 100 + StripPage.height]
        }
        #expect(page.safeAreaTop == rest, "The strips are moved by the safe area, not to the bar")
        for tag in 1...2 {
            let strip = try #require(page.strip(tag))
            let middle = strip.convert(CGPoint(x: strip.bounds.midX, y: strip.bounds.midY), to: nil)
            #expect(page.window.hitTest(middle, with: nil) === strip)
        }
    }

    @Test("A strip that comes back lies below the bar as it is now, not as it was when the last one went")
    func comesBackBelowTheBar() async throws {
        let page = StripPage()
        defer { page.close() }
        let rest = page.bar.frame.maxY
        page.bar.stretch = 100
        try await eventually("The strips do not follow the bar") { page.places.first == rest + 100 }
        page.content.showsFirst = false
        try await eventually("The strip does not go") { page.strip(1) == nil }
        page.bar.stretch = 0
        page.content.showsFirst = true
        try await eventually("The strip does not come back") { page.strip(1) != nil }
        #expect(page.strip(1)?.firstPlace == rest)
        try await eventually("The strips do not lie below the bar") { page.places == [rest, rest + StripPage.height] }
    }
}

/// Stays higher than its navigation controller sets it, which the safe area does not follow, as in a pull. Its upper
/// edge stays too: on an iPad, UIKit would else move the bar down by half the stretch.
private final class StretchedBar: UINavigationBar {
    var stretch: CGFloat = 0 {
        didSet { frame.size.height -= oldValue }
    }

    // Dynamic, because it is observed.
    override dynamic var frame: CGRect {
        get { super.frame }
        set {
            var stretched = newValue
            stretched.size.height += stretch
            if stretch != 0 { stretched.origin.y = super.frame.minY }
            super.frame = stretched
        }
    }

    // UIKit sets these two in place of the frame where the page has a list.
    override dynamic var bounds: CGRect {
        get { super.bounds }
        set {
            var stretched = newValue
            stretched.size.height += stretch
            super.bounds = stretched
        }
    }

    override dynamic var center: CGPoint {
        get { super.center }
        set {
            let y = stretch == 0 ? newValue.y : super.frame.minY + super.bounds.height / 2
            super.center = CGPoint(x: newValue.x, y: y)
        }
    }
}

@MainActor
private final class StripPage {
    static let height: CGFloat = 40

    @Observable
    final class Content {
        var showsFirst = true
    }

    let content = Content()
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
    private let navigation = UINavigationController(navigationBarClass: StretchedBar.self, toolbarClass: nil)
    var bar: StretchedBar { navigation.navigationBar as! StretchedBar }
    var safeAreaTop: CGFloat? { navigation.topViewController?.view.safeAreaInsets.top }

    /// The upper edges of the strips in the window, the first one's first.
    var places: [CGFloat] {
        window.layoutIfNeeded()
        return (1...2).compactMap(strip).map { $0.convert($0.bounds, to: nil).minY }
    }

    init() {
        navigation.viewControllers = [UIHostingController(rootView: Strips(content: content))]
        window.rootViewController = navigation
        window.isHidden = false
        window.layoutIfNeeded()
    }

    func strip(_ tag: Int) -> StripControl? { window.viewWithTag(tag) as? StripControl }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }

    private struct Strips: View {
        let content: Content

        var body: some View {
            Color.clear
                .pinnedStrip(isShown: true) { Strip(tag: 2).frame(height: StripPage.height) }
                .pinnedStrip(isShown: content.showsFirst) { Strip(tag: 1).frame(height: StripPage.height) }
        }
    }

    private struct Strip: UIViewRepresentable {
        let tag: Int

        func makeUIView(context: Context) -> StripControl {
            let view = StripControl()
            view.tag = tag
            return view
        }

        func updateUIView(_ uiView: StripControl, context: Context) {}
    }
}

private final class StripControl: UIControl {
    /// The upper edge in the window as the strip came into it.
    private(set) var firstPlace: CGFloat?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, firstPlace == nil { firstPlace = convert(bounds, to: nil).minY }
    }
}
#endif
