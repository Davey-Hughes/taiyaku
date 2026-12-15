import CoreModels
import Foundation

/// Pure-Swift boundary math for detecting deliberate end-of-volume overscroll and edge velocity.
public enum ReaderEndBoundaryDetector: Sendable {
    public static let horizontalOverscrollThreshold: Double = 36.0
    public static let horizontalVelocityThreshold: Double = 0.35
    public static let horizontalEdgeTolerance: Double = 2.0
    public static let verticalOverscrollThreshold: Double = 44.0
    public static let verticalBottomTolerance: Double = 24.0

    /// Returns whether the settled logical slot index is the first slot in the volume.
    public static func isAtHorizontalStart(slotIndex: Int, slotCount: Int) -> Bool {
        slotCount > 0 && slotIndex == 0
    }

    /// Returns whether the settled logical slot index is the final slot in the volume.
    public static func isAtHorizontalEnd(slotIndex: Int, slotCount: Int) -> Bool {
        slotCount > 0 && slotIndex == slotCount - 1
    }

    /// Returns whether a vertical scroll viewport begins near the top of its content.
    public static func isAtVerticalTop(
        contentOffsetY: Double,
        viewportHeight: Double,
        contentHeight: Double
    ) -> Bool {
        guard contentOffsetY.isFinite,
              viewportHeight.isFinite,
              contentHeight.isFinite,
              viewportHeight > 0,
              contentHeight >= 0
        else {
            return false
        }
        return contentOffsetY <= verticalBottomTolerance
    }

    /// Returns whether a vertical scroll viewport begins near the bottom of its content.
    public static func isAtVerticalBottom(
        contentOffsetY: Double,
        viewportHeight: Double,
        contentHeight: Double
    ) -> Bool {
        guard contentOffsetY.isFinite,
              viewportHeight.isFinite,
              contentHeight.isFinite,
              viewportHeight > 0,
              contentHeight >= 0
        else {
            return false
        }
        let maxOffsetY = max(0.0, contentHeight - viewportHeight)
        return contentOffsetY >= maxOffsetY - verticalBottomTolerance
    }

    /// Evaluates whether a horizontal drag release should trigger a start-of-volume retreat.
    public static func shouldTriggerHorizontalStart(
        dragStartWasAtStart: Bool,
        direction: ReadingDirection,
        contentOffsetX: Double,
        viewportWidth: Double,
        contentWidth: Double,
        velocityX: Double
    ) -> Bool {
        guard dragStartWasAtStart,
              contentOffsetX.isFinite,
              viewportWidth.isFinite,
              contentWidth.isFinite,
              velocityX.isFinite,
              viewportWidth > 0,
              contentWidth >= 0
        else {
            return false
        }

        let maxOffsetX = max(0.0, contentWidth - viewportWidth)
        switch direction {
        case .rtl:
            return contentOffsetX > maxOffsetX + horizontalOverscrollThreshold
                || (contentOffsetX >= maxOffsetX - horizontalEdgeTolerance && velocityX > horizontalVelocityThreshold)
        case .ltr:
            return contentOffsetX < -horizontalOverscrollThreshold
                || (contentOffsetX <= horizontalEdgeTolerance && velocityX < -horizontalVelocityThreshold)
        }
    }

    /// Evaluates whether a horizontal drag release should trigger an end-of-volume advance.
    public static func shouldTriggerHorizontalEnd(
        dragStartWasAtEnd: Bool,
        direction: ReadingDirection,
        contentOffsetX: Double,
        viewportWidth: Double,
        contentWidth: Double,
        velocityX: Double
    ) -> Bool {
        guard dragStartWasAtEnd,
              contentOffsetX.isFinite,
              viewportWidth.isFinite,
              contentWidth.isFinite,
              velocityX.isFinite,
              viewportWidth > 0,
              contentWidth >= 0
        else {
            return false
        }

        let maxOffsetX = max(0.0, contentWidth - viewportWidth)
        switch direction {
        case .rtl:
            return contentOffsetX < -horizontalOverscrollThreshold
                || (contentOffsetX <= horizontalEdgeTolerance && velocityX < -horizontalVelocityThreshold)
        case .ltr:
            return contentOffsetX > maxOffsetX + horizontalOverscrollThreshold
                || (contentOffsetX >= maxOffsetX - horizontalEdgeTolerance && velocityX > horizontalVelocityThreshold)
        }
    }

    /// Evaluates whether a vertical drag release pulled sufficiently past the top edge.
    public static func shouldTriggerVerticalStart(
        dragStartWasAtTop: Bool,
        contentOffsetY: Double,
        viewportHeight: Double,
        contentHeight: Double
    ) -> Bool {
        guard dragStartWasAtTop,
              contentOffsetY.isFinite,
              viewportHeight.isFinite,
              contentHeight.isFinite,
              viewportHeight > 0,
              contentHeight >= 0
        else {
            return false
        }
        return contentOffsetY < -verticalOverscrollThreshold
    }

    /// Evaluates whether a vertical drag release pulled sufficiently past the bottom edge.
    public static func shouldTriggerVerticalEnd(
        dragStartWasAtBottom: Bool,
        contentOffsetY: Double,
        viewportHeight: Double,
        contentHeight: Double
    ) -> Bool {
        guard dragStartWasAtBottom,
              contentOffsetY.isFinite,
              viewportHeight.isFinite,
              contentHeight.isFinite,
              viewportHeight > 0,
              contentHeight >= 0
        else {
            return false
        }

        let maxOffsetY = max(0.0, contentHeight - viewportHeight)
        return contentOffsetY > maxOffsetY + verticalOverscrollThreshold
    }
}
