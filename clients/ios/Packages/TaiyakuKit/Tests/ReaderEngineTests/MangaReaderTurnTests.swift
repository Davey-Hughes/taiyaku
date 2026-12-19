#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
@testable import ReaderEngine

/// Which movements of the pages count as the reader's, and which gesture a saved page goes back to. An offer to
/// go to another device's place is answered by a turn that began after it appeared, and by nothing else.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MangaReaderTurnTests {
    private nonisolated static let phone = CGSize(width: 393, height: 852)
    private nonisolated static let phoneSideways = CGSize(width: 852, height: 393)
    private nonisolated static let portrait = CGSize(width: 80, height: 120)
    private nonisolated static let landscape = CGSize(width: 160, height: 110)
    private nonisolated static let strip = CGSize(width: 80, height: 400)
    private nonisolated static let longStrip = CGSize(width: 80, height: 1200)

    /// Outlasts the rest that sets one gesture apart from the next.
    private func rest() async throws {
        try await Task.sleep(for: .milliseconds(600))
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Puts a finger on the strip.
    private func beginDrag(in reader: Reader) {
        reader.controller.scrollViewWillBeginDragging(reader.collectionView)
    }

    /// Taps the edge that leads on, through the cell a finger would land on.
    private func tapForward(in reader: Reader) throws {
        let cell = try #require(reader.collectionView.visibleCells.first as? MangaPageCell)
        let snapshot = reader.controller.currentSnapshot
        let leadsLeft = snapshot.readingDirection == .rtl && snapshot.layoutMode != .vertical
        cell.onSingleTapPoint?(leadsLeft ? 0.05 : 0.95, .zero)
        reader.collectionView.layoutIfNeeded()
    }

    // MARK: - Movements that are not the reader's

    /// VoiceOver scrolls without a drag, often just as the pages of its last scroll come in.
    @Test func loadingMovesTheStripWithoutAGestureAndHidesNone() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            heldPages: Set(0..<25)
        )
        try await reader.waitForHeights(of: 25...25)
        try await rest()
        let offset = reader.offset
        reader.release(Set(0..<25))
        try await reader.waitForHeights(of: 22...24)
        #expect(abs(reader.offset - offset) > 100)
        #expect(!reader.controller.hasBeenScrolled)

        reader.scroll(by: 10)
        #expect(reader.controller.hasBeenScrolled)
        #expect(reader.saved.isEmpty)
    }

    /// A taller screen reaches past the end of the pages, which are still laid out for the old one.
    @Test(arguments: [PageLayoutMode.vertical, .single, .doubleSpread])
    func turningTheDeviceIsNotAGesture(mode: PageLayoutMode) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 30),
            initialPage: 29,
            cachedPages: 20...29,
            layoutMode: mode
        )
        try await rest()
        for size in [Self.phoneSideways, Self.phone, Self.phoneSideways] {
            reader.resize(to: size)
            try await rest()
        }
        #expect(!reader.controller.hasBeenScrolled)
        #expect(reader.page == 29)
        #expect(reader.saved.isEmpty)
    }

    /// Turning the device ends the animation of a step, before the pages are laid out for the new screen.
    @Test(arguments: [PageLayoutMode.vertical, .single])
    func anAnimationCutShortByTurningTheDeviceSavesNothing(mode: PageLayoutMode) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 30),
            initialPage: 10,
            cachedPages: 7...13,
            layoutMode: mode
        )
        reader.controller.stepForward(animated: true)
        #expect(reader.savedPages == [11])

        reader.collectionView.bounds.size = Self.phoneSideways
        reader.controller.scrollViewDidEndScrollingAnimation(reader.collectionView)
        reader.controller.scrollViewDidScroll(reader.collectionView)
        #expect(reader.page == 11)
        #expect(reader.savedPages == [11])
        #expect(!reader.controller.hasBeenScrolled)
    }

    /// The end of the old edition is past the end of the new one.
    @Test(arguments: [PageLayoutMode.vertical, .single])
    func changingEditionIsNotAGesture(mode: PageLayoutMode) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 40),
            otherEditionPages: Array(repeating: Self.portrait, count: 10),
            initialPage: 30,
            cachedPages: 27...33,
            layoutMode: mode,
            editionMapper: { _, _, _ in 3 }
        )
        try await rest()
        reader.controller.switchEdition(to: "en")
        try await reader.wait { $0.edition == "en" }
        try await rest()
        #expect(!reader.controller.hasBeenScrolled)
        #expect(reader.savedPages == [3])
    }

    /// The animation can start late, and a page that loads on the way starts it again.
    @Test func theAnimationOfAJumpIsNotAGestureOfItsOwn() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 60),
            initialPage: 25,
            cachedPages: 22...33
        )
        try await reader.waitForHeights(of: 22...33)
        try await rest()
        reader.controller.jumpToPage(30, animated: true)
        try await rest()
        reader.playAnimation(toTopOf: 30)
        #expect(reader.page == 30)
        #expect(!reader.controller.hasBeenScrolled)
    }

    // MARK: - The gesture a saved page goes back to

    @Test(arguments: [PageLayoutMode.vertical, .single, .doubleSpread])
    func everyWayToTurnAPageSavesItOnceWithTheTimeOfItsGesture(mode: PageLayoutMode) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 30),
            initialPage: 10,
            cachedPages: 5...25,
            layoutMode: mode
        )
        reader.controller.instantPageTurns = true
        let collectionView = reader.collectionView

        /// Each gesture lasts long enough to tell its beginning from its end.
        func check(
            _ gesture: String,
            at location: SourceLocation = #_sourceLocation,
            begin: () throws -> Void,
            end: () -> Void = {}
        ) async throws {
            try await rest()
            let saves = reader.saved.count
            let before = now
            try begin()
            let began = now
            try await Task.sleep(for: .milliseconds(50))
            end()
            #expect(reader.saved.count == saves + 1, "\(gesture)", sourceLocation: location)
            let time = try #require(reader.savedBegan.last)
            #expect(time >= before && time <= began, "\(gesture)", sourceLocation: location)
        }

        try await check("tap", begin: { try tapForward(in: reader) })
        try await check("key", begin: { _ = reader.controller.perform(NSSelectorFromString("handleNextPageKey")) })
        try await check("swipe", begin: { beginDrag(in: reader) }, end: {
            let size = collectionView.bounds.size
            switch mode {
            case .vertical: reader.scroll(by: size.width * 1.5 + 4)
            case .single, .doubleSpread, .compare: collectionView.contentOffset.x += size.width
            }
            reader.controller.scrollViewDidEndDecelerating(collectionView)
        })
        try await check("filmstrip", begin: { reader.controller.beginTurn() }, end: { reader.controller.jumpToPage(20) })
    }

    @Test func aStepThatOvertakesAnotherSavesItsPageWithItsOwnTime() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 60),
            initialPage: 25,
            cachedPages: 22...30
        )
        try await reader.waitForHeights(of: 22...30)
        reader.controller.beginTurn(at: 5)
        reader.controller.stepForward(animated: true)
        reader.playAnimation(toTopOf: 26, progress: 0.5)
        reader.controller.beginTurn(at: 6)
        reader.controller.stepForward(animated: true)
        reader.playAnimation(toTopOf: 27)
        #expect(reader.savedPages == [26, 27])
        #expect(reader.savedBegan == [5, 6])
    }

    @Test func tapsInsideATallPageAreGesturesAndTheLastOneTurnsIt() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            cachedPages: 22...28
        )
        try await reader.waitForHeights(of: 22...28)
        reader.controller.instantPageTurns = true
        try tapForward(in: reader)
        #expect(reader.top(of: 25) < -700)
        #expect(reader.controller.hasBeenScrolled)
        #expect(reader.saved.isEmpty)

        var lastTap = now
        for _ in 0..<10 where reader.saved.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
            lastTap = now
            try tapForward(in: reader)
        }
        #expect(reader.savedPages == [26])
        #expect(try #require(reader.savedBegan.first) >= lastTap)
    }

    /// The reader scrolled over two empty pages, and the first of them grew to fill the screen.
    private func readerWhosePageLoadingChanged(
        size: CGSize = longStrip,
        scrolledBy distance: CGFloat = 200
    ) async throws -> Reader {
        var pages = Array(repeating: Self.longStrip, count: 60)
        pages[26] = size
        let reader = try await Reader(pages: pages, initialPage: 25, heldPages: Set(26..<60))
        try await reader.waitForHeights(of: 22...25)
        beginDrag(in: reader)
        try reader.scrollDown(untilTopOf: 26, isAt: -distance)
        reader.release([26])
        try await reader.waitForHeights(of: 26...26)
        #expect(reader.page == 26)
        #expect(reader.savedPages == [26, 27])
        return reader
    }

    /// Nobody turned to that page with the touch that saves it.
    @Test func aPageThatLoadingPutOnScreenIsSavedWithTheGestureThatLedThere() async throws {
        let reader = try await readerWhosePageLoadingChanged()
        let loaded = now
        beginDrag(in: reader)
        reader.scroll(by: 1)
        #expect(reader.savedPages == [26, 27, 26])
        #expect(reader.savedBegan.allSatisfy { $0 < loaded })

        try reader.scrollDown(untilTopOf: 27, isAt: 300)
        #expect(reader.savedPages == [26, 27, 26, 27])
        #expect(try #require(reader.savedBegan.last) >= loaded)
    }

    @Test func aStepInsideAPageThatLoadingPutOnScreenSavesItWithTheGestureThatLedThere() async throws {
        let reader = try await readerWhosePageLoadingChanged()
        let loaded = now
        reader.controller.beginTurn()
        reader.step(.forward)
        #expect(reader.savedPages == [26, 27, 26])
        #expect(reader.savedBegan.allSatisfy { $0 < loaded })
    }

    /// Page 27 was the last one saved. Going back there is a turn only to someone who has heard of 26.
    @Test func aJumpFromAPageThatLoadingPutOnScreenSavesThatPageFirst() async throws {
        let reader = try await readerWhosePageLoadingChanged()
        let loaded = now
        reader.controller.beginTurn()
        reader.controller.jumpToPage(27)
        #expect(reader.savedPages == [26, 27, 26, 27])
        #expect(reader.savedBegan.dropLast().allSatisfy { $0 < loaded })
        #expect(try #require(reader.savedBegan.last) >= loaded)
    }

    /// The reader is there already, so the pick is no more of a turn than a touch is.
    @Test func aJumpToThePageThatLoadingPutOnScreenSavesItOnceWithTheGestureThatLedThere() async throws {
        let reader = try await readerWhosePageLoadingChanged()
        let loaded = now
        for _ in 0..<2 {
            reader.controller.beginTurn()
            reader.controller.jumpToPage(26)
        }
        #expect(reader.savedPages == [26, 27, 26])
        #expect(reader.savedBegan.allSatisfy { $0 < loaded })
    }

    /// The page ends at the bottom of the screen, so the step has nothing of it left to go through.
    @Test func aStepFromAPageThatLoadingPutOnScreenSavesThatPageFirst() async throws {
        let size = CGSize(width: 80, height: 240)
        let height = Self.phone.width * size.height / size.width
        let reader = try await readerWhosePageLoadingChanged(size: size, scrolledBy: height - Self.phone.height)
        let loaded = now
        reader.controller.beginTurn()
        reader.step(.forward)
        #expect(reader.savedPages == [26, 27, 26, 27])
        #expect(reader.savedBegan.dropLast().allSatisfy { $0 < loaded })
        #expect(try #require(reader.savedBegan.last) >= loaded)
    }

    /// One movement can take the page off the screen again, as a scroll by VoiceOver does.
    @Test func aScrollPastAPageThatLoadingPutOnScreenSavesEachPageOnce() async throws {
        let reader = try await readerWhosePageLoadingChanged()
        let loaded = now
        beginDrag(in: reader)
        reader.scroll(by: reader.top(of: 27) - 100)
        #expect(reader.savedPages == [26, 27, 26, 27])
        #expect(reader.savedBegan.dropLast().allSatisfy { $0 < loaded })
        #expect(try #require(reader.savedBegan.last) >= loaded)

        reader.scroll(by: 1)
        #expect(reader.savedPages == [26, 27, 26, 27])
    }

    /// The same reader, who has since chosen another mode and direction without touching the page.
    private func readerWhosePageLoadingChanged(
        nowIn mode: PageLayoutMode,
        _ direction: ReadingDirection
    ) async throws -> Reader {
        let reader = try await readerWhosePageLoadingChanged()
        reader.controller.setLayoutMode(mode)
        reader.controller.setReadingDirection(direction)
        try await reader.wait { $0.display(of: 26) == .image }
        #expect(reader.page == 26)
        #expect(reader.savedPages == [26, 27])
        return reader
    }

    @Test(arguments: [PageLayoutMode.single, .doubleSpread], [ReadingDirection.ltr, .rtl])
    func aStepInAnotherModeSavesThePageThatLoadingPutOnScreenFirst(
        mode: PageLayoutMode,
        direction: ReadingDirection
    ) async throws {
        let reader = try await readerWhosePageLoadingChanged(nowIn: mode, direction)
        let loaded = now
        reader.controller.beginTurn()
        reader.step(.forward)
        #expect(reader.savedPages == [26, 27, 26, 27])
        #expect(reader.savedBegan.dropLast().allSatisfy { $0 < loaded })
        #expect(try #require(reader.savedBegan.last) >= loaded)
    }

    @Test(arguments: [PageLayoutMode.single, .doubleSpread], [ReadingDirection.ltr, .rtl])
    func aSwipeInAnotherModeSavesThePageThatLoadingPutOnScreenFirst(
        mode: PageLayoutMode,
        direction: ReadingDirection
    ) async throws {
        let reader = try await readerWhosePageLoadingChanged(nowIn: mode, direction)
        let loaded = now
        beginDrag(in: reader)
        let width = reader.collectionView.bounds.width
        reader.collectionView.contentOffset.x += direction == .rtl ? -width : width
        reader.controller.scrollViewDidEndDecelerating(reader.collectionView)
        #expect(reader.savedPages == [26, 27, 26, 27])
        #expect(reader.savedBegan.dropLast().allSatisfy { $0 < loaded })
        #expect(try #require(reader.savedBegan.last) >= loaded)
    }

    /// The page is still to be saved afterwards, by the first touch.
    @Test func aChangeOfModeOrDirectionSavesNothing() async throws {
        let reader = try await readerWhosePageLoadingChanged()
        for mode in [PageLayoutMode.single, .doubleSpread, .vertical] {
            reader.controller.setLayoutMode(mode)
            for direction in [ReadingDirection.rtl, .ltr] {
                reader.controller.setReadingDirection(direction)
                try await reader.wait { $0.display(of: 26) == .image }
                #expect(reader.page == 26)
                #expect(reader.savedPages == [26, 27])
            }
        }
        beginDrag(in: reader)
        reader.scroll(by: 1)
        #expect(reader.savedPages == [26, 27, 26])
    }

    /// A turn taken there has nothing left to save of the page before.
    @Test func goingToTheServersPositionLeavesNothingToSave() async throws {
        let reader = try await readerWhosePageLoadingChanged()
        reader.controller.applyReconciledPosition(editionKey: "raw", pageIndex: 10)
        beginDrag(in: reader)
        reader.scroll(by: 1)
        #expect(reader.page == 10)
        #expect(reader.savedPages == [26, 27])
    }

    /// Both of the last pages are on screen, and the finger is back on them when the second loads.
    @Test func aFinishThatLoadingSettlesIsSavedWithTheStepThatReachedIt() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 8) + [Self.landscape, Self.landscape],
            initialPage: 7,
            heldPages: [9]
        )
        try await reader.waitForHeights(of: 4...8)
        reader.controller.beginTurn(at: 5)
        reader.step(.forward)
        #expect(reader.savedPages == [8])

        beginDrag(in: reader)
        reader.release([9])
        try await reader.waitForHeights(of: 9...9)
        #expect(reader.savedPages == [8, 9])
        #expect(reader.saved.map(\.isCompleted) == [false, true])
        #expect(reader.savedBegan == [5, 5])
    }

    @Test func aTurnMadeWhileAnEditionLoadsKeepsItsTimeWhenTheEditionChanges() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 40),
            otherEditionPages: Array(repeating: Self.portrait, count: 41),
            initialPage: 10,
            heldOtherPages: Set(0..<41),
            cachedPages: 7...14,
            editionMapper: { _, page, _ in page + 1 }
        )
        try await reader.waitForHeights(of: 7...14)
        reader.controller.switchEdition(to: "en")
        reader.controller.beginTurn(at: 5)
        reader.step(.forward)
        reader.controller.beginTurn(at: 6)
        reader.step(.forward)
        reader.otherProvider.release(Set(0..<41))
        try await reader.wait { $0.edition == "en" }
        #expect(reader.savedPages == [11, 12, 13])
        #expect(reader.savedBegan == [5, 6, 6])
    }

    // MARK: - The second page of a pair

    /// Every way to be on the second page of a pair without having turned to the pair, which is its first page.
    enum WayToASecondPage: CaseIterable {
        case changeOfMode, changeOfEdition, opening, landscapePageFoundLate, turnOfTheDevice, pick, serversPlace
    }

    private func readerOnTheSecondPageOfAPair(
        by way: WayToASecondPage,
        _ direction: ReadingDirection = .ltr
    ) async throws -> Reader {
        var pages = Array(repeating: Self.portrait, count: 60)
        if way == .landscapePageFoundLate {
            pages[23] = Self.landscape
        }
        let reader = try await Reader(
            pages: pages,
            otherEditionPages: Array(repeating: Self.portrait, count: 61),
            initialPage: [.opening, .turnOfTheDevice, .serversPlace].contains(way) ? 26 : 25,
            heldPages: way == .landscapePageFoundLate ? [23] : [],
            layoutMode: way == .changeOfMode ? .vertical : .doubleSpread,
            readingDirection: direction,
            editionMapper: { _, page, _ in page + 1 }
        )
        switch way {
        case .changeOfMode:
            try await reader.waitForHeights(of: 24...26)
            reader.controller.beginTurn()
            try reader.step(.forward) { $0.page == 26 }
            reader.controller.setLayoutMode(.doubleSpread)
        case .changeOfEdition:
            reader.controller.switchEdition(to: "en")
            try await reader.wait { $0.edition == "en" }
        case .opening:
            break
        case .landscapePageFoundLate:
            reader.release([23])
            try await reader.wait { $0.controller.currentSnapshot.landscapePages == [23] }
        case .turnOfTheDevice:
            reader.resize(to: Self.phoneSideways)
        case .pick:
            reader.controller.beginTurn()
            reader.controller.jumpToPage(26)
        case .serversPlace:
            reader.controller.applyReconciledPosition(editionKey: "raw", pageIndex: 26)
        }
        try await reader.wait { $0.display(of: $0.page) == .image }
        let page = way == .landscapePageFoundLate ? 25 : 26
        #expect(reader.page == page)
        #expect(reader.controller.currentSnapshot.slots.contains(.pair(leading: page - 1, trailing: page)))
        return reader
    }

    /// Nudges the pages sideways and lets go, so that they fall back where they were.
    private func touchWithoutTurning(_ reader: Reader) {
        beginDrag(in: reader)
        reader.collectionView.contentOffset.x += 40
        reader.controller.scrollViewDidEndDragging(reader.collectionView, willDecelerate: true)
        reader.collectionView.contentOffset.x -= 40
        reader.controller.scrollViewDidEndDecelerating(reader.collectionView)
    }

    private func swipe(_ step: MangaNavigationStep, in reader: Reader) {
        let isRightward = (step == .forward) == (reader.controller.currentSnapshot.readingDirection == .ltr)
        beginDrag(in: reader)
        reader.collectionView.contentOffset.x += reader.collectionView.bounds.width * (isRightward ? 1 : -1)
        reader.controller.scrollViewDidEndDragging(reader.collectionView, willDecelerate: true)
        reader.controller.scrollViewDidEndDecelerating(reader.collectionView)
    }

    @Test(arguments: WayToASecondPage.allCases, [ReadingDirection.ltr, .rtl])
    func aTouchOnTheSecondPageOfAPairSavesNothing(way: WayToASecondPage, direction: ReadingDirection) async throws {
        let reader = try await readerOnTheSecondPageOfAPair(by: way, direction)
        let page = reader.page
        let saved = reader.savedPages
        touchWithoutTurning(reader)
        #expect(reader.savedPages == saved)
        #expect(reader.page == page)
    }

    @Test func aTouchOnTheSecondPageOfAPairThatLoadingPutOnScreenSavesThatPageAlone() async throws {
        let reader = try await readerWhosePageLoadingChanged(nowIn: .doubleSpread, .ltr)
        let loaded = now
        touchWithoutTurning(reader)
        #expect(reader.page == 26)
        #expect(reader.savedPages == [26, 27, 26])
        #expect(reader.savedBegan.allSatisfy { $0 < loaded })
    }

    @Test(arguments: [PageLayoutMode.vertical, .single, .doubleSpread], [25, 26])
    func aPickOfThePlaceTheReaderIsInSavesNothing(mode: PageLayoutMode, page: Int) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: page,
            cachedPages: 22...29,
            layoutMode: mode
        )
        let slots = reader.controller.currentSnapshot.slots
        let card = try #require(slots.first { $0.contains(page: page) })
        #expect(card == (mode == .doubleSpread ? .pair(leading: 25, trailing: 26) : .single(page)))
        if mode == .vertical {
            try await reader.waitForHeights(of: 22...29)
            beginDrag(in: reader)
            reader.scroll(by: 300)
        }
        for pick in [{ reader.controller.jumpToSlot(card) }, { reader.controller.jumpToPage(page) }] {
            reader.controller.beginTurn()
            pick()
            #expect(reader.page == page)
            #expect(reader.saved.isEmpty)
        }
        if mode == .vertical {
            #expect(abs(reader.top(of: page)) < 1)
        }
    }

    /// The slider names pages one by one, and the card of another pair stands for its first page.
    @Test func aPickOfAnotherPageOrPairIsATurn() async throws {
        let reader = try await readerOnTheSecondPageOfAPair(by: .opening)
        let picks = [
            { reader.controller.jumpToPage(25) },
            { reader.controller.jumpToPage(26) },
            { reader.controller.jumpToSlot(.pair(leading: 27, trailing: 28)) },
            { reader.controller.jumpToSlot(.pair(leading: 25, trailing: 26)) },
        ]
        for (time, pick) in zip(1..., picks) {
            reader.controller.beginTurn(at: TimeInterval(time))
            pick()
        }
        #expect(reader.savedPages == [25, 26, 27, 25])
        #expect(reader.savedBegan == [1, 2, 3, 4])
    }

    @Test(
        arguments: [(step: MangaNavigationStep.forward, reaches: 27), (step: .backward, reaches: 23)],
        [ReadingDirection.ltr, .rtl]
    )
    func aTurnFromTheSecondPageOfAPairSavesThePageItReachesOnce(
        turn: (step: MangaNavigationStep, reaches: Int),
        direction: ReadingDirection
    ) async throws {
        let stepped = try await readerOnTheSecondPageOfAPair(by: .changeOfMode, direction)
        stepped.controller.beginTurn()
        stepped.step(turn.step)
        stepped.controller.scrollViewDidEndScrollingAnimation(stepped.collectionView)
        touchWithoutTurning(stepped)
        #expect(stepped.page == turn.reaches)
        #expect(stepped.savedPages == [26, turn.reaches])

        let swiped = try await readerOnTheSecondPageOfAPair(by: .changeOfMode, direction)
        swipe(turn.step, in: swiped)
        touchWithoutTurning(swiped)
        #expect(swiped.page == turn.reaches)
        #expect(swiped.savedPages == [26, turn.reaches])
    }

    /// The last pair shows the last page whichever of the two is the reader's.
    @Test(arguments: [21, 20], [1, 2])
    func theLastPairFinishesTheVolumeFromEitherPage(pageCount: Int, pagesFromTheEnd: Int) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: pageCount),
            initialPage: pageCount - 5,
            layoutMode: .doubleSpread
        )
        // An even number of pages ends on a pair only when the cover is in one too.
        reader.controller.setRegroupBreakpoints(pageCount.isMultiple(of: 2) ? [0] : [])
        let page = pageCount - pagesFromTheEnd
        #expect(reader.controller.currentSnapshot.slots.last == .pair(leading: pageCount - 2, trailing: pageCount - 1))
        reader.controller.beginTurn()
        reader.controller.jumpToPage(page)
        touchWithoutTurning(reader)
        #expect(reader.savedPages == [page])
        #expect(reader.saved.map(\.isCompleted) == [true])
    }

    /// In the strip only the last page finishes the volume, and a change of mode is no turn to it.
    @Test(arguments: [21, 20], [1, 2])
    func theLastPairKeepsTheFinishOfTheStrip(pageCount: Int, pagesFromTheEnd: Int) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: pageCount),
            initialPage: pageCount - 5
        )
        reader.controller.setRegroupBreakpoints(pageCount.isMultiple(of: 2) ? [0] : [])
        try await reader.waitForHeights(of: (pageCount - 5)...(pageCount - 3))
        let page = pageCount - pagesFromTheEnd
        reader.controller.beginTurn()
        reader.controller.jumpToPage(page)
        try await reader.waitForHeights(of: (pageCount - 2)...(pageCount - 1))
        reader.controller.setLayoutMode(.doubleSpread)
        touchWithoutTurning(reader)
        #expect(reader.page == page)
        #expect(reader.savedPages == [page])
        #expect(reader.saved.map(\.isCompleted) == [pagesFromTheEnd == 1])
    }

    /// A step reached the last page, which had not loaded, so the volume was saved as unfinished.
    private func readerWhoseEndTheStripLeftOpen(pageCount: Int) async throws -> Reader {
        let last = pageCount - 1
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: pageCount),
            initialPage: last - 1,
            heldPages: [last]
        )
        try await reader.waitForHeights(of: (last - 3)...(last - 1))
        reader.controller.beginTurn(at: 5)
        try reader.step(.forward) { $0.page == last }
        #expect(reader.savedPages == [last])
        #expect(reader.saved.map(\.isCompleted) == [false])
        return reader
    }

    /// Both other modes show the last page whole, whichever way it is read. It is the second page of a pair when
    /// the number of pages is odd, and alone when it is even. The finish is the step's, so it cannot wait for
    /// another movement: the next can be a tap that leads on, or none.
    @Test(
        arguments: [[PageLayoutMode.single], [.doubleSpread], [.single, .doubleSpread], [.doubleSpread, .single]],
        [(pageCount: 21, direction: ReadingDirection.ltr), (21, .rtl), (20, .ltr)]
    )
    func aChangeOfModeFinishesAVolumeWhoseEndTheStripLeftOpen(
        modes: [PageLayoutMode],
        volume: (pageCount: Int, direction: ReadingDirection)
    ) async throws {
        let reader = try await readerWhoseEndTheStripLeftOpen(pageCount: volume.pageCount)
        let last = volume.pageCount - 1
        reader.controller.setReadingDirection(volume.direction)
        // A later gesture that turns no page. The finish still goes back to the step.
        beginDrag(in: reader)
        for mode in modes {
            reader.controller.setLayoutMode(mode)
            #expect(reader.savedPages == [last, last])
        }
        touchWithoutTurning(reader)
        try tapForward(in: reader)
        #expect(reader.boundaries == [.next])
        #expect(reader.savedPages == [last, last])
        #expect(reader.saved.map(\.isCompleted) == [false, true])
        #expect(reader.savedBegan == [5, 5])
    }

    /// The step stopped on the last page but one. Beside it in a pair, the last page is on screen as well, but
    /// that finishes the volume only if the strip may have ended there.
    @Test(
        arguments: [PageLayoutMode.single, .doubleSpread],
        [false, true]
    )
    func aChangeToPairsFinishesAVolumeWhoseEndTheStripLeftOpenBeforeTheLastPage(
        mode: PageLayoutMode,
        hasLastLoaded: Bool
    ) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 21),
            initialPage: 18,
            heldPages: hasLastLoaded ? [] : [20]
        )
        try await reader.waitForHeights(of: 16...(hasLastLoaded ? 20 : 19))
        reader.controller.beginTurn(at: 5)
        try reader.step(.forward) { $0.page == 19 }
        #expect(reader.savedPages == [19])
        #expect(reader.saved.map(\.isCompleted) == [false])

        reader.controller.setLayoutMode(mode)
        touchWithoutTurning(reader)
        let isFinished = mode == .doubleSpread && !hasLastLoaded
        #expect(reader.page == 19)
        #expect(reader.savedPages == (isFinished ? [19, 19] : [19]))
        #expect(reader.saved.map(\.isCompleted) == (isFinished ? [false, true] : [false]))
        #expect(reader.savedBegan.allSatisfy { $0 == 5 })
    }

    /// The pick goes nowhere, and the end of the page is still to come.
    @Test func aPickOfTheLastPageLeavesItsFinishToBeSaved() async throws {
        let reader = try await readerWhoseEndTheStripLeftOpen(pageCount: 21)
        reader.controller.beginTurn()
        reader.controller.jumpToSlot(.single(20))
        #expect(reader.savedPages == [20])

        reader.release([20])
        try await reader.waitForHeights(of: 20...20)
        #expect(reader.savedPages == [20, 20])
        #expect(reader.saved.map(\.isCompleted) == [false, true])
        #expect(reader.savedBegan == [5, 5])
    }

    @Test(arguments: [PageLayoutMode.vertical, .single, .doubleSpread], [20, 21])
    func aTouchOrAPickFinishesNoVolumeThatWasOpenedOnItsLastPage(mode: PageLayoutMode, pageCount: Int) async throws {
        let last = pageCount - 1
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: pageCount),
            initialPage: last,
            heldPages: [last],
            layoutMode: mode
        )
        reader.controller.beginTurn()
        reader.controller.jumpToPage(last)
        reader.controller.setLayoutMode(mode == .single ? .doubleSpread : .single)
        touchWithoutTurning(reader)
        reader.controller.beginTurn()
        reader.controller.jumpToPage(last)
        #expect(reader.page == last)
        #expect(reader.saved.isEmpty)
    }

    // MARK: - The bottom of the strip

    /// The reader is on 19 of 0 to 20. The strip ends before that page gets to the top, with 20 in view below it.
    private func readerPutAtTheBottom(byChangeOfMode: Bool = false) async throws -> Reader {
        let reader = try await Reader(pages: Array(repeating: Self.landscape, count: 21), initialPage: 19)
        try await reader.waitForHeights(of: 17...20)
        if byChangeOfMode {
            reader.controller.setLayoutMode(.single)
            reader.controller.setLayoutMode(.vertical)
            try await reader.waitForHeights(of: 17...20)
        }
        #expect(reader.page == 19)
        #expect(reader.top(of: 19) > 100)
        #expect(reader.maxOffset - reader.offset < 1)
        return reader
    }

    /// Nobody went to the last page by touching the strip, or by a short pull at its end.
    @Test func aTouchWhereTheReaderWasPutAtTheBottomSavesNothing() async throws {
        let reader = try await readerPutAtTheBottom()
        for distance in [-1, 1, -20, 40] as [CGFloat] {
            beginDrag(in: reader)
            reader.scroll(by: distance)
            reader.scroll(by: -distance)
            reader.controller.scrollViewDidEndDragging(reader.collectionView, willDecelerate: false)
            #expect(reader.page == 19, "\(distance)")
            #expect(reader.saved.isEmpty, "\(distance)")
        }

        reader.controller.beginTurn(at: 5)
        reader.step(.forward)
        #expect(reader.savedPages == [20])
        #expect(reader.saved.map(\.isCompleted) == [true])
        #expect(reader.savedBegan == [5])
    }

    /// Pulled on by more than 44 points, the strip leads to the next volume, so the reader has read to the end.
    @Test(arguments: [false, true])
    func pullingOnFromTheBottomFinishesTheVolume(byChangeOfMode: Bool) async throws {
        let reader = try await readerPutAtTheBottom(byChangeOfMode: byChangeOfMode)
        let before = now
        beginDrag(in: reader)
        let began = now
        try await Task.sleep(for: .milliseconds(50))
        reader.scroll(by: 40)
        #expect(reader.page == 19)
        #expect(reader.saved.isEmpty)

        reader.scroll(by: 5)
        #expect(reader.page == 20)
        reader.scroll(by: 35)
        reader.scroll(by: -80)
        reader.controller.scrollViewDidEndDragging(reader.collectionView, willDecelerate: false)
        #expect(reader.page == 20)
        #expect(reader.savedPages == [20])
        #expect(reader.saved.map(\.isCompleted) == [true])
        let time = try #require(reader.savedBegan.first)
        #expect(time >= before && time <= began)
    }

    /// The shorter way leaves the reader on 19, the longer one takes them to a page before it.
    @Test(arguments: [30, 600] as [CGFloat])
    func comingBackToTheBottomFinishesTheVolume(from distance: CGFloat) async throws {
        let reader = try await readerPutAtTheBottom()
        beginDrag(in: reader)
        reader.scroll(by: -distance)
        #expect(reader.page == (distance == 30 ? 19 : 17))
        reader.scroll(by: distance)
        #expect(reader.page == 20)
        #expect(reader.savedPages.filter { $0 == 20 }.count == 1)
        #expect(reader.saved.last?.isCompleted == true)
    }

    // MARK: - What is on screen

    private func showing(in reader: Reader) -> [Int] {
        (0..<reader.provider.pageCount).filter { reader.controller.isShowing(editionKey: "raw", pageIndex: $0) }
    }

    /// Three whole pages and the top of a fourth.
    @Test func everyPageOfTheStripInViewIsShowing() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.landscape, count: 20),
            initialPage: 5,
            cachedPages: 0...19
        )
        try await reader.waitForHeights(of: 0...19)
        #expect(showing(in: reader) == [5, 6, 7])
        #expect(!reader.controller.isShowing(editionKey: "en", pageIndex: 5))

        // A step counts from where it goes, whatever is on screen while it is on its way.
        reader.controller.stepForward(animated: true)
        #expect(reader.page == 6)
        #expect(showing(in: reader) == [6, 7, 8])
    }

    /// An empty page is laid out at an assumed height. In a tall, narrow window the short pages past it are then
    /// on screen too, and thousands of points away once it has loaded.
    @Test(
        arguments: [CGSize(width: 375, height: 1366), CGSize(width: 320, height: 1024), phone],
        [(page: 5, next: 6), (page: 19, next: 18)]
    )
    func pagesPastOneThatHasNotLoadedAreNotShowing(screen: CGSize, at place: (page: Int, next: Int)) async throws {
        var pages = Array(repeating: Self.landscape, count: 20)
        pages[place.next] = Self.longStrip
        let reader = try await Reader(
            pages: pages,
            initialPage: place.page,
            heldPages: [place.next],
            viewport: screen
        )
        try await reader.waitForHeights(of: place.page...place.page)
        #expect(showing(in: reader) == [place.page, place.next].sorted())

        reader.release([place.next])
        try await reader.waitForHeights(of: place.next...place.next)
        #expect(showing(in: reader) == [place.page, place.next].sorted())
    }

    @Test func pagesPastTheReadersOwnAreNotShowingBeforeItHasLoaded() async throws {
        var pages = Array(repeating: Self.landscape, count: 20)
        pages[5] = Self.longStrip
        let reader = try await Reader(pages: pages, initialPage: 5, heldPages: [5])
        try await reader.waitForHeights(of: 6...6)
        #expect(showing(in: reader) == [5])
    }

    @Test(arguments: [PageLayoutMode.single, .doubleSpread])
    func thePagesOfASpreadAreShowingBeforeTheyHaveLoaded(mode: PageLayoutMode) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 5,
            heldPages: Set(0..<20),
            layoutMode: mode
        )
        let spread = try #require(reader.controller.currentSnapshot.slots.first { $0.pageIndices.contains(5) })
        #expect(spread.pageIndices.count == (mode == .single ? 1 : 2))
        #expect(showing(in: reader) == spread.pageIndices)
    }

    @Test func thePagesAroundATallOneAreNotShowing() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            cachedPages: 22...28
        )
        try await reader.waitForHeights(of: 22...28)
        try reader.scrollDown(untilTopOf: 26, isAt: 600)
        #expect(reader.page == 25)
        #expect(showing(in: reader) == [25])
    }

    // MARK: - One-page comics

    @Test(arguments: [PageLayoutMode.single, .doubleSpread, .vertical])
    func onePageComicRecordsCompletionOnForwardBoundaryAfterDisplay(mode: PageLayoutMode) async throws {
        let reader = try await Reader(
            pages: [Self.portrait],
            initialPage: 0,
            layoutMode: mode
        )
        try await reader.wait("page 0 displayed") { $0.display(of: 0) == .image }
        #expect(reader.saved.isEmpty)

        // Backward boundary does not mark completion.
        reader.controller.beginTurn(at: 4)
        reader.step(.backward)
        #expect(reader.saved.isEmpty)

        // Forward boundary records completion once with the turn's began uptime.
        reader.controller.beginTurn(at: 7)
        reader.step(.forward)
        #expect(reader.saved.count == 1)
        let saved = try #require(reader.saved.first)
        #expect(saved.pageIndex == 0)
        #expect(saved.totalPages == 1)
        #expect(saved.isCompleted == true)
        #expect(reader.savedBegan == [7])

        // Dismissing afterwards does not emit a duplicate progress event.
        reader.controller.recordSinglePageCompletionIfNeeded()
        #expect(reader.saved.count == 1)
    }

    @Test(arguments: [PageLayoutMode.single, .doubleSpread, .vertical])
    func onePageComicRecordsCompletionOnDismissAfterDisplay(mode: PageLayoutMode) async throws {
        let reader = try await Reader(
            pages: [Self.portrait],
            initialPage: 0,
            layoutMode: mode
        )
        try await reader.wait("page 0 displayed") { $0.display(of: 0) == .image }
        #expect(reader.saved.isEmpty)

        let before = now
        reader.controller.recordSinglePageCompletionIfNeeded()
        #expect(reader.saved.count == 1)
        let saved = try #require(reader.saved.first)
        #expect(saved.pageIndex == 0)
        #expect(saved.totalPages == 1)
        #expect(saved.isCompleted == true)
        let began = try #require(reader.savedBegan.first)
        #expect(began >= before)
    }

    @Test func onePageComicRecordsNoCompletionBeforePageDisplays() async throws {
        let reader = try await Reader(
            pages: [Self.portrait],
            initialPage: 0,
            heldPages: [0],
            layoutMode: .single
        )
        #expect(reader.display(of: 0) == .spinner)

        reader.controller.beginTurn(at: 5)
        reader.step(.forward)
        reader.controller.recordSinglePageCompletionIfNeeded()
        #expect(reader.saved.isEmpty)
    }
}
#endif
