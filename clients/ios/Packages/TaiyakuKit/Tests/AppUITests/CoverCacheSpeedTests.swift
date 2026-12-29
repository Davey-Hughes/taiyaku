@testable import AppUI
import CoreGraphics
import CoreModels
import DownloadEngine
import Foundation
import ImageIO
import os
import Storage
import TaiyakuDesign
import Testing
import UniformTypeIdentifiers

#if canImport(UIKit)
import SwiftUI
import UIKit
#endif

private final class StubCoverURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (status: Int, headers: [String: String], body: Data)?

    static let handlers = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        guard let answer = handler(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: answer.status,
            httpVersion: nil,
            headerFields: answer.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Cover Sizing, Decoding and Disk Cache Tests", .serialized, .timeLimit(.minutes(2)))
struct CoverCacheSpeedTests {
    private func makePNG(width: Int, height: Int, red: CGFloat = 0.2, green: CGFloat = 0.4, blue: CGFloat = 0.8) throws -> Data {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let dest = try #require(
            CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(dest, image, nil)
        try #require(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubCoverURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Contract sizing

    @Test("Contract rung selection matches cover-geometry.json rungs")
    func testContractRungSelection() throws {
        #expect(CoverImageSizing.contractLongEdges == [256, 512, 768])
        #expect(CoverImageSizing.contractRung(forPixelLongEdge: 120) == 256)
        #expect(CoverImageSizing.contractRung(forPixelLongEdge: 256) == 256)
        #expect(CoverImageSizing.contractRung(forPixelLongEdge: 257) == 512)
        #expect(CoverImageSizing.contractRung(forPixelLongEdge: 512) == 512)
        #expect(CoverImageSizing.contractRung(forPixelLongEdge: 513) == 768)
        #expect(CoverImageSizing.contractRung(forPixelLongEdge: 1200) == 768)

        // A cover decoded at 128 is still asked for at the contract's smallest.
        let url = try #require(URL(string: "https://taiyaku.example/api/works/w1/raw/pages/0/thumb"))
        #expect(CoverImageSizing.requestURL(for: url, targetPixelLongEdge: 120).query == "w=256")
    }

    @Test(
        "A cover is decoded at the next of four sizes, none below the one it is drawn at up to the largest",
        arguments: [
            (33, 128), (126, 128), (129, 256), (255, 256), (258, 512), (510, 512), (513, 768), (768, 768), (1200, 768),
        ]
    )
    func testDecodedSizes(drawn: Int, decoded: Int) {
        let size = CGSize(width: CGFloat(drawn) / 3, height: CGFloat(drawn) / 2)
        #expect(CoverImageSizing.decodeMaxPixelSize(forPointSize: size, displayScale: 2) == decoded)
    }

    @Test("A cover without a size is not decoded")
    func testNoDecodedSizeWithoutASize() {
        #expect(CoverImageSizing.decodeMaxPixelSize(forPointSize: .zero, displayScale: 3) == nil)
    }

    @Test("sizedTaskIdentifier changes on refresh tokens without env/local collisions")
    func testSizedTaskIdentifierSeparatesRefreshTokens() throws {
        let url = try #require(URL(string: "https://taiyaku.example/api/works/w1/raw/pages/0/thumb?w=512"))
        let base = CoverImageCacheKey.sizedTaskIdentifier(
            url: url,
            authHeader: nil,
            sourceID: "src-1",
            maxPixelSize: 512
        )
        let localOnly = CoverImageCacheKey.sizedTaskIdentifier(
            url: url,
            authHeader: nil,
            sourceID: "src-1",
            maxPixelSize: 512,
            refreshToken: 1,
            environmentRefreshToken: 0
        )
        let envOnly = CoverImageCacheKey.sizedTaskIdentifier(
            url: url,
            authHeader: nil,
            sourceID: "src-1",
            maxPixelSize: 512,
            refreshToken: 0,
            environmentRefreshToken: 1
        )
        let swappedA = CoverImageCacheKey.sizedTaskIdentifier(
            url: url,
            authHeader: nil,
            sourceID: "src-1",
            maxPixelSize: 512,
            refreshToken: 1,
            environmentRefreshToken: 2
        )
        let swappedB = CoverImageCacheKey.sizedTaskIdentifier(
            url: url,
            authHeader: nil,
            sourceID: "src-1",
            maxPixelSize: 512,
            refreshToken: 2,
            environmentRefreshToken: 1
        )
        let distinctIDs = Set([base, localOnly, envOnly, swappedA, swappedB])
        #expect(distinctIDs.count == 5)
    }

    @MainActor
    @Test("coverRefreshToken bumps on refresh and cache clear, but not reloadFromStore")
    func testCoverRefreshTokenBumpsOnRefreshAndCacheClearButNotReloadFromStore() async throws {
        let db = try DatabaseManager.inMemory()
        let tempDir = try makeTempDirectory("cover-refresh-token")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dlStore = DownloadStore(database: db)
        let dlManager = DownloadManager(downloadStore: dlStore, downloadsDirectory: tempDir.appendingPathComponent("dl", isDirectory: true))
        let cache = CoverImageCache(diskDirectory: tempDir.appendingPathComponent("covers", isDirectory: true))
        let env = AppEnvironment(
            database: db,
            downloadManager: dlManager,
            coverCache: cache,
            localStorageDirectory: tempDir.appendingPathComponent("local", isDirectory: true),
            epubCacheDirectory: tempDir.appendingPathComponent("epub", isDirectory: true),
            userDefaults: defaults,
            urlSession: makeStubSession()
        )
        await env.storedPathRewrite?.value

        let localSource = Source(id: "src-local", kind: .local, name: "On Device", baseURL: nil)
        let taiyakuSource = Source(
            id: "src-taiyaku",
            kind: .taiyaku,
            name: "Taiyaku",
            baseURL: URL(string: "https://missing-cover-refresh.invalid")
        )
        let series = Series(
            id: "src-taiyaku:series:1",
            sourceID: taiyakuSource.id,
            title: "Series 1",
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        try env.catalogStore.upsertSources([localSource, taiyakuSource])
        try env.catalogStore.upsertCatalog(sourceID: taiyakuSource.id, series: [series], volumes: [], editions: [])

        #expect(env.coverRefreshToken == 0)

        env.reloadFromStore()
        #expect(env.coverRefreshToken == 0)

        env.clearImageCache()
        let afterClear = env.coverRefreshToken
        #expect(afterClear == 1)

        await env.refresh(scope: .source(sourceID: localSource.id))
        let afterLocalRefresh = env.coverRefreshToken
        #expect(afterLocalRefresh > afterClear)

        await env.refresh(scope: .all)
        let afterAllRefresh = env.coverRefreshToken
        #expect(afterAllRefresh > afterLocalRefresh)

        // Automatic hydration on navigation must not bump the token and cancel in-flight covers.
        await env.refreshSeriesDetail(series: series, userInitiated: false)
        #expect(env.coverRefreshToken == afterAllRefresh)

        await env.refreshSeriesDetail(series: series, userInitiated: true)
        let afterSeriesRefresh = env.coverRefreshToken
        #expect(afterSeriesRefresh > afterAllRefresh)

        env.reloadFromStore()
        #expect(env.coverRefreshToken == afterSeriesRefresh)
    }

    @Test("Taiyaku cover addresses carry contract width and OPDS URLs remain untouched")
    func testTaiyakuCoverRequestCarriesContractWidth() throws {
        let taiyakuURLs = [
            "https://taiyaku.example/api/works/yotsuba/raw/pages/0/thumb?v=abc%2B1",
            "https://taiyaku.example/api/library/series/42/cover?v=ser1",
            "https://taiyaku.example/api/library/works/yotsuba/cover?v=wrk1",
            "https://taiyaku.example/api/library/works/yotsuba/raw/cover?v=ed1",
            "https://taiyaku.example/subpath/api/library/works/yotsuba/cover?v=sub1",
            "https://taiyaku.example/subpath/api/works/yotsuba/raw/pages/0/thumb?v=sub2",
        ]

        for raw in taiyakuURLs {
            let url = try #require(URL(string: raw))
            let reqDefault = CoverImageRequestBuilder.makeRequest(url: url, authHeader: nil)
            let defaultQuery = try #require(URLComponents(url: reqDefault.url!, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems)
            let defaultW = defaultQuery.first(where: { $0.name == "w" })?.value.flatMap(Int.init)
            #expect(defaultW != nil && TaiyakuTheme.coverLongEdges.contains(defaultW!))
            #expect(defaultQuery.contains(where: { $0.name == "v" }))

            let reqLarge = CoverImageRequestBuilder.makeRequest(url: url, authHeader: nil, targetPixelLongEdge: 720)
            let largeW = URLComponents(url: reqLarge.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "w" })?.value
            #expect(largeW == "768")

            let reqSmall = CoverImageRequestBuilder.makeRequest(url: url, authHeader: nil, targetPixelLongEdge: 180)
            let smallW = URLComponents(url: reqSmall.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "w" })?.value
            #expect(smallW == "256")
        }

        let percentPreserved = CoverImageSizing.requestURL(
            for: URL(string: "https://taiyaku.example/api/works/yotsuba/raw/pages/0/thumb?v=a%2Bb")!,
            targetPixelLongEdge: 500
        )
        #expect(percentPreserved.absoluteString == "https://taiyaku.example/api/works/yotsuba/raw/pages/0/thumb?v=a%2Bb&w=512")

        let opdsURLs = [
            "https://taiyaku.example/opds/v1.2/works/yotsuba/raw/cover",
            "https://taiyaku.example/opds/v1.2/works/yotsuba/raw/cover?v=custom1",
            "https://komga.example/api/v1/books/123/thumbnail",
        ]
        for raw in opdsURLs {
            let url = try #require(URL(string: raw))
            let req = CoverImageRequestBuilder.makeRequest(url: url, authHeader: nil, targetPixelLongEdge: 720)
            #expect(req.url == url)
        }
    }

    // MARK: - Downloaded volume custom cover preference

    @MainActor
    @Test("Downloaded volume prefers custom /api/library/ cover and keeps local thumbnail as fallback")
    func testDownloadedVolumePrefersCustomCover() throws {
        let db = try DatabaseManager.inMemory()
        let tempDir = try makeTempDirectory("cover-custom-pref")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dlStore = DownloadStore(database: db)
        let setupManager = DownloadManager(downloadStore: dlStore, downloadsDirectory: tempDir)
        let archiveURL = setupManager.destinationURL(sourceID: "src", volumeID: "src:work:demo", editionKey: "raw")
        try FileManager.default.createDirectory(at: archiveURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0x50, 0x4B, 0x05, 0x06]).write(to: archiveURL)
        let thumbURL = DownloadManager.thumbnailURL(forArchiveURL: archiveURL)
        try makePNG(width: 120, height: 180).write(to: thumbURL)

        try dlStore.enqueue(
            sourceID: "src",
            volumeID: "src:work:demo",
            editionKey: "raw",
            remoteURL: URL(string: "https://server.example/api/works/demo/raw/download")!
        )
        try dlStore.updateState(
            sourceID: "src",
            volumeID: "src:work:demo",
            editionKey: "raw",
            state: .completed(localPath: archiveURL.path, byteSize: 4)
        )

        let dlManager = DownloadManager(downloadStore: dlStore, downloadsDirectory: tempDir)
        let cache = CoverImageCache(diskDirectory: tempDir.appendingPathComponent("cover-cache", isDirectory: true))
        let env = AppEnvironment(
            database: db,
            downloadManager: dlManager,
            coverCache: cache,
            localStorageDirectory: tempDir.appendingPathComponent("local", isDirectory: true),
            epubCacheDirectory: tempDir.appendingPathComponent("epub", isDirectory: true),
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test")
        )

        let customCoverURL = URL(string: "https://server.example/api/library/works/demo/cover?v=abc123")!
        let builtinCoverURL = URL(string: "https://server.example/api/works/demo/raw/pages/0/thumb?v=abc123")!
        let edition = Edition(
            id: "src:work:demo:raw",
            key: "raw",
            label: "Raw",
            pageCount: 10,
            isDefault: true,
            volumeID: "src:work:demo"
        )
        let customVolume = Volume(
            id: "src:work:demo",
            sourceID: "src",
            seriesID: "src:series:1",
            title: "Demo",
            coverURL: customCoverURL,
            editions: [edition]
        )
        let builtinVolume = Volume(
            id: "src:work:demo",
            sourceID: "src",
            seriesID: "src:series:1",
            title: "Demo",
            coverURL: builtinCoverURL,
            editions: [edition]
        )
        let recordID = DownloadManager.downloadID(sourceID: "src", volumeID: "src:work:demo", editionKey: "raw")
        let record = try #require(dlManager.record(for: recordID))

        #expect(env.preferredCoverURL(for: customVolume) == customCoverURL)
        #expect(env.fallbackCoverURL(for: customVolume) == thumbURL)
        #expect(env.preferredCoverURL(for: record, fallback: customCoverURL) == customCoverURL)
        #expect(env.fallbackCoverURL(for: record, remoteFallback: customCoverURL) == thumbURL)

        #expect(env.preferredCoverURL(for: builtinVolume) == thumbURL)
        #expect(env.fallbackCoverURL(for: builtinVolume) == builtinCoverURL)
        #expect(env.preferredCoverURL(for: record, fallback: builtinCoverURL) == thumbURL)
    }

    // MARK: - Downsampled cover decoding

    @Test("CoverImageDecoder downsamples large images and never upscales small ones")
    func testCoverDecoderBoundsPixelSize() throws {
        let largePNG = try makePNG(width: 2000, height: 3000)
        let decoded = try #require(CoverImageDecoder.decodeCGImage(from: largePNG, maxPixelSize: 450))
        #expect(max(decoded.width, decoded.height) <= 450)
        #expect(decoded.width == 300 && decoded.height == 450)

        let tempDir = try makeTempDirectory("cover-decode-file")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("cover.png")
        try largePNG.write(to: fileURL)
        let decodedFromFile = try #require(CoverImageDecoder.decodeCGImage(fromFileURL: fileURL, maxPixelSize: 180))
        #expect(max(decodedFromFile.width, decodedFromFile.height) <= 180)
        #expect(decodedFromFile.width == 120 && decodedFromFile.height == 180)

        let smallPNG = try makePNG(width: 100, height: 150)
        let decodedSmall = try #require(CoverImageDecoder.decodeCGImage(from: smallPNG, maxPixelSize: 512))
        #expect(decodedSmall.width == 100 && decodedSmall.height == 150)

        let preparedLarge = try #require(CoverImageDecoder.preparedDiskData(from: largePNG))
        let preparedDims = try #require(CoverImageDecoder.probeDimensions(from: preparedLarge))
        #expect(max(preparedDims.width, preparedDims.height) <= CoverImageSizing.maxCoverPixelSize)
        #expect(preparedLarge.count < largePNG.count)

        let preparedSmall = try #require(CoverImageDecoder.preparedDiskData(from: smallPNG))
        #expect(preparedSmall == smallPNG)
    }

    // MARK: - Persistent disk cache under Caches

    @Test("Default disk cache lives under Caches")
    func testDefaultDiskCacheUnderCaches() throws {
        let cachesDir = try #require(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let defaultDir = CoverDiskCache.defaultDirectory()
        #expect(defaultDir.standardizedFileURL.path.hasPrefix(cachesDir.standardizedFileURL.path + "/"))
    }

    @Test("Remote cover persists across relaunch, works offline, and isolates credentials")
    func testDiskCachePersistsOfflineAndIsolatesCredentials() async throws {
        let tempDir = try makeTempDirectory("cover-disk-persist")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let host = "cover-persist-\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let authA = SourceAuthorization(headerValue: "Basic YTpzZWNyZXQ=", sourceURL: baseURL, keepsCookies: true)
        let authB = SourceAuthorization(headerValue: "Basic YjpvdGhlcg==", sourceURL: baseURL, keepsCookies: true)
        let coverPNG = try makePNG(width: 400, height: 600)
        let requestCount = OSAllocatedUnfairLock(initialState: 0)
        let online = OSAllocatedUnfairLock(initialState: true)

        StubCoverURLProtocol.handlers.withLock {
            $0[host] = { _ in
                requestCount.withLock { $0 += 1 }
                guard online.withLock({ $0 }) else { return nil }
                return (200, ["Content-Type": "image/png"], coverPNG)
            }
        }
        defer { _ = StubCoverURLProtocol.handlers.withLock { $0.removeValue(forKey: host) } }

        let session = makeStubSession()
        let firstCache = CoverImageCache(diskDirectory: tempDir)

        var urls: [URL] = []
        for idx in 0..<20 {
            let url = URL(string: "https://\(host)/api/works/vol-\(idx)/raw/pages/0/thumb?v=v1")!
            urls.append(url)
            let result = await firstCache.fetchRemoteCover(
                url: url,
                targetPixelLongEdge: 720,
                authHeader: authA,
                sourceID: "src-a",
                session: session
            )
            guard case .fetched = result else {
                Issue.record("Expected fetched cover for \(url)")
                return
            }
        }
        #expect(requestCount.withLock { $0 } == 20)

        // Simulate relaunch offline with a fresh CoverImageCache on the same directory.
        online.withLock { $0 = false }
        let relaunchedCache = CoverImageCache(diskDirectory: tempDir)
        var offlineHits = 0
        for url in urls {
            if let hit = relaunchedCache.cachedDiskData(
                for: url,
                targetPixelLongEdge: 720,
                authHeader: authA,
                sourceID: "src-a"
            ), hit.isFresh {
                offlineHits += 1
            }
        }
        #expect(offlineHits == 20)
        #expect(requestCount.withLock { $0 } == 20)

        // Smaller rung reuses the already-cached w=768 cover without any network call.
        let smallerHit = relaunchedCache.cachedDiskData(
            for: urls[0],
            targetPixelLongEdge: 180,
            authHeader: authA,
            sourceID: "src-a"
        )
        #expect(smallerHit != nil && smallerHit?.isFresh == true)

        // Different credential or unauthenticated lookup cannot read authA's covers.
        #expect(relaunchedCache.cachedDiskData(for: urls[0], targetPixelLongEdge: 720, authHeader: authB, sourceID: "src-a") == nil)
        #expect(relaunchedCache.cachedDiskData(for: urls[0], targetPixelLongEdge: 720, authHeader: nil, sourceID: "src-a") == nil)
    }

    @Test("Disk cache enforces byte limit via LRU eviction")
    func testDiskCacheEnforcesSizeLimit() throws {
        let tempDir = try makeTempDirectory("cover-disk-lru")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000_000))
        let payload = Data(repeating: 0xAB, count: 4096)
        let disk = CoverDiskCache(
            directory: tempDir,
            limitBytes: 10_000,
            now: { clock.withLock { $0 } }
        )

        let url1 = URL(string: "https://example.test/api/works/1/raw/pages/0/thumb?v=1&w=512")!
        let url2 = URL(string: "https://example.test/api/works/2/raw/pages/0/thumb?v=1&w=512")!
        let url3 = URL(string: "https://example.test/api/works/3/raw/pages/0/thumb?v=1&w=512")!

        disk.store(payload, for: url1, authHeader: nil, sourceID: "s1")
        clock.withLock { $0 = $0.addingTimeInterval(10) }
        disk.store(payload, for: url2, authHeader: nil, sourceID: "s1")
        clock.withLock { $0 = $0.addingTimeInterval(10) }
        // Touch url1 so url2 becomes least recently used.
        #expect(disk.lookup(url: url1, authHeader: nil, sourceID: "s1") != nil)
        clock.withLock { $0 = $0.addingTimeInterval(10) }
        disk.store(payload, for: url3, authHeader: nil, sourceID: "s1")

        #expect(disk.totalBytes() <= 10_000)
        #expect(disk.lookup(url: url2, authHeader: nil, sourceID: "s1") == nil)
        #expect(disk.lookup(url: url1, authHeader: nil, sourceID: "s1") != nil)
        #expect(disk.lookup(url: url3, authHeader: nil, sourceID: "s1") != nil)
    }

    @MainActor
    @Test("Clear Image Cache and source deletion empty disk covers")
    func testClearImageCacheAndDeleteSourceEmptyDiskCache() throws {
        let db = try DatabaseManager.inMemory()
        let tempDir = try makeTempDirectory("cover-delete-source")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = CoverImageCache(diskDirectory: tempDir.appendingPathComponent("covers", isDirectory: true))
        let env = AppEnvironment(
            database: db,
            coverCache: cache,
            localStorageDirectory: tempDir.appendingPathComponent("local", isDirectory: true),
            epubCacheDirectory: tempDir.appendingPathComponent("epub", isDirectory: true),
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test")
        )

        let sourceA = Source(id: "src-a", kind: .taiyaku, name: "A", baseURL: URL(string: "https://a.example")!)
        let sourceB = Source(id: "src-b", kind: .taiyaku, name: "B", baseURL: URL(string: "https://b.example")!)
        try env.catalogStore.upsertSources([sourceA, sourceB])
        env.reloadFromStore()

        let coverA = URL(string: "https://a.example/api/works/1/raw/pages/0/thumb?v=1&w=512")!
        let coverB = URL(string: "https://b.example/api/works/2/raw/pages/0/thumb?v=1&w=512")!
        let authA = env.authHeader(for: sourceA)
        let authB = env.authHeader(for: sourceB)
        let data = try makePNG(width: 200, height: 300)

        cache.diskCache.store(data, for: coverA, authHeader: authA, sourceID: sourceA.id)
        cache.diskCache.store(data, for: coverB, authHeader: authB, sourceID: sourceB.id)
        #expect(cache.diskCache.lookup(url: coverA, authHeader: authA, sourceID: sourceA.id) != nil)
        #expect(cache.diskCache.lookup(url: coverB, authHeader: authB, sourceID: sourceB.id) != nil)

        try env.deleteSource(sourceA)
        #expect(cache.diskCache.lookup(url: coverA, authHeader: authA, sourceID: sourceA.id) == nil)
        #expect(cache.diskCache.lookup(url: coverB, authHeader: authB, sourceID: sourceB.id) != nil)

        env.clearImageCache()
        #expect(cache.diskCache.lookup(url: coverB, authHeader: authB, sourceID: sourceB.id) == nil)
        #expect(cache.diskCache.totalBytes() == 0)
    }

    @Test("Changed versioned cover fetches immediately and stale unversioned cover revalidates")
    func testChangedCoverAndUnversionedRevalidation() async throws {
        let tempDir = try makeTempDirectory("cover-revalidate")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let host = "cover-reval-\(UUID().uuidString.lowercased()).test"
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_700_000_000))
        let pngV1 = try makePNG(width: 200, height: 300, red: 0.9, green: 0.1, blue: 0.1)
        let pngV2 = try makePNG(width: 200, height: 300, red: 0.1, green: 0.9, blue: 0.1)
        let serverState = OSAllocatedUnfairLock(initialState: (etag: "\"e1\"", body: pngV1, ifNoneMatchSeen: [String]()))

        StubCoverURLProtocol.handlers.withLock {
            $0[host] = { request in
                let inm = request.value(forHTTPHeaderField: "If-None-Match")
                return serverState.withLock { state in
                    if let inm { state.ifNoneMatchSeen.append(inm) }
                    if inm == state.etag {
                        return (304, ["ETag": state.etag], Data())
                    }
                    return (200, ["ETag": state.etag, "Content-Type": "image/png"], state.body)
                }
            }
        }
        defer { _ = StubCoverURLProtocol.handlers.withLock { $0.removeValue(forKey: host) } }

        let session = makeStubSession()
        let cache = CoverImageCache(
            diskDirectory: tempDir,
            unversionedFreshnessInterval: 24 * 60 * 60,
            now: { clock.withLock { $0 } }
        )

        // 1. Versioned cover: new ?v= misses immediately and fetches updated artwork.
        let versionedV1 = URL(string: "https://\(host)/api/library/works/demo/cover?v=v1")!
        let versionedV2 = URL(string: "https://\(host)/api/library/works/demo/cover?v=v2")!
        _ = await cache.fetchRemoteCover(url: versionedV1, targetPixelLongEdge: 512, authHeader: nil, sourceID: "s1", session: session)
        #expect(cache.cachedDiskData(for: versionedV1, targetPixelLongEdge: 512, authHeader: nil, sourceID: "s1")?.data == pngV1)
        #expect(cache.cachedDiskData(for: versionedV2, targetPixelLongEdge: 512, authHeader: nil, sourceID: "s1") == nil)

        serverState.withLock { $0.etag = "\"e2\""; $0.body = pngV2 }
        let fetchedV2 = await cache.fetchRemoteCover(url: versionedV2, targetPixelLongEdge: 512, authHeader: nil, sourceID: "s1", session: session)
        guard case let .fetched(dataV2, _) = fetchedV2 else {
            Issue.record("Expected v2 fetch")
            return
        }
        #expect(dataV2 == pngV2)

        // 2. Unversioned OPDS cover: fresh within 24h, stale after 24h -> 304 refreshes TTL, 200 replaces bytes.
        serverState.withLock { $0.etag = "\"opds-1\""; $0.body = pngV1; $0.ifNoneMatchSeen.removeAll() }
        let opdsURL = URL(string: "https://\(host)/opds/v1.2/works/demo/raw/cover")!
        _ = await cache.fetchRemoteCover(url: opdsURL, authHeader: nil, sourceID: "s-opds", session: session)

        let freshHit = try #require(cache.cachedDiskData(for: opdsURL, authHeader: nil, sourceID: "s-opds"))
        #expect(freshHit.isFresh)
        #expect(freshHit.data == pngV1)
        #expect(freshHit.etag == "\"opds-1\"")

        // Advance past 24h -> stale, revalidate gets 304 -> fresh again with same bytes.
        clock.withLock { $0 = $0.addingTimeInterval(25 * 60 * 60) }
        let staleHit = try #require(cache.cachedDiskData(for: opdsURL, authHeader: nil, sourceID: "s-opds"))
        #expect(!staleHit.isFresh)

        let reval304 = await cache.fetchRemoteCover(
            url: opdsURL,
            authHeader: nil,
            sourceID: "s-opds",
            etag: staleHit.etag,
            lastModified: staleHit.lastModified,
            session: session
        )
        guard case .notModified = reval304 else {
            Issue.record("Expected 304 Not Modified")
            return
        }
        #expect(serverState.withLock { $0.ifNoneMatchSeen } == ["\"opds-1\""])
        #expect(cache.cachedDiskData(for: opdsURL, authHeader: nil, sourceID: "s-opds")?.isFresh == true)

        // Advance another 25h and replace cover on server -> 200 updates disk cache.
        clock.withLock { $0 = $0.addingTimeInterval(25 * 60 * 60) }
        serverState.withLock { $0.etag = "\"opds-2\""; $0.body = pngV2 }
        let reval200 = await cache.fetchRemoteCover(
            url: opdsURL,
            authHeader: nil,
            sourceID: "s-opds",
            etag: "\"opds-1\"",
            session: session
        )
        guard case let .fetched(updatedBytes, _) = reval200 else {
            Issue.record("Expected 200 OK with updated cover")
            return
        }
        #expect(updatedBytes == pngV2)
        #expect(cache.cachedDiskData(for: opdsURL, authHeader: nil, sourceID: "s-opds")?.data == pngV2)
    }

    @Test("CoverDiskCache.store under limit does not rescan cache directory on every write")
    func testDiskCacheStoreUnderLimitDoesNotRescanTree() throws {
        let tempDir = try makeTempDirectory("cover-disk-scan-count")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let diskCache = CoverDiskCache(directory: tempDir, limitBytes: 10 * 1024 * 1024)
        let payload = try makePNG(width: 64, height: 96)

        for i in 0..<30 {
            let url = URL(string: "https://example.local/covers/\(i).png?v=1")!
            diskCache.store(payload, for: url, authHeader: nil, sourceID: "src-1")
        }
        #expect(diskCache.directoryScanCount <= 1, "Storing 30 covers under the byte limit must not scan the tree on every write")
    }

    @Test("CoverDiskCache.store at the limit evicts below it and does not rescan cache directory on every write")
    func testDiskCacheStoreAtLimitDoesNotRescanTreeOnEveryWrite() throws {
        let tempDir = try makeTempDirectory("cover-disk-scan-at-limit")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let diskCache = CoverDiskCache(directory: tempDir, limitBytes: 100 * 1024)
        let payload = Data(repeating: 0xAB, count: 1024)

        // The cache fills at about the 98th cover, so some 200 stores land on a full cache. Each eviction
        // frees a tenth of the limit, room for about ten more covers before the next one.
        for i in 0..<300 {
            let url = URL(string: "https://example.local/covers/\(i).png?v=1")!
            diskCache.store(payload, for: url, authHeader: nil, sourceID: "src-1")
        }
        #expect(diskCache.directoryScanCount <= 50, "Storing covers into a full cache must not scan the tree on every write")
        #expect(diskCache.totalBytes() <= 100 * 1024)
    }

    @Test("A cover that nearly fills the limit is kept when it is stored, and one past the limit is not", arguments: [
        (bytes: 9_500, isKept: true), (bytes: 10_500, isKept: false),
    ])
    func testCoverJustStoredIsEvictedOnlyPastTheLimit(bytes: Int, isKept: Bool) throws {
        let tempDir = try makeTempDirectory("cover-disk-newest")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000_000))
        let diskCache = CoverDiskCache(directory: tempDir, limitBytes: 10_000, now: { clock.withLock { $0 } })
        let urls = [1, 2].map { URL(string: "https://example.local/covers/\($0).png?v=1")! }

        diskCache.store(Data(count: 4_000), for: urls[0], authHeader: nil, sourceID: "src-1")
        clock.withLock { $0 = $0.addingTimeInterval(10) }
        diskCache.store(Data(count: bytes), for: urls[1], authHeader: nil, sourceID: "src-1")

        #expect(diskCache.lookup(url: urls[0], authHeader: nil, sourceID: "src-1") == nil)
        #expect((diskCache.lookup(url: urls[1], authHeader: nil, sourceID: "src-1") != nil) == isKept)
    }

    @MainActor
    @Test("Only a change of the image cache limit reaches the cover cache")
    func testOnlyTheLimitPreferenceReachesTheCoverCache() throws {
        let tempDir = try makeTempDirectory("cover-limit-preference")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = CoverImageCache(diskDirectory: tempDir)
        let env = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            coverCache: cache,
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.cover.limit.\(UUID().uuidString)")
        )
        // With its size unknown again, the cache lists its directory as soon as it is given a limit.
        let cover = URL(string: "https://example.local/covers/1.png?v=1")!
        cache.diskCache.store(Data(count: 100), for: cover, authHeader: nil, sourceID: "src-1")
        cache.removeEntries(forSourceID: "src-1")
        let scans = cache.diskCache.directoryScanCount

        env.preferences.pageMatching.toggle()
        #expect(cache.diskCache.directoryScanCount == scans)
        env.preferences.imageCacheLimitMB = env.preferences.imageCacheLimitMB == 256 ? 512 : 256
        #expect(cache.diskCache.directoryScanCount == scans + 1)
    }

    @Test("CoverImageDecoder.preparedDiskData rejects corrupt bytes and CoverDiskCache.removeEntry updates byte accounting")
    func testPreparedDiskDataRejectsTruncatedImageBytes() throws {
        #expect(CoverImageDecoder.preparedDiskData(from: Data("corrupt-cover-bytes".utf8)) == nil)

        let tempDir = try makeTempDirectory("cover-remove-corrupt")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let diskCache = CoverDiskCache(directory: tempDir, limitBytes: 1024 * 1024)
        let url = URL(string: "https://example.local/api/library/works/bad/cover?v=1&w=512")!
        diskCache.store(Data("corrupt".utf8), for: url, authHeader: nil, sourceID: "s1")
        #expect(diskCache.lookup(url: url, authHeader: nil, sourceID: "s1") != nil)
        diskCache.removeEntry(for: url, authHeader: nil, sourceID: "s1")
        #expect(diskCache.lookup(url: url, authHeader: nil, sourceID: "s1") == nil)
        #expect(diskCache.totalBytes() == 0)
    }

    @MainActor
    @Test("Deleting or editing a source preserves sibling sources sharing credentials and clears unauthenticated covers when adding auth")
    func testSourceDeleteAndCredentialEditScopeIsolation() async throws {
        let tempDir = try makeTempDirectory("cover-scope-isolation")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let db = try DatabaseManager.inMemory()
        let coverCache = CoverImageCache(diskDirectory: tempDir.appendingPathComponent("disk", isDirectory: true))
        let suiteName = "taiyaku.cover.scope.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, coverCache: coverCache, userDefaults: defaults)
        await env.storedPathRewrite?.value
        let creds = SourceCredentials.basic(username: "reader", password: "secret")
        let sharedURL = URL(string: "https://shared.example.local")!

        let sourceA = try await env.saveSource(
            kind: .taiyaku,
            name: "Taiyaku A",
            baseURL: sharedURL,
            sourceCredentials: creds,
            replaceCredentials: true
        )
        let sourceB = try await env.saveSource(
            kind: .opds,
            name: "OPDS B",
            baseURL: sharedURL,
            sourceCredentials: creds,
            replaceCredentials: true
        )
        let authA = env.authHeader(for: sourceA)
        let authB = env.authHeader(for: sourceB)
        let coverA = URL(string: "https://shared.example.local/api/library/works/a/cover?v=1")!
        let coverB = URL(string: "https://shared.example.local/opds/b/cover.jpg")!
        let png = try makePNG(width: 120, height: 180)

        coverCache.diskCache.store(png, for: CoverImageSizing.requestURL(for: coverA, targetPixelLongEdge: 256), authHeader: authA, sourceID: sourceA.id)
        coverCache.diskCache.store(png, for: coverB, authHeader: authB, sourceID: sourceB.id)

        // Deleting sourceA must clear sourceA's cover but leave sibling sourceB's cover intact.
        try env.deleteSource(sourceA)
        #expect(coverCache.cachedDiskData(for: coverA, targetPixelLongEdge: 256, authHeader: authA, sourceID: sourceA.id) == nil)
        #expect(coverCache.cachedDiskData(for: coverB, authHeader: authB, sourceID: sourceB.id) != nil)

        // Adding credentials to an unauthenticated OPDS source must clear its previously cached "none" disk covers.
        let unauthOPDS = try await env.saveSource(
            kind: .opds,
            name: "Public OPDS",
            baseURL: URL(string: "https://public.example.local/opds")!,
            sourceCredentials: nil,
            replaceCredentials: true
        )
        let opdsCover = URL(string: "https://public.example.local/covers/1.jpg")!
        coverCache.diskCache.store(png, for: opdsCover, authHeader: nil, sourceID: unauthOPDS.id)
        #expect(coverCache.cachedDiskData(for: opdsCover, authHeader: nil, sourceID: unauthOPDS.id) != nil)

        _ = try await env.saveSource(
            existingID: unauthOPDS.id,
            kind: .opds,
            name: "Public OPDS",
            baseURL: URL(string: "https://public.example.local/opds")!,
            sourceCredentials: .basic(username: "u", password: "p"),
            replaceCredentials: true
        )
        #expect(coverCache.cachedDiskData(for: opdsCover, authHeader: nil, sourceID: unauthOPDS.id) == nil)
    }

    @Test("Revalidating a stale unversioned Taiyaku cover matched via a larger rung refreshes that rung on 304")
    func testRevalidatingStaleLargerRungRefreshesMatchedRung() async throws {
        let tempDir = try makeTempDirectory("cover-stale-rung")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let clock = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1_700_000_000))
        let cache = CoverImageCache(
            diskDirectory: tempDir,
            unversionedFreshnessInterval: 24 * 60 * 60,
            now: { clock.withLock { $0 } }
        )

        let host = "rung-reval-\(UUID().uuidString.lowercased()).local"
        let baseURL = URL(string: "https://\(host)/api/library/works/demo/cover")!
        let png768 = try makePNG(width: 512, height: 768)
        let seen = OSAllocatedUnfairLock(initialState: (urls: [String](), etags: [String]()))

        StubCoverURLProtocol.handlers.withLock { map in
            map[host] = { request in
                let urlStr = request.url?.absoluteString ?? ""
                let inm = request.value(forHTTPHeaderField: "If-None-Match") ?? ""
                seen.withLock { box in
                    box.urls.append(urlStr)
                    box.etags.append(inm)
                }
                if request.url?.query?.contains("w=768") == true, inm == "\"etag-768\"" {
                    return (304, ["ETag": "\"etag-768\""], Data())
                }
                if inm == "\"etag-768\"" {
                    return (304, ["ETag": "\"etag-768\""], Data())
                }
                return (200, ["ETag": "\"etag-768\""], png768)
            }
        }
        defer { _ = StubCoverURLProtocol.handlers.withLock { $0.removeValue(forKey: host) } }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubCoverURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        // Seed w=768 on disk, then age past 24h so it becomes stale.
        _ = await cache.fetchRemoteCover(url: baseURL, targetPixelLongEdge: 768, authHeader: nil, sourceID: "s1", session: session)
        clock.withLock { $0 = $0.addingTimeInterval(25 * 60 * 60) }

        let staleHit = try #require(cache.cachedDiskData(for: baseURL, targetPixelLongEdge: 256, authHeader: nil, sourceID: "s1"))
        #expect(!staleHit.isFresh)
        #expect(staleHit.matchedURL.absoluteString.contains("w=768"))

        seen.withLock { $0 = ([], []) }
        let outcome = await cache.revalidateCover(
            staleHit,
            authHeader: nil,
            sourceID: "s1",
            session: session
        )
        guard case .notModified = outcome else {
            Issue.record("Expected 304 Not Modified")
            return
        }
        let captured = seen.withLock { $0 }
        #expect(captured.urls.first?.contains("w=768") == true, "Revalidation must target the matched w=768 rung")
        #expect(captured.etags == ["\"etag-768\""])
        #expect(cache.cachedDiskData(for: baseURL, targetPixelLongEdge: 256, authHeader: nil, sourceID: "s1")?.isFresh == true)
    }

    @Test("CoverImageSizing.isTaiyakuCustomCoverURL matches only Taiyaku custom cover path shapes")
    func testIsTaiyakuCustomCoverURLRejectsNonTaiyakuLibraryPaths() {
        #expect(CoverImageSizing.isTaiyakuCustomCoverURL(URL(string: "https://tyk.local/api/library/series/42/cover")!))
        #expect(CoverImageSizing.isTaiyakuCustomCoverURL(URL(string: "https://tyk.local/api/library/works/demo/cover")!))
        #expect(CoverImageSizing.isTaiyakuCustomCoverURL(URL(string: "https://tyk.local/api/library/works/demo/raw/cover")!))
        #expect(CoverImageSizing.isTaiyakuCustomCoverURL(URL(string: "https://tyk.local/sub/api/library/works/demo/raw/cover?v=1")!))

        #expect(!CoverImageSizing.isTaiyakuCustomCoverURL(URL(string: "https://opds.local/api/library/1/books/2/cover")!))
        #expect(!CoverImageSizing.isTaiyakuCustomCoverURL(URL(string: "https://opds.local/api/library/series/42/extra/cover")!))
        #expect(!CoverImageSizing.isTaiyakuCustomCoverURL(URL(string: "https://opds.local/api/library/foo/bar/baz")!))
    }

    @Test("CoverDisplayKeyPolicy displays loaded fallback image when primary url is nil")
    func testCoverDisplayKeyPolicyResolvesNilPrimaryWithFallback() {
        let resolvedLoaded = CoverDisplayKeyPolicy.resolveImage(
            hasPrimaryURL: false,
            sizedKey: nil,
            legacyKey: nil,
            fallbackKey: "fallback-key",
            loadedKey: "fallback-key",
            loadedImage: "fallback-img",
            isOfThisCover: true,
            cachedImage: { _ in nil }
        )
        #expect(resolvedLoaded == "fallback-img")

        let resolvedCached = CoverDisplayKeyPolicy.resolveImage(
            hasPrimaryURL: false,
            sizedKey: nil,
            legacyKey: nil,
            fallbackKey: "fallback-key",
            loadedKey: nil,
            loadedImage: nil as String?,
            isOfThisCover: false,
            cachedImage: { $0 == "fallback-key" ? "cached-fallback" : nil }
        )
        #expect(resolvedCached == "cached-fallback")

        // When a primary URL is present, do not short-circuit to the cached fallback before trying primary.
        let primaryPresent = CoverDisplayKeyPolicy.resolveImage(
            hasPrimaryURL: true,
            sizedKey: "primary-key",
            legacyKey: "primary-legacy",
            fallbackKey: "fallback-key",
            loadedKey: nil,
            loadedImage: nil as String?,
            isOfThisCover: false,
            cachedImage: { $0 == "fallback-key" ? "cached-fallback" : nil }
        )
        #expect(primaryPresent == nil)
    }

    /// The view's load mends its state so early that a window seldom shows a wrong choice made here.
    @Test("A loaded picture stands in for its own cover at another size, and never for another cover")
    func testLoadedPictureOfAnotherSizeOrCover() {
        func shown(loadedKey: String, isOfThisCover: Bool, inMemory: [String: String] = [:]) -> String? {
            CoverDisplayKeyPolicy.resolveImage(
                hasPrimaryURL: true,
                sizedKey: "cover|512",
                legacyKey: "cover",
                fallbackKey: "fallback|512",
                loadedKey: loadedKey,
                loadedImage: "loaded",
                isOfThisCover: isOfThisCover,
                cachedImage: { inMemory[$0] }
            )
        }
        #expect(shown(loadedKey: "cover|512", isOfThisCover: true) == "loaded")
        #expect(shown(loadedKey: "cover|256", isOfThisCover: true) == "loaded")
        #expect(shown(loadedKey: "cover|256", isOfThisCover: true, inMemory: ["cover|512": "sharper"]) == "sharper")
        #expect(shown(loadedKey: "other|512", isOfThisCover: false) == nil)
        // The same address with another fallback, whose picture it was.
        #expect(shown(loadedKey: "cover|512", isOfThisCover: false) == nil)
    }

    #if canImport(UIKit)
    @MainActor
    @Test("Local cover is decoded no larger than the next size above the one shown")
    func testLocalCoverDecodedNoLargerThanNextSize() async throws {
        let tempDir = try makeTempDirectory("cover-local-decode")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("large-cover.png")
        try makePNG(width: 2000, height: 3000).write(to: fileURL)

        let cache = CoverImageCache(diskDirectory: tempDir.appendingPathComponent("disk", isDirectory: true))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let view = AuthenticatedCoverImage(url: fileURL, sourceID: "local", title: "Large", cache: cache)
            .frame(width: 150, height: 225)
            .environment(\.displayScale, 2)
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()

        let key = try #require(
            CoverImageCacheKey.sizedCacheKey(url: fileURL, authHeader: nil, sourceID: "local", maxPixelSize: 512)
        )
        var loaded: UIImage?
        for _ in 0..<200 {
            if let img = cache.image(forKey: key) {
                loaded = img
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        window.isHidden = true
        window.rootViewController = nil

        let img = try #require(loaded)
        let pxW = img.cgImage?.width ?? Int(img.size.width * img.scale)
        let pxH = img.cgImage?.height ?? Int(img.size.height * img.scale)
        #expect(max(pxW, pxH) == 512)
    }

    @MainActor
    @Test("Unreachable custom cover falls back to local thumbnail without poisoning disk cache")
    func testUnreachableCustomCoverFallsBackToLocalThumbnail() async throws {
        let tempDir = try makeTempDirectory("cover-custom-fallback")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let localThumb = tempDir.appendingPathComponent("thumb.png")
        try makePNG(width: 300, height: 450, red: 0.2, green: 0.8, blue: 0.3).write(to: localThumb)

        let unreachableCustom = URL(string: "http://127.0.0.1:1/api/library/works/demo/cover?v=v1")!
        let cache = CoverImageCache(diskDirectory: tempDir.appendingPathComponent("disk", isDirectory: true))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let view = AuthenticatedCoverImage(
            url: unreachableCustom,
            fallbackURL: localThumb,
            sourceID: "src-1",
            title: "Demo",
            cache: cache
        )
        .frame(width: 150, height: 225)
        .environment(\.displayScale, 2)
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()

        let fallbackKey = try #require(
            CoverImageCacheKey.sizedCacheKey(url: localThumb, authHeader: nil, sourceID: "src-1", maxPixelSize: 512)
        )
        var fallbackLoaded: UIImage?
        for _ in 0..<200 {
            if let img = cache.image(forKey: fallbackKey) {
                fallbackLoaded = img
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        window.isHidden = true
        window.rootViewController = nil

        #expect(fallbackLoaded != nil)
        #expect(cache.cachedDiskData(for: unreachableCustom, targetPixelLongEdge: 450, authHeader: nil, sourceID: "src-1") == nil)
    }

    @MainActor
    @Test("Remote fallback cover caches in RAM under authHeader and is evicted on credential removal")
    func testRemoteFallbackCoverIsolatesCredentialsInRAM() async throws {
        let tempDir = try makeTempDirectory("cover-remote-fallback-auth")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let brokenLocal = tempDir.appendingPathComponent("broken-thumb.png")
        try Data("not-an-image".utf8).write(to: brokenLocal)

        let remoteFallback = URL(string: "https://auth.example.local/api/works/demo/raw/pages/0/thumb?v=1")!
        let authA = SourceAuthorization(headerValue: "Bearer secret-a", sourceURL: remoteFallback)
        let cache = CoverImageCache(diskDirectory: tempDir.appendingPathComponent("disk", isDirectory: true))
        let png = try makePNG(width: 240, height: 360, red: 0.1, green: 0.9, blue: 0.2)
        cache.diskCache.store(
            png,
            for: CoverImageSizing.requestURL(for: remoteFallback, targetPixelLongEdge: 450),
            authHeader: authA,
            sourceID: "src-a"
        )

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let view = AuthenticatedCoverImage(
            url: brokenLocal,
            fallbackURL: remoteFallback,
            authHeader: authA,
            sourceID: "src-a",
            title: "Auth Fallback",
            cache: cache
        )
        .frame(width: 150, height: 225)
        .environment(\.displayScale, 2)
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()

        let authKey = try #require(
            CoverImageCacheKey.sizedCacheKey(url: remoteFallback, authHeader: authA, sourceID: "src-a", maxPixelSize: 512)
        )
        let unauthKey = try #require(
            CoverImageCacheKey.sizedCacheKey(url: remoteFallback, authHeader: nil, sourceID: "src-a", maxPixelSize: 512)
        )

        var hitAuth: UIImage?
        var hitUnauth: UIImage?
        for _ in 0..<150 {
            hitAuth = cache.image(forKey: authKey)
            hitUnauth = cache.image(forKey: unauthKey)
            if hitAuth != nil || hitUnauth != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        window.isHidden = true
        window.rootViewController = nil

        #expect(hitUnauth == nil, "Remote fallback cover must never be cached in RAM under authHeader: nil")
        #expect(hitAuth != nil, "Remote fallback cover must be cached in RAM under its authHeader")
        cache.removeEntries(forAuthHeader: authA)
        #expect(cache.image(forKey: authKey) == nil)
    }

    @MainActor
    @Test("Corrupt fresh disk entry is evicted and falls back to local thumbnail")
    func testCorruptFreshDiskEntryEvictsAndFallsBack() async throws {
        let tempDir = try makeTempDirectory("cover-corrupt-disk-fallback")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let localThumb = tempDir.appendingPathComponent("thumb.png")
        try makePNG(width: 240, height: 360, red: 0.1, green: 0.9, blue: 0.2).write(to: localThumb)

        let unreachableVersioned = URL(string: "http://127.0.0.1:1/api/library/works/corrupt/cover?v=v1")!
        let cache = CoverImageCache(diskDirectory: tempDir.appendingPathComponent("disk", isDirectory: true))
        let sizedURL = CoverImageSizing.requestURL(for: unreachableVersioned, targetPixelLongEdge: 450)
        cache.diskCache.store(Data("corrupt-bytes".utf8), for: sizedURL, authHeader: nil, sourceID: "src-c")

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let view = AuthenticatedCoverImage(
            url: unreachableVersioned,
            fallbackURL: localThumb,
            sourceID: "src-c",
            title: "Corrupt",
            cache: cache
        )
        .frame(width: 150, height: 225)
        .environment(\.displayScale, 2)
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()

        let fallbackKey = try #require(
            CoverImageCacheKey.sizedCacheKey(url: localThumb, authHeader: nil, sourceID: "src-c", maxPixelSize: 512)
        )
        var fallbackLoaded: UIImage?
        for _ in 0..<150 {
            if let img = cache.image(forKey: fallbackKey) {
                fallbackLoaded = img
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        window.isHidden = true
        window.rootViewController = nil

        #expect(fallbackLoaded != nil, "Corrupt fresh disk entry must fall through to fallbackURL")
        #expect(cache.cachedDiskData(for: unreachableVersioned, targetPixelLongEdge: 450, authHeader: nil, sourceID: "src-c") == nil)
    }

    @MainActor
    @Test("Deleting a source preserves sibling source RAM covers sharing credentials")
    func testDeletingSourcePreservesSiblingRAMCoversSharingAuth() throws {
        let tempDir = try makeTempDirectory("cover-ram-sibling-scope")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = CoverImageCache(diskDirectory: tempDir)
        let origin = URL(string: "https://shared.example.local")!
        let sharedAuth = SourceAuthorization(headerValue: "Bearer shared", sourceURL: origin)
        let png = try makePNG(width: 100, height: 150)
        let img = try #require(UIImage(data: png))

        let keyA = try #require(CoverImageCacheKey.sizedCacheKey(url: origin.appendingPathComponent("a.jpg"), authHeader: sharedAuth, sourceID: "src-a", maxPixelSize: 256))
        let keyB = try #require(CoverImageCacheKey.sizedCacheKey(url: origin.appendingPathComponent("b.jpg"), authHeader: sharedAuth, sourceID: "src-b", maxPixelSize: 256))

        cache.store(img, forKey: keyA, sourceID: "src-a", authHeader: sharedAuth)
        cache.store(img, forKey: keyB, sourceID: "src-b", authHeader: sharedAuth)

        cache.removeEntries(forSourceID: "src-a")
        #expect(cache.image(forKey: keyA) == nil)
        #expect(cache.image(forKey: keyB) != nil, "Sibling source RAM cover sharing auth must survive deleting src-a")

        // Scoped credential removal on src-a must also preserve sibling src-b.
        cache.store(img, forKey: keyA, sourceID: "src-a", authHeader: sharedAuth)
        cache.removeEntries(forSourceID: "src-a", authHeader: sharedAuth)
        #expect(cache.image(forKey: keyA) == nil)
        #expect(cache.image(forKey: keyB) != nil)
    }

    @MainActor
    @Test("AuthenticatedCoverImage renders fallbackURL image when primary url is nil")
    func testNilPrimaryURLWithFallbackURLRendersFallbackImage() async throws {
        let tempDir = try makeTempDirectory("cover-nil-url-fallback")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let greenThumb = tempDir.appendingPathComponent("green.png")
        try makePNG(width: 240, height: 360, red: 0.0, green: 1.0, blue: 0.0).write(to: greenThumb)

        let cache = CoverImageCache(diskDirectory: tempDir.appendingPathComponent("disk", isDirectory: true))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 300))
        let view = AuthenticatedCoverImage(
            url: nil,
            fallbackURL: greenThumb,
            sourceID: "src-nil",
            title: "Fallback Only",
            cache: cache
        )
        .frame(width: 150, height: 225)
        .environment(\.displayScale, 2)
        let host = UIHostingController(rootView: view)
        host.view.frame = window.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()

        let fallbackKey = try #require(
            CoverImageCacheKey.sizedCacheKey(url: greenThumb, authHeader: nil, sourceID: "src-nil", maxPixelSize: 512)
        )
        for _ in 0..<150 {
            if cache.image(forKey: fallbackKey) != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(cache.image(forKey: fallbackKey) != nil)

        var pixel: [UInt8] = [0, 0, 0, 0]
        for _ in 0..<60 {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            let renderer = UIGraphicsImageRenderer(bounds: host.view.bounds)
            let snapshot = renderer.image { rendererContext in
                host.view.layer.render(in: rendererContext.cgContext)
            }
            if let cg = snapshot.cgImage,
               let ctx = CGContext(
                   data: &pixel,
                   width: 1,
                   height: 1,
                   bitsPerComponent: 8,
                   bytesPerRow: 4,
                   space: CGColorSpaceCreateDeviceRGB(),
                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
               )
            {
                ctx.draw(cg, in: CGRect(x: -cg.width / 2, y: -cg.height / 2, width: cg.width, height: cg.height))
                if pixel[1] > 200 && pixel[0] < 60 && pixel[2] < 60 {
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        window.isHidden = true
        window.rootViewController = nil

        #expect(pixel[1] > 200 && pixel[0] < 60 && pixel[2] < 60, "Rendered view must display green fallback image, got RGBA \(pixel)")
    }
    #endif
}
