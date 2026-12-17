import CoreGraphics
import CoreModels
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ReaderEngine
#if canImport(UIKit)
import ArchiveReader
import os
import UIKit
#endif

/// One at a time: a dozen of these decodes at once would hold up every other suite.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct StripDecodeTests {
    /// The config the reader uses at each Image Cache Limit.
    private func config(cacheLimitMB: Int) -> PageDecodeConfig {
        PageDecodeConfig(preferences: ReaderPreferences(imageCacheLimitMB: cacheLimitMB))
    }

    private func makePNG(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try encodePNG(#require(context.makeImage()))
    }

    private func encodePNG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @Test(arguments: [(512, 744), (256, 536), (128, 536)])
    func aLongStripDecodesWideEnoughToRead(cacheLimitMB: Int, width: Int) throws {
        let config = config(cacheLimitMB: cacheLimitMB)
        let decoded = try #require(
            PageImageDecoder.decodePage(from: makePNG(width: 800, height: 12000), config: config)
        )
        #expect(abs(decoded.width - width) <= 1)
        #expect(abs(Double(decoded.height) / Double(decoded.width) - 15) < 0.05)
        #expect(decoded.bytesPerRow * decoded.height <= config.stripByteLimit)
    }

    @Test func aStripWithinTheLimitKeepsItsOwnPixels() throws {
        let decoded = try #require(
            PageImageDecoder.decodePage(from: makePNG(width: 800, height: 5000), config: config(cacheLimitMB: 512))
        )
        #expect(decoded.width == 800)
        #expect(decoded.height == 5000)
    }

    @Test func aWideStripDecodesToHalfTheLongEdgeAcross() {
        #expect(config(cacheLimitMB: 512).decodedLongEdge(width: 2400, height: 12000) == 6400)
    }

    @Test func aStripNeverOutgrowsWhatTheScreenCanDraw() {
        #expect(config(cacheLimitMB: 512).decodedLongEdge(width: 800, height: 40000) == 16384)
    }

    @Test func pagesReadWholeKeepTheirLongEdge() throws {
        let config = config(cacheLimitMB: 512)
        for (width, height) in [(1400, 2000), (4000, 6000), (6000, 4000), (2000, 4000), (0, 0)] {
            #expect(config.decodedLongEdge(width: width, height: height) == 2560)
        }
        let decoded = try #require(PageImageDecoder.decodePage(from: makePNG(width: 2000, height: 3000), config: config))
        #expect(decoded.height == 2560)
    }

    /// A page with its lower left quarter black, and the rest white or transparent.
    private func makePage(
        width: Int,
        height: Int,
        bitsPerComponent: Int,
        isTransparent: Bool
    ) throws -> Data {
        let alpha: CGImageAlphaInfo = isTransparent ? .premultipliedLast : .noneSkipLast
        let order: CGBitmapInfo = bitsPerComponent == 16 ? .byteOrder16Little : []
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: bitsPerComponent,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: alpha.rawValue | order.rawValue
        ))
        if !isTransparent {
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
        return try encodePNG(#require(context.makeImage()))
    }

    /// Red, green and blue, 0 to 255, of the image drawn over mid-grey.
    private func color(of image: CGImage, x: Double, y: Double) throws -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        let size = CGSize(width: image.width, height: image.height)
        context.draw(image, in: CGRect(origin: CGPoint(x: -size.width * x, y: -size.height * y), size: size))
        return Array(pixel.prefix(3))
    }

    @Test(arguments: [512, 256, 128])
    func aDeepStripTakesNoMoreMemoryThanAnother(cacheLimitMB: Int) throws {
        let config = config(cacheLimitMB: cacheLimitMB)
        let data = try makePage(width: 800, height: 12000, bitsPerComponent: 16, isTransparent: false)
        let decoded = try #require(PageImageDecoder.decodePage(from: data, config: config))
        #expect(decoded.bytesPerRow * decoded.height <= config.stripByteLimit)
        #expect(decoded.bitsPerPixel == 32)
        #expect(try color(of: decoded, x: 0.25, y: 0.25) == [0, 0, 0])
        #expect(try color(of: decoded, x: 0.75, y: 0.75) == [255, 255, 255])
    }

    /// The server lays a page it resizes on white. Every view behind a page is black.
    @Test(arguments: [(800, 12000), (800, 1200)], [8, 16])
    func aTransparentPageIsLaidOnWhite(size: (width: Int, height: Int), bitsPerComponent: Int) throws {
        let data = try makePage(
            width: size.width,
            height: size.height,
            bitsPerComponent: bitsPerComponent,
            isTransparent: true
        )
        let decoded = try #require(PageImageDecoder.decodePage(from: data, config: config(cacheLimitMB: 512)))
        #expect(try color(of: decoded, x: 0.75, y: 0.75) == [255, 255, 255])
        #expect(try color(of: decoded, x: 0.25, y: 0.25) == [0, 0, 0])
    }

    /// The smallest limit holds fewer strips, as wide as the next one up gives them.
    @Test func aWindowOfStripsFitsTheBudget() {
        for cacheLimitMB in [256, 512, 1024] {
            let config = config(cacheLimitMB: cacheLimitMB)
            #expect(config.stripByteLimit * (2 * config.prefetchRadius + 1) <= config.memoryBudgetBytes)
        }
        #expect(config(cacheLimitMB: 128).stripByteLimit == 2560 * 2560 * 2 / 3 * 4)
    }

    #if canImport(UIKit)
    /// Serves every page as a server does that fits pages to a screen.
    private struct FittingProvider: PageProvider {
        let pageCount = 7
        let fittedLongEdge: Int?
        let fitted: Data
        let original: Data

        func pageData(at index: Int) async throws -> Data { fitted }
        func originalPageData(at index: Int) async throws -> Data { original }
        func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { nil }
    }

    private func waitForStrip(
        _ page: Int,
        in cache: PagePrefetchCache,
        at location: SourceLocation = #_sourceLocation
    ) async throws -> UIImage {
        for _ in 0..<250 {
            if let strip = cache.cachedStrip(editionKey: "raw", pageIndex: page) { return strip }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TimedOut("Waited in vain for strip \(page)", at: location)
    }

    @Test func aStripIsShownFittedAndThenAtItsFullWidth() async throws {
        let provider = FittingProvider(
            fittedLongEdge: 2200,
            fitted: try makePNG(width: 147, height: 2200),
            original: try makePNG(width: 800, height: 12000)
        )
        let cache = PagePrefetchCache(config: config(cacheLimitMB: 512))
        await cache.setPagesOnScreen([0], pageCount: 7, editionKey: "raw", provider: provider)
        let shown = try await cache.load(0, from: provider)
        #expect(shown.size.width == 147)
        #expect(try await waitForStrip(0, in: cache).size.width == 744)

        await cache.prefetch(around: 0, pageCount: 7, editionKey: "raw", provider: provider)
        #expect(try await waitForStrip(2, in: cache).size.width == 744)
    }

    @Test func aStripWaitsForTheOneBeingDecodedAndAPageDoesNot() async throws {
        let strip = try makePNG(width: 147, height: 2200)
        let provider = FittingProvider(
            fittedLongEdge: 2200,
            fitted: strip,
            original: try makePNG(width: 800, height: 12000)
        )
        let cache = PagePrefetchCache()
        let isQueueHeld = OSAllocatedUnfairLock(initialState: false)
        let gate = DispatchSemaphore(value: 0)
        Task {
            _ = try? await StripDecodeQueue.shared.run {
                isQueueHeld.withLock { $0 = true }
                gate.wait()
                return nil
            }
        }
        do {
            // Every reader decodes in this queue, so other tests must get it back whatever happens here.
            defer { gate.signal() }
            try await waitUntil("the queue was free to hold") { isQueueHeld.withLock { $0 } }
            await cache.setPagesOnScreen([0], pageCount: 7, editionKey: "raw", provider: provider)
            for page in 0...1 { try await cache.load(page, from: provider) }
            try await Task.sleep(for: .milliseconds(200))
            #expect(cache.cachedStrip(editionKey: "raw", pageIndex: 0) == nil)
        }
        _ = try await waitForStrip(0, in: cache)
    }

    /// Strips are held outside the cache the system empties by itself.
    @Test(arguments: [
        UIApplication.didReceiveMemoryWarningNotification,
        UIApplication.didEnterBackgroundNotification,
    ])
    @MainActor
    func onlyTheStripOnScreenIsKeptWhenMemoryIsShort(notification: Notification.Name) async throws {
        let provider = FittingProvider(fittedLongEdge: nil, fitted: try makePNG(width: 80, height: 1200), original: Data())
        // A centre of its own: other suites post memory warnings too.
        let center = NotificationCenter()
        let cache = PagePrefetchCache(config: PageDecodeConfig(maxPixelSize: 256), notificationCenter: center)
        await cache.setPagesOnScreen([0], pageCount: 7, editionKey: "raw", provider: provider)
        await cache.prefetch(around: 0, pageCount: 7, editionKey: "raw", provider: provider)
        for page in 0...3 { _ = try await waitForStrip(page, in: cache) }

        center.post(name: notification, object: UIApplication.shared)
        #expect(cache.cachedStrip(editionKey: "raw", pageIndex: 0) != nil)
        for page in 1...3 { #expect(cache.cachedStrip(editionKey: "raw", pageIndex: page) == nil) }
    }
    #endif
}
