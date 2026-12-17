#if canImport(UIKit)
import ArchiveReader
import CoreModels
import Foundation
import WebKit

/// Serves EPUB archive entries directly from ZIP storage into `WKWebView` with zero disk extraction
/// and injects the active typography/theme stylesheet before the first paint to prevent white flashes.
@MainActor
final class EPUBURLSchemeHandler: NSObject, WKURLSchemeHandler {
    private struct ResourcePayload: Sendable {
        let data: Data
        let contentType: String
        let isHTMLDocument: Bool
        let bridgeScript: String?
    }

    nonisolated static let scheme = BookContentPolicy.scheme
    nonisolated static let host = "book"
    nonisolated static let spineQueryItemName = "taiyaku_spine"

    private var archive: EPUBArchive
    private(set) var archiveHost: String = UUID().uuidString.lowercased()
    private var preferences: BookReaderPreferences
    private var metrics: BookViewportMetrics
    private var isVertical: Bool
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var stoppedTasks: Set<ObjectIdentifier> = []

    init(
        archive: EPUBArchive,
        preferences: BookReaderPreferences,
        metrics: BookViewportMetrics,
        isVertical: Bool = false
    ) {
        self.archive = archive
        self.preferences = preferences
        self.metrics = metrics
        self.isVertical = isVertical
        super.init()
    }

    func update(
        archive: EPUBArchive? = nil,
        preferences: BookReaderPreferences? = nil,
        metrics: BookViewportMetrics? = nil,
        isVertical: Bool? = nil
    ) {
        if let archive {
            self.archive = archive
            self.archiveHost = UUID().uuidString.lowercased()
        }
        if let preferences { self.preferences = preferences }
        if let metrics { self.metrics = metrics }
        if let isVertical { self.isVertical = isVertical }
    }

    nonisolated static func url(forArchivePath path: String, host: String = host) -> URL {
        let segments = path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { segment -> String in
                String(segment).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(segment)
            }
        let joined = segments.joined(separator: "/")
        return URL(string: "\(scheme)://\(host)/\(joined)") ?? URL(string: "\(scheme)://\(host)/")!
    }

    /// Builds the top-level URL loaded for an EPUB spine item, marking non-HTML spine entries
    /// (such as SVG or raster cover pages) so subresource `<img>` fetches are never wrapped.
    nonisolated static func spineURL(for item: EPUBSpineItem, host: String = host) -> URL {
        let base = url(forArchivePath: item.path, host: host)
        let inferredMime = EPUBArchive.mimeType(forPath: item.path).lowercased()
        if inferredMime == "application/xhtml+xml" || inferredMime == "text/html" {
            return base
        }
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        var queryItems = components?.queryItems ?? []
        queryItems.append(URLQueryItem(name: spineQueryItemName, value: "1"))
        components?.queryItems = queryItems
        return components?.url ?? base
    }

    nonisolated static func isTopLevelSpineRequest(_ url: URL) -> Bool {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return false
        }
        return items.contains { $0.name == spineQueryItemName && $0.value == "1" }
    }

    nonisolated static func archivePath(from url: URL) -> String {
        var path = url.path
        while path.hasPrefix("/") {
            path.removeFirst()
        }
        return path
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        stoppedTasks.remove(taskID)

        guard let requestURL = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(
                NSError(domain: "EPUBURLSchemeHandler", code: 400, userInfo: [NSLocalizedDescriptionKey: "Missing URL"])
            )
            return
        }

        let path = Self.archivePath(from: requestURL)
        let isTopLevelSpine = Self.isTopLevelSpineRequest(requestURL)
        // The bridge belongs to the chapter, so the web view's own word counts beside WebKit's.
        let isMainDocument = (webView as? BookWebView)?.isWaiting(for: requestURL) == true
            || urlSchemeTask.request.mainDocumentURL.map { $0 == requestURL } ?? true
        let currentArchive = archive
        let currentHost = requestURL.host ?? archiveHost
        let currentPrefs = preferences
        let currentMetrics = metrics
        let currentIsVertical = isVertical

        activeTasks[taskID] = Task(priority: .userInitiated) { [weak self] in
            do {
                let payload = try await Self.buildPayload(
                    archive: currentArchive,
                    host: currentHost,
                    path: path,
                    isTopLevelSpine: isTopLevelSpine,
                    preferences: currentPrefs,
                    metrics: currentMetrics,
                    isVertical: currentIsVertical
                )
                let networkBlock = await BookWebView.networkBlock()

                guard let self else { return }
                guard !self.shouldAbortTask(taskID) else { return }

                // Without its headers the document would arrive without the content policy.
                guard let response = HTTPURLResponse(
                    url: requestURL,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": payload.contentType,
                        "Content-Length": "\(payload.data.count)",
                        "Content-Security-Policy": BookContentPolicy.contentSecurityPolicy,
                        "Cache-Control": payload.isHTMLDocument ? "no-store" : "max-age=3600",
                    ]
                ) else {
                    throw URLError(.cannotParseResponse)
                }

                if let bridgeScript = payload.bridgeScript, isMainDocument {
                    (webView as? BookWebView)?.prepareForDocument(
                        bridgeScript: bridgeScript,
                        networkBlock: networkBlock
                    )
                }
                urlSchemeTask.didReceive(response)
                guard !self.shouldAbortTask(taskID) else { return }
                urlSchemeTask.didReceive(payload.data)
                guard !self.shouldAbortTask(taskID, removeActive: true) else { return }
                urlSchemeTask.didFinish()
            } catch {
                guard let self else { return }
                guard !self.shouldAbortTask(taskID, removeActive: true) else { return }
                urlSchemeTask.didFailWithError(error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        if let task = activeTasks.removeValue(forKey: taskID) {
            stoppedTasks.insert(taskID)
            task.cancel()
        }
    }

    private func shouldAbortTask(_ taskID: ObjectIdentifier, removeActive: Bool = false) -> Bool {
        let wasStopped = stoppedTasks.remove(taskID) != nil
        if removeActive || wasStopped || Task.isCancelled {
            activeTasks.removeValue(forKey: taskID)
        }
        return Task.isCancelled || wasStopped
    }

    private nonisolated static func buildPayload(
        archive: EPUBArchive,
        host: String,
        path: String,
        isTopLevelSpine: Bool,
        preferences: BookReaderPreferences,
        metrics: BookViewportMetrics,
        isVertical: Bool
    ) async throws -> ResourcePayload {
        let rawData = try await archive.resourceData(forPath: path)
        let mime = EPUBArchive.mimeType(forPath: path)
        let isHTMLDocument = mime == "application/xhtml+xml" || mime == "text/html"

        if isHTMLDocument || isTopLevelSpine {
            let htmlString: String
            if isHTMLDocument {
                htmlString = BookThemeCSSGenerator.decodeText(rawData) ?? ""
            } else {
                htmlString = BookThemeCSSGenerator.makeNonHTMLSpineDocument(
                    data: rawData,
                    mimeType: mime,
                    rawResourceURL: Self.url(forArchivePath: path, host: host)
                )
            }
            let css = BookThemeCSSGenerator.makeCSS(
                preferences: preferences,
                metrics: metrics,
                isVertical: isVertical
            )
            let script = BookThemeCSSGenerator.makeBridgeScript(
                viewportWidth: metrics.width,
                viewportHeight: metrics.height,
                isPaged: preferences.layoutMode == .paged,
                isVertical: isVertical
            )
            let injected = BookThemeCSSGenerator.injectReaderAssets(
                into: htmlString,
                css: css,
                isXHTML: mime == "application/xhtml+xml"
            )
            return ResourcePayload(
                data: Data(injected.utf8),
                contentType: "text/html; charset=utf-8",
                isHTMLDocument: true,
                bridgeScript: script
            )
        }

        return ResourcePayload(
            data: rawData,
            contentType: mime,
            isHTMLDocument: false,
            bridgeScript: nil
        )
    }
}
#endif
