import CoreModels
import Foundation
import GRDB
import Testing
@testable import Storage

@Suite(.timeLimit(.minutes(1)))
struct DirectionStoreEdgeTests {
    private let database: DatabaseManager
    private let store: DirectionStore
    private let server = DirectionScope.remote(sourceID: "s", serverURL: "https://server.example", userID: 7)
    private let local = DirectionScope.local(sourceID: "l")

    init() throws {
        database = try DatabaseManager.inMemory()
        store = DirectionStore(database: database)
    }

    @Test func aChoiceForASeriesThatNoServerCanHaveIsRefused() throws {
        #expect(throws: DirectionStoreError.invalidTarget(.series(0))) {
            try store.edit(.series(0), direction: .rtl, scope: server)
        }
        #expect(try !store.hasPendingWrites(in: server))
    }

    @Test func aListWithATargetThatCannotBeReplacesNothing() throws {
        try store.replaceClean(
            DirectionSnapshot(userID: 7, entries: [DirectionEntry(target: .series(1), direction: .rtl, revision: 1)]), in: server
        )
        let broken = DirectionSnapshot(userID: 7, entries: [
            DirectionEntry(target: .series(1), direction: .ltr, revision: 2),
            DirectionEntry(target: .library(0), direction: .ltr, revision: 3),
        ])
        #expect(throws: DirectionStoreError.invalidTarget(.library(0))) { try store.replaceClean(broken, in: server) }
        #expect(try store.choices(in: server) == [.series(1): .rtl])
    }

    @Test func theListOfAServerDoesNotReplaceTheChoicesForLocalBooks() throws {
        try store.edit(.localTitle("dogs"), direction: .rtl, scope: local)
        #expect(throws: DirectionStoreError.invalidScopeForSnapshot) {
            try store.replaceClean(DirectionSnapshot(userID: 7, entries: []), in: local)
        }
        #expect(try store.choices(in: local) == [.localTitle("dogs"): .rtl])
    }

    /// The app shows this text when a choice cannot be stored.
    @Test(arguments: [
        (.series(-42), .rtl, "-42"), (.localSeries("dogs"), .rtl, "dogs"), (.library(42), nil, "42"),
    ] as [(DirectionTarget, ReadingDirection?, String)])
    func aRefusalSaysWhatWasRefused(target: DirectionTarget, direction: ReadingDirection?, name: String) throws {
        let error = try #require(throws: DirectionStoreError.self) {
            try store.edit(target, direction: direction, scope: server, seed: direction == nil)
        }
        #expect(error.localizedDescription.contains(name))
    }

    @Test func onlyTheWriteThatTheServerRefusedIsDiscarded() throws {
        try store.edit(.series(1), direction: .rtl, scope: server)
        let write = try #require(try store.freezeNext(in: server))
        let other = DirectionWrite(
            target: write.target, direction: write.direction, seed: write.seed, writer: write.writer, sequence: write.sequence + 1
        )
        try store.discardFrozen(other, in: server)
        #expect(try store.frozenWrite(in: server) == write)

        try store.discardFrozen(write, in: server)
        #expect(try store.frozenWrite(in: server) == nil)
        // The answer to a request that was sent twice comes twice.
        try store.discardFrozen(write, in: server)
        #expect(try store.choices(in: server) == [:])
    }

    @Test func aChoiceOnItsWayToTheServerIsStillPending() throws {
        try store.edit(.series(1), direction: .rtl, scope: server)
        let write = try #require(try store.freezeNext(in: server))
        #expect(try store.hasPendingWrites(in: server))
        try store.acknowledge(write, in: server)
        #expect(try !store.hasPendingWrites(in: server))
    }

    @Test(arguments: [
        ("targetKey", "series 1"), ("targetKey", "[]"), ("targetKey", #"["library","x"]"#), ("targetKey", #"["series","x"]"#),
        ("targetKey", #"["shelf","1"]"#), ("targetKey", #"["series"]"#), ("direction", "up"),
    ])
    func aStoredChoiceThatCannotBeReadIsAnErrorThatShowsIt(column: String, value: String) throws {
        try store.edit(.localTitle("dogs"), direction: .rtl, scope: local)
        try database.dbQueue.write { try $0.execute(sql: "UPDATE direction_clean_choices SET \(column) = ?", arguments: [value]) }
        #expect { try store.choices(in: local) } throws: { error in
            guard case DirectionStoreError.corruptedRecord(let detail) = error else { return false }
            return detail.contains(value)
        }
    }

    @Test func aDownloadWhoseNoteCannotBeReadHidesNoOther() throws {
        let downloads = DownloadStore(database: database)
        for (volume, series) in [("a", 1), ("b", 2), ("c", 3)] {
            try downloads.enqueue(
                sourceID: "s", volumeID: volume, editionKey: "default",
                directionContext: DirectionContext(target: .series(series), libraries: [.library(series)])
            )
        }
        try database.dbQueue.write { try $0.execute(sql: "UPDATE downloads SET directionContext = x'00' WHERE volumeID = 'b'") }
        let targets = try database.dbQueue.read { try $0.directionTargetsOfDownloadsWithoutVolume(sourceID: "s") }
        #expect(targets == [.series(1), .library(1), .series(3), .library(3)])
    }
}
