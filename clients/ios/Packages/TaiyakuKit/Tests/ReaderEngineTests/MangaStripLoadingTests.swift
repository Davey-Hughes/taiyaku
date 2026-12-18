#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
@testable import ReaderEngine

/// A long strip is shown as the server fits it, too narrow to read, until its original page takes over.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MangaStripLoadingTests {
    private nonisolated static let strip = CGSize(width: 80, height: 1200)
    private nonisolated static let page = CGSize(width: 80, height: 120)
    private nonisolated static let longStrip = CGSize(width: 800, height: 12000)

    private func config(cacheLimitMB: Int) -> PageDecodeConfig {
        PageDecodeConfig(preferences: ReaderPreferences(imageCacheLimitMB: cacheLimitMB))
    }

    private func width(of page: Int, in reader: Reader) -> CGFloat? {
        reader.images(of: page).first?.size.width
    }

    // MARK: - From the fitted page to the original

    @Test func aStripIsShownFittedAndSharpensWhereItIs() async throws {
        let sizes = Array(repeating: Self.strip, count: 20)
        let server = PageServer(sizes: sizes, heldOriginals: Set(0..<20))
        let reader = try await Reader(pages: sizes, initialPage: 5, server: server)
        let fitted = PageServer.fitted(Self.strip)
        let height = reader.collectionView.bounds.width * fitted.height / fitted.width
        try await reader.wait { reader in
            width(of: 5, in: reader) == 15 && (2...8).allSatisfy { abs(reader.height(of: $0) - height) < 1 }
        }
        reader.scroll(by: 1000)
        let offset = reader.offset
        let contentHeight = reader.collectionView.contentSize.height

        server.releaseOriginals([5])
        try await reader.wait { width(of: 5, in: $0) == 80 }
        reader.collectionView.setNeedsLayout()
        reader.collectionView.layoutIfNeeded()
        #expect(reader.offset == offset)
        #expect(reader.collectionView.contentSize.height == contentHeight)
        #expect(reader.page == 5)
        #expect(reader.savedPages == [])
    }

    @Test func aStripSharpensUnderAReaderWhoHasZoomedIn() async throws {
        let sizes = Array(repeating: Self.strip, count: 20)
        let server = PageServer(sizes: sizes, heldOriginals: Set(0..<20))
        let reader = try await Reader(pages: sizes, initialPage: 5, layoutMode: .single, server: server)
        try await reader.wait { width(of: 5, in: $0) == 15 }
        let cell = try #require(reader.collectionView.visibleCells.first)
        let zoomView = try #require(cell.contentView.subviews.compactMap { $0 as? UIScrollView }.first)
        zoomView.setZoomScale(3, animated: false)
        zoomView.contentOffset = CGPoint(x: 400, y: 900)

        server.releaseOriginals([5])
        try await reader.wait { width(of: 5, in: $0) == 80 }
        cell.layoutIfNeeded()
        #expect(zoomView.zoomScale == 3)
        #expect(zoomView.contentOffset == CGPoint(x: 400, y: 900))
    }

    @Test func originalsComeOneAtATimeInReadingOrder() async throws {
        let sizes = Array(repeating: Self.strip, count: 20)
        let server = PageServer(sizes: sizes, heldOriginals: Set(0..<20))
        let reader = try await Reader(
            pages: sizes,
            initialPage: 5,
            // A memory warning another suite posts would drop the strips off screen, which are then asked for again.
            cache: PagePrefetchCache(notificationCenter: NotificationCenter()),
            server: server
        )
        try await reader.wait { width(of: 5, in: $0) == 15 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.originalsRequested == [5])

        server.releaseOriginals(Set(0..<20))
        try await reader.wait { _ in server.originalsRequested.count >= 4 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.originalsRequested == [5, 6, 7, 8])
        #expect(server.mostOriginalsLoadingAtOnce == 1)
    }

    @Test(arguments: [PageLayoutMode.vertical, .single])
    func aPageTheReaderHasLeftGivesUpItsTurn(mode: PageLayoutMode) async throws {
        let sizes = Array(repeating: Self.strip, count: 20)
        let server = PageServer(sizes: sizes, heldOriginals: Set(0..<20))
        let reader = try await Reader(pages: sizes, initialPage: 5, layoutMode: mode, server: server)
        try await reader.wait { _ in server.originalsRequested == [5] }

        reader.controller.jumpToPage(9)
        reader.collectionView.layoutIfNeeded()
        try await reader.wait { _ in server.originalsRequested.count == 2 }
        #expect(server.originalsRequested == [5, 9])
        try await reader.wait { _ in server.abandonedRequests.contains("5") }
        server.releaseOriginals([9])
        try await reader.wait { width(of: 9, in: $0) == 80 }
    }

    // MARK: - Originals that cannot be had

    @Test func aFailedOriginalLeavesTheFittedPage() async throws {
        let sizes = Array(repeating: Self.strip, count: 40)
        let server = PageServer(sizes: sizes)
        server.failOriginals(of: Set(0..<40))
        let reader = try await Reader(pages: sizes, initialPage: 5, server: server)
        try await reader.wait { $0.display(of: 5) != .spinner }
        for page in [6, 7, 6, 5, 6, 7, 6, 7] {
            try await turn(reader, to: page)
            #expect(reader.display(of: page) == .image)
        }

        // Asked for again once the reader has been away, however often it failed.
        server.failOriginals(of: [])
        try await turn(reader, to: 25)
        try await reader.wait { width(of: 25, in: $0) == 80 }
        try await turn(reader, to: 6)
        try await reader.wait { width(of: 6, in: $0) == 80 }
    }

    /// Turns to a page and gives it time to ask for what it needs.
    private func turn(_ reader: Reader, to page: Int) async throws {
        reader.controller.jumpToPage(page)
        reader.collectionView.layoutIfNeeded()
        try await reader.wait("page \(page) had loaded") { $0.display(of: page) != .spinner }
        try await Task.sleep(for: .milliseconds(100))
    }

    /// Waits until the server has answered all it is asked for. One still to fail when the server is mended
    /// would succeed, and one the reader turns away from is given up and has not failed.
    private func waitForAnswers(from server: PageServer) async throws {
        var requests: [String]
        repeat {
            requests = server.requests
            try await waitUntil("the server had answered") { server.isIdle }
            // The cache hears of it a moment later, and may ask for more.
            try await Task.sleep(for: .milliseconds(100))
        } while server.requests != requests
    }

    @Test(arguments: [PageLayoutMode.vertical, .single])
    func anOriginalThatFailedIsAskedForAgainWhenTheReaderComesBack(mode: PageLayoutMode) async throws {
        // The volume ends where the prefetch window of page 10 does. Turning to page 11 would load another page
        // otherwise, and the answer to that is a reason to ask again too.
        let sizes = Array(repeating: Self.strip, count: 14)
        let server = PageServer(sizes: sizes)
        server.failOriginals(of: Set(0..<14))
        let reader = try await Reader(pages: sizes, initialPage: 10, layoutMode: mode, server: server)
        try await reader.wait { _ in server.originalsRequested.contains(10) }
        try await waitForAnswers(from: server)
        try await turn(reader, to: 11)
        try await waitForAnswers(from: server)
        #expect(width(of: 11, in: reader) == 15)

        server.failOriginals(of: [])
        try await turn(reader, to: 10)
        try await reader.wait("page 10 was sharp") { width(of: 10, in: $0) == 80 }
    }

    /// Nothing else is asked for here that could say whether the server can be reached. The second time, page
    /// 10 is in view all along and becomes the reader's own.
    @Test(arguments: [[[10], [11], [10]], [[9, 10], [10, 9]]])
    func comingToAStripIsReasonEnoughToAskAgain(pagesOnScreen: [[Int]]) async throws {
        let server = PageServer(sizes: Array(repeating: Self.strip, count: 40))
        let provider = server.provider()
        let cache = PagePrefetchCache(notificationCenter: NotificationCenter())
        server.failOriginals(of: Set(0..<40))
        for page in 9...10 { try await cache.load(page, from: provider) }
        for pages in pagesOnScreen.dropLast() {
            await cache.setPagesOnScreen(pages, pageCount: 40, editionKey: "raw", provider: provider)
            try await waitUntil("the original of page 10 had failed") {
                server.originalsRequested.contains(10) && server.isIdle
            }
            // The cache hears of it a moment after the server has answered.
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(server.originalsRequested.count { $0 == 10 } == 1)

        server.failOriginals(of: [])
        try await Task.sleep(for: .milliseconds(100))
        #expect(cache.cachedStrip(editionKey: "raw", pageIndex: 10) == nil)
        await cache.setPagesOnScreen(pagesOnScreen.last!, pageCount: 40, editionKey: "raw", provider: provider)
        try await waitUntil("page 10 was sharp") { cache.cachedStrip(editionKey: "raw", pageIndex: 10) != nil }
    }

    /// Nothing but the answer to another request says that the server can be reached again.
    @Test func anOriginalThatFailedIsAskedForAgainOnceTheServerAnswers() async throws {
        let server = PageServer(sizes: Array(repeating: Self.strip, count: 40))
        let provider = server.provider()
        let cache = PagePrefetchCache(notificationCenter: NotificationCenter())
        server.failOriginals(of: Set(0..<40))
        await cache.setPagesOnScreen([10], pageCount: 40, editionKey: "raw", provider: provider)
        try await cache.load(10, from: provider)
        try await waitUntil("the original of page 10 was asked for") { server.originalsRequested == [10] }
        try await waitForAnswers(from: server)

        server.failOriginals(of: [])
        try await cache.load(20, from: provider)
        try await waitUntil("page 10 was sharp") { cache.cachedStrip(editionKey: "raw", pageIndex: 10) != nil }
    }

    /// One whose file is broken must not cost a request with every turn, nor keep others from being fetched.
    @Test(arguments: [PageLayoutMode.vertical, .single, .doubleSpread])
    func aBrokenOriginalIsGivenUp(mode: PageLayoutMode) async throws {
        let sizes = Array(repeating: Self.strip, count: 40)
        let server = PageServer(sizes: sizes)
        server.failOriginals(of: [11])
        let reader = try await Reader(
            pages: sizes,
            initialPage: 9,
            layoutMode: mode,
            // A memory warning another suite posts would have strips asked for again.
            cache: PagePrefetchCache(notificationCenter: NotificationCenter()),
            server: server
        )
        func waitForStrips(_ pages: [Int]) async throws {
            for page in pages {
                try await waitUntil("page \(page) was sharp") {
                    reader.cache.cachedStrip(editionKey: "raw", pageIndex: page) != nil
                }
            }
        }
        try await waitForStrips([9, 10])
        try await turn(reader, to: 11)
        #expect(reader.display(of: 11) == .image)
        try await turn(reader, to: 13)
        try await waitForStrips([13, 14, 15])

        // How many turns use up the tries depends on how soon the server answers.
        var requests: [Int]
        var rounds = 0
        repeat {
            try #require(rounds < 10, "Page 11 was still asked for after \(rounds) rounds")
            rounds += 1
            requests = server.originalsRequested
            for _ in 0..<StripRecord.retriesPerReason + 1 {
                for page in [11, 9] {
                    try await turn(reader, to: page)
                    // Turning on sooner gives the request up, and one given up does not count as a try.
                    try await waitUntil("the server had answered") { server.isIdle }
                }
            }
        } while server.originalsRequested != requests
        for page in [9, 10, 13, 14, 15] {
            #expect(requests.count { $0 == page } == 1)
        }
    }

    /// The other half of the spread shows that the server is there, so the strips after it are not held up.
    @Test func aBrokenOriginalDoesNotKeepTheNextOnesFromBeingFetchedAhead() async throws {
        let sizes = Array(repeating: Self.strip, count: 40)
        let server = PageServer(sizes: sizes)
        server.failOriginals(of: [11])
        let reader = try await Reader(pages: sizes, initialPage: 11, layoutMode: .doubleSpread, server: server)
        #expect(reader.controller.currentSnapshot.slots.contains(.pair(leading: 11, trailing: 12)))
        try await waitUntil("pages 13 and 14 were sharp") {
            [13, 14].allSatisfy { reader.cache.cachedStrip(editionKey: "raw", pageIndex: $0) != nil }
        }
        #expect(width(of: 11, in: reader) != nil)
    }

    /// The system ends the connections of an app it suspends, which the app may learn of only on return.
    @Test(arguments: [true, false])
    func anOriginalLostWhileTheAppWasAwayIsAskedForAgain(isStillUnderWay: Bool) async throws {
        let sizes = Array(repeating: Self.strip, count: 40)
        // The answer to one of those after it would be a reason to ask for page 10 again too.
        let server = PageServer(sizes: sizes, heldOriginals: Set(10...13))
        server.failOriginalOnce(of: 10)
        let reader = try await Reader(pages: sizes, initialPage: 10, server: server)
        try await reader.wait { _ in server.originalsRequested == [10] }
        // Until then the answer to another request would be a reason too.
        try await reader.wait("the pages around had loaded") { reader in
            (7...13).allSatisfy { reader.cache.cachedPage(editionKey: "raw", pageIndex: $0) != nil }
        }
        if !isStillUnderWay {
            server.releaseOriginals([10])
            try await Task.sleep(for: .milliseconds(200))
            #expect(width(of: 10, in: reader) == 15)
        }
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: UIApplication.shared)
        try await Task.sleep(for: .milliseconds(50))
        server.releaseOriginals([10])

        try await reader.wait("page 10 was sharp") { width(of: 10, in: $0) == 80 }
        #expect(server.originalsRequested.count { $0 == 10 } == 2)
    }

    // MARK: - Beside a page that failed

    @Test(arguments: [
        (PageLayoutMode.single, ReadingDirection.ltr),
        (.doubleSpread, .ltr),
        (.doubleSpread, .rtl),
        (.vertical, .ltr),
    ])
    func aStripSharpensBesideAPageThatFailed(mode: PageLayoutMode, direction: ReadingDirection) async throws {
        let sizes = Array(repeating: Self.strip, count: 20)
        let server = PageServer(sizes: sizes)
        server.fail([5])
        let reader = try await Reader(
            pages: sizes,
            initialPage: 5,
            layoutMode: mode,
            readingDirection: direction,
            server: server
        )
        try await waitUntil("page 6 was sharp") { reader.cache.cachedStrip(editionKey: "raw", pageIndex: 6) != nil }
        if mode != .single {
            try await reader.wait("page 6 showed so") { width(of: 6, in: $0) == 80 }
        }
        try await waitUntil("the pages ahead were sharp") {
            [7, 8].allSatisfy { reader.cache.cachedStrip(editionKey: "raw", pageIndex: $0) != nil }
        }
    }

    /// The reader left before the page had loaded, which says nothing about whether it will.
    @Test func aPageWhoseLoadWasGivenUpIsStillWaitedFor() async throws {
        let server = PageServer(sizes: Array(repeating: Self.strip, count: 20))
        let provider = server.provider()
        let cache = PagePrefetchCache(notificationCenter: NotificationCenter())
        server.setFittedHeld(true)
        let load = Task { try await cache.image(for: 10, editionKey: "raw", provider: provider) }
        try await waitUntil("page 10 was asked for") { server.requests == ["10w"] }
        load.cancel()
        _ = try await outcome(of: load, "the load was given up")
        try await waitUntil("the request was too") { server.abandonedRequests == ["10w"] }

        server.setFittedHeld(false)
        try await cache.load(11, from: provider)
        await cache.setPagesOnScreen([10, 11], pageCount: 20, editionKey: "raw", provider: provider)
        try await Task.sleep(for: .milliseconds(100))
        #expect(server.originalsRequested == [])
        try await cache.load(10, from: provider)
        try await waitUntil("the originals were asked for") { server.originalsRequested.count >= 2 }
        #expect(server.originalsRequested.prefix(2) == [10, 11])
    }

    /// The failed page is further on here, and the strip after it is fetched ahead all the same.
    @Test func aStripBehindAPageThatFailedIsFetchedAhead() async throws {
        let sizes = Array(repeating: Self.strip, count: 20)
        let server = PageServer(sizes: sizes)
        server.fail([6])
        let reader = try await Reader(pages: sizes, initialPage: 5, layoutMode: .single, server: server)
        try await waitUntil("page 7 was sharp") { reader.cache.cachedStrip(editionKey: "raw", pageIndex: 7) != nil }
        #expect(server.originalsRequested.prefix(2) == [5, 7])
    }

    // MARK: - What is fetched

    private struct WeakImage {
        weak var image: UIImage?
    }

    /// The smallest limit holds three decoded strips, the largest seven.
    @Test(arguments: [(128, 536), (512, 744)])
    func aStripIsFetchedOnceWhileTheReaderStaysNear(cacheLimitMB: Int, width: CGFloat) async throws {
        let decodeConfig = config(cacheLimitMB: cacheLimitMB)
        let radius = decodeConfig.prefetchRadius
        let reader = try await Reader(
            pages: Array(repeating: Self.longStrip, count: 30),
            initialPage: 5,
            // Memory warnings other suites post would empty it.
            cache: PagePrefetchCache(config: decodeConfig, notificationCenter: NotificationCenter())
        )
        var strips: [Int: WeakImage] = [:]
        func turn(to page: Int) async throws {
            reader.controller.jumpToPage(page)
            reader.collectionView.layoutIfNeeded()
            try await reader.wait { self.width(of: page, in: $0) == width }
            strips[page] = WeakImage(image: reader.images(of: page).first)
            // Turning on sooner gives up pages at the edge of the prefetch window, which are asked for again.
            try await reader.wait { reader in
                (page - radius...page + radius).allSatisfy { reader.cache.cachedImage(editionKey: "raw", pageIndex: $0) != nil }
            }
        }
        for page in Array(5...15) + [14, 13, 14, 15, 14, 13] { try await turn(to: page) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(reader.provider.requestLog.sorted() == Array((5 - radius)...(15 + radius)))

        // A cell waiting for reuse must not hold on to what the cache has let go of.
        try await turn(to: 26)
        try await Task.sleep(for: .milliseconds(300))
        #expect(strips.filter { $0.value.image != nil }.keys.sorted() == [26])
    }

    /// The strips leave the other pages little memory, and more of those come in than fit.
    @Test func theNarrowPagesNearTheReaderOutlastOthers() async throws {
        let decodeConfig = config(cacheLimitMB: 128)
        let radius = decodeConfig.prefetchRadius
        let near = (10 - radius)...(10 + radius)
        let provider = StripProvider(sizes: Array(repeating: Self.longStrip, count: 40))
        let cache = PagePrefetchCache(config: decodeConfig, notificationCenter: NotificationCenter())
        await cache.setPagesOnScreen([10], pageCount: 40, editionKey: "raw", provider: provider)
        for page in Array(near) + Array(20..<40) {
            try await cache.load(page, from: provider)
        }
        #expect(near.allSatisfy { cache.cachedPage(editionKey: "raw", pageIndex: $0) != nil })
        #expect(!(20..<40).allSatisfy { cache.cachedPage(editionKey: "raw", pageIndex: $0) != nil })
    }

    @Test func stripsTakeTheirMemoryFromThePagesKept() async throws {
        let config = config(cacheLimitMB: 128)
        let sizes = Array(repeating: CGSize(width: 1700, height: 2560), count: 7)
            + Array(repeating: Self.longStrip, count: 7)
        let provider = StripProvider(sizes: sizes)
        let cache = PagePrefetchCache(config: config, notificationCenter: NotificationCenter())
        for page in 0..<7 { try await cache.load(page, from: provider) }
        await cache.setPagesOnScreen([10], pageCount: 14, editionKey: "raw", provider: provider)
        await cache.prefetch(around: 10, pageCount: 14, editionKey: "raw", provider: provider)
        for page in 10...11 {
            for _ in 0..<250 where cache.cachedStrip(editionKey: "raw", pageIndex: page) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await Task.sleep(for: .milliseconds(500))

        let images = (0..<14).flatMap { page in
            [
                cache.cachedPage(editionKey: "raw", pageIndex: page),
                cache.cachedStrip(editionKey: "raw", pageIndex: page),
            ].compactMap { $0?.cgImage }
        }
        #expect(cache.cachedStrip(editionKey: "raw", pageIndex: 11) != nil)
        #expect(images.reduce(0) { $0 + $1.bytesPerRow * $1.height } <= config.memoryBudgetBytes)
    }

    @Test func onlyStripsAreFetchedWholeAndAReturnTakesOneRequest() async throws {
        let sizes = (0..<40).map { $0.isMultiple(of: 2) ? Self.strip : Self.page }
        let server = PageServer(sizes: sizes)
        let reader = try await Reader(
            pages: sizes,
            initialPage: 10,
            layoutMode: .single,
            // A memory warning another suite posts would have strips asked for again.
            cache: PagePrefetchCache(notificationCenter: NotificationCenter()),
            server: server
        )
        for page in 10...16 {
            reader.controller.jumpToPage(page)
            reader.collectionView.layoutIfNeeded()
            // On to the next page only once this one's neighbours are asked for, or some never would be.
            try await reader.wait { reader in
                width(of: page, in: reader) == 80
                    && (page - 3...page + 3).allSatisfy { server.requests.contains("\($0)w") }
            }
        }
        #expect(server.originalsRequested.allSatisfy { $0.isMultiple(of: 2) })
        #expect(server.originalsRequested.count == Set(server.originalsRequested).count)
        let fitted = server.requests.filter { $0.hasSuffix("w") }
        #expect(Set(fitted) == Set((7...19).map { "\($0)w" }))
        #expect(fitted.count == 13)

        // The page it was shown as is still at hand. The cache lets go of the strips left behind before it
        // asks for the next one ahead.
        reader.controller.jumpToPage(37)
        reader.collectionView.layoutIfNeeded()
        try await reader.wait { _ in server.originalsRequested.contains(38) }
        let requestsBefore = server.requests.count
        reader.controller.jumpToPage(12)
        reader.collectionView.layoutIfNeeded()
        #expect(reader.display(of: 12) == .image)
        try await reader.wait { _ in server.requests.dropFirst(requestsBefore).contains("12") }
        #expect(!server.requests.dropFirst(requestsBefore).contains("12w"))
    }

    /// The original does not wait for the fitted page of a strip met before, and shows without it.
    @Test func aStripMetBeforeIsKnownOnReturn() async throws {
        let sizes = Array(repeating: Self.strip, count: 40)
        let server = PageServer(sizes: sizes)
        let reader = try await Reader(pages: sizes, initialPage: 5, server: server)
        try await reader.wait { width(of: 5, in: $0) == 80 }
        let height = reader.height(of: 5)
        reader.controller.jumpToPage(30)
        reader.collectionView.layoutIfNeeded()
        try await reader.wait { width(of: 30, in: $0) == 80 }
        await reader.cache.clearAll()

        server.setFittedHeld(true)
        reader.controller.jumpToPage(5)
        reader.collectionView.layoutIfNeeded()
        try await reader.wait { width(of: 5, in: $0) == 80 }
        #expect(reader.display(of: 5) == .image)
        // The fitted page is rounded to whole pixels, so the two differ in shape.
        reader.collectionView.collectionViewLayout.invalidateLayout()
        reader.collectionView.layoutIfNeeded()
        #expect(reader.height(of: 5) == height)

        // Nor does the fitted page take its place again.
        server.setFittedHeld(false)
        for _ in 0..<250 where reader.cache.cachedPage(editionKey: "raw", pageIndex: 5) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(width(of: 5, in: reader) == 80)
    }

    @Test func aStripThatComesInWhileOffScreenShowsOnReturn() async throws {
        let sizes = Array(repeating: Self.strip, count: 20)
        let server = PageServer(sizes: sizes, heldOriginals: Set(0..<20))
        let reader = try await Reader(pages: sizes, initialPage: 6, layoutMode: .single, server: server)
        try await reader.wait { width(of: 6, in: $0) == 15 }
        reader.step(.backward)
        server.releaseOriginals([5, 6])
        for _ in 0..<250 where reader.cache.cachedStrip(editionKey: "raw", pageIndex: 6) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        reader.step(.forward)
        #expect(width(of: 6, in: reader) == 80)
    }

    @Test func aClosedReaderFetchesNothingMore() async throws {
        let sizes = Array(repeating: Self.strip, count: 20)
        let server = PageServer(sizes: sizes, heldOriginals: Set(0..<20))
        let reader = try await Reader(pages: sizes, initialPage: 5, server: server)
        try await reader.wait { _ in server.originalsRequested == [5] }
        reader.controller.cancelAllWork()
        try await reader.wait { _ in server.abandonedRequests.contains("5") }
        server.releaseOriginals(Set(0..<20))
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.originalsRequested == [5])
    }

    /// Turning the page leaves work waiting to begin, and so does laying out the pages as the reader is taken
    /// down. Page 7 is known to be a strip, and page 12 has yet to load.
    @Test(arguments: [true, false], [7, 12])
    func workWaitingWhenTheReaderClosesNeverBegins(turnsBeforeClosing: Bool, page: Int) async throws {
        let sizes = Array(repeating: Self.strip, count: 20)
        let server = PageServer(sizes: sizes, heldOriginals: Set(0..<20))
        let reader = try await Reader(pages: sizes, initialPage: 5, server: server)
        try await reader.wait("the pages around had loaded") { reader in
            server.originalsRequested == [5]
                && (2...8).allSatisfy { reader.cache.cachedPage(editionKey: "raw", pageIndex: $0) != nil }
        }
        // Until the pages have their heights, they change places.
        try await Task.sleep(for: .milliseconds(100))

        if turnsBeforeClosing { reader.controller.jumpToPage(page) }
        reader.controller.cancelAllWork()
        if !turnsBeforeClosing { reader.controller.jumpToPage(page) }
        let requests = server.requests
        reader.collectionView.layoutIfNeeded()
        server.releaseOriginals(Set(0..<20))
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.requests == requests)
        #expect(reader.display(of: page) != .error)
    }

    /// A screen over the whole reader takes its view out of the window, and the reader is not closed by it.
    @Test func aReaderCoveredForAMomentGoesOn() async throws {
        let sizes = Array(repeating: Self.strip, count: 20)
        let server = PageServer(sizes: sizes, heldOriginals: Set(0..<20))
        let reader = try await Reader(pages: sizes, initialPage: 5, server: server)
        try await reader.wait { _ in server.originalsRequested == [5] }

        // What UIKit does for one. It presents nothing in a test process, whose windows belong to no scene.
        let container = try #require(reader.controller.view.superview)
        reader.controller.beginAppearanceTransition(false, animated: false)
        reader.controller.view.removeFromSuperview()
        reader.controller.endAppearanceTransition()
        try await Task.sleep(for: .milliseconds(100))
        reader.controller.beginAppearanceTransition(true, animated: false)
        container.addSubview(reader.controller.view)
        reader.controller.endAppearanceTransition()

        server.releaseOriginals(Set(0..<20))
        try await reader.wait("page 5 was sharp") { width(of: 5, in: $0) == 80 }
        reader.controller.jumpToPage(12)
        reader.collectionView.layoutIfNeeded()
        try await reader.wait("page 12 was sharp") { width(of: 12, in: $0) == 80 }
    }
}
#endif
