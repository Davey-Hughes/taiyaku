import Foundation
import GRDB
import SQLite3
import Testing
@testable import CoreModels
@testable import Storage

struct StorageTests {
    // MARK: - Sources

    @Test("A source remembers whether it is browsed live")
    func sourceBrowsedLive() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v23-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sources.sqlite")
        let older = Source(id: "opds-older", kind: .opds, name: "Older")
        do {
            let old = try DatabaseManager.onDisk(url: url)
            try CatalogStore(database: old).upsertSources([older])
            try old.dbQueue.write { db in
                try db.execute(sql: "ALTER TABLE sources DROP COLUMN browsesLive")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v23_live_sources'")
                #expect(db.changesCount == 1)
            }
        }

        let catalog = CatalogStore(database: try DatabaseManager.onDisk(url: url))
        #expect(try catalog.fetchSources() == [older])
        #expect(!older.browsesLive)

        var source = Source(id: "opds-live", kind: .opds, name: "Live", browsesLive: true)
        try catalog.upsertSources([source])
        #expect(try catalog.fetchSources() == [source, older])
        source.browsesLive = false
        try catalog.upsertSources([source])
        #expect(try catalog.fetchSources() == [source, older])
    }

    /// With `hasServerList` the database has `v24_server_continue` but not `v23_live_sources`, as a build with only the
    /// first of them leaves it. The earlier migration then runs after the later one.
    @Test("An update to live sources keeps what is stored, and browses no source live", arguments: [false, true])
    func updateToLiveSourcesKeepsRows(hasServerList: Bool) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v22-to-v23-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("pre-v23.sqlite")

        // By SQL, because the stores write the columns of the newest version.
        let selects: [String]
        let before: [[Row]]
        do {
            let queue = try DatabaseQueue(path: url.path)
            try DatabaseManager.migrator.migrate(queue, upTo: "v22_volume_read_here")
            if hasServerList {
                // Noted as run for as long as the later one runs, so that it is left out.
                try queue.write { db in
                    try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v23_live_sources')")
                }
                try DatabaseManager.migrator.migrate(queue, upTo: "v24_server_continue")
                try queue.write { db in
                    try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v23_live_sources'")
                }
            }
            (selects, before) = try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO sources (id, kind, name, baseURL, authRef)
                    VALUES ('shelf', 'opds', 'Shelf', 'https://books.example/opds', 'shelf-password'),
                           ('server', 'taiyaku', 'Server', 'https://taiyaku.example', NULL);
                    INSERT INTO series (id, sourceID, title, volumeCount, unreadCount, updatedAt)
                    VALUES ('a', 'shelf', 'Series A', 2, 1, 50),
                           ('b', 'server', 'Series B', 1, 1, 60);
                    INSERT INTO volumes (id, sourceID, seriesID, title, volumeNumber, mediaKind, readHereAt)
                    VALUES ('a-1', 'shelf', 'a', 'Volume 1', 1, 'comic', 100),
                           ('a-2', 'shelf', 'a', 'Volume 2', 2, 'comic', NULL),
                           ('b-1', 'server', 'b', 'Volume 1', 1, 'comic', NULL);
                    INSERT INTO editions (id, volumeID, editionKey, label, pageCount, isDefault, mediaKind)
                    VALUES ('a-2-en', 'a-2', 'en', 'English', 40, 1, 'comic');
                    INSERT INTO reading_progress (volumeID, editionKey, pageIndex, totalPages, updatedAt)
                    VALUES ('a-2', 'en', 7, 40, 200);
                    """)
                if hasServerList {
                    try db.execute(sql: """
                        INSERT INTO server_continue
                            (volumeID, sourceID, seriesID, date, isUpNext, placePage, placePercent, isOvertaken)
                        VALUES ('b-1', 'server', 'b', 300, 0, 12, 30, 0),
                               ('not-stored', 'server', NULL, 290, 1, NULL, NULL, 1)
                        """)
                }
                let tables = try String.fetchAll(
                    db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name <> 'grdb_migrations'"
                )
                let selects = try tables.map { table in
                    let columns = try db.columns(in: table).map { "\"\($0.name)\"" }.joined(separator: ", ")
                    return "SELECT \(columns) FROM \"\(table)\" ORDER BY rowid"
                }
                return (selects, try selects.map { try Row.fetchAll(db, sql: $0) })
            }
            #expect(before.map(\.count).reduce(0, +) == (hasServerList ? 11 : 9))
            #expect(!selects.contains { $0.contains("browsesLive") })
            #expect(selects.contains { $0.contains("server_continue") } == hasServerList)
        }

        let database = try DatabaseManager.onDisk(url: url)
        let (after, live) = try database.dbQueue.read { db in
            try (selects.map { try Row.fetchAll(db, sql: $0) }, Bool.fetchAll(db, sql: "SELECT browsesLive FROM sources"))
        }
        for (index, select) in selects.enumerated() {
            #expect(after[index] == before[index], "\(select)")
        }
        #expect(live == [false, false])
        #expect(try database.dbQueue.read(DatabaseManager.migrator.hasCompletedMigrations))
        let catalog = CatalogStore(database: database)
        let server = Source(id: "server", kind: .taiyaku, name: "Server", baseURL: URL(string: "https://taiyaku.example"))
        #expect(try catalog.fetchSources() == [server, Source(
            id: "shelf", kind: .opds, name: "Shelf", baseURL: URL(string: "https://books.example/opds"),
            authRef: "shelf-password", browsesLive: false
        )])
        if !hasServerList {
            #expect(try catalog.fetchContinueReading().map(\.id) == ["a-2"])
            let card = ServerContinueCard(
                volumeID: "b-1", seriesID: "b", date: Date(timeIntervalSince1970: 300), isUpNext: false, place: nil
            )
            #expect(try catalog.replaceServerContinue([card], sourceID: server.id, changedVolumeIDs: []))
        }
        #expect(try catalog.fetchContinueReading().map(\.id) == ["b-1", "a-2"])
        #expect(try catalog.fetchReadHere(volumeID: "a-1") == Date(timeIntervalSince1970: 100))
        #expect(try ProgressStore(database: database).fetchProgress(volumeID: "a-2", editionKey: "en")?.pageIndex == 7)
    }

    // MARK: - App file paths

    private static let containerA = "/var/mobile/Containers/Data/Application/5B0C6E1A-7F0E-4C1B-9D55-0A7D1E2F3B44/Library/Application Support"
    private static let containerB = "/private/var/mobile/Containers/Data/Application/0E6C3F0D-52C5-4C0A-8A43-9F1B7B0D6A11/Library/Application Support"
    private static let importPath = "local/e476786b-09cc-405a-97cd-29e7f11fb5fb"

    private static func directories(in container: String) -> AppFileDirectories {
        AppFileDirectories(
            downloads: URL(fileURLWithPath: "\(container)/Downloads", isDirectory: true),
            localLibrary: URL(fileURLWithPath: "\(container)/LocalLibrary", isDirectory: true)
        )
    }

    @Test(arguments: [
        ("\(containerB)/Downloads/server/server_vol_comic-4b375768/default.cbz", "server/server_vol_comic-4b375768/default.cbz"),
        ("\(containerB.dropFirst("/private".count))/Downloads/server/server_vol_comic-4b375768/default.cbz", "server/server_vol_comic-4b375768/default.cbz"),
        ("\(containerA)/Downloads/server/server_vol_comic-4b375768/default.epub", "server/server_vol_comic-4b375768/default.epub"),
        ("server/server_vol_comic-4b375768/default.cbz", "server/server_vol_comic-4b375768/default.cbz"),
        ("/Users/me/Downloads/Manga/Series/vol.cbz", "/Users/me/Downloads/Manga/Series/vol.cbz"),
        ("\(containerA)/Other/server/server_vol_comic-4b375768/default.cbz", "\(containerA)/Other/server/server_vol_comic-4b375768/default.cbz"),
        ("", ""),
    ])
    func testDownloadPathsAreStoredRelativeToTheirDirectory(path: String, stored: String) {
        let files = Self.directories(in: Self.containerB)
        #expect(files.storedDownloadPath(path, sourceID: "server", volumeID: "server:vol:comic", editionKey: "default") == stored)
    }

    @Test(arguments: [containerA, containerB])
    func testLocalImportURLsResolveInTheCurrentContainer(writtenIn container: String) throws {
        let files = Self.directories(in: Self.containerB)
        for name in ["default.cbz", "default.epub", "cover.img"] {
            let old = URL(fileURLWithPath: "\(container)/LocalLibrary/\(Self.importPath)/\(name)")
            let current = URL(fileURLWithPath: "\(Self.containerB)/LocalLibrary/\(Self.importPath)/\(name)")
            let stored = files.storedURLString(old)
            #expect(stored == "taiyaku-local:///\(Self.importPath)/\(name)")
            #expect(files.url(fromStored: stored) == current)
            #expect(files.url(fromStored: old.absoluteString) == current)
        }
    }

    @Test(arguments: [
        "https://example.com/LocalLibrary/local/e476786b-09cc-405a-97cd-29e7f11fb5fb/cover.img",
        "file:///Users/me/LocalLibrary/local/mine/cover.img",
        "file:///Users/me/LocalLibrary/local/e476786b-09cc-405a-97cd-29e7f11fb5fb/notes.txt",
        "file:///Users/me/Comics/local/e476786b-09cc-405a-97cd-29e7f11fb5fb/default.cbz",
        "file:///Users/me/LocalLibrary/../e476786b-09cc-405a-97cd-29e7f11fb5fb/cover.img",
        "taiyaku-local:///../../taiyaku.sqlite",
        "taiyaku-local:///../e476786b-09cc-405a-97cd-29e7f11fb5fb/cover.img",
        "/covers/1.jpg",
    ])
    func testOtherCatalogURLsAreKeptAsTheyAre(string: String) throws {
        let files = Self.directories(in: Self.containerB)
        let url = try #require(URL(string: string))
        #expect(files.storedURLString(url) == string)
        // A file outside the local library keeps its row, but nothing is given a URL to open it by.
        #expect(files.url(fromStored: string) == (url.isFileURL || url.scheme == "taiyaku-local" ? nil : url))
    }

    @Test func testStoredPathsAreRewrittenInSeveralTransactions() throws {
        let db = try DatabaseManager.inMemory()
        let store = DownloadStore(database: db, files: Self.directories(in: Self.containerB))
        // Every third row names a file of the person's own, which keeps its path and must not stop the rest.
        let paths = (0..<1_000).map { index in
            index % 3 == 0 ? "/Users/me/\(index).cbz" : "\(Self.containerA)/Downloads/server/vol-\(index)/raw.cbz"
        }
        try db.dbQueue.write { db in
            for (index, path) in paths.enumerated() {
                try db.execute(
                    sql: "INSERT INTO downloads (sourceID, volumeID, editionKey, stateKind, localPath, updatedAt) VALUES ('server', ?, 'raw', 'completed', ?, 1)",
                    arguments: ["vol-\(index)", path]
                )
            }
        }

        try store.storeRelativePaths()

        let stored = try db.dbQueue.read { try String.fetchAll($0, sql: "SELECT localPath FROM downloads ORDER BY rowid") }
        #expect(stored == paths.enumerated().map { $0.offset % 3 == 0 ? $0.element : "server/vol-\($0.offset)/raw.cbz" })
    }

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

    /// The rows of one refresh share their statements, and so do the refreshes after it.
    @Test func testRowWithoutAValueTakesNoneFromTheRowBeforeIt() throws {
        let catalog = CatalogStore(database: try DatabaseManager.inMemory())
        let source = Source(id: "src", kind: .opds, name: "OPDS")
        try catalog.upsertSources([source])
        let series = Series(id: "ser", sourceID: source.id, title: "Series")
        func full(_ id: String, in seriesID: String = "ser") -> Volume {
            Volume(
                id: id, sourceID: source.id, seriesID: seriesID, title: id, volumeNumber: 1, volumeEnd: 2,
                coverURL: URL(string: "https://example.com/\(id).jpg"),
                editions: [Edition(
                    id: "\(id):raw", key: "raw", label: id, pageCount: 10, isDefault: true, volumeID: id,
                    remoteURL: URL(string: "https://example.com/\(id).cbz"),
                    streamMetadata: OPDSStreamMetadata(psePageCount: 10)
                )],
                author: "Author of \(id)", remoteWorkID: 7, serverReadState: .inProgress,
                serverPlace: ServerPlace(page: 3, percent: 30)
            )
        }
        func bare(_ id: String) -> Volume {
            Volume(
                id: id, sourceID: source.id, seriesID: series.id, title: id,
                editions: [Edition(id: "\(id):raw", key: "raw", label: id, pageCount: 0, isDefault: false, volumeID: id)]
            )
        }
        func store(_ volumes: [Volume]) throws {
            try catalog.upsertCatalog(sourceID: source.id, series: [series], volumes: volumes)
        }
        // A volume of a series that is not there ends a refresh in the middle of its rows.
        #expect(throws: DatabaseError.self) { try store([full("a"), full("b", in: "missing")]) }
        #expect(try catalog.fetchVolumes(seriesID: series.id).isEmpty)

        let volumes = [full("a"), bare("b"), full("c"), bare("d")]
        try store(volumes)
        for volume in volumes {
            #expect(try catalog.fetchVolume(id: volume.id) == volume)
        }
    }

    @Test("A volume is added only when the library has neither it nor one with its edition", arguments: [
        (volumeID: "stored", editionID: "new:default"), (volumeID: "other", editionID: "listing:default"),
    ])
    func addVolumeChangesNoStoredBook(volumeID: String, editionID: String) throws {
        let catalog = CatalogStore(database: try DatabaseManager.inMemory())
        let source = Source(id: "src", kind: .opds, name: "OPDS")
        try catalog.upsertSources([source])
        func book(
            _ id: String, editionID: String, title: String, number: Double, in series: String
        ) -> (volume: Volume, series: Series) {
            let edition = Edition(
                id: editionID, key: "default", label: title, pageCount: 10, isDefault: true, volumeID: id
            )
            return (
                Volume(
                    id: id, sourceID: source.id, seriesID: series, title: title, volumeNumber: number,
                    editions: [edition], author: title
                ),
                Series(id: series, sourceID: source.id, title: series, volumeCount: 1, unreadCount: 1)
            )
        }
        let first = book("stored", editionID: "listing:default", title: "First", number: 1, in: "a")
        #expect(try catalog.addVolume(first.volume, in: first.series))
        let volume = try #require(try catalog.fetchVolume(id: "stored"))
        #expect(volume.title == "First")
        #expect(volume.editions.map(\.id) == ["listing:default"])
        let series = try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true)
        #expect(series.map(\.id) == ["a"])

        let second = book(volumeID, editionID: editionID, title: "Second", number: 2, in: "b")
        #expect(try !catalog.addVolume(second.volume, in: second.series))
        #expect(try catalog.fetchVolume(id: "stored") == volume)
        #expect(try catalog.fetchVolume(id: "other") == nil)
        #expect(try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true) == series)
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

    @Test func testV5MigrationBackfillsStandaloneBooksAndCreatesLibraryTables() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v4-v5-migration-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("v4.sqlite")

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
            CREATE TABLE sources (id TEXT NOT NULL PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, baseURL TEXT, authRef TEXT);
            CREATE TABLE series (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, title TEXT NOT NULL, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, unreadCount INTEGER NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL);
            CREATE TABLE volumes (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, title TEXT NOT NULL, volumeNumber DOUBLE, coverURL TEXT, mediaKind TEXT NOT NULL);
            CREATE TABLE editions (id TEXT NOT NULL PRIMARY KEY, volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE, editionKey TEXT NOT NULL, label TEXT NOT NULL, pageCount INTEGER NOT NULL, isDefault BOOLEAN NOT NULL, mediaKind TEXT NOT NULL, remoteURL TEXT, streamMetadata BLOB);
            CREATE TABLE reading_progress (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, pageIndex INTEGER NOT NULL, totalPages INTEGER NOT NULL, isCompleted BOOLEAN NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, needsSync BOOLEAN NOT NULL DEFAULT 0, bookLocator BLOB, PRIMARY KEY (volumeID, editionKey));
            CREATE TABLE downloads (sourceID TEXT NOT NULL, volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, remoteURL TEXT, stateKind TEXT NOT NULL, bytesReceived INTEGER NOT NULL DEFAULT 0, totalBytes INTEGER, localPath TEXT, byteSize INTEGER NOT NULL DEFAULT 0, errorReason TEXT, updatedAt DOUBLE NOT NULL, PRIMARY KEY (sourceID, volumeID, editionKey));
            CREATE TABLE regroup_breakpoints (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, breakpointsJSON TEXT NOT NULL, updatedAt DOUBLE NOT NULL, PRIMARY KEY (volumeID, editionKey));

            INSERT INTO sources VALUES ('src', 'taiyaku', 'Taiyaku', 'https://taiyaku.example.com', NULL);
            INSERT INTO sources VALUES ('opds', 'opds', 'Komga', 'https://komga.example.com', NULL);
            INSERT INTO sources VALUES ('local', 'local', 'Local', NULL, NULL);

            INSERT INTO series VALUES ('src:series:7', 'src', 'Series 7', NULL, 2, 2, 1000);
            INSERT INTO series VALUES ('src:unfiled:kokoro', 'src', 'Kokoro', NULL, 1, 1, 1000);
            INSERT INTO series VALUES ('opds:standalone:pub1', 'opds', 'Pub 1', NULL, 1, 1, 1000);
            INSERT INTO series VALUES ('local:series:solo', 'local', 'Solo Local', NULL, 1, 1, 1000);
            INSERT INTO series VALUES ('local:series:multi', 'local', 'Multi Local', NULL, 2, 2, 1000);

            INSERT INTO volumes VALUES ('src:work:s7v1', 'src', 'src:series:7', 'Vol 1', 1, NULL, 'comic');
            INSERT INTO volumes VALUES ('src:work:s7v2', 'src', 'src:series:7', 'Vol 2', 2, NULL, 'comic');
            INSERT INTO volumes VALUES ('src:work:kokoro', 'src', 'src:unfiled:kokoro', 'Kokoro', NULL, NULL, 'epub');
            INSERT INTO volumes VALUES ('opds:vol:pub1', 'opds', 'opds:standalone:pub1', 'Pub 1', NULL, NULL, 'epub');
            INSERT INTO volumes VALUES ('local:vol:solo', 'local', 'local:series:solo', 'Solo Local', 1, NULL, 'comic');
            INSERT INTO volumes VALUES ('local:vol:m1', 'local', 'local:series:multi', 'Vol 1', 1, NULL, 'comic');
            INSERT INTO volumes VALUES ('local:vol:m2', 'local', 'local:series:multi', 'Vol 2', 2, NULL, 'comic');

            INSERT INTO editions VALUES ('src:work:kokoro:raw', 'src:work:kokoro', 'raw', 'Raw', 0, 1, 'epub', NULL, NULL);
            INSERT INTO editions VALUES ('src:work:kokoro:en', 'src:work:kokoro', 'en', 'English', 0, 0, 'epub', NULL, NULL);
            INSERT INTO editions VALUES ('opds:vol:pub1:epub', 'opds:vol:pub1', 'epub', 'EPUB', 0, 1, 'epub', NULL, NULL);
            INSERT INTO editions VALUES ('local:vol:solo:cbz', 'local:vol:solo', 'cbz', 'CBZ', 40, 1, 'comic', NULL, NULL);
            """
            #expect(sqlite3_exec(dbPtr, setupSQL, nil, nil, nil) == SQLITE_OK)
        }

        do {
            _ = try DatabaseManager.onDisk(url: dbURL)
        }

        var verifyHandle: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &verifyHandle) == SQLITE_OK)
        let dbPtr = try #require(verifyHandle)
        defer { sqlite3_close(dbPtr) }
        #expect(sqlite3_exec(dbPtr, "PRAGMA foreign_keys = ON;", nil, nil, nil) == SQLITE_OK)

        struct SeriesRow {
            let itemKind: String
            let editionCount: Int
            let standaloneVolumeID: String?
        }

        var rows: [String: SeriesRow] = [:]
        var stmt: OpaquePointer?
        let selectSQL = "SELECT id, itemKind, editionCount, standaloneVolumeID FROM series;"
        #expect(sqlite3_prepare_v2(dbPtr, selectSQL, -1, &stmt, nil) == SQLITE_OK)
        let prepared = try #require(stmt)
        defer { sqlite3_finalize(prepared) }
        while sqlite3_step(prepared) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(prepared, 0))
            let itemKind = String(cString: sqlite3_column_text(prepared, 1))
            let editionCount = Int(sqlite3_column_int64(prepared, 2))
            let standaloneVolumeID: String? = if sqlite3_column_type(prepared, 3) == SQLITE_NULL {
                nil
            } else {
                String(cString: sqlite3_column_text(prepared, 3))
            }
            rows[id] = SeriesRow(
                itemKind: itemKind,
                editionCount: editionCount,
                standaloneVolumeID: standaloneVolumeID
            )
        }

        #expect(rows["src:series:7"]?.itemKind == "series")
        #expect(rows["src:series:7"]?.standaloneVolumeID == nil)
        #expect(rows["src:series:7"]?.editionCount == 1)

        #expect(rows["src:unfiled:kokoro"]?.itemKind == "book")
        #expect(rows["src:unfiled:kokoro"]?.standaloneVolumeID == "src:work:kokoro")
        #expect(rows["src:unfiled:kokoro"]?.editionCount == 2)

        #expect(rows["opds:standalone:pub1"]?.itemKind == "book")
        #expect(rows["opds:standalone:pub1"]?.standaloneVolumeID == "opds:vol:pub1")
        #expect(rows["opds:standalone:pub1"]?.editionCount == 1)

        #expect(rows["local:series:solo"]?.itemKind == "book")
        #expect(rows["local:series:solo"]?.standaloneVolumeID == "local:vol:solo")
        #expect(rows["local:series:solo"]?.editionCount == 1)

        #expect(rows["local:series:multi"]?.itemKind == "series")
        #expect(rows["local:series:multi"]?.standaloneVolumeID == nil)

        let insertLibrarySQL = """
        INSERT INTO taiyaku_libraries (id, sourceID, remoteID, name, scanned, sortOrder)
        VALUES ('src:lib:1', 'src', 1, 'Manga', 1, 0);
        INSERT INTO taiyaku_library_series (libraryID, seriesID, sourceID, coverURL, volumeCount, editionCount, unreadCount, sortOrder)
        VALUES ('src:lib:1', 'src:series:7', 'src', NULL, 2, 1, 2, 0);
        INSERT INTO taiyaku_library_volumes (libraryID, volumeID, sourceID)
        VALUES ('src:lib:1', 'src:work:s7v1', 'src');
        """
        #expect(sqlite3_exec(dbPtr, insertLibrarySQL, nil, nil, nil) == SQLITE_OK)

        func rowCount(in table: String) -> Int {
            var countStmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(dbPtr, "SELECT COUNT(*) FROM \(table);", -1, &countStmt, nil) == SQLITE_OK)
            guard let query = countStmt else {
                Issue.record("Failed to prepare COUNT(*) query for \(table)")
                return -1
            }
            defer { sqlite3_finalize(query) }
            #expect(sqlite3_step(query) == SQLITE_ROW)
            return Int(sqlite3_column_int64(query, 0))
        }

        #expect(rowCount(in: "taiyaku_libraries") == 1)
        #expect(rowCount(in: "taiyaku_library_series") == 1)
        #expect(rowCount(in: "taiyaku_library_volumes") == 1)

        #expect(sqlite3_exec(dbPtr, "DELETE FROM sources WHERE id = 'src';", nil, nil, nil) == SQLITE_OK)
        #expect(rowCount(in: "taiyaku_libraries") == 0)
        #expect(rowCount(in: "taiyaku_library_series") == 0)
        #expect(rowCount(in: "taiyaku_library_volumes") == 0)
    }

    @Test func testTaiyakuLibrariesAndSharedDirectoryPerLibraryProjection() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)
        let downloadStore = DownloadStore(database: db)

        let source = Source(
            id: "src-tyk",
            kind: .taiyaku,
            name: "Home Taiyaku",
            baseURL: URL(string: "https://taiyaku.example.com")
        )
        try catalog.upsertSources([source])

        let sharedSeries = Series(
            id: "src-tyk:series:1",
            sourceID: source.id,
            title: "Shared Title",
            coverURL: URL(string: "https://taiyaku.example.com/covers/global.jpg"),
            volumeCount: 4,
            unreadCount: 3,
            updatedAt: Date(timeIntervalSince1970: 1_000),
            itemKind: .series,
            editionCount: 2
        )
        let mangaOnlySeries = Series(
            id: "src-tyk:series:2",
            sourceID: source.id,
            title: "Manga Only",
            coverURL: URL(string: "https://taiyaku.example.com/covers/manga-only.jpg"),
            volumeCount: 2,
            unreadCount: 2,
            updatedAt: Date(timeIntervalSince1970: 2_000),
            itemKind: .series,
            editionCount: 1
        )
        let standaloneBook = Series(
            id: "src-tyk:unfiled:kokoro",
            sourceID: source.id,
            title: "Kokoro",
            coverURL: URL(string: "https://taiyaku.example.com/covers/kokoro.jpg"),
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 3_000),
            itemKind: .book,
            editionCount: 2,
            standaloneVolumeID: "src-tyk:work:kokoro"
        )

        let vSharedManga = Volume(
            id: "src-tyk:work:shared-m1",
            sourceID: source.id,
            seriesID: sharedSeries.id,
            title: "Shared Manga 1",
            volumeNumber: 1,
            mediaKind: .comic
        )
        let vSharedBook = Volume(
            id: "src-tyk:work:shared-b1",
            sourceID: source.id,
            seriesID: sharedSeries.id,
            title: "Shared Novel 1",
            volumeNumber: 1,
            mediaKind: .epub
        )
        let vMangaOnly = Volume(
            id: "src-tyk:work:m-only-1",
            sourceID: source.id,
            seriesID: mangaOnlySeries.id,
            title: "Manga Only 1",
            volumeNumber: 1,
            mediaKind: .comic
        )
        let vBook = Volume(
            id: "src-tyk:work:kokoro",
            sourceID: source.id,
            seriesID: standaloneBook.id,
            title: "Kokoro",
            mediaKind: .epub
        )

        let edBookRaw = Edition(
            id: "ed-kokoro-raw",
            key: "raw",
            label: "Japanese",
            pageCount: 0,
            isDefault: true,
            mediaKind: .epub,
            volumeID: vBook.id
        )
        let edBookEn = Edition(
            id: "ed-kokoro-en",
            key: "en",
            label: "English",
            pageCount: 0,
            isDefault: false,
            mediaKind: .epub,
            volumeID: vBook.id
        )

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [sharedSeries, mangaOnlySeries, standaloneBook],
            volumes: [vSharedManga, vSharedBook, vMangaOnly, vBook],
            editions: [edBookRaw, edBookEn]
        )

        // Verify new series metadata fields round-trip on unscoped fetchSeries.
        let unscopedSeries = try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true)
        let fetchedBook = try #require(unscopedSeries.first { $0.id == standaloneBook.id })
        #expect(fetchedBook.itemKind == .book)
        #expect(fetchedBook.editionCount == 2)
        #expect(fetchedBook.standaloneVolumeID == vBook.id)

        let libManga = TaiyakuLibrary(
            id: "src-tyk:lib:1",
            sourceID: source.id,
            remoteID: 1,
            name: "Manga",
            scanned: true,
            sortOrder: 0
        )
        let libBooks = TaiyakuLibrary(
            id: "src-tyk:lib:2",
            sourceID: source.id,
            remoteID: 2,
            name: "Books",
            scanned: true,
            sortOrder: 1
        )
        let libStale = TaiyakuLibrary(
            id: "src-tyk:lib:99",
            sourceID: source.id,
            remoteID: 99,
            name: "Removed",
            scanned: false,
            sortOrder: 2
        )

        // Seed including a stale library first, then sync with only libManga + libBooks.
        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [libBooks, libManga, libStale],
            seriesMemberships: [],
            volumeMemberships: []
        )
        #expect(try catalog.fetchTaiyakuLibraries(sourceID: source.id).map(\.id) == [libManga.id, libBooks.id, libStale.id])

        let mangaCover = URL(string: "https://taiyaku.example.com/covers/shared-manga.jpg")!
        let booksCover = URL(string: "https://taiyaku.example.com/covers/shared-books.jpg")!
        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [libBooks, libManga],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(
                    libraryID: libManga.id,
                    seriesID: mangaOnlySeries.id,
                    sourceID: source.id,
                    coverURL: nil,
                    volumeCount: 2,
                    editionCount: 1,
                    unreadCount: 2,
                    sortOrder: 0
                ),
                TaiyakuLibrarySeriesMembership(
                    libraryID: libManga.id,
                    seriesID: sharedSeries.id,
                    sourceID: source.id,
                    coverURL: mangaCover,
                    volumeCount: 3,
                    editionCount: 1,
                    unreadCount: 2,
                    sortOrder: 1
                ),
                TaiyakuLibrarySeriesMembership(
                    libraryID: libBooks.id,
                    seriesID: sharedSeries.id,
                    sourceID: source.id,
                    coverURL: booksCover,
                    volumeCount: 1,
                    editionCount: 2,
                    unreadCount: 1,
                    sortOrder: 0
                ),
                TaiyakuLibrarySeriesMembership(
                    libraryID: libBooks.id,
                    seriesID: standaloneBook.id,
                    sourceID: source.id,
                    coverURL: nil,
                    volumeCount: 1,
                    editionCount: 2,
                    unreadCount: 1,
                    sortOrder: 1
                ),
            ],
            volumeMemberships: [
                TaiyakuLibraryVolumeMembership(libraryID: libManga.id, volumeID: vSharedManga.id, sourceID: source.id),
                TaiyakuLibraryVolumeMembership(libraryID: libBooks.id, volumeID: vSharedBook.id, sourceID: source.id),
                TaiyakuLibraryVolumeMembership(libraryID: libBooks.id, volumeID: vBook.id, sourceID: source.id),
            ]
        )

        let libraries = try catalog.fetchTaiyakuLibraries(sourceID: source.id)
        #expect(libraries == [libManga, libBooks])

        // Per-library series projection uses membership sort order, counts, and covers.
        let mangaSeries = try catalog.fetchSeries(
            sourceID: source.id,
            taiyakuLibraryID: libManga.id,
            includeEPUBOnly: true
        )
        #expect(mangaSeries.map(\.id) == [mangaOnlySeries.id, sharedSeries.id])
        #expect(mangaSeries[1].volumeCount == 3)
        #expect(mangaSeries[1].editionCount == 1)
        #expect(mangaSeries[1].unreadCount == 2)
        #expect(mangaSeries[1].coverURL == mangaCover)

        let booksSeries = try catalog.fetchSeries(
            sourceID: source.id,
            taiyakuLibraryID: libBooks.id,
            includeEPUBOnly: true
        )
        #expect(booksSeries.map(\.id) == [sharedSeries.id, standaloneBook.id])
        #expect(booksSeries[0].volumeCount == 1)
        #expect(booksSeries[0].editionCount == 2)
        #expect(booksSeries[0].unreadCount == 1)
        #expect(booksSeries[0].coverURL == booksCover)
        #expect(booksSeries[1].coverURL == nil)
        #expect(booksSeries[1].itemKind == .book)
        #expect(booksSeries[1].standaloneVolumeID == vBook.id)

        // Scoped includeEPUBOnly: false excludes series whose library-scoped volumes are all EPUB.
        let booksNonEPUB = try catalog.fetchSeries(
            sourceID: source.id,
            taiyakuLibraryID: libBooks.id,
            includeEPUBOnly: false
        )
        #expect(booksNonEPUB.isEmpty)

        // Scoped fetchSeries without sourceID still filters by taiyakuLibraryID.
        let mangaSeriesAnySource = try catalog.fetchSeries(
            taiyakuLibraryID: libManga.id,
            includeEPUBOnly: false
        )
        #expect(mangaSeriesAnySource.map(\.id) == [mangaOnlySeries.id, sharedSeries.id])

        // Reading progress and download state for Continue Reading + fetchVolume(id:).
        try progressStore.saveProgress(
            ReadingProgress(volumeID: vSharedManga.id, editionKey: "raw", pageIndex: 10, totalPages: 100, updatedAt: Date(timeIntervalSince1970: 5_000)),
            needsSync: false
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: vMangaOnly.id, editionKey: "raw", pageIndex: 5, totalPages: 100, updatedAt: Date(timeIntervalSince1970: 4_000)),
            needsSync: false
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: vSharedBook.id, editionKey: "raw", pageIndex: 20, totalPages: 100, updatedAt: Date(timeIntervalSince1970: 6_000)),
            needsSync: false
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: vBook.id, editionKey: "raw", pageIndex: 35, totalPages: 100, updatedAt: Date(timeIntervalSince1970: 7_000)),
            needsSync: false
        )
        try downloadStore.updateState(
            sourceID: source.id,
            volumeID: vBook.id,
            editionKey: "raw",
            state: .completed(localPath: "/Downloads/kokoro.epub", byteSize: 4_096)
        )

        let mangaContinue = try catalog.fetchContinueReading(
            limit: 10,
            sourceID: source.id,
            taiyakuLibraryID: libManga.id,
            includeEPUB: true
        )
        #expect(mangaContinue.map(\.id) == [vSharedManga.id, vMangaOnly.id])

        let booksContinue = try catalog.fetchContinueReading(
            limit: 10,
            sourceID: source.id,
            taiyakuLibraryID: libBooks.id,
            includeEPUB: true
        )
        #expect(booksContinue.map(\.id) == [vBook.id, vSharedBook.id])

        let hydratedBookVolume = try #require(try catalog.fetchVolume(id: vBook.id, includeEPUB: true))
        #expect(hydratedBookVolume.id == vBook.id)
        #expect(hydratedBookVolume.progress?.pageIndex == 35)
        #expect(hydratedBookVolume.editions.count == 2)
        let rawEdition = try #require(hydratedBookVolume.editions.first { $0.key == "raw" })
        #expect(rawEdition.downloadState == .completed(localPath: "/Downloads/kokoro.epub", byteSize: 4_096))
        #expect(try catalog.fetchVolume(id: vBook.id, includeEPUB: false) == nil)
    }

    @Test func testGridOnlyRefreshPreservesUntouchedSeriesVolumesAndPrunesRemoved() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)
        let downloadStore = DownloadStore(database: db)

        let source = Source(id: "src-grid", kind: .taiyaku, name: "Taiyaku")
        try catalog.upsertSources([source])

        let s1 = Series(id: "src-grid:series:1", sourceID: source.id, title: "Original S1", volumeCount: 1, unreadCount: 1)
        let s2 = Series(id: "src-grid:series:2", sourceID: source.id, title: "Removed S2", volumeCount: 1, unreadCount: 1)
        let b1 = Series(
            id: "src-grid:unfiled:b1",
            sourceID: source.id,
            title: "Book 1",
            volumeCount: 1,
            unreadCount: 1,
            itemKind: .book,
            editionCount: 2,
            standaloneVolumeID: "src-grid:work:b1"
        )

        let v1 = Volume(id: "src-grid:work:v1", sourceID: source.id, seriesID: s1.id, title: "S1 Vol 1", volumeNumber: 1)
        let v2 = Volume(id: "src-grid:work:v2", sourceID: source.id, seriesID: s2.id, title: "S2 Vol 1", volumeNumber: 1)
        let vB1 = Volume(id: "src-grid:work:b1", sourceID: source.id, seriesID: b1.id, title: "Book 1", mediaKind: .epub)

        let ed1 = Edition(id: "ed-v1-raw", key: "raw", label: "Raw", pageCount: 180, isDefault: true, volumeID: v1.id)
        let ed2 = Edition(id: "ed-v2-raw", key: "raw", label: "Raw", pageCount: 160, isDefault: true, volumeID: v2.id)
        let edB1Keep = Edition(id: "ed-b1-raw", key: "raw", label: "Raw", pageCount: 0, isDefault: true, mediaKind: .epub, volumeID: vB1.id)
        let edB1Stale = Edition(id: "ed-b1-old", key: "old", label: "Old", pageCount: 0, isDefault: false, mediaKind: .epub, volumeID: vB1.id)

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [s1, s2, b1],
            volumes: [v1, v2, vB1],
            editions: [ed1, ed2, edB1Keep, edB1Stale]
        )

        try progressStore.saveProgress(
            ReadingProgress(volumeID: v1.id, editionKey: "raw", pageIndex: 44, totalPages: 180, updatedAt: Date(timeIntervalSince1970: 2_000)),
            needsSync: false
        )
        try downloadStore.updateState(
            sourceID: source.id,
            volumeID: v1.id,
            editionKey: "raw",
            state: .completed(localPath: "/Downloads/v1.cbz", byteSize: 9_876)
        )

        // Grid-only refresh: rename s1 (no volumes returned), update b1 (dropping edB1Stale), omit s2.
        let s1Renamed = Series(id: s1.id, sourceID: source.id, title: "Renamed S1", volumeCount: 1, unreadCount: 1)
        let b1Updated = Series(
            id: b1.id,
            sourceID: source.id,
            title: "Book 1 Updated",
            volumeCount: 1,
            unreadCount: 1,
            itemKind: .book,
            editionCount: 1,
            standaloneVolumeID: vB1.id
        )

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [s1Renamed, b1Updated],
            volumes: [vB1],
            editions: [edB1Keep],
            pruneMissing: true,
            pruneVolumesOnlyForSeriesIDs: Set([b1.id])
        )

        let seriesAfter = try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true)
        #expect(Set(seriesAfter.map(\.id)) == [s1.id, b1.id])
        #expect(seriesAfter.first { $0.id == s1.id }?.title == "Renamed S1")
        #expect(seriesAfter.first { $0.id == b1.id }?.title == "Book 1 Updated")

        // s1's cached volume, edition, download, and reading progress remain intact.
        let s1Volumes = try catalog.fetchVolumes(seriesID: s1.id, includeEPUB: true)
        #expect(s1Volumes.map(\.id) == [v1.id])
        #expect(s1Volumes[0].progress?.pageIndex == 44)
        #expect(s1Volumes[0].editions.map(\.id) == [ed1.id])
        #expect(s1Volumes[0].editions[0].downloadState == .completed(localPath: "/Downloads/v1.cbz", byteSize: 9_876))

        // s2 and its volume/edition were removed.
        #expect(try catalog.fetchVolumes(seriesID: s2.id, includeEPUB: true).isEmpty)
        #expect(try catalog.fetchVolume(id: v2.id) == nil)

        // b1's stale edition was pruned while edB1Keep remained.
        #expect(try catalog.fetchEditions(volumeID: vB1.id).map(\.id) == [edB1Keep.id])

        // Empty pruneVolumesOnlyForSeriesIDs still prunes deleted series while keeping surviving series volumes.
        let libGrid = TaiyakuLibrary(id: "src-grid:lib:1", sourceID: source.id, remoteID: 1, name: "All", scanned: true, sortOrder: 0)
        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [libGrid],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(libraryID: libGrid.id, seriesID: s1.id, sourceID: source.id, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libGrid.id, seriesID: b1.id, sourceID: source.id, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 1),
            ],
            volumeMemberships: [
                TaiyakuLibraryVolumeMembership(libraryID: libGrid.id, volumeID: v1.id, sourceID: source.id),
                TaiyakuLibraryVolumeMembership(libraryID: libGrid.id, volumeID: vB1.id, sourceID: source.id),
            ]
        )
        // Pruning volume memberships only for b1 preserves hydrated volume membership for s1.
        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [libGrid],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(libraryID: libGrid.id, seriesID: s1.id, sourceID: source.id, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libGrid.id, seriesID: b1.id, sourceID: source.id, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 1),
            ],
            volumeMemberships: [],
            pruneVolumeMembershipsForSeriesIDs: Set([b1.id])
        )
        #expect(try catalog.fetchVolumes(seriesID: s1.id, taiyakuLibraryID: libGrid.id, includeEPUB: true).map(\.id) == [v1.id])

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [s1Renamed],
            volumes: [],
            editions: [],
            pruneMissing: true,
            pruneVolumesOnlyForSeriesIDs: Set()
        )
        #expect(try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true).map(\.id) == [s1.id])
        #expect(try catalog.fetchVolumes(seriesID: s1.id, includeEPUB: true).map(\.id) == [v1.id])
        #expect(try catalog.fetchVolume(id: vB1.id) == nil)
    }

    @Test func testUpsertSeriesDetailScopedLibraryPreservesSiblingLibraryVolumes() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)

        let source = Source(id: "src-shared", kind: .taiyaku, name: "Taiyaku")
        try catalog.upsertSources([source])

        let s1 = Series(
            id: "src-shared:series:1",
            sourceID: source.id,
            title: "Shared Series",
            coverURL: nil,
            volumeCount: 2,
            unreadCount: 2
        )
        let vA = Volume(id: "src-shared:work:vA", sourceID: source.id, seriesID: s1.id, title: "Vol A Old", volumeNumber: 1)
        let vB = Volume(id: "src-shared:work:vB", sourceID: source.id, seriesID: s1.id, title: "Vol B", volumeNumber: 2)
        let edA = Edition(id: "ed-vA-raw", key: "raw", label: "Raw", pageCount: 100, isDefault: true, volumeID: vA.id)
        let edAStale = Edition(id: "ed-vA-old", key: "old", label: "Old", pageCount: 100, isDefault: false, volumeID: vA.id)
        let edB = Edition(id: "ed-vB-raw", key: "raw", label: "Raw", pageCount: 120, isDefault: true, volumeID: vB.id)

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [s1],
            volumes: [vA, vB],
            editions: [edA, edAStale, edB]
        )

        let libA = TaiyakuLibrary(id: "src-shared:lib:1", sourceID: source.id, remoteID: 1, name: "Library A", scanned: true, sortOrder: 0)
        let libB = TaiyakuLibrary(id: "src-shared:lib:2", sourceID: source.id, remoteID: 2, name: "Library B", scanned: true, sortOrder: 1)
        let libBCover = URL(string: "https://taiyaku.example.com/covers/libB.jpg")!

        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [libA, libB],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(libraryID: libA.id, seriesID: s1.id, sourceID: source.id, coverURL: nil, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libB.id, seriesID: s1.id, sourceID: source.id, coverURL: libBCover, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 0),
            ],
            volumeMemberships: [
                TaiyakuLibraryVolumeMembership(libraryID: libA.id, volumeID: vA.id, sourceID: source.id),
                TaiyakuLibraryVolumeMembership(libraryID: libB.id, volumeID: vB.id, sourceID: source.id),
            ]
        )

        let libACover = URL(string: "https://taiyaku.example.com/covers/libA.jpg")!
        let s1LibAUpdated = Series(
            id: s1.id,
            sourceID: source.id,
            title: "Shared Series Renamed",
            coverURL: libACover,
            volumeCount: 1,
            unreadCount: 0,
            editionCount: 1
        )
        let vAUpdated = Volume(
            id: vA.id,
            sourceID: source.id,
            seriesID: s1.id,
            title: "Vol A Updated",
            volumeNumber: 1
        )
        let edAUpdated = Edition(
            id: edA.id,
            key: "raw",
            label: "Raw HD",
            pageCount: 110,
            isDefault: true,
            volumeID: vAUpdated.id
        )

        try catalog.upsertSeriesDetail(
            sourceID: source.id,
            series: s1LibAUpdated,
            volumes: [vAUpdated],
            editions: [edAUpdated],
            taiyakuLibraryID: libA.id
        )

        // vB must NEVER be deleted from volumes when hydrating libA.
        let persistedVB = try #require(try catalog.fetchVolume(id: vB.id))
        #expect(persistedVB.title == "Vol B")
        #expect(persistedVB.editions.map(\.id) == [edB.id])

        // Scoped volume queries return each library's respective volumes; sibling/existing editions on
        // shared works are preserved (not pruned by a library-scoped detail payload).
        let libAVolumes = try catalog.fetchVolumes(seriesID: s1.id, taiyakuLibraryID: libA.id, includeEPUB: true)
        #expect(libAVolumes.map(\.id) == [vAUpdated.id])
        #expect(libAVolumes[0].title == "Vol A Updated")
        #expect(libAVolumes[0].editions.map(\.id) == [edAUpdated.id, edAStale.id])
        #expect(libAVolumes[0].editions[0].label == "Raw HD")

        let libBVolumes = try catalog.fetchVolumes(seriesID: s1.id, taiyakuLibraryID: libB.id, includeEPUB: true)
        #expect(libBVolumes.map(\.id) == [vB.id])
        #expect(libBVolumes[0].title == "Vol B")

        // Scoped series rows reflect per-library counts/covers while preserving sibling counts.
        let libASeries = try #require(try catalog.fetchSeries(sourceID: source.id, taiyakuLibraryID: libA.id, includeEPUBOnly: true).first)
        #expect(libASeries.title == "Shared Series Renamed")
        #expect(libASeries.coverURL == libACover)
        #expect(libASeries.unreadCount == 0)

        let libBSeries = try #require(try catalog.fetchSeries(sourceID: source.id, taiyakuLibraryID: libB.id, includeEPUBOnly: true).first)
        #expect(libBSeries.title == "Shared Series Renamed")
        #expect(libBSeries.coverURL == libBCover)
        #expect(libBSeries.unreadCount == 1)

        // Global series.coverURL was filled when previously NULL, and is not overwritten by subsequent scoped detail.
        let globalSeries = try #require(try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true).first)
        #expect(globalSeries.coverURL == libACover)
        #expect(globalSeries.volumeCount == 2)

        // Second scoped detail with a different coverURL must NOT overwrite non-null global series.coverURL.
        let s1LibBUpdated = Series(
            id: s1.id,
            sourceID: source.id,
            title: "Shared Series Renamed",
            coverURL: libBCover,
            volumeCount: 1,
            unreadCount: 1,
            editionCount: 1
        )
        try catalog.upsertSeriesDetail(
            sourceID: source.id,
            series: s1LibBUpdated,
            volumes: [vB],
            editions: [edB],
            taiyakuLibraryID: libB.id
        )
        let globalAfterLibB = try #require(try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true).first)
        #expect(globalAfterLibB.coverURL == libACover)

        // Global upsertSeriesDetail (taiyakuLibraryID == nil) prunes stale volumes/editions for that series.
        try catalog.upsertSeriesDetail(
            sourceID: source.id,
            series: Series(id: s1.id, sourceID: source.id, title: "Global Refresh", coverURL: libBCover, volumeCount: 1, unreadCount: 1),
            volumes: [vAUpdated],
            editions: [edAUpdated],
            taiyakuLibraryID: nil
        )
        let globalVolumes = try catalog.fetchVolumes(seriesID: s1.id, includeEPUB: true)
        #expect(globalVolumes.map(\.id) == [vAUpdated.id])
        #expect(globalVolumes[0].editions.map(\.id) == [edAUpdated.id])
        #expect(try catalog.fetchVolume(id: vB.id) == nil)
    }

    enum ScopedCoverWrite {
        case detail
        case grid
    }

    @Test(arguments: [ScopedCoverWrite.detail, .grid]) func testScopedCoverReset(write: ScopedCoverWrite) throws {
        let catalog = CatalogStore(database: try DatabaseManager.inMemory())
        let source = Source(id: "src-cover", kind: .taiyaku, name: "Taiyaku")
        let libA = TaiyakuLibrary(id: "src-cover:lib:1", sourceID: source.id, remoteID: 1, name: "Library A")
        let libB = TaiyakuLibrary(id: "src-cover:lib:2", sourceID: source.id, remoteID: 2, name: "Library B")
        let globalCover = try #require(URL(string: "https://taiyaku.example.com/covers/global.jpg"))
        let customCover = try #require(URL(string: "https://taiyaku.example.com/covers/lib-a.jpg"))
        let siblingCover = try #require(URL(string: "https://taiyaku.example.com/covers/lib-b.jpg"))
        let replacementCover = try #require(URL(string: "https://taiyaku.example.com/covers/lib-a-replacement.jpg"))
        let series = Series(id: "src-cover:series:1", sourceID: source.id, title: "Shared Series", coverURL: globalCover)
        try catalog.upsertSources([source])
        try catalog.upsertCatalog(sourceID: source.id, series: [series], volumes: [], editions: [])

        func writeGrid(coverURL: URL?) throws {
            try catalog.upsertTaiyakuLibraries(
                sourceID: source.id,
                libraries: [libA, libB],
                seriesMemberships: [
                    TaiyakuLibrarySeriesMembership(libraryID: libA.id, seriesID: series.id, sourceID: source.id, coverURL: coverURL),
                    TaiyakuLibrarySeriesMembership(libraryID: libB.id, seriesID: series.id, sourceID: source.id, coverURL: siblingCover),
                ],
                volumeMemberships: []
            )
        }

        func expectCovers(libraryACover: URL?) throws {
            let libraryA = try #require(try catalog.fetchSeries(
                sourceID: source.id, taiyakuLibraryID: libA.id, includeEPUBOnly: true
            ).first { $0.id == series.id })
            let libraryB = try #require(try catalog.fetchSeries(
                sourceID: source.id, taiyakuLibraryID: libB.id, includeEPUBOnly: true
            ).first { $0.id == series.id })
            let global = try #require(try catalog.fetchSeries(
                sourceID: source.id, includeEPUBOnly: true
            ).first { $0.id == series.id })
            #expect(libraryA.coverURL == libraryACover)
            #expect(libraryB.coverURL == siblingCover)
            #expect(global.coverURL == globalCover)
        }

        try writeGrid(coverURL: customCover)
        try expectCovers(libraryACover: customCover)

        for coverURL in [nil, replacementCover] {
            switch write {
            case .detail:
                var detail = series
                detail.coverURL = coverURL
                try catalog.upsertSeriesDetail(sourceID: source.id, series: detail, volumes: [], taiyakuLibraryID: libA.id)
            case .grid:
                try writeGrid(coverURL: coverURL)
            }
            try expectCovers(libraryACover: coverURL)
        }
    }

    @Test func testUpsertSeriesDetailScopedLibraryPreservesSiblingLibraryEditionsOnSharedVolume() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)

        let source = Source(id: "src-shared-ed", kind: .taiyaku, name: "Taiyaku")
        try catalog.upsertSources([source])

        let series = Series(
            id: "src-shared-ed:series:1",
            sourceID: source.id,
            title: "Shared Editions Series",
            volumeCount: 1,
            unreadCount: 1
        )
        let libA = TaiyakuLibrary(id: "src-shared-ed:lib:1", sourceID: source.id, remoteID: 1, name: "Raw Library", scanned: true, sortOrder: 0)
        let libB = TaiyakuLibrary(id: "src-shared-ed:lib:2", sourceID: source.id, remoteID: 2, name: "EN Library", scanned: true, sortOrder: 1)

        try catalog.upsertCatalog(sourceID: source.id, series: [series], volumes: [], editions: [])
        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [libA, libB],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(libraryID: libA.id, seriesID: series.id, sourceID: source.id, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libB.id, seriesID: series.id, sourceID: source.id, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 0),
            ],
            volumeMemberships: []
        )

        let sharedVolume = Volume(
            id: "src-shared-ed:work:v1",
            sourceID: source.id,
            seriesID: series.id,
            title: "Volume 1",
            volumeNumber: 1
        )
        let edRaw = Edition(
            id: "\(sharedVolume.id):raw",
            key: "raw",
            label: "Raw",
            pageCount: 180,
            isDefault: true,
            volumeID: sharedVolume.id
        )
        let edEN = Edition(
            id: "\(sharedVolume.id):en",
            key: "en",
            label: "English",
            pageCount: 182,
            isDefault: false,
            volumeID: sharedVolume.id
        )

        // Hydrate libB first (inserting `en` for the shared volume).
        try catalog.upsertSeriesDetail(
            sourceID: source.id,
            series: series,
            volumes: [sharedVolume],
            editions: [edEN],
            taiyakuLibraryID: libB.id
        )
        #expect(try catalog.fetchEditions(volumeID: sharedVolume.id).map(\.key) == ["en"])

        // Hydrate libA returning only `raw` for the SAME volumeID.
        try catalog.upsertSeriesDetail(
            sourceID: source.id,
            series: series,
            volumes: [sharedVolume],
            editions: [edRaw],
            taiyakuLibraryID: libA.id
        )

        // Both `raw` and `en` must remain persisted on the shared volume.
        let persistedKeys = Set(try catalog.fetchEditions(volumeID: sharedVolume.id).map(\.key))
        #expect(persistedKeys == ["raw", "en"])

        // Global detail (taiyakuLibraryID == nil) still prunes editions omitted from the global response.
        try catalog.upsertSeriesDetail(
            sourceID: source.id,
            series: series,
            volumes: [sharedVolume],
            editions: [edRaw],
            taiyakuLibraryID: nil
        )
        #expect(try catalog.fetchEditions(volumeID: sharedVolume.id).map(\.key) == ["raw"])
    }

    @Test func testRecalculateSeriesCountsPreservesGlobalCountAndUnhydratedSiblingLibraryOnPartialHydration() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)

        let source = Source(id: "src-partial", kind: .taiyaku, name: "Taiyaku")
        try catalog.upsertSources([source])

        // 2-library series: Lib A has 2 hydrated volumes, Lib B has 3 unhydrated (unreadCount = 3), global = 5.
        let sharedSeries = Series(
            id: "src-partial:series:shared",
            sourceID: source.id,
            title: "Partially Hydrated",
            volumeCount: 5,
            unreadCount: 5,
            itemKind: .series
        )
        let vA1 = Volume(id: "src-partial:work:a1", sourceID: source.id, seriesID: sharedSeries.id, title: "Vol 1", volumeNumber: 1)
        let vA2 = Volume(id: "src-partial:work:a2", sourceID: source.id, seriesID: sharedSeries.id, title: "Vol 2", volumeNumber: 2)

        // Single-library globally hydrated series (no taiyaku_library_volumes rows).
        let singleLibSeries = Series(
            id: "src-partial:series:single",
            sourceID: source.id,
            title: "Globally Hydrated Single Lib",
            volumeCount: 2,
            unreadCount: 2,
            itemKind: .series
        )
        let vS1 = Volume(id: "src-partial:work:s1", sourceID: source.id, seriesID: singleLibSeries.id, title: "Single 1", volumeNumber: 1)
        let vS2 = Volume(id: "src-partial:work:s2", sourceID: source.id, seriesID: singleLibSeries.id, title: "Single 2", volumeNumber: 2)

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [sharedSeries, singleLibSeries],
            volumes: [vA1, vA2, vS1, vS2],
            editions: []
        )

        let libA = TaiyakuLibrary(id: "src-partial:lib:1", sourceID: source.id, remoteID: 1, name: "Lib A", scanned: true, sortOrder: 0)
        let libB = TaiyakuLibrary(id: "src-partial:lib:2", sourceID: source.id, remoteID: 2, name: "Lib B", scanned: true, sortOrder: 1)

        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [libA, libB],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(libraryID: libA.id, seriesID: sharedSeries.id, sourceID: source.id, volumeCount: 2, editionCount: 1, unreadCount: 2, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libB.id, seriesID: sharedSeries.id, sourceID: source.id, volumeCount: 3, editionCount: 1, unreadCount: 3, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libA.id, seriesID: singleLibSeries.id, sourceID: source.id, volumeCount: 2, editionCount: 1, unreadCount: 2, sortOrder: 1),
            ],
            volumeMemberships: [
                TaiyakuLibraryVolumeMembership(libraryID: libA.id, volumeID: vA1.id, sourceID: source.id),
                TaiyakuLibraryVolumeMembership(libraryID: libA.id, volumeID: vA2.id, sourceID: source.id),
            ]
        )

        // Mark 1 volume read in Lib A for the partially hydrated 2-library series.
        try progressStore.saveProgress(
            ReadingProgress(
                volumeID: vA1.id,
                editionKey: "raw",
                pageIndex: 100,
                totalPages: 100,
                isCompleted: true,
                updatedAt: Date(timeIntervalSince1970: 2_000)
            ),
            needsSync: false
        )
        try catalog.recalculateUnreadCount(seriesID: sharedSeries.id)

        let globalShared = try #require(
            try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true).first { $0.id == sharedSeries.id }
        )
        #expect(globalShared.volumeCount == 5)
        #expect(globalShared.unreadCount == 4)

        let libAShared = try #require(
            try catalog.fetchSeries(sourceID: source.id, taiyakuLibraryID: libA.id, includeEPUBOnly: true).first { $0.id == sharedSeries.id }
        )
        #expect(libAShared.volumeCount == 2)
        #expect(libAShared.unreadCount == 1)

        let libBShared = try #require(
            try catalog.fetchSeries(sourceID: source.id, taiyakuLibraryID: libB.id, includeEPUBOnly: true).first { $0.id == sharedSeries.id }
        )
        #expect(libBShared.volumeCount == 3)
        #expect(libBShared.unreadCount == 3)

        // Mark 1 volume read in the globally hydrated single-library series (no taiyaku_library_volumes rows).
        try progressStore.saveProgress(
            ReadingProgress(
                volumeID: vS1.id,
                editionKey: "raw",
                pageIndex: 100,
                totalPages: 100,
                isCompleted: true,
                updatedAt: Date(timeIntervalSince1970: 3_000)
            ),
            needsSync: false
        )
        try catalog.recalculateUnreadCount(seriesID: singleLibSeries.id)

        let globalSingle = try #require(
            try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true).first { $0.id == singleLibSeries.id }
        )
        #expect(globalSingle.volumeCount == 2)
        #expect(globalSingle.unreadCount == 1)

        let libASingle = try #require(
            try catalog.fetchSeries(sourceID: source.id, taiyakuLibraryID: libA.id, includeEPUBOnly: true).first { $0.id == singleLibSeries.id }
        )
        #expect(libASingle.volumeCount == 2)
        #expect(libASingle.unreadCount == 1)
    }

    @Test func testRecalculateSeriesCountsUpdatesBookUnreadCountAcrossTaiyakuLibraries() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)

        let source = Source(id: "src-book-lib", kind: .taiyaku, name: "Taiyaku")
        try catalog.upsertSources([source])

        let book = Series(
            id: "src-book-lib:unfiled:kokoro",
            sourceID: source.id,
            title: "Kokoro",
            volumeCount: 1,
            unreadCount: 1,
            itemKind: .book,
            editionCount: 2,
            standaloneVolumeID: "src-book-lib:work:kokoro"
        )
        let bookVolume = Volume(
            id: "src-book-lib:work:kokoro",
            sourceID: source.id,
            seriesID: book.id,
            title: "Kokoro",
            mediaKind: .epub
        )

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [book],
            volumes: [bookVolume],
            editions: []
        )

        let libBooks = TaiyakuLibrary(id: "src-book-lib:lib:1", sourceID: source.id, remoteID: 1, name: "Books", scanned: true, sortOrder: 0)
        let libFavorites = TaiyakuLibrary(id: "src-book-lib:lib:2", sourceID: source.id, remoteID: 2, name: "Favorites", scanned: true, sortOrder: 1)

        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [libBooks, libFavorites],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(libraryID: libBooks.id, seriesID: book.id, sourceID: source.id, volumeCount: 1, editionCount: 2, unreadCount: 1, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libFavorites.id, seriesID: book.id, sourceID: source.id, volumeCount: 1, editionCount: 2, unreadCount: 1, sortOrder: 0),
            ],
            volumeMemberships: []
        )

        try progressStore.saveProgress(
            ReadingProgress(
                volumeID: bookVolume.id,
                editionKey: "epub",
                pageIndex: 100,
                totalPages: 100,
                isCompleted: true,
                updatedAt: Date(timeIntervalSince1970: 2_000)
            ),
            needsSync: false
        )
        try catalog.recalculateUnreadCount(seriesID: book.id)

        let globalBook = try #require(
            try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true).first { $0.id == book.id }
        )
        #expect(globalBook.volumeCount == 1)
        #expect(globalBook.unreadCount == 0)

        let libBooksRow = try #require(
            try catalog.fetchSeries(sourceID: source.id, taiyakuLibraryID: libBooks.id, includeEPUBOnly: true).first { $0.id == book.id }
        )
        #expect(libBooksRow.volumeCount == 1)
        #expect(libBooksRow.unreadCount == 0)

        let libFavoritesRow = try #require(
            try catalog.fetchSeries(sourceID: source.id, taiyakuLibraryID: libFavorites.id, includeEPUBOnly: true).first { $0.id == book.id }
        )
        #expect(libFavoritesRow.volumeCount == 1)
        #expect(libFavoritesRow.unreadCount == 0)
    }

    @Test func testRecalculateSeriesCountsPreservesBookVolumeCountAndUnhydratedSeries() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)

        let source = Source(id: "src-counts", kind: .taiyaku, name: "Taiyaku")
        try catalog.upsertSources([source])

        let bookSeries = Series(
            id: "src-counts:unfiled:novel",
            sourceID: source.id,
            title: "Standalone Novel",
            volumeCount: 1,
            unreadCount: 1,
            itemKind: .book,
            editionCount: 2,
            standaloneVolumeID: "src-counts:work:novel"
        )
        let bookVolume = Volume(
            id: "src-counts:work:novel",
            sourceID: source.id,
            seriesID: bookSeries.id,
            title: "Standalone Novel",
            mediaKind: .epub
        )
        let unhydratedSeries = Series(
            id: "src-counts:series:unhydrated",
            sourceID: source.id,
            title: "Unhydrated Manga",
            volumeCount: 12,
            unreadCount: 9,
            itemKind: .series,
            editionCount: 1
        )

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [bookSeries, unhydratedSeries],
            volumes: [bookVolume],
            editions: []
        )

        // Incomplete book keeps volumeCount == 1 and unreadCount == 1.
        try catalog.recalculateUnreadCount(seriesID: bookSeries.id)
        var fetchedBook = try #require(try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true).first { $0.id == bookSeries.id })
        #expect(fetchedBook.volumeCount == 1)
        #expect(fetchedBook.unreadCount == 1)

        // Completing the book updates unreadCount to 0 while keeping volumeCount == 1.
        try progressStore.saveProgress(
            ReadingProgress(
                volumeID: bookVolume.id,
                editionKey: "epub",
                pageIndex: 100,
                totalPages: 100,
                isCompleted: true,
                updatedAt: Date(timeIntervalSince1970: 2_000)
            ),
            needsSync: false
        )
        try catalog.recalculateUnreadCount(seriesID: bookSeries.id)
        fetchedBook = try #require(try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true).first { $0.id == bookSeries.id })
        #expect(fetchedBook.volumeCount == 1)
        #expect(fetchedBook.unreadCount == 0)

        // Unhydrated series with 0 cached volumes preserves its server-reported volumeCount and unreadCount.
        try catalog.recalculateUnreadCounts(sourceID: source.id)
        let fetchedUnhydrated = try #require(try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true).first { $0.id == unhydratedSeries.id })
        #expect(fetchedUnhydrated.volumeCount == 12)
        #expect(fetchedUnhydrated.unreadCount == 9)
    }

    @Test func testUnhydratedSiblingLibraryDoesNotLeakOtherLibraryVolumesOrHideSeries() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)

        let source = Source(id: "src-sib", kind: .taiyaku, name: "Taiyaku")
        try catalog.upsertSources([source])

        let sharedSeries = Series(
            id: "src-sib:series:shared",
            sourceID: source.id,
            title: "Shared Work",
            volumeCount: 2,
            unreadCount: 2
        )
        let unrelatedSeries = Series(
            id: "src-sib:series:unrelated",
            sourceID: source.id,
            title: "Other Library Only",
            volumeCount: 1,
            unreadCount: 1
        )
        let vUnrelated = Volume(
            id: "src-sib:work:unrelated-1",
            sourceID: source.id,
            seriesID: unrelatedSeries.id,
            title: "Unrelated Vol 1",
            volumeNumber: 1,
            mediaKind: .comic
        )

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [sharedSeries, unrelatedSeries],
            volumes: [vUnrelated],
            editions: []
        )

        let libManga = TaiyakuLibrary(id: "src-sib:lib:1", sourceID: source.id, remoteID: 1, name: "Manga", scanned: true, sortOrder: 0)
        let libBooks = TaiyakuLibrary(id: "src-sib:lib:2", sourceID: source.id, remoteID: 2, name: "Books", scanned: true, sortOrder: 1)

        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [libManga, libBooks],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(libraryID: libManga.id, seriesID: sharedSeries.id, sourceID: source.id, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libBooks.id, seriesID: sharedSeries.id, sourceID: source.id, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libBooks.id, seriesID: unrelatedSeries.id, sourceID: source.id, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 1),
            ],
            volumeMemberships: []
        )

        // Hydrate ONLY libBooks with an EPUB volume; libManga remains unhydrated.
        let vBooksEPUB = Volume(
            id: "src-sib:work:shared-epub",
            sourceID: source.id,
            seriesID: sharedSeries.id,
            title: "Shared Novel",
            volumeNumber: 1,
            mediaKind: .epub
        )
        try catalog.upsertSeriesDetail(
            sourceID: source.id,
            series: Series(id: sharedSeries.id, sourceID: source.id, title: sharedSeries.title, volumeCount: 1, unreadCount: 1),
            volumes: [vBooksEPUB],
            editions: [],
            taiyakuLibraryID: libBooks.id
        )

        // libManga (unhydrated) must NOT be hidden by libBooks's EPUB volume when includeEPUBOnly == false.
        let mangaSeries = try catalog.fetchSeries(
            sourceID: source.id,
            taiyakuLibraryID: libManga.id,
            includeEPUBOnly: false
        )
        #expect(mangaSeries.map(\.id) == [sharedSeries.id])

        // libBooks (hydrated with only EPUB) IS hidden when includeEPUBOnly == false.
        let booksNonEPUB = try catalog.fetchSeries(
            sourceID: source.id,
            taiyakuLibraryID: libBooks.id,
            includeEPUBOnly: false
        )
        #expect(booksNonEPUB.map(\.id) == [unrelatedSeries.id])

        // fetchVolumes for unhydrated libManga must NOT return libBooks's pinned volume.
        #expect(try catalog.fetchVolumes(seriesID: sharedSeries.id, taiyakuLibraryID: libManga.id, includeEPUB: true).isEmpty)
        #expect(try catalog.fetchVolumes(seriesID: sharedSeries.id, taiyakuLibraryID: libBooks.id, includeEPUB: true).map(\.id) == [vBooksEPUB.id])

        // fetchVolumes for a series NOT belonging to libManga must return empty even for unpinned volumes.
        #expect(try catalog.fetchVolumes(seriesID: unrelatedSeries.id, taiyakuLibraryID: libManga.id, includeEPUB: true).isEmpty)
        #expect(try catalog.fetchVolumes(seriesID: unrelatedSeries.id, taiyakuLibraryID: libBooks.id, includeEPUB: true).map(\.id) == [vUnrelated.id])
    }

    @Test func testLibraryRemovalAndScopedDetailDropDoNotLeakIntoContinueReading() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)

        let source = Source(id: "src-leak", kind: .taiyaku, name: "Taiyaku")
        try catalog.upsertSources([source])

        let sShared = Series(id: "src-leak:series:shared", sourceID: source.id, title: "Shared", volumeCount: 2, unreadCount: 2)
        let sHydrated = Series(id: "src-leak:series:hydrated", sourceID: source.id, title: "Hydrated", volumeCount: 2, unreadCount: 2)
        let book = Series(
            id: "src-leak:unfiled:b1",
            sourceID: source.id,
            title: "Book",
            volumeCount: 1,
            unreadCount: 1,
            itemKind: .book,
            standaloneVolumeID: "src-leak:work:b1"
        )

        let vSharedA = Volume(id: "src-leak:work:sA", sourceID: source.id, seriesID: sShared.id, title: "Shared A", volumeNumber: 1)
        let vSharedB = Volume(id: "src-leak:work:sB", sourceID: source.id, seriesID: sShared.id, title: "Shared B", volumeNumber: 2)
        let vH1 = Volume(id: "src-leak:work:h1", sourceID: source.id, seriesID: sHydrated.id, title: "H1", volumeNumber: 1)
        let vH2 = Volume(id: "src-leak:work:h2", sourceID: source.id, seriesID: sHydrated.id, title: "H2", volumeNumber: 2)
        let vBook = Volume(id: "src-leak:work:b1", sourceID: source.id, seriesID: book.id, title: "Book")

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [sShared, sHydrated, book],
            volumes: [vSharedA, vSharedB, vH1, vH2, vBook],
            editions: []
        )

        let libA = TaiyakuLibrary(id: "src-leak:lib:1", sourceID: source.id, remoteID: 1, name: "Lib A", scanned: true, sortOrder: 0)
        let libB = TaiyakuLibrary(id: "src-leak:lib:2", sourceID: source.id, remoteID: 2, name: "Lib B", scanned: true, sortOrder: 1)

        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [libA, libB],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(libraryID: libA.id, seriesID: sShared.id, sourceID: source.id, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libB.id, seriesID: sShared.id, sourceID: source.id, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libA.id, seriesID: sHydrated.id, sourceID: source.id, volumeCount: 2, editionCount: 1, unreadCount: 2, sortOrder: 1),
                TaiyakuLibrarySeriesMembership(libraryID: libA.id, seriesID: book.id, sourceID: source.id, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 2),
            ],
            volumeMemberships: [
                TaiyakuLibraryVolumeMembership(libraryID: libA.id, volumeID: vSharedA.id, sourceID: source.id),
                TaiyakuLibraryVolumeMembership(libraryID: libB.id, volumeID: vSharedB.id, sourceID: source.id),
                TaiyakuLibraryVolumeMembership(libraryID: libA.id, volumeID: vH1.id, sourceID: source.id),
                TaiyakuLibraryVolumeMembership(libraryID: libA.id, volumeID: vH2.id, sourceID: source.id),
                TaiyakuLibraryVolumeMembership(libraryID: libA.id, volumeID: vBook.id, sourceID: source.id),
            ]
        )

        try progressStore.saveProgress(
            ReadingProgress(volumeID: vSharedA.id, editionKey: "raw", pageIndex: 5, totalPages: 100, updatedAt: Date(timeIntervalSince1970: 1_000)),
            needsSync: false
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: vSharedB.id, editionKey: "raw", pageIndex: 6, totalPages: 100, updatedAt: Date(timeIntervalSince1970: 2_000)),
            needsSync: false
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: vH1.id, editionKey: "raw", pageIndex: 7, totalPages: 100, updatedAt: Date(timeIntervalSince1970: 3_000)),
            needsSync: false
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: vH2.id, editionKey: "raw", pageIndex: 8, totalPages: 100, updatedAt: Date(timeIntervalSince1970: 4_000)),
            needsSync: false
        )

        // Case A: Grid-only refresh removes sShared from libA (surviving in libB) while only pruning book volume memberships.
        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [libA, libB],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(libraryID: libB.id, seriesID: sShared.id, sourceID: source.id, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libA.id, seriesID: sHydrated.id, sourceID: source.id, volumeCount: 2, editionCount: 1, unreadCount: 2, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libA.id, seriesID: book.id, sourceID: source.id, volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 1),
            ],
            volumeMemberships: [
                TaiyakuLibraryVolumeMembership(libraryID: libA.id, volumeID: vBook.id, sourceID: source.id),
            ],
            pruneVolumeMembershipsForSeriesIDs: Set([book.id])
        )

        // Stale (libA, vSharedA) must be pruned, while (libB, vSharedB) survives.
        let libAContinueAfterRemoval = try catalog.fetchContinueReading(sourceID: source.id, taiyakuLibraryID: libA.id, includeEPUB: true)
        #expect(libAContinueAfterRemoval.map(\.id) == [vH2.id, vH1.id])
        let libBContinueAfterRemoval = try catalog.fetchContinueReading(sourceID: source.id, taiyakuLibraryID: libB.id, includeEPUB: true)
        #expect(libBContinueAfterRemoval.map(\.id) == [vSharedB.id])

        // Case B: Scoped upsertSeriesDetail for (libA, sHydrated) drops vH2 from libA (leaving vH2 in canonical volumes).
        try catalog.upsertSeriesDetail(
            sourceID: source.id,
            series: Series(id: sHydrated.id, sourceID: source.id, title: sHydrated.title, volumeCount: 1, unreadCount: 1),
            volumes: [vH1],
            editions: [],
            taiyakuLibraryID: libA.id
        )

        // vH2 remains in canonical volumes, but MUST NOT leak into libA's Continue Reading.
        #expect(try catalog.fetchVolume(id: vH2.id) != nil)
        let libAContinueAfterDrop = try catalog.fetchContinueReading(sourceID: source.id, taiyakuLibraryID: libA.id, includeEPUB: true)
        #expect(libAContinueAfterDrop.map(\.id) == [vH1.id])
    }

    @Test func testCatalogStorePersistsAuthorAcrossSeriesVolumesContinueReadingAndLibraries() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)

        let source = Source(
            id: "src-author",
            kind: .taiyaku,
            name: "Taiyaku",
            baseURL: URL(string: "https://taiyaku.example.com")
        )
        try catalog.upsertSources([source])

        let series = Series(
            id: "src-author:series:1",
            sourceID: source.id,
            title: "In Search of Lost Time",
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 1_000),
            itemKind: .series,
            editionCount: 1,
            author: "Marcel Proust"
        )
        let seriesWithoutAuthor = Series(
            id: "src-author:series:2",
            sourceID: source.id,
            title: "Anonymous Anthology",
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 900),
            itemKind: .series,
            editionCount: 1
        )
        let volume = Volume(
            id: "src-author:work:1",
            sourceID: source.id,
            seriesID: series.id,
            title: "Swann's Way",
            volumeNumber: 1,
            mediaKind: .epub,
            author: "Marcel Proust"
        )
        let edition = Edition(
            id: "src-author:work:1:epub",
            key: "epub",
            label: "EPUB",
            pageCount: 100,
            isDefault: true,
            mediaKind: .epub,
            volumeID: volume.id
        )

        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [series, seriesWithoutAuthor],
            volumes: [volume],
            editions: [edition]
        )

        let libOverride = TaiyakuLibrary(
            id: "src-author:lib:1",
            sourceID: source.id,
            remoteID: 1,
            name: "Books",
            scanned: true,
            sortOrder: 0
        )
        let libInherited = TaiyakuLibrary(
            id: "src-author:lib:2",
            sourceID: source.id,
            remoteID: 2,
            name: "Classics",
            scanned: true,
            sortOrder: 1
        )
        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [libOverride, libInherited],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(
                    libraryID: libOverride.id,
                    seriesID: series.id,
                    sourceID: source.id,
                    volumeCount: 1,
                    editionCount: 1,
                    unreadCount: 1,
                    sortOrder: 0,
                    author: "Library Author"
                ),
                TaiyakuLibrarySeriesMembership(
                    libraryID: libInherited.id,
                    seriesID: series.id,
                    sourceID: source.id,
                    volumeCount: 1,
                    editionCount: 1,
                    unreadCount: 1,
                    sortOrder: 0,
                    author: nil
                ),
                TaiyakuLibrarySeriesMembership(
                    libraryID: libInherited.id,
                    seriesID: seriesWithoutAuthor.id,
                    sourceID: source.id,
                    volumeCount: 1,
                    editionCount: 1,
                    unreadCount: 1,
                    sortOrder: 1,
                    author: nil
                ),
            ],
            volumeMemberships: [
                TaiyakuLibraryVolumeMembership(libraryID: libOverride.id, volumeID: volume.id, sourceID: source.id),
                TaiyakuLibraryVolumeMembership(libraryID: libInherited.id, volumeID: volume.id, sourceID: source.id),
            ]
        )

        // Global fetchSeries preserves s.author and nil when unset.
        let globalSeries = try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true)
        #expect(globalSeries.first { $0.id == series.id }?.author == "Marcel Proust")
        #expect(globalSeries.first { $0.id == seriesWithoutAuthor.id }?.author == nil)

        // Library-scoped fetchSeries uses COALESCE(ls.author, s.author).
        let overrideSeries = try catalog.fetchSeries(
            sourceID: source.id,
            taiyakuLibraryID: libOverride.id,
            includeEPUBOnly: true
        )
        #expect(overrideSeries.first { $0.id == series.id }?.author == "Library Author")

        let inheritedSeries = try catalog.fetchSeries(
            sourceID: source.id,
            taiyakuLibraryID: libInherited.id,
            includeEPUBOnly: true
        )
        #expect(inheritedSeries.first { $0.id == series.id }?.author == "Marcel Proust")
        #expect(inheritedSeries.first { $0.id == seriesWithoutAuthor.id }?.author == nil)

        // fetchVolumes, fetchVolume, and fetchContinueReading hydrate Volume.author.
        let fetchedVolumes = try catalog.fetchVolumes(seriesID: series.id, taiyakuLibraryID: libOverride.id, includeEPUB: true)
        #expect(fetchedVolumes.map(\.author) == ["Marcel Proust"])
        #expect(try catalog.fetchVolume(id: volume.id, includeEPUB: true)?.author == "Marcel Proust")

        try progressStore.saveProgress(
            ReadingProgress(
                volumeID: volume.id,
                editionKey: edition.key,
                pageIndex: 12,
                totalPages: 100,
                isCompleted: false,
                updatedAt: Date(timeIntervalSince1970: 2_000)
            ),
            needsSync: false
        )
        let continueReading = try catalog.fetchContinueReading(
            limit: 10,
            sourceID: source.id,
            taiyakuLibraryID: libOverride.id,
            includeEPUB: true
        )
        #expect(continueReading.map(\.id) == [volume.id])
        #expect(continueReading.first?.author == "Marcel Proust")

        // Scoped upsertSeriesDetail with incoming author == nil preserves existing series.author and ls.author.
        let detailWithoutAuthor = Series(
            id: series.id,
            sourceID: source.id,
            title: "In Search of Lost Time (Updated)",
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 3_000),
            author: nil
        )
        try catalog.upsertSeriesDetail(
            sourceID: source.id,
            series: detailWithoutAuthor,
            volumes: [volume],
            editions: [edition],
            taiyakuLibraryID: libOverride.id
        )

        let globalAfterDetail = try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true)
        #expect(globalAfterDetail.first { $0.id == series.id }?.author == "Marcel Proust")

        let scopedAfterDetail = try catalog.fetchSeries(
            sourceID: source.id,
            taiyakuLibraryID: libOverride.id,
            includeEPUBOnly: true
        )
        #expect(scopedAfterDetail.first { $0.id == series.id }?.author == "Library Author")

        // Scoped upsertSeriesDetail fills series.author when previously NULL and updates ls.author when non-nil.
        let detailFillingAuthor = Series(
            id: seriesWithoutAuthor.id,
            sourceID: source.id,
            title: "Anonymous Anthology",
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 3_500),
            author: "Discovered Author"
        )
        try catalog.upsertSeriesDetail(
            sourceID: source.id,
            series: detailFillingAuthor,
            volumes: [],
            editions: [],
            taiyakuLibraryID: libInherited.id
        )
        let globalFilled = try catalog.fetchSeries(sourceID: source.id, includeEPUBOnly: true)
        #expect(globalFilled.first { $0.id == seriesWithoutAuthor.id }?.author == "Discovered Author")
        let scopedFilled = try catalog.fetchSeries(
            sourceID: source.id,
            taiyakuLibraryID: libInherited.id,
            includeEPUBOnly: true
        )
        #expect(scopedFilled.first { $0.id == seriesWithoutAuthor.id }?.author == "Discovered Author")
    }

    @Test(arguments: [true, false]) func testScopedVolumeAuthorsStayIsolatedOffline(firstLibraryFirst: Bool) throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let source = Source(id: "src", kind: .taiyaku, name: "Taiyaku")
        let series = Series(id: "series", sourceID: source.id, title: "Series")
        let libraries = (1...2).map {
            TaiyakuLibrary(id: "lib-\($0)", sourceID: source.id, remoteID: $0, name: "Library \($0)", scanned: true, sortOrder: $0)
        }
        func volume(author: String?) -> Volume {
            Volume(id: "shared", sourceID: source.id, seriesID: series.id, title: "Shared", mediaKind: .comic, author: author)
        }
        func expectAuthor(_ author: String?, libraryID: String?) throws {
            #expect(try catalog.fetchVolumes(seriesID: series.id, taiyakuLibraryID: libraryID).map(\.author) == [author])
            #expect(try catalog.fetchContinueReading(sourceID: source.id, taiyakuLibraryID: libraryID).map(\.author) == [author])
        }

        try catalog.upsertSources([source])
        try catalog.upsertCatalog(sourceID: source.id, series: [series], volumes: [volume(author: "Global Author")])
        try catalog.upsertTaiyakuLibraries(sourceID: source.id, libraries: libraries, seriesMemberships: [], volumeMemberships: [])
        try ProgressStore(database: db).saveProgress(
            ReadingProgress(volumeID: "shared", editionKey: "raw", pageIndex: 1, totalPages: 10, isCompleted: false, updatedAt: Date()),
            needsSync: false
        )

        let order = firstLibraryFirst ? libraries : Array(libraries.reversed())
        for library in order {
            try catalog.upsertSeriesDetail(
                sourceID: source.id, series: series, volumes: [volume(author: library.name)], taiyakuLibraryID: library.id
            )
        }
        for library in libraries {
            try expectAuthor(library.name, libraryID: library.id)
        }
        try expectAuthor("Global Author", libraryID: nil)

        for library in order {
            let author = library.id == "lib-1" ? "Library 1" : nil
            try catalog.upsertSeriesDetail(
                sourceID: source.id, series: series, volumes: [volume(author: author)], taiyakuLibraryID: library.id
            )
        }
        try expectAuthor("Library 1", libraryID: "lib-1")
        try expectAuthor(nil, libraryID: "lib-2")
        try expectAuthor("Global Author", libraryID: nil)

        try catalog.upsertSeriesDetail(sourceID: source.id, series: series, volumes: [volume(author: nil)])
        try expectAuthor(nil, libraryID: nil)
        try expectAuthor("Library 1", libraryID: "lib-1")
    }

    @Test(arguments: [false, true]) func testCatalogAuthorMigrationPreservesExistingRows(fromV6: Bool) throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v5-v6-migration-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("v5.sqlite")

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

            CREATE TABLE sources (id TEXT NOT NULL PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, baseURL TEXT, authRef TEXT);
            CREATE TABLE series (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, title TEXT NOT NULL, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, unreadCount INTEGER NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, itemKind TEXT NOT NULL DEFAULT 'series', editionCount INTEGER NOT NULL DEFAULT 1, standaloneVolumeID TEXT);
            CREATE TABLE volumes (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, title TEXT NOT NULL, volumeNumber DOUBLE, coverURL TEXT, mediaKind TEXT NOT NULL);
            CREATE TABLE editions (id TEXT NOT NULL PRIMARY KEY, volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE, editionKey TEXT NOT NULL, label TEXT NOT NULL, pageCount INTEGER NOT NULL, isDefault BOOLEAN NOT NULL, mediaKind TEXT NOT NULL, remoteURL TEXT, streamMetadata BLOB);
            CREATE TABLE reading_progress (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, pageIndex INTEGER NOT NULL, totalPages INTEGER NOT NULL, isCompleted BOOLEAN NOT NULL DEFAULT 0, updatedAt DOUBLE NOT NULL, needsSync BOOLEAN NOT NULL DEFAULT 0, bookLocator BLOB, PRIMARY KEY (volumeID, editionKey));
            CREATE TABLE downloads (sourceID TEXT NOT NULL, volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, remoteURL TEXT, stateKind TEXT NOT NULL, bytesReceived INTEGER NOT NULL DEFAULT 0, totalBytes INTEGER, localPath TEXT, byteSize INTEGER NOT NULL DEFAULT 0, errorReason TEXT, updatedAt DOUBLE NOT NULL, PRIMARY KEY (sourceID, volumeID, editionKey));
            CREATE TABLE regroup_breakpoints (volumeID TEXT NOT NULL, editionKey TEXT NOT NULL, breakpointsJSON TEXT NOT NULL, updatedAt DOUBLE NOT NULL, PRIMARY KEY (volumeID, editionKey));
            CREATE TABLE taiyaku_libraries (id TEXT NOT NULL PRIMARY KEY, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, remoteID INTEGER NOT NULL, name TEXT NOT NULL, scanned BOOLEAN NOT NULL DEFAULT 0, sortOrder INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE taiyaku_library_series (libraryID TEXT NOT NULL REFERENCES taiyaku_libraries(id) ON DELETE CASCADE, seriesID TEXT NOT NULL REFERENCES series(id) ON DELETE CASCADE, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, coverURL TEXT, volumeCount INTEGER NOT NULL DEFAULT 0, editionCount INTEGER NOT NULL DEFAULT 1, unreadCount INTEGER NOT NULL DEFAULT 0, sortOrder INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (libraryID, seriesID));
            CREATE TABLE taiyaku_library_volumes (libraryID TEXT NOT NULL REFERENCES taiyaku_libraries(id) ON DELETE CASCADE, volumeID TEXT NOT NULL REFERENCES volumes(id) ON DELETE CASCADE, sourceID TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, PRIMARY KEY (libraryID, volumeID));

            INSERT INTO sources VALUES ('src', 'taiyaku', 'Taiyaku', 'https://taiyaku.example.com', NULL);
            INSERT INTO series VALUES ('src:series:1', 'src', 'Existing V5 Series', NULL, 1, 1, 1000, 'series', 1, NULL);
            INSERT INTO volumes VALUES ('src:work:1', 'src', 'src:series:1', 'Existing V5 Volume', 1, NULL, 'comic');
            INSERT INTO taiyaku_libraries VALUES ('src:lib:1', 'src', 1, 'Books', 1, 0);
            INSERT INTO taiyaku_library_series VALUES ('src:lib:1', 'src:series:1', 'src', NULL, 1, 1, 1, 0);
            INSERT INTO taiyaku_library_volumes VALUES ('src:lib:1', 'src:work:1', 'src');
            """
            #expect(sqlite3_exec(dbPtr, setupSQL, nil, nil, nil) == SQLITE_OK)
            if fromV6 {
                let v6SQL = """
                ALTER TABLE series ADD COLUMN author TEXT;
                ALTER TABLE volumes ADD COLUMN author TEXT;
                ALTER TABLE taiyaku_library_series ADD COLUMN author TEXT;
                UPDATE volumes SET author = 'Original Volume Author';
                INSERT INTO grdb_migrations VALUES ('v6_catalog_author');
                """
                #expect(sqlite3_exec(dbPtr, v6SQL, nil, nil, nil) == SQLITE_OK)
            }
        }

        do {
            let migrated = try DatabaseManager.onDisk(url: dbURL)
            let catalog = CatalogStore(database: migrated)

            let globalSeries = try catalog.fetchSeries(sourceID: "src", includeEPUBOnly: true)
            #expect(globalSeries.count == 1)
            #expect(globalSeries[0].id == "src:series:1")
            #expect(globalSeries[0].title == "Existing V5 Series")
            #expect(globalSeries[0].author == nil)

            let scopedSeries = try catalog.fetchSeries(
                sourceID: "src",
                taiyakuLibraryID: "src:lib:1",
                includeEPUBOnly: true
            )
            #expect(scopedSeries.count == 1)
            #expect(scopedSeries[0].author == nil)

            let volumes = try catalog.fetchVolumes(seriesID: "src:series:1", includeEPUB: true)
            #expect(volumes.count == 1)
            #expect(volumes[0].title == "Existing V5 Volume")
            let originalAuthor = fromV6 ? "Original Volume Author" : nil
            #expect(volumes[0].author == originalAuthor)
            #expect(
                try catalog.fetchVolumes(seriesID: "src:series:1", taiyakuLibraryID: "src:lib:1").map(\.author)
                    == [originalAuthor]
            )

            // Write author values across series, volumes, and taiyaku_library_series.
            let updatedSeries = Series(
                id: "src:series:1",
                sourceID: "src",
                title: "Existing V5 Series",
                volumeCount: 1,
                unreadCount: 1,
                updatedAt: Date(timeIntervalSince1970: 1_000),
                author: "Series Author"
            )
            let updatedVolume = Volume(
                id: "src:work:1",
                sourceID: "src",
                seriesID: "src:series:1",
                title: "Existing V5 Volume",
                volumeNumber: 1,
                mediaKind: .comic,
                author: "Volume Author"
            )
            try catalog.upsertCatalog(
                sourceID: "src",
                series: [updatedSeries],
                volumes: [updatedVolume],
                editions: []
            )
            try catalog.upsertTaiyakuLibraries(
                sourceID: "src",
                libraries: [
                    TaiyakuLibrary(id: "src:lib:1", sourceID: "src", remoteID: 1, name: "Books", scanned: true, sortOrder: 0),
                ],
                seriesMemberships: [
                    TaiyakuLibrarySeriesMembership(
                        libraryID: "src:lib:1",
                        seriesID: "src:series:1",
                        sourceID: "src",
                        volumeCount: 1,
                        editionCount: 1,
                        unreadCount: 1,
                        sortOrder: 0,
                        author: "Library Author"
                    ),
                ],
                volumeMemberships: []
            )
            let uncredited = Volume(
                id: updatedVolume.id, sourceID: updatedVolume.sourceID, seriesID: updatedVolume.seriesID,
                title: updatedVolume.title, mediaKind: .comic
            )
            var scopedDetail = updatedSeries
            scopedDetail.author = nil
            try catalog.upsertSeriesDetail(
                sourceID: "src", series: scopedDetail, volumes: [uncredited], taiyakuLibraryID: "src:lib:1"
            )
        }

        // Re-open database to verify migration idempotency and on-disk persistence of author.
        let reopened = try DatabaseManager.onDisk(url: dbURL)
        let reopenedCatalog = CatalogStore(database: reopened)
        #expect(try reopenedCatalog.fetchSeries(sourceID: "src", includeEPUBOnly: true).first?.author == "Series Author")
        #expect(
            try reopenedCatalog.fetchSeries(
                sourceID: "src",
                taiyakuLibraryID: "src:lib:1",
                includeEPUBOnly: true
            ).first?.author == "Library Author"
        )
        #expect(try reopenedCatalog.fetchVolume(id: "src:work:1", includeEPUB: true)?.author == "Volume Author")
        #expect(
            try reopenedCatalog.fetchVolumes(seriesID: "src:series:1", taiyakuLibraryID: "src:lib:1").map(\.author)
                == [nil]
        )
    }

    @Test func testContinueReadingUsesLatestEditionProgressAndTieBreak() throws {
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

        let series = Series(
            id: "ser-1",
            sourceID: source.id,
            title: "Multi-Edition Series",
            volumeCount: 5,
            unreadCount: 5,
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        let volumes = (1...5).map { idx in
            Volume(
                id: "vol-\(idx)",
                sourceID: source.id,
                seriesID: series.id,
                title: "Volume \(idx)",
                volumeNumber: Double(idx),
                mediaKind: .comic
            )
        }
        let editions = volumes.flatMap { vol in
            [
                Edition(id: "\(vol.id):a", key: "a", label: "Edition A", pageCount: 100, isDefault: true, mediaKind: .comic, volumeID: vol.id),
                Edition(id: "\(vol.id):b", key: "b", label: "Edition B", pageCount: 100, isDefault: false, mediaKind: .comic, volumeID: vol.id),
            ]
        }
        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: volumes,
            editions: editions
        )

        let lib = TaiyakuLibrary(
            id: "src-1:lib:1",
            sourceID: source.id,
            remoteID: 1,
            name: "Manga",
            scanned: true,
            sortOrder: 0
        )
        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [lib],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(
                    libraryID: lib.id,
                    seriesID: series.id,
                    sourceID: source.id,
                    volumeCount: 5,
                    editionCount: 10,
                    unreadCount: 5,
                    sortOrder: 0
                ),
            ],
            volumeMemberships: volumes.map {
                TaiyakuLibraryVolumeMembership(libraryID: lib.id, volumeID: $0.id, sourceID: source.id)
            }
        )

        // vol-1: older incomplete ("a"), newer completed ("b") -> excluded.
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "vol-1", editionKey: "a", pageIndex: 20, totalPages: 100, isCompleted: false, updatedAt: Date(timeIntervalSince1970: 1_000))
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "vol-1", editionKey: "b", pageIndex: 99, totalPages: 100, isCompleted: true, updatedAt: Date(timeIntervalSince1970: 2_000))
        )

        // vol-2: older completed ("a"), newer incomplete ("b") -> included with "b".
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "vol-2", editionKey: "a", pageIndex: 99, totalPages: 100, isCompleted: true, updatedAt: Date(timeIntervalSince1970: 1_500))
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "vol-2", editionKey: "b", pageIndex: 35, totalPages: 100, isCompleted: false, updatedAt: Date(timeIntervalSince1970: 3_000))
        )

        // vol-3: equal timestamp tie-break where "a" is completed and "b" is incomplete -> excluded ("a" wins by editionKey ASC).
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "vol-3", editionKey: "a", pageIndex: 99, totalPages: 100, isCompleted: true, updatedAt: Date(timeIntervalSince1970: 2_500))
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "vol-3", editionKey: "b", pageIndex: 12, totalPages: 100, isCompleted: false, updatedAt: Date(timeIntervalSince1970: 2_500))
        )

        // vol-4: equal timestamp tie-break where "a" is incomplete and "b" is completed -> included with "a".
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "vol-4", editionKey: "a", pageIndex: 44, totalPages: 100, isCompleted: false, updatedAt: Date(timeIntervalSince1970: 2_600))
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "vol-4", editionKey: "b", pageIndex: 99, totalPages: 100, isCompleted: true, updatedAt: Date(timeIntervalSince1970: 2_600))
        )

        // vol-5: equal timestamp tie-break where both "a" and "b" are incomplete -> included once with "a".
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "vol-5", editionKey: "a", pageIndex: 55, totalPages: 100, isCompleted: false, updatedAt: Date(timeIntervalSince1970: 2_400))
        )
        try progressStore.saveProgress(
            ReadingProgress(volumeID: "vol-5", editionKey: "b", pageIndex: 77, totalPages: 100, isCompleted: false, updatedAt: Date(timeIntervalSince1970: 2_400))
        )

        let globalContinue = try catalog.fetchContinueReading(limit: 10)
        #expect(globalContinue.map(\.id) == ["vol-2", "vol-4", "vol-5"])
        #expect(globalContinue.map { $0.progress?.editionKey } == ["b", "a", "a"])
        #expect(globalContinue.map { $0.progress?.pageIndex } == [35, 44, 55])

        let libraryContinue = try catalog.fetchContinueReading(
            limit: 10,
            sourceID: source.id,
            taiyakuLibraryID: lib.id
        )
        #expect(libraryContinue.map(\.id) == ["vol-2", "vol-4", "vol-5"])
        #expect(libraryContinue.map { $0.progress?.editionKey } == ["b", "a", "a"])
        #expect(libraryContinue.map { $0.progress?.pageIndex } == [35, 44, 55])

        // Latest progress on volumes fetched directly matches the exact same tie-break.
        let directVol1 = try #require(try catalog.fetchVolume(id: "vol-1"))
        #expect(directVol1.progress?.editionKey == "b")
        #expect(directVol1.progress?.isCompleted == true)
        let directVol3 = try #require(try catalog.fetchVolume(id: "vol-3"))
        #expect(directVol3.progress?.editionKey == "a")
        #expect(directVol3.progress?.isCompleted == true)
    }

    @Test func testReaderLayoutStoreLandscapePagesCRUDAndSourceDeleteCleanup() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let store = ReaderLayoutStore(database: db)

        let s1 = Source(id: "s1", kind: .opds, name: "OPDS")
        let s2 = Source(id: "s2", kind: .local, name: "Local")
        try catalog.upsertSources([s1, s2])
        try catalog.upsertCatalog(
            sourceID: "s1",
            series: [Series(id: "ser1", sourceID: "s1", title: "Series 1")],
            volumes: [Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Vol 1")],
            editions: [Edition(id: "v1:raw", key: "raw", label: "Raw", pageCount: 20, isDefault: true, volumeID: "v1")]
        )
        try catalog.upsertCatalog(
            sourceID: "s2",
            series: [Series(id: "ser2", sourceID: "s2", title: "Series 2")],
            volumes: [Volume(id: "v2", sourceID: "s2", seriesID: "ser2", title: "Vol 2")],
            editions: [Edition(id: "v2:default", key: "default", label: "Local", pageCount: 15, isDefault: true, volumeID: "v2")]
        )

        #expect(try store.fetchLandscapePages(volumeID: "v1", editionKey: "raw") == nil)
        #expect(try store.fetchAllLandscapePages(volumeID: "v1").isEmpty)

        // Negative indices are filtered out on save and multiple editions stay independent.
        try store.saveLandscapePages([-2, 2, 7, 14], volumeID: "v1", editionKey: "raw")
        try store.saveLandscapePages([3, 8], volumeID: "v1", editionKey: "en")
        try store.saveLandscapePages([5], volumeID: "v2", editionKey: "default")
        try store.saveBreakpoints([4], volumeID: "v1", editionKey: "raw")

        #expect(try store.fetchLandscapePages(volumeID: "v1", editionKey: "raw") == [2, 7, 14])
        #expect(try store.fetchLandscapePages(volumeID: "v1", editionKey: "en") == [3, 8])
        #expect(try store.fetchAllLandscapePages(volumeID: "v1") == [
            "raw": [2, 7, 14],
            "en": [3, 8],
        ])

        // Updating overwrites cleanly, including explicit empty set.
        try store.saveLandscapePages([2, 7, 14, 18], volumeID: "v1", editionKey: "raw")
        #expect(try store.fetchLandscapePages(volumeID: "v1", editionKey: "raw") == [2, 7, 14, 18])

        // Clearing one edition leaves the other edition intact.
        try store.clearLandscapePages(volumeID: "v1", editionKey: "en")
        #expect(try store.fetchLandscapePages(volumeID: "v1", editionKey: "en") == nil)
        #expect(try store.fetchLandscapePages(volumeID: "v1", editionKey: "raw") == [2, 7, 14, 18])

        // Deleting source s1 removes s1's landscape pages and regroup breakpoints, leaving s2 untouched.
        try catalog.deleteSource(id: "s1")
        #expect(try store.fetchAllLandscapePages(volumeID: "v1").isEmpty)
        #expect(try store.fetchAllBreakpoints(volumeID: "v1").isEmpty)
        #expect(try store.fetchLandscapePages(volumeID: "v2", editionKey: "default") == [5])

        // Clearing by volumeID removes remaining records for v2.
        try store.clearLandscapePages(volumeID: "v2")
        #expect(try store.fetchAllLandscapePages(volumeID: "v2").isEmpty)
    }

    @Test func testV12LandscapePagesMigrationOnExistingDatabase() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v12-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("pre-v12.sqlite")

        // Create a database migrated through v11, then drop landscape_pages and v12 marker to verify v12 applies cleanly.
        do {
            let db = try DatabaseManager.onDisk(url: dbURL)
            try db.dbQueue.write { db in
                try db.execute(sql: "DROP TABLE IF EXISTS landscape_pages")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v12_landscape_pages'")
            }
        }

        let migrated = try DatabaseManager.onDisk(url: dbURL)
        let store = ReaderLayoutStore(database: migrated)
        try store.saveLandscapePages([1, 6], volumeID: "vol-migrated", editionKey: "default")
        #expect(try store.fetchLandscapePages(volumeID: "vol-migrated", editionKey: "default") == [1, 6])
    }

    @Test func testV17OPDSLibrariesMigrationOnExistingDatabase() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v17-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("pre-v17.sqlite")

        do {
            let db = try DatabaseManager.onDisk(url: dbURL)
            try db.dbQueue.write { db in
                try db.execute(sql: "DROP TABLE IF EXISTS opds_library_series")
                try db.execute(sql: "DROP TABLE IF EXISTS opds_libraries")
                try db.execute(sql: "ALTER TABLE series DROP COLUMN addedOrder")
                try db.execute(sql: "ALTER TABLE series DROP COLUMN finishedCount")
                try db.execute(sql: "ALTER TABLE taiyaku_library_series DROP COLUMN addedOrder")
                try db.execute(sql: "ALTER TABLE taiyaku_library_series DROP COLUMN finishedCount")
                let seriesColumns = Set(try db.columns(in: "series").map(\.name))
                let lsColumns = Set(try db.columns(in: "taiyaku_library_series").map(\.name))
                #expect(!seriesColumns.contains("addedOrder"))
                #expect(!seriesColumns.contains("finishedCount"))
                #expect(!lsColumns.contains("addedOrder"))
                #expect(!lsColumns.contains("finishedCount"))
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v17_opds_libraries'")
            }
        }

        let migrated = try DatabaseManager.onDisk(url: dbURL)
        let catalog = CatalogStore(database: migrated)
        try catalog.upsertSources([Source(id: "opds-m", kind: .opds, name: "OPDS")])
        let lib = OPDSLibrary(sourceID: "opds-m", remoteKey: "LIB1", name: "Manga", sortOrder: 0)
        try migrated.dbQueue.write { db in
            let seriesColumns = Set(try db.columns(in: "series").map(\.name))
            let lsColumns = Set(try db.columns(in: "taiyaku_library_series").map(\.name))
            #expect(seriesColumns.contains("addedOrder"))
            #expect(seriesColumns.contains("finishedCount"))
            #expect(lsColumns.contains("addedOrder"))
            #expect(lsColumns.contains("finishedCount"))
            try db.execute(
                sql: "INSERT INTO opds_libraries (id, sourceID, remoteKey, name, sortOrder) VALUES (?, ?, ?, ?, ?)",
                arguments: [lib.id, lib.sourceID, lib.remoteKey, lib.name, lib.sortOrder]
            )
        }
        #expect(try catalog.fetchOPDSLibraries(sourceID: "opds-m") == [lib])
    }

    @Test func testOPDSLibraryPersistencePartialCrawlSafetyAndJoinUnion() async throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let directions = DirectionStore(database: db)
        let downloads = DownloadStore(database: db)

        let sourceID = "opds-1"
        let source = Source(id: sourceID, kind: .opds, name: "OPDS", baseURL: URL(string: "https://old.example/opds")!)
        try catalog.upsertSources([source])
        let localScope = DirectionScope.local(sourceID: sourceID)

        let libA = OPDSLibrary(sourceID: sourceID, remoteKey: "A", name: "Manga", sortOrder: 1)
        let libB = OPDSLibrary(sourceID: sourceID, remoteKey: "B", name: "Novels", sortOrder: 0)
        let libC = OPDSLibrary(sourceID: sourceID, remoteKey: "C", name: "Kept Dropped", sortOrder: 2)

        func makeSeries(_ id: String, title: String, kind: CatalogItemKind = .series) -> Series {
            Series(id: id, sourceID: sourceID, title: title, volumeCount: 1, unreadCount: 1, itemKind: kind)
        }
        func makeVolume(_ id: String, seriesID: String, title: String, mediaKind: MediaKind = .comic) -> Volume {
            let edition = Edition(
                id: "\(id):default",
                key: "default",
                label: mediaKind == .epub ? "EPUB" : "CBZ",
                pageCount: 20,
                isDefault: true,
                mediaKind: mediaKind,
                volumeID: id,
                remoteURL: URL(string: "https://old.example/files/\(title).cbz")
            )
            return Volume(id: id, sourceID: sourceID, seriesID: seriesID, title: title, mediaKind: mediaKind, editions: [edition])
        }

        let sA = makeSeries("\(sourceID):series:a", title: "Alpha")
        let vA = makeVolume("\(sourceID):vol:https://old.example/a1", seriesID: sA.id, title: "Alpha 1", mediaKind: .comic)
        let sB = makeSeries("\(sourceID):series:b", title: "Beta")
        let vB = makeVolume("\(sourceID):vol:https://old.example/b1", seriesID: sB.id, title: "Beta 1", mediaKind: .epub)
        let sC = makeSeries("\(sourceID):series:c", title: "Gamma")
        let vC = makeVolume("\(sourceID):vol:https://old.example/c1", seriesID: sC.id, title: "Gamma 1", mediaKind: .comic)

        try await catalog.addCrawled(
            series: [sA, sB, sC],
            volumes: [vA, vB, vC],
            sourceID: sourceID,
            isComplete: true,
            libraries: [libA, libB, libC],
            seriesLibraryIDs: [sA.id: [libA.id], sB.id: [libB.id], sC.id: [libC.id]]
        )
        try directions.edit(.localLibrary("B"), direction: .ltr, scope: localScope)
        try directions.edit(.localLibrary("C"), direction: .rtl, scope: localScope)
        try downloads.updateState(
            sourceID: sourceID,
            volumeID: vC.id,
            editionKey: "default",
            state: .completed(localPath: "\(sourceID)/c1/default.cbz", byteSize: 512)
        )

        #expect(try catalog.fetchOPDSLibraries(sourceID: sourceID) == [libB, libA, libC])
        #expect(try catalog.fetchOPDSLibraryRemoteKeys(forSeriesID: sA.id, sourceID: sourceID) == ["A"])
        #expect(try catalog.fetchMediaKindsBySeriesID(opdsLibraryID: libA.id) == [sA.id: [.comic]])
        #expect(try catalog.fetchMediaKindsBySeriesID(opdsLibraryID: libB.id) == [sB.id: [.epub]])
        #expect(try catalog.fetchSeries(opdsLibraryID: libA.id).map(\.id) == [sA.id])
        #expect(try catalog.fetchVolumeSearchMetadata(sourceID: nil, taiyakuLibraryID: nil, opdsLibraryID: libB.id).map(\.title) == ["Beta 1"])

        // Partial crawl omitting libB and libC preserves all libraries and memberships.
        try await catalog.addCrawled(
            series: [sA],
            volumes: [vA],
            sourceID: sourceID,
            isComplete: false,
            libraries: [libA],
            seriesLibraryIDs: [sA.id: [libA.id]]
        )
        #expect(Set(try catalog.fetchOPDSLibraries(sourceID: sourceID).map(\.id)) == [libA.id, libB.id, libC.id])
        #expect(try catalog.fetchOPDSLibraryRemoteKeys(forSeriesID: sB.id, sourceID: sourceID) == ["B"])
        #expect(try catalog.fetchOPDSLibraryRemoteKeys(forSeriesID: sC.id, sourceID: sourceID) == ["C"])

        // Complete crawl drops libB (no kept volumes) and libC (has downloaded vC).
        // libB and its direction are removed; libC and its direction stay.
        try await catalog.addCrawled(
            series: [sA],
            volumes: [vA],
            sourceID: sourceID,
            isComplete: true,
            libraries: [libA],
            seriesLibraryIDs: [sA.id: [libA.id]]
        )
        try catalog.finishCompleteCrawl(
            sourceID: sourceID,
            goneVolumeIDs: [vB.id, vC.id],
            openVolumeIDs: [],
            crawledLibraryIDs: [libA.id],
            crawledSeriesIDs: [sA.id]
        )

        #expect(Set(try catalog.fetchOPDSLibraries(sourceID: sourceID).map(\.id)) == [libA.id, libC.id])
        let remainingChoices = try directions.choices(in: localScope)
        #expect(remainingChoices[.localLibrary("B")] == nil)
        #expect(remainingChoices[.localLibrary("C")] == .rtl)

        // Joining duplicate volumes unions opds_library_series from dropped series onto surviving series.
        let sDup = makeSeries("\(sourceID):series:dup", title: "Alpha Dup")
        let vDup = makeVolume("\(sourceID):vol:https://old.example/a1-dup", seriesID: sDup.id, title: "Alpha 1")
        try await catalog.addCrawled(
            series: [sDup],
            volumes: [vDup],
            sourceID: sourceID,
            isComplete: false,
            libraries: [libC],
            seriesLibraryIDs: [sDup.id: [libC.id]]
        )
        let join = try #require(VolumeJoin(
            DuplicateVolume(listedID: vA.id, otherID: vDup.id),
            listedDownload: .remote,
            otherDownload: .remote,
            openVolumeIDs: []
        ))
        try catalog.join([join])
        #expect(Set(try catalog.fetchOPDSLibraryRemoteKeys(forSeriesID: sA.id, sourceID: sourceID)) == ["A", "C"])
    }

    @Test func testFinishCompleteCrawlPrunesDroppedLibraryFromSurvivingSeries() async throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let sourceID = "opds-prune"
        try catalog.upsertSources([Source(id: sourceID, kind: .opds, name: "OPDS")])

        let keptLib = OPDSLibrary(sourceID: sourceID, remoteKey: "kept", name: "Kept", sortOrder: 0)
        let droppedLib = OPDSLibrary(sourceID: sourceID, remoteKey: "dropped", name: "Dropped", sortOrder: 1)
        let shared = Series(id: "\(sourceID):series:shared", sourceID: sourceID, title: "Shared", volumeCount: 1, unreadCount: 1)
        let volume = Volume(id: "\(sourceID):vol:shared-1", sourceID: sourceID, seriesID: shared.id, title: "Shared 1")

        try await catalog.addCrawled(
            series: [shared],
            volumes: [volume],
            sourceID: sourceID,
            isComplete: true,
            libraries: [keptLib, droppedLib],
            seriesLibraryIDs: [shared.id: [keptLib.id, droppedLib.id]]
        )
        #expect(Set(try catalog.fetchOPDSLibraryRemoteKeys(forSeriesID: shared.id, sourceID: sourceID)) == ["kept", "dropped"])

        try catalog.finishCompleteCrawl(
            sourceID: sourceID,
            goneVolumeIDs: [],
            openVolumeIDs: [],
            crawledLibraryIDs: [keptLib.id],
            crawledSeriesIDs: [shared.id]
        )

        #expect(try catalog.fetchOPDSLibraryRemoteKeys(forSeriesID: shared.id, sourceID: sourceID) == ["kept"])
        #expect(try catalog.fetchOPDSLibraries(sourceID: sourceID) == [keptLib])
    }

    // MARK: - Batches of a first read

    /// A library with one OPDS source, and what a read of that source finds.
    private struct FirstReadLibrary {
        let sourceID = "opds-first"
        let database: DatabaseManager
        let catalog: CatalogStore
        let directions: DirectionStore
        let manga: OPDSLibrary
        let comics: OPDSLibrary

        init() throws {
            database = try DatabaseManager.inMemory()
            catalog = CatalogStore(database: database)
            directions = DirectionStore(database: database)
            manga = OPDSLibrary(sourceID: sourceID, remoteKey: "manga", name: "Manga", sortOrder: 0)
            comics = OPDSLibrary(sourceID: sourceID, remoteKey: "comics", name: "Comics", sortOrder: 1)
            try catalog.upsertSources([
                Source(id: sourceID, kind: .opds, name: "Catalog", baseURL: URL(string: "https://books.example/opds")),
            ])
        }

        func series(_ key: String, title: String? = nil, readAt: TimeInterval = 1_000) -> Series {
            Series(
                id: "\(sourceID):series:\(key)", sourceID: sourceID, title: title ?? key,
                coverURL: URL(string: "https://books.example/covers/\(key).jpg"),
                updatedAt: Date(timeIntervalSince1970: readAt)
            )
        }

        func volumeID(_ key: String) -> String {
            "\(sourceID):vol:https://books.example/opds/books/\(key)"
        }

        func volume(_ key: String, in series: Series, title: String? = nil) -> Volume {
            let id = volumeID(key)
            return Volume(
                id: id, sourceID: sourceID, seriesID: series.id, title: title ?? key, volumeNumber: 1,
                editions: [Edition(
                    id: "\(id):default", key: "default", label: "CBZ", pageCount: 20, isDefault: true,
                    volumeID: id, remoteURL: URL(string: "https://books.example/files/\(key).cbz")
                )],
                author: "Aoki"
            )
        }

        func seriesID(ofVolume key: String) throws -> String? {
            try database.dbQueue.read { try $0.seriesID(ofVolume: volumeID(key)) }
        }

        /// Every column of every row that a save of a crawl writes, by table.
        func rows() throws -> [String: [String]] {
            try database.dbQueue.read { db in
                var rows: [String: [String]] = [:]
                for (table, key) in [
                    ("series", "id"), ("volumes", "id"), ("editions", "id"), ("opds_libraries", "id"),
                    ("opds_library_series", "libraryID, seriesID"),
                ] {
                    rows[table] = try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY \(key)").map { row in
                        row.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
                    }
                }
                return rows
            }
        }
    }

    @Test func testBatchesThenTheWholeCrawlGiveTheRowsOfTheCrawlAlone() async throws {
        let alone = try FirstReadLibrary()
        let batched = try FirstReadLibrary()
        let (manga, comics) = (batched.manga, batched.comics)

        // A book opened from the catalog browser can have a place and a direction before the library has it.
        for library in [alone, batched] {
            try ProgressStore(database: library.database).saveProgress(ReadingProgress(
                volumeID: library.volumeID("shrunk-1"), editionKey: "default", pageIndex: 19, totalPages: 20,
                isCompleted: true, updatedAt: Date(timeIntervalSince1970: 500)
            ))
            for key in ["grown-1", "single"] {
                let title = try #require(DirectionTarget(
                    opdsSeriesID: "\(library.sourceID):standalone:https://books.example/opds/books/\(key)",
                    sourceID: library.sourceID
                ))
                try library.directions.edit(title, direction: .ltr, scope: .local(sourceID: library.sourceID))
            }
        }

        func early(_ key: String) -> Series { batched.series(key, readAt: 900) }
        let earlyBatches: [(series: [Series], volumes: [Volume], libraries: [OPDSLibrary])] = [
            ([early("shared")], [batched.volume("shared-1", in: early("shared"))], [manga]),
            (
                [early("gone"), early("shrunk")],
                [
                    batched.volume("named-1", in: early("gone")),
                    batched.volume("shrunk-1", in: early("shrunk")), batched.volume("shrunk-2", in: early("shrunk")),
                ],
                [manga]
            ),
            ([early("grown")], [batched.volume("grown-1", in: early("grown"))], [comics]),
        ]
        for batch in earlyBatches {
            try await batched.catalog.addFirstReadBatch(
                series: batch.series, volumes: batch.volumes, sourceID: batched.sourceID, libraries: batch.libraries,
                seriesLibraryIDs: Dictionary(uniqueKeysWithValues: batch.series.map { ($0.id, Set(batch.libraries.map(\.id))) })
            )
        }
        #expect(Set(try batched.catalog.fetchSeries().map(\.title)) == ["shared", "gone", "shrunk", "grown"])
        #expect(try batched.catalog.fetchSeries().first { $0.title == "shrunk" }?.volumeCount == 2)
        #expect(try batched.catalog.fetchSeries().first { $0.title == "shrunk" }?.unreadCount == 1)
        #expect(try batched.catalog.fetchOPDSLibraryRemoteKeys(
            forSeriesID: batched.series("shared").id, sourceID: batched.sourceID
        ) == ["manga"])

        for library in [alone, batched] {
            let (shared, shrunk, grown, named) = (
                library.series("shared"), library.series("shrunk"), library.series("grown"), library.series("named")
            )
            var single = library.series("single")
            single.itemKind = .book
            let series = [shared, shrunk, grown, named, single]
            try await library.catalog.addCrawled(
                series: series,
                volumes: [
                    library.volume("shared-1", in: shared),
                    library.volume("shrunk-1", in: shrunk),
                    library.volume("grown-1", in: grown), library.volume("grown-2", in: grown),
                    library.volume("named-1", in: named), library.volume("shrunk-2", in: named),
                    library.volume("single", in: single),
                ],
                sourceID: library.sourceID,
                isComplete: true,
                libraries: [manga, comics],
                seriesLibraryIDs: [
                    shared.id: [manga.id, comics.id], shrunk.id: [manga.id], grown.id: [comics.id], named.id: [manga.id],
                ]
            )
            try library.catalog.finishCompleteCrawl(
                sourceID: library.sourceID, goneVolumeIDs: [], openVolumeIDs: [],
                crawledLibraryIDs: [manga.id, comics.id], crawledSeriesIDs: Set(series.map(\.id))
            )
        }

        let (rows, expected) = (try batched.rows(), try alone.rows())
        for (table, rowsAlone) in expected {
            #expect(!rowsAlone.isEmpty, "\(table)")
            #expect(rows[table] == rowsAlone, "\(table)")
        }
        #expect(try batched.seriesID(ofVolume: "named-1") == batched.series("named").id)
        #expect(try !batched.catalog.fetchSeries().contains { $0.title == "gone" })
        let scope = DirectionScope.local(sourceID: batched.sourceID)
        let choices = try batched.directions.choices(in: scope)
        #expect(choices == [.localTitle("https://books.example/opds/books/single"): .ltr])
        #expect(try alone.directions.choices(in: scope) == choices)
    }

    @Test func testBookOfABatchStaysInItsSeriesWhenAnIncompleteCrawlNamesAnother() async throws {
        let library = try FirstReadLibrary()
        let (early, late) = (library.series("early"), library.series("late"))
        try await library.catalog.addFirstReadBatch(
            series: [early], volumes: [library.volume("1", in: early)], sourceID: library.sourceID,
            libraries: [library.manga], seriesLibraryIDs: [early.id: [library.manga.id]]
        )

        try await library.catalog.addCrawled(
            series: [late], volumes: [library.volume("1", in: late), library.volume("2", in: late)],
            sourceID: library.sourceID, isComplete: false,
            libraries: [library.manga, library.comics], seriesLibraryIDs: [late.id: [library.comics.id]]
        )

        #expect(try library.seriesID(ofVolume: "1") == early.id)
        #expect(try library.seriesID(ofVolume: "2") == late.id)
        let counts = try library.catalog.fetchSeries().map { [$0.title: $0.volumeCount] }
        #expect(Set(counts) == [["early": 1], ["late": 1]])
        #expect(Set(try library.catalog.fetchOPDSLibraryRemoteKeys(
            forSeriesID: early.id, sourceID: library.sourceID
        )) == ["manga", "comics"])
    }

    @Test func testBatchRemovesNothing() async throws {
        let library = try FirstReadLibrary()
        let (known, other) = (library.series("known"), library.series("other"))
        try await library.catalog.addCrawled(
            series: [known, other],
            volumes: [
                library.volume("1", in: known), library.volume("2", in: known),
                library.volume("3", in: other), library.volume("4", in: other),
            ],
            sourceID: library.sourceID, isComplete: false,
            libraries: [library.manga, library.comics],
            seriesLibraryIDs: [known.id: [library.manga.id, library.comics.id], other.id: [library.comics.id]]
        )
        let before = try library.rows()

        // The batch has one of the two books of a series and one of its two libraries, and names a book of another.
        let renamed = library.series("known", title: "Known")
        try await library.catalog.addFirstReadBatch(
            series: [renamed],
            volumes: [
                library.volume("1", in: renamed, title: "One"), library.volume("3", in: renamed),
                library.volume("5", in: renamed),
            ],
            sourceID: library.sourceID, libraries: [library.manga], seriesLibraryIDs: [renamed.id: [library.manga.id]]
        )

        let after = try library.rows()
        #expect(after["opds_libraries"] == before["opds_libraries"])
        #expect(Set(try library.catalog.fetchOPDSLibraryRemoteKeys(
            forSeriesID: known.id, sourceID: library.sourceID
        )) == ["manga", "comics"])
        #expect(Set(try library.catalog.fetchOPDSLibraryRemoteKeys(
            forSeriesID: other.id, sourceID: library.sourceID
        )).contains("comics"))
        #expect(after["volumes"]?.count == 5)
        for (key, series) in [("1", known), ("2", known), ("3", other), ("4", other), ("5", known)] {
            #expect(try library.seriesID(ofVolume: key) == series.id, "\(key)")
        }
        let stored = try library.catalog.fetchSeries()
        #expect(Set(stored.map { [$0.title: $0.volumeCount] }) == [["Known": 3], ["other": 2]])
        #expect(after["volumes"]?.contains { $0.contains("title=\"One\"") } == true)
    }

    @Test func testBatchUpdatesABookThatTheLibraryHasUnderAnotherID() async throws {
        let library = try FirstReadLibrary()
        let series = library.series("series")
        let listed = library.volume("1", in: series)
        try await library.catalog.addCrawled(
            series: [series], volumes: [listed], sourceID: library.sourceID, isComplete: false
        )
        // The book keeps its ID when its address changes, and its edition has the new one.
        let formerID = "\(library.sourceID):vol:https://former.example/opds/books/1"
        try await library.database.dbQueue.write { db in
            try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
            try db.execute(sql: "UPDATE volumes SET id = ? WHERE id = ?", arguments: [formerID, listed.id])
            try db.execute(sql: "UPDATE editions SET volumeID = ?", arguments: [formerID])
        }

        try await library.catalog.addFirstReadBatch(
            series: [series], volumes: [library.volume("1", in: series, title: "One")], sourceID: library.sourceID,
            libraries: [], seriesLibraryIDs: [:]
        )

        let stored = try await library.database.dbQueue.read { db in
            try Row.fetchAll(db, sql: "SELECT id, title FROM volumes").map { [$0["id"] as String, $0["title"] as String] }
        }
        #expect(stored == [[formerID, "One"]])
    }

    @Test func testCancelledBatchWritesNothing() async throws {
        let library = try FirstReadLibrary()
        let series = library.series("series")
        let before = try library.rows()
        let save = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await library.catalog.addFirstReadBatch(
                series: [series], volumes: [library.volume("1", in: series)], sourceID: library.sourceID,
                libraries: [library.manga], seriesLibraryIDs: [series.id: [library.manga.id]]
            )
        }
        await #expect(throws: CancellationError.self) { try await save.value }
        #expect(try library.rows() == before)
    }

    @Test func testBatchCancelledHalfwayWritesNothingMore() async throws {
        final class Save: @unchecked Sendable { var task: Task<Void, any Error>? }
        let library = try FirstReadLibrary()
        // The first series fills a step of the save, so that the second is in the next one.
        let (first, second) = (library.series("first"), library.series("second"))
        let volumes = (1...200).map { library.volume("first-\($0)", in: first) } + [library.volume("second-1", in: second)]
        let save = Save()
        try await library.database.dbQueue.write { db in
            db.trace { event in
                if case .statement(let statement) = event, statement.sql.contains("INSERT INTO series"),
                   statement.expandedSQL.contains(second.id)
                {
                    save.task?.cancel()
                }
            }
        }
        let (start, begin) = AsyncStream.makeStream(of: Void.self)
        save.task = Task {
            for await _ in start { break }
            try await library.catalog.addFirstReadBatch(
                series: [first, second], volumes: volumes, sourceID: library.sourceID,
                libraries: [], seriesLibraryIDs: [:]
            )
        }
        begin.yield()
        let task = try #require(save.task)
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try library.catalog.fetchSeries().map(\.title) == ["first"])
        #expect(try library.rows()["volumes"]?.count == 200)
    }

    @Test func testVolumeIDServers() async throws {
        let library = try FirstReadLibrary()
        #expect(try await library.catalog.volumeIDServers(sourceID: library.sourceID) == [])

        let series = library.series("series")
        func volume(_ listing: String, file: String = "https://books.example/files/1.cbz") -> Volume {
            let id = "\(library.sourceID):vol:\(listing)"
            return Volume(
                id: id, sourceID: library.sourceID, seriesID: series.id, title: listing,
                editions: [Edition(
                    id: "\(id):default", key: "default", label: "CBZ", pageCount: 1, isDefault: true, volumeID: id,
                    remoteURL: URL(string: file)
                )]
            )
        }
        // A book keeps its ID when the catalog lists it elsewhere, and its edition has the new listing.
        func list(_ listing: String, at newListing: String) async throws {
            let prefix = "\(library.sourceID):vol:"
            try await library.database.dbQueue.write { db in
                try db.execute(
                    sql: "UPDATE editions SET id = ? WHERE id = ?",
                    arguments: ["\(prefix)\(newListing):default", "\(prefix)\(listing):default"]
                )
                #expect(db.changesCount == 1)
            }
        }
        try await library.catalog.addCrawled(
            series: [series], volumes: [volume("urn:uuid:1")], sourceID: library.sourceID, isComplete: false
        )
        #expect(try await library.catalog.volumeIDServers(sourceID: library.sourceID) == [])

        try await library.catalog.addCrawled(
            series: [series],
            volumes: [
                volume("https://books.example/1"),
                volume("https://books.example/2", file: "https://files.example/2.cbz"),
                volume("https://books.example/3"),
                volume("http://linked.example:8080/4"),
            ],
            sourceID: library.sourceID, isComplete: false
        )
        let otherID = "opds-other"
        try library.catalog.upsertSources([
            Source(id: library.sourceID, kind: .opds, name: "Catalog"), Source(id: otherID, kind: .opds, name: "Other"),
        ])
        let otherSeries = Series(id: "\(otherID):series:1", sourceID: otherID, title: "Other")
        let otherVolumeID = "\(otherID):vol:https://other.example/1"
        try await library.catalog.addCrawled(
            series: [otherSeries],
            volumes: [Volume(id: otherVolumeID, sourceID: otherID, seriesID: otherSeries.id, title: "Other 1")],
            sourceID: otherID, isComplete: false
        )

        let books = try #require(URL(string: "https://books.example").flatMap(WebOrigin.init))
        let linked = try #require(URL(string: "http://linked.example:8080").flatMap(WebOrigin.init))
        let other = try #require(URL(string: "https://other.example").flatMap(WebOrigin.init))
        #expect(try await library.catalog.volumeIDServers(sourceID: library.sourceID) == [books, linked])

        // Neither says that a book went from one server to another: an ID without an address, and a listing without one.
        try await list("urn:uuid:1", at: "https://later.example/1")
        try await list("https://books.example/3", at: "urn:uuid:3")
        #expect(try await library.catalog.volumeIDServers(sourceID: library.sourceID) == [books, linked])

        try await list("https://books.example/1", at: "https://books.example/moved/1")
        #expect(try await library.catalog.volumeIDServers(sourceID: library.sourceID) == [books, linked])

        try await list("http://linked.example:8080/4", at: "https://books.example/4")
        #expect(try await library.catalog.volumeIDServers(sourceID: library.sourceID) == nil)
        #expect(try await library.catalog.volumeIDServers(sourceID: otherID) == [other])

        #expect(CatalogStore.volumeServer(ofVolumeID: volume("https://books.example/1").id, sourceID: library.sourceID) == books)
        #expect(CatalogStore.volumeServer(ofVolumeID: volume("urn:uuid:1").id, sourceID: library.sourceID) == nil)
        #expect(CatalogStore.volumeServer(ofVolumeID: otherVolumeID, sourceID: library.sourceID) == nil)
    }

    @Test func testFetchSeriesThrowsOnInvalidSourceKindInTaiyakuLibraryBranch() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let sourceID = "taiyaku-bad-kind"
        let libraryID = "\(sourceID):library:1"
        try db.dbQueue.write { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            defer { try? db.execute(sql: "PRAGMA foreign_keys = ON") }
            try db.execute(
                sql: "INSERT INTO sources (id, kind, name) VALUES (?, ?, ?)",
                arguments: [sourceID, "bogus-kind", "Bad"]
            )
            try db.execute(
                sql: "INSERT INTO taiyaku_libraries (id, sourceID, remoteID, name) VALUES (?, ?, ?, ?)",
                arguments: [libraryID, sourceID, 1, "Main"]
            )
            try db.execute(
                sql: "INSERT INTO series (id, sourceID, title, volumeCount, unreadCount, updatedAt, itemKind) VALUES (?, ?, ?, ?, ?, ?, ?)",
                arguments: ["\(sourceID):s:1", sourceID, "One", 1, 1, 0.0, CatalogItemKind.series.rawValue]
            )
            try db.execute(
                sql: """
                INSERT INTO taiyaku_library_series (libraryID, seriesID, sourceID, volumeCount, unreadCount, sortOrder)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                arguments: [libraryID, "\(sourceID):s:1", sourceID, 1, 1, 0]
            )
        }

        do {
            _ = try catalog.fetchSeries(sourceID: sourceID, taiyakuLibraryID: libraryID)
            Issue.record("Expected StorageError.invalidEnumValue")
        } catch StorageError.invalidEnumValue(let column, let value) {
            #expect(column == "sources.kind")
            #expect(value == "bogus-kind")
        }
    }

    @Test func testOPDSServerMoveAndUnrecognizedMoveLibraryDirections() async throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let directions = DirectionStore(database: db)
        let downloads = DownloadStore(database: db)

        // Recognized move migrates opds_library_series across moveSeries and preserves .localLibrary("1").
        let movedSourceID = "opds-moved"
        let oldBase = URL(string: "https://old.example/opds")!
        let newBase = URL(string: "https://new.example/opds")!
        try catalog.upsertSources([Source(id: movedSourceID, kind: .opds, name: "Moved", baseURL: oldBase)])
        let movedScope = DirectionScope.local(sourceID: movedSourceID)
        let movedLib1 = OPDSLibrary(sourceID: movedSourceID, remoteKey: "1", name: "Manga", sortOrder: 0)
        let oldSeriesID = "\(movedSourceID):series:https://old.example/opds/series/1"
        let newSeriesID = "\(movedSourceID):series:https://new.example/opds/series/1"
        let oldSeries = Series(id: oldSeriesID, sourceID: movedSourceID, title: "Shared", volumeCount: 1, unreadCount: 1)
        let oldVol = Volume(
            id: "\(movedSourceID):vol:https://old.example/opds/book/1",
            sourceID: movedSourceID,
            seriesID: oldSeriesID,
            title: "Vol 1",
            volumeNumber: 1,
            mediaKind: .comic,
            editions: [Edition(
                id: "\(movedSourceID):vol:https://old.example/opds/book/1:default",
                key: "default",
                label: "CBZ",
                pageCount: 10,
                isDefault: true,
                mediaKind: .comic,
                volumeID: "\(movedSourceID):vol:https://old.example/opds/book/1",
                remoteURL: URL(string: "https://old.example/files/1.cbz")
            )],
            author: "Aoki"
        )
        try await catalog.addCrawled(
            series: [oldSeries],
            volumes: [oldVol],
            sourceID: movedSourceID,
            isComplete: true,
            libraries: [movedLib1],
            seriesLibraryIDs: [oldSeriesID: [movedLib1.id]]
        )
        try directions.edit(.localLibrary("1"), direction: .ltr, scope: movedScope)

        let serversBefore = try #require(try catalog.volumeServers(sourceID: movedSourceID))
        try catalog.upsertSources([Source(id: movedSourceID, kind: .opds, name: "Moved", baseURL: newBase)])
        let movedSeries = Series(id: newSeriesID, sourceID: movedSourceID, title: "Shared", volumeCount: 1, unreadCount: 1)
        let movedVol = Volume(
            id: "\(movedSourceID):vol:https://new.example/opds/book/1",
            sourceID: movedSourceID,
            seriesID: newSeriesID,
            title: "Vol 1",
            volumeNumber: 1,
            mediaKind: .comic,
            editions: [Edition(
                id: "\(movedSourceID):vol:https://new.example/opds/book/1:default",
                key: "default",
                label: "CBZ",
                pageCount: 10,
                isDefault: true,
                mediaKind: .comic,
                volumeID: "\(movedSourceID):vol:https://new.example/opds/book/1",
                remoteURL: URL(string: "https://new.example/files/1.cbz")
            )],
            author: "Aoki"
        )
        let recognizedCrawl = try await catalog.addCrawled(
            series: [movedSeries],
            volumes: [movedVol],
            sourceID: movedSourceID,
            isComplete: true,
            servers: [WebOrigin(newBase)!],
            formerAddresses: [oldBase],
            serversBeforeMove: serversBefore,
            serverMoveIsConfirmed: false,
            libraries: [movedLib1],
            seriesLibraryIDs: [newSeriesID: [movedLib1.id]]
        )
        #expect(recognizedCrawl.recognisedExistingBook == true)
        #expect(try catalog.fetchOPDSLibraryRemoteKeys(forSeriesID: newSeriesID, sourceID: movedSourceID) == ["1"])
        #expect(try directions.choices(in: movedScope)[.localLibrary("1")] == .ltr)

        // Direct moveSeries merge case also unions opds_library_series onto existing target series.
        let libMerge = OPDSLibrary(sourceID: movedSourceID, remoteKey: "M", name: "Merge", sortOrder: 1)
        let mergeSrcID = "\(movedSourceID):series:https://new.example/opds/series/merge-src"
        try await catalog.addCrawled(
            series: [Series(id: mergeSrcID, sourceID: movedSourceID, title: "Src", volumeCount: 1, unreadCount: 1)],
            volumes: [Volume(id: "\(movedSourceID):vol:merge-src", sourceID: movedSourceID, seriesID: mergeSrcID, title: "S")],
            sourceID: movedSourceID,
            isComplete: false,
            libraries: [libMerge],
            seriesLibraryIDs: [mergeSrcID: [libMerge.id]]
        )
        try await db.dbQueue.write { db in
            try db.moveSeries(from: mergeSrcID, to: newSeriesID, sourceID: movedSourceID)
        }
        #expect(Set(try catalog.fetchOPDSLibraryRemoteKeys(forSeriesID: newSeriesID, sourceID: movedSourceID)) == ["1", "M"])

        // Unrecognized move drops .localLibrary("1") even when the new server exposes remoteKey "1",
        // while keeping .localLibrary("2") referenced by an orphaned download.
        let diffSourceID = "opds-diff"
        let oldDiffBase = URL(string: "https://server-a.example/opds")!
        let newDiffBase = URL(string: "https://server-b.example/opds")!
        try catalog.upsertSources([Source(id: diffSourceID, kind: .opds, name: "Diff", baseURL: oldDiffBase)])
        let diffScope = DirectionScope.local(sourceID: diffSourceID)
        let diffLib1 = OPDSLibrary(sourceID: diffSourceID, remoteKey: "1", name: "Lib 1", sortOrder: 0)
        let diffOldSeries = Series(id: "\(diffSourceID):series:a", sourceID: diffSourceID, title: "Old Book", volumeCount: 1, unreadCount: 1)
        let diffOldVol = Volume(
            id: "\(diffSourceID):vol:https://server-a.example/opds/book/a",
            sourceID: diffSourceID,
            seriesID: diffOldSeries.id,
            title: "Completely Different Old Book",
            volumeNumber: 1,
            mediaKind: .comic,
            editions: [Edition(
                id: "\(diffSourceID):vol:https://server-a.example/opds/book/a:default",
                key: "default",
                label: "CBZ",
                pageCount: 50,
                isDefault: true,
                mediaKind: .comic,
                volumeID: "\(diffSourceID):vol:https://server-a.example/opds/book/a",
                remoteURL: URL(string: "https://server-a.example/files/a.cbz")
            )],
            author: "Author A"
        )
        try await catalog.addCrawled(
            series: [diffOldSeries],
            volumes: [diffOldVol],
            sourceID: diffSourceID,
            isComplete: true,
            libraries: [diffLib1],
            seriesLibraryIDs: [diffOldSeries.id: [diffLib1.id]]
        )
        try directions.edit(.localLibrary("1"), direction: .ltr, scope: diffScope)
        try directions.edit(.localLibrary("2"), direction: .rtl, scope: diffScope)
        try downloads.enqueue(
            sourceID: diffSourceID,
            volumeID: "\(diffSourceID):vol:orphan-2",
            editionKey: "default",
            directionContext: DirectionContext(target: nil, libraries: [.localLibrary("2")])
        )
        try downloads.updateState(
            sourceID: diffSourceID,
            volumeID: "\(diffSourceID):vol:orphan-2",
            editionKey: "default",
            state: .completed(localPath: "\(diffSourceID)/orphan-2/default.cbz", byteSize: 100)
        )

        let diffServersBefore = try #require(try catalog.volumeServers(sourceID: diffSourceID))
        try catalog.upsertSources([Source(id: diffSourceID, kind: .opds, name: "Diff", baseURL: newDiffBase)])
        let diffNewSeries = Series(id: "\(diffSourceID):series:b", sourceID: diffSourceID, title: "New Book", volumeCount: 1, unreadCount: 1)
        let diffNewVol = Volume(
            id: "\(diffSourceID):vol:https://server-b.example/opds/book/b",
            sourceID: diffSourceID,
            seriesID: diffNewSeries.id,
            title: "Brand New Title",
            volumeNumber: 1,
            mediaKind: .comic,
            editions: [Edition(
                id: "\(diffSourceID):vol:https://server-b.example/opds/book/b:default",
                key: "default",
                label: "CBZ",
                pageCount: 80,
                isDefault: true,
                mediaKind: .comic,
                volumeID: "\(diffSourceID):vol:https://server-b.example/opds/book/b",
                remoteURL: URL(string: "https://server-b.example/files/b.cbz")
            )],
            author: "Author B"
        )
        let unrecognisedCrawl = try await catalog.addCrawled(
            series: [diffNewSeries],
            volumes: [diffNewVol],
            sourceID: diffSourceID,
            isComplete: true,
            servers: [WebOrigin(newDiffBase)!],
            formerAddresses: [oldDiffBase],
            serversBeforeMove: diffServersBefore,
            serverMoveIsConfirmed: false,
            libraries: [diffLib1],
            seriesLibraryIDs: [diffNewSeries.id: [diffLib1.id]]
        )
        #expect(unrecognisedCrawl.recognisedExistingBook == false)
        let diffChoices = try directions.choices(in: diffScope)
        #expect(diffChoices[.localLibrary("1")] == nil)
        #expect(diffChoices[.localLibrary("2")] == .rtl)
    }

    @Test func testSortOrderStatusFiltersAndPreserveUpdatedAtOnSeriesDetail() async throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progressStore = ProgressStore(database: db)
        let downloads = DownloadStore(database: db)

        let tyk = Source(id: "tyk", kind: .taiyaku, name: "Taiyaku")
        let opds = Source(id: "opds", kind: .opds, name: "OPDS")
        let local = Source(id: "local", kind: .local, name: "Local")
        try catalog.upsertSources([tyk, opds, local])

        let tykLib = TaiyakuLibrary(id: "tyk:library:1", sourceID: tyk.id, remoteID: 1, name: "Manga", scanned: true, sortOrder: 0)
        let syncTime = Date(timeIntervalSince1970: 10_000)

        let sMid = Series(id: "tyk:series:mid", sourceID: tyk.id, title: "Series 10", volumeCount: 5, unreadCount: 2, updatedAt: syncTime, addedOrder: 30, finishedCount: 2)
        let sPartial = Series(id: "tyk:series:partial", sourceID: tyk.id, title: "Series 2", volumeCount: 5, unreadCount: 4, updatedAt: syncTime, addedOrder: 50, finishedCount: 1)
        let sLocalProg = Series(id: "tyk:series:localprog", sourceID: tyk.id, title: "Alpha", volumeCount: 5, unreadCount: 5, updatedAt: syncTime, addedOrder: 10, finishedCount: 0)
        let sServerProg = Series(id: "tyk:series:serverprog", sourceID: tyk.id, title: "Beta", volumeCount: 5, unreadCount: 5, updatedAt: syncTime, addedOrder: 40, finishedCount: 0)
        let sUnread = Series(id: "tyk:series:unread", sourceID: tyk.id, title: "Gamma", volumeCount: 5, unreadCount: 5, updatedAt: syncTime, addedOrder: 20, finishedCount: 0)
        let sSuperseded = Series(id: "tyk:series:superseded", sourceID: tyk.id, title: "Delta", volumeCount: 2, unreadCount: 0, updatedAt: syncTime, addedOrder: 5, finishedCount: 2)

        let vLocalProg = Volume(id: "tyk:work:lp1", sourceID: tyk.id, seriesID: sLocalProg.id, title: "LP 1")
        let vServerProg = Volume(id: "tyk:work:sp1", sourceID: tyk.id, seriesID: sServerProg.id, title: "SP 1", serverReadState: .inProgress)
        let vSuperseded = Volume(id: "tyk:work:sup1", sourceID: tyk.id, seriesID: sSuperseded.id, title: "Sup 1")

        let tykMemberships: [TaiyakuLibrarySeriesMembership] = [
            .init(libraryID: tykLib.id, seriesID: sMid.id, sourceID: tyk.id, volumeCount: 5, unreadCount: 2, sortOrder: 2, addedOrder: 30, finishedCount: 2),
            .init(libraryID: tykLib.id, seriesID: sPartial.id, sourceID: tyk.id, volumeCount: 5, unreadCount: 4, sortOrder: 0, addedOrder: 50, finishedCount: 1),
            .init(libraryID: tykLib.id, seriesID: sLocalProg.id, sourceID: tyk.id, volumeCount: 5, unreadCount: 5, sortOrder: 3, addedOrder: 10, finishedCount: 0),
            .init(libraryID: tykLib.id, seriesID: sServerProg.id, sourceID: tyk.id, volumeCount: 5, unreadCount: 5, sortOrder: 1, addedOrder: 40, finishedCount: 0),
            .init(libraryID: tykLib.id, seriesID: sUnread.id, sourceID: tyk.id, volumeCount: 5, unreadCount: 5, sortOrder: 4, addedOrder: 20, finishedCount: 0),
            .init(libraryID: tykLib.id, seriesID: sSuperseded.id, sourceID: tyk.id, volumeCount: 2, unreadCount: 0, sortOrder: 5, addedOrder: 5, finishedCount: 2),
        ]

        try await catalog.upsertTaiyakuCatalog(
            sourceID: tyk.id,
            series: [sMid, sPartial, sLocalProg, sServerProg, sUnread, sSuperseded],
            volumes: [vLocalProg, vServerProg, vSuperseded],
            libraries: [tykLib],
            seriesMemberships: tykMemberships,
            volumeMemberships: [
                .init(libraryID: tykLib.id, volumeID: vLocalProg.id, sourceID: tyk.id),
                .init(libraryID: tykLib.id, volumeID: vServerProg.id, sourceID: tyk.id),
                .init(libraryID: tykLib.id, volumeID: vSuperseded.id, sourceID: tyk.id),
            ]
        )

        try progressStore.saveProgress(ReadingProgress(volumeID: vLocalProg.id, editionKey: "a", pageIndex: 5, totalPages: 100, isCompleted: false, updatedAt: Date(timeIntervalSince1970: 2_000)))
        // Older incomplete edition "a" superseded by newer completed edition "b".
        try progressStore.saveProgress(ReadingProgress(volumeID: vSuperseded.id, editionKey: "a", pageIndex: 5, totalPages: 100, isCompleted: false, updatedAt: Date(timeIntervalSince1970: 1_000)))
        try progressStore.saveProgress(ReadingProgress(volumeID: vSuperseded.id, editionKey: "b", pageIndex: 99, totalPages: 100, isCompleted: true, updatedAt: Date(timeIntervalSince1970: 2_000)))

        // upsertSeriesDetail must not bump series.updatedAt (both scoped and global).
        let laterTime = Date(timeIntervalSince1970: 99_999)
        let detail = Series(id: sMid.id, sourceID: tyk.id, title: "Series 10 Updated", volumeCount: 5, unreadCount: 2, updatedAt: laterTime, addedOrder: 30, finishedCount: 2)
        try catalog.upsertSeriesDetail(sourceID: tyk.id, series: detail, volumes: [], taiyakuLibraryID: tykLib.id)
        try catalog.upsertSeriesDetail(sourceID: tyk.id, series: detail, volumes: [], taiyakuLibraryID: nil)
        let afterDetail = try #require(try catalog.fetchSeries(sourceID: tyk.id, taiyakuLibraryID: tykLib.id).first { $0.id == sMid.id })
        #expect(afterDetail.updatedAt == syncTime)
        #expect(afterDetail.addedOrder == 30)
        #expect(afterDetail.finishedCount == 2)

        // Taiyaku library sorting.
        #expect(try catalog.fetchSeries(sourceID: tyk.id, taiyakuLibraryID: tykLib.id, sortOrder: .default).map(\.id) == [
            sPartial.id, sServerProg.id, sMid.id, sLocalProg.id, sUnread.id, sSuperseded.id,
        ])
        #expect(try catalog.fetchSeries(sourceID: tyk.id, taiyakuLibraryID: tykLib.id, sortOrder: .recentlyUpdated).map(\.id) == [
            sPartial.id, sServerProg.id, sMid.id, sUnread.id, sLocalProg.id, sSuperseded.id,
        ])
        #expect(try catalog.fetchSeries(sourceID: tyk.id, taiyakuLibraryID: tykLib.id, sortOrder: .titleAscending).map(\.id) == [
            sLocalProg.id, sServerProg.id, sSuperseded.id, sUnread.id, sPartial.id, sMid.id,
        ])
        #expect(try catalog.fetchSeries(sourceID: tyk.id, taiyakuLibraryID: tykLib.id, sortOrder: .titleDescending).map(\.id) == [
            sMid.id, sPartial.id, sUnread.id, sSuperseded.id, sServerProg.id, sLocalProg.id,
        ])
        #expect(try catalog.fetchSeries(sourceID: tyk.id, taiyakuLibraryID: tykLib.id, sortOrder: .mostUnread).map(\.id) == [
            sLocalProg.id, sServerProg.id, sUnread.id, sPartial.id, sMid.id, sSuperseded.id,
        ])

        // Taiyaku status filters.
        #expect(Set(try catalog.fetchSeries(sourceID: tyk.id, taiyakuLibraryID: tykLib.id, statusFilter: .inProgress).map(\.id)) == [
            sMid.id, sPartial.id, sLocalProg.id, sServerProg.id,
        ])
        #expect(Set(try catalog.fetchSeries(sourceID: tyk.id, taiyakuLibraryID: tykLib.id, statusFilter: .unread).map(\.id)) == [
            sMid.id, sPartial.id, sLocalProg.id, sServerProg.id, sUnread.id,
        ])

        // OPDS + Local items (older updatedAt than Taiyaku syncTime!) to verify Ruling 3 on .all + .recentlyUpdated.
        let opdsLibA = OPDSLibrary(sourceID: opds.id, remoteKey: "A", name: "Lib A", sortOrder: 0)
        let opdsLibB = OPDSLibrary(sourceID: opds.id, remoteKey: "B", name: "Lib B", sortOrder: 1)
        let opdsOld = Series(id: "opds:s:old", sourceID: opds.id, title: "OPDS Old", volumeCount: 5, unreadCount: 3, updatedAt: Date(timeIntervalSince1970: 500))
        let opdsPartialOnly = Series(id: "opds:s:partialonly", sourceID: opds.id, title: "OPDS Partial", volumeCount: 5, unreadCount: 3, updatedAt: Date(timeIntervalSince1970: 600))
        let opdsNew = Series(id: "opds:s:new", sourceID: opds.id, title: "OPDS New", volumeCount: 3, unreadCount: 3, updatedAt: Date(timeIntervalSince1970: 1_500))
        let vOpdsOld = Volume(id: "opds:v:old", sourceID: opds.id, seriesID: opdsOld.id, title: "Old 1")
        let vOpdsPartial1 = Volume(id: "opds:v:p1", sourceID: opds.id, seriesID: opdsPartialOnly.id, title: "P1")
        let vOpdsPartial2 = Volume(id: "opds:v:p2", sourceID: opds.id, seriesID: opdsPartialOnly.id, title: "P2")
        let vOpdsNew = Volume(id: "opds:v:new", sourceID: opds.id, seriesID: opdsNew.id, title: "New 1")
        try await catalog.addCrawled(
            series: [opdsOld, opdsPartialOnly, opdsNew],
            volumes: [vOpdsOld, vOpdsPartial1, vOpdsPartial2, vOpdsNew],
            sourceID: opds.id,
            isComplete: true,
            libraries: [opdsLibA, opdsLibB],
            seriesLibraryIDs: [opdsOld.id: [opdsLibA.id], opdsPartialOnly.id: [opdsLibA.id], opdsNew.id: [opdsLibB.id]]
        )
        // addCrawled recalculates volumeCount/unreadCount from stored volumes; mark 1 of 2 finished.
        try progressStore.saveProgress(ReadingProgress(volumeID: vOpdsPartial1.id, editionKey: "default", pageIndex: 10, totalPages: 10, isCompleted: true, updatedAt: Date(timeIntervalSince1970: 2_000)))
        try catalog.recalculateUnreadCount(seriesID: opdsPartialOnly.id)
        try downloads.updateState(
            sourceID: opds.id,
            volumeID: vOpdsOld.id,
            editionKey: "default",
            state: .completed(localPath: "opds/old/default.cbz", byteSize: 123)
        )
        try progressStore.saveProgress(ReadingProgress(volumeID: vOpdsOld.id, editionKey: "default", pageIndex: 10, totalPages: 50, isCompleted: false, updatedAt: Date(timeIntervalSince1970: 4_000)))
        try progressStore.saveProgress(ReadingProgress(volumeID: vOpdsNew.id, editionKey: "default", pageIndex: 10, totalPages: 50, isCompleted: false, updatedAt: Date(timeIntervalSince1970: 5_000)))

        let localSeries = Series(id: "local:s:1", sourceID: local.id, title: "Local Book", volumeCount: 1, unreadCount: 1, updatedAt: Date(timeIntervalSince1970: 1_000))
        let localVol = Volume(id: "local:v:1", sourceID: local.id, seriesID: localSeries.id, title: "Local 1")
        try catalog.upsertCatalog(sourceID: local.id, series: [localSeries], volumes: [localVol])

        // .all under .recentlyUpdated puts OPDS/Local (updatedAt DESC) before Taiyaku (addedOrder DESC).
        #expect(try catalog.fetchSeries(sortOrder: .recentlyUpdated).map(\.id) == [
            opdsNew.id, localSeries.id, opdsPartialOnly.id, opdsOld.id,
            sPartial.id, sServerProg.id, sMid.id, sUnread.id, sLocalProg.id, sSuperseded.id,
        ])
        // .all under .default uses localizedStandardCompare Title (A-Z).
        #expect(try catalog.fetchSeries(sortOrder: .default).map(\.id) == [
            sLocalProg.id, sServerProg.id, sSuperseded.id, sUnread.id, localSeries.id, opdsNew.id, opdsOld.id, opdsPartialOnly.id, sPartial.id, sMid.id,
        ])
        // .downloaded includes completed downloads AND .local items.
        #expect(Set(try catalog.fetchSeries(statusFilter: .downloaded).map(\.id)) == [opdsOld.id, localSeries.id])
        // OPDS partial progress with finishedCount == nil (no incomplete reading_progress) counts as .inProgress.
        #expect(Set(try catalog.fetchSeries(opdsLibraryID: opdsLibA.id, statusFilter: .inProgress).map(\.id)) == [opdsOld.id, opdsPartialOnly.id])
        #expect(try catalog.fetchSeries(opdsLibraryID: opdsLibB.id, statusFilter: .inProgress).map(\.id) == [opdsNew.id])
        // fetchContinueReading narrows to libA and offline items only.
        #expect(try catalog.fetchContinueReading(limit: 10, opdsLibraryID: opdsLibA.id, statusFilter: .downloaded).map(\.id) == [vOpdsOld.id])
        #expect(try catalog.fetchContinueReading(limit: 10, opdsLibraryID: opdsLibB.id, statusFilter: .downloaded).isEmpty)
        #expect(try catalog.fetchContinueReading(limit: 10, opdsLibraryID: opdsLibB.id, statusFilter: .all).map(\.id) == [vOpdsNew.id])
    }

    @Test func testRecalculateSeriesCountsClearsFinishedCountOnPartialMultiLibraryHydration() async throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)

        let source = Source(id: "tyk-partial", kind: .taiyaku, name: "Taiyaku")
        try catalog.upsertSources([source])

        let lib1 = TaiyakuLibrary(id: "tyk-partial:library:1", sourceID: source.id, remoteID: 1, name: "Lib 1", scanned: true, sortOrder: 0)
        let lib2 = TaiyakuLibrary(id: "tyk-partial:library:2", sourceID: source.id, remoteID: 2, name: "Lib 2", scanned: true, sortOrder: 1)

        let series = Series(
            id: "tyk-partial:series:1",
            sourceID: source.id,
            title: "Multi Lib Series",
            volumeCount: 5,
            unreadCount: 4,
            finishedCount: 1
        )
        let v1 = Volume(id: "tyk-partial:work:1", sourceID: source.id, seriesID: series.id, title: "Vol 1", serverReadState: .finished)
        let v2 = Volume(id: "tyk-partial:work:2", sourceID: source.id, seriesID: series.id, title: "Vol 2", serverReadState: .unread)

        let partialSeries = Series(
            id: "tyk-partial:series:2",
            sourceID: source.id,
            title: "Unhydrated Partial Series",
            volumeCount: 5,
            unreadCount: 4,
            finishedCount: 1
        )
        let p1 = Volume(id: "tyk-partial:work:p1", sourceID: source.id, seriesID: partialSeries.id, title: "P Vol 1", serverReadState: .unread)
        let p2 = Volume(id: "tyk-partial:work:p2", sourceID: source.id, seriesID: partialSeries.id, title: "P Vol 2", serverReadState: .unread)

        try await catalog.upsertTaiyakuCatalog(
            sourceID: source.id,
            series: [series, partialSeries],
            volumes: [v1, v2, p1, p2],
            libraries: [lib1, lib2],
            seriesMemberships: [
                .init(libraryID: lib1.id, seriesID: series.id, sourceID: source.id, volumeCount: 2, unreadCount: 1, sortOrder: 0, finishedCount: 1),
                .init(libraryID: lib2.id, seriesID: series.id, sourceID: source.id, volumeCount: 3, unreadCount: 3, sortOrder: 0, finishedCount: 0),
                .init(libraryID: lib1.id, seriesID: partialSeries.id, sourceID: source.id, volumeCount: 2, unreadCount: 2, sortOrder: 1, finishedCount: 0),
                .init(libraryID: lib2.id, seriesID: partialSeries.id, sourceID: source.id, volumeCount: 3, unreadCount: 2, sortOrder: 1, finishedCount: 1),
            ],
            volumeMemberships: [
                .init(libraryID: lib1.id, volumeID: v1.id, sourceID: source.id),
                .init(libraryID: lib1.id, volumeID: v2.id, sourceID: source.id),
                .init(libraryID: lib1.id, volumeID: p1.id, sourceID: source.id),
                .init(libraryID: lib1.id, volumeID: p2.id, sourceID: source.id),
            ]
        )

        #expect(Set(try catalog.fetchSeries(statusFilter: .inProgress).map(\.id)) == [series.id, partialSeries.id])

        // Mark the sole finished volume in hydrated lib1 unread while lib2 remains unhydrated.
        try catalog.setServerReadState(.unread, forVolumeID: v1.id)
        try catalog.recalculateUnreadCount(seriesID: series.id)
        try catalog.recalculateUnreadCount(seriesID: partialSeries.id)

        let globalSeries = try #require(try catalog.fetchSeries().first { $0.id == series.id })
        #expect(globalSeries.unreadCount == 5)
        #expect(globalSeries.finishedCount == nil)

        let lib1Series = try #require(try catalog.fetchSeries(sourceID: source.id, taiyakuLibraryID: lib1.id).first { $0.id == series.id })
        #expect(lib1Series.unreadCount == 2)
        #expect(lib1Series.finishedCount == 0)

        let lib2Series = try #require(try catalog.fetchSeries(sourceID: source.id, taiyakuLibraryID: lib2.id).first { $0.id == series.id })
        #expect(lib2Series.unreadCount == 3)
        #expect(lib2Series.finishedCount == 0)

        // With finishedCount cleared to nil on partial hydration, series drops out of .inProgress,
        // while partialSeries (0 < unreadCount 4 < volumeCount 5) still matches via fallback clause.
        #expect(try catalog.fetchSeries(statusFilter: .inProgress).map(\.id) == [partialSeries.id])
        #expect(try catalog.fetchSeries(sourceID: source.id, taiyakuLibraryID: lib1.id, statusFilter: .inProgress).isEmpty)
    }
}
