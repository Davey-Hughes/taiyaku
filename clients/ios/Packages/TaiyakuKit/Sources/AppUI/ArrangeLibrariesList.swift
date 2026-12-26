#if canImport(UIKit)
import CoreModels
import SwiftUI
import TaiyakuDesign

/// The rows of the Arrange Libraries screen, dragged by their handles.
///
/// A collection view and not SwiftUI's list, which lets nothing be dropped beside a row that cannot be
/// moved and draws a handle on every row that can. A group's end has to give way and has no handle.
struct ArrangeLibrariesList: UIViewRepresentable {
    let servers: [ArrangeLibrariesSnapshot.Server]
    /// The room under the last row for the status bar, which a UIKit view's safe area does not hold.
    let barHeight: CGFloat
    /// Opens the sheet that takes a group's name.
    let askName: (GroupNaming) -> Void
    let refresh: @MainActor () async -> Void

    func makeCoordinator() -> Coordinator { Coordinator(list: self) }

    func makeUIView(context: Context) -> UICollectionView { context.coordinator.collectionView }

    func updateUIView(_ view: UICollectionView, context: Context) { context.coordinator.show(self) }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDelegate {
        private typealias DataSource = UICollectionViewDiffableDataSource<String, Item>
        private typealias Snapshot = NSDiffableDataSourceSnapshot<String, Item>

        /// What is drawn.
        private var list: ArrangeLibrariesList
        /// The latest. A drop takes it, and a drag that ends without one leaves it.
        private var drag: Drag?
        /// The group in hand, or let go and not yet at rest.
        private var carry: Carry?
        /// The rows whose ground is the held card.
        private var rowsOnCard: [Item] = []

        /// Those of a row in SwiftUI's list.
        private static let rowMargin: CGFloat = 15
        private static let minRowHeight: CGFloat = 44

        private(set) lazy var collectionView = makeCollectionView()
        private var layout: ArrangeLibrariesLayout!
        private lazy var dataSource = makeDataSource()

        init(list: ArrangeLibrariesList) {
            self.list = list
        }

        // MARK: - Drawing

        /// A drag ends when rows were replaced or moved, or a group was filled or emptied, which alone go
        /// through the data source, and when a server stops being editable. What else changed, as when a
        /// save lands, is drawn in the rows where they stand, so that it disturbs no drag.
        func show(_ next: ArrangeLibrariesList) {
            let shown = dataSource.snapshot()
            var snapshot = Self.snapshot(of: next.servers)
            let resizedEnds = shown.itemIdentifiers.filter {
                snapshot.indexOfItem($0) != nil
                    && Self.isEmptyGroupEnd($0, in: next.servers) != Self.isEmptyGroupEnd($0, in: list.servers)
            }
            let replacesRows = !next.servers.elementsEqual(list.servers) { $0.hasRows(of: $1) }
            let endsDrag = replacesRows
                || snapshot.sectionIdentifiers != shown.sectionIdentifiers
                || snapshot.itemIdentifiers != shown.itemIdentifiers
                // The group's end gets another height, and the rows under it jump unless the data source
                // draws it. A drop can have left every row where it belongs.
                || !resizedEnds.isEmpty
                // The handles go, that of a held row too.
                || zip(next.servers, list.servers).contains { !$0.isEditable && $1.isEditable }
            if endsDrag {
                collectionView.cancelInteractiveMovement()
                // The held row can go to any place among the new ones, and the card is on its way to the old one.
                if replacesRows { collectionView.putCardAway() }
                // The lines may still stand as they did around a held row.
                collectionView.collectionViewLayout.invalidateLayout()
            }

            list = next
            collectionView.contentInset.bottom = next.barHeight
            collectionView.verticalScrollIndicatorInsets.bottom = next.barHeight
            for cell in collectionView.visibleCells {
                // The data source draws a resized end, so that its height changes in the animation. Drawn
                // here, it would have the new height at once, with the ground around it until the rows
                // under it have moved.
                if let item = collectionView.indexPath(for: cell).flatMap(dataSource.itemIdentifier(for:)),
                   resizedEnds.contains(item) { continue }
                cell.setNeedsUpdateConfiguration()
            }
            collectionView.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader)
                .forEach { ($0 as? UICollectionViewCell)?.setNeedsUpdateConfiguration() }

            guard endsDrag else { return }
            if collectionView.hasUncommittedUpdates {
                // The cancel did not end the drag, and rows inserted around it would stand in wrong places. Nothing
                // tells the list that the reload ends it.
                carry = nil
                layout.letGo()
                collectionView.putCardAway()
                dataSource.applySnapshotUsingReloadData(snapshot)
            } else {
                snapshot.reconfigureItems(resizedEnds)
                dataSource.apply(snapshot, animatingDifferences: !shown.itemIdentifiers.isEmpty) { [weak self] in
                    self?.putDown()
                }
            }
        }

        private static func snapshot(of servers: [ArrangeLibrariesSnapshot.Server]) -> Snapshot {
            var snapshot = Snapshot()
            for server in servers {
                var items = rows(of: server.draft, in: server)
                if server.offersNewGroup {
                    items.append(Item(server: server.id, kind: .newGroup))
                } else if case .groupEnd(let key) = server.draft.rows.last, !server.draft.isEmptyGroup(key) {
                    // As the card's last row, the thin end would cut the rounding of its corners. Nothing can
                    // be dropped there now.
                    items.removeLast()
                }
                snapshot.appendSections([server.id])
                snapshot.appendItems(items)
            }
            return snapshot
        }

        private static func rows(
            of draft: LibraryArrangementDraft,
            in server: ArrangeLibrariesSnapshot.Server
        ) -> [Item] {
            draft.rows.map { Item(server: server.id, kind: .row($0.id)) }
        }

        /// Whether `item` is a group's end that is as tall as a library's row.
        private static func isEmptyGroupEnd(_ item: Item, in servers: [ArrangeLibrariesSnapshot.Server]) -> Bool {
            guard case .row(.groupEnd(let key)) = item.kind else { return false }
            return servers.first { $0.id == item.server }?.draft.isEmptyGroup(key) ?? false
        }

        private func shownServer(_ id: String) -> ArrangeLibrariesSnapshot.Server? {
            list.servers.first { $0.id == id }
        }

        private func draw(_ item: Item, in cell: UICollectionViewCell) {
            // A row that is gone keeps what it drew while it fades.
            guard let cell = cell as? UICollectionViewListCell,
                  let server = shownServer(item.server),
                  let content = ItemView(item: item, server: server, askName: list.askName) else { return }
            cell.contentConfiguration = UIHostingConfiguration { content }
                .margins(.vertical, content.isThin ? 0 : Self.rowMargin)
                .minSize(height: content.isThin ? 0 : Self.minRowHeight)
            // The handle is spoken as "Reorder" with the cell's label. Without one it takes a text it finds
            // in the row, which can be the menu's.
            cell.accessibilityLabel = content.spokenName
            drawGround(of: item, in: cell)
            // Only when it changes, as a new handle would take the place of the one being dragged.
            if content.hasHandle == cell.accessories.isEmpty {
                cell.accessories = content.hasHandle ? [.reorder(displayed: .always)] : []
            }
        }

        /// UIKit gives a held row the corners of its gap's place, so its ground is the card's, which keeps its own.
        private func drawGround(of item: Item, in cell: UICollectionViewListCell) {
            let isOnCard = rowsOnCard.contains(item)
            guard isOnCard == cell.automaticallyUpdatesBackgroundConfiguration else { return }
            cell.automaticallyUpdatesBackgroundConfiguration = !isOnCard
            cell.backgroundConfiguration = isOnCard ? .clear() : cell.defaultBackgroundConfiguration()
        }

        private func putRows(onCard rows: [Item]) {
            rowsOnCard = rows
            // At once, or the rows would be without a ground, or on two, for a frame.
            UIView.performWithoutAnimation {
                for cell in collectionView.visibleCells {
                    cell.setNeedsUpdateConfiguration()
                    cell.layoutIfNeeded()
                }
            }
        }

        private func drawHeader(of id: String, in header: UICollectionViewCell) {
            guard let server = shownServer(id) else { return }
            let font = Font(UIListContentConfiguration.groupedHeader().textProperties.font as CTFont)
            header.contentConfiguration = UIHostingConfiguration {
                SectionHeader(server: server, headingFont: font)
            }
            header.backgroundConfiguration = .clear()
        }

        // MARK: - Dragging

        /// Whether `item` may be dragged. The list asks when its handle is touched, and not again during the
        /// drag, so the rows noted here are those it began among, whatever replaces them later. It does not
        /// ask about a group's end, which has no handle.
        private func beginDrag(of item: Item) -> Bool {
            guard item.kind != .newGroup, let server = shownServer(item.server), server.isEditable else {
                return false
            }
            drag = Drag(rows: dataSource.snapshot().itemIdentifiers, item: item, server: server)
            return true
        }

        /// Notes the rows a group takes along, and lifts them with it before it moves.
        private func take() {
            carry = drag.flatMap(Carry.init)
            guard let group = carriedGroup()?.group else { return }
            // At once, as UIKit would slide every row to its place from an estimated one.
            UIView.performWithoutAnimation {
                guard let before = layout.layoutAttributesForItem(at: group)?.center else { return }
                let shown = before.y - collectionView.contentOffset.y
                layout.redraw(around: group)
                // What is out of view has its height estimated anew, which moves every row below it. The list
                // scrolls as far, so that all of them stay where they are seen. That can bring a row into view
                // which is measured only then, and moves them again.
                var after = before
                for _ in 0..<5 {
                    collectionView.layoutIfNeeded()
                    after = layout.layoutAttributesForItem(at: group)?.center ?? after
                    let shift = after.y - collectionView.contentOffset.y - shown
                    if abs(shift) < 0.5 { break }
                    collectionView.contentOffset.y += shift
                }
                guard after != before else { return }
                collectionView.updateInteractiveMovementTargetPosition(after)
                collectionView.layoutIfNeeded()
            }
        }

        /// Gives a group and its rows the level of the others again. Those of a drop stay under it until they
        /// stand there in the data source too.
        private func putDown() {
            guard let carry, !carry.isHeld, carry.isUnderGroup(in: dataSource.snapshot()),
                  let group = dataSource.indexPath(for: carry.group) else { return }
            self.carry = nil
            layout.redraw(around: group)
        }

        /// Keeps a drag in its own server's section, above New Group, and the gap for a group outside the others.
        func collectionView(
            _ collectionView: UICollectionView,
            targetIndexPathForMoveOfItemFromOriginalIndexPath original: IndexPath,
            atCurrentIndexPath current: IndexPath,
            toProposedIndexPath proposed: IndexPath
        ) -> IndexPath {
            var target = current
            if proposed.section == original.section,
               let server = dataSource.sectionIdentifier(for: original.section),
               let last = dataSource.snapshot().itemIdentifiers(inSection: server)
                   .lastIndex(where: { $0.kind != .newGroup }) {
                target = IndexPath(item: min(proposed.item, last), section: proposed.section)
                if carry != nil, let drag {
                    target.item = drag.server.draft.landing(ofGroupAt: original.item, to: target.item)
                }
            }
            if let drag, dataSource.itemIdentifier(for: original) != drag.item {
                // Noted for another row than the one that moves, or among rows replaced since.
                self.drag = nil
            }
            drag?.target = target
            return target
        }

        private func drop(_ transaction: NSDiffableDataSourceTransaction<String, Item>) {
            let drag = drag
            self.drag = nil
            // Without a target the noted row was not seen to move, and the one that did may be another.
            let isTaken = drag.map { $0.target != nil && take(transaction, of: $0) } ?? false
            // Not at once, as the data source is still taking the drop.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if isTaken {
                    // SwiftUI's next update shows the draft. The rows have their lines from before the drop
                    // until they are laid out anew.
                    self.collectionView.collectionViewLayout.invalidateLayout()
                } else {
                    // Puts the row back.
                    self.show(self.list)
                }
            }
        }

        /// Edits the draft as `drag` was dropped. `false` when that changes nothing.
        private func take(_ transaction: NSDiffableDataSourceTransaction<String, Item>, of drag: Drag) -> Bool {
            let before = drag.server.editor.draft
            drag.server.edit { draft in
                // Among other rows than those it began on, or than the draft's, the same place is another
                // library's.
                guard transaction.initialSnapshot.itemIdentifiers == drag.rows else { return nil }
                let old = transaction.initialSnapshot.itemIdentifiers(inSection: drag.server.id)
                let new = transaction.finalSnapshot.itemIdentifiers(inSection: drag.server.id)
                guard old.starts(with: Self.rows(of: draft, in: drag.server)),
                      // The list can take another row for the held one when rows are replaced under it.
                      old.filter({ $0 != drag.item }) == new.filter({ $0 != drag.item }),
                      let from = old.firstIndex(of: drag.item), let to = new.firstIndex(of: drag.item)
                else { return nil }
                return draft.moving(from: from, to: to)
            }
            return drag.server.editor.draft != before
        }

        // MARK: - The collection view

        private func makeCollectionView() -> ArrangeLibrariesCollectionView {
            var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
            configuration.headerMode = .supplementary
            // A group's end draws the line under the group, and none over itself.
            configuration.itemSeparatorHandler = { [weak self] indexPath, separators in
                var separators = separators
                let row = self?.drawnRow(at: indexPath)
                if row?.item.isGroupEnd == true { separators.topSeparatorVisibility = .hidden }
                if row?.below?.isGroupEnd == true { separators.bottomSeparatorVisibility = .hidden }
                return separators
            }

            let layout = ArrangeLibrariesLayout { _, environment in
                let section = NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
                // The list's own gap ends on half a pixel on some screens. The next server's rows would each
                // be rounded up or down from there, and the ground would show between two of them.
                section.contentInsets.bottom.round(.up)
                return section
            }
            layout.carriedGroup = { [weak self] in self?.carriedGroup() }
            self.layout = layout
            let view = ArrangeLibrariesCollectionView(frame: .zero, collectionViewLayout: layout)
            view.didTakeRow = { [weak self] in self?.take() }
            view.didLetGo = { [weak self] in self?.carry?.isHeld = false }
            view.didSettle = { [weak self] in self?.putDown() }
            view.didRaiseCard = { [weak self] in
                guard let self else { return }
                self.putRows(onCard: self.drag.map { [$0.item] + (self.carry?.rows ?? []) } ?? [])
            }
            view.didPutCardAway = { [weak self] in self?.putRows(onCard: []) }
            view.pathOfHeldRow = { [weak self] in
                guard let self, let row = self.rowsOnCard.first else { return nil }
                return self.dataSource.indexPath(for: row)
            }
            view.delegate = self
            view.allowsSelection = false
            // A row prepared before it is in view would miss what `show` draws in those that are.
            view.isPrefetchingEnabled = false
            let refreshControl = UIRefreshControl()
            refreshControl.addAction(UIAction { [weak self, weak refreshControl] _ in
                guard let self, let refreshControl else { return }
                Task {
                    await self.list.refresh()
                    refreshControl.endRefreshing()
                }
            }, for: .valueChanged)
            view.refreshControl = refreshControl
            return view
        }

        /// The section's rows as UIKit counts them. A held row has the place it would be dropped at, and the data
        /// source has it where it was.
        private func countedRows(inSection section: Int) -> [Item] {
            guard let server = dataSource.sectionIdentifier(for: section) else { return [] }
            var rows = dataSource.snapshot().itemIdentifiers(inSection: server)
            if collectionView.hasUncommittedUpdates, let drag, let target = drag.target, target.section == section,
               let original = rows.firstIndex(of: drag.item) {
                rows.insert(rows.remove(at: original), at: target.item)
            }
            return rows
        }

        private func carriedGroup() -> CarriedGroup? {
            guard let carry, let section = dataSource.indexPath(for: carry.group)?.section else { return nil }
            let rows = countedRows(inSection: section)
            guard let group = rows.firstIndex(of: carry.group), let first = rows.firstIndex(of: carry.rows[0]),
                  rows[first...].starts(with: carry.rows) else { return nil }
            let carried = first...(first + carry.rows.count - 1)
            return CarriedGroup(
                group: IndexPath(item: group, section: section), rows: carried,
                others: Self.topLevelRows(in: rows) { $0 == group || carried.contains($0) }
            )
        }

        /// The rows of each group, and that of each library outside one, without the rows of a held one.
        private static func topLevelRows(in rows: [Item], besides isCarried: (Int) -> Bool) -> [ClosedRange<Int>] {
            var found: [ClosedRange<Int>] = []
            var groupStart: Int?
            for (index, item) in rows.enumerated() where !isCarried(index) {
                switch item.kind {
                case .row(.group):
                    groupStart = index
                case .row(.groupEnd):
                    if let start = groupStart { found.append(start...index) }
                    groupStart = nil
                case .row(.library):
                    if groupStart == nil { found.append(index...index) }
                case .newGroup:
                    break
                }
            }
            return found
        }

        /// The row that UIKit counts at `indexPath`, and the one drawn under it.
        private func drawnRow(at indexPath: IndexPath) -> (item: Item, below: Item?)? {
            var rows = countedRows(inSection: indexPath.section)
            guard rows.indices.contains(indexPath.item) else { return nil }
            let item = rows[indexPath.item]
            if let carried = carriedGroup(), carried.group.section == indexPath.section, let carry {
                rows.removeSubrange(carried.rows)
                rows.insert(contentsOf: carry.rows, at: rows.firstIndex(of: carry.group)! + 1)
            }
            return (item, rows.drop { $0 != item }.dropFirst().first)
        }

        private func makeDataSource() -> DataSource {
            let rows = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
                cell.configurationUpdateHandler = { [weak self] cell, _ in self?.draw(item, in: cell) }
            }
            let headers = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
                elementKind: UICollectionView.elementKindSectionHeader
            ) { [weak self] header, _, indexPath in
                guard let id = self?.dataSource.sectionIdentifier(for: indexPath.section) else { return }
                header.configurationUpdateHandler = { [weak self] header, _ in self?.drawHeader(of: id, in: header) }
            }

            let dataSource = DataSource(collectionView: collectionView) { view, indexPath, item in
                view.dequeueConfiguredReusableCell(using: rows, for: indexPath, item: item)
            }
            dataSource.supplementaryViewProvider = { view, _, indexPath in
                view.dequeueConfiguredReusableSupplementary(using: headers, for: indexPath)
            }
            dataSource.reorderingHandlers.canReorderItem = { [weak self] item in
                self?.beginDrag(of: item) ?? false
            }
            dataSource.reorderingHandlers.didReorder = { [weak self] transaction in
                self?.drop(transaction)
            }
            return dataSource
        }
    }
}

/// What the list tells apart. A row keeps its item when it moves, and when its server's rows are
/// replaced, so that the scroll position and VoiceOver's focus stay.
private struct Item: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case row(LibraryArrangementDraft.Row.ID)
        case newGroup
    }

    /// Two servers can number their libraries alike.
    let server: String
    let kind: Kind

    var isGroupEnd: Bool {
        if case .row(.groupEnd) = kind { true } else { false }
    }
}

private struct Drag {
    /// Those of every server, as the drag began.
    let rows: [Item]
    let item: Item
    /// As the drag began, with the version of its rows.
    let server: ArrangeLibrariesSnapshot.Server
    /// Where the row would be dropped now.
    var target: IndexPath?
}

/// A group taken in hand, and its libraries and end, which go with it.
private struct Carry {
    let group: Item
    let rows: [Item]
    var isHeld = true

    /// `nil` when `drag` is that of a library.
    init?(_ drag: Drag) {
        guard case .row(.group(let key)) = drag.item.kind else { return nil }
        let below = drag.rows.drop { $0 != drag.item }.dropFirst()
        let end = Item(server: drag.item.server, kind: .row(.groupEnd(key)))
        guard let last = below.firstIndex(of: end) else { return nil }
        group = drag.item
        rows = Array(below[...last])
    }

    func isUnderGroup(in snapshot: NSDiffableDataSourceSnapshot<String, Item>) -> Bool {
        snapshot.itemIdentifiers.drop { $0 != group }.dropFirst().starts(with: rows)
    }
}

private extension ArrangeLibrariesSnapshot.Server {
    /// Makes an edit of this server's rows. The editor drops it when they have been replaced since.
    @MainActor
    func edit(_ change: (LibraryArrangementDraft) -> LibraryArrangementDraft?) {
        editor.apply(change(editor.draft), madeFrom: version)
    }

    /// Whether nothing has replaced `other`'s rows since. A new account's editor counts its versions
    /// from the start again.
    func hasRows(of other: Self) -> Bool {
        editor === other.editor && version == other.version
    }
}

// MARK: - Rows

private struct SectionHeader: View {
    let server: ArrangeLibrariesSnapshot.Server
    let headingFont: Font

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let heading = server.heading {
                Text(heading)
                    .font(headingFont)
                    .accessibilityAddTraits(.isHeader)
            }
            SteadyText(text: server.access.sentence, roomFor: LibraryArrangementEditor.Access.fixedSentences)
                .font(.footnote)
        }
        // Not `.secondary`, which is fainter in a header, as that is secondary itself.
        .foregroundStyle(Color(.secondaryLabel))
    }
}

private struct ItemView: View {
    let server: ArrangeLibrariesSnapshot.Server
    /// `nil` for New Group.
    let row: LibraryArrangementDraft.Row?
    let askName: (GroupNaming) -> Void

    /// `nil` when the server's rows do not hold `item`.
    init?(item: Item, server: ArrangeLibrariesSnapshot.Server, askName: @escaping (GroupNaming) -> Void) {
        switch item.kind {
        case .newGroup:
            row = nil
        case .row(let id):
            guard let row = server.draft.rows.first(where: { $0.id == id }) else { return nil }
            self.row = row
        }
        self.server = server
        self.askName = askName
    }

    private static let unnamedLibrary = "New library"

    /// `nil` for a group's end and New Group.
    var spokenName: String? {
        switch row {
        case .group(_, _, let name): name
        case .library(let id, let groupKey):
            LibraryGroupName.spoken(
                library: server.libraryNames[id] ?? Self.unnamedLibrary, in: group(groupKey)?.name
            )
        case .groupEnd, nil: nil
        }
    }

    private func group(_ key: Int?) -> LibraryArrangementDraft.GroupName? {
        server.draft.groups(besides: nil).first { $0.key == key }
    }

    var hasHandle: Bool {
        switch row {
        case .group, .library: server.isEditable
        case .groupEnd, nil: false
        }
    }

    /// The end of a group with libraries is no more than the room for the line under it.
    var isThin: Bool {
        if case .groupEnd(let key) = row { !server.draft.isEmptyGroup(key) } else { false }
    }

    var body: some View {
        content
            // The app's tint does not reach a collection view's cells.
            .tint(TaiyakuTheme.accent)
    }

    @ViewBuilder
    private var content: some View {
        switch row {
        case .group(let key, _, let name):
            NamedRow(
                name: name, systemImage: "tray.2", isHeading: true,
                isEditable: server.isEditable, version: server.version
            ) {
                Button("Rename", systemImage: "pencil") {
                    askName(GroupNaming(
                        editor: server.editor, version: server.version, group: .init(key: key, name: name)
                    ))
                }
                steps
                Button("Delete Group", systemImage: "trash", role: .destructive) {
                    server.edit { $0.deletingGroup(key) }
                }
            }
            .fontWeight(.semibold)
        case .library(let id, let groupKey):
            let name = server.libraryNames[id]
            NamedRow(
                name: name ?? Self.unnamedLibrary,
                nameStyle: name == nil ? .secondary : .primary,
                systemImage: "tray.full",
                spokenName: spokenName,
                isInGroup: groupKey != nil,
                isEditable: server.isEditable,
                version: server.version
            ) {
                steps
                destinations(ofLibrary: id, inGroup: groupKey)
            }
        case .groupEnd:
            Group {
                if isThin {
                    Color.clear.frame(height: 12)
                } else {
                    // A library's height, as a drop on this row is the only way in from below.
                    NamedRow(name: " ", systemImage: "tray.full", isEditable: false, version: server.version) {}
                        .hidden()
                }
            }
            .accessibilityHidden(true)
        case nil:
            Button {
                askName(GroupNaming(editor: server.editor, version: server.version, group: nil))
            } label: {
                Label("New Group", systemImage: "plus")
                    .labelStyle(RowLabelStyle())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // The row's margins take the tap too.
                    .contentShape(Rectangle().inset(by: -20))
            }
            .disabled(!server.isEditable)
        }
    }

    @ViewBuilder
    private var steps: some View {
        if let row {
            Button("Move Up", systemImage: "arrow.up") {
                server.edit { $0.stepping(row.id, by: -1) }
            }
            .disabled(server.draft.stepping(row.id, by: -1) == nil)
            Button("Move Down", systemImage: "arrow.down") {
                server.edit { $0.stepping(row.id, by: 1) }
            }
            .disabled(server.draft.stepping(row.id, by: 1) == nil)
        }
    }

    private func destinations(ofLibrary id: Int, inGroup groupKey: Int?) -> some View {
        Section {
            ForEach(server.draft.groups(besides: groupKey)) { group in
                Button("Move to \(group.name)", systemImage: "tray.and.arrow.down") {
                    server.edit { $0.moving(library: id, toGroup: group.key) }
                }
            }
            if let own = group(groupKey) {
                Button("Move Out of \(own.name)", systemImage: "tray.and.arrow.up") {
                    server.edit { $0.moving(library: id, toGroup: nil) }
                }
            }
        }
    }
}

/// A group's or a library's row, with its menu while the list can be edited.
private struct NamedRow<Actions: View>: View {
    let name: String
    var nameStyle: HierarchicalShapeStyle = .primary
    let systemImage: String
    var isHeading = false
    /// What VoiceOver says for the name, where that alone does not tell what the eye sees.
    var spokenName: String?
    var isInGroup = false
    let isEditable: Bool
    /// That of the rows this one is among.
    let version: Int
    @ViewBuilder let actions: Actions

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private static var menuTarget: CGFloat { 44 }

    /// An icon beside a name or an indent before it would break most names in two at the largest text
    /// sizes.
    private var hasRoomBesideName: Bool { !dynamicTypeSize.isAccessibilitySize }

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if hasRoomBesideName {
                    Label {
                        Text(name).foregroundStyle(nameStyle)
                    } icon: {
                        Image(systemName: systemImage).foregroundStyle(.tint)
                    }
                    .labelStyle(RowLabelStyle())
                } else {
                    Text(name).foregroundStyle(nameStyle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // The icon would be spoken by its symbol's name.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenName ?? name)
            // Voice Control takes what is seen, for the menu too.
            .accessibilityInputLabels([name])
            .accessibilityAddTraits(isHeading ? [.isStaticText, .isHeader] : .isStaticText)
            if isEditable {
                Menu {
                    actions
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(minWidth: Self.menuTarget, minHeight: Self.menuTarget)
                        .contentShape(Rectangle())
                }
                .fontWeight(.regular)
                .foregroundStyle(.secondary)
                // The target would otherwise make the row taller than one without a menu.
                .padding(.vertical, -Self.menuTarget / 2)
                .accessibilityLabel("Actions for \(spokenName ?? name)")
                .accessibilityInputLabels(["Actions for \(name)"])
                // Another one when the rows are replaced, so that a menu opened on the old rows closes
                // and does not act on the new ones.
                .id(version)
                // With the default transition, a menu that comes in while the data source applies a snapshot
                // is not seen until its row is drawn again.
                .transition(.identity)
            }
        }
        .padding(.leading, isInGroup && hasRoomBesideName ? 10 : 0)
        .overlay(alignment: .leading) {
            // Stands in the row's margin, where it takes no width from the name.
            if isInGroup, !hasRoomBesideName {
                Capsule()
                    .fill(.secondary)
                    .frame(width: 3)
                    .padding(.leading, -10)
            }
        }
    }
}

/// Every name starts at the same place, whatever its icon's width.
private struct RowLabelStyle: LabelStyle {
    @ScaledMetric private var iconWidth: CGFloat = 24

    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            configuration.icon
                .imageScale(.large)
                // No height, as the taller icons would make their rows taller than the others.
                .frame(width: iconWidth, height: 0)
            configuration.title
        }
    }
}
#endif
