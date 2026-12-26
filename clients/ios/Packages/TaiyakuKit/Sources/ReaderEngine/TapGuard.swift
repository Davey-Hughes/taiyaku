import SwiftUI

extension View {
    /// Makes a tap on this glass that is on no control do nothing. Otherwise it can go to the page below, or press a
    /// control nearby. The controls have to be marked with `takesTaps`: over one that is not, the guard takes the
    /// taps. In a gap of a single point the control beside it still answers.
    func keepsTaps(in glass: some Shape, isOn: Bool = true) -> some View {
        covered(in: glass) { TapGuard(shape: $0).allowsHitTesting(isOn) }
            // The guard is a box. This cuts its corners off, and those of a control that go past the glass.
            .contentShape(glass)
    }

    /// Lays a cover over the glass that leaves out its enabled controls. Apart from the guard, so that a test can
    /// paint one and see it.
    func covered<Glass: Shape>(
        in glass: Glass,
        @ViewBuilder by cover: @escaping (AroundControls<Glass>) -> some View
    ) -> some View {
        overlayPreferenceValue(TapAreasKey.self) { areas in
            GeometryReader { proxy in
                cover(AroundControls(glass: glass, controls: areas.map { proxy[$0] }))
            }
        }
    }

    /// Marks a control in glass that `keepsTaps`. The control has to take taps in all of its frame, because the
    /// guard leaves all of it open. Disabled, it takes none, and the guard does: for that this has to
    /// stand before `.disabled`, which reaches only what is inside it. Marked controls may touch but not overlap: by
    /// the even-odd rule the guard takes what two of them share, and that part is dead for both.
    func takesTaps() -> some View {
        modifier(TapArea())
    }
}

private struct TapArea: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content.anchorPreference(key: TapAreasKey.self, value: .bounds) { isEnabled ? [$0] : [] }
    }
}

private struct TapAreasKey: PreferenceKey {
    static var defaultValue: [Anchor<CGRect>] { [] }

    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value += nextValue()
    }
}

/// The box around the glass with its controls cut out, for the even-odd rule. Rectangles only: iOS can find a point
/// in the very middle of a control to be inside a curved path that the control was subtracted from.
struct AroundControls<Glass: Shape>: Shape {
    let glass: Glass
    let controls: [CGRect]

    /// The controls' frames are where they are drawn, so nothing is to be mirrored for a right-to-left interface.
    var layoutDirectionBehavior: LayoutDirectionBehavior { .fixed }

    func path(in rect: CGRect) -> Path {
        var path = Path(glass.path(in: rect).boundingRect)
        path.addRects(controls)
        return path
    }
}

/// Lies over the glass, not behind it, so that it also takes a tap on a text or on a disabled button. A button answers
/// taps some way outside itself unless they fall on something else: a tap beside a chapter button must not leap to
/// another chapter, and one on the count of matches must not go to the next match.
private struct TapGuard<Area: Shape>: View {
    let shape: Area

    var body: some View {
        Color.clear
            .contentShape(shape, eoFill: true)
            .onTapGesture {}
            .accessibilityHidden(true)
    }
}
