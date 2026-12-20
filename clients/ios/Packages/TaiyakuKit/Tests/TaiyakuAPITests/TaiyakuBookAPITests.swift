import Foundation
import Testing
@testable import CoreModels
@testable import TaiyakuAPI

private final class BookAPIMockURLProtocol: URLProtocol, @unchecked Sendable {
    enum Action: Sendable {
        case respond(HTTPURLResponse, Data)
        case redirect(HTTPURLResponse, URLRequest)
    }

    typealias Handler = @Sendable (URLRequest) throws -> Action

    private static let lock = NSLock()
    private static nonisolated(unsafe) var handlers: [String: Handler] = [:]

    static func register(host: String, handler: @escaping Handler) {
        lock.withLock { handlers[host] = handler }
    }

    static func unregister(host: String) {
        lock.withLock { _ = handlers.removeValue(forKey: host) }
    }

    private static func handler(for host: String) -> Handler? {
        lock.withLock { handlers[host] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let host = request.url?.host,
              let handler = Self.handler(for: host)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        do {
            switch try handler(request) {
            case .respond(let response, let data):
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            case .redirect(let response, let redirectRequest):
                client?.urlProtocol(self, wasRedirectedTo: redirectRequest, redirectResponse: response)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class LockedRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URLRequest] = []

    func append(_ request: URLRequest) {
        lock.withLock { items.append(request) }
    }

    func snapshot() -> [URLRequest] {
        lock.withLock { items }
    }
}

private func makeBookMockSession(
    handlers: [String: BookAPIMockURLProtocol.Handler]
) -> (session: URLSession, cleanup: @Sendable () -> Void) {
    let hosts = Array(handlers.keys)
    for (host, handler) in handlers {
        BookAPIMockURLProtocol.register(host: host, handler: handler)
    }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [BookAPIMockURLProtocol.self]
    let session = URLSession(configuration: config)
    return (session, {
        for host in hosts {
            BookAPIMockURLProtocol.unregister(host: host)
        }
    })
}

private func uniqueHost(_ prefix: String) -> String {
    "\(prefix)-\(UUID().uuidString.lowercased()).example"
}

private func httpResponse(
    url: URL,
    status: Int,
    headers: [String: String] = [:]
) throws -> HTTPURLResponse {
    try #require(
        HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )
    )
}

@Suite("TaiyakuBookAPITests")
struct TaiyakuBookAPITests {
    @Test func testDecodeBookDocumentMatchesServerWireSchema() throws {
        let fullJSON = #"""
        {
          "title": "Kokoro",
          "hub": "ja",
          "editions": {
            "ja": {
              "label": "Japanese",
              "language": "ja",
              "page_progression_direction": "rtl",
              "blocks": [
                {
                  "text": "私わたくしは其人そのひとを常に先生と呼んでいた。",
                  "heading": false,
                  "line": 12,
                  "sentences": [[0, 10], [10, 24]],
                  "marks": [
                    { "start": 0, "end": 1, "kind": "italic" },
                    { "start": 1, "end": 2, "kind": "bold" },
                    { "start": 2, "end": 3, "kind": "sup" },
                    { "start": 3, "end": 4, "kind": "sub" },
                    { "start": 4, "end": 5, "kind": "ruby", "reading": "わたくし" },
                    { "start": 5, "end": 7, "kind": "link", "note": true, "block": 9 },
                    { "start": 7, "end": 9, "kind": "link", "note": false, "url": "https://example.org/ref" },
                    { "start": 9, "end": 9, "kind": "image", "image": 2, "alt": "Inline crest", "link": { "note": false, "block": 3 } },
                    { "start": 10, "end": 10, "kind": "image", "image": 3, "alt": "Unlinked ornament" }
                  ]
                }
              ],
              "document_starts": [0],
              "figures": [
                {
                  "before": 0,
                  "image": 0,
                  "alt": "Cover",
                  "document": 0,
                  "page": true,
                  "width": 1200,
                  "height": 1800,
                  "link": { "note": false, "url": "https://example.org/cover" }
                },
                {
                  "before": 1,
                  "image": 1,
                  "alt": "Tailpiece",
                  "document": 0
                }
              ],
              "image_version": "deadbeef-b6",
              "progress_revision": "epub-v1:deadbeef:1",
              "characters": true
            },
            "en": {
              "label": "English",
              "language": null,
              "page_progression_direction": null,
              "blocks": [
                {
                  "text": "Chapter I",
                  "heading": true,
                  "line": null,
                  "sentences": [[0, 9]]
                }
              ],
              "document_starts": [0]
            }
          },
          "alignments": [
            {
              "to": "en",
              "links": [[0, 1, 0, 1]],
              "sentences": [[0, 1, 0, 1]],
              "pins": [[0, 0]]
            },
            {
              "to": "fr",
              "links": [[0, 1, 0, 1]],
              "sentences": []
            }
          ]
        }
        """#

        let doc = try JSONDecoder().decode(TaiyakuBookDocument.self, from: Data(fullJSON.utf8))
        #expect(doc.title == "Kokoro")
        #expect(doc.hub == "ja")
        #expect(doc.editions.count == 2)

        let ja = try #require(doc.editions["ja"])
        #expect(ja.label == "Japanese")
        #expect(ja.language == "ja")
        #expect(ja.pageProgressionDirection == "rtl")
        #expect(ja.documentStarts == [0])
        #expect(ja.imageVersion == "deadbeef-b6")
        #expect(ja.progressRevision == "epub-v1:deadbeef:1")
        #expect(ja.hasCharacters == true)
        #expect(ja.figures.count == 2)
        #expect(ja.figures[0] == TaiyakuBookFigure(
            before: 0,
            image: 0,
            alt: "Cover",
            document: 0,
            link: TaiyakuBookLinkTarget(note: false, block: nil, url: "https://example.org/cover"),
            isFullPage: true,
            width: 1200,
            height: 1800
        ))
        #expect(ja.figures[1].isFullPage == false)
        #expect(ja.figures[1].width == nil)
        #expect(ja.figures[1].height == nil)
        #expect(ja.figures[1].link == nil)

        let jaBlock = try #require(ja.blocks.first)
        #expect(jaBlock.heading == false)
        #expect(jaBlock.line == 12)
        #expect(jaBlock.sentences == [[0, 10], [10, 24]])
        #expect(jaBlock.marks == [
            .italic(start: 0, end: 1),
            .bold(start: 1, end: 2),
            .sup(start: 2, end: 3),
            .sub(start: 3, end: 4),
            .ruby(start: 4, end: 5, reading: "わたくし"),
            .link(start: 5, end: 7, target: TaiyakuBookLinkTarget(note: true, block: 9, url: nil)),
            .link(start: 7, end: 9, target: TaiyakuBookLinkTarget(note: false, block: nil, url: "https://example.org/ref")),
            .image(start: 9, end: 9, image: 2, alt: "Inline crest", link: TaiyakuBookLinkTarget(note: false, block: 3, url: nil)),
            .image(start: 10, end: 10, image: 3, alt: "Unlinked ornament", link: nil),
        ])
        #expect(jaBlock.marks.map(\.start) == [0, 1, 2, 3, 4, 5, 7, 9, 10])
        #expect(jaBlock.marks.map(\.end) == [1, 2, 3, 4, 5, 7, 9, 9, 10])

        let en = try #require(doc.editions["en"])
        #expect(en.language == nil)
        #expect(en.pageProgressionDirection == nil)
        #expect(en.figures.isEmpty)
        #expect(en.imageVersion == nil)
        #expect(en.progressRevision == nil)
        #expect(en.hasCharacters == false)
        #expect(en.blocks[0].marks.isEmpty)
        #expect(en.blocks[0].heading == true)
        #expect(en.blocks[0].line == nil)

        #expect(doc.alignments == [
            TaiyakuBookAlignment(to: "en", links: [[0, 1, 0, 1]], sentences: [[0, 1, 0, 1]], pins: [[0, 0]]),
            TaiyakuBookAlignment(to: "fr", links: [[0, 1, 0, 1]], sentences: [], pins: []),
        ])

        let roundTripped = try JSONDecoder().decode(TaiyakuBookDocument.self, from: JSONEncoder().encode(doc))
        #expect(roundTripped == doc)

        let emptyJSON = #"{"title":"Empty","hub":null,"editions":{},"alignments":[]}"#
        let emptyDoc = try JSONDecoder().decode(TaiyakuBookDocument.self, from: Data(emptyJSON.utf8))
        #expect(emptyDoc.title == "Empty")
        #expect(emptyDoc.hub == nil)
        #expect(emptyDoc.editions.isEmpty)
        #expect(emptyDoc.alignments.isEmpty)

        let badMarkJSON = #"{"start":0,"end":1,"kind":"blink"}"#
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(TaiyakuBookMark.self, from: Data(badMarkJSON.utf8))
        }
    }

    @Test func testFetchBookSendsIfNoneMatchAndHandles304() async throws {
        let host = uniqueHost("book-etag")
        let baseURL = try #require(URL(string: "https://\(host)"))
        let captured = LockedRequests()
        let sampleJSON = Data(#"{"title":"T","hub":null,"editions":{},"alignments":[]}"#.utf8)

        let (session, cleanup) = makeBookMockSession(handlers: [
            host: { request in
                captured.append(request)
                let url = try #require(request.url)
                if request.value(forHTTPHeaderField: "If-None-Match") == #""abc""# {
                    return .respond(try httpResponse(url: url, status: 304, headers: ["ETag": #""abc""#]), Data())
                }
                if request.value(forHTTPHeaderField: "If-None-Match") == #""omit-etag""# {
                    return .respond(try httpResponse(url: url, status: 304), Data())
                }
                return .respond(
                    try httpResponse(
                        url: url,
                        status: 200,
                        headers: ["Content-Type": "application/json", "ETag": #""def""#]
                    ),
                    sampleJSON
                )
            }
        ])
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: baseURL, credentials: .apiKey("tyk_secret"), session: session)

        let notModified = try await client.fetchBook(work: "my work", etag: #""abc""#)
        #expect(notModified == .notModified(etag: #""abc""#))

        let notModifiedFallback = try await client.fetchBook(work: "my work", etag: #""omit-etag""#)
        #expect(notModifiedFallback == .notModified(etag: #""omit-etag""#))

        let fresh = try await client.fetchBook(work: "my work", etag: nil)
        guard case .document(let document, let rawJSON, let etag) = fresh else {
            Issue.record("Expected .document, got \(fresh)")
            return
        }
        #expect(document.title == "T")
        #expect(rawJSON == sampleJSON)
        #expect(etag == #""def""#)

        let requests = captured.snapshot()
        #expect(requests.count == 3)
        #expect(requests[0].httpMethod == "GET")
        #expect(requests[0].url?.path == "/api/works/my work/book")
        #expect(requests[0].url?.absoluteString == "https://\(host)/api/works/my%20work/book")
        #expect(requests[0].value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(requests[0].value(forHTTPHeaderField: "If-None-Match") == #""abc""#)
        #expect(requests[2].value(forHTTPHeaderField: "If-None-Match") == nil)
    }

    @Test func testFetchBookReturnsUnavailableOn403And404() async throws {
        let host = uniqueHost("book-unavailable")
        let baseURL = try #require(URL(string: "https://\(host)"))
        let (session, cleanup) = makeBookMockSession(handlers: [
            host: { request in
                let url = try #require(request.url)
                if url.path.contains("/forbidden") {
                    return .respond(try httpResponse(url: url, status: 403), Data("nope".utf8))
                }
                return .respond(try httpResponse(url: url, status: 404), Data("missing".utf8))
            }
        ])
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: baseURL, credentials: .apiKey("tyk_secret"), session: session)
        let forbidden = try await client.fetchBook(work: "forbidden", etag: nil)
        #expect(forbidden == .unavailable(.streamingNotAllowed))

        let missing = try await client.fetchBook(work: "missing", etag: nil)
        #expect(missing == .unavailable(.endpointUnsupported))
    }

    @Test func testFetchBookRejects401AndForeignRedirect() async throws {
        let host = uniqueHost("book-auth")
        let foreignHost = uniqueHost("book-foreign")
        let baseURL = try #require(URL(string: "https://\(host)"))
        let foreignURL = try #require(URL(string: "https://\(foreignHost)/login"))
        let foreignRequests = LockedRequests()

        let (session, cleanup) = makeBookMockSession(handlers: [
            host: { request in
                let url = try #require(request.url)
                if url.path.contains("/unauth") {
                    return .respond(try httpResponse(url: url, status: 401), Data())
                }
                if url.path.contains("/redirect") {
                    let response = try httpResponse(url: url, status: 302, headers: ["Location": foreignURL.absoluteString])
                    var redirectRequest = URLRequest(url: foreignURL)
                    redirectRequest.httpMethod = "GET"
                    // Forward Authorization here so the test verifies CredentialRedirectPolicy strips it.
                    redirectRequest.setValue(
                        request.value(forHTTPHeaderField: "Authorization"),
                        forHTTPHeaderField: "Authorization"
                    )
                    return .redirect(response, redirectRequest)
                }
                if url.path.contains("/spoofed-url") {
                    return .respond(try httpResponse(url: foreignURL, status: 404), Data())
                }
                if url.path.contains("/empty-204") {
                    return .respond(try httpResponse(url: url, status: 204), Data())
                }
                return .respond(try httpResponse(url: url, status: 500), Data("boom".utf8))
            },
            foreignHost: { request in
                foreignRequests.append(request)
                return .respond(try httpResponse(url: foreignURL, status: 404), Data("not found".utf8))
            }
        ])
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: baseURL, credentials: .apiKey("tyk_secret"), session: session)

        await #expect(throws: TaiyakuAPIError.unauthorized) {
            _ = try await client.fetchBook(work: "unauth", etag: nil)
        }

        do {
            let result = try await client.fetchBook(work: "redirect", etag: nil)
            Issue.record("Expected foreign redirect error, got \(result)")
        } catch let refusal as ForeignServerRefusal {
            #expect(refusal.statusCode == 404)
        } catch {
            Issue.record("Expected ForeignServerRefusal, got \(error)")
        }
        let seenForeign = foreignRequests.snapshot()
        #expect(seenForeign.count == 1)
        #expect(seenForeign[0].value(forHTTPHeaderField: "Authorization") == nil)

        await #expect(throws: TaiyakuAPIError.invalidResponse) {
            _ = try await client.fetchBook(work: "spoofed-url", etag: nil)
        }

        await #expect(throws: TaiyakuAPIError.invalidResponse) {
            _ = try await client.fetchBook(work: "empty-204", etag: nil)
        }

        do {
            _ = try await client.fetchBook(work: "server-error", etag: nil)
            Issue.record("Expected HTTP 500 error")
        } catch let TaiyakuAPIError.httpStatus(code, body) {
            #expect(code == 500)
            #expect(body == "boom")
        }
    }

    @Test func testBookImageURLAndFetchWithVersionAndETag() async throws {
        let host = uniqueHost("book-img")
        let foreignHost = uniqueHost("book-img-foreign")
        let baseURL = try #require(URL(string: "https://\(host)/taiyaku/"))
        let captured = LockedRequests()
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47])

        let (session, cleanup) = makeBookMockSession(handlers: [
            host: { request in
                captured.append(request)
                let url = try #require(request.url)
                if request.value(forHTTPHeaderField: "If-None-Match") == #""v1-p2""# {
                    return .respond(try httpResponse(url: url, status: 304, headers: ["ETag": #""v1-p2""#]), Data())
                }
                if url.path.contains("/unauth") {
                    return .respond(try httpResponse(url: url, status: 401), Data())
                }
                if url.path.contains("/spoof") {
                    let foreignURL = try #require(URL(string: "https://\(foreignHost)/img"))
                    return .respond(try httpResponse(url: foreignURL, status: 200), pngBytes)
                }
                return .respond(
                    try httpResponse(
                        url: url,
                        status: 200,
                        headers: [
                            "Content-Type": "image/webp; charset=binary",
                            "ETag": #""v1-p2""#,
                        ]
                    ),
                    pngBytes
                )
            }
        ])
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: baseURL, credentials: .apiKey("tyk_secret"), session: session)

        let versionedURL = try client.bookImageURL(
            work: "a/b c",
            edition: "日本語?+1",
            index: 2,
            imageVersion: "deadbeef-b6"
        )
        #expect(
            versionedURL.absoluteString
                == "https://\(host)/taiyaku/api/works/a%2Fb%20c/%E6%97%A5%E6%9C%AC%E8%AA%9E%3F%2B1/book/images/2?v=deadbeef-b6"
        )

        let unversionedURL = try client.bookImageURL(
            work: "kokoro",
            edition: "ja",
            index: 0,
            imageVersion: nil
        )
        #expect(unversionedURL.absoluteString == "https://\(host)/taiyaku/api/works/kokoro/ja/book/images/0")

        #expect(throws: TaiyakuAPIError.self) {
            _ = try client.bookImageURL(work: "kokoro", edition: "ja", index: -1, imageVersion: nil)
        }

        let fresh = try await client.fetchBookImageData(
            work: "kokoro",
            edition: "ja",
            index: 2,
            imageVersion: "deadbeef-b6",
            etag: nil
        )
        #expect(fresh == .image(data: pngBytes, mimeType: "image/webp", etag: #""v1-p2""#))

        let unchanged = try await client.fetchBookImageData(
            work: "kokoro",
            edition: "ja",
            index: 2,
            imageVersion: "deadbeef-b6",
            etag: #""v1-p2""#
        )
        #expect(unchanged == .notModified(etag: #""v1-p2""#))

        await #expect(throws: TaiyakuAPIError.unauthorized) {
            _ = try await client.fetchBookImageData(
                work: "unauth",
                edition: "ja",
                index: 0,
                imageVersion: nil,
                etag: nil
            )
        }

        await #expect(throws: TaiyakuAPIError.invalidResponse) {
            _ = try await client.fetchBookImageData(
                work: "spoof",
                edition: "ja",
                index: 0,
                imageVersion: nil,
                etag: nil
            )
        }

        let requests = captured.snapshot()
        #expect(requests[0].url?.absoluteString == "https://\(host)/taiyaku/api/works/kokoro/ja/book/images/2?v=deadbeef-b6")
        #expect(requests[0].value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(requests[1].value(forHTTPHeaderField: "If-None-Match") == #""v1-p2""#)
    }

    @Test func testReadingProgressFromServerBookPositionPreservesExactBlockIndex() {
        let detail = TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Kokoro", reading: .rtl),
            editions: [
                "ja": TaiyakuSidecarEdition(
                    label: "Japanese",
                    members: [TaiyakuMember(path: "kokoro.epub", sha256: "abc", pages: 100)],
                    spreads: [],
                    credits: [],
                    book: true
                ),
                "comic": TaiyakuSidecarEdition(
                    label: "Comic",
                    members: [TaiyakuMember(path: "vol1.cbz", sha256: "def", pages: 100)],
                    spreads: [],
                    credits: [],
                    book: false
                ),
            ],
            hub: "ja"
        )

        let bookPos = TaiyakuPositionDTO(edition: "ja", slot: 42, updated: "2026-12-19 10:00:00")
        let bookProgress = TaiyakuClient.readingProgress(from: bookPos, detail: detail, volumeID: "src:work:kokoro")
        #expect(bookProgress.bookLocator?.blockIndex == 42)
        #expect(bookProgress.bookLocator?.bookProgress == 42.0 / 99.0)
        #expect(bookProgress.pageIndex == 42)
        #expect(bookProgress.totalPages == 100)

        let clampedNeg = TaiyakuClient.readingProgress(
            from: TaiyakuPositionDTO(edition: "ja", slot: -4, updated: "2026-12-19 10:00:00"),
            detail: detail,
            volumeID: "src:work:kokoro"
        )
        #expect(clampedNeg.bookLocator?.blockIndex == 0)

        let clampedOver = TaiyakuClient.readingProgress(
            from: TaiyakuPositionDTO(edition: "ja", slot: 250, updated: "2026-12-19 10:00:00"),
            detail: detail,
            volumeID: "src:work:kokoro"
        )
        #expect(clampedOver.bookLocator?.blockIndex == 99)

        let comicPos = TaiyakuPositionDTO(edition: "comic", slot: 42, updated: "2026-12-19 10:00:00")
        let comicProgress = TaiyakuClient.readingProgress(from: comicPos, detail: detail, volumeID: "src:work:kokoro")
        #expect(comicProgress.bookLocator == nil)
    }
}
