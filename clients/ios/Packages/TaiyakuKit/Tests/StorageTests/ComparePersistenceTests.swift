import Foundation
import GRDB
import Testing
@testable import CoreModels
@testable import Storage

@Suite("ComparePersistenceTests")
struct ComparePersistenceTests {
    @Test func testWorkDetailJSONRoundTripsAndOverwritesOnUpsert() throws {
        let db = try DatabaseManager.inMemory()
        let progress = ProgressStore(database: db)

        let volumeID = "tyk-1:work:yotsuba-01"
        let sourceID = "tyk-1"

        #expect(try progress.fetchWorkDetailJSON(volumeID: volumeID) == nil)

        let initialJSON = Data(#"{"slug":"yotsuba-01","alignment":{"anchors":[[0,0],[12,14]]}}"#.utf8)
        try progress.saveWorkDetailJSON(initialJSON, volumeID: volumeID, sourceID: sourceID)
        #expect(try progress.fetchWorkDetailJSON(volumeID: volumeID) == initialJSON)

        let updatedJSON = Data(#"{"slug":"yotsuba-01","alignment":{"anchors":[[0,0],[12,15],[20,23]]}}"#.utf8)
        try progress.saveWorkDetailJSON(updatedJSON, volumeID: volumeID, sourceID: sourceID)
        #expect(try progress.fetchWorkDetailJSON(volumeID: volumeID) == updatedJSON)
    }

    @Test func testCompanionEditionKeySaveOverwriteFetchAndClear() throws {
        let db = try DatabaseManager.inMemory()
        let layouts = ReaderLayoutStore(database: db)

        let volumeID = "tyk-1:work:yotsuba-01"
        let otherVolumeID = "tyk-1:work:yotsuba-02"
        let sourceID = "tyk-1"

        #expect(try layouts.fetchCompanionEditionKey(volumeID: volumeID) == nil)

        try layouts.saveCompanionEditionKey("en", volumeID: volumeID, sourceID: sourceID)
        try layouts.saveCompanionEditionKey("fr", volumeID: otherVolumeID, sourceID: sourceID)
        #expect(try layouts.fetchCompanionEditionKey(volumeID: volumeID) == "en")
        #expect(try layouts.fetchCompanionEditionKey(volumeID: otherVolumeID) == "fr")

        try layouts.saveCompanionEditionKey("ja-kanzenban", volumeID: volumeID, sourceID: sourceID)
        #expect(try layouts.fetchCompanionEditionKey(volumeID: volumeID) == "ja-kanzenban")

        try layouts.clearCompanionEditionKey(volumeID: volumeID)
        #expect(try layouts.fetchCompanionEditionKey(volumeID: volumeID) == nil)
        #expect(try layouts.fetchCompanionEditionKey(volumeID: otherVolumeID) == "fr")

        try layouts.saveBreakpoints([3, 7], volumeID: otherVolumeID, editionKey: "raw")
        try layouts.saveLandscapePages([5], volumeID: otherVolumeID, editionKey: "raw")
        try layouts.clearAllLayoutState(volumeID: otherVolumeID)
        #expect(try layouts.fetchCompanionEditionKey(volumeID: otherVolumeID) == nil)
        #expect(try layouts.fetchAllBreakpoints(volumeID: otherVolumeID).isEmpty)
        #expect(try layouts.fetchAllLandscapePages(volumeID: otherVolumeID).isEmpty)
    }

    @Test func testClearCheckedSaveStateForVolumeLeavesWorkDetailIntact() throws {
        let db = try DatabaseManager.inMemory()
        let progress = ProgressStore(database: db)
        let layouts = ReaderLayoutStore(database: db)

        let volumeID = "tyk-1:work:vol-1"
        let sourceID = "tyk-1"
        let detailJSON = Data(#"{"slug":"vol-1","editions":[{"key":"raw"},{"key":"en"}]}"#.utf8)

        try progress.saveWorkDetailJSON(detailJSON, volumeID: volumeID, sourceID: sourceID)
        try layouts.saveCompanionEditionKey("en", volumeID: volumeID, sourceID: sourceID)
        try progress.recordServerPositionKnown(
            volumeID: volumeID,
            sourceID: sourceID,
            editionKey: "raw",
            saveID: "srv-1",
            seqFloor: 0
        )
        try progress.savePendingOffer(
            PendingPositionOffer(
                volumeID: volumeID,
                sourceID: sourceID,
                refusedEditionKey: "raw",
                offeredPosition: ReadingProgress(volumeID: volumeID, editionKey: "raw", pageIndex: 4, totalPages: 20),
                offeredSaveID: "offer-1",
                answerPositions: [PositionSaveAnswerEntry(edition: "raw", saveID: "offer-1")]
            )
        )

        try progress.clearCheckedSaveState(forVolumeID: volumeID)

        #expect(try progress.buildTurnKnew(volumeID: volumeID).isEmpty)
        #expect(try progress.fetchPendingOffers(volumeID: volumeID).isEmpty)
        #expect(try progress.fetchWorkDetailJSON(volumeID: volumeID) == detailJSON)
        #expect(try layouts.fetchCompanionEditionKey(volumeID: volumeID) == "en")
    }

    @Test func testClearCheckedSaveStateForSourceAndDeleteSourceCleanCompareTablesWithoutWildcardLeak() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progress = ProgressStore(database: db)
        let layouts = ReaderLayoutStore(database: db)
        let downloads = DownloadStore(database: db)

        let srcA = Source(id: "src_a", kind: .taiyaku, name: "A", baseURL: URL(string: "https://a.example")!)
        let srcXA = Source(id: "srcXa", kind: .taiyaku, name: "XA", baseURL: URL(string: "https://xa.example")!)
        try catalog.upsertSources([srcA, srcXA])

        let seriesA = Series(id: "src_a:series:1", sourceID: srcA.id, title: "Series A")
        let liveA = Volume(id: "src_a:work:live", sourceID: srcA.id, seriesID: seriesA.id, title: "Live A", remoteWorkID: 1)
        let seriesXA = Series(id: "srcXa:series:1", sourceID: srcXA.id, title: "Series XA")
        let liveXA = Volume(id: "srcXa:work:live", sourceID: srcXA.id, seriesID: seriesXA.id, title: "Live XA", remoteWorkID: 2)
        try catalog.upsertCatalog(sourceID: srcA.id, series: [seriesA], volumes: [liveA])
        try catalog.upsertCatalog(sourceID: srcXA.id, series: [seriesXA], volumes: [liveXA])

        let srcAVolumes = [
            "src_a:work:live",
            "src_a:work:pruned",
            "src_a:vol:pruned",
            "legacy-download-a",
        ]
        let srcXAVolumes = [
            "srcXa:work:live",
            "srcXa:work:pruned",
            "srcXa:vol:pruned",
            "legacy-download-xa",
        ]

        try downloads.enqueue(
            sourceID: srcA.id,
            volumeID: "legacy-download-a",
            editionKey: "raw",
            remoteURL: URL(string: "https://a.example/file.cbz")
        )
        try downloads.enqueue(
            sourceID: srcXA.id,
            volumeID: "legacy-download-xa",
            editionKey: "raw",
            remoteURL: URL(string: "https://xa.example/file.cbz")
        )

        func seedCompareState(sourceID: String, volumeIDs: [String]) throws {
            for volID in volumeIDs {
                let json = Data(#"{"volumeID":"\#(volID)","sourceID":"\#(sourceID)"}"#.utf8)
                try progress.saveWorkDetailJSON(json, volumeID: volID, sourceID: sourceID)
                try layouts.saveCompanionEditionKey("en", volumeID: volID, sourceID: sourceID)
            }
        }

        try seedCompareState(sourceID: srcA.id, volumeIDs: srcAVolumes)
        try seedCompareState(sourceID: srcXA.id, volumeIDs: srcXAVolumes)

        try progress.clearCheckedSaveState(forSourceID: srcA.id, resetPendingKnewToEmpty: true)

        for volID in srcAVolumes {
            #expect(try progress.fetchWorkDetailJSON(volumeID: volID) == nil)
            #expect(try layouts.fetchCompanionEditionKey(volumeID: volID) == nil)
        }
        for volID in srcXAVolumes {
            let expected = Data(#"{"volumeID":"\#(volID)","sourceID":"\#(srcXA.id)"}"#.utf8)
            #expect(try progress.fetchWorkDetailJSON(volumeID: volID) == expected)
            #expect(try layouts.fetchCompanionEditionKey(volumeID: volID) == "en")
        }

        // Re-seed src_a rows and verify deleteSource(id:) deletes them while leaving srcXa intact.
        try seedCompareState(sourceID: srcA.id, volumeIDs: srcAVolumes)

        try catalog.deleteSource(id: srcA.id)

        for volID in srcAVolumes {
            #expect(try progress.fetchWorkDetailJSON(volumeID: volID) == nil)
            #expect(try layouts.fetchCompanionEditionKey(volumeID: volID) == nil)
        }
        for volID in srcXAVolumes {
            let expected = Data(#"{"volumeID":"\#(volID)","sourceID":"\#(srcXA.id)"}"#.utf8)
            #expect(try progress.fetchWorkDetailJSON(volumeID: volID) == expected)
            #expect(try layouts.fetchCompanionEditionKey(volumeID: volID) == "en")
        }
    }

    @Test func testV14MigrationAppliesCleanlyToPreV14Database() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v14-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("pre-v14.sqlite")

        do {
            let db = try DatabaseManager.onDisk(url: dbURL)
            try db.dbQueue.write { db in
                try db.execute(sql: "DROP TABLE IF EXISTS taiyaku_work_details")
                try db.execute(sql: "DROP TABLE IF EXISTS companion_editions")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v14_sidecar_alignments_and_companion'")
            }
        }

        let migrated = try DatabaseManager.onDisk(url: dbURL)
        let progress = ProgressStore(database: migrated)
        let layouts = ReaderLayoutStore(database: migrated)

        let payload = Data(#"{"migrated":true}"#.utf8)
        try progress.saveWorkDetailJSON(payload, volumeID: "tyk-1:work:migrated", sourceID: "tyk-1")
        try layouts.saveCompanionEditionKey("en", volumeID: "tyk-1:work:migrated", sourceID: "tyk-1")

        #expect(try progress.fetchWorkDetailJSON(volumeID: "tyk-1:work:migrated") == payload)
        #expect(try layouts.fetchCompanionEditionKey(volumeID: "tyk-1:work:migrated") == "en")
    }
}
