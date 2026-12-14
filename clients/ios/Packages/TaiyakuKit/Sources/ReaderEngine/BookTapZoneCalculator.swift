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
