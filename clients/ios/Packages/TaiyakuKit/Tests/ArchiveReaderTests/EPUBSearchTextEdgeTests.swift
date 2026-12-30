import Foundation
import Testing
@testable import ArchiveReader

@Suite(.timeLimit(.minutes(1)))
struct EPUBSearchTextEdgeTests {
    // MARK: - Folding and offsets

    /// A zero-width space ends the letter before it, so the voiced sound mark behind it stands alone.
    @Test func aMatchOnAMarkBehindAZeroWidthSpaceStartsAtTheSpace() throws {
        let text = EPUBSearchQueryRules.fold("か\u{200B}\u{3099}き")
        #expect(text.folded.utf16.elementsEqual("か\u{200B}\u{3099}き".utf16))
        #expect(text.originalUTF16Range(forFoldedUTF16Range: 0..<1) == 0..<1)
        #expect(text.originalUTF16Range(forFoldedUTF16Range: 2..<3) == 1..<3)
        #expect(text.originalUTF16Range(forFoldedUTF16Range: 3..<4) == 3..<4)
    }

    @Test func aStrayVariationSelectorIsNotSearchedAndMovesNoMatch() {
        let text = EPUBSearchQueryRules.fold("a\n\u{FE0F}b")
        #expect(text.folded == "a\nb")
        #expect(text.originalUTF16Range(forFoldedUTF16Range: 2..<3) == 3..<4)
    }

    @Test func aDotAboveALetterOtherThanIStaysInTheText() {
        let folded = EPUBSearchQueryRules.fold("Q\u{0307}I\u{0307}").folded
        #expect(Array(folded.unicodeScalars) == ["q", "\u{0307}", "i"])
    }

    @Test func anEmptyRangeBehindTheLastLetterMapsToTheEndOfTheText() {
        let text = EPUBSearchQueryRules.fold("Straße")
        let end = text.folded.utf16.count
        #expect(text.originalUTF16Range(forFoldedUTF16Range: end..<end) == 6..<6)
    }

    // MARK: - Bytes and prologs

    @Test func anEmptyChapterHasEmptyTextWhereAPictureHasNone() {
        #expect(EPUBTextExtractor.extractVisibleText(from: Data(), mediaType: "text/html") == "")
        #expect(EPUBTextExtractor.extractVisibleText(from: Data(), mediaType: "image/png") == nil)
    }

    @Test func aChapterWithAByteOrderMarkKeepsItsFirstLetter() {
        let data = Data([0xEF, 0xBB, 0xBF]) + Data("Été &amp; hiver".utf8)
        #expect(EPUBTextExtractor.extractVisibleText(from: data, mediaType: "text/html") == "Été & hiver")
    }

    @Test func aByteOrderMarkIsNotPartOfTheText() {
        let text = EPUBTextExtractor.extractVisibleText(fromHTML: "\u{FEFF}Tea &mdash; two cups")
        #expect(text == "Tea \u{2014} two cups")
    }

    @Test(arguments: [
        "<?xml version=\"1.0\"<p>Text</p>",
        "<!DOCTYPE html [ <html><body><p>Text</p></body></html>",
    ])
    func aPrologThatNeverClosesDoesNotTakeTheChapterWithIt(html: String) {
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: html) == "Text")
    }

    @Test func aChapterWhoseTagsCarryAPrefixReadsTheSame() {
        let html = """
        <h:html xmlns:h="http://www.w3.org/1999/xhtml"><h:head><h:title>Hidden</h:title></h:head>\
        <h:body><h:p>One</h:p><h:p>Two</h:p></h:body></h:html>
        """
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: html) == "One Two")
    }

    // MARK: - Markup cut off or left open

    @Test(arguments: [
        ("<p>Shown<!-- hidden", "Shown"),
        ("<p>Shown</p><?php hidden", "Shown"),
        ("<p>Shown</p hidden", "Shown"),
        ("<p>Shown <img alt=\"hidden", "Shown"),
        ("<p>Shown<script>write('</p>hidden", "Shown"),
        ("<p>Shown<script>write('</p>hidden')</script ", "Shown"),
        ("<p>Shown <![CDATA[a < b", "Shown a < b"),
        ("<p>Shown <", "Shown <"),
    ])
    func aChapterCutOffInItsMarkupShowsOnlyItsText(html: String, text: String) {
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: html) == text)
    }

    @Test(arguments: [
        "1 < 2 and 3 > 2",
        "I <\u{2764}\u{FE0F} books",
    ])
    func aLessThanSignThatOpensNoTagIsText(text: String) {
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: "<p>\(text)<br></p>") == text)
    }

    @Test func aScriptEndsAtItsOwnClosingTagOnly() {
        let html = "<p>One</p><script>hidden(\"</scripts>\"); hidden()</script\n><p>Two&hellip;</p>"
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: html) == "One Two\u{2026}")
    }

    @Test func aStrayClosingTagEndsNothingElse() {
        let html = "<svg>hidden</i>hidden</svg><p>Shown&hellip;</p>"
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: html) == "Shown\u{2026}")
    }

    @Test func textBehindABodyInsideTheBodyIsStillRead() {
        let html = "<html><body><p>One</p><body><p>Two</p></body><p>Three</p></body></html>"
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: html) == "One Two Three")
    }

    // MARK: - Character references

    @Test(arguments: [
        "Fish & chips",
        "R&D",
        "Salt &",
        "&;",
        "&nosuchname;",
        "&anameofmorethansixteenletters;",
        "&#xZZ;",
    ])
    func anAmpersandThatStartsNoReferenceIsText(text: String) {
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: "<br>\(text)") == text)
    }

    @Test(arguments: ["&#0;", "&#xD800;", "&#x110000;"])
    func aReferenceToNoCharacterShowsTheReplacementCharacter(reference: String) {
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: "<br>a\(reference)b") == "a\u{FFFD}b")
    }

    // MARK: - White space

    @Test func aLoneCarriageReturnInPreformattedTextIsALineFeed() {
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: "<br><pre>a\rb</pre>") == "a\nb")
    }

    @Test func aSpaceBetweenAWordAndItsReadingDoesNotSplitTheWord() {
        let html = "<p><ruby>漢 <rt>かん</rt></ruby>字</p>"
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: html) == "漢字")
    }
}
