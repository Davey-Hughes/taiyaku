#if canImport(UIKit)
import ArchiveReader
import CoreModels
import SwiftUI
import Testing
import TestSupport
import UIKit
import WebKit
@testable import ReaderEngine
@testable import TaiyakuAPI

private extension BookPanelCover {
    var picture: UIView? { subviews.first }
}

/// What a test of the moving search panel asks of either reader's controller.
@MainActor
private protocol PanelReader: UIViewController, UIScrollViewDelegate {
    var preferences: BookReaderPreferences { get }
    var liveStyleUpdateCount: Int { get }
    /// The page of the document on screen, from 0.
    var pageNumber: Int { get }
    func dockedPanelWillMove(opens: Bool, side: BookPanelCover.Side)
    func applyPreferences(_ updated: BookReaderPreferences)
    func turnPage()
    func jump(toBookProgress progress: Double)
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool
}

extension TaiyakuBookReaderViewController: PanelReader {
    fileprivate var pageNumber: Int { currentSnapshot.pageIndex }
    fileprivate func turnPage() { turnToNextPage() }
    fileprivate func jump(toBookProgress progress: Double) { scrubToBookProgress(progress) }
}

extension BookReaderViewController: PanelReader {
    fileprivate var pageNumber: Int { currentSnapshot.pageInChapter }
    fileprivate func turnPage() { turnToNextPage() }
    fileprivate func jump(toBookProgress progress: Double) { scrubToBookProgress(progress) }
}

/// A swipe over the EPUB reader's page, whose own recognizer moves the pages.
private final class StagedSwipe: UIPanGestureRecognizer {
    var distance: CGFloat = 0
    var stagedState = UIGestureRecognizer.State.began

    override var state: UIGestureRecognizer.State {
        get { stagedState }
        set {}
    }

    override func translation(in view: UIView?) -> CGPoint { CGPoint(x: distance, y: 0) }
}

/// Has `block` answer `selector` for this one object. WebKit's own views have classes that a test cannot name to
/// override.
@MainActor
private func answer(_ selector: Selector, of object: NSObject, with block: Any) throws {
    let original: AnyClass = try #require(object_getClass(object))
    let name = "\(NSStringFromClass(original))_\(UUID().uuidString)"
    let subclass: AnyClass = try #require(objc_allocateClassPair(original, name, 0))
    let method = try #require(class_getInstanceMethod(original, selector))
    class_addMethod(subclass, selector, imp_implementationWithBlock(block), method_getTypeEncoding(method))
    objc_registerClassPair(subclass)
    object_setClass(object, subclass)
}

extension ReaderOnScreenTests {
    /// What opening and closing the menu leaves alone, in both ebook readers.
    @Suite
    @MainActor
    struct ReaderMenuTests {
        enum Reader: String, CaseIterable, CustomTestStringConvertible, Sendable {
            case book, epub
            var testDescription: String { self == .book ? "/book reader" : "EPUB reader" }

            var topButtons: [String] {
                ["Close Reader", self == .book ? "Editions and View Mode" : "Switch Edition", "Search Book",
                 "Table of Contents", "Appearance Settings"]
            }
        }

        enum Screen: CaseIterable, Sendable {
            case pad, phone
            var size: CGSize { self == .pad ? CGSize(width: 1376, height: 1032) : CGSize(width: 402, height: 874) }
        }

        /// An edition of a `/book` document, with its chapter titles by block.
        private struct TestEdition {
            let key: String
            let label: String
            var chapters: [Int: String] = [:]
            var blockCount = 14
        }

        /// What the reader reports about its row, in the order it was drawn.
        private final class Log {
            var marks: [[ReadingLineMark]] = []
            var shares: [Double?] = []
            var pill: CGRect?
            var title: CGRect?
            /// Where the row's own title stands, and the highlight match mode's pill.
            var chapter: CGRect?
            var matchPill: CGRect?
            var hidesStatusBar: Bool?
            /// How often the reader has reported a place to be saved.
            var reports = 0
            /// When the movement that led to the last of them began.
            var began: TimeInterval?
        }

        @Observable
        final class Shelf {
            var archive: EPUBArchive
            var editionKey: String
            init(_ archive: EPUBArchive, editionKey: String) { (self.archive, self.editionKey) = (archive, editionKey) }
        }

        /// Gives one reader whatever the shelf holds, as the app gives it another edition's archive.
        private struct Shelved: View {
            let shelf: Shelf
            let reader: (EPUBArchive, String) -> BookReaderView
            var body: some View { reader(shelf.archive, shelf.editionKey) }
        }

        private struct Shown {
            let window: UIWindow
            let hosting: UIViewController
            let page: UIView
            let web: WKWebView
            let log: Log
            let toggleMenu: @MainActor () -> Void
            /// What the EPUB reader reads from.
            let shelf: Shelf?
            let theme: @MainActor () -> BookTheme
            let close: @MainActor () -> Void
        }

        @Test("One line stands still while the menu opens and closes", arguments: Reader.allCases)
        func theLineStaysMounted(reader: Reader) async throws {
            let shown = try await open(reader)
            defer { shown.close() }
            let before = try #require(shown.log.marks.last)
            try #require(before.count == 1, "\(before)")
            #expect(shown.log.shares.last == 0)

            for target in [1.0, 0.0] {
                shown.log.marks.removeAll()
                shown.log.shares.removeAll()
                shown.toggleMenu()
                try await wait { shown.log.shares.last == target }
                try await Task.sleep(for: .milliseconds(250))
                // An empty log means that nothing about the row changed.
                #expect(shown.log.marks.allSatisfy { $0 == before }, "before=\(before) then=\(shown.log.marks)")
                let between = shown.log.shares.compactMap { $0 }.filter { $0 > 0 && $0 < 1 }
                #expect(!between.isEmpty, "The colour jumped: \(shown.log.shares)")
            }
        }

        @Test("With the switch off the line comes and goes with the menu", arguments: Reader.allCases)
        func theLineFollowsTheMenu(reader: Reader) async throws {
            let shown = try await open(reader, showsReadingLine: false)
            defer { shown.close() }
            #expect(shown.log.marks.last?.isEmpty != false, "\(shown.log.marks)")
            shown.toggleMenu()
            try await wait { shown.log.marks.last?.count == 1 }
            #expect(shown.log.shares.last == 1)
            shown.toggleMenu()
            try await wait { shown.log.marks.last?.isEmpty == true }
        }

        @Test("In the highlight match mode the line stays, with the pill beside the chapter's name", arguments: Screen.allCases)
        func theLineStaysInTheHighlightMatchMode(screen: Screen) async throws {
            let chapter = String(repeating: "A Chapter With A Very Long Name ", count: 8)
            let shown = try await open(
                .book,
                isComparing: true,
                isAligned: true,
                editions: [TestEdition(key: "en", label: "English", chapters: [0: chapter]), german],
                size: screen.size
            )
            defer { shown.close() }
            let controller = try #require(child(TaiyakuBookReaderViewController.self, of: shown.hosting))
            let before = try #require(shown.log.marks.last)
            try #require(before.count == 1, "\(before)")
            let wholeName = try #require(shown.log.chapter)
            #expect(shown.log.matchPill == nil)

            // The mark belongs to the row as a whole. It does not tell that the texts in the row are replaced when the
            // pill comes and goes, nor whether they blink then.
            func expectTheLineInPlace(_ context: String, sourceLocation: SourceLocation = #_sourceLocation) {
                // An empty log means that nothing about the row changed.
                #expect(
                    shown.log.marks.allSatisfy { $0 == before },
                    "\(context): before=\(before) then=\(shown.log.marks)",
                    sourceLocation: sourceLocation
                )
                shown.log.marks.removeAll()
            }

            shown.log.marks.removeAll()
            try await startTheHighlightMatchMode(in: shown)
            expectTheLineInPlace("start")
            let pill = try #require(shown.log.matchPill)
            // The words on an iPad, a symbol on a phone.
            #expect(screen == .pad ? pill.width > 120 : pill.width < 80, "pill=\(pill)")
            let name = try #require(shown.log.chapter)
            #expect(pill.minX - name.maxX >= 7.5, "name=\(name) pill=\(pill)")

            shown.toggleMenu()
            try await wait { shown.log.matchPill == nil }
            try await Task.sleep(for: .milliseconds(400))
            expectTheLineInPlace("menu")
            #expect(shown.log.chapter == wholeName)

            shown.toggleMenu()
            try await wait { shown.log.matchPill != nil }
            try await Task.sleep(for: .milliseconds(400))
            expectTheLineInPlace("menu closed")
            #expect(shown.log.chapter == name)

            controller.endHighlightMatchMode()
            try await wait { shown.log.matchPill == nil }
            try await Task.sleep(for: .milliseconds(400))
            expectTheLineInPlace("end")
            #expect(shown.log.chapter == wholeName)
        }

        @Test("With the switch off the highlight match mode's pill stands alone in the middle")
        func theMatchPillStandsAlone() async throws {
            // So narrow that the progress would push the pill aside.
            let size = CGSize(width: 320, height: 568)
            let shown = try await open(.book, showsReadingLine: false, isComparing: true, isAligned: true, size: size)
            defer { shown.close() }
            shown.hosting.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            try await startTheHighlightMatchMode(in: shown)
            let pill = try #require(shown.log.matchPill)
            #expect(abs(pill.midX - size.width / 2) <= 0.5, "pill=\(pill)")
            #expect(shown.log.marks.last?.isEmpty != false, "\(shown.log.marks)")
        }

        @Test("The menu fades out over the page, not behind it", arguments: Reader.allCases)
        func theMenuLeavesAboveThePage(reader: Reader) async throws {
            let shown = try await open(reader)
            defer { shown.close() }
            shown.toggleMenu()
            try await wait { !all(UISlider.self, in: shown.hosting.view).isEmpty }
            let slider = try #require(all(UISlider.self, in: shown.hosting.view).first)
            try await Task.sleep(for: .milliseconds(300))
            #expect(isDrawn(slider, above: shown.page))

            shown.toggleMenu()
            var framesWhileLeaving = 0
            for _ in 0..<100 where slider.isDescendant(of: shown.hosting.view) {
                try await Task.sleep(for: .milliseconds(5))
                guard slider.isDescendant(of: shown.hosting.view) else { break }
                framesWhileLeaving += 1
                #expect(isDrawn(slider, above: shown.page))
            }
            #expect(framesWhileLeaving > 0)
        }

        @Test("Opening and closing the menu leaves the page's document alone", arguments: Reader.allCases)
        func theMenuDoesNotTouchThePage(reader: Reader) async throws {
            let shown = try await open(reader)
            defer { shown.close() }
            // A reload loses the log, so its length also says that the document is still the same.
            _ = try await shown.web.evaluateJavaScript("""
                window.pageLog = ['first'];
                addEventListener('resize', function() { pageLog.push('resize'); });
                document.addEventListener('scroll', function() { pageLog.push('scroll'); }, true);
                new MutationObserver(function(all) {
                    all.forEach(function(one) { pageLog.push(one.type + ' ' + (one.target.id || one.target.nodeName)); });
                }).observe(document, { subtree: true, childList: true, characterData: true, attributes: true });
                1
                """)
            // The status bar comes and goes with the menu. This one is taller than any, tall enough
            // for a page that followed it to move. It comes on top of the window's own safe area.
            let own = shown.page.safeAreaInsets.top
            for top in [48.0, 0.0] {
                shown.toggleMenu()
                shown.hosting.additionalSafeAreaInsets.top = top
                try await wait { abs(shown.page.safeAreaInsets.top - own - top) < 0.5 }
                try await Task.sleep(for: .milliseconds(500))
                let log = try await shown.web.evaluateJavaScript("window.pageLog || ['another document']") as? [String]
                #expect(log == ["first"], "top=\(top)")
            }
        }

        @Test("The edition pill stands in the buttons' row on an iPad and under it on a phone")
        func theEditionPillFindsItsPlace() async throws {
            for (size, isInRow) in [(CGSize(width: 1376, height: 1032), true), (CGSize(width: 402, height: 874), false)] {
                let shown = try await open(.book, isComparing: true, size: size)
                defer { shown.close() }
                #expect(shown.log.pill == nil)
                shown.toggleMenu()
                try await wait { shown.log.pill != nil }
                try await Task.sleep(for: .milliseconds(300))
                let pill = try #require(shown.log.pill)
                #expect(abs(pill.midX - size.width / 2) <= 0.5, "pill=\(pill)")
                // The bar starts 8 pt under the safe area, and its buttons are 36 or 40 pt high.
                let top = shown.hosting.view.safeAreaInsets.top + 8
                #expect((pill.minY < top + 36) == isInRow, "pill=\(pill) top=\(top)")
            }
        }

        /// Read from the buttons' accessibility frames: `UIWindow.hitTest` does not see how far a SwiftUI
        /// button reaches.
        @Test(
            "The chapter buttons are 44 pt large and stay out of the gap beside the slider",
            arguments: Reader.allCases, [false, true]
        )
        func theChapterButtonsAreEasyToHit(reader: Reader, hasLargestText: Bool) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(reader)
            defer { shown.close() }
            if hasLargestText {
                shown.hosting.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            }
            shown.toggleMenu()
            try await wait { !all(UISlider.self, in: shown.hosting.view).isEmpty }
            try await Task.sleep(for: .milliseconds(300))

            let slider = try #require(all(UISlider.self, in: shown.hosting.view).first)
            let track = slider.convert(slider.bounds, to: shown.window)
            let line = try #require(shown.log.marks.last?.first).frame
            let elements = elements(in: shown.window)
            let previous = try #require(elements.first { $0.label == "Previous Chapter" }).frame
            let next = try #require(elements.first { $0.label == "Next Chapter" }).frame
            for button in [previous, next] {
                #expect(button.width >= 44 && button.height >= 44, "\(button)")
                #expect(button.maxY <= line.minY, "button=\(button) line=\(line)")
            }
            #expect(abs(track.minX - previous.maxX - 10) < 0.5, "button=\(previous) slider=\(track)")
            #expect(abs(next.minX - track.maxX - 10) < 0.5, "button=\(next) slider=\(track)")
        }

        @Test("In a right-to-left book the chapter buttons reach towards the bar's ends too")
        func theChapterButtonsReachOutwardsRightToLeft() async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let hosting = UIHostingController(rootView: ReaderBottomBar(title: "Title", readout: "50%", isRegularWidth: true) {
                HStack(spacing: 10) {
                    ReaderChapterButton(direction: .previous, isEnabled: true) {}
                    Slider(value: .constant(0.5))
                    ReaderChapterButton(direction: .next, isEnabled: true) {}
                }
                .environment(\.layoutDirection, .rightToLeft)
            })
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 700, height: 300))
            window.rootViewController = hosting
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            try await wait { !all(UISlider.self, in: hosting.view).isEmpty }
            try await Task.sleep(for: .milliseconds(300))

            let slider = try #require(all(UISlider.self, in: hosting.view).first)
            let track = slider.convert(slider.bounds, to: window)
            let elements = elements(in: window)
            let previous = try #require(elements.first { $0.label == "Previous Chapter" }).frame
            let next = try #require(elements.first { $0.label == "Next Chapter" }).frame
            #expect(previous.width >= 44 && next.width >= 44, "\(previous) \(next)")
            #expect(abs(previous.minX - track.maxX - 10) < 0.5, "button=\(previous) slider=\(track)")
            #expect(abs(track.minX - next.maxX - 10) < 0.5, "button=\(next) slider=\(track)")
        }

        @Test(
            "The top buttons stay where they are when the edition changes",
            arguments: Screen.allCases, [false, true]
        )
        func theTopButtonsStayOnAnotherEdition(screen: Screen, hasLargestText: Bool) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(.book, editions: [english, german, japanese], size: screen.size)
            defer { shown.close() }
            if hasLargestText {
                shown.hosting.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            }
            let controller = try #require(child(TaiyakuBookReaderViewController.self, of: shown.hosting))
            shown.toggleMenu()
            try await waitForChapter(englishChapter, in: shown)
            let before = try topButtons(.book, in: shown)

            for edition in [german, japanese, german, english] {
                controller.selectActiveEdition(edition.key)
                try await waitForChapter(edition.chapters[0], in: shown)
                expectInPlace(try topButtons(.book, in: shown), before, "\(edition.label)")
            }
        }

        @Test("The top buttons and the pill keep their height when the editions are swapped", arguments: Screen.allCases)
        func theTopRowStaysOnASwap(screen: Screen) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(.book, isComparing: true, editions: [english, german], size: screen.size)
            defer { shown.close() }
            let controller = try #require(child(TaiyakuBookReaderViewController.self, of: shown.hosting))
            shown.toggleMenu()
            try await waitForChapter(englishChapter, in: shown)
            let before = try topButtons(.book, in: shown)
            let pillBefore = try #require(shown.log.pill)

            for chapter in [nil, englishChapter] {
                controller.swapEditions()
                try await waitForChapter(chapter, in: shown)
                expectInPlace(try topButtons(.book, in: shown), before, chapter ?? "no chapter")
                let pill = try #require(shown.log.pill)
                #expect(abs(pill.minY - pillBefore.minY) < 0.5, "pill=\(pill) before=\(pillBefore)")
                #expect(abs(pill.maxY - pillBefore.maxY) < 0.5, "pill=\(pill) before=\(pillBefore)")
            }
        }

        /// Names of different lengths, and on the phone short enough for two sides of one width.
        @Test("The swap button stays under the finger on a swap", arguments: [
            (Screen.pad, "English, Second Printing", "Japanese"), (.phone, "English", "Old French"),
        ])
        func theSwapButtonStays(screen: Screen, first: String, second: String) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let editions = [TestEdition(key: "en", label: first), TestEdition(key: "xx", label: second)]
            let shown = try await open(.book, isComparing: true, editions: editions, size: screen.size)
            defer { shown.close() }
            let controller = try #require(child(TaiyakuBookReaderViewController.self, of: shown.hosting))
            shown.toggleMenu()
            func frames() throws -> [CGRect] {
                let elements = elements(in: shown.window)
                return try ["Primary Column Edition", "Swap Editions", "Companion Column Edition"].map { label in
                    try #require(elements.first { $0.label == label }, "\(label)").frame
                }
            }
            try await wait { shown.log.pill != nil }
            try await Task.sleep(for: .milliseconds(400))
            let before = try frames()
            #expect(abs(before[0].width - before[2].width) < 0.5, "\(before)")
            // The button reaches 7 of the 8 pt towards each name.
            #expect(abs(before[1].minX - before[0].maxX - 1) < 0.5, "\(before)")
            #expect(abs(before[2].minX - before[1].maxX - 1) < 0.5, "\(before)")
            // The whole of each side opens its menu. A menu is a control of UIKit's, unlike the swap button.
            func hitsAMenu(_ x: CGFloat) -> Bool {
                shown.window.hitTest(CGPoint(x: x, y: before[0].midY), with: nil) is UIControl
            }
            for side in [before[0], before[2]] {
                #expect(hitsAMenu(side.minX + 3) && hitsAMenu(side.maxX - 3), "\(before)")
            }
            #expect(!hitsAMenu(before[1].midX) && !hitsAMenu(before[2].maxX + 3), "\(before)")

            for active in ["xx", "en"] {
                controller.swapEditions()
                #expect(controller.currentSnapshot.activeEditionKey == active)
                try await Task.sleep(for: .milliseconds(600))
                let after = try frames()
                for (new, old) in zip(after, before) {
                    #expect(abs(new.minX - old.minX) < 0.5 && abs(new.maxX - old.maxX) < 0.5, "\(before) then \(after)")
                }
            }
        }

        /// Read from the accessibility frames, and for the names' menus from `UIWindow.hitTest` too. That finds a menu
        /// only as far as the pill's glass is drawn, so nothing here fails when the glass keeps touches from the 2 pt
        /// above and below it (O1014). It does not see how far a SwiftUI button like Swap reaches.
        @Test("The pill's names and Swap have frames at least 44 pt high, and the pill is no larger", arguments: Screen.allCases)
        func thePillIsEasyToHit(screen: Screen) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(.book, isComparing: true, size: screen.size)
            defer { shown.close() }
            shown.toggleMenu()
            try await wait { shown.log.pill != nil }
            try await Task.sleep(for: .milliseconds(400))
            let pill = try #require(shown.log.pill)
            // The swap button's 28 pt, with 6 above and below.
            #expect(abs(pill.height - 40) < 0.5, "pill=\(pill)")

            let elements = elements(in: shown.window)
            func frame(_ label: String) throws -> CGRect {
                try #require(elements.first { $0.label == label }, "\(label)").frame
            }
            let leading = try frame("Primary Column Edition")
            let swap = try frame("Swap Editions")
            let trailing = try frame("Companion Column Edition")
            for control in [leading, swap, trailing] {
                #expect(control.height >= 44 && control.height < 45, "\(control)")
                #expect(abs(control.midY - pill.midY) < 0.5, "control=\(control) pill=\(pill)")
            }
            #expect(swap.width >= 44, "\(swap)")
            #expect(leading.maxX <= swap.minX && swap.maxX <= trailing.minX, "\(leading) \(swap) \(trailing)")

            func hitsAMenu(_ x: CGFloat, _ y: CGFloat) -> Bool {
                shown.window.hitTest(CGPoint(x: x, y: y), with: nil) is UIControl
            }
            for name in [leading, trailing] {
                for x in [name.minX + 3, name.midX, name.maxX - 3] {
                    #expect(hitsAMenu(x, pill.midY - 19) && hitsAMenu(x, pill.midY + 19), "x=\(x) name=\(name)")
                    #expect(!hitsAMenu(x, pill.midY - 24) && !hitsAMenu(x, pill.midY + 24), "x=\(x) name=\(name)")
                }
            }
            for (label, button) in try topButtons(.book, in: shown) {
                for control in [leading, swap, trailing] {
                    #expect(!control.intersects(button), "\(label) at \(button), control=\(control)")
                }
            }
        }

        /// In a phone's landscape the title is what decides how much room the pill has. These names are too
        /// long to stand in the row there.
        @Test("The pill keeps its place whatever the chapter is called", arguments: [true, false])
        func thePillDoesNotFollowTheChapter(isSwap: Bool) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let chapters = [isSwap ? 0 : 20: longChapter]
            let editions = [
                TestEdition(key: "en", label: "English, Second Printing, Revised", chapters: chapters, blockCount: 60),
                TestEdition(key: "xx", label: "Japanese, First Printing, Revised", blockCount: 60),
            ]
            let shown = try await open(
                .book, isComparing: true, editions: editions, size: CGSize(width: 750, height: 402), isCompact: true
            )
            defer { shown.close() }
            let controller = try #require(child(TaiyakuBookReaderViewController.self, of: shown.hosting))
            shown.toggleMenu()
            func places() throws -> [CGRect] {
                let swap = elements(in: shown.window).first { $0.label == "Swap Editions" }
                return [try #require(shown.log.pill), try #require(swap).frame]
            }
            try await waitForChapter(isSwap ? longChapter : nil, in: shown)
            let before = try places()

            let steps: [(block: Int, chapter: String?)] = isSwap ? [(0, nil), (0, longChapter)] : [(50, longChapter), (0, nil)]
            for (block, chapter) in steps {
                if isSwap { controller.swapEditions() } else { controller.navigateToBlock(block) }
                try await waitForChapter(chapter, in: shown)
                let after = try places()
                for (new, old) in zip(after, before) {
                    #expect(
                        abs(new.minX - old.minX) < 0.5 && abs(new.maxX - old.maxX) < 0.5 && abs(new.minY - old.minY) < 0.5,
                        "\(chapter ?? "no chapter"): \(before) then \(after)"
                    )
                }
            }
        }

        @Test("The top buttons stay where they are when the first chapter begins", arguments: Screen.allCases)
        func theTopButtonsStayAtTheFirstChapter(screen: Screen) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            // The blocks gone to lie pages away from the heading, so that no page shown has it on it.
            let edition = TestEdition(key: "en", label: "English", chapters: [20: englishChapter], blockCount: 60)
            let shown = try await open(.book, editions: [edition], size: screen.size)
            defer { shown.close() }
            let controller = try #require(child(TaiyakuBookReaderViewController.self, of: shown.hosting))
            shown.toggleMenu()
            try await waitForChapter(nil, in: shown)
            let before = try topButtons(.book, in: shown)
            // VoiceOver stops at the title once, and not at the room kept around it.
            let capsule = try #require(shown.log.title).insetBy(dx: 0, dy: -12)
            let read = elements(in: shown.window).filter { capsule.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
            #expect(read.map(\.label) == ["Book"])

            let places: [(block: Int, chapter: String?)] = [(50, englishChapter), (0, nil)]
            for (block, chapter) in places {
                controller.navigateToBlock(block)
                try await waitForChapter(chapter, in: shown)
                expectInPlace(try topButtons(.book, in: shown), before, "block \(block)")
            }
        }

        @Test("The bar keeps room for a chapter's name only in a book with chapters")
        func theBarIsLowWithoutChapters() async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let other = TestEdition(key: "en", label: "English")
            for (editions, keepsRoom) in [([other, german], false), ([german, japanese], true)] {
                let shown = try await open(.book, editions: editions)
                defer { shown.close() }
                shown.toggleMenu()
                try await waitForChapter(nil, in: shown)
                // The buttons are taller than one line of title and stand at the top of a bar without the room.
                let top = shown.hosting.view.safeAreaInsets.top + 8
                let button = try #require(try topButtons(.book, in: shown)["Close Reader"])
                #expect((button.minY > top + 2) == keepsRoom, "button=\(button) top=\(top)")
                expectAsHighAsItsText(try #require(shown.log.title), hasChapter: false, in: shown)
            }
        }

        /// An iPhone and an iPad, upright and on their side. The EPUB reader has no pill.
        @Test(
            "The title's glass is as high as its text, and nothing else in the menu moves",
            arguments: Reader.allCases,
            [
                CGSize(width: 402, height: 874), CGSize(width: 874, height: 402),
                CGSize(width: 1032, height: 1376), CGSize(width: 1376, height: 1032),
            ]
        )
        func onlyTheTitleFollowsTheChapter(reader: Reader, size: CGSize) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let (shown, goToChapter) = try await openWithoutChapter(
                reader, isComparing: reader == .book, size: size, isCompact: min(size.width, size.height) < 600
            )
            defer { shown.close() }
            shown.toggleMenu()
            for category in [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge] {
                shown.hosting.traitOverrides.preferredContentSizeCategory = category
                try await waitForChapter(nil, in: shown)
                let others = reader.topButtons + ["Previous Chapter", "Next Chapter"]
                let before = try frames(of: others, in: shown)
                let pillBefore = shown.log.pill
                #expect((pillBefore != nil) == (reader == .book))

                for hasChapter in [false, true, false] {
                    goToChapter(hasChapter)
                    try await waitForChapter(hasChapter ? englishChapter : nil, in: shown)
                    let context = "\(category.rawValue), chapter: \(hasChapter)"
                    expectInPlace(try frames(of: others, in: shown), before, context)
                    if let pillBefore {
                        let pill = try #require(shown.log.pill)
                        let moves = [
                            pill.minX - pillBefore.minX, pill.maxX - pillBefore.maxX,
                            pill.minY - pillBefore.minY, pill.maxY - pillBefore.maxY,
                        ]
                        #expect(moves.allSatisfy { abs($0) < 0.5 }, "\(context): pill=\(pill) before=\(pillBefore)")
                    }
                    let title = try #require(shown.log.title)
                    expectAsHighAsItsText(title, hasChapter: hasChapter, in: shown)
                    let button = try #require(before["Close Reader"])
                    #expect(abs(title.midY - button.midY) < 0.5, "\(context): title=\(title) button=\(button)")
                }
            }
        }

        /// The offer to go on from another position hangs from the same measured end of the bar.
        @Test("The text settings stay where they are when the chapter's name comes and goes", arguments: Reader.allCases)
        func theTextSettingsDoNotFollowTheChapter(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            // No taller, or the panel has room to spare and does not stand as high as it may.
            let (shown, goToChapter) = try await openWithoutChapter(reader, size: CGSize(width: 1194, height: 834))
            defer { shown.close() }
            // In larger text the bar is as high as the title, and not as the buttons.
            shown.hosting.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            shown.toggleMenu()
            try await waitForChapter(nil, in: shown)
            let button = AccessibilityAutomation.elements(in: shown.window)
                .first { $0.accessibilityLabel == "Appearance Settings" }
            #expect(try #require(button).accessibilityActivate())
            try await wait { elements(in: shown.window).contains { $0.label == "Done" } }
            try await Task.sleep(for: .milliseconds(400))
            let before = try frames(of: ["Done"], in: shown)

            for hasChapter in [true, false] {
                goToChapter(hasChapter)
                try await waitForChapter(hasChapter ? englishChapter : nil, in: shown)
                expectInPlace(try frames(of: ["Done"], in: shown), before, "chapter: \(hasChapter)")
            }
        }

        /// The app gives the same view another archive. Two readers show the same without waiting for the switch.
        @Test("The EPUB reader's top buttons stand the same with and without a chapter to name", arguments: Screen.allCases)
        func theTopButtonsStandTheSameInEveryArchive(screen: Screen) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            var before: [String: CGRect]?
            // The first opens at a chapter that comes before its table of contents begins.
            let books: [(title: String, contents: [Int: String], chapter: String?)] = [
                ("Book", [2: englishChapter], nil),
                ("Book", [1: englishChapter], englishChapter),
                ("港町の本", [1: japaneseChapter], japaneseChapter),
            ]
            for (title, contents, chapter) in books {
                let shown = try await open(
                    .epub,
                    editions: [english, german],
                    archive: try ReaderTurnReportTests.archive(title: title, contents: contents),
                    size: screen.size
                )
                defer { shown.close() }
                shown.toggleMenu()
                try await waitForChapter(chapter, in: shown)
                let buttons = try topButtons(.epub, in: shown)
                if let before {
                    expectInPlace(buttons, before, chapter ?? "no chapter")
                } else {
                    before = buttons
                }
            }
        }

        /// A side panel on the iPad and a sheet on the phone. In the window of a test the sheet never finishes coming up,
        /// so there the reader's word for it counts: it hides the status bar only once the text settings are closed too.
        @Test("Closing the menu closes the text settings, and their changes stay", arguments: Reader.allCases, Screen.allCases)
        func theTextSettingsCloseWithTheMenu(reader: Reader, screen: Screen) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(reader, size: screen.size)
            defer { shown.close() }
            func shows(_ label: String) -> Bool { elements(in: shown.window).contains { $0.label == label } }

            shown.toggleMenu()
            try await wait { shows("Appearance Settings") && shown.log.hidesStatusBar == false }
            try activate("Appearance Settings", in: shown.window)
            if screen == .pad {
                try await wait { shows("Sepia theme") }
                try activate("Sepia theme", in: shown.window)
                try await wait { shown.theme() == .sepia }
            } else {
                try await wait { shown.hosting.presentedViewController != nil }
            }

            shown.toggleMenu()
            try await wait { !shows("Close Reader") && shown.log.hidesStatusBar == true }
            guard screen == .pad else { return }
            try await wait { !shows("Sepia theme") }
            #expect(shown.theme() == .sepia)

            shown.toggleMenu()
            // Settings that came back with the menu would come in with it.
            try await wait { shows("Close Reader") && shown.log.shares.last == 1 }
            #expect(!shows("Sepia theme"), "the text settings come back with the menu")
            try activate("Appearance Settings", in: shown.window)
            try await wait { shows("Sepia theme") && shows("Done") }
            try activate("Done", in: shown.window)
            try await wait { !shows("Sepia theme") }
            #expect(shows("Close Reader"), "the menu went with the text settings")
        }

        /// A search with nothing typed goes with the menu, spaces or not.
        @Test("Closing the menu closes an empty search", arguments: Reader.allCases)
        func anEmptySearchClosesWithTheMenu(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(reader, size: Screen.pad.size)
            defer { shown.close() }
            for typed in ["", " "] {
                let field = try await openSearch(in: shown)
                if !typed.isEmpty {
                    type(typed, into: field)
                    try await waitForQuery(in: shown)
                }
                shown.toggleMenu()
                try await wait { !hasMenu(shown) && searchField(in: shown) == nil }
            }
        }

        /// At the iPad's size only: the sheet's field cannot be reached in a test's window.
        @Test("The menu goes away when a search is typed", arguments: Reader.allCases)
        func typingClosesTheMenu(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(reader, size: Screen.pad.size)
            defer { shown.close() }
            let field = try await openSearch(in: shown)
            type("a", into: field)
            try await wait { !hasMenu(shown) }
            try await Task.sleep(for: .milliseconds(300))
            #expect(searchField(in: shown)?.text == "a")
            #expect(field.isFirstResponder)
        }

        @Test("Spaces alone leave the menu", arguments: Reader.allCases)
        func spacesLeaveTheMenu(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(reader, size: Screen.pad.size)
            defer { shown.close() }
            type(" ", into: try await openSearch(in: shown))
            try await waitForQuery(in: shown)
            try await Task.sleep(for: .milliseconds(400))
            #expect(hasMenu(shown))
            #expect(searchField(in: shown)?.text == " ")
        }

        @Test("The menu goes away under a composition, which goes on", arguments: Reader.allCases)
        func aCompositionGoesOn(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(reader, size: Screen.pad.size)
            defer { shown.close() }
            let field = try await openSearch(in: shown)
            field.setMarkedText("ね", selectedRange: NSRange(location: 1, length: 0))
            reportEditing(field)
            try await wait { !hasMenu(shown) }
            try await Task.sleep(for: .milliseconds(300))
            #expect(field.markedTextRange != nil)
            #expect(field.isFirstResponder)
        }

        /// A side panel on the iPad and a sheet on the phone. A test's window never finishes bringing up the sheet, and its
        /// field cannot be reached: the phone's search is typed while the window still counts as a wide one.
        @Test("Opening the last search closes the menu", arguments: Reader.allCases, Screen.allCases)
        func theLastSearchClosesTheMenu(reader: Reader, screen: Screen) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(reader, size: screen.size, isCompact: false)
            defer { shown.close() }
            type("a", into: try await openSearch(in: shown))
            try await wait { !hasMenu(shown) }
            try activate("Close Search", in: shown.window)
            try await wait { searchField(in: shown) == nil }
            if screen == .phone { shown.hosting.traitOverrides.horizontalSizeClass = .compact }

            shown.toggleMenu()
            try await wait { hasMenu(shown) }
            try await Task.sleep(for: .milliseconds(300))
            try activate("Search Book", in: shown.window)
            try await wait { !hasMenu(shown) }
            try await Task.sleep(for: .milliseconds(300))
            if screen == .pad {
                #expect(searchField(in: shown)?.text == "a")
            } else {
                #expect(shown.hosting.presentedViewController != nil)
            }
        }

        @Test("A menu brought back during a search stays until it is closed", arguments: Reader.allCases)
        func theMenuComesBackDuringASearch(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(reader, size: Screen.pad.size)
            defer { shown.close() }
            let field = try await openSearch(in: shown)
            type("a", into: field)
            try await wait { !hasMenu(shown) }
            shown.toggleMenu()
            try await wait { hasMenu(shown) }
            type("b", into: field)
            // Two characters are searched, and the panel then counts the matches.
            try await wait { elements(in: shown.window).contains { $0.label.contains("match") } }
            try await Task.sleep(for: .milliseconds(400))
            #expect(hasMenu(shown))
            shown.toggleMenu()
            try await wait { !hasMenu(shown) }
            try await Task.sleep(for: .milliseconds(300))
            #expect(searchField(in: shown)?.text == "ab")
        }

        @Test("Clearing a search moves nothing until the menu closes", arguments: Reader.allCases)
        func aClearedSearchMovesNothing(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(reader, size: Screen.pad.size)
            defer { shown.close() }
            type("a", into: try await openSearch(in: shown))
            try await wait { !hasMenu(shown) }
            shown.toggleMenu()
            try await wait { hasMenu(shown) }
            try activate("Clear Search", in: shown.window)
            try await Task.sleep(for: .milliseconds(400))
            #expect(hasMenu(shown))
            #expect(searchField(in: shown)?.text == "")
            shown.toggleMenu()
            try await wait { !hasMenu(shown) && searchField(in: shown) == nil }
        }

        @Test("A search opened by its shortcut stays without a menu", arguments: Reader.allCases)
        func anEmptyPanelStaysWithoutAMenu(reader: Reader) async throws {
            let shown = try await open(reader, size: Screen.pad.size)
            defer { shown.close() }
            try pressFind(in: shown)
            try await wait { searchField(in: shown) != nil }
            try await Task.sleep(for: .milliseconds(400))
            #expect(searchField(in: shown) != nil)
            #expect(!hasMenu(shown))
        }

        /// The app gives the reader the edition picked once it has arrived, which may be after the menu has gone.
        @Test("A search emptied by another archive closes where no menu is open")
        func anArchiveThatEmptiesTheSearchClosesIt() async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(.epub, size: Screen.pad.size)
            defer { shown.close() }
            type("a", into: try await openSearch(in: shown))
            try await wait { !hasMenu(shown) }
            try #require(shown.shelf).archive = try ReaderTurnReportTests.archive()
            try await wait { searchField(in: shown) == nil }
            #expect(!hasMenu(shown))
        }

        @Test("A search that held nothing stays open over another archive")
        func anEmptySearchStaysOverAnotherArchive() async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(.epub, size: Screen.pad.size)
            defer { shown.close() }
            try pressFind(in: shown)
            try await wait { searchField(in: shown) != nil }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            let another = try ReaderTurnReportTests.archive()
            try #require(shown.shelf).archive = another
            try await wait { controller.archive.fileURL == another.fileURL }
            try await Task.sleep(for: .milliseconds(400))
            #expect(searchField(in: shown) != nil)
            #expect(!hasMenu(shown))
        }

        @Test("A window made narrow keeps the search", arguments: Reader.allCases)
        func aNarrowWindowKeepsTheSearch(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(reader, size: Screen.pad.size)
            defer { shown.close() }
            type("a", into: try await openSearch(in: shown))
            try await wait { !hasMenu(shown) }
            shown.hosting.traitOverrides.horizontalSizeClass = .compact
            // The sheet's field cannot be reached in a test's window, so the search is read back from the docked panel.
            try await wait { shown.hosting.presentedViewController != nil }
            try await Task.sleep(for: .milliseconds(300))
            #expect(!hasMenu(shown))
            shown.hosting.traitOverrides.horizontalSizeClass = .regular
            try await wait { searchField(in: shown) != nil }
            try await Task.sleep(for: .milliseconds(300))
            #expect(searchField(in: shown)?.text == "a")
        }

        @Test("Swapping the editions during a search leaves the menu")
        func aSwapLeavesTheMenu() async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await open(.book, isComparing: true, size: Screen.pad.size)
            defer { shown.close() }
            let controller = try #require(child(TaiyakuBookReaderViewController.self, of: shown.hosting))
            type("a", into: try await openSearch(in: shown))
            try await wait { !hasMenu(shown) }
            shown.toggleMenu()
            try await wait { hasMenu(shown) && shown.log.pill != nil }
            try await Task.sleep(for: .milliseconds(400))
            try activate("Swap Editions", in: shown.window)
            try await wait { controller.currentSnapshot.activeEditionKey == "ja" }
            try await Task.sleep(for: .milliseconds(600))
            #expect(hasMenu(shown))
            #expect(searchField(in: shown)?.text == "a")
        }

        // MARK: - The search panel's movement

        @Test(
            "A still page covers the page while the search panel opens and closes",
            arguments: Reader.allCases, [BookLayoutMode.paged, .scroll]
        )
        func aCoverStandsWhileThePanelMoves(reader: Reader, layoutMode: BookLayoutMode) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(reader, layoutMode: layoutMode)
            defer { shown.close() }
            for (button, change) in [("Search Book", -BookDockedPanel.width), ("Close Search", BookDockedPanel.width)] {
                let before = shown.page.bounds.width
                try activate(button, in: shown.window)
                let covers = try await followTheCover(in: shown)
                #expect(covers.count == 1, "\(button)")
                #expect(covers.first?.picture?.bounds.width == before, "\(button)")
                #expect(shown.page.bounds.width == before + change, "\(button)")
                #expect(shown.web.frame == shown.page.bounds, "\(button)")
                let innerWidth = try await shown.web.evaluateJavaScript("innerWidth") as? Double
                #expect(innerWidth == Double(before + change), "\(button)")
            }
            // The size that the movement was to end at counts no longer.
            shown.window.frame.size.width -= 100
            try await wait { shown.page.bounds.width == Screen.pad.size.width - 100 }
            try await wait { shown.web.frame == shown.page.bounds }
        }

        @Test(
            "The text is laid out once when the search panel opens and once when it closes",
            arguments: Reader.allCases
        )
        func theTextIsLaidOutOnce(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            for button in ["Search Book", "Close Search"] {
                let before = try controller(in: shown).liveStyleUpdateCount
                var widths: Set<CGFloat> = []
                try activate(button, in: shown.window)
                _ = try await followTheCover(in: shown, sample: { _ in widths.insert(shown.web.bounds.width) })
                // Given the widths on the way as well, WebKit would lay the text out for them unasked.
                #expect(widths == [shown.page.bounds.width], "\(button)")
                // A layout asked for at the end of the movement would come only now.
                try await Task.sleep(for: .milliseconds(400))
                let after = try controller(in: shown).liveStyleUpdateCount
                #expect(after == before + 1, "\(button)")
            }
        }

        enum Layout: CaseIterable, Sendable {
            case paged, scroll, verticalPaged, verticalScroll
            var mode: BookLayoutMode { self == .paged || self == .verticalPaged ? .paged : .scroll }
            var isVertical: Bool { self == .verticalPaged || self == .verticalScroll }
        }

        @Test(
            "The page stands where it stood after the search panel has come and gone",
            arguments: Reader.allCases, Layout.allCases
        )
        func thePlaceStays(reader: Reader, layout: Layout) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(reader, isVertical: layout.isVertical, layoutMode: layout.mode)
            defer { shown.close() }
            let before = layout.mode == .paged ? try await goToTheMiddle(reader, in: shown) : nil
            if layout.mode == .scroll { try await scrollToTheMiddle(in: shown) }
            let offset = shown.web.scrollView.contentOffset
            for button in ["Search Book", "Close Search"] {
                try activate(button, in: shown.window)
                _ = try await followTheCover(in: shown)
            }
            if let before { #expect(try await place(in: shown) == before) }
            expectAbout(offset, in: shown)
        }

        /// What the screen shows two pages of when a panel moves.
        enum TwoPages: CaseIterable, Sendable {
            case slidingTurn, fadingTurn, fadingCover
        }

        /// Through the controller, so that the panel moves while the two pages show. No test's window is really drawn,
        /// so this asks which part of the text is pictured, and not what the picture shows.
        @Test(
            "A panel that moves while two pages show gets a picture of the one that stays",
            arguments: Reader.allCases, TwoPages.allCases
        )
        func onePageIsPictured(reader: Reader, twoPages: TwoPages) async throws {
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let controller = try controller(in: shown)
            _ = try await goToTheMiddle(reader, in: shown)
            // The EPUB reader's last turn takes longer to come to rest than its page to show.
            try await Task.sleep(for: .milliseconds(400))
            let atRest = shown.page.subviews
            let text = try PicturedText(of: shown.web)
            switch twoPages {
            case .slidingTurn, .fadingTurn:
                var preferences = controller.preferences
                preferences.pageTransition = twoPages == .slidingTurn ? .slide : .fade
                controller.applyPreferences(preferences)
                // Leaves the time to find the turn halfway.
                shown.window.layer.speed = 0.1
                let start = shown.web.scrollView.contentOffset.x
                controller.turnPage()
                try await wait {
                    if reader == .epub, twoPages == .slidingTurn {
                        return shown.web.scrollView.contentOffset.x > start + 1
                    }
                    return shown.page.subviews.contains {
                        !atRest.contains($0) && $0.layer.animationKeys()?.isEmpty == false
                    }
                }
            case .fadingCover:
                controller.dockedPanelWillMove(opens: true, side: .trailing)
                controller.dockedPanelWillMove(opens: false, side: .trailing)
                shown.window.layer.speed = 0.1
                try await wait { cover(in: shown)?.isFading == true }
            }
            let page = CGFloat(controller.pageNumber)
            let size = shown.page.bounds.size

            controller.dockedPanelWillMove(opens: true, side: .trailing)
            shown.window.layer.speed = 1

            #expect(text.pictured == [CGRect(origin: CGPoint(x: page * size.width, y: 0), size: size)])
            let cover = shown.page.subviews.lazy.compactMap { $0 as? BookPanelCover }.last
            #expect(cover?.picture === text.picture)
            #expect(shown.web.transform == .identity)
            #expect(shown.page.subviews.filter { !($0 is BookPanelCover) } == atRest)
        }

        /// The page between two others that a panel can find: under the finger, or on its way after it.
        enum SwipedPage: CaseIterable, Sendable { case held, letGo }

        /// WebKit has painted what the screen shows, and not yet the place that the page is put at. No test's window is
        /// really drawn, so this asks where the page stood when it was pictured, and not what the picture shows.
        @Test(
            "A panel that moves while a swipe has the page between two gets a picture of it where it stands",
            arguments: Reader.allCases, SwipedPage.allCases
        )
        func aSwipedPageIsPicturedWhereItStands(reader: Reader, page swiped: SwipedPage) async throws {
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let controller = try controller(in: shown)
            let before = try await goToTheMiddle(reader, in: shown)
            // The EPUB reader's last turn takes longer to come to rest than its page to show.
            try await Task.sleep(for: .milliseconds(400))
            let scrollView = shown.web.scrollView
            let text = try PicturedText(of: shown.web)
            var stoodAt: [CGPoint] = []
            let picture = try pictureThePage(in: shown) { stoodAt.append(scrollView.contentOffset) }
            let runsOn = try moveThePage(reader, by: 300, in: shown, letsGo: swiped == .letGo)
            let offset = scrollView.contentOffset
            let width = shown.page.bounds.width
            try #require(offset.x.truncatingRemainder(dividingBy: width) != 0)

            controller.dockedPanelWillMove(opens: true, side: .trailing)
            runsOn.value = false

            #expect(stoodAt == [offset])
            #expect(text.pictured.isEmpty)
            #expect(cover(in: shown)?.picture === picture)
            // Beneath, the page goes to its place at once.
            #expect(scrollView.contentOffset.x == CGFloat(controller.pageNumber) * width)
            if swiped == .held { #expect(controller.pageNumber == before.page) }
        }

        /// The picture that fades still shows the text of the size before, over the page that the finger moves.
        @Test(
            "A panel that moves while a picture fades over a swiped page gets a picture of the page alone",
            arguments: Reader.allCases, SwipedPage.allCases
        )
        func aFadingPictureIsNotPictured(reader: Reader, page swiped: SwipedPage) async throws {
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let controller = try controller(in: shown)
            _ = try await goToTheMiddle(reader, in: shown)
            // The EPUB reader's last turn takes longer to come to rest than its page to show.
            try await Task.sleep(for: .milliseconds(400))
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            // Leaves the time to swipe under the picture that fades.
            shown.window.layer.speed = 0.1
            try await wait { cover(in: shown)?.isFading == true }
            let fading = cover(in: shown)
            let scrollView = shown.web.scrollView
            let text = try PicturedText(of: shown.web)
            var screenPictures = 0
            _ = try pictureThePage(in: shown) { screenPictures += 1 }
            let runsOn = try moveThePage(reader, by: 300, in: shown, letsGo: swiped == .letGo)
            let size = shown.page.bounds.size
            try #require(scrollView.contentOffset.x.truncatingRemainder(dividingBy: size.width) != 0)
            try #require(fading?.isFading == true && fading?.superview === shown.page)

            controller.dockedPanelWillMove(opens: true, side: .trailing)
            runsOn.value = false
            shown.window.layer.speed = 1

            #expect(screenPictures == 0)
            let place = CGPoint(x: CGFloat(controller.pageNumber) * size.width, y: 0)
            #expect(text.pictured == [CGRect(origin: place, size: size)])
            let cover = shown.page.subviews.lazy.compactMap { $0 as? BookPanelCover }.last
            #expect(cover !== fading && cover?.picture === text.picture)
        }

        @Test(
            "A panel that moves before a turned page is painted gets a picture of the page before",
            arguments: Reader.allCases
        )
        func anUnpaintedTurnIsNotPictured(reader: Reader) async throws {
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let controller = try controller(in: shown)
            let atRest = shown.page.subviews
            let text = try PicturedText(of: shown.web)
            if let controller = controller as? TaiyakuBookReaderViewController {
                controller.setPaintWaitForTesting(3)
                // The reader never hears that the page is there.
                _ = await controller.evaluateBridgeJSForTesting(
                    "window.__taiyakuBookBridge.pageOnScreen = function () { return -1; }"
                )
                controller.turnPage()
                try await Task.sleep(for: .milliseconds(100))
            } else {
                fadeTurns(of: controller)
                controller.turnPage()
            }
            // The turn's own picture of the page before.
            try #require(shown.page.subviews.count == atRest.count + 1)

            controller.dockedPanelWillMove(opens: true, side: .trailing)

            #expect(cover(in: shown)?.picture != nil)
            #expect(text.pictured.isEmpty)
        }

        /// What stands over the web view while the cover of a movement fades.
        enum OverThePage: CaseIterable, Sendable {
            case unpaintedTurn, editionPicture
        }

        @Test(
            "A panel that moves while its last cover fades over another picture gets a picture of that one",
            arguments: Reader.allCases, OverThePage.allCases
        )
        func thePictureOverThePageIsPictured(reader: Reader, over: OverThePage) async throws {
            let shown = try await openWithMenu(reader, editions: over == .editionPicture ? [english, german] : nil)
            defer { shown.close() }
            let controller = try controller(in: shown)
            fadeTurns(of: controller)
            let atRest = shown.page.subviews
            let text = try PicturedText(of: shown.web)
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            try await wait { cover(in: shown) != nil }
            // Leaves the time to lay the other picture while the cover fades.
            shown.window.layer.speed = 0.1
            try await wait { cover(in: shown)?.isFading == true }
            switch over {
            case .unpaintedTurn:
                (controller as? TaiyakuBookReaderViewController)?.setPaintWaitForTesting(3)
                controller.turnPage()
            case .editionPicture:
                (controller as? TaiyakuBookReaderViewController)?.selectActiveEdition(german.key)
                if let controller = controller as? BookReaderViewController {
                    controller.switchArchive(
                        try ReaderTurnReportTests.archive(),
                        editionKey: german.key,
                        editions: controller.currentSnapshot.editions
                    )
                }
            }
            func pictures() -> [UIView] {
                shown.page.subviews.filter { !atRest.contains($0) && !($0 is BookPanelCover) }
            }
            for _ in 0..<100 where pictures().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            let over = try #require(pictures().first)
            try #require(cover(in: shown)?.isFading == true)
            let picture = UIView()
            let snapshot: @convention(block) (UIView, Bool) -> UIView? = { _, _ in picture }
            try answer(#selector(UIView.snapshotView(afterScreenUpdates:)), of: over, with: snapshot)

            controller.dockedPanelWillMove(opens: true, side: .trailing)
            shown.window.layer.speed = 1

            let cover = shown.page.subviews.lazy.compactMap { $0 as? BookPanelCover }.last
            #expect(cover?.picture === picture)
            #expect(text.pictured.isEmpty)
        }

        @Test(
            "A panel that moves during a step leaves a scrolling book where the step leads",
            arguments: Reader.allCases, [false, true]
        )
        func aStepIsFinished(reader: Reader, isVertical: Bool) async throws {
            let shown = try await openWithMenu(reader, isVertical: isVertical, layoutMode: .scroll)
            defer { shown.close() }
            let controller = try controller(in: shown)
            try await scrollToTheMiddle(in: shown)
            let scrollView = shown.web.scrollView
            var target = scrollView.contentOffset
            func step(_ length: CGFloat) -> CGFloat { reader == .book ? length * 0.88 : length - 84 }
            if isVertical {
                target.x -= step(shown.page.bounds.width)
            } else {
                target.y += step(shown.page.bounds.height)
            }
            controller.turnPage()

            controller.dockedPanelWillMove(opens: true, side: isVertical ? .leading : .trailing)

            _ = try await followTheCover(in: shown, within: 4)
            // Of a block with only its last line on the screen the /book reader keeps the start, a quarter of a step
            // back.
            expectAbout(target, within: reader == .book ? 300 : 60, in: shown)
            // No panel has come, and the size that the movement was to end at counts no longer.
            #expect(shown.web.frame == shown.page.bounds)
        }

        @Test("A panel that moves while a scrolling book runs on stops it", arguments: Reader.allCases)
        func aRunningBookIsStopped(reader: Reader) async throws {
            let shown = try await openWithMenu(reader, layoutMode: .scroll)
            defer { shown.close() }
            let controller = try controller(in: shown)
            try await scrollToTheMiddle(in: shown)
            let scrollView = shown.web.scrollView
            // A run takes a finger's lift. What ends one is an offset set without an animation.
            var runsOn = true
            let isDecelerating: @convention(block) (UIView) -> Bool = { _ in runsOn }
            try answer(#selector(getter: UIScrollView.isDecelerating), of: scrollView, with: isDecelerating)
            var ends: [CGPoint] = []
            let setOffset: @convention(block) (UIScrollView, CGPoint, Bool) -> Void = {
                scrollView, offset, isAnimated in
                if runsOn, !isAnimated { ends.append(offset) }
                scrollView.contentOffset = offset
            }
            try answer(#selector(UIScrollView.setContentOffset(_:animated:)), of: scrollView, with: setOffset)
            let offset = scrollView.contentOffset

            controller.dockedPanelWillMove(opens: true, side: .trailing)
            runsOn = false

            #expect(ends == [offset])
            _ = try await followTheCover(in: shown, within: 4)
            expectAbout(offset, in: shown)
        }

        @Test(
            "Under the cover a tap on the status bar does not take a scrolling book to its top",
            arguments: Reader.allCases
        )
        func theStatusBarIsCoveredToo(reader: Reader) async throws {
            let shown = try await openWithMenu(reader, layoutMode: .scroll)
            defer { shown.close() }
            let controller = try controller(in: shown)
            #expect(controller.scrollViewShouldScrollToTop(shown.web.scrollView))
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            #expect(!controller.scrollViewShouldScrollToTop(shown.web.scrollView))
            // The page is there to be seen as soon as the cover fades.
            try await wait { cover(in: shown)?.isFading != false }
            #expect(controller.scrollViewShouldScrollToTop(shown.web.scrollView))
        }

        /// The reader hears a touch through recognizers of the view that holds the web view and the cover alike.
        @Test("Under the cover the page takes no touches", arguments: Reader.allCases)
        func theCoverKeepsTouchesFromTheRecognizers(reader: Reader) async throws {
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let controller = try controller(in: shown)
            let recognizers = try recognizers(of: reader, in: shown)
            func takesTouches() -> [Bool] {
                recognizers.compactMap { $0.delegate?.gestureRecognizer?($0, shouldReceive: UITouch()) }
            }
            let all = recognizers.map { _ in true }
            #expect(takesTouches() == all)
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            #expect(takesTouches() == all.map { !$0 })
            try await wait { cover(in: shown)?.isFading != false }
            #expect(takesTouches() == all)
        }

        /// Switching a recognizer off takes the touch under way from it.
        @Test("A finger that is down when the panel moves does nothing more to the page", arguments: Reader.allCases)
        func aTouchUnderWayIsDropped(reader: Reader) async throws {
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let recognizers = try recognizers(of: reader, in: shown) + [shown.web.scrollView.panGestureRecognizer]
            let wereOn = recognizers.map(\.isEnabled)
            var switchedOff: Set<UIGestureRecognizer> = []
            let observations = recognizers.map { recognizer in
                recognizer.observe(\.isEnabled) { recognizer, _ in
                    MainActor.assumeIsolated {
                        if !recognizer.isEnabled { switchedOff.insert(recognizer) }
                    }
                }
            }
            defer { observations.forEach { $0.invalidate() } }

            try controller(in: shown).dockedPanelWillMove(opens: true, side: .trailing)

            #expect(switchedOff == Set(recognizers.filter(\.isEnabled)))
            #expect(recognizers.map(\.isEnabled) == wereOn)
        }

        @Test("A style chosen under the cover is on the page before the cover goes", arguments: Reader.allCases)
        func aStyleUnderTheCover(reader: Reader) async throws {
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let controller = try controller(in: shown)
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            // By now the page is ready, and only the slide's time holds the cover.
            try await Task.sleep(for: .milliseconds(290))
            try #require(cover(in: shown)?.isFading == false)
            var isBusy = true
            holdUp(shown.web) { isBusy = false }
            var preferences = controller.preferences
            preferences.fontSize += 4
            controller.applyPreferences(preferences)
            try await wait { cover(in: shown)?.isFading != false }
            #expect(!isBusy)
        }

        /// A page asked for between the start of the panel's movement and the end of the layout for it.
        enum EarlyMove: CaseIterable, Sendable {
            case turnBeforeTheLayout, turnDuringTheLayout, jumpBeforeTheLayout, jumpDuringTheLayout
            var isTurn: Bool { self == .turnBeforeTheLayout || self == .turnDuringTheLayout }
            var isDuringTheLayout: Bool { self == .turnDuringTheLayout || self == .jumpDuringTheLayout }
        }

        /// Opens the search and moves the reader under the cover.
        private func moveEarly(_ move: EarlyMove, in shown: Shown) async throws {
            let controller = try controller(in: shown)
            let layouts = controller.liveStyleUpdateCount
            // Some pages before the middle in either book.
            let goal = controller is BookReaderViewController ? 0.1 : 0.25
            // The web page answers late enough for the move to come first.
            holdUp(shown.web) {}
            try activate("Search Book", in: shown.window)
            var layoutsAtTheMove: Int?
            // Sooner than the cap, which would take a forgotten picture down as well.
            _ = try await followTheCover(in: shown, within: 2.5, sample: { _ in
                guard layoutsAtTheMove == nil, !move.isDuringTheLayout || controller.liveStyleUpdateCount > layouts
                else { return }
                layoutsAtTheMove = controller.liveStyleUpdateCount
                if move.isTurn { controller.turnPage() } else { controller.jump(toBookProgress: goal) }
            })
            try #require(layoutsAtTheMove == layouts + (move.isDuringTheLayout ? 1 : 0))
        }

        /// The layout puts the web page back where the reader stood before, so a turn would be counted and not seen.
        @Test(
            "The page that the reader counts shows after a move while the text is laid out under the cover",
            arguments: Reader.allCases, EarlyMove.allCases
        )
        func anEarlyMoveIsShownOrNotCounted(reader: Reader, move: EarlyMove) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let controller = try controller(in: shown)
            let before = try await goToTheMiddle(reader, in: shown)
            let reports = shown.log.reports

            try await moveEarly(move, in: shown)

            #expect(try await place(in: shown).page == controller.pageNumber)
            #expect((shown.log.reports > reports) == !move.isTurn)
            try activate("Close Search", in: shown.window)
            _ = try await followTheCover(in: shown)
            let after = try await place(in: shown)
            #expect(after.page == controller.pageNumber)
            if move.isTurn {
                #expect(after == before)
            } else {
                #expect(after.page > 0 && after.page < before.page)
            }
        }

        /// A /book document that scrolls is asked for the place a step has led to, whatever the layout made of it.
        @Test(
            "The place that the EPUB reader counts shows after a move while a scrolling text is laid out under the cover",
            arguments: EarlyMove.allCases
        )
        func anEarlyMoveThroughAScrollingBook(move: EarlyMove) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(.epub, layoutMode: .scroll)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            try await scrollToTheMiddle(in: shown)
            let offset = shown.web.scrollView.contentOffset
            let reports = shown.log.reports

            try await moveEarly(move, in: shown)

            let scrollView = shown.web.scrollView
            let share = scrollView.contentOffset.y / (scrollView.contentSize.height - scrollView.bounds.height)
            #expect(abs(share - controller.currentSnapshot.chapterProgress) < 0.01)
            #expect((shown.log.reports > reports) == !move.isTurn)
            if move.isTurn {
                try activate("Close Search", in: shown.window)
                _ = try await followTheCover(in: shown)
                expectAbout(offset, in: shown)
            } else {
                #expect(abs(share - 0.2) < 0.01)
            }
        }

        @Test("A document that does not come is covered no longer, nor when the panel moves again")
        func aFailedDocumentIsNotCovered() async throws {
            let shown = try await openWithMenu(.book, editions: [english, german])
            defer { shown.close() }
            let controller = try #require(child(TaiyakuBookReaderViewController.self, of: shown.hosting))
            let navigation = RefusedDocument(reader: controller)
            shown.web.navigationDelegate = navigation
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.selectActiveEdition(german.key)
            try #require(cover(in: shown) != nil)
            try await wait { navigation.hasFailed }
            #expect(cover(in: shown) == nil)

            controller.dockedPanelWillMove(opens: false, side: .trailing)
            #expect(cover(in: shown) == nil)
            #expect(shown.web.frame == shown.page.bounds)
        }

        /// Through the controller, as only the size that the text gets at the call tells what the reader counts with.
        @Test(
            "A panel turned back after the window has changed ends at the window's new size",
            arguments: Reader.allCases
        )
        func aResizedWindowIsCountedIn(reader: Reader) async throws {
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let controller = try controller(in: shown)
            let size = shown.page.bounds.size
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            let smaller = CGSize(width: size.width - 100, height: size.height - 50)
            shown.window.frame.size = smaller
            shown.window.layoutIfNeeded()
            let beside = CGSize(width: smaller.width - BookDockedPanel.width, height: smaller.height)
            #expect(shown.web.frame.size == beside)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            #expect(shown.web.frame.size == smaller)
        }

        /// Through the controller, so that no slide begins.
        @Test("A window resized before the panel slides is not taken for the slide", arguments: Reader.allCases)
        func aResizeIsNotTheSlide(reader: Reader) async throws {
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let controller = try controller(in: shown)
            let width = shown.page.bounds.width - 100
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            // The reader has to have seen the page at its old width.
            try await Task.sleep(for: .milliseconds(50))
            shown.window.frame.size.width = width
            shown.window.layoutIfNeeded()
            // Longer than the reader waits for a slide that has begun and stands still, and shorter than for one that
            // has not begun.
            try await Task.sleep(for: .milliseconds(700))
            #expect(shown.page.bounds.width == width)
            #expect(shown.web.frame.width == width - BookDockedPanel.width)
        }

        @Test("A window resized while the panel slides leaves the page beside it", arguments: Reader.allCases)
        func aWindowResizedDuringTheSlide(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let width = shown.page.bounds.width
            try activate("Search Book", in: shown.window)
            _ = try await followTheCover(in: shown, at: 0.1) { shown.window.frame.size.width -= 100 }
            #expect(shown.page.bounds.width == width - 100 - BookDockedPanel.width)
            #expect(shown.web.frame == shown.page.bounds)
            let innerWidth = try await shown.web.evaluateJavaScript("innerWidth") as? Double
            #expect(innerWidth == Double(shown.page.bounds.width))
        }

        @Test("A panel closed while it opens leaves the page as it was", arguments: Reader.allCases)
        func aPanelTurnedBackLeavesNoCover(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let width = shown.page.bounds.width
            let before = try await goToTheMiddle(reader, in: shown)
            try activate("Search Book", in: shown.window)
            // Sooner than the cap, which would take a forgotten picture down as well.
            let covers = try await followTheCover(in: shown, within: 2, at: 0.1) {
                try activate("Close Search", in: shown.window)
            }
            #expect(covers.count == 1)
            #expect(searchField(in: shown) == nil)
            #expect(shown.page.bounds.width == width)
            #expect(shown.web.frame == shown.page.bounds)
            #expect(try await place(in: shown) == before)
        }

        /// Through the controller, as SwiftUI takes longer to answer a button than the reader waits with the layout.
        @Test("A panel turned back before the text is laid out for it leaves no cover", arguments: Reader.allCases)
        func aPanelTurnedBackAtOnceLeavesNoCover(reader: Reader) async throws {
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let controller = try controller(in: shown)
            let before = try await goToTheMiddle(reader, in: shown)
            let layouts = controller.liveStyleUpdateCount
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            // Sooner than the cap, which would take a forgotten picture down as well.
            let covers = try await followTheCover(in: shown, within: 2)
            #expect(covers.count == 1)
            #expect(controller.liveStyleUpdateCount == layouts)
            #expect(shown.web.frame == shown.page.bounds)
            #expect(try await place(in: shown) == before)
        }

        @Test("A jump asked for before the panel is turned back is made", arguments: Reader.allCases)
        func aJumpUnderAPanelTurnedBackAtOnce(reader: Reader) async throws {
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let controller = try controller(in: shown)
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            controller.jump(toBookProgress: 0.25)
            _ = try await followTheCover(in: shown, within: 2)
            #expect(controller.pageNumber > 0)
            #expect(try await place(in: shown).page == controller.pageNumber)
        }

        /// The EPUB reader keeps a jump until the text is laid out.
        @Test("Of two jumps asked for under the cover the later one is the page that shows", arguments: [false, true])
        func theLaterJumpWins(isToAnotherChapter: Bool) async throws {
            let word = "Lighthouse"
            let shown = try await openWithMenu(.epub, lastWord: word)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.jump(toBookProgress: 0.1)
            if isToAnotherChapter {
                controller.jump(toBookProgress: 0.9)
            } else {
                controller.navigateToSearchLocator(firstResult(for: word), query: word, recordBackStack: false)
            }
            _ = try await followTheCover(in: shown, within: 4)
            if isToAnotherChapter {
                #expect(controller.currentSnapshot.chapterIndex == 1)
                #expect(controller.currentSnapshot.chapterProgress > 0.5)
            } else {
                #expect(try await isOnPage(word, in: shown))
            }
        }

        /// The result ends the EPUB reader's wait for the layout, and no other layout comes after it.
        @Test("A result chosen while the text is laid out under the cover shows, and pages turn from there")
        func aResultChosenDuringTheLayout() async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(.epub, lastWord: word)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            let layouts = controller.liveStyleUpdateCount
            // The web page answers late enough for the choice to come first.
            holdUp(shown.web) {}
            try activate("Search Book", in: shown.window)
            var hasChosen = false
            // Sooner than the cap, which would take a forgotten picture down as well.
            _ = try await followTheCover(in: shown, within: 2.5, sample: { _ in
                guard !hasChosen, controller.liveStyleUpdateCount > layouts else { return }
                hasChosen = true
                controller.navigateToSearchLocator(firstResult(for: word), query: word, recordBackStack: false)
            })
            #expect(try await isOnPage(word, in: shown))
            let page = controller.pageNumber
            controller.turnToPreviousPage()
            #expect(controller.pageNumber == page - 1)
        }

        /// The size is again the one that the text is being laid out for, so no other layout comes.
        @Test("A panel opened again while the text is laid out for it leaves the place and the cover to that layout")
        func aPanelOpenedAgainDuringTheLayout() async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(.epub, layoutMode: .scroll)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            // Beside the panel the lines are then too long for the page, and the text becomes longer.
            shown.window.frame.size.width = 700
            try await Task.sleep(for: .milliseconds(500))
            try await scrollToTheMiddle(in: shown)
            let scrollView = shown.web.scrollView
            let height = scrollView.contentSize.height
            let layouts = try HeldLayouts(of: shown.web)
            try activate("Search Book", in: shown.window)
            try await wait { layouts.count == 1 && scrollView.contentSize.height != height }
            try await Task.sleep(for: .milliseconds(100))
            let offset = scrollView.contentOffset

            controller.dockedPanelWillMove(opens: false, side: .trailing)
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            // Longer than the panel slides and WebKit's paint is waited for, and shorter than the cap.
            try await Task.sleep(for: .milliseconds(900))
            #expect(cover(in: shown)?.isFading == false)
            expectAbout(offset, within: 3, in: shown)

            layouts.letThrough()
            _ = try await followTheCover(in: shown, within: 1.5)
            #expect(layouts.count == 1)
            expectAbout(offset, within: 3, in: shown)
            #expect(abs(share(in: shown) - controller.currentSnapshot.chapterProgress) < 0.001)
        }

        /// What loads the EPUB reader's chapter anew.
        enum FreshLoad: CaseIterable, Sendable { case layoutMode, archive, endedWebPage }

        @Test(
            "A jump made while the text is laid out outlasts a fresh load of the chapter",
            arguments: FreshLoad.allCases
        )
        func aKeptJumpOutlastsAFreshLoad(load: FreshLoad) async throws {
            let shown = try await openWithMenu(.epub, layoutMode: load == .layoutMode ? .scroll : .paged)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            let another = try ReaderTurnReportTests.archive(title: "Another", lineCount: 400)
            let layouts = try HeldLayouts(of: shown.web)
            enlargeTheText(of: controller)
            try await wait { layouts.count == 1 }
            controller.jump(toBookProgress: 0.25)
            try #require(controller.currentSnapshot.chapterProgress == 0)
            let reports = shown.log.reports

            _ = try await shown.web.evaluateJavaScript("window.isTheFormerOne = true")
            switch load {
            case .layoutMode:
                var preferences = controller.preferences
                preferences.layoutMode = .paged
                controller.applyPreferences(preferences)
            case .archive:
                shown.shelf?.archive = another
            case .endedWebPage:
                let process = try #require(shown.web.value(forKey: "_webProcessIdentifier") as? pid_t)
                try #require(process > 0 && kill(process, SIGKILL) == 0)
            }
            for _ in 0..<200 {
                let isFresh = try? await shown.web.evaluateJavaScript(
                    "document.readyState === 'complete' && !window.isTheFormerOne"
                ) as? Bool
                if isFresh == true { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            layouts.letThrough()
            try await Task.sleep(for: .milliseconds(1000))

            #expect(abs(controller.currentSnapshot.chapterProgress - 0.5) < 0.07)
            #expect(abs(share(in: shown) - 0.5) < 0.07)
            #expect(shown.log.reports > reports)
        }

        /// The scrubber stands where the reader has let go of it until the next place comes.
        @Test("No place before a jump comes out of the layout that the jump waits for")
        func theLayoutReportsNoPlaceBeforeAJump() async throws {
            let shown = try await openWithMenu(.epub)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            let places = noteSnapshots(of: controller)
            enlargeTheText(of: controller)
            controller.jump(toBookProgress: 0.25)
            try await wait { places.snapshots.contains { abs($0.chapterProgress - 0.5) < 0.07 } }
            #expect(places.snapshots.allSatisfy { abs($0.chapterProgress - 0.5) < 0.07 })
        }

        @Test("The new number of pages is told after a layout, though the jump that waited for it leads nowhere")
        func aJumpToTheSamePageTellsThePages() async throws {
            let shown = try await openWithMenu(.epub)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            let pages = controller.currentSnapshot.pagesInChapter
            let places = noteSnapshots(of: controller)
            shorten(shown)
            controller.applyReconciledPosition(bookProgress: 0)
            try await wait { controller.currentSnapshot.pagesInChapter > pages }
            try await Task.sleep(for: .milliseconds(500))
            #expect(places.snapshots.last?.pagesInChapter == controller.currentSnapshot.pagesInChapter)
        }

        /// A swipe ends the reader's wait for the layout, whose number of pages it then never learns.
        @Test("No swipe begins while the text is laid out, and the reader knows the new number of pages")
        func noSwipeDuringALayout() async throws {
            let shown = try await openWithMenu(.epub)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            let pan = try #require(
                shown.page.gestureRecognizers?.first { $0.delegate === controller && $0 is UIPanGestureRecognizer }
            )
            let velocity: @convention(block) (NSObject, UIView?) -> CGPoint = { _, _ in CGPoint(x: -800, y: 0) }
            try answer(#selector(UIPanGestureRecognizer.velocity(in:)), of: pan, with: velocity)
            try #require(controller.gestureRecognizerShouldBegin(pan))
            let pages = controller.currentSnapshot.pagesInChapter
            let layouts = try HeldLayouts(of: shown.web)

            shorten(shown)
            #expect(!controller.gestureRecognizerShouldBegin(pan))
            try await wait { layouts.count == 1 }
            #expect(!controller.gestureRecognizerShouldBegin(pan))
            layouts.letThrough()
            try await wait { controller.gestureRecognizerShouldBegin(pan) }

            let scrollView = shown.web.scrollView
            let pagesNow = Int((scrollView.contentSize.width / scrollView.bounds.width).rounded())
            #expect(pagesNow > pages && controller.currentSnapshot.pagesInChapter == pagesNow)
        }

        /// UIKit pulls the page inwards when the web view grows beyond the text's end.
        @Test(
            "The last page stands in its place after a panel that is opened again before it has closed",
            arguments: Reader.allCases
        )
        func theLastPageStaysInPlace(reader: Reader) async throws {
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let controller = try controller(in: shown)
            controller.jump(toBookProgress: reader == .epub ? 0.499 : 1)
            try await Task.sleep(for: .milliseconds(600))
            let scrollView = shown.web.scrollView
            let offset = scrollView.contentOffset
            try #require(offset.x > 0 && offset.x == scrollView.contentSize.width - scrollView.bounds.width)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            _ = try await followTheCover(in: shown, within: 2)
            #expect(scrollView.contentOffset == offset)
        }

        /// The chapter loaded ahead gets the page's size as well, and waits at its last page.
        @Test("Turning back leads to a whole page after a panel that is opened again before it has closed")
        func theChapterBeforeStaysInPlace() async throws {
            let shown = try await openWithMenu(.epub)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            controller.jump(toBookProgress: 0.501)
            try await wait { controller.currentSnapshot.chapterIndex == 1 }
            func chapterBefore() -> WKWebView? {
                all(WKWebView.self, in: shown.page).first { $0 !== shown.web && $0.scrollView.contentOffset.x > 0 }
            }
            try await wait { chapterBefore() != nil }
            try await Task.sleep(for: .milliseconds(500))
            let before = try #require(chapterBefore())
            let offset = before.scrollView.contentOffset
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            _ = try await followTheCover(in: shown, within: 2)

            controller.turnToPreviousPage()

            try await Task.sleep(for: .milliseconds(800))
            try #require(controller.currentSnapshot.chapterIndex == 0 && before.isUserInteractionEnabled)
            #expect(before.scrollView.contentOffset == offset)
        }

        /// A vertical book begins where its content ends for UIKit.
        @Test(
            "A scrolling book stands in its place after a panel that is opened again before it has closed",
            arguments: Reader.allCases, [false, true]
        )
        func aScrollingBookStaysInPlace(reader: Reader, isVertical: Bool) async throws {
            let shown = try await openWithMenu(reader, isVertical: isVertical, layoutMode: .scroll)
            defer { shown.close() }
            let controller = try controller(in: shown)
            if !isVertical {
                controller.jump(toBookProgress: reader == .epub ? 0.499 : 1)
                try await Task.sleep(for: .milliseconds(600))
            }
            let scrollView = shown.web.scrollView
            let offset = scrollView.contentOffset
            try #require(offset.x + offset.y > 1000)
            let reports = shown.log.reports
            controller.dockedPanelWillMove(opens: false, side: isVertical ? .leading : .trailing)
            controller.dockedPanelWillMove(opens: true, side: isVertical ? .leading : .trailing)
            _ = try await followTheCover(in: shown, within: 2)
            try await Task.sleep(for: .milliseconds(300))
            #expect(abs(scrollView.contentOffset.x - offset.x) <= 2 && abs(scrollView.contentOffset.y - offset.y) <= 2)
            #expect(shown.log.reports == reports)
        }

        /// Each chapter of an EPUB is a document of its own. A /book document is one, whatever its chapters.
        @Test(
            "A result chosen under the cover is the page that shows",
            arguments: [(Reader.book, 1), (.epub, 1), (.epub, 2)]
        )
        func aResultChosenUnderTheCoverShows(reader: Reader, chapter: Int) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(reader, lastWord: word, ofChapter: chapter)
            defer { shown.close() }
            type(word, into: try await openSearch(in: shown))
            try await wait { result(of: word, in: shown) != nil }
            try activate("Close Search", in: shown.window)
            _ = try await followTheCover(in: shown)
            try #require(try await !isOnPage(word, in: shown))

            try pressFind(in: shown)
            _ = try await followTheCover(in: shown, at: 0.1) {
                let result = try #require(result(of: word, in: shown))
                #expect(result.accessibilityActivate())
            }
            #expect(try await isOnPage(word, in: shown))
        }

        @Test("In a vertical book the cover stands still beside the panel on the left", arguments: Reader.allCases)
        func theCoverStandsStillBesideALeftPanel(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(reader, isVertical: true)
            defer { shown.close() }
            // The results are as wide as the panel without its line, and tell where it is.
            type(reader == .book ? "prose" : "chapter", into: try await openSearch(in: shown))
            try await wait { results(in: shown) != nil }
            try await wait { cover(in: shown) == nil }
            let right = shown.window.bounds.maxX
            try #require(try #require(results(in: shown)).convert(.zero, to: shown.window).x == 0)

            for button in ["Close Search", "Search Book"] {
                if button == "Search Book" {
                    shown.toggleMenu()
                    try await wait { hasMenu(shown) }
                    try await Task.sleep(for: .milliseconds(300))
                }
                var samples: [(cover: CGRect, picture: CGRect, panel: CGRect?)] = []
                try activate(button, in: shown.window)
                _ = try await followTheCover(in: shown, sample: { cover in
                    guard let picture = cover.picture, let coverFrame = drawnFrame(of: cover, in: shown),
                          let pictureFrame = drawnFrame(of: picture, in: shown)
                    else { return }
                    let panel = results(in: shown).flatMap { drawnFrame(of: $0, in: shown) }
                    samples.append((coverFrame, pictureFrame, panel))
                })
                #expect(samples.count > 5, "\(button)")
                #expect(samples.contains { $0.panel != nil }, "\(button)")
                for sample in samples {
                    // The window's edge is on a pixel, and between two the picture would tremble.
                    #expect(abs(sample.picture.maxX - right) < 0.01, "\(button): \(sample)")
                    #expect(sample.cover.minX > (sample.panel?.maxX ?? 0) - 1, "\(button): \(sample)")
                }
                #expect(shown.web.frame == shown.page.bounds, "\(button)")
            }
        }

        @Test("Another edition chosen under the cover shows once the cover has gone", arguments: [true, false])
        func anotherEditionUnderTheCover(isSwap: Bool) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(.book, isComparing: isSwap, editions: [english, german])
            defer { shown.close() }
            let controller = try #require(child(TaiyakuBookReaderViewController.self, of: shown.hosting))
            try activate("Search Book", in: shown.window)
            _ = try await followTheCover(in: shown, at: 0.1) {
                isSwap ? controller.swapEditions() : controller.selectActiveEdition(german.key)
            }
            #expect(controller.currentSnapshot.activeEditionKey == german.key)
            let first = try await shown.web.evaluateJavaScript(
                "document.querySelector('[data-edition]').getAttribute('data-edition')"
            ) as? String
            #expect(first == german.key)
            #expect(shown.web.frame == shown.page.bounds)
        }

        @Test("A web page that has ended is covered no longer")
        func anEndedWebPageIsNotCovered() async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(.book)
            defer { shown.close() }
            let controller = try #require(child(TaiyakuBookReaderViewController.self, of: shown.hosting))
            try activate("Search Book", in: shown.window)
            try await wait { cover(in: shown) != nil }
            controller.webViewWebContentProcessDidTerminate(shown.web)
            #expect(cover(in: shown) == nil)
        }

        /// What takes the EPUB reader from one chapter to the next, each in a web view of its own.
        enum ChapterTurn: CaseIterable, Sendable {
            case slidingTurn, fadingTurn
        }

        @Test(
            "A panel that moves while two chapters show gets a picture of the one that stays",
            arguments: ChapterTurn.allCases
        )
        func oneChapterIsPictured(turn: ChapterTurn) async throws {
            let shown = try await openWithMenu(.epub)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            if turn == .fadingTurn { fadeTurns(of: controller) }
            controller.scrubToBookProgress(0.499)
            try #require(controller.currentSnapshot.pageInChapter == controller.currentSnapshot.pagesInChapter - 1)
            // The next chapter is loaded ahead.
            try await Task.sleep(for: .milliseconds(1500))
            let next = try #require(all(WKWebView.self, in: shown.page).first { $0 !== shown.web })
            let (last, first) = (try PicturedText(of: shown.web), try PicturedText(of: next))
            // Leaves the time to find a fade halfway.
            shown.window.layer.speed = 0.1
            controller.turnPage()
            try #require(next.superview === shown.page && next.frame.minX < shown.page.bounds.maxX + 1)

            controller.dockedPanelWillMove(opens: true, side: .trailing)
            shown.window.layer.speed = 1

            #expect(last.pictured.isEmpty)
            #expect(first.pictured.count == 1)
            #expect(cover(in: shown)?.picture === first.picture)
            #expect(next.transform == .identity && next.alpha == 1)
            _ = try await followTheCover(in: shown)
            #expect(controller.currentSnapshot.chapterIndex == 1)
        }

        @Test(
            "A panel that moves while a swipe has two chapters on the screen gets a picture of both where they stand",
            arguments: SwipedPage.allCases
        )
        func swipedChaptersArePicturedWhereTheyStand(page swiped: SwipedPage) async throws {
            let shown = try await openWithMenu(.epub)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            controller.scrubToBookProgress(0.499)
            try #require(controller.currentSnapshot.pageInChapter == controller.currentSnapshot.pagesInChapter - 1)
            // The next chapter is loaded ahead.
            try await Task.sleep(for: .milliseconds(1500))
            let next = try #require(all(WKWebView.self, in: shown.page).first { $0 !== shown.web })
            var stoodAt: [CGFloat] = []
            let picture = try pictureThePage(in: shown) { stoodAt.append(next.transform.tx) }
            try swipe(by: -300, in: shown, letsGo: swiped == .letGo)
            let place = next.transform.tx
            try #require(next.superview === shown.page && place > 0)
            let chapter = controller.currentSnapshot.chapterIndex

            controller.dockedPanelWillMove(opens: true, side: .trailing)

            #expect(stoodAt == [place])
            #expect(cover(in: shown)?.picture === picture)
            // Beneath, the chapter that stays goes to its place at once.
            let stays = chapter == 1 ? next : shown.web
            #expect(stays.transform == .identity && stays.alpha == 1)
            _ = try await followTheCover(in: shown)
            #expect(controller.currentSnapshot.chapterIndex == chapter)
        }

        @Test("Another archive that comes under the cover shows once the cover has gone")
        func anotherArchiveUnderTheCover() async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(.epub)
            defer { shown.close() }
            let word = "Lighthouse"
            let another = try ReaderTurnReportTests.archive(title: word, endings: [1: word])
            try activate("Search Book", in: shown.window)
            // Sooner than the cap, which would take a forgotten picture down as well.
            _ = try await followTheCover(in: shown, within: 2, at: 0.1) { shown.shelf?.archive = another }
            let text = try await shown.web.evaluateJavaScript("document.body.textContent") as? String
            #expect(text?.contains(word) == true)
            #expect(shown.web.frame == shown.page.bounds)
        }

        /// In pages the next chapter is loaded ahead. A scrolling book loads it when it is asked for.
        @Test(
            "A chapter turned to under the cover stands in its place when the cover goes",
            arguments: [BookLayoutMode.paged, .scroll]
        )
        func aChapterTurnedToUnderTheCover(layoutMode: BookLayoutMode) async throws {
            let shown = try await openWithMenu(.epub, layoutMode: layoutMode)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            if layoutMode == .paged { try await Task.sleep(for: .milliseconds(1500)) }
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            // By now the page is ready, and only the slide's time holds the cover. A slide of the chapter would outlast
            // it.
            try await Task.sleep(for: .milliseconds(290))
            try #require(cover(in: shown)?.isFading == false)
            if layoutMode == .scroll { holdUp(shown.web) {} }
            controller.turnToNextChapter()
            #expect(shown.page.subviews.last is BookPanelCover)
            try await wait { cover(in: shown)?.isFading != false }
            #expect(controller.currentSnapshot.chapterIndex == 1)
            let web = try #require(all(WKWebView.self, in: shown.page).last { $0.isUserInteractionEnabled })
            #expect((web === shown.web) == (layoutMode == .scroll))
            #expect(web.transform == .identity && web.alpha == 1)
            #expect(shown.page.subviews.drop { $0 !== web }.dropFirst().allSatisfy { $0 is BookPanelCover })
        }

        /// A style chosen while the chapter loads has a wait of its own for the page. That one can end between the
        /// chapter's coming and its showing.
        @Test("The cover does not go before the picture of the chapter before")
        func theCoverWaitsForTheChapterToShow() async throws {
            let shown = try await openWithMenu(.epub, layoutMode: .scroll)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            let layouts = try HeldLayouts(of: shown.web)
            let paint = try WithheldPaint(of: shown.web)
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            // By the time the chapter comes, only the page holds the cover.
            holdUp(shown.web) {}
            controller.turnToNextChapter()
            enlargeTheText(of: controller)
            func isChapterBeforePictured() -> Bool {
                !shown.page.subviews.drop { $0 !== shown.web }.dropFirst().allSatisfy { $0 is BookPanelCover }
            }
            // The chapter has come, and its showing waits for a paint that the reader gives up after a while.
            for _ in 0..<400 where !(paint.isAskedFor && layouts.count == 1) {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(paint.isAskedFor && layouts.count == 1)
            try #require(isChapterBeforePictured() && cover(in: shown)?.isFading == false)

            layouts.letThrough()
            for _ in 0..<400 where cover(in: shown)?.isFading == false {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(cover(in: shown)?.isFading != false)
            #expect(!isChapterBeforePictured())
        }

        enum FadingPicture: CaseIterable, Sendable { case ofAResult, ofAWritingDirection }

        @Test("No picture of the page fades on when the cover goes", arguments: FadingPicture.allCases)
        func noPictureFadesUnderTheCover(picture: FadingPicture) async throws {
            let word = "Lighthouse"
            let shown = try await openWithMenu(.epub, isVertical: picture == .ofAWritingDirection, lastWord: word)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            fadeTurns(of: controller)
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            try await Task.sleep(for: .milliseconds(100))
            try #require(cover(in: shown)?.isFading == false)
            // Has a fade that begins under the cover outlast it.
            shown.window.layer.speed = 0.1
            switch picture {
            case .ofAResult:
                controller.navigateToSearchLocator(firstResult(for: word), query: word, recordBackStack: false)
            case .ofAWritingDirection:
                var preferences = controller.preferences
                preferences.writingDirection = .horizontal
                controller.applyPreferences(preferences)
            }
            try #require(shown.page.subviews.count { !($0 is WKWebView) && !($0 is BookPanelCover) } > 1)
            try await wait { cover(in: shown)?.isFading != false }
            #expect(controller.pageNumber > 0 || picture == .ofAWritingDirection)
            #expect(shown.page.subviews.drop { $0 !== shown.web }.dropFirst().allSatisfy { $0 is BookPanelCover })
        }

        /// The chapter before stays on the page then, and unlike a /book document that fails it can be laid out and
        /// painted, so the cover goes as it always does.
        @Test("A chapter that does not come is covered no longer than another, nor when the panel moves again")
        func aFailedChapterIsNotCoveredForLong() async throws {
            let shown = try await openWithMenu(.epub, layoutMode: .scroll)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            // The reader takes WebKit's own error of a refusal for the end of a load that another has replaced.
            let navigation = RefusedDocument(reader: controller, failure: URLError(.cannotOpenFile))
            shown.web.navigationDelegate = navigation
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            controller.turnToNextChapter()
            // Sooner than the cap, which would take a forgotten picture down as well.
            _ = try await followTheCover(in: shown, within: 2)
            #expect(navigation.hasFailed)
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            _ = try await followTheCover(in: shown, within: 2)
        }

        @Test("A chapter whose web page has ended is covered until it is back")
        func anEndedChapterIsCoveredUntilItIsBack() async throws {
            let shown = try await openWithMenu(.epub)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            controller.dockedPanelWillMove(opens: true, side: .trailing)
            controller.dockedPanelWillMove(opens: false, side: .trailing)
            _ = try await shown.web.evaluateJavaScript("window.isTheEndedOne = true")
            // WebKit's own way to end the process needs an entitlement that a test does not have.
            let process = try #require(shown.web.value(forKey: "_webProcessIdentifier") as? pid_t)
            try #require(process > 0 && kill(process, SIGKILL) == 0)
            // Sooner than the cap, which would take a forgotten picture down as well.
            _ = try await followTheCover(in: shown, within: 2.5)
            let text = try await shown.web.evaluateJavaScript("document.body.textContent") as? String
            #expect(text?.contains("Chapter 1") == true)
            let isTheEndedOne = try await shown.web.evaluateJavaScript("window.isTheEndedOne === true") as? Bool
            #expect(isTheEndedOne == false)
        }

        @Test("A window made narrow with the search panel open gets no cover", arguments: Reader.allCases)
        func aNarrowWindowGetsNoCover(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            let width = shown.page.bounds.width
            type("a", into: try await openSearch(in: shown))
            try await wait { !hasMenu(shown) && cover(in: shown) == nil }
            try #require(shown.page.bounds.width == width - BookDockedPanel.width)
            var widths: Set<CGFloat> = []
            shown.hosting.traitOverrides.horizontalSizeClass = .compact
            for _ in 0..<50 {
                try await Task.sleep(for: .milliseconds(10))
                #expect(cover(in: shown) == nil)
                widths.insert(shown.web.bounds.width)
            }
            #expect(searchField(in: shown) == nil)
            #expect(shown.hosting.presentedViewController != nil)
            // Without a cover the text would be seen at every width on the way.
            #expect(widths.subtracting([width, width - BookDockedPanel.width]).isEmpty)
            #expect(shown.web.bounds.width == width)
        }

        @Test("Beside a docked search panel the status bar shows and hides with the menu", arguments: Reader.allCases)
        func theStatusBarGoesWithTheMenu(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            #expect(shown.log.hidesStatusBar == false)
            let field = try await openSearch(in: shown)
            #expect(shown.log.hidesStatusBar == false)
            type("a", into: field)
            try await wait { !hasMenu(shown) }
            #expect(shown.log.hidesStatusBar == true)
            #expect(searchField(in: shown) != nil)
            shown.toggleMenu()
            try await wait { hasMenu(shown) }
            #expect(shown.log.hidesStatusBar == false)
        }

        /// No test's window has a status bar, so the room that one takes is given by hand. With the bar hidden there is
        /// none left, as on an iPad.
        @Test(
            "The docked panel's field keeps its place when the status bar goes and comes",
            arguments: Reader.allCases, [false, true]
        )
        func theFieldStaysWithoutTheStatusBar(reader: Reader, isVertical: Bool) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(reader, isVertical: isVertical)
            defer { shown.close() }
            let barHeight: CGFloat = 32
            func setBar(shows: Bool) {
                setRoom(shows ? barHeight : 0, above: shown)
            }
            /// Every place that the field has within half a second.
            func fieldTops() async throws -> Set<CGFloat> {
                var tops: Set<CGFloat> = []
                for _ in 0..<50 {
                    let field = try #require(searchField(in: shown))
                    tops.insert(field.convert(field.bounds, to: shown.window).minY)
                    try await Task.sleep(for: .milliseconds(10))
                }
                return tops
            }
            setBar(shows: true)
            let field = try await openSearch(in: shown)
            let top = field.convert(field.bounds, to: shown.window).minY
            try #require(top > barHeight)

            type("a", into: field)
            try await wait { !hasMenu(shown) }
            setBar(shows: false)
            #expect(try await fieldTops() == [top], "the bar has gone")
            shown.toggleMenu()
            try await wait { hasMenu(shown) }
            setBar(shows: true)
            #expect(try await fieldTops() == [top], "the bar is back")

            // Opened while the bar is hidden, the panel leaves the same room for it.
            try activate("Close Search", in: shown.window)
            try await wait { searchField(in: shown) == nil && cover(in: shown) == nil }
            if hasMenu(shown) { shown.toggleMenu() }
            try await wait { !hasMenu(shown) }
            setBar(shows: false)
            try pressFind(in: shown)
            try await wait { searchField(in: shown) != nil && cover(in: shown) == nil }
            #expect(try await fieldTops() == [top], "opened without the bar")
        }

        /// A window below the top of the screen has less room above its content, as much with the status bar as without.
        @Test("The docked panel's field goes with the room that a moved window has", arguments: Reader.allCases)
        func theFieldGoesWithTheWindow(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            func setRoom(_ height: CGFloat) {
                self.setRoom(height, above: shown)
            }
            setRoom(32)
            let field = try await openSearch(in: shown)
            try await wait { cover(in: shown) == nil }
            func top() async throws -> CGFloat {
                try await Task.sleep(for: .milliseconds(200))
                return try #require(searchField(in: shown)).convert(field.bounds, to: shown.window).minY
            }
            let atTheTop = try await top()

            setRoom(10)
            #expect(try await top() == atTheTop - 22, "moved down")
            setRoom(32)
            #expect(try await top() == atTheTop, "moved up")
            setRoom(0)
            #expect(try await top() == atTheTop, "the bar has gone")
            shown.window.frame.size.width -= 100
            #expect(try await top() == atTheTop, "made narrower without the bar")
            setRoom(32)
            #expect(try await top() == atTheTop, "the bar is back")
        }

        /// A panel on its way out is laid out no more, and has the new safe area all the same.
        @Test(
            "The docked panel's field keeps its height while the panel closes with the menu and the status bar",
            arguments: Reader.allCases, [false, true]
        )
        func theFieldLeavesAtItsHeight(reader: Reader, isVertical: Bool) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let shown = try await openWithMenu(reader, isVertical: isVertical)
            defer { shown.close() }
            shown.hosting.additionalSafeAreaInsets.top = 32
            shown.hosting.view.layoutIfNeeded()
            let field = try await openSearch(in: shown)
            try await wait { cover(in: shown) == nil }
            let top = try #require(drawnFrame(of: field, in: shown)).minY

            shown.toggleMenu()
            shown.hosting.additionalSafeAreaInsets.top = 0
            var tops: Set<CGFloat> = []
            _ = try await followTheCover(in: shown, sample: { _ in
                guard searchField(in: shown) === field, let frame = drawnFrame(of: field, in: shown) else { return }
                tops.insert(frame.minY)
            })
            #expect(tops == [top])
            #expect(searchField(in: shown) == nil)
        }

        /// The window is no taller than an 11-inch iPad in landscape: in a taller one the panel has room to spare,
        /// and stands lower than it has to.
        @Test("At the largest text size the text settings open below the top bar", arguments: Reader.allCases)
        func theTextSettingsLeaveTheTopBarFree(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            // The title needs its chapter's line for a bar this tall, and a /book document has one only with chapters.
            let shown = try await open(reader, editions: [english], size: CGSize(width: 1194, height: 834))
            defer { shown.close() }
            shown.hosting.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            func element(_ label: String) -> NSObject? {
                AccessibilityAutomation.elements(in: shown.window).first { $0.accessibilityLabel == label }
            }
            shown.toggleMenu()
            try await wait { element("Appearance Settings") != nil && shown.log.title != nil }
            try await Task.sleep(for: .milliseconds(400))
            let title = try #require(shown.log.title)
            let button = try #require(element("Appearance Settings"))
            let buttonFrame = button.accessibilityFrame
            // Otherwise the case measures the ordinary text size, where a fixed distance is enough.
            #expect(title.height > 80, "title=\(title)")

            #expect(button.accessibilityActivate())
            try await wait { element("Done") != nil }
            try await Task.sleep(for: .milliseconds(400))
            let done = try #require(element("Done")).accessibilityFrame
            #expect(done.minY > title.maxY, "done=\(done) title=\(title)")
            #expect(done.minY > buttonFrame.maxY, "done=\(done) button=\(buttonFrame)")
        }

        // MARK: - The way back in the search panel

        @Test("A chosen result brings a way back in the panel, which leads to the page from before it",
              arguments: Reader.allCases)
        func theWayBackComesWithAResult(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(reader, lastWord: word)
            defer { shown.close() }
            let first = try await search(for: word, fromTheMiddleOf: reader, in: shown)
            let labels = rows(in: shown).map(\.accessibilityLabel)
            #expect(wayBack(in: shown) == nil)

            try await choose(word, in: shown)
            #expect(rows(in: shown).contains { $0.accessibilityTraits.contains(.selected) })
            let (reports, tapped) = (shown.log.reports, ProcessInfo.processInfo.systemUptime)
            try activate(wayBackLabel, in: shown.window)
            try await expectReturn(to: first, in: shown)
            #expect(shown.log.reports > reports)
            #expect(try #require(shown.log.began) >= tapped, "reported with the time of an earlier movement")
            #expect(wayBack(in: shown) == nil)
            #expect(searchField(in: shown)?.text == word)
            #expect(rows(in: shown).map(\.accessibilityLabel) == labels)
            #expect(!rows(in: shown).contains { $0.accessibilityTraits.contains(.selected) })
        }

        /// Back in the menu leads to the first result here, from which the /book reader began its second search.
        @Test("The way back in the panel outlasts new words", arguments: Reader.allCases)
        func theWayBackOutlastsNewWords(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let (word, another) = ("Lighthouse", "Harbour")
            let shown = try await openWithMenu(reader, lastWord: word, otherWord: another)
            defer { shown.close() }
            let first = try await search(for: word, fromTheMiddleOf: reader, in: shown)
            try await choose(word, in: shown)
            let field = try #require(searchField(in: shown))
            field.text = ""
            type(another, into: field)
            try await choose(another, in: shown)
            try activate(wayBackLabel, in: shown.window)
            try await expectReturn(to: first, in: shown)
        }

        @Test("The way back goes once the panel is closed and no result is marked", arguments: Reader.allCases)
        func theWayBackGoesWithTheSearch(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(reader, lastWord: word)
            defer { shown.close() }
            _ = try await search(for: word, fromTheMiddleOf: reader, in: shown)
            try await choose(word, in: shown)
            try activate("Close Search", in: shown.window)
            _ = try await followTheCover(in: shown)
            try activate("Clear Search", in: shown.window)
            try await wait { !elements(in: shown.window).contains { $0.label == "Next Match" } }

            _ = try await openSearch(in: shown)
            try await wait { result(of: word, in: shown) != nil }
            #expect(wayBack(in: shown) == nil)
            try await choose(word, in: shown)
        }

        @Test("The way back is still there when the panel is opened again with a result marked",
              arguments: Reader.allCases)
        func theWayBackStaysWithTheMatch(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(reader, lastWord: word)
            defer { shown.close() }
            let first = try await search(for: word, fromTheMiddleOf: reader, in: shown)
            try await choose(word, in: shown)
            try activate("Close Search", in: shown.window)
            _ = try await followTheCover(in: shown)
            try activate("Search Book", in: shown.window)
            _ = try await followTheCover(in: shown)
            try activate(wayBackLabel, in: shown.window)
            try await expectReturn(to: first, in: shown)
        }

        enum Passage: CaseIterable, Sendable { case pages, button, slider, draggedSlider, link }

        /// Chooses a result on the last page of an EPUB's first chapter, closes the panel, and goes on into the second.
        private func readOn(by passage: Passage, from word: String, in shown: Shown) async throws -> Place {
            let first = try await search(for: word, fromTheMiddleOf: .epub, in: shown)
            try await choose(word, in: shown)
            try activate("Close Search", in: shown.window)
            _ = try await followTheCover(in: shown)
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            #expect(controller.currentSnapshot.chapterIndex == 0)
            switch passage {
            case .pages:
                for _ in 0..<5 where controller.currentSnapshot.chapterIndex == 0 {
                    controller.turnPage()
                    try await Task.sleep(for: .milliseconds(600))
                }
            case .button, .slider, .draggedSlider:
                shown.toggleMenu()
                try await wait { hasMenu(shown) }
                try await Task.sleep(for: .milliseconds(300))
                if passage == .button {
                    try activate("Next Chapter", in: shown.window)
                } else {
                    try moveSlider(to: 0.9, isDragged: passage == .draggedSlider, in: shown)
                }
            case .link:
                controller.navigateToTOCItem(EPUBTOCItem(id: "", title: "", href: "", fragment: nil, spineIndex: 1))
            }
            try await wait { controller.currentSnapshot.chapterIndex == 1 }
            try await Task.sleep(for: .milliseconds(400))
            #expect(!elements(in: shown.window).contains { $0.label == "Next Match" })
            return first
        }

        private func moveSlider(to value: Float, isDragged: Bool, in shown: Shown) throws {
            let slider = try #require(all(UISlider.self, in: shown.hosting.view).first)
            if isDragged {
                report(.touchDown, of: slider)
                slider.value = (slider.value + value) / 2
                report(.valueChanged, of: slider)
            }
            slider.value = value
            report(.valueChanged, of: slider)
            report(.touchUpInside, of: slider)
        }

        @Test("Reading on into another chapter of an EPUB unmarks the result and keeps the way back",
              arguments: [Passage.pages, .link])
        func theWayBackOutlastsAChapter(passage: Passage) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(.epub, lastWord: word)
            defer { shown.close() }
            let first = try await readOn(by: passage, from: word, in: shown)
            // Opened and closed without using it.
            _ = try await openSearch(in: shown)
            try await wait { wayBack(in: shown) != nil }
            #expect(!rows(in: shown).contains { $0.accessibilityTraits.contains(.selected) })
            try activate("Close Search", in: shown.window)
            _ = try await followTheCover(in: shown)

            _ = try await openSearch(in: shown)
            try await wait { result(of: word, in: shown) != nil && cover(in: shown) == nil }
            try activate(wayBackLabel, in: shown.window)
            try await expectReturn(to: first, in: shown)
        }

        @Test("The slider and the chapter button let go of the way back, into another chapter of an EPUB too",
              arguments: [Passage.button, .slider, .draggedSlider])
        func theControlsTakeTheWayBack(passage: Passage) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(.epub, lastWord: word)
            defer { shown.close() }
            _ = try await readOn(by: passage, from: word, in: shown)
            _ = try await openSearch(in: shown)
            try await wait { result(of: word, in: shown) != nil }
            #expect(wayBack(in: shown) == nil)
        }

        @Test("A result that is not found on an EPUB's page is unmarked and leaves the way back")
        func aMissingResultLeavesTheWayBack() async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(.epub, lastWord: word)
            defer { shown.close() }
            _ = try await search(for: word, fromTheMiddleOf: .epub, in: shown)
            try await choose(word, in: shown)
            try activate("Close Search", in: shown.window)
            _ = try await followTheCover(in: shown)
            try await wait { elements(in: shown.window).contains { $0.label == "Next Match" } }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            controller.navigateToSearchLocator(firstResult(for: word), query: "Nowhere", recordBackStack: false)
            try await wait { !elements(in: shown.window).contains { $0.label == "Next Match" } }
            try await Task.sleep(for: .milliseconds(200))
            #expect(controller.currentSnapshot.canReturnToSearchStart)
        }

        enum Farewell: CaseIterable, Sendable { case emptied, otherWords, back, slider }

        @Test("In another chapter of an EPUB the way back still goes with the search", arguments: Farewell.allCases)
        func theWayBackGoesInAnotherChapterToo(farewell: Farewell) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(.epub, lastWord: word)
            defer { shown.close() }
            _ = try await readOn(by: .pages, from: word, in: shown)
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            #expect(controller.currentSnapshot.canReturnToSearchStart)
            switch farewell {
            case .emptied, .otherWords:
                let field = try await openSearch(in: shown)
                try await wait { wayBack(in: shown) != nil }
                field.text = ""
                if farewell == .emptied { reportEditing(field) } else { type("chapter", into: field) }
                try await Task.sleep(for: .milliseconds(600))
                #expect(controller.currentSnapshot.canReturnToSearchStart)
                try activate("Close Search", in: shown.window)
            case .back:
                // Follows a link first, so that Back leads there and not to the place from before the search.
                controller.navigateToTOCItem(EPUBTOCItem(id: "", title: "", href: "", fragment: nil, spineIndex: 0))
                try await wait { controller.currentSnapshot.chapterIndex == 0 }
                #expect(controller.currentSnapshot.canReturnToSearchStart)
                shown.toggleMenu()
                try await wait { hasMenu(shown) }
                try await Task.sleep(for: .milliseconds(300))
                try activate("Return to Previous Location", in: shown.window)
            case .slider:
                shown.toggleMenu()
                try await wait { hasMenu(shown) }
                try await Task.sleep(for: .milliseconds(300))
                try moveSlider(to: 0.9, isDragged: true, in: shown)
            }
            try await wait { !controller.currentSnapshot.canReturnToSearchStart }
        }

        enum EditionChange: CaseIterable, Sendable { case book, epub, epubOfTheSameArchive, archiveOfTheSameEpub }

        @Test("Another edition takes the way back with it", arguments: EditionChange.allCases)
        func anotherEditionTakesTheWayBack(change: EditionChange) async throws {
            let reader: Reader = change == .book ? .book : .epub
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let editions = [english, german].map {
                TestEdition(key: $0.key, label: $0.label, chapters: [59: word], blockCount: 60)
            }
            let shown = try await openWithMenu(reader, lastWord: word, editions: editions)
            defer { shown.close() }
            _ = try await search(for: word, fromTheMiddleOf: reader, in: shown)
            try await choose(word, in: shown)
            switch change {
            case .book:
                let controller = try #require(child(TaiyakuBookReaderViewController.self, of: shown.hosting))
                controller.selectActiveEdition(german.key)
                try await wait { controller.currentSnapshot.activeEditionKey == german.key }
            case .epubOfTheSameArchive:
                let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
                let noted = noteSnapshots(of: controller)
                try #require(shown.shelf).editionKey = german.key
                try await wait { noted.snapshots.last?.activeEditionKey == german.key }
                let told = try #require(noted.snapshots.first)
                #expect(!told.canReturnToSearchStart)
                #expect(told.activeEditionKey == english.key, "told only once the other edition has loaded")
            case .archiveOfTheSameEpub:
                let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
                // With the menu open the search panel stays, though the other archive empties it.
                shown.toggleMenu()
                try await wait { hasMenu(shown) }
                let page = controller.pageNumber
                try #require(page > 0)
                let noted = noteSnapshots(of: controller)
                try #require(shown.shelf).archive = try ReaderTurnReportTests.archive(lineCount: 40)
                try await wait { !noted.snapshots.isEmpty }
                let told = try #require(noted.snapshots.first)
                #expect(!told.canReturnToSearchStart)
                #expect(told.pageInChapter == page, "told only once the other archive has loaded")
                try await wait { wayBack(in: shown) == nil }
                return
            case .epub:
                let shelf = try #require(shown.shelf)
                shelf.archive = try ReaderTurnReportTests.archive(lineCount: 400, endings: [1: word])
                shelf.editionKey = german.key
                // Emptied by the other archive, the search closes.
                try await wait { searchField(in: shown) == nil }
                type(word, into: try await openSearch(in: shown))
            }
            try await wait { result(of: word, in: shown) != nil }
            try await Task.sleep(for: .milliseconds(400))
            #expect(searchField(in: shown)?.text == word)
            #expect(wayBack(in: shown) == nil)
        }

        @Test("The way back used under the cover leads to the page that shows once the cover has gone",
              arguments: Reader.allCases)
        func theWayBackUnderTheCover(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(reader, lastWord: word)
            defer { shown.close() }
            let first = try await search(for: word, fromTheMiddleOf: reader, in: shown)
            try await choose(word, in: shown)
            try activate("Close Search", in: shown.window)
            _ = try await followTheCover(in: shown)
            try #require(try await place(in: shown).text > first.text)

            try pressFind(in: shown)
            _ = try await followTheCover(in: shown, at: 0.1) { try activate(wayBackLabel, in: shown.window) }
            #expect(try await place(in: shown) == first)
        }

        /// The panel makes the page narrower, and the page there that holds the start of the wide one can begin before it.
        @Test("Used beside the page, the way back leads to the same page also once the panel is closed",
              arguments: [1, 2], [false, true])
        func theWayBackLeadsToTheWidePage(chapter: Int, isMenusBack: Bool) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            // Paragraphs of many lines, which break elsewhere on the narrower page.
            let shown = try await openWithMenu(.epub, lastWord: word, ofChapter: chapter, sentencesPerLine: 3)
            defer { shown.close() }
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            for page in 1...6 {
                controller.turnPage()
                try await wait { controller.pageNumber == page }
                try await Task.sleep(for: .milliseconds(400))
                let field = try await openSearch(in: shown)
                field.text = ""
                type(word, into: field)
                try await wait { result(of: word, in: shown) != nil && cover(in: shown) == nil }
                #expect(try #require(result(of: word, in: shown)).accessibilityActivate())
                try await wait { wayBack(in: shown) != nil && controller.pageNumber > 12 }
                #expect(controller.currentSnapshot.chapterIndex == chapter - 1)
                try await Task.sleep(for: .milliseconds(400))
                if isMenusBack { controller.navigateBack() } else { try activate(wayBackLabel, in: shown.window) }
                try await wait { wayBack(in: shown) == nil }
                try await Task.sleep(for: .milliseconds(600))
                try activate("Close Search", in: shown.window)
                _ = try await followTheCover(in: shown)
                #expect(controller.currentSnapshot.chapterIndex == 0)
                let after = controller.pageNumber
                #expect(after == page)
                if after < page { controller.turnPage() }
            }
        }

        /// With the panel closed, the slider unmarks the result and so lets go of the way back. That is told before the
        /// chapter is there.
        @Test("The EPUB reader's slider stays where it was put while the chapter there loads")
        func theSliderWaitsForItsChapter() async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(.epub, lastWord: word)
            defer { shown.close() }
            _ = try await search(for: word, fromTheMiddleOf: .epub, in: shown)
            try await choose(word, in: shown)
            try activate("Close Search", in: shown.window)
            _ = try await followTheCover(in: shown)
            shown.toggleMenu()
            try await wait { !all(UISlider.self, in: shown.hosting.view).isEmpty }
            try await Task.sleep(for: .milliseconds(300))
            let slider = try #require(all(UISlider.self, in: shown.hosting.view).first)
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            let noted = noteSnapshots(of: controller)
            func readsOut(_ share: String) -> Bool { elements(in: shown.window).contains { $0.label.contains(share) } }

            // So that the chapter takes its time.
            holdUp(try #require(all(WKWebView.self, in: shown.page).last { $0.isUserInteractionEnabled })) {}
            // In one step, as VoiceOver moves it.
            slider.value = 0.9
            report(.valueChanged, of: slider)
            report(.touchUpInside, of: slider)
            try await wait { !noted.snapshots.isEmpty }
            try await Task.sleep(for: .milliseconds(200))
            #expect(noted.snapshots.map(\.canReturnToSearchStart) == [false])
            #expect(noted.snapshots.map(\.chapterIndex) == [0], "told only once the chapter has loaded")
            #expect(abs(slider.value - 0.9) < 0.01, "\(slider.value)")
            #expect(readsOut("90%"))

            try await wait { noted.snapshots.last?.chapterIndex == 1 }
            try await Task.sleep(for: .milliseconds(400))
            let progress = try #require(noted.snapshots.last).bookProgress
            #expect(abs(Double(slider.value) - progress) < 0.01, "slider=\(slider.value) book=\(progress)")
        }

        /// The panel opens without results, and they come in the place of what stands there then.
        @Test("The results stand still when the way back is used far down in them", arguments: Reader.allCases)
        func theResultsStandStill(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = reader == .book ? "Readable" : "Line"
            let shown = try await openWithMenu(reader)
            defer { shown.close() }
            _ = try await goToTheMiddle(reader, in: shown)
            type(word, into: try await openSearch(in: shown))
            try await choose(word, in: shown)
            try await Task.sleep(for: .milliseconds(400))
            let list = try #require(results(in: shown))
            HandOnAList.put(on: list)
            for offset in [600, 560] as [CGFloat] {
                list.contentOffset.y = offset
                list.layoutIfNeeded()
            }
            HandOnAList.takeAway()
            try await wait { wayBack(in: shown) != nil }
            try await Task.sleep(for: .milliseconds(400))
            let row = try #require(list.visibleCells.first { $0.frame.minY > list.contentOffset.y + 200 })
            let before = row.convert(row.bounds, to: nil).minY

            try activate(wayBackLabel, in: shown.window)
            try await wait { wayBack(in: shown) == nil }
            try await Task.sleep(for: .milliseconds(400))
            let after = row.convert(row.bounds, to: nil).minY
            #expect(abs(after - before) <= 0.5, "after=\(after) before=\(before)")
        }

        @Test("The current result is marked without an image", arguments: Reader.allCases)
        func theCurrentResultHasNoArrow(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(reader, lastWord: word)
            defer { shown.close() }
            _ = try await search(for: word, fromTheMiddleOf: reader, in: shown)
            let parts = try drawnParts(ofTheRowOf: word, in: shown)
            #expect(try #require(result(of: word, in: shown)).accessibilityActivate())
            try await wait { result(of: word, in: shown)?.accessibilityTraits.contains(.selected) == true }
            try await Task.sleep(for: .milliseconds(400))
            #expect(try drawnParts(ofTheRowOf: word, in: shown) == parts)
        }

        @Test("Return and the shortcut for the next match bring the way back too",
              arguments: Reader.allCases, [Choice.returnKey, .shortcut])
        func anyChoiceBringsTheWayBack(reader: Reader, by choice: Choice) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(reader, lastWord: word)
            defer { shown.close() }
            let first = try await search(for: word, fromTheMiddleOf: reader, in: shown)
            #expect(wayBack(in: shown) == nil)
            try await choose(word, by: choice, in: shown)
            try activate(wayBackLabel, in: shown.window)
            try await expectReturn(to: first, in: shown)
        }

        /// The panel is closed and no result marked before the shortcut, and that alone forgets nothing after it.
        @Test("A result chosen by the shortcut with the panel closed brings the way back", arguments: Reader.allCases)
        func aChoiceWithoutThePanelBringsTheWayBack(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(reader, lastWord: word)
            defer { shown.close() }
            _ = try await search(for: word, fromTheMiddleOf: reader, in: shown)
            try activate("Close Search", in: shown.window)
            _ = try await followTheCover(in: shown)
            let first = try await place(in: shown)

            try press("g", in: shown)
            try await waitForPage(of: word, in: shown)
            try activate("Search Book", in: shown.window)
            _ = try await followTheCover(in: shown)
            try activate(wayBackLabel, in: shown.window)
            try await wait { wayBack(in: shown) == nil }
            try activate("Close Search", in: shown.window)
            _ = try await followTheCover(in: shown)
            #expect(try await place(in: shown) == first)
        }

        enum Choice: CaseIterable, Sendable { case tap, returnKey, shortcut }

        /// The list of results sees no change then, so the reader has to tell of the choice.
        @Test("The current result chosen again brings back a hidden way back",
              arguments: Reader.allCases, Choice.allCases)
        func theCurrentResultShowsTheWayBack(reader: Reader, again: Choice) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(reader, lastWord: word)
            defer { shown.close() }
            _ = try await search(for: word, fromTheMiddleOf: reader, in: shown)
            try await choose(word, in: shown)
            let list = try #require(results(in: shown))
            // So low that a list of one result scrolls.
            shown.window.frame.size.height -= list.bounds.height - list.contentSize.height
            shown.window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(600))
            try #require(results(in: shown) === list && list.adjustedContentInset.top > 30)
            HandOnAList.put(on: list)
            list.contentOffset.y = 30 - list.adjustedContentInset.top
            HandOnAList.takeAway()
            try await wait { wayBack(in: shown) == nil }

            try makeChoice(of: word, by: again, in: shown)
            try await wait { wayBack(in: shown) != nil }
        }

        /// The panel is opened beside the page, because the sheet's field cannot be reached in a test's window.
        @Test("The way back closes the sheet and leaves the menu closed", arguments: Reader.allCases)
        func theWayBackClosesTheSheet(reader: Reader) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let word = "Lighthouse"
            let shown = try await openWithMenu(reader, lastWord: word)
            defer { shown.close() }
            let first = try await search(for: word, fromTheMiddleOf: reader, in: shown)
            try await choose(word, in: shown)
            shown.hosting.traitOverrides.horizontalSizeClass = .compact
            try await wait { shown.hosting.presentedViewController != nil && shown.log.hidesStatusBar == false }
            try await Task.sleep(for: .milliseconds(300))
            let sheet = try #require(shown.hosting.presentedViewController?.view)
            try activate(wayBackLabel, in: sheet)
            // The reader's word for it: an open sheet or menu shows the status bar.
            try await wait { shown.log.hidesStatusBar == true }
            #expect(!hasMenu(shown))
            // Beside the panel again, the page is as wide as it was for the first place.
            shown.hosting.traitOverrides.horizontalSizeClass = .regular
            try await Task.sleep(for: .milliseconds(600))
            try pressFind(in: shown)
            _ = try await followTheCover(in: shown)
            #expect(try await place(in: shown) == first)
        }

        // MARK: - Helpers

        /// Has the reader's safe area begin `height` below the window's top, whatever the window keeps clear itself.
        private func setRoom(_ height: CGFloat, above shown: Shown) {
            shown.hosting.additionalSafeAreaInsets.top = height - shown.window.safeAreaInsets.top
            shown.hosting.view.layoutIfNeeded()
        }

        private let englishChapter = "Chapter One"
        private let japaneseChapter = "第一章 港町の朝"
        private let longChapter = "A Chapter With a Long Title of Its Own"
        private var english: TestEdition { TestEdition(key: "en", label: "English", chapters: [0: englishChapter]) }
        private var german: TestEdition { TestEdition(key: "de", label: "German") }
        private var japanese: TestEdition { TestEdition(key: "ja", label: "Japanese", chapters: [0: japaneseChapter]) }

        /// Waits until the open menu names this chapter, or none, and has settled.
        private func waitForChapter(
            _ chapter: String?,
            in shown: Shown,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            try await wait(sourceLocation: sourceLocation) {
                let labels = elements(in: shown.window).map(\.label)
                return labels.contains("Close Reader")
                    && [englishChapter, japaneseChapter, longChapter].allSatisfy { labels.contains($0) == ($0 == chapter) }
            }
            try await Task.sleep(for: .milliseconds(400))
        }

        /// A reader at a place without a chapter name, and what takes it to a place with one and back.
        private func openWithoutChapter(
            _ reader: Reader,
            isComparing: Bool = false,
            size: CGSize,
            isCompact: Bool? = nil
        ) async throws -> (shown: Shown, goToChapter: @MainActor (Bool) -> Void) {
            let shown = try await open(
                reader,
                isComparing: isComparing,
                editions: [german, english],
                // The first file comes before the table of contents begins.
                archive: reader == .epub ? try ReaderTurnReportTests.archive(contents: [2: englishChapter]) : nil,
                size: size,
                isCompact: isCompact
            )
            var isAtChapter = false
            let go: @MainActor () -> Void
            switch reader {
            case .book:
                let controller = try #require(child(TaiyakuBookReaderViewController.self, of: shown.hosting))
                let (named, unnamed) = (english.key, german.key)
                go = {
                    if isComparing {
                        controller.swapEditions()
                    } else {
                        controller.selectActiveEdition(isAtChapter ? named : unnamed)
                    }
                }
            case .epub:
                let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
                go = { isAtChapter ? controller.turnToNextChapter() : controller.turnToPreviousChapter() }
            }
            return (shown, { wanted in
                guard wanted != isAtChapter else { return }
                isAtChapter = wanted
                go()
            })
        }

        private func expectAsHighAsItsText(
            _ glass: CGRect,
            hasChapter: Bool,
            in shown: Shown,
            sourceLocation: SourceLocation = #_sourceLocation
        ) {
            func line(_ style: UIFont.TextStyle) -> CGFloat {
                UIFont.preferredFont(forTextStyle: style, compatibleWith: shown.hosting.traitCollection).lineHeight
            }
            // With 7 pt above and below the text, and 2 pt between the lines.
            let height = 14 + line(.subheadline) + (hasChapter ? 2 + line(.caption1) : 0)
            #expect(
                abs(glass.height - height) < 2,
                "glass=\(glass) text=\(height) chapter: \(hasChapter)",
                sourceLocation: sourceLocation
            )
        }

        /// Without it the compared pages have no sentence to select. Each block has one.
        private func oneToOne(_ first: TestEdition, _ second: TestEdition) -> TaiyakuBookAlignment {
            let pairs = (0..<min(first.blockCount, second.blockCount)).map { [$0, $0 + 1, $0, $0 + 1] }
            return TaiyakuBookAlignment(to: second.key, links: pairs, sentences: pairs)
        }

        /// Selects a few letters of the first sentence and chooses Highlight match, and returns once the pill stands.
        private func startTheHighlightMatchMode(in shown: Shown) async throws {
            let controller = try #require(child(TaiyakuBookReaderViewController.self, of: shown.hosting))
            let isSelected = try await shown.web.evaluateJavaScript("""
                (function() {
                    var sentence = document.querySelector('[data-edition] [data-sentence]');
                    var text = document.createTreeWalker(sentence, NodeFilter.SHOW_TEXT).nextNode();
                    getSelection().setBaseAndExtent(text, 2, text, 6);
                    return !getSelection().isCollapsed;
                })()
                """) as? Bool
            try #require(isSelected == true)
            controller.highlightSelectedMatchForTesting()
            try await wait { controller.currentSnapshot.isHighlightMatchModeOn && shown.log.matchPill != nil }
            try await Task.sleep(for: .milliseconds(400))
        }

        private func topButtons(
            _ reader: Reader,
            in shown: Shown,
            sourceLocation: SourceLocation = #_sourceLocation
        ) throws -> [String: CGRect] {
            try frames(of: reader.topButtons, in: shown, sourceLocation: sourceLocation)
        }

        private func frames(
            of labels: [String],
            in shown: Shown,
            sourceLocation: SourceLocation = #_sourceLocation
        ) throws -> [String: CGRect] {
            let elements = elements(in: shown.window)
            var frames: [String: CGRect] = [:]
            for label in labels {
                let button = elements.first { $0.label == label }
                frames[label] = try #require(button, "\(label)", sourceLocation: sourceLocation).frame
            }
            return frames
        }

        private func expectInPlace(
            _ buttons: [String: CGRect],
            _ before: [String: CGRect],
            _ context: String,
            sourceLocation: SourceLocation = #_sourceLocation
        ) {
            for (label, old) in before {
                let new = buttons[label] ?? .null
                var moves = [new.minY - old.minY, new.maxY - old.maxY, new.maxX - old.maxX]
                // On a wide screen the editions button is as wide as the name on it.
                if label != "Editions and View Mode" { moves.append(new.minX - old.minX) }
                #expect(
                    moves.allSatisfy { abs($0) < 0.5 },
                    "\(context): \(label) went from \(old) to \(new)",
                    sourceLocation: sourceLocation
                )
            }
        }

        /// Opens the menu if it is closed, opens the search from it, and returns the search's field.
        private func openSearch(in shown: Shown) async throws -> UITextField {
            if !hasMenu(shown) {
                shown.toggleMenu()
                try await wait { hasMenu(shown) }
                try await Task.sleep(for: .milliseconds(300))
            }
            try activate("Search Book", in: shown.window)
            try await wait { searchField(in: shown) != nil }
            try await Task.sleep(for: .milliseconds(400))
            let field = try #require(searchField(in: shown))
            if !field.isFirstResponder { field.becomeFirstResponder() }
            return field
        }

        private let wayBackLabel = "Back to where you were"

        /// The panel's button, as VoiceOver finds it.
        private func wayBack(in shown: Shown) -> NSObject? {
            AccessibilityAutomation.elements(in: shown.window).first { $0.accessibilityLabel == wayBackLabel }
        }

        private func rows(in shown: Shown) -> [NSObject] {
            results(in: shown).map(AccessibilityAutomation.elements) ?? []
        }

        /// The layers of the row, one of which SwiftUI gives to each image and text. Accessibility does not tell of an
        /// image in a button.
        private func drawnParts(ofTheRowOf word: String, in shown: Shown) throws -> [String] {
            func parts(of layer: CALayer) -> [String] {
                let owner = layer.delegate as Any? ?? layer
                return [String(describing: Swift.type(of: owner))] + (layer.sublayers ?? []).flatMap(parts)
            }
            let row = try #require(results(in: shown)?.visibleCells.first { cell in
                AccessibilityAutomation.elements(in: cell).contains { $0.accessibilityLabel?.contains(word) == true }
            })
            return parts(of: row.layer)
        }

        /// Turns a few pages, searches for `word` and returns the place that the book stands at beside the panel.
        private func search(for word: String, fromTheMiddleOf reader: Reader, in shown: Shown) async throws -> Place {
            _ = try await goToTheMiddle(reader, in: shown)
            type(word, into: try await openSearch(in: shown))
            try await wait { result(of: word, in: shown) != nil && cover(in: shown) == nil }
            let place = try await place(in: shown)
            try #require(place.page > 0 && place.text > 0, "\(place)")
            try #require(try await !isOnPage(word, in: shown))
            return place
        }

        private func makeChoice(
            of word: String, by choice: Choice, in shown: Shown, sourceLocation: SourceLocation = #_sourceLocation
        ) throws {
            switch choice {
            case .tap:
                #expect(result(of: word, in: shown)?.accessibilityActivate() == true, sourceLocation: sourceLocation)
            case .returnKey:
                let field = try #require(searchField(in: shown), sourceLocation: sourceLocation)
                report(.primaryActionTriggered, of: field)
            case .shortcut:
                try press("g", in: shown)
            }
        }

        private func waitForPage(
            of word: String, in shown: Shown, sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            for _ in 0..<200 where try await !isOnPage(word, in: shown) {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(try await isOnPage(word, in: shown), sourceLocation: sourceLocation)
        }

        /// Chooses the result and waits for its page and for the way back.
        private func choose(
            _ word: String, by choice: Choice = .tap, in shown: Shown, sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            try await wait(sourceLocation: sourceLocation) { result(of: word, in: shown) != nil }
            try makeChoice(of: word, by: choice, in: shown, sourceLocation: sourceLocation)
            try await waitForPage(of: word, in: shown, sourceLocation: sourceLocation)
            try await wait(sourceLocation: sourceLocation) { wayBack(in: shown) != nil }
        }

        private func expectReturn(
            to place: Place, in shown: Shown, sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            for _ in 0..<200 where try await self.place(in: shown) != place {
                try await Task.sleep(for: .milliseconds(25))
            }
            try await Task.sleep(for: .milliseconds(400))
            #expect(try await self.place(in: shown) == place, sourceLocation: sourceLocation)
        }

        /// A book of many pages on an iPad, with the menu open.
        ///
        /// - Parameter otherWord: Stands far before `lastWord` in a /book document, and at the end of an EPUB's other
        ///   chapter.
        private func openWithMenu(
            _ reader: Reader,
            isComparing: Bool = false,
            isVertical: Bool = false,
            layoutMode: BookLayoutMode = .paged,
            lastWord: String? = nil,
            ofChapter chapter: Int = 1,
            otherWord: String? = nil,
            sentencesPerLine: Int = 1,
            editions: [TestEdition]? = nil
        ) async throws -> Shown {
            let blockCount = 60
            var (chapters, endings): ([Int: String], [Int: String]) = ([:], [:])
            (chapters[blockCount - 1], endings[chapter]) = (lastWord, lastWord)
            if let otherWord { (chapters[blockCount / 2], endings[3 - chapter]) = (otherWord, otherWord) }
            let one = TestEdition(
                key: isVertical ? "ja" : "en", label: "Edition", chapters: chapters, blockCount: blockCount
            )
            let shown = try await open(
                reader,
                isComparing: isComparing,
                isAligned: isComparing,
                editions: editions ?? [one],
                archive: reader == .epub
                    ? try ReaderTurnReportTests.archive(
                        language: isVertical ? "ja" : nil,
                        lineCount: 400,
                        endings: endings,
                        sentencesPerLine: sentencesPerLine
                    )
                    : nil,
                size: Screen.pad.size,
                isVertical: isVertical,
                layoutMode: layoutMode
            )
            shown.toggleMenu()
            try await wait { hasMenu(shown) }
            try await Task.sleep(for: .milliseconds(300))
            return shown
        }

        private func cover(in shown: Shown) -> BookPanelCover? {
            shown.page.subviews.lazy.compactMap { $0 as? BookPanelCover }.first
        }

        /// Waits for the panel's movement to lay a cover and for the last one to go, and returns each that stood there.
        ///
        /// - Parameters:
        ///   - limit: How long after the first cover has come the last one may go.
        ///   - delay: How long after the first cover has come `act` runs.
        private func followTheCover(
            in shown: Shown,
            within limit: TimeInterval = 3,
            at delay: TimeInterval = 0,
            act: () throws -> Void = {},
            sample: (BookPanelCover) -> Void = { _ in },
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> [BookPanelCover] {
            for _ in 0..<200 where cover(in: shown) == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
            let came = ProcessInfo.processInfo.systemUptime
            var covers: [BookPanelCover] = []
            var hasActed = false
            while let cover = cover(in: shown), ProcessInfo.processInfo.systemUptime - came < limit {
                if !covers.contains(cover) { covers.append(cover) }
                sample(cover)
                if !hasActed, ProcessInfo.processInfo.systemUptime - came >= delay {
                    hasActed = true
                    try act()
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(!covers.isEmpty, "No cover came", sourceLocation: sourceLocation)
            #expect(cover(in: shown) == nil, "The cover stays", sourceLocation: sourceLocation)
            return covers
        }

        /// Where the window shows `view` at this moment of an animation.
        private func drawnFrame(of view: UIView, in shown: Shown) -> CGRect? {
            guard let layer = view.layer.presentation(), let window = shown.window.layer.presentation()
            else { return nil }
            return layer.convert(layer.bounds, to: window)
        }

        private func controller(in shown: Shown) throws -> any PanelReader {
            if let controller = child(TaiyakuBookReaderViewController.self, of: shown.hosting) { return controller }
            return try #require(child(BookReaderViewController.self, of: shown.hosting))
        }

        private func fadeTurns(of controller: any PanelReader) {
            var preferences = controller.preferences
            preferences.pageTransition = .fade
            controller.applyPreferences(preferences)
        }

        /// The recognizers of the page that ask its controller which touches to take. The /book reader leaves swipes to
        /// the scroll view.
        private func recognizers(of reader: Reader, in shown: Shown) throws -> [UIGestureRecognizer] {
            let controller = try controller(in: shown)
            let recognizers = (shown.page.gestureRecognizers ?? []).filter { $0.delegate === controller }
            try #require(recognizers.count == (reader == .epub ? 2 : 1))
            return recognizers
        }

        /// Holds the EPUB reader's page under a finger, this far from where it stood, or lets go of it there.
        private func swipe(by distance: CGFloat, in shown: Shown, letsGo: Bool) throws {
            let controller = try #require(child(BookReaderViewController.self, of: shown.hosting))
            let swipe = StagedSwipe()
            var steps = [(UIGestureRecognizer.State.began, 0), (.changed, distance)]
            if letsGo { steps.append((.ended, distance)) }
            for (state, distance) in steps {
                swipe.stagedState = state
                swipe.distance = distance
                controller.perform(NSSelectorFromString("handlePagedSwipePan:"), with: swipe)
            }
        }

        /// Whether the /book reader's page runs on after the finger. It does until a test says that it has stopped.
        @MainActor
        private final class RunsOn {
            var value = false
        }

        /// Takes the page this far from its place, held under a finger or let go of there.
        private func moveThePage(
            _ reader: Reader,
            by distance: CGFloat,
            in shown: Shown,
            letsGo: Bool
        ) throws -> RunsOn {
            let runsOn = RunsOn()
            switch reader {
            case .epub:
                try swipe(by: distance, in: shown, letsGo: letsGo)
            case .book:
                let scrollView = shown.web.scrollView
                let isDecelerating: @convention(block) (UIView) -> Bool = { _ in runsOn.value }
                try answer(#selector(getter: UIScrollView.isDecelerating), of: scrollView, with: isDecelerating)
                let delegate = scrollView.delegate
                scrollView.delegate = nil
                scrollView.contentOffset.x -= distance
                scrollView.delegate = delegate
                runsOn.value = letsGo
            }
            return runsOn
        }

        /// The page that the web page stands at, and the first text on it.
        private struct Place: Equatable {
            let page: Int
            let text: Int
        }

        private func place(in shown: Shown) async throws -> Place {
            // Another chapter can come in a web view of its own, where it was loaded ahead.
            let web = all(WKWebView.self, in: shown.page).last { $0.isUserInteractionEnabled } ?? shown.web
            let answer = try await web.evaluateJavaScript("""
                (function() {
                    var texts = Array.from(document.querySelectorAll('p, h1, h2'));
                    var first = texts.findIndex(function(text) {
                        return Array.from(text.getClientRects()).some(function(rect) {
                            return rect.right > 1 && rect.left < innerWidth - 1;
                        });
                    });
                    return [Math.round(Math.abs(scrollX) / innerWidth), first];
                })()
                """) as? [Int]
            let numbers = try #require(answer)
            return Place(page: numbers[0], text: numbers[1])
        }

        /// Turns a few pages and returns where that has led to.
        private func goToTheMiddle(_ reader: Reader, in shown: Shown) async throws -> Place {
            for page in 1...4 {
                try controller(in: shown).turnPage()
                for _ in 0..<200 where try await place(in: shown).page != page {
                    try await Task.sleep(for: .milliseconds(25))
                }
                try await Task.sleep(for: .milliseconds(400))
            }
            let place = try await place(in: shown)
            try #require(place.page == 4 && place.text > 0, "\(place)")
            return place
        }

        /// Drags a scrolling book to the middle of its text. A step would not do: UIKit animates no scroll
        /// view in a test's window.
        private func scrollToTheMiddle(in shown: Shown) async throws {
            let controller = try controller(in: shown)
            let scrollView = shown.web.scrollView
            var isDragged = true
            let isDragging: @convention(block) (UIView) -> Bool = { _ in isDragged }
            try answer(#selector(getter: UIScrollView.isDragging), of: scrollView, with: isDragging)
            controller.scrollViewWillBeginDragging?(scrollView)
            // The start of a block, which the reader finds again to the point.
            let answer = try await shown.web.evaluateJavaScript("""
                (function() {
                    var texts = document.querySelectorAll('p, h1, h2');
                    var rect = texts[Math.floor(texts.length / 2)].getBoundingClientRect();
                    return getComputedStyle(document.body).writingMode === 'vertical-rl'
                        ? [rect.right - innerWidth, 0] : [0, rect.top];
                })()
                """) as? [Double]
            let distance = try #require(answer)
            let start = scrollView.contentOffset
            let middle = CGPoint(x: (start.x + distance[0]).rounded(), y: (start.y + distance[1]).rounded())
            scrollView.contentOffset = middle
            isDragged = false
            controller.scrollViewDidEndDragging?(scrollView, willDecelerate: false)
            // The place is read once the book has come to rest.
            try await Task.sleep(for: .milliseconds(500))
            try #require(scrollView.contentOffset == middle && middle.x + middle.y > 2000, "\(middle)")
        }

        /// A new layout shows a scrolling book's place below a little of the text before it.
        private func expectAbout(
            _ offset: CGPoint,
            within distance: CGFloat = 60,
            in shown: Shown,
            sourceLocation: SourceLocation = #_sourceLocation
        ) {
            let now = shown.web.scrollView.contentOffset
            #expect(abs(now.x - offset.x) < distance && abs(now.y - offset.y) < distance, "\(now), not \(offset)",
                    sourceLocation: sourceLocation)
        }

        /// Keeps a web page busy for a second. What it is asked for next waits.
        private func holdUp(_ web: WKWebView, then done: @escaping () -> Void) {
            web.evaluateJavaScript("var end = Date.now() + 1000; while (Date.now() < end) {} 1") { _, _ in done() }
        }

        /// Withholds the answers of an EPUB reader's web page to the layouts it is asked for.
        @MainActor
        private final class HeldLayouts {
            private typealias Completion = @convention(block) (Any?, NSError?) -> Void
            private typealias Evaluate =
                @convention(c) (NSObject, Selector, NSString, WKFrameInfo?, WKContentWorld, Completion?) -> Void
            private var answers: [() -> Void] = []
            private var isHolding = true
            /// How many layouts the web page has made.
            private(set) var count = 0

            init(of web: WKWebView) throws {
                let selector = NSSelectorFromString("evaluateJavaScript:inFrame:inContentWorld:completionHandler:")
                let method = try #require(class_getInstanceMethod(object_getClass(web), selector))
                let original = unsafeBitCast(method_getImplementation(method), to: Evaluate.self)
                let evaluate: @convention(block) (
                    NSObject, NSString, WKFrameInfo?, WKContentWorld, Completion?
                ) -> Void = { [weak self] web, script, frame, world, completion in
                    guard script.contains(".applyStyle("), let completion else {
                        original(web, selector, script, frame, world, completion)
                        return
                    }
                    original(web, selector, script, frame, world) { result, error in
                        self?.count += 1
                        if self?.isHolding == true {
                            self?.answers.append { completion(result, error) }
                        } else {
                            completion(result, error)
                        }
                    }
                }
                try answer(selector, of: web, with: evaluate)
            }

            func letThrough() {
                isHolding = false
                answers.forEach { $0() }
                answers = []
            }
        }

        /// Withholds the first paint that a web view is asked for from now on.
        @MainActor
        private final class WithheldPaint {
            private typealias Completion = @convention(block) (UIImage?, NSError?) -> Void
            private typealias Snapshot = @convention(c) (NSObject, Selector, WKSnapshotConfiguration?, Completion) -> Void
            private(set) var isAskedFor = false

            init(of web: WKWebView) throws {
                let selector = NSSelectorFromString("takeSnapshotWithConfiguration:completionHandler:")
                let method = try #require(class_getInstanceMethod(object_getClass(web), selector))
                let original = unsafeBitCast(method_getImplementation(method), to: Snapshot.self)
                let snapshot: @convention(block) (NSObject, WKSnapshotConfiguration?, Completion) -> Void = {
                    [weak self] web, configuration, completion in
                    if let self, !self.isAskedFor {
                        self.isAskedFor = true
                    } else {
                        original(web, selector, configuration, completion)
                    }
                }
                try answer(selector, of: web, with: snapshot)
            }
        }

        @MainActor
        private final class NotedSnapshots {
            var snapshots: [BookReaderSnapshot] = []
        }

        private func noteSnapshots(of controller: BookReaderViewController) -> NotedSnapshots {
            let noted = NotedSnapshots()
            let report = controller.onStateChange
            controller.onStateChange = {
                noted.snapshots.append($0)
                report?($0)
            }
            return noted
        }

        private func enlargeTheText(of controller: BookReaderViewController) {
            var preferences = controller.preferences
            preferences.fontSize += 6
            controller.applyPreferences(preferences)
        }

        /// Makes the window shorter, so that a book has more pages.
        private func shorten(_ shown: Shown) {
            shown.window.frame.size.height = 700
            shown.window.layoutIfNeeded()
        }

        /// How far through its chapter the EPUB reader's web view has scrolled.
        private func share(in shown: Shown) -> Double {
            let scrollView = shown.web.scrollView
            let length = CGSize(
                width: scrollView.contentSize.width - scrollView.bounds.width,
                height: scrollView.contentSize.height - scrollView.bounds.height
            )
            let offset = scrollView.contentOffset
            return length.width > length.height ? offset.x / length.width : offset.y / length.height
        }

        /// Runs `note` whenever what the screen shows of the page is pictured, and returns the picture that is handed out.
        private func pictureThePage(in shown: Shown, noting note: @escaping () -> Void) throws -> UIView {
            let picture = UIView()
            let snapshot: @convention(block) (UIView, Bool) -> UIView? = { _, _ in
                note()
                return picture
            }
            try answer(#selector(UIView.snapshotView(afterScreenUpdates:)), of: shown.page, with: snapshot)
            return picture
        }

        /// Notes which parts of a web view's text are pictured, and hands out `picture` for each.
        @MainActor
        private final class PicturedText {
            private(set) var pictured: [CGRect] = []
            let picture = UIView()

            init(of web: WKWebView) throws {
                let text = try #require(web.scrollView.subviews.first)
                let snapshot: @convention(block) (UIView, CGRect, Bool, UIEdgeInsets) -> UIView? = {
                    [weak self] _, part, _, _ in
                    self?.pictured.append(part)
                    return self?.picture
                }
                try answer(
                    #selector(UIView.resizableSnapshotView(from:afterScreenUpdates:withCapInsets:)),
                    of: text,
                    with: snapshot
                )
            }
        }

        /// Refuses every document, and passes the failure on to the reader.
        @MainActor
        private final class RefusedDocument: NSObject, WKNavigationDelegate {
            private let reader: any WKNavigationDelegate
            private let failure: (any Error)?
            private(set) var hasFailed = false

            /// - Parameter failure: What the reader is told instead of WebKit's error.
            init(reader: any WKNavigationDelegate, failure: (any Error)? = nil) {
                self.reader = reader
                self.failure = failure
            }

            func webView(
                _ webView: WKWebView,
                decidePolicyFor navigationResponse: WKNavigationResponse,
                decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
            ) {
                decisionHandler(.cancel)
            }

            func webView(
                _ webView: WKWebView,
                didFailProvisionalNavigation navigation: WKNavigation!,
                withError error: any Error
            ) {
                reader.webView?(webView, didFailProvisionalNavigation: navigation, withError: failure ?? error)
                hasFailed = true
            }
        }

        /// The list of results in the docked panel.
        private func results(in shown: Shown) -> UICollectionView? {
            all(UICollectionView.self, in: shown.hosting.view).first
        }

        private func result(of word: String, in shown: Shown) -> NSObject? {
            results(in: shown).flatMap { list in
                AccessibilityAutomation.elements(in: list).first {
                    $0.accessibilityTraits.contains(.button) && $0.accessibilityLabel?.contains(word) == true
                }
            }
        }

        /// The first place of `word` in the first chapter of an EPUB.
        private func firstResult(for word: String) -> EPUBSearchLocator {
            EPUBSearchLocator(
                spineIndex: 0, occurrenceInChapter: 0, chapterTitle: "", utf16Start: 0,
                utf16Length: word.utf16.count, chapterUTF16Length: 1
            )
        }

        private func isOnPage(_ word: String, in shown: Shown) async throws -> Bool {
            let answer = try await shown.web.evaluateJavaScript("""
                Array.from(document.querySelectorAll('p, h1, h2')).some(function(text) {
                    var rect = text.getBoundingClientRect();
                    return text.textContent.includes('\(word)') && rect.right > 1 && rect.left < innerWidth - 1;
                })
                """)
            return try #require(answer as? Bool)
        }

        /// SwiftUI hears of the text from the field's editing action. A test has no application to send it.
        private func type(_ text: String, into field: UITextField) {
            field.insertText(text)
            reportEditing(field)
        }

        private func reportEditing(_ field: UITextField) { report(.editingChanged, of: field) }

        private func report(_ event: UIControl.Event, of control: UIControl) {
            for target in control.allTargets {
                for action in control.actions(forTarget: target, forControlEvent: event) ?? [] {
                    _ = (target.base as? NSObject)?.perform(NSSelectorFromString(action), with: control)
                }
            }
        }

        private func activate(_ label: String, in view: UIView) throws {
            let button = AccessibilityAutomation.elements(in: view).first { $0.accessibilityLabel == label }
            #expect(try #require(button, "\(label)").accessibilityActivate(), "\(label)")
        }

        private func hasMenu(_ shown: Shown) -> Bool {
            !all(UISlider.self, in: shown.hosting.view).isEmpty
        }

        /// The docked panel's field. The sheet's cannot be reached in a test's window.
        private func searchField(in shown: Shown) -> UITextField? {
            all(UITextField.self, in: shown.hosting.view).first
        }

        /// The panel offers to clear its field only once the reader has the text.
        private func waitForQuery(
            in shown: Shown,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            try await wait(sourceLocation: sourceLocation) {
                elements(in: shown.window).contains { $0.label == "Clear Search" }
            }
        }

        private func pressFind(in shown: Shown) throws { try press("f", in: shown) }

        /// A letter with ⌘. Its button is hidden from accessibility, and SwiftUI hands the shortcut to UIKit as a key
        /// command.
        private func press(_ letter: String, in shown: Shown) throws {
            let responders: [UIResponder] = [shown.hosting, shown.hosting.view, shown.window]
            for responder in responders {
                let commands = responder.keyCommands ?? []
                if let command = commands.first(where: { $0.input == letter && $0.modifierFlags == .command }),
                   let action = command.action {
                    // Sent by hand: a test has no application to do it.
                    let chain = sequence(first: responder, next: \.next)
                    let target = responder.target(forAction: action, withSender: command) as? NSObject
                        ?? chain.first { $0.responds(to: action) }
                    _ = try #require(target, "\(action)").perform(action, with: command)
                    return
                }
            }
            Issue.record("No ⌘\(letter) among the key commands")
            throw CancellationError()
        }

        /// What VoiceOver can reach in `object`.
        private func elements(in object: NSObject) -> [(label: String, frame: CGRect)] {
            AccessibilityAutomation.elements(in: object).map {
                ($0.accessibilityLabel ?? "", $0.accessibilityFrame)
            }
        }

        private func open(
            _ reader: Reader,
            showsReadingLine: Bool = true,
            isComparing: Bool = false,
            isAligned: Bool = false,
            editions testEditions: [TestEdition]? = nil,
            archive: EPUBArchive? = nil,
            size: CGSize = CGSize(width: 1024, height: 768),
            isCompact: Bool? = nil,
            isVertical: Bool = false,
            layoutMode: BookLayoutMode = .paged
        ) async throws -> Shown {
            var preferences = BookReaderPreferences.default
            preferences.layoutMode = layoutMode
            // Only a Japanese edition follows it.
            if isVertical { preferences.writingDirection = .vertical }
            preferences.showsReadingLine = showsReadingLine
            preferences.editionViewMode = isComparing ? .compare : .oneEdition
            let log = Log()
            var isReady = false
            let onReady: @MainActor () -> Void = { isReady = true }
            let onChrome: @MainActor (Bool) -> Void = { log.hidesStatusBar = !$0 }
            let onProgress: @MainActor (ReadingProgress, TimeInterval?) -> Void = { _, began in
                log.reports += 1
                log.began = began
            }
            let testEditions = testEditions ?? (isComparing
                ? [
                    TestEdition(key: "en", label: "English, Second Printing"),
                    TestEdition(key: "ja", label: "Japanese, First Printing"),
                ]
                : [TestEdition(key: "en", label: "English")])
            let firstKey = testEditions[0].key
            let editions = testEditions.map { edition in
                Edition(
                    id: "v1:\(edition.key)", key: edition.key, label: edition.label, pageCount: 14,
                    isDefault: edition.key == firstKey, mediaKind: .epub,
                    downloadState: .completed(localPath: "/tmp/\(edition.key).epub", byteSize: 10), volumeID: "v1"
                )
            }
            let volume = Volume(
                id: "v1", sourceID: "s1", seriesID: "ser1", title: "Book", mediaKind: .epub, editions: editions
            )
            let view: AnyView
            var shelf: Shelf?
            switch reader {
            case .book:
                let text = String(repeating: "Readable prose sentence for the menu. ", count: 16)
                let bookEditions = testEditions.map { edition in
                    let blocks = (0..<edition.blockCount).map { index in
                        let chapter = edition.chapters[index]
                        let text = chapter ?? text
                        return TaiyakuBookBlock(
                            text: text, heading: chapter != nil, sentences: [[0, text.utf16.count]]
                        )
                    }
                    return (edition.key, TaiyakuBookEdition(
                        label: edition.label, language: edition.key, blocks: blocks, documentStarts: [0]
                    ))
                }
                view = AnyView(TaiyakuBookReaderView(
                    volume: volume,
                    book: TaiyakuBookDocument(
                        title: "Book",
                        hub: firstKey,
                        editions: Dictionary(uniqueKeysWithValues: bookEditions),
                        alignments: isAligned ? [oneToOne(testEditions[0], testEditions[1])] : []
                    ),
                    editions: editions,
                    activeEditionKey: firstKey,
                    initialPreferences: preferences,
                    imageLoader: { _, _, _ in nil },
                    onProgressChange: onProgress,
                    onFirstContentReady: onReady,
                    onHUDVisibilityChange: onChrome
                ))
            case .epub:
                let held = Shelf(try archive ?? ReaderTurnReportTests.archive(), editionKey: firstKey)
                shelf = held
                view = AnyView(Shelved(shelf: held) { archive, editionKey in
                    BookReaderView(
                        volume: volume,
                        archive: archive,
                        editions: editions,
                        activeEditionKey: editionKey,
                        initialPreferences: preferences,
                        onProgressChange: onProgress,
                        onFirstContentReady: onReady,
                        onHUDVisibilityChange: onChrome
                    )
                })
            }
            let hosting = UIHostingController(rootView: view
                .onPreferenceChange(ReadingLineMarksKey.self) { marks in
                    MainActor.assumeIsolated { log.marks.append(marks) }
                }
                .onPreferenceChange(ReadingLineMenuShareKey.self) { share in
                    MainActor.assumeIsolated { log.shares.append(share) }
                }
                .onPreferenceChange(EditionPairPillFrameKey.self) { frame in
                    MainActor.assumeIsolated { log.pill = frame }
                }
                .onPreferenceChange(ReaderTitleCapsuleFrameKey.self) { frame in
                    MainActor.assumeIsolated { log.title = frame }
                }
                .onPreferenceChange(ReadingLineTitleFrameKey.self) { frame in
                    MainActor.assumeIsolated { log.chapter = frame }
                }
                .onPreferenceChange(BookHighlightMatchPillFrameKey.self) { frame in
                    MainActor.assumeIsolated { log.matchPill = frame }
                })
            hosting.traitOverrides.horizontalSizeClass = isCompact ?? (size.width <= 600) ? .compact : .regular
            hosting.traitOverrides.verticalSizeClass = .regular
            let window = UIWindow(frame: CGRect(origin: .zero, size: size))
            window.rootViewController = hosting
            window.makeKeyAndVisible()
            try await wait { isReady }
            try await Task.sleep(for: .milliseconds(400))

            let page: UIView
            let toggle: @MainActor () -> Void
            let theme: @MainActor () -> BookTheme
            let cleanup: @MainActor () -> Void
            switch reader {
            case .book:
                let controller = try #require(child(TaiyakuBookReaderViewController.self, of: hosting))
                (page, toggle, cleanup) = (controller.view, { controller.onToggleHUD?() }, { controller.cleanup() })
                theme = { controller.preferences.theme }
            case .epub:
                let controller = try #require(child(BookReaderViewController.self, of: hosting))
                (page, toggle, cleanup) = (controller.view, { controller.onToggleHUD?() }, { controller.cleanup() })
                theme = { controller.preferences.theme }
            }
            return Shown(
                window: window,
                hosting: hosting,
                page: page,
                // A chapter loaded ahead waits in a web view that takes no touches.
                web: try #require(all(WKWebView.self, in: page).last { $0.isUserInteractionEnabled }),
                log: log,
                toggleMenu: toggle,
                shelf: shelf,
                theme: theme,
                close: {
                    cleanup()
                    window.isHidden = true
                }
            )
        }

        private func wait(
            sourceLocation: SourceLocation = #_sourceLocation,
            for condition: () -> Bool
        ) async throws {
            for _ in 0..<600 where !condition() {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(condition(), sourceLocation: sourceLocation)
        }

        private func child<C: UIViewController>(_ type: C.Type, of parent: UIViewController) -> C? {
            for child in parent.children {
                if let match = child as? C ?? self.child(type, of: child) { return match }
            }
            return nil
        }

        private func all<V: UIView>(_ type: V.Type, in view: UIView) -> [V] {
            (view as? V).map { [$0] } ?? view.subviews.flatMap { all(type, in: $0) }
        }

        /// Compares the two branches that hold the views where their ancestors part.
        private func isDrawn(_ upper: UIView, above lower: UIView) -> Bool {
            func path(_ view: UIView) -> [UIView] {
                Array(sequence(first: view, next: \.superview)).reversed()
            }
            let (a, b) = (path(upper), path(lower))
            guard let split = zip(a, b).enumerated().first(where: { $0.element.0 !== $0.element.1 })?.offset,
                  split > 0,
                  let upperIndex = a[split - 1].subviews.firstIndex(of: a[split]),
                  let lowerIndex = a[split - 1].subviews.firstIndex(of: b[split])
            else {
                return false
            }
            let (upperZ, lowerZ) = (a[split].layer.zPosition, b[split].layer.zPosition)
            return upperZ == lowerZ ? upperIndex > lowerIndex : upperZ > lowerZ
        }
    }
}
#endif
