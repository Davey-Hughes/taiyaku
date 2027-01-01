#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
import WebKit
@testable import ReaderEngine
@testable import TaiyakuAPI

extension ReaderOnScreenTests {
    @Suite
    @MainActor
    struct BookRelayoutTests {
        @Test("A book whose last page has an empty column is a whole number of pages wide")
        func anEmptyLastColumnIsPartOfTheBook() async throws {
            let (reader, layout, blockCount, lastPage) = try await Self.openWithAnEmptyLastColumn()
            defer { reader.close() }
            #expect(layout.pageCount == lastPage + 1)
            #expect(layout.readerPageCount == lastPage + 1)
            #expect(abs(layout.contentWidth - (lastPage + 1) * 1024) < 0.5, "content \(layout.contentWidth)")

            reader.controller.navigateToBlock(blockCount - 1, charOffset: reader.lengthOfTheLastBlock - 2)

            let scrollView = try #require(reader.webView).scrollView
            func isOnTheLastPage() -> Bool {
                abs(scrollView.contentOffset.x - lastPage * 1024) < 0.5
                    && Double(reader.controller.currentSnapshot.pageIndex) == lastPage
            }
            // Asked twice, because the page could come there and then move on.
            let isThere = try await reader.comesTrue {
                guard isOnTheLastPage() else { return false }
                try await Task.sleep(for: .milliseconds(500))
                return isOnTheLastPage()
            }
            #expect(
                isThere,
                "at \(scrollView.contentOffset.x), page \(reader.controller.currentSnapshot.pageIndex) of \(lastPage)"
            )
        }

        @Test("A book whose last block has its whole box gets no column after the text")
        func noColumnIsAddedWithoutNeed() async throws {
            let (reader, _, _, _) = try await Self.openWithAnEmptyLastColumn()
            defer { reader.close() }
            // WebKit would lay the whole book out a second time for it.
            #expect(try await !reader.hasColumnAdded())
        }

        @Test("A book whose last block has no height gets a column after the text")
        func aLastBlockWithoutHeightGetsAColumn() async throws {
            let (reader, _, _, _) = try await Self.openWithAnEmptyLastColumn()
            defer { reader.close() }
            // No box can tell whether WebKit has cut off such a block.
            await reader.addABlockWithoutHeight()
            #expect(try await reader.hasColumnAdded())
        }

        @Test("A column added after the text goes when the book no longer needs it")
        func anAddedColumnGoesAgain() async throws {
            let (reader, layout, blockCount, _) = try await Self.openWithAnEmptyLastColumn()
            defer { reader.close() }
            await reader.addABlockWithoutHeight()
            try #require(try await reader.hasColumnAdded())

            // One column a page: a column left over from the wider window would be a blank page.
            reader.resize(toWidth: 672)
            let narrow = try await reader.layout()
            let opened = Reader(Self.makeBook(blockCount: blockCount), .oneEdition, width: 672)
            defer { opened.close() }
            #expect(try await narrow.pageCount == opened.layout().pageCount)
            #expect(try await !reader.hasColumnAdded())

            reader.resize(toWidth: 1024)
            _ = try await reader.layout()
            try #require(try await reader.hasColumnAdded())
            _ = await reader.controller.evaluateBridgeJSForTesting("""
            document.body.querySelector('p:empty').remove();
            window.__taiyakuBookBridge.prepare();
            """)
            #expect(try await !reader.hasColumnAdded())
            #expect(try await reader.layout().pageCount == layout.pageCount)
        }

        @Test("The last blocks of a long book have their boxes when its last page has an empty column")
        func theLastBlocksOfALongBookHaveTheirBoxes() async throws {
            let (reader, layout, blockCount, lastPage) = try await Self.openWithAnEmptyLastColumn(isLong: true)
            defer { reader.close() }
            // The last page begins past the point where WebKit cuts off boxes, so its whole column is affected.
            let length = try await reader.length(ofColumns: lastPage * 2)
            try #require(length > 1_048_576, "\(length) points")

            let lost = (blockCount - 40..<blockCount).filter { index in
                layout.parts["block en \(index)"]?.contains { $0[3] == 0 } ?? true
            }
            #expect(lost.isEmpty)
            #expect(layout.pageCount == lastPage + 1)
        }

        @Test(
            "A long book stays at the end when a resize takes it from two columns to one and back",
            arguments: [BookEditionViewMode.oneEdition, .compare]
        )
        func aResizeStaysAtTheEndOfALongBook(_ mode: BookEditionViewMode) async throws {
            let reader: Reader
            let columnsAPage: Double
            if mode == .oneEdition {
                reader = try await Self.openWithAnEmptyLastColumn(isLong: true).reader
                columnsAPage = 2
            } else {
                reader = Reader(Self.makeLongBook(blockCount: 2000), mode, width: 1024, change: Self.useLargeType)
                columnsAPage = 1
            }
            defer { reader.close() }
            try await reader.rest()
            let lastPage = Double(reader.controller.currentSnapshot.pageCount - 1)
            let length = try await reader.length(ofColumns: lastPage * columnsAPage)
            try #require(length > 1_048_576, "\(length) points")
            try await reader.turnToTheLastPage()

            let block = try await reader.blockOfThePlace()
            try #require(try await reader.shows(block: block), "block \(block) is not on the last page")

            for width in [672.0, 1024] {
                reader.resize(toWidth: width)
                try await reader.rest()
                let page = reader.controller.currentSnapshot.pageIndex
                #expect(try await reader.shows(block: block), "at \(width): block \(block) is not on page \(page)")
                let now = try await reader.blockOfThePlace()
                #expect(try await reader.shows(block: now), "at \(width): block \(now) is not on page \(page)")
            }
        }

        @Test("A last block that runs past the 1,048,576th point of a book's columns has its whole box")
        func aLastBlockAtTheLimitHasItsWholeBox() async throws {
            let reader = Reader(Self.makeBook(blockCount: 14), .oneEdition, width: 1024)
            defer { reader.close() }
            _ = try await reader.layout()
            // A space before the text puts the last block at many places around that point.
            let found = try #require(await reader.controller.evaluateBridgeJSForTesting("""
            (function () {
              var last = document.querySelector('p[data-block="13"]');
              var space = document.body.insertBefore(document.createElement('div'), document.body.firstChild);
              function part() {
                var height = 0;
                Array.from(last.getClientRects()).forEach(function (rect) { height += rect.height; });
                return height / last.offsetHeight;
              }
              var answer = { cut: 0, left: [] };
              for (var height = 1048576 - 8000; height < 1048576; height += 50) {
                var added = document.getElementById('taiyaku-book-col-pad');
                if (added) { added.remove(); }
                space.style.height = height + 'px';
                var before = part();
                var rects = last.getClientRects();
                var left = (rects[rects.length - 1].left + window.scrollX) % window.innerWidth;
                if (before < 0.01 || before > 0.99 || left > window.innerWidth / 2) { continue; }
                answer.cut += 1;
                window.__taiyakuBookBridge.prepare();
                if (part() < 0.99) { answer.left.push(height); }
              }
              return answer;
            })()
            """) as? [String: Any])
            let cut = try #require(found["cut"] as? NSNumber).intValue
            try #require(cut > 0, "WebKit cut no block in two. If it cuts none at all, the added column can go.")
            #expect(found["left"] as? [Double] == [])
        }

        enum BookKind: CaseIterable, Sendable {
            case oneEdition
            case vertical
            case compare

            var mode: BookEditionViewMode { self == .compare ? .compare : .oneEdition }
            /// A Japanese edition alone is vertical.
            var active: String { self == .vertical ? "ja" : "en" }
        }

        @Test(
            "A resized book is laid out as one opened at that size",
            arguments: BookKind.allCases, [BookLayoutMode.paged, .scroll]
        )
        func aResizeLeavesNothingBehind(_ kind: BookKind, _ layoutMode: BookLayoutMode) async throws {
            let book = Self.makeBook(blockCount: 14)
            let sizes = [(1024, 768), (832, 768), (672, 768), (832, 600)].map { CGSize(width: $0.0, height: $0.1) }
            var opened: [Layout] = []
            for size in sizes {
                let reader = Reader(book, kind, layoutMode, size: size)
                defer { reader.close() }
                try await opened.append(reader.layout())
            }

            // Two columns need 760 points, so this crosses from one to two and back, and stays on either side. One step
            // changes the height alone. It begins with one column, because a scrolling Compare has a widest width there
            // that shows only when the window is wider.
            let resized = Reader(book, kind, layoutMode, size: sizes[2])
            defer { resized.close() }
            _ = try await resized.layout()
            for index in [0, 1, 3, 2, 1, 2, 0] {
                resized.resize(to: sizes[index])
                // A window that scrolls has nothing else that tells when the page has its new size.
                _ = try await resized.comesTrue {
                    await resized.layoutForTheWindow()?.differences(from: opened[index]).isEmpty == true
                }
                let differences = try await resized.layout().differences(from: opened[index])
                #expect(differences.isEmpty, "at \(sizes[index]): \(differences.prefix(5))")
            }
        }

        @Test("The cells of a pinned row are as high as the row side by side", arguments: [(20, 1), (1, 20)])
        func thePinnedRowsCellsAreAsHighAsTheRow(english: Int, japanese: Int) async throws {
            let reader = Reader(
                Self.makeRows([(2, 2), (english, japanese), (2, 2)], pinned: 1), .compare, width: 1024
            )
            defer { reader.close() }
            let parts = try await reader.layout().parts
            func height(of part: String) throws -> Double {
                let rects = try #require(parts[part])
                try #require(rects.count == 1, "\(part) runs over a page's end")
                return rects[0][3]
            }
            try #require(try abs(height(of: "block en 1") - height(of: "block ja 1")) > 100)

            // The line beside a pinned row is the border of its first cell.
            let row = try height(of: "row 1")
            #expect(try abs(height(of: "cell 1 en") - row) < 0.5)
            #expect(try abs(height(of: "cell 1 ja") - row) < 0.5)
        }

        @Test("Long rows that a crossing has stacked stand where a book opened at that width has them")
        func longRowsStandRightAfterACrossing() async throws {
            // Two page pictures make both cells of a row nearly as long as a page.
            let book = Self.makeRows(
                (0..<24).map { $0 % 4 == 1 ? (1, 1) : (2 + $0 * 7 % 17, 3 + $0 * 11 % 19) },
                figures: (0..<24).filter { $0 % 4 == 1 }.map(Self.pagePicture)
            )
            let opened = Reader(book, .compare, width: 672)
            defer { opened.close() }
            let wanted = try await opened.layout()
            let reader = Reader(book, .compare, width: 1024)
            defer { reader.close() }
            _ = try await reader.layout()

            reader.resize(toWidth: 672)

            let differences = try await reader.layout().differences(from: wanted)
            #expect(differences.isEmpty, "\(differences.prefix(5))")
        }

        @Test(
            "A sentence lights its match after the window crossed 760 points",
            arguments: [(672.0, 1024.0), (1024, 672)]
        )
        func aSentenceLightsItsMatchAfterACrossing(from: Double, to width: Double) async throws {
            let reader = Reader(Self.makeBook(blockCount: 14), .compare, width: from)
            defer { reader.close() }
            _ = try await reader.layout()
            reader.resize(toWidth: width)
            _ = try await reader.layout()

            // Highlight match lights the selected sentence and stays on for the tap.
            _ = await reader.controller.evaluateBridgeJSForTesting("""
            window.getSelection().selectAllChildren(
              document.querySelector('[data-edition="en"] [data-sentence="1"]')
            )
            """)
            reader.controller.highlightSelectedMatchForTesting()
            let isLit = try await reader.comesTrue { try await reader.litSentences().keys.sorted() == ["en 1", "ja 1"] }
            try #require(isLit)

            let point = try #require(await reader.controller.evaluateBridgeJSForTesting("""
            (function () {
              var line = document.querySelector('[data-edition="ja"] [data-sentence="0"]').getClientRects()[0];
              return [(line.left + line.right) / 2, (line.top + line.bottom) / 2];
            })()
            """) as? [Double])
            let hit = try #require(await reader.controller.evaluateBridgeJSForTesting(
                "window.__taiyakuBookBridge.handleTapAt(\(point[0]), \(point[1]), false)"
            ) as? [String: Any])
            #expect(hit["kind"] as? String == "sentence")
            #expect(hit["edition"] as? String == "ja")
            reader.controller.routeTapPayloadForTesting(hit, at: CGPoint(x: point[0], y: point[1]), timestampMs: 0)

            let isMatched = try await reader.comesTrue {
                try await reader.litSentences().keys.sorted() == ["en 0", "ja 0"]
            }
            #expect(isMatched)
            let lit = try await reader.litSentences()
            let english = try #require(lit["en 0"]), japanese = try #require(lit["ja 0"])
            if width >= 760 {
                #expect(japanese.minX > english.maxX && abs(japanese.minY - english.minY) < 20, "\(lit)")
            } else {
                #expect(japanese.minY >= english.maxY && japanese.minX < width / 2, "\(lit)")
            }
        }

        @Test("The sides are exchanged after a crossing", arguments: [(672.0, 1024.0), (1024, 672)])
        func theSidesAreExchangedAfterACrossing(from: Double, to width: Double) async throws {
            let book = Self.makeBook(blockCount: 14)
            let opened = Reader(book, .compare, active: "ja", width: width)
            defer { opened.close() }
            let wanted = try await opened.layout()

            let reader = Reader(book, .compare, width: from)
            defer { reader.close() }
            _ = try await reader.layout()
            reader.resize(toWidth: width)
            let before = try await reader.layout()
            try #require(!before.differences(from: wanted).isEmpty, "the editions stand alike either way round")

            try await reader.exchangeTheSides(putting: "ja")

            let differences = try await reader.layout().differences(from: wanted)
            #expect(differences.isEmpty, "\(differences.prefix(5))")
            #expect(reader.controller.documentLoadCount == 1)
            let sides = await reader.controller.evaluateBridgeJSForTesting(
                "window.__taiyakuBookBridge.sidesOnScreen()"
            ) as? [[String: Any]]
            #expect(sides?.count == (width >= 760 ? 2 : nil))
        }

        @Test(
            "A resize leaves the stylesheet as it is",
            .enabled(
                if: UIDevice.current.userInterfaceIdiom == .pad,
                "Only on an iPad does the room above the text change with the window's width"
            ),
            arguments: BookKind.allCases
        )
        func aResizeLeavesTheStylesheetAsItIs(_ kind: BookKind) async throws {
            // A window as large as the screen has less room above the text than a smaller one.
            let screen = Self.screenSize
            let reader = Reader(
                Self.makeRows([(2, 2), (4, 6), (3, 3)], figures: [Self.pagePicture(before: 1)]),
                kind,
                .paged,
                size: screen
            )
            defer { reader.close() }
            _ = try await reader.layout()
            let room = try await reader.roomAboveTheText()
            _ = await reader.controller.evaluateBridgeJSForTesting("""
            window.styleText = document.getElementById('\(TaiyakuBookHTMLGenerator.styleElementID)').firstChild;
            true
            """)
            await reader.notePropertiesSet()

            // So little that no iPad comes from one side of 760 points to the other, where Compare has another
            // stylesheet.
            reader.resize(toWidth: screen.width - 8)
            _ = try await reader.layout()
            try #require(try await reader.roomAboveTheText() != room)

            let isTheSameText = await reader.controller.evaluateBridgeJSForTesting("""
            window.styleText !== null && window.styleText
              === document.getElementById('\(TaiyakuBookHTMLGenerator.styleElementID)').firstChild
            """)
            // WebKit restyles every element of the book for a stylesheet that is set anew, also with the same text.
            #expect(isTheSameText as? Bool == true)
            // The height, the margins and the room below the text are the same.
            #expect(try await Set(reader.propertiesSet()) == (
                kind == .vertical
                    ? ["--figure-max-block", "--figure-max-inline", "padding-top", "width"]
                    : ["--figure-max-block", "column-width", "padding-top", "width"]
            ))
        }

        @Test(
            "A picture is as large after a resize as in a book opened at that size",
            arguments: BookKind.allCases, [BookLayoutMode.paged, .scroll]
        )
        func aPictureFollowsThePage(_ kind: BookKind, _ layoutMode: BookLayoutMode) async throws {
            let screen = Self.screenSize
            let sizes = [
                CGSize(width: 832, height: screen.height),
                CGSize(width: 832, height: screen.height - 300),
                CGSize(width: 672, height: screen.height - 300),
                screen,
            ]
            let book = Self.makeRows([(2, 2), (4, 6), (3, 3), (2, 4)], figures: [
                Self.pagePicture(before: 1),
                TaiyakuBookFigure(before: 2, image: 0, alt: "", width: 400, height: 2400),
                TaiyakuBookFigure(before: 3, image: 1, alt: "", width: 2400, height: 400),
                // Without the size in the book only the limits hold it.
                TaiyakuBookFigure(before: 4, image: 0, alt: ""),
            ])
            var opened: [[CGSize]] = []
            for size in sizes {
                let reader = Reader(book, kind, layoutMode, size: size)
                defer { reader.close() }
                let pictures = try await reader.sizesOfThePicturesAtRest()
                try #require(pictures.count == (kind == .compare ? 8 : 4))
                let tall = pictures.filter { $0.height > $0.width }
                try #require(tall.count == (kind == .compare ? 6 : 3))
                let room = try await reader.heightForText()
                #expect(
                    tall.enumerated().allSatisfy { index, picture in
                        // A paged vertical book lets a picture be as high as its lines when the book has its size.
                        let isAsHighAsTheLines = kind == .vertical && layoutMode == .paged && index < 2
                        return abs(picture.height - (isAsHighAsTheLines ? room : room - 16)) < 0.5
                    },
                    "\(tall), \(room) for the text"
                )
                try #require(!opened.contains(pictures), "the pictures are as large as at another size")
                opened.append(pictures)
            }

            let resized = Reader(book, kind, layoutMode, size: screen)
            defer { resized.close() }
            _ = try await resized.sizesOfThePicturesAtRest()
            // The window is wide again between the narrow size and the screen's. On an iPhone both are narrow, and a
            // paged Compare that goes straight from one to the other can break a tall picture over two pages (O1091).
            for index in [0, 1, 2, 1, 3] {
                let size = sizes[index], wanted = opened[index]
                resized.resize(to: size)
                // A window that scrolls has nothing else that tells when the page has its new limits.
                _ = try await resized.comesTrue { try await Self.areAlike(resized.sizesOfThePictures(), wanted) }
                let pictures = try await resized.sizesOfThePicturesAtRest()
                #expect(Self.areAlike(pictures, wanted), "at \(size): \(pictures), not \(wanted)")
            }

            guard kind == .compare else { return }
            // The figures stay in the document when the sides are exchanged, and change their cells.
            let smaller = sizes[1]
            let exchanged = Reader(book, kind, layoutMode, active: "ja", size: smaller)
            defer { exchanged.close() }
            let wanted = try await exchanged.sizesOfThePicturesAtRest()
            try await resized.exchangeTheSides(putting: "ja")
            resized.resize(to: smaller)
            _ = try await resized.comesTrue { try await Self.areAlike(resized.sizesOfThePictures(), wanted) }
            let pictures = try await resized.sizesOfThePicturesAtRest()
            #expect(Self.areAlike(pictures, wanted), "\(pictures), not \(wanted)")
            #expect(resized.controller.documentLoadCount == 1)
        }

        private static var screenSize: CGSize { UIWindow().screen.bounds.size }

        private static func areAlike(_ sizes: [CGSize], _ others: [CGSize]) -> Bool {
            sizes.count == others.count && zip(sizes, others).allSatisfy { size, other in
                abs(size.width - other.width) < 0.5 && abs(size.height - other.height) < 0.5
            }
        }

        @Test("A page gets what the next one has, and loses what the next one has not")
        func thePageGetsAndLosesWhatDiffers() async throws {
            let book = Self.makeRows([(2, 2), (3, 3)], figures: [Self.pagePicture(before: 1)])
            let reader = Reader(book, .compare, width: 1024)
            defer { reader.close() }
            _ = try await reader.layout()
            await reader.notePropertiesSet()

            func apply(_ geometry: String) async throws -> [String: String] {
                try #require(await reader.controller.evaluateBridgeJSForTesting("""
                (function () {
                  window.__taiyakuBookBridge.applyStyle(
                    document.getElementById('\(TaiyakuBookHTMLGenerator.styleElementID)').textContent,
                    undefined, undefined, true, false, true\(geometry)
                  );
                  return {
                    html: document.documentElement.getAttribute('style'),
                    body: document.body.getAttribute('style'),
                    figure: document.querySelector('.taiyaku-figure').getAttribute('style')
                  };
                })()
                """) as? [String: String])
            }

            // Without a geometry the page keeps its own.
            let kept = try await apply("")
            #expect(kept["html"]?.hasPrefix("height: ") == true)
            #expect(kept["body"]?.contains("column-gap: ") == true)
            #expect(kept["figure"]?.hasPrefix("--figure-max-block: ") == true)
            #expect(try await reader.propertiesSet() == [])

            let next = ", { html: {}, body: { width: '900.00px' }, figures: { '--figure-max-block': '700.00px' } }"
            let styles = [
                "html": "", "body": "width: 900px !important;", "figure": "--figure-max-block: 700.00px !important;",
            ]
            #expect(try await apply(next) == styles)
            // Each side has the figure.
            #expect(try await reader.propertiesSet() == ["--figure-max-block", "--figure-max-block", "width"])
            // WebKit restyles an element for a declaration that is set again, also with the same value.
            #expect(try await apply(next) == styles)
            #expect(try await reader.propertiesSet() == [])

            let last = try await apply(", { html: { height: '700px' }, body: { width: '900px' }, figures: {} }")
            #expect(last == ["html": "height: 700px !important;", "body": "width: 900px !important;", "figure": ""])
            #expect(try await reader.propertiesSet() == ["height"])
        }

        @Test("A change of margins reaches the page", arguments: [false, true])
        func aChangeOfMarginsReachesThePage(isLoading: Bool) async throws {
            try await Self.expectToReachThePage(isLoading: isLoading) { $0.marginSize = .wide }
        }

        @Test("A change of the two-column setting reaches the page", arguments: [false, true])
        func aChangeOfTheTwoColumnSettingReachesThePage(isLoading: Bool) async throws {
            try await Self.expectToReachThePage(isLoading: isLoading) { $0.twoColumnOnWideScreens = false }
        }

        /// The page has to look like that of a book opened with the setting. While it loads, the document has been made
        /// without it.
        private static func expectToReachThePage(
            isLoading: Bool,
            change: (inout BookReaderPreferences) -> Void,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let book = makeBook(blockCount: 14)
            let opened = Reader(book, .oneEdition, width: 1024, change: change)
            defer { opened.close() }
            let wanted = try await opened.layout(sourceLocation: sourceLocation)

            let reader = Reader(book, .oneEdition, width: 1024)
            defer { reader.close() }
            if !isLoading {
                let before = try await reader.layout(sourceLocation: sourceLocation)
                try #require(!before.differences(from: wanted).isEmpty, sourceLocation: sourceLocation)
            }
            // Asked often, because the load has to be under way still.
            let hasBegun = try await reader.comesTrue(every: .milliseconds(1)) {
                reader.controller.documentLoadCount > 0
            }
            try #require(hasBegun, sourceLocation: sourceLocation)
            try #require(reader.controller.isDocumentReadyForTesting != isLoading, sourceLocation: sourceLocation)
            var preferences = reader.controller.preferences
            change(&preferences)
            reader.controller.applyPreferences(preferences)

            let differences = try await reader.layout(sourceLocation: sourceLocation).differences(from: wanted)
            #expect(differences.isEmpty, "\(differences.prefix(5))", sourceLocation: sourceLocation)
            #expect(reader.controller.documentLoadCount == 1, sourceLocation: sourceLocation)
        }

        /// Where everything in a book stands, in points from the book's start.
        struct Layout: Equatable {
            var pageCount: Double
            var readerPageCount: Double
            var contentWidth: Double
            /// The rectangles of each block, of the lines of its text, of each row, of each cell and of each picture:
            /// left, top, width and height.
            var parts: [String: [[Double]]]

            func differences(from other: Layout) -> [String] {
                var found: [String] = []
                for (name, now, before) in [
                    ("pages", pageCount, other.pageCount),
                    ("the reader's pages", readerPageCount, other.readerPageCount),
                    ("content width", contentWidth, other.contentWidth),
                ] where abs(now - before) > 0.5 {
                    found.append("\(name) \(now), not \(before)")
                }
                for name in Set(parts.keys).union(other.parts.keys).sorted() {
                    let now = parts[name] ?? [], before = other.parts[name] ?? []
                    let isSame = now.count == before.count && zip(now, before).allSatisfy { rect, old in
                        zip(rect, old).allSatisfy { abs($0 - $1) <= 0.5 }
                    }
                    if !isSame { found.append("\(name) \(now), not \(before)") }
                }
                return found
            }
        }

        /// By the image's index. The first is higher than any page and narrow, so that the page's height limits it. The
        /// second is wider than any page and low.
        static let pictures: [Data] = [CGSize(width: 400, height: 2400), CGSize(width: 2400, height: 400)].map { size in
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
                UIColor.gray.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
        }

        static func pagePicture(before block: Int) -> TaiyakuBookFigure {
            TaiyakuBookFigure(before: block, image: 0, alt: "", isFullPage: true)
        }

        @MainActor
        final class Reader {
            let controller: TaiyakuBookReaderViewController
            /// How many characters the last block of the English edition has.
            let lengthOfTheLastBlock: Int
            private let window: UIWindow

            init(
                _ book: TaiyakuBookDocument,
                _ mode: BookEditionViewMode,
                active: String = "en",
                width: Double,
                height: Double = 768,
                change: (inout BookReaderPreferences) -> Void = { _ in }
            ) {
                var preferences = BookReaderPreferences(layoutMode: .paged, editionViewMode: mode)
                change(&preferences)
                lengthOfTheLastBlock = book.editions["en"]?.blocks.last?.text.utf16.count ?? 0
                let editions = book.editions.keys.sorted().map { key in
                    Edition(
                        id: "v1:\(key)",
                        key: key,
                        label: key,
                        pageCount: book.editions[key]?.blocks.count ?? 0,
                        isDefault: key == "en",
                        mediaKind: .epub,
                        downloadState: .completed(localPath: "/tmp/\(key).epub", byteSize: 10),
                        volumeID: "v1"
                    )
                }
                controller = TaiyakuBookReaderViewController(
                    volumeID: "v1",
                    book: book,
                    editions: editions,
                    activeEditionKey: active,
                    companionEditionKey: mode == .oneEdition ? nil : (active == "en" ? "ja" : "en"),
                    isOffline: false,
                    initialLocator: nil,
                    preferences: preferences,
                    imageLoader: { [pictures = BookRelayoutTests.pictures] _, index, _ in (pictures[index], "image/png") }
                )
                window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: height))
                window.rootViewController = controller
                window.makeKeyAndVisible()
                controller.view.layoutIfNeeded()
            }

            /// Shows the kind's edition unless another one is named.
            convenience init(
                _ book: TaiyakuBookDocument,
                _ kind: BookKind,
                _ layoutMode: BookLayoutMode,
                active: String? = nil,
                size: CGSize
            ) {
                self.init(
                    book, kind.mode, active: active ?? kind.active, width: size.width, height: size.height
                ) { $0.layoutMode = layoutMode }
            }

            func close() {
                controller.cleanup()
                window.isHidden = true
            }

            var webView: WKWebView? {
                controller.view.subviews.lazy.compactMap { $0 as? WKWebView }.first
            }

            func resize(toWidth width: Double) {
                resize(to: CGSize(width: width, height: window.frame.height))
            }

            func resize(to size: CGSize) {
                window.frame.size = size
                window.layoutIfNeeded()
            }

            func roomAboveTheText() async throws -> Double {
                let found = await controller.evaluateBridgeJSForTesting(
                    "parseFloat(getComputedStyle(document.body).paddingTop)"
                ) as? NSNumber
                return try #require(found).doubleValue
            }

            /// In the order of the document.
            func sizesOfThePictures() async throws -> [CGSize] {
                let found = await controller.evaluateBridgeJSForTesting("""
                Array.from(document.images).map(function (image) {
                  var rect = image.getBoundingClientRect();
                  return [rect.width, rect.height];
                })
                """)
                return try #require(found as? [[Double]]).map { CGSize(width: $0[0], height: $0[1]) }
            }

            /// Once the web page has the window's size and its pictures, and no picture changes any more.
            func sizesOfThePicturesAtRest() async throws -> [CGSize] {
                try await atRest("the pictures") {
                    guard controller.isDocumentReadyForTesting,
                          await controller.evaluateBridgeJSForTesting("""
                          window.innerWidth === \(window.bounds.width) && window.innerHeight === \(window.bounds.height)
                            && Array.from(document.images).every(function (image) { return image.complete; })
                          """) as? Bool == true
                    else { return nil }
                    return try await sizesOfThePictures()
                }
            }

            /// Whether the condition comes true before the deadline.
            func comesTrue(
                every pause: Duration = .milliseconds(25), _ condition: () async throws -> Bool
            ) async throws -> Bool {
                let deadline = ContinuousClock.now + .seconds(30)
                while ContinuousClock.now < deadline {
                    if try await condition() { return true }
                    try await Task.sleep(for: pause)
                }
                return try await condition()
            }

            /// What is read twice in a row. The pause between is longer than the reader waits before it lays out for a
            /// new size.
            private func atRest<Reading: Equatable>(
                _ name: String,
                sourceLocation: SourceLocation = #_sourceLocation,
                _ read: () async throws -> Reading?
            ) async throws -> Reading {
                var last: Reading?
                let isAtRest = try await comesTrue(every: .milliseconds(150)) {
                    let now = try await read()
                    defer { last = now }
                    return now != nil && now == last
                }
                try #require(isAtRest, "\(name) did not come to rest", sourceLocation: sourceLocation)
                return try #require(last, sourceLocation: sourceLocation)
            }

            /// Until the web page has the window's width and stands at the same page as the scroll view and the reader.
            func rest(sourceLocation: SourceLocation = #_sourceLocation) async throws {
                _ = try await atRest("the page", sourceLocation: sourceLocation) { await pageInView() }
            }

            private func pageInView() async -> Int? {
                guard controller.isDocumentReadyForTesting, let scrollView = webView?.scrollView else { return nil }
                let found = await controller.evaluateBridgeJSForTesting(
                    "[parseFloat(getComputedStyle(document.body).width), window.scrollX]"
                ) as? [Double]
                let page = controller.currentSnapshot.pageIndex
                let width = Double(window.bounds.width)
                let start = Double(page) * width
                guard let found, found[0] == width,
                      abs(found[1] - start) < 1, abs(scrollView.contentOffset.x - start) < 1
                else {
                    return nil
                }
                return page
            }

            func exchangeTheSides(putting edition: String) async throws {
                controller.swapEditions()
                try #require(try await comesTrue {
                    await controller.evaluateBridgeJSForTesting(
                        "document.querySelector('.taiyaku-cell').getAttribute('data-edition') === '\(edition)'"
                    ) as? Bool == true
                })
            }

            /// Has the page note every property that the bridge sets of its geometry.
            func notePropertiesSet() async {
                _ = await controller.evaluateBridgeJSForTesting("""
                window.propertiesSet = [];
                var setProperty = CSSStyleDeclaration.prototype.setProperty;
                CSSStyleDeclaration.prototype.setProperty = function (name, value, priority) {
                  // The bridge sets a page's own declarations as important, and no others.
                  if (priority === 'important') { window.propertiesSet.push(name); }
                  return setProperty.apply(this, arguments);
                };
                true
                """)
            }

            /// Once for each element that got it, since this was asked last.
            func propertiesSet() async throws -> [String] {
                try #require(await controller.evaluateBridgeJSForTesting(
                    "window.propertiesSet.splice(0).sort()"
                ) as? [String])
            }

            /// The last turn is the reader's own, so that the place is what the last page begins with and not the block
            /// that a jump has gone to.
            func turnToTheLastPage() async throws {
                let last = controller.currentSnapshot.pageCount - 1
                controller.navigateToBlock(
                    controller.currentSnapshot.blockCount - 1,
                    charOffset: lengthOfTheLastBlock - 2
                )
                try #require(try await comesTrue { self.controller.currentSnapshot.pageIndex == last })
                try await rest()
                controller.turnToPreviousPage()
                try #require(try await comesTrue { self.controller.currentSnapshot.pageIndex == last - 1 })
                try await rest()
                controller.turnToNextPage()
                try #require(try await comesTrue { self.controller.currentSnapshot.pageIndex == last })
                try await rest()
            }

            /// The block that the reader's place on this page is in.
            func blockOfThePlace() async throws -> Int {
                let found = await controller.evaluateBridgeJSForTesting(
                    "window.__taiyakuBookBridge.computeAnchor().blockIndex"
                )
                return try #require(found as? Int)
            }

            /// Whether a line of the English block is on the page. It goes by the text, whose rectangles are right also
            /// where WebKit cuts off the box.
            func shows(block: Int) async throws -> Bool {
                let found = await controller.evaluateBridgeJSForTesting("""
                (function () {
                  var text = document.createRange();
                  text.selectNodeContents(document.querySelector('p[data-edition="en"][data-block="\(block)"]'));
                  return Array.from(text.getClientRects()).some(function (rect) {
                    return rect.width > 0 && rect.left >= -1 && rect.right <= window.innerWidth + 1;
                  });
                })()
                """)
                return try #require(found as? Bool)
            }

            /// The rectangle of each lit sentence, by its edition and its index.
            func litSentences() async throws -> [String: CGRect] {
                let found = await controller.evaluateBridgeJSForTesting("""
                Object.fromEntries(Array.from(document.querySelectorAll('[data-lit]')).map(function (lit) {
                  var rect = lit.getBoundingClientRect();
                  var edition = lit.closest('[data-edition]').getAttribute('data-edition');
                  return [
                    edition + ' ' + lit.getAttribute('data-sentence'), [rect.left, rect.top, rect.width, rect.height]
                  ];
                }))
                """)
                return try #require(found as? [String: [Double]]).mapValues { rect in
                    CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3])
                }
            }

            func addABlockWithoutHeight() async {
                _ = await controller.evaluateBridgeJSForTesting("""
                document.body.appendChild(document.createElement('p'));
                window.__taiyakuBookBridge.prepare();
                """)
            }

            /// Whether the bridge has added a column after the text.
            func hasColumnAdded() async throws -> Bool {
                let found = await controller.evaluateBridgeJSForTesting(
                    "document.getElementById('taiyaku-book-col-pad') !== null"
                )
                return try #require(found as? Bool)
            }

            /// Between the margins above and below, on a page or in a window that scrolls.
            func heightForText() async throws -> Double {
                let height = await controller.evaluateBridgeJSForTesting("""
                (function () {
                  var style = getComputedStyle(document.body);
                  return window.innerHeight - parseFloat(style.paddingTop) - parseFloat(style.paddingBottom);
                })()
                """) as? NSNumber
                return try #require(height).doubleValue
            }

            /// How long that many full columns are, one below the other.
            func length(ofColumns columns: Double) async throws -> Double {
                try await columns * heightForText()
            }

            /// The layout for the window's size, once the web page has it and the scroll view has followed.
            func layout(sourceLocation: SourceLocation = #_sourceLocation) async throws -> Layout {
                try await atRest("the layout", sourceLocation: sourceLocation) { await layoutForTheWindow() }
            }

            func layoutForTheWindow() async -> Layout? {
                guard controller.isDocumentReadyForTesting, let webView else { return nil }
                let found = await controller.evaluateBridgeJSForTesting("""
                (function () {
                  var parts = {};
                  function add(name, rects) {
                    parts[name] = Array.from(rects).map(function (rect) {
                      return [rect.left + window.scrollX, rect.top + window.scrollY, rect.width, rect.height];
                    });
                  }
                  document.querySelectorAll('p[data-block], h2[data-block]').forEach(function (block) {
                    var name = block.getAttribute('data-edition') + ' ' + block.getAttribute('data-block');
                    var text = document.createRange();
                    text.selectNodeContents(block);
                    add('block ' + name, block.getClientRects());
                    add('text ' + name, text.getClientRects());
                  });
                  document.querySelectorAll('.taiyaku-row').forEach(function (row) {
                    var name = row.getAttribute('data-row');
                    add('row ' + name, row.getClientRects());
                    Array.from(row.children).forEach(function (cell) {
                      add('cell ' + name + ' ' + cell.getAttribute('data-edition'), cell.getClientRects());
                    });
                  });
                  Array.from(document.images).forEach(function (image, index) {
                    add('picture ' + index, image.getClientRects());
                  });
                  var isPaged = document.body.hasAttribute('data-paged');
                  return {
                    hasItsPictures: Array.from(document.images).every(function (image) { return image.complete; }),
                    // The body of a vertical book is as wide as one of the two pages side by side.
                    pageWidth: !isPaged ? window.innerWidth : parseFloat(getComputedStyle(
                      document.body.hasAttribute('data-vertical') ? document.documentElement : document.body
                    ).width),
                    pageHeight: !isPaged ? window.innerHeight : parseFloat(getComputedStyle(document.body).height),
                    scrollWidth: Math.max(document.documentElement.scrollWidth, document.body.scrollWidth),
                    pageCount: window.__taiyakuBookBridge.computeAnchor().pageCount,
                    parts: parts
                  };
                })()
                """) as? [String: Any]
                let contentWidth = Double(webView.scrollView.contentSize.width)
                guard let found,
                      found["hasItsPictures"] as? Bool == true,
                      let parts = found["parts"] as? [String: [[Double]]], !parts.isEmpty,
                      let pageCount = (found["pageCount"] as? NSNumber)?.doubleValue,
                      (found["pageWidth"] as? NSNumber)?.doubleValue == Double(window.bounds.width),
                      (found["pageHeight"] as? NSNumber)?.doubleValue == Double(window.bounds.height),
                      let scrollWidth = (found["scrollWidth"] as? NSNumber)?.doubleValue,
                      abs(contentWidth - scrollWidth) < 1
                else {
                    return nil
                }
                return Layout(
                    pageCount: pageCount,
                    readerPageCount: Double(controller.currentSnapshot.pageCount),
                    contentWidth: contentWidth,
                    parts: parts
                )
            }
        }

        /// By whether the book is long. The search opens book after book, and the answer is the same for every test.
        private static var blockCountsWithAnEmptyLastColumn: [Bool: Int] = [:]

        /// Opens a book whose last page has nothing in its second column. How many blocks end so depends on the fonts.
        /// The last page is counted from 0.
        static func openWithAnEmptyLastColumn(
            isLong: Bool = false,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> (reader: Reader, layout: Layout, blockCount: Int, lastPage: Double) {
            let known = blockCountsWithAnEmptyLastColumn[isLong].map { $0...$0 }
            for blockCount in known ?? (isLong ? 2000...2007 : 14...23) {
                let book = isLong ? makeLongBook(blockCount: blockCount) : makeBook(blockCount: blockCount)
                let reader = Reader(book, .oneEdition, width: 1024) { if isLong { useLargeType(&$0) } }
                var isFound = false
                defer { if !isFound { reader.close() } }
                let layout = try await reader.layout(sourceLocation: sourceLocation)
                let lastLine = try #require(
                    layout.parts["text en \(blockCount - 1)"]?.last,
                    sourceLocation: sourceLocation
                )
                let lastPage = (lastLine[0] / 1024).rounded(.down)
                if lastLine[0] - lastPage * 1024 < 512 {
                    isFound = true
                    blockCountsWithAnEmptyLastColumn[isLong] = blockCount
                    return (reader, layout, blockCount, lastPage)
                }
            }
            return try #require(
                nil as (Reader, Layout, Int, Double)?,
                "every book fills the last column, so nothing is tested",
                sourceLocation: sourceLocation
            )
        }

        /// Makes a book of a million points out of little text.
        static func useLargeType(_ preferences: inout BookReaderPreferences) {
            preferences.fontSize = BookReaderPreferences.fontSizeRange.upperBound
            preferences.lineSpacing = BookReaderPreferences.lineSpacingRange.upperBound
        }

        /// Each block is one sentence for the reader and begins with its number.
        private static func blocks(
            _ count: Int,
            _ start: String,
            _ sentence: String,
            beginsWithHeading: Bool = false,
            sentenceCount: (Int) -> Int
        ) -> [TaiyakuBookBlock] {
            (0..<count).map { index in
                let text = "\(start) \(index). " + String(repeating: sentence, count: sentenceCount(index))
                return TaiyakuBookBlock(
                    text: text, heading: beginsWithHeading && index == 0, sentences: [[0, text.utf16.count]]
                )
            }
        }

        /// The companion's blocks are shorter, so that the last page of Compare has English text.
        static func makeLongBook(blockCount: Int) -> TaiyakuBookDocument {
            return TaiyakuBookDocument(
                title: "Long Sample",
                hub: "en",
                editions: [
                    "en": TaiyakuBookEdition(
                        label: "English",
                        language: "en",
                        blocks: blocks(blockCount, "Block", "Prose for a long book. ") { 7 + $0 % 5 },
                        documentStarts: [0]
                    ),
                    "ja": TaiyakuBookEdition(
                        label: "Japanese",
                        language: "ja",
                        pageProgressionDirection: "rtl",
                        blocks: blocks(blockCount, "段落", "長い本の文章です。") { _ in 1 },
                        documentStarts: [0]
                    ),
                ],
                alignments: [
                    TaiyakuBookAlignment(
                        to: "ja",
                        links: (0..<blockCount).map { [$0, $0 + 1, $0, $0 + 1] },
                        sentences: [],
                        pins: []
                    ),
                ]
            )
        }

        /// Rows of one block on each side, with that many sentences in it, and with the same figures on each side.
        static func makeRows(
            _ rows: [(english: Int, japanese: Int)], pinned: Int? = nil, figures: [TaiyakuBookFigure] = []
        ) -> TaiyakuBookDocument {
            func edition(_ language: String, _ sentence: String, _ sentenceCounts: [Int]) -> TaiyakuBookEdition {
                let blocks = sentenceCounts.map { count in
                    let text = String(repeating: sentence, count: count)
                    return TaiyakuBookBlock(text: text, heading: false, sentences: [[0, text.utf16.count]])
                }
                return TaiyakuBookEdition(
                    label: language,
                    language: language,
                    pageProgressionDirection: language == "ja" ? "rtl" : nil,
                    blocks: blocks,
                    documentStarts: [0],
                    figures: figures
                )
            }
            return TaiyakuBookDocument(
                title: "Rows Sample",
                hub: "en",
                editions: [
                    "en": edition("en", "Readable prose sentence for layout checks. ", rows.map(\.english)),
                    "ja": edition("ja", "対応する本文の確認用の文章です。", rows.map(\.japanese)),
                ],
                alignments: [
                    TaiyakuBookAlignment(
                        to: "ja",
                        links: rows.indices.map { [$0, $0 + 1, $0, $0 + 1] },
                        sentences: [],
                        pins: pinned.map { [[$0, $0]] } ?? []
                    ),
                ]
            )
        }

        /// Blocks of different lengths. In Compare the longer text is now in the one cell and now in the other, one row
        /// has no text on the right, and one is pinned.
        static func makeBook(blockCount: Int) -> TaiyakuBookDocument {
            let english = blocks(
                blockCount, "English block", "Readable prose sentence for layout checks. ", beginsWithHeading: true
            ) {
                $0 == 0 ? 1 : 4 + $0 * 7 % 17
            }
            let japanese = blocks(
                blockCount, "日本語ブロック", "対応する本文の確認用の文章です。", beginsWithHeading: true
            ) {
                $0 == 0 ? 1 : 3 + $0 * 11 % 19
            }
            let withoutMatch = 5
            let pairs = (0..<blockCount).map { index in
                [index, index + 1, index, index == withoutMatch ? index : index + 1]
            }
            return TaiyakuBookDocument(
                title: "Relayout Sample",
                hub: "en",
                editions: [
                    "en": TaiyakuBookEdition(label: "English", language: "en", blocks: english, documentStarts: [0]),
                    "ja": TaiyakuBookEdition(
                        label: "Japanese",
                        language: "ja",
                        pageProgressionDirection: "rtl",
                        blocks: japanese,
                        documentStarts: [0]
                    ),
                ],
                alignments: [
                    TaiyakuBookAlignment(
                        to: "ja",
                        links: pairs,
                        // Each block is one sentence.
                        sentences: pairs.filter { $0[2] < $0[3] },
                        pins: [[3, 3]]
                    ),
                ]
            )
        }
    }
}
#endif
