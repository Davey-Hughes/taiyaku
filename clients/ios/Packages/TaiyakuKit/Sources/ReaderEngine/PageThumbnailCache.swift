import ArchiveReader
import Foundation

#if canImport(UIKit)
import UIKit
#endif

/// Configuration for bounded, low-memory HUD filmstrip thumbnail decoding.
public struct ThumbnailDecodeConfig: Sendable, Hashable {
    public var maxPixelSize: Int
    public var memoryBudgetBytes: Int
    public var countLimit: Int
    public var maxConcurrentDecodes: Int

    public static let `default` = ThumbnailDecodeConfig()

    public init(
        maxPixelSize: Int = 280,
        memoryBudgetBytes: Int = 32 * 1024 * 1024,
        countLimit: Int = 160,
        maxConcurrentDecodes: Int = 4
    ) {
        self.maxPixelSize = max(64, maxPixelSize)
        self.memoryBudgetBytes = max(4 * 1024 * 1024, memoryBudgetBytes)
        self.countLimit = max(20, countLimit)
        self.maxConcurrentDecodes = max(1, maxConcurrentDecodes)
    }
}

/// Cancellable async semaphore bounding concurrent thumbnail I/O and decode work so rapid
/// filmstrip scrolling never starves full-resolution page loading or floods archives/servers.
public actor ThumbnailConcurrencyGate {
    private let limit: Int
    private var running: Int = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    public init(limit: Int) {
        self.limit = max(1, limit)
    }

    public var activeCount: Int {
        running
    }

    public var waitingCount: Int {
        waiters.count
    }

    public func acquire() async throws {
        try Task.checkCancellation()
        if running < limit {
            running += 1
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.enqueueWaiter(id: waiterID, continuation: continuation)
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: waiterID)
            }
        }
    }

    private func enqueueWaiter(id: UUID, continuation: CheckedContinuation<Void, Error>) {
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
            return
        }
        if running < limit {
            running += 1
            continuation.resume()
            return
        }
        waiters.append((id: id, continuation: continuation))
    }

    public func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
            return
        }
        running = max(0, running - 1)
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }
}

#if canImport(UIKit)
private final class DecodedThumbnailMemoryCache: @unchecked Sendable {
    private let cache: NSCache<NSString, UIImage>
    private let lock = NSLock()
    private var keysByEdition: [String: Set<PageCacheKey>] = [:]

    init(config: ThumbnailDecodeConfig) {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = config.memoryBudgetBytes
        cache.countLimit = config.countLimit
        self.cache = cache
    }

    func image(for key: PageCacheKey) -> UIImage? {
        cache.object(forKey: key.storageKey as NSString)
    }

    func setImage(_ image: UIImage, for key: PageCacheKey) {
        let cost: Int
        if let cgImage = image.cgImage {
            cost = cgImage.bytesPerRow * cgImage.height
        } else {
            let pixels = image.size.width * image.scale * image.size.height * image.scale
            cost = max(1, Int(pixels * 4))
        }
        lock.withLock {
            keysByEdition[key.editionKey, default: []].insert(key)
            cache.setObject(image, forKey: key.storageKey as NSString, cost: cost)
        }
    }

    func removeAll(forEdition editionKey: String) {
        lock.withLock {
            let removedKeys = keysByEdition.removeValue(forKey: editionKey) ?? []
            for key in removedKeys {
                cache.removeObject(forKey: key.storageKey as NSString)
            }
        }
    }

    func removeAll() {
        lock.withLock {
            keysByEdition.removeAll()
            cache.removeAllObjects()
        }
    }
}

/// Dedicated bounded thumbnail loader/cache for the reader HUD filmstrip.
///
/// Downsamples pages off the main actor via `CGImageSourceCreateThumbnailAtIndex` at
/// `ThumbnailDecodeConfig.maxPixelSize` (280px), coalesces duplicate requests, throttles
/// concurrent decodes at `.utility` priority, and supports instant cancellation on disappear.
public actor PageThumbnailCache {
    public let config: ThumbnailDecodeConfig
    private let memoryCache: DecodedThumbnailMemoryCache
    private let coordinator = PageLoadCoordinator<UIImage>()
    private let concurrencyGate: ThumbnailConcurrencyGate

    public init(config: ThumbnailDecodeConfig = .default) {
        self.config = config
        self.memoryCache = DecodedThumbnailMemoryCache(config: config)
        self.concurrencyGate = ThumbnailConcurrencyGate(limit: config.maxConcurrentDecodes)
    }

    /// Synchronous RAM cache check safe to call directly on `@MainActor`.
    nonisolated public func cachedThumbnail(editionKey: String, pageIndex: Int) -> UIImage? {
        memoryCache.image(for: PageCacheKey(editionKey: editionKey, pageIndex: pageIndex))
    }

    /// Decodes and caches a downsampled thumbnail off the main thread at `.utility` priority.
    /// Reuses an image already held in `prefetchCache` when available, and otherwise fetches
    /// `provider.thumbnailData(at:)` (small tile route on Taiyaku servers).
    public func thumbnail(
        for pageIndex: Int,
        editionKey: String,
        provider: any PageProvider,
        prefetchCache: PagePrefetchCache? = nil
    ) async throws -> UIImage {
        let key = PageCacheKey(editionKey: editionKey, pageIndex: pageIndex)
        if let cached = memoryCache.image(for: key) {
            return cached
        }

        let maxPixelSize = config.maxPixelSize
        let cache = memoryCache
        let gate = concurrencyGate

        if let existingImage = prefetchCache?.cachedPage(editionKey: editionKey, pageIndex: pageIndex)
            ?? prefetchCache?.cachedImage(editionKey: editionKey, pageIndex: pageIndex),
           let cgImage = existingImage.cgImage
        {
            return try await coordinator.load(
                key: key,
                priority: .utility,
                operation: {
                    try Task.checkCancellation()
                    let downsampled = PageImageDecoder.downsampleCGImage(cgImage, maxPixelSize: maxPixelSize) ?? cgImage
                    try Task.checkCancellation()
                    let image = UIImage(cgImage: downsampled)
                    return image.preparingForDisplay() ?? image
                },
                onComplete: { completedKey, decoded in
                    cache.setImage(decoded, for: completedKey)
                }
            )
        }

        return try await coordinator.load(
            key: key,
            priority: .utility,
            operation: {
                try await gate.acquire()
                defer {
                    Task { await gate.release() }
                }
                try Task.checkCancellation()
                let data = try await provider.thumbnailData(at: pageIndex)
                try Task.checkCancellation()
                guard !data.isEmpty else {
                    throw PagePrefetchError.emptyData
                }
                guard let decoded = Self.decodeThumbnail(from: data, maxPixelSize: maxPixelSize) else {
                    throw PagePrefetchError.decodeFailed(pageIndex: pageIndex)
                }
                try Task.checkCancellation()
                return decoded
            },
            onComplete: { completedKey, decoded in
                cache.setImage(decoded, for: completedKey)
            }
        )
    }

    /// Synchronously evicts cached RAM thumbnails for `editionKey` without touching other editions.
    nonisolated public func evictCachedThumbnails(forEdition editionKey: String) {
        memoryCache.removeAll(forEdition: editionKey)
    }

    /// Cancels in-flight thumbnail decodes for `editionKey` and evicts its cached thumbnails,
    /// leaving active loads and cache entries for other editions untouched.
    public func cancelAndEvict(editionKey: String) async {
        await coordinator.cancelAll(forEdition: editionKey)
        memoryCache.removeAll(forEdition: editionKey)
    }

    /// Cancels all in-flight thumbnail decodes while keeping already-decoded thumbnails in RAM.
    public func cancelAll() async {
        await coordinator.cancelAll()
    }

    /// Cancels all in-flight thumbnail decodes and purges the thumbnail cache (e.g. on reader dismiss).
    public func clearAll() async {
        await coordinator.cancelAll()
        memoryCache.removeAll()
    }

    private nonisolated static func decodeThumbnail(from data: Data, maxPixelSize: Int) -> UIImage? {
        if let cgImage = PageImageDecoder.decodeCGImage(from: data, maxPixelSize: maxPixelSize) {
            let image = UIImage(cgImage: cgImage)
            return image.preparingForDisplay() ?? image
        }
        return nil
    }
}
#endif
