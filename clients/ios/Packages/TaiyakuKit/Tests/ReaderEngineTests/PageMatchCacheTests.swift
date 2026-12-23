import CoreModels
import Foundation
import os
import Testing

@testable import ReaderEngine

/// Answers with what it is given, and records what it is asked and where.
final class FakeStore: PageMatchStoring {
    struct Refused: Error {}

    struct State {
        /// How often it was asked which files it has measurements of.
        var asked = 0
        /// The files whose measurements were read, in turn.
        var read: [PageMatchFiles] = []
        var loads: Int { read.count }
        /// The files marked as used, in turn.
        var used: [PageMatchFiles] = []
        var saved: [PageMatchPair] = []
        var usedOnMainThread = false
    }

    private let held: [PageMatchPair: PageMeasurement]
    private let refuses: Bool
    private let readsWait: Bool
    private let mayRead = DispatchSemaphore(value: 0)
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(holding held: [PageMatchPair: PageMeasurement] = [:], refuses: Bool = false, readsWait: Bool = false) {
        self.held = held
        self.refuses = refuses
        self.readsWait = readsWait
    }

    /// Lets a read that waits go on.
    func letRead() {
        mayRead.signal()
    }

    var seen: State { state.withLock { $0 } }

    /// Always in the same order, so that a test sees which of them the cache moved.
    func filePairs(among files: Set<String>) throws -> [PageMatchFiles] {
        let onMain = Thread.isMainThread
        state.withLock {
            $0.asked += 1
            $0.usedOnMainThread = $0.usedOnMainThread || onMain
        }
        if refuses { throw Refused() }
        return Set(held.keys.map { PageMatchFiles($0) })
            .filter { files.contains($0.low) && files.contains($0.high) }
            .sorted { ($0.low, $0.high) < ($1.low, $1.high) }
    }

    func measurements(for files: PageMatchFiles) throws -> [PageMatchPair: PageMeasurement] {
        let onMain = Thread.isMainThread
        state.withLock {
            $0.read.append(files)
            $0.usedOnMainThread = $0.usedOnMainThread || onMain
        }
        // With a limit, so a test that fails before it lets the read go on still ends.
        if readsWait { _ = mayRead.wait(timeout: .now() + 10) }
        if refuses { throw Refused() }
        return held.filter { PageMatchFiles($0.key) == files }
    }

    func markUsed(_ files: [PageMatchFiles]) throws {
        let onMain = Thread.isMainThread
        state.withLock {
            $0.used += files
            $0.usedOnMainThread = $0.usedOnMainThread || onMain
        }
        if refuses { throw Refused() }
    }

    func save(_: PageMeasurement, for pair: PageMatchPair) throws {
        let onMain = Thread.isMainThread
        state.withLock {
            $0.saved.append(pair)
            $0.usedOnMainThread = $0.usedOnMainThread || onMain
        }
        if refuses { throw Refused() }
    }
}

@MainActor
@Suite("PageMatchCacheTests")
struct PageMatchCacheTests {
    private func pair(_ aPage: Int, _ bPage: Int, _ a: String = "aa", _ b: String = "bb") -> PageMatchPair {
        PageMatchPair(a: PageRef(sha256: a, page: aPage), b: PageRef(sha256: b, page: bPage))
    }

    private func matched(_ s: Double, _ dx: Double = 0, _ dy: Double = 0) -> PageMeasurement {
        .matched(score: 0.9, s: s, dx: dx, dy: dy, aspectA: 0.7, aspectB: 0.68)
    }

    /// A page of B is one after its page of A, so parity taken from the wrong side shows.
    private func cacheOfFourMatches() -> PageMatchCache {
        let cache = PageMatchCache(store: nil)
        cache.put(matched(1.06, 0.01, 0.05), for: pair(1, 2))
        cache.put(matched(1.02, 0.5, 0.6), for: pair(2, 3))
        cache.put(matched(1.08, 0.03, 0.04), for: pair(3, 4))
        cache.put(matched(1.04, 0.7, 0.8), for: pair(4, 5))
        return cache
    }

    @Test func ownMeasurementWins() {
        let cache = cacheOfFourMatches()
        #expect(cache.measurement(for: pair(1, 2)) == matched(1.06, 0.01, 0.05))
        #expect(cache.fit(for: pair(1, 2)) == PageFit(s: 1.06, dx: 0.01, dy: 0.05, aspectA: 0.7))
    }

    @Test func aWeakPairDrawsTheTypicalCorrection() {
        let cache = cacheOfFourMatches()
        cache.put(.weak(score: 0.3, aspectA: 0.7, aspectB: 0.7), for: pair(11, 12))
        cache.put(.blank(aspectA: 0.7, aspectB: 0.7), for: pair(13, 14))
        cache.put(matched(2, 2, 2), for: pair(1, 2, "aa", "cc"))

        let odd = PageFit(s: 1.06, dx: 0.03, dy: 0.05, aspectA: nil)
        #expect(cache.fit(for: pair(11, 12)) == odd)
        #expect(cache.fit(for: pair(13, 14)) == odd)
        #expect(cache.fit(for: pair(15, 16)) == odd)
        #expect(cache.fit(for: pair(16, 17)) == PageFit(s: 1.06, dx: 0.7, dy: 0.8, aspectA: nil))
    }

    @Test func withNoMatchOnItsSideTheTypicalCorrectionOnlyScales() {
        let cache = PageMatchCache(store: nil)
        #expect(cache.fit(for: pair(8, 9)) == nil)
        cache.put(matched(1.06, 0.01, 0.05), for: pair(1, 2))
        #expect(cache.fit(for: pair(8, 9)) == PageFit(s: 1.06, dx: 0, dy: 0, aspectA: nil))
    }

    @Test func aLandscapePairDrawsNothing() {
        let cache = cacheOfFourMatches()
        cache.put(.landscape(aspectA: 0.7, aspectB: 1.4), for: pair(11, 12))
        #expect(cache.fit(for: pair(11, 12)) == nil)
        #expect(cache.fit(for: pair(12, 11, "bb", "aa")) == nil)
        #expect(cache.fit(for: pair(13, 14)) != nil)
    }

    @Test func aMeasurementServesBothDirections() {
        let cache = PageMatchCache(store: nil)
        cache.put(matched(1.25, 0.02, -0.04), for: pair(3, 4))
        #expect(cache.measurement(for: pair(4, 3, "bb", "aa")) == matched(1.25, 0.02, -0.04).inverted)
        #expect(cache.measurement(for: pair(3, 3)) == nil)

        cache.put(matched(1.25, 0.02, -0.04), for: pair(9, 3, "aa", "aa"))
        #expect(cache.measurement(for: pair(3, 9, "aa", "aa")) == matched(1.25, 0.02, -0.04).inverted)
    }

    @Test func theTypicalCorrectionReadTheOtherWayIsInverted() throws {
        let cache = PageMatchCache(store: nil)
        cache.put(matched(1.02, 0.01, 0.02), for: pair(1, 2))
        cache.put(matched(1.04, 0.02, 0.04), for: pair(3, 4))
        cache.put(matched(1.06, 0.03, 0.06), for: pair(5, 6))
        cache.put(matched(1.1, 0.5, 0.6), for: pair(8, 9))

        // The middle of the inverted scales: inverting the middle of the four as kept would give 1 / 1.06.
        let fit = try #require(cache.fit(for: pair(20, 19, "bb", "aa")))
        #expect(abs(fit.s - 1 / 1.04) < 1e-12)
        #expect(abs(fit.dx + 0.02 / 1.04) < 1e-12)
        #expect(abs(fit.dy + 0.04 / 1.04) < 1e-12)
        #expect(fit.aspectA == nil)
    }

    @Test func aStoreThatThrowsLeavesTheSessionsMeasurements() async throws {
        let store = FakeStore(refuses: true)
        let cache = PageMatchCache(store: store)
        await cache.load(PageMatchFiles(pair(1, 2)))
        await cache.load(among: ["aa", "bb"], first: PageMatchFiles(pair(1, 2)))
        #expect(store.seen.asked == 1)
        cache.put(matched(1.06, 0.01, 0.05), for: pair(1, 2))
        try await waitUntil("the store refused the save") { !store.seen.saved.isEmpty }

        #expect(cache.fit(for: pair(1, 2)) == PageFit(s: 1.06, dx: 0.01, dy: 0.05, aspectA: 0.7))
        #expect(cache.fit(for: pair(3, 4)) == PageFit(s: 1.06, dx: 0.01, dy: 0.05, aspectA: nil))
    }

    @Test func loadsWhatEarlierSessionsMeasuredOnce() async {
        let store = FakeStore(holding: [pair(1, 2): matched(1.06), pair(3, 4): matched(1.02)])
        let cache = PageMatchCache(store: store)
        cache.put(matched(1.08), for: pair(3, 4))
        func loadThenRead() async -> PageMeasurement? {
            await cache.load(PageMatchFiles(pair(1, 2)))
            return cache.measurement(for: pair(1, 2))
        }
        // Whichever comes second waits for the first one's read.
        async let first = loadThenRead()
        async let second = loadThenRead()
        #expect(await first == matched(1.06))
        #expect(await second == matched(1.06))
        await cache.load(PageMatchFiles(pair(6, 5, "bb", "aa")))

        // This session's own measurement stands against the one stored.
        #expect(cache.measurement(for: pair(3, 4)) == matched(1.08))
        #expect(store.seen.loads == 1)
        #expect(!store.seen.usedOnMainThread)
        // The cache lives as long as the app does, and a finished task would too.
        #expect(cache.loads.isEmpty)
    }

    /// Files of one volume: the store can hold another's, and has nothing of most pairs these could make.
    @Test func readsOnlyWhatTheStoreHasOfTheseFilesAndTheFirstPairBeforeTheRest() async {
        let (ab, bc, cd) = (pair(1, 2), pair(1, 2, "bb", "cc"), pair(1, 2, "cc", "dd"))
        let store = FakeStore(holding: [ab: matched(1.06), bc: matched(1.02), cd: matched(1.04)])
        let cache = PageMatchCache(store: store)
        await cache.load(among: ["aa", "bb", "cc", "ee"], first: PageMatchFiles(bc))
        #expect(store.seen.asked == 1)
        #expect(store.seen.read == [PageMatchFiles(bc), PageMatchFiles(ab)])
        // The store drops the one used longest ago.
        #expect(store.seen.used == [PageMatchFiles(ab), PageMatchFiles(bc)])
        #expect(!store.seen.usedOnMainThread)
        #expect(cache.measurement(for: ab) == matched(1.06))

        // Nothing is kept of the pair that comes first, as where no page of it was measured yet.
        let another = PageMatchCache(store: store)
        await another.load(among: ["aa", "bb"], first: PageMatchFiles("aa", "ee"))
        #expect(store.seen.read.dropFirst(2) == [PageMatchFiles(ab)])
    }

    @Test func readsNoMorePairsOnceItIsCancelled() async throws {
        let store = FakeStore(
            holding: [pair(1, 2): matched(1.06), pair(1, 2, "aa", "cc"): matched(1.02)],
            readsWait: true
        )
        let cache = PageMatchCache(store: store)
        let load = Task { await cache.load(among: ["aa", "bb", "cc"], first: nil) }
        try await waitUntil("the store is being read") { store.seen.loads == 1 }
        load.cancel()
        store.letRead()
        await load.value
        #expect(store.seen.read == [PageMatchFiles("aa", "bb")])
        #expect(store.seen.used.isEmpty)
        #expect(cache.measurement(for: pair(1, 2)) == matched(1.06))
    }

    @Test func aLoadCancelledDuringItsLastReadMarksNothingAsUsed() async throws {
        let store = FakeStore(holding: [pair(1, 2): matched(1.06)], readsWait: true)
        let cache = PageMatchCache(store: store)
        let load = Task { await cache.load(among: ["aa", "bb"], first: PageMatchFiles(pair(1, 2))) }
        try await waitUntil("the store is being read") { store.seen.loads == 1 }
        load.cancel()
        store.letRead()
        await load.value
        #expect(store.seen.used.isEmpty)
        #expect(cache.measurement(for: pair(1, 2)) == matched(1.06))
    }

    @Test func whatIsMeasuredWhileTheStoreIsReadStands() async throws {
        let store = FakeStore(holding: [pair(1, 2): matched(1.06), pair(3, 4): matched(1.02)], readsWait: true)
        let cache = PageMatchCache(store: store)
        async let load: Void = cache.load(PageMatchFiles(pair(1, 2)))
        try await waitUntil("the store is being read") { store.seen.loads == 1 }
        cache.put(matched(1.08), for: pair(3, 4))
        cache.put(matched(1.1), for: pair(5, 6))
        store.letRead()
        await load

        #expect(cache.measurement(for: pair(1, 2)) == matched(1.06))
        #expect(cache.measurement(for: pair(3, 4)) == matched(1.08))
        #expect(cache.measurement(for: pair(5, 6)) == matched(1.1))
    }

    @Test func savesEachMeasurementInTurnOffTheMainThread() async throws {
        let store = FakeStore()
        let cache = PageMatchCache(store: store)
        let pairs = (0..<50).map { pair($0, $0) }
        for pair in pairs { cache.put(matched(1.04), for: pair) }

        try await waitUntil("every measurement is saved") { store.seen.saved.count == pairs.count }
        #expect(store.seen.saved == pairs)
        #expect(!store.seen.usedOnMainThread)
    }
}
