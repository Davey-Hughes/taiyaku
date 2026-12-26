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

    // Above everything else in the list. The group's own row stands under the others, so that a card right under it
    // is under them all.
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
    /// The rows that were let go stand still.
    var didSettle: () -> Void = {}
    var didRaiseCard: () -> Void = {}
    var didPutCardAway: () -> Void = {}
    /// Where the data source has the held row, or the one just let go.
    var pathOfHeldRow: () -> IndexPath? = { nil }
    /// Asked at each lift and landing, as the setting can change while the list is open.
    var reducesMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled }
    /// The ground of the rows in hand, or let go and not yet at rest.
    private var card: HeldCard?
    /// Whether a row is in hand and has no card yet.
    private var needsCard = false

    private var layout: ArrangeLibrariesLayout? { collectionViewLayout as? ArrangeLibrariesLayout }

    override func beginInteractiveMovementForItem(at indexPath: IndexPath) -> Bool {
        let isMoving = super.beginInteractiveMovementForItem(at: indexPath)
        if isMoving {
            putCardAway()
            didTakeRow()
            needsCard = true
            raiseCard()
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
        needsCard = false
        let isGroup = layout?.heldTop != nil
        // None when the app leaves the screen, where UIKit has moved the held row out of view.
        let held = heldCell
        let start = held.map { $0.frame.minY - bounds.minY } ?? 0
        let pictures = picturesOfHeldRows()
        end()
        layout?.letGo()
        didLetGo()
        // A drop is drawn by a cancel too, while the card is on its way.
        guard card?.landing == nil else { return }
        if held == nil { putCardAway() }
        guard isGroup || held != nil else { return }
        // Not in the animation. UIKit measures the rows anew, and those of a neighbour would slide to their heights.
        if isGroup { UIView.performWithoutAnimation { layoutIfNeeded() } }
        // Not that of the cell, which UIKit takes away when the place is out of view, and can use for another row.
        let place = pathOfHeldRow().flatMap(layoutAttributesForItem)?.frame ?? held?.frame ?? .zero
        let isInView = bounds.intersects(place)
        // In the view, as the list may have scrolled by what the rows above it were measured anew. A drag that is
        // called off ends at the group's old place and not at the gap.
        let distance = start - (place.minY - bounds.minY)
        var carried: [UIView] = isGroup ? rowsAtRest(under: isInView ? held : nil, at: place) : []
        // Of all the animations begun until the commit. A row let go where it was lifted has no way to go, and the
        // card would leave before its corners and its shadow have changed.
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak card] in
            guard let self else { return }
            // Another row can be in hand by now, on a card of its own.
            if card === self.card { self.putCardAway() }
            self.didSettle()
        }
        if let held, let card {
            let height = isGroup ? layout?.carriedHeight ?? 0 : 0
            card.landing = (isInView ? held : nil, height)
            // Hidden when UIKit took the held row away as the movement ended.
            card.isHidden = false
            UIView.performWithoutAnimation {
                card.fit(place, height)
                let origin = card.frame.origin
                card.keep(pictures.filter { !bounds.intersects($0.frame.offsetBy(dx: origin.x, dy: origin.y)) })
                if !bounds.intersects(card.frame) {
                    // Rows past the edge of the view have no picture, and the card would show the lack on its way.
                    card.fit(place, (pictures.map(\.frame.maxY).max() ?? 0) - place.height)
                }
                card.layoutIfNeeded()
            }
            card.round(freeCorners(of: card.frame), isLifted: false, isAnimated: !reducesMotion())
            // UIKit puts a row that was let go back among the others, and takes no view between them.
            card.raised = isInView ? carried + [held] : carried
            carried.append(card)
        }
        carried.forEach { $0.transform = CGAffineTransform(translationX: 0, y: distance) }
        // With the spring UIKit puts the group's own row down with, so that the others stay under it.
        UIView.animate(springDuration: 0.3, bounce: 0) {
            carried.forEach { $0.transform = .identity }
        }
        CATransaction.commit()
    }

    // MARK: - The held card

    /// Does nothing until UIKit counts the row as held. When it does so is not documented, so each layout asks again,
    /// and each step of the finger brings one.
    private func raiseCard() {
        guard needsCard, let held = heldCell else { return }
        needsCard = false
        didRaiseCard()
        let card = HeldCard()
        self.card = card
        insertSubview(card, belowSubview: held)
        UIView.performWithoutAnimation { fitCard() }
        // From those its rows had in the list.
        card.corners = freeCorners(of: card.frame)
        card.round(.allCorners, isLifted: true, isAnimated: !reducesMotion())
    }

    func putCardAway() {
        guard let card else { return }
        self.card = nil
        card.raised = []
        didPutCardAway()
        card.removeFromSuperview()
    }

    private func fitCard() {
        guard let card else { return }
        if let landing = card.landing {
            if let row = landing.row { card.fit(row.frame, landing.height) }
            return
        }
        // None when the app leaves the screen.
        card.isHidden = heldCell == nil
        guard let held = heldCell else { return }
        card.fit(held.frame, layout?.carriedHeight ?? 0)
        // Only when UIKit has put another view between them, as each insertion asks for another layout.
        if subviews.drop(while: { $0 !== card }).dropFirst().first !== held {
            insertSubview(card, belowSubview: held)
        }
    }

    /// The rows on the card as they are drawn, in its bounds. UIKit takes those whose place is out of view away as soon
    /// as they are let go, and the card would be on its way without them.
    private func picturesOfHeldRows() -> [UIView] {
        guard let card, card.landing == nil, let held = heldCell else { return [] }
        let carried = layout?.heldTop == nil ? [] : rows(over: held)
        return ([held] + carried).filter { !$0.isHidden && bounds.intersects($0.frame) }.compactMap { row in
            let picture = row.snapshotView(afterScreenUpdates: false)
            picture?.frame = row.frame.offsetBy(dx: -card.frame.minX, dy: -card.frame.minY)
            return picture
        }
    }

    /// Those of `place` that no row of the list joins, which are round when the rows are at rest.
    private func freeCorners(of place: CGRect) -> UIRectCorner {
        // Not `allCorners`, which is more than these four and would equal none of the sets made from it.
        var corners: UIRectCorner = [.topLeft, .topRight, .bottomLeft, .bottomRight]
        for row in visibleCells.map(\.frame) {
            if abs(row.maxY - place.minY) < 1 { corners.subtract([.topLeft, .topRight]) }
            if abs(row.minY - place.maxY) < 1 { corners.subtract([.bottomLeft, .bottomRight]) }
        }
        return corners
    }

    /// The rows of a group that was let go whose places are in view, with their lines. UIKit can keep the others for a
    /// moment, and the card has their pictures. A layout can put another server's header over the group's own row too.
    /// `held` is `nil` when that row is out of view.
    private func rowsAtRest(under held: UICollectionViewCell?, at place: CGRect) -> [UICollectionReusableView] {
        var group = place.insetBy(dx: 0, dy: -1)
        group.size.height += layout?.carriedHeight ?? 0
        let rows = held.map(rows(over:)) ?? subviews.compactMap { $0 as? UICollectionReusableView }
        return rows.filter { !$0.isHidden && group.contains($0.frame) && bounds.intersects($0.frame) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        raiseCard()
        // At every layout, as the heights of rows out of view are estimates until they come into it.
        if card?.landing == nil {
            // UIKit moves the held row at once even while it lays out in an animation, and the card would trail behind.
            UIView.performWithoutAnimation {
                fitCard()
                card?.layoutIfNeeded()
            }
        } else {
            fitCard()
        }
        // UIKit slides every row but the held one to its next place, and the carried ones would trail behind.
        guard let layout, layout.heldTop != nil, let held = heldCell else { return }
        rows(over: held).forEach { $0.layer.removeAllAnimations() }
    }

    var heldCell: UICollectionViewCell? { visibleCells.first(where: \.configurationState.isReordering) }

    /// The rows a held group carries, with their lines: the only ones drawn over the group's own while it is held.
    private func rows(over held: UICollectionViewCell) -> [UICollectionReusableView] {
        subviews.drop { $0 !== held }.dropFirst().compactMap { $0 as? UICollectionReusableView }
    }
}

/// The ground and the shadow of a held row and the rows it carries, with corners that change in an animation.
final class HeldCard: UIView {
    /// The row that was let go, `nil` when its place is out of view, and the height of those under it.
    var landing: (row: UICollectionViewCell?, height: CGFloat)?
    var corners: UIRectCorner = [] { didSet { draw() } }
    /// The rows on the card, over the others with it by more than their order in the list.
    var raised: [UIView] = [] {
        didSet {
            oldValue.forEach { $0.layer.zPosition = 0 }
            raised.forEach { $0.layer.zPosition = 2 }
            layer.zPosition = 1
        }
    }

    /// Takes along the pictures of rows that UIKit has taken away.
    func keep(_ pictures: [UIView]) {
        pictures.forEach(addSubview)
    }

    /// Stands behind the row at `row` and the `height` under it.
    func fit(_ row: CGRect, _ height: CGFloat) {
        // Not `frame`, which has no meaning under the transform of a card on its way.
        bounds.size = CGSize(width: row.width, height: row.height + height)
        center = CGPoint(x: row.midX, y: row.midY + height / 2)
    }

    /// That of a card in UIKit's inset grouped list, which has no name for it.
    static let radius: CGFloat = if #available(iOS 26, *) { 26 } else { 10 }

    override class var layerClass: AnyClass { CAShapeLayer.self }
    var shape: CAShapeLayer { layer as! CAShapeLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.shadowRadius = 16
        layer.shadowOffset = CGSize(width: 0, height: 2)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        draw()
    }

    func round(_ corners: UIRectCorner, isLifted: Bool, isAnimated: Bool) {
        let old = (path: shape.presentation()?.path ?? shape.path, shadow: (shape.presentation() ?? shape).shadowOpacity)
        self.corners = corners
        shape.shadowOpacity = isLifted ? 0.2 : 0
        guard isAnimated else { return }
        for (key, value) in [("path", old.path as Any), ("shadowOpacity", old.shadow)] {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = value
            animation.duration = 0.25
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            shape.add(animation, forKey: key)
        }
    }

    private func draw() {
        shape.fillColor = UIColor.secondarySystemGroupedBackground.resolvedColor(with: traitCollection).cgColor
        shape.path = path()
    }

    /// Of the same parts for any corners, or one path could not turn into another.
    private func path() -> CGPath {
        let path = CGMutablePath()
        let rect = bounds
        func turn(_ corner: UIRectCorner, at point: CGPoint, from: CGVector, to: CGVector) {
            let radius = corners.contains(corner) ? min(Self.radius, rect.height / 2) : 0
            func along(_ way: CGVector, _ part: CGFloat) -> CGPoint {
                CGPoint(x: point.x + way.dx * radius * part, y: point.y + way.dy * radius * part)
            }
            let start = along(from, 1)
            if path.isEmpty { path.move(to: start) } else { path.addLine(to: start) }
            // The share of the radius that makes a curve a quarter of a circle.
            path.addCurve(to: along(to, 1), control1: along(from, 0.4477), control2: along(to, 0.4477))
        }
        let (left, right) = (CGVector(dx: -1, dy: 0), CGVector(dx: 1, dy: 0))
        let (up, down) = (CGVector(dx: 0, dy: -1), CGVector(dx: 0, dy: 1))
        turn(.topLeft, at: CGPoint(x: rect.minX, y: rect.minY), from: down, to: right)
        turn(.topRight, at: CGPoint(x: rect.maxX, y: rect.minY), from: left, to: down)
        turn(.bottomRight, at: CGPoint(x: rect.maxX, y: rect.maxY), from: up, to: left)
        turn(.bottomLeft, at: CGPoint(x: rect.minX, y: rect.maxY), from: right, to: up)
        path.closeSubpath()
        return path
    }
}
#endif
