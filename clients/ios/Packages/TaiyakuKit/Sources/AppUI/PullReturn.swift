#if canImport(UIKit)
import SwiftUI
import UIKit

extension UIView {
    /// The nearest scroll view that this view is in.
    var enclosingScrollView: UIScrollView? {
        sequence(first: self, next: \.superview).lazy.compactMap { $0 as? UIScrollView }.first
    }
}

extension View {
    /// For the content of a scroll view that can be pulled to refresh. Keeps the end of a pull from leaving the list
    /// and the large title lower than their places by the height of the pull's spinner.
    func returnsToTopAfterPull() -> some View {
        background(alignment: .top) {
            PullReturn()
                .frame(height: 0)
                .accessibilityHidden(true)
        }
    }
}

/// When a pull ends, UIKit scrolls back to the top with an animation. A lazy stack often gets another height in the
/// same layout, and `UIScrollView` then puts an animation to where the list still stands in place of that one. So the
/// way back is begun again after each change of height.
struct PullReturn: UIViewRepresentable {
    func makeUIView(context: Context) -> Watcher { Watcher() }

    func updateUIView(_ uiView: Watcher, context: Context) {}

    final class Watcher: UIView {
        private var heightChanges: NSKeyValueObservation?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            heightChanges = nil
            guard window != nil else { return }
            heightChanges = enclosingScrollView?.observe(\.contentSize, options: [.old, .new]) { scrollView, size in
                // SwiftUI sets the same size again with each frame of the way back, which would never get far.
                guard size.oldValue != size.newValue else { return }
                MainActor.assumeIsolated { Self.returnToTop(scrollView) }
            }
        }

        /// While a pull's spinner turns, the top inset holds its height, so the list is not below its top then.
        private static func returnToTop(_ scrollView: UIScrollView) {
            guard !scrollView.isTracking, !scrollView.isDragging, !scrollView.isDecelerating else { return }
            let top = -scrollView.adjustedContentInset.top
            guard scrollView.contentOffset.y < top else { return }
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: top), animated: true)
        }
    }
}
#endif
