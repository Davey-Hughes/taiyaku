import Foundation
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
}
