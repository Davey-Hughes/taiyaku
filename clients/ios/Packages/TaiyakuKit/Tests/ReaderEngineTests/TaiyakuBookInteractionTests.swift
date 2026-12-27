import CoreModels
import Foundation
import Testing
@testable import ReaderEngine

struct TaiyakuBookInteractionTests {
    private static let views: [BookEditionViewMode] = [.oneEdition, .compare, .interlinear]
    private static let sentence = TaiyakuBookTapHit.sentence(editionKey: "ja", blockIndex: 2, sentenceIndex: 5)
    private static let margin = TaiyakuBookTapHit.page(hasSelection: false)

    /// What a tap at `x` on a page 1024 points wide does, in a book that is read from the right when `isRTL`.
    private func decide(
        x: Double,
        _ mode: BookEditionViewMode,
        _ layoutMode: BookLayoutMode = .paged,
        isRTL: Bool = false,
        isLit: Bool,
        isInTheMode: Bool = false,
        isMenuOpen: Bool = false,
        _ hit: TaiyakuBookTapHit
    ) -> TaiyakuBookTapDecision {
        TaiyakuBookTapRouter.decide(TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: x, y: 300),
            viewportWidth: 1024,
            mode: mode,
            layoutMode: layoutMode,
            isRTL: isRTL,
            hasHighlightedSentencePair: isLit,
            isHighlightMatchModeOn: isInTheMode,
            isMenuOpen: isMenuOpen,
            hit: hit
        ))
    }

    @Test(arguments: [sentence, margin])
    func compareEdgeTapsTurnAtOnce(_ hit: TaiyakuBookTapHit) {
        #expect(decide(x: 900, .compare, isLit: false, hit) == .turnPage(forward: true))
        #expect(decide(x: 80, .compare, isLit: false, hit) == .turnPage(forward: false))
    }

    @Test(arguments: views, [sentence, margin])
    func edgeTapTurnsWhileAPairIsLit(_ mode: BookEditionViewMode, _ hit: TaiyakuBookTapHit) {
        #expect(decide(x: 900, mode, isLit: true, hit) == .turnPage(forward: true))
        #expect(decide(x: 80, mode, isLit: true, hit) == .turnPage(forward: false))
        #expect(decide(x: 900, mode, isRTL: true, isLit: true, hit) == .turnPage(forward: false))
        #expect(decide(x: 80, mode, isRTL: true, isLit: true, hit) == .turnPage(forward: true))
    }

    @Test(arguments: views, [sentence, margin, .interlinear(sentenceIndex: 5, isHidden: false)])
    func middleTapPutsTheHighlightOut(_ mode: BookEditionViewMode, _ hit: TaiyakuBookTapHit) {
        #expect(decide(x: 512, mode, isLit: true, hit) == .clearSentenceHighlight)
        #expect(decide(x: 512, mode, isLit: false, hit) == .toggleHUD)
        #expect(decide(x: 512, mode, isRTL: true, isLit: true, hit) == .clearSentenceHighlight)
        for (x, isRTL) in [(80.0, false), (512, false), (900, false), (80, true), (512, true), (900, true)] {
            #expect(decide(x: x, mode, .scroll, isRTL: isRTL, isLit: true, hit) == .clearSentenceHighlight)
            #expect(decide(x: x, mode, .scroll, isRTL: isRTL, isLit: false, hit) == .toggleHUD)
        }
    }

    @Test(arguments: [BookLayoutMode.paged, .scroll], [false, true])
    func modeLightsATappedSentence(_ layout: BookLayoutMode, _ isLit: Bool) {
        for x in [80.0, 512, 900] {
            #expect(
                decide(x: x, .compare, layout, isLit: isLit, isInTheMode: true, Self.sentence)
                    == .lightSentencePair(editionKey: "ja", sentenceIndex: 5),
                "at \(x)"
            )
        }
    }

    @Test(arguments: views, [sentence, margin])
    func openMenuLeavesTapsAsTheyAreWithTheModeOff(_ mode: BookEditionViewMode, _ hit: TaiyakuBookTapHit) {
        #expect(decide(x: 900, mode, isLit: false, isMenuOpen: true, hit) == .turnPage(forward: true))
        #expect(decide(x: 80, mode, isLit: false, isMenuOpen: true, hit) == .turnPage(forward: false))
        #expect(decide(x: 512, mode, isLit: false, isMenuOpen: true, hit) == .toggleHUD)
    }

    @Test(arguments: [false, true])
    func modeTurnsNoPageByATap(_ isLit: Bool) {
        #expect(decide(x: 900, .compare, isLit: isLit, isInTheMode: true, Self.margin) == .none)
        #expect(decide(x: 80, .compare, isLit: isLit, isInTheMode: true, Self.margin) == .none)
        #expect(decide(x: 512, .compare, isLit: isLit, isInTheMode: true, Self.margin) == .toggleHUD)
        for x in [80.0, 512, 900] {
            #expect(decide(x: x, .compare, .scroll, isLit: isLit, isInTheMode: true, Self.margin) == .toggleHUD, "at \(x)")
        }
    }

    @Test(arguments: [BookLayoutMode.paged, .scroll], [false, true])
    func modeClosesTheMenuWithAnyTap(_ layout: BookLayoutMode, _ isLit: Bool) {
        for hit in [Self.sentence, Self.margin] {
            for x in [80.0, 512, 900] {
                #expect(
                    decide(x: x, .compare, layout, isLit: isLit, isInTheMode: true, isMenuOpen: true, hit) == .toggleHUD,
                    "\(hit) at \(x)"
                )
            }
        }
    }

    @Test(arguments: [BookLayoutMode.paged, .scroll], [false, true])
    func modeLeavesLinksFiguresAndSelectionsAlone(_ layout: BookLayoutMode, _ isLit: Bool) {
        let kept: [(TaiyakuBookTapHit, TaiyakuBookTapDecision)] = [
            (
                .linkInternal(editionKey: "en", blockIndex: 4, isNote: false),
                .followInternalLink(editionKey: "en", blockIndex: 4, isNote: false)
            ),
            (
                .image(editionKey: "ja", imageIndex: 2, alt: "Map", isFullPage: false),
                .openFigure(editionKey: "ja", imageIndex: 2, alt: "Map")
            ),
            (.page(hasSelection: true), .none),
        ]
        for (hit, decision) in kept {
            for x in [80.0, 512, 900] {
                for (isInTheMode, isMenuOpen) in [(false, false), (false, true), (true, false), (true, true)] {
                    #expect(
                        decide(x: x, .compare, layout, isLit: isLit, isInTheMode: isInTheMode, isMenuOpen: isMenuOpen, hit)
                            == decision,
                        "\(hit) at \(x)"
                    )
                }
            }
        }
    }

    @Test func testInterlinearHiddenLineTapTogglesReveal() {
        let hiddenLine = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 200, y: 260),
            viewportWidth: 390,
            mode: .interlinear,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            hit: .interlinear(sentenceIndex: 3, isHidden: true)
        )
        #expect(TaiyakuBookTapRouter.decide(hiddenLine) == .toggleInterlinearReveal(sentenceIndex: 3))

        // Footnote link routes immediately.
        let noteLink = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 360, y: 260),
            viewportWidth: 390,
            mode: .interlinear,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            hit: .linkInternal(editionKey: "en", blockIndex: 12, isNote: true)
        )
        #expect(
            TaiyakuBookTapRouter.decide(noteLink)
                == .followInternalLink(editionKey: "en", blockIndex: 12, isNote: true)
        )

        // Internal non-note link routes immediately.
        let chapterLink = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 360, y: 260),
            viewportWidth: 390,
            mode: .compare,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            hit: .linkInternal(editionKey: "en", blockIndex: 4, isNote: false)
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
            mode: .compare,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            hit: .linkExternal(httpsURL)
        )
        #expect(TaiyakuBookTapRouter.decide(externalLink) == .openExternalURL(httpsURL))

        let jsLink = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 360, y: 260),
            viewportWidth: 390,
            mode: .oneEdition,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            hit: .linkExternal(URL(string: "javascript:alert(1)")!)
        )
        #expect(TaiyakuBookTapRouter.decide(jsLink) == .none)

        // Figure tap routes directly to openFigure.
        let imageTap = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 200, y: 260),
            viewportWidth: 390,
            mode: .oneEdition,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            hit: .image(editionKey: "ja", imageIndex: 2, alt: "Map", isFullPage: false)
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
            mode: .oneEdition,
            layoutMode: .paged,
            isRTL: true,
            hasHighlightedSentencePair: false,
            hit: .sentence(editionKey: "ja", blockIndex: 1, sentenceIndex: 1)
        )
        #expect(TaiyakuBookTapRouter.decide(rtlLeft) == .turnPage(forward: true))

        let rtlRight = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 340, y: 400),
            viewportWidth: 400,
            mode: .oneEdition,
            layoutMode: .paged,
            isRTL: true,
            hasHighlightedSentencePair: false,
            hit: .page(hasSelection: false)
        )
        #expect(TaiyakuBookTapRouter.decide(rtlRight) == .turnPage(forward: false))

        let center = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 200, y: 400),
            viewportWidth: 400,
            mode: .oneEdition,
            layoutMode: .paged,
            isRTL: true,
            hasHighlightedSentencePair: false,
            hit: .page(hasSelection: false)
        )
        #expect(TaiyakuBookTapRouter.decide(center) == .toggleHUD)

        // Selection suppresses page turns and HUD toggles.
        let selected = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 60, y: 400),
            viewportWidth: 400,
            mode: .oneEdition,
            layoutMode: .paged,
            isRTL: false,
            hasHighlightedSentencePair: false,
            hit: .page(hasSelection: true)
        )
        #expect(TaiyakuBookTapRouter.decide(selected) == .none)

        // Scroll mode toggles HUD instead of turning pages on outer thirds.
        let scrollEdge = TaiyakuBookTapContext(
            location: TaiyakuBookTapPoint(x: 20, y: 400),
            viewportWidth: 400,
            mode: .oneEdition,
            layoutMode: .scroll,
            isRTL: false,
            hasHighlightedSentencePair: false,
            hit: .page(hasSelection: false)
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
