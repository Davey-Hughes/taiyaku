import CoreModels
import Foundation
import GRDB
import Testing
@testable import Storage

@Suite(.timeLimit(.minutes(1)))
struct ProgressStoreEdgeTests {
    private let database: DatabaseManager
    private let store: ProgressStore

    init() throws {
        database = try DatabaseManager.inMemory()
        store = ProgressStore(database: database)
    }

    private func saveTurn(_ metadata: PendingProgressSaveMetadata?) throws {
        let progress = ReadingProgress(
            volumeID: "v", editionKey: "en", pageIndex: 3, totalPages: 10, isCompleted: false, updatedAt: Date(timeIntervalSince1970: 1)
        )
        try store.saveProgress(progress, needsSync: true, metadata: metadata)
    }

    private func addKnownSave(_ id: String) throws -> PendingProgressSaveMetadata? {
        try store.addKnownSaveToPendingTurn(volumeID: "v", editionKey: "en", knownEditionKey: "ja", knownSaveID: id)
        return try store.fetchStoredProgress(volumeID: "v", editionKey: "en")?.metadata
    }

    /// The sync gives such a turn its metadata, and tells it by having none.
    @Test func aTurnFromBeforeCheckedSavesStaysAsItIs() throws {
        try saveTurn(nil)
        #expect(try #require(try addKnownSave("s1")).isPreUpgrade)
    }

    @Test func aTurnWhoseKnownSavesCannotBeReadStartsThemAnew() throws {
        try saveTurn(PendingProgressSaveMetadata(saveID: "own", turnKnew: ["ja": ["s0"]]))
        #expect(try addKnownSave("s1")?.turnKnew == ["ja": ["s0", "s1"]])
        try database.dbQueue.write { try $0.execute(sql: "UPDATE reading_progress SET knewJSON = x'00'") }
        #expect(try addKnownSave("s2")?.turnKnew == ["ja": ["s2"]])
    }

    /// The limit within one edition. The server counts the saves of all editions together.
    @Test func aTurnNamesOnlyTheNewestOfManySavesInAnEdition() throws {
        let ids = (0..<PositionSaveCheck.maxKnewIDs).map { "s\($0)" }
        try saveTurn(PendingProgressSaveMetadata(saveID: "own", turnKnew: ["ja": ids]))
        #expect(try addKnownSave("new")?.turnKnew == ["ja": ids.dropFirst() + ["new"]])
    }

    @Test func aClearThatIsSeenAgainIsAsNewAsTheRefreshThatSawIt() throws {
        func sequence() throws -> Int64 {
            try #require(try store.fetchKnownClearSequences(forSourceID: "s")["v"])
        }
        try store.recordCatalogClears([("v", "c1")], sourceID: "s")
        let first = try sequence()
        try store.recordCatalogClears([("v", "c1")], sourceID: "s", seqFloors: ["v": first + 10])
        #expect(try sequence() == first + 10)

        // A refresh that began before that says nothing new.
        try store.recordCatalogClears([("v", "c0")], sourceID: "s", seqFloors: ["v": first])
        #expect(try sequence() == first + 10)
        #expect(try store.fetchKnownClear(volumeID: "v") == "c1")
    }
}
