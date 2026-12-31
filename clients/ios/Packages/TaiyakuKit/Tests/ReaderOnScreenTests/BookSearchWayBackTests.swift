#if canImport(UIKit)
import ArchiveReader
import CoreModels
import Foundation
import Testing
import UIKit
import WebKit
@testable import ReaderEngine
@testable import TaiyakuAPI

extension ReaderOnScreenTests {
    /// The place where a search of the book began, in both ebook readers.
    @Suite(.serialized)
    @MainActor
    struct BookSearchWayBackTests {
        enum Kind: CaseIterable, Sendable {
            case epub, book

            @MainActor
            fileprivate func open() async throws -> any SearchedReader {
                let reader: any SearchedReader = switch self {
                case .epub: try EPUBReader()
                case .book: ServerBookReader()
                }
                try await wait { reader.isReady }
                try await reader.goToTheMiddle()
                return reader
            }
        }

        @Test(arguments: Kind.allCases)
        func itLeadsToThePlaceBeforeTheFirstResult(_ kind: Kind) async throws {
            let reader = try await kind.open()
            defer { reader.close() }
            let start = try await reader.place()

            reader.showResult(.first, recordBackStack: true)
            #expect(try await reader.place() != start)
            #expect(reader.canReturn)
            let first = try await reader.place()
            // As after new search words.
            reader.showResult(.second, recordBackStack: true)
            #expect(try await reader.place() != first)
            reader.returnToSearchStart()

            #expect(try await reader.place() == start)
            #expect(!reader.canReturn)
            #expect(!reader.canGoBack)
        }

        @Test(arguments: Kind.allCases)
        func aResultThatSavesNothingForBackStillNotesTheStart(_ kind: Kind) async throws {
            let reader = try await kind.open()
            defer { reader.close() }
            let start = try await reader.place()

            reader.showResult(.first, recordBackStack: false)
            #expect(try await reader.place() != start)
            #expect(reader.canReturn)
            #expect(!reader.canGoBack)
            reader.returnToSearchStart()

            #expect(try await reader.place() == start)
        }

        @Test func itOutlastsAnotherChapter() async throws {
            let reader = try EPUBReader()
            defer { reader.close() }
            try await wait { reader.isReady }
            try await reader.goToTheMiddle()
            let start = try await reader.place()

            reader.showResult(.first, recordBackStack: true)
            #expect(try await reader.place() != start)
            let chapter = reader.controller.currentSnapshot.chapterIndex
            reader.controller.turnToNextChapter()
            let turned = try await reader.place()
            #expect(reader.controller.currentSnapshot.chapterIndex == chapter + 1)
            reader.showResult(.second, recordBackStack: true)
            #expect(try await reader.place() != turned)
            reader.returnToSearchStart()

            #expect(try await reader.place() == start)
        }

        @Test func itLeadsBackFromAnotherEdition() async throws {
            let reader = ServerBookReader()
            defer { reader.close() }
            try await wait { reader.isReady }
            try await reader.goToTheMiddle()
            let start = try await reader.place()

            reader.showResultInTheOtherEdition()
            #expect(try await reader.place().hasPrefix("ja "))
            #expect(reader.canReturn)
            reader.returnToSearchStart()

            #expect(try await reader.place() == start)
        }

        @Test(arguments: Kind.allCases)
        func itOutlastsALink(_ kind: Kind) async throws {
            let reader = try await kind.open()
            defer { reader.close() }
            let start = try await reader.place()

            reader.showResult(.first, recordBackStack: true)
            let result = try await reader.place()
            #expect(result != start)
            reader.followLink()
            #expect(try await reader.place() != result)
            reader.returnToSearchStart()

            #expect(try await reader.place() == start)
            #expect(!reader.canGoBack)
        }

        @Test(arguments: Kind.allCases)
        func backForgetsIt(_ kind: Kind) async throws {
            let reader = try await kind.open()
            defer { reader.close() }
            let start = try await reader.place()

            reader.showResult(.first, recordBackStack: true)
            #expect(try await reader.place() != start)
            reader.navigateBack()

            #expect(try await reader.place() == start)
            #expect(!reader.canReturn)
        }

        @Test(arguments: Kind.allCases)
        func forgottenItLeadsNowhere(_ kind: Kind) async throws {
            let reader = try await kind.open()
            defer { reader.close() }
            let start = try await reader.place()

            reader.showResult(.first, recordBackStack: true)
            let result = try await reader.place()
            #expect(result != start)
            reader.forgetSearchStart()
            #expect(!reader.canReturn)
            reader.returnToSearchStart()

            #expect(try await reader.place() == result)
            #expect(reader.canGoBack)
        }

        @Test("Before an EPUB's first chapter is loaded, the way back leads to where the book was about to open",
              arguments: [false, true])
        func aResultBeforeTheBookOpens(isUsedAtOnce: Bool) async throws {
            let opened = try EPUBReader(opensInTheMiddle: true)
            try await wait { opened.isReady }
            let start = try await opened.place()
            opened.close()

            let reader = try EPUBReader(opensInTheMiddle: true, isShown: false)
            defer { reader.close() }
            reader.showResult(.first, recordBackStack: true)
            #expect(reader.canReturn)
            #expect(!reader.canGoBack)
            if isUsedAtOnce {
                reader.returnToSearchStart()
                reader.show()
            } else {
                reader.show()
                try await wait { reader.isReady }
                #expect(try await reader.place() != start)
                reader.showResult(.second, recordBackStack: true)
                _ = try await reader.place()
                reader.returnToSearchStart()
            }

            #expect(try await reader.place() == start)
            #expect(!reader.canReturn)
        }

        /// Nothing else tells before the chapter is there, and the button would come and go late.
        @Test("While a chapter loads, the EPUB reader tells of the way back at once and of the page only afterwards",
              arguments: [false, true])
        func itIsToldOfBeforeTheChapterIsThere(isAnotherChapterLoading: Bool) async throws {
            let reader = try EPUBReader()
            defer { reader.close() }
            try await wait { reader.isReady }
            try await reader.goToTheMiddle()
            let start = try await reader.place()
            let page = Page(reader.controller.currentSnapshot)
            var told: [BookReaderSnapshot] = []
            var reports = 0
            reader.controller.onStateChange = { told.append($0) }
            reader.controller.onProgressChange = { _, _ in reports += 1 }

            if isAnotherChapterLoading { reader.followLink() }
            told = []
            reader.showResult(.first, recordBackStack: true)
            #expect(told.map(\.canReturnToSearchStart) == [true])
            #expect(told.map(Page.init) == [page])
            #expect(reports == 0)
            _ = try await reader.place()
            let result = Page(try #require(told.last))
            #expect(result.chapter == 1)
            #expect(told.last?.canReturnToSearchStart == true)

            // The place before the search is then one in the chapter that was loading.
            guard !isAnotherChapterLoading else { return }
            (told, reports) = ([], 0)
            reader.returnToSearchStart()
            #expect(told.map(\.canReturnToSearchStart) == [false])
            #expect(told.map(Page.init) == [result])
            #expect(reports == 0)
            #expect(try await reader.place() == start)
            #expect(told.last.map(Page.init) == page)
            #expect(reports == 1)
        }

        /// The web page has still to find it, and can be busy.
        @Test func aResultInTheSameChapterIsToldOfAtOnceToo() async throws {
            let reader = try EPUBReader()
            defer { reader.close() }
            try await wait { reader.isReady }
            var told: [BookReaderSnapshot] = []
            reader.controller.onStateChange = { told.append($0) }
            let result = EPUBSearchLocator(
                spineIndex: 0, occurrenceInChapter: 70, chapterTitle: "", utf16Start: 70, utf16Length: 4,
                chapterUTF16Length: 120
            )
            reader.controller.navigateToSearchLocator(result, query: "scroll", recordBackStack: true)
            #expect(told.map(\.canReturnToSearchStart) == [true])
            #expect(told.last?.canGoBack == true)
        }

        /// What a snapshot tells of the page.
        private struct Page: Equatable {
            let chapter, page, pages: Int
            let progress: Double

            init(_ snapshot: BookReaderSnapshot) {
                (chapter, progress) = (snapshot.chapterIndex, snapshot.chapterProgress)
                (page, pages) = (snapshot.pageInChapter, snapshot.pagesInChapter)
            }
        }

        @Test func anotherArchiveForgetsIt() async throws {
            let reader = try EPUBReader()
            defer { reader.close() }
            try await wait { reader.isReady }
            let start = try await reader.place()

            reader.showResult(.first, recordBackStack: true)
            #expect(try await reader.place() != start)
            #expect(reader.canReturn)
            try reader.switchToAnotherArchive()

            #expect(!reader.canReturn)
        }
    }
}

private enum SearchResult {
    case first, second
}

/// One of the two ebook readers, with a book open in a window.
@MainActor
private protocol SearchedReader: AnyObject {
    var isReady: Bool { get }
    var canReturn: Bool { get }
    var canGoBack: Bool { get }
    func goToTheMiddle() async throws
    /// What the page shows at its start, once it has stopped moving.
    func place() async throws -> String
    func showResult(_ result: SearchResult, recordBackStack: Bool)
    func followLink()
    func navigateBack()
    func returnToSearchStart()
    func forgetSearchStart()
    func close()
}

@MainActor
private func wait(sourceLocation: SourceLocation = #_sourceLocation, for condition: () -> Bool) async throws {
    for _ in 0..<600 where !condition() {
        try await Task.sleep(for: .milliseconds(25))
    }
    try #require(condition(), sourceLocation: sourceLocation)
}

/// Waits until what `read` gives has not changed for a while.
@MainActor
private func settled(_ read: () async -> String?) async throws -> String {
    var last: String?
    var times = 0
    for _ in 0..<600 where times < 20 {
        try await Task.sleep(for: .milliseconds(50))
        let now = await read()
        times = now != nil && now == last ? times + 1 : 0
        last = now
    }
    try #require(times >= 20, "the page did not come to rest")
    return try #require(last)
}

@MainActor
private func showInAWindow(_ controller: UIViewController) -> UIWindow {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
    window.rootViewController = controller
    window.makeKeyAndVisible()
    controller.view.layoutIfNeeded()
    return window
}

/// Three chapters, each many pages long.
@MainActor
private final class EPUBReader: SearchedReader {
    private static let lineCount = 120

    let controller: BookReaderViewController
    private(set) var isReady = false
    private var window: UIWindow?
    /// The directories of the archives opened, to be removed with the reader.
    private var directories: [URL] = []

    init(opensInTheMiddle: Bool = false, isShown: Bool = true) throws {
        let edition = Edition(
            id: "v1:epub", key: "epub", label: "EPUB", pageCount: 300, isDefault: true, mediaKind: .epub, volumeID: "v1"
        )
        let archive = try Self.archive()
        directories.append(archive.fileURL.deletingLastPathComponent())
        controller = BookReaderViewController(
            volume: Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Sample", mediaKind: .epub, editions: [edition]),
            archive: archive,
            editions: [edition],
            activeEditionKey: "epub",
            initialLocator: opensInTheMiddle
                ? BookLocator(chapterIndex: 0, chapterProgress: 0.5, bookProgress: 0) : nil,
            preferences: BookReaderPreferences(pageTransition: .instant, layoutMode: .paged)
        )
        controller.onFirstContentReady = { [weak self] in self?.isReady = true }
        if isShown { show() }
    }

    /// Puts the reader in a window, where it loads its first chapter.
    func show() { window = showInAWindow(controller) }

    var canReturn: Bool { controller.currentSnapshot.canReturnToSearchStart }
    var canGoBack: Bool { controller.currentSnapshot.canGoBack }

    func goToTheMiddle() async throws {
        controller.scrubToBookProgress(
            controller.archive.bookProgress(chapterIndex: 0, chapterProgress: 0.5)
        )
        _ = try await place()
    }

    func place() async throws -> String {
        try await settled {
            // The others hold chapters loaded ahead.
            let shown = webViews(in: controller.view).last { $0.isUserInteractionEnabled }
            let line = try? await shown?.evaluateJavaScript("""
            (function() {
              var line = Array.from(document.querySelectorAll('p')).find(function(element) {
                var box = element.getBoundingClientRect();
                return box.right > 1 && box.bottom > 1 && box.left < innerWidth - 1 && box.top < innerHeight - 1;
              });
              return line ? line.textContent : null;
            })()
            """) as? String
            return line.map { "\(controller.currentSnapshot.chapterIndex): \($0)" }
        }
    }

    private func webViews(in view: UIView) -> [WKWebView] {
        ((view as? WKWebView).map { [$0] } ?? []) + view.subviews.flatMap(webViews(in:))
    }

    func showResult(_ result: SearchResult, recordBackStack: Bool) {
        let (chapter, line) = result == .first ? (1, 70) : (2, 30)
        controller.navigateToSearchLocator(
            EPUBSearchLocator(
                spineIndex: chapter,
                occurrenceInChapter: line,
                chapterTitle: "",
                utf16Start: line,
                utf16Length: 4,
                chapterUTF16Length: Self.lineCount
            ),
            query: "scroll",
            recordBackStack: recordBackStack
        )
    }

    func followLink() {
        controller.navigateToTOCItem(EPUBTOCItem(id: "", title: "", href: "", fragment: nil, spineIndex: 2))
    }

    func navigateBack() { controller.navigateBack() }
    func returnToSearchStart() { controller.returnToSearchStart() }
    func forgetSearchStart() { controller.forgetSearchStart() }

    func switchToAnotherArchive() throws {
        let archive = try Self.archive()
        directories.append(archive.fileURL.deletingLastPathComponent())
        controller.switchArchive(archive, editionKey: "other", editions: [])
    }

    func close() {
        controller.cleanup()
        window?.isHidden = true
        for directory in directories {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private static func archive() throws -> EPUBArchive {
        try ReaderOnScreenTests.ReaderTurnReportTests.archive(
            title: "Sample", language: "en", lineCount: lineCount, chapterCount: 3
        )
    }
}

/// A server's `/book` of two editions, one shown at a time, scrolled.
@MainActor
private final class ServerBookReader: SearchedReader {
    private static let blockCount = 14

    private let controller: TaiyakuBookReaderViewController
    private(set) var isReady = false
    private var window: UIWindow?

    init() {
        let keys = ["en", "ja"]
        let blocks = (0..<Self.blockCount).map { index in
            let text = "Block \(index). " + String(repeating: "Readable prose sentence for scrolling checks. ", count: 16)
            return TaiyakuBookBlock(text: text, heading: index == 0, sentences: [[0, text.utf16.count]])
        }
        let links = (0..<Self.blockCount).map { [$0, $0 + 1, $0, $0 + 1] }
        controller = TaiyakuBookReaderViewController(
            volumeID: "v1",
            book: TaiyakuBookDocument(
                title: "Sample",
                hub: "en",
                editions: Dictionary(uniqueKeysWithValues: keys.map { key in
                    (key, TaiyakuBookEdition(label: key, language: key, blocks: blocks, documentStarts: [0]))
                }),
                alignments: [TaiyakuBookAlignment(to: "ja", links: links, sentences: links)]
            ),
            editions: keys.map { key in
                Edition(
                    id: "v1:\(key)", key: key, label: key, pageCount: Self.blockCount, isDefault: key == "en",
                    mediaKind: .epub, downloadState: .completed(localPath: "/tmp/\(key).epub", byteSize: 10), volumeID: "v1"
                )
            },
            activeEditionKey: "en",
            companionEditionKey: "ja",
            isOffline: false,
            initialLocator: nil,
            preferences: BookReaderPreferences(layoutMode: .scroll, writingDirection: .horizontal, editionViewMode: .oneEdition),
            imageLoader: { _, _, _ in nil }
        )
        controller.onFirstContentReady = { [weak self] in self?.isReady = true }
        window = showInAWindow(controller)
    }

    var canReturn: Bool { controller.currentSnapshot.canReturnToSearchStart }
    var canGoBack: Bool { controller.currentSnapshot.canGoBack }

    func goToTheMiddle() async throws {
        controller.navigateToBlock(5)
        _ = try await place()
    }

    func place() async throws -> String {
        try await settled {
            let answer = await controller.evaluateBridgeJSForTesting(
                "window.__taiyakuBookBridge.computeAnchor()"
            ) as? [String: Any]
            return (answer?["blockIndex"] as? NSNumber).map {
                "\(controller.currentSnapshot.activeEditionKey) block \($0.intValue)"
            }
        }
    }

    func showResult(_ result: SearchResult, recordBackStack: Bool) {
        controller.navigateToSearchHit(hit("en", block: result == .first ? 9 : 2), recordBackStack: recordBackStack)
    }

    func showResultInTheOtherEdition() {
        controller.navigateToSearchHit(hit("ja", block: 9), recordBackStack: true)
    }

    private func hit(_ edition: String, block: Int) -> TaiyakuBookSearchHit {
        TaiyakuBookSearchHit(
            id: "hit-\(block)", editionKey: edition, blockIndex: block, utf16Start: 0, utf16End: 5,
            excerpt: "Block", matchRangeInExcerpt: 0..<5
        )
    }

    func followLink() { controller.navigateToBlock(11, recordBackStack: true) }
    func navigateBack() { controller.navigateBack() }
    func returnToSearchStart() { controller.returnToSearchStart() }
    func forgetSearchStart() { controller.forgetSearchStart() }

    func close() {
        controller.cleanup()
        window?.isHidden = true
    }
}
#endif
