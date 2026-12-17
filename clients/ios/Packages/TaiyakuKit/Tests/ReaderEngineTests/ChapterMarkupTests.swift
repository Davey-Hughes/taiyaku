import Foundation
import Testing
@testable import ReaderEngine

struct ChapterMarkupTests {
    private static let style = "<style id=\"reader\"></style>"

    private static func chapter(head: String = "<title>One</title>", _ body: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml"><head>\(head)</head><body>\(body)</body></html>
        """
    }

    /// What the reader serves, without its own style.
    private static func served(_ html: String, isXHTML: Bool = false) -> String {
        ChapterMarkup.inserting(style, inHeadOf: html, isXHTML: isXHTML)
            .replacingOccurrences(of: "\n\(style)\n", with: "")
            .replacingOccurrences(of: "<head>\(style)</head>", with: "")
            .replacingOccurrences(of: "\(style)\n", with: "")
    }

    @Test("An empty element of XHTML gets an end tag", arguments: [
        ("<a id=\"page_12\"/>", "<a id=\"page_12\"></a>"),
        ("<a id='p>12' />", "<a id='p>12' ></a>"),
        ("<b/><i/>", "<b></b><i></i>"),
        ("<p class=\"x\"\n  />", "<p class=\"x\"\n  ></p>"),
        ("<DIV/>", "<DIV></DIV>"),
        ("<epub:switch id=\"s\"/>", "<epub:switch id=\"s\"></epub:switch>"),
        ("<td/><iframe src=\"f.xhtml\"/><textarea/>", "<td></td><iframe src=\"f.xhtml\"></iframe><textarea></textarea>"),
        ("<svg><desc><b/></desc><foreignObject><p/><img/></foreignObject><g/></svg>",
         "<svg><desc><b></b></desc><foreignObject><p></p><img/></foreignObject><g/></svg>"),
        ("<math><mi/><annotation-xml encoding=\"text/html\"><p/></annotation-xml><mi/></math><p/>",
         "<math><mi/><annotation-xml encoding=\"text/html\"><p></p></annotation-xml><mi/></math><p></p>"),
        ("<svg/><p/>", "<svg/><p></p>"),
        ("<svg><g><p/></svg><p/>", "<svg><g><p></p></svg><p></p>"),
    ])
    func emptyElement(source: String, expected: String) {
        #expect(Self.served(Self.chapter(source)) == Self.chapter(expected))
    }

    @Test("The head may hold empty elements", arguments: [
        ("<title/>", "<title></title>"),
        ("<script src=\"x.js\"/><title>T</title>", "<script src=\"x.js\"></script><title>T</title>"),
        ("<style/><link rel=\"stylesheet\" href=\"a.css\"/>", "<style></style><link rel=\"stylesheet\" href=\"a.css\"/>"),
    ])
    func emptyElementInHead(source: String, expected: String) {
        let served = ChapterMarkup.inserting(Self.style, inHeadOf: Self.chapter(head: source, "<p>x</p>"), isXHTML: false)
        #expect(served == Self.chapter(head: "\(expected)\n\(Self.style)\n", "<p>x</p>"))
    }

    @Test("Everything else comes through as it is", arguments: [
        "<br/><hr/><img src=\"a.png\"/><input/><wbr/><col/><embed/>",
        "<svg viewBox=\"0 0 1 1\"><title/><g><path d=\"M0\"/><use href=\"#a\"/></g><style/><script/></svg>",
        "<math><mrow><mi/><mspace width=\"1em\"/></mrow></math>",
        "<!-- <a/> <title/> --><p>x</p><!----><!--> <p>x</p>",
        "<svg><g><![CDATA[ <b/> <p/> </head> ]]></g></svg>",
        "<math><mrow><![CDATA[ <b/> <p/> </head> ]]></mrow></math>",
        "<script>if (a < b) { document.write('<b/>'); }</script>",
        "<script><!-- document.write('<script><b/></script><i/>'); //--></script>",
        "<style>p::after { content: '<b/>'; }</style>",
        "<textarea><b/></textarea>",
        "<p title=\"<b/>\">1 < 2 && 3 </ 4 <5/></p>",
        "<?page value=\"12\"?><p>第一章　《本》</p>",
        "<a href=a/>link</a>",
        "<p>unfinished <b",
        "",
    ])
    func unchanged(body: String) {
        #expect(Self.served(Self.chapter(body)) == Self.chapter(body))
    }

    @Test("A document that is not XHTML is left alone", arguments: [
        "<!DOCTYPE html><html><head><title>T</title></head><body><a id=\"x\"/>text<p/>text</body></html>",
        "<html><head></head><body><b/>text</body></html>",
        "<a id=\"x\"/>text",
    ])
    func notXHTML(html: String) {
        #expect(Self.served(html) == html)
        #expect(Self.served(html, isXHTML: true) != html, "The book says that it is")
    }

    @Test("A document says in several ways that it is XHTML", arguments: [
        "<?xml version=\"1.0\"?><html><body>BODY</body></html>",
        "\u{FEFF}\n<?xml version=\"1.0\"?><html><body>BODY</body></html>",
        "<html lang=\"en\" XMLNS='http://www.w3.org/1999/xhtml'><body>BODY</body></html>",
        "<!DOCTYPE html PUBLIC \"-//W3C//DTD XHTML 1.1//EN\" \"http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd\"><html><body>BODY</body></html>",
    ])
    func isXHTML(html: String) {
        #expect(
            Self.served(html.replacingOccurrences(of: "BODY", with: "<b/>"))
                == html.replacingOccurrences(of: "BODY", with: "<b></b>")
        )
    }

    @Test("The reader's style goes to the end of the head, whatever the head holds", arguments: [
        "<!-- </head> --><title>T</title>",
        "<title>All about </head> and <body></title>",
        "<script>var end = '</head>';</script>",
        "<script><!-- document.write('<script></script></head>'); //--></script>",
        "<style>/* </head> <body> */</style>",
        "<style><![CDATA[ /* </head> */ ]]></style>",
        "<meta name=\"description\" content=\"</head><body>\"/>",
        "<template><p></head><body></p></template>",
        "<noscript><p>x</p></noscript>",
        "<HEADER></HEADER><heading></heading>",
        "<svg><title></head></title></svg>",
    ])
    func endOfHead(head: String) {
        let html = "<html><head>\(head)HERE</HEAD ><body>x</body></html>"
        #expect(
            ChapterMarkup.inserting(Self.style, inHeadOf: html.replacingOccurrences(of: "HERE", with: ""), isXHTML: false)
                == html.replacingOccurrences(of: "HERE", with: "\n\(Self.style)\n")
        )
    }

    @Test("Without an end tag the head ends where the body begins", arguments: [
        ("<html><!-- <body> -->", "<body class=\"a\"><p>x</p></head></body></html>", true),
        ("<!DOCTYPE html>\n<meta charset=\"utf-8\"/><title>T</title>\n", "<p>x</p>", false),
        ("<!DOCTYPE html>\n<title>T</title>\n", "Words alone.", false),
        ("", "第一章です。", false),
        ("\u{FEFF}", "الفقرة الأولى", false),
        ("", "<p>x</p>", false),
        ("<title>T</title>", "", false),
        ("", "<title>Never closed</head><body><p>x</p>", false),
        ("", "<!-- Never closed </head><body><p>x</p>", false),
    ])
    func noEndOfHead(head: String, rest: String, isHeadAdded: Bool) {
        let expected = isHeadAdded ? "<head>\(Self.style)</head>" : "\(Self.style)\n"
        #expect(ChapterMarkup.inserting(Self.style, inHeadOf: head + rest, isXHTML: false) == head + expected + rest)
    }

    @Test("A chapter's own content policy is left out", arguments: [
        "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'\"/>",
        "<META content=\"style-src 'none'\" HTTP-EQUIV=content-security-policy>",
        "<meta http-equiv='&#67;ontent&#x2D;Security-Policy' content=\"img-src > 'none'\"/>",
        "<meta http-equiv=\"Content-Security-Policy\" http-equiv=\"refresh\" content=\"default-src 'none'\"/>",
    ])
    func contentPolicy(meta: String) {
        for isXHTML in [true, false] {
            let rest = "<title>T</title></head><body><p>x</p></body></html>"
            #expect(Self.served("<html><head>\(meta)\(rest)", isXHTML: isXHTML) == "<html><head>\(rest)")
        }
    }

    @Test("CDATA outside foreign content ends at the first closing angle bracket")
    func cdataOutsideForeignContent() {
        let withCSP = "<html><head><title>T</title><![CDATA[ foo > <meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'\"/> ]]></head><body><p>x</p></body></html>"
        #expect(!Self.served(withCSP, isXHTML: true).contains("Content-Security-Policy"))

        let withXHTMLTag = Self.chapter("<p><![CDATA[ <b/> <i/> ]]></p>")
        #expect(Self.served(withXHTMLTag) == Self.chapter("<p><![CDATA[ <b/> <i></i> ]]></p>"))

        let unclosed = "<html><head><title>T</title><![CDATA[ foo > </head><body><p>x</p></body></html>"
        #expect(
            ChapterMarkup.inserting(Self.style, inHeadOf: unclosed, isXHTML: false)
                == "<html><head><title>T</title><![CDATA[ foo > \n\(Self.style)\n</head><body><p>x</p></body></html>"
        )
    }

    @Test("Other metadata stays", arguments: [
        "<meta http-equiv=\"Content-Type\" content=\"text/html; charset=utf-8\"/>",
        "<meta http-equiv=\"refresh\" http-equiv=\"Content-Security-Policy\" content=\"0\"/>",
        "<meta name=\"Content-Security-Policy\" content=\"default-src 'none'\"/>",
        "<!-- <meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'\"/> -->",
    ])
    func otherMetadata(meta: String) {
        let html = "<html><head>\(meta)</head><body><p>x</p></body></html>"
        #expect(Self.served(html) == html)
    }

    @Test("A long chapter is read in little time")
    func longChapter() {
        let html = Self.chapter(String(repeating: "<p>Some words, <i>and</i> a page<a id=\"p\"/>.</p>\n", count: 20000))
        let start = ContinuousClock.now
        #expect(Self.served(html).hasSuffix("<a id=\"p\"></a>.</p>\n</body></html>"))
        #expect(ContinuousClock.now - start < .seconds(20))
    }
}
