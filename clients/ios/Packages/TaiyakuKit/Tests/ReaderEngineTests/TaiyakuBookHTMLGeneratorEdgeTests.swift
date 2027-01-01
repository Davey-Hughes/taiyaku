import CoreModels
import Foundation
import TaiyakuAPI
import Testing
@testable import ReaderEngine

@Suite(.timeLimit(.minutes(1)))
struct TaiyakuBookHTMLGeneratorEdgeTests {
    // MARK: - Editions that are not there

    @Test(arguments: [BookEditionViewMode.compare, .interlinear], [nil, "fr"])
    func anEditionWithoutItsCompanionIsShownAlone(mode: BookEditionViewMode, companion: String?) {
        let book = Self.book(["en": Self.edition([Self.block("One.")]), "ja": Self.edition([Self.block("一。")])])
        let alone = Self.body(of: book, mode: .oneEdition)
        #expect(alone.contains("One."))
        #expect(Self.body(of: book, mode: mode, companion: companion) == alone)
    }

    @Test(arguments: BookEditionViewMode.allCases)
    func anEditionTheBookDoesNotHaveLeavesThePageEmpty(mode: BookEditionViewMode) {
        let book = Self.book(["en": Self.edition([Self.block("One.")]), "ja": Self.edition([Self.block("一。")])])
        #expect(Self.body(of: book, mode: mode, active: "fr", companion: "ja").isEmpty)
    }

    // MARK: - Figures

    @Test func figuresAfterTheLastBlockCloseTheBookInTheirOrder() {
        let edition = Self.edition(
            [Self.block("One."), Self.block("Two.")],
            figures: [
                TaiyakuBookFigure(before: 2, image: 5, alt: ""),
                TaiyakuBookFigure(before: 1, image: 4, alt: ""),
                TaiyakuBookFigure(before: 2, image: 6, alt: ""),
            ]
        )
        #expect(Self.outline(Self.body(of: Self.book(["en": edition]), mode: .oneEdition))
            == ["block 0", "image en/4", "block 1", "image en/5", "image en/6"])
    }

    @Test func figuresAfterTheLastBlockStandInTheLastRowOfTheirOwnEdition() {
        let book = Self.book(
            [
                "ja": Self.edition(
                    [Self.block("一。"), Self.block("二。")],
                    figures: [
                        TaiyakuBookFigure(before: 2, image: 5, alt: ""),
                        TaiyakuBookFigure(before: 2, image: 6, alt: ""),
                    ]
                ),
                "en": Self.edition(
                    [Self.block("One."), Self.block("Two.")],
                    figures: [TaiyakuBookFigure(before: 2, image: 7, alt: "")]
                ),
            ],
            hub: "ja",
            alignments: [TaiyakuBookAlignment(to: "en", links: [[0, 1, 0, 1], [1, 2, 1, 2]], sentences: [])]
        )
        let rows = Self.body(of: book, mode: .compare, active: "ja", companion: "en")
            .components(separatedBy: "<div class=\"taiyaku-row\"")
            .dropFirst()
            .map { row in row.components(separatedBy: "data-column=\"companion\"").map(Self.outline) }
        #expect(rows == [
            [["block 0"], ["block 0"]],
            [["block 1", "image ja/5", "image ja/6"], ["block 1", "image en/7"]],
        ])
    }

    /// The page is cut before its pictures have come, so a page needs the shape of a figure; a scrolled text does not.
    @Test(arguments: [
        (BookLayoutMode.paged, 300, false, " width=\"300\" height=\"200\" style=\"--figure-ratio: 1.5000;\""),
        (.scroll, 300, false, ""),
        (.paged, 300, true, ""),
        (.paged, 0, false, ""),
    ])
    func aFigureBetweenPagesKeepsItsShapeUntilItsPictureHasCome(
        layout: BookLayoutMode,
        width: Int,
        isFullPage: Bool,
        size: String
    ) {
        let figure = TaiyakuBookFigure(
            before: 0, image: 1, alt: "Map", isFullPage: isFullPage, width: width, height: 200
        )
        let body = Self.body(
            of: Self.book(["en": Self.edition([Self.block("One.")], figures: [figure])]),
            mode: .oneEdition,
            preferences: BookReaderPreferences(layoutMode: layout)
        )
        #expect(body.contains("alt=\"Map\"\(size) decoding=\"async\">"))
    }

    // MARK: - Pictures that are links

    @Test(arguments: [
        (
            "", TaiyakuBookLinkTarget(note: true, block: 9),
            "<a aria-label=\"Open note\" role=\"link\" tabindex=\"0\" data-link=\"1\" data-link-edition=\"en\""
                + " data-link-block=\"9\" data-link-note=\"1\">"
        ),
        (
            "", TaiyakuBookLinkTarget(note: false, block: 3),
            "<a aria-label=\"Open link\" role=\"link\" tabindex=\"0\" data-link=\"1\" data-link-edition=\"en\""
                + " data-link-block=\"3\">"
        ),
        (
            "The \"old\" map", TaiyakuBookLinkTarget(note: false, url: "https://example.com/?a=1&b=2"),
            "<a aria-label=\"The &quot;old&quot; map\" href=\"https://example.com/?a=1&amp;b=2\" target=\"_blank\""
                + " rel=\"noopener noreferrer\" data-link=\"1\" data-link-url=\"https://example.com/?a=1&amp;b=2\">"
        ),
    ])
    func aPictureThatIsALinkSaysWhatItOpensAndLeadsThere(
        alt: String,
        link: TaiyakuBookLinkTarget,
        opening: String
    ) {
        let figure = TaiyakuBookFigure(before: 0, image: 1, alt: alt, link: link)
        let body = Self.body(
            of: Self.book(["en": Self.edition([Self.block("One.")], figures: [figure])]),
            mode: .oneEdition
        )
        // The limits of the picture stand last in the figure's tag.
        #expect(body.contains("<figure class=\"taiyaku-figure\" data-figure=\"1\" style=\"--figure-max-block: "))
        #expect(body.contains(" !important\">\(opening)<img src="))

        let inText = Self.text(
            of: Self.block("One.", marks: [.image(start: 0, end: 0, image: 1, alt: alt, link: link)])
        )
        #expect(inText.hasPrefix("<span data-sentence=\"0\">\(opening)<img class=\"taiyaku-inline-image\""))
    }

    @Test func aLinkWithoutAWebAddressLeadsNowhere() {
        let target = TaiyakuBookLinkTarget(note: false, url: "chapter2.xhtml")
        #expect(Self.text(of: Self.block("One.", marks: [.link(start: 0, end: 4, target: target)]))
            == "<span data-sentence=\"0\"><a data-link=\"1\">One.</a></span>")
    }

    // MARK: - The text of a block

    @Test func textBetweenSentencesIsKeptAndBelongsToNone() {
        #expect(Self.text(of: Self.block("– A. & B.", sentences: [[2, 4], [7, 9]]))
            == "– <span data-sentence=\"0\">A.</span> &amp; <span data-sentence=\"1\">B.</span>")
    }

    @Test func aBlockThatIsOnlyAPictureShowsItOnce() {
        let block = Self.block("", sentences: [], marks: [.image(start: 0, end: 0, image: 3, alt: "", link: nil)])
        #expect(Self.outline(Self.text(of: block)) == ["image en/3"])
    }

    @Test func aShortNumberStandsUprightWithinTheVerticalTextAroundIt() {
        #expect(Self.text(of: Self.block("第12話<3"), isVertical: true)
            == "<span data-sentence=\"0\">第<span class=\"taiyaku-upright\">12</span>話&lt;"
            + "<span class=\"taiyaku-upright\">3</span></span>")
    }

    // MARK: - The translation under a sentence

    @Test(arguments: [
        (TaiyakuBookMark.italic(start: 0, end: 9), "<i>", "</i>"),
        (.bold(start: 0, end: 9), "<b>", "</b>"),
        (.sup(start: 0, end: 9), "<sup>", "</sup>"),
        (.sub(start: 0, end: 9), "<sub>", "</sub>"),
        (
            .link(start: 0, end: 9, target: TaiyakuBookLinkTarget(note: false, block: 7)),
            "<a role=\"link\" tabindex=\"0\" data-link=\"1\" data-link-edition=\"en\" data-link-block=\"7\">", "</a>"
        ),
    ])
    func aMarkOverTwoSentencesIsOnTheTranslationOfEach(mark: TaiyakuBookMark, open: String, close: String) {
        #expect(Self.translations(Self.block("One. Two.", sentences: [[0, 4], [5, 9]], marks: [mark]))
            == ["\(open)One.\(close)", "\(open)Two.\(close)"])
    }

    @Test(arguments: [
        (TaiyakuBookMark.italic(start: 6, end: 8), "T<i>wo</i>."),
        (.bold(start: 6, end: 8), "T<b>wo</b>."),
        (.sup(start: 6, end: 8), "T<sup>wo</sup>."),
        (.sub(start: 6, end: 8), "T<sub>wo</sub>."),
        (
            .link(start: 6, end: 8, target: TaiyakuBookLinkTarget(note: false, url: "https://example.com/")),
            "T<a href=\"https://example.com/\" target=\"_blank\" rel=\"noopener noreferrer\" data-link=\"1\""
                + " data-link-url=\"https://example.com/\">wo</a>."
        ),
    ])
    func aMarkInOneSentenceIsOnItsTranslationAlone(mark: TaiyakuBookMark, second: String) {
        #expect(Self.translations(Self.block("One. Two.", sentences: [[0, 4], [5, 9]], marks: [mark]))
            == ["One.", second])
    }

    @Test func aReadingStandsOnceInTheTranslationWhereItsWordBegins() {
        let block = Self.block(
            "漢字仮名", sentences: [[0, 2], [2, 4]], marks: [.ruby(start: 0, end: 3, reading: "かんじか")]
        )
        #expect(Self.translations(block)
            == ["<ruby>漢字<rt data-aside>かんじか</rt></ruby>", "仮名"])
    }

    @Test func aPictureOnTheBoundaryOfTwoSentencesIsInOneTranslation() {
        let block = Self.block(
            "One.Two.",
            sentences: [[0, 4], [4, 8]],
            marks: [0, 4, 8].map { .image(start: $0, end: $0, image: $0, alt: "", link: nil) }
        )
        #expect(Self.translations(block).map(Self.outline) == [["image en/0"], ["image en/4", "image en/8"]])
    }

    @Test func aSentenceWithoutItsEndDoesNotShiftTheTranslationsAfterIt() {
        #expect(Self.translations(Self.block("One. Two.", sentences: [[0], [5, 9]])) == ["", "Two."])
    }

    // MARK: - The style

    @Test(arguments: [
        (BookEditionViewMode.oneEdition, 1200.0, "740px"),
        (.compare, 759, "740px"),
        (.compare, 760, "1280px"),
    ])
    func scrolledTextIsNoWiderThanItCanBeRead(mode: BookEditionViewMode, width: Double, widest: String) {
        let preferences = BookReaderPreferences(marginSize: .wide, layoutMode: .scroll)
        let geometry = TaiyakuBookHTMLGenerator.makePageGeometry(
            mode: mode,
            preferences: preferences,
            viewport: BookViewportMetrics(width: width, height: 844, topInset: 60, bottomInset: 30),
            isVertical: false
        )
        #expect(geometry.html == [:])
        #expect(geometry.body == [
            "max-width": widest,
            "padding-top": "60.00px",
            "padding-right": "38.00px",
            "padding-bottom": "30.00px",
            "padding-left": "38.00px",
        ])
        let rules = Self.rules(preferences, mode: mode, width: width)
        #expect(rules["body"]?.contains("margin: 0 auto !important;") == true)
        #expect(rules["html"]?.contains("height: auto !important;") == true)
    }

    @Test(arguments: [
        (BookTextAlignment.publisher, nil, nil),
        (.leading, "text-align: start;", "hyphens: manual;"),
        (.justified, "text-align: justify;", "hyphens: auto;"),
    ] as [(BookTextAlignment, String?, String?)])
    func paragraphsAreAlignedAsChosen(alignment: BookTextAlignment, align: String?, hyphens: String?) {
        let rule = Self.rules(BookReaderPreferences(textAlignment: alignment))["p, li, dd, blockquote"]
        #expect((rule == nil) == (align == nil))
        if let rule, let align, let hyphens {
            #expect(rule.contains(align))
            #expect(rule.contains("\n  \(hyphens)"))
        }
    }

    @Test func aBookWithoutAChosenFontIsSetInASerif() {
        #expect(Self.rules(BookReaderPreferences(fontFamily: .publisher))["html, body"]?
            .contains("font-family: ui-serif, Georgia, serif;") == true)
    }

    // MARK: - Helpers

    private static func block(
        _ text: String,
        sentences: [[Int]]? = nil,
        marks: [TaiyakuBookMark] = []
    ) -> TaiyakuBookBlock {
        TaiyakuBookBlock(
            text: text, heading: false, sentences: sentences ?? [[0, text.utf16.count]], marks: marks
        )
    }

    private static func edition(
        _ blocks: [TaiyakuBookBlock],
        figures: [TaiyakuBookFigure] = []
    ) -> TaiyakuBookEdition {
        TaiyakuBookEdition(label: "Edition", blocks: blocks, documentStarts: [0], figures: figures)
    }

    private static func book(
        _ editions: [String: TaiyakuBookEdition],
        hub: String? = nil,
        alignments: [TaiyakuBookAlignment] = []
    ) -> TaiyakuBookDocument {
        TaiyakuBookDocument(title: "Book", hub: hub, editions: editions, alignments: alignments)
    }

    /// What stands between the document's body tags.
    private static func body(
        of book: TaiyakuBookDocument,
        mode: BookEditionViewMode,
        active: String = "en",
        companion: String? = nil,
        preferences: BookReaderPreferences = .default
    ) -> String {
        let html = TaiyakuBookHTMLGenerator.renderDocument(
            book: book,
            mode: mode,
            activeEditionKey: active,
            companionEditionKey: companion,
            preferences: preferences,
            viewport: BookViewportMetrics(width: 390, height: 844),
            isVertical: false,
            schemeHost: "host",
            hideInterlinearTranslation: false,
            reduceMotion: false
        )
        return html.firstMatch(of: #/(?s)<body [^>]*>\n(.*)\n</body>/#).map { String($0.1) } ?? "no body"
    }

    private static func text(of block: TaiyakuBookBlock, isVertical: Bool = false) -> String {
        let html = TaiyakuBookHTMLGenerator.renderBlockHTML(
            block: block,
            editionKey: "en",
            blockIndex: 0,
            firstSentenceIndex: 0,
            schemeHost: "host",
            isVertical: isVertical
        )
        return html.firstMatch(of: #/<span data-text>(.*)</span></p>/#).map { String($0.1) } ?? "no text"
    }

    /// The blocks and pictures of a piece of the page, in the order they stand in.
    private static func outline(_ html: String) -> [String] {
        html.matches(of: #/<p data-block="(\d+)"|src="taiyaku-book://host/image/([^"]+)"/#).map { match in
            match.1.map { "block \($0)" } ?? "image \(match.2 ?? "")"
        }
    }

    /// What stands under each sentence of a text in two sentences whose translation is `translation`.
    private static func translations(_ translation: TaiyakuBookBlock) -> [String] {
        let book = book(
            ["ja": edition([block("一。二。", sentences: [[0, 2], [2, 4]])]), "en": edition([translation])],
            hub: "ja",
            alignments: [
                TaiyakuBookAlignment(to: "en", links: [[0, 1, 0, 1]], sentences: [[0, 1, 0, 1], [1, 2, 1, 2]]),
            ]
        )
        return body(of: book, mode: .interlinear, active: "ja", companion: "en")
            .matches(of: #/data-interlinear="\d"[^>]*>(.*?)</span>/#)
            .map { String($0.1) }
    }

    /// The declarations of the stylesheet by selector.
    private static func rules(
        _ preferences: BookReaderPreferences,
        mode: BookEditionViewMode = .oneEdition,
        width: Double = 390
    ) -> [String: String] {
        let css = TaiyakuBookHTMLGenerator.makeStyleCSS(
            mode: mode,
            preferences: preferences,
            viewport: BookViewportMetrics(width: width, height: 844, topInset: 60, bottomInset: 30),
            isVertical: false,
            hideInterlinearTranslation: false,
            reduceMotion: false
        )
        return Dictionary(
            css.matches(of: #/(?m)^([^\s{}][^{}\n]*) \{([^}]*)\}/#).map { (String($0.1), String($0.2)) },
            uniquingKeysWith: +
        )
    }
}
