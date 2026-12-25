import CoreModels
import Foundation
import Testing

/// Reads `docs/contracts/{name}.json`, which the server's and the web's tests read too.
func loadAppUIContract<T: Decodable>(
    _ name: String,
    as type: T.Type,
    filePath: StaticString = #filePath
) throws -> T {
    var cursor = URL(fileURLWithPath: "\(filePath)").deletingLastPathComponent()
    var foundURL: URL?
    for _ in 0..<12 {
        let candidate = cursor.appendingPathComponent("docs/contracts/\(name).json")
        if FileManager.default.fileExists(atPath: candidate.path) {
            foundURL = candidate
            break
        }
        let parent = cursor.deletingLastPathComponent()
        if parent.path == cursor.path {
            break
        }
        cursor = parent
    }
    let contractURL = try #require(
        foundURL,
        "Missing cross-client contract file docs/contracts/\(name).json"
    )
    let data = try Data(contentsOf: contractURL)
    return try JSONDecoder().decode(T.self, from: data)
}

/// What `docs/contracts/library-arrangement.json` says an account reads and saves.
struct ArrangementContract: Decodable {
    struct Library: Decodable {
        let id: Int
        let name: String
    }

    struct Read: Decodable {
        struct Expect: Decodable {
            let items: [LibraryArrangementItem]
            let libraries: [Int]
        }

        let name: String
        let expect: Expect

        /// The items a sidebar draws: it leaves out a group without a library.
        var drawn: [LibraryArrangementItem] {
            expect.items.filter { item in
                if case .group(let group) = item { return !group.libraries.isEmpty }
                return true
            }
        }

        private enum CodingKeys: String, CodingKey {
            case name = "case"
            case expect
        }
    }

    struct Saves: Decodable {
        struct GroupCount: Decodable {
            let limit: Int
            let answer: String
        }

        /// What the account reads before any of the saves.
        let current: LibraryArrangement
        let groupCount: GroupCount

        private enum CodingKeys: String, CodingKey {
            case current
            case groupCount = "group_count"
        }
    }

    let libraries: [Library]
    let arrangements: [Read]
    let saves: Saves

    /// The reads with the group Manga, whose id is 7 in each.
    var readsWithManga: [Read] {
        arrangements.filter { read in
            read.expect.items.contains { item in
                if case .group(let group) = item { return group.id == 7 && group.name == "Manga" }
                return false
            }
        }
    }

    static func load() throws -> Self {
        try loadAppUIContract("library-arrangement", as: Self.self)
    }
}

/// The drawn entries in the contract's own form.
func items(of entries: [TaiyakuLibraryEntry]) -> [LibraryArrangementItem] {
    entries.map { entry in
        switch entry {
        case .library(let library):
            return .library(library.remoteID)
        case .group(let group, let libraries):
            return .group(LibraryArrangementGroup(
                id: group.remoteID,
                name: group.name,
                libraries: libraries.map(\.remoteID)
            ))
        }
    }
}
