import Foundation
import GRDB
import SQLite3
import Testing
@testable import CoreModels
@testable import Storage

@Suite("PositionSaveStorageTests")
struct PositionSaveStorageTests {
    @Test func testV10MigrationPreservesPreUpgradeProgressRows() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v10-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("v9.sqlite")

        let locator = BookLocator(chapterIndex: 3, chapterProgress: 0.42, bookProgress: 0.375)
        let locatorHex = try JSONEncoder().encode(locator).map { String(format: "%02x", $0) }.joined()

        do {
            var handle: OpaquePointer?
            #expect(sqlite3_open(dbURL.path, &handle) == SQLITE_OK)
            let dbPtr = try #require(handle)
            defer { sqlite3_close(dbPtr) }

            let setupSQL = """
            PRAGMA foreign_keys = ON;
            CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
            INSERT INTO grdb_migrations (identifier) VALUES ('v1_initial');
            INSERT INTO grdb_migrations (identifier) VALUES ('v2_edition_stream_metadata');
            INSERT INTO grdb_migrations (identifier) VALUES ('v3_regroup_breakpoints');
            INSERT INTO grdb_migrations (identifier) VALUES ('v4_reading_progress_book_locator');
            INSERT INTO grdb_migrations (identifier) VALUES ('v5_taiyaku_libraries_and_item_metadata');
            INSERT INTO grdb_migrations (identifier) VALUES ('v6_catalog_author');
            INSERT INTO grdb_migrations (identifier) VALUES ('v7_library_volume_author');
            INSERT INTO grdb_migrations (identifier) VALUES ('v8_download_direction_context');
            INSERT INTO grdb_migrations (identifier) VALUES ('v9_reading_direction_store');

            CREATE TABLE sources (id TEXT NOT NULL PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, baseURL TEXT, authRef TEXT);
            CREATE TABLE series (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, title TEXT NOT NULL, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, unreadCount INTEGER NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, itemKind TEXT NOT NULL DEFAULT 'series', editionCount INTEGER NOT NULL DEFAULT 1, standaloneVolumeID TEXT, author TEXT);
            CREATE TABLE volumes (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, title TEXT NOT NULL, volumeNumber DOUBLE, coverURL TEXT, mediaKind TEXT NOT NULL, author TEXT);
            CREATE TABLE editions (id TEXT NOT NULL PRIMARY KEY, volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE, editionKey TEXT NOT NULL, label TEXT NOT NULL, pageCount INTEGER NOT NULL, isDefault BOOLEAN NOT NULL, mediaKind TEXT NOT NULL, remoteURL TEXT, streamMetadata BLOB);
            CREATE TABLE reading_progress (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, pageIndex INTEGER NOT NULL, totalPages INTEGER NOT NULL, isCompleted BOOLEAN NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, needsSync BOOLEAN NOT NULL DEFAULT 0, bookLocator BLOB, PRIMARY KEY (volumeID, editionKey));
            CREATE TABLE downloads (sourceID TEXT NOT NULL, volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, remoteURL TEXT, stateKind TEXT NOT NULL, bytesReceived INTEGER NOT NULL DEFAULT 0, totalBytes INTEGER, localPath TEXT, byteSize INTEGER NOT NULL DEFAULT 0, errorReason TEXT, updatedAt DOUBLE NOT NULL, directionContext BLOB, PRIMARY KEY (sourceID, volumeID, editionKey));
            CREATE TABLE regroup_breakpoints (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, breakpointsJSON TEXT NOT NULL, updatedAt DOUBLE NOT NULL, PRIMARY KEY (volumeID, editionKey));
            CREATE TABLE taiyaku_libraries (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, remoteID INTEGER NOT NULL, name TEXT NOT NULL, scanned BOOLEAN NOT NULL DEFAULT 0, sortOrder INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE taiyaku_library_series (libraryID TEXT NOT NULL REFERENCES taiyaku_libraries(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, editionCount INTEGER NOT NULL DEFAULT 1, unreadCount INTEGER NOT NULL DEFAULT 0, sortOrder INTEGER NOT NULL DEFAULT 0, author TEXT, PRIMARY KEY (libraryID, seriesID));
            CREATE TABLE taiyaku_library_volumes (libraryID TEXT NOT NULL REFERENCES taiyaku_libraries(id) ON DELETE CASCADE, volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, author TEXT, hasAuthorProjection BOOLEAN NOT NULL DEFAULT 0, PRIMARY KEY (libraryID, volumeID));
            CREATE TABLE direction_clean_choices (scopeKey TEXT NOT NULL, sourceID TEXT NOT NULL, targetKey TEXT NOT NULL, direction TEXT, revision INTEGER, PRIMARY KEY (scopeKey, targetKey));
            CREATE TABLE direction_writers (scopeKey TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL, writer TEXT NOT NULL, lastSequence INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE direction_frozen_writes (scopeKey TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL, targetKey TEXT NOT NULL, direction TEXT, seed BOOLEAN NOT NULL, writer TEXT NOT NULL, sequence INTEGER NOT NULL, payloadJSON BLOB NOT NULL);
            CREATE TABLE direction_pending_edits (scopeKey TEXT NOT NULL, sourceID TEXT NOT NULL, targetKey TEXT NOT NULL, direction TEXT, seed BOOLEAN NOT NULL DEFAULT 0, orderSeq INTEGER NOT NULL, PRIMARY KEY (scopeKey, targetKey));

            INSERT INTO reading_progress VALUES ('tyk-1:work:vol-1', 'en', 74, 200, 0, 1700000000, 1, X'\(locatorHex)');
            """
            #expect(sqlite3_exec(dbPtr, setupSQL, nil, nil, nil) == SQLITE_OK)
        }

        let db = try DatabaseManager.onDisk(url: dbURL)
        let store = ProgressStore(database: db)

        let stored = try #require(try store.fetchStoredProgress(volumeID: "tyk-1:work:vol-1", editionKey: "en"))
        #expect(stored.progress.pageIndex == 74)
        #expect(stored.progress.totalPages == 200)
        #expect(stored.progress.isCompleted == false)
        #expect(stored.progress.bookLocator == locator)
        #expect(stored.needsSync == true)
        #expect(stored.metadata.isPreUpgrade == true)
        #expect(stored.metadata.saveID == nil)
        #expect(stored.metadata.turnKnew == nil)
        #expect(stored.metadata.mayHaveArrived == false)
        #expect(stored.metadata.anchor == nil)
        #expect(stored.metadata.saveSeq == 0)

        let unsynced = try store.fetchUnsyncedStoredProgress()
        #expect(unsynced == [stored])
    }

    @Test func testSaveAndFetchCheckedTurnMetadataAndAnchor() throws {
        let db = try DatabaseManager.inMemory()
        let store = ProgressStore(database: db)

        let progress = ReadingProgress(
            volumeID: "tyk-1:work:vol-1",
            editionKey: "raw",
            pageIndex: 12,
            totalPages: 40,
            isCompleted: false,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let anchor = MemberPageAnchor(sha256: "ch2-sha", nth: 1, page: 4, half: "right")
        let initialMeta = PendingProgressSaveMetadata(
            saveID: "p1",
            turnKnew: [:],
            mayHaveArrived: false,
            anchor: anchor,
            saveSeq: 3
        )
        try store.saveProgress(progress, needsSync: true, metadata: initialMeta)

        let fetched = try #require(
            try store.fetchUnsyncedStoredProgress(volumeID: progress.volumeID, editionKey: progress.editionKey)
        )
        #expect(fetched.needsSync == true)
        #expect(fetched.metadata.isPreUpgrade == false)
        #expect(fetched.metadata.saveID == "p1")
        #expect(fetched.metadata.turnKnew == [:])
        #expect(fetched.metadata.mayHaveArrived == false)
        #expect(fetched.metadata.anchor == anchor)
        #expect(fetched.metadata.saveSeq == 3)

        // Mismatched saveID must not flip mayHaveArrived.
        try store.markMayHaveArrived(volumeID: progress.volumeID, editionKey: progress.editionKey, saveID: "wrong-id")
        #expect(try store.fetchStoredProgress(volumeID: progress.volumeID, editionKey: progress.editionKey)?.metadata.mayHaveArrived == false)

        // Matching saveID flips mayHaveArrived.
        try store.markMayHaveArrived(volumeID: progress.volumeID, editionKey: progress.editionKey, saveID: "p1")
        #expect(try store.fetchStoredProgress(volumeID: progress.volumeID, editionKey: progress.editionKey)?.metadata.mayHaveArrived == true)

        // updatePendingTurnMetadata rejects mismatched expectedSaveID.
        let rejected = try store.updatePendingTurnMetadata(
            volumeID: progress.volumeID,
            editionKey: progress.editionKey,
            expectedSaveID: "stale-id",
            newSaveID: "p2",
            newKnew: ["raw": ["w1"]],
            newSeq: 4,
            mayHaveArrived: false
        )
        #expect(rejected == false)

        // Matching expectedSaveID updates saveID, knew, saveSeq, and mayHaveArrived.
        let updated = try store.updatePendingTurnMetadata(
            volumeID: progress.volumeID,
            editionKey: progress.editionKey,
            expectedSaveID: "p1",
            newSaveID: "p2",
            newKnew: ["raw": ["w1"]],
            newSeq: 4,
            mayHaveArrived: false
        )
        #expect(updated == true)

        let afterUpdate = try #require(
            try store.fetchStoredProgress(volumeID: progress.volumeID, editionKey: progress.editionKey)
        )
        #expect(afterUpdate.metadata.saveID == "p2")
        #expect(afterUpdate.metadata.turnKnew == ["raw": ["w1"]])
        #expect(afterUpdate.metadata.saveSeq == 4)
        #expect(afterUpdate.metadata.mayHaveArrived == false)
        #expect(afterUpdate.metadata.anchor == anchor)

        try store.deleteProgress(volumeID: progress.volumeID, editionKey: progress.editionKey)
        #expect(try store.fetchStoredProgress(volumeID: progress.volumeID, editionKey: progress.editionKey) == nil)

        // Saving without metadata leaves saveID and turnKnew nil (pre-upgrade / non-checked path).
        try store.saveProgress(progress, needsSync: true)
        let plain = try #require(try store.fetchStoredProgress(volumeID: progress.volumeID, editionKey: progress.editionKey))
        #expect(plain.metadata.saveID == nil)
        #expect(plain.metadata.turnKnew == nil)
        #expect(plain.metadata.isPreUpgrade == true)
    }

    @Test func testKnownSavesLifecycleAnd64Cap() throws {
        let db = try DatabaseManager.inMemory()
        let store = ProgressStore(database: db)
        let volumeID = "tyk-1:work:vol-1"
        let sourceID = "tyk-1"

        // Seed 60 confirmed editions.
        for index in 0..<60 {
            let edition = String(format: "ed-%02d", index)
            try store.recordServerPositionKnown(
                volumeID: volumeID,
                sourceID: sourceID,
                editionKey: edition,
                saveID: "c-\(index)",
                seqFloor: 0
            )
        }

        // Send 10 unconfirmed own saves on ed-00 -> cap 64 keeps 60 confirmed + 4 newest unconfirmed.
        var sentSeqs: [Int64] = []
        for idx in 1...10 {
            let seq = try store.nextSaveSequence(volumeID: volumeID)
            sentSeqs.append(seq)
            try store.recordOwnSaveSent(
                volumeID: volumeID,
                sourceID: sourceID,
                editionKey: "ed-00",
                saveID: "u-\(idx)",
                seq: seq
            )
        }
        #expect(sentSeqs == Array(Int64(1)...Int64(10)))

        let knew = try store.buildTurnKnew(volumeID: volumeID)
        let totalCount = knew.values.reduce(0) { $0 + $1.count }
        #expect(totalCount == PositionSaveCheck.maxKnewIDs)
        #expect(knew["ed-00"] == ["c-0", "u-7", "u-8", "u-9", "u-10"])

        let knewExcluding = try store.buildTurnKnew(volumeID: volumeID, excluding: "u-10")
        #expect(knewExcluding["ed-00"] == ["c-0", "u-6", "u-7", "u-8", "u-9"])

        // Confirm u-8 (seq 8): replaces ed-00 confirmed id and drops u-1..u-8,
        // while keeping later in-flight u-9 (seq 9) and u-10 (seq 10).
        try store.recordOwnSaveConfirmed(
            volumeID: volumeID,
            sourceID: sourceID,
            editionKey: "ed-00",
            saveID: "u-8",
            seq: 8
        )
        let knewAfterConfirm = try store.buildTurnKnew(volumeID: volumeID)
        #expect(knewAfterConfirm["ed-00"] == ["u-8", "u-9", "u-10"])

        // Also send an own save on another edition ed-01 at seq 11.
        let seq11 = try store.nextSaveSequence(volumeID: volumeID)
        #expect(seq11 == 11)
        try store.recordOwnSaveSent(
            volumeID: volumeID,
            sourceID: sourceID,
            editionKey: "ed-01",
            saveID: "other-11",
            seq: seq11
        )

        // fetchRefusalContext for seq 9 (u-9) sees later own saves u-10 and other-11 across editions,
        // unconfirmedOwn excluding u-9, and isNewest == false.
        let ctx9 = try store.fetchRefusalContext(volumeID: volumeID, saveSeq: 9, excludingSaveID: "u-9")
        #expect(Set(ctx9.laterOwn) == Set(["u-10", "other-11"]))
        #expect(ctx9.unconfirmedOwn["ed-00"] == ["u-10"])
        #expect(ctx9.unconfirmedOwn["ed-01"] == ["other-11"])
        #expect(ctx9.isNewest == false)

        // fetchRefusalContext for seq 11 (other-11) has no laterOwn and isNewest == true.
        let ctx11 = try store.fetchRefusalContext(volumeID: volumeID, saveSeq: 11, excludingSaveID: "other-11")
        #expect(ctx11.laterOwn.isEmpty)
        #expect(ctx11.unconfirmedOwn["ed-00"] == ["u-9", "u-10"])
        #expect(ctx11.unconfirmedOwn["ed-01"] == nil)
        #expect(ctx11.isNewest == true)

        // withdrawUnconfirmedOwnSave drops u-9 without touching confirmed u-8.
        try store.withdrawUnconfirmedOwnSave(volumeID: volumeID, editionKey: "ed-00", saveID: "u-9")
        #expect(try store.buildTurnKnew(volumeID: volumeID)["ed-00"] == ["u-8", "u-10"])

        // dropKnownEditions removes ed-00 completely without touching ed-01.
        try store.dropKnownEditions(volumeID: volumeID, editions: ["ed-00"])
        let knewAfterDrop = try store.buildTurnKnew(volumeID: volumeID)
        #expect(knewAfterDrop["ed-00"] == nil)
        #expect(knewAfterDrop["ed-01"] == ["c-1", "other-11"])
    }

    @Test func testPendingOffersPersistAcrossReopen() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-pending-offer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("offers.sqlite")

        let offered = ReadingProgress(
            volumeID: "tyk-1:work:book-1",
            editionKey: "en",
            pageIndex: 199,
            totalPages: 200,
            isCompleted: true,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_123),
            bookLocator: BookLocator(chapterIndex: 12, chapterProgress: 1.0, bookProgress: 1.0)
        )
        let offer = PendingPositionOffer(
            volumeID: "tyk-1:work:book-1",
            sourceID: "tyk-1",
            refusedEditionKey: "raw",
            offeredPosition: offered,
            offeredSaveID: "w2",
            answerPositions: [
                PositionSaveAnswerEntry(edition: "en", saveID: "w2"),
                PositionSaveAnswerEntry(edition: "raw", saveID: "w1"),
            ],
            seqFloor: 42
        )

        do {
            let db = try DatabaseManager.onDisk(url: dbURL)
            let store = ProgressStore(database: db)
            try store.savePendingOffer(offer)
        }

        do {
            let reopened = try DatabaseManager.onDisk(url: dbURL)
            let store = ProgressStore(database: reopened)
            let fetched = try store.fetchPendingOffers(volumeID: offer.volumeID)
            #expect(fetched == [offer])

            try store.clearPendingOffer(volumeID: offer.volumeID, refusedEditionKey: "raw")
            #expect(try store.fetchPendingOffers(volumeID: offer.volumeID).isEmpty)
        }
    }

    @Test func testEditionLayoutsPersistAndCleanUpWithSource() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-layouts-cleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("layouts.sqlite")

        let layoutA = PersistedEditionLayout(
            isRTL: true,
            members: [
                PersistedEditionMember(sha256: "ch1", pages: 10),
                PersistedEditionMember(sha256: "ch2", pages: 12),
            ],
            spreads: [3, 14],
            isBook: false
        )
        let layoutB = PersistedEditionLayout(
            isRTL: false,
            members: [PersistedEditionMember(sha256: "epub-sha", pages: 200)],
            spreads: [],
            isBook: true
        )

        do {
            let db = try DatabaseManager.onDisk(url: dbURL)
            let catalog = CatalogStore(database: db)
            let progress = ProgressStore(database: db)

            try catalog.upsertSources([
                Source(id: "src-a", kind: .taiyaku, name: "A", baseURL: URL(string: "https://a.example")!),
                Source(id: "src-b", kind: .taiyaku, name: "B", baseURL: URL(string: "https://b.example")!),
            ])

            try progress.saveEditionLayouts(["raw": layoutA], volumeID: "src-a:work:v1", sourceID: "src-a")
            try progress.saveEditionLayouts(["en": layoutB], volumeID: "src-b:work:v1", sourceID: "src-b")

            try progress.recordServerPositionKnown(
                volumeID: "src-a:work:v1",
                sourceID: "src-a",
                editionKey: "raw",
                saveID: "sa-1",
                seqFloor: 0
            )
            try progress.recordServerPositionKnown(
                volumeID: "src-b:work:v1",
                sourceID: "src-b",
                editionKey: "en",
                saveID: "sb-1",
                seqFloor: 0
            )

            try progress.savePendingOffer(
                PendingPositionOffer(
                    volumeID: "src-a:work:v1",
                    sourceID: "src-a",
                    refusedEditionKey: "raw",
                    offeredPosition: ReadingProgress(volumeID: "src-a:work:v1", editionKey: "raw", pageIndex: 8, totalPages: 22),
                    offeredSaveID: "sa-2",
                    answerPositions: [PositionSaveAnswerEntry(edition: "raw", saveID: "sa-2")]
                )
            )
            try progress.savePendingOffer(
                PendingPositionOffer(
                    volumeID: "src-b:work:v1",
                    sourceID: "src-b",
                    refusedEditionKey: "en",
                    offeredPosition: ReadingProgress(volumeID: "src-b:work:v1", editionKey: "en", pageIndex: 10, totalPages: 200),
                    offeredSaveID: "sb-2",
                    answerPositions: [PositionSaveAnswerEntry(edition: "en", saveID: "sb-2")]
                )
            )
        }

        do {
            let reopened = try DatabaseManager.onDisk(url: dbURL)
            let catalog = CatalogStore(database: reopened)
            let progress = ProgressStore(database: reopened)

            #expect(try progress.fetchEditionLayout(volumeID: "src-a:work:v1", editionKey: "raw") == layoutA)
            #expect(try progress.fetchEditionLayout(volumeID: "src-b:work:v1", editionKey: "en") == layoutB)

            // Even with zero rows in `volumes`, deleting `src-a` wipes all checked-save tables for `src-a`
            // while leaving `src-b` completely intact.
            try reopened.dbQueue.write { db in
                try db.execute(sql: "DELETE FROM volumes")
            }
            try catalog.deleteSource(id: "src-a")

            #expect(try progress.fetchEditionLayout(volumeID: "src-a:work:v1", editionKey: "raw") == nil)
            #expect(try progress.buildTurnKnew(volumeID: "src-a:work:v1").isEmpty)
            #expect(try progress.fetchPendingOffers(volumeID: "src-a:work:v1").isEmpty)

            #expect(try progress.fetchEditionLayout(volumeID: "src-b:work:v1", editionKey: "en") == layoutB)
            #expect(try progress.buildTurnKnew(volumeID: "src-b:work:v1") == ["en": ["sb-1"]])
            #expect(try progress.fetchPendingOffers(volumeID: "src-b:work:v1").count == 1)
        }
    }

    @Test func testClearCheckedSaveStateResetsPendingKnewWithoutDroppingPendingRow() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progress = ProgressStore(database: db)

        let sourceA = Source(id: "src-a", kind: .taiyaku, name: "A", baseURL: URL(string: "https://a.example")!)
        let sourceB = Source(id: "src-b", kind: .taiyaku, name: "B", baseURL: URL(string: "https://b.example")!)
        try catalog.upsertSources([sourceA, sourceB])

        let seriesA = Series(id: "src-a:series:1", sourceID: "src-a", title: "Series A")
        let volA = Volume(id: "src-a:work:vol-1", sourceID: "src-a", seriesID: seriesA.id, title: "Vol 1")
        let seriesB = Series(id: "src-b:series:1", sourceID: "src-b", title: "Series B")
        let volB = Volume(id: "src-b:work:vol-1", sourceID: "src-b", seriesID: seriesB.id, title: "Vol 1")
        try catalog.upsertCatalog(sourceID: "src-a", series: [seriesA], volumes: [volA])
        try catalog.upsertCatalog(sourceID: "src-b", series: [seriesB], volumes: [volB])

        try progress.recordServerPositionKnown(volumeID: volA.id, sourceID: "src-a", editionKey: "raw", saveID: "old-a", seqFloor: 0)
        try progress.recordServerPositionKnown(volumeID: volB.id, sourceID: "src-b", editionKey: "raw", saveID: "old-b", seqFloor: 0)
        try progress.saveEditionLayouts(
            ["raw": PersistedEditionLayout(isRTL: true, members: [PersistedEditionMember(sha256: "a", pages: 10)])],
            volumeID: volA.id,
            sourceID: "src-a"
        )
        try progress.savePendingOffer(
            PendingPositionOffer(
                volumeID: volA.id,
                sourceID: "src-a",
                refusedEditionKey: "raw",
                offeredPosition: ReadingProgress(volumeID: volA.id, editionKey: "raw", pageIndex: 5, totalPages: 10),
                offeredSaveID: "old-offer",
                answerPositions: [PositionSaveAnswerEntry(edition: "raw", saveID: "old-offer")]
            )
        )

        let pendingA = ReadingProgress(
            volumeID: volA.id,
            editionKey: "raw",
            pageIndex: 7,
            totalPages: 10,
            isCompleted: true,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try progress.saveProgress(
            pendingA,
            needsSync: true,
            metadata: PendingProgressSaveMetadata(
                saveID: "orig-save-a",
                turnKnew: ["raw": ["old-a"]],
                mayHaveArrived: true,
                anchor: MemberPageAnchor(sha256: "a", nth: 0, page: 7),
                saveSeq: 5
            )
        )
        let pendingB = ReadingProgress(
            volumeID: volB.id,
            editionKey: "raw",
            pageIndex: 4,
            totalPages: 10,
            isCompleted: false,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try progress.saveProgress(
            pendingB,
            needsSync: true,
            metadata: PendingProgressSaveMetadata(
                saveID: "orig-save-b",
                turnKnew: ["raw": ["old-b"]],
                mayHaveArrived: true,
                anchor: nil,
                saveSeq: 2
            )
        )

        try progress.clearCheckedSaveState(forSourceID: "src-a", resetPendingKnewToEmpty: true)

        // Known saves, pending offers, and edition layouts for src-a are cleared.
        #expect(try progress.buildTurnKnew(volumeID: volA.id).isEmpty)
        #expect(try progress.fetchPendingOffers(volumeID: volA.id).isEmpty)
        #expect(try progress.fetchEditionLayout(volumeID: volA.id, editionKey: "raw") == nil)

        // Pending row for src-a survives with pageIndex/isCompleted intact, knewJSON reset to {},
        // fresh saveID, and mayHaveArrived = false.
        let resetA = try #require(try progress.fetchUnsyncedStoredProgress(volumeID: volA.id, editionKey: "raw"))
        #expect(resetA.progress.pageIndex == 7)
        #expect(resetA.progress.isCompleted == true)
        #expect(resetA.needsSync == true)
        #expect(resetA.metadata.turnKnew == [:])
        #expect(resetA.metadata.mayHaveArrived == false)
        #expect(resetA.metadata.saveID != nil)
        #expect(resetA.metadata.saveID != "orig-save-a")
        #expect(PositionSaveID.isValid(resetA.metadata.saveID ?? ""))

        // Source B is completely untouched.
        #expect(try progress.buildTurnKnew(volumeID: volB.id) == ["raw": ["old-b"]])
        let untouchedB = try #require(try progress.fetchUnsyncedStoredProgress(volumeID: volB.id, editionKey: "raw"))
        #expect(untouchedB.metadata.saveID == "orig-save-b")
        #expect(untouchedB.metadata.turnKnew == ["raw": ["old-b"]])
        #expect(untouchedB.metadata.mayHaveArrived == true)
    }

    @Test func testDeleteSourceAndClearCheckedSaveStateCleanAllOrphansWithoutWildcardLeak() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progress = ProgressStore(database: db)
        let downloads = DownloadStore(database: db)

        // Underscore in src_a would match srcXa under an unescaped SQL LIKE pattern.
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
            "opds-legacy-hash-a",
        ]
        let srcXAVolumes = [
            "srcXa:work:live",
            "srcXa:work:pruned",
            "srcXa:vol:pruned",
            "opds-legacy-hash-xa",
        ]

        try downloads.enqueue(
            sourceID: srcA.id,
            volumeID: "opds-legacy-hash-a",
            editionKey: "default",
            remoteURL: URL(string: "https://a.example/file.cbz")
        )
        try downloads.enqueue(
            sourceID: srcXA.id,
            volumeID: "opds-legacy-hash-xa",
            editionKey: "default",
            remoteURL: URL(string: "https://xa.example/file.cbz")
        )

        let layout = PersistedEditionLayout(isRTL: true, members: [PersistedEditionMember(sha256: "s", pages: 10)])
        for (sourceID, volIDs) in [(srcA.id, srcAVolumes), (srcXA.id, srcXAVolumes)] {
            for (index, volID) in volIDs.enumerated() {
                try progress.saveProgress(
                    ReadingProgress(volumeID: volID, editionKey: "raw", pageIndex: index + 1, totalPages: 10),
                    needsSync: true,
                    metadata: PendingProgressSaveMetadata(
                        saveID: "orig-\(sourceID)-\(index)",
                        turnKnew: ["raw": ["old-\(sourceID)-\(index)"]],
                        mayHaveArrived: true,
                        saveSeq: Int64(index + 1)
                    )
                )
                try progress.recordServerPositionKnown(
                    volumeID: volID,
                    sourceID: sourceID,
                    editionKey: "raw",
                    saveID: "known-\(sourceID)-\(index)",
                    seqFloor: 0
                )
                try progress.savePendingOffer(
                    PendingPositionOffer(
                        volumeID: volID,
                        sourceID: sourceID,
                        refusedEditionKey: "raw",
                        offeredPosition: ReadingProgress(volumeID: volID, editionKey: "raw", pageIndex: 5, totalPages: 10),
                        offeredSaveID: "offer-\(sourceID)-\(index)",
                        answerPositions: [PositionSaveAnswerEntry(edition: "raw", saveID: "offer-\(sourceID)-\(index)")]
                    )
                )
                try progress.saveEditionLayouts(["raw": layout], volumeID: volID, sourceID: sourceID)
                try catalog.upsertPendingLibraryMark(
                    PendingLibraryMark(
                        volumeID: volID,
                        sourceID: sourceID,
                        remoteWorkID: Int64(100 + index),
                        action: .read,
                        updatedAt: Date()
                    )
                )
            }
        }

        // Credential/URL swap cleanup resets all pending rows for src_a (including :vol: and downloads-backed rows)
        // without leaking across underscore wildcard into srcXa.
        try progress.clearCheckedSaveState(forSourceID: srcA.id, resetPendingKnewToEmpty: true)
        for (index, volID) in srcAVolumes.enumerated() {
            #expect(try progress.buildTurnKnew(volumeID: volID).isEmpty)
            #expect(try progress.fetchPendingOffers(volumeID: volID).isEmpty)
            #expect(try progress.fetchEditionLayout(volumeID: volID, editionKey: "raw") == nil)
            let pending = try #require(try progress.fetchUnsyncedStoredProgress(volumeID: volID, editionKey: "raw"))
            #expect(pending.metadata.turnKnew == [:])
            #expect(pending.metadata.saveID != "orig-\(srcA.id)-\(index)")
        }
        for (index, volID) in srcXAVolumes.enumerated() {
            #expect(try progress.buildTurnKnew(volumeID: volID) == ["raw": ["known-\(srcXA.id)-\(index)"]])
            #expect(try progress.fetchPendingOffers(volumeID: volID).count == 1)
            #expect(try progress.fetchEditionLayout(volumeID: volID, editionKey: "raw") == layout)
            let pending = try #require(try progress.fetchUnsyncedStoredProgress(volumeID: volID, editionKey: "raw"))
            #expect(pending.metadata.saveID == "orig-\(srcXA.id)-\(index)")
            #expect(pending.metadata.turnKnew == ["raw": ["old-\(srcXA.id)-\(index)"]])
        }

        // Re-seed checked-save rows on src_a's orphaned volumes before testing deleteSource.
        for (index, volID) in srcAVolumes.enumerated() {
            try progress.recordServerPositionKnown(
                volumeID: volID,
                sourceID: srcA.id,
                editionKey: "raw",
                saveID: "reseeded-\(index)",
                seqFloor: 0
            )
            try progress.saveEditionLayouts(["raw": layout], volumeID: volID, sourceID: srcA.id)
        }

        try catalog.deleteSource(id: srcA.id)

        for volID in srcAVolumes {
            #expect(try progress.fetchProgress(volumeID: volID).isEmpty)
            #expect(try progress.buildTurnKnew(volumeID: volID).isEmpty)
            #expect(try progress.fetchPendingOffers(volumeID: volID).isEmpty)
            #expect(try progress.fetchEditionLayout(volumeID: volID, editionKey: "raw") == nil)
        }
        #expect(try catalog.fetchPendingLibraryMarks(sourceID: srcA.id).isEmpty)
        #expect(try downloads.fetchAll().map(\.sourceID) == [srcXA.id])

        // All srcXa rows across every table remain intact.
        for (index, volID) in srcXAVolumes.enumerated() {
            #expect(try progress.fetchProgress(volumeID: volID).count == 1)
            #expect(try progress.buildTurnKnew(volumeID: volID) == ["raw": ["known-\(srcXA.id)-\(index)"]])
            #expect(try progress.fetchPendingOffers(volumeID: volID).count == 1)
            #expect(try progress.fetchEditionLayout(volumeID: volID, editionKey: "raw") == layout)
        }
        #expect(try catalog.fetchPendingLibraryMarks(sourceID: srcXA.id).count == srcXAVolumes.count)
    }

    @Test func testRecordServerPositionKnownPreservesIsOwnAndNewerUnconfirmedOwn() throws {
        let db = try DatabaseManager.inMemory()
        let store = ProgressStore(database: db)
        let volumeID = "tyk-1:work:vol-1"
        let sourceID = "tyk-1"

        // 1. Existing confirmed own save keeps isOwn = 1 and its original seq when observed later.
        try store.recordOwnSaveConfirmed(volumeID: volumeID, sourceID: sourceID, editionKey: "raw", saveID: "own-2", seq: 2)
        try store.recordServerPositionKnown(volumeID: volumeID, sourceID: sourceID, editionKey: "raw", saveID: "own-2", seqFloor: 5)

        let ctxFrom1 = try store.fetchRefusalContext(volumeID: volumeID, saveSeq: 1, excludingSaveID: "older-1")
        #expect(ctxFrom1.laterOwn == ["own-2"])
        let ctxFrom2 = try store.fetchRefusalContext(volumeID: volumeID, saveSeq: 2, excludingSaveID: "turn-2")
        #expect(ctxFrom2.laterOwn.isEmpty)

        // 2. Unconfirmed own save observed on server promotes to confirmed while preserving isOwn = 1 and original seq.
        try store.recordOwnSaveSent(volumeID: volumeID, sourceID: sourceID, editionKey: "fr", saveID: "own-fr-3", seq: 3)
        try store.recordServerPositionKnown(volumeID: volumeID, sourceID: sourceID, editionKey: "fr", saveID: "own-fr-3", seqFloor: 7)

        let ctxFr = try store.fetchRefusalContext(volumeID: volumeID, saveSeq: 2, excludingSaveID: "older-fr")
        #expect(ctxFr.laterOwn.contains("own-fr-3"))
        let ctxFrSame = try store.fetchRefusalContext(volumeID: volumeID, saveSeq: 3, excludingSaveID: "turn-fr-3")
        #expect(!ctxFrSame.laterOwn.contains("own-fr-3"))

        // 3. Recording server position at seqFloor deletes unconfirmed_own <= seqFloor while keeping > seqFloor.
        try store.recordOwnSaveSent(volumeID: volumeID, sourceID: sourceID, editionKey: "en", saveID: "u-1", seq: 1)
        try store.recordOwnSaveSent(volumeID: volumeID, sourceID: sourceID, editionKey: "en", saveID: "u-2", seq: 2)
        try store.recordOwnSaveSent(volumeID: volumeID, sourceID: sourceID, editionKey: "en", saveID: "u-4", seq: 4)
        try store.recordServerPositionKnown(volumeID: volumeID, sourceID: sourceID, editionKey: "en", saveID: "srv-en", seqFloor: 2)

        #expect(try store.buildTurnKnew(volumeID: volumeID)["en"] == ["srv-en", "u-4"])

        // 4. Stale seqFloor does not overwrite a newer confirmed save.
        try store.recordOwnSaveConfirmed(volumeID: volumeID, sourceID: sourceID, editionKey: "en", saveID: "own-en-6", seq: 6)
        try store.recordServerPositionKnown(volumeID: volumeID, sourceID: sourceID, editionKey: "en", saveID: "stale-srv", seqFloor: 3)

        #expect(try store.buildTurnKnew(volumeID: volumeID)["en"] == ["own-en-6"])
    }

    @Test func testV15MigrationUpgradesV14DatabaseAndPreservesRows() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v15-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("v14.sqlite")

        do {
            var handle: OpaquePointer?
            #expect(sqlite3_open(dbURL.path, &handle) == SQLITE_OK)
            let dbPtr = try #require(handle)
            defer { sqlite3_close(dbPtr) }

            let setupSQL = """
            PRAGMA foreign_keys = ON;
            CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
            INSERT INTO grdb_migrations (identifier) VALUES ('v1_initial');
            INSERT INTO grdb_migrations (identifier) VALUES ('v2_edition_stream_metadata');
            INSERT INTO grdb_migrations (identifier) VALUES ('v3_regroup_breakpoints');
            INSERT INTO grdb_migrations (identifier) VALUES ('v4_reading_progress_book_locator');
            INSERT INTO grdb_migrations (identifier) VALUES ('v5_taiyaku_libraries_and_item_metadata');
            INSERT INTO grdb_migrations (identifier) VALUES ('v6_catalog_author');
            INSERT INTO grdb_migrations (identifier) VALUES ('v7_library_volume_author');
            INSERT INTO grdb_migrations (identifier) VALUES ('v8_download_direction_context');
            INSERT INTO grdb_migrations (identifier) VALUES ('v9_reading_direction_store');
            INSERT INTO grdb_migrations (identifier) VALUES ('v10_checked_position_saves');
            INSERT INTO grdb_migrations (identifier) VALUES ('v11_read_unread_marks');
            INSERT INTO grdb_migrations (identifier) VALUES ('v12_landscape_pages');
            INSERT INTO grdb_migrations (identifier) VALUES ('v13_pending_offer_seq_floor');
            INSERT INTO grdb_migrations (identifier) VALUES ('v14_sidecar_alignments_and_companion');

            CREATE TABLE sources (id TEXT NOT NULL PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, baseURL TEXT, authRef TEXT);
            CREATE TABLE series (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, title TEXT NOT NULL, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, unreadCount INTEGER NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, itemKind TEXT NOT NULL DEFAULT 'series', editionCount INTEGER NOT NULL DEFAULT 1, standaloneVolumeID TEXT, author TEXT);
            CREATE TABLE taiyaku_libraries (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, remoteID INTEGER NOT NULL, name TEXT NOT NULL, scanned BOOLEAN NOT NULL DEFAULT 0, sortOrder INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE taiyaku_library_series (libraryID TEXT NOT NULL REFERENCES taiyaku_libraries(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, editionCount INTEGER NOT NULL DEFAULT 1, unreadCount INTEGER NOT NULL DEFAULT 0, sortOrder INTEGER NOT NULL DEFAULT 0, author TEXT, PRIMARY KEY (libraryID, seriesID));
            CREATE TABLE volumes (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, title TEXT NOT NULL, volumeNumber DOUBLE, coverURL TEXT, mediaKind TEXT NOT NULL, author TEXT, remoteWorkID INTEGER, serverReadState TEXT);
            CREATE TABLE editions (id TEXT NOT NULL PRIMARY KEY, volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE, editionKey TEXT NOT NULL, label TEXT NOT NULL, pageCount INTEGER NOT NULL, isDefault BOOLEAN NOT NULL, mediaKind TEXT NOT NULL, remoteURL TEXT, streamMetadata BLOB);
            CREATE TABLE reading_progress (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, pageIndex INTEGER NOT NULL, totalPages INTEGER NOT NULL, isCompleted BOOLEAN NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, needsSync BOOLEAN NOT NULL DEFAULT 0, bookLocator BLOB, saveID TEXT, knewJSON BLOB, mayHaveArrived BOOLEAN NOT NULL DEFAULT 0, atJSON BLOB, saveSeq INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (volumeID, editionKey));
            CREATE TABLE pending_position_offers (volumeID TEXT NOT NULL, sourceID TEXT NOT NULL, refusedEditionKey TEXT NOT NULL, offeredEditionKey TEXT NOT NULL, offeredSaveID TEXT NOT NULL, offeredPositionJSON BLOB NOT NULL, answerJSON BLOB NOT NULL, seqFloor INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (volumeID, refusedEditionKey));
            CREATE TABLE taiyaku_work_details (volumeID TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL, detailJSON TEXT NOT NULL, updatedAt DOUBLE NOT NULL);
            CREATE INDEX idx_taiyaku_work_details_sourceID ON taiyaku_work_details(sourceID);
            CREATE TABLE companion_editions (volumeID TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL, companionEditionKey TEXT NOT NULL, updatedAt DOUBLE NOT NULL);
            CREATE INDEX idx_companion_editions_sourceID ON companion_editions(sourceID);

            INSERT INTO reading_progress VALUES ('tyk-1:work:vol-1', 'en', 12, 100, 0, 1700000000, 1, NULL, 's1', X'7b7d', 0, NULL, 1);
            """
            #expect(sqlite3_exec(dbPtr, setupSQL, nil, nil, nil) == SQLITE_OK)
        }

        let db = try DatabaseManager.onDisk(url: dbURL)
        let store = ProgressStore(database: db)

        let stored = try #require(try store.fetchStoredProgress(volumeID: "tyk-1:work:vol-1", editionKey: "en"))
        #expect(stored.metadata.saveID == "s1")
        #expect(stored.metadata.knewClear == nil)

        let indexExists = try db.dbQueue.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'idx_position_known_clears_sourceID'"
            )
        }
        #expect(indexExists == "idx_position_known_clears_sourceID")
        #expect(try store.fetchKnownClear(volumeID: "tyk-1:work:vol-1") == nil)
    }

    @Test func testClearTrackingRoundTripCatalogRulesReconcileAndCleanup() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let store = ProgressStore(database: db)

        let srcA = Source(id: "src_a", kind: .taiyaku, name: "A", baseURL: URL(string: "https://a.example")!)
        let srcXA = Source(id: "srcXa", kind: .taiyaku, name: "XA", baseURL: URL(string: "https://xa.example")!)
        try catalog.upsertSources([srcA, srcXA])

        let serA = Series(id: "src_a:series:1", sourceID: srcA.id, title: "A")
        let serXA = Series(id: "srcXa:series:1", sourceID: srcXA.id, title: "XA")
        let volClean = Volume(id: "src_a:work:clean", sourceID: srcA.id, seriesID: serA.id, title: "Clean", remoteWorkID: 1)
        let volDirty = Volume(id: "src_a:work:dirty", sourceID: srcA.id, seriesID: serA.id, title: "Dirty", remoteWorkID: 2)
        let volPendingMark = Volume(id: "src_a:work:mark", sourceID: srcA.id, seriesID: serA.id, title: "Mark", remoteWorkID: 3)
        let volReconcile = Volume(id: "src_a:work:reconcile", sourceID: srcA.id, seriesID: serA.id, title: "Reconcile", remoteWorkID: 4)
        let volXA = Volume(id: "srcXa:work:keep", sourceID: srcXA.id, seriesID: serXA.id, title: "Keep", remoteWorkID: 5)
        try catalog.upsertCatalog(
            sourceID: srcA.id,
            series: [serA],
            volumes: [volClean, volDirty, volPendingMark, volReconcile]
        )
        try catalog.upsertCatalog(sourceID: srcXA.id, series: [serXA], volumes: [volXA])

        // 1. knewClear round-trips on reading_progress and updates via updatePendingTurnMetadata.
        let dirtyProgress = ReadingProgress(volumeID: volDirty.id, editionKey: "raw", pageIndex: 5, totalPages: 20, isCompleted: false)
        try store.saveProgress(
            dirtyProgress,
            needsSync: true,
            metadata: PendingProgressSaveMetadata(
                saveID: "p1",
                turnKnew: [:],
                mayHaveArrived: false,
                saveSeq: 1,
                knewClear: "c-orig"
            )
        )
        #expect(try store.fetchUnsyncedStoredProgress(volumeID: volDirty.id, editionKey: "raw")?.metadata.knewClear == "c-orig")

        let updated = try store.updatePendingTurnMetadata(
            volumeID: volDirty.id,
            editionKey: "raw",
            expectedSaveID: "p1",
            newSaveID: "p2",
            newKnew: ["raw": ["w1"]],
            newKnewClear: "c-updated",
            newSeq: 2,
            mayHaveArrived: false
        )
        #expect(updated == true)
        #expect(try store.fetchUnsyncedStoredProgress(volumeID: volDirty.id, editionKey: "raw")?.metadata.knewClear == "c-updated")

        // Omitting newKnewClear preserves existing knewClear.
        let updatedWithoutClear = try store.updatePendingTurnMetadata(
            volumeID: volDirty.id,
            editionKey: "raw",
            expectedSaveID: "p2",
            newSaveID: "p3",
            newKnew: ["raw": ["w2"]],
            newSeq: 3,
            mayHaveArrived: false
        )
        #expect(updatedWithoutClear == true)
        #expect(try store.fetchUnsyncedStoredProgress(volumeID: volDirty.id, editionKey: "raw")?.metadata.knewClear == "c-updated")

        // 2. offeredClearedID round-trips on pending_position_offers.
        let offer = PendingPositionOffer(
            volumeID: volClean.id,
            sourceID: srcA.id,
            refusedEditionKey: "raw",
            offeredPosition: ReadingProgress(volumeID: volClean.id, editionKey: "raw", pageIndex: 2, totalPages: 20),
            offeredSaveID: "srv-1",
            answerPositions: [PositionSaveAnswerEntry(edition: "raw", saveID: "srv-1")],
            seqFloor: 5,
            offeredClearedID: "c-offer"
        )
        try store.savePendingOffer(offer)
        #expect(try store.fetchPendingOffers(volumeID: volClean.id) == [offer])

        // 3. recordServerClearKnown respects seqFloor monotonicity.
        try store.recordServerClearKnown(volumeID: volClean.id, sourceID: srcA.id, clearID: "c-5", seqFloor: 5)
        #expect(try store.fetchKnownClear(volumeID: volClean.id) == "c-5")
        try store.recordServerClearKnown(volumeID: volClean.id, sourceID: srcA.id, clearID: "c-stale", seqFloor: 3)
        #expect(try store.fetchKnownClear(volumeID: volClean.id) == "c-5")
        try store.recordServerClearKnown(volumeID: volClean.id, sourceID: srcA.id, clearID: "c-6", seqFloor: 6)
        #expect(try store.fetchKnownClear(volumeID: volClean.id) == "c-6")

        // 4. recordCatalogClears updates clean volumes when seqFloors matches or exceeds stored seq,
        //    skips stale refreshes (existingSeq > floor), skips needsSync = 1 and pending_library_marks,
        //    and never mutates reading_progress.knewClear.
        try catalog.upsertPendingLibraryMark(
            PendingLibraryMark(volumeID: volPendingMark.id, sourceID: srcA.id, remoteWorkID: 3, action: .unread)
        )
        try store.recordCatalogClears(
            [(volumeID: volClean.id, clearID: "c-stale-no-floor")],
            sourceID: srcA.id
        )
        #expect(try store.fetchKnownClear(volumeID: volClean.id) == "c-6")
        try store.recordCatalogClears(
            [(volumeID: volClean.id, clearID: "c-stale-floor-5")],
            sourceID: srcA.id,
            seqFloors: [volClean.id: 5]
        )
        #expect(try store.fetchKnownClear(volumeID: volClean.id) == "c-6")

        let cleanSeqFloors = try store.fetchKnownClearSequences(forSourceID: srcA.id)
        #expect(cleanSeqFloors == [volClean.id: 6])
        try store.recordCatalogClears(
            [
                (volumeID: volClean.id, clearID: "c-catalog"),
                (volumeID: volDirty.id, clearID: "c-dirty-skip"),
                (volumeID: volPendingMark.id, clearID: "c-mark-skip"),
                (volumeID: volReconcile.id, clearID: "c-keep-reconcile"),
            ],
            sourceID: srcA.id,
            seqFloors: cleanSeqFloors
        )
        #expect(try store.fetchKnownClear(volumeID: volClean.id) == "c-catalog")
        #expect(try store.fetchKnownClear(volumeID: volDirty.id) == nil)
        #expect(try store.fetchUnsyncedStoredProgress(volumeID: volDirty.id, editionKey: "raw")?.metadata.knewClear == "c-updated")
        #expect(try store.fetchKnownClear(volumeID: volPendingMark.id) == nil)
        #expect(try store.fetchKnownClear(volumeID: volReconcile.id) == "c-keep-reconcile")

        // 5. applyOwnUnreadClear upserts position_known_clears AND updates unsynced reading_progress.knewClear,
        //    while leaving synced rows untouched.
        try store.saveProgress(
            ReadingProgress(volumeID: volDirty.id, editionKey: "en", pageIndex: 1, totalPages: 20),
            needsSync: false,
            metadata: PendingProgressSaveMetadata(saveID: "synced-1", turnKnew: [:], saveSeq: 1, knewClear: "c-old-synced")
        )
        try store.applyOwnUnreadClear(volumeID: volDirty.id, sourceID: srcA.id, clearID: "c-own-unread")
        #expect(try store.fetchKnownClear(volumeID: volDirty.id) == "c-own-unread")
        #expect(try store.fetchUnsyncedStoredProgress(volumeID: volDirty.id, editionKey: "raw")?.metadata.knewClear == "c-own-unread")
        #expect(try store.fetchStoredProgress(volumeID: volDirty.id, editionKey: "en")?.metadata.knewClear == "c-old-synced")

        // 6. reconcileServerReadStates and clearCheckedSaveState(forVolumeID:) preserve position_known_clears.
        try store.saveProgress(
            ReadingProgress(volumeID: volReconcile.id, editionKey: "raw", pageIndex: 4, totalPages: 20),
            needsSync: false
        )
        _ = try store.reconcileServerReadStates([(volReconcile.id, .unread)])
        #expect(try store.fetchKnownClear(volumeID: volReconcile.id) == "c-keep-reconcile")
        try store.clearCheckedSaveState(forVolumeID: volReconcile.id)
        #expect(try store.fetchKnownClear(volumeID: volReconcile.id) == "c-keep-reconcile")

        // 7. clearCheckedSaveState(forSourceID:resetPendingKnewToEmpty:true) wipes src_a clears and resets knewClear,
        //    without leaking across underscore wildcard into srcXa.
        try store.recordServerClearKnown(volumeID: volXA.id, sourceID: srcXA.id, clearID: "c-xa")
        try store.clearCheckedSaveState(forSourceID: srcA.id, resetPendingKnewToEmpty: true)
        #expect(try store.fetchKnownClear(volumeID: volClean.id) == nil)
        #expect(try store.fetchKnownClear(volumeID: volDirty.id) == nil)
        #expect(try store.fetchKnownClear(volumeID: volReconcile.id) == nil)
        #expect(try store.fetchUnsyncedStoredProgress(volumeID: volDirty.id, editionKey: "raw")?.metadata.knewClear == nil)
        #expect(try store.fetchKnownClear(volumeID: volXA.id) == "c-xa")

        // 8. deleteSource wipes position_known_clears for src_a while preserving srcXa.
        try store.recordServerClearKnown(volumeID: volClean.id, sourceID: srcA.id, clearID: "c-reseeded")
        try store.recordServerClearKnown(volumeID: "src_a:work:orphan", sourceID: srcA.id, clearID: "c-orphan")
        try catalog.deleteSource(id: srcA.id)
        #expect(try store.fetchKnownClear(volumeID: volClean.id) == nil)
        #expect(try store.fetchKnownClear(volumeID: "src_a:work:orphan") == nil)
        #expect(try store.fetchKnownClear(volumeID: volXA.id) == "c-xa")

        // 9. clearKnownClears(forSourceID:) wipes remaining source clears.
        try store.clearKnownClears(forSourceID: srcXA.id)
        #expect(try store.fetchKnownClear(volumeID: volXA.id) == nil)
    }

    @Test func testRecordCatalogClearsDoesNotRegressOwnUnreadClearOrLeakAcrossSources() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let store = ProgressStore(database: db)

        let srcA = Source(id: "src_a", kind: .taiyaku, name: "A", baseURL: URL(string: "https://a.example")!)
        let srcXA = Source(id: "srcXa", kind: .taiyaku, name: "XA", baseURL: URL(string: "https://xa.example")!)
        try catalog.upsertSources([srcA, srcXA])

        let serA = Series(id: "src_a:series:1", sourceID: srcA.id, title: "A")
        let serXA = Series(id: "srcXa:series:1", sourceID: srcXA.id, title: "XA")
        let volA = Volume(id: "src_a:work:v1", sourceID: srcA.id, seriesID: serA.id, title: "V1", remoteWorkID: 1)
        let volXA = Volume(id: "srcXa:work:v1", sourceID: srcXA.id, seriesID: serXA.id, title: "V1", remoteWorkID: 2)
        try catalog.upsertCatalog(sourceID: srcA.id, series: [serA], volumes: [volA])
        try catalog.upsertCatalog(sourceID: srcXA.id, series: [serXA], volumes: [volXA])

        try store.recordServerClearKnown(volumeID: volA.id, sourceID: srcA.id, clearID: "c-before", seqFloor: 2)
        try store.recordServerClearKnown(volumeID: volXA.id, sourceID: srcXA.id, clearID: "c-xa", seqFloor: 9)

        // Snapshot taken before an own mark-unread arrives.
        let snapshotFloors = try store.fetchKnownClearSequences(forSourceID: srcA.id)
        #expect(snapshotFloors == [volA.id: 2])

        try store.applyOwnUnreadClear(volumeID: volA.id, sourceID: srcA.id, clearID: "c-own-after")
        try store.recordCatalogClears(
            [(volumeID: volA.id, clearID: "c-before")],
            sourceID: srcA.id,
            seqFloors: snapshotFloors
        )
        #expect(try store.fetchKnownClear(volumeID: volA.id) == "c-own-after")

        // A later refresh that snapshots the new sequence updates cleanly.
        let freshFloors = try store.fetchKnownClearSequences(forSourceID: srcA.id)
        #expect((freshFloors[volA.id] ?? 0) > 2)
        try store.recordCatalogClears(
            [(volumeID: volA.id, clearID: "c-newer-server")],
            sourceID: srcA.id,
            seqFloors: freshFloors
        )
        #expect(try store.fetchKnownClear(volumeID: volA.id) == "c-newer-server")
        // Verify a stale follow-up recordServerClearKnown with a lower seqFloor is still ignored.
        try store.recordServerClearKnown(volumeID: volA.id, sourceID: srcA.id, clearID: "c-old", seqFloor: 2)
        #expect(try store.fetchKnownClear(volumeID: volA.id) == "c-newer-server")
        #expect(try store.fetchKnownClear(volumeID: volXA.id) == "c-xa")
    }

    @Test func testMaxConfirmedSaveSequenceTracksClearsAndRecordServerClearKnownBumpsSeq() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let store = ProgressStore(database: db)

        let src = Source(id: "src_a", kind: .taiyaku, name: "A", baseURL: URL(string: "https://a.example")!)
        try catalog.upsertSources([src])
        let ser = Series(id: "src_a:series:1", sourceID: src.id, title: "A")
        let vol = Volume(id: "src_a:work:v1", sourceID: src.id, seriesID: ser.id, title: "V1", remoteWorkID: 1)
        try catalog.upsertCatalog(sourceID: src.id, series: [ser], volumes: [vol])

        // 1. Overlapping recordCatalogClears with floor 0 must not overwrite a clear learned at seqFloor 0.
        try store.recordServerClearKnown(volumeID: vol.id, sourceID: src.id, clearID: "c1", seqFloor: 0)
        #expect(try store.fetchKnownClear(volumeID: vol.id) == "c1")
        let seqAfterC1 = try store.fetchKnownClearSequences(forSourceID: src.id)[vol.id] ?? 0
        #expect(seqAfterC1 >= 1)
        try store.recordCatalogClears(
            [(volumeID: vol.id, clearID: "c0-stale")],
            sourceID: src.id,
            seqFloors: [:]
        )
        #expect(try store.fetchKnownClear(volumeID: vol.id) == "c1")

        // 2. maxConfirmedSaveSequence reflects position_known_clears.seq even with no confirmed saves.
        let beforeOwnUnread = try store.maxConfirmedSaveSequence(volumeID: vol.id)
        #expect(beforeOwnUnread == seqAfterC1)
        try store.applyOwnUnreadClear(volumeID: vol.id, sourceID: src.id, clearID: "c2-own")
        let afterOwnUnread = try store.maxConfirmedSaveSequence(volumeID: vol.id)
        #expect(afterOwnUnread > beforeOwnUnread)

        // 3. Stale clear carrying pre-mark seqFloor is rejected; a fresh observation carrying the new floor advances.
        try store.recordServerClearKnown(volumeID: vol.id, sourceID: src.id, clearID: "c-stale", seqFloor: beforeOwnUnread)
        #expect(try store.fetchKnownClear(volumeID: vol.id) == "c2-own")
        try store.recordServerClearKnown(volumeID: vol.id, sourceID: src.id, clearID: "c3-newer", seqFloor: afterOwnUnread)
        #expect(try store.fetchKnownClear(volumeID: vol.id) == "c3-newer")
        #expect(try store.maxConfirmedSaveSequence(volumeID: vol.id) > afterOwnUnread)
    }

    @Test func testRecordCatalogClearsBumpsSeqSoOverlappingZeroFloorCannotRegress() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let store = ProgressStore(database: db)

        let src = Source(id: "src_a", kind: .taiyaku, name: "A", baseURL: URL(string: "https://a.example")!)
        try catalog.upsertSources([src])
        let ser = Series(id: "src_a:series:1", sourceID: src.id, title: "A")
        let vol = Volume(id: "src_a:work:v1", sourceID: src.id, seriesID: ser.id, title: "V1", remoteWorkID: 1)
        try catalog.upsertCatalog(sourceID: src.id, series: [ser], volumes: [vol])

        try store.recordCatalogClears(
            [(volumeID: vol.id, clearID: "c-first")],
            sourceID: src.id,
            seqFloors: [:]
        )
        #expect(try store.fetchKnownClear(volumeID: vol.id) == "c-first")
        let seqAfterFirst = try store.fetchKnownClearSequences(forSourceID: src.id)[vol.id] ?? 0
        #expect(seqAfterFirst >= 1)

        // An overlapping refresh with floor 0 must not regress the clear just stored.
        try store.recordCatalogClears(
            [(volumeID: vol.id, clearID: "c-stale")],
            sourceID: src.id,
            seqFloors: [:]
        )
        #expect(try store.fetchKnownClear(volumeID: vol.id) == "c-first")
    }

    @Test func testAddKnownSaveToPendingTurnMergesValidClearID() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let store = ProgressStore(database: db)

        let src = Source(id: "src_a", kind: .taiyaku, name: "A", baseURL: URL(string: "https://a.example")!)
        try catalog.upsertSources([src])
        let ser = Series(id: "src_a:series:1", sourceID: src.id, title: "A")
        let vol = Volume(id: "src_a:work:v1", sourceID: src.id, seriesID: ser.id, title: "V1", remoteWorkID: 1)
        try catalog.upsertCatalog(sourceID: src.id, series: [ser], volumes: [vol])

        try store.saveProgress(
            ReadingProgress(volumeID: vol.id, editionKey: "raw", pageIndex: 10, totalPages: 20, isCompleted: false),
            needsSync: true,
            metadata: PendingProgressSaveMetadata(saveID: "p1", turnKnew: [:], saveSeq: 1, knewClear: nil)
        )

        // Adding a new save and valid clear updates both fields.
        try store.addKnownSaveToPendingTurn(
            volumeID: vol.id,
            editionKey: "raw",
            knownEditionKey: "raw",
            knownSaveID: "s1",
            knownClearID: "c1"
        )
        let first = try #require(try store.fetchUnsyncedStoredProgress(volumeID: vol.id, editionKey: "raw"))
        #expect(first.metadata.turnKnew == ["raw": ["s1"]])
        #expect(first.metadata.knewClear == "c1")

        // When knownSaveID is already present, a new valid clear still updates knewClear.
        try store.addKnownSaveToPendingTurn(
            volumeID: vol.id,
            editionKey: "raw",
            knownEditionKey: "raw",
            knownSaveID: "s1",
            knownClearID: "c2"
        )
        let second = try #require(try store.fetchUnsyncedStoredProgress(volumeID: vol.id, editionKey: "raw"))
        #expect(second.metadata.turnKnew == ["raw": ["s1"]])
        #expect(second.metadata.knewClear == "c2")

        // Nil and invalid clear ids leave existing knewClear untouched.
        try store.addKnownSaveToPendingTurn(
            volumeID: vol.id,
            editionKey: "raw",
            knownEditionKey: "raw",
            knownSaveID: "s2",
            knownClearID: nil
        )
        try store.addKnownSaveToPendingTurn(
            volumeID: vol.id,
            editionKey: "raw",
            knownEditionKey: "raw",
            knownSaveID: "s2",
            knownClearID: "bad id!"
        )
        let third = try #require(try store.fetchUnsyncedStoredProgress(volumeID: vol.id, editionKey: "raw"))
        #expect(third.metadata.turnKnew == ["raw": ["s1", "s2"]])
        #expect(third.metadata.knewClear == "c2")
    }
}
