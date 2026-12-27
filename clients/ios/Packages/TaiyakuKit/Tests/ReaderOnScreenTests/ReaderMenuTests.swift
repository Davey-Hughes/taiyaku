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
        }

        @Observable
        final class Shelf {
            var archive: EPUBArchive
            init(_ archive: EPUBArchive) { self.archive = archive }
        }

        /// Gives one reader whatever the shelf holds, as the app gives it another edition's archive.
        private struct Shelved: View {
            let shelf: Shelf
            let reader: (EPUBArchive) -> BookReaderView
            var body: some View { reader(shelf.archive) }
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
            // for a page that followed it to move.
            for top in [48.0, 0.0] {
                shown.toggleMenu()
                shown.hosting.additionalSafeAreaInsets.top = top
                try await wait { abs(shown.page.safeAreaInsets.top - top) < 0.5 }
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

        // MARK: - Helpers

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

        /// SwiftUI hears of the text from the field's editing action. A test has no application to send it.
        private func type(_ text: String, into field: UITextField) {
            field.insertText(text)
            reportEditing(field)
        }

        private func reportEditing(_ field: UITextField) {
            for target in field.allTargets {
                for action in field.actions(forTarget: target, forControlEvent: .editingChanged) ?? [] {
                    _ = (target.base as? NSObject)?.perform(NSSelectorFromString(action), with: field)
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

        /// ⌘F. Its button is hidden from accessibility, and SwiftUI hands the shortcut to UIKit as a key command.
        private func pressFind(in shown: Shown) throws {
            let responders: [UIResponder] = [shown.hosting, shown.hosting.view, shown.window]
            for responder in responders {
                let commands = responder.keyCommands ?? []
                if let find = commands.first(where: { $0.input == "f" && $0.modifierFlags == .command }),
                   let action = find.action {
                    // Sent by hand: a test has no application to do it.
                    let chain = sequence(first: responder, next: \.next)
                    let target = responder.target(forAction: action, withSender: find) as? NSObject
                        ?? chain.first { $0.responds(to: action) }
                    _ = try #require(target, "\(action)").perform(action, with: find)
                    return
                }
            }
            Issue.record("No ⌘F among the key commands")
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
            isCompact: Bool? = nil
        ) async throws -> Shown {
            var preferences = BookReaderPreferences.default
            preferences.showsReadingLine = showsReadingLine
            preferences.editionViewMode = isComparing ? .compare : .oneEdition
            let log = Log()
            var isReady = false
            let onReady: @MainActor () -> Void = { isReady = true }
            let onChrome: @MainActor (Bool) -> Void = { log.hidesStatusBar = !$0 }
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
                    onFirstContentReady: onReady,
                    onHUDVisibilityChange: onChrome
                ))
            case .epub:
                let held = Shelf(try archive ?? ReaderTurnReportTests.archive())
                shelf = held
                view = AnyView(Shelved(shelf: held) { archive in
                    BookReaderView(
                        volume: volume,
                        archive: archive,
                        editions: editions,
                        activeEditionKey: firstKey,
                        initialPreferences: preferences,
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
