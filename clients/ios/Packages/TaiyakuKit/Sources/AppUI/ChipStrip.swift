#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign

enum ChipRow {
    /// The space that a `ChipStrip` has above and below its chips.
    static let verticalMargin: CGFloat = 4
}

/// Chips in a row that scrolls sideways, one of them lit for the open page. The row scrolls to the lit chip when it
/// appears, when another page is opened, and when its width or the text size changes. If the lit chip is in view, it
/// stays so as a search makes the chip All longer or shorter. Otherwise the row stays where the person left it. Only a
/// chip that the person chose makes it slide.
@MainActor
struct ChipStrip<Chip: Identifiable, Label: View>: View {
    let chips: [Chip]
    let litChipID: Chip.ID?
    /// A source's chip is lit for each of its pages, and gets as wide as the open library's name makes it.
    let page: LibraryScope
    /// Counts the times the person chose a chip. Choosing the open page again counts too, as its chip can be cut off.
    let choice: Int
    /// Whether the chip All has the longer name it gets in a search, which moves the chips after it along.
    let namesAllLibraries: Bool
    @ViewBuilder let label: (Chip) -> Label

    private struct Target: Hashable {
        let chipID: Chip.ID
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var lit: LitChip?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                TaiyakuGlassGroup(spacing: 8) {
                    HStack(spacing: 8) {
                        ForEach(chips) { chip in
                            label(chip)
                                .background {
                                    // Wider than the chip, so that it stops as far from the strip's edge as the first.
                                    Color.clear
                                        .id(Target(chipID: chip.id))
                                        .padding(.horizontal, -LitChip.margin)
                                }
                                // Tells of a change once the chips have the widths that go with it.
                                .onGeometryChange(for: LitChip?.self) {
                                    [
                                        page, choice, namesAllLibraries, typeSize, layoutDirection,
                                        isLit = chip.id == litChipID
                                    ] geometry in
                                    guard isLit else { return nil }
                                    return LitChip(
                                        page: page, choice: choice, namesAllLibraries: namesAllLibraries,
                                        typeSize: typeSize, layoutDirection: layoutDirection, geometry: geometry
                                    )
                                } action: { new in
                                    guard let new else { return }
                                    let last = lit
                                    lit = new
                                    guard new.occasion != last?.occasion else { return }
                                    // A strip scrolled away, as to widen the search from All, is left alone.
                                    if let last, !last.place.isInView,
                                       new.occasion.isSearchAlone(since: last.occasion)
                                    {
                                        return
                                    }
                                    let isChosen = last.map { $0.occasion.choice != new.occasion.choice } ?? false
                                    reveal(new.place, isChosen: isChosen, by: proxy)
                                }
                        }
                    }
                    // The glass group offers the row the width it asked for. The row would share that out evenly, and
                    // cut a chip that needs more than its share beside one that does not give way.
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, LitChip.margin)
                .padding(.vertical, ChipRow.verticalMargin)
            }
            // The strip scrolls no further than the row reaches at that moment. A row that got longer in an animation
            // would stop it short of the lit chip.
            .animation(nil, value: page)
            .onAppear {
                // On the way back from a series, where the strip comes back as it was.
                if let lit {
                    reveal(lit.place, isChosen: false, by: proxy)
                }
            }
        }
    }

    private func reveal(_ place: LitChip.Place, isChosen: Bool, by proxy: ScrollViewProxy) {
        guard let litChipID else { return }
        let anchor: UnitPoint?
        switch place {
        case .inView: return
        // No further than it must.
        case .outOfView: anchor = nil
        case .asWideAsTheStrip: anchor = .center
        // Its start, which an anchor does not turn round for a language written from the right.
        case .widerThanTheStrip: anchor = layoutDirection == .rightToLeft ? .trailing : .leading
        }
        withAnimation(isChosen && !reduceMotion ? .easeInOut(duration: 0.25) : nil) {
            proxy.scrollTo(Target(chipID: litChipID), anchor: anchor)
        }
    }
}

/// Where the lit chip of a strip lies, and what it is lit for.
private struct LitChip: Equatable {
    /// What the strip scrolls for when it changes. As the person scrolls, only the place does.
    struct Occasion: Equatable {
        let page: LibraryScope
        let choice: Int
        var namesAllLibraries: Bool
        let typeSize: DynamicTypeSize
        let stripWidth: CGFloat

        /// Whether nothing but a search's beginning or end parts the two.
        func isSearchAlone(since last: Occasion) -> Bool {
            var last = last
            last.namesAllLibraries.toggle()
            return self == last
        }
    }

    enum Place: Equatable {
        case inView, outOfView
        /// Out of view, and with less room beside it than the margins take.
        case asWideAsTheStrip
        case widerThanTheStrip(startIsInView: Bool)

        /// Of a chip that cannot be seen whole, the start is what there is to keep in view.
        var isInView: Bool {
            self == .inView || self == .widerThanTheStrip(startIsInView: true)
        }
    }

    static let margin: CGFloat = 16

    let occasion: Occasion
    let place: Place

    init?(
        page: LibraryScope, choice: Int, namesAllLibraries: Bool, typeSize: DynamicTypeSize,
        layoutDirection: LayoutDirection, geometry: GeometryProxy
    ) {
        guard let strip = geometry.bounds(of: .scrollView(axis: .horizontal)) else { return nil }
        occasion = Occasion(
            page: page, choice: choice, namesAllLibraries: namesAllLibraries, typeSize: typeSize,
            stripWidth: strip.width
        )
        let width = geometry.size.width
        place = if width > strip.width {
            .widerThanTheStrip(
                startIsInView: (strip.minX..<strip.maxX).contains(layoutDirection == .rightToLeft ? width : 0)
            )
        } else if strip.minX <= 0, strip.maxX >= width {
            .inView
        } else if width + 2 * Self.margin > strip.width {
            .asWideAsTheStrip
        } else {
            .outOfView
        }
    }
}
#endif
