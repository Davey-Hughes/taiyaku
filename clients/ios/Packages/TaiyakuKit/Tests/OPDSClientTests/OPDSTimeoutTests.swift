import Foundation
import os
import Testing
@testable import CoreModels
@testable import OPDSClient

private final class OPDSTimeoutStubProtocol: URLProtocol, @unchecked Sendable {
    private static let handlers = OSAllocatedUnfairLock<[String: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)]>(
        initialState: [:]
    )

    static func register(
        host: String,
        handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    ) {
        handlers.withLock { $0[host] = handler }
    }

    static func unregister(host: String) {
        _ = handlers.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return handlers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host,
              let handler = Self.handlers.withLock({ $0[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("OPDS client timeouts", .serialized, .timeLimit(.minutes(1)))
struct OPDSTimeoutTests {
    @Test("OPDS feed and manifest requests use 10 to 15 second timeout while pages keep their own")
    func opdsFeedManifestAndPageTimeouts() async throws {
        let host = "opds-timeout-\(UUID().uuidString.lowercased()).example"
        let recorded = OSAllocatedUnfairLock<[(String, TimeInterval)]>(initialState: [])

        let feedJSON = Data(#"{"metadata":{"title":"Catalog"},"links":[],"publications":[]}"#.utf8)
        let manifestJSON = Data(#"{"metadata":{"title":"Vol 1"},"readingOrder":[{"href":"/page/0","type":"image/jpeg"}]}"#.utf8)

        OPDSTimeoutStubProtocol.register(host: host) { request in
            let url = try #require(request.url)
            recorded.withLock { $0.append((url.path, request.timeoutInterval)) }
            let headers = ["Content-Type": "application/opds+json"]
            switch url.path {
            case "/opds":
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, feedJSON)
            case "/manifest":
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/divina+json"])!, manifestJSON)
            default:
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/jpeg"])!, Data([0xFF, 0xD8]))
            }
        }
        defer { OPDSTimeoutStubProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OPDSTimeoutStubProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let adapter = OPDSAdapter(session: session)
        _ = try await adapter.detectAndFetchFeed(url: URL(string: "https://\(host)/opds")!, authHeader: nil)
        let pub = try await adapter.fetchPublicationManifest(url: URL(string: "https://\(host)/manifest")!, authHeader: nil)
        let provider = try OPDSRemotePageProvider(
            publication: pub,
            authHeader: nil,
            session: session
        )
        _ = try await provider.pageData(at: 0)

        let entries = recorded.withLock { $0 }
        #expect(entries.count == 3)
        let byPath = Dictionary(uniqueKeysWithValues: entries)
        let feedTimeout = try #require(byPath["/opds"])
        let manifestTimeout = try #require(byPath["/manifest"])
        let pageTimeout = try #require(byPath["/page/0"])

        #expect(feedTimeout >= 10 && feedTimeout <= 15, "Expected 10...15s timeout for /opds, got \(feedTimeout)s")
        #expect(manifestTimeout >= 10 && manifestTimeout <= 15, "Expected 10...15s timeout for /manifest, got \(manifestTimeout)s")
        #expect(pageTimeout > 15 && pageTimeout <= 30, "Expected page timeout in (15, 30] for /page/0, got \(pageTimeout)s")
    }
}
