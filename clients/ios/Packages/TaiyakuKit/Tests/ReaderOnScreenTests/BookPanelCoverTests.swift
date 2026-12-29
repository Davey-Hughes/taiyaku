#if canImport(UIKit)
import Testing
import UIKit
@testable import ReaderEngine

extension ReaderOnScreenTests {
    @Suite
    @MainActor
    struct BookPanelCoverTests {
        private struct Shown {
            let window: UIWindow
            let page: UIView

            @MainActor
            func lay(panelOn side: BookPanelCover.Side = .trailing) throws -> BookPanelCover {
                try #require(BookPanelCover.lay(over: page, panelOn: side, background: .white))
            }
        }

        @Test("A slide is waited for until the page has come to its width, however late it starts",
              arguments: [10, 500])
        func aLateSlideIsWaitedFor(millisecondsBeforeIt: Int) async {
            let page = UIView(frame: CGRect(x: 0, y: 0, width: 1000, height: 100))
            Task {
                try? await Task.sleep(for: .milliseconds(millisecondsBeforeIt))
                // The steps take twice as long as the slide should. After 10 ms they are under way when the page is
                // first looked at, and after 500 ms they have not begun by then.
                for _ in 0..<60 {
                    page.bounds.size.width -= 5
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
            await BookDockedPanel.slideIsOver { abs(page.bounds.width - 700) }
            #expect(page.bounds.width == 700)
        }

        /// What is left of the movement before takes the page the other way, from the end itself or from short of it,
        /// and the page can stand there before the slide begins. The first distance is the one at the call.
        @Test("A page that first moves away from its width is waited for", arguments: [
            [0, 0, 40, 100, 100, 100, 100, 50, 0],
            [100, 130, 200, 200, 200, 200, 150, 60, 0],
        ])
        func aPageThatFirstMovesAwayIsWaitedFor(distances: [CGFloat]) async {
            var left = distances
            await BookDockedPanel.slideIsOver { left.count > 1 ? left.removeFirst() : left[0] }
            #expect(left == [0])
        }

        @Test("A page that is at its width from the start is looked at three times")
        func aPageAtItsWidthIsLookedAtAgain() async {
            var calls = 0
            await BookDockedPanel.slideIsOver {
                calls += 1
                return 0
            }
            // The first is the one at the call.
            #expect(calls == 4)
        }

        @Test("A slide that halts for a moment is not over")
        func aHaltIsNotTheEnd() async {
            // Two looks at the page find it where it was. The first distance is the one at the call.
            var left: [CGFloat] = [300, 150, 150, 150, 0]
            await BookDockedPanel.slideIsOver { left.isEmpty ? 0 : left.removeFirst() }
            #expect(left.isEmpty)
        }

        @Test("A slide that never starts is given up after about a second", .timeLimit(.minutes(1)))
        func aSlideThatNeverStartsIsGivenUp() async {
            let page = UIView(frame: CGRect(x: 0, y: 0, width: 1000, height: 100))
            let began = ProcessInfo.processInfo.systemUptime
            await BookDockedPanel.slideIsOver { abs(page.bounds.width - 700) }
            let took = ProcessInfo.processInfo.systemUptime - began
            #expect(page.bounds.width == 1000)
            #expect(took > 0.9)
            // Sooner than the cap, which is there for a page that never becomes ready.
            #expect(took < 2.5)
        }

        @Test("A page that stops short of its width is not waited for", .timeLimit(.minutes(1)))
        func aPageThatStopsShortIsNotWaitedFor() async {
            let page = UIView(frame: CGRect(x: 0, y: 0, width: 1000, height: 100))
            Task {
                try? await Task.sleep(for: .milliseconds(100))
                page.bounds.size.width = 800
            }
            await BookDockedPanel.slideIsOver { abs(page.bounds.width - 700) }
            #expect(page.bounds.width == 800)
        }

        @Test("The picture goes once the slide is over and the page is ready, in either order",
              arguments: [true, false])
        func itGoesOnceBothAreDone(slideFirst: Bool) async throws {
            let shown = try await show()
            defer { shown.window.isHidden = true }
            let cover = try shown.lay()

            if slideFirst { cover.slideEnded() } else { cover.pageIsReady() }
            #expect(cover.superview === shown.page)
            #expect(!cover.isFading)
            if slideFirst { cover.pageIsReady() } else { cover.slideEnded() }

            #expect(cover.isFading)
            try await gone(cover)
        }

        @Test("A new layout holds the picture until that one is ready")
        func aNewLayoutHoldsIt() async throws {
            let shown = try await show()
            defer { shown.window.isHidden = true }
            let cover = try shown.lay()

            cover.pageIsReady()
            cover.pageWillChange()
            cover.slideEnded()

            #expect(cover.superview === shown.page)
            #expect(!cover.isFading)
        }

        @Test("A new slide holds the picture until that one is over")
        func aNewSlideHoldsIt() async throws {
            let shown = try await show()
            defer { shown.window.isHidden = true }
            let cover = try shown.lay()

            cover.slideEnded()
            cover.slideBegan()
            cover.pageIsReady()

            #expect(cover.superview === shown.page)
            #expect(!cover.isFading)
        }

        @Test("After a new slide the cap counts from that one's end")
        func theCapCountsFromTheNewSlide() async throws {
            let shown = try await show()
            defer { shown.window.isHidden = true }
            let cover = try shown.lay()
            cover.cap = 0.2

            cover.slideEnded()
            cover.slideBegan()
            try await Task.sleep(for: .milliseconds(500))
            #expect(cover.superview === shown.page)
            cover.slideEnded()

            #expect(cover.superview === shown.page)
            #expect(!cover.isFading)
            try await gone(cover)
        }

        @Test("Removed, the picture goes at once and holds nothing any more")
        func removedItIsGone() async throws {
            let shown = try await show()
            defer { shown.window.isHidden = true }
            let cover = try shown.lay()
            cover.slideEnded()

            cover.remove()

            #expect(cover.superview == nil)
            #expect(cover.isFading)
        }

        @Test("The picture is opaque in the page's colour, clips, and VoiceOver passes it over")
        func itLooksLikeThePage() async throws {
            let shown = try await show()
            defer { shown.window.isHidden = true }
            let colour = UIColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)

            let cover = try #require(BookPanelCover.lay(over: shown.page, panelOn: .trailing, background: colour))

            #expect(cover.backgroundColor == colour)
            #expect(cover.isOpaque)
            #expect(cover.clipsToBounds)
            #expect(cover.accessibilityElementsHidden)
        }

        @Test("The picture keeps its width against the edge away from the panel",
              arguments: [BookPanelCover.Side.leading, .trailing])
        func thePictureStaysAtTheFarEdge(side: BookPanelCover.Side) async throws {
            let shown = try await show()
            defer { shown.window.isHidden = true }
            let width = shown.page.bounds.width
            let cover = try shown.lay(panelOn: side)
            let picture = try #require(cover.subviews.first)

            for changed in [width + 340, width - 340] {
                shown.page.frame.size.width = changed
                shown.page.layoutIfNeeded()

                #expect(cover.frame == shown.page.bounds)
                #expect(picture.frame.width == width)
                switch side {
                case .trailing: #expect(picture.frame.minX == 0)
                case .leading: #expect(picture.frame.maxX == cover.bounds.maxX)
                }
            }
        }

        @Test("A page that is never ready is shown at the cap")
        func itGoesAtTheCap() async throws {
            let shown = try await show()
            defer { shown.window.isHidden = true }
            let cover = try shown.lay()
            cover.cap = 0.2

            cover.slideEnded()

            try await gone(cover)
        }

        @Test("The page takes no touches under the picture, and takes them once it fades")
        func itTakesTheTouches() async throws {
            let shown = try await show()
            defer { shown.window.isHidden = true }
            let cover = try shown.lay()
            let middle = CGPoint(x: shown.page.bounds.midX, y: shown.page.bounds.midY)

            #expect(shown.page.hitTest(middle, with: nil)?.isDescendant(of: cover) == true)
            cover.slideEnded()
            cover.pageIsReady()

            try #require(cover.isFading)
            #expect(shown.page.hitTest(middle, with: nil) === shown.page)
        }

        @Test("There is no picture of a page outside a window")
        func outsideAWindowThereIsNone() {
            let page = UIView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))

            #expect(BookPanelCover.lay(over: page, panelOn: .trailing, background: .white) == nil)
            #expect(page.subviews.isEmpty)
        }

        private func show() async throws -> Shown {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
            let page = UIView(frame: window.bounds)
            page.backgroundColor = .systemTeal
            window.addSubview(page)
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            // There is no picture of a page that has not been drawn yet.
            for _ in 0..<400 where page.snapshotView(afterScreenUpdates: false) == nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(page.snapshotView(afterScreenUpdates: false) != nil)
            return Shown(window: window, page: page)
        }

        /// Waits for the picture to leave the page, for 1 s at most.
        private func gone(_ cover: BookPanelCover, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            for _ in 0..<40 where cover.superview != nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(cover.superview == nil, sourceLocation: sourceLocation)
        }
    }
}
#endif
