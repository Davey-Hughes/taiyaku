#if canImport(UIKit)
import CoreModels
import Testing
import UIKit
import WebKit
@testable import ReaderEngine

/// The place on screen in real chapters, as WebKit lays them out and scrolls them.
@Suite(.timeLimit(.minutes(5)), .serialized)
struct BookPlaceOnScreenTests {
    typealias OpenBook = BookContentPolicyTests.OpenBook

    struct Layout: CustomTestStringConvertible, Sendable {
        var mode: BookLayoutMode
        var isVertical = false

        var preferences: BookReaderPreferences {
            BookReaderPreferences(layoutMode: mode, writingDirection: isVertical ? .vertical : .horizontal)
        }

        var testDescription: String { "\(mode)\(isVertical ? ", vertical" : "")" }

        static let all = [BookLayoutMode.paged, .scroll].flatMap {
            [Layout(mode: $0), Layout(mode: $0, isVertical: true)]
        }
    }

    /// Short paragraphs around one that fills several screens. Every sentence has a number.
    static func chapter(isVertical: Bool) -> String {
        var number = 0
        func sentences(_ count: Int) -> String {
            (0..<count).map { _ in
                number += 1
                return isVertical ? "文章の\(number)番目にあたる長い一文がここにあります。" : "This is sentence \(number) of a long chapter. "
            }.joined()
        }
        let short = { (0..<60).map { "<p>\(sentences(1 + $0 % 3))</p>" }.joined() }
        return BookContentPolicyTests.page(body: "\(short())<p>\(sentences(200))</p>\(short())")
    }

    @MainActor
    static func open(
        _ layout: Layout,
        at progress: Double,
        pageTransition: BookPageTransition = .slide
    ) async throws -> OpenBook {
        var preferences = layout.preferences
        preferences.pageTransition = pageTransition
        let book = try OpenBook(
            [chapter(isVertical: layout.isVertical)],
            language: layout.isVertical ? "ja" : "en",
            preferences: preferences,
            at: BookLocator(chapterIndex: 0, chapterProgress: progress, bookProgress: progress)
        )
        try #require(try await BookContentPolicyTests.wait { book.isReady })
        return book
    }

    /// The numbers of the sentences that are on the screen in whole or in part, once they have stopped changing.
    @MainActor
    static func sentences(in book: OpenBook) async throws -> ClosedRange<Int> {
        let script = """
        (function() {
          var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
          var numbers = [];
          var range = new Range();
          var last = 0;
          for (var node; (node = walker.nextNode());) {
            for (var match of node.nodeValue.matchAll(/[0-9]+/g)) {
              range.setStart(node, match.index);
              range.setEnd(node, match.index + match[0].length);
              var box = range.getBoundingClientRect();
              if (box.right > 0 && box.bottom > 0 && box.left < innerWidth && box.top < innerHeight) {
                numbers.push(Number(match[0]));
              }
            }
          }
          return [Math.min.apply(null, numbers), Math.max.apply(null, numbers), innerWidth, innerHeight];
        })()
        """
        var seen: [Int] = []
        var times = 0
        try #require(try await BookContentPolicyTests.wait {
            let now = (try? await book.open?.evaluateJavaScript(script) as? [Int]) ?? []
            times = now == seen ? times + 1 : 0
            seen = now
            try await Task.sleep(for: .milliseconds(60))
            return times >= 5 && now.count == 4 && now[0] <= now[1]
                && now[2] == Int(book.window.bounds.width) && now[3] == Int(book.window.bounds.height)
        }, "\(seen)")
        return seen[0]...seen[1]
    }

    /// The first and the last character of the chapter that are on the screen in whole, counted from its start. To be
    /// asked for once `sentences` has seen the page come to rest.
    @MainActor
    static func characters(in book: OpenBook) async throws -> ClosedRange<Int> {
        let script = """
        (function() {
          var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
          var range = new Range();
          var passed = 0;
          var shown = [];
          for (var node; (node = walker.nextNode());) {
            for (var index = 0; index < node.length; index++) {
              if (!node.nodeValue[index].trim()) { continue; }
              range.setStart(node, index);
              range.setEnd(node, index + 1);
              var box = range.getBoundingClientRect();
              // Not every character has a box of its own: one without has an empty one at the origin.
              if (!box.width || !box.height) { continue; }
              if (box.left > -1 && box.top > -1 && box.right < innerWidth + 1 && box.bottom < innerHeight + 1) {
                shown.push(passed + index);
              }
            }
            passed += node.length;
          }
          return [shown[0], shown[shown.length - 1]];
        })()
        """
        let ends = try #require(try await book.open?.evaluateJavaScript(script) as? [Int])
        return try #require(ends.first)...(try #require(ends.last))
    }

    @Test("Hiding the reading line in an EPUB gives its space to the text and keeps the place")
    @MainActor
    func hidingTheReadingLine() async throws {
        let layout = Layout(mode: .paged)
        let book = try await Self.open(layout, at: 0.5)
        defer { book.close() }
        let before = try await Self.sentences(in: book)
        let padding = "parseFloat(window.getComputedStyle(document.body).paddingBottom)"
        let shown = try #require(try await book.open?.evaluateJavaScript(padding) as? Double)
        let styleUpdates = book.controller.liveStyleUpdateCount

        var preferences = layout.preferences
        preferences.showsReadingLine = false
        book.controller.applyPreferences(preferences)
        // Read before any layout pass is asked for, which would restyle the page by itself.
        let now = try await Self.sentences(in: book)
        let hidden = try #require(try await book.open?.evaluateJavaScript(padding) as? Double)
        #expect(hidden < shown, "shown=\(shown) hidden=\(hidden)")
        #expect(now.overlaps(before), "\(before) to \(now)")

        // A layout pass after the style pass must find nothing left to change.
        book.controller.view.setNeedsLayout()
        book.controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        #expect(book.controller.liveStyleUpdateCount == styleUpdates + 1)
    }

    @Test("A size given to an EPUB's page outside a window reaches it when it enters one at that size")
    @MainActor
    func sizeChangedOutsideAWindow() async throws {
        let book = try await Self.open(Layout(mode: .paged), at: 0.5)
        defer { book.close() }
        // A safe area that goes and comes with the window would lay the page out by itself. An iPad's window has none
        // clear of the screen's edges, and an iPhone's has one everywhere, which the view takes back.
        book.window.frame.origin = CGPoint(x: 100, y: 100)
        let given = book.window.safeAreaInsets
        book.controller.additionalSafeAreaInsets = UIEdgeInsets(
            top: -given.top, left: -given.left, bottom: -given.bottom, right: -given.right
        )
        let before = try await Self.sentences(in: book)
        let width = "parseFloat(window.getComputedStyle(document.body).width)"
        #expect(try await book.open?.evaluateJavaScript(width) as? Double == 400)
        #expect(book.controller.view.safeAreaInsets == .zero)

        book.window.rootViewController = UIViewController()
        try #require(try await BookContentPolicyTests.wait { book.controller.view.window == nil })
        let size = CGSize(width: 500, height: 600)
        book.controller.view.frame = CGRect(origin: .zero, size: size)
        book.controller.view.layoutIfNeeded()

        book.window.frame.size = size
        book.window.rootViewController = book.controller
        let after = try await Self.sentences(in: book)
        #expect(try await book.open?.evaluateJavaScript(width) as? Double == 500)
        #expect(book.controller.view.safeAreaInsets == .zero)
        #expect(after.overlaps(before), "\(before) to \(after)")
    }

    @Test("A theme leaves the text where it is, however often it changes", arguments: Layout.all, [0.2, 0.5, 0.97])
    @MainActor
    func theme(layout: Layout, progress: Double) async throws {
        let book = try await Self.open(layout, at: progress)
        defer { book.close() }
        let before = try await Self.sentences(in: book)
        let offset = try #require(book.open).scrollView.contentOffset
        for round in 0..<6 {
            var preferences = layout.preferences
            preferences.theme = round.isMultiple(of: 2) ? .midnight : .paper
            book.controller.applyPreferences(preferences)
            #expect(try await Self.sentences(in: book) == before)
        }
        let after = try #require(book.open).scrollView.contentOffset
        #expect(abs(after.x - offset.x) < 1 && abs(after.y - offset.y) < 1, "\(offset) to \(after)")
    }

    @Test("Larger text and back keeps the text on screen and ends where it began", arguments: Layout.all, [0.2, 0.5, 0.8])
    @MainActor
    func font(layout: Layout, progress: Double) async throws {
        let book = try await Self.open(layout, at: progress)
        defer { book.close() }
        let before = try await Self.sentences(in: book)
        for size in [20.0, 24, 30, 24, 20, 18, 20, 24, 18] {
            var preferences = layout.preferences
            preferences.fontSize = size
            book.controller.applyPreferences(preferences)
            let now = try await Self.sentences(in: book)
            // The number sits mid-sentence, so the first visible text can be the tail of lowerBound - 1.
            #expect(now.overlaps((before.lowerBound - 1)...(before.lowerBound + 1)), "\(before) to \(now) at \(size)")
        }
        #expect(try await Self.sentences(in: book) == before)
    }

    @Test("Turning the screen keeps the text on it and ends where it began", arguments: Layout.all, [0.2, 0.5, 0.9, 1])
    @MainActor
    func rotation(layout: Layout, progress: Double) async throws {
        let book = try await Self.open(layout, at: progress)
        defer { book.close() }
        let before = try await Self.sentences(in: book)
        for _ in 0..<3 {
            book.window.frame.size = CGSize(width: 600, height: 400)
            let turned = try await Self.sentences(in: book)
            #expect(turned.overlaps((before.lowerBound - 1)...(before.lowerBound + 1)), "\(before) to \(turned)")
            book.window.frame.size = CGSize(width: 400, height: 600)
            #expect(try await Self.sentences(in: book) == before)
        }
    }

    @Test("A page turned just before the screen is the one that stays", arguments: Layout.all)
    @MainActor
    func turnThenRotation(layout: Layout) async throws {
        // A scroll view animates nothing in the window of a test.
        let book = try await Self.open(layout, at: 0.4, pageTransition: layout.mode == .scroll ? .instant : .slide)
        defer { book.close() }
        _ = try await Self.sentences(in: book)
        @MainActor func turn(_ change: @MainActor () -> Void) {
            let progress = book.controller.currentSnapshot.chapterProgress
            change()
            #expect(book.controller.currentSnapshot.chapterProgress != progress)
        }
        turn { book.controller.turnToNextPage() }
        let next = try await Self.sentences(in: book)
        // Not the first number on the page: the end of the sentence before it can stand there first, and the page after
        // the rotation can end between the two.
        let start = try await Self.characters(in: book).lowerBound
        turn { book.controller.turnToNextPage() }
        let afterNext = try await Self.sentences(in: book)
        turn { book.controller.turnToPreviousPage() }
        book.window.frame.size = CGSize(width: 600, height: 400)
        let turned = try await Self.sentences(in: book)
        let characters = try await Self.characters(in: book)
        #expect(characters.contains(start), "\(start) in \(characters), \(next) to \(turned)")
        #expect(next.lowerBound < afterNext.lowerBound)
        book.window.frame.size = CGSize(width: 400, height: 600)
        #expect(try await Self.sentences(in: book) == next)
        turn { book.controller.turnToNextPage() }
        #expect(try await Self.sentences(in: book) == afterNext)
    }

    @Test("Toggling horizontal and vertical writing direction in Scroll layout keeps the text on screen")
    @MainActor
    func scrollWritingDirectionToggleKeepsPlace() async throws {
        var preferences = BookReaderPreferences(layoutMode: .scroll, writingDirection: .horizontal)
        preferences.pageTransition = .instant
        let book = try OpenBook(
            [Self.chapter(isVertical: true)],
            language: "ja",
            preferences: preferences,
            at: BookLocator(chapterIndex: 0, chapterProgress: 0.5, bookProgress: 0.5)
        )
        defer { book.close() }
        try #require(try await BookContentPolicyTests.wait { book.isReady })

        let before = try await Self.sentences(in: book)
        #expect(before.lowerBound > 50, "Expected mid-chapter sentences at 50%, saw \(before)")

        preferences.writingDirection = .vertical
        book.controller.applyPreferences(preferences)
        let vertical = try await Self.sentences(in: book)
        #expect(
            vertical.overlaps((before.lowerBound - 1)...(before.lowerBound + 1)),
            "Horizontal -> vertical scroll lost place: \(before) to \(vertical)"
        )
        #expect(book.controller.currentSnapshot.chapterProgress > 0.2)

        preferences.writingDirection = .horizontal
        book.controller.applyPreferences(preferences)
        let back = try await Self.sentences(in: book)
        #expect(
            back.overlaps((before.lowerBound - 1)...(before.lowerBound + 1)),
            "Vertical -> horizontal scroll lost place: \(vertical) to \(back)"
        )
        #expect(book.controller.currentSnapshot.chapterProgress > 0.2)
    }
}
#endif
