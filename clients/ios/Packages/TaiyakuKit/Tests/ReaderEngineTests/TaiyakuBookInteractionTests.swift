import CoreModels
import Foundation
import Testing
@testable import ReaderEngine

struct TaiyakuBookInteractionTests {
    @Test func testCompareOuterThirdTapDelaysForDoubleTapSentenceHighlight() {
        #expect(TaiyakuBookTapRouter.tapDisambiguationDelayMs == 200)
        #expect(TaiyakuBookTapRouter.doubleTapWindowMs == 300)
        #expect(TaiyakuBookTapRouter.doubleTapReachPt == 24.0)

        let firstPoint = TaiyakuBookTapPoint(x: 900, y: 320)
        let firstContext = TaiyakuBookTapContext(
            location: firstPoint,
            viewportWidth: 1024,
            timestampMs: 1_000,
            mode: .compare,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .sentence(editionKey: "ja", blockIndex: 2, sentenceIndex: 5),
            priorTap: nil
        )
        #expect(TaiyakuBookTapRouter.decide(firstContext) == .delayedTurnPage(forward: true))

        // Left outer third also delays rather than turning immediately in Compare mode.
        let leftContext = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 80, y: 320),
            viewportWidth: 1024,
            timestampMs: 1_000,
            mode: .compare,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .sentence(editionKey: "en", blockIndex: 2, sentenceIndex: 4),
            priorTap: nil
        )
        #expect(TaiyakuBookTapRouter.decide(leftContext) == .delayedTurnPage(forward: false))

        // Second tap within 300ms and 24pt on a sentence highlights the pair.
        let prior = TaiyakuBookPriorTap(
            location: firstPoint,
            timestampMs: 1_000,
            sentence: TaiyakuBookSentenceRef(editionKey: "ja", sentenceIndex: 5)
        )
        let secondContext = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 912, y: 332),
            viewportWidth: 1024,
            timestampMs: 1_280,
            mode: .compare,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .sentence(editionKey: "ja", blockIndex: 2, sentenceIndex: 5),
            priorTap: prior
        )
        #expect(
            TaiyakuBookTapRouter.decide(secondContext)
                == .highlightSentencePair(editionKey: "ja", sentenceIndex: 5)
        )

        // Too late (>300ms) or too far (>24pt) falls back to a delayed turn.
        let tooLateContext = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 904, y: 322),
            viewportWidth: 1024,
            timestampMs: 1_301,
            mode: .compare,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .sentence(editionKey: "ja", blockIndex: 2, sentenceIndex: 5),
            priorTap: prior
        )
        #expect(TaiyakuBookTapRouter.decide(tooLateContext) == .delayedTurnPage(forward: true))

        let tooFarContext = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 925, y: 320),
            viewportWidth: 1024,
            timestampMs: 1_150,
            mode: .compare,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .sentence(editionKey: "ja", blockIndex: 2, sentenceIndex: 5),
            priorTap: prior
        )
        #expect(TaiyakuBookTapRouter.decide(tooFarContext) == .delayedTurnPage(forward: true))
    }

    @Test func testDoubleTapSameSentenceClearsHighlight() {
        let point = TaiyakuBookTapPoint(x: 420, y: 300)
        let activeRef = TaiyakuBookSentenceRef(editionKey: "en", sentenceIndex: 7)
        let prior = TaiyakuBookPriorTap(
            location: point,
            timestampMs: 2_000,
            sentence: activeRef
        )

        // Double-tap on the same highlighted sentence clears it.
        let sameSentenceDoubleTap = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 425, y: 304),
            viewportWidth: 1024,
            timestampMs: 2_180,
            mode: .compare,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: true,
            highlightedSentence: activeRef,
            hit: .sentence(editionKey: "en", blockIndex: 3, sentenceIndex: 7),
            priorTap: prior
        )
        #expect(TaiyakuBookTapRouter.decide(sameSentenceDoubleTap) == .clearSentenceHighlight)

        // Single tap outside clears it immediately instead of turning or toggling HUD.
        let singleTapOutside = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 920, y: 500),
            viewportWidth: 1024,
            timestampMs: 2_800,
            mode: .compare,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: true,
            highlightedSentence: activeRef,
            hit: .page(hasSelection: false),
            priorTap: nil
        )
        #expect(TaiyakuBookTapRouter.decide(singleTapOutside) == .clearSentenceHighlight)

        // Double-tap on a different sentence moves the highlight.
        let otherPrior = TaiyakuBookPriorTap(
            location: TaiyakuBookTapPoint(x: 500, y: 400),
            timestampMs: 3_000,
            sentence: TaiyakuBookSentenceRef(editionKey: "en", sentenceIndex: 8)
        )
        let differentSentenceDoubleTap = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 505, y: 402),
            viewportWidth: 1024,
            timestampMs: 3_150,
            mode: .compare,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: true,
            highlightedSentence: activeRef,
            hit: .sentence(editionKey: "en", blockIndex: 4, sentenceIndex: 8),
            priorTap: otherPrior
        )
        #expect(
            TaiyakuBookTapRouter.decide(differentSentenceDoubleTap)
                == .highlightSentencePair(editionKey: "en", sentenceIndex: 8)
        )
    }

    @Test func testInterlinearHiddenLineTapDelaysAndTogglesReveal() {
        let hiddenLine = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 200, y: 260),
            viewportWidth: 390,
            timestampMs: 500,
            mode: .interlinear,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .interlinear(sentenceIndex: 3, isHidden: true),
            priorTap: nil
        )
        #expect(TaiyakuBookTapRouter.decide(hiddenLine) == .toggleInterlinearReveal(sentenceIndex: 3))

        // Footnote link routes immediately.
        let noteLink = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 360, y: 260),
            viewportWidth: 390,
            timestampMs: 500,
            mode: .interlinear,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .linkInternal(editionKey: "en", blockIndex: 12, isNote: true),
            priorTap: nil
        )
        #expect(
            TaiyakuBookTapRouter.decide(noteLink)
                == .followInternalLink(editionKey: "en", blockIndex: 12, isNote: true)
        )

        // Internal non-note link routes immediately.
        let chapterLink = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 360, y: 260),
            viewportWidth: 390,
            timestampMs: 500,
            mode: .compare,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .linkInternal(editionKey: "en", blockIndex: 4, isNote: false),
            priorTap: nil
        )
        #expect(
            TaiyakuBookTapRouter.decide(chapterLink)
                == .followInternalLink(editionKey: "en", blockIndex: 4, isNote: false)
        )

        // External http/https links route immediately; non-http(s) schemes are rejected.
        let httpsURL = URL(string: "https://example.org/ref")!
        let externalLink = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 360, y: 260),
            viewportWidth: 390,
            timestampMs: 500,
            mode: .compare,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .linkExternal(httpsURL),
            priorTap: nil
        )
        #expect(TaiyakuBookTapRouter.decide(externalLink) == .openExternalURL(httpsURL))

        let jsLink = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 360, y: 260),
            viewportWidth: 390,
            timestampMs: 500,
            mode: .oneEdition,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .linkExternal(URL(string: "javascript:alert(1)")!),
            priorTap: nil
        )
        #expect(TaiyakuBookTapRouter.decide(jsLink) == .none)

        // Figure tap routes directly to openFigure.
        let imageTap = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 200, y: 260),
            viewportWidth: 390,
            timestampMs: 500,
            mode: .oneEdition,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .image(editionKey: "ja", imageIndex: 2, alt: "Map", isFullPage: false),
            priorTap: nil
        )
        #expect(
            TaiyakuBookTapRouter.decide(imageTap)
                == .openFigure(editionKey: "ja", imageIndex: 2, alt: "Map")
        )
    }

    @Test func testOneEditionOuterThirdTurnsImmediatelyAndRespectsVerticalRTL() {
        // Vertical RTL: left side turns forward immediately, right side turns backward.
        let rtlLeft = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 60, y: 400),
            viewportWidth: 400,
            timestampMs: 1_000,
            mode: .oneEdition,
            layoutMode: .paged,
            isRTL: true,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .sentence(editionKey: "ja", blockIndex: 1, sentenceIndex: 1),
            priorTap: nil
        )
        #expect(TaiyakuBookTapRouter.decide(rtlLeft) == .turnPage(forward: true))

        let rtlRight = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 340, y: 400),
            viewportWidth: 400,
            timestampMs: 1_000,
            mode: .oneEdition,
            layoutMode: .paged,
            isRTL: true,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .page(hasSelection: false),
            priorTap: nil
        )
        #expect(TaiyakuBookTapRouter.decide(rtlRight) == .turnPage(forward: false))

        let center = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 200, y: 400),
            viewportWidth: 400,
            timestampMs: 1_000,
            mode: .oneEdition,
            layoutMode: .paged,
            isRTL: true,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .page(hasSelection: false),
            priorTap: nil
        )
        #expect(TaiyakuBookTapRouter.decide(center) == .toggleHUD)

        // Selection suppresses page turns and HUD toggles.
        let selected = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 60, y: 400),
            viewportWidth: 400,
            timestampMs: 1_000,
            mode: .oneEdition,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .page(hasSelection: true),
            priorTap: nil
        )
        #expect(TaiyakuBookTapRouter.decide(selected) == .none)

        // Scroll mode toggles HUD instead of turning pages on outer thirds.
        let scrollEdge = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 20, y: 400),
            viewportWidth: 400,
            timestampMs: 1_000,
            mode: .oneEdition,
            layoutMode: .scroll,
            isRTL: false,
            hasHighlightedSentencePair: false,
            highlightedSentence: nil,
            hit: .page(hasSelection: false),
            priorTap: nil
        )
        #expect(TaiyakuBookTapRouter.decide(scrollEdge) == .toggleHUD)
    }

    @Test func testRouteParserDecodesEditionAndRejectsTraversalOrInvalidIndex() {
        let host = "abc-123"
        let docURL = TaiyakuBookRoute.documentURL(host: host)
        #expect(TaiyakuBookRoute.parse(docURL) == .document)

        let imgURL = TaiyakuBookRoute.imageURL(host: host, editionKey: "en/alt 1", imageIndex: 4)
        #expect(TaiyakuBookRoute.parse(imgURL) == .image(editionKey: "en/alt 1", imageIndex: 4))

        let percentURL = TaiyakuBookRoute.imageURL(host: host, editionKey: "en%25", imageIndex: 2)
        #expect(percentURL.absoluteString == "taiyaku-book://abc-123/image/en%2525/2")
        #expect(TaiyakuBookRoute.parse(percentURL) == .image(editionKey: "en%25", imageIndex: 2))
        #expect(TaiyakuBookRoute.parse(URL(string: "taiyaku-book://abc/image/en%25/2")!) == .image(editionKey: "en%", imageIndex: 2))

        #expect(TaiyakuBookRoute.parse(URL(string: "taiyaku-book://abc/image/./0")!) == nil)
        #expect(TaiyakuBookRoute.parse(URL(string: "taiyaku-book://abc/image/../0")!) == nil)
        #expect(TaiyakuBookRoute.parse(URL(string: "taiyaku-book://abc/image/%2e/0")!) == nil)
        #expect(TaiyakuBookRoute.parse(URL(string: "taiyaku-book://abc/image/%2e%2e/0")!) == nil)
        #expect(TaiyakuBookRoute.parse(URL(string: "taiyaku-book://abc/image/a%00b/0")!) == nil)
        #expect(TaiyakuBookRoute.parse(URL(string: "https://example.com/image/en/0")!) == nil)
        #expect(TaiyakuBookRoute.parse(URL(string: "taiyaku-book://abc/image/en/-1")!) == nil)
        #expect(TaiyakuBookRoute.parse(URL(string: "taiyaku-book://abc/image/en/notanint")!) == nil)
        #expect(TaiyakuBookRoute.parse(URL(string: "taiyaku-book://abc/other")!) == nil)
    }

    @Test func testReconciledReaderTargetBlockIndexDefaultsNilAndPreservesValue() {
        let legacy = ReconciledReaderTarget(editionKey: "en", pageIndex: 2)
        #expect(legacy.blockIndex == nil)

        let bookTarget = ReconciledReaderTarget(
            editionKey: "ja",
            pageIndex: 7,
            landAtEnd: false,
            bookProgress: 0.42,
            blockIndex: 7
        )
        #expect(bookTarget.blockIndex == 7)
        #expect(bookTarget.bookProgress == 0.42)
    }

    @Test func testIsSafeExternalURLAcceptsOnlyHTTPAndHTTPS() {
        #expect(TaiyakuBookTapRouter.isSafeExternalURL(URL(string: "https://example.org/book")!))
        #expect(TaiyakuBookTapRouter.isSafeExternalURL(URL(string: "HTTP://example.org/book")!))
        #expect(!TaiyakuBookTapRouter.isSafeExternalURL(URL(string: "javascript:alert(1)")!))
        #expect(!TaiyakuBookTapRouter.isSafeExternalURL(URL(string: "file:///etc/passwd")!))
        #expect(!TaiyakuBookTapRouter.isSafeExternalURL(URL(string: "data:text/html,hi")!))
    }
}
