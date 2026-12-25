import Foundation
import Testing
@testable import AppUI
import CoreModels

/// The library ids, names and stored arrangement are those of docs/contracts/library-arrangement.json.
private let volumes = 11
private let raw = 12
private let literature = 13
private let comics = 15
private let poetry = 16

private func group(_ id: Int?, _ name: String, _ libraries: [Int]) -> LibraryArrangementItem {
    .group(LibraryArrangementGroup(id: id, name: name, libraries: libraries))
}

private func library(_ id: Int) -> LibraryArrangementItem {
    .library(id)
}

private let manga = group(7, "Manga", [volumes, raw])
private let ebooks = group(8, "Ebooks", [literature, poetry])

/// Rows: Manga 0, Volumes 1, Raw 2, its end 3, comics 4, Ebooks 5, Literature 6, Poetry 7, its end 8.
private let stored = LibraryArrangementDraft(items: [manga, library(comics), ebooks])

/// Rows: Manga 0, Volumes 1, Raw 2, its end 3, comics 4, Later 5, its end 6.
private let withEmptyGroup = LibraryArrangementDraft(items: [manga, library(comics), group(9, "Later", [])])

/// The key of the group `draft` calls `name`.
private func key(_ name: String, in draft: LibraryArrangementDraft) throws -> Int {
    let keys = draft.rows.compactMap { row -> Int? in
        guard case .group(let key, _, let groupName) = row, groupName == name else { return nil }
        return key
    }
    return try #require(keys.first)
}

private func items(
    moving from: Int,
    to: Int,
    in draft: LibraryArrangementDraft = stored
) -> [LibraryArrangementItem]? {
    draft.moving(from: from, to: to)?.items
}

@Suite("Library arrangement draft")
struct LibraryArrangementDraftTests {
    @Test func theRowsListEachGroupItsLibrariesAndItsEnd() throws {
        let mangaKey = try key("Manga", in: stored)
        let ebooksKey = try key("Ebooks", in: stored)
        #expect(mangaKey != ebooksKey)
        #expect(stored.rows == [
            .group(key: mangaKey, id: 7, name: "Manga"),
            .library(id: volumes, groupKey: mangaKey),
            .library(id: raw, groupKey: mangaKey),
            .groupEnd(key: mangaKey),
            .library(id: comics, groupKey: nil),
            .group(key: ebooksKey, id: 8, name: "Ebooks"),
            .library(id: literature, groupKey: ebooksKey),
            .library(id: poetry, groupKey: ebooksKey),
            .groupEnd(key: ebooksKey),
        ])
        #expect(stored.items == [manga, library(comics), ebooks])
    }

    /// Two rows of one library would be one to the list, which stops the app over them.
    @Test func aLibraryNamedTwiceKeepsItsFirstPlace() {
        let twice = LibraryArrangementDraft(items: [
            group(7, "Manga", [volumes, raw, volumes]), library(raw), library(comics),
            group(8, "Ebooks", [comics, poetry]), library(comics),
        ])
        #expect(twice.items == [manga, library(comics), group(8, "Ebooks", [poetry])])
    }

    @Test func aDropAboveAGroupsEndIsInIt() {
        #expect(items(moving: 4, to: 3) == [group(7, "Manga", [volumes, raw, comics]), ebooks])
        // Below a group's row is its first place.
        #expect(items(moving: 4, to: 1) == [group(7, "Manga", [comics, volumes, raw]), ebooks])
    }

    @Test func aDropBelowAGroupsEndIsAtTheTopLevel() {
        #expect(items(moving: 2, to: 3) == [
            group(7, "Manga", [volumes]), library(raw), library(comics), ebooks,
        ])
        #expect(items(moving: 1, to: 8) == [
            group(7, "Manga", [raw]), library(comics), ebooks, library(volumes),
        ])
    }

    @Test func aLibraryDropsIntoAnEmptyGroup() {
        #expect(items(moving: 4, to: 5, in: withEmptyGroup) == [manga, group(9, "Later", [comics])])
        let first = LibraryArrangementDraft(items: [group(9, "Later", []), library(comics), library(poetry)])
        #expect(items(moving: 3, to: 1, in: first) == [group(9, "Later", [poetry]), library(comics)])
    }

    /// The room under an empty group's row is its end, which makes way for a drag from above by moving up.
    @Test func aDropFromAboveOnAnEmptyGroupsEndIsInTheGroup() {
        #expect(items(moving: 4, to: 6, in: withEmptyGroup) == [manga, group(9, "Later", [comics])])
        // The end of a group with libraries is the line that a drop below it is out of.
        #expect(items(moving: 1, to: 3) == [group(7, "Manga", [raw]), library(volumes), library(comics), ebooks])
        // From below, the row under the empty group made way, and not its end.
        let first = LibraryArrangementDraft(items: [group(9, "Later", []), library(comics), library(poetry)])
        #expect(items(moving: 3, to: 2, in: first) == [group(9, "Later", []), library(poetry), library(comics)])
        // Groups do not nest.
        #expect(items(moving: 0, to: 6, in: withEmptyGroup) == [library(comics), group(9, "Later", []), manga])
    }

    @Test func aGroupMovesWithItsLibraries() {
        #expect(items(moving: 0, to: 4) == [library(comics), manga, ebooks])
        #expect(items(moving: 0, to: 8) == [library(comics), ebooks, manga])
        #expect(items(moving: 5, to: 0) == [ebooks, manga, library(comics)])
    }

    @Test func aGroupNeverLandsInsideAGroup() {
        // Among another group's rows, or above its end, it lands after that group.
        for destination in 5...7 {
            #expect(items(moving: 0, to: destination) == [library(comics), ebooks, manga], "to \(destination)")
        }
        let three = LibraryArrangementDraft(items: [manga, library(comics), ebooks, group(9, "Later", [])])
        for destination in 1...3 {
            #expect(
                items(moving: 9, to: destination, in: three)
                    == [manga, group(9, "Later", []), library(comics), ebooks],
                "to \(destination)"
            )
        }
    }

    /// The gap of a held group is where it would be dropped, and not between the rows of another.
    @Test func aHeldGroupsGapIsWhereItLands() {
        #expect((0...8).map { stored.landing(ofGroupAt: 0, to: $0) } == [0, 0, 0, 0, 4, 8, 8, 8, 8])
        #expect((0...8).map { stored.landing(ofGroupAt: 5, to: $0) } == [0, 4, 4, 4, 4, 5, 5, 5, 5])
        #expect((0...6).map { withEmptyGroup.landing(ofGroupAt: 0, to: $0) } == [0, 0, 0, 0, 4, 6, 6])
        for (draft, groups) in [(stored, [0, 5]), (withEmptyGroup, [0, 5])] {
            for group in groups {
                for place in draft.rows.indices {
                    let landing = draft.landing(ofGroupAt: group, to: place)
                    #expect(
                        draft.moving(from: group, to: landing) == draft.moving(from: group, to: place),
                        "\(group) to \(place)"
                    )
                }
            }
        }
    }

    @Test func aDropInPlaceChangesNothing() {
        for row in stored.rows.indices {
            #expect(stored.moving(from: row, to: row) == nil, "row \(row)")
        }
        // A group among its own rows, or back above what follows it.
        for destination in 0...3 {
            #expect(stored.moving(from: 0, to: destination) == nil, "Manga to \(destination)")
        }
    }

    @Test func aGroupsEndNeverMoves() {
        for end in [3, 8] {
            for destination in stored.rows.indices {
                #expect(stored.moving(from: end, to: destination) == nil, "row \(end) to \(destination)")
            }
        }
    }

    @Test func everyMoveKeepsEveryLibraryOnce() {
        for source in stored.rows.indices {
            for destination in stored.rows.indices {
                guard let moved = stored.moving(from: source, to: destination) else { continue }
                var libraries: [Int] = []
                var groups: [String] = []
                for item in moved.items {
                    switch item {
                    case .library(let id):
                        libraries.append(id)
                    case .group(let group):
                        libraries += group.libraries
                        groups.append(group.name)
                    }
                }
                #expect(
                    libraries.sorted() == [volumes, raw, literature, comics, poetry],
                    "\(source) to \(destination)"
                )
                #expect(groups.sorted() == ["Ebooks", "Manga"], "\(source) to \(destination)")
                #expect(moved != stored, "\(source) to \(destination)")
            }
        }
    }

    @Test func aRowKeepsItsIDThroughMovesAndRenames() throws {
        let before = Set(stored.rows.map(\.id))
        #expect(before.count == stored.rows.count)
        let ebooksKey = try key("Ebooks", in: stored)
        let moved = try #require(stored.moving(from: 5, to: 0))
        let renamed = try #require(moved.renamingGroup(ebooksKey, to: "Books"))
        let regrouped = try #require(renamed.moving(library: comics, toGroup: ebooksKey))
        #expect(Set(regrouped.rows.map(\.id)) == before)
    }

    @Test func theMenuMovesALibraryToAGroupsEndOrOutBelowIt() throws {
        let mangaKey = try key("Manga", in: stored)
        let ebooksKey = try key("Ebooks", in: stored)
        #expect(stored.moving(library: volumes, toGroup: ebooksKey)?.items == [
            group(7, "Manga", [raw]), library(comics), group(8, "Ebooks", [literature, poetry, volumes]),
        ])
        #expect(stored.moving(library: volumes, toGroup: mangaKey)?.items == [
            group(7, "Manga", [raw, volumes]), library(comics), ebooks,
        ])
        #expect(stored.moving(library: volumes, toGroup: nil)?.items == [
            group(7, "Manga", [raw]), library(volumes), library(comics), ebooks,
        ])
        #expect(stored.moving(library: raw, toGroup: mangaKey) == nil)
        #expect(stored.moving(library: comics, toGroup: nil) == nil)
        #expect(stored.moving(library: comics, toGroup: -1) == nil)
        #expect(stored.moving(library: 99, toGroup: mangaKey) == nil)
    }

    @Test func aLibraryStepsThroughEveryPlace() {
        let rest = library(comics)
        let places: [[LibraryArrangementItem]] = [
            [group(7, "Manga", [raw, volumes]), rest, ebooks],
            [group(7, "Manga", [raw]), library(volumes), rest, ebooks],
            [group(7, "Manga", [raw]), rest, library(volumes), ebooks],
            [group(7, "Manga", [raw]), rest, group(8, "Ebooks", [volumes, literature, poetry])],
            [group(7, "Manga", [raw]), rest, group(8, "Ebooks", [literature, volumes, poetry])],
            [group(7, "Manga", [raw]), rest, group(8, "Ebooks", [literature, poetry, volumes])],
            [group(7, "Manga", [raw]), rest, ebooks, library(volumes)],
        ]
        var draft = stored
        for (number, expected) in places.enumerated() {
            guard let next = draft.stepping(.library(volumes), by: 1) else {
                Issue.record("step \(number) went nowhere")
                return
            }
            #expect(next.items == expected, "step \(number)")
            draft = next
        }
        #expect(draft.stepping(.library(volumes), by: 1) == nil)
        for number in places.indices.reversed() {
            guard let previous = draft.stepping(.library(volumes), by: -1) else {
                Issue.record("step back \(number) went nowhere")
                return
            }
            draft = previous
            #expect(draft.items == (number == 0 ? stored.items : places[number - 1]), "step back \(number)")
        }
        // Out of the group's first place is above the group.
        #expect(draft.stepping(.library(volumes), by: -1)?.items == [
            library(volumes), group(7, "Manga", [raw]), library(comics), ebooks,
        ])
    }

    @Test func aLibraryStepsIntoAnEmptyGroup() {
        #expect(withEmptyGroup.stepping(.library(comics), by: 1)?.items == [manga, group(9, "Later", [comics])])
    }

    @Test func aDragOutsideTheListChangesNothing() {
        #expect(stored.moving(from: 9, to: 0) == nil)
        #expect(stored.moving(from: -1, to: 0) == nil)
        #expect(stored.moving(from: 1, to: -1) == nil)
        #expect(stored.moving(from: 1, to: 9) == nil)
    }

    @Test func aGroupStepsOverWholeItems() throws {
        let mangaRow = LibraryArrangementDraft.Row.ID.group(try key("Manga", in: stored))
        let once = try #require(stored.stepping(mangaRow, by: 1))
        #expect(once.items == [library(comics), manga, ebooks])
        let twice = try #require(once.stepping(mangaRow, by: 1))
        #expect(twice.items == [library(comics), ebooks, manga])
        #expect(twice.stepping(mangaRow, by: 1) == nil)
        #expect(stored.stepping(mangaRow, by: -1) == nil)
        let mangaEnd = LibraryArrangementDraft.Row.ID.groupEnd(try key("Manga", in: stored))
        #expect(stored.stepping(mangaEnd, by: 1) == nil)
    }

    @Test func aGroupIsNotAmongTheOthers() throws {
        #expect(stored.groups(besides: try key("Manga", in: stored)).map(\.name) == ["Ebooks"])
        #expect(stored.groups(besides: nil).map(\.name) == ["Manga", "Ebooks"])
    }

    @Test func aGroupIsEmptyOnlyWithoutLibraries() throws {
        let later = try key("Later", in: withEmptyGroup)
        #expect(withEmptyGroup.isEmptyGroup(later))
        #expect(!withEmptyGroup.isEmptyGroup(try key("Manga", in: withEmptyGroup)))
        #expect(!withEmptyGroup.isEmptyGroup(-1))
        #expect(withEmptyGroup.moving(library: comics, toGroup: later)?.isEmptyGroup(later) == false)
    }

    @Test func deletingAGroupLeavesItsLibrariesInPlace() throws {
        let mangaKey = try key("Manga", in: stored)
        #expect(stored.deletingGroup(mangaKey).items == [
            library(volumes), library(raw), library(comics), ebooks,
        ])
        let laterKey = try key("Later", in: withEmptyGroup)
        #expect(withEmptyGroup.deletingGroup(laterKey).items == [manga, library(comics)])
    }

    @Test func aNewGroupGoesAtTheEndWithoutAnID() throws {
        let added = stored.addingGroup(named: "Later")
        #expect(added.items == [manga, library(comics), ebooks, group(nil, "Later", [])])
        let twice = added.addingGroup(named: "Poems")
        let keys = try ["Manga", "Ebooks", "Later", "Poems"].map { try key($0, in: twice) }
        #expect(Set(keys).count == 4)
    }

    @Test func aRenameChangesTheOneGroup() throws {
        let ebooksKey = try key("Ebooks", in: stored)
        #expect(stored.renamingGroup(ebooksKey, to: "Books")?.items == [
            manga, library(comics), group(8, "Books", [literature, poetry]),
        ])
        #expect(stored.renamingGroup(ebooksKey, to: "Ebooks") == nil)
        #expect(stored.renamingGroup(-1, to: "Books") == nil)
    }

    @Test func aRenameToTheSameNameInOtherScalarsIsAChange() throws {
        // The server compares scalars, so these are two names to it.
        let draft = LibraryArrangementDraft(items: [group(7, "\u{C4}pfel", [])])
        let group = try key("\u{C4}pfel", in: draft)
        let renamed = try #require(draft.renamingGroup(group, to: "A\u{308}pfel"))
        guard case .group(let kept) = renamed.items.first else {
            Issue.record("no group")
            return
        }
        #expect(kept.name.unicodeScalars.count == 6)
        #expect(renamed != draft)
        #expect(renamed.rows != draft.rows)
        #expect(renamed.items != draft.items)
    }

    @Test func aNameIsTrimmedAsTheServerTrimsIt() throws {
        // U+FEFF is no White_Space, so it stays.
        #expect(stored.addingGroup(named: "\u{3000}Later\u{85} ").items.last == group(nil, "Later", []))
        #expect(stored.addingGroup(named: "\u{FEFF}Later").items.last == group(nil, "\u{FEFF}Later", []))
        let ebooksKey = try key("Ebooks", in: stored)
        #expect(stored.renamingGroup(ebooksKey, to: " Books\n")?.items.last == group(8, "Books", [literature, poetry]))
        #expect(stored.renamingGroup(ebooksKey, to: "Ebooks ") == nil)
    }

    @Test func newItemsKeepTheRowsOfTheGroupsThatStay() throws {
        let added = stored.addingGroup(named: "Later")
        let items = [group(9, "Theirs", [comics]), ebooks, group(7, "Comics", [raw])]
        let replaced = added.replacing(with: items)
        #expect(replaced.items == items)
        #expect(try key("Ebooks", in: replaced) == key("Ebooks", in: stored))
        #expect(try key("Comics", in: replaced) == key("Manga", in: stored))
        // Another device's group is not taken for one this draft held.
        let theirs = try key("Theirs", in: replaced)
        #expect(!added.rows.map(\.id).contains(.group(theirs)))
        // Nor is the next one made here.
        let keys = try ["Theirs", "Ebooks", "Comics", "Poems"].map {
            try key($0, in: replaced.addingGroup(named: "Poems"))
        }
        #expect(Set(keys).count == 4)
    }

    @Test func anEditOfRowsWithoutTheirNewIDsTakesThem() throws {
        let drawn = stored.addingGroup(named: "Later")
        let answer = [manga, library(comics), ebooks, group(9, "Later", [])]
        let adopted = drawn.adoptingIDs(from: answer, sent: drawn)
        let later = try key("Later", in: drawn)
        let edited = try #require(drawn.moving(library: comics, toGroup: later)).addingGroup(named: "Poems")
        #expect(edited.adoptingIDs(of: adopted).items == [
            manga, ebooks, group(9, "Later", [comics]), group(nil, "Poems", []),
        ])
    }

    @Test func newGroupsTakeTheIDsOfTheAnswerThoughEditedSinceTheSave() throws {
        let sent = stored.addingGroup(named: "Later").addingGroup(named: "Poems")
        let answer = [manga, library(comics), ebooks, group(9, "Later", []), group(10, "Poems", [])]
        #expect(sent.adoptingIDs(from: answer, sent: sent).items == answer)

        let later = try key("Later", in: sent)
        let poems = try key("Poems", in: sent)
        // Since the save: Later renamed, Poems dragged to the top, and one more group added.
        let renamed = try #require(sent.renamingGroup(later, to: "Soon"))
        let dragged = try #require(renamed.stepping(.group(poems), by: -4))
        let edited = dragged.addingGroup(named: "Extra")
        let adopted = edited.adoptingIDs(from: answer, sent: sent)
        #expect(adopted.items == [
            group(10, "Poems", []), manga, library(comics), ebooks,
            group(9, "Soon", []), group(nil, "Extra", []),
        ])
        #expect(adopted.rows.map(\.id) == edited.rows.map(\.id))

        // The deleted group's id is not handed to the one after it.
        #expect(sent.deletingGroup(later).adoptingIDs(from: answer, sent: sent).items == [
            manga, library(comics), ebooks, group(10, "Poems", []),
        ])
    }

    @Test func aNewGroupSentAheadOfStoredOnesTakesTheNewID() throws {
        let added = stored.addingGroup(named: "Later")
        let later = try key("Later", in: added)
        let sent = try #require(added.stepping(.group(later), by: -3))
        let answer = [group(9, "Later", []), manga, library(comics), ebooks]
        #expect(sent.items.first == group(nil, "Later", []))
        #expect(sent.adoptingIDs(from: answer, sent: sent).items == answer)
    }
}
