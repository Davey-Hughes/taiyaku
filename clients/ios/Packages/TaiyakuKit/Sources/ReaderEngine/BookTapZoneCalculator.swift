import CoreModels
import Foundation

/// Action resolved from tapping a horizontal fraction of the ebook reader viewport.
public enum BookTapZoneAction: Sendable, Equatable, Hashable {
    case previousPage
    case nextPage
    case toggleHUD
}

/// Pure-Swift tap-zone classifier for LTR and RTL ebooks.
public enum BookTapZoneCalculator {
    public static let edgeFraction: Double = 0.28

    public static func action(forXFraction xFraction: Double, isRTL: Bool) -> BookTapZoneAction {
        let clamped = xFraction.isFinite ? min(max(xFraction, 0.0), 1.0) : 0.5
        if clamped < edgeFraction {
            return isRTL ? .nextPage : .previousPage
        }
        if clamped > (1.0 - edgeFraction) {
            return isRTL ? .previousPage : .nextPage
        }
        return .toggleHUD
    }
}

/// Pure-Swift touch drift and duration policy that keeps rapid page-turn taps from
/// slipping into `UIScrollView` swipe drags while still handing off intentional swipes.
public struct BookTapGesturePolicy: Sendable {
    public static let rapidTapBurstWindow: TimeInterval = 0.65
    public static let maxTapDuration: TimeInterval = 0.28

    private var lastPageTurnTapTimestamp: TimeInterval?

    public init() {}

    public func allowableMovement(
        layoutMode: BookLayoutMode,
        pageTransition: BookPageTransition,
        at timestamp: TimeInterval
    ) -> Double {
        guard layoutMode == .paged else {
            return 12.0
        }
        let inRapidBurst: Bool
        if let last = lastPageTurnTapTimestamp, timestamp.isFinite, last.isFinite {
            let elapsed = timestamp - last
            inRapidBurst = elapsed >= 0 && elapsed <= Self.rapidTapBurstWindow
        } else {
            inRapidBurst = false
        }
        switch pageTransition {
        case .instant:
            return inRapidBurst ? 48.0 : 24.0
        case .fade, .slide:
            return inRapidBurst ? 28.0 : 16.0
        }
    }

    public func shouldRecognizeTap(
        dx: Double,
        dy: Double,
        duration: TimeInterval,
        layoutMode: BookLayoutMode,
        pageTransition: BookPageTransition,
        at timestamp: TimeInterval
    ) -> Bool {
        guard dx.isFinite, dy.isFinite, duration.isFinite, timestamp.isFinite else {
            return false
        }
        guard duration >= 0 && duration <= Self.maxTapDuration else {
            return false
        }
        let limit = allowableMovement(
            layoutMode: layoutMode,
            pageTransition: pageTransition,
            at: timestamp
        )
        return hypot(dx, dy) <= limit
    }

    public mutating func recordPageTurnTap(at timestamp: TimeInterval) {
        if timestamp.isFinite {
            lastPageTurnTapTimestamp = timestamp
        }
    }

    public mutating func recordDragOrReset() {
        lastPageTurnTapTimestamp = nil
    }
}
