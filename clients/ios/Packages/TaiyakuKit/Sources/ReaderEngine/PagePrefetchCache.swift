import ArchiveReader
import CoreModels
import Foundation
import os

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

    /// Memory one decoded strip may take: an eighth of the budget, so that the whole prefetch window fits.
    /// A budget too small for that gives a strip what a 2:3 page takes, and `StripPlan` holds fewer.
    public var stripByteLimit: Int {
        max(memoryBudgetBytes / (2 * prefetchRadius + 2), maxPixelSize * maxPixelSize * 2 / 3 * 4)
    }

    /// The longest side a texture may have on the GPUs iOS 17 runs on.
    private static let maxTextureSize = 16384

    /// Resolves the long edge to decode a page of this size at.
    ///
    /// A strip is drawn as wide as the screen, so it gets half of `maxPixelSize` across, as much as the
    /// tallest page read whole. One that would then exceed `stripByteLimit` or the texture size is
    /// decoded narrower, in proportion.
    public func decodedLongEdge(width: Int, height: Int) -> Int {
        guard PageShape.isStrip(width: width, height: height) else { return maxPixelSize }
        let ratio = Double(height) / Double(width)
        let widthInLimit = (Double(stripByteLimit / 4) / ratio).squareRoot()
        // In steps of four pixels: rows are padded to 16 bytes, and the padding would go over the limit.
        let decodedWidth = min(Double(maxPixelSize / 2), (widthInLimit / 4).rounded(.down) * 4)
        return max(maxPixelSize, min(Int(decodedWidth * ratio), Self.maxTextureSize))
    }

    /// Estimated maximum count of full-size decoded 2:3 pages that fit in `memoryBudgetBytes`.
    public var maxResidentPages: Int {
        let pageBytes = max(1, maxPixelSize * maxPixelSize * 2 / 3 * 4)
        return max(1, memoryBudgetBytes / pageBytes)
    }

    /// Bounds extra prefetch hints (such as `UICollectionViewDataSourcePrefetching`) to the
    /// remaining RAM page capacity beyond `windowPages` and `priorityPages`.
    public func boundedAdditionalPages(
        _ additionalPages: [Int],
        windowPages: [Int],
        priorityPages: [Int],
        pageCount: Int
    ) -> [Int] {
        var reserved = Set(windowPages)
        reserved.formUnion(priorityPages)
        let remainingCapacity = max(0, maxResidentPages - reserved.count)
        guard remainingCapacity > 0 else { return [] }
        var result: [Int] = []
        result.reserveCapacity(min(remainingCapacity, additionalPages.count))
        var seen = reserved
        for page in additionalPages {
            guard page >= 0, page < pageCount else { continue }
            guard seen.insert(page).inserted else { continue }
            result.append(page)
            if result.count >= remainingCapacity {
                break
            }
        }
        return result
    }

    /// Creates a decode configuration sized to the user's `ReaderPreferences` cache budget.
    public init(preferences: ReaderPreferences, maxPixelSize: Int = 2560) {
        let ramBudgetMB = min(max(preferences.imageCacheLimitMB / 2, 32), 256)
        let memoryBudgetBytes = ramBudgetMB * 1024 * 1024
        let pageBytes = max(1, maxPixelSize * maxPixelSize * 2 / 3 * 4)
        let fitPages = max(1, memoryBudgetBytes / pageBytes)
        let radius = min(3, max(1, (fitPages - 1) / 2))
        self.init(
            maxPixelSize: maxPixelSize,
            memoryBudgetBytes: memoryBudgetBytes,
            countLimit: 40,
            prefetchRadius: radius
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

/// Companion edition pages to retain and prefetch alongside the active edition in Compare mode.
///
/// The first valid entry in `pageIndices` is prioritized ahead of background neighbors alongside
/// the active edition's visible priority pages; pass pages in priority order (current slot first,
/// then lookahead and lookbehind).
public struct ComparePrefetchWindow: Sendable {
    public let editionKey: String
    public let pageIndices: [Int]
    public let provider: any PageProvider

    public init(
        editionKey: String,
        pageIndices: [Int],
        provider: any PageProvider
    ) {
        self.editionKey = editionKey
        self.pageIndices = pageIndices
        self.provider = provider
    }
}

/// Pure-Swift retention, priority, and interleaving plan for single- and dual-edition prefetching.
struct DualEditionPrefetchSchedule: Sendable, Equatable {
    let keepKeys: Set<PageCacheKey>
    let desiredKeys: [PageCacheKey]
    let priorityKeys: Set<PageCacheKey>

    static func compute(
        around centerPage: Int,
        pageCount: Int,
        editionKey: String,
        config: PageDecodeConfig,
        additionalPages: [Int],
        radius: Int?,
        priorityPages: [Int]?,
        companionEditionKey: String?,
        companionPageIndices: [Int],
        companionPageCount: Int,
        isCached: (PageCacheKey) -> Bool
    ) -> DualEditionPrefetchSchedule {
        let effectiveRadius = radius ?? config.prefetchRadius
        let windowIndices = SpreadLayoutCalculator.prefetchIndices(
            around: centerPage,
            pageCount: pageCount,
            radius: effectiveRadius
        )
        let resolvedPriorityPages = (priorityPages ?? [centerPage]).filter { $0 >= 0 && $0 < pageCount }
        let validAdditional = config.boundedAdditionalPages(
            additionalPages,
            windowPages: windowIndices,
            priorityPages: resolvedPriorityPages,
            pageCount: pageCount
        )

        var keepKeys = Set(windowIndices.map { PageCacheKey(editionKey: editionKey, pageIndex: $0) })
        for page in validAdditional + resolvedPriorityPages {
            keepKeys.insert(PageCacheKey(editionKey: editionKey, pageIndex: page))
        }

        let activeCompanionKey = companionEditionKey.flatMap { $0 != editionKey ? $0 : nil }
        var seenCompanionPages = Set<Int>()
        var validCompanionPages: [Int] = []
        if activeCompanionKey != nil, companionPageCount > 0 {
            for page in companionPageIndices where page >= 0 && page < companionPageCount {
                if seenCompanionPages.insert(page).inserted {
                    validCompanionPages.append(page)
                }
            }
        }
        if let activeCompanionKey {
            for page in validCompanionPages {
                keepKeys.insert(PageCacheKey(editionKey: activeCompanionKey, pageIndex: page))
            }
        }

        let activePriorityKeys = resolvedPriorityPages.map {
            PageCacheKey(editionKey: editionKey, pageIndex: $0)
        }
        let companionPriorityKeys: [PageCacheKey]
        if let activeCompanionKey, let firstCompanion = validCompanionPages.first {
            companionPriorityKeys = [PageCacheKey(editionKey: activeCompanionKey, pageIndex: firstCompanion)]
        } else {
            companionPriorityKeys = []
        }
        let priorityKeySet = Set(activePriorityKeys + companionPriorityKeys)

        let priorityOrder = SpreadLayoutCalculator.prefetchPriorityOrder(
            around: centerPage,
            pageCount: pageCount,
            radius: effectiveRadius
        )
        var seenActiveBackground = Set<PageCacheKey>()
        var activeBackgroundKeys: [PageCacheKey] = []
        for page in priorityOrder + validAdditional {
            let key = PageCacheKey(editionKey: editionKey, pageIndex: page)
            guard !priorityKeySet.contains(key), seenActiveBackground.insert(key).inserted else { continue }
            activeBackgroundKeys.append(key)
        }

        var companionBackgroundKeys: [PageCacheKey] = []
        if let activeCompanionKey {
            companionBackgroundKeys = validCompanionPages.dropFirst().map {
                PageCacheKey(editionKey: activeCompanionKey, pageIndex: $0)
            }
        }

        // Interleave neighbors so companion lookahead/lookbehind does not starve behind all active neighbors.
        var orderedCandidates = activePriorityKeys + companionPriorityKeys
        let maxBackgroundCount = max(activeBackgroundKeys.count, companionBackgroundKeys.count)
        for index in 0..<maxBackgroundCount {
            if index < activeBackgroundKeys.count {
                orderedCandidates.append(activeBackgroundKeys[index])
            }
            if index < companionBackgroundKeys.count {
                orderedCandidates.append(companionBackgroundKeys[index])
            }
        }

        var seen = Set<PageCacheKey>()
        var desiredKeys: [PageCacheKey] = []
        for key in orderedCandidates {
            guard seen.insert(key).inserted else { continue }
            guard !isCached(key) else { continue }
            desiredKeys.append(key)
        }

        return DualEditionPrefetchSchedule(
            keepKeys: keepKeys,
            desiredKeys: desiredKeys,
            priorityKeys: priorityKeySet
        )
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
/// disrupting sibling waiters; cancelling the last waiter cancels the underlying detached task,
/// unless the prefetch window wants the page too.
public actor PageLoadCoordinator<Value: Sendable> {
    private struct InFlightEntry {
        let id: UUID
        let task: Task<Value, Error>
        var waiters: [UUID: CheckedContinuation<Value, Error>]
        /// Active on-demand waiters that requested blocking background prefetches.
        var blockingWaiterIDs: Set<UUID>
        /// Whether the prefetch window wants the page, so that it goes on loading without a waiter.
        var isPrefetch: Bool
        /// Whether this running load occupies a background prefetch concurrency slot.
        var occupiesPrefetchSlot: Bool
        /// Whether background prefetches wait for this priority or on-demand load to finish.
        var blocksBackgroundPrefetches: Bool
    }

    private struct PendingPrefetch {
        let key: PageCacheKey
        let priority: TaskPriority
        let blocksBackgroundPrefetches: Bool
        let shouldSkip: (@Sendable () -> Bool)?
        let operation: @Sendable () async throws -> Value
        let onComplete: (@Sendable (PageCacheKey, Value) -> Void)?
    }

    public let maxConcurrentPrefetches: Int
    private var inFlight: [PageCacheKey: InFlightEntry] = [:]
    private var pendingPrefetches: [PendingPrefetch] = []
    private var latestPrefetchEpoch: UInt64 = 0
    private var prefetchAnchorPage: Int?

    public init(maxConcurrentPrefetches: Int = 2) {
        self.maxConcurrentPrefetches = max(1, maxConcurrentPrefetches)
    }

    /// Keys currently in flight (either on-demand or background prefetch).
    public var inFlightKeys: Set<PageCacheKey> {
        Set(inFlight.keys)
    }

    /// Keys queued for background prefetch behind visible loads or the concurrency limit.
    public var pendingPrefetchKeys: [PageCacheKey] {
        pendingPrefetches.map(\.key)
    }

    private var hasBlockingLoad: Bool {
        inFlight.values.contains { $0.blocksBackgroundPrefetches }
    }

    private var activePrefetchCount: Int {
        inFlight.values.count { $0.occupiesPrefetchSlot }
    }

    /// Loads `key` on demand, coalescing with any active load or promoting an active/queued prefetch.
    ///
    /// On-demand loads never wait behind background prefetches. When `blocksBackgroundPrefetches` is
    /// `true` (default, for the page currently being read), queued background prefetches wait for this
    /// load to finish before starting.
    public func load(
        key: PageCacheKey,
        priority: TaskPriority = .userInitiated,
        blocksBackgroundPrefetches: Bool = true,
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
                    blocksBackgroundPrefetches: blocksBackgroundPrefetches,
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

    /// Queues a background prefetch task for `key`, or adopts the load already in flight.
    public func startPrefetch(
        key: PageCacheKey,
        priority: TaskPriority = .utility,
        operation: @escaping @Sendable () async throws -> Value,
        onComplete: (@Sendable (PageCacheKey, Value) -> Void)? = nil
    ) {
        if let existing = inFlight[key], !existing.task.isCancelled {
            inFlight[key]?.isPrefetch = true
            if !existing.blocksBackgroundPrefetches {
                inFlight[key]?.occupiesPrefetchSlot = true
            }
            return
        }
        if pendingPrefetches.contains(where: { $0.key == key }) {
            return
        }
        pendingPrefetches.append(PendingPrefetch(
            key: key,
            priority: priority,
            blocksBackgroundPrefetches: false,
            shouldSkip: nil,
            operation: operation,
            onComplete: onComplete
        ))
        drainPendingPrefetches()
    }

    /// Atomically replaces the desired prefetch window in one actor turn so overlapping turns never cancel
    /// loads that a newer window counts on. Priority pages run first; background prefetches wait for them
    /// and any on-demand loads, then run at most `maxConcurrentPrefetches` at a time.
    public func updatePrefetches(
        epoch: UInt64,
        anchorPage: Int? = nil,
        keepKeys: Set<PageCacheKey>,
        desiredKeys: [PageCacheKey],
        priorityKeys: Set<PageCacheKey> = [],
        priority: TaskPriority = .utility,
        shouldSkip: @escaping @Sendable (PageCacheKey) -> Bool = { _ in false },
        makeOperation: @Sendable (PageCacheKey) -> @Sendable () async throws -> Value,
        onComplete: (@Sendable (PageCacheKey, Value) -> Void)? = nil
    ) {
        guard epoch >= latestPrefetchEpoch else { return }
        latestPrefetchEpoch = epoch
        prefetchAnchorPage = anchorPage

        for (key, entry) in Array(inFlight) {
            if entry.task.isCancelled {
                inFlight.removeValue(forKey: key)
                continue
            }
            if entry.isPrefetch && !keepKeys.contains(key) {
                if entry.waiters.isEmpty {
                    entry.task.cancel()
                    inFlight.removeValue(forKey: key)
                } else {
                    inFlight[key]?.isPrefetch = false
                    inFlight[key]?.occupiesPrefetchSlot = false
                    inFlight[key]?.blocksBackgroundPrefetches = !entry.blockingWaiterIDs.isEmpty
                }
            }
        }

        for key in keepKeys {
            guard var entry = inFlight[key], !entry.task.isCancelled else { continue }
            entry.isPrefetch = true
            if priorityKeys.contains(key) || !entry.blockingWaiterIDs.isEmpty {
                entry.blocksBackgroundPrefetches = true
                entry.occupiesPrefetchSlot = false
            } else {
                entry.blocksBackgroundPrefetches = false
                entry.occupiesPrefetchSlot = true
            }
            inFlight[key] = entry
        }

        var nextQueue: [PendingPrefetch] = []
        var seen = Set<PageCacheKey>()
        let orderedKeys = desiredKeys.filter { priorityKeys.contains($0) }
            + desiredKeys.filter { !priorityKeys.contains($0) }
        for key in orderedKeys {
            guard seen.insert(key).inserted else { continue }
            guard inFlight[key] == nil, !shouldSkip(key) else { continue }
            let isPriority = priorityKeys.contains(key)
            nextQueue.append(PendingPrefetch(
                key: key,
                priority: isPriority ? .userInitiated : priority,
                blocksBackgroundPrefetches: isPriority,
                shouldSkip: { shouldSkip(key) },
                operation: makeOperation(key),
                onComplete: onComplete
            ))
        }
        pendingPrefetches = nextQueue
        drainPendingPrefetches()
    }

    /// Keeps the loads in flight for `keys` going when their last waiter leaves.
    public func adoptAsPrefetches(keys: Set<PageCacheKey>) {
        for key in keys {
            if let existing = inFlight[key], !existing.task.isCancelled {
                inFlight[key]?.isPrefetch = true
                if !existing.blocksBackgroundPrefetches {
                    inFlight[key]?.occupiesPrefetchSlot = true
                }
            }
        }
    }

    /// Cancels the prefetches matching `keys`. One with active waiters goes on until they leave.
    public func cancelPrefetches(keys: Set<PageCacheKey>) {
        pendingPrefetches.removeAll { keys.contains($0.key) }
        for key in keys {
            guard let entry = inFlight[key], entry.isPrefetch else {
                continue
            }
            if entry.waiters.isEmpty {
                entry.task.cancel()
                inFlight.removeValue(forKey: key)
            } else {
                inFlight[key]?.isPrefetch = false
                inFlight[key]?.occupiesPrefetchSlot = false
                inFlight[key]?.blocksBackgroundPrefetches = !entry.blockingWaiterIDs.isEmpty
            }
        }
        drainPendingPrefetches()
    }

    /// Cancels all background prefetches.
    public func cancelAllPrefetches() {
        pendingPrefetches.removeAll()
        cancelPrefetches(keys: Set(inFlight.keys))
    }

    /// Cancels every in-flight task (both on-demand and prefetch) and unblocks all waiters.
    public func cancelAll() {
        pendingPrefetches.removeAll()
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
        pendingPrefetches.removeAll { $0.key.editionKey == editionKey }
        let matchingKeys = inFlight.keys.filter { $0.editionKey == editionKey }
        for key in matchingKeys {
            guard let entry = inFlight.removeValue(forKey: key) else { continue }
            entry.task.cancel()
            for continuation in entry.waiters.values {
                continuation.resume(throwing: CancellationError())
            }
        }
        drainPendingPrefetches()
    }

    private func registerWaiter(
        waiterID: UUID,
        key: PageCacheKey,
        priority: TaskPriority,
        blocksBackgroundPrefetches: Bool,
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
            if blocksBackgroundPrefetches {
                existing.blockingWaiterIDs.insert(waiterID)
                existing.occupiesPrefetchSlot = false
                existing.blocksBackgroundPrefetches = true
            }
            inFlight[key] = existing
            return
        }

        let wasQueuedAsPrefetch = pendingPrefetches.contains { $0.key == key }
        if wasQueuedAsPrefetch {
            pendingPrefetches.removeAll { $0.key == key }
        }

        startTask(
            key: key,
            priority: priority,
            waiters: [waiterID: continuation],
            blockingWaiterIDs: blocksBackgroundPrefetches ? [waiterID] : [],
            isPrefetch: wasQueuedAsPrefetch,
            occupiesPrefetchSlot: !blocksBackgroundPrefetches && wasQueuedAsPrefetch,
            blocksBackgroundPrefetches: blocksBackgroundPrefetches,
            operation: operation,
            onComplete: onComplete
        )
    }

    private func startTask(
        key: PageCacheKey,
        priority: TaskPriority,
        waiters: [UUID: CheckedContinuation<Value, Error>],
        blockingWaiterIDs: Set<UUID>,
        isPrefetch: Bool,
        occupiesPrefetchSlot: Bool,
        blocksBackgroundPrefetches: Bool,
        operation: @escaping @Sendable () async throws -> Value,
        onComplete: (@Sendable (PageCacheKey, Value) -> Void)?
    ) {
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
            waiters: waiters,
            blockingWaiterIDs: blockingWaiterIDs,
            isPrefetch: isPrefetch,
            occupiesPrefetchSlot: occupiesPrefetchSlot,
            blocksBackgroundPrefetches: blocksBackgroundPrefetches
        )
    }

    private func drainPendingPrefetches() {
        var index = 0
        while index < pendingPrefetches.count {
            let item = pendingPrefetches[index]
            if inFlight[item.key] != nil || item.shouldSkip?() == true {
                pendingPrefetches.remove(at: index)
                continue
            }
            if item.blocksBackgroundPrefetches {
                pendingPrefetches.remove(at: index)
                startTask(
                    key: item.key,
                    priority: item.priority,
                    waiters: [:],
                    blockingWaiterIDs: [],
                    isPrefetch: true,
                    occupiesPrefetchSlot: false,
                    blocksBackgroundPrefetches: true,
                    operation: item.operation,
                    onComplete: item.onComplete
                )
                continue
            }
            index += 1
        }

        while !hasBlockingLoad, let nextIndex = nextBackgroundPrefetchIndex() {
            let item = pendingPrefetches.remove(at: nextIndex)
            if inFlight[item.key] != nil || item.shouldSkip?() == true {
                continue
            }
            startTask(
                key: item.key,
                priority: item.priority,
                waiters: [:],
                blockingWaiterIDs: [],
                isPrefetch: true,
                occupiesPrefetchSlot: true,
                blocksBackgroundPrefetches: false,
                operation: item.operation,
                onComplete: item.onComplete
            )
        }
    }

    private func prefetchDirection(of key: PageCacheKey, from anchor: Int) -> Int {
        key.pageIndex > anchor ? 1 : (key.pageIndex < anchor ? -1 : 0)
    }

    /// Picks the next queued background prefetch to start, or `nil` when concurrency is full.
    ///
    /// Within `maxConcurrentPrefetches`, balances slots between pages ahead of and behind `prefetchAnchorPage`.
    /// When `maxConcurrentPrefetches >= 2` and every occupied slot lies on one side of `prefetchAnchorPage`
    /// (such as adopted cell loads or a shifted anchor), grants one slot to the opposite side so slow pages in
    /// one direction cannot starve the other.
    private func nextBackgroundPrefetchIndex() -> Int? {
        guard !pendingPrefetches.isEmpty else { return nil }
        let underLimit = activePrefetchCount < maxConcurrentPrefetches
        guard let anchor = prefetchAnchorPage else {
            return underLimit ? 0 : nil
        }
        guard underLimit || maxConcurrentPrefetches >= 2 else { return nil }

        var activeDirections = Set<Int>()
        for (key, entry) in inFlight where entry.occupiesPrefetchSlot {
            let dir = prefetchDirection(of: key, from: anchor)
            if dir != 0 { activeDirections.insert(dir) }
        }
        if activeDirections.count == 1,
           let oppositeIndex = pendingPrefetches.firstIndex(where: { item in
               let dir = prefetchDirection(of: item.key, from: anchor)
               return dir != 0 && !activeDirections.contains(dir)
           })
        {
            return oppositeIndex
        }
        return underLimit ? 0 : nil
    }

    private func cancelWaiter(waiterID: UUID, key: PageCacheKey) {
        guard var entry = inFlight[key],
              let continuation = entry.waiters.removeValue(forKey: waiterID)
        else {
            return
        }
        entry.blockingWaiterIDs.remove(waiterID)
        continuation.resume(throwing: CancellationError())

        if entry.waiters.isEmpty {
            if !entry.isPrefetch {
                entry.task.cancel()
                inFlight.removeValue(forKey: key)
            } else {
                entry.blocksBackgroundPrefetches = false
                entry.occupiesPrefetchSlot = true
                inFlight[key] = entry
            }
        } else {
            inFlight[key] = entry
        }
        drainPendingPrefetches()
    }

    private func finish(key: PageCacheKey, entryID: UUID, result: Result<Value, Error>) {
        guard let entry = inFlight[key], entry.id == entryID else {
            return
        }
        inFlight.removeValue(forKey: key)
        for continuation in entry.waiters.values {
            continuation.resume(with: result)
        }
        drainPendingPrefetches()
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
        let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
        return image.map(asOnPaper)
    }

    /// Draws a transparent image on white, as the server does with a page it resizes: the views behind a
    /// page are black. One deeper than 8 bits a channel is drawn at 8, since the memory limits count four
    /// bytes a pixel and the screen shows no more.
    private static func asOnPaper(_ image: CGImage) -> CGImage {
        let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        guard !isOpaque || image.bitsPerPixel > 32 else { return image }
        let isGray = image.colorSpace?.model == .monochrome
        let layout = isGray
            ? CGImageAlphaInfo.none.rawValue
            : CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let fallbackSpace = CGColorSpace(name: isGray ? CGColorSpace.genericGrayGamma2_2 : CGColorSpace.sRGB)
        // Not every colour space can be drawn in at 8 bits.
        for space in [image.colorSpace, fallbackSpace].compactMap({ $0 }) {
            guard let context = CGContext(
                data: nil,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: (image.width * (isGray ? 1 : 4) + 15) & ~15,
                space: space,
                bitmapInfo: layout
            ) else { continue }
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(bounds)
            context.interpolationQuality = .none
            context.draw(image, in: bounds)
            return context.makeImage() ?? image
        }
        return image
    }

    /// Decodes a page at the size `config` gives a page of its shape, a strip wide enough to read.
    public static func decodePage(from data: Data, config: PageDecodeConfig) -> CGImage? {
        let size = probeDimensions(from: data)
        let longEdge = size.map { config.decodedLongEdge(width: $0.width, height: $0.height) }
        return decodeCGImage(from: data, maxPixelSize: longEdge ?? config.maxPixelSize)
    }

    /// Downsamples an already-decoded `CGImage` so its longest edge is at most `maxPixelSize` without upscaling.
    public static func downsampleCGImage(_ image: CGImage, maxPixelSize: Int) -> CGImage? {
        let limit = max(1, maxPixelSize)
        let longEdge = max(image.width, image.height)
        guard longEdge > limit else { return image }
        let scale = Double(limit) / Double(longEdge)
        let targetWidth = max(1, Int((Double(image.width) * scale).rounded()))
        let targetHeight = max(1, Int((Double(image.height) * scale).rounded()))
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let isGray = colorSpace.model == .monochrome
        let bitmapInfo: UInt32 = isGray
            ? CGImageAlphaInfo.none.rawValue
            : CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let fallbackSpace = CGColorSpace(name: isGray ? CGColorSpace.genericGrayGamma2_2 : CGColorSpace.sRGB)
        for space in [colorSpace, fallbackSpace].compactMap({ $0 }) {
            guard let context = CGContext(
                data: nil,
                width: targetWidth,
                height: targetHeight,
                bitsPerComponent: 8,
                bytesPerRow: (targetWidth * (isGray ? 1 : 4) + 15) & ~15,
                space: space,
                bitmapInfo: bitmapInfo
            ) else { continue }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
            if let resized = context.makeImage() {
                return resized
            }
        }
        return image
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
/// Thread-safe store of decoded pages allowing zero-hop synchronous lookups from `@MainActor`.
///
/// Pages live in an `NSCache` at the size they came. What `StripPlan` keeps of the strips is held beside
/// it, and the `NSCache` gives up the memory that takes.
private final class DecodedImageMemoryCache: @unchecked Sendable {
    private struct HeldStrip {
        /// The page as it was first shown, too narrow to read. An `NSCache` short of memory does not drop
        /// the page furthest from the reader first, and one dropped near them would be fetched again.
        var page: UIImage?
        var encoded: Data?
        var image: UIImage?

        var cost: Int {
            [page, image].compactMap { $0 }.reduce(encoded?.count ?? 0) { $0 + DecodedImageMemoryCache.cost(of: $1) }
        }
    }

    private let cache: NSCache<NSString, UIImage>
    private let budget: Int
    private let lock = NSLock()
    private var costs: [PageCacheKey: Int] = [:]
    private var strips: [PageCacheKey: HeldStrip] = [:]
    private var stripsOnScreen: Set<PageCacheKey> = []
    private var stripsWithPageKept: Set<PageCacheKey> = []
    private let notificationCenter: NotificationCenter
    private var observers: [any NSObjectProtocol] = []

    init(config: PageDecodeConfig, notificationCenter: NotificationCenter) {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = config.memoryBudgetBytes
        cache.countLimit = config.countLimit
        self.cache = cache
        budget = config.memoryBudgetBytes
        self.notificationCenter = notificationCenter
        // An `NSCache` empties itself at these times. The strips beside it have to be let go by hand.
        observers = [
            UIApplication.didReceiveMemoryWarningNotification,
            UIApplication.didEnterBackgroundNotification,
        ].map { name in
            notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.dropStripsOffScreen()
            }
        }
    }

    deinit {
        observers.forEach(notificationCenter.removeObserver)
    }

    /// The page at reading width if it is held so, and else as it came.
    func image(for key: PageCacheKey) -> UIImage? {
        stripImage(for: key) ?? pageImage(for: key)
    }

    func pageImage(for key: PageCacheKey) -> UIImage? {
        lock.withLock { strips[key]?.page } ?? cache.object(forKey: key.storageKey as NSString)
    }

    func setPageImage(_ image: UIImage, for key: PageCacheKey) {
        let cost = Self.cost(of: image)
        lock.withLock {
            costs[key] = cost
            if stripsWithPageKept.contains(key) { strips[key, default: HeldStrip()].page = image }
        }
        cache.setObject(image, forKey: key.storageKey as NSString, cost: cost)
    }

    func stripImage(for key: PageCacheKey) -> UIImage? {
        lock.withLock { strips[key]?.image }
    }

    func encodedStrip(for key: PageCacheKey) -> Data? {
        lock.withLock { strips[key]?.encoded }
    }

    func holdStrip(_ image: UIImage, for key: PageCacheKey) {
        lock.withLock { strips[key, default: HeldStrip()].image = image }
    }

    func holdEncodedStrip(_ data: Data, for key: PageCacheKey) {
        lock.withLock { strips[key, default: HeldStrip()].encoded = data }
    }

    var holdsStrips: Bool {
        lock.withLock { !strips.isEmpty }
    }

    #if DEBUG
    func dropPagesNotHeld() {
        cache.removeAllObjects()
    }
    #endif

    /// Memory left for strips beside the pages in `window`, which are fetched again if they do not fit.
    func roomForStrips(besides window: [PageCacheKey]) -> Int {
        max(0, budget - lock.withLock { pageCost(of: window) })
    }

    /// Lets go of every strip not named, and gives the other pages the memory that is left, or at least
    /// what the ones in `window` take.
    func keepStrips(
        pages: Set<PageCacheKey>,
        encoded: Set<PageCacheKey>,
        decoded: Set<PageCacheKey>,
        onScreen: Set<PageCacheKey>,
        besides window: [PageCacheKey]
    ) {
        lock.withLock {
            // Held here, a page can be the only copy, and one still near the reader would be fetched again.
            var returned: [PageCacheKey: UIImage] = [:]
            for key in Set(strips.keys).union(pages) {
                let strip = strips[key]
                if !pages.contains(key), window.contains(key) { returned[key] = strip?.page }
                let kept = HeldStrip(
                    page: pages.contains(key) ? strip?.page ?? cache.object(forKey: key.storageKey as NSString) : nil,
                    encoded: encoded.contains(key) ? strip?.encoded : nil,
                    image: decoded.contains(key) ? strip?.image : nil
                )
                strips[key] = kept.cost > 0 ? kept : nil
            }
            stripsOnScreen = onScreen
            stripsWithPageKept = pages
            let held = strips.values.reduce(0) { $0 + $1.cost }
            let limit = min(budget, max(budget - held, pageCost(of: window.filter { !pages.contains($0) })))
            // A limit of zero means none.
            if cache.totalCostLimit != max(1, limit) { cache.totalCostLimit = max(1, limit) }
            // Before the lock goes, or a page could be looked for while it is in neither place.
            for (key, page) in returned {
                cache.setObject(page, forKey: key.storageKey as NSString, cost: Self.cost(of: page))
            }
        }
    }

    /// Evicts cached pages outside `keepKeys` (furthest from `centerPage` first) only when the budget
    /// lacks headroom for the incoming window pages, so `NSCache` does not drop a page inside the window.
    func evictStalePagesIfNeeded(
        keeping keepKeys: Set<PageCacheKey>,
        centerPage: Int,
        incomingPageCount: Int
    ) {
        guard incomingPageCount > 0 else { return }
        let toRemove: [PageCacheKey] = lock.withLock {
            let heldStrips = strips.values.reduce(0) { $0 + $1.cost }
            let effectiveLimit = max(1, budget - heldStrips)
            var liveEntries: [(key: PageCacheKey, cost: Int)] = []
            var currentCost = 0
            var maxCost = 0
            for (key, cost) in costs {
                if cache.object(forKey: key.storageKey as NSString) != nil {
                    liveEntries.append((key: key, cost: cost))
                    currentCost += cost
                    maxCost = max(maxCost, cost)
                }
            }
            guard maxCost > 0 else { return [] }
            let needed = incomingPageCount * maxCost
            guard currentCost + needed > effectiveLimit else { return [] }
            let outside = liveEntries
                .filter { !keepKeys.contains($0.key) }
                .sorted { abs($0.key.pageIndex - centerPage) > abs($1.key.pageIndex - centerPage) }
            var removed: [PageCacheKey] = []
            for entry in outside {
                guard currentCost + needed > effectiveLimit else { break }
                removed.append(entry.key)
                currentCost -= entry.cost
            }
            return removed
        }
        for key in toRemove {
            cache.removeObject(forKey: key.storageKey as NSString)
        }
    }

    func removeAll() {
        cache.removeAllObjects()
        lock.withLock { strips.removeAll() }
    }

    private func dropStripsOffScreen() {
        lock.withLock {
            strips = strips.filter { stripsOnScreen.contains($0.key) }.mapValues {
                HeldStrip(page: $0.page, image: $0.image)
            }
        }
    }

    /// One not decoded yet is taken to be as large as the largest, or the room would shrink as it comes in.
    private func pageCost(of window: [PageCacheKey]) -> Int {
        let guess = window.compactMap { costs[$0] }.max() ?? 0
        return window.reduce(0) { $0 + (costs[$1] ?? guess) }
    }

    static func cost(of image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return cgImage.bytesPerRow * cgImage.height
        }
        let pixels = image.size.width * image.scale * image.size.height * image.scale
        return max(1, Int(pixels * 4))
    }
}

/// Decodes strips one at a time, across readers: decoding one takes its full size in memory for a moment.
actor StripDecodeQueue {
    static let shared = StripDecodeQueue()

    func run(_ decode: @Sendable () -> UIImage?) throws -> UIImage? {
        try Task.checkCancellation()
        return autoreleasepool { decode() }
    }
}

/// Bounded, edition-scoped page prefetch and off-main-thread image decode cache.
///
/// Decodes images off the main actor via `CGImageSourceCreateThumbnailAtIndex` and
/// `UIImage.preparingForDisplay()`, coalesces duplicate in-flight loads with waiter-tracked
/// cancellation, notifies listeners of decoded dimensions (for dynamic spread detection),
/// and cancels stale prefetch tasks outside the active window.
///
/// A long strip is shown first as `pageData` gives it, decoded like any page and too narrow to read.
/// Told which pages are on screen, the cache then decodes the strips there and next in line from their
/// original pages, as `StripPlan` orders it, and hands each to the strip handler.
public actor PagePrefetchCache {
    public typealias DimensionsHandler = @Sendable (_ key: PageCacheKey, _ width: Int, _ height: Int) -> Void
    public typealias StripHandler = @Sendable (_ key: PageCacheKey, _ image: UIImage) -> Void

    /// The pages on screen, the reader's own first, and where their edition comes from.
    private struct Reading {
        let pages: [Int]
        let pageCount: Int
        let editionKey: String
        let provider: any PageProvider

        func key(_ page: Int) -> PageCacheKey {
            PageCacheKey(editionKey: editionKey, pageIndex: page)
        }
    }

    private struct RunningStep {
        let id: UUID
        let editionKey: String
        let step: StripPlan.Step
        let task: Task<Void, Never>
        /// Set when the app has been away since the step began, and its connection may be lost.
        var wasAppAway = false
    }

    public let config: PageDecodeConfig
    private let memoryCache: DecodedImageMemoryCache
    private let coordinator = PageLoadCoordinator<UIImage>()
    private var dimensionsHandler: DimensionsHandler?
    private var stripHandler: StripHandler?

    private var reading: Reading?
    /// Every strip met so far, so that one returned to is known for what it is.
    private var strips: [PageCacheKey: StripRecord] = [:]
    /// Strips whose original turned out to be no wider than the page shown.
    private var stripsShownWhole: Set<PageCacheKey> = []
    /// Pages that have loaded or failed to at least once, strips or not.
    private var pagesSettled: Set<PageCacheKey> = []
    private var runningStep: RunningStep?
    /// Set while originals cannot be had. Only pages on screen are asked for then.
    private var isOriginalFetchFailing = false
    /// Monotonic epoch ordering `prefetch` calls atomically inside `coordinator`.
    private var prefetchEpoch: UInt64 = 0
    /// Set from outside the actor, so that whatever already waits for its turn here finds it.
    private let closed = OSAllocatedUnfairLock(initialState: false)

    public init(
        config: PageDecodeConfig = .default,
        notificationCenter: NotificationCenter = .default,
        onDimensionsDecoded: DimensionsHandler? = nil
    ) {
        self.config = config
        self.memoryCache = DecodedImageMemoryCache(config: config, notificationCenter: notificationCenter)
        self.dimensionsHandler = onDimensionsDecoded
    }

    /// Sets or replaces the callback invoked whenever a page image finishes decoding (on-demand or prefetch).
    public func setDimensionsHandler(_ handler: DimensionsHandler?) {
        dimensionsHandler = handler
    }

    /// Sets or replaces the callback invoked whenever a strip has been decoded at reading width.
    public func setStripHandler(_ handler: StripHandler?) {
        stripHandler = handler
    }

    /// Synchronous RAM cache check safe to call directly on `@MainActor` inside `cellForItemAt`.
    nonisolated public func cachedImage(editionKey: String, pageIndex: Int) -> UIImage? {
        memoryCache.image(for: PageCacheKey(editionKey: editionKey, pageIndex: pageIndex))
    }

    /// The page as `pageData` gave it, a strip included.
    nonisolated public func cachedPage(editionKey: String, pageIndex: Int) -> UIImage? {
        memoryCache.pageImage(for: PageCacheKey(editionKey: editionKey, pageIndex: pageIndex))
    }

    #if DEBUG
    /// Does what an `NSCache` may do by itself at any time, so that a test need not wait for it.
    nonisolated func dropPagesNotHeld() {
        memoryCache.dropPagesNotHeld()
    }
    #endif

    /// Whether any strip is held. Strips fill the memory, and a page loaded past the prefetch window then pushes
    /// out others, which have to be fetched again.
    nonisolated var holdsStrips: Bool {
        memoryCache.holdsStrips
    }

    /// The page at reading width, if it is a strip and held so.
    nonisolated public func cachedStrip(editionKey: String, pageIndex: Int) -> UIImage? {
        memoryCache.stripImage(for: PageCacheKey(editionKey: editionKey, pageIndex: pageIndex))
    }

    /// Fetches and decodes a page off the main thread, coalescing with any existing load for the same key.
    /// Cancelling the caller cancels the underlying decode task if no other waiters remain.
    public func image(
        for pageIndex: Int,
        editionKey: String,
        provider: any PageProvider,
        priority: TaskPriority = .userInitiated,
        blocksPrefetches: Bool = true
    ) async throws -> UIImage {
        let key = PageCacheKey(editionKey: editionKey, pageIndex: pageIndex)
        if let cached = memoryCache.image(for: key) {
            return cached
        }

        let cache = memoryCache
        let onDimensions = dimensionsHandler

        return try await coordinator.load(
            key: key,
            priority: priority,
            blocksBackgroundPrefetches: blocksPrefetches,
            operation: loadOperation(for: key, provider: provider),
            onComplete: { completedKey, decoded in
                cache.setPageImage(decoded, for: completedKey)
                Self.notifyDimensions(decoded, key: completedKey, handler: onDimensions)
            }
        )
    }

    /// Schedules background prefetching anchored around `centerPage ± radius` and cancels stale prefetch tasks.
    ///
    /// Pass `additionalPages` (e.g. from `UICollectionViewDataSourcePrefetching`) to warm extra
    /// pages without shifting the `centerPage ± radius` cancellation window. `priorityPages` names
    /// the visible slot's pages (defaulting to `[centerPage]`) that load ahead of background neighbors.
    /// Pass `companion` in Compare mode to retain and prefetch companion edition pages alongside the
    /// active window without cross-edition eviction or cancellation.
    public func prefetch(
        around centerPage: Int,
        pageCount: Int,
        editionKey: String,
        provider: any PageProvider,
        additionalPages: [Int] = [],
        radius: Int? = nil,
        priorityPages: [Int]? = nil,
        companion: ComparePrefetchWindow? = nil
    ) async {
        guard !isClosed, pageCount > 0 else { return }
        let cache = memoryCache
        let schedule = DualEditionPrefetchSchedule.compute(
            around: centerPage,
            pageCount: pageCount,
            editionKey: editionKey,
            config: config,
            additionalPages: additionalPages,
            radius: radius,
            priorityPages: priorityPages,
            companionEditionKey: companion?.editionKey,
            companionPageIndices: companion?.pageIndices ?? [],
            companionPageCount: companion?.provider.pageCount ?? 0,
            isCached: { cache.image(for: $0) != nil }
        )

        memoryCache.evictStalePagesIfNeeded(
            keeping: schedule.keepKeys,
            centerPage: centerPage,
            incomingPageCount: schedule.desiredKeys.count
        )

        prefetchEpoch &+= 1
        let epoch = prefetchEpoch
        let onDimensions = dimensionsHandler

        await coordinator.updatePrefetches(
            epoch: epoch,
            anchorPage: centerPage,
            keepKeys: schedule.keepKeys,
            desiredKeys: schedule.desiredKeys,
            priorityKeys: schedule.priorityKeys,
            priority: .utility,
            shouldSkip: { [weak self] key in
                guard let self, !self.isClosed else { return true }
                return cache.image(for: key) != nil
            },
            makeOperation: { key in
                let targetProvider: any PageProvider
                if let companion, companion.editionKey != editionKey, key.editionKey == companion.editionKey {
                    targetProvider = companion.provider
                } else {
                    targetProvider = provider
                }
                return self.loadOperation(for: key, provider: targetProvider)
            },
            onComplete: { completedKey, decoded in
                cache.setPageImage(decoded, for: completedKey)
                Self.notifyDimensions(decoded, key: completedKey, handler: onDimensions)
            }
        )
    }

    /// Cancels all background prefetch tasks without interrupting visible on-demand loads or purging RAM.
    public func cancelAllPrefetches() async {
        await coordinator.cancelAllPrefetches()
    }

    /// Cancels every in-flight task (both on-demand and prefetch) without purging already-decoded images.
    public func cancelAll() async {
        stopStrips()
        await coordinator.cancelAll()
    }

    /// Whether the reader has closed, and nothing more is loaded for it.
    nonisolated var isClosed: Bool { closed.withLock { $0 } }

    /// Ends the cache's work for good. From this call on nothing begins, whatever was waiting to, and what is
    /// under way is cancelled.
    nonisolated func close() {
        closed.withLock { $0 = true }
        Task {
            await setDimensionsHandler(nil)
            await setStripHandler(nil)
            await cancelAll()
        }
    }

    /// Cancels all in-flight tasks and purges the decoded image cache.
    public func clearAll() async {
        stopStrips()
        await coordinator.cancelAll()
        memoryCache.removeAll()
    }

    /// Fetches a page and decodes it like any other, a strip included, so that it shows soon.
    private nonisolated func loadOperation(
        for key: PageCacheKey,
        provider: any PageProvider
    ) -> @Sendable () async throws -> UIImage {
        let maxPixelSize = config.maxPixelSize
        let cache = memoryCache
        return { [weak self] in
            do {
                try Task.checkCancellation()
                guard self?.isClosed == false else { throw CancellationError() }
                let held = cache.encodedStrip(for: key)
                let data: Data
                if let held {
                    data = held
                } else {
                    data = try await provider.pageData(at: key.pageIndex)
                    await self?.noteAnswer(from: key.editionKey)
                }
                try Task.checkCancellation()
                guard !data.isEmpty else {
                    throw PagePrefetchError.emptyData
                }
                guard let decoded = Self.decodePage(from: data, maxPixelSize: maxPixelSize) else {
                    throw PagePrefetchError.decodeFailed(pageIndex: key.pageIndex)
                }
                try Task.checkCancellation()
                await self?.notePage(
                    key,
                    data: data,
                    shownSize: decoded.size,
                    fittedLongEdge: held == nil ? provider.fittedLongEdge : nil
                )
                return decoded
            } catch {
                if !Task.isCancelled { await self?.noteFailedPage(key) }
                throw error
            }
        }
    }

    // MARK: - Strips at reading width

    /// Tells the cache which pages are on screen, the reader's own first, so that the strips there are
    /// the first to be decoded wide enough to read.
    public func setPagesOnScreen(
        _ pages: [Int],
        pageCount: Int,
        editionKey: String,
        provider: any PageProvider
    ) {
        let before = reading?.editionKey == editionKey ? reading?.pages ?? [] : []
        if reading?.editionKey != editionKey { isOriginalFetchFailing = false }
        let reading = Reading(pages: pages, pageCount: pageCount, editionKey: editionKey, provider: provider)
        self.reading = reading
        // A strip that was in view before its turn came is come to once it is the reader's own page.
        for page in pages where !before.contains(page) || (page == pages.first && page != before.first) {
            strips[reading.key(page)]?.retry(for: .visit)
        }
        advanceStrips()
    }

    /// Forgets which originals could not be had, for a reader who returns to the app. The system ends the
    /// connections of an app it suspends, and the request under way may be found to have failed only now.
    public func retryAfterAppWasAway() {
        runningStep?.wasAppAway = true
        isOriginalFetchFailing = false
        for key in strips.keys { strips[key]?.forgetFailure() }
        advanceStrips()
    }

    /// Records that the edition's server can be reached.
    private func noteAnswer(from editionKey: String) {
        for key in strips.keys where key.editionKey == editionKey {
            strips[key]?.retry(for: .answer)
        }
    }

    /// Records a page that could not be loaded. The strips around it no longer wait for it.
    private func noteFailedPage(_ key: PageCacheKey) {
        pagesSettled.insert(key)
        advanceStrips()
    }

    /// Records a page that has loaded, and whether it is a strip shown too narrow to read. Without a
    /// `fittedLongEdge` its data is the original already.
    private func notePage(_ key: PageCacheKey, data: Data, shownSize: CGSize, fittedLongEdge: Int?) {
        pagesSettled.insert(key)
        if PageShape.isStrip(width: Int(shownSize.width), height: Int(shownSize.height)),
           !stripsShownWhole.contains(key),
           let size = PageImageDecoder.probeDimensions(from: data)
        {
            if let fittedLongEdge {
                if size.height >= fittedLongEdge { strips[key] = strips[key] ?? StripRecord() }
            } else {
                holdOriginal(data, size: size, for: key, shownWidth: Int(shownSize.width))
            }
        }
        advanceStrips()
    }

    private func holdOriginal(_ data: Data, size: (width: Int, height: Int), for key: PageCacheKey, shownWidth: Int) {
        let longEdge = min(config.decodedLongEdge(width: size.width, height: size.height), size.height)
        let width = size.width * longEdge / size.height
        guard PageShape.isStrip(width: size.width, height: size.height), width > shownWidth else {
            strips[key] = nil
            stripsShownWhole.insert(key)
            return
        }
        strips[key, default: StripRecord()].encodedBytes = data.count
        strips[key]?.decodedBytes = width * longEdge * 4
        // Without a place to read from there is nothing to say what to let go of again.
        if reading != nil { memoryCache.holdEncodedStrip(data, for: key) }
    }

    /// Lets go of the strips the reader has left behind and takes the next step for the ones ahead.
    private func advanceStrips() {
        // The last record can go while the memory still holds its page, which is let go of below.
        guard !isClosed, let reading, let readerPage = reading.pages.first,
              !strips.isEmpty || memoryCache.holdsStrips
        else { return }
        let window = SpreadLayoutCalculator.prefetchIndices(
            around: readerPage,
            pageCount: reading.pageCount,
            radius: config.prefetchRadius
        )
        let windowKeys = window.map(reading.key)
        // A failure is forgotten once the reader has gone, or one lost connection would last for good.
        for key in strips.keys where !windowKeys.contains(key) {
            strips[key]?.forgetFailure()
        }

        var records: [Int: StripRecord] = [:]
        for (key, record) in strips where key.editionKey == reading.editionKey {
            var record = record
            record.holdsEncoded = memoryCache.encodedStrip(for: key) != nil
            record.holdsDecoded = memoryCache.stripImage(for: key) != nil
            records[key.pageIndex] = record
        }
        let running = runningStep.flatMap { $0.editionKey == reading.editionKey ? $0.step : nil }
        let plan = StripPlan.compute(
            pagesOnScreen: reading.pages,
            pageCount: reading.pageCount,
            radius: config.prefetchRadius,
            strips: records,
            running: running,
            settled: Set((reading.pages + window).filter { pagesSettled.contains(reading.key($0)) }),
            fetchesAhead: !isOriginalFetchFailing,
            imageLimit: config.stripByteLimit,
            room: memoryCache.roomForStrips(besides: windowKeys)
        )
        memoryCache.keepStrips(
            pages: Set(windowKeys.filter { strips[$0] != nil }),
            encoded: Set(plan.keptEncoded.map(reading.key)),
            decoded: Set(plan.keptDecoded.map(reading.key)),
            onScreen: Set(reading.pages.map(reading.key)),
            besides: windowKeys
        )
        if let running, running == plan.next { return }
        runningStep?.task.cancel()
        runningStep = nil
        if let next = plan.next { start(next, in: reading) }
    }

    private func start(_ step: StripPlan.Step, in reading: Reading) {
        let id = UUID()
        let task: Task<Void, Never>
        switch step {
        case let .fetch(page):
            let provider = reading.provider
            let key = reading.key(page)
            task = Task.detached(priority: reading.pages.contains(page) ? .userInitiated : .utility) { [weak self] in
                let data = try? await provider.originalPageData(at: page)
                await self?.finishFetch(id, of: key, data: data)
            }
        case let .decode(page):
            let key = reading.key(page)
            let config = config
            let encoded = memoryCache.encodedStrip(for: key)
            // Never in the background: a page that comes on screen meanwhile waits for it.
            task = Task.detached(priority: .userInitiated) { [weak self] in
                let image = try? await StripDecodeQueue.shared.run {
                    encoded.flatMap { PageImageDecoder.decodePage(from: $0, config: config) }.map(Self.prepared)
                }
                await self?.finishDecode(id, of: key, image: image)
            }
        }
        runningStep = RunningStep(id: id, editionKey: reading.editionKey, step: step, task: task)
    }

    private func finishFetch(_ id: UUID, of key: PageCacheKey, data: Data?) {
        guard let step = runningStep, step.id == id else { return }
        runningStep = nil
        if let data, let size = PageImageDecoder.probeDimensions(from: data) {
            isOriginalFetchFailing = false
            noteAnswer(from: key.editionKey)
            let shownWidth = memoryCache.pageImage(for: key).map { Int($0.size.width) } ?? 0
            holdOriginal(data, size: size, for: key, shownWidth: shownWidth)
        } else if !step.wasAppAway {
            let isRetry = strips[key]?.retries.isEmpty == false
            // A strip that fails again may be the only one that does, so the others are still fetched ahead.
            if !isRetry { isOriginalFetchFailing = true }
            // One asked for ahead of time gets another chance when the reader comes to it.
            if isRetry || reading?.pages.contains(key.pageIndex) == true { strips[key]?.failure = .fetch }
        }
        advanceStrips()
    }

    private func finishDecode(_ id: UUID, of key: PageCacheKey, image: UIImage?) {
        guard runningStep?.id == id else { return }
        runningStep = nil
        if let image {
            strips[key]?.decodedBytes = DecodedImageMemoryCache.cost(of: image)
            memoryCache.holdStrip(image, for: key)
            stripHandler?(key, image)
        } else {
            strips[key]?.failure = .decode
        }
        advanceStrips()
    }

    private func stopStrips() {
        reading = nil
        runningStep?.task.cancel()
        runningStep = nil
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

    private nonisolated static func decodePage(from data: Data, maxPixelSize: Int) -> UIImage? {
        if let cgImage = PageImageDecoder.decodeCGImage(from: data, maxPixelSize: maxPixelSize) {
            return prepared(cgImage)
        }
        if let fallback = UIImage(data: data) {
            return fallback.preparingForDisplay() ?? fallback
        }
        return nil
    }

    private nonisolated static func prepared(_ cgImage: CGImage) -> UIImage {
        let image = UIImage(cgImage: cgImage)
        return image.preparingForDisplay() ?? image
    }
}
#endif
