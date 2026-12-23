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

@Suite("DirectionReaderTests")
struct DirectionReaderTests {
    private func makeSidecarDetail() -> (TaiyakuWorkDetail, [Edition]) {
        let jp = TaiyakuSidecarEdition(
            label: "Japanese",
            members: [TaiyakuMember(path: "jp.cbz", sha256: "aaa", pages: 10)],
            spreads: [3]
        )
        let en = TaiyakuSidecarEdition(
            label: "English",
            members: [TaiyakuMember(path: "en.cbz", sha256: "bbb", pages: 11)],
            spreads: []
        )
        let alignment = TaiyakuAlignment(
            from: "jp",
            to: "en",
            runs: [
                TaiyakuRunEntry(a: "0-2", b: "0-2"),
                TaiyakuRunEntry(a: "3R", b: "3"),
                TaiyakuRunEntry(a: "3L", b: "4"),
                TaiyakuRunEntry(a: "4-9", b: "5-10"),
            ]
        )
        let detail = TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Spread Manga", reading: .rtl),
            editions: ["jp": jp, "en": en],
            hub: "jp",
            alignments: [alignment]
        )
        let editions = [
            Edition(id: "v1:jp", key: "jp", label: "Japanese", pageCount: 10, isDefault: true, volumeID: "v1"),
            Edition(id: "v1:en", key: "en", label: "English", pageCount: 11, isDefault: false, volumeID: "v1"),
        ]
        return (detail, editions)
    }

    @Test func directionLivePage() throws {
        let (detail, editions) = makeSidecarDetail()
        let slots = SpreadLayoutCalculator.buildSlots(
            pageCount: 10,
            landscapePages: [],
            mode: .doubleSpread,
            regroupBreakpoints: []
        )
        // Page 3 is the leading page of spread slot 2: .pair(leading: 3, trailing: 4).
        let currentPage = 3
        let slotIndex = try #require(SpreadLayoutCalculator.slotIndex(forPage: currentPage, in: slots))
        #expect(slots[slotIndex] == .pair(leading: 3, trailing: 4))

        // Baseline RTL state (inherited RTL, no override).
        var state = MangaReaderDirectionState(
            choice: DirectionChoice(override: nil, inherited: .rtl)
        )
        #expect(state.automaticTitle == "Automatic (RTL)")
        #expect(state.effectiveDirection == .rtl)

        let mapper = ReaderEditionMapping.makeMapper(detail: detail, editions: editions)
        let baselineMappedPage = mapper("jp", currentPage, "en")
        let baselineProgress = try #require(
            detail.progressPayload(editionKey: "jp", pageIndex: currentPage, isCompleted: false)
        )
        // Sidecar work.reading is .rtl so spread page 3 anchors on the right half ("right").
        #expect(baselineProgress.at?.half == "right")

        let rtlDisplayIndex = SpreadLayoutCalculator.displayIndex(
            forSlot: slotIndex,
            slotCount: slots.count,
            direction: state.effectiveDirection,
            mode: .doubleSpread
        )
        let rtlFilmstrip = FilmstripPresentationBuilder.presentation(
            for: slots[slotIndex],
            pageCount: 10,
            landscapePages: [],
            regroupBreakpoints: [],
            direction: state.effectiveDirection,
            mode: .doubleSpread
        )
        #expect(rtlFilmstrip.flowsRightToLeft == true)
        #expect(rtlFilmstrip.visualPagesLeftToRight == [4, 3])
        #expect(MangaKeyboardNavigationPolicy.step(for: .leftArrow, readingDirection: state.effectiveDirection, layoutMode: .doubleSpread) == .forward)
        #expect(MangaKeyboardNavigationPolicy.step(for: .rightArrow, readingDirection: state.effectiveDirection, layoutMode: .doubleSpread) == .backward)

        // Pin LTR live on the spread.
        let pinResult = state.select(.ltr)
        #expect(pinResult.didChangeOverride == true)
        #expect(pinResult.choice == DirectionChoice(override: .ltr, inherited: .rtl))
        #expect(state.automaticTitle == "Automatic (RTL)")

        // Same page and slot preserved, display index + filmstrip + keyboard nav all mirrored.
        #expect(SpreadLayoutCalculator.slotIndex(forPage: currentPage, in: slots) == slotIndex)
        let ltrDisplayIndex = SpreadLayoutCalculator.displayIndex(
            forSlot: slotIndex,
            slotCount: slots.count,
            direction: state.effectiveDirection,
            mode: .doubleSpread
        )
        #expect(ltrDisplayIndex == slotIndex)
        #expect(ltrDisplayIndex != rtlDisplayIndex)

        let ltrFilmstrip = FilmstripPresentationBuilder.presentation(
            for: slots[slotIndex],
            pageCount: 10,
            landscapePages: [],
            regroupBreakpoints: [],
            direction: state.effectiveDirection,
            mode: .doubleSpread
        )
        #expect(ltrFilmstrip.flowsRightToLeft == false)
        #expect(ltrFilmstrip.visualPagesLeftToRight == [3, 4])
        #expect(MangaKeyboardNavigationPolicy.step(for: .leftArrow, readingDirection: state.effectiveDirection, layoutMode: .doubleSpread) == .backward)
        #expect(MangaKeyboardNavigationPolicy.step(for: .rightArrow, readingDirection: state.effectiveDirection, layoutMode: .doubleSpread) == .forward)

        // Edition mapping and server progress slot stay anchored to work.reading, NOT effective direction.
        #expect(mapper("jp", currentPage, "en") == baselineMappedPage)
        let ltrProgress = try #require(
            detail.progressPayload(editionKey: "jp", pageIndex: currentPage, isCompleted: false)
        )
        #expect(ltrProgress == baselineProgress)
        #expect(ltrProgress.at?.half == "right")

        // Reset to Automatic: restores snapshotted inherited RTL and mirrors back.
        let resetResult = state.select(nil)
        #expect(resetResult.didChangeOverride == true)
        #expect(resetResult.choice == DirectionChoice(override: nil, inherited: .rtl))
        #expect(state.effectiveDirection == .rtl)

        let restoredDisplayIndex = SpreadLayoutCalculator.displayIndex(
            forSlot: slotIndex,
            slotCount: slots.count,
            direction: state.effectiveDirection,
            mode: .doubleSpread
        )
        #expect(restoredDisplayIndex == rtlDisplayIndex)
        let restoredFilmstrip = FilmstripPresentationBuilder.presentation(
            for: slots[slotIndex],
            pageCount: 10,
            landscapePages: [],
            regroupBreakpoints: [],
            direction: state.effectiveDirection,
            mode: .doubleSpread
        )
        #expect(restoredFilmstrip.flowsRightToLeft == true)
        #expect(restoredFilmstrip.visualPagesLeftToRight == [4, 3])
        #expect(mapper("jp", currentPage, "en") == baselineMappedPage)
        #expect(detail.progressPayload(editionKey: "jp", pageIndex: currentPage, isCompleted: false) == baselineProgress)

        // Pinning the same direction as inherited still records an explicit override.
        let explicitSame = state.select(.rtl)
        #expect(explicitSame.didChangeOverride == true)
        #expect(explicitSame.choice == DirectionChoice(override: .rtl, inherited: .rtl))

        // Layout and instant-turn preference updates never copy the live direction override.
        let basePrefs = ReaderPreferences(readingDirection: .rtl, layoutMode: .single, instantPageTurns: false)
        let updated = MangaReaderPreferencesIsolation.applying(
            to: basePrefs,
            layoutMode: .doubleSpread,
            instantPageTurns: true
        )
        #expect(updated.readingDirection == .rtl)
        #expect(updated.layoutMode == .doubleSpread)
        #expect(updated.instantPageTurns == true)
    }

    #if canImport(UIKit)
    private func makeStubPNG(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ), let cgImage = ctx.makeImage() else {
            throw NSError(domain: "DirectionReaderTests", code: 1)
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw NSError(domain: "DirectionReaderTests", code: 2)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "DirectionReaderTests", code: 3)
        }
        return data as Data
    }

    @Test @MainActor func directionLivePageUIKitController() throws {
        let png = try makeStubPNG(width: 20, height: 30)
        struct StubProvider: PageProvider, Sendable {
            let pageCount: Int
            let data: Data
            func pageData(at index: Int) async throws -> Data { data }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { (20, 30) }
        }

        let (detail, editions) = makeSidecarDetail()
        let volume = Volume(
            id: "v1",
            sourceID: "s1",
            seriesID: "ser1",
            title: "Spread Manga",
            editions: editions
        )
        let prefs = ReaderPreferences(readingDirection: .rtl, layoutMode: .doubleSpread)
        // Open on page 1 (paired spread .pair(leading: 1, trailing: 2); page 3 is landscape .single(3)).
        let controller = MangaReaderViewController(
            volume: volume,
            editions: editions,
            initialEditionKey: "jp",
            initialPage: 1,
            preferences: prefs,
            workDetail: detail,
            providerFactory: { ed in
                StubProvider(pageCount: ed.pageCount, data: png)
            }
        )

        var emittedProgress: [ReadingProgress] = []
        controller.onProgressChange = { progress, _ in
            emittedProgress.append(progress)
        }

        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        controller.view.layoutIfNeeded()

        let initialSlots = controller.currentSnapshot.slots
        let pairSlotIndex = try #require(SpreadLayoutCalculator.slotIndex(forPage: 1, in: initialSlots))
        #expect(initialSlots[pairSlotIndex] == .pair(leading: 1, trailing: 2))
        let rtlDisplayIndex = SpreadLayoutCalculator.displayIndex(
            forSlot: pairSlotIndex,
            slotCount: initialSlots.count,
            direction: .rtl,
            mode: .doubleSpread
        )
        let ltrDisplayIndex = SpreadLayoutCalculator.displayIndex(
            forSlot: pairSlotIndex,
            slotCount: initialSlots.count,
            direction: .ltr,
            mode: .doubleSpread
        )
        #expect(rtlDisplayIndex != ltrDisplayIndex)

        let collectionView = try #require(
            controller.view.subviews.compactMap { $0 as? UICollectionView }.first
        )

        #expect(controller.currentSnapshot.currentPageIndex == 1)
        #expect(controller.currentSnapshot.readingDirection == .rtl)
        #expect(collectionView.contentOffset.x == CGFloat(rtlDisplayIndex) * 800)

        controller.setReadingDirection(.ltr)
        #expect(controller.currentSnapshot.currentPageIndex == 1)
        #expect(controller.currentSnapshot.readingDirection == .ltr)
        #expect(collectionView.contentOffset.x == CGFloat(ltrDisplayIndex) * 800)
        #expect(emittedProgress.isEmpty)

        controller.setReadingDirection(.rtl)
        #expect(controller.currentSnapshot.currentPageIndex == 1)
        #expect(controller.currentSnapshot.readingDirection == .rtl)
        #expect(collectionView.contentOffset.x == CGFloat(rtlDisplayIndex) * 800)
        #expect(emittedProgress.isEmpty)
    }

    @Test @MainActor func directionDirectMangaReaderViewPreservesCallerInitialPreferences() throws {
        let (_, editions) = makeSidecarDetail()
        let volume = Volume(
            id: "v1",
            sourceID: "s1",
            seriesID: "ser1",
            title: "Spread Manga",
            editions: editions
        )
        let callerPrefs = ReaderPreferences(
            readingDirection: .rtl,
            layoutMode: .single,
            instantPageTurns: false
        )
        var emittedPreferences: [ReaderPreferences] = []

        let view = MangaReaderView(
            volume: volume,
            editions: editions,
            initialEditionKey: "jp",
            initialPreferences: callerPrefs,
            directionChoice: DirectionChoice(override: .ltr, inherited: .rtl),
            providerFactory: { _ in nil },
            onPreferencesChange: { updated in
                emittedPreferences.append(updated)
            },
            pageMeasurer: nil
        )

        #expect(view.sessionSeededPreferences.readingDirection == .ltr)
        #expect(view.callerInitialPreferences.readingDirection == .rtl)

        view.notifyPreferencesChange(layoutMode: .doubleSpread, instantPageTurns: false)
        view.notifyPreferencesChange(layoutMode: .doubleSpread, instantPageTurns: true)

        try #require(emittedPreferences.count == 2)
        #expect(emittedPreferences[0].readingDirection == .rtl)
        #expect(emittedPreferences[0].layoutMode == .doubleSpread)
        #expect(emittedPreferences[0].instantPageTurns == false)
        #expect(emittedPreferences[1].readingDirection == .rtl)
        #expect(emittedPreferences[1].layoutMode == .doubleSpread)
        #expect(emittedPreferences[1].instantPageTurns == true)
    }
    #endif
}
