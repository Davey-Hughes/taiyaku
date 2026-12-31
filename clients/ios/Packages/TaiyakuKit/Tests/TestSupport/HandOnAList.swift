#if canImport(UIKit)
import UIKit

/// Has a list say that it is moved by hand while a test's hand is on it. The methods are put into the list's class,
/// which is SwiftUI's own and cannot be named to override: an object that is observed must keep the class it has.
/// They stay there for the tests that follow, so every other list answers as before.
@MainActor
public enum HandOnAList {
    /// What a list says of itself while it is moved by hand.
    public enum Motion: CaseIterable, Sendable {
        case tracking, dragging, decelerating

        fileprivate var selector: Selector {
            switch self {
            case .tracking: #selector(getter: UIScrollView.isTracking)
            case .dragging: #selector(getter: UIScrollView.isDragging)
            case .decelerating: #selector(getter: UIScrollView.isDecelerating)
            }
        }
    }

    private static var hand: (list: UIScrollView, motion: Motion)?
    private static var classes: [AnyClass] = []

    public static func put(on list: UIScrollView, as motion: Motion = .dragging) {
        // The class it had before it was observed.
        let listClass: AnyClass = list.classForCoder
        if !classes.contains(where: { $0 === listClass }) {
            classes.append(listClass)
            for motion in Motion.allCases { teach(listClass, motion) }
        }
        hand = (list, motion)
    }

    public static func takeAway() { hand = nil }

    private static func teach(_ listClass: AnyClass, _ motion: Motion) {
        typealias Answer = @convention(c) @MainActor (UIScrollView, Selector) -> Bool
        let selector = motion.selector
        guard let method = class_getInstanceMethod(listClass, selector) else { return }
        let own = unsafeBitCast(method_getImplementation(method), to: Answer.self)
        let answer: @convention(block) @MainActor (UIScrollView) -> Bool = { list in
            guard let hand, hand.list === list else { return own(list, selector) }
            return hand.motion == motion
        }
        class_replaceMethod(
            listClass, selector, imp_implementationWithBlock(answer), method_getTypeEncoding(method)
        )
    }
}
#endif
