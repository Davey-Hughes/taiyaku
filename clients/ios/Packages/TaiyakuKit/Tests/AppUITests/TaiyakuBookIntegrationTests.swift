import CryptoKit
import Foundation
import GRDB
import Testing
import ZIPFoundation
@testable import AppUI
import CoreModels
@testable import DownloadEngine
@testable import ReaderEngine
import Storage
import TaiyakuAPI

@Suite("Taiyaku /book-first integration, offline pinning, fallback, and progress sync", .serialized)
@MainActor
struct TaiyakuBookIntegrationTests {
    private final class StubEPUBTransport: DownloadTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable (DownloadTransportEvent) -> Void)?
        private let epubData: Data

        init(epubData: Data) {
            self.epubData = epubData
        }

        func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?) {
            lock.withLock { self.handler = handler }
        }

        func startDownload(_ request: DownloadRequest) {
            let data = epubData
            let currentHandler = lock.withLock { handler }
            Task.detached(priority: .userInitiated) {
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("taiyaku-stub-dl-\(UUID().uuidString).epub")
                do {
                    try data.write(to: tempURL, options: .atomic)
                    currentHandler?(.finished(
                        id: request.id,
                        attempt: request.attempt,
                        temporaryFileURL: tempURL,
                        statusCode: 200,
                        mimeType: "application/epub+zip"
                    ))
                } catch {
                    currentHandler?(.failed(
                        id: request.id,
                        attempt: request.attempt,
                        reason: error.localizedDescription,
                        resumeData: nil
                    ))
                }
            }
        }

        func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) {
            completion(nil)
        }

        func cancelDownload(id: String) {}
    }

    private struct Harness {
        let root: URL
        let downloadsDir: URL
        let cacheDir: URL
        let epubCacheDir: URL
        let localDir: URL
        let database: DatabaseManager
        let environment: AppEnvironment
        let transport: StubEPUBTransport
        let userDefaults: UserDefaults
        let suiteName: String

        func cleanup() {
            userDefaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static func makeHarness(
        epubData: Data? = nil,
        epubCacheLimitBytes: Int64 = AppEnvironment.defaultEPUBCacheLimitBytes
    ) throws -> Harness {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-book-int-\(UUID().uuidString)", isDirectory: true)
        let downloadsDir = root.appendingPathComponent("Downloads", isDirectory: true)
        let cacheDir = root.appendingPathComponent("Caches", isDirectory: true)
        let epubCacheDir = cacheDir.appendingPathComponent("EPUBCache", isDirectory: true)
        let localDir = root.appendingPathComponent("LocalLibrary", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: epubCacheDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: localDir, withIntermediateDirectories: true)

        let database = try DatabaseManager.inMemory()
        let files = AppFileDirectories(downloads: downloadsDir, localLibrary: localDir)
        let dlStore = DownloadStore(database: database, files: files)
        let sampleEPUB = try epubData ?? makeEPUBData(title: "Sample Book")
        let transport = StubEPUBTransport(epubData: sampleEPUB)
        let downloadManager = DownloadManager(
            downloadStore: dlStore,
            transport: transport,
            downloadsDirectory: downloadsDir
        )

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let suiteName = "dev.taiyaku.tests.bookint.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let environment = AppEnvironment(
            database: database,
            downloadManager: downloadManager,
            credentials: InMemoryCredentialProvider(),
            coverCache: CoverImageCache(),
            localStorageDirectory: localDir,
            epubCacheDirectory: epubCacheDir,
            epubCacheLimitBytes: epubCacheLimitBytes,
            userDefaults: defaults,
            urlSession: session,
            progressSyncDebounceInterval: .zero
        )
        return Harness(
            root: root,
            downloadsDir: downloadsDir,
            cacheDir: cacheDir,
            epubCacheDir: epubCacheDir,
            localDir: localDir,
            database: database,
            environment: environment,
            transport: transport,
            userDefaults: defaults,
            suiteName: suiteName
        )
    }

    private static func makeEPUBData(title: String) throws -> Data {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-epub-gen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("book.epub")
        let archive = try Archive(url: url, accessMode: .create)
        let entries: [(String, Data)] = [
            ("META-INF/container.xml", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """.utf8)),
            ("OEBPS/content.opf", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>\(title)</dc:title>
                <dc:identifier id="uid">urn:uuid:\(UUID().uuidString)</dc:identifier>
              </metadata>
              <manifest>
                <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine><itemref idref="ch1"/></spine>
            </package>
            """.utf8)),
            ("OEBPS/ch1.xhtml", Data("<html><body><p>\(title)</p></body></html>".utf8)),
        ]
        for (path, data) in entries {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                compressionMethod: .none,
                provider: { position, size in
                    let start = Int(position)
                    return data.subdata(in: start..<(start + size))
                }
            )
        }
        return try Data(contentsOf: url)
    }

    private static func seedSourceVolume(
        in harness: Harness,
        host: String,
        slug: String = "book-1",
        editionKeys: [String] = ["ja", "en"]
    ) throws -> (source: Source, volume: Volume, editions: [Edition]) {
        let baseURL = try #require(URL(string: "https://\(host)"))
        let source = Source(
            id: "taiyaku-\(host)",
            kind: .taiyaku,
            name: "Taiyaku Test",
            baseURL: baseURL,
            authRef: nil
        )
        let volumeID = "\(source.id):work:\(slug)"
        let editions = editionKeys.enumerated().map { index, key in
            Edition(
                id: "\(volumeID):\(key)",
                key: key,
                label: key.uppercased(),
                pageCount: 25,
                isDefault: index == 0,
                mediaKind: .epub,
                downloadState: .remote,
                volumeID: volumeID,
                remoteURL: baseURL.appendingPathComponent("api/works/\(slug)/\(key)/download")
            )
        }
        let volume = Volume(
            id: volumeID,
            sourceID: source.id,
            seriesID: "\(source.id):series:s1",
            title: "Book One",
            mediaKind: .epub,
            editions: editions
        )
        let series = Series(
            id: "\(source.id):series:s1",
            sourceID: source.id,
            title: "Book Series"
        )
        try harness.environment.catalogStore.upsertSources([source])
        try harness.environment.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: [volume],
            editions: editions
        )
        harness.environment.reloadFromStore()
        return (source, volume, editions)
    }

    private static func makeBookDocument(
        title: String = "Book One",
        jaImageVersion: String? = "img-v1",
        jaProgressRevision: String? = "epub-v1:sha-ja:25",
        enProgressRevision: String? = "epub-v1:sha-en:25",
        includeImages: Bool = false
    ) -> TaiyakuBookDocument {
        let jaMarks: [TaiyakuBookMark] = includeImages
            ? [.image(start: 0, end: 1, image: 0, alt: "Inline", link: nil)]
            : []
        let jaFigures: [TaiyakuBookFigure] = includeImages
            ? [TaiyakuBookFigure(before: 1, image: 2, alt: "Plate")]
            : []
        let jaBlocks = (0..<8).map { idx in
            TaiyakuBookBlock(
                text: "JA block \(idx)",
                heading: idx == 0,
                sentences: [[0, 10]],
                marks: idx == 0 ? jaMarks : []
            )
        }
        let enBlocks = (0..<12).map { idx in
            TaiyakuBookBlock(
                text: "EN block \(idx)",
                heading: idx == 0,
                sentences: [[0, 10]]
            )
        }
        return TaiyakuBookDocument(
            title: title,
            hub: "ja",
            editions: [
                "ja": TaiyakuBookEdition(
                    label: "JA",
                    language: "ja",
                    pageProgressionDirection: "rtl",
                    blocks: jaBlocks,
                    documentStarts: [0],
                    figures: jaFigures,
                    imageVersion: jaImageVersion,
                    progressRevision: jaProgressRevision
                ),
                "en": TaiyakuBookEdition(
                    label: "EN",
                    language: "en",
                    pageProgressionDirection: "ltr",
                    blocks: enBlocks,
                    documentStarts: [0],
                    figures: includeImages ? [TaiyakuBookFigure(before: 0, image: 5, alt: "EN only")] : [],
                    imageVersion: "en-img-v1",
                    progressRevision: enProgressRevision
                ),
            ],
            alignments: [
                TaiyakuBookAlignment(
                    to: "en",
                    links: [
                        [0, 1, 0, 1],
                        [1, 5, 1, 8],
                        [5, 6, 8, 10],
                        [6, 8, 10, 12],
                    ],
                    sentences: [
                        [0, 1, 0, 1],
                        [1, 5, 1, 8],
                        [5, 6, 8, 10],
                        [6, 8, 10, 12],
                    ]
                ),
            ]
        )
    }

    private nonisolated static func makeHTTPResponse(
        url: URL,
        status: Int,
        headers: [String: String] = [:]
    ) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    private static func waitForDownloadTerminal(
        in manager: DownloadManager,
        id: String,
        maxPolls: Int = 500
    ) async throws -> DownloadState {
        // Poll by scheduler ticks rather than wall clock so heavy parallel test contention does not trip a false timeout.
        for _ in 0..<maxPolls {
            if let state = manager.downloads[id]?.state {
                switch state {
                case .completed, .failed:
                    await manager.waitForPendingCommits()
                    return manager.downloads[id]?.state ?? state
                default:
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out waiting for download \(id); last state: \(String(describing: manager.downloads[id]?.state))")
        return manager.downloads[id]?.state ?? .remote
    }

    @Test("Download pinning caches /book and referenced edition images, skips 403/404, and retries transient errors")
    func testDownloadPinningPinsBookAndImagesAndSkipsCleanlyOn403And404() async throws {
        let host = "book-pin-\(UUID().uuidString.lowercased()).local"
        let harness = try Self.makeHarness()
        defer { harness.cleanup() }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let book = Self.makeBookDocument(includeImages: true)
        let bookData = try JSONEncoder().encode(book)
        let inlineImageData = Data("PNG-INLINE-0".utf8)
        let figureImageData = Data("JPEG-FIG-2".utf8)

        final class ServerState: @unchecked Sendable {
            let lock = NSLock()
            var bookStatus = 200
            var failFirstBookAttempt = false
            var bookAttempts = 0
            var requestedPaths: [String] = []
        }
        let state = ServerState()

        AppUITestURLProtocol.register(host: host) { request in
            let url = request.url!
            let path = url.path
            let (status, shouldFailTransient) = state.lock.withLock { () -> (Int, Bool) in
                state.requestedPaths.append(path)
                if path == "/api/works/book-1/book" {
                    state.bookAttempts += 1
                    if state.failFirstBookAttempt && state.bookAttempts == 1 {
                        return (500, true)
                    }
                    return (state.bookStatus, false)
                }
                return (200, false)
            }

            if path == "/api/works/book-1/book" {
                if shouldFailTransient {
                    return (Self.makeHTTPResponse(url: url, status: 500), Data("transient".utf8))
                }
                if status == 200 {
                    return (
                        Self.makeHTTPResponse(url: url, status: 200, headers: ["ETag": "\"pin-v1\"", "Content-Type": "application/json"]),
                        bookData
                    )
                }
                return (Self.makeHTTPResponse(url: url, status: status), Data())
            }
            if path == "/api/works/book-1/ja/book/images/0" {
                return (
                    Self.makeHTTPResponse(url: url, status: 200, headers: ["Content-Type": "image/png; charset=binary"]),
                    inlineImageData
                )
            }
            if path == "/api/works/book-1/ja/book/images/2" {
                return (
                    Self.makeHTTPResponse(url: url, status: 200, headers: ["Content-Type": "image/jpeg"]),
                    figureImageData
                )
            }
            return (Self.makeHTTPResponse(url: url, status: 404), Data())
        }

        // Verify BookCacheStore directories are derived from AppEnvironment's configured roots.
        #expect(harness.environment.bookCacheStore.pinnedRootDirectory == harness.downloadsDir.appendingPathComponent("BookPinned", isDirectory: true))
        #expect(harness.environment.bookCacheStore.streamedRootDirectory == harness.cacheDir.appendingPathComponent("BookCache", isDirectory: true))

        let seeded = try Self.seedSourceVolume(in: harness, host: host)
        let jaEdition = seeded.editions[0]

        // 1) Streaming server (200) with one transient 500 on /book -> retries once and pins JSON + ja images only.
        state.lock.withLock { state.failFirstBookAttempt = true }
        try harness.environment.enqueueDownload(volume: seeded.volume, editions: [jaEdition])
        let dlID = DownloadManager.downloadID(sourceID: seeded.source.id, volumeID: seeded.volume.id, editionKey: jaEdition.key)
        let firstOutcome = try await Self.waitForDownloadTerminal(in: harness.environment.downloadManager, id: dlID)
        #expect(firstOutcome.isCompleted)

        let pinnedLoaded = try #require(try harness.environment.bookCacheStore.loadBookJSON(volumeID: seeded.volume.id))
        #expect(pinnedLoaded.record.isPinned)
        #expect(pinnedLoaded.record.pinnedEditions == ["ja"])
        #expect(pinnedLoaded.record.etag == "\"pin-v1\"")
        #expect(try JSONDecoder().decode(TaiyakuBookDocument.self, from: pinnedLoaded.data) == book)

        let img0 = harness.environment.bookCacheStore.loadImage(
            volumeID: seeded.volume.id,
            editionKey: "ja",
            imageIndex: 0,
            expectedImageVersion: "img-v1"
        )
        #expect(img0?.data == inlineImageData)
        #expect(img0?.mimeType == "image/png")

        let img2 = harness.environment.bookCacheStore.loadImage(
            volumeID: seeded.volume.id,
            editionKey: "ja",
            imageIndex: 2,
            expectedImageVersion: "img-v1"
        )
        #expect(img2?.data == figureImageData)
        #expect(img2?.mimeType == "image/jpeg")

        // Must not fetch images belonging only to non-downloaded edition "en".
        let requestedPaths = state.lock.withLock { state.requestedPaths }
        #expect(!requestedPaths.contains("/api/works/book-1/en/book/images/5"))
        #expect(state.lock.withLock { state.bookAttempts } == 2)

        // Delete download unpins the edition.
        try harness.environment.deleteDownload(sourceID: seeded.source.id, volumeID: seeded.volume.id, editionKey: jaEdition.key)
        #expect(try harness.environment.bookCacheStore.loadBookJSON(volumeID: seeded.volume.id) == nil)

        // 2) Download-only server (403 on /book) skips cleanly and download completes.
        state.lock.withLock {
            state.failFirstBookAttempt = false
            state.bookStatus = 403
        }
        try harness.environment.enqueueDownload(volume: seeded.volume, editions: [jaEdition])
        let forbiddenOutcome = try await Self.waitForDownloadTerminal(in: harness.environment.downloadManager, id: dlID)
        #expect(forbiddenOutcome.isCompleted)
        #expect(try harness.environment.bookCacheStore.loadBookJSON(volumeID: seeded.volume.id) == nil)
        try harness.environment.deleteDownload(sourceID: seeded.source.id, volumeID: seeded.volume.id, editionKey: jaEdition.key)

        // 3) Older server (404 on /book) skips cleanly and download completes.
        state.lock.withLock { state.bookStatus = 404 }
        try harness.environment.enqueueDownload(volume: seeded.volume, editions: [jaEdition])
        let notFoundOutcome = try await Self.waitForDownloadTerminal(in: harness.environment.downloadManager, id: dlID)
        #expect(notFoundOutcome.isCompleted)
        #expect(try harness.environment.bookCacheStore.loadBookJSON(volumeID: seeded.volume.id) == nil)
        try harness.environment.deleteDownload(sourceID: seeded.source.id, volumeID: seeded.volume.id, editionKey: jaEdition.key)

        // 4) Persistent 500 on streaming server fails the download and removes the placed archive.
        state.lock.withLock { state.bookStatus = 500 }
        try harness.environment.enqueueDownload(volume: seeded.volume, editions: [jaEdition])
        let failedOutcome = try await Self.waitForDownloadTerminal(in: harness.environment.downloadManager, id: dlID)
        if case .failed = failedOutcome {
            // expected
        } else {
            Issue.record("Expected failed outcome on persistent /book 500, got \(failedOutcome)")
        }
        let placedArchive = harness.environment.downloadManager.destinationURL(
            sourceID: seeded.source.id,
            volumeID: seeded.volume.id,
            editionKey: jaEdition.key,
            mediaKind: .epub
        )
        #expect(!FileManager.default.fileExists(atPath: placedArchive.path))
    }

    @Test("Opening Taiyaku /book serves cache immediately and revalidates ETag for 304 and 200")
    func testOpenTaiyakuBookServesCachedImmediatelyAndRevalidatesETag() async throws {
        let host = "book-etag-\(UUID().uuidString.lowercased()).local"
        let harness = try Self.makeHarness()
        defer { harness.cleanup() }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let seeded = try Self.seedSourceVolume(in: harness, host: host)
        let v1 = Self.makeBookDocument(title: "Title v1")
        let v2 = Self.makeBookDocument(title: "Title v2")
        let v1Data = try JSONEncoder().encode(v1)
        let v2Data = try JSONEncoder().encode(v2)

        try harness.environment.bookCacheStore.saveBookJSON(
            v1Data,
            etag: "\"v1\"",
            volumeID: seeded.volume.id,
            sourceID: seeded.source.id,
            workSlug: "book-1",
            pinEditionKey: nil
        )

        final class RevalState: @unchecked Sendable {
            let lock = NSLock()
            var mode = 304
            var ifNoneMatchHeaders: [String?] = []
        }
        let state = RevalState()

        AppUITestURLProtocol.register(host: host) { request in
            let url = request.url!
            let mode = state.lock.withLock { () -> Int in
                state.ifNoneMatchHeaders.append(request.value(forHTTPHeaderField: "If-None-Match"))
                return state.mode
            }
            if mode == 304 {
                return (Self.makeHTTPResponse(url: url, status: 304, headers: ["ETag": "\"v1\""]), Data())
            }
            return (
                Self.makeHTTPResponse(url: url, status: 200, headers: ["ETag": "\"v2\"", "Content-Type": "application/json"]),
                v2Data
            )
        }

        // Immediate cached open makes zero network requests.
        let openOutcome = await harness.environment.loadTaiyakuBookForReader(volume: seeded.volume, source: seeded.source)
        #expect(openOutcome == .loaded(book: v1, fromCache: true, isOffline: false))
        #expect(state.lock.withLock { state.ifNoneMatchHeaders.isEmpty })

        // 304 leaves cache untouched and returns nil.
        let recordBefore304 = try #require(try harness.environment.bookCacheStore.loadBookJSON(volumeID: seeded.volume.id)?.record)
        let reval304 = await harness.environment.revalidateTaiyakuBook(volume: seeded.volume, source: seeded.source)
        #expect(reval304 == nil)
        let recordAfter304 = try #require(try harness.environment.bookCacheStore.loadBookJSON(volumeID: seeded.volume.id)?.record)
        #expect(recordAfter304.updatedAt == recordBefore304.updatedAt)
        #expect(recordAfter304.etag == "\"v1\"")
        #expect(state.lock.withLock { state.ifNoneMatchHeaders } == ["\"v1\""])

        // 200 updates cache and returns the new document.
        state.lock.withLock { state.mode = 200 }
        let reval200 = await harness.environment.revalidateTaiyakuBook(volume: seeded.volume, source: seeded.source)
        #expect(reval200 == v2)
        let updatedCache = try #require(try harness.environment.bookCacheStore.loadBookJSON(volumeID: seeded.volume.id))
        #expect(updatedCache.record.etag == "\"v2\"")
        #expect(try JSONDecoder().decode(TaiyakuBookDocument.self, from: updatedCache.data) == v2)

        // Pinned revalidation writes back to the pinned tier so subsequent loads see the updated document.
        try harness.environment.bookCacheStore.saveBookJSON(
            v1Data,
            etag: "\"pin-v1\"",
            volumeID: seeded.volume.id,
            sourceID: seeded.source.id,
            workSlug: "book-1",
            pinEditionKey: "ja"
        )
        let pinReval = await harness.environment.revalidateTaiyakuBook(volume: seeded.volume, source: seeded.source)
        #expect(pinReval == v2)
        let updatedPinned = try #require(try harness.environment.bookCacheStore.loadBookJSON(volumeID: seeded.volume.id))
        #expect(updatedPinned.record.isPinned)
        #expect(updatedPinned.record.etag == "\"v2\"")
        #expect(try JSONDecoder().decode(TaiyakuBookDocument.self, from: updatedPinned.data) == v2)
    }

    @Test("Offline open enforces per-edition gating when pinned and falls back when unpinned")
    func testOfflineOpenEnforcesPerEditionGatingAndFallsBackWhenUnpinned() async throws {
        let host = "book-offline-\(UUID().uuidString.lowercased()).local"
        let harness = try Self.makeHarness()
        defer { harness.cleanup() }
        defer { AppUITestURLProtocol.unregister(host: host) }

        AppUITestURLProtocol.register(host: host) { _ in
            throw URLError(.notConnectedToInternet)
        }

        let seeded = try Self.seedSourceVolume(in: harness, host: host, editionKeys: ["ja", "en"])
        let book = Self.makeBookDocument()
        let bookData = try JSONEncoder().encode(book)

        // 1) Offline with pinned /book and 1 downloaded edition -> .loaded(isOffline: true) and policy gates to 1 edition.
        try harness.environment.bookCacheStore.saveBookJSON(
            bookData,
            etag: "\"pin-1\"",
            volumeID: seeded.volume.id,
            sourceID: seeded.source.id,
            workSlug: "book-1",
            pinEditionKey: "ja"
        )
        var downloadedJA = seeded.editions[0]
        downloadedJA.downloadState = .completed(localPath: "/tmp/ja.epub", byteSize: 123)
        let offlineEditions = [downloadedJA, seeded.editions[1]]

        let pinnedOutcome = await harness.environment.loadTaiyakuBookForReader(volume: seeded.volume, source: seeded.source)
        guard case .loaded(let loadedBook, let fromCache, let isOffline) = pinnedOutcome else {
            Issue.record("Expected .loaded for pinned offline book, got \(pinnedOutcome)")
            return
        }
        #expect(fromCache)
        #expect(isOffline)
        #expect(loadedBook == book)

        let selectable = TaiyakuBookPolicy.selectableEditions(
            from: offlineEditions,
            in: loadedBook,
            isOffline: isOffline
        )
        #expect(selectable.map(\.key) == ["ja"])
        #expect(TaiyakuBookPolicy.effectiveViewMode(
            preferred: .compare,
            selectableEditions: selectable,
            hasBookDocument: true
        ) == .oneEdition)

        // 2) Offline with downloaded .epub and no pinned /book -> returns .fallback(...) for EPUBArchive.
        try harness.environment.bookCacheStore.unpinEdition("ja", volumeID: seeded.volume.id, sourceID: seeded.source.id)
        let unpinnedOutcome = await harness.environment.loadTaiyakuBookForReader(volume: seeded.volume, source: seeded.source)
        guard case .fallback(let reason, let errorMessage) = unpinnedOutcome else {
            Issue.record("Expected .fallback for unpinned offline book, got \(unpinnedOutcome)")
            return
        }
        #expect(reason == nil)
        #expect(errorMessage != nil)
    }

    @Test("Clear cache keeps pinned book while source edit and delete purge both tiers")
    func testClearCacheKeepsPinnedBookWhileSourceEditAndDeletePurgeBoth() async throws {
        let host = "book-cache-\(UUID().uuidString.lowercased()).local"
        let harness = try Self.makeHarness()
        defer { harness.cleanup() }

        let seeded = try Self.seedSourceVolume(in: harness, host: host)
        let pinnedVolID = seeded.volume.id
        let streamedVolID = "\(seeded.source.id):work:book-streamed"
        let bookData = try JSONEncoder().encode(Self.makeBookDocument())

        try harness.environment.bookCacheStore.saveBookJSON(
            bookData,
            etag: "\"pin-1\"",
            volumeID: pinnedVolID,
            sourceID: seeded.source.id,
            workSlug: "book-1",
            pinEditionKey: "ja"
        )
        try harness.environment.bookCacheStore.saveBookJSON(
            bookData,
            etag: "\"stream-1\"",
            volumeID: streamedVolID,
            sourceID: seeded.source.id,
            workSlug: "book-streamed",
            pinEditionKey: nil
        )

        // Clear Cache drops streamed tier and keeps pinned tier.
        harness.environment.clearImageCache()
        #expect(try harness.environment.bookCacheStore.loadBookJSON(volumeID: streamedVolID) == nil)
        #expect(try harness.environment.bookCacheStore.loadBookJSON(volumeID: pinnedVolID)?.record.isPinned == true)

        // Re-seed streamed entry, then change source credentials -> purges both tiers.
        try harness.environment.bookCacheStore.saveBookJSON(
            bookData,
            etag: "\"stream-2\"",
            volumeID: streamedVolID,
            sourceID: seeded.source.id,
            workSlug: "book-streamed",
            pinEditionKey: nil
        )
        _ = try await harness.environment.saveSource(
            existingID: seeded.source.id,
            kind: .taiyaku,
            name: seeded.source.name,
            baseURL: seeded.source.baseURL,
            sourceCredentials: .apiKey("rotated-key"),
            replaceCredentials: true
        )
        #expect(try harness.environment.bookCacheStore.loadBookJSON(volumeID: pinnedVolID) == nil)
        #expect(try harness.environment.bookCacheStore.loadBookJSON(volumeID: streamedVolID) == nil)

        // Re-seed both tiers, then change source URL -> purges both tiers.
        try harness.environment.bookCacheStore.saveBookJSON(
            bookData,
            etag: "\"pin-2\"",
            volumeID: pinnedVolID,
            sourceID: seeded.source.id,
            workSlug: "book-1",
            pinEditionKey: "ja"
        )
        try harness.environment.bookCacheStore.saveBookJSON(
            bookData,
            etag: "\"stream-3\"",
            volumeID: streamedVolID,
            sourceID: seeded.source.id,
            workSlug: "book-streamed",
            pinEditionKey: nil
        )
        let movedURL = try #require(URL(string: "https://moved-\(host)"))
        let movedSource = try await harness.environment.saveSource(
            existingID: seeded.source.id,
            kind: .taiyaku,
            name: seeded.source.name,
            baseURL: movedURL,
            sourceCredentials: .apiKey("rotated-key"),
            replaceCredentials: false
        )
        #expect(try harness.environment.bookCacheStore.loadBookJSON(volumeID: pinnedVolID) == nil)
        #expect(try harness.environment.bookCacheStore.loadBookJSON(volumeID: streamedVolID) == nil)

        // Re-seed both tiers, then delete source -> purges both tiers.
        try harness.environment.bookCacheStore.saveBookJSON(
            bookData,
            etag: "\"pin-3\"",
            volumeID: pinnedVolID,
            sourceID: movedSource.id,
            workSlug: "book-1",
            pinEditionKey: "ja"
        )
        try harness.environment.bookCacheStore.saveBookJSON(
            bookData,
            etag: "\"stream-4\"",
            volumeID: streamedVolID,
            sourceID: movedSource.id,
            workSlug: "book-streamed",
            pinEditionKey: nil
        )
        try harness.environment.deleteSource(movedSource)
        #expect(try harness.environment.bookCacheStore.loadBookJSON(volumeID: pinnedVolID) == nil)
        #expect(try harness.environment.bookCacheStore.loadBookJSON(volumeID: streamedVolID) == nil)
    }

    @Test("Progress save sends exact blockIndex, nil at, and epub progressRevision end observation")
    func testProgressSaveUsesExactBlockIndexAndProgressRevision() async throws {
        let host = "book-progress-\(UUID().uuidString.lowercased()).local"
        let harness = try Self.makeHarness()
        defer { harness.cleanup() }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let seeded = try Self.seedSourceVolume(in: harness, host: host, editionKeys: ["ja"])
        let book = Self.makeBookDocument(jaProgressRevision: "epub-v1:bookrev123:25")
        let bookData = try JSONEncoder().encode(book)
        try harness.environment.bookCacheStore.saveBookJSON(
            bookData,
            etag: "\"v1\"",
            volumeID: seeded.volume.id,
            sourceID: seeded.source.id,
            workSlug: "book-1",
            pinEditionKey: nil
        )

        let detailJSON = Data("""
        {
          "taiyaku": 1,
          "hub": "ja",
          "work": { "title": "Book One", "reading": "rtl" },
          "editions": {
            "ja": {
              "label": "JA",
              "book": true,
              "members": [{ "path": "book.epub", "sha256": "sidecarsha", "pages": 25 }],
              "spreads": [],
              "credits": []
            }
          },
          "alignments": []
        }
        """.utf8)

        final class CapturedPuts: @unchecked Sendable {
            let lock = NSLock()
            var bodies: [[String: Any]] = []
        }
        let captured = CapturedPuts()

        AppUITestURLProtocol.register(host: host) { request in
            let url = request.url!
            if request.httpMethod == "GET", url.path == "/api/works/book-1" {
                return (
                    Self.makeHTTPResponse(url: url, status: 200, headers: ["Content-Type": "application/json"]),
                    detailJSON
                )
            }
            if request.httpMethod == "GET", url.path == "/api/works/book-1/progress" {
                return (
                    Self.makeHTTPResponse(url: url, status: 200, headers: ["Content-Type": "application/json"]),
                    Data("{\"positions\":[]}".utf8)
                )
            }
            if request.httpMethod == "PUT", url.path == "/api/works/book-1/progress" {
                if let body = AppUITestURLProtocol.readBody(from: request),
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
                {
                    captured.lock.withLock { captured.bodies.append(obj) }
                }
                return (Self.makeHTTPResponse(url: url, status: 204), Data())
            }
            return (Self.makeHTTPResponse(url: url, status: 404), Data())
        }

        // Completed save at blockIndex 17 must NOT be overwritten with totalPages - 1 (24) or emit `at`.
        let completedProgress = ReadingProgress(
            volumeID: seeded.volume.id,
            editionKey: "ja",
            pageIndex: 17,
            totalPages: 25,
            isCompleted: true,
            updatedAt: Date(),
            bookLocator: BookLocator(
                chapterIndex: 0,
                chapterProgress: 0,
                bookProgress: 0.9,
                blockIndex: 17,
                charOffsetInBlock: 3
            )
        )
        harness.environment.saveProgress(
            completedProgress,
            sourceID: seeded.source.id,
            debounceSync: false
        )
        await harness.environment.waitForPendingProgressSyncs()

        // In-progress save at blockIndex 17 with bookProgress 0.9 must send slot 17, not rounded 22.
        let midProgress = ReadingProgress(
            volumeID: seeded.volume.id,
            editionKey: "ja",
            pageIndex: 17,
            totalPages: 25,
            isCompleted: false,
            updatedAt: Date().addingTimeInterval(1),
            bookLocator: BookLocator(
                chapterIndex: 0,
                chapterProgress: 0,
                bookProgress: 0.9,
                blockIndex: 17,
                charOffsetInBlock: 0
            )
        )
        harness.environment.saveProgress(
            midProgress,
            sourceID: seeded.source.id,
            debounceSync: false
        )
        await harness.environment.waitForPendingProgressSyncs()

        let bodies = captured.lock.withLock { captured.bodies }
        #expect(bodies.count == 2)

        let firstBody = try #require(bodies.first)
        #expect((firstBody["slot"] as? Int) == 17)
        #expect(firstBody["at"] == nil || firstBody["at"] is NSNull)
        let end = try #require(firstBody["end"] as? [String: Any])
        #expect((end["kind"] as? String) == "epub")
        #expect((end["revision"] as? String) == "epub-v1:bookrev123:25")
        #expect(end["at"] == nil || end["at"] is NSNull)

        let secondBody = try #require(bodies.last)
        #expect((secondBody["slot"] as? Int) == 17)
        #expect(secondBody["at"] == nil || secondBody["at"] is NSNull)
        #expect(secondBody["end"] == nil || secondBody["end"] is NSNull)
    }

    @Test("Cross-edition server offer translates blockIndex via TaiyakuBookEngine.counterpart")
    func testCrossEditionServerOfferTranslatesBlockViaBookEngineCounterpart() {
        let book = Self.makeBookDocument()
        let jaEdition = Edition(
            id: "s:w:ja",
            key: "ja",
            label: "JA",
            pageCount: 8,
            isDefault: true,
            mediaKind: .epub,
            volumeID: "s:w"
        )
        let enEdition = Edition(
            id: "s:w:en",
            key: "en",
            label: "EN",
            pageCount: 12,
            isDefault: false,
            mediaKind: .epub,
            volumeID: "s:w"
        )
        let serverOffer = ReadingProgress(
            volumeID: "s:w",
            editionKey: "ja",
            pageIndex: 5,
            totalPages: 8,
            isCompleted: false,
            bookLocator: BookLocator(
                chapterIndex: 0,
                chapterProgress: 0,
                bookProgress: 5.0 / 7.0,
                blockIndex: 5
            )
        )

        let expectedBlock = TaiyakuBookEngine.counterpart(in: book, from: "ja", to: "en", blockIndex: 5)
        #expect(expectedBlock == 8)

        let destination = ReconciledOfferDestination.resolve(
            accepted: serverOffer,
            currentEditionKey: "en",
            isBookSession: true,
            hydratedEditions: [jaEdition, enEdition],
            allVolumeEditions: [jaEdition, enEdition],
            bookDocument: book
        )

        guard case .sameModeTarget(let target) = destination else {
            Issue.record("Expected .sameModeTarget translated to active edition, got \(destination)")
            return
        }
        #expect(target.editionKey == "en")
        #expect(target.blockIndex == expectedBlock)
        #expect(target.pageIndex == expectedBlock)
        #expect(target.landAtEnd == false)
    }

    @Test("On-demand book image loader hits cache first and stores misses in the matching tier")
    func testLoadTaiyakuBookImageCachesStreamedAndReusesPinned() async throws {
        let host = "book-img-\(UUID().uuidString.lowercased()).local"
        let harness = try Self.makeHarness()
        defer { harness.cleanup() }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let seeded = try Self.seedSourceVolume(in: harness, host: host, editionKeys: ["ja", "en"])
        let bookData = try JSONEncoder().encode(Self.makeBookDocument(includeImages: true))
        try harness.environment.bookCacheStore.saveBookJSON(
            bookData,
            etag: "\"v1\"",
            volumeID: seeded.volume.id,
            sourceID: seeded.source.id,
            workSlug: "book-1",
            pinEditionKey: "ja"
        )
        let pinnedBytes = Data("PINNED-JA-0".utf8)
        try harness.environment.bookCacheStore.saveImage(
            pinnedBytes,
            mimeType: "image/png",
            volumeID: seeded.volume.id,
            sourceID: seeded.source.id,
            editionKey: "ja",
            imageIndex: 0,
            imageVersion: "img-v1",
            pinned: true
        )

        final class ImageFetchCounter: @unchecked Sendable {
            let lock = NSLock()
            var paths: [String] = []
        }
        let counter = ImageFetchCounter()
        let streamedBytes = Data("STREAMED-EN-5".utf8)

        AppUITestURLProtocol.register(host: host) { request in
            let url = request.url!
            counter.lock.withLock { counter.paths.append(url.path) }
            if url.path == "/api/works/book-1/en/book/images/5" {
                return (
                    Self.makeHTTPResponse(url: url, status: 200, headers: ["Content-Type": "image/webp"]),
                    streamedBytes
                )
            }
            return (Self.makeHTTPResponse(url: url, status: 404), Data())
        }

        // Pinned image returns from disk with zero network fetches.
        let hit = await harness.environment.loadTaiyakuBookImage(
            volume: seeded.volume,
            source: seeded.source,
            editionKey: "ja",
            imageIndex: 0,
            imageVersion: "img-v1"
        )
        #expect(hit?.data == pinnedBytes)
        #expect(hit?.mimeType == "image/png")
        #expect(counter.lock.withLock { counter.paths.isEmpty })

        // Unpinned edition image fetches on demand and caches in streamed tier.
        let miss = await harness.environment.loadTaiyakuBookImage(
            volume: seeded.volume,
            source: seeded.source,
            editionKey: "en",
            imageIndex: 5,
            imageVersion: "en-img-v1"
        )
        #expect(miss?.data == streamedBytes)
        #expect(miss?.mimeType == "image/webp")
        #expect(counter.lock.withLock { counter.paths } == ["/api/works/book-1/en/book/images/5"])

        // Clear Cache drops streamed image while keeping pinned image.
        harness.environment.clearImageCache()
        #expect(harness.environment.bookCacheStore.loadImage(
            volumeID: seeded.volume.id,
            editionKey: "en",
            imageIndex: 5,
            expectedImageVersion: "en-img-v1"
        ) == nil)
        #expect(harness.environment.bookCacheStore.loadImage(
            volumeID: seeded.volume.id,
            editionKey: "ja",
            imageIndex: 0,
            expectedImageVersion: "img-v1"
        )?.data == pinnedBytes)
    }

    @Test("Streamed cache opened offline transitions to offline gating on transport failure")
    func testStreamedCacheOpenedOfflineTransitionsToOfflineGating() async throws {
        let host = "book-stream-offline-\(UUID().uuidString.lowercased()).local"
        let harness = try Self.makeHarness()
        defer { harness.cleanup() }
        defer { AppUITestURLProtocol.unregister(host: host) }

        AppUITestURLProtocol.register(host: host) { _ in
            throw URLError(.notConnectedToInternet)
        }

        let seeded = try Self.seedSourceVolume(in: harness, host: host, editionKeys: ["ja", "en"])
        let book = Self.makeBookDocument()
        let bookData = try JSONEncoder().encode(book)
        try harness.environment.bookCacheStore.saveBookJSON(
            bookData,
            etag: "\"stream-v1\"",
            volumeID: seeded.volume.id,
            sourceID: seeded.source.id,
            workSlug: "book-1",
            pinEditionKey: nil
        )

        let openOutcome = await harness.environment.loadTaiyakuBookForReader(volume: seeded.volume, source: seeded.source)
        guard case .loaded(let loadedBook, let fromCache, let initialIsOffline) = openOutcome else {
            Issue.record("Expected .loaded from streamed cache, got \(openOutcome)")
            return
        }
        #expect(fromCache)
        #expect(!initialIsOffline)

        let reval = await harness.environment.revalidateTaiyakuBookOutcome(volume: seeded.volume, source: seeded.source)
        #expect(reval == .offline)

        // With 1 downloaded edition ("ja"), offline failure gates down to "ja".
        var downloadedJA = seeded.editions[0]
        downloadedJA.downloadState = .completed(localPath: "/tmp/ja.epub", byteSize: 123)
        let oneDownloaded = TaiyakuBookOpenPolicy.resolveAfterRevalidation(
            outcome: reval,
            currentBook: loadedBook,
            editions: [downloadedJA, seeded.editions[1]],
            currentEditionKey: "en",
            currentIsOffline: initialIsOffline,
            requestedEditionKey: nil,
            userChangedEdition: false
        )
        #expect(oneDownloaded == TaiyakuBookOpenResolution(
            targetEditionKey: "ja",
            requestedEditionKey: nil,
            isOffline: true,
            shouldFallbackToArchive: false
        ))

        // With 0 downloaded editions, offline failure falls back instead of leaving undownloaded editions open.
        let noneDownloaded = TaiyakuBookOpenPolicy.resolveAfterRevalidation(
            outcome: reval,
            currentBook: loadedBook,
            editions: seeded.editions,
            currentEditionKey: "en",
            currentIsOffline: initialIsOffline,
            requestedEditionKey: nil,
            userChangedEdition: false
        )
        #expect(noneDownloaded == TaiyakuBookOpenResolution(
            targetEditionKey: nil,
            requestedEditionKey: nil,
            isOffline: true,
            shouldFallbackToArchive: true
        ))
    }

    @Test("Pinned volume opening an undownloaded edition online restores the requested edition after revalidation")
    func testPinnedVolumeOpeningUndownloadedEditionOnlineRestoresRequestedEdition() async throws {
        let host = "book-pin-restore-\(UUID().uuidString.lowercased()).local"
        let harness = try Self.makeHarness()
        defer { harness.cleanup() }
        defer { AppUITestURLProtocol.unregister(host: host) }

        AppUITestURLProtocol.register(host: host) { request in
            (Self.makeHTTPResponse(url: request.url!, status: 304, headers: ["ETag": "\"pin-v1\""]), Data())
        }

        let seeded = try Self.seedSourceVolume(in: harness, host: host, editionKeys: ["ja", "en"])
        let book = Self.makeBookDocument()
        let bookData = try JSONEncoder().encode(book)
        try harness.environment.bookCacheStore.saveBookJSON(
            bookData,
            etag: "\"pin-v1\"",
            volumeID: seeded.volume.id,
            sourceID: seeded.source.id,
            workSlug: "book-1",
            pinEditionKey: "ja"
        )
        var downloadedJA = seeded.editions[0]
        downloadedJA.downloadState = .completed(localPath: "/tmp/ja.epub", byteSize: 123)
        let mixedEditions = [downloadedJA, seeded.editions[1]]

        let openOutcome = await harness.environment.loadTaiyakuBookForReader(volume: seeded.volume, source: seeded.source)
        guard case .loaded(let loadedBook, let fromCache, let initialIsOffline) = openOutcome else {
            Issue.record("Expected .loaded from pinned cache, got \(openOutcome)")
            return
        }
        #expect(fromCache)
        #expect(initialIsOffline)

        let initialPlan = TaiyakuBookOpenPolicy.resolveInitialOpen(
            book: loadedBook,
            editions: mixedEditions,
            requestedEditionKey: "en",
            isOffline: initialIsOffline
        )
        #expect(initialPlan == TaiyakuBookOpenResolution(
            targetEditionKey: "ja",
            requestedEditionKey: "en",
            isOffline: true,
            shouldFallbackToArchive: false
        ))

        let reval = await harness.environment.revalidateTaiyakuBookOutcome(volume: seeded.volume, source: seeded.source)
        #expect(reval == .notModified)

        let restored = TaiyakuBookOpenPolicy.resolveAfterRevalidation(
            outcome: reval,
            currentBook: loadedBook,
            editions: mixedEditions,
            currentEditionKey: initialPlan.targetEditionKey,
            currentIsOffline: initialPlan.isOffline,
            requestedEditionKey: initialPlan.requestedEditionKey,
            userChangedEdition: false
        )
        #expect(restored == TaiyakuBookOpenResolution(
            targetEditionKey: "en",
            requestedEditionKey: nil,
            isOffline: false,
            shouldFallbackToArchive: false
        ))

        let userKeptJA = TaiyakuBookOpenPolicy.resolveAfterRevalidation(
            outcome: reval,
            currentBook: loadedBook,
            editions: mixedEditions,
            currentEditionKey: "ja",
            currentIsOffline: initialPlan.isOffline,
            requestedEditionKey: initialPlan.requestedEditionKey,
            userChangedEdition: true
        )
        #expect(userKeptJA == TaiyakuBookOpenResolution(
            targetEditionKey: "ja",
            requestedEditionKey: nil,
            isOffline: false,
            shouldFallbackToArchive: false
        ))
    }

    @Test("Non-completion progress saves skip book cache reads and completion uses in-memory progressRevision")
    func testProgressRevisionCachedInMemoryAndSkippedForNonCompletionSaves() async throws {
        let host = "book-revmem-\(UUID().uuidString.lowercased()).local"
        let harness = try Self.makeHarness()
        defer { harness.cleanup() }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let seeded = try Self.seedSourceVolume(in: harness, host: host, editionKeys: ["ja"])
        let book = Self.makeBookDocument(jaProgressRevision: "epub-v1:memrev:25")
        let bookData = try JSONEncoder().encode(book)
        try harness.environment.bookCacheStore.saveBookJSON(
            bookData,
            etag: "\"v1\"",
            volumeID: seeded.volume.id,
            sourceID: seeded.source.id,
            workSlug: "book-1",
            pinEditionKey: nil
        )

        let detailJSON = Data("""
        {
          "taiyaku": 1,
          "hub": "ja",
          "work": { "title": "Book One", "reading": "rtl" },
          "editions": {
            "ja": {
              "label": "JA",
              "book": true,
              "members": [{ "path": "book.epub", "sha256": "sidecarsha", "pages": 25 }],
              "spreads": [],
              "credits": []
            }
          },
          "alignments": []
        }
        """.utf8)

        final class CapturedPuts: @unchecked Sendable {
            let lock = NSLock()
            var bodies: [[String: Any]] = []
        }
        let captured = CapturedPuts()

        AppUITestURLProtocol.register(host: host) { request in
            let url = request.url!
            if request.httpMethod == "GET", url.path == "/api/works/book-1" {
                return (
                    Self.makeHTTPResponse(url: url, status: 200, headers: ["Content-Type": "application/json"]),
                    detailJSON
                )
            }
            if request.httpMethod == "GET", url.path == "/api/works/book-1/progress" {
                return (
                    Self.makeHTTPResponse(url: url, status: 200, headers: ["Content-Type": "application/json"]),
                    Data("{\"positions\":[]}".utf8)
                )
            }
            if request.httpMethod == "PUT", url.path == "/api/works/book-1/progress" {
                if let body = AppUITestURLProtocol.readBody(from: request),
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
                {
                    captured.lock.withLock { captured.bodies.append(obj) }
                }
                return (Self.makeHTTPResponse(url: url, status: 204), Data())
            }
            return (Self.makeHTTPResponse(url: url, status: 404), Data())
        }

        // Read `lastAccessedAt` directly so we can detect any `BookCacheStore.loadBookJSON` write.
        let initialLastAccess = try await harness.database.dbQueue.read { db in
            try Double.fetchOne(
                db,
                sql: "SELECT lastAccessedAt FROM taiyaku_book_cache WHERE volumeID = ?",
                arguments: [seeded.volume.id]
            )
        }
        try await Task.sleep(for: .milliseconds(20))

        let midProgress = ReadingProgress(
            volumeID: seeded.volume.id,
            editionKey: "ja",
            pageIndex: 12,
            totalPages: 25,
            isCompleted: false,
            updatedAt: Date(),
            bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.5, blockIndex: 12)
        )
        harness.environment.saveProgress(midProgress, sourceID: seeded.source.id, debounceSync: false)
        await harness.environment.waitForPendingProgressSyncs()

        let afterMidLastAccess = try await harness.database.dbQueue.read { db in
            try Double.fetchOne(
                db,
                sql: "SELECT lastAccessedAt FROM taiyaku_book_cache WHERE volumeID = ?",
                arguments: [seeded.volume.id]
            )
        }
        #expect(afterMidLastAccess == initialLastAccess)

        // Warm the in-memory progressRevision cache via loadTaiyakuBookForReader, then remove the streamed file from disk.
        _ = await harness.environment.loadTaiyakuBookForReader(volume: seeded.volume, source: seeded.source)
        let streamedRoot = harness.environment.bookCacheStore.streamedRootDirectory
        try FileManager.default.removeItem(at: streamedRoot)

        let completedProgress = ReadingProgress(
            volumeID: seeded.volume.id,
            editionKey: "ja",
            pageIndex: 17,
            totalPages: 25,
            isCompleted: true,
            updatedAt: Date().addingTimeInterval(1),
            bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.9, blockIndex: 17)
        )
        harness.environment.saveProgress(completedProgress, sourceID: seeded.source.id, debounceSync: false)
        await harness.environment.waitForPendingProgressSyncs()

        let bodies = captured.lock.withLock { captured.bodies }
        #expect(bodies.count == 2)
        let end = try #require(bodies.last?["end"] as? [String: Any])
        #expect((end["kind"] as? String) == "epub")
        #expect((end["revision"] as? String) == "epub-v1:memrev:25")
    }

    @Test("Offline cross-edition EPUB offers never switch to an undownloaded edition")
    func testOfflineCrossEditionOfferGuardsAgainstDesync() throws {
        let jaBlocks = [TaiyakuBookBlock(text: "日本語", heading: false, sentences: [[0, 3]])]
        let enBlocks = [TaiyakuBookBlock(text: "English", heading: false, sentences: [[0, 7]])]
        let bookWithoutHub = TaiyakuBookDocument(
            title: "Unaligned Book",
            hub: nil,
            editions: [
                "ja": TaiyakuBookEdition(label: "JA", language: "ja", blocks: jaBlocks, documentStarts: [0]),
                "en": TaiyakuBookEdition(label: "EN", language: "en", blocks: enBlocks, documentStarts: [0]),
            ],
            alignments: []
        )
        let enDownloaded = Edition(
            id: "s:w:en",
            key: "en",
            label: "EN",
            pageCount: 10,
            isDefault: true,
            mediaKind: .epub,
            downloadState: .completed(localPath: "/tmp/en.epub", byteSize: 10),
            volumeID: "s:w"
        )
        let jaRemote = Edition(
            id: "s:w:ja",
            key: "ja",
            label: "JA",
            pageCount: 10,
            isDefault: false,
            mediaKind: .epub,
            downloadState: .remote,
            volumeID: "s:w"
        )
        let completedOffer = ReadingProgress(
            volumeID: "s:w",
            editionKey: "ja",
            pageIndex: 9,
            totalPages: 10,
            isCompleted: true,
            bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 1.0, blockIndex: 9)
        )
        let offlineCompleted = ReconciledOfferDestination.resolve(
            accepted: completedOffer,
            currentEditionKey: "en",
            isBookSession: true,
            hydratedEditions: [enDownloaded, jaRemote],
            allVolumeEditions: [enDownloaded, jaRemote],
            bookDocument: bookWithoutHub,
            isOffline: true
        )
        #expect(offlineCompleted == .fallbackCurrentEditionEnd(editionKey: "en", isBook: true))

        let midOffer = ReadingProgress(
            volumeID: "s:w",
            editionKey: "ja",
            pageIndex: 4,
            totalPages: 10,
            isCompleted: false,
            bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.4, blockIndex: 4)
        )
        let offlineMid = ReconciledOfferDestination.resolve(
            accepted: midOffer,
            currentEditionKey: "en",
            isBookSession: true,
            hydratedEditions: [enDownloaded, jaRemote],
            allVolumeEditions: [enDownloaded, jaRemote],
            bookDocument: bookWithoutHub,
            isOffline: true
        )
        #expect(offlineMid == .offlineEditionUnavailable(jaRemote))

        let onlineCompleted = ReconciledOfferDestination.resolve(
            accepted: completedOffer,
            currentEditionKey: "en",
            isBookSession: true,
            hydratedEditions: [enDownloaded, jaRemote],
            allVolumeEditions: [enDownloaded, jaRemote],
            bookDocument: bookWithoutHub,
            isOffline: false
        )
        guard case .switchBookEdition(let targetEdition, let target) = onlineCompleted else {
            Issue.record("Expected .switchBookEdition while online, got \(onlineCompleted)")
            return
        }
        #expect(targetEdition.key == "ja")
        #expect(target.editionKey == "ja")
        #expect(target.landAtEnd == true)
    }
}
