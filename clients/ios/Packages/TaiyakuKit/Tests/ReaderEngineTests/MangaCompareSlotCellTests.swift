import CoreModels
import Foundation
import TaiyakuAPI
import Testing
@testable import ReaderEngine
#if canImport(UIKit)
import UIKit
#endif

struct MangaCompareSlotCellTests {
    @Test func testBuildCompareSlotsMapsAlignedGapAndUnaligned() {
        #expect(
            SpreadLayoutCalculator.buildCompareSlots(
                activePageCount: 0,
                activeLabel: "English",
                companionLabel: "Raw",
                correspondence: { _ in .unaligned }
            ).isEmpty
        )

        let slots = SpreadLayoutCalculator.buildCompareSlots(
            activePageCount: 4,
            activeLabel: "English",
            companionLabel: "Raw"
        ) { activePage in
            switch activePage {
            case 0: return .aligned(pageIndex: 0)
            case 1: return .gap
            case 2: return .aligned(pageIndex: 5)
            default: return .unaligned
            }
        }

        #expect(slots == [
            .compare(activePage: 0, companion: .aligned(pageIndex: 0, label: "Raw")),
            .compare(activePage: 1, companion: .gap(label: "Raw")),
            .compare(activePage: 2, companion: .aligned(pageIndex: 5, label: "Raw")),
            .compare(activePage: 3, companion: .unaligned(companionLabel: "Raw", activeLabel: "English")),
        ])

        for (index, slot) in slots.enumerated() {
            #expect(slot.primaryPageIndex == index)
            #expect(slot.pageIndices == [index])
            #expect(slot.contains(page: index))
            #expect(slot.settledPage(from: index) == index)
            #expect(slot.settledPage(from: 99) == index)
            #expect(SpreadLayoutCalculator.slotIndex(forPage: index, in: slots) == index)
        }

        // Companion page index 5 must not match active-page lookup when active page is 2.
        #expect(!slots[2].contains(page: 5))
        #expect(SpreadLayoutCalculator.slotIndex(forPage: 5, in: slots) == nil)
    }

    @Test func testCompareStatusStateIsolatesSidesWithIdenticalPageIndices() {
        let slot = PageSlot.compare(activePage: 4, companion: .aligned(pageIndex: 4, label: "Raw"))

        for direction in [ReadingDirection.rtl, .ltr] {
            var state = PageSlotStatusState()
            let expectedActive: MangaPageSide = direction == .rtl ? .right : .left
            let expectedCompanion: MangaPageSide = direction == .rtl ? .left : .right

            #expect(state.activeSide(for: direction) == expectedActive)
            #expect(state.companionSide(for: direction) == expectedCompanion)

            state.configure(
                slot: slot,
                readingDirection: direction,
                hasLeadingImage: false,
                hasTrailingImage: false
            )
            #expect(state.pageIndex(for: expectedActive) == 4)
            #expect(state.pageIndex(for: expectedCompanion) == 4)
            #expect(state.isLoading(for: expectedActive))
            #expect(state.isLoading(for: expectedCompanion))
            #expect(state.placeholderMessage(for: expectedActive) == nil)
            #expect(state.placeholderMessage(for: expectedCompanion) == nil)

            // Marking active loaded must not clear companion loading.
            state.markLoaded(side: expectedActive)
            #expect(!state.isLoading(for: expectedActive))
            #expect(state.loadedSides == [expectedActive])
            #expect(state.isLoading(for: expectedCompanion))

            // Failing companion sets error ONLY on companion while active stays loaded.
            state.markError("Unable to load Raw page 5.", side: expectedCompanion)
            #expect(state.errorMessage(for: expectedCompanion) == "Unable to load Raw page 5.")
            #expect(state.errorMessage(for: expectedActive) == nil)
            #expect(!state.isLoading(for: expectedCompanion))
            #expect(state.loadedSides == [expectedActive])

            // Marking active loaded again does not clear companion error.
            state.markLoaded(side: expectedActive)
            #expect(state.errorMessage(for: expectedCompanion) == "Unable to load Raw page 5.")
            #expect(state.errorMessage(for: expectedActive) == nil)

            // Retrying companion via markLoading clears only companion error.
            state.markLoading(side: expectedCompanion)
            #expect(state.errorMessage(for: expectedCompanion) == nil)
            #expect(state.isLoading(for: expectedCompanion))
            #expect(state.loadedSides == [expectedActive])

            // Active load completes while companion is still loading -> companion stays loading.
            state.markLoaded(side: expectedActive)
            #expect(state.isLoading(for: expectedCompanion))

            // Loading a side that already loaded ignores subsequent markError.
            state.markError("Should be ignored", side: expectedActive)
            #expect(state.errorMessage(for: expectedActive) == nil)

            // Companion finishes loading -> both loaded, no errors.
            state.markLoaded(side: expectedCompanion)
            #expect(!state.showsAnyError)
            #expect(state.loadedSides == [.left, .right])
            #expect(state.loadingSides.isEmpty)

            // Order B: companion fails first, then active loads -> companion error remains.
            var orderB = PageSlotStatusState()
            orderB.configure(
                slot: slot,
                readingDirection: direction,
                hasLeadingImage: false,
                hasTrailingImage: false
            )
            orderB.markError("Companion failed first.", side: expectedCompanion)
            orderB.markLoaded(side: expectedActive)
            #expect(orderB.errorMessage(for: expectedCompanion) == "Companion failed first.")
            #expect(orderB.errorMessage(for: expectedActive) == nil)
            #expect(orderB.loadedSides == [expectedActive])
        }
    }

    @Test func testCompareStatusStateExposesGapAndUnalignedPlaceholdersWithoutSpinnerOrError() {
        let cases: [(CompareCompanionSlot, String)] = [
            (.gap(label: "Raw"), "Raw has no page here."),
            (.unaligned(companionLabel: "Raw", activeLabel: "English"), "Raw is not aligned with English."),
        ]

        for (companion, expectedMessage) in cases {
            for direction in [ReadingDirection.rtl, .ltr] {
                var state = PageSlotStatusState()
                let activeSide = state.activeSide(for: direction)
                let companionSide = state.companionSide(for: direction)

                state.configure(
                    slot: .compare(activePage: 2, companion: companion),
                    readingDirection: direction,
                    hasLeadingImage: false,
                    hasTrailingImage: true
                )

                #expect(state.placeholderMessage(for: companionSide) == expectedMessage)
                #expect(state.placeholderMessage(for: activeSide) == nil)
                #expect(!state.isLoading(for: companionSide))
                #expect(state.errorMessage(for: companionSide) == nil)
                #expect(!state.loadedSides.contains(companionSide))
                #expect(!state.showsAnyError)
                #expect(state.pageIndex(for: activeSide) == 2)
                #expect(state.pageIndex(for: companionSide) == nil)
                #expect(state.isLoading(for: activeSide))

                // Placeholder side ignores stray loading/error/loaded transitions.
                state.markLoading(side: companionSide)
                state.markError("Should not appear", side: companionSide)
                state.markLoaded(side: companionSide)
                #expect(!state.isLoading(for: companionSide))
                #expect(state.errorMessage(for: companionSide) == nil)
                #expect(!state.loadedSides.contains(companionSide))
                #expect(state.placeholderMessage(for: companionSide) == expectedMessage)

                // Active side remains fully interactive.
                state.markError("Active failed.", side: activeSide)
                #expect(state.errorMessage(for: activeSide) == "Active failed.")
                state.markLoading(side: activeSide)
                #expect(state.isLoading(for: activeSide))
                state.markLoaded(side: activeSide)
                #expect(state.loadedSides == [activeSide])
                #expect(!state.showsAnyError)

                state.reset()
                #expect(state.placeholderMessage(for: companionSide) == nil)
            }
        }
    }

    @Test func testFilmstripPresentationRendersCompareAsActiveSinglePageWithoutRegroupActions() {
        let compareSlot = PageSlot.compare(
            activePage: 6,
            companion: .aligned(pageIndex: 6, label: "Raw")
        )
        let slots = [
            PageSlot.compare(activePage: 5, companion: .gap(label: "Raw")),
            compareSlot,
        ]

        #expect(FilmstripPresentationBuilder.label(for: compareSlot) == "7")
        #expect(FilmstripPresentationBuilder.visualPagesLeftToRight(for: compareSlot, direction: .rtl) == [6])
        #expect(FilmstripPresentationBuilder.visualPagesLeftToRight(for: compareSlot, direction: .ltr) == [6])

        let comparePresentation = FilmstripPresentationBuilder.presentation(
            for: compareSlot,
            pageCount: 10,
            landscapePages: [6],
            regroupBreakpoints: [0, 6],
            direction: .rtl,
            mode: .compare
        )
        #expect(comparePresentation.label == "7")
        #expect(comparePresentation.visualPagesLeftToRight == [6])
        #expect(comparePresentation.isLandscapeSingle)
        #expect(!comparePresentation.hasBreakpoint)
        #expect(!comparePresentation.showsRegroupIndicator)
        #expect(comparePresentation.flowsRightToLeft)
        #expect(comparePresentation.contextActions.isEmpty)

        // Even if called with doubleSpread mode, a compare slot must not emit regroup actions.
        #expect(
            FilmstripPresentationBuilder.contextActions(
                for: compareSlot,
                pageCount: 10,
                landscapePages: [],
                regroupBreakpoints: [0, 6],
                mode: .doubleSpread
            ).isEmpty
        )
        #expect(
            FilmstripPresentationBuilder.currentSlotRegroupActions(
                currentPageIndex: 6,
                slots: slots,
                pageCount: 10,
                landscapePages: [],
                regroupBreakpoints: [0, 6]
            ).isEmpty
        )
    }

    #if canImport(UIKit)
    @MainActor
    private static func makeSolidImage(size: CGSize, color: UIColor) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    @MainActor
    @Test func testMangaPageCellCompareSeamLayoutAndSideKeyedCallbacks() {
        let activeImage = Self.makeSolidImage(size: CGSize(width: 200, height: 300), color: .red)
        let companionImage = Self.makeSolidImage(size: CGSize(width: 200, height: 300), color: .blue)
        let replacementCompanion = Self.makeSolidImage(size: CGSize(width: 200, height: 300), color: .green)
        let slot = PageSlot.compare(activePage: 4, companion: .aligned(pageIndex: 4, label: "Raw"))

        for direction in [ReadingDirection.rtl, .ltr] {
            let cell = MangaPageCell(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
            let expectedActive: MangaPageSide = direction == .rtl ? .right : .left
            let expectedCompanion: MangaPageSide = direction == .rtl ? .left : .right

            let token = cell.configure(
                slot: slot,
                readingDirection: direction,
                leadingImage: activeImage,
                trailingImage: companionImage
            )
            cell.layoutIfNeeded()

            // Spine seam geometry matches .pair: left image flush right to midX, right image flush left to midX.
            #expect(cell.image(forSide: expectedActive) === activeImage)
            #expect(cell.image(forSide: expectedCompanion) === companionImage)
            #expect(abs(cell.imageFrame(forSide: .left).maxX - 400) < 0.5)
            #expect(abs(cell.imageFrame(forSide: .right).minX - 400) < 0.5)

            // Prepare a fresh cell with only active image loaded so companion can fail and retry.
            let token2 = cell.configure(
                slot: slot,
                readingDirection: direction,
                leadingImage: activeImage,
                trailingImage: nil
            )
            #expect(token2 != token)
            #expect(!cell.isLoading(forSide: expectedActive))
            #expect(cell.isLoading(forSide: expectedCompanion))

            // Stale token is ignored.
            cell.showError("Stale error", forSide: expectedCompanion, token: token)
            cell.setLoading(forSide: expectedCompanion, token: token)
            cell.setImage(replacementCompanion, forSide: expectedCompanion, token: token)
            #expect(!cell.showsError(forSide: expectedCompanion))
            #expect(cell.image(forSide: expectedCompanion) == nil)

            var retriedSides: [MangaPageSide] = []
            var retriedPages: [Int] = []
            cell.onRetrySide = { retriedSides.append($0) }
            cell.onRetryPage = { retriedPages.append($0) }

            cell.showError("Raw failed.", forSide: expectedCompanion, token: token2)
            #expect(cell.errorMessage(forSide: expectedCompanion) == "Raw failed.")
            #expect(cell.errorMessage(forSide: expectedActive) == nil)
            #expect(cell.image(forSide: expectedActive) === activeImage)

            let retryButton = cell.retryButton(forSide: expectedCompanion)
            #expect(retryButton != nil)
            retryButton?.sendActions(for: .touchUpInside)
            #expect(retriedSides == [expectedCompanion])
            #expect(retriedPages.isEmpty)

            cell.setLoading(forSide: expectedCompanion, token: token2)
            #expect(cell.isLoading(forSide: expectedCompanion))
            #expect(cell.errorMessage(forSide: expectedCompanion) == nil)
            #expect(cell.image(forSide: expectedActive) === activeImage)

            cell.setImage(replacementCompanion, forSide: expectedCompanion, token: token2)
            #expect(!cell.isLoading(forSide: expectedCompanion))
            #expect(cell.image(forSide: expectedCompanion) === replacementCompanion)
            #expect(cell.image(forSide: expectedActive) === activeImage)
        }
    }

    @MainActor
    @Test func testMangaPageCellComparePlaceholderIsNonInteractiveAndClearsOnReuse() {
        let activeImage = Self.makeSolidImage(size: CGSize(width: 200, height: 300), color: .red)
        let strayCompanion = Self.makeSolidImage(size: CGSize(width: 200, height: 300), color: .blue)
        let cell = MangaPageCell(frame: CGRect(x: 0, y: 0, width: 800, height: 600))

        let gapToken = cell.configure(
            slot: .compare(activePage: 1, companion: .gap(label: "Raw")),
            readingDirection: .rtl,
            leadingImage: activeImage,
            trailingImage: strayCompanion
        )
        cell.layoutIfNeeded()

        #expect(cell.image(forSide: .right) === activeImage)
        #expect(cell.image(forSide: .left) == nil)
        #expect(!cell.isLoading(forSide: .left))
        #expect(!cell.showsError(forSide: .left))

        let gapLabel = cell.visiblePlaceholderLabel(forSide: .left)
        #expect(gapLabel?.text == "Raw has no page here.")
        #expect(gapLabel?.isUserInteractionEnabled == false)
        #expect(abs((gapLabel?.frame.midX ?? -1) - 200) < 1.0)
        #expect(abs((gapLabel?.frame.midY ?? -1) - 300) < 1.0)
        #expect(cell.visiblePlaceholderLabel(forSide: .right) == nil)

        // Stray side calls must not show spinner/error/image on placeholder side.
        cell.setImage(strayCompanion, forSide: .left, token: gapToken)
        cell.setLoading(forSide: .left, token: gapToken)
        cell.showError("Nope", forSide: .left, token: gapToken)
        #expect(cell.image(forSide: .left) == nil)
        #expect(!cell.isLoading(forSide: .left))
        #expect(!cell.showsError(forSide: .left))

        cell.configure(
            slot: .compare(activePage: 2, companion: .unaligned(companionLabel: "Raw", activeLabel: "English")),
            readingDirection: .ltr,
            leadingImage: activeImage,
            trailingImage: nil
        )
        cell.layoutIfNeeded()

        let unalignedLabel = cell.visiblePlaceholderLabel(forSide: .right)
        #expect(unalignedLabel?.text == "Raw is not aligned with English.")
        #expect(unalignedLabel?.isUserInteractionEnabled == false)
        #expect(abs((unalignedLabel?.frame.midX ?? -1) - 600) < 1.0)
        #expect(abs((unalignedLabel?.frame.midY ?? -1) - 300) < 1.0)

        var retrySideCalled = false
        cell.onRetrySide = { _ in retrySideCalled = true }
        cell.prepareForReuse()
        #expect(cell.visiblePlaceholderLabel(forSide: .left) == nil)
        #expect(cell.visiblePlaceholderLabel(forSide: .right) == nil)
        #expect(cell.onRetrySide == nil)
        #expect(!retrySideCalled)
    }

    @MainActor
    @Test func testMangaPageCellSingleAndPairInvokeBothOnRetrySideAndOnRetryPage() {
        let cell = MangaPageCell(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        var retriedSides: [MangaPageSide] = []
        var retriedPages: [Int] = []
        let token = cell.configure(
            slot: .pair(leading: 1, trailing: 2),
            readingDirection: .rtl,
            leadingImage: nil,
            trailingImage: nil
        )
        cell.onRetrySide = { retriedSides.append($0) }
        cell.onRetryPage = { retriedPages.append($0) }
        cell.showError("Failed page 3.", forPage: 2, expectedToken: token)

        cell.retryButton(forPage: 2)?.sendActions(for: .touchUpInside)
        #expect(retriedSides == [.left])
        #expect(retriedPages == [2])
    }

    @MainActor
    @Test func testMangaPageCellSingleRejectsRightSideImage() {
        let cell = MangaPageCell(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let image = Self.makeSolidImage(size: CGSize(width: 200, height: 300), color: .red)
        let token = cell.configure(
            slot: .single(0),
            readingDirection: .rtl,
            leadingImage: nil,
            trailingImage: nil
        )

        cell.setImage(image, forSide: .right, token: token)
        cell.setLoading(forSide: .right, token: token)
        cell.showError("Should ignore right", forSide: .right, token: token)
        #expect(cell.image(forSide: .right) == nil)
        #expect(!cell.isLoading(forSide: .right))
        #expect(!cell.showsError(forSide: .right))
    }
    #endif

    @Test func testCompareStatusStateRestrictsLegacyPageLookupAndSingleGuardsRightSide() {
        for direction in [ReadingDirection.rtl, .ltr] {
            var compareState = PageSlotStatusState()
            let activeSide = compareState.activeSide(for: direction)
            let companionSide = compareState.companionSide(for: direction)
            compareState.configure(
                slot: .compare(activePage: 2, companion: .aligned(pageIndex: 5, label: "Raw")),
                readingDirection: direction,
                hasLeadingImage: false,
                hasTrailingImage: false
            )

            #expect(compareState.side(forPage: 2) == activeSide)
            #expect(compareState.side(forPage: 5) == nil)
            #expect(compareState.markFailed("Should not hit companion", pageIndex: 5) == nil)
            #expect(compareState.markLoaded(pageIndex: 5) == nil)
            #expect(compareState.beginRetry(pageIndex: 5) == nil)
            #expect(compareState.isLoading(for: companionSide))
            #expect(!compareState.loadedSides.contains(companionSide))
            #expect(compareState.errorMessage(for: companionSide) == nil)
        }

        var singleState = PageSlotStatusState()
        singleState.configure(
            slot: .single(0),
            readingDirection: .rtl,
            hasLeadingImage: false,
            hasTrailingImage: false
        )
        singleState.markLoading(side: .right)
        singleState.markLoaded(side: .right)
        singleState.markError("Ignored", side: .right)
        #expect(!singleState.isLoading(for: .right))
        #expect(!singleState.loadedSides.contains(.right))
        #expect(singleState.errorMessage(for: .right) == nil)
        #expect(singleState.isLoading(for: .left))
    }
}
