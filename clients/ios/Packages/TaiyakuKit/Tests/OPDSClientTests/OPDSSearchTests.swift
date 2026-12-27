import CoreModels
import Foundation
import os
import Testing
@testable import OPDSClient

struct OPDSSearchTests {
    private static let atom = "application/atom+xml;profile=opds-catalog"
    private static let openSearch = "application/opensearchdescription+xml"
    private static let opds2 = "application/opds+json"

    @Test func supportFromTheFirstFeed() async throws {
        func jsonRoot(_ link: String) -> SearchStub.Answer {
            SearchStub.Answer(type: Self.opds2, body: """
            { "metadata": { "title": "Catalog" }, "links": [ \(link) ] }
            """)
        }
        let server = SearchStub([
            "/templated": jsonRoot(#"{ "rel": "search", "href": "/opds/v2/search{?query}", "templated": true }"#),
            "/description": SearchStub.Answer(type: Self.atom, body: """
            <feed xmlns="http://www.w3.org/2005/Atom">
              <title>Catalog</title>
              <link rel="search" type="\(Self.openSearch)" href="/opds/v1.2/search"/>
            </feed>
            """),
            "/neither": jsonRoot(#"{ "rel": "self", "href": "/opds/v2/catalog" }"#),
            "/another": jsonRoot(#"{ "rel": "search", "href": "/opds/v2/search{?title}", "templated": true }"#),
            "/browser-first": jsonRoot("""
            { "rel": "search", "href": "/search{?query}", "templated": true, "type": "text/html" },
            { "rel": "search", "href": "/opds/v1.2/search", "type": "\(Self.openSearch)" }
            """),
        ])
        defer { server.stop() }

        func support(_ path: String) async throws -> OPDSSearchSupport {
            try await server.adapter.searchSupport(rootURL: server.url(path), authHeader: nil)
        }
        #expect(try await support("/templated") == .template("\(server.url("/opds/v2/search")){?query}"))
        #expect(try await support("/description") == .description(server.url("/opds/v1.2/search")))
        #expect(try await support("/neither") == OPDSSearchSupport.none)
        #expect(try await support("/another") == OPDSSearchSupport.none)
        #expect(try await support("/browser-first") == .description(server.url("/opds/v1.2/search")))
    }

    @Test func descriptionGivesItsAtomAddress() async throws {
        func description(_ urls: String) -> SearchStub.Answer {
            SearchStub.Answer(type: Self.openSearch, body: """
            <?xml version="1.0" encoding="UTF-8"?>
            <OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
              <ShortName>Search</ShortName>
              \(urls)
            </OpenSearchDescription>
            """)
        }
        let html = #"<Url type="text/html" template="/search?q={searchTerms}"/>"#
        let feed = #"<Url type="application/atom+xml;profile=opds-catalog;kind=acquisition" template="series?search={searchTerms}"/>"#
        let server = SearchStub([
            "/opds/v1.2/search": description(html + feed),
            "/no-feed": description(html),
        ])
        defer { server.stop() }

        let adapter = server.adapter
        let found = try await adapter.resolved(.description(server.url("/opds/v1.2/search")), authHeader: nil)
        #expect(found == .template("\(server.url("/opds/v1.2/series"))?search={searchTerms}"))
        let none = try await adapter.resolved(.description(server.url("/no-feed")), authHeader: nil)
        #expect(none == OPDSSearchSupport.none)
    }

    /// A sign-in page or a failing server says nothing about whether the server has a search.
    @Test func unreadDescriptionThrows() async throws {
        let server = SearchStub([
            "/sign-in": SearchStub.Answer(type: "text/html; charset=utf-8", body: "<!DOCTYPE html><p>Sign in<br>"),
            "/sign-in?query=x": SearchStub.Answer(type: "text/html; charset=utf-8", body: "<!DOCTYPE html><p>Sign in<br>"),
            "/failing": SearchStub.Answer(status: 500, type: "text/plain", body: "down"),
            "/page": SearchStub.Answer(type: "application/xml", body: "<html><body>Sign in</body></html>"),
            "/document": SearchStub.Answer(type: "application/opds-authentication+json", body: #"{ "title": "Sign in" }"#),
        ])
        defer { server.stop() }

        let adapter = server.adapter
        await #expect(throws: OPDSError.unauthorized) {
            try await adapter.resolved(.description(server.url("/sign-in")), authHeader: nil)
        }
        await #expect(throws: OPDSError.httpStatus(500, "down")) {
            try await adapter.resolved(.description(server.url("/failing")), authHeader: nil)
        }
        await #expect(throws: OPDSError.invalidFeed("Not an OpenSearch description")) {
            try await adapter.resolved(.description(server.url("/page")), authHeader: nil)
        }
        await #expect(throws: OPDSError.unauthorized) {
            try await adapter.resolved(.description(server.url("/document")), authHeader: nil)
        }
        await #expect(throws: OPDSError.self) {
            try await adapter.search("x", template: "\(server.url("/sign-in")){?query}", authHeader: nil)
        }
    }

    @Test(arguments: [
        ("https://a.example/search{?query}", "a&b +#", "https://a.example/search?query=a%26b%20%2B%23"),
        ("https://a.example/search{?query,title,author}", "x", "https://a.example/search?query=x"),
        (
            "https://a.example/series?search={searchTerms}&page={startPage?}", "かな",
            "https://a.example/series?search=%E3%81%8B%E3%81%AA&page="
        ),
    ])
    func queryIsEncoded(template: String, query: String, expected: String) {
        #expect(OPDSAdapter.searchURL(template: template, query: query)?.absoluteString == expected)
    }

    @Test func hitsOfBothVersions() async throws {
        func group(_ title: String, _ content: String) -> String {
            #"{ "metadata": { "title": "\#(title)" }, \#(content) }"#
        }
        func navigation(_ title: String, _ href: String) -> String {
            #""navigation": [ { "title": "\#(title)", "href": "\#(href)", "type": "application/opds+json" } ]"#
        }
        let book = """
        "publications": [ {
          "metadata": { "identifier": "urn:book:b1", "title": "Lantern Harbor 1" },
          "links": [ { "rel": "http://opds-spec.org/acquisition", "href": "/api/v1/books/b1/file",
                       "type": "application/vnd.comicbook+zip" } ]
        } ]
        """
        let komga = """
        { "metadata": { "title": "Search results" }, "groups": [
          \(group("Series", navigation("Lantern Harbor", "/opds/v2/series/S1"))),
          \(group("Books", book)),
          \(group("Collections", navigation("Lantern Shelf", "/opds/v2/collections/C1"))),
          \(group("Read Lists", navigation("Lantern Order", "/opds/v2/readlists/R1")))
        ] }
        """
        func entry(_ title: String, _ link: String) -> String {
            "<entry><title>\(title)</title><id>urn:\(title)</id>\(link)</entry>"
        }
        func subsection(_ href: String) -> String {
            #"<link rel="subsection" type="application/atom+xml;profile=opds-catalog" href="\#(href)"/>"#
        }
        let acquisition = #"<link rel="http://opds-spec.org/acquisition" "#
            + #"type="application/vnd.comicbook+zip" href="/opds/v1.2/books/b1/file"/>"#
        let stump = """
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Search results</title>
          \(entry("Lantern Library", subsection("/opds/v1.2/libraries/L1")))
          \(entry("Lantern Harbor", subsection("/opds/v1.2/series/S1")))
          \(entry("Lantern Harbor 1", acquisition))
        </feed>
        """
        let server = SearchStub([
            "/opds/v2/search?query=lantern": SearchStub.Answer(type: Self.opds2, body: komga),
            "/opds/v1.2/search/feed?search=lantern": SearchStub.Answer(type: Self.atom, body: stump),
        ])
        defer { server.stop() }

        for template in [
            "\(server.url("/opds/v2/search")){?query}",
            "\(server.url("/opds/v1.2/search/feed"))?search={searchTerms}",
        ] {
            let hits = try await server.adapter.search("lantern", template: template, authHeader: nil)
            #expect(hits.map(Self.label) == ["series Lantern Harbor", "book Lantern Harbor 1"])
        }
    }

    @Test func answerIsCutAtFifty() async throws {
        let entries = (1...60).map { number in
            """
            <entry><title>Lantern \(number)</title><id>urn:s\(number)</id>\
            <link rel="subsection" type="\(Self.atom)" href="/opds/v1.2/series/S\(number)"/></entry>
            """
        }
        let server = SearchStub([
            "/series?search=lantern": SearchStub.Answer(type: Self.atom, body: """
            <feed xmlns="http://www.w3.org/2005/Atom"><title>Series</title>\(entries.joined())</feed>
            """),
        ])
        defer { server.stop() }

        let hits = try await server.adapter.search(
            "lantern", template: "\(server.url("/series"))?search={searchTerms}", authHeader: nil
        )
        #expect(hits.map(Self.label) == (1...50).map { "series Lantern \($0)" })
    }

    private static func label(_ hit: OPDSSearchHit) -> String {
        switch hit {
        case .series(let link): "series \(link.title ?? "")"
        case .book(let publication): "book \(publication.title)"
        }
    }
}

/// A server of its own host, which answers by path and query and with 404 otherwise.
private struct SearchStub {
    struct Answer: Sendable {
        var status = 200
        let type: String
        let body: String
    }

    private let host = "opds-search-\(UUID().uuidString.lowercased()).local"
    private let session: URLSession

    init(_ answers: [String: Answer]) {
        SearchStubProtocol.answers.withLock { [host] in $0[host] = answers }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SearchStubProtocol.self]
        session = URLSession(configuration: configuration)
    }

    var adapter: OPDSAdapter { OPDSAdapter(session: session) }

    func url(_ path: String) -> URL {
        URL(string: "https://\(host)\(path)")!
    }

    func stop() {
        session.invalidateAndCancel()
        SearchStubProtocol.answers.withLock { [host] in $0[host] = nil }
    }
}

private final class SearchStubProtocol: URLProtocol {
    static let answers = OSAllocatedUnfairLock<[String: [String: SearchStub.Answer]]>(initialState: [:])

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let target = url.query(percentEncoded: true).map { "\(url.path)?\($0)" } ?? url.path
        let answer = Self.answers.withLock { $0[host]?[target] }
            ?? SearchStub.Answer(status: 404, type: "text/plain", body: "")
        let response = HTTPURLResponse(
            url: url, statusCode: answer.status, httpVersion: nil, headerFields: ["Content-Type": answer.type]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
