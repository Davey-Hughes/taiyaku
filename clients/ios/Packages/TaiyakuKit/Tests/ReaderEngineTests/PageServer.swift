#if canImport(UIKit)
import Foundation
import os
import TaiyakuAPI
import UIKit

/// Answers a server's page route with white pages: fitted inside `w`, or whole without it.
final class PageServer: @unchecked Sendable {
    /// The size pages are fitted inside. Small, so that tests render and decode little.
    static let longEdge = 220

    private let host = "pages-\(UUID().uuidString.lowercased()).taiyaku.test"
    private let session: URLSession
    private let sizes: [CGSize]
    private let lock = NSLock()
    private var rendered: [String: Data] = [:]
    private var log: [String] = []
    private var loading: [String] = []
    private var abandoned: [String] = []
    private var mostOriginalsAtOnce = 0
    private var heldOriginals: Set<Int>
    private var holdsFitted = false
    private var failingOriginals: Set<Int> = []
    private var originalsFailingOnce: Set<Int> = []
    private var failingPages: Set<Int> = []

    @MainActor
    init(sizes: [CGSize], heldOriginals: Set<Int> = []) {
        self.sizes = sizes
        self.heldOriginals = heldOriginals
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PageRoute.self]
        session = URLSession(configuration: configuration)
        for size in sizes + sizes.map(Self.fitted) where rendered["\(size)"] == nil {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            rendered["\(size)"] = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
        }
        PageRoute.servers.withLock { $0[host] = WeakServer(server: self) }
    }

    deinit {
        _ = PageRoute.servers.withLock { $0.removeValue(forKey: host) }
    }

    func provider() -> TaiyakuRemotePageProvider {
        TaiyakuRemotePageProvider(
            client: TaiyakuClient(baseURL: URL(string: "https://\(host)/")!, credentials: nil, session: session),
            work: "work",
            edition: "raw",
            pageCount: sizes.count,
            longEdge: Self.longEdge
        )
    }

    static func fitted(_ size: CGSize) -> CGSize {
        let scale = min(1, CGFloat(longEdge) / max(size.width, size.height))
        return CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }

    func releaseOriginals(_ pages: Set<Int>) {
        lock.withLock { heldOriginals.subtract(pages) }
    }

    func setFittedHeld(_ isHeld: Bool) {
        lock.withLock { holdsFitted = isHeld }
    }

    /// Makes the originals of `pages` fail from now on, and no others.
    func failOriginals(of pages: Set<Int>) {
        lock.withLock { failingOriginals = pages }
    }

    /// Makes the next answer for the page's original a failure.
    func failOriginalOnce(of page: Int) {
        lock.withLock { _ = originalsFailingOnce.insert(page) }
    }

    /// Makes `pages` fail from now on, fitted or not.
    func fail(_ pages: Set<Int>) {
        lock.withLock { failingPages = pages }
    }

    /// Every request so far, in order: `4w` for page 4 fitted, `4` for its original.
    var requests: [String] { lock.withLock { log } }
    var originalsRequested: [Int] { requests.compactMap { Int($0) } }
    /// Requests given up before they were answered.
    var abandonedRequests: [String] { lock.withLock { abandoned } }
    /// Whether nothing asked for so far still waits for its answer.
    var isIdle: Bool { lock.withLock { loading.isEmpty } }
    var mostOriginalsLoadingAtOnce: Int { lock.withLock { mostOriginalsAtOnce } }

    fileprivate func start(_ request: String) {
        lock.withLock {
            log.append(request)
            loading.append(request)
            mostOriginalsAtOnce = max(mostOriginalsAtOnce, loading.count { Int($0) != nil })
        }
    }

    fileprivate func end(_ request: String, isAbandoned: Bool) {
        lock.withLock {
            guard let index = loading.firstIndex(of: request) else { return }
            loading.remove(at: index)
            if isAbandoned { abandoned.append(request) }
        }
    }

    /// The answer, or `nil` while it is held back.
    fileprivate func answer(page: Int, isFitted: Bool) -> (status: Int, body: Data)? {
        lock.withLock {
            if isFitted ? holdsFitted : heldOriginals.contains(page) { return nil }
            if failingPages.contains(page) { return (503, Data()) }
            if isFitted { return (200, rendered["\(Self.fitted(sizes[page]))"] ?? Data()) }
            if originalsFailingOnce.remove(page) != nil || failingOriginals.contains(page) { return (503, Data()) }
            return (200, rendered["\(sizes[page])"] ?? Data())
        }
    }
}

private struct WeakServer {
    weak var server: PageServer?
}

private final class PageRoute: URLProtocol, @unchecked Sendable {
    static let servers = OSAllocatedUnfairLock<[String: WeakServer]>(initialState: [:])

    private let isStopped = OSAllocatedUnfairLock(initialState: false)
    private let name = OSAllocatedUnfairLock(initialState: "")

    private var server: PageServer? {
        guard let host = request.url?.host else { return nil }
        return Self.servers.withLock { $0[host]?.server }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let page = Int(url.lastPathComponent) else { return }
        let isFitted = url.query != nil
        let name = "\(page)" + (isFitted ? "w" : "")
        self.name.withLock { $0 = name }
        server?.start(name)
        poll(url: url, page: page, isFitted: isFitted, name: name)
    }

    private func poll(url: URL, page: Int, isFitted: Bool, name: String) {
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(5)) { [self] in
            guard !isStopped.withLock({ $0 }), let server else { return }
            guard let answer = server.answer(page: page, isFitted: isFitted) else {
                poll(url: url, page: page, isFitted: isFitted, name: name)
                return
            }
            server.end(name, isAbandoned: false)
            let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: answer.body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        isStopped.withLock { $0 = true }
        server?.end(name.withLock { $0 }, isAbandoned: true)
    }
}
#endif
