import Foundation
import GRDB
import SQLite3
import Testing
@testable import CoreModels
@testable import Storage

@Suite("DirectionStoreTests")
struct DirectionStoreTests {
    @Test func directionPendingClearSurvivesRestart() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-dir-clear-restart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("directions.sqlite")

        let scope = DirectionScope.remote(
            sourceID: "tyk-1",
            serverURL: URL(string: "https://Taiyaku.Example:443/")!,
            userID: 7
        )
        let oldSnapshot = DirectionSnapshot(
            userID: 7,
            entries: [
                DirectionEntry(target: .global, direction: .rtl, revision: 1),
                DirectionEntry(target: .series(42), direction: .ltr, revision: 1),
            ]
        )

        let firstFrozen: DirectionWrite
        let firstBytes: Data

        do {
            let db = try DatabaseManager.onDisk(url: dbURL)
            let store = DirectionStore(database: db)

            try store.replaceClean(oldSnapshot, in: scope)
            #expect(try store.choices(in: scope) == [.global: .rtl, .series(42): .ltr])

            // Clear the LTR pin offline and freeze the exact wire write before upload attempt.
            try store.edit(.series(42), direction: nil, scope: scope)
            #expect(try store.choices(in: scope) == [.global: .rtl])

            firstFrozen = try #require(try store.freezeNext(in: scope))
            #expect(firstFrozen.target == .series(42))
            #expect(firstFrozen.direction == nil)
            #expect(firstFrozen.seed == false)
            #expect(firstFrozen.sequence == 1)

            firstBytes = try firstFrozen.encodedWireData()
            let storedBytes = try #require(try store.frozenPayload(in: scope))
            #expect(storedBytes == firstBytes)
        }

        // Reopen GRDB from disk (app relaunch) and apply an old snapshot containing the stale LTR pin.
        do {
            let reopened = try DatabaseManager.onDisk(url: dbURL)
            let store = DirectionStore(database: reopened)

            // Same remote scope with slightly different unnormalized URL casing resolves to the same scope.
            let equivalentScope = DirectionScope.remote(
                sourceID: "tyk-1",
                serverURL: "https://taiyaku.example",
                userID: 7
            )
            try store.replaceClean(oldSnapshot, in: equivalentScope)

            // Pending frozen clear must still overlay the old snapshot so the pin does not reappear.
            let choicesAfterOldSnapshot = try store.choices(in: equivalentScope)
            #expect(choicesAfterOldSnapshot[.series(42)] == nil)
            #expect(choicesAfterOldSnapshot[.global] == .rtl)

            // Retrying after restart must emit the exact same frozen write and identical wire bytes.
            let retryFrozen = try #require(try store.freezeNext(in: equivalentScope))
            #expect(retryFrozen == firstFrozen)
            let retryBytes = try retryFrozen.encodedWireData()
            #expect(retryBytes == firstBytes)
            #expect(try store.frozenPayload(in: equivalentScope) == firstBytes)
        }
    }

    @Test func directionAckIsExact() throws {
        let db = try DatabaseManager.inMemory()
        let store = DirectionStore(database: db)
        let scopeA = DirectionScope.remote(
            sourceID: "tyk-1",
            serverURL: "https://taiyaku.example",
            userID: 7
        )
        let scopeB = DirectionScope.remote(
            sourceID: "tyk-1",
            serverURL: "https://taiyaku.example",
            userID: 8
        )

        try store.replaceClean(
            DirectionSnapshot(
                userID: 7,
                entries: [
                    DirectionEntry(target: .series(42), direction: .ltr, revision: 1),
                ]
            ),
            in: scopeA
        )

        // 1. Queue and freeze a clear.
        try store.edit(.series(42), direction: nil, scope: scopeA)
        let clearWrite = try #require(try store.freezeNext(in: scopeA))
        #expect(clearWrite.direction == nil)
        #expect(clearWrite.sequence == 1)

        // 2. Before the clear returns, queue a newer RTL edit on the same target.
        try store.edit(.series(42), direction: .rtl, scope: scopeA)
        #expect(try store.choices(in: scopeA)[.series(42)] == .rtl)

        // Only one request may be frozen at a time; freezeNext keeps returning the clear.
        #expect(try store.freezeNext(in: scopeA) == clearWrite)

        // 3. Mismatched acknowledgements (wrong sequence, wrong writer, wrong payload, or different account scope)
        // must never clear the in-flight write.
        let wrongSeq = DirectionWrite(
            target: clearWrite.target,
            direction: clearWrite.direction,
            seed: clearWrite.seed,
            writer: clearWrite.writer,
            sequence: clearWrite.sequence + 1
        )
        let wrongWriter = DirectionWrite(
            target: clearWrite.target,
            direction: clearWrite.direction,
            seed: clearWrite.seed,
            writer: UUID().uuidString.lowercased(),
            sequence: clearWrite.sequence
        )
        let wrongDirection = DirectionWrite(
            target: clearWrite.target,
            direction: .rtl,
            seed: clearWrite.seed,
            writer: clearWrite.writer,
            sequence: clearWrite.sequence
        )
        try store.acknowledge(wrongSeq, in: scopeA)
        try store.acknowledge(wrongWriter, in: scopeA)
        try store.acknowledge(wrongDirection, in: scopeA)
        try store.acknowledge(clearWrite, in: scopeB)
        #expect(try store.frozenWrite(in: scopeA) == clearWrite)

        // 4. Exact acknowledgement of the clear leaves the newer RTL edit queued with a higher sequence.
        try store.acknowledge(clearWrite, in: scopeA)
        #expect(try store.choices(in: scopeA)[.series(42)] == .rtl)

        let rtlWrite = try #require(try store.freezeNext(in: scopeA))
        #expect(rtlWrite.target == .series(42))
        #expect(rtlWrite.direction == .rtl)
        #expect(rtlWrite.seed == false)
        #expect(rtlWrite.writer == clearWrite.writer)
        #expect(rtlWrite.sequence > clearWrite.sequence)

        // 5. Acknowledging the ordinary RTL write promotes it to clean until the next snapshot refresh.
        try store.acknowledge(rtlWrite, in: scopeA)
        #expect(try store.freezeNext(in: scopeA) == nil)
        #expect(try store.hasPendingWrites(in: scopeA) == false)
        #expect(try store.choices(in: scopeA)[.series(42)] == .rtl)

        // 6. Acknowledging an ordinary clear promotes the clear to clean (old pin does not resurrect before GET).
        try store.edit(.series(42), direction: nil, scope: scopeA)
        let secondClear = try #require(try store.freezeNext(in: scopeA))
        #expect(secondClear.sequence > rtlWrite.sequence)
        try store.acknowledge(secondClear, in: scopeA)
        #expect(try store.choices(in: scopeA)[.series(42)] == nil)

        // 7. Acknowledging a seed write does NOT promote it to clean (server may have ignored it).
        try store.edit(.global, direction: .ltr, scope: scopeB, seed: true)
        let seedWrite = try #require(try store.freezeNext(in: scopeB))
        #expect(seedWrite.seed == true)
        try store.acknowledge(seedWrite, in: scopeB)
        #expect(try store.choices(in: scopeB)[.global] == nil)

        // 8. Explicit edit overrides a pending seed; a later seed never downgrades a pending explicit edit.
        try store.edit(.library(3), direction: .ltr, scope: scopeB, seed: true)
        try store.edit(.library(3), direction: .rtl, scope: scopeB, seed: false)
        try store.edit(.library(3), direction: .ltr, scope: scopeB, seed: true)
        let coalesced = try #require(try store.freezeNext(in: scopeB))
        #expect(coalesced.direction == .rtl)
        #expect(coalesced.seed == false)

        // 9. Discarding a rejected frozen write (PUT 404) drops only that write without promoting to clean.
        try store.edit(.library(3), direction: .ltr, scope: scopeB, seed: false)
        try store.discardFrozen(coalesced, in: scopeB)
        #expect(try store.frozenWrite(in: scopeB) == nil)
        let afterDiscard = try #require(try store.freezeNext(in: scopeB))
        #expect(afterDiscard.direction == .ltr)
        #expect(afterDiscard.writer == coalesced.writer)
        #expect(afterDiscard.sequence > coalesced.sequence)

        // 10. Applying a snapshot for another user ID is rejected, and invalid null writes fail before queuing.
        #expect(throws: DirectionStoreError.snapshotUserMismatch(expectedUserID: 7, actualUserID: 8)) {
            try store.replaceClean(DirectionSnapshot(userID: 8, entries: []), in: scopeA)
        }
        #expect(throws: DirectionStoreError.invalidNullDirection(target: .global, seed: false)) {
            try store.edit(.global, direction: nil, scope: scopeA)
        }
        #expect(throws: DirectionStoreError.invalidNullDirection(target: .series(42), seed: true)) {
            try store.edit(.series(42), direction: nil, scope: scopeA, seed: true)
        }

        // A late seed for a target with a frozen in-flight edit must not overlay the frozen edit.
        try store.edit(.global, direction: .rtl, scope: scopeA, seed: false)
        let frozenGlobal = try #require(try store.freezeNext(in: scopeA))
        try store.edit(.global, direction: .ltr, scope: scopeA, seed: true)
        #expect(try store.choices(in: scopeA)[.global] == .rtl)
        try store.acknowledge(frozenGlobal, in: scopeA)
        #expect(try store.freezeNext(in: scopeA) == nil)

        // 11. Recreating a queue allocates a fresh writer UUID so sequence 1 never collides with an old counter.
        let originalWriter = clearWrite.writer
        try store.resetQueue(in: scopeA)
        try store.edit(.series(99), direction: .ltr, scope: scopeA)
        let afterReset = try #require(try store.freezeNext(in: scopeA))
        #expect(afterReset.writer != originalWriter)
        #expect(afterReset.sequence == 1)
    }

    @Test func directionLocalEditsNeverQueue() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-dir-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("local.sqlite")

        let localScope = DirectionScope.local(sourceID: "opds-1")
        let remoteScope = DirectionScope.remote(
            sourceID: "tyk-1",
            serverURL: "https://taiyaku.example",
            userID: 7
        )

        do {
            let db = try DatabaseManager.onDisk(url: dbURL)
            let store = DirectionStore(database: db)

            try store.edit(.localSource, direction: .ltr, scope: localScope)
            try store.edit(.localSeries("manga-1"), direction: .rtl, scope: localScope)
            try store.edit(.localTitle("solo-1"), direction: .ltr, scope: localScope)

            #expect(
                try store.choices(in: localScope) == [
                    .localSource: .ltr,
                    .localSeries("manga-1"): .rtl,
                    .localTitle("solo-1"): .ltr,
                ]
            )
            #expect(try store.freezeNext(in: localScope) == nil)
            #expect(try store.hasPendingWrites(in: localScope) == false)

            // Clearing a local choice deletes it cleanly without touching any outbox table.
            try store.edit(.localTitle("solo-1"), direction: nil, scope: localScope)
            #expect(
                try store.choices(in: localScope) == [
                    .localSource: .ltr,
                    .localSeries("manga-1"): .rtl,
                ]
            )

            // Local targets are strictly forbidden on remote scopes.
            #expect(throws: DirectionStoreError.localTargetInRemoteScope(.localSource)) {
                try store.edit(.localSource, direction: .ltr, scope: remoteScope)
            }
            #expect(throws: DirectionStoreError.localTargetInRemoteScope(.localSeries("manga-1"))) {
                try store.edit(.localSeries("manga-1"), direction: .rtl, scope: remoteScope)
            }
            #expect(throws: DirectionStoreError.localTargetInRemoteScope(.localTitle("solo-1"))) {
                try store.edit(.localTitle("solo-1"), direction: .rtl, scope: remoteScope)
            }

            let outboxCounts = try db.dbQueue.read { db -> (Int, Int, Int) in
                let writers = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM direction_writers") ?? 0
                let pending = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM direction_pending_edits") ?? 0
                let frozen = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM direction_frozen_writes") ?? 0
                return (writers, pending, frozen)
            }
            #expect(outboxCounts == (0, 0, 0))
        }

        // Local edits persist across relaunch with zero outbox state.
        do {
            let reopened = try DatabaseManager.onDisk(url: dbURL)
            let store = DirectionStore(database: reopened)
            #expect(
                try store.choices(in: localScope) == [
                    .localSource: .ltr,
                    .localSeries("manga-1"): .rtl,
                ]
            )
            #expect(try store.freezeNext(in: localScope) == nil)
        }
    }

    @Test func directionRegroupRetiresOldPin() async throws {
        let db = try DatabaseManager.inMemory()
        let store = DirectionStore(database: db)
        let catalog = CatalogStore(database: db)

        let sourceID = "opds-regroup"
        let scope = DirectionScope.local(sourceID: sourceID)
        let otherScope = DirectionScope.local(sourceID: "opds-other")
        try catalog.upsertSources([Source(id: sourceID, kind: .opds, name: "Catalog")])
        func crawl(soloIsIn seriesKey: String?) async throws {
            let solo = seriesKey.map { "series:\($0)" } ?? "standalone:pub-solo-a"
            let books = [("pub-solo-a", solo), ("pub-keep", "standalone:pub-keep")]
            try await catalog.addCrawled(
                series: books.map { id, key in
                    let isTitle = key.hasPrefix("standalone:")
                    return Series(
                        id: "\(sourceID):\(key)", sourceID: sourceID, title: id, volumeCount: 1,
                        itemKind: isTitle ? .book : .series, standaloneVolumeID: isTitle ? "\(sourceID):vol:\(id)" : nil
                    )
                },
                volumes: books.map { id, key in
                    Volume(id: "\(sourceID):vol:\(id)", sourceID: sourceID, seriesID: "\(sourceID):\(key)", title: id)
                },
                sourceID: sourceID,
                isComplete: true
            )
            try catalog.finishCompleteCrawl(sourceID: sourceID, goneVolumeIDs: [], openVolumeIDs: [])
        }
        try await crawl(soloIsIn: nil)

        // 1. Pin a standalone OPDS title before it acquires a series grouping.
        try store.edit(.localTitle("pub-solo-a"), direction: .ltr, scope: scope)
        try store.edit(.localTitle("pub-keep"), direction: .ltr, scope: scope)
        try store.edit(.localSeries("unrelated"), direction: .rtl, scope: scope)
        try store.edit(.localTitle("pub-solo-a"), direction: .ltr, scope: otherScope)

        let standaloneContext = DirectionContext(target: .localTitle("pub-solo-a"), libraries: [.localSource])
        #expect(standaloneContext.resolve(global: .rtl, choices: try store.choices(in: scope)).effective == .ltr)

        // 2. Authoritative OPDS refresh moves pub-solo-a into a grouped series while pub-keep stays standalone.
        try await crawl(soloIsIn: "saga")

        // Regrouped series uses the series rule (inherits global RTL); unrelated pins and other sources stay intact.
        let choicesAfterRegroup = try store.choices(in: scope)
        #expect(choicesAfterRegroup[.localTitle("pub-solo-a")] == nil)
        #expect(choicesAfterRegroup[.localTitle("pub-keep")] == .ltr)
        #expect(choicesAfterRegroup[.localSeries("unrelated")] == .rtl)
        #expect(try store.choices(in: otherScope)[.localTitle("pub-solo-a")] == .ltr)

        let groupedContext = DirectionContext(target: .localSeries("saga"), libraries: [.localSource])
        #expect(groupedContext.resolve(global: .rtl, choices: choicesAfterRegroup).override == nil)
        #expect(groupedContext.resolve(global: .rtl, choices: choicesAfterRegroup).effective == .rtl)

        // 3. Later ungrouping back to standalone must NOT resurrect the retired title pin.
        try await crawl(soloIsIn: nil)
        let resolvedAfterUngroup = standaloneContext.resolve(global: .rtl, choices: try store.choices(in: scope))
        #expect(resolvedAfterUngroup.override == nil)
        #expect(resolvedAfterUngroup.effective == .rtl)
    }

    @Test func directionV8MigrationPreservesExistingData() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v9-direction-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("v8.sqlite")

        let savedContext = DirectionContext(target: .series(12), libraries: [.library(3)])
        let contextHex = try JSONEncoder().encode(savedContext).map { String(format: "%02x", $0) }.joined()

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

            INSERT INTO downloads VALUES ('tyk-1', 'tyk-1:work:vol-1', 'default', 'https://taiyaku.example/api/works/vol-1/default/download', 'completed', 256, 256, '/tmp/vol1.cbz', 256, NULL, 1000, X'\(contextHex)');
            """
            #expect(sqlite3_exec(dbPtr, setupSQL, nil, nil, nil) == SQLITE_OK)
        }

        let db = try DatabaseManager.onDisk(url: dbURL)
        let downloadStore = DownloadStore(database: db)
        let persistedDownload = try #require(
            try downloadStore.fetchDownload(sourceID: "tyk-1", volumeID: "tyk-1:work:vol-1", editionKey: "default")
        )
        #expect(persistedDownload.directionContext == savedContext)

        let directionStore = DirectionStore(database: db)
        let scope = DirectionScope.remote(sourceID: "tyk-1", serverURL: "https://taiyaku.example", userID: 7)
        try directionStore.edit(.series(12), direction: .ltr, scope: scope)
        let frozen = try #require(try directionStore.freezeNext(in: scope))
        #expect(frozen.target == .series(12))
        #expect(frozen.direction == .ltr)

        // Removing all scopes for a source clears all direction tables for that source without touching downloads.
        try directionStore.removeScopes(forSourceID: "tyk-1")
        #expect(try directionStore.choices(in: scope).isEmpty)
        #expect(try directionStore.freezeNext(in: scope) == nil)
        #expect(
            try downloadStore.fetchDownload(sourceID: "tyk-1", volumeID: "tyk-1:work:vol-1", editionKey: "default")?.directionContext
                == savedContext
        )
    }

    @Test func directionSeedNeverOverridesCleanChoice() throws {
        let db = try DatabaseManager.inMemory()
        let store = DirectionStore(database: db)
        let scope = DirectionScope.remote(
            sourceID: "tyk-seed",
            serverURL: "https://taiyaku.example",
            userID: 7
        )

        // 1. Queue two seeds before any server snapshot arrives; freeze the first so both frozen
        // and pending seeds are present simultaneously.
        try store.edit(.global, direction: .ltr, scope: scope, seed: true)
        try store.edit(.series(42), direction: .ltr, scope: scope, seed: true)
        let frozenGlobalSeed = try #require(try store.freezeNext(in: scope))
        #expect(frozenGlobalSeed.target == .global)
        #expect(frozenGlobalSeed.seed == true)

        // Before clean server choices exist, both seeds are visible locally.
        #expect(try store.choices(in: scope) == [.global: .ltr, .series(42): .ltr])

        // 2. An authoritative snapshot arrives with an existing global choice (.rtl) and an
        // explicit visible clear on series(42) (direction: nil). Neither frozen nor pending
        // seeds may override the clean server state.
        let snapshot = DirectionSnapshot(
            userID: 7,
            entries: [
                DirectionEntry(target: .global, direction: .rtl, revision: 1),
                DirectionEntry(target: .series(42), direction: nil, revision: 2),
                DirectionEntry(target: .library(3), direction: nil, revision: 1),
            ]
        )
        try store.replaceClean(snapshot, in: scope)

        let choicesWithCleanAndSeeds = try store.choices(in: scope)
        #expect(choicesWithCleanAndSeeds[.global] == .rtl)
        #expect(choicesWithCleanAndSeeds[.series(42)] == nil)

        // Acknowledging the frozen seed leaves clean .rtl intact without flickering.
        try store.acknowledge(frozenGlobalSeed, in: scope)
        #expect(try store.choices(in: scope)[.global] == .rtl)

        // Drain the pending series(42) seed too; clean visible clear remains absent.
        let frozenSeriesSeed = try #require(try store.freezeNext(in: scope))
        #expect(frozenSeriesSeed.target == .series(42))
        try store.acknowledge(frozenSeriesSeed, in: scope)
        #expect(try store.hasPendingWrites(in: scope) == false)
        #expect(try store.choices(in: scope) == [.global: .rtl])

        // 3. Calling edit(..., seed: true) for targets that already have clean rows (value or
        // visible clear) must not enqueue new writes.
        try store.edit(.global, direction: .ltr, scope: scope, seed: true)
        try store.edit(.library(3), direction: .ltr, scope: scope, seed: true)
        #expect(try store.hasPendingWrites(in: scope) == false)
        #expect(try store.freezeNext(in: scope) == nil)
        #expect(try store.choices(in: scope) == [.global: .rtl])

        // 4. An explicit ordinary edit (seed: false) still overlays a clean visible clear.
        try store.edit(.series(42), direction: .ltr, scope: scope, seed: false)
        #expect(try store.choices(in: scope) == [.global: .rtl, .series(42): .ltr])
    }

    @Test func directionScopeEqualityAndHashingNormalizeServerURL() throws {
        let rawUpper = DirectionScope.remote(
            sourceID: "tyk-1",
            serverURL: "HTTPS://Taiyaku.Example:443/sub/",
            userID: 7
        )
        let canonical = DirectionScope.remote(
            sourceID: "tyk-1",
            serverURL: "https://taiyaku.example/sub",
            userID: 7
        )
        let fromURL = DirectionScope.remote(
            sourceID: "tyk-1",
            serverURL: URL(string: "https://TAIYAKU.example:443/sub///")!,
            userID: 7
        )

        #expect(rawUpper == canonical)
        #expect(canonical == fromURL)
        #expect(rawUpper == fromURL)

        let uniqueScopes: Set<DirectionScope> = [rawUpper, canonical, fromURL]
        #expect(uniqueScopes.count == 1)

        var cache: [DirectionScope: String] = [rawUpper: "bound"]
        #expect(cache[canonical] == "bound")
        #expect(cache[fromURL] == "bound")

        // Distinct userID, sourceID, non-default port, path, or local scope remain unequal.
        let differentUser = DirectionScope.remote(
            sourceID: "tyk-1",
            serverURL: "https://taiyaku.example/sub",
            userID: 8
        )
        let differentSource = DirectionScope.remote(
            sourceID: "tyk-2",
            serverURL: "https://taiyaku.example/sub",
            userID: 7
        )
        let differentPort = DirectionScope.remote(
            sourceID: "tyk-1",
            serverURL: "https://taiyaku.example:8443/sub",
            userID: 7
        )
        let differentPath = DirectionScope.remote(
            sourceID: "tyk-1",
            serverURL: "https://taiyaku.example/other",
            userID: 7
        )
        let localScope = DirectionScope.local(sourceID: "tyk-1")

        #expect(rawUpper != differentUser)
        #expect(rawUpper != differentSource)
        #expect(rawUpper != differentPort)
        #expect(rawUpper != differentPath)
        #expect(rawUpper != localScope)
        cache[differentUser] = "other"
        #expect(cache[canonical] == "bound")
        #expect(cache[differentUser] == "other")
    }

    @Test func localLibraryDirectionEncodingScopeRejectionAndOrphanProtection() throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let directionStore = DirectionStore(database: db)
        let downloadStore = DownloadStore(database: db)

        let source = Source(id: "opds-1", kind: .opds, name: "OPDS")
        let otherSource = Source(id: "opds-2", kind: .opds, name: "Other")
        try catalog.upsertSources([source, otherSource])

        let localScope = DirectionScope.local(sourceID: source.id)
        let otherLocalScope = DirectionScope.local(sourceID: otherSource.id)
        let remoteScope = DirectionScope.remote(
            sourceID: "tyk-1",
            serverURL: "https://taiyaku.example",
            userID: 7
        )

        let key = "0000000COMICS"
        let libTarget = DirectionTarget.localLibrary(key)

        try directionStore.edit(libTarget, direction: .rtl, scope: localScope)
        try directionStore.edit(.localLibrary("KEEP"), direction: .ltr, scope: localScope)
        try directionStore.edit(.localLibrary("DROP"), direction: .rtl, scope: localScope)
        try directionStore.edit(.localSource, direction: .ltr, scope: localScope)
        try directionStore.edit(.localSeries("ser-1"), direction: .rtl, scope: localScope)
        try directionStore.edit(.localTitle("title-1"), direction: .ltr, scope: localScope)
        try directionStore.edit(libTarget, direction: .ltr, scope: otherLocalScope)

        let choices = try directionStore.choices(in: localScope)
        #expect(choices[libTarget] == .rtl)

        let rawTargetKey = try db.dbQueue.read { db in
            try String.fetchOne(
                db,
                sql: """
                SELECT targetKey FROM direction_clean_choices
                WHERE sourceID = ? AND targetKey LIKE '%\(key)%'
                """,
                arguments: [source.id]
            )
        }
        #expect(rawTargetKey == #"["local_library","0000000COMICS"]"#)

        #expect(throws: DirectionStoreError.localTargetInRemoteScope(libTarget)) {
            try directionStore.edit(libTarget, direction: .rtl, scope: remoteScope)
        }
        #expect(throws: DirectionStoreError.localTargetInRemoteScope(libTarget)) {
            try directionStore.replaceClean(
                DirectionSnapshot(
                    userID: 7,
                    entries: [DirectionEntry(target: libTarget, direction: .rtl, revision: 1)]
                ),
                in: remoteScope
            )
        }

        // Orphaned download references both target and libraries; live volume download must not be included.
        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "opds-1:series:live", sourceID: source.id, title: "Live")],
            volumes: [Volume(id: "opds-1:vol:live", sourceID: source.id, seriesID: "opds-1:series:live", title: "V1")],
            editions: [Edition(id: "opds-1:vol:live:default", key: "default", label: "CBZ", pageCount: 10, isDefault: true, volumeID: "opds-1:vol:live")]
        )
        try downloadStore.enqueue(
            sourceID: source.id,
            volumeID: "opds-1:vol:orphan",
            editionKey: "default",
            directionContext: DirectionContext(
                target: .localSeries("orphan-series"),
                libraries: [.localLibrary("KEEP"), .localSource]
            )
        )
        try downloadStore.updateState(
            sourceID: source.id,
            volumeID: "opds-1:vol:orphan",
            editionKey: "default",
            state: .completed(localPath: "opds-1/orphan/default.cbz", byteSize: 100)
        )
        try downloadStore.enqueue(
            sourceID: source.id,
            volumeID: "opds-1:vol:live",
            editionKey: "default",
            directionContext: DirectionContext(
                target: .localSeries("live-series"),
                libraries: [.localLibrary("DROP")]
            )
        )
        try downloadStore.updateState(
            sourceID: source.id,
            volumeID: "opds-1:vol:live",
            editionKey: "default",
            state: .completed(localPath: "opds-1/live/default.cbz", byteSize: 100)
        )
        try downloadStore.enqueue(
            sourceID: source.id,
            volumeID: "opds-1:vol:remote-orphan",
            editionKey: "default",
            directionContext: DirectionContext(
                target: .localSeries("remote-series"),
                libraries: [.localLibrary("REMOTE")]
            )
        )
        try downloadStore.updateState(
            sourceID: source.id,
            volumeID: "opds-1:vol:remote-orphan",
            editionKey: "default",
            state: .remote
        )

        let protected = try db.dbQueue.read { db in
            try db.directionTargetsOfDownloadsWithoutVolume(sourceID: source.id)
        }
        #expect(protected == [.localSeries("orphan-series"), .localLibrary("KEEP"), .localSource])

        try db.dbQueue.write { db in
            try db.deleteDirection(ofOPDSLibrary: key, sourceID: source.id)
            try db.deleteAllOPDSLibraryDirections(sourceID: source.id, protectedTargets: protected)
        }

        let remaining = try directionStore.choices(in: localScope)
        #expect(remaining == [
            .localLibrary("KEEP"): .ltr,
            .localSource: .ltr,
            .localSeries("ser-1"): .rtl,
            .localTitle("title-1"): .ltr,
        ])
        #expect(try directionStore.choices(in: otherLocalScope) == [libTarget: .ltr])
    }
}
