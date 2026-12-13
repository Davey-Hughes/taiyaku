import ArchiveReader
import CoreGraphics
import CoreModels
import Foundation
import ImageIO
import TaiyakuAPI
import Testing
import UniformTypeIdentifiers
@testable import ReaderEngine
#if canImport(UIKit)
import UIKit
#endif

struct SpreadLayoutTests {
    @Test func testDoubleSpreadWithRegroupToggle() {
        let coverSolo = SpreadLayoutCalculator.buildSlots(
            pageCount: 5,
            landscapePages: [],
            mode: .doubleSpread,
            regroupOffset: false
        )
        #expect(coverSolo == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .pair(leading: 3, trailing: 4),
        ])

        let shifted = SpreadLayoutCalculator.buildSlots(
            pageCount: 5,
            landscapePages: [],
            mode: .doubleSpread,
            regroupOffset: true
        )
        #expect(shifted == [
            .pair(leading: 0, trailing: 1),
            .pair(leading: 2, trailing: 3),
            .single(4),
        ])
    }

    @Test func testLandscapeSpreadAlwaysSoloUnderRegroup() {
        let coverSolo = SpreadLayoutCalculator.buildSlots(
            pageCount: 6,
            landscapePages: [2],
            mode: .doubleSpread,
            regroupOffset: false
        )
        #expect(coverSolo == [
            .single(0),
            .single(1),
            .single(2),
            .pair(leading: 3, trailing: 4),
            .single(5),
        ])

        let shifted = SpreadLayoutCalculator.buildSlots(
            pageCount: 6,
            landscapePages: [2],
            mode: .doubleSpread,
            regroupOffset: true
        )
        #expect(shifted == [
            .pair(leading: 0, trailing: 1),
            .single(2),
            .pair(leading: 3, trailing: 4),
            .single(5),
        ])
    }

    @Test func testPrefetchWindowBounds() {
        #expect(SpreadLayoutCalculator.prefetchIndices(around: 0, pageCount: 10) == [0, 1, 2, 3])
        #expect(SpreadLayoutCalculator.prefetchIndices(around: 1, pageCount: 10) == [0, 1, 2, 3, 4])
        #expect(SpreadLayoutCalculator.prefetchIndices(around: 5, pageCount: 10) == [2, 3, 4, 5, 6, 7, 8])
        #expect(SpreadLayoutCalculator.prefetchIndices(around: 9, pageCount: 10) == [6, 7, 8, 9])
        #expect(SpreadLayoutCalculator.prefetchIndices(around: 1, pageCount: 3) == [0, 1, 2])
        #expect(SpreadLayoutCalculator.prefetchIndices(around: 0, pageCount: 0) == [])
        #expect(SpreadLayoutCalculator.prefetchIndices(around: -4, pageCount: 5) == [0, 1, 2, 3])
        #expect(SpreadLayoutCalculator.prefetchIndices(around: 20, pageCount: 5) == [1, 2, 3, 4])
    }

    @Test func testSingleAndVerticalModesAlwaysProduceSingleSlots() {
        let single = SpreadLayoutCalculator.buildSlots(
            pageCount: 4,
            landscapePages: [1],
            mode: .single,
            regroupOffset: true
        )
        #expect(single == [.single(0), .single(1), .single(2), .single(3)])

        let vertical = SpreadLayoutCalculator.buildSlots(
            pageCount: 4,
            landscapePages: [1],
            mode: .vertical,
            regroupOffset: false
        )
        #expect(vertical == [.single(0), .single(1), .single(2), .single(3)])

        let empty = SpreadLayoutCalculator.buildSlots(
            pageCount: 0,
            landscapePages: [],
            mode: .doubleSpread,
            regroupOffset: false
        )
        #expect(empty.isEmpty)
    }

    @Test func testSlotLookupAndDirectionIndexMapping() {
        let slots = SpreadLayoutCalculator.buildSlots(
            pageCount: 6,
            landscapePages: [2],
            mode: .doubleSpread,
            regroupOffset: false
        )
        #expect(SpreadLayoutCalculator.slotIndex(forPage: 0, in: slots) == 0)
        #expect(SpreadLayoutCalculator.slotIndex(forPage: 1, in: slots) == 1)
        #expect(SpreadLayoutCalculator.slotIndex(forPage: 2, in: slots) == 2)
        #expect(SpreadLayoutCalculator.slotIndex(forPage: 3, in: slots) == 3)
        #expect(SpreadLayoutCalculator.slotIndex(forPage: 4, in: slots) == 3)
        #expect(SpreadLayoutCalculator.slotIndex(forPage: 5, in: slots) == 4)
        #expect(SpreadLayoutCalculator.slotIndex(forPage: 99, in: slots) == nil)

        // RTL reverses display indices for horizontal paging modes, but never for vertical mode.
        #expect(SpreadLayoutCalculator.displayIndex(forSlot: 0, slotCount: 5, direction: .rtl, mode: .doubleSpread) == 4)
        #expect(SpreadLayoutCalculator.displayIndex(forSlot: 4, slotCount: 5, direction: .rtl, mode: .single) == 0)
        #expect(SpreadLayoutCalculator.slotIndex(forDisplayIndex: 4, slotCount: 5, direction: .rtl, mode: .doubleSpread) == 0)
        #expect(SpreadLayoutCalculator.displayIndex(forSlot: 0, slotCount: 5, direction: .ltr, mode: .doubleSpread) == 0)
        #expect(SpreadLayoutCalculator.displayIndex(forSlot: 0, slotCount: 5, direction: .rtl, mode: .vertical) == 0)
    }

    @Test func testPrefetchPlanAndEditionMapping() {
        let plan = PagePrefetchPlan.compute(
            around: 5,
            pageCount: 12,
            editionKey: "ja",
            inFlight: [
                PageCacheKey(editionKey: "ja", pageIndex: 0),
                PageCacheKey(editionKey: "ja", pageIndex: 4),
                PageCacheKey(editionKey: "en", pageIndex: 5),
            ],
            cached: [
                PageCacheKey(editionKey: "ja", pageIndex: 5),
            ],
            radius: 3
        )
        #expect(plan.toCancel == Set([
            PageCacheKey(editionKey: "ja", pageIndex: 0),
            PageCacheKey(editionKey: "en", pageIndex: 5),
        ]))
        // Center page (5) is already cached and page 4 is already in-flight; priority expands outward.
        #expect(plan.toFetch == [
            PageCacheKey(editionKey: "ja", pageIndex: 6),
            PageCacheKey(editionKey: "ja", pageIndex: 7),
            PageCacheKey(editionKey: "ja", pageIndex: 3),
            PageCacheKey(editionKey: "ja", pageIndex: 8),
            PageCacheKey(editionKey: "ja", pageIndex: 2),
        ])

        // Edition mapping fallback when TaiyakuWorkDetail is absent.
        let editions = [
            Edition(id: "e1", key: "ja", label: "Japanese", pageCount: 100, isDefault: true),
            Edition(id: "e2", key: "en", label: "English", pageCount: 50, isDefault: false),
        ]
        let mapper = ReaderEditionMapping.makeMapper(detail: nil, editions: editions)
        #expect(mapper("ja", 50, "en") == 25)
        #expect(mapper("ja", 99, "en") == 49)
        #expect(mapper("ja", 10, "ja") == 10)

        // Edition mapping uses L0 alignment runs when TaiyakuWorkDetail is supplied.
        let detail = TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Test", reading: .rtl),
            editions: [
                "ja": TaiyakuSidecarEdition(
                    label: "Japanese",
                    members: [TaiyakuMember(path: "ja.cbz", sha256: "aaa", pages: 20)]
                ),
                "en": TaiyakuSidecarEdition(
                    label: "English",
                    members: [TaiyakuMember(path: "en.cbz", sha256: "bbb", pages: 22)]
                ),
            ],
            hub: "ja",
            alignments: [
                TaiyakuAlignment(
                    from: "ja",
                    to: "en",
                    runs: [
                        TaiyakuRunEntry(a: "0-19", b: "2-21"),
                    ]
                ),
            ]
        )
        let alignedMapper = ReaderEditionMapping.makeMapper(detail: detail, editions: editions)
        #expect(alignedMapper("ja", 5, "en") == 7)
        #expect(alignedMapper("en", 7, "ja") == 5)
    }

    @Test func testPageImageDecoderDownsamplesAndProbesDimensions() throws {
        let pngData = try makePNG(width: 600, height: 300)
        let dims = try #require(PageImageDecoder.probeDimensions(from: pngData))
        #expect(dims.width == 600)
        #expect(dims.height == 300)
        #expect(SpreadLayoutCalculator.isLandscape(width: dims.width, height: dims.height))

        let decoded = try #require(PageImageDecoder.decodeCGImage(from: pngData, maxPixelSize: 300))
        #expect(decoded.width == 300)
        #expect(decoded.height == 150)
        #expect(PageImageDecoder.decodeCGImage(from: Data(), maxPixelSize: 300) == nil)
    }

    @Test func testCompletionDetectionForPairAndSingleFinalSlots() {
        let pairEndingSlots = SpreadLayoutCalculator.buildSlots(
            pageCount: 5,
            landscapePages: [],
            mode: .doubleSpread,
            regroupOffset: false
        )
        #expect(pairEndingSlots.last == .pair(leading: 3, trailing: 4))
        #expect(!SpreadLayoutCalculator.isCompleted(pageIndex: 0, pageCount: 5, in: pairEndingSlots))
        #expect(!SpreadLayoutCalculator.isCompleted(pageIndex: 2, pageCount: 5, in: pairEndingSlots))
        #expect(SpreadLayoutCalculator.isCompleted(pageIndex: 3, pageCount: 5, in: pairEndingSlots))
        #expect(SpreadLayoutCalculator.isCompleted(pageIndex: 4, pageCount: 5, in: pairEndingSlots))

        let singleEndingSlots = SpreadLayoutCalculator.buildSlots(
            pageCount: 5,
            landscapePages: [],
            mode: .doubleSpread,
            regroupOffset: true
        )
        #expect(singleEndingSlots.last == .single(4))
        #expect(!SpreadLayoutCalculator.isCompleted(pageIndex: 2, pageCount: 5, in: singleEndingSlots))
        #expect(!SpreadLayoutCalculator.isCompleted(pageIndex: 3, pageCount: 5, in: singleEndingSlots))
        #expect(SpreadLayoutCalculator.isCompleted(pageIndex: 4, pageCount: 5, in: singleEndingSlots))
        #expect(!SpreadLayoutCalculator.isCompleted(pageIndex: 0, pageCount: 0, in: []))
    }

    @Test func testPrefetchPlanAdditionalPagesPreserveCenterWindow() {
        let plan = PagePrefetchPlan.compute(
            around: 5,
            pageCount: 20,
            editionKey: "ja",
            inFlight: [
                PageCacheKey(editionKey: "ja", pageIndex: 0),
                PageCacheKey(editionKey: "ja", pageIndex: 3),
                PageCacheKey(editionKey: "ja", pageIndex: 5),
                PageCacheKey(editionKey: "ja", pageIndex: 8),
                PageCacheKey(editionKey: "ja", pageIndex: 10),
            ],
            cached: [
                PageCacheKey(editionKey: "ja", pageIndex: 6),
            ],
            additionalPages: [10, 11],
            radius: 3
        )
        // Only page 0 is outside center ± 3 and additionalPages; pages 3, 5, 8 remain protected.
        #expect(plan.toCancel == Set([PageCacheKey(editionKey: "ja", pageIndex: 0)]))
        #expect(plan.toFetch.contains(PageCacheKey(editionKey: "ja", pageIndex: 11)))
        #expect(!plan.toFetch.contains(PageCacheKey(editionKey: "ja", pageIndex: 10)))
        #expect(!plan.toFetch.contains(PageCacheKey(editionKey: "ja", pageIndex: 6)))
    }

    @Test func testPageLoadCoordinatorCancelsUnderlyingTaskWhenLastWaiterCancels() async {
        actor Probe {
            var started = false
            var cancelled = false
            private var startWaiter: CheckedContinuation<Void, Never>?
            private var cancelWaiter: CheckedContinuation<Void, Never>?

            func markStarted() {
                started = true
                startWaiter?.resume()
                startWaiter = nil
            }

            func waitUntilStarted() async {
                if started { return }
                await withCheckedContinuation { continuation in
                    startWaiter = continuation
                }
            }

            func markCancelled() {
                cancelled = true
                cancelWaiter?.resume()
                cancelWaiter = nil
            }

            func waitUntilCancelled() async {
                if cancelled { return }
                await withCheckedContinuation { continuation in
                    cancelWaiter = continuation
                }
            }
        }

        let coordinator = PageLoadCoordinator<String>()
        let key = PageCacheKey(editionKey: "ja", pageIndex: 7)
        let probe = Probe()

        let waiter = Task {
            try await coordinator.load(key: key) {
                await probe.markStarted()
                do {
                    try await Task.sleep(for: .seconds(30))
                    return "unexpected"
                } catch is CancellationError {
                    await probe.markCancelled()
                    throw CancellationError()
                }
            }
        }

        await probe.waitUntilStarted()
        waiter.cancel()

        do {
            _ = try await waiter.value
            Issue.record("Expected waiter to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        await probe.waitUntilCancelled()
        #expect(await probe.cancelled)
        #expect(await coordinator.inFlightKeys.isEmpty)
    }

    @Test func testPageLoadCoordinatorCoalescedWaitersCancelIndependentlyAndCancelAllUnblocks() async throws {
        actor Gate {
            var startCount = 0
            private var startedWaiters: [CheckedContinuation<Void, Never>] = []
            private var throwingContinuation: CheckedContinuation<Void, Error>?
            private var released = false

            func waitForRelease() async throws {
                startCount += 1
                let waiters = startedWaiters
                startedWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume()
                }
                if released { return }
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        if Task.isCancelled {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        if released {
                            continuation.resume()
                            return
                        }
                        self.throwingContinuation = continuation
                    }
                } onCancel: {
                    Task { await self.cancelGate() }
                }
            }

            func waitUntilStarted() async {
                if startCount > 0 { return }
                await withCheckedContinuation { continuation in
                    startedWaiters.append(continuation)
                }
            }

            func release() {
                released = true
                throwingContinuation?.resume()
                throwingContinuation = nil
            }

            private func cancelGate() {
                throwingContinuation?.resume(throwing: CancellationError())
                throwingContinuation = nil
            }
        }

        let coordinator = PageLoadCoordinator<String>()
        let key = PageCacheKey(editionKey: "en", pageIndex: 3)
        let gate = Gate()

        let waiterA = Task {
            try await coordinator.load(key: key) {
                try await gate.waitForRelease()
                return "decoded-page-3"
            }
        }
        await gate.waitUntilStarted()

        let waiterB = Task {
            try await coordinator.load(key: key) {
                try await gate.waitForRelease()
                return "decoded-page-3"
            }
        }
        // Yield briefly so waiterB registers on the actor before waiterA cancels.
        try await Task.sleep(for: .milliseconds(25))

        waiterA.cancel()
        do {
            _ = try await waiterA.value
            Issue.record("Expected waiterA to throw CancellationError")
        } catch is CancellationError {
            // Expected: waiterA unblocked immediately.
        }

        // Release gate: waiterB must still succeed and the underlying operation only started once.
        await gate.release()
        let resultB = try await waiterB.value
        #expect(resultB == "decoded-page-3")
        #expect(await gate.startCount == 1)

        // Verify cancelAll() cancels active on-demand loads and unblocks waiters.
        let gate2 = Gate()
        let key2 = PageCacheKey(editionKey: "en", pageIndex: 4)
        let waiterC = Task {
            try await coordinator.load(key: key2) {
                try await gate2.waitForRelease()
                return "never"
            }
        }
        await gate2.waitUntilStarted()
        await coordinator.cancelAll()

        do {
            _ = try await waiterC.value
            Issue.record("Expected waiterC to throw CancellationError after cancelAll()")
        } catch is CancellationError {
            // Expected.
        }
        #expect(await coordinator.inFlightKeys.isEmpty)
    }

    @Test func testCellLoadTaskTrackerGuardsStaleDidEndDisplayingAndCompletion() async {
        var tracker = CellLoadTaskTracker<IndexPath>()
        let indexPath = IndexPath(indexes: [0, 3])
        let tokenA = UUID()
        let tokenB = UUID()

        let taskA = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(60))
        }
        tracker.register(for: indexPath, token: tokenA, task: taskA)
        #expect(tracker.activeToken(for: indexPath) == tokenA)
        #expect(tracker.count == 1)

        // Re-configuring the same indexPath with a new cell token cancels taskA and tracks taskB.
        let taskB = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(60))
        }
        tracker.register(for: indexPath, token: tokenB, task: taskB)
        #expect(taskA.isCancelled)
        #expect(!taskB.isCancelled)
        #expect(tracker.activeToken(for: indexPath) == tokenB)

        // Late didEndDisplaying from the old cell (tokenA) must NOT cancel or remove taskB.
        let canceledStale = tracker.cancelIfMatching(for: indexPath, token: tokenA)
        #expect(canceledStale == false)
        #expect(!taskB.isCancelled)
        #expect(tracker.activeToken(for: indexPath) == tokenB)

        // Late completion cleanup from taskA must NOT remove taskB.
        let completedStale = tracker.completeIfMatching(for: indexPath, token: tokenA)
        #expect(completedStale == false)
        #expect(tracker.activeToken(for: indexPath) == tokenB)

        // Matching didEndDisplaying (tokenB) cancels and removes taskB.
        let canceledActive = tracker.cancelIfMatching(for: indexPath, token: tokenB)
        #expect(canceledActive == true)
        #expect(taskB.isCancelled)
        #expect(tracker.activeToken(for: indexPath) == nil)
        #expect(tracker.count == 0)

        // Matching completion removes entry without canceling the task.
        let tokenC = UUID()
        let taskC = Task<Void, Never> {}
        tracker.register(for: indexPath, token: tokenC, task: taskC)
        let completedActive = tracker.completeIfMatching(for: indexPath, token: tokenC)
        #expect(completedActive == true)
        #expect(!taskC.isCancelled)
        #expect(tracker.count == 0)

        // cancelAll cancels and clears all active tasks.
        let otherIndexPath = IndexPath(indexes: [0, 4])
        let taskD = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        let taskE = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        tracker.register(for: indexPath, token: UUID(), task: taskD)
        tracker.register(for: otherIndexPath, token: UUID(), task: taskE)
        tracker.cancelAll()
        #expect(taskD.isCancelled)
        #expect(taskE.isCancelled)
        #expect(tracker.count == 0)
    }

    @Test func testPageTurnAnimationPolicy() {
        #expect(PageTurnAnimationPolicy.shouldAnimatePageTurn(instantPageTurns: false) == true)
        #expect(PageTurnAnimationPolicy.shouldAnimatePageTurn(instantPageTurns: true) == false)
    }

    @Test func testReaderTapZoneDoubleTapExclusionEliminatesEdgeDelay() {
        // Unzoomed page-turn edge zones must reject double-tap so single-tap page turns fire with zero delay.
        #expect(ReaderTapZone.isPageTurnEdge(normalizedX: 0.0) == true)
        #expect(ReaderTapZone.isPageTurnEdge(normalizedX: 0.27) == true)
        #expect(ReaderTapZone.isPageTurnEdge(normalizedX: 0.28) == false)
        #expect(ReaderTapZone.isPageTurnEdge(normalizedX: 0.50) == false)
        #expect(ReaderTapZone.isPageTurnEdge(normalizedX: 0.72) == false)
        #expect(ReaderTapZone.isPageTurnEdge(normalizedX: 0.73) == true)
        #expect(ReaderTapZone.isPageTurnEdge(normalizedX: 1.0) == true)

        #expect(ReaderTapZone.shouldAcceptDoubleTap(normalizedX: 0.10, isZoomedIn: false) == false)
        #expect(ReaderTapZone.shouldAcceptDoubleTap(normalizedX: 0.90, isZoomedIn: false) == false)
        #expect(ReaderTapZone.shouldAcceptDoubleTap(normalizedX: 0.50, isZoomedIn: false) == true)

        // While zoomed in, double-tap anywhere zooms back out.
        #expect(ReaderTapZone.shouldAcceptDoubleTap(normalizedX: 0.10, isZoomedIn: true) == true)
        #expect(ReaderTapZone.shouldAcceptDoubleTap(normalizedX: 0.90, isZoomedIn: true) == true)
        #expect(ReaderTapZone.shouldAcceptDoubleTap(normalizedX: 0.50, isZoomedIn: true) == true)

        // Center-tap HUD debounce must stay well below UIKit's ~350 ms double-tap timeout.
        #expect(ReaderTapZone.centerTapDebounceMilliseconds == 160)
    }

    #if canImport(UIKit)
    @Test @MainActor func testReaderControllerDoesNotEmitProgressOnInitialLayoutOrReconcileJump() throws {
        let png = try makePNG(width: 20, height: 30)
        struct StubProvider: PageProvider, Sendable {
            let pageCount: Int
            let data: Data
            func pageData(at index: Int) async throws -> Data { data }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { (20, 30) }
        }

        let editionRaw = Edition(id: "v1:raw", key: "raw", label: "Raw", pageCount: 10, isDefault: true, volumeID: "v1")
        let editionEn = Edition(id: "v1:en", key: "en", label: "English", pageCount: 12, isDefault: false, volumeID: "v1")
        let volume = Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Test", editions: [editionRaw, editionEn])

        let controller = MangaReaderViewController(
            volume: volume,
            editions: [editionRaw, editionEn],
            initialEditionKey: "raw",
            initialPage: 0,
            providerFactory: { ed in
                StubProvider(pageCount: ed.pageCount, data: png)
            }
        )

        var emitted: [ReadingProgress] = []
        controller.onProgressChange = { progress in
            emitted.append(progress)
        }

        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.layoutIfNeeded()
        // Initial layout must NEVER emit slot 0 progress.
        #expect(emitted.isEmpty)

        // Programmatic reconcile jump to ("en", 7) must also NOT emit progress.
        controller.applyReconciledPosition(editionKey: "en", pageIndex: 7)
        #expect(controller.currentSnapshot.editionKey == "en")
        #expect(controller.currentSnapshot.currentPageIndex == 7)
        #expect(emitted.isEmpty)

        // Explicit user navigation DOES emit progress.
        controller.jumpToPage(8, animated: false)
        #expect(emitted.count == 1)
        #expect(emitted[0].editionKey == "en")
        #expect(emitted[0].pageIndex == 8)
    }
    #endif

    private func makePNG(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cgImage = context.makeImage() else {
            throw PagePrefetchError.decodeFailed(pageIndex: 0)
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw PagePrefetchError.decodeFailed(pageIndex: 0)
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw PagePrefetchError.decodeFailed(pageIndex: 0)
        }
        return data as Data
    }
}
