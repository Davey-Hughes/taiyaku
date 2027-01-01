#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
import WebKit
@testable import ReaderEngine
@testable import TaiyakuAPI

extension ReaderOnScreenTests {
    /// Swapping the editions of a Compare page without a new document.
    @Suite
    @MainActor
    struct BookSwapInPlaceTests {
        enum Columns: CaseIterable, Sendable {
            case sideBySide
            case stacked
        }

        /// A place on the page that a test begins at.
        struct Place: Sendable, CustomStringConvertible {
            let edition: String
            let block: Int
            var character = 0
            var description: String { "\(edition) \(block)" }
        }

        @Test(arguments: Columns.allCases, [BookLayoutMode.scroll, .paged])
        func thePageEqualsAFreshOneTheOtherWayRound(_ columns: Columns, _ layout: BookLayoutMode) async throws {
            let wanted = try await freshDocument(active: "ja", companion: "en", columns, layout)
            let reader = Reader(active: "en", companion: "ja", columns, layout)
            defer { reader.close() }
            try await open(reader)
            let before = try await reader.document()
            let isMarked = await reader.page(says: """
            (function () {
              var bridge = window.__taiyakuBookBridge;
              var lit = bridge.highlightSentencePair('en', 20, 'ja', 19, 20);
              var found = bridge.highlightSearchMatch('en', 12, 0, 7);
              window.getSelection().selectAllChildren(document.querySelector('p[data-edition="ja"]'));
              return lit === 2 && found && !window.getSelection().isCollapsed;
            })()
            """)
            try #require(isMarked, "the page has nothing to clear")

            let answer = try await reader.putFirst("ja", language: "ja")

            #expect(answer["exchanged"] as? Bool == true)
            let after = try await reader.document()
            #expect(after.rows.count == wanted.rows.count)
            for (row, pair) in zip(after.rows, wanted.rows).enumerated() where pair.0 != pair.1 {
                Issue.record("row \(row) is \(pair.0) and not \(pair.1)")
            }
            #expect(after.language == "ja")
            #expect(after.language == wanted.language)
            #expect(after.length == wanted.length)
            #expect(await reader.page(says: "window.getSelection().rangeCount === 0"), "the selection is still there")

            _ = try await reader.putFirst("en", language: "en")
            #expect(try await reader.document() == before)

            _ = try await reader.putFirst("ja", language: nil)
            #expect(await reader.page(says: "!document.documentElement.hasAttribute('lang')"))
        }

        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func sideBySideThePageStaysWhereItIs(_ layout: BookLayoutMode) async throws {
            let reader = Reader(active: "en", companion: "ja", .sideBySide, layout)
            defer { reader.close() }
            try await open(reader)

            for block in [15, 40, 55] {
                try await reader.go(to: Place(edition: "en", block: block))
                let position = try await reader.position()
                for edition in ["ja", "en"] {
                    let answer = try await reader.putFirst(edition, language: edition)
                    #expect(answer["exchanged"] as? Bool == true)
                    #expect(try await reader.position() == position, "\(block), \(edition) first")
                    try await expectAPlaceOnThePage(answer, in: edition, of: reader)
                }
            }
        }

        /// The places begin a page with text of either edition, and the last one is at the end of the book.
        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func stackedTheTextAtTheTopOfThePageStaysOnThePage(_ layout: BookLayoutMode) async throws {
            let reader = Reader(active: "en", companion: "ja", .stacked, layout)
            defer { reader.close() }
            try await open(reader)

            var tops: Set<String> = []
            var hasMoved = false
            for block in [15, 28, 40, 55, 80] {
                for place in [Place(edition: "en", block: block), Place(edition: "ja", block: block - 1)] {
                    _ = try await reader.putFirst("en", language: "en")
                    try await reader.go(to: place)
                    let position = try await reader.position()
                    let top = try await reader.noteTheTextAtTheTop()
                    tops.insert(top.edition)

                    let answer = try await reader.putFirst("ja", language: "ja")

                    #expect(answer["exchanged"] as? Bool == true)
                    let now = try await reader.whereTheNotedTextIs()
                    #expect(now.isOnScreen, "\(place): the text went to \(now.top)")
                    if layout == .scroll, block < 80 {
                        #expect(abs(now.top - top.top) < 1.5, "\(place): from \(top.top) to \(now.top)")
                    }
                    try await expectAPlaceOnThePage(answer, in: "ja", of: reader)
                    if try await reader.position() != position { hasMoved = true }
                }
            }
            #expect(tops == ["en", "ja"], "every page began with the same edition")
            #expect(hasMoved, "the text never left its page, so nothing had to follow it")
        }

        @Test(arguments: Columns.allCases, [BookLayoutMode.scroll, .paged])
        func askedAgainThePageStaysAsItIs(_ columns: Columns, _ layout: BookLayoutMode) async throws {
            let reader = Reader(active: "en", companion: "ja", columns, layout)
            defer { reader.close() }
            try await open(reader)
            _ = try await reader.putFirst("ja", language: "ja")
            try await reader.go(to: Place(edition: "ja", block: 40))
            let position = try await reader.position()
            let document = try await reader.document()

            let answer = try await reader.putFirst("ja", language: "ja")

            #expect(answer["exchanged"] as? Bool == false)
            #expect(try await reader.position() == position)
            #expect(try await reader.document() == document)
            try await expectAPlaceOnThePage(answer, in: "ja", of: reader)
        }

        /// The Japanese edition has nothing for the English blocks 30 to 49, so a page among them shows English only.
        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func aPageWithoutTextOfTheNewEditionIsKept(_ layout: BookLayoutMode) async throws {
            // The next Japanese text, which stands beside the English block 50.
            try await expectThePageIsKept(aScreenOn: 1, from: 40, answering: 30, layout)
        }

        /// Nor has it anything for the last eleven, and with no text to come the answer is the last text before them.
        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func aPageAtTheEndWithoutTextOfTheNewEditionIsKept(_ layout: BookLayoutMode) async throws {
            try await expectThePageIsKept(aScreenOn: -1, from: 80, answering: 49, layout)
        }

        /// Leaves the block without telling the bridge, so that the place it has saved is not on the page. In a
        /// scrolling book the reader may have it saved again by itself, so the pages are the proof.
        private func expectThePageIsKept(
            aScreenOn screens: Int,
            from block: Int,
            answering answered: Int,
            _ layout: BookLayoutMode,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let reader = Reader(active: "en", companion: "ja", .sideBySide, layout, hasGaps: true)
            defer { reader.close() }
            try await open(reader)
            try await reader.go(to: Place(edition: "en", block: block))
            let saved = try await reader.position()
            try await reader.move(byScreens: screens)
            let position = try await reader.position()
            try #require(abs(position - saved) > (layout == .paged ? 0.5 : 200), sourceLocation: sourceLocation)

            let answer = try await reader.putFirst("ja", language: "ja")

            #expect(answer["exchanged"] as? Bool == true, sourceLocation: sourceLocation)
            #expect(answer["isOnPage"] as? Bool == false, sourceLocation: sourceLocation)
            #expect(answer["blockIndex"] as? Int == answered, sourceLocation: sourceLocation)
            try await expectAPlaceOnThePage(answer, in: "ja", of: reader, sourceLocation: sourceLocation)
            #expect(try await reader.position() == position, sourceLocation: sourceLocation)

            try await reader.layOutAnew()
            let now = try await reader.position()
            // A scrolling book puts the line of the place 24 points below the top.
            let allowed = layout == .paged ? 0.01 : 80
            #expect(abs(now - position) < allowed, "from \(position) to \(now)", sourceLocation: sourceLocation)
        }

        /// The top of the screen cuts the last line of a Japanese paragraph, whose start is far above.
        @Test func aCutLastLineIsNotThePlace() async throws {
            let reader = Reader(active: "en", companion: "ja", .sideBySide, .scroll)
            defer { reader.close() }
            try await open(reader)
            try await reader.go(to: Place(edition: "ja", block: 39))
            _ = await reader.controller.evaluateBridgeJSForTesting("""
            var block = document.querySelector('p[data-edition="ja"][data-block="39"]');
            window.scrollBy(0, block.getBoundingClientRect().bottom - 5);
            true
            """)
            try await reader.rest()
            let position = try await reader.position()

            let answer = try await reader.putFirst("ja", language: "ja")

            #expect(answer["blockIndex"] as? Int == 39)
            #expect(answer["isOnPage"] as? Bool == false)
            try await expectAPlaceOnThePage(answer, in: "ja", of: reader)
            #expect(try await reader.position() == position)

            try await reader.layOutAnew()
            let now = try await reader.position()
            #expect(abs(now - position) < 40, "from \(position) to \(now)")
        }

        /// The place of a jump is further down its page, and only text that is larger tells it from the page's start.
        @Test func aCallWithNothingToExchangeLeavesTheSavedPlace() async throws {
            let reader = Reader(active: "en", companion: "ja", .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            var jump: Place?
            for block in 30..<50 {
                let place = Place(edition: "en", block: block, character: 120)
                try await reader.go(to: place)
                let first = try await reader.object("window.__taiyakuBookBridge.computeAnchor()")["blockIndex"] as? Int
                if let first, first <= block - 2 {
                    jump = place
                    break
                }
            }
            let place = try #require(jump, "no block stands far enough down its page")

            let answer = try await reader.putFirst("en", language: "en")
            #expect(answer["exchanged"] as? Bool == false)
            try await reader.layOutAnew(and: "body { font-size: 30px !important; }")

            #expect(await reader.page(says: "parseFloat(getComputedStyle(document.body).fontSize) === 30"))
            #expect(try await reader.shows(place), "the page has left \(place)")
        }

        @Test func aLaterChangeOfStyleKeepsThePage() async throws {
            let reader = Reader(active: "en", companion: "ja", .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)
            try await reader.go(to: Place(edition: "en", block: 15))
            let saved = try await reader.position()
            try await reader.show(page: 9)
            let position = try await reader.position()
            try #require(position != saved)

            _ = try await reader.putFirst("ja", language: "ja")
            try await reader.layOutAnew()

            #expect(try await reader.position() == position)
        }

        /// A page can begin inside a row, whose rectangle then begins on the page before.
        @Test func theSidesAreThoseOfTheColumnsOnEveryPage() async throws {
            let reader = Reader(active: "en", companion: "ja", .sideBySide, .paged)
            defer { reader.close() }
            try await open(reader)

            var beginInsideARow = 0
            for page in 0..<12 {
                try await reader.show(page: page)
                try await expectTheSidesOfTheColumns(in: reader, "page \(page)")
                if await reader.page(says: """
                Array.from(document.querySelectorAll('.taiyaku-row')).some(function (row) {
                  var rect = row.getBoundingClientRect();
                  return rect.left < 0 && rect.right > 0;
                })
                """) { beginInsideARow += 1 }
            }
            #expect(beginInsideARow > 0, "no page began inside a row")
        }

        @Test func theSidesOfAScrollingBookAreThoseOfTheColumns() async throws {
            let reader = Reader(active: "en", companion: "ja", .sideBySide, .scroll)
            defer { reader.close() }
            try await open(reader)
            try await reader.go(to: Place(edition: "en", block: 40))
            try await expectTheSidesOfTheColumns(in: reader, "scrolling")
        }

        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func stackedRowsHaveNoSides(_ layout: BookLayoutMode) async throws {
            let reader = Reader(active: "en", companion: "ja", .stacked, layout)
            defer { reader.close() }
            try await open(reader)
            #expect(await reader.page(says: "window.__taiyakuBookBridge.sidesOnScreen() === null"))
        }

        private func freshDocument(
            active: String,
            companion: String,
            _ columns: Columns,
            _ layout: BookLayoutMode
        ) async throws -> Document {
            let reader = Reader(active: active, companion: companion, columns, layout)
            defer { reader.close() }
            try await open(reader)
            return try await reader.document()
        }

        private func open(_ reader: Reader, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            for _ in 0..<600 where !reader.controller.isDocumentReadyForTesting {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(reader.controller.isDocumentReadyForTesting, sourceLocation: sourceLocation)
            // The scroll view can report an older offset for a moment after the page has scrolled.
            try await Task.sleep(for: .milliseconds(500))
            guard reader.controller.preferences.layoutMode == .paged else { return }
            // Until the reader has turned a page, it brings the book back to the page it opened at. These tests move
            // the book with the bridge.
            reader.controller.turnToNextPage()
            try await Task.sleep(for: .milliseconds(700))
            try #require(try await reader.position() == 1, sourceLocation: sourceLocation)
        }

        /// The two columns are as wide as each other, 24 points apart, and as far from the page's edges.
        private func expectTheSidesOfTheColumns(
            in reader: Reader,
            _ place: String,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let found = try await reader.sidesOnScreen()
            let sides = try #require(found, "\(place)", sourceLocation: sourceLocation)
            try #require(sides.count == 2, sourceLocation: sourceLocation)
            let gap = sides[1].x - sides[0].x - sides[0].width
            let rightMargin = reader.width - sides[1].x - sides[1].width
            #expect(sides[0].x > 0, "\(place)", sourceLocation: sourceLocation)
            #expect(abs(sides[0].width - sides[1].width) < 0.5, "\(place): \(sides)", sourceLocation: sourceLocation)
            #expect(abs(gap - 24) < 0.5, "\(place): \(sides)", sourceLocation: sourceLocation)
            #expect(abs(sides[0].x - rightMargin) < 0.5, "\(place): \(sides)", sourceLocation: sourceLocation)
        }

        /// The answer is the place that the page itself gives, in the edition that is first now, and tells whether that
        /// edition has text on the page.
        private func expectAPlaceOnThePage(
            _ answer: [String: Any],
            in edition: String,
            of reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            #expect(answer["editionKey"] as? String == edition, sourceLocation: sourceLocation)
            let anchor = try await reader.object("window.__taiyakuBookBridge.computeAnchor()")
            for field in ["blockIndex", "charOffsetInBlock", "currentPage", "pageCount"] {
                let found = try #require(answer[field] as? Int, "\(field)", sourceLocation: sourceLocation)
                #expect(found == anchor[field] as? Int, "\(field)", sourceLocation: sourceLocation)
            }
            let isPaged = reader.controller.preferences.layoutMode == .paged
            // Of the first block that is not over yet, a cut line alone does not count.
            let hasText = await reader.page(says: """
            (function () {
              var blocks = document.querySelectorAll('p[data-edition="\(edition)"], h2[data-edition="\(edition)"]');
              var block = Array.from(blocks).find(function (block) {
                var rect = block.getBoundingClientRect();
                return rect.right > 1 && rect.bottom > 1;
              });
              if (!block) { return false; }
              function startOf(rect) { return \(isPaged) ? rect.left : rect.top; }
              var start = startOf(block.getBoundingClientRect());
              var text = new Range();
              text.selectNodeContents(block);
              var lines = Array.from(text.getClientRects()).map(startOf);
              var goesOn = lines[0] < -1 && lines.some(function (line) { return line >= -1; });
              return start < (\(isPaged) ? window.innerWidth : window.innerHeight) - 1 && (start >= -1 || goesOn);
            })()
            """)
            #expect(answer["isOnPage"] as? Bool == hasText, sourceLocation: sourceLocation)
        }

        struct Document: Equatable {
            let language: String?
            /// The marks of each row and of its cells, in their order, with what the cells hold.
            let rows: [String]
            /// How wide or, in a scrolling book, how high it is.
            let length: Double
        }

        struct Side {
            let x: Double
            let width: Double
        }

        @MainActor
        private final class Reader {
            let controller: TaiyakuBookReaderViewController
            let width: Double
            private let layout: BookLayoutMode
            private let window: UIWindow

            init(
                active: String,
                companion: String,
                _ columns: Columns,
                _ layout: BookLayoutMode,
                hasGaps: Bool = false
            ) {
                self.layout = layout
                width = columns == .sideBySide ? 1024 : 600
                controller = TaiyakuBookReaderViewController(
                    volumeID: "v1",
                    book: hasGaps ? Self.bookWithGaps : Self.book,
                    editions: Self.editions,
                    activeEditionKey: active,
                    companionEditionKey: companion,
                    isOffline: false,
                    initialLocator: BookLocator(
                        chapterIndex: 0,
                        chapterProgress: 0,
                        bookProgress: 0,
                        blockIndex: 0,
                        charOffsetInBlock: 0
                    ),
                    preferences: BookReaderPreferences(layoutMode: layout, editionViewMode: .compare),
                    imageLoader: { _, _, _ in nil }
                )
                window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 768))
                window.rootViewController = controller
                window.makeKeyAndVisible()
                controller.view.layoutIfNeeded()
            }

            func close() {
                controller.cleanup()
                window.isHidden = true
            }

            /// In a scrolling book the reader has the bridge save the place a moment after a scroll. It has to have
            /// done so before a test goes on.
            func rest() async throws {
                try await Task.sleep(for: .milliseconds(layout == .paged ? 150 : 400))
            }

            func page(says script: String) async -> Bool {
                await controller.evaluateBridgeJSForTesting(script) as? Bool ?? false
            }

            func object(_ script: String) async throws -> [String: Any] {
                let found = await controller.evaluateBridgeJSForTesting(script)
                return try #require(found as? [String: Any], "\(script)")
            }

            func putFirst(_ edition: String, language: String?) async throws -> [String: Any] {
                let language = language.map { "'\($0)'" } ?? "null"
                let answer = try await object("window.__taiyakuBookBridge.putFirst('\(edition)', \(language))")
                try await rest()
                return answer
            }

            /// Lays the book out for a narrower page and then for its own again, each time with a stylesheet of another
            /// text. What the page has already, the bridge leaves as it is, and then nothing would be laid out.
            func layOutAnew(and more: String = "") async throws {
                let found = try await object("""
                (function () {
                  var style = document.getElementById('\(TaiyakuBookHTMLGenerator.styleElementID)');
                  var css = style.textContent + '\(more)';
                  function declarations(element) {
                    return Object.fromEntries(Array.from(element.style).map(function (name) {
                      return [name, element.style.getPropertyValue(name)];
                    }));
                  }
                  var html = declarations(document.documentElement);
                  var body = declarations(document.body);
                  var figure = document.querySelector('.taiyaku-figure');
                  var figures = figure ? declarations(figure) : {};
                  function apply(name, width, body) {
                    var text = style.firstChild;
                    window.__taiyakuBookBridge.applyStyle(
                      css + ' /* ' + name + ' */', width, undefined, \(layout == .paged), false, true,
                      { html: html, body: body, figures: figures }
                    );
                    return {
                      hasNewText: style.firstChild !== text,
                      rowWidth: parseFloat(getComputedStyle(document.querySelector('.taiyaku-row')).width)
                    };
                  }
                  return {
                    narrower: apply('narrower', 500, Object.assign({}, body, { width: '500px' })),
                    own: apply('own', \(width), body)
                  };
                })()
                """)
                let narrower = try #require(found["narrower"] as? [String: Any])
                let own = try #require(found["own"] as? [String: Any])
                try #require(narrower["hasNewText"] as? Bool == true && own["hasNewText"] as? Bool == true)
                let widths = try [narrower, own].map { try #require($0["rowWidth"] as? NSNumber).doubleValue }
                try #require(widths[0] < widths[1], "the row is \(widths) wide, so the book was not laid out anew")
                try await rest()
            }

            func go(to place: Place) async throws {
                let metrics = try await object(
                    "window.__taiyakuBookBridge.scrollToBlock(\(place.block), \(place.character), "
                        + "{ editionKey: '\(place.edition)' })"
                )
                try await rest()
                let position = try await position()
                try #require(position > 0, "\(place)")
                if layout == .paged {
                    try #require(position == metrics["currentPage"] as? Double, "\(place)")
                }
            }

            func show(page: Int) async throws {
                _ = await controller.evaluateBridgeJSForTesting("window.scrollTo(\(page) * window.innerWidth, 0); true")
                try await rest()
                try #require(try await position() == Double(page))
            }

            /// By whole pages, or by half screens in a scrolling book.
            func move(byScreens screens: Int) async throws {
                if layout == .paged {
                    try await show(page: Int(position()) + screens)
                } else {
                    _ = await controller.evaluateBridgeJSForTesting(
                        "window.scrollBy(0, \(screens) * window.innerHeight / 2); true"
                    )
                    try await rest()
                }
            }

            /// Whether the character of the place is on the page.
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
                  return rect.left >= 0 && rect.right <= window.innerWidth
                    && rect.top >= 0 && rect.bottom <= window.innerHeight;
                })()
                """)
                return try #require(found as? Bool)
            }

            /// The page or, in a scrolling book, the offset.
            func position() async throws -> Double {
                let script = layout == .paged ? "window.scrollX / window.innerWidth" : "window.scrollY"
                let found = await controller.evaluateBridgeJSForTesting(script)
                return try #require(found as? NSNumber).doubleValue
            }

            func document() async throws -> Document {
                let found = try await object("""
                (function () {
                  function marks(element) {
                    return Array.from(element.attributes)
                      .map(function (mark) { return mark.name + '=' + mark.value; }).sort().join(' ');
                  }
                  var root = document.documentElement;
                  return {
                    language: root.getAttribute('lang'),
                    length: \(layout == .paged ? "root.scrollWidth" : "root.scrollHeight"),
                    rows: Array.from(document.querySelectorAll('.taiyaku-row')).map(function (row) {
                      return [marks(row)].concat(Array.from(row.children).map(function (cell) {
                        return marks(cell) + ': ' + cell.innerHTML;
                      })).join(' | ');
                    })
                  };
                })()
                """)
                return Document(
                    language: found["language"] as? String,
                    rows: try #require(found["rows"] as? [String]),
                    length: try #require(found["length"] as? NSNumber).doubleValue
                )
            }

            func sidesOnScreen() async throws -> [Side]? {
                let sides = await controller.evaluateBridgeJSForTesting("window.__taiyakuBookBridge.sidesOnScreen()")
                return try (sides as? [[String: Any]])?.map { side in
                    Side(
                        x: try #require(side["x"] as? NSNumber).doubleValue,
                        width: try #require(side["width"] as? NSNumber).doubleValue
                    )
                }
            }

            /// Notes the first character that is whole on the page, found without the bridge. A line may be cut by up to
            /// a point, as the bridge allows.
            func noteTheTextAtTheTop() async throws -> (edition: String, top: Double) {
                let found = try await object("""
                (function () {
                  window.rectOfText = function (text) {
                    var range = new Range();
                    range.setStart(text.node, text.at);
                    range.setEnd(text.node, text.at + 1);
                    return range.getClientRects()[0];
                  };
                  var blocks = document.querySelectorAll('p[data-block], h2[data-block]');
                  for (var i = 0; i < blocks.length; i++) {
                    var walker = document.createTreeWalker(blocks[i], NodeFilter.SHOW_TEXT);
                    var node;
                    while ((node = walker.nextNode())) {
                      for (var at = 0; at < node.length; at++) {
                        var rect = window.rectOfText({ node: node, at: at });
                        if (rect && rect.left >= -1 && rect.top >= -1) {
                          window.notedText = { node: node, at: at };
                          return { edition: blocks[i].getAttribute('data-edition'), top: rect.top };
                        }
                      }
                    }
                  }
                  return null;
                })()
                """)
                return (
                    try #require(found["edition"] as? String),
                    try #require(found["top"] as? NSNumber).doubleValue
                )
            }

            func whereTheNotedTextIs() async throws -> (isOnScreen: Bool, top: Double) {
                let found = try await object("""
                (function () {
                  var rect = window.rectOfText(window.notedText);
                  return {
                    isOnScreen: rect.left >= -1 && rect.right <= window.innerWidth + 1
                      && rect.top >= -2.5 && rect.bottom <= window.innerHeight,
                    top: rect.top
                  };
                })()
                """)
                return (
                    try #require(found["isOnScreen"] as? Bool),
                    try #require(found["top"] as? NSNumber).doubleValue
                )
            }

            /// English blocks 5 and 6 are one block in Japanese, so the numbers differ from there on. The pin inside
            /// that row marks it only with the Japanese edition first, the other one marks its row both ways.
            private static let book: TaiyakuBookDocument = {
                let before = (0..<5).map { [$0, $0 + 1, $0, $0 + 1] }
                let after = (7..<81).map { [$0, $0 + 1, $0 - 1, $0] }
                return book(links: before + [[5, 7, 5, 6]] + after, pins: [[6, 5], [60, 59]], japaneseBlocks: 80)
            }()

            private static let bookWithGaps: TaiyakuBookDocument = {
                let links = (0..<81).map { english in
                    switch english {
                    case ..<30: [english, english + 1, english, english + 1]
                    case ..<50: [english, english + 1, 30, 30]
                    case ..<70: [english, english + 1, english - 20, english - 19]
                    default: [english, english + 1, 50, 50]
                    }
                }
                return book(links: links, pins: [], japaneseBlocks: 50)
            }()

            private static func book(links: [[Int]], pins: [[Int]], japaneseBlocks: Int) -> TaiyakuBookDocument {
                TaiyakuBookDocument(
                    title: "Sample",
                    hub: "en",
                    editions: [
                        "en": TaiyakuBookEdition(
                            label: "English",
                            language: "en",
                            blocks: (0..<81).map { index in
                                block(index, "English block. ", "Readable prose for swapping checks. ", 6 + index % 5)
                            },
                            documentStarts: [0]
                        ),
                        "ja": TaiyakuBookEdition(
                            label: "Japanese",
                            language: "ja",
                            blocks: (0..<japaneseBlocks).map { index in
                                block(index, "日本語ブロック。", "入れ替えを確かめる文章です。", 3 + index % 4)
                            },
                            documentStarts: [0]
                        ),
                    ],
                    alignments: [
                        TaiyakuBookAlignment(to: "ja", links: links, sentences: links, pins: pins),
                    ]
                )
            }

            private static func block(
                _ index: Int,
                _ start: String,
                _ sentence: String,
                _ count: Int
            ) -> TaiyakuBookBlock {
                let text = start + String(repeating: sentence, count: count)
                return TaiyakuBookBlock(text: text, heading: index == 0, sentences: [[0, text.utf16.count]])
            }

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
