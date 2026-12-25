import CoreGraphics

/// Whether a list counts as scrolled down. Leaving the top and being back there have a limit each, so that a small
/// shift does not turn it back and forth. Distances are how far the list stands below its top, and are negative in a
/// pull.
struct ScrolledDownState {
    private static let farthestAtTop: CGFloat = 44
    private static let farthestWhenBack: CGFloat = 1

    private(set) var isScrolledDown = false

    /// Whether the list is past the limit at which this changes, though it can still be moving.
    func isPastLimit(at distance: CGFloat) -> Bool {
        isScrolledDown ? distance <= Self.farthestWhenBack : distance > Self.farthestAtTop
    }

    /// Takes in where the list stands, and returns what `isScrolledDown` has become, or nil when it stays as it was.
    /// A list is back only at rest, because what is done then would make the end of a fling stutter.
    mutating func settle(at distance: CGFloat, isAtRest: Bool) -> Bool? {
        guard isPastLimit(at: distance), isAtRest || !isScrolledDown else { return nil }
        isScrolledDown.toggle()
        return isScrolledDown
    }

    /// Takes in that the list has gone away, and returns what `isScrolledDown` has become, or nil when it stays as it
    /// was.
    mutating func goAway() -> Bool? {
        guard isScrolledDown else { return nil }
        isScrolledDown = false
        return false
    }
}

#if canImport(UIKit)
import SwiftUI
import UIKit

extension View {
    /// For the content of a scroll view. Calls `action` when the view leaves its top or is back there.
    func onScrolledDownChange(_ action: @escaping @MainActor (Bool) -> Void) -> some View {
        background(alignment: .top) {
            ScrolledDownReader(action: action)
                .frame(height: 0)
                .accessibilityHidden(true)
        }
    }
}

/// Observes the scroll view around it, and leaves that and its delegate as they are.
struct ScrolledDownReader: UIViewRepresentable {
    let action: @MainActor (Bool) -> Void

    func makeUIView(context: Context) -> Watcher { Watcher() }

    func updateUIView(_ uiView: Watcher, context: Context) {
        uiView.action = action
    }

    static func dismantleUIView(_ uiView: Watcher, coordinator: ()) {
        uiView.dismantle()
    }

    final class Watcher: UIView {
        var action: @MainActor (Bool) -> Void = { _ in }
        private var state = ScrolledDownState()
        private var offsetChanges: NSKeyValueObservation?
        /// There while a look at the scroll view is due.
        private var endOfPass: CFRunLoopObserver?
        private var telling: Task<Void, Never>?
        private var isDismantled = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // SwiftUI can take the view out of the window after it has dismantled it.
            guard !isDismantled else { return }
            // Leaving the window tells nothing, because a list behind another tab, a page or the reader comes back
            // where it stood, and must not be reloaded until then.
            offsetChanges = nil
            stopLooking()
            guard window != nil else { return }
            offsetChanges = enclosingScrollView?.observe(\.contentOffset) { [weak self] scrollView, _ in
                MainActor.assumeIsolated { self?.offsetDidChange(of: scrollView) }
            }
            // It can have been moved meanwhile, and its offset need not change any more.
            lookAtEndOfPass()
        }

        private func offsetDidChange(of scrollView: UIScrollView) {
            // The inset can still be the old one. A list that has come to its top all the same may not move again, so
            // while it counts as scrolled down each change leads to a look.
            guard state.isScrolledDown || state.isPastLimit(at: Self.distance(of: scrollView)) else { return }
            lookAtEndOfPass()
        }

        /// Looks at the scroll view when the main thread has done all its work, and again each time it has, for as long
        /// as the list still moves at its top.
        ///
        /// Not at once, because the offset and the inset change one after the other when the bars or the window do. And
        /// again, because a scroll can end after the last change of the offset, and only the scroll view's delegate,
        /// which is SwiftUI's, is told. The end is work of the main thread, so a look follows it. While the main thread
        /// has nothing to do, there is none.
        private func lookAtEndOfPass() {
            guard endOfPass == nil else { return }
            // Last of all, so that the final frame of a scroll is on its way first. The watcher is held until the look
            // is done or the window is left.
            let observer = CFRunLoopObserverCreateWithHandler(
                nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max
            ) { _, _ in
                MainActor.assumeIsolated { self.look() }
            }
            endOfPass = observer
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }

        private func look() {
            if let scrollView = enclosingScrollView {
                let distance = Self.distance(of: scrollView)
                if let isScrolledDown = state.settle(at: distance, isAtRest: Self.isAtRest(scrollView)) {
                    tell(isScrolledDown)
                } else if state.isPastLimit(at: distance) {
                    return
                }
            }
            stopLooking()
        }

        private func stopLooking() {
            if let endOfPass { CFRunLoopObserverInvalidate(endOfPass) }
            endOfPass = nil
        }

        /// Takes in that the view is taken out for good. Afterwards nothing is told but that the list has gone.
        func dismantle() {
            isDismantled = true
            offsetChanges = nil
            stopLooking()
            // This also takes the place of what is still to be told.
            if state.goAway() != nil || telling != nil { tell(false) }
        }

        /// Not at once, because the main thread is about to sleep, and changes of the screen made now could wait until
        /// something wakes it.
        private func tell(_ isScrolledDown: Bool) {
            telling?.cancel()
            telling = Task {
                guard !Task.isCancelled else { return }
                telling = nil
                action(isScrolledDown)
            }
        }

        /// The inset, and with it the top, changes with the large title, the search field and the size of the window.
        private static func distance(of scrollView: UIScrollView) -> CGFloat {
            scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        }

        private static func isAtRest(_ scrollView: UIScrollView) -> Bool {
            guard !scrollView.isTracking, !scrollView.isDragging, !scrollView.isDecelerating else { return false }
            // Before iOS 17.4 nothing tells of an animated scroll, so there it counts as ended a point from the top.
            guard #available(iOS 17.4, *) else { return true }
            return !scrollView.isScrollAnimating
        }
    }
}
#endif
