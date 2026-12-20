import Foundation

/// Async loader supplying bytes for `/book` images keyed by edition, image index, and cache version.
public typealias TaiyakuBookImageLoader = @Sendable (
    _ editionKey: String,
    _ imageIndex: Int,
    _ imageVersion: String?
) async -> (data: Data, mimeType: String?)?

/// Pure-Swift URL builder and parser shared by `TaiyakuBookURLSchemeHandler` and tap hit routing.
public enum TaiyakuBookRoute: Sendable, Equatable {
    case document
    case image(editionKey: String, imageIndex: Int)

    private static let pathSegmentAllowed: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "%/?#[]@!$&'()*+,;=\"<>\\")
        return allowed
    }()

    /// Minimal inline SVG returned when an image cannot be loaded offline or is missing.
    public static let offlinePlaceholderSVG: Data = Data(
        """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 160 100" width="160" height="100" role="img" aria-label="Image unavailable">
          <rect x="2" y="2" width="156" height="96" rx="8" fill="#888888" fill-opacity="0.14" stroke="#888888" stroke-opacity="0.4" stroke-width="2" stroke-dasharray="6 4"/>
          <path d="M52 70 L72 48 L88 64 L100 52 L114 70 Z" fill="#888888" fill-opacity="0.45"/>
          <circle cx="66" cy="36" r="7" fill="#888888" fill-opacity="0.45"/>
          <line x1="44" y1="24" x2="116" y2="76" stroke="#888888" stroke-opacity="0.6" stroke-width="3" stroke-linecap="round"/>
        </svg>
        """.utf8
    )

    public static func documentURL(host: String) -> URL {
        let safeHost = sanitizeHost(host)
        return URL(string: "\(TaiyakuBookHTMLGenerator.scheme)://\(safeHost)/document")!
    }

    public static func imageURL(host: String, editionKey: String, imageIndex: Int) -> URL {
        let safeHost = sanitizeHost(host)
        let encodedEdition = editionKey.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? "edition"
        return URL(string: "\(TaiyakuBookHTMLGenerator.scheme)://\(safeHost)/image/\(encodedEdition)/\(max(0, imageIndex))")!
    }

    /// Parses `taiyaku-book://<host>/document` and `/image/<editionKey>/<index>`.
    /// Uses `percentEncodedPath` so percent-encoded slashes inside edition keys stay in one segment.
    public static func parse(_ url: URL) -> TaiyakuBookRoute? {
        guard url.scheme?.lowercased() == TaiyakuBookHTMLGenerator.scheme else {
            return nil
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let segments = components.percentEncodedPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)

        if segments.isEmpty || (segments.count == 1 && segments[0] == "document") {
            return .document
        }
        guard segments.count == 3,
              segments[0] == "image",
              let editionKey = segments[1].removingPercentEncoding,
              !editionKey.isEmpty,
              editionKey != ".",
              editionKey != "..",
              !editionKey.contains("\0"),
              let imageIndex = Int(segments[2]),
              imageIndex >= 0
        else {
            return nil
        }
        return .image(editionKey: editionKey, imageIndex: imageIndex)
    }

    private static func sanitizeHost(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { scalar in
            (0x30...0x39).contains(scalar.value)
                || (0x41...0x5A).contains(scalar.value)
                || (0x61...0x7A).contains(scalar.value)
                || scalar == "-"
                || scalar == "."
        }
        let cleaned = String(String.UnicodeScalarView(filtered))
        return cleaned.isEmpty ? "book" : cleaned
    }
}

#if canImport(UIKit)
import WebKit

/// Serves rendered `/book` HTML and edition images over `taiyaku-book://` with strict CSP headers.
@MainActor
final class TaiyakuBookURLSchemeHandler: NSObject, WKURLSchemeHandler {
    private var documentData: Data = Data()
    private var imageVersions: [String: String] = [:]
    private let imageLoader: TaiyakuBookImageLoader
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var stoppedTasks: Set<ObjectIdentifier> = []
    private(set) var schemeHost: String = UUID().uuidString.lowercased()

    init(imageLoader: @escaping TaiyakuBookImageLoader) {
        self.imageLoader = imageLoader
        super.init()
    }

    /// Rotates the scheme host before rendering so WebKit never serves cached document or image entries
    /// from an earlier reload.
    func rotateHost() -> String {
        let next = UUID().uuidString.lowercased()
        schemeHost = next
        return next
    }

    func setDocument(html: String, imageVersions: [String: String], host: String) {
        self.documentData = Data(html.utf8)
        self.imageVersions = imageVersions
        self.schemeHost = host
    }

    func cancelAllTasks() {
        for (taskID, task) in activeTasks {
            stoppedTasks.insert(taskID)
            task.cancel()
        }
        activeTasks.removeAll()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        stoppedTasks.remove(taskID)

        guard let requestURL = urlSchemeTask.request.url,
              let route = TaiyakuBookRoute.parse(requestURL)
        else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }

        switch route {
        case .document:
            let data = documentData
            guard let response = HTTPURLResponse(
                url: requestURL,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "text/html; charset=utf-8",
                    "Content-Length": "\(data.count)",
                    "Content-Security-Policy": TaiyakuBookHTMLGenerator.contentSecurityPolicy,
                    "Cache-Control": "no-store",
                ]
            ) else {
                urlSchemeTask.didFailWithError(URLError(.cannotParseResponse))
                return
            }
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()

        case let .image(editionKey, imageIndex):
            let loader = imageLoader
            let version = imageVersions[editionKey]
            activeTasks[taskID] = Task(priority: .userInitiated) { [weak self] in
                let loaded = await loader(editionKey, imageIndex, version)
                guard let self else { return }
                guard !self.shouldAbortTask(taskID) else { return }

                let data: Data
                let contentType: String
                let cacheControl: String
                if let loaded, !loaded.data.isEmpty {
                    data = loaded.data
                    contentType = loaded.mimeType ?? "application/octet-stream"
                    cacheControl = "max-age=3600"
                } else {
                    // Use no-store on the placeholder so a reconnect reload can fetch the real asset.
                    data = TaiyakuBookRoute.offlinePlaceholderSVG
                    contentType = "image/svg+xml"
                    cacheControl = "no-store"
                }

                guard let response = HTTPURLResponse(
                    url: requestURL,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": contentType,
                        "Content-Length": "\(data.count)",
                        "Content-Security-Policy": TaiyakuBookHTMLGenerator.contentSecurityPolicy,
                        "Cache-Control": cacheControl,
                    ]
                ) else {
                    guard !self.shouldAbortTask(taskID, removeActive: true) else { return }
                    urlSchemeTask.didFailWithError(URLError(.cannotParseResponse))
                    return
                }

                urlSchemeTask.didReceive(response)
                guard !self.shouldAbortTask(taskID) else { return }
                urlSchemeTask.didReceive(data)
                guard !self.shouldAbortTask(taskID, removeActive: true) else { return }
                urlSchemeTask.didFinish()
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
}
#endif
