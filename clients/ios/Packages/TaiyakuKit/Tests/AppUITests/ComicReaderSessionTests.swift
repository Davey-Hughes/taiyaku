#if canImport(UIKit)
import ArchiveReader
import CoreModels
import Foundation
import ReaderEngine
import Testing
import UIKit
@testable import AppUI

/// Blank pages of set sizes, which load only once they are released.
private final class HeldPages: PageProvider, @unchecked Sendable {
    let pageCount: Int
    private let sizes: [CGSize]
    private let lock = NSLock()
    private var released: Set<Int>

    init(sizes: [CGSize], released: Set<Int>) {
        pageCount = sizes.count
        self.sizes = sizes
        self.released = released
    }

    func release(_ page: Int) {
        lock.withLock { _ = released.insert(page) }
    }

    func pageData(at index: Int) async throws -> Data {
        while !lock.withLock({ released.contains(index) }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: sizes[index], format: format).pngData { _ in }
    }

    func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { nil }
}

/// The comic reader on screen in vertical mode, joined to its session as the app joins them.
@MainActor
private final class OpenComic {
    let volume: Volume
    let pages: HeldPages
    let controller: MangaReaderViewController
    let session: ReaderProgressSession
    private let window: UIWindow
    private let strip: UICollectionView

    init(_ volume: Volume, at page: Int, pages: HeldPages, screen: CGSize, in env: AppEnvironment) throws {
        let controller = MangaReaderViewController(
            volume: volume,
            editions: volume.editions,
            initialPage: page,
            preferences: ReaderPreferences(layoutMode: .vertical),
            providerFactory: { _ in pages }
        )
        let session = ReaderProgressSession(
            environment: env,
            session: env.makeReaderSession(volume: volume),
            isShowing: { [weak controller] in
                controller?.isShowing(editionKey: $0.editionKey, pageIndex: $0.pageIndex) ?? false
            },
            hasBeenScrolled: { [weak controller] in controller?.hasBeenScrolled ?? false }
        )
        controller.onProgressChange = { session.readerMoved(to: $0, began: $1) }
        window = UIWindow(frame: CGRect(origin: .zero, size: screen))
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        strip = try #require(controller.view.subviews.lazy.compactMap { $0 as? UICollectionView }.first)
        self.volume = volume
        self.pages = pages
        self.controller = controller
        self.session = session
        session.open()
    }

    deinit {
        MainActor.assumeIsolated {
            // Pages never released would go on being waited for.
            controller.cancelAllWork()
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    var page: Int { controller.currentSnapshot.currentPageIndex }

    func frame(of page: Int) -> CGRect {
        strip.layoutAttributesForItem(at: IndexPath(item: page, section: 0))?.frame ?? .null
    }

    /// Returns once `page` has the height of its image.
    func waitForHeight(of page: Int, _ size: CGSize) async throws {
        while abs(frame(of: page).height - strip.bounds.width * size.height / size.width) > 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Drags the strip to `offsetY` and lets go of it there.
    func drag(to offsetY: CGFloat) {
        controller.scrollViewWillBeginDragging(strip)
        strip.contentOffset.y = offsetY
        strip.layoutIfNeeded()
        controller.scrollViewDidEndDragging(strip, willDecelerate: false)
    }

    func drag(by distance: CGFloat) {
        drag(to: strip.contentOffset.y + distance)
    }

    /// Nudges a page that turns sideways and lets go, so that it falls back where it was.
    func touchWithoutTurning() {
        controller.scrollViewWillBeginDragging(strip)
        strip.contentOffset.x += 40
        controller.scrollViewDidEndDragging(strip, willDecelerate: true)
        strip.contentOffset.x -= 40
        controller.scrollViewDidEndDecelerating(strip)
    }

    /// The same for the strip, which moves up or down.
    func touchStrip(by distance: CGFloat) {
        controller.scrollViewWillBeginDragging(strip)
        strip.contentOffset.y += distance
        strip.layoutIfNeeded()
        strip.contentOffset.y -= distance
        strip.layoutIfNeeded()
        controller.scrollViewDidEndDragging(strip, willDecelerate: false)
    }

    func resize(to screen: CGSize) {
        window.frame = CGRect(origin: .zero, size: screen)
        window.layoutIfNeeded()
    }

    func stepForward() {
        controller.beginTurn()
        controller.stepForward(animated: false)
        strip.layoutIfNeeded()
    }

    /// Picks a page with the slider.
    func pick(_ page: Int) {
        controller.beginTurn()
        controller.jumpToPage(page)
        strip.layoutIfNeeded()
    }

    /// Taps the card the filmstrip marks.
    func pickMarkedCard() throws {
        let card = try #require(controller.currentSnapshot.slots.first { $0.contains(page: page) })
        controller.beginTurn()
        controller.jumpToSlot(card)
        strip.layoutIfNeeded()
    }
}

/// What a reader can do on a page without leaving it.
private enum StayingPut: CaseIterable {
    case touch, markedCard, sliderOnTheSamePage
}

/// What puts a reader on the last page but one, with the last in view below it and nothing further down.
private enum WayToTheBottom: CaseIterable {
    case opening, changeOfMode, pick, turnOfTheDevice
    /// The last page is laid out at an assumed height, and then turns out a little taller.
    case openingBeforeTheLastPageHasLoaded
}

/// What becomes of the server's position when it is loading, not the reader, that changes what is on screen.
extension ProgressSyncTests {
    private static let phone = CGSize(width: 393, height: 852)
    private static let tall = CGSize(width: 80, height: 1200)
    private static let short = CGSize(width: 160, height: 110)
    private static let portrait = CGSize(width: 80, height: 120)

    private func openComic(
        at page: Int,
        sizes: [CGSize],
        released: Set<Int>,
        screen: CGSize
    ) async throws -> OpenComic {
        let volume = try addVolume("vol-1", pageCount: sizes.count)
        try savePending(volume, page: page)
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: "raw")
        let pages = HeldPages(sizes: sizes, released: released)
        let comic = try OpenComic(volume, at: page, pages: pages, screen: screen, in: env)
        try await comic.waitForHeight(of: page, sizes[page])
        return comic
    }

    /// Answers the opening of a comic that has been moved, with another device's later place if there is one.
    private func answerOpening(of comic: OpenComic, otherDeviceOn page: Int?) async throws {
        if let page {
            server.hold(slug: "vol-1", slot: page, updated: localTime.addingTimeInterval(3_600))
        }
        comic.session.opened(with: try await env.prepareTaiyakuReader(
            for: comic.volume,
            currentEditions: comic.volume.editions
        ))
    }

    /// The reader scrolled over two empty pages to the second, page 27, and has another device's page 150 on
    /// offer. Then the first of the two loaded and grew to fill the screen.
    private func openComicMovedByLoadingUnderOffer() async throws -> OpenComic {
        let comic = try await openComic(
            at: 25,
            sizes: Array(repeating: Self.tall, count: 200),
            released: [25],
            screen: Self.phone
        )
        comic.drag(to: comic.frame(of: 26).minY + 200)
        #expect(comic.page == 27)
        try await answerOpening(of: comic, otherDeviceOn: 150)
        #expect(comic.session.offer?.pageIndex == 150)

        comic.pages.release(26)
        try await comic.waitForHeight(of: 26, Self.tall)
        #expect(comic.page == 26)
        #expect(comic.session.offer?.pageIndex == 150)
        return comic
    }

    @Test(
        "A touch on a page that loading put on screen keeps the offer, and the next turn answers it",
        .timeLimit(.minutes(1))
    )
    func testTouchAfterLoadingKeepsOffer() async throws {
        let comic = try await openComicMovedByLoadingUnderOffer()
        comic.drag(by: 1)
        comic.stepForward()
        await settleSyncs(comic.session)
        #expect(comic.page == 26)
        #expect(comic.session.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)

        for _ in 0..<20 where comic.page == 26 {
            comic.stepForward()
        }
        await settleSyncs(comic.session)
        #expect(comic.page == 27)
        #expect(comic.session.offer == nil)
        #expect(server.puts.map(\.body.slot) == [27])
    }

    @Test("Picking the page that loading took off the screen answers the offer", .timeLimit(.minutes(1)))
    func testFilmstripAfterLoadingAnswersOffer() async throws {
        let comic = try await openComicMovedByLoadingUnderOffer()
        comic.pick(27)
        await settleSyncs(comic.session)
        #expect(comic.page == 27)
        #expect(comic.session.offer == nil)
        #expect(server.puts.map(\.body.slot) == [27])
    }

    /// A change of mode leaves the reader on 26, beside 25 and after it, with another device's page 150 on offer.
    private func openComicOnSecondPageOfPairUnderOffer() async throws -> OpenComic {
        let comic = try await openComic(
            at: 25,
            sizes: Array(repeating: Self.tall, count: 200),
            released: Set(20..<32),
            screen: Self.phone
        )
        comic.pick(26)
        try await answerOpening(of: comic, otherDeviceOn: 150)
        comic.controller.setLayoutMode(.doubleSpread)
        #expect(comic.page == 26)
        #expect(comic.session.offer?.pageIndex == 150)
        return comic
    }

    @Test(
        "Staying on the second page of a pair keeps the offer, and the next turn answers it",
        .timeLimit(.minutes(1)),
        arguments: StayingPut.allCases
    )
    private func testStayingOnSecondPageOfPairKeepsOffer(by way: StayingPut) async throws {
        let comic = try await openComicOnSecondPageOfPairUnderOffer()
        switch way {
        case .touch: comic.touchWithoutTurning()
        case .markedCard: try comic.pickMarkedCard()
        case .sliderOnTheSamePage: comic.pick(26)
        }
        await settleSyncs(comic.session)
        #expect(comic.page == 26)
        #expect(comic.session.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)

        comic.stepForward()
        await settleSyncs(comic.session)
        #expect(comic.page == 27)
        #expect(comic.session.offer == nil)
        #expect(server.puts.map(\.body.slot) == [27])
    }

    @Test("Picking the first page of the pair by its number answers the offer", .timeLimit(.minutes(1)))
    func testPickingFirstPageOfPairAnswersOffer() async throws {
        let comic = try await openComicOnSecondPageOfPairUnderOffer()
        comic.pick(25)
        await settleSyncs(comic.session)
        #expect(comic.page == 25)
        #expect(comic.session.offer == nil)
        #expect(server.puts.map(\.body.slot) == [25])
    }

    /// The reader is on 198 of 0 to 199 at the bottom of the strip, with another device's page 7 on offer.
    private func openComicAtBottomUnderOffer(by way: WayToTheBottom) async throws -> OpenComic {
        var sizes = Array(repeating: Self.short, count: 200)
        var released = Set(0..<200)
        if way == .openingBeforeTheLastPageHasLoaded {
            sizes[199] = Self.portrait
            released.remove(199)
        }
        let comic = try await openComic(
            at: way == .pick ? 196 : 198,
            sizes: sizes,
            released: released,
            screen: Self.phone
        )
        for page in 196..<200 where released.contains(page) {
            try await comic.waitForHeight(of: page, sizes[page])
        }
        comic.touchStrip(by: 0)
        switch way {
        case .opening, .openingBeforeTheLastPageHasLoaded:
            break
        case .changeOfMode:
            comic.controller.setLayoutMode(.single)
            comic.controller.setLayoutMode(.vertical)
        case .pick:
            comic.pick(198)
        case .turnOfTheDevice:
            comic.resize(to: CGSize(width: 600, height: 852))
            comic.resize(to: Self.phone)
        }
        try await answerOpening(of: comic, otherDeviceOn: 7)
        comic.pages.release(199)
        try await comic.waitForHeight(of: 199, sizes[199])
        #expect(comic.page == 198)
        #expect(comic.session.offer?.pageIndex == 7)
        return comic
    }

    @Test(
        "A touch at the bottom of the strip keeps the offer, and a step on answers it and finishes the volume",
        .timeLimit(.minutes(1)),
        arguments: WayToTheBottom.allCases, [CGFloat(-1), 1]
    )
    private func testTouchAtBottomKeepsOffer(way: WayToTheBottom, by distance: CGFloat) async throws {
        let comic = try await openComicAtBottomUnderOffer(by: way)
        comic.touchStrip(by: distance)
        await settleSyncs(comic.session)
        #expect(comic.page == 198)
        #expect(comic.session.offer?.pageIndex == 7)
        #expect(server.puts.isEmpty)

        comic.stepForward()
        await settleSyncs(comic.session)
        #expect(comic.page == 199)
        #expect(comic.session.offer == nil)
        #expect(server.puts.map(\.body.slot) == [199])
        #expect(server.puts.map { $0.body.end != nil } == [true])
    }

    @Test(
        "Pulling on from the bottom of the strip answers the offer and finishes the volume, a short pull does not",
        .timeLimit(.minutes(1)),
        arguments: WayToTheBottom.allCases
    )
    private func testPullingOnFromBottomAnswersOffer(way: WayToTheBottom) async throws {
        let comic = try await openComicAtBottomUnderOffer(by: way)
        comic.touchStrip(by: 40)
        await settleSyncs(comic.session)
        #expect(comic.page == 198)
        #expect(comic.session.offer?.pageIndex == 7)
        #expect(server.puts.isEmpty)

        comic.touchStrip(by: 80)
        await settleSyncs(comic.session)
        #expect(comic.page == 199)
        #expect(comic.session.offer == nil)
        #expect(server.puts.map(\.body.slot) == [199])
        #expect(server.puts.map { $0.body.end != nil } == [true])
    }

    /// A step in the strip reached the last page before it had loaded, which leaves the volume unfinished.
    private func openComicWhoseEndIsOpen(otherDeviceOn page: Int?) async throws -> OpenComic {
        let comic = try await openComic(
            at: 198,
            sizes: Array(repeating: Self.portrait, count: 200),
            released: Set(0..<199),
            screen: Self.phone
        )
        for _ in 0..<20 where comic.page == 198 {
            comic.stepForward()
        }
        #expect(comic.page == 199)
        try await answerOpening(of: comic, otherDeviceOn: page)
        await settleSyncs(comic.session)
        #expect(comic.session.offer?.pageIndex == page)
        return comic
    }

    @Test("Closing after a change of mode keeps the finish that the strip left open", .timeLimit(.minutes(1)))
    func testClosingAfterChangeOfModeKeepsFinish() async throws {
        let comic = try await openComicWhoseEndIsOpen(otherDeviceOn: nil)
        #expect(server.puts.map { $0.body.end != nil } == [false])
        comic.controller.setLayoutMode(.single)
        comic.session.close()
        await settleSyncs(comic.session)
        await env.syncPendingProgress()
        #expect(server.puts.map(\.body.slot) == [199, 199])
        #expect(server.puts.map { $0.body.end != nil } == [false, true])
    }

    @Test("A finish saved by a change of mode answers no offer", .timeLimit(.minutes(1)), arguments: [false, true])
    func testFinishSavedByChangeOfModeKeepsOffer(isDismissed: Bool) async throws {
        let comic = try await openComicWhoseEndIsOpen(otherDeviceOn: 7)
        comic.controller.setLayoutMode(.single)
        await settleSyncs(comic.session)
        #expect(comic.session.offer?.pageIndex == 7)
        #expect(server.puts.isEmpty)

        if isDismissed {
            comic.session.dismissOffer()
            await settleSyncs(comic.session)
        }
        comic.session.close()
        await settleSyncs(comic.session)
        await env.syncPendingProgress()
        let stored = try env.progressStore.fetchProgress(volumeID: comic.volume.id, editionKey: "raw")
        #expect(stored?.pageIndex == (isDismissed ? 199 : 7))
        #expect(stored?.isCompleted == isDismissed)
        #expect(server.puts.map { $0.body.end != nil } == (isDismissed ? [true] : []))
    }

    /// Pages 50 and 52 are on one screen only for as long as the tall page between them is empty.
    @Test(
        "A place behind a page that has not loaded is offered, not taken for one on screen",
        .timeLimit(.minutes(1))
    )
    func testPlaceBehindPageNotLoadedIsOffered() async throws {
        var sizes = Array(repeating: Self.short, count: 200)
        sizes[51] = Self.tall
        let comic = try await openComic(
            at: 50,
            sizes: sizes,
            released: [50, 52],
            screen: CGSize(width: 375, height: 1366)
        )
        try await comic.waitForHeight(of: 52, Self.short)
        comic.pick(49)
        comic.pick(50)
        try await answerOpening(of: comic, otherDeviceOn: 52)
        await settleSyncs(comic.session)
        #expect(comic.session.offer?.pageIndex == 52)
        #expect(server.puts.isEmpty)
    }
}
#endif
