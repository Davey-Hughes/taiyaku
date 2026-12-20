#if canImport(UIKit)
import ArchiveReader
import CoreModels
import Foundation
import Testing
import UIKit
@testable import ReaderEngine

/// Drives the real reader controller in a window, since the defects these guard against come from
/// the order in which UIKit lays out, scrolls and reports.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MangaVerticalModeTests {
    private nonisolated static let phone = CGSize(width: 393, height: 852)
    private nonisolated static let strip = CGSize(width: 80, height: 400)
    private nonisolated static let portrait = CGSize(width: 80, height: 120)
    private nonisolated static let landscape = CGSize(width: 160, height: 110)

    // MARK: - Holding the page while heights are learned

    @Test(arguments: [strip, portrait, landscape])
    func resumedPageStaysPutWhileItsNeighboursLoad(pageSize: CGSize) async throws {
        let reader = try await Reader(pages: Array(repeating: pageSize, count: 60), initialPage: 25)
        try await reader.waitForHeights(of: 22...25)

        #expect(reader.page == 25)
        #expect(abs(reader.top(of: 25)) < 1)

        for _ in 0..<10 {
            reader.scroll(by: 1)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reader.page == 25)
        #expect(reader.savedPages == [])
        #expect(abs(reader.top(of: 25) + 10) < 1)
    }

    @Test func pageLoadingAboveTheReaderDoesNotMoveTheStrip() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            heldPages: Set(0..<25)
        )
        try await reader.waitForHeights(of: 25...25)
        for _ in 0..<20 {
            reader.scroll(by: -10)
        }
        #expect(abs(reader.top(of: 25) - 200) < 1)

        reader.release(Set(0..<25))
        try await reader.waitForHeights(of: 22...24)

        #expect(abs(reader.top(of: 25) - 200) < 1)
        #expect(reader.page == 25)
        #expect(reader.savedPages == [])
    }

    /// On a tall screen both pages 26 and 27 start in view at guessed heights before page 25 grows and pushes
    /// them off screen. Holding them back must not stall pages 22 to 24 behind the reader.
    @Test func slowPagesAheadDoNotStarvePagesBehindOnATallScreen() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.longStrip, count: 60),
            initialPage: 25,
            heldPages: Set(26..<60),
            viewport: CGSize(width: 375, height: 1366)
        )
        try await reader.waitForHeights(of: 22...25)
        #expect(reader.page == 25)
    }

    // MARK: - Pages that load under the reader

    private nonisolated static let longStrip = CGSize(width: 80, height: 1200)

    /// Until a page loads there is nothing of it to read, so the reader is still at its beginning. At 200
    /// the middle of the screen has gone on to the next page, which is empty too.
    @Test(arguments: [60.0, 200], [strip, longStrip])
    func pageLoadingUnderTheReaderKeepsItsTop(depth: CGFloat, pageSize: CGSize) async throws {
        let reader = try await Reader(
            pages: Array(repeating: pageSize, count: 60),
            initialPage: 25,
            heldPages: Set(26...60)
        )
        try await reader.waitForHeights(of: 22...25)
        try reader.scrollDown(untilTopOf: 26, isAt: -depth)
        let saved = depth < 100 ? [26] : [26, 27]
        #expect(reader.savedPages == saved)

        reader.release([26])
        try await reader.waitForHeights(of: 26...26)

        #expect(abs(reader.top(of: 26) + depth) < 1)
        #expect(reader.page == 26)
        #expect(reader.savedPages == saved)

        reader.scroll(by: 1)
        #expect(reader.page == 26)
        #expect(reader.savedPages == (depth < 100 ? [26] : [26, 27, 26]))
        reader.scroll(by: 1)
        #expect(reader.savedPages == (depth < 100 ? [26] : [26, 27, 26]))
    }

    /// The reader is reading page 27 with the end of the empty page 26 still at the top of the screen.
    @Test(arguments: [strip, longStrip, landscape])
    func aPageBeingReadStaysWhateverLoadsAboveIt(pageSize: CGSize) async throws {
        var pages = Array(repeating: Self.portrait, count: 60)
        pages[26] = pageSize
        let reader = try await Reader(pages: pages, initialPage: 25, heldPages: [26])
        try await reader.waitForHeights(of: 27...28)
        try reader.scrollDown(untilTopOf: 26, isAt: -200)
        #expect(reader.page == 27)
        let top = reader.top(of: 27)

        reader.release([26])
        try await reader.waitForHeights(of: 26...26)

        #expect(abs(reader.top(of: 27) - top) < 1)
        reader.scroll(by: 1)
        #expect(reader.page == 27)
        #expect(reader.savedPages == [26, 27])
    }

    @Test func aStepSavesThePageThatLoadingPutOnScreen() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.longStrip, count: 60),
            initialPage: 25,
            heldPages: Set(26..<60)
        )
        try await reader.waitForHeights(of: 22...25)
        try reader.scrollDown(untilTopOf: 26, isAt: -200)
        reader.release([26])
        try await reader.waitForHeights(of: 26...26)
        #expect(reader.savedPages == [26, 27])

        reader.step(.forward)
        #expect(reader.page == 26)
        #expect(reader.top(of: 26) < -900)
        #expect(reader.savedPages == [26, 27, 26])
    }

    @Test func aChangeOfModeStillLeavesThePageToBeSaved() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.longStrip, count: 60),
            initialPage: 25,
            heldPages: Set(26..<60)
        )
        try await reader.waitForHeights(of: 22...25)
        try reader.scrollDown(untilTopOf: 26, isAt: -200)
        reader.release([26])
        try await reader.waitForHeights(of: 26...26)

        reader.controller.setLayoutMode(.single)
        reader.controller.setLayoutMode(.vertical)
        #expect(reader.page == 26)
        #expect(reader.savedPages == [26, 27])
        reader.scroll(by: 1)
        #expect(reader.savedPages == [26, 27, 26])
    }

    /// The reader scrolled to what looked like the end, on two empty pages.
    @Test func aPageLoadingAboveTheLastLeavesWhatIsSavedAlone() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 8) + [Self.longStrip, Self.longStrip],
            initialPage: 7,
            heldPages: [8, 9]
        )
        try await reader.waitForHeights(of: 4...7)
        reader.scroll(to: reader.maxOffset)
        #expect(reader.savedPages == [9])
        #expect(reader.saved.map(\.isCompleted) == [true])
        let top = reader.top(of: 8)

        reader.release([8])
        try await reader.waitForHeights(of: 8...8)
        #expect(abs(reader.top(of: 8) - top) < 1)
        #expect(reader.savedPages == [9])

        reader.scroll(by: 1)
        #expect(reader.savedPages == [9, 8])
        #expect(reader.saved.map(\.isCompleted) == [true, false])
    }

    @Test func pageLoadingUnderTheReaderKeepsItsTopOnAShortScreen() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            heldPages: Set(26...60),
            viewport: Self.phoneSideways
        )
        try await reader.waitForHeights(of: 22...25)
        try reader.scrollDown(untilTopOf: 26, isAt: -300)
        reader.release(Set(26...60))
        try await reader.waitForHeights(of: 26...26)

        #expect(abs(reader.top(of: 26) + 300) < 1)
        #expect(reader.page == 26)
        #expect(reader.savedPages == [26])
    }

    @Test func aDragBeforeAnythingHasLoadedStaysNearTheBeginning() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.longStrip, count: 20),
            initialPage: 0,
            heldPages: Set(0..<20)
        )
        for _ in 0..<41 {
            reader.scroll(by: 4)
        }
        #expect(reader.page == 1)

        reader.release([0])
        try await reader.waitForHeights(of: 0...0)
        #expect(reader.offset == 164)
        #expect(reader.page == 0)
        #expect(reader.savedPages == [1])

        reader.release(Set(1..<20))
        try await reader.waitForHeights(of: 1...3)
        #expect(reader.offset == 164)
        reader.scroll(by: 4)
        #expect(reader.savedPages == [1, 0])
    }

    /// At 500 the page's top is above the screen, at 600 all of it is on screen. On the short screen it
    /// is all there is, with both its edges out of sight.
    @Test(arguments: zip([500.0, 600, 600], [phone, phone, phoneSideways]))
    func pageReachedFromBelowKeepsItsBottom(distance: CGFloat, viewport: CGSize) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            heldPages: Set(0..<25),
            viewport: viewport
        )
        try await reader.waitForHeights(of: 25...25)
        for _ in 0..<10 {
            reader.scroll(by: -distance / 10)
        }
        // A finger is never quite still, and a moment's movement down is no change of direction.
        reader.scroll(by: 4)
        #expect(reader.page == 24)
        let bottom = reader.bottom(of: 24)

        reader.release(Set(0..<25))
        try await reader.waitForHeights(of: 22...24)

        #expect(abs(reader.bottom(of: 24) - bottom) < 1)
        #expect(reader.page == 24)
        #expect(reader.savedPages == [24])
    }

    /// The reader goes past the empty page and comes back to it.
    @Test func pageComeBackToFromBelowKeepsItsBottom() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 23,
            heldPages: [24],
            cachedPages: 20...23
        )
        try await reader.waitForHeights(of: 25...26)
        try reader.scrollDown(untilTopOf: 25, isAt: -10)
        for _ in 0..<10 {
            reader.scroll(by: -50)
        }
        #expect(reader.page == 24)
        let bottom = reader.bottom(of: 24)

        reader.release([24])
        try await reader.waitForHeights(of: 24...24)

        #expect(abs(reader.bottom(of: 24) - bottom) < 1)
        #expect(reader.page == 24)
    }

    /// The reader scrolls up from page 25 onto the empty page 24, with the end of page 23 to read above it.
    @Test(arguments: [strip, longStrip, portrait, landscape])
    func aPageInViewStaysWhenTheEmptyOneBelowItLoads(pageSize: CGSize) async throws {
        let reader = try await Reader(
            pages: Array(repeating: pageSize, count: 60),
            initialPage: 25,
            heldPages: [24],
            cachedPages: 20...23
        )
        try await reader.waitForHeights(of: 25...25)
        for _ in 0..<60 where reader.bottom(of: 23) < 300 {
            reader.scroll(by: -20)
        }
        #expect(reader.page == 24)
        #expect(reader.display(of: 23) == .image)
        let bottom = reader.bottom(of: 23)

        reader.release([24])
        try await reader.waitForHeights(of: 24...24)

        #expect(abs(reader.bottom(of: 23) - bottom) < 1)
        #expect(reader.page == 24)
        #expect(reader.savedPages == [24])
    }

    @Test func turningTheDeviceOnAPageReachedFromBelowLandsAtItsEnd() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            heldPages: Set(0..<25)
        )
        try await reader.waitForHeights(of: 25...25)
        for _ in 0..<10 {
            reader.scroll(by: -60)
        }
        #expect(reader.page == 24)
        reader.resize(to: Self.phoneSideways)
        reader.release(Set(0..<25))
        try await reader.waitForHeights(of: 24...24)

        #expect(reader.page == 24)
        #expect(abs(reader.bottom(of: 24) - Self.phoneSideways.height) < 1)
    }

    @Test(arguments: [100.0, 300])
    func pageThatTurnsOutShortStaysOnScreen(depth: CGFloat) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.landscape, count: 60),
            initialPage: 25,
            heldPages: [26]
        )
        try await reader.waitForHeights(of: 22...25)
        try await reader.waitForHeights(of: 27...28)
        try reader.scrollDown(untilTopOf: 26, isAt: -depth)
        let page = reader.page
        let saved = reader.savedPages

        reader.release([26])
        try await reader.waitForHeights(of: 26...26)
        #expect(abs(reader.top(of: 26)) < 1)

        reader.scroll(by: 1)
        #expect(reader.page == page)
        #expect(reader.savedPages == saved)
    }

    // MARK: - Switching edition

    @Test func switchingEditionNearTheEndKeepsTheMappedPage() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 200),
            otherEditionPages: Array(repeating: Self.portrait, count: 200),
            initialPage: 195,
            cachedPages: 193...199
        )
        try await reader.waitForHeights(of: 193...198)
        reader.controller.jumpToPage(196, animated: false)

        reader.controller.switchEdition(to: "en")
        try await reader.wait { $0.controller.currentSnapshot.editionKey == "en" }

        #expect(reader.page == 196)
        #expect(reader.savedPages == [196, 196])
        #expect(reader.saved.allSatisfy { !$0.isCompleted })
    }

    // MARK: - Reaching the end

    @Test func scrollingToTheBottomCompletesAVolumeWithAShortLastPage() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 7) + [Self.landscape],
            initialPage: 5
        )
        try await reader.waitForHeights(of: 2...7)

        reader.scroll(to: reader.maxOffset - 100)
        #expect(reader.page == 6)
        #expect(reader.saved.last?.isCompleted == false)

        reader.scroll(to: reader.maxOffset)
        #expect(reader.page == 7)
        #expect(reader.saved.last?.isCompleted == true)
    }

    @Test func scrollingDownNeverGoesBackAPage() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.landscape, count: 20),
            initialPage: 5,
            cachedPages: 0...19
        )
        for _ in 0..<800 {
            reader.scroll(by: 1)
        }
        #expect(reader.page > 5)
        #expect(zip(reader.savedPages, reader.savedPages.dropFirst()).allSatisfy { $0 < $1 })
    }

    @Test func turningTheDeviceNearTheEndDoesNotCompleteTheVolume() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 29) + [Self.landscape],
            initialPage: 27,
            viewport: CGSize(width: 852, height: 393)
        )
        try await reader.waitForHeights(of: 24...29)
        // Short of the end held sideways, but past it once the screen is as tall as it was wide.
        reader.scroll(to: reader.maxOffset - 420)
        #expect(reader.page == 28)
        let savedBefore = reader.savedPages

        reader.resize(to: Self.phone)
        try await Task.sleep(for: .milliseconds(100))

        #expect(reader.page == 28)
        #expect(reader.savedPages == savedBefore)
    }

    // MARK: - Turning the device

    private nonisolated static let phoneSideways = CGSize(width: 852, height: 393)
    private nonisolated static let pad = CGSize(width: 1032, height: 1376)
    private nonisolated static let padSideways = CGSize(width: 1376, height: 1032)

    /// Every page of a tablet is at risk of keeping its old layout, and on a phone only the one at the
    /// start of the strip.
    @Test(arguments: [PageLayoutMode.vertical, .single, .doubleSpread], [
        (screen: phone, page: 0, isLoaded: true),
        (phone, 0, false),
        (pad, 0, true),
        (pad, 5, true),
        (pad, 5, false),
    ])
    func turningTheDeviceLaysThePageOutForTheNewScreen(
        mode: PageLayoutMode,
        start: (screen: CGSize, page: Int, isLoaded: Bool)
    ) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 12),
            initialPage: start.page,
            heldPages: start.isLoaded ? [] : Set(0..<12),
            cachedPages: start.isLoaded ? 0...8 : nil,
            viewport: start.screen,
            layoutMode: mode
        )
        let sideways = CGSize(width: start.screen.height, height: start.screen.width)
        for size in [sideways, start.screen, sideways] {
            reader.resize(to: size)
            let height = mode == .vertical ? size.width * (start.isLoaded ? 1.5 : 1.45) : size.height
            let cell = try #require(reader.cell(of: start.page))
            #expect(abs(cell.frame.width - size.width) < 1)
            #expect(abs(cell.frame.height - height) < 1)
            let position = cell.convert(CGPoint.zero, to: reader.controller.view)
            #expect(abs(position.x) < 1)
            #expect(abs(position.y) < 1)
            if mode == .vertical {
                #expect(abs(reader.top(of: start.page + 1) - height - 4) < 1)
            }
            #expect(reader.page == start.page)
        }
        #expect(reader.savedPages == [])
    }

    /// The page stays where it is through the turn, in the cell that shows it zoomed.
    @Test(arguments: [PageLayoutMode.vertical, .single, .doubleSpread])
    func turningTheDeviceOnAZoomedPageFitsItToTheNewScreen(mode: PageLayoutMode) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 12),
            initialPage: 0,
            cachedPages: 0...3,
            layoutMode: mode
        )
        for size in [Self.phoneSideways, Self.phone] {
            let zoomView = try #require(reader.zoomView(of: 0))
            zoomView.setZoomScale(2.5, animated: false)
            reader.resize(to: size)

            let cell = try #require(reader.cell(of: 0))
            let turned = try #require(reader.zoomView(of: 0))
            #expect(turned.zoomScale == 1)
            #expect(turned.contentSize == cell.bounds.size)
            #expect(turned.subviews.first?.frame == cell.bounds)
        }
    }

    @Test(arguments: [0, 0.3, 0.71])
    func turningTheDeviceKeepsThePlaceInATallPage(fraction: CGFloat) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            cachedPages: 22...28
        )
        try await reader.waitForHeights(of: 22...28)
        reader.scroll(by: fraction * reader.height(of: 25))
        #expect(abs(reader.fraction(of: 25) - fraction) < 0.001)

        for size in [Self.phoneSideways, Self.phone, Self.phoneSideways, Self.phone] {
            reader.resize(to: size)
            try await Task.sleep(for: .milliseconds(30))
            #expect(abs(reader.fraction(of: 25) - fraction) < 0.001)
        }
        reader.scroll(by: 1)
        #expect(reader.page == 25)
        #expect(reader.savedPages == [])
    }

    @Test func turningTheDeviceBetweenStepsKeepsThePlace() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            cachedPages: 22...28
        )
        try await reader.waitForHeights(of: 22...28)
        var stops = 0
        while reader.page == 25, stops < 10 {
            let fraction = reader.fraction(of: 25)
            reader.resize(to: Self.phoneSideways)
            #expect(abs(reader.fraction(of: 25) - fraction) < 0.001)
            reader.resize(to: Self.phone)
            #expect(abs(reader.fraction(of: 25) - fraction) < 0.001)
            reader.step(.forward)
            stops += 1
        }
        #expect(stops == 3)
        #expect(reader.page == 26)
        #expect(reader.savedPages == [26])
    }

    /// Little of the page is left on a short screen, and a tall one shows mostly the next page.
    @Test func turningTheDeviceUprightAtAPagesEndStaysOnThatPage() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            cachedPages: 22...28,
            viewport: Self.phoneSideways
        )
        try await reader.waitForHeights(of: 22...28)
        reader.scroll(by: reader.height(of: 25) - 240)
        #expect(reader.page == 25)
        let fraction = reader.fraction(of: 25)

        reader.resize(to: Self.phone)
        #expect(reader.top(of: 25) < 0)
        #expect(abs(reader.bottom(of: 25) - Self.phone.height * 0.6) < 1)
        reader.resize(to: Self.phoneSideways)
        #expect(abs(reader.fraction(of: 25) - fraction) < 0.001)
        reader.resize(to: Self.phone)
        for distance in [1.0, 20, -40] {
            reader.scroll(by: distance)
            #expect(reader.page == 25)
        }
        #expect(reader.savedPages == [])
    }

    @Test func turningTheDeviceWithThePagesTopOnScreenStaysOnThatPage() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            cachedPages: 22...28
        )
        try await reader.waitForHeights(of: 22...28)
        reader.scroll(by: -300)
        #expect(reader.page == 25)

        reader.resize(to: Self.phoneSideways)
        #expect(abs(reader.top(of: 25) - Self.phoneSideways.height * 0.4) < 1)
        for distance in [1.0, -20, 40] {
            reader.scroll(by: distance)
            #expect(reader.page == 25)
        }
        #expect(reader.savedPages == [])
    }

    @Test func turningTheDeviceAtTheEndOfShortPagesStaysOnTheLast() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.landscape, count: 10),
            initialPage: 6,
            cachedPages: 0...9
        )
        try await reader.waitForHeights(of: 0...9)
        reader.step(.forward)
        #expect(reader.page == 9)

        reader.resize(to: Self.phoneSideways)
        reader.scroll(by: 1)
        #expect(reader.page == 9)
        #expect(reader.savedPages == [9])
    }

    @Test func turningTheDeviceBeforeThePageLoadsStillLandsAtItsEnd() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            heldPages: Set(0..<25)
        )
        try await reader.waitForHeights(of: 25...25)
        reader.step(.backward)
        reader.resize(to: Self.phoneSideways)
        reader.release(Set(0..<25))
        try await reader.waitForHeights(of: 24...24)

        #expect(reader.page == 24)
        #expect(abs(reader.bottom(of: 24) - Self.phoneSideways.height) < 1)
    }

    // MARK: - Steps

    /// `progress` is how much of each step's animation plays before the next step.
    @Test(arguments: [0.1, 0.5, 1])
    func quickAnimatedStepsEachCount(progress: CGFloat) async throws {
        let reader = try await Reader(pages: Array(repeating: Self.portrait, count: 60), initialPage: 5)
        try await reader.waitForHeights(of: 2...8)

        for page in 6...11 {
            reader.controller.stepForward(animated: true)
            reader.playAnimation(toTopOf: page, progress: page == 11 ? 1 : progress)
        }
        #expect(reader.page == 11)
        #expect(reader.savedPages == [6, 7, 8, 9, 10, 11])

        for page in (5...10).reversed() {
            reader.controller.stepBackward(animated: true)
            reader.playAnimation(toTopOf: page, progress: page == 5 ? 1 : progress)
        }
        #expect(reader.page == 5)
        #expect(reader.savedPages == [6, 7, 8, 9, 10, 11, 10, 9, 8, 7, 6, 5])
    }

    @Test func scrollingAfterAStepIsFollowedAgain() async throws {
        let reader = try await Reader(pages: Array(repeating: Self.portrait, count: 60), initialPage: 5)
        try await reader.waitForHeights(of: 2...8)
        reader.controller.stepForward(animated: true)
        reader.playAnimation(toTopOf: 6)

        for _ in 0..<30 {
            reader.scroll(by: 20)
        }

        #expect(reader.page == 7)
        #expect(reader.savedPages == [6, 7])
    }

    @Test func pageLoadingDuringAStepLeavesTheScreenStill() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 24) + Array(repeating: Self.portrait, count: 36),
            initialPage: 24,
            heldPages: Set(0..<24)
        )
        try await reader.waitForHeights(of: 24...27)

        reader.controller.stepForward(animated: true)
        reader.playAnimation(toTopOf: 25, progress: 0.3)
        let top = reader.top(of: 24)
        reader.release(Set(0..<24))
        try await reader.waitForHeights(of: 22...23)
        #expect(abs(reader.top(of: 24) - top) < 1)

        reader.playAnimation(toTopOf: 25)
        #expect(reader.page == 25)
        #expect(reader.savedPages == [25])
    }

    @Test func pagesLoadingAheadOfALongJumpLeaveTheScreenStill() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 30) + Array(repeating: Self.strip, count: 30),
            initialPage: 5,
            heldPages: Set(30..<60)
        )
        try await reader.waitForHeights(of: 2...8)
        reader.controller.jumpToPage(40, animated: true)
        reader.playAnimation(toTopOf: 40, progress: 0.05)
        let top = reader.top(of: 7)
        #expect(top > 0 && top < Self.phone.height)

        reader.release(Set(30..<60))
        try await reader.waitForHeights(of: 37...40)
        #expect(abs(reader.top(of: 7) - top) < 1)

        reader.playAnimation(toTopOf: 40)
        #expect(reader.page == 40)
        #expect(reader.savedPages == [40])
    }

    @Test func stepsMoveThroughTallPagesAndBack() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            cachedPages: 22...28
        )
        let height = reader.height(of: 25)

        var forward: [CGFloat] = []
        while reader.page == 25, forward.count < 10 {
            forward.append(reader.top(of: 25))
            reader.controller.stepForward(animated: false)
        }
        #expect(reader.page == 26)
        #expect(abs(reader.top(of: 26)) < 1)
        for (earlier, later) in zip(forward, forward.dropFirst()) {
            #expect(earlier - later > 0)
            #expect(earlier - later <= Self.phone.height)
        }
        #expect(abs(try #require(forward.last) + height - Self.phone.height) < 1)
        #expect(reader.savedPages == [26])

        var backward: [CGFloat] = []
        reader.controller.stepBackward(animated: false)
        while reader.page == 25, backward.count < 10 {
            backward.append(reader.top(of: 25))
            reader.controller.stepBackward(animated: false)
        }
        #expect(reader.page == 24)
        #expect(backward.count == forward.count)
        #expect(abs(try #require(backward.first) + height - Self.phone.height) < 1)
        #expect(abs(try #require(backward.last)) < 1)
        #expect(reader.savedPages == [26, 25, 24])
    }

    @Test func steppingBackOntoAPageNotYetLoadedLandsAtItsEnd() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            heldPages: Set(0..<25)
        )
        try await reader.waitForHeights(of: 25...25)
        reader.controller.stepBackward(animated: false)
        #expect(reader.page == 24)

        reader.release(Set(0..<25))
        try await reader.waitForHeights(of: 24...24)

        #expect(reader.page == 24)
        #expect(abs(reader.bottom(of: 24) - Self.phone.height) < 1)
    }

    @Test func boundariesAreReportedOnlyAtTheEndsOfTheStrip() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 2),
            initialPage: 1,
            cachedPages: 0...1
        )

        var steps = 0
        while reader.boundaries.isEmpty, steps < 20 {
            if reader.offset < reader.maxOffset - 24 {
                reader.controller.stepForward(animated: false)
                #expect(reader.boundaries.isEmpty)
            } else {
                reader.controller.stepForward(animated: false)
            }
            steps += 1
        }
        #expect(reader.boundaries == [.next])
        #expect(abs(reader.offset - reader.maxOffset) < 1)

        steps = 0
        while reader.boundaries.count < 2, steps < 20 {
            reader.controller.stepBackward(animated: false)
            steps += 1
        }
        #expect(reader.boundaries == [.next, .previous])
        #expect(abs(reader.offset) < 1)
    }

    // MARK: - Steps near the end

    @Test func aStepTowardsALastPageNotYetLoadedDoesNotCompleteTheVolume() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 8) + [Self.landscape, Self.longStrip],
            initialPage: 7,
            heldPages: [9]
        )
        try await reader.waitForHeights(of: 4...8)
        reader.step(.forward)
        #expect(reader.page == 8)
        #expect(reader.savedPages == [8])
        let top = reader.top(of: 8)

        reader.release([9])
        try await reader.waitForHeights(of: 9...9)
        #expect(reader.page == 8)
        #expect(abs(reader.top(of: 8) - top) < 1)
        #expect(reader.savedPages == [8])
        #expect(reader.saved.allSatisfy { !$0.isCompleted })
    }

    /// The strip ended too soon for the page to be put at the top of the screen.
    @Test func aPageBeingReadStaysWhenTheStripBelowItGrows() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 8) + [CGSize(width: 300, height: 60), Self.longStrip],
            initialPage: 7,
            heldPages: [9]
        )
        try await reader.waitForHeights(of: 4...8)
        reader.step(.forward)
        let top = reader.top(of: 8)
        #expect(top > 100)

        reader.release([9])
        try await reader.waitForHeights(of: 9...9)
        #expect(abs(reader.top(of: 8) - top) < 1)
        reader.scroll(by: 1)
        #expect(reader.page == 8)
        #expect(reader.savedPages == [8])

        reader.step(.forward)
        #expect(abs(reader.top(of: 9)) < 1)
        #expect(reader.savedPages == [8, 9])
    }

    /// The page before is whole on screen too, so a step back goes to the one before that.
    @Test func steppingBackCountsFromWhereThePageStayed() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 7)
                + [CGSize(width: 255, height: 100), CGSize(width: 300, height: 60), Self.longStrip],
            initialPage: 7,
            heldPages: [9]
        )
        try await reader.waitForHeights(of: 4...8)
        reader.step(.forward)
        #expect(reader.page == 8)
        #expect(abs(reader.top(of: 7)) < 1)
        reader.release([9])
        try await reader.waitForHeights(of: 9...9)

        reader.step(.backward)
        #expect(reader.page == 6)
        #expect(abs(reader.top(of: 6)) < 1)
    }

    /// A page that failed is asked for again each time it comes on screen, and may be of any height then.
    @Test func aStepTowardsALastPageThatFailedBeforeDoesNotCompleteTheVolume() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 8) + [Self.landscape, Self.longStrip],
            initialPage: 7,
            heldPages: [9]
        )
        try await reader.waitForHeights(of: 4...8)
        reader.scroll(by: 100)
        reader.provider.fail(with: URLError(.timedOut))
        reader.release([9])
        try await reader.wait { $0.display(of: 9) == .error }
        reader.scroll(by: -100)
        #expect(reader.page == 7)

        reader.provider.hold([9])
        reader.provider.fail(with: nil)
        reader.step(.forward)
        #expect(reader.page == 8)
        #expect(reader.display(of: 9) == .spinner)
        reader.release([9])
        try await reader.waitForHeights(of: 9...9)

        #expect(reader.page == 8)
        #expect(reader.savedPages == [8])
        #expect(reader.saved.allSatisfy { !$0.isCompleted })
    }

    /// The same step, where the last page fails once more and so is all there is to see.
    @Test func aStepOntoALastPageThatFailsAgainCompletesTheVolume() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 8) + [Self.landscape, Self.longStrip],
            initialPage: 7,
            heldPages: [9]
        )
        try await reader.waitForHeights(of: 4...8)
        reader.provider.fail(with: URLError(.timedOut))
        reader.scroll(by: 100)
        reader.release([9])
        try await reader.wait { $0.display(of: 9) == .error }
        reader.scroll(by: -100)

        reader.step(.forward)
        try await reader.wait { $0.display(of: 9) == .error }
        #expect(reader.page == 9)
        #expect(reader.savedPages.last == 9)
        #expect(reader.saved.last?.isCompleted == true)
    }

    @Test func aStepOntoALastPageNotYetLoadedCompletesTheVolumeAtItsEnd() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 8) + [Self.longStrip],
            initialPage: 7,
            heldPages: [8]
        )
        try await reader.waitForHeights(of: 4...7)
        reader.step(.forward)
        #expect(reader.page == 8)
        reader.release([8])
        try await reader.waitForHeights(of: 8...8)
        #expect(reader.saved.map(\.isCompleted) == [false])

        var steps = 0
        while reader.offset < reader.maxOffset - 1, steps < 20 {
            #expect(reader.saved.map(\.isCompleted) == [false])
            reader.step(.forward)
            steps += 1
        }
        #expect(steps > 1)
        #expect(reader.savedPages == [8, 8])
        #expect(reader.saved.map(\.isCompleted) == [false, true])
        #expect(reader.boundaries == [])
    }

    @Test func scrollingToTheEndAfterSuchAStepCompletesTheVolume() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 8) + [Self.longStrip],
            initialPage: 7,
            heldPages: [8]
        )
        try await reader.waitForHeights(of: 4...7)
        reader.step(.forward)
        reader.release([8])
        try await reader.waitForHeights(of: 8...8)

        reader.scroll(to: reader.maxOffset - 300)
        #expect(reader.saved.map(\.isCompleted) == [false])
        reader.scroll(to: reader.maxOffset)
        reader.scroll(by: -1)
        #expect(reader.savedPages == [8, 8])
        #expect(reader.saved.map(\.isCompleted) == [false, true])
    }

    @Test func lastPagesThatLoadShortCompleteTheVolumeTheStepReached() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 8) + [Self.landscape, Self.landscape],
            initialPage: 7,
            heldPages: [9]
        )
        try await reader.waitForHeights(of: 4...8)
        reader.step(.forward)
        #expect(reader.savedPages == [8])

        reader.release([9])
        try await reader.waitForHeights(of: 9...9)
        #expect(reader.page == 9)
        #expect(reader.savedPages == [8, 9])
        #expect(reader.saved.map(\.isCompleted) == [false, true])
    }

    @Test func aJumpToTheLastPageCompletesTheVolumeAfterAStepThatCouldNot() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 8) + [Self.landscape, Self.longStrip],
            initialPage: 7,
            heldPages: [9]
        )
        try await reader.waitForHeights(of: 4...8)
        reader.step(.forward)
        reader.controller.jumpToPage(9)
        #expect(reader.savedPages == [8, 9])
        #expect(reader.saved.map(\.isCompleted) == [false, true])
    }

    @Test func scrollingOntoALoadedLastPageCompletesTheVolumeAfterAStepThatCouldNot() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 8) + [Self.longStrip],
            initialPage: 2,
            heldPages: [5],
            cachedPages: 6...8
        )
        try await reader.waitForHeights(of: 6...8)
        reader.step(.forward)
        reader.scroll(by: reader.top(of: 8) + 100)
        #expect(reader.savedPages == [3, 8])
        #expect(reader.saved.map(\.isCompleted) == [false, true])
    }

    /// On the short screen the error is taller than the screen, and there is still nothing further to see.
    @Test(arguments: [phone, phoneSideways])
    func aStepOntoALastPageThatThenFailsCompletesTheVolume(viewport: CGSize) async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.landscape, count: 8) + [Self.longStrip],
            initialPage: 7,
            heldPages: [8],
            viewport: viewport
        )
        try await reader.waitForHeights(of: 4...7)
        try reader.step(.forward) { $0.page != 7 }
        #expect(reader.saved.map(\.isCompleted) == [false])

        reader.provider.fail(with: URLError(.timedOut))
        reader.release([8])
        try await reader.wait { $0.display(of: 8) == .error }
        #expect(reader.savedPages == [8, 8])
        #expect(reader.saved.map(\.isCompleted) == [false, true])
    }

    @Test func aFailedLastPageIsFinishedByAStepAndStaysSoIfItLoads() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 8) + [Self.longStrip],
            initialPage: 7,
            heldPages: [8]
        )
        try await reader.waitForHeights(of: 4...7)
        reader.provider.fail(with: URLError(.timedOut))
        reader.release([8])
        try await reader.wait { $0.display(of: 8) == .error }
        #expect(reader.saved.isEmpty)
        reader.step(.forward)
        #expect(reader.savedPages == [8])
        #expect(reader.saved.map(\.isCompleted) == [true])

        reader.provider.fail(with: nil)
        // Fills the cells anew, which asks for a failed page again.
        reader.controller.setLayoutMode(.single)
        reader.controller.setLayoutMode(.vertical)
        reader.collectionView.layoutIfNeeded()
        try await reader.waitForHeights(of: 8...8)
        #expect(abs(reader.top(of: 8)) < 1)
        #expect(reader.page == 8)
        #expect(reader.savedPages == [8])
    }

    /// The page after the next fails, so the two that are left are all there is to see.
    @Test func aStepTakesAFailedPageAtTheHeightItShows() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 8) + [Self.landscape, Self.longStrip],
            initialPage: 7,
            heldPages: [9]
        )
        try await reader.waitForHeights(of: 4...8)
        reader.step(.forward)
        #expect(reader.savedPages == [8])
        reader.provider.fail(with: URLError(.timedOut))
        reader.release([9])
        try await reader.wait { $0.display(of: 9) == .error }
        #expect(reader.savedPages == [8, 9])
        #expect(reader.saved.map(\.isCompleted) == [false, true])
    }

    /// Once the last page has loaded, all that is left of the volume is on screen.
    @Test func aStepBackNeverCompletesTheVolume() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 7) + Array(repeating: Self.landscape, count: 3),
            initialPage: 6,
            heldPages: [9]
        )
        try await reader.waitForHeights(of: 3...8)
        reader.controller.jumpToPage(9)
        reader.step(.backward)
        #expect(reader.page == 7)

        reader.release([9])
        try await reader.waitForHeights(of: 9...9)
        #expect(reader.page == 7)
        #expect(reader.savedPages == [9, 7])
    }

    @Test func steppingBackFromTheEndMovesTheStripEachTime() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 5) + Array(repeating: Self.landscape, count: 5),
            initialPage: 4,
            cachedPages: 0...9
        )
        try await reader.waitForHeights(of: 0...9)
        for _ in 0..<3 {
            reader.step(.forward)
        }
        #expect(reader.savedPages == [5, 6, 9])
        #expect(reader.saved.last?.isCompleted == true)

        for _ in 0..<3 {
            let offset = reader.offset
            reader.step(.backward)
            #expect(offset - reader.offset > 24)
        }
        #expect(reader.savedPages == [5, 6, 9, 6, 5, 4])
    }

    @Test func steppingBackWithTheWholeVolumeOnScreenKeepsItCompleted() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.landscape, count: 3),
            initialPage: 0,
            cachedPages: 0...2
        )
        try await reader.waitForHeights(of: 0...2)
        reader.step(.forward)
        #expect(reader.page == 2)
        reader.step(.backward)

        #expect(reader.boundaries == [.previous])
        #expect(reader.savedPages == [2])
        #expect(reader.saved.last?.isCompleted == true)
    }
}
#endif
