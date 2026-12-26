#if canImport(UIKit)
import SwiftUI

/// A reader's top bar: the close button and title on one side, the buttons on the other, and between
/// them, when a reader has one, a pill about the pages. The pill stands in the buttons' row where it
/// fits centred, and in a row of its own below where it does not.
struct ReaderTopBar<Leading: View, Centre: View, Trailing: View>: View {
    let spacing: CGFloat
    /// The least room kept open between the title and the buttons, or `nil` when `leading` fills it.
    /// Then the pill always stands below, because in the row it would squeeze what fills it.
    let openRoom: CGFloat?
    @ViewBuilder let leading: Leading
    @ViewBuilder let centre: Centre
    @ViewBuilder let trailing: Trailing

    var body: some View {
        ReaderTopBarLayout(spacing: spacing) {
            leading
            if let openRoom {
                Spacer(minLength: openRoom)
                    .layoutValue(key: ReaderTopBarPart.self, value: .openRoom)
            }
            centre
                .layoutValue(key: ReaderTopBarPart.self, value: .centre)
            trailing
                .layoutValue(key: ReaderTopBarPart.self, value: .trailing)
        }
    }
}

private enum ReaderTopBarPart: LayoutValueKey {
    case leading, openRoom, centre, trailing
    static let defaultValue = ReaderTopBarPart.leading
}

/// Everything but the pill is laid out by `HStackLayout`, so a bar without a pill is a plain row.
struct ReaderTopBarLayout: Layout {
    /// The least room on either side of the pill in the row, enough to tell three groups apart.
    static let centreGap: CGFloat = 12
    static let rowGap: CGFloat = 8
    /// The leading part gives way to the pill down to this width. It is kept for the leading part also when
    /// that needs less: its width follows the chapter's title, and the pill must not.
    static let leastLeadingWidth: CGFloat = 200

    let spacing: CGFloat

    static var layoutProperties: LayoutProperties {
        var properties = LayoutProperties()
        properties.stackOrientation = .horizontal
        return properties
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let parts = Parts(subviews)
        let row = rowSize(parts.row, proposal)
        guard let centre = parts.centre else { return row }
        if let width = proposal.width, let pill = inLineSize(centre, parts, width: width) {
            let height = max(
                pill.height,
                rowSize(parts.leading, leadingProposal(pill, width: width)).height,
                rowSize(parts.trailing, .unspecified).height
            )
            return CGSize(width: width, height: height)
        }
        let pill = centre.sizeThatFits(ownRow(proposal.width))
        return CGSize(width: max(row.width, pill.width), height: row.height + Self.rowGap + pill.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let parts = Parts(subviews)
        guard let centre = parts.centre else {
            placeRow(parts.row, in: bounds, proposal: proposal)
            return
        }
        if let pill = inLineSize(centre, parts, width: bounds.width) {
            // SwiftUI mirrors a stack by itself, but not a layout of one's own.
            let isMirrored = subviews.layoutDirection == .rightToLeft
            func placeAtEdge(_ part: LayoutSubviews, onLeft: Bool, proposal: ProposedViewSize) {
                let size = rowSize(part, proposal)
                let x = onLeft ? bounds.minX : bounds.maxX - size.width
                let origin = CGPoint(x: x, y: bounds.midY - size.height / 2)
                placeRow(part, in: CGRect(origin: origin, size: size), proposal: proposal)
            }
            let leading = leadingProposal(pill, width: bounds.width)
            placeAtEdge(parts.leading, onLeft: !isMirrored, proposal: leading)
            placeAtEdge(parts.trailing, onLeft: isMirrored, proposal: .unspecified)
            centre.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: inLine(pill.width))
            // Placed out of the way: a subview left out would land in the middle of the bar.
            parts.openRoom?.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: .zero)
            return
        }
        let row = rowSize(parts.row, ProposedViewSize(width: bounds.width, height: nil))
        placeRow(
            parts.row,
            in: CGRect(origin: bounds.origin, size: row),
            proposal: ProposedViewSize(width: bounds.width, height: nil)
        )
        centre.place(
            at: CGPoint(x: bounds.midX, y: bounds.minY + row.height + Self.rowGap),
            anchor: .top,
            proposal: ownRow(bounds.width)
        )
    }

    /// What the pill is offered between the title and the buttons. The height tells it which row it is in, since
    /// only a row of its own has room for names that grow with the text.
    private func inLine(_ width: CGFloat?) -> ProposedViewSize {
        ProposedViewSize(width: width, height: nil)
    }

    /// What the pill is offered below the title and the buttons.
    private func ownRow(_ width: CGFloat?) -> ProposedViewSize {
        ProposedViewSize(width: width, height: .infinity)
    }

    /// The pill's size in the buttons' row, or `nil` when it does not fit. Its ideal comes first, then what
    /// it needs for whole names, then its least. Centred on the bar, it has the same room on both sides,
    /// which the wider neighbour decides.
    private func inLineSize(_ centre: LayoutSubview, _ parts: Parts, width: CGFloat) -> CGSize? {
        guard width.isFinite, parts.openRoom != nil else { return nil }
        let trailing = rowSize(parts.trailing, .unspecified).width
        let room = width - 2 * (max(Self.leastLeadingWidth, trailing) + Self.centreGap)
        func size(_ offered: CGFloat?) -> CGSize {
            centre.sizeThatFits(inLine(offered))
        }
        let ideal = size(nil)
        if ideal.width <= room { return ideal }
        // A pill that has to cut its names takes all that it is offered, and here that is the title's.
        let whole = size(max(0, room))
        if whole.width < room - 0.01 { return whole }
        let least = size(0)
        return least.width <= room ? least : nil
    }

    private func leadingProposal(_ pill: CGSize, width: CGFloat) -> ProposedViewSize {
        ProposedViewSize(width: max(0, (width - pill.width) / 2 - Self.centreGap), height: nil)
    }

    private func rowSize(_ subviews: LayoutSubviews, _ proposal: ProposedViewSize) -> CGSize {
        let row = AnyLayout(HStackLayout(spacing: spacing))
        var cache = row.makeCache(subviews: subviews)
        return row.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache)
    }

    private func placeRow(_ subviews: LayoutSubviews, in bounds: CGRect, proposal: ProposedViewSize) {
        let row = AnyLayout(HStackLayout(spacing: spacing))
        var cache = row.makeCache(subviews: subviews)
        row.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache)
    }

    private struct Parts {
        let leading: LayoutSubviews
        let trailing: LayoutSubviews
        let openRoom: LayoutSubview?
        let centre: LayoutSubview?
        /// Everything but the pill.
        let row: LayoutSubviews

        init(_ subviews: LayoutSubviews) {
            func indices(_ matches: (ReaderTopBarPart) -> Bool) -> [Int] {
                subviews.indices.filter { matches(subviews[$0][ReaderTopBarPart.self]) }
            }
            leading = subviews[indices { $0 == .leading }]
            trailing = subviews[indices { $0 == .trailing }]
            openRoom = subviews.first { $0[ReaderTopBarPart.self] == .openRoom }
            centre = subviews.first { $0[ReaderTopBarPart.self] == .centre }
            row = subviews[indices { $0 != .centre }]
        }
    }
}
#endif
