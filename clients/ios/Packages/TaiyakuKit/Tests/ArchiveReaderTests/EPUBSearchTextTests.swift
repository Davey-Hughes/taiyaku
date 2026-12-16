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

    @Test func testNamedEntitiesSurviveXHTMLDoctype() {
        let body = "<p>one&nbsp;two caf&eacute; a&mdash;b don&rsquo;t end</p>"
        let expected = "one two café a—b don’t end"
        let doctypes = [
            "",
            "<!DOCTYPE html>",
            """
            <!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.1//EN" "http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd">
            """,
            """
            <?xml version="1.0" encoding="utf-8"?>
            <!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Strict//EN" "x.dtd" [ <!ENTITY q "a>b"> ]>
            """,
        ]
        for doctype in doctypes {
            let html = "\(doctype)\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><body>\(body)</body></html>"
            let extracted = EPUBTextExtractor.extractVisibleText(fromHTML: html)
            #expect(extracted == expected, "doctype: \(doctype)")
            let folded = EPUBSearchQueryRules.fold(extracted)
            #expect(folded.utf16StartMap.count == folded.folded.utf16.count)
            guard let range = folded.folded.range(of: "café") else {
                Issue.record("café missing from folded text for doctype: \(doctype)")
                continue
            }
            let start = range.lowerBound.utf16Offset(in: folded.folded)
            let end = range.upperBound.utf16Offset(in: folded.folded)
            let original = folded.originalUTF16Range(forFoldedUTF16Range: start..<end)
            #expect(original == 8..<12)
        }
    }

    /// The 253 names of the XHTML 1.0 entity sets (Latin-1, Symbols, Special) and their code points.
    private static let xhtmlEntities = """
    quot 0022 amp 0026 apos 0027 lt 003C gt 003E nbsp 00A0 iexcl 00A1 cent 00A2 pound 00A3 curren 00A4
    yen 00A5 brvbar 00A6 sect 00A7 uml 00A8 copy 00A9 ordf 00AA laquo 00AB not 00AC shy 00AD reg 00AE
    macr 00AF deg 00B0 plusmn 00B1 sup2 00B2 sup3 00B3 acute 00B4 micro 00B5 para 00B6 middot 00B7
    cedil 00B8 sup1 00B9 ordm 00BA raquo 00BB frac14 00BC frac12 00BD frac34 00BE iquest 00BF
    Agrave 00C0 Aacute 00C1 Acirc 00C2 Atilde 00C3 Auml 00C4 Aring 00C5 AElig 00C6 Ccedil 00C7
    Egrave 00C8 Eacute 00C9 Ecirc 00CA Euml 00CB Igrave 00CC Iacute 00CD Icirc 00CE Iuml 00CF ETH 00D0
    Ntilde 00D1 Ograve 00D2 Oacute 00D3 Ocirc 00D4 Otilde 00D5 Ouml 00D6 times 00D7 Oslash 00D8
    Ugrave 00D9 Uacute 00DA Ucirc 00DB Uuml 00DC Yacute 00DD THORN 00DE szlig 00DF agrave 00E0
    aacute 00E1 acirc 00E2 atilde 00E3 auml 00E4 aring 00E5 aelig 00E6 ccedil 00E7 egrave 00E8
    eacute 00E9 ecirc 00EA euml 00EB igrave 00EC iacute 00ED icirc 00EE iuml 00EF eth 00F0 ntilde 00F1
    ograve 00F2 oacute 00F3 ocirc 00F4 otilde 00F5 ouml 00F6 divide 00F7 oslash 00F8 ugrave 00F9
    uacute 00FA ucirc 00FB uuml 00FC yacute 00FD thorn 00FE yuml 00FF OElig 0152 oelig 0153 Scaron 0160
    scaron 0161 Yuml 0178 fnof 0192 circ 02C6 tilde 02DC Alpha 0391 Beta 0392 Gamma 0393 Delta 0394
    Epsilon 0395 Zeta 0396 Eta 0397 Theta 0398 Iota 0399 Kappa 039A Lambda 039B Mu 039C Nu 039D Xi 039E
    Omicron 039F Pi 03A0 Rho 03A1 Sigma 03A3 Tau 03A4 Upsilon 03A5 Phi 03A6 Chi 03A7 Psi 03A8 Omega 03A9
    alpha 03B1 beta 03B2 gamma 03B3 delta 03B4 epsilon 03B5 zeta 03B6 eta 03B7 theta 03B8 iota 03B9
    kappa 03BA lambda 03BB mu 03BC nu 03BD xi 03BE omicron 03BF pi 03C0 rho 03C1 sigmaf 03C2 sigma 03C3
    tau 03C4 upsilon 03C5 phi 03C6 chi 03C7 psi 03C8 omega 03C9 thetasym 03D1 upsih 03D2 piv 03D6
    ensp 2002 emsp 2003 thinsp 2009 zwnj 200C zwj 200D lrm 200E rlm 200F ndash 2013 mdash 2014
    lsquo 2018 rsquo 2019 sbquo 201A ldquo 201C rdquo 201D bdquo 201E dagger 2020 Dagger 2021 bull 2022
    hellip 2026 permil 2030 prime 2032 Prime 2033 lsaquo 2039 rsaquo 203A oline 203E frasl 2044
    euro 20AC image 2111 weierp 2118 real 211C trade 2122 alefsym 2135 larr 2190 uarr 2191 rarr 2192
    darr 2193 harr 2194 crarr 21B5 lArr 21D0 uArr 21D1 rArr 21D2 dArr 21D3 hArr 21D4 forall 2200
    part 2202 exist 2203 empty 2205 nabla 2207 isin 2208 notin 2209 ni 220B prod 220F sum 2211
    minus 2212 lowast 2217 radic 221A prop 221D infin 221E ang 2220 and 2227 or 2228 cap 2229 cup 222A
    int 222B there4 2234 sim 223C cong 2245 asymp 2248 ne 2260 equiv 2261 le 2264 ge 2265 sub 2282
    sup 2283 nsub 2284 sube 2286 supe 2287 oplus 2295 otimes 2297 perp 22A5 sdot 22C5 lceil 2308
    rceil 2309 lfloor 230A rfloor 230B lang 2329 rang 232A loz 25CA spades 2660 clubs 2663 hearts 2665
    diams 2666
    """

    @Test func testEveryXHTMLNamedEntityDecodes() throws {
        let fields = Self.xhtmlEntities.split(whereSeparator: \.isWhitespace)
        let entities = try stride(from: 0, to: fields.count, by: 2).map { index in
            (name: fields[index], scalar: try #require(UInt32(fields[index + 1], radix: 16).flatMap(Unicode.Scalar.init)))
        }
        #expect(entities.count == 253)
        let doctype = #"<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.1//EN" "http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd">"#
        for (name, scalar) in entities {
            let html = "\(doctype)<html><body><p>a&\(name);b</p></body></html>"
            // White space collapses to one space, as it does anywhere in the text.
            let expected = scalar.properties.isWhitespace ? "a b" : "a\(Character(scalar))b"
            #expect(EPUBTextExtractor.extractVisibleText(fromHTML: html) == expected, "\(name)")
        }
    }

    @Test func testDoctypeIsFoundPastCommentsAndInstructions() {
        let xhtml = #"<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.1//EN" "x.dtd""#
        let cases = [
            ("\(xhtml) [ <!-- it's --> ]>", "<p>don't caf&eacute; ] x > z</p>", "don't café ] x > z"),
            ("\(xhtml) [ <?pi it's ?> ]>", "<p>don't caf&eacute; ] x > z</p>", "don't café ] x > z"),
            ("<!-- <b> -->\n\(xhtml)>", "<p>one&nbsp;two</p>", "one two"),
            ("<!-- <!DOCTYPE x> --><?pi <a> ?>\(xhtml)>", "<p>one&nbsp;two</p>", "one two"),
            // Only the prolog holds a DOCTYPE: the same characters further down are text.
            ("", "<p>Write <![CDATA[<!DOCTYPE html>]]> first</p>", "Write <!DOCTYPE html> first"),
        ]
        for (prolog, body, expected) in cases {
            let html = "\(prolog)<html><body>\(body)</body></html>"
            #expect(EPUBTextExtractor.extractVisibleText(fromHTML: html) == expected, "\(prolog)")
        }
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
