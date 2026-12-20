import CryptoKit
import Foundation
import GRDB
import Testing
@testable import CoreModels
@testable import Storage

private final class MutableTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        self.current = start
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func advance(to date: Date) {
        lock.withLock { current = date }
    }
}

@Suite("BookCacheStoreTests")
struct BookCacheStoreTests {
    private func makeDirectories() throws -> (root: URL, pinned: URL, streamed: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-book-cache-tests-\(UUID().uuidString)", isDirectory: true)
        let pinned = root.appendingPathComponent("Pinned", isDirectory: true)
        let streamed = root.appendingPathComponent("Streamed", isDirectory: true)
        try FileManager.default.createDirectory(at: pinned, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: streamed, withIntermediateDirectories: true)
        return (root, pinned, streamed)
    }

    private func regularFiles(under directory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var files: [URL] = []
        for case let url as URL in enumerator {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                files.append(url)
            }
        }
        return files
    }

    private func volumeDirectory(root: URL, sourceID: String, volumeID: String) -> URL {
        let sourceDigest = SHA256.hash(data: Data("source:\(sourceID)".utf8))
        let sourceHex = sourceDigest.map { String(format: "%02x", $0) }.joined()
        let volumeDigest = SHA256.hash(data: Data("volume:\(volumeID)".utf8))
        let volumeHex = volumeDigest.map { String(format: "%02x", $0) }.joined()
        return root
            .appendingPathComponent(sourceHex, isDirectory: true)
            .appendingPathComponent(volumeHex, isDirectory: true)
    }

    @Test func testStreamedSaveLoadAndLRUEviction() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }

        let clock = MutableTestClock(Date(timeIntervalSince1970: 1_000))
        let db = try DatabaseManager.inMemory()
        let store = BookCacheStore(
            database: db,
            pinnedRootDirectory: dirs.pinned,
            streamedRootDirectory: dirs.streamed,
            now: clock.now
        )

        let book1 = Data(repeating: 0x41, count: 256)
        let image1 = Data(repeating: 0x11, count: 256)
        let book2 = Data(repeating: 0x42, count: 256)
        let image2 = Data(repeating: 0x22, count: 256)

        try store.saveBookJSON(book1, etag: "\"e1\"", volumeID: "vol-1", sourceID: "src-1", workSlug: "work-1", pinEditionKey: nil)
        try store.saveImage(image1, mimeType: "image/png", volumeID: "vol-1", sourceID: "src-1", editionKey: "en", imageIndex: 0, imageVersion: "v1", pinned: false)

        clock.advance(to: Date(timeIntervalSince1970: 2_000))
        try store.saveBookJSON(book2, etag: "\"e2\"", volumeID: "vol-2", sourceID: "src-1", workSlug: "work-2", pinEditionKey: nil)
        try store.saveImage(image2, mimeType: "image/jpeg", volumeID: "vol-2", sourceID: "src-1", editionKey: "en", imageIndex: 0, imageVersion: "v1", pinned: false)

        // Touch vol-1 so its lastAccessedAt is newer than vol-2 even though vol-2 was saved later.
        clock.advance(to: Date(timeIntervalSince1970: 3_000))
        let loaded1 = try store.loadBookJSON(volumeID: "vol-1")
        #expect(loaded1?.data == book1)
        #expect(loaded1?.record.etag == "\"e1\"")
        #expect(loaded1?.record.workSlug == "work-1")
        #expect(loaded1?.record.isPinned == false)
        #expect(loaded1?.record.lastAccessedAt == Date(timeIntervalSince1970: 3_000))
        let vol1Bytes = try #require(loaded1?.record.streamedBytes)
        #expect(vol1Bytes > Int64(book1.count + image1.count))

        // Enforce a limit that fits vol-1 alone -> vol-2 must be evicted.
        try store.enforceStreamedLimit(vol1Bytes)

        #expect(try store.loadBookJSON(volumeID: "vol-2") == nil)
        #expect(store.loadImage(volumeID: "vol-2", editionKey: "en", imageIndex: 0, expectedImageVersion: "v1") == nil)
        let rowCountForVol2 = try db.dbQueue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM taiyaku_book_cache WHERE volumeID = 'vol-2'")
        }
        #expect(rowCountForVol2 == 0)

        #expect(try store.loadBookJSON(volumeID: "vol-1")?.data == book1)
        let loadedImg1 = store.loadImage(volumeID: "vol-1", editionKey: "en", imageIndex: 0, expectedImageVersion: "v1")
        #expect(loadedImg1?.data == image1)
        #expect(loadedImg1?.mimeType == "image/png")
    }

    @Test func testClearStreamedCachePreservesPinnedBooks() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }

        let clock = MutableTestClock(Date(timeIntervalSince1970: 1_000))
        let db = try DatabaseManager.inMemory()
        let store = BookCacheStore(
            database: db,
            pinnedRootDirectory: dirs.pinned,
            streamedRootDirectory: dirs.streamed,
            now: clock.now
        )

        let pinnedJSON = Data(#"{"title":"Pinned"}"#.utf8)
        let pinnedImage = Data([0x89, 0x50, 0x4E, 0x47])
        let streamedJSON = Data(#"{"title":"Streamed"}"#.utf8)
        let streamedImage = Data([0xFF, 0xD8, 0xFF, 0xE0])

        try store.saveBookJSON(pinnedJSON, etag: "\"p1\"", volumeID: "vol-pinned", sourceID: "src-1", workSlug: "pinned", pinEditionKey: "en")
        try store.saveImage(pinnedImage, mimeType: "image/png", volumeID: "vol-pinned", sourceID: "src-1", editionKey: "en", imageIndex: 0, imageVersion: "v1", pinned: true)

        // Also place a streamed copy of the pinned volume and verify clearStreamedCache clears only the streamed copy.
        try store.saveBookJSON(Data(#"{"title":"StaleStreamed"}"#.utf8), etag: "\"ps\"", volumeID: "vol-pinned", sourceID: "src-1", workSlug: "pinned", pinEditionKey: nil)

        clock.advance(to: Date(timeIntervalSince1970: 2_000))
        try store.saveBookJSON(streamedJSON, etag: "\"s1\"", volumeID: "vol-streamed", sourceID: "src-1", workSlug: "streamed", pinEditionKey: nil)
        try store.saveImage(streamedImage, mimeType: "image/jpeg", volumeID: "vol-streamed", sourceID: "src-1", editionKey: "en", imageIndex: 0, imageVersion: "v1", pinned: false)

        // LRU enforcement at 0 bytes must also never touch the pinned book.
        try store.enforceStreamedLimit(0)
        #expect(try store.loadBookJSON(volumeID: "vol-pinned")?.data == pinnedJSON)
        #expect(store.loadImage(volumeID: "vol-pinned", editionKey: "en", imageIndex: 0, expectedImageVersion: "v1")?.data == pinnedImage)

        // Re-add a streamed entry and call clearStreamedCache().
        try store.saveBookJSON(streamedJSON, etag: "\"s2\"", volumeID: "vol-streamed", sourceID: "src-1", workSlug: "streamed", pinEditionKey: nil)
        try store.saveImage(streamedImage, mimeType: "image/jpeg", volumeID: "vol-streamed", sourceID: "src-1", editionKey: "en", imageIndex: 0, imageVersion: "v1", pinned: false)

        try store.clearStreamedCache()

        #expect(try store.loadBookJSON(volumeID: "vol-streamed") == nil)
        #expect(store.loadImage(volumeID: "vol-streamed", editionKey: "en", imageIndex: 0, expectedImageVersion: "v1") == nil)
        #expect(regularFiles(under: dirs.streamed).isEmpty)

        let pinnedLoaded = try store.loadBookJSON(volumeID: "vol-pinned")
        #expect(pinnedLoaded?.data == pinnedJSON)
        #expect(pinnedLoaded?.record.etag == "\"p1\"")
        #expect(pinnedLoaded?.record.isPinned == true)
        #expect(pinnedLoaded?.record.pinnedEditions == Set(["en"]))
        #expect(pinnedLoaded?.record.streamedBytes == 0)
        #expect(store.loadImage(volumeID: "vol-pinned", editionKey: "en", imageIndex: 0, expectedImageVersion: "v1")?.data == pinnedImage)

        let rows = try db.dbQueue.read { db in
            try String.fetchAll(db, sql: "SELECT volumeID FROM taiyaku_book_cache ORDER BY volumeID")
        }
        #expect(rows == ["vol-pinned"])
    }

    @Test func testUnpinEditionRetainsSharedBookUntilLastPinnedEditionRemoved() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }

        let db = try DatabaseManager.inMemory()
        let store = BookCacheStore(
            database: db,
            pinnedRootDirectory: dirs.pinned,
            streamedRootDirectory: dirs.streamed
        )

        let bookData = Data(#"{"slug":"shared","editions":["en","ja"]}"#.utf8)
        let enImage = Data("en-image".utf8)
        let jaImage = Data("ja-image".utf8)

        try store.saveBookJSON(bookData, etag: "\"v1\"", volumeID: "vol-shared", sourceID: "src-1", workSlug: "shared", pinEditionKey: "en")
        try store.saveImage(enImage, mimeType: "image/png", volumeID: "vol-shared", sourceID: "src-1", editionKey: "en", imageIndex: 0, imageVersion: "v1", pinned: true)
        try store.saveBookJSON(bookData, etag: "\"v1\"", volumeID: "vol-shared", sourceID: "src-1", workSlug: "shared", pinEditionKey: "ja")
        try store.saveImage(jaImage, mimeType: "image/png", volumeID: "vol-shared", sourceID: "src-1", editionKey: "ja", imageIndex: 0, imageVersion: "v1", pinned: true)

        try store.unpinEdition("en", volumeID: "vol-shared", sourceID: "src-1")

        #expect(store.loadImage(volumeID: "vol-shared", editionKey: "en", imageIndex: 0, expectedImageVersion: "v1") == nil)
        #expect(store.loadImage(volumeID: "vol-shared", editionKey: "ja", imageIndex: 0, expectedImageVersion: "v1")?.data == jaImage)
        let afterFirst = try store.loadBookJSON(volumeID: "vol-shared")
        #expect(afterFirst?.data == bookData)
        #expect(afterFirst?.record.isPinned == true)
        #expect(afterFirst?.record.pinnedEditions == Set(["ja"]))

        let volPinnedDir = volumeDirectory(root: dirs.pinned, sourceID: "src-1", volumeID: "vol-shared")
        #expect(FileManager.default.fileExists(atPath: volPinnedDir.path))

        try store.unpinEdition("ja", volumeID: "vol-shared", sourceID: "src-1")

        #expect(store.loadImage(volumeID: "vol-shared", editionKey: "ja", imageIndex: 0, expectedImageVersion: "v1") == nil)
        #expect(try store.loadBookJSON(volumeID: "vol-shared") == nil)
        #expect(!FileManager.default.fileExists(atPath: volPinnedDir.path))

        let row = try db.dbQueue.read { db in
            try Row.fetchOne(db, sql: "SELECT isPinned, pinnedEditionsJSON FROM taiyaku_book_cache WHERE volumeID = 'vol-shared'")
        }
        let persisted = try #require(row)
        #expect((persisted["isPinned"] as Int) == 0)
        #expect((persisted["pinnedEditionsJSON"] as String) == "[]")
    }

    @Test func testImageVersionMismatchInvalidatesCachedImage() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }

        let db = try DatabaseManager.inMemory()
        let store = BookCacheStore(
            database: db,
            pinnedRootDirectory: dirs.pinned,
            streamedRootDirectory: dirs.streamed
        )

        let v1Data = Data("image-v1".utf8)
        let v2Data = Data("image-v2".utf8)

        try store.saveImage(v1Data, mimeType: "image/webp", volumeID: "vol-1", sourceID: "src-1", editionKey: "en", imageIndex: 3, imageVersion: "v1", pinned: true)

        #expect(store.loadImage(volumeID: "vol-1", editionKey: "en", imageIndex: 3, expectedImageVersion: "v1")?.data == v1Data)
        #expect(store.loadImage(volumeID: "vol-1", editionKey: "en", imageIndex: 3, expectedImageVersion: "v1")?.mimeType == "image/webp")
        #expect(store.loadImage(volumeID: "vol-1", editionKey: "en", imageIndex: 3, expectedImageVersion: nil)?.data == v1Data)
        #expect(store.loadImage(volumeID: "vol-1", editionKey: "en", imageIndex: 3, expectedImageVersion: "v2") == nil)

        // When pinned holds stale v1 and streamed holds fresh v2, requesting v2 returns streamed v2.
        try store.saveImage(v2Data, mimeType: "image/png", volumeID: "vol-1", sourceID: "src-1", editionKey: "en", imageIndex: 3, imageVersion: "v2", pinned: false)
        let fallback = store.loadImage(volumeID: "vol-1", editionKey: "en", imageIndex: 3, expectedImageVersion: "v2")
        #expect(fallback?.data == v2Data)
        #expect(fallback?.mimeType == "image/png")
    }

    @Test func testRemoveAllForSourcePurgesBothTiersAndCatalogAndProgressClearRows() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }

        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let progress = ProgressStore(database: db)
        let downloads = DownloadStore(database: db)
        let bookCache = BookCacheStore(
            database: db,
            pinnedRootDirectory: dirs.pinned,
            streamedRootDirectory: dirs.streamed
        )

        let srcA = Source(id: "src_a", kind: .taiyaku, name: "A", baseURL: URL(string: "https://a.example")!)
        let srcXA = Source(id: "srcXa", kind: .taiyaku, name: "XA", baseURL: URL(string: "https://xa.example")!)
        try catalog.upsertSources([srcA, srcXA])

        let seriesA = Series(id: "src_a:series:1", sourceID: srcA.id, title: "Series A")
        let volA = Volume(id: "src_a:work:1", sourceID: srcA.id, seriesID: seriesA.id, title: "Vol A", remoteWorkID: 1)
        let seriesXA = Series(id: "srcXa:series:1", sourceID: srcXA.id, title: "Series XA")
        let volXA = Volume(id: "srcXa:work:1", sourceID: srcXA.id, seriesID: seriesXA.id, title: "Vol XA", remoteWorkID: 2)
        try catalog.upsertCatalog(sourceID: srcA.id, series: [seriesA], volumes: [volA])
        try catalog.upsertCatalog(sourceID: srcXA.id, series: [seriesXA], volumes: [volXA])

        try downloads.enqueue(sourceID: srcA.id, volumeID: "legacy-a", editionKey: "en", remoteURL: URL(string: "https://a.example/book.epub"))
        try downloads.enqueue(sourceID: srcXA.id, volumeID: "legacy-xa", editionKey: "en", remoteURL: URL(string: "https://xa.example/book.epub"))

        func seed(sourceID: String, pinnedVolume: String, streamedVolume: String) throws {
            try bookCache.saveBookJSON(Data("p-\(sourceID)".utf8), etag: "\"p\"", volumeID: pinnedVolume, sourceID: sourceID, workSlug: "p", pinEditionKey: "en")
            try bookCache.saveImage(Data("pi-\(sourceID)".utf8), mimeType: "image/png", volumeID: pinnedVolume, sourceID: sourceID, editionKey: "en", imageIndex: 0, imageVersion: "v1", pinned: true)
            try bookCache.saveBookJSON(Data("s-\(sourceID)".utf8), etag: "\"s\"", volumeID: streamedVolume, sourceID: sourceID, workSlug: "s", pinEditionKey: nil)
            try bookCache.saveImage(Data("si-\(sourceID)".utf8), mimeType: "image/png", volumeID: streamedVolume, sourceID: sourceID, editionKey: "en", imageIndex: 0, imageVersion: "v1", pinned: false)
        }

        // 1. removeAll(forSourceID:) purges both tiers' files and DB rows for src_a only.
        try seed(sourceID: srcA.id, pinnedVolume: volA.id, streamedVolume: "legacy-a")
        try seed(sourceID: srcXA.id, pinnedVolume: volXA.id, streamedVolume: "legacy-xa")

        try bookCache.removeAll(forSourceID: srcA.id)

        #expect(!FileManager.default.fileExists(atPath: volumeDirectory(root: dirs.pinned, sourceID: srcA.id, volumeID: volA.id).path))
        #expect(!FileManager.default.fileExists(atPath: volumeDirectory(root: dirs.streamed, sourceID: srcA.id, volumeID: "legacy-a").path))
        #expect(try bookCache.loadBookJSON(volumeID: volA.id) == nil)
        #expect(try bookCache.loadBookJSON(volumeID: "legacy-a") == nil)
        #expect(try bookCache.loadBookJSON(volumeID: volXA.id)?.data == Data("p-srcXa".utf8))
        #expect(try bookCache.loadBookJSON(volumeID: "legacy-xa")?.data == Data("s-srcXa".utf8))

        // 2. ProgressStore.clearCheckedSaveState deletes taiyaku_book_cache rows for src_a only.
        try seed(sourceID: srcA.id, pinnedVolume: volA.id, streamedVolume: "legacy-a")
        try progress.clearCheckedSaveState(forSourceID: srcA.id, resetPendingKnewToEmpty: true)

        let countsAfterClear = try db.dbQueue.read { db in
            (
                srcA: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM taiyaku_book_cache WHERE sourceID = ?", arguments: [srcA.id]),
                srcXA: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM taiyaku_book_cache WHERE sourceID = ?", arguments: [srcXA.id])
            )
        }
        #expect(countsAfterClear.srcA == 0)
        #expect(countsAfterClear.srcXA == 2)

        // 3. CatalogStore.deleteSource deletes taiyaku_book_cache rows for src_a only.
        try seed(sourceID: srcA.id, pinnedVolume: volA.id, streamedVolume: "legacy-a")
        try catalog.deleteSource(id: srcA.id)

        let countsAfterDelete = try db.dbQueue.read { db in
            (
                srcA: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM taiyaku_book_cache WHERE sourceID = ?", arguments: [srcA.id]),
                srcXA: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM taiyaku_book_cache WHERE sourceID = ?", arguments: [srcXA.id])
            )
        }
        #expect(countsAfterDelete.srcA == 0)
        #expect(countsAfterDelete.srcXA == 2)
    }

    @Test func testV16MigrationAppliesCleanlyToPreV16Database() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        let dbURL = dirs.root.appendingPathComponent("pre-v16.sqlite")

        do {
            let db = try DatabaseManager.onDisk(url: dbURL)
            try db.dbQueue.write { db in
                try db.execute(sql: "DROP TABLE IF EXISTS taiyaku_book_cache")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v16_taiyaku_book_cache'")
            }
        }

        let migrated = try DatabaseManager.onDisk(url: dbURL)
        let hasIndex = try migrated.dbQueue.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = 'idx_taiyaku_book_cache_sourceID'"
            )
        }
        #expect(hasIndex == 1)

        let store = BookCacheStore(
            database: migrated,
            pinnedRootDirectory: dirs.pinned,
            streamedRootDirectory: dirs.streamed
        )
        let payload = Data(#"{"migrated":true}"#.utf8)
        try store.saveBookJSON(payload, etag: "\"m1\"", volumeID: "vol-m", sourceID: "src-m", workSlug: "m", pinEditionKey: nil)
        #expect(try store.loadBookJSON(volumeID: "vol-m")?.data == payload)
    }

    @Test func testETagStaysSyncedAcrossStreamedOverPinnedAndUnpinFallback() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }

        let db = try DatabaseManager.inMemory()
        let store = BookCacheStore(
            database: db,
            pinnedRootDirectory: dirs.pinned,
            streamedRootDirectory: dirs.streamed
        )

        let pinnedBody = Data(#"{"tier":"pinned"}"#.utf8)
        let streamedBody = Data(#"{"tier":"streamed"}"#.utf8)

        try store.saveBookJSON(pinnedBody, etag: "\"p1\"", volumeID: "vol-both", sourceID: "src-1", workSlug: "both", pinEditionKey: "en")
        try store.saveBookJSON(streamedBody, etag: "\"s1\"", volumeID: "vol-both", sourceID: "src-1", workSlug: "both", pinEditionKey: nil)

        // While pinned book.json exists, DB row and loadBookJSON must keep the pinned ETag.
        let dbETagWhilePinned = try db.dbQueue.read { db in
            try String.fetchOne(db, sql: "SELECT etag FROM taiyaku_book_cache WHERE volumeID = 'vol-both'")
        }
        #expect(dbETagWhilePinned == "\"p1\"")
        let loadedWhilePinned = try store.loadBookJSON(volumeID: "vol-both")
        #expect(loadedWhilePinned?.data == pinnedBody)
        #expect(loadedWhilePinned?.record.etag == "\"p1\"")

        // Unpinning the last edition switches active body and ETag together to the streamed copy.
        try store.unpinEdition("en", volumeID: "vol-both", sourceID: "src-1")

        let rowAfterUnpin = try db.dbQueue.read { db in
            try Row.fetchOne(db, sql: "SELECT isPinned, etag FROM taiyaku_book_cache WHERE volumeID = 'vol-both'")
        }
        let persisted = try #require(rowAfterUnpin)
        #expect((persisted["isPinned"] as Int) == 0)
        #expect((persisted["etag"] as String?) == "\"s1\"")
        let loadedAfterUnpin = try store.loadBookJSON(volumeID: "vol-both")
        #expect(loadedAfterUnpin?.data == streamedBody)
        #expect(loadedAfterUnpin?.record.etag == "\"s1\"")

        // Unpinning a volume with no streamed copy clears the DB row's ETag.
        try store.saveBookJSON(pinnedBody, etag: "\"p2\"", volumeID: "vol-pinned-only", sourceID: "src-1", workSlug: "only", pinEditionKey: "ja")
        try store.unpinEdition("ja", volumeID: "vol-pinned-only", sourceID: "src-1")
        let clearedETag = try db.dbQueue.read { db in
            try Row.fetchOne(db, sql: "SELECT etag FROM taiyaku_book_cache WHERE volumeID = 'vol-pinned-only'")
        }
        #expect((try #require(clearedETag)["etag"] as String?) == nil)
    }

    @Test func testEnforceStreamedLimitIgnoresPinnedVolumeStreamedBytes() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }

        let clock = MutableTestClock(Date(timeIntervalSince1970: 1_000))
        let db = try DatabaseManager.inMemory()
        let store = BookCacheStore(
            database: db,
            pinnedRootDirectory: dirs.pinned,
            streamedRootDirectory: dirs.streamed,
            now: clock.now
        )

        let pinnedBody = Data(#"{"tier":"pinned"}"#.utf8)
        let largeStreamedOnPinned = Data(repeating: 0x50, count: 4_096)
        let oldStreamed = Data(repeating: 0x41, count: 256)
        let newStreamed = Data(repeating: 0x42, count: 256)

        try store.saveBookJSON(pinnedBody, etag: "\"p1\"", volumeID: "vol-pinned", sourceID: "src-1", workSlug: "pinned", pinEditionKey: "en")
        try store.saveBookJSON(largeStreamedOnPinned, etag: "\"ps\"", volumeID: "vol-pinned", sourceID: "src-1", workSlug: "pinned", pinEditionKey: nil)

        clock.advance(to: Date(timeIntervalSince1970: 2_000))
        try store.saveBookJSON(oldStreamed, etag: "\"old\"", volumeID: "vol-old", sourceID: "src-1", workSlug: "old", pinEditionKey: nil)

        clock.advance(to: Date(timeIntervalSince1970: 3_000))
        try store.saveBookJSON(newStreamed, etag: "\"new\"", volumeID: "vol-new", sourceID: "src-1", workSlug: "new", pinEditionKey: nil)
        let newBytes = try #require(try store.loadBookJSON(volumeID: "vol-new")?.record.streamedBytes)

        // Limit matches vol-new alone; vol-pinned's large streamed bytes must not cause vol-new to be evicted.
        try store.enforceStreamedLimit(newBytes)

        #expect(try store.loadBookJSON(volumeID: "vol-old") == nil)
        #expect(try store.loadBookJSON(volumeID: "vol-new")?.data == newStreamed)
        #expect(try store.loadBookJSON(volumeID: "vol-pinned")?.data == pinnedBody)
        #expect(try store.loadBookJSON(volumeID: "vol-pinned")?.record.etag == "\"p1\"")
    }
}
