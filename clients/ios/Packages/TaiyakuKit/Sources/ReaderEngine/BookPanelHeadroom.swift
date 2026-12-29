#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign

/// The room above the docked search panel's field, which the status bar takes when it shows.
///
/// It is kept while the bar is hidden. The bar goes when typing starts and comes back with the menu, and the field
/// under the reader's eyes and fingers is not to move each time.
struct BookPanelHeadroom {
    private(set) var height: CGFloat = 0

    /// - Parameter top: What the safe area takes at the top right now. That is nothing only where the bar is hidden: a
    ///   window below the top of the screen keeps some room without a bar, and less than one with a bar at the top.
    mutating func note(top: CGFloat) {
        if top > 0 { height = top }
    }
}

extension View {
    /// Has `headroom` follow the safe area of a reader's whole view.
    func notesPanelHeadroom(_ headroom: Binding<BookPanelHeadroom>) -> some View {
        onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { top in
            headroom.wrappedValue.note(top: top)
        }
    }

    /// Places the docked search panel below `headroom`, wherever the safe area begins, with its colour up to the
    /// window's edge.
    ///
    /// It goes by where the panel stands and not by the safe area. A panel that slides out as the status bar goes stays
    /// where it was laid out, but is told of the new safe area.
    func belowPanelHeadroom(_ headroom: BookPanelHeadroom) -> some View {
        GeometryReader { proxy in
            let top = proxy.frame(in: .global).minY
            self
                .padding(.top, max(0, headroom.height - top))
                .background { TaiyakuTheme.surfaceGrouped.padding(.top, -top) }
        }
    }
}
#endif
