import Foundation

/// A group of libraries, as an account's arrangement lists it.
public struct LibraryArrangementGroup: Sendable, Equatable {
    /// `nil` for a group the server has not stored yet.
    public var id: Int?
    public var name: String
    /// Remote library ids, in order.
    public var libraries: [Int]

    public init(id: Int? = nil, name: String, libraries: [Int]) {
        self.id = id
        self.name = name
        self.libraries = libraries
    }

    /// Names compare by Unicode scalars, as the server's do: canonically equal spellings are two names.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name.unicodeScalars.elementsEqual(rhs.name.unicodeScalars)
            && lhs.libraries == rhs.libraries
    }
}

/// One top-level item of an arrangement.
public enum LibraryArrangementItem: Sendable, Equatable, Codable {
    case group(LibraryArrangementGroup)
    case library(Int)

    private enum CodingKeys: String, CodingKey {
        case kind, id, name, libraries
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "group":
            self = .group(LibraryArrangementGroup(
                id: try container.decodeIfPresent(Int.self, forKey: .id),
                name: try container.decode(String.self, forKey: .name),
                libraries: try container.decode([Int].self, forKey: .libraries)
            ))
        case "library":
            self = .library(try container.decode(Int.self, forKey: .id))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown arrangement item kind: \(kind)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .group(let group):
            try container.encode("group", forKey: .kind)
            // The server reads a new group by its missing key and refuses `"id": null`.
            try container.encodeIfPresent(group.id, forKey: .id)
            try container.encode(group.name, forKey: .name)
            try container.encode(group.libraries, forKey: .libraries)
        case .library(let id):
            try container.encode("library", forKey: .kind)
            try container.encode(id, forKey: .id)
        }
    }
}

/// An account's stored arrangement and the revision a save is based on.
public struct LibraryArrangement: Sendable, Equatable, Codable {
    public var revision: Int
    public var items: [LibraryArrangementItem]

    public init(revision: Int, items: [LibraryArrangementItem]) {
        self.revision = revision
        self.items = items
    }
}

/// The server's rules for a group's name. It compares and counts Unicode
/// scalars, where Swift's `String` compares canonical equivalents and counts
/// grapheme clusters.
public enum LibraryGroupName {
    private static let lengthLimit = 100
    private static let groupLimit = 1000

    /// `name` as the server stores it: without Unicode White_Space at either end.
    public static func trimmed(_ name: String) -> String {
        var scalars = Substring(name).unicodeScalars
        while let first = scalars.first, first.properties.isWhitespace {
            scalars.removeFirst()
        }
        while let last = scalars.last, last.properties.isWhitespace {
            scalars.removeLast()
        }
        return String(String.UnicodeScalarView(scalars))
    }

    /// The server's sentence refusing `name` for a group beside the groups called
    /// `others`, or `nil`.
    public static func refusal(_ name: String, among others: [String]) -> String? {
        if others.count >= groupLimit {
            return "an arrangement holds at most \(groupLimit) groups"
        }
        let name = trimmed(name)
        if name.isEmpty {
            return "a group needs a name"
        }
        if name.unicodeScalars.count > lengthLimit {
            return "a group name is at most \(lengthLimit) characters"
        }
        let key = folded(name)
        if let clash = others.map(trimmed).first(where: { folded($0).unicodeScalars.elementsEqual(key.unicodeScalars) }) {
            return "a group is already called `\(clash)`"
        }
        return nil
    }

    /// `name` with ASCII letters alone lowered.
    private static func folded(_ name: String) -> String {
        String(decoding: name.utf8.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }, as: UTF8.self)
    }
}

/// A stored group of one source's libraries.
public struct TaiyakuLibraryGroup: Sendable, Equatable, Identifiable {
    public var id: String
    public var sourceID: String
    public var remoteID: Int
    public var name: String
    /// Index among all top-level items of the arrangement.
    public var position: Int

    public init(id: String, sourceID: String, remoteID: Int, name: String, position: Int) {
        self.id = id
        self.sourceID = sourceID
        self.remoteID = remoteID
        self.name = name
        self.position = position
    }

    /// The source-scoped `id`, since two servers give out the same remote ids.
    public static func id(sourceID: String, remoteID: Int) -> String {
        "\(sourceID):group:\(remoteID)"
    }
}

/// An arrangement as the rows that store it.
public struct LibraryArrangementRows: Sendable, Equatable {
    public struct Place: Sendable, Equatable {
        public var groupID: String?
        /// Index in the arrangement's known libraries read in order.
        public var sortOrder: Int

        public init(groupID: String?, sortOrder: Int) {
            self.groupID = groupID
            self.sortOrder = sortOrder
        }
    }

    public var groups: [TaiyakuLibraryGroup]
    /// Keyed by remote library id.
    public var places: [Int: Place]

    /// A group without an id has no row, so its libraries are placed in no
    /// group, keeping their place in the order. A server's answer has none.
    ///
    /// A library outside `knownLibraries`, by remote id, gets no place and no
    /// position: a position counted for one is a gap that `TaiyakuLibraryLayout`
    /// fills with whichever library comes next.
    public init(items: [LibraryArrangementItem], sourceID: String, knownLibraries: Set<Int>) {
        var groups: [TaiyakuLibraryGroup] = []
        var places: [Int: Place] = [:]
        var sortOrder = 0
        var position = 0
        func place(_ library: Int, in groupID: String?) {
            guard knownLibraries.contains(library) else { return }
            places[library] = Place(groupID: groupID, sortOrder: sortOrder)
            sortOrder += 1
        }
        for item in items {
            switch item {
            case .library(let library):
                guard knownLibraries.contains(library) else { continue }
                place(library, in: nil)
            case .group(let group):
                let groupID = group.id.map { remoteID in
                    let id = TaiyakuLibraryGroup.id(sourceID: sourceID, remoteID: remoteID)
                    groups.append(TaiyakuLibraryGroup(
                        id: id,
                        sourceID: sourceID,
                        remoteID: remoteID,
                        name: group.name,
                        position: position
                    ))
                    return id
                }
                for library in group.libraries {
                    place(library, in: groupID)
                }
            }
            position += 1
        }
        self.groups = groups
        self.places = places
    }
}

/// One top-level row of a source's libraries.
public enum TaiyakuLibraryEntry: Sendable, Equatable, Identifiable {
    case group(TaiyakuLibraryGroup, [TaiyakuLibrary])
    case library(TaiyakuLibrary)

    public var id: String {
        switch self {
        case .group(let group, _): group.id
        case .library(let library): library.id
        }
    }
}

public enum TaiyakuLibraryLayout {
    /// Every library exactly once: each group at its position, and the other
    /// places filled with the libraries of no given group, by `sortOrder`.
    public static func entries(
        libraries: [TaiyakuLibrary],
        groups: [TaiyakuLibraryGroup],
        keepingEmptyGroups: Bool
    ) -> [TaiyakuLibraryEntry] {
        let groupIDs = Set(groups.map(\.id))
        var members: [String: [TaiyakuLibrary]] = [:]
        var loose: [TaiyakuLibrary] = []
        for library in libraries.sorted(by: { $0.sortOrder < $1.sortOrder }) {
            if let groupID = library.groupID, groupIDs.contains(groupID) {
                members[groupID, default: []].append(library)
            } else {
                loose.append(library)
            }
        }

        var entries: [TaiyakuLibraryEntry] = []
        var remainingGroups = groups.sorted { $0.position < $1.position }[...]
        var remainingLoose = loose[...]
        // Counts the groups left out too, so the rows after one keep their order.
        var position = 0
        while !remainingGroups.isEmpty || !remainingLoose.isEmpty {
            if let group = remainingGroups.first, group.position <= position || remainingLoose.isEmpty {
                remainingGroups.removeFirst()
                let held = members[group.id] ?? []
                if keepingEmptyGroups || !held.isEmpty {
                    entries.append(.group(group, held))
                }
            } else {
                entries.append(.library(remainingLoose.removeFirst()))
            }
            position += 1
        }
        return entries
    }
}
