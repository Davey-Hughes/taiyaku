#if canImport(UIKit)
import CoreModels
import Testing
import UIKit
import WebKit
@testable import ReaderEngine

/// Chapters that are valid XHTML, or at least open in other readers, as WebKit shows them in this one.
@Suite(.timeLimit(.minutes(3)), .serialized)
struct ChapterMarkupOnScreenTests {
    typealias Reader = BookContentPolicyTests

    @Test("A chapter is laid out in pages in the reader's style, whatever its head holds", arguments: [
        "<title/>",
        "<title>T</title><script src=\"x.js\"/>",
        "<title>T</title><style/>",
        "<title>T</title><!-- </head> -->",
        "<title>All about &lt;/head> and </head></title>",
        "<title>T</title><meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'\"/>",
        "<title>T</title><meta http-equiv=\"content-security-policy\" content=\"style-src 'none'; script-src 'none'\"/>",
        "<title>T</title><script><![CDATA[ var a = '</head>'; ]]></script>",
        "<title>T</title><![CDATA[ foo > <meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'\"/> ]]>",
    ])
    @MainActor
    func head(head: String) async throws {
        let chapter = Reader.page(body: Reader.lines(80)).replacingOccurrences(of: "<title>Chapter</title>", with: head)
        let book = try Reader.OpenBook([chapter, Reader.page(body: "<p>The next chapter.</p>")])
        defer { book.close() }
        try #require(try await Reader.wait { book.isReady })
        let pages = book.controller.currentSnapshot.pagesInChapter
        #expect(pages > 3)
        for theme in [BookTheme.midnight, .sepia] {
            book.controller.applyPreferences(BookReaderPreferences(theme: theme, layoutMode: .paged))
            let color = "getComputedStyle(document.querySelector('p')).color"
            let expected = theme == .midnight ? "rgb(214, 207, 194)" : "rgb(59, 46, 30)"
            #expect(try await Reader.wait { try await book.open?.evaluateJavaScript(color) as? String == expected })
        }
        // A turn is refused until the layout for the new style has put the page at its place.
        try #require(try await Reader.wait {
            book.controller.turnToNextPage()
            return book.controller.currentSnapshot.pageInChapter == 1
        })
        for page in 2..<pages {
            book.controller.turnToNextPage()
            #expect(book.controller.currentSnapshot.pageInChapter == page)
            #expect(book.controller.currentSnapshot.chapterIndex == 0)
        }
    }

    @Test("An empty element does not hold what follows it")
    @MainActor
    func emptyElements() async throws {
        let body = """
        <p>One<a id="page_1"/> two <b/>three <i class="x"/>four.</p><div/><p>Five <span/>six.</p>
        <ul><li/><li>Seven</li></ul><table><tbody><tr><td/><td>Eight</td></tr></tbody></table>
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 9 9"><title>S</title><g><path d="M0 0"/><circle r="1"/></g>
        <foreignObject width="9" height="9"><p xmlns="http://www.w3.org/1999/xhtml"><b/>Nine</p></foreignObject><g/></svg>
        <math xmlns="http://www.w3.org/1998/Math/MathML"><mrow><mi>x</mi><mspace width="1em"/><mo/></mrow></math>
        <p>Ten<br/>eleven<!-- <b/> --><img src="own.png" alt=""/></p><p id="last">The end.</p>
        """
        let book = try Reader.OpenBook([Reader.page(body: body)])
        defer { book.close() }
        try #require(try await Reader.wait { book.isReady })
        // The tree that the source means is the one an XML parser makes of it.
        let trees = try await book.open?.callAsyncJavaScript("""
        function outline(element) {
          return element.localName + '(' + Array.from(element.childNodes).filter(function(node) {
            return node.nodeType === 1 ? !/^taiyaku/.test(node.id) : /\\S/.test(node.nodeValue) && node.nodeType === 3;
          }).map(function(node) {
            return node.nodeType === 1 ? outline(node) : node.nodeValue.trim();
          }).join(',') + ')';
        }
        return [outline(document.body), outline(new DOMParser().parseFromString(source, 'application/xhtml+xml').querySelector('body'))];
        """, arguments: ["source": Reader.page(body: body)], in: nil, contentWorld: BookWebView.bridgeWorld) as? [String]
        let found = try #require(trees)
        #expect(found[0] == found[1])
        #expect(found[0].contains("p(The end.)"))
        let color = "getComputedStyle(document.getElementById('last')).color"
        #expect(try await book.open?.evaluateJavaScript(color) as? String == "rgb(38, 33, 28)")
    }
}
#endif
