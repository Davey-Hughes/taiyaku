import Foundation
import GRDB
import Testing
@testable import CoreModels
@testable import Storage

@Suite("LocalImportDeletionStorageTests")
struct LocalImportDeletionStorageTests {
    @Test func testDeleteStandaloneVolumeRemovesSeriesAndNonCascadingRows() throws {
        let localLibrary = URL(fileURLWithPath: "/tmp/taiyaku-test-local-library", isDirectory: true)
        let files = AppFileDirectories(
            downloads: URL(fileURLWithPath: "/tmp/taiyaku-test-downloads", isDirectory: true),
            localLibrary: localLibrary
        )
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db, files: files)

        let localID = "local"
        try catalog.upsertSources([Source(id: localID, kind: .local, name: "On Device")])

        let uuid1 = "11111111-1111-1111-1111-111111111111"
        let uuid2 = "22222222-2222-2222-2222-222222222222"
        let archive1 = localLibrary.appendingPathComponent("\(localID)/\(uuid1)/default.cbz")
        let cover1 = localLibrary.appendingPathComponent("\(localID)/\(uuid1)/cover.img")
        let archive2 = localLibrary.appendingPathComponent("\(localID)/\(uuid2)/default.cbz")
        let cover2 = localLibrary.appendingPathComponent("\(localID)/\(uuid2)/cover.img")

        let series1 = Series(
            id: "\(localID):standalone:1",
            sourceID: localID,
            title: "Book 1",
            coverURL: cover1,
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            itemKind: .book,
            editionCount: 1,
            standaloneVolumeID: "\(localID):vol:1"
        )
        let vol1 = Volume(
            id: "\(localID):vol:1",
            sourceID: localID,
            seriesID: series1.id,
            title: "Book 1",
            volumeNumber: 1,
            coverURL: cover1,
            mediaKind: .comic
        )
        let edition1 = Edition(
            id: "\(vol1.id):default",
            key: "default",
            label: "Default",
            pageCount: 20,
            isDefault: true,
            mediaKind: .comic,
            volumeID: vol1.id,
            remoteURL: archive1
        )

        let series2 = Series(
            id: "\(localID):standalone:2",
            sourceID: localID,
            title: "Book 2",
            coverURL: cover2,
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_100),
            itemKind: .book,
            editionCount: 1,
            standaloneVolumeID: "\(localID):vol:2"
        )
        let vol2 = Volume(
            id: "\(localID):vol:2",
            sourceID: localID,
            seriesID: series2.id,
            title: "Book 2",
            volumeNumber: 1,
            coverURL: cover2,
            mediaKind: .comic
        )
        let edition2 = Edition(
            id: "\(vol2.id):default",
            key: "default",
            label: "Default",
            pageCount: 30,
            isDefault: true,
            mediaKind: .comic,
            volumeID: vol2.id,
            remoteURL: archive2
        )

        try catalog.upsertCatalog(
            sourceID: localID,
            series: [series1, series2],
            volumes: [vol1, vol2],
            editions: [edition1, edition2]
        )

        try Self.seedVolumeDependentRows(sourceID: localID, volumeID: vol1.id, in: db)
        try Self.seedVolumeDependentRows(sourceID: localID, volumeID: vol2.id, in: db)

        let result = try catalog.deleteLocalVolumes(sourceID: localID, volumeIDs: [vol1.id])

        #expect(result.deletedVolumeIDs == [vol1.id])
        #expect(result.deletedSeriesIDs == [series1.id])
        #expect(result.demotedSeriesIDs.isEmpty)
        #expect(result.remainingSourceVolumeCount == 1)
        #expect(Set(result.removedFileURLs) == Set([archive1, cover1]))

        #expect(try catalog.fetchVolume(id: vol1.id) == nil)
        #expect(try catalog.fetchSeries(sourceID: localID).map(\.id) == [series2.id])
        #expect(try catalog.fetchVolume(id: vol2.id) != nil)
        #expect(try catalog.fetchEditions(volumeID: vol1.id).isEmpty)
        #expect(try catalog.fetchEditions(volumeID: vol2.id).count == 1)

        for table in Self.nonCascadingVolumeTables {
            let vol1Count = try Self.rowCount(in: table, volumeID: vol1.id, db: db)
            let vol2Count = try Self.rowCount(in: table, volumeID: vol2.id, db: db)
            #expect(vol1Count == 0, "Expected \(table) to have 0 rows for deleted volume")
            #expect(vol2Count == 1, "Expected \(table) to keep 1 row for surviving volume")
        }
    }

    @Test func testDeleteFromTwoVolumeSeriesDemotesSurvivorToBookAndResetsVolumeNumber() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)

        let localID = "local"
        try catalog.upsertSources([Source(id: localID, kind: .local, name: "On Device")])

        let fixedUpdatedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let cover1 = URL(string: "https://example.invalid/cover-1.jpg")!
        let cover2 = URL(string: "https://example.invalid/cover-2.jpg")!

        let series = Series(
            id: "\(localID):series:duo",
            sourceID: localID,
            title: "Duo Series",
            coverURL: cover1,
            volumeCount: 2,
            unreadCount: 1,
            updatedAt: fixedUpdatedAt,
            itemKind: .series,
            editionCount: 2,
            standaloneVolumeID: nil
        )
        let vol1 = Volume(
            id: "\(localID):vol:duo-1",
            sourceID: localID,
            seriesID: series.id,
            title: "Vol 1",
            volumeNumber: 1,
            coverURL: cover1,
            mediaKind: .comic
        )
        let vol2 = Volume(
            id: "\(localID):vol:duo-2",
            sourceID: localID,
            seriesID: series.id,
            title: "Vol 2",
            volumeNumber: 2,
            coverURL: cover2,
            mediaKind: .comic
        )

        try catalog.upsertCatalog(sourceID: localID, series: [series], volumes: [vol1, vol2])
        try progressStore.saveProgress(
            ReadingProgress(
                volumeID: vol2.id,
                editionKey: "default",
                pageIndex: 19,
                totalPages: 20,
                isCompleted: true,
                updatedAt: fixedUpdatedAt
            )
        )

        let result = try catalog.deleteLocalVolumes(sourceID: localID, volumeIDs: [vol1.id])

        #expect(result.deletedVolumeIDs == [vol1.id])
        #expect(result.deletedSeriesIDs.isEmpty)
        #expect(result.demotedSeriesIDs == [series.id])
        #expect(result.remainingSourceVolumeCount == 1)

        let fetchedSeries = try #require(try catalog.fetchSeries(sourceID: localID).first)
        #expect(fetchedSeries.itemKind == .book)
        #expect(fetchedSeries.volumeCount == 1)
        #expect(fetchedSeries.editionCount == 1)
        #expect(fetchedSeries.unreadCount == 0)
        #expect(fetchedSeries.standaloneVolumeID == vol2.id)
        #expect(fetchedSeries.coverURL == cover2)
        #expect(fetchedSeries.updatedAt == fixedUpdatedAt)

        let fetchedVol2 = try #require(try catalog.fetchVolume(id: vol2.id))
        #expect(fetchedVol2.volumeNumber == 1)
    }

    @Test func testDeleteCoverHolderFromThreeVolumeSeriesFallsBackToNextCoveredVolume() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)

        let localID = "local"
        try catalog.upsertSources([Source(id: localID, kind: .local, name: "On Device")])

        let fixedUpdatedAt = Date(timeIntervalSince1970: 1_700_000_500)
        let cover1 = URL(string: "https://example.invalid/trio-1.jpg")!
        let cover3 = URL(string: "https://example.invalid/trio-3.jpg")!

        let series = Series(
            id: "\(localID):series:trio",
            sourceID: localID,
            title: "Trio Series",
            coverURL: cover1,
            volumeCount: 3,
            unreadCount: 3,
            updatedAt: fixedUpdatedAt,
            itemKind: .series,
            editionCount: 3,
            standaloneVolumeID: nil
        )
        let vol1 = Volume(
            id: "\(localID):vol:trio-1",
            sourceID: localID,
            seriesID: series.id,
            title: "Vol 1",
            volumeNumber: 1,
            coverURL: cover1,
            mediaKind: .comic
        )
        let vol2 = Volume(
            id: "\(localID):vol:trio-2",
            sourceID: localID,
            seriesID: series.id,
            title: "Vol 2",
            volumeNumber: 2,
            coverURL: nil,
            mediaKind: .comic
        )
        let vol3 = Volume(
            id: "\(localID):vol:trio-3",
            sourceID: localID,
            seriesID: series.id,
            title: "Vol 3",
            volumeNumber: 3,
            coverURL: cover3,
            mediaKind: .comic
        )

        try catalog.upsertCatalog(sourceID: localID, series: [series], volumes: [vol1, vol2, vol3])

        let result = try catalog.deleteLocalVolumes(sourceID: localID, volumeIDs: [vol1.id])

        #expect(result.deletedVolumeIDs == [vol1.id])
        #expect(result.deletedSeriesIDs.isEmpty)
        #expect(result.demotedSeriesIDs.isEmpty)
        #expect(result.remainingSourceVolumeCount == 2)

        let fetchedSeries = try #require(try catalog.fetchSeries(sourceID: localID).first)
        #expect(fetchedSeries.itemKind == .series)
        #expect(fetchedSeries.volumeCount == 2)
        #expect(fetchedSeries.unreadCount == 2)
        #expect(fetchedSeries.standaloneVolumeID == nil)
        #expect(fetchedSeries.coverURL == cover3)
        #expect(fetchedSeries.updatedAt == fixedUpdatedAt)

        let remaining = try catalog.fetchVolumes(seriesID: series.id)
        #expect(remaining.map(\.id) == [vol2.id, vol3.id])
        #expect(remaining.map(\.volumeNumber) == [2, 3])
    }

    @Test func testDeleteLocalVolumesIgnoresNonLocalSource() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)

        let taiyaku = Source(
            id: "tyk-1",
            kind: .taiyaku,
            name: "Home Server",
            baseURL: URL(string: "https://taiyaku.example")
        )
        try catalog.upsertSources([taiyaku])

        let series = Series(
            id: "tyk-1:series:1",
            sourceID: taiyaku.id,
            title: "Remote Series",
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let vol = Volume(
            id: "tyk-1:vol:1",
            sourceID: taiyaku.id,
            seriesID: series.id,
            title: "Remote Vol 1",
            volumeNumber: 1,
            mediaKind: .comic
        )
        try catalog.upsertCatalog(sourceID: taiyaku.id, series: [series], volumes: [vol])

        let result = try catalog.deleteLocalVolumes(sourceID: taiyaku.id, volumeIDs: [vol.id])

        #expect(result.deletedVolumeIDs.isEmpty)
        #expect(result.deletedSeriesIDs.isEmpty)
        #expect(result.demotedSeriesIDs.isEmpty)
        #expect(result.removedFileURLs.isEmpty)
        #expect(result.remainingSourceVolumeCount == 0)
        #expect(try catalog.fetchVolume(id: vol.id) != nil)
    }

    @Test func testDirectionStoreRemoveTargetsDeletesOnlyRequestedLocalTargets() throws {
        let db = try DatabaseManager.inMemory()
        let store = DirectionStore(database: db)
        let scope = DirectionScope.local(sourceID: "local-1")

        try store.edit(.localSource, direction: .rtl, scope: scope)
        try store.edit(.localSeries("a"), direction: .ltr, scope: scope)
        try store.edit(.localSeries("b"), direction: .rtl, scope: scope)
        try store.edit(.localTitle("t1"), direction: .ltr, scope: scope)

        try store.removeTargets([.localSeries("a"), .localTitle("t1")], in: scope)

        let remaining = try store.choices(in: scope)
        #expect(remaining == [
            .localSource: .rtl,
            .localSeries("b"): .rtl,
        ])
    }

    @Test func testDirectionStoreRemoveTargetsIgnoresRemoteScope() throws {
        let db = try DatabaseManager.inMemory()
        let store = DirectionStore(database: db)
        let remoteScope = DirectionScope.remote(
            sourceID: "tyk-1",
            serverURL: "https://taiyaku.example",
            userID: 7
        )

        try store.replaceClean(
            DirectionSnapshot(
                userID: 7,
                entries: [DirectionEntry(target: .series(42), direction: .ltr, revision: 1)]
            ),
            in: remoteScope
        )
        try store.edit(.series(42), direction: .rtl, scope: remoteScope)

        try store.removeTargets([.series(42)], in: remoteScope)

        #expect(try store.choices(in: remoteScope) == [.series(42): .rtl])
        #expect(try store.hasPendingWrites(in: remoteScope))
    }

    // MARK: - Helpers

    private static let nonCascadingVolumeTables = [
        "reading_progress",
        "regroup_breakpoints",
        "landscape_pages",
        "position_known_saves",
        "position_known_clears",
        "pending_position_offers",
        "taiyaku_edition_layouts",
        "pending_library_marks",
        "taiyaku_work_details",
        "companion_editions",
        "taiyaku_book_cache",
        "downloads",
    ]

    private static func seedVolumeDependentRows(
        sourceID: String,
        volumeID: String,
        in database: DatabaseManager
    ) throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: """
                INSERT INTO reading_progress (volumeID, editionKey, pageIndex, totalPages, isCompleted, updatedAt)
                VALUES (?, 'default', 5, 20, 0, 100)
                """,
                arguments: [volumeID]
            )
            try db.execute(
                sql: """
                INSERT INTO regroup_breakpoints (volumeID, editionKey, breakpointsJSON, updatedAt)
                VALUES (?, 'default', '[]', 100)
                """,
                arguments: [volumeID]
            )
            try db.execute(
                sql: """
                INSERT INTO landscape_pages (volumeID, editionKey, pagesJSON, updatedAt)
                VALUES (?, 'default', '[]', 100)
                """,
                arguments: [volumeID]
            )
            try db.execute(
                sql: """
                INSERT INTO position_known_saves (volumeID, sourceID, editionKey, saveID, isConfirmed, isOwn, seq)
                VALUES (?, ?, 'default', 'save-1', 1, 1, 1)
                """,
                arguments: [volumeID, sourceID]
            )
            try db.execute(
                sql: """
                INSERT INTO position_known_clears (volumeID, sourceID, clearID, seq)
                VALUES (?, ?, 'clear-1', 1)
                """,
                arguments: [volumeID, sourceID]
            )
            try db.execute(
                sql: """
                INSERT INTO pending_position_offers (
                    volumeID, sourceID, refusedEditionKey, offeredEditionKey, offeredSaveID,
                    offeredPositionJSON, answerJSON, seqFloor
                )
                VALUES (?, ?, 'default', 'alt', 'save-2', X'7B7D', X'7B7D', 1)
                """,
                arguments: [volumeID, sourceID]
            )
            try db.execute(
                sql: """
                INSERT INTO taiyaku_edition_layouts (volumeID, sourceID, editionKey, layoutJSON)
                VALUES (?, ?, 'default', X'7B7D')
                """,
                arguments: [volumeID, sourceID]
            )
            try db.execute(
                sql: """
                INSERT INTO pending_library_marks (volumeID, sourceID, remoteWorkID, action, updatedAt)
                VALUES (?, ?, 1, 'read', 100)
                """,
                arguments: [volumeID, sourceID]
            )
            try db.execute(
                sql: """
                INSERT INTO taiyaku_work_details (volumeID, sourceID, detailJSON, updatedAt)
                VALUES (?, ?, '{}', 100)
                """,
                arguments: [volumeID, sourceID]
            )
            try db.execute(
                sql: """
                INSERT INTO companion_editions (volumeID, sourceID, companionEditionKey, updatedAt)
                VALUES (?, ?, 'alt', 100)
                """,
                arguments: [volumeID, sourceID]
            )
            try db.execute(
                sql: """
                INSERT INTO taiyaku_book_cache (
                    volumeID, sourceID, workSlug, isPinned, pinnedEditionsJSON, streamedBytes, updatedAt, lastAccessedAt
                )
                VALUES (?, ?, 'slug', 0, '[]', 0, 100, 100)
                """,
                arguments: [volumeID, sourceID]
            )
            try db.execute(
                sql: """
                INSERT INTO downloads (sourceID, volumeID, editionKey, stateKind, bytesReceived, byteSize, updatedAt)
                VALUES (?, ?, 'default', 'completed', 0, 0, 100)
                """,
                arguments: [sourceID, volumeID]
            )
        }
    }

    private static func rowCount(
        in table: String,
        volumeID: String,
        db database: DatabaseManager
    ) throws -> Int {
        try database.dbQueue.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM \(table) WHERE volumeID = ?",
                arguments: [volumeID]
            ) ?? 0
        }
    }
}
