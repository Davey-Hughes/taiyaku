import Foundation
import SQLite3
import Testing
@testable import CoreModels
@testable import Storage

struct StorageTests {
    @Test func testCatalogUpsertAndContinueReadingOrder() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)

        let source = Source(
            id: "src-1",
            kind: .taiyaku,
            name: "Home Server",
            baseURL: URL(string: "https://taiyaku.example.com")
        )
        try catalog.upsertSources([source])

        let series1 = Series(
            id: "ser-1",
            sourceID: source.id,
            title: "Yotsuba&!",
            volumeCount: 2,
            unreadCount: 2,
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        let vol1 = Volume(
            id: "vol-1",
            sourceID: source.id,
            seriesID: series1.id,
            title: "Volume 1",
            volumeNumber: 1,
            mediaKind: .comic
        )
        let vol2 = Volume(
            id: "vol-2",
            sourceID: source.id,
            seriesID: series1.id,
            title: "Volume 2",
            volumeNumber: 2,
            mediaKind: .comic
        )
        let ed1 = Edition(
            id: "ed-1",
            key: "raw",
            label: "Japanese Edition",
            pageCount: 192,
            isDefault: true,
            mediaKind: .comic,
            volumeID: vol1.id,
            remoteURL: URL(string: "https://taiyaku.example.com/api/works/vol-1/raw/download")
        )
        let ed2 = Edition(
            id: "ed-2",
            key: "en",
            label: "English",
            pageCount: 190,
            isDefault: true,
            mediaKind: .comic,
            volumeID: vol2.id,
            remoteURL: URL(string: "https://taiyaku.example.com/api/works/vol-2/en/download")
        )

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [series1],
            volumes: [vol1, vol2],
            editions: [ed1, ed2]
        )

        let fetchedSeries = try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: false)
        #expect(fetchedSeries.count == 1)
        #expect(fetchedSeries[0].title == "Yotsuba&!")

        let fetchedVolumes = try catalog.fetchVolumes(seriesID: series1.id, includeEPUB: false)
        #expect(fetchedVolumes.map(\.id) == ["vol-1", "vol-2"])
        #expect(fetchedVolumes[0].editions.count == 1)
        #expect(fetchedVolumes[0].editions[0].key == "raw")

        // Save progress on vol-1 older than vol-2; Continue Reading should return vol-2 then vol-1.
        try progressStore.saveProgress(
            ReadingProgress(
                volumeID: vol1.id,
                editionKey: "raw",
                pageIndex: 10,
                totalPages: 192,
                isCompleted: false,
                updatedAt: Date(timeIntervalSince1970: 2_000)
            ),
            needsSync: false
        )
        try progressStore.saveProgress(
            ReadingProgress(
                volumeID: vol2.id,
                editionKey: "en",
                pageIndex: 25,
                totalPages: 190,
                isCompleted: false,
                updatedAt: Date(timeIntervalSince1970: 3_000)
            ),
            needsSync: false
        )

        let continueReading = try catalog.fetchContinueReading(limit: 10)
        #expect(continueReading.map(\.id) == ["vol-2", "vol-1"])
        #expect(continueReading[0].progress?.pageIndex == 25)
        #expect(continueReading[1].progress?.pageIndex == 10)

        // Respects limit.
        let limited = try catalog.fetchContinueReading(limit: 1)
        #expect(limited.map(\.id) == ["vol-2"])

        // Marking vol-2 completed removes it from Continue Reading.
        try progressStore.saveProgress(
            ReadingProgress(
                volumeID: vol2.id,
                editionKey: "en",
                pageIndex: 190,
                totalPages: 190,
                isCompleted: true,
                updatedAt: Date(timeIntervalSince1970: 4_000)
            ),
            needsSync: false
        )
        let afterCompletion = try catalog.fetchContinueReading(limit: 10)
        #expect(afterCompletion.map(\.id) == ["vol-1"])
    }

    @Test func testCatalogRefreshPreservesProgressAndDownloads() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)
        let downloadStore = DownloadStore(database: db)

        let source = Source(id: "src-1", kind: .taiyaku, name: "Server")
        try catalog.upsertSources([source])

        let seriesV1 = Series(id: "ser-1", sourceID: source.id, title: "Old Title", volumeCount: 1)
        let volV1 = Volume(id: "vol-1", sourceID: source.id, seriesID: seriesV1.id, title: "Vol 1", volumeNumber: 1)
        let edV1 = Edition(id: "ed-1", key: "raw", label: "Raw", pageCount: 100, isDefault: true, volumeID: volV1.id)
        try catalog.upsertCatalog(sourceID: source.id, series: [seriesV1], volumes: [volV1], editions: [edV1])

        try progressStore.saveProgress(
            ReadingProgress(volumeID: volV1.id, editionKey: "raw", pageIndex: 33, totalPages: 100, updatedAt: Date(timeIntervalSince1970: 500)),
            needsSync: true
        )
        try downloadStore.updateState(
            sourceID: source.id,
            volumeID: volV1.id,
            editionKey: "raw",
            state: .completed(localPath: "/Downloads/raw.cbz", byteSize: 12_345)
        )

        // Refresh catalog with updated titles/counts.
        let seriesV2 = Series(id: "ser-1", sourceID: source.id, title: "New Title", volumeCount: 1)
        let volV2 = Volume(id: "vol-1", sourceID: source.id, seriesID: seriesV2.id, title: "Vol 1 Revised", volumeNumber: 1)
        let edV2 = Edition(id: "ed-1", key: "raw", label: "Japanese Edition", pageCount: 102, isDefault: true, volumeID: volV2.id)
        try catalog.upsertCatalog(sourceID: source.id, series: [seriesV2], volumes: [volV2], editions: [edV2])

        let fetchedSeries = try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: false)
        #expect(fetchedSeries.first?.title == "New Title")

        let fetchedVolumes = try catalog.fetchVolumes(seriesID: seriesV2.id, includeEPUB: false)
        #expect(fetchedVolumes.count == 1)
        #expect(fetchedVolumes[0].title == "Vol 1 Revised")
        #expect(fetchedVolumes[0].progress?.pageIndex == 33)
        #expect(fetchedVolumes[0].editions.first?.label == "Japanese Edition")
        #expect(fetchedVolumes[0].editions.first?.downloadState == .completed(localPath: "/Downloads/raw.cbz", byteSize: 12_345))
    }

    @Test func testMixedFormatPersistenceAndFiltering() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)

        let source = Source(id: "src-opds", kind: .opds, name: "Komga")
        try catalog.upsertSources([source])

        let mixedSeries = Series(
            id: "ser-mixed",
            sourceID: source.id,
            title: "Mixed Series",
            volumeCount: 2
        )
        let epubOnlySeries = Series(
            id: "ser-epub-only",
            sourceID: source.id,
            title: "Light Novel Only",
            volumeCount: 1
        )
        let comicVol = Volume(
            id: "vol-comic",
            sourceID: source.id,
            seriesID: mixedSeries.id,
            title: "Manga Vol 1",
            volumeNumber: 1,
            mediaKind: .comic
        )
        let epubVol = Volume(
            id: "vol-epub",
            sourceID: source.id,
            seriesID: mixedSeries.id,
            title: "Novel Vol 1",
            volumeNumber: 2,
            mediaKind: .epub
        )
        let pureEpubVol = Volume(
            id: "vol-pure-epub",
            sourceID: source.id,
            seriesID: epubOnlySeries.id,
            title: "Pure EPUB Vol 1",
            volumeNumber: 1,
            mediaKind: .epub
        )
        let editions = [
            Edition(id: "ed-c", key: "cbz", label: "CBZ", pageCount: 180, isDefault: true, mediaKind: .comic, volumeID: comicVol.id),
            Edition(id: "ed-e", key: "epub", label: "EPUB", pageCount: 0, isDefault: true, mediaKind: .epub, volumeID: epubVol.id),
            Edition(id: "ed-pe", key: "epub", label: "EPUB", pageCount: 0, isDefault: true, mediaKind: .epub, volumeID: pureEpubVol.id),
        ]

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [mixedSeries, epubOnlySeries],
            volumes: [comicVol, epubVol, pureEpubVol],
            editions: editions
        )

        // All volumes persisted in SQLite when includeEPUB is true.
        let allMixedVolumes = try catalog.fetchVolumes(seriesID: mixedSeries.id, includeEPUB: true)
        #expect(allMixedVolumes.count == 2)

        // v1 manga view hides EPUB volumes.
        let mangaOnlyVolumes = try catalog.fetchVolumes(seriesID: mixedSeries.id, includeEPUB: false)
        #expect(mangaOnlyVolumes.map(\.id) == ["vol-comic"])

        // Series filtering: EPUB-only series is excluded when includeEPUBOnly is false, included when true.
        let v1Series = try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: false)
        #expect(v1Series.map(\.id) == ["ser-mixed"])

        let allSeries = try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true)
        #expect(Set(allSeries.map(\.id)) == ["ser-mixed", "ser-epub-only"])
    }

    @Test func testDeletingDownloadPreservesReadingProgress() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)
        let downloadStore = DownloadStore(database: db)

        let source = Source(id: "src-1", kind: .taiyaku, name: "Server")
        try catalog.upsertSources([source])
        let series = Series(id: "ser-1", sourceID: source.id, title: "Test Series")
        let volume = Volume(id: "vol-1", sourceID: source.id, seriesID: series.id, title: "Vol 1", mediaKind: .comic)
        let edition = Edition(
            id: "ed-raw",
            key: "raw",
            label: "Japanese Edition",
            pageCount: 200,
            isDefault: true,
            mediaKind: .comic,
            volumeID: volume.id,
            remoteURL: URL(string: "https://example.com/vol-1/raw.cbz")
        )
        try catalog.upsertCatalog(sourceID: source.id, series: [series], volumes: [volume], editions: [edition])

        try progressStore.saveProgress(
            ReadingProgress(
                volumeID: volume.id,
                editionKey: "raw",
                pageIndex: 42,
                totalPages: 200,
                isCompleted: false,
                updatedAt: Date(timeIntervalSince1970: 5_000)
            ),
            needsSync: false
        )

        try downloadStore.enqueue(
            sourceID: source.id,
            volumeID: volume.id,
            editionKey: "raw",
            remoteURL: edition.remoteURL
        )
        try downloadStore.updateState(
            sourceID: source.id,
            volumeID: volume.id,
            editionKey: "raw",
            state: .completed(localPath: "/Downloads/src-1/vol-1/raw.cbz", byteSize: 42_000_000)
        )

        let beforeDelete = try downloadStore.fetchDownload(sourceID: source.id, volumeID: volume.id, editionKey: "raw")
        #expect(beforeDelete?.state == .completed(localPath: "/Downloads/src-1/vol-1/raw.cbz", byteSize: 42_000_000))

        try downloadStore.deleteDownloadFileRecord(sourceID: source.id, volumeID: volume.id, editionKey: "raw")

        let afterDeleteDownload = try downloadStore.fetchDownload(sourceID: source.id, volumeID: volume.id, editionKey: "raw")
        #expect(afterDeleteDownload == nil)

        let editions = try catalog.fetchEditions(volumeID: volume.id)
        #expect(editions.count == 1)
        #expect(editions[0].downloadState == .remote)

        let preservedProgress = try progressStore.fetchProgress(volumeID: volume.id, editionKey: "raw")
        #expect(preservedProgress?.pageIndex == 42)
    }

    @Test func testUnsyncedProgressQueue() throws {
        let db = try DatabaseManager.inMemory()
        let progressStore = ProgressStore(database: db)

        let p1 = ReadingProgress(
            volumeID: "vol-offline-1",
            editionKey: "raw",
            pageIndex: 17,
            totalPages: 180,
            isCompleted: false,
            updatedAt: Date(timeIntervalSince1970: 10_000)
        )
        let p2 = ReadingProgress(
            volumeID: "vol-synced-1",
            editionKey: "en",
            pageIndex: 5,
            totalPages: 180,
            isCompleted: false,
            updatedAt: Date(timeIntervalSince1970: 10_500)
        )

        try progressStore.saveProgress(p1, needsSync: true)
        try progressStore.saveProgress(p2, needsSync: false)

        let unsynced = try progressStore.fetchUnsyncedProgress()
        #expect(unsynced.count == 1)
        #expect(unsynced[0] == p1)

        try progressStore.markSynced(volumeID: p1.volumeID, editionKey: p1.editionKey)
        let afterMark = try progressStore.fetchUnsyncedProgress()
        #expect(afterMark.isEmpty)

        // Progress record itself remains readable.
        #expect(try progressStore.fetchProgress(volumeID: p1.volumeID, editionKey: p1.editionKey)?.pageIndex == 17)
    }

    @Test func testDownloadLifecycleAndStorageBytesBySeries() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let downloadStore = DownloadStore(database: db)

        let source = Source(id: "src-1", kind: .taiyaku, name: "Server")
        try catalog.upsertSources([source])

        let serA = Series(id: "ser-a", sourceID: source.id, title: "Series A")
        let serB = Series(id: "ser-b", sourceID: source.id, title: "Series B")
        let volA1 = Volume(id: "vol-a1", sourceID: source.id, seriesID: serA.id, title: "A1")
        let volA2 = Volume(id: "vol-a2", sourceID: source.id, seriesID: serA.id, title: "A2")
        let volB1 = Volume(id: "vol-b1", sourceID: source.id, seriesID: serB.id, title: "B1")
        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [serA, serB],
            volumes: [volA1, volA2, volB1],
            editions: []
        )

        try downloadStore.enqueue(sourceID: source.id, volumeID: volA1.id, editionKey: "raw", remoteURL: URL(string: "https://example.com/a1.cbz"))
        try downloadStore.enqueue(sourceID: source.id, volumeID: volA2.id, editionKey: "raw", remoteURL: URL(string: "https://example.com/a2.cbz"))
        try downloadStore.enqueue(sourceID: source.id, volumeID: volB1.id, editionKey: "en", remoteURL: URL(string: "https://example.com/b1.cbz"))

        try downloadStore.updateState(sourceID: source.id, volumeID: volA1.id, editionKey: "raw", state: .completed(localPath: "/tmp/a1.cbz", byteSize: 1_000))
        try downloadStore.updateState(sourceID: source.id, volumeID: volA2.id, editionKey: "raw", state: .completed(localPath: "/tmp/a2.cbz", byteSize: 2_500))
        try downloadStore.updateState(sourceID: source.id, volumeID: volB1.id, editionKey: "en", state: .downloading(bytesReceived: 300, totalBytes: 900))

        let all = try downloadStore.fetchAll()
        #expect(all.count == 3)

        let bytesBySeries = try downloadStore.storageBytesBySeries()
        #expect(bytesBySeries["ser-a"] == 3_500)
        #expect(bytesBySeries["ser-b"] == nil)
    }

    @Test func testSourceCrudAndOnDiskPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-storage-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("library.sqlite")

        do {
            let db = try DatabaseManager.onDisk(url: dbURL)
            let catalog = CatalogStore(database: db)
            let s1 = Source(id: "s1", kind: .taiyaku, name: "Alpha", baseURL: URL(string: "https://a.example.com"), authRef: "kc-1")
            let s2 = Source(id: "s2", kind: .opds, name: "Beta", baseURL: URL(string: "https://b.example.com"))
            try catalog.upsertSources([s1, s2])
            let ser = Series(id: "ser1", sourceID: "s1", title: "Alpha Series")
            let vol = Volume(id: "vol1", sourceID: "s1", seriesID: "ser1", title: "Vol 1")
            try catalog.upsertCatalog(sourceID: "s1", series: [ser], volumes: [vol], editions: [])
        }

        // Re-open on-disk database and verify persisted records + deleteSource cleanup.
        let reopened = try DatabaseManager.onDisk(url: dbURL)
        let catalog = CatalogStore(database: reopened)
        let sources = try catalog.fetchSources()
        #expect(sources.map(\.id) == ["s1", "s2"])
        #expect(try catalog.fetchSeries(sourceID: "s1", includeEPUBOnly: true).count == 1)

        try catalog.deleteSource(id: "s1")
        #expect(try catalog.fetchSources().map(\.id) == ["s2"])
        #expect(try catalog.fetchSeries(sourceID: "s1", includeEPUBOnly: true).isEmpty)
        #expect(try catalog.fetchVolumes(seriesID: "ser1", includeEPUB: true).isEmpty)
    }

    @Test func testFetchSourcesOrdersTaiyakuAboveOPDSAndLocal() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let sources = [
            Source(id: "loc-1", kind: .local, name: "AAA Local"),
            Source(id: "opds-1", kind: .opds, name: "AAA Komga", baseURL: URL(string: "https://opds.example.com")),
            Source(id: "tyk-z", kind: .taiyaku, name: "Zeta Taiyaku", baseURL: URL(string: "https://z.example.com")),
            Source(id: "tyk-a", kind: .taiyaku, name: "Alpha Taiyaku", baseURL: URL(string: "https://a.example.com")),
            Source(id: "opds-2", kind: .opds, name: "Stump", baseURL: URL(string: "https://stump.example.com")),
        ]
        try catalog.upsertSources(sources)

        let ordered = try catalog.fetchSources()
        #expect(ordered.map(\.id) == ["tyk-a", "tyk-z", "opds-1", "opds-2", "loc-1"])
    }

    @Test func testEditionStreamMetadataRoundTripAndV1Migration() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-migration-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("v1.sqlite")

        // Create a raw v1 schema database lacking the `streamMetadata` column and grdb_migrations entry for v2.
        var handle: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &handle) == SQLITE_OK)
        let dbPtr = try #require(handle)
        let createSQL = """
        CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
        INSERT INTO grdb_migrations (identifier) VALUES ('v1_initial');
        CREATE TABLE sources (id TEXT NOT NULL PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, baseURL TEXT, authRef TEXT);
        CREATE TABLE series (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, title TEXT NOT NULL, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, unreadCount INTEGER NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL);
        CREATE TABLE volumes (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, title TEXT NOT NULL, volumeNumber DOUBLE, coverURL TEXT, mediaKind TEXT NOT NULL);
        CREATE TABLE editions (id TEXT NOT NULL PRIMARY KEY, volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE, editionKey TEXT NOT NULL, label TEXT NOT NULL, pageCount INTEGER NOT NULL, isDefault BOOLEAN NOT NULL, mediaKind TEXT NOT NULL, remoteURL TEXT);
        CREATE TABLE reading_progress (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, pageIndex INTEGER NOT NULL, totalPages INTEGER NOT NULL, isCompleted BOOLEAN NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, needsSync BOOLEAN NOT NULL DEFAULT 0, PRIMARY KEY (volumeID, editionKey));
        CREATE TABLE downloads (sourceID TEXT NOT NULL, volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, remoteURL TEXT, stateKind TEXT NOT NULL, bytesReceived INTEGER NOT NULL DEFAULT 0, totalBytes INTEGER, localPath TEXT, byteSize INTEGER NOT NULL DEFAULT 0, errorReason TEXT, updatedAt DOUBLE NOT NULL, PRIMARY KEY (sourceID, volumeID, editionKey));
        INSERT INTO sources VALUES ('opds-1', 'opds', 'Komga', 'https://komga.example.com', NULL);
        INSERT INTO series VALUES ('opds-1:series:s1', 'opds-1', 'Series 1', NULL, 1, 0, 1000);
        INSERT INTO volumes VALUES ('opds-1:vol:v1', 'opds-1', 'opds-1:series:s1', 'Vol 1', 1, NULL, 'comic');
        INSERT INTO editions VALUES ('opds-1:vol:v1:default', 'opds-1:vol:v1', 'default', 'CBZ', 100, 1, 'comic', 'https://komga.example.com/file');
        """
        #expect(sqlite3_exec(dbPtr, createSQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(dbPtr)

        let migrated = try DatabaseManager.onDisk(url: dbURL)
        let catalog = CatalogStore(database: migrated)

        let existing = try catalog.fetchEditions(volumeID: "opds-1:vol:v1")
        #expect(existing.count == 1)
        #expect(existing[0].streamMetadata == nil)

        let meta = OPDSStreamMetadata(
            pseStreamTemplate: "https://komga.example.com/pages/{pageNumber}",
            psePageCount: 224,
            pseZeroBased: true,
            readingOrder: [OPDSReadingOrderLink(url: URL(string: "https://komga.example.com/p0")!, width: 900, height: 1300)],
            manifestURL: URL(string: "https://komga.example.com/manifest.json")!
        )
        let updatedEdition = Edition(
            id: "opds-1:vol:v1:default",
            key: "default",
            label: "CBZ",
            pageCount: 224,
            isDefault: true,
            mediaKind: .comic,
            volumeID: "opds-1:vol:v1",
            remoteURL: URL(string: "https://komga.example.com/file")!,
            streamMetadata: meta
        )
        try catalog.upsertCatalog(
            sourceID: "opds-1",
            series: [],
            volumes: [],
            editions: [updatedEdition],
            pruneMissing: false
        )

        let hydrated = try catalog.fetchEditions(volumeID: "opds-1:vol:v1")
        #expect(hydrated.count == 1)
        #expect(hydrated[0].streamMetadata == meta)
    }

    @Test func testCatalogPruningOnFullSnapshotPreservesProgressAndDownloadsAndSkipsIncremental() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)
        let downloadStore = DownloadStore(database: db)

        let source = Source(id: "src-1", kind: .taiyaku, name: "Server")
        let otherSource = Source(id: "src-2", kind: .local, name: "Local")
        try catalog.upsertSources([source, otherSource])

        let serKeep = Series(id: "ser-keep", sourceID: source.id, title: "Keep")
        let serGone = Series(id: "ser-gone", sourceID: source.id, title: "Gone")
        let serOther = Series(id: "ser-other", sourceID: otherSource.id, title: "Local Keep")

        let volKeep = Volume(id: "vol-keep", sourceID: source.id, seriesID: serKeep.id, title: "Keep Vol")
        let volGone = Volume(id: "vol-gone", sourceID: source.id, seriesID: serGone.id, title: "Gone Vol")
        let volOther = Volume(id: "vol-other", sourceID: otherSource.id, seriesID: serOther.id, title: "Local Vol")

        let edKeep = Edition(id: "ed-keep", key: "raw", label: "Raw", pageCount: 100, isDefault: true, volumeID: volKeep.id)
        let edGone = Edition(id: "ed-gone-ed", key: "en", label: "En", pageCount: 100, isDefault: false, volumeID: volKeep.id)
        let edOnGoneVol = Edition(id: "ed-on-gone", key: "raw", label: "Raw", pageCount: 50, isDefault: true, volumeID: volGone.id)

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [serKeep, serGone],
            volumes: [volKeep, volGone],
            editions: [edKeep, edGone, edOnGoneVol]
        )
        try catalog.upsertCatalog(
            sourceID: otherSource.id,
            series: [serOther],
            volumes: [volOther],
            editions: [],
            pruneMissing: false
        )

        try progressStore.saveProgress(
            ReadingProgress(volumeID: volGone.id, editionKey: "raw", pageIndex: 12, totalPages: 50),
            needsSync: false
        )
        try downloadStore.updateState(
            sourceID: source.id,
            volumeID: volGone.id,
            editionKey: "raw",
            state: .completed(localPath: "/tmp/gone.cbz", byteSize: 999)
        )

        // Full snapshot containing only serKeep, volKeep, edKeep prunes serGone, volGone, edGone, edOnGoneVol.
        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [serKeep],
            volumes: [volKeep],
            editions: [edKeep],
            pruneMissing: true
        )

        #expect(try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true).map(\.id) == ["ser-keep"])
        #expect(try catalog.fetchVolumes(seriesID: serKeep.id, includeEPUB: true).map(\.id) == ["vol-keep"])
        #expect(try catalog.fetchEditions(volumeID: volKeep.id).map(\.id) == ["ed-keep"])
        #expect(try catalog.fetchVolumes(seriesID: serGone.id, includeEPUB: true).isEmpty)

        // Progress and downloads remain untouched by catalog pruning, and other sources are unaffected.
        #expect(try progressStore.fetchProgress(volumeID: volGone.id, editionKey: "raw")?.pageIndex == 12)
        #expect(try downloadStore.fetchDownload(sourceID: source.id, volumeID: volGone.id, editionKey: "raw")?.state.isCompleted == true)
        #expect(try catalog.fetchSeries(sourceID: otherSource.id, includeEPUBOnly: true).map(\.id) == ["ser-other"])

        // Incremental upsert (pruneMissing: false) adds without removing existing entries.
        let serIncremental = Series(id: "ser-inc", sourceID: otherSource.id, title: "Local Two")
        let volIncremental = Volume(id: "vol-inc", sourceID: otherSource.id, seriesID: serIncremental.id, title: "Local Vol Two")
        try catalog.upsertCatalog(
            sourceID: otherSource.id,
            series: [serIncremental],
            volumes: [volIncremental],
            editions: [],
            pruneMissing: false
        )
        #expect(Set(try catalog.fetchSeries(sourceID: otherSource.id, includeEPUBOnly: true).map(\.id)) == ["ser-other", "ser-inc"])
    }

    @Test func testMarkSyncedRespectsTimestampGuardAndRecalculateUnreadCounts() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)

        let source = Source(id: "opds-1", kind: .opds, name: "OPDS")
        try catalog.upsertSources([source])
        let ser = Series(id: "s1", sourceID: source.id, title: "Series", volumeCount: 2, unreadCount: 0)
        let v1 = Volume(id: "v1", sourceID: source.id, seriesID: ser.id, title: "V1")
        let v2 = Volume(id: "v2", sourceID: source.id, seriesID: ser.id, title: "V2")
        try catalog.upsertCatalog(sourceID: source.id, series: [ser], volumes: [v1, v2], editions: [])

        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 1_005)
        try progressStore.saveProgress(
            ReadingProgress(volumeID: v1.id, editionKey: "default", pageIndex: 10, totalPages: 20, isCompleted: false, updatedAt: t1),
            needsSync: true
        )
        // Newer local write arrives while t1 sync is in flight.
        try progressStore.saveProgress(
            ReadingProgress(volumeID: v1.id, editionKey: "default", pageIndex: 19, totalPages: 20, isCompleted: true, updatedAt: t2),
            needsSync: true
        )

        // Stale sync completion for t1 must NOT clear needsSync!
        try progressStore.markSynced(volumeID: v1.id, editionKey: "default", ifUpdatedAtAtMost: t1)
        #expect(try progressStore.fetchUnsyncedProgress().count == 1)

        // Sync completion for t2 clears needsSync.
        try progressStore.markSynced(volumeID: v1.id, editionKey: "default", ifUpdatedAtAtMost: t2)
        #expect(try progressStore.fetchUnsyncedProgress().isEmpty)

        // Fetch all progress for volume sorted newest first.
        try progressStore.saveProgress(
            ReadingProgress(volumeID: v1.id, editionKey: "en", pageIndex: 3, totalPages: 20, isCompleted: false, updatedAt: t1),
            needsSync: false
        )
        let allForV1 = try progressStore.fetchProgress(volumeID: v1.id)
        #expect(allForV1.map(\.editionKey) == ["default", "en"])

        // Recalculate unread counts for OPDS series (v1 completed, v2 unread => unreadCount = 1).
        try catalog.recalculateUnreadCounts(sourceID: source.id)
        let refreshedSeries = try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: false)
        #expect(refreshedSeries.first?.volumeCount == 2)
        #expect(refreshedSeries.first?.unreadCount == 1)
    }

    @Test func testReaderLayoutStoreBreakpointsRoundTripAndIsolation() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-regroup-store-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("regroup.sqlite")

        do {
            let db = try DatabaseManager.onDisk(url: dbURL)
            let store = ReaderLayoutStore(database: db)

            // Unset edition returns nil (distinct from explicit empty set).
            #expect(try store.fetchBreakpoints(volumeID: "vol-1", editionKey: "raw") == nil)
            #expect(try store.fetchAllBreakpoints(volumeID: "vol-1").isEmpty)

            // Save breakpoints for multiple editions and volumes; negative indices are ignored.
            try store.saveBreakpoints([-3, 0, 14, 42], volumeID: "vol-1", editionKey: "raw")
            try store.saveBreakpoints([], volumeID: "vol-1", editionKey: "en")
            try store.saveBreakpoints([7], volumeID: "vol-2", editionKey: "raw")

            #expect(try store.fetchBreakpoints(volumeID: "vol-1", editionKey: "raw") == [0, 14, 42])
            #expect(try store.fetchBreakpoints(volumeID: "vol-1", editionKey: "en") == [])
            #expect(try store.fetchAllBreakpoints(volumeID: "vol-1") == [
                "raw": [0, 14, 42],
                "en": [],
            ])
            #expect(try store.fetchAllBreakpoints(volumeID: "vol-2") == [
                "raw": [7],
            ])

            // Update existing edition overwrites cleanly.
            try store.saveBreakpoints([4, 19], volumeID: "vol-1", editionKey: "raw")
            #expect(try store.fetchBreakpoints(volumeID: "vol-1", editionKey: "raw") == [4, 19])
        }

        // Re-open on-disk database and verify persistence + clear operations.
        let reopened = try DatabaseManager.onDisk(url: dbURL)
        let store = ReaderLayoutStore(database: reopened)
        #expect(try store.fetchBreakpoints(volumeID: "vol-1", editionKey: "raw") == [4, 19])
        #expect(try store.fetchBreakpoints(volumeID: "vol-1", editionKey: "en") == [])

        try store.clearBreakpoints(volumeID: "vol-1", editionKey: "en")
        #expect(try store.fetchBreakpoints(volumeID: "vol-1", editionKey: "en") == nil)
        #expect(try store.fetchBreakpoints(volumeID: "vol-1", editionKey: "raw") == [4, 19])

        try store.clearBreakpoints(volumeID: "vol-1")
        #expect(try store.fetchAllBreakpoints(volumeID: "vol-1").isEmpty)
        // Other volume remains untouched.
        #expect(try store.fetchBreakpoints(volumeID: "vol-2", editionKey: "raw") == [7])
    }

    @Test func testV2ToV3MigrationCreatesRegroupBreakpointsTable() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v2-v3-migration-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("v2.sqlite")

        var handle: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &handle) == SQLITE_OK)
        let dbPtr = try #require(handle)
        let createSQL = """
        CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
        INSERT INTO grdb_migrations (identifier) VALUES ('v1_initial');
        INSERT INTO grdb_migrations (identifier) VALUES ('v2_edition_stream_metadata');
        CREATE TABLE sources (id TEXT NOT NULL PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, baseURL TEXT, authRef TEXT);
        CREATE TABLE series (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, title TEXT NOT NULL, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, unreadCount INTEGER NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL);
        CREATE TABLE volumes (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, title TEXT NOT NULL, volumeNumber DOUBLE, coverURL TEXT, mediaKind TEXT NOT NULL);
        CREATE TABLE editions (id TEXT NOT NULL PRIMARY KEY, volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE, editionKey TEXT NOT NULL, label TEXT NOT NULL, pageCount INTEGER NOT NULL, isDefault BOOLEAN NOT NULL, mediaKind TEXT NOT NULL, remoteURL TEXT, streamMetadata BLOB);
        CREATE TABLE reading_progress (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, pageIndex INTEGER NOT NULL, totalPages INTEGER NOT NULL, isCompleted BOOLEAN NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, needsSync BOOLEAN NOT NULL DEFAULT 0, PRIMARY KEY (volumeID, editionKey));
        CREATE TABLE downloads (sourceID TEXT NOT NULL, volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, remoteURL TEXT, stateKind TEXT NOT NULL, bytesReceived INTEGER NOT NULL DEFAULT 0, totalBytes INTEGER, localPath TEXT, byteSize INTEGER NOT NULL DEFAULT 0, errorReason TEXT, updatedAt DOUBLE NOT NULL, PRIMARY KEY (sourceID, volumeID, editionKey));
        """
        #expect(sqlite3_exec(dbPtr, createSQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(dbPtr)

        let migrated = try DatabaseManager.onDisk(url: dbURL)
        let layoutStore = ReaderLayoutStore(database: migrated)
        try layoutStore.saveBreakpoints([0, 12], volumeID: "vol-1", editionKey: "raw")
        #expect(try layoutStore.fetchBreakpoints(volumeID: "vol-1", editionKey: "raw") == [0, 12])
    }

    @Test func testProgressStorePersistsBookLocatorAndRecalculatesEPUBUnreadCounts() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)

        let source = Source(id: "src-epub", kind: .local, name: "Books")
        try catalog.upsertSources([source])

        let series = Series(
            id: "ser-epub",
            sourceID: source.id,
            title: "Kokoro",
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        let vol = Volume(
            id: "vol-epub",
            sourceID: source.id,
            seriesID: series.id,
            title: "Kokoro",
            mediaKind: .epub
        )
        let ed = Edition(
            id: "ed-epub",
            key: "epub",
            label: "EPUB",
            pageCount: 100,
            isDefault: true,
            mediaKind: .epub,
            volumeID: vol.id
        )
        try catalog.upsertCatalog(sourceID: source.id, series: [series], volumes: [vol], editions: [ed])

        let locator = BookLocator(chapterIndex: 3, chapterProgress: 0.65, bookProgress: 0.48)
        let progress = ReadingProgress(
            volumeID: vol.id,
            editionKey: ed.key,
            pageIndex: 48,
            totalPages: 100,
            isCompleted: false,
            updatedAt: Date(timeIntervalSince1970: 2_000),
            bookLocator: locator
        )
        try progressStore.saveProgress(progress, needsSync: true)

        let fetched = try progressStore.fetchProgress(volumeID: vol.id, editionKey: ed.key)
        #expect(fetched?.bookLocator == locator)

        let continueReading = try catalog.fetchContinueReading(limit: 10, includeEPUB: true)
        #expect(continueReading.map(\.id) == [vol.id])
        #expect(continueReading[0].progress?.bookLocator == locator)

        // Marking the EPUB completed updates unreadCount for the EPUB-only series.
        try progressStore.saveProgress(
            ReadingProgress(
                volumeID: vol.id,
                editionKey: ed.key,
                pageIndex: 100,
                totalPages: 100,
                isCompleted: true,
                updatedAt: Date(timeIntervalSince1970: 3_000),
                bookLocator: BookLocator(chapterIndex: 9, chapterProgress: 1.0, bookProgress: 1.0)
            ),
            needsSync: false
        )
        try catalog.recalculateUnreadCount(seriesID: series.id)
        let updatedSeries = try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true)
        #expect(updatedSeries.first?.volumeCount == 1)
        #expect(updatedSeries.first?.unreadCount == 0)
    }

    @Test func testV3ToV4MigrationAddsBookLocatorAndIsIdempotentOnExistingColumn() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v3-v4-migration-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Case 1: Standard v3_regroup_breakpoints database lacking reading_progress.bookLocator.
        let v3URL = tempDir.appendingPathComponent("v3.sqlite")
        do {
            var handle: OpaquePointer?
            #expect(sqlite3_open(v3URL.path, &handle) == SQLITE_OK)
            let dbPtr = try #require(handle)
            let sql = """
            CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
            INSERT INTO grdb_migrations (identifier) VALUES ('v1_initial');
            INSERT INTO grdb_migrations (identifier) VALUES ('v2_edition_stream_metadata');
            INSERT INTO grdb_migrations (identifier) VALUES ('v3_regroup_breakpoints');
            CREATE TABLE sources (id TEXT NOT NULL PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, baseURL TEXT, authRef TEXT);
            CREATE TABLE series (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, title TEXT NOT NULL, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, unreadCount INTEGER NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL);
            CREATE TABLE volumes (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, title TEXT NOT NULL, volumeNumber DOUBLE, coverURL TEXT, mediaKind TEXT NOT NULL);
            CREATE TABLE editions (id TEXT NOT NULL PRIMARY KEY, volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE, editionKey TEXT NOT NULL, label TEXT NOT NULL, pageCount INTEGER NOT NULL, isDefault BOOLEAN NOT NULL, mediaKind TEXT NOT NULL, remoteURL TEXT, streamMetadata BLOB);
            CREATE TABLE reading_progress (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, pageIndex INTEGER NOT NULL, totalPages INTEGER NOT NULL, isCompleted BOOLEAN NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, needsSync BOOLEAN NOT NULL DEFAULT 0, PRIMARY KEY (volumeID, editionKey));
            CREATE TABLE downloads (sourceID TEXT NOT NULL, volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, remoteURL TEXT, stateKind TEXT NOT NULL, bytesReceived INTEGER NOT NULL DEFAULT 0, totalBytes INTEGER, localPath TEXT, byteSize INTEGER NOT NULL DEFAULT 0, errorReason TEXT, updatedAt DOUBLE NOT NULL, PRIMARY KEY (sourceID, volumeID, editionKey));
            CREATE TABLE regroup_breakpoints (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, breakpointsJSON TEXT NOT NULL, updatedAt DOUBLE NOT NULL, PRIMARY KEY (volumeID, editionKey));
            INSERT INTO reading_progress VALUES ('vol-1', 'raw', 12, 100, 0, 1000, 0);
            """
            #expect(sqlite3_exec(dbPtr, sql, nil, nil, nil) == SQLITE_OK)
            sqlite3_close(dbPtr)
        }

        let migratedV3 = try DatabaseManager.onDisk(url: v3URL)
        let progressStoreV3 = ProgressStore(database: migratedV3)
        let legacyProgress = try progressStoreV3.fetchProgress(volumeID: "vol-1", editionKey: "raw")
        #expect(legacyProgress?.pageIndex == 12)
        #expect(legacyProgress?.bookLocator == nil)

        let locator = BookLocator(chapterIndex: 2, chapterProgress: 0.4, bookProgress: 0.25)
        try progressStoreV3.saveProgress(
            ReadingProgress(
                volumeID: "vol-book",
                editionKey: "epub",
                pageIndex: 25,
                totalPages: 100,
                isCompleted: false,
                updatedAt: Date(timeIntervalSince1970: 2_000),
                bookLocator: locator
            ),
            needsSync: true
        )
        #expect(try progressStoreV3.fetchProgress(volumeID: "vol-book", editionKey: "epub")?.bookLocator == locator)

        // Case 2: Pre-rebase dev database that already has bookLocator column + v3_reading_progress_book_locator.
        let preRebaseURL = tempDir.appendingPathComponent("pre-rebase.sqlite")
        do {
            var handle: OpaquePointer?
            #expect(sqlite3_open(preRebaseURL.path, &handle) == SQLITE_OK)
            let dbPtr = try #require(handle)
            let sql = """
            CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
            INSERT INTO grdb_migrations (identifier) VALUES ('v1_initial');
            INSERT INTO grdb_migrations (identifier) VALUES ('v2_edition_stream_metadata');
            INSERT INTO grdb_migrations (identifier) VALUES ('v3_reading_progress_book_locator');
            CREATE TABLE sources (id TEXT NOT NULL PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, baseURL TEXT, authRef TEXT);
            CREATE TABLE series (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, title TEXT NOT NULL, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, unreadCount INTEGER NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL);
            CREATE TABLE volumes (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, title TEXT NOT NULL, volumeNumber DOUBLE, coverURL TEXT, mediaKind TEXT NOT NULL);
            CREATE TABLE editions (id TEXT NOT NULL PRIMARY KEY, volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE, editionKey TEXT NOT NULL, label TEXT NOT NULL, pageCount INTEGER NOT NULL, isDefault BOOLEAN NOT NULL, mediaKind TEXT NOT NULL, remoteURL TEXT, streamMetadata BLOB);
            CREATE TABLE reading_progress (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, pageIndex INTEGER NOT NULL, totalPages INTEGER NOT NULL, isCompleted BOOLEAN NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, needsSync BOOLEAN NOT NULL DEFAULT 0, bookLocator BLOB, PRIMARY KEY (volumeID, editionKey));
            CREATE TABLE downloads (sourceID TEXT NOT NULL, volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, remoteURL TEXT, stateKind TEXT NOT NULL, bytesReceived INTEGER NOT NULL DEFAULT 0, totalBytes INTEGER, localPath TEXT, byteSize INTEGER NOT NULL DEFAULT 0, errorReason TEXT, updatedAt DOUBLE NOT NULL, PRIMARY KEY (sourceID, volumeID, editionKey));
            """
            #expect(sqlite3_exec(dbPtr, sql, nil, nil, nil) == SQLITE_OK)
            sqlite3_close(dbPtr)
        }

        let migratedPreRebase = try DatabaseManager.onDisk(url: preRebaseURL)
        let layoutStore = ReaderLayoutStore(database: migratedPreRebase)
        let progressStorePreRebase = ProgressStore(database: migratedPreRebase)
        try layoutStore.saveBreakpoints([0, 8], volumeID: "vol-1", editionKey: "raw")
        #expect(try layoutStore.fetchBreakpoints(volumeID: "vol-1", editionKey: "raw") == [0, 8])
        try progressStorePreRebase.saveProgress(
            ReadingProgress(
                volumeID: "vol-book",
                editionKey: "epub",
                pageIndex: 40,
                totalPages: 100,
                isCompleted: false,
                updatedAt: Date(timeIntervalSince1970: 3_000),
                bookLocator: locator
            ),
            needsSync: false
        )
        #expect(try progressStorePreRebase.fetchProgress(volumeID: "vol-book", editionKey: "epub")?.bookLocator == locator)
    }

    @Test func testFetchMediaKindsBySeriesIDReturnsSingleQueryAggregate() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)

        let source = Source(id: "src-1", kind: .taiyaku, name: "Server")
        try catalog.upsertSources([source])

        let comicSeries = Series(id: "ser-comic", sourceID: source.id, title: "Comic Series")
        let epubSeries = Series(id: "ser-epub", sourceID: source.id, title: "EPUB Series")
        let mixedSeries = Series(id: "ser-mixed", sourceID: source.id, title: "Mixed Series")
        let editionlessSeries = Series(id: "ser-bare", sourceID: source.id, title: "Editionless EPUB")

        let comicVol = Volume(id: "v-c", sourceID: source.id, seriesID: comicSeries.id, title: "V1", mediaKind: .comic)
        let epubVol = Volume(id: "v-e", sourceID: source.id, seriesID: epubSeries.id, title: "V1", mediaKind: .epub)
        let mixedVol = Volume(id: "v-m", sourceID: source.id, seriesID: mixedSeries.id, title: "V1", mediaKind: .comic)
        let bareVol = Volume(id: "v-b", sourceID: source.id, seriesID: editionlessSeries.id, title: "V1", mediaKind: .epub)

        let editions = [
            Edition(id: "e-c", key: "cbz", label: "CBZ", pageCount: 100, isDefault: true, mediaKind: .comic, volumeID: comicVol.id),
            Edition(id: "e-e", key: "epub", label: "EPUB", pageCount: 100, isDefault: true, mediaKind: .epub, volumeID: epubVol.id),
            Edition(id: "e-mc", key: "cbz", label: "CBZ", pageCount: 100, isDefault: true, mediaKind: .comic, volumeID: mixedVol.id),
            Edition(id: "e-me", key: "epub", label: "EPUB", pageCount: 100, isDefault: false, mediaKind: .epub, volumeID: mixedVol.id),
        ]

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [comicSeries, epubSeries, mixedSeries, editionlessSeries],
            volumes: [comicVol, epubVol, mixedVol, bareVol],
            editions: editions
        )

        let kinds = try catalog.fetchMediaKindsBySeriesID()
        #expect(kinds["ser-comic"] == [.comic])
        #expect(kinds["ser-epub"] == [.epub])
        #expect(kinds["ser-mixed"] == [.comic, .epub])
        #expect(kinds["ser-bare"] == [.epub])
    }
}
