#if canImport(UIKit)
import UIKit
#endif

/// The only code that sets `isIdleTimerDisabled`. The screen stays on while any reason holds.
@MainActor
final class ScreenAwake {
    enum Reason: Hashable { case refresh }

    private(set) var reasons: Set<Reason> = []
    private let apply: @MainActor (Bool) -> Void

    init(apply: @escaping @MainActor (Bool) -> Void = ScreenAwake.setIdleTimer) {
        self.apply = apply
    }

    func set(_ reason: Reason, holds: Bool) {
        let wasHeld = !reasons.isEmpty
        if holds {
            reasons.insert(reason)
        } else {
            reasons.remove(reason)
        }
        let isHeld = !reasons.isEmpty
        if isHeld != wasHeld {
            apply(isHeld)
        }
    }

    static func setIdleTimer(disabled: Bool) {
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = disabled
        #endif
    }
}
