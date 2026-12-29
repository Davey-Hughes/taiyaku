#if canImport(UIKit)
import UIKit

/// A picture of an ebook reader's page, laid over it while a docked panel slides in or out and the text beneath is laid
/// out for its new width.
///
/// The picture keeps its size and its place on the screen: it holds to the edge away from the panel, and the room the
/// page gains has the page's colour. VoiceOver passes it over. It goes once the slide is over and the page is ready.
///
/// It takes the touches meant for the views beneath it. The recognizers of the page's own view get them all the same,
/// as the cover is a subview of it: whoever lays the cover must have them refuse touches while it stands.
@MainActor
final class BookPanelCover: UIView {
    /// The side the panel is on.
    enum Side { case leading, trailing }

    /// True from the moment the picture starts to fade, and once it is removed. Such a cover holds nothing any more:
    /// for a new slide or layout a new one is to be laid.
    private(set) var isFading = false
    /// How long after the slide a page that is not ready is shown as it is, so that no fault leaves a dead picture over
    /// the book.
    var cap: TimeInterval = 3
    private var side = Side.trailing
    private var slid = false
    private var ready = false
    private var capTask: Task<Void, Never>?

    /// Lays a picture of what `page` shows on top of it. Nil outside a window, and before the page has been drawn once.
    ///
    /// - Parameters:
    ///   - page: Not the web view itself, so that a picture already over the page is in this one.
    ///   - picture: Another picture to use, of the page's size, where the one of the screen now would not do.
    static func lay(
        over page: UIView,
        panelOn side: Side,
        background: UIColor,
        picture: UIView? = nil
    ) -> BookPanelCover? {
        // Outside a window there is nothing on screen to take a picture of.
        guard page.window != nil, let picture = picture ?? page.snapshotView(afterScreenUpdates: false)
        else { return nil }
        let cover = BookPanelCover(frame: page.bounds)
        cover.side = side
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.backgroundColor = background
        cover.isOpaque = true
        cover.clipsToBounds = true
        cover.accessibilityElementsHidden = true
        picture.frame = cover.bounds
        picture.autoresizingMask = side == .trailing ? .flexibleRightMargin : .flexibleLeftMargin
        cover.addSubview(picture)
        page.addSubview(cover)
        return cover
    }

    /// Fits the cover to the page, to be called whenever the page has another size.
    ///
    /// UIKit's own resizing rounds to whole pixels, and the page's edges lie between them during a slide. Beside a
    /// panel on the left, where the page moves on the screen, the picture would tremble. It is still what an older cover
    /// has to go by, one that fades beneath the next.
    func fitPage() {
        guard let page = superview, let picture = subviews.first else { return }
        frame = page.bounds
        picture.frame.origin.x = side == .trailing ? 0 : bounds.width - picture.frame.width
    }

    /// A slide has started: the picture waits for its end. This holds it only while it has not started to fade; after
    /// that a new one is to be laid.
    func slideBegan() {
        slid = false
        capTask?.cancel()
    }

    /// The slide is over: the picture goes once the page is ready too, at the latest `cap` seconds from now.
    func slideEnded() {
        guard !isFading else { return }
        slid = true
        capTask?.cancel()
        capTask = Task { [weak self, cap] in
            try? await Task.sleep(for: .seconds(cap))
            guard !Task.isCancelled else { return }
            self?.fade()
        }
        fadeIfDone()
    }

    /// The page is to be laid out anew: the picture waits for it. This holds it only while it has not started to fade;
    /// after that a new one is to be laid.
    func pageWillChange() {
        ready = false
    }

    /// The page is painted: the picture goes once the slide is over too.
    func pageIsReady() {
        ready = true
        fadeIfDone()
    }

    /// Goes at once, without a fade.
    func remove() {
        isFading = true
        capTask?.cancel()
        removeFromSuperview()
    }

    private func fadeIfDone() {
        if slid && ready {
            fade()
        }
    }

    private func fade() {
        guard !isFading else { return }
        isFading = true
        capTask?.cancel()
        UIView.animate(withDuration: 0.16, delay: 0, options: .curveEaseOut) {
            self.alpha = 0
        } completion: { _ in
            self.removeFromSuperview()
        }
    }
}
#endif
