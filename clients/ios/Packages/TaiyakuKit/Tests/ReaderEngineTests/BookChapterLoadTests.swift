#if canImport(UIKit)
import ArchiveReader
import CoreModels
import Testing
import UIKit
import WebKit
@testable import ReaderEngine

/// Where the reader ends up when it is asked for one place while another is still on its way.
@Suite(.timeLimit(.minutes(3)), .serialized)
struct BookChapterLoadTests {
    typealias OpenBook = BookContentPolicyTests.OpenBook
    typealias Layout = BookPlaceOnScreenTests.Layout

    private static func text(_ name: String, _ count: Int, then id: String) -> String {
        "<p>\(name)</p>\(BookContentPolicyTests.lines(count))<p id=\"\(id)\">Here is \(id).</p>"
    }

    @MainActor
    private static func open(_ preferences: BookReaderPreferences, at locator: BookLocator? = nil) async throws -> OpenBook {
        let book = try OpenBook(
            [
                BookContentPolicyTests.page(body: text("Chapter zero", 60, then: "a") + text("", 60, then: "b")),
                BookContentPolicyTests.page(
                    body: text("Chapter one", 150, then: "first") + text("", 150, then: "second") + text("", 150, then: "third")
                ),
            ],
            preferences: preferences,
            at: locator
        )
        try #require(try await BookContentPolicyTests.wait { book.isReady })
        return book
    }

    private static func contents(_ chapter: Int, _ fragment: String? = nil) -> EPUBTOCItem {
        EPUBTOCItem(id: "", title: "", href: "", fragment: fragment, spineIndex: chapter)
    }

    /// Waits until nothing has moved for a while, and the chapter of the snapshot is the one on screen.
    @MainActor
    private static func settle(_ book: OpenBook) async throws {
        let names = ["Chapter zero", "Chapter one"]
        var last: BookReaderSnapshot?
        var times = 0
        #expect(try await BookContentPolicyTests.wait {
            let now = book.controller.currentSnapshot
            let name = try? await book.open?.evaluateJavaScript("document.querySelector('p').textContent") as? String
            times = now == last && name == names[now.chapterIndex] ? times + 1 : 0
            last = now
            try await Task.sleep(for: .milliseconds(50))
            return times > 14
        })
    }

    @MainActor
    private static func isOnScreen(_ selector: String, in book: OpenBook) async throws -> Bool {
        try await book.open?.evaluateJavaScript("""
        (function() {
          var element = document.querySelector('\(selector)');
          if (!element) { return false; }
          var box = element.getBoundingClientRect();
          return box.right > 0 && box.bottom > 0 && box.left < innerWidth && box.top < innerHeight;
        })()
        """) as? Bool == true
    }

    @Test("The chapter that is replaced cannot use up the place in the next one", arguments: [BookLayoutMode.paged, .scroll])
    @MainActor
    func readyFromTheChapterBefore(layoutMode: BookLayoutMode) async throws {
        let book = try await Self.open(BookReaderPreferences(layoutMode: layoutMode))
        defer { book.close() }
        var reports: [BookLocator] = []
        book.controller.onProgressChange = { progress, _ in progress.bookLocator.map { reports.append($0) } }
        let archive = book.controller.archive
        let target = archive.bookProgress(chapterIndex: 1, chapterProgress: 0.5)
        let before = try #require(book.open)

        book.controller.scrubToBookProgress(target)
        before.evaluateJavaScript("""
        window.webkit.messageHandlers.taiyakuBook.postMessage(
          Object.assign({ type: 'ready', address: String(location) }, window.__taiyakuReader.computeMetrics())
        )
        """, completionHandler: nil)
        try await Self.settle(book)

        #expect(book.controller.currentSnapshot.chapterIndex == 1)
        #expect(abs(book.controller.currentSnapshot.chapterProgress - 0.5) < 0.05)
        #expect(reports.map(\.chapterIndex) == [1])
        #expect(reports.allSatisfy { abs($0.chapterProgress - 0.5) < 0.05 }, "\(reports)")
    }

    @Test("The last choice from the contents is the one that opens", arguments: [BookLayoutMode.paged, .scroll])
    @MainActor
    func contentsDuringALoad(layoutMode: BookLayoutMode) async throws {
        let book = try await Self.open(BookReaderPreferences(layoutMode: layoutMode))
        defer { book.close() }
        let choices: [[(Int, String?)]] = [
            [(1, "first"), (1, "second")],
            [(0, "b"), (1, "third"), (1, "first")],
            [(1, nil), (0, "a"), (0, "b")],
        ]
        for choice in choices {
            for (chapter, fragment) in choice {
                book.controller.navigateToTOCItem(Self.contents(chapter, fragment))
            }
            try await Self.settle(book)
            let last = try #require(choice.last)
            #expect(book.controller.currentSnapshot.chapterIndex == last.0)
            #expect(try await Self.isOnScreen("#\(last.1 ?? "")", in: book), "\(choice)")
        }
        // Asked for while the reader is already on its way to the first place in the chapter.
        for pause in [20, 60, 120, 200] {
            book.controller.navigateToTOCItem(Self.contents(0))
            try await Self.settle(book)
            book.controller.navigateToTOCItem(Self.contents(1, "second"))
            try await Task.sleep(for: .milliseconds(pause))
            book.controller.navigateToTOCItem(Self.contents(1, "third"))
            try await Self.settle(book)
            #expect(try await Self.isOnScreen("#third", in: book), "after \(pause) ms")
        }
    }

    @Test("A search step during a load ends at its match", arguments: [BookLayoutMode.paged, .scroll])
    @MainActor
    func searchDuringALoad(layoutMode: BookLayoutMode) async throws {
        let book = try await Self.open(BookReaderPreferences(layoutMode: layoutMode))
        defer { book.close() }
        let match = { (occurrence: Int) in
            EPUBSearchLocator(
                spineIndex: 1, occurrenceInChapter: occurrence, chapterTitle: "", utf16Start: 0, utf16Length: 7, chapterUTF16Length: 100
            )
        }
        book.controller.navigateToTOCItem(Self.contents(1, "third"))
        for occurrence in [2, 0, 1] {
            book.controller.navigateToSearchLocator(match(occurrence), query: "Here is", recordBackStack: false)
        }
        try await Self.settle(book)
        #expect(try await Self.isOnScreen("#second mark", in: book))
    }

    @Test("Back during a load returns to the place before it", arguments: [BookLayoutMode.paged, .scroll])
    @MainActor
    func backDuringALoad(layoutMode: BookLayoutMode) async throws {
        let book = try await Self.open(
            BookReaderPreferences(layoutMode: layoutMode),
            at: BookLocator(chapterIndex: 1, chapterProgress: 0.5, bookProgress: 0.5)
        )
        defer { book.close() }
        let before = book.controller.currentSnapshot
        for chapter in [1, 0] {
            book.controller.navigateToTOCItem(Self.contents(chapter))
            book.controller.navigateBack()
            try await Self.settle(book)
            #expect(book.controller.currentSnapshot.chapterIndex == 1)
            #expect(abs(book.controller.currentSnapshot.chapterProgress - before.chapterProgress) < 0.02)
        }
    }

    @Test("The end of a scrub is where it was let go", arguments: [BookLayoutMode.paged, .scroll])
    @MainActor
    func scrubDuringALoad(layoutMode: BookLayoutMode) async throws {
        let book = try await Self.open(BookReaderPreferences(layoutMode: layoutMode))
        defer { book.close() }
        let archive = book.controller.archive
        for pause in [0, 30, 90, 180] {
            for (chapter, progress) in [(1, 0.2), (1, 0.9), (0, 0.3), (1, 0.6)] {
                book.controller.previewScrubToBookProgress(archive.bookProgress(chapterIndex: chapter, chapterProgress: progress))
                try await Task.sleep(for: .milliseconds(pause))
            }
            book.controller.scrubToBookProgress(archive.bookProgress(chapterIndex: 1, chapterProgress: 0.4))
            try await Self.settle(book)
            #expect(book.controller.currentSnapshot.chapterIndex == 1)
            #expect(abs(book.controller.currentSnapshot.chapterProgress - 0.4) < 0.05, "with \(pause) ms between")
        }
    }

    /// A web view outside a window draws no frames, like that of an app that leaves the foreground.
    @Test("A book opened as the app leaves the foreground keeps its place", arguments: Layout.all)
    @MainActor
    func openedWithoutFrames(layout: Layout) async throws {
        // Nothing is animated in the window of a test.
        var preferences = layout.preferences
        preferences.pageTransition = .instant
        let book = try OpenBook(
            [BookPlaceOnScreenTests.chapter(isVertical: layout.isVertical)],
            language: layout.isVertical ? "ja" : "en",
            preferences: preferences,
            at: BookLocator(chapterIndex: 0, chapterProgress: 0.5, bookProgress: 0.5)
        )
        defer { book.close() }
        var reports: [Double] = []
        book.controller.onProgressChange = { progress, _ in progress.bookLocator.map { reports.append($0.chapterProgress) } }
        while book.open?.isLoading != true {
            try await Task.sleep(for: .milliseconds(1))
        }
        book.window.rootViewController = UIViewController()
        try await Task.sleep(for: .seconds(2))
        #expect(reports.isEmpty)
        book.window.rootViewController = book.controller
        #expect(try await BookContentPolicyTests.wait { book.isReady })
        _ = try await BookPlaceOnScreenTests.sentences(in: book)
        #expect(abs(book.controller.currentSnapshot.chapterProgress - 0.5) < 0.05)
        let shown = try await book.open?.evaluateJavaScript("window.__taiyakuReader.computeMetrics().progress") as? Double
        #expect(abs(try #require(shown) - 0.5) < 0.05)
        #expect(reports.isEmpty)

        book.controller.turnToNextPage()
        #expect(try await BookContentPolicyTests.wait { !reports.isEmpty })
        #expect(reports.allSatisfy { $0 > 0.45 && $0 < 0.7 }, "\(reports)")
    }
}
#endif
