#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
import WebKit
@testable import AppUI
@testable import ReaderEngine
import Storage
import TaiyakuAPI

/// What the app keeps and sends when a reader turns to the last page of a book.
@Suite(.serialized, .timeLimit(.minutes(2)))
@MainActor
struct BookLastPageSaveTests {
    /// In a long book WebKit loses the boxes of the last page's blocks (docs/notes.md, "The last page of a book").
    /// A short one can end in rows without text of the edition that is read.
    @Test(arguments: [true, false], [false, true])
    func theLastPageIsSavedAtItsOwnPlace(isLong: Bool, bySwipe: Bool) async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let blockCount = isLong ? 4996 : 5
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: blockCount)
        let session = try await harness.openReader(volume, edition: "en", at: 0, isBook: true)
        let reader = Reader(volume, rows: isLong ? blockCount : 12, english: blockCount)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()

        try await reader.goToTheLastPage(bySwipe: bySwipe)
        await harness.env.waitForPendingProgressSyncs()

        let first = await reader.firstBlockOnThePage()
        try #require((first != nil) == isLong)
        let block = first ?? blockCount - 1
        #expect(reader.reported?.bookLocator?.blockIndex == block)
        let stored = try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")
        #expect(stored?.bookLocator?.blockIndex == block)
        #expect(stored?.isCompleted == true)
        let sent = try #require(harness.server.puts.last)
        #expect(sent.body.edition == "en")
        #expect(sent.body.slot == block)
        #expect(sent.body.end != nil)
        #expect(sent.status == 204)
    }

    /// The pages of the companion's last rows have the same block as the page before them, and so has the last page.
    @Test func theLastPageIsFinishedAfterASwapOnAPageOfTheCompanion() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 12)
        let session = try await harness.openReader(volume, edition: "raw", at: 0, isBook: true)
        let reader = Reader(volume, rows: 12, english: 5, active: "raw")
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        try await reader.goToAPageWithoutEnglish()

        try await reader.swap()
        await session.serverCheck?.value
        await harness.env.waitForPendingProgressSyncs()
        let landing = try #require(reader.reported)
        try #require(landing.editionKey == "en" && landing.bookLocator?.blockIndex == 4 && !landing.isCompleted)
        try #require(harness.server.puts.allSatisfy { $0.body.edition == "raw" })

        try await reader.goToTheLastPage(bySwipe: false)
        await harness.env.waitForPendingProgressSyncs()

        let finishes = harness.server.puts.filter { $0.body.end != nil }
        #expect(finishes.map(\.body.edition) == ["en"])
        #expect(finishes.map(\.body.slot) == [4])
        #expect(finishes.map(\.status) == [204])
        let stored = try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")
        #expect(stored?.isCompleted == true)
    }

    @Test func theLastPageIsFinishedUnderAnOfferMadeOnAPageOfTheCompanion() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 5)
        let session = try await harness.openReader(volume, edition: "en", at: 0, isBook: true)
        let reader = Reader(volume, rows: 12, english: 5)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        try await reader.goToAPageWithoutEnglish()
        await harness.env.waitForPendingProgressSyncs()
        session.sceneLeftForeground()
        harness.server.hold(slug: "vol-1", edition: "en", slot: 1, updated: Date(), save: "elsewhere")
        session.sceneReturnedToForeground()
        await session.serverCheck?.value
        try #require(session.offer?.pageIndex == 1)

        try await reader.goToTheLastPage(bySwipe: false)
        await harness.env.waitForPendingProgressSyncs()

        #expect(session.offer == nil)
        let finishes = harness.server.puts.filter { $0.body.end != nil }
        #expect(finishes.map(\.body.slot) == [4])
        #expect(finishes.map(\.status) == [204])
        #expect(harness.server.isFinished("en"))
    }

    /// In one edition the companion's rows are gone, and the last text stands on the last page.
    @Test(arguments: [false, true], [Swipe.abandoned, .overtaken])
    func aSwipeThatTurnsNoPageMakesAChangeOfModeNoTurnToTheEnd(isUnderAnOffer: Bool, swipe: Swipe) async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 12)
        let first = isUnderAnOffer ? "en" : "raw"
        let session = try await harness.openReader(volume, edition: first, at: 0, isBook: true)
        let reader = Reader(volume, rows: 12, english: 5, active: first)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        try await reader.goToAPageWithoutEnglish()
        if isUnderAnOffer {
            await harness.env.waitForPendingProgressSyncs()
            session.sceneLeftForeground()
            harness.server.hold(slug: "vol-1", edition: "en", slot: 1, updated: Date(), save: "elsewhere")
            session.sceneReturnedToForeground()
        } else {
            try await reader.swap()
        }
        await session.serverCheck?.value
        try #require((session.offer != nil) == isUnderAnOffer)

        try reader.swipe(swipe)
        try await Task.sleep(for: .milliseconds(500))
        try await reader.changeToOneEdition()
        await harness.env.waitForPendingProgressSyncs()

        try #require(reader.reported?.isCompleted == true)
        #expect(harness.server.puts.allSatisfy { $0.body.end == nil })
        #expect((session.offer != nil) == isUnderAnOffer)
    }

    /// The report of a new layout has the time of the last gesture.
    @Test(arguments: Swipe.allCases)
    func aSwipeGivesReportsItsTimeUnlessItLeadsNowhere(_ swipe: Swipe) async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 12)
        let session = try await harness.openReader(volume, edition: "en", at: 0, isBook: true)
        let reader = Reader(volume, rows: 12, english: 5)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        if [.pastTheEnd, .putBack].contains(swipe) {
            try await reader.goToTheLastPage(bySwipe: false)
        } else {
            try await reader.goToAPageWithoutEnglish()
        }
        let turned = try #require(reader.began)
        let shown = reader.reported

        let start = ProcessInfo.processInfo.systemUptime
        try reader.swipe(swipe)
        let end = ProcessInfo.processInfo.systemUptime
        if swipe == .toTheNextPage {
            try await reader.wait { reader.reported != shown }
            let began = try #require(reader.began)
            #expect(began >= start && began <= end)
        }
        if swipe == .putBack {
            try await reader.changeToScrolling()
        } else {
            try await reader.changeToOneEdition()
        }

        let began = try #require(reader.began)
        if [.toTheNextPage, .pastTheEnd].contains(swipe) {
            #expect(began >= start && began <= end)
        } else {
            #expect(began == turned)
        }
    }

    enum Swipe: CaseIterable, Sendable {
        case toTheNextPage, pastTheEnd, abandoned
        /// The second one begins while the page still runs back from the first.
        case abandonedTwice
        /// A new width voids the drag.
        case overtaken
        /// The reader puts the page back itself, and hears of no end of the swipe.
        case putBack
    }

    @Test func aSwapOnTheLastPageAndBackTakesNoFinishBack() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 5)
        let session = try await harness.openReader(volume, edition: "en", at: 0, isBook: true)
        let reader = Reader(volume, rows: 12, english: 5)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        try await reader.goToTheLastPage(bySwipe: false)
        await harness.env.waitForPendingProgressSyncs()
        let count = harness.server.puts.count
        try #require(harness.server.isFinished("en"))

        for edition in ["raw", "en"] {
            try await reader.swap()
            try #require(reader.reported?.editionKey == edition)
            await session.serverCheck?.value
            await harness.env.waitForPendingProgressSyncs()
        }

        #expect(harness.server.puts.count == count)
        #expect(harness.server.isFinished("en"))
        #expect(harness.server.newestEdition() == "en")
        let stored = try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")
        #expect(stored?.isCompleted == true)
    }

    @MainActor
    final class Reader {
        let controller: TaiyakuBookReaderViewController
        private(set) var reported: ReadingProgress?
        /// When the gesture of the last report began.
        private(set) var began: TimeInterval?
        private let window: UIWindow

        init(
            _ volume: Volume,
            rows: Int,
            english: Int,
            active: String = "en",
            at block: Int? = nil,
            layoutMode: BookLayoutMode = .paged,
            fontSize: Double = 34
        ) {
            controller = TaiyakuBookReaderViewController(
                volumeID: volume.id,
                book: Self.book(rows: rows, english: english),
                editions: volume.editions,
                activeEditionKey: active,
                companionEditionKey: active == "en" ? "raw" : "en",
                isOffline: false,
                initialLocator: BookLocator(
                    chapterIndex: 0,
                    chapterProgress: 0,
                    bookProgress: 0,
                    blockIndex: block ?? max(0, english - 10),
                    charOffsetInBlock: 0
                ),
                // Large text in wide lines, so that a long book needs fewer blocks.
                preferences: BookReaderPreferences(
                    fontSize: fontSize,
                    lineSpacing: 2.2,
                    pageTransition: .instant,
                    layoutMode: layoutMode,
                    editionViewMode: .compare
                ),
                imageLoader: { _, _, _ in nil }
            )
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 768))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.view.layoutIfNeeded()
        }

        func close() {
            controller.cleanup()
            window.isHidden = true
        }

        func report(to session: ReaderProgressSession) {
            controller.onProgressChange = { [weak self] progress, began in
                self?.reported = progress
                self?.began = began
                session.readerMoved(to: progress, began: began)
            }
        }

        func open() async throws {
            try await wait { self.controller.isDocumentReadyForTesting }
            // The scroll view can report an older offset for a moment after the page has scrolled.
            try await Task.sleep(for: .milliseconds(500))
        }

        private var isOnTheLastPage: Bool {
            controller.currentSnapshot.pageIndex >= controller.currentSnapshot.pageCount - 1
        }

        func goToTheLastPage(bySwipe: Bool) async throws {
            while !isOnTheLastPage {
                let isNext = controller.currentSnapshot.pageIndex == controller.currentSnapshot.pageCount - 2
                try await goToTheNextPage(bySwipe: bySwipe && isNext)
            }
            try #require(reported?.isCompleted == true)
        }

        /// The first page of the companion's last rows, with another one after it.
        func goToAPageWithoutEnglish() async throws {
            while await firstBlockOnThePage() != nil {
                try await goToTheNextPage(bySwipe: false)
            }
            try #require(!isOnTheLastPage)
        }

        private func goToTheNextPage(bySwipe: Bool) async throws {
            let shown = reported
            if bySwipe { try swipe(.toTheNextPage) } else { controller.turnToNextPage() }
            try await wait { self.reported != shown }
            try await Task.sleep(for: .milliseconds(200))
        }

        func swap() async throws {
            let shown = reported
            controller.swapEditions()
            try await wait { self.reported != shown && self.controller.isDocumentReadyForTesting }
            try await Task.sleep(for: .milliseconds(500))
        }

        func changeToOneEdition() async throws {
            try await change { $0.editionViewMode = .oneEdition }
        }

        func changeFontSize(to size: Double) async throws {
            var preferences = controller.preferences
            preferences.fontSize = size
            controller.applyPreferences(preferences)
            try await Task.sleep(for: .milliseconds(500))
            try await wait { self.controller.isDocumentReadyForTesting }
        }

        func changeToScrolling() async throws {
            try await change { $0.layoutMode = .scroll }
        }

        private func change(_ change: (inout BookReaderPreferences) -> Void) async throws {
            let shown = reported
            var preferences = controller.preferences
            change(&preferences)
            controller.applyPreferences(preferences)
            try await wait { self.reported != shown && self.controller.isDocumentReadyForTesting }
            try await Task.sleep(for: .milliseconds(200))
        }

        /// What UIKit says and does when a finger swipes.
        func swipe(_ swipe: Swipe) throws {
            let web = controller.view.subviews.lazy.compactMap { $0 as? WKWebView }.first
            let scrollView = try #require(web).scrollView
            let page = scrollView.contentOffset
            let width = scrollView.bounds.width
            var target = page
            controller.scrollViewWillBeginDragging(scrollView)
            switch swipe {
            case .toTheNextPage:
                target.x += width
            case .pastTheEnd:
                // The reader puts its own scroll view back when no finger holds it.
                let pulled = UIScrollView(frame: scrollView.frame)
                pulled.contentOffset.x = page.x + width / 2
                var reportedEnds = 0
                controller.onReachVolumeBoundary = { _, _, _ in reportedEnds += 1 }
                controller.scrollViewWillEndDragging(pulled, withVelocity: .zero, targetContentOffset: &target)
                controller.scrollViewDidEndDecelerating(scrollView)
                try #require(reportedEnds == 1)
                return
            case .abandoned:
                break
            case .abandonedTwice:
                controller.scrollViewWillEndDragging(scrollView, withVelocity: .zero, targetContentOffset: &target)
                controller.scrollViewWillBeginDragging(scrollView)
            case .putBack:
                controller.scrollViewWillEndDragging(scrollView, withVelocity: .zero, targetContentOffset: &target)
                scrollView.contentOffset.x = page.x - width / 4
                return
            case .overtaken:
                window.frame.size.width += 40
                window.layoutIfNeeded()
            }
            controller.scrollViewWillEndDragging(scrollView, withVelocity: .zero, targetContentOffset: &target)
            if swipe != .overtaken { scrollView.setContentOffset(target, animated: false) }
            controller.scrollViewDidEndDecelerating(scrollView)
        }

        func wait(for condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(condition())
        }

        /// The first English block with text on the page, found by where its letters are.
        func firstBlockOnThePage() async -> Int? {
            await controller.evaluateBridgeJSForTesting("""
            (function () {
              var blocks = document.querySelectorAll('p[data-edition="en"]');
              for (var i = 0; i < blocks.length; i++) {
                var text = new Range();
                text.selectNodeContents(blocks[i]);
                if (Array.from(text.getClientRects()).some(function (rect) { return rect.width > 0 && rect.left >= -1; })) {
                  return Number(blocks[i].getAttribute('data-block'));
                }
              }
              return null;
            })()
            """) as? Int
        }

        private static func book(rows: Int, english: Int) -> TaiyakuBookDocument {
            func edition(_ label: String, _ language: String, _ count: Int, _ text: (Int) -> String) -> TaiyakuBookEdition {
                TaiyakuBookEdition(
                    label: label,
                    language: language,
                    blocks: (0..<count).map { index in
                        let text = text(index)
                        return TaiyakuBookBlock(text: text, heading: false, sentences: [[0, text.utf16.count]])
                    },
                    documentStarts: [0]
                )
            }
            let links = (0..<rows).map { [$0, $0 + 1, min($0, english), min($0 + 1, english)] }
            return TaiyakuBookDocument(
                title: "Sample",
                hub: "raw",
                editions: [
                    "raw": edition("Raw", "ja", rows) { "段落\($0)。最後のページを確かめる文章です。" },
                    "en": edition("English", "en", english) { "Block \($0). Readable prose for the last page." },
                ],
                alignments: [TaiyakuBookAlignment(to: "en", links: links, sentences: links, pins: [])]
            )
        }
    }
}
#endif
