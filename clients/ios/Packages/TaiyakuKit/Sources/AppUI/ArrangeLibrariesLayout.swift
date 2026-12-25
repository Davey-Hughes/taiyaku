#if canImport(UIKit)
import UIKit

/// The places of a held group's rows, as UIKit counts them during the drag.
struct CarriedGroup {
    /// Where the group's own row would be dropped now.
    let group: IndexPath
    /// Its libraries and its end. The data source leaves them where they were, as a change there would end the
    /// drag.
    let rows: ClosedRange<Int>
    /// The rows of each library and group beside it, in order. New Group is none of them.
    let others: [ClosedRange<Int>]
}

/// The layout of the Arrange Libraries list, which moves a held group as one.
///
/// UIKit's interactive movement carries one row. The rows under a held group are drawn beneath it instead of
/// where they stand, the rows after them close up, and the gap is as tall as the group.
final class ArrangeLibrariesLayout: UICollectionViewCompositionalLayout {
    var carriedGroup: () -> CarriedGroup? = { nil }
    /// The top of the held group, or `nil` when none is in hand.
    private(set) var heldTop: CGFloat?
    /// Where the finger has the middle of the held row, from the top of the view.
    var heldPlace: CGFloat?
    private var isFindingTarget = false
    /// Which way the gap went last, by the sign, while the group is in hand.
    private var lastStep = 0
    /// How far the held group's edge goes back over a middle before the gap does.
    private static let slack: CGFloat = 4

    /// The rows go to the gap at the next layout.
    func letGo() {
        heldPlace = nil
        lastStep = 0
        if heldTop != nil, let group = carriedGroup()?.group { redraw(around: group) }
        heldTop = nil
    }

    /// Draws the rows anew around the group at `group`, as a movement on the spot would. Any other invalidation
    /// drops the measured heights, and a scrolled list jumps as those of the rows above are estimated.
    func redraw(around group: IndexPath) {
        guard let place = super.layoutAttributesForItem(at: group)?.center else { return invalidateLayout() }
        invalidateLayout(with: invalidationContext(
            forInteractivelyMovingItems: [group], withTargetPosition: place,
            previousIndexPaths: [group], previousPosition: place
        ))
    }

    /// The height of the held group's rows without its own.
    var carriedHeight: CGFloat { shift()?.height ?? 0 }

    // MARK: - Where the rows are drawn

    /// How far the rows of the held group's section are drawn from where they stand.
    private struct Shift {
        let carried: CarriedGroup
        /// That of the carried rows.
        let height: CGFloat
        let ofRows: CGFloat
        let ofGroup: CGFloat
        /// That of the gap, where the group's row stands for UIKit.
        let ofGap: CGFloat

        func offset(of item: Int) -> CGFloat {
            let (group, rows) = (carried.group.item, carried.rows)
            return if rows.contains(item) {
                ofRows
            } else if item > rows.upperBound, item < group {
                -height
            } else if item > group, item < rows.lowerBound {
                height
            } else {
                0
            }
        }

        /// The place whose attributes have the corners to draw at `item`. The card's round corners are in those
        /// of its first place, which is a carried row's once the first group is dragged down.
        func corners(of item: Int) -> Int {
            let first = carried.rows.upperBound + 1
            guard carried.rows.lowerBound == 0, carried.group.item >= first else { return item }
            return item == 0 ? first : item == first ? 0 : item
        }
    }

    private func shift() -> Shift? {
        guard let carried = carriedGroup() else { return nil }
        let section = carried.group.section
        func frame(_ item: Int) -> CGRect? {
            super.layoutAttributesForItem(at: IndexPath(item: item, section: section))?.frame
        }
        guard let place = frame(carried.group.item), let first = frame(carried.rows.lowerBound),
              let last = frame(carried.rows.upperBound) else { return nil }
        let height = last.maxY - first.minY
        let gap = carried.group.item > carried.rows.upperBound ? place.minY - height : place.minY
        let top = heldTop ?? gap
        return Shift(
            carried: carried, height: height,
            ofRows: top + place.height - first.minY, ofGroup: top - place.minY, ofGap: gap - place.minY
        )
    }

    // Above everything else in the list. The group's own row has the shadow of the whole group and stands under
    // the others.
    private static let groupLevel = 1000
    private static let carriedLevel = groupLevel + 1
    private static let lineLevel = carriedLevel + 1

    private func cell(at path: IndexPath, _ shift: Shift) -> UICollectionViewLayoutAttributes? {
        guard let own = super.layoutAttributesForItem(at: path) else { return nil }
        guard path.section == shift.carried.group.section else { return own }
        let corners = IndexPath(item: shift.corners(of: path.item), section: path.section)
        guard let cell = super.layoutAttributesForItem(at: corners)?.copy() as? UICollectionViewLayoutAttributes else {
            return own
        }
        cell.indexPath = path
        cell.frame = own.frame.offsetBy(
            dx: 0, dy: path == shift.carried.group ? shift.ofGap : shift.offset(of: path.item)
        )
        if path == shift.carried.group {
            cell.zIndex = Self.groupLevel
        } else if shift.carried.rows.contains(path.item) {
            cell.zIndex = Self.carriedLevel
        }
        return cell
    }

    /// A row's line moves with the row. The section's ground, which has the first row's place, does not.
    private func decoration(
        _ own: UICollectionViewLayoutAttributes,
        _ shift: Shift
    ) -> UICollectionViewLayoutAttributes {
        let path = own.indexPath
        guard path.section == shift.carried.group.section,
              let row = super.layoutAttributesForItem(at: path)?.frame,
              row.insetBy(dx: -1, dy: -1).contains(own.frame),
              let line = own.copy() as? UICollectionViewLayoutAttributes else { return own }
        let isHeld = path == shift.carried.group
        line.frame.origin.y += isHeld ? shift.ofGroup : shift.offset(of: path.item)
        if isHeld || shift.carried.rows.contains(path.item) { line.zIndex = Self.lineLevel }
        // UIKit hides the lines of a held row. An empty group has none under its name.
        if isHeld, shift.carried.rows.count > 1, own.frame.midY > row.midY {
            line.isHidden = false
            line.alpha = 1
        }
        return line
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard let shift = shift() else { return super.layoutAttributesForItem(at: indexPath) }
        return cell(at: indexPath, shift)
    }

    override func layoutAttributesForDecorationView(
        ofKind elementKind: String,
        at indexPath: IndexPath
    ) -> UICollectionViewLayoutAttributes? {
        let own = super.layoutAttributesForDecorationView(ofKind: elementKind, at: indexPath)
        guard let own, let shift = shift() else { return own }
        return decoration(own, shift)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard let shift = shift() else { return super.layoutAttributesForElements(in: rect) }
        let (section, rows) = (shift.carried.group.section, shift.carried.rows)
        func isCarried(_ element: UICollectionViewLayoutAttributes) -> Bool {
            element.representedElementCategory != .supplementaryView
                && element.indexPath.section == section && rows.contains(element.indexPath.item)
        }

        // A row that is drawn in `rect` stands no farther from it than the group is tall, but for the carried
        // ones, which can stand anywhere.
        var elements = (super.layoutAttributesForElements(in: rect.insetBy(dx: 0, dy: -shift.height)) ?? [])
            .filter { !isCarried($0) }
        if !isFindingTarget {
            let drawn = rect.offsetBy(dx: 0, dy: -shift.ofRows)
            elements += (super.layoutAttributesForElements(in: drawn) ?? []).filter(isCarried)
        }
        var drawn = elements.compactMap { element in
            switch element.representedElementCategory {
            case .cell: cell(at: element.indexPath, shift)
            case .decorationView: decoration(element, shift)
            default: element
            }
        }
        .filter { $0.frame.intersects(rect) }
        // The held row counts where it is seen and not at its gap, which can be out of view. UIKit would take
        // no row in view to have moved, and the libraries would stay one movement behind.
        if !isFindingTarget, heldTop != nil, let held = cell(at: shift.carried.group, shift) {
            held.frame.origin.y += shift.ofGroup - shift.ofGap
            drawn.removeAll { isHeldRow($0, shift) }
            if held.frame.intersects(rect) { drawn.append(held) }
        }
        return drawn
    }

    private func isHeldRow(_ element: UICollectionViewLayoutAttributes, _ shift: Shift) -> Bool {
        element.representedElementCategory == .cell && element.indexPath == shift.carried.group
    }

    // MARK: - The held row

    /// UIKit's position for the held row, corrected at the edges of the list. While the finger rests at an edge of
    /// the view, UIKit scrolls and moves the position along. At the end of the list the scroll view goes no
    /// farther and the position does, out of view, until the finger moves again.
    private func middleOfHeldRow(near position: CGFloat) -> CGFloat {
        guard let heldPlace, let collectionView else { return position }
        return collectionView.bounds.minY + heldPlace
    }

    override func layoutAttributesForInteractivelyMovingItem(
        at indexPath: IndexPath,
        withTargetPosition position: CGPoint
    ) -> UICollectionViewLayoutAttributes {
        let position = CGPoint(x: position.x, y: middleOfHeldRow(near: position.y))
        // UIKit's own answer moves the attributes that the layout keeps for the row's place, and the gap would be
        // reckoned from the finger.
        guard carriedGroup() != nil,
              let held = super.layoutAttributesForItem(at: indexPath)?.copy() as? UICollectionViewLayoutAttributes
        else { return super.layoutAttributesForInteractivelyMovingItem(at: indexPath, withTargetPosition: position) }
        held.center.y = position.y
        heldTop = held.frame.minY
        held.zIndex = Self.groupLevel
        return held
    }

    override func targetIndexPath(
        forInteractivelyMovingItem previousIndexPath: IndexPath,
        withPosition position: CGPoint
    ) -> IndexPath {
        let position = CGPoint(x: position.x, y: middleOfHeldRow(near: position.y))
        if let gap = gapOfGroup(centeredAt: position.y) { return gap }
        // The carried rows still stand under the last position. After a quick movement one of them would be
        // found at this one, and the gap would open at the place it came from.
        isFindingTarget = true
        defer { isFindingTarget = false }
        return super.targetIndexPath(forInteractivelyMovingItem: previousIndexPath, withPosition: position)
    }

    /// The gap of a held group with libraries, whose own row is at `center`. `nil` for an empty one, which is as
    /// small as a library and goes where the finger is, as that does.
    ///
    /// A tall group would hang far over its neighbours before the finger reached them, so the gap goes past a
    /// library or a group once the held one's nearer edge is past its middle. With the held group's room closed up,
    /// those above the gap are the ones whose middle is above the group's top, whichever way it moves: a neighbour
    /// below is drawn lower by the height that the bottom edge is lower than the top.
    ///
    /// A finger that rests is not still. The gap goes back the way it came only once the edge is `slack` past the
    /// middle again, or the rows would step to and fro.
    private func gapOfGroup(centeredAt center: CGFloat) -> IndexPath? {
        guard let shift = shift(), shift.carried.rows.count > 1 else { return nil }
        let (group, rows, others) = (shift.carried.group, shift.carried.rows, shift.carried.others)
        func frame(_ item: Int) -> CGRect {
            super.layoutAttributesForItem(at: IndexPath(item: item, section: group.section))?.frame ?? .zero
        }
        let own = frame(group.item).height
        let isAtHome = group.item == rows.lowerBound - 1
        func gap(under top: CGFloat) -> Int {
            let below = others.first { other in
                var middle = (frame(other.lowerBound).minY + frame(other.upperBound).maxY) / 2
                if other.lowerBound > group.item { middle -= own }
                if other.lowerBound > rows.upperBound { middle -= shift.height }
                return middle >= top
            }
            let place = if let below {
                // The group's row makes way for itself.
                below.lowerBound > group.item ? below.lowerBound - 1 : below.lowerBound
            } else {
                max(group.item, rows.upperBound, others.last?.upperBound ?? 0)
            }
            // Among its own rows it is where it was.
            return isAtHome && rows.contains(place) ? group.item : place
        }
        let top = center - own / 2
        let place = gap(under: top)
        let step = (place - group.item).signum()
        if step != 0, step == -lastStep, (gap(under: top - CGFloat(step) * Self.slack) - group.item).signum() != step {
            return group
        }
        if step != 0 { lastStep = step }
        return IndexPath(item: place, section: group.section)
    }
}

/// The list's collection view, which tells when a row is taken in hand and let go. A handle's gesture calls these
/// methods, and does for a row that is let go at its own place too.
class ArrangeLibrariesCollectionView: UICollectionView {
    var didTakeRow: () -> Void = {}
    var didLetGo: () -> Void = {}
    /// The rows of a group that was let go stand still.
    var didSettle: () -> Void = {}

    private var layout: ArrangeLibrariesLayout? { collectionViewLayout as? ArrangeLibrariesLayout }

    override func beginInteractiveMovementForItem(at indexPath: IndexPath) -> Bool {
        let isMoving = super.beginInteractiveMovementForItem(at: indexPath)
        if isMoving {
            didTakeRow()
            layout?.heldPlace = layoutAttributesForItem(at: indexPath).map { $0.center.y - bounds.minY }
        }
        return isMoving
    }

    override func updateInteractiveMovementTargetPosition(_ targetPosition: CGPoint) {
        // Only the finger's movements come this way. The view's own scrolling at an edge does not.
        layout?.heldPlace = targetPosition.y - bounds.minY
        super.updateInteractiveMovementTargetPosition(targetPosition)
    }

    /// UIKit scrolls with this while the finger rests at an edge, and past the end of the list.
    override func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
        var offset = contentOffset
        if layout?.heldPlace != nil {
            let end = contentSize.height + adjustedContentInset.bottom - bounds.height
            offset.y = min(offset.y, max(end, -adjustedContentInset.top))
        }
        super.setContentOffset(offset, animated: animated)
    }

    override func endInteractiveMovement() {
        letGo(by: super.endInteractiveMovement)
    }

    override func cancelInteractiveMovement() {
        letGo(by: super.cancelInteractiveMovement)
    }

    private func letGo(by end: () -> Void) {
        let isGroup = layout?.heldTop != nil
        // None when the app leaves the screen, where UIKit has moved the held row out of view.
        let held = heldCell
        func place() -> CGFloat { held.map { $0.frame.minY - bounds.minY } ?? 0 }
        let start = place()
        end()
        layout?.letGo()
        didLetGo()
        guard isGroup else { return }
        // Not in the animation. UIKit measures the rows anew, and those of a neighbour would slide to their heights.
        UIView.performWithoutAnimation { layoutIfNeeded() }
        // In the view, as the list may have scrolled by what the rows above it were measured anew. A drag that is
        // called off ends at the group's old place and not at the gap.
        let distance = start - place()
        let carried = held.map(rowsAtRest(under:)) ?? []
        carried.forEach { $0.transform = CGAffineTransform(translationX: 0, y: distance) }
        // With the spring UIKit puts the group's own row down with, so that the others stay under it.
        UIView.animate(springDuration: 0.3, bounce: 0) {
            carried.forEach { $0.transform = .identity }
        } completion: { [weak self] _ in
            self?.didSettle()
        }
    }

    /// The rows of a group that was let go, with their lines. A layout can put another server's header over the
    /// group's own row too.
    private func rowsAtRest(under held: UICollectionViewCell) -> [UICollectionReusableView] {
        var group = held.frame.insetBy(dx: 0, dy: -1)
        group.size.height += layout?.carriedHeight ?? 0
        return rows(over: held).filter { !$0.isHidden && group.contains($0.frame) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // UIKit slides every row but the held one to its next place, and the carried ones would trail behind.
        guard let layout, layout.heldTop != nil, let held = heldCell else { return }
        rows(over: held).forEach { $0.layer.removeAllAnimations() }
        // At every layout, as the heights of rows out of view are estimates until they come into it.
        var group = held.bounds
        group.size.height += layout.carriedHeight
        held.layer.shadowPath = CGPath(rect: group, transform: nil)
    }

    private var heldCell: UICollectionViewCell? { visibleCells.first(where: \.configurationState.isReordering) }

    /// The rows a held group carries, with their lines: the only ones drawn over the group's own while it is held.
    private func rows(over held: UICollectionViewCell) -> [UICollectionReusableView] {
        subviews.drop { $0 !== held }.dropFirst().compactMap { $0 as? UICollectionReusableView }
    }
}
#endif
