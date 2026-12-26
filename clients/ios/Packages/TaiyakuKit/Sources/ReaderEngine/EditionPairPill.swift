#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign

/// The two editions of a side-by-side view, each named over the side it labels, with the swap
/// button between them. Both sides are as wide as the wider name where there is room, so that the button
/// is still under the finger after a swap. Elsewhere the pill is as wide as its names need, and it
/// shortens them to fit where it is put. All three take taps in at least 44 pt of height, a little more
/// than the glass has at the default text size.
struct EditionPairPill<LeadingMenu: View, TrailingMenu: View>: View {
    private let leadingTitle: String
    private let trailingTitle: String
    private let leadingLabel: String
    private let trailingLabel: String
    private let role: TaiyakuGlassSurfaceRole
    private let canSwap: Bool
    private let onSwap: () -> Void
    private let leadingMenu: LeadingMenu
    private let trailingMenu: TrailingMenu

    @ScaledMetric(relativeTo: .caption2) private var chevronWidth: CGFloat = 11
    @ScaledMetric(relativeTo: .caption) private var scaledWidestName: CGFloat = EditionPairRow.widestName
    private let chevronSpacing: CGFloat = 4

    init(
        leadingTitle: String,
        trailingTitle: String,
        leadingLabel: String,
        trailingLabel: String,
        role: TaiyakuGlassSurfaceRole,
        canSwap: Bool,
        onSwap: @escaping () -> Void,
        @ViewBuilder leadingMenu: () -> LeadingMenu,
        @ViewBuilder trailingMenu: () -> TrailingMenu
    ) {
        self.leadingTitle = leadingTitle
        self.trailingTitle = trailingTitle
        self.leadingLabel = leadingLabel
        self.trailingLabel = trailingLabel
        self.role = role
        self.canSwap = canSwap
        self.onSwap = onSwap
        self.leadingMenu = leadingMenu()
        self.trailingMenu = trailingMenu()
    }

    var body: some View {
        EditionPairRow(
            spacing: 8,
            chevronRoom: chevronSpacing + chevronWidth,
            widestNameInOwnRow: max(EditionPairRow.widestName, scaledWidestName)
        ) {
            Menu {
                leadingMenu
            } label: {
                name(leadingTitle)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: EditionPairPillLeadingNameFrameKey.self,
                                value: proxy.frame(in: .global)
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: EditionPairTouch.side)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(leadingLabel)
            .accessibilityValue(leadingTitle)
            .takesTaps()

            Button(action: onSwap) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(TaiyakuPalette.text)
                    .frame(width: EditionPairRow.buttonSize.width, height: EditionPairRow.buttonSize.height)
                    .taiyakuEmbeddedControlPill(active: false)
                    .frame(width: EditionPairTouch.side, height: EditionPairTouch.side)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .takesTaps()
            .disabled(!canSwap)
            .accessibilityLabel("Swap Editions")

            Menu {
                trailingMenu
            } label: {
                name(trailingTitle)
                    .frame(maxWidth: .infinity, minHeight: EditionPairTouch.side)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(trailingLabel)
            .accessibilityValue(trailingTitle)
            .takesTaps()

            // For the row to measure: the menus take any width they are given, and are taller than they look.
            name(leadingTitle).hidden()
            name(trailingTitle).hidden()
        }
        .padding(.horizontal, EditionPairTouch.pillInset)
        .padding(.vertical, 6)
        .taiyakuGlassSurface(in: Capsule(), touches: EditionPairTouch(), role: role)
        .keepsTaps(in: EditionPairTouch())
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: EditionPairPillFrameKey.self, value: proxy.frame(in: .global))
            }
        }
        // The names follow the pages, which a right-to-left interface does not move.
        .environment(\.layoutDirection, .leftToRight)
    }

    private func name(_ title: String) -> some View {
        HStack(spacing: chevronSpacing) {
            Text(title)
                .lineLimit(1)
                .truncationMode(.tail)
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.semibold))
                .frame(width: chevronWidth)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(isOverMedia ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
        .shadow(color: .black.opacity(isOverMedia ? 0.55 : 0), radius: 1.5, y: 0.5)
        .padding(.vertical, 4)
    }

    private var isOverMedia: Bool {
        if case .mediaOverlay = role { true } else { false }
    }
}

/// Where the pill takes taps: on its glass, and as far above and below it as its controls reach. A tap past
/// that is for the page or for the buttons beside and above the pill.
private struct EditionPairTouch: Shape {
    /// The least that a finger needs.
    static let side: CGFloat = 44
    /// The glass beyond the outer end of each name.
    static let pillInset: CGFloat = 12

    func path(in rect: CGRect) -> Path {
        let controls = rect.insetBy(dx: Self.pillInset, dy: min(0, (rect.height - Self.side) / 2))
        return Capsule().path(in: rect).union(Path(controls))
    }
}

/// Where the pill's glass is drawn. Only tests read it, to see where the pill stands.
struct EditionPairPillFrameKey: PreferenceKey {
    static var defaultValue: CGRect? { nil }

    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        value = value ?? nextValue()
    }
}

/// Where the leading name is drawn. Only tests read it, to see which side it stands on.
struct EditionPairPillLeadingNameFrameKey: PreferenceKey {
    static var defaultValue: CGRect? { nil }

    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        value = value ?? nextValue()
    }
}

/// Lays out a menu, the swap button and a menu, and measures the names from two hidden copies after them.
/// Names are cut at 200 pt, or further out for larger text where the pill has the row to itself. Both menus
/// take the wider name's width where the offered width has room for that, or else each its own. Where it is
/// too small even for those, the names are cut to share all of it, and a short one leaves its spare room to
/// the other. Asked for its least width, the row answers with names cut at 120 pt. It is as tall as what is
/// drawn in it: the controls stand out above and below, and the button on its sides too, into the spacing.
private struct EditionPairRow: Layout {
    /// The swap button as it is drawn.
    static let buttonSize = CGSize(width: 30, height: 28)
    /// The widest that a name's text may be beside other controls.
    static let widestName: CGFloat = 200
    /// Below this a name says too little to stand beside other controls. In a row of its own the pill
    /// has nowhere else to go, so there a narrow screen may cut names shorter still.
    static let leastName: CGFloat = 120

    let spacing: CGFloat
    /// What the arrow beside a name's text takes.
    let chevronRoom: CGFloat
    /// The widest that a name's text may be where the pill has the row to itself. The row is that when it is
    /// offered a height: `ReaderTopBar` offers none beside its buttons.
    let widestNameInOwnRow: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(
            width: plan(proposal, subviews).width,
            height: subviews.dropFirst(3).map { $0.sizeThatFits(.unspecified).height }.reduce(Self.buttonSize.height, max)
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let plan = plan(ProposedViewSize(width: bounds.width, height: proposal.height), subviews)
        var x = bounds.minX + max(0, bounds.width - plan.width) / 2
        for (subview, width) in zip(subviews, plan.widths) {
            subview.place(
                at: CGPoint(x: x + width / 2, y: bounds.midY),
                anchor: .center,
                proposal: ProposedViewSize(width: width, height: nil)
            )
            x += width + spacing
        }
        for copy in subviews.dropFirst(plan.widths.count) {
            copy.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: .zero)
        }
    }

    /// The row's width, and those of the menu, the button and the menu in it. Offered the width it
    /// answers with, the row has to come out the same, because that is how it is placed.
    private func plan(_ proposal: ProposedViewSize, _ subviews: Subviews) -> (width: CGFloat, widths: [CGFloat]) {
        guard subviews.count == 5 else { return (0, []) }
        let offered = proposal.width
        let widestName = proposal.height == nil ? Self.widestName : widestNameInOwnRow
        let button = Self.buttonSize.width
        let copies = [subviews[3], subviews[4]]
        let ideal = copies.map { $0.sizeThatFits(.unspecified).width }

        func row(_ names: [CGFloat]) -> (width: CGFloat, widths: [CGFloat]) {
            (names[0] + button + names[1] + 2 * spacing, [names[0], button, names[1]])
        }
        func capped(at cap: CGFloat) -> [CGFloat] {
            // Measured, because shortened text ends short of its cap.
            zip(copies, ideal).map { copy, width in
                copy.sizeThatFits(ProposedViewSize(width: min(width, cap + chevronRoom), height: nil)).width
            }
        }
        func fits(_ row: (width: CGFloat, widths: [CGFloat])) -> Bool {
            offered.map { row.width <= $0 + 0.01 } ?? true
        }

        let names = capped(at: widestName)
        let wider = max(names[0], names[1])
        let even = row([wider, wider])
        if fits(even) { return even }
        let widest = row(names)
        if fits(widest) { return widest }
        let least = row(capped(at: Self.leastName))
        guard let offered, offered > 0, abs(offered - least.width) > 0.01 else { return least }

        let room = max(0, offered - button - 2 * spacing)
        let half = room / 2
        return if ideal[0] < half {
            row([ideal[0], room - ideal[0]])
        } else if ideal[1] < half {
            row([room - ideal[1], ideal[1]])
        } else {
            row([half, half])
        }
    }
}
#endif
