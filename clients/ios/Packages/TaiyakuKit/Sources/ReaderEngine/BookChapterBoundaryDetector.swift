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
/// previous swipe) and partial-width final spreads (such as an odd column count in 2-column mode).
public enum BookChapterBoundaryDetector {
    /// Resolves the 0-based page index for a scroll offset, ensuring resting at the end of a
    /// partial-width chapter still maps cleanly to the final page.
    public static func pageIndex(
        forOffsetX offsetX: Double,
        viewportWidth: Double,
        contentWidth: Double,
        pageCount: Int
    ) -> Int {
        let safePageCount = max(1, pageCount)
        let lastPage = safePageCount - 1
        guard lastPage > 0 else { return 0 }

        let safeWidth = viewportWidth.isFinite ? max(1.0, viewportWidth) : 1.0
        let safeOffset = offsetX.isFinite ? offsetX : 0.0
        let safeContentWidth = contentWidth.isFinite ? max(safeWidth, contentWidth) : safeWidth
        let actualMaxOffsetX = max(0.0, safeContentWidth - safeWidth)

        if actualMaxOffsetX > 0 && safeOffset >= actualMaxOffsetX - 2.0 {
            return lastPage
        }
        let rawPage = Int((safeOffset / safeWidth).rounded())
        return min(max(0, rawPage), lastPage)
    }

    /// Resolves whether ending a drag advances/retreats chapters or settles on a page in the chapter.
    public static func resolveEndDragging(
        dragStartPage: Int,
        pageCount: Int,
        viewportWidth: Double,
        contentWidth: Double,
        contentOffsetX: Double,
        targetOffsetX: Double,
        velocityX: Double
    ) -> BookChapterBoundaryAction {
        let safePageCount = max(1, pageCount)
        let lastPage = safePageCount - 1
        let safeWidth = viewportWidth.isFinite ? max(1.0, viewportWidth) : 1.0
        let safeContentWidth = contentWidth.isFinite ? max(safeWidth, contentWidth) : safeWidth
        let actualMaxOffsetX = max(0.0, safeContentWidth - safeWidth)
        let safeOffsetX = contentOffsetX.isFinite ? contentOffsetX : 0.0
        let safeTargetX = targetOffsetX.isFinite ? targetOffsetX : safeOffsetX
        let safeVelocityX = velocityX.isFinite ? velocityX : 0.0

        let pullThreshold = 26.0

        let overPulledRight = safeOffsetX > actualMaxOffsetX + pullThreshold && safeVelocityX >= -0.15
        let flickedPastEnd = dragStartPage >= lastPage
            && (safeVelocityX > 0.30 || (safeOffsetX > actualMaxOffsetX + 12.0 && safeVelocityX >= -0.15))
        let singlePageForward = lastPage == 0
            && (safeVelocityX > 0.25 || (safeOffsetX > 18.0 && safeVelocityX >= -0.15))

        if overPulledRight || flickedPastEnd || singlePageForward {
            return .nextChapter
        }

        let overPulledLeft = safeOffsetX < -pullThreshold && safeVelocityX <= 0.15
        let flickedPastStart = dragStartPage <= 0
            && (safeVelocityX < -0.30 || (safeOffsetX < -12.0 && safeVelocityX <= 0.15))
        let singlePageBackward = lastPage == 0
            && (safeVelocityX < -0.25 || (safeOffsetX < -18.0 && safeVelocityX <= 0.15))

        if overPulledLeft || flickedPastStart || singlePageBackward {
            return .previousChapter
        }

        let targetPage = pageIndex(
            forOffsetX: safeTargetX,
            viewportWidth: safeWidth,
            contentWidth: safeContentWidth,
            pageCount: safePageCount
        )
        return .stayInChapter(targetPage: targetPage)
    }
}
