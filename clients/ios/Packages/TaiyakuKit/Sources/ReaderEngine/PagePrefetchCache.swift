import ArchiveReader
import CoreModels
import Foundation

#if canImport(CoreGraphics)
import CoreGraphics
#endif

#if canImport(ImageIO)
import ImageIO
#endif

#if canImport(UIKit)
import UIKit
#endif

/// Cache key scoping a decoded page image to a specific edition and 0-based page index.
public struct PageCacheKey: Sendable, Hashable {
    public let editionKey: String
    public let pageIndex: Int

    public init(editionKey: String, pageIndex: Int) {
        self.editionKey = editionKey
        self.pageIndex = pageIndex
    }

    public var storageKey: String {
        "\(editionKey)#\(pageIndex)"
    }
}

/// Configuration for off-main-thread decoding and bounded in-memory caching.
public struct PageDecodeConfig: Sendable, Hashable {
    public var maxPixelSize: Int
    public var memoryBudgetBytes: Int
    public var countLimit: Int
    public var prefetchRadius: Int

    public static let `default` = PageDecodeConfig()

    public init(
        maxPixelSize: Int = 2560,
        memoryBudgetBytes: Int = 128 * 1024 * 1024,
        countLimit: Int = 40,
        prefetchRadius: Int = 3
    ) {
        self.maxPixelSize = max(256, maxPixelSize)
        self.memoryBudgetBytes = max(16 * 1024 * 1024, memoryBudgetBytes)
        self.countLimit = max(8, countLimit)
        self.prefetchRadius = max(0, prefetchRadius)
    }

    /// Creates a decode configuration sized to the user's `ReaderPreferences` cache budget.
    public init(preferences: ReaderPreferences, maxPixelSize: Int = 2560) {
        let ramBudgetMB = min(max(preferences.imageCacheLimitMB / 2, 32), 256)
        self.init(
            maxPixelSize: maxPixelSize,
            memoryBudgetBytes: ramBudgetMB * 1024 * 1024,
            countLimit: 40,
            prefetchRadius: 3
        )
    }
}

/// Pure-Swift prefetch scheduling plan specifying which keys to start fetching and which stale keys to cancel.
public struct PagePrefetchPlan: Sendable, Equatable {
    public let toFetch: [PageCacheKey]
    public let toCancel: Set<PageCacheKey>

    public init(toFetch: [PageCacheKey], toCancel: Set<PageCacheKey>) {
        self.toFetch = toFetch
        self.toCancel = toCancel
    }

    /// Computes a prioritized prefetch plan anchored on `centerPage` for `editionKey`.
    ///
    /// - Parameters:
    ///   - centerPage: Currently displayed 0-based page index (sole anchor for the cancellation window).
    ///   - pageCount: Total pages in the active edition.
    ///   - editionKey: Active edition key.
    ///   - inFlight: Keys currently being decoded or fetched.
    ///   - cached: Keys already present in the decoded image cache.
    ///   - additionalPages: Optional extra pages requested by collection-view prefetching;
    ///     included in the keep/fetch sets without shrinking or shifting the `centerPage ± radius` window.
    ///   - radius: Prefetch window radius (default `3`, covering `center ± 3`).
    public static func compute(
        around centerPage: Int,
        pageCount: Int,
        editionKey: String,
        inFlight: Set<PageCacheKey>,
        cached: Set<PageCacheKey>,
        additionalPages: [Int] = [],
        radius: Int = 3
    ) -> PagePrefetchPlan {
        let windowIndices = SpreadLayoutCalculator.prefetchIndices(
            around: centerPage,
            pageCount: pageCount,
            radius: radius
        )
        let validAdditional = additionalPages.filter { $0 >= 0 && $0 < pageCount }
        var keepKeys = Set(windowIndices.map { PageCacheKey(editionKey: editionKey, pageIndex: $0) })
        for page in validAdditional {
            keepKeys.insert(PageCacheKey(editionKey: editionKey, pageIndex: page))
        }
        let toCancel = inFlight.subtracting(keepKeys)

        let priorityIndices = SpreadLayoutCalculator.prefetchPriorityOrder(
            around: centerPage,
            pageCount: pageCount,
            radius: radius
        )
        var seen = Set<PageCacheKey>()
        var toFetch: [PageCacheKey] = []
        for page in priorityIndices + validAdditional {
            let key = PageCacheKey(editionKey: editionKey, pageIndex: page)
            guard seen.insert(key).inserted else { continue }
            guard !inFlight.contains(key), !cached.contains(key) else { continue }
            toFetch.append(key)
        }

        return PagePrefetchPlan(toFetch: toFetch, toCancel: toCancel)
    }
}

/// Errors produced when loading or decoding page imagery.
public enum PagePrefetchError: Error, LocalizedError, Sendable {
    case emptyData
    case decodeFailed(pageIndex: Int)

    public var errorDescription: String? {
        switch self {
        case .emptyData:
            return "Page data was empty."
        case let .decodeFailed(pageIndex):
            return "Failed to decode image for page \(pageIndex + 1)."
        }
    }
}

/// Pure-Swift coalescing, cancellable async page loader with per-key waiter reference tracking.
///
/// Multiple callers requesting the same `PageCacheKey` share a single detached decode task.
/// Cancelling one waiter immediately unblocks that waiter with `CancellationError` without
/// disrupting sibling waiters; cancelling the last waiter cancels the underlying detached task.
public actor PageLoadCoordinator<Value: Sendable> {
    private struct InFlightEntry {
        let id: UUID
        let task: Task<Value, Error>
        var waiters: [UUID: CheckedContinuation<Value, Error>]
        var isPrefetchOnly: Bool
    }

    private var inFlight: [PageCacheKey: InFlightEntry] = [:]

    public init() {}

    /// Keys currently in flight (either on-demand or background prefetch).
    public var inFlightKeys: Set<PageCacheKey> {
        Set(inFlight.keys)
    }

    /// Loads `key` on demand, coalescing with any active load or promoting an active prefetch.
    ///
    /// Cancelling the caller's task immediately resumes it with `CancellationError`, and cancels
    /// the underlying detached work if no other waiters remain.
    public func load(
        key: PageCacheKey,
        priority: TaskPriority = .userInitiated,
        operation: @escaping @Sendable () async throws -> Value,
        onComplete: (@Sendable (PageCacheKey, Value) -> Void)? = nil
    ) async throws -> Value {
        try Task.checkCancellation()
        let waiterID = UUID()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.registerWaiter(
                    waiterID: waiterID,
                    key: key,
                    priority: priority,
                    continuation: continuation,
                    operation: operation,
                    onComplete: onComplete
                )
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(waiterID: waiterID, key: key)
            }
        }
    }

    /// Starts a background prefetch task for `key` if not already in flight.
    public func startPrefetch(
        key: PageCacheKey,
        priority: TaskPriority = .utility,
        operation: @escaping @Sendable () async throws -> Value,
        onComplete: (@Sendable (PageCacheKey, Value) -> Void)? = nil
    ) {
        if let existing = inFlight[key], !existing.task.isCancelled {
            return
        }

        let entryID = UUID()
        let task = Task.detached(priority: priority) { [weak self] () throws -> Value in
            do {
                try Task.checkCancellation()
                let value = try await operation()
                try Task.checkCancellation()
                onComplete?(key, value)
                await self?.finish(key: key, entryID: entryID, result: .success(value))
                return value
            } catch {
                await self?.finish(key: key, entryID: entryID, result: .failure(error))
                throw error
            }
        }

        inFlight[key] = InFlightEntry(
            id: entryID,
            task: task,
            waiters: [:],
            isPrefetchOnly: true
        )
    }

    /// Cancels prefetch-only tasks matching `keys` without interrupting any entry with active waiters.
    public func cancelPrefetches(keys: Set<PageCacheKey>) {
        for key in keys {
            guard let entry = inFlight[key], entry.isPrefetchOnly, entry.waiters.isEmpty else {
                continue
            }
            entry.task.cancel()
            inFlight.removeValue(forKey: key)
        }
    }

    /// Cancels all background prefetch-only tasks.
    public func cancelAllPrefetches() {
        cancelPrefetches(keys: Set(inFlight.keys))
    }

    /// Cancels every in-flight task (both on-demand and prefetch) and unblocks all waiters.
    public func cancelAll() {
        let entries = Array(inFlight.values)
        inFlight.removeAll()
        for entry in entries {
            entry.task.cancel()
            for continuation in entry.waiters.values {
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    /// Cancels every in-flight task scoped to `editionKey` and unblocks its waiters without
    /// disrupting loads for any other edition.
    public func cancelAll(forEdition editionKey: String) {
        let matchingKeys = inFlight.keys.filter { $0.editionKey == editionKey }
        for key in matchingKeys {
            guard let entry = inFlight.removeValue(forKey: key) else { continue }
            entry.task.cancel()
            for continuation in entry.waiters.values {
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func registerWaiter(
        waiterID: UUID,
        key: PageCacheKey,
        priority: TaskPriority,
        continuation: CheckedContinuation<Value, Error>,
        operation: @escaping @Sendable () async throws -> Value,
        onComplete: (@Sendable (PageCacheKey, Value) -> Void)?
    ) {
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
            return
        }

        if var existing = inFlight[key], !existing.task.isCancelled {
            existing.waiters[waiterID] = continuation
            existing.isPrefetchOnly = false
            inFlight[key] = existing
            return
        }

        let entryID = UUID()
        let task = Task.detached(priority: priority) { [weak self] () throws -> Value in
            do {
                try Task.checkCancellation()
                let value = try await operation()
                try Task.checkCancellation()
                onComplete?(key, value)
                await self?.finish(key: key, entryID: entryID, result: .success(value))
                return value
            } catch {
                await self?.finish(key: key, entryID: entryID, result: .failure(error))
                throw error
            }
        }

        inFlight[key] = InFlightEntry(
            id: entryID,
            task: task,
            waiters: [waiterID: continuation],
            isPrefetchOnly: false
        )
    }

    private func cancelWaiter(waiterID: UUID, key: PageCacheKey) {
        guard var entry = inFlight[key],
              let continuation = entry.waiters.removeValue(forKey: waiterID)
        else {
            return
        }
        continuation.resume(throwing: CancellationError())

        if entry.waiters.isEmpty && !entry.isPrefetchOnly {
            entry.task.cancel()
            inFlight.removeValue(forKey: key)
        } else {
            inFlight[key] = entry
        }
    }

    private func finish(key: PageCacheKey, entryID: UUID, result: Result<Value, Error>) {
        guard let entry = inFlight[key], entry.id == entryID else {
            return
        }
        inFlight.removeValue(forKey: key)
        for continuation in entry.waiters.values {
            continuation.resume(with: result)
        }
    }
}

#if canImport(ImageIO) && canImport(CoreGraphics)
/// Off-main-thread `ImageIO` thumbnail decoder and EXIF-aware dimension prober.
public enum PageImageDecoder: Sendable {
    /// Decodes a display-ready `CGImage` downsampled to at most `maxPixelSize` on the longest edge.
    public static func decodeCGImage(from data: Data, maxPixelSize: Int) -> CGImage? {
        guard !data.isEmpty else { return nil }
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixelSize),
        ]
        if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) {
            return thumbnail
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Reads image pixel dimensions without full decode, applying EXIF orientation swaps.
    public static func probeDimensions(from data: Data) -> (width: Int, height: Int)? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0
        else {
            return nil
        }
        if let orientation = props[kCGImagePropertyOrientation] as? UInt32,
           (5...8).contains(orientation)
        {
            return (width: height, height: width)
        }
        return (width: width, height: height)
    }
}
#endif

#if canImport(UIKit)
/// Thread-safe wrapper around `NSCache` allowing zero-hop synchronous lookups from `@MainActor`.
private final class DecodedImageMemoryCache: @unchecked Sendable {
    private let cache: NSCache<NSString, UIImage>

    init(config: PageDecodeConfig) {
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
        cache.setObject(image, forKey: key.storageKey as NSString, cost: cost)
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}

/// Bounded, edition-scoped page prefetch and off-main-thread image decode cache.
///
/// Decodes images off the main actor via `CGImageSourceCreateThumbnailAtIndex` and
/// `UIImage.preparingForDisplay()`, coalesces duplicate in-flight loads with waiter-tracked
/// cancellation, notifies listeners of decoded dimensions (for dynamic spread detection),
/// and cancels stale prefetch tasks outside the active window.
public actor PagePrefetchCache {
    public typealias DimensionsHandler = @Sendable (_ key: PageCacheKey, _ width: Int, _ height: Int) -> Void

    public let config: PageDecodeConfig
    private let memoryCache: DecodedImageMemoryCache
    private let coordinator = PageLoadCoordinator<UIImage>()
    private var dimensionsHandler: DimensionsHandler?

    public init(
        config: PageDecodeConfig = .default,
        onDimensionsDecoded: DimensionsHandler? = nil
    ) {
        self.config = config
        self.memoryCache = DecodedImageMemoryCache(config: config)
        self.dimensionsHandler = onDimensionsDecoded
    }

    /// Sets or replaces the callback invoked whenever a page image finishes decoding (on-demand or prefetch).
    public func setDimensionsHandler(_ handler: DimensionsHandler?) {
        dimensionsHandler = handler
    }

    /// Synchronous RAM cache check safe to call directly on `@MainActor` inside `cellForItemAt`.
    nonisolated public func cachedImage(editionKey: String, pageIndex: Int) -> UIImage? {
        memoryCache.image(for: PageCacheKey(editionKey: editionKey, pageIndex: pageIndex))
    }

    /// Fetches and decodes a page off the main thread, coalescing with any existing load for the same key.
    /// Cancelling the caller cancels the underlying decode task if no other waiters remain.
    public func image(
        for pageIndex: Int,
        editionKey: String,
        provider: any PageProvider,
        priority: TaskPriority = .userInitiated
    ) async throws -> UIImage {
        let key = PageCacheKey(editionKey: editionKey, pageIndex: pageIndex)
        if let cached = memoryCache.image(for: key) {
            return cached
        }

        let maxPixelSize = config.maxPixelSize
        let cache = memoryCache
        let onDimensions = dimensionsHandler

        return try await coordinator.load(
            key: key,
            priority: priority,
            operation: {
                try Task.checkCancellation()
                let data = try await provider.pageData(at: pageIndex)
                try Task.checkCancellation()
                guard !data.isEmpty else {
                    throw PagePrefetchError.emptyData
                }
                guard let decoded = Self.decodeUIImage(from: data, maxPixelSize: maxPixelSize) else {
                    throw PagePrefetchError.decodeFailed(pageIndex: pageIndex)
                }
                try Task.checkCancellation()
                return decoded
            },
            onComplete: { completedKey, decoded in
                cache.setImage(decoded, for: completedKey)
                Self.notifyDimensions(decoded, key: completedKey, handler: onDimensions)
            }
        )
    }

    /// Schedules background prefetching anchored around `centerPage ± radius` and cancels stale prefetch tasks.
    ///
    /// Pass `additionalPages` (e.g. from `UICollectionViewDataSourcePrefetching`) to warm extra
    /// pages without shifting the `centerPage ± radius` cancellation window.
    public func prefetch(
        around centerPage: Int,
        pageCount: Int,
        editionKey: String,
        provider: any PageProvider,
        additionalPages: [Int] = [],
        radius: Int? = nil
    ) async {
        let effectiveRadius = radius ?? config.prefetchRadius
        let windowIndices = SpreadLayoutCalculator.prefetchIndices(
            around: centerPage,
            pageCount: pageCount,
            radius: effectiveRadius
        )
        let candidatePages = Set(windowIndices).union(additionalPages.filter { $0 >= 0 && $0 < pageCount })
        let cachedInWindow = Set(
            candidatePages
                .map { PageCacheKey(editionKey: editionKey, pageIndex: $0) }
                .filter { memoryCache.image(for: $0) != nil }
        )

        let inFlight = await coordinator.inFlightKeys
        let plan = PagePrefetchPlan.compute(
            around: centerPage,
            pageCount: pageCount,
            editionKey: editionKey,
            inFlight: inFlight,
            cached: cachedInWindow,
            additionalPages: additionalPages,
            radius: effectiveRadius
        )

        await coordinator.cancelPrefetches(keys: plan.toCancel)

        let maxPixelSize = config.maxPixelSize
        let cache = memoryCache
        let onDimensions = dimensionsHandler

        for key in plan.toFetch {
            await coordinator.startPrefetch(
                key: key,
                priority: .utility,
                operation: {
                    try Task.checkCancellation()
                    let data = try await provider.pageData(at: key.pageIndex)
                    try Task.checkCancellation()
                    guard !data.isEmpty else {
                        throw PagePrefetchError.emptyData
                    }
                    guard let decoded = Self.decodeUIImage(from: data, maxPixelSize: maxPixelSize) else {
                        throw PagePrefetchError.decodeFailed(pageIndex: key.pageIndex)
                    }
                    try Task.checkCancellation()
                    return decoded
                },
                onComplete: { completedKey, decoded in
                    cache.setImage(decoded, for: completedKey)
                    Self.notifyDimensions(decoded, key: completedKey, handler: onDimensions)
                }
            )
        }
    }

    /// Cancels all background prefetch tasks without interrupting visible on-demand loads or purging RAM.
    public func cancelAllPrefetches() async {
        await coordinator.cancelAllPrefetches()
    }

    /// Cancels every in-flight task (both on-demand and prefetch) without purging already-decoded images.
    public func cancelAll() async {
        await coordinator.cancelAll()
    }

    /// Cancels all in-flight tasks and purges the decoded image cache.
    public func clearAll() async {
        await coordinator.cancelAll()
        memoryCache.removeAll()
    }

    private nonisolated static func notifyDimensions(
        _ image: UIImage,
        key: PageCacheKey,
        handler: DimensionsHandler?
    ) {
        guard let handler else { return }
        let width: Int
        let height: Int
        if let cgImage = image.cgImage {
            width = cgImage.width
            height = cgImage.height
        } else {
            width = Int((image.size.width * image.scale).rounded())
            height = Int((image.size.height * image.scale).rounded())
        }
        guard width > 0, height > 0 else { return }
        handler(key, width, height)
    }

    private nonisolated static func decodeUIImage(from data: Data, maxPixelSize: Int) -> UIImage? {
        if let cgImage = PageImageDecoder.decodeCGImage(from: data, maxPixelSize: maxPixelSize) {
            let image = UIImage(cgImage: cgImage)
            return image.preparingForDisplay() ?? image
        }
        if let fallback = UIImage(data: data) {
            return fallback.preparingForDisplay() ?? fallback
        }
        return nil
    }
}
#endif
