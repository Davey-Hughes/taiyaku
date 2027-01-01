#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
import WebKit
@testable import ReaderEngine
@testable import TaiyakuAPI

extension ReaderOnScreenTests {
    /// A book with pictures before its first text, as a cover and a title page are. No text says where they stand, so the
    /// reader has to be told that it is at the start of the book (O1082).
    @Suite
    @MainActor
    struct BookOpensAtCoverTests {
        enum Layout: CaseIterable {
            case paged, twoColumns, scroll, verticalPaged, verticalScroll

            var mode: BookLayoutMode { self == .scroll || self == .verticalScroll ? .scroll : .paged }
            var isVertical: Bool { self == .verticalPaged || self == .verticalScroll }
        }

        @Test(arguments: Layout.allCases)
        func aBookWithoutASavedPlaceOpensAtItsFirstPicture(layout: Layout) async throws {
            let reader = Reader(layout)
            defer { reader.close() }
            try await reader.open()
            #expect(reader.controller.currentSnapshot.pageIndex == 0)
            #expect(try await reader.isAtTheStart())
        }

        @Test func aComparedBookWithoutASavedPlaceOpensAtItsFirstPicture() async throws {
            let reader = Reader(.scroll, view: .compare)
            defer { reader.close() }
            try await reader.open()
            #expect(reader.controller.currentSnapshot.effectiveViewMode == .compare)
            #expect(try await reader.isAtTheStart())
        }

        @Test(arguments: [Layout.paged, .scroll])
        func aPlaceSavedAtTheFirstTextOpensThere(layout: Layout) async throws {
            let reader = Reader(layout, savedBlock: 0)
            defer { reader.close() }
            try await reader.open()
            #expect(try await !reader.isAtTheStart())
            #expect(try await reader.isOnScreen("[data-block='0']"))
        }

        @Test(arguments: Layout.allCases)
        func anotherTextSizeLeavesTheReaderAtTheCover(layout: Layout) async throws {
            let reader = Reader(layout)
            defer { reader.close() }
            try await reader.open()
            reader.preferences.fontSize += 6
            reader.controller.applyPreferences(reader.preferences)
            try await reader.settle()
            #expect(try await reader.isAtTheStart())
        }

        /// Reading the place on screen is what a turn back to the cover does.
        @Test(arguments: [Layout.paged, .scroll])
        func aPlaceReadAtTheCoverIsTheStart(layout: Layout) async throws {
            let reader = Reader(layout)
            defer { reader.close() }
            try await reader.open()
            reader.controller.syncAnchorForTesting(emitProgress: false)
            try await reader.settle()
            reader.preferences.fontSize += 6
            reader.controller.applyPreferences(reader.preferences)
            try await reader.settle()
            #expect(try await reader.isAtTheStart())
            reader.preferences.layoutMode = layout == .scroll ? .paged : .scroll
            reader.controller.applyPreferences(reader.preferences)
            try await reader.settle()
            #expect(try await reader.isAtTheStart())
        }

        @Test func anotherLayoutOpensAtTheCoverAgain() async throws {
            let reader = Reader(.paged)
            defer { reader.close() }
            try await reader.open()
            reader.preferences.layoutMode = .scroll
            reader.controller.applyPreferences(reader.preferences)
            try await reader.settle()
            #expect(try await reader.isAtTheStart())
        }

        /// A search result and a link lead back to the cover that the reader left.
        @Test func theWayBackLeadsToTheCover() async throws {
            let reader = Reader(.paged)
            defer { reader.close() }
            try await reader.open()
            reader.controller.navigateToBlock(20, recordBackStack: true)
            try await reader.settle()
            #expect(try await !reader.isAtTheStart())
            reader.controller.navigateBack()
            try await reader.settle()
            #expect(try await reader.isAtTheStart())
        }

        /// A book that opens from the cache is replaced by the server's copy a moment later.
        @Test func aNewCopyOfTheBookOpensAtTheCoverAgain() async throws {
            let reader = Reader(.paged)
            defer { reader.close() }
            try await reader.open()
            reader.controller.updateBookDocument(Reader.book(), editions: Reader.editions, isOffline: false)
            try await reader.settle()
            #expect(try await reader.isAtTheStart())
        }

        @Test(arguments: [BookEditionViewMode.oneEdition, .compare])
        func theOtherEditionOpensAtItsCover(view: BookEditionViewMode) async throws {
            let reader = Reader(.scroll, view: view)
            defer { reader.close() }
            try await reader.open()
            reader.controller.selectActiveEdition("ja")
            try await reader.settle()
            #expect(reader.controller.currentSnapshot.activeEditionKey == "ja")
            #expect(try await reader.isAtTheStart())
            reader.preferences.fontSize += 6
            reader.controller.applyPreferences(reader.preferences)
            try await reader.settle()
            #expect(try await reader.isAtTheStart())
        }

        /// Without a picture there, a book opens where its first text does, whether that place is saved or not.
        @Test(arguments: [Layout.paged, .scroll])
        func aBookWithoutAPictureOpensAtItsFirstText(layout: Layout) async throws {
            var offsets: [Double] = []
            for savedBlock in [nil, 0] {
                let reader = Reader(layout, savedBlock: savedBlock, book: Reader.book(pictures: []))
                defer { reader.close() }
                try await reader.open()
                #expect(try await reader.isOnScreen("[data-block='0']"))
                offsets.append(try await reader.offset())
            }
            #expect(offsets[0] == offsets[1])
        }

        /// The other edition has a preface that this one lacks.
        @Test(arguments: [Set(["ja"]), ["en"]])
        func aCoverInOneEditionAloneIsNoPlaceInTheOther(pictures: Set<String>) async throws {
            let reader = Reader(.paged, book: Reader.book(pictures: pictures, prefaceBlocks: 10))
            defer { reader.close() }
            try await reader.open()
            reader.controller.selectActiveEdition("ja")
            try await reader.settle()
            #expect(reader.controller.currentSnapshot.blockIndex == 10)
        }

        /// The rows of the other edition's preface come first, and are no place in this one.
        @Test(arguments: [Set(["en"]), ["en", "ja"]])
        func aComparedBookOpensAtItsPictureAfterTheOtherEditionsPreface(pictures: Set<String>) async throws {
            let reader = Reader(.scroll, view: .compare, book: Reader.book(pictures: pictures, prefaceBlocks: 10))
            defer { reader.close() }
            try await reader.open()
            #expect(try await reader.offset() > 0)
            #expect(try await reader.topOnScreen("[data-edition='en'] [data-figure]") >= 0)
            reader.preferences.fontSize += 6
            reader.controller.applyPreferences(reader.preferences)
            try await reader.settle()
            #expect(try await reader.topOnScreen("[data-edition='en'] [data-figure]") >= 0)
            // The page begins with the end of the preface, which is the other edition's text, and has the picture below.
            // It is kept as it is.
            _ = try await reader.controller.evaluateBridgeJSForTesting("window.scrollBy(0, -200)")
            reader.controller.syncAnchorForTesting(emitProgress: false)
            try await reader.settle()
            reader.preferences.fontSize += 6
            reader.controller.applyPreferences(reader.preferences)
            try await reader.settle()
            #expect(try await reader.topOnScreen("[data-edition='en'] [data-figure]") > 100)
        }

        /// The page that stays has no text of the edition now on top, and its cover is no place on that page.
        @Test(arguments: [Layout.paged, .scroll])
        func exchangedStackedSidesKeepTheMatchingTextOfACoverInAnotherRow(layout: Layout) async throws {
            let reader = Reader(layout, view: .compare, width: 600, book: Reader.book(prefaceBlocks: 10))
            defer { reader.close() }
            try await reader.open()
            reader.controller.swapEditions()
            try await reader.settle()
            #expect(reader.controller.currentSnapshot.activeEditionKey == "ja")
            #expect(try await reader.isOnScreen("[data-edition='en'] [data-figure]"))
            #expect(reader.controller.currentSnapshot.blockIndex == 10)
        }

        /// The exchange comes before the web page has been asked about the scroll.
        @Test func exchangedSidesKeepTheMatchingTextOfACoverJustScrolledTo() async throws {
            let reader = Reader(.scroll, view: .compare, width: 600, book: Reader.book(prefaceBlocks: 10))
            defer { reader.close() }
            try await reader.open()
            let scrollView = try reader.scrollView
            let cover = scrollView.contentOffset
            reader.controller.navigateToBlock(15, recordBackStack: false)
            try await reader.settle()
            #expect(reader.controller.currentSnapshot.blockIndex == 15)
            scrollView.contentOffset = cover
            reader.controller.swapEditions()
            try await reader.settle()
            #expect(try await reader.isOnScreen("[data-edition='en'] [data-figure]"))
            #expect(reader.controller.currentSnapshot.blockIndex == 10)
        }

        /// The cover of the edition now active was beside the text that the book opened at.
        @Test func aCoverThatAnExchangeMakesTheActiveOneIsThePlace() async throws {
            let reader = Reader(.scroll, view: .compare, book: Reader.book(pictures: ["ja"]))
            defer { reader.close() }
            try await reader.open()
            reader.controller.swapEditions()
            try await reader.settle()
            #expect(reader.controller.currentSnapshot.activeEditionKey == "ja")
            reader.preferences.layoutMode = .paged
            reader.controller.applyPreferences(reader.preferences)
            try await reader.settle()
            #expect(try await reader.isAtTheStart())
        }

        /// The other edition's cover stands at its preface, rows above.
        @Test func exchangedSidesStayOnThePageOfACoverThatHasNoneBesideIt() async throws {
            let reader = Reader(.scroll, view: .compare, book: Reader.book(prefaceBlocks: 10))
            defer { reader.close() }
            try await reader.open()
            let offset = try await reader.offset()
            #expect(offset > 0)
            reader.controller.swapEditions()
            try await reader.settle()
            #expect(reader.controller.currentSnapshot.activeEditionKey == "ja")
            #expect(abs(try await reader.offset() - offset) < 1)
        }

        @Test(arguments: [Layout.paged, .scroll])
        func anotherTextSizeLeavesAReaderPastTheCoverThere(layout: Layout) async throws {
            let reader = Reader(layout)
            defer { reader.close() }
            try await reader.open()
            reader.controller.navigateToBlock(20, recordBackStack: false)
            try await reader.settle()
            reader.controller.syncAnchorForTesting(emitProgress: false)
            try await reader.settle()
            let firstBlock = reader.controller.currentSnapshot.blockIndex
            #expect(firstBlock > 0)
            reader.preferences.fontSize += 6
            reader.controller.applyPreferences(reader.preferences)
            try await reader.settle()
            #expect(try await reader.isOnScreen("[data-block='\(firstBlock)']"))
        }

        /// In stacked rows the other edition's pictures and text come in above the ones on the page.
        @Test(arguments: [Layout.paged, .scroll], [["ja"], ["ja", "en"]])
        func exchangedStackedSidesShowTheCoverOfTheEditionOnTop(layout: Layout, editions: [String]) async throws {
            let reader = Reader(layout, view: .compare, width: 600)
            defer { reader.close() }
            try await reader.open()
            #expect(try await reader.isAtTheStart())
            for edition in editions {
                reader.controller.swapEditions()
                try await reader.settle()
                #expect(reader.controller.currentSnapshot.activeEditionKey == edition)
                #expect(try await reader.isAtTheStart())
            }
            reader.preferences.fontSize += 6
            reader.controller.applyPreferences(reader.preferences)
            try await reader.settle()
            #expect(try await reader.isAtTheStart())
        }

        /// Under a short picture the page has text too, whose place would put the picture half off the screen. The second
        /// exchange goes back to the place that the first one left.
        @Test(arguments: [["ja"], ["ja", "en"]])
        func exchangedSidesKeepAShortPictureInView(editions: [String]) async throws {
            let reader = Reader(.scroll, view: .compare, pictureHeight: 90)
            defer { reader.close() }
            try await reader.open()
            for edition in editions {
                reader.controller.swapEditions()
                try await reader.settle()
                #expect(reader.controller.currentSnapshot.activeEditionKey == edition)
                #expect(try await reader.isAtTheStart())
            }
            #expect(try await reader.isOnScreen("[data-block='0']"))
            reader.preferences.fontSize += 6
            reader.controller.applyPreferences(reader.preferences)
            try await reader.settle()
            #expect(try await reader.isAtTheStart())
        }

        @MainActor
        private final class Reader {
            let controller: TaiyakuBookReaderViewController
            var preferences: BookReaderPreferences
            private let window: UIWindow

            init(
                _ layout: Layout,
                view: BookEditionViewMode = .oneEdition,
                savedBlock: Int? = nil,
                pictureHeight: Double = 900,
                width: Double = 1024,
                book: TaiyakuBookDocument = Reader.book()
            ) {
                let picture = Self.picture(height: pictureHeight)
                preferences = BookReaderPreferences(
                    pageTransition: .instant,
                    layoutMode: layout.mode,
                    twoColumnOnWideScreens: layout == .twoColumns,
                    editionViewMode: view
                )
                controller = TaiyakuBookReaderViewController(
                    volumeID: "v1",
                    book: book,
                    editions: Self.editions,
                    activeEditionKey: layout.isVertical ? "ja" : "en",
                    companionEditionKey: layout.isVertical ? "en" : "ja",
                    isOffline: false,
                    initialLocator: savedBlock.map {
                        BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0, blockIndex: $0, charOffsetInBlock: 0)
                    },
                    preferences: preferences,
                    imageLoader: { _, _, _ in (picture, "image/png") }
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

            func open() async throws {
                for _ in 0..<1200 where !controller.isDocumentReadyForTesting {
                    try await Task.sleep(for: .milliseconds(25))
                }
                try #require(controller.isDocumentReadyForTesting)
                // The pictures take their size once they have loaded, and the scroll view follows the web page.
                try await Task.sleep(for: .milliseconds(700))
            }

            /// A change can first be noticed by the next layout pass, so the wait for the document starts late.
            func settle() async throws {
                try await Task.sleep(for: .milliseconds(300))
                try await open()
            }

            /// Whether the web page and the scroll view both show the beginning of the book.
            func isAtTheStart() async throws -> Bool {
                let scrollView = try scrollView
                // A vertical book begins at the right end.
                let isVertical = controller.currentSnapshot.isVertical
                let start = isVertical ? scrollView.contentSize.width - scrollView.bounds.width : 0
                let offset = try await offset()
                let showsThePicture = try await isOnScreen("[data-figure]")
                return showsThePicture && offset < 1 && abs(scrollView.contentOffset.x - start) < 1
            }

            var scrollView: UIScrollView {
                get throws {
                    try #require(controller.view.subviews.lazy.compactMap { $0 as? WKWebView }.first?.scrollView)
                }
            }

            func offset() async throws -> Double {
                try #require(
                    await controller.evaluateBridgeJSForTesting("Math.abs(window.scrollX) + Math.abs(window.scrollY)") as? NSNumber
                ).doubleValue
            }

            /// How far below the top of the screen an element begins, or -1 when it does not begin on the screen.
            func topOnScreen(_ selector: String) async throws -> Double {
                try #require(await controller.evaluateBridgeJSForTesting("""
                (function () {
                  var top = document.querySelector("\(selector)").getBoundingClientRect().top;
                  return top < window.innerHeight ? Math.max(-1, top) : -1;
                })()
                """) as? NSNumber).doubleValue
            }

            func isOnScreen(_ selector: String) async throws -> Bool {
                try #require(await controller.evaluateBridgeJSForTesting("""
                (function () {
                  var rect = document.querySelector("\(selector)").getBoundingClientRect();
                  return rect.height > 0 && rect.right > 1 && rect.left < window.innerWidth - 1
                    && rect.bottom > 1 && rect.top < window.innerHeight - 1;
                })()
                """) as? Bool)
            }

            private static func picture(height: Double) -> Data {
                UIGraphicsImageRenderer(size: CGSize(width: 600, height: height)).pngData { context in
                    UIColor.gray.setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 600, height: height))
                }
            }

            static let editions = ["en", "ja"].map { key in
                Edition(
                    id: "v1:\(key)",
                    key: key,
                    label: key,
                    pageCount: 30,
                    isDefault: key == "en",
                    mediaKind: .epub,
                    downloadState: .completed(localPath: "/tmp/\(key).epub", byteSize: 10),
                    volumeID: "v1"
                )
            }

            /// - Parameter prefaceBlocks: How many blocks of the Japanese edition come before the first that has a match.
            static func book(pictures: Set<String> = ["en", "ja"], prefaceBlocks: Int = 0) -> TaiyakuBookDocument {
                let matches = (0..<(30 - prefaceBlocks)).map { [$0, $0 + 1, $0 + prefaceBlocks, $0 + prefaceBlocks + 1] }
                return TaiyakuBookDocument(
                    title: "Sample",
                    hub: "en",
                    editions: [
                        "en": edition("en", "Readable prose for the checks. ", hasPictures: pictures.contains("en")),
                        "ja": edition("ja", "確認のための読みやすい文章です。", hasPictures: pictures.contains("ja")),
                    ],
                    alignments: [
                        TaiyakuBookAlignment(
                            to: "ja",
                            links: (prefaceBlocks > 0 ? [[0, 0, 0, prefaceBlocks]] : []) + matches,
                            sentences: matches
                        ),
                    ]
                )
            }

            private static func edition(_ language: String, _ sentence: String, hasPictures: Bool) -> TaiyakuBookEdition {
                TaiyakuBookEdition(
                    label: language,
                    language: language,
                    pageProgressionDirection: language == "ja" ? "rtl" : nil,
                    blocks: (0..<30).map { index in
                        let text = String(repeating: sentence, count: 16)
                        return TaiyakuBookBlock(text: text, heading: index == 0, sentences: [[0, text.utf16.count]])
                    },
                    documentStarts: [0],
                    figures: (0..<(hasPictures ? 3 : 0)).map {
                        TaiyakuBookFigure(before: 0, image: $0, alt: "", isFullPage: true, width: 600, height: 900)
                    }
                )
            }
        }
    }
}
#endif
