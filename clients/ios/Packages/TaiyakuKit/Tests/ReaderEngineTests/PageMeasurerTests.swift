import ArchiveReader
import CoreGraphics
import CoreModels
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers

@testable import ReaderEngine

/// Stands in for fetching and matching: a pair stays in hand until the test ends it, cancelled or not.
final class HeldMeasure: Sendable {
    private struct State {
        var jobs: [PageMatchJob] = []
        /// What each was started at.
        var priorities: [TaskPriority] = []
        var held: [PageMatchPair: CheckedContinuation<PageMeasurement, any Error>] = [:]
        var cancelled: [PageMatchPair] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var jobs: [PageMatchJob] { state.withLock { $0.jobs } }
    var started: [PageMatchPair] { jobs.map(\.pair) }
    var priorities: [TaskPriority] { state.withLock { $0.priorities } }
    var cancelled: [PageMatchPair] { state.withLock { $0.cancelled } }

    func measure(_ job: PageMatchJob) async throws -> PageMeasurement {
        let priority = Task.currentPriority
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.withLock {
                    $0.jobs.append(job)
                    $0.priorities.append(priority)
                    $0.held[job.pair] = continuation
                }
            }
        } onCancel: {
            state.withLock { $0.cancelled.append(job.pair) }
        }
    }

    /// Waits for the pair to be started, and ends it.
    func end(
        _ pair: PageMatchPair,
        _ result: Result<PageMeasurement, any Error>,
        at location: SourceLocation = #_sourceLocation
    ) async throws {
        try await waitUntil("page \(pair.a.page) is being measured", at: location) {
            state.withLock { $0.held[pair] != nil }
        }
        state.withLock { $0.held.removeValue(forKey: pair) }?.resume(with: result)
    }
}

/// Gives every page as the same bytes, and records which it is asked for.
private final class RecordingPages: PageProvider {
    private struct State {
        var small: [Int] = []
        var whole: [Int] = []
        var held: [CheckedContinuation<Void, Never>] = []
        var isHolding: Bool
    }

    let pageCount = 10
    private let page: Data
    private let state: OSAllocatedUnfairLock<State>

    init(_ page: Data, holding: Bool = false) {
        self.page = page
        state = OSAllocatedUnfairLock(initialState: State(isHolding: holding))
    }

    var small: [Int] { state.withLock { $0.small } }
    var whole: [Int] { state.withLock { $0.whole } }

    func pageData(at index: Int) async throws -> Data {
        state.withLock { $0.whole.append(index) }
        return page
    }

    func smallPageData(at index: Int) async throws -> Data {
        await withCheckedContinuation { continuation in
            let goesOn = state.withLock {
                $0.small.append(index)
                if $0.isHolding { $0.held.append(continuation) }
                return !$0.isHolding
            }
            if goesOn { continuation.resume() }
        }
        return page
    }

    func pageDimensions(at _: Int) async throws -> (width: Int, height: Int)? { nil }

    /// Lets the requests held so far, and any later one, be answered.
    func letGo() {
        let held = state.withLock {
            $0.isHolding = false
            defer { $0.held = [] }
            return $0.held
        }
        for continuation in held { continuation.resume() }
    }
}

extension PageMeasurer {
    /// Asks for all of it, and stops it.
    private static let reader = NSObject()

    /// `nil` for a place the reader stays at.
    fileprivate func ahead(_ jobs: [PageMatchJob], stale: (@MainActor () -> Bool)? = nil) {
        ahead(jobs, for: Self.reader, stale: stale ?? { false })
    }

    fileprivate func ensure(_ job: PageMatchJob, upTo cap: Duration) async {
        await ensure(job, for: Self.reader, upTo: cap)
    }

    fileprivate func stop() {
        stop(for: Self.reader)
    }
}

// Those that measure are full searches in an unoptimised build.
@MainActor
@Suite("PageMeasurerTests", .timeLimit(.minutes(5)))
struct PageMeasurerTests {
    private let held = HeldMeasure()
    private let kept = PageMeasurement.matched(score: 0.9, s: 1.25, dx: 0.02, dy: -0.04, aspectA: 0.7, aspectB: 0.68)
    /// Far longer than anything here takes.
    private let long = Duration.seconds(120)

    private func pair(_ page: Int) -> PageMatchPair {
        PageMatchPair(a: PageRef(sha256: "aa", page: page), b: PageRef(sha256: "bb", page: page))
    }

    private func job(
        _ pair: PageMatchPair,
        a: any PageProvider = RecordingPages(Data()),
        b: any PageProvider = RecordingPages(Data()),
        decodedA: @escaping @Sendable () -> CGImage? = { nil },
        decodedB: @escaping @Sendable () -> CGImage? = { nil }
    ) -> PageMatchJob {
        PageMatchJob(
            pair: pair,
            a: .init(pageIndex: pair.a.page, provider: a, decoded: decodedA),
            b: .init(pageIndex: pair.b.page, provider: b, decoded: decodedB)
        )
    }

    private func jobs(_ pages: Int...) -> [PageMatchJob] {
        pages.map { job(pair($0)) }
    }

    private func measurer(store: FakeStore? = nil) -> PageMeasurer {
        PageMeasurer(cache: PageMatchCache(store: store), measure: held.measure)
    }

    /// A flip that waits for the pair, and what is known of it when the flip goes on.
    private func flip(
        _ measurer: PageMeasurer,
        _ pair: PageMatchPair,
        upTo cap: Duration
    ) -> Task<PageMeasurement?, any Error> {
        Task {
            await measurer.ensure(job(pair), upTo: cap)
            return measurer.cache.measurement(for: pair)
        }
    }

    private func waitForStarts(_ pages: Int..., at location: SourceLocation = #_sourceLocation) async throws {
        try await waitUntil("pages \(pages) are started in turn", at: location) {
            held.started.map(\.a.page) == pages
        }
    }

    /// Time for anything that should not start to do so.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }

    @Test func measuresOnePairAtATime() async throws {
        let measurer = measurer()
        measurer.ahead(jobs(1, 2, 3))
        try await waitForStarts(1)
        measurer.ahead(jobs(1, 2, 3))
        try await settle()
        #expect(held.started == [pair(1)])

        try await held.end(pair(1), .success(kept))
        try await waitForStarts(1, 2)
        try await settle()
        #expect(held.started == [pair(1), pair(2)])
        #expect(measurer.cache.measurement(for: pair(1)) == kept)

        try await held.end(pair(2), .success(kept))
        try await held.end(pair(3), .success(kept))
        try await waitUntil("the last pair is kept") { measurer.cache.measurement(for: pair(3)) == kept }
    }

    @Test func aNewPlaceReplacesTheQueue() async throws {
        let measurer = measurer()
        measurer.ahead(jobs(1, 2, 3))
        try await waitForStarts(1)
        measurer.ahead(jobs(5))
        try await held.end(pair(1), .success(kept))
        try await held.end(pair(5), .success(kept))
        try await settle()
        #expect(held.started == [pair(1), pair(5)])
        #expect(measurer.cache.measurement(for: pair(1)) == kept)
    }

    @Test func aPlaceReplacedWhileTheStoreIsReadIsNotMeasured() async throws {
        let store = FakeStore(readsWait: true)
        let measurer = measurer(store: store)
        measurer.ahead(jobs(1))
        try await waitUntil("the store is being read") { store.seen.loads == 1 }
        measurer.ahead(jobs(5))
        store.letRead()
        try await held.end(pair(5), .success(kept))
        try await settle()
        #expect(held.started == [pair(5)])
    }

    /// The same pair may be planned again with its pages to be had elsewhere.
    @Test func aPairPlannedAgainWhileTheStoreIsReadIsMeasuredAsLastPlanned() async throws {
        let store = FakeStore(readsWait: true)
        let measurer = measurer(store: store)
        measurer.ahead(jobs(1))
        try await waitUntil("the store is being read") { store.seen.loads == 1 }
        let again = job(pair(1))
        let elsewhere = PageMatchJob.PageSource(pageIndex: 7, provider: again.a.provider, decoded: { nil })
        measurer.ahead([PageMatchJob(pair: pair(1), a: elsewhere, b: again.b)])
        store.letRead()
        try await held.end(pair(1), .success(kept))
        #expect(held.jobs.map(\.a.pageIndex) == [7])
    }

    @Test func aPlaceLeftIsMeasuredNoFurther() async throws {
        let measurer = measurer()
        let isLeft = OSAllocatedUnfairLock(initialState: false)
        measurer.ahead(jobs(1, 2, 3)) { isLeft.withLock { $0 } }
        try await waitForStarts(1)
        isLeft.withLock { $0 = true }
        try await held.end(pair(1), .success(kept))
        try await waitUntil("the pair in hand is kept") { measurer.cache.measurement(for: pair(1)) == kept }
        try await settle()
        #expect(held.started == [pair(1)])

        // Gone for good, wherever the reader is once a flip has the queue go on.
        isLeft.withLock { $0 = false }
        let flip = flip(measurer, pair(9), upTo: long)
        try await held.end(pair(9), .success(kept))
        _ = try await outcome(of: flip, "the flip went on")
        try await settle()
        #expect(held.started == [pair(1), pair(9)])
    }

    @Test func aPlaceLeftWhileTheStoreIsReadIsNotMeasured() async throws {
        let store = FakeStore(readsWait: true)
        let measurer = measurer(store: store)
        let isLeft = OSAllocatedUnfairLock(initialState: false)
        measurer.ahead(jobs(1)) { isLeft.withLock { $0 } }
        try await waitUntil("the store is being read") { store.seen.loads == 1 }
        isLeft.withLock { $0 = true }
        store.letRead()
        try await settle()
        #expect(held.started.isEmpty)
    }

    @Test func ensureGoesBeforeTheQueue() async throws {
        let measurer = measurer()
        measurer.ahead(jobs(1, 2))
        try await waitForStarts(1)
        let flip = flip(measurer, pair(9), upTo: long)
        try await settle()
        try await held.end(pair(1), .success(kept))
        try await waitForStarts(1, 9)
        try await held.end(pair(9), .success(kept))
        #expect(try await outcome(of: flip, "the flip went on").get() == kept)
        try await held.end(pair(2), .success(kept))
    }

    @Test func aNewPlaceKeepsThePairAFlipWaitsOn() async throws {
        let measurer = measurer()
        measurer.ahead(jobs(1))
        try await waitForStarts(1)
        let flip = flip(measurer, pair(9), upTo: long)
        try await settle()
        measurer.ahead(jobs(5))
        try await held.end(pair(1), .success(kept))
        try await held.end(pair(9), .success(kept))
        #expect(try await outcome(of: flip, "the flip went on").get() == kept)
        try await held.end(pair(5), .success(kept))
    }

    @Test func ensureWaitsForThePairAlreadyBeingMeasured() async throws {
        let measurer = measurer()
        measurer.ahead(jobs(1))
        try await waitForStarts(1)
        let flip = flip(measurer, pair(1).inverted, upTo: long)
        try await settle()
        try await held.end(pair(1), .success(kept))
        #expect(try await outcome(of: flip, "the flip went on").get() == kept.inverted)
        try await settle()
        #expect(held.started == [pair(1)])
    }

    @Test func flipsStillWaitingGoFirstAndTheNewestOfThemBeforeTheRest() async throws {
        let measurer = measurer()
        measurer.ahead(jobs(1, 2))
        try await waitForStarts(1)
        let older = flip(measurer, pair(8), upTo: long)
        try await settle()
        let gone = flip(measurer, pair(7), upTo: .milliseconds(50))
        #expect(try await outcome(of: gone, "the flip went on without its pair").get() == nil)
        let newer = flip(measurer, pair(9), upTo: long)
        try await settle()

        for page in [1, 9, 8, 2] { try await held.end(pair(page), .success(kept)) }
        #expect(held.started == [1, 9, 8, 2].map(pair))
        #expect(held.priorities == [.utility, .userInitiated, .userInitiated, .utility])
        #expect(try await outcome(of: older, "the older flip went on").get() == kept)
        #expect(try await outcome(of: newer, "the newer flip went on").get() == kept)
    }

    @Test func aPairWhoseFlipHasGoneOnIsMeasuredOnlyIfAskedForAgain() async throws {
        let measurer = measurer()
        measurer.ahead(jobs(1))
        try await waitForStarts(1)
        for page in [7, 8] {
            let gone = flip(measurer, pair(page), upTo: .milliseconds(50))
            #expect(try await outcome(of: gone, "the flip went on without its pair").get() == nil)
        }
        try await held.end(pair(1), .success(kept))
        try await waitUntil("the pair in hand is kept") { measurer.cache.measurement(for: pair(1)) == kept }
        try await settle()
        #expect(held.started == [pair(1)])

        measurer.ahead(jobs(7))
        try await held.end(pair(7), .success(kept))
        let again = flip(measurer, pair(8), upTo: long)
        try await held.end(pair(8), .success(kept))
        #expect(try await outcome(of: again, "the second flip went on").get() == kept)
        #expect(held.started == [pair(1), pair(7), pair(8)])
    }

    @Test func aPlaceKeepsThePairAFlipGaveUpOn() async throws {
        let measurer = measurer()
        measurer.ahead(jobs(1, 2))
        try await waitForStarts(1)
        let gone = flip(measurer, pair(2), upTo: .milliseconds(50))
        #expect(try await outcome(of: gone, "the flip went on without its pair").get() == nil)
        try await held.end(pair(1), .success(kept))
        try await held.end(pair(2), .success(kept))
        try await waitUntil("the place's pair is kept") { measurer.cache.measurement(for: pair(2)) == kept }
    }

    @Test func twoFlipsToOnePairShareItsMeasurement() async throws {
        let measurer = measurer()
        measurer.ahead(jobs(5))
        try await waitForStarts(5)
        let first = flip(measurer, pair(1), upTo: long)
        try await settle()
        let other = flip(measurer, pair(9), upTo: long)
        try await settle()
        let second = flip(measurer, pair(1).inverted, upTo: long)
        try await settle()
        try await held.end(pair(5), .success(kept))
        try await held.end(pair(1).inverted, .success(kept.inverted))
        // Both, though another flip's pair comes between them.
        #expect(try await outcome(of: second, "the second flip went on").get() == kept.inverted)
        #expect(try await outcome(of: first, "the first flip went on").get() == kept)
        try await held.end(pair(9), .success(kept))
        _ = try await outcome(of: other, "the other flip went on")
        #expect(held.started == [pair(5), pair(1).inverted, pair(9)])
    }

    @Test func aCancelledFlipGoesOnAtOnce() async throws {
        let measurer = measurer()
        let flip = flip(measurer, pair(1), upTo: long)
        try await waitForStarts(1)
        flip.cancel()
        #expect(try await outcome(of: flip, "the cancelled flip went on").get() == nil)

        try await held.end(pair(1), .success(kept))
        try await waitUntil("the late result is kept") { measurer.cache.measurement(for: pair(1)) == kept }
    }

    @Test func ensureReturnsAtItsCap() async throws {
        let measurer = measurer()
        let flip = flip(measurer, pair(1), upTo: .milliseconds(50))
        try await waitForStarts(1)
        #expect(try await outcome(of: flip, "the flip went on without its pair").get() == nil)

        try await held.end(pair(1), .success(kept))
        try await waitUntil("the late result is kept") { measurer.cache.measurement(for: pair(1)) == kept }
    }

    @Test func ensureReturnsAtItsCapWhileTheStoreIsRead() async throws {
        let store = FakeStore(readsWait: true)
        let measurer = measurer(store: store)
        let flip = flip(measurer, pair(1), upTo: .milliseconds(50))
        _ = try await outcome(of: flip, "the flip went on without the store")
        try await waitUntil("the store is being read") { store.seen.loads == 1 }
        #expect(held.started.isEmpty)

        store.letRead()
        try await settle()
        #expect(held.started.isEmpty)
    }

    @Test func aPairAlreadyKeptIsNotMeasuredAgain() async throws {
        let measurer = measurer(store: FakeStore(holding: [pair(2): kept]))
        measurer.cache.put(kept, for: pair(1))
        measurer.ahead([job(pair(1)), job(pair(1).inverted), job(pair(2)), job(pair(2).inverted), job(pair(3))])
        try await held.end(pair(3), .success(kept))
        _ = try await outcome(of: flip(measurer, pair(1).inverted, upTo: long), "the flip had its pair")
        #expect(held.started == [pair(3)])
    }

    @Test func aPairInTheStoreIsNotMeasuredForAFlip() async throws {
        let measurer = measurer(store: FakeStore(holding: [pair(2): kept]))
        let flip = flip(measurer, pair(2).inverted, upTo: long)
        #expect(try await outcome(of: flip, "the flip had its pair").get() == kept.inverted)
        #expect(held.started.isEmpty)
    }

    @Test func aStoredPairIsNotHeldUpByThePairInHand() async throws {
        let stored = PageMatchPair(a: PageRef(sha256: "aa", page: 3), b: PageRef(sha256: "cc", page: 3))
        let measurer = measurer(store: FakeStore(holding: [stored: kept]))
        measurer.ahead(jobs(1))
        try await waitForStarts(1)
        let flip = flip(measurer, stored, upTo: long)
        #expect(try await outcome(of: flip, "the flip had its pair").get() == kept)
        #expect(held.started == [pair(1)])
        try await held.end(pair(1), .success(kept))
    }

    @Test func aFetchThatFailsIsTriedWhenItsPairIsNextAskedFor() async throws {
        let measurer = measurer()
        measurer.ahead(jobs(9, 1, 2))
        try await waitForStarts(9)
        let waiting = flip(measurer, pair(1), upTo: long)
        try await settle()
        try await held.end(pair(9), .success(kept))
        try await held.end(pair(1), .failure(URLError(.networkConnectionLost)))
        #expect(try await outcome(of: waiting, "the flip went on without its pair").get() == nil)
        // The place had it planned too, and does not have it tried over again.
        try await held.end(pair(2), .success(kept))
        try await settle()
        #expect(held.started == [pair(9), pair(1), pair(2)])

        measurer.ahead(jobs(1))
        try await held.end(pair(1), .success(kept))
        try await waitUntil("the pair is kept") { measurer.cache.measurement(for: pair(1)) == kept }
    }

    @Test func aPlacePlannedDuringAFetchThatFailsKeepsItsPair() async throws {
        let measurer = measurer()
        measurer.ahead(jobs(1, 2))
        try await waitForStarts(1)
        measurer.ahead(jobs(1, 3))
        try await held.end(pair(1), .failure(URLError(.networkConnectionLost)))
        try await waitForStarts(1, 1)
        try await held.end(pair(1), .success(kept))
        try await held.end(pair(3), .success(kept))
        #expect(measurer.cache.measurement(for: pair(1)) == kept)
    }

    @Test func aFailedPairIsNotTriedAgainThisSession() async throws {
        let measurer = measurer()
        let first = flip(measurer, pair(1), upTo: long)
        try await held.end(pair(1), .failure(PageMeasurer.Unreadable()))
        _ = try await outcome(of: first, "the flip went on without its pair")

        measurer.ahead([job(pair(1)), job(pair(1).inverted), job(pair(2))])
        try await held.end(pair(2), .success(kept))
        _ = try await outcome(of: flip(measurer, pair(1).inverted, upTo: long), "the second flip did not wait")
        #expect(held.started == [pair(1), pair(2)])
    }

    @Test func stoppingLetsGoOfTheQueueAndOfAWaitingFlip() async throws {
        let measurer = measurer()
        measurer.ahead(jobs(1, 2))
        try await waitForStarts(1)
        let joined = flip(measurer, pair(1), upTo: long)
        let queued = flip(measurer, pair(9), upTo: long)
        try await settle()
        measurer.stop()
        _ = try await outcome(of: joined, "the flip waiting on the pair in hand went on")
        _ = try await outcome(of: queued, "the flip waiting its turn went on")
        try await held.end(pair(1), .failure(CancellationError()))
        try await settle()
        #expect(held.started == [pair(1)])
    }

    /// The next volume's reader is made before the one it follows closes, and closes first if the reader stays.
    @Test func onlyTheReaderThatAskedLastStopsTheQueue() async throws {
        let measurer = measurer()
        let (first, next) = (NSObject(), NSObject())
        measurer.ahead(jobs(1, 2), for: first) { false }
        try await waitForStarts(1)
        measurer.stop(for: next)
        #expect(held.cancelled.isEmpty)
        try await held.end(pair(1), .success(kept))
        try await waitForStarts(1, 2)

        // A flip makes the queue its reader's, as a place does.
        let flip = Task { await measurer.ensure(job(pair(9)), for: next, upTo: long) }
        try await held.end(pair(2), .success(kept))
        try await waitForStarts(1, 2, 9)
        measurer.stop(for: first)
        #expect(held.cancelled.isEmpty)
        measurer.ahead(jobs(3), for: first) { false }
        measurer.stop(for: next)
        #expect(held.cancelled.isEmpty)

        measurer.stop(for: first)
        #expect(held.cancelled == [pair(9)])
        _ = await flip.result
        try await held.end(pair(9), .failure(CancellationError()))
        try await settle()
        #expect(held.started.map(\.a.page) == [1, 2, 9])
    }

    @Test func aFlipStoppedBeforeItsPairIsStartedLeavesItUnmeasured() async throws {
        let measurer = measurer()
        // One right after the other, so that everything has stopped before the queue first looks for work.
        let flip = flip(measurer, pair(1), upTo: long)
        let stop = Task { measurer.stop() }
        await stop.value
        #expect(try await outcome(of: flip, "the flip went on").get() == nil)
        try await settle()
        #expect(held.started.isEmpty)
    }

    @Test func aStoppedPairMayBeMeasuredLater() async throws {
        let measurer = measurer()
        measurer.ahead(jobs(1))
        try await waitForStarts(1)
        measurer.stop()
        // Asked for before the stopped one has ended.
        let flip = flip(measurer, pair(1), upTo: long)
        try await settle()
        #expect(held.started == [pair(1)])
        try await held.end(pair(1), .failure(CancellationError()))
        try await held.end(pair(1), .success(kept))
        #expect(try await outcome(of: flip, "the flip went on").get() == kept)
        #expect(held.started == [pair(1), pair(1)])
    }

    @Test func aResultThatLandsAfterStoppingIsKept() async throws {
        let measurer = measurer()
        measurer.ahead(jobs(1))
        try await waitForStarts(1)
        measurer.stop()
        try await held.end(pair(1), .success(kept))
        try await waitUntil("the late result is kept") { measurer.cache.measurement(for: pair(1)) == kept }
    }

    @Test func aWaitingFlipRaisesThePriority() async throws {
        let seen = OSAllocatedUnfairLock<[Int: [TaskPriority]]>(initialState: [:])
        let kept = kept
        let measurer = PageMeasurer(cache: PageMatchCache(store: nil)) { job in
            repeat {
                let priority = Task.currentPriority
                seen.withLock { $0[job.pair.a.page, default: []].append(priority) }
                if priority >= .userInitiated { return kept }
                try await Task.sleep(for: .milliseconds(10))
            } while true
        }
        measurer.ahead(jobs(1))
        try await waitUntil("the pair is being measured") { seen.withLock { $0[1] != nil } }
        try await settle()
        #expect(seen.withLock { $0[1]?.allSatisfy { $0 == .utility } } == true)

        // The pair in hand holds up the flip's as much as its own does.
        let flip = flip(measurer, pair(9), upTo: .seconds(4))
        #expect(try await outcome(of: flip, "the flip went on").get() == kept)
        measurer.stop()
    }

    /// The contract's pair of pages at twice their size, so both are made smaller to be compared. Drawn off the main
    /// actor, which the other tests wait on.
    private nonisolated func generatedPages() async throws -> (a: CGImage, b: CGImage, contract: PageMatchContract, expect: PageMatchContract.Expectation) {
        let contract = try PageMatchContract.load()
        let pages = try contract.named("b printed larger on a narrower page")
        func image(_ page: PageMatchContract.Page) throws -> CGImage {
            let art = try #require(page.art)
            return try contract.gray(PageMatchContract.Page(
                width: page.width * 2, height: page.height * 2, scene: page.scene, art: art.map { $0 * 2 }
            )).cgImage()
        }
        return (try image(pages.a), try image(pages.b), contract, pages.expect)
    }

    private nonisolated func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func expectMatch(
        _ measurement: PageMeasurement?,
        _ contract: PageMatchContract,
        _ expected: PageMatchContract.Expectation
    ) throws {
        guard case let .matched(_, s, dx, dy, _, _) = measurement else {
            Issue.record("got \(String(describing: measurement))")
            return
        }
        #expect(abs(s - (try #require(expected.s))) <= contract.tolerance.s)
        #expect(abs(dx - (try #require(expected.dx))) <= contract.tolerance.dx)
        #expect(abs(dy - (try #require(expected.dy))) <= contract.tolerance.dy)
    }

    @Test func aDecodedPageIsNotFetched() async throws {
        let pages = try await generatedPages()
        let image = pages.a
        let decodedOnMainThread = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let a = RecordingPages(Data()), b = RecordingPages(try png(pages.b))
        let measurer = PageMeasurer(cache: PageMatchCache(store: nil))
        await measurer.ensure(
            job(pair(3), a: a, b: b, decodedA: {
                let isMain = Thread.isMainThread
                decodedOnMainThread.withLock { $0 = isMain }
                return image
            }),
            upTo: long
        )
        try expectMatch(measurer.cache.measurement(for: pair(3)), pages.contract, pages.expect)
        #expect(a.small.isEmpty)
        #expect(a.whole.isEmpty)
        #expect(b.small == [3])
        #expect(b.whole.isEmpty)
        #expect(decodedOnMainThread.withLock { $0 } == false)
    }

    @Test func aDownloadedPageIsMeasuredFromItsArchive() async throws {
        let pages = try await generatedPages()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("page-measurer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func archive(_ name: String, _ entries: [(String, Data)]) throws -> CBZArchiveReader {
            let url = directory.appendingPathComponent(name)
            try EndOfVolumeTests.writeStoredZIP(to: url, entries: entries)
            return try CBZArchiveReader(fileURL: url, listing: .server)
        }
        // The page read sits at another place in each file.
        let a = try archive("a.cbz", [("001.png", png(pages.b)), ("002.png", png(pages.a))])
        let b = try archive("b.cbz", [("001.png", png(pages.a)), ("002.png", png(pages.a)), ("003.png", png(pages.b))])
        let pair = PageMatchPair(a: PageRef(sha256: "aa", page: 1), b: PageRef(sha256: "bb", page: 2))

        let measurer = PageMeasurer(cache: PageMatchCache(store: nil))
        await measurer.ensure(job(pair, a: a, b: b), upTo: long)
        try expectMatch(measurer.cache.measurement(for: pair), pages.contract, pages.expect)
    }

    @Test func aPageThatWillNotDecodeIsNotFetchedAgain() async throws {
        let a = RecordingPages(Data("not an image".utf8))
        let measurer = PageMeasurer(cache: PageMatchCache(store: nil))
        await measurer.ensure(job(pair(3), a: a), upTo: long)
        await measurer.ensure(job(pair(3), a: a), upTo: long)
        #expect(a.small == [3])
        #expect(measurer.cache.measurement(for: pair(3)) == nil)
    }

    @Test func onceStoppedThePairsSecondPageIsNotFetched() async throws {
        let page = try await png(generatedPages().a)
        let a = RecordingPages(page, holding: true), b = RecordingPages(page)
        let measurer = PageMeasurer(cache: PageMatchCache(store: nil))
        measurer.ahead([job(pair(3), a: a, b: b)])
        try await waitUntil("the first page is being fetched") { a.small == [3] }
        measurer.stop()
        a.letGo()
        // No page to read, so it fails as soon as the stopped pair has made way for it.
        await measurer.ensure(job(pair(4)), upTo: long)
        #expect(measurer.cache.measurement(for: pair(4)) == nil)
        #expect(b.small.isEmpty)

        await measurer.ensure(job(pair(3), a: a, b: b), upTo: long)
        #expect(measurer.cache.measurement(for: pair(3)) != nil)
    }
}
