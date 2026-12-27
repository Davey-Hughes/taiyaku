#if canImport(UIKit)
import UIKit
import WebKit

/// A picture of the `/book` reader's page, laid over the web view while the page beneath is not one to show: its
/// editions change places, or another document takes its place.
///
/// It takes the touches meant for the page, which would otherwise scroll it unseen. VoiceOver passes the picture over.
/// Whoever lays it also takes it down once the page can be seen, and when the web view changes its size, as a picture
/// does not reflow.
@MainActor
final class BookEditionPicture: UIView {
    /// The strips of page that hold the two columns, each laid where the other one was. Empty for a page as it is.
    private var halves: [UIView] = []
    private var veil: UIView?

    var isFading: Bool { veil != nil }

    /// The page with its two columns exchanged.
    ///
    /// - Parameter sides: Where the columns run from and to, in the web view.
    static func exchanged(
        of webView: WKWebView,
        sides: (first: ClosedRange<CGFloat>, second: ClosedRange<CGFloat>),
        background: UIColor
    ) -> BookEditionPicture? {
        guard let picture = unchanged(of: webView, background: background) else { return nil }
        // Between two pixels the text would be drawn anew, and softer than on the page.
        let scale = max(1, webView.traitCollection.displayScale)
        func onAPixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        // Line numbers hang to the left of their column, and go with it as far as the first column's margin allows.
        let hang = max(0, min(sides.first.lowerBound, sides.second.lowerBound - sides.first.upperBound))
        let first = onAPixel(sides.first.lowerBound - hang)
        let second = onAPixel(sides.second.lowerBound - hang)
        let width = onAPixel(sides.first.upperBound - sides.first.lowerBound + hang)
        // A longer line number begins further left than its column's strip, and that end of it would stay behind.
        let gap = UIView(frame: CGRect(
            x: first + width,
            y: 0,
            width: max(0, second - first - width),
            height: webView.bounds.height
        ))
        gap.backgroundColor = background
        picture.addSubview(gap)
        for (from, to) in [(first, second), (second, first)] {
            guard let half = webView.resizableSnapshotView(
                from: CGRect(x: from, y: 0, width: width, height: webView.bounds.height),
                afterScreenUpdates: false,
                withCapInsets: .zero
            ) else {
                return nil
            }
            half.frame = CGRect(x: to, y: 0, width: width, height: webView.bounds.height)
            half.backgroundColor = background
            picture.addSubview(half)
            picture.halves.append(half)
        }
        return picture
    }

    /// The page as it is.
    ///
    /// - Parameter page: A snapshot to use for it, where there is one already.
    static func unchanged(of webView: WKWebView, background: UIColor, page: UIView? = nil) -> BookEditionPicture? {
        // Outside a window there is nothing on screen to take a picture of.
        guard webView.window != nil, let page = page ?? webView.snapshotView(afterScreenUpdates: false) else {
            return nil
        }
        let picture = BookEditionPicture(frame: webView.frame)
        picture.backgroundColor = background
        picture.isOpaque = true
        picture.clipsToBounds = true
        picture.accessibilityElementsHidden = true
        page.frame = picture.bounds
        picture.addSubview(page)
        return picture
    }

    /// The page half faded to its own colour, as one that is about to go.
    static func fading(of webView: WKWebView, background: UIColor, page: UIView? = nil) -> BookEditionPicture? {
        let picture = unchanged(of: webView, background: background, page: page)
        picture?.fade(to: background)
        return picture
    }

    func fade(to background: UIColor) {
        guard veil == nil else { return }
        let veil = UIView(frame: bounds)
        veil.backgroundColor = background.withAlphaComponent(0.5)
        addSubview(veil)
        self.veil = veil
    }

    /// Shows the page with its columns exchanged once more. A page as it is, or one that is about to go, stays.
    func exchangeHalves() {
        guard halves.count == 2, !isFading else { return }
        let x = halves[0].frame.origin.x
        halves[0].frame.origin.x = halves[1].frame.origin.x
        halves[1].frame.origin.x = x
    }
}
#endif
