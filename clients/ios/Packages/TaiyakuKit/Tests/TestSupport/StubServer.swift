import Foundation
import os

/// A server of its own host. It answers by path, and with 404 otherwise.
public struct StubServer: Sendable {
    public struct Answer: Sendable {
        var status: Int
        var type: String?
        var body: String
        var isHTTP: Bool

        /// With `isHTTP: false` the response has no status, as the system's has none for an address that is not HTTP.
        public init(status: Int = 200, type: String? = nil, body: String = "", isHTTP: Bool = true) {
            self.status = status
            self.type = type
            self.body = body
            self.isHTTP = isHTTP
        }
    }

    /// For a session that the code under test makes itself.
    public static let protocolClass: URLProtocol.Type = StubURLProtocol.self

    public let session: URLSession
    private let host = "stub-\(UUID().uuidString.lowercased()).example"

    public init(_ answers: [String: Answer]) {
        StubURLProtocol.servers.withLock { [host] in $0[host] = .init(answers: answers) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Self.protocolClass]
        session = URLSession(configuration: configuration)
    }

    public var requests: [URLRequest] {
        StubURLProtocol.servers.withLock { [host] in $0[host]?.requests ?? [] }
    }

    public var requestedPaths: [String] {
        requests.compactMap { $0.url?.path }
    }

    public func url(_ path: String) -> URL {
        URL(string: "https://\(host)\(path)")!
    }

    public func stop() {
        session.invalidateAndCancel()
        StubURLProtocol.servers.withLock { [host] in $0[host] = nil }
    }
}

private final class StubURLProtocol: URLProtocol {
    struct Server: Sendable {
        let answers: [String: StubServer.Answer]
        var requests: [URLRequest] = []
    }

    static let servers = OSAllocatedUnfairLock<[String: Server]>(initialState: [:])

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let answer = Self.servers.withLock { [request] servers in
            servers[host]?.requests.append(request)
            return servers[host]?.answers[url.path]
        } ?? StubServer.Answer(status: 404)
        let headers = answer.type.map { ["Content-Type": $0] }
        let response = answer.isHTTP
            ? HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil, headerFields: headers)!
            : URLResponse(url: url, mimeType: nil, expectedContentLength: -1, textEncodingName: nil)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
