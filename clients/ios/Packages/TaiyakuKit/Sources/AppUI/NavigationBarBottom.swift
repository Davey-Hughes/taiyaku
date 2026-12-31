#if canImport(UIKit)
import SwiftUI
import UIKit

extension View {
    /// Tells where the navigation bar above the page of this view ends in the window: soon after the view has come into
    /// a window, also when it was in one before, and then each time that changes. A list pulled down past its top
    /// stretches a bar with a large title or a search field below it, and the safe area does not follow that.
    ///
    /// A refresh that ends with the finger still on the list can leave the bar itself too high for good. So a search
    /// field in the bar is what counts where there is one, because it reaches down to the end of the bar and is not
    /// left there. Without one, the bar counts for no more than the list is pulled down.
    ///
    /// Where the bar moves with an animation, each step on the way is told. An animation of the page's own would take
    /// hold of the list as well, whose safe area changes in the same moment.
    ///
    /// Tells 0 on the way from one page to another, when the bar has the height of the other one or something between,
    /// and then nothing until the bar next changes.
    func onNavigationBarBottomChange(_ action: @escaping @MainActor (CGFloat) -> Void) -> some View {
        background {
            NavigationBarBottomReader(action: action)
                .accessibilityHidden(true)
        }
    }
}

struct NavigationBarBottomReader: UIViewRepresentable {
    let action: @MainActor (CGFloat) -> Void

    func makeUIView(context: Context) -> Watcher {
        let watcher = Watcher()
        watcher.isUserInteractionEnabled = false
        return watcher
    }

    func updateUIView(_ uiView: Watcher, context: Context) {
        uiView.action = action
    }

    final class Watcher: UIView {
        var action: @MainActor (CGFloat) -> Void = { _ in }
        private var barChanges: [NSKeyValueObservation] = []
        private var searchBarChanges: [NSKeyValueObservation] = []
        /// The search bar whose changes are observed. It comes into the navigation bar after the page does.
        private weak var searchBar: UISearchBar?
        /// There while the bar moves with an animation, whose steps the changes do not tell, or while a pulled list
        /// holds it lower.
        private(set) var steps: CADisplayLink?
        /// Nil until something is told in this window.
        private var told: CGFloat?
        private var firstLook: Task<Void, Never>?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            barChanges = []
            searchBarChanges = []
            searchBar = nil
            stopStepping()
            told = nil
            firstLook?.cancel()
            guard window != nil, let bar = navigationController?.navigationBar else { return }
            barChanges = changes(of: bar)
            // The bar can have changed while the view was away, and need not change any more. Not at once, because
            // SwiftUI can be in the middle of an update.
            firstLook = Task { [weak self] in
                guard !Task.isCancelled else { return }
                self?.look()
            }
        }

        /// Nothing says which of the two UIKit sets.
        private func changes(of view: UIView) -> [NSKeyValueObservation] {
            [
                view.observe(\.frame) { [weak self] _, _ in MainActor.assumeIsolated { self?.look() } },
                view.observe(\.bounds) { [weak self] _, _ in MainActor.assumeIsolated { self?.look() } },
            ]
        }

        private var navigationController: UINavigationController? {
            sequence(first: self as UIResponder, next: \.next).lazy
                .compactMap { ($0 as? UIViewController)?.navigationController }.first
        }

        @objc private func look() {
            let bar = navigationController?.navigationBar
            let search = bar.flatMap(searchBar(in:))
            if search !== searchBar {
                searchBar = search
                searchBarChanges = search.map(changes(of:)) ?? []
            }
            let isMoving = [bar, search].compactMap { $0 }.contains(where: Self.isMoving)
            var bottom = (search ?? bar).map { self.bottom(of: $0, isMoving: isMoving) } ?? 0
            var isHeldByList = false
            if search == nil, let list = pulledList, bottom > list.top {
                bottom = min(bottom, list.top + list.pull)
                isHeldByList = list.pull > 0
            }
            if isMoving || isHeldByList { step() } else { stopStepping() }
            guard bottom != told else { return }
            told = bottom
            action(bottom)
        }

        /// The display link holds the watcher until the bar and the list are at rest or the window is left.
        private func step() {
            guard steps == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(look))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            steps = link
        }

        private func stopStepping() {
            steps?.invalidate()
            steps = nil
        }

        private func searchBar(in bar: UINavigationBar) -> UISearchBar? {
            let search = navigationController?.topViewController?.navigationItem.searchController?.searchBar
            return search.flatMap { $0.isDescendant(of: bar) ? $0 : nil }
        }

        /// Where the page begins below a bar that is not stretched, and how far its list is pulled down from there. Nil
        /// where UIKit knows no list of the page.
        private var pulledList: (top: CGFloat, pull: CGFloat)? {
            guard let page = navigationController?.topViewController, let list = page.contentScrollView(for: .top)
            else { return nil }
            return (
                top: page.view.convert(CGPoint(x: 0, y: page.view.safeAreaInsets.top), to: nil).y,
                pull: max(0, -list.contentOffset.y - list.adjustedContentInset.top)
            )
        }

        private static func isMoving(_ view: UIView) -> Bool {
            (view.layer.animationKeys() ?? []).contains { $0.hasPrefix("bounds") || $0.hasPrefix("position") }
        }

        private func bottom(of view: UIView, isMoving: Bool) -> CGFloat {
            guard navigationController?.transitionCoordinator == nil else { return 0 }
            if isMoving, let shown = view.layer.presentation(), let screen = window?.layer.presentation() {
                return shown.convert(shown.bounds, to: screen).maxY
            }
            return view.convert(view.bounds, to: nil).maxY
        }
    }
}
#endif
