import Foundation

/// The scheme, host and port that make two addresses the same server.
public struct WebOrigin: Sendable, Hashable, CustomStringConvertible {
    public let scheme: String
    public let host: String
    public let port: Int

    public init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = Self.asciiHost(of: url),
              !host.isEmpty
        else {
            return nil
        }
        self.scheme = scheme
        self.host = host
        self.port = url.port ?? Self.defaultPort(for: scheme)
    }

    /// The host in lower case, and in punycode when it is not ASCII.
    ///
    /// The same host arrives in several spellings: as typed, in punycode once an address has been saved
    /// or built from parts, and percent-encoded as the target of a redirect. A host that is not a valid
    /// name once decoded, such as `storage%2F.example`, keeps its spelling and so equals no other.
    private static func asciiHost(of url: URL) -> String? {
        guard let written = url.host(percentEncoded: true) else { return nil }
        let isPlain = written.utf8.allSatisfy { $0 < 0x80 && $0 != UInt8(ascii: "%") }
        // No host name is this long, and a feed can write one of any length.
        guard !isPlain, !written.contains(":"), written.utf8.count <= 1024,
              let decoded = written.removingPercentEncoding
        else {
            return written.lowercased()
        }
        var labels: [String] = []
        let dots = ".\u{3002}\u{FF0E}\u{FF61}"
        for label in decoded.split(omittingEmptySubsequences: false, whereSeparator: dots.contains) {
            let mapped = String(label).precomposedStringWithCompatibilityMapping.lowercased()
                .precomposedStringWithCompatibilityMapping
            let isName = mapped.unicodeScalars.allSatisfy {
                !$0.isASCII || $0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "-" || $0 == "_"
            }
            guard isName else { return written.lowercased() }
            labels.append(Punycode.asciiLabel(mapped))
        }
        return labels.joined(separator: ".")
    }

    private static func defaultPort(for scheme: String) -> Int {
        scheme == "https" ? 443 : 80
    }

    /// Whether a credential for this server may also go to `other`.
    ///
    /// An http server that moves to https answers on the same host, at the port it had or at 443. Any
    /// other port is another server, since several services can run on one machine, and http after
    /// https would put the credential on the network in clear text.
    public func sharesCredential(with other: WebOrigin) -> Bool {
        if self == other { return true }
        return scheme == "http" && other.scheme == "https" && host == other.host
            && (other.port == port || other.port == Self.defaultPort(for: "https"))
    }

    /// The host, with the port when it is not the scheme's usual one.
    public var hostAndPort: String {
        let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return port == Self.defaultPort(for: scheme) ? shownHost : "\(shownHost):\(port)"
    }

    public var description: String {
        "\(scheme)://\(hostAndPort)"
    }
}

/// A source's `Authorization` value together with the server it is for.
///
/// Feeds, manifests and redirects can name any address. The value never travels without its server, so
/// `URLRequest.init(url:authorization:)` can decide for every request whether it may carry it.
public struct SourceAuthorization: Sendable, Hashable {
    /// `nil` for a source without credentials.
    public let headerValue: String?
    public let origin: WebOrigin
    /// Whether the server's cookies are kept for the requests that follow. A source with a credential
    /// always keeps them.
    public let keepsCookies: Bool

    public init?(headerValue: String?, sourceURL: URL?, keepsCookies: Bool = false) {
        guard let sourceURL, let origin = WebOrigin(sourceURL) else { return nil }
        self.headerValue = headerValue.flatMap { $0.isEmpty ? nil : $0 }
        self.origin = origin
        self.keepsCookies = keepsCookies || self.headerValue != nil
    }

    /// Whether `url` is on the source's own server.
    public func covers(_ url: URL) -> Bool {
        WebOrigin(url).map(origin.sharesCredential(with:)) ?? false
    }

    /// The address to fetch `url` at.
    ///
    /// A server behind a TLS proxy can write http links to itself. They go to the https address the
    /// person saved, since the credential must not travel over http and the link does not work without it.
    public func address(for url: URL) -> URL {
        guard origin.scheme == "https",
              let target = WebOrigin(url),
              target.scheme == "http",
              target.host == origin.host,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        else {
            return url
        }
        components.scheme = origin.scheme
        components.port = origin.port == 443 ? nil : origin.port
        return components.url ?? url
    }

    /// The reason to show when the server holding a linked file refuses it, or `nil` when that server is
    /// the source's own and the credential is what it refused.
    public func refusal(statusCode: Int, requestedURL: URL) -> ForeignServerRefusal? {
        let address = address(for: requestedURL)
        guard ForeignServerRefusal.isRefusal(statusCode), !covers(address), let server = WebOrigin(address) else {
            return nil
        }
        return ForeignServerRefusal(cause: .link, server: server, statusCode: statusCode)
    }
}

/// A server that is not the source's own refused a request, so the source's credential is not at fault.
public struct ForeignServerRefusal: Error, LocalizedError, Sendable, Equatable {
    public enum Cause: Sendable, Equatable {
        /// A feed, manifest or cover link names the server.
        case link
        /// The server at this origin redirected the request there. The request carried no credential to
        /// begin with when `droppedCredential` is false.
        case redirect(from: WebOrigin, droppedCredential: Bool)
    }

    public let cause: Cause
    public let server: WebOrigin
    public let statusCode: Int

    public init(cause: Cause, server: WebOrigin, statusCode: Int) {
        self.cause = cause
        self.server = server
        self.statusCode = statusCode
    }

    public static func isRefusal(_ statusCode: Int) -> Bool {
        statusCode == 401 || statusCode == 403
    }

    /// Whether `response` to a request that lost its credential on the way refuses it. Some servers
    /// answer with a sign-in page, and status 200, where the file or feed should be. A server that has
    /// failed sends a web page too, and no other address would help.
    public static func isRefusalWithoutCredential(_ response: HTTPURLResponse) -> Bool {
        isRefusal(response.statusCode)
            || (response.statusCode < 500 && response.mimeType?.lowercased() == "text/html")
    }

    public var errorDescription: String? {
        switch cause {
        case .link:
            return "This link leads to another server, \(server.hostAndPort), which refused the request. "
                + "If that is your own server under another name, use that name in the source's address."
        case .redirect(let origin, let droppedCredential):
            let outcome = droppedCredential ? "so your sign-in was not sent" : "which refused the request"
            return "\(origin) redirected to \(server), \(outcome). Check the source's address."
        }
    }
}

extension URLRequest {
    /// A GET that carries the source's credential and cookies only when `url` is on the source's own
    /// server. A request to any other server carries neither.
    public init(url: URL, authorization: SourceAuthorization?) {
        let address = authorization?.address(for: url) ?? url
        self.init(url: address)
        if let authorization, authorization.keepsCookies, authorization.covers(address) {
            httpShouldHandleCookies = true
            setValue(authorization.headerValue, forHTTPHeaderField: Self.authorizationField)
        } else {
            httpShouldHandleCookies = false
        }
    }

    static let authorizationField = "Authorization"
}

/// Carries one request's credential through redirects.
///
/// `URLSession` removes `Authorization` on every redirect, and keeps sending cookies to any port of the
/// same host. This puts the credential back while each hop stays on the same server, and removes both
/// from the first hop that leaves it to the end of the chain, even if the chain returns.
public final class CredentialRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var lastRequest: URLRequest?
    private var departure: (from: WebOrigin, to: WebOrigin)?
    private var droppedCredential = false

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(
            nextRequest(after: task.originalRequest, response: response, proposed: request)
        )
    }

    func nextRequest(
        after originalRequest: URLRequest?,
        response: HTTPURLResponse,
        proposed: URLRequest
    ) -> URLRequest {
        lock.withLock {
            let previous = lastRequest ?? originalRequest
            var next = proposed
            if departure == nil,
               let previous,
               let from = previous.url.flatMap(WebOrigin.init),
               let target = proposed.url,
               let to = WebOrigin(target)
            {
                if from.sharesCredential(with: to) {
                    if response.statusCode != 303 {
                        // URLSession turns a POST into a GET on 301 and 302. A server that moved to
                        // https answers a sign-in that way, and the sign-in has to arrive as sent.
                        next = previous
                        next.url = target
                    } else {
                        next.httpShouldHandleCookies = previous.httpShouldHandleCookies
                        next.setValue(
                            previous.value(forHTTPHeaderField: URLRequest.authorizationField),
                            forHTTPHeaderField: URLRequest.authorizationField
                        )
                    }
                    lastRequest = next
                    return next
                }
                departure = (from, to)
                droppedCredential = previous.value(forHTTPHeaderField: URLRequest.authorizationField) != nil
            }
            next.httpShouldHandleCookies = false
            next.setValue(nil, forHTTPHeaderField: URLRequest.authorizationField)
            next.setValue(nil, forHTTPHeaderField: "Cookie")
            lastRequest = next
            return next
        }
    }

    /// The reason to show when `response` is a refusal by a server that was not given the credential,
    /// or on any cross-origin redirect when `rejectAnyDeparture` is `true`.
    public func refusal(
        of response: URLResponse,
        to request: URLRequest,
        authorization: SourceAuthorization?,
        rejectAnyDeparture: Bool = false
    ) -> ForeignServerRefusal? {
        guard let http = response as? HTTPURLResponse else { return nil }
        if let authorization, let url = request.url, !authorization.covers(url) {
            return authorization.refusal(statusCode: http.statusCode, requestedURL: url)
        }
        let (departure, droppedCredential) = lock.withLock { (self.departure, self.droppedCredential) }
        guard let departure else { return nil }
        if !rejectAnyDeparture {
            let isRefused = droppedCredential
                ? ForeignServerRefusal.isRefusalWithoutCredential(http)
                : ForeignServerRefusal.isRefusal(http.statusCode)
            guard isRefused else { return nil }
        }
        return ForeignServerRefusal(
            cause: .redirect(from: departure.from, droppedCredential: droppedCredential),
            server: departure.to,
            statusCode: http.statusCode
        )
    }
}

extension URLSession {
    /// Sends a request built by `URLRequest.init(url:authorization:)` under the redirect policy.
    /// Throws `ForeignServerRefusal` when a server other than the source's own refuses it, or on any
    /// cross-origin redirect when `rejectForeignRedirect` is `true`.
    public func data(
        for request: URLRequest,
        authorization: SourceAuthorization?,
        rejectForeignRedirect: Bool = false
    ) async throws -> (Data, URLResponse) {
        let redirects = CredentialRedirectPolicy()
        let (data, response) = try await data(for: request, delegate: redirects)
        if let refusal = redirects.refusal(
            of: response,
            to: request,
            authorization: authorization,
            rejectAnyDeparture: rejectForeignRedirect
        ) {
            throw refusal
        }
        return (data, response)
    }

    /// The download counterpart of `data(for:authorization:)`.
    public func download(
        for request: URLRequest,
        authorization: SourceAuthorization?
    ) async throws -> (URL, URLResponse) {
        let redirects = CredentialRedirectPolicy()
        let (fileURL, response) = try await download(for: request, delegate: redirects)
        if let refusal = redirects.refusal(of: response, to: request, authorization: authorization) {
            try? FileManager.default.removeItem(at: fileURL)
            throw refusal
        }
        return (fileURL, response)
    }
}
