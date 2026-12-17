import Foundation

/// What a book may load, and where it may navigate.
///
/// A chapter is a web page by a stranger. It may show what is inside its own EPUB and nothing else:
/// a request to the network would tell someone that the book is open, or reach a device on the
/// person's own network.
enum BookContentPolicy {
    static let scheme = "taiyaku-epub"

    /// The `Content-Security-Policy` sent with every file of the book, for the files that become
    /// documents of their own, such as an SVG or a frame. Books style themselves inline.
    static let contentSecurityPolicy = [
        "default-src 'none'",
        "script-src 'none'",
        "img-src \(scheme): data:",
        "media-src \(scheme): data:",
        "font-src \(scheme): data:",
        "style-src \(scheme): data: 'unsafe-inline'",
        "frame-src \(scheme):",
        "object-src \(scheme):",
        "base-uri \(scheme):",
        "form-action 'none'",
    ].joined(separator: "; ")

    /// Content rules for the web view. A content policy lets `<link rel="preconnect">` open a connection
    /// and `<link rel="dns-prefetch">` look up a host; these rules stop both. They name the schemes of
    /// the network instead of exempting the book's, so that no reading of them can block the book.
    static let networkBlockRules = """
    [{"trigger": {"url-filter": "^https?:"}, "action": {"type": "block"}},
     {"trigger": {"url-filter": "^wss?:"}, "action": {"type": "block"}}]
    """

    enum NavigationDecision: Equatable {
        case allow
        case cancel
        /// Give the link to the reader, which turns to the chapter or opens the browser.
        case openLink(URL)
    }

    /// A content policy does not cover navigation: a `<meta http-equiv="refresh">` would replace the
    /// chapter with a remote page. `ChapterNavigation` decides what else a document may ask for.
    static func navigationDecision(
        url: URL?,
        isTappedLink: Bool,
        isOpenChapter: Bool,
        isMainFrame: Bool
    ) -> NavigationDecision {
        guard let url else { return .cancel }
        if isTappedLink {
            return isOpenChapter ? .openLink(url) : .cancel
        }
        switch url.scheme?.lowercased() {
        case scheme:
            return .allow
        case "about":
            return isMainFrame ? .cancel : .allow
        default:
            return .cancel
        }
    }
}

/// Tells the navigations the reader asked for from those a chapter makes by itself, for one web view.
///
/// With a `<meta http-equiv="refresh">` a chapter could put another chapter on screen while the reader
/// still counts the pages of this one, or load itself again without end.
///
/// WebKit asks about every navigation without saying who wants it. The reader knows when it asked for a
/// chapter and when a document arrived, so its web view is open from the one until the other, and shut
/// while the chapter is on screen. Where WebKit does not behave as expected here, the web view stays
/// open too long: a refresh gets through, and no chapter is kept from opening.
struct ChapterNavigation {
    private enum State {
        /// The chapter has arrived. Nothing but the reader may replace it.
        case shut
        /// The reader has asked for a chapter, and WebKit has not asked about that address yet.
        case open
        /// WebKit has asked about the chapter's address and was told to load it.
        case underWay
    }

    private var state = State.shut
    /// What the reader asked for last.
    private(set) var chapterURL: URL?
    private var frameURLs: Set<URL> = []

    var isShut: Bool { state == .shut }

    /// Call this just before every load.
    mutating func readerAsks(for url: URL) {
        chapterURL = url
        state = .open
        frameURLs = []
    }

    /// Whether the main frame may go to `url`.
    ///
    /// Until WebKit asks about the chapter's own address, any other is allowed: it belongs to a load that
    /// this one replaces, or is the chapter's, written in a way the reader does not recognise.
    mutating func allowsInMainFrame(_ url: URL) -> Bool {
        switch state {
        case .shut:
            return false
        case .open:
            if url == chapterURL { state = .underWay }
            return true
        case .underWay:
            return url == chapterURL
        }
    }

    /// Whether a frame of the chapter that shows `shownURL` may go to `url`. A document loaded into a
    /// frame stays there; any other frame is still waiting for its first one.
    mutating func allowsInFrame(_ url: URL, showing shownURL: URL?) -> Bool {
        if let shownURL, frameURLs.contains(shownURL) { return false }
        if url.scheme?.lowercased() == BookContentPolicy.scheme { frameURLs.insert(url) }
        return true
    }

    /// Call this when a document has replaced the one in the main frame. One that arrives before WebKit has
    /// asked about the chapter belongs to an earlier load, unless it is known to come from the last one.
    mutating func documentArrived(fromLastLoad: Bool) {
        if state == .underWay || fromLastLoad { state = .shut }
    }
}
