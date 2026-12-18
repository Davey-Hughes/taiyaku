import ArchiveReader
import CoreGraphics
import CoreModels
import Foundation
import ImageIO
import os
import TaiyakuAPI
import Testing
import UniformTypeIdentifiers
@testable import ReaderEngine

#if canImport(UIKit)
import UIKit
#endif

private final class StubReaderURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (status: Int, headers: [String: String], body: Data)?

    static let handlers = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let handler = Self.handlers.withLock({ $0[host] }),
              let answer = handler(request)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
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

@Suite("Reader Image, Filmstrip and Prefetch Speed Tests", .serialized, .timeLimit(.minutes(5)))
struct ReaderImageSpeedTests {
    private func makePNG(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(gray: 1, alpha: 1)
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

    // MARK: - Filmstrip thumbnail endpoint & SourceAuthorization

    @Test("TaiyakuRemotePageProvider.thumbnailData uses /thumb?w=320 with SourceAuthorization")
    func testTaiyakuThumbnailRouteAndAuthorization() async throws {
        let host = "thumb-route-\(UUID().uuidString.lowercased()).test"
        let png = try makePNG(width: 213, height: 320)
        let captured = OSAllocatedUnfairLock<[(url: URL, auth: String?)]>(initialState: [])

        StubReaderURLProtocol.handlers.withLock {
            $0[host] = { request in
                if let url = request.url {
                    captured.withLock { $0.append((url: url, auth: request.value(forHTTPHeaderField: "Authorization"))) }
                }
                return (200, ["Content-Type": "image/png"], png)
            }
        }
        defer { _ = StubReaderURLProtocol.handlers.withLock { $0.removeValue(forKey: host) } }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubReaderURLProtocol.self]
        let session = URLSession(configuration: config)
        let creds = TaiyakuCredentials.apiKey("tyk_test_secret")
        let client = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/sub")!,
            credentials: creds,
            session: session
        )
        let provider = TaiyakuRemotePageProvider(
            client: client,
            work: "demo-work",
            edition: "raw",
            pageCount: 10,
            longEdge: 2200
        )

        let data = try await provider.thumbnailData(at: 4)
        #expect(data == png)
        let calls = captured.withLock { $0 }
        #expect(calls.count == 1)
        #expect(calls[0].url.absoluteString == "https://\(host)/sub/api/works/demo-work/raw/pages/4/thumb?w=320")
        #expect(calls[0].auth == creds.authorizationHeaderValue)

        // Verify SourceAuthorization does not attach credentials for a foreign origin.
        let foreignURL = URL(string: "https://other.example/api/works/demo-work/raw/pages/4/thumb?w=320")!
        let foreignRequest = client.authorizedRequest(for: foreignURL)
        #expect(foreignRequest.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("PageImageDecoder.downsampleCGImage shrinks full pages and preserves small images")
    func testDownsampleCGImage() throws {
        let largeData = try makePNG(width: 1400, height: 2100)
        let largeImage = try #require(PageImageDecoder.decodeCGImage(from: largeData, maxPixelSize: 2100))
        let thumb = try #require(PageImageDecoder.downsampleCGImage(largeImage, maxPixelSize: 280))
        #expect(max(thumb.width, thumb.height) == 280)
        #expect(thumb.width == 187 && thumb.height == 280)

        let smallData = try makePNG(width: 120, height: 180)
        let smallImage = try #require(PageImageDecoder.decodeCGImage(from: smallData, maxPixelSize: 180))
        let unchanged = try #require(PageImageDecoder.downsampleCGImage(smallImage, maxPixelSize: 280))
        #expect(unchanged.width == 120 && unchanged.height == 180)
    }

    // MARK: - Smallest Image Cache Limit consistency

    @Test("Smallest Image Cache Limit fits full prefetch window and stays consistent with strip limit")
    func testSmallestCacheLimitHoldsWindow() {
        for cacheLimitMB in [128, 256, 512, 1024] {
            let config = PageDecodeConfig(preferences: ReaderPreferences(imageCacheLimitMB: cacheLimitMB))
            let pageBytes = config.maxPixelSize * config.maxPixelSize * 2 / 3 * 4
            let windowPages = 2 * config.prefetchRadius + 1
            #expect(pageBytes * windowPages <= config.memoryBudgetBytes)
            #expect(config.stripByteLimit * windowPages <= config.memoryBudgetBytes)
        }
        let smallest = PageDecodeConfig(preferences: ReaderPreferences(imageCacheLimitMB: 128))
        #expect(smallest.prefetchRadius == 1)
        #expect(smallest.memoryBudgetBytes == 64 * 1024 * 1024)
        #expect(smallest.stripByteLimit == 2560 * 2560 * 2 / 3 * 4)
        #expect(smallest.maxResidentPages == 3)
        // Interior pages at 128 MB already fill the 3-page budget; extra collection-view hints are dropped.
        #expect(smallest.boundedAdditionalPages([7, 8, 9], windowPages: [4, 5, 6], priorityPages: [5], pageCount: 25).isEmpty)
        // Edge page 0 has only 2 pages in window [0, 1], leaving room for at most 1 extra hint.
        #expect(smallest.boundedAdditionalPages([2, 3, 4], windowPages: [0, 1], priorityPages: [0], pageCount: 25) == [2])

        let nextUp = PageDecodeConfig(preferences: ReaderPreferences(imageCacheLimitMB: 256))
        #expect(nextUp.prefetchRadius == 3)
        #expect(nextUp.memoryBudgetBytes == 128 * 1024 * 1024)
    }

    // MARK: - Prefetch concurrency, on-demand priority, and atomic window updates

    @Test("Prefetches wait for active on-demand load, run at most 2 at a time, and never block on-demand")
    func testPrefetchConcurrencyAndPriority() async throws {
        let coordinator = PageLoadCoordinator<String>(maxConcurrentPrefetches: 2)
        let state = OSAllocatedUnfairLock(initialState: (
            activePrefetches: 0,
            maxActivePrefetches: 0,
            started: [Int]()
        ))
        let page30Gate = AsyncStream<Void>.makeStream()
        let prefetchHoldGate = AsyncStream<Void>.makeStream()

        // 1. Start an on-demand load for page 30.
        let onDemand30 = Task {
            try await coordinator.load(key: PageCacheKey(editionKey: "raw", pageIndex: 30)) {
                state.withLock { $0.started.append(30) }
                for await _ in page30Gate.stream { break }
                return "p30"
            }
        }
        try await waitUntil("page 30 started") { state.withLock { $0.started.contains(30) } }

        // 2. Queue 6 prefetches while page 30 is active.
        for page in [31, 29, 32, 28, 33, 27] {
            await coordinator.startPrefetch(key: PageCacheKey(editionKey: "raw", pageIndex: page)) {
                state.withLock {
                    $0.activePrefetches += 1
                    $0.maxActivePrefetches = max($0.maxActivePrefetches, $0.activePrefetches)
                    $0.started.append(page)
                }
                defer { state.withLock { $0.activePrefetches -= 1 } }
                if page == 31 || page == 29 {
                    for await _ in prefetchHoldGate.stream { break }
                } else {
                    try await Task.sleep(for: .milliseconds(25))
                }
                return "p\(page)"
            }
        }

        try await Task.sleep(for: .milliseconds(40))
        let startedWhile30Active = state.withLock { $0.started.filter { $0 != 30 } }
        #expect(startedWhile30Active.isEmpty)

        // 3. Finish page 30 -> exactly 2 nearest prefetches (31, 29) begin.
        page30Gate.continuation.yield()
        page30Gate.continuation.finish()
        _ = try await onDemand30.value

        try await waitUntil("two prefetches active") {
            state.withLock { $0.activePrefetches == 2 }
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(state.withLock { $0.maxActivePrefetches } == 2)
        #expect(Set(state.withLock { $0.started }) == [30, 31, 29])

        // 4. While both prefetch slots are busy, an on-demand load for page 50 starts immediately.
        let onDemand50 = Task {
            try await coordinator.load(key: PageCacheKey(editionKey: "raw", pageIndex: 50)) {
                state.withLock { $0.started.append(50) }
                return "p50"
            }
        }
        let result50 = try await onDemand50.value
        #expect(result50 == "p50")

        // 5. Release the held prefetches -> remaining queued prefetches finish at most 2 at a time.
        prefetchHoldGate.continuation.yield()
        prefetchHoldGate.continuation.finish()
        try await waitUntil("all prefetches complete") {
            let noInFlight = await coordinator.inFlightKeys.isEmpty
            let noPending = await coordinator.pendingPrefetchKeys.isEmpty
            return noInFlight && noPending
        }

        let finalState = state.withLock { $0 }
        #expect(finalState.maxActivePrefetches == 2)
        #expect(Set(finalState.started) == [27, 28, 29, 30, 31, 32, 33, 50])
    }

    @Test("Atomic updatePrefetches ignores stale epochs and leaves no window key lost")
    func testAtomicUpdatePrefetchesWithOverlappingEpochs() async throws {
        let coordinator = PageLoadCoordinator<Int>(maxConcurrentPrefetches: 2)
        let completed = OSAllocatedUnfairLock<Set<Int>>(initialState: [])

        func schedule(epoch: UInt64, center: Int) async {
            let pages = SpreadLayoutCalculator.prefetchPriorityOrder(around: center, pageCount: 20, radius: 3)
            let keys = pages.map { PageCacheKey(editionKey: "raw", pageIndex: $0) }
            await coordinator.updatePrefetches(
                epoch: epoch,
                keepKeys: Set(keys),
                desiredKeys: keys,
                priorityKeys: [PageCacheKey(editionKey: "raw", pageIndex: center)],
                shouldSkip: { key in completed.withLock { $0.contains(key.pageIndex) } },
                makeOperation: { key in
                    {
                        try await Task.sleep(for: .milliseconds(10))
                        return key.pageIndex
                    }
                },
                onComplete: { key, _ in
                    _ = completed.withLock { $0.insert(key.pageIndex) }
                }
            )
        }

        // Deliver epoch 3 before stale epoch 2 arrives.
        await schedule(epoch: 1, center: 12)
        await schedule(epoch: 3, center: 9)
        await schedule(epoch: 2, center: 5)

        try await waitUntil("window around 9 completed") {
            let done = completed.withLock { $0 }
            return (6...12).allSatisfy { done.contains($0) }
        }
        await coordinator.cancelAll()
    }

    @Test("PageLoadCoordinator.updatePrefetches preserves blocksBackgroundPrefetches on active on-demand loads in keepKeys")
    func testUpdatePrefetchesPreservesBlockingOnDemandLoadInKeepKeys() async throws {
        let coordinator = PageLoadCoordinator<Int>(maxConcurrentPrefetches: 2)
        let p1 = PageCacheKey(editionKey: "raw", pageIndex: 1)
        let p2 = PageCacheKey(editionKey: "raw", pageIndex: 2)

        let p1Started = AsyncStream<Void>.makeStream()
        let p1Release = AsyncStream<Void>.makeStream()
        let p2Started = OSAllocatedUnfairLock<Bool>(initialState: false)

        let onDemandTask = Task {
            try await coordinator.load(
                key: p1,
                priority: .userInitiated,
                blocksBackgroundPrefetches: true,
                operation: {
                    p1Started.continuation.yield()
                    p1Started.continuation.finish()
                    for await _ in p1Release.stream { break }
                    return 1
                }
            )
        }
        for await _ in p1Started.stream { break }

        // p1 is in keepKeys (not priorityKeys) while its blocking on-demand waiter is still active.
        await coordinator.updatePrefetches(
            epoch: 1,
            anchorPage: 0,
            keepKeys: [p1, p2],
            desiredKeys: [p2],
            priorityKeys: [],
            makeOperation: { key in
                {
                    if key == p2 {
                        p2Started.withLock { $0 = true }
                    }
                    return key.pageIndex
                }
            }
        )
        try await Task.sleep(for: .milliseconds(50))
        let startedEarly = p2Started.withLock { $0 }
        #expect(!startedEarly, "Background prefetch p2 must stay blocked while on-demand load p1 is active")

        p1Release.continuation.yield()
        p1Release.continuation.finish()
        _ = try await onDemandTask.value

        try await waitUntil("p2 starts after p1 finishes") {
            p2Started.withLock { $0 }
        }
        await coordinator.cancelAll()
    }

    #if canImport(UIKit)
    private final class TrackingPageProvider: PageProvider, @unchecked Sendable {
        let pageCount: Int
        let fullData: Data
        let thumbData: Data
        let pageCalls = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let thumbCalls = OSAllocatedUnfairLock<[Int]>(initialState: [])

        init(pageCount: Int, fullData: Data, thumbData: Data? = nil) {
            self.pageCount = pageCount
            self.fullData = fullData
            self.thumbData = thumbData ?? fullData
        }

        func pageData(at index: Int) async throws -> Data {
            pageCalls.withLock { $0.append(index) }
            return fullData
        }

        func thumbnailData(at index: Int) async throws -> Data {
            thumbCalls.withLock { $0.append(index) }
            return thumbData
        }

        func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { nil }
    }

    @MainActor
    @Test("Filmstrip reuses pages already in PagePrefetchCache and uses thumbnailData for others")
    func testFilmstripReusesCachedPagesAndUsesThumbnailRoute() async throws {
        let fullPNG = try makePNG(width: 1400, height: 2100)
        let smallPNG = try makePNG(width: 213, height: 320)
        let provider = TrackingPageProvider(pageCount: 20, fullData: fullPNG, thumbData: smallPNG)
        let prefetchCache = PagePrefetchCache(notificationCenter: NotificationCenter())

        for page in 7...13 {
            _ = try await prefetchCache.image(for: page, editionKey: "raw", provider: provider)
        }
        #expect(provider.pageCalls.withLock { $0.count } == 7)

        let thumbCache = PageThumbnailCache()
        for page in 7...18 {
            let thumb = try await thumbCache.thumbnail(
                for: page,
                editionKey: "raw",
                provider: provider,
                prefetchCache: prefetchCache
            )
            let pxW = thumb.cgImage?.width ?? Int(thumb.size.width * thumb.scale)
            let pxH = thumb.cgImage?.height ?? Int(thumb.size.height * thumb.scale)
            #expect(max(pxW, pxH) <= ThumbnailDecodeConfig.default.maxPixelSize)
        }

        let fullCalls = provider.pageCalls.withLock { $0 }
        let thumbCalls = provider.thumbCalls.withLock { $0 }
        #expect(fullCalls.count == 7)
        #expect(thumbCalls.sorted() == Array(14...18))
    }

    @MainActor
    @Test("Turning 15 pages one by one at 128 MB Image Cache Limit makes 0 duplicate fetches")
    func testSinglePageTurnsAtSmallestLimitNoRefetch() async throws {
        let png = try makePNG(width: 1700, height: 2560)
        let provider = TrackingPageProvider(pageCount: 25, fullData: png)
        let config = PageDecodeConfig(preferences: ReaderPreferences(imageCacheLimitMB: 128))
        let cache = PagePrefetchCache(config: config, notificationCenter: NotificationCenter())

        for page in 0...15 {
            _ = try await cache.image(for: page, editionKey: "raw", provider: provider)
            await cache.prefetch(around: page, pageCount: 25, editionKey: "raw", provider: provider)
            let lo = max(0, page - config.prefetchRadius)
            let hi = min(24, page + config.prefetchRadius)
            try await waitUntil("prefetch around \(page)") {
                (lo...hi).allSatisfy { cache.cachedImage(editionKey: "raw", pageIndex: $0) != nil }
            }
        }
        let calls = provider.pageCalls.withLock { $0 }
        let unique = Set(calls)
        #expect(calls.count == unique.count)
    }

    @MainActor
    @Test("Turning 15 pages at 128 MB Image Cache Limit with collection-view additionalPages makes 0 duplicate fetches")
    func testSinglePageTurnsAtSmallestLimitWithAdditionalPagesNoRefetch() async throws {
        let png = try makePNG(width: 1700, height: 2560)
        let provider = TrackingPageProvider(pageCount: 25, fullData: png)
        let config = PageDecodeConfig(preferences: ReaderPreferences(imageCacheLimitMB: 128))
        let cache = PagePrefetchCache(config: config, notificationCenter: NotificationCenter())

        for page in 0...15 {
            _ = try await cache.image(for: page, editionKey: "raw", provider: provider)
            let extra = [page + 2, page + 3, page + 4].filter { $0 < 25 }
            await cache.prefetch(
                around: page,
                pageCount: 25,
                editionKey: "raw",
                provider: provider,
                additionalPages: extra
            )
            let lo = max(0, page - config.prefetchRadius)
            let hi = min(24, page + config.prefetchRadius)
            try await waitUntil("prefetch around \(page)") {
                (lo...hi).allSatisfy { cache.cachedImage(editionKey: "raw", pageIndex: $0) != nil }
            }
        }
        let calls = provider.pageCalls.withLock { $0 }
        let unique = Set(calls)
        #expect(calls.count == unique.count, "Unbounded additionalPages at 128 MB limit must not evict active window pages")
    }

    @MainActor
    @Test("PagePrefetchCache loads visible page first, limits prefetches to 2, and never delays on-demand loads")
    func testPagePrefetchCachePriorityAndConcurrency() async throws {
        let png = try makePNG(width: 200, height: 300)
        let state = OSAllocatedUnfairLock(initialState: (
            active: Set<Int>(),
            maxNeighborActive: 0,
            started: [Int](),
            neighborStartedBefore30Done: false,
            page30Done: false
        ))
        let page30Gate = AsyncStream<Void>.makeStream()
        let neighborHoldGate = AsyncStream<Void>.makeStream()

        final class GatedProvider: PageProvider, @unchecked Sendable {
            let pageCount = 60
            let png: Data
            let state: OSAllocatedUnfairLock<(active: Set<Int>, maxNeighborActive: Int, started: [Int], neighborStartedBefore30Done: Bool, page30Done: Bool)>
            let page30Stream: AsyncStream<Void>
            let neighborHoldStream: AsyncStream<Void>

            init(
                png: Data,
                state: OSAllocatedUnfairLock<(active: Set<Int>, maxNeighborActive: Int, started: [Int], neighborStartedBefore30Done: Bool, page30Done: Bool)>,
                page30Stream: AsyncStream<Void>,
                neighborHoldStream: AsyncStream<Void>
            ) {
                self.png = png
                self.state = state
                self.page30Stream = page30Stream
                self.neighborHoldStream = neighborHoldStream
            }

            func pageData(at index: Int) async throws -> Data {
                state.withLock { s in
                    s.started.append(index)
                    s.active.insert(index)
                    if index != 30 && index != 50 {
                        if !s.page30Done { s.neighborStartedBefore30Done = true }
                        let neighborCount = s.active.filter { $0 != 30 && $0 != 50 }.count
                        s.maxNeighborActive = max(s.maxNeighborActive, neighborCount)
                    }
                }
                defer {
                    state.withLock { s in
                        s.active.remove(index)
                        if index == 30 { s.page30Done = true }
                    }
                }
                if index == 30 {
                    for await _ in page30Stream { break }
                } else if index == 31 || index == 29 {
                    for await _ in neighborHoldStream { break }
                } else if index != 50 {
                    try await Task.sleep(for: .milliseconds(25))
                }
                return png
            }

            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { nil }
        }

        let provider = GatedProvider(
            png: png,
            state: state,
            page30Stream: page30Gate.stream,
            neighborHoldStream: neighborHoldGate.stream
        )
        let cache = PagePrefetchCache(notificationCenter: NotificationCenter())

        // Even if prefetch runs before cellForItemAt, page 30 starts alone first.
        await cache.prefetch(around: 30, pageCount: 60, editionKey: "raw", provider: provider)
        try await waitUntil("page 30 active") { state.withLock { $0.active.contains(30) } }
        try await Task.sleep(for: .milliseconds(40))
        #expect(state.withLock { $0.started } == [30])
        #expect(state.withLock { !$0.neighborStartedBefore30Done })

        // Release page 30 -> 31 and 29 start (2 at a time).
        page30Gate.continuation.yield()
        page30Gate.continuation.finish()
        try await waitUntil("two neighbors active") {
            state.withLock { $0.active.contains(31) && $0.active.contains(29) }
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(state.withLock { $0.maxNeighborActive } == 2)

        // Request page 50 on demand while 31 and 29 are held -> finishes immediately without waiting.
        let image50 = try await cache.image(for: 50, editionKey: "raw", provider: provider)
        #expect(image50.cgImage != nil)

        neighborHoldGate.continuation.yield()
        neighborHoldGate.continuation.finish()
        try await waitUntil("all window pages cached") {
            (27...33).allSatisfy { cache.cachedImage(editionKey: "raw", pageIndex: $0) != nil }
        }
        let summary = state.withLock { $0 }
        #expect(!summary.neighborStartedBefore30Done)
        #expect(summary.maxNeighborActive <= 2)
    }

    private final class QuickTurnProvider: PageProvider, @unchecked Sendable {
        let pageCount = 20
        let fittedLongEdge: Int? = 220
        let fitted: Data
        let whole: Data
        let log = OSAllocatedUnfairLock<[String]>(initialState: [])

        @MainActor init() {
            func png(_ size: CGSize) -> Data {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = true
                return UIGraphicsImageRenderer(size: size, format: format).pngData {
                    UIColor.white.setFill()
                    $0.fill(CGRect(origin: .zero, size: size))
                }
            }
            fitted = png(CGSize(width: 15, height: 220))
            whole = png(CGSize(width: 80, height: 1200))
        }

        func pageData(at index: Int) async throws -> Data {
            log.withLock { $0.append("\(index)w") }
            try await Task.sleep(for: .milliseconds(15))
            return fitted
        }

        func originalPageData(at index: Int) async throws -> Data {
            log.withLock { $0.append("\(index)") }
            try await Task.sleep(for: .milliseconds(15))
            return whole
        }

        func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { nil }
    }

    @MainActor
    @Test("Quick turns leave nothing unasked across all layout modes and gaps", arguments: 0..<8)
    func testQuickTurnsLeaveNothingUnasked(lane: Int) async throws {
        var lostPages = 0
        var lostStrips = 0
        var sample = ""
        for mode in [PageLayoutMode.single, .doubleSpread, .vertical] {
            for gap in [0, 5] {
                for _ in 0..<12 {
                    let provider = QuickTurnProvider()
                    let raw = Edition(id: "v1:raw", key: "raw", label: "Raw", pageCount: 20, isDefault: true, volumeID: "v1")
                    let cache = PagePrefetchCache(notificationCenter: NotificationCenter())
                    let controller = MangaReaderViewController(
                        volume: Volume(id: "v1", sourceID: "s1", seriesID: "r", title: "V", editions: [raw]),
                        editions: [raw],
                        initialEditionKey: "raw",
                        initialPage: 2,
                        preferences: ReaderPreferences(readingDirection: .ltr, layoutMode: mode),
                        providerFactory: { _ in provider },
                        prefetchCache: cache
                    )
                    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
                    window.rootViewController = controller
                    window.makeKeyAndVisible()
                    controller.view.layoutIfNeeded()
                    try await Task.sleep(for: .milliseconds(30))
                    for page in [12, 5, 9] {
                        controller.jumpToPage(page)
                        window.layoutIfNeeded()
                        if gap > 0 { try await Task.sleep(for: .milliseconds(gap)) }
                    }
                    func missingPages() -> [Int] { (6...12).filter { cache.cachedImage(editionKey: "raw", pageIndex: $0) == nil } }
                    func missingStrips() -> [Int] { (9...12).filter { cache.cachedStrip(editionKey: "raw", pageIndex: $0) == nil } }
                    for _ in 0..<250 where !missingPages().isEmpty || !missingStrips().isEmpty {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    let p = missingPages()
                    let s = missingStrips()
                    if !p.isEmpty { lostPages += 1 }
                    if p.isEmpty, !s.isEmpty { lostStrips += 1 }
                    if (!p.isEmpty || !s.isEmpty), sample.isEmpty {
                        sample = "lane \(lane) \(mode) gap \(gap): no page \(p) no strip \(s)"
                    }
                    controller.cancelAllWork()
                    window.isHidden = true
                    window.rootViewController = nil
                }
            }
        }
        #expect(lostPages == 0 && lostStrips == 0, "Lost pages \(lostPages)/72 strips \(lostStrips)/72 \(sample)")
    }
    #endif
}
