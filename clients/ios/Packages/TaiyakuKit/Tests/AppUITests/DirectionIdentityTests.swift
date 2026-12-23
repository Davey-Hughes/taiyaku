import Foundation
import SQLite3
import Testing
import ZIPFoundation
@testable import AppUI
import CoreModels
import DownloadEngine
import OPDSClient
import Storage
import TaiyakuAPI

private final class DirectionIdentityTransport: DownloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _startedRequests: [DownloadRequest] = []

    var startedRequests: [DownloadRequest] {
        lock.withLock { _startedRequests }
    }

    func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?) {}
    func startDownload(_ request: DownloadRequest) {
        lock.withLock { _startedRequests.append(request) }
    }
    func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) { completion(nil) }
    func cancelDownload(id: String) {}
}

private final class DirectionIdentityURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var routes: [String: (Int, String, Data)] = [:]

    static func reset() {
        lock.withLock { routes = [:] }
    }

    static func register(
        urlString: String,
        status: Int = 200,
        contentType: String = "application/json",
        body: String
    ) {
        lock.withLock {
            routes[urlString] = (status, contentType, Data(body.utf8))
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let matched = Self.lock.withLock { Self.routes[url.absoluteString] }
        let status = matched?.0 ?? 404
        let contentType = matched?.1 ?? "application/json"
        let data = matched?.2 ?? Data()
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": contentType]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func makeTinyCBZ(at url: URL, entryName: String = "001.png") throws {
    let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
    let pngData = try #require(Data(base64Encoded: pngBase64))
    let fm = FileManager.default
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    if fm.fileExists(atPath: url.path) {
        try fm.removeItem(at: url)
    }
    let archive = try Archive(url: url, accessMode: .create)
    try archive.addEntry(
        with: entryName,
        type: .file,
        uncompressedSize: Int64(pngData.count),
        provider: { position, size in
            pngData.subdata(in: Int(position)..<(Int(position) + size))
        }
    )
}

@Suite("DirectionIdentityAppUITests", .serialized)
struct DirectionIdentityAppUITests {
    @Test @MainActor func directionMembershipIsSeriesWide() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let source = Source(
            id: "tyk-wide",
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://home.taiyaku.example")!
        )
        try catalog.upsertSources([source])

        let seriesID = "tyk-wide:series:10"
        let series = Series(
            id: seriesID,
            sourceID: source.id,
            title: "Split Series",
            volumeCount: 2,
            unreadCount: 2,
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        let vol1 = Volume(
            id: "tyk-wide:work:split-1",
            sourceID: source.id,
            seriesID: seriesID,
            title: "Split 1",
            volumeNumber: 1,
            mediaKind: .comic
        )
        let vol2 = Volume(
            id: "tyk-wide:work:split-2",
            sourceID: source.id,
            seriesID: seriesID,
            title: "Split 2",
            volumeNumber: 2,
            mediaKind: .comic
        )
        try catalog.upsertCatalog(sourceID: source.id, series: [series], volumes: [vol1, vol2], editions: [])

        let lib1 = TaiyakuLibrary(id: "tyk-wide:library:1", sourceID: source.id, remoteID: 1, name: "Manga", scanned: true, sortOrder: 0)
        let lib2 = TaiyakuLibrary(id: "tyk-wide:library:2", sourceID: source.id, remoteID: 2, name: "Comics", scanned: true, sortOrder: 1)
        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [lib1, lib2],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(libraryID: lib1.id, seriesID: seriesID, sourceID: source.id, volumeCount: 1, unreadCount: 1, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: lib2.id, seriesID: seriesID, sourceID: source.id, volumeCount: 1, unreadCount: 1, sortOrder: 0),
            ],
            volumeMemberships: [
                TaiyakuLibraryVolumeMembership(libraryID: lib1.id, volumeID: vol1.id, sourceID: source.id),
                TaiyakuLibraryVolumeMembership(libraryID: lib2.id, volumeID: vol2.id, sourceID: source.id),
            ]
        )

        let identity = DirectionIdentity(catalogStore: catalog)
        let expected = DirectionContext(target: .series(10), libraries: [.library(1), .library(2)])
        #expect(identity.context(for: vol1, source: source, download: nil) == expected)
        #expect(identity.context(for: vol2, source: source, download: nil) == expected)

        // A library-scoped detail refresh must not narrow series-wide memberships.
        try catalog.upsertSeriesDetail(
            sourceID: source.id,
            series: series,
            volumes: [vol1],
            editions: [],
            taiyakuLibraryID: lib1.id
        )
        #expect(identity.context(for: vol1, source: source, download: nil) == expected)
        #expect(identity.context(for: vol2, source: source, download: nil) == expected)
    }

    @Test @MainActor func directionUnfiled() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let source = Source(
            id: "tyk-unfiled",
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://unfiled.taiyaku.example")!
        )
        try catalog.upsertSources([source])

        let slug = "one-shot-special"
        let seriesID = "tyk-unfiled:unfiled:\(slug)"
        let volumeID = TaiyakuClient.volumeID(sourceID: source.id, slug: slug)
        let series = Series(
            id: seriesID,
            sourceID: source.id,
            title: "One Shot Special",
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 1_000),
            itemKind: .book,
            standaloneVolumeID: volumeID
        )
        let volume = Volume(
            id: volumeID,
            sourceID: source.id,
            seriesID: seriesID,
            title: "One Shot Special",
            mediaKind: .comic
        )
        try catalog.upsertCatalog(sourceID: source.id, series: [series], volumes: [volume], editions: [])

        let lib7 = TaiyakuLibrary(id: "tyk-unfiled:library:7", sourceID: source.id, remoteID: 7, name: "Doujin", scanned: true, sortOrder: 0)
        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [lib7],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(libraryID: lib7.id, seriesID: seriesID, sourceID: source.id, volumeCount: 1, unreadCount: 1, sortOrder: 0),
            ],
            volumeMemberships: [
                TaiyakuLibraryVolumeMembership(libraryID: lib7.id, volumeID: volumeID, sourceID: source.id),
            ]
        )

        let identity = DirectionIdentity(catalogStore: catalog)
        #expect(
            identity.context(for: volume, source: source, download: nil)
                == DirectionContext(target: .work(slug: slug), libraries: [.library(7)])
        )
    }

    @Test @MainActor func directionDownloadRecovery() async throws {
        DirectionIdentityURLProtocol.reset()
        defer { DirectionIdentityURLProtocol.reset() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-dir-download-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("v7.sqlite")
        let host = "tyk-rec-\(UUID().uuidString.lowercased()).example"
        let baseURL = URL(string: "https://\(host)")!
        let sourceID = "tyk-rec"
        let slug = "solo-legacy"
        let volumeID = TaiyakuClient.volumeID(sourceID: sourceID, slug: slug)
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let relativeArchivePath = AppFileDirectories.downloadPath(
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: "default",
            fileExtension: "cbz"
        )
        let archiveURL = downloadsDir.appendingPathComponent(relativeArchivePath, isDirectory: false)
        try makeTinyCBZ(at: archiveURL)

        // Seed a v7 SQLite database containing a completed download without direction metadata and without catalog rows.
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

            INSERT INTO sources VALUES ('\(sourceID)', 'taiyaku', 'Recovery Server', '\(baseURL.absoluteString)', NULL);
            INSERT INTO downloads VALUES ('\(sourceID)', '\(volumeID)', 'default', 'https://\(host)/api/works/\(slug)/default/download', 'completed', 128, 128, '\(archiveURL.path)', 128, NULL, 1000);
            """
            #expect(sqlite3_exec(dbPtr, setupSQL, nil, nil, nil) == SQLITE_OK)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DirectionIdentityURLProtocol.self]
        let urlSession = URLSession(configuration: config)
        let suiteName = "taiyaku.dir.recovery.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let source = Source(id: sourceID, kind: .taiyaku, name: "Recovery Server", baseURL: baseURL)

        // 1. Before any catalog refresh, the v7 download row has no saved context and stays session-only.
        do {
            let db = try DatabaseManager.onDisk(url: dbURL)
            let downloadStore = DownloadStore(database: db)
            let manager = DownloadManager(
                downloadStore: downloadStore,
                transport: DirectionIdentityTransport(),
                downloadsDirectory: tempDir.appendingPathComponent("Downloads", isDirectory: true)
            )
            let env = AppEnvironment(
                database: db,
                downloadManager: manager,
                userDefaults: defaults,
                urlSession: urlSession
            )
            await env.storedPathRewrite?.value

            let recordID = DownloadManager.downloadID(sourceID: sourceID, volumeID: volumeID, editionKey: "default")
            let v7Record = try #require(manager.record(for: recordID))
            #expect(v7Record.directionContext == nil)

            env.openDownloadedRecord(v7Record, catalogVolume: nil)
            let session = try #require(env.activeReaderSession)
            let identity = DirectionIdentity(catalogStore: env.catalogStore)
            let beforeRefresh = identity.context(for: session.volume, source: source, download: v7Record)
            #expect(beforeRefresh == DirectionContext(target: nil, libraries: []))

            // A legacy download without identity must not pick up another title's stored override.
            let resolvedBefore = beforeRefresh.resolve(
                global: .rtl,
                choices: [.work(slug: slug): .ltr, .library(5): .ltr]
            )
            #expect(resolvedBefore.override == nil)
            #expect(resolvedBefore.effective == .rtl)

            // 2. Complete catalog refresh backfills directionContext on the persisted download row.
            DirectionIdentityURLProtocol.register(
                urlString: "https://\(host)/api/library/status",
                body: """
                {
                  "restricted": false,
                  "libraries": [
                    { "id": 5, "name": "One-Shots", "scanned": true }
                  ]
                }
                """
            )
            let gridBody = """
            {
              "series": [],
              "unfiled": [
                {
                  "id": 99,
                  "slug": "\(slug)",
                  "title": "Solo Legacy",
                  "aligned": false,
                  "pages": 1,
                  "opens": "default",
                  "unread": true,
                  "editions": [
                    { "key": "default", "label": "CBZ", "members": 1, "pages": 1, "missing": 0, "book": false }
                  ]
                }
              ]
            }
            """
            DirectionIdentityURLProtocol.register(urlString: "https://\(host)/api/library/series", body: gridBody)
            DirectionIdentityURLProtocol.register(urlString: "https://\(host)/api/library/series?library=5", body: gridBody)

            try await env.refreshSource(source)

            let expected = DirectionContext(target: .work(slug: slug), libraries: [.library(5)])
            let backfilledInStore = try #require(
                try downloadStore.fetchDownload(sourceID: sourceID, volumeID: volumeID, editionKey: "default")
            )
            #expect(backfilledInStore.directionContext == expected)
            #expect(manager.record(for: recordID)?.directionContext == expected)
        }

        // 3. Reopen after relaunch and prune the catalog: saved context must still be retained.
        do {
            let db = try DatabaseManager.onDisk(url: dbURL)
            let downloadStore = DownloadStore(database: db)
            let manager = DownloadManager(
                downloadStore: downloadStore,
                transport: DirectionIdentityTransport(),
                downloadsDirectory: tempDir.appendingPathComponent("Downloads", isDirectory: true)
            )
            let env = AppEnvironment(
                database: db,
                downloadManager: manager,
                userDefaults: defaults,
                urlSession: urlSession
            )
            await env.storedPathRewrite?.value

            DirectionIdentityURLProtocol.register(
                urlString: "https://\(host)/api/library/status",
                body: """
                { "restricted": false, "libraries": [] }
                """
            )
            DirectionIdentityURLProtocol.register(
                urlString: "https://\(host)/api/library/series",
                body: """
                { "series": [], "unfiled": [] }
                """
            )

            try await env.refreshSource(source)
            #expect(try env.catalogStore.fetchVolume(id: volumeID, includeEPUB: true) == nil)

            let recordID = DownloadManager.downloadID(sourceID: sourceID, volumeID: volumeID, editionKey: "default")
            let retained = try #require(manager.record(for: recordID))
            let expected = DirectionContext(target: .work(slug: slug), libraries: [.library(5)])
            #expect(retained.directionContext == expected)

            env.openDownloadedRecord(retained, catalogVolume: nil)
            let session = try #require(env.activeReaderSession)
            let identity = DirectionIdentity(catalogStore: env.catalogStore)
            #expect(identity.context(for: session.volume, source: source, download: retained) == expected)
        }

        // Also verify a legacy v7 OPDS download with no catalog stays session-only while inheriting .localSource.
        let opdsSource = Source(
            id: "opds-legacy",
            kind: .opds,
            name: "Legacy OPDS",
            baseURL: URL(string: "https://opds-legacy.example/catalog")!
        )
        let legacyOPDSRecord = DownloadRecord(
            sourceID: opdsSource.id,
            volumeID: "\(opdsSource.id):vol:orphan-opds",
            editionKey: "default",
            remoteURL: URL(string: "https://opds-legacy.example/orphan.cbz"),
            state: .completed(localPath: archiveURL.path, byteSize: 128),
            directionContext: nil
        )
        let dbOPDS = try DatabaseManager.inMemory()
        try CatalogStore(database: dbOPDS).upsertSources([opdsSource])
        let opdsIdentity = DirectionIdentity(catalogStore: CatalogStore(database: dbOPDS))
        let opdsPlaceholderVol = Volume(
            id: legacyOPDSRecord.volumeID,
            sourceID: opdsSource.id,
            seriesID: "\(opdsSource.id):offline-downloads",
            title: "Orphan OPDS"
        )
        let legacyOPDSContext = opdsIdentity.context(for: opdsPlaceholderVol, source: opdsSource, download: legacyOPDSRecord)
        #expect(legacyOPDSContext == DirectionContext(target: nil, libraries: [.localSource]))
        let legacyOPDSResolved = legacyOPDSContext.resolve(
            global: .rtl,
            choices: [.localSource: .ltr, .localTitle("orphan-opds"): .rtl]
        )
        #expect(legacyOPDSResolved.override == nil)
        #expect(legacyOPDSResolved.effective == .ltr)
    }

    @Test @MainActor func directionOPDSIdentity() async throws {
        DirectionIdentityURLProtocol.reset()
        defer { DirectionIdentityURLProtocol.reset() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-dir-opds-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let host = "opds-id-\(UUID().uuidString.lowercased()).example"
        let rootURL = URL(string: "https://\(host)/opds/v2/catalog")!
        let source = Source(id: "opds-id", kind: .opds, name: "Komga", baseURL: rootURL)

        let db = try DatabaseManager.inMemory()
        try CatalogStore(database: db).upsertSources([source])
        let downloadStore = DownloadStore(database: db)
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: DirectionIdentityTransport(),
            downloadsDirectory: tempDir.appendingPathComponent("Downloads", isDirectory: true)
        )
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DirectionIdentityURLProtocol.self]
        let urlSession = URLSession(configuration: config)
        let suiteName = "taiyaku.dir.opds.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            downloadManager: manager,
            userDefaults: defaults,
            urlSession: urlSession
        )
        await env.storedPathRewrite?.value
        let identity = DirectionIdentity(catalogStore: env.catalogStore)

        // 1. Grouped publication: direct stream and download agree on the same series target.
        let groupedPub = OPDSPublication(
            id: "pub-dungeon-1",
            title: "Dungeon Vol 1",
            series: OPDSSeriesInfo(name: "Dungeon", identifier: "dungeon-1", position: 1),
            links: [
                OPDSLink(
                    href: URL(string: "https://\(host)/books/dungeon-1.cbz")!,
                    type: "application/vnd.comicbook+zip",
                    rels: ["http://opds-spec.org/acquisition"]
                ),
            ],
            readingOrder: [
                OPDSLink(href: URL(string: "https://\(host)/pages/1.jpg")!, type: "image/jpeg"),
            ]
        )

        try await env.openOPDSPublication(groupedPub, source: source)
        let groupedStreamSession = try #require(env.activeReaderSession)
        #expect(!DirectionIdentity.isPlaceholderSeriesID(groupedStreamSession.volume.seriesID, sourceID: source.id))
        let groupedStreamContext = identity.context(for: groupedStreamSession.volume, source: source, download: nil)

        try env.enqueueOPDSPublicationDownload(groupedPub, source: source)
        let groupedRecordID = DownloadManager.downloadID(
            sourceID: source.id,
            volumeID: "\(source.id):vol:\(groupedPub.id)",
            editionKey: "default"
        )
        let groupedDownloadRecord = try #require(manager.record(for: groupedRecordID))
        let expectedGrouped = DirectionContext(target: .localSeries("dungeon-1"), libraries: [.localSource])
        #expect(groupedStreamContext == expectedGrouped)
        #expect(groupedDownloadRecord.directionContext == expectedGrouped)

        // 2. Two ungrouped OPDS publications produce distinct standalone targets (never shared opds-browse).
        let ungroupedA = OPDSPublication(
            id: "pub-solo-a",
            title: "Solo A",
            links: [
                OPDSLink(
                    href: URL(string: "https://\(host)/books/solo-a.cbz")!,
                    type: "application/vnd.comicbook+zip",
                    rels: ["http://opds-spec.org/acquisition"]
                ),
            ],
            readingOrder: [
                OPDSLink(href: URL(string: "https://\(host)/pages/a1.jpg")!, type: "image/jpeg"),
            ]
        )
        let ungroupedB = OPDSPublication(
            id: "pub-solo-b",
            title: "Solo B",
            links: [
                OPDSLink(
                    href: URL(string: "https://\(host)/books/solo-b.cbz")!,
                    type: "application/vnd.comicbook+zip",
                    rels: ["http://opds-spec.org/acquisition"]
                ),
            ],
            readingOrder: [
                OPDSLink(href: URL(string: "https://\(host)/pages/b1.jpg")!, type: "image/jpeg"),
            ]
        )

        try await env.openOPDSPublication(ungroupedA, source: source)
        let sessionA = try #require(env.activeReaderSession)
        let contextA = identity.context(for: sessionA.volume, source: source, download: nil)

        try await env.openOPDSPublication(ungroupedB, source: source)
        let sessionB = try #require(env.activeReaderSession)
        let contextB = identity.context(for: sessionB.volume, source: source, download: nil)

        #expect(contextA == DirectionContext(target: .localTitle("pub-solo-a"), libraries: [.localSource]))
        #expect(contextB == DirectionContext(target: .localTitle("pub-solo-b"), libraries: [.localSource]))
        #expect(contextA.target != contextB.target)

        // Pinning A must not affect B.
        let standalonePin: [DirectionTarget: ReadingDirection] = [.localTitle("pub-solo-a"): .ltr]
        #expect(contextA.resolve(global: .rtl, choices: standalonePin).effective == .ltr)
        #expect(contextB.resolve(global: .rtl, choices: standalonePin).effective == .rtl)
        try env.directionCoordinator.set(.ltr, for: .localTitle("pub-solo-a"), source: source)

        try env.enqueueOPDSPublicationDownload(ungroupedA, source: source)
        let soloRecordID = DownloadManager.downloadID(
            sourceID: source.id,
            volumeID: "\(source.id):vol:\(ungroupedA.id)",
            editionKey: "default"
        )
        #expect(manager.record(for: soloRecordID)?.directionContext == contextA)

        // 3. A later full crawl that groups pub-solo-a and a sibling under crawl navigation context
        // replaces the standalone target without letting the old standalone pin leak onto siblings.
        let sagaFeedURL = URL(string: "https://\(host)/opds/v2/series/saga-9")!
        DirectionIdentityURLProtocol.register(
            urlString: rootURL.absoluteString,
            contentType: "application/opds+json",
            body: """
            {
              "metadata": { "title": "Root" },
              "navigation": [
                {
                  "title": "Saga",
                  "href": "\(sagaFeedURL.absoluteString)",
                  "type": "application/opds+json",
                  "identifier": "saga-9"
                }
              ]
            }
            """
        )
        DirectionIdentityURLProtocol.register(
            urlString: sagaFeedURL.absoluteString,
            contentType: "application/opds+json",
            body: """
            {
              "metadata": { "title": "Saga" },
              "publications": [
                {
                  "metadata": { "identifier": "pub-solo-a", "title": "Saga Vol 1" },
                  "links": [
                    { "rel": "http://opds-spec.org/acquisition", "href": "https://\(host)/books/solo-a.cbz", "type": "application/vnd.comicbook+zip" }
                  ]
                },
                {
                  "metadata": { "identifier": "pub-sibling", "title": "Saga Vol 2" },
                  "links": [
                    { "rel": "http://opds-spec.org/acquisition", "href": "https://\(host)/books/sibling.cbz", "type": "application/vnd.comicbook+zip" }
                  ]
                }
              ]
            }
            """
        )

        try await env.refreshSource(source)

        let expectedRegrouped = DirectionContext(target: .localSeries("saga"), libraries: [.localSource])
        #expect(manager.record(for: soloRecordID)?.directionContext == expectedRegrouped)

        // Opening pub-solo-a again from a partial flat feed (without series metadata) prefers the catalog grouping.
        try await env.openOPDSPublication(ungroupedA, source: source)
        let regroupedStreamSession = try #require(env.activeReaderSession)
        #expect(regroupedStreamSession.volume.seriesID == "\(source.id):series:saga")
        let regroupedContextA = identity.context(for: regroupedStreamSession.volume, source: source, download: nil)
        #expect(regroupedContextA == expectedRegrouped)

        let siblingVol = try #require(try env.catalogStore.fetchVolume(id: "\(source.id):vol:pub-sibling"))
        let siblingContext = identity.context(for: siblingVol, source: source, download: nil)
        #expect(siblingContext == expectedRegrouped)

        #expect(try env.directionStore.choices(in: .local(sourceID: source.id)).isEmpty)

        // Old standalone pin on pub-solo-a does not pin either regrouped volume or its sibling.
        #expect(regroupedContextA.resolve(global: .rtl, choices: standalonePin).override == nil)
        #expect(regroupedContextA.resolve(global: .rtl, choices: standalonePin).effective == .rtl)
        #expect(siblingContext.resolve(global: .rtl, choices: standalonePin).override == nil)
        #expect(siblingContext.resolve(global: .rtl, choices: standalonePin).effective == .rtl)

        // Re-enqueueing from a partial flat feed preserves the existing crawled series grouping.
        try env.enqueueOPDSPublicationDownload(ungroupedA, source: source)
        let afterPartialEnqueue = try #require(try env.catalogStore.fetchVolume(id: "\(source.id):vol:pub-solo-a"))
        #expect(afterPartialEnqueue.seriesID == "\(source.id):series:saga")
    }

    @Test @MainActor func directionLocalImportsIdentity() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-dir-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dir1 = tempDir.appendingPathComponent("part1", isDirectory: true)
        let dir2 = tempDir.appendingPathComponent("part2", isDirectory: true)
        let grouped1 = dir1.appendingPathComponent("Grouped Saga.cbz")
        let grouped2 = dir2.appendingPathComponent("Grouped Saga.cbz")
        let solo1 = tempDir.appendingPathComponent("Independent One.cbz")
        let solo2 = tempDir.appendingPathComponent("Independent Two.cbz")
        for (index, file) in [grouped1, grouped2, solo1, solo2].enumerated() {
            try makeTinyCBZ(at: file, entryName: String(format: "%03d.png", index + 1))
        }

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: DirectionIdentityTransport(),
            downloadsDirectory: tempDir.appendingPathComponent("Downloads", isDirectory: true)
        )
        let suiteName = "taiyaku.dir.local.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            downloadManager: manager,
            localStorageDirectory: tempDir.appendingPathComponent("LocalStorage", isDirectory: true),
            userDefaults: defaults
        )
        await env.storedPathRewrite?.value

        let importReport = try await env.importLocalArchives([grouped1, grouped2, solo1, solo2])
        #expect(importReport.importedCount == 4)

        let localSource = try #require(env.sources.first(where: { $0.kind == .local }))
        let identity = DirectionIdentity(catalogStore: env.catalogStore)

        let groupedSeriesID = AppEnvironment.localSeriesID(sourceID: localSource.id, filenameStem: "Grouped Saga")
        let groupedVolumes = try env.catalogStore.fetchVolumes(seriesID: groupedSeriesID, includeEPUB: true)
        #expect(groupedVolumes.count == 2)

        let groupedContext1 = identity.context(for: groupedVolumes[0], source: localSource, download: nil)
        let groupedContext2 = identity.context(for: groupedVolumes[1], source: localSource, download: nil)
        #expect(groupedContext1 == groupedContext2)
        #expect(groupedContext1 == DirectionContext(target: .localSeries("grouped saga"), libraries: [.localSource]))

        let soloSeriesID1 = AppEnvironment.localSeriesID(sourceID: localSource.id, filenameStem: "Independent One")
        let soloSeriesID2 = AppEnvironment.localSeriesID(sourceID: localSource.id, filenameStem: "Independent Two")
        let soloVol1 = try #require(try env.catalogStore.fetchVolumes(seriesID: soloSeriesID1, includeEPUB: true).first)
        let soloVol2 = try #require(try env.catalogStore.fetchVolumes(seriesID: soloSeriesID2, includeEPUB: true).first)

        let soloContext1 = identity.context(for: soloVol1, source: localSource, download: nil)
        let soloContext2 = identity.context(for: soloVol2, source: localSource, download: nil)
        #expect(soloContext1.libraries == [.localSource])
        #expect(soloContext2.libraries == [.localSource])
        #expect(soloContext1.target != nil)
        #expect(soloContext2.target != nil)
        #expect(soloContext1.target != soloContext2.target)

        // Untitled archives get distinct stable individual targets instead of sharing one fallback series.
        let untitled1 = dir1.appendingPathComponent(" .cbz")
        let untitled2 = dir2.appendingPathComponent(" .cbz")
        try makeTinyCBZ(at: untitled1, entryName: "005.png")
        try makeTinyCBZ(at: untitled2, entryName: "006.png")
        let untitledReport = try await env.importLocalArchives([untitled1, untitled2])
        #expect(untitledReport.importedCount == 2)
        let untitledSeries = try env.catalogStore.fetchSeries(sourceID: localSource.id, includeEPUBOnly: true)
            .filter { $0.id.hasPrefix("\(localSource.id):standalone:") }
        #expect(untitledSeries.count == 2)
        let untitledVols = try untitledSeries.flatMap {
            try env.catalogStore.fetchVolumes(seriesID: $0.id, includeEPUB: true)
        }
        try #require(untitledVols.count == 2)
        let untitledContext1 = identity.context(for: untitledVols[0], source: localSource, download: nil)
        let untitledContext2 = identity.context(for: untitledVols[1], source: localSource, download: nil)
        #expect(untitledContext1.libraries == [.localSource])
        #expect(untitledContext2.libraries == [.localSource])
        if case .localTitle(let key1) = untitledContext1.target,
           case .localTitle(let key2) = untitledContext2.target
        {
            #expect(!key1.isEmpty && !key2.isEmpty && key1 != key2)
        } else {
            Issue.record("Expected distinct .localTitle targets for untitled local imports")
        }

        // Placeholder-backed local sessions without catalog or download identity stay session-only.
        let placeholderVol = Volume(
            id: "\(localSource.id):vol:unknown-placeholder",
            sourceID: localSource.id,
            seriesID: "\(localSource.id):offline-downloads",
            title: "Unknown"
        )
        let placeholderContext = identity.context(for: placeholderVol, source: localSource, download: nil)
        #expect(placeholderContext == DirectionContext(target: nil, libraries: [.localSource]))
    }

    @Test @MainActor func directionPlaceholderAndDownloadOwnershipGuards() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let opdsSource = Source(
            id: "opds-guard",
            kind: .opds,
            name: "Komga",
            baseURL: URL(string: "https://komga.example")!
        )
        let tykSource = Source(
            id: "tyk-guard",
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://home.taiyaku.example")!
        )
        try catalog.upsertSources([opdsSource, tykSource])

        // Exact placeholders are rejected; legitimate series IDs ending in those tokens are not.
        #expect(DirectionIdentity.isPlaceholderSeriesID("", sourceID: opdsSource.id) == true)
        #expect(DirectionIdentity.isPlaceholderSeriesID("\(opdsSource.id):offline-downloads", sourceID: opdsSource.id) == true)
        #expect(DirectionIdentity.isPlaceholderSeriesID("\(opdsSource.id):opds-browse", sourceID: opdsSource.id) == true)
        #expect(DirectionIdentity.isPlaceholderSeriesID("offline-downloads", sourceID: opdsSource.id) == true)
        #expect(DirectionIdentity.isPlaceholderSeriesID("opds-browse", sourceID: opdsSource.id) == true)

        let legitimateOfflineSuffix = "\(opdsSource.id):series:urn:offline-downloads"
        let legitimateBrowseSuffix = "\(opdsSource.id):series:cat:opds-browse"
        #expect(DirectionIdentity.isPlaceholderSeriesID(legitimateOfflineSuffix, sourceID: opdsSource.id) == false)
        #expect(DirectionIdentity.isPlaceholderSeriesID(legitimateBrowseSuffix, sourceID: opdsSource.id) == false)

        let identity = DirectionIdentity(catalogStore: catalog)
        let legitimateVol = Volume(
            id: "\(opdsSource.id):vol:pub-1",
            sourceID: opdsSource.id,
            seriesID: legitimateOfflineSuffix,
            title: "Legitimate Series"
        )
        #expect(
            identity.context(for: legitimateVol, source: opdsSource, download: nil)
                == DirectionContext(target: .localSeries("urn:offline-downloads"), libraries: [.localSource])
        )

        // Mismatched DownloadRecord (wrong sourceID or wrong volumeID) must be ignored.
        let uncatalogedVol = Volume(
            id: "\(tykSource.id):work:target-vol",
            sourceID: tykSource.id,
            seriesID: "\(tykSource.id):offline-downloads",
            title: "Offline Placeholder"
        )
        let wrongSourceDownload = DownloadRecord(
            sourceID: "other-source",
            volumeID: uncatalogedVol.id,
            editionKey: "default",
            state: .completed(localPath: "/tmp/a.cbz", byteSize: 64),
            directionContext: DirectionContext(target: .series(77), libraries: [.library(1)])
        )
        let wrongVolumeDownload = DownloadRecord(
            sourceID: tykSource.id,
            volumeID: "\(tykSource.id):work:other-vol",
            editionKey: "default",
            state: .completed(localPath: "/tmp/b.cbz", byteSize: 64),
            directionContext: DirectionContext(target: .series(88), libraries: [.library(2)])
        )
        let matchingDownload = DownloadRecord(
            sourceID: tykSource.id,
            volumeID: uncatalogedVol.id,
            editionKey: "default",
            state: .completed(localPath: "/tmp/c.cbz", byteSize: 64),
            directionContext: DirectionContext(target: .series(99), libraries: [.library(3)])
        )
        #expect(identity.context(for: uncatalogedVol, source: tykSource, download: wrongSourceDownload) == DirectionContext(target: nil, libraries: []))
        #expect(identity.context(for: uncatalogedVol, source: tykSource, download: wrongVolumeDownload) == DirectionContext(target: nil, libraries: []))
        #expect(identity.context(for: uncatalogedVol, source: tykSource, download: matchingDownload) == DirectionContext(target: .series(99), libraries: [.library(3)]))
    }

    @Test @MainActor func directionOnlineOpenDoesNotScanDownloads() async throws {
        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.dir.online-no-scan.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults)
        await env.storedPathRewrite?.value
        let source = Source(
            id: "tyk-online",
            kind: .taiyaku,
            name: "Online Server",
            baseURL: URL(string: "https://online.taiyaku.example")!
        )
        try env.catalogStore.upsertSources([source])
        let seriesID = "\(source.id):series:15"
        let series = Series(
            id: seriesID,
            sourceID: source.id,
            title: "Online Series",
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date()
        )
        let edition = Edition(
            id: "\(source.id):work:online-1:jp",
            key: "jp",
            label: "JP",
            pageCount: 10,
            isDefault: true,
            volumeID: "\(source.id):work:online-1"
        )
        let volume = Volume(
            id: "\(source.id):work:online-1",
            sourceID: source.id,
            seriesID: seriesID,
            title: "Online Vol 1",
            mediaKind: .comic,
            editions: [edition]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: [volume],
            editions: [edition]
        )
        env.reloadFromStore()

        // Seed unrelated download rows in SQLite to ensure they are never queried for catalog-backed opens.
        let downloadStore = DownloadStore(database: db)
        try downloadStore.enqueue(
            sourceID: source.id,
            volumeID: "\(source.id):work:other-dl",
            editionKey: "jp",
            remoteURL: nil,
            directionContext: DirectionContext(target: .series(404), libraries: [])
        )

        var providerCalls = 0
        let identity = DirectionIdentity(catalogStore: env.catalogStore)
        let resolvedFromIdentity = identity.context(for: volume, source: source) {
            providerCalls += 1
            return nil
        }
        #expect(resolvedFromIdentity == DirectionContext(target: .series(15), libraries: []))
        #expect(providerCalls == 0)

        let baselineLookups = env.directionDownloadLookupCount
        let (resolvedContext, _) = env.resolveDirection(for: volume)
        #expect(resolvedContext == DirectionContext(target: .series(15), libraries: []))
        #expect(env.directionDownloadLookupCount == baselineLookups)

        _ = env.makeReaderSession(volume: volume)
        #expect(env.directionDownloadLookupCount == baselineLookups)

        // When a volume is NOT in the catalog, the lazy download fallback runs and recovers its saved context.
        let uncataloged = Volume(
            id: "\(source.id):work:other-dl",
            sourceID: source.id,
            seriesID: "\(source.id):offline-downloads",
            title: "Uncataloged Download"
        )
        let (fallbackContext, _) = env.resolveDirection(for: uncataloged)
        #expect(fallbackContext == DirectionContext(target: .series(404), libraries: []))
        #expect(env.directionDownloadLookupCount == baselineLookups + 1)
    }
}
