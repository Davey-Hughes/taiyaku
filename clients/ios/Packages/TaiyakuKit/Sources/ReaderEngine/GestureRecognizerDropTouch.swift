#if canImport(UIKit)
import UIKit

extension UIGestureRecognizer {
    /// Takes the touch that is under way from the recognizer.
    func dropTouch() {
        guard isEnabled else { return }
        isEnabled = false
        isEnabled = true
    }
}
#endif
