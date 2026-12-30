#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
import WebKit
@testable import ReaderEngine
@testable import TaiyakuAPI

extension ReaderOnScreenTests {
    @Suite
    @MainActor
    struct BookPageEdgesTests {
        private func makeBook() -> (TaiyakuBookDocument, [Edition]) {
            let blocks = (0..<14).map { index in
                let text = "English block \(index). " + String(repeating: "Readable prose sentence for paging checks. ", count: 16)
                return TaiyakuBookBlock(text: text, heading: index == 0, sentences: [[0, text.utf16.count]])
            }
            let book = TaiyakuBookDocument(
                title: "Page Edges Sample",
                hub: "en",
                editions: [
                    "en": TaiyakuBookEdition(label: "English", language: "en", blocks: blocks, documentStarts: [0]),
                ],
                alignments: []
            )
            let edition = Edition(
                id: "v1:en",
                key: "en",
                label: "English",
                pageCount: blocks.count,
                isDefault: true,
                mediaKind: .epub,
                downloadState: .completed(localPath: "/tmp/en.epub", byteSize: 10),
                volumeID: "v1"
            )
            return (book, [edition])
        }

        private func makeController(
            preferences: BookReaderPreferences,
            blockIndex: Int
        ) -> TaiyakuBookReaderViewController {
            let (book, editions) = makeBook()
            return TaiyakuBookReaderViewController(
                volumeID: "v1",
                book: book,
                editions: editions,
                activeEditionKey: "en",
                companionEditionKey: nil,
                isOffline: false,
                initialLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0, blockIndex: blockIndex, charOffsetInBlock: 0),
                preferences: preferences,
                imageLoader: { _, _, _ in nil }
            )
        }

        private func show(_ controller: UIViewController) -> UIWindow {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.view.layoutIfNeeded()
            return window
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

        @Test("Hiding the reading line gives its space to the text and keeps the place")
        func hidingTheReadingLineKeepsThePlace() async throws {
            var prefs = BookReaderPreferences(
                layoutMode: .paged,
                writingDirection: .horizontal,
                editionViewMode: .oneEdition
            )
            let controller = makeController(preferences: prefs, blockIndex: 5)
            var firstReadyCount = 0
            controller.onFirstContentReady = { firstReadyCount += 1 }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { firstReadyCount == 1 && controller.isDocumentReadyForTesting }
            try await Task.sleep(for: .milliseconds(200))
            _ = await controller.evaluateBridgeJSForTesting("""
                window.__styleCalls = 0;
                var origApply = window.__taiyakuBookBridge.applyStyle;
                window.__taiyakuBookBridge.applyStyle = function() {
                    window.__styleCalls += 1;
                    return origApply.apply(this, arguments);
                };
            """)
            let block = controller.currentSnapshot.blockIndex
            #expect(block == 5)
            let shownPadding = try #require(await bottomPadding(of: controller))

            prefs.showsReadingLine = false
            controller.applyPreferences(prefs)
            try await Task.sleep(for: .milliseconds(300))

            // Checked before any layout pass is asked for, which would restyle the page by itself.
            let hiddenPadding = try #require(await bottomPadding(of: controller))
            #expect(hiddenPadding < shownPadding, "shown=\(shownPadding) hidden=\(hiddenPadding)")

            // A layout pass after the style pass must find nothing left to change.
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
            #expect(controller.currentSnapshot.blockIndex == block)
            #expect(await styleCalls(of: controller) == 1)

            controller.applyPreferences(prefs)
            try await Task.sleep(for: .milliseconds(200))
            #expect(await styleCalls(of: controller) == 1)
        }

        @Test("A larger text size moves the text further above the reading line")
        func readingLineClearanceFollowsTextSize() async throws {
            let controller = makeController(
                preferences: BookReaderPreferences(writingDirection: .horizontal),
                blockIndex: 0
            )
            var firstReadyCount = 0
            controller.onFirstContentReady = { firstReadyCount += 1 }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { firstReadyCount == 1 && controller.isDocumentReadyForTesting }
            let before = try #require(await bottomPadding(of: controller))

            controller.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            var after = before
            for _ in 0..<100 where after <= before {
                try await Task.sleep(for: .milliseconds(25))
                after = try #require(await bottomPadding(of: controller))
            }
            #expect(after > before, "before=\(before) after=\(after)")
        }

        @Test("A reader laid out before it is in a window takes the cutout it then finds")
        func firstMetricsWaitForTheWindow() async throws {
            let controller = makeController(
                preferences: BookReaderPreferences(writingDirection: .horizontal),
                blockIndex: 0
            )
            var firstReadyCount = 0
            controller.onFirstContentReady = { firstReadyCount += 1 }
            // A full-screen window, so that the top is not also recomputed for leaving a window.
            let screen = UIWindow(frame: .zero).screen.bounds
            controller.additionalSafeAreaInsets.top = 60
            controller.view.frame = screen
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()

            let window = UIWindow(frame: screen)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { firstReadyCount == 1 && controller.isDocumentReadyForTesting }
            try await Task.sleep(for: .milliseconds(300))

            let value = await controller.evaluateBridgeJSForTesting(
                "parseFloat(window.getComputedStyle(document.body).paddingTop)"
            )
            let top = try #require((value as? NSNumber)?.doubleValue)
            #expect(top >= 64, "top=\(top)")
        }

        @Test("A reader laid out before it is in a window loads when nothing about it changes on entry")
        func entryWithoutAChangeStillLoads() async throws {
            let controller = makeController(
                preferences: BookReaderPreferences(writingDirection: .horizontal),
                blockIndex: 0
            )
            var firstReadyCount = 0
            controller.onFirstContentReady = { firstReadyCount += 1 }
            let frame = CGRect(x: 100, y: 100, width: 600, height: 500)
            // A safe area that comes with the window would be a change, so the view takes back what the window gives.
            let given = ReaderOnScreenTests.safeArea(ofWindowWith: frame)
            controller.additionalSafeAreaInsets = UIEdgeInsets(
                top: -given.top, left: -given.left, bottom: -given.bottom, right: -given.right
            )
            controller.view.frame = CGRect(origin: .zero, size: frame.size)
            controller.view.layoutIfNeeded()

            let window = UIWindow(frame: frame)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { firstReadyCount == 1 }
            #expect(controller.view.bounds.size == frame.size)
            #expect(controller.view.safeAreaInsets == .zero)
        }

        @Test("A size given to the page outside a window reaches it when it enters one at that size")
        func aSizeChangedOutsideAWindowReachesThePage() async throws {
            let controller = makeController(
                preferences: BookReaderPreferences(layoutMode: .paged, writingDirection: .horizontal),
                blockIndex: 5
            )
            // Clear of the screen's edges, where an iPad's window gives the view no safe area.
            let window = UIWindow(frame: CGRect(x: 100, y: 100, width: 600, height: 500))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { controller.isDocumentReadyForTesting }
            // The scroll view can report an older offset for a moment after the page has scrolled.
            try await Task.sleep(for: .milliseconds(500))
            #expect(await bodyWidth(of: controller) == 600)
            // What the page begins with is what a style pass keeps. It can be the end of the block before the place.
            let onScreen = "Array.from(document.querySelectorAll('[data-block]')).filter(function (block) {"
                + " return Array.from(block.getClientRects()).some(function (rect) {"
                + " return rect.width > 0 && rect.right > 1 && rect.left < window.innerWidth - 1; }); })"
                + ".map(function (block) { return Number(block.getAttribute('data-block')); })"
            let before = try #require(await controller.evaluateBridgeJSForTesting(onScreen) as? [Int])
            let first = try #require(before.first)
            #expect(before.contains(5), "\(before)")

            window.rootViewController = UIViewController()
            try await wait { controller.view.window == nil }
            let size = CGSize(width: 500, height: 500)
            controller.view.frame = CGRect(origin: .zero, size: size)
            controller.view.layoutIfNeeded()

            window.frame.size = size
            window.rootViewController = controller
            var width = await bodyWidth(of: controller)
            for _ in 0..<100 where width != 500 {
                try await Task.sleep(for: .milliseconds(25))
                width = await bodyWidth(of: controller)
            }
            #expect(width == 500)
            try await Task.sleep(for: .milliseconds(500))
            let after = try #require(await controller.evaluateBridgeJSForTesting(onScreen) as? [Int])
            #expect(after.contains(first), "\(before) to \(after)")
        }

        @Test("A size taken and given back outside a window leaves a page near the end in its place")
        func aSizeGivenBackOutsideAWindowKeepsThePage() async throws {
            let controller = makeController(
                preferences: BookReaderPreferences(layoutMode: .paged, writingDirection: .horizontal),
                blockIndex: 13
            )
            let window = UIWindow(frame: CGRect(x: 100, y: 100, width: 600, height: 500))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { controller.isDocumentReadyForTesting }
            try await Task.sleep(for: .milliseconds(500))
            let scrollView = try #require(controller.view.subviews.compactMap { $0 as? WKWebView }.first).scrollView
            let before = scrollView.contentOffset.x
            try #require(before > 0)

            window.rootViewController = UIViewController()
            try await wait { controller.view.window == nil }
            // UIKit moves the page only for a view wider than what is left of the book from there on. How many pages
            // that is depends on the window's safe area.
            let rest = scrollView.contentSize.width - before
            for width in [rest + 300, 600] {
                controller.view.frame = CGRect(x: 0, y: 0, width: width, height: 500)
                controller.view.layoutIfNeeded()
            }
            #expect(scrollView.contentOffset.x != before, "UIKit has not moved the page, so nothing is tested")
            window.rootViewController = controller
            try await Task.sleep(for: .milliseconds(700))

            #expect(scrollView.contentOffset.x == before)
        }

        private func bodyWidth(of controller: TaiyakuBookReaderViewController) async -> Double? {
            let value = await controller.evaluateBridgeJSForTesting(
                "parseFloat(window.getComputedStyle(document.body).width)"
            )
            return (value as? NSNumber)?.doubleValue
        }

        private func bottomPadding(of controller: TaiyakuBookReaderViewController) async -> Double? {
            let value = await controller.evaluateBridgeJSForTesting(
                "parseFloat(window.getComputedStyle(document.body).paddingBottom)"
            )
            return (value as? NSNumber)?.doubleValue
        }

        private func styleCalls(of controller: TaiyakuBookReaderViewController) async -> Int {
            (await controller.evaluateBridgeJSForTesting("window.__styleCalls") as? NSNumber)?.intValue ?? -1
        }
    }
}
#endif
