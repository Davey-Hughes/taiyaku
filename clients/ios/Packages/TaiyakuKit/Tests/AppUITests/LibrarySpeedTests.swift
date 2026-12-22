import Foundation
import GRDB
import Observation
import os
import Testing
@testable import AppUI
import CoreModels
@testable import DownloadEngine
import Storage
import TaiyakuAPI

@Suite("Library speed and responsiveness", .serialized, .timeLimit(.minutes(2)))
struct LibrarySpeedTests {
    private static func makeTraceCounter(for db: DatabaseManager) throws -> (
        count: @Sendable () -> Int,
        mainThreadWriteSQLs: @Sendable () -> [String],
        mainThreadReadSQLs: @Sendable () -> [String],
        reset: @Sendable () -> Void
    ) {
        let state = OSAllocatedUnfairLock<(count: Int, mainWrites: [String], mainReads: [String])>(
            initialState: (0, [], [])
        )
        try db.dbQueue.write { conn in
            conn.trace(options: .statement) { event in
                if case .statement(let statement) = event {
                    let sql = statement.sql
                    let isMain = Thread.isMainThread
                    let upper = sql.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    let isCatalogWrite = upper.hasPrefix("INSERT INTO SERIES")
                        || upper.hasPrefix("INSERT INTO VOLUMES")
                        || upper.hasPrefix("INSERT INTO EDITIONS")
                        || upper.hasPrefix("INSERT INTO TAIYAKU_LIBRARIES")
                        || upper.hasPrefix("INSERT INTO TAIYAKU_LIBRARY_SERIES")
                        || upper.hasPrefix("INSERT INTO TAIYAKU_LIBRARY_VOLUMES")
                        || upper.hasPrefix("DELETE FROM SERIES")
                        || upper.hasPrefix("DELETE FROM VOLUMES")
                        || upper.hasPrefix("DELETE FROM EDITIONS")
                    let isSelect = upper.hasPrefix("SELECT")
                    state.withLock { box in
                        box.count += 1
                        if isMain && isCatalogWrite {
                            box.mainWrites.append(sql)
                        }
                        if isMain && isSelect {
                            box.mainReads.append(sql)
                        }
                    }
                }
            }
        }
        // Clear the COMMIT statement from the write block that installed the tracer.
        state.withLock { $0 = (0, [], []) }
        return (
            count: { state.withLock(\.count) },
            mainThreadWriteSQLs: { state.withLock(\.mainWrites) },
            mainThreadReadSQLs: { state.withLock(\.mainReads) },
            reset: { state.withLock { $0 = (0, [], []) } }
        )
    }

    @MainActor
    private static func makeEphemeralEnvironment(
        db: DatabaseManager,
        downloadManager: DownloadManager? = nil,
        session: URLSession? = nil
    ) async -> (env: AppEnvironment, suiteName: String) {
        let suiteName = "taiyaku.speed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let env = AppEnvironment(
            database: db,
            downloadManager: downloadManager,
            userDefaults: defaults,
            urlSession: session
        )
        await env.storedPathRewrite?.value
        return (env, suiteName)
    }

    private static func seedLibrary(
        in catalogStore: CatalogStore,
        source: Source,
        seriesCount: Int,
        volumesPerSeries: Int,
        bookCount: Int
    ) throws -> (series: [Series], volumes: [Volume], books: [Series]) {
        try catalogStore.upsertSources([source])
        var allSeries: [Series] = []
        var allVolumes: [Volume] = []
        var books: [Series] = []
        allSeries.reserveCapacity(seriesCount + bookCount)
        allVolumes.reserveCapacity(seriesCount * volumesPerSeries + bookCount)
        books.reserveCapacity(bookCount)

        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        for sIdx in 0..<seriesCount {
            let sid = "\(source.id):series:\(sIdx)"
            allSeries.append(Series(
                id: sid,
                sourceID: source.id,
                title: "Series \(sIdx)",
                volumeCount: volumesPerSeries,
                unreadCount: volumesPerSeries,
                updatedAt: baseDate.addingTimeInterval(Double(sIdx)),
                itemKind: .series,
                editionCount: 1
            ))
            for vIdx in 0..<volumesPerSeries {
                let vid = "\(source.id):work:s\(sIdx)-v\(vIdx)"
                allVolumes.append(Volume(
                    id: vid,
                    sourceID: source.id,
                    seriesID: sid,
                    title: "Series \(sIdx) Vol \(vIdx + 1)",
                    volumeNumber: Double(vIdx + 1),
                    mediaKind: .comic,
                    editions: [
                        Edition(
                            id: "\(vid):raw",
                            key: "raw",
                            label: "Raw",
                            pageCount: 120,
                            isDefault: true,
                            mediaKind: .comic,
                            volumeID: vid
                        ),
                    ]
                ))
            }
        }

        for bIdx in 0..<bookCount {
            let sid = "\(source.id):unfiled:b\(bIdx)"
            let vid = "\(source.id):work:b\(bIdx)"
            let book = Series(
                id: sid,
                sourceID: source.id,
                title: "Book \(bIdx)",
                volumeCount: 1,
                unreadCount: 1,
                updatedAt: baseDate.addingTimeInterval(Double(seriesCount + bIdx)),
                itemKind: .book,
                editionCount: 1,
                standaloneVolumeID: vid
            )
            allSeries.append(book)
            books.append(book)
            allVolumes.append(Volume(
                id: vid,
                sourceID: source.id,
                seriesID: sid,
                title: "Book \(bIdx)",
                mediaKind: .epub,
                editions: [
                    Edition(
                        id: "\(vid):epub",
                        key: "epub",
                        label: "EPUB",
                        pageCount: 10,
                        isDefault: true,
                        mediaKind: .epub,
                        volumeID: vid
                    ),
                ]
            ))
        }

        try catalogStore.upsertCatalog(
            sourceID: source.id,
            series: allSeries,
            volumes: allVolumes,
            pruneMissing: true
        )
        return (allSeries, allVolumes, books)
    }

    // MARK: - Pending progress sync lookup

    @Test("Pending progress sync uses the same fixed query count regardless of library size and matches unprefixed IDs")
    @MainActor
    func testPendingProgressSyncFixedQueryCountAndNonPrefixedID() async throws {
        func runSync(seriesCount: Int) async throws -> Int {
            let server = ProgressServerStub()
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [AppUITestURLProtocol.self]
            let session = URLSession(configuration: config)

            let db = try DatabaseManager.inMemory()
            let (env, suiteName) = await Self.makeEphemeralEnvironment(db: db, session: session)
            defer { defaultsCleanup(suiteName) }

            let source = Source(id: "tyk-sync", kind: .taiyaku, name: "Sync", baseURL: URL(string: "https://\(server.host)")!)
            let (seededSeries, seededVolumes, _) = try Self.seedLibrary(
                in: env.catalogStore,
                source: source,
                seriesCount: seriesCount,
                volumesPerSeries: 1,
                bookCount: 0
            )
            let unprefixedSeries = Series(id: "unprefixed-series", sourceID: source.id, title: "Plain", volumeCount: 1, unreadCount: 1)
            let unprefixedVol = Volume(
                id: "v-plain-1",
                sourceID: source.id,
                seriesID: unprefixedSeries.id,
                title: "Plain Vol 1",
                mediaKind: .comic,
                editions: [Edition(id: "v-plain-1:raw", key: "raw", label: "Raw", pageCount: 10, isDefault: true, mediaKind: .comic, volumeID: "v-plain-1")]
            )
            try env.catalogStore.upsertCatalog(
                sourceID: source.id,
                series: seededSeries + [unprefixedSeries],
                volumes: seededVolumes + [unprefixedVol],
                pruneMissing: false
            )
            env.reloadFromStore()

            try env.progressStore.saveProgress(
                ReadingProgress(volumeID: "\(source.id):work:s0-v0", editionKey: "raw", pageIndex: 2, totalPages: 10),
                needsSync: true
            )
            try env.progressStore.saveProgress(
                ReadingProgress(volumeID: "v-plain-1", editionKey: "raw", pageIndex: 3, totalPages: 10),
                needsSync: true
            )

            let trace = try Self.makeTraceCounter(for: db)
            await env.syncPendingProgress(for: source.id)
            let totalQueries = trace.count()

            #expect(Set(server.puts.map(\.slug)) == ["s0-v0", "v-plain-1"])
            #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
            return totalQueries
        }

        let smallLibraryQueries = try await runSync(seriesCount: 5)
        let largeLibraryQueries = try await runSync(seriesCount: 200)
        #expect(smallLibraryQueries == largeLibraryQueries)
    }

    // MARK: - Off-main catalog writes

    @Test("Taiyaku catalog and series detail refreshes write off the main actor")
    @MainActor
    func testTaiyakuRefreshesWriteOffMainActor() async throws {
        let host = "off-main-\(UUID().uuidString.lowercased()).local"
        let catalogJSON = Data("""
        {
          "series": [
            { "id": 10, "title": "Off Main Series", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": 1 }
          ],
          "unfiled": [
            {
              "id": 20, "slug": "off-main-book", "title": "Off Main Book",
              "aligned": false, "pages": 50, "opens": "raw", "unread": true,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 50, "missing": 0 }]
            }
          ]
        }
        """.utf8)
        let detailJSON = Data("""
        {
          "series": { "id": 10, "title": "Off Main Series", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": 1 },
          "works": [
            {
              "id": 101, "slug": "vol-1", "title": "Off Main Vol 1", "volume": 1,
              "aligned": false, "pages": 120, "opens": "raw", "unread": true,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 120, "missing": 0 }]
            }
          ]
        }
        """.utf8)
        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/library/status" {
                let json = #"{"libraries":[{"id":1,"name":"Main","scanned":true}],"restricted":false}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            if url.path == "/api/library/series" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, catalogJSON)
            }
            if url.path == "/api/library/series/10" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, detailJSON)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let (env, suiteName) = await Self.makeEphemeralEnvironment(db: db, session: session)
        defer { defaultsCleanup(suiteName) }

        let source = Source(id: "tyk-offmain", kind: .taiyaku, name: "OffMain", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])
        env.reloadFromStore()

        let trace = try Self.makeTraceCounter(for: db)
        try await env.refreshSource(source)
        #expect(env.series.count == 2)
        #expect(env.taiyakuLibraries.count == 1)
        #expect(trace.mainThreadWriteSQLs().isEmpty)

        trace.reset()
        let card = try #require(env.series.first { $0.id == "\(source.id):series:10" })
        await env.refreshSeriesDetail(series: card)
        let vols = try env.catalogStore.fetchVolumes(seriesID: card.id, includeEPUB: true)
        #expect(vols.map(\.id) == ["\(source.id):work:vol-1"])
        #expect(trace.mainThreadWriteSQLs().isEmpty)
    }

    @Test("Deleting or editing a source while an off-main catalog write is queued writes nothing")
    @MainActor
    func testCatalogWriteAbortsWhenSourceDeletedOrEditedWhileWriteQueued() async throws {
        // Case 1: source deleted while catalog write is waiting for dbQueue.
        do {
            let db = try DatabaseManager.inMemory()
            let (env, suiteName) = await Self.makeEphemeralEnvironment(db: db)
            defer { defaultsCleanup(suiteName) }

            let source = Source(id: "tyk-del-mid", kind: .taiyaku, name: "DelMid", baseURL: URL(string: "https://del.local")!)
            try env.catalogStore.upsertSources([source])
            env.reloadFromStore()

            let (writeStartedStream, writeStartedCont) = AsyncStream<Void>.makeStream()
            let releaseWrite = DispatchSemaphore(value: 0)
            let holder = Task.detached {
                try? db.dbQueue.write { _ in
                    writeStartedCont.yield()
                    _ = releaseWrite.wait(timeout: .now() + 5)
                }
            }
            var writeIter = writeStartedStream.makeAsyncIterator()
            _ = await writeIter.next()
            writeStartedCont.finish()

            let deletedFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
            let queuedWrite = Task {
                try await env.catalogStore.upsertTaiyakuCatalog(
                    sourceID: source.id,
                    series: [Series(id: "\(source.id):series:1", sourceID: source.id, title: "Should Not Write")],
                    volumes: [],
                    libraries: [],
                    seriesMemberships: [],
                    volumeMemberships: [],
                    shouldWrite: { !deletedFlag.withLock { $0 } }
                )
            }
            // Wait briefly so queuedWrite is waiting on dbQueue behind holder, then delete source.
            try await Task.sleep(for: .milliseconds(30))
            deletedFlag.withLock { $0 = true }
            releaseWrite.signal()
            await holder.value
            try env.deleteSource(source)

            await #expect(throws: CancellationError.self) {
                try await queuedWrite.value
            }
            #expect(try env.catalogStore.fetchSeries(sourceID: source.id, includeEPUBOnly: true).isEmpty)
        }

        // Case 2: source edited mid-write causes SQLite transaction rollback.
        do {
            let db = try DatabaseManager.inMemory()
            let (env, suiteName) = await Self.makeEphemeralEnvironment(db: db)
            defer { defaultsCleanup(suiteName) }

            let source = Source(id: "tyk-edit-mid", kind: .taiyaku, name: "EditMid", baseURL: URL(string: "https://old.local")!)
            try env.catalogStore.upsertSources([source])
            env.reloadFromStore()

            // Allow start check to pass, then reject at beforeCommit to simulate an edit racing mid-write.
            await #expect(throws: CancellationError.self) {
                try await env.catalogStore.upsertTaiyakuCatalog(
                    sourceID: source.id,
                    series: [Series(id: "\(source.id):series:99", sourceID: source.id, title: "Stale Series")],
                    volumes: [],
                    libraries: [TaiyakuLibrary(id: "\(source.id):library:1", sourceID: source.id, remoteID: 1, name: "Stale Lib", scanned: true, sortOrder: 0)],
                    seriesMemberships: [],
                    volumeMemberships: [],
                    shouldWrite: { true },
                    beforeCommit: { false }
                )
            }
            #expect(try env.catalogStore.fetchSeries(sourceID: source.id, includeEPUBOnly: true).isEmpty)
            #expect(try env.catalogStore.fetchTaiyakuLibraries(sourceID: source.id).isEmpty)
        }
    }

    @Test("Overlapping Taiyaku refreshes cannot interleave or let an older snapshot overwrite a newer one")
    @MainActor
    func testOverlappingTaiyakuRefreshesDoNotInterleaveOrOverwriteNewer() async throws {
        let host = "overlap-tyk-\(UUID().uuidString.lowercased()).local"
        let requestNumber = OSAllocatedUnfairLock<Int>(initialState: 0)
        let (firstStartedStream, firstStartedCont) = AsyncStream<Void>.makeStream()
        let allowFirstFinish = DispatchSemaphore(value: 0)

        let olderJSON = Data("""
        {
          "series": [{ "id": 1, "title": "Older Snapshot", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": 1 }],
          "unfiled": []
        }
        """.utf8)
        let newerJSON = Data("""
        {
          "series": [{ "id": 2, "title": "Newer Snapshot", "works": 1, "editions": 1, "aligned": 0, "added": 200, "unread": 1 }],
          "unfiled": []
        }
        """.utf8)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/library/status" {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            if url.path == "/api/library/series" {
                let n = requestNumber.withLock { value -> Int in
                    value += 1
                    return value
                }
                if n == 1 {
                    firstStartedCont.yield()
                    _ = allowFirstFinish.wait(timeout: .now() + 5)
                    return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, olderJSON)
                }
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, newerJSON)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer {
            allowFirstFinish.signal()
            firstStartedCont.finish()
            AppUITestURLProtocol.unregister(host: host)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let (env, suiteName) = await Self.makeEphemeralEnvironment(db: db, session: session)
        defer { defaultsCleanup(suiteName) }

        let source = Source(id: "tyk-overlap", kind: .taiyaku, name: "Overlap", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])
        env.reloadFromStore()

        var firstIter = firstStartedStream.makeAsyncIterator()
        let firstRefresh = Task { @MainActor in
            await env.refreshSourceReportingError(source)
        }
        _ = await firstIter.next()

        // Second refresh starts later and completes first.
        try await env.refreshSource(source)
        #expect(env.series.map(\.title) == ["Newer Snapshot"])

        // Now release the first refresh; its stale snapshot must not overwrite the newer one.
        allowFirstFinish.signal()
        await firstRefresh.value
        #expect(env.series.map(\.title) == ["Newer Snapshot"])
        #expect(env.lastErrorMessage == nil)
    }

    // MARK: - Pull to refresh

    @Test("Pull to refresh finishes and reports errors in one source, one library, and Series Detail")
    @MainActor
    func testPullToRefreshSurvivesCallerCancellationAndReportsErrors() async throws {
        let host = "pull-scope-\(UUID().uuidString.lowercased()).local"
        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let allowFinish = DispatchSemaphore(value: 0)
        let shouldFail = AppUITestBox(false)
        let catalogJSON = Data("""
        {
          "series": [
            { "id": 10, "title": "Refreshed Series", "works": 2, "editions": 2, "aligned": 0, "added": 100, "unread": 2 }
          ],
          "unfiled": []
        }
        """.utf8)
        let detailJSON = Data("""
        {
          "series": { "id": 10, "title": "Refreshed Series", "works": 2, "editions": 2, "aligned": 0, "added": 100, "unread": 2 },
          "works": [
            {
              "id": 101, "slug": "v1", "title": "Vol 1", "volume": 1,
              "aligned": false, "pages": 100, "opens": "raw", "unread": true,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 100, "missing": 0 }]
            },
            {
              "id": 102, "slug": "v2", "title": "Vol 2", "volume": 2,
              "aligned": false, "pages": 110, "opens": "raw", "unread": true,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 110, "missing": 0 }]
            }
          ]
        }
        """.utf8)
        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/library/status" {
                let json = #"{"libraries":[{"id":1,"name":"Manga","scanned":true}],"restricted":false}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            if url.path == "/api/library/series" {
                if url.query == nil {
                    startedCont.yield()
                    _ = allowFinish.wait(timeout: .now() + 5)
                }
                if shouldFail.get() {
                    return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data("down".utf8))
                }
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, catalogJSON)
            }
            if url.path == "/api/library/series/10" {
                startedCont.yield()
                _ = allowFinish.wait(timeout: .now() + 5)
                if shouldFail.get() {
                    return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data("detail down".utf8))
                }
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, detailJSON)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer {
            for _ in 0..<5 { allowFinish.signal() }
            startedCont.finish()
            AppUITestURLProtocol.unregister(host: host)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let (env, suiteName) = await Self.makeEphemeralEnvironment(db: db, session: session)
        defer { defaultsCleanup(suiteName) }

        let source = Source(id: "tyk-pull", kind: .taiyaku, name: "PullServer", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])
        env.reloadFromStore()

        // 1. Single source scope survives caller cancellation.
        var iter = startedStream.makeAsyncIterator()
        let pullSource = Task { @MainActor in
            await env.refresh(scope: .source(sourceID: source.id))
        }
        _ = await iter.next()
        pullSource.cancel()
        allowFinish.signal()
        await pullSource.value
        #expect(env.series.map(\.title) == ["Refreshed Series"])

        // 2. Single Taiyaku library scope survives caller cancellation and reports error on 500.
        let libID = TaiyakuClient.libraryID(sourceID: source.id, remoteID: 1)
        shouldFail.set(true)
        env.lastErrorMessage = nil
        let pullLib = Task { @MainActor in
            await env.refresh(scope: .taiyakuLibrary(sourceID: source.id, libraryID: libID))
        }
        _ = await iter.next()
        pullLib.cancel()
        allowFinish.signal()
        await pullLib.value
        #expect(env.lastErrorMessage?.contains("PullServer") == true)

        // 3. Series Detail pull-to-refresh survives caller cancellation and hydrates volumes.
        shouldFail.set(false)
        env.lastErrorMessage = nil
        let card = try #require(env.series.first)
        let pullDetail = Task { @MainActor in
            await env.refreshSeriesDetail(series: card, taiyakuLibraryID: libID, userInitiated: true)
        }
        _ = await iter.next()
        pullDetail.cancel()
        allowFinish.signal()
        await pullDetail.value
        let hydrated = try env.catalogStore.fetchVolumes(seriesID: card.id, taiyakuLibraryID: libID, includeEPUB: true)
        #expect(hydrated.map(\.id) == ["\(source.id):work:v1", "\(source.id):work:v2"])

        // 4. Series Detail pull-to-refresh reports error even when cached volumes already exist.
        shouldFail.set(true)
        env.lastErrorMessage = nil
        let pullDetailFail = Task { @MainActor in
            await env.refreshSeriesDetail(series: card, taiyakuLibraryID: libID, userInitiated: true)
        }
        _ = await iter.next()
        pullDetailFail.cancel()
        allowFinish.signal()
        await pullDetailFail.value
        #expect(env.lastErrorMessage?.contains("PullServer") == true)

        // 5. Non-user-initiated hydration stays quiet when cached volumes exist.
        env.lastErrorMessage = nil
        let autoHydrate = Task { @MainActor in
            await env.refreshSeriesDetail(series: card, taiyakuLibraryID: libID, userInitiated: false)
        }
        _ = await iter.next()
        allowFinish.signal()
        await autoHydrate.value
        #expect(env.lastErrorMessage == nil)
    }

    // MARK: - Standalone books and library return

    @Test("Standalone books batch load uses fixed queries off main actor and matches per-book lookup")
    @MainActor
    func testStandaloneBooksBatchLoadFixedQueriesAndParity() async throws {
        func runLoad(bookCount: Int) async throws -> Int {
            let db = try DatabaseManager.inMemory()
            let (env, suiteName) = await Self.makeEphemeralEnvironment(db: db)
            defer { defaultsCleanup(suiteName) }

            let source = Source(id: "tyk-books", kind: .taiyaku, name: "Books", baseURL: URL(string: "https://books.local")!)
            let (seededSeries, seededVolumes, books) = try Self.seedLibrary(
                in: env.catalogStore,
                source: source,
                seriesCount: 5,
                volumesPerSeries: 2,
                bookCount: bookCount
            )
            // Add a standalone book whose standaloneVolumeID is nil (must fall back to series's first volume).
            let fallbackSeries = Series(
                id: "\(source.id):unfiled:fallback",
                sourceID: source.id,
                title: "Fallback Book",
                volumeCount: 1,
                unreadCount: 1,
                itemKind: .book,
                editionCount: 1,
                standaloneVolumeID: nil
            )
            let fallbackVol = Volume(
                id: "\(source.id):work:fallback-v1",
                sourceID: source.id,
                seriesID: fallbackSeries.id,
                title: "Fallback Vol 1",
                volumeNumber: 1,
                mediaKind: .comic,
                editions: [Edition(id: "fb:raw", key: "raw", label: "Raw", pageCount: 20, isDefault: true, mediaKind: .comic, volumeID: "\(source.id):work:fallback-v1")]
            )
            try env.catalogStore.upsertCatalog(
                sourceID: source.id,
                series: seededSeries + [fallbackSeries],
                volumes: seededVolumes + [fallbackVol],
                pruneMissing: false
            )
            env.reloadFromStore()

            let trace = try Self.makeTraceCounter(for: db)
            await env.loadLibraryMetadataIfNeeded()
            let queries = trace.count()

            #expect(trace.mainThreadReadSQLs().isEmpty)
            #expect(env.cachedStandaloneVolumesBySeriesID.count == books.count + 1)
            #expect(env.cachedStandaloneVolumesBySeriesID[fallbackSeries.id]?.id == fallbackVol.id)
            if let firstBook = books.first {
                let direct = try env.catalogStore.fetchVolume(id: #require(firstBook.standaloneVolumeID), includeEPUB: true)
                #expect(env.cachedStandaloneVolumesBySeriesID[firstBook.id] == direct)
            }
            return queries
        }

        let smallQueries = try await runLoad(bookCount: 5)
        let largeQueries = try await runLoad(bookCount: 150)
        #expect(smallQueries == largeQueries)
        #expect(smallQueries <= 10)
    }

    @Test("A standalone book's cached volume follows a library refresh, reading on the device and a mark")
    @MainActor
    func testStandaloneBookCacheFollowsRefreshAndReading() async throws {
        let db = try DatabaseManager.inMemory()
        // No handler is registered for the server's host, so a mark stays on the device, as it does offline.
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let (env, suiteName) = await Self.makeEphemeralEnvironment(db: db, session: URLSession(configuration: config))
        defer { defaultsCleanup(suiteName) }

        let source = Source(id: "tyk-line", kind: .taiyaku, name: "Books", baseURL: URL(string: "https://line.local")!)
        try env.catalogStore.upsertSources([source])
        let volumeID = TaiyakuClient.volumeID(sourceID: source.id, slug: "book")
        let book = Series(
            id: "tyk-line:book",
            sourceID: source.id,
            title: "Book",
            volumeCount: 1,
            unreadCount: 1,
            itemKind: .book,
            standaloneVolumeID: volumeID
        )
        let edition = Edition(id: "raw", key: "raw", label: "Japanese Edition", pageCount: 48, isDefault: true, mediaKind: .comic, volumeID: volumeID)
        /// What a tile of the grid draws, once the library has loaded what the last change left to load.
        func lineFraction() async -> Double? {
            await env.loadLibraryMetadataIfNeeded()
            return env.cachedStandaloneVolumesBySeriesID[book.id].flatMap {
                VolumeProgressFormatter.lineFraction(for: $0, editions: $0.editions)
            }
        }
        func refresh(_ state: ServerReadState, _ place: ServerPlace?) throws {
            let volume = Volume(
                id: volumeID,
                sourceID: source.id,
                seriesID: book.id,
                title: "Book",
                mediaKind: .comic,
                editions: [edition],
                remoteWorkID: 1,
                serverReadState: state,
                serverPlace: place
            )
            try env.catalogStore.upsertCatalog(
                sourceID: source.id,
                series: [book],
                volumes: [volume],
                volumeServerReadStateUpdate: .replaceFromServer
            )
            env.reloadFromStore()
        }
        func read() {
            env.saveProgress(
                ReadingProgress(volumeID: volumeID, editionKey: "raw", pageIndex: 11, totalPages: 48),
                sourceID: source.id,
                seriesID: book.id
            )
            env.finishReaderSession(seriesID: book.id)
        }
        func mark(completed: Bool) throws {
            try env.markVolume(#require(env.cachedStandaloneVolumesBySeriesID[book.id]), completed: completed)
        }

        try refresh(.unread, nil)
        #expect(await lineFraction() == nil)
        try refresh(.inProgress, ServerPlace(page: 19, percent: 40))
        #expect(await lineFraction() == 0.4)

        // Marked while the place is the server's, which reading on the device would clear.
        try mark(completed: true)
        #expect(await lineFraction() == nil)

        read()
        #expect(await lineFraction() == 0.25)
        try mark(completed: false)
        #expect(await lineFraction() == nil)
        await env.waitForPendingProgressSyncs()
    }

    @Test("Returning to the library with unchanged dataVersion does zero database work")
    @MainActor
    func testReturningToLibraryWithNoDataChangeDoesZeroDatabaseWork() async throws {
        let db = try DatabaseManager.inMemory()
        let (env, suiteName) = await Self.makeEphemeralEnvironment(db: db)
        defer { defaultsCleanup(suiteName) }

        let source = Source(id: "tyk-ret", kind: .taiyaku, name: "Return", baseURL: URL(string: "https://ret.local")!)
        _ = try Self.seedLibrary(in: env.catalogStore, source: source, seriesCount: 20, volumesPerSeries: 1, bookCount: 20)
        env.reloadFromStore()

        // First visit loads metadata and warms scoped reads.
        await env.loadLibraryMetadataIfNeeded()
        _ = env.scopedSeries(for: .all)
        _ = env.scopedContinueReading(for: .all)
        _ = env.scopedSeries(for: .source(sourceID: source.id))
        _ = env.scopedContinueReading(for: .source(sourceID: source.id))

        let trace = try Self.makeTraceCounter(for: db)

        // Simulate coming back to LibraryView with no data change.
        await env.loadLibraryMetadataIfNeeded()
        let allSeries = env.scopedSeries(for: .all)
        let allContinue = env.scopedContinueReading(for: .all)
        let sourceSeries = env.scopedSeries(for: .source(sourceID: source.id))
        let sourceContinue = env.scopedContinueReading(for: .source(sourceID: source.id))

        #expect(allSeries.count == 40)
        #expect(allContinue.isEmpty)
        #expect(sourceSeries.count == 40)
        #expect(sourceContinue.isEmpty)
        #expect(trace.count() == 0)
    }

    // MARK: - Downloads metadata loading

    @Test("Labelling the Downloads tab uses a fixed number of queries regardless of library size")
    @MainActor
    func testDownloadsMetadataLoadFixedQueries() async throws {
        func runDownloadLabelLoad(seriesCount: Int) async throws -> Int {
            let db = try DatabaseManager.inMemory()
            let (env, suiteName) = await Self.makeEphemeralEnvironment(db: db)
            defer { defaultsCleanup(suiteName) }

            let source = Source(id: "tyk-dlm", kind: .taiyaku, name: "DLM", baseURL: URL(string: "https://dlm.local")!)
            let (_, volumes, _) = try Self.seedLibrary(
                in: env.catalogStore,
                source: source,
                seriesCount: seriesCount,
                volumesPerSeries: 2,
                bookCount: 0
            )
            env.reloadFromStore()

            let targetVolumeIDs = [volumes[0].id, volumes[1].id, "orphan-missing-volume"]
            let trace = try Self.makeTraceCounter(for: db)
            await env.loadDownloadMetadataIfNeeded(forVolumeIDs: targetVolumeIDs)
            let queries = trace.count()

            let firstRecord = DownloadRecord(
                sourceID: source.id,
                volumeID: volumes[0].id,
                editionKey: "raw",
                state: .completed(localPath: "/tmp/a.cbz", byteSize: 100)
            )
            let orphanRecord = DownloadRecord(
                sourceID: source.id,
                volumeID: "orphan-missing-volume",
                editionKey: "raw",
                state: .completed(localPath: "/tmp/b.cbz", byteSize: 100)
            )
            let firstMeta = DownloadsMetadataIndexBuilder.metadata(for: firstRecord, in: env.cachedDownloadMetadataByKey)
            #expect(firstMeta?.series?.title == "Series 0")
            #expect(firstMeta?.volume.title == "Series 0 Vol 1")
            #expect(firstMeta?.editionLabel == "Raw")
            #expect(DownloadsMetadataIndexBuilder.metadata(for: orphanRecord, in: env.cachedDownloadMetadataByKey) == nil)

            // Repeating with unchanged dataVersion and volumeIDs does zero queries.
            trace.reset()
            await env.loadDownloadMetadataIfNeeded(forVolumeIDs: targetVolumeIDs)
            #expect(trace.count() == 0)

            return queries
        }

        let smallQueries = try await runDownloadLabelLoad(seriesCount: 5)
        let largeQueries = try await runDownloadLabelLoad(seriesCount: 200)
        #expect(smallQueries == largeQueries)
        #expect(smallQueries <= 10)
    }

    // MARK: - Downloads progress isolation and grouping

    @Test("Download progress updates invalidate only that download's progress and never rebuild completed groups")
    @MainActor
    func testDownloadProgressIsolatesObservationAndCompletedGroupsCache() async throws {
        let db = try DatabaseManager.inMemory()
        let transport = MockSpeedDownloadTransport()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dl-iso-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dlStore = DownloadStore(database: db).resolvingFiles(in: AppFileDirectories(downloads: dir))
        for i in 0..<25 {
            let relPath = AppFileDirectories.downloadPath(
                sourceID: "s1",
                volumeID: "s1:work:done-\(i)",
                editionKey: "raw",
                fileExtension: "cbz"
            )
            let fileURL = dir.appendingPathComponent(relPath)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("zip".utf8).write(to: fileURL)
            try dlStore.enqueue(
                sourceID: "s1",
                volumeID: "s1:work:done-\(i)",
                editionKey: "raw",
                remoteURL: URL(string: "https://example.local/done-\(i).cbz")
            )
            try dlStore.updateState(
                sourceID: "s1",
                volumeID: "s1:work:done-\(i)",
                editionKey: "raw",
                state: .completed(localPath: fileURL.path, byteSize: Int64((i + 1) * 1000))
            )
        }

        let clock = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 5000))
        let manager = DownloadManager(
            downloadStore: dlStore,
            transport: transport,
            downloadsDirectory: dir,
            maxConcurrentDownloads: 2,
            progressPersistInterval: 60,
            progressPublishInterval: 0,
            now: { clock.withLock { $0 } }
        )

        let idA = try manager.enqueue(sourceID: "s1", volumeID: "s1:work:a", editionKey: "raw", remoteURL: URL(string: "https://example.local/a.cbz")!)
        let idB = try manager.enqueue(sourceID: "s1", volumeID: "s1:work:b", editionKey: "raw", remoteURL: URL(string: "https://example.local/b.cbz")!)

        let cache = DownloadedGroupsCache()
        let initialGroups = cache.groups(for: manager.completedDownloads, metadataByKey: [:], metadataVersion: 0)
        #expect(cache.rebuildCount == 1)
        #expect(initialGroups.first?.items.count == 25)

        let progressA = manager.liveProgress(for: idA)
        let progressB = manager.liveProgress(for: idB)
        let counts = OSAllocatedUnfairLock<(completed: Int, active: Int, thumb: Int, rowA: Int, rowB: Int)>(
            initialState: (0, 0, 0, 0, 0)
        )

        for tick in 1...10 {
            withObservationTracking {
                _ = manager.completedDownloads
            } onChange: {
                counts.withLock { $0.completed += 1 }
            }
            withObservationTracking {
                _ = manager.activeQueueRecords
            } onChange: {
                counts.withLock { $0.active += 1 }
            }
            withObservationTracking {
                _ = manager.thumbnailURL(sourceID: "s1", volumeID: "s1:work:done-0", editionKey: "raw")
            } onChange: {
                counts.withLock { $0.thumb += 1 }
            }
            withObservationTracking {
                _ = progressA.bytesReceived
            } onChange: {
                counts.withLock { $0.rowA += 1 }
            }
            withObservationTracking {
                _ = progressB.bytesReceived
            } onChange: {
                counts.withLock { $0.rowB += 1 }
            }

            clock.withLock { $0 = $0.addingTimeInterval(1) }
            transport.emitProgress(
                id: idA,
                attempt: transport.attempt(for: idA),
                bytesReceived: Int64(tick * 500),
                totalBytes: 10_000
            )
            _ = cache.groups(for: manager.completedDownloads, metadataByKey: [:], metadataVersion: 0)
        }

        let observed = counts.withLock { $0 }
        #expect(observed.completed == 0)
        #expect(observed.active == 0)
        #expect(observed.thumb == 0)
        #expect(observed.rowB == 0)
        #expect(observed.rowA == 10)
        #expect(progressA.bytesReceived == 5000)
        #expect(progressA.totalBytes == 10_000)
        #expect(cache.rebuildCount == 1)

        // Deleting one completed download changes the completed set and rebuilds groups once.
        try manager.deleteDownload(sourceID: "s1", volumeID: "s1:work:done-0", editionKey: "raw")
        let afterDelete = cache.groups(for: manager.completedDownloads, metadataByKey: [:], metadataVersion: 0)
        #expect(cache.rebuildCount == 2)
        #expect(afterDelete.first?.items.count == 24)
    }

    @Test("DownloadedSeriesGrouper and activeQueueRecords preserve display grouping and sort order")
    @MainActor
    func testDownloadsGroupingAndActiveQueueSortOrder() throws {
        let seriesB = Series(id: "s:b", sourceID: "s1", title: "Beta Series")
        let seriesA = Series(id: "s:a", sourceID: "s1", title: "Alpha Series")
        let volA10 = Volume(id: "v-a10", sourceID: "s1", seriesID: seriesA.id, title: "Alpha Vol 10", volumeNumber: 10, mediaKind: .comic)
        let volA2 = Volume(id: "v-a2", sourceID: "s1", seriesID: seriesA.id, title: "Alpha Vol 2", volumeNumber: 2, mediaKind: .comic)
        let volB1 = Volume(id: "v-b1", sourceID: "s1", seriesID: seriesB.id, title: "Beta Vol 1", volumeNumber: 1, mediaKind: .comic)

        let metadata = DownloadsMetadataIndexBuilder.build(from: [
            volA10.id: CatalogStore.DownloadVolumeMetadata(series: seriesA, volume: volA10),
            volA2.id: CatalogStore.DownloadVolumeMetadata(series: seriesA, volume: volA2),
            volB1.id: CatalogStore.DownloadVolumeMetadata(series: seriesB, volume: volB1),
        ])

        let recA10 = DownloadRecord(sourceID: "s1", volumeID: volA10.id, editionKey: "raw", state: .completed(localPath: "/a10.cbz", byteSize: 300))
        let recA2 = DownloadRecord(sourceID: "s1", volumeID: volA2.id, editionKey: "raw", state: .completed(localPath: "/a2.cbz", byteSize: 200))
        let recB1 = DownloadRecord(sourceID: "s1", volumeID: volB1.id, editionKey: "raw", state: .completed(localPath: "/b1.cbz", byteSize: 500))
        let recOrphan = DownloadRecord(sourceID: "s1", volumeID: "v-orphan", editionKey: "raw", state: .completed(localPath: "/o.cbz", byteSize: 100))

        let completed: [String: DownloadRecord] = Dictionary(
            uniqueKeysWithValues: [recA10, recA2, recB1, recOrphan].map { ($0.id, $0) }
        )
        let groups = DownloadedSeriesGrouper.group(completedDownloads: completed, metadataByKey: metadata)
        #expect(groups.map(\.seriesTitle) == ["Alpha Series", "Beta Series", "Other Downloads"])
        #expect(groups[0].totalBytes == 500)
        #expect(groups[0].items.map(\.record.volumeID) == [volA2.id, volA10.id])
        #expect(groups[1].totalBytes == 500)
        #expect(groups[2].totalBytes == 100)
        #expect(groups[2].items.map(\.record.volumeID) == ["v-orphan"])

        // Active queue sort order: downloading by ID, then queued, paused, failed by updatedAt desc.
        let db = try DatabaseManager.inMemory()
        let dlStore = DownloadStore(database: db)
        let transport = MockSpeedDownloadTransport()
        let clock = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1000))
        let manager = DownloadManager(
            downloadStore: dlStore,
            transport: transport,
            maxConcurrentDownloads: 2,
            progressPersistInterval: 60,
            progressPublishInterval: 0,
            now: { clock.withLock { $0 } }
        )
        let dlZ = try manager.enqueue(sourceID: "s1", volumeID: "z", editionKey: "raw", remoteURL: URL(string: "https://example.local/z.cbz")!)
        clock.withLock { $0 = $0.addingTimeInterval(10) }
        let dlA = try manager.enqueue(sourceID: "s1", volumeID: "a", editionKey: "raw", remoteURL: URL(string: "https://example.local/a.cbz")!)
        clock.withLock { $0 = $0.addingTimeInterval(10) }
        let queuedEarly = try manager.enqueue(sourceID: "s1", volumeID: "q1", editionKey: "raw", remoteURL: URL(string: "https://example.local/q1.cbz")!)
        clock.withLock { $0 = $0.addingTimeInterval(10) }
        let queuedLate = try manager.enqueue(sourceID: "s1", volumeID: "q2", editionKey: "raw", remoteURL: URL(string: "https://example.local/q2.cbz")!)
        clock.withLock { $0 = $0.addingTimeInterval(10) }
        try manager.pause(id: queuedEarly)

        #expect(manager.activeQueueRecords.map(\.id) == [dlA, dlZ, queuedLate, queuedEarly])
    }

    @Test("makeEphemeralEnvironment drains background storedPathRewrite before SQL trace counting")
    @MainActor
    func testMakeEphemeralEnvironmentDrainsStoredPathRewrite() async throws {
        var extraQueriesAfterInit = 0
        for _ in 0..<10 {
            let db = try DatabaseManager.inMemory()
            let (env, suiteName) = await Self.makeEphemeralEnvironment(db: db)
            defer { defaultsCleanup(suiteName) }
            let trace = try Self.makeTraceCounter(for: db)
            await env.storedPathRewrite?.value
            extraQueriesAfterInit += trace.count()
        }
        #expect(extraQueriesAfterInit == 0)
    }

    @Test("Cancelled or superseded download metadata load does not overwrite newer metadata at same dataVersion")
    @MainActor
    func testCancelledOrSupersededDownloadMetadataLoadDoesNotOverwrite() async throws {
        let db = try DatabaseManager.inMemory()
        let (env, suiteName) = await Self.makeEphemeralEnvironment(db: db)
        defer { defaultsCleanup(suiteName) }
        await env.storedPathRewrite?.value

        let source = Source(id: "tyk-dl-race", kind: .taiyaku, name: "DLRace", baseURL: URL(string: "https://dlrace.local")!)
        let (_, volumes, _) = try Self.seedLibrary(
            in: env.catalogStore,
            source: source,
            seriesCount: 2,
            volumesPerSeries: 1,
            bookCount: 0
        )
        env.reloadFromStore()
        let volA = volumes[0]

        // Hold the DatabaseQueue serial queue so task1 suspends inside fetchVolumesWithSeriesAsync.
        let enteredDB = AsyncStream<Void>.makeStream()
        let releaseDB = DispatchSemaphore(value: 0)
        let blockerDone = AsyncStream<Void>.makeStream()
        DispatchQueue.global(qos: .userInitiated).async {
            try? db.dbQueue.read { _ in
                enteredDB.continuation.yield()
                enteredDB.continuation.finish()
                _ = releaseDB.wait(timeout: .now() + 5)
            }
            blockerDone.continuation.yield()
            blockerDone.continuation.finish()
        }
        for await _ in enteredDB.stream { break }

        let task1 = Task { @MainActor in
            await env.loadDownloadMetadataIfNeeded(forVolumeIDs: [volA.id])
        }
        try await Task.sleep(for: .milliseconds(30))

        // Supersede task1 with an empty selection at the exact same dataVersion before task1's DB read runs.
        await env.loadDownloadMetadataIfNeeded(forVolumeIDs: [])
        #expect(env.cachedDownloadMetadataByKey.isEmpty)

        releaseDB.signal()
        for await _ in blockerDone.stream { break }
        await task1.value

        #expect(env.cachedDownloadMetadataByKey.isEmpty, "Superseded metadata load must not overwrite newer state")

        // Also test a load cancelled right after its DB read completes and before resuming on @MainActor.
        let enteredDB2 = AsyncStream<Void>.makeStream()
        let releaseDB2 = DispatchSemaphore(value: 0)
        let readCompleted = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            try? db.dbQueue.read { _ in
                enteredDB2.continuation.yield()
                enteredDB2.continuation.finish()
                _ = releaseDB2.wait(timeout: .now() + 5)
            }
        }
        for await _ in enteredDB2.stream { break }

        let task2 = Task { @MainActor in
            await env.loadDownloadMetadataIfNeeded(forVolumeIDs: [volA.id])
        }
        try await Task.sleep(for: .milliseconds(30))
        // Queue a trailing read behind task2's read on the serial DatabaseQueue, then block @MainActor
        // until task2's read has completed so task2 is cancelled with a non-nil fetched result pending resumption.
        releaseDB2.signal()
        DispatchQueue.global(qos: .userInitiated).async {
            try? db.dbQueue.read { _ in }
            readCompleted.signal()
        }
        Self.waitSynchronously(readCompleted, timeout: .now() + 5)
        task2.cancel()
        await task2.value

        #expect(env.cachedDownloadMetadataByKey.isEmpty, "Cancelled metadata load must not write after DB read completes")
    }

    private static func waitSynchronously(_ semaphore: DispatchSemaphore, timeout: DispatchTime) {
        _ = semaphore.wait(timeout: timeout)
    }

    private func defaultsCleanup(_ suiteName: String) {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }
}

private final class MockSpeedDownloadTransport: DownloadTransport, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<(
        handler: (@Sendable (DownloadTransportEvent) -> Void)?,
        attempts: [String: UInt64]
    )>(initialState: (nil, [:]))

    func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?) {
        lock.withLock { $0.handler = handler }
    }

    func setBackgroundCommitWaiter(_ waiter: (@Sendable () async -> Void)?) {}

    func startDownload(_ request: DownloadRequest) {
        lock.withLock { $0.attempts[request.id] = request.attempt }
    }

    func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) {
        completion(nil)
    }

    func cancelDownload(id: String) {}

    func reconnectActiveDownloads(completion: @escaping @Sendable ([String]) -> Void) {
        completion([])
    }

    func attempt(for id: String) -> UInt64 {
        lock.withLock { $0.attempts[id] ?? 0 }
    }

    func emitProgress(id: String, attempt: UInt64, bytesReceived: Int64, totalBytes: Int64?) {
        let handler = lock.withLock(\.handler)
        handler?(.progress(id: id, attempt: attempt, bytesReceived: bytesReceived, totalBytes: totalBytes))
    }
}
