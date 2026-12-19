import ArchiveReader
import Foundation
import Testing
@testable import ReaderEngine

#if canImport(CoreGraphics)
import CoreGraphics
#endif

#if canImport(ImageIO)
import ImageIO
#endif

#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

#if canImport(UIKit)
import UIKit
#endif

@Suite("Compare Prefetch Cache Tests", .serialized, .timeLimit(.minutes(1)))
struct ComparePrefetchCacheTests {
    @Test("Dual-edition schedule keeps same page index distinct and prioritizes visible active + companion first")
    func testScheduleDistinctEditionsAndPriorityOrder() {
        let config = PageDecodeConfig(maxPixelSize: 1024, memoryBudgetBytes: 64 * 1024 * 1024, prefetchRadius: 2)
        let schedule = DualEditionPrefetchSchedule.compute(
            around: 4,
            pageCount: 10,
            editionKey: "en",
            config: config,
            additionalPages: [],
            radius: 2,
            priorityPages: [4],
            companionEditionKey: "raw",
            companionPageIndices: [4, 4, 5, 3, 99, -1],
            companionPageCount: 10,
            isCached: { _ in false }
        )

        #expect(schedule.keepKeys.contains(PageCacheKey(editionKey: "en", pageIndex: 4)))
        #expect(schedule.keepKeys.contains(PageCacheKey(editionKey: "raw", pageIndex: 4)))
        #expect(schedule.keepKeys.contains(PageCacheKey(editionKey: "raw", pageIndex: 5)))
        #expect(schedule.keepKeys.contains(PageCacheKey(editionKey: "raw", pageIndex: 3)))
        #expect(!schedule.keepKeys.contains(PageCacheKey(editionKey: "raw", pageIndex: 99)))
        #expect(!schedule.keepKeys.contains(PageCacheKey(editionKey: "raw", pageIndex: -1)))
        #expect(schedule.priorityKeys == [
            PageCacheKey(editionKey: "en", pageIndex: 4),
            PageCacheKey(editionKey: "raw", pageIndex: 4),
        ])
        #expect(schedule.desiredKeys == [
            PageCacheKey(editionKey: "en", pageIndex: 4),
            PageCacheKey(editionKey: "raw", pageIndex: 4),
            PageCacheKey(editionKey: "en", pageIndex: 5),
            PageCacheKey(editionKey: "raw", pageIndex: 5),
            PageCacheKey(editionKey: "en", pageIndex: 3),
            PageCacheKey(editionKey: "raw", pageIndex: 3),
            PageCacheKey(editionKey: "en", pageIndex: 6),
            PageCacheKey(editionKey: "en", pageIndex: 2),
        ])
    }

    @Test("Dual-edition schedule with companion nil excludes companion keys")
    func testScheduleCompanionNilMatchesSingleEdition() {
        let config = PageDecodeConfig(maxPixelSize: 1024, memoryBudgetBytes: 64 * 1024 * 1024, prefetchRadius: 1)
        let schedule = DualEditionPrefetchSchedule.compute(
            around: 4,
            pageCount: 10,
            editionKey: "en",
            config: config,
            additionalPages: [],
            radius: 1,
            priorityPages: [4],
            companionEditionKey: nil,
            companionPageIndices: [],
            companionPageCount: 0,
            isCached: { _ in false }
        )

        #expect(schedule.keepKeys == [
            PageCacheKey(editionKey: "en", pageIndex: 3),
            PageCacheKey(editionKey: "en", pageIndex: 4),
            PageCacheKey(editionKey: "en", pageIndex: 5),
        ])
        #expect(schedule.priorityKeys == [PageCacheKey(editionKey: "en", pageIndex: 4)])
        #expect(schedule.desiredKeys == [
            PageCacheKey(editionKey: "en", pageIndex: 4),
            PageCacheKey(editionKey: "en", pageIndex: 5),
            PageCacheKey(editionKey: "en", pageIndex: 3),
        ])
    }

    @Test("Dual-edition schedule ignores companion matching active edition key")
    func testScheduleIgnoresMatchingEditionKey() {
        let config = PageDecodeConfig(maxPixelSize: 1024, memoryBudgetBytes: 64 * 1024 * 1024, prefetchRadius: 1)
        let schedule = DualEditionPrefetchSchedule.compute(
            around: 4,
            pageCount: 10,
            editionKey: "en",
            config: config,
            additionalPages: [],
            radius: 1,
            priorityPages: [4],
            companionEditionKey: "en",
            companionPageIndices: [0, 1],
            companionPageCount: 10,
            isCached: { _ in false }
        )

        #expect(!schedule.keepKeys.contains(PageCacheKey(editionKey: "en", pageIndex: 0)))
        #expect(!schedule.keepKeys.contains(PageCacheKey(editionKey: "en", pageIndex: 1)))
    }

    @Test("ComparePrefetchWindow stores edition key, page indices, and provider")
    func testComparePrefetchWindowProperties() {
        final class EmptyProvider: PageProvider, @unchecked Sendable {
            let pageCount = 10
            func pageData(at index: Int) async throws -> Data { Data() }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { nil }
        }
        let provider = EmptyProvider()
        let window = ComparePrefetchWindow(editionKey: "raw", pageIndices: [4, 5], provider: provider)
        #expect(window.editionKey == "raw")
        #expect(window.pageIndices == [4, 5])
        #expect(window.provider.pageCount == 10)
    }

    #if canImport(UIKit)
    private func makeSolidPNG(width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat) throws -> Data {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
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

    private func firstPixelRGB(_ image: UIImage) throws -> (r: UInt8, g: UInt8, b: UInt8) {
        let cgImage = try #require(image.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (pixel[0], pixel[1], pixel[2])
    }

    private final class ControlledPageProvider: PageProvider, @unchecked Sendable {
        let pageCount: Int
        let payload: Data
        private let heldPages: Set<Int>
        private let lock = NSLock()
        private var continuations: [Int: CheckedContinuation<Void, Error>] = [:]
        private(set) var startedPages: [Int] = []
        private(set) var cancelledPages: Set<Int> = []

        init(pageCount: Int, payload: Data, heldPages: Set<Int> = []) {
            self.pageCount = pageCount
            self.payload = payload
            self.heldPages = heldPages
        }

        func hasStarted(_ page: Int) -> Bool {
            lock.withLock { startedPages.contains(page) }
        }

        func wasCancelled(_ page: Int) -> Bool {
            lock.withLock { cancelledPages.contains(page) }
        }

        func release(_ page: Int) {
            let cont = lock.withLock { continuations.removeValue(forKey: page) }
            cont?.resume()
        }

        func releaseAll() {
            let pending = lock.withLock {
                let values = Array(continuations.values)
                continuations.removeAll()
                return values
            }
            for cont in pending {
                cont.resume()
            }
        }

        func pageData(at index: Int) async throws -> Data {
            let shouldHold = lock.withLock {
                startedPages.append(index)
                return heldPages.contains(index)
            }
            if shouldHold {
                do {
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                            let alreadyCancelled = lock.withLock { () -> Bool in
                                if Task.isCancelled {
                                    cancelledPages.insert(index)
                                    return true
                                }
                                continuations[index] = cont
                                return false
                            }
                            if alreadyCancelled {
                                cont.resume(throwing: CancellationError())
                            }
                        }
                    } onCancel: {
                        let cont = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                            cancelledPages.insert(index)
                            return continuations.removeValue(forKey: index)
                        }
                        cont?.resume(throwing: CancellationError())
                    }
                } catch {
                    lock.withLock { _ = cancelledPages.insert(index) }
                    throw error
                }
            }
            return payload
        }

        func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { nil }
    }

    @Test("Prefetch with companion caches distinct payloads for same page index across editions")
    func testPrefetchCachesDistinctActiveAndCompanionPayloads() async throws {
        let enPNG = try makeSolidPNG(width: 64, height: 96, red: 1, green: 0, blue: 0)
        let rawPNG = try makeSolidPNG(width: 96, height: 128, red: 0, green: 0, blue: 1)
        let enProvider = ControlledPageProvider(pageCount: 10, payload: enPNG)
        let rawProvider = ControlledPageProvider(pageCount: 10, payload: rawPNG)
        let cache = PagePrefetchCache(notificationCenter: NotificationCenter())

        await cache.prefetch(
            around: 4,
            pageCount: 10,
            editionKey: "en",
            provider: enProvider,
            radius: 1,
            companion: ComparePrefetchWindow(editionKey: "raw", pageIndices: [4, 5], provider: rawProvider)
        )

        try await waitUntil("en 4 and raw 4..5 cached") {
            cache.cachedImage(editionKey: "en", pageIndex: 4) != nil
                && cache.cachedImage(editionKey: "raw", pageIndex: 4) != nil
                && cache.cachedImage(editionKey: "raw", pageIndex: 5) != nil
        }

        let en4 = try #require(cache.cachedImage(editionKey: "en", pageIndex: 4))
        let raw4 = try #require(cache.cachedImage(editionKey: "raw", pageIndex: 4))
        #expect(en4.cgImage?.width == 64 && en4.cgImage?.height == 96)
        #expect(raw4.cgImage?.width == 96 && raw4.cgImage?.height == 128)

        let enRGB = try firstPixelRGB(en4)
        let rawRGB = try firstPixelRGB(raw4)
        #expect(enRGB.r > 200 && enRGB.b < 50)
        #expect(rawRGB.b > 200 && rawRGB.r < 50)

        await cache.cancelAll()
    }

    @Test("Shifting prefetch window retains in-window companion and active pages and cancels out-of-window companion page")
    func testShiftingWindowRetainsInWindowAndCancelsOutOfWindowCompanion() async throws {
        let enPNG = try makeSolidPNG(width: 64, height: 96, red: 1, green: 0, blue: 0)
        let rawPNG = try makeSolidPNG(width: 64, height: 96, red: 0, green: 0, blue: 1)

        // Part A: Active 4 and companion 4 are both in flight when window moves from 4 -> 5 with companion [5, 4].
        do {
            let enProvider = ControlledPageProvider(pageCount: 10, payload: enPNG, heldPages: [4])
            let rawProvider = ControlledPageProvider(pageCount: 10, payload: rawPNG, heldPages: [4])
            let cache = PagePrefetchCache(notificationCenter: NotificationCenter())

            await cache.prefetch(
                around: 4,
                pageCount: 10,
                editionKey: "en",
                provider: enProvider,
                radius: 2,
                companion: ComparePrefetchWindow(editionKey: "raw", pageIndices: [4, 2], provider: rawProvider)
            )
            try await waitUntil("en 4 and raw 4 started") {
                enProvider.hasStarted(4) && rawProvider.hasStarted(4)
            }

            await cache.prefetch(
                around: 5,
                pageCount: 10,
                editionKey: "en",
                provider: enProvider,
                radius: 2,
                companion: ComparePrefetchWindow(editionKey: "raw", pageIndices: [5, 4], provider: rawProvider)
            )
            try await Task.sleep(for: .milliseconds(50))
            #expect(!enProvider.wasCancelled(4))
            #expect(!rawProvider.wasCancelled(4))
            #expect(!rawProvider.hasStarted(2))

            enProvider.release(4)
            rawProvider.release(4)
            try await waitUntil("retained en 4, raw 4, and new raw 5 cached") {
                cache.cachedImage(editionKey: "en", pageIndex: 4) != nil
                    && cache.cachedImage(editionKey: "raw", pageIndex: 4) != nil
                    && cache.cachedImage(editionKey: "raw", pageIndex: 5) != nil
            }
            await cache.cancelAll()
        }

        // Part B: Running out-of-window companion page 2 is cancelled while running in-window active page 4 stays alive.
        do {
            let enProvider = ControlledPageProvider(pageCount: 10, payload: enPNG, heldPages: [4])
            let rawProvider = ControlledPageProvider(pageCount: 10, payload: rawPNG, heldPages: [2])
            let cache = PagePrefetchCache(notificationCenter: NotificationCenter())

            await cache.prefetch(
                around: 3,
                pageCount: 10,
                editionKey: "en",
                provider: enProvider,
                radius: 2,
                companion: ComparePrefetchWindow(editionKey: "raw", pageIndices: [3, 2, 4], provider: rawProvider)
            )
            try await waitUntil("en 4 and raw 2 started") {
                enProvider.hasStarted(4) && rawProvider.hasStarted(2)
            }

            await cache.prefetch(
                around: 5,
                pageCount: 10,
                editionKey: "en",
                provider: enProvider,
                radius: 2,
                companion: ComparePrefetchWindow(editionKey: "raw", pageIndices: [5, 4], provider: rawProvider)
            )
            try await waitUntil("out-of-window raw 2 cancelled") {
                rawProvider.wasCancelled(2)
            }
            #expect(!enProvider.wasCancelled(4))

            enProvider.release(4)
            try await waitUntil("in-window en 4 cached") {
                cache.cachedImage(editionKey: "en", pageIndex: 4) != nil
            }
            rawProvider.releaseAll()
            await cache.cancelAll()
        }
    }

    @Test("Passing companion nil cancels in-flight companion tasks without cancelling active tasks")
    func testCompanionNilCancelsCompanionTasks() async throws {
        let enPNG = try makeSolidPNG(width: 64, height: 96, red: 1, green: 0, blue: 0)
        let rawPNG = try makeSolidPNG(width: 64, height: 96, red: 0, green: 0, blue: 1)
        let enProvider = ControlledPageProvider(pageCount: 10, payload: enPNG, heldPages: [4])
        let rawProvider = ControlledPageProvider(pageCount: 10, payload: rawPNG, heldPages: [4])
        let cache = PagePrefetchCache(notificationCenter: NotificationCenter())

        await cache.prefetch(
            around: 4,
            pageCount: 10,
            editionKey: "en",
            provider: enProvider,
            radius: 1,
            companion: ComparePrefetchWindow(editionKey: "raw", pageIndices: [4, 5], provider: rawProvider)
        )
        try await waitUntil("en 4 and raw 4 started") {
            enProvider.hasStarted(4) && rawProvider.hasStarted(4)
        }

        await cache.prefetch(
            around: 4,
            pageCount: 10,
            editionKey: "en",
            provider: enProvider,
            radius: 1,
            companion: nil
        )
        try await waitUntil("raw 4 cancelled") {
            rawProvider.wasCancelled(4)
        }
        #expect(!enProvider.wasCancelled(4))

        enProvider.release(4)
        try await waitUntil("en 4 cached") {
            cache.cachedImage(editionKey: "en", pageIndex: 4) != nil
        }
        rawProvider.releaseAll()
        await cache.cancelAll()
    }
    #endif
}
