import Foundation

/// Tells when the gesture behind a reported page began.
///
/// A page can be reported long after the gesture that turned it: by a scroll that goes on once the finger
/// has lifted, by an animated step, or by a chapter that had to load first. Anything that takes a turn as
/// the reader's answer to what is on screen needs to know that the gesture came after it appeared.
///
/// Times are system uptimes, as a touch's own timestamp is.
struct ReaderTurnClock: Equatable, Sendable {
    /// Rest that separates one key press or scroll from the next. It has to outlast the 0.4 s a held key
    /// waits before it repeats.
    static let rest: TimeInterval = 0.5

    /// `0` until there has been a gesture.
    private(set) var began: TimeInterval = 0
    private var lastKeyPress: TimeInterval = -.infinity
    private var lastMovement: TimeInterval = -.infinity

    /// Takes a gesture that began at `uptime` and is acted on `now`.
    mutating func begin(at uptime: TimeInterval, now: TimeInterval) {
        began = uptime
        lastMovement = now
    }

    /// A held key keeps turning pages, all of them with the one press.
    mutating func pressKey(now: TimeInterval) {
        if now - lastKeyPress > Self.rest {
            began = now
        }
        lastKeyPress = now
        lastMovement = now
    }

    /// Follows the page as it is scrolled. VoiceOver and a tap on the status bar scroll without a drag, so
    /// a movement that starts from rest, and that `isDriven` by neither a drag nor the reader's own code,
    /// is a gesture of its own.
    ///
    /// What loading and layout do to the page is left out. Coming just before a scroll, it would hide that
    /// the scroll starts from rest.
    mutating func scroll(now: TimeInterval, isDriven: Bool) {
        if !isDriven, now - lastMovement > Self.rest {
            began = now
        }
        lastMovement = now
    }
}

/// Tracks whether a one-page comic has displayed its sole page and still needs its completion recorded.
///
/// Multi-page volumes (`pageCount != 1`) are intentionally excluded so opening a multi-page volume on its
/// last page never fabricates a completion without a turn.
struct SinglePageComicCompletionTracker: Equatable, Sendable {
    private(set) var hasDisplayedSinglePage = false
    private(set) var hasEmittedProgress = false

    mutating func markPageDisplayed(pageIndex: Int, pageCount: Int) {
        if pageCount == 1, pageIndex == 0 {
            hasDisplayedSinglePage = true
        }
    }

    mutating func markProgressEmitted() {
        hasEmittedProgress = true
    }

    mutating func resetForEditionChange() {
        hasDisplayedSinglePage = false
        hasEmittedProgress = false
    }

    func shouldRecordCompletion(pageCount: Int) -> Bool {
        pageCount == 1 && hasDisplayedSinglePage && !hasEmittedProgress
    }
}

#if canImport(UIKit)
import UIKit

/// Notes when a finger goes down, and leaves the touch to the recognizers that act on it.
///
/// A drag is recognised only once the finger has moved, and a tap once it has lifted, by which time
/// something new can be on screen.
final class TouchDownRecorder: UIGestureRecognizer {
    /// Longer than any touch that still counts as a tap. `TaiyakuBookTapRouter.longestTap` is another limit: where
    /// the `/book` reader takes a touch for a hold.
    private static let longestTap: TimeInterval = 2

    private var touchDown: TimeInterval = 0

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        touchDown = touches.map(\.timestamp).min() ?? ProcessInfo.processInfo.systemUptime
        state = .failed
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    /// When the drag that `recognizer` has just recognised began. A trackpad or a mouse wheel scrolls
    /// without a touch.
    func dragBegan(_ recognizer: UIGestureRecognizer) -> TimeInterval {
        recognizer.numberOfTouches > 0 ? touchDown : ProcessInfo.processInfo.systemUptime
    }

    /// When the tap just recognised began. Assistive technologies can tap without a touch.
    var tapBegan: TimeInterval {
        let now = ProcessInfo.processInfo.systemUptime
        return now - touchDown < Self.longestTap ? touchDown : now
    }
}
#endif
