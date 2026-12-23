import CoreModels
import Foundation
import os
import Testing

@testable import TaiyakuAPI

/// Answers each request with its path's last part and its query.
private final class EchoingURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((url.lastPathComponent + (url.query.map { "?\($0)" } ?? "")).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// What page matching asks of an edition and of its pages.
struct PageRefTests {
    private let edition = TaiyakuSidecarEdition(
        label: "Raw",
        members: [
            TaiyakuMember(path: "a.cbz", sha256: "aa", pages: 3),
            TaiyakuMember(path: "b.cbz", sha256: "bb", pages: 4),
        ],
        spreads: [1, 5]
    )

    @Test func aPageIsNamedByItsMemberAndItsPlaceThere() {
        #expect(edition.pageRef(forPage: 0) == PageRef(sha256: "aa", page: 0))
        #expect(edition.pageRef(forPage: 2) == PageRef(sha256: "aa", page: 2))
        #expect(edition.pageRef(forPage: 3) == PageRef(sha256: "bb", page: 0))
        #expect(edition.pageRef(forPage: 6) == PageRef(sha256: "bb", page: 3))
    }

    @Test func aPageInSpreadsHasNoRef() {
        #expect(edition.pageRef(forPage: 1) == nil)
        #expect(edition.pageRef(forPage: 5) == nil)
        // The place of a spread within its own member is not a spread of the edition.
        #expect(edition.pageRef(forPage: 4) == PageRef(sha256: "bb", page: 1))
    }

    @Test func aPageOutOfRangeHasNoRef() {
        #expect(edition.pageRef(forPage: 7) == nil)
        #expect(edition.pageRef(forPage: -1) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aPageToMeasureIsAskedForSmall() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EchoingURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let provider = TaiyakuRemotePageProvider(
            client: TaiyakuClient(
                baseURL: try #require(URL(string: "https://pages.taiyaku.test/")), credentials: nil, session: session
            ),
            work: "tower",
            edition: "raw",
            pageCount: 3,
            longEdge: 2200
        )
        #expect(try await provider.smallPageData(at: 1) == Data("1?w=512".utf8))
        #expect(try await provider.pageData(at: 1) == Data("1?w=2200".utf8))
        await #expect(throws: TaiyakuAPIError.self) { try await provider.smallPageData(at: 3) }
    }
}
