#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
import WebKit
@testable import ReaderEngine
@testable import TaiyakuAPI

extension ReaderOnScreenTests {
    /// A document asked for while the one before it still loads is the one that gets the reader's place.
    @Suite
    @MainActor
    struct BookOverlappingLoadTests {
        enum Request: CaseIterable, Sendable {
            case swap
            case viewMode
            case newCopyOfTheBook
        }

        @Test(arguments: Request.allCases, [BookLayoutMode.scroll, .paged])
        func theLastDocumentAskedForStandsAtTheReadersPlace(_ request: Request, _ layout: BookLayoutMode) async throws {
            let reader = Reader(request, layout)
            defer { reader.close() }
            try await finishTheFirstDocumentAfterAskingForAnother(reader)
            #expect(!reader.controller.isDocumentReadyForTesting, "the first document was taken for the second")

            try await showTheSecondDocument(reader)

            #expect(await reader.page(says: reader.placeIsOnScreen), "the page does not stand at the reader's place")
            #expect(reader.controller.currentSnapshot.blockIndex == reader.place)
            #expect(reader.saved.allSatisfy { $0 == reader.place }, "saved \(reader.saved)")

            reader.reports.removeAll()
            try reader.turnToNextPage()
            try await wait { !reader.saved.isEmpty }
            #expect(reader.saved.allSatisfy { $0 >= reader.place }, "saved \(reader.saved)")
        }

        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func aTurnBeforeTheNewDocumentIsReadySavesNothing(_ layout: BookLayoutMode) async throws {
            let reader = Reader(.swap, layout)
            defer { reader.close() }
            try await finishTheFirstDocumentAfterAskingForAnother(reader)

            #expect(!reader.controller.isDocumentReadyForTesting, "the turn has to come before the new document is ready")
            reader.controller.turnToNextPage()
            // Longer than a turn's animation, and than the wait for a scroll to come to rest.
            try await Task.sleep(for: .milliseconds(500))

            #expect(reader.saved.isEmpty, "saved \(reader.saved)")
        }

        /// The first document waits for its picture, and WebKit waits for the answer whether it may load the second.
        /// So the first one's "ready" always comes after the second was asked for and before it replaces the first.
        private func finishTheFirstDocumentAfterAskingForAnother(
            _ reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            try await wait(sourceLocation: sourceLocation) { reader.picture.isAskedFor }
            try #require(!reader.controller.isDocumentReadyForTesting, sourceLocation: sourceLocation)

            try reader.holdTheNextDocument()
            reader.askForAnotherDocument()
            try await wait(sourceLocation: sourceLocation) { reader.navigation.isAskedFor }

            reader.picture.release()
            try await wait(for: "document.readyState === 'complete'", in: reader, sourceLocation: sourceLocation)
            // The page says "ready" in the first frame after its load event, so before this one's callback.
            _ = await reader.controller.evaluateBridgeJSForTesting("""
            window.firstDocument = true;
            window.framePassed = false;
            requestAnimationFrame(function () { window.framePassed = true; });
            true
            """)
            try await wait(for: "window.framePassed === true", in: reader, sourceLocation: sourceLocation)
        }

        private func showTheSecondDocument(
            _ reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            reader.navigation.release()
            try await wait(
                for: "!window.firstDocument && document.readyState === 'complete'",
                in: reader,
                sourceLocation: sourceLocation
            )
            try await wait(sourceLocation: sourceLocation) { reader.controller.isDocumentReadyForTesting }
            // The scroll view can report an older offset for a moment after the page has scrolled.
            try await Task.sleep(for: .milliseconds(500))
        }

        private func wait(
            sourceLocation: SourceLocation = #_sourceLocation,
            for condition: () -> Bool
        ) async throws {
            for _ in 0..<600 where !condition() {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(condition(), sourceLocation: sourceLocation)
        }

        private func wait(
            for script: String,
            in reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            for _ in 0..<600 {
                if await reader.page(says: script) { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            Issue.record("the page never said: \(script)", sourceLocation: sourceLocation)
            throw CancellationError()
        }

        /// Keeps the pictures of a document from arriving, and with them its load event.
        @MainActor
        private final class HeldPicture {
            private(set) var isAskedFor = false
            private var isReleased = false
            private var waiting: [CheckedContinuation<Void, Never>] = []

            func arrive() async {
                isAskedFor = true
                guard !isReleased else { return }
                await withCheckedContinuation { waiting.append($0) }
            }

            func release() {
                isReleased = true
                waiting.forEach { $0.resume() }
                waiting = []
            }
        }

        /// Stands before the reader as the web view's delegate and passes a document on only once it is released.
        @MainActor
        private final class HeldNavigation: NSObject, WKNavigationDelegate {
            private let reader: TaiyakuBookReaderViewController
            private var isReleased = false
            private var waiting: [@MainActor () -> Void] = []

            var isAskedFor: Bool { !waiting.isEmpty }

            init(reader: TaiyakuBookReaderViewController) {
                self.reader = reader
            }

            func webView(
                _ webView: WKWebView,
                decidePolicyFor navigationAction: WKNavigationAction,
                decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
            ) {
                let reader = reader
                let answer: @MainActor () -> Void = {
                    reader.webView(webView, decidePolicyFor: navigationAction, decisionHandler: decisionHandler)
                }
                if isReleased {
                    answer()
                } else {
                    waiting.append(answer)
                }
            }

            func release() {
                isReleased = true
                waiting.forEach { $0() }
                waiting = []
            }
        }

        @MainActor
        private final class PageObserver: NSObject, WKScriptMessageHandler {
            private let act: @MainActor () -> Void

            init(_ act: @escaping @MainActor () -> Void) {
                self.act = act
            }

            func userContentController(
                _ userContentController: WKUserContentController,
                didReceive message: WKScriptMessage
            ) {
                act()
            }
        }

        /// Takes the place of a web view's class, so it can have no stored properties of its own.
        private final class WebViewThatLosesAPaint: TaiyakuBookWebView {
            static var hasLostIt = false

            override func takeSnapshot(
                with snapshotConfiguration: WKSnapshotConfiguration?,
                completionHandler: @escaping @MainActor (UIImage?, (any Error)?) -> Void
            ) {
                guard Self.hasLostIt else {
                    Self.hasLostIt = true
                    return
                }
                super.takeSnapshot(with: snapshotConfiguration, completionHandler: completionHandler)
            }
        }

        @MainActor
        private final class Reader {
            /// By default far from the cover, and more than a page before the end.
            let place: Int
            private static let blockCount = 80

            let controller: TaiyakuBookReaderViewController
            let picture: HeldPicture
            let navigation: HeldNavigation
            var reports: [ReadingProgress] = []
            var saved: [Int] { reports.map { $0.bookLocator?.blockIndex ?? -1 } }
            private(set) var stylePassSeenAt: Date?
            private let request: Request
            private let window: UIWindow

            init(_ request: Request, _ layout: BookLayoutMode, place: Int = 60) {
                let picture = HeldPicture()
                self.place = place
                self.request = request
                self.picture = picture
                controller = TaiyakuBookReaderViewController(
                    volumeID: "v1",
                    book: Self.book,
                    editions: Self.editions,
                    activeEditionKey: "en",
                    companionEditionKey: "ja",
                    isOffline: false,
                    initialLocator: BookLocator(
                        chapterIndex: 0,
                        chapterProgress: 0,
                        bookProgress: 0,
                        blockIndex: place,
                        charOffsetInBlock: 0
                    ),
                    preferences: BookReaderPreferences(
                        layoutMode: layout,
                        editionViewMode: request == .swap ? .compare : .oneEdition
                    ),
                    imageLoader: { _, _, _ in
                        await picture.arrive()
                        return nil
                    }
                )
                navigation = HeldNavigation(reader: controller)
                window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
                controller.onProgressChange = { [weak self] progress, _ in
                    self?.reports.append(progress)
                }
                window.rootViewController = controller
                window.makeKeyAndVisible()
                controller.view.layoutIfNeeded()
            }

            /// WebKit raises an exception for a question about a navigation that is never answered.
            func close() {
                navigation.release()
                picture.release()
                for name in ["stylePass", "scrollToBlock", "prepare"] {
                    try? webView().configuration.userContentController.removeScriptMessageHandler(
                        forName: name,
                        contentWorld: Self.bridgeWorld
                    )
                }
                controller.cleanup()
                window.isHidden = true
            }

            func holdTheNextDocument() throws {
                try webView().navigationDelegate = navigation
            }

            /// Runs `act` while the page is held in its first style pass (`holdTheLoadAndCountStylePasses`).
            func duringTheStylePass(_ act: @escaping @MainActor () -> Void) throws {
                let observer = PageObserver { [weak self] in
                    guard let self, stylePassSeenAt == nil else { return }
                    act()
                    stylePassSeenAt = Date()
                }
                try webView().configuration.userContentController.add(
                    observer,
                    contentWorld: Self.bridgeWorld,
                    name: "stylePass"
                )
            }

            /// Runs `act` while the page is held on its way to `block`.
            func duringTheLanding(at block: Int, _ act: @escaping @MainActor () -> Void) async throws {
                try await duringTheCall(of: "scrollToBlock", when: "arguments[0] === \(block)", act)
            }

            /// Runs `act` while the page is held at the start of one of the bridge's functions.
            func duringTheCall(
                of function: String,
                when condition: String = "true",
                _ act: @escaping @MainActor () -> Void
            ) async throws {
                try webView().configuration.userContentController.add(
                    PageObserver(act),
                    contentWorld: Self.bridgeWorld,
                    name: function
                )
                _ = await controller.evaluateBridgeJSForTesting("""
                (function () {
                  var original = window.__taiyakuBookBridge.\(function);
                  window.__taiyakuBookBridge.\(function) = function () {
                    if (\(condition)) {
                      window.webkit.messageHandlers.\(function).postMessage('');
                      var end = Date.now() + 1000;
                      while (Date.now() < end) {}
                    }
                    return original.apply(this, arguments);
                  };
                })();
                true
                """)
            }

            /// Runs `act` once the page has scrolled to a place and the reader waits for the scroll view to follow.
            /// The next state that the reader tells of has to be that of the landing.
            func duringTheNextWaitForTheScrollView(_ act: @escaping @MainActor () -> Void) {
                controller.onStateChange = { [weak self] _ in
                    self?.controller.onStateChange = nil
                    // The wait begins later in this turn of the main queue.
                    DispatchQueue.main.async { act() }
                }
            }

            /// The next paint that the reader waits for never comes, so that this wait lasts until its time is up.
            func loseTheNextPaint() throws {
                WebViewThatLosesAPaint.hasLostIt = false
                object_setClass(try webView(), WebViewThatLosesAPaint.self)
            }

            func scrollView() throws -> UIScrollView {
                try webView().scrollView
            }

            private static let bridgeWorld = WKContentWorld.world(name: "taiyaku-book-reader")

            func turnToNextPage() throws {
                controller.turnToNextPage()
                guard controller.preferences.layoutMode == .scroll else { return }
                // A scroll view animates nothing in the window of a test. The reader reads its place a moment
                // later, so the turn has to have arrived by then.
                let scrollView = try webView().scrollView
                scrollView.contentOffset.y += scrollView.bounds.height * 0.88
            }

            private func webView() throws -> WKWebView {
                func find(in view: UIView) -> WKWebView? {
                    (view as? WKWebView) ?? view.subviews.lazy.compactMap(find(in:)).first
                }
                return try #require(find(in: controller.view))
            }

            func askForAnotherDocument() {
                switch request {
                case .swap:
                    controller.swapEditions()
                case .viewMode:
                    controller.setEditionViewMode(.compare)
                case .newCopyOfTheBook:
                    controller.updateBookDocument(Self.book, editions: Self.editions, isOffline: false)
                }
            }

            func page(says script: String) async -> Bool {
                await controller.evaluateBridgeJSForTesting(script) as? Bool ?? false
            }

            /// Whether the block of the reader's place, in the edition being read, is on screen.
            var placeIsOnScreen: String {
                """
                (function () {
                  var block = document.querySelector(
                    '[data-edition="\(request == .swap ? "ja" : "en")"][data-block="\(place)"]'
                  );
                  if (!block) { return false; }
                  var rect = block.getBoundingClientRect();
                  return rect.right > 0 && rect.left < window.innerWidth
                    && rect.bottom > 0 && rect.top < window.innerHeight;
                })()
                """
            }

            private static let book = TaiyakuBookDocument(
                title: "Sample",
                hub: "en",
                editions: [
                    "en": TaiyakuBookEdition(
                        label: "English",
                        language: "en",
                        blocks: blocks("English block. ", "Readable prose sentence for scrolling checks. "),
                        documentStarts: [0],
                        figures: [TaiyakuBookFigure(before: 0, image: 0, alt: "Cover")]
                    ),
                    "ja": TaiyakuBookEdition(
                        label: "Japanese",
                        language: "ja",
                        blocks: blocks("日本語ブロック。", "対応する本文のスクロール確認用の文章です。"),
                        documentStarts: [0]
                    ),
                ],
                alignments: [
                    TaiyakuBookAlignment(
                        to: "ja",
                        links: (0..<blockCount).map { [$0, $0 + 1, $0, $0 + 1] },
                        sentences: (0..<blockCount).map { [$0, $0 + 1, $0, $0 + 1] }
                    ),
                ]
            )

            private static func blocks(_ start: String, _ sentence: String) -> [TaiyakuBookBlock] {
                (0..<blockCount).map { index in
                    let text = start + String(repeating: sentence, count: 6)
                    return TaiyakuBookBlock(text: text, heading: index == 0, sentences: [[0, text.utf16.count]])
                }
            }

            private static let editions = ["en", "ja"].map { key in
                Edition(
                    id: "v1:\(key)",
                    key: key,
                    label: key,
                    pageCount: blockCount,
                    isDefault: key == "en",
                    mediaKind: .epub,
                    downloadState: .completed(localPath: "/tmp/\(key).epub", byteSize: 10),
                    volumeID: "v1"
                )
            }
        }
    }
}

/// What changes while a document loads is in the page once it is ready, at the same place.
extension ReaderOnScreenTests.BookOverlappingLoadTests {
    enum Setting: CaseIterable, Sendable {
        case readingLine
        case fontSize
    }

    @Test(arguments: Setting.allCases, [BookLayoutMode.scroll, .paged])
    func aSettingChangedDuringTheLoadReachesThePage(_ setting: Setting, _ layout: BookLayoutMode) async throws {
        let reader = Reader(.newCopyOfTheBook, layout)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        let loads = reader.controller.documentLoadCount
        let paddingBefore = try await bodyStyle("paddingBottom", in: reader)

        var preferences = reader.controller.preferences
        switch setting {
        case .readingLine: preferences.showsReadingLine = false
        case .fontSize: preferences.fontSize = 26
        }
        reader.controller.applyPreferences(preferences)
        try await finishTheLoad(reader)

        switch setting {
        case .readingLine:
            let padding = try await bodyStyle("paddingBottom", in: reader)
            #expect(padding < paddingBefore, "before=\(paddingBefore) after=\(padding)")
        case .fontSize:
            #expect(try await bodyStyle("fontSize", in: reader) == 26)
        }
        #expect(reader.controller.documentLoadCount == loads)
        #expect(await reader.page(says: "window.stylePasses === 1"))
        await expectTheReadersPlace(in: reader, layout)
    }

    /// Page n of a paged book stands at n times its width, so a single point counts.
    @Test(arguments: [800, 1023])
    func aSizeChangedDuringTheLoadReachesThePage(_ width: Double) async throws {
        let reader = Reader(.newCopyOfTheBook, .paged)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        let loads = reader.controller.documentLoadCount
        #expect(try await bodyStyle("width", in: reader) == 1024)

        let window = try #require(reader.controller.view.window)
        window.frame.size.width = width
        window.layoutIfNeeded()
        // Longer than the reader waits for a size to settle.
        try await Task.sleep(for: .milliseconds(250))
        #expect(!reader.controller.isDocumentReadyForTesting, "the size has to settle before the document is ready")
        try await finishTheLoad(reader)

        #expect(try await bodyStyle("width", in: reader) == width)
        #expect(reader.controller.documentLoadCount == loads)
        #expect(await reader.page(says: "window.stylePasses === 1"))
        await expectTheReadersPlace(in: reader, .paged)
    }

    @Test(arguments: [BookLayoutMode.scroll, .paged])
    func aSettingChangedBackDuringTheLoadRestylesNothing(_ layout: BookLayoutMode) async throws {
        let reader = Reader(.newCopyOfTheBook, layout)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)

        let preferences = reader.controller.preferences
        var changed = preferences
        changed.fontSize = 26
        reader.controller.applyPreferences(changed)
        reader.controller.applyPreferences(preferences)
        try await finishTheLoad(reader)

        #expect(await reader.page(says: "window.stylePasses === 0"))
        await expectTheReadersPlace(in: reader, layout)
    }

    @Test func aTranslationHiddenDuringTheLoadIsHiddenInThePage() async throws {
        let reader = Reader(.swap, .scroll)
        defer { reader.close() }
        reader.controller.setEditionViewMode(.interlinear)
        try await holdTheLoadAndCountStylePasses(reader)
        let shown = ".taiyaku-interlinear:not([data-hidden=\"1\"])"
        #expect(await reader.page(says: "document.querySelectorAll('\(shown)').length > 0"))

        reader.controller.setHideInterlinearTranslation(true)
        try await finishTheLoad(reader)

        #expect(await reader.page(says: """
        document.querySelectorAll('.taiyaku-interlinear').length > 0 && document.querySelectorAll('\(shown)').length === 0
        """))
        await expectTheReadersPlace(in: reader, .scroll)
    }

    /// The place counts as the end in the layout that the document was asked for with, but not in the new one. In
    /// scroll mode the end begins at 96 percent of the way.
    @Test(arguments: [BookLayoutMode.scroll, .paged])
    func aPlaceNearTheEndIsNotReportedAsTheEnd(_ layout: BookLayoutMode) async throws {
        let reader = Reader(.newCopyOfTheBook, layout, place: layout == .scroll ? 72 : 76)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        setFontSize(34, in: reader)
        try await finishTheLoad(reader)

        #expect(!reader.reports.isEmpty)
        let shares = reader.reports.map { $0.bookLocator?.bookProgress ?? 1 }
        #expect(reader.reports.allSatisfy { !$0.isCompleted } && shares.allSatisfy { $0 < 1 }, "\(shares)")
        await expectTheReadersPlace(in: reader, layout)
    }

    /// Paged only: a scroll view animates nothing in the window of a test, so there a turn asked for goes nowhere.
    @Test(arguments: [false, true])
    func aTurnDuringTheStylePassSavesNoOtherPlace(_ hasSearchHit: Bool) async throws {
        let reader = Reader(.newCopyOfTheBook, .paged)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        if hasSearchHit {
            reader.controller.navigateToSearchHit(searchHit(in: reader))
        }
        setFontSize(34, in: reader)
        try reader.duringTheStylePass { reader.controller.turnToNextPage() }
        try await finishTheLoad(reader)
        try await expectTheStylePassWasSeen(reader)

        #expect(!reader.reports.isEmpty)
        if hasSearchHit {
            // A match saves the text that its page begins with.
            let onScreen = await reader.controller.evaluateBridgeJSForTesting(
                "window.__taiyakuBookBridge.computeAnchor().blockIndex"
            ) as? Int
            #expect(reader.saved.map(Optional.some) == [onScreen], "saved \(reader.saved)")
            #expect(await reader.page(says: standsAt(reader.place, .paged)))
        } else {
            await expectTheReadersPlace(in: reader, .paged)
        }
    }

    @Test(arguments: [BookLayoutMode.scroll, .paged])
    func aJumpDuringTheStylePassWins(_ layout: BookLayoutMode) async throws {
        let reader = Reader(.newCopyOfTheBook, layout)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        setFontSize(34, in: reader)
        try reader.duringTheStylePass { reader.controller.navigateToBlock(20) }
        try await finishTheLoad(reader)
        try await expectTheStylePassWasSeen(reader)

        #expect(await reader.page(says: standsAt(20, layout)))
        #expect(reader.saved == [20])
    }

    enum LateRequest: CaseIterable, Sendable {
        case change
        case jump
        case changeAndJump
    }

    /// Only a paged book's opening waits for the scroll view.
    @Test(arguments: LateRequest.allCases)
    func aRequestDuringTheWaitForTheScrollViewWins(_ request: LateRequest) async throws {
        let reader = Reader(.newCopyOfTheBook, .paged)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        reader.duringTheNextWaitForTheScrollView {
            #expect(!reader.controller.isDocumentReadyForTesting, "the wait was over")
            if request != .jump { setFontSize(34, in: reader) }
            if request != .change { reader.controller.navigateToBlock(20) }
        }
        let place = request == .change ? reader.place : 20
        let fontSize = request == .jump ? reader.controller.preferences.fontSize : 34
        try await finishTheLoad(reader)

        #expect(try await bodyStyle("fontSize", in: reader) == fontSize)
        #expect(await reader.page(says: "window.stylePasses === \(request == .jump ? 0 : 1)"))
        #expect(await reader.page(says: standsAt(place, .paged)))
        #expect(reader.controller.currentSnapshot.blockIndex == place)
        #expect(reader.saved.allSatisfy { $0 == place }, "saved \(reader.saved)")
    }

    /// The page has reached the old place when the document is replaced, and the jump has not begun.
    @Test(arguments: [Request.viewMode, .newCopyOfTheBook], [BookLayoutMode.scroll, .paged])
    func aJumpDuringTheLandingOutlivesTheDocument(_ request: Request, _ layout: BookLayoutMode) async throws {
        let reader = Reader(request, layout)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        let loads = reader.controller.documentLoadCount
        try await reader.duringTheLanding(at: reader.place) {
            reader.controller.navigateToBlock(20)
            reader.duringTheNextWaitForTheScrollView {
                #expect(!reader.controller.isDocumentReadyForTesting, "the wait was over")
                reader.askForAnotherDocument()
            }
        }
        try await finishTheLoad(reader)

        #expect(reader.controller.documentLoadCount == loads + 1)
        #expect(await reader.page(says: standsAt(20, layout)))
        #expect(reader.controller.currentSnapshot.blockIndex == 20)
        #expect(reader.saved.allSatisfy { $0 == 20 }, "saved \(reader.saved)")
    }

    /// The scroll view cannot come to stand at a page of the old width, so waiting for it would take the whole time
    /// that the reader allows, a second.
    @Test func aWidthChangedDuringTheWaitForTheScrollViewEndsIt() async throws {
        let reader = Reader(.newCopyOfTheBook, .paged)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        try reader.duringTheStylePass {}
        let window = try #require(reader.controller.view.window)
        var changedAt: Date?
        reader.duringTheNextWaitForTheScrollView {
            #expect(!reader.controller.isDocumentReadyForTesting, "the wait was over")
            window.frame.size.width = 500
            window.layoutIfNeeded()
            changedAt = Date()
        }
        try await finishTheLoad(reader)
        try await expectTheStylePassWasSeen(reader)

        let wait = try #require(reader.stylePassSeenAt).timeIntervalSince(#require(changedAt))
        #expect(wait < 0.8)
        #expect(try await bodyStyle("width", in: reader) == 500)
        #expect(await reader.page(says: "window.stylePasses === 1"))
        await expectTheReadersPlace(in: reader, .paged)
    }

    /// The page's CSS has the old width all along, so the bridge has to count its pages by that one.
    @Test func aWidthGivenBackWhileThePageIsPreparedKeepsThePlace() async throws {
        let reader = Reader(.newCopyOfTheBook, .paged)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        let window = try #require(reader.controller.view.window)
        window.frame.size.width = 800
        window.layoutIfNeeded()
        var isGivenBack = false
        try await reader.duringTheCall(of: "prepare") {
            window.frame.size.width = 1024
            window.layoutIfNeeded()
            isGivenBack = true
        }
        try await finishTheLoad(reader)

        #expect(isGivenBack)
        #expect(await reader.page(says: "window.stylePasses === 0"))
        await expectTheReadersPlace(in: reader, .paged)
    }

    enum Opening: CaseIterable, Sendable {
        case atAPlaceAfterALateChange
        case atASearchHit
        case atASearchHitAfterALateChange
    }

    /// Paged only: a scroll view animates nothing in the window of a test, so there a turn asked for goes nowhere.
    @Test(arguments: Opening.allCases)
    func aTurnIsTakenAsSoonAsTheReaderIsReady(_ opening: Opening) async throws {
        let reader = Reader(.newCopyOfTheBook, .paged)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        if opening != .atAPlaceAfterALateChange {
            reader.controller.navigateToSearchHit(searchHit(in: reader))
        }
        if opening != .atASearchHit {
            setFontSize(34, in: reader)
        }
        if opening == .atAPlaceAfterALateChange {
            // The first wait is that of the style pass, which then outlasts the opening's.
            try reader.loseTheNextPaint()
        }
        var isUnsettled: Bool?
        reader.controller.onFirstContentReady = {
            isUnsettled = reader.controller.isOffsetUnsettledForTesting
            reader.controller.turnToNextPage()
        }
        try await finishTheLoad(reader)

        #expect(isUnsettled == false)
        let start = "document.querySelector('[data-edition=\"en\"][data-block=\"\(reader.place)\"]').getClientRects()[0].left"
        #expect(
            await reader.page(says: "\(start) < 0 && \(start) >= -window.innerWidth"),
            "the page is not the one after the reader's place"
        )
        let onScreen = await reader.controller.evaluateBridgeJSForTesting(
            "window.__taiyakuBookBridge.computeAnchor().blockIndex"
        ) as? Int
        #expect(reader.saved.count == 2 && reader.saved.last == onScreen, "saved \(reader.saved), on screen \(onScreen ?? -1)")
        let scrollView = try reader.scrollView()
        #expect(scrollView.contentOffset.x.truncatingRemainder(dividingBy: scrollView.bounds.width) == 0)
    }

    /// The jump's own landing is still under way when the document is replaced.
    @Test(arguments: [Request.viewMode, .newCopyOfTheBook])
    func aJumpDuringTheStylePassOutlivesTheDocument(_ request: Request) async throws {
        let reader = Reader(request, .scroll)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        let loads = reader.controller.documentLoadCount
        setFontSize(34, in: reader)
        try reader.duringTheStylePass { reader.controller.navigateToBlock(20) }
        try await reader.duringTheLanding(at: 20) {
            #expect(!reader.controller.isDocumentReadyForTesting, "the landing was over")
            reader.askForAnotherDocument()
        }
        try await finishTheLoad(reader)

        #expect(reader.stylePassSeenAt != nil)
        #expect(reader.controller.documentLoadCount == loads + 1)
        #expect(await reader.page(says: standsAt(20, .scroll)))
        #expect(reader.controller.currentSnapshot.blockIndex == 20)
        #expect(reader.saved.allSatisfy { $0 == 20 }, "saved \(reader.saved)")
    }

    /// A new copy of the book saves nothing by itself.
    @Test(arguments: [false, true])
    func aJumpWhileANewCopyLoadsIsSaved(_ isSearchHit: Bool) async throws {
        let reader = Reader(.newCopyOfTheBook, .scroll)
        defer { reader.close() }
        try await wait { reader.picture.isAskedFor }
        reader.askForAnotherDocument()
        try #require(!reader.controller.isDocumentReadyForTesting)
        if isSearchHit {
            reader.controller.navigateToSearchHit(searchHit(in: reader))
        } else {
            reader.controller.navigateToBlock(20)
        }
        try await finishTheLoad(reader)

        #expect(reader.saved == [reader.controller.currentSnapshot.blockIndex])
        // A match is not put where a jump puts its block.
        #expect(await reader.page(says: isSearchHit ? reader.placeIsOnScreen : standsAt(20, .scroll)))
    }

    enum WayToAnotherEdition: CaseIterable, Sendable {
        case choice
        case back
        case serverPosition
    }

    /// The match is in the Japanese edition, and the reader is back in the English one before the page is there.
    @Test(arguments: WayToAnotherEdition.allCases)
    func aSearchHitStaysInItsEdition(_ way: WayToAnotherEdition) async throws {
        let reader = Reader(.newCopyOfTheBook, .scroll)
        defer { reader.close() }
        try await wait { reader.picture.isAskedFor }
        reader.controller.navigateToSearchHit(searchHit(in: reader, edition: "ja", block: 20))
        try #require(reader.controller.currentSnapshot.activeEditionKey == "ja")
        let place: Int
        switch way {
        case .choice:
            reader.controller.selectActiveEdition("en")
            place = 20
        case .back:
            reader.controller.navigateBack()
            place = reader.place
        case .serverPosition:
            reader.controller.applyReconciledPosition(editionKey: "en", blockIndex: 40, bookProgress: nil)
            place = 40
        }
        try #require(!reader.controller.isDocumentReadyForTesting)
        try await finishTheLoad(reader)

        #expect(reader.controller.currentSnapshot.activeEditionKey == "en")
        #expect(await reader.page(says: "document.querySelector('mark') === null"))
        #expect(!reader.controller.hasActiveSearchHighlightForTesting)
        #expect(await reader.page(says: standsAt(place, .scroll)))
        #expect(reader.controller.currentSnapshot.blockIndex == place)
    }

    @Test(arguments: [BookLayoutMode.scroll, .paged])
    func anAcceptedServerPositionWinsOverAWaitingSearchHit(_ layout: BookLayoutMode) async throws {
        let reader = Reader(.newCopyOfTheBook, layout)
        defer { reader.close() }
        try await wait { reader.picture.isAskedFor }
        reader.controller.navigateToSearchHit(searchHit(in: reader, block: 20))
        reader.controller.applyReconciledPosition(editionKey: "en", blockIndex: 40, bookProgress: nil)
        try #require(!reader.controller.isDocumentReadyForTesting)
        try await finishTheLoad(reader)

        #expect(await reader.page(says: standsAt(40, layout)))
        #expect(await reader.page(says: "document.querySelector('mark') === null"))
        #expect(!reader.controller.hasActiveSearchHighlightForTesting)
        #expect(reader.controller.currentSnapshot.blockIndex == 40)
    }

    @Test func aSliderDragDuringTheStylePassWins() async throws {
        let reader = Reader(.newCopyOfTheBook, .scroll)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        setFontSize(34, in: reader)
        try reader.duringTheStylePass { reader.controller.scrubToBookProgress(0.25) }
        try await finishTheLoad(reader)
        try await expectTheStylePassWasSeen(reader)

        let block = reader.controller.currentSnapshot.blockIndex
        #expect((15...25).contains(block), "block \(block)")
        #expect(await reader.page(says: standsAt(block, .scroll)))
        #expect(reader.saved.last == block, "saved \(reader.saved)")
    }

    enum PlaceAskedForLater: CaseIterable, Sendable {
        case jump
        case searchHit
        case back
        case backToAnotherEdition
        case serverPosition
    }

    @Test(arguments: PlaceAskedForLater.allCases, [BookLayoutMode.scroll, .paged])
    func aPlaceAskedForAfterTheSliderWins(_ later: PlaceAskedForLater, _ layout: BookLayoutMode) async throws {
        for isHeld in [false, true] {
            let reader = Reader(.newCopyOfTheBook, layout)
            defer { reader.close() }
            try await wait { reader.picture.isAskedFor }
            reader.askForAnotherDocument()
            // What there is to go back to.
            if later == .back {
                reader.controller.navigateToBlock(40, recordBackStack: true)
            } else if later == .backToAnotherEdition {
                reader.controller.navigateToSearchHit(searchHit(in: reader, edition: "ja", block: 40))
            }
            if isHeld {
                reader.controller.previewScrubToBookProgress(0.25)
            } else {
                reader.controller.scrubToBookProgress(0.25)
            }
            let place: Int
            switch later {
            case .jump:
                reader.controller.navigateToBlock(40)
                place = 40
            case .searchHit:
                reader.controller.navigateToSearchHit(searchHit(in: reader))
                place = reader.place
            case .back, .backToAnotherEdition:
                reader.controller.navigateBack()
                place = reader.place
            case .serverPosition:
                reader.controller.applyReconciledPosition(editionKey: "en", blockIndex: 40, bookProgress: nil)
                place = 40
            }
            try #require(!reader.controller.isDocumentReadyForTesting)
            try await finishTheLoad(reader)

            #expect(reader.controller.currentSnapshot.activeEditionKey == "en")
            if later == .searchHit {
                // A match is not put where a jump puts its block, and saves the text that its page begins with.
                #expect(await reader.page(says: reader.placeIsOnScreen), "held \(isHeld)")
                #expect(reader.saved == [reader.controller.currentSnapshot.blockIndex])
            } else {
                #expect(await reader.page(says: standsAt(place, layout)), "held \(isHeld)")
                #expect(reader.controller.currentSnapshot.blockIndex == place)
                #expect(reader.saved == (later == .serverPosition ? [] : [place]), "saved \(reader.saved)")
            }
        }
    }

    @Test(arguments: [false, true], [BookLayoutMode.scroll, .paged])
    func theSliderAfterAJumpWins(_ isSearchHit: Bool, _ layout: BookLayoutMode) async throws {
        let reader = Reader(.newCopyOfTheBook, layout)
        defer { reader.close() }
        try await wait { reader.picture.isAskedFor }
        reader.askForAnotherDocument()
        if isSearchHit {
            reader.controller.navigateToSearchHit(searchHit(in: reader))
        } else {
            reader.controller.navigateToBlock(40)
        }
        reader.controller.scrubToBookProgress(0.25)
        try #require(!reader.controller.isDocumentReadyForTesting)
        try await finishTheLoad(reader)

        let block = reader.controller.currentSnapshot.blockIndex
        #expect((15...25).contains(block), "block \(block)")
        #expect(await reader.page(says: standsAt(block, layout)))
        #expect(await reader.page(says: "document.querySelector('mark') === null"))
        #expect(reader.saved == [block], "saved \(reader.saved)")
    }

    /// A swap asks for no place of its own.
    @Test func theSlidersPlaceOutlivesASwap() async throws {
        let reader = Reader(.swap, .scroll)
        defer { reader.close() }
        try await wait { reader.picture.isAskedFor }
        reader.controller.scrubToBookProgress(0.25)
        reader.askForAnotherDocument()
        try #require(!reader.controller.isDocumentReadyForTesting)
        try await finishTheLoad(reader)

        #expect(reader.controller.currentSnapshot.activeEditionKey == "ja")
        let block = reader.controller.currentSnapshot.blockIndex
        #expect((15...25).contains(block), "block \(block)")
        #expect(reader.saved == [block], "saved \(reader.saved)")
    }

    enum ScrollingOpening: CaseIterable, Sendable {
        case farFromTheStart
        case withinAScreenOfTheStart
        case withAnAssistiveTechnology
    }

    /// WebKit sets the scroll view to 0 with the new document's first paint. In a scrolling book that is no scroll of
    /// the reader's, and the web page follows the scroll view there.
    @Test(arguments: ScrollingOpening.allCases)
    func aScrollingBookSetToTheStartBeforeItsFirstPaintOpensAtThePlace(_ opening: ScrollingOpening) async throws {
        let reader = Reader(.newCopyOfTheBook, .scroll, place: opening == .withinAScreenOfTheStart ? 1 : 60)
        defer { reader.close() }
        if opening == .withAnAssistiveTechnology {
            reader.controller.canAssistanceScroll = { true }
        }
        try await holdTheLoadAndCountStylePasses(reader)
        try reader.loseTheNextPaint()
        var waited: TimeInterval?
        var wasReady = false
        reader.duringTheNextWaitForTheScrollView {
            let began = ProcessInfo.processInfo.systemUptime
            // Longer than a turn waits for a paint, and shorter than the second that an opening waits at most.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                MainActor.assumeIsolated {
                    wasReady = reader.controller.isDocumentReadyForTesting
                    waited = ProcessInfo.processInfo.systemUptime - began
                    try? reader.scrollView().contentOffset = .zero
                }
            }
        }
        reader.picture.release()
        try await wait { waited != nil }
        try await finishTheLoad(reader)

        let wait = try #require(waited)
        #expect(!wasReady || wait >= 1, "ready within \(wait) s without a paint")
        let scrollView = try reader.scrollView()
        #expect(scrollView.contentOffset.y > 2)
        #expect((scrollView.contentOffset.y < scrollView.bounds.height) == (opening == .withinAScreenOfTheStart))
        await expectTheReadersPlace(in: reader, .scroll)
    }

    @Test func aSettingChangedDuringTheStylePassReachesThePage() async throws {
        let reader = Reader(.newCopyOfTheBook, .scroll)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        setFontSize(34, in: reader)
        try reader.duringTheStylePass { setFontSize(26, in: reader) }
        try await finishTheLoad(reader)
        try await expectTheStylePassWasSeen(reader)

        #expect(try await bodyStyle("fontSize", in: reader) == 26)
        #expect(await reader.page(says: "window.stylePasses === 2"))
        await expectTheReadersPlace(in: reader, .scroll)
    }

    @Test func aSearchLeftDuringTheStylePassMarksNothing() async throws {
        let reader = Reader(.newCopyOfTheBook, .scroll)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        reader.controller.navigateToSearchHit(searchHit(in: reader))
        setFontSize(34, in: reader)
        try reader.duringTheStylePass { reader.controller.clearSearchHighlight() }
        try await finishTheLoad(reader)
        try await expectTheStylePassWasSeen(reader)

        #expect(await reader.page(says: "document.querySelector('mark') === null"))
        #expect(!reader.controller.hasActiveSearchHighlightForTesting)
        await expectTheReadersPlace(in: reader, .scroll)
    }

    @Test(arguments: [false, true])
    func aPageWhoseScriptsFailIsReadyAllTheSame(_ hasSearchHit: Bool) async throws {
        let reader = Reader(.newCopyOfTheBook, .scroll)
        defer { reader.close() }
        try await holdTheLoadAndCountStylePasses(reader)
        _ = await reader.controller.evaluateBridgeJSForTesting("""
        ['prepare', 'applyStyle', 'scrollToBlock', 'highlightSearchMatch'].forEach(function (name) {
          window.__taiyakuBookBridge[name] = function () { throw new Error(name); };
        });
        true
        """)
        if hasSearchHit {
            reader.controller.navigateToSearchHit(searchHit(in: reader))
        }
        setFontSize(34, in: reader)
        try await finishTheLoad(reader)

        #expect(reader.saved == [reader.place])
    }

    private func setFontSize(_ size: Double, in reader: Reader) {
        var preferences = reader.controller.preferences
        preferences.fontSize = size
        reader.controller.applyPreferences(preferences)
    }

    private func searchHit(in reader: Reader, edition: String = "en", block: Int? = nil) -> TaiyakuBookSearchHit {
        TaiyakuBookSearchHit(
            id: "hit",
            editionKey: edition,
            blockIndex: block ?? reader.place,
            utf16Start: 0,
            utf16End: 7,
            excerpt: "English",
            matchRangeInExcerpt: 0..<7
        )
    }

    /// Without this, what the test does during the pass could have come after it.
    private func expectTheStylePassWasSeen(
        _ reader: Reader,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await wait(for: "Date.now() > window.stylePassEnd", in: reader, sourceLocation: sourceLocation)
        // Longer than a turn's animation, and than the wait for a scroll to come to rest.
        try await Task.sleep(for: .milliseconds(500))
        let end = await reader.controller.evaluateBridgeJSForTesting("window.stylePassEnd") as? Double
        let seen = try #require(reader.stylePassSeenAt, sourceLocation: sourceLocation)
        #expect(seen.timeIntervalSince1970 * 1000 < (end ?? 0), sourceLocation: sourceLocation)
    }

    /// The document waits for its picture. Its text and the bridge are there, so the page can be read.
    private func holdTheLoadAndCountStylePasses(
        _ reader: Reader,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await wait(sourceLocation: sourceLocation) { reader.picture.isAskedFor }
        try await wait(for: "!!window.__taiyakuBookBridge", in: reader, sourceLocation: sourceLocation)
        try #require(!reader.controller.isDocumentReadyForTesting, sourceLocation: sourceLocation)
        _ = await reader.controller.evaluateBridgeJSForTesting("""
        window.stylePasses = 0;
        var applyStyle = window.__taiyakuBookBridge.applyStyle;
        window.__taiyakuBookBridge.applyStyle = function () {
          window.stylePasses += 1;
          var observer = window.webkit.messageHandlers.stylePass;
          if (observer && window.stylePasses === 1) {
            observer.postMessage('');
            window.stylePassEnd = Date.now() + 1000;
            while (Date.now() < window.stylePassEnd) {}
          }
          return applyStyle.apply(this, arguments);
        };
        true
        """)
    }

    private func finishTheLoad(
        _ reader: Reader,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        reader.picture.release()
        try await wait(sourceLocation: sourceLocation) { reader.controller.isDocumentReadyForTesting }
        // The scroll view can report an older offset for a moment after the page has scrolled.
        try await Task.sleep(for: .milliseconds(500))
    }

    private func bodyStyle(
        _ property: String,
        in reader: Reader,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> Double {
        let value = await reader.controller.evaluateBridgeJSForTesting(
            "parseFloat(window.getComputedStyle(document.body).\(property))"
        )
        return try #require((value as? NSNumber)?.doubleValue, sourceLocation: sourceLocation)
    }

    /// Whether the page stands where the reader puts the start of this block of the English edition.
    private func standsAt(_ block: Int, _ layout: BookLayoutMode) -> String {
        let start = "document.querySelector('[data-edition=\"en\"][data-block=\"\(block)\"]').getClientRects()[0]"
        // In scroll mode the reader puts a block 24 points below the top.
        return layout == .scroll
            ? "Math.abs(\(start).top - 24) <= 2"
            : "\(start).left >= 0 && \(start).left < window.innerWidth"
    }

    /// Stricter than `placeIsOnScreen`: a style pass that keeps the end of the block before would still show the
    /// reader's block, further down.
    private func expectTheReadersPlace(
        in reader: Reader,
        _ layout: BookLayoutMode,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        #expect(await reader.page(says: standsAt(reader.place, layout)), "the page has left the reader's place", sourceLocation: sourceLocation)
        #expect(reader.controller.currentSnapshot.blockIndex == reader.place, sourceLocation: sourceLocation)
        #expect(
            reader.saved.allSatisfy { $0 == reader.place },
            "saved \(reader.saved)",
            sourceLocation: sourceLocation
        )
    }
}
#endif
