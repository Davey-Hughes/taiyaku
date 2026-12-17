import Foundation

/// A page's extent along the vertical strip, in points from the top of the content.
public struct VerticalStripSpan: Sendable, Equatable {
    public let minY: Double
    public let height: Double
    /// Set until the page has loaded, when its height is only assumed and none of it has been shown.
    public let isGuess: Bool
    /// Set while the page shows that it could not be loaded, in the height assumed for it. It is asked for
    /// again each time it comes back on screen, and its height is as open then as before.
    public let hasFailed: Bool

    public init(minY: Double, height: Double, isGuess: Bool = false, hasFailed: Bool = false) {
        self.minY = minY
        self.height = height
        self.isGuess = isGuess
        self.hasFailed = hasFailed
    }

    public var maxY: Double { minY + height }

    /// Whether the page shows its image or its error, so that its height can be gone by.
    public var isSettled: Bool { !isGuess || hasFailed }
}

/// The part of the vertical strip on screen.
public struct VerticalStripViewport: Sendable, Equatable {
    public var offsetY: Double
    public let height: Double
    public let contentHeight: Double

    public init(offsetY: Double, height: Double, contentHeight: Double) {
        self.offsetY = offsetY
        self.height = height
        self.contentHeight = contentHeight
    }

    public var maxOffsetY: Double { max(0, contentHeight - height) }

    public var isAtBottom: Bool {
        ReaderEndBoundaryDetector.isAtVerticalBottom(
            contentOffsetY: offsetY,
            viewportHeight: height,
            contentHeight: contentHeight
        )
    }

    /// Whether the strip is pulled past its end by as much as leads on to the next volume.
    public var isPulledPastEnd: Bool {
        ReaderEndBoundaryDetector.shouldTriggerVerticalEnd(
            dragStartWasAtBottom: true,
            contentOffsetY: offsetY,
            viewportHeight: height,
            contentHeight: contentHeight
        )
    }
}

/// Where a jump or a step puts the reader. It names a page rather than an offset, so it still holds
/// once the pages around it, or the page itself, load and change height.
public enum VerticalStripPlace: Sendable, Equatable {
    /// The page's top edge at the top of the screen.
    case start(item: Int)
    /// The page's bottom edge at the bottom of the screen, or its start when the whole page fits.
    case end(item: Int)
    /// `fraction` of the page's height above the top of the screen, or less of it where the page would
    /// otherwise not reach the middle. A negative fraction has the page start below the top.
    case within(item: Int, fraction: Double)

    public var item: Int {
        switch self {
        case let .start(item), let .end(item), let .within(item, _):
            return item
        }
    }

    /// The first page that a reader put here has not come to from below.
    public var firstItemFromAbove: Int {
        switch self {
        case let .start(item), let .within(item, _):
            return item
        case let .end(item):
            return item + 1
        }
    }
}

/// The edge of a page that stays where it is when the page's height is learned.
public enum VerticalStripEdge: Sendable {
    case top
    case bottom
}

public enum VerticalStripStep: Sendable, Equatable {
    /// Scroll to `place`, which makes `item` the reader's page.
    case move(to: VerticalStripPlace, item: Int)
    /// The strip has nothing further in that direction.
    case boundary
}

/// Pure-Swift geometry of the vertical reading mode: which page is the reader's, where a step goes,
/// and which offset keeps the reader's page still when pages change height.
public enum VerticalStripCalculator: Sendable {
    /// Share of the screen a step moves within a page, leaving a strip of overlap to read on from.
    public static let stepFraction: Double = 0.9
    /// A page with no more than this below (or above) the screen counts as read to its edge. It is
    /// the distance at which the strip itself counts as scrolled to its end, so a step reports the
    /// end of the volume exactly where a drag does.
    public static let edgeTolerance: Double = ReaderEndBoundaryDetector.verticalBottomTolerance

    /// Share of the screen by which a page kept through a change of size reaches past the middle.
    static let middleMargin: Double = 0.1

    /// Resolves the reader's page after the strip was scrolled.
    ///
    /// The page at the middle of the screen is the reader's, with two exceptions. At the bottom it is
    /// the last page, which may be too short to reach the middle. And a page the reader was put on
    /// keeps its claim until half of it has left the screen, because a short page at the top of the
    /// screen never covers the middle and would otherwise lose its place to the first touch.
    ///
    /// - Parameters:
    ///   - centerItem: Page at the middle of the screen.
    ///   - heldItem: Page the reader was put on, while it still has a claim.
    ///   - heldSpan: Extent of `heldItem`.
    /// - Returns: The reader's page, and whether it is theirs by that claim rather than by position.
    public static func readerItem(
        centerItem: Int,
        heldItem: Int?,
        heldSpan: VerticalStripSpan?,
        itemCount: Int,
        viewport: VerticalStripViewport
    ) -> (item: Int, isHeld: Bool) {
        let lastItem = max(0, itemCount - 1)
        if viewport.isAtBottom {
            return (lastItem, centerItem != lastItem)
        }
        guard let heldItem, let heldSpan, heldItem != centerItem else {
            return (centerItem, false)
        }
        // Only the last page can be held from below the middle, where the bottom of the strip put it.
        guard centerItem > heldItem || heldItem == lastItem else {
            return (centerItem, false)
        }
        let visibleTop = max(heldSpan.minY, viewport.offsetY)
        let visibleBottom = min(heldSpan.maxY, viewport.offsetY + viewport.height)
        guard visibleBottom - visibleTop >= heldSpan.height / 2 else {
            return (centerItem, false)
        }
        return (heldItem, true)
    }

    /// Whether a page is on screen by enough to be the reader's: with half of it, or over half of the screen.
    /// Several short pages are at once, though only one of them is saved.
    public static func isInView(_ span: VerticalStripSpan, viewport: VerticalStripViewport) -> Bool {
        let visible = min(span.maxY, viewport.offsetY + viewport.height) - max(span.minY, viewport.offsetY)
        return visible >= min(span.height, viewport.height) / 2
    }

    /// Whether two pages are as far apart as the strip lays them out, which takes the height of each page from
    /// the reader's up to `item`. One that has not loaded can push the two thousands of points apart.
    public static func isDistanceKnown(
        from readerItem: Int,
        to item: Int,
        span: (Int) -> VerticalStripSpan?
    ) -> Bool {
        (min(readerItem, item)...max(readerItem, item)).allSatisfy { $0 == item || span($0)?.isGuess == false }
    }

    /// Resolves the scroll offset that shows `place`, clamped to the strip.
    public static func offsetY(
        for place: VerticalStripPlace,
        span: VerticalStripSpan,
        viewport: VerticalStripViewport
    ) -> Double {
        let target: Double
        switch place {
        case .start:
            target = span.minY
        case .end:
            target = max(span.minY, span.maxY - viewport.height)
        case let .within(_, fraction):
            // Past the middle by a margin, or the first touch could hand the place to a neighbour.
            let middle = viewport.height / 2
            let margin = min(viewport.height * middleMargin, span.height / 2)
            target = min(
                max(span.minY + fraction * span.height, span.minY - middle + margin),
                span.maxY - middle - margin
            )
        }
        return min(max(target, 0), viewport.maxOffsetY)
    }

    /// Names the reader's place so that it holds through a change of the screen's size, which changes
    /// the height of every page.
    ///
    /// The top of the screen is what stays, since that is where a reader picks up again.
    ///
    /// - Parameters:
    ///   - item: The reader's page.
    ///   - held: Where a jump or a step put the reader, when they have not scrolled since.
    ///   - offsetY: The offset before the change.
    ///   - span: Extent of `item` before the change, or `nil` while its height is a guess.
    ///   - isFromBelow: Whether the reader came to `item` from the page after it.
    public static func place(
        in item: Int,
        held: VerticalStripPlace?,
        offsetY: Double,
        span: VerticalStripSpan?,
        isFromBelow: Bool = false
    ) -> VerticalStripPlace {
        if let held, held.item == item {
            switch held {
            case .start, .within:
                return held
            case .end:
                // A shorter screen at the page's end would pass over part of what is on this one.
                if span == nil { return held }
            }
        }
        guard let span, span.height > 0 else { return isFromBelow ? .end(item: item) : .start(item: item) }
        return .within(item: item, fraction: (offsetY - span.minY) / span.height)
    }

    /// Follows, as the strip is scrolled, which pages the reader came to by their top edge and which by
    /// their bottom edge. The first are `item` and all after it, the second all before it.
    ///
    /// - Parameters:
    ///   - item: The first page come to from above, before the scroll.
    ///   - onScreen: Pages on screen after it.
    /// - Returns: The same after the scroll, which is past the last page when all were come to from below.
    public static func firstItemFromAbove(_ item: Int, onScreen: ClosedRange<Int>) -> Int {
        // A page that has left the screen is come to anew, from the side it left by.
        min(max(item, onScreen.lowerBound), onScreen.upperBound + 1)
    }

    /// Names the page whose top edge stays where it is when heights are learned. It and the pages after
    /// it grow downwards from there, the pages before it upwards.
    ///
    /// A page being read never moves. While the reader's page is empty, that is the first page above it
    /// with something to read. With none there is nothing to keep still for them, and the first page they
    /// came to from above has its beginning to be read.
    ///
    /// - Parameters:
    ///   - readerItem: The reader's page.
    ///   - firstItemFromAbove: The first page come to from above.
    ///   - onScreen: Pages on screen.
    ///   - isShown: Whether a page has its image.
    /// - Returns: The page, which is past the last one on screen when all of them grow upwards.
    public static func fixedItem(
        readerItem: Int?,
        firstItemFromAbove: Int,
        onScreen: ClosedRange<Int>,
        isShown: (Int) -> Bool
    ) -> Int {
        if let readerItem, onScreen.contains(readerItem) {
            if isShown(readerItem) { return readerItem }
            if let shownItem = (onScreen.lowerBound..<readerItem).first(where: isShown) { return shownItem }
        }
        return Self.firstItemFromAbove(firstItemFromAbove, onScreen: onScreen)
    }

    /// Returns the offset that keeps one edge of a page where it is once the strip is laid out anew.
    ///
    /// A page changes height only when it loads, so nothing of it has been read before. A reader who
    /// came to it from above is still at its top, however far into the empty page they have scrolled,
    /// and one who came from below at its bottom.
    ///
    /// - Parameters:
    ///   - edge: The edge to keep.
    ///   - span: Extent of the page before the layout.
    ///   - newSpan: Extent of the page after it.
    ///   - viewport: What was on screen before the layout.
    ///   - newContentHeight: Height of the strip after it.
    public static func offsetY(
        keeping edge: VerticalStripEdge,
        of span: VerticalStripSpan,
        movedTo newSpan: VerticalStripSpan,
        viewport: VerticalStripViewport,
        newContentHeight: Double
    ) -> Double {
        let screenTop = viewport.offsetY
        let screenBottom = viewport.offsetY + viewport.height
        var target: Double
        // A page that turns out shorter would draw away from the far side of the screen, or off it
        // altogether, so it first brings in what it has beyond the near side.
        switch edge {
        case .top:
            target = screenTop + newSpan.minY - span.minY
            let hidden = max(0, screenTop - span.minY)
            let drawnAway = min(span.maxY, screenBottom) - (span.minY + newSpan.height)
            target -= min(hidden, max(0, drawnAway))
        case .bottom:
            target = screenTop + newSpan.maxY - span.maxY
            let hidden = max(0, span.maxY - screenBottom)
            let drawnAway = (span.maxY - newSpan.height) - max(span.minY, screenTop)
            target += min(hidden, max(0, drawnAway))
        }
        // A strip pulled past either end stays pulled by as much, or the finger would lose its grip.
        let newMaxOffsetY = max(0, newContentHeight - viewport.height)
        let pulledAbove = min(0, viewport.offsetY)
        let pulledBelow = max(0, viewport.offsetY - viewport.maxOffsetY)
        return min(max(target, pulledAbove), newMaxOffsetY + pulledBelow)
    }

    /// Resolves a tap or key step from the reader's page.
    ///
    /// A step first moves through the part of the page still off screen, then to the next page's
    /// start, or backward to the previous page's end, so that no step passes over unread content. A page
    /// that has not loaded has no content to move through, and a place inside it would be another one
    /// once it has.
    public static func step(
        _ direction: MangaNavigationStep,
        from item: Int,
        itemCount: Int,
        viewport: VerticalStripViewport,
        span: (Int) -> VerticalStripSpan?
    ) -> VerticalStripStep? {
        guard viewport.height > 0, let current = span(item) else { return nil }
        let distance = viewport.height * stepFraction

        switch direction {
        case .forward:
            let lastOffsetInPage = current.maxY - viewport.height
            if !current.isGuess, lastOffsetInPage - viewport.offsetY > edgeTolerance {
                let target = viewport.offsetY + distance
                let place: VerticalStripPlace = target >= lastOffsetInPage
                    ? .end(item: item)
                    : .within(item: item, fraction: (target - current.minY) / current.height)
                return .move(to: place, item: item)
            }
            let next = item + 1
            guard next < itemCount, let nextSpan = span(next) else { return .boundary }
            let place = VerticalStripPlace.start(item: next)
            var landed = viewport
            landed.offsetY = offsetY(for: place, span: nextSpan, viewport: viewport)
            // Short pages at the end are all on screen at once, with nothing left to step through. While
            // one of them is still to load, the bottom of the strip is a guess.
            let isAtEnd = landed.isAtBottom && isEndKnown(from: next, itemCount: itemCount, span: span)
            return .move(to: place, item: isAtEnd ? itemCount - 1 : next)

        case .backward:
            if viewport.offsetY - current.minY > edgeTolerance {
                let target = viewport.offsetY - distance
                let place: VerticalStripPlace = current.isGuess || target <= current.minY
                    ? .start(item: item)
                    : .within(item: item, fraction: (target - current.minY) / current.height)
                return .move(to: place, item: item)
            }
            // Pages whose place is where the screen already is are passed over, as they are on the way
            // forward. That includes a place from which the strip still counts as being at its bottom,
            // or the step would give up the last page while the reader is at the end.
            let offsetBefore = min(viewport.offsetY, viewport.maxOffsetY)
            for previous in stride(from: item - 1, through: 0, by: -1) {
                guard let previousSpan = span(previous) else { return nil }
                let place = VerticalStripPlace.end(item: previous)
                if offsetBefore - offsetY(for: place, span: previousSpan, viewport: viewport) > edgeTolerance {
                    return .move(to: place, item: previous)
                }
            }
            return .boundary
        }
    }

    /// Whether `item` and all pages after it have their heights, and with them where the strip ends.
    public static func isEndKnown(from item: Int, itemCount: Int, span: (Int) -> VerticalStripSpan?) -> Bool {
        (item..<max(item, itemCount)).allSatisfy { span($0)?.isSettled == true }
    }
}
