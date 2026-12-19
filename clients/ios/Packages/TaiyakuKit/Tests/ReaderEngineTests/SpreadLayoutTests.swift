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

    @Test func testDoubleSpreadWithMultipleRegroupBreakpoints() {
        // Default empty breakpoints: cover solo, then (1,2), (3,4), (5,6), solo 7.
        let defaultSlots = SpreadLayoutCalculator.buildSlots(
            pageCount: 8,
            landscapePages: [],
            mode: .doubleSpread,
            regroupBreakpoints: []
        )
        #expect(defaultSlots == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .pair(leading: 3, trailing: 4),
            .pair(leading: 5, trailing: 6),
            .single(7),
        ])

        // Single mid-volume breakpoint at page 4 forces boundary before 4: page 3 solo, (4,5), (6,7).
        let midBreak = SpreadLayoutCalculator.buildSlots(
            pageCount: 8,
            landscapePages: [],
            mode: .doubleSpread,
            regroupBreakpoints: [4]
        )
        #expect(midBreak == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .single(3),
            .pair(leading: 4, trailing: 5),
            .pair(leading: 6, trailing: 7),
        ])

        // Multiple mid-volume breakpoints at pages 4 and 7.
        let multiBreak = SpreadLayoutCalculator.buildSlots(
            pageCount: 10,
            landscapePages: [],
            mode: .doubleSpread,
            regroupBreakpoints: [4, 7]
        )
        #expect(multiBreak == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .single(3),
            .pair(leading: 4, trailing: 5),
            .single(6),
            .pair(leading: 7, trailing: 8),
            .single(9),
        ])

        // Combined cover breakpoint (0) and mid-volume breakpoint (3).
        let coverAndMid = SpreadLayoutCalculator.buildSlots(
            pageCount: 7,
            landscapePages: [],
            mode: .doubleSpread,
            regroupBreakpoints: [0, 3]
        )
        #expect(coverAndMid == [
            .pair(leading: 0, trailing: 1),
            .single(2),
            .pair(leading: 3, trailing: 4),
            .pair(leading: 5, trailing: 6),
        ])

        // Landscape page stays solo and interacts cleanly with mid-volume breakpoints.
        let withLandscape = SpreadLayoutCalculator.buildSlots(
            pageCount: 8,
            landscapePages: [3],
            mode: .doubleSpread,
            regroupBreakpoints: [5]
        )
        #expect(withLandscape == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .single(3),
            .single(4),
            .pair(leading: 5, trailing: 6),
            .single(7),
        ])

        // Landscape cover stays solo even with breakpoint at 0.
        let landscapeCover = SpreadLayoutCalculator.buildSlots(
            pageCount: 4,
            landscapePages: [0],
            mode: .doubleSpread,
            regroupBreakpoints: [0]
        )
        #expect(landscapeCover == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .single(3),
        ])

        // Out-of-range breakpoints are ignored without crashing.
        let outOfRange = SpreadLayoutCalculator.buildSlots(
            pageCount: 5,
            landscapePages: [],
            mode: .doubleSpread,
            regroupBreakpoints: [-2, 99]
        )
        #expect(outOfRange == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .pair(leading: 3, trailing: 4),
        ])

        // hasBreakpoint identifies slots beginning on an active breakpoint.
        #expect(!SpreadLayoutCalculator.hasBreakpoint(in: .single(3), breakpoints: [4]))
        #expect(SpreadLayoutCalculator.hasBreakpoint(in: .pair(leading: 4, trailing: 5), breakpoints: [4]))
        #expect(SpreadLayoutCalculator.hasBreakpoint(in: .pair(leading: 0, trailing: 1), breakpoints: [0]))
    }

    @Test func testToggleRegroupCoversAllEdgeCasesAndRoundTripsCleanly() {
        // 1. Cover page 0 toggles on and off cleanly.
        let afterCoverOn = SpreadLayoutCalculator.toggleRegroup(
            at: 0,
            pageCount: 6,
            currentBreakpoints: []
        )
        #expect(afterCoverOn == [0])
        #expect(SpreadLayoutCalculator.buildSlots(pageCount: 6, mode: .doubleSpread, regroupBreakpoints: afterCoverOn) == [
            .pair(leading: 0, trailing: 1),
            .pair(leading: 2, trailing: 3),
            .pair(leading: 4, trailing: 5),
        ])

        let afterCoverOff = SpreadLayoutCalculator.toggleRegroup(
            at: 0,
            pageCount: 6,
            currentBreakpoints: afterCoverOn
        )
        #expect(afterCoverOff.isEmpty)

        // Trailing page 1 of cover pair (0, 1) cleanly removes 0 rather than leaving redundant {0, 1}.
        let afterTrailingCoverSplit = SpreadLayoutCalculator.toggleRegroup(
            at: 1,
            pageCount: 6,
            currentBreakpoints: [0]
        )
        #expect(afterTrailingCoverSplit.isEmpty)

        // Cover page 0 is a no-op when page 0 or 1 is landscape or volume has only 1 page.
        #expect(SpreadLayoutCalculator.toggleRegroup(at: 0, pageCount: 1, currentBreakpoints: []).isEmpty)
        #expect(SpreadLayoutCalculator.toggleRegroup(at: 0, pageCount: 4, landscapePages: [0], currentBreakpoints: []).isEmpty)
        #expect(SpreadLayoutCalculator.toggleRegroup(at: 0, pageCount: 4, landscapePages: [1], currentBreakpoints: []).isEmpty)

        // 2. Leading page of a mid-volume pair toggles breakpoint at page + 1 on and off.
        let afterLeadingSplit = SpreadLayoutCalculator.toggleRegroup(
            at: 1,
            pageCount: 6,
            currentBreakpoints: []
        )
        #expect(afterLeadingSplit == [2])
        #expect(SpreadLayoutCalculator.buildSlots(pageCount: 6, mode: .doubleSpread, regroupBreakpoints: afterLeadingSplit) == [
            .single(0),
            .single(1),
            .pair(leading: 2, trailing: 3),
            .pair(leading: 4, trailing: 5),
        ])
        let afterLeadingUndo = SpreadLayoutCalculator.toggleRegroup(
            at: 1,
            pageCount: 6,
            currentBreakpoints: afterLeadingSplit
        )
        #expect(afterLeadingUndo.isEmpty)

        // 3. Trailing page of a mid-volume pair inserts breakpoint at that page, and toggling again undoes it.
        let afterTrailingSplit = SpreadLayoutCalculator.toggleRegroup(
            at: 4,
            pageCount: 8,
            currentBreakpoints: []
        )
        #expect(afterTrailingSplit == [4])
        #expect(SpreadLayoutCalculator.buildSlots(pageCount: 8, mode: .doubleSpread, regroupBreakpoints: afterTrailingSplit) == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .single(3),
            .pair(leading: 4, trailing: 5),
            .pair(leading: 6, trailing: 7),
        ])
        let afterTrailingUndo = SpreadLayoutCalculator.toggleRegroup(
            at: 4,
            pageCount: 8,
            currentBreakpoints: afterTrailingSplit
        )
        #expect(afterTrailingUndo.isEmpty)

        // 4. Multiple mid-volume breakpoints can be toggled independently and undone cleanly.
        let twoBreaks = SpreadLayoutCalculator.toggleRegroup(
            at: 7,
            pageCount: 10,
            currentBreakpoints: [4]
        )
        #expect(twoBreaks == [4, 7])
        let removeSecond = SpreadLayoutCalculator.toggleRegroup(
            at: 7,
            pageCount: 10,
            currentBreakpoints: twoBreaks
        )
        #expect(removeSecond == [4])

        // 5. Last page: splitting trailing page of final pair (3, 4) in 5-page volume makes 4 solo,
        //    and toggling at 4 again re-pairs (3, 4).
        let splitFinalPair = SpreadLayoutCalculator.toggleRegroup(
            at: 4,
            pageCount: 5,
            currentBreakpoints: []
        )
        #expect(splitFinalPair == [4])
        #expect(SpreadLayoutCalculator.buildSlots(pageCount: 5, mode: .doubleSpread, regroupBreakpoints: splitFinalPair) == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .single(3),
            .single(4),
        ])
        let undoFinalPair = SpreadLayoutCalculator.toggleRegroup(
            at: 4,
            pageCount: 5,
            currentBreakpoints: splitFinalPair
        )
        #expect(undoFinalPair.isEmpty)

        // Unpaired trailing last page with no active breakpoint is a no-op.
        #expect(SpreadLayoutCalculator.toggleRegroup(at: 5, pageCount: 6, currentBreakpoints: []).isEmpty)

        // 6. Landscape page interaction: landscape page itself is a no-op, while solo portrait page
        //    before landscape with an active breakpoint cleanly removes that breakpoint.
        #expect(SpreadLayoutCalculator.toggleRegroup(at: 3, pageCount: 8, landscapePages: [3], currentBreakpoints: []).isEmpty)
        let undoBeforeLandscape = SpreadLayoutCalculator.toggleRegroup(
            at: 2,
            pageCount: 6,
            landscapePages: [3],
            currentBreakpoints: [2]
        )
        #expect(undoBeforeLandscape.isEmpty)

        // Out-of-bounds page index returns breakpoints unchanged.
        #expect(SpreadLayoutCalculator.toggleRegroup(at: -1, pageCount: 6, currentBreakpoints: [2]) == [2])
        #expect(SpreadLayoutCalculator.toggleRegroup(at: 6, pageCount: 6, currentBreakpoints: [2]) == [2])

        // 7. Redundant breakpoint `[0, 4]` toggled at page 4 strips stale `4` and inserts `5` -> `[0, 5]`.
        let redundantSlots = SpreadLayoutCalculator.buildSlots(
            pageCount: 8,
            mode: .doubleSpread,
            regroupBreakpoints: [0, 4]
        )
        #expect(redundantSlots == [
            .pair(leading: 0, trailing: 1),
            .pair(leading: 2, trailing: 3),
            .pair(leading: 4, trailing: 5),
            .pair(leading: 6, trailing: 7),
        ])
        let afterRedundantToggle = SpreadLayoutCalculator.toggleRegroup(
            at: 4,
            pageCount: 8,
            currentBreakpoints: [0, 4]
        )
        #expect(afterRedundantToggle == [0, 5])
        let hudRedundantAction = FilmstripPresentationBuilder.currentSlotRegroupAction(
            currentPageIndex: 4,
            slots: redundantSlots,
            pageCount: 8,
            landscapePages: [],
            regroupBreakpoints: [0, 4]
        )
        #expect(hudRedundantAction?.kind == .regroupFromPage(4))

        // 8. Consecutive breakpoints `[4, 5]` on `.single(4)`: both toggleRegroup and HUD action clear `5` to pair (4, 5).
        let consecutiveSlots = SpreadLayoutCalculator.buildSlots(
            pageCount: 8,
            mode: .doubleSpread,
            regroupBreakpoints: [4, 5]
        )
        #expect(consecutiveSlots == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .single(3),
            .single(4),
            .pair(leading: 5, trailing: 6),
            .single(7),
        ])
        let afterConsecutiveToggle = SpreadLayoutCalculator.toggleRegroup(
            at: 4,
            pageCount: 8,
            currentBreakpoints: [4, 5]
        )
        #expect(afterConsecutiveToggle == [4])
        let hudConsecutiveAction = FilmstripPresentationBuilder.currentSlotRegroupAction(
            currentPageIndex: 4,
            slots: consecutiveSlots,
            pageCount: 8,
            landscapePages: [],
            regroupBreakpoints: [4, 5]
        )
        #expect(hudConsecutiveAction?.kind == .clearBreakpoint(5))

        // 9. Stale cover breakpoint `0` when page 1 is landscape clears cleanly in both toggleRegroup and HUD action.
        let landscapePage1Slots = SpreadLayoutCalculator.buildSlots(
            pageCount: 4,
            landscapePages: [1],
            mode: .doubleSpread,
            regroupBreakpoints: [0]
        )
        #expect(landscapePage1Slots == [
            .single(0),
            .single(1),
            .pair(leading: 2, trailing: 3),
        ])
        let afterClearStaleCover = SpreadLayoutCalculator.toggleRegroup(
            at: 0,
            pageCount: 4,
            landscapePages: [1],
            currentBreakpoints: [0]
        )
        #expect(afterClearStaleCover.isEmpty)
        let hudStaleCoverAction = FilmstripPresentationBuilder.currentSlotRegroupAction(
            currentPageIndex: 0,
            slots: landscapePage1Slots,
            pageCount: 4,
            landscapePages: [1],
            regroupBreakpoints: [0]
        )
        #expect(hudStaleCoverAction?.kind == .clearBreakpoint(0))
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

    @Test func testPagesAtRestOnTheSlotTheReaderIsInLeaveThemOnTheirPage() {
        let pair = PageSlot.pair(leading: 25, trailing: 26)
        #expect(pair.settledPage(from: 25) == 25)
        #expect(pair.settledPage(from: 26) == 26)
        #expect(pair.settledPage(from: 24) == 25)
        #expect(pair.settledPage(from: 27) == 25)
        #expect(PageSlot.single(26).settledPage(from: 26) == 26)
        #expect(PageSlot.single(26).settledPage(from: 25) == 26)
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

        let portraitPNG = try makePNG(width: 1200, height: 1800)
        let thumb = try #require(PageImageDecoder.decodeCGImage(from: portraitPNG, maxPixelSize: 180))
        #expect(thumb.width == 120)
        #expect(thumb.height == 180)
        #expect(PageImageDecoder.decodeCGImage(from: Data(), maxPixelSize: 300) == nil)
    }

    @Test func testThumbnailConcurrencyGateBoundsAndCancelsQueuedWaiters() async throws {
        let gate = ThumbnailConcurrencyGate(limit: 2)
        try await gate.acquire()
        try await gate.acquire()
        #expect(await gate.activeCount == 2)

        let cancelledWaiter = Task {
            try await gate.acquire()
        }
        // Let queued waiter suspend on the gate.
        for _ in 0..<25 where await gate.waitingCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await gate.waitingCount == 1)

        cancelledWaiter.cancel()
        do {
            try await cancelledWaiter.value
            Issue.record("Expected queued waiter to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        #expect(await gate.waitingCount == 0)
        #expect(await gate.activeCount == 2)

        let nextWaiter = Task {
            try await gate.acquire()
        }
        for _ in 0..<25 where await gate.waitingCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await gate.release()
        try await nextWaiter.value
        #expect(await gate.activeCount == 2)

        await gate.release()
        await gate.release()
        #expect(await gate.activeCount == 0)
    }

    @Test func testNormalizeBreakpointsPrunesRedundantParityEntries() {
        // Regrouping page 4, then cover page 0 makes breakpoint 4 redundant because `(4, 5)`
        // already pairs naturally under `[0]`.
        let afterCoverToggle = SpreadLayoutCalculator.toggleRegroup(
            at: 0,
            pageCount: 8,
            landscapePages: [],
            currentBreakpoints: [4]
        )
        #expect(afterCoverToggle == [0])

        // Clearing page 4 from `[4, 5]` leaves `[5]`, which matches the unregrouped layout `[]`.
        let normalized = SpreadLayoutCalculator.normalizeBreakpoints(
            [5],
            pageCount: 8,
            landscapePages: []
        )
        #expect(normalized.isEmpty)

        // Active non-redundant breakpoints remain intact.
        #expect(
            SpreadLayoutCalculator.normalizeBreakpoints(
                [4],
                pageCount: 8,
                landscapePages: []
            ) == [4]
        )
    }

    @Test func testFilmstripPresentationVisualOrderLabelsBadgesAndContextMenus() {
        // RTL puts leading page on the right and trailing page on the left; flows right-to-left.
        let rtlPair = FilmstripPresentationBuilder.presentation(
            for: .pair(leading: 1, trailing: 2),
            pageCount: 8,
            landscapePages: [],
            regroupBreakpoints: [],
            direction: .rtl,
            mode: .doubleSpread
        )
        #expect(rtlPair.visualPagesLeftToRight == [2, 1])
        #expect(rtlPair.label == "2–3")
        #expect(rtlPair.flowsRightToLeft == true)
        #expect(rtlPair.hasBreakpoint == false)
        #expect(rtlPair.isLandscapeSingle == false)
        #expect(rtlPair.contextActions.map(\.kind) == [.regroupFromPage(2)])
        #expect(rtlPair.contextActions.map(\.title) == ["Regroup from page 3"])

        // LTR puts leading page on the left and trailing page on the right; flows left-to-right.
        let ltrPair = FilmstripPresentationBuilder.presentation(
            for: .pair(leading: 4, trailing: 5),
            pageCount: 8,
            landscapePages: [],
            regroupBreakpoints: [4],
            direction: .ltr,
            mode: .doubleSpread
        )
        #expect(ltrPair.visualPagesLeftToRight == [4, 5])
        #expect(ltrPair.label == "5–6")
        #expect(ltrPair.flowsRightToLeft == false)
        #expect(ltrPair.hasBreakpoint == true)
        #expect(ltrPair.contextActions.map(\.kind) == [
            .clearBreakpoint(4),
            .regroupFromPage(5),
            .resetAll,
        ])

        // Forced-solo page immediately before breakpoint offers clearing that breakpoint + reset.
        let forcedSolo = FilmstripPresentationBuilder.presentation(
            for: .single(3),
            pageCount: 8,
            landscapePages: [],
            regroupBreakpoints: [4],
            direction: .rtl,
            mode: .doubleSpread
        )
        #expect(forcedSolo.label == "4")
        #expect(forcedSolo.hasBreakpoint == false)
        #expect(forcedSolo.showsRegroupIndicator == true)
        #expect(forcedSolo.contextActions.map(\.kind) == [.clearBreakpoint(4), .resetAll])
        #expect(forcedSolo.contextActions.first?.title == "Un-regroup this page")

        // Consecutive breakpoints on a single page disambiguate the two un-regroup labels.
        let consecutiveSolo = FilmstripPresentationBuilder.presentation(
            for: .single(3),
            pageCount: 8,
            landscapePages: [],
            regroupBreakpoints: [3, 4],
            direction: .rtl,
            mode: .doubleSpread
        )
        #expect(consecutiveSolo.contextActions.map(\.kind) == [.clearBreakpoint(3), .clearBreakpoint(4), .resetAll])
        #expect(consecutiveSolo.contextActions.prefix(2).map(\.title) == ["Un-regroup page 4", "Un-regroup page 5"])

        // Cover page 0 offers regrouping when unpaired, and clearing when breakpoint 0 is active.
        let soloCover = FilmstripPresentationBuilder.presentation(
            for: .single(0),
            pageCount: 8,
            landscapePages: [],
            regroupBreakpoints: [],
            direction: .rtl,
            mode: .doubleSpread
        )
        #expect(soloCover.contextActions.map(\.kind) == [.regroupFromPage(0)])

        let pairedCover = FilmstripPresentationBuilder.presentation(
            for: .pair(leading: 0, trailing: 1),
            pageCount: 8,
            landscapePages: [],
            regroupBreakpoints: [0],
            direction: .rtl,
            mode: .doubleSpread
        )
        #expect(pairedCover.hasBreakpoint == true)
        #expect(pairedCover.contextActions.map(\.kind) == [.clearBreakpoint(0), .resetAll])

        // Landscape single renders wider; vertical mode never flows right-to-left and hides regroup actions.
        let landscapeVertical = FilmstripPresentationBuilder.presentation(
            for: .single(2),
            pageCount: 8,
            landscapePages: [2],
            regroupBreakpoints: [2],
            direction: .rtl,
            mode: .vertical
        )
        #expect(landscapeVertical.isLandscapeSingle == true)
        #expect(landscapeVertical.flowsRightToLeft == false)
        #expect(landscapeVertical.hasBreakpoint == false)
        #expect(landscapeVertical.contextActions.isEmpty)

        // Bottom HUD primary regroup action tracks the active slot accurately.
        let defaultSlots = SpreadLayoutCalculator.buildSlots(pageCount: 8, mode: .doubleSpread, regroupBreakpoints: [])
        let hudPairAction = FilmstripPresentationBuilder.currentSlotRegroupAction(
            currentPageIndex: 3,
            slots: defaultSlots,
            pageCount: 8,
            landscapePages: [],
            regroupBreakpoints: []
        )
        #expect(hudPairAction?.kind == .regroupFromPage(3))
        #expect(hudPairAction?.title == "Regroup from this page")

        let splitSlots = SpreadLayoutCalculator.buildSlots(pageCount: 8, mode: .doubleSpread, regroupBreakpoints: [4])
        let hudClearFromSolo = FilmstripPresentationBuilder.currentSlotRegroupAction(
            currentPageIndex: 3,
            slots: splitSlots,
            pageCount: 8,
            landscapePages: [],
            regroupBreakpoints: [4]
        )
        #expect(hudClearFromSolo?.kind == .clearBreakpoint(4))
        #expect(hudClearFromSolo?.title == "Un-regroup this page")

        let hudBreakpointStartActions = FilmstripPresentationBuilder.currentSlotRegroupActions(
            currentPageIndex: 4,
            slots: splitSlots,
            pageCount: 8,
            landscapePages: [],
            regroupBreakpoints: [4]
        )
        #expect(hudBreakpointStartActions.map(\.kind) == [.clearBreakpoint(4), .regroupFromPage(5)])
        #expect(hudBreakpointStartActions.first?.title == "Un-regroup this page")

        // Landscape page has no applicable regroup action.
        let landscapeSlots = SpreadLayoutCalculator.buildSlots(
            pageCount: 8,
            landscapePages: [3],
            mode: .doubleSpread,
            regroupBreakpoints: []
        )
        #expect(
            FilmstripPresentationBuilder.currentSlotRegroupAction(
                currentPageIndex: 3,
                slots: landscapeSlots,
                pageCount: 8,
                landscapePages: [3],
                regroupBreakpoints: []
            ) == nil
        )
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

    @Test func testLandscapePagesExtractedFromOPDSStreamMetadataAndMergedWithPersistedAndWorkDetail() throws {
        let baseURL = try #require(URL(string: "https://opds.example.com/page"))
        let readingOrder = [
            OPDSReadingOrderLink(url: baseURL.appendingPathComponent("0"), width: 800, height: 1200),
            OPDSReadingOrderLink(url: baseURL.appendingPathComponent("1"), width: 1200, height: 1200),
            OPDSReadingOrderLink(url: baseURL.appendingPathComponent("2"), width: 2400, height: 1600),
            OPDSReadingOrderLink(url: baseURL.appendingPathComponent("3"), width: nil, height: 1200),
            OPDSReadingOrderLink(url: baseURL.appendingPathComponent("4"), width: 1600, height: 0),
            OPDSReadingOrderLink(url: baseURL.appendingPathComponent("5"), width: 1800, height: 1200),
        ]
        let rawEdition = Edition(
            id: "v1:raw",
            key: "raw",
            label: "Raw",
            pageCount: 10,
            isDefault: true,
            streamMetadata: OPDSStreamMetadata(readingOrder: readingOrder)
        )
        let enEdition = Edition(
            id: "v1:en",
            key: "en",
            label: "English",
            pageCount: 10,
            isDefault: false,
            streamMetadata: OPDSStreamMetadata(readingOrder: [
                OPDSReadingOrderLink(url: baseURL.appendingPathComponent("e0"), width: 1900, height: 1200),
            ])
        )

        #expect(SpreadLayoutCalculator.landscapePages(from: rawEdition) == [2, 5])
        #expect(SpreadLayoutCalculator.landscapePages(from: enEdition) == [0])

        let detail = TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Test", reading: .rtl),
            editions: [
                "raw": TaiyakuSidecarEdition(
                    label: "Raw",
                    members: [TaiyakuMember(path: "raw.cbz", sha256: "abc", pages: 10)],
                    spreads: [7]
                ),
                "fr": TaiyakuSidecarEdition(
                    label: "French",
                    members: [TaiyakuMember(path: "fr.cbz", sha256: "def", pages: 10)],
                    spreads: [4]
                ),
            ],
            hub: "raw"
        )

        let mergedRaw = SpreadLayoutCalculator.mergedLandscapePages(
            for: "raw",
            editions: [rawEdition, enEdition],
            persistedByEdition: ["raw": [-1, 3]],
            workDetail: detail
        )
        #expect(mergedRaw == [2, 3, 5, 7])

        let mergedAll = SpreadLayoutCalculator.mergedLandscapePagesByEdition(
            editions: [rawEdition, enEdition],
            persistedByEdition: ["raw": [3], "de": [6]],
            workDetail: detail
        )
        #expect(mergedAll == [
            "raw": [2, 3, 5, 7],
            "en": [0],
            "fr": [4],
            "de": [6],
        ])
    }

    @Test func testAnchorPreservingDisplayDiffInLTRAndRTL() throws {
        // Applies a diff's deletes (old coords) then inserts (new coords) to verify exact display order.
        func apply(
            _ diff: AnchorPreservingSlotDiff,
            to oldDisplay: [PageSlot],
            newDisplay: [PageSlot]
        ) -> [PageSlot] {
            var working = oldDisplay
            for idx in diff.deletedDisplayIndices.sorted(by: >) {
                working.remove(at: idx)
            }
            for idx in diff.insertedDisplayIndices.sorted() {
                working.insert(newDisplay[idx], at: idx)
            }
            return working
        }

        let oldSlots = SpreadLayoutCalculator.buildSlots(pageCount: 8, landscapePages: [], mode: .doubleSpread)
        // [S0, P12, P34, P56, S7]
        let newSlots = SpreadLayoutCalculator.buildSlots(pageCount: 8, landscapePages: [4], mode: .doubleSpread)
        // [S0, P12, S3, S4, P56, S7]

        // LTR: anchor on page 1 (P12) stays at displayIndex 1; ahead items after it update.
        let ltrDiff = try #require(SpreadLayoutCalculator.anchorPreservingDisplayDiff(
            from: oldSlots,
            to: newSlots,
            anchorPage: 1,
            direction: .ltr,
            mode: .doubleSpread
        ))
        #expect(ltrDiff.oldAnchorDisplayIndex == 1)
        #expect(ltrDiff.newAnchorDisplayIndex == 1)
        #expect(ltrDiff.displayIndexDelta == 0)
        #expect(!ltrDiff.deletedDisplayIndices.contains(ltrDiff.oldAnchorDisplayIndex))
        #expect(!ltrDiff.insertedDisplayIndices.contains(ltrDiff.newAnchorDisplayIndex))
        #expect(apply(ltrDiff, to: oldSlots, newDisplay: newSlots) == newSlots)

        // RTL: anchor on page 1 (P12) shifts from displayIndex 3 to 4 (+1 offset compensation).
        let rtlDiff = try #require(SpreadLayoutCalculator.anchorPreservingDisplayDiff(
            from: oldSlots,
            to: newSlots,
            anchorPage: 1,
            direction: .rtl,
            mode: .doubleSpread
        ))
        #expect(rtlDiff.oldAnchorDisplayIndex == 3)
        #expect(rtlDiff.newAnchorDisplayIndex == 4)
        #expect(rtlDiff.displayIndexDelta == 1)
        #expect(!rtlDiff.deletedDisplayIndices.contains(rtlDiff.oldAnchorDisplayIndex))
        #expect(!rtlDiff.insertedDisplayIndices.contains(rtlDiff.newAnchorDisplayIndex))
        #expect(apply(rtlDiff, to: Array(oldSlots.reversed()), newDisplay: Array(newSlots.reversed())) == Array(newSlots.reversed()))

        // When the anchor slot itself splits (anchor is page 3, and page 4 became landscape), returns nil.
        #expect(SpreadLayoutCalculator.anchorPreservingDisplayDiff(
            from: oldSlots,
            to: newSlots,
            anchorPage: 3,
            direction: .rtl,
            mode: .doubleSpread
        ) == nil)

        // Vertical mode returns nil.
        #expect(SpreadLayoutCalculator.anchorPreservingDisplayDiff(
            from: oldSlots,
            to: newSlots,
            anchorPage: 1,
            direction: .ltr,
            mode: .vertical
        ) == nil)
    }

    @Test func testPageSlotStatusStateTracksPerSideErrorsLoadingAndIsolatedRetry() {
        // Single page: loading -> error -> retry -> loaded.
        var single = PageSlotStatusState()
        single.configure(slot: .single(4), readingDirection: .rtl, hasLeadingImage: false, hasTrailingImage: false)
        #expect(single.isLoading(forPage: 4))
        #expect(!single.showsAnyError)

        single.markFailed("Unable to load page 5.", pageIndex: 4)
        #expect(!single.isLoading(forPage: 4))
        #expect(single.errorMessage(forPage: 4) == "Unable to load page 5.")

        single.beginRetry(pageIndex: 4)
        #expect(single.isLoading(forPage: 4))
        #expect(single.errorMessage(forPage: 4) == nil)

        single.markLoaded(pageIndex: 4)
        #expect(!single.isLoading(forPage: 4))
        #expect(!single.showsAnyError)

        // Half-spread Order A (sibling loads first, then target fails) in both LTR and RTL.
        for direction in [ReadingDirection.ltr, .rtl] {
            var spread = PageSlotStatusState()
            spread.configure(
                slot: .pair(leading: 1, trailing: 2),
                readingDirection: direction,
                hasLeadingImage: false,
                hasTrailingImage: false
            )
            #expect(spread.side(forPage: 1) == (direction == .rtl ? .right : .left))
            #expect(spread.side(forPage: 2) == (direction == .rtl ? .left : .right))

            spread.markLoaded(pageIndex: 1)
            #expect(!spread.isLoading(forPage: 1))
            #expect(spread.isLoading(forPage: 2))

            // Failing page 2 MUST display error on page 2's side even though sibling page 1 is loaded.
            spread.markFailed("Unable to load page 3.", pageIndex: 2)
            #expect(spread.errorMessage(forPage: 2) == "Unable to load page 3.")
            #expect(spread.errorMessage(forPage: 1) == nil)
            #expect(spread.loadedSides == [spread.side(forPage: 1)!])

            // Retrying page 2 clears only page 2's error and leaves sibling page 1 loaded.
            spread.beginRetry(pageIndex: 2)
            #expect(spread.errorMessage(forPage: 2) == nil)
            #expect(spread.isLoading(forPage: 2))
            #expect(spread.loadedSides == [spread.side(forPage: 1)!])

            spread.markLoaded(pageIndex: 2)
            #expect(!spread.showsAnyError)
            #expect(spread.loadedSides == [.left, .right])
        }

        // Half-spread Order B (target fails first, then sibling loads): loading sibling must NOT hide target's error.
        var orderB = PageSlotStatusState()
        orderB.configure(
            slot: .pair(leading: 1, trailing: 2),
            readingDirection: .rtl,
            hasLeadingImage: false,
            hasTrailingImage: false
        )
        orderB.markFailed("Unable to load page 3.", pageIndex: 2)
        #expect(orderB.errorMessage(forPage: 2) == "Unable to load page 3.")

        orderB.markLoaded(pageIndex: 1)
        #expect(orderB.errorMessage(forPage: 2) == "Unable to load page 3.")
        #expect(orderB.errorMessage(forPage: 1) == nil)
        #expect(orderB.loadedSides == [.right])
    }

    @Test func pagesOfNextTwoSlotsFollowTheSlotsAndStopAtTheEnd() {
        let slots: [PageSlot] = [.single(0), .pair(leading: 1, trailing: 2), .single(3), .pair(leading: 4, trailing: 5)]
        #expect(SpreadLayoutCalculator.pagesOfNextTwoSlots(after: 0, in: slots) == [1, 2, 3])
        #expect(SpreadLayoutCalculator.pagesOfNextTwoSlots(after: 1, in: slots) == [3, 4, 5])
        #expect(SpreadLayoutCalculator.pagesOfNextTwoSlots(after: 2, in: slots) == [4, 5])
        #expect(SpreadLayoutCalculator.pagesOfNextTwoSlots(after: 3, in: slots) == [])
        #expect(SpreadLayoutCalculator.pagesOfNextTwoSlots(after: 4, in: slots) == [])
        #expect(SpreadLayoutCalculator.pagesOfNextTwoSlots(after: 0, in: []) == [])
    }

    @Test(arguments: [ReadingDirection.ltr, .rtl], [1, 2])
    func pairIsHeldUntilBothPagesHaveLoadedOrFailed(direction: ReadingDirection, first: Int) throws {
        let second = 3 - first
        var pair = PageSlotStatusState()
        pair.configure(
            slot: .pair(leading: 1, trailing: 2),
            readingDirection: direction,
            hasLeadingImage: false,
            hasTrailingImage: false
        )
        #expect(pair.isHoldingPair)

        // The page that loaded first is not shown yet, and its half keeps its spinner.
        let firstSide = try #require(pair.side(forPage: first))
        let secondSide = try #require(pair.side(forPage: second))
        pair.markLoaded(pageIndex: first)
        #expect(pair.isHoldingPair)
        #expect(!pair.isLoading(forPage: first))
        #expect(pair.showsSpinner(on: firstSide))

        // A partner that fails releases it, and asking for that partner again does not hide it.
        pair.markFailed("Unable to load page.", pageIndex: second)
        #expect(!pair.isHoldingPair)
        #expect(!pair.showsSpinner(on: firstSide))
        #expect(!pair.showsSpinner(on: secondSide))
        pair.beginRetry(pageIndex: second)
        #expect(!pair.isHoldingPair)
        #expect(!pair.showsSpinner(on: firstSide))
        #expect(pair.showsSpinner(on: secondSide))

        // Nor does a retry begun before the other page has come hold that page back.
        pair.configure(
            slot: .pair(leading: 1, trailing: 2),
            readingDirection: direction,
            hasLeadingImage: false,
            hasTrailingImage: false
        )
        pair.markFailed("Unable to load page.", pageIndex: first)
        pair.beginRetry(pageIndex: first)
        #expect(pair.isHoldingPair)
        pair.markLoaded(pageIndex: second)
        #expect(!pair.isHoldingPair)
        #expect(pair.showsSpinner(on: firstSide))
        #expect(!pair.showsSpinner(on: secondSide))

        // A pair with one page at hand is held for the other, and one with both is not held at all.
        pair.configure(
            slot: .pair(leading: 1, trailing: 2),
            readingDirection: direction,
            hasLeadingImage: first == 1,
            hasTrailingImage: first == 2
        )
        #expect(pair.isHoldingPair)
        pair.markLoaded(pageIndex: second)
        #expect(!pair.isHoldingPair)
        pair.configure(
            slot: .pair(leading: 1, trailing: 2),
            readingDirection: direction,
            hasLeadingImage: true,
            hasTrailingImage: true
        )
        #expect(!pair.isHoldingPair)

        // One that failed before is not waited for, but waits for the other. Two that did wait for each other.
        func hold(atHand: Bool, failed: Set<Int>) -> PageSlotStatusState {
            var pair = PageSlotStatusState()
            pair.configure(
                slot: .pair(leading: 1, trailing: 2),
                readingDirection: direction,
                hasLeadingImage: atHand && first == 1,
                hasTrailingImage: atHand && first == 2,
                unreliablePages: failed
            )
            return pair
        }
        #expect(!hold(atHand: true, failed: [second]).isHoldingPair)
        for failed in [[second], [first, second]] as [Set<Int>] {
            var pair = hold(atHand: false, failed: failed)
            pair.markLoaded(pageIndex: second)
            #expect(pair.isHoldingPair)
            pair.markLoaded(pageIndex: first)
            #expect(!pair.isHoldingPair)
        }
        var bothFailed = hold(atHand: false, failed: [first, second])
        bothFailed.markLoaded(pageIndex: first)
        #expect(bothFailed.isHoldingPair)
        bothFailed.stopHoldingPair()
        #expect(!bothFailed.isHoldingPair)

        // A page by itself has nothing to wait for.
        pair.configure(slot: .single(1), readingDirection: direction, hasLeadingImage: false, hasTrailingImage: false)
        #expect(!pair.isHoldingPair)
    }

    @Test func testCellLoadTaskTrackerPerAttemptTokensPreserveReplacementRetry() {
        var tracker = CellLoadTaskTracker<Int>()
        let firstAttempt = UUID()
        let secondAttempt = UUID()

        let task1 = Task<Void, Never> {}
        let task2 = Task<Void, Never> {}
        tracker.register(for: 4, token: firstAttempt, task: task1)
        tracker.register(for: 4, token: secondAttempt, task: task2)

        // Stale completion from the cancelled first attempt must not untrack the replacement attempt.
        #expect(tracker.completeIfMatching(for: 4, token: firstAttempt) == false)
        #expect(tracker.activeToken(for: 4) == secondAttempt)

        #expect(tracker.completeIfMatching(for: 4, token: secondAttempt) == true)
        #expect(tracker.activeToken(for: 4) == nil)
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
        controller.onProgressChange = { progress, _ in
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

        // A spread shows both its pages, so neither is somewhere else to go.
        controller.setLayoutMode(.doubleSpread)
        #expect(controller.isShowing(editionKey: "en", pageIndex: 7))
        #expect([6, 8].filter { controller.isShowing(editionKey: "en", pageIndex: $0) }.count == 1)
        #expect(!controller.isShowing(editionKey: "en", pageIndex: 10))
        #expect(!controller.isShowing(editionKey: "raw", pageIndex: 7))
        controller.setLayoutMode(.single)
        #expect(!controller.isShowing(editionKey: "en", pageIndex: 6))
        #expect(emitted.isEmpty)

        // Explicit user navigation DOES emit progress.
        controller.jumpToPage(8, animated: false)
        #expect(emitted.count == 1)
        #expect(emitted[0].editionKey == "en")
        #expect(emitted[0].pageIndex == 8)
    }

    @Test @MainActor func testReaderControllerPerEditionRegroupBreakpointsAndPersistence() async throws {
        let png = try makePNG(width: 20, height: 30)
        struct StubProvider: PageProvider, Sendable {
            let pageCount: Int
            let data: Data
            func pageData(at index: Int) async throws -> Data { data }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { (20, 30) }
        }

        let editionRaw = Edition(id: "v1:raw", key: "raw", label: "Raw", pageCount: 8, isDefault: true, volumeID: "v1")
        let editionEn = Edition(id: "v1:en", key: "en", label: "English", pageCount: 8, isDefault: false, volumeID: "v1")
        let volume = Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Test", editions: [editionRaw, editionEn])

        let prefs = ReaderPreferences(readingDirection: .rtl, layoutMode: .doubleSpread)
        let controller = MangaReaderViewController(
            volume: volume,
            editions: [editionRaw, editionEn],
            initialEditionKey: "raw",
            initialPage: 3,
            preferences: prefs,
            initialRegroupBreakpointsByEdition: [
                "raw": [4],
                "en": [0, 5],
            ],
            providerFactory: { ed in
                StubProvider(pageCount: ed.pageCount, data: png)
            }
        )

        var savedEvents: [(String, Set<Int>)] = []
        controller.onRegroupBreakpointsChange = { editionKey, breakpoints in
            savedEvents.append((editionKey, breakpoints))
        }

        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        controller.view.layoutIfNeeded()

        #expect(controller.currentSnapshot.regroupBreakpoints == [4])
        #expect(controller.currentSnapshot.slots == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .single(3),
            .pair(leading: 4, trailing: 5),
            .pair(leading: 6, trailing: 7),
        ])

        // Toggle regroup at current page (3): removes breakpoint 4 so (3, 4) re-pair.
        controller.toggleRegroup()
        #expect(controller.currentSnapshot.regroupBreakpoints.isEmpty)
        #expect(savedEvents.count == 1)
        #expect(savedEvents[0].0 == "raw")
        #expect(savedEvents[0].1.isEmpty)

        // Switch edition to "en" and wait for decode-gated swap to complete.
        controller.switchEdition(to: "en")
        for _ in 0..<50 {
            if controller.currentSnapshot.editionKey == "en" && !controller.currentSnapshot.isSwappingEdition {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.currentSnapshot.editionKey == "en")
        #expect(controller.currentSnapshot.regroupBreakpoints == [0, 5])
        #expect(controller.currentSnapshot.slots == [
            .pair(leading: 0, trailing: 1),
            .pair(leading: 2, trailing: 3),
            .single(4),
            .pair(leading: 5, trailing: 6),
            .single(7),
        ])

        // Resetting all regroup breakpoints clears "en" and notifies persistence.
        controller.resetAllRegroupBreakpoints()
        #expect(controller.currentSnapshot.regroupBreakpoints.isEmpty)
        #expect(savedEvents.last?.0 == "en")
        #expect(savedEvents.last?.1.isEmpty == true)
    }

    @Test func testPageThumbnailCacheDownsamplesCachesAndClears() async throws {
        let largePNG = try makePNG(width: 900, height: 1200)
        struct StubProvider: PageProvider, Sendable {
            let pageCount: Int
            let data: Data
            func pageData(at index: Int) async throws -> Data { data }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { (900, 1200) }
        }

        let cache = PageThumbnailCache(config: ThumbnailDecodeConfig(maxPixelSize: 180))
        let provider = StubProvider(pageCount: 5, data: largePNG)

        #expect(cache.cachedThumbnail(editionKey: "raw", pageIndex: 2) == nil)
        let thumb = try await cache.thumbnail(for: 2, editionKey: "raw", provider: provider)
        let cg = try #require(thumb.cgImage)
        #expect(max(cg.width, cg.height) == 180)
        #expect(cache.cachedThumbnail(editionKey: "raw", pageIndex: 2) != nil)

        await cache.clearAll()
        #expect(cache.cachedThumbnail(editionKey: "raw", pageIndex: 2) == nil)
    }

    @Test @MainActor func testReaderControllerRegroupDefaultWithSavedEmptyOverrideAndUnsetFallback() async throws {
        let png = try makePNG(width: 20, height: 30)
        struct StubProvider: PageProvider, Sendable {
            let pageCount: Int
            let data: Data
            func pageData(at index: Int) async throws -> Data { data }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { (20, 30) }
        }

        let editionRaw = Edition(id: "v1:raw", key: "raw", label: "Raw", pageCount: 6, isDefault: true, volumeID: "v1")
        let editionEn = Edition(id: "v1:en", key: "en", label: "English", pageCount: 6, isDefault: false, volumeID: "v1")
        let volume = Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Test", editions: [editionRaw, editionEn])

        let prefs = ReaderPreferences(
            readingDirection: .rtl,
            layoutMode: .doubleSpread,
            regroupPagesDefault: true
        )
        let controller = MangaReaderViewController(
            volume: volume,
            editions: [editionRaw, editionEn],
            initialEditionKey: "raw",
            initialPage: 0,
            preferences: prefs,
            initialRegroupBreakpointsByEdition: ["raw": []],
            providerFactory: { ed in
                StubProvider(pageCount: ed.pageCount, data: png)
            }
        )

        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        controller.view.layoutIfNeeded()

        // "raw" has an explicit saved empty override `[]`, so it must NOT inherit regroupPagesDefault.
        #expect(controller.currentSnapshot.regroupBreakpoints.isEmpty)
        #expect(controller.currentSnapshot.slots == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .pair(leading: 3, trailing: 4),
            .single(5),
        ])

        // Switching to unset edition "en" falls back to `[0]` from regroupPagesDefault == true.
        controller.switchEdition(to: "en")
        for _ in 0..<50 {
            if controller.currentSnapshot.editionKey == "en" && !controller.currentSnapshot.isSwappingEdition {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.currentSnapshot.editionKey == "en")
        #expect(controller.currentSnapshot.regroupBreakpoints == [0])
        #expect(controller.currentSnapshot.slots == [
            .pair(leading: 0, trailing: 1),
            .pair(leading: 2, trailing: 3),
            .pair(leading: 4, trailing: 5),
        ])
    }

    @Test func testPageThumbnailCacheEditionScopedCancelAndEvictPreservesIncomingEdition() async throws {
        actor Gate {
            private var started = false
            private var released = false
            private var startWaiters: [CheckedContinuation<Void, Never>] = []
            private var releaseWaiters: [CheckedContinuation<Void, Error>] = []

            func awaitRelease() async throws {
                started = true
                for w in startWaiters { w.resume() }
                startWaiters.removeAll()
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
                        releaseWaiters.append(continuation)
                    }
                } onCancel: {
                    Task { await self.cancelAll() }
                }
            }

            func waitUntilStarted() async {
                if started { return }
                await withCheckedContinuation { continuation in
                    startWaiters.append(continuation)
                }
            }

            func release() {
                released = true
                let waiters = releaseWaiters
                releaseWaiters.removeAll()
                for w in waiters { w.resume() }
            }

            private func cancelAll() {
                let waiters = releaseWaiters
                releaseWaiters.removeAll()
                for w in waiters { w.resume(throwing: CancellationError()) }
            }
        }

        struct GatedProvider: PageProvider, Sendable {
            let pageCount: Int
            let data: Data
            let gatedPage: Int
            let gate: Gate

            func pageData(at index: Int) async throws -> Data {
                if index == gatedPage {
                    try await gate.awaitRelease()
                }
                return data
            }

            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? {
                (200, 300)
            }
        }

        let png = try makePNG(width: 200, height: 300)
        let cache = PageThumbnailCache(config: ThumbnailDecodeConfig(maxPixelSize: 180, maxConcurrentDecodes: 4))

        let rawGate = Gate()
        let enGate = Gate()
        let rawProvider = GatedProvider(pageCount: 5, data: png, gatedPage: 1, gate: rawGate)
        let enProvider = GatedProvider(pageCount: 5, data: png, gatedPage: 1, gate: enGate)

        // Pre-populate cached page 0 for both editions.
        _ = try await cache.thumbnail(for: 0, editionKey: "raw", provider: rawProvider)
        _ = try await cache.thumbnail(for: 0, editionKey: "en", provider: enProvider)
        #expect(cache.cachedThumbnail(editionKey: "raw", pageIndex: 0) != nil)
        #expect(cache.cachedThumbnail(editionKey: "en", pageIndex: 0) != nil)

        // Start in-flight page 1 loads for both editions.
        let rawTask = Task {
            try await cache.thumbnail(for: 1, editionKey: "raw", provider: rawProvider)
        }
        let enTask = Task {
            try await cache.thumbnail(for: 1, editionKey: "en", provider: enProvider)
        }
        await rawGate.waitUntilStarted()
        await enGate.waitUntilStarted()

        // Evict and cancel only the outgoing "raw" edition.
        await cache.cancelAndEvict(editionKey: "raw")

        #expect(cache.cachedThumbnail(editionKey: "raw", pageIndex: 0) == nil)
        #expect(cache.cachedThumbnail(editionKey: "en", pageIndex: 0) != nil)

        do {
            _ = try await rawTask.value
            Issue.record("Expected outgoing edition load to be cancelled")
        } catch is CancellationError {
            // Expected.
        }

        // Release incoming "en" edition gate; it must complete cleanly and populate cache.
        await enGate.release()
        let enThumb = try await enTask.value
        #expect(enThumb.cgImage != nil)
        #expect(cache.cachedThumbnail(editionKey: "en", pageIndex: 1) != nil)
    }

    @Test @MainActor func testReaderControllerSeedsLandscapePagesFromPersistedAndOPDSMetadataAndEmitsDiscoveries() async throws {
        let portraitPNG = try makePNG(width: 20, height: 30)
        let landscapePNG = try makePNG(width: 60, height: 30)
        struct MixedProvider: PageProvider, Sendable {
            let pageCount: Int
            let portrait: Data
            let landscape: Data
            let landscapeIndices: Set<Int>
            func pageData(at index: Int) async throws -> Data {
                landscapeIndices.contains(index) ? landscape : portrait
            }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? {
                landscapeIndices.contains(index) ? (60, 30) : (20, 30)
            }
        }

        let baseURL = try #require(URL(string: "https://opds.example.com/p"))
        let opdsOrder = (0..<8).map { i in
            OPDSReadingOrderLink(
                url: baseURL.appendingPathComponent("\(i)"),
                width: i == 5 ? 1600 : 800,
                height: 1200
            )
        }
        let rawEdition = Edition(
            id: "v1:raw",
            key: "raw",
            label: "Raw",
            pageCount: 8,
            isDefault: true,
            volumeID: "v1",
            streamMetadata: OPDSStreamMetadata(readingOrder: opdsOrder)
        )
        let enEdition = Edition(
            id: "v1:en",
            key: "en",
            label: "English",
            pageCount: 8,
            isDefault: false,
            volumeID: "v1",
            streamMetadata: OPDSStreamMetadata(readingOrder: (0..<8).map { i in
                OPDSReadingOrderLink(
                    url: baseURL.appendingPathComponent("en-\(i)"),
                    width: i == 3 ? 1600 : 800,
                    height: 1200
                )
            })
        )
        let volume = Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "OPDS Vol", editions: [rawEdition, enEdition])

        let controller = MangaReaderViewController(
            volume: volume,
            editions: [rawEdition, enEdition],
            initialEditionKey: "raw",
            initialPage: 0,
            preferences: ReaderPreferences(readingDirection: .rtl, layoutMode: .doubleSpread),
            initialLandscapePagesByEdition: ["raw": [2]],
            providerFactory: { ed in
                MixedProvider(
                    pageCount: ed.pageCount,
                    portrait: portraitPNG,
                    landscape: landscapePNG,
                    landscapeIndices: ed.key == "raw" ? [2, 5] : [3]
                )
            }
        )

        // Immediately on init (before any page decode), persisted [2] and OPDS readingOrder [5] are merged.
        #expect(controller.currentSnapshot.landscapePages == [2, 5])
        #expect(controller.currentSnapshot.slots == [
            .single(0),
            .single(1),
            .single(2),
            .pair(leading: 3, trailing: 4),
            .single(5),
            .pair(leading: 6, trailing: 7),
        ])

        // Updating configuration with hydrated OPDS readingOrder merges new landscape index [6].
        var hydratedRaw = rawEdition
        hydratedRaw.streamMetadata = OPDSStreamMetadata(readingOrder: (0..<8).map { i in
            OPDSReadingOrderLink(
                url: baseURL.appendingPathComponent("h-\(i)"),
                width: (i == 5 || i == 6) ? 1600 : 800,
                height: 1200
            )
        })
        controller.updateConfiguration(
            editions: [hydratedRaw, enEdition],
            workDetail: nil,
            providerFactory: { ed in
                MixedProvider(
                    pageCount: ed.pageCount,
                    portrait: portraitPNG,
                    landscape: landscapePNG,
                    landscapeIndices: ed.key == "raw" ? [2, 5, 6] : [3]
                )
            },
            editionMapper: nil,
            onProgressChange: nil
        )
        #expect(controller.currentSnapshot.landscapePages == [2, 5, 6])

        // Switching to "en" seeds from enEdition.streamMetadata.readingOrder ([3]).
        controller.switchEdition(to: "en")
        for _ in 0..<50 {
            if controller.currentSnapshot.editionKey == "en" && !controller.currentSnapshot.isSwappingEdition {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.currentSnapshot.editionKey == "en")
        #expect(controller.currentSnapshot.landscapePages == [3])
        #expect(controller.currentSnapshot.slots == [
            .single(0),
            .pair(leading: 1, trailing: 2),
            .single(3),
            .pair(leading: 4, trailing: 5),
            .pair(leading: 6, trailing: 7),
        ])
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
