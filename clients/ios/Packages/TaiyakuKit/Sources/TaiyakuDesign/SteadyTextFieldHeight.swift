import SwiftUI

public extension View {
    /// Gives a text field, or the row content around one, the height of a line of body text at every text size.
    ///
    /// At most text sizes a text field is not as high with text as with its placeholder, and at the usual ones a clear
    /// button beside it can be higher than both. A view that takes its height from them jumps at the first letter.
    func steadyTextFieldHeight() -> some View {
        modifier(SteadyTextFieldHeight())
    }
}

private struct SteadyTextFieldHeight: ViewModifier {
    /// The line height of body text at the default text size.
    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 22

    func body(content: Content) -> some View {
        content.frame(height: height)
    }
}
