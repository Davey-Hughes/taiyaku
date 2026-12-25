import Foundation
import SQLite3
import Testing
@testable import CoreModels
@testable import Storage

@Suite("DirectionIdentityStorageTests")
struct DirectionIdentityStorageTests {
    @Test func directionMembershipIsSeriesWide() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)

        let sourceA = Source(
            id: "tyk-a",
            kind: .taiyaku,
            name: "Primary",
            baseURL: URL(string: "https://a.taiyaku.example")
        )
        let sourceB = Source(
            id: "tyk-b",
            kind: .taiyaku,
            name: "Secondary",
            baseURL: URL(string: "https://b.taiyaku.example")
        )
        try catalog.upsertSources([sourceA, sourceB])

        let seriesID = "tyk-a:series:10"
        let unfiledSeriesID = "tyk-a:unfiled:one-shot"
        let series = Series(
            id: seriesID,
            sourceID: sourceA.id,
            title: "Shared Series",
            volumeCount: 2,
            unreadCount: 2,
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        let unfiledSeries = Series(
            id: unfiledSeriesID,
            sourceID: sourceA.id,
            title: "One Shot",
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 1_000),
            itemKind: .book,
            standaloneVolumeID: "tyk-a:work:one-shot"
        )
        let vol1 = Volume(
            id: "tyk-a:work:vol-1",
            sourceID: sourceA.id,
            seriesID: seriesID,
            title: "Vol 1",
            volumeNumber: 1,
            mediaKind: .comic
        )
        let vol2 = Volume(
            id: "tyk-a:work:vol-2",
            sourceID: sourceA.id,
            seriesID: seriesID,
            title: "Vol 2",
            volumeNumber: 2,
            mediaKind: .comic
        )
        let unfiledVol = Volume(
            id: "tyk-a:work:one-shot",
            sourceID: sourceA.id,
            seriesID: unfiledSeriesID,
            title: "One Shot",
            mediaKind: .comic
        )
        try catalog.upsertCatalog(
            sourceID: sourceA.id,
            series: [series, unfiledSeries],
            volumes: [vol1, vol2, unfiledVol],
            editions: []
        )

        let lib1 = TaiyakuLibrary(
            id: "tyk-a:library:1",
            sourceID: sourceA.id,
            remoteID: 1,
            name: "Manga",
            scanned: true,
            sortOrder: 0
        )
        let lib2 = TaiyakuLibrary(
            id: "tyk-a:library:2",
            sourceID: sourceA.id,
            remoteID: 2,
            name: "Western",
            scanned: true,
            sortOrder: 1
        )
        try catalog.upsertTaiyakuLibraries(
            sourceID: sourceA.id,
            libraries: [lib1, lib2],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(
                    libraryID: lib1.id,
                    seriesID: seriesID,
                    sourceID: sourceA.id,
                    volumeCount: 1,
                    unreadCount: 1,
                    sortOrder: 0
                ),
                TaiyakuLibrarySeriesMembership(
                    libraryID: lib2.id,
                    seriesID: seriesID,
                    sourceID: sourceA.id,
                    volumeCount: 1,
                    unreadCount: 1,
                    sortOrder: 0
                ),
                TaiyakuLibrarySeriesMembership(
                    libraryID: lib2.id,
                    seriesID: unfiledSeriesID,
                    sourceID: sourceA.id,
                    volumeCount: 1,
                    unreadCount: 1,
                    sortOrder: 1
                ),
            ],
            volumeMemberships: [
                TaiyakuLibraryVolumeMembership(libraryID: lib1.id, volumeID: vol1.id, sourceID: sourceA.id),
                TaiyakuLibraryVolumeMembership(libraryID: lib2.id, volumeID: vol2.id, sourceID: sourceA.id),
                TaiyakuLibraryVolumeMembership(libraryID: lib2.id, volumeID: unfiledVol.id, sourceID: sourceA.id),
            ]
        )

        #expect(try catalog.libraryRemoteIDs(holdingSeriesID: seriesID, sourceID: sourceA.id) == Set([1, 2]))
        #expect(try catalog.libraryRemoteIDs(holdingSeriesID: unfiledSeriesID, sourceID: sourceA.id) == Set([2]))
        #expect(try catalog.libraryRemoteIDs(holdingSeriesID: seriesID, sourceID: sourceB.id).isEmpty)

        // A library-scoped series detail refresh must keep series-wide memberships intact.
        try catalog.upsertSeriesDetail(
            sourceID: sourceA.id,
            series: series,
            volumes: [vol1],
            editions: [],
            taiyakuLibraryID: lib1.id
        )
        #expect(try catalog.libraryRemoteIDs(holdingSeriesID: seriesID, sourceID: sourceA.id) == Set([1, 2]))
    }

    @Test func directionDownloadV7MigrationAndPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v8-direction-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("v7.sqlite")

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

            CREATE TABLE sources (id TEXT NOT NULL PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, baseURL TEXT, authRef TEXT);
            CREATE TABLE series (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, title TEXT NOT NULL, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, unreadCount INTEGER NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, itemKind TEXT NOT NULL DEFAULT 'series', editionCount INTEGER NOT NULL DEFAULT 1, standaloneVolumeID TEXT, author TEXT);
            CREATE TABLE volumes (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, title TEXT NOT NULL, volumeNumber DOUBLE, coverURL TEXT, mediaKind TEXT NOT NULL, author TEXT);
            CREATE TABLE editions (id TEXT NOT NULL PRIMARY KEY, volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE, editionKey TEXT NOT NULL, label TEXT NOT NULL, pageCount INTEGER NOT NULL, isDefault BOOLEAN NOT NULL, mediaKind TEXT NOT NULL, remoteURL TEXT, streamMetadata BLOB);
            CREATE TABLE reading_progress (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, pageIndex INTEGER NOT NULL, totalPages INTEGER NOT NULL, isCompleted BOOLEAN NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, needsSync BOOLEAN NOT NULL DEFAULT 0, bookLocator BLOB, PRIMARY KEY (volumeID, editionKey));
            CREATE TABLE downloads (sourceID TEXT NOT NULL, volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, remoteURL TEXT, stateKind TEXT NOT NULL, bytesReceived INTEGER NOT NULL DEFAULT 0, totalBytes INTEGER, localPath TEXT, byteSize INTEGER NOT NULL DEFAULT 0, errorReason TEXT, updatedAt DOUBLE NOT NULL, PRIMARY KEY (sourceID, volumeID, editionKey));
            CREATE TABLE regroup_breakpoints (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, breakpointsJSON TEXT NOT NULL, updatedAt DOUBLE NOT NULL, PRIMARY KEY (volumeID, editionKey));
            CREATE TABLE taiyaku_libraries (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, remoteID INTEGER NOT NULL, name TEXT NOT NULL, scanned BOOLEAN NOT NULL DEFAULT 0, sortOrder INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE taiyaku_library_series (libraryID TEXT NOT NULL REFERENCES taiyaku_libraries(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, editionCount INTEGER NOT NULL DEFAULT 1, unreadCount INTEGER NOT NULL DEFAULT 0, sortOrder INTEGER NOT NULL DEFAULT 0, author TEXT, PRIMARY KEY (libraryID, seriesID));
            CREATE TABLE taiyaku_library_volumes (libraryID TEXT NOT NULL REFERENCES taiyaku_libraries(id) ON DELETE CASCADE, volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, author TEXT, hasAuthorProjection BOOLEAN NOT NULL DEFAULT 0, PRIMARY KEY (libraryID, volumeID));

            INSERT INTO downloads VALUES ('tyk-1', 'tyk-1:work:legacy-vol', 'en', 'https://taiyaku.example/api/works/legacy-vol/en/download', 'completed', 512, 512, '/tmp/legacy.cbz', 512, NULL, 1000);
            """
            #expect(sqlite3_exec(dbPtr, setupSQL, nil, nil, nil) == SQLITE_OK)
        }

        let context = DirectionContext(target: .series(42), libraries: [.library(1), .library(2)])

        do {
            let db = try DatabaseManager.onDisk(url: dbURL)
            let downloadStore = DownloadStore(database: db)

            let legacy = try #require(
                try downloadStore.fetchDownload(
                    sourceID: "tyk-1",
                    volumeID: "tyk-1:work:legacy-vol",
                    editionKey: "en"
                )
            )
            #expect(legacy.directionContext == nil)

            try downloadStore.enqueue(
                sourceID: "tyk-1",
                volumeID: "tyk-1:work:new-vol",
                editionKey: "jp",
                remoteURL: URL(string: "https://taiyaku.example/api/works/new-vol/jp/download"),
                directionContext: context
            )
            try downloadStore.updateState(
                sourceID: "tyk-1",
                volumeID: "tyk-1:work:new-vol",
                editionKey: "jp",
                state: .completed(localPath: "/tmp/new.cbz", byteSize: 1_024)
            )
            // Re-enqueueing with nil context preserves the stored context.
            try downloadStore.enqueue(
                sourceID: "tyk-1",
                volumeID: "tyk-1:work:new-vol",
                editionKey: "jp",
                remoteURL: nil,
                directionContext: nil
            )

            let backfilled = DirectionContext(target: .work(slug: "legacy-vol"), libraries: [.library(3)])
            try downloadStore.updateDirectionContexts([
                (sourceID: "tyk-1", volumeID: "tyk-1:work:legacy-vol", editionKey: "en", directionContext: backfilled),
            ])
        }

        // Reopen on disk to verify persistence across app relaunch.
        do {
            let reopened = try DatabaseManager.onDisk(url: dbURL)
            let downloadStore = DownloadStore(database: reopened)

            let persistedNew = try #require(
                try downloadStore.fetchDownload(
                    sourceID: "tyk-1",
                    volumeID: "tyk-1:work:new-vol",
                    editionKey: "jp"
                )
            )
            #expect(persistedNew.directionContext == context)

            let persistedLegacy = try #require(
                try downloadStore.fetchDownload(
                    sourceID: "tyk-1",
                    volumeID: "tyk-1:work:legacy-vol",
                    editionKey: "en"
                )
            )
            #expect(
                persistedLegacy.directionContext
                    == DirectionContext(target: .work(slug: "legacy-vol"), libraries: [.library(3)])
            )

            // Targeted lookup returns only a row matching (sourceID, volumeID) with non-nil directionContext.
            try downloadStore.enqueue(
                sourceID: "tyk-1",
                volumeID: "tyk-1:work:no-context",
                editionKey: "jp",
                remoteURL: nil,
                directionContext: nil
            )
            let targeted = try #require(
                try downloadStore.fetchDownloadWithDirectionContext(
                    sourceID: "tyk-1",
                    volumeID: "tyk-1:work:new-vol"
                )
            )
            #expect(targeted.editionKey == "jp")
            #expect(targeted.directionContext == context)
            #expect(
                try downloadStore.fetchDownloadWithDirectionContext(
                    sourceID: "tyk-1",
                    volumeID: "tyk-1:work:no-context"
                ) == nil
            )
            #expect(
                try downloadStore.fetchDownloadWithDirectionContext(
                    sourceID: "tyk-other",
                    volumeID: "tyk-1:work:new-vol"
                ) == nil
            )
        }
    }
}
