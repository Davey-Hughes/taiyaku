#if canImport(UIKit)
import CoreModels
import Testing
import TestSupport
import UIKit
import UIKit.UIGestureRecognizerSubclass
@testable import ReaderEngine

/// What a finger does on the pages of an EPUB: a swipe over the end of a chapter, and a tap.
@Suite(.timeLimit(.minutes(3)), .serialized)
@MainActor
struct BookChapterSwipeTests {
    enum Writing: CaseIterable, CustomTestStringConvertible, Sendable {
        case leftToRight, rightToLeft
        var testDescription: String { self == .leftToRight ? "left to right" : "right to left" }
    }

    enum Side: CaseIterable, Sendable {
        case previous, next
    }

    @Test("A swipe past a chapter's last page opens the next chapter", arguments: Writing.allCases)
    func aSwipeOpensTheNextChapter(_ writing: Writing) async throws {
        let book = try await SwipedBook.open(writing, .next)
        defer { book.close() }

        await book.pull(.next, by: 300)
        book.letGo()

        let place = await book.restingPlace()
        #expect(place.chapter == 1 && place.page == 0 && place.lines?.lowerBound == 101, "\(place)")
        #expect(book.reports == ["1: 0.0"])
    }

    @Test("A short pull springs back", arguments: Writing.allCases, Side.allCases)
    func aShortPullSpringsBack(_ writing: Writing, _ side: Side) async throws {
        let book = try await SwipedBook.open(writing, side)
        defer { book.close() }
        let start = await book.restingPlace()

        await book.pull(side, by: 100)
        book.letGo()

        let place = await book.restingPlace()
        #expect(place == start)
        #expect(book.reports.isEmpty, "\(book.reports)")
    }

    @Test("A quick flick over a short way opens the next chapter too", arguments: Writing.allCases)
    func aFlickOpensTheNextChapter(_ writing: Writing) async throws {
        let book = try await SwipedBook.open(writing, .next)
        defer { book.close() }

        await book.pull(.next, by: 100)
        book.letGo(speed: 800)

        let place = await book.restingPlace()
        #expect(place.chapter == 1 && place.page == 0 && place.lines?.lowerBound == 101, "\(place)")
    }

    @Test("A swipe back from a chapter's first page lands on the last page of the one before", arguments: Writing.allCases)
    func aSwipeBackLandsOnTheLastPage(_ writing: Writing) async throws {
        let book = try await SwipedBook.open(writing, .previous)
        defer { book.close() }

        await book.pull(.previous, by: 300)
        book.letGo()

        let place = await book.restingPlace()
        #expect(place.chapter == 0 && place.lines?.upperBound == 60, "\(place)")
        #expect(place.pages > 2 && place.page == place.pages - 1, "\(place)")
        #expect(book.reports == ["0: 1.0"])
    }

    @Test("A swipe that the system cancels leaves the page where it was", arguments: Writing.allCases)
    func aCancelledSwipeStays(_ writing: Writing) async throws {
        let book = try await SwipedBook.open(writing, .next)
        defer { book.close() }
        let start = await book.restingPlace()

        await book.pull(.next, by: 300)
        book.letGo(speed: 800, .cancelled)

        let place = await book.restingPlace()
        #expect(place == start)
        #expect(book.reports.isEmpty, "\(book.reports)")
    }

    @Test("A swipe before a chapter has been loaded ahead still opens it", arguments: Writing.allCases, Side.allCases)
    func aSwipeDoesNotNeedTheChapterLoadedAhead(_ writing: Writing, _ side: Side) async throws {
        // The reader loads the neighbours only some time after it has told that the first chapter is there.
        var webViews = 0
        let book = try await SwipedBook.open(writing, side) { book in
            webViews = book.webViewCount
            book.move(side, by: 300)
            book.letGo()
        }
        defer { book.close() }
        try #require(webViews == 1)

        let place = await book.restingPlace { $0.lines != nil && $0.chapter == (side == .next ? 1 : 0) }
        #expect(place.chapter == (side == .next ? 1 : 0), "\(place)")
        #expect(place.page == (side == .next ? 0 : place.pages - 1), "\(place)")
        #expect(side == .next ? place.lines?.lowerBound == 101 : place.lines?.upperBound == 60, "\(place)")
    }

    @Test("A tap at an edge turns the page, and one in the middle opens the menu", arguments: Writing.allCases)
    func tapsTurnAndOpenTheMenu(_ writing: Writing) async throws {
        let book = try await SwipedBook.open(writing, .previous)
        defer { book.close() }
        var menuCalls = 0
        book.controller.onToggleHUD = { menuCalls += 1 }
        let (forward, back) = writing == .leftToRight ? (380.0, 20.0) : (20.0, 380.0)

        try book.tap(at: CGPoint(x: forward, y: 300))
        let second = await book.restingPlace { $0.page == 1 }
        #expect(second.chapter == 1 && second.page == 1, "\(second)")

        try book.tap(at: CGPoint(x: 200, y: 300))
        #expect(await comes { menuCalls == 1 })
        let stays = await book.restingPlace()
        #expect(stays == second)

        try book.tap(at: CGPoint(x: back, y: 300))
        let first = await book.restingPlace { $0.page == 0 }
        #expect(first.chapter == 1 && first.page == 0, "\(first)")
        #expect(menuCalls == 1)
    }

    @Test("A tap on a link follows it", arguments: Writing.allCases)
    func aTapFollowsALink(_ writing: Writing) async throws {
        let book = try await SwipedBook.open(writing, atStart: true)
        defer { book.close() }
        var menuCalls = 0
        book.controller.onToggleHUD = { menuCalls += 1 }

        try book.tap(at: try #require(await book.middleOfTheLink()))

        let place = await book.restingPlace { $0.chapter == 1 && $0.lines != nil }
        #expect(place.chapter == 1 && place.page == 0 && place.lines?.lowerBound == 101, "\(place)")
        #expect(book.controller.currentSnapshot.canGoBack)
        #expect(menuCalls == 0)
    }
}

/// A book of two chapters in the reader, open beside the boundary between them, with a finger on it.
///
/// The lines of the first chapter have the numbers 1 to 60, those of the second 101 to 160, and at the top of the first is a
/// link to the second.
@MainActor
private final class SwipedBook {
    typealias Writing = BookChapterSwipeTests.Writing
    typealias Side = BookChapterSwipeTests.Side

    struct Place: Equatable {
        var chapter: Int
        var page: Int
        var pages: Int
        /// The numbers of the first and the last line on the page, or nil while there is none.
        var lines: ClosedRange<Int>?
    }

    /// Each place that the reader has reported since the book was open, as "chapter: share of the chapter".
    private(set) var reports: [String] = []
    private let book: BookContentPolicyTests.OpenBook
    private let writing: Writing
    private let finger = StagedSwipe()

    var controller: BookReaderViewController { book.controller }
    var webViewCount: Int { controller.view.subviews.filter { $0 is BookWebView }.count }

    /// Opens the book on the page from which a turn to `side` leads into the other chapter, or at its start.
    ///
    /// `atOnce` runs as soon as the reader says that the page is there, before anything has been loaded ahead.
    static func open(
        _ writing: Writing, _ side: Side = .next, atStart: Bool = false, atOnce: ((SwipedBook) -> Void)? = nil
    ) async throws -> SwipedBook {
        let locator: BookLocator? = switch (atStart, side) {
        case (true, _): nil
        case (_, .next): BookLocator(chapterIndex: 0, chapterProgress: 1, bookProgress: 0.5)
        case (_, .previous): BookLocator(chapterIndex: 1, chapterProgress: 0, bookProgress: 0.5)
        }
        var preferences = BookReaderPreferences(layoutMode: .paged)
        preferences.pageTransition = .instant
        let open = try SwipedBook(
            BookContentPolicyTests.OpenBook(
                [chapter(writing, 1...60, link: "c1.xhtml"), chapter(writing, 101...160)],
                preferences: preferences, at: locator
            ),
            writing
        )
        do {
            var isOpen = false
            open.controller.onFirstContentReady = { [unowned open] in
                isOpen = true
                atOnce?(open)
            }
            try #require(await comes { isOpen }, "The book does not open")
            if atOnce == nil {
                let place = await open.restingPlace()
                try #require(open.controller.currentSnapshot.isRTL == (writing == .rightToLeft))
                try #require(place.pages > 2 && place.page == (side == .next && !atStart ? place.pages - 1 : 0), "\(place)")
                open.controller.onProgressChange = { [unowned open] progress, _ in
                    open.reports.append(progress.bookLocator.map { "\($0.chapterIndex): \($0.chapterProgress)" } ?? "no place")
                }
            }
        } catch {
            open.close()
            throw error
        }
        return open
    }

    private init(_ book: BookContentPolicyTests.OpenBook, _ writing: Writing) {
        (self.book, self.writing) = (book, writing)
    }

    func close() {
        book.close()
    }

    private static func chapter(_ writing: Writing, _ lines: ClosedRange<Int>, link: String? = nil) -> String {
        let paragraphs = lines.map { "<p>Line \($0) of a chapter that is some pages long, so that it has a last page.</p>" }
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" dir="\(writing == .rightToLeft ? "rtl" : "ltr")">
        <head><meta charset="utf-8"/><title>Chapter</title></head>
        <body>\(link.map { "<p><a href=\"\($0)\">To the next chapter</a></p>" } ?? "")\(paragraphs.joined())</body>
        </html>
        """
    }

    // MARK: The finger

    /// Puts the finger down and moves the page by `distance` points towards `side`.
    func move(_ side: Side, by distance: CGFloat) {
        finger.distance = 0
        drag(.began)
        // The next page lies to the right of a page that is read from left to right, and comes with a pull to the left.
        finger.distance = (side == .next) == (writing == .leftToRight) ? -distance : distance
        drag(.changed)
    }

    /// Moves the page like `move`, and holds it there until the other chapter, loaded ahead, has come in beside it.
    func pull(_ side: Side, by distance: CGFloat, sourceLocation: SourceLocation = #_sourceLocation) async {
        let name = side == .next ? "c1.xhtml" : "c0.xhtml"
        _ = await comes { self.book.preloaded(name) != nil }
        move(side, by: distance)
        let width = controller.view.bounds.width
        let isBeside = await comes {
            self.drag(.changed)
            guard let page = self.book.open, let other = self.book.preloaded(name) else { return false }
            let gap = other.transform.tx - page.transform.tx
            return page.transform.tx == self.finger.distance && gap == (self.finger.distance < 0 ? width : -width)
        }
        #expect(isBeside, "The other chapter does not come in with the finger", sourceLocation: sourceLocation)
    }

    /// Lifts the finger while it moves on at `speed` points a second, or has the system take the touch away.
    func letGo(speed: CGFloat = 0, _ end: UIGestureRecognizer.State = .ended) {
        finger.speed = finger.distance < 0 ? -speed : speed
        drag(end)
    }

    private func drag(_ state: UIGestureRecognizer.State) {
        finger.stagedState = state
        controller.perform(NSSelectorFromString("handlePagedSwipePan:"), with: finger)
    }

    /// Taps the page. The reader's own recognizer reads the touch. Only that it has recognized a tap comes from here,
    /// since UIKit changes no state for a touch that it has not sent.
    func tap(at point: CGPoint) throws {
        let recognizers = controller.view.gestureRecognizers ?? []
        let tap = try #require(recognizers.first { NSStringFromClass(type(of: $0)).contains("PageTap") })
        let now = ProcessInfo.processInfo.systemUptime
        let touch = StagedTouch()
        (touch.place, touch.home, touch.time) = (point, controller.view, now - 0.1)
        tap.touchesBegan([touch], with: UIEvent())
        touch.time = now
        tap.touchesEnded([touch], with: UIEvent())
        try sayRecognized(tap)
        controller.perform(NSSelectorFromString("handleNativePageTap:"), with: tap)
    }

    /// Has this one recognizer say that it has recognized its gesture. Its class is private to the reader, so no test can
    /// name it to override the state. A tap that the recognizer refuses would count as well: whether it accepts one is not
    /// checked.
    private func sayRecognized(_ recognizer: UIGestureRecognizer) throws {
        guard recognizer.state != .recognized else { return }
        let original: AnyClass = try #require(object_getClass(recognizer))
        let name = "\(NSStringFromClass(original))_\(UUID().uuidString)"
        let subclass: AnyClass = try #require(objc_allocateClassPair(original, name, 0))
        let getter = #selector(getter: UIGestureRecognizer.state)
        let method = try #require(class_getInstanceMethod(original, getter))
        let recognized: @convention(block) (UIGestureRecognizer) -> Int = { _ in UIGestureRecognizer.State.recognized.rawValue }
        let implementation = imp_implementationWithBlock(recognized)
        try #require(class_addMethod(subclass, getter, implementation, method_getTypeEncoding(method)))
        objc_registerClassPair(subclass)
        object_setClass(recognizer, subclass)
    }

    func middleOfTheLink() async -> CGPoint? {
        let answer = try? await book.open?.evaluateJavaScript("""
        (function() {
          var box = document.querySelector('a').getBoundingClientRect();
          return [box.left + box.width / 2, box.top + box.height / 2];
        })()
        """) as? [Double]
        guard let answer, let page = book.open else { return nil }
        return page.convert(CGPoint(x: answer[0], y: answer[1]), to: controller.view)
    }

    // MARK: The page

    /// The place where the book has come to rest, once it is one that is `wanted`, or else where it is after ten seconds.
    func restingPlace(where wanted: (Place) -> Bool = { _ in true }) async -> Place {
        var last = await place()
        var since = ContinuousClock.now
        let deadline = since + .seconds(10)
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
            let now = await place()
            if now != last || book.open?.transform.isIdentity != true { (last, since) = (now, .now) }
            if wanted(now), ContinuousClock.now - since >= .milliseconds(300) { break }
        }
        return last
    }

    private func place() async -> Place {
        let numbers = try? await book.open?.evaluateJavaScript("""
        Array.from(document.querySelectorAll('p')).filter(function(line) {
          return Array.from(line.getClientRects()).some(function(box) {
            return box.right > 1 && box.left < innerWidth - 1 && box.bottom > 1 && box.top < innerHeight - 1;
          });
        }).map(function(line) { return parseInt(line.textContent.replace(/[^0-9]/g, ''), 10); }).filter(isFinite)
        """) as? [Int]
        let snapshot = controller.currentSnapshot
        let lines = numbers.flatMap { numbers in numbers.min().map { $0...(numbers.max() ?? $0) } }
        return Place(chapter: snapshot.chapterIndex, page: snapshot.pageInChapter, pages: snapshot.pagesInChapter, lines: lines)
    }
}

/// A drag that says how far its finger has gone and how fast it is, since a test cannot move one.
private final class StagedSwipe: UIPanGestureRecognizer {
    var distance: CGFloat = 0
    var speed: CGFloat = 0
    var stagedState = UIGestureRecognizer.State.began

    override var state: UIGestureRecognizer.State {
        get { stagedState }
        set {}
    }

    override func translation(in view: UIView?) -> CGPoint { CGPoint(x: distance, y: 0) }
    override func velocity(in view: UIView?) -> CGPoint { CGPoint(x: speed, y: 0) }
    override func location(in view: UIView?) -> CGPoint { CGPoint(x: 200 + distance, y: 300) }
}

/// A touch that says when it was made, and where in `home`.
private final class StagedTouch: UITouch {
    var time: TimeInterval = 0
    var place: CGPoint = .zero
    weak var home: UIView?

    override var timestamp: TimeInterval { time }
    override func location(in view: UIView?) -> CGPoint { home?.convert(place, to: view) ?? place }
}
#endif
