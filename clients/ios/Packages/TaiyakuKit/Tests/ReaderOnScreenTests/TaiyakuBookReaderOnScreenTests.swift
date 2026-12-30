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
    struct TaiyakuBookReaderOnScreenTests {
        private func makeSampleBook(
            blockCount: Int = 14,
            sentencesInABlock: Int = 16,
            englishMarks: [Int: [TaiyakuBookMark]] = [:]
        ) -> (TaiyakuBookDocument, [Edition]) {
            let enBlocks = (0..<blockCount).map { index in
                let text = "English block \(index). " + String(repeating: "Readable prose sentence for scrolling checks. ", count: sentencesInABlock)
                return TaiyakuBookBlock(
                    text: text,
                    heading: index == 0,
                    sentences: [[0, text.utf16.count]],
                    marks: englishMarks[index] ?? []
                )
            }
            let jaBlocks = (0..<blockCount).map { index in
                let text = "日本語ブロック\(index)。" + String(repeating: "対応する本文のスクロール確認用の文章です。", count: sentencesInABlock)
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

        private func show(_ controller: UIViewController, width: Double = 1024) -> UIWindow {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 768))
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

        @Test("Picking the companion already shown leaves the document and its highlight alone")
        func pickingTheShownCompanionDoesNotReload() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, layout: .scroll)
            let controller = reader.controller
            var picked: [String] = []
            controller.onCompanionEditionChange = { picked.append($0) }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && controller.isDocumentReadyForTesting }
            let fromOneEdition = controller.documentLoadCount

            controller.selectCompanionEdition("ja")
            controller.setEditionViewMode(.compare)
            #expect(controller.documentLoadCount == fromOneEdition + 1)
            try await wait {
                controller.isDocumentReadyForTesting && controller.currentSnapshot.effectiveViewMode == .compare
            }
            try await light(sentence: 0, in: reader)
            picked.removeAll()

            controller.selectCompanionEdition("ja")
            #expect(controller.documentLoadCount == fromOneEdition + 1)
            #expect(controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader)?.isEmpty == false)
            #expect(picked == ["ja"])
        }

        @Test("Leaving compare mode via applyPreferences or updateBookDocument clears sentence highlight")
        func testLeavingCompareClearsSentenceHighlight() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja", layout: .scroll)
            let controller = reader.controller
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && controller.isDocumentReadyForTesting }
            try await light(sentence: 0, in: reader)

            let comparePrefs = controller.preferences
            var singlePrefs = comparePrefs
            singlePrefs.editionViewMode = .oneEdition
            controller.applyPreferences(singlePrefs)
            #expect(!controller.currentSnapshot.hasHighlightedSentencePair)
            try await wait { controller.isDocumentReadyForTesting && controller.currentSnapshot.effectiveViewMode == .oneEdition }

            controller.applyPreferences(comparePrefs)
            try await wait { controller.isDocumentReadyForTesting && controller.currentSnapshot.effectiveViewMode == .compare }
            try await light(sentence: 0, in: reader)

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
            #expect(!controller.currentSnapshot.isHighlightMatchModeOn)
        }

        /// Both editions say nothing of their language, so it is told from their text.
        @Test("A new copy of the book has its language told anew, and so does another edition")
        func testLanguageIsToldAnewForANewCopyAndForAnotherEdition() async throws {
            let (book, editions) = makeSampleBook()
            func untagged(_ texts: [String: String]) -> TaiyakuBookDocument {
                TaiyakuBookDocument(
                    title: book.title,
                    hub: book.hub,
                    editions: texts.mapValues { source in
                        TaiyakuBookEdition(
                            label: source,
                            pageProgressionDirection: "rtl",
                            blocks: book.editions[source]?.blocks ?? [],
                            documentStarts: [0]
                        )
                    },
                    alignments: book.alignments
                )
            }
            let reader = PagedBook(untagged(["en": "ja", "ja": "en"]), editions, .instant)
            let controller = reader.controller
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && controller.isDocumentReadyForTesting }
            #expect(controller.currentSnapshot.isVertical)

            controller.updateBookDocument(untagged(["en": "en", "ja": "ja"]), editions: editions, isOffline: false)
            #expect(!controller.currentSnapshot.isVertical)
            try await wait { controller.isDocumentReadyForTesting }
            controller.selectActiveEdition("ja")
            try await wait { controller.isDocumentReadyForTesting && controller.currentSnapshot.activeEditionKey == "ja" }
            #expect(controller.currentSnapshot.isVertical)
            #expect(controller.currentSnapshot.showsFuriganaToggle)

            // Wrong answers, so that a snapshot which reads the text again shows it.
            controller.isJapaneseByEditionKey = ["ja": false, "en": true]
            #expect(!controller.currentSnapshot.isVertical)
            #expect(!controller.currentSnapshot.isActiveJapanese)
            #expect(!controller.currentSnapshot.showsFuriganaToggle)
            controller.setEditionViewMode(.compare)
            #expect(controller.currentSnapshot.companionEditionKey == "en")
            #expect(controller.currentSnapshot.showsFuriganaToggle)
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
            var emitted: [(ReadingProgress, TimeInterval?)] = []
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

        /// A tap that says where it was, since a test cannot move a finger.
        private final class StagedTap: TaiyakuBookTapRecognizer {
            private final class StagedTouch: UITouch {
                var stagedTimestamp: TimeInterval = 0
                override var timestamp: TimeInterval { stagedTimestamp }
            }

            var stagedLocation: CGPoint = .zero

            /// Has a finger down for `duration` seconds, which lifted `sinceLift` seconds ago.
            func touch(for duration: TimeInterval, sinceLift: TimeInterval) {
                let lift = ProcessInfo.processInfo.systemUptime - sinceLift
                let touch = StagedTouch()
                touch.stagedTimestamp = lift - duration
                touchesBegan([touch], with: UIEvent())
                touch.stagedTimestamp = lift
                touchesEnded([touch], with: UIEvent())
            }

            override var state: UIGestureRecognizer.State {
                get { .ended }
                set {}
            }

            override func location(in view: UIView?) -> CGPoint { stagedLocation }
        }

        /// A drag that says where its finger is: at `place` in `home`.
        private final class StagedPan: UIPanGestureRecognizer {
            var place: CGPoint = .zero
            weak var home: UIView?

            override func location(in view: UIView?) -> CGPoint { home?.convert(place, to: view) ?? place }
        }

        /// A scroll view in a state that a test cannot bring about without a finger. The reader's delegate methods
        /// work on the scroll view that they are given.
        private final class StagedScrollView: UIScrollView {
            let finger = StagedPan()
            /// Running on after a finger's lift, when UIKit calls a scroll view dragged as well.
            var isRunningOn = false
            /// Told of the end of a run that a new offset cuts short, as UIKit's delegate is: from inside the
            /// call, with the old offset still in place.
            var runIsCutShort: ((UIScrollView) -> Void)?

            override var isDragging: Bool { isRunningOn }
            override var isDecelerating: Bool { isRunningOn }
            override var panGestureRecognizer: UIPanGestureRecognizer { finger }

            override func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
                runIsCutShort?(self)
                super.setContentOffset(contentOffset, animated: animated)
            }
        }

        /// Notes each time a gesture recogniser is switched off or on.
        @MainActor
        private final class Switches {
            private(set) var made: [Bool] = []
            private var watch: NSKeyValueObservation?

            init(of recognizer: UIGestureRecognizer) {
                watch = recognizer.observe(\.isEnabled, options: [.new]) { [weak self] _, change in
                    let isOn = change.newValue ?? true
                    MainActor.assumeIsolated { self?.made.append(isOn) }
                }
            }
        }

        /// A character of the book, by its block and its place in that.
        private struct Place: Comparable {
            let block: Int
            let offset: Int

            static func < (one: Place, other: Place) -> Bool {
                (one.block, one.offset) < (other.block, other.offset)
            }
        }

        /// A book on screen, paged unless it is opened in scroll layout, with every report it makes: one edition,
        /// unless it is compared with another.
        @MainActor
        private final class PagedBook {
            let controller: TaiyakuBookReaderViewController
            private(set) var reports: [ReadingProgress] = []
            /// When the turn behind each of the reports began, by the system's uptime.
            private(set) var reportedStarts: [TimeInterval?] = []
            private(set) var isReady = false
            /// The page that the scroll view stood at when the reader said it was ready.
            private(set) var pageOnScreenWhenReady: Int?

            typealias Boundary = (
                direction: VolumeBoundaryDirection,
                anchor: VolumeBoundaryAnchor?,
                interaction: VolumeBoundaryInteraction
            )

            /// Every time the reader said that a turn ran past the first or the last page.
            private(set) var boundaries: [Boundary] = []

            var boundaryReports: Int { boundaries.count }

            init(
                _ book: TaiyakuBookDocument,
                _ editions: [Edition],
                _ transition: BookPageTransition,
                edition: String = "en",
                openingAt locator: BookLocator? = nil,
                twoColumns: Bool = false,
                furigana: Bool = true,
                comparedWith companion: String? = nil,
                layout: BookLayoutMode = .paged,
                isOffline: Bool = false
            ) {
                controller = TaiyakuBookReaderViewController(
                    volumeID: "v1",
                    book: book,
                    editions: editions,
                    activeEditionKey: edition,
                    companionEditionKey: companion,
                    isOffline: isOffline,
                    initialLocator: locator,
                    preferences: BookReaderPreferences(
                        fontSize: 32,
                        pageTransition: transition,
                        layoutMode: layout,
                        twoColumnOnWideScreens: twoColumns,
                        showFurigana: furigana,
                        editionViewMode: companion == nil ? .oneEdition : .compare
                    ),
                    imageLoader: { _, _, _ in nil }
                )
                controller.onProgressChange = { [weak self] progress, began in
                    self?.reports.append(progress)
                    self?.reportedStarts.append(began)
                }
                controller.onFirstContentReady = { [weak self] in
                    self?.pageOnScreenWhenReady = self?.pageOnScreen
                    self?.isReady = true
                }
                controller.onReachVolumeBoundary = { [weak self] direction, anchor, interaction in
                    self?.boundaries.append((direction, anchor, interaction))
                }
            }

            var page: Int { controller.currentSnapshot.pageIndex }

            var web: WKWebView? { controller.view.subviews.compactMap { $0 as? WKWebView }.first }

            /// What lies over the web view, if anything does.
            var cover: UIView? { controller.view.subviews.last { !($0 is WKWebView) } }

            func isAnimating(_ view: UIView?) -> Bool { view?.layer.animationKeys()?.isEmpty == false }

            /// Whether the scroll view has the width of all the pages, which it takes from the web page with
            /// the next frames it is sent.
            var hasItsWidth: Bool {
                guard let web else { return false }
                let pages = CGFloat(controller.currentSnapshot.pageCount) * web.bounds.width
                return abs(web.scrollView.contentSize.width - pages) < 0.5
            }

            /// Where the scroll view stands at `page`, by the function that the reader's own turns use.
            func offsetX(ofPage page: Int) -> CGFloat {
                guard let web else { return -1 }
                return CGFloat(BookChapterBoundaryDetector.contentOffsetX(
                    forPage: page,
                    viewportWidth: Double(web.bounds.width),
                    contentWidth: Double(web.scrollView.contentSize.width),
                    pageCount: controller.currentSnapshot.pageCount,
                    isRTL: controller.currentSnapshot.isVertical
                ))
            }

            /// Whether the scroll view stands where the reader's page is.
            var standsAtItsPage: Bool {
                guard let web else { return false }
                return abs(web.scrollView.contentOffset.x - offsetX(ofPage: page)) < 0.5
            }

            func beginDrag() {
                guard let scrollView = web?.scrollView else { return }
                controller.scrollViewWillBeginDragging(scrollView)
            }

            /// What UIKit says when a finger lets go of `scrollView`, which is about to run to `targetX`.
            func letGo(of scrollView: UIScrollView, towardsOffsetX targetX: CGFloat, velocityX: CGFloat = 0) {
                var target = CGPoint(x: targetX, y: 0)
                controller.scrollViewWillEndDragging(
                    scrollView,
                    withVelocity: CGPoint(x: velocityX, y: 0),
                    targetContentOffset: &target
                )
            }

            /// Lets go of the page where it is, with the scroll view about to run to `page`.
            func release(towardsPage page: Int, velocityX: CGFloat = 0) {
                guard let scrollView = web?.scrollView else { return }
                letGo(of: scrollView, towardsOffsetX: offsetX(ofPage: page), velocityX: velocityX)
            }

            /// Swipes to `target`, two pages at a time: the reader takes no page further off than that from one
            /// swipe.
            func swipe(toPage target: Int) {
                while page != target {
                    let start = page
                    endDrag(toPage: start + min(2, max(-2, target - start)))
                    guard page != start else { return }
                }
            }

            /// Puts the scroll view at `page` and says that it has come to rest there.
            func comeToRest(atPage page: Int) {
                guard let scrollView = web?.scrollView else { return }
                scrollView.setContentOffset(CGPoint(x: offsetX(ofPage: page), y: 0), animated: false)
                controller.scrollViewDidEndDecelerating(scrollView)
            }

            /// The end of a drag that turns to `page`, from the finger's lift until the page is at rest.
            func endDrag(toPage page: Int, velocityX: CGFloat = 0) {
                release(towardsPage: page, velocityX: velocityX)
                comeToRest(atPage: page)
            }

            /// Lets go of a page that is pulled past an end by `share` of the width. That is the nearer end,
            /// unless `atLeftEnd` picks one: a book of one page stands at both. The finger is a quarter of the
            /// width from the left and a quarter of the height from the bottom.
            ///
            /// A staged scroll view stands for the web view's own, which the reader puts back when a test pulls it.
            func pull(pastBy share: CGFloat, velocityX: CGFloat = 0, atLeftEnd: Bool? = nil) {
                guard let scrollView = web?.scrollView else { return }
                let width = scrollView.bounds.width
                let rightEnd = max(0, scrollView.contentSize.width - width)
                let isLeft = atLeftEnd ?? (scrollView.contentOffset.x < rightEnd / 2)
                let pulled = StagedScrollView(frame: scrollView.frame)
                pulled.contentOffset.x = isLeft ? -share * width : rightEnd + share * width
                pulled.finger.home = controller.view
                pulled.finger.place = CGPoint(
                    x: controller.view.bounds.width * 0.25,
                    y: controller.view.bounds.height * 0.75
                )
                letGo(of: pulled, towardsOffsetX: isLeft ? 0 : rightEnd, velocityX: velocityX)
            }

            /// A tap in the part of the page that turns to the next one, or in the part that turns back. The
            /// first is on the right, and in a vertical book on the left.
            func tap(forward: Bool) {
                tap(at: forward != controller.currentSnapshot.isVertical ? 0.9 : 0.1)
            }

            /// A tap at `share` of the width from the left and `height` of the height from the top, by a finger that
            /// was down for `heldFor` seconds and lifted `sinceLift` seconds ago. Without `heldFor` no touch made it.
            func tap(at share: CGFloat, height: CGFloat = 0.5, heldFor: TimeInterval? = 0.1, sinceLift: TimeInterval = 0) {
                let tap = StagedTap()
                if let heldFor {
                    tap.touch(for: heldFor, sinceLift: sinceLift)
                }
                tap.stagedLocation = CGPoint(
                    x: controller.view.bounds.width * share,
                    y: controller.view.bounds.height * height
                )
                _ = controller.perform(NSSelectorFromString("handleTap:"), with: tap)
            }

            /// How many of WebKit's recognisers for a double tap of one finger are switched on.
            var enabledDoubleTaps: Int {
                guard let scrollView = web?.scrollView else { return 0 }
                return ([scrollView] + scrollView.subviews)
                    .flatMap { $0.gestureRecognizers ?? [] }
                    .compactMap { $0 as? UITapGestureRecognizer }
                    .filter { $0.numberOfTapsRequired == 2 && $0.numberOfTouchesRequired == 1 && $0.isEnabled }
                    .count
            }

            /// Moves the scroll view by `share` of the width as a run in flight would, past the reader's rule
            /// for moves that are nobody's.
            func leaveInFlight(by share: CGFloat) {
                guard let scrollView = web?.scrollView else { return }
                let delegate = scrollView.delegate
                scrollView.delegate = nil
                scrollView.contentOffset.x += share * scrollView.bounds.width
                scrollView.delegate = delegate
            }

            /// The page that the scroll view stands at, whatever the reader takes it to be.
            var pageOnScreen: Int {
                guard let web else { return -1 }
                return Int((web.scrollView.contentOffset.x / max(1, web.bounds.width)).rounded())
            }

            func firstBlock(ofPage page: Int) async -> Int? {
                await firstCharacter(ofPage: page)?.block
            }

            /// The first character of `page`, or of the page on screen.
            func firstCharacter(ofPage page: Int? = nil) async -> Place? {
                let anchor = await controller.evaluateBridgeJSForTesting(
                    "window.__taiyakuBookBridge.computeAnchor(\(page.map(String.init) ?? ""))"
                ) as? [String: Any]
                guard let block = anchor?["blockIndex"] as? NSNumber,
                      let offset = anchor?["charOffsetInBlock"] as? NSNumber
                else {
                    return nil
                }
                return Place(block: block.intValue, offset: offset.intValue)
            }

            /// The place that the reader reported last.
            var reportedPlace: Place? {
                guard let locator = reports.last?.bookLocator, let block = locator.blockIndex else { return nil }
                return Place(block: block, offset: locator.charOffsetInBlock ?? 0)
            }

            /// What `expression` comes to in the web page.
            func number(_ expression: String) async -> Double? {
                (await controller.evaluateBridgeJSForTesting(expression) as? NSNumber)?.doubleValue
            }
        }

        @Test("A paged book is a whole number of pages wide", arguments: ["en", "ja"], [false, true])
        func wholePagesWide(_ edition: String, _ twoColumns: Bool) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition, twoColumns: twoColumns)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady }
            let isVertical = edition == "ja"
            try #require(reader.controller.currentSnapshot.isVertical == isVertical)
            let pageCount = reader.controller.currentSnapshot.pageCount
            try #require(pageCount > 1)
            let web = try #require(reader.web)
            // Two columns are asked for, and are laid out only on a screen this wide.
            try #require(web.bounds.width >= TaiyakuBookPolicy.wideViewportMinWidth)
            let width = Double(web.bounds.width)
            let scrollWidth = try #require(await reader.number(
                "Math.max(document.documentElement.scrollWidth, document.body.scrollWidth)"
            ))
            // The scroll view takes the web page's width with the next frames it is sent.
            try await wait { Double(web.scrollView.contentSize.width) > scrollWidth - 0.5 }
            let content = Double(web.scrollView.contentSize.width)

            if twoColumns, !isVertical {
                let column = try #require(await reader.number("parseFloat(getComputedStyle(document.body).columnWidth)"))
                #expect(column < width / 2)
            }
            // The book is open at its first page, so a line's place on screen is its place in the book.
            let lastPage = await reader.number(
                """
                (function() {
                  var blocks = document.querySelectorAll('[data-block]');
                  var lines = blocks[blocks.length - 1].getClientRects();
                  var line = lines[lines.length - 1];
                  var fromStart = \(isVertical) ? \(width) - line.right : line.left;
                  return Math.floor(fromStart / \(width));
                })()
                """
            )
            // A page after the last block's would be a blank one.
            #expect(lastPage == Double(pageCount - 1))
            #expect(abs(content - (content / width).rounded() * width) < 0.5, "content \(content), page \(width)")
            for page in 0..<pageCount {
                let offset = BookChapterBoundaryDetector.contentOffsetX(
                    forPage: page,
                    viewportWidth: width,
                    contentWidth: content,
                    pageCount: pageCount,
                    isRTL: isVertical
                )
                #expect(abs(offset - (offset / width).rounded() * width) < 0.5, "page \(page) at \(offset)")
                // A vertical book's first page is at the right-hand end of the content.
                let fromStart = isVertical ? content - width - offset : offset
                #expect(abs(fromStart - Double(page) * width) < 0.5, "page \(page) at \(offset)")
            }
        }

        @Test("Every page turn moves one page", arguments: BookPageTransition.allCases)
        func everyTurnMovesOnePage(_ transition: BookPageTransition) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, transition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady }
            try #require(reader.controller.currentSnapshot.pageCount > 6)

            for turn in 1...4 {
                let reported = reader.reports.count
                reader.controller.turnToNextPage()
                try await wait { reader.reports.count > reported }
                try await Task.sleep(for: .milliseconds(300))
                #expect(reader.page == turn)
                #expect(reader.pageOnScreen == turn)
            }
        }

        @Test("A page turn is not lost while the last one is still moving", arguments: BookPageTransition.allCases)
        func quickTurnsAllCount(_ transition: BookPageTransition) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, transition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady }
            try #require(reader.controller.currentSnapshot.pageCount > 6)

            for _ in 0..<5 {
                reader.controller.turnToNextPage()
                try await Task.sleep(for: .milliseconds(60))
            }
            reader.controller.turnToPreviousPage()
            let block = try #require(await reader.firstBlock(ofPage: 4))
            // Nothing laid over the page for a turn may outlive it.
            try await wait {
                reader.controller.view.subviews.count == 1 && reader.reports.last?.bookLocator?.blockIndex == block
            }

            #expect(reader.page == 4)
            #expect(reader.pageOnScreen == 4)
        }

        @Test("A turn keeps the old page up until WebKit has painted the new one", arguments: BookPageTransition.allCases)
        func turnCoversThePageUntilPainted(_ transition: BookPageTransition) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, transition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady }
            try #require(reader.controller.currentSnapshot.pageCount > 6)
            let web = try #require(reader.web)
            _ = await reader.controller.evaluateBridgeJSForTesting("""
            (function() {
              var bridge = window.__taiyakuBookBridge, pageOnScreen = bridge.pageOnScreen;
              window.__answers = [];
              bridge.pageOnScreen = function() {
                var page = pageOnScreen();
                window.__answers.push(page);
                return page;
              };
            })()
            """)

            reader.controller.turnToNextPage()
            // The scroll view stands at the new page, of which WebKit has painted only the near edge.
            #expect(reader.pageOnScreen == 1)
            let cover = try #require(reader.cover)
            #expect(cover.frame == web.frame)
            #expect(cover.isOpaque)
            #expect(cover.alpha == 1)
            #expect(cover.transform == .identity)

            try await wait { reader.cover == nil }
            #expect(reader.page == 1)
            #expect(reader.pageOnScreen == 1)
            // A paint asked for while the web page still stands at the old page comes back without the new
            // one, so the reader asks where the page stands until it says the new page, and at least twice.
            let answers = await reader.controller.evaluateBridgeJSForTesting("window.__answers") as? [Int] ?? []
            #expect(answers.count >= 2)
            #expect(answers.last == 1)
        }

        @Test("Turns made before the first is painted all count", arguments: BookPageTransition.allCases)
        func turnsUnderACoverAllCount(_ transition: BookPageTransition) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, transition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady }
            try #require(reader.controller.currentSnapshot.pageCount > 6)

            reader.controller.turnToNextPage()
            let first = try #require(reader.cover)
            reader.controller.turnToNextPage()
            reader.controller.turnToNextPage()
            // A cover taken now would show the page that WebKit has yet to paint.
            #expect(reader.cover === first)

            if transition == .slide {
                try await wait { reader.isAnimating(first) }
                // The cover shows the page three back, and still leaves by one page's width: further, and
                // a gap would open between it and the page that follows it in.
                #expect(first.transform.tx == -(reader.web?.bounds.width ?? 0))
            }
            try await wait { reader.cover == nil }
            #expect(reader.page == 3)
            #expect(reader.pageOnScreen == 3)
        }

        @Test("A turn there and back under one cover brings no page in", arguments: [BookPageTransition.slide, .fade])
        func turnBackUnderACoverOnlyLiftsIt(_ transition: BookPageTransition) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, transition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady }
            try #require(reader.controller.currentSnapshot.pageCount > 6)

            reader.controller.turnToNextPage()
            let cover = try #require(reader.cover)
            reader.controller.turnToPreviousPage()

            // The cover shows the page that the reader is back at: sliding or fading would show it twice.
            try await wait { reader.cover == nil || reader.isAnimating(cover) }
            #expect(reader.cover == nil)
            #expect(reader.page == 0)
            #expect(reader.pageOnScreen == 0)
        }

        @Test("A turn shows the new page when it is painted, not when the wait for that runs out", arguments: ["en", "ja"])
        func paintLiftsTheCover(_ edition: String) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady }
            try #require(reader.controller.currentSnapshot.pageCount > 6)
            // The Japanese edition is set vertically, with its pages running right to left.
            try #require(reader.controller.currentSnapshot.isVertical == (edition == "ja"))
            // Longer than `wait` goes on looking.
            reader.controller.setPaintWaitForTesting(60)

            reader.controller.turnToNextPage()
            try #require(reader.cover != nil)
            try await wait { reader.cover == nil }
            #expect(reader.page == 1)
            let onScreen = await reader.controller.evaluateBridgeJSForTesting("window.__taiyakuBookBridge.pageOnScreen()")
            #expect(onScreen as? Int == 1)
        }

        @Test("A tap past the last page leaves the turn before it to finish")
        func turnPastTheEndLeavesTheLastTurnAlone() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .slide)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady }
            let lastPage = reader.controller.currentSnapshot.pageCount - 1
            try #require(lastPage > 6)
            while reader.page < lastPage - 1 {
                reader.controller.turnToNextPage()
                try await wait { reader.cover == nil }
            }

            reader.controller.turnToNextPage()
            let cover = try #require(reader.cover)
            reader.controller.turnToNextPage()
            #expect(reader.boundaryReports == 1)
            #expect(reader.page == lastPage)

            // The slide to the last page is still the reader's to end: a swipe that starts during it has to
            // find it and stop it, or the finger moves a page that is sliding under it.
            try await wait { reader.isAnimating(cover) }
            reader.beginDrag()
            #expect(reader.cover == nil)
            #expect(!reader.isAnimating(reader.web))
        }

        /// Keeps the web page busy for half a second, each time it has scrolled to a block: the commit that moves the
        /// scroll view cannot come before the page is free.
        private var slowAfterScrolling: WKUserScript {
            WKUserScript(
                source: """
                (function() {
                  var bridge = window.__taiyakuBookBridge, scrollToBlock = bridge.scrollToBlock;
                  bridge.scrollToBlock = function() {
                    var result = scrollToBlock.apply(bridge, arguments);
                    setTimeout(function() { var end = Date.now() + 500; while (Date.now() < end) {} }, 0);
                    return result;
                  };
                })()
                """,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: WKContentWorld.world(name: "taiyaku-book-reader")
            )
        }

        @Test("The reader waits for a scroll view that is slow to follow")
        func readyWaitsForASlowScrollView() async throws {
            let (book, editions) = makeSampleBook()
            let locator = BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.6, blockIndex: 9)
            let reader = PagedBook(book, editions, .instant, openingAt: locator)
            reader.controller.loadViewIfNeeded()
            let web = try #require(reader.web)
            web.configuration.userContentController.addUserScript(slowAfterScrolling)
            object_setClass(web, WebViewWithAHeldPaint.self)
            // The web page scrolls to the place first and the scroll view follows with one of WebKit's next commits. A
            // turn made in between is undone when the scroll view moves.
            // The first paint is answered at once, while the page is busy. A reader that asked only for a paint would
            // be ready with it, and would put the scroll view at the page itself.
            var hadFollowed: Bool?
            var wasReady: Bool?
            WebViewWithAHeldPaint.holdTheNext = { paint in
                hadFollowed = reader.pageOnScreen == reader.page
                paint()
                wasReady = reader.controller.isDocumentReadyForTesting
            }
            let window = show(reader.controller)
            defer {
                WebViewWithAHeldPaint.holdTheNext = nil
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady }

            try #require(hadFollowed == false)
            #expect(wasReady == false)
            #expect(reader.page > 0)
            #expect(reader.pageOnScreenWhenReady == reader.page)
        }

        @Test("A jump made while the scroll view catches up is where the book opens")
        func jumpWhileOpeningIsKept() async throws {
            let (book, editions) = makeSampleBook()
            let locator = BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.6, blockIndex: 9)
            let reader = PagedBook(book, editions, .instant, openingAt: locator)
            reader.controller.loadViewIfNeeded()
            try #require(reader.web).configuration.userContentController.addUserScript(slowAfterScrolling)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            // The web page has scrolled to the saved place, and the reader is not ready yet.
            try await wait { reader.page > 0 || reader.isReady }
            try #require(!reader.isReady)

            reader.controller.navigateToBlock(0)
            try await wait { reader.isReady }
            try await wait { reader.pageOnScreen == 0 }
            #expect(reader.page == 0)
            #expect(reader.controller.currentSnapshot.blockIndex == 0)
        }

        @Test("A document loaded anew ends the turn under way", arguments: [BookPageTransition.slide, .fade])
        func reloadSettlesATurn(_ transition: BookPageTransition) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, transition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            let web = try #require(reader.web)
            reader.controller.turnToNextPage()
            let cover = try #require(reader.cover)
            try await wait { reader.isAnimating(cover) }

            reader.controller.selectActiveEdition("ja")
            try #require(!reader.controller.isDocumentReadyForTesting)
            #expect(cover.superview == nil, "the turn's cover is still there")
            let laid = reader.controller.view.subviews.filter { $0 !== web }
            #expect(laid.count == 1)
            #expect((laid.first as? BookEditionPicture)?.isFading == true)
            #expect(!reader.isAnimating(web))
        }

        @Test("A drag takes down the cover of the turn before it")
        func dragLiftsThePageCover() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            try #require(reader.controller.currentSnapshot.pageCount > 6)

            reader.controller.turnToNextPage()
            try #require(reader.cover != nil)
            reader.beginDrag()

            // The finger moves the page itself, which a cover would hide.
            #expect(reader.cover == nil)
        }

        @Test("A swipe's end sets the page and reports it at once", arguments: ["en", "ja"])
        func swipeReportsItsPageAtTheRelease(_ edition: String) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            try #require(reader.controller.currentSnapshot.pageCount > 6)
            try #require(reader.controller.currentSnapshot.isVertical == (edition == "ja"))
            let scrollView = try #require(reader.web).scrollView
            let block = try #require(await reader.firstBlock(ofPage: 1))
            let reported = reader.reports.count

            reader.release(towardsPage: 1)
            #expect(reader.page == 1)
            // The page still has its run ahead of it. Told of only at the end of that, it would be lost with a
            // book that is closed before.
            try await wait { reader.reports.count > reported }
            #expect(abs(scrollView.contentOffset.x - reader.offsetX(ofPage: 0)) < 0.5)
            #expect(reader.reports.last?.bookLocator?.blockIndex == block)

            reader.comeToRest(atPage: 1)
            try await Task.sleep(for: .milliseconds(300))
            #expect(reader.page == 1)
            #expect(reader.reports.count == reported + 1)
            #expect(abs(scrollView.contentOffset.x - reader.offsetX(ofPage: 1)) < 0.5)
        }

        @Test("A page that comes to rest short of where it was heading is the one reported", arguments: [true, false])
        func restCorrectsThePage(_ afterARun: Bool) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            try #require(reader.controller.currentSnapshot.pageCount > 6)
            let scrollView = try #require(reader.web).scrollView
            let block = try #require(await reader.firstBlock(ofPage: 1))
            let reported = reader.reports.count

            // A finger that catches the page in flight can let it go at another page.
            reader.release(towardsPage: 2)
            #expect(reader.page == 2)
            if afterARun {
                reader.comeToRest(atPage: 1)
            } else {
                scrollView.setContentOffset(CGPoint(x: reader.offsetX(ofPage: 1), y: 0), animated: false)
                reader.controller.scrollViewDidEndDragging(scrollView, willDecelerate: false)
            }
            #expect(reader.page == 1)
            try await wait { reader.reports.count > reported }
            #expect(reader.page == 1)
            #expect(reader.reports.last?.bookLocator?.blockIndex == block)
        }

        @Test("A swipe that ends where it began reports nothing")
        func swipeBackToItsPageReportsNothing() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            try #require(reader.controller.currentSnapshot.pageCount > 6)
            let reported = reader.reports.count
            var changes = 0
            reader.controller.onStateChange = { _ in changes += 1 }

            reader.beginDrag()
            reader.release(towardsPage: 0)
            #expect(reader.page == 0)
            // A report comes only once the web page has answered. Coming to rest at once would call back one
            // that the release had wrongly asked for.
            try await Task.sleep(for: .milliseconds(300))
            reader.comeToRest(atPage: 0)
            try await Task.sleep(for: .milliseconds(300))
            #expect(reader.reports.count == reported)
            #expect(changes == 0)
            #expect(reader.page == 0)
        }

        @Test("A swipe during a tap's slide turns a page")
        func swipeDuringSlideTurnsAPage() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .slide)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            try #require(reader.controller.currentSnapshot.pageCount > 6)

            reader.controller.turnToNextPage()
            let cover = try #require(reader.cover)
            try await wait { reader.isAnimating(cover) }
            reader.beginDrag()
            // The slide ends where it was going, and the finger takes the page from there.
            #expect(reader.cover == nil)
            #expect(!reader.isAnimating(reader.web))
            #expect(reader.pageOnScreen == 1)
            reader.endDrag(toPage: 2)
            #expect(reader.page == 2)
            try await Task.sleep(for: .milliseconds(300))
            #expect(reader.page == 2)
            #expect(reader.pageOnScreen == 2)
        }

        @Test("A touch that swipes a page is not a tap as well")
        func swipeIsNotAlsoATap() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            try #require(reader.controller.currentSnapshot.pageCount > 6)

            // A tap may move 45 points and a swipe need not go that far, so UIKit reports both.
            reader.endDrag(toPage: 1)
            reader.tap(forward: true)
            try await Task.sleep(for: .milliseconds(300))
            #expect(reader.page == 1)
            #expect(reader.pageOnScreen == 1)

            // The tap may be reported first: it asks the web page what was tapped, and is answered after
            // the swipe has turned the page.
            reader.tap(forward: true)
            reader.endDrag(toPage: 2)
            try await Task.sleep(for: .milliseconds(300))
            #expect(reader.page == 2)
            #expect(reader.pageOnScreen == 2)

            // A finger that slides a little and turns nothing has tapped.
            reader.endDrag(toPage: 2)
            reader.tap(forward: true)
            try await wait { reader.page == 3 }
            try await wait { reader.cover == nil }
            #expect(reader.pageOnScreen == 3)
        }

        @Test("A touch switches WebKit's double taps off in a paged book")
        func touchSwitchesDoubleTapsOff() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady }
            try await wait { reader.enabledDoubleTaps > 0 }

            // UIKit asks this as a finger comes down, and no other call tells the reader of a touch that early.
            let tap = try #require(
                reader.controller.view.gestureRecognizers?.compactMap { $0 as? UITapGestureRecognizer }.first
            )
            #expect(tap.delegate?.gestureRecognizer?(tap, shouldReceive: UITouch()) == true)
            #expect(reader.enabledDoubleTaps == 0)
        }

        @Test("A touch leaves WebKit's double taps alone in a scrolling book")
        func touchLeavesDoubleTapsOnInAScrollingBook() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady }
            var preferences = reader.controller.preferences
            preferences.layoutMode = .scroll
            reader.controller.applyPreferences(preferences)
            try await wait { reader.controller.isDocumentReadyForTesting && reader.enabledDoubleTaps > 0 }
            let enabled = reader.enabledDoubleTaps

            reader.controller.prepareForTouchForTesting()
            #expect(reader.enabledDoubleTaps == enabled)
        }

        @Test("Scroll layout after paged has as many of WebKit's double taps as a book opened in it")
        func scrollLayoutHasItsDoubleTapsBack() async throws {
            let (book, editions) = makeSampleBook()
            let fresh = PagedBook(book, editions, .instant, layout: .scroll)
            var window = show(fresh.controller)
            try await wait { fresh.isReady && fresh.enabledDoubleTaps > 0 }
            // WebKit switches recognisers of its own with each paint.
            try await Task.sleep(for: .milliseconds(500))
            let enabled = fresh.enabledDoubleTaps
            fresh.controller.cleanup()
            window.isHidden = true

            let reader = PagedBook(book, editions, .instant)
            window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.enabledDoubleTaps > 0 }
            reader.controller.prepareForTouchForTesting()
            try #require(reader.enabledDoubleTaps == 0)
            var preferences = reader.controller.preferences
            preferences.layoutMode = .scroll
            reader.controller.applyPreferences(preferences)
            try await wait { reader.controller.isDocumentReadyForTesting }
            try await Task.sleep(for: .milliseconds(500))
            #expect(reader.enabledDoubleTaps == enabled)
        }

        @Test("Paged again after scrolling, a touch switches WebKit's double taps off")
        func touchSwitchesDoubleTapsOffAfterScrolling() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady }
            var preferences = reader.controller.preferences
            for layout in [BookLayoutMode.scroll, .paged] {
                reader.controller.prepareForTouchForTesting()
                preferences.layoutMode = layout
                reader.controller.applyPreferences(preferences)
                try await wait { reader.controller.isDocumentReadyForTesting && reader.enabledDoubleTaps > 0 }
            }

            reader.controller.prepareForTouchForTesting()
            #expect(reader.enabledDoubleTaps == 0)
        }

        @Test("A tap's slide lets touches through")
        func slideLetsTouchesThrough() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .slide)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            let web = try #require(reader.web)
            let middle = CGPoint(x: window.bounds.midX, y: window.bounds.midY)

            reader.controller.turnToNextPage()
            let cover = try #require(reader.cover)
            try await wait { reader.isAnimating(cover) }
            // UIKit looks past a view while an animation that allows no touches moves it.
            let touched = try #require(window.hitTest(middle, with: nil))
            #expect(touched.isDescendant(of: web))
        }

        @Test("A touch that stops a page in flight turns nothing")
        func touchThatStopsAPageTurnsNothing() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .slide)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            try #require(reader.controller.currentSnapshot.pageCount > 6)

            reader.leaveInFlight(by: 0.2)
            reader.controller.prepareForTouchForTesting()
            reader.tap(forward: true)
            try await Task.sleep(for: .milliseconds(300))
            #expect(reader.page == 0)

            // Half as far off, the page has all but arrived, and the touch is a tap.
            reader.leaveInFlight(by: -0.1)
            reader.controller.prepareForTouchForTesting()
            reader.tap(forward: true)
            try await wait { reader.page == 1 }

            // During a tap's turn there is no run that a touch could stop.
            reader.controller.turnToNextPage()
            reader.leaveInFlight(by: 0.2)
            reader.controller.prepareForTouchForTesting()
            reader.tap(forward: true)
            try await wait { reader.page == 3 }
        }

        @Test("A pull past an end asks for the next volume", arguments: ["en", "ja"])
        func pullPastTheLastPage(_ edition: String) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            try #require(reader.controller.currentSnapshot.pageCount > 6)
            let isVertical = edition == "ja"
            try #require(reader.controller.currentSnapshot.isVertical == isVertical)
            let lastPage = reader.controller.currentSnapshot.pageCount - 1
            reader.swipe(toPage: lastPage)
            // Long enough for a tap not to be taken for a part of that swipe.
            try await Task.sleep(for: .milliseconds(300))
            try #require(reader.page == lastPage)
            let outwards: CGFloat = isVertical ? -1 : 1

            reader.pull(pastBy: 0.05)
            #expect(reader.boundaryReports == 0)
            reader.pull(pastBy: 0.05, velocityX: 0.36 * outwards)
            #expect(reader.boundaryReports == 1)
            reader.pull(pastBy: 0.11)
            #expect(reader.boundaryReports == 2)
            // Taken as a tap in the part of the page that turns back too, the same touch would turn a page.
            reader.tap(forward: false)
            try await Task.sleep(for: .milliseconds(300))
            #expect(reader.boundaryReports == 2)
            #expect(reader.page == lastPage)
            #expect(abs((reader.web?.scrollView.contentOffset.x ?? -1) - reader.offsetX(ofPage: lastPage)) < 0.5)
            for boundary in reader.boundaries {
                #expect(boundary.direction == .next)
                #expect(boundary.interaction == .swipe)
                // The banner is laid out by where the finger was.
                #expect(boundary.anchor == VolumeBoundaryAnchor(normalizedX: 0.25, normalizedY: 0.75))
            }
        }

        @Test("A book of one page can be pulled both ways")
        func pullABookOfOnePage() async throws {
            let (book, editions) = makeSampleBook(blockCount: 1, sentencesInABlock: 1)
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            try #require(reader.controller.currentSnapshot.pageCount == 1)

            reader.pull(pastBy: 0.11, atLeftEnd: false)
            #expect(reader.boundaries.map(\.direction) == [.next])
            reader.pull(pastBy: 0.11, atLeftEnd: true)
            #expect(reader.boundaries.map(\.direction) == [.next, .previous])
            try await Task.sleep(for: .milliseconds(300))
            #expect(reader.page == 0)
            #expect(reader.pageOnScreen == 0)
            try expectAMoveIsPutBack(reader)
        }

        @Test("A drag that ends before the book is ready changes nothing")
        func dragBeforeTheBookIsReady() async throws {
            let (book, editions) = makeSampleBook()
            let locator = BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.6, blockIndex: 9)
            let reader = PagedBook(book, editions, .instant, openingAt: locator)
            reader.controller.loadViewIfNeeded()
            let web = try #require(reader.web)
            web.configuration.userContentController.addUserScript(slowAfterScrolling)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            // The web page has scrolled to the saved place, and the reader is not ready yet.
            try await wait { reader.page > 0 || reader.isReady }
            try #require(!reader.isReady)
            let page = reader.page

            reader.beginDrag()
            reader.pull(pastBy: 0.11)
            #expect(reader.boundaryReports == 0)
            reader.release(towardsPage: 0)
            #expect(reader.page == page)
            // The scroll view still stands at the first page, until it follows the web page.
            reader.controller.scrollViewDidEndDragging(web.scrollView, willDecelerate: false)
            reader.controller.scrollViewDidEndDecelerating(web.scrollView)
            #expect(reader.page == page)

            try await wait { reader.isReady }
            #expect(reader.page == page)
            #expect(reader.pageOnScreen == page)
            #expect(reader.reports.allSatisfy { $0.bookLocator?.blockIndex == 9 })
        }

        @Test("A drag that outlasts the book's opening is reported with its own start")
        func dragThatOutlastsTheOpening() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            // On an iPhone a window this wide is compact in its first layout and regular in the next. The page is laid
            // out again for that, which voids a drag under way.
            reader.controller.traitOverrides.horizontalSizeClass = .regular
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try #require(!reader.controller.isDocumentReadyForTesting)
            let before = ProcessInfo.processInfo.systemUptime
            reader.beginDrag()
            let after = ProcessInfo.processInfo.systemUptime

            try await wait { reader.isReady && reader.hasItsWidth }
            try #require(reader.controller.currentSnapshot.pageCount > 6)
            // The place that the book opens at is not the drag's doing.
            #expect(!reader.reports.isEmpty)
            #expect(reader.reportedStarts.allSatisfy { $0 == nil })
            var reported = reader.reports.count
            reader.endDrag(toPage: 1)
            try await wait { reader.reports.count > reported }
            let start = try #require(reader.reportedStarts.last ?? nil)
            #expect(before <= start && start <= after, "\(start), not from \(before) to \(after)")

            reported = reader.reports.count
            reader.beginDrag()
            reader.endDrag(toPage: 2)
            try await wait { reader.reports.count > reported }
            #expect(try #require(reader.reportedStarts.last ?? nil) > after)
        }

        @Test("A drag that ends while an edition is being swapped changes nothing")
        func dragWhileAnEditionIsSwapped() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            try #require(reader.controller.currentSnapshot.pageCount > 6)
            let web = try #require(reader.web)
            reader.swipe(toPage: 3)
            let block = try #require(await reader.firstBlock(ofPage: 3))
            try await wait { reader.reports.last?.bookLocator?.blockIndex == block }
            let reported = reader.reports.count

            reader.controller.selectActiveEdition("ja")
            try #require(!reader.controller.isDocumentReadyForTesting)
            let page = reader.page
            reader.beginDrag()
            reader.pull(pastBy: 0.11)
            #expect(reader.boundaryReports == 0)
            reader.release(towardsPage: 0)
            reader.controller.scrollViewDidEndDragging(web.scrollView, willDecelerate: false)
            reader.controller.scrollViewDidEndDecelerating(web.scrollView)
            #expect(reader.page == page)

            try await wait { reader.controller.isDocumentReadyForTesting && reader.hasItsWidth }
            // The sample's editions are aligned block by block.
            #expect(reader.controller.currentSnapshot.blockIndex == block)
            #expect(abs(web.scrollView.contentOffset.x - reader.offsetX(ofPage: reader.page)) < 0.5)
            #expect(reader.reports.dropFirst(reported).allSatisfy {
                $0.editionKey == "ja" && $0.bookLocator?.blockIndex == block
            })
        }

        @Test("A paged book's scroll view pages, and a scrolling one does not")
        func onlyAPagedBookPages() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            let scrollView = try #require(reader.web).scrollView
            let untouched = WKWebView()
            func expectPaging(sourceLocation: SourceLocation = #_sourceLocation) {
                #expect(scrollView.isScrollEnabled, sourceLocation: sourceLocation)
                #expect(scrollView.isPagingEnabled, sourceLocation: sourceLocation)
                #expect(scrollView.alwaysBounceHorizontal, sourceLocation: sourceLocation)
                #expect(scrollView.isDirectionalLockEnabled, sourceLocation: sourceLocation)
            }
            expectPaging()

            var preferences = reader.controller.preferences
            preferences.layoutMode = .scroll
            reader.controller.applyPreferences(preferences)
            try await wait { reader.controller.isDocumentReadyForTesting }
            #expect(!scrollView.isPagingEnabled)
            #expect(scrollView.isScrollEnabled)
            // A scrolling book moves as WebKit has it.
            #expect(scrollView.alwaysBounceHorizontal == untouched.scrollView.alwaysBounceHorizontal)
            #expect(scrollView.isDirectionalLockEnabled == untouched.scrollView.isDirectionalLockEnabled)

            preferences.layoutMode = .paged
            reader.controller.applyPreferences(preferences)
            try await wait { reader.controller.isDocumentReadyForTesting }
            expectPaging()
            try expectAMoveIsPutBack(reader)
        }

        /// Expects a line of `block` on the page that the web page shows, which it learns of a moment after the
        /// scroll view has come there.
        private func expectOnScreen(
            _ block: Int,
            in reader: PagedBook,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            var isOnScreen = false
            for _ in 0..<40 where !isOnScreen {
                let answer = await reader.controller.evaluateBridgeJSForTesting(
                    """
                    Array.from(document.querySelector('[data-block="\(block)"]').getClientRects())
                      .some(function(line) { return line.right > 1 && line.left < window.innerWidth - 1; })
                    """
                )
                isOnScreen = (answer as? NSNumber)?.boolValue ?? false
                if !isOnScreen { try await Task.sleep(for: .milliseconds(25)) }
            }
            #expect(isOnScreen, "block \(block), page \(reader.page)", sourceLocation: sourceLocation)
        }

        @Test("A move that is nobody's is put back", arguments: ["en", "ja"])
        func moveThatIsNobodysIsPutBack(_ edition: String) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            try #require(reader.controller.currentSnapshot.pageCount > 6)
            let scrollView = try #require(reader.web).scrollView
            reader.endDrag(toPage: 2)
            let place = reader.offsetX(ofPage: 2)
            try #require(abs(scrollView.contentOffset.x - place) < 0.5)

            // As WebKit does with a double tap: it brings the tapped paragraph to the middle.
            scrollView.setContentOffset(CGPoint(x: place + scrollView.bounds.width / 4, y: 0), animated: false)
            #expect(abs(scrollView.contentOffset.x - place) < 0.5, "at \(scrollView.contentOffset.x), not \(place)")
            #expect(!scrollView.isDecelerating)
            #expect(reader.page == 2)
        }

        @Test("A paged book has no up or down")
        func pagedBookHasNoUpOrDown() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            let scrollView = try #require(reader.web).scrollView

            scrollView.contentOffset.y = 40
            #expect(scrollView.contentOffset.y == 0)
        }

        /// Something that has a paged book laid out afresh.
        enum Relayout: CaseIterable {
            case fontSize, windowSize
        }

        /// Opens a paged book at `page` and waits until it has reported the first block of that page, which it
        /// returns.
        private func open(_ reader: PagedBook, atPage page: Int) async throws -> Int {
            try await wait { reader.isReady && reader.hasItsWidth }
            try #require(reader.controller.currentSnapshot.pageCount > page)
            reader.swipe(toPage: page)
            let block = try #require(await reader.firstBlock(ofPage: page))
            try await wait { reader.reports.last?.bookLocator?.blockIndex == block }
            return block
        }

        /// Gives a relayout the time it can take, and expects the scroll view at the reader's page after it.
        private func expectTheRelayoutEndsAtAPage(
            _ reader: PagedBook,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            // Longer than the reader waits for a scroll view to follow the web page.
            for _ in 0..<120 where !(reader.hasItsWidth && reader.standsAtItsPage) {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(reader.hasItsWidth, sourceLocation: sourceLocation)
            #expect(
                reader.standsAtItsPage,
                "at \(reader.web?.scrollView.contentOffset.x ?? -1), page \(reader.page)",
                sourceLocation: sourceLocation
            )
        }

        /// Expects a tap to turn one page and a swipe after it one more, both in the same direction.
        private func expectATapAndASwipeTurnPages(
            _ reader: PagedBook,
            forward: Bool,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            // The scroll view can stand at its page while the reader still waits for it, and a tap that comes
            // before the reader takes the relayout to be over turns nothing.
            try await wait(sourceLocation: sourceLocation) { !reader.controller.isOffsetUnsettledForTesting }
            let page = reader.page
            let step = forward ? 1 : -1
            reader.tap(forward: forward)
            // The web page is asked what was tapped, and the turn follows its answer.
            for _ in 0..<40 where reader.page == page {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(reader.page == page + step, "a tap", sourceLocation: sourceLocation)
            reader.beginDrag()
            reader.endDrag(toPage: page + 2 * step)
            #expect(reader.page == page + 2 * step, "a swipe", sourceLocation: sourceLocation)
            #expect(reader.standsAtItsPage, sourceLocation: sourceLocation)
        }

        /// Moves the scroll view a quarter of the width off, as WebKit does with a double tap, and expects it
        /// back at the reader's page.
        private func expectAMoveIsPutBack(
            _ reader: PagedBook,
            sourceLocation: SourceLocation = #_sourceLocation
        ) throws {
            let scrollView = try #require(reader.web).scrollView
            let page = reader.page
            scrollView.contentOffset.x += scrollView.bounds.width / 4
            #expect(reader.standsAtItsPage, "at \(scrollView.contentOffset.x)", sourceLocation: sourceLocation)
            #expect(reader.page == page, sourceLocation: sourceLocation)
        }

        @Test("A relayout keeps the block and ends at a page", arguments: ["en", "ja"], Relayout.allCases)
        func relayoutKeepsTheBlock(_ edition: String, _ relayout: Relayout) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            // WebKit moves a vertical book when the view gets a new width, before the pages have it. Put back
            // at page 9, that move would take the book two pages towards its start.
            let block = try await open(reader, atPage: edition == "ja" ? 9 : 3)

            switch relayout {
            case .fontSize:
                let pageCount = reader.controller.currentSnapshot.pageCount
                var preferences = reader.controller.preferences
                preferences.fontSize = 20
                reader.controller.applyPreferences(preferences)
                try await wait { reader.controller.currentSnapshot.pageCount != pageCount }
            case .windowSize:
                window.frame = CGRect(x: 0, y: 0, width: 768, height: 1024)
                try #require(!reader.hasItsWidth)
            }
            try await expectTheRelayoutEndsAtAPage(reader)
            try await expectOnScreen(block, in: reader)
            // The rule sleeps until the reader takes the relayout to be over.
            try await wait { !reader.controller.isOffsetUnsettledForTesting }
            try expectAMoveIsPutBack(reader)
        }

        /// Begins a relayout of the book, whose text is of size 32 before.
        private func begin(
            _ relayout: Relayout,
            of reader: PagedBook,
            in window: UIWindow,
            fontSize: Double = 20
        ) throws {
            switch relayout {
            case .fontSize:
                var preferences = reader.controller.preferences
                preferences.fontSize = fontSize
                reader.controller.applyPreferences(preferences)
            case .windowSize:
                window.frame = CGRect(x: 0, y: 0, width: 768, height: 1024)
                window.layoutIfNeeded()
            }
            try #require(reader.controller.isOffsetUnsettledForTesting)
        }

        /// Ends a drag at `offsetX`, and expects nothing of it but the book at its page.
        private func expectADragTurnsNothing(
            _ reader: PagedBook,
            endingAtOffsetX offsetX: CGFloat,
            sourceLocation: SourceLocation = #_sourceLocation
        ) throws {
            let scrollView = try #require(reader.web).scrollView
            let page = reader.page
            reader.letGo(of: scrollView, towardsOffsetX: offsetX)
            #expect(reader.page == page, "at the lift", sourceLocation: sourceLocation)
            scrollView.contentOffset.x = offsetX
            reader.controller.scrollViewDidEndDecelerating(scrollView)
            #expect(reader.page == page, "at rest", sourceLocation: sourceLocation)
            #expect(reader.standsAtItsPage, "at \(scrollView.contentOffset.x)", sourceLocation: sourceLocation)
        }

        @Test("A drag that a relayout overtakes turns nothing", arguments: ["en", "ja"], Relayout.allCases)
        func dragOvertakenByARelayout(_ edition: String, _ relayout: Relayout) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let block = try await open(reader, atPage: 3)
            let scrollView = try #require(reader.web).scrollView
            let oldOffsetX = scrollView.contentOffset.x
            let reported = reader.reports.count
            let switches = Switches(of: scrollView.panGestureRecognizer)

            reader.beginDrag()
            try begin(relayout, of: reader, in: window)
            // This is what ends a finger's drag. No finger is down in a test: that UIKit does not resume the drag
            // after it, only the touch probe's record of a turned device shows (clients/ios/README.md).
            #expect(switches.made == [false, true])

            try await expectTheRelayoutEndsAtAPage(reader)
            try await wait { !reader.controller.isOffsetUnsettledForTesting }
            try #require(reader.page + 1 < reader.controller.currentSnapshot.pageCount)
            // Where the page stood before the relayout, as UIKit ends such a drag, and one page on.
            for offsetX in [oldOffsetX, reader.offsetX(ofPage: reader.page + 1)] {
                try expectADragTurnsNothing(reader, endingAtOffsetX: offsetX)
            }
            // A report that was asked for has come by then.
            try await Task.sleep(for: .milliseconds(300))
            #expect(reader.reports.count == reported)
            #expect(reader.boundaryReports == 0)
            try await expectOnScreen(block, in: reader)
        }

        @Test("A drag begun during a relayout turns nothing", arguments: ["en", "ja"])
        func dragBegunDuringARelayout(_ edition: String) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await open(reader, atPage: 3)
            let reported = reader.reports.count

            try begin(.fontSize, of: reader, in: window)
            reader.beginDrag()
            try await wait { !reader.controller.isOffsetUnsettledForTesting }
            try expectADragTurnsNothing(reader, endingAtOffsetX: reader.offsetX(ofPage: reader.page + 1))
            try await Task.sleep(for: .milliseconds(300))
            #expect(reader.reports.count == reported)
        }

        @Test(
            "A run that a relayout overtakes leaves the page it was heading for on screen",
            arguments: ["en", "ja"], Relayout.allCases
        )
        func runOvertakenByARelayout(_ edition: String, _ relayout: Relayout) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await open(reader, atPage: 3)
            let scrollView = try #require(reader.web).scrollView
            let place = try #require(await reader.firstCharacter(ofPage: 4))

            // The page is reported at the lift, and the scroll view still stands at the one before.
            reader.beginDrag()
            reader.release(towardsPage: 4)
            try await wait { reader.reportedPlace == place }
            // In smaller text one page would hold both places.
            try begin(relayout, of: reader, in: window, fontSize: 40)
            try await expectTheRelayoutEndsAtAPage(reader)
            try await wait { !reader.controller.isOffsetUnsettledForTesting }

            let page = reader.page
            reader.controller.scrollViewDidEndDecelerating(scrollView)
            #expect(reader.page == page)
            let first = try #require(await reader.firstCharacter(ofPage: page))
            let next = try #require(await reader.firstCharacter(ofPage: page + 1))
            #expect(first <= place && place < next, "\(place) saved, \(first) to \(next) on screen")
            #expect(reader.reportedPlace == place)
        }

        @Test("A swipe that UIKit ends many pages away turns nothing", arguments: ["en", "ja"], [17, -17])
        func swipeEndsFarAway(_ edition: String, _ distance: Int) async throws {
            // Long enough for a page that far off on either side.
            let (book, editions) = makeSampleBook(blockCount: 60)
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let block = try await open(reader, atPage: 20)
            try #require(reader.controller.currentSnapshot.pageCount > 40)
            let reported = reader.reports.count

            reader.beginDrag()
            try expectADragTurnsNothing(reader, endingAtOffsetX: reader.offsetX(ofPage: 20 + distance))
            // Both ends of the book are as far off.
            reader.pull(pastBy: 0.11, atLeftEnd: distance < 0)
            #expect(reader.boundaryReports == 0)
            // A report that was asked for has come by then.
            try await Task.sleep(for: .milliseconds(300))
            #expect(reader.reports.count == reported)
            try await expectOnScreen(block, in: reader)

            reader.beginDrag()
            reader.endDrag(toPage: 21)
            #expect(reader.page == 21)
        }

        /// What a paged book shows: the page that the reader names, the scroll view's place, and the first
        /// character on the page on screen. The snapshot's block would hide a place lost, as a relayout leaves
        /// it as it is.
        private struct Standing: Equatable {
            let page: Int
            let offsetX: CGFloat
            let first: Place
        }

        /// What the book shows once it is laid out and the web page knows where the scroll view stands.
        private func standing(
            of reader: PagedBook,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> Standing {
            try await expectTheRelayoutEndsAtAPage(reader, sourceLocation: sourceLocation)
            try await wait(sourceLocation: sourceLocation) { !reader.controller.isOffsetUnsettledForTesting }
            var onScreen: Double?
            for _ in 0..<120 where onScreen != Double(reader.page) {
                try await Task.sleep(for: .milliseconds(25))
                onScreen = await reader.number("window.__taiyakuBookBridge.pageOnScreen()")
            }
            try #require(onScreen == Double(reader.page), sourceLocation: sourceLocation)
            return Standing(
                page: reader.page,
                offsetX: try #require(reader.web).scrollView.contentOffset.x,
                first: try #require(await reader.firstCharacter(), sourceLocation: sourceLocation)
            )
        }

        /// Has the book laid out for a narrower window or for larger text, and then as it was. Each time the
        /// place that the reader reported last has to be on the page on screen.
        private func changeSizeAndBack(
            _ relayout: Relayout,
            of reader: PagedBook,
            in window: UIWindow,
            narrowerBy points: CGFloat,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let pageCount = reader.controller.currentSnapshot.pageCount
            for isBack in [false, true] {
                switch relayout {
                case .fontSize:
                    var preferences = reader.controller.preferences
                    preferences.fontSize = isBack ? 32 : 40
                    reader.controller.applyPreferences(preferences)
                case .windowSize:
                    window.frame.size.width = isBack ? 1024 : 1024 - points
                    window.layoutIfNeeded()
                }
                let laidOut = try await standing(of: reader, sourceLocation: sourceLocation)
                try #require((reader.controller.currentSnapshot.pageCount == pageCount) == isBack, sourceLocation: sourceLocation)
                let saved = try #require(reader.reportedPlace, sourceLocation: sourceLocation)
                let next = try #require(await reader.firstCharacter(ofPage: laidOut.page + 1), sourceLocation: sourceLocation)
                #expect(
                    laidOut.first <= saved && saved < next,
                    "\(saved) saved, \(laidOut.first) to \(next) on screen at page \(laidOut.page)",
                    sourceLocation: sourceLocation
                )
            }
        }

        @Test(
            "A size changed and changed back three times leaves the same page on screen",
            arguments: ["en", "ja"], Relayout.allCases
        )
        func changesOfSizeKeepThePage(_ edition: String, _ relayout: Relayout) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await open(reader, atPage: 7)
            let before = try await standing(of: reader)
            for points: CGFloat in [360, 200, 360] {
                try await changeSizeAndBack(relayout, of: reader, in: window, narrowerBy: points)
            }
            let after = try await standing(of: reader)
            #expect(after == before)
        }

        /// What takes the reader to another place in an open book.
        enum Move: CaseIterable {
            case tap, swipe, jump, slider, searchHit
        }

        @Test(
            "A move between two changes of size is what the second one keeps",
            arguments: ["en", "ja"], Move.allCases
        )
        func changeOfSizeKeepsTheLastMove(_ edition: String, _ move: Move) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await open(reader, atPage: 7)
            try await changeSizeAndBack(.windowSize, of: reader, in: window, narrowerBy: 360)

            let page = reader.page
            let reported = reader.reports.count
            switch move {
            case .tap:
                reader.tap(forward: true)
            case .swipe:
                reader.beginDrag()
                reader.endDrag(toPage: page + 1)
            case .jump:
                reader.controller.navigateToBlock(4)
            case .slider:
                reader.controller.scrubToBookProgress(0.3)
            case .searchHit:
                reader.controller.navigateToSearchHit(TaiyakuBookSearchHit(
                    id: "hit",
                    editionKey: edition,
                    blockIndex: 4,
                    utf16Start: 0,
                    utf16End: 3,
                    excerpt: "hit",
                    matchRangeInExcerpt: 0..<3
                ))
            }
            try await wait { reader.reports.count > reported }
            let moved = try await standing(of: reader)
            switch move {
            case .tap, .swipe:
                #expect(moved.page == page + 1)
            case .jump, .searchHit:
                #expect(moved.page < page)
                try await expectOnScreen(4, in: reader)
            case .slider:
                #expect(moved.page < page)
            }

            for points: CGFloat in [360, 200] {
                try await changeSizeAndBack(.windowSize, of: reader, in: window, narrowerBy: points)
            }
            let after = try await standing(of: reader)
            #expect(after == moved)
        }

        @Test("A turn made in the same frame as a change of size is kept", arguments: ["en", "ja"])
        func turnInTheFrameOfAChangeOfSize(_ edition: String) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await open(reader, atPage: 7)
            let place = try #require(await reader.firstCharacter(ofPage: 8))

            reader.controller.turnToNextPage()
            window.frame.size.width = 664
            window.layoutIfNeeded()
            let laidOut = try await standing(of: reader)
            #expect(reader.reportedPlace == place)
            let next = try #require(await reader.firstCharacter(ofPage: laidOut.page + 1))
            #expect(
                laidOut.first <= place && place < next,
                "\(place) turned to, \(laidOut.first) to \(next) on screen at page \(laidOut.page)"
            )
        }

        @Test("A place read before the pages have the window's new width is the page's own", arguments: ["en", "ja"])
        func placeReadBeforeTheRelayout(_ edition: String) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            reader.controller.loadViewIfNeeded()
            // As a relayout begins, the web page is as wide as the view and the pages are as wide as before.
            try #require(reader.web).configuration.userContentController.addUserScript(WKUserScript(
                source: """
                (function() {
                  var bridge = window.__taiyakuBookBridge, applyStyle = bridge.applyStyle;
                  bridge.applyStyle = function() {
                    window.widthRead = window.innerWidth;
                    window.placeRead = bridge.computeAnchor(9);
                    return applyStyle.apply(bridge, arguments);
                  };
                })()
                """,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: WKContentWorld.world(name: "taiyaku-book-reader")
            ))
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await open(reader, atPage: 9)
            let place = try #require(await reader.firstCharacter(ofPage: 9))

            window.frame.size.width = 664
            window.layoutIfNeeded()
            _ = try await standing(of: reader)
            try #require(await reader.number("window.widthRead") == 664)
            let read = Place(
                block: Int(try #require(await reader.number("window.placeRead.blockIndex"))),
                offset: Int(try #require(await reader.number("window.placeRead.charOffsetInBlock")))
            )
            #expect(read == place)
        }

        @Test("A relayout during a tap's slide ends at a page", arguments: ["en", "ja"])
        func relayoutDuringATapsSlide(_ edition: String) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .slide, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            // Far enough into the vertical book for a page taken from an offset of the old width to be another.
            let start = edition == "ja" ? 8 : 0
            _ = try await open(reader, atPage: start)
            let block = try #require(await reader.firstBlock(ofPage: start + 1))

            reader.controller.turnToNextPage()
            let cover = try #require(reader.cover)
            if edition == "ja" {
                // WebKit places a vertical book of a new width by where the web page stands, and that learns
                // of the turn with the next frame.
                try await wait { reader.isAnimating(cover) }
            }
            window.frame = CGRect(x: 0, y: 0, width: 768, height: 1024)
            try #require(reader.cover != nil)
            try await expectTheRelayoutEndsAtAPage(reader)
            try await expectOnScreen(block, in: reader)
            try await wait { reader.cover == nil }
            #expect(reader.standsAtItsPage)
        }

        @Test("A drag that ends before the book has the window's new width turns nothing", arguments: ["en", "ja"])
        func dragEndsBeforeTheRelayout(_ edition: String) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let block = try await open(reader, atPage: 3)
            let scrollView = try #require(reader.web).scrollView
            let reported = reader.reports.count
            var changes = 0
            reader.controller.onStateChange = { _ in changes += 1 }

            // The relayout follows a change of size 80 ms later. An offset of the old width is another page's
            // by the new one.
            window.frame = CGRect(x: 0, y: 0, width: 500, height: 1024)
            reader.controller.scrollViewDidEndDecelerating(scrollView)
            #expect(reader.page == 3)
            reader.letGo(of: scrollView, towardsOffsetX: scrollView.contentOffset.x)
            #expect(reader.page == 3)
            reader.pull(pastBy: 0.11)
            #expect(reader.boundaryReports == 0)
            #expect(changes == 0)

            try await expectTheRelayoutEndsAtAPage(reader)
            // A report that was asked for has come by then.
            try await Task.sleep(for: .milliseconds(300))
            #expect(reader.reports.count == reported)
            try await expectOnScreen(block, in: reader)
            #expect(reader.standsAtItsPage)
        }

        @Test("A tap before the book has the window's new width is not taken for one that stops a page")
        func tapBeforeTheRelayout() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await open(reader, atPage: 3)
            // Long enough for a tap not to be taken for a part of that swipe.
            try await Task.sleep(for: .milliseconds(300))
            let scrollView = try #require(reader.web).scrollView
            var toggles = 0
            reader.controller.onToggleHUD = { toggles += 1 }

            // Page 3 of the old width stands well off every page's place by the new one.
            window.frame = CGRect(x: 0, y: 0, width: 700, height: 1024)
            try #require(BookPagedRest.isCaughtInFlight(
                offsetX: Double(scrollView.contentOffset.x),
                viewportWidth: Double(scrollView.bounds.width),
                contentWidth: Double(scrollView.contentSize.width)
            ))
            reader.controller.prepareForTouchForTesting()
            reader.tap(at: 0.5)

            // The web page is asked what was tapped before it is asked to lay itself out.
            try await expectTheRelayoutEndsAtAPage(reader)
            #expect(toggles == 1)
        }

        @Test("A tap's turn before the book has the window's new width turns nothing", arguments: ["en", "ja"], [true, false])
        func turnBeforeTheRelayout(_ edition: String, _ forward: Bool) async throws {
            // Long enough for a place taken from an offset of the wrong width to be many blocks away.
            let (book, editions) = makeSampleBook(blockCount: 60)
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let block = try await open(reader, atPage: 40)
            // Long enough for a tap not to be taken for a part of that swipe.
            try await Task.sleep(for: .milliseconds(300))
            let reported = reader.reports.count
            let pageCount = reader.controller.currentSnapshot.pageCount
            var turnedTo: [Int] = []
            reader.controller.onStateChange = { snapshot in
                // The relayout tells of its page too, with another count of pages.
                if snapshot.pageCount == pageCount { turnedTo.append(snapshot.pageIndex) }
            }

            window.frame = CGRect(x: 0, y: 0, width: 700, height: 1024)
            reader.controller.prepareForTouchForTesting()
            reader.tap(forward: forward)

            try await expectTheRelayoutEndsAtAPage(reader)
            // A report that was asked for has come by then.
            try await Task.sleep(for: .milliseconds(300))
            try #require(reader.controller.currentSnapshot.pageCount != pageCount)
            #expect(turnedTo.isEmpty, "\(turnedTo)")
            #expect(reader.reports.count == reported)
            try await expectOnScreen(block, in: reader)
            #expect(reader.standsAtItsPage)
        }

        @Test("A compare-mode tap before the book has the window's new width turns nothing later either, and leaves a pair lit")
        func compareTapBeforeTheRelayout() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja")
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await lightALanding(in: reader)
            try #require(reader.controller.currentSnapshot.effectiveViewMode == .compare)
            let reported = reader.reports.count
            var pages: [Int] = []
            reader.controller.onStateChange = { pages.append($0.pageIndex) }

            window.frame = CGRect(x: 0, y: 0, width: 700, height: 1024)
            reader.controller.prepareForTouchForTesting()
            reader.tap(forward: true)

            try await expectTheRelayoutEndsAtAPage(reader)
            try await wait { !reader.controller.isOffsetUnsettledForTesting }
            // Time for a turn that waits for the relayout to be made after it.
            try await Task.sleep(for: .milliseconds(500))
            // The relayout tells of the page it ends at, and a turn would tell of another.
            #expect(Set(pages).count == 1, "\(pages)")
            #expect(reader.reports.count == reported)
            #expect(reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader)?.isEmpty == false)
        }

        private static let sentencesInAShiftedBlock = 12

        /// A book cut into sentences as the server cuts them: the space between two English ones is in neither. Every
        /// Japanese sentence ends in a word with a reading. Each English sentence is matched to the Japanese one after
        /// it, so that a pair lit from the wrong edition is another pair.
        private func makeShiftedBook(
            sentencesInABlock: Int = Self.sentencesInAShiftedBlock,
            japaneseSpace: String = ""
        ) -> (TaiyakuBookDocument, [Edition]) {
            let (book, editions) = makeSampleBook()
            let blockCount = book.editions["en"]?.blocks.count ?? 0
            func edition(_ key: String, between space: String, sentence: (Int) -> String) -> TaiyakuBookEdition {
                let blocks = (0..<blockCount).map { block in
                    var text = ""
                    var sentences: [[Int]] = []
                    var readings: [TaiyakuBookMark] = []
                    for index in 0..<sentencesInABlock {
                        text += index == 0 ? "" : space
                        let start = text.utf16.count
                        text += sentence(block * sentencesInABlock + index)
                        let end = text.utf16.count
                        sentences.append([start, end])
                        if key == "ja" { readings.append(.ruby(start: end - 2, end: end, reading: "まほう")) }
                    }
                    return TaiyakuBookBlock(text: text, heading: block == 0, sentences: sentences, marks: readings)
                }
                return TaiyakuBookEdition(
                    label: book.editions[key]?.label ?? key,
                    language: key,
                    pageProgressionDirection: book.editions[key]?.pageProgressionDirection,
                    blocks: blocks,
                    documentStarts: [0]
                )
            }
            // Of several lengths, so that some sentences begin a line.
            let english = edition("en", between: " ") { "Sentence \($0)" + String(repeating: " of readable prose", count: 1 + $0 % 5) + "." }
            let japanese = edition("ja", between: japaneseSpace) { "これは\($0)番の" + String(repeating: "対応する文章と", count: 1 + $0 % 5) + "魔法" }
            let count = blockCount * sentencesInABlock
            let alignment = TaiyakuBookAlignment(
                to: "ja",
                links: (0..<blockCount).map { [$0, $0 + 1, $0, $0 + 1] },
                sentences: (0..<count - 1).map { [$0, $0 + 1, $0 + 1, $0 + 2] }
            )
            return (
                TaiyakuBookDocument(title: book.title, hub: book.hub, editions: ["en": english, "ja": japanese], alignments: [alignment]),
                editions
            )
        }

        /// What is lit in that book once `sentence` of `edition` is, as `litSentences` tells it. The first Japanese
        /// sentence has no match.
        private static func shiftedPair(_ edition: String, _ sentence: Int) -> Set<String> {
            if edition == "en" { return ["en:\(sentence)", "ja:\(sentence + 1)"] }
            return sentence == 0 ? ["ja:0"] : ["ja:\(sentence)", "en:\(sentence - 1)"]
        }

        /// Opens Compare editions with `edition` first, in paragraphs short enough for several to be on one page.
        private func openForNearMisses(
            _ edition: String,
            _ layout: BookLayoutMode,
            sentencesInABlock: Int = 3,
            width: Double = 1024
        ) async throws -> (PagedBook, UIWindow) {
            // With a space between Japanese sentences, so that there is one to tap in.
            let (book, editions) = makeShiftedBook(sentencesInABlock: sentencesInABlock, japaneseSpace: "\u{3000}")
            let reader = PagedBook(
                book, editions, .instant, edition: edition, comparedWith: edition == "en" ? "ja" : "en", layout: layout
            )
            let window = show(reader.controller, width: width)
            try await wait {
                reader.isReady && reader.controller.isDocumentReadyForTesting && (layout != .paged || reader.hasItsWidth)
            }
            return (reader, window)
        }

        /// The first answer of `search` that is not null, on the page on screen or one further on. `search` is the body
        /// of a JavaScript function, which has the helpers below. Its `paragraphs` are the edition's blocks of `tag`.
        private func find(
            _ search: String,
            of edition: String,
            tag: String = "p",
            _ layout: BookLayoutMode,
            in reader: PagedBook,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> [Double] {
            let script = """
            (function() {
              var paragraphs = Array.from(document.querySelectorAll('\(tag)[data-block][data-edition="\(edition)"]'));
              function paragraphAt(x, y) {
                var hit = document.elementFromPoint(x, y);
                return hit && hit.closest('p[data-block], h2[data-block]');
              }
              function sentenceAt(x, y) {
                var hit = document.elementFromPoint(x, y);
                var sentence = hit && hit.closest('[data-sentence]');
                return sentence ? Number(sentence.getAttribute('data-sentence')) : null;
              }
              function boxes(element) {
                return Array.from(element.getClientRects()).filter(function(box) {
                  return box.left >= 0 && box.right <= innerWidth && box.top < innerHeight && box.bottom > 0;
                });
              }
              function middle(rect) { return (rect.top + rect.bottom) / 2; }
              function isOnScreen(x, y) { return x > 0 && x < innerWidth && y > 0 && y < innerHeight; }
              \(search)
              return null;
            })()
            """
            for screen in 0..<12 {
                if screen > 0 {
                    if layout == .paged {
                        reader.swipe(toPage: screen)
                        _ = try await standing(of: reader)
                    } else {
                        _ = await reader.controller.evaluateBridgeJSForTesting("window.scrollBy(0, innerHeight * 0.8)")
                    }
                }
                if let found = await reader.controller.evaluateBridgeJSForTesting(script) as? [Double] {
                    return found
                }
            }
            return try #require(nil as [Double]?, "no such place", sourceLocation: sourceLocation)
        }

        /// What the web page says a tap at the point is on.
        private func tapAnswer(_ point: [Double], in reader: PagedBook) async throws -> [String: Any] {
            try #require(await reader.controller.evaluateBridgeJSForTesting(
                "window.__taiyakuBookBridge.handleTapAt(\(point[0]), \(point[1]), false)"
            ) as? [String: Any])
        }

        private func expectOneOfTheSentences(_ found: [Double], _ edition: String, in reader: PagedBook) async throws {
            let answer = try await tapAnswer(found, in: reader)
            #expect(answer["kind"] as? String == "sentence", "at \(found)")
            #expect(answer["edition"] as? String == edition, "at \(found)")
            let index = (answer["sentenceIndex"] as? NSNumber)?.doubleValue
            #expect(index == found[2] || index == found[3], "\(index ?? -1) at \(found)")
        }

        @Test(
            "A tap between two lines is for a sentence beside it",
            arguments: ["en", "ja"], [BookLayoutMode.paged, .scroll]
        )
        func tapBetweenTwoLinesIsForASentenceBesideIt(_ edition: String, _ layout: BookLayoutMode) async throws {
            let (reader, window) = try await openForNearMisses(edition, layout)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            // Down a column, a short stretch of the paragraph with a sentence right above it and right below it.
            let found = try await find(
                """
                for (var p of paragraphs) {
                  var lineHeight = parseFloat(getComputedStyle(p).lineHeight);
                  for (var box of boxes(p)) {
                    for (var share of [0.2, 0.35, 0.5, 0.7]) {
                      var x = box.left + box.width * share;
                      var above = null, gap = [];
                      for (var y = Math.max(0, box.top) + 0.5; y < Math.min(innerHeight, box.bottom); y += 1) {
                        var sentence = sentenceAt(x, y);
                        if (sentence !== null) {
                          if (above !== null && gap.length >= 2 && gap.length < lineHeight / 2) {
                            return [x, gap[Math.floor(gap.length / 2)], above, sentence];
                          }
                          above = sentence;
                          gap = [];
                        } else if (paragraphAt(x, y) === p) {
                          gap.push(y);
                        } else {
                          above = null;
                          gap = [];
                        }
                      }
                    }
                  }
                }
                """,
                of: edition, layout, in: reader
            )
            try await expectOneOfTheSentences(found, edition, in: reader)
        }

        @Test("A tap beside a reading is for a sentence beside it, in a heading as well", arguments: [BookLayoutMode.paged, .scroll])
        func tapBesideAReadingIsForASentenceBesideIt(_ layout: BookLayoutMode) async throws {
            let (reader, window) = try await openForNearMisses("ja", layout)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            // Level with a reading and clear of it, between two lines of text. The heading is the book's first block, so
            // it is looked for first.
            for tag in ["h2", "p"] {
                let found = try await find(
                    """
                    for (var p of paragraphs) {
                      for (var reading of p.querySelectorAll('rt')) {
                        var rect = reading.getClientRects()[0];
                        var y = middle(rect);
                        for (var box of boxes(p)) {
                          if (rect.left < box.left || rect.right > box.right) { continue; }
                          for (var x = box.left + 20; x < box.right - 20; x += 7) {
                            if (!isOnScreen(x, y) || paragraphAt(x, y) !== p || sentenceAt(x, y) !== null) { continue; }
                            var below = sentenceAt(x, rect.bottom + 12), above = sentenceAt(x, rect.top - 16);
                            if (below !== null && above !== null) { return [x, y, below, above]; }
                          }
                        }
                      }
                    }
                    """,
                    of: "ja", tag: tag, layout, in: reader
                )
                try await expectOneOfTheSentences(found, "ja", in: reader)
            }
        }

        @Test(
            "A tap just above a last line that ends short of it is for the line above",
            arguments: ["en", "ja"], [1024.0, 700.0]
        )
        func tapJustAboveAShortLastLineIsForTheLineAbove(_ edition: String, _ width: Double) async throws {
            let (reader, window) = try await openForNearMisses(edition, .paged, width: width)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            // Past the last line's end, between it and the line above, and nearer to the last one.
            let found = try await find(
                """
                for (var p of paragraphs) {
                  var pieces = Array.from(p.querySelectorAll('[data-sentence]')).flatMap(function(sentence) {
                    return Array.from(sentence.getClientRects()).map(function(rect) {
                      return { rect: rect, sentence: Number(sentence.getAttribute('data-sentence')) };
                    });
                  });
                  var last = pieces[pieces.length - 1].rect;
                  for (var x = last.right + 20; x < innerWidth; x += 7) {
                    var over = pieces.filter(function(piece) {
                      return piece.rect.left < x && x < piece.rect.right && piece.rect.bottom < last.top;
                    }).sort(function(one, other) { return other.rect.bottom - one.rect.bottom; })[0];
                    if (!over) { continue; }
                    var gap = last.top - over.rect.bottom;
                    var y = last.top - gap * 0.35;
                    var isLevelWithText = pieces.some(function(piece) {
                      return piece.rect.top <= y && y <= piece.rect.bottom && piece.rect.left < innerWidth && piece.rect.right > 0;
                    });
                    if (gap >= 1 && y - over.rect.bottom < parseFloat(getComputedStyle(p).lineHeight) / 2 && !isLevelWithText
                        && isOnScreen(x, y) && paragraphAt(x, y) === p && sentenceAt(x, y) === null) {
                      return [x, y, over.sentence, over.sentence];
                    }
                  }
                }
                """,
                of: edition, .paged, in: reader
            )
            try await expectOneOfTheSentences(found, edition, in: reader)
        }

        @Test(
            "A tap between two sentences on a line is for one of them",
            arguments: ["en", "ja"], [BookLayoutMode.paged, .scroll]
        )
        func tapBetweenTwoSentencesOnALineIsForOneOfThem(_ edition: String, _ layout: BookLayoutMode) async throws {
            let (reader, window) = try await openForNearMisses(edition, layout)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let found = try await find(
                """
                for (var p of paragraphs) {
                  var sentences = p.querySelectorAll('[data-sentence]');
                  for (var i = 0; i + 1 < sentences.length; i++) {
                    var ends = sentences[i].getClientRects();
                    var end = ends[ends.length - 1];
                    var start = sentences[i + 1].getClientRects()[0];
                    var x = (end.right + start.left) / 2, y = middle(end);
                    if (start.left - end.right > 2 && start.top < y && y < start.bottom && isOnScreen(x, y)
                        && paragraphAt(x, y) === p && sentenceAt(x, y) === null) {
                      return [x, y, Number(sentences[i].getAttribute('data-sentence')),
                              Number(sentences[i + 1].getAttribute('data-sentence'))];
                    }
                  }
                }
                """,
                of: edition, layout, in: reader
            )
            try await expectOneOfTheSentences(found, edition, in: reader)
        }

        @Test(
            "A tap past the end of a paragraph is off the text",
            arguments: ["en", "ja"], [BookLayoutMode.paged, .scroll]
        )
        func tapPastTheEndOfAParagraphIsOffTheText(_ edition: String, _ layout: BookLayoutMode) async throws {
            let lastLine = """
            for (var p of paragraphs) {
              var sentences = p.querySelectorAll('[data-sentence]');
              var rects = sentences[sentences.length - 1].getClientRects();
              var end = rects[rects.length - 1];
              var x = end.right + 12, y = middle(end);
              if (isOnScreen(x, y) && paragraphAt(x, y) === p) { return [x, y]; }
            }
            """
            let betweenParagraphs = """
            for (var p of paragraphs) {
              for (var box of boxes(p)) {
                var x = box.left + 20, y = box.bottom + 4;
                var hasOneBelow = paragraphs.some(function(next) {
                  return boxes(next).some(function(other) { return other.left === box.left && other.top > y; });
                });
                if (hasOneBelow && isOnScreen(x, y) && !paragraphAt(x, y)) { return [x, y]; }
              }
            }
            """
            let margin = """
            for (var p of paragraphs) {
              var rect = p.querySelector('[data-sentence]').getClientRects()[0];
              var x = 6, y = middle(rect);
              if (isOnScreen(rect.left, y) && !paragraphAt(x, y)) { return [x, y]; }
            }
            """
            // Level with a line of each edition, one on either side, which could pass for two sentences of one line.
            let betweenColumns = """
            for (var p of paragraphs) {
              var first = p.querySelector('[data-sentence]').getClientRects()[0];
              for (var box of boxes(p)) {
                // Just past this column, with the other edition's text level on the far side.
                var x = box.right + 12, y = middle(first);
                if (first.left >= box.left && first.right <= box.right && isOnScreen(x, y) && !paragraphAt(x, y)
                    && paragraphAt(x + 40, y) && paragraphAt(x + 40, y) !== p) {
                  return [x, y];
                }
              }
            }
            """
            for (name, search) in [
                ("last line", lastLine), ("between paragraphs", betweenParagraphs), ("margin", margin),
                ("between columns", betweenColumns),
            ] {
                let (reader, window) = try await openForNearMisses(edition, layout)
                defer {
                    reader.controller.cleanup()
                    window.isHidden = true
                }
                let found = try await find(search, of: edition, layout, in: reader)
                let answer = try await tapAnswer(found, in: reader)
                #expect(answer["kind"] as? String == "page", "\(name) at \(found)")
                #expect(answer["hasSelection"] as? Bool == false, "\(name) at \(found)")
            }
        }

        @Test("A tap past the end of a line is not for the text of the next page")
        func tapPastTheEndOfALineIsNotForTheNextPage() async throws {
            // Paragraphs longer than a page, so that one goes on beside its own lines.
            let (reader, window) = try await openForNearMisses("en", .paged, sentencesInABlock: Self.sentencesInAShiftedBlock)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            // Past the end of a line of a paragraph that has text at the same height on the next page.
            let found = try await find(
                """
                for (var p of paragraphs) {
                  var all = Array.from(p.getClientRects());
                  var here = boxes(p)[0];
                  var next = all.find(function(box) { return box.left >= innerWidth; });
                  if (!here || !next) { continue; }
                  var pieces = Array.from(p.querySelectorAll('[data-sentence]')).flatMap(function(sentence) {
                    return Array.from(sentence.getClientRects());
                  });
                  for (var piece of pieces) {
                    var y = middle(piece);
                    var level = pieces.filter(function(other) { return other.top < y && y < other.bottom; });
                    var end = Math.max.apply(null, level.filter(function(other) {
                      return other.left >= here.left && other.right <= here.right;
                    }).map(function(other) { return other.right; }));
                    var x = end + 6;
                    if (x < here.right && isOnScreen(x, y) && paragraphAt(x, y) === p && sentenceAt(x, y) === null
                        && level.some(function(other) { return other.left >= next.left; })) {
                      return [x, y];
                    }
                  }
                }
                """,
                of: "en", .paged, in: reader
            )
            let answer = try await tapAnswer(found, in: reader)
            #expect(answer["kind"] as? String == "page", "at \(found)")
        }

        /// Selects a few characters inside `sentence` of `edition`, `skipped` characters past the first that are on
        /// the page, and tells whether there is a selection then. A sentence that is not on the page is selected near
        /// its start.
        private func select(sentence: Int, of edition: String, past skipped: Int = 0, in reader: PagedBook) async -> Bool {
            await reader.controller.evaluateBridgeJSForTesting("""
            (function() {
              var element = document.querySelector('[data-edition="\(edition)"] [data-sentence="\(sentence)"]');
              var walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
              function isOnPage(text, start) {
                var range = new Range();
                range.setStart(text, start);
                range.setEnd(text, start + 1);
                var rect = range.getBoundingClientRect();
                return rect.left >= 0 && rect.right <= window.innerWidth && rect.top >= 0 && rect.bottom <= window.innerHeight;
              }
              function choose(text, start) {
                window.getSelection().setBaseAndExtent(text, start + \(skipped), text, start + \(skipped) + 4);
                return !window.getSelection().isCollapsed;
              }
              var first = walker.nextNode();
              for (var text = first; text; text = walker.nextNode()) {
                for (var start = 2; start + 6 < text.length; start++) {
                  if (isOnPage(text, start)) { return choose(text, start); }
                }
              }
              return choose(first, 2);
            })()
            """) as? Bool ?? false
        }

        /// The middle of the first element on the page that `selector` finds, in shares of the page's size.
        private func place(of selector: String, in reader: PagedBook) async -> CGPoint? {
            let place = await reader.controller.evaluateBridgeJSForTesting("""
            (function() {
              var found = document.querySelectorAll('\(selector)');
              for (var i = 0; i < found.length; i++) {
                var rect = found[i].getClientRects()[0];
                var x = (rect.left + rect.width / 2) / window.innerWidth;
                var y = (rect.top + rect.height / 2) / window.innerHeight;
                if (x > 0 && x < 1 && y > 0 && y < 1) { return [x, y]; }
              }
              return null;
            })()
            """) as? [Double]
            return place.map { CGPoint(x: $0[0], y: $0[1]) }
        }

        /// Has WebKit select the first word of one of `sentences`: of the first whose selection it starts in the
        /// sentence before, which it does where a sentence begins a line or follows a hidden reading. The answer is
        /// that sentence, nil when there is none.
        private func selectAFirstWord(of sentences: Range<Int>, of edition: String, in reader: PagedBook) async -> Int? {
            let sentence = await reader.controller.evaluateBridgeJSForTesting("""
            (function() {
              var selection = window.getSelection();
              for (var index = \(sentences.lowerBound); index < \(sentences.upperBound); index++) {
                var element = document.querySelector('[data-edition="\(edition)"] [data-sentence="' + index + '"]');
                selection.collapse(document.createTreeWalker(element, NodeFilter.SHOW_TEXT).nextNode(), 0);
                selection.modify('extend', 'forward', 'word');
                var before = selection.getRangeAt(0).startContainer.parentElement.closest('[data-sentence]');
                var isBefore = before && Number(before.getAttribute('data-sentence')) === index - 1;
                if (isBefore && element.textContent.startsWith(String(selection))) { return index; }
              }
              return null;
            })()
            """) as? NSNumber
            return sentence?.intValue
        }

        /// Every lit sentence in the web page, as `edition:sentence`.
        private func litSentences(in reader: PagedBook) async -> Set<String>? {
            (await reader.controller.evaluateBridgeJSForTesting("""
            Array.from(document.querySelectorAll('[data-lit]')).map(function(lit) {
              return lit.closest('[data-edition]').getAttribute('data-edition') + ':' + lit.getAttribute('data-sentence');
            })
            """) as? [String]).map(Set.init)
        }

        @Test(
            "Highlight match lights the selected sentence and its match, and drops the selection",
            arguments: [
                ("en", 1024.0, false), ("en", 1024.0, true), ("ja", 1024.0, false), ("ja", 1024.0, true),
                ("en", 700.0, false), ("ja", 700.0, false),
            ]
        )
        func highlightMatchLightsTheSelectedPair(
            _ edition: String,
            _ width: Double,
            _ byItsFirstWord: Bool
        ) async throws {
            let (book, editions) = makeShiftedBook()
            let reader = PagedBook(book, editions, .instant, furigana: !byItsFirstWord, comparedWith: "ja")
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            if width != 1024 {
                window.frame.size.width = width
                window.layoutIfNeeded()
                _ = try await standing(of: reader)
            }
            // In the block that the page begins in, past its first sentence, which has none before it there.
            let first = try await open(reader, atPage: 8) * Self.sentencesInAShiftedBlock + 1
            let sentence: Int
            if byItsFirstWord {
                let others = first..<(first + Self.sentencesInAShiftedBlock - 1)
                sentence = try #require(await selectAFirstWord(of: others, of: edition, in: reader))
            } else {
                sentence = first
                try #require(await select(sentence: sentence, of: edition, in: reader))
            }

            reader.controller.highlightSelectedMatchForTesting()

            try await wait { reader.controller.currentSnapshot.hasHighlightedSentencePair }
            #expect(await litSentences(in: reader) == Self.shiftedPair(edition, sentence))
            #expect(await reader.number("window.getSelection().rangeCount") == 0)
            #expect(reader.page == 8)
            #expect(reader.standsAtItsPage)
        }

        /// Lights `sentence` of `edition`, with its match when the book is compared, through the menu's item.
        private func light(sentence: Int, of edition: String = "en", in reader: PagedBook) async throws {
            try #require(await select(sentence: sentence, of: edition, in: reader))
            reader.controller.highlightSelectedMatchForTesting()
            try await wait { reader.controller.currentSnapshot.hasHighlightedSentencePair }
        }

        /// Returns once the web page has answered what a tap before this call asked it, and the reader has acted on it.
        private func tapIsAnswered(in reader: PagedBook) async {
            _ = await reader.number("0")
        }

        /// Opens `reader` at page 3, far enough from the swipe there for a tap not to be taken for a part of it. The
        /// answer is the block that the page begins in.
        private func openForTaps(_ reader: PagedBook) async throws -> Int {
            let block = try await open(reader, atPage: 3)
            try await Task.sleep(for: .milliseconds(300))
            return block
        }

        /// Opens `reader` and lights the block that page 3 begins in, as a followed link lights where it lands, which
        /// starts no highlight match mode. The answer is the page that the landing is on.
        private func lightALanding(in reader: PagedBook) async throws -> Int {
            reader.controller.navigateToBlock(try await open(reader, atPage: 3), highlight: true)
            try await wait { reader.controller.currentSnapshot.hasHighlightedSentencePair }
            _ = try await standing(of: reader)
            // Far enough from the swipe for a tap not to be taken for a part of it.
            try await Task.sleep(for: .milliseconds(300))
            return reader.page
        }

        /// Opens a book of `makeShiftedBook` in Compare editions, English first, and starts the highlight match mode there.
        private func openInTheMode(
            width: Double = 1024,
            _ layout: BookLayoutMode = .paged,
            _ sample: (TaiyakuBookDocument, [Edition])? = nil,
            isOffline: Bool = false
        ) async throws -> (PagedBook, UIWindow) {
            let (book, editions) = sample ?? makeShiftedBook()
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja", layout: layout, isOffline: isOffline)
            let window = show(reader.controller, width: width)
            var block = 0
            if layout == .paged {
                block = try await openForTaps(reader)
            } else {
                try await wait { reader.isReady && reader.controller.isDocumentReadyForTesting }
            }
            try await light(sentence: block * Self.sentencesInAShiftedBlock + 1, in: reader)
            return (reader, window)
        }

        private typealias SentenceOnPage = (edition: String, index: Int, height: CGFloat)

        /// A sentence that is not lit at `share` of the page's width, of any edition unless `edition` names one, and a
        /// height in shares of the page's at which it is. Nil when the page has none.
        private func unlitSentence(at share: Double, of edition: String? = nil, in reader: PagedBook) async -> SentenceOnPage? {
            let isWanted = edition.map { "=== '\($0)'" } ?? "!== null"
            let found = await reader.controller.evaluateBridgeJSForTesting("""
            (function() {
              for (var height = 0.15; height < 0.85; height += 0.005) {
                var hit = document.elementFromPoint(innerWidth * \(share), innerHeight * height);
                var sentence = hit && hit.closest('[data-sentence]');
                var edition = sentence && sentence.closest('[data-edition]').getAttribute('data-edition');
                if (sentence && !sentence.hasAttribute('data-lit') && edition \(isWanted)) {
                  return [edition === 'en' ? 1 : 0, Number(sentence.getAttribute('data-sentence')), height];
                }
              }
              return null;
            })()
            """) as? [Double]
            return found.map { ($0[0] == 1 ? "en" : "ja", Int($0[1]), CGFloat($0[2])) }
        }

        private func sentence(
            at share: Double,
            of edition: String? = nil,
            in reader: PagedBook,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> SentenceOnPage {
            try #require(
                await unlitSentence(at: share, of: edition, in: reader),
                "no sentence at \(share)",
                sourceLocation: sourceLocation
            )
        }

        /// Taps a sentence that is not lit yet, at `share` of the page's width, and expects it to be lit with its match
        /// and nothing else.
        private func expectATapLightsASentence(
            at share: Double,
            of edition: String? = nil,
            in reader: PagedBook,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> Set<String> {
            let found = try await sentence(at: share, of: edition, in: reader, sourceLocation: sourceLocation)
            let pair = Self.shiftedPair(found.edition, found.index)
            let page = reader.page
            reader.tap(at: share, height: found.height)
            await tapIsAnswered(in: reader)
            let lit = await litSentences(in: reader)
            #expect(lit == pair, "at \(share)", sourceLocation: sourceLocation)
            #expect(reader.controller.currentSnapshot.hasHighlightedSentencePair, "at \(share)", sourceLocation: sourceLocation)
            #expect(reader.page == page, "at \(share)", sourceLocation: sourceLocation)
            return pair
        }

        /// The same for a sentence of `edition`, on the next page that has one, or as far down a scrolling book: where the
        /// editions are stacked, a long paragraph of the other one can fill the screen.
        private func expectATapLightsASentence(
            of edition: String,
            in reader: PagedBook,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            for _ in 0..<8 {
                for share in [0.3, 0.7] where await unlitSentence(at: share, of: edition, in: reader) != nil {
                    _ = try await expectATapLightsASentence(at: share, of: edition, in: reader, sourceLocation: sourceLocation)
                    return
                }
                if reader.controller.preferences.layoutMode == .paged {
                    reader.controller.turnToNextPage()
                } else {
                    // By hand: a step is animated, and a scroll view animates nothing in the window of a test. Less than
                    // the part of the screen that is searched, so that nothing is passed over.
                    let scrollView = try #require(reader.web, sourceLocation: sourceLocation).scrollView
                    reader.beginDrag()
                    scrollView.contentOffset.y += scrollView.bounds.height * 0.6
                }
                try await settle(reader, sourceLocation: sourceLocation)
            }
            Issue.record("no sentence of \(edition)", sourceLocation: sourceLocation)
        }

        /// Returns once the reader is ready and its page, or its offset in scroll layout, is at rest.
        private func settle(_ reader: PagedBook, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await wait(sourceLocation: sourceLocation) { reader.controller.isDocumentReadyForTesting }
            if reader.controller.preferences.layoutMode == .paged {
                _ = try await standing(of: reader, sourceLocation: sourceLocation)
            } else {
                // Longer than the reader leaves a scroll before it reads the place.
                try await Task.sleep(for: .milliseconds(500))
            }
        }

        /// A sentence, with where the pages have put it.
        private struct LaidSentence {
            let edition: String
            let index: Int
            /// The pages that it has boxes on, counted from the one on screen.
            let pages: Set<Int>
            /// A point of its text on the page on screen, in shares of the page's size.
            let point: CGPoint?

            var key: String { "\(edition):\(index)" }
        }

        /// Every sentence of the book, by `edition:sentence`.
        private func laidSentences(in reader: PagedBook) async throws -> [String: LaidSentence] {
            let found = try #require(await reader.controller.evaluateBridgeJSForTesting("""
            (function() {
              var found = {};
              document.querySelectorAll('[data-edition] [data-sentence]').forEach(function(element) {
                var edition = element.closest('[data-edition]').getAttribute('data-edition');
                var key = edition + ':' + element.getAttribute('data-sentence');
                var laid = found[key] || (found[key] = { pages: [], point: [] });
                Array.from(element.getClientRects()).forEach(function(box) {
                  if (box.width <= 0) { return; }
                  var x = (box.left + box.right) / 2, y = (box.top + box.bottom) / 2;
                  var page = Math.floor(x / innerWidth);
                  if (laid.pages.indexOf(page) < 0) { laid.pages.push(page); }
                  var hit = document.elementFromPoint(x, y);
                  if (!laid.point.length && hit && hit.closest('[data-sentence]') === element) {
                    laid.point = [x / innerWidth, y / innerHeight];
                  }
                });
              });
              return found;
            })()
            """) as? [String: [String: [Double]]])
            var sentences: [String: LaidSentence] = [:]
            for (key, laid) in found {
                let parts = key.split(separator: ":")
                let point = laid["point"] ?? []
                sentences[key] = LaidSentence(
                    edition: String(parts[0]),
                    index: try #require(Int(parts[1])),
                    pages: Set((laid["pages"] ?? []).map { Int($0) }),
                    point: point.count == 2 ? CGPoint(x: point[0], y: point[1]) : nil
                )
            }
            return sentences
        }

        /// A sentence, with text to tap, for which `holds` is true on the first page that has one, looking from the page
        /// on screen through the whole book. The reader is left at that page.
        private func laidSentence(
            in reader: PagedBook,
            sourceLocation: SourceLocation = #_sourceLocation,
            where holds: (LaidSentence, [String: LaidSentence]) -> Bool
        ) async throws -> LaidSentence {
            let start = reader.page
            let pageCount = reader.controller.currentSnapshot.pageCount
            // Every page of the book, from the one on screen on.
            for step in 0..<pageCount {
                if step > 0 {
                    reader.swipe(toPage: (start + step) % pageCount)
                    _ = try await standing(of: reader, sourceLocation: sourceLocation)
                    // Far enough from the swipe for a tap not to be taken for a part of it.
                    try await Task.sleep(for: .milliseconds(300))
                }
                let laid = try await laidSentences(in: reader)
                let found = laid.values
                    .filter { $0.point != nil && holds($0, laid) }
                    .min { ($0.edition, $0.index) < ($1.edition, $1.index) }
                if let found { return found }
            }
            return try #require(nil as LaidSentence?, "no such sentence", sourceLocation: sourceLocation)
        }

        /// The lit sentences that have a box on the page on screen, as `edition:sentence`.
        private func litSentencesOnScreen(in reader: PagedBook) async throws -> Set<String> {
            let onScreen = try await laidSentences(in: reader).values.filter { $0.pages.contains(0) }.map(\.key)
            return try #require(await litSentences(in: reader)).intersection(onScreen)
        }

        @Test("Highlight match starts the mode, and a choice with no text selected does not")
        func highlightMatchStartsTheMode() async throws {
            let (book, editions) = makeShiftedBook()
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja")
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let block = try await openForTaps(reader)

            reader.controller.highlightSelectedMatchForTesting()
            await tapIsAnswered(in: reader)
            #expect(!reader.controller.currentSnapshot.isHighlightMatchModeOn)
            #expect(!reader.controller.currentSnapshot.hasHighlightedSentencePair)

            try await light(sentence: block * Self.sentencesInAShiftedBlock + 1, in: reader)
            #expect(reader.controller.currentSnapshot.isHighlightMatchModeOn)
        }

        @Test(
            "In the mode a tap on a sentence at the page's edge lights it and its match, and turns nothing",
            arguments: [1024.0, 700.0], [BookLayoutMode.paged, .scroll]
        )
        func modeLightsASentenceAtTheEdge(_ width: Double, _ layout: BookLayoutMode) async throws {
            let (reader, window) = try await openInTheMode(width: width, layout)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let scrollView = try #require(reader.web).scrollView
            var toggles = 0
            reader.controller.onToggleHUD = { toggles += 1 }

            for share in [0.9, 0.055] {
                // Where the editions are stacked, the companion is set in from the left edge, and a page can hold
                // nothing else.
                for _ in 0..<4 where layout == .paged {
                    guard await unlitSentence(at: share, in: reader) == nil else { break }
                    reader.swipe(toPage: reader.page + 1)
                    _ = try await standing(of: reader)
                    // Far enough from the swipe for a tap not to be taken for a part of it.
                    try await Task.sleep(for: .milliseconds(300))
                }
                let place = scrollView.contentOffset
                _ = try await expectATapLightsASentence(at: share, in: reader)
                #expect(scrollView.contentOffset == place, "at \(share)")
                #expect(reader.controller.currentSnapshot.isHighlightMatchModeOn, "at \(share)")
            }
            #expect(toggles == 0)
        }

        @Test("In the mode a match on the next page is lit there", arguments: [1024.0, 700.0])
        func aMatchOnTheNextPageIsLitThere(_ width: Double) async throws {
            let (reader, window) = try await openInTheMode(width: width)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            func match(of sentence: LaidSentence) -> String? {
                Self.shiftedPair(sentence.edition, sentence.index).first { $0 != sentence.key }
            }
            let tapped = try await laidSentence(in: reader) { sentence, all in
                sentence.pages == [0] && match(of: sentence).flatMap { all[$0] }?.pages == [1]
            }
            let matched = try #require(match(of: tapped))
            let point = try #require(tapped.point)
            let page = reader.page
            // A tap that does nothing must not pass.
            try #require(await litSentences(in: reader) != Self.shiftedPair(tapped.edition, tapped.index))

            reader.tap(at: point.x, height: point.y)
            await tapIsAnswered(in: reader)

            #expect(await litSentences(in: reader) == Self.shiftedPair(tapped.edition, tapped.index))
            #expect(reader.page == page)

            reader.swipe(toPage: page + 1)
            _ = try await standing(of: reader)
            #expect(try await litSentencesOnScreen(in: reader).contains(matched))

            reader.swipe(toPage: page)
            _ = try await standing(of: reader)
            #expect(try await litSentencesOnScreen(in: reader).contains(tapped.key))
        }

        @Test("In the mode a sentence over two pages is lit on both, from either", arguments: [1024.0, 700.0])
        func aSentenceOverTwoPagesLightsOnBoth(_ width: Double) async throws {
            var first: (page: Int, key: String)?
            for isOnTheSecondPage in [false, true] {
                let (reader, window) = try await openInTheMode(width: width)
                defer {
                    reader.controller.cleanup()
                    window.isHidden = true
                }
                if let first {
                    reader.swipe(toPage: first.page + 1)
                    _ = try await standing(of: reader)
                    // Far enough from the swipe for a tap not to be taken for a part of it.
                    try await Task.sleep(for: .milliseconds(300))
                }
                let tapped = try await laidSentence(in: reader) { sentence, _ in
                    if let first { return sentence.key == first.key }
                    return sentence.pages == [0, 1]
                }
                let point = try #require(tapped.point)
                let pages = first ?? (page: reader.page, key: tapped.key)
                first = pages
                let page = pages.page + (isOnTheSecondPage ? 1 : 0)
                try #require(reader.page == page)
                let pair = Self.shiftedPair(tapped.edition, tapped.index)
                // A tap that does nothing must not pass.
                try #require(await litSentences(in: reader) != pair)

                reader.tap(at: point.x, height: point.y)
                await tapIsAnswered(in: reader)

                #expect(await litSentences(in: reader) == pair)
                #expect(try await litSentencesOnScreen(in: reader).contains(tapped.key))
                #expect(reader.page == page)

                reader.swipe(toPage: isOnTheSecondPage ? pages.page : pages.page + 1)
                _ = try await standing(of: reader)
                #expect(await litSentences(in: reader) == pair)
                #expect(try await litSentencesOnScreen(in: reader).contains(tapped.key))
            }
        }

        @Test("In the mode a tap on a sentence without a match lights it alone")
        func modeLightsASentenceWithoutAMatchAlone() async throws {
            let (reader, window) = try await openInTheMode()
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            reader.controller.navigateToBlock(0)
            _ = try await standing(of: reader)
            let first = try #require(await place(of: "[data-edition=\"ja\"] [data-sentence=\"0\"]", in: reader))

            reader.tap(at: first.x, height: first.y)
            await tapIsAnswered(in: reader)

            #expect(await litSentences(in: reader) == Self.shiftedPair("ja", 0))
            #expect(reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(reader.controller.currentSnapshot.isHighlightMatchModeOn)
        }

        @Test("In the mode a tap on a sentence closes an open menu, and lights it beside an open panel", arguments: [1024.0, 700.0])
        func modeLeavesSentencesToTheOpenMenu(_ width: Double) async throws {
            let (reader, window) = try await openInTheMode(width: width)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let controller = reader.controller
            var toggles = 0
            controller.onToggleHUD = { toggles += 1 }
            let lit = await litSentences(in: reader)
            let page = reader.page
            controller.setSystemChromeVisible(true)
            controller.isMenuOpen = true

            reader.tap(at: 0.4, height: try await sentence(at: 0.4, in: reader).height)
            await tapIsAnswered(in: reader)
            #expect(toggles == 1)
            #expect(await litSentences(in: reader) == lit)
            #expect(reader.page == page)
            #expect(controller.currentSnapshot.isHighlightMatchModeOn)

            reader.tap(at: 0.9, height: try await sentence(at: 0.9, in: reader).height)
            await tapIsAnswered(in: reader)
            #expect(toggles == 2)
            #expect(reader.page == page)
            #expect(await litSentences(in: reader) == lit)
            #expect(controller.currentSnapshot.isHighlightMatchModeOn)

            // As with the menu closed over a docked search panel.
            controller.isMenuOpen = false
            _ = try await expectATapLightsASentence(at: 0.4, in: reader)
            #expect(toggles == 2)
        }

        @Test("In the mode Highlight match moves the light to another sentence")
        func highlightMatchInTheModeMovesTheLight() async throws {
            let (reader, window) = try await openInTheMode()
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let other = try await sentence(at: 0.9, in: reader)
            try #require(await select(sentence: other.index, of: other.edition, in: reader))

            reader.controller.highlightSelectedMatchForTesting()
            await tapIsAnswered(in: reader)

            #expect(await litSentences(in: reader) == Self.shiftedPair(other.edition, other.index))
            #expect(reader.controller.currentSnapshot.isHighlightMatchModeOn)
        }

        @Test("The mode outlasts page turns, jumps, text settings, a change of width and a swap of editions")
        func modeOutlastsTurnsJumpsAndSwaps() async throws {
            let (reader, window) = try await openInTheMode()
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let controller = reader.controller
            func expectTheModeOn(after change: String, sourceLocation: SourceLocation = #_sourceLocation) {
                #expect(controller.currentSnapshot.isHighlightMatchModeOn, "after \(change)", sourceLocation: sourceLocation)
            }

            let page = reader.page
            let opening = try #require(await litSentences(in: reader))
            try #require(!opening.isEmpty)
            reader.tap(at: 0.995)
            await tapIsAnswered(in: reader)
            #expect(reader.page == page)
            #expect(await litSentences(in: reader) == opening)
            #expect(controller.currentSnapshot.hasHighlightedSentencePair)
            expectTheModeOn(after: "a tap in the margin")

            _ = try await standing(of: reader)
            let pair = try await expectATapLightsASentence(at: 0.9, in: reader)
            var toggles = 0
            controller.onToggleHUD = { toggles += 1 }
            // Between the two columns.
            reader.tap(at: 0.5)
            await tapIsAnswered(in: reader)
            #expect(toggles == 1)
            #expect(await litSentences(in: reader) == pair)

            reader.swipe(toPage: reader.page + 1)
            #expect(await litSentences(in: reader) == pair)
            expectTheModeOn(after: "a swipe")

            controller.navigateToBlock(9)
            _ = try await standing(of: reader)
            #expect(await litSentences(in: reader) == pair)
            #expect(controller.currentSnapshot.hasHighlightedSentencePair)
            expectTheModeOn(after: "a jump")

            _ = try await expectATapLightsASentence(at: 0.9, in: reader)
            let loads = controller.documentLoadCount
            controller.swapEditions()
            try await settle(reader)
            #expect(controller.currentSnapshot.activeEditionKey == "ja")
            #expect(controller.documentLoadCount == loads)
            #expect(await litSentences(in: reader) == [])
            #expect(!controller.currentSnapshot.hasHighlightedSentencePair)
            expectTheModeOn(after: "a swap")
            _ = try await expectATapLightsASentence(at: 0.9, in: reader)

            var larger = controller.preferences
            larger.fontSize = 40
            controller.applyPreferences(larger)
            _ = try await standing(of: reader)
            expectTheModeOn(after: "a larger font")

            window.frame.size.width = 700
            window.layoutIfNeeded()
            _ = try await standing(of: reader)
            expectTheModeOn(after: "a narrower window")
        }

        @Test(
            "A swap in the mode puts the light out and loads nothing, and a tap on a sentence of either edition lights its pair",
            arguments: [1024.0, 700.0], [BookLayoutMode.paged, .scroll]
        )
        func modeLightsPairsAfterASwapAndASwapBack(_ width: Double, _ layout: BookLayoutMode) async throws {
            let (reader, window) = try await openInTheMode(width: width, layout)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let controller = reader.controller
            let loads = controller.documentLoadCount

            for first in ["ja", "en"] {
                try #require(await litSentences(in: reader)?.isEmpty == false)
                controller.swapEditions()
                #expect(!controller.currentSnapshot.hasHighlightedSentencePair)
                try await settle(reader)

                #expect(controller.currentSnapshot.activeEditionKey == first)
                #expect(controller.documentLoadCount == loads)
                #expect(controller.currentSnapshot.isHighlightMatchModeOn, "with \(first) first")
                #expect(!controller.currentSnapshot.hasHighlightedSentencePair, "with \(first) first")
                #expect(await litSentences(in: reader) == [], "with \(first) first")
                for edition in ["en", "ja"] {
                    try await expectATapLightsASentence(of: edition, in: reader)
                }
            }
        }

        @Test("Taps while a swap is under way light and open nothing, and the next one lights a pair")
        func modeDropsTapsDuringASwap() async throws {
            let (reader, window) = try await openInTheMode()
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let controller = reader.controller
            var toggles = 0
            controller.onToggleHUD = { toggles += 1 }
            let page = reader.page
            let height = try await sentence(at: 0.9, in: reader).height
            var wasReady: Bool?
            try await controller.during("putFirst") {
                wasReady = controller.isDocumentReadyForTesting
                // Between the two columns and on a sentence. A tap in the margin does nothing in the mode at any time.
                reader.tap(at: 0.5)
                reader.tap(at: 0.9, height: height)
            }

            controller.swapEditions()
            try await wait { wasReady != nil }
            try await settle(reader)

            #expect(wasReady == false, "the exchange was over")
            #expect(await litSentences(in: reader) == [])
            #expect(!controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(reader.page == page)
            #expect(toggles == 0)
            #expect(controller.currentSnapshot.isHighlightMatchModeOn)
            _ = try await expectATapLightsASentence(at: 0.9, in: reader)
        }

        @Test("A swap that has to load the book after all leaves the mode on and nothing lit")
        func modeOutlastsASwapThatFails() async throws {
            let (reader, window) = try await openInTheMode()
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let controller = reader.controller
            let loads = controller.documentLoadCount
            try await controller.breakOff("putFirst")

            controller.swapEditions()
            try await settle(reader)

            #expect(controller.documentLoadCount == loads + 1)
            #expect(controller.currentSnapshot.activeEditionKey == "ja")
            #expect(controller.currentSnapshot.isHighlightMatchModeOn)
            #expect(!controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader) == [])
            _ = try await expectATapLightsASentence(at: 0.9, in: reader)
        }

        @Test("In the mode a jump, the way back and the slider keep the pair lit", arguments: [1024.0, 700.0])
        func jumpsInTheModeKeepTheLight(_ width: Double) async throws {
            let (reader, window) = try await openInTheMode(width: width)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let controller = reader.controller
            var pair = try #require(await litSentences(in: reader))
            try #require(!pair.isEmpty)
            func expectThePairLit(after change: String, sourceLocation: SourceLocation = #_sourceLocation) async {
                let lit = await litSentences(in: reader)
                #expect(lit == pair, "after \(change)", sourceLocation: sourceLocation)
                #expect(
                    controller.currentSnapshot.hasHighlightedSentencePair,
                    "after \(change)",
                    sourceLocation: sourceLocation
                )
            }
            // Side by side, the way back has to end on the page that was left, with the pair lit there on screen again. That
            // page has to begin inside a paragraph, or a way back to the paragraph's start would end on it too.
            var seen: Set<String> = []
            if width == 1024 {
                while try #require(await reader.firstCharacter()).offset == 0 {
                    try #require(reader.page + 1 < controller.currentSnapshot.pageCount)
                    reader.swipe(toPage: reader.page + 1)
                    _ = try await standing(of: reader)
                    // Far enough from the swipe for a tap not to be taken for a part of it.
                    try await Task.sleep(for: .milliseconds(300))
                }
                pair = try await expectATapLightsASentence(at: 0.4, in: reader)
                seen = try await litSentencesOnScreen(in: reader)
                try #require(!seen.isEmpty)
            }
            let start = reader.page

            controller.navigateToBlock(9, recordBackStack: true)
            _ = try await standing(of: reader)
            try #require(reader.page != start)
            await expectThePairLit(after: "a jump")

            let jumped = reader.page
            controller.navigateBack()
            _ = try await standing(of: reader)
            try #require(reader.page != jumped)
            await expectThePairLit(after: "the way back")
            // Stacked, a page can hold the companion's text alone. The place kept for it is in the active edition's next
            // paragraph, on a later page, so the way back need not end on the page that was left.
            if width == 1024 {
                #expect(reader.page == start)
                #expect(try await litSentencesOnScreen(in: reader) == seen)
            }

            let back = reader.page
            controller.scrubToBookProgress(0.8)
            try await wait { reader.page != back }
            _ = try await standing(of: reader)
            await expectThePairLit(after: "the slider")
        }

        @Test("In the mode a followed link moves the light to where it lands", arguments: [1024.0, 700.0])
        func aFollowedLinkInTheModeMovesTheLight(_ width: Double) async throws {
            let (reader, window) = try await openInTheMode(width: width)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let landing = Self.shiftedPair("en", 9 * Self.sentencesInAShiftedBlock)
            try #require(await litSentences(in: reader) != landing)

            reader.controller.navigateToBlock(9, recordBackStack: true, highlight: true)
            _ = try await standing(of: reader)
            #expect(await litSentences(in: reader) == landing)
            #expect(reader.controller.currentSnapshot.hasHighlightedSentencePair)

            reader.controller.navigateBack()
            _ = try await standing(of: reader)
            #expect(await litSentences(in: reader) == landing)
            #expect(reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(reader.controller.currentSnapshot.isHighlightMatchModeOn)
        }

        @Test("In the mode a followed link with nothing to light where it lands leaves no pair lit")
        func aLandingWithNothingToLightPutsThePairOut() async throws {
            let (whole, editions) = makeShiftedBook()
            let target = 9
            let english = try #require(whole.editions["en"])
            var blocks = english.blocks
            blocks[target] = TaiyakuBookBlock(text: blocks[target].text, heading: false, sentences: [])
            let bare = TaiyakuBookEdition(
                label: english.label,
                language: english.language,
                pageProgressionDirection: english.pageProgressionDirection,
                blocks: blocks,
                documentStarts: english.documentStarts
            )
            let book = TaiyakuBookDocument(
                title: whole.title,
                hub: whole.hub,
                editions: whole.editions.merging(["en": bare]) { $1 },
                alignments: whole.alignments
            )
            let (reader, window) = try await openInTheMode(.paged, (book, editions))
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try #require(await litSentences(in: reader)?.isEmpty == false)

            reader.controller.navigateToBlock(target, recordBackStack: true, highlight: true)
            _ = try await standing(of: reader)

            #expect(await litSentences(in: reader) == [])
            #expect(!reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(reader.controller.currentSnapshot.isHighlightMatchModeOn)
        }

        @Test("In the mode a tap at the edge of the last page asks for no volume, and a pull past it does", arguments: [1024.0, 700.0])
        func anEdgeTapOnTheLastPageInTheModeAsksForNothing(_ width: Double) async throws {
            let (reader, window) = try await openInTheMode(width: width)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let lastPage = reader.controller.currentSnapshot.pageCount - 1
            reader.swipe(toPage: lastPage)
            _ = try await standing(of: reader)
            // Long enough for a tap not to be taken for a part of that swipe.
            try await Task.sleep(for: .milliseconds(300))
            try #require(reader.page == lastPage)
            let pair = try #require(await litSentences(in: reader))
            try #require(!pair.isEmpty)

            reader.tap(at: 0.995)
            await tapIsAnswered(in: reader)
            #expect(reader.boundaryReports == 0)
            #expect(reader.page == lastPage)
            #expect(await litSentences(in: reader) == pair)

            reader.pull(pastBy: 0.11)
            #expect(reader.boundaries.map(\.direction) == [.next])
            #expect(reader.boundaries.map(\.interaction) == [.swipe])
            // Long enough for a tap not to be taken for a part of that pull.
            try await Task.sleep(for: .milliseconds(300))

            reader.controller.endHighlightMatchMode()
            reader.tap(at: 0.995)
            await tapIsAnswered(in: reader)
            #expect(reader.boundaries.map(\.direction) == [.next, .next])
            #expect(reader.boundaries.map(\.interaction) == [.swipe, .tap])
        }

        @Test("The mode outlasts a link followed into the other edition")
        func modeOutlastsALinkIntoTheOtherEdition() async throws {
            let (aligned, editions) = makeShiftedBook()
            let alignment = aligned.alignments[0]
            // A link to a block with no match is followed into its own edition, which loads a document.
            let target = 9
            let book = TaiyakuBookDocument(title: aligned.title, hub: aligned.hub, editions: aligned.editions, alignments: [
                TaiyakuBookAlignment(
                    to: alignment.to,
                    links: alignment.links.filter { $0[2] != target },
                    sentences: alignment.sentences
                ),
            ])
            let (reader, window) = try await openInTheMode(.paged, (book, editions))
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let loads = reader.controller.documentLoadCount

            reader.controller.routeTapPayloadForTesting(
                ["kind": "link", "edition": "ja", "block": target, "isNote": false],
                at: CGPoint(x: 300, y: 200),
                timestampMs: 1_000
            )
            try #require(reader.controller.documentLoadCount == loads + 1)
            try await wait { reader.controller.isDocumentReadyForTesting }
            _ = try await standing(of: reader)

            #expect(reader.controller.currentSnapshot.activeEditionKey == "ja")
            #expect(reader.controller.currentSnapshot.isHighlightMatchModeOn)
            #expect(await litSentences(in: reader) == Self.shiftedPair("ja", target * Self.sentencesInAShiftedBlock))
            _ = try await expectATapLightsASentence(at: 0.9, in: reader)
        }

        /// Every way that the mode ends while the book stays open.
        enum ModeEnd: CaseIterable {
            case call, oneEdition, interlinear, searchHit, searchHitInTheOtherEdition
        }

        private func searchHit(in edition: String) -> TaiyakuBookSearchHit {
            TaiyakuBookSearchHit(
                id: "\(edition):5:0:4",
                editionKey: edition,
                blockIndex: 5,
                utf16Start: 0,
                utf16End: 4,
                excerpt: "",
                matchRangeInExcerpt: 0..<0
            )
        }

        private func endTheMode(by end: ModeEnd, in controller: TaiyakuBookReaderViewController) {
            switch end {
            case .call:
                controller.endHighlightMatchMode()
            case .oneEdition:
                controller.setEditionViewMode(.oneEdition)
            case .interlinear:
                var interlinear = controller.preferences
                interlinear.editionViewMode = .interlinear
                controller.applyPreferences(interlinear)
            case .searchHit:
                controller.navigateToSearchHit(searchHit(in: "en"))
            case .searchHitInTheOtherEdition:
                controller.navigateToSearchHit(searchHit(in: "ja"))
            }
        }

        @Test("The mode ends with a call, with Compare editions and with a search result, and the light goes out", arguments: ModeEnd.allCases)
        func modeEndsWhereItShould(_ end: ModeEnd) async throws {
            let (reader, window) = try await openInTheMode()
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let controller = reader.controller
            #expect(controller.currentSnapshot.isHighlightMatchModeOn)
            let loads = controller.documentLoadCount
            var told: TaiyakuBookSnapshot?
            controller.onStateChange = { told = $0 }

            endTheMode(by: end, in: controller)
            #expect(told?.isHighlightMatchModeOn == false)
            #expect(told?.hasHighlightedSentencePair == false)
            // A document that is left has no answer to give any more.
            if controller.documentLoadCount == loads {
                #expect(await litSentences(in: reader) == [])
            }

            try await wait { controller.isDocumentReadyForTesting }
            controller.setEditionViewMode(.compare)
            try await wait { controller.isDocumentReadyForTesting }
            _ = try await standing(of: reader)
            #expect(controller.currentSnapshot.effectiveViewMode == .compare)
            #expect(!controller.currentSnapshot.isHighlightMatchModeOn)
            #expect(await litSentences(in: reader) == [])

            let page = reader.page
            reader.tap(at: 0.9, height: try await sentence(at: 0.9, in: reader).height)
            await tapIsAnswered(in: reader)
            #expect(reader.page == page + 1)
            #expect(await litSentences(in: reader) == [])
        }

        /// What changes the page on screen, or takes it away, while the book stays open.
        enum PageChange: CaseIterable {
            case swap, newCopy, otherView
        }

        private func begin(_ change: PageChange, in reader: PagedBook, _ book: TaiyakuBookDocument, _ editions: [Edition]) {
            switch change {
            case .swap: reader.controller.swapEditions()
            case .newCopy: reader.controller.updateBookDocument(book, editions: editions, isOffline: false)
            case .otherView: reader.controller.setEditionViewMode(.interlinear)
            }
        }

        @Test(
            "The mode ended while a swap or a load is under way stays off, with nothing lit",
            arguments: [
                (ModeEnd.call, PageChange.swap), (.call, .newCopy),
                // The other edition is the active one by then, so the match is on the page whose sides are exchanged.
                (.searchHitInTheOtherEdition, .swap), (.interlinear, .swap),
            ]
        )
        func modeEndsWhileThePageChanges(_ end: ModeEnd, _ change: PageChange) async throws {
            let (book, editions) = makeShiftedBook()
            let (reader, window) = try await openInTheMode(.paged, (book, editions))
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let controller = reader.controller
            let loads = controller.documentLoadCount
            var wasReady: Bool?
            var isOn: Bool?
            func endIt() {
                wasReady = controller.isDocumentReadyForTesting
                endTheMode(by: end, in: controller)
                isOn = controller.currentSnapshot.isHighlightMatchModeOn
            }

            if change == .swap {
                try await controller.during("putFirst") { endIt() }
                begin(change, in: reader, book, editions)
            } else {
                begin(change, in: reader, book, editions)
                endIt()
            }
            try await wait { isOn != nil }
            try await wait { controller.isDocumentReadyForTesting }

            #expect(wasReady == false, "the change was over")
            #expect(isOn == false)
            #expect(controller.documentLoadCount == loads + (change == .swap && end != .interlinear ? 0 : 1))
            #expect(!controller.currentSnapshot.isHighlightMatchModeOn)
            #expect(!controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader) == [])
            guard end != .interlinear else { return }

            try await settle(reader)
            #expect(await reader.number("document.querySelectorAll('mark').length > 0 ? 1 : 0") == (end == .call ? 0 : 1))
            let page = reader.page
            reader.tap(at: 0.9, height: try await sentence(at: 0.9, in: reader).height)
            await tapIsAnswered(in: reader)
            #expect(reader.page == page + 1)
            #expect(await litSentences(in: reader) == [])
        }

        @Test("A search result opened before Highlight match has its answer leaves the mode off and nothing lit")
        func aSearchHitOvertakesHighlightMatch() async throws {
            let (book, editions) = makeShiftedBook()
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja")
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let block = try await openForTaps(reader)
            try #require(await select(sentence: block * Self.sentencesInAShiftedBlock + 1, of: "en", in: reader))
            let loads = reader.controller.documentLoadCount

            reader.controller.highlightSelectedMatchForTesting()
            reader.controller.navigateToSearchHit(searchHit(in: "en"))
            // The web page answers in the order it is asked, so Highlight match has its answer once this has.
            await tapIsAnswered(in: reader)

            // A new document would drop the answer by itself.
            try #require(reader.controller.documentLoadCount == loads)
            #expect(!reader.controller.currentSnapshot.isHighlightMatchModeOn)
            #expect(!reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader) == [])
        }

        @Test("The mode ended before Highlight match has its answer stays off, and nothing is lit")
        func theEndOfTheModeOvertakesHighlightMatch() async throws {
            let (reader, window) = try await openInTheMode()
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let other = try await sentence(at: 0.9, in: reader)
            try #require(await select(sentence: other.index, of: other.edition, in: reader))

            reader.controller.highlightSelectedMatchForTesting()
            reader.controller.endHighlightMatchMode()
            // The web page answers in the order it is asked, so Highlight match has its answer once this has.
            await tapIsAnswered(in: reader)

            #expect(!reader.controller.currentSnapshot.isHighlightMatchModeOn)
            #expect(!reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader) == [])
        }

        /// French is in the book and not downloaded, and Spanish is not in the book.
        @Test("A search result in an edition that cannot be opened keeps the mode and the light", arguments: ["fr", "es"])
        func aSearchHitThatCannotOpenKeepsTheMode(_ edition: String) async throws {
            let (compared, downloaded) = makeShiftedBook()
            var texts = compared.editions
            texts["fr"] = texts["en"]
            let book = TaiyakuBookDocument(
                title: compared.title,
                hub: compared.hub,
                editions: texts,
                alignments: compared.alignments
            )
            let french = Edition(
                id: "v1:fr",
                key: "fr",
                label: "French",
                pageCount: downloaded[0].pageCount,
                isDefault: false,
                mediaKind: .epub,
                downloadState: .remote,
                volumeID: "v1"
            )
            let (reader, window) = try await openInTheMode(.paged, (book, downloaded + [french]), isOffline: true)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            var notices = 0
            reader.controller.onNotice = { _ in notices += 1 }
            let lit = await litSentences(in: reader)
            let page = reader.page

            reader.controller.navigateToSearchHit(searchHit(in: edition))

            #expect(notices == 1)
            #expect(reader.controller.currentSnapshot.isHighlightMatchModeOn)
            #expect(reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader) == lit)
            #expect(reader.page == page)
        }

        @Test("A followed link lights the sentence it lands on and starts no mode, and the mode's end leaves that light")
        func aFollowedLinkStartsNoMode() async throws {
            let (book, editions) = makeShiftedBook()
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja")
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await openForTaps(reader)

            reader.controller.navigateToBlock(9, highlight: true)
            try await wait { reader.controller.currentSnapshot.hasHighlightedSentencePair }
            let landing = Self.shiftedPair("en", 9 * Self.sentencesInAShiftedBlock)
            #expect(await litSentences(in: reader) == landing)
            #expect(!reader.controller.currentSnapshot.isHighlightMatchModeOn)

            reader.controller.endHighlightMatchMode()
            #expect(reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader) == landing)
        }

        @Test("A tap at the page's edge in Compare editions turns the page at once, and a second one turns another")
        func compareTapTurnsAtOnce() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja")
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await openForTaps(reader)

            reader.tap(at: 0.9)
            await tapIsAnswered(in: reader)
            #expect(reader.page == 4)

            // Long enough for the next two taps to be a pair of their own.
            try await Task.sleep(for: .milliseconds(400))
            // On a sentence, and not between two of its lines.
            let height = try #require(await reader.number(
                """
                (function() {
                  for (var share = 0.4; share < 0.6; share += 0.005) {
                    var hit = document.elementFromPoint(innerWidth * 0.9, innerHeight * share);
                    if (hit && hit.closest('[data-sentence]')) { return share; }
                  }
                  return null;
                })()
                """
            ))
            for _ in 0..<2 {
                try await Task.sleep(for: .milliseconds(100))
                reader.tap(at: 0.9, height: height)
            }
            await tapIsAnswered(in: reader)
            #expect(reader.page == 6)
            #expect(!reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader) == [])
        }

        @Test("A tap at the page's edge while a pair is lit turns the page and puts the pair out")
        func edgeTapWhileLitTurnsAndClears() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja")
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let page = try await lightALanding(in: reader)

            reader.tap(at: 0.9)
            await tapIsAnswered(in: reader)

            #expect(reader.page == page + 1)
            #expect(!reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader) == [])
        }

        /// An edition, with the one it is compared with. Japanese on its own is set vertically and read from the right.
        struct Opening {
            let edition: String
            var companion: String?

            var isVertical: Bool { edition == "ja" && companion == nil }
        }

        private nonisolated static let openings = [Opening(edition: "en"), Opening(edition: "en", companion: "ja"), Opening(edition: "ja")]

        @Test("A tap in the middle while a pair is lit only puts the pair out")
        func middleTapWhileLitOnlyClears() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja")
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let page = try await lightALanding(in: reader)
            var toggles = 0
            reader.controller.onToggleHUD = { toggles += 1 }

            reader.tap(at: 0.5)
            await tapIsAnswered(in: reader)

            #expect(reader.page == page)
            #expect(toggles == 0)
            #expect(!reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader) == [])
        }

        @Test(
            "A tap that came down with text selected turns nothing, though WebKit has dropped the selection by then",
            arguments: openings, [BookLayoutMode.paged, .scroll]
        )
        func tapWithTextSelectedTurnsNothing(_ opening: Opening, _ layout: BookLayoutMode) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: opening.edition, comparedWith: opening.companion, layout: layout)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let isPaged = layout == .paged
            var sentence = 0
            if isPaged {
                sentence = try await openForTaps(reader)
            } else {
                try await wait { reader.isReady && reader.controller.isDocumentReadyForTesting }
            }
            try #require(reader.controller.currentSnapshot.isVertical == opening.isVertical)
            var toggles = 0
            reader.controller.onToggleHUD = { toggles += 1 }
            let page = reader.page
            try #require(await select(sentence: sentence, of: opening.edition, in: reader))

            reader.controller.prepareForTouchForTesting()
            _ = await reader.controller.evaluateBridgeJSForTesting("window.getSelection().removeAllRanges()")
            reader.tap(forward: true)
            await tapIsAnswered(in: reader)
            #expect(reader.page == page)
            #expect(toggles == 0)

            reader.controller.prepareForTouchForTesting()
            reader.tap(forward: true)
            await tapIsAnswered(in: reader)
            #expect(reader.page == (isPaged ? page + 1 : page))
            #expect(toggles == (isPaged ? 0 : 1))
        }

        @Test("A touch held for half a second is no tap", arguments: openings)
        func aHoldIsNoTap(_ opening: Opening) async throws {
            let isCompared = opening.companion != nil
            let (book, editions) = isCompared ? makeShiftedBook() : makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: opening.edition, comparedWith: opening.companion)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let block = try await openForTaps(reader)
            let chosen = isCompared ? block * Self.sentencesInAShiftedBlock + 1 : block
            try await light(sentence: chosen, of: opening.edition, in: reader)
            try #require(reader.controller.currentSnapshot.isVertical == opening.isVertical)
            var toggles = 0
            reader.controller.onToggleHUD = { toggles += 1 }

            let lit = try #require(await litSentences(in: reader))
            // In the mode, which Compare editions are in by now, a tap on another sentence would light it.
            let height = isCompared ? try await sentence(at: 0.055, in: reader).height : 0.5

            for (share, height) in [(0.055, height), (0.5, 0.5)] {
                reader.controller.prepareForTouchForTesting()
                reader.tap(at: share, height: height, heldFor: 0.5)
                await tapIsAnswered(in: reader)
                #expect(await litSentences(in: reader) == lit, "at \(share)")
                #expect(reader.page == 3, "at \(share)")
                #expect(toggles == 0, "at \(share)")
                #expect(reader.controller.currentSnapshot.hasHighlightedSentencePair, "at \(share)")
            }

            // With the mode off, a shorter touch is a tap that turns the page.
            reader.controller.endHighlightMatchMode()
            reader.controller.prepareForTouchForTesting()
            reader.tap(at: 0.055, heldFor: 0.3)
            await tapIsAnswered(in: reader)
            #expect(reader.page == (opening.isVertical ? 4 : 2))
        }

        @Test("A hold with text selected keeps the word that it chose")
        func aHoldKeepsWhatItSelected() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let sentence = try await openForTaps(reader)
            try #require(await select(sentence: sentence, of: "en", in: reader))
            let old = await reader.number("window.getSelection().anchorOffset")

            reader.controller.prepareForTouchForTesting()
            try #require(await select(sentence: sentence, of: "en", past: 20, in: reader))
            let new = await reader.number("window.getSelection().anchorOffset")
            try #require(new != old)
            reader.tap(at: 0.9, heldFor: 0.5)
            await tapIsAnswered(in: reader)

            #expect(await reader.number("window.getSelection().rangeCount") == 1)
            #expect(await reader.number("window.getSelection().anchorOffset") == new)
            #expect(reader.page == 3)
        }

        @Test("A held link moves nothing and keeps the word chosen in it, and a tap follows it")
        func aHeldLinkMovesNothing() async throws {
            let link = TaiyakuBookMark.link(start: 0, end: 7, target: TaiyakuBookLinkTarget(note: false, block: 9, url: nil))
            let (book, editions) = makeSampleBook(sentencesInABlock: 2, englishMarks: [1: [link]])
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            let place = try #require(await place(of: "a[data-link]", in: reader))

            let block = reader.controller.currentSnapshot.blockIndex
            let page = reader.page
            var toggles = 0
            reader.controller.onToggleHUD = { toggles += 1 }

            reader.controller.prepareForTouchForTesting()
            _ = await reader.controller.evaluateBridgeJSForTesting("""
            (function() {
              var text = document.createTreeWalker(document.querySelector('a[data-link]'), NodeFilter.SHOW_TEXT).nextNode();
              window.getSelection().setBaseAndExtent(text, 0, text, 4);
            })()
            """)
            reader.tap(at: place.x, height: place.y, heldFor: 0.6)
            await tapIsAnswered(in: reader)

            #expect(reader.controller.currentSnapshot.blockIndex == block)
            #expect(!reader.controller.currentSnapshot.canGoBack)
            #expect(reader.page == page)
            #expect(toggles == 0)
            #expect(await reader.number("window.getSelection().toString().length") == 4)

            reader.controller.prepareForTouchForTesting()
            reader.tap(at: place.x, height: place.y)
            await tapIsAnswered(in: reader)

            #expect(reader.controller.currentSnapshot.blockIndex == 9)
            #expect(reader.controller.currentSnapshot.canGoBack)
        }

        @Test("A held hidden translation is shown")
        func aHeldHiddenLineIsShown() async throws {
            let (book, editions) = makeSampleBook(sentencesInABlock: 2)
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja")
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            reader.controller.setHideInterlinearTranslation(true)
            reader.controller.setEditionViewMode(.interlinear)
            try await wait { reader.controller.isDocumentReadyForTesting }
            let hidden = "document.querySelectorAll('.taiyaku-interlinear[data-hidden=\"1\"]').length"
            let before = try #require(await reader.number(hidden))
            let place = try #require(await place(of: ".taiyaku-interlinear[data-hidden=\"1\"]", in: reader))

            reader.controller.prepareForTouchForTesting()
            reader.tap(at: place.x, height: place.y, heldFor: 0.6)
            await tapIsAnswered(in: reader)

            #expect(await reader.number(hidden) == before - 1)
            #expect(reader.page == 0)
        }

        @Test("A selection on a page that was left takes no tap", arguments: ["en", "ja"])
        func aSelectionLeftBehindTakesNoTap(_ edition: String) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let sentence = try await openForTaps(reader)
            try #require(await select(sentence: sentence, of: edition, in: reader))
            reader.controller.turnToNextPage()
            try await wait { reader.cover == nil && reader.standsAtItsPage }
            try #require(reader.page == 4)
            try #require(await reader.number("window.getSelection().rangeCount") == 1)

            reader.controller.prepareForTouchForTesting()
            reader.tap(forward: true)
            await tapIsAnswered(in: reader)

            #expect(reader.page == 5)
        }

        @Test("A document loaded anew in Compare editions keeps the mode, has no pair lit, and lights the landing asked for")
        func aReloadInCompareClearsTheHighlight() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja")
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await light(sentence: try await openForTaps(reader), in: reader)
            var toggles = 0
            reader.controller.onToggleHUD = { toggles += 1 }

            var scrolling = reader.controller.preferences
            scrolling.layoutMode = .scroll
            reader.controller.applyPreferences(scrolling)
            try await wait { reader.controller.isDocumentReadyForTesting }
            #expect(reader.controller.currentSnapshot.effectiveViewMode == .compare)
            #expect(reader.controller.currentSnapshot.isHighlightMatchModeOn)
            #expect(!reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader) == [])
            reader.tap(at: 0.5)
            await tapIsAnswered(in: reader)
            #expect(toggles == 1)

            reader.controller.selectActiveEdition("ja", highlightLanding: true)
            try await wait { reader.controller.isDocumentReadyForTesting }
            let landing = reader.controller.currentSnapshot.blockIndex
            #expect(reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader) == ["ja:\(landing)", "en:\(landing)"])
        }

        @Test("A jump puts a lit pair out, and lights only the landing it was asked for")
        func aJumpPutsALitPairOut() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja")
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            // As after a followed link, with the mode off.
            _ = try await lightALanding(in: reader)
            try #require(!reader.controller.currentSnapshot.isHighlightMatchModeOn)

            reader.controller.navigateToBlock(9)
            #expect(await litSentences(in: reader) == [])
            #expect(!reader.controller.currentSnapshot.hasHighlightedSentencePair)

            reader.controller.navigateToBlock(2, highlight: true)
            try await wait { reader.controller.currentSnapshot.hasHighlightedSentencePair }
            #expect(await litSentences(in: reader) == ["en:2", "ja:2"])
            reader.controller.navigateToBlock(9)
            #expect(await litSentences(in: reader) == [])
        }

        @Test("A choice of view or companion that loads nothing puts a lit landing out")
        func aChoiceThatLoadsNothingPutsALandingOut() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await openForTaps(reader)
            for choose in [{ reader.controller.setEditionViewMode(.oneEdition) }, { reader.controller.selectCompanionEdition("ja") }] {
                reader.controller.navigateToBlock(2, highlight: true)
                try await wait { reader.controller.currentSnapshot.hasHighlightedSentencePair }
                try #require(await litSentences(in: reader) == ["en:2"])

                choose()

                try #require(reader.controller.isDocumentReadyForTesting)
                #expect(!reader.controller.currentSnapshot.hasHighlightedSentencePair)
                #expect(await litSentences(in: reader) == [])
            }
        }

        @Test("A quick tap that the reader gets to late is still a tap")
        func aQuickTapHandledLateIsATap() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await openForTaps(reader)

            reader.controller.prepareForTouchForTesting()
            try await Task.sleep(for: .milliseconds(700))
            reader.tap(at: 0.9, heldFor: 0.1, sinceLift: 0.6)
            await tapIsAnswered(in: reader)
            #expect(reader.page == 4)
        }

        @Test("A tap without a touch is not judged by the last touch")
        func aTapWithoutATouch() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let sentence = try await openForTaps(reader)

            // A touch that came down with text selected and ended as something else than a tap.
            try #require(await select(sentence: sentence, of: "en", in: reader))
            reader.controller.prepareForTouchForTesting()
            _ = await reader.controller.evaluateBridgeJSForTesting("window.getSelection().removeAllRanges()")
            try await Task.sleep(for: .milliseconds(600))
            for page in [4, 5] {
                reader.tap(at: 0.9, heldFor: nil)
                await tapIsAnswered(in: reader)
                #expect(reader.page == page)
                try await wait { reader.cover == nil && reader.standsAtItsPage }
            }

            // One that stopped a page in flight.
            reader.leaveInFlight(by: 0.2)
            reader.controller.prepareForTouchForTesting()
            reader.leaveInFlight(by: -0.2)
            reader.tap(at: 0.9, heldFor: nil)
            await tapIsAnswered(in: reader)
            #expect(reader.page == 6)
        }

        @Test("A tap without a touch while text is selected only drops the selection")
        func aTapWithoutATouchDropsTheSelection() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let sentence = try await openForTaps(reader)
            try #require(await select(sentence: sentence, of: "en", in: reader))

            reader.tap(at: 0.9, heldFor: nil)
            await tapIsAnswered(in: reader)
            #expect(reader.page == 3)
            #expect(await reader.number("window.getSelection().rangeCount") == 0)

            reader.tap(at: 0.9, heldFor: nil)
            await tapIsAnswered(in: reader)
            #expect(reader.page == 4)
        }

        @Test("A touch that is over leaves the reader's tap no length")
        func aTouchThatIsOverHasNoLength() throws {
            let tap = StagedTap()
            #expect(tap.touchDuration == nil)
            tap.touch(for: 0.25, sinceLift: 1)
            #expect(abs(try #require(tap.touchDuration) - 0.25) < 0.001)
            tap.reset()
            #expect(tap.touchDuration == nil)
        }

        @Test("A tap past the book's first page while a pair is lit puts the pair out")
        func edgeTapPastTheFirstPageClears() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja")
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            reader.controller.navigateToBlock(0, highlight: true)
            try await wait { reader.controller.currentSnapshot.hasHighlightedSentencePair }

            reader.tap(at: 0.1)
            await tapIsAnswered(in: reader)

            #expect(reader.boundaryReports == 1)
            #expect(!reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader) == [])
        }

        /// Until the web page exchanges the sides, or the new document comes, the text is still selected and the page
        /// still answers.
        @Test(
            "Highlight match chosen just before or just after a swap or a load begins lights nothing and starts no mode",
            arguments: PageChange.allCases, [true, false]
        )
        func highlightMatchWhileThePageChanges(_ change: PageChange, _ isChosenFirst: Bool) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja")
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let sentence = try await open(reader, atPage: 3)
            try #require(await select(sentence: sentence, of: "en", in: reader))

            let loads = reader.controller.documentLoadCount
            if isChosenFirst {
                reader.controller.highlightSelectedMatchForTesting()
            }
            begin(change, in: reader, book, editions)
            if !isChosenFirst {
                reader.controller.highlightSelectedMatchForTesting()
            }

            try await wait { reader.controller.isDocumentReadyForTesting }
            #expect(reader.controller.documentLoadCount == loads + (change == .swap ? 0 : 1))
            #expect(!reader.controller.currentSnapshot.isHighlightMatchModeOn)
            #expect(!reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await litSentences(in: reader) == [])
        }

        @Test("Highlight match is offered in Compare editions alone, side by side or stacked")
        func highlightMatchIsOfferedOnlyInCompare() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, comparedWith: "ja")
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            let web = try #require(reader.web as? TaiyakuBookWebView)
            #expect(web.offersHighlightMatch())

            window.frame.size.width = 700
            window.layoutIfNeeded()
            _ = try await standing(of: reader)
            #expect(web.offersHighlightMatch())

            for mode in [BookEditionViewMode.oneEdition, .interlinear] {
                reader.controller.setEditionViewMode(mode)
                try await wait { reader.controller.isDocumentReadyForTesting }
                #expect(!web.offersHighlightMatch(), "\(mode)")
            }
        }

        @Test("A turn asked for during a jump leaves the book where the jump lands", arguments: ["en", "ja"])
        func turnDuringAJump(_ edition: String) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            // The book is open at its first page, so a line's place on screen is its place in the book.
            let landing = try #require(await reader.number(
                """
                (function() {
                  var line = document.querySelector('[data-block="10"]').getClientRects()[0];
                  var fromStart = \(edition == "ja") ? window.innerWidth - line.right : line.left;
                  return Math.floor(fromStart / window.innerWidth);
                })()
                """
            ))
            try #require(landing > 6)

            reader.controller.navigateToBlock(10)
            reader.controller.turnToNextPage()
            #expect(reader.page == 0)
            #expect(reader.cover == nil)
            try await wait { reader.reports.contains { $0.bookLocator?.blockIndex == 10 } }
            // The scroll view follows the web page with one of WebKit's next commits, and a turn's report would
            // come after the jump's.
            try await Task.sleep(for: .milliseconds(600))
            #expect(Double(reader.page) == landing)
            #expect(reader.standsAtItsPage, "at \(reader.web?.scrollView.contentOffset.x ?? -1), page \(reader.page)")
            #expect(reader.reports.last?.bookLocator?.blockIndex == 10)
        }

        @Test("A relayout lasts until the scroll view has followed the web page", arguments: ["en", "ja"])
        func relayoutWaitsForTheScrollView(_ edition: String) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let block = try await open(reader, atPage: 9)
            let scrollView = try #require(reader.web).scrollView
            var page: Int?
            reader.controller.onStateChange = { snapshot in
                // The web page has answered, and the scroll view stands where the old page was.
                guard page == nil, !reader.hasItsWidth else { return }
                page = snapshot.pageIndex
                reader.controller.scrollViewDidEndDecelerating(scrollView)
            }

            window.frame = CGRect(x: 0, y: 0, width: 768, height: 1024)
            try await expectTheRelayoutEndsAtAPage(reader)
            #expect(try #require(page) == reader.page)
            try await expectOnScreen(block, in: reader)
        }

        /// Moves the scroll view a quarter of the width on, once, as soon as WebKit has laid it out and put it at
        /// the reader's page: too late for the web page to send it back.
        @MainActor
        private final class LateMove {
            private var watch: NSKeyValueObservation?
            /// Whether the move stood, as it does while the rule sleeps; nil until it was made.
            private(set) var stood: Bool?

            init(in reader: PagedBook) {
                watch = reader.web?.scrollView.observe(\.contentOffset) { [weak self] scrollView, _ in
                    MainActor.assumeIsolated {
                        guard let self, self.watch != nil,
                              reader.page > 0, reader.hasItsWidth, reader.standsAtItsPage
                        else {
                            return
                        }
                        self.watch = nil
                        // Out of WebKit's own call, which can go on to move the scroll view again.
                        DispatchQueue.main.async {
                            scrollView.contentOffset.x += scrollView.bounds.width / 4
                            self.stood = !reader.standsAtItsPage
                        }
                    }
                }
            }
        }

        @Test("A page moved during a relayout is put at its place when that ends")
        func moveDuringARelayoutIsPutBack() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await open(reader, atPage: 3)

            window.frame = CGRect(x: 0, y: 0, width: 768, height: 1024)
            let move = LateMove(in: reader)
            try await wait { move.stood != nil }
            try #require(move.stood == true)
            try await expectTheRelayoutEndsAtAPage(reader)
        }

        /// Takes the place of a web view's class, so it can have no stored properties of its own.
        private final class WebViewWithAHeldPaint: TaiyakuBookWebView {
            static var paintsAskedFor = 0
            static var holdTheNext: ((_ paint: @escaping @MainActor () -> Void) -> Void)?

            override func takeSnapshot(
                with snapshotConfiguration: WKSnapshotConfiguration?,
                completionHandler: @escaping @MainActor (UIImage?, (any Error)?) -> Void
            ) {
                Self.paintsAskedFor += 1
                guard let hold = Self.holdTheNext else {
                    super.takeSnapshot(with: snapshotConfiguration, completionHandler: completionHandler)
                    return
                }
                Self.holdTheNext = nil
                hold { completionHandler(nil, nil) }
            }
        }

        @Test("A relayout overtaken by another asks for no more paints")
        func overtakenRelayoutStopsWaiting() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                WebViewWithAHeldPaint.holdTheNext = nil
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await open(reader, atPage: 3)
            object_setClass(try #require(reader.web), WebViewWithAHeldPaint.self)
            func setFontSize(_ size: Double) {
                var preferences = reader.controller.preferences
                preferences.fontSize = size
                reader.controller.applyPreferences(preferences)
            }
            var paintsAskedForAgain: Int?
            WebViewWithAHeldPaint.holdTheNext = { paint in
                DispatchQueue.main.async {
                    setFontSize(36)
                    // Away from the page, or the first relayout's wait would be over by itself.
                    reader.leaveInFlight(by: 1)
                    let before = WebViewWithAHeldPaint.paintsAskedFor
                    paint()
                    paintsAskedForAgain = WebViewWithAHeldPaint.paintsAskedFor - before
                }
            }

            setFontSize(40)
            try await wait { paintsAskedForAgain != nil }
            #expect(paintsAskedForAgain == 0)
            try await expectTheRelayoutEndsAtAPage(reader)
        }

        @Test("A relayout that begins during another one is waited for")
        func relayoutDuringAnother() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            reader.controller.loadViewIfNeeded()
            let web = try #require(reader.web)
            // Holds up the frame that brings the scroll view a new layout, so that the second relayout begins
            // before the first is over, and the first ends long before the second.
            web.configuration.userContentController.addUserScript(WKUserScript(
                source: """
                (function() {
                  var bridge = window.__taiyakuBookBridge, applyStyle = bridge.applyStyle;
                  bridge.applyStyle = function() {
                    var result = applyStyle.apply(bridge, arguments);
                    requestAnimationFrame(function() { var end = Date.now() + 500; while (Date.now() < end) {} });
                    return result;
                  };
                })()
                """,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: WKContentWorld.world(name: "taiyaku-book-reader")
            ))
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let block = try await open(reader, atPage: 9)
            var preferences = reader.controller.preferences
            preferences.theme = .sepia
            reader.controller.applyPreferences(preferences)
            // Long enough for the web page to be busy with the first one's frame.
            try await Task.sleep(for: .milliseconds(60))
            let pageCount = reader.controller.currentSnapshot.pageCount
            preferences.fontSize = 20
            reader.controller.applyPreferences(preferences)
            try await wait { reader.controller.currentSnapshot.pageCount != pageCount }
            let page = reader.page
            try #require(page != 9)
            try #require(!reader.hasItsWidth)

            // The scroll view stands at page 9 of the old layout until the second one reaches it.
            for _ in 0..<120 where !reader.hasItsWidth {
                reader.controller.scrollViewDidEndDecelerating(web.scrollView)
                try #require(reader.page == page)
                try await Task.sleep(for: .milliseconds(25))
            }
            try await expectTheRelayoutEndsAtAPage(reader)
            try await expectOnScreen(block, in: reader)
        }

        @Test("A size that changes and changes back leaves the book at its page", arguments: [1027.0, 1280.0])
        func sizeThereAndBack(_ width: Double) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            let lastPage = reader.controller.currentSnapshot.pageCount - 1
            _ = try await open(reader, atPage: lastPage)
            let scrollView = try #require(reader.web).scrollView
            let place = scrollView.contentOffset.x
            var changes = 0
            reader.controller.onStateChange = { _ in changes += 1 }

            window.frame.size.width = width
            window.layoutIfNeeded()
            // The content ends sooner in a wider view, and UIKit keeps the view inside it.
            try #require(scrollView.contentOffset.x < place)
            window.frame.size.width = 1024
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
            #expect(scrollView.contentOffset.x == place)
            #expect(reader.page == lastPage)
            // The pages are laid out for this size, and a relayout would tell of itself.
            #expect(changes == 0)
            try await expectATapAndASwipeTurnPages(reader, forward: false)
        }

        @Test(
            "A resize is laid out for the size it ends at, to the point",
            arguments: ["en", "ja"], [[1030.0, 1031], [1027, 1025], [1027, 1025, 1026]]
        )
        func resizeEndsOnASmallStep(_ edition: String, _ widths: [Double]) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant, edition: edition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let block = try await open(reader, atPage: 3)

            // The last size is a point from the one before, or from the 1024 that the pages are laid out for, or it
            // follows one that is: a point is too little to start a relayout on its own. All come in one turn of the
            // run loop, before a relayout for any is due.
            for width in widths {
                window.frame.size.width = width
                window.layoutIfNeeded()
            }
            try await expectTheRelayoutEndsAtAPage(reader)
            let laidOut = await reader.number("document.body.getBoundingClientRect().width")
            #expect(laidOut == widths.last)
            try await expectOnScreen(block, in: reader)
            try await expectATapAndASwipeTurnPages(reader, forward: true)
        }

        @Test("A page moved while the book opens is put at its place when it is ready")
        func moveWhileOpeningIsPutBack() async throws {
            let (book, editions) = makeSampleBook()
            let locator = BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.6, blockIndex: 9)
            let reader = PagedBook(book, editions, .instant, openingAt: locator)
            reader.controller.loadViewIfNeeded()
            let scrollView = try #require(reader.web).scrollView
            // The scroll view reaches the saved place shortly before the reader is ready.
            let move = LateMove(in: reader)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && move.stood != nil }
            try #require(move.stood == true)
            #expect(reader.page > 0)
            #expect(reader.standsAtItsPage, "at \(scrollView.contentOffset.x), page \(reader.page)")
        }

        @Test("A move during a tap's turn is put back", arguments: BookPageTransition.allCases)
        func moveDuringATapsTurnIsPutBack(_ transition: BookPageTransition) async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, transition)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }

            reader.controller.turnToNextPage()
            try #require(reader.cover != nil)
            #expect(reader.page == 1)
            try expectAMoveIsPutBack(reader)
        }

        @Test("A run that has all but arrived is stopped at its page")
        func runIsStoppedAtItsPage() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await open(reader, atPage: 2)
            let place = reader.offsetX(ofPage: 2)
            let scrollView = StagedScrollView()
            scrollView.contentOffset.x = place - 0.3
            try #require(scrollView.contentOffset.x < place)

            // Left to run, it would take the next touch as one that stops it, and that tap would turn nothing.
            scrollView.isRunningOn = true
            reader.controller.scrollViewDidScroll(scrollView)
            #expect(scrollView.contentOffset.x == place)
            #expect(reader.page == 2)
        }

        @Test("A run that a tap's turn cuts short does not take the turn back")
        func runCutShortByATapsTurn() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .slide)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await open(reader, atPage: 2)
            let scrollView = StagedScrollView()
            scrollView.contentOffset.x = reader.offsetX(ofPage: 2) + reader.controller.view.bounds.width * 0.3

            reader.controller.turnToNextPage()
            try #require(reader.cover != nil)
            reader.controller.scrollViewDidEndDecelerating(scrollView)
            #expect(reader.page == 3)
        }

        @Test("A run that the reader's correction cuts short turns nothing")
        func runCutShortByACorrection() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            _ = try await open(reader, atPage: 2)
            let place = reader.offsetX(ofPage: 2)
            let scrollView = StagedScrollView()
            // Nearer the next page than its own.
            scrollView.contentOffset.x = place + reader.controller.view.bounds.width * 0.6
            var cuts = 0
            scrollView.runIsCutShort = { scrollView in
                cuts += 1
                reader.controller.scrollViewDidEndDecelerating(scrollView)
            }

            reader.controller.scrollViewDidScroll(scrollView)
            #expect(cuts == 1)
            #expect(reader.page == 2)
            #expect(scrollView.contentOffset.x == place)
        }

        @Test("A jump lands and stays")
        func jumpLandsAndStays() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }

            reader.controller.navigateToBlock(10)
            try await wait { reader.reports.last?.bookLocator?.blockIndex == 10 }
            try #require(reader.page > 6)
            // The web page scrolls first, and the scroll view follows with one of WebKit's next commits.
            try await wait { reader.pageOnScreen == reader.page }
            try await Task.sleep(for: .milliseconds(300))
            #expect(reader.pageOnScreen == reader.page)
            #expect(reader.standsAtItsPage)
            try await expectOnScreen(10, in: reader)
            try expectAMoveIsPutBack(reader)
        }

        /// Every way that a document is opened.
        enum Load: CaseIterable {
            case opening, swap, companionPick, editionChange, newCopy, restartedWebProcess
        }

        /// The sample with a third edition, the English one again, so that another companion can be picked.
        private func makeBookOfThreeEditions() throws -> (TaiyakuBookDocument, [Edition]) {
            let (book, editions) = makeSampleBook()
            var texts = book.editions
            texts["fr"] = try #require(texts["en"])
            let one = book.alignments[0]
            let links = TaiyakuBookAlignment(to: "fr", links: one.links, sentences: one.sentences)
            return (
                TaiyakuBookDocument(title: book.title, hub: book.hub, editions: texts, alignments: [one, links]),
                editions + [
                    Edition(
                        id: "v1:fr",
                        key: "fr",
                        label: "French",
                        pageCount: editions[0].pageCount,
                        isDefault: false,
                        mediaKind: .epub,
                        downloadState: .completed(localPath: "/tmp/fr.epub", byteSize: 10),
                        volumeID: "v1"
                    ),
                ]
            )
        }

        /// The block in the middle of the sample at which `openInTheMiddle` opens it.
        private static let middle = 7

        /// Opens a paged book in the middle, has `load` load a document, and waits until the scroll view stands at the
        /// reader's page in it. Nothing has moved the book since.
        private func openInTheMiddle(
            after load: Load = .opening,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> (PagedBook, UIWindow) {
            let (book, editions) = try makeBookOfThreeEditions()
            let reader = PagedBook(
                book,
                editions,
                .instant,
                openingAt: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.5, blockIndex: Self.middle),
                comparedWith: load == .editionChange ? nil : "ja"
            )
            let window = show(reader.controller)
            let controller = reader.controller
            try await wait(sourceLocation: sourceLocation) { reader.isReady }
            let loads = controller.documentLoadCount
            switch load {
            case .opening: break
            case .swap: controller.swapEditions()
            case .companionPick: controller.selectCompanionEdition("fr")
            case .editionChange: controller.selectActiveEdition("ja")
            case .newCopy: controller.updateBookDocument(book, editions: editions, isOffline: false)
            case .restartedWebProcess:
                controller.webViewWebContentProcessDidTerminate(try #require(reader.web))
            }
            try #require(
                // A swap exchanges the sides of the page that is there.
                controller.documentLoadCount == loads + (load == .opening || load == .swap ? 0 : 1),
                sourceLocation: sourceLocation
            )
            try await wait(sourceLocation: sourceLocation) {
                controller.isDocumentReadyForTesting && reader.hasItsWidth && reader.standsAtItsPage
            }
            // Two pages from either end, so that the cover is not a page next to the reader's.
            try #require(reader.page > 1, sourceLocation: sourceLocation)
            try #require(reader.page < controller.currentSnapshot.pageCount - 2, sourceLocation: sourceLocation)
            return (reader, window)
        }

        /// Sets the scroll view to `offsetX` without a finger, as WebKit sets it to 0 for a new document.
        private func moveScrollView(of reader: PagedBook, toOffsetX offsetX: CGFloat) throws {
            try #require(reader.web).scrollView.contentOffset = CGPoint(x: offsetX, y: 0)
        }

        @Test("A page set to the start after a load goes back to the reader's", arguments: Load.allCases)
        func aPageSetToTheStartAfterALoad(_ load: Load) async throws {
            let (reader, window) = try await openInTheMiddle(after: load)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let page = reader.page

            try moveScrollView(of: reader, toOffsetX: 0)

            #expect(reader.standsAtItsPage, "at \(reader.pageOnScreen), not \(page)")
            #expect(reader.page == page)
            try await expectOnScreen(Self.middle, in: reader)
            // After a swap the place is the page's first text, which can be the end of the block before.
            let places = load == .swap ? [Self.middle - 1, Self.middle] : [Self.middle]
            #expect(reader.reports.allSatisfy { places.contains($0.bookLocator?.blockIndex ?? -1) })
        }

        @Test("After a change of text size, a page set to the start goes back to the reader's new page")
        func aPageSetToTheStartAfterARelayout() async throws {
            let (reader, window) = try await openInTheMiddle(after: .newCopy)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let old = reader.page
            // Larger text, so that the reader's page lies further from the start than before.
            try begin(.fontSize, of: reader, in: window, fontSize: 40)
            try await expectTheRelayoutEndsAtAPage(reader)
            try await wait { !reader.controller.isOffsetUnsettledForTesting }
            try #require(reader.page > old)
            let page = reader.page

            try moveScrollView(of: reader, toOffsetX: 0)

            #expect(reader.standsAtItsPage, "at \(reader.pageOnScreen), not \(page)")
            #expect(reader.page == page)
            try await expectOnScreen(Self.middle, in: reader)
        }

        @Test("A page set to the start goes back to where the slider was let go during the load")
        func aPageSetToTheStartAfterTheSlider() async throws {
            let (reader, window) = try await openInTheMiddle()
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            reader.controller.swapEditions()
            reader.controller.scrubToBookProgress(0.8)
            try #require(!reader.controller.isDocumentReadyForTesting)
            try await wait {
                reader.controller.isDocumentReadyForTesting && reader.hasItsWidth && reader.standsAtItsPage
            }
            let page = reader.page
            let block = reader.controller.currentSnapshot.blockIndex
            try #require(block > Self.middle && page > 1)

            try moveScrollView(of: reader, toOffsetX: 0)

            #expect(reader.standsAtItsPage, "at \(reader.pageOnScreen), not \(page)")
            #expect(reader.page == page)
            #expect(reader.reports.last?.bookLocator?.blockIndex == block)
        }

        /// The reader's own moves.
        enum OwnMove: CaseIterable {
            case drag, tap, jump, searchHit, scrubber, back
        }

        @Test("Once the reader has moved the book, nothing takes it back to where it opened", arguments: OwnMove.allCases)
        func aMoveOfTheReadersEndsTheHold(_ move: OwnMove) async throws {
            let (reader, window) = try await openInTheMiddle(after: .swap)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let controller = reader.controller
            let page = reader.page
            switch move {
            case .drag:
                reader.beginDrag()
                reader.endDrag(toPage: page + 1)
            case .tap:
                reader.tap(forward: true)
            case .jump:
                controller.navigateToBlock(11)
            case .searchHit:
                controller.navigateToSearchHit(TaiyakuBookSearchHit(
                    id: "hit",
                    editionKey: "ja",
                    blockIndex: 11,
                    utf16Start: 0,
                    utf16End: 3,
                    excerpt: "hit",
                    matchRangeInExcerpt: 0..<3
                ))
            case .scrubber:
                controller.scrubToBookProgress(0.8)
            case .back:
                controller.navigateToBlock(11, recordBackStack: true)
                try await wait { reader.page != page }
                // The jump has ended the hold, and a load at its place begins another.
                controller.webViewWebContentProcessDidTerminate(try #require(reader.web))
                try await wait {
                    controller.isDocumentReadyForTesting && reader.hasItsWidth && reader.standsAtItsPage
                }
                try #require(reader.page > page)
                controller.navigateBack()
                try await wait { reader.page == page }
            }
            if move != .back {
                try await wait { reader.page != page }
            }
            try await wait { !controller.isOffsetUnsettledForTesting && reader.standsAtItsPage }
            let landed = reader.page
            // The rule for a move that is nobody's still holds, so the scroll view goes to a page's place.
            try moveScrollView(of: reader, toOffsetX: 0)

            #expect(reader.pageOnScreen == 0, "taken back to \(reader.pageOnScreen)")
            #expect(reader.page == landed)
        }

        @Test("A page that runs on after a flick is not brought back")
        func aRunAfterALoadIsLeft() async throws {
            let (reader, window) = try await openInTheMiddle(after: .swap)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let scrollView = StagedScrollView()
            scrollView.contentOffset.x = 0
            scrollView.isRunningOn = true

            reader.controller.scrollViewDidScroll(scrollView)

            #expect(scrollView.contentOffset.x == 0)
        }

        @Test("Moves of one page without a finger are left alone after a load", arguments: [1, -1])
        func movesOfOnePageAreLeft(_ step: Int) async throws {
            let (reader, window) = try await openInTheMiddle(after: .swap)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let page = reader.page

            try moveScrollView(of: reader, toOffsetX: reader.offsetX(ofPage: page + step))
            #expect(reader.pageOnScreen == page + step)
            try moveScrollView(of: reader, toOffsetX: reader.offsetX(ofPage: page + 2 * step))
            #expect(reader.pageOnScreen == page + 2 * step)
        }

        @Test("A page that a key or an assistive technology may have moved is left alone", arguments: [true, false])
        func aMoveByAKeyOrAssistanceIsLeft(_ isKey: Bool) async throws {
            let (reader, window) = try await openInTheMiddle(after: .swap)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            if isKey {
                // The page's message comes before this answer.
                _ = await reader.controller.evaluateBridgeJSForTesting(
                    "document.body.dispatchEvent(new KeyboardEvent('keydown', { key: 'Home', bubbles: true }))"
                )
            } else {
                reader.controller.canAssistanceScroll = { true }
            }

            try moveScrollView(of: reader, toOffsetX: 0)

            #expect(reader.pageOnScreen == 0)
        }

        @Test("The reader gives in to something that sets the page to the start again and again")
        func theReaderGivesIn() async throws {
            let (reader, window) = try await openInTheMiddle()
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            let page = reader.page
            var returns = 0
            for _ in 0..<10 {
                try moveScrollView(of: reader, toOffsetX: 0)
                guard reader.standsAtItsPage else { break }
                returns += 1
            }

            // WebKit may have used one up for the document itself.
            #expect((1...BookPagedRest.landingReturns).contains(returns), "\(returns) times")
            #expect(reader.pageOnScreen == 0)
            #expect(reader.page == page)
            #expect(reader.reports.allSatisfy { $0.bookLocator?.blockIndex == Self.middle })
            // The next turn is counted from the reader's page, not from the one on screen.
            reader.controller.turnToNextPage()
            #expect(reader.page == page + 1)
            #expect(reader.standsAtItsPage)
        }

        @Test("A paged document is not open before it has been painted")
        func openingWaitsForAPaint() async throws {
            let (reader, window) = try await openInTheMiddle()
            defer {
                WebViewWithAHeldPaint.holdTheNext = nil
                reader.controller.cleanup()
                window.isHidden = true
            }
            object_setClass(try #require(reader.web), WebViewWithAHeldPaint.self)
            var paint: (@MainActor () -> Void)?
            var askedAt = 0.0
            WebViewWithAHeldPaint.holdTheNext = {
                paint = $0
                askedAt = ProcessInfo.processInfo.systemUptime
            }

            reader.controller.swapEditions()
            try await wait { paint != nil }
            // Longer than a turn waits for a paint, and shorter than the second that an opening waits at most.
            try await Task.sleep(for: .milliseconds(400))
            let isReady = reader.controller.isDocumentReadyForTesting
            let waited = ProcessInfo.processInfo.systemUptime - askedAt
            #expect(!isReady || waited >= 1, "ready within \(waited) s without a paint")

            paint?()
            try await wait { reader.controller.isDocumentReadyForTesting }
            try await expectTheRelayoutEndsAtAPage(reader)
            try await expectOnScreen(Self.middle, in: reader)
        }

        @Test("A scrolling book is left alone")
        func scrollingBookIsLeftAlone() async throws {
            let (book, editions) = makeSampleBook()
            let reader = PagedBook(book, editions, .instant)
            let window = show(reader.controller)
            defer {
                reader.controller.cleanup()
                window.isHidden = true
            }
            try await wait { reader.isReady && reader.hasItsWidth }
            let scrollView = try #require(reader.web).scrollView
            var preferences = reader.controller.preferences
            preferences.layoutMode = .scroll
            reader.controller.applyPreferences(preferences)
            try await wait {
                reader.controller.isDocumentReadyForTesting && scrollView.contentSize.height > 3 * scrollView.bounds.height
            }

            scrollView.setContentOffset(CGPoint(x: 0, y: 333), animated: false)
            #expect(scrollView.contentOffset.y == 333)
            try await Task.sleep(for: .milliseconds(300))
            #expect(scrollView.contentOffset.y == 333)
        }
    }
}
#endif
