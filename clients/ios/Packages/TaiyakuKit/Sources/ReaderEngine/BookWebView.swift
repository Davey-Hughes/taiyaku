#if canImport(UIKit)
import WebKit

/// The web view that shows a chapter.
///
/// The chapter's own scripts are off. The reader's bridge runs in a content world of its own, where
/// the chapter can neither see nor call it, and so does every script the reader evaluates here.
final class BookWebView: WKWebView {
    static let bridgeWorld = WKContentWorld.world(name: "taiyaku-reader")
    private static let messageName = "taiyakuBook"
    private static var compiledNetworkBlock: WKContentRuleList?
    private var hasNetworkBlock = false
    private var chapterNavigation = ChapterNavigation()
    private var lastLoad: WKNavigation?

    /// `BookContentPolicy.networkBlockRules`, compiled once per launch. `nil` when WebKit cannot store
    /// them; the book still opens, since the content policy blocks everything but connection hints.
    static func networkBlock() async -> WKContentRuleList? {
        if let compiledNetworkBlock { return compiledNetworkBlock }
        compiledNetworkBlock = try? await WKContentRuleListStore.default()?.compileContentRuleList(
            forIdentifier: "taiyaku-book",
            encodedContentRuleList: BookContentPolicy.networkBlockRules
        )
        return compiledNetworkBlock
    }

    static func makeConfiguration(
        schemeHandler: any WKURLSchemeHandler,
        messageHandler: any WKScriptMessageHandler
    ) -> WKWebViewConfiguration {
        let contentController = WKUserContentController()
        contentController.add(messageHandler, contentWorld: bridgeWorld, name: messageName)

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController = contentController
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: BookContentPolicy.scheme)
        configuration.allowsInlineMediaPlayback = true
        return configuration
    }

    /// Sets up the next chapter document: `bridgeScript` becomes its bridge and `networkBlock` keeps it
    /// off the network. Call it before that document arrives, or it loads without them.
    func prepareForDocument(bridgeScript: String, networkBlock: WKContentRuleList?) {
        let contentController = configuration.userContentController
        if let networkBlock, !hasNetworkBlock {
            contentController.add(networkBlock)
            hasNetworkBlock = true
        }
        contentController.removeAllUserScripts()
        contentController.addUserScript(
            WKUserScript(
                source: bridgeScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: Self.bridgeWorld
            )
        )
    }

    func removeBridge() {
        let contentController = configuration.userContentController
        contentController.removeAllUserScripts()
        contentController.removeScriptMessageHandler(forName: Self.messageName, contentWorld: Self.bridgeWorld)
    }

    // MARK: - Navigation

    /// Every load goes through here, so the reader's own are always known.
    @discardableResult
    override func load(_ request: URLRequest) -> WKNavigation? {
        if let url = request.url {
            chapterNavigation.readerAsks(for: url)
        }
        lastLoad = super.load(request)
        return lastLoad
    }

    func navigationDecision(
        for action: WKNavigationAction,
        isOpenChapter: Bool
    ) -> BookContentPolicy.NavigationDecision {
        let isMainFrame = action.targetFrame?.isMainFrame ?? true
        let decision = BookContentPolicy.navigationDecision(
            url: action.request.url,
            isTappedLink: action.navigationType == .linkActivated,
            isOpenChapter: isOpenChapter,
            isMainFrame: isMainFrame
        )
        guard decision == .allow, let url = action.request.url else { return decision }
        let isAllowed = isMainFrame
            ? chapterNavigation.allowsInMainFrame(url)
            : chapterNavigation.allowsInFrame(url, showing: action.targetFrame?.request.url)
        return isAllowed ? .allow : .cancel
    }

    /// Call this when the web view commits `navigation`.
    func documentArrived(with navigation: WKNavigation?) {
        chapterNavigation.documentArrived(fromLastLoad: navigation != nil && navigation === lastLoad)
    }

    /// Whether WebKit speaks of the chapter that the reader asked for last, and not of one it has replaced.
    func isLastLoad(_ navigation: WKNavigation?) -> Bool {
        navigation == nil || navigation === lastLoad
    }

    /// Whether `url` is the chapter that the reader asked for and that has not arrived.
    func isWaiting(for url: URL) -> Bool {
        !chapterNavigation.isShut && Self.isSameFile(url, chapterNavigation.chapterURL)
    }

    /// Whether the chapter is gone and nothing is bringing it back.
    ///
    /// When the web process ends, WebKit loads the page again by itself. That load is refused like any
    /// other the reader did not ask for, and the web view stays empty. Ask this after a refusal, and load
    /// the chapter again if so: whatever was refused, the reader's chapter is then on screen.
    func isChapterMissing() async -> Bool {
        guard chapterNavigation.chapterURL != nil else { return false }
        let address = try? await evaluateJavaScript("location.href", in: nil, contentWorld: Self.bridgeWorld)
        guard chapterNavigation.isShut || !isLoading else { return false }
        return !Self.isSameFile((address as? String).flatMap(URL.init(string:)), chapterNavigation.chapterURL)
    }

    private static func isSameFile(_ url: URL?, _ other: URL?) -> Bool {
        guard let url, let other else { return false }
        return EPUBURLSchemeHandler.archivePath(from: url) == EPUBURLSchemeHandler.archivePath(from: other)
    }

    override func evaluateJavaScript(
        _ javaScriptString: String,
        completionHandler: (@MainActor @Sendable (Any?, (any Error)?) -> Void)? = nil
    ) {
        evaluateJavaScript(javaScriptString, in: nil, in: Self.bridgeWorld) { result in
            switch result {
            case .success(let value):
                completionHandler?(value, nil)
            case .failure(let error):
                completionHandler?(nil, error)
            }
        }
    }
}
#endif
