import CoreModels
import Foundation
import GRDB
import Testing
@testable import Storage

@Suite(.timeLimit(.minutes(1)))
struct DownloadStoreEdgeTests {
    @Test func aDownloadInAStateThatThisVersionDoesNotKnowCanBeStartedAgain() throws {
        let database = try DatabaseManager.inMemory()
        let store = DownloadStore(database: database)
        func state() throws -> DownloadState? {
            try store.fetchDownload(sourceID: "s", volumeID: "v", editionKey: "default")?.state
        }
        try store.enqueue(sourceID: "s", volumeID: "v", editionKey: "default")
        #expect(try state() == .queued)
        try database.dbQueue.write { try $0.execute(sql: "UPDATE downloads SET stateKind = 'verifying'") }
        #expect(try state() == .remote)
        try store.enqueue(sourceID: "s", volumeID: "v", editionKey: "default")
        #expect(try state() == .queued)
    }
}
