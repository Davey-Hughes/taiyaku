/// Where a paged book may rest, and what to do about a scroll view that is somewhere else.
/// Offsets are a paging scroll view's `contentOffset.x`. A page's own place comes from
/// `BookChapterBoundaryDetector`, so that taps, swipes and this rule agree on it.
public enum BookPagedRest {
    public enum Action: Sendable, Equatable {
        case leave
        case putBack(toX: Double)
        /// Ends a run that has all but arrived: a scroll view that still counts as decelerating
        /// takes the next touch to stop itself, and that tap turns nothing.
        case stop(atX: Double)
    }

    /// Within this many points of a place counts as at it: a run ends a fraction of a point short.
    public static let placeTolerance: Double = 0.5
    /// The share of the width from a place beyond which a touch is catching a moving page, not
    /// tapping one that has all but arrived.
    public static let caughtShare: Double = 0.15
    /// The share of the width a pull past an end must reach to ask for another volume.
    public static let endPullShare: Double = 0.1
    /// Points a millisecond, as `scrollViewWillEndDragging` gives a velocity.
    public static let endFlickSpeed: Double = 0.35
    /// The most pages that one swipe can move the book from the reader's page. A drag moves it by less than a
    /// width and the run after that ends within one more; the second page is for one that a finger catches in
    /// flight and drags on or back.
    public static let swipeReach = 2
    /// How often a scroll view that leaves the page a document opened at, or in a scrolling book the place, is brought
    /// back to it. WebKit sets the offset to 0 once for a new document. Something that sets it again and again gets
    /// its way, or the two would go on moving the book for ever.
    public static let landingReturns = 3

    /// The nearest of the places a paging scroll view rests at: each whole width from the left that
    /// lies within the content, and the content's end.
    public static func nearestPlace(toOffsetX offsetX: Double, viewportWidth: Double, contentWidth: Double) -> Double {
        guard viewportWidth > 0 else { return 0 }
        let end = max(0, contentWidth - viewportWidth)
        let lastWhole = (end / viewportWidth).rounded(.down)
        let whole = min(max(0, (offsetX / viewportWidth).rounded()), lastWhole) * viewportWidth
        return abs(offsetX - end) < abs(offsetX - whole) ? end : whole
    }

    /// A run is measured against the current page alone, so that one passing another page's place
    /// goes on. A scroll view at rest may stand at any page's place, which is how it follows a jump
    /// of the web page.
    public static func action(
        offsetX: Double, viewportWidth: Double, contentWidth: Double,
        currentPage: Int, pageCount: Int, isRTL: Bool,
        isDragging: Bool, isDecelerating: Bool, isTurningByTap: Bool
    ) -> Action {
        if isDragging {
            return .leave
        }
        let place = BookChapterBoundaryDetector.contentOffsetX(
            forPage: currentPage,
            viewportWidth: viewportWidth,
            contentWidth: contentWidth,
            pageCount: pageCount,
            isRTL: isRTL
        )
        if isDecelerating {
            let hasArrived = !isTurningByTap && abs(offsetX - place) <= placeTolerance
            return hasArrived ? .stop(atX: place) : .leave
        }
        let nearest = nearestPlace(toOffsetX: offsetX, viewportWidth: viewportWidth, contentWidth: contentWidth)
        return abs(offsetX - nearest) > placeTolerance ? .putBack(toX: place) : .leave
    }

    public static func isCaughtInFlight(offsetX: Double, viewportWidth: Double, contentWidth: Double) -> Bool {
        let nearest = nearestPlace(toOffsetX: offsetX, viewportWidth: viewportWidth, contentWidth: contentWidth)
        return abs(offsetX - nearest) > caughtShare * viewportWidth
    }

    /// Whether a swipe can have brought the book to `page`. UIKit can name a page many pages away: after a
    /// change of size it can go on counting from where the scroll view stood before.
    public static func isInReachOfASwipe(page: Int, currentPage: Int) -> Bool {
        abs(page - currentPage) <= swipeReach
    }

    /// Whether a scroll view that nobody is known to have moved, and that rests at `page`, is to go back to the
    /// page that the document opened at. A key or an assistive technology moves it by one page and need not tell
    /// the reader, so a page next to the reader's is left alone.
    public static func isAstray(page: Int, currentPage: Int) -> Bool {
        abs(page - currentPage) > 1
    }

    /// `true` for a pull that asks for the next volume, `false` for the previous one, `nil` for neither.
    /// A flick counts only where the content is already pulled past its end, so that one which
    /// merely runs towards an end from inside the book turns a page.
    public static func pullPastEnd(
        offsetX: Double, velocityX: Double, viewportWidth: Double, contentWidth: Double, isRTL: Bool
    ) -> Bool? {
        let end = max(0, contentWidth - viewportWidth)
        let pull = endPullShare * viewportWidth
        // A vertical book reads towards smaller x, so its next volume lies past the left end.
        if offsetX > end + placeTolerance, offsetX - end >= pull || velocityX > endFlickSpeed {
            return !isRTL
        }
        if offsetX < -placeTolerance, -offsetX >= pull || velocityX < -endFlickSpeed {
            return isRTL
        }
        return nil
    }
}
