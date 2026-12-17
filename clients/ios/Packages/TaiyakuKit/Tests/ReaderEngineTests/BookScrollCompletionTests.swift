import CoreModels
import Foundation
import JavaScriptCore
import Testing
@testable import ReaderEngine

@Suite("BookScrollCompletionTests")
struct BookScrollCompletionTests {
    @Test("Scroll layout finishes an unscrollable last section, and not an earlier section")
    func scrollUnscrollableLastSection() {
        #expect(
            BookChapterBoundaryDetector.isAtBookEnd(
                chapterIndex: 2,
                chapterCount: 3,
                layoutMode: .scroll,
                pageInChapter: 0,
                pagesInChapter: 1,
                chapterProgress: 0.0,
                scrollMaxOffset: 0.0
            )
        )
        #expect(
            BookChapterBoundaryDetector.isAtBookEnd(
                chapterIndex: 2,
                chapterCount: 3,
                layoutMode: .scroll,
                pageInChapter: 0,
                pagesInChapter: 1,
                chapterProgress: 0.0,
                scrollMaxOffset: BookChapterBoundaryDetector.unscrollableScrollTolerance
            )
        )
        #expect(
            !BookChapterBoundaryDetector.isAtBookEnd(
                chapterIndex: 1,
                chapterCount: 3,
                layoutMode: .scroll,
                pageInChapter: 0,
                pagesInChapter: 1,
                chapterProgress: 0.0,
                scrollMaxOffset: 0.0
            )
        )
    }

    @Test("Scroll layout waits for the end of a scrollable last section")
    func scrollScrollableLastSection() {
        #expect(
            !BookChapterBoundaryDetector.isAtBookEnd(
                chapterIndex: 2,
                chapterCount: 3,
                layoutMode: .scroll,
                pageInChapter: 0,
                pagesInChapter: 1,
                chapterProgress: 0.0,
                scrollMaxOffset: 400.0
            )
        )
        #expect(
            !BookChapterBoundaryDetector.isAtBookEnd(
                chapterIndex: 2,
                chapterCount: 3,
                layoutMode: .scroll,
                pageInChapter: 0,
                pagesInChapter: 1,
                chapterProgress: 0.0,
                scrollMaxOffset: nil
            )
        )
        #expect(
            BookChapterBoundaryDetector.isAtBookEnd(
                chapterIndex: 2,
                chapterCount: 3,
                layoutMode: .scroll,
                pageInChapter: 0,
                pagesInChapter: 1,
                chapterProgress: 0.96,
                scrollMaxOffset: 400.0
            )
        )
    }

    @Test("Paged layout and empty spine keep existing completion rules")
    func pagedAndEmptySpine() {
        #expect(
            !BookChapterBoundaryDetector.isAtBookEnd(
                chapterIndex: 0,
                chapterCount: 0,
                layoutMode: .scroll,
                pageInChapter: 0,
                pagesInChapter: 1,
                chapterProgress: 1.0,
                scrollMaxOffset: 0.0
            )
        )
        #expect(
            BookChapterBoundaryDetector.isAtBookEnd(
                chapterIndex: 2,
                chapterCount: 3,
                layoutMode: .paged,
                pageInChapter: 0,
                pagesInChapter: 1,
                chapterProgress: 0.0,
                scrollMaxOffset: nil
            )
        )
        #expect(
            !BookChapterBoundaryDetector.isAtBookEnd(
                chapterIndex: 2,
                chapterCount: 3,
                layoutMode: .paged,
                pageInChapter: 1,
                pagesInChapter: 3,
                chapterProgress: 0.5,
                scrollMaxOffset: nil
            )
        )
        #expect(
            BookChapterBoundaryDetector.isAtBookEnd(
                chapterIndex: 2,
                chapterCount: 3,
                layoutMode: .paged,
                pageInChapter: 2,
                pagesInChapter: 3,
                chapterProgress: 1.0,
                scrollMaxOffset: nil
            )
        )
    }

    @Test("Scroll bridge computeMetrics reports maxScroll 0 when content fits viewport")
    func bridgeReportsMaxScrollInScrollLayout() throws {
        let context = try #require(JSContext())
        context.evaluateScript("""
        var window = {
          innerWidth: 390,
          innerHeight: 700,
          scrollX: 0,
          scrollY: 0,
          location: { href: 'taiyaku-epub://book/ch3.xhtml' },
          scrollTo: function(x, y) { this.scrollX = x; this.scrollY = y; },
          requestAnimationFrame: function() {},
          addEventListener: function() {}
        };
        var document = {
          documentElement: { scrollWidth: 390, scrollHeight: 500 },
          body: { scrollWidth: 390, scrollHeight: 240 },
          readyState: 'complete',
          getElementById: function() { return null; },
          addEventListener: function() {}
        };
        """)
        let script = BookThemeCSSGenerator.makeBridgeScript(
            viewportWidth: 390,
            viewportHeight: 700,
            isPaged: false,
            isVertical: false
        )
        context.evaluateScript(script)
        let shortMetrics = try #require(context.evaluateScript("window.__taiyakuReader.computeMetrics()").toDictionary())
        #expect((shortMetrics["maxScroll"] as? NSNumber)?.doubleValue == 0.0)
        #expect((shortMetrics["progress"] as? NSNumber)?.doubleValue == 0.0)

        context.evaluateScript("document.documentElement.scrollHeight = 1400; document.body.scrollHeight = 1400;")
        let tallMetrics = try #require(context.evaluateScript("window.__taiyakuReader.computeMetrics()").toDictionary())
        #expect((tallMetrics["maxScroll"] as? NSNumber)?.doubleValue == 700.0)
    }
}

#if canImport(UIKit)
import UIKit
import WebKit

@Suite(.timeLimit(.minutes(5)), .serialized)
struct BookScrollCompletionOnScreenTests {
    typealias OpenBook = BookContentPolicyTests.OpenBook

    private static func shortChapter(_ text: String) -> String {
        BookContentPolicyTests.page(body: "<p>\(text)</p>")
    }

    private static func tallChapter(paragraphs: Int = 80, vertical: Bool = false) -> String {
        let body = (1...paragraphs).map { index in
            vertical
                ? "<p>第\(index)段落の本文がここに続きます。縦書きのスクロール表示で複数画面になる十分な長さを持たせています。</p>"
                : "<p>Paragraph \(index) with enough words to ensure this chapter spans several screens in scroll layout.</p>"
        }.joined()
        return BookContentPolicyTests.page(body: body)
    }

    @Test("Reaching a short last section in Scroll layout marks the book finished, and not before", arguments: [false, true])
    @MainActor
    func shortLastSectionFinishesWhenReached(isVertical: Bool) async throws {
        var preferences = BookReaderPreferences(
            layoutMode: .scroll,
            writingDirection: isVertical ? .vertical : .horizontal
        )
        preferences.pageTransition = .instant

        let chapters = [
            Self.shortChapter(isVertical ? "最初の章です。" : "First short chapter."),
            Self.shortChapter(isVertical ? "二番目の章です。" : "Second short chapter."),
            Self.shortChapter(isVertical ? "奥付です。" : "Colophon."),
        ]
        let book = try OpenBook(
            chapters,
            language: isVertical ? "ja" : "en",
            preferences: preferences
        )
        defer { book.close() }

        var reports: [ReadingProgress] = []
        book.controller.onProgressChange = { progress, _ in
            reports.append(progress)
        }

        try #require(try await BookContentPolicyTests.wait { book.isReady })

        // Reaching chapter 1 (middle short section) must not complete the book.
        book.controller.turnToNextChapter()
        try #require(try await BookContentPolicyTests.wait {
            reports.contains { $0.bookLocator?.chapterIndex == 1 }
        })
        let middleReport = try #require(reports.last { $0.bookLocator?.chapterIndex == 1 })
        #expect(!middleReport.isCompleted)

        // Reaching chapter 2 (final short section that fits the screen) must complete the book.
        book.controller.turnToNextChapter()
        try #require(try await BookContentPolicyTests.wait {
            reports.contains { $0.bookLocator?.chapterIndex == 2 }
        })
        let finalReport = try #require(reports.last { $0.bookLocator?.chapterIndex == 2 })
        #expect(finalReport.isCompleted, "Expected short last section in scroll layout to finish the book")
        #expect(finalReport.bookLocator?.bookProgress == 1.0)
    }

    @Test("A scrollable last section in Scroll layout does not finish until scrolled to the end")
    @MainActor
    func scrollableLastSectionWaitsForEnd() async throws {
        var preferences = BookReaderPreferences(
            layoutMode: .scroll,
            writingDirection: .horizontal
        )
        preferences.pageTransition = .instant

        let chapters = [
            Self.shortChapter("Chapter one."),
            Self.tallChapter(paragraphs: 80, vertical: false),
        ]
        let book = try OpenBook(chapters, language: "en", preferences: preferences)
        defer { book.close() }

        var reports: [ReadingProgress] = []
        book.controller.onProgressChange = { progress, _ in
            reports.append(progress)
        }

        try #require(try await BookContentPolicyTests.wait { book.isReady })

        book.controller.turnToNextChapter()
        try #require(try await BookContentPolicyTests.wait {
            reports.contains { $0.bookLocator?.chapterIndex == 1 }
        })
        let topReport = try #require(reports.last { $0.bookLocator?.chapterIndex == 1 })
        #expect(!topReport.isCompleted, "Scrollable last section must not finish at top")

        // Scroll to the end of the last section.
        book.controller.scrubToBookProgress(1.0)
        try #require(try await BookContentPolicyTests.wait {
            reports.contains { $0.bookLocator?.chapterIndex == 1 && $0.isCompleted }
        })
        let endReport = try #require(reports.last { $0.bookLocator?.chapterIndex == 1 })
        #expect(endReport.isCompleted)
        #expect(endReport.bookLocator?.bookProgress == 1.0)
    }
}
#endif
