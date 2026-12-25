#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
import WebKit
@testable import ReaderEngine
@testable import TaiyakuAPI

extension ReaderOnScreenTests {
    /// A jump to a search result saves the place it lands on (O982).
    @Suite
    @MainActor
    struct BookSearchJumpPlaceTests {
        struct Setting: CustomTestStringConvertible, Sendable {
            let layout: BookLayoutMode
            let direction: BookWritingDirection
            let view: BookEditionViewMode

            /// Only a Japanese edition is set vertically.
            var edition: String { direction == .vertical ? "ja" : "en" }

            var testDescription: String { "\(layout) \(direction) \(view)" }
        }

        nonisolated static let settings: [Setting] = [
            Setting(layout: .scroll, direction: .horizontal, view: .oneEdition),
            Setting(layout: .scroll, direction: .vertical, view: .oneEdition),
            Setting(layout: .paged, direction: .horizontal, view: .oneEdition),
            Setting(layout: .paged, direction: .vertical, view: .oneEdition),
            Setting(layout: .scroll, direction: .horizontal, view: .compare),
            Setting(layout: .scroll, direction: .horizontal, view: .interlinear),
        ]

        /// The native offset is set right before the jump, so the scroll view is still reporting that move when the
        /// jump scrolls the page. Without it the two rarely meet.
        @Test(arguments: settings)
        func aJumpInAnOpenBookSavesWhereItLands(_ setting: Setting) async throws {
            let reader = Reader(setting)
            defer { reader.close() }
            try await wait { reader.isReady }

            let scrollView = try reader.scrollView()
            reader.saved.removeAll()
            nudge(scrollView, setting.layout)
            reader.controller.navigateToSearchHit(hit(setting))

            try await expectThePlaceOnScreenIsSaved(reader)
        }

        @Test(arguments: settings)
        func aJumpThatWaitedForTheBookToOpenSavesWhereItLands(_ setting: Setting) async throws {
            let reader = Reader(setting)
            defer { reader.close() }
            reader.controller.navigateToSearchHit(hit(setting))
            try await wait { reader.isReady }

            try await expectThePlaceOnScreenIsSaved(reader)
        }

        private func expectThePlaceOnScreenIsSaved(
            _ reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            try await wait(sourceLocation: sourceLocation) { !reader.saved.isEmpty }
            try await Task.sleep(for: .milliseconds(500))
            let answer = await reader.controller.evaluateBridgeJSForTesting(
                "window.__taiyakuBookBridge.computeAnchor()"
            ) as? [String: Any]
            let onScreen = try #require((answer?["blockIndex"] as? NSNumber)?.intValue, sourceLocation: sourceLocation)
            #expect(onScreen > 0, "the jump did not move the page", sourceLocation: sourceLocation)
            #expect(reader.saved == [onScreen], sourceLocation: sourceLocation)
            #expect(reader.controller.currentSnapshot.blockIndex == onScreen, sourceLocation: sourceLocation)
        }

        /// Moves the text along the way it runs: a few points, and in paged layout a whole page. The reader puts a
        /// paged book that stands between two pages back at once, and the jump would then meet no move.
        private func nudge(_ scrollView: UIScrollView, _ layout: BookLayoutMode) {
            var offset = scrollView.contentOffset
            let distance = layout == .paged ? scrollView.bounds.width : 10
            if scrollView.contentSize.width > scrollView.bounds.width + 1 {
                offset.x += offset.x > 0 ? -distance : distance
            } else {
                offset.y += distance
            }
            scrollView.contentOffset = offset
        }

        /// Not near the end. There the script scrolls past the last offset and is put back, so the block saved is not
        /// the first one on screen.
        private func hit(_ setting: Setting) -> TaiyakuBookSearchHit {
            TaiyakuBookSearchHit(
                id: "hit",
                editionKey: setting.edition,
                blockIndex: 9,
                utf16Start: 0,
                utf16End: 3,
                excerpt: "hit",
                matchRangeInExcerpt: 0..<3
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

        @MainActor
        private final class Reader {
            static let blockCount = 14

            let controller: TaiyakuBookReaderViewController
            var saved: [Int] = []
            private(set) var isReady = false
            private let window: UIWindow

            init(_ setting: Setting) {
                controller = TaiyakuBookReaderViewController(
                    volumeID: "v1",
                    book: Self.book,
                    editions: Self.editions,
                    activeEditionKey: setting.edition,
                    companionEditionKey: setting.edition == "en" ? "ja" : "en",
                    isOffline: false,
                    initialLocator: nil,
                    preferences: BookReaderPreferences(
                        layoutMode: setting.layout,
                        writingDirection: setting.direction,
                        editionViewMode: setting.view
                    ),
                    imageLoader: { _, _, _ in nil }
                )
                window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
                controller.onProgressChange = { [weak self] progress, _ in
                    self?.saved.append(progress.bookLocator?.blockIndex ?? -1)
                }
                controller.onFirstContentReady = { [weak self] in
                    self?.isReady = true
                }
                window.rootViewController = controller
                window.makeKeyAndVisible()
                controller.view.layoutIfNeeded()
            }

            func close() {
                controller.cleanup()
                window.isHidden = true
            }

            func scrollView() throws -> UIScrollView {
                func webView(in view: UIView) -> WKWebView? {
                    (view as? WKWebView) ?? view.subviews.lazy.compactMap(webView(in:)).first
                }
                return try #require(webView(in: controller.view)).scrollView
            }

            private static let book = TaiyakuBookDocument(
                title: "Sample",
                hub: "en",
                editions: [
                    "en": TaiyakuBookEdition(
                        label: "English",
                        language: "en",
                        blocks: blocks("English block. ", "Readable prose sentence for scrolling checks. "),
                        documentStarts: [0]
                    ),
                    "ja": TaiyakuBookEdition(
                        label: "Japanese",
                        language: "ja",
                        blocks: blocks("日本語ブロック。", "対応する本文のスクロール確認用の文章です。"),
                        documentStarts: [0]
                    ),
                ],
                alignments: [
                    TaiyakuBookAlignment(
                        to: "ja",
                        links: (0..<blockCount).map { [$0, $0 + 1, $0, $0 + 1] },
                        sentences: (0..<blockCount).map { [$0, $0 + 1, $0, $0 + 1] }
                    ),
                ]
            )

            private static func blocks(_ start: String, _ sentence: String) -> [TaiyakuBookBlock] {
                (0..<blockCount).map { index in
                    let text = start + String(repeating: sentence, count: 16)
                    return TaiyakuBookBlock(text: text, heading: index == 0, sentences: [[0, text.utf16.count]])
                }
            }

            private static let editions = ["en", "ja"].map { key in
                Edition(
                    id: "v1:\(key)",
                    key: key,
                    label: key,
                    pageCount: blockCount,
                    isDefault: key == "en",
                    mediaKind: .epub,
                    downloadState: .completed(localPath: "/tmp/\(key).epub", byteSize: 10),
                    volumeID: "v1"
                )
            }
        }
    }
}
#endif
