#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
@testable import ReaderEngine
@testable import TaiyakuAPI

extension ReaderOnScreenTests {
    @Suite
    @MainActor
    struct TaiyakuBookReaderOnScreenTests {
        private func makeSampleBook() -> (TaiyakuBookDocument, [Edition]) {
            let blockCount = 14
            let enBlocks = (0..<blockCount).map { index in
                let text = "English block \(index). " + String(repeating: "Readable prose sentence for scrolling checks. ", count: 16)
                return TaiyakuBookBlock(
                    text: text,
                    heading: index == 0,
                    sentences: [[0, text.utf16.count]]
                )
            }
            let jaBlocks = (0..<blockCount).map { index in
                let text = "日本語ブロック\(index)。" + String(repeating: "対応する本文のスクロール確認用の文章です。", count: 16)
                return TaiyakuBookBlock(
                    text: text,
                    heading: index == 0,
                    sentences: [[0, text.utf16.count]]
                )
            }
            let book = TaiyakuBookDocument(
                title: "Aligned Sample",
                hub: "en",
                editions: [
                    "en": TaiyakuBookEdition(
                        label: "English",
                        language: "en",
                        blocks: enBlocks,
                        documentStarts: [0]
                    ),
                    "ja": TaiyakuBookEdition(
                        label: "Japanese",
                        language: "ja",
                        pageProgressionDirection: "rtl",
                        blocks: jaBlocks,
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
            let editions = [
                Edition(
                    id: "v1:en",
                    key: "en",
                    label: "English",
                    pageCount: enBlocks.count,
                    isDefault: true,
                    mediaKind: .epub,
                    downloadState: .completed(localPath: "/tmp/en.epub", byteSize: 10),
                    volumeID: "v1"
                ),
                Edition(
                    id: "v1:ja",
                    key: "ja",
                    label: "Japanese",
                    pageCount: jaBlocks.count,
                    isDefault: false,
                    mediaKind: .epub,
                    downloadState: .completed(localPath: "/tmp/ja.epub", byteSize: 10),
                    volumeID: "v1"
                ),
            ]
            return (book, editions)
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

        @Test func testModeSwitchPreservesBlockAnchorAndEmitsActiveEditionOnly() async throws {
            let (book, editions) = makeSampleBook()
            let controller = TaiyakuBookReaderViewController(
                volumeID: "v1",
                book: book,
                editions: editions,
                activeEditionKey: "en",
                companionEditionKey: "ja",
                isOffline: false,
                initialLocator: nil,
                preferences: BookReaderPreferences(
                    layoutMode: .scroll,
                    editionViewMode: .oneEdition
                ),
                imageLoader: { _, _, _ in nil }
            )

            var emitted: [ReadingProgress] = []
            var firstReadyCount = 0
            controller.onProgressChange = { progress, _ in
                emitted.append(progress)
            }
            controller.onFirstContentReady = {
                firstReadyCount += 1
            }

            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }

            try await wait { firstReadyCount == 1 }
            emitted.removeAll()

            controller.navigateToBlock(3, charOffset: 0, recordBackStack: false, highlight: false)
            try await wait {
                controller.currentSnapshot.blockIndex == 3
                    && emitted.contains(where: { $0.editionKey == "en" && $0.bookLocator?.blockIndex == 3 })
            }
            emitted.removeAll()

            for mode: BookEditionViewMode in [.compare, .interlinear, .oneEdition] {
                controller.setEditionViewMode(mode)
                try await wait {
                    controller.currentSnapshot.effectiveViewMode == mode
                        && controller.isDocumentReadyForTesting
                }
                let summary = emitted.map { "\($0.editionKey):\($0.bookLocator?.blockIndex ?? -1)" }
                #expect(controller.currentSnapshot.blockIndex == 3, "mode=\(mode) blockIndex=\(controller.currentSnapshot.blockIndex) emitted=\(summary)")
                #expect(emitted.allSatisfy { $0.editionKey == "en" }, "mode=\(mode) emitted=\(summary)")
                #expect(emitted.allSatisfy { $0.bookLocator?.blockIndex == 3 }, "mode=\(mode) emitted=\(summary)")
            }
        }

        @Test func testSwapEditionsTransfersActiveProgressOwnership() async throws {
            let (book, editions) = makeSampleBook()
            let controller = TaiyakuBookReaderViewController(
                volumeID: "v1",
                book: book,
                editions: editions,
                activeEditionKey: "en",
                companionEditionKey: "ja",
                isOffline: false,
                initialLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0, blockIndex: 2, charOffsetInBlock: 0),
                preferences: BookReaderPreferences(
                    layoutMode: .scroll,
                    editionViewMode: .compare
                ),
                imageLoader: { _, _, _ in nil }
            )

            var emitted: [ReadingProgress] = []
            var companionChanges: [String] = []
            var firstReadyCount = 0
            controller.onProgressChange = { progress, _ in
                emitted.append(progress)
            }
            controller.onCompanionEditionChange = { key in
                companionChanges.append(key)
            }
            controller.onFirstContentReady = {
                firstReadyCount += 1
            }

            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }

            try await wait { firstReadyCount == 1 }
            emitted.removeAll()

            controller.swapEditions()
            try await wait {
                controller.currentSnapshot.activeEditionKey == "ja"
                    && controller.currentSnapshot.companionEditionKey == "en"
                    && controller.isDocumentReadyForTesting
                    && emitted.contains(where: { $0.editionKey == "ja" && $0.bookLocator?.blockIndex == 2 })
            }
            #expect(companionChanges.last == "en")
            #expect(emitted.allSatisfy { $0.editionKey == "ja" })
            #expect(emitted.allSatisfy { $0.bookLocator?.blockIndex == 2 })
        }

        @Test func testLivePreferenceUpdatePreservesCurrentScrolledBlock() async throws {
            let (book, editions) = makeSampleBook()
            var prefs = BookReaderPreferences(layoutMode: .scroll, editionViewMode: .oneEdition)
            let controller = TaiyakuBookReaderViewController(
                volumeID: "v1",
                book: book,
                editions: editions,
                activeEditionKey: "en",
                companionEditionKey: "ja",
                isOffline: false,
                initialLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0, blockIndex: 3, charOffsetInBlock: 0),
                preferences: prefs,
                imageLoader: { _, _, _ in nil }
            )

            var firstReadyCount = 0
            controller.onFirstContentReady = { firstReadyCount += 1 }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { firstReadyCount == 1 && controller.isDocumentReadyForTesting }

            // First live preference change caches savedAnchor near block 3 inside the bridge.
            prefs.theme = .sepia
            controller.applyPreferences(prefs)
            try await Task.sleep(for: .milliseconds(150))

            // Scroll the live WebView directly to the top of block 8 (no document reload).
            _ = await controller.evaluateBridgeJSForTesting(
                """
                (function() {
                  var el = document.querySelector('p[data-block="8"]');
                  if (!el) { return false; }
                  window.scrollTo(0, el.getBoundingClientRect().top + window.scrollY);
                  return true;
                })();
                """
            )
            controller.syncAnchorForTesting(emitProgress: false)
            try await wait { controller.currentSnapshot.blockIndex == 8 }

            // Second live preference change must re-capture block 8 instead of snapping back to block 3.
            prefs.fontSize = 22
            controller.applyPreferences(prefs)
            try await Task.sleep(for: .milliseconds(200))

            // scrollToBlock(8, 0) leaves a 24px breathing margin above block 8, so block 7's tail
            // can overlap the top pixel while block 8 remains at the top of the viewport (never back at 3).
            let liveCheck = await controller.evaluateBridgeJSForTesting(
                """
                (function() {
                  var anchor = window.__taiyakuBookBridge.computeAnchor();
                  var b8 = document.querySelector('p[data-block="8"]');
                  return {
                    blockIndex: anchor.blockIndex,
                    block8Top: b8 ? b8.getBoundingClientRect().top : -999
                  };
                })();
                """
            ) as? [String: Any]
            let liveBlock = (liveCheck?["blockIndex"] as? NSNumber)?.intValue ?? -1
            let block8Top = (liveCheck?["block8Top"] as? NSNumber)?.doubleValue ?? -999
            #expect(liveBlock == 7 || liveBlock == 8, "expected block 7/8 after second style update, got \(liveBlock)")
            #expect(block8Top >= 0 && block8Top <= 36, "expected block 8 near viewport top, got top=\(block8Top)")
            #expect(controller.currentSnapshot.blockIndex == 8)
        }

        @Test func testScrollToBottomEmitsCompletedTrue() async throws {
            let (book, editions) = makeSampleBook()
            let controller = TaiyakuBookReaderViewController(
                volumeID: "v1",
                book: book,
                editions: editions,
                activeEditionKey: "en",
                companionEditionKey: "ja",
                isOffline: false,
                initialLocator: nil,
                preferences: BookReaderPreferences(layoutMode: .scroll, editionViewMode: .oneEdition),
                imageLoader: { _, _, _ in nil }
            )

            var emitted: [ReadingProgress] = []
            var firstReadyCount = 0
            controller.onProgressChange = { progress, _ in emitted.append(progress) }
            controller.onFirstContentReady = { firstReadyCount += 1 }

            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { firstReadyCount == 1 && controller.isDocumentReadyForTesting }
            emitted.removeAll()

            // Verify document is genuinely taller than viewport and top block at bottom is well before 96%.
            let metrics = await controller.evaluateBridgeJSForTesting(
                """
                (function() {
                  var docH = Math.max(document.documentElement.scrollHeight || 0, document.body.scrollHeight || 0);
                  var maxY = Math.max(0, docH - window.innerHeight);
                  window.scrollTo(0, maxY);
                  return window.__taiyakuBookBridge.computeAnchor();
                })();
                """
            ) as? [String: Any]
            let maxScroll = (metrics?["maxScroll"] as? NSNumber)?.doubleValue ?? 0
            let progressAtBottom = (metrics?["progress"] as? NSNumber)?.doubleValue ?? -1
            let topBlockAtBottom = (metrics?["blockIndex"] as? NSNumber)?.intValue ?? 13
            try #require(maxScroll > 100, "maxScroll=\(maxScroll)")
            try #require(topBlockAtBottom < 13, "topBlockAtBottom=\(topBlockAtBottom)")

            controller.syncAnchorForTesting(emitProgress: true)
            try await wait { !emitted.isEmpty }
            let summary = emitted.map { "b=\($0.bookLocator?.blockIndex ?? -1) p=\($0.bookLocator?.bookProgress ?? -1) done=\($0.isCompleted)" }
            let final = try #require(emitted.last)
            #expect(
                final.isCompleted == true,
                "progressAtBottom=\(progressAtBottom) maxScroll=\(maxScroll) topBlock=\(topBlockAtBottom) emitted=\(summary)"
            )
            #expect(final.bookLocator?.bookProgress == 1.0)
        }

        @Test func testExternalLinkTapDoesNotDoubleFireOnOpenExternalURL() async throws {
            let (book, editions) = makeSampleBook()
            let controller = TaiyakuBookReaderViewController(
                volumeID: "v1",
                book: book,
                editions: editions,
                activeEditionKey: "en",
                companionEditionKey: "ja",
                isOffline: false,
                initialLocator: nil,
                preferences: BookReaderPreferences(layoutMode: .scroll, editionViewMode: .oneEdition),
                imageLoader: { _, _, _ in nil }
            )

            var opened: [URL] = []
            var firstReadyCount = 0
            controller.onOpenExternalURL = { opened.append($0) }
            controller.onFirstContentReady = { firstReadyCount += 1 }

            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { firstReadyCount == 1 && controller.isDocumentReadyForTesting }

            let safeURL = URL(string: "https://example.org/ref")!
            controller.routeTapPayloadForTesting(
                ["kind": "link", "url": safeURL.absoluteString],
                at: CGPoint(x: 100, y: 100),
                timestampMs: 1_000
            )
            #expect(opened.isEmpty)

            let policy = controller.navigationPolicyForTesting(
                url: safeURL,
                isLinkActivated: true,
                isMainFrame: true
            )
            #expect(policy == .cancel)
            #expect(opened == [safeURL])

            let unsafePolicy = controller.navigationPolicyForTesting(
                url: URL(string: "javascript:alert(1)")!,
                isLinkActivated: true,
                isMainFrame: true
            )
            #expect(unsafePolicy == .cancel)
            #expect(opened == [safeURL])
        }

        @Test func testEarlyReconciledPositionSurvivesInitialLoad() async throws {
            let (book, editions) = makeSampleBook()
            let controller = TaiyakuBookReaderViewController(
                volumeID: "v1",
                book: book,
                editions: editions,
                activeEditionKey: "en",
                companionEditionKey: "ja",
                isOffline: false,
                initialLocator: nil,
                preferences: BookReaderPreferences(layoutMode: .scroll, editionViewMode: .oneEdition),
                imageLoader: { _, _, _ in nil }
            )

            var emitted: [ReadingProgress] = []
            var firstReadyCount = 0
            controller.onProgressChange = { progress, _ in emitted.append(progress) }
            controller.onFirstContentReady = { firstReadyCount += 1 }

            let window = show(controller)
            // Apply reconciled position immediately while startInitialLoad() awaits networkBlock().
            controller.applyReconciledPosition(editionKey: "en", blockIndex: 4, bookProgress: nil)
            defer {
                controller.cleanup()
                window.isHidden = true
            }

            try await wait { firstReadyCount == 1 && controller.isDocumentReadyForTesting }
            #expect(controller.currentSnapshot.blockIndex == 4)
            #expect(emitted.isEmpty)
        }

        @Test func testNavigateToBlockClearsActiveSearchHighlight() async throws {
            let (book, editions) = makeSampleBook()
            let controller = TaiyakuBookReaderViewController(
                volumeID: "v1",
                book: book,
                editions: editions,
                activeEditionKey: "en",
                companionEditionKey: "ja",
                isOffline: false,
                initialLocator: nil,
                preferences: BookReaderPreferences(layoutMode: .scroll, editionViewMode: .oneEdition),
                imageLoader: { _, _, _ in nil }
            )

            var firstReadyCount = 0
            controller.onFirstContentReady = { firstReadyCount += 1 }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { firstReadyCount == 1 && controller.isDocumentReadyForTesting }

            let hit = TaiyakuBookSearchHit(
                id: "en:2:0:7",
                editionKey: "en",
                blockIndex: 2,
                utf16Start: 0,
                utf16End: 7,
                excerpt: "English block 2",
                matchRangeInExcerpt: 0..<7
            )
            controller.navigateToSearchHit(hit, recordBackStack: true)
            try await wait { controller.hasActiveSearchHighlightForTesting }
            try await Task.sleep(for: .milliseconds(150))

            let marksBefore = (await controller.evaluateBridgeJSForTesting(
                "document.querySelectorAll('mark.taiyaku-search-hit').length"
            ) as? NSNumber)?.intValue ?? 0
            #expect(marksBefore > 0)

            controller.navigateToBlock(5, charOffset: 0, recordBackStack: false, highlight: false)
            try await wait { !controller.hasActiveSearchHighlightForTesting && controller.currentSnapshot.blockIndex == 5 }
            try await Task.sleep(for: .milliseconds(100))

            let marksAfter = (await controller.evaluateBridgeJSForTesting(
                "document.querySelectorAll('mark.taiyaku-search-hit').length"
            ) as? NSNumber)?.intValue ?? -1
            #expect(marksAfter == 0)
        }

        @Test func testUnselectableCrossEditionBackMapsCounterpartAndSearchHitShowsNotice() async throws {
            let enBlocks = (0..<8).map { index in
                TaiyakuBookBlock(text: "English block \(index).", heading: index == 0, sentences: [[0, 16]])
            }
            let jaBlocks = (0..<8).map { index in
                TaiyakuBookBlock(text: "日本語ブロック\(index)。", heading: index == 0, sentences: [[0, 9]])
            }
            // Non-1:1 alignment: ja[5] maps to en[1] so raw blockIndex (5) is visibly wrong if unmapped.
            let book = TaiyakuBookDocument(
                title: "Offline Fallback Sample",
                hub: "en",
                editions: [
                    "en": TaiyakuBookEdition(label: "English", language: "en", blocks: enBlocks, documentStarts: [0]),
                    "ja": TaiyakuBookEdition(label: "Japanese", language: "ja", blocks: jaBlocks, documentStarts: [0]),
                ],
                alignments: [
                    TaiyakuBookAlignment(
                        to: "ja",
                        links: [
                            [0, 1, 0, 1],
                            [1, 2, 1, 6],
                            [2, 8, 6, 8],
                        ],
                        sentences: []
                    ),
                ]
            )
            let editions = [
                Edition(
                    id: "v1:en",
                    key: "en",
                    label: "English",
                    pageCount: enBlocks.count,
                    isDefault: true,
                    mediaKind: .epub,
                    downloadState: .completed(localPath: "/tmp/en.epub", byteSize: 10),
                    volumeID: "v1"
                ),
                Edition(
                    id: "v1:ja",
                    key: "ja",
                    label: "Japanese",
                    pageCount: jaBlocks.count,
                    isDefault: false,
                    mediaKind: .epub,
                    downloadState: .remote,
                    volumeID: "v1"
                ),
            ]
            let controller = TaiyakuBookReaderViewController(
                volumeID: "v1",
                book: book,
                editions: editions,
                activeEditionKey: "ja",
                companionEditionKey: "en",
                isOffline: false,
                initialLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0, blockIndex: 5, charOffsetInBlock: 0),
                preferences: BookReaderPreferences(layoutMode: .scroll, editionViewMode: .oneEdition),
                imageLoader: { _, _, _ in nil }
            )

            var notices: [String] = []
            var firstReadyCount = 0
            controller.onNotice = { notices.append($0) }
            controller.onFirstContentReady = { firstReadyCount += 1 }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { firstReadyCount == 1 && controller.isDocumentReadyForTesting }

            // Push ja:5 onto backStack while navigating to an en search hit.
            let enHit = TaiyakuBookSearchHit(
                id: "en:0:0:7",
                editionKey: "en",
                blockIndex: 0,
                utf16Start: 0,
                utf16End: 7,
                excerpt: "English",
                matchRangeInExcerpt: 0..<7
            )
            controller.navigateToSearchHit(enHit, recordBackStack: true)
            try await wait { controller.currentSnapshot.activeEditionKey == "en" && controller.isDocumentReadyForTesting }
            #expect(controller.currentSnapshot.canGoBack)

            // Go offline so "ja" (remote) is no longer selectable.
            controller.updateBookDocument(book, editions: editions, isOffline: true)
            try await wait { controller.isDocumentReadyForTesting && controller.currentSnapshot.selectableEditions.count == 1 }

            // Unselectable search hit emits a notice and does not jump or alter the active block.
            let jaHit = TaiyakuBookSearchHit(
                id: "ja:5:0:3",
                editionKey: "ja",
                blockIndex: 5,
                utf16Start: 0,
                utf16End: 3,
                excerpt: "日本語",
                matchRangeInExcerpt: 0..<3
            )
            controller.navigateToSearchHit(jaHit, recordBackStack: true)
            #expect(!notices.isEmpty)
            #expect(controller.currentSnapshot.activeEditionKey == "en")
            #expect(controller.currentSnapshot.blockIndex == 0)

            // navigateBack maps ja:5 -> en:1 via counterpart instead of falling through to en:5.
            controller.navigateBack()
            try await wait { controller.currentSnapshot.blockIndex == 1 }
            #expect(controller.currentSnapshot.activeEditionKey == "en")
            #expect(controller.currentSnapshot.blockIndex == 1)
        }

        @Test("applyPreferences guards equal and non-layout updates without calling applyStyleLive")
        func testApplyPreferencesEqualityAndScopedUpdates() async throws {
            let (book, editions) = makeSampleBook()
            let initialPrefs = BookReaderPreferences(
                pageTransition: .slide,
                layoutMode: .scroll,
                writingDirection: .horizontal,
                editionViewMode: .interlinear,
                hideInterlinearTranslation: false
            )
            let controller = TaiyakuBookReaderViewController(
                volumeID: "v1",
                book: book,
                editions: editions,
                activeEditionKey: "en",
                companionEditionKey: "ja",
                isOffline: false,
                initialLocator: nil,
                preferences: initialPrefs,
                imageLoader: { _, _, _ in nil }
            )

            var snapshotCount = 0
            var firstReadyCount = 0
            controller.onStateChange = { _ in snapshotCount += 1 }
            controller.onFirstContentReady = { firstReadyCount += 1 }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { firstReadyCount == 1 && controller.isDocumentReadyForTesting }

            _ = await controller.evaluateBridgeJSForTesting("""
                window.__styleCalls = 0;
                window.__hideCalls = 0;
                var origApply = window.__taiyakuBookBridge.applyStyle;
                var origHide = window.__taiyakuBookBridge.setHideTranslation;
                window.__taiyakuBookBridge.applyStyle = function() {
                    window.__styleCalls += 1;
                    return origApply.apply(this, arguments);
                };
                window.__taiyakuBookBridge.setHideTranslation = function() {
                    window.__hideCalls += 1;
                    return origHide.apply(this, arguments);
                };
            """)

            snapshotCount = 0
            controller.applyPreferences(initialPrefs)
            #expect(snapshotCount == 0)

            var transitionOnly = initialPrefs
            transitionOnly.pageTransition = .fade
            controller.applyPreferences(transitionOnly)
            #expect(snapshotCount == 0)

            var directionNoop = transitionOnly
            directionNoop.writingDirection = .auto
            controller.applyPreferences(directionNoop)
            #expect(snapshotCount == 0)

            var hideOnly = directionNoop
            hideOnly.hideInterlinearTranslation = true
            controller.applyPreferences(hideOnly)
            var hideCalls = 0
            for _ in 0..<100 {
                hideCalls = (await controller.evaluateBridgeJSForTesting("window.__hideCalls") as? NSNumber)?.intValue ?? 0
                if hideCalls == 1 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(hideCalls == 1)
            #expect(controller.currentSnapshot.hideInterlinearTranslation == true)
            #expect((await controller.evaluateBridgeJSForTesting("window.__styleCalls") as? NSNumber)?.intValue == 0)

            var fontChange = hideOnly
            fontChange.fontSize = 22.0
            controller.applyPreferences(fontChange)
            var styleCalls = 0
            for _ in 0..<100 {
                styleCalls = (await controller.evaluateBridgeJSForTesting("window.__styleCalls") as? NSNumber)?.intValue ?? 0
                if styleCalls == 1 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(styleCalls == 1)
        }

        @Test("Leaving compare mode via applyPreferences or updateBookDocument clears sentence highlight")
        func testLeavingCompareClearsSentenceHighlight() async throws {
            let (book, editions) = makeSampleBook()
            let comparePrefs = BookReaderPreferences(
                layoutMode: .scroll,
                editionViewMode: .compare
            )
            let controller = TaiyakuBookReaderViewController(
                volumeID: "v1",
                book: book,
                editions: editions,
                activeEditionKey: "en",
                companionEditionKey: "ja",
                isOffline: false,
                initialLocator: nil,
                preferences: comparePrefs,
                imageLoader: { _, _, _ in nil }
            )
            var firstReadyCount = 0
            controller.onFirstContentReady = { firstReadyCount += 1 }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { firstReadyCount == 1 && controller.isDocumentReadyForTesting }

            // Double-tap sentence 0 in Compare mode to light the pair.
            controller.routeTapPayloadForTesting(
                ["kind": "sentence", "edition": "en", "blockIndex": 0, "sentenceIndex": 0],
                at: CGPoint(x: 120, y: 120),
                timestampMs: 1_000
            )
            controller.routeTapPayloadForTesting(
                ["kind": "sentence", "edition": "en", "blockIndex": 0, "sentenceIndex": 0],
                at: CGPoint(x: 120, y: 120),
                timestampMs: 1_120
            )
            try await wait { controller.currentSnapshot.hasHighlightedSentencePair }

            var singlePrefs = comparePrefs
            singlePrefs.editionViewMode = .oneEdition
            controller.applyPreferences(singlePrefs)
            #expect(!controller.currentSnapshot.hasHighlightedSentencePair)
            try await wait { controller.isDocumentReadyForTesting && controller.currentSnapshot.effectiveViewMode == .oneEdition }

            controller.applyPreferences(comparePrefs)
            try await wait { controller.isDocumentReadyForTesting && controller.currentSnapshot.effectiveViewMode == .compare }
            controller.routeTapPayloadForTesting(
                ["kind": "sentence", "edition": "en", "blockIndex": 0, "sentenceIndex": 0],
                at: CGPoint(x: 120, y: 120),
                timestampMs: 2_000
            )
            controller.routeTapPayloadForTesting(
                ["kind": "sentence", "edition": "en", "blockIndex": 0, "sentenceIndex": 0],
                at: CGPoint(x: 120, y: 120),
                timestampMs: 2_120
            )
            try await wait { controller.currentSnapshot.hasHighlightedSentencePair }

            let oneDownloaded = [
                Edition(
                    id: "v1:en",
                    key: "en",
                    label: "English",
                    pageCount: 14,
                    isDefault: true,
                    mediaKind: .epub,
                    downloadState: .completed(localPath: "/tmp/en.epub", byteSize: 10),
                    volumeID: "v1"
                ),
                Edition(
                    id: "v1:ja",
                    key: "ja",
                    label: "Japanese",
                    pageCount: 14,
                    isDefault: false,
                    mediaKind: .epub,
                    downloadState: .remote,
                    volumeID: "v1"
                ),
            ]
            controller.updateBookDocument(book, editions: oneDownloaded, isOffline: true)
            #expect(controller.currentSnapshot.effectiveViewMode == .oneEdition)
            #expect(!controller.currentSnapshot.hasHighlightedSentencePair)
        }

        @Test("Companion internal links map aligned blocks, preserve unaligned blockIndex, and guard offline targets")
        func testCompanionInternalLinkHandling() async throws {
            let jaBlocks = (0..<8).map { i in
                TaiyakuBookBlock(text: "日本語\(i)。テスト文。", heading: i == 0, sentences: [[0, 10]])
            }
            let enBlocks = (0..<8).map { i in
                TaiyakuBookBlock(text: "English \(i). Sample sentence.", heading: i == 0, sentences: [[0, 26]])
            }
            // Align only en:0 <-> ja:2; en:4 is intentionally unaligned.
            let book = TaiyakuBookDocument(
                title: "Internal Links",
                hub: "ja",
                editions: [
                    "ja": TaiyakuBookEdition(label: "Japanese", language: "ja", blocks: jaBlocks, documentStarts: [0]),
                    "en": TaiyakuBookEdition(label: "English", language: "en", blocks: enBlocks, documentStarts: [0]),
                ],
                alignments: [
                    TaiyakuBookAlignment(to: "en", links: [[2, 3, 0, 1]], sentences: [[2, 3, 0, 1]]),
                ]
            )
            let editions = [
                Edition(
                    id: "v1:ja",
                    key: "ja",
                    label: "Japanese",
                    pageCount: 8,
                    isDefault: true,
                    mediaKind: .epub,
                    downloadState: .completed(localPath: "/tmp/ja.epub", byteSize: 10),
                    volumeID: "v1"
                ),
                Edition(
                    id: "v1:en",
                    key: "en",
                    label: "English",
                    pageCount: 8,
                    isDefault: false,
                    mediaKind: .epub,
                    downloadState: .remote,
                    volumeID: "v1"
                ),
            ]
            let controller = TaiyakuBookReaderViewController(
                volumeID: "v1",
                book: book,
                editions: editions,
                activeEditionKey: "ja",
                companionEditionKey: "en",
                isOffline: false,
                initialLocator: nil,
                preferences: BookReaderPreferences(layoutMode: .scroll, editionViewMode: .compare),
                imageLoader: { _, _, _ in nil }
            )
            var notices: [String] = []
            var firstReadyCount = 0
            controller.onNotice = { notices.append($0) }
            controller.onFirstContentReady = { firstReadyCount += 1 }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { firstReadyCount == 1 && controller.isDocumentReadyForTesting }

            // Aligned link en:0 maps onto active edition ja:2 without switching editions.
            controller.routeTapPayloadForTesting(
                ["kind": "link", "edition": "en", "block": 0, "isNote": false],
                at: CGPoint(x: 300, y: 200),
                timestampMs: 1_000
            )
            try await wait { controller.currentSnapshot.blockIndex == 2 }
            #expect(controller.currentSnapshot.activeEditionKey == "ja")
            #expect(controller.currentSnapshot.canGoBack)

            // Unaligned selectable link en:4 switches to en at explicit block 4 (not block 0).
            controller.routeTapPayloadForTesting(
                ["kind": "link", "edition": "en", "block": 4, "isNote": false],
                at: CGPoint(x: 300, y: 200),
                timestampMs: 2_000
            )
            try await wait { controller.currentSnapshot.activeEditionKey == "en" && controller.isDocumentReadyForTesting }
            #expect(controller.currentSnapshot.blockIndex == 4)

            // Return to ja:2, go offline so en is unselectable, and tap unaligned en:4 again.
            controller.navigateBack()
            try await wait { controller.currentSnapshot.activeEditionKey == "ja" && controller.isDocumentReadyForTesting }
            controller.updateBookDocument(book, editions: editions, isOffline: true)
            try await wait { controller.isDocumentReadyForTesting && controller.currentSnapshot.selectableEditions.count == 1 }
            let blockBefore = controller.currentSnapshot.blockIndex
            controller.routeTapPayloadForTesting(
                ["kind": "link", "edition": "en", "block": 4, "isNote": false],
                at: CGPoint(x: 300, y: 200),
                timestampMs: 3_000
            )
            #expect(!notices.isEmpty)
            #expect(controller.currentSnapshot.activeEditionKey == "ja")
            #expect(controller.currentSnapshot.blockIndex == blockBefore)
        }

        @Test("onProgressChange forwards gesture-start uptime instead of emit-time uptime")
        func testOnProgressChangeForwardsGestureStartUptime() async throws {
            let (book, editions) = makeSampleBook()
            let controller = TaiyakuBookReaderViewController(
                volumeID: "v1",
                book: book,
                editions: editions,
                activeEditionKey: "en",
                companionEditionKey: nil,
                isOffline: false,
                initialLocator: nil,
                preferences: BookReaderPreferences(layoutMode: .scroll, editionViewMode: .oneEdition),
                imageLoader: { _, _, _ in nil }
            )
            var emitted: [(ReadingProgress, TimeInterval)] = []
            var firstReadyCount = 0
            controller.onProgressChange = { progress, began in
                emitted.append((progress, began))
            }
            controller.onFirstContentReady = { firstReadyCount += 1 }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { firstReadyCount == 1 && controller.isDocumentReadyForTesting }

            emitted.removeAll()
            let expectedBegan = ProcessInfo.processInfo.systemUptime - 5.0
            controller.beginScrubbing(at: expectedBegan)
            controller.scrubToBookProgress(0.5, began: expectedBegan)
            try await wait { !emitted.isEmpty }
            #expect(emitted.last?.1 == expectedBegan)
        }
    }
}
#endif
