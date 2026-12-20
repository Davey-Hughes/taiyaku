import Foundation
import os
import Testing
@testable import ReaderEngine

/// The prefetch window and a cell on screen can want the same page, and either can let go of it first.
@Suite(.timeLimit(.minutes(1)))
struct PageLoadCoordinatorTests {
    private let coordinator = PageLoadCoordinator<String>()
    private let key = PageCacheKey(editionKey: "ja", pageIndex: 7)

    /// Starts a load that a cell waits for, and returns once it is in flight.
    private func startLoad() async throws -> Task<String, Error> {
        let waiter = Task {
            try await coordinator.load(key: key, operation: Self.neverEnds)
        }
        try await waitUntil("the load was in flight") { await coordinator.inFlightKeys.contains(key) }
        // Time to join, where a prefetch had the key in flight already.
        try await Task.sleep(for: .milliseconds(50))
        return waiter
    }

    private static let neverEnds: @Sendable () async throws -> String = {
        try await Task.sleep(for: .seconds(60))
        return "unexpected"
    }

    private func cancelAndSettle(_ waiter: Task<String, Error>) async throws {
        waiter.cancel()
        let outcome = try await outcome(of: waiter, "the load let go of its waiter")
        #expect(throws: CancellationError.self) { try outcome.get() }
    }

    @Test func aPrefetchedPageGoesOnLoadingWhenItsCellLeaves() async throws {
        await coordinator.startPrefetch(key: key, operation: Self.neverEnds)
        try await cancelAndSettle(startLoad())
        #expect(await coordinator.inFlightKeys == [key])
        await coordinator.cancelAll()
    }

    @Test func aPageTheWindowTakesUpWhileItsCellWaitsGoesOnLoadingToo() async throws {
        let waiter = try await startLoad()
        await coordinator.startPrefetch(key: key, operation: Self.neverEnds)
        try await cancelAndSettle(waiter)
        #expect(await coordinator.inFlightKeys == [key])

        let other = PageLoadCoordinator<String>()
        let second = Task { try await other.load(key: key, operation: Self.neverEnds) }
        try await waitUntil("the second load was in flight") { await !other.inFlightKeys.isEmpty }
        await other.adoptAsPrefetches(keys: [key])
        try await cancelAndSettle(second)
        #expect(await other.inFlightKeys == [key])
        await coordinator.cancelAll()
        await other.cancelAll()
    }

    @Test func aPageTheWindowLetsGoOfStopsOnceItsCellLeaves() async throws {
        await coordinator.startPrefetch(key: key, operation: Self.neverEnds)
        let waiter = try await startLoad()
        await coordinator.cancelPrefetches(keys: [key])
        #expect(await coordinator.inFlightKeys == [key])
        try await cancelAndSettle(waiter)
        #expect(await coordinator.inFlightKeys.isEmpty)
    }

    private func pageKey(_ index: Int) -> PageCacheKey {
        PageCacheKey(editionKey: "ja", pageIndex: index)
    }

    /// A non-blocking cell load already in flight counts against its direction once the window adopts it,
    /// so finishing the reader's page does not launch a second load on the same side.
    @Test func aCellLoadInTheWindowCountsTowardItsDirection() async throws {
        let page25Gate = AsyncStream<Void>.makeStream()
        let page24Gate = AsyncStream<Void>.makeStream()
        let started = OSAllocatedUnfairLock<Set<Int>>(initialState: [])
        let completed = OSAllocatedUnfairLock<Set<Int>>(initialState: [])

        let waiter25 = Task {
            try await coordinator.load(key: pageKey(25), blocksBackgroundPrefetches: true) {
                _ = started.withLock { $0.insert(25) }
                for await _ in page25Gate.stream { break }
                return "25"
            }
        }
        let waiter26 = Task {
            try await coordinator.load(key: pageKey(26), blocksBackgroundPrefetches: false) {
                _ = started.withLock { $0.insert(26) }
                return try await Self.neverEnds()
            }
        }
        try await waitUntil("pages 25 and 26 in flight") {
            await coordinator.inFlightKeys.isSuperset(of: [pageKey(25), pageKey(26)])
        }

        let window = (22...28).map(pageKey)
        let desired = [25, 26, 24, 27, 23, 28, 22].map(pageKey)
        await coordinator.updatePrefetches(
            epoch: 1,
            anchorPage: 25,
            keepKeys: Set(window),
            desiredKeys: desired,
            priorityKeys: [pageKey(25)],
            makeOperation: { key in
                {
                    _ = started.withLock { $0.insert(key.pageIndex) }
                    if key.pageIndex == 24 {
                        for await _ in page24Gate.stream { break }
                    } else if key.pageIndex > 25 {
                        return try await Self.neverEnds()
                    }
                    return "\(key.pageIndex)"
                }
            },
            onComplete: { key, _ in
                _ = completed.withLock { $0.insert(key.pageIndex) }
            }
        )

        page25Gate.continuation.yield()
        page25Gate.continuation.finish()
        _ = try await waiter25.value

        try await waitUntil("page 24 started") { started.withLock { $0.contains(24) } }
        try await cancelAndSettle(waiter26)
        #expect(await !coordinator.inFlightKeys.contains(pageKey(27)))
        #expect(!started.withLock { $0.contains(27) })

        page24Gate.continuation.yield()
        page24Gate.continuation.finish()
        try await waitUntil("pages 22...24 completed") {
            completed.withLock { Set(22...24).isSubset(of: $0) }
        }
        await coordinator.cancelAll()
    }

    /// Two slow cells adopted from ahead of the anchor hold both slots, yet pages behind still load one at
    /// a time while a third page ahead stays queued.
    @Test func twoSlowCellsAheadDoNotStarvePagesBehind() async throws {
        let page25Gate = AsyncStream<Void>.makeStream()
        let page24Gate = AsyncStream<Void>.makeStream()
        let state = OSAllocatedUnfairLock(initialState: (
            started: Set<Int>(),
            completed: Set<Int>(),
            activeBehind: 0,
            maxActiveBehind: 0
        ))

        let waiter25 = Task {
            try await coordinator.load(key: pageKey(25), blocksBackgroundPrefetches: true) {
                for await _ in page25Gate.stream { break }
                return "25"
            }
        }
        let waiter26 = Task {
            try await coordinator.load(key: pageKey(26), blocksBackgroundPrefetches: false, operation: Self.neverEnds)
        }
        let waiter27 = Task {
            try await coordinator.load(key: pageKey(27), blocksBackgroundPrefetches: false, operation: Self.neverEnds)
        }
        try await waitUntil("pages 25...27 in flight") {
            await coordinator.inFlightKeys.isSuperset(of: [pageKey(25), pageKey(26), pageKey(27)])
        }

        let window = (22...28).map(pageKey)
        let desired = [25, 26, 24, 27, 23, 28, 22].map(pageKey)
        await coordinator.updatePrefetches(
            epoch: 1,
            anchorPage: 25,
            keepKeys: Set(window),
            desiredKeys: desired,
            priorityKeys: [pageKey(25)],
            makeOperation: { key in
                {
                    state.withLock { s in
                        s.started.insert(key.pageIndex)
                        if key.pageIndex < 25 {
                            s.activeBehind += 1
                            s.maxActiveBehind = max(s.maxActiveBehind, s.activeBehind)
                        }
                    }
                    defer {
                        if key.pageIndex < 25 {
                            state.withLock { $0.activeBehind -= 1 }
                        }
                    }
                    if key.pageIndex == 24 {
                        for await _ in page24Gate.stream { break }
                    } else if key.pageIndex > 25 {
                        return try await Self.neverEnds()
                    } else {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    return "\(key.pageIndex)"
                }
            },
            onComplete: { key, _ in
                _ = state.withLock { $0.completed.insert(key.pageIndex) }
            }
        )

        try await cancelAndSettle(waiter26)
        try await cancelAndSettle(waiter27)
        page25Gate.continuation.yield()
        page25Gate.continuation.finish()
        _ = try await waiter25.value

        try await waitUntil("page 24 started") { state.withLock { $0.started.contains(24) } }
        let inFlightDuring24 = await coordinator.inFlightKeys
        #expect(!inFlightDuring24.contains(pageKey(23)))
        #expect(!inFlightDuring24.contains(pageKey(22)))

        page24Gate.continuation.yield()
        page24Gate.continuation.finish()
        try await waitUntil("pages 22...24 completed") {
            state.withLock { Set(22...24).isSubset(of: $0.completed) }
        }
        let summary = state.withLock { $0 }
        #expect(summary.maxActiveBehind == 1)
        #expect(!summary.started.contains(28))
        await coordinator.cancelAll()
    }

    /// Stepping back while two slow prefetches ahead are already running still loads the new page behind.
    @Test func movingTheAnchorBehindTwoSlowPrefetchesStillLoadsBehind() async throws {
        let started = OSAllocatedUnfairLock<Set<Int>>(initialState: [])
        let completed = OSAllocatedUnfairLock<Set<Int>>(initialState: [])

        await coordinator.updatePrefetches(
            epoch: 1,
            anchorPage: 26,
            keepKeys: Set([27, 28].map(pageKey)),
            desiredKeys: [27, 28].map(pageKey),
            priorityKeys: [],
            makeOperation: { key in
                {
                    _ = started.withLock { $0.insert(key.pageIndex) }
                    return try await Self.neverEnds()
                }
            }
        )
        try await waitUntil("pages 27 and 28 in flight") {
            await coordinator.inFlightKeys == [pageKey(27), pageKey(28)]
        }

        await coordinator.updatePrefetches(
            epoch: 2,
            anchorPage: 25,
            keepKeys: Set((22...28).map(pageKey)),
            desiredKeys: [26, 22].map(pageKey),
            priorityKeys: [],
            makeOperation: { key in
                {
                    _ = started.withLock { $0.insert(key.pageIndex) }
                    if key.pageIndex > 25 {
                        return try await Self.neverEnds()
                    }
                    return "\(key.pageIndex)"
                }
            },
            onComplete: { key, _ in
                _ = completed.withLock { $0.insert(key.pageIndex) }
            }
        )

        try await waitUntil("page 22 completed") { completed.withLock { $0.contains(22) } }
        #expect(!started.withLock { $0.contains(26) })
        await coordinator.cancelAll()
    }

    /// A page dropped from the prefetch window while a cell still waits for it no longer occupies a slot
    /// in the new window.
    @Test func aDroppedPrefetchWithAnActiveWaiterReleasesItsSlot() async throws {
        let completed = OSAllocatedUnfairLock<Set<Int>>(initialState: [])

        let waiter20 = Task {
            try await coordinator.load(key: pageKey(20), blocksBackgroundPrefetches: false, operation: Self.neverEnds)
        }
        let waiter21 = Task {
            try await coordinator.load(key: pageKey(21), blocksBackgroundPrefetches: false, operation: Self.neverEnds)
        }
        try await waitUntil("pages 20 and 21 in flight") {
            await coordinator.inFlightKeys == [pageKey(20), pageKey(21)]
        }

        await coordinator.updatePrefetches(
            epoch: 1,
            anchorPage: 19,
            keepKeys: [pageKey(20), pageKey(21)],
            desiredKeys: [],
            priorityKeys: [],
            makeOperation: { _ in Self.neverEnds }
        )
        await coordinator.updatePrefetches(
            epoch: 2,
            anchorPage: 5,
            keepKeys: [pageKey(6), pageKey(7)],
            desiredKeys: [pageKey(6), pageKey(7)],
            priorityKeys: [],
            makeOperation: { key in { "\(key.pageIndex)" } },
            onComplete: { key, _ in _ = completed.withLock { $0.insert(key.pageIndex) } }
        )
        #expect(await coordinator.inFlightKeys.isSuperset(of: [pageKey(20), pageKey(21)]))
        try await waitUntil("pages 6 and 7 completed after updatePrefetches") {
            completed.withLock { $0.isSuperset(of: [6, 7]) }
        }
        try await cancelAndSettle(waiter20)
        try await cancelAndSettle(waiter21)

        let other = PageLoadCoordinator<String>()
        let otherCompleted = OSAllocatedUnfairLock<Set<Int>>(initialState: [])
        let otherWaiter20 = Task {
            try await other.load(key: pageKey(20), blocksBackgroundPrefetches: false, operation: Self.neverEnds)
        }
        let otherWaiter21 = Task {
            try await other.load(key: pageKey(21), blocksBackgroundPrefetches: false, operation: Self.neverEnds)
        }
        try await waitUntil("other pages 20 and 21 in flight") {
            await other.inFlightKeys == [pageKey(20), pageKey(21)]
        }
        await other.startPrefetch(key: pageKey(20), operation: Self.neverEnds)
        await other.startPrefetch(key: pageKey(21), operation: Self.neverEnds)

        await other.cancelPrefetches(keys: [pageKey(20), pageKey(21)])
        #expect(await other.inFlightKeys.isSuperset(of: [pageKey(20), pageKey(21)]))
        await other.startPrefetch(
            key: pageKey(6),
            operation: { "6" },
            onComplete: { key, _ in _ = otherCompleted.withLock { $0.insert(key.pageIndex) } }
        )
        await other.startPrefetch(
            key: pageKey(7),
            operation: { "7" },
            onComplete: { key, _ in _ = otherCompleted.withLock { $0.insert(key.pageIndex) } }
        )
        try await waitUntil("pages 6 and 7 completed after cancelPrefetches") {
            otherCompleted.withLock { $0.isSuperset(of: [6, 7]) }
        }
        try await cancelAndSettle(otherWaiter20)
        try await cancelAndSettle(otherWaiter21)
        await coordinator.cancelAll()
        await other.cancelAll()
    }
}
