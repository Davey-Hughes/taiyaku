import Testing
@testable import ReaderEngine

@Suite(.timeLimit(.minutes(1)))
struct PageThumbnailCacheEdgeTests {
    @Test func aGateAlwaysLetsOneThrough() async throws {
        let gate = ThumbnailConcurrencyGate(limit: 0)
        let first = Task { try await gate.acquire() }
        try await outcome(of: first, "the first went through").get()
        #expect(await gate.activeCount == 1)

        let second = Task { try await gate.acquire() }
        try await waitUntil("the second waited") { await gate.waitingCount == 1 }
        await gate.release()
        try await outcome(of: second, "the second went through").get()
        #expect(await gate.activeCount == 1)
    }

    @Test func limitsTooSmallToWorkWithAreRaised() {
        let config = ThumbnailDecodeConfig(
            maxPixelSize: 0, memoryBudgetBytes: 0, countLimit: 0, maxConcurrentDecodes: 0
        )
        #expect(config.maxPixelSize > 0)
        #expect(config.memoryBudgetBytes > 0)
        #expect(config.countLimit > 0)
        #expect(config.maxConcurrentDecodes == 1)
    }
}
