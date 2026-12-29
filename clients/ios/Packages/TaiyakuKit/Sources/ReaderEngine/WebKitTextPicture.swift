#if canImport(UIKit)
import UIKit
import WebKit

extension WKWebView {
    /// The text as it stands where the scroll view is, without what the screen still shows over it.
    ///
    /// It is cut out of the text because neither way to wait for the screen is open while SwiftUI is about to give the
    /// view another size. A wait for WebKit's paint ends after that. A snapshot after screen updates has SwiftUI give
    /// the size within the call, and the panel then stands there without a slide.
    ///
    /// What WebKit has not painted there yet is missing from the picture. Right after a swipe that can be half the page.
    func pictureOfTheTextInPlace() -> UIView? {
        guard let text = scrollView.subviews.first else { return nil }
        return text.resizableSnapshotView(
            from: text.convert(scrollView.bounds, from: scrollView),
            afterScreenUpdates: false,
            withCapInsets: .zero
        )
    }
}
#endif
