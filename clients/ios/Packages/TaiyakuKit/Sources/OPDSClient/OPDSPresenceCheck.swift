import CoreModels
import Foundation

/// What a server says of an address that its lists no longer have.
public enum OPDSPresence: Sendable, Equatable {
    case there
    /// 404 or 410.
    case gone
    /// Any other answer, or none. It proves nothing.
    case unknown
}

/// Asks servers for addresses, one after the other and with the pauses that they ask for.
public struct OPDSPresenceCheck: Sendable {
    /// Each can take as long as the timeout of a request.
    private static let mostUnansweredInARow = 3

    private let adapter: OPDSAdapter
    private let authHeader: SourceAuthorization?
    private let awaitForeground: @Sendable () async throws -> Int
    private var waited: TimeInterval = 0
    private var unansweredInARow: [WebOrigin: Int] = [:]
    /// Those that are not asked any more.
    private var givenUp: Set<WebOrigin> = []

    /// `awaitForeground` is as for `OPDSAdapter.buildLibraryIndex`.
    public init(
        adapter: OPDSAdapter, authHeader: SourceAuthorization?,
        awaitForeground: @escaping @Sendable () async throws -> Int = { 0 }
    ) {
        self.adapter = adapter
        self.authHeader = authHeader
        self.awaitForeground = awaitForeground
    }

    /// Throws only when the task is cancelled. A server that does not answer, or turns requests away again and again, is
    /// asked nothing more, and the rest of its addresses are `unknown`.
    public mutating func presence(of url: URL) async throws -> OPDSPresence {
        guard let server = WebOrigin(authHeader?.address(for: url) ?? url) else { return .unknown }
        var wasTurnedAway = false
        while !givenUp.contains(server) {
            let departures = try await awaitForeground()
            switch try await adapter.askForPresence(of: url, authHeader: authHeader) {
            case .answer(let presence):
                unansweredInARow[server] = 0
                return presence
            case .turnedAway(let pause):
                guard !wasTurnedAway, waited + pause <= adapter.maxPauseInAll else {
                    givenUp.insert(server)
                    break
                }
                wasTurnedAway = true
                waited += pause
                try await adapter.patience.pause(.seconds(pause))
            case .noAnswer:
                // The system drops the connections of a suspended app, which says nothing about the server.
                if try await awaitForeground() != departures { continue }
                unansweredInARow[server, default: 0] += 1
                if unansweredInARow[server, default: 0] >= Self.mostUnansweredInARow { givenUp.insert(server) }
                return .unknown
            }
        }
        return .unknown
    }
}

extension OPDSAdapter {
    enum PresenceAnswer: Sendable {
        case answer(OPDSPresence)
        /// With the seconds that the server wants to be left alone.
        case turnedAway(TimeInterval)
        case noAnswer
    }

    /// Asks the server for the headers of an address alone. The sign-in goes where that of a feed would.
    ///
    /// Throws only when the task is cancelled.
    public func presence(of url: URL, authHeader: SourceAuthorization?) async throws -> OPDSPresence {
        guard case .answer(let presence) = try await askForPresence(of: url, authHeader: authHeader) else { return .unknown }
        return presence
    }

    func askForPresence(of url: URL, authHeader: SourceAuthorization?) async throws -> PresenceAnswer {
        do {
            var answer = try await headers(of: url, method: "HEAD", authHeader: authHeader)
            if [405, 501].contains(answer.response.statusCode) {
                answer = try await headers(of: url, method: "GET", authHeader: authHeader)
            }
            if let pause = Self.pause(askedForBy: answer.response) { return .turnedAway(pause) }
            return .answer(Self.presence(told: answer))
        } catch {
            try Task.checkCancellation()
            return .noAnswer
        }
    }

    private typealias Headers = (asked: URL, response: HTTPURLResponse, hasLeftServer: Bool)

    private func headers(of url: URL, method: String, authHeader: SourceAuthorization?) async throws -> Headers {
        var request = URLRequest(url: url, authorization: authHeader)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = effectiveMetadataTimeout()
        request.setValue(Self.acceptHeader, forHTTPHeaderField: "Accept")

        let asked = request.url ?? url
        let lease = sessions.sessionLease(for: authHeader, reaching: asked)
        defer { withExtendedLifetime(lease) {} }
        let redirects = CredentialRedirectPolicy()
        let (body, response) = try await (session ?? lease?.session ?? sessions.cookieLessSession)
            .bytes(for: request, delegate: redirects)
        // What follows the headers of a GET is the whole book.
        body.task.cancel()
        guard let response = response as? HTTPURLResponse else { throw OPDSError.invalidResponse }
        let refusal = redirects.refusal(of: response, to: request, authorization: nil, rejectAnyDeparture: true)
        return (asked, response, refusal != nil)
    }

    private static func presence(told answer: Headers) -> OPDSPresence {
        guard !answer.hasLeftServer else { return .unknown }
        let isAtItsAddress = isAddress(answer.response.url ?? answer.asked, ofWhatIsAt: answer.asked)
        switch answer.response.statusCode {
        case 200...299:
            // A server can send whoever has to sign in to a page for that, and it can have one page for all that it does
            // not know.
            guard let type = answer.response.value(forHTTPHeaderField: "Content-Type").map(mediaType(of:)) else {
                return isAtItsAddress ? .there : .unknown
            }
            return webPageTypes.contains(type) || signInTypes.contains(type) ? .unknown : .there
        case 404, 410:
            return isAtItsAddress ? .gone : .unknown
        default:
            return .unknown
        }
    }

    private static let webPageTypes: Set<String> = ["text/html", "application/xhtml+xml"]

    /// Whether an address on the same server can be another one of the same book, by the last part of its path. A redirect to
    /// any other, such as that of a sign-in page, says nothing of the book.
    private static func isAddress(_ url: URL, ofWhatIsAt asked: URL) -> Bool {
        url.absoluteString == asked.absoluteString
            || url.deletingPathExtension().lastPathComponent == asked.deletingPathExtension().lastPathComponent
            && (asked.query == nil || url.query == asked.query)
    }
}
