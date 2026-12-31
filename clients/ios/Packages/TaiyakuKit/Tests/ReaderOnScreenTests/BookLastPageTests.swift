#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
import WebKit
@testable import ReaderEngine
@testable import TaiyakuAPI

extension ReaderOnScreenTests {
    /// The place that the reader takes from the last page of a book.
    @Suite
    @MainActor
    struct BookLastPageTests {
        /// How a book ends.
        ///
        /// In the long ones WebKit loses the boxes of the blocks in the last column that holds text, and draws them all
        /// the same (docs/notes.md, "The last page of a book"). A block at the top of that page keeps the width of its
        /// box, or in vertical text the height, so the other endings have something else at the top.
        enum Ending: CaseIterable, Sendable {
            /// The companion's text runs on into the last page, above the next row.
            case longStacked, longSideBySide
            case longAfterAPicture, longAfterAPictureVertical
            case longAfterABreak
            /// Compare editions, whose last rows have text of the companion only.
            case companionOnly
            /// A page picture after the last text.
            case picture, pictureVertical
            /// The last block's margin does not fit below it, and takes a page of its own.
            case blank, blankVertical

            var isLong: Bool {
                switch self {
                case .longStacked, .longSideBySide, .longAfterAPicture, .longAfterAPictureVertical, .longAfterABreak: true
                case .companionOnly, .picture, .pictureVertical, .blank, .blankVertical: false
                }
            }
        }

        enum Turn: CaseIterable, Sendable {
            case tap, swipe
        }

        @Test(arguments: Ending.allCases, Turn.allCases)
        func theLastPageIsReportedAtItsOwnPlace(_ ending: Ending, _ turn: Turn) async throws {
            let reader = Reader(ending)
            defer { reader.close() }
            try await reader.open()

            try await reader.goToTheLastPage(by: turn)

            try await expectTheEnding(ending, of: reader)
            let last = try #require(reader.reports.last)
            #expect(last.isCompleted)
            #expect(try await reader.reportedPlace == reader.placeOfThePage())
            let place = await reader.controller.evaluateBridgeJSForTesting("window.__taiyakuBookBridge.savePlace()")
            #expect((place as? [String: Any])?["isOnPage"] as? Bool == ending.isLong)
        }

        @Test(arguments: Ending.allCases)
        func thePageBeforeIsReportedAtItsOwnPlace(_ ending: Ending) async throws {
            let reader = Reader(ending)
            defer { reader.close() }
            try await reader.open()
            try await reader.goToTheLastPage(by: .tap)

            try await reader.turn(by: .tap, forward: false)

            let last = try #require(reader.reports.last)
            #expect(!last.isCompleted)
            #expect(try await reader.reportedPlace == reader.placeOfThePage())
        }

        @Test(arguments: Ending.allCases)
        func aResizeStaysAtTheLastPage(_ ending: Ending) async throws {
            let reader = Reader(ending)
            defer { reader.close() }
            try await reader.open()
            try await reader.goToTheLastPage(by: .tap)
            let text = try await reader.firstText(of: nil)

            try await reader.resize(byWidth: -40)

            if let text {
                #expect(try await reader.shows(text), "\(text) is not on page \(reader.page) of \(reader.pageCount)")
            } else {
                #expect(reader.page == reader.pageCount - 1, "page \(reader.page) of \(reader.pageCount)")
            }
        }

        /// The place is the last text of the active edition, pages before this one.
        @Test func aResizeStaysAtAPageOfTheCompanion() async throws {
            let reader = Reader(.companionOnly)
            defer { reader.close() }
            try await reader.open()
            try await reader.goToTheLastPage(by: .tap)
            try await reader.turn(by: .tap, forward: false)
            try #require(try await reader.firstText(of: reader.active) == nil)
            let text = try #require(try await reader.firstText(of: nil))

            try await reader.resize(byWidth: -40)

            #expect(try await reader.shows(text), "\(text) is not on page \(reader.page) of \(reader.pageCount)")
        }

        /// A page without text has the place of the text after it, unless it is the last.
        @Test(arguments: [Ending.picture, .pictureVertical])
        func aResizeAtAPictureInTheMiddleDoesNotGoToTheEnd(_ ending: Ending) async throws {
            let reader = Reader(ending, isPictureInTheMiddle: true)
            defer { reader.close() }
            try await reader.open()
            while try await reader.firstText(of: nil) != nil {
                try await reader.turn(by: .tap)
            }
            try #require(await reader.showsAPicture())
            let next = Reader.Place(edition: reader.active, block: Reader.blocksBeforeThePicture, character: 0)

            try await reader.resize(byWidth: -40)

            let showsNext = try await reader.shows(next)
            let showsPicture = await reader.showsAPicture()
            #expect(showsNext || showsPicture, "page \(reader.page) of \(reader.pageCount)")
            #expect(reader.page < reader.pageCount - 1)
        }

        @Test(arguments: [Ending.picture, .pictureVertical, .blank, .blankVertical])
        func aResizeAfterATurnBackFromTheLastPageStaysAtTheText(_ ending: Ending) async throws {
            let reader = Reader(ending)
            defer { reader.close() }
            try await reader.open()
            try await reader.goToTheLastPage(by: .tap)
            try #require(try await reader.firstText(of: nil) == nil)
            try await reader.turn(by: .tap, forward: false)
            let text = try #require(try await reader.firstText(of: nil))

            try await reader.resize(byWidth: -40)

            #expect(try await reader.shows(text), "\(text) is not on page \(reader.page) of \(reader.pageCount)")
        }

        @Test(arguments: [Ending.longStacked, .longSideBySide])
        func aSwapKeepsTheLastPageAndReadsItsPlace(_ ending: Ending) async throws {
            let reader = Reader(ending)
            defer { reader.close() }
            try await reader.open()
            try await reader.goToTheLastPage(by: .tap)
            let text = try #require(try await reader.firstText(of: nil))

            try await reader.swap()

            #expect(try await reader.shows(text), "\(text) is not on page \(reader.page) of \(reader.pageCount)")
            #expect(try await reader.reportedPlace == reader.placeOfThePage())
        }

        /// A block without a box is also one that is hidden.
        @Test(arguments: [(Ending.longAfterAPicture, 9600, 9601), (.picture, 7, 6)])
        func aHiddenBlockIsNoPlace(_ ending: Ending, _ hidden: Int, _ expected: Int) async throws {
            let reader = Reader(ending)
            defer { reader.close() }
            try await reader.open()
            try await reader.goToTheLastPage(by: .tap)

            let place = await reader.controller.evaluateBridgeJSForTesting("""
            document.querySelector('p[data-block="\(hidden)"]').style.display = 'none';
            window.__taiyakuBookBridge.savePlace(\(reader.page))
            """) as? [String: Any]

            #expect(place?["blockIndex"] as? Int == expected)
        }

        /// Without this a book that ends otherwise on another system would prove nothing.
        private func expectTheEnding(
            _ ending: Ending,
            of reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let own = try await reader.firstText(of: reader.active)
            let first = try await reader.firstText(of: nil)
            if ending.isLong {
                let length = try await reader.lengthOfTheColumns()
                try #require(length > 1_048_576, sourceLocation: sourceLocation)
                try #require(own != nil, sourceLocation: sourceLocation)
            } else {
                try #require(own == nil, sourceLocation: sourceLocation)
            }
            switch ending {
            case .longStacked, .longSideBySide, .companionOnly:
                try #require(first != nil && first != own, sourceLocation: sourceLocation)
            case .longAfterAPicture, .longAfterAPictureVertical:
                try #require(try await reader.roomBeforeTheText() > 300, sourceLocation: sourceLocation)
            case .picture, .pictureVertical:
                try #require(await reader.showsAPicture(), sourceLocation: sourceLocation)
            case .longAfterABreak:
                break
            case .blank, .blankVertical:
                try #require(await !reader.showsAPicture(), sourceLocation: sourceLocation)
            }
        }

        @MainActor
        private final class Reader {
            /// A character of the book.
            struct Place: Equatable, CustomStringConvertible {
                let edition: String
                let block: Int
                let character: Int
                var description: String { "\(edition) \(block):\(character)" }
            }

            let controller: TaiyakuBookReaderViewController
            private(set) var reports: [ReadingProgress] = []
            private let blockCounts: [String: Int]
            private let window: UIWindow

            /// Where the picture stands that is not at the end.
            static let blocksBeforeThePicture = 8

            /// `isPictureInTheMiddle` puts the picture of an ending with one before more pages of text.
            init(_ ending: Ending, isPictureInTheMiddle: Bool = false) {
                let isVertical = [.longAfterAPictureVertical, .pictureVertical, .blankVertical].contains(ending)
                let companion: String? = switch ending {
                case .longStacked: "ja"
                case .longSideBySide, .companionOnly: "en"
                default: nil
                }
                let book = Self.book(ending, isPictureInTheMiddle)
                let active = isVertical || companion == "en" ? "ja" : "en"
                blockCounts = book.editions.mapValues(\.blocks.count)
                controller = TaiyakuBookReaderViewController(
                    volumeID: "v1",
                    book: book,
                    editions: Self.editions,
                    activeEditionKey: active,
                    companionEditionKey: companion,
                    isOffline: false,
                    initialLocator: BookLocator(
                        chapterIndex: 0,
                        chapterProgress: 0,
                        bookProgress: 0,
                        blockIndex: max(0, (blockCounts[active] ?? 0) - 25),
                        charOffsetInBlock: 0
                    ),
                    // Large text in wide lines, so that a long book needs fewer blocks.
                    preferences: BookReaderPreferences(
                        fontSize: 34,
                        lineSpacing: 2.2,
                        pageTransition: .instant,
                        twoColumnOnWideScreens: false,
                        editionViewMode: companion == nil ? .oneEdition : .compare
                    ),
                    imageLoader: { _, _, _ in (Self.picture, "image/png") }
                )
                window = UIWindow(frame: CGRect(x: 0, y: 0, width: ending == .longStacked ? 600 : 1024, height: 768))
                controller.onProgressChange = { [weak self] progress, _ in
                    self?.reports.append(progress)
                }
                // The books are made for an iPad's page. An iPhone takes every window for a full screen, which starts the
                // text higher, and gives each one a safe area.
                controller.traitOverrides.userInterfaceIdiom = .pad
                let given = ReaderOnScreenTests.safeArea(ofWindowWith: window.frame)
                controller.additionalSafeAreaInsets = UIEdgeInsets(
                    top: -given.top, left: -given.left, bottom: -given.bottom, right: -given.right
                )
                window.rootViewController = controller
                window.makeKeyAndVisible()
                controller.view.layoutIfNeeded()
            }

            func close() {
                controller.cleanup()
                window.isHidden = true
            }

            var page: Int { controller.currentSnapshot.pageIndex }
            var pageCount: Int { controller.currentSnapshot.pageCount }

            private var scrollView: UIScrollView? {
                controller.view.subviews.lazy.compactMap { $0 as? WKWebView }.first?.scrollView
            }

            func open() async throws {
                for _ in 0..<2400 where !controller.isDocumentReadyForTesting {
                    try await Task.sleep(for: .milliseconds(25))
                }
                try #require(controller.isDocumentReadyForTesting)
                try #require(controller.view.safeAreaInsets == .zero)
                // The scroll view can report an older offset for a moment after the page has scrolled.
                try await Task.sleep(for: .milliseconds(500))
            }

            var active: String { controller.currentSnapshot.activeEditionKey }

            var lastBlock: Place { Place(edition: active, block: (blockCounts[active] ?? 0) - 1, character: 0) }

            var reportedPlace: Place? {
                guard let last = reports.last, let block = last.bookLocator?.blockIndex else { return nil }
                return Place(edition: last.editionKey, block: block, character: last.bookLocator?.charOffsetInBlock ?? 0)
            }

            /// The first text of the active edition on the page. The pages of these books that have none come after the
            /// last of it.
            func placeOfThePage() async throws -> Place {
                try await firstText(of: active) ?? lastBlock
            }

            func goToTheLastPage(by turn: Turn) async throws {
                while page < pageCount - 2 {
                    try await self.turn(by: .tap)
                }
                try await self.turn(by: turn)
                try #require(page == pageCount - 1)
            }

            func turn(by turn: Turn, forward: Bool = true) async throws {
                let count = reports.count
                let target = page + (forward ? 1 : -1)
                switch turn {
                case .tap: forward ? controller.turnToNextPage() : controller.turnToPreviousPage()
                case .swipe: try swipe(toPage: target)
                }
                try await wait { self.reports.count > count }
                try await Task.sleep(for: .milliseconds(200))
                try #require(page == target)
            }

            /// What UIKit says and does when a finger swipes to a page beside this one.
            private func swipe(toPage target: Int) throws {
                let scrollView = try #require(scrollView)
                let isBackwards = controller.currentSnapshot.isVertical != (target < page)
                var offset = scrollView.contentOffset
                offset.x += isBackwards ? -scrollView.bounds.width : scrollView.bounds.width
                controller.scrollViewWillBeginDragging(scrollView)
                controller.scrollViewWillEndDragging(scrollView, withVelocity: .zero, targetContentOffset: &offset)
                scrollView.setContentOffset(offset, animated: false)
                controller.scrollViewDidEndDecelerating(scrollView)
            }

            func resize(byWidth change: CGFloat) async throws {
                _ = await controller.evaluateBridgeJSForTesting("""
                (function () {
                  var applyStyle = window.__taiyakuBookBridge.applyStyle;
                  window.stylePasses = 0;
                  window.__taiyakuBookBridge.applyStyle = function () {
                    window.stylePasses += 1;
                    return applyStyle.apply(this, arguments);
                  };
                })()
                """)
                window.frame.size.width += change
                window.layoutIfNeeded()
                for _ in 0..<200 {
                    if await controller.evaluateBridgeJSForTesting("window.stylePasses") as? Int ?? 0 > 0 { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                try await rest()
                try #require(controller.view.safeAreaInsets == .zero)
            }

            func swap() async throws {
                let count = reports.count
                controller.swapEditions()
                try await wait { self.reports.count > count && self.controller.isDocumentReadyForTesting }
                try await rest()
            }

            /// Until the scroll view and the web page stand at the same page.
            private func rest() async throws {
                for _ in 0..<40 {
                    try await Task.sleep(for: .milliseconds(100))
                    let inThePage = await controller.evaluateBridgeJSForTesting("window.scrollX / window.innerWidth") as? Double
                    let onScreen = scrollView.map { Double($0.contentOffset.x / $0.bounds.width) }
                    guard let inThePage, let onScreen else { continue }
                    let isVertical = controller.currentSnapshot.isVertical
                    let shown = isVertical ? onScreen - Double(pageCount - 1) : onScreen
                    if abs(inThePage - shown) < 0.01, abs(abs(inThePage) - Double(page)) < 0.01 { return }
                }
                Issue.record("The scroll view and the web page do not come to rest at page \(page)")
            }

            private func wait(for condition: () -> Bool) async throws {
                let deadline = ContinuousClock.now + .seconds(30)
                while !condition(), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(1))
                }
                try #require(condition())
            }

            /// How long the columns are, one below the other.
            func lengthOfTheColumns() async throws -> Double {
                let found = await controller.evaluateBridgeJSForTesting("""
                (function () {
                  var style = getComputedStyle(document.body);
                  return style.writingMode === 'vertical-rl'
                    ? window.innerWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight)
                    : window.innerHeight - parseFloat(style.paddingTop) - parseFloat(style.paddingBottom);
                })()
                """)
                return try #require(found as? NSNumber).doubleValue * Double(pageCount)
            }

            /// How far the first line on the page stands from the page's start.
            func roomBeforeTheText() async throws -> Double {
                let place = try #require(try await firstText(of: active))
                let found = await controller.evaluateBridgeJSForTesting("""
                (function () {
                  var all = new Range();
                  all.selectNodeContents(document.querySelector('p[data-block="\(place.block)"]'));
                  var rect = all.getBoundingClientRect();
                  return \(controller.currentSnapshot.isVertical) ? window.innerWidth - rect.right : rect.top;
                })()
                """)
                return try #require(found as? NSNumber).doubleValue
            }

            func showsAPicture() async -> Bool {
                await controller.evaluateBridgeJSForTesting("""
                document.elementFromPoint(window.innerWidth / 2, window.innerHeight / 2).closest('figure') !== null
                """) as? Bool ?? false
            }

            func shows(_ place: Place) async throws -> Bool {
                let found = await controller.evaluateBridgeJSForTesting("""
                (function () {
                  var block = document.querySelector('p[data-edition="\(place.edition)"][data-block="\(place.block)"]');
                  var walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT);
                  var left = \(place.character);
                  var node;
                  while ((node = walker.nextNode()) && left >= node.length) { left -= node.length; }
                  var range = new Range();
                  range.setStart(node, left);
                  range.setEnd(node, left + 1);
                  var rect = range.getClientRects()[0];
                  return rect.left >= -1 && rect.right <= window.innerWidth + 1;
                })()
                """)
                return try #require(found as? Bool)
            }

            /// The first character of the edition, or of either, that is on the page, found by where its letters are.
            func firstText(of edition: String?) async throws -> Place? {
                let found = await controller.evaluateBridgeJSForTesting("""
                (function () {
                  var blocks = Array.from(document.querySelectorAll('p[data-edition]')).filter(function (block) {
                    return \(edition.map { "block.getAttribute('data-edition') === '\($0)'" } ?? "true");
                  }).slice(-60);
                  function isOnPage(rect) {
                    return rect.width > 0 && rect.left >= -1 && rect.right <= window.innerWidth + 1;
                  }
                  for (var i = 0; i < blocks.length; i++) {
                    var walker = document.createTreeWalker(blocks[i], NodeFilter.SHOW_TEXT);
                    var before = 0;
                    var node;
                    while ((node = walker.nextNode())) {
                      var all = new Range();
                      all.selectNodeContents(node);
                      if (Array.from(all.getClientRects()).some(isOnPage)) {
                        for (var at = 0; at < node.length; at++) {
                          var one = new Range();
                          one.setStart(node, at);
                          one.setEnd(node, at + 1);
                          if (Array.from(one.getClientRects()).some(isOnPage)) {
                            return [blocks[i].getAttribute('data-edition'), blocks[i].getAttribute('data-block'), before + at];
                          }
                        }
                      }
                      before += node.length;
                    }
                  }
                  return null;
                })()
                """) as? [Any]
                guard let found else { return nil }
                return Place(
                    edition: try #require(found[0] as? String),
                    block: try #require((found[1] as? String).flatMap(Int.init)),
                    character: try #require(found[2] as? Int)
                )
            }

            /// The sizes hold for text of 34 points and pages of 1024 by 768, or 600 by 768 for stacked rows.
            private static func book(_ ending: Ending, _ isPictureInTheMiddle: Bool) -> TaiyakuBookDocument {
                let pictures = { (block: Int, isFullPage: Bool) in
                    [TaiyakuBookFigure(before: block, image: 0, alt: "", isFullPage: isFullPage, width: 300, height: 300)]
                }
                switch ending {
                case .picture where isPictureInTheMiddle:
                    return book(english: 24, sentences: { _ in 1 }, figures: pictures(blocksBeforeThePicture, true))
                case .pictureVertical where isPictureInTheMiddle:
                    return book(japanese: 24, sentences: { _ in 1 }, figures: pictures(blocksBeforeThePicture, true))
                case .longStacked:
                    return compared(english: 4996, sentences: { _ in 1 }, japanese: 4996, sentences: { _ in 1 })
                case .longSideBySide:
                    return compared(english: 1501, sentences: { $0 < 1500 ? 8 : 1 }, japanese: 1501, sentences: { _ in 1 })
                case .longAfterAPicture:
                    return book(english: 9602, sentences: { _ in 1 }, figures: pictures(9600, false))
                case .longAfterAPictureVertical:
                    return book(japanese: 9902, sentences: { _ in 0 }, figures: pictures(9900, false))
                case .longAfterABreak:
                    return book(english: 9602, sentences: { _ in 1 })
                case .companionOnly:
                    return compared(english: 12, sentences: { _ in 3 }, japanese: 5, sentences: { _ in 3 })
                case .picture:
                    return book(english: 8, sentences: { _ in 1 }, figures: pictures(8, true))
                case .pictureVertical:
                    return book(japanese: 12, sentences: { _ in 1 }, figures: pictures(12, true))
                case .blank:
                    return book(english: 9, sentences: { $0 % 3 == 2 ? 3 : 4 })
                case .blankVertical:
                    return book(japanese: 16, sentences: { $0 % 8 < 2 ? 1 : 0 })
                }
            }

            private static func book(
                english: Int = 1,
                japanese: Int = 1,
                sentences: (Int) -> Int,
                figures: [TaiyakuBookFigure] = []
            ) -> TaiyakuBookDocument {
                TaiyakuBookDocument(
                    title: "Sample",
                    hub: "en",
                    editions: [
                        "en": self.english(english, sentences, figures),
                        "ja": self.japanese(japanese, sentences, figures),
                    ],
                    alignments: []
                )
            }

            private static func compared(
                english: Int,
                sentences ofEnglish: (Int) -> Int,
                japanese: Int,
                sentences ofJapanese: (Int) -> Int
            ) -> TaiyakuBookDocument {
                let links = (0..<english).map { [$0, $0 + 1, min($0, japanese), min($0 + 1, japanese)] }
                return TaiyakuBookDocument(
                    title: "Sample",
                    hub: "en",
                    editions: ["en": self.english(english, ofEnglish, []), "ja": self.japanese(japanese, ofJapanese, [])],
                    alignments: [TaiyakuBookAlignment(to: "ja", links: links, sentences: links, pins: [])]
                )
            }

            private static func english(
                _ count: Int,
                _ sentences: (Int) -> Int,
                _ figures: [TaiyakuBookFigure]
            ) -> TaiyakuBookEdition {
                TaiyakuBookEdition(
                    label: "English",
                    language: "en",
                    blocks: (0..<count).map { index in
                        block("Block \(index).", String(repeating: " Readable prose for the last page.", count: sentences(index)))
                    },
                    documentStarts: [0],
                    figures: figures
                )
            }

            private static func japanese(
                _ count: Int,
                _ sentences: (Int) -> Int,
                _ figures: [TaiyakuBookFigure]
            ) -> TaiyakuBookEdition {
                TaiyakuBookEdition(
                    label: "Japanese",
                    language: "ja",
                    pageProgressionDirection: "rtl",
                    blocks: (0..<count).map { index in
                        block("段落\(index)。", String(repeating: "最後のページを確かめる文章です。", count: sentences(index)))
                    },
                    documentStarts: [0],
                    figures: figures
                )
            }

            private static func block(_ start: String, _ rest: String) -> TaiyakuBookBlock {
                let text = start + rest
                return TaiyakuBookBlock(text: text, heading: false, sentences: [[0, text.utf16.count]])
            }

            private nonisolated static let picture: Data = {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                return UIGraphicsImageRenderer(size: CGSize(width: 300, height: 300), format: format).pngData { context in
                    UIColor.systemTeal.setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 300, height: 300))
                }
            }()

            private static let editions = ["en", "ja"].map { key in
                Edition(
                    id: "v1:\(key)",
                    key: key,
                    label: key,
                    pageCount: 80,
                    isDefault: key == "en",
                    mediaKind: .epub,
                    downloadState: .completed(localPath: "/tmp/\(key).epub", byteSize: 10),
                    volumeID: "v1"
                )
            }
        }
    }
}
#endif
