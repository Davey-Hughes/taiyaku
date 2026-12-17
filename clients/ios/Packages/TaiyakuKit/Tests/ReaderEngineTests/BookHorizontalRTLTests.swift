import CoreModels
import Foundation
import JavaScriptCore
import Testing
@testable import ReaderEngine

@Suite("BookHorizontalRTLTests")
struct BookHorizontalRTLTests {
    private static func makeBridgeContext(
        isPaged: Bool,
        bodyDirection: String,
        rootDirection: String = "ltr",
        viewportWidth: Double = 400,
        viewportHeight: Double = 600,
        scrollWidth: Double = 1200,
        scrollHeight: Double = 2400
    ) throws -> JSContext {
        let context = try #require(JSContext())
        context.evaluateScript("""
        var scrollCalls = [];
        var window = {
          innerWidth: \(viewportWidth),
          innerHeight: \(viewportHeight),
          scrollX: 0,
          scrollY: 0,
          location: { href: 'taiyaku-epub://book/ch1.xhtml' },
          scrollTo: function(x, y) {
            this.scrollX = x;
            this.scrollY = y;
            scrollCalls.push([x, y]);
          },
          getComputedStyle: function(el) {
            if (el === document.body) { return { direction: '\(bodyDirection)' }; }
            if (el === document.documentElement) { return { direction: '\(rootDirection)' }; }
            return { direction: 'ltr' };
          },
          requestAnimationFrame: function() {},
          addEventListener: function() {}
        };
        var appendedRootChildren = [];
        var appendedBodyChildren = [];
        function makeEl(tag) {
          return {
            tagName: tag,
            style: {},
            parentNode: null,
            setAttribute: function(k, v) { this[k] = v; },
            removeChild: function(c) { c.parentNode = null; }
          };
        }
        var document = {
          documentElement: {
            scrollWidth: \(scrollWidth),
            scrollHeight: \(scrollHeight),
            style: {},
            appendChild: function(c) { c.parentNode = this; appendedRootChildren.push(c); }
          },
          body: {
            scrollWidth: \(scrollWidth),
            scrollHeight: \(scrollHeight),
            style: {},
            appendChild: function(c) { c.parentNode = this; appendedBodyChildren.push(c); }
          },
          readyState: 'complete',
          getElementById: function() { return null; },
          createElement: makeEl,
          createElementNS: function(_, tag) { return makeEl(tag); },
          addEventListener: function() {}
        };
        """)
        let script = BookThemeCSSGenerator.makeBridgeScript(
            viewportWidth: viewportWidth,
            viewportHeight: viewportHeight,
            isPaged: isPaged,
            isVertical: false
        )
        context.evaluateScript(script)
        return context
    }

    @Test("Horizontal RTL Paged bridge reports isRTL and scrolls via negative scrollX")
    func horizontalRTLPagedAxisMath() throws {
        let context = try Self.makeBridgeContext(
            isPaged: true,
            bodyDirection: "rtl",
            rootDirection: "rtl"
        )
        let start = try #require(context.evaluateScript("window.__taiyakuReader.computeMetrics()").toDictionary())
        #expect((start["isRTL"] as? Bool) == true)
        #expect((start["pageCount"] as? NSNumber)?.intValue == 3)
        #expect((start["currentPage"] as? NSNumber)?.intValue == 0)
        #expect((start["progress"] as? NSNumber)?.doubleValue == 0.0)

        let mid = try #require(context.evaluateScript("window.__taiyakuReader.scrollToProgress(0.5)").toDictionary())
        #expect(context.evaluateScript("window.scrollX").toDouble() == -400.0)
        #expect((mid["currentPage"] as? NSNumber)?.intValue == 1)
        #expect((mid["progress"] as? NSNumber)?.doubleValue == 0.5)

        let end = try #require(context.evaluateScript("window.__taiyakuReader.scrollToProgress(1.0)").toDictionary())
        #expect(context.evaluateScript("window.scrollX").toDouble() == -800.0)
        #expect((end["currentPage"] as? NSNumber)?.intValue == 2)
        #expect((end["progress"] as? NSNumber)?.doubleValue == 1.0)
    }

    @Test("Horizontal RTL Scroll bridge reports isRTL while scrolling vertically top-to-bottom")
    func horizontalRTLScrollAxisRemainsVertical() throws {
        let context = try Self.makeBridgeContext(
            isPaged: false,
            bodyDirection: "rtl",
            rootDirection: "rtl",
            viewportWidth: 400,
            viewportHeight: 600,
            scrollWidth: 400,
            scrollHeight: 2400
        )
        let start = try #require(context.evaluateScript("window.__taiyakuReader.computeMetrics()").toDictionary())
        #expect((start["isRTL"] as? Bool) == true)
        #expect((start["progress"] as? NSNumber)?.doubleValue == 0.0)
        #expect((start["maxScroll"] as? NSNumber)?.doubleValue == 1800.0)

        let mid = try #require(context.evaluateScript("window.__taiyakuReader.scrollToProgress(0.5)").toDictionary())
        #expect(context.evaluateScript("window.scrollX").toDouble() == 0.0)
        #expect(context.evaluateScript("window.scrollY").toDouble() == 900.0)
        #expect((mid["progress"] as? NSNumber)?.doubleValue == 0.5)
    }

    @Test("LTR Paged bridge reports isRTL false and scrolls via positive scrollX")
    func horizontalLTRPagedUnchanged() throws {
        let context = try Self.makeBridgeContext(
            isPaged: true,
            bodyDirection: "ltr",
            rootDirection: "ltr"
        )
        let start = try #require(context.evaluateScript("window.__taiyakuReader.computeMetrics()").toDictionary())
        #expect((start["isRTL"] as? Bool) == false)

        let mid = try #require(context.evaluateScript("window.__taiyakuReader.scrollToProgress(0.5)").toDictionary())
        #expect(context.evaluateScript("window.scrollX").toDouble() == 400.0)
        #expect((mid["currentPage"] as? NSNumber)?.intValue == 1)
    }

    @Test("Body dir=ltr overrides html dir=rtl")
    func bodyLTROverridesHTMLRTL() throws {
        let context = try Self.makeBridgeContext(
            isPaged: true,
            bodyDirection: "ltr",
            rootDirection: "rtl"
        )
        let start = try #require(context.evaluateScript("window.__taiyakuReader.computeMetrics()").toDictionary())
        #expect((start["isRTL"] as? Bool) == false)

        let mid = try #require(context.evaluateScript("window.__taiyakuReader.scrollToProgress(0.5)").toDictionary())
        #expect(context.evaluateScript("window.scrollX").toDouble() == 400.0)
        #expect((mid["currentPage"] as? NSNumber)?.intValue == 1)
    }
}

#if canImport(UIKit)
import UIKit
import WebKit

@Suite(.timeLimit(.minutes(5)), .serialized)
struct BookHorizontalRTLOnScreenTests {
    typealias OpenBook = BookContentPolicyTests.OpenBook

    enum DirPlacement: String, CaseIterable, CustomTestStringConvertible, Sendable {
        case html
        case body

        var testDescription: String { "dir=\"rtl\" on <\(rawValue)>" }
    }

    private static func rtlChapter(
        placement: DirPlacement,
        startNumber: Int = 1,
        count: Int = 60
    ) -> String {
        let paragraphs = (startNumber..<(startNumber + count)).map { n in
            "<p>الفقرة رقم \(n) من هذا الفصل العربي الطويل لاختبار اتجاه القراءة من اليمين إلى اليسار والتنقل بين الصفحات بالترتيب الصحيح.</p>"
        }.joined()
        let htmlAttr = placement == .html ? #" dir="rtl" lang="ar""# : #" lang="ar""#
        let bodyAttr = placement == .body ? #" dir="rtl""# : ""
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"\(htmlAttr)>
        <head><meta charset="utf-8"/><title>RTL</title></head>
        <body\(bodyAttr)>\(paragraphs)</body>
        </html>
        """
    }

    @MainActor
    private static func visibleParagraphNumbers(in book: OpenBook) async throws -> ClosedRange<Int> {
        let script = """
        (function() {
          var ps = document.querySelectorAll('p');
          var nums = [];
          for (var i = 0; i < ps.length; i++) {
            var rects = ps[i].getClientRects();
            for (var j = 0; j < rects.length; j++) {
              var r = rects[j];
              if (r.width > 0 && r.height > 0 && r.right > 1 && r.left < innerWidth - 1 && r.bottom > 1 && r.top < innerHeight - 1) {
                var m = ps[i].textContent.match(/[0-9]+/);
                if (m) { nums.push(Number(m[0])); }
                break;
              }
            }
          }
          if (!nums.length) { return []; }
          return [Math.min.apply(null, nums), Math.max.apply(null, nums)];
        })()
        """
        var seen: [Int] = []
        var stable = 0
        try #require(try await BookContentPolicyTests.wait {
            let now = (try? await book.open?.evaluateJavaScript(script) as? [Int]) ?? []
            stable = (now == seen && now.count == 2) ? stable + 1 : 0
            seen = now
            try await Task.sleep(for: .milliseconds(50))
            return stable >= 4 && seen.count == 2
        }, "visibleParagraphNumbers did not stabilize: \(seen)")
        return seen[0]...seen[1]
    }

    @Test("Horizontal RTL book opens at paragraph 1, pages forward in reading order, and saves rising progress", arguments: DirPlacement.allCases)
    @MainActor
    func opensAtFirstPageAndPagesForward(placement: DirPlacement) async throws {
        var preferences = BookReaderPreferences(layoutMode: .paged)
        preferences.pageTransition = .instant

        let chapters = [
            Self.rtlChapter(placement: placement, startNumber: 1, count: 60),
            Self.rtlChapter(placement: placement, startNumber: 101, count: 40),
        ]
        let book = try OpenBook(chapters, language: "ar", preferences: preferences)
        defer { book.close() }

        var reports: [ReadingProgress] = []
        book.controller.onProgressChange = { progress, _ in
            reports.append(progress)
        }

        try #require(try await BookContentPolicyTests.wait { book.isReady })

        let snapshot0 = book.controller.currentSnapshot
        #expect(snapshot0.isRTL, "Expected snapshot.isRTL to be true for \(placement)")
        #expect(!snapshot0.isVertical, "Horizontal RTL book must not be vertical")
        #expect(snapshot0.pageInChapter == 0)
        #expect(snapshot0.pagesInChapter > 3)

        let p0 = try await Self.visibleParagraphNumbers(in: book)
        #expect(p0.lowerBound == 1, "Expected page 1 to start at paragraph 1, saw \(p0)")

        // Turn forward twice and verify paragraph numbers and saved progress both rise.
        book.controller.turnToNextPage()
        let p1 = try await Self.visibleParagraphNumbers(in: book)
        #expect(p1.lowerBound > p0.lowerBound, "Next page should advance paragraph order: \(p0) -> \(p1)")
        let progress1 = try #require(reports.last?.bookLocator?.chapterProgress)

        book.controller.turnToNextPage()
        let p2 = try await Self.visibleParagraphNumbers(in: book)
        #expect(p2.lowerBound > p1.lowerBound, "Second turn should advance further: \(p1) -> \(p2)")
        let progress2 = try #require(reports.last?.bookLocator?.chapterProgress)
        #expect(progress2 > progress1, "Saved progress must rise: \(progress1) -> \(progress2)")

        // Tap left zone should advance forward in RTL; right zone should go back.
        #expect(BookTapZoneCalculator.action(forXFraction: 0.1, isRTL: snapshot0.isRTL) == .nextPage)
        #expect(BookTapZoneCalculator.action(forXFraction: 0.9, isRTL: snapshot0.isRTL) == .previousPage)

        // Scrub to 50% of chapter 0 (bookProgress ~ 0.3) and verify middle paragraphs.
        let ch0MidBookProgress = book.controller.archive.bookProgress(chapterIndex: 0, chapterProgress: 0.5)
        book.controller.scrubToBookProgress(ch0MidBookProgress)
        let pMid = try await Self.visibleParagraphNumbers(in: book)
        #expect(pMid.lowerBound > 15 && pMid.upperBound < 50, "Expected middle paragraphs at 50%, saw \(pMid)")

        // Turn to next chapter and verify it opens at paragraph 101 (first page of chapter 2).
        book.controller.turnToNextChapter()
        try #require(try await BookContentPolicyTests.wait {
            book.controller.currentSnapshot.chapterIndex == 1 && book.controller.currentSnapshot.pageInChapter == 0
        })
        let ch2p0 = try await Self.visibleParagraphNumbers(in: book)
        #expect(ch2p0.lowerBound == 101, "Expected chapter 2 to start at paragraph 101, saw \(ch2p0)")
    }

    @Test("Horizontal RTL book keeps saved position on reopen and across theme/font updates")
    @MainActor
    func reopenAndStyleKeepPlace() async throws {
        var preferences = BookReaderPreferences(layoutMode: .paged)
        preferences.pageTransition = .instant

        let book = try OpenBook(
            [Self.rtlChapter(placement: .html, startNumber: 1, count: 60)],
            language: "ar",
            preferences: preferences,
            at: BookLocator(chapterIndex: 0, chapterProgress: 0.5, bookProgress: 0.5)
        )
        defer { book.close() }
        try #require(try await BookContentPolicyTests.wait { book.isReady })

        let before = try await Self.visibleParagraphNumbers(in: book)
        #expect(before.lowerBound > 15 && before.upperBound < 50, "Reopening at 50% should land near middle, saw \(before)")

        preferences.theme = .midnight
        book.controller.applyPreferences(preferences)
        let afterTheme = try await Self.visibleParagraphNumbers(in: book)
        #expect(afterTheme == before, "Theme change shifted RTL place: \(before) -> \(afterTheme)")
    }

    @Test("Horizontal RTL arrow keys and swipe math move forward to the left and backward to the right")
    @MainActor
    func arrowKeysAndSwipeFollowRTL() async throws {
        var preferences = BookReaderPreferences(layoutMode: .paged)
        preferences.pageTransition = .instant

        let book = try OpenBook(
            [Self.rtlChapter(placement: .html, startNumber: 1, count: 60)],
            language: "ar",
            preferences: preferences
        )
        defer { book.close() }
        try #require(try await BookContentPolicyTests.wait { book.isReady })

        let commands = try #require(book.controller.keyCommands)
        let leftAction = try #require(commands.first { $0.input == UIKeyCommand.inputLeftArrow }?.action)
        let rightAction = try #require(commands.first { $0.input == UIKeyCommand.inputRightArrow }?.action)

        let p0 = try await Self.visibleParagraphNumbers(in: book)
        #expect(p0.lowerBound == 1)

        // Left arrow advances forward in horizontal RTL.
        book.controller.perform(leftAction)
        let p1 = try await Self.visibleParagraphNumbers(in: book)
        #expect(book.controller.currentSnapshot.pageInChapter == 1)
        #expect(p1.lowerBound > p0.lowerBound)

        // Right arrow retreats back to page 0.
        book.controller.perform(rightAction)
        let pBack = try await Self.visibleParagraphNumbers(in: book)
        #expect(book.controller.currentSnapshot.pageInChapter == 0)
        #expect(pBack.lowerBound == 1)

        // Swipe math with snapshot.isRTL commits next on rightward drag (+velocity) and previous on leftward (-velocity).
        let rtl = book.controller.currentSnapshot.isRTL
        #expect(rtl)
        #expect(BookBoundarySwipeMath.shouldCommit(progress: 0.6, fingerVelocityX: 400, viewportWidth: 400, direction: .next, isRTL: rtl))
        #expect(!BookBoundarySwipeMath.shouldCommit(progress: 0.6, fingerVelocityX: -400, viewportWidth: 400, direction: .next, isRTL: rtl))
        #expect(BookBoundarySwipeMath.shouldCommit(progress: 0.6, fingerVelocityX: -400, viewportWidth: 400, direction: .previous, isRTL: rtl))
    }

    @Test("Horizontal RTL in Scroll layout opens at paragraph 1 and scrolls downward with rising progress")
    @MainActor
    func horizontalRTLScrollLayout() async throws {
        var preferences = BookReaderPreferences(layoutMode: .scroll)
        preferences.pageTransition = .instant

        let book = try OpenBook(
            [Self.rtlChapter(placement: .html, startNumber: 1, count: 60)],
            language: "ar",
            preferences: preferences
        )
        defer { book.close() }

        var reports: [ReadingProgress] = []
        book.controller.onProgressChange = { progress, _ in
            reports.append(progress)
        }
        try #require(try await BookContentPolicyTests.wait { book.isReady })

        let p0 = try await Self.visibleParagraphNumbers(in: book)
        #expect(p0.lowerBound == 1)
        #expect(book.controller.currentSnapshot.isRTL)
        #expect(!book.controller.currentSnapshot.isVertical)

        book.controller.turnToNextPage()
        let p1 = try await Self.visibleParagraphNumbers(in: book)
        #expect(p1.lowerBound > p0.lowerBound)
        let saved = try #require(reports.last?.bookLocator?.chapterProgress)
        #expect(saved > 0.0)
    }

    @Test("Horizontal RTL in 2-column iPad width opens at paragraph 1 and reaches the final paragraph")
    @MainActor
    func horizontalRTLTwoColumnSpread() async throws {
        var preferences = BookReaderPreferences(layoutMode: .paged)
        preferences.pageTransition = .instant
        preferences.twoColumnOnWideScreens = true

        let book = try OpenBook(
            [Self.rtlChapter(placement: .html, startNumber: 1, count: 60)],
            language: "ar",
            preferences: preferences
        )
        defer { book.close() }
        book.window.frame = CGRect(x: 0, y: 0, width: 1024, height: 768)
        book.window.layoutIfNeeded()
        try #require(try await BookContentPolicyTests.wait { book.isReady })

        let p0 = try await Self.visibleParagraphNumbers(in: book)
        #expect(p0.lowerBound == 1, "Expected 2-column RTL to start at paragraph 1, saw \(p0)")

        book.controller.scrubToBookProgress(1.0)
        let pEnd = try await Self.visibleParagraphNumbers(in: book)
        #expect(pEnd.upperBound == 60, "Expected final 2-column RTL spread to show paragraph 60, saw \(pEnd)")
    }

    @Test("Horizontal RTL chapter whose text starts on page 2 keeps its chapter style")
    @MainActor
    func horizontalRTLTextOnPageTwoKeepsChapterStyle() async throws {
        var preferences = BookReaderPreferences(layoutMode: .paged)
        preferences.pageTransition = .instant
        let paragraphs = (1...25).map { n in
            "<p class=\"mark\">الفقرة رقم \(n) من الفصل لاختبار الحفاظ على التنسيق عندما يبدأ النص في الصفحة الثانية.</p>"
        }.joined()
        let chapter = """
        <?xml version="1.0" encoding="utf-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" dir="rtl" lang="ar">
        <head>
          <meta charset="utf-8"/>
          <title>RTL Page 2</title>
          <style id="book-style">.mark { font-style: italic; }</style>
        </head>
        <body>
          <div style="height: 10px; break-after: column; -webkit-column-break-after: always;"></div>
          \(paragraphs)
        </body>
        </html>
        """
        let book = try OpenBook([chapter], language: "ar", preferences: preferences)
        defer { book.close() }
        try #require(try await BookContentPolicyTests.wait { book.isReady })

        let hasBookStyle = try await book.open?.evaluateJavaScript("document.getElementById('book-style') !== null") as? Bool
        #expect(hasBookStyle == true, "Sight check must not strip chapter styles when horizontal RTL text begins on page 2")
    }

    @Test("Mixed LTR to horizontal RTL preloaded chapter transitions preserve outgoing direction and offset", arguments: [BookPageTransition.fade, .slide])
    @MainActor
    func mixedDirectionPreloadedChapterTransition(transition: BookPageTransition) async throws {
        var preferences = BookReaderPreferences(layoutMode: .paged)
        preferences.pageTransition = transition

        let ltrParagraphs = (1...60).map { n in
            "<p>Paragraph \(n) of an English frontmatter chapter spanning several pages in left-to-right paged layout.</p>"
        }.joined()
        let ltrChapter = """
        <?xml version="1.0" encoding="utf-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" lang="en">
        <head><meta charset="utf-8"/><title>LTR</title></head>
        <body>\(ltrParagraphs)</body>
        </html>
        """
        let rtlChapter = Self.rtlChapter(placement: .html, startNumber: 101, count: 60)

        let book = try OpenBook(
            [ltrChapter, rtlChapter],
            language: "ar",
            preferences: preferences,
            at: BookLocator(chapterIndex: 0, chapterProgress: 1.0, bookProgress: 0.5)
        )
        defer { book.close() }
        try #require(try await BookContentPolicyTests.wait { book.isReady })

        let ltrLastPage = book.controller.currentSnapshot.pageInChapter
        let ltrPageCount = book.controller.currentSnapshot.pagesInChapter
        #expect(ltrPageCount > 2)
        #expect(ltrLastPage == ltrPageCount - 1)
        #expect(!book.controller.currentSnapshot.isRTL)

        // Wait until the adjacent RTL chapter is preloaded so turnToNextPage promotes the slot.
        try #require(try await BookContentPolicyTests.wait {
            book.preloaded("c1.xhtml") != nil
        })
        try await Task.sleep(for: .milliseconds(250))

        // Advance from LTR chapter 0 into preloaded RTL chapter 1.
        book.controller.turnToNextPage()
        if transition == .slide {
            // Leaving LTR chapter 0 forwards brings chapter 1 in from the right (+width), keeping the
            // outgoing chapter's slide sign rather than flipping to -width after promotion.
            let incomingTx = try #require(book.open?.transform.tx)
            #expect(incomingTx > 0 && incomingTx <= book.window.bounds.width + 2.0, "Incoming webView transform flipped sign: tx=\(incomingTx)")
        }
        try #require(try await BookContentPolicyTests.wait {
            book.controller.currentSnapshot.chapterIndex == 1
                && book.controller.currentSnapshot.isRTL
                && abs(book.open?.transform.tx ?? 999) < 0.5
        })
        let rtlFirst = try await Self.visibleParagraphNumbers(in: book)
        #expect(rtlFirst.lowerBound == 101, "Expected RTL chapter 1 to open on paragraph 101, saw \(rtlFirst)")

        // Wait briefly for transition cleanup so outgoing LTR chapter 0 is retired into previousChapterSlot.
        try await Task.sleep(for: .milliseconds(500))

        // Retreat back to LTR chapter 0 and verify its direction and last-page offset were preserved.
        book.controller.turnToPreviousPage()
        try #require(try await BookContentPolicyTests.wait {
            book.controller.currentSnapshot.chapterIndex == 0
                && abs(book.open?.transform.tx ?? 999) < 0.5
        })
        #expect(!book.controller.currentSnapshot.isRTL, "Returning to LTR chapter 0 must restore isRTL == false")
        #expect(book.controller.currentSnapshot.pageInChapter == ltrLastPage)
        let returnedOffsetX = try #require(book.open?.scrollView.contentOffset.x)
        #expect(returnedOffsetX > 100, "Returning to final page of LTR chapter 0 must not snap to x=0, got \(returnedOffsetX)")
        let ltrEnd = try await Self.visibleParagraphNumbers(in: book)
        #expect(ltrEnd.upperBound == 60, "Expected final page of LTR chapter 0 to show paragraph 60, saw \(ltrEnd)")
    }
}
#endif
