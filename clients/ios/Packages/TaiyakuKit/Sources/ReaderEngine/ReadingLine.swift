#if canImport(UIKit)
import CoreModels
import SwiftUI
import TaiyakuDesign

/// The chapter and progress row. The page reserves one caption line for it, so it never wraps.
struct ReadingLine: View {
    /// Larger type leaves the title no room beside the progress. The page's reserve stops here too.
    static let largestTypeSize = DynamicTypeSize.accessibility1

    let title: String
    let readout: String

    @Namespace private var identity

    var body: some View {
        HStack {
            Text(title)
                .font(.caption)
                .lineLimit(1)
                .contentTransition(.identity)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: ReadingLineTitleFrameKey.self, value: proxy.frame(in: .global))
                    }
                }
            Spacer()
            Text(readout)
                .font(.caption.weight(.medium).monospacedDigit())
                .lineLimit(1)
                .contentTransition(.identity)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
        }
        .dynamicTypeSize(...Self.largestTypeSize)
        .transaction { $0.animation = nil }
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: ReadingLineMarksKey.self,
                    value: [ReadingLineMark(id: identity, frame: proxy.frame(in: .global))]
                )
            }
        }
    }
}

/// One drawn row: its identity lasts as long as the row stays mounted.
struct ReadingLineMark: Equatable {
    let id: Namespace.ID
    let frame: CGRect
}

/// The rows on screen. Only tests read it, to check that one row stays where it is.
struct ReadingLineMarksKey: PreferenceKey {
    static var defaultValue: [ReadingLineMark] { [] }

    static func reduce(value: inout [ReadingLineMark], nextValue: () -> [ReadingLineMark]) {
        value += nextValue()
    }
}

/// Where the chapter title is drawn. Only tests read it, to see how much of it the readout leaves.
struct ReadingLineTitleFrameKey: PreferenceKey {
    static var defaultValue: CGRect? { nil }

    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        value = value ?? nextValue()
    }
}

/// The one row a reader draws, above the menu's bars. It stays mounted while the menu opens and
/// closes under it, so it can neither move nor fade then.
struct StandingReadingLine: View {
    let title: String
    let readout: String
    let isRegularWidth: Bool
    let isMenuOpen: Bool
    let theme: BookTheme

    var body: some View {
        VStack {
            Spacer()
            ReadingLine(title: title, readout: readout)
                .modifier(ReadingLineInk(theme: theme, menuShare: isMenuOpen ? 1 : 0))
                .padding(
                    .horizontal,
                    TaiyakuChromeMetrics.horizontalFloatMargin + TaiyakuChromeMetrics.hudContentInset
                )
                .padding(
                    .bottom,
                    TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: isRegularWidth)
                        + TaiyakuChromeMetrics.hudBottomPadding
                )
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        .ignoresSafeArea(edges: .bottom)
        .allowsHitTesting(false)
    }
}

/// Colours the row between the page's muted colour and the menu's secondary one. The share is what
/// animates, because the row itself turns animation off to keep its text from sliding.
struct ReadingLineInk: ViewModifier, Animatable {
    let theme: BookTheme
    /// 0 on the bare page, 1 on the open menu.
    var menuShare: Double

    @Environment(\.colorSchemeContrast) private var contrast

    nonisolated var animatableData: Double {
        get { menuShare }
        set { menuShare = newValue }
    }

    func body(content: Content) -> some View {
        content
            .foregroundStyle(Color(uiColor: Self.color(theme: theme, menuShare: menuShare, contrast: contrast)))
            .preference(key: ReadingLineMenuShareKey.self, value: menuShare)
    }

    /// The theme picks the menu's light or dark colour, so that the row suits the page behind the
    /// glass whatever the system's appearance is. Increase Contrast has a stronger one of each, and on
    /// the bare page the full muted colour, which small text needs there to reach 4.5:1 in every theme.
    static func color(theme: BookTheme, menuShare: Double, contrast: ColorSchemeContrast) -> UIColor {
        let muted = theme.mutedTextRGB
        let page = UIColor(red: muted.r, green: muted.g, blue: muted.b, alpha: contrast == .increased ? 1 : 0.85)
        let menu = UIColor.secondaryLabel.resolvedColor(
            with: UITraitCollection { traits in
                traits.userInterfaceStyle = theme.isDark ? .dark : .light
                traits.accessibilityContrast = contrast == .increased ? .high : .normal
            }
        )
        let share = min(max(menuShare, 0), 1)
        func parts(_ color: UIColor) -> [CGFloat] {
            var (red, green, blue, alpha) = (CGFloat.zero, CGFloat.zero, CGFloat.zero, CGFloat.zero)
            color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            return [red, green, blue, alpha]
        }
        let mixed = zip(parts(page), parts(menu)).map { $0 + ($1 - $0) * share }
        return UIColor(red: mixed[0], green: mixed[1], blue: mixed[2], alpha: mixed[3])
    }
}

/// How far the row's colour has gone to the menu's. Only tests read it, to see that it does not jump.
struct ReadingLineMenuShareKey: PreferenceKey {
    static var defaultValue: Double? { nil }

    static func reduce(value: inout Double?, nextValue: () -> Double?) {
        value = value ?? nextValue()
    }
}

/// Goes to the chapter before or after, from its end of the menu's bottom bar.
struct ReaderChapterButton: View {
    enum Direction {
        case previous, next
    }

    let direction: Direction
    let isEnabled: Bool
    let action: () -> Void

    /// The room that the button takes in the row.
    static let side: CGFloat = 32
    /// How far taps reach into the free room above and below the row, and towards the end of the bar.
    /// They make the button 44 pt large without a share of the gap beside the slider.
    private static let reach = (vertical: CGFloat(6), outward: CGFloat(12))

    var body: some View {
        let outer: Edge.Set = direction == .previous ? .leading : .trailing
        Button(action: action) {
            Image(systemName: direction == .previous ? "chevron.backward.to.line" : "chevron.forward.to.line")
                .font(.subheadline.weight(.semibold))
                .frame(width: Self.side, height: Self.side)
                .padding(.vertical, Self.reach.vertical)
                .padding(outer, Self.reach.outward)
                .contentShape(Rectangle())
        }
        .takesTaps()
        .padding(.vertical, -Self.reach.vertical)
        .padding(outer, -Self.reach.outward)
        .disabled(!isEnabled)
        .accessibilityLabel(direction == .previous ? "Previous Chapter" : "Next Chapter")
    }
}

/// The menu's bottom bar: a reader's controls above the room for its `StandingReadingLine`.
struct ReaderBottomBar<Controls: View>: View {
    let title: String
    let readout: String
    let isRegularWidth: Bool
    /// One row that begins and ends with a `ReaderChapterButton`. What stands between has to be marked with
    /// `takesTaps`, or it takes neither taps nor drags.
    @ViewBuilder let controls: Controls

    private var glass: RoundedRectangle {
        RoundedRectangle(cornerRadius: TaiyakuChromeMetrics.hudCornerRadius, style: .continuous)
    }

    var body: some View {
        VStack(spacing: 8) {
            controls
            // Kept to the row's own height, which follows the text size and the title's script.
            ReadingLine(title: title, readout: readout)
                .hidden()
                .accessibilityHidden(true)
                .transformPreference(ReadingLineMarksKey.self) { $0 = [] }
                .transformPreference(ReadingLineTitleFrameKey.self) { $0 = nil }
        }
        .padding(.horizontal, TaiyakuChromeMetrics.hudContentInset)
        .padding(.top, 10)
        .padding(.bottom, TaiyakuChromeMetrics.hudBottomPadding)
        .taiyakuGlassSurface(in: glass, role: .regularChrome)
        .keepsTaps(in: glass)
        .padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)
        .padding(.bottom, TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: isRegularWidth))
    }
}
#endif
