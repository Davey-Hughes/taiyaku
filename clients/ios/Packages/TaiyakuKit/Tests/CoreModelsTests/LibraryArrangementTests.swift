import Foundation
import Testing
@testable import CoreModels

private struct ArrangementContract: Decodable {
    struct Library: Decodable {
        let id: Int
        let name: String
    }

    struct Case: Decodable {
        struct Expect: Decodable {
            let revision: Int
            let items: [LibraryArrangementItem]
            let libraries: [Int]
        }

        let name: String
        let expect: Expect

        private enum CodingKeys: String, CodingKey {
            case name = "case"
            case expect
        }
    }

    struct Saves: Decodable {
        struct Refusal: Decodable {
            struct Body: Decodable {
                let items: [LibraryArrangementItem]
            }

            let code: Int
            let save: Body
            /// A string for a refused save, an object or `"current"` otherwise.
            let answer: String?

            private enum CodingKeys: String, CodingKey {
                case code, save, answer
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                code = try container.decode(Int.self, forKey: .code)
                save = try container.decode(Body.self, forKey: .save)
                answer = try? container.decode(String.self, forKey: .answer)
            }
        }

        struct GroupCount: Decodable {
            let limit: Int
            let answer: String
        }

        let cases: [Refusal]
        let groupCount: GroupCount

        private enum CodingKeys: String, CodingKey {
            case cases
            case groupCount = "group_count"
        }
    }

    let libraries: [Library]
    let arrangements: [Case]
    let saves: Saves
}

private func loadArrangementContract(filePath: StaticString = #filePath) throws -> ArrangementContract {
    var url = URL(fileURLWithPath: "\(filePath)")
    for _ in 0..<7 {
        url.deleteLastPathComponent()
    }
    url.appendPathComponent("docs/contracts/library-arrangement.json")
    return try JSONDecoder().decode(ArrangementContract.self, from: Data(contentsOf: url))
}

private func library(_ remoteID: Int, _ name: String, groupID: String? = nil, sortOrder: Int) -> TaiyakuLibrary {
    TaiyakuLibrary(
        id: "s:library:\(remoteID)",
        sourceID: "s",
        remoteID: remoteID,
        name: name,
        sortOrder: sortOrder,
        groupID: groupID
    )
}

private func items(of entries: [TaiyakuLibraryEntry]) -> [LibraryArrangementItem] {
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

private func libraryOrder(of entries: [TaiyakuLibraryEntry]) -> [Int] {
    entries.flatMap { entry in
        switch entry {
        case .library(let library): return [library.remoteID]
        case .group(_, let libraries): return libraries.map(\.remoteID)
        }
    }
}

@Suite("LibraryArrangementTests")
struct LibraryArrangementTests {
    @Test func everyReadCaseLaysOutAsTheContractSays() throws {
        let contract = try loadArrangementContract()
        let names = Dictionary(uniqueKeysWithValues: contract.libraries.map { ($0.id, $0.name) })
        #expect(!contract.arrangements.isEmpty)

        for read in contract.arrangements {
            let rows = LibraryArrangementRows(items: read.expect.items, sourceID: "s", knownLibraries: Set(names.keys))
            let libraries = try rows.places.map { remoteID, place in
                library(remoteID, try #require(names[remoteID]), groupID: place.groupID, sortOrder: place.sortOrder)
            }
            // Stored rows come in no promised order.
            let shuffled = libraries.sorted { $0.remoteID > $1.remoteID }
            let groups = Array(rows.groups.reversed())

            let whole = TaiyakuLibraryLayout.entries(libraries: shuffled, groups: groups, keepingEmptyGroups: true)
            #expect(items(of: whole) == read.expect.items, "\(read.name)")
            #expect(libraryOrder(of: whole) == read.expect.libraries, "\(read.name)")

            let drawn = TaiyakuLibraryLayout.entries(libraries: shuffled, groups: groups, keepingEmptyGroups: false)
            let holding = read.expect.items.filter { item in
                if case .group(let group) = item { return !group.libraries.isEmpty }
                return true
            }
            #expect(items(of: drawn) == holding, "\(read.name)")
            #expect(libraryOrder(of: drawn) == read.expect.libraries, "\(read.name)")
        }
    }

    @Test func aLibraryWhoseGroupIsNotGivenIsAtTheTopLevel() {
        let entries = TaiyakuLibraryLayout.entries(
            libraries: [
                library(11, "Volumes", groupID: "s:group:7", sortOrder: 1),
                library(12, "Raw", sortOrder: 0),
            ],
            groups: [],
            keepingEmptyGroups: true
        )
        #expect(libraryOrder(of: entries) == [12, 11])

        // A group without an id has no row to name.
        let rows = LibraryArrangementRows(
            items: [.group(LibraryArrangementGroup(name: "Later", libraries: [11]))],
            sourceID: "s",
            knownLibraries: [11]
        )
        #expect(rows.groups.isEmpty)
        #expect(rows.places == [11: .init(groupID: nil, sortOrder: 0)])
    }

    @Test func anEmptyGroupLeftOutStillTakesItsPlace() {
        let empty = TaiyakuLibraryGroup(id: "s:group:9", sourceID: "s", remoteID: 9, name: "Later", position: 0)
        let manga = TaiyakuLibraryGroup(id: "s:group:7", sourceID: "s", remoteID: 7, name: "Manga", position: 2)
        let entries = TaiyakuLibraryLayout.entries(
            libraries: [
                library(15, "comics", sortOrder: 0),
                library(11, "Volumes", groupID: manga.id, sortOrder: 1),
                library(12, "Raw", sortOrder: 2),
            ],
            groups: [empty, manga],
            keepingEmptyGroups: false
        )
        #expect(entries.map(\.id) == [library(15, "comics", sortOrder: 0).id, manga.id, library(12, "Raw", sortOrder: 2).id])
    }

    @Test func aRefusedNameSaysTheServersSentence() throws {
        let contract = try loadArrangementContract()
        var refused: [String] = []
        for save in contract.saves.cases where save.code == 400 {
            let answer = try #require(save.answer)
            guard answer.hasPrefix("a group needs") || answer.hasPrefix("a group name")
                || answer.hasPrefix("a group is already") else { continue }
            var earlier: [String] = []
            var sentence: String?
            for case .group(let group) in save.save.items where sentence == nil {
                sentence = LibraryGroupName.refusal(group.name, among: earlier)
                earlier.append(group.name)
            }
            #expect(sentence == answer)
            refused.append(answer)
        }
        #expect(refused.count == 3)

        let count = contract.saves.groupCount
        let full = (1...count.limit).map(String.init)
        #expect(LibraryGroupName.refusal("More", among: Array(full.dropLast())) == nil)
        #expect(LibraryGroupName.refusal("More", among: full) == count.answer)

        #expect(LibraryGroupName.refusal("Äpfel", among: ["äpfel"]) == nil)
        #expect(LibraryGroupName.refusal(String(repeating: "𝄞", count: 100), among: []) == nil)
        // Composed beside decomposed: canonically equivalent, and two names to the server.
        #expect(LibraryGroupName.refusal("Caf\u{E9}", among: ["Cafe\u{301}"]) == nil)
        // 102 scalars in 51 characters.
        #expect(
            LibraryGroupName.refusal(String(repeating: "e\u{301}", count: 51), among: [])
                == "a group name is at most 100 characters"
        )
    }

    @Test func namesThatDifferOnlyInNormalizationMakeDifferentItems() {
        func item(_ name: String) -> LibraryArrangementItem {
            .group(LibraryArrangementGroup(id: 7, name: name, libraries: [11]))
        }
        #expect(item("Caf\u{E9}") != item("Cafe\u{301}"))
        #expect(item("Caf\u{E9}") == item("Caf\u{E9}"))
    }

    @Test func aNameIsTrimmedAsTheServerTrimsIt() {
        let trimmed = LibraryGroupName.trimmed("\u{85}\u{3000} \u{FEFF}Manga\u{FEFF} \u{3000}\u{85}")
        #expect(Array(trimmed.unicodeScalars) == Array("\u{FEFF}Manga\u{FEFF}".unicodeScalars))
    }
}
