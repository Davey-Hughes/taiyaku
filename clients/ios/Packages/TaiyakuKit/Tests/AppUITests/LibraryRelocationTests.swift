import Foundation
import SQLite3
import Testing
import ZIPFoundation
@testable import AppUI
@testable import ArchiveReader
@testable import CoreModels
@testable import DownloadEngine
@testable import Storage

private final class RelocationTransport: DownloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (DownloadTransportEvent) -> Void)?
    private var attempts: [String: UInt64] = [:]

    var startedIDs: [String] {
        lock.withLock { Array(attempts.keys) }
    }

    func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?) {
        lock.withLock { self.handler = handler }
    }

    func startDownload(_ request: DownloadRequest) {
        lock.withLock { attempts[request.id] = request.attempt }
    }

    func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) {
        completion(nil)
    }

    func cancelDownload(id: String) {}

    func finish(_ id: String, with file: URL) {
        let (handler, attempt) = lock.withLock { (self.handler, attempts[id] ?? 0) }
        handler?(.finished(id: id, attempt: attempt, temporaryFileURL: file, statusCode: 200))
    }
}

/// An app container laid out as the app lays it out, opened the way the app opens it.
private struct AppContainer {
    let root: URL
    let defaults: EphemeralUserDefaults

    init(root: URL, defaults: EphemeralUserDefaults = EphemeralUserDefaults()) {
        self.root = root
        self.defaults = defaults
    }

    var support: URL { root.appendingPathComponent("Library/Application Support", isDirectory: true) }
    var database: URL { support.appendingPathComponent("taiyaku.sqlite", isDirectory: false) }
    var downloads: URL { support.appendingPathComponent("Downloads", isDirectory: true) }
    var localLibrary: URL { support.appendingPathComponent("LocalLibrary", isDirectory: true) }

    @MainActor
    func open(_ opened: DatabaseManager? = nil) throws -> (env: AppEnvironment, transport: RelocationTransport) {
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: localLibrary, withIntermediateDirectories: true)
        let db = try opened ?? DatabaseManager.onDisk(url: database)
        let transport = RelocationTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: db),
            transport: transport,
            downloadsDirectory: downloads
        )
        let env = AppEnvironment(
            database: db,
            downloadManager: manager,
            localStorageDirectory: localLibrary,
            epubCacheDirectory: root.appendingPathComponent("Library/Caches/EPUBCache", isDirectory: true),
            userDefaults: defaults.defaults
        )
        return (env, transport)
    }

    func moved(to newRoot: URL) throws -> AppContainer {
        try FileManager.default.moveItem(at: root, to: newRoot)
        return AppContainer(root: newRoot, defaults: defaults)
    }

    /// Every file location the database holds, as stored.
    func storedPaths() throws -> [String] {
        try strings("""
            SELECT coverURL FROM series UNION ALL SELECT coverURL FROM volumes
            UNION ALL SELECT remoteURL FROM editions WHERE remoteURL NOT LIKE 'http%'
            UNION ALL SELECT localPath FROM downloads
            """)
    }

    func strings(_ query: String) throws -> [String] {
        try withRawDatabase { handle in
            var statement: OpaquePointer?
            #expect(sqlite3_prepare_v2(handle, query, -1, &statement, nil) == SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            var values: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                if let text = sqlite3_column_text(statement, 0) {
                    values.append(String(cString: text))
                }
            }
            return values
        }
    }

    func execute(_ sql: String) throws {
        try withRawDatabase { handle in
            #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(handle)))")
        }
    }

    private func withRawDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        #expect(sqlite3_open(database.path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        return try body(try #require(handle))
    }
}

@Suite("Library files after the app container moves", .serialized)
struct LibraryRelocationTests {
    private static let png = Data([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
        0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
        0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D, 0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
        0x44, 0xAE, 0x42, 0x60, 0x82,
    ])

    private static let comicDownloadID = "server:server:vol:comic:default"
    private static let comicDownloadPath = "server/server_vol_comic-4b375768/default.cbz"
    private static let importedComicID = "local:vol:e476786b-09cc-405a-97cd-29e7f11fb5fb"
    private static let bookDownloadPath = "server/server_vol_book-26ff563f/default.epub"

    // MARK: - Moving the container

    @Test("Imports, downloads, covers and progress survive two container moves")
    @MainActor
    func libraryFollowsTheContainer() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        var container = AppContainer(root: temp.appendingPathComponent("A", isDirectory: true))
        defer { container.defaults.cleanup() }
        try await buildLibrary(in: container)

        for name in ["B", "C"] {
            container = try container.moved(to: temp.appendingPathComponent(name, isDirectory: true))
            try await expectLibraryOpens(in: container)
            let stored = try container.storedPaths()
            #expect(stored.count == 8)
            #expect(stored.allSatisfy { !$0.contains(temp.path) && !$0.hasPrefix("/") && !$0.hasPrefix("file:") }, "\(stored)")
        }
    }

    @Test("A database from the released app opens in a container it was not written in")
    @MainActor
    func releasedDatabaseOpensInAnotherContainer() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let container = AppContainer(root: temp.appendingPathComponent("New", isDirectory: true))
        defer { container.defaults.cleanup() }
        try makeReleasedLibrary(in: container)
        let updatedAt = try container.strings("SELECT CAST(updatedAt AS TEXT) FROM downloads ORDER BY volumeID")

        try await expectLibraryOpens(in: container)
        let stored = try container.storedPaths()
        #expect(stored.count == 8)
        #expect(stored.allSatisfy { !$0.hasPrefix("/") && !$0.hasPrefix("file:") }, "\(stored)")
        #expect(try container.strings("SELECT CAST(updatedAt AS TEXT) FROM downloads ORDER BY volumeID") == updatedAt)

        let again = try container.moved(to: temp.appendingPathComponent("Newer", isDirectory: true))
        try await expectLibraryOpens(in: again)
    }

    @Test("Rows that could not be rewritten still resolve")
    @MainActor
    func rowsResolveWithoutBeingRewritten() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let container = AppContainer(root: temp.appendingPathComponent("New", isDirectory: true))
        defer { container.defaults.cleanup() }
        try makeReleasedLibrary(in: container)
        try container.execute("""
            CREATE TRIGGER keep_downloads BEFORE UPDATE OF localPath ON downloads BEGIN SELECT RAISE(ABORT, 'full'); END;
            CREATE TRIGGER keep_volumes BEFORE UPDATE OF coverURL ON volumes BEGIN SELECT RAISE(ABORT, 'full'); END;
            """)
        let refused = "SELECT coverURL FROM volumes UNION ALL SELECT localPath FROM downloads"
        let before = try container.strings(refused)

        // The second time, some rows are rewritten and some are not, as after a first run that was cut short.
        for _ in 0..<2 {
            try await expectLibraryOpens(in: container)
            #expect(try container.strings(refused) == before)
        }
        #expect(try container.strings("SELECT coverURL FROM series WHERE coverURL LIKE 'file:%'").isEmpty)
    }

    @Test("Stored paths are rewritten off the main thread, and nothing is missing meanwhile")
    @MainActor
    func rewriteDoesNotHoldUpTheMainThread() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let container = AppContainer(root: temp.appendingPathComponent("New", isDirectory: true))
        defer { container.defaults.cleanup() }
        try makeReleasedLibrary(in: container)
        let db = try DatabaseManager.onDisk(url: container.database)
        try await db.dbQueue.write { db in
            let onMain: @convention(c) (OpaquePointer?, Int32, UnsafeMutablePointer<OpaquePointer?>?) -> Void = { context, _, _ in
                sqlite3_result_int(context, Thread.isMainThread ? 1 : 0)
            }
            sqlite3_create_function(db.sqliteConnection, "on_main_thread", 0, SQLITE_UTF8, nil, onMain, nil, nil)
            try db.execute(sql: """
                CREATE TEMP TABLE rewrites (onMain INTEGER);
                CREATE TEMP TRIGGER t1 AFTER UPDATE OF localPath ON downloads BEGIN INSERT INTO rewrites VALUES (on_main_thread()); END;
                CREATE TEMP TRIGGER t2 AFTER UPDATE OF coverURL ON series BEGIN INSERT INTO rewrites VALUES (on_main_thread()); END;
                CREATE TEMP TRIGGER t3 AFTER UPDATE OF coverURL ON volumes BEGIN INSERT INTO rewrites VALUES (on_main_thread()); END;
                CREATE TEMP TRIGGER t4 AFTER UPDATE OF remoteURL ON editions BEGIN INSERT INTO rewrites VALUES (on_main_thread()); END;
                """)
        }

        let (env, _) = try container.open(db)
        #expect(env.series.filter { $0.coverURL != nil }.count == 2)
        #expect(env.downloadManager.downloads.values.filter(\.state.isCompleted).count == 2)
        await env.storedPathRewrite?.value

        let onMain = try await db.dbQueue.read { try Int.fetchAll($0, sql: "SELECT onMain FROM rewrites") }
        #expect(onMain == Array(repeating: 0, count: 8))
    }

    @Test("A path outside the app's own directories is neither followed nor rewritten")
    @MainActor
    func outsidePathsAreLeftAlone() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let container = AppContainer(root: temp.appendingPathComponent("New", isDirectory: true))
        defer { container.defaults.cleanup() }
        try makeReleasedLibrary(in: container)
        let outside = temp.appendingPathComponent("Elsewhere/Downloads/Manga/Series/vol.cbz", isDirectory: false)
        try makeComic(at: outside)
        let cover = temp.appendingPathComponent("Elsewhere/LocalLibrary/local/mine/cover.img", isDirectory: false)
        try write(Self.png, to: cover)
        try container.execute("""
            UPDATE downloads SET localPath = '\(outside.path)' WHERE volumeID = 'server:vol:comic';
            UPDATE volumes SET coverURL = '\(cover.absoluteString)' WHERE id = 'server:vol:comic';
            UPDATE editions SET remoteURL = '\(outside.absoluteString)' WHERE id = '\(Self.importedComicID):default';
            """)

        let (env, _) = try container.open()
        await env.storedPathRewrite?.value
        let ownArchive = container.downloads.appendingPathComponent(Self.comicDownloadPath)
        #expect(env.downloadManager.record(for: Self.comicDownloadID)?.state.localPath == ownArchive.path)
        #expect(try env.catalogStore.fetchVolume(id: "server:vol:comic")?.coverURL == nil)
        let imported = try #require(try env.catalogStore.fetchVolume(id: Self.importedComicID))
        let edition = try #require(imported.editions.first)
        #expect(!env.isEditionAvailableOffline(volume: imported, edition: edition))
        #expect(env.makePageProvider(for: imported, edition: edition) == nil)
        #expect(try container.strings("SELECT localPath FROM downloads WHERE volumeID = 'server:vol:comic'") == [outside.path])
        #expect(try container.strings("SELECT coverURL FROM volumes WHERE id = 'server:vol:comic'") == [cover.absoluteString])
        #expect(try container.strings("SELECT remoteURL FROM editions WHERE volumeID = '\(Self.importedComicID)'") == [outside.absoluteString])
    }

    // MARK: - Downloads whose file is gone

    @Test("A completed download whose file is gone can be downloaded again")
    @MainActor
    func missingDownloadCanBeFetchedAgain() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let container = AppContainer(root: temp.appendingPathComponent("New", isDirectory: true))
        defer { container.defaults.cleanup() }
        try makeReleasedLibrary(in: container)
        try FileManager.default.removeItem(at: container.downloads.appendingPathComponent(Self.comicDownloadPath))

        let (env, transport) = try container.open()
        let volume = try #require(try env.catalogStore.fetchVolume(id: "server:vol:comic"))
        let edition = try #require(volume.editions.first)
        #expect(env.downloadManager.record(for: Self.comicDownloadID)?.state == .remote)
        #expect(!env.isEditionAvailableOffline(volume: volume, edition: edition))
        #expect(env.progressFor("server:vol:comic")?.pageIndex == 1)
        // The query below opens a connection of its own, which is refused while the rewrite is writing.
        await env.storedPathRewrite?.value
        #expect(try container.strings("SELECT stateKind FROM downloads WHERE volumeID = 'server:vol:comic'") == ["completed"])
        #expect(env.downloadManager.record(for: "server:server:vol:book:default")?.state.isCompleted == true)

        try env.enqueueDownload(volume: volume, editions: [edition])
        #expect(transport.startedIDs == [Self.comicDownloadID])
        let staged = temp.appendingPathComponent("again.tmp")
        try makeComic(at: staged)
        transport.finish(Self.comicDownloadID, with: staged)
        await env.downloadManager.waitForPendingCommits()
        #expect(env.isEditionAvailableOffline(volume: volume, edition: edition))
    }

    @Test("A download that cannot be looked at for now is not taken for a missing one")
    @MainActor
    func unreadableDownloadStaysDownloaded() async throws {
        let temp = try makeTempDirectory()
        let container = AppContainer(root: temp.appendingPathComponent("New", isDirectory: true))
        defer { container.defaults.cleanup() }
        let closed = container.downloads.appendingPathComponent("server", isDirectory: true).path
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: closed)
            try? FileManager.default.removeItem(at: temp)
        }
        try makeReleasedLibrary(in: container)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: closed)

        let (env, _) = try container.open()
        let volume = try #require(try env.catalogStore.fetchVolume(id: "server:vol:comic"))
        #expect(env.downloadManager.record(for: Self.comicDownloadID)?.state.isCompleted == true)
        #expect(volume.editions.first?.downloadState.isCompleted == true)
    }

    // MARK: - Shared checks

    @MainActor
    private func expectLibraryOpens(in container: AppContainer) async throws {
        let (env, transport) = try container.open()
        let root = container.root.path

        let local = env.series.filter { $0.sourceID == "local" }
        #expect(Set(local.map(\.title)) == ["Comic One", "光の庭園"])
        for series in local {
            let volume = try #require(try env.catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: true).first)
            for cover in [series.coverURL, volume.coverURL] {
                let cover = try #require(cover)
                #expect(cover.path.hasPrefix(root))
                #expect(try Data(contentsOf: cover) == Self.png)
            }
        }

        let comic = try #require(local.first { $0.title == "Comic One" }?.standaloneVolumeID)
        let book = try #require(local.first { $0.title == "光の庭園" }?.standaloneVolumeID)
        #expect(env.progressFor(comic)?.pageIndex == 1)
        #expect(env.progressFor("server:vol:comic")?.pageIndex == 1)

        for id in [comic, "server:vol:comic"] {
            let volume = try #require(try env.catalogStore.fetchVolume(id: id))
            let edition = try #require(volume.editions.first)
            #expect(env.isEditionAvailableOffline(volume: volume, edition: edition))
            let provider = try #require(env.makePageProvider(for: volume, edition: edition) as? CBZArchiveReader, "\(id)")
            #expect(try await provider.pageData(at: 1) == Self.png)
        }
        for id in [book, "server:vol:book"] {
            let volume = try #require(try env.catalogStore.fetchVolume(id: id))
            let edition = try #require(volume.editions.first)
            #expect(env.isEditionAvailableOffline(volume: volume, edition: edition))
            let file = try await env.resolveLocalEPUBFile(for: volume, edition: edition)
            #expect(file.path.hasPrefix(root))
            #expect(try EPUBArchive(fileURL: file).metadata.title == "光の庭園")
        }
        for id in ["server:vol:comic", "server:vol:book"] {
            let thumbnail = try #require(env.downloadManager.localThumbnailURL(forVolumeID: id))
            #expect(thumbnail.path.hasPrefix(root))
        }
        #expect(transport.startedIDs.isEmpty)
        await env.storedPathRewrite?.value
    }

    // MARK: - Fixtures

    @MainActor
    private func buildLibrary(in container: AppContainer) async throws {
        let picked = container.root.appendingPathComponent("tmp", isDirectory: true)
        let comic = picked.appendingPathComponent("Comic One.cbz")
        let book = picked.appendingPathComponent("novel.epub")
        try makeComic(at: comic)
        try makeBook(at: book)

        let (env, transport) = try container.open()
        _ = try await env.importLocalArchives([comic, book])
        let imported = try #require(env.series.first { $0.title == "Comic One" }?.standaloneVolumeID)

        try env.catalogStore.upsertSources([
            Source(id: "server", kind: .opds, name: "Server", baseURL: URL(string: "http://gone.invalid/opds")!),
        ])
        for (key, kind, ext) in [("comic", MediaKind.comic, "cbz"), ("book", .epub, "epub")] {
            let volumeID = "server:vol:\(key)"
            let edition = Edition(
                id: "\(volumeID):default",
                key: "default",
                label: ext.uppercased(),
                pageCount: 2,
                isDefault: true,
                mediaKind: kind,
                volumeID: volumeID,
                remoteURL: URL(string: "http://gone.invalid/\(key).\(ext)")!
            )
            let volume = Volume(
                id: volumeID,
                sourceID: "server",
                seriesID: "server:standalone:\(key)",
                title: key,
                mediaKind: kind,
                editions: [edition]
            )
            try env.catalogStore.upsertCatalog(
                sourceID: "server",
                series: [Series(id: volume.seriesID, sourceID: "server", title: key, volumeCount: 1, unreadCount: 1, updatedAt: Date())],
                volumes: [volume],
                pruneMissing: false
            )
            env.reloadFromStore()
            try env.enqueueDownload(volume: volume, editions: [edition])
            let staged = picked.appendingPathComponent("\(key).tmp")
            if kind == .epub { try makeBook(at: staged) } else { try makeComic(at: staged) }
            transport.finish("server:\(volumeID):default", with: staged)
            await env.downloadManager.waitForPendingCommits()
        }
        for volumeID in [imported, "server:vol:comic"] {
            try env.progressStore.saveProgress(
                ReadingProgress(volumeID: volumeID, editionKey: "default", pageIndex: 1, totalPages: 2)
            )
        }
        // The caller moves the files and opens them with a second connection.
        await env.storedPathRewrite?.value
    }

    /// The files and database rows the released app left after importing a comic and a book and downloading one of each.
    private func makeReleasedLibrary(in container: AppContainer) throws {
        let comic = container.localLibrary.appendingPathComponent("local/e476786b-09cc-405a-97cd-29e7f11fb5fb", isDirectory: true)
        let book = container.localLibrary.appendingPathComponent("local/fb6b5a0b-5972-4ce2-96a5-7b3543060d8d", isDirectory: true)
        try makeComic(at: comic.appendingPathComponent("default.cbz"))
        try makeBook(at: book.appendingPathComponent("default.epub"))
        try write(Self.png, to: comic.appendingPathComponent("cover.img"))
        try write(Self.png, to: book.appendingPathComponent("cover.img"))
        for path in [Self.comicDownloadPath, Self.bookDownloadPath] {
            let archive = container.downloads.appendingPathComponent(path)
            if path.hasSuffix(".epub") { try makeBook(at: archive) } else { try makeComic(at: archive) }
            try write(Self.png, to: DownloadManager.thumbnailURL(forArchiveURL: archive))
        }
        try container.execute(Self.releasedDatabase)
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-relocation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func makeComic(at url: URL) throws {
        try makeArchive(at: url, entries: [("001.png", Self.png), ("002.png", Self.png)])
    }

    private func makeBook(at url: URL) throws {
        try makeArchive(at: url, entries: [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
            </container>
            """.utf8)),
            ("OEBPS/content.opf", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>光の庭園</dc:title><dc:language>ja</dc:language><dc:identifier id="uid">urn:x:1</dc:identifier>
              </metadata>
              <manifest>
                <item id="cover-img" href="Images/cover.png" media-type="image/png" properties="cover-image"/>
                <item id="ch1" href="Text/ch1.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine><itemref idref="ch1"/></spine>
            </package>
            """.utf8)),
            ("OEBPS/Text/ch1.xhtml", Data("<html><body><p>Chapter 1</p></body></html>".utf8)),
            ("OEBPS/Images/cover.png", Self.png),
        ])
    }

    private func makeArchive(at url: URL, entries: [(String, Data)]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in entries {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
    }

    /// A dump of the database the released app wrote (migrations v1 to v7), with its container path put in by hand.
    private static let releasedDatabase = """
        PRAGMA foreign_keys=OFF;
        BEGIN TRANSACTION;
        CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
        INSERT INTO grdb_migrations VALUES('v1_initial');
        INSERT INTO grdb_migrations VALUES('v2_edition_stream_metadata');
        INSERT INTO grdb_migrations VALUES('v3_regroup_breakpoints');
        INSERT INTO grdb_migrations VALUES('v4_reading_progress_book_locator');
        INSERT INTO grdb_migrations VALUES('v5_taiyaku_libraries_and_item_metadata');
        INSERT INTO grdb_migrations VALUES('v6_catalog_author');
        INSERT INTO grdb_migrations VALUES('v7_library_volume_author');
        CREATE TABLE "sources" ("id" TEXT PRIMARY KEY NOT NULL, "kind" TEXT NOT NULL, "name" TEXT NOT NULL, "baseURL" TEXT, "authRef" TEXT);
        INSERT INTO sources VALUES('local','local','Local Imports',NULL,NULL);
        INSERT INTO sources VALUES('server','opds','Server','http://gone.invalid/opds',NULL);
        CREATE TABLE "series" ("id" TEXT PRIMARY KEY NOT NULL, "sourceID" TEXT NOT NULL REFERENCES "sources"("id") ON DELETE CASCADE, "title" TEXT NOT NULL, "coverURL" TEXT, "volumeCount" INTEGER NOT NULL DEFAULT 0, "unreadCount" INTEGER NOT NULL DEFAULT 0, "updatedAt" DOUBLE NOT NULL, "itemKind" TEXT NOT NULL DEFAULT 'series', "editionCount" INTEGER NOT NULL DEFAULT 1, "standaloneVolumeID" TEXT, "author" TEXT);
        INSERT INTO series VALUES('local:series:comic one','local','Comic One','file:///var/mobile/Containers/Data/Application/5B0C6E1A-7F0E-4C1B-9D55-0A7D1E2F3B44/Library/Application%20Support/LocalLibrary/local/e476786b-09cc-405a-97cd-29e7f11fb5fb/cover.img',1,1,1797447643.2025771,'book',1,'local:vol:e476786b-09cc-405a-97cd-29e7f11fb5fb',NULL);
        INSERT INTO series VALUES('local:series:光の庭園','local','光の庭園','file:///var/mobile/Containers/Data/Application/5B0C6E1A-7F0E-4C1B-9D55-0A7D1E2F3B44/Library/Application%20Support/LocalLibrary/local/fb6b5a0b-5972-4ce2-96a5-7b3543060d8d/cover.img',1,1,1797447643.2051711,'book',1,'local:vol:fb6b5a0b-5972-4ce2-96a5-7b3543060d8d',NULL);
        INSERT INTO series VALUES('server:standalone:comic','server','comic',NULL,1,1,1797447643.2070341,'book',1,'server:vol:comic',NULL);
        INSERT INTO series VALUES('server:standalone:book','server','book',NULL,1,1,1797447643.2070379,'book',1,'server:vol:book',NULL);
        CREATE TABLE "volumes" ("id" TEXT PRIMARY KEY NOT NULL, "sourceID" TEXT NOT NULL REFERENCES "sources"("id") ON DELETE CASCADE, "seriesID" TEXT NOT NULL REFERENCES "series"("id") ON DELETE CASCADE, "title" TEXT NOT NULL, "volumeNumber" DOUBLE, "coverURL" TEXT, "mediaKind" TEXT NOT NULL, "author" TEXT);
        INSERT INTO volumes VALUES('local:vol:e476786b-09cc-405a-97cd-29e7f11fb5fb','local','local:series:comic one','Comic One',1.0,'file:///var/mobile/Containers/Data/Application/5B0C6E1A-7F0E-4C1B-9D55-0A7D1E2F3B44/Library/Application%20Support/LocalLibrary/local/e476786b-09cc-405a-97cd-29e7f11fb5fb/cover.img','comic',NULL);
        INSERT INTO volumes VALUES('local:vol:fb6b5a0b-5972-4ce2-96a5-7b3543060d8d','local','local:series:光の庭園','光の庭園',1.0,'file:///var/mobile/Containers/Data/Application/5B0C6E1A-7F0E-4C1B-9D55-0A7D1E2F3B44/Library/Application%20Support/LocalLibrary/local/fb6b5a0b-5972-4ce2-96a5-7b3543060d8d/cover.img','epub',NULL);
        INSERT INTO volumes VALUES('server:vol:comic','server','server:standalone:comic','comic',NULL,NULL,'comic',NULL);
        INSERT INTO volumes VALUES('server:vol:book','server','server:standalone:book','book',NULL,NULL,'epub',NULL);
        CREATE TABLE "editions" ("id" TEXT PRIMARY KEY NOT NULL, "volumeID" TEXT NOT NULL REFERENCES "volumes"("id") ON DELETE CASCADE, "editionKey" TEXT NOT NULL, "label" TEXT NOT NULL, "pageCount" INTEGER NOT NULL, "isDefault" BOOLEAN NOT NULL, "mediaKind" TEXT NOT NULL, "remoteURL" TEXT, "streamMetadata" BLOB);
        INSERT INTO editions VALUES('local:vol:e476786b-09cc-405a-97cd-29e7f11fb5fb:default','local:vol:e476786b-09cc-405a-97cd-29e7f11fb5fb','default','CBZ',2,1,'comic','file:///var/mobile/Containers/Data/Application/5B0C6E1A-7F0E-4C1B-9D55-0A7D1E2F3B44/Library/Application%20Support/LocalLibrary/local/e476786b-09cc-405a-97cd-29e7f11fb5fb/default.cbz',NULL);
        INSERT INTO editions VALUES('local:vol:fb6b5a0b-5972-4ce2-96a5-7b3543060d8d:default','local:vol:fb6b5a0b-5972-4ce2-96a5-7b3543060d8d','default','EPUB',0,1,'epub','file:///var/mobile/Containers/Data/Application/5B0C6E1A-7F0E-4C1B-9D55-0A7D1E2F3B44/Library/Application%20Support/LocalLibrary/local/fb6b5a0b-5972-4ce2-96a5-7b3543060d8d/default.epub',NULL);
        INSERT INTO editions VALUES('server:vol:comic:default','server:vol:comic','default','CBZ',2,1,'comic','http://gone.invalid/comic.cbz',NULL);
        INSERT INTO editions VALUES('server:vol:book:default','server:vol:book','default','EPUB',2,1,'epub','http://gone.invalid/book.epub',NULL);
        CREATE TABLE "reading_progress" ("volumeID" TEXT NOT NULL, "editionKey" TEXT NOT NULL, "pageIndex" INTEGER NOT NULL, "totalPages" INTEGER NOT NULL, "isCompleted" BOOLEAN NOT NULL DEFAULT 0, "updatedAt" DOUBLE NOT NULL, "needsSync" BOOLEAN NOT NULL DEFAULT 0, "bookLocator" BLOB, PRIMARY KEY ("volumeID", "editionKey"));
        INSERT INTO reading_progress VALUES('local:vol:e476786b-09cc-405a-97cd-29e7f11fb5fb','default',1,2,0,1797447643.2348809,0,NULL);
        INSERT INTO reading_progress VALUES('server:vol:comic','default',1,2,0,1797447643.237144,0,NULL);
        CREATE TABLE "downloads" ("sourceID" TEXT NOT NULL, "volumeID" TEXT NOT NULL, "editionKey" TEXT NOT NULL, "remoteURL" TEXT, "stateKind" TEXT NOT NULL, "bytesReceived" INTEGER NOT NULL DEFAULT 0, "totalBytes" INTEGER, "localPath" TEXT, "byteSize" INTEGER NOT NULL DEFAULT 0, "errorReason" TEXT, "updatedAt" DOUBLE NOT NULL, PRIMARY KEY ("sourceID", "volumeID", "editionKey"));
        INSERT INTO downloads VALUES('server','server:vol:comic','default','http://gone.invalid/comic.cbz','completed',340,340,'/var/mobile/Containers/Data/Application/5B0C6E1A-7F0E-4C1B-9D55-0A7D1E2F3B44/Library/Application Support/Downloads/server/server_vol_comic-4b375768/default.cbz',340,NULL,1797447643.2176261);
        INSERT INTO downloads VALUES('server','server:vol:book','default','http://gone.invalid/book.epub','completed',1485,1485,'/var/mobile/Containers/Data/Application/5B0C6E1A-7F0E-4C1B-9D55-0A7D1E2F3B44/Library/Application Support/Downloads/server/server_vol_book-26ff563f/default.epub',1485,NULL,1797447643.221226);
        CREATE TABLE "regroup_breakpoints" ("volumeID" TEXT NOT NULL, "editionKey" TEXT NOT NULL, "breakpointsJSON" TEXT NOT NULL, "updatedAt" DOUBLE NOT NULL, PRIMARY KEY ("volumeID", "editionKey"));
        CREATE TABLE "taiyaku_libraries" ("id" TEXT PRIMARY KEY NOT NULL, "sourceID" TEXT NOT NULL REFERENCES "sources"("id") ON DELETE CASCADE, "remoteID" INTEGER NOT NULL, "name" TEXT NOT NULL, "scanned" BOOLEAN NOT NULL DEFAULT 0, "sortOrder" INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE "taiyaku_library_series" ("libraryID" TEXT NOT NULL REFERENCES "taiyaku_libraries"("id") ON DELETE CASCADE, "seriesID" TEXT NOT NULL REFERENCES "series"("id") ON DELETE CASCADE, "sourceID" TEXT NOT NULL REFERENCES "sources"("id") ON DELETE CASCADE, "coverURL" TEXT, "volumeCount" INTEGER NOT NULL DEFAULT 0, "editionCount" INTEGER NOT NULL DEFAULT 1, "unreadCount" INTEGER NOT NULL DEFAULT 0, "sortOrder" INTEGER NOT NULL DEFAULT 0, "author" TEXT, PRIMARY KEY ("libraryID", "seriesID"));
        CREATE TABLE "taiyaku_library_volumes" ("libraryID" TEXT NOT NULL REFERENCES "taiyaku_libraries"("id") ON DELETE CASCADE, "volumeID" TEXT NOT NULL REFERENCES "volumes"("id") ON DELETE CASCADE, "sourceID" TEXT NOT NULL REFERENCES "sources"("id") ON DELETE CASCADE, "author" TEXT, "hasAuthorProjection" BOOLEAN NOT NULL DEFAULT 0, PRIMARY KEY ("libraryID", "volumeID"));
        CREATE INDEX "idx_series_sourceID" ON "series"("sourceID");
        CREATE INDEX "idx_series_updatedAt" ON "series"("updatedAt");
        CREATE INDEX "idx_volumes_seriesID" ON "volumes"("seriesID");
        CREATE INDEX "idx_volumes_sourceID" ON "volumes"("sourceID");
        CREATE INDEX "idx_volumes_mediaKind" ON "volumes"("mediaKind");
        CREATE UNIQUE INDEX "idx_editions_volume_key" ON "editions"("volumeID", "editionKey");
        CREATE INDEX "idx_reading_progress_updatedAt" ON "reading_progress"("updatedAt");
        CREATE INDEX "idx_reading_progress_needsSync" ON "reading_progress"("needsSync");
        CREATE INDEX "idx_downloads_source_volume_edition" ON "downloads"("sourceID", "volumeID", "editionKey");
        CREATE INDEX "idx_downloads_volume_edition" ON "downloads"("volumeID", "editionKey");
        CREATE UNIQUE INDEX "idx_taiyaku_libraries_source_remote" ON "taiyaku_libraries"("sourceID", "remoteID");
        CREATE INDEX "idx_taiyaku_libraries_sourceID" ON "taiyaku_libraries"("sourceID");
        CREATE INDEX "idx_taiyaku_library_series_seriesID" ON "taiyaku_library_series"("seriesID");
        CREATE INDEX "idx_taiyaku_library_series_sourceID" ON "taiyaku_library_series"("sourceID");
        CREATE INDEX "idx_taiyaku_library_volumes_volumeID" ON "taiyaku_library_volumes"("volumeID");
        CREATE INDEX "idx_taiyaku_library_volumes_sourceID" ON "taiyaku_library_volumes"("sourceID");
        COMMIT;
        """
}

private extension AppEnvironment {
    func progressFor(_ volumeID: String) -> ReadingProgress? {
        try? progressStore.fetchProgress(volumeID: volumeID, editionKey: "default")
    }
}
