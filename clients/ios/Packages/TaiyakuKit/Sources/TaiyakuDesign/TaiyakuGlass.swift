import SwiftUI

/// Visual role for a Liquid Glass surface, distinguishing media-overlay chrome from regular app chrome.
public enum TaiyakuGlassSurfaceRole: Sendable, Equatable {
    /// Translucent smoked glass intended to float over manga pages or artwork.
    case mediaOverlay(tintOpacity: Double = 0.42)
    /// Standard system-adaptive glass for toolbars, floating bars, and app-level chrome.
    case regularChrome

    /// Whether the surface selects `Glass.clear` on iOS 26+ rather than `Glass.regular`.
    public var usesClearGlass: Bool {
        switch self {
        case .mediaOverlay:
            true
        case .regularChrome:
            false
        }
    }

    /// Tint opacity clamped to `0...1` for `.mediaOverlay`, or `0` for `.regularChrome`.
    public var clampedTintOpacity: Double {
        switch self {
        case let .mediaOverlay(tintOpacity):
            min(max(tintOpacity, 0), 1)
        case .regularChrome:
            0
        }
    }
}

#if canImport(UIKit)
/// Groups adjacent Liquid Glass surfaces on iOS 26+ so they morph and share sampling regions.
@MainActor
public struct TaiyakuGlassGroup<Content: View>: View {
    private let spacing: CGFloat
    private let content: Content

    public init(spacing: CGFloat = 10, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

public extension View {
    /// Applies a Liquid Glass surface on iOS 26+ with material-and-stroke fallbacks on iOS 17–18.
    func taiyakuGlassSurface<S: InsettableShape>(
        in shape: S,
        role: TaiyakuGlassSurfaceRole = .regularChrome,
        interactive: Bool = false,
        tint: Color? = nil
    ) -> some View {
        taiyakuGlassSurface(in: shape, touches: shape, role: role, interactive: interactive, tint: tint)
    }

    /// The same surface, taking touches in a shape of its own. No control in the glass gets a touch outside
    /// that shape, so it has to reach past the glass where the controls do.
    @ViewBuilder
    func taiyakuGlassSurface<S: InsettableShape, T: Shape>(
        in shape: S,
        touches: T,
        role: TaiyakuGlassSurfaceRole = .regularChrome,
        interactive: Bool = false,
        tint: Color? = nil
    ) -> some View {
        if #available(iOS 26.0, *) {
            let base = role.usesClearGlass ? Glass.clear : Glass.regular
            let effectiveTint = tint ?? (role.usesClearGlass ? TaiyakuPalette.ink.opacity(role.clampedTintOpacity) : nil)
            let tinted = effectiveTint.map { base.tint($0) } ?? base
            let configured = interactive ? tinted.interactive() : tinted
            // Glass takes no touches of its own. Without the shape they can go to what lies below, even on
            // a button in the glass. The surfaces for older systems have the shape too, so that touches do
            // the same there. Where the glass has no control the shape is not enough: a tap on a title
            // can still go to a page below, and one beside a button can press it, unless a gesture takes it.
            self.glassEffect(configured, in: shape)
                .contentShape(touches)
        } else {
            switch role {
            case .mediaOverlay:
                self
                    .background {
                        shape.fill(.ultraThinMaterial)
                            .environment(\.colorScheme, .dark)
                            .overlay(shape.fill(tint ?? TaiyakuPalette.ink.opacity(role.clampedTintOpacity)))
                    }
                    .overlay(
                        shape
                            .stroke(Color.white.opacity(0.18), lineWidth: 1)
                            .clipShape(shape)
                            .allowsHitTesting(false)
                    )
                    .contentShape(touches)
            case .regularChrome:
                self
                    .background {
                        if let tint {
                            shape.fill(tint)
                        } else {
                            shape.fill(.ultraThinMaterial)
                        }
                    }
                    .overlay {
                        if tint == nil {
                            shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(touches)
            }
        }
    }

    /// Styles a lightweight smoked Ink badge overlaid on repeating cover art inside scroll grids.
    /// Avoids per-cell live `.glassEffect` backdrop lenses so adaptive sidebar/grid animations stay smooth.
    /// Callers must provide light foreground content (e.g. `.white`) so contrast remains high in both Light and Dark modes.
    func taiyakuCoverBadge<S: InsettableShape>(in shape: S) -> some View {
        self
            .background(shape.fill(TaiyakuPalette.ink.opacity(0.76)))
            .overlay(
                shape.strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75)
                    .allowsHitTesting(false)
            )
    }

    /// Styles an interactive pill embedded inside a translucent reader HUD bar.
    func taiyakuEmbeddedControlPill(active: Bool) -> some View {
        self
            .background(
                Capsule().fill(
                    active
                        ? TaiyakuPalette.readerAccent.opacity(0.90)
                        : TaiyakuPalette.ink.opacity(0.64)
                )
            )
            .overlay(
                Capsule().strokeBorder(
                    active
                        ? TaiyakuPalette.readerAccent
                        : Color.white.opacity(0.28),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
            )
    }

    /// Applies `.glass` / `.glassProminent` button styling on iOS 26+ and bordered equivalents on iOS 17–18.
    @ViewBuilder
    func taiyakuGlassButtonStyle(prominent: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            if prominent {
                self.buttonStyle(.glassProminent)
            } else {
                self.buttonStyle(.glass)
            }
        } else {
            if prominent {
                self.buttonStyle(.borderedProminent)
            } else {
                self.buttonStyle(.bordered)
            }
        }
    }
}
#endif
