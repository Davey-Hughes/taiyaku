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
    /// The pill that stands in the row. The row only keeps its room: `StandingHighlightMatchPill` draws it.
    var pill: BookHighlightMatchPill?

    @Namespace private var identity

    var body: some View {
        Group {
            if let pill {
                ReadingLineWithPill {
                    measuredName
                    pill.face
                        .hidden()
                        .accessibilityHidden(true)
                    progress
                }
            } else {
                HStack {
                    measuredName
                    Spacer()
                    progress
                }
            }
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

    private var measuredName: some View {
        name.background {
            GeometryReader { proxy in
                Color.clear.preference(key: ReadingLineTitleFrameKey.self, value: proxy.frame(in: .global))
            }
        }
    }

    fileprivate var name: some View {
        Text(title)
            .font(.caption)
            .lineLimit(1)
            .contentTransition(.identity)
    }

    fileprivate var progress: some View {
        Text(readout)
            .font(.caption.weight(.medium).monospacedDigit())
            .lineLimit(1)
            .contentTransition(.identity)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
    }
}

/// The row of the chapter's name, a pill and the progress, in this order. The pill stands in the middle, and further
/// left only where the progress needs the room. The name has what is left. The row is as high as its text, so that the
/// pill, which is higher, does not move it.
private struct ReadingLineWithPill: Layout {
    /// Between the pill and the text on either side.
    private static let gap: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        return CGSize(
            width: proposal.width ?? sizes.map(\.width).reduce(2 * Self.gap, +),
            height: max(sizes[0].height, sizes[2].height)
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (name, pill, progress) = (subviews[0], subviews[1], subviews[2])
        let pillWidth = pill.sizeThatFits(.unspecified).width
        let progressStart = bounds.maxX - progress.sizeThatFits(.unspecified).width
        let pillStart = min(bounds.midX - pillWidth / 2, progressStart - Self.gap - pillWidth)
        name.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: max(0, pillStart - Self.gap - bounds.minX), height: nil)
        )
        pill.place(at: CGPoint(x: pillStart, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        progress.place(at: CGPoint(x: progressStart, y: bounds.midY), anchor: .leading, proposal: .unspecified)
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
    var pill: BookHighlightMatchPill?

    var body: some View {
        ReadingLine(title: title, readout: readout, pill: pill)
            .modifier(ReadingLineInk(theme: theme, menuShare: isMenuOpen ? 1 : 0))
            .modifier(ReadingLinePlace(isRegularWidth: isRegularWidth))
            .allowsHitTesting(false)
    }
}

/// The highlight match mode's pill, in the room that `StandingReadingLine` keeps for it. It has a layer of its own,
/// because the line takes no taps and stays while the pill comes and goes.
struct StandingHighlightMatchPill: View {
    let pill: BookHighlightMatchPill
    let title: String
    /// Nil where chapter and progress are not shown: the pill then gives way to nothing.
    let readout: String?
    let isRegularWidth: Bool

    var body: some View {
        // The line's text gives the pill the line's height and the progress its room. The pill alone goes by a space, so
        // that its height on the page does not hang on the name, which can be empty.
        let line = ReadingLine(title: readout == nil ? " " : title, readout: readout ?? "")
        ReadingLineWithPill {
            line.name
                .hidden()
                .accessibilityHidden(true)
            pill
            line.progress
                .hidden()
                .accessibilityHidden(true)
        }
        .dynamicTypeSize(...ReadingLine.largestTypeSize)
        .modifier(ReadingLinePlace(isRegularWidth: isRegularWidth))
    }
}

/// Where the row stands at the bottom of the screen: where the menu's bar leaves room for it.
private struct ReadingLinePlace: ViewModifier {
    let isRegularWidth: Bool

    func body(content: Content) -> some View {
        VStack {
            Spacer()
            content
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
