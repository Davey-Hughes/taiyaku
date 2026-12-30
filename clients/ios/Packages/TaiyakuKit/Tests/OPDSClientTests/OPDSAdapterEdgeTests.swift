import Foundation
import TestSupport
import Testing
@testable import CoreModels
@testable import OPDSClient

private extension StubServer {
    /// Each feed in the OPDS version that its text is written in.
    init(feeds: [String: String]) {
        self.init(feeds.mapValues { Answer(body: $0) })
    }
}

@Suite(.timeLimit(.minutes(1)))
struct OPDSAdapterEdgeTests {
    // MARK: - One request

    @Test func anAdapterWithoutASessionOfItsOwnKeepsToItsTimeLimit() async throws {
        let server = StubServer(feeds: ["/opds": #"{"metadata":{"title":"Catalog"},"publications":[]}"#])
        defer { server.stop() }
        let sessions = AuthenticatedSessionPool(protocolClasses: [StubServer.protocolClass])
        _ = try await OPDSAdapter(sessions: sessions, metadataTimeout: 7)
            .detectAndFetchFeed(url: server.url("/opds"), authHeader: nil)
        #expect(server.requests.map(\.timeoutInterval) == [7])
    }

    @Test(arguments: [
        ("{}", .v2), (" \t\r\n{}", .v2), ("\u{FEFF}{}", .v2), ("\u{FEFF}\n<feed/>", .v1), ("<feed/>", .v1),
        ("feed {}", nil), ("", nil), (" \n", nil),
    ] as [(String, OPDSVersion?)])
    func aFeedWithoutATypeIsToldByItsFirstCharacter(body: String, version: OPDSVersion?) {
        #expect(OPDSAdapter.detectVersion(contentType: nil, data: Data(body.utf8)) == version)
    }

    @Test func anAnswerThatIsNoFeedIsRefused() async throws {
        let server = StubServer(["/opds": .init(type: "text/plain", body: "Hello")])
        defer { server.stop() }
        await #expect(throws: OPDSError.unsupportedFormat) {
            try await OPDSAdapter(session: server.session).detectAndFetchFeed(url: server.url("/opds"), authHeader: nil)
        }
    }

    @Test func anAnswerWithoutAStatusIsAnError() async throws {
        let server = StubServer(["/a": .init(body: #"{"metadata":{"title":"A"}}"#, isHTTP: false)])
        defer { server.stop() }
        let adapter = OPDSAdapter(session: server.session)
        await #expect(throws: OPDSError.invalidResponse) {
            try await adapter.detectAndFetchFeed(url: server.url("/a"), authHeader: nil)
        }
        await #expect(throws: OPDSError.invalidResponse) {
            try await adapter.fetchPublicationManifest(url: server.url("/a"), authHeader: nil)
        }
        let pages = OPDSRemotePageProvider(pageLinks: [OPDSLink(href: server.url("/a"))], session: server.session)
        await #expect(throws: OPDSError.invalidResponse) { try await pages.pageData(at: 0) }
    }

    @Test func aManifestIsReadThroughTheSharedSessions() async throws {
        let server = StubServer(["/m": .init(
            type: "application/divina+json",
            body: #"{"metadata":{"title":"One"},"readingOrder":[{"href":"/p/1.jpg","type":"image/jpeg"}]}"#
        )])
        defer { server.stop() }
        let adapter = OPDSAdapter(sessions: AuthenticatedSessionPool(protocolClasses: [StubServer.protocolClass]))
        let book = try await adapter.fetchPublicationManifest(
            url: server.url("/m"), authHeader: SourceAuthorization(headerValue: "Basic dGVzdA==", sourceURL: server.url("/"))
        )
        #expect(book.title == "One")
        #expect(book.readingOrder.map(\.href) == [server.url("/p/1.jpg")])
    }

    // MARK: - Pages

    @Test func aPageThatIsNoPictureHasNoSize() async throws {
        let server = StubServer(["/p": .init(body: "Not a picture")])
        defer { server.stop() }
        let pages = OPDSRemotePageProvider(pageLinks: [OPDSLink(href: server.url("/p"))], session: server.session)
        #expect(try await pages.pageDimensions(at: 0) == nil)
        #expect(server.requestedPaths == ["/p"])
    }

    @Test(arguments: [-1, 1])
    func theSizeOfAPageOutsideTheBookIsRefused(index: Int) async throws {
        let server = StubServer([:])
        defer { server.stop() }
        let link = OPDSLink(href: server.url("/p"), width: 10, height: 20)
        let pages = OPDSRemotePageProvider(pageLinks: [link], session: server.session)
        let size = try await pages.pageDimensions(at: 0)
        #expect(size?.width == 10 && size?.height == 20)
        await #expect(throws: OPDSError.pageOutOfBounds(index: index, pageCount: 1)) {
            try await pages.pageDimensions(at: index)
        }
    }

    @Test func aStreamWithoutAUsableAddressIsAnError() {
        let pages = OPDSRemotePageProvider(pseStreamTemplate: "https://[x/{pageNumber}", pageCount: 3)
        #expect(throws: OPDSError.invalidURL("https://[x/2")) { try pages.pageURL(at: 2) }
    }

    // MARK: - A crawl

    private func book(_ id: String, _ metadata: String = "", type: String = "application/vnd.comicbook+zip", cover: String? = nil) -> String {
        """
        {"metadata": {"identifier": "\(id)", "title": "\(id)"\(metadata)},
         "links": [{"rel": "http://opds-spec.org/acquisition", "href": "/files/\(id)", "type": "\(type)"}],
         "images": [\(cover.map { #"{"href": "\#($0)", "type": "image/jpeg"}"# } ?? "")]}
        """
    }

    private func crawl(_ server: StubServer) async throws -> OPDSLibraryIndex {
        try await OPDSAdapter(session: server.session, patience: .withoutPauses)
            .buildLibraryIndex(rootURL: server.url("/opds"), sourceID: "s", authHeader: nil)
    }

    @Test(arguments: [
        ("Reading now", "/opds/libraries/keep-reading/all"),
        ("For you", "/opds/libraries/1/recommended"),
        ("On Deck", "/opds/libraries/2"),
        ("Recently Added Series", "/opds/new/7"),
    ])
    func anEntryBesideTheLibrariesThatIsNoneMakesNoLibrary(title: String, path: String) async throws {
        let server = StubServer(feeds: [
            "/opds": """
            {"groups": [{"metadata": {"title": "Libraries"}, "navigation": [
              {"title": "Manga", "href": "/opds/libraries/1", "type": "application/opds+json"},
              {"title": "\(title)", "href": "\(path)", "type": "application/opds+json"},
              {"title": "Comics", "href": "/opds/libraries/3", "type": "application/opds+json"}
            ]}]}
            """,
            "/opds/libraries/1": #"{"publications": []}"#,
            "/opds/libraries/3": #"{"publications": []}"#,
        ])
        defer { server.stop() }
        #expect(try await crawl(server).libraries.map(\.name) == ["Manga", "Comics"])
    }

    @Test func theOtherGroupsBesideTheLibrariesAreReadToo() async throws {
        let server = StubServer(feeds: [
            "/opds": """
            {"groups": [
              {"metadata": {"title": "Libraries"}, "navigation": [
                {"title": "Manga", "href": "/opds/libraries/1", "type": "application/opds+json"}]},
              {"metadata": {"title": "Extras"}, "navigation": [
                {"title": "Art books", "href": "/opds/art", "type": "application/opds+json"}]},
              {"metadata": {"title": "Picks", "numberOfItems": 2},
               "links": [{"rel": "self", "href": "/opds/picks", "type": "application/opds+json"}],
               "publications": [\(book("pick-1"))]}
            ]}
            """,
            "/opds/libraries/1": "{\"publications\": [\(book("manga"))]}",
            "/opds/art": "{\"publications\": [\(book("art"))]}",
            "/opds/picks": "{\"publications\": [\(book("pick-1")), \(book("pick-2"))]}",
        ])
        defer { server.stop() }
        let index = try await crawl(server)
        #expect(Set(index.volumes.map(\.title)) == ["manga", "art", "pick-1", "pick-2"])
        #expect(index.libraries.map(\.name) == ["Manga"])
    }

    /// The books are those of its series again, without the series.
    @Test func theBooksOfALibraryAreReadFromItsSeriesAlone() async throws {
        let server = StubServer(feeds: [
            "/opds": """
            {"groups": [{"metadata": {"title": "Libraries"}, "navigation": [
              {"title": "Manga", "href": "/opds/libraries/1", "type": "application/opds+json"}]}]}
            """,
            "/opds/libraries/1": """
            {"groups": [
              {"metadata": {"title": "Livres", "numberOfItems": 9},
               "links": [{"rel": "self", "href": "/opds/libraries/1/books", "type": "application/opds+json"}]},
              {"metadata": {"title": "Series", "numberOfItems": 9},
               "links": [{"rel": "self", "href": "/opds/libraries/1/series", "type": "application/opds+json"}]}
            ]}
            """,
            "/opds/libraries/1/books": "{\"publications\": [\(book("one"))]}",
            "/opds/libraries/1/series": """
            {"navigation": [{"title": "Dogs", "href": "/opds/series/dogs", "type": "application/opds+json"}]}
            """,
            "/opds/series/dogs": "{\"publications\": [\(book("one"))]}",
        ])
        defer { server.stop() }
        let index = try await crawl(server)
        #expect(index.series.map(\.title) == ["Dogs"])
        #expect(!server.requestedPaths.contains("/opds/libraries/1/books"))
    }

    @Test func aSeriesHasTheCoverOfItsLowestBookAndTheDateOfItsNewest() async throws {
        func volume(_ number: Int, day: Int, cover: String?) -> String {
            book(
                "v\(number)",
                #", "modified": "2026-12-0\#(day)T00:00:00Z", "belongsTo": {"series": {"name": "Dogs", "position": \#(number)}}"#,
                cover: cover
            )
        }
        let books = [
            volume(1, day: 1, cover: nil), volume(4, day: 2, cover: "/4.jpg"),
            volume(2, day: 5, cover: "/2.jpg"), volume(3, day: 3, cover: "/3.jpg"),
        ]
        let server = StubServer(feeds: ["/opds": #"{"publications": [\#(books.joined(separator: ","))]}"#])
        defer { server.stop() }
        let series = try #require(try await crawl(server).series.first)
        #expect(series.volumeCount == 4)
        #expect(series.coverURL == server.url("/2.jpg"))
        #expect(series.updatedAt == ISO8601DateFormatter().date(from: "2026-12-05T00:00:00Z"))
    }

    @Test func theCoverThatAListGivesASeriesGoesBeforeThoseOfItsBooks() async throws {
        func entry(_ id: String) -> String {
            """
            <entry><id>\(id)</id><title>\(id)</title>
              <link rel="http://opds-spec.org/acquisition" type="application/zip" href="/files/\(id)"/>
              <link rel="http://opds-spec.org/image" type="image/jpeg" href="/\(id).jpg"/>
              <link rel="collection" title="Dogs" href="/opds/dogs"/></entry>
            """
        }
        let server = StubServer(feeds: [
            "/opds": """
            <feed xmlns="http://www.w3.org/2005/Atom"><title>Catalog</title>\(entry("one"))
            <entry><id>dogs</id><title>Dogs</title>
              <link rel="subsection" type="application/atom+xml" href="/opds/dogs"/>
              <link rel="http://opds-spec.org/image" type="image/jpeg" href="/dogs.jpg"/></entry></feed>
            """,
            "/opds/dogs": #"<feed xmlns="http://www.w3.org/2005/Atom"><title>Dogs</title>\#(entry("two"))</feed>"#,
        ])
        defer { server.stop() }
        let index = try await crawl(server)
        #expect(index.volumes.map(\.title) == ["one", "two"])
        #expect(index.series.map(\.coverURL) == [server.url("/dogs.jpg")])
    }

    @Test(arguments: [
        ("application/vnd.comicbook-rar", "CBR"), ("application/x-cbr", "CBR"), ("application/pdf", "PDF"),
        ("application/vnd.comicbook+zip", "CBZ"), ("application/epub+zip", "EPUB"),
    ])
    func anEditionIsNamedAfterTheKindOfItsFile(type: String, label: String) async throws {
        let server = StubServer(feeds: ["/opds": #"{"publications": [\#(book("one", type: type))]}"#])
        defer { server.stop() }
        #expect(try await crawl(server).editions.map(\.label) == [label])
    }
}
