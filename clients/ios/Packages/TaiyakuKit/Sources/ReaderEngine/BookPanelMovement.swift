#if canImport(UIKit)
import SwiftUI
import UIKit

/// The search panel where it is docked beside the page, and how it slides in and out.
enum BookDockedPanel {
    /// Its 1 pt line included.
    static let width: CGFloat = 340
    static let slideDuration: TimeInterval = 0.3
    static let slide = Animation.easeOut(duration: slideDuration)

    /// Returns once the panel's slide is over for the page beside it. To be called as the panel starts to move.
    ///
    /// SwiftUI starts the slide only when it has built the panel, which can take longer than the slide itself, and the
    /// rest of a movement that is turned back first takes the page the other way. A reader that took the slide for over
    /// too soon would hand its web page every width still to come. So the slide counts as begun only once the page has
    /// come nearer to its end between two looks. This returns, never sooner than the slide lasts,
    /// - when the page has then come to its end, or comes no nearer for three looks;
    /// - when no slide has begun: after three looks at a page that is at its end, and otherwise about a second after
    ///   the call.
    ///
    /// The page can still be short of its end, and the caller has to look.
    ///
    /// - Parameter distance: How far the page's width is from the one that the slide ends at. A window that changes its
    ///   size changes both, which must not look like the slide.
    @MainActor
    static func slideIsOver(distance: @MainActor () -> CGFloat) async {
        var last = distance()
        var hasBegun = false
        // Looks are counted, not the time: while the main thread is held up, neither they nor the slide go on.
        var looksWithoutProgress = 0
        try? await Task.sleep(for: .seconds(slideDuration + 0.05))
        while !Task.isCancelled {
            let now = distance()
            if now < last {
                hasBegun = true
                looksWithoutProgress = 0
            } else {
                looksWithoutProgress += 1
            }
            if hasBegun, now == 0 { return }
            if looksWithoutProgress >= (hasBegun || now == 0 ? 3 : 14) { return }
            last = now
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}

/// How a reader's view holds its search panel.
struct BookPanelState {
    var isOpen = false
    /// Whether the panel stands beside the page, not in a sheet over it.
    var isDocked = false

    /// Whether a docked panel opens or closes on the way to `next`. A panel that becomes a sheet, or a sheet that
    /// becomes a panel, moves with its window and not by itself.
    func slides(to next: BookPanelState) -> Bool {
        isDocked && next.isDocked && isOpen != next.isOpen
    }
}

/// Looks at the search panel of a reader's view each time the view changes, and tells of every slide.
final class BookPanelWatch {
    private var last: BookPanelState?

    /// To be called while the page still has the size it had before the movement, and is to be pictured with it.
    @MainActor
    func look(
        at panel: BookPanelState,
        inVerticalBook isVertical: Bool,
        willSlide: (_ opens: Bool, _ side: BookPanelCover.Side) -> Void
    ) {
        let before = last
        // A reader told of the slide lays its view out, which can have the view look again.
        last = panel
        if before?.slides(to: panel) == true {
            willSlide(panel.isOpen, isVertical ? .leading : .trailing)
        }
    }
}

/// The movement of a docked panel, as the controller of the page beside it follows it.
@MainActor
final class BookPanelMovement {
    /// The size the page ends at, while the panel moves. The text is laid out for it from the start of the movement,
    /// and once, whatever sizes the view passes through.
    private var endSize: CGSize?
    /// The size that the window had when `endSize` was set.
    private var windowSize = CGSize.zero
    /// The side of the panel that moved last.
    private var side = BookPanelCover.Side.trailing
    private var task: Task<Void, Never>?

    /// The size that the page in `view` is to be laid out for: while the panel moves, the one that the page will end
    /// at. A window that changes its size meanwhile changes this one by as much.
    func pageSize(in view: UIView) -> CGSize {
        guard let endSize else { return view.bounds.size }
        let window = view.window?.bounds.size ?? windowSize
        return CGSize(
            width: endSize.width + window.width - windowSize.width,
            height: endSize.height + window.height - windowSize.height
        )
    }

    /// Where the web view of the page belongs in `view`: against the edge away from the panel, as the cover's picture
    /// is.
    func pageFrame(in view: UIView) -> CGRect {
        let size = pageSize(in: view)
        return CGRect(origin: CGPoint(x: side == .leading ? view.bounds.width - size.width : 0, y: 0), size: size)
    }

    /// Counts with the size that the page in `view` will end at, from now until the panel's slide is over.
    ///
    /// To be called before the view gets another size, and again for a panel turned back on its way.
    ///
    /// - Parameter didEnd: Called with the page counted at its real size again, which can be another than the expected
    ///   one.
    func begin(
        opens: Bool,
        side: BookPanelCover.Side,
        in view: UIView,
        didEnd: @escaping @MainActor () -> Void
    ) {
        var size = pageSize(in: view)
        size.width += opens ? -BookDockedPanel.width : BookDockedPanel.width
        endSize = size
        windowSize = view.window?.bounds.size ?? .zero
        self.side = side
        task?.cancel()
        task = Task { [weak self, weak view] in
            await BookDockedPanel.slideIsOver {
                guard let self, let view else { return 0 }
                return abs(view.bounds.width - self.pageSize(in: view).width)
            }
            guard !Task.isCancelled else { return }
            self?.endSize = nil
            didEnd()
        }
    }

    /// Leaves the end of the movement untold, for a reader that goes away.
    func cancel() {
        task?.cancel()
    }
}
#endif
