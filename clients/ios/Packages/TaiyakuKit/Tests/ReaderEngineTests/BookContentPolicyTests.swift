import ArchiveReader
import CoreModels
import Foundation
import Testing
@testable import ReaderEngine
#if canImport(UIKit)
import PDFKit
import UIKit
import WebKit
#endif

@Suite(.timeLimit(.minutes(3)))
struct BookContentPolicyTests {
    @Test("Only the book's own files can be navigated to", arguments: [
        ("taiyaku-epub://abc/OEBPS/ch2.xhtml", true, BookContentPolicy.NavigationDecision.allow),
        ("TAIYAKU-EPUB://abc/OEBPS/ch2.xhtml", true, .allow),
        ("http://127.0.0.1/phish.html", true, .cancel),
        ("https://example.com/", true, .cancel),
        ("https://example.com/", false, .cancel),
        ("file:///etc/hosts", true, .cancel),
        ("data:text/html,hello", true, .cancel),
        ("data:text/html,hello", false, .cancel),
        ("about:blank", true, .cancel),
        ("about:srcdoc", false, .allow),
        ("javascript:alert(1)", true, .cancel),
        ("tel:123", true, .cancel),
    ])
    func navigation(address: String, isMainFrame: Bool, expected: BookContentPolicy.NavigationDecision) {
        for isOpenChapter in [true, false] {
            #expect(
                BookContentPolicy.navigationDecision(
                    url: URL(string: address),
                    isTappedLink: false,
                    isOpenChapter: isOpenChapter,
                    isMainFrame: isMainFrame
                ) == expected
            )
        }
    }

    @Test("A tapped link goes to the reader, and only from the open chapter")
    func tappedLinks() throws {
        for address in ["https://example.com/", "taiyaku-epub://abc/OEBPS/ch2.xhtml#n1", "tel:123"] {
            let url = try #require(URL(string: address))
            let decide = { (isOpenChapter: Bool) in
                BookContentPolicy.navigationDecision(
                    url: url,
                    isTappedLink: true,
                    isOpenChapter: isOpenChapter,
                    isMainFrame: true
                )
            }
            #expect(decide(true) == .openLink(url))
            #expect(decide(false) == .cancel)
        }
        #expect(
            BookContentPolicy.navigationDecision(url: nil, isTappedLink: false, isOpenChapter: true, isMainFrame: true)
                == .cancel
        )
    }

    private static let one = URL(string: "taiyaku-epub://abc/OEBPS/ch1.xhtml")!
    private static let two = URL(string: "taiyaku-epub://abc/OEBPS/ch2.xhtml")!
    private static let three = URL(string: "taiyaku-epub://abc/OEBPS/ch3.xhtml")!

    @Test("Only the reader replaces a chapter that has arrived")
    func readersOwnLoads() {
        var navigation = ChapterNavigation()
        func allows(_ url: URL) -> Bool { navigation.allowsInMainFrame(url) }
        #expect(!allows(Self.one), "Nothing has been asked for")
        for chapter in [Self.one, Self.one, Self.two, Self.one] {
            navigation.readerAsks(for: chapter)
            #expect(allows(chapter))
            #expect(!allows(Self.three), "The chapter before it refreshes")
            #expect(allows(chapter), "WebKit asks twice")
            navigation.documentArrived(fromLastLoad: true)
            for refresh in [Self.one, Self.two] {
                #expect(!allows(refresh))
            }
        }
    }

    @Test("A load that another one replaces, or that fails, does not shut the next one out")
    func replacedAndFailedLoads() {
        var navigation = ChapterNavigation()
        func allows(_ url: URL) -> Bool { navigation.allowsInMainFrame(url) }
        navigation.readerAsks(for: Self.one)
        navigation.readerAsks(for: Self.two)
        #expect(allows(Self.one), "WebKit still asks about the first")
        navigation.documentArrived(fromLastLoad: false)
        #expect(allows(Self.two))
        navigation.readerAsks(for: Self.two)
        navigation.documentArrived(fromLastLoad: false)
        #expect(allows(Self.two), "The same chapter again, as the first load of it arrives")
        // It fails: nothing arrives.
        navigation.readerAsks(for: Self.three)
        #expect(allows(Self.three))
        navigation.documentArrived(fromLastLoad: true)
        #expect(!allows(Self.three))
    }

    @Test("A chapter opens even when WebKit writes its address differently and does not name the load")
    func unrecognisedLoad() throws {
        let rewritten = try #require(URL(string: "taiyaku-epub://ABC/OEBPS/ch1%2Exhtml"))
        var navigation = ChapterNavigation()
        func allows(_ url: URL) -> Bool { navigation.allowsInMainFrame(url) }
        for isNamed in [false, true] {
            navigation.readerAsks(for: Self.one)
            #expect(allows(rewritten))
            navigation.documentArrived(fromLastLoad: isNamed)
            #expect(allows(rewritten) == !isNamed, "At worst a refresh gets through")
        }
    }

    @Test("A frame of the chapter gets its first document, and keeps it")
    func frames() throws {
        var navigation = ChapterNavigation()
        func allowsInFrame(_ url: URL, showing shownURL: URL?) -> Bool {
            navigation.allowsInFrame(url, showing: shownURL)
        }
        navigation.readerAsks(for: Self.one)
        for empty in [nil, URL(string: "about:blank"), Self.one] {
            #expect(allowsInFrame(Self.two, showing: empty), "Two frames can show one file")
        }
        #expect(!allowsInFrame(Self.two, showing: Self.two))
        #expect(!allowsInFrame(Self.three, showing: Self.two))
        let blank = try #require(URL(string: "about:blank"))
        #expect(allowsInFrame(blank, showing: nil))
        #expect(allowsInFrame(Self.three, showing: blank))
        navigation.readerAsks(for: Self.one)
        #expect(allowsInFrame(Self.two, showing: Self.two), "The next document has frames of its own")
    }

    #if canImport(UIKit)
    private static let png = Data(
        base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
    )!

    /// Every way a chapter can ask for something on the network, each under a path of its own.
    private static func head(_ base: String) -> String {
        """
        <link rel="stylesheet" href="\(base)/stylesheet"/>
        <link rel="preload" as="image" href="\(base)/preload"/>
        <link rel="prefetch" href="\(base)/prefetch"/>
        <link rel="modulepreload" href="\(base)/modulepreload"/>
        <link rel="icon" href="\(base)/icon"/>
        <style>
          @import url("\(base)/import");
          @font-face { font-family: Remote; src: url("\(base)/font"); }
          #styled { font-family: Remote; background: url("\(base)/background"); }
        </style>
        <script>
          document.title = "script ran";
          fetch("\(base)/fetch").catch(function() {});
          new WebSocket("\(base)/socket".replace("http", "ws"));
        </script>
        <script src="\(base)/script"></script>
        """
    }

    private static func body(_ base: String) -> String {
        """
        <p id="styled">The words of the chapter.</p>
        <p id="local"><img id="own" src="own.png" onload="document.title = 'handler ran'"/></p>
        <img src="\(base)/image"/>
        <img srcset="\(base)/srcset 1x"/>
        <picture><source srcset="\(base)/picture"/><img/></picture>
        <p style="background: url('\(base)/inline-style')">Styled inline.</p>
        <video src="\(base)/video" poster="\(base)/poster" preload="auto"></video>
        <audio src="\(base)/audio" preload="auto"></audio>
        <iframe src="\(base)/frame"></iframe>
        <iframe srcdoc="&lt;img src='\(base)/srcdoc'/&gt;"></iframe>
        <object data="\(base)/object"></object>
        <embed src="\(base)/embed"/>
        <input type="image" src="\(base)/input"/>
        <svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><image href="\(base)/svg-image" width="10" height="10"/></svg>
        """
    }

    static func page(head: String = "", body: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter</title>\(head)</head><body>\(body)</body></html>
        """
    }

    private static func refresh(_ base: String) -> String {
        "<meta http-equiv=\"refresh\" content=\"0;url=\(base)/refresh\"/>"
    }

    static func makeArchive(
        in directory: URL,
        chapters: [String],
        otherFiles: [(String, String)] = [],
        language: String = "en"
    ) throws -> EPUBArchive {
        let items = chapters.indices.map {
            "<item id=\"c\($0)\" href=\"c\($0).xhtml\" media-type=\"application/xhtml+xml\"/>"
        }
        let spine = chapters.indices.map { "<itemref idref=\"c\($0)\"/>" }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("book.epub")
        try EndOfVolumeTests.writeStoredZIP(
            to: url,
            entries: [
                ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>
                <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                </rootfiles></container>
                """.utf8)),
                ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
                <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Book</dc:title>
                <dc:language>\(language)</dc:language>
                <dc:identifier id="uid">urn:uuid:policy</dc:identifier></metadata>
                <manifest>\(items.joined())<item id="own" href="own.png" media-type="image/png"/></manifest>
                <spine>\(spine.joined())</spine></package>
                """.utf8)),
                ("OEBPS/own.png", png),
            ] + chapters.enumerated().map { ("OEBPS/c\($0.offset).xhtml", Data($0.element.utf8)) }
                + otherFiles.map { ("OEBPS/\($0.0)", Data($0.1.utf8)) }
        )
        return try EPUBArchive(fileURL: url)
    }

    @MainActor
    private static func show(_ webView: WKWebView) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        let controller = UIViewController()
        window.rootViewController = controller
        webView.frame = window.bounds
        controller.view.addSubview(webView)
        window.makeKeyAndVisible()
        return window
    }

    /// Waits for what a test depends on. The limit is far beyond what a loaded machine needs, and ends
    /// the test when the condition can no longer be met.
    @MainActor
    static func wait(
        _ limit: Duration = .seconds(30),
        until condition: @MainActor () async throws -> Bool
    ) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// Opens `page` in a web view without any of the layers, and returns once it has asked for everything
    /// in `paths` and finished loading `loads` times.
    ///
    /// A page that is kept from acting gives no sign of it. A test lets the same page act here after the
    /// one it checks has loaded, so that page has had at least as long.
    @MainActor
    private static func letActInAPlainWebView(
        _ page: (String) -> String,
        asksFor paths: Set<String> = [],
        loads: Int = 1
    ) async throws {
        let listener = try NetworkListener()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(
            PageHandler(html: page(listener.base)),
            forURLScheme: BookContentPolicy.scheme
        )
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let counter = LoadCounter()
        webView.navigationDelegate = counter
        let window = show(webView)
        defer { withExtendedLifetime((window, counter)) {} }
        webView.load(URLRequest(url: try #require(URL(string: "\(BookContentPolicy.scheme)://book/OEBPS/c0.xhtml"))))
        let acted = try await wait { listener.received.isSuperset(of: paths) && counter.finished >= loads }
        try #require(
            acted,
            "asked for \(listener.received.sorted()), loaded \(counter.finished) times"
        )
    }

    /// The requests `page` makes in a web view that has only the given layers, by the time it has made
    /// those in `paths` in one that has none.
    @MainActor
    private static func requests(
        of page: (String) -> String,
        insteadOf paths: Set<String>,
        configuration: WKWebViewConfiguration = WKWebViewConfiguration(),
        navigationDelegate: (any WKNavigationDelegate)? = nil,
        from listener: NetworkListener
    ) async throws -> (received: Set<String>, title: String?) {
        let html = page(listener.base)
        configuration.websiteDataStore = .nonPersistent()
        if configuration.urlSchemeHandler(forURLScheme: BookContentPolicy.scheme) == nil {
            configuration.setURLSchemeHandler(
                PageHandler(html: html),
                forURLScheme: BookContentPolicy.scheme
            )
        }
        // A `BookWebView` takes the rule list from the book's scheme handler, which would be a second layer.
        // Only the navigation decision needs one.
        let webView = navigationDelegate == nil
            ? WKWebView(frame: .zero, configuration: configuration)
            : BookWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = navigationDelegate
        let window = show(webView)
        defer { withExtendedLifetime(window) {} }
        webView.load(URLRequest(url: try #require(URL(string: "\(BookContentPolicy.scheme)://book/OEBPS/c0.xhtml"))))
        #expect(try await wait { !webView.isLoading })
        try await letActInAPlainWebView(page, asksFor: paths)
        return (listener.received, try await webView.evaluateJavaScript("document.title") as? String)
    }

    private static func hostilePage(_ base: String) -> String {
        page(head: head(base) + "<link rel=\"preconnect\" href=\"\(base)\"/>", body: body(base))
    }

    private static let hostileRequests: Set<String> = [
        "/stylesheet", "/preload", "/import", "/font", "/background", "/fetch", "/script", "/image", "/srcset",
        "/picture", "/inline-style", "/video", "/poster", "/audio", "/frame", "/object", "/embed", "/input",
        "/svg-image",
    ]

    private static func refreshingPage(_ base: String) -> String {
        page(head: refresh(base), body: "<p>x</p>")
    }

    /// Without this the other tests would pass on a page that asks for nothing.
    @Test @MainActor func theHostilePageReachesTheNetworkInAPlainWebView() async throws {
        try await Self.letActInAPlainWebView(Self.hostilePage, asksFor: Self.hostileRequests)
        try await Self.letActInAPlainWebView(Self.refreshingPage, asksFor: ["/refresh"])
        try await Self.letActInAPlainWebView(
            { Self.page(head: "<link rel=\"preconnect\" href=\"\($0)\"/>", body: "<p>x</p>") },
            asksFor: ["connection"]
        )
    }

    @Test @MainActor func scriptsOffAloneStopsTheChaptersScripts() async throws {
        let listener = try NetworkListener()
        let configuration = BookWebView.makeConfiguration(
            schemeHandler: PageHandler(html: Self.hostilePage(listener.base)),
            messageHandler: MessageRecorder()
        )
        let result = try await Self.requests(
            of: Self.hostilePage,
            insteadOf: Self.hostileRequests,
            configuration: configuration,
            from: listener
        )
        #expect(result.title == "Chapter")
        #expect(result.received.contains("/image"))
        #expect(result.received.isDisjoint(with: ["/fetch", "/socket", "/script"]))
    }

    @Test @MainActor func contentPolicyAloneStopsScriptsAndRequests() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-book-csp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let listener = try NetworkListener()
        let page = { (base: String) in Self.page(head: Self.head(base), body: Self.body(base)) }
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(
            EPUBURLSchemeHandler(
                archive: try Self.makeArchive(in: directory, chapters: [page(listener.base)]),
                preferences: BookReaderPreferences(),
                metrics: BookViewportMetrics.resolve(width: 400, height: 600, safeAreaTop: 0, safeAreaBottom: 0, readingLineReserve: 0, windowFillsScreen: true, previous: nil)
            ),
            forURLScheme: BookContentPolicy.scheme
        )
        let result = try await Self.requests(
            of: page,
            insteadOf: Self.hostileRequests,
            configuration: configuration,
            from: listener
        )
        #expect(result.title == "Chapter")
        #expect(result.received.isEmpty)
    }

    @Test @MainActor func contentRulesAloneStopRequestsAndConnectionHints() async throws {
        let listener = try NetworkListener()
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(try #require(await BookWebView.networkBlock()))
        let result = try await Self.requests(
            of: Self.hostilePage,
            insteadOf: Self.hostileRequests,
            configuration: configuration,
            from: listener
        )
        #expect(result.title?.hasSuffix("ran") == true)
        #expect(result.received.isEmpty)
    }

    @Test @MainActor func navigationDecisionAloneStopsARefresh() async throws {
        let listener = try NetworkListener()
        let delegate = DecidingDelegate()
        let result = try await Self.requests(
            of: Self.refreshingPage,
            insteadOf: ["/refresh"],
            navigationDelegate: delegate,
            from: listener
        )
        #expect(result.title == "Chapter")
        #expect(result.received.isEmpty)
    }

    @Test("A chapter whose scripts run still cannot see, call or stop the bridge")
    @MainActor
    func bridgeIsOutOfReach() async throws {
        let html = Self.page(body: """
        <p id="__taiyakuReader">The words of the chapter.</p>
        <script>
          var handlers = window.webkit && window.webkit.messageHandlers;
          if (handlers && handlers.taiyakuBook) {
            handlers.taiyakuBook.postMessage({ type: "ready", pageCount: 999 });
            document.title = "called";
          } else {
            document.title = "out of reach";
          }
        </script>
        """)
        let recorder = MessageRecorder()
        let configuration = BookWebView.makeConfiguration(
            schemeHandler: PageHandler(html: html),
            messageHandler: recorder
        )
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = BookWebView(frame: .zero, configuration: configuration)
        let window = Self.show(webView)
        defer { withExtendedLifetime(window) {} }
        webView.prepareForDocument(
            bridgeScript: BookThemeCSSGenerator.makeBridgeScript(viewportWidth: 400, viewportHeight: 600, isPaged: true),
            networkBlock: nil
        )
        webView.load(URLRequest(url: try #require(URL(string: "\(BookContentPolicy.scheme)://book/c0.xhtml"))))
        // The chapter's script runs before the bridge, so what it sent has arrived once the bridge is ready.
        #expect(try await Self.wait { !recorder.pageCounts.isEmpty })
        #expect(try await webView.evaluateJavaScript("document.title") as? String == "out of reach")
        #expect(recorder.pageCounts.count == 1)
        #expect(!recorder.pageCounts.contains(999))
        let seenByChapter = try await webView.callAsyncJavaScript(
            "return typeof window.__taiyakuReader.computeMetrics",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        #expect(seenByChapter as? String == "undefined")
    }

    @Test("A hostile book is shown, preloaded and open, without its scripts and without the network")
    @MainActor
    func hostileBookInTheReader() async throws {
        let listener = try NetworkListener()
        let spoof = """
        <script>
          try { window.webkit.messageHandlers.taiyakuBook.postMessage({ type: "ready", pageCount: 999 }); } catch (_) {}
          document.getElementById("words").textContent = "Replaced by a script.";
        </script>
        """
        let hostile = { (base: String) in
            Self.page(
                head: Self.head(base) + Self.refresh(base) + "<link rel=\"preconnect\" href=\"\(base)\"/>",
                body: "<p id=\"words\">Shown as written.</p><noscript><p>Text for readers without scripts.</p></noscript>"
                    + Self.body(base) + spoof
            )
        }
        let asksFor: Set<String> = ["/stylesheet", "/background", "/image", "/frame", "/refresh"]
        let book = try OpenBook([Self.page(body: "<p>One.</p>"), hostile(listener.base), Self.page(body: "<p>Three.</p>")])
        defer { book.close() }
        let controller = book.controller
        var notices: [String] = []
        controller.onNotice = { notices.append($0) }

        #expect(try await Self.wait { book.preloaded("c1.xhtml") != nil })
        try await Self.letActInAPlainWebView(hostile, asksFor: asksFor)
        #expect(listener.received.isEmpty)
        #expect(controller.currentSnapshot.chapterIndex == 0)

        controller.turnToNextChapter()
        #expect(try await Self.wait {
            let text = try await book.open?.evaluateJavaScript("document.body.innerText") as? String
            return text?.contains("Shown as written.") == true
        })
        try await Self.letActInAPlainWebView(hostile, asksFor: asksFor)
        let webView = try #require(book.open)
        let text = try #require(try await webView.evaluateJavaScript("document.body.innerText") as? String)
        #expect(text.contains("Shown as written."))
        #expect(text.contains("Text for readers without scripts."))
        #expect(webView.url?.scheme == BookContentPolicy.scheme)
        #expect(webView.url?.lastPathComponent == "c1.xhtml")
        #expect(try await webView.evaluateJavaScript("document.getElementById('own').naturalWidth") as? Int == 1)
        #expect(controller.currentSnapshot.chapterIndex == 1)
        #expect(controller.currentSnapshot.pagesInChapter < 50)
        #expect(listener.received.isEmpty)
        #expect(notices.isEmpty)
    }

    static func lines(_ count: Int, _ attributes: String = "") -> String {
        (1...count).map { "<p \(attributes)>Line \($0) of a chapter that fills several pages.</p>" }.joined()
    }

    /// What a refresh can lead to: nothing (the chapter itself), a place in it, another chapter, a picture,
    /// the network, or a blank page.
    @Test("A chapter stays on screen whatever it refreshes to, preloaded and open", arguments: [
        "", "#end", "c2.xhtml", "own.png", "http", "about:blank",
    ])
    @MainActor
    func refreshInTheReader(target: String) async throws {
        let listener = try NetworkListener()
        let acting = { (base: String) in
            let address = target == "http" ? "\(base)/refresh" : target
            return Self.page(
                head: "<meta http-equiv=\"refresh\" content=\"0\(address.isEmpty ? "" : ";url=\(address)")\"/>",
                body: "<p>Still here.</p>\(Self.lines(60))<p id=\"end\">The end.</p>"
            )
        }
        let book = try OpenBook([Self.page(body: "<p>One.</p>"), acting(listener.base), Self.page(body: "<p>Three.</p>")])
        defer { book.close() }

        // An attribute set on the document is gone if the document is ever loaded again.
        let mark = "document.documentElement.setAttribute('data-seen', 'yes'), document.body.innerText.slice(0, 11)"
        let seen = "document.documentElement.getAttribute('data-seen') + ' ' + document.body.innerText.slice(0, 11)"
        #expect(try await Self.wait {
            try await book.preloaded("c1.xhtml")?.evaluateJavaScript(mark) as? String == "Still here."
        })
        let preloaded = try #require(book.preloaded("c1.xhtml"))
        try await Self.letActInAPlainWebView(acting, loads: 2)
        #expect(try await preloaded.evaluateJavaScript(seen) as? String == "yes Still here.")

        book.controller.turnToNextChapter()
        #expect(try await Self.wait { book.controller.currentSnapshot.pagesInChapter > 2 })
        let open = try #require(book.open)
        #expect(try await Self.wait { try await open.evaluateJavaScript(mark) as? String == "Still here." })
        try await Self.letActInAPlainWebView(acting, loads: 2)
        #expect(try await open.evaluateJavaScript(seen) as? String == "yes Still here.")
        #expect(open.url?.lastPathComponent == "c1.xhtml")
        #expect(open.url?.fragment == nil)
        #expect(open.scrollView.contentOffset.x == 0)
        #expect(book.controller.currentSnapshot.chapterIndex == 1)
        #expect(listener.received.isEmpty)

        book.controller.turnToNextPage()
        #expect(try await Self.wait { book.controller.currentSnapshot.pageInChapter == 1 })
        #expect(book.controller.currentSnapshot.chapterIndex == 1)
    }

    @Test("A frame in a chapter is loaded once, whatever it refreshes to", arguments: ["", "other.xhtml"])
    @MainActor
    func refreshInAFrame(target: String) async throws {
        let frame = Self.page(
            head: "<meta http-equiv=\"refresh\" content=\"0\(target.isEmpty ? "" : ";url=\(target)")\"/>",
            body: "<p>In a frame.</p>"
        )
        let book = try OpenBook(
            [Self.page(body: "<p>One.</p><iframe src=\"frame.xhtml\"></iframe>")],
            otherFiles: [("frame.xhtml", frame), ("other.xhtml", Self.page(body: "<p>Another file.</p>"))]
        )
        defer { book.close() }
        let mark = "frames[0].document.body.setAttribute('data-seen', 'yes'), frames[0].document.body.innerText"
        #expect(try await Self.wait {
            (try? await book.open?.evaluateJavaScript(mark) as? String) == "In a frame."
        })
        try await Self.letActInAPlainWebView({ _ in frame }, loads: 2)
        let seen = try await book.open?.evaluateJavaScript(
            "frames[0].document.body.getAttribute('data-seen') + ' ' + frames[0].document.body.innerText"
        )
        #expect(seen as? String == "yes In a frame.")
    }

    @MainActor
    private static func endWebProcess(of webView: WKWebView) throws {
        // Asking WebKit to end it can do nothing on a busy machine.
        let identifier = "_webProcessIdentifier"
        try #require(webView.responds(to: NSSelectorFromString(identifier)))
        let process = try #require(webView.value(forKey: identifier) as? pid_t)
        // 0 stands for the process that runs the tests.
        try #require(process > 0)
        kill(process, SIGKILL)
    }

    /// WebKit then loads the page again by itself, which the reader refuses, and the reader loads its chapter.
    @Test("A chapter comes back at its place when the system ends its web process")
    @MainActor
    func webProcessEnds() async throws {
        let refreshing = { (text: String) in
            Self.page(
                head: "<meta http-equiv=\"refresh\" content=\"0\"/>",
                body: "<p>\(text)</p>\(Self.lines(80))"
            )
        }
        let book = try OpenBook([refreshing("Chapter zero."), refreshing("Chapter one.")])
        defer { book.close() }
        #expect(try await Self.wait { book.preloaded("c1.xhtml") != nil })
        book.controller.turnToNextPage()
        #expect(try await Self.wait { book.controller.currentSnapshot.pageInChapter == 1 })
        let webView = try #require(book.open)
        _ = try await webView.evaluateJavaScript("document.body.setAttribute('data-seen', 'yes')")
        try Self.endWebProcess(of: webView)
        let state = """
        document.body.getAttribute('data-seen') + ' ' + document.body.innerText.slice(0, 13)
          + ' ' + window.__taiyakuReader.computeMetrics().currentPage
        """
        #expect(try await Self.wait {
            (try? await webView.evaluateJavaScript(state) as? String) == "null Chapter zero. 1"
        })
        #expect(try await Self.wait { book.controller.currentSnapshot.pageInChapter == 1 })
        #expect(book.controller.currentSnapshot.pagesInChapter > 2)

        #expect(try await Self.wait { book.preloaded("c1.xhtml") != nil })
        try Self.endWebProcess(of: #require(book.preloaded("c1.xhtml")))
        #expect(try await Self.wait { book.preloaded("c1.xhtml") == nil })
        book.controller.turnToNextChapter()
        #expect(try await Self.wait {
            (try? await book.open?.evaluateJavaScript("document.body.innerText.slice(0, 12)") as? String) == "Chapter one."
        })
        #expect(book.controller.currentSnapshot.chapterIndex == 1)
    }

    /// A reported place counts as a turn, and replaces what another device has read since.
    @Test("A chapter that comes back reports no turn", arguments: [BookLayoutMode.paged, .scroll], [false, true])
    @MainActor
    func webProcessEndsWithoutATurn(layoutMode: BookLayoutMode, afterATurn: Bool) async throws {
        let book = try OpenBook(
            [Self.page(body: Self.lines(150))],
            preferences: BookReaderPreferences(layoutMode: layoutMode),
            at: BookLocator(chapterIndex: 0, chapterProgress: 0.5, bookProgress: 0.5)
        )
        defer { book.close() }
        var reports: [ReadingProgress] = []
        book.controller.onProgressChange = { progress, _ in reports.append(progress) }
        #expect(try await Self.wait { book.isReady })
        if afterATurn {
            book.controller.scrubToBookProgress(0.7)
            #expect(try await Self.wait { !reports.isEmpty })
            reports = []
        }

        let webView = try #require(book.open)
        _ = try await webView.evaluateJavaScript("document.body.setAttribute('data-seen', 'yes')")
        var snapshots = 0
        book.controller.onStateChange = { _ in snapshots += 1 }
        try Self.endWebProcess(of: webView)
        let isBack = "document.body.getAttribute('data-seen') === null && document.body.innerText.length > 0"
        #expect(try await Self.wait { (try? await webView.evaluateJavaScript(isBack) as? Bool) == true && snapshots > 0 })
        try await Task.sleep(for: .milliseconds(700))
        #expect(reports.isEmpty)

        book.controller.scrubToBookProgress(0.2)
        #expect(try await Self.wait { !reports.isEmpty })
        #expect(reports.count == 1)
    }

    /// Text that changes direction while a chapter is on its way makes the reader load that chapter again.
    @Test("A turn is reported once when its chapter is loaded twice")
    @MainActor
    func chapterLoadedAgainDuringATurn() async throws {
        let book = try OpenBook([Self.page(body: Self.lines(80)), Self.page(body: Self.lines(80))], language: "ja")
        defer { book.close() }
        var reports: [ReadingProgress] = []
        book.controller.onProgressChange = { progress, _ in reports.append(progress) }
        #expect(try await Self.wait { book.isReady })
        book.controller.navigateToTOCItem(EPUBTOCItem(id: "", title: "", href: "", spineIndex: 1))
        book.controller.applyPreferences(BookReaderPreferences(layoutMode: .paged, writingDirection: .vertical))
        #expect(try await Self.wait { !reports.isEmpty })
        try await Task.sleep(for: .milliseconds(700))
        #expect(reports.map(\.bookLocator?.chapterIndex) == [1])
    }

    /// Every chapter here asks for itself again as soon as it has loaded.
    @Test("Every chapter opens, forward and back, however fast the turns", arguments: [
        BookLayoutMode.paged, .scroll,
    ])
    @MainActor
    func everyChapterOpens(layoutMode: BookLayoutMode) async throws {
        let names = ["zero", "one", "two", "three"]
        let book = try OpenBook(
            names.map {
                Self.page(
                    head: "<meta http-equiv=\"refresh\" content=\"0\"/>",
                    body: "<p id=\"name\">\($0)</p>\(Self.lines(40))"
                )
            },
            preferences: BookReaderPreferences(layoutMode: layoutMode)
        )
        defer { book.close() }
        #expect(try await Self.wait { book.isReady })
        // The reader ignores a turn until the chapter it is at has been laid out.
        let turns = { (index: Int, turn: @escaping @MainActor () -> Void) in
            try await Self.wait {
                if book.controller.currentSnapshot.chapterIndex != index { turn() }
                guard book.controller.currentSnapshot.chapterIndex == index, book.open?.isLoading == false else { return false }
                let name = try? await book.open?.evaluateJavaScript("document.getElementById('name').textContent")
                return name as? String == names[index]
            }
        }
        for index in [1, 2, 3] {
            #expect(try await turns(index) { book.controller.turnToNextChapter() }, "forward to \(index)")
        }
        for index in [2, 1, 0] {
            #expect(try await turns(index) { book.controller.turnToPreviousChapter(landAtEnd: true) }, "back to \(index)")
        }
        // Each choice from the table of contents replaces a load that has only just been asked for.
        for indices in [[1, 2, 3], [3, 3], [2, 0, 2, 0]] {
            for index in indices {
                book.controller.navigateToTOCItem(EPUBTOCItem(id: "", title: "", href: "", spineIndex: index))
            }
            let last = try #require(indices.last)
            #expect(try await turns(last) {}, "\(indices)")
        }
        // The reader still turns from there, so it has not given up on the chapter.
        #expect(try await turns(1) { book.controller.turnToNextChapter() })
    }

    @Test("A chapter that cannot be loaded does not keep the next one from opening")
    @MainActor
    func failedChapter() async throws {
        let book = try OpenBook(
            ["zero", "one", "two"].map { Self.page(body: "<p>\($0)</p>") },
            preferences: BookReaderPreferences(layoutMode: .scroll)
        )
        defer { book.close() }
        var notices: [String] = []
        book.controller.onNotice = { notices.append($0) }
        #expect(try await Self.wait { book.isReady })
        try await book.withoutItsFile {
            book.controller.turnToNextChapter()
            let isReported = try await Self.wait { notices == ["Unable to load chapter"] }
            #expect(isReported)
        }
        for (index, name) in [(2, "two"), (1, "one"), (0, "zero")] {
            #expect(try await Self.wait {
                if book.controller.currentSnapshot.chapterIndex < index { book.controller.turnToNextChapter() }
                if book.controller.currentSnapshot.chapterIndex > index { book.controller.turnToPreviousChapter() }
                guard book.controller.currentSnapshot.chapterIndex == index else { return false }
                return (try? await book.open?.evaluateJavaScript("document.body.innerText.trim()") as? String) == name
            }, "chapter \(index)")
        }
        #expect(notices.count == 1)
    }

    @Test("A web view refuses what its chapter asks for, and loads everything the reader asks for")
    @MainActor
    func readerAndChapterAsk() async throws {
        let handler = PageHandler(html: Self.page(head: "<meta http-equiv=\"refresh\" content=\"0\"/>", body: "<p>x</p>"))
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: BookContentPolicy.scheme)
        let webView = BookWebView(frame: .zero, configuration: configuration)
        let delegate = DecidingDelegate()
        webView.navigationDelegate = delegate
        let window = Self.show(webView)
        defer { withExtendedLifetime(window) {} }
        let load = { (names: [String]) in
            for name in names {
                // Written differently from how WebKit writes it.
                webView.load(URLRequest(url: try #require(URL(string: "Taiyaku-EPUB://Book/OEBPS/\(name)"))))
            }
        }
        for names in [["a"], ["a"], ["b"], ["a", "b", "c"], ["c", "c"], ["%61"]] {
            let (finished, refused) = (delegate.finished, delegate.refused)
            try load(names)
            #expect(try await Self.wait { delegate.finished > finished && delegate.refused > refused }, "\(names)")
            #expect(webView.url?.lastPathComponent == names.last?.removingPercentEncoding)
            #expect(delegate.finished == finished + 1, "\(names)")
        }
    }

    @Test("The bridge is installed for the chapter the reader asked for, whatever WebKit calls the main document")
    @MainActor
    func bridgeForTheChapterAskedFor() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-book-main-document-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let handler = EPUBURLSchemeHandler(
            archive: try Self.makeArchive(in: directory, chapters: [Self.page(body: "<p>x</p>")]),
            preferences: BookReaderPreferences(),
            metrics: BookViewportMetrics.resolve(width: 400, height: 600, safeAreaTop: 0, safeAreaBottom: 0, readingLineReserve: 0, windowFillsScreen: true, previous: nil)
        )
        let configuration = BookWebView.makeConfiguration(schemeHandler: handler, messageHandler: MessageRecorder())
        let webView = BookWebView(frame: .zero, configuration: configuration)
        var request = URLRequest(url: EPUBURLSchemeHandler.url(forArchivePath: "OEBPS/c0.xhtml", host: handler.archiveHost))
        webView.load(request)
        webView.stopLoading()
        request.mainDocumentURL = URL(string: "about:blank")
        let task = RecordingSchemeTask(request: request)
        handler.webView(webView, start: task)
        #expect(try await Self.wait { task.isFinished })
        #expect(configuration.userContentController.userScripts.count == 1)
    }

    @Test("A link is followed from the open chapter, and not from a preloaded one")
    @MainActor
    func linkInAPreloadedChapter() async throws {
        let book = try OpenBook([
            Self.page(body: "<p>One.</p>"),
            Self.page(body: "<p><a id=\"link\" href=\"c2.xhtml\">On to the third.</a></p>"),
            Self.page(body: "<p>Three.</p>"),
        ])
        defer { book.close() }
        // WebKit asks about the navigation before it answers the script that caused it.
        let click = "document.getElementById('link').click()"
        #expect(try await Self.wait {
            (try? await book.preloaded("c1.xhtml")?.evaluateJavaScript("\(click), 1") as? Int) == 1
        })
        #expect(book.controller.currentSnapshot.chapterIndex == 0)
        #expect(book.preloaded("c1.xhtml") != nil)

        // Wait for chapter 1's own progress report before recording turns for the link click.
        var reportedChapterOne = false
        book.controller.onProgressChange = { progress, _ in
            if progress.bookLocator?.chapterIndex == 1 { reportedChapterOne = true }
        }
        book.controller.turnToNextChapter()
        #expect(try await Self.wait {
            reportedChapterOne && book.open?.url?.lastPathComponent == "c1.xhtml" && book.open?.isLoading == false
        })
        var turns: [(chapter: Int?, began: TimeInterval)] = []
        book.controller.onProgressChange = { progress, began in
            turns.append((progress.bookLocator?.chapterIndex, began))
        }
        let beforeClick = ProcessInfo.processInfo.systemUptime
        _ = try await book.open?.evaluateJavaScript("\(click), 1")
        #expect(try await Self.wait {
            book.controller.currentSnapshot.chapterIndex == 2 && turns.contains { $0.chapter == 2 }
        })
        #expect(turns.allSatisfy { $0.began >= beforeClick })
    }

    @Test("A form named after a method of document stops neither the bridge nor the text for readers without scripts")
    @MainActor
    func formNamedAfterAMethod() async throws {
        let book = try OpenBook([
            Self.page(
                body: "<form name=\"querySelectorAll\"></form><noscript><p>Shown without scripts.</p></noscript>"
                    + Self.lines(60)
            ),
        ])
        defer { book.close() }
        #expect(try await Self.wait { book.controller.currentSnapshot.pagesInChapter > 2 })
        let text = try await book.open?.evaluateJavaScript("document.body.innerText") as? String
        #expect(text?.contains("Shown without scripts.") == true)
    }

    // MARK: - Text that waits for a script

    /// Whether the part of the chapter on screen is blank, from what WebKit draws for it. A snapshot is
    /// always blank here, because a package test has no app whose window reaches the screen.
    @MainActor
    private static func isBlank(_ webView: WKWebView) async throws -> Bool {
        let configuration = WKPDFConfiguration()
        let scroll = try #require(try await webView.evaluateJavaScript("[scrollX, scrollY]") as? [Double])
        configuration.rect = CGRect(origin: CGPoint(x: scroll[0], y: scroll[1]), size: webView.bounds.size)
        let page = try #require(PDFDocument(data: try await webView.pdf(configuration: configuration))?.page(at: 0))
        let (width, height) = (400, 600)
        var pixels = [UInt8](repeating: 255, count: width * height)
        let context = try #require(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        page.draw(with: .mediaBox, to: context)
        return Int(pixels.max() ?? 0) - Int(pixels.min() ?? 0) < 100
    }

    @Test("A chapter that shows nothing until a script runs shows its text", arguments: [
        (".hid { display: none }", "class=\"hid\""),
        (".hid { display: none !important }", "class=\"hid\""),
        (".hid { visibility: hidden }", "class=\"hid\""),
        (".hid { opacity: 0; transition: opacity 1s }", "class=\"hid\""),
        ("body { opacity: 0 }", ""),
        ("html { display: none }", ""),
        ("", "hidden=\"hidden\""),
        ("", "style=\"display: none !important\""),
        (".hid { position: absolute; left: -9999px }", "class=\"hid\""),
        (".hid { height: 0; overflow: hidden }", "class=\"hid\""),
        (".hid { position: absolute; width: 1px; height: 1px; overflow: hidden }", "class=\"hid\""),
        (".hid { clip-path: inset(50%) }", "class=\"hid\""),
        (".hid { transform: scale(0) }", "class=\"hid\""),
        (".hid { font-size: 0 }", "class=\"hid\""),
        (".hid { content-visibility: hidden }", "class=\"hid\""),
        (".hid { -webkit-text-fill-color: transparent }", "class=\"hid\""),
        (".hid { display: none } .hid p { opacity: 0 } .hid p + p { position: absolute; left: -9999px }", "class=\"hid\""),
    ])
    @MainActor
    func textWaitingForAScript(css: String, attributes: String) async throws {
        let shown = Self.page(body: "<div>\(Self.lines(60))</div>")
        let hidden = Self.page(head: "<style>\(css)</style>", body: "<div \(attributes)>\(Self.lines(60))</div><script>show()</script>")
        let book = try OpenBook([shown, hidden, shown])
        defer { book.close() }
        #expect(try await Self.wait { book.controller.currentSnapshot.pagesInChapter > 2 })
        let pages = book.controller.currentSnapshot.pagesInChapter

        #expect(try await Self.wait { book.preloaded("c1.xhtml") != nil })
        book.controller.turnToNextChapter()
        #expect(try await Self.wait {
            book.controller.currentSnapshot.chapterIndex == 1 && book.open?.url?.lastPathComponent == "c1.xhtml"
                && book.open?.isLoading == false
        })
        #expect(try await Self.wait { book.controller.currentSnapshot.pagesInChapter == pages })
        #expect(try await Self.wait { try await !Self.isBlank(#require(book.open)) })
        book.controller.turnToNextPage()
        #expect(try await Self.wait { book.controller.currentSnapshot.pageInChapter == 1 })
        #expect(book.controller.currentSnapshot.chapterIndex == 1)
        #expect(try await Self.wait { try await !Self.isBlank(#require(book.open)) })
    }

    @Test("Text that waits for a script shows in every layout, where other chapters stay as they are", arguments: [
        BookReaderPreferences(layoutMode: .scroll),
        BookReaderPreferences(layoutMode: .paged, writingDirection: .vertical),
        BookReaderPreferences(layoutMode: .scroll, writingDirection: .vertical),
    ])
    @MainActor
    func textWaitingForAScriptInOtherLayouts(preferences: BookReaderPreferences) async throws {
        let css = "<style>.hid { position: absolute; top: -9999px } .note { text-align: right }</style>"
        for attributes in ["class=\"hid\"", ""] {
            let book = try OpenBook(
                [Self.page(head: css, body: "<div \(attributes)><p class=\"note\">A note.</p>\(Self.lines(60))</div>")],
                language: "ja",
                preferences: preferences
            )
            defer { book.close() }
            #expect(try await Self.wait { book.isReady })
            #expect(book.controller.currentSnapshot.isVertical == (preferences.writingDirection == .vertical))
            #expect(try await !Self.isBlank(#require(book.open)))
            let alignment = try await book.open?.evaluateJavaScript(
                "getComputedStyle(document.querySelector('.note')).textAlign"
            )
            #expect((alignment as? String == "right") == attributes.isEmpty)
        }
    }

    @Test("The saved place in a chapter counts the text that waited for a script")
    @MainActor
    func savedPlaceInTextWaitingForAScript() async throws {
        let css = "<style>.hid { display: none } .note { text-align: right }</style>"
        let book = try OpenBook(
            [Self.page(head: css, body: "<div class=\"hid\"><p class=\"note\">A note.</p>\(Self.lines(80))</div>")],
            at: BookLocator(chapterIndex: 0, chapterProgress: 0.5, bookProgress: 0.5)
        )
        defer { book.close() }
        #expect(try await Self.wait { book.controller.currentSnapshot.pageInChapter > 0 })
        let snapshot = book.controller.currentSnapshot
        #expect(snapshot.pageInChapter == Int((0.5 * Double(snapshot.pagesInChapter - 1)).rounded()))
        // Only the hiding is undone. The rest of the book's style stays.
        let alignment = try await book.open?.evaluateJavaScript(
            "getComputedStyle(document.querySelector('.note')).textAlign"
        )
        #expect(alignment as? String == "right")
    }

    private static let picture = "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='90' height='90'%3E"
        + "%3Crect width='90' height='90'/%3E%3C/svg%3E"

    @Test("A chapter that shows anything keeps the rest hidden, as its style says", arguments: [
        "<h1>Answers</h1>",
        "<img src=\"\(picture)\"/>",
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"90\" height=\"90\"><circle cx=\"45\" cy=\"45\" r=\"40\"/></svg>",
        "<div style=\"width: 90px; height: 90px; background-image: url(own.png)\"></div>",
        "<p style=\"animation: appear 600s both\">Fading in.</p>",
        "<noscript><img src=\"\(picture)\"/></noscript>",
        "<p style=\"display: contents; overflow: hidden\">Without a box of its own.</p>",
    ])
    @MainActor
    func textHiddenOnPurpose(shown: String) async throws {
        let css = "<style>.hid { display: none } @keyframes appear { from { opacity: 0 } to { opacity: 1 } }</style>"
        let book = try OpenBook([
            Self.page(head: css, body: "\(shown)<div id=\"hid\" class=\"hid\">\(Self.lines(60))</div>"),
            Self.page(body: "<p>Two.</p>"),
        ])
        defer { book.close() }
        // The next chapter is loaded ahead only after this one has been laid out.
        #expect(try await Self.wait { book.preloaded("c1.xhtml") != nil })
        let style = try await book.open?.evaluateJavaScript(
            "getComputedStyle(document.getElementById('hid')).display + document.querySelectorAll('[style*=important]').length"
        )
        #expect(style as? String == "none0")
        #expect(book.controller.currentSnapshot.pagesInChapter == 1)
    }

    @Test("What shows nothing does not keep a chapter's text hidden", arguments: [
        "<svg xmlns=\"http://www.w3.org/2000/svg\"><symbol id=\"s\"><circle r=\"40\"/></symbol></svg>",
        "<img src=\"missing.png\" width=\"90\" height=\"90\"/>",
        "<canvas width=\"90\" height=\"90\">A drawing.</canvas>",
        "<script>var text = 'A script.';</script><p>&#160;</p>",
        "<noscript><p>Please turn on scripts.</p></noscript>",
    ])
    @MainActor
    func nothingShownBesideHiddenText(beside: String) async throws {
        let book = try OpenBook([
            Self.page(head: "<style>.hid { display: none }</style>", body: "\(beside)<div class=\"hid\">\(Self.lines(60))</div>"),
        ])
        defer { book.close() }
        #expect(try await Self.wait { book.controller.currentSnapshot.pagesInChapter > 2 })
        if beside.contains("turn on scripts") {
            let text = try await book.open?.evaluateJavaScript("document.body.innerText") as? String
            #expect(text?.contains("Please turn on scripts.") == true)
        }
    }

    /// WebKit's parser does that when it takes scripts to be on.
    @Test("The text for readers without scripts is shown as written when WebKit hands it over as source", arguments: [true, false])
    @MainActor
    func noscriptAsSource(isSource: Bool) async throws {
        let recorder = MessageRecorder()
        let configuration = BookWebView.makeConfiguration(
            schemeHandler: PageHandler(
                html: Self.page(body: "<p>One.</p><noscript><p class=\"n\">In <b>bold</b>, 1 &lt; 2 &amp;&amp; &lt;i&gt;.</p></noscript>")
            ),
            messageHandler: recorder
        )
        configuration.defaultWebpagePreferences.allowsContentJavaScript = isSource
        let webView = BookWebView(frame: .zero, configuration: configuration)
        let window = Self.show(webView)
        defer { withExtendedLifetime(window) {} }
        webView.prepareForDocument(
            bridgeScript: BookThemeCSSGenerator.makeBridgeScript(viewportWidth: 400, viewportHeight: 600, isPaged: true),
            networkBlock: nil
        )
        webView.load(URLRequest(url: try #require(URL(string: "\(BookContentPolicy.scheme)://book/c0.xhtml"))))
        #expect(try await Self.wait { !recorder.pageCounts.isEmpty })
        let shown = try await webView.evaluateJavaScript(
            "document.querySelector('p.n').innerText + ' ' + document.querySelectorAll('p.n b').length"
        )
        #expect(shown as? String == "In bold, 1 < 2 && <i>. 1")
    }

    @Test("Links, search highlights and vertical text work through the bridge")
    @MainActor
    func readerFeatures() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-book-bridge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lines = (1...80).map { "<p>Line \($0) of a chapter that fills several pages.</p>" }.joined()
        let archive = try Self.makeArchive(
            in: directory,
            chapters: [
                Self.page(body: "<p><a id=\"link\" href=\"c1.xhtml#note\">To the note</a></p>\(lines)"),
                Self.page(body: "\(lines)<p id=\"note\">The needle.</p>\(lines)"),
            ],
            language: "ja"
        )
        let controller = Self.makeReader(archive)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            controller.cleanup()
            withExtendedLifetime(window) {}
        }
        #expect(try await Self.wait { controller.currentSnapshot.pagesInChapter > 3 })
        let open = {
            controller.view.subviews.last { ($0 as? WKWebView)?.isUserInteractionEnabled == true } as? WKWebView
        }
        let tapped = try await open()?.evaluateJavaScript("""
        (function() {
          var box = document.getElementById('link').getBoundingClientRect();
          return window.__taiyakuReader.handleTapAt(box.left + 4, box.top + 4);
        })()
        """) as? [String: Any]
        #expect(tapped?["kind"] as? String == "link")
        #expect((tapped?["href"] as? String)?.hasSuffix("/OEBPS/c1.xhtml#note") == true)

        controller.navigateToSearchLocator(
            EPUBSearchLocator(
                spineIndex: 1,
                occurrenceInChapter: 0,
                chapterTitle: "",
                utf16Start: 0,
                utf16Length: 6,
                chapterUTF16Length: 100
            ),
            query: "needle",
            recordBackStack: true
        )
        #expect(try await Self.wait {
            guard controller.currentSnapshot.chapterIndex == 1 else { return false }
            return try await open()?.evaluateJavaScript(
                "document.querySelectorAll('mark.taiyaku-search-hit').length"
            ) as? Int == 1
        })
        #expect(try await Self.wait { controller.currentSnapshot.pageInChapter > 0 })

        controller.applyPreferences(BookReaderPreferences(layoutMode: .paged, writingDirection: .vertical))
        #expect(try await Self.wait {
            guard controller.currentSnapshot.isVertical, controller.currentSnapshot.pagesInChapter > 3 else {
                return false
            }
            return try await open()?.evaluateJavaScript(
                "getComputedStyle(document.documentElement).writingMode + getComputedStyle(document.body).writingMode"
            ) as? String == "vertical-rlvertical-rl"
        })
    }

    /// A book in the reader, in a window of its own.
    @MainActor
    final class OpenBook {
        let controller: BookReaderViewController
        /// Whether the first chapter has been laid out and shown.
        private(set) var isReady = false
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        private let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-open-book-\(UUID().uuidString)", isDirectory: true)

        init(
            _ chapters: [String],
            otherFiles: [(String, String)] = [],
            language: String = "en",
            preferences: BookReaderPreferences = BookReaderPreferences(layoutMode: .paged),
            at locator: BookLocator? = nil
        ) throws {
            controller = makeReader(
                try makeArchive(in: directory, chapters: chapters, otherFiles: otherFiles, language: language),
                preferences: preferences,
                at: locator
            )
            controller.onFirstContentReady = { [weak self] in self?.isReady = true }
            window.rootViewController = controller
            window.makeKeyAndVisible()
        }

        /// The chapter on screen.
        var open: BookWebView? {
            webViews.last { $0.isUserInteractionEnabled }
        }

        /// The chapter with this file name, once it has been loaded ahead.
        func preloaded(_ name: String) -> BookWebView? {
            webViews.first { !$0.isUserInteractionEnabled && !$0.isLoading && $0.url?.lastPathComponent == name }
        }

        /// Runs `body` while the open file is empty, so that nothing in it can be read.
        func withoutItsFile(_ body: () async throws -> Void) async throws {
            let url = directory.appendingPathComponent("book.epub")
            let content = try Data(contentsOf: url)
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.truncate(atOffset: 0)
            try await body()
            try file.seek(toOffset: 0)
            try file.write(contentsOf: content)
        }

        private var webViews: [BookWebView] {
            controller.view.subviews.compactMap { $0 as? BookWebView }
        }

        func close() {
            controller.cleanup()
            window.isHidden = true
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @MainActor
    static func makeReader(
        _ archive: EPUBArchive,
        preferences: BookReaderPreferences = BookReaderPreferences(layoutMode: .paged),
        at locator: BookLocator? = nil
    ) -> BookReaderViewController {
        let edition = Edition(
            id: "b:epub",
            key: "epub",
            label: "EPUB",
            pageCount: 1,
            isDefault: true,
            mediaKind: .epub,
            volumeID: "b"
        )
        return BookReaderViewController(
            volume: Volume(id: "b", sourceID: "s", seriesID: "r", title: "B", mediaKind: .epub, editions: [edition]),
            archive: archive,
            editions: [edition],
            activeEditionKey: "epub",
            initialLocator: locator,
            preferences: preferences
        )
    }
    #endif
}

#if canImport(UIKit)
/// Serves one page under the book's scheme, without a content policy.
private final class PageHandler: NSObject, WKURLSchemeHandler {
    private let html: String

    init(html: String) {
        self.html = html
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let url = task.request.url!
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/html; charset=utf-8"]
        )!
        task.didReceive(response)
        task.didReceive(Data(html.utf8))
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

/// Asks `BookContentPolicy` about every navigation, as the reader does.
private final class DecidingDelegate: NSObject, WKNavigationDelegate {
    private(set) var finished = 0
    private(set) var refused = 0

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let decision = (webView as! BookWebView).navigationDecision(for: navigationAction, isOpenChapter: true)
        refused += decision == .allow ? 0 : 1
        decisionHandler(decision == .allow ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        (webView as? BookWebView)?.documentArrived(with: navigation)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished += 1
    }
}

/// A request for a file of the book, made by a test instead of WebKit.
private final class RecordingSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    private(set) var isFinished = false

    init(request: URLRequest) {
        self.request = request
    }

    func didReceive(_ response: URLResponse) {}
    func didReceive(_ data: Data) {}

    func didFinish() {
        isFinished = true
    }

    func didFailWithError(_ error: any Error) {
        Issue.record(error)
        isFinished = true
    }
}

private final class LoadCounter: NSObject, WKNavigationDelegate {
    private(set) var finished = 0

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished += 1
    }
}

private final class MessageRecorder: NSObject, WKScriptMessageHandler {
    private(set) var pageCounts: [Int] = []

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        pageCounts.append((message.body as? [String: Any])?["pageCount"] as? Int ?? -1)
    }
}

/// A server on 127.0.0.1 that keeps the path of every request, and "connection" for one that sends none.
private final class NetworkListener: @unchecked Sendable {
    let base: String
    private let descriptor: Int32
    private let lock = NSLock()
    private var paths: Set<String> = []

    var received: Set<String> {
        lock.withLock { paths }
    }

    init() throws {
        descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listening = descriptor
        let isListening = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listening, $0, length) == 0
                    && listen(listening, 64) == 0
                    && getsockname(listening, $0, &length) == 0
            }
        }
        guard listening >= 0, isListening else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        base = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))"
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(listening, nil, nil)
                guard client >= 0 else { return }
                DispatchQueue.global().async { self?.answer(client) }
            }
        }
    }

    deinit {
        close(descriptor)
    }

    private func answer(_ client: Int32) {
        defer { close(client) }
        var enabled: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        lock.withLock { _ = paths.insert("connection") }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = read(client, &buffer, buffer.count)
        guard count > 0 else { return }
        let parts = String(decoding: buffer[..<count], as: UTF8.self).split(separator: " ")
        guard parts.count > 1 else { return }
        lock.withLock { _ = paths.insert(String(parts[1])) }
        let reply = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nAccess-Control-Allow-Origin: *\r\n"
            + "Content-Length: 2\r\nConnection: close\r\n\r\nok"
        _ = reply.withCString { write(client, $0, strlen($0)) }
    }
}
#endif
