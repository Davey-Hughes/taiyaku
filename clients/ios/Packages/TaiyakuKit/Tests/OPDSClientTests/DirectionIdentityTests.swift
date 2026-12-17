import Foundation
import Testing
@testable import CoreModels
@testable import OPDSClient

private final class DirectionOPDSMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: (String, Data)] = [:]

    static func reset() {
        lock.withLock { handlers = [:] }
    }

    static func register(urlString: String, contentType: String = "application/opds+json", body: String) {
        lock.withLock {
            handlers[urlString] = (contentType, Data(body.utf8))
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let match = Self.lock.withLock { Self.handlers[url.absoluteString] }
        let status = match != nil ? 200 : 404
        let headers = match.map { ["Content-Type": $0.0] } ?? [:]
        let data = match?.1 ?? Data()
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("DirectionIdentityOPDSTests", .serialized)
struct DirectionIdentityOPDSTests {
    @Test func directionOPDSSeriesIDPrecedence() {
        let sourceID = "opds-1"

        let withSeriesID = OPDSPublication(
            id: "pub-1",
            title: "Dungeon Vol 1",
            series: OPDSSeriesInfo(name: "Dungeon", identifier: "urn:series:dungeon", position: 1)
        )
        #expect(
            OPDSAdapter.seriesID(
                sourceID: sourceID,
                publication: withSeriesID,
                contextID: "ctx-ignored",
                contextTitle: "Ignored Context"
            ) == "opds-1:series:urn:series:dungeon"
        )

        let withSeriesNameOnly = OPDSPublication(
            id: "pub-2",
            title: "Yotsuba Vol 1",
            series: OPDSSeriesInfo(name: "Yotsuba&!", identifier: nil, position: 1)
        )
        #expect(
            OPDSAdapter.seriesID(
                sourceID: sourceID,
                publication: withSeriesNameOnly,
                contextID: "ctx-ignored",
                contextTitle: "Ignored"
            ) == "opds-1:series:yotsuba&!"
        )

        let ungroupedA = OPDSPublication(id: "pub-a", title: "Alpha")
        let ungroupedB = OPDSPublication(id: "pub-b", title: "Beta")

        #expect(
            OPDSAdapter.seriesID(
                sourceID: sourceID,
                publication: ungroupedA,
                contextID: "nav-series-9",
                contextTitle: "Saga"
            ) == "opds-1:series:nav-series-9"
        )
        #expect(
            OPDSAdapter.seriesID(
                sourceID: sourceID,
                publication: ungroupedA,
                contextID: nil,
                contextTitle: "Saga"
            ) == "opds-1:series:saga"
        )

        let standaloneA = OPDSAdapter.seriesID(
            sourceID: sourceID,
            publication: ungroupedA,
            contextID: nil,
            contextTitle: nil
        )
        let standaloneB = OPDSAdapter.seriesID(
            sourceID: sourceID,
            publication: ungroupedB,
            contextID: nil,
            contextTitle: nil
        )
        #expect(standaloneA == "opds-1:standalone:pub-a")
        #expect(standaloneB == "opds-1:standalone:pub-b")
        #expect(standaloneA != standaloneB)

        // Whitespace-only series metadata and context values must trim consistently and fall back cleanly.
        let whitespaceSeriesPub = OPDSPublication(
            id: "pub-ws",
            title: "Whitespace Series",
            series: OPDSSeriesInfo(name: "   \t ", identifier: "   ", position: 1)
        )
        #expect(
            OPDSAdapter.seriesID(
                sourceID: sourceID,
                publication: whitespaceSeriesPub,
                contextID: "  \n ",
                contextTitle: "   "
            ) == "opds-1:standalone:pub-ws"
        )
        let paddedSeriesPub = OPDSPublication(
            id: "pub-padded",
            title: "Padded Series",
            series: OPDSSeriesInfo(name: "  Dungeon  ", identifier: "   ", position: 1)
        )
        #expect(
            OPDSAdapter.seriesID(
                sourceID: sourceID,
                publication: paddedSeriesPub,
                contextID: nil,
                contextTitle: nil
            ) == "opds-1:series:dungeon"
        )
    }

    @Test func directionOPDSNormalizeMatchesSeriesIDBuilder() async throws {
        DirectionOPDSMockURLProtocol.reset()
        defer { DirectionOPDSMockURLProtocol.reset() }

        let host = "opds-dir-\(UUID().uuidString.lowercased()).example"
        let rootURL = URL(string: "https://\(host)/opds/v2/catalog")!
        let navSeriesURL = URL(string: "https://\(host)/opds/v2/series/nav-saga")!

        DirectionOPDSMockURLProtocol.register(
            urlString: rootURL.absoluteString,
            body: """
            {
              "metadata": { "title": "Root" },
              "navigation": [
                {
                  "title": "Nav Saga",
                  "href": "\(navSeriesURL.absoluteString)",
                  "type": "application/opds+json",
                  "identifier": "nav-saga-id"
                }
              ],
              "publications": [
                {
                  "metadata": {
                    "identifier": "pub-explicit",
                    "title": "Explicit Vol 1",
                    "belongsTo": { "series": { "name": "Explicit Series", "identifier": "exp-1", "position": 1 } }
                  },
                  "links": [
                    { "rel": "http://opds-spec.org/acquisition", "href": "https://\(host)/exp.cbz", "type": "application/vnd.comicbook+zip" }
                  ]
                },
                {
                  "metadata": {
                    "identifier": "pub-solo",
                    "title": "Solo Book"
                  },
                  "links": [
                    { "rel": "http://opds-spec.org/acquisition", "href": "https://\(host)/solo.cbz", "type": "application/vnd.comicbook+zip" }
                  ]
                }
              ]
            }
            """
        )

        DirectionOPDSMockURLProtocol.register(
            urlString: navSeriesURL.absoluteString,
            body: """
            {
              "metadata": { "title": "Nav Saga" },
              "publications": [
                {
                  "metadata": {
                    "identifier": "pub-nav-child",
                    "title": "Nav Saga Vol 1"
                  },
                  "links": [
                    { "rel": "http://opds-spec.org/acquisition", "href": "https://\(host)/nav1.cbz", "type": "application/vnd.comicbook+zip" }
                  ]
                }
              ]
            }
            """
        )

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DirectionOPDSMockURLProtocol.self]
        let session = URLSession(configuration: config)
        let adapter = OPDSAdapter(session: session)

        let sourceID = "opds-norm"
        let index = try await adapter.buildLibraryIndex(rootURL: rootURL, sourceID: sourceID, authHeader: nil)

        let byID = Dictionary(uniqueKeysWithValues: index.volumes.map { ($0.id, $0) })
        let explicitVol = try #require(byID["\(sourceID):vol:pub-explicit"])
        let navVol = try #require(byID["\(sourceID):vol:pub-nav-child"])
        let soloVol = try #require(byID["\(sourceID):vol:pub-solo"])

        #expect(
            explicitVol.seriesID == OPDSAdapter.seriesID(
                sourceID: sourceID,
                publication: OPDSPublication(
                    id: "pub-explicit",
                    title: "Explicit Vol 1",
                    series: OPDSSeriesInfo(name: "Explicit Series", identifier: "exp-1", position: 1)
                ),
                contextID: nil,
                contextTitle: nil
            )
        )
        #expect(
            navVol.seriesID == OPDSAdapter.seriesID(
                sourceID: sourceID,
                publication: OPDSPublication(id: "pub-nav-child", title: "Nav Saga Vol 1"),
                contextID: nil,
                contextTitle: "Nav Saga"
            )
        )
        #expect(
            soloVol.seriesID == OPDSAdapter.seriesID(
                sourceID: sourceID,
                publication: OPDSPublication(id: "pub-solo", title: "Solo Book"),
                contextID: nil,
                contextTitle: nil
            )
        )

        // Verify OPDS 1.2 Atom navigation entry <id> flows through contextID identically to seriesID().
        let atomRootURL = URL(string: "https://\(host)/opds/v1.2/catalog")!
        let atomSeriesURL = URL(string: "https://\(host)/opds/v1.2/series/atom-42")!
        DirectionOPDSMockURLProtocol.register(
            urlString: atomRootURL.absoluteString,
            contentType: "application/atom+xml",
            body: """
            <?xml version="1.0" encoding="UTF-8"?>
            <feed xmlns="http://www.w3.org/2005/Atom">
              <id>urn:root</id>
              <title>Atom Root</title>
              <entry>
                <id>atom-series-42</id>
                <title>Atom Saga</title>
                <link rel="subsection" href="\(atomSeriesURL.absoluteString)" type="application/atom+xml;profile=opds-catalog;kind=acquisition"/>
              </entry>
            </feed>
            """
        )
        DirectionOPDSMockURLProtocol.register(
            urlString: atomSeriesURL.absoluteString,
            contentType: "application/atom+xml",
            body: """
            <?xml version="1.0" encoding="UTF-8"?>
            <feed xmlns="http://www.w3.org/2005/Atom">
              <id>atom-series-42</id>
              <title>Atom Saga</title>
              <entry>
                <id>atom-pub-1</id>
                <title>Atom Saga Vol 1</title>
                <link rel="http://opds-spec.org/acquisition" href="https://\(host)/atom1.cbz" type="application/vnd.comicbook+zip"/>
              </entry>
            </feed>
            """
        )
        let atomIndex = try await adapter.buildLibraryIndex(rootURL: atomRootURL, sourceID: sourceID, authHeader: nil)
        let atomVol = try #require(atomIndex.volumes.first(where: { $0.id == "\(sourceID):vol:atom-pub-1" }))
        #expect(
            atomVol.seriesID == OPDSAdapter.seriesID(
                sourceID: sourceID,
                publication: OPDSPublication(id: "atom-pub-1", title: "Atom Saga Vol 1"),
                contextID: "atom-series-42",
                contextTitle: "Atom Saga"
            )
        )

        // Whitespace-only belongsTo.series.name normalizes as standalone consistently with seriesID().
        let wsRootURL = URL(string: "https://\(host)/opds/v2/whitespace")!
        DirectionOPDSMockURLProtocol.register(
            urlString: wsRootURL.absoluteString,
            body: """
            {
              "metadata": { "title": "Root" },
              "publications": [
                {
                  "metadata": {
                    "identifier": "pub-ws-norm",
                    "title": "Blank Series Book",
                    "belongsTo": { "series": { "name": "   ", "identifier": "  " } }
                  },
                  "links": [
                    { "rel": "http://opds-spec.org/acquisition", "href": "https://\(host)/ws.cbz", "type": "application/vnd.comicbook+zip" }
                  ]
                }
              ]
            }
            """
        )
        let wsIndex = try await adapter.buildLibraryIndex(rootURL: wsRootURL, sourceID: sourceID, authHeader: nil)
        let wsVol = try #require(wsIndex.volumes.first(where: { $0.id == "\(sourceID):vol:pub-ws-norm" }))
        let wsSeries = try #require(wsIndex.series.first(where: { $0.id == wsVol.seriesID }))
        #expect(wsVol.seriesID == "\(sourceID):standalone:pub-ws-norm")
        #expect(wsSeries.itemKind == .book)
        #expect(wsSeries.standaloneVolumeID == wsVol.id)
    }
}
