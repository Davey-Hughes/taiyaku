import Foundation
import Testing
@testable import ArchiveReader

struct EPUBSearchTextTests {
    @Test func testQuerySearchabilityRules() {
        #expect(EPUBSearchQueryRules.isSearchable("") == false)
        #expect(EPUBSearchQueryRules.isSearchable(" ") == false)
        #expect(EPUBSearchQueryRules.isSearchable("   \t\n  ") == false)
        #expect(EPUBSearchQueryRules.isSearchable("a") == false)
        #expect(EPUBSearchQueryRules.isSearchable(" a ") == false)
        #expect(EPUBSearchQueryRules.isSearchable("・") == false)
        #expect(EPUBSearchQueryRules.isSearchable("「") == false)

        #expect(EPUBSearchQueryRules.isSearchable("ab") == true)
        #expect(EPUBSearchQueryRules.isSearchable("a b") == true)
        #expect(EPUBSearchQueryRules.isSearchable("x\u{0301}") == true)
        #expect(EPUBSearchQueryRules.isSearchable("漢") == true)
        #expect(EPUBSearchQueryRules.isSearchable("あ") == true)
        #expect(EPUBSearchQueryRules.isSearchable("ア") == true)
        #expect(EPUBSearchQueryRules.isSearchable("한") == true)
        #expect(EPUBSearchQueryRules.isSearchable("ㄅ") == true)
        #expect(EPUBSearchQueryRules.isSearchable("𠮷") == true)

        #expect(EPUBSearchQueryRules.normalizeQueryWhitespace("  quick \n\t  brown   fox  ") == "quick brown fox")
        #expect(EPUBSearchQueryRules.isCJKLetter("漢".unicodeScalars.first!) == true)
        #expect(EPUBSearchQueryRules.isCJKLetter("・".unicodeScalars.first!) == false)
        #expect(EPUBSearchQueryRules.isCJKLetter("「".unicodeScalars.first!) == false)
        #expect(EPUBSearchQueryRules.isCJKLetter("a".unicodeScalars.first!) == false)
    }

    @Test func testFoldingAndUTF16OffsetMapping() {
        #expect(EPUBSearchQueryRules.fold("ｶﾞ").folded == "ガ")
        #expect(EPUBSearchQueryRules.fold("ＡＢ").folded == "ab")
        #expect(EPUBSearchQueryRules.fold("㈱").folded == "(株)")
        #expect(EPUBSearchQueryRules.fold("ß").folded == "ss")
        #expect(EPUBSearchQueryRules.fold("ς").folded == "σ")
        #expect(EPUBSearchQueryRules.fold("ı").folded == "i")
        #expect(EPUBSearchQueryRules.fold("i\u{0307}").folded == "i")
        #expect(EPUBSearchQueryRules.fold("漢\u{FE0E}字\u{FE0F}").folded == "漢字")

        // "Straße" -> "strasse": 'ß' at original UTF-16 [4, 5) maps from folded [4, 6)
        let strasse = EPUBSearchQueryRules.fold("Straße")
        #expect(strasse.original == "Straße")
        #expect(strasse.folded == "strasse")
        #expect(strasse.utf16StartMap.count == strasse.folded.utf16.count)
        #expect(strasse.utf16EndMap.count == strasse.folded.utf16.count)
        let ssFoldedRange = strasse.folded.range(of: "ss")!
        let ssUTF16Start = ssFoldedRange.lowerBound.utf16Offset(in: strasse.folded)
        let ssUTF16End = ssFoldedRange.upperBound.utf16Offset(in: strasse.folded)
        let mappedStrasse = strasse.originalUTF16Range(forFoldedUTF16Range: ssUTF16Start..<ssUTF16End)
        #expect(mappedStrasse == 4..<5)
        #expect(strasse.originalUTF16Range(forFoldedUTF16Range: 0..<strasse.folded.utf16.count) == 0..<6)

        // "ｶﾞﾗｽ" -> "ガラス": 'ｶﾞ' is original UTF-16 [0, 2), folded 'ガ' is [0, 1)
        let garasu = EPUBSearchQueryRules.fold("ｶﾞﾗｽ")
        #expect(garasu.folded == "ガラス")
        #expect(garasu.folded.utf16.count == 3)
        #expect(garasu.utf16StartMap == [0, 2, 3])
        #expect(garasu.utf16EndMap == [2, 3, 4])
        #expect(garasu.originalUTF16Range(forFoldedUTF16Range: 0..<1) == 0..<2)
        #expect(garasu.originalUTF16Range(forFoldedUTF16Range: 1..<2) == 2..<3)
        #expect(garasu.originalUTF16Range(forFoldedUTF16Range: 0..<3) == 0..<4)

        // "㈱東京" -> "(株)東京": '㈱' is original UTF-16 [0, 1), folded '(株)' is [0, 3)
        let kabuTokyo = EPUBSearchQueryRules.fold("㈱東京")
        #expect(kabuTokyo.folded == "(株)東京")
        #expect(kabuTokyo.originalUTF16Range(forFoldedUTF16Range: 1..<2) == 0..<1)
        #expect(kabuTokyo.originalUTF16Range(forFoldedUTF16Range: 0..<3) == 0..<1)
        #expect(kabuTokyo.originalUTF16Range(forFoldedUTF16Range: 3..<5) == 1..<3)

        // Astral CJK scalar (U+20BB7 = 2 UTF-16 units)
        let yoshinoya = EPUBSearchQueryRules.fold("𠮷野家")
        #expect(yoshinoya.folded == "𠮷野家")
        #expect(yoshinoya.originalUTF16Range(forFoldedUTF16Range: 0..<2) == 0..<2)
        #expect(yoshinoya.originalUTF16Range(forFoldedUTF16Range: 2..<4) == 2..<4)
    }

    @Test func testExtractsVisibleTextSkippingRubyHeadScriptStyleAndSVG() {
        #expect(EPUBTextExtractor.isSearchableMediaType("application/xhtml+xml") == true)
        #expect(EPUBTextExtractor.isSearchableMediaType("text/html") == true)
        #expect(EPUBTextExtractor.isSearchableMediaType("Application/XHTML+XML; charset=utf-8") == true)
        #expect(EPUBTextExtractor.isSearchableMediaType("image/png") == false)
        #expect(EPUBTextExtractor.isSearchableMediaType("image/svg+xml") == false)
        #expect(EPUBTextExtractor.isSearchableMediaType("text/css") == false)

        let xhtml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <head>
            <title>Ignored Title</title>
            <style>body { color: black; }</style>
            <script>console.log("ignored");</script>
          </head>
          <body>
            <noscript>Enable JS</noscript>
            <svg xmlns="http://www.w3.org/2000/svg"><text>SVG Text</text></svg>
            <p><ruby>
          漢<rp>(</rp><rt>かん</rt><rp>)</rp>
          字<rt>じ</rt>
        </ruby></p>
          </body>
        </html>
        """

        let extracted = EPUBTextExtractor.extractVisibleText(fromHTML: xhtml)
        #expect(extracted == "漢字")

        let dataExtracted = EPUBTextExtractor.extractVisibleText(
            from: Data(xhtml.utf8),
            mediaType: "application/xhtml+xml"
        )
        #expect(dataExtracted == "漢字")
        #expect(EPUBTextExtractor.extractVisibleText(from: Data("<svg/>".utf8), mediaType: "image/svg+xml") == nil)
    }

    @Test func testWhitespaceCollapsingBlockBoundariesAndPrePreservation() {
        let paragraphs = "<p>quick\n   brown\tfox</p><p>jumps</p>"
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: paragraphs) == "quick brown fox jumps")

        let preHTML = "<pre>a   b\nc</pre>"
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: preHTML) == "a   b\nc")

        let codeHTML = "<p>use <code>x   y</code> now</p>"
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: codeHTML) == "use x   y now")

        let mixed = "<div><h1>Title</h1><p>one</p><blockquote>two</blockquote><ul><li>three</li></ul><p>line1<br/>line2</p></div>"
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: mixed) == "Title one two three line1 line2")
    }

    @Test func testMalformedHTML5FallbackAndEntityDecoding() {
        let html = """
        <!DOCTYPE html>
        <html>
        <head><title>Hidden</title></head>
        <body>
          <!-- ignored -->
          <p>First&nbsp;line<br>Second <img src="a.jpg"> line&mdash;dash&hellip;quote&rsquo;s &#8212; &#x3042;
          <script>if (a < b) { alert("ignored"); }</script>
        </body>
        </html>
        """

        let extracted = EPUBTextExtractor.extractVisibleText(fromHTML: html)
        #expect(!extracted.contains("ignored"))
        #expect(!extracted.contains("Hidden"))
        #expect(!extracted.contains("a.jpg"))
        #expect(!extracted.contains("<br"))
        #expect(!extracted.contains("<img"))
        #expect(!extracted.contains("&nbsp;"))
        #expect(!extracted.contains("&mdash;"))
        #expect(!extracted.contains("&hellip;"))
        #expect(!extracted.contains("&rsquo;"))
        #expect(!extracted.contains("&#8212;"))
        #expect(!extracted.contains("&#x3042;"))
        #expect(extracted == "First line Second line—dash…quote’s — あ")

        // UTF-16 and ISO-Latin-1 decoding
        let utf16Data = "<p>Café 東京</p>".data(using: .utf16)!
        #expect(EPUBTextExtractor.extractVisibleText(from: utf16Data, mediaType: "text/html") == "Café 東京")

        let latin1Data = "<p>Café</p>".data(using: .isoLatin1)!
        #expect(EPUBTextExtractor.extractVisibleText(from: latin1Data, mediaType: "text/html") == "Café")
    }

    @Test func testFallbackSelfClosingNonVoidTagsDoNotLeakSkipOrPreState() {
        let xhtmlWithEntities = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <body>
            <svg class="ornament" viewBox="0 0 10 10"/>
            <script src="app.js"/>
            <style/>
            <rt/>
            <code/>
            <pre/>
            <p>After&nbsp;ornament   and   spaces</p>
          </body>
        </html>
        """

        let extracted = EPUBTextExtractor.extractVisibleText(fromHTML: xhtmlWithEntities)
        #expect(extracted == "After ornament and spaces")
    }

    @Test func testHTML5OmittedHeadCloseAndXMLStylesheetPI() {
        let omittedHeadClose = "<html><head><title>Ignored</title><body><p>Visible text</p></body></html>"
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: omittedHeadClose) == "Visible text")

        let omittedHeadWithPreAndStyle = """
        <!DOCTYPE html>
        <html>
        <head><title>Ignored</title><style>p { color: red; }</style><pre>head pre
        <body>
          <p>Body   text</p>
        </body>
        """
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: omittedHeadWithPreAndStyle) == "Body text")

        let stylesheetXHTML = """
        <?xml-stylesheet type="text/css" href="style.css"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <head><title>Ignored</title></head>
          <body><p>Styled text</p></body>
        </html>
        """
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: stylesheetXHTML) == "Styled text")

        let stylesheetHTML5Fallback = """
        <?xml-stylesheet type="text/css" href="style.css"?>
        <html>
          <head><title>Ignored</title>
          <body><p>Styled&nbsp;text</p></body>
        </html>
        """
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: stylesheetHTML5Fallback) == "Styled text")
    }

    @Test func testSupplementaryVariationSelectorsWin1252EntitiesCDATAAndOOBUTF16Ranges() {
        // Ideographic Variation Selector (U+E0100) stripped during folding.
        let ivs = "葛\u{E0100}飾"
        let foldedIVS = EPUBSearchQueryRules.fold(ivs)
        #expect(foldedIVS.folded == "葛飾")
        #expect(foldedIVS.originalUTF16Range(forFoldedUTF16Range: 0..<1) == 0..<3)
        #expect(foldedIVS.originalUTF16Range(forFoldedUTF16Range: 1..<2) == 3..<4)

        // Empty and out-of-bounds folded UTF-16 ranges clamp cleanly without trapping.
        #expect(foldedIVS.originalUTF16Range(forFoldedUTF16Range: 0..<0) == 0..<0)
        #expect(foldedIVS.originalUTF16Range(forFoldedUTF16Range: -5..<99) == 0..<4)
        #expect(EPUBSearchQueryRules.fold("").originalUTF16Range(forFoldedUTF16Range: 0..<2) == 0..<0)

        // Windows-1252 numeric entities (&#146; -> ’ and &#151; -> —) and CDATA sections in HTML5 fallback.
        let win1252AndCDATA = "<html><body><p>don&#146;t&#151;wait<br><![CDATA[a < b & c]]></p></body></html>"
        #expect(EPUBTextExtractor.extractVisibleText(fromHTML: win1252AndCDATA) == "don’t—wait a < b & c")
    }
}
