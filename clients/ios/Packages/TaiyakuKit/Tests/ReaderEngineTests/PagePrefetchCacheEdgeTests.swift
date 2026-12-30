import CoreGraphics
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import ReaderEngine

@Suite(.timeLimit(.minutes(1)))
struct PagePrefetchCacheEdgeTests {
    private let coordinator = PageLoadCoordinator<String>(maxConcurrentPrefetches: 1)
    private let started = OSAllocatedUnfairLock<[PageCacheKey]>(initialState: [])
    private let stopped = OSAllocatedUnfairLock<Set<PageCacheKey>>(initialState: [])

    private func page(_ index: Int, of edition: String = "ja") -> PageCacheKey {
        PageCacheKey(editionKey: edition, pageIndex: index)
    }

    /// A load that lasts until it is cancelled.
    private func endless(_ key: PageCacheKey) -> @Sendable () async throws -> String {
        { [started, stopped] in
            started.withLock { $0.append(key) }
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                _ = stopped.withLock { $0.insert(key) }
                throw error
            }
            return "unexpected"
        }
    }

    private func prefetch(_ key: PageCacheKey) async {
        await coordinator.startPrefetch(key: key, operation: endless(key))
    }

    /// Starts a load that a cell waits for, and returns once it is in flight.
    private func cellLoad(_ key: PageCacheKey, isRead: Bool = false) async throws -> Task<String, Error> {
        let waiter = Task { [coordinator, operation = endless(key)] in
            try await coordinator.load(key: key, blocksBackgroundPrefetches: isRead, operation: operation)
        }
        try await waitUntil("page \(key.pageIndex) was in flight") { await coordinator.inFlightKeys.contains(key) }
        return waiter
    }

    private func expectCancelled(_ waiter: Task<String, Error>) async throws {
        let outcome = try await outcome(of: waiter, "the load let go of its waiter")
        #expect(throws: CancellationError.self) { try outcome.get() }
    }

    // MARK: - The queue of pages to come

    @Test func aPageAskedForTwiceWaitsInTheQueueOnce() async {
        await prefetch(page(1))
        await prefetch(page(2))
        await prefetch(page(2))
        #expect(await coordinator.inFlightKeys == [page(1)])
        #expect(await coordinator.pendingPrefetchKeys == [page(2)])
        await coordinator.cancelAll()
    }

    @Test func aPageThatWaitsInTheQueueLoadsAtOnceForACellAndGoesOnWithoutIt() async throws {
        await prefetch(page(1))
        await prefetch(page(2))
        let waiter = try await cellLoad(page(2))
        #expect(await coordinator.pendingPrefetchKeys.isEmpty)

        waiter.cancel()
        try await expectCancelled(waiter)
        #expect(await coordinator.inFlightKeys == [page(1), page(2)])
        await coordinator.cancelAll()
    }

    @Test func aPageThatACellLoadedTakesAPlaceOnceTheWindowWantsIt() async throws {
        let waiter = try await cellLoad(page(1))
        await coordinator.adoptAsPrefetches(keys: [page(1)])
        await prefetch(page(2))
        #expect(await coordinator.pendingPrefetchKeys == [page(2)])
        await coordinator.cancelAll()
        try await expectCancelled(waiter)
    }

    @Test func aPageThatComesByOtherMeansWhileItWaitsIsNotLoaded() async throws {
        let first = AsyncStream<Void>.makeStream()
        let atHand = OSAllocatedUnfairLock<Set<PageCacheKey>>(initialState: [])
        await coordinator.updatePrefetches(
            epoch: 1,
            keepKeys: [page(1), page(2)],
            desiredKeys: [page(1), page(2)],
            shouldSkip: { key in atHand.withLock { $0.contains(key) } },
            makeOperation: { [started] key in
                {
                    started.withLock { $0.append(key) }
                    for await _ in first.stream { break }
                    return "page"
                }
            }
        )
        #expect(await coordinator.pendingPrefetchKeys == [page(2)])

        _ = atHand.withLock { $0.insert(page(2)) }
        first.continuation.finish()
        try await waitUntil("page 1 was loaded") { await !coordinator.inFlightKeys.contains(page(1)) }
        #expect(await coordinator.inFlightKeys.isEmpty)
        #expect(await coordinator.pendingPrefetchKeys.isEmpty)
        #expect(started.withLock { $0 } == [page(1)])
    }

    // MARK: - Pages no longer wanted

    @Test func aPageThatLeavesTheWindowStopsAndMakesRoomForTheNext() async throws {
        await prefetch(page(1))
        try await waitUntil("page 1 began") { started.withLock { $0 == [page(1)] } }
        await coordinator.updatePrefetches(
            epoch: 1,
            keepKeys: [page(2)],
            desiredKeys: [page(2)],
            makeOperation: endless
        )
        #expect(await coordinator.inFlightKeys == [page(2)])
        try await waitUntil("page 1 stopped") { stopped.withLock { $0 == [page(1)] } }
        await coordinator.cancelAll()
    }

    @Test func endingThePrefetchesLeavesThePageACellWaitsFor() async throws {
        await prefetch(page(1))
        await prefetch(page(2))
        let waiter = try await cellLoad(page(5))
        try await waitUntil("page 1 began") { started.withLock { $0.contains(page(1)) } }

        await coordinator.cancelAllPrefetches()
        #expect(await coordinator.inFlightKeys == [page(5)])
        #expect(await coordinator.pendingPrefetchKeys.isEmpty)
        try await waitUntil("page 1 stopped") { stopped.withLock { $0 == [page(1)] } }

        await coordinator.cancelAll()
        try await expectCancelled(waiter)
    }

    @Test func endingOneEditionLetsTheOtherGoOn() async throws {
        let ended = try await cellLoad(page(1), isRead: true)
        let goesOn = try await cellLoad(page(1, of: "en"))
        await prefetch(page(2))
        await prefetch(page(2, of: "en"))
        #expect(await coordinator.pendingPrefetchKeys == [page(2), page(2, of: "en")])

        await coordinator.cancelAll(forEdition: "ja")
        try await expectCancelled(ended)
        #expect(await coordinator.inFlightKeys == [page(1, of: "en"), page(2, of: "en")])
        #expect(await coordinator.pendingPrefetchKeys.isEmpty)

        await coordinator.cancelAll()
        try await expectCancelled(goesOn)
    }

    // MARK: - Pictures

    /// EXIF orientations 5 to 8 lay the picture on its side.
    @Test(arguments: 1...8)
    func aPictureTurnedOnItsSideIsMeasuredAsItIsShown(orientation: Int) throws {
        let size = try #require(PageImageDecoder.probeDimensions(from: Self.jpeg(orientation: orientation)))
        #expect(size == (orientation < 5 ? (40, 20) : (20, 40)))
    }

    @Test func dataThatIsNoPictureHasNoSizeAndNoImage() {
        let data = Data("Not found".utf8)
        #expect(PageImageDecoder.probeDimensions(from: data) == nil)
        #expect(PageImageDecoder.decodeCGImage(from: data, maxPixelSize: 300) == nil)
    }

    @Test func aPageThatCannotBeDecodedIsNamedByItsNumberInTheBook() {
        #expect(PagePrefetchError.decodeFailed(pageIndex: 2).localizedDescription
            == "Failed to decode image for page 3.")
        #expect(PagePrefetchError.emptyData.localizedDescription == "Page data was empty.")
    }

    private static func jpeg(orientation: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        )
        let properties = [kCGImagePropertyOrientation: orientation] as CFDictionary
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), properties)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
