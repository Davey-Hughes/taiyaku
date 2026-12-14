import Foundation

/// Decision produced when a user ends a horizontal page drag inside a paged EPUB chapter.
public enum BookChapterBoundaryAction: Sendable, Equatable {
    case nextChapter
    case previousChapter
    case stayInChapter(targetPage: Int)
}

/// Pure-Swift horizontal page-index and chapter-boundary calculator for paged EPUB chapters.
///
/// Accounts for rapid consecutive swipes (where UIKit has not yet finished decelerating from the
/// previous swipe), partial-width final spreads (such as an odd column count in 2-column mode),
/// and right-to-left vertical paged coordinates (where page 0 rests at `maxOffsetX` and swiping
/// forward decreases `contentOffset.x`).
public enum BookChapterBoundaryDetector {
    private struct NormalizedMetrics {
        let pageCount: Int
        let lastPage: Int
        let width: Double
        let contentWidth: Double
        let maxOffsetX: Double

        init(viewportWidth: Double, contentWidth: Double, pageCount: Int) {
            self.pageCount = max(1, pageCount)
            self.lastPage = self.pageCount - 1
            self.width = viewportWidth.isFinite ? max(1.0, viewportWidth) : 1.0
            self.contentWidth = contentWidth.isFinite ? max(self.width, contentWidth) : self.width
            self.maxOffsetX = max(0.0, self.contentWidth - self.width)
        }
    }

    /// Resolves the 0-based page index for a scroll offset, ensuring resting at the end of a
    /// partial-width chapter still maps cleanly to the final page.
    public static func pageIndex(
        forOffsetX offsetX: Double,
        viewportWidth: Double,
        contentWidth: Double,
        pageCount: Int,
        isRTL: Bool = false
    ) -> Int {
        let metrics = NormalizedMetrics(
            viewportWidth: viewportWidth,
            contentWidth: contentWidth,
            pageCount: pageCount
        )
        guard metrics.lastPage > 0 else { return 0 }

        let defaultOffset = isRTL ? metrics.maxOffsetX : 0.0
        let safeOffset = offsetX.isFinite ? offsetX : defaultOffset
        let effectiveOffset = isRTL ? (metrics.maxOffsetX - safeOffset) : safeOffset

        if metrics.maxOffsetX > 0 && effectiveOffset >= metrics.maxOffsetX - 2.0 {
            return metrics.lastPage
        }
        let rawPage = Int((effectiveOffset / metrics.width).rounded())
        return min(max(0, rawPage), metrics.lastPage)
    }

    /// Computes the horizontal scroll offset (`contentOffset.x`) for a 0-based page index.
    public static func contentOffsetX(
        forPage page: Int,
        viewportWidth: Double,
        contentWidth: Double,
        pageCount: Int,
        isRTL: Bool = false
    ) -> Double {
        let metrics = NormalizedMetrics(
            viewportWidth: viewportWidth,
            contentWidth: contentWidth,
            pageCount: pageCount
        )
        guard metrics.lastPage > 0 else { return 0.0 }

        let clampedPage = min(max(0, page), metrics.lastPage)
        let ltrOffsetX = min(Double(clampedPage) * metrics.width, metrics.maxOffsetX)
        return isRTL ? max(0.0, metrics.maxOffsetX - ltrOffsetX) : ltrOffsetX
    }

    /// Resolves whether ending a drag advances/retreats chapters or settles on a page in the chapter.
    public static func resolveEndDragging(
        dragStartPage: Int,
        pageCount: Int,
        viewportWidth: Double,
        contentWidth: Double,
        contentOffsetX: Double,
        targetOffsetX: Double,
        velocityX: Double,
        isRTL: Bool = false
    ) -> BookChapterBoundaryAction {
        let metrics = NormalizedMetrics(
            viewportWidth: viewportWidth,
            contentWidth: contentWidth,
            pageCount: pageCount
        )
        let defaultOffset = isRTL ? metrics.maxOffsetX : 0.0
        let safeOffsetX = contentOffsetX.isFinite ? contentOffsetX : defaultOffset
        let safeTargetX = targetOffsetX.isFinite ? targetOffsetX : safeOffsetX
        let safeVelocityX = velocityX.isFinite ? velocityX : 0.0

        let effectiveOffset = isRTL ? (metrics.maxOffsetX - safeOffsetX) : safeOffsetX
        let effectiveVelocity = isRTL ? -safeVelocityX : safeVelocityX

        let pullThreshold = 26.0

        let overPulledRight = effectiveOffset > metrics.maxOffsetX + pullThreshold && effectiveVelocity >= -0.15
        let flickedPastEnd = dragStartPage >= metrics.lastPage
            && (effectiveVelocity > 0.30 || (effectiveOffset > metrics.maxOffsetX + 12.0 && effectiveVelocity >= -0.15))
        let singlePageForward = metrics.lastPage == 0
            && (effectiveVelocity > 0.25 || (effectiveOffset > 18.0 && effectiveVelocity >= -0.15))

        if overPulledRight || flickedPastEnd || singlePageForward {
            return .nextChapter
        }

        let overPulledLeft = effectiveOffset < -pullThreshold && effectiveVelocity <= 0.15
        let flickedPastStart = dragStartPage <= 0
            && (effectiveVelocity < -0.30 || (effectiveOffset < -12.0 && effectiveVelocity <= 0.15))
        let singlePageBackward = metrics.lastPage == 0
            && (effectiveVelocity < -0.25 || (effectiveOffset < -18.0 && effectiveVelocity <= 0.15))

        if overPulledLeft || flickedPastStart || singlePageBackward {
            return .previousChapter
        }

        let targetPage = pageIndex(
            forOffsetX: safeTargetX,
            viewportWidth: metrics.width,
            contentWidth: metrics.contentWidth,
            pageCount: metrics.pageCount,
            isRTL: isRTL
        )
        return .stayInChapter(targetPage: targetPage)
    }
}
