import Foundation
import Testing
@testable import ArchiveReader

@Suite(.timeLimit(.minutes(1)))
struct EPUBJapaneseDetectorEdgeTests {
    private func isVertical(css: String = "", html: String = "<html><body></body></html>") -> Bool {
        EPUBJapaneseDetector.declaresVerticalWriting(cssTexts: [css], htmlSamples: [html])
    }

    @Test func anUnknownWritingModeInTheMetadataLeavesTheQuestionToTheStylesheets() {
        let hint = EPUBJapaneseDetector.metadataVerticalHint(pageProgression: .default, primaryWritingMode: "upright")
        #expect(hint == nil)
    }

    // MARK: - Tags and attributes

    @Test(arguments: [
        #"<html style="writing-mode: vertical-rl"><body></body></html>"#,
        #"<html class = "vrtl"><body></body></html>"#,
        "<html lang=ja class=vrtl><body></body></html>",
    ])
    func theRootTagTurnsTheBookVerticalHoweverItsAttributesAreWritten(html: String) {
        #expect(isVertical(css: ".vrtl { writing-mode: vertical-rl; }", html: html))
    }

    @Test func aTagWhoseNameOnlyStartsLikeHTMLIsNotTheRoot() {
        let css = ".vrtl { writing-mode: vertical-rl; }"
        #expect(!isVertical(css: css, html: #"<html-note class="vrtl"></html-note><html><body></body></html>"#))
        #expect(isVertical(css: css, html: #"<html-note></html-note><html class="vrtl"><body></body></html>"#))
    }

    @Test func aTagWhoseNameOnlyStartsLikeStyleHoldsNoRules() {
        let html = """
        <html><styles>body { writing-mode: vertical-rl; }</styles><style>p { margin: 0; }</style><body></body></html>
        """
        #expect(!isVertical(html: html))
    }

    @Test func aStylesheetIsLinkedByALinkTagOnly() {
        let html = """
        <linked rel="stylesheet" href="other.css"><link rel="stylesheet" href="book.css"/>\
        <!-- <link rel="stylesheet" href="old.css"/>
        """
        #expect(EPUBJapaneseDetector.extractLinkedStylesheetHrefs(from: html) == ["book.css"])
    }

    // MARK: - Imports

    @Test(arguments: [
        "@import url(vertical.css);",
        "@import url( vertical.css ) screen;",
        #"@import url( "vertical.css" );"#,
    ])
    func anImportIsFoundHoweverItsAddressIsWritten(css: String) {
        #expect(EPUBJapaneseDetector.extractCSSImportHrefs(from: css) == ["vertical.css"])
    }

    @Test func aQuotationMarkInAnImportedNameDoesNotHideTheNextImport() {
        let css = #"@import "a\"@import 'b.css'.css"; @import "vertical.css";"#
        let hrefs = EPUBJapaneseDetector.extractCSSImportHrefs(from: css)
        #expect(hrefs.count == 2)
        #expect(hrefs.last == "vertical.css")
    }

    // MARK: - Rules

    @Test func aRuleForTheScreenCounts() {
        #expect(isVertical(css: "@media screen { html { writing-mode: vertical-rl; } }"))
    }

    @Test func aRuleForOneElementDoesNotTurnTheBook() {
        #expect(!isVertical(css: "p { writing-mode: vertical-rl; }"))
        #expect(!isVertical(css: "html table { writing-mode: vertical-rl; }"))
    }

    @Test func aWritingModeThatDoesNotExistChangesNothing() {
        #expect(isVertical(css: "html { writing-mode: vertical-rl; writing-mode: upright; }"))
        #expect(!isVertical(css: "html { writing-mode: horizontal-tb; writing-mode: upright; }"))
    }

    /// Each string holds an escaped quotation mark, and behind it a character that would open or close
    /// something if the string had ended there.
    @Test(arguments: [
        #"@namespace "\"{"; html { writing-mode: vertical-rl; }"#,
        #"p::before { content: "\"/*"; } html { writing-mode: vertical-rl; }"#,
        #"p::before { content: "\"}"; } html { writing-mode: vertical-rl; }"#,
    ])
    func aStringWithAnEscapedQuotationMarkHidesNoLaterRule(css: String) {
        #expect(isVertical(css: css))
    }

    @Test(arguments: [
        #"html { quotes: "{"; writing-mode: vertical-rl; & p { margin: 0; } }"#,
        #"html { quotes: "\"{"; writing-mode: vertical-rl; & p { margin: 0; } }"#,
        #"html { writing-mode: vertical-rl; & p { content: "}"; writing-mode: horizontal-tb; } }"#,
        #"html { writing-mode: vertical-rl; & p { content: "\"}"; writing-mode: horizontal-tb; } }"#,
    ])
    func aBraceInAStringDoesNotMixARuleWithTheRulesInsideIt(css: String) {
        #expect(isVertical(css: css))
    }
}
