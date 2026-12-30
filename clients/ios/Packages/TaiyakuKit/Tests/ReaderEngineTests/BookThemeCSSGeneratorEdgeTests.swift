import CoreModels
import Foundation
import Testing
@testable import ReaderEngine

@Suite(.timeLimit(.minutes(1)))
struct BookThemeCSSGeneratorEdgeTests {
    @Test func textAlignedToTheLeftOverridesTheBookAndIsNotHyphenated() throws {
        func css(_ alignment: BookTextAlignment) -> String {
            BookThemeCSSGenerator.makeCSS(
                preferences: BookReaderPreferences(textAlignment: alignment),
                metrics: BookViewportMetrics(width: 390, height: 844)
            )
        }
        let rule = try #require(css(.leading).firstMatch(of: #/p, li, dd, blockquote \{([^}]*)\}/#))
        #expect(rule.1.contains("text-align: start !important;"))
        #expect(rule.1.contains("\n  hyphens: manual !important;"))
        #expect(!css(.publisher).contains("p, li, dd, blockquote {"))
    }

    private func document(_ content: String) throws -> String {
        BookThemeCSSGenerator.makeNonHTMLSpineDocument(
            data: Data(content.utf8),
            mimeType: "application/octet-stream",
            rawResourceURL: try #require(URL(string: "taiyaku-epub://book/OEBPS/chapter"))
        )
    }

    @Test(arguments: ["<HTML><BODY><p>One.</p></BODY></HTML>", "<body><p>One.</p></body>"])
    func aChapterUnderAWrongTypeIsStillReadAsAPage(page: String) throws {
        #expect(try document(page) == page)
    }

    @Test func aPlainTextInTheSpineIsShownAsItIsWritten() throws {
        #expect(try document("1 < 2 & \"so on\"").contains("<body><pre>1 &lt; 2 &amp; &quot;so on&quot;</pre></body>"))
    }

    @Test func aSpineEntryThatHoldsNothingSaysSo() throws {
        #expect(try document("").contains("<body><p>Unsupported spine resource.</p></body>"))
    }
}
