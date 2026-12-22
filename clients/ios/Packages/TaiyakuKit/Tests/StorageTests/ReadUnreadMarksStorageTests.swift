import Foundation
import GRDB
import SQLite3
import Testing
@testable import CoreModels
@testable import Storage

@Suite("ReadUnreadMarksStorageTests")
struct ReadUnreadMarksStorageTests {
    @Test func testV11MigrationUpgradesV10DatabaseIdempotently() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v11-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("v10.sqlite")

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

            CREATE TABLE sources (id TEXT NOT NULL PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, baseURL TEXT, authRef TEXT);
            CREATE TABLE series (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, title TEXT NOT NULL, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, unreadCount INTEGER NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, itemKind TEXT NOT NULL DEFAULT 'series', editionCount INTEGER NOT NULL DEFAULT 1, standaloneVolumeID TEXT, author TEXT);
            CREATE TABLE volumes (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, title TEXT NOT NULL, volumeNumber DOUBLE, coverURL TEXT, mediaKind TEXT NOT NULL, author TEXT);
            CREATE TABLE editions (id TEXT NOT NULL PRIMARY KEY, volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE, editionKey TEXT NOT NULL, label TEXT NOT NULL, pageCount INTEGER NOT NULL, isDefault BOOLEAN NOT NULL, mediaKind TEXT NOT NULL, remoteURL TEXT, streamMetadata BLOB);
            CREATE TABLE reading_progress (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, pageIndex INTEGER NOT NULL, totalPages INTEGER NOT NULL, isCompleted BOOLEAN NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, needsSync BOOLEAN NOT NULL DEFAULT 0, bookLocator BLOB, saveID TEXT, knewJSON BLOB, mayHaveArrived BOOLEAN NOT NULL DEFAULT 0, atJSON BLOB, saveSeq INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (volumeID, editionKey));
            CREATE TABLE downloads (sourceID TEXT NOT NULL, volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, remoteURL TEXT, stateKind TEXT NOT NULL, bytesReceived INTEGER NOT NULL DEFAULT 0, totalBytes INTEGER, localPath TEXT, byteSize INTEGER NOT NULL DEFAULT 0, errorReason TEXT, updatedAt DOUBLE NOT NULL, directionContext BLOB, PRIMARY KEY (sourceID, volumeID, editionKey));
            CREATE TABLE regroup_breakpoints (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, breakpointsJSON TEXT NOT NULL, updatedAt DOUBLE NOT NULL, PRIMARY KEY (volumeID, editionKey));
            CREATE TABLE taiyaku_libraries (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, remoteID INTEGER NOT NULL, name TEXT NOT NULL, scanned BOOLEAN NOT NULL DEFAULT 0, sortOrder INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE taiyaku_library_series (libraryID TEXT NOT NULL REFERENCES taiyaku_libraries(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, editionCount INTEGER NOT NULL DEFAULT 1, unreadCount INTEGER NOT NULL DEFAULT 0, sortOrder INTEGER NOT NULL DEFAULT 0, author TEXT, PRIMARY KEY (libraryID, seriesID));
            CREATE TABLE taiyaku_library_volumes (libraryID TEXT NOT NULL REFERENCES taiyaku_libraries(id) ON DELETE CASCADE, volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, author TEXT, hasAuthorProjection BOOLEAN NOT NULL DEFAULT 0, PRIMARY KEY (libraryID, volumeID));
            CREATE TABLE direction_clean_choices (scopeKey TEXT NOT NULL, sourceID TEXT NOT NULL, targetKey TEXT NOT NULL, direction TEXT, revision INTEGER, PRIMARY KEY (scopeKey, targetKey));
            CREATE TABLE direction_writers (scopeKey TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL, writer TEXT NOT NULL, lastSequence INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE direction_frozen_writes (scopeKey TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL, targetKey TEXT NOT NULL, direction TEXT, seed BOOLEAN NOT NULL, writer TEXT NOT NULL, sequence INTEGER NOT NULL, payloadJSON BLOB NOT NULL);
            CREATE TABLE direction_pending_edits (scopeKey TEXT NOT NULL, sourceID TEXT NOT NULL, targetKey TEXT NOT NULL, direction TEXT, seed BOOLEAN NOT NULL DEFAULT 0, orderSeq INTEGER NOT NULL, PRIMARY KEY (scopeKey, targetKey));
            CREATE TABLE position_known_saves (volumeID TEXT NOT NULL, sourceID TEXT NOT NULL, editionKey TEXT NOT NULL, saveID TEXT NOT NULL, isConfirmed BOOLEAN NOT NULL DEFAULT 0, isOwn BOOLEAN NOT NULL DEFAULT 0, seq INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (volumeID, editionKey, saveID));
            CREATE TABLE pending_position_offers (volumeID TEXT NOT NULL, sourceID TEXT NOT NULL, refusedEditionKey TEXT NOT NULL, offeredEditionKey TEXT NOT NULL, offeredSaveID TEXT NOT NULL, offeredPositionJSON BLOB NOT NULL, answerJSON BLOB NOT NULL, PRIMARY KEY (volumeID, refusedEditionKey));
            CREATE TABLE taiyaku_edition_layouts (volumeID TEXT NOT NULL, sourceID TEXT NOT NULL, editionKey TEXT NOT NULL, layoutJSON BLOB NOT NULL, PRIMARY KEY (volumeID, editionKey));

            INSERT INTO sources VALUES ('src-1', 'taiyaku', 'Server', 'https://taiyaku.example', NULL);
            INSERT INTO series VALUES ('src-1:series:1', 'src-1', 'Series 1', NULL, 1, 1, 1700000000, 'series', 1, NULL, NULL);
            INSERT INTO volumes VALUES ('src-1:work:w1', 'src-1', 'src-1:series:1', 'Vol 1', 1, NULL, 'comic', NULL);
            """
            #expect(sqlite3_exec(dbPtr, setupSQL, nil, nil, nil) == SQLITE_OK)
        }

        let db = try DatabaseManager.onDisk(url: dbURL)
        let catalog = CatalogStore(database: db)

        let existing = try #require(try catalog.fetchVolume(id: "src-1:work:w1"))
        #expect(existing.remoteWorkID == nil)
        #expect(existing.serverReadState == nil)

        let indexExists = try db.dbQueue.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'idx_pending_library_marks_sourceID'"
            )
        }
        #expect(indexExists == "idx_pending_library_marks_sourceID")

        let mark = PendingLibraryMark(
            volumeID: "src-1:work:w1",
            sourceID: "src-1",
            remoteWorkID: 77,
            action: .read,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_010)
        )
        try catalog.upsertPendingLibraryMark(mark)
        #expect(try catalog.fetchPendingLibraryMark(volumeID: "src-1:work:w1") == mark)

        // Re-opening the upgraded database must remain idempotent.
        let reopened = try DatabaseManager.onDisk(url: dbURL)
        let reopenedCatalog = CatalogStore(database: reopened)
        #expect(try reopenedCatalog.fetchPendingLibraryMark(volumeID: "src-1:work:w1") == mark)
    }

    @Test func testCatalogStoreHydratesAndPreservesRemoteWorkIDAndServerReadState() async throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)

        let source = Source(
            id: "src-1",
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://taiyaku.example")
        )
        try catalog.upsertSources([source])

        let series = Series(
            id: "src-1:series:1",
            sourceID: source.id,
            title: "Series",
            volumeCount: 1,
            unreadCount: 1
        )
        let standaloneBook = Series(
            id: "src-1:unfiled:solo",
            sourceID: source.id,
            title: "Solo Book",
            volumeCount: 1,
            unreadCount: 0,
            itemKind: .book,
            standaloneVolumeID: "src-1:work:solo"
        )
        let seriesVolume = Volume(
            id: "src-1:work:v1",
            sourceID: source.id,
            seriesID: series.id,
            title: "Vol 1",
            volumeNumber: 1,
            mediaKind: .comic,
            remoteWorkID: 42,
            serverReadState: .inProgress
        )
        let soloVolume = Volume(
            id: "src-1:work:solo",
            sourceID: source.id,
            seriesID: standaloneBook.id,
            title: "Solo Book",
            mediaKind: .comic,
            remoteWorkID: 99,
            serverReadState: .finished
        )

        try await catalog.upsertTaiyakuCatalog(
            sourceID: source.id,
            series: [series, standaloneBook],
            volumes: [seriesVolume, soloVolume],
            libraries: [],
            seriesMemberships: [],
            volumeMemberships: []
        )
        try progressStore.saveProgress(
            ReadingProgress(
                volumeID: seriesVolume.id,
                editionKey: "raw",
                pageIndex: 5,
                totalPages: 50,
                isCompleted: false
            ),
            needsSync: false
        )

        // All 5 volume fetch paths hydrate remoteWorkID and serverReadState.
        let fetchedSingle = try #require(try catalog.fetchVolume(id: seriesVolume.id))
        #expect(fetchedSingle.remoteWorkID == 42)
        #expect(fetchedSingle.serverReadState == .inProgress)

        let fetchedSeriesVolumes = try catalog.fetchVolumes(seriesID: series.id, includeEPUB: true)
        #expect(fetchedSeriesVolumes.count == 1)
        #expect(fetchedSeriesVolumes[0].remoteWorkID == 42)
        #expect(fetchedSeriesVolumes[0].serverReadState == .inProgress)

        let fetchedStandalone = try catalog.fetchStandaloneVolumes(for: [standaloneBook], includeEPUB: true)
        #expect(fetchedStandalone[standaloneBook.id]?.remoteWorkID == 99)
        #expect(fetchedStandalone[standaloneBook.id]?.serverReadState == .finished)

        let fetchedWithSeries = try catalog.fetchVolumesWithSeries(volumeIDs: [seriesVolume.id, soloVolume.id])
        #expect(fetchedWithSeries[seriesVolume.id]?.volume.remoteWorkID == 42)
        #expect(fetchedWithSeries[seriesVolume.id]?.volume.serverReadState == .inProgress)
        #expect(fetchedWithSeries[soloVolume.id]?.volume.remoteWorkID == 99)
        #expect(fetchedWithSeries[soloVolume.id]?.volume.serverReadState == .finished)

        let continueReading = try catalog.fetchContinueReading(limit: 10, sourceID: source.id, includeEPUB: true)
        #expect(continueReading.count == 1)
        #expect(continueReading[0].id == seriesVolume.id)
        #expect(continueReading[0].remoteWorkID == 42)
        #expect(continueReading[0].serverReadState == .inProgress)

        // Partial write (upsertCatalog default .preserveExisting) keeps remoteWorkID and serverReadState.
        var partialUpdate = seriesVolume
        partialUpdate.mediaKind = .epub
        partialUpdate.remoteWorkID = nil
        partialUpdate.serverReadState = nil
        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: [partialUpdate],
            pruneMissing: false
        )
        let afterPartial = try #require(try catalog.fetchVolume(id: seriesVolume.id, includeEPUB: true))
        #expect(afterPartial.mediaKind == .epub)
        #expect(afterPartial.remoteWorkID == 42)
        #expect(afterPartial.serverReadState == .inProgress)

        // Server refresh (upsertSeriesDetail) updates serverReadState when no pending mark exists.
        var refreshedVolume = seriesVolume
        refreshedVolume.serverReadState = .finished
        try catalog.upsertSeriesDetail(
            sourceID: source.id,
            series: series,
            volumes: [refreshedVolume]
        )
        let afterRefresh = try #require(try catalog.fetchVolume(id: seriesVolume.id, includeEPUB: true))
        #expect(afterRefresh.serverReadState == .finished)

        // While a pending mark exists, server refresh must preserve local serverReadState.
        try catalog.setServerReadState(.unread, forVolumeID: seriesVolume.id)
        try catalog.upsertPendingLibraryMark(
            PendingLibraryMark(
                volumeID: seriesVolume.id,
                sourceID: source.id,
                remoteWorkID: 42,
                action: .unread,
                updatedAt: Date(timeIntervalSince1970: 1_700_000_100)
            )
        )
        try catalog.upsertSeriesDetail(
            sourceID: source.id,
            series: series,
            volumes: [refreshedVolume]
        )
        let whilePendingDetail = try #require(try catalog.fetchVolume(id: seriesVolume.id, includeEPUB: true))
        #expect(whilePendingDetail.serverReadState == .unread)

        // Same preservation holds on upsertTaiyakuCatalog.
        try await catalog.upsertTaiyakuCatalog(
            sourceID: source.id,
            series: [series, standaloneBook],
            volumes: [refreshedVolume, soloVolume],
            libraries: [],
            seriesMemberships: [],
            volumeMemberships: []
        )
        let whilePendingCatalog = try #require(try catalog.fetchVolume(id: seriesVolume.id, includeEPUB: true))
        #expect(whilePendingCatalog.serverReadState == .unread)
    }

    @Test func testServerPlaceRoundTrips() async throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let source = Source(id: "src-1", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://taiyaku.example"))
        try catalog.upsertSources([source])

        let series = Series(id: "src-1:series:1", sourceID: source.id, title: "Series", volumeCount: 1, unreadCount: 1)
        let book = Series(
            id: "src-1:unfiled:solo",
            sourceID: source.id,
            title: "Solo Book",
            volumeCount: 1,
            unreadCount: 1,
            itemKind: .book,
            standaloneVolumeID: "src-1:work:solo"
        )
        let volume = Volume(
            id: "src-1:work:v1",
            sourceID: source.id,
            seriesID: series.id,
            title: "Vols 1-3",
            volumeNumber: 1,
            volumeEnd: 3,
            remoteWorkID: 42,
            serverReadState: .inProgress,
            serverPlace: ServerPlace(page: 19, percent: 40)
        )
        let solo = Volume(
            id: "src-1:work:solo",
            sourceID: source.id,
            seriesID: book.id,
            title: "Solo Book",
            volumeNumber: 4,
            volumeEnd: 5.5,
            remoteWorkID: 99,
            serverReadState: .inProgress,
            serverPlace: ServerPlace(page: 7, percent: 62)
        )
        try await catalog.upsertTaiyakuCatalog(
            sourceID: source.id,
            series: [series, book],
            volumes: [volume, solo],
            libraries: [],
            seriesMemberships: [],
            volumeMemberships: []
        )
        try ProgressStore(database: db).saveProgress(
            ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 5, totalPages: 50),
            needsSync: false
        )

        // Each fetch lists its columns by hand, and a column it leaves out reads as nil without an error.
        let withSeries = try catalog.fetchVolumesWithSeries(volumeIDs: [volume.id])
        let standalone = try catalog.fetchStandaloneVolumes(for: [book], includeEPUB: true)
        let fetched: [(String, Volume?, Volume)] = [
            ("fetchVolume", try catalog.fetchVolume(id: volume.id), volume),
            ("fetchVolumes", try catalog.fetchVolumes(seriesID: series.id, includeEPUB: true).first, volume),
            ("fetchVolumesWithSeries", withSeries[volume.id]?.volume, volume),
            (
                "fetchContinueReading",
                try catalog.fetchContinueReading(limit: 10, sourceID: source.id, includeEPUB: true).first,
                volume
            ),
            ("fetchStandaloneVolumes", standalone[book.id], solo),
        ]
        for (name, found, expected) in fetched {
            #expect(found?.serverPlace == expected.serverPlace, "\(name)")
            #expect(found?.volumeEnd == expected.volumeEnd, "\(name)")
        }

        // Half a place is no place.
        for column in ["serverPlacePage", "serverPlacePercent"] {
            try catalog.upsertSeriesDetail(sourceID: source.id, series: series, volumes: [volume])
            try await db.dbQueue.write { db in
                try db.execute(sql: "UPDATE volumes SET \(column) = NULL WHERE id = ?", arguments: [volume.id])
            }
            let half = try #require(try catalog.fetchVolume(id: volume.id))
            #expect(half.serverPlace == nil, "\(column)")
            #expect(half.serverReadState == .inProgress, "\(column)")
        }

        // The end is written like the number: a volume that covers one number again loses it.
        var single = volume
        single.volumeEnd = nil
        try catalog.upsertCatalog(sourceID: source.id, series: [series], volumes: [single], pruneMissing: false)
        #expect(try catalog.fetchVolume(id: volume.id)?.volumeEnd == nil)
    }

    @Test func testServerPlaceFollowsTheReadStateThatWinsTheUpsert() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let source = Source(id: "src-1", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://taiyaku.example"))
        try catalog.upsertSources([source])
        let series = Series(id: "src-1:series:1", sourceID: source.id, title: "Series", volumeCount: 1, unreadCount: 1)
        let volumeID = "src-1:work:v1"
        let first = ServerPlace(page: 19, percent: 40)
        let second = ServerPlace(page: 30, percent: 63)

        func write(
            _ state: ServerReadState?,
            _ place: ServerPlace?,
            _ update: CatalogStore.VolumeServerReadStateUpdate
        ) throws {
            let volume = Volume(
                id: volumeID,
                sourceID: source.id,
                seriesID: series.id,
                title: "Vol 1",
                remoteWorkID: 42,
                serverReadState: state,
                serverPlace: place
            )
            try catalog.upsertCatalog(
                sourceID: source.id,
                series: [series],
                volumes: [volume],
                pruneMissing: false,
                volumeServerReadStateUpdate: update
            )
        }
        func expectStored(
            _ state: ServerReadState?,
            _ place: ServerPlace?,
            _ comment: Comment,
            sourceLocation: SourceLocation = #_sourceLocation
        ) throws {
            let stored = try #require(try catalog.fetchVolume(id: volumeID), sourceLocation: sourceLocation)
            #expect(stored.serverReadState == state, comment, sourceLocation: sourceLocation)
            #expect(stored.serverPlace == place, comment, sourceLocation: sourceLocation)
        }

        try write(nil, nil, .replaceFromServer)
        try write(.inProgress, first, .preserveExisting)
        try expectStored(.inProgress, first, "no stored state: the incoming state and its place")

        try write(.finished, second, .preserveExisting)
        try expectStored(.inProgress, first, "a stored state keeps its own place")

        try write(.inProgress, second, .replaceFromServer)
        try expectStored(.inProgress, second, "a refresh brings its place")

        try write(.inProgress, nil, .replaceFromServer)
        try expectStored(.inProgress, nil, "a refresh without a place takes the old one away")

        try write(.inProgress, first, .preserveExisting)
        try expectStored(.inProgress, nil, "a stored state without a place gets none from another refresh")

        try write(.inProgress, first, .replaceFromServer)
        try write(nil, nil, .replaceFromServer)
        try expectStored(nil, nil, "a refresh without a state takes the stored state and its place away")

        try write(.inProgress, first, .replaceFromServer)
        try catalog.upsertPendingLibraryMark(
            PendingLibraryMark(volumeID: volumeID, sourceID: source.id, remoteWorkID: 42, action: .unread)
        )
        try write(.finished, second, .replaceFromServer)
        try expectStored(.inProgress, first, "a queued mark keeps the stored state and its place")

        try catalog.setServerReadState(.unread, forVolumeID: volumeID)
        try write(.inProgress, second, .replaceFromServer)
        try expectStored(.unread, nil, "a queued mark keeps the stored state, which has no place")
    }

    @Test func testChangingOrClearingTheServerReadStateDropsItsPlace() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let source = Source(id: "src-1", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://taiyaku.example"))
        try catalog.upsertSources([source])
        let series = Series(id: "src-1:series:1", sourceID: source.id, title: "Series", volumeCount: 1, unreadCount: 1)
        let volume = Volume(
            id: "src-1:work:v1",
            sourceID: source.id,
            seriesID: series.id,
            title: "Vols 1-3",
            volumeNumber: 1,
            volumeEnd: 3,
            remoteWorkID: 42,
            serverReadState: .inProgress,
            serverPlace: ServerPlace(page: 19, percent: 40)
        )

        func placeColumns(after change: () throws -> Void) throws -> [Int?] {
            try catalog.upsertSeriesDetail(sourceID: source.id, series: series, volumes: [volume])
            #expect(try catalog.fetchVolume(id: volume.id)?.serverPlace == volume.serverPlace)
            try change()
            #expect(try catalog.fetchVolume(id: volume.id)?.volumeEnd == 3)
            return try db.dbQueue.read { db in
                let row = try #require(try Row.fetchOne(
                    db,
                    sql: "SELECT serverPlacePage, serverPlacePercent FROM volumes WHERE id = ?",
                    arguments: [volume.id]
                ))
                return [row["serverPlacePage"], row["serverPlacePercent"]]
            }
        }

        // The state can stay the same and the place still goes: it came with the server's earlier answer.
        #expect(try placeColumns { try catalog.setServerReadState(.inProgress, forVolumeID: volume.id) } == [nil, nil])
        for clearsWorkIDs in [false, true] {
            let columns = try placeColumns {
                try catalog.clearServerReadState(forSourceID: source.id, clearRemoteWorkIDs: clearsWorkIDs)
            }
            #expect(columns == [nil, nil], "clearRemoteWorkIDs: \(clearsWorkIDs)")
        }
    }

    @Test func testCopiesOfAVolumeKeepItsEndAndServerPlace() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let source = Source(id: "opds-1", kind: .opds, name: "OPDS", baseURL: URL(string: "https://opds.example"))
        try catalog.upsertSources([source])
        let series = Series(id: "opds-1:series:1", sourceID: source.id, title: "Series", volumeCount: 2, unreadCount: 2)
        let listed = Volume(
            id: "opds-1:vol:listed",
            sourceID: source.id,
            seriesID: series.id,
            title: "Vols 1-3",
            volumeNumber: 1,
            volumeEnd: 3,
            remoteWorkID: 42,
            serverReadState: .inProgress,
            serverPlace: ServerPlace(page: 19, percent: 40)
        )

        let renamed = listed.named("opds-1:vol:renamed")
        #expect(renamed.id == "opds-1:vol:renamed")
        #expect(renamed.volumeEnd == 3)
        #expect(renamed.remoteWorkID == 42)
        #expect(renamed.serverReadState == .inProgress)
        #expect(renamed.serverPlace == listed.serverPlace)

        // The volume with the download is kept, and takes its number and end from the one the catalog lists.
        let downloaded = Volume(id: "opds-1:vol:downloaded", sourceID: source.id, seriesID: series.id, title: "Old", volumeNumber: 7)
        try catalog.upsertCatalog(sourceID: source.id, series: [series], volumes: [listed, downloaded])
        let join = try #require(VolumeJoin(
            DuplicateVolume(listedID: listed.id, otherID: downloaded.id),
            listedDownload: .remote,
            otherDownload: .completed(localPath: "v7.cbz", byteSize: 1),
            openVolumeIDs: []
        ))
        try catalog.join([join])
        let kept = try #require(try catalog.fetchVolume(id: downloaded.id))
        #expect(kept.volumeNumber == 1)
        #expect(kept.volumeEnd == 3)
    }

    @Test func testV18MigrationAddsTheMissingVolumeColumnsAndKeepsRows() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v18-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let columns = ["volumeEnd", "serverPlacePage", "serverPlacePercent"]
        let source = Source(id: "src-1", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://taiyaku.example"))
        let series = Series(id: "src-1:series:1", sourceID: source.id, title: "Series", volumeCount: 1, unreadCount: 1)
        let volume = Volume(
            id: "src-1:work:v1",
            sourceID: source.id,
            seriesID: series.id,
            title: "Vol 1",
            volumeNumber: 1,
            serverReadState: .inProgress
        )

        // A database can already have any one of the columns; adding it twice would fail the migration.
        for present in [nil] + columns.map(Optional.some) {
            let dbURL = tempDir.appendingPathComponent("pre-v18-\(present ?? "none").sqlite")
            do {
                let db = try DatabaseManager.onDisk(url: dbURL)
                let catalog = CatalogStore(database: db)
                try catalog.upsertSources([source])
                try catalog.upsertCatalog(sourceID: source.id, series: [series], volumes: [volume])
                try db.dbQueue.write { db in
                    for column in columns where column != present {
                        try db.execute(sql: "ALTER TABLE volumes DROP COLUMN \(column)")
                    }
                    try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v18_server_place'")
                }
            }

            let migrated = try DatabaseManager.onDisk(url: dbURL)
            let names = Set(try migrated.dbQueue.read { db in try db.columns(in: "volumes").map(\.name) })
            #expect(names.isSuperset(of: columns))
            let stored = try #require(try CatalogStore(database: migrated).fetchVolume(id: volume.id))
            #expect(stored.volumeNumber == 1)
            #expect(stored.serverReadState == .inProgress)
            #expect(stored.serverPlace == nil)
            #expect(stored.volumeEnd == nil)
        }
    }

    @Test func testPendingLibraryMarksCRUDLastWriteWinsConditionalDeleteAndSourceCleanup() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)

        let srcA = Source(id: "src-a", kind: .taiyaku, name: "A", baseURL: URL(string: "https://a.example"))
        let srcB = Source(id: "src-b", kind: .taiyaku, name: "B", baseURL: URL(string: "https://b.example"))
        try catalog.upsertSources([srcA, srcB])

        let serA = Series(id: "src-a:series:1", sourceID: srcA.id, title: "A1")
        let serB = Series(id: "src-b:series:1", sourceID: srcB.id, title: "B1")
        let volA1 = Volume(id: "src-a:work:1", sourceID: srcA.id, seriesID: serA.id, title: "A1", remoteWorkID: 1, serverReadState: .finished)
        let volA2 = Volume(id: "src-a:work:2", sourceID: srcA.id, seriesID: serA.id, title: "A2", remoteWorkID: 2, serverReadState: .unread)
        let volB1 = Volume(id: "src-b:work:1", sourceID: srcB.id, seriesID: serB.id, title: "B1", remoteWorkID: 10, serverReadState: .finished)
        try catalog.upsertCatalog(sourceID: srcA.id, series: [serA], volumes: [volA1, volA2])
        try catalog.upsertCatalog(sourceID: srcB.id, series: [serB], volumes: [volB1])

        let t1 = Date(timeIntervalSince1970: 1_700_000_000.123456)
        let t2 = Date(timeIntervalSince1970: 1_700_000_005.0)
        let t3 = Date(timeIntervalSince1970: 1_700_000_010.0)

        // Last-write-wins collapses .read -> .unread for the same volumeID.
        try catalog.upsertPendingLibraryMark(
            PendingLibraryMark(volumeID: volA1.id, sourceID: srcA.id, remoteWorkID: 1, action: .read, updatedAt: t1)
        )
        try catalog.upsertPendingLibraryMark(
            PendingLibraryMark(volumeID: volA1.id, sourceID: srcA.id, remoteWorkID: 1, action: .unread, updatedAt: t2)
        )
        try catalog.upsertPendingLibraryMark(
            PendingLibraryMark(volumeID: volA2.id, sourceID: srcA.id, remoteWorkID: 2, action: .read, updatedAt: t1)
        )
        try catalog.upsertPendingLibraryMark(
            PendingLibraryMark(volumeID: "src-a:work:orphan", sourceID: srcA.id, remoteWorkID: 999, action: .read, updatedAt: t3)
        )
        try catalog.upsertPendingLibraryMark(
            PendingLibraryMark(volumeID: volB1.id, sourceID: srcB.id, remoteWorkID: 10, action: .read, updatedAt: t1)
        )

        #expect(try catalog.hasPendingLibraryMark(volumeID: volA1.id) == true)
        #expect(try catalog.fetchSeriesIDsWithPendingLibraryMarks(sourceID: srcA.id) == [serA.id])

        // Ordered by updatedAt ASC, volumeID ASC.
        let marksA = try catalog.fetchPendingLibraryMarks(sourceID: srcA.id)
        #expect(marksA.map(\.volumeID) == [volA2.id, volA1.id, "src-a:work:orphan"])
        #expect(marksA[1].action == .unread)

        // Conditional delete with older timestamp leaves newer row intact.
        #expect(try catalog.deletePendingLibraryMark(volumeID: volA1.id, ifUpdatedAtAtMost: t1) == false)
        #expect(try catalog.fetchPendingLibraryMark(volumeID: volA1.id)?.action == .unread)

        // Conditional delete with onlyAction: .read leaves .unread intact, but deletes .read.
        #expect(try catalog.deletePendingLibraryMark(volumeID: volA1.id, onlyAction: .read) == false)
        #expect(try catalog.fetchPendingLibraryMark(volumeID: volA1.id)?.action == .unread)
        #expect(try catalog.deletePendingLibraryMark(volumeID: volA2.id, ifUpdatedAtAtMost: t1, onlyAction: .read) == true)
        #expect(try catalog.hasPendingLibraryMark(volumeID: volA2.id) == false)

        // Matching timestamp (including IEEE-754 microsecond round-trip) deletes.
        #expect(try catalog.deletePendingLibraryMark(volumeID: volA1.id, ifUpdatedAtAtMost: t2) == true)
        #expect(try catalog.hasPendingLibraryMark(volumeID: volA1.id) == false)

        // clearServerReadState keeps remoteWorkIDs when clearRemoteWorkIDs == false, wipes both when true.
        try catalog.clearServerReadState(forSourceID: srcA.id, clearRemoteWorkIDs: false)
        let afterCredChange = try #require(try catalog.fetchVolume(id: volA1.id))
        #expect(afterCredChange.serverReadState == nil)
        #expect(afterCredChange.remoteWorkID == 1)

        try catalog.setServerReadState(.finished, forVolumeID: volA1.id)
        try catalog.clearServerReadState(forSourceID: srcA.id, clearRemoteWorkIDs: true)
        let afterURLChange = try #require(try catalog.fetchVolume(id: volA1.id))
        #expect(afterURLChange.serverReadState == nil)
        #expect(afterURLChange.remoteWorkID == nil)
        // Source B untouched.
        let untouchedB = try #require(try catalog.fetchVolume(id: volB1.id))
        #expect(untouchedB.serverReadState == .finished)
        #expect(untouchedB.remoteWorkID == 10)

        // deleteSource removes pending marks for srcA (including orphan row without a volume) and preserves srcB.
        try catalog.deleteSource(id: srcA.id)
        #expect(try catalog.fetchPendingLibraryMarks(sourceID: srcA.id).isEmpty)
        #expect(try catalog.fetchPendingLibraryMarks(sourceID: srcB.id).count == 1)

        // clearPendingLibraryMarks clears remaining source B marks.
        try catalog.clearPendingLibraryMarks(sourceID: srcB.id)
        #expect(try catalog.fetchPendingLibraryMarks(sourceID: srcB.id).isEmpty)
    }

    @Test func testRecalculateSeriesCountsUsesServerReadStateAcrossAllBranches() async throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)

        let source = Source(id: "src-1", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://taiyaku.example"))
        try catalog.upsertSources([source])

        // 1. Standalone .book branch
        let bookLib = TaiyakuLibrary(id: "src-1:library:1", sourceID: source.id, remoteID: 1, name: "Books", scanned: true, sortOrder: 0)
        let bookSeries = Series(
            id: "src-1:unfiled:novel",
            sourceID: source.id,
            title: "Novel",
            volumeCount: 1,
            unreadCount: 1,
            itemKind: .book,
            standaloneVolumeID: "src-1:work:novel"
        )
        let bookVolume = Volume(
            id: "src-1:work:novel",
            sourceID: source.id,
            seriesID: bookSeries.id,
            title: "Novel",
            remoteWorkID: 50,
            serverReadState: .finished
        )
        let bookMembership = TaiyakuLibrarySeriesMembership(
            libraryID: bookLib.id,
            seriesID: bookSeries.id,
            sourceID: source.id,
            volumeCount: 1,
            editionCount: 1,
            unreadCount: 1,
            sortOrder: 0
        )

        // 2. No-library series branch
        let plainSeries = Series(id: "src-1:series:plain", sourceID: source.id, title: "Plain", volumeCount: 3, unreadCount: 3)
        let p1 = Volume(id: "src-1:work:p1", sourceID: source.id, seriesID: plainSeries.id, title: "P1", remoteWorkID: 11, serverReadState: .finished)
        let p2 = Volume(id: "src-1:work:p2", sourceID: source.id, seriesID: plainSeries.id, title: "P2", remoteWorkID: 12, serverReadState: .finished)
        let p3 = Volume(id: "src-1:work:p3", sourceID: source.id, seriesID: plainSeries.id, title: "P3", remoteWorkID: 13, serverReadState: .unread)

        // 3. Multi-library partial hydration branch
        let libA = TaiyakuLibrary(id: "src-1:library:10", sourceID: source.id, remoteID: 10, name: "Lib A", scanned: true, sortOrder: 1)
        let libB = TaiyakuLibrary(id: "src-1:library:20", sourceID: source.id, remoteID: 20, name: "Lib B", scanned: true, sortOrder: 2)
        let multiSeries = Series(id: "src-1:series:multi", sourceID: source.id, title: "Multi", volumeCount: 5, unreadCount: 5)
        let m1 = Volume(id: "src-1:work:m1", sourceID: source.id, seriesID: multiSeries.id, title: "M1", remoteWorkID: 21, serverReadState: .finished)
        let m2 = Volume(id: "src-1:work:m2", sourceID: source.id, seriesID: multiSeries.id, title: "M2", remoteWorkID: 22, serverReadState: .unread)

        try await catalog.upsertTaiyakuCatalog(
            sourceID: source.id,
            series: [bookSeries, plainSeries, multiSeries],
            volumes: [bookVolume, p1, p2, p3, m1, m2],
            libraries: [bookLib, libA, libB],
            seriesMemberships: [
                bookMembership,
                TaiyakuLibrarySeriesMembership(libraryID: libA.id, seriesID: multiSeries.id, sourceID: source.id, volumeCount: 2, editionCount: 1, unreadCount: 2, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libB.id, seriesID: multiSeries.id, sourceID: source.id, volumeCount: 3, editionCount: 1, unreadCount: 2, sortOrder: 0),
            ],
            volumeMemberships: [
                TaiyakuLibraryVolumeMembership(libraryID: libA.id, volumeID: m1.id, sourceID: source.id),
                TaiyakuLibraryVolumeMembership(libraryID: libA.id, volumeID: m2.id, sourceID: source.id),
            ]
        )

        // Standalone .book: serverReadState == .finished with no local progress -> unreadCount == 0.
        try catalog.recalculateUnreadCount(seriesID: bookSeries.id)
        let bookRowFinished = try #require(try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true).first(where: { $0.id == bookSeries.id }))
        #expect(bookRowFinished.unreadCount == 0)
        let bookLibRowFinished = try #require(try catalog.fetchSeries(sourceID: source.id, taiyakuLibraryID: bookLib.id, includeEPUBOnly: true).first(where: { $0.id == bookSeries.id }))
        #expect(bookLibRowFinished.unreadCount == 0)

        // Local incomplete progress overrides serverReadState == .finished on standalone book -> unreadCount == 1.
        try progressStore.saveProgress(
            ReadingProgress(volumeID: bookVolume.id, editionKey: "raw", pageIndex: 3, totalPages: 20, isCompleted: false),
            needsSync: true
        )
        try catalog.recalculateUnreadCount(seriesID: bookSeries.id)
        let bookRowReopened = try #require(try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true).first(where: { $0.id == bookSeries.id }))
        #expect(bookRowReopened.unreadCount == 1)

        // Plain series: p1 server-finished (no local progress), p2 local incomplete (overrides .finished), p3 unread -> 2.
        try progressStore.saveProgress(
            ReadingProgress(volumeID: p2.id, editionKey: "raw", pageIndex: 1, totalPages: 50, isCompleted: false),
            needsSync: false
        )
        try catalog.recalculateUnreadCount(seriesID: plainSeries.id)
        let plainRow = try #require(try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true).first(where: { $0.id == plainSeries.id }))
        #expect(plainRow.unreadCount == 2)

        // Multi-library partial hydration: Lib A has m1 (.finished) + m2 (.unread) -> 1; Lib B unhydrated -> 2; total -> 3.
        try catalog.recalculateUnreadCount(seriesID: multiSeries.id)
        let multiGlobal = try #require(try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true).first(where: { $0.id == multiSeries.id }))
        #expect(multiGlobal.unreadCount == 3)
        let multiLibA = try #require(try catalog.fetchSeries(sourceID: source.id, taiyakuLibraryID: libA.id, includeEPUBOnly: true).first(where: { $0.id == multiSeries.id }))
        #expect(multiLibA.unreadCount == 1)
        let multiLibB = try #require(try catalog.fetchSeries(sourceID: source.id, taiyakuLibraryID: libB.id, includeEPUBOnly: true).first(where: { $0.id == multiSeries.id }))
        #expect(multiLibB.unreadCount == 2)
    }

    @Test func testProgressStoreReconcileServerReadStatesAndPruneEditions() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)

        let source = Source(id: "src-1", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://taiyaku.example"))
        try catalog.upsertSources([source])
        let series = Series(id: "src-1:series:1", sourceID: source.id, title: "S")
        let volumes = ["v-fin-clean", "v-fin-dirty", "v-unread-clean", "v-unread-dirty", "v-pending", "v-inprog", "v-prune", "v-clear"].map {
            Volume(id: $0, sourceID: source.id, seriesID: series.id, title: $0)
        }
        try catalog.upsertCatalog(sourceID: source.id, series: [series], volumes: volumes)

        func seedO916State(volumeID: String) throws {
            try progressStore.recordServerPositionKnown(
                volumeID: volumeID,
                sourceID: source.id,
                editionKey: "raw",
                saveID: "s1",
                seqFloor: 1
            )
            try progressStore.recordServerClearKnown(
                volumeID: volumeID,
                sourceID: source.id,
                clearID: "c-keep",
                seqFloor: 1
            )
            try progressStore.savePendingOffer(
                PendingPositionOffer(
                    volumeID: volumeID,
                    sourceID: source.id,
                    refusedEditionKey: "raw",
                    offeredPosition: ReadingProgress(
                        volumeID: volumeID,
                        editionKey: "en",
                        pageIndex: 4,
                        totalPages: 100,
                        isCompleted: false
                    ),
                    offeredSaveID: "s2",
                    answerPositions: []
                )
            )
            try progressStore.saveEditionLayouts(
                ["raw": PersistedEditionLayout(isRTL: true, members: [], spreads: [], isBook: false)],
                volumeID: volumeID,
                sourceID: source.id
            )
        }

        // 1. .finished with only synced rows: deletes isCompleted == 0, keeps isCompleted == 1 (with bookLocator), clears O916 state, creates no synthetic row.
        let locator = BookLocator(chapterIndex: 9, chapterProgress: 1.0, bookProgress: 1.0)
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-fin-clean", editionKey: "raw", pageIndex: 10, totalPages: 100, isCompleted: false),
            needsSync: false
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-fin-clean", editionKey: "epub", pageIndex: 99, totalPages: 100, isCompleted: true, bookLocator: locator),
            needsSync: false
        )
        try seedO916State(volumeID: "v-fin-clean")

        // 2. .finished with an unsynced row: keeps needsSync == 1 row AND O916 state intact.
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-fin-dirty", editionKey: "raw", pageIndex: 12, totalPages: 100, isCompleted: false),
            needsSync: true
        )
        try seedO916State(volumeID: "v-fin-dirty")

        // 3. .unread with only synced rows (completed + incomplete across editions): deletes all, clears O916 state.
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-unread-clean", editionKey: "raw", pageIndex: 10, totalPages: 100, isCompleted: false),
            needsSync: false
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-unread-clean", editionKey: "en", pageIndex: 99, totalPages: 100, isCompleted: true),
            needsSync: false
        )
        try seedO916State(volumeID: "v-unread-clean")

        // 4. .unread with synced + unsynced rows: deletes synced row, preserves unsynced row and O916 state.
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-unread-dirty", editionKey: "en", pageIndex: 99, totalPages: 100, isCompleted: true),
            needsSync: false
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-unread-dirty", editionKey: "raw", pageIndex: 20, totalPages: 100, isCompleted: false),
            needsSync: true
        )
        try seedO916State(volumeID: "v-unread-dirty")

        // 5. Pending library mark skips reconciliation completely.
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-pending", editionKey: "raw", pageIndex: 15, totalPages: 100, isCompleted: false),
            needsSync: false
        )
        try seedO916State(volumeID: "v-pending")
        try catalog.upsertPendingLibraryMark(
            PendingLibraryMark(volumeID: "v-pending", sourceID: source.id, remoteWorkID: 7, action: .read)
        )

        // 6. .inProgress / nil leaves rows and O916 state untouched.
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-inprog", editionKey: "raw", pageIndex: 5, totalPages: 100, isCompleted: false),
            needsSync: false
        )
        try seedO916State(volumeID: "v-inprog")

        let delta = try progressStore.reconcileServerReadStates([
            ("v-fin-clean", .finished),
            ("v-fin-dirty", .finished),
            ("v-unread-clean", .unread),
            ("v-unread-dirty", .unread),
            ("v-pending", .unread),
            ("v-inprog", .inProgress),
            ("v-inprog", nil),
        ])

        #expect(delta.changedVolumeIDs == ["v-fin-clean", "v-unread-clean", "v-unread-dirty"])
        #expect(delta.deletedEditions.map { "\($0.volumeID):\($0.editionKey)" } == [
            "v-fin-clean:raw",
            "v-unread-clean:en",
            "v-unread-clean:raw",
            "v-unread-dirty:en",
        ])

        // v-fin-clean: raw deleted, epub completed preserved with bookLocator, O916 cleared, layouts kept.
        let finCleanRows = try progressStore.fetchProgress(volumeID: "v-fin-clean")
        #expect(finCleanRows.count == 1)
        #expect(finCleanRows[0].editionKey == "epub")
        #expect(finCleanRows[0].bookLocator == locator)
        #expect(try progressStore.buildTurnKnew(volumeID: "v-fin-clean").isEmpty)
        #expect(try progressStore.fetchPendingOffers(volumeID: "v-fin-clean").isEmpty)
        #expect(try progressStore.fetchKnownClear(volumeID: "v-fin-clean") == "c-keep")
        #expect(try progressStore.fetchEditionLayout(volumeID: "v-fin-clean", editionKey: "raw") != nil)

        // v-fin-dirty: unsynced row and O916 state intact.
        #expect(try progressStore.fetchProgress(volumeID: "v-fin-dirty").count == 1)
        #expect(try progressStore.buildTurnKnew(volumeID: "v-fin-dirty") == ["raw": ["s1"]])
        #expect(try progressStore.fetchPendingOffers(volumeID: "v-fin-dirty").count == 1)

        // v-unread-clean: all rows deleted, O916 cleared, known clear preserved.
        #expect(try progressStore.fetchProgress(volumeID: "v-unread-clean").isEmpty)
        #expect(try progressStore.buildTurnKnew(volumeID: "v-unread-clean").isEmpty)
        #expect(try progressStore.fetchPendingOffers(volumeID: "v-unread-clean").isEmpty)
        #expect(try progressStore.fetchKnownClear(volumeID: "v-unread-clean") == "c-keep")

        // v-unread-dirty: synced en deleted, unsynced raw and O916 state intact.
        let unreadDirtyRows = try progressStore.fetchProgress(volumeID: "v-unread-dirty")
        #expect(unreadDirtyRows.map(\.editionKey) == ["raw"])
        #expect(try progressStore.buildTurnKnew(volumeID: "v-unread-dirty") == ["raw": ["s1"]])
        #expect(try progressStore.fetchPendingOffers(volumeID: "v-unread-dirty").count == 1)

        // v-pending: skipped completely.
        #expect(try progressStore.fetchProgress(volumeID: "v-pending").count == 1)
        #expect(try progressStore.buildTurnKnew(volumeID: "v-pending") == ["raw": ["s1"]])
        #expect(try progressStore.fetchPendingOffers(volumeID: "v-pending").count == 1)

        // v-inprog: untouched.
        #expect(try progressStore.fetchProgress(volumeID: "v-inprog").count == 1)
        #expect(try progressStore.buildTurnKnew(volumeID: "v-inprog") == ["raw": ["s1"]])

        // 7. pruneSyncedEditions: deletes only needsSync == 0 in sidecarEditionKeys - remoteEditionKeys.
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-prune", editionKey: "raw", pageIndex: 10, totalPages: 100, isCompleted: false),
            needsSync: false
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-prune", editionKey: "en", pageIndex: 20, totalPages: 100, isCompleted: false),
            needsSync: false
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-prune", editionKey: "fr", pageIndex: 30, totalPages: 100, isCompleted: false),
            needsSync: true
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-prune", editionKey: "outside-sidecar", pageIndex: 40, totalPages: 100, isCompleted: false),
            needsSync: false
        )
        let pruned = try progressStore.pruneSyncedEditions(
            volumeID: "v-prune",
            inSidecarEditions: ["raw", "en", "fr"],
            absentFromRemoteEditions: ["raw"]
        )
        #expect(pruned == ["en"])
        #expect(Set(try progressStore.fetchProgress(volumeID: "v-prune").map(\.editionKey)) == ["raw", "fr", "outside-sidecar"])

        // 8. deleteAllProgress & clearCheckedSaveState(forVolumeID:)
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-clear", editionKey: "raw", pageIndex: 1, totalPages: 10, isCompleted: false),
            needsSync: false
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "v-clear", editionKey: "en", pageIndex: 9, totalPages: 10, isCompleted: true),
            needsSync: true
        )
        try seedO916State(volumeID: "v-clear")

        try progressStore.deleteAllProgress(volumeID: "v-clear")
        #expect(try progressStore.fetchProgress(volumeID: "v-clear").isEmpty)

        try progressStore.clearCheckedSaveState(forVolumeID: "v-clear")
        #expect(try progressStore.buildTurnKnew(volumeID: "v-clear").isEmpty)
        #expect(try progressStore.fetchPendingOffers(volumeID: "v-clear").isEmpty)
        #expect(try progressStore.fetchKnownClear(volumeID: "v-clear") == "c-keep")
        #expect(try progressStore.fetchEditionLayout(volumeID: "v-clear", editionKey: "raw") != nil)
    }
}
