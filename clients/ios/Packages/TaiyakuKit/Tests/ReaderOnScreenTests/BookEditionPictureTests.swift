#if canImport(UIKit)
import CoreModels
import Testing
import UIKit
import WebKit
@testable import ReaderEngine

extension ReaderOnScreenTests {
    /// While the page changes its editions, or gives way to another document, a picture stands over it.
    ///
    /// No test's window is drawn, so a snapshot of one is blank. Tests that look at a picture call `readPage`, and from
    /// then on the web view hands out drawings of its lines of text in place of snapshots (`WebViewThatDrawsItsText`).
    /// What a real snapshot shows can only be seen in an app.
    @Suite
    @MainActor
    struct BookEditionPictureTests {
        private typealias Reader = BookSwapWithoutLoadTests.Reader

        // MARK: - An exchange of the sides

        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func thePictureShowsEachColumnInThePlaceOfTheOther(_ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .sideBySide, layout)
            defer { reader.close() }
            try await open(reader)
            let page = try await readPage(of: reader)
            try #require(page.share(of: .red, in: .left) > 0.1 && page.share(of: .blue, in: .right) > 0.1)
            try #require(page.share(of: .blue, in: .left) == 0 && page.share(of: .red, in: .right) == 0)

            try await beginExchange(reader)
            try expectAPicture(over: reader)
            let picture = try pictureImage(of: reader)
            // Images are compared once the reader is ready, as that can take longer than the exchange is held.
            try await followUntilReady(reader, withPictures: 1)

            #expect(picture.share(of: .blue, in: .left) > 0.1)
            #expect(picture.share(of: .red, in: .right) > 0.1)
            #expect(picture.share(of: .red, in: .left) == 0)
            #expect(picture.share(of: .blue, in: .right) == 0)
        }

        /// Text a point off its place, a seam or a shadow would show as the picture goes.
        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func thePictureLooksLikeThePageToCome(_ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .sideBySide, layout)
            defer { reader.close() }
            try await open(reader)
            let page = try await readPage(of: reader)

            try await beginExchange(reader)
            let picture = try pictureImage(of: reader)
            try await finish(reader)
            let pageToCome = try await readPage(of: reader)

            #expect(pictures(of: reader).isEmpty)
            try #require(page.difference(from: pageToCome) > 0.02)
            #expect(picture.difference(from: pageToCome) < 0.002)
        }

        @Test func stackedThePictureIsOfThePageAsItIs() async throws {
            let reader = Reader(.compare, .stacked, .paged)
            defer { reader.close() }
            try await open(reader)
            let page = try await readPage(of: reader)

            try await beginExchange(reader)
            try expectAPicture(over: reader)
            let picture = try pictureImage(of: reader)
            try await followUntilReady(reader, withPictures: 1)

            #expect(picture.difference(from: page) < 0.002)
        }

        /// With the narrowest margin a column takes only a part of a long line number along.
        @Test func noLineNumberStaysBetweenTheColumns() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            reader.set { $0.marginSize = .compact }
            try await open(reader)
            // The gap is 24 points wide, and its middle is that of the page.
            let gap = 503..<508
            let page = try await readPage(of: reader, lineNumbersInFrontOf: "ja")
            try #require(page.share(of: .blue, in: gap) > 0.1)

            try await beginExchange(reader)
            try expectAPicture(over: reader)
            let picture = try pictureImage(of: reader)
            try await followUntilReady(reader, withPictures: 1)

            #expect(picture.share(of: .blue, in: .left) > 0.1)
            #expect(picture.share(of: .blue, in: gap) == 0)
        }

        /// The web page has laid out the new style by the time it says where its columns are, and not painted it yet.
        /// What the picture is made of here has no style, so only the wait is seen.
        @Test func thePictureWaitsForThePaintOfAStyleGivenJustBefore() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            _ = try await readPage(of: reader)
            var paintsBefore = 0

            try await beginExchange(reader) {
                paintsBefore = WebViewThatDrawsItsText.paints
                reader.set { $0.theme = .midnight }
            }

            #expect(pictures(of: reader).count == 1)
            let paints = try #require(WebViewThatDrawsItsText.paintsBeforeTheLastSnapshot)
            #expect(paints > paintsBefore)
            try await followUntilReady(reader, withPictures: 1)
        }

        /// Without an answer about the columns there is nothing to make a picture from, and the sides change all the same.
        @Test func aPageThatDoesNotSayWhereItsColumnsAreIsExchangedWithoutAPicture() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            let loads = reader.controller.documentLoadCount
            try await reader.controller.breakOff("sidesOnScreen")

            reader.controller.swapEditions()
            try await followUntilReady(reader, withPictures: 0)

            #expect(reader.controller.documentLoadCount == loads)
            #expect(await reader.page(says: Reader.isFirst("ja")))
        }

        // MARK: - Touches

        enum Change: CaseIterable, Sendable {
            case exchange
            case load
        }

        /// The picture takes the touches that begin on it. No finger is down in a test, so of a drag that began before
        /// it, only that it is ended can be seen.
        @Test(arguments: Change.allCases, [BookLayoutMode.scroll, .paged])
        func aBookDoesNotMoveUnderThePicture(_ change: Change, _ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .sideBySide, layout)
            defer { reader.close() }
            try await open(reader)
            let position = try await reader.position()
            let scrollView = try #require(reader.webView).scrollView
            let switches = Switches(of: scrollView.panGestureRecognizer)
            try #require(reader.controller.scrollViewShouldScrollToTop(scrollView))

            switch change {
            case .exchange: try await beginExchange(reader)
            case .load: reader.replaceTheBook()
            }

            try expectAPicture(over: reader)
            #expect(switches.made == [false, true], "the drag of a finger that was down goes on")
            #expect(!reader.controller.scrollViewShouldScrollToTop(scrollView))
            try await followUntilReady(reader, withPictures: 1)
            #expect(scrollView.panGestureRecognizer.isEnabled)
            #expect(reader.controller.scrollViewShouldScrollToTop(scrollView))
            #expect(try await abs(reader.position() - position) <= reader.room(inPoints: 1))
        }

        // MARK: - A page on its way

        enum Successor: CaseIterable, Sendable {
            case exchangedPage
            case newCopyOfTheBook
            case secondCopyRightAfter
            case newCopyRightAfterASwap
            case otherLayout
        }

        /// The menu stays open while a swipe turns the page, so the next change can come before the page is at rest.
        @Test(arguments: Successor.allCases)
        func aPageThatStillSlidesIsShownAtItsPlace(_ successor: Successor) async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            let page = try await readPage(of: reader)
            WebViewThatDrawsItsText.painted = try await leaveBetweenTwoPages(reader)

            switch successor {
            case .exchangedPage: try await beginExchange(reader)
            case .newCopyOfTheBook: reader.replaceTheBook()
            case .secondCopyRightAfter:
                reader.replaceTheBook()
                try #require(pictures(of: reader).isEmpty, "the first load has not waited")
                reader.replaceTheBook()
            case .newCopyRightAfterASwap:
                reader.controller.swapEditions()
                try #require(pictures(of: reader).isEmpty, "the exchange has not waited")
                reader.replaceTheBook()
            case .otherLayout: reader.set { $0.layoutMode = .scroll }
            }
            try await wait { !pictures(of: reader).isEmpty }
            let picture = try pictureImage(of: reader)
            try await followUntilReady(reader, withPictures: 1)

            let expected = if successor == .exchangedPage { try await readPage(of: reader) } else { page.halfFaded() }
            #expect(picture.difference(from: expected) < 0.005)
        }

        /// The web page is held before it can paint the page turned to, and the turn's cover still shows the one before.
        @Test func aLoadJustAfterATurnFadesThePageThatWasOnScreen() async throws {
            let reader = Reader(.interlinear, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            let page = try await readPage(of: reader)
            try await reader.controller.during("pageOnScreen") { [weak reader] in reader?.replaceTheBook() }

            reader.controller.turnToNextPage()
            let cover = try #require(reader.controller.view.subviews.last)
            try #require(cover !== reader.webView)
            try await wait { !pictures(of: reader).isEmpty }
            let fading = try #require(pictures(of: reader).first)
            #expect(cover.isDescendant(of: fading))
            let picture = try pictureImage(of: reader)
            try await followUntilReady(reader, withPictures: 1)

            #expect(picture.difference(from: page.halfFaded()) < 0.005)
        }

        /// Vertical text has its pages from right to left, so the same page has another offset in the document to come.
        @Test func aNewWritingDirectionLeavesThePageThatGoesWhereItIs() async throws {
            let reader = Reader(.oneEdition, .sideBySide, .paged)
            defer { reader.close() }
            reader.controller.selectActiveEdition("ja")
            try await open(reader)
            try #require(try await reader.position() > 0)
            let page = try await readPage(of: reader)

            reader.set { $0.writingDirection = .vertical }
            try await wait { !pictures(of: reader).isEmpty }
            let picture = try pictureImage(of: reader)
            try await followUntilReady(reader, withPictures: 1)

            #expect(picture.difference(from: page.halfFaded()) < 0.005)
            #expect(reader.controller.currentSnapshot.isVertical)
        }

        // MARK: - A second swap

        @Test func aSwapBackBeforeTheWebPageHasAnsweredLaysNoPicture() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            let position = try await reader.position()

            reader.controller.swapEditions()
            reader.controller.swapEditions()
            try await followUntilReady(reader, withPictures: 0)

            #expect(await reader.page(says: Reader.isFirst("en")))
            #expect(try await reader.position() == position)
        }

        @Test func aSwapBackDuringTheExchangePutsThePictureBack() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            let page = try await readPage(of: reader)

            try await beginExchange(reader)
            let exchanged = try pictureImage(of: reader)
            reader.controller.swapEditions()
            // Short beside the hold. On a Mac so slow that the hold is over, the next line finds no picture and fails.
            try await Task.sleep(for: .milliseconds(100))
            let putBack = try pictureImage(of: reader)
            try await followUntilReady(reader, withPictures: 1)

            #expect(exchanged.difference(from: page) > 0.02)
            #expect(putBack.difference(from: page) < 0.002)
            #expect(await reader.page(says: Reader.isFirst("en")))
        }

        // MARK: - What ends an exchange

        @Test func aLoadThatReplacesAnExchangeFadesItsPicture() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            try await beginExchange(reader)
            let picture = try #require(pictures(of: reader).first)
            try #require(!picture.isFading)

            reader.controller.setEditionViewMode(.interlinear)

            #expect(pictures(of: reader) == [picture])
            #expect(picture.isFading)
            try await followUntilReady(reader, withPictures: 1)
        }

        @Test func aFailedExchangeFadesItsPictureUntilThePageHasLoaded() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            let loads = reader.controller.documentLoadCount
            try await reader.controller.breakOff("putFirst")

            reader.controller.swapEditions()
            try await wait { reader.controller.documentLoadCount == loads + 1 }

            #expect(pictures(of: reader).map(\.isFading) == [true])
            try await followUntilReady(reader, withPictures: 1)
        }

        enum Moment: CaseIterable, Sendable {
            case beforeTheAnswer
            case exchange
            case load
            case loadThatWaits
            case loadThatWaitsAndIsReplaced
        }

        /// During a load nothing but the page colour is left to show: the page beneath is hidden or about to go.
        @Test(arguments: Moment.allCases)
        func aNewSizeTakesThePictureDown(_ moment: Moment) async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            switch moment {
            case .beforeTheAnswer:
                reader.controller.swapEditions()
            case .exchange:
                try await beginExchange(reader)
                try #require(pictures(of: reader).count == 1)
            case .load:
                reader.replaceTheBook()
                try #require(pictures(of: reader).count == 1)
            case .loadThatWaits, .loadThatWaitsAndIsReplaced:
                try await leaveBetweenTwoPages(reader)
                reader.replaceTheBook()
                try #require(pictures(of: reader).isEmpty, "the load has not waited")
            }

            reader.resize(to: CGSize(width: 800, height: 1000))
            if moment == .loadThatWaitsAndIsReplaced {
                reader.replaceTheBook()
            }

            #expect(pictures(of: reader).isEmpty)
            try await followUntilReady(reader, withPictures: 0)
            let isSwapped = moment == .beforeTheAnswer || moment == .exchange
            #expect(await reader.page(says: Reader.isFirst(isSwapped ? "ja" : "en")))
        }

        @Test func aThemeChosenDuringTheExchangeIsOnThePageWhenThePictureGoes() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            var hasBegun = false
            try await reader.controller.during("applyStyle") { hasBegun = true }
            try await beginExchange(reader)

            reader.set { $0.theme = .midnight }
            var hadBegun = false
            var ready = 0.0
            try await followUntilReady(reader, withPictures: 1) {
                hadBegun = hasBegun
                ready = Date().timeIntervalSince1970 * 1_000
            }

            // The page answers in the order it is asked, so its colour alone would not tell a style sent too late.
            try #require(hadBegun, "the picture went before the new style was laid out")
            let end = try await reader.number("window.heldUntil")
            #expect(ready >= end, "the picture went \(end - ready) ms before the style pass went on")
            #expect(await reader.page(says: """
            getComputedStyle(document.documentElement).backgroundColor.match(/\\d+/g).slice(0, 3)
              .every(function (part) { return part < 80; })
            """))
        }

        @Test func aReaderThatClosesLeavesNoPicture() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            try await beginExchange(reader)
            try #require(pictures(of: reader).count == 1)

            reader.controller.cleanup()

            #expect(pictures(of: reader).isEmpty)
            // The web page answers after the hold.
            try await Task.sleep(for: .milliseconds(1500))
            #expect(pictures(of: reader).isEmpty)
        }

        /// What a web view without its process shows is no page to keep in view.
        @Test(arguments: [false, true])
        func aLostWebProcessLeavesNoPicture(_ isExchanging: Bool) async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            if isExchanging {
                try await beginExchange(reader)
                try #require(pictures(of: reader).count == 1)
            }

            reader.tellOfALostWebProcess()

            try await followUntilReady(reader, withPictures: 0)
        }

        // MARK: - A load

        enum Load: CaseIterable, Sendable {
            case newCopyOfTheBook
            case otherView
            case swap
        }

        @Test(arguments: Load.allCases)
        func thePageThatLeavesStaysHalfFadedUntilTheNewOneIsThere(_ load: Load) async throws {
            let reader = Reader(.interlinear, .sideBySide, .paged)
            defer { reader.close() }
            try await followUntilReady(reader, withPictures: 0)
            try await open(reader)
            let page = try await readPage(of: reader)
            let loads = reader.controller.documentLoadCount

            switch load {
            case .newCopyOfTheBook: reader.replaceTheBook()
            case .otherView: reader.controller.setEditionViewMode(.oneEdition)
            case .swap: reader.controller.swapEditions()
            }

            try #require(reader.controller.documentLoadCount == loads + 1)
            #expect(pictures(of: reader).map(\.isFading) == [true])
            try expectAPicture(over: reader)
            let leaving = try pictureImage(of: reader)
            try await followUntilReady(reader, withPictures: 1)
            #expect(leaving.difference(from: page.halfFaded()) < 0.005)
        }

        @Test func aPageCannotBeTurnedUnderThePicture() async throws {
            let reader = Reader(.interlinear, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            let position = try await reader.position()

            reader.replaceTheBook()
            try expectAPicture(over: reader)
            let scrollView = try #require(reader.webView).scrollView
            let offset = scrollView.contentOffset
            reader.controller.turnToNextPage()
            // The new document opens at its place either way, so a turn shows only now.
            #expect(scrollView.contentOffset == offset)
            try await finish(reader)

            #expect(try await reader.position() == position)
        }

        @Test func aLoadThatFailsLeavesNoPicture() async throws {
            let reader = Reader(.interlinear, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            let webView = try #require(reader.webView)
            let navigation = RefusedDocument(reader: reader.controller)
            webView.navigationDelegate = navigation

            reader.replaceTheBook()
            try #require(pictures(of: reader).count == 1)
            try await wait { navigation.hasFailed }

            #expect(pictures(of: reader).isEmpty)
            #expect(!reader.controller.isDocumentReadyForTesting)
        }

        /// WebKit reports a load that fails with a part of the document there in another call.
        @Test func aLoadThatFailsAfterItHasBegunLeavesNoPicture() async throws {
            let reader = Reader(.interlinear, .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            let webView = try #require(reader.webView)
            let navigation = BrokenOffDocument(reader: reader.controller) { pictures(of: reader).count }
            webView.navigationDelegate = navigation

            reader.replaceTheBook()
            try await wait { navigation.picturesAfter != nil }

            #expect(navigation.picturesBefore == 1)
            #expect(navigation.picturesAfter == 0)
        }

        /// Stops a document as soon as its first part has come, and reports that as WebKit reports a failure then. The
        /// test's book is so small that the rest of it can be there too, and WebKit would have no failure to report.
        @MainActor
        private final class BrokenOffDocument: NSObject, WKNavigationDelegate {
            private let reader: TaiyakuBookReaderViewController
            private let countPictures: @MainActor () -> Int
            private(set) var picturesBefore: Int?
            private(set) var picturesAfter: Int?

            init(reader: TaiyakuBookReaderViewController, countPictures: @escaping @MainActor () -> Int) {
                self.reader = reader
                self.countPictures = countPictures
            }

            func webView(
                _ webView: WKWebView,
                decidePolicyFor navigationAction: WKNavigationAction,
                decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
            ) {
                reader.webView(webView, decidePolicyFor: navigationAction, decisionHandler: decisionHandler)
            }

            func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
                webView.stopLoading()
                picturesBefore = countPictures()
                reader.webView(webView, didFail: navigation, withError: URLError(.networkConnectionLost))
                picturesAfter = countPictures()
            }
        }

        /// Turns the document away as it comes, and hands everything else on to the reader. A load that is stopped
        /// before it has begun tells nobody that it failed.
        @MainActor
        private final class RefusedDocument: NSObject, WKNavigationDelegate {
            private let reader: TaiyakuBookReaderViewController
            private(set) var hasFailed = false

            init(reader: TaiyakuBookReaderViewController) {
                self.reader = reader
            }

            func webView(
                _ webView: WKWebView,
                decidePolicyFor navigationAction: WKNavigationAction,
                decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
            ) {
                reader.webView(webView, decidePolicyFor: navigationAction, decisionHandler: decisionHandler)
            }

            func webView(
                _ webView: WKWebView,
                decidePolicyFor navigationResponse: WKNavigationResponse,
                decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
            ) {
                decisionHandler(.cancel)
            }

            func webView(
                _ webView: WKWebView,
                didFailProvisionalNavigation navigation: WKNavigation!,
                withError error: any Error
            ) {
                reader.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
                hasFailed = true
            }
        }

        // MARK: - Hidden while it loads

        enum Text: CaseIterable, Sendable {
            case oneEdition
            case vertical
            case compare
            case interlinear

            var mode: BookEditionViewMode {
                switch self {
                case .oneEdition, .vertical: .oneEdition
                case .compare: .compare
                case .interlinear: .interlinear
                }
            }
        }

        private struct Opened: Equatable {
            var pageCount: Int
            var placeAndLength: [Double]
            var offset: CGPoint
        }

        /// A book opened hidden is compared with one that a script of the test keeps in view while it loads.
        @Test(arguments: Text.allCases, [BookLayoutMode.scroll, .paged])
        func aBookHiddenWhileItLoadsOpensAsOneInView(_ text: Text, _ layout: BookLayoutMode) async throws {
            var opened: [[Opened]] = []
            for isInView in [false, true] {
                let reader = Reader(text.mode, .sideBySide, layout)
                defer { reader.close() }
                try #require(reader.webView).configuration.userContentController.addUserScript(
                    Self.whileLoading(isInView: isInView)
                )
                if text == .vertical {
                    reader.controller.selectActiveEdition("ja")
                    reader.set { $0.writingDirection = .vertical }
                }
                try await finish(reader)
                try #require(reader.controller.currentSnapshot.isVertical == (text == .vertical))

                var states = [try await state(of: reader, wasInView: isInView)]
                reader.controller.navigateToBlock(20)
                try await Task.sleep(for: .milliseconds(500))
                states.append(try await state(of: reader, wasInView: isInView))
                reader.replaceTheBook()
                try await finish(reader)
                states.append(try await state(of: reader, wasInView: isInView))
                #expect(states[1] == states[2], "the new copy opened somewhere else")
                #expect(states[0] != states[1])
                opened.append(states)
            }
            #expect(opened[0] == opened[1])
        }

        private static func whileLoading(isInView: Bool) -> WKUserScript {
            let id = TaiyakuBookHTMLGenerator.loadingStyleElementID
            return WKUserScript(
                source: """
                if (\(isInView)) {
                  new MutationObserver(function (_, observer) {
                    var style = document.getElementById('\(id)');
                    if (style) { style.remove(); observer.disconnect(); }
                  }).observe(document, { childList: true, subtree: true });
                }
                document.addEventListener('DOMContentLoaded', function () {
                  window.wasInView = getComputedStyle(document.body).display !== 'none';
                });
                """,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true,
                in: WKContentWorld.world(name: "taiyaku-book-reader")
            )
        }

        private func state(
            of reader: Reader,
            wasInView: Bool,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> Opened {
            let id = TaiyakuBookHTMLGenerator.loadingStyleElementID
            #expect(await reader.page(says: "document.getElementById('\(id)') === null"), sourceLocation: sourceLocation)
            #expect(await reader.page(says: "window.wasInView === \(wasInView)"), sourceLocation: sourceLocation)
            let found = await reader.controller.evaluateBridgeJSForTesting("""
            [window.scrollX, window.scrollY, document.documentElement.scrollWidth, document.documentElement.scrollHeight]
            """)
            return Opened(
                pageCount: reader.controller.currentSnapshot.pageCount,
                placeAndLength: try #require(found as? [NSNumber], sourceLocation: sourceLocation).map(\.doubleValue),
                offset: try #require(reader.webView, sourceLocation: sourceLocation).scrollView.contentOffset
            )
        }

        // MARK: - Helpers

        private func open(_ reader: Reader, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await finish(reader, sourceLocation: sourceLocation)
            reader.controller.navigateToBlock(20)
            try await Task.sleep(for: .milliseconds(500))
        }

        /// Swaps the editions, and returns while the web page is held for a second at the start of the exchange. The
        /// picture has been drawn by then.
        private func beginExchange(
            _ reader: Reader,
            after change: () -> Void = {},
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            var hasBegun = false
            try await reader.controller.during("putFirst") { hasBegun = true }
            change()
            reader.controller.swapEditions()
            try await wait(sourceLocation: sourceLocation) { hasBegun }
            // Short beside the hold. On a Mac so slow that the hold is over, the next line fails.
            try await Task.sleep(for: .milliseconds(100))
            try #require(!reader.controller.isDocumentReadyForTesting, sourceLocation: sourceLocation)
        }

        /// Moves a paged book off its page, as a slide does, and returns where it stands then.
        @discardableResult
        private func leaveBetweenTwoPages(
            _ reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> CGPoint {
            let scrollView = try #require(reader.webView, sourceLocation: sourceLocation).scrollView
            let place = scrollView.contentOffset.x
            // Past the reader's rule that a page which nobody moves stays at its place.
            let delegate = scrollView.delegate
            scrollView.delegate = nil
            scrollView.contentOffset.x -= 0.3 * scrollView.bounds.width
            scrollView.delegate = delegate
            // The web page has to know of it, as it does during a slide.
            try await Task.sleep(for: .milliseconds(300))
            try #require(abs(place - scrollView.contentOffset.x) > 100, sourceLocation: sourceLocation)
            let seen = try await reader.number("window.scrollX")
            try #require(abs(seen - place) > 100, sourceLocation: sourceLocation)
            return scrollView.contentOffset
        }

        /// Reads what text the page shows and where, has the web view draw it from now on, and draws it here.
        private func readPage(
            of reader: Reader,
            lineNumbersInFrontOf numbered: String? = nil,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> Image {
            let webView = try #require(reader.webView, sourceLocation: sourceLocation)
            let found = await reader.controller.evaluateBridgeJSForTesting("""
            (function () {
              var lines = [];
              document.querySelectorAll('p[data-block]').forEach(function (block) {
                var box = block.getBoundingClientRect();
                if (box.right < -innerWidth || box.left > 2 * innerWidth) { return; }
                if (box.bottom < -innerHeight || box.top > 2 * innerHeight) { return; }
                var edition = block.getAttribute('data-edition');
                var range = document.createRange();
                range.selectNodeContents(block);
                Array.from(range.getClientRects()).forEach(function (line) {
                  var x = line.left + scrollX, y = line.top + scrollY;
                  lines.push([edition === 'en' ? 1 : 0, x, y, line.width, line.height]);
                  if (edition === '\(numbered ?? "")') { lines.push([0, x - 22, y, 22, line.height]); }
                });
              });
              return lines;
            })()
            """)
            let lines = try #require(found as? [[NSNumber]], sourceLocation: sourceLocation).map { line in
                let numbers = line.map(\.doubleValue)
                return WebViewThatDrawsItsText.Line(
                    isEnglish: numbers[0] == 1,
                    frame: CGRect(x: numbers[1], y: numbers[2], width: numbers[3], height: numbers[4])
                )
            }
            let color = try #require(reader.controller.view.backgroundColor, sourceLocation: sourceLocation)
            WebViewThatDrawsItsText.lines = lines
            WebViewThatDrawsItsText.color = color
            WebViewThatDrawsItsText.painted = webView.scrollView.contentOffset
            WebViewThatDrawsItsText.paintsBeforeTheLastSnapshot = nil
            object_setClass(webView, WebViewThatDrawsItsText.self)
            let page = try Image(of: WebViewThatDrawsItsText.drawing(of: webView.bounds), background: color)
            // Two blank images would be alike.
            try #require(
                page.share(of: .red, in: .whole) + page.share(of: .blue, in: .whole) > 0.1,
                sourceLocation: sourceLocation
            )
            return page
        }

        private func pictureImage(
            of reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) throws -> Image {
            let picture = try #require(pictures(of: reader).first, sourceLocation: sourceLocation)
            return try Image(of: picture, background: WebViewThatDrawsItsText.color)
        }

        /// Hands out drawings in place of snapshots: English lines red and Japanese ones blue, where the page stood
        /// when it was last painted. Takes the place of a web view's class, so it can have no stored properties.
        private final class WebViewThatDrawsItsText: TaiyakuBookWebView {
            struct Line {
                let isEnglish: Bool
                /// In the document.
                let frame: CGRect
            }

            static var lines: [Line] = []
            static var color = UIColor.white
            static var painted = CGPoint.zero
            static var paints = 0
            static var paintsBeforeTheLastSnapshot: Int?

            static func drawing(of rect: CGRect) -> UIView {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.preferredRange = .standard
                let image = UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
                    color.setFill()
                    context.fill(CGRect(origin: .zero, size: rect.size))
                    for line in lines {
                        let (red, blue): (CGFloat, CGFloat) = line.isEnglish ? (0.8, 0) : (0, 0.8)
                        UIColor(red: red, green: 0, blue: blue, alpha: 1).setFill()
                        context.fill(line.frame.offsetBy(dx: -painted.x - rect.minX, dy: -painted.y - rect.minY))
                    }
                }
                let view = UIView(frame: CGRect(origin: .zero, size: rect.size))
                view.layer.contents = image.cgImage
                return view
            }

            override func snapshotView(afterScreenUpdates afterUpdates: Bool) -> UIView? {
                Self.paintsBeforeTheLastSnapshot = Self.paints
                return Self.drawing(of: bounds)
            }

            override func resizableSnapshotView(
                from rect: CGRect,
                afterScreenUpdates afterUpdates: Bool,
                withCapInsets capInsets: UIEdgeInsets
            ) -> UIView? {
                Self.drawing(of: rect)
            }

            override func takeSnapshot(
                with snapshotConfiguration: WKSnapshotConfiguration?,
                completionHandler: @escaping @MainActor (UIImage?, (any Error)?) -> Void
            ) {
                super.takeSnapshot(with: snapshotConfiguration) { [weak self] image, error in
                    Self.paints += 1
                    if let self { Self.painted = self.scrollView.contentOffset }
                    completionHandler(image, error)
                }
            }
        }

        private func pictures(of reader: Reader) -> [BookEditionPicture] {
            reader.controller.view.subviews.compactMap { $0 as? BookEditionPicture }
        }

        /// A picture over the whole web view, which takes the touches and is not read out.
        private func expectAPicture(over reader: Reader, sourceLocation: SourceLocation = #_sourceLocation) throws {
            let view = try #require(reader.controller.view, sourceLocation: sourceLocation)
            let webView = try #require(reader.webView, sourceLocation: sourceLocation)
            let picture = try #require(pictures(of: reader).first, sourceLocation: sourceLocation)
            #expect(view.subviews.last === picture, sourceLocation: sourceLocation)
            #expect(picture.frame == webView.frame, sourceLocation: sourceLocation)
            #expect(picture.accessibilityElementsHidden, sourceLocation: sourceLocation)
            for x in [6, view.bounds.midX, view.bounds.maxX - 6] {
                let touched = view.hitTest(CGPoint(x: x, y: view.bounds.midY), with: nil)
                #expect(touched?.isDescendant(of: picture) == true, "at \(x)", sourceLocation: sourceLocation)
            }
        }

        /// Notes each time a gesture recogniser is switched off or on.
        @MainActor
        private final class Switches {
            private(set) var made: [Bool] = []
            private var watch: NSKeyValueObservation?

            init(of recognizer: UIGestureRecognizer) {
                watch = recognizer.observe(\.isEnabled, options: [.new]) { [weak self] _, change in
                    let isOn = change.newValue ?? true
                    MainActor.assumeIsolated { self?.made.append(isOn) }
                }
            }
        }

        /// Looks at the reader until it is ready: there are `count` pictures until then, and none from then on.
        ///
        /// - Parameter look: Runs as soon as the reader is ready.
        private func followUntilReady(
            _ reader: Reader,
            withPictures count: Int,
            sourceLocation: SourceLocation = #_sourceLocation,
            thenAtOnce look: () -> Void = {}
        ) async throws {
            var counts: Set<Int> = []
            try await wait(sourceLocation: sourceLocation) {
                guard !reader.controller.isDocumentReadyForTesting else { return true }
                counts.insert(pictures(of: reader).count)
                return false
            }
            look()
            #expect(pictures(of: reader).isEmpty, sourceLocation: sourceLocation)
            #expect(counts == [count], sourceLocation: sourceLocation)
            try await Task.sleep(for: .milliseconds(500))
            #expect(pictures(of: reader).isEmpty, sourceLocation: sourceLocation)
        }

        private func finish(_ reader: Reader, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await wait(sourceLocation: sourceLocation) { reader.controller.isDocumentReadyForTesting }
            // The scroll view can report an older offset for a moment after the page has scrolled.
            try await Task.sleep(for: .milliseconds(500))
        }

        private func wait(
            sourceLocation: SourceLocation = #_sourceLocation,
            for condition: () -> Bool
        ) async throws {
            for _ in 0..<1500 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(condition(), sourceLocation: sourceLocation)
        }

        /// What a view shows, a pixel for each point. Only for views that the app draws by itself.
        @MainActor
        private struct Image {
            enum Color {
                case red
                case blue
            }

            enum Part {
                case left
                case right
                case whole
            }

            private let width: Int
            private let height: Int
            private var bytes: [UInt8]
            private let background: [Int]

            init(of view: UIView, background color: UIColor) throws {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = true
                format.preferredRange = .standard
                let drawn = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { context in
                    view.layer.render(in: context.cgContext)
                }
                let image = try #require(drawn.cgImage)
                width = image.width
                height = image.height
                var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
                try pixels.withUnsafeMutableBytes { buffer in
                    let context = try #require(CGContext(
                        data: buffer.baseAddress,
                        width: image.width,
                        height: image.height,
                        bitsPerComponent: 8,
                        bytesPerRow: image.width * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    ))
                    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                }
                bytes = pixels
                var (red, green, blue): (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
                color.getRed(&red, green: &green, blue: &blue, alpha: nil)
                background = [red, green, blue].map { Int(($0 * 255).rounded()) }
            }

            func share(of wanted: Color, in part: Part) -> Double {
                let columns = switch part {
                case .left: 0..<(width / 2)
                case .right: (width / 2)..<width
                case .whole: 0..<width
                }
                return share(of: wanted, in: columns)
            }

            func share(of wanted: Color, in columns: Range<Int>) -> Double {
                let (sought, other) = wanted == .red ? (0, 2) : (2, 0)
                let count = bytes.withUnsafeBufferPointer { bytes in
                    var count = 0
                    for y in 0..<height {
                        for x in columns {
                            let first = (y * width + x) * 4
                            if bytes[first + sought] > 150, bytes[first + other] < 80, bytes[first + 1] < 80 { count += 1 }
                        }
                    }
                    return count
                }
                return Double(count) / Double(height * columns.count)
            }

            /// The share of pixels that are clearly another colour in `other`.
            func difference(from other: Image) -> Double {
                guard width == other.width, height == other.height else { return 1 }
                let count = bytes.withUnsafeBufferPointer { mine in
                    other.bytes.withUnsafeBufferPointer { others in
                        var count = 0
                        for first in stride(from: 0, to: mine.count, by: 4) {
                            if abs(Int(mine[first]) - Int(others[first])) > 48
                                || abs(Int(mine[first + 1]) - Int(others[first + 1])) > 48
                                || abs(Int(mine[first + 2]) - Int(others[first + 2])) > 48
                            {
                                count += 1
                            }
                        }
                        return count
                    }
                }
                return Double(count) / Double(width * height)
            }

            func halfFaded() -> Image {
                var faded = self
                for index in bytes.indices where index % 4 < 3 {
                    faded.bytes[index] = UInt8((Int(bytes[index]) + background[index % 4]) / 2)
                }
                return faded
            }
        }
    }
}
#endif
