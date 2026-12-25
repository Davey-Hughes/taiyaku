import CoreModels
import Foundation

/// An arrangement as the editor holds it, and each move and edit it makes. Names are trimmed as the
/// server trims them, so that an accepted save is answered with the rows drawn. The rest of the
/// server's rules for them are `LibraryGroupName`'s, and are not checked here.
struct LibraryArrangementDraft: Equatable, Sendable {
    /// One row of the editor's list: a group's row, its libraries and its end, or a library at the
    /// top level.
    enum Row: Equatable, Identifiable, Sendable {
        /// What a row keeps through every move, rename and adopted id, so that a list animates it
        /// and does not replace it.
        enum ID: Hashable, Sendable {
            case group(Int)
            case library(Int)
            case groupEnd(Int)
        }

        case group(key: Int, id: Int?, name: String)
        case library(id: Int, groupKey: Int?)
        case groupEnd(key: Int)

        var id: ID {
            switch self {
            case .group(let key, _, _): .group(key)
            case .library(let id, _): .library(id)
            case .groupEnd(let key): .groupEnd(key)
            }
        }

        /// A name compares by Unicode scalars, as the server's do.
        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case let (.group(key, id, name), .group(otherKey, otherID, otherName)):
                key == otherKey && id == otherID && name.unicodeScalars.elementsEqual(otherName.unicodeScalars)
            case let (.library(id, key), .library(otherID, otherKey)):
                id == otherID && key == otherKey
            case let (.groupEnd(key), .groupEnd(otherKey)):
                key == otherKey
            default:
                false
            }
        }
    }

    private struct Group: Equatable, Sendable {
        /// Names the group from the moment it is made, where `id` waits for the save that stores it.
        let key: Int
        var id: Int?
        var name: String
        var libraries: [Int]

        /// A name compares by Unicode scalars, as the server's do.
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.key == rhs.key && lhs.id == rhs.id && lhs.name.unicodeScalars.elementsEqual(rhs.name.unicodeScalars)
                && lhs.libraries == rhs.libraries
        }
    }

    private enum Entry: Equatable, Sendable {
        case group(Group)
        case library(Int)
    }

    /// Where a row stands among the others: an index in a group, or at the top level.
    private struct Place: Equatable {
        var group: Int?
        var index: Int
    }

    private var entries: [Entry] = []
    private var nextKey = 0

    private init() {}

    init(items: [LibraryArrangementItem]) {
        self = Self().replacing(with: items)
    }

    /// The rows of `items`. A group this draft holds too, by id, keeps its key, so that a list keeps
    /// its row.
    func replacing(with items: [LibraryArrangementItem]) -> Self {
        var keys: [Int: Int] = [:]
        for case .group(let group) in entries {
            if let id = group.id { keys[id] = group.key }
        }
        var draft = Self()
        draft.nextKey = nextKey
        // No answer is checked for a library that stands in two places, and a list cannot tell its two
        // rows apart. The first counts.
        var placed: Set<Int> = []
        for item in items {
            switch item {
            case .library(let id):
                if placed.insert(id).inserted { draft.entries.append(.library(id)) }
            case .group(let group):
                let key: Int
                if let kept = group.id.flatMap({ keys.removeValue(forKey: $0) }) {
                    key = kept
                } else {
                    key = draft.nextKey
                    draft.nextKey += 1
                }
                draft.entries.append(.group(Group(
                    key: key, id: group.id, name: group.name,
                    libraries: group.libraries.filter { placed.insert($0).inserted }
                )))
            }
        }
        return draft
    }

    var rows: [Row] { entries.flatMap(Self.rows(of:)) }

    struct GroupName: Equatable, Identifiable {
        let key: Int
        let name: String

        var id: Int { key }
    }

    /// The groups in order, without that of `key`.
    func groups(besides key: Int?) -> [GroupName] {
        entries.compactMap { entry in
            guard case .group(let group) = entry, group.key != key else { return nil }
            return GroupName(key: group.key, name: group.name)
        }
    }

    func isEmptyGroup(_ key: Int) -> Bool {
        Self.groupEntry(key, in: entries)?.group.libraries.isEmpty ?? false
    }

    var items: [LibraryArrangementItem] {
        entries.map { entry in
            switch entry {
            case .library(let id):
                .library(id)
            case .group(let group):
                .group(LibraryArrangementGroup(id: group.id, name: group.name, libraries: group.libraries))
            }
        }
    }

    // MARK: - Moves

    /// A drag of one row: its place in `rows` before and after. A group takes its libraries with it, and
    /// dropped inside another group lands after that one. A library dragged down onto an empty group's
    /// end is in that group. `nil` when nothing changes.
    func moving(from: Int, to: Int) -> Self? {
        var rows = rows
        guard rows.indices.contains(from), rows.indices.contains(to),
              let taken = takingOut(rows[from].id) else { return nil }
        let dragged = Set(Self.rows(of: taken.item).map(\.id))
        rows.remove(at: from)
        // The row dragged down onto makes way by moving up, and so stands above the drop.
        let isOnEmptyGroup = if from < to, case .groupEnd(let key) = rows[to - 1] {
            isEmptyGroup(key)
        } else {
            false
        }
        // The drop is just above the first row from here on that stays where it is.
        let below = rows[(isOnEmptyGroup ? to - 1 : to)...].first { !dragged.contains($0.id) }
        return putting(taken.item, into: taken.rest, at: Self.place(for: taken.item, above: below, in: taken.rest))
    }

    /// Where the group at `from` in `rows` lands when it is held at `to`: the place that `moving(from:to:)`
    /// puts it at, counted as `to` is. Never one inside another group. `from` when nothing changes.
    func landing(ofGroupAt from: Int, to: Int) -> Int {
        guard rows.indices.contains(from), case .group(let key, _, _) = rows[from],
              let landed = moving(from: from, to: to),
              let index = Self.groupEntry(key, in: landed.entries)?.index else { return from }
        guard let below = landed.entries[(index + 1)...].first.map({ Self.rows(of: $0)[0].id }),
              let place = rows.firstIndex(where: { $0.id == below }) else { return rows.count - 1 }
        // The row the group is taken from no longer counts.
        return place > from ? place - 1 : place
    }

    /// The library at the end of group `key`, or with no key out of its group to just after it.
    /// `nil` when nothing changes.
    func moving(library: Int, toGroup key: Int?) -> Self? {
        guard let taken = takingOut(.library(library)) else { return nil }
        let place: Place
        if let key {
            guard let target = Self.groupEntry(key, in: taken.rest) else { return nil }
            place = Place(group: key, index: target.group.libraries.count)
        } else {
            guard let from = taken.place.group, let within = Self.groupEntry(from, in: taken.rest) else { return nil }
            place = Place(group: nil, index: within.index + 1)
        }
        return putting(taken.item, into: taken.rest, at: place)
    }

    /// The row `offset` places on among those a row of its kind may take: a library steps into a
    /// group at one edge and out at the other, a group over whole top-level items. `nil` past an
    /// end, and for a group's end.
    func stepping(_ row: Row.ID, by offset: Int) -> Self? {
        guard let taken = takingOut(row) else { return nil }
        let places = Self.places(for: taken.item, in: taken.rest)
        guard let here = places.firstIndex(of: taken.place), places.indices.contains(here + offset) else {
            return nil
        }
        return putting(taken.item, into: taken.rest, at: places[here + offset])
    }

    // MARK: - Edits

    func addingGroup(named name: String) -> Self {
        var draft = self
        draft.entries.append(.group(Group(
            key: nextKey, id: nil, name: LibraryGroupName.trimmed(name), libraries: []
        )))
        draft.nextKey += 1
        return draft
    }

    /// `nil` when nothing changes.
    func renamingGroup(_ key: Int, to name: String) -> Self? {
        let name = LibraryGroupName.trimmed(name)
        guard var target = Self.groupEntry(key, in: entries),
              !target.group.name.unicodeScalars.elementsEqual(name.unicodeScalars) else { return nil }
        target.group.name = name
        var draft = self
        draft.entries[target.index] = .group(target.group)
        return draft
    }

    /// The group's libraries take its place, in order.
    func deletingGroup(_ key: Int) -> Self {
        var draft = self
        draft.entries = entries.flatMap { entry -> [Entry] in
            guard case .group(let group) = entry, group.key == key else { return [entry] }
            return group.libraries.map(Entry.library)
        }
        return draft
    }

    /// The ids a save of `sent` gave its new groups, on this draft, which may have been edited
    /// since. An answer has no keys, but the server keeps a save's order: the n-th group sent
    /// without an id is the n-th answered group whose id the save did not hold.
    func adoptingIDs(from answer: [LibraryArrangementItem], sent: Self) -> Self {
        var held: Set<Int> = []
        var newKeys: [Int] = []
        for case .group(let group) in sent.entries {
            if let id = group.id {
                held.insert(id)
            } else {
                newKeys.append(group.key)
            }
        }
        let given = answer.compactMap { item -> Int? in
            guard case .group(let group) = item, let id = group.id, !held.contains(id) else { return nil }
            return id
        }
        return givingIDs(Dictionary(uniqueKeysWithValues: zip(newKeys, given)))
    }

    /// The ids `other`, a draft of the same rows, has for groups that have none here.
    func adoptingIDs(of other: Self) -> Self {
        var ids: [Int: Int] = [:]
        for case .group(let group) in other.entries {
            ids[group.key] = group.id
        }
        return givingIDs(ids)
    }

    /// `ids` is by key. A group that has an id keeps it.
    private func givingIDs(_ ids: [Int: Int]) -> Self {
        var draft = self
        draft.entries = entries.map { entry in
            guard case .group(var group) = entry, group.id == nil, let id = ids[group.key] else { return entry }
            group.id = id
            return .group(group)
        }
        return draft
    }

    // MARK: - Places

    private static func rows(of entry: Entry) -> [Row] {
        switch entry {
        case .library(let id):
            [.library(id: id, groupKey: nil)]
        case .group(let group):
            [.group(key: group.key, id: group.id, name: group.name)]
                + group.libraries.map { .library(id: $0, groupKey: group.key) }
                + [.groupEnd(key: group.key)]
        }
    }

    private static func groupEntry(_ key: Int, in entries: [Entry]) -> (index: Int, group: Group)? {
        for (index, entry) in entries.enumerated() {
            if case .group(let group) = entry, group.key == key { return (index, group) }
        }
        return nil
    }

    /// The row's entry, where it stood, and the entries without it. A group's end is not a row that
    /// can be taken.
    private func takingOut(_ row: Row.ID) -> (item: Entry, place: Place, rest: [Entry])? {
        var rest = entries
        for (index, entry) in entries.enumerated() {
            switch (entry, row) {
            case (.library(let id), .library(let wanted)) where id == wanted:
                return (rest.remove(at: index), Place(group: nil, index: index), rest)
            case (.group(let group), .group(let key)) where group.key == key:
                return (rest.remove(at: index), Place(group: nil, index: index), rest)
            case (.group(var group), .library(let wanted)):
                guard let inner = group.libraries.firstIndex(of: wanted) else { continue }
                group.libraries.remove(at: inner)
                rest[index] = .group(group)
                return (.library(wanted), Place(group: group.key, index: inner), rest)
            default:
                continue
            }
        }
        return nil
    }

    /// The place that draws `item` just above the row `below`, or last with no row below.
    private static func place(for item: Entry, above below: Row?, in rest: [Entry]) -> Place {
        let end = Place(group: nil, index: rest.count)
        let within: (key: Int, library: Int?)
        switch below {
        case .library(let library, let key?)?: within = (key, library)
        case .groupEnd(let key)?: within = (key, nil)
        default:
            let index = rest.firstIndex { rows(of: $0).first?.id == below?.id }
            return index.map { Place(group: nil, index: $0) } ?? end
        }
        guard let target = groupEntry(within.key, in: rest) else { return end }
        // Groups do not nest.
        if case .group = item { return Place(group: nil, index: target.index + 1) }
        let libraries = target.group.libraries
        let index = within.library.flatMap(libraries.firstIndex(of:)) ?? libraries.count
        return Place(group: within.key, index: index)
    }

    /// Every place `item` may take among `rest`, in reading order.
    private static func places(for item: Entry, in rest: [Entry]) -> [Place] {
        var places: [Place] = []
        for (index, entry) in rest.enumerated() {
            places.append(Place(group: nil, index: index))
            if case .library = item, case .group(let group) = entry {
                places += (0...group.libraries.count).map { Place(group: group.key, index: $0) }
            }
        }
        places.append(Place(group: nil, index: rest.count))
        return places
    }

    /// The draft with `item` at `place`, or `nil` when that is where it was.
    private func putting(_ item: Entry, into rest: [Entry], at place: Place) -> Self? {
        var placed = rest
        if let key = place.group {
            guard case .library(let library) = item, var target = Self.groupEntry(key, in: rest) else { return nil }
            target.group.libraries.insert(library, at: place.index)
            placed[target.index] = .group(target.group)
        } else {
            placed.insert(item, at: place.index)
        }
        guard placed != entries else { return nil }
        var draft = self
        draft.entries = placed
        return draft
    }
}
