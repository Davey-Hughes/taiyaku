import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Testing
import TestSupport
import UniformTypeIdentifiers
@testable import ArchiveReader
@testable import CoreModels
@testable import OPDSClient

struct OPDSClientTests {
    // MARK: - 1. OPDS 2.0 Komga Normalization

    @Test func testOPDS2KomgaFeedNormalizesToSeriesAndVolumes() async throws {
        let komgaRootJSON = """
        {
          "metadata": {
            "title": "Komga OPDS 2.0"
          },
          "links": [
            { "rel": "self", "href": "/opds/v2/catalog", "type": "application/opds+json" },
            { "rel": "start", "href": "/opds/v2/catalog", "type": "application/opds+json" }
          ],
          "navigation": [
            {
              "title": "Libraries",
              "href": "/opds/v2/libraries",
              "type": "application/opds+json"
            },
            {
              "title": "All Series",
              "href": "/opds/v2/series",
              "type": "application/opds+json"
            }
          ],
          "groups": [
            {
              "metadata": {
                "title": "Keep Reading",
                "numberOfItems": 1
              },
              "links": [
                { "rel": "self", "href": "/opds/v2/keep-reading", "type": "application/opds+json" }
              ],
              "publications": [
                {
                  "metadata": {
                    "@type": "http://schema.org/Book",
                    "identifier": "urn:komga:book:yotsuba-01",
                    "title": "Yotsuba&! Vol. 1",
                    "numberOfPages": 224,
                    "modified": "2026-01-10T12:00:00Z",
                    "author": [{ "name": "Kiyohiko Azuma" }],
                    "belongsTo": {
                      "series": {
                        "name": "Yotsuba&!",
                        "identifier": "urn:komga:series:yotsuba",
                        "position": 1,
                        "links": [
                          { "href": "/opds/v2/series/yotsuba", "type": "application/opds+json" }
                        ]
                      }
                    }
                  },
                  "links": [
                    {
                      "rel": "http://opds-spec.org/acquisition",
                      "href": "/api/v1/books/yotsuba-01/file",
                      "type": "application/vnd.comicbook+zip"
                    },
                    {
                      "rel": "http://vaemendis.net/opds-pse/stream",
                      "href": "/opds/v1.2/books/yotsuba-01/pages/{pageNumber}?zero_based=true",
                      "type": "image/jpeg",
                      "templated": true,
                      "properties": { "numberOfItems": 224 }
                    }
                  ],
                  "images": [
                    {
                      "href": "/api/v1/books/yotsuba-01/thumbnail",
                      "type": "image/jpeg",
                      "width": 300,
                      "height": 420
                    }
                  ]
                }
              ]
            }
          ],
          "publications": [
            {
              "metadata": {
                "@type": "http://schema.org/Book",
                "identifier": "urn:komga:book:yotsuba-02",
                "title": "Yotsuba&! Vol. 2",
                "numberOfPages": 216,
                "modified": "2026-01-12T12:00:00Z",
                "belongsTo": {
                  "series": [
                    {
                      "name": "Yotsuba&!",
                      "identifier": "urn:komga:series:yotsuba",
                      "position": 2
                    }
                  ]
                }
              },
              "links": [
                {
                  "rel": ["http://opds-spec.org/acquisition", "http://opds-spec.org/acquisition/open-access"],
                  "href": "/api/v1/books/yotsuba-02/file",
                  "type": "application/vnd.comicbook+zip"
                }
              ],
              "images": [
                {
                  "href": "/api/v1/books/yotsuba-02/thumbnail",
                  "type": "image/jpeg"
                }
              ]
            }
          ]
        }
        """

        let komgaSeriesListJSON = """
        {
          "metadata": { "title": "All Series" },
          "links": [
            { "rel": "self", "href": "/opds/v2/series", "type": "application/opds+json" }
          ],
          "navigation": [
            {
              "title": "Yotsuba&!",
              "href": "/opds/v2/series/yotsuba",
              "type": "application/opds+json"
            }
          ]
        }
        """

        let komgaSeriesDetailJSON = """
        {
          "metadata": { "title": "Yotsuba&!" },
          "links": [
            { "rel": "self", "href": "/opds/v2/series/yotsuba", "type": "application/opds+json" }
          ],
          "publications": [
            {
              "metadata": {
                "identifier": "urn:komga:book:yotsuba-01",
                "title": "Yotsuba&! Vol. 1",
                "numberOfPages": 224,
                "belongsTo": {
                  "series": {
                    "name": "Yotsuba&!",
                    "identifier": "urn:komga:series:yotsuba",
                    "position": 1
                  }
                }
              },
              "links": [
                {
                  "rel": "http://opds-spec.org/acquisition",
                  "href": "/api/v1/books/yotsuba-01/file",
                  "type": "application/vnd.comicbook+zip"
                }
              ],
              "images": [
                { "href": "/api/v1/books/yotsuba-01/thumbnail", "type": "image/jpeg" }
              ]
            },
            {
              "metadata": {
                "identifier": "urn:komga:book:yotsuba-03",
                "title": "Yotsuba&! Vol. 3",
                "numberOfPages": 208,
                "belongsTo": {
                  "series": {
                    "name": "Yotsuba&!",
                    "identifier": "urn:komga:series:yotsuba",
                    "position": 3
                  }
                }
              },
              "links": [
                {
                  "rel": "http://opds-spec.org/acquisition",
                  "href": "/api/v1/books/yotsuba-03/file",
                  "type": "application/vnd.comicbook+zip"
                }
              ],
              "images": [
                { "href": "/api/v1/books/yotsuba-03/thumbnail", "type": "image/jpeg" }
              ]
            }
          ]
        }
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic dXNlcjpwYXNz")
            let body: String
            switch url.path {
            case "/opds/v2/catalog":
                body = komgaRootJSON
            case "/opds/v2/series":
                body = komgaSeriesListJSON
            case "/opds/v2/series/yotsuba":
                body = komgaSeriesDetailJSON
            default:
                return (
                    HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!,
                    Data()
                )
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/opds+json; charset=utf-8"]
            )!
            return (response, Data(body.utf8))
        }
        defer { cleanup() }

        let adapter = OPDSAdapter(session: session)
        let rootURL = URL(string: "https://\(host)/opds/v2/catalog")!

        // 1. Raw OPDSFeed preserves navigation, groups, and publications with resolved links.
        let (version, feed) = try await adapter.detectAndFetchFeed(
            url: rootURL,
            authHeader: authorization("Basic dXNlcjpwYXNz", host: host)
        )
        #expect(version == .v2)
        #expect(feed.title == "Komga OPDS 2.0")
        #expect(feed.navigation.count == 2)
        #expect(feed.navigation[0].title == "Libraries")
        #expect(feed.navigation[0].href.absoluteString == "https://\(host)/opds/v2/libraries")
        #expect(feed.groups.count == 1)
        #expect(feed.groups[0].title == "Keep Reading")
        #expect(feed.groups[0].publications.count == 1)
        #expect(feed.publications.count == 1)

        let groupPub = feed.groups[0].publications[0]
        #expect(groupPub.series?.name == "Yotsuba&!")
        #expect(groupPub.series?.position == 1)
        #expect(groupPub.images.first?.href.absoluteString == "https://\(host)/api/v1/books/yotsuba-01/thumbnail")
        #expect(groupPub.pseStreamLink?.hrefTemplate == "https://\(host)/opds/v1.2/books/yotsuba-01/pages/{pageNumber}?zero_based=true")
        #expect(groupPub.pseStreamLink?.pageCount == 224)

        // 2. Library normalization merges deduplicated volumes under one Series.
        let index = try await adapter.buildLibraryIndex(
            rootURL: rootURL,
            sourceID: "komga-1",
            authHeader: authorization("Basic dXNlcjpwYXNz", host: host)
        )
        #expect(index.series.count == 1)
        let series = try #require(index.series.first)
        #expect(series.sourceID == "komga-1")
        #expect(series.title == "Yotsuba&!")
        #expect(series.volumeCount == 3)
        #expect(series.coverURL?.absoluteString == "https://\(host)/api/v1/books/yotsuba-01/thumbnail")

        #expect(index.volumes.count == 3)
        #expect(index.editions.count == 3)
        let vol1 = try #require(index.volumes.first { $0.volumeNumber == 1 })
        #expect(vol1.seriesID == series.id)
        #expect(vol1.mediaKind == .comic)
        #expect(vol1.editions.count == 1)
        #expect(vol1.editions[0].pageCount == 224)
        #expect(vol1.editions[0].remoteURL?.absoluteString == "https://\(host)/api/v1/books/yotsuba-01/file")
        #expect(vol1.editions[0].volumeID == vol1.id)

        let volNumbers = index.volumes.compactMap(\.volumeNumber).sorted()
        #expect(volNumbers == [1, 2, 3])
    }

    // MARK: - 2. OPDS 1.2 + PSE (Stump Atom XML)

    @Test func testOPDS12StumpFeedParsesPSEStreamAndFallback() async throws {
        let stumpSeriesXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom"
              xmlns:opds="http://opds-spec.org/2010/catalog"
              xmlns:pse="http://vaemendis.net/opds-pse/ns">
          <id>urn:stump:series:chainsaw-man</id>
          <title>Chainsaw Man</title>
          <updated>2026-02-01T08:30:00Z</updated>
          <link rel="self" type="application/atom+xml;profile=opds-catalog;kind=acquisition" href="/opds/v1.2/series/chainsaw-man"/>
          <link rel="start" type="application/atom+xml;profile=opds-catalog;kind=navigation" href="/opds/v1.2/catalog"/>
          <entry>
            <id>urn:stump:book:csm-01</id>
            <title>Chainsaw Man Vol. 1</title>
            <updated>2026-02-01T08:30:00Z</updated>
            <author><name>Tatsuki Fujimoto</name></author>
            <summary>Denji &amp; Pochita</summary>
            <link rel="http://opds-spec.org/image" type="image/jpeg" href="/opds/v1.2/books/csm-01/thumbnail"/>
            <link rel="http://opds-spec.org/image/thumbnail" type="image/jpeg" href="/opds/v1.2/books/csm-01/thumbnail"/>
            <link rel="http://opds-spec.org/acquisition" type="application/vnd.comicbook+zip" href="/opds/v1.2/books/csm-01/file/Chainsaw%20Man%2001.cbz"/>
            <link rel="http://vaemendis.net/opds-pse/stream"
                  type="image/jpeg"
                  href="/opds/v1.2/books/csm-01/pages/{pageNumber}?zero_based=true"
                  pse:count="192"
                  pse:lastRead="14"/>
          </entry>
          <entry>
            <id>urn:stump:book:csm-02</id>
            <title>Chainsaw Man Vol. 2</title>
            <updated>2026-02-02T08:30:00Z</updated>
            <link rel="http://opds-spec.org/image/thumbnail" type="image/jpeg" href="/opds/v1.2/books/csm-02/thumbnail"/>
            <link rel="http://opds-spec.org/acquisition" type="application/vnd.comicbook+zip" href="/opds/v1.2/books/csm-02/file/Chainsaw%20Man%2002.cbz"/>
          </entry>
        </feed>
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/atom+xml;profile=opds-catalog;kind=acquisition"]
            )!
            return (response, Data(stumpSeriesXML.utf8))
        }
        defer { cleanup() }

        let adapter = OPDSAdapter(session: session)
        let feedURL = URL(string: "https://\(host)/opds/v1.2/series/chainsaw-man")!

        let (version, feed) = try await adapter.detectAndFetchFeed(url: feedURL, authHeader: nil)
        #expect(version == .v1)
        #expect(feed.title == "Chainsaw Man")
        #expect(feed.publications.count == 2)

        let pub1 = feed.publications[0]
        #expect(pub1.id == "urn:stump:book:csm-01")
        #expect(pub1.title == "Chainsaw Man Vol. 1")
        #expect(pub1.authors == ["Tatsuki Fujimoto"])
        #expect(pub1.summary == "Denji & Pochita")
        #expect(pub1.coverURL?.absoluteString == "https://\(host)/opds/v1.2/books/csm-01/thumbnail")

        let pseLink = try #require(pub1.pseStreamLink)
        #expect(pseLink.pageCount == 192)
        #expect(pseLink.lastRead == 14)
        #expect(pseLink.hrefTemplate == "https://\(host)/opds/v1.2/books/csm-01/pages/{pageNumber}?zero_based=true")

        let acq1 = try #require(pub1.primaryAcquisitionLink)
        #expect(acq1.type == "application/vnd.comicbook+zip")
        #expect(acq1.href.absoluteString == "https://\(host)/opds/v1.2/books/csm-01/file/Chainsaw%20Man%2001.cbz")

        // Second entry has no PSE link — falls back cleanly to acquisition link.
        let pub2 = feed.publications[1]
        #expect(pub2.pseStreamLink == nil)
        #expect(pub2.primaryAcquisitionLink?.href.absoluteString == "https://\(host)/opds/v1.2/books/csm-02/file/Chainsaw%20Man%2002.cbz")
        #expect(pub2.mediaKind == .comic)
    }

    // MARK: - 3. Protocol Auto-Detection

    @Test func testProtocolAutoDetectionPrefersOPDS2() async throws {
        let capturedAccept = LockedBox<String?>(nil)

        let opds2JSON = """
        {
          "metadata": { "title": "OPDS 2 Catalog" },
          "navigation": [
            { "title": "Books", "href": "/opds/v2/books", "type": "application/opds+json" }
          ]
        }
        """

        let opds1XML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <id>urn:test:v1</id>
          <title>OPDS 1.2 Catalog</title>
          <entry>
            <id>urn:test:nav:books</id>
            <title>Books</title>
            <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=acquisition" href="/opds/v1.2/books"/>
          </entry>
        </feed>
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            capturedAccept.set(request.value(forHTTPHeaderField: "Accept"))

            switch url.path {
            case "/v2":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/opds+json"]
                )!
                return (response, Data(opds2JSON.utf8))
            case "/v1":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/atom+xml;profile=opds-catalog"]
                )!
                return (response, Data(opds1XML.utf8))
            case "/sniff-json":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/octet-stream"]
                )!
                return (response, Data(opds2JSON.utf8))
            case "/sniff-xml":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "text/plain"]
                )!
                return (response, Data(opds1XML.utf8))
            default:
                return (
                    HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!,
                    Data()
                )
            }
        }
        defer { cleanup() }

        let adapter = OPDSAdapter(session: session)

        let v2Result = try await adapter.detectAndFetchFeed(
            url: URL(string: "https://\(host)/v2")!,
            authHeader: nil
        )
        #expect(v2Result.version == .v2)
        #expect(v2Result.feed.title == "OPDS 2 Catalog")

        // Verify Accept header prefers OPDS 2.0 over Atom XML.
        let acceptHeader = try #require(capturedAccept.get())
        let opds2Index = try #require(acceptHeader.range(of: "application/opds+json")?.lowerBound)
        let atomIndex = try #require(acceptHeader.range(of: "application/atom+xml")?.lowerBound)
        #expect(opds2Index < atomIndex)

        let v1Result = try await adapter.detectAndFetchFeed(
            url: URL(string: "https://\(host)/v1")!,
            authHeader: nil
        )
        #expect(v1Result.version == .v1)
        #expect(v1Result.feed.title == "OPDS 1.2 Catalog")
        #expect(v1Result.feed.navigation.count == 1)
        #expect(v1Result.feed.navigation[0].href.absoluteString == "https://\(host)/opds/v1.2/books")

        // Fallback body sniffing when Content-Type is generic.
        let sniffJSON = try await adapter.detectAndFetchFeed(
            url: URL(string: "https://\(host)/sniff-json")!,
            authHeader: nil
        )
        #expect(sniffJSON.version == .v2)

        let sniffXML = try await adapter.detectAndFetchFeed(
            url: URL(string: "https://\(host)/sniff-xml")!,
            authHeader: nil
        )
        #expect(sniffXML.version == .v1)
    }

    // MARK: - 4. Mixed EPUB and Comic MediaKind Classification (Review Focus #4)

    @Test func testMixedEPUBAndComicPublicationsClassifyMediaKind() async throws {
        let mixedOPDS2JSON = """
        {
          "metadata": { "title": "Mixed Library" },
          "publications": [
            {
              "metadata": {
                "identifier": "book-cbz-1",
                "title": "Frieren Vol. 1",
                "numberOfPages": 190,
                "belongsTo": {
                  "series": { "name": "Frieren", "position": 1 }
                }
              },
              "links": [
                {
                  "rel": "http://opds-spec.org/acquisition",
                  "href": "/books/frieren-1.cbz",
                  "type": "application/vnd.comicbook+zip"
                }
              ]
            },
            {
              "metadata": {
                "identifier": "book-epub-1",
                "title": "Kokoro",
                "belongsTo": {
                  "series": { "name": "Natsume Soseki", "position": 1 }
                }
              },
              "links": [
                {
                  "rel": "http://opds-spec.org/acquisition",
                  "href": "/books/kokoro.epub",
                  "type": "application/epub+zip"
                }
              ]
            }
          ]
        }
        """

        let mixedOPDS1XML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:pse="http://vaemendis.net/opds-pse/ns">
          <id>urn:mixed:v1</id>
          <title>Mixed Atom Feed</title>
          <entry>
            <id>atom-cbz</id>
            <title>Akira Vol. 1</title>
            <link rel="http://opds-spec.org/acquisition" type="application/vnd.comicbook+zip" href="/files/akira-1.cbz"/>
          </entry>
          <entry>
            <id>atom-epub</id>
            <title>Norwegian Wood</title>
            <link rel="http://opds-spec.org/acquisition" type="application/epub+zip" href="/files/norwegian-wood.epub"/>
          </entry>
        </feed>
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            if url.path == "/mixed.json" {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/opds+json"]
                )!
                return (response, Data(mixedOPDS2JSON.utf8))
            } else {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/atom+xml"]
                )!
                return (response, Data(mixedOPDS1XML.utf8))
            }
        }
        defer { cleanup() }

        let adapter = OPDSAdapter(session: session)

        // Check OPDS 2.0 mixed feed
        let index2 = try await adapter.buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/mixed.json")!,
            sourceID: "src-mixed-2",
            authHeader: nil
        )
        let frieren = try #require(index2.volumes.first { $0.title == "Frieren Vol. 1" })
        let kokoro = try #require(index2.volumes.first { $0.title == "Kokoro" })
        #expect(frieren.mediaKind == .comic)
        #expect(frieren.editions.first?.mediaKind == .comic)
        #expect(kokoro.mediaKind == .epub)
        #expect(kokoro.editions.first?.mediaKind == .epub)

        // Check OPDS 1.2 mixed feed
        let index1 = try await adapter.buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/mixed.xml")!,
            sourceID: "src-mixed-1",
            authHeader: nil
        )
        let akira = try #require(index1.volumes.first { $0.title == "Akira Vol. 1" })
        let norwegian = try #require(index1.volumes.first { $0.title == "Norwegian Wood" })
        #expect(akira.mediaKind == .comic)
        #expect(akira.editions.first?.mediaKind == .comic)
        #expect(norwegian.mediaKind == .epub)
        #expect(norwegian.editions.first?.mediaKind == .epub)
    }

    // MARK: - 5. OPDS 1.2 Multi-Level Catalog Crawling, Pagination & Cycle Guard

    @Test func testStumpCatalogCrawlFollowsPaginationAndGuardsCycles() async throws {
        let catalogXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <id>urn:stump:catalog</id>
          <title>Stump Catalog</title>
          <entry>
            <id>urn:stump:all-series</id>
            <title>All Series</title>
            <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=navigation" href="series?page=1"/>
          </entry>
        </feed>
        """

        let seriesPage1XML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <id>urn:stump:series</id>
          <title>All Series</title>
          <link rel="next" type="application/atom+xml;profile=opds-catalog;kind=navigation" href="series?page=2"/>
          <entry>
            <id>urn:stump:series:s1</id>
            <title>Dandadan</title>
            <link rel="http://opds-spec.org/image/thumbnail" type="image/jpeg" href="/thumbs/s1.jpg"/>
            <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=acquisition" href="series/s1"/>
          </entry>
        </feed>
        """

        // Deliberately includes a cyclic `next` pointing back to page 1.
        let seriesPage2XML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <id>urn:stump:series:p2</id>
          <title>All Series</title>
          <link rel="next" type="application/atom+xml;profile=opds-catalog;kind=navigation" href="series?page=1"/>
          <entry>
            <id>urn:stump:series:s2</id>
            <title>Dungeon Meshi</title>
            <link rel="http://opds-spec.org/image/thumbnail" type="image/jpeg" href="/thumbs/s2.jpg"/>
            <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=acquisition" href="series/s2"/>
          </entry>
        </feed>
        """

        let s1BooksXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:pse="http://vaemendis.net/opds-pse/ns">
          <id>urn:stump:series:s1:books</id>
          <title>Dandadan</title>
          <entry>
            <id>urn:stump:book:d1</id>
            <title>Dandadan Vol. 1</title>
            <link rel="http://opds-spec.org/acquisition" type="application/vnd.comicbook+zip" href="/books/d1.cbz"/>
            <link rel="http://vaemendis.net/opds-pse/stream" type="image/jpeg" href="/books/d1/pages/{pageNumber}?zero_based=true" pse:count="200"/>
          </entry>
        </feed>
        """

        let s2BooksXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:pse="http://vaemendis.net/opds-pse/ns">
          <id>urn:stump:series:s2:books</id>
          <title>Dungeon Meshi</title>
          <entry>
            <id>urn:stump:book:dm1</id>
            <title>Dungeon Meshi Vol. 1</title>
            <link rel="http://opds-spec.org/acquisition" type="application/vnd.comicbook+zip" href="/books/dm1.cbz"/>
          </entry>
        </feed>
        """

        let requestCount = LockedBox(0)
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            requestCount.modify { $0 += 1 }
            let pathAndQuery = url.path + (url.query.map { "?\($0)" } ?? "")
            let body: String
            switch pathAndQuery {
            case "/opds/v1.2/catalog":
                body = catalogXML
            case "/opds/v1.2/series?page=1":
                body = seriesPage1XML
            case "/opds/v1.2/series?page=2":
                body = seriesPage2XML
            case "/opds/v1.2/series/s1":
                body = s1BooksXML
            case "/opds/v1.2/series/s2":
                body = s2BooksXML
            default:
                return (
                    HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!,
                    Data()
                )
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/atom+xml"]
            )!
            return (response, Data(body.utf8))
        }
        defer { cleanup() }

        let adapter = OPDSAdapter(session: session)
        let index = try await adapter.buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v1.2/catalog")!,
            sourceID: "stump-1",
            authHeader: nil
        )

        #expect(requestCount.get() == 5)
        #expect(index.series.count == 2)
        #expect(index.volumes.count == 2)

        let dandadan = try #require(index.series.first { $0.title == "Dandadan" })
        #expect(dandadan.coverURL?.absoluteString == "https://\(host)/thumbs/s1.jpg")
        #expect(dandadan.volumeCount == 1)

        let meshi = try #require(index.series.first { $0.title == "Dungeon Meshi" })
        #expect(meshi.coverURL?.absoluteString == "https://\(host)/thumbs/s2.jpg")
        #expect(meshi.volumeCount == 1)
    }

    // MARK: - 6. OPDSRemotePageProvider (OPDS 2.0 Reading Order & OPDS-PSE)

    @Test func testOPDSRemotePageProviderStreamsOPDS2AndPSE() async throws {
        let pngPage0 = try makePNGData(width: 64, height: 96)
        let pngPage1 = try makePNGData(width: 128, height: 192)
        let requestedPaths = LockedBox<[String]>([])

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic dGVzdA==")
            let pathAndQuery = url.path + (url.query.map { "?\($0)" } ?? "")
            requestedPaths.modify { $0.append(pathAndQuery) }

            let data: Data
            switch pathAndQuery {
            case "/opds/v2/book/1/page/0", "/pse/book/1/pages/0?zero_based=true":
                data = pngPage0
            case "/opds/v2/book/1/page/1", "/pse/book/1/pages/1?zero_based=true":
                data = pngPage1
            default:
                return (
                    HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!,
                    Data()
                )
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "image/png"]
            )!
            return (response, data)
        }
        defer { cleanup() }

        // A. OPDS 2.0 images/readingOrder provider
        let opds2Links = [
            OPDSLink(
                href: URL(string: "https://\(host)/opds/v2/book/1/page/0")!,
                type: "image/png",
                width: 64,
                height: 96
            ),
            OPDSLink(
                href: URL(string: "https://\(host)/opds/v2/book/1/page/1")!,
                type: "image/png"
            ),
        ]
        let opds2Provider = OPDSRemotePageProvider(
            pageLinks: opds2Links,
            authHeader: authorization("Basic dGVzdA==", host: host),
            session: session
        )
        #expect(opds2Provider.pageCount == 2)
        // Page 0 dimensions come directly from link metadata without network hit.
        let dims0 = try await opds2Provider.pageDimensions(at: 0)
        #expect(dims0?.width == 64)
        #expect(dims0?.height == 96)
        #expect(requestedPaths.get().isEmpty)

        // Page 1 dimensions fall back to fetching image bytes.
        let dims1 = try await opds2Provider.pageDimensions(at: 1)
        #expect(dims1?.width == 128)
        #expect(dims1?.height == 192)
        #expect(requestedPaths.get() == ["/opds/v2/book/1/page/1"])

        let bytes0 = try await opds2Provider.pageData(at: 0)
        #expect(bytes0 == pngPage0)

        await #expect(throws: OPDSError.pageOutOfBounds(index: 2, pageCount: 2)) {
            _ = try await opds2Provider.pageData(at: 2)
        }

        // B. OPDS-PSE {pageNumber} template provider
        let pseProvider = OPDSRemotePageProvider(
            pseStreamTemplate: "https://\(host)/pse/book/1/pages/{pageNumber}?zero_based=true",
            pageCount: 2,
            zeroBased: true,
            authHeader: authorization("Basic dGVzdA==", host: host),
            session: session
        )
        #expect(pseProvider.pageCount == 2)
        let pseBytes0 = try await pseProvider.pageData(at: 0)
        #expect(pseBytes0 == pngPage0)
        let pseDims1 = try await pseProvider.pageDimensions(at: 1)
        #expect(pseDims1?.width == 128)
        #expect(pseDims1?.height == 192)

        await #expect(throws: OPDSError.pageOutOfBounds(index: -1, pageCount: 2)) {
            _ = try await pseProvider.pageData(at: -1)
        }

        // C. Publication-driven factory (readingOrder & PSE)
        let manifestPub = OPDSPublication(
            id: "pub-manifest",
            title: "Manifest Comic",
            readingOrder: opds2Links
        )
        let adapter = OPDSAdapter(session: session)
        let fromManifest = try adapter.makePageProvider(for: manifestPub, authHeader: authorization("Basic dGVzdA==", host: host))
        #expect(fromManifest.pageCount == 2)
        #expect(try await fromManifest.pageData(at: 0) == pngPage0)

        let psePub = OPDSPublication(
            id: "pub-pse",
            title: "PSE Comic",
            links: [
                OPDSLink(
                    href: URL(string: "https://\(host)/pse/book/1/pages/%7BpageNumber%7D?zero_based=true")!,
                    hrefTemplate: "https://\(host)/pse/book/1/pages/{pageNumber}?zero_based=true",
                    type: "image/jpeg",
                    rels: ["http://vaemendis.net/opds-pse/stream"],
                    templated: true,
                    pageCount: 2
                ),
            ]
        )
        let fromPSE = try adapter.makePageProvider(for: psePub, authHeader: authorization("Basic dGVzdA==", host: host))
        #expect(fromPSE.pageCount == 2)
        #expect(try await fromPSE.pageData(at: 1) == pngPage1)
    }

    // MARK: - 7. CBZ-Only Publication With Cover Thumbnail Rejects Page Streaming

    @Test func testMakePageProviderThrowsMissingStreamTemplateForCBZOnlyWithThumbnail() async throws {
        let cbzOnlyOPDS2JSON = """
        {
          "metadata": { "title": "CBZ Only Catalog" },
          "publications": [
            {
              "metadata": {
                "identifier": "book-cbz-thumb-only",
                "title": "Archive Only Vol. 1",
                "numberOfPages": 180
              },
              "links": [
                {
                  "rel": "http://opds-spec.org/acquisition",
                  "href": "/books/archive-only-1.cbz",
                  "type": "application/vnd.comicbook+zip"
                }
              ],
              "images": [
                {
                  "href": "/books/archive-only-1/cover.jpg",
                  "type": "image/jpeg",
                  "width": 300,
                  "height": 420
                }
              ]
            }
          ]
        }
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/opds+json"]
            )!
            return (response, Data(cbzOnlyOPDS2JSON.utf8))
        }
        defer { cleanup() }

        let adapter = OPDSAdapter(session: session)
        let (_, feed) = try await adapter.detectAndFetchFeed(
            url: URL(string: "https://\(host)/opds/v2/catalog")!,
            authHeader: nil
        )
        let publication = try #require(feed.publications.first)
        #expect(publication.images.count == 1)
        #expect(publication.readingOrder.isEmpty)
        #expect(publication.pseStreamLink == nil)

        #expect(throws: OPDSError.missingStreamTemplate) {
            _ = try adapter.makePageProvider(for: publication, authHeader: nil)
        }
    }

    // MARK: - 8. Task Cancellation Propagates During Catalog Crawl

    @Test func testCatalogCrawlPropagatesTaskCancellation() async throws {
        let rootWithTwoChildrenJSON = """
        {
          "metadata": { "title": "Series List" },
          "navigation": [
            { "title": "Series One", "href": "/opds/v2/series/s1", "type": "application/opds+json" },
            { "title": "Series Two", "href": "/opds/v2/series/s2", "type": "application/opds+json" }
          ]
        }
        """

        let rootWithOneChildJSON = """
        {
          "metadata": { "title": "Series List" },
          "navigation": [
            { "title": "Series One", "href": "/opds/v2/series/s1", "type": "application/opds+json" }
          ]
        }
        """

        let s2WithFollowupsJSON = """
        {
          "metadata": { "title": "Series Two" },
          "links": [
            { "rel": "next", "href": "/opds/v2/series/s2?page=2", "type": "application/opds+json" }
          ],
          "navigation": [
            { "title": "Series Two Sub", "href": "/opds/v2/series/s2/sub", "type": "application/opds+json" }
          ],
          "publications": [
            {
              "metadata": { "identifier": "b2", "title": "Series Two Vol. 1" },
              "links": [
                { "rel": "http://opds-spec.org/acquisition", "href": "/books/b2.cbz", "type": "application/vnd.comicbook+zip" }
              ]
            }
          ]
        }
        """

        let s1WithFollowupsJSON = """
        {
          "metadata": { "title": "Series One" },
          "links": [
            { "rel": "next", "href": "/opds/v2/series/s1?page=2", "type": "application/opds+json" }
          ],
          "navigation": [
            { "title": "Series Two", "href": "/opds/v2/series/s2", "type": "application/opds+json" },
            { "title": "Series Three", "href": "/opds/v2/series/s3", "type": "application/opds+json" }
          ],
          "publications": [
            {
              "metadata": { "identifier": "b1", "title": "Series One Vol. 1" },
              "links": [
                { "rel": "http://opds-spec.org/acquisition", "href": "/books/b1.cbz", "type": "application/vnd.comicbook+zip" }
              ]
            }
          ]
        }
        """

        // Case A: Child fetch fails with URLError(.cancelled) -> must propagate and stop
        // crawling before any sibling follow-up pages or nested child feeds.
        let visitedA = LockedBox<[String]>([])
        let (sessionA, hostA, cleanupA) = makeMockSession { request in
            let url = try #require(request.url)
            let pathAndQuery = url.path + (url.query.map { "?\($0)" } ?? "")
            visitedA.modify { $0.append(pathAndQuery) }
            switch pathAndQuery {
            case "/opds/v2/series":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/opds+json"]
                )!
                return (response, Data(rootWithTwoChildrenJSON.utf8))
            case "/opds/v2/series/s1":
                throw URLError(.cancelled)
            case "/opds/v2/series/s2":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/opds+json"]
                )!
                return (response, Data(s2WithFollowupsJSON.utf8))
            default:
                Issue.record("Crawl should have stopped on cancellation before requesting \(pathAndQuery)")
                let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
        }
        defer { cleanupA() }

        let adapterA = OPDSAdapter(session: sessionA)
        do {
            _ = try await adapterA.buildLibraryIndex(
                rootURL: URL(string: "https://\(hostA)/opds/v2/series")!,
                sourceID: "cancel-a",
                authHeader: nil
            )
            Issue.record("Expected URLError(.cancelled) to be thrown")
        } catch let urlError as URLError {
            #expect(urlError.code == .cancelled)
        } catch is CancellationError {
            // Also acceptable if URLSession maps cancellation to CancellationError.
        }
        #expect(visitedA.get().contains("/opds/v2/series"))
        #expect(visitedA.get().contains("/opds/v2/series/s1"))
        #expect(!visitedA.get().contains("/opds/v2/series/s2?page=2"))
        #expect(!visitedA.get().contains("/opds/v2/series/s2/sub"))

        // Case B: Parent Task is cancelled mid-crawl -> Task.checkCancellation stops before
        // s1's next page or nested children s2/s3.
        let visitedB = LockedBox<[String]>([])
        let taskHandle = LockedBox<Task<OPDSLibraryIndex, Error>?>(nil)
        let (sessionB, hostB, cleanupB) = makeMockSession { request in
            let url = try #require(request.url)
            let pathAndQuery = url.path + (url.query.map { "?\($0)" } ?? "")
            visitedB.modify { $0.append(pathAndQuery) }
            switch pathAndQuery {
            case "/opds/v2/series":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/opds+json"]
                )!
                return (response, Data(rootWithOneChildJSON.utf8))
            case "/opds/v2/series/s1":
                taskHandle.get()?.cancel()
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/opds+json"]
                )!
                return (response, Data(s1WithFollowupsJSON.utf8))
            default:
                Issue.record("Cancelled crawl should not request \(pathAndQuery)")
                let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
        }
        defer { cleanupB() }

        let adapterB = OPDSAdapter(session: sessionB)
        let (readyStream, readyContinuation) = AsyncStream<Void>.makeStream()
        let crawlTask = Task {
            for await _ in readyStream { break }
            return try await adapterB.buildLibraryIndex(
                rootURL: URL(string: "https://\(hostB)/opds/v2/series")!,
                sourceID: "cancel-b",
                authHeader: nil
            )
        }
        taskHandle.set(crawlTask)
        readyContinuation.yield()
        readyContinuation.finish()

        do {
            _ = try await crawlTask.value
            Issue.record("Expected CancellationError to be thrown")
        } catch is CancellationError {
            // Expected
        } catch let urlError as URLError where urlError.code == .cancelled {
            // Also expected if cancellation landed during URLSession.data
        }
        #expect(!visitedB.get().contains("/opds/v2/series/s1?page=2"))
        #expect(!visitedB.get().contains("/opds/v2/series/s2"))
        #expect(!visitedB.get().contains("/opds/v2/series/s3"))
    }

    // MARK: - 9. Multi-Format Publication Consistency (mediaKind / label / remoteURL)

    @Test func testMultiFormatPublicationAlignsMediaKindLabelAndRemoteURL() async throws {
        let multiFormatJSON = """
        {
          "metadata": { "title": "Multi-Format Feed" },
          "publications": [
            {
              "metadata": {
                "identifier": "multi-cbz-first",
                "title": "CBZ First Book",
                "numberOfPages": 120
              },
              "links": [
                {
                  "rel": "http://opds-spec.org/acquisition",
                  "href": "/books/dual.cbz",
                  "type": "application/vnd.comicbook+zip"
                },
                {
                  "rel": "http://opds-spec.org/acquisition",
                  "href": "/books/dual.epub",
                  "type": "application/epub+zip"
                }
              ]
            },
            {
              "metadata": {
                "identifier": "multi-epub-first",
                "title": "EPUB First Book"
              },
              "links": [
                {
                  "rel": "http://opds-spec.org/acquisition",
                  "href": "/books/novel.epub",
                  "type": "application/epub+zip"
                },
                {
                  "rel": "http://opds-spec.org/acquisition",
                  "href": "/books/novel.cbz",
                  "type": "application/vnd.comicbook+zip"
                }
              ]
            }
          ]
        }
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/opds+json"]
            )!
            return (response, Data(multiFormatJSON.utf8))
        }
        defer { cleanup() }

        let adapter = OPDSAdapter(session: session)
        let index = try await adapter.buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2/multi")!,
            sourceID: "multi-src",
            authHeader: nil
        )

        let cbzFirst = try #require(index.volumes.first { $0.title == "CBZ First Book" })
        let cbzEdition = try #require(cbzFirst.editions.first)
        #expect(cbzFirst.mediaKind == .comic)
        #expect(cbzEdition.mediaKind == .comic)
        #expect(cbzEdition.label == "CBZ")
        #expect(cbzEdition.remoteURL?.absoluteString == "https://\(host)/books/dual.cbz")

        let epubFirst = try #require(index.volumes.first { $0.title == "EPUB First Book" })
        let epubEdition = try #require(epubFirst.editions.first)
        #expect(epubFirst.mediaKind == .epub)
        #expect(epubEdition.mediaKind == .epub)
        #expect(epubEdition.label == "EPUB")
        #expect(epubEdition.remoteURL?.absoluteString == "https://\(host)/books/novel.epub")
    }

    // MARK: - 10. OPDS Normalization Retains Streaming Metadata

    @Test func testOPDSNormalizationRetainsPSEStreamReadingOrderAndManifest() async throws {
        let pngData = try makePNGData(width: 12, height: 18)
        let feedJSON = """
        {
          "metadata": { "title": "Streaming OPDS" },
          "publications": [
            {
              "metadata": { "identifier": "pub-pse", "title": "PSE Manga", "numberOfPages": 3 },
              "links": [
                { "rel": "http://opds-spec.org/acquisition", "href": "/dl/pse.cbz", "type": "application/vnd.comicbook+zip" },
                {
                  "rel": "http://vaemendis.net/opds-pse/stream",
                  "href": "/stream/pse/page/{pageNumber}?zero_based=false",
                  "type": "image/jpeg",
                  "templated": true,
                  "properties": { "numberOfItems": 3 }
                }
              ]
            },
            {
              "metadata": { "identifier": "pub-order", "title": "WebPub Manga" },
              "links": [
                { "rel": "http://opds-spec.org/acquisition", "href": "/dl/order.cbz", "type": "application/vnd.comicbook+zip" }
              ],
              "readingOrder": [
                { "href": "/pages/0.png", "type": "image/png", "width": 800, "height": 1200 },
                { "href": "/pages/1.png", "type": "image/png", "width": 800, "height": 1200 }
              ]
            },
            {
              "metadata": { "identifier": "pub-manifest", "title": "Manifest Manga" },
              "links": [
                { "rel": "http://opds-spec.org/acquisition", "href": "/dl/manifest.cbz", "type": "application/vnd.comicbook+zip" },
                { "rel": "self", "href": "/manifests/pub-manifest.json", "type": "application/divina+json" }
              ]
            }
          ]
        }
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            if url.path == "/opds/v2/catalog" {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/opds+json"]
                )!
                return (response, Data(feedJSON.utf8))
            }
            if url.path == "/stream/pse/page/1" || url.path == "/pages/0.png" {
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic dXNlcjpwYXNz")
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "image/png"]
                )!
                return (response, pngData)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let adapter = OPDSAdapter(session: session)
        let index = try await adapter.buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2/catalog")!,
            sourceID: "opds-src",
            authHeader: authorization("Basic dXNlcjpwYXNz", host: host)
        )

        let pseVol = try #require(index.volumes.first { $0.id == "opds-src:vol:pub-pse" })
        let pseMeta = try #require(pseVol.editions.first?.streamMetadata)
        #expect(pseMeta.pseStreamTemplate == "https://\(host)/stream/pse/page/{pageNumber}?zero_based=false")
        #expect(pseMeta.psePageCount == 3)
        #expect(pseMeta.pseZeroBased == false)
        #expect(pseMeta.hasDirectStream == true)
        let pseProvider = try adapter.makePageProvider(for: pseMeta, authHeader: authorization("Basic dXNlcjpwYXNz", host: host))
        #expect(pseProvider.pageCount == 3)
        #expect(try await pseProvider.pageData(at: 0) == pngData)

        let orderVol = try #require(index.volumes.first { $0.id == "opds-src:vol:pub-order" })
        let orderMeta = try #require(orderVol.editions.first?.streamMetadata)
        #expect(orderMeta.readingOrder.count == 2)
        #expect(orderMeta.readingOrder[0].url.absoluteString == "https://\(host)/pages/0.png")
        #expect(orderMeta.readingOrder[0].width == 800)
        #expect(orderMeta.readingOrder[0].height == 1200)
        let orderProvider = try adapter.makePageProvider(for: orderMeta, authHeader: authorization("Basic dXNlcjpwYXNz", host: host))
        #expect(orderProvider.pageCount == 2)
        #expect(try await orderProvider.pageDimensions(at: 0)?.width == 800)
        #expect(try await orderProvider.pageData(at: 0) == pngData)

        let manifestVol = try #require(index.volumes.first { $0.id == "opds-src:vol:pub-manifest" })
        let manifestMeta = try #require(manifestVol.editions.first?.streamMetadata)
        #expect(manifestMeta.manifestURL?.absoluteString == "https://\(host)/manifests/pub-manifest.json")
        #expect(manifestMeta.needsManifestFetch == true)
    }

    // MARK: - 11. Publication Manifest Accept Header & LocalizedError

    @Test func testFetchPublicationManifestSendsOPDSPublicationAndWildcardAcceptHeader() async throws {
        let capturedAccept = LockedBox<String?>(nil)
        let manifestJSON = """
        {
          "metadata": {
            "identifier": "komga-book-42",
            "title": "Komga Book 42",
            "numberOfPages": 1
          },
          "readingOrder": [
            { "href": "/api/v1/books/42/pages/1", "type": "image/jpeg", "width": 800, "height": 1200 }
          ]
        }
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            capturedAccept.set(request.value(forHTTPHeaderField: "Accept"))
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/opds-publication+json"]
            )!
            return (response, Data(manifestJSON.utf8))
        }
        defer { cleanup() }

        let adapter = OPDSAdapter(session: session)
        let pub = try await adapter.fetchPublicationManifest(
            url: URL(string: "https://\(host)/opds/v2/books/42/manifest")!,
            authHeader: authorization("Basic dXNlcjpwYXNz", host: host)
        )

        let acceptHeader = try #require(capturedAccept.get())
        #expect(acceptHeader.contains("application/opds-publication+json"))
        #expect(acceptHeader.contains("*/*"))
        #expect(pub.id == "komga-book-42")
        #expect(pub.readingOrder.count == 1)
    }

    @Test func testOPDSErrorLocalizedDescriptionsAreHumanReadable() {
        let http406: Error = OPDSError.httpStatus(406, "  HttpMediaTypeNotAcceptableException  \n")
        #expect(http406.localizedDescription.contains("HTTP 406"))
        #expect(http406.localizedDescription.contains("HttpMediaTypeNotAcceptableException"))
        #expect(!http406.localizedDescription.contains("OPDSError"))

        let httpEmpty: Error = OPDSError.httpStatus(500, "   \n")
        #expect(httpEmpty.localizedDescription.contains("HTTP 500"))
        #expect(!httpEmpty.localizedDescription.contains("OPDSError"))

        let unauthorized: Error = OPDSError.unauthorized
        #expect(unauthorized.localizedDescription.localizedCaseInsensitiveContains("authentication")
            || unauthorized.localizedDescription.localizedCaseInsensitiveContains("credentials"))
        #expect(!unauthorized.localizedDescription.contains("OPDSError"))

        let invalidFeed: Error = OPDSError.invalidFeed("missing root element")
        #expect(invalidFeed.localizedDescription.contains("missing root element"))
        #expect(!invalidFeed.localizedDescription.contains("OPDSError"))

        let invalidURL: Error = OPDSError.invalidURL("bad://url")
        // The address can hold a password.
        #expect(!invalidURL.localizedDescription.contains("bad://url"))
        #expect(!invalidURL.localizedDescription.contains("OPDSError"))

        let invalidResponse: Error = OPDSError.invalidResponse
        #expect(!invalidResponse.localizedDescription.isEmpty)
        #expect(!invalidResponse.localizedDescription.contains("OPDSError"))

        let unsupported: Error = OPDSError.unsupportedFormat
        #expect(!unsupported.localizedDescription.isEmpty)
        #expect(!unsupported.localizedDescription.contains("OPDSError"))

        let outOfBounds: Error = OPDSError.pageOutOfBounds(index: 12, pageCount: 10)
        #expect(outOfBounds.localizedDescription.contains("12"))
        #expect(outOfBounds.localizedDescription.contains("10"))
        #expect(!outOfBounds.localizedDescription.contains("OPDSError"))

        let missingStream: Error = OPDSError.missingStreamTemplate
        #expect(!missingStream.localizedDescription.isEmpty)
        #expect(!missingStream.localizedDescription.contains("OPDSError"))
    }

    // MARK: - 12. Parallel Child-Feed Crawl, No-Cache Policy & Standalone Book Normalization

    @Test func testParallelChildFeedCrawlDeterministicBoundedAndNoCache() async throws {
        let childCount = 12
        let navEntries = (1...childCount).map { idx -> String in
            let padded = String(format: "%02d", idx)
            return """
            { "title": "Series \(padded)", "href": "/opds/v2/series/s\(padded)", "type": "application/opds+json" }
            """
        }.joined(separator: ",\n            ")

        let rootJSON = """
        {
          "metadata": { "title": "All Series" },
          "navigation": [
            \(navEntries)
          ]
        }
        """

        let manifestJSON = """
        {
          "metadata": { "identifier": "manifest-book-1", "title": "Manifest Book 1", "numberOfPages": 1 },
          "readingOrder": [
            { "href": "/pages/0.jpg", "type": "image/jpeg", "width": 800, "height": 1200 }
          ]
        }
        """

        let concurrencyStats = LockedBox<(current: Int, peak: Int)>((0, 0))
        let observedCachePolicies = LockedBox<[URLRequest.CachePolicy]>([])
        let requestedPaths = LockedBox<[String]>([])

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            observedCachePolicies.modify { $0.append(request.cachePolicy) }
            requestedPaths.modify { $0.append(url.path) }

            if url.path == "/opds/v2/series" {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/opds+json"]
                )!
                return (response, Data(rootJSON.utf8))
            }

            if url.path == "/opds/v2/books/1/manifest" {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/opds-publication+json"]
                )!
                return (response, Data(manifestJSON.utf8))
            }

            if url.path.hasPrefix("/opds/v2/series/s"),
               let number = Int(url.path.dropFirst("/opds/v2/series/s".count))
            {
                concurrencyStats.modify { stats in
                    stats.current += 1
                    if stats.current > stats.peak {
                        stats.peak = stats.current
                    }
                }
                defer {
                    concurrencyStats.modify { $0.current -= 1 }
                }

                // Deliberately invert latency so later children finish before earlier ones.
                let delaySeconds = 0.015 + Double(childCount - number) * 0.004
                Thread.sleep(forTimeInterval: delaySeconds)

                let padded = String(format: "%02d", number)
                let childJSON = """
                {
                  "metadata": { "title": "Series \(padded)" },
                  "publications": [
                    {
                      "metadata": {
                        "identifier": "book-\(padded)-1",
                        "title": "Series \(padded) Vol. 1",
                        "numberOfPages": 180,
                        "belongsTo": {
                          "series": {
                            "name": "Series \(padded)",
                            "identifier": "series-\(padded)",
                            "position": 1
                          }
                        }
                      },
                      "links": [
                        {
                          "rel": "http://opds-spec.org/acquisition",
                          "href": "/books/\(padded)-1.cbz",
                          "type": "application/vnd.comicbook+zip"
                        }
                      ]
                    }
                  ]
                }
                """
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/opds+json"]
                )!
                return (response, Data(childJSON.utf8))
            }

            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let adapter = OPDSAdapter(session: session)
        let rootURL = URL(string: "https://\(host)/opds/v2/series")!
        let expectedTitles = (1...childCount).map { String(format: "Series %02d", $0) }

        let run1 = try await adapter.buildLibraryIndex(rootURL: rootURL, sourceID: "komga-par", authHeader: nil)
        let run2 = try await adapter.buildLibraryIndex(rootURL: rootURL, sourceID: "komga-par", authHeader: nil)
        _ = try await adapter.fetchPublicationManifest(
            url: URL(string: "https://\(host)/opds/v2/books/1/manifest")!,
            authHeader: nil
        )

        let stats = concurrencyStats.get()
        #expect(stats.peak > 1)
        #expect(stats.peak <= 6)
        #expect(run1.series.map(\.title) == expectedTitles)
        #expect(run2.series.map(\.title) == expectedTitles)
        #expect(run1.series.map(\.id) == run2.series.map(\.id))
        #expect(run1.volumes.map(\.id) == run2.volumes.map(\.id))

        let policies = observedCachePolicies.get()
        #expect(!policies.isEmpty)
        #expect(policies.allSatisfy { $0 == .reloadIgnoringLocalCacheData })

        // Verify maxFeeds cap is strictly respected during bounded-concurrency crawl.
        requestedPaths.set([])
        let cappedAdapter = OPDSAdapter(session: session, maxFeeds: 5)
        let capped = try await cappedAdapter.buildLibraryIndex(rootURL: rootURL, sourceID: "komga-cap", authHeader: nil)
        #expect(requestedPaths.get().count == 5)
        #expect(capped.series.count == 4)
        #expect(capped.series.map(\.title) == Array(expectedTitles.prefix(4)))

        #expect(capped.gaps == OPDSCrawlGaps(reachedLimit: true))

        // Verify a child feed that answers 401 is left out alone.
        let (unauthSession, unauthHost, unauthCleanup) = makeMockSession { request in
            let url = try #require(request.url)
            if url.path == "/opds/v2/series" {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/opds+json"]
                )!
                return (response, Data(rootJSON.utf8))
            }
            if url.path == "/opds/v2/series/s03" {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 401,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, Data())
            }
            Thread.sleep(forTimeInterval: 0.02)
            let emptyFeed = #"{"metadata":{"title":"Child"},"publications":[]}"#
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/opds+json"]
            )!
            return (response, Data(emptyFeed.utf8))
        }
        defer { unauthCleanup() }

        let unauthAdapter = OPDSAdapter(session: unauthSession)
        let unauth = try await unauthAdapter.buildLibraryIndex(
            rootURL: URL(string: "https://\(unauthHost)/opds/v2/series")!,
            sourceID: "komga-unauth",
            authHeader: nil
        )
        #expect(unauth.feedCount == childCount + 1)
        #expect(unauth.gaps == OPDSCrawlGaps(failedFeeds: 1, failureReason: "The server refused access."))
    }

    // MARK: - What a Crawl Did Not See

    /// The titles and links of a feed. `status` answers with an error instead.
    private struct StubFeed: Sendable {
        var books: [String] = []
        /// The series that a book itself names, by book.
        var seriesNames: [String: String] = [:]
        var links: [(title: String, href: String)] = []
        var next: String?
        var groups = "[]"
        var status = 200
        /// The address that this one redirects to. The rest is then that of the feed there.
        var redirect: String?
        /// The feed as a server sends it, in place of the books and links.
        var text: String?

        var json: String {
            let publications = books.map { id in
                let series = seriesNames[id].map { #","belongsTo":{"series":{"name":"\#($0)"}}"# } ?? ""
                return """
                {"metadata":{"identifier":"\(id)","title":"\(id)"\(series)},"links":[{"rel":"http://opds-spec.org/acquisition",\
                "href":"/files/\(id).cbz","type":"application/x-cbz"}]}
                """
            }
            let navigation = links.map { link in
                #"{"title":"\#(link.title)","href":"\#(link.href)","type":"application/opds+json"}"#
            }
            return """
            {"metadata":{"title":"Feed"},"links":[\(next.map { #"{"rel":"next","href":"\#($0)"}"# } ?? "")],
             "navigation":[\(navigation.joined(separator: ","))],"publications":[\(publications.joined(separator: ","))],
             "groups":\(groups)}
            """
        }
    }

    /// Crawls a catalog made of these feeds, whose root is at "/opds".
    private func crawl(
        _ feeds: [String: StubFeed],
        maxDepth: Int = 8,
        maxPagesPerFeed: Int = 2_000
    ) async throws -> (index: OPDSLibraryIndex, requestCount: Int) {
        let (index, requests) = try await crawl(feeds, maxDepth: maxDepth, maxPagesPerFeed: maxPagesPerFeed) { _, _ in nil }
        return (index, requests.values.map(\.tries).reduce(0, +))
    }

    @Test func testCrawlCountsFeedsThatFail() async throws {
        let (index, _) = try await crawl([
            "/opds": StubFeed(links: [("A", "/a"), ("B", "/b"), ("Missing", "/missing")]),
            "/a": StubFeed(books: ["a1"], next: "/a?page=2"),
            "/a?page=2": StubFeed(status: 500),
            "/b": StubFeed(books: ["b1"]),
        ])
        #expect(index.volumes.map(\.title) == ["a1", "b1"])
        #expect(index.feedCount == 5)
        #expect(index.gaps == OPDSCrawlGaps(failedFeeds: 2, failureReason: "The server answered with error 500."))
        #expect(!index.isComplete)
    }

    @Test func testCrawlReportsTheLimitsItReached() async throws {
        let deep = [
            "/opds": StubFeed(links: [("A", "/a")]),
            "/a": StubFeed(links: [("B", "/b")]),
            "/b": StubFeed(books: ["b1"], next: "/b?page=2"),
            "/b?page=2": StubFeed(books: ["b2"]),
        ]
        let whole = try await crawl(deep).index
        #expect(whole.isComplete)
        #expect(whole.volumes.count == 2)

        let shallow = try await crawl(deep, maxDepth: 1).index
        #expect(shallow.gaps == OPDSCrawlGaps(reachedLimit: true))
        let short = try await crawl(deep, maxPagesPerFeed: 1).index
        #expect(short.volumes.count == 1)
        #expect(short.gaps == OPDSCrawlGaps(reachedLimit: true))

        // A server that the crawl did not get to is one that the catalog leads to.
        let linked = try #require(URL(string: "https://linked.local/opds"))
        let links = ["/opds": StubFeed(links: [("A", "/a")]), "/a": StubFeed(links: [("Linked", linked.absoluteString)])]
        let unread = try await crawl(links, maxDepth: 1).index
        #expect(try unread.servers.contains(#require(WebOrigin(linked))))

        // The list that was too deep is also in reach of another one.
        var shortcut = deep
        shortcut["/opds"] = StubFeed(links: [("A", "/a"), ("B too", "/c")])
        shortcut["/a"] = StubFeed(links: [("B", "/b")])
        shortcut["/c"] = StubFeed(links: [("B", "/b")])
        #expect(try await crawl(shortcut, maxDepth: 2).index.isComplete)
    }

    @Test func testCrawlKnowsTheAddressARedirectLedTo() async throws {
        let requestCount = LockedBox(0)
        let (session, host, cleanup) = makeMockSession { request in
            requestCount.modify { $0 += 1 }
            let url = try #require(URL(string: "/opds/v2", relativeTo: request.url)).absoluteURL
            let json = """
            {"metadata":{"title":"Home"},"navigation":[{"title":"Home","rel":"start","href":"/opds/v2"},
             {"title":"All","href":"/opds/v2"}],"publications":[{"metadata":{"identifier":"a","title":"a"}}]}
            """
            let headers = ["Content-Type": "application/opds+json"]
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, Data(json.utf8))
        }
        defer { cleanup() }
        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil
        )
        #expect(index.isComplete)
        #expect(index.volumes.count == 1)
        #expect(requestCount.get() == 1)
    }

    @Test func testCrawlOfAnEndlessCatalogEnds() async throws {
        let count = LockedBox(0)
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let number = count.get()
            count.modify { $0 += 1 }
            let feed = StubFeed(books: ["b\(number)"], links: [("More", "/more/\(number)")], next: "/next/\(number)")
            let headers = ["Content-Type": "application/opds+json"]
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
            return (response, Data(feed.json.utf8))
        }
        defer { cleanup() }
        let adapter = OPDSAdapter(session: session, maxFeeds: 60, maxPagesPerFeed: 10)
        let index = try await adapter.buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil
        )
        #expect(count.get() == 60)
        #expect(index.gaps == OPDSCrawlGaps(reachedLimit: true))
    }

    @Test func testCrawlKnowsTheListsItPassedOver() async throws {
        func root(_ others: String...) -> [String: StubFeed] {
            [
                "/opds": StubFeed(links: [("All Series", "/series")] + others.map { ($0, "/lists/x") }),
                "/series": StubFeed(links: [("A", "/a")]),
                "/a": StubFeed(books: ["a1"]),
            ]
        }
        for shelf in [
            "On Deck", "All Collections", "Want to Read", "Libraries (by work)", "Latest books",
            "Library Books - All", "Library Books - Latest", "Library Series",
        ] {
            let (index, requestCount) = try await crawl(root(shelf))
            #expect(index.isComplete, "\(shelf)")
            #expect(requestCount == 3, "\(shelf)")
        }
        var novels = root("Novels")
        #expect(try await crawl(novels).index.gaps.failedFeeds == 1)
        novels["/lists/x"] = StubFeed(books: ["n1"])
        let (index, requestCount) = try await crawl(novels)
        #expect(index.isComplete)
        #expect(requestCount == 4)
        #expect(index.volumes.map(\.title) == ["a1", "n1"])
        #expect(index.series.map(\.title) == ["A", "n1"])
    }

    @Test func testCrawlKnowsThatAGroupShowsOnlyItsFirstEntries() async throws {
        func group(
            _ title: String, total: Int?, links: String = #"{"rel":"self","href":"/comics"}"#, beside: String? = nil
        ) -> [String: StubFeed] {
            let count = total.map { #","numberOfItems":\#($0)"# } ?? ""
            return [
                "/opds": StubFeed(links: beside.map { [($0, "/a")] } ?? [], groups: """
                [{"metadata":{"title":"\(title)"\(count)},"links":[\(links)],
                  "publications":[{"metadata":{"identifier":"g1","title":"g1"}}]}]
                """),
                "/comics": StubFeed(books: ["g1", "g2"]),
                "/a": StubFeed(books: ["g1"]),
            ]
        }
        for total in [500, nil] {
            let (index, requestCount) = try await crawl(group("Comics", total: total))
            #expect(index.isComplete)
            #expect(index.volumes.map(\.title) == ["g1", "g2"])
            #expect(requestCount == 2)
        }
        #expect(try await crawl(group("Comics", total: 1)).requestCount == 1)
        // Such a group repeats the other lists, when there are any.
        #expect(try await crawl(group("Latest Books", total: 500)).requestCount == 2)
        for hub in ["All Series", "A"] {
            let (index, requestCount) = try await crawl(group("Latest Books", total: 500, beside: hub))
            #expect(index.isComplete)
            #expect(requestCount == 2)
        }
        let templated = #"{"rel":"self","href":"/comics{?page}","templated":true}"#
        for links in ["", templated] {
            #expect(try await crawl(group("Comics", total: 500, links: links)).index.gaps == OPDSCrawlGaps(passedOverLists: true))
            #expect(try await crawl(group("Comics", total: 1, links: links)).index.isComplete)
        }
    }

    @Test func testCrawlWaitsForAServerThatLimitsItsRequests() async throws {
        let served = LockedBox(0)
        let refusals = LockedBox<[Date]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            var isRefused = false
            refusals.modify { refusals in
                let openAgain = refusals.first.map { $0.addingTimeInterval(0.9) } ?? .distantFuture
                isRefused = served.get() >= 10 && Date() < openAgain
                if isRefused {
                    refusals.append(Date())
                } else {
                    served.modify { $0 += 1 }
                }
            }
            if isRefused {
                let headers = ["Retry-After": "1"]
                return (HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: headers)!, Data())
            }
            let feed = url.path == "/opds"
                ? StubFeed(links: (1...60).map { ("S\($0)", "/s/\($0)") })
                : StubFeed(books: [url.lastPathComponent])
            let headers = ["Content-Type": "application/opds+json"]
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
            return (response, Data(feed.json.utf8))
        }
        defer { cleanup() }
        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil
        )
        #expect(index.isComplete)
        #expect(index.volumes.count == 60)
        // Only those that were on their way when the first one was refused.
        #expect((1...6).contains(refusals.get().count))
    }

    @Test(arguments: [
        ("0", 0.0), ("12", 12), (" 7 ", 7), ("60", 60), ("3600", 60), (String(repeating: "9", count: 40), 60),
        ("Thu, 01 Jan 1970 00:16:50 GMT", 10), ("Thu, 01 Jan 1970 00:00:00 GMT", 0), ("Fri, 02 Jan 1970 00:00:00 GMT", 60),
        ("", nil), ("soon", nil), ("-5", nil), ("1.5", nil),
    ])
    func testPauseThatAServerAsksFor(retryAfter: String, seconds: Double?) throws {
        let url = try #require(URL(string: "https://host.local/opds"))
        func pause(status: Int) -> TimeInterval? {
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": retryAfter]
            )!
            return OPDSAdapter.pause(askedForBy: response, now: Date(timeIntervalSince1970: 1000))
        }
        #expect(pause(status: 429) == seconds)
        #expect(pause(status: 503) == seconds)
        #expect(pause(status: 500) == nil)
        #expect(pause(status: 200) == nil)
    }

    @Test func testCancellationEndsTheWaitForABusyServer() async throws {
        let (isRefused, refused) = AsyncStream<Void>.makeStream()
        let (session, host, cleanup) = makeMockSession { request in
            refused.yield()
            let headers = ["Retry-After": "30"]
            return (HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: headers)!, Data())
        }
        defer { cleanup() }
        let started = ContinuousClock.now
        let crawl = Task {
            try await OPDSAdapter(session: session).buildLibraryIndex(
                rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil
            )
        }
        for await _ in isRefused { break }
        // Time for the refusal to reach the crawl.
        try await Task.sleep(for: .milliseconds(300))
        crawl.cancel()
        await #expect(throws: CancellationError.self) { try await crawl.value }
        #expect(ContinuousClock.now - started < .seconds(15))
    }

    @Test func testCancellationEndsThePauseBeforeAnotherTry() async throws {
        let requests = LockedBox(0)
        let (isAsked, asked) = AsyncStream<Void>.makeStream()
        let (session, host, cleanup) = makeMockSession { _ in
            requests.modify { $0 += 1 }
            asked.yield()
            throw URLError(.timedOut)
        }
        defer { cleanup() }
        let crawl = Task {
            try await OPDSAdapter(session: session, patience: .standard).buildLibraryIndex(
                rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil
            )
        }
        for await _ in isAsked { break }
        // Time for the failure to reach the crawl, which then pauses for two seconds.
        try await Task.sleep(for: .milliseconds(300))
        let cancelled = ContinuousClock.now
        crawl.cancel()
        await #expect(throws: CancellationError.self) { try await crawl.value }
        #expect(ContinuousClock.now - cancelled < .seconds(1))
        #expect(requests.get() == 1)
    }

    @Test func testCrawlAsksABusyServerOnceMoreAtMost() async throws {
        let attempts = LockedBox<[String: Int]>([:])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            attempts.modify { $0[url.path, default: 0] += 1 }
            if url.path != "/opds" {
                let headers = url.path == "/untold" ? [:] : ["Retry-After": "0"]
                let status = url.path == "/busy" ? 503 : 429
                return (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!, Data())
            }
            let feed = StubFeed(links: [("Busy", "/busy"), ("Limited", "/limited"), ("Untold", "/untold")])
            let headers = ["Content-Type": "application/opds+json"]
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
            return (response, Data(feed.json.utf8))
        }
        defer { cleanup() }
        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil
        )
        #expect(index.gaps == OPDSCrawlGaps(failedFeeds: 3, failureReason: "The server answered with error 503."))
        #expect(attempts.get() == ["/opds": 1, "/busy": 2, "/limited": 2, "/untold": 1])
    }

    @Test func testCrawlWaitsOnceMoreWhenItsSecondTryCameTooEarly() async throws {
        let attempts = LockedBox<[String: Int]>([:])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            attempts.modify { $0[url.path, default: 0] += 1 }
            let attempt = attempts.get()[url.path] ?? 0
            if url.path == "/never" || url.path == "/early" && attempt < 3 {
                let headers = ["Retry-After": "1"]
                return (HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: headers)!, Data())
            }
            let feed = url.path == "/opds"
                ? StubFeed(links: [("Early", "/early"), ("Never", "/never")])
                : StubFeed(books: ["a1"])
            let headers = ["Content-Type": "application/opds+json"]
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
            return (response, Data(feed.json.utf8))
        }
        defer { cleanup() }
        let root = URL(string: "https://\(host)/opds")!
        let index = try await OPDSAdapter(session: session).buildLibraryIndex(rootURL: root, sourceID: "s", authHeader: nil)
        #expect(index.volumes.map(\.title) == ["a1"])
        #expect(index.gaps.failedFeeds == 1)
        #expect(attempts.get() == ["/opds": 1, "/early": 3, "/never": 3])

        // A crawl that has waited as long as it may asks each list once.
        attempts.set([:])
        let impatient = OPDSAdapter(session: session, maxPauseInAll: 0.5)
        let rest = try await impatient.buildLibraryIndex(rootURL: root, sourceID: "s", authHeader: nil)
        #expect(rest.gaps.failedFeeds == 2)
        #expect(attempts.get() == ["/opds": 1, "/early": 1, "/never": 1])
    }

    @Test func testPausesOfACrawlCountOnceAndAreLimitedInAll() throws {
        let origin = WebOrigin(URL(string: "https://host.local")!)
        let start = ContinuousClock.now
        var pauses = CrawlPauses(maxInAll: 100)
        func add(_ seconds: TimeInterval, after: Double) -> Bool {
            pauses.add(seconds, for: origin, at: start + .seconds(after))
        }
        #expect(pauses.end(for: origin) == nil)
        // Two lists that are refused together wait together.
        #expect(add(60, after: 0))
        #expect(add(50, after: 5))
        #expect(pauses.end(for: origin) == start + .seconds(60))
        #expect(add(60, after: 10))
        #expect(pauses.end(for: origin) == start + .seconds(70))
        // 70 of 100 seconds are used, and the time since is not waiting.
        #expect(!add(31, after: 500))
        #expect(pauses.end(for: origin) == start + .seconds(70))
        #expect(add(30, after: 500))
        #expect(add(0, after: 600))
        #expect(!add(1, after: 600))
    }

    @Test func testALinkedServerGetsNoSecondTryAndHoldsUpNoOtherList() async throws {
        let requests = LockedBox<[String: Int]>([:])
        let linkedHost = "linked-\(UUID().uuidString.lowercased()).local"
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            requests.modify { $0[url.path, default: 0] += 1 }
            let feed = url.path == "/opds"
                ? StubFeed(links: [("Busy", "https://\(linkedHost)/busy"), ("Lost", "https://\(linkedHost)/lost")]
                    + (1...20).map { ("S\($0)", "/s/\($0)") } + [("Later", "https://\(linkedHost)/later")])
                : StubFeed(books: [url.path])
            let headers = ["Content-Type": "application/opds+json"]
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
            return (response, Data(feed.json.utf8))
        }
        defer { cleanup() }
        OPDSMockURLProtocol.register(host: linkedHost) { request in
            let url = try #require(request.url)
            requests.modify { $0[url.path, default: 0] += 1 }
            if url.path == "/lost" { throw URLError(.networkConnectionLost) }
            let headers = ["Retry-After": "20"]
            return (HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: headers)!, Data())
        }
        defer { OPDSMockURLProtocol.unregister(host: linkedHost) }
        let started = ContinuousClock.now
        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil
        )
        #expect(ContinuousClock.now - started < .seconds(15))
        #expect(index.volumes.count == 20)
        #expect(index.gaps.failedFeeds == 3)
        #expect(requests.get().allSatisfy { $0.value == 1 })
    }

    @Test func testWhichFailuresAreLostConnections() {
        for code in [URLError.Code.networkConnectionLost, .timedOut, .notConnectedToInternet] {
            #expect(OPDSCrawlGaps.isLostConnection(URLError(code)))
            #expect(OPDSCrawlGaps.isLostConnection(URLError(code), isLinkedServer: true))
        }
        for code in [URLError.Code.cannotFindHost, .cannotConnectToHost] {
            #expect(OPDSCrawlGaps.isLostConnection(URLError(code)))
            #expect(!OPDSCrawlGaps.isLostConnection(URLError(code), isLinkedServer: true))
        }
        for error in [URLError(.httpTooManyRedirects), OPDSError.unauthorized, OPDSError.httpStatus(503, "")] as [any Error] {
            #expect(!OPDSCrawlGaps.isLostConnection(error))
        }
        func caused(by error: any Error) -> NSError {
            NSError(domain: "kCFErrorDomainCFNetwork", code: 1, userInfo: [NSUnderlyingErrorKey: error])
        }
        for code in [POSIXError.Code.ECONNABORTED, .ECONNRESET, .ENOTCONN, .ETIMEDOUT] {
            for error in [POSIXError(code), caused(by: POSIXError(code)), caused(by: caused(by: POSIXError(code)))] as [any Error] {
                #expect(OPDSCrawlGaps.isLostConnection(error))
                #expect(OPDSCrawlGaps.isLostConnection(error, isLinkedServer: true))
            }
            // What the system says of the request decides, and not the cause.
            let isGone = URLError(.cannotConnectToHost, userInfo: [NSUnderlyingErrorKey: POSIXError(code)])
            #expect(OPDSCrawlGaps.isLostConnection(isGone))
            #expect(!OPDSCrawlGaps.isLostConnection(isGone, isLinkedServer: true))
        }
        let sameNumber = NSError(domain: NSCocoaErrorDomain, code: Int(POSIXError.Code.ECONNABORTED.rawValue))
        for error in [POSIXError(.ENOENT), caused(by: POSIXError(.ENOENT)), sameNumber] as [any Error] {
            #expect(!OPDSCrawlGaps.isLostConnection(error))
        }
    }

    /// The system can tell a connection that it dropped as the error of a socket.
    @Test func testADroppedSocketCountsAsNoAnswer() async throws {
        let (once, requests) = try await crawl(Self.catalog(ofSeries: 2)) { path, requests in
            path == "/s/1" && requests[path]!.tries == 1 ? .droppedSocket : nil
        }
        #expect(once.isComplete)
        #expect(requests["/s/1"]?.tries == 2)

        let (silent, asked) = try await crawl(Self.catalog(ofSeries: 40)) { path, _ in path == "/opds" ? nil : .droppedSocket }
        #expect(silent.gaps.failedFeeds == 40)
        #expect(asked.count <= 1 + 17)
    }

    @Test(arguments: [
        ("/opds/books", CatalogList.allBooks), ("/opds/Books/", .allBooks), ("/opds/navcatalog/4f7469746c65", .allBooks),
        ("/opds/navcatalog/4e736572696573", .allSeries), ("/opds/navcatalog/4F6E6577657374", .selection),
        ("/opds/navcatalog/4e617574686f7273", .selection), ("/opds/navcatalog/4e2367656e7265", .selection),
        ("/opds/author", .selection), ("/opds/language/", .selection), ("/tags", .selection),
        ("/opds/navcatalog", nil), ("/opds/navcatalog/4", nil), ("/opds/navcatalog/books", nil), ("/opds/author/1", nil),
        ("/opds/series", nil), ("/series/hot", nil), ("/series/books", nil), ("/hot", .selection), ("/", nil), ("", nil),
        ("/series/12/Hot", nil), ("/series/letter/H/12/New", nil), ("/opds/v1.2/works/hot", nil),
        ("/opds/v1.2/works/books", nil), ("/opds/v1.2/libraries/1/works", .allBooks),
        ("/shelves", .selection), ("/magic-shelves", .selection), ("/opds/shelf/", .selection), ("/identifiers", .selection),
        ("/custom/1", .selection), ("/custom/1/5", nil), ("/custom", nil), ("/series/custom/1", nil),
        ("/authors.xml", .selection), ("/Books.atom", .allBooks), ("/series/hot.xml", nil), ("/all.xml", nil),
    ])
    func testListKnownByItsAddress(path: String, expected: CatalogList?) throws {
        let url = try #require(URL(string: "https://host.local\(path)?library_id=L"))
        #expect(CatalogList(at: url) == expected)
    }

    @Test func testNavigationEntryKeepsItsDateAsText() throws {
        let link = try navigationLink("<updated> 2026-03-04T05:06:07.123456789+09:00 </updated>")
        #expect(link.updated == "2026-03-04T05:06:07.123456789+09:00")
        #expect(try navigationLink("").updated == nil)
    }

    @Test(arguments: [
        ("", #" thr:count="12""#, 12), ("<content>3 books</content>", #" thr:count="12""#, 12),
        ("", #" t:count="12""#, 12), ("<content>3 books</content>", "", 3), ("<content>3 livres</content>", "", 3),
        ("<content>Volumes 1 to 3</content>", "", nil), ("<summary>3 books</summary>", "", nil),
        ("", #" pse:count="12""#, nil), ("", "", nil),
        (#"<content type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml"><p>3 books</p></div></content>"#, "", 3),
        ("<content>3 <b>books</b> in all</content>", "", 3), ("<content>Volume <b>1</b> to 3</content>", "", nil),
        ("<content><ul><li>Volume 1</li><li>2 books</li></ul></content>", "", nil),
    ] as [(String, String, Int?)])
    func testListedCount(entry: String, attributes: String, expected: Int?) throws {
        #expect(try navigationLink(entry, linkAttributes: attributes).listedCount == expected)
    }

    /// The text of the elements in it counts for the number of books alone.
    @Test(arguments: [
        ("<content>One & all</content>".replacingOccurrences(of: "&", with: "&amp;"), "One & all"),
        ("<content>One <b>two</b> three</content>", "three"), ("<content><p>One</p><p>two</p></content>", nil),
    ] as [(String, String?)])
    func testSummaryFromContentIsItsOwnLastText(entry: String, expected: String?) throws {
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom"><entry><title>B</title><id>b</id>\(entry)
          <link rel="http://opds-spec.org/acquisition" href="/b.epub" type="application/epub+zip"/></entry></feed>
        """
        let feed = try OPDS1Parser().parse(data: Data(xml.utf8), baseURL: URL(string: "https://host.local/opds")!)
        #expect(try #require(feed.publications.first).summary == expected)
    }

    private func navigationLink(_ entry: String, linkAttributes: String = "") throws -> OPDSLink {
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:thr="http://purl.org/syndication/thread/1.0"
          xmlns:t="http://purl.org/syndication/thread/1.0" xmlns:pse="http://vaemendis.net/opds-pse/ns">
          <entry><title>S</title>\(entry)<link rel="subsection" href="/s" type="application/atom+xml"\(linkAttributes)/></entry>
        </feed>
        """
        let feed = try OPDS1Parser().parse(data: Data(xml.utf8), baseURL: URL(string: "https://host.local/opds")!)
        return try #require(feed.navigation.first)
    }

    @Test(arguments: [
        ("/opds/new", true), ("/opds/v1.2/books/latest", true), ("/opds/books/recently-added", true),
        ("/opds/navcatalog/4f6e6577657374", true), ("/opds/v1.2/series/latest", false), ("/series/new", false),
        ("/opds/hot", false), ("/opds/navcatalog/4f7469746c65", false),
    ])
    func testNewestBooks(path: String, expected: Bool) throws {
        let url = try #require(URL(string: "https://host.local\(path)?library_id=L"))
        #expect(CatalogList.isNewestBooks(OPDSLink(href: url)) == expected)
        let marked = OPDSLink(href: url, rels: ["http://opds-spec.org/sort/new"])
        #expect(CatalogList.isNewestBooks(marked))
    }

    @Test(arguments: [
        ("/letter", false), ("/letter.xml", false), ("/letter/a", false),
        ("/series/letter/a", true), ("/series/letter/a.xml", true),
        ("/opds/series", true), ("/opds/works", true), ("/opds/books", false),
    ])
    func testHoldsSeries(path: String, expected: Bool) throws {
        let url = try #require(URL(string: "https://host.local\(path)"))
        #expect(CatalogList.holdsSeries(at: url) == expected)
    }

    @Test(arguments: [false, true])
    func testCrawlGivesUpOnAServerThatStopsAnsweringAndGoesOnWithTheOthers(refusesTheSignIn: Bool) async throws {
        let requests = LockedBox<[String]>([])
        let deadHost = "dead-\(UUID().uuidString.lowercased()).local"
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            requests.modify { $0.append(url.path) }
            let feed: StubFeed
            switch url.path {
            case "/opds":
                feed = StubFeed(links: (0..<40).map { ("Dead \($0)", "https://\(deadHost)/\($0)") }
                    + (0..<40).map { ("Live \($0)", "/live/\($0)") })
            case let path where path.hasPrefix("/live/"):
                feed = StubFeed(books: [path])
            default:
                throw URLError(.timedOut)
            }
            let headers = ["Content-Type": "application/opds+json"]
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
            return (response, Data(feed.json.utf8))
        }
        defer { cleanup() }
        OPDSMockURLProtocol.register(host: deadHost) { request in
            requests.modify { $0.append("dead") }
            guard refusesTheSignIn, let url = request.url else { throw URLError(.timedOut) }
            return (HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { OPDSMockURLProtocol.unregister(host: deadHost) }

        let root = URL(string: "https://\(host)/opds")!
        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: root, sourceID: "s", authHeader: SourceAuthorization(headerValue: "Basic cmVhZGVyOmh1bnRlcjI=", sourceURL: root)
        )
        #expect(index.volumes.count == 40)
        #expect(index.gaps.failedFeeds == 40)
        #expect(index.gaps.failureReason?.contains(deadHost) == true)
        #expect(index.servers == Set([root, URL(string: "https://\(deadHost)")!].compactMap(WebOrigin.init)))
        #expect((12...17).contains(requests.get().filter { $0 == "dead" }.count))
    }

    @Test func testCrawlAsksAgainWhenAConnectionIsLost() async throws {
        let attempts = LockedBox<[String: Int]>([:])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            var attempt = 0
            attempts.modify {
                $0[url.path, default: 0] += 1
                attempt = $0[url.path, default: 0]
            }
            if url.path == "/lost" || attempt < (url.path == "/opds" ? 3 : 2) {
                throw URLError(.networkConnectionLost)
            }
            let feed = url.path == "/opds"
                ? StubFeed(links: [("A", "/a"), ("Lost", "/lost")])
                : StubFeed(books: ["a1"])
            let headers = ["Content-Type": "application/opds+json"]
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
            return (response, Data(feed.json.utf8))
        }
        defer { cleanup() }
        let index = try await OPDSAdapter(session: session, patience: .withoutPauses).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil
        )
        #expect(index.volumes.map(\.title) == ["a1"])
        #expect(index.gaps.failedFeeds == 1)
        #expect(attempts.get() == ["/opds": 3, "/a": 2, "/lost": 4])
    }

    @Test func testARequestWithoutAnAnswerIsAskedAgain() async throws {
        let limits = LockedBox<[String: [TimeInterval]]>([:])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let path = url.path + (url.query.map { "?\($0)" } ?? "")
            var attempt = 0
            limits.modify {
                $0[path, default: []].append(request.timeoutInterval)
                attempt = $0[path, default: []].count
            }
            if attempt < (path == "/a" ? 2 : 3) { throw URLError(.timedOut) }
            let feed: StubFeed
            switch path {
            case "/opds": feed = StubFeed(links: [("A", "/a"), ("Libraries", "/libraries")], next: "/opds?page=2")
            case "/a": feed = StubFeed(books: ["a1"])
            default: feed = StubFeed()
            }
            let headers = ["Content-Type": "application/opds+json"]
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
            return (response, Data(feed.json.utf8))
        }
        defer { cleanup() }
        let index = try await OPDSAdapter(session: session, patience: .withoutPauses).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil
        )
        #expect(index.isComplete)
        #expect(limits.get() == [
            "/opds": [12, 30, 30], "/opds?page=2": [12, 30, 30], "/libraries": [12, 30, 30], "/a": [12, 30],
        ])
    }

    @Test func testOneSlowRequestLeavesNoGap() async throws {
        let attempts = LockedBox<[String: Int]>([:])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            var attempt = 0
            attempts.modify {
                $0[url.path, default: 0] += 1
                attempt = $0[url.path, default: 0]
            }
            if attempt == 1 { throw URLError(.timedOut) }
            let feed = url.path == "/opds" ? StubFeed(links: [("A", "/a")]) : StubFeed(books: ["a1"])
            let headers = ["Content-Type": "application/opds+json"]
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
            return (response, Data(feed.json.utf8))
        }
        defer { cleanup() }
        let index = try await OPDSAdapter(session: session, patience: .withoutPauses).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil
        )
        #expect(index.isComplete)
        #expect(index.volumes.count == 1)
    }

    @Test(arguments: [401, 404, 500, 503])
    func testAnAnswerIsBelieved(status: Int) async throws {
        let attempts = LockedBox<[String: Int]>([:])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            attempts.modify { $0[url.path, default: 0] += 1 }
            let code = url.path == "/opds" ? 200 : status
            let headers = ["Content-Type": "application/opds+json"]
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: headers)!
            return (response, Data(StubFeed(links: [("A", "/a")]).json.utf8))
        }
        defer { cleanup() }
        let index = try await OPDSAdapter(session: session, patience: .withoutPauses).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil
        )
        #expect(index.gaps.failedFeeds == 1)
        #expect(attempts.get()["/a"] == 1)
    }

    @Test func testAfterSixListsWithoutAnAnswerTheNextGetOneTry() async throws {
        let attempts = LockedBox<[String: Int]>([:])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            guard url.path == "/opds" else {
                attempts.modify { $0[url.path, default: 0] += 1 }
                throw URLError(.timedOut)
            }
            let headers = ["Content-Type": "application/opds+json"]
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
            return (response, Data(StubFeed(links: (0..<40).map { ("S\($0)", "/s/\($0)") }).json.utf8))
        }
        defer { cleanup() }
        let index = try await OPDSAdapter(session: session, patience: .withoutPauses).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil
        )
        #expect(index.gaps.failedFeeds == 40)
        #expect(attempts.get().count <= 17)
        #expect(attempts.get().values.contains(1))
        #expect(attempts.get().values.contains(2))
    }

    /// A try that got no answer uses up no wait that the server asked for, and the other way round.
    @Test(arguments: [[true, false], [false, true]])
    func testTriesWithoutAnAnswerAndAskedWaitsAreCountedApart(isBusy: [Bool]) async throws {
        let limits = LockedBox<[TimeInterval]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            var headers = ["Content-Type": "application/opds+json"]
            var status = 200
            if url.path == "/a" {
                var attempt = 0
                limits.modify {
                    $0.append(request.timeoutInterval)
                    attempt = $0.count
                }
                if attempt <= isBusy.count {
                    guard isBusy[attempt - 1] else { throw URLError(.timedOut) }
                    headers["Retry-After"] = "0"
                    status = 429
                }
            }
            let feed = url.path == "/opds" ? StubFeed(links: [("A", "/a")]) : StubFeed(books: ["a1"])
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
            return (response, Data(feed.json.utf8))
        }
        defer { cleanup() }
        let index = try await OPDSAdapter(session: session, patience: .withoutPauses).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil
        )
        #expect(index.isComplete)
        #expect(limits.get() == [12, 30, 30])
    }

    @Test func testPauses() {
        let standard = OPDSCrawlPatience.standard
        #expect(standard.pauses(isNeeded: true, unansweredInARow: 5) == [.seconds(2), .seconds(5)])
        #expect(standard.pauses(isNeeded: false, unansweredInARow: 5) == [.seconds(1)])
        #expect(standard.pauses(isNeeded: true, unansweredInARow: 6).isEmpty)
        #expect(standard.pauses(isNeeded: false, unansweredInARow: 6).isEmpty)
        #expect(OPDSCrawlPatience.waitForTheNetwork == .seconds(15))
    }

    // MARK: - Lists That Are Read Again

    /// How often a crawl asked for a list.
    private struct RequestCount: Sendable {
        var tries = 0
        /// In its place, and once more in each round that reads lists again. Only the first try of a read has
        /// the shorter time limit.
        var reads = 0
    }

    private enum StubFailure {
        case noAnswer
        /// What a server that is gone gives.
        case noServer
        /// What every request gets while the device has no network.
        case noNetwork
        /// The system drops the connection, and tells it as the error of a socket.
        case droppedSocket
        /// The server asks for a pause of so many seconds.
        case busy(seconds: Int)
        case status(Int)
    }

    /// Crawls a catalog made of these feeds, whose root is at "/opds" and in which "<host>" stands for its host.
    /// "<linked>" stands for the host of a linked server, which has the same feeds.
    /// "<request>" stands for how often the feed was asked for, this time included.
    /// `failure` says how a request for a list fails, from all requests up to and including this one.
    private func crawl(
        _ feeds: [String: StubFeed],
        maxDepth: Int = 8,
        maxFeeds: Int = 20_000,
        maxPagesPerFeed: Int = 2_000,
        patience: OPDSCrawlPatience = .withoutPauses,
        awaitForeground: @escaping @Sendable () async throws -> Int = { 0 },
        reportProgress: @escaping @Sendable (OPDSCrawlProgress) -> Void = { _ in },
        listsRead: @escaping @Sendable (Int) -> Void = { _ in },
        seriesFinished: (@Sendable (OPDSFinishedSeries) -> Void)? = nil,
        rootPath: String = "/opds",
        signsIn: Bool = false,
        host: String = newHost(),
        reading: OPDSReadingPlan = .everything,
        libraryToReadFirst: @escaping @Sendable () async -> String? = { nil },
        failure: @escaping @Sendable (_ path: String, _ requests: [String: RequestCount]) -> StubFailure?
    ) async throws -> (index: OPDSLibraryIndex, requests: [String: RequestCount]) {
        let requests = LockedBox<[String: RequestCount]>([:])
        let linkedHost = "linked-\(UUID().uuidString.lowercased()).local"
        let answer: OPDSMockURLProtocol.Handler = { request in
            let url = try #require(request.url)
            let path = url.path + (url.query.map { "?\($0)" } ?? "")
            var soFar: [String: RequestCount] = [:]
            requests.modify {
                $0[path, default: RequestCount()].tries += 1
                if request.timeoutInterval == OPDSAdapter.defaultMetadataTimeout {
                    $0[path, default: RequestCount()].reads += 1
                }
                soFar = $0
            }
            var feed = feeds[path] ?? StubFeed(status: 404)
            var headers = ["Content-Type": "application/opds+json"]
            switch failure(path, soFar) {
            case .noAnswer: throw URLError(.timedOut)
            case .noServer: throw URLError(.cannotFindHost)
            case .noNetwork: throw URLError(.notConnectedToInternet)
            case .droppedSocket: throw POSIXError(.ECONNABORTED)
            case .busy(let seconds):
                feed.status = 429
                headers["Retry-After"] = String(seconds)
            case .status(let status): feed.status = status
            case nil: break
            }
            var address = url
            if let redirect = feed.redirect {
                address = try #require(URL(string: redirect, relativeTo: url)).absoluteURL
                feed = feeds[redirect] ?? StubFeed(status: 404)
            }
            if feed.text?.hasPrefix("<") == true { headers["Content-Type"] = "application/atom+xml" }
            let body = (feed.text ?? feed.json).replacingOccurrences(of: "<host>", with: url.host ?? "")
                .replacingOccurrences(of: "<linked>", with: linkedHost)
                .replacingOccurrences(of: "<request>", with: String(soFar[path]?.tries ?? 0))
            let response = HTTPURLResponse(url: address, statusCode: feed.status, httpVersion: nil, headerFields: headers)!
            return (response, Data(body.utf8))
        }
        let (session, _, cleanup) = makeMockSession(host: host, handler: answer)
        defer { cleanup() }
        OPDSMockURLProtocol.register(host: linkedHost, handler: answer)
        defer { OPDSMockURLProtocol.unregister(host: linkedHost) }
        let adapter = OPDSAdapter(
            session: session, maxDepth: maxDepth, maxFeeds: maxFeeds, maxPagesPerFeed: maxPagesPerFeed, patience: patience
        )
        let root = URL(string: "https://\(host)\(rootPath)")!
        let index = try await adapter.buildLibraryIndex(
            rootURL: root,
            sourceID: "s",
            authHeader: signsIn ? SourceAuthorization(headerValue: "Basic cmVhZGVyOmh1bnRlcjI=", sourceURL: root) : nil,
            reading: reading,
            awaitForeground: awaitForeground,
            reportProgress: reportProgress,
            listsRead: listsRead,
            seriesFinished: seriesFinished,
            libraryToReadFirst: libraryToReadFirst
        )
        return (index, requests.get())
    }

    /// What a crawl says that missed nothing, and read a list late.
    private static let readLate = OPDSCrawlGaps(readOutOfTurn: true)

    /// The titles of the volumes by that of their series.
    private func titles(in index: OPDSLibraryIndex) -> [String: Set<String>] {
        let series = Dictionary(uniqueKeysWithValues: index.series.map { ($0.id, $0.title) })
        return Dictionary(grouping: index.volumes) { series[$0.seriesID] ?? "" }.mapValues { Set($0.map(\.title)) }
    }

    /// A catalog of series "S1", "S2" and so on, each with one book.
    private static func catalog(ofSeries count: Int) -> [String: StubFeed] {
        var feeds = ["/opds": StubFeed(links: (1...count).map { ("S\($0)", "/s/\($0)") })]
        for number in 1...count {
            feeds["/s/\(number)"] = StubFeed(books: ["b\(number)"])
        }
        return feeds
    }

    /// The fifth and later lists of `catalog(ofSeries:)`, which fail together.
    ///
    /// An answer that came after one of them had failed would start the count of failures in a row anew. Six lists
    /// are asked for at once, so the tenth is asked for only when the first four answers are counted, and the
    /// fifth to the ninth wait for that.
    private final class FromTheFifthOn: @unchecked Sendable {
        private let condition = NSCondition()
        private var isTenthAskedFor = false

        func contains(_ path: String) -> Bool {
            guard path.hasPrefix("/s/"), let number = Int(path.dropFirst(3)), number >= 5 else { return false }
            condition.lock()
            defer { condition.unlock() }
            if number >= 10 {
                isTenthAskedFor = true
                condition.broadcast()
            }
            // The limit is for a crawl that never asks for the tenth, which would hang the test.
            let deadline = Date(timeIntervalSinceNow: 10)
            while !isTenthAskedFor, condition.wait(until: deadline) {}
            return true
        }
    }

    /// The crawl must not count as complete then, because that would move and remove books by what it found.
    @Test func testAListReadLateHidesNothingButLeavesTheCrawlIncomplete() {
        func isComplete(_ gaps: OPDSCrawlGaps) -> Bool {
            OPDSLibraryIndex(series: [], volumes: [], editions: [], feedCount: 1, gaps: gaps).isComplete
        }
        #expect(isComplete(OPDSCrawlGaps()))
        #expect(OPDSCrawlGaps().hidesNothing)
        #expect(!isComplete(Self.readLate))
        #expect(Self.readLate.hidesNothing)
        #expect(!OPDSCrawlGaps(failedFeeds: 1, readOutOfTurn: true).hidesNothing)
        #expect(!OPDSCrawlGaps(reachedLimit: true).hidesNothing)
    }

    /// Read again after the main lists, and once more after the lists set aside.
    @Test(arguments: ["/s/2", "/s/2/part"], [1, 2])
    func testAListWithoutAnAnswerIsReadAgain(lost: String, reads: Int) async throws {
        let feeds = [
            "/opds": StubFeed(links: [("Series", "/series"), ("More", "/more")]),
            "/series": StubFeed(links: [("One", "/s/1"), ("Two", "/s/2"), ("Three", "/s/3")]),
            "/s/1": StubFeed(books: ["b1"]),
            "/s/2": StubFeed(books: ["b2"], links: [("", "/s/2/part")]),
            "/s/2/part": StubFeed(books: ["b2 part"]),
            "/s/3": StubFeed(books: ["b3"]),
            // Set aside, and with other names for the same books.
            "/more": StubFeed(books: ["b2", "b2 part"], links: [("Elsewhere", "/elsewhere")]),
            "/elsewhere": StubFeed(books: ["b2", "b2 part"]),
        ]
        let (index, requests) = try await crawl(feeds) { path, requests in
            path == lost && requests[path]!.reads <= reads ? .noAnswer : nil
        }
        #expect(index.gaps == Self.readLate)
        #expect(!index.isComplete)
        // Read last, its books can be in the series that a list set aside has named.
        if reads == 1 {
            #expect(titles(in: index) == ["One": ["b1"], "Two": ["b2", "b2 part"], "Three": ["b3"]])
        }
        #expect(Set(index.volumes.map(\.title)) == ["b1", "b2", "b2 part", "b3"])
        #expect(requests[lost]?.tries == 2 * reads + 1)
        // The wait until the next refresh follows from this, and is not longer because a list came late.
        #expect(index.feedCount == feeds.count)
    }

    @Test(arguments: [("Series", "/series"), ("Works", "/works")])
    func testANextPageWithoutAnAnswerIsReadAgain(title: String, address: String) async throws {
        let feeds = [
            "/opds": StubFeed(links: [(title, address)]),
            address: StubFeed(links: [("One", "/s/1"), ("Two", "/s/2")], next: "/next/2"),
            // Only in a list of series is one of this name a series.
            "/next/2": StubFeed(links: [("Books", "/s/3")], next: "/next/3"),
            "/next/3": StubFeed(links: [("Four", "/s/4")]),
            "/s/1": StubFeed(books: ["b1"], next: "/s/1?page=2"),
            "/s/1?page=2": StubFeed(books: ["b1 later"], next: "/s/1?page=3"),
            "/s/1?page=3": StubFeed(books: ["b1 last"]),
            "/s/2": StubFeed(books: ["b2"]), "/s/3": StubFeed(books: ["b3"]), "/s/4": StubFeed(books: ["b4"]),
        ]
        let whole = try await crawl(feeds) { _, _ in nil }.index
        let (index, requests) = try await crawl(feeds) { path, requests in
            ["/next/2", "/s/1?page=2"].contains(path) && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(index.gaps == Self.readLate)
        #expect(titles(in: index) == [
            "One": ["b1", "b1 later", "b1 last"], "Two": ["b2"], "Books": ["b3"], "Four": ["b4"],
        ])
        #expect(titles(in: index) == titles(in: whole))
        #expect(Set(index.volumes.map(\.id)) == Set(whole.volumes.map(\.id)))
        #expect(requests["/next/2"]?.tries == 4)
        #expect(requests["/s/1?page=2"]?.tries == 4)
    }

    /// What is on the pages behind it depends on a page, so it gets three tries each time that it is read.
    @Test func testANextPageThatIsReadAgainGetsThreeTries() async throws {
        let feeds = [
            "/opds": StubFeed(links: [("One", "/s/1")]),
            "/s/1": StubFeed(books: ["b1"], next: "/s/1?page=2"),
            "/s/1?page=2": StubFeed(books: ["b2"], next: "/s/1?page=3"),
            "/s/1?page=3": StubFeed(books: ["b3"]),
        ]
        let (index, requests) = try await crawl(feeds) { path, requests in
            path == "/s/1?page=2" && requests[path]!.tries <= 5 ? .noAnswer : nil
        }
        #expect(index.gaps == Self.readLate)
        #expect(requests["/s/1?page=2"]?.tries == 6)
        #expect(titles(in: index) == ["One": ["b1", "b2", "b3"]])
    }

    /// The other pages of a list can tell whether there are libraries, and which link is a series. A group can go on
    /// on the next page, also in a list of series.
    @Test(arguments: ["/opds?page=2", "/shop?page=2", "/series?page=2"])
    func testAPageThatIsJudgedWithTheOthersIsNotReadAgain(lost: String) async throws {
        func group(_ title: String, _ address: String) -> String {
            #"[{"metadata":{"title":"More","numberOfItems":2},"navigation":[{"title":"\#(title)","href":"\#(address)"}]}]"#
        }
        let feeds = [
            "/opds": StubFeed(links: [("Shop", "/shop")], next: "/opds?page=2"),
            "/opds?page=2": StubFeed(links: [("Libraries", "/libraries")]),
            "/libraries": StubFeed(links: [("Manga", "/libraries/a")]),
            "/libraries/a": StubFeed(books: ["a1"]),
            "/shop": StubFeed(links: [("All series", "/series")], next: "/shop?page=2"),
            "/shop?page=2": StubFeed(links: [("Staff picks", "/staff")]),
            "/staff": StubFeed(books: ["b1", "b4"]),
            "/series": StubFeed(links: [("One", "/s/1")], next: "/series?page=2", groups: group("Two", "/s/2")),
            "/series?page=2": StubFeed(groups: group("Three", "/s/3")),
            "/s/1": StubFeed(books: ["b1"]), "/s/2": StubFeed(books: ["b2"]), "/s/3": StubFeed(books: ["b3"]),
        ]
        let whole = try await crawl(feeds) { _, _ in nil }.index
        #expect(whole.isComplete)
        #expect(whole.libraries.count == 1)
        #expect(titles(in: whole) == ["a1": ["a1"], "One": ["b1"], "Two": ["b2"], "Three": ["b3"], "b4": ["b4"]])
        let (index, requests) = try await crawl(feeds) { path, requests in
            path == lost && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(requests[lost]?.tries == 3)
        #expect(!index.isComplete)
        #expect(index.gaps.failedFeeds == 1)
        // Without the page behind it, the group on the first one shows only one of its two entries.
        #expect(index.gaps.passedOverLists == (lost == "/series?page=2"))
        #expect(titles(in: index)["Staff picks"] == nil)
    }

    /// The lists beside the libraries are chosen from all pages of the first one, and how all else is read
    /// follows from the libraries.
    @Test(arguments: ["/opds?page=2", "/libraries", "/libraries?page=2"])
    func testAListThatOthersAreChosenByIsNotReadAgain(lost: String) async throws {
        var feeds = [
            "/opds": StubFeed(links: [("Libraries", "/libraries"), ("More", "/more")], next: "/opds?page=2"),
            "/opds?page=2": StubFeed(links: [("Latest", "/latest")]),
            "/libraries": StubFeed(links: [("Manga", "/libraries/a")], next: "/libraries?page=2"),
            "/libraries?page=2": StubFeed(links: [("Comics", "/libraries/b")]),
            "/libraries/a": StubFeed(books: ["a1"]), "/libraries/b": StubFeed(books: ["b1"]),
            "/more": StubFeed(books: ["a1", "b1"]), "/latest": StubFeed(books: ["b1"]),
        ]
        // A page of any other list is read again when those before it link to nothing.
        if lost.hasSuffix("?page=2") { feeds[String(lost.dropLast("?page=2".count))]?.links = [] }
        let (index, requests) = try await crawl(feeds) { path, _ in path == lost ? .noAnswer : nil }
        #expect(index.gaps.failedFeeds == 1)
        #expect(index.gaps.failureReason == URLError(.timedOut).localizedDescription)
        #expect(requests[lost]?.tries == 3)
    }

    @Test(arguments: ["/s/shared", "/s/shared?page=2", "/s/extra", "/beside", "/beside?page=2"])
    func testAListReadAgainKeepsBothItsLibraries(lost: String) async throws {
        let feeds = [
            "/opds": StubFeed(links: [("Libraries", "/libraries")]),
            "/libraries": StubFeed(links: [("Manga", "/libraries/a"), ("Comics", "/libraries/b")]),
            "/libraries/a": StubFeed(links: [("Series", "/libraries/a/series"), ("Beside", "/beside")]),
            "/libraries/b": StubFeed(links: [("Series", "/libraries/b/series"), ("Beside", "/beside")]),
            "/libraries/a/series": StubFeed(links: [("Shared", "/s/shared")]),
            "/libraries/b/series": StubFeed(links: [("Shared", "/s/shared")]),
            "/s/shared": StubFeed(books: ["x1"], next: "/s/shared?page=2"),
            "/s/shared?page=2": StubFeed(links: [("Extra", "/s/extra")]),
            "/s/extra": StubFeed(books: ["x2"]),
            "/beside": StubFeed(books: ["x3"], next: "/beside?page=2"),
            "/beside?page=2": StubFeed(books: ["x4"]),
        ]
        let (index, requests) = try await crawl(feeds) { path, requests in
            path == lost && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(index.gaps == Self.readLate)
        #expect(requests[lost]?.reads == 2)
        #expect(titles(in: index) == ["Shared": ["x1"], "Extra": ["x2"], "x3": ["x3"], "x4": ["x4"]])
        let libraries = Set(["a", "b"].map { OPDSLibrary.makeID(sourceID: "s", remoteKey: $0) })
        #expect(Set(index.libraries.map(\.id)) == libraries)
        #expect(index.seriesLibraryIDs.count == 4)
        #expect(index.seriesLibraryIDs.allSatisfy { $0.value == libraries })
    }

    /// Until its turn comes, no other link may read a list, whether in its place or while others are read again.
    @Test func testAListToReadAgainIsNotReadUnderAnotherName() async throws {
        let feeds = [
            "/opds": StubFeed(links: [("A", "/a"), ("B", "/b"), ("C", "/c")]),
            "/a": StubFeed(links: [("Wrong", "/right")]),
            "/b": StubFeed(links: [("Right", "/right")]),
            "/c": StubFeed(links: [("Wrong too", "/right")]),
            "/right": StubFeed(books: ["b1"]),
        ]
        let (index, requests) = try await crawl(feeds) { path, requests in
            ["/a", "/right"].contains(path) && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(index.gaps == Self.readLate)
        #expect(titles(in: index) == ["Right": ["b1"]])
        #expect(requests["/right"]?.reads == 2)
    }

    /// The list that is read late redirects to the other one, or that one to it. In the second case the other link
    /// is followed first, and names the book.
    @Test(arguments: [("/s/1", "/s/1/moved", "One"), ("/s/1/moved", "/s/1", "One again")])
    func testAListReadAgainCanRedirectOrBeRedirectedTo(lost: String, other: String, title: String) async throws {
        let feeds = [
            "/opds": StubFeed(links: [("One", lost), ("Two", "/s/2"), ("Again", "/again")]),
            "/s/1": StubFeed(redirect: "/s/1/moved"),
            "/s/1/moved": StubFeed(books: ["b1"]),
            "/s/2": StubFeed(books: ["b2"]),
            "/again": StubFeed(links: lost == "/s/1" ? [] : [("One again", other)]),
        ]
        let (index, requests) = try await crawl(feeds) { path, requests in
            path == lost && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(index.gaps == Self.readLate)
        #expect(titles(in: index) == [title: ["b1"], "Two": ["b2"]])
        #expect(requests[lost]?.reads == 2)
    }

    /// Whether the one list that is asked for then is still there or not.
    @Test(arguments: [false, true])
    func testACrawlGoesOnWhenTheServerComesBack(isListGone: Bool) async throws {
        let fromTheFifthOn = FromTheFifthOn()
        let askedForBefore = LockedBox(0)
        let atOnce = LockedBox((now: 0, most: 0))
        let (index, _) = try await crawl(Self.catalog(ofSeries: 30)) { path, requests in
            // Nothing is read a second time before the app has given up on the server.
            guard requests.values.contains(where: { $0.reads > 1 }) else {
                askedForBefore.set(requests.count)
                return fromTheFifthOn.contains(path) ? .noAnswer : nil
            }
            atOnce.modify { $0 = ($0.now + 1, max($0.most, $0.now + 1)) }
            Thread.sleep(forTimeInterval: 0.02)
            atOnce.modify { $0.now -= 1 }
            return isListGone && path == "/s/5" ? .status(404) : nil
        }
        #expect(askedForBefore.get() < 30)
        #expect(index.feedCount == 1 + 30)
        #expect((2...6).contains(atOnce.get().most))
        #expect(index.volumes.count == (isListGone ? 29 : 30))
        #expect(Set(index.series.map(\.title)).count == index.volumes.count)
        #expect(index.gaps == (isListGone
            ? OPDSCrawlGaps(failedFeeds: 1, failureReason: "The server answered with error 404.", readOutOfTurn: true)
            : Self.readLate))
    }

    @Test func testPagesNotAskedForAreReadWhenTheServerComesBack() async throws {
        var feeds = Self.catalog(ofSeries: 20)
        for number in 1...20 {
            feeds["/s/\(number)"]?.next = "/later/\(number)"
            feeds["/later/\(number)"] = StubFeed(books: ["b\(number) later"])
        }
        let askedForBefore = LockedBox(0)
        let turns = Turns()
        let (index, _) = try await crawl(feeds) { path, requests in
            if requests.values.contains(where: { $0.reads > 1 }) { return nil }
            askedForBefore.set(requests.count)
            turns.noteTurn(of: path)
            guard path.hasPrefix("/later/") else { return nil }
            // So that few series are still to answer once pages fail. Each that does starts the count of failures in
            // a row anew.
            #expect(turns.wait(for: "/s/20"))
            return .noAnswer
        }
        // Twelve pages in a row at least, and not all of them.
        #expect((33..<41).contains(askedForBefore.get()))
        #expect(index.gaps == Self.readLate)
        let expected = (1...20).map { ("S\($0)", Set(["b\($0)", "b\($0) later"])) }
        #expect(titles(in: index) == Dictionary(uniqueKeysWithValues: expected))
    }

    @Test func testACrawlOfAServerThatStaysSilentEnds() async throws {
        let fromTheFifthOn = FromTheFifthOn()
        let (index, requests) = try await crawl(Self.catalog(ofSeries: 40)) { path, _ in
            fromTheFifthOn.contains(path) ? .noAnswer : nil
        }
        #expect(index.volumes.count == 4)
        #expect(index.gaps == OPDSCrawlGaps(
            failedFeeds: 36, failureReason: URLError(.timedOut).localizedDescription
        ))
        // The lists asked for in their place are the twelve that got no answer and those on their way beside them.
        #expect(requests.count <= 1 + 4 + 17)
        #expect(index.feedCount == requests.count)
        // Then one more, and none at the very end, where nothing was asked for in between.
        #expect(requests.values.map { $0.reads - 1 }.reduce(0, +) == 1)
    }

    /// The lists that were not asked for are missing too, for the same reason.
    @Test func testAServerThatRefusesTheSignInMidwayIsNamedAsTheReason() async throws {
        let fromTheFifthOn = FromTheFifthOn()
        let refused = LockedBox(0)
        let (index, _) = try await crawl(Self.catalog(ofSeries: 40)) { path, _ in
            guard fromTheFifthOn.contains(path) else { return nil }
            refused.modify { $0 += 1 }
            return .status(401)
        }
        #expect(index.volumes.count == 4)
        #expect(index.gaps == OPDSCrawlGaps(failedFeeds: 36, failureReason: "The server refused access."))
        #expect((13...19).contains(refused.get()))
    }

    /// After one answer the others are not asked for again, and that answer is the reason the person gets.
    @Test func testListsThatGotNoAnswerCountAsFailedWhenTheServerIsBusyLater() async throws {
        let fromTheFifthOn = FromTheFifthOn()
        let (index, requests) = try await crawl(Self.catalog(ofSeries: 40)) { path, requests in
            guard fromTheFifthOn.contains(path) else { return nil }
            return requests.values.contains { $0.reads > 1 } ? .status(503) : .noAnswer
        }
        #expect(index.volumes.count == 4)
        #expect(index.gaps == OPDSCrawlGaps(
            failedFeeds: 36, failureReason: "The server answered with error 503."
        ))
        #expect(requests.values.map { $0.reads - 1 }.reduce(0, +) == 1)
    }

    @Test func testCancellationEndsTheReadingAgain() async throws {
        let requests = LockedBox(0)
        let crawl = LockedBox<Task<OPDSLibraryIndex, any Error>?>(nil)
        let (isReady, ready) = AsyncStream<Void>.makeStream()
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            guard url.path == "/lost" else {
                let headers = ["Content-Type": "application/opds+json"]
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
                return (response, Data(StubFeed(links: [("Lost", "/lost")]).json.utf8))
            }
            var count = 0
            requests.modify {
                $0 += 1
                count = $0
            }
            // The first two are the tries in its place.
            if count == 3 { crawl.get()?.cancel() }
            throw URLError(.timedOut)
        }
        defer { cleanup() }
        let task = Task {
            for await _ in isReady { break }
            return try await OPDSAdapter(session: session, patience: .withoutPauses).buildLibraryIndex(
                rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil
            )
        }
        crawl.set(task)
        ready.yield()
        // Which error it is depends on whether the request was still on its way.
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(requests.get() == 3)
    }

    @Test func testLimitReachedWhileReadingAgainIsReported() async throws {
        let feeds = [
            "/opds": StubFeed(links: [("A", "/a"), ("Lost", "/lost")]),
            "/a": StubFeed(books: ["a1"]), "/lost": StubFeed(books: ["b1"]),
        ]
        let (index, requests) = try await crawl(feeds, maxFeeds: 3) { path, _ in path == "/lost" ? .noAnswer : nil }
        #expect(index.volumes.map(\.title) == ["a1"])
        #expect(index.gaps == OPDSCrawlGaps(reachedLimit: true))
        #expect(requests["/lost"]?.tries == 2)
    }

    /// Else a server that answers now and then could get far more requests than the limit says.
    @Test func testTheLimitCountsEachTimeThatAListIsRead() async throws {
        let feeds = [
            "/opds": StubFeed(links: [("A", "/a"), ("Late", "/late")]),
            "/a": StubFeed(books: ["a1"]),
            "/late": StubFeed(books: ["b1"], links: [("Later", "/later")]),
            "/later": StubFeed(books: ["b2"]),
        ]
        let (index, requests) = try await crawl(feeds, maxFeeds: 4) { path, requests in
            path == "/late" && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(Set(index.volumes.map(\.title)) == ["a1", "b1"])
        #expect(index.gaps == OPDSCrawlGaps(reachedLimit: true, readOutOfTurn: true))
        #expect(requests["/later"] == nil)
        #expect(index.feedCount == 3)
    }

    /// The lists that a linked server was not asked for, because it has had all its requests, cost nothing.
    @Test func testListsBeyondTheLimitOfALinkedServerAreNotCounted() async throws {
        var feeds = Self.catalog(ofSeries: 220)
        feeds["/opds"]?.links = (1...220).map { ("S\($0)", "https://<linked>/s/\($0)") }
        let (index, requests) = try await crawl(feeds) { _, _ in nil }
        #expect(index.gaps.limitedServers.count == 1)
        #expect(requests.count == 1 + 200)
        #expect(index.feedCount == 1 + 200)
    }

    /// Each series is worth more than a page or a list below another one, which would take its place.
    @Test(arguments: ["next pages", "lists below", "pages of lists below", "twenty pages of the first"])
    func testALinkedServerGivesAllSeriesBeforeWhatIsBelowThem(more: String) async throws {
        var feeds = Self.catalog(ofSeries: 190)
        feeds["/opds"]?.links = (1...190).map { ("S\($0)", "https://<linked>/s/\($0)") }
        for number in 1...190 {
            let path = "/s/\(number)"
            switch more {
            case "next pages":
                feeds[path]?.next = "\(path)/more"
                feeds["\(path)/more"] = StubFeed(books: ["m\(number)"])
            case "lists below", "pages of lists below":
                feeds[path]?.links = [("More", "\(path)/more")]
                feeds["\(path)/more"] = StubFeed(books: ["m\(number)"])
                if more == "lists below" { continue }
                feeds["\(path)/more"]?.next = "\(path)/last"
                feeds["\(path)/last"] = StubFeed(books: ["l\(number)"])
            default:
                break
            }
        }
        if more == "twenty pages of the first" {
            feeds["/s/1"]?.next = "/s/1/page/1"
            for page in 1...20 {
                feeds["/s/1/page/\(page)"] = StubFeed(books: ["p\(page)"], next: page < 20 ? "/s/1/page/\(page + 1)" : nil)
            }
        }
        let (index, requests) = try await crawl(feeds) { _, _ in nil }
        let series = Set((1...190).map { "b\($0)" })
        #expect(series.subtracting(index.volumes.map(\.title)).isEmpty)
        // The root is on the server of the source, and all else on the linked one.
        #expect(requests.values.map(\.tries).reduce(0, +) == 201)
        #expect(index.volumes.count == 200)
        #expect(index.gaps.limitedServers.count == 1)
        #expect(index.gaps.limitedServers.first?.hasPrefix("linked-") == true)
        #expect(index.gaps.failedFeeds == 0)
    }

    /// What a list leads to is only known once it is read, and can get no answer either.
    @Test(arguments: [false, true])
    func testAListFoundWhileReadingAgainIsReadAgainToo(staysSilent: Bool) async throws {
        let feeds = [
            "/opds": StubFeed(links: [("A", "/a"), ("Late", "/late")]),
            "/a": StubFeed(books: ["a1"]),
            "/late": StubFeed(links: [("Later", "/later")]),
            "/later": StubFeed(books: ["b1"]),
        ]
        let (index, requests) = try await crawl(feeds) { path, requests in
            guard path.hasPrefix("/late") else { return nil }
            return requests[path]!.reads == 1 || (staysSilent && path == "/later") ? .noAnswer : nil
        }
        #expect(titles(in: index) == (staysSilent ? ["A": ["a1"]] : ["A": ["a1"], "Later": ["b1"]]))
        #expect(index.gaps == (staysSilent
            ? OPDSCrawlGaps(
                failedFeeds: 1, failureReason: URLError(.timedOut).localizedDescription, readOutOfTurn: true
            )
            : Self.readLate))
        #expect(requests["/later"]?.reads == 2)
    }

    /// A list set aside is read after all others, and can set more lists aside when it is read again.
    @Test func testAListSetAsideWhileReadingAgainIsRead() async throws {
        let feeds = [
            "/opds": StubFeed(links: [("Series", "/series"), ("More", "/more")]),
            "/series": StubFeed(links: [("One", "/s/1")]),
            "/s/1": StubFeed(books: ["b1"]),
            "/more": StubFeed(links: [("Series", "/more/series"), ("Extra", "/extra")]),
            "/more/series": StubFeed(links: [("Two", "/s/2")]),
            "/s/2": StubFeed(books: ["b2"]),
            "/extra": StubFeed(books: ["b3"]),
        ]
        let (index, requests) = try await crawl(feeds) { path, requests in
            path == "/more" && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(requests["/extra"]?.reads == 1)
        #expect(Set(index.volumes.map(\.title)) == ["b1", "b2", "b3"])
        #expect(index.gaps == Self.readLate)
    }

    /// The books of these libraries get their series from the list of all series, which comes after them. When a
    /// library answers last of all, that list comes after those set aside, which can have named its books by then.
    @Test(arguments: [("/series", 1), ("/catalog?libraryId=1", 2)])
    func testAListOfSeriesReadAgainNamesTheBooksOfTheLibraries(lost: String, reads: Int) async throws {
        let feeds = [
            "/opds": StubFeed(links: [("Libraries", "/libraries"), ("Series", "/series"), ("More", "/more")]),
            "/libraries": StubFeed(links: [("Comics", "/catalog?libraryId=1")]),
            "/catalog?libraryId=1": StubFeed(books: ["b1"]),
            "/series": StubFeed(links: [("Saga", "/series/saga")]),
            "/series/saga": StubFeed(books: ["b1"]),
            "/more": StubFeed(links: [("Elsewhere", "/elsewhere")]),
            "/elsewhere": StubFeed(books: ["b1"]),
        ]
        let (index, requests) = try await crawl(feeds) { path, requests in
            path == lost && requests[path]!.reads <= reads ? .noAnswer : nil
        }
        #expect(index.gaps == Self.readLate)
        #expect(!index.isComplete)
        #expect(requests[lost]?.reads == reads + 1)
        #expect(titles(in: index) == [lost == "/series" ? "Saga" : "Elsewhere": ["b1"]])
    }

    /// Only then does the crawl know that the list of all series is needed. A list set aside can have named a book
    /// of the library before that.
    @Test(arguments: ["m1", "b1"])
    func testTheListOfAllSeriesIsReadWhenALibraryAnswersLastOfAll(elsewhere: String) async throws {
        let feeds = [
            "/opds": StubFeed(links: [("Libraries", "/libraries"), ("Series", "/series"), ("More", "/more")]),
            "/libraries": StubFeed(links: [("Comics", "/catalog?libraryId=1")]),
            "/catalog?libraryId=1": StubFeed(books: ["b1"]),
            "/series": StubFeed(links: [("Saga", "/series/saga")]),
            "/series/saga": StubFeed(books: ["b1", "b2"]),
            "/more": StubFeed(links: [("Elsewhere", "/elsewhere")]),
            "/elsewhere": StubFeed(books: [elsewhere]),
        ]
        let (index, requests) = try await crawl(feeds) { path, requests in
            switch path {
            case "/catalog?libraryId=1": requests[path]!.reads <= 2 ? .noAnswer : nil
            // What is still missing after the last library is read again too.
            case "/series", "/series/saga": requests[path]!.reads == 1 ? .noAnswer : nil
            default: nil
            }
        }
        #expect(index.gaps == Self.readLate)
        #expect(titles(in: index) == ["Elsewhere": [elsewhere], "Saga": elsewhere == "b1" ? ["b2"] : ["b1", "b2"]])
        #expect(requests["/series"]?.reads == 2)
    }

    /// With no list read late, the libraries are judged once, before the lists set aside. One of those redirects here
    /// to a library that never answers, and to which another library leads.
    @Test func testTheListOfAllSeriesIsNotReadLastWhenNoListWasLate() async throws {
        let feeds = [
            "/opds": StubFeed(links: [("Libraries", "/libraries"), ("Series", "/series"), ("More", "/more")]),
            "/libraries": StubFeed(links: [("Manga", "/libraries/a"), ("Comics", "/libraries/b")]),
            "/libraries/a": StubFeed(books: ["a1"]),
            "/libraries/b": StubFeed(links: [("Manga", "/libraries/a")]),
            "/series": StubFeed(links: [("Saga", "/series/saga")]),
            "/series/saga": StubFeed(books: ["a1"]),
            "/more": StubFeed(redirect: "/libraries/a"),
        ]
        let (index, requests) = try await crawl(feeds) { path, _ in path == "/libraries/a" ? .noAnswer : nil }
        #expect(index.gaps.failedFeeds == 1)
        #expect(!index.gaps.readOutOfTurn)
        #expect(index.volumes.map(\.title) == ["a1"])
        #expect(index.seriesLibraryIDs.values.contains { !$0.isEmpty })
        #expect(requests["/series"] == nil)
    }

    /// Only the libraries tell whether the list of all series is needed for the names of their books.
    @Test func testALibraryIsReadAgainBeforeTheListOfAllSeries() async throws {
        let feeds = [
            "/opds": StubFeed(links: [("Libraries", "/libraries"), ("Series", "/series")]),
            "/libraries": StubFeed(links: [("Manga", "/libraries/a"), ("Comics", "/libraries/b")]),
            "/libraries/a": StubFeed(links: [("Series", "/libraries/a/series")]),
            "/libraries/a/series": StubFeed(links: [("One", "/s/1")]),
            "/s/1": StubFeed(books: ["a1"]),
            "/libraries/b": StubFeed(books: ["b1"]),
            "/series": StubFeed(links: [("Not needed", "/series/b")]),
            "/series/b": StubFeed(books: ["b1"]),
        ]
        let (index, requests) = try await crawl(feeds) { path, requests in
            path == "/libraries/a" && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(index.gaps == Self.readLate)
        #expect(titles(in: index) == ["One": ["a1"], "b1": ["b1"]])
        #expect(requests["/series"] == nil)
    }

    /// Behind a proxy, a server can write some of its links with another scheme, and be given up on only there.
    @Test func testAServerIsAskedAgainThoughTheFirstListIsNotOnIt() async throws {
        var feeds = Self.catalog(ofSeries: 20)
        feeds["/opds"]?.links = [("Lost", "/lost")] + (1...20).map { ("S\($0)", "http://<host>/s/\($0)") }
        let (index, _) = try await crawl(feeds) { path, requests in
            let isBack = requests.contains { $0.key.hasPrefix("/s/") && $0.value.reads > 1 }
            return path == "/lost" || (path != "/opds" && !isBack) ? .noAnswer : nil
        }
        #expect(index.volumes.count == 20)
        #expect(index.gaps.failedFeeds == 1)
    }

    /// Of these two, the one that stays silent is the first that the crawl has given up on.
    @Test func testEachServerGivenUpOnIsAskedAgain() async throws {
        var feeds = Self.catalog(ofSeries: 40)
        feeds["/opds"]?.links = (1...40).map { ("S\($0)", $0 <= 20 ? "/s/\($0)" : "http://<host>/s/\($0)") }
        let (index, _) = try await crawl(feeds) { path, requests in
            guard let number = Int(path.dropFirst(3)) else { return nil }
            let isBack = number > 20 && requests.values.contains { $0.reads > 1 }
            return isBack ? nil : .noAnswer
        }
        #expect(index.volumes.count == 20)
        #expect(index.gaps.failedFeeds == 20)
    }

    /// Notes each wait for the network in place of waiting. `meanwhile` is what happens during it.
    private func patience(
        noting waits: LockedBox<Int>, meanwhile: @escaping @Sendable () -> Void = {}
    ) -> OPDSCrawlPatience {
        OPDSCrawlPatience { duration in
            // The other pauses are those between the tries for one list.
            guard duration == OPDSCrawlPatience.waitForTheNetwork else { return }
            waits.modify { $0 += 1 }
            meanwhile()
        }
    }

    /// Without a reason, the wait would hold up each refresh that reads a slow list again after others have answered.
    @Test func testACrawlWaitsForTheNetworkOnlyAfterAFailure() async throws {
        let waits = LockedBox(0)
        let (slow, _) = try await crawl(Self.catalog(ofSeries: 20), patience: patience(noting: waits)) { path, requests in
            path == "/s/2" && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(slow.gaps == Self.readLate)
        #expect(waits.get() == 0)

        // Two servers, for which one wait is enough.
        var feeds = Self.catalog(ofSeries: 40)
        feeds["/opds"]?.links = (1...40).map { ("S\($0)", $0 <= 20 ? "/s/\($0)" : "http://<host>/s/\($0)") }
        let (lost, _) = try await crawl(feeds, patience: patience(noting: waits)) { path, _ in
            path == "/opds" || waits.get() > 0 ? nil : .noAnswer
        }
        #expect(lost.volumes.count == 40)
        #expect(lost.gaps == Self.readLate)
        #expect(waits.get() == 1)
    }

    /// With so few lists the server is not given up on before the round. It would be during one that begins without the
    /// network, and then not be asked for the list set aside, which comes after it.
    @Test(arguments: [1, 8, 11])
    func testACrawlWaitsForTheNetworkWithFewListsLeft(lists: Int) async throws {
        let waits = LockedBox(0)
        var feeds = Self.catalog(ofSeries: lists)
        feeds["/series"] = feeds["/opds"]
        feeds["/opds"] = StubFeed(links: [("Series", "/series"), ("More", "/more")])
        feeds["/more"] = StubFeed(links: [("Extra", "/extra")])
        feeds["/extra"] = StubFeed(books: ["extra"])
        let (index, requests) = try await crawl(feeds, patience: patience(noting: waits)) { path, _ in
            ["/opds", "/series"].contains(path) || waits.get() > 0 ? nil : .noNetwork
        }
        #expect(index.volumes.count == lists + 1)
        #expect(index.gaps == Self.readLate)
        #expect(requests["/extra"]?.reads == 1)
        #expect(waits.get() == 1)
    }

    /// After each wait the server gives so many answers, and then none again. A server that gives one in each round
    /// would else get a round for each list.
    @Test(arguments: [(answers: 30, waits: 2, volumes: 60), (answers: 1, waits: 1, volumes: 1)])
    func testAServerThatIsLostAgainGetsAnotherRoundOnlyAfterEnoughAnswers(
        answers: Int, waits expected: Int, volumes: Int
    ) async throws {
        let waits = LockedBox(0)
        let answersLeft = LockedBox(0)
        let patience = patience(noting: waits) { answersLeft.set(answers) }
        let (index, _) = try await crawl(Self.catalog(ofSeries: 60), patience: patience) { path, _ in
            guard path != "/opds" else { return nil }
            var isAnswered = false
            answersLeft.modify {
                isAnswered = $0 > 0
                if isAnswered { $0 -= 1 }
            }
            return isAnswered ? nil : .noAnswer
        }
        #expect(waits.get() == expected)
        #expect(index.volumes.count == volumes)
        #expect(index.gaps == (volumes == 60 ? Self.readLate : OPDSCrawlGaps(
            failedFeeds: 60 - volumes, failureReason: URLError(.timedOut).localizedDescription, readOutOfTurn: true
        )))
    }

    /// The first round reads one of these lists, and a second one would read them all.
    @Test(arguments: [(lists: 2, isEnough: true), (lists: 3, isEnough: false)])
    func testHalfOfTheListsOfARoundAreEnoughForAnother(lists: Int, isEnough: Bool) async throws {
        let (index, _) = try await crawl(Self.catalog(ofSeries: lists)) { path, requests in
            path != "/opds" && requests[path]!.reads <= (path == "/s/1" ? 1 : 2) ? .noAnswer : nil
        }
        #expect(index.volumes.count == (isEnough ? lists : 1))
        #expect(index.gaps.failedFeeds == (isEnough ? 0 : lists - 1))
    }

    /// Each list without an answer is asked for once more, and these were asked for in their place only.
    @Test func testListsFoundInARoundDoNotCountAgainstIt() async throws {
        let feeds = [
            "/opds": StubFeed(links: [("Late", "/late")]),
            "/late": StubFeed(links: [("One", "/s/1"), ("Two", "/s/2"), ("Three", "/s/3")]),
            "/s/1": StubFeed(books: ["b1"]), "/s/2": StubFeed(books: ["b2"]), "/s/3": StubFeed(books: ["b3"]),
        ]
        let (index, _) = try await crawl(feeds) { path, requests in
            path != "/opds" && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(index.gaps == Self.readLate)
        #expect(titles(in: index) == ["One": ["b1"], "Two": ["b2"], "Three": ["b3"]])
    }

    // MARK: - While the App Is Not in Front

    /// The app, which a test takes from the front and brings back.
    private final class AppInFront: Sendable {
        private let state = LockedBox((isAway: false, departures: 0, waiting: 0))

        var isAway: Bool { state.get().isAway }
        /// How many requests wait for it.
        var waiting: Int { state.get().waiting }

        func leave() {
            state.modify {
                if !$0.isAway { $0.departures += 1 }
                $0.isAway = true
            }
        }

        func comeBack() {
            state.modify { $0.isAway = false }
        }

        /// What a crawl waits on.
        func wait() async throws -> Int {
            var now = state.get()
            guard now.isAway else { return now.departures }
            state.modify { $0.waiting += 1 }
            defer { state.modify { $0.waiting -= 1 } }
            while now.isAway {
                try await Task.sleep(for: .milliseconds(2))
                now = state.get()
            }
            return now.departures
        }

        /// Returns once so many requests wait, and any that does not would have been sent.
        func keepsWaiting(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while waiting < count {
                try #require(ContinuousClock.now < deadline, "Too few requests wait for the app")
                try await Task.sleep(for: .milliseconds(2))
            }
            try await Task.sleep(for: .milliseconds(100))
        }

        /// Brings the app back each time that a request waits for it, until the task is cancelled.
        func comingBackWhenAwaited() -> Task<Void, any Error> {
            Task {
                while true {
                    try await Task.sleep(for: .milliseconds(2))
                    if waiting > 0 { comeBack() }
                }
            }
        }
    }

    /// The first six requests for the lists of `catalog(ofSeries:)`. The app leaves once all of them are on their
    /// way. Then the first two get their answers, and the others none.
    private final class SixRequestsLeftBehind: @unchecked Sendable {
        private let app: AppInFront
        private let condition = NSCondition()
        private var arrived = 0

        init(app: AppInFront) {
            self.app = app
        }

        func failure(of path: String, tries: Int?) -> StubFailure? {
            guard let number = Int(path.dropFirst(3)), number <= 6, tries == 1 else { return nil }
            condition.lock()
            defer { condition.unlock() }
            arrived += 1
            if arrived == 6 {
                app.leave()
                condition.broadcast()
            }
            // The limit is for a crawl that sends fewer at once, which would hang the test.
            let deadline = Date(timeIntervalSinceNow: 10)
            while arrived < 6, condition.wait(until: deadline) {}
            return number <= 2 ? nil : .noAnswer
        }
    }

    @Test(.timeLimit(.minutes(1))) func testACrawlWaitsForTheAppAndThenReadsAllItsLists() async throws {
        let app = AppInFront()
        let six = SixRequestsLeftBehind(app: app)
        let sent = LockedBox(0)
        let atOnce = LockedBox((now: 0, most: 0))
        async let crawled = crawl(Self.catalog(ofSeries: 40), awaitForeground: { try await app.wait() }) { path, requests in
            sent.modify { $0 += 1 }
            atOnce.modify { $0 = ($0.now + 1, max($0.most, $0.now + 1)) }
            defer { atOnce.modify { $0.now -= 1 } }
            // Time for the others that are sent at once with this one to arrive.
            Thread.sleep(forTimeInterval: 0.01)
            return six.failure(of: path, tries: requests[path]?.tries)
        }
        // Four that got no answer, and the next two lists after those that did.
        try await app.keepsWaiting(6)
        #expect(sent.get() == 1 + 6)
        app.comeBack()
        let (index, requests) = try await crawled
        #expect(index.isComplete)
        #expect(index.volumes.count == 40)
        #expect(requests.filter { $0.value.tries > 1 }.mapValues(\.tries) == ["/s/3": 2, "/s/4": 2, "/s/5": 2, "/s/6": 2])
        #expect(atOnce.get().most == 6)
    }

    @Test(.timeLimit(.minutes(1))) func testCancellationEndsTheWaitForTheApp() async throws {
        let app = AppInFront()
        let six = SixRequestsLeftBehind(app: app)
        let sent = LockedBox(0)
        let crawl = Task {
            try await crawl(Self.catalog(ofSeries: 40), awaitForeground: { try await app.wait() }) { path, requests in
                sent.modify { $0 += 1 }
                return six.failure(of: path, tries: requests[path]?.tries)
            }
        }
        try await app.keepsWaiting(6)
        crawl.cancel()
        // A crawl that waits all the same would hang the test, so the app comes back in the end.
        let end = Task {
            try await Task.sleep(for: .seconds(5))
            app.comeBack()
        }
        defer { end.cancel() }
        await #expect(throws: CancellationError.self) { try await crawl.value }
        #expect(app.isAway)
        #expect(sent.get() == 1 + 6)
    }

    /// The app is in front again before the device has found its network, so that all requests fail at once and the
    /// server is given up on. The network is there when the crawl has waited for it.
    @Test(.timeLimit(.minutes(1))) func testACrawlWaitsForTheNetworkWhenTheAppIsBack() async throws {
        let app = AppInFront()
        let six = SixRequestsLeftBehind(app: app)
        let hasNetwork = LockedBox(true)
        let waits = LockedBox(0)
        let patience = patience(noting: waits) { hasNetwork.set(true) }
        async let crawled = crawl(
            Self.catalog(ofSeries: 40), patience: patience, awaitForeground: { try await app.wait() }
        ) { path, requests in
            hasNetwork.get() ? six.failure(of: path, tries: requests[path]?.tries) : .noNetwork
        }
        try await app.keepsWaiting(6)
        hasNetwork.set(false)
        app.comeBack()
        let (index, _) = try await crawled
        #expect(index.volumes.count == 40)
        #expect(index.gaps == Self.readLate)
        #expect(waits.get() == 1)
    }

    @Test(.timeLimit(.minutes(1))) func testNoRequestIsSentAfterTheWaitForTheNetworkWhileTheAppIsAway() async throws {
        let app = AppInFront()
        let waits = LockedBox(0)
        let sent = LockedBox(0)
        let sentBefore = LockedBox(0)
        let patience = patience(noting: waits) {
            guard waits.get() == 1 else { return }
            sentBefore.set(sent.get())
            app.leave()
        }
        let crawl = Task {
            try await crawl(
                Self.catalog(ofSeries: 40), patience: patience, awaitForeground: { try await app.wait() }
            ) { path, _ in
                sent.modify { $0 += 1 }
                return path == "/opds" || waits.get() > 0 ? nil : .noNetwork
            }
        }
        defer { crawl.cancel() }
        try await app.keepsWaiting(1)
        #expect(sent.get() == sentBefore.get())
        app.comeBack()
        #expect(try await crawl.value.index.volumes.count == 40)
    }

    /// A device can lose its network again while the app is away, so only a wait without an absence is long enough.
    @Test(.timeLimit(.minutes(1))) func testTheWaitForTheNetworkBeginsAgainAfterEachAbsence() async throws {
        let app = AppInFront()
        let waits = LockedBox(0)
        let patience = patience(noting: waits) {
            guard waits.get() <= 2 else { return }
            app.leave()
            app.comeBack()
        }
        let (index, _) = try await crawl(
            Self.catalog(ofSeries: 40), patience: patience, awaitForeground: { try await app.wait() }
        ) { path, _ in
            path == "/opds" || waits.get() > 2 ? nil : .noNetwork
        }
        #expect(index.volumes.count == 40)
        #expect(index.gaps == Self.readLate)
        #expect(waits.get() == 3)
    }

    @Test(.timeLimit(.minutes(1))) func testCancellationEndsTheWaitForTheNetwork() async throws {
        let (isWaiting, waiting) = AsyncStream<Void>.makeStream()
        let sent = LockedBox(0)
        let patience = OPDSCrawlPatience { duration in
            guard duration == OPDSCrawlPatience.waitForTheNetwork else { return }
            waiting.yield()
            try await OPDSCrawlPatience.standard.pause(duration)
        }
        let crawl = Task {
            // Ends the test also when the crawl does not wait.
            defer { waiting.finish() }
            return try await crawl(Self.catalog(ofSeries: 40), patience: patience) { path, _ in
                sent.modify { $0 += 1 }
                return path == "/opds" ? nil : .noNetwork
            }
        }
        for await _ in isWaiting { break }
        let sentBefore = sent.get()
        let cancelled = ContinuousClock.now
        crawl.cancel()
        await #expect(throws: CancellationError.self) { try await crawl.value }
        #expect(ContinuousClock.now - cancelled < .seconds(5))
        #expect(sent.get() == sentBefore)
    }

    /// The app leaves while the crawl pauses, so that only a look at the end of the pause can find it away. Every
    /// later request gets no answer, so how many are sent shows which tries counted.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func testNoRequestIsSentAfterAPauseWhileTheAppIsAway(isAskedFor: Bool) async throws {
        let app = AppInFront()
        let sent = LockedBox(0)
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            var count = 0
            sent.modify {
                $0 += 1
                count = $0
            }
            guard count == 1, isAskedFor else { throw URLError(.timedOut) }
            let headers = ["Retry-After": "1"]
            let response = HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: headers)!
            return (response, Data())
        }
        defer { cleanup() }
        let crawl = Task {
            try await OPDSAdapter(session: session, patience: .withoutPauses).buildLibraryIndex(
                rootURL: URL(string: "https://\(host)/opds")!, sourceID: "s", authHeader: nil,
                awaitForeground: {
                    let departures = try await app.wait()
                    // The first look after the request, behind which the pause comes.
                    if sent.get() == 1, departures == 0 { app.leave() }
                    return departures
                }
            )
        }
        defer { crawl.cancel() }
        try await app.keepsWaiting(1)
        #expect(sent.get() == 1)
        app.comeBack()
        await #expect(throws: URLError.self) { try await crawl.value }
        // The root's first try and two further ones, and before them the one turned away, if any.
        #expect(sent.get() == (isAskedFor ? 4 : 3))
    }

    /// The seventh list waits for the app already when the second one is told to come back later.
    @Test(.timeLimit(.minutes(1))) func testAPauseThatAServerAsksForWhileTheAppIsAwayHoldsForAllThatWait() async throws {
        let app = AppInFront()
        let six = SixRequestsLeftBehind(app: app)
        let sent = LockedBox(0)
        let crawl = Task {
            try await crawl(Self.catalog(ofSeries: 8), awaitForeground: { try await app.wait() }) { path, requests in
                sent.modify { $0 += 1 }
                let failure = six.failure(of: path, tries: requests[path]?.tries)
                guard path == "/s/2", requests[path]?.tries == 1 else { return failure }
                // The limit is for a crawl in which fewer wait, which would hang the test.
                let deadline = Date(timeIntervalSinceNow: 5)
                while app.waiting < 5, Date() < deadline { Thread.sleep(forTimeInterval: 0.002) }
                // A pause that does not end during this test.
                return .busy(seconds: 30)
            }
        }
        defer { crawl.cancel() }
        // The second one is the sixth to wait, which it does only once its pause is noted.
        try await app.keepsWaiting(6)
        app.comeBack()
        let deadline = ContinuousClock.now + .seconds(10)
        while app.waiting > 0 {
            try #require(ContinuousClock.now < deadline, "Requests go on waiting for the app")
            try await Task.sleep(for: .milliseconds(2))
        }
        // Time for a request that does not heed the pause to be sent.
        try await Task.sleep(for: .milliseconds(100))
        #expect(sent.get() == 1 + 6)
        crawl.cancel()
        await #expect(throws: CancellationError.self) { try await crawl.value }
    }

    /// After three such tries, all the tries of a list are still left, with the time limit of the first one.
    @Test(.timeLimit(.minutes(1)), arguments: [("/opds", 2), ("/a", 1), ("/a?page=2", 2), ("/linked", 0)])
    func testATryLostWhileTheAppWasAwayDoesNotCount(lost: String, furtherTries: Int) async throws {
        let app = AppInFront()
        let returns = app.comingBackWhenAwaited()
        defer { returns.cancel() }
        let feeds = [
            "/opds": StubFeed(links: [("A", "/a"), ("Linked", "https://<linked>/linked")]),
            "/a": StubFeed(books: ["a1"], next: "/a?page=2"),
            "/a?page=2": StubFeed(books: ["a2"]),
            "/linked": StubFeed(books: ["l1"]),
        ]
        let (index, requests) = try await crawl(feeds, awaitForeground: { try await app.wait() }) { path, requests in
            guard path == lost, let tries = requests[path]?.tries, tries <= 3 + furtherTries else { return nil }
            if tries <= 3 { app.leave() }
            return .noAnswer
        }
        #expect(index.isComplete)
        #expect(index.volumes.count == 3)
        #expect(requests[lost]?.tries == 3 + furtherTries + 1)
        #expect(requests[lost]?.reads == 3 + 1)
    }

    /// Eighteen in a row are more than the crawl takes before it gives up on a server.
    @Test(.timeLimit(.minutes(1))) func testTriesLostWhileTheAppWasAwayDoNotAddUp() async throws {
        let app = AppInFront()
        let returns = app.comingBackWhenAwaited()
        defer { returns.cancel() }
        let (index, requests) = try await crawl(
            Self.catalog(ofSeries: 40), awaitForeground: { try await app.wait() }
        ) { path, requests in
            guard let number = Int(path.dropFirst(3)), let tries = requests[path]?.tries else { return nil }
            if number <= 6, tries <= 3 {
                app.leave()
                return .noAnswer
            }
            // It gets its second try in its place only while the server counts as one that answers.
            return number == 40 && tries == 1 ? .noAnswer : nil
        }
        #expect(index.isComplete)
        #expect(index.volumes.count == 40)
        #expect(requests["/s/40"]?.tries == 2)
    }

    @Test(.timeLimit(.minutes(1))) func testATryLostWhileTheAppWasAwayUsesUpNoRequestToALinkedServer() async throws {
        let app = AppInFront()
        let returns = app.comingBackWhenAwaited()
        defer { returns.cancel() }
        // As many lists as a crawl asks a linked server for.
        var feeds = Self.catalog(ofSeries: 200)
        feeds["/opds"]?.links = (1...200).map { ("S\($0)", "https://<linked>/s/\($0)") }
        let (index, _) = try await crawl(feeds, awaitForeground: { try await app.wait() }) { path, requests in
            guard path == "/s/1", requests[path]?.tries == 1 else { return nil }
            app.leave()
            return .noAnswer
        }
        #expect(index.isComplete)
        #expect(index.volumes.count == 200)
    }

    /// Nothing is left to ask for then, so the crawl ends without the return of the app.
    @Test(.timeLimit(.minutes(1)), arguments: [200, 404, 500, 503])
    func testAnAnswerThatComesWhileTheAppIsAwayIsBelieved(status: Int) async throws {
        let app = AppInFront()
        let feeds = ["/opds": StubFeed(links: [("A", "/a")]), "/a": StubFeed(books: ["a1"], status: status)]
        let (index, requests) = try await crawl(feeds, awaitForeground: { try await app.wait() }) { path, _ in
            if path == "/a" { app.leave() }
            return nil
        }
        #expect(app.isAway)
        #expect(requests["/a"]?.tries == 1)
        #expect(index.volumes.count == (status == 200 ? 1 : 0))
        #expect(index.gaps.failedFeeds == (status == 200 ? 0 : 1))
    }

    /// The system does not take a server away, so it would be gone the next time too.
    @Test(.timeLimit(.minutes(1))) func testALinkedServerThatIsGoneIsNotAskedAgainWhenTheAppLeft() async throws {
        let app = AppInFront()
        let feeds = ["/opds": StubFeed(links: [("Linked", "https://<linked>/linked")])]
        let (index, requests) = try await crawl(feeds, awaitForeground: { try await app.wait() }) { path, _ in
            guard path == "/linked" else { return nil }
            app.leave()
            return .noServer
        }
        #expect(app.isAway)
        #expect(requests["/linked"]?.tries == 1)
        #expect(index.gaps.failedFeeds == 1)
    }

    // MARK: - Lists Read in Order

    /// Lets requests wait for one another. The limit is for a crawl that never makes the awaited one, which would
    /// hang the test.
    private final class Turns: @unchecked Sendable {
        private let condition = NSCondition()
        private var come: Set<String> = []

        func noteTurn(of path: String) {
            condition.lock()
            defer { condition.unlock() }
            come.insert(path)
            condition.broadcast()
        }

        /// Returns whether the turn came.
        func wait(for path: String) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            let deadline = Date(timeIntervalSinceNow: 5)
            while !come.contains(path) {
                guard condition.wait(until: deadline) else { return come.contains(path) }
            }
            return true
        }
    }

    @Test func testSeriesIsRecordedWhileALaterListIsHeldBack() async throws {
        var feeds = Self.catalog(ofSeries: 3)
        feeds["/s/1"]?.next = "/s/1?page=2"
        feeds["/s/1?page=2"] = StubFeed(books: ["b1-2"])
        let turns = Turns()
        let pageCameFirst = LockedBox(false)
        let (index, _) = try await crawl(feeds) { path, _ in
            turns.noteTurn(of: path)
            if path == "/s/3" { pageCameFirst.set(turns.wait(for: "/s/1?page=2")) }
            return nil
        }
        #expect(pageCameFirst.get())
        #expect(titles(in: index) == ["S1": ["b1", "b1-2"], "S2": ["b2"], "S3": ["b3"]])
    }

    @Test func testNextPagesAndListsBelowKeepToSixRequests() async throws {
        var feeds = Self.catalog(ofSeries: 20)
        for number in 1...20 {
            let path = "/s/\(number)"
            feeds[path]?.next = "\(path)?page=2"
            feeds["\(path)?page=2"] = StubFeed(books: ["b\(number)-2"], next: "\(path)?page=3")
            feeds["\(path)?page=3"] = StubFeed(books: ["b\(number)-3"])
            // From the first on, whose lists below come while later series are still being asked for.
            guard number % 4 == 1 else { continue }
            feeds[path]?.links = [("More", "\(path)/more"), ("Extras", "\(path)/extras")]
            feeds["\(path)/more"] = StubFeed(books: ["m\(number)"])
            feeds["\(path)/extras"] = StubFeed(books: ["e\(number)"])
        }
        let underWay = LockedBox((now: 0, most: 0))
        let (index, requests) = try await crawl(feeds) { path, _ in
            underWay.modify {
                $0.now += 1
                $0.most = max($0.most, $0.now)
            }
            // A series takes longer than what is below it, so that others are under way when pages and lists come.
            let isSeries = path.hasPrefix("/s/") && Int(path.dropFirst(3)) != nil
            Thread.sleep(forTimeInterval: isSeries ? 0.05 : 0.005)
            underWay.modify { $0.now -= 1 }
            return nil
        }
        #expect(underWay.get().most == 6)
        #expect(requests.count == 71)
        #expect(requests.values.allSatisfy { $0.tries == 1 })
        #expect(index.volumes.count == 70)
        #expect(index.isComplete)
    }

    @Test func testSeriesLinkedFromAnEarlierOneKeepsItsName() async throws {
        var feeds = Self.catalog(ofSeries: 20)
        feeds["/s/1"]?.links = [("Next", "/s/20")]
        let (index, requests) = try await crawl(feeds) { path, _ in
            // So that the first is in while the last is still to be asked for.
            if path != "/s/1" { Thread.sleep(forTimeInterval: 0.02) }
            return nil
        }
        #expect(titles(in: index)["S20"] == ["b20"])
        #expect(index.series.count == 20)
        #expect(requests["/s/20"]?.tries == 1)
    }

    /// The first series has a second page, or a list below it, that must not take the place of a later series.
    @Test(arguments: [nil, "next page", "list below"] as [String?])
    func testLimitInsideALevelIsReported(more: String?) async throws {
        var feeds = Self.catalog(ofSeries: 20)
        feeds["/s/1/more"] = StubFeed(books: ["b1-2"])
        if more == "next page" { feeds["/s/1"]?.next = "/s/1/more" }
        if more == "list below" { feeds["/s/1"]?.links = [("More", "/s/1/more")] }
        let (index, requests) = try await crawl(feeds, maxFeeds: 12) { path, _ in
            // So that the first is in while others are still to be asked for.
            if path != "/s/1" { Thread.sleep(forTimeInterval: 0.02) }
            return nil
        }
        #expect(index.gaps == OPDSCrawlGaps(reachedLimit: true))
        #expect(requests.values.map(\.tries).reduce(0, +) == 12)
        let lists = (1...11).map { "/s/\($0)" }
        #expect(Set(requests.keys) == Set(["/opds"] + lists))
        #expect(index.volumes.map(\.title) == (1...11).map { "b\($0)" })
    }

    @Test func testAListCutOffByTheLimitIsReportedUnlessItWasRead() async throws {
        // The crawl takes each link to a section of the catalog, also a second one to the same list.
        var feeds = [
            "/opds": StubFeed(links: [("Books", "/a"), ("Works", "/b"), ("Works", "/b")]),
            "/a": StubFeed(books: ["a1"]), "/b": StubFeed(books: ["b1"]),
        ]
        let unread = try await crawl(feeds, maxFeeds: 2) { _, _ in nil }.index
        #expect(unread.volumes.map(\.title) == ["a1"])
        #expect(unread.gaps == OPDSCrawlGaps(reachedLimit: true))

        feeds["/a"] = StubFeed(redirect: "/b")
        let read = try await crawl(feeds, maxFeeds: 2) { _, _ in nil }.index
        #expect(read.volumes.map(\.title) == ["b1"])
        #expect(read.isComplete)
    }

    /// - Parameter levels: The lists that are asked for together, in the order of the catalog.
    @Test(arguments: [
        (
            komgaCatalog, "/opds/v2/catalog",
            [["/opds/v2/libraries/0000000COMICS", "/opds/v2/libraries/00000000MANGA"],
             ["/opds/v2/series/series-saga", "/opds/v2/series/series-hellboy"]]
        ),
        (
            stumpCatalog, "/opds/v2.0/catalog",
            [["/opds/v2.0/libraries/\(stumpMangaUUID)", "/opds/v2.0/libraries/\(stumpComicsUUID)"]]
        ),
    ])
    func testOrderOfAnswersDoesNotChangeTheIndex(catalog: [String: String], rootPath: String, levels: [[String]]) async throws {
        let feeds = catalog.mapValues { StubFeed(text: $0) }
        func answered(lastFirst: Bool) async throws -> OPDSLibraryIndex {
            let turns = Turns()
            return try await crawl(feeds, rootPath: rootPath) { path, _ in
                for level in levels {
                    guard let place = level.firstIndex(of: path) else { continue }
                    let previous = lastFirst ? place + 1 : place - 1
                    if level.indices.contains(previous) {
                        #expect(turns.wait(for: level[previous]))
                        // The turn comes before the answer is on its way.
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                }
                turns.noteTurn(of: path)
                return nil
            }.index
        }
        let inOrder = try await answered(lastFirst: false)
        let reversed = try await answered(lastFirst: true)
        #expect(reversed.series.map(\.id) == inOrder.series.map(\.id))
        #expect(reversed.series.map(\.title) == inOrder.series.map(\.title))
        #expect(reversed.volumes.map(\.id) == inOrder.volumes.map(\.id))
        #expect(reversed.volumes.map(\.seriesID) == inOrder.volumes.map(\.seriesID))
        #expect(reversed.seriesLibraryIDs == inOrder.seriesLibraryIDs)
        #expect(!inOrder.seriesLibraryIDs.isEmpty)
    }

    // MARK: - Finished Series

    /// Crawls a catalog as `crawl` does, and returns the series that it hands over.
    private func finishedSeries(
        of feeds: [String: StubFeed],
        maxPagesPerFeed: Int = 2_000,
        maxDepth: Int = 8,
        rootPath: String = "/opds",
        failure: @escaping @Sendable (_ path: String, _ requests: [String: RequestCount]) -> StubFailure? = { _, _ in nil },
        libraryToReadFirst: @escaping @Sendable () async -> String? = { nil }
    ) async throws -> (index: OPDSLibraryIndex, finished: [OPDSFinishedSeries]) {
        let finished = LockedBox<[OPDSFinishedSeries]>([])
        let (index, _) = try await crawl(
            feeds,
            maxDepth: maxDepth,
            maxPagesPerFeed: maxPagesPerFeed,
            seriesFinished: { series in finished.modify { $0.append(series) } },
            rootPath: rootPath,
            libraryToReadFirst: libraryToReadFirst,
            failure: failure
        )
        return (index, finished.get())
    }

    /// The titles of the volumes of each series, in the order in which the crawl handed them over.
    private func titles(in finished: [OPDSFinishedSeries]) -> [[String]] {
        finished.map { [$0.series.title] + $0.volumes.map(\.title) }
    }

    @Test func testFinishedSeriesComesWhileTheLastListIsHeldBack() async throws {
        let turns = Turns()
        let othersCameFirst = LockedBox(false)
        let index = try await crawl(
            Self.threeSeries,
            seriesFinished: { turns.noteTurn(of: $0.series.title) }
        ) { path, _ in
            if path == "/s/3" { othersCameFirst.set(turns.wait(for: "One") && turns.wait(for: "Two")) }
            return nil
        }.index
        #expect(othersCameFirst.get())
        #expect(turns.wait(for: "Three"))
        #expect(index.isComplete)
    }

    /// These libraries have no list of all their series, and link to each one themselves.
    @Test(arguments: [
        (kavitaCatalog, "/opds/v1.2/catalog", "/opds/v1.2/series/naruto", ["Batman", "Naruto"]),
        (komgaAtomCatalog, "/opds/v1.2/catalog", "/opds/v1.2/series/C2",
         ["Series 001", "Series 002", "Series 101", "Series 102"]),
    ])
    func testSeriesThatALibraryLinksToComeWhileTheLastListIsHeldBack(
        catalog: [String: String], rootPath: String, last: String, series: [String]
    ) async throws {
        let turns = Turns()
        let othersCameFirst = LockedBox(false)
        let finished = LockedBox<[String]>([])
        let index = try await crawl(
            catalog.mapValues { StubFeed(text: $0) },
            seriesFinished: { one in
                finished.modify { $0.append(one.series.title) }
                turns.noteTurn(of: one.series.title)
            },
            rootPath: rootPath
        ) { path, _ in
            if path == last { othersCameFirst.set(series.dropLast().allSatisfy { turns.wait(for: $0) }) }
            return nil
        }.index
        #expect(othersCameFirst.get())
        #expect(finished.get() == series)
        #expect(index.isComplete)
    }

    @Test func testSeriesOfTwoPagesComesOnceAndWhole() async throws {
        var feeds = Self.threeSeries
        feeds["/s/1"]?.next = "/s/1?page=2"
        feeds["/s/1?page=2"] = StubFeed(books: ["b1-2"], links: [("", "/s/1/more")])
        feeds["/s/1/more"] = StubFeed(books: ["b1-3"])
        let (index, finished) = try await finishedSeries(of: feeds)
        #expect(titles(in: finished) == [["One", "b1", "b1-2", "b1-3"], ["Two", "b2"], ["Three", "b3"]])
        #expect(finished.map(\.series.volumeCount) == [3, 1, 1])
        #expect(finished.map(\.series.id) == index.series.map(\.id))
        #expect(finished.allSatisfy { $0.libraries.isEmpty })
    }

    @Test func testBooksOfAPreviewGroupWaitForTheirSeries() async throws {
        var feeds = Self.threeSeries
        let latest = StubFeed(books: ["b1-2"]).json
        feeds["/opds"]?.groups = "[\(latest.replacingOccurrences(of: "Feed", with: "Latest Books"))]"
        feeds["/s/1"]?.books = ["b1", "b1-2", "b1-3"]
        let (index, finished) = try await finishedSeries(of: feeds)
        // The order is that of the index, where the book of the group comes first.
        #expect(titles(in: finished) == [["One", "b1-2", "b1", "b1-3"], ["Two", "b2"], ["Three", "b3"]])
        #expect(index.volumes.map(\.title) == ["b1-2", "b1", "b1-3", "b2", "b3"])
    }

    @Test(arguments: [false, true])
    func testSeriesWithAFailedPageIsNotHandedOver(answersLater: Bool) async throws {
        var feeds = Self.threeSeries
        feeds["/s/1"]?.next = "/s/1?page=2"
        feeds["/s/1?page=2"] = StubFeed(books: ["b1-2"], next: "/s/1?page=3")
        feeds["/s/1?page=3"] = StubFeed(books: ["b1-3"])
        let (index, finished) = try await finishedSeries(of: feeds) { path, requests in
            guard path == "/s/1?page=2" else { return nil }
            guard answersLater else { return .status(500) }
            return requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(titles(in: finished) == [["Two", "b2"], ["Three", "b3"]])
        #expect(titles(in: index)["One"] == (answersLater ? ["b1", "b1-2", "b1-3"] : ["b1"]))
        #expect(index.gaps.failedFeeds == (answersLater ? 0 : 1))
    }

    /// The groups of a feed that has one link in one group, for links that the crawl does not follow.
    private static func groupOfOneLink(to address: String, attributes: String) -> String {
        #"[{"metadata":{"title":"Volumes"},"navigation":[{"title":"More","href":"\#(address)",\#(attributes)}]}]"#
    }

    /// Each of the first two series lacks something, so that the crawl knows of such a gap already when it comes to
    /// the second. What is below them has no name of its own, or it would be another series.
    @Test(arguments: [
        "unanswered list below", "failed list below", "unreadable book", "cut-off group", "page beyond the limit",
        "list below the last level", "list on a server at its limit", "page on a server at its limit",
        "templated link", "link to a web page", "link to a web page beside a list of all series",
    ])
    func testSeriesWithAGapIsNotHandedOver(gap: String) async throws {
        var feeds = Self.threeSeries
        for path in ["/s/1", "/s/2"] {
            switch gap {
            case "unanswered list below", "failed list below", "list below the last level":
                feeds[path]?.links = [("", "\(path)/more")]
                feeds["\(path)/more"] = StubFeed(books: ["\(path) more"], links: [("", "\(path)/last")])
                feeds["\(path)/last"] = StubFeed(books: ["\(path) last"])
            case "unreadable book": feeds[path]?.groups = #"[{"metadata":{"title":"Books"},"publications":[5]}]"#
            case "cut-off group": feeds[path]?.groups = #"[{"metadata":{"title":"Books","numberOfItems":9}}]"#
            case "page beyond the limit": feeds[path]?.next = "/s/more"
            case "templated link":
                feeds[path]?.groups = Self.groupOfOneLink(
                    to: "\(path)/more{?page}", attributes: #""templated":true,"type":"application/opds+json""#
                )
            case "link to a web page":
                feeds[path]?.groups = Self.groupOfOneLink(to: "\(path)/more", attributes: #""type":"text/html""#)
            case "link to a web page beside a list of all series":
                feeds[path]?.groups = Self.groupOfOneLink(to: "\(path)/more", attributes: #""type":"text/html""#)
                feeds[path]?.links = [("All Series", "\(path)/all")]
                feeds["\(path)/all"] = StubFeed()
            default:
                if path == "/s/2", gap == "page on a server at its limit" {
                    feeds[path]?.next = "https://<linked>\(path)/1"
                    continue
                }
                // The first asks the linked server for more lists than a crawl may.
                let lists = path == "/s/1" ? 201 : 1
                feeds[path]?.links = (1...lists).map { ("", "https://<linked>\(path)/\($0)") }
                for number in 1...lists { feeds["\(path)/\(number)"] = StubFeed(books: ["\(path) \(number)"]) }
            }
        }
        let (index, finished) = try await finishedSeries(
            of: feeds,
            maxPagesPerFeed: gap == "page beyond the limit" ? 1 : 2_000,
            maxDepth: gap == "list below the last level" ? 3 : 8
        ) { path, requests in
            guard path.hasSuffix("/more") else { return nil }
            if gap == "failed list below" { return .status(500) }
            return gap == "unanswered list below" && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(titles(in: finished) == [["Three", "b3"]])
        #expect(index.series.map(\.title) == ["One", "Two", "Three"])
        #expect(!index.isComplete)
    }

    /// The first series has no book of its own, so that only what is read again by itself names it.
    @Test(arguments: ["later page", "list below", "list of lists below"])
    func testAPartOfASeriesThatIsReadAgainIsNotHandedOver(part: String) async throws {
        var feeds = Self.threeSeries
        // By its address the last of these is a list of series, and what it leads to could pass for one.
        let lost = part == "list of lists below" ? "/s/1/series" : "/s/1/more"
        feeds["/s/1"] = part == "later page" ? StubFeed(next: lost) : StubFeed(links: [("", lost)])
        feeds[lost] = part == "list of lists below" ? StubFeed(links: [("", "/s/1/last")]) : StubFeed(books: ["b1"])
        feeds["/s/1/last"] = StubFeed(books: ["b1"])
        let (index, finished) = try await finishedSeries(of: feeds) { path, requests in
            path == lost && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(titles(in: finished) == [["Two", "b2"], ["Three", "b3"]])
        #expect(titles(in: index)["One"] == ["b1"])
        #expect(index.gaps == Self.readLate)
    }

    /// The second series leads to a list that the first led to before, and that was not read then.
    @Test(
        arguments: ["link", "next page", "whole list of a group", "list of all series", "link to a web page"],
        ["no answer", "error", "limit of a linked server"]
    )
    func testSeriesThatLeadsToAListThatWasNotReadIsNotHandedOver(way: String, reason: String) async throws {
        var feeds = Self.threeSeries
        var shared = "/shared"
        if reason == "limit of a linked server" {
            shared = "https://<linked>/shared"
            // A linked server is asked for 200 lists, and six requests go out side by side, in any order. With five more
            // before it, the shared list goes out only when 200 have been asked for.
            for number in 1...205 {
                feeds["/s/1"]?.links.append(("", "https://<linked>/before/\(number)"))
                feeds["/before/\(number)"] = StubFeed()
            }
        }
        feeds["/s/1"]?.links.append(("", shared))
        feeds["/shared"] = StubFeed(books: ["shared"])
        switch way {
        case "link": feeds["/s/2"]?.links = [("", shared)]
        case "next page": feeds["/s/2"]?.next = shared
        case "whole list of a group":
            feeds["/s/2"]?.groups = "[\(Self.group("Volumes", links: [], total: 9, address: shared))]"
        case "link to a web page":
            feeds["/s/2"]?.groups = Self.groupOfOneLink(to: shared, attributes: #""type":"text/html""#)
        default: feeds["/s/2"]?.links = [("All Series", shared)]
        }
        let (index, finished) = try await finishedSeries(of: feeds) { path, requests in
            guard path == "/shared" else { return nil }
            if reason == "error" { return .status(500) }
            return reason == "no answer" && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(titles(in: finished) == [["Three", "b3"]])
        #expect(titles(in: index)["One"] == (reason == "no answer" ? ["b1", "shared"] : ["b1"]))
        #expect(titles(in: index)["Two"] == ["b2"])
        #expect(!index.isComplete)
        #expect(index.gaps.hidesNothing == (reason == "no answer"))
    }

    /// The first series uses up what a linked server is asked for, so that the second is refused its next page.
    @Test(arguments: ["link", "next page"])
    func testSeriesThatLeadsToARefusedPageIsNotHandedOver(way: String) async throws {
        var feeds = Self.threeSeries
        for number in 1...201 {
            feeds["/s/1"]?.links.append(("", "https://<linked>/before/\(number)"))
            feeds["/before/\(number)"] = StubFeed()
        }
        let page = "https://<linked>/page"
        feeds["/s/2"]?.next = page
        if way == "link" { feeds["/s/3"]?.links = [("", page)] } else { feeds["/s/3"]?.next = page }
        feeds["/series"]?.links.append(("Four", "/s/4"))
        feeds["/s/4"] = StubFeed(books: ["b4"])
        let (index, finished) = try await finishedSeries(of: feeds)
        #expect(titles(in: finished) == [["Four", "b4"]])
        #expect(titles(in: index) == ["One": ["b1"], "Two": ["b2"], "Three": ["b3"], "Four": ["b4"]])
    }

    @Test func testLinksBetweenSeriesHoldBackNone() async throws {
        var feeds = Self.threeSeries
        feeds["/s/1"]?.links = [("Next", "/s/2")]
        feeds["/s/2"]?.links = [("Before", "/s/1"), ("Next", "/s/3")]
        // The crawl does not follow this link, but it has read the list at that address.
        feeds["/s/3"]?.groups = Self.groupOfOneLink(to: "/s/1", attributes: #""type":"text/html""#)
        let (index, finished) = try await finishedSeries(of: feeds)
        #expect(titles(in: finished) == [["One", "b1"], ["Two", "b2"], ["Three", "b3"]])
        #expect(index.isComplete)
    }

    /// Books by one author can be a part of a series, also where they stand beside the series.
    @Test func testSelectionBesideTheSeriesIsNotHandedOver() async throws {
        var feeds = Self.threeSeries
        feeds["/series"]?.groups = "[\(Self.group("Authors", links: [("Ann", "/authors/1")]))]"
        feeds["/authors/1"] = StubFeed(books: ["a1"], seriesNames: ["a1": "Four"])
        let (index, finished) = try await finishedSeries(of: feeds)
        #expect(titles(in: finished) == [["One", "b1"], ["Two", "b2"], ["Three", "b3"]])
        #expect(titles(in: index)["Four"] == ["a1"])
    }

    /// A selection has one of the two books of a series, in a list that passes for that series and is read before it.
    @Test(
        arguments: ["group", "whole list of a group", "link known by its address", "link known by its title"],
        ["group", "link"]
    )
    func testSeriesBelowASelectionIsNotHandedOver(selection: String, below: String) async throws {
        var feeds = Self.twoLibraries
        var library = StubFeed()
        var series = [(title: "One", href: "/s/1"), (title: "Two", href: "/s/2")]
        var selections: [String] = []
        switch selection {
        case "group": selections = [Self.group("By rating", links: [("Five", "/ratings/5")], address: "/ratings")]
        case "whole list of a group":
            selections = [Self.group("By rating", links: [], total: 9, address: "/ratings")]
            // Such a list is read after the links beside it, so only the next library leads to the whole series.
            series.removeFirst()
        case "link known by its address": library.links = [("ratings", "/ratings")]
        default: library.links = [("Authors", "/ratings/5")]
        }
        let groups = selections + [Self.group("Series", links: series)]
        library.groups = "[\(groups.joined(separator: ","))]"
        feeds["/libraries/a"] = library
        feeds["/libraries/b/series"]?.links = [("One", "/s/1"), ("Three", "/s/3")]
        feeds["/ratings"] = StubFeed(links: [("Five", "/ratings/5")])
        if below == "group" {
            feeds["/ratings/5"] = StubFeed(groups: "[\(Self.group("Series", links: [("One", "/ratings/5/one")]))]")
        } else {
            feeds["/ratings/5"] = StubFeed(links: [("Series", "/ratings/5/series")])
            feeds["/ratings/5/series"] = StubFeed(links: [("One", "/ratings/5/one")])
        }
        feeds["/ratings/5/one"] = StubFeed(books: ["b1"], seriesNames: ["b1": "One"])
        feeds["/s/1"] = StubFeed(books: ["b1", "b1-2"], seriesNames: ["b1": "One", "b1-2": "One"])
        let (index, finished) = try await finishedSeries(of: feeds)
        #expect(finished.count == 3)
        #expect(Set(titles(in: finished)) == [["One", "b1", "b1-2"], ["Two", "b2"], ["Three", "b3"]])
        #expect(index.isComplete)
    }

    /// Only the query tells that the list is a selection. It has one of the two books of a series, in a list that passes
    /// for that series and is read before it.
    @Test(arguments: ["link", "list of all series"])
    func testSeriesBelowAFacetQueryIsNotHandedOver(way: String) async throws {
        var feeds = Self.threeSeries
        if way == "link" {
            feeds["/opds"] = StubFeed(links: [("Viz", "/browse?publisher=Viz"), ("Manga", "/manga")])
            feeds["/browse?publisher=Viz"] = StubFeed(links: [("Series", "/viz/series")])
            feeds["/viz/series"] = StubFeed(links: [("One", "/viz/one")])
            feeds["/manga"] = StubFeed(links: [("Series", "/series")])
        } else {
            feeds["/opds"] = StubFeed(links: [("All Series", "/series?publisher=Viz"), ("Series", "/series")])
            feeds["/series?publisher=Viz"] = StubFeed(links: [("One", "/viz/one")])
        }
        feeds["/viz/one"] = StubFeed(books: ["b1"], seriesNames: ["b1": "One"])
        feeds["/s/1"] = StubFeed(books: ["b1", "b1-2"], seriesNames: ["b1": "One", "b1-2": "One"])
        let (index, finished) = try await finishedSeries(of: feeds)
        #expect(titles(in: finished) == [["One", "b1", "b1-2"], ["Two", "b2"], ["Three", "b3"]])
        #expect(index.isComplete)
    }

    /// Calibre-Web and COPS split a long list of series this way, which is no selection.
    @Test func testSeriesBelowALetterAreHandedOver() async throws {
        var feeds = Self.threeSeries
        feeds["/series"] = StubFeed(links: [("O", "/series/letter/O"), ("T", "/series/letter/T")])
        feeds["/series/letter/O"] = StubFeed(links: [("One", "/s/1")])
        feeds["/series/letter/T"] = StubFeed(links: [("Two", "/s/2"), ("Three", "/s/3")])
        let (index, finished) = try await finishedSeries(of: feeds)
        #expect(titles(in: finished) == [["One", "b1"], ["Two", "b2"], ["Three", "b3"]])
        #expect(index.seriesCount == .init(read: 3, listed: 3))
    }

    /// The list beside the series of the library has one of the two books of a series, and is read before it.
    @Test func testListBesideTheSeriesOfALibraryIsNotHandedOver() async throws {
        var feeds = Self.twoLibraries
        feeds["/libraries/a"] = StubFeed(links: [
            ("Latest series", "/series/latest"), ("One", "/series/1"), ("Two", "/series/2"),
        ])
        feeds["/series/latest"] = StubFeed(books: ["a2"], seriesNames: ["a2": "Two"])
        feeds["/series/1"] = StubFeed(books: ["a1"], seriesNames: ["a1": "One"])
        feeds["/series/2"] = StubFeed(books: ["a2", "a2-2"], seriesNames: ["a2": "Two", "a2-2": "Two"])
        let (index, finished) = try await finishedSeries(of: feeds)
        #expect(titles(in: finished) == [["One", "a1"], ["Two", "a2", "a2-2"], ["Shared", "x1"], ["Three", "b3"]])
        #expect(index.isComplete)
    }

    @Test func testListWithBooksOfTwoSeriesIsNotHandedOver() async throws {
        var feeds = Self.threeSeries
        feeds["/s/1"] = StubFeed(books: ["b1", "c1"], seriesNames: ["c1": "Crossover"])
        let (index, finished) = try await finishedSeries(of: feeds)
        #expect(titles(in: finished) == [["Two", "b2"], ["Three", "b3"]])
        #expect(titles(in: index) == ["One": ["b1"], "Crossover": ["c1"], "Two": ["b2"], "Three": ["b3"]])
    }

    /// A list without a title names no series.
    @Test(arguments: [["b1"], ["b1", "c1"]])
    func testBooksWithoutASeriesAreNotHandedOver(books: [String]) async throws {
        var feeds = Self.threeSeries
        feeds["/series"]?.links[0].title = ""
        feeds["/s/1"]?.books = books
        let (index, finished) = try await finishedSeries(of: feeds)
        #expect(titles(in: finished) == [["Two", "b2"], ["Three", "b3"]])
        #expect(index.series.filter { $0.itemKind == .book }.map(\.title) == books)
    }

    /// As BookLore has them when it lists no series. A list read later can still name the series of such a book.
    @Test func testFlatLibrariesHandOverNothing() async throws {
        var feeds = Self.twoLibraries
        feeds["/libraries/a"] = StubFeed(books: ["b1", "b2"])
        feeds["/libraries/b"] = StubFeed(books: ["b3"])
        let (index, finished) = try await finishedSeries(of: feeds)
        #expect(finished.isEmpty)
        #expect(index.volumes.map(\.title) == ["b1", "b2", "b3"])
        #expect(index.libraries.count == 2)
    }

    @Test func testSeriesInTwoLibrariesIsHandedOverOnce() async throws {
        let (index, finished) = try await finishedSeries(of: Self.twoLibraries)
        #expect(titles(in: finished) == [["One", "b1"], ["Two", "b2"], ["Shared", "x1"], ["Three", "b3"]])
        #expect(finished.map { $0.libraries.map(\.name) } == [["Manga"], ["Manga"], ["Manga"], ["Comics"]])
        let shared = try #require(finished.first { $0.series.title == "Shared" })
        #expect(index.seriesLibraryIDs[shared.series.id] == Set(index.libraries.map(\.id)))
        #expect(index.libraries.count == 2)
    }

    /// The second list has books that the first lacks, and with a gap in the first it is only a part of the series.
    @Test(arguments: [true, false])
    func testASecondListOfASeriesIsNotHandedOver(isFirstWhole: Bool) async throws {
        var feeds = Self.threeSeries
        feeds["/s/1"]?.seriesNames = ["b1": "One"]
        feeds["/s/2"] = StubFeed(books: ["b1 more"], seriesNames: ["b1 more": "One"])
        if !isFirstWhole { feeds["/s/1"]?.next = "/missing" }
        let (index, finished) = try await finishedSeries(of: feeds)
        #expect(titles(in: finished) == (isFirstWhole ? [["One", "b1"]] : []) + [["Three", "b3"]])
        #expect(titles(in: index) == ["One": ["b1", "b1 more"], "Three": ["b3"]])
    }

    @Test(arguments: serverCatalogs)
    func testHandingSeriesOverChangesNothingElse(catalog: [String: String], rootPath: String, series: [String]) async throws {
        let feeds = catalog.mapValues { StubFeed(text: $0) }
        let finished = LockedBox<[String]>([])
        let handingOver = try await crawl(
            feeds,
            seriesFinished: { one in finished.modify { $0.append(one.series.title) } },
            rootPath: rootPath
        ) { _, _ in nil }
        let plain = try await crawl(feeds, rootPath: rootPath) { _, _ in nil }
        #expect(finished.get() == series)
        #expect(handingOver.requests.mapValues(\.tries) == plain.requests.mapValues(\.tries))
        // Each crawl has a host of its own, so their whole addresses differ.
        func remotePaths(in index: OPDSLibraryIndex) -> [String?] { index.editions.map { $0.remoteURL?.path } }
        #expect(remotePaths(in: handingOver.index) == remotePaths(in: plain.index))
        #expect(handingOver.index.series.map(\.id) == plain.index.series.map(\.id))
        #expect(handingOver.index.series.map(\.title) == plain.index.series.map(\.title))
        #expect(handingOver.index.volumes.map(\.id) == plain.index.volumes.map(\.id))
        #expect(handingOver.index.volumes.map(\.seriesID) == plain.index.volumes.map(\.seriesID))
        #expect(handingOver.index.libraries == plain.index.libraries)
        #expect(handingOver.index.seriesLibraryIDs == plain.index.seriesLibraryIDs)
        #expect(handingOver.index.seriesCount == plain.index.seriesCount)
        #expect(handingOver.index.feedCount == plain.index.feedCount)
        #expect(handingOver.index.gaps == plain.index.gaps)
    }

    /// Such a list may only repeat a part of what the crawl reads elsewhere.
    @Test func testSeriesOfAListSetAsideIsNotHandedOver() async throws {
        var feeds = Self.threeSeries
        feeds["/opds"]?.links.append(("More", "/more"))
        feeds["/more"] = StubFeed(links: [("All Series", "/more/series")])
        feeds["/more/series"] = StubFeed(links: [("Four", "/s/4")])
        feeds["/s/4"] = StubFeed(books: ["b4"])
        let (index, finished) = try await finishedSeries(of: feeds)
        #expect(titles(in: finished) == [["One", "b1"], ["Two", "b2"], ["Three", "b3"]])
        #expect(titles(in: index)["Four"] == ["b4"])
    }

    /// Catalogs as servers send them, each with the address of its root and the series that a crawl hands over.
    private static let serverCatalogs: [([String: String], String, [String])] = [
        (komgaCatalog, "/opds/v2/catalog", ["Saga", "Hellboy", "Yotsuba&!"]),
        (stumpCatalog, "/opds/v2.0/catalog", ["Akira", "Watchmen"]),
        (kavitaCatalog, "/opds/v1.2/catalog", ["Batman", "Naruto"]),
        (komgaAtomCatalog, "/opds/v1.2/catalog", ["Series 001", "Series 002", "Series 101", "Series 102"]),
        // Its libraries list books alone, so that this one comes from the list of all series.
        (bookLoreCatalog, "/opds/v2/catalog", ["Shared Saga"]),
    ]

    @Test(arguments: serverCatalogs)
    func testFinishedSeriesMatchTheIndex(catalog: [String: String], rootPath: String, series: [String]) async throws {
        let feeds = catalog.mapValues { StubFeed(text: $0) }
        let (index, finished) = try await finishedSeries(of: feeds, rootPath: rootPath)
        #expect(finished.map(\.series.title) == series)
        for one in finished {
            let inIndex = try #require(index.series.first { $0.id == one.series.id })
            #expect(one.series.title == inIndex.title)
            #expect(one.series.volumeCount == inIndex.volumeCount)
            #expect(one.volumes == index.volumes.filter { $0.seriesID == one.series.id })
            #expect(Set(one.libraries.map(\.id)) == index.seriesLibraryIDs[one.series.id])
        }
        #expect(index.isComplete)
    }

    // MARK: - The Library Read First

    /// All of an index that has to be the same for any order of its libraries, in its order. Each crawl has a host of
    /// its own, so addresses are given by their paths.
    private func summary(of index: OPDSLibraryIndex) -> [String] {
        index.series.map { series in
            let libraries = index.seriesLibraryIDs[series.id, default: []].sorted()
            return "series \(series.id), \(series.title), \(series.coverURL?.path ?? "no cover"), \(series.itemKind), "
                + "\(series.volumeCount) volumes, \(series.editionCount) editions, \(series.author ?? "no author"), "
                + "\(series.standaloneVolumeID ?? "no volume of its own"), in \(libraries)"
        } + index.volumes.map { volume in
            "volume \(volume.id) of \(volume.seriesID), \(volume.title), \(volume.coverURL?.path ?? "no cover"), "
                + "\(volume.author ?? "no author")"
        } + index.editions.map { edition in
            "edition \(edition.id), \(edition.label), \(edition.remoteURL?.path ?? "no address")"
        } + index.libraries.map { library in
            "library \(library.id), \(library.name), \(library.sortOrder)"
        } + ["\(index.gaps)", "\(index.feedCount) feeds", "\(String(describing: index.seriesCount))"]
    }

    /// The ID of the library at "/libraries/<key>".
    private static func libraryID(_ key: String) -> String {
        OPDSLibrary.makeID(sourceID: "s", remoteKey: key)
    }

    @Test func testWantedLibraryIsReadFirst() async throws {
        let (index, finished) = try await finishedSeries(
            of: Self.twoLibraries, libraryToReadFirst: { Self.libraryID("b") }
        )
        #expect(titles(in: finished) == [["Shared", "x1"], ["Three", "b3"], ["One", "b1"], ["Two", "b2"]])
        #expect(finished.map { $0.libraries.map(\.name) } == [["Comics"], ["Comics"], ["Manga"], ["Manga"]])
        #expect(index.isComplete)
    }

    @Test func testLibraryIsAskedForBeforeEachOne() async throws {
        var feeds = Self.twoLibraries
        feeds["/libraries"]?.links.append(("Novels", "/libraries/c"))
        feeds["/libraries/c"] = StubFeed(links: [("Series", "/libraries/c/series")])
        feeds["/libraries/c/series"] = StubFeed(links: [("Four", "/s/4")])
        feeds["/s/4"] = StubFeed(books: ["b4"])
        let questions = LockedBox(0)
        let (index, finished) = try await finishedSeries(of: feeds, libraryToReadFirst: {
            questions.modify { $0 += 1 }
            return questions.get() == 2 ? Self.libraryID("c") : nil
        })
        #expect(finished.map(\.series.title) == ["One", "Two", "Shared", "Four", "Three"])
        #expect(questions.get() == 3)
        #expect(index.volumes.map(\.title) == ["b1", "b2", "x1", "b3", "b4"])
        #expect(index.isComplete)
    }

    /// A list of series over OPDS 1.2, whose links can have covers.
    private static func atomSeries(_ entries: [(title: String, path: String, cover: String)]) -> StubFeed {
        let entries = entries.map { entry in
            "<entry><title>\(entry.title)</title><updated>2026-12-24T11:21:08Z</updated><id>\(entry.path)</id>"
                + #"<link type="image/jpeg" rel="http://opds-spec.org/image" href="https://<host>\#(entry.cover)"/>"#
                + #"<link type="application/atom+xml;profile=opds-catalog;kind=navigation" rel="subsection" "#
                + #"href="https://<host>\#(entry.path)"/></entry>"#
        }
        return StubFeed(text: """
        <feed xmlns="http://www.w3.org/2005/Atom"><id>series</id><title>Series</title>\
        <updated>2026-12-24T11:21:08Z</updated>\(entries.joined())</feed>
        """)
    }

    /// Changes to `twoLibraries` with which the order of reading could show in the index.
    private static func twoLibraries(with change: String) -> [String: StubFeed] {
        var feeds = twoLibraries
        switch change {
        case "another title and cover in each":
            feeds["/libraries/a/series"] = atomSeries([("One", "/s/1", "/covers/1"), ("Shared", "/s/shared", "/covers/a")])
            feeds["/libraries/b/series"] = atomSeries([("Common", "/s/shared", "/covers/b"), ("Three", "/s/3", "/covers/3")])
        case "a book in two series":
            feeds["/s/3"]?.books = ["b1", "b3"]
        case "books only":
            feeds["/opds"]?.links.append(("Series", "/series"))
            feeds["/libraries/a"] = StubFeed(books: ["b1", "b2"])
            feeds["/libraries/b"] = StubFeed(books: ["b3", "b1"])
            feeds["/series"] = StubFeed(links: [("Saga", "/series/saga")])
            feeds["/series/saga"] = StubFeed(books: ["b3", "b1"])
        case "lists set aside":
            feeds["/libraries/a"]?.links += [("Extras A", "/extras/a"), ("Extras", "/extras/shared")]
            feeds["/libraries/b"]?.links += [("Extras", "/extras/shared"), ("Extras B", "/extras/b")]
            feeds["/extras/a"] = StubFeed(books: ["e1"])
            feeds["/extras/shared"] = StubFeed(books: ["e2"], links: [("Four", "/s/4")])
            feeds["/extras/b"] = StubFeed(books: ["e3"], links: [("Also four", "/s/4")])
            feeds["/s/4"] = StubFeed(books: ["b4"])
        case "a list below a selection":
            feeds["/libraries/a/series"]?.links = [("One", "/s/1"), ("Set", "/s/set")]
            feeds["/libraries/b"] = StubFeed(links: [("Authors", "/authors"), ("Three", "/s/3")])
            feeds["/authors"] = StubFeed(links: [("Ann", "/authors/1")])
            feeds["/authors/1"] = StubFeed(links: [("Set", "/s/set")])
            feeds["/s/set"] = StubFeed(books: ["c1"], links: [("Part", "/s/set/part")])
            feeds["/s/set/part"] = StubFeed(books: ["c2"])
        case "a list below a series of each":
            feeds["/s/1"]?.links = [("Nested", "/s/nested")]
            feeds["/s/shared"]?.links = [("Below", "/s/nested")]
            feeds["/s/nested"] = StubFeed(books: ["n1"])
        case "links to each other":
            feeds["/libraries/a/series"]?.links.append(("Comics", "/libraries/b"))
            feeds["/libraries/b/series"]?.links.append(("Manga", "/libraries/a"))
        case "an address that redirects":
            // Read by its other address, the series is passed over in Manga, so that only the second way through the
            // libraries comes to its own.
            feeds["/libraries/b/series"]?.links = [("Old", "/s/old"), ("Three", "/s/3")]
            feeds["/s/old"] = StubFeed(redirect: "/s/shared")
        case "lists of two pages":
            feeds["/libraries/b/series"]?.next = "/libraries/b/series?page=2"
            feeds["/libraries/b/series?page=2"] = StubFeed(links: [("Two again", "/s/2"), ("Four", "/s/4")])
            feeds["/s/4"] = StubFeed(books: ["b4"])
            feeds["/s/shared"]?.next = "/s/shared?page=2"
            feeds["/s/shared?page=2"] = StubFeed(books: ["x2"])
        default:
            #expect(change == "nothing")
        }
        return feeds
    }

    @Test(arguments: [
        "nothing", "another title and cover in each", "a book in two series", "books only", "lists set aside",
        "a list below a selection", "a list below a series of each", "links to each other", "lists of two pages",
        "an address that redirects",
    ])
    func testOrderOfLibrariesDoesNotChangeTheResult(change: String) async throws {
        try await expectTheSameResultForEachLibraryFirst(of: Self.twoLibraries(with: change))
    }

    @Test(arguments: serverCatalogs)
    func testOrderOfLibrariesDoesNotChangeTheIndexOfAServer(
        catalog: [String: String], rootPath: String, series: [String]
    ) async throws {
        try await expectTheSameResultForEachLibraryFirst(of: catalog.mapValues { StubFeed(text: $0) }, rootPath: rootPath)
    }

    private func expectTheSameResultForEachLibraryFirst(
        of feeds: [String: StubFeed], rootPath: String = "/opds"
    ) async throws {
        let inOrder = try await crawl(feeds, rootPath: rootPath) { _, _ in nil }
        #expect(inOrder.index.libraries.count > 1)
        #expect(inOrder.index.isComplete)
        for library in inOrder.index.libraries {
            let id = library.id
            let early = try await crawl(feeds, rootPath: rootPath, libraryToReadFirst: { id }) { _, _ in nil }
            #expect(summary(of: early.index) == summary(of: inOrder.index), "\(library.name) first")
            #expect(early.requests.mapValues(\.tries) == inOrder.requests.mapValues(\.tries), "\(library.name) first")
        }
    }

    /// The server can have removed the library that is chosen in the app.
    @Test func testUnknownLibraryChangesNothing() async throws {
        let reports = LockedBox<[OPDSCrawlProgress]>([])
        let finished = LockedBox<[String]>([])
        let (index, requests) = try await crawl(
            Self.twoLibraries,
            reportProgress: { report in reports.modify { $0.append(report) } },
            seriesFinished: { series in finished.modify { $0.append(series.series.title) } },
            libraryToReadFirst: { Self.libraryID("gone") }
        ) { _, _ in nil }
        let inOrder = try await progress(of: Self.twoLibraries)
        #expect(finished.get() == ["One", "Two", "Shared", "Three"])
        #expect(stages(of: reports.get()) == stages(of: inOrder.reports))
        #expect(requests.values.allSatisfy { $0.tries == 1 })
        #expect(summary(of: index) == summary(of: inOrder.index))
    }

    @Test func testWantedLibraryWithoutAnswerIsReadAgain() async throws {
        func read(first library: String?) async throws -> (index: OPDSLibraryIndex, requests: [String: RequestCount]) {
            try await crawl(Self.twoLibraries, libraryToReadFirst: { library }) { path, requests in
                path == "/libraries/b" && requests[path]!.reads == 1 ? .noAnswer : nil
            }
        }
        let (index, requests) = try await read(first: Self.libraryID("b"))
        #expect(titles(in: index) == ["One": ["b1"], "Two": ["b2"], "Shared": ["x1"], "Three": ["b3"]])
        #expect(index.gaps == Self.readLate)
        #expect(requests.filter { $0.value.reads != 1 }.keys.sorted() == ["/libraries/b"])
        #expect(summary(of: index) == summary(of: try await read(first: nil).index))
    }

    /// The limit is used up when the crawl comes to the list of the other library.
    @Test func testWantedLibraryIsReadWithinTheLimit() async throws {
        let (index, requests) = try await crawl(
            Self.twoLibraries, maxFeeds: 7, libraryToReadFirst: { Self.libraryID("b") }
        ) { _, _ in nil }
        #expect(titles(in: index) == ["Shared": ["x1"], "Three": ["b3"]])
        #expect(index.gaps == OPDSCrawlGaps(reachedLimit: true))
        #expect(index.feedCount == 7)
        #expect(requests.values.map(\.tries).reduce(0, +) == 7)
    }

    /// More libraries than are asked for at once, and room for one of them.
    @Test func testWantedLibraryIsAskedForBeforeTheOthers() async throws {
        var feeds = [
            "/opds": StubFeed(links: [("Libraries", "/libraries")]),
            "/libraries": StubFeed(links: (1...10).map { ("Library \($0)", "/libraries/\($0)") }),
        ]
        for number in 1...10 { feeds["/libraries/\(number)"] = StubFeed(books: ["b\(number)"]) }
        let (index, requests) = try await crawl(
            feeds, maxFeeds: 3, libraryToReadFirst: { Self.libraryID("10") }
        ) { _, _ in nil }
        #expect(requests.keys.sorted() == ["/libraries", "/libraries/10", "/opds"])
        #expect(index.volumes.map(\.title) == ["b10"])
        #expect(index.gaps == OPDSCrawlGaps(reachedLimit: true))
    }

    /// Lists below the first series are refused to leave room for the other series, and nothing else tells of that.
    @Test(arguments: [nil, "b"] as [String?])
    func testLimitOfALinkedServerIsReportedForAnyOrder(first: String?) async throws {
        var feeds = Self.twoLibraries
        feeds["/libraries/b/series"]?.links = (1...190).map { ("S\($0)", "https://<linked>/l/\($0)") }
        for number in 1...190 { feeds["/l/\(number)"] = StubFeed(books: ["l\(number)"]) }
        feeds["/l/1"]?.links = (1...20).map { ("Part \($0)", "https://<linked>/l/1/\($0)") }
        for number in 1...20 { feeds["/l/1/\(number)"] = StubFeed(books: ["part \(number)"]) }
        let (index, _) = try await crawl(feeds, libraryToReadFirst: { first.map(Self.libraryID) }) { _, _ in nil }
        #expect(index.volumes.filter { $0.title.hasPrefix("l") }.count == 190)
        #expect(index.volumes.filter { $0.title.hasPrefix("part") }.count < 20)
        #expect(index.gaps.limitedServers.count == 1)
        #expect(!index.isComplete)
    }

    /// The error that is told is the first in catalog order.
    @Test func testFailuresCountOnceWithALibraryReadEarly() async throws {
        func read(first library: String?) async throws -> OPDSLibraryIndex {
            try await crawl(Self.twoLibraries, libraryToReadFirst: { library }) { path, _ in
                switch path {
                case "/s/1": .status(500)
                case "/s/3": .status(404)
                default: nil
                }
            }.index
        }
        let early = try await read(first: Self.libraryID("b"))
        #expect(early.gaps == OPDSCrawlGaps(failedFeeds: 2, failureReason: "The server answered with error 500."))
        #expect(summary(of: early) == summary(of: try await read(first: nil)))
    }

    /// The series of both libraries has no book of its own, so that only what is read again by itself names it.
    @Test(arguments: ["later page", "list below"])
    func testAPartOfASeriesIsNotHandedOverWithALibraryReadEarly(part: String) async throws {
        var feeds = Self.twoLibraries
        let lost = "/s/shared/more"
        feeds["/s/shared"] = part == "later page" ? StubFeed(next: lost) : StubFeed(links: [("", lost)])
        feeds[lost] = StubFeed(books: ["x1"])
        let (index, finished) = try await finishedSeries(
            of: feeds,
            failure: { path, requests in path == lost && requests[path]!.reads == 1 ? .noAnswer : nil },
            libraryToReadFirst: { Self.libraryID("b") }
        )
        #expect(titles(in: finished) == [["Three", "b3"], ["One", "b1"], ["Two", "b2"]])
        #expect(titles(in: index)["Shared"] == ["x1"])
        #expect(index.gaps == Self.readLate)
    }

    @Test func testSeriesThatIsReadAgainIsHandedOverWithALibraryReadEarly() async throws {
        let (index, finished) = try await finishedSeries(
            of: Self.twoLibraries,
            failure: { path, requests in path == "/s/1" && requests[path]!.reads == 1 ? .noAnswer : nil },
            libraryToReadFirst: { Self.libraryID("b") }
        )
        #expect(titles(in: finished) == [["Shared", "x1"], ["Three", "b3"], ["Two", "b2"], ["One", "b1"]])
        #expect(index.gaps == Self.readLate)
    }

    @Test func testProgressOfALibraryReadEarlyIsToldOnce() async throws {
        let reports = LockedBox<[OPDSCrawlProgress]>([])
        let (index, _) = try await crawl(
            Self.twoLibraries,
            reportProgress: { report in reports.modify { $0.append(report) } },
            libraryToReadFirst: { Self.libraryID("b") }
        ) { _, _ in nil }
        #expect(stages(of: reports.get()) == [
            .catalog, .findingSeries(found: 2), .series(read: 0, listed: 2, library: "Comics"),
            .series(read: 1, listed: 2, library: "Comics"), .series(read: 2, listed: 2, library: "Comics"),
            .findingSeries(found: 3), .series(read: 1, listed: 3, library: "Manga"),
            .series(read: 2, listed: 3, library: "Manga"), .series(read: 3, listed: 3, library: "Manga"),
        ])
        #expect(index.seriesCount == .init(read: 5, listed: 5))
    }

    /// The crawl is cancelled when the last list is read, so that no request is left that would end with it.
    @Test func testCancellationEndsTheSecondWayThroughTheLibraries() async throws {
        let crawling = Task {
            try await crawl(
                Self.twoLibraries,
                seriesFinished: { series in
                    if series.series.title == "Two" { withUnsafeCurrentTask { $0?.cancel() } }
                },
                libraryToReadFirst: { Self.libraryID("b") }
            ) { _, _ in nil }.index.volumes.count
        }
        await #expect(throws: CancellationError.self) { try await crawling.value }
    }

    // MARK: - What Is Read of Each Series

    /// Each reading as text. Books have the names that the stub feeds give them, and "..." is for one that is not whole.
    private func readings(in index: OPDSLibraryIndex) -> [String] {
        let volumes = Set(index.volumes.map(\.id))
        #expect(index.readings.allSatisfy { $0.volumeIDs.isSubset(of: volumes) })
        return index.readings.map { reading in
            let library = index.libraries.first { $0.id == reading.entry.libraryID }?.name ?? reading.entry.libraryID
            let path = URL(string: reading.entry.address)?.path ?? ""
            let books = reading.volumeIDs.map { $0.replacingOccurrences(of: "s:vol:", with: "") }.sorted()
            return ([library, path, reading.entry.title + ":"] + books + (reading.isWhole ? [] : ["..."]))
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
    }

    /// A list of series over OPDS 1.2 with a date for each, unless that is empty. "<request>" in it stands for how often the
    /// list was asked for.
    private static func datedSeries(_ entries: [(title: String, path: String, date: String)]) -> StubFeed {
        let entries = entries.map { entry in
            "<entry><title>\(entry.title)</title>\(entry.date.isEmpty ? "" : "<updated>\(entry.date)</updated>")"
                + "<id>\(entry.path)</id><content>1 book</content>"
                + #"<link type="application/atom+xml;profile=opds-catalog;kind=navigation" rel="subsection" "#
                + #"href="https://<host>\#(entry.path)"/></entry>"#
        }
        return StubFeed(text: #"<feed xmlns="http://www.w3.org/2005/Atom"><title>Series</title>\#(entries.joined())</feed>"#)
    }

    @Test func testReadingsOfTwoLibraries() async throws {
        var feeds = Self.twoLibraries
        feeds["/libraries/a/series"] = Self.datedSeries([
            ("One", "/s/1", "2026-12-24"), ("Shared", "/s/shared", "2026-12-25"),
        ])
        feeds["/libraries/b/series"]?.links = [("Common", "/s/shared"), ("Three", "/s/3")]
        let (index, _) = try await crawl(feeds) { _, _ in nil }
        #expect(readings(in: index) == [
            "Manga /s/1 One: b1", "Manga /s/shared Shared: x1", "Comics /s/shared Common: x1", "Comics /s/3 Three: b3",
        ])
        #expect(index.readings.map(\.entry.updated) == ["2026-12-24", "2026-12-25", nil, nil])
        #expect(index.readings.map(\.entry.count) == [1, 1, nil, nil])
    }

    /// The list at the address of one library redirects to that of the other, which has read both of its pages.
    @Test func testReadingsOfASeriesWithTwoAddresses() async throws {
        var feeds = Self.twoLibraries
        feeds["/libraries/b/series"]?.links = [("Old", "/s/old")]
        feeds["/s/old"] = StubFeed(redirect: "/s/shared")
        feeds["/s/shared"]?.next = "/s/shared?page=2"
        feeds["/s/shared?page=2"] = StubFeed(books: ["x2"])
        let (index, _) = try await crawl(feeds) { _, _ in nil }
        #expect(readings(in: index) == [
            "Manga /s/1 One: b1", "Manga /s/2 Two: b2", "Manga /s/shared Shared: x1 x2", "Comics /s/old Old: x1 x2",
        ])
    }

    /// By its address one of the lists below is a list of series, and what it leads to is still a part of this one.
    @Test func testReadingOfASeriesWithListsBelow() async throws {
        var feeds = Self.threeSeries
        feeds["/s/1"]?.next = "/s/1?page=2"
        feeds["/s/1?page=2"] = StubFeed(books: ["b1-2"], links: [("More", "/s/1/more"), ("Parts", "/s/1/works")])
        feeds["/s/1/more"] = StubFeed(books: ["b1-3"])
        feeds["/s/1/works"] = StubFeed(links: [("Last", "/s/1/last")])
        feeds["/s/1/last"] = StubFeed(books: ["b1-4"])
        let (index, _) = try await crawl(feeds) { _, _ in nil }
        #expect(readings(in: index) == ["/s/1 One: b1 b1-2 b1-3 b1-4", "/s/2 Two: b2", "/s/3 Three: b3"])
    }

    /// Nothing is handed over of such series, but the crawl reads their lists like the others.
    @Test(arguments: ["list set aside", "selection"], [false, true])
    func testReadingsOfSeriesThatAreNotHandedOver(place: String, isHandingOver: Bool) async throws {
        var feeds = Self.threeSeries
        if place == "selection" {
            feeds["/series"]?.groups = "[\(Self.group("Authors", links: [("Ann", "/authors/1")]))]"
            feeds["/authors/1"] = StubFeed(links: [("All Series", "/more/series")])
        } else {
            feeds["/opds"]?.links.append(("More", "/more"))
            feeds["/more"] = StubFeed(links: [("All Series", "/more/series")])
        }
        feeds["/more/series"] = StubFeed(links: [("Four", "/s/4")])
        feeds["/s/4"] = StubFeed(books: ["b4"])
        let finished = LockedBox<[String]>([])
        let handOver: @Sendable (OPDSFinishedSeries) -> Void = { one in finished.modify { $0.append(one.series.title) } }
        let (index, _) = try await crawl(feeds, seriesFinished: isHandingOver ? handOver : nil) { _, _ in nil }
        #expect(finished.get() == (isHandingOver ? ["One", "Two", "Three"] : []))
        #expect(readings(in: index) == ["/s/1 One: b1", "/s/2 Two: b2", "/s/3 Three: b3", "/s/4 Four: b4"])
        #expect(index.otherListCount == 0)
    }

    /// Beside a list of all its parts, a series can have others, which the crawl reads after all series. The handover does
    /// not wait for them.
    @Test(arguments: [
        ("nothing", "/s/1 One: b1 b1-2 m1 m2"), ("answers late", "/s/1 One: b1 b1-2 m1 m2"),
        ("list of series", "/s/1 One: b1 b1-2 m1 m2"), ("sets one aside itself", "/s/1 One: b1 b1-2 m1 m2 m3"),
        ("error", "/s/1 One: b1 b1-2 ..."), ("no answer", "/s/1 One: b1 b1-2 ..."),
        ("limit", "/s/1 One: b1 b1-2 ..."), ("failed page", "/s/1 One: b1 b1-2 m1 ..."),
    ])
    func testReadingOfASeriesThatSetsAListAside(change: String, one: String) async throws {
        var feeds = Self.threeSeries
        let more = change == "list of series" ? "/s/1/works" : "/s/1/more"
        feeds["/s/1"]?.links = [("All Series", "/s/1/all"), ("More", more)]
        feeds["/s/1/all"] = StubFeed(books: ["b1-2"])
        feeds[more] = StubFeed(books: ["m1"], next: "/s/1/more?page=2")
        feeds["/s/1/more?page=2"] = StubFeed(books: ["m2"])
        if change == "list of series" {
            feeds[more] = StubFeed(books: ["m1"], links: [("Last", "/s/1/last")])
            feeds["/s/1/last"] = StubFeed(books: ["m2"])
        }
        if change == "sets one aside itself" {
            feeds["/s/1/more?page=2"]?.links = [("All Series", "/s/1/all"), ("Rest", "/s/1/rest")]
            feeds["/s/1/rest"] = StubFeed(books: ["m3"])
        }
        let finished = LockedBox<[OPDSFinishedSeries]>([])
        let (index, _) = try await crawl(
            feeds, maxFeeds: change == "limit" ? 6 : 20_000, seriesFinished: { one in finished.modify { $0.append(one) } }
        ) { path, requests in
            switch change {
            case "error": path == more ? .status(500) : nil
            case "no answer": path == more ? .noAnswer : nil
            case "answers late": path == more && requests[path]!.reads == 1 ? .noAnswer : nil
            case "failed page": path == "/s/1/more?page=2" ? .status(500) : nil
            default: nil
            }
        }
        #expect(readings(in: index) == [one, "/s/2 Two: b2", "/s/3 Three: b3"])
        #expect(index.otherListCount == 0)
        #expect(index.hasReadAllLists == (change != "limit"))
        #expect(titles(in: finished.get()) == [["One", "b1", "b1-2"], ["Two", "b2"], ["Three", "b3"]])
    }

    /// Two series set the same list aside. It is read once, for the first, but if it fails both lack it.
    @Test(arguments: [false, true])
    func testReadingsOfTwoSeriesThatSetTheSameListAside(fails: Bool) async throws {
        var feeds = Self.threeSeries
        for path in ["/s/1", "/s/2"] { feeds[path]?.links = [("All Series", "\(path)/all"), ("More", "/more")] }
        for path in ["/s/1/all", "/s/2/all"] { feeds[path] = StubFeed() }
        feeds["/more"] = StubFeed(books: ["m1"])
        let (index, _) = try await crawl(feeds) { path, _ in fails && path == "/more" ? .status(500) : nil }
        #expect(readings(in: index) == (fails
            ? ["/s/1 One: b1 ...", "/s/2 Two: b2 ...", "/s/3 Three: b3"]
            : ["/s/1 One: b1 m1", "/s/2 Two: b2", "/s/3 Three: b3"]))
        #expect(index.otherListCount == 0)
        #expect(index.hasReadAllLists)
    }

    /// Only a series whose own list is read late has all of its lists in that reading.
    @Test(arguments: [
        "failed page", "malformed entry", "page read late", "list below read late", "failed list", "own list read late",
    ])
    func testReadingWithAGapIsNotWhole(gap: String) async throws {
        var feeds = Self.threeSeries
        var lost = "/s/1/more"
        switch gap {
        case "malformed entry": feeds["/s/1"]?.groups = #"[{"metadata":{"title":"Books"},"publications":[5]}]"#
        case "list below read late": feeds["/s/1"]?.links = [("", lost)]
        case "failed list": lost = "/s/1"
        case "own list read late":
            feeds["/s/1"]?.next = lost
            lost = "/s/1"
        default: feeds["/s/1"]?.next = lost
        }
        feeds["/s/1/more"] = StubFeed(books: ["b1-2"])
        let (index, _) = try await crawl(feeds) { [lost] path, requests in
            guard path == lost else { return nil }
            return gap.hasSuffix("late") ? (requests[path]!.reads == 1 ? .noAnswer : nil) : .status(500)
        }
        #expect(!index.isComplete)
        let one = ["failed list": "/s/1 One: ...", "own list read late": "/s/1 One: b1 b1-2"][gap] ?? "/s/1 One: b1 ..."
        #expect(readings(in: index) == [one, "/s/2 Two: b2", "/s/3 Three: b3"])
    }

    @Test(arguments: [
        "nothing", "another title and cover in each", "a book in two series", "books only", "lists set aside",
        "a list below a selection", "a list below a series of each", "links to each other", "lists of two pages",
        "an address that redirects", "a link to a series that fails", "a list of series that fails",
        "a list that series set aside", "a list that series set aside and that fails",
    ])
    func testReadingsDoNotDependOnTheLibraryReadFirst(change: String) async throws {
        var feeds = Self.twoLibraries
        switch change {
        case "a link to a series that fails":
            // The second series is still to be read when the crawl comes to this link.
            feeds["/s/1"]?.links = [("Next", "/s/2")]
            feeds["/s/2"]?.status = 500
        case "a list of series that fails": feeds["/libraries/a/series"]?.status = 500
        case "a list that series set aside", "a list that series set aside and that fails":
            for path in ["/s/1", "/s/shared"] {
                feeds[path]?.links = [("All Series", "\(path)/all"), ("More", "/more")]
                feeds["\(path)/all"] = StubFeed(books: ["\(path) all"])
            }
            feeds["/more"] = StubFeed(books: ["m1"], status: change.hasSuffix("fails") ? 500 : 200)
        default: feeds = Self.twoLibraries(with: change)
        }
        let inOrder = try await crawl(feeds) { _, _ in nil }.index
        #expect(inOrder.libraries.count == 2)
        for library in inOrder.libraries {
            let id = library.id
            let early = try await crawl(feeds, libraryToReadFirst: { id }) { _, _ in nil }.index
            #expect(readings(in: early) == readings(in: inOrder), "\(library.name) first")
            #expect(early.otherListCount == inOrder.otherListCount, "\(library.name) first")
            #expect(early.hasReadAllLists == inOrder.hasReadAllLists, "\(library.name) first")
            #expect(early.datesAreOfTheRequest == inOrder.datesAreOfTheRequest, "\(library.name) first")
        }
    }

    /// The list set aside has three pages, and counts once also when later ones are read by themselves.
    @Test(arguments: [[], [2], [2, 3]])
    func testOtherLists(latePages: [Int]) async throws {
        var feeds = Self.threeSeries
        #expect(try await crawl(feeds).index.otherListCount == 0)
        let latest = StubFeed(books: ["b1"]).json.replacingOccurrences(of: "Feed", with: "Latest Books")
        feeds["/opds"]?.groups = "[\(latest)]"
        feeds["/opds"]?.links.append(("More", "/more"))
        feeds["/more"] = StubFeed(books: ["m1"], next: "/more?page=2")
        feeds["/more?page=2"] = StubFeed(books: ["m2"], next: "/more?page=3")
        feeds["/more?page=3"] = StubFeed(books: ["m3"])
        let (index, requests) = try await crawl(feeds) { path, requests in
            latePages.contains { path == "/more?page=\($0)" } && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect((2...3).filter { requests["/more?page=\($0)"]?.reads == 2 } == latePages)
        #expect(index.volumes.count == 6)
        #expect(index.otherListCount == 2)
    }

    @Test(arguments: [
        ("nothing", true), ("/s/1", true), ("/s/1?page=2", true), ("/s/1/more", true),
        ("/series", false), ("/series?page=2", false), ("limit", false),
    ], [true, false])
    func testHasReadAllLists(failing: (path: String, expected: Bool), answers: Bool) async throws {
        var feeds = Self.threeSeries
        feeds["/series"] = StubFeed(links: [("One", "/s/1"), ("Two", "/s/2")], next: "/series?page=2")
        feeds["/series?page=2"] = StubFeed(links: [("Three", "/s/3")])
        feeds["/s/1"] = StubFeed(books: ["b1"], links: [("More", "/s/1/more")], next: "/s/1?page=2")
        feeds["/s/1/more"] = StubFeed(books: ["b1-3"])
        feeds["/s/1?page=2"] = StubFeed(books: ["b1-2"])
        let (index, _) = try await crawl(feeds, maxFeeds: failing.path == "limit" ? 5 : 20_000) { path, _ in
            path == failing.path ? (answers ? .status(500) : .noAnswer) : nil
        }
        #expect(index.isComplete == (failing.path == "nothing"))
        #expect(index.hasReadAllLists == failing.expected)
    }

    /// Of four series, so many have the time of the request for a date.
    private func datesAreOfTheRequest(moving: Int, patience: OPDSCrawlPatience = .withoutPauses) async throws -> Bool? {
        var feeds = Self.threeSeries
        feeds["/series"] = Self.datedSeries((1...4).map {
            ("S\($0)", "/s/\($0)", $0 <= moving ? "2026-12-24T11:21:0<request>Z" : "2026-12-24T11:21:08Z")
        })
        feeds["/s/4"] = StubFeed(books: ["b4"])
        let (index, requests) = try await crawl(feeds, patience: patience) { _, _ in nil }
        #expect(index.isComplete)
        #expect(requests.filter { $0.value.tries != 1 }.mapValues(\.tries) == ["/series": 2])
        #expect(index.feedCount == feeds.count)
        // As sent, because whoever stores them decides what to leave out.
        #expect(index.readings.first?.entry.updated == (moving > 0 ? "2026-12-24T11:21:01Z" : "2026-12-24T11:21:08Z"))
        return index.datesAreOfTheRequest
    }

    @Test(arguments: [3, 4])
    func testDatesOfTheRequest(moving: Int) async throws {
        #expect(try await datesAreOfTheRequest(moving: moving) == true)
    }

    @Test(arguments: [0, 1, 2])
    func testOneDateThatMovesIsNoDateOfTheRequest(moving: Int) async throws {
        #expect(try await datesAreOfTheRequest(moving: moving) == false)
    }

    @Test func testDatesAreLookedAtAgainAfterTwoSeconds() async throws {
        let answered = LockedBox<ContinuousClock.Instant?>(nil)
        let waits = LockedBox<[Duration]>([])
        var feeds = Self.threeSeries
        feeds["/series"] = Self.datedSeries([("One", "/s/1", "2026-12-24"), ("Two", "/s/2", "2026-12-24")])
        let patience = OPDSCrawlPatience { duration in
            let sinceTheAnswer = answered.get()!.duration(to: .now)
            waits.modify { $0.append(sinceTheAnswer + duration) }
        }
        let (index, requests) = try await crawl(feeds, patience: patience) { path, requests in
            // Before the answer, so that the crawl can only have it later.
            if path == "/series", requests[path]!.tries == 1 { answered.set(.now) }
            return nil
        }
        #expect(index.datesAreOfTheRequest == false)
        #expect(requests["/series"]?.tries == 2)
        #expect(waits.get().count == 1)
        #expect(waits.get().allSatisfy { $0 >= .seconds(2) })
    }

    @Test(arguments: ["failed", "no answer", "no dates", "one date"])
    func testDatesThatCannotBeComparedAreNoGap(reason: String) async throws {
        var feeds = Self.threeSeries
        switch reason {
        case "no dates": break
        // It moves, as that of a series that got a book in between.
        case "one date": feeds["/series"] = Self.datedSeries([("One", "/s/1", "2026-12-2<request>")])
        default: feeds["/series"] = Self.datedSeries([("One", "/s/1", "2026-12-24"), ("Two", "/s/2", "2026-12-24")])
        }
        let (index, requests) = try await crawl(feeds) { path, requests in
            guard path == "/series", requests[path]!.tries > 1, reason != "one date" else { return nil }
            return reason == "failed" ? .status(500) : .noAnswer
        }
        #expect(index.datesAreOfTheRequest == nil)
        #expect(index.isComplete)
        #expect(index.hasReadAllLists)
        #expect(requests["/series"]?.tries == ["failed": 2, "no answer": 2, "no dates": 1, "one date": 2][reason])
    }

    /// The crawl is not saved before the last request ends, so a server that stops answering then gets no second try, and
    /// is not asked for the newest books. A refusal with an error is an answer.
    @Test(arguments: ["no answer", "busy", "error"])
    func testServerThatStopsAnsweringAtTheEndHoldsNothingUp(failure: String) async throws {
        let waits = LockedBox(0)
        let patience = OPDSCrawlPatience { _ in waits.modify { $0 += 1 } }
        let (index, requests) = try await crawl(Self.newestBooks(pages: 1), patience: patience) { path, requests in
            guard path == "/series", requests[path]!.tries > 1 else { return nil }
            return switch failure {
            case "no answer": .noAnswer
            case "busy": .busy(seconds: 1)
            default: .status(500)
            }
        }
        #expect(requests["/series"]?.tries == 2)
        #expect(requests["/books/latest"]?.tries == (failure == "error" ? 1 : nil))
        #expect((index.newestBooks == nil) == (failure != "error"))
        // Only the one before the second look.
        #expect(waits.get() == 1)
        #expect(index.isComplete)
        #expect(index.hasReadAllLists)
    }

    /// A catalog of three series with dates, and a list of the newest books with one on each page.
    private static func newestBooks(pages: Int, inAGroup: Bool = false) -> [String: StubFeed] {
        var feeds = threeSeries
        feeds["/series"] = datedSeries([("One", "/s/1", "2026-12-24"), ("Two", "/s/2", "2026-12-24")])
        if inAGroup {
            feeds["/opds"]?.groups = "[\(group("Latest Books", links: [], total: pages, address: "/books/latest"))]"
        } else {
            feeds["/opds"]?.links.append(("Latest Books", "/books/latest"))
        }
        for page in 1...pages {
            feeds["/books/latest" + (page > 1 ? "?page=\(page)" : "")] = StubFeed(
                books: ["n\(page)"],
                seriesNames: page == 1 ? ["n1": "One"] : [:],
                next: page < pages ? "/books/latest?page=\(page + 1)" : nil
            )
        }
        return feeds
    }

    @Test(arguments: [(2, false, 2, false), (2, true, 2, false), (10, false, 10, false), (12, false, 10, true)])
    func testNewestBooksAreReadLast(pages: Int, inAGroup: Bool, read: Int, isCutOff: Bool) async throws {
        let paths = LockedBox<[String]>([])
        let (index, _) = try await crawl(Self.newestBooks(pages: pages, inAGroup: inAGroup)) { path, _ in
            paths.modify { $0.append(path) }
            return nil
        }
        let newest = (1...read).map { "/books/latest" + ($0 > 1 ? "?page=\($0)" : "") }
        #expect(Array(paths.get().dropFirst(4)) == ["/series"] + newest)
        let books = try #require(index.newestBooks)
        #expect(books.pages.map { $0.map(\.volumeID) } == (1...read).map { ["s:vol:n\($0)"] })
        #expect(books.pages.map { $0.map(\.seriesName) } == [["One"]] + (2...read).map { _ in [nil] })
        #expect(books.isCutOff == isCutOff)
        // They only say what is new, and the lists of the series say where it belongs.
        #expect(index.volumes.map(\.title) == ["b1", "b2"])
        #expect(index.isComplete)
    }

    @Test(arguments: ["/books/latest", "/books/latest?page=2"], [true, false])
    func testNewestBooksThatFailAreNoGap(failing: String, answers: Bool) async throws {
        let (index, requests) = try await crawl(Self.newestBooks(pages: 2)) { path, _ in
            path == failing ? (answers ? .status(500) : .noAnswer) : nil
        }
        #expect(requests[failing]?.tries == 1)
        #expect(index.newestBooks == nil)
        #expect(index.isComplete)
        #expect(index.hasReadAllLists)
    }

    @Test("The index says which OPDS the first list was in", arguments: [OPDSVersion.v1, .v2])
    func testVersionOfTheFirstList(version: OPDSVersion) async throws {
        // The list below the root is in the other one, which says nothing of the root.
        let atom = #"<feed xmlns="http://www.w3.org/2005/Atom"><id>f</id><title>Feed</title>"#
        let link = #"<entry><title>A</title><id>a</id><link rel="subsection" "#
            + #"type="application/atom+xml;profile=opds-catalog" href="/a"/></entry>"#
        let feeds = version == .v1
            ? ["/opds": StubFeed(text: atom + link + "</feed>"), "/a": StubFeed(books: ["a1"])]
            : ["/opds": StubFeed(links: [("A", "/a")]), "/a": StubFeed(text: atom + "</feed>")]
        let (index, _) = try await crawl(feeds)
        #expect(index.feedCount == 2)
        #expect(index.version == version)
    }

    @Test(
        "The index says whether the first list links to the newest books",
        arguments: ["a link", "a list that fails", "no link"]
    )
    func testLinksToNewestBooks(root: String) async throws {
        let feeds = root == "no link" ? Self.threeSeries : Self.newestBooks(pages: 1)
        let (index, _) = try await crawl(feeds) { path, _ in
            root == "a list that fails" && path == "/books/latest" ? .status(500) : nil
        }
        #expect((index.newestBooks != nil) == (root == "a link"))
        #expect(index.linksToNewestBooks == (root != "no link"))
    }

    @Test("A read of what changed does not say whether there is a list of newest books")
    func testNoLinkToNewestBooksFromAReadOfWhatChanged() async throws {
        let reads = try await readTwice(Self.newestBooks(pages: 1))
        #expect(reads.full.linksToNewestBooks == true)
        #expect(reads.index.linksToNewestBooks == nil)
    }

    /// The four lists of the crawl come first. A fifth is the second look, and a sixth the first page of newest books.
    @Test(arguments: [(3, false, false), (4, false, false), (5, true, false), (6, true, true)])
    func testTheLimitHoldsForWhatIsReadLast(maxFeeds: Int, looksAgain: Bool, readsNewest: Bool) async throws {
        let (index, requests) = try await crawl(Self.newestBooks(pages: 2), maxFeeds: maxFeeds) { _, _ in nil }
        #expect(requests.values.map(\.tries).reduce(0, +) == maxFeeds)
        #expect(index.gaps.reachedLimit == (maxFeeds == 3))
        #expect(index.datesAreOfTheRequest == (looksAgain ? false : nil))
        #expect(index.newestBooks?.pages.count == (readsNewest ? 1 : nil))
        #expect(index.newestBooks?.isCutOff == (readsNewest ? true : nil))
    }

    /// Below the limit of all lists, but a linked server has more than a crawl asks it for.
    @Test func testTheLimitOfALinkedServerLeavesOutWhatIsReadLast() async throws {
        var feeds = Self.newestBooks(pages: 1)
        feeds["/s/1"]?.links = (1...201).map { ("", "https://<linked>/l/\($0)") }
        for number in 1...201 { feeds["/l/\(number)"] = StubFeed() }
        let (index, requests) = try await crawl(feeds) { _, _ in nil }
        #expect(index.gaps.limitedServers.count == 1)
        #expect(!index.hasReadAllLists)
        #expect(requests["/series"]?.tries == 1)
        #expect(requests["/books/latest"] == nil)
    }

    @Test(.timeLimit(.minutes(1))) func testWhatIsReadLastWaitsForTheApp() async throws {
        let app = AppInFront()
        let paths = LockedBox<[String]>([])
        let isLeaving = LockedBox(true)
        // The app leaves during the wait for the second look.
        let patience = OPDSCrawlPatience { _ in
            if isLeaving.get() { app.leave() }
            isLeaving.set(false)
        }
        let crawling = Task {
            try await crawl(Self.newestBooks(pages: 1), patience: patience, awaitForeground: { try await app.wait() }) { path, _ in
                paths.modify { $0.append(path) }
                return nil
            }.index
        }
        try await app.keepsWaiting(1)
        #expect(paths.get().count == 4)
        app.comeBack()
        #expect(try await crawling.value.newestBooks?.pages.count == 1)
        #expect(paths.get().dropFirst(4) == ["/series", "/books/latest"])
    }

    @Test func testCancellationEndsTheWaitForTheSecondLook() async throws {
        let crawling = Task {
            let patience = OPDSCrawlPatience { duration in
                withUnsafeCurrentTask { $0?.cancel() }
                try await Task.sleep(for: duration)
            }
            return try await crawl(Self.newestBooks(pages: 1), patience: patience) { _, _ in nil }.index.volumes.count
        }
        await #expect(throws: CancellationError.self) { try await crawling.value }
    }

    // MARK: - Only What Changed

    /// A crawl of the whole catalog, and then one that knows what the first found.
    private struct TwoReads {
        let full: OPDSLibraryIndex
        /// The addresses that it asked for.
        let pathsOfFull: Set<String>
        let index: OPDSLibraryIndex
        /// The same of the second, in the order of asking.
        let paths: [String]
        let reports: [OPDSCrawlProgress]

        /// The addresses of the lists of single series, by the entries of the first read.
        var series: Set<String> { TwoReads.paths(of: full.readings.map(\.entry)) }
        var unchanged: Set<String> { TwoReads.paths(of: index.unchanged) }

        static func paths(of entries: some Sequence<OPDSSeriesEntry>) -> Set<String> {
            Set(entries.compactMap { URL(string: $0.address)?.path })
        }
    }

    /// - Parameter now: The catalog at the second read, if it is another one then.
    /// - Parameter alsoRead: The paths of the series that are due.
    /// - Parameter isKnown: Which entries the second read is given, of those whose books were read.
    /// - Parameter failure: As in `crawl`, for the second read.
    private func readTwice(
        _ feeds: [String: StubFeed],
        now later: [String: StubFeed]? = nil,
        rootPath: String = "/opds",
        alsoRead: [String] = [],
        newestBooks: OPDSKnownCatalog.Use = .ignore,
        knowsBooksNotFound: Bool = true,
        datesAreOfTheRequest: Bool = false,
        isKnown: (OPDSSeriesEntry) -> Bool = { _ in true },
        libraryToReadFirst: String? = nil,
        failure: @escaping @Sendable (_ path: String, _ requests: [String: RequestCount]) -> StubFailure? = { _, _ in nil }
    ) async throws -> TwoReads {
        let host = Self.newHost()
        let full = try await crawl(feeds, rootPath: rootPath, host: host) { _, _ in nil }
        #expect(full.index.outcome == .full)
        #expect(full.index.unchanged.isEmpty)
        let entries = full.index.readings.filter(\.isWhole).map(\.entry).filter(isKnown).map { entry in
            OPDSSeriesEntry(
                libraryID: entry.libraryID, address: entry.address, title: entry.title,
                updated: datesAreOfTheRequest ? nil : entry.updated, count: entry.count
            )
        }
        let books = Set(full.index.volumes.map(\.id))
        let known = OPDSKnownCatalog(
            entries: Set(entries),
            alsoRead: Set(alsoRead.map { "https://\(host)\($0)" }),
            newestBooks: newestBooks,
            knownVolumeIDs: knowsBooksNotFound ? books.union(full.index.newestBooksNotFound) : books,
            datesAreOfTheRequest: datesAreOfTheRequest
        )
        let paths = LockedBox<[String]>([])
        let reports = LockedBox<[OPDSCrawlProgress]>([])
        let (index, _) = try await crawl(
            later ?? feeds,
            reportProgress: { report in reports.modify { $0.append(report) } },
            rootPath: rootPath,
            host: host,
            reading: .changes(known),
            libraryToReadFirst: { libraryToReadFirst }
        ) { path, requests in
            paths.modify { $0.append(path) }
            return failure(path, requests)
        }
        // A quick read must never pass for a whole one, or the app would remove what it left out.
        #expect(index.outcome != .full)
        #expect(!index.isComplete)
        #expect(!index.hasReadAllLists)
        #expect(index.seriesCount == nil)
        #expect(index.newestBooks == nil)
        #expect(index.datesAreOfTheRequest == nil)
        #expect(index.feedCount == Set(paths.get()).count)
        return TwoReads(
            full: full.index, pathsOfFull: Set(full.requests.keys), index: index, paths: paths.get(), reports: reports.get()
        )
    }

    /// A list of three series in which each has a date and a count.
    private static func datedThreeSeries(dates: [String] = ["2026-12-01", "2026-12-02", "2026-12-03"]) -> [String: StubFeed] {
        var feeds = threeSeries
        feeds["/series"] = datedSeries([
            ("One", "/s/1", dates[0]), ("Two", "/s/2", dates[1]), ("Three", "/s/3", dates[2]),
        ])
        return feeds
    }

    /// Neither the second look at the dates nor the newest books are asked for at the end.
    @Test func testUnchangedSeriesAreLeftOut() async throws {
        var feeds = Self.datedThreeSeries()
        feeds["/opds"]?.links.append(("Latest Books", "/books/latest"))
        feeds["/books/latest"] = StubFeed(books: ["n1"])
        let reads = try await readTwice(feeds)
        #expect(reads.pathsOfFull.contains("/books/latest"))
        #expect(reads.paths == ["/opds", "/series"])
        #expect(reads.index.outcome == .changes)
        #expect(reads.index.unchanged == Set(reads.full.readings.map(\.entry)))
        #expect(reads.index.readings.isEmpty)
        #expect(reads.index.volumes.isEmpty)
        #expect(reads.index.gaps == OPDSCrawlGaps())
        #expect(reads.index.servers == reads.full.servers)
    }

    @Test(arguments: [
        ("title", "<title>Two</title>", "<title>Second</title>"), ("date", "2026-12-02", "2026-12-04"),
        ("count", "<id>/s/2</id><content>1 book", "<id>/s/2</id><content>2 books"),
    ])
    func testChangedTitleDateOrCountIsRead(change: String, before: String, after: String) async throws {
        let feeds = Self.datedThreeSeries()
        var later = feeds
        later["/series"]?.text = feeds["/series"]?.text?.replacingOccurrences(of: before, with: after)
        let reads = try await readTwice(feeds, now: later)
        #expect(reads.paths == ["/opds", "/series", "/s/2"])
        #expect(readings(in: reads.index) == ["/s/2 \(change == "title" ? "Second" : "Two"): b2"])
        #expect(reads.unchanged == ["/s/1", "/s/3"])
    }

    @Test func testNewSeriesIsRead() async throws {
        var later = Self.threeSeries
        later["/series"]?.links.insert(("Four", "/s/4"), at: 1)
        later["/s/4"] = StubFeed(books: ["b4"])
        let reads = try await readTwice(Self.threeSeries, now: later)
        #expect(reads.paths == ["/opds", "/series", "/s/4"])
        #expect(titles(in: reads.index) == ["Four": ["b4"]])
        #expect(reads.unchanged == reads.series)
    }

    /// The crawl compares entries and knows of no signal, so the caller does not give it such a one.
    @Test func testSeriesWithoutADateIsReadEachTime() async throws {
        let reads = try await readTwice(
            Self.datedThreeSeries(dates: ["2026-12-01", "", "2026-12-03"]), isKnown: { $0.updated != nil }
        )
        #expect(reads.paths == ["/opds", "/series", "/s/2"])
        #expect(reads.index.readings.map(\.entry) == reads.full.readings.map(\.entry).filter { $0.updated == nil })
        #expect(reads.unchanged == ["/s/1", "/s/3"])
    }

    @Test func testSeriesThatShareADateAreReadEachTime() async throws {
        let shared = "1970-01-01T00:00:00Z"
        let reads = try await readTwice(
            Self.datedThreeSeries(dates: [shared, "2026-12-02", shared]), isKnown: { $0.updated != shared }
        )
        #expect(Set(reads.paths) == ["/opds", "/series", "/s/1", "/s/3"])
        #expect(readings(in: reads.index) == ["/s/1 One: b1", "/s/3 Three: b3"])
        #expect(reads.unchanged == ["/s/2"])
    }

    @Test(arguments: [true, false])
    func testDatesOfTheRequestAreNoChange(isKnown: Bool) async throws {
        let feeds = Self.datedThreeSeries(dates: Array(repeating: "2026-12-01", count: 3))
        var later = Self.datedThreeSeries(dates: Array(repeating: "2026-12-02", count: 3))
        let list = later["/series"]?.text
        later["/series"]?.text = list?.replacingOccurrences(of: ">Two<", with: ">Second<")
        let reads = try await readTwice(feeds, now: later, datesAreOfTheRequest: isKnown)
        #expect(Set(reads.paths) == (isKnown ? ["/opds", "/series", "/s/2"] : reads.pathsOfFull))
        #expect(reads.unchanged == (isKnown ? ["/s/1", "/s/3"] : []))
        // Neither those that were left out nor the others may bring the dates into the store.
        let entries = reads.index.unchanged.union(reads.index.readings.map(\.entry))
        #expect(entries.count == 3)
        #expect(entries.allSatisfy { $0.updated == (isKnown ? nil : "2026-12-02") })
    }

    /// The list belongs to the first of them in a full read. That costs the count of the second, and misses no book.
    @Test func testListOfTwoSeriesIsReadWithTheSecond() async throws {
        var feeds = Self.threeSeries
        for path in ["/s/1", "/s/2"] {
            feeds[path]?.links = [("All Series", "\(path)/all"), ("More", "/more")]
            feeds["\(path)/all"] = StubFeed()
        }
        feeds["/more"] = StubFeed(books: ["m1"])
        let reads = try await readTwice(feeds, alsoRead: ["/s/2"])
        #expect(readings(in: reads.full) == ["/s/1 One: b1 m1", "/s/2 Two: b2", "/s/3 Three: b3"])
        #expect(readings(in: reads.index) == ["/s/2 Two: b2 m1"])
        #expect(reads.paths == ["/opds", "/series", "/s/2", "/s/2/all", "/more"])
        #expect(reads.index.otherListCount == 0)
    }

    @Test func testRotationReadsWhatIsDue() async throws {
        let reads = try await readTwice(Self.threeSeries, alsoRead: ["/s/1", "/s/3", "/s/gone"])
        #expect(Set(reads.paths) == ["/opds", "/series", "/s/1", "/s/3"])
        #expect(readings(in: reads.index) == ["/s/1 One: b1", "/s/3 Three: b3"])
        #expect(reads.unchanged == ["/s/2"])
    }

    /// Two libraries as Stump has them, with a preview of ten series at most beside the list of all.
    private static func stump(ofSeries count: Int) -> [String: StubFeed] {
        func series(_ library: String) -> [(title: String, href: String)] {
            (1...count).map { ("\(library) \($0)", "/series/\(library)-\($0)") }
        }
        var feeds = [
            "/opds": StubFeed(groups: "[\(group("Libraries", links: [("Manga", "/libraries/m"), ("Comics", "/libraries/c")]))]"),
        ]
        for library in ["m", "c"] {
            let address = "/libraries/\(library)"
            let preview = group(
                "Library Series", links: Array(series(library).prefix(10)), total: count, address: "\(address)/series/preview"
            )
            let books = group("Library Books - All", links: [], total: count, address: "\(address)/books")
            feeds[address] = StubFeed(links: [("All Series", "\(address)/series")], groups: "[\(books),\(preview)]")
            feeds["\(address)/series"] = StubFeed(links: series(library))
            feeds["\(address)/series/preview"] = StubFeed(links: series(library))
            feeds["\(address)/books"] = StubFeed(books: (1...count).map { "\(library)\($0)" })
            for (number, one) in series(library).enumerated() { feeds[one.href] = StubFeed(books: ["\(library)\(number + 1)"]) }
        }
        return feeds
    }

    /// The library has a book beside its series, which are all that keep the crawl from the list of all series.
    private static let seriesAndABook = [
        "/opds": StubFeed(links: [("Series", "/series"), ("Libraries", "/libraries")]),
        "/libraries": StubFeed(links: [("Manga", "/libraries/a")]),
        "/libraries/a": StubFeed(books: ["loose"], links: [("One", "/series/1"), ("Two", "/series/2")]),
        "/series": StubFeed(links: [("One", "/series/1"), ("Two", "/series/2")]),
        "/series/1": StubFeed(books: ["b1"]), "/series/2": StubFeed(books: ["b2"]),
    ]

    private static let catalogsWithSeries: [String: (feeds: [String: StubFeed], rootPath: String)] = {
        func asSent(_ catalog: [String: String]) -> [String: StubFeed] { catalog.mapValues { StubFeed(text: $0) } }
        return [
            "Komga": (komga, "/opds"),
            "Komga, as sent": (asSent(komgaCatalog), "/opds/v2/catalog"),
            "Komga over Atom": (asSent(komgaAtomCatalog), "/opds/v1.2/catalog"),
            "Stump with 8 series": (stump(ofSeries: 8), "/opds"),
            "Stump with 12 series": (stump(ofSeries: 12), "/opds"),
            "Kavita": (asSent(kavitaCatalog), "/opds/v1.2/catalog"),
            "libraries of books only": (asSent(bookLoreCatalog), "/opds/v2/catalog"),
            "a library with a book beside its series": (seriesAndABook, "/opds"),
            "lists set aside": (twoLibraries(with: "lists set aside"), "/opds"),
        ]
    }()

    /// Without its series a catalog looks as if it had none, and other lists that the crawl passes over would seem to tell
    /// more.
    @Test(arguments: catalogsWithSeries.keys.sorted())
    func testLeavingOutReadsNoOtherList(catalog: String) async throws {
        let (feeds, rootPath) = try #require(Self.catalogsWithSeries[catalog])
        let reads = try await readTwice(feeds, rootPath: rootPath)
        #expect(!reads.series.isEmpty)
        #expect(reads.full.isComplete)
        // A full read asks for the newest books at its end.
        let lists = reads.pathsOfFull.subtracting(reads.series).filter { !$0.hasSuffix("/books/latest") }
        #expect(Set(reads.paths) == lists)
        #expect(reads.paths.count == lists.count)
        #expect(reads.index.unchanged == Set(reads.full.readings.map(\.entry)))
        #expect(reads.index.gaps == OPDSCrawlGaps())
    }

    /// In a full read these are read by their own names. The crawl comes to such a link below a series, or in a list that it
    /// sets aside, only after it has the list of series.
    @Test func testLinkToASeriesThatWasLeftOutIsNotFollowed() async throws {
        var feeds = Self.threeSeries
        feeds["/opds"]?.links.append(("Featured", "/s/3"))
        feeds["/s/1"]?.links = [("Next", "/s/2")]
        let reads = try await readTwice(feeds, alsoRead: ["/s/1"])
        #expect(reads.paths == ["/opds", "/series", "/s/1"])
        #expect(readings(in: reads.index) == ["/s/1 One: b1"])
    }

    /// The addresses have one path and a facet. Outside the libraries the crawl passes over such a link once it has visited
    /// the path, so in another list the second is not read in a full read either.
    @Test(arguments: [("one page", true), ("two pages", true), ("two lists", false)])
    func testLeavingOutASeriesHidesNoneOfTheSamePath(place: String, isRead: Bool) async throws {
        func feeds(title: String) -> [String: StubFeed] {
            let one = (title: "One", href: "/browse?id=1&language=en"), two = (title: title, href: "/browse?id=2&language=en")
            var feeds = [
                "/opds": StubFeed(links: [("Series", "/series")]), "/series": StubFeed(links: [one]),
                one.href: StubFeed(books: ["b1"]), two.href: StubFeed(books: ["b2"]),
            ]
            switch place {
            case "one page": feeds["/series"]?.links.append(two)
            case "two pages":
                feeds["/series"]?.next = "/series?page=2"
                feeds["/series?page=2"] = StubFeed(links: [two])
            default:
                feeds["/opds"]?.links.append(("More", "/more/series"))
                feeds["/more/series"] = StubFeed(links: [two])
            }
            return feeds
        }
        let reads = try await readTwice(feeds(title: "Two"), now: feeds(title: "Second"))
        #expect(reads.pathsOfFull.contains("/browse?id=1&language=en"))
        #expect(Set(reads.paths) == reads.pathsOfFull.subtracting(["/browse?id=1&language=en"]))
        #expect(titles(in: reads.index) == (isRead ? ["Second": ["b2"]] : [:]))
        #expect(reads.index.unchanged.map(\.title) == ["One"])
    }

    /// The list outside the libraries has a changed entry for a series that Manga had left out, and a link that a full read
    /// passes over because of that series.
    @Test func testSeriesThatIsTakenUpAgainLeadsToNoOtherList() async throws {
        var feeds = Self.twoLibraries
        feeds["/libraries/a/series"]?.links = [("One", "/browse?id=1")]
        feeds["/opds"]?.links.append(("More", "/more"))
        feeds["/more"] = StubFeed(links: [("All Series", "/more/series")])
        feeds["/more/series"] = StubFeed(links: [("Also one", "/browse?id=1"), ("English", "/browse?language=en")])
        feeds["/browse?id=1"] = StubFeed(books: ["b1"])
        feeds["/browse?language=en"] = StubFeed(books: ["e1"])
        let reads = try await readTwice(feeds, isKnown: { $0.title != "Also one" })
        #expect(titles(in: reads.index) == ["One": ["b1"]])
        #expect(Set(reads.paths) == reads.pathsOfFull.subtracting(["/s/shared", "/s/3"]))
    }

    /// The shared series has another title in each library. Which of its entries changed is all that decides whether it is
    /// read, and its name is that of the first library, as in a full read.
    @Test(arguments: [[], ["a"], ["b"], ["a", "b"]])
    func testLibraryReadFirstLeavesOutTheSame(changedIn libraries: [String]) async throws {
        let feeds = Self.twoLibraries(with: "another title and cover in each")
        let changed = Set(libraries.map(Self.libraryID))
        for first in [nil, "a", "b"] {
            let reads = try await readTwice(
                feeds,
                isKnown: { !($0.address.hasSuffix("/s/shared") && changed.contains($0.libraryID)) },
                libraryToReadFirst: first.map(Self.libraryID)
            )
            let isRead = !libraries.isEmpty
            let lists = reads.pathsOfFull.subtracting(reads.series)
            #expect(Set(reads.paths) == lists.union(isRead ? ["/s/shared"] : []), "\(first ?? "none") first")
            #expect(reads.paths.count == Set(reads.paths).count, "\(first ?? "none") first")
            #expect(readings(in: reads.index) == (isRead ? ["Manga /s/shared Shared: x1", "Comics /s/shared Common: x1"] : []))
            #expect(reads.unchanged == (isRead ? ["/s/1", "/s/3"] : ["/s/1", "/s/shared", "/s/3"]))
            #expect(reads.index.series.map(\.id) == (isRead ? ["s:series:/s/shared"] : []))
            #expect(reads.index.series.allSatisfy { $0.title == "Shared" && $0.coverURL?.path == "/covers/a" })
            #expect(reads.index.series.allSatisfy {
                reads.index.seriesLibraryIDs[$0.id] == [Self.libraryID("a"), Self.libraryID("b")]
            })
        }
    }

    /// The first two libraries left it out before the third has a changed entry for it.
    @Test func testSeriesThatIsReadForALaterLibraryIsInAllOfThem() async throws {
        var feeds = Self.twoLibraries
        feeds["/libraries"]?.links.append(("Novels", "/libraries/c"))
        feeds["/libraries/c"] = StubFeed(links: [("Series", "/libraries/c/series")])
        feeds["/libraries/c/series"] = StubFeed(links: [("Also shared", "/s/shared")])
        let reads = try await readTwice(feeds, isKnown: { $0.title != "Also shared" })
        #expect(titles(in: reads.index) == ["Shared": ["x1"]])
        let series = try #require(reads.index.series.first)
        #expect(reads.index.seriesLibraryIDs[series.id] == Set(["a", "b", "c"].map(Self.libraryID)))
        #expect(reads.index.seriesLibraryIDs[series.id] == reads.full.seriesLibraryIDs[series.id])
    }

    /// Comics has no list of its own, and leads to that of Manga, which had left the series out.
    @Test func testSeriesThatIsReadForALaterLibraryIsInThoseThatShareAList() async throws {
        var feeds = Self.twoLibraries
        feeds["/libraries"]?.links.append(("Novels", "/libraries/c"))
        feeds["/libraries/b"]?.links = [("Series", "/libraries/a/series")]
        feeds["/libraries/c"] = StubFeed(links: [("Series", "/libraries/c/series")])
        feeds["/libraries/c/series"] = StubFeed(links: [("Also shared", "/s/shared")])
        let reads = try await readTwice(feeds, isKnown: { $0.title != "Also shared" })
        let series = try #require(reads.index.series.first)
        #expect(reads.full.seriesLibraryIDs[series.id] == Set(["a", "b", "c"].map(Self.libraryID)))
        #expect(reads.index.seriesLibraryIDs == [series.id: Set(["a", "b", "c"].map(Self.libraryID))])
    }

    /// Three series, and a list of the newest books with these pages, each of books with the series that they name.
    private static func threeSeries(newest pages: [[(book: String, series: String?)]]) -> [String: StubFeed] {
        var feeds = threeSeries
        feeds["/opds"]?.links.append(("Latest Books", "/books/latest"))
        for (index, page) in pages.enumerated() {
            feeds["/books/latest" + (index > 0 ? "?page=\(index + 1)" : "")] = StubFeed(
                books: page.map(\.book),
                seriesNames: page.reduce(into: [:]) { $0[$1.book] = $1.series },
                next: index + 1 < pages.count ? "/books/latest?page=\(index + 2)" : nil
            )
        }
        return feeds
    }

    /// Nothing else tells of the new books here. The third page is behind one with known books only.
    @Test func testNewestBooksNameTheirSeries() async throws {
        var later = Self.threeSeries(newest: [
            [("n1", "One"), ("b2", "Two")], [("n3", " Three ")], [("b1", "One")], [("b3", "Three")],
        ])
        later["/s/1"]?.books = ["b1", "n1"]
        later["/s/3"]?.books = ["b3", "n3"]
        let reads = try await readTwice(
            Self.threeSeries(newest: [[("b3", "Three")]]), now: later, newestBooks: .readTheirSeries
        )
        #expect(reads.paths.prefix(5) == [
            "/opds", "/books/latest", "/books/latest?page=2", "/books/latest?page=3", "/series",
        ])
        #expect(Set(reads.paths.dropFirst(5)) == ["/s/1", "/s/3"])
        #expect(readings(in: reads.index) == ["/s/1 One: b1 n1", "/s/3 Three: b3 n3"])
        #expect(reads.unchanged == ["/s/2"])
    }

    /// Two libraries can have one series, which is still the only one of its name.
    @Test func testNewBookOfASeriesInTwoLibrariesNamesIt() async throws {
        var feeds = Self.twoLibraries
        feeds["/opds"]?.links.append(("Latest Books", "/books/latest"))
        feeds["/books/latest"] = StubFeed(books: ["x1"])
        var later = feeds
        later["/books/latest"] = StubFeed(books: ["x2", "x1"], seriesNames: ["x2": "Shared"])
        later["/s/shared"]?.books = ["x1", "x2"]
        let reads = try await readTwice(feeds, now: later, newestBooks: .readTheirSeries)
        #expect(titles(in: reads.index) == ["Shared": ["x1", "x2"]])
    }

    @Test(arguments: [
        "no series", "unknown series", "two series of the name", "one of two", "names are not to be used", "failed list",
        "failed page", "no list", "empty list", "no known book", "empty page before a known book",
    ])
    func testNewBookWithoutSeriesNeedsAFullRead(reason: String) async throws {
        var feeds = Self.threeSeries(newest: [[("b1", "One")]])
        if reason == "two series of the name" { feeds["/series"]?.links[1].title = "One" }
        let newest: [[(book: String, series: String?)]] = switch reason {
        case "no series": [[("n1", nil)]]
        case "unknown series": [[("n1", "Four")]]
        case "one of two": [[("n1", "One"), ("n2", nil)]]
        case "empty list": [[]]
        case "no known book": [[("n1", "One")], [("n2", "Two")]]
        case "empty page before a known book": [[("n1", "One")], [], [("b1", "One")]]
        default: [[("n1", "One")], [("b1", "One")]]
        }
        var later = Self.threeSeries(newest: newest)
        later["/series"] = feeds["/series"]
        if reason == "no list" { later["/opds"] = Self.threeSeries["/opds"] }
        let failing = ["failed list": "/books/latest", "failed page": "/books/latest?page=2"][reason]
        let reads = try await readTwice(
            feeds, now: later, newestBooks: reason == "names are not to be used" ? .stopIfAnyIsNew : .readTheirSeries,
            failure: { path, _ in path == failing ? .status(500) : nil }
        )
        #expect(reads.index.outcome == .needsFullRead)
        // Only the others show that something is new.
        let tellsNothing = ["failed list", "failed page", "no list", "empty list"].contains(reason)
        #expect(reads.index.listsNewBooks == !tellsNothing)
        let hasTwoPages = ["failed page", "no known book", "empty page before a known book"].contains(reason)
        #expect(reads.paths == ["/opds"] + (reason == "no list" ? [] : ["/books/latest"])
            + (hasTwoPages ? ["/books/latest?page=2"] : []))
        #expect(reads.index.volumes.isEmpty)
        #expect(reads.index.readings.isEmpty)
        #expect(reads.index.unchanged.isEmpty)
    }

    @Test(arguments: [nil, "/series", "/s/1"])
    func testACrawlOfChangesTellsWhatItCouldNotSee(failing: String?) async throws {
        let reads = try await readTwice(
            Self.threeSeries(newest: [[("b1", "One")]]),
            now: Self.threeSeries(newest: [[("n1", "One"), ("b1", "One")]]), newestBooks: .readTheirSeries,
            failure: { path, _ in path == failing ? .status(500) : nil }
        )
        #expect(reads.index.outcome == .changes)
        // One series that could not be read is named all the same.
        #expect(reads.index.namesAllSeries == (failing != "/series"))
        #expect(reads.index.newBooks.count == 1 && reads.index.listsNewBooks)
        #expect(reads.index.newBooks.keys.first?.hasSuffix(":vol:n1") == true)
    }

    @Test(arguments: [OPDSKnownCatalog.Use.readTheirSeries, .stopIfAnyIsNew])
    func testNothingNewReadsNoSeries(newestBooks: OPDSKnownCatalog.Use) async throws {
        let feeds = Self.threeSeries(newest: [[("b3", "Three"), ("b2", nil)], [("b1", "One")]])
        let reads = try await readTwice(feeds, newestBooks: newestBooks)
        #expect(reads.paths == ["/opds", "/books/latest", "/series"])
        #expect(reads.index.outcome == .changes && !reads.index.listsNewBooks)
        #expect(reads.unchanged == reads.series)
    }

    /// A lost answer would cost a full read. At the end of one, a list gets a single try.
    @Test func testNewestBooksReadBeforeTheCrawlGetAnotherTry() async throws {
        let feeds = Self.threeSeries(newest: [[("b1", "One")]])
        let reads = try await readTwice(feeds, newestBooks: .stopIfAnyIsNew, failure: { path, requests in
            path == "/books/latest" && requests[path]!.tries == 1 ? .noAnswer : nil
        })
        #expect(reads.paths == ["/opds", "/books/latest", "/books/latest", "/series"])
        #expect(reads.index.outcome == .changes)
    }

    /// - Parameter known: The page that has no new book, if any.
    @Test(arguments: [(10, nil, false), (10, 10, true), (11, nil, false), (11, 10, true), (12, 11, false)])
    func testTenPagesOfNewBooksNeedAFullRead(pages: Int, known: Int?, isEnough: Bool) async throws {
        let newest: [[(book: String, series: String?)]] = (1...pages).map { page in
            [(book: page == known ? "b1" : "n\(page)", series: "One")]
        }
        let later = Self.threeSeries(newest: newest)
        let reads = try await readTwice(
            Self.threeSeries(newest: [[("b1", "One")]]), now: later, newestBooks: .readTheirSeries
        )
        #expect(reads.index.outcome == (isEnough ? .changes : .needsFullRead))
        #expect(reads.index.listsNewBooks)
        #expect(reads.paths.filter { $0.hasPrefix("/books/latest") }.count == 10)
        #expect(reads.paths.filter { !$0.hasPrefix("/books/latest") } == ["/opds"] + (isEnough ? ["/series", "/s/1"] : []))
    }

    /// Its list names a book that no list has which the crawl stores books of.
    @Test(arguments: [true, false])
    func testNewestBookThatIsNeverStoredIsNotNewEachTime(isKnown: Bool) async throws {
        let feeds = Self.threeSeries(newest: [[("n1", nil), ("b1", "One")]])
        let reads = try await readTwice(feeds, newestBooks: .stopIfAnyIsNew, knowsBooksNotFound: isKnown)
        #expect(reads.full.newestBooksNotFound == ["s:vol:n1"])
        #expect(reads.index.outcome == (isKnown ? .changes : .needsFullRead))
    }

    /// The book can be in the list that was missed, and would not count as new when that is read.
    @Test func testReadThatMissedAListDoesNotTellWhichNewestBooksItLacks() async throws {
        var feeds = Self.threeSeries(newest: [[("n1", nil)]])
        feeds["/opds"]?.links.append(("More", "/more"))
        feeds["/more"] = StubFeed(status: 500)
        let index = try await crawl(feeds).index
        #expect(index.newestBooks?.pages.count == 1)
        #expect(!index.hasReadAllLists)
        #expect(index.newestBooksNotFound.isEmpty)
    }

    /// Such a server gives each series another address at each read.
    @Test func testAddressesWithATokenAreAllRead() async throws {
        func feeds(token: String) -> [String: StubFeed] {
            var feeds = ["/opds": StubFeed(links: [("Series", "/series?token=\(token)")])]
            feeds["/series?token=\(token)"] = StubFeed(links: (1...3).map { ("S\($0)", "/s/\($0)?token=\(token)") })
            for number in 1...3 { feeds["/s/\(number)?token=\(token)"] = StubFeed(books: ["b\(number)"]) }
            return feeds
        }
        let later = feeds(token: "b")
        let reads = try await readTwice(feeds(token: "a"), now: later)
        #expect(Set(reads.paths) == Set(later.keys))
        #expect(reads.index.volumes.map(\.id) == reads.full.volumes.map(\.id))
        #expect(reads.index.unchanged.isEmpty)
    }

    /// What a refused list has is neither unchanged nor read.
    @Test(arguments: ["/series", "/s/1"])
    func testSignInThatExpiresDuringAReadOfChanges(refused: String) async throws {
        let reads = try await readTwice(Self.threeSeries, alsoRead: ["/s/1"], failure: { path, _ in
            path == refused ? .status(401) : nil
        })
        #expect(reads.index.outcome == .changes)
        #expect(reads.index.gaps == OPDSCrawlGaps(failedFeeds: 1, failureReason: "The server refused access."))
        #expect(readings(in: reads.index) == (refused == "/s/1" ? ["/s/1 One: ..."] : []))
        #expect(reads.unchanged == (refused == "/s/1" ? ["/s/2", "/s/3"] : []))
    }

    @Test func testProgressCountsOnlyWhatIsRead() async throws {
        let reads = try await readTwice(
            Self.twoLibraries(with: "another title and cover in each"), isKnown: { $0.title != "Common" }
        )
        #expect(stages(of: reads.reports) == [
            .catalog, .findingSeries(found: 2), .catalog, .findingSeries(found: 2),
            .series(read: 0, listed: 1, library: "Comics"), .series(read: 1, listed: 1, library: "Comics"),
        ])
    }

    // MARK: - Progress

    /// Crawls a catalog as `crawl` does, and returns all that it reports of its progress.
    private func progress(
        of feeds: [String: StubFeed],
        rootPath: String = "/opds",
        signsIn: Bool = false,
        maxFeeds: Int = 20_000,
        failure: @escaping @Sendable (_ path: String, _ requests: [String: RequestCount]) -> StubFailure? = { _, _ in nil },
        awaitForeground: @escaping @Sendable () async throws -> Int = { 0 }
    ) async throws -> (index: OPDSLibraryIndex, reports: [OPDSCrawlProgress]) {
        let reports = LockedBox<[OPDSCrawlProgress]>([])
        let (index, _) = try await crawl(
            feeds,
            maxFeeds: maxFeeds,
            awaitForeground: awaitForeground,
            reportProgress: { report in reports.modify { $0.append(report) } },
            rootPath: rootPath,
            signsIn: signsIn,
            failure: failure
        )
        return (index, reports.get())
    }

    /// The stages in order, each once for as long as it lasts.
    private func stages(of reports: [OPDSCrawlProgress]) -> [OPDSCrawlProgress.Stage] {
        reports.reduce(into: []) { stages, report in
            if stages.last != report.stage { stages.append(report.stage) }
        }
    }

    /// The largest number of series that a report says are listed.
    private func mostListed(in reports: [OPDSCrawlProgress]) -> Int? {
        reports.compactMap { report in
            if case .series(_, let listed, _) = report.stage { listed } else { nil }
        }.max()
    }

    @Test("A crawl counts the lists it has read")
    func listsRead() async throws {
        let feeds = [
            "/opds": StubFeed(links: [("One", "/s/1"), ("Lost", "/s/lost"), ("Two", "/s/2")]),
            "/s/1": StubFeed(books: ["b1"]), "/s/lost": StubFeed(status: 404), "/s/2": StubFeed(books: ["b2"]),
        ]
        let counts = LockedBox<[Int]>([])
        let (index, requests) = try await crawl(
            feeds, listsRead: { count in counts.modify { $0.append(count) } }, failure: { _, _ in nil }
        )
        #expect(counts.get() == [1, 2, 3])
        #expect(requests["/s/lost"] != nil)
        #expect(index.gaps.failedFeeds == 1)
    }

    /// What the first pass has read is gone through again from the answers kept.
    @Test("A crawl that reads a later library first counts each list once")
    func listsReadWithALibraryFirst() async throws {
        let counts = LockedBox<[Int]>([])
        let (index, requests) = try await crawl(
            Self.twoLibraries, listsRead: { count in counts.modify { $0.append(count) } },
            libraryToReadFirst: { Self.libraryID("b") }, failure: { _, _ in nil }
        )
        #expect(index.isComplete)
        #expect(counts.get() == Array(1...Self.twoLibraries.count))
        #expect(requests.values.allSatisfy { $0.reads == 1 })
    }

    /// A catalog whose list of series names three.
    private static let threeSeries = [
        "/opds": StubFeed(links: [("Series", "/series")]),
        "/series": StubFeed(links: [("One", "/s/1"), ("Two", "/s/2"), ("Three", "/s/3")]),
        "/s/1": StubFeed(books: ["b1"]), "/s/2": StubFeed(books: ["b2"]), "/s/3": StubFeed(books: ["b3"]),
    ]

    /// Manga has three series and Comics two, one of which is also in Manga.
    private static let twoLibraries = [
        "/opds": StubFeed(links: [("Libraries", "/libraries")]),
        "/libraries": StubFeed(links: [("Manga", "/libraries/a"), ("Comics", "/libraries/b")]),
        "/libraries/a": StubFeed(links: [("Series", "/libraries/a/series")]),
        "/libraries/b": StubFeed(links: [("Series", "/libraries/b/series")]),
        "/libraries/a/series": StubFeed(links: [("One", "/s/1"), ("Two", "/s/2"), ("Shared", "/s/shared")]),
        "/libraries/b/series": StubFeed(links: [("Shared", "/s/shared"), ("Three", "/s/3")]),
        "/s/1": StubFeed(books: ["b1"]), "/s/2": StubFeed(books: ["b2"]), "/s/3": StubFeed(books: ["b3"]),
        "/s/shared": StubFeed(books: ["x1"]),
    ]

    @Test func testProgressOfACatalogWithoutLibraries() async throws {
        let (index, reports) = try await progress(of: [
            "/opds": StubFeed(links: [("Series", "/series")]),
            "/series": StubFeed(links: [("One", "/s/1"), ("Two", "/s/2")], next: "/series?page=2"),
            "/series?page=2": StubFeed(links: [("Three", "/s/3"), ("Four", "/s/4")]),
            "/s/1": StubFeed(books: ["b1"]), "/s/2": StubFeed(books: ["b2"]),
            "/s/3": StubFeed(books: ["b3"]), "/s/4": StubFeed(books: ["b4"]),
        ])
        #expect(stages(of: reports) == [
            .catalog, .findingSeries(found: 2), .findingSeries(found: 4),
            .series(read: 0, listed: 4, library: nil), .series(read: 1, listed: 4, library: nil),
            .series(read: 2, listed: 4, library: nil), .series(read: 3, listed: 4, library: nil),
            .series(read: 4, listed: 4, library: nil),
        ])
        #expect(zip(reports, reports.dropFirst()).allSatisfy { $0 != $1 })
        #expect(index.seriesCount == .init(read: 4, listed: 4))
    }

    /// The crawl passes over the series that both have when it comes to the second library.
    @Test func testProgressCountsEachLibraryByItself() async throws {
        let (index, reports) = try await progress(of: Self.twoLibraries)
        let stages = stages(of: reports)
        #expect(stages.contains(.series(read: 3, listed: 3, library: "Manga")))
        #expect(Array(stages.suffix(3)) == [
            .findingSeries(found: 2),
            .series(read: 1, listed: 2, library: "Comics"),
            .series(read: 2, listed: 2, library: "Comics"),
        ])
        #expect(index.seriesCount == .init(read: 5, listed: 5))
    }

    @Test func testProgressNamesNoLibraryWhenThereIsOne() async throws {
        var feeds = Self.twoLibraries
        feeds["/libraries"]?.links.removeLast()
        let (index, reports) = try await progress(of: feeds)
        #expect(index.libraries.count == 1)
        #expect(reports.last?.stage == .series(read: 3, listed: 3, library: nil))
    }

    @Test func testProgressOfASeriesThatIsReadAgain() async throws {
        let (index, reports) = try await progress(of: Self.threeSeries) { path, requests in
            path == "/s/2" && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(index.gaps == Self.readLate)
        #expect(mostListed(in: reports) == 3)
        #expect(reports.last == OPDSCrawlProgress(
            stage: .series(read: 3, listed: 3, library: nil), isWaitingForServer: false
        ))
    }

    /// It is missing in both libraries until it is read.
    @Test(arguments: [false, true])
    func testProgressOfASeriesOfTwoLibrariesThatFails(answersLater: Bool) async throws {
        let (index, reports) = try await progress(of: Self.twoLibraries) { path, requests in
            guard path == "/s/shared" else { return nil }
            guard answersLater else { return .status(500) }
            return requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(stages(of: reports).contains(.series(read: 2, listed: 3, library: "Manga")))
        #expect(stages(of: reports).contains(.series(read: 1, listed: 2, library: "Comics")))
        #expect(mostListed(in: reports) == 3)
        #expect(index.seriesCount == .init(read: answersLater ? 5 : 3, listed: 5))
    }

    /// While a series of the first library is read again, the count is that of its library.
    @Test func testProgressNamesTheLibraryOfASeriesThatIsReadAgain() async throws {
        let (_, reports) = try await progress(of: Self.twoLibraries) { path, requests in
            path == "/s/1" && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(Array(stages(of: reports).suffix(2)) == [
            .series(read: 2, listed: 2, library: "Comics"), .series(read: 3, listed: 3, library: "Manga"),
        ])
    }

    /// The series of a page that is read again are added to those of the pages before it.
    @Test(arguments: [("/series", 4, nil, 4), ("/libraries/b/series", 3, "Comics", 6)])
    func testProgressOfAPageOfSeriesThatIsReadAgain(
        list: String, listed: Int, library: String?, listedInAll: Int
    ) async throws {
        var feeds = library == nil ? Self.threeSeries : Self.twoLibraries
        feeds[list]?.next = "\(list)?page=2"
        // The third is also on the page before.
        feeds["\(list)?page=2"] = StubFeed(links: [("Three", "/s/3"), ("Four", "/s/4")])
        feeds["/s/4"] = StubFeed(books: ["b4"])
        let (index, reports) = try await progress(of: feeds) { path, requests in
            path == "\(list)?page=2" && requests[path]!.reads == 1 ? .noAnswer : nil
        }
        #expect(index.gaps == Self.readLate)
        #expect(reports.last?.stage == .series(read: listed, listed: listed, library: library))
        #expect(index.seriesCount == .init(read: listedInAll, listed: listedInAll))
    }

    @Test func testSeriesThatFailAreNotCountedAsRead() async throws {
        let (index, _) = try await progress(of: Self.threeSeries) { path, _ in path == "/s/2" ? .status(500) : nil }
        #expect(index.seriesCount == .init(read: 2, listed: 3))
        #expect(index.gaps.failedFeeds == 1)

        // The third is beyond the limit.
        let (cutOff, _) = try await progress(of: Self.threeSeries, maxFeeds: 4)
        #expect(cutOff.gaps.reachedLimit)
        #expect(cutOff.seriesCount == .init(read: 2, listed: 3))
    }

    @Test func testLinksBackFromAListOfSeriesAreNoSeries() async throws {
        var feeds = Self.threeSeries
        feeds["/series"]?.links += [("Home", "/opds"), ("All", "/series")]
        feeds["/series"]?.next = "/series?page=2"
        // The second page repeats a series of the first one too.
        feeds["/series?page=2"] = StubFeed(links: [("Home", "/opds"), ("All", "/series"), ("One", "/s/1"), ("Four", "/s/4")])
        feeds["/s/4"] = StubFeed(books: ["b4"])
        let (index, reports) = try await progress(of: feeds)
        #expect(stages(of: reports) == [
            .catalog, .findingSeries(found: 3), .findingSeries(found: 4),
            .series(read: 0, listed: 4, library: nil), .series(read: 1, listed: 4, library: nil),
            .series(read: 2, listed: 4, library: nil), .series(read: 3, listed: 4, library: nil),
            .series(read: 4, listed: 4, library: nil),
        ])
        #expect(index.seriesCount == .init(read: 4, listed: 4))
    }

    @Test func testLinksThatTheCrawlLeavesOutAreNoSeries() async throws {
        var feeds = Self.twoLibraries
        feeds["/libraries/a/series"]?.links += [
            ("Image", "/find?publisher=Image"), ("Books", "/libraries/a/books"), ("Back", "/libraries/a"),
        ]
        feeds["/libraries/a/series"]?.groups = "[\(Self.group("Publisher", links: [("Yen", "/yen")]))]"
        let (index, reports) = try await progress(of: feeds)
        #expect(stages(of: reports).contains(.findingSeries(found: 3)))
        #expect(index.seriesCount == .init(read: 5, listed: 5))
    }

    /// The list outside the libraries names series that these have too.
    @Test func testSeriesOfTheLibrariesAreNotCountedAgainOutsideThem() async throws {
        var feeds = Self.twoLibraries
        feeds["/opds"]?.links.append(("Everything", "/works"))
        feeds["/works"] = StubFeed(links: [("One", "/s/1"), ("Shared", "/s/shared"), ("Four", "/s/4")])
        feeds["/s/4"] = StubFeed(books: ["b4"])
        let (index, _) = try await progress(of: feeds)
        #expect(index.volumes.count == 5)
        #expect(index.seriesCount == .init(read: 6, listed: 6))
    }

    @Test func testProgressOfACatalogWithoutAListOfSeries() async throws {
        let (index, reports) = try await progress(of: Self.catalog(ofSeries: 12))
        // The first list counts too.
        #expect(stages(of: reports) == [
            .catalog, .lists(read: 10), .lists(read: 11), .lists(read: 12), .lists(read: 13),
        ])
        #expect(index.seriesCount == nil)
    }

    @Test func testProgressOfListsSetAside() async throws {
        var feeds = Self.threeSeries
        feeds["/opds"]?.links.append(("More", "/more"))
        // Its series count, and the stage stays the last one.
        feeds["/more"] = StubFeed(books: ["b4"], links: [("Series", "/more/series")])
        feeds["/more/series"] = StubFeed(links: [("Five", "/s/5")])
        feeds["/s/5"] = StubFeed(books: ["b5"])
        let (index, reports) = try await progress(of: feeds)
        #expect(index.volumes.count == 5)
        #expect(Array(stages(of: reports).suffix(2)) == [.series(read: 3, listed: 3, library: nil), .lastLists])
        #expect(index.seriesCount == .init(read: 4, listed: 4))

        feeds["/series"] = StubFeed(status: 404)
        feeds["/more"] = StubFeed(books: ["b4"], links: [("Five", "/s/5")])
        let (withoutSeries, few) = try await progress(of: feeds)
        #expect(withoutSeries.volumes.count == 2)
        #expect(stages(of: few) == [.catalog])
    }

    /// A group of a feed, which has `total` links when that is more than it shows, and all of them at `address`.
    private static func group(
        _ title: String, links: [(title: String, href: String)], total: Int? = nil, address: String? = nil
    ) -> String {
        let navigation = links.map { #"{"title":"\#($0.title)","href":"\#($0.href)","type":"application/opds+json"}"# }
        let whole = address.map { #"{"rel":"self","href":"\#($0)","type":"application/opds+json"}"# } ?? ""
        return """
        {"metadata":{"title":"\(title)","numberOfItems":\(total ?? links.count)},"links":[\(whole)],\
        "navigation":[\(navigation.joined(separator: ","))]}
        """
    }

    /// Two libraries as Komga's OPDS 2.0 has them, with their series in a group of "browse".
    private static let komga = [
        "/opds": StubFeed(groups: "[\(group("Libraries", links: [("Comics", "/libraries/c"), ("Manga", "/libraries/m")]))]"),
        "/libraries/c": StubFeed(links: [("Recommended", "/libraries/c"), ("Browse", "/libraries/c/browse")]),
        "/libraries/c/browse": StubFeed(
            links: [("Recommended", "/libraries/c"), ("Browse", "/libraries/c/browse"), ("Extras", "/extras")],
            next: "/libraries/c/browse?page=1",
            groups: "[\(group("Series", links: [("Saga", "/series/saga")], total: 2)),"
                + "\(group("Publisher", links: [("Image", "/libraries/c/browse?publisher=Image")]))]"
        ),
        "/libraries/c/browse?page=1": StubFeed(
            groups: "[\(group("Series", links: [("Hellboy", "/series/hellboy")], total: 2))]"
        ),
        // The first list of a library can show some of its series too.
        "/libraries/m": StubFeed(
            links: [("Recommended", "/libraries/m"), ("Browse", "/libraries/m/browse")],
            groups: "[\(group("Series", links: [("Yotsuba", "/series/yotsuba")]))]"
        ),
        "/libraries/m/browse": StubFeed(groups: "[\(group("Series", links: [("Yotsuba", "/series/yotsuba")]))]"),
        "/extras": StubFeed(books: ["e1"]),
        "/series/saga": StubFeed(books: ["s1"]),
        "/series/hellboy": StubFeed(books: ["h1"]),
        "/series/yotsuba": StubFeed(books: ["y1"]),
    ]

    @Test func testProgressOfLibrariesWithTheirSeriesInAGroup() async throws {
        let (index, reports) = try await progress(of: Self.komga)
        #expect(index.libraries.map(\.name) == ["Comics", "Manga"])
        #expect(stages(of: reports) == [
            .catalog, .findingSeries(found: 1), .findingSeries(found: 2),
            .series(read: 0, listed: 2, library: "Comics"), .series(read: 1, listed: 2, library: "Comics"),
            .series(read: 2, listed: 2, library: "Comics"), .findingSeries(found: 1),
            .series(read: 0, listed: 1, library: "Manga"), .series(read: 1, listed: 1, library: "Manga"),
        ])
        #expect(index.seriesCount == .init(read: 3, listed: 3))
    }

    /// The crawl reads such a series as it reads a list of them, though it is one.
    @Test func testListsInASeriesOfAGroupAreNoSeries() async throws {
        var feeds = Self.komga
        feeds["/series/saga"] = StubFeed(books: ["s1"], links: [("Part", "/part")], next: "/series/saga?page=1")
        feeds["/series/saga?page=1"] = StubFeed(links: [("Extra", "/extra")])
        feeds["/part"] = StubFeed(books: ["s2"], links: [("Deep", "/deep")])
        feeds["/deep"] = StubFeed(groups: "[\(Self.group("Series", links: [("Below", "/below")]))]")
        feeds["/extra"] = StubFeed(books: ["s3"])
        feeds["/below"] = StubFeed(books: ["s4"])
        let (index, reports) = try await progress(of: feeds)
        let (_, plain) = try await progress(of: Self.komga)
        #expect(stages(of: reports) == stages(of: plain))
        #expect(index.seriesCount == .init(read: 3, listed: 3))
        #expect(titles(in: index) == [
            "Saga": ["s1"], "Part": ["s2"], "Extra": ["s3"], "Below": ["s4"],
            "Hellboy": ["h1"], "Yotsuba": ["y1"], "Extras": ["e1"],
        ])
    }

    /// The crawl follows the list called "Series" first, and sets aside what stands beside it.
    @Test func testListsBesideAListInASeriesAreNoSeries() async throws {
        func below(_ name: String) -> String { "[\(Self.group("Series", links: [(name, "/below/\(name)")]))]" }
        var feeds = Self.twoLibraries
        feeds["/s/1"] = StubFeed(
            books: ["b1"],
            links: [("Series", "/s/1/parts"), ("More", "/s/1/more")],
            groups: "[\(Self.group("Others", links: [], total: 5, address: "/s/1/others"))]"
        )
        feeds["/s/1/parts"] = StubFeed(links: [("Part", "/below/Part")])
        feeds["/s/1/more"] = StubFeed(groups: below("More"))
        feeds["/s/1/others"] = StubFeed(groups: below("Other"))
        for name in ["Part", "More", "Other"] { feeds["/below/\(name)"] = StubFeed(books: [name]) }
        let (index, reports) = try await progress(of: feeds)
        #expect(Set(index.volumes.map(\.title)) == ["b1", "b2", "b3", "x1", "Part", "More", "Other"])
        #expect(mostListed(in: reports) == 3)
        #expect(!stages(of: reports).contains(.findingSeries(found: 1)))
        #expect(index.seriesCount == .init(read: 5, listed: 5))
    }

    /// Such a link filters by a facet, so the crawl reads the group beside it instead.
    @Test(arguments: ["Series", "Browse"])
    func testAGroupBesideALinkThatTheCrawlLeavesOutCounts(title: String) async throws {
        var feeds = Self.komga
        feeds["/libraries/m"]?.links = [(title, "/find?publisher=Image")]
        let (index, reports) = try await progress(of: feeds)
        #expect(Array(stages(of: reports).suffix(3)) == [
            .findingSeries(found: 1),
            .series(read: 0, listed: 1, library: "Manga"), .series(read: 1, listed: 1, library: "Manga"),
        ])
        #expect(index.seriesCount == .init(read: 3, listed: 3))
    }

    /// The whole list names the series that the group shows once more.
    @Test func testProgressOfAGroupThatShowsOnlySomeOfItsSeries() async throws {
        var feeds = Self.komga
        feeds["/libraries/m/browse"]?.groups = "["
            + Self.group("Series", links: [("Yotsuba", "/series/yotsuba")], total: 2, address: "/libraries/m/all") + "]"
        feeds["/libraries/m/all"] = StubFeed(links: [("Yotsuba", "/series/yotsuba"), ("Aria", "/series/aria")])
        feeds["/series/aria"] = StubFeed(books: ["a1"])
        let (index, reports) = try await progress(of: feeds)
        #expect(Array(stages(of: reports).suffix(5)) == [
            .series(read: 0, listed: 1, library: "Manga"), .series(read: 1, listed: 1, library: "Manga"),
            .findingSeries(found: 2),
            .series(read: 1, listed: 2, library: "Manga"), .series(read: 2, listed: 2, library: "Manga"),
        ])
        #expect(index.seriesCount == .init(read: 4, listed: 4))
    }

    /// A feed of Komga 1.30.3 over OPDS 1.2, which has all else that it links to in its entries.
    private static func komgaAtom(
        _ title: String, at path: String, entries: [(title: String, path: String)], next: String? = nil
    ) -> StubFeed {
        let type = "application/atom+xml;profile=opds-catalog;kind=navigation"
        func link(_ relation: String, _ path: String) -> String {
            #"<link type="\#(type)" rel="\#(relation)" href="https://<host>/opds/v1.2/\#(path)"/>"#
        }
        let entries = entries.map { entry in
            "<entry><title>\(entry.title)</title><updated>2026-12-24T11:21:08Z</updated><id>\(entry.path)</id>"
                + "<content></content>\(link("subsection", entry.path))</entry>"
        }
        return StubFeed(text: """
        <feed xmlns="http://www.w3.org/2005/Atom"><id>\(path)</id><title>\(title)</title>\
        <updated>2026-12-24T11:21:08Z</updated><author><name>Komga</name><uri>https://github.com/gotson/komga</uri></author>\
        \(link("self", path))\(link("start", "catalog"))\(next.map { link("next", $0) } ?? "")\(entries.joined())</feed>
        """)
    }

    /// The feed of one series, with one book.
    private static func komgaAtomSeries(_ id: String) -> StubFeed {
        let book = "https://<host>/opds/v1.2/books/\(id)-1"
        return StubFeed(text: """
        <feed xmlns="http://www.w3.org/2005/Atom"><id>\(id)</id><title>\(id)</title>\
        <updated>2026-12-24T11:21:08Z</updated>\
        <entry><title>\(id) Book 1</title><updated>2026-12-24T11:21:16.495Z</updated><id>\(id)-1</id>\
        <content>cbz - 795 B</content>\
        <link type="image/jpeg" rel="http://opds-spec.org/image" href="\(book)/thumbnail"/>\
        <link type="application/zip" rel="http://opds-spec.org/acquisition" href="\(book)/file/\(id).cbz"/></entry></feed>
        """)
    }

    /// Two libraries as Komga's OPDS 1.2 has them. The first has a list that is no series beside its series.
    private static let komgaAtomCatalog: [String: String] = [
        "/opds/v1.2/catalog": komgaAtom("Komga OPDS catalog", at: "catalog", entries: [
            ("All series", "series"), ("All libraries", "libraries"),
        ]),
        "/opds/v1.2/libraries": komgaAtom("All libraries", at: "libraries", entries: [
            ("Manga", "libraries/M"), ("Comics", "libraries/C"),
        ]),
        "/opds/v1.2/libraries/M": komgaAtom("Manga", at: "libraries/M", entries: [
            ("Series 001", "series/M1"), ("Latest series", "series/latest"), ("Series 002", "series/M2"),
        ]),
        "/opds/v1.2/libraries/C": komgaAtom("Comics", at: "libraries/C", entries: [
            ("Series 101", "series/C1"), ("Series 102", "series/C2"),
        ]),
        "/opds/v1.2/series/M1": komgaAtomSeries("M1"), "/opds/v1.2/series/M2": komgaAtomSeries("M2"),
        "/opds/v1.2/series/C1": komgaAtomSeries("C1"), "/opds/v1.2/series/C2": komgaAtomSeries("C2"),
        "/opds/v1.2/series/latest": komgaAtomSeries("latest"),
    ].compactMapValues(\.text)

    /// Komga's OPDS 1.2 lists the series of a library in the feed of the library itself, a page at a time.
    @Test func testProgressOfLibrariesThatListTheirSeriesThemselves() async throws {
        var feeds = [
            "/opds/v1.2/catalog": Self.komgaAtom("Komga OPDS catalog", at: "catalog", entries: [
                ("Keep Reading", "keep-reading"), ("On Deck", "ondeck"), ("All series", "series"),
                ("Latest series", "series/latest"), ("Latest books", "books/latest"), ("All libraries", "libraries"),
                ("All collections", "collections"), ("All read lists", "readlists"), ("All publishers", "publishers"),
            ]),
            "/opds/v1.2/libraries": Self.komgaAtom("All libraries", at: "libraries", entries: [
                ("Manga", "libraries/0SMJRD4RGAFTK"), ("Comics", "libraries/0SMJRD5X0A4F9"),
            ]),
            "/opds/v1.2/libraries/0SMJRD4RGAFTK": Self.komgaAtom(
                "Manga", at: "libraries/0SMJRD4RGAFTK",
                entries: [("Series 001", "series/M1"), ("Series 002", "series/M2"), ("Series 003", "series/M3")],
                next: "libraries/0SMJRD4RGAFTK?page=1"
            ),
            "/opds/v1.2/libraries/0SMJRD4RGAFTK?page=1": Self.komgaAtom(
                "Manga", at: "libraries/0SMJRD4RGAFTK",
                entries: [("Series 021", "series/M4"), ("Series 022", "series/M5")]
            ),
            "/opds/v1.2/libraries/0SMJRD5X0A4F9": Self.komgaAtom(
                "Comics", at: "libraries/0SMJRD5X0A4F9",
                entries: [("Series 101", "series/C1"), ("Series 102", "series/C2")]
            ),
        ]
        for id in ["M1", "M2", "M3", "M4", "M5", "C1", "C2"] {
            feeds["/opds/v1.2/series/\(id)"] = Self.komgaAtomSeries(id)
        }
        let (index, reports) = try await progress(of: feeds, rootPath: "/opds/v1.2/catalog")
        #expect(stages(of: reports) == [.catalog, .findingSeries(found: 3), .findingSeries(found: 5)]
            + (0...5).map { .series(read: $0, listed: 5, library: "Manga") }
            + [.findingSeries(found: 2)]
            + (0...2).map { .series(read: $0, listed: 2, library: "Comics") })
        #expect(index.seriesCount == .init(read: 7, listed: 7))
        #expect(index.isComplete)
        #expect(index.volumes.count == 7)
        // And the list of the latest books, which is asked for last and is not there.
        #expect(index.feedCount == feeds.count + 1)
    }

    /// A list of all its series beside them counts alone.
    @Test(arguments: [false, true])
    func testLinksBesideTheSeriesOfALibraryAreNoSeries(hasListOfSeries: Bool) async throws {
        var feeds = Self.twoLibraries
        feeds["/libraries/a"] = StubFeed(links: [
            ("One", "/series/1"), ("Two", "/series/2"), ("Three", "/series/3"), ("Four", "/series/4"),
            ("Latest", "/libraries/a/series/latest"), ("New", "/series/new"), ("Popular", "/series/hot"),
            ("By letter", "/series/letter"), ("Unread", "/unread"), ("Up", "/libraries"),
        ])
        if hasListOfSeries { feeds["/libraries/a"]?.links.append(("Series", "/libraries/a/series")) }
        for number in 1...4 { feeds["/series/\(number)"] = StubFeed(books: ["book \(number)"]) }
        let (index, reports) = try await progress(of: feeds)
        let listed = hasListOfSeries ? 3 : 4
        #expect(stages(of: reports).prefix(2) == [.catalog, .findingSeries(found: listed)])
        #expect(stages(of: reports).contains(.series(read: listed, listed: listed, library: "Manga")))
        #expect(mostListed(in: reports) == listed)
        #expect(index.seriesCount == .init(read: listed + 2, listed: listed + 2))
    }

    /// The selection names a series that the library has beside it, and one that it lacks.
    @Test func testSeriesBelowASelectionBesideTheSeriesOfALibraryCountOnce() async throws {
        var feeds = Self.twoLibraries
        feeds["/libraries/a/series"]?.groups =
            "[\(Self.group("By rating", links: [("Five", "/ratings/5")], address: "/ratings"))]"
        feeds["/ratings/5"] = StubFeed(
            groups: "[\(Self.group("Series", links: [("One", "/s/1"), ("Extra", "/s/extra")]))]"
        )
        feeds["/s/extra"] = StubFeed(books: ["e1"])
        let (index, reports) = try await progress(of: feeds)
        #expect(stages(of: reports).contains(.series(read: 4, listed: 4, library: "Manga")))
        #expect(mostListed(in: reports) == 4)
        // The other library has two, one of which is in both.
        #expect(index.seriesCount == .init(read: 6, listed: 6))
        #expect(index.volumes.count == 5)
    }

    /// As Komga 1.30.3 sends them. The group with the series does not say how many there are, and the groups of the
    /// latest books and series show five of each.
    @Test func testProgressOfLibrariesWhoseGroupOfSeriesHasNoNumber() async throws {
        func link(_ title: String, _ path: String) -> String {
            #"{"title":"\#(title)","href":"https://<host>/opds/v2/\#(path)","type":"application/opds+json"}"#
        }
        func series(_ ids: [String]) -> String { ids.map { link("Series \($0)", "series/\($0)") }.joined(separator: ",") }
        func navigation(_ path: String) -> String { "\(link("Recommended", path)),\(link("Browse", "\(path)/browse"))" }
        func latest(_ path: String, books: Int, series ids: [String], of count: Int) -> String {
            """
            {"metadata":{"title":"Latest Books","itemsPerPage":5,"currentPage":1,"numberOfItems":\(books)},\
            "links":[{"title":"Latest Books","rel":"self","href":"https://<host>/opds/v2/\(path)/books/latest",\
            "type":"application/opds+json"}],"publications":[]},\
            {"metadata":{"title":"Latest Series","itemsPerPage":5,"currentPage":1,"numberOfItems":\(count)},\
            "links":[{"title":"Latest Series","rel":"self","href":"https://<host>/opds/v2/\(path)/series/latest",\
            "type":"application/opds+json"}],"navigation":[\(series(ids))]}
            """
        }
        func feed(_ title: String, at path: String, groups: String, next: String? = nil) -> StubFeed {
            let next = next.map { #",{"rel":"next","href":"https://<host>/opds/v2/\#($0)"}"# } ?? ""
            let library = path.replacingOccurrences(of: "/browse", with: "")
            return StubFeed(text: """
            {"metadata":{"title":"\(title)","modified":"2026-12-24T11:21:08Z"},\
            "links":[{"rel":"self","href":"https://<host>/opds/v2/\(path)"}\(next)],\
            "navigation":[\(navigation(library))],"groups":[\(groups)]}
            """)
        }
        func group(_ ids: [String]) -> String { #"{"metadata":{"title":"Series"},"navigation":[\#(series(ids))]}"# }
        var feeds = [
            "/opds/v2/catalog": feed("All libraries - Recommended", at: "libraries", groups: """
            {"metadata":{"title":"Libraries"},"links":[{"rel":"self","href":"https://<host>/opds/v2/libraries"}],\
            "navigation":[\(link("Manga", "libraries/m")),\(link("Comics", "libraries/c"))]},\
            \(latest("libraries", books: 14, series: ["C2", "C1", "M7"], of: 9))
            """),
            "/opds/v2/libraries/m": feed(
                "Manga - Recommended", at: "libraries/m",
                groups: latest("libraries/m", books: 14, series: ["M7", "M6", "M5", "M4", "M3"], of: 7)
            ),
            "/opds/v2/libraries/m/browse": feed(
                "Manga", at: "libraries/m/browse", groups: group(["M1", "M2", "M3", "M4"]), next: "libraries/m/browse?page=1"
            ),
            "/opds/v2/libraries/m/browse?page=1": feed(
                "Manga", at: "libraries/m/browse", groups: group(["M5", "M6", "M7"])
            ),
            "/opds/v2/libraries/c": feed(
                "Comics - Recommended", at: "libraries/c", groups: latest("libraries/c", books: 4, series: ["C2", "C1"], of: 2)
            ),
            "/opds/v2/libraries/c/browse": feed("Comics", at: "libraries/c/browse", groups: group(["C1", "C2"])),
        ]
        for id in ["M1", "M2", "M3", "M4", "M5", "M6", "M7", "C1", "C2"] {
            feeds["/opds/v2/series/\(id)"] = StubFeed(books: [id])
        }
        let (index, reports) = try await progress(of: feeds, rootPath: "/opds/v2/catalog")
        #expect(stages(of: reports) == [.catalog, .findingSeries(found: 4), .findingSeries(found: 7)]
            + (0...7).map { .series(read: $0, listed: 7, library: "Manga") }
            + [.findingSeries(found: 2)]
            + (0...2).map { .series(read: $0, listed: 2, library: "Comics") })
        #expect(index.seriesCount == .init(read: 9, listed: 9))
        #expect(index.volumes.count == 9)
        // And the list of the latest books, which is asked for last and is not there.
        #expect(index.feedCount == feeds.count + 1)
    }

    @Test func testProgressOfASourceThatIsAListOfSeries() async throws {
        let (index, reports) = try await progress(of: [
            "/series": StubFeed(links: [("All", "/series"), ("One", "/s/1"), ("Two", "/s/2")], next: "/series?page=2"),
            "/series?page=2": StubFeed(links: [("Three", "/s/3")]),
            "/s/1": StubFeed(books: ["b1"]), "/s/2": StubFeed(books: ["b2"]), "/s/3": StubFeed(books: ["b3"]),
        ], rootPath: "/series")
        #expect(stages(of: reports) == [
            .catalog, .findingSeries(found: 2), .findingSeries(found: 3),
            .series(read: 0, listed: 3, library: nil), .series(read: 1, listed: 3, library: nil),
            .series(read: 2, listed: 3, library: nil), .series(read: 3, listed: 3, library: nil),
        ])
        #expect(index.seriesCount == .init(read: 3, listed: 3))
    }

    /// The crawl then follows the libraries. They fail here, because a list that is read ends the stage too.
    @Test func testProgressStopsFindingSeriesWhenOtherListsAreRead() async throws {
        let (index, reports) = try await progress(of: [
            "/series": StubFeed(links: [("Libraries", "/libraries"), ("One", "/s/1")]),
            "/libraries": StubFeed(links: [("Manga", "/libraries/a")]),
            "/libraries/a": StubFeed(status: 404), "/s/1": StubFeed(status: 404),
        ], rootPath: "/series")
        #expect(index.libraries.count == 1)
        #expect(reports.contains { if case .findingSeries = $0.stage { true } else { false } })
        #expect(reports.last?.stage == .catalog)
    }

    @Test func testLettersOfAListOfSeriesAreNoSeries() async throws {
        let (index, _) = try await progress(of: [
            "/opds": StubFeed(links: [("Series", "/series")]),
            "/series": StubFeed(links: [("A", "/series/letter/a"), ("B", "/series/letter/b")]),
            "/series/letter/a": StubFeed(links: [("A1", "/s/1"), ("A2", "/s/2")]),
            "/series/letter/b": StubFeed(links: [("B1", "/s/3")]),
            "/s/1": StubFeed(books: ["b1"]), "/s/2": StubFeed(books: ["b2"]), "/s/3": StubFeed(books: ["b3"]),
        ])
        #expect(index.seriesCount == .init(read: 3, listed: 3))
    }

    /// The other port gets no password, and its refusal is an answer of the same server.
    @Test func testARefusalEndsTheWaitForTheServer() async throws {
        var feeds = Self.threeSeries
        feeds["/series"]?.links = [("Two", "https://<host>:8443/s/2")]
        let (index, reports) = try await progress(of: feeds, signsIn: true) { path, requests in
            guard path == "/s/2" else { return nil }
            return requests[path]!.tries == 1 ? .noAnswer : .status(401)
        }
        #expect(index.gaps.failureReason?.contains("8443") == true)
        #expect(reports.map(\.isWaitingForServer).contains(true))
        #expect(reports.last?.isWaitingForServer == false)
    }

    /// An error is an answer too.
    @Test(arguments: [200, 500])
    func testProgressTellsOfAServerWithoutAnAnswer(status: Int) async throws {
        var feeds = Self.threeSeries
        // With another series, its answer would do.
        feeds["/series"]?.links = [("Two", "/s/2")]
        let (_, reports) = try await progress(of: feeds) { path, requests in
            guard path == "/s/2" else { return nil }
            return requests[path]!.tries == 1 ? .noAnswer : .status(status)
        }
        let first = try #require(reports.map(\.isWaitingForServer).firstIndex(of: true))
        #expect(first > 0 && reports[first - 1].stage == reports[first].stage)
        #expect(reports.last?.isWaitingForServer == false)
    }

    @Test func testProgressDoesNotTellOfALinkedServerWithoutAnAnswer() async throws {
        var feeds = Self.threeSeries
        feeds["/series"]?.links[1].href = "https://<linked>/s/2"
        let (index, reports) = try await progress(of: feeds) { path, _ in path == "/s/2" ? .noAnswer : nil }
        #expect(index.seriesCount == .init(read: 2, listed: 3))
        #expect(!reports.map(\.isWaitingForServer).contains(true))
    }

    @Test(.timeLimit(.minutes(1))) func testProgressDoesNotTellOfATryLostWhileTheAppWasAway() async throws {
        let app = AppInFront()
        let returns = app.comingBackWhenAwaited()
        defer { returns.cancel() }
        let (index, reports) = try await progress(of: Self.threeSeries, failure: { path, requests in
            guard path == "/s/2", requests[path]!.tries == 1 else { return nil }
            app.leave()
            return .noAnswer
        }, awaitForeground: { try await app.wait() })
        #expect(index.isComplete)
        #expect(!reports.map(\.isWaitingForServer).contains(true))
    }

    // MARK: - Malformed Entries

    @Test(arguments: [
        #"{"metadata":{"title":"Bad","numberOfPages":"190"}}"#,
        #"{"metadata":{"title":"Bad","description":{"en":"Text"}}}"#,
        #"{"metadata":{"title":"Bad"},"links":7}"#,
        "null",
        "7",
    ])
    func testMalformedPublicationIsSkipped(malformed: String) throws {
        let json = """
        {"metadata":{"title":"Feed"},"publications":[\(malformed),{"metadata":{"title":"Good"}}],
         "groups":[{"publications":[{"metadata":{"title":"Good too"}},\(malformed)]}],
         "links":[{"rel":"next","href":"/page/2"}]}
        """
        let feed = try OPDS2Parser().parse(data: Data(json.utf8), baseURL: URL(string: "https://host.local/opds")!)
        #expect(feed.publications.map(\.title) == ["Good"])
        // The identifier of an entry that has none is made from its place in the document.
        #expect(feed.publications.map(\.id) == ["https://host.local/opds#pub-1"])
        #expect(feed.groups.flatMap(\.publications).map(\.title) == ["Good too"])
        #expect(feed.nextURL?.path == "/page/2")
        #expect(feed.unreadableItemCount == 2)
    }

    @Test func testIdentifierMadeFromAnAddressDoesNotDependOnHowTheRelationIsWritten() throws {
        func id(rel: String) throws -> String? {
            let json = """
            {"metadata":{"title":"Feed"},"publications":[{"metadata":{"title":"T"},"links":[
             {"rel":"\(rel)","href":"/books/1"},{"rel":"http://opds-spec.org/acquisition","href":"/files/1.cbz"}]}]}
            """
            let feed = try OPDS2Parser().parse(data: Data(json.utf8), baseURL: URL(string: "https://host.local/opds")!)
            return feed.publications.first?.id
        }
        #expect(try id(rel: "Self") == "https://host.local/books/1")
        // Libraries have volumes under these IDs.
        #expect(try id(rel: "http://www.iana.org/assignments/relation/self") == "https://host.local/files/1.cbz")
    }

    @Test(arguments: [
        (#""navigation":[{"title":"No address"},{"title":"A","href":"/a"}]"#, 1),
        (#""navigation":[{"title":"A","href":"/a","width":1.5},{"title":"B","href":"/b"}]"#, 1),
        (#""groups":[7,{"navigation":[{"title":"A","href":"/a"}]}]"#, 1),
        (#""links":[{"rel":"next"}]"#, 1),
        (#""publications":[{"metadata":{"title":"T"},"links":[{"rel":"http://opds-spec.org/acquisition"}]}]"#, 1),
        (#""publications":[{"metadata":{"title":"T","belongsTo":{"series":{"name":"S","identifier":7}}}}]"#, 1),
        (#""publications":[{"metadata":{"title":"T"},"readingOrder":[{"href":"/1.jpg"},{"type":"image/jpeg"}]}]"#, 1),
        (#""publications":[{"metadata":{"title":"T"},"images":[{"href":""}],"links":[{"rel":"cover","href":""}]}]"#, 0),
        (#""publications":[{"metadata":{"title":"T","belongsTo":{"series":{"name":"S","position":"one"}}}}]"#, 0),
    ])
    func testMalformedPartsAreCounted(part: String, count: Int) throws {
        let json = #"{"metadata":{"title":"Feed"},"# + part + "}"
        let feed = try OPDS2Parser().parse(data: Data(json.utf8), baseURL: URL(string: "https://host.local/opds")!)
        #expect(feed.unreadableItemCount == count)
        // Streaming a comic with a page missing would number the ones after it wrongly.
        #expect(feed.publications.allSatisfy { $0.readingOrder.isEmpty })
        if count == 0, part.contains("position") {
            #expect(feed.publications.first?.series?.name == "S")
        }
    }

    @Test func testMalformedAtomEntriesAreCounted() throws {
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom"><title>Feed</title>
          <entry><title>No link</title></entry>
          <entry><title>No address</title><link rel="subsection"/></entry>
          <entry><title>No address twice</title><link rel="subsection"/><link rel="alternate"/></entry>
          <entry><title>No cover</title><link rel="http://opds-spec.org/image"/>
            <link rel="subsection" href="/a" type="application/atom+xml"/></entry>
          <entry><title>No file</title><link rel="http://opds-spec.org/image" href="/a.jpg" type="image/jpeg"/></entry>
          <entry><title>No file and no cover</title><link rel="http://opds-spec.org/image"/></entry>
        </feed>
        """
        let feed = try OPDS1Parser().parse(data: Data(xml.utf8), baseURL: URL(string: "https://host.local/opds")!)
        #expect(feed.navigation.map(\.title) == ["No cover"])
        #expect(feed.unreadableItemCount == 3)
    }

    /// XML 1.0 has no way to write these characters, and Stump copies them from a book's metadata as they are.
    @Test(arguments: [0x00, 0x01, 0x08, 0x0B, 0x0C, 0x0E, 0x1F, 0xFFFE, 0xFFFF] as [UInt32])
    func testAtomFeedKeepsItsBooksWithoutTheCharactersXMLForbids(codePoint: UInt32) throws {
        let forbidden = String(try #require(Unicode.Scalar(codePoint)))
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom"><title>Feed</title>
          <entry><id>a</id><title>Caf\(forbidden)é \u{1F4D6}</title><summary>One\(forbidden)\(forbidden)\r\ttwo
        three</summary>
            <link rel="http://opds-spec.org/acquisition" href="/a.cbz" type="application/vnd.comicbook+zip"/></entry>
          <entry><id>b</id><title><![CDATA[B\(forbidden)]]></title>
            <link rel="http://opds-spec.org/acquisition" href="/b.cbz" type="application/vnd.comicbook+zip"/></entry>
        </feed>
        """
        let feed = try OPDS1Parser().parse(data: Data(xml.utf8), baseURL: URL(string: "https://host.local/opds")!)
        #expect(feed.publications.map(\.title) == ["Café \u{1F4D6}", "B"])
        #expect(feed.publications.first?.summary == "One\n\ttwo\nthree")
        #expect(feed.unreadableItemCount == 0)
    }

    /// Reading another encoding as UTF-8 would garble the titles, which can be what a book is known by.
    @Test func testAtomFeedInAnotherEncodingIsNotCleaned() throws {
        let xml = """
        <?xml version="1.0" encoding="ISO-8859-1"?>
        <feed xmlns="http://www.w3.org/2005/Atom"><title>Feed</title>
          <entry><id>a</id><title>Café\u{1}</title>
            <link rel="http://opds-spec.org/acquisition" href="/a.cbz" type="application/vnd.comicbook+zip"/></entry>
        </feed>
        """
        let data = try #require(xml.data(using: .isoLatin1))
        #expect(throws: OPDSError.self) {
            try OPDS1Parser().parse(data: data, baseURL: URL(string: "https://host.local/opds")!)
        }
    }

    /// Books missing from a list that was cut off would count as gone from the server.
    @Test func testAtomFeedThatIsAlsoCutOffIsRefused() {
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom"><title>Feed</title>
          <entry><id>a</id><title>A\u{1}</title>
            <link rel="http://opds-spec.org/acquisition" href="/a.cbz" type="application/vnd.comicbook+zip"/></entry>
          <entry><id>b</id><title>B</ti
        """
        #expect(throws: OPDSError.self) {
            try OPDS1Parser().parse(data: Data(xml.utf8), baseURL: URL(string: "https://host.local/opds")!)
        }
    }

    /// Stops the process when the system's parser gets all of it.
    private static let crashingNumber = "84863420602348947097255936." + String(repeating: "0", count: 136) + "37"

    @Test func testLongNumbersInAFeed() async throws {
        #expect(OPDSFeedNumber.value(of: "7.5") == 7.5)
        #expect(OPDSFeedNumber.value(of: "3." + String(repeating: "3", count: 400)) == 3.33333333333333333)
        for text in [Self.crashingNumber, String(repeating: "9", count: 400), "1e999", "nan", "one", ""] {
            #expect(OPDSFeedNumber.value(of: text) == nil, "\(text.prefix(30))")
        }

        func position(_ json: String) throws -> Double? {
            let feed = """
            {"metadata":{"title":"Feed \\" \(Self.crashingNumber)"},"publications":[{"metadata":{"title":"T",
             "numberOfPages":\(Self.crashingNumber),"belongsTo":{"series":{"name":"S","position":\(json)}}}}]}
            """
            let parsed = try OPDS2Parser().parse(data: Data(feed.utf8), baseURL: URL(string: "https://host.local")!)
            #expect(parsed.title == "Feed \" \(Self.crashingNumber)")
            #expect(parsed.unreadableItemCount == 0)
            #expect(parsed.publications.first?.series?.name == "S")
            return parsed.publications.first?.series?.position
        }
        #expect(try position("7.5") == 7.5)
        #expect(try position("\"7.5\"") == 7.5)
        #expect(try position("1." + String(repeating: "5", count: 300)) == 1.55555555555555555)
        #expect(try position(Self.crashingNumber) == nil)
        #expect(try position("-\(Self.crashingNumber)e-12") == nil)
        #expect(try position("\"\(Self.crashingNumber)\"") == nil)
        for text in [
            "1.000000000000000e10", "1.000000000000000E10", "1.000000000000000e+10", "1.23456789012345e-05",
            "1.234567890123456e-05",
        ] {
            #expect(try position(text) == nil, "\(text)")
        }
        #expect(try position("1.5e2") == 150)

        let (index, _) = try await crawl(["/opds": StubFeed(books: ["Vol. \(Self.crashingNumber)", "Vol. 2"])])
        #expect(index.volumes.map(\.volumeNumber) == [nil, 2])
    }

    @Test func testStandaloneOPDSPublicationNormalizedAsBook() async throws {
        let mixedCatalogJSON = """
        {
          "metadata": { "title": "Mixed OPDS Catalog" },
          "publications": [
            {
              "metadata": {
                "identifier": "standalone-kokoro",
                "title": "Kokoro"
              },
              "links": [
                {
                  "rel": "http://opds-spec.org/acquisition",
                  "href": "/books/kokoro.epub",
                  "type": "application/epub+zip"
                }
              ],
              "images": [
                { "href": "/covers/kokoro.jpg", "type": "image/jpeg" }
              ]
            },
            {
              "metadata": {
                "identifier": "yotsuba-vol-1",
                "title": "Yotsuba&! Vol. 1",
                "numberOfPages": 224,
                "belongsTo": {
                  "series": {
                    "name": "Yotsuba&!",
                    "identifier": "urn:series:yotsuba",
                    "position": 1
                  }
                }
              },
              "links": [
                {
                  "rel": "http://opds-spec.org/acquisition",
                  "href": "/books/yotsuba-1.cbz",
                  "type": "application/vnd.comicbook+zip"
                }
              ]
            }
          ]
        }
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/opds+json"]
            )!
            return (response, Data(mixedCatalogJSON.utf8))
        }
        defer { cleanup() }

        let adapter = OPDSAdapter(session: session)
        let index = try await adapter.buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2/catalog")!,
            sourceID: "opds-books",
            authHeader: nil
        )

        #expect(index.series.count == 2)
        #expect(index.volumes.count == 2)

        let standaloneSeries = try #require(index.series.first { $0.id == "opds-books:standalone:standalone-kokoro" })
        let standaloneVolume = try #require(index.volumes.first { $0.seriesID == standaloneSeries.id })
        #expect(standaloneSeries.itemKind == .book)
        #expect(standaloneSeries.editionCount == 1)
        #expect(standaloneSeries.volumeCount == 1)
        #expect(standaloneSeries.standaloneVolumeID == standaloneVolume.id)

        let regularSeries = try #require(index.series.first { $0.id == "opds-books:series:urn:series:yotsuba" })
        #expect(regularSeries.itemKind == .series)
        #expect(regularSeries.standaloneVolumeID == nil)
        #expect(regularSeries.volumeCount == 1)
    }

    // MARK: - 13. Author Normalization and Series/Volume Propagation

    @Test func testOPDSNormalizationPropagatesAuthorToSeriesAndVolumes() async throws {
        let authorFeedJSON = """
        {
          "metadata": { "title": "Author Test Catalog" },
          "publications": [
            {
              "metadata": {
                "identifier": "series-a-v1",
                "title": "Monster Vol. 1",
                "belongsTo": {
                  "series": { "name": "Monster", "identifier": "series-a", "position": 1 }
                }
              },
              "links": [
                { "rel": "http://opds-spec.org/acquisition", "href": "/books/a1.cbz", "type": "application/vnd.comicbook+zip" }
              ]
            },
            {
              "metadata": {
                "identifier": "series-a-v2",
                "title": "Monster Vol. 2",
                "author": [{ "name": "   " }, { "name": "  Naoki Urasawa  " }, { "name": "Co-Author" }],
                "belongsTo": {
                  "series": { "name": "Monster", "identifier": "series-a", "position": 2 }
                }
              },
              "links": [
                { "rel": "http://opds-spec.org/acquisition", "href": "/books/a2.cbz", "type": "application/vnd.comicbook+zip" }
              ]
            },
            {
              "metadata": {
                "identifier": "series-a-v3",
                "title": "Monster Vol. 3",
                "author": [{ "name": "Later Override Attempt" }],
                "belongsTo": {
                  "series": { "name": "Monster", "identifier": "series-a", "position": 3 }
                }
              },
              "links": [
                { "rel": "http://opds-spec.org/acquisition", "href": "/books/a3.cbz", "type": "application/vnd.comicbook+zip" }
              ]
            },
            {
              "metadata": {
                "identifier": "standalone-with-author",
                "title": "Kokoro",
                "author": [{ "name": "  Natsume Soseki  " }]
              },
              "links": [
                { "rel": "http://opds-spec.org/acquisition", "href": "/books/kokoro.epub", "type": "application/epub+zip" }
              ]
            },
            {
              "metadata": {
                "identifier": "standalone-blank-author",
                "title": "Blank Author Book",
                "author": [{ "name": "   \\n  " }]
              },
              "links": [
                { "rel": "http://opds-spec.org/acquisition", "href": "/books/blank.epub", "type": "application/epub+zip" }
              ]
            },
            {
              "metadata": {
                "identifier": "standalone-no-author",
                "title": "No Author Book"
              },
              "links": [
                { "rel": "http://opds-spec.org/acquisition", "href": "/books/none.epub", "type": "application/epub+zip" }
              ]
            }
          ]
        }
        """

        let opds1XML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <id>urn:opds1:catalog</id>
          <title>OPDS 1.2 Catalog</title>
          <entry>
            <id>urn:opds1:series:csm</id>
            <title>Chainsaw Man</title>
            <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=acquisition" href="/opds/v1.2/series/csm"/>
          </entry>
        </feed>
        """

        let opds1SeriesXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <id>urn:opds1:series:csm</id>
          <title>Chainsaw Man</title>
          <entry>
            <id>csm-1</id>
            <title>Chainsaw Man Vol. 1</title>
            <author><name>  Tatsuki Fujimoto  </name></author>
            <link rel="http://opds-spec.org/acquisition" type="application/vnd.comicbook+zip" href="/files/csm1.cbz"/>
          </entry>
          <entry>
            <id>csm-2</id>
            <title>Chainsaw Man Vol. 2</title>
            <link rel="http://opds-spec.org/acquisition" type="application/vnd.comicbook+zip" href="/files/csm2.cbz"/>
          </entry>
        </feed>
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            if url.path == "/opds/v2/catalog" {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/opds+json"]
                )!
                return (response, Data(authorFeedJSON.utf8))
            }
            if url.path == "/opds/v1.2/feed" {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/atom+xml"]
                )!
                return (response, Data(opds1XML.utf8))
            }
            if url.path == "/opds/v1.2/series/csm" {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/atom+xml"]
                )!
                return (response, Data(opds1SeriesXML.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let adapter = OPDSAdapter(session: session)
        let index2 = try await adapter.buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2/catalog")!,
            sourceID: "opds-author-2",
            authHeader: nil
        )

        let monsterSeries = try #require(index2.series.first { $0.id == "opds-author-2:series:series-a" })
        #expect(monsterSeries.author == "Naoki Urasawa")

        let monsterV1 = try #require(index2.volumes.first { $0.id == "opds-author-2:vol:series-a-v1" })
        let monsterV2 = try #require(index2.volumes.first { $0.id == "opds-author-2:vol:series-a-v2" })
        let monsterV3 = try #require(index2.volumes.first { $0.id == "opds-author-2:vol:series-a-v3" })
        #expect(monsterV1.author == nil)
        #expect(monsterV2.author == "Naoki Urasawa")
        #expect(monsterV3.author == "Later Override Attempt")

        let kokoroSeries = try #require(index2.series.first { $0.id == "opds-author-2:standalone:standalone-with-author" })
        let kokoroVol = try #require(index2.volumes.first { $0.id == "opds-author-2:vol:standalone-with-author" })
        #expect(kokoroSeries.author == "Natsume Soseki")
        #expect(kokoroVol.author == "Natsume Soseki")

        let blankSeries = try #require(index2.series.first { $0.id == "opds-author-2:standalone:standalone-blank-author" })
        let blankVol = try #require(index2.volumes.first { $0.id == "opds-author-2:vol:standalone-blank-author" })
        #expect(blankSeries.author == nil)
        #expect(blankVol.author == nil)

        let noAuthorSeries = try #require(index2.series.first { $0.id == "opds-author-2:standalone:standalone-no-author" })
        let noAuthorVol = try #require(index2.volumes.first { $0.id == "opds-author-2:vol:standalone-no-author" })
        #expect(noAuthorSeries.author == nil)
        #expect(noAuthorVol.author == nil)

        let index1 = try await adapter.buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v1.2/feed")!,
            sourceID: "opds-author-1",
            authHeader: nil
        )
        let csmSeries = try #require(index1.series.first { $0.id == "opds-author-1:series:urn:opds1:series:csm" })
        let csmVol1 = try #require(index1.volumes.first { $0.id == "opds-author-1:vol:csm-1" })
        let csmVol2 = try #require(index1.volumes.first { $0.id == "opds-author-1:vol:csm-2" })
        #expect(csmSeries.author == "Tatsuki Fujimoto")
        #expect(csmVol1.author == "Tatsuki Fujimoto")
        #expect(csmVol2.author == nil)
    }

    @Test func testOPDSPublicationPrimaryAuthorSkipsBlankAndCollapsesWhitespace() {
        let pub = OPDSPublication(
            id: "pub-1",
            title: "Book",
            authors: ["   \n\t ", "  Marcel\n\tProust  ", "Second Author"]
        )
        #expect(pub.primaryAuthor == "Marcel Proust")

        let blankPub = OPDSPublication(
            id: "pub-2",
            title: "Book 2",
            authors: ["", "   \n "]
        )
        #expect(blankPub.primaryAuthor == nil)
    }

    // MARK: - Credential-Scoped Ephemeral Sessions & Cookie Isolation

    @Test func testAuthenticatedSessionPoolIsolatesCredentialsAndNeverUsesSharedCookies() throws {
        let pool = AuthenticatedSessionPool()
        let authA = authorization("Basic dXNlcjE6cGFzczE=", host: "komga.example")
        let authB = authorization("Basic dXNlcjI6cGFzczI=", host: "komga.example")
        let noCredential = authorization("", host: "komga.example")

        #expect(AuthenticatedSessionPool.authFingerprint(for: nil) == "none")
        #expect(AuthenticatedSessionPool.authFingerprint(for: noCredential) == "none")
        #expect(AuthenticatedSessionPool.authFingerprint(for: authA) != "none")
        #expect(AuthenticatedSessionPool.authFingerprint(for: authA) != AuthenticatedSessionPool.authFingerprint(for: authB))

        let sessionA1 = pool.session(for: authA)
        let sessionA2 = pool.session(for: authA)
        let sessionB = pool.session(for: authB)
        #expect(sessionA1 === sessionA2)
        #expect(sessionA1 !== sessionB)

        #expect(sessionA1.configuration.urlCache == nil)
        #expect(sessionA1.configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(sessionA1.configuration.httpShouldSetCookies == true)
        let storageA = try #require(sessionA1.configuration.httpCookieStorage)
        let storageB = try #require(sessionB.configuration.httpCookieStorage)
        #expect(storageA !== HTTPCookieStorage.shared)
        #expect(storageB !== HTTPCookieStorage.shared)
        #expect(storageA !== storageB)

        let unauthedNil = pool.session(for: nil)
        let unauthedEmpty = pool.session(for: noCredential)
        #expect(unauthedNil === pool.cookieLessSession)
        #expect(unauthedEmpty === pool.cookieLessSession)
        #expect(unauthedNil !== sessionA1)
        #expect(pool.cookieLessSession.configuration.urlCache == nil)
        #expect(pool.cookieLessSession.configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(pool.cookieLessSession.configuration.httpShouldSetCookies == false)
        #expect(pool.cookieLessSession.configuration.httpCookieAcceptPolicy == .never)
        #expect(pool.cookieLessSession.configuration.httpCookieStorage == nil)

        pool.invalidate(authHeader: authA)
        let sessionA3 = pool.session(for: authA)
        #expect(sessionA3 !== sessionA1)

        pool.invalidateAll()
        let sessionB2 = pool.session(for: authB)
        #expect(sessionB2 !== sessionB)
    }

    @Test func testOPDSAdapterAndPageProviderCookiePolicyByAuthAndTestMode() async throws {
        struct CapturedRequest: Sendable {
            let path: String
            let auth: String?
            let shouldHandleCookies: Bool
            let cachePolicy: URLRequest.CachePolicy
        }

        final class CapturedList: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [CapturedRequest] = []
            func append(_ item: CapturedRequest) {
                lock.withLock { items.append(item) }
            }
            var snapshot: [CapturedRequest] {
                lock.withLock { items }
            }
        }

        let captured = CapturedList()
        let record: @Sendable (URLRequest) -> Void = { request in
            captured.append(
                CapturedRequest(
                    path: request.url?.path ?? "",
                    auth: request.value(forHTTPHeaderField: "Authorization"),
                    shouldHandleCookies: request.httpShouldHandleCookies,
                    cachePolicy: request.cachePolicy
                )
            )
        }
        let feedJSON = Data(#"{"metadata":{"title":"Catalog"}}"#.utf8)
        let manifestJSON = Data(#"{"metadata":{"title":"Book","identifier":"b1"},"readingOrder":[{"href":"/page/0.png","type":"image/png"}]}"#.utf8)
        let pngData = try makePNGData(width: 2, height: 2)

        let (session, host, cleanup) = makeMockSession { request in
            record(request)
            let url = try #require(request.url)
            if url.path == "/feed" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                    feedJSON
                )
            }
            if url.path == "/manifest" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds-publication+json"])!,
                    manifestJSON
                )
            }
            if url.path == "/page/0.png" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!,
                    pngData
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let adapter = OPDSAdapter(session: session)
        let feedURL = URL(string: "https://\(host)/feed")!
        let manifestURL = URL(string: "https://\(host)/manifest")!
        let pageURL = URL(string: "https://\(host)/page/0.png")!
        let auth = authorization("Basic dXNlcjpwYXNz", host: host)

        _ = try await adapter.detectAndFetchFeed(url: feedURL, authHeader: nil)
        _ = try await adapter.detectAndFetchFeed(url: feedURL, authHeader: authorization("", host: host))
        _ = try await adapter.detectAndFetchFeed(url: feedURL, authHeader: auth)
        _ = try await adapter.detectAndFetchFeed(url: feedURL, authHeader: auth, allowCookies: false)
        _ = try await adapter.fetchPublicationManifest(url: manifestURL, authHeader: nil)
        _ = try await adapter.fetchPublicationManifest(url: manifestURL, authHeader: auth)

        let unauthedPages = OPDSRemotePageProvider(pageLinks: [OPDSLink(href: pageURL)], authHeader: nil, session: session)
        _ = try await unauthedPages.pageData(at: 0)
        let authedPages = OPDSRemotePageProvider(pageLinks: [OPDSLink(href: pageURL)], authHeader: auth, session: session)
        _ = try await authedPages.pageData(at: 0)

        let snapshot = captured.snapshot

        try #require(snapshot.count == 8)
        #expect(snapshot[0].shouldHandleCookies == false)
        #expect(snapshot[1].shouldHandleCookies == false)
        #expect(snapshot[2].shouldHandleCookies == true)
        #expect(snapshot[3].shouldHandleCookies == false)
        #expect(snapshot[4].shouldHandleCookies == false)
        #expect(snapshot[5].shouldHandleCookies == true)
        #expect(snapshot[6].shouldHandleCookies == false)
        #expect(snapshot[6].cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(snapshot[7].shouldHandleCookies == true)
        #expect(snapshot[7].cachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test(.needsLoopback)
    func testOPDSAdapterReplaysEphemeralCookieOnlyWithinMatchingCredentialSession() async throws {
        let authA = "Basic \(Data("alice:secretA-\(UUID().uuidString)".utf8).base64EncodedString())"
        let authB = "Basic \(Data("bob:secretB-\(UUID().uuidString)".utf8).base64EncodedString())"
        let sessionCookieA = "KOMGA-SESSION=session-a-\(UUID().uuidString)"
        let staleSharedCookieValue = "stale-shared-\(UUID().uuidString)"

        final class RecordedList: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(path: String, cookie: String?, auth: String?)] = []
            func append(_ item: (path: String, cookie: String?, auth: String?)) {
                lock.withLock { items.append(item) }
            }
            var snapshot: [(path: String, cookie: String?, auth: String?)] {
                lock.withLock { items }
            }
        }
        let recordedCookiesByPath = RecordedList()

        let server = try LoopbackHTTPServer { path, headers in
            let auth = headers["authorization"]
            let cookie = headers["cookie"]
            recordedCookiesByPath.append((path: path, cookie: cookie, auth: auth))

            if path == "/opds/v2/catalog" {
                if auth == authA {
                    return (
                        200,
                        [
                            "Content-Type": "application/opds+json",
                            "Set-Cookie": "\(sessionCookieA); Path=/; HttpOnly",
                        ],
                        Data(#"{"metadata":{"title":"Komga A"}}"#.utf8)
                    )
                }
                if auth == authB {
                    return (
                        200,
                        ["Content-Type": "application/opds+json"],
                        Data(#"{"metadata":{"title":"Komga B"}}"#.utf8)
                    )
                }
                // Simulate Komga accepting a valid KOMGA-SESSION cookie even without Authorization header.
                if let cookie, cookie.contains(staleSharedCookieValue) || cookie.contains(sessionCookieA) {
                    return (
                        200,
                        ["Content-Type": "application/opds+json"],
                        Data(#"{"metadata":{"title":"Cookie Fallback"}}"#.utf8)
                    )
                }
                return (401, ["Content-Type": "text/plain"], Data("Unauthorized".utf8))
            }
            if path == "/cover" {
                return (200, ["Content-Type": "image/png"], Data([0x89, 0x50, 0x4E, 0x47]))
            }
            return (404, ["Content-Type": "text/plain"], Data())
        }
        defer { server.stop() }

        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let feedURL = baseURL.appendingPathComponent("opds/v2/catalog")
        let coverURL = baseURL.appendingPathComponent("cover")
        let sourceA = SourceAuthorization(headerValue: authA, sourceURL: feedURL)
        let sourceB = SourceAuthorization(headerValue: authB, sourceURL: feedURL)
        defer {
            AuthenticatedSessionPool.shared.invalidate(authHeader: sourceA)
            AuthenticatedSessionPool.shared.invalidate(authHeader: sourceB)
        }

        // Plant a stale KOMGA-SESSION cookie in persistent HTTPCookieStorage.shared.
        let staleCookie = try #require(
            HTTPCookie(properties: [
                .domain: "127.0.0.1",
                .path: "/",
                .name: "KOMGA-SESSION",
                .value: staleSharedCookieValue,
            ])
        )
        HTTPCookieStorage.shared.setCookie(staleCookie)
        defer { HTTPCookieStorage.shared.deleteCookie(staleCookie) }

        let adapter = OPDSAdapter()

        // 1. Missing credentials must fail with 401 instead of replaying HTTPCookieStorage.shared.
        await #expect(throws: OPDSError.unauthorized) {
            _ = try await adapter.detectAndFetchFeed(url: feedURL, authHeader: nil)
        }

        // 2. Authenticated feed fetch sets KOMGA-SESSION in authA's ephemeral jar, not HTTPCookieStorage.shared.
        let (_, feedA) = try await adapter.detectAndFetchFeed(url: feedURL, authHeader: sourceA)
        #expect(feedA.title == "Komga A")
        let sharedCookies = HTTPCookieStorage.shared.cookies(for: baseURL) ?? []
        #expect(!sharedCookies.contains { $0.value == sessionCookieA.replacingOccurrences(of: "KOMGA-SESSION=", with: "") })

        // 3. A cover request sharing authA's ephemeral session replays KOMGA-SESSION (avoids Komga BCrypt storm).
        var coverRequest = URLRequest(url: coverURL)
        coverRequest.httpMethod = "GET"
        coverRequest.setValue(authA, forHTTPHeaderField: "Authorization")
        coverRequest.httpShouldHandleCookies = true
        let (_, coverResp) = try await AuthenticatedSessionPool.shared.data(for: coverRequest, authHeader: sourceA)
        #expect((coverResp as? HTTPURLResponse)?.statusCode == 200)

        // 4. Different credentials (authB) must NOT receive authA's KOMGA-SESSION cookie.
        _ = try await adapter.detectAndFetchFeed(url: feedURL, authHeader: sourceB)

        // 5. Test Connection (allowCookies: false) with authA must NOT send authA's cached cookie.
        _ = try await adapter.detectAndFetchFeed(url: feedURL, authHeader: sourceA, allowCookies: false)

        // 6. After invalidating authA, the next request with authA must NOT send the evicted cookie.
        AuthenticatedSessionPool.shared.invalidate(authHeader: sourceA)
        _ = try await adapter.detectAndFetchFeed(url: feedURL, authHeader: sourceA)

        let requests = recordedCookiesByPath.snapshot

        try #require(requests.count == 6)
        #expect(requests[0].cookie == nil)
        #expect(requests[1].cookie == nil)
        #expect(requests[2].path == "/cover")
        #expect(requests[2].cookie?.contains(sessionCookieA) == true)
        #expect(requests[3].auth == authB)
        #expect(requests[3].cookie == nil)
        #expect(requests[4].auth == authA)
        #expect(requests[4].cookie == nil)
        #expect(requests[5].auth == authA)
        #expect(requests[5].cookie == nil)
    }

    @Test func testAuthenticatedSessionPoolConcurrentInvalidationDoesNotCrashInFlightRequests() async throws {
        let host = "opds-pool-\(UUID().uuidString.lowercased()).local"
        OPDSMockURLProtocol.register(host: host) { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/plain"]
            )!
            return (response, Data("ok".utf8))
        }
        defer { OPDSMockURLProtocol.unregister(host: host) }

        let pool = AuthenticatedSessionPool(protocolClasses: [OPDSMockURLProtocol.self])
        let auth = "Basic \(Data("stress:secret-\(UUID().uuidString)".utf8).base64EncodedString())"
        let url = URL(string: "http://\(host)/ping")!
        let source = SourceAuthorization(headerValue: auth, sourceURL: url)

        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<24 {
                group.addTask {
                    var req = URLRequest(url: url)
                    req.httpMethod = "GET"
                    req.setValue(auth, forHTTPHeaderField: "Authorization")
                    let (_, response) = try await pool.data(for: req, authHeader: source)
                    return (response as? HTTPURLResponse)?.statusCode ?? 0
                }
                group.addTask {
                    pool.invalidate(authHeader: source)
                    return 200
                }
            }
            for try await status in group {
                #expect(status == 200)
            }
        }
    }

    @Test(.needsLoopback)
    func testOPDSAdapterUsesInjectedThrowawaySessionPoolForCookieGate() async throws {
        let cookieValue = "gate-\(UUID().uuidString)"
        let server = try LoopbackHTTPServer { path, headers in
            guard headers["cookie"]?.contains("GATE=\(cookieValue)") == true else {
                return (
                    302,
                    [
                        "Location": path,
                        "Set-Cookie": "GATE=\(cookieValue); Path=/",
                    ],
                    Data()
                )
            }
            return (
                200,
                ["Content-Type": "application/opds+json"],
                Data(#"{"metadata":{"title":"Gated OPDS"}}"#.utf8)
            )
        }
        defer { server.stop() }

        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let feedURL = baseURL.appendingPathComponent("opds/v2/catalog")
        let unauthed = SourceAuthorization(headerValue: nil, sourceURL: feedURL, keepsCookies: true)
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: unauthed) }

        let throwaway = AuthenticatedSessionPool()
        let adapter = OPDSAdapter(sessions: throwaway)
        let (_, feed) = try await adapter.detectAndFetchFeed(
            url: feedURL,
            authHeader: unauthed,
            allowCookies: true
        )
        #expect(feed.title == "Gated OPDS")
        #expect(throwaway.hasCookies(for: feedURL, authHeader: unauthed))
        #expect(!AuthenticatedSessionPool.shared.hasCookies(for: feedURL, authHeader: unauthed))
        let sharedCookies = HTTPCookieStorage.shared.cookies(for: baseURL) ?? []
        #expect(!sharedCookies.contains { $0.value == cookieValue })
    }

    @Test(.needsLoopback)
    func testAuthenticatedSessionPoolHasCookiesReflectsOriginIsolationAndInvalidation() async throws {
        let cookieValue = "pool-\(UUID().uuidString)"
        let server = try LoopbackHTTPServer { _, _ in
            (
                200,
                [
                    "Content-Type": "application/opds+json",
                    "Set-Cookie": "SESSION=\(cookieValue); Path=/",
                ],
                Data(#"{"metadata":{"title":"Pool"}}"#.utf8)
            )
        }
        defer { server.stop() }

        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let feedURL = baseURL.appendingPathComponent("opds")
        let otherOriginURL = URL(string: "http://127.0.0.1:\(server.port == 65535 ? 1 : server.port + 1)/opds")!
        let auth = SourceAuthorization(headerValue: nil, sourceURL: feedURL, keepsCookies: true)
        let pool = AuthenticatedSessionPool()

        #expect(!pool.hasCookies(for: feedURL, authHeader: auth))
        _ = try await pool.data(for: URLRequest(url: feedURL, authorization: auth), authHeader: auth)
        #expect(pool.hasCookies(for: feedURL, authHeader: auth))
        #expect(!pool.hasCookies(for: otherOriginURL, authHeader: auth))

        pool.invalidate(authHeader: auth)
        #expect(!pool.hasCookies(for: feedURL, authHeader: auth))
    }

    // MARK: - OPDS Library Discovery, Per-Library Crawl & Facet Skipping

    /// Two libraries, and lists beside them that the crawl has to leave alone. Its root is at "/opds/v2/catalog".
    private static let komgaCatalog: [String: String] = {
        let rootJSON = """
        {
          "metadata": { "title": "Komga" },
          "links": [
            { "rel": "self", "href": "/opds/v2/catalog", "type": "application/opds+json" },
            { "rel": "start", "href": "/opds/v2/catalog", "type": "application/opds+json" }
          ],
          "navigation": [
            { "title": "Recommended", "href": "/opds/v2/catalog", "type": "application/opds+json" },
            { "title": "Browse", "href": "/opds/v2/libraries/browse", "type": "application/opds+json" },
            { "title": "Collections", "href": "/opds/v2/collections", "type": "application/opds+json" },
            { "title": "Read lists", "href": "/opds/v2/readlists", "type": "application/opds+json" }
          ],
          "groups": [
            {
              "metadata": { "title": "Libraries" },
              "navigation": [
                { "title": "Comics", "href": "/opds/v2/libraries/0000000COMICS", "type": "application/opds+json" },
                { "title": "Manga", "href": "/opds/v2/libraries/00000000MANGA", "type": "application/opds+json" }
              ]
            },
            {
              "metadata": { "title": "Keep Reading", "numberOfItems": 1 },
              "links": [{ "rel": "self", "href": "/opds/v2/keep-reading", "type": "application/opds+json" }],
              "publications": [
                {
                  "metadata": {
                    "identifier": "komga-c1-1",
                    "title": "Saga Vol. 1",
                    "belongsTo": { "series": { "name": "Saga", "identifier": "series-saga", "position": 1 } }
                  },
                  "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/saga-1.cbz", "type": "application/vnd.comicbook+zip" }]
                }
              ]
            },
            {
              "metadata": { "title": "Latest Books", "numberOfItems": 1 },
              "links": [{ "rel": "self", "href": "/opds/v2/books/latest", "type": "application/opds+json" }],
              "publications": []
            },
            {
              "metadata": { "title": "Latest Series", "numberOfItems": 1 },
              "links": [{ "rel": "self", "href": "/opds/v2/series/latest", "type": "application/opds+json" }],
              "navigation": []
            }
          ]
        }
        """

        let comicsLibraryJSON = """
        {
          "metadata": { "title": "Comics" },
          "navigation": [
            { "title": "Recommended", "href": "/opds/v2/libraries/0000000COMICS", "type": "application/opds+json" },
            { "title": "Browse", "href": "/opds/v2/libraries/0000000COMICS/browse", "type": "application/opds+json" },
            { "title": "Collections", "href": "/opds/v2/libraries/0000000COMICS/collections", "type": "application/opds+json" },
            { "title": "Read lists", "href": "/opds/v2/libraries/0000000COMICS/readlists", "type": "application/opds+json" }
          ]
        }
        """

        let comicsBrowsePage0JSON = """
        {
          "metadata": { "title": "Comics Browse" },
          "links": [
            { "rel": "self", "href": "/opds/v2/libraries/0000000COMICS/browse", "type": "application/opds+json" },
            { "rel": "next", "href": "/opds/v2/libraries/0000000COMICS/browse?page=1", "type": "application/opds+json" }
          ],
          "groups": [
            {
              "metadata": { "title": "Series", "numberOfItems": 2 },
              "navigation": [
                { "title": "Saga", "href": "/opds/v2/series/series-saga", "type": "application/opds+json" }
              ]
            },
            {
              "metadata": { "title": "Publisher" },
              "navigation": [
                { "title": "Image Comics", "href": "/opds/v2/libraries/0000000COMICS/browse?publisher=Image+Comics", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """

        let comicsBrowsePage1JSON = """
        {
          "metadata": { "title": "Comics Browse" },
          "links": [
            { "rel": "self", "href": "/opds/v2/libraries/0000000COMICS/browse?page=1", "type": "application/opds+json" }
          ],
          "groups": [
            {
              "metadata": { "title": "Series", "numberOfItems": 2 },
              "navigation": [
                { "title": "Hellboy", "href": "/opds/v2/series/series-hellboy", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """

        let mangaLibraryJSON = """
        {
          "metadata": { "title": "Manga" },
          "navigation": [
            { "title": "Recommended", "href": "/opds/v2/libraries/00000000MANGA", "type": "application/opds+json" },
            { "title": "Browse", "href": "/opds/v2/libraries/00000000MANGA/browse", "type": "application/opds+json" }
          ]
        }
        """

        let mangaBrowseJSON = """
        {
          "metadata": { "title": "Manga Browse" },
          "groups": [
            {
              "metadata": { "title": "Series", "numberOfItems": 1 },
              "navigation": [
                { "title": "Yotsuba&!", "href": "/opds/v2/series/series-yotsuba", "type": "application/opds+json" }
              ]
            },
            {
              "metadata": { "title": "Publisher" },
              "navigation": [
                { "title": "Yen Press", "href": "/opds/v2/libraries/00000000MANGA/browse?publisher=Yen+Press", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """

        @Sendable func seriesJSON(seriesID: String, seriesName: String, bookID: String, bookTitle: String) -> String {
            """
            {
              "metadata": { "title": "\(seriesName)" },
              "publications": [
                {
                  "metadata": {
                    "identifier": "\(bookID)",
                    "title": "\(bookTitle)",
                    "belongsTo": { "series": { "name": "\(seriesName)", "identifier": "\(seriesID)", "position": 1 } }
                  },
                  "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/\(bookID).cbz", "type": "application/vnd.comicbook+zip" }]
                }
              ]
            }
            """
        }

        return [
            "/opds/v2/catalog": rootJSON,
            "/opds/v2/libraries/0000000COMICS": comicsLibraryJSON,
            "/opds/v2/libraries/0000000COMICS/browse": comicsBrowsePage0JSON,
            "/opds/v2/libraries/0000000COMICS/browse?page=1": comicsBrowsePage1JSON,
            "/opds/v2/libraries/00000000MANGA": mangaLibraryJSON,
            "/opds/v2/libraries/00000000MANGA/browse": mangaBrowseJSON,
            "/opds/v2/series/series-saga":
                seriesJSON(seriesID: "series-saga", seriesName: "Saga", bookID: "komga-c1-1", bookTitle: "Saga Vol. 1"),
            "/opds/v2/series/series-hellboy":
                seriesJSON(seriesID: "series-hellboy", seriesName: "Hellboy", bookID: "komga-c2-1", bookTitle: "Hellboy Vol. 1"),
            "/opds/v2/series/series-yotsuba":
                seriesJSON(seriesID: "series-yotsuba", seriesName: "Yotsuba&!", bookID: "komga-m1-1", bookTitle: "Yotsuba&! Vol. 1"),
        ]
    }()

    @Test func testKomgaOPDS2DiscoversLibrariesAndSkipsPublisherFacetsAndGlobalBrowse() async throws {
        let requestedURLs = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let pathAndQuery = url.path + (url.query.map { "?\($0)" } ?? "")
            requestedURLs.modify { $0.append(pathAndQuery) }
            guard let body = Self.komgaCatalog[pathAndQuery] else {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2/catalog")!,
            sourceID: "komga",
            authHeader: nil
        )

        #expect(index.isComplete)
        #expect(index.libraries == [
            OPDSLibrary(sourceID: "komga", remoteKey: "0000000COMICS", name: "Comics", sortOrder: 0),
            OPDSLibrary(sourceID: "komga", remoteKey: "00000000MANGA", name: "Manga", sortOrder: 1),
        ])
        let comicsID = OPDSLibrary.makeID(sourceID: "komga", remoteKey: "0000000COMICS")
        let mangaID = OPDSLibrary.makeID(sourceID: "komga", remoteKey: "00000000MANGA")
        #expect(index.seriesLibraryIDs["komga:series:series-saga"] == [comicsID])
        #expect(index.seriesLibraryIDs["komga:series:series-hellboy"] == [comicsID])
        #expect(index.seriesLibraryIDs["komga:series:series-yotsuba"] == [mangaID])

        let requested = requestedURLs.get()
        #expect(!requested.contains { $0.contains("publisher=") })
        #expect(!requested.contains("/opds/v2/libraries/browse"))
        #expect(!requested.contains { $0.contains("collections") || $0.contains("readlists") || $0.contains("keep-reading") })
        // Asked for after all others, only to see what is new.
        #expect(requested.filter { $0.contains("latest") } == ["/opds/v2/books/latest"])
    }

    @Test func testSharedSeriesAcrossTwoLibrariesFetchedOnceAndRecordsBothMemberships() async throws {
        let rootJSON = """
        {
          "metadata": { "title": "Komga" },
          "groups": [
            {
              "metadata": { "title": "Libraries" },
              "navigation": [
                { "title": "Library A", "href": "/opds/v2/libraries/lib-a", "type": "application/opds+json" },
                { "title": "Library B", "href": "/opds/v2/libraries/lib-b", "type": "application/opds+json" }
              ]
            },
            {
              "metadata": { "title": "Keep Reading" },
              "publications": [
                {
                  "metadata": {
                    "identifier": "only-a-book",
                    "title": "Only A Vol. 1",
                    "belongsTo": { "series": { "name": "Only A", "identifier": "only-a", "position": 1 } }
                  },
                  "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/only-a.cbz", "type": "application/vnd.comicbook+zip" }]
                }
              ]
            }
          ]
        }
        """

        let libAJSON = """
        {
          "metadata": { "title": "Library A" },
          "navigation": [
            { "title": "Browse", "href": "/opds/v2/libraries/lib-a/browse", "type": "application/opds+json" }
          ]
        }
        """
        let libABrowseJSON = """
        {
          "metadata": { "title": "Browse" },
          "groups": [
            {
              "metadata": { "title": "Series", "numberOfItems": 2 },
              "navigation": [
                { "title": "Shared Series", "href": "/opds/v2/series/shared", "type": "application/opds+json" },
                { "title": "Only A", "href": "/opds/v2/series/only-a", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """
        let libBJSON = """
        {
          "metadata": { "title": "Library B" },
          "navigation": [
            { "title": "Browse", "href": "/opds/v2/libraries/lib-b/browse", "type": "application/opds+json" }
          ]
        }
        """
        let libBBrowseJSON = """
        {
          "metadata": { "title": "Browse" },
          "groups": [
            {
              "metadata": { "title": "Series", "numberOfItems": 1 },
              "navigation": [
                { "title": "Shared Series", "href": "/opds/v2/series/shared", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """
        let sharedPage1JSON = """
        {
          "metadata": { "title": "Shared Series" },
          "links": [{ "rel": "next", "href": "/opds/v2/series/shared?page=2", "type": "application/opds+json" }],
          "publications": [
            {
              "metadata": {
                "identifier": "shared-1",
                "title": "Shared Vol. 1",
                "belongsTo": { "series": { "name": "Shared Series", "identifier": "shared", "position": 1 } }
              },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/shared-1.cbz", "type": "application/vnd.comicbook+zip" }]
            }
          ]
        }
        """
        let sharedPage2JSON = """
        {
          "metadata": { "title": "Shared Series" },
          "publications": [
            {
              "metadata": {
                "identifier": "shared-2",
                "title": "Shared Page 2 Vol. 1",
                "belongsTo": { "series": { "name": "Shared Page 2", "identifier": "shared-page2", "position": 1 } }
              },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/shared-2.cbz", "type": "application/vnd.comicbook+zip" }]
            }
          ]
        }
        """
        let onlyAJSON = """
        {
          "metadata": { "title": "Only A" },
          "publications": [
            {
              "metadata": {
                "identifier": "only-a-book",
                "title": "Only A Vol. 1",
                "belongsTo": { "series": { "name": "Only A", "identifier": "only-a", "position": 1 } }
              },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/only-a.cbz", "type": "application/vnd.comicbook+zip" }]
            }
          ]
        }
        """

        let requested = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let pathAndQuery = url.path + (url.query.map { "?\($0)" } ?? "")
            requested.modify { $0.append(pathAndQuery) }
            let body: String
            switch pathAndQuery {
            case "/opds/v2/catalog": body = rootJSON
            case "/opds/v2/libraries/lib-a": body = libAJSON
            case "/opds/v2/libraries/lib-a/browse": body = libABrowseJSON
            case "/opds/v2/libraries/lib-b": body = libBJSON
            case "/opds/v2/libraries/lib-b/browse": body = libBBrowseJSON
            case "/opds/v2/series/shared": body = sharedPage1JSON
            case "/opds/v2/series/shared?page=2": body = sharedPage2JSON
            case "/opds/v2/series/only-a": body = onlyAJSON
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2/catalog")!,
            sourceID: "komga",
            authHeader: nil
        )

        #expect(index.isComplete)
        #expect(requested.get().filter { $0 == "/opds/v2/series/shared" }.count == 1)
        #expect(requested.get().filter { $0 == "/opds/v2/series/shared?page=2" }.count == 1)
        let libAID = OPDSLibrary.makeID(sourceID: "komga", remoteKey: "lib-a")
        let libBID = OPDSLibrary.makeID(sourceID: "komga", remoteKey: "lib-b")
        #expect(index.seriesLibraryIDs["komga:series:shared"] == [libAID, libBID])
        #expect(index.seriesLibraryIDs["komga:series:shared-page2"] == [libAID, libBID])
        #expect(index.seriesLibraryIDs["komga:series:only-a"] == [libAID])
        #expect(index.volumes.count == 3)
    }

    private static let stumpMangaUUID = "11111111-0000-4000-8000-000000000001"
    private static let stumpComicsUUID = "11111111-0000-4000-8000-000000000002"

    /// Two libraries with one series each. Its root is at "/opds/v2.0/catalog".
    private static let stumpCatalog: [String: String] = {
        let mangaUUID = stumpMangaUUID
        let comicsUUID = stumpComicsUUID
        let rootJSON = """
        {
          "metadata": { "title": "Stump" },
          "groups": [
            {
              "metadata": { "title": "Libraries" },
              "navigation": [
                { "title": "Manga", "href": "/opds/v2.0/libraries/\(mangaUUID)", "type": "application/opds+json" },
                { "title": "Comics", "href": "/opds/v2.0/libraries/\(comicsUUID)", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """

        @Sendable func stumpLibraryJSON(name: String, uuid: String) -> String {
            """
            {
              "metadata": { "title": "\(name)" },
              "navigation": [
                { "title": "All Series", "href": "/opds/v2.0/libraries/\(uuid)/series", "type": "application/opds+json" }
              ],
              "groups": [
                {
                  "metadata": { "title": "Library Books - All", "numberOfItems": 10 },
                  "links": [{ "rel": "self", "href": "/opds/v2.0/libraries/\(uuid)/books", "type": "application/opds+json" }],
                  "publications": []
                },
                {
                  "metadata": { "title": "Library Books - Latest", "numberOfItems": 10 },
                  "links": [{ "rel": "self", "href": "/opds/v2.0/libraries/\(uuid)/books/latest", "type": "application/opds+json" }],
                  "publications": []
                },
                {
                  "metadata": { "title": "Library Series", "numberOfItems": 10 },
                  "links": [{ "rel": "self", "href": "/opds/v2.0/libraries/\(uuid)/series/preview", "type": "application/opds+json" }],
                  "navigation": []
                }
              ]
            }
            """
        }

        let mangaSeriesList = """
        {
          "metadata": { "title": "All Series" },
          "navigation": [
            { "title": "Akira", "href": "/opds/v2.0/series/akira", "type": "application/opds+json" }
          ]
        }
        """
        let comicsSeriesList = """
        {
          "metadata": { "title": "All Series" },
          "navigation": [
            { "title": "Watchmen", "href": "/opds/v2.0/series/watchmen", "type": "application/opds+json" }
          ]
        }
        """
        @Sendable func seriesFeed(id: String, title: String) -> String {
            """
            {
              "metadata": { "title": "\(title)" },
              "publications": [
                {
                  "metadata": {
                    "identifier": "\(id)-1",
                    "title": "\(title) Vol. 1",
                    "belongsTo": { "series": { "name": "\(title)", "identifier": "\(id)", "position": 1 } }
                  },
                  "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/\(id)-1.cbz", "type": "application/vnd.comicbook+zip" }]
                }
              ]
            }
            """
        }

        return [
            "/opds/v2.0/catalog": rootJSON,
            "/opds/v2.0/libraries/\(mangaUUID)": stumpLibraryJSON(name: "Manga", uuid: mangaUUID),
            "/opds/v2.0/libraries/\(comicsUUID)": stumpLibraryJSON(name: "Comics", uuid: comicsUUID),
            "/opds/v2.0/libraries/\(mangaUUID)/series": mangaSeriesList,
            "/opds/v2.0/libraries/\(comicsUUID)/series": comicsSeriesList,
            "/opds/v2.0/series/akira": seriesFeed(id: "akira", title: "Akira"),
            "/opds/v2.0/series/watchmen": seriesFeed(id: "watchmen", title: "Watchmen"),
        ]
    }()

    @Test func testStumpOPDS2DiscoversLibrariesViaAllSeriesAndSkipsPreviewGroups() async throws {
        let mangaUUID = Self.stumpMangaUUID
        let comicsUUID = Self.stumpComicsUUID
        let requested = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            requested.modify { $0.append(url.path) }
            guard let body = Self.stumpCatalog[url.path] else {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2.0/catalog")!,
            sourceID: "stump2",
            authHeader: nil
        )

        #expect(index.isComplete)
        #expect(index.libraries == [
            OPDSLibrary(sourceID: "stump2", remoteKey: mangaUUID, name: "Manga", sortOrder: 0),
            OPDSLibrary(sourceID: "stump2", remoteKey: comicsUUID, name: "Comics", sortOrder: 1),
        ])
        let mangaID = OPDSLibrary.makeID(sourceID: "stump2", remoteKey: mangaUUID)
        let comicsID = OPDSLibrary.makeID(sourceID: "stump2", remoteKey: comicsUUID)
        #expect(index.seriesLibraryIDs["stump2:series:akira"] == [mangaID])
        #expect(index.seriesLibraryIDs["stump2:series:watchmen"] == [comicsID])
        let paths = requested.get()
        #expect(!paths.contains { $0.contains("/books") || $0.contains("/preview") })
    }

    /// Two libraries as Stump and Kavita have them in OPDS 1.2, with their series in the first list of each.
    private static let kavitaCatalog: [String: String] = {
        let rootXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <id>urn:stump:catalog</id>
          <title>Stump</title>
          <entry>
            <id>allSeries</id>
            <title>All series</title>
            <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=navigation" href="/opds/v1.2/series"/>
          </entry>
          <entry>
            <id>allLibraries</id>
            <title>All libraries</title>
            <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=navigation" href="/opds/v1.2/libraries"/>
          </entry>
        </feed>
        """
        let librariesXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <id>urn:stump:libraries</id>
          <title>All libraries</title>
          <entry>
            <id>lib-1</id>
            <title>Comics</title>
            <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=navigation" href="/opds/v1.2/libraries/1"/>
          </entry>
          <entry>
            <id>lib-2</id>
            <title>Manga</title>
            <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=navigation" href="/opds/v1.2/libraries/2"/>
          </entry>
        </feed>
        """
        @Sendable func libraryXML(id: String, name: String, seriesID: String, seriesTitle: String) -> String {
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <feed xmlns="http://www.w3.org/2005/Atom">
              <id>urn:stump:lib:\(id)</id>
              <title>\(name)</title>
              <entry>
                <id>allBooks</id>
                <title>All books</title>
                <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=acquisition" href="/opds/v1.2/libraries/\(id)/books"/>
              </entry>
              <entry>
                <id>\(seriesID)</id>
                <title>\(seriesTitle)</title>
                <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=acquisition" href="/opds/v1.2/series/\(seriesID)"/>
              </entry>
            </feed>
            """
        }
        @Sendable func seriesXML(id: String, title: String) -> String {
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <feed xmlns="http://www.w3.org/2005/Atom">
              <id>urn:stump:series:\(id)</id>
              <title>\(title)</title>
              <entry>
                <id>\(id)-1</id>
                <title>\(title) Vol. 1</title>
                <link rel="http://opds-spec.org/acquisition" type="application/vnd.comicbook+zip" href="/books/\(id)-1.cbz"/>
              </entry>
            </feed>
            """
        }

        return [
            "/opds/v1.2/catalog": rootXML,
            "/opds/v1.2/libraries": librariesXML,
            "/opds/v1.2/libraries/1": libraryXML(id: "1", name: "Comics", seriesID: "batman", seriesTitle: "Batman"),
            "/opds/v1.2/libraries/2": libraryXML(id: "2", name: "Manga", seriesID: "naruto", seriesTitle: "Naruto"),
            "/opds/v1.2/series/batman": seriesXML(id: "batman", title: "Batman"),
            "/opds/v1.2/series/naruto": seriesXML(id: "naruto", title: "Naruto"),
        ]
    }()

    @Test func testStumpAndKavitaOPDS12PreferLibrariesAndSkipAllBooks() async throws {
        let requested = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            requested.modify { $0.append(url.path) }
            guard let body = Self.kavitaCatalog[url.path] else {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/atom+xml"])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let reports = LockedBox<[OPDSCrawlProgress]>([])
        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v1.2/catalog")!,
            sourceID: "stump1",
            authHeader: nil,
            reportProgress: { report in reports.modify { $0.append(report) } }
        )

        #expect(index.isComplete)
        #expect(index.libraries == [
            OPDSLibrary(sourceID: "stump1", remoteKey: "1", name: "Comics", sortOrder: 0),
            OPDSLibrary(sourceID: "stump1", remoteKey: "2", name: "Manga", sortOrder: 1),
        ])
        let comicsID = OPDSLibrary.makeID(sourceID: "stump1", remoteKey: "1")
        let mangaID = OPDSLibrary.makeID(sourceID: "stump1", remoteKey: "2")
        #expect(index.seriesLibraryIDs["stump1:series:batman"] == [comicsID])
        #expect(index.seriesLibraryIDs["stump1:series:naruto"] == [mangaID])

        // Each library links to its series itself, beside the list of its books, which is none.
        #expect(stages(of: reports.get()) == [
            .catalog,
            .findingSeries(found: 1),
            .series(read: 0, listed: 1, library: "Comics"), .series(read: 1, listed: 1, library: "Comics"),
            .findingSeries(found: 1),
            .series(read: 0, listed: 1, library: "Manga"), .series(read: 1, listed: 1, library: "Manga"),
        ])
        #expect(index.seriesCount == .init(read: 2, listed: 2))

        let paths = requested.get()
        #expect(!paths.contains("/opds/v1.2/series"))
        #expect(!paths.contains { $0.hasSuffix("/books") })
    }

    @Test func testSingleLibraryServerPersistsLibraryAndTaxonomyServerLeavesLibrariesEmpty() async throws {
        let singleRootJSON = """
        {
          "metadata": { "title": "Single Library Komga" },
          "groups": [
            {
              "metadata": { "title": "Libraries" },
              "navigation": [
                { "title": "Manga", "href": "/opds/v2/libraries/ONLY1", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """
        let singleLibJSON = """
        {
          "metadata": { "title": "Manga" },
          "navigation": [
            { "title": "Browse", "href": "/opds/v2/libraries/ONLY1/browse", "type": "application/opds+json" }
          ]
        }
        """
        let singleBrowseJSON = """
        {
          "metadata": { "title": "Browse" },
          "groups": [
            {
              "metadata": { "title": "Series", "numberOfItems": 1 },
              "navigation": [
                { "title": "Blame!", "href": "/opds/v2/series/blame", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """
        let blameJSON = """
        {
          "metadata": { "title": "Blame!" },
          "publications": [
            {
              "metadata": {
                "identifier": "blame-1",
                "title": "Blame! Vol. 1",
                "belongsTo": { "series": { "name": "Blame!", "identifier": "blame", "position": 1 } }
              },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/blame-1.cbz", "type": "application/vnd.comicbook+zip" }]
            }
          ]
        }
        """
        let calibreRootXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <id>urn:calibre:root</id>
          <title>Calibre-Web</title>
          <entry>
            <id>urn:calibre:authors</id>
            <title>Authors</title>
            <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=navigation" href="/opds/author"/>
          </entry>
          <entry>
            <id>urn:calibre:books</id>
            <title>Books</title>
            <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=acquisition" href="/opds/books"/>
          </entry>
        </feed>
        """
        let calibreBooksXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <id>urn:calibre:books</id>
          <title>Books</title>
          <entry>
            <id>book-1</id>
            <title>Kokoro</title>
            <link rel="http://opds-spec.org/acquisition" type="application/epub+zip" href="/books/kokoro.epub"/>
          </entry>
        </feed>
        """
        let emptyHubJSON = """
        {
          "metadata": { "title": "Empty Hub" },
          "groups": [
            { "metadata": { "title": "Libraries" }, "navigation": [] }
          ],
          "navigation": [
            { "title": "All Series", "href": "/empty/series", "type": "application/opds+json" }
          ]
        }
        """
        let emptySeriesJSON = """
        {
          "metadata": { "title": "All Series" },
          "navigation": [
            { "title": "Blame!", "href": "/opds/v2/series/blame", "type": "application/opds+json" }
          ]
        }
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let body: String
            let contentType: String
            switch url.path {
            case "/single/catalog":
                body = singleRootJSON; contentType = "application/opds+json"
            case "/opds/v2/libraries/ONLY1":
                body = singleLibJSON; contentType = "application/opds+json"
            case "/opds/v2/libraries/ONLY1/browse":
                body = singleBrowseJSON; contentType = "application/opds+json"
            case "/opds/v2/series/blame":
                body = blameJSON; contentType = "application/opds+json"
            case "/opds":
                body = calibreRootXML; contentType = "application/atom+xml"
            case "/opds/books":
                body = calibreBooksXML; contentType = "application/atom+xml"
            case "/empty/catalog":
                body = emptyHubJSON; contentType = "application/opds+json"
            case "/empty/series":
                body = emptySeriesJSON; contentType = "application/opds+json"
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": contentType])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let adapter = OPDSAdapter(session: session)
        let singleIndex = try await adapter.buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/single/catalog")!,
            sourceID: "single",
            authHeader: nil
        )
        #expect(singleIndex.libraries.count == 1)
        #expect(singleIndex.libraries[0].remoteKey == "ONLY1")
        #expect(singleIndex.seriesLibraryIDs["single:series:blame"] == [singleIndex.libraries[0].id])

        let calibreIndex = try await adapter.buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds")!,
            sourceID: "calibre",
            authHeader: nil
        )
        #expect(calibreIndex.libraries.isEmpty)
        #expect(calibreIndex.seriesLibraryIDs.isEmpty)
        #expect(calibreIndex.volumes.map(\.title) == ["Kokoro"])

        let emptyHubIndex = try await adapter.buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/empty/catalog")!,
            sourceID: "empty",
            authHeader: nil
        )
        #expect(emptyHubIndex.libraries.isEmpty)
        #expect(emptyHubIndex.seriesLibraryIDs.isEmpty)
        #expect(emptyHubIndex.volumes.map(\.title) == ["Blame! Vol. 1"])
    }

    @Test func testLibrariesHubPointingToSeriesFeedsPreservesSeriesContextWithoutFakeLibraries() async throws {
        let rootJSON = """
        {
          "metadata": { "title": "Flat Catalog" },
          "navigation": [
            { "title": "All Libraries", "href": "/api/opds/KEY/libraries", "type": "application/opds+json" }
          ]
        }
        """
        let librariesJSON = """
        {
          "metadata": { "title": "All Libraries" },
          "navigation": [
            { "title": "Dune", "href": "/series/dune", "type": "application/opds+json" }
          ]
        }
        """
        let seriesJSON = """
        {
          "metadata": { "title": "Dune" },
          "publications": [
            {
              "metadata": { "identifier": "dune-1", "title": "Dune 1" },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/dune-1.cbz", "type": "application/vnd.comicbook+zip" }]
            }
          ]
        }
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let body: String
            switch url.path {
            case "/opds": body = rootJSON
            case "/api/opds/KEY/libraries": body = librariesJSON
            case "/series/dune": body = seriesJSON
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds")!,
            sourceID: "flat-lib",
            authHeader: nil
        )
        #expect(index.libraries.isEmpty)
        #expect(index.seriesLibraryIDs.isEmpty)
        #expect(index.series.map(\.title) == ["Dune"])
    }

    @Test func testSameBatchSetAsideSharedURLRecordsBothLibraryMemberships() async throws {
        let rootJSON = """
        {
          "metadata": { "title": "Root" },
          "groups": [
            {
              "metadata": { "title": "Libraries" },
              "navigation": [
                { "title": "Library A", "href": "/opds/v2/libraries/lib-a", "type": "application/opds+json" },
                { "title": "Library B", "href": "/opds/v2/libraries/lib-b", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """
        let libAJSON = """
        {
          "metadata": { "title": "Library A" },
          "navigation": [
            { "title": "All Series", "href": "/opds/v2/libraries/lib-a/series", "type": "application/opds+json" },
            { "title": "Shared Extras", "href": "/opds/v2/extras/shared", "type": "application/opds+json" }
          ]
        }
        """
        let libBJSON = """
        {
          "metadata": { "title": "Library B" },
          "navigation": [
            { "title": "All Series", "href": "/opds/v2/libraries/lib-b/series", "type": "application/opds+json" },
            { "title": "Shared Extras", "href": "/opds/v2/extras/shared", "type": "application/opds+json" }
          ]
        }
        """
        let emptySeriesJSON = """
        { "metadata": { "title": "All Series" }, "navigation": [] }
        """
        let sharedPage1JSON = """
        {
          "metadata": { "title": "Shared Extras" },
          "links": [{ "rel": "next", "href": "/opds/v2/extras/shared?page=2", "type": "application/opds+json" }],
          "publications": [
            {
              "metadata": {
                "identifier": "shared-p1",
                "title": "Shared P1 Vol. 1",
                "belongsTo": { "series": { "name": "Shared P1", "identifier": "shared-p1", "position": 1 } }
              },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/shared-p1.cbz", "type": "application/vnd.comicbook+zip" }]
            }
          ]
        }
        """
        let sharedPage2JSON = """
        {
          "metadata": { "title": "Shared Extras" },
          "publications": [
            {
              "metadata": {
                "identifier": "shared-p2",
                "title": "Shared P2 Vol. 1",
                "belongsTo": { "series": { "name": "Shared P2", "identifier": "shared-p2", "position": 1 } }
              },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/shared-p2.cbz", "type": "application/vnd.comicbook+zip" }]
            }
          ]
        }
        """

        let requested = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let pathAndQuery = url.path + (url.query.map { "?\($0)" } ?? "")
            requested.modify { $0.append(pathAndQuery) }
            let body: String
            switch pathAndQuery {
            case "/opds/v2/catalog": body = rootJSON
            case "/opds/v2/libraries/lib-a": body = libAJSON
            case "/opds/v2/libraries/lib-b": body = libBJSON
            case "/opds/v2/libraries/lib-a/series", "/opds/v2/libraries/lib-b/series": body = emptySeriesJSON
            case "/opds/v2/extras/shared":
                Thread.sleep(forTimeInterval: 0.03)
                body = sharedPage1JSON
            case "/opds/v2/extras/shared?page=2": body = sharedPage2JSON
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2/catalog")!,
            sourceID: "batch",
            authHeader: nil
        )

        #expect(index.isComplete)
        #expect(requested.get().filter { $0 == "/opds/v2/extras/shared" }.count == 1)
        #expect(requested.get().filter { $0 == "/opds/v2/extras/shared?page=2" }.count == 1)
        let libAID = OPDSLibrary.makeID(sourceID: "batch", remoteKey: "lib-a")
        let libBID = OPDSLibrary.makeID(sourceID: "batch", remoteKey: "lib-b")
        #expect(index.seriesLibraryIDs["batch:series:shared-p1"] == [libAID, libBID])
        #expect(index.seriesLibraryIDs["batch:series:shared-p2"] == [libAID, libBID])
    }

    @Test func testLibrariesHubExcludesPathAndTitleShelvesWhileKeepingRealLibraries() async throws {
        let rootJSON = """
        {
          "metadata": { "title": "Root" },
          "groups": [
            {
              "metadata": { "title": "Libraries" },
              "navigation": [
                { "title": "Comics", "href": "/opds/v2/libraries/comics", "type": "application/opds+json" },
                { "title": "Light Novels", "href": "/opds/v2/libraries/ln", "type": "application/opds+json" },
                { "title": "Unread seinen", "href": "/api/opds/KEY/smart-filters/1", "type": "application/opds+json" },
                { "title": "Favorites", "href": "/api/opds/KEY/reading-list", "type": "application/opds+json" },
                { "title": "Reading List", "href": "/opds/v2/libraries/rl", "type": "application/opds+json" },
                { "title": "My Bookshelf", "href": "/opds/v2/series", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """
        let emptyJSON = """
        { "metadata": { "title": "Empty" }, "publications": [] }
        """

        let requested = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            requested.modify { $0.append(url.path) }
            let body = url.path == "/opds/v2/catalog" ? rootJSON : emptyJSON
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2/catalog")!,
            sourceID: "shelves",
            authHeader: nil
        )

        #expect(index.libraries == [
            OPDSLibrary(sourceID: "shelves", remoteKey: "comics", name: "Comics", sortOrder: 0),
            OPDSLibrary(sourceID: "shelves", remoteKey: "ln", name: "Light Novels", sortOrder: 1),
        ])
        let paths = requested.get()
        #expect(!paths.contains { $0.contains("smart-filters") || $0.contains("reading-list") || $0.hasSuffix("/rl") || $0 == "/opds/v2/series" })
    }

    @Test func testRootGroupWholeListSkipsGlobalLibrariesBrowseAndSeries() async throws {
        let rootJSON = """
        {
          "metadata": { "title": "Komga" },
          "groups": [
            {
              "metadata": { "title": "Libraries" },
              "navigation": [
                { "title": "Comics", "href": "/opds/v2/libraries/comics", "type": "application/opds+json" }
              ]
            },
            {
              "metadata": { "title": "All Works", "numberOfItems": 50 },
              "links": [{ "rel": "self", "href": "/opds/v2/libraries/browse", "type": "application/opds+json" }],
              "publications": []
            },
            {
              "metadata": { "title": "All Books", "numberOfItems": 50 },
              "links": [{ "rel": "self", "href": "/opds/v2/series", "type": "application/opds+json" }],
              "publications": []
            }
          ]
        }
        """
        let comicsLibJSON = """
        {
          "metadata": { "title": "Comics" },
          "navigation": [
            { "title": "Browse", "href": "/opds/v2/libraries/comics/browse", "type": "application/opds+json" }
          ]
        }
        """
        let comicsBrowseJSON = """
        {
          "metadata": { "title": "Browse" },
          "groups": [
            {
              "metadata": { "title": "Series", "numberOfItems": 1 },
              "navigation": [
                { "title": "Saga", "href": "/opds/v2/series/saga", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """
        let sagaJSON = """
        {
          "metadata": { "title": "Saga" },
          "publications": [
            {
              "metadata": {
                "identifier": "saga-1",
                "title": "Saga Vol. 1",
                "belongsTo": { "series": { "name": "Saga", "identifier": "saga", "position": 1 } }
              },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/saga-1.cbz", "type": "application/vnd.comicbook+zip" }]
            }
          ]
        }
        """

        let requested = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            requested.modify { $0.append(url.path) }
            let body: String
            switch url.path {
            case "/opds/v2/catalog": body = rootJSON
            case "/opds/v2/libraries/comics": body = comicsLibJSON
            case "/opds/v2/libraries/comics/browse": body = comicsBrowseJSON
            case "/opds/v2/series/saga": body = sagaJSON
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2/catalog")!,
            sourceID: "komga",
            authHeader: nil
        )

        #expect(index.isComplete)
        let paths = requested.get()
        #expect(!paths.contains("/opds/v2/libraries/browse"))
        #expect(!paths.contains("/opds/v2/series"))
        #expect(index.series.map(\.title) == ["Saga"])
    }

    @Test func testSeriesGroupKeepsFacetNamedSeriesWhileSkippingFacetGroupsAndLinks() async throws {
        let rootJSON = """
        {
          "metadata": { "title": "Komga" },
          "groups": [
            {
              "metadata": { "title": "Libraries" },
              "navigation": [
                { "title": "Comics", "href": "/opds/v2/libraries/comics", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """
        let comicsJSON = """
        {
          "metadata": { "title": "Comics" },
          "navigation": [
            { "title": "All Books", "href": "/opds/v2/books", "type": "application/opds+json" },
            { "title": "Language", "href": "/opds/v2/language", "type": "application/opds+json" }
          ],
          "groups": [
            {
              "metadata": { "title": "Series", "numberOfItems": 3 },
              "navigation": [
                { "title": "Tag", "href": "/opds/v2/tag", "type": "application/opds+json" },
                { "title": "Author", "href": "/opds/v2/series/author", "type": "application/opds+json" },
                { "title": "Books", "href": "/opds/v2/series/books", "type": "application/opds+json" }
              ]
            },
            {
              "metadata": { "title": "Genre", "numberOfItems": 1 },
              "navigation": [
                { "title": "Action", "href": "/opds/v2/genres/action", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """
        func singleBookFeed(title: String, id: String, file: String) -> String {
            """
            {
              "metadata": { "title": "\(title)" },
              "publications": [
                {
                  "metadata": { "identifier": "\(id)", "title": "\(title) 1" },
                  "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/\(file).cbz", "type": "application/vnd.comicbook+zip" }]
                }
              ]
            }
            """
        }

        let tagJSON = singleBookFeed(title: "Tag", id: "tag-1", file: "tag-1")
        let authorJSON = singleBookFeed(title: "Author", id: "author-1", file: "author-1")
        let booksJSON = singleBookFeed(title: "Books", id: "books-1", file: "books-1")

        let requested = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            requested.modify { $0.append(url.path) }
            let body: String
            switch url.path {
            case "/opds/v2/catalog": body = rootJSON
            case "/opds/v2/libraries/comics": body = comicsJSON
            case "/opds/v2/tag": body = tagJSON
            case "/opds/v2/series/author": body = authorJSON
            case "/opds/v2/series/books": body = booksJSON
            case "/opds/v2/books": body = """
                { "metadata": { "title": "All Books" }, "publications": [] }
                """
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2/catalog")!,
            sourceID: "komga",
            authHeader: nil
        )

        #expect(Set(index.series.map(\.title)) == ["Tag", "Author", "Books"])
        let paths = requested.get()
        #expect(!paths.contains("/opds/v2/language"))
        #expect(!paths.contains("/opds/v2/genres/action"))
    }

    /// Two libraries as BookLore has them, which list books alone. Only the list of all series names a series.
    private static let bookLoreCatalog: [String: String] = {
        let rootJSON = """
        {
          "metadata": { "title": "BookLore" },
          "groups": [
            {
              "metadata": { "title": "Libraries" },
              "navigation": [
                { "title": "Comics", "href": "/opds/v2/catalog?libraryId=1", "type": "application/opds+json" },
                { "title": "Manga", "href": "/opds/v2/catalog?libraryId=2", "type": "application/opds+json" }
              ]
            }
          ],
          "navigation": [
            { "title": "Series", "href": "/opds/v2/series", "type": "application/opds+json" }
          ]
        }
        """
        let lib1JSON = """
        {
          "metadata": { "title": "Comics" },
          "publications": [
            {
              "metadata": { "identifier": "book-shared", "title": "Shared 1" },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/shared-1.cbz", "type": "application/vnd.comicbook+zip" }]
            },
            {
              "metadata": { "identifier": "book-1", "title": "Solo Comics 1" },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/solo-1.cbz", "type": "application/vnd.comicbook+zip" }]
            }
          ]
        }
        """
        let lib2JSON = """
        {
          "metadata": { "title": "Manga" },
          "publications": [
            {
              "metadata": { "identifier": "book-shared", "title": "Shared 1" },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/shared-1.cbz", "type": "application/vnd.comicbook+zip" }]
            },
            {
              "metadata": { "identifier": "book-2", "title": "Solo Manga 1" },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/solo-2.cbz", "type": "application/vnd.comicbook+zip" }]
            }
          ]
        }
        """
        let seriesHubJSON = """
        {
          "metadata": { "title": "Series" },
          "navigation": [
            { "title": "Shared Saga", "href": "/opds/v2/series/shared-saga", "type": "application/opds+json" }
          ]
        }
        """
        let sharedSeriesJSON = """
        {
          "metadata": { "title": "Shared Saga" },
          "publications": [
            {
              "metadata": { "identifier": "book-shared", "title": "Shared 1" },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/shared-1.cbz", "type": "application/vnd.comicbook+zip" }]
            }
          ]
        }
        """

        return [
            "/opds/v2/catalog": rootJSON,
            "/opds/v2/catalog?libraryId=1": lib1JSON,
            "/opds/v2/catalog?libraryId=2": lib2JSON,
            "/opds/v2/series": seriesHubJSON,
            "/opds/v2/series/shared-saga": sharedSeriesJSON,
        ]
    }()

    @Test func testBookLoreFlatLibrariesMergeRootSeriesContextAcrossBothLibraries() async throws {
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let key = url.query.map { "\(url.path)?\($0)" } ?? url.path
            guard let body = Self.bookLoreCatalog[key] else {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2/catalog")!,
            sourceID: "booklore",
            authHeader: nil
        )

        #expect(index.libraries.count == 2)
        let lib1ID = OPDSLibrary.makeID(sourceID: "booklore", remoteKey: "/opds/v2/catalog?libraryId=1")
        let lib2ID = OPDSLibrary.makeID(sourceID: "booklore", remoteKey: "/opds/v2/catalog?libraryId=2")
        let sharedSeries = try #require(index.series.first { $0.title == "Shared Saga" })
        #expect(index.seriesLibraryIDs[sharedSeries.id] == [lib1ID, lib2ID])
    }

    @Test func testUnnamedGroupsDoNotMergeTotalsAndSuppressCutOffGroup() async throws {
        let rootJSON = """
        {
          "metadata": { "title": "Unnamed Groups" },
          "groups": [
            {
              "metadata": { "title": "", "numberOfItems": 2 },
              "publications": [
                {
                  "metadata": { "identifier": "u-1", "title": "Book 1" },
                  "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/u-1.cbz", "type": "application/vnd.comicbook+zip" }]
                }
              ]
            },
            {
              "metadata": { "title": "   ", "numberOfItems": 2 },
              "publications": [
                {
                  "metadata": { "identifier": "u-2", "title": "Book 2" },
                  "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/u-2.cbz", "type": "application/vnd.comicbook+zip" }]
                }
              ]
            }
          ]
        }
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            guard url.path == "/opds/v2/catalog" else {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                Data(rootJSON.utf8)
            )
        }
        defer { cleanup() }

        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2/catalog")!,
            sourceID: "unnamed",
            authHeader: nil
        )

        #expect(index.gaps.passedOverLists == true)
    }

    @Test func testLibrariesGroupSelfHubFallsBackWhenEmptyAndDoesNotPolluteRootKeys() async throws {
        let rootJSON = """
        {
          "metadata": { "title": "Root" },
          "groups": [
            {
              "metadata": { "title": "Libraries" },
              "links": [{ "rel": "self", "href": "/opds/v2/libraries-hub", "type": "application/opds+json" }],
              "navigation": []
            }
          ]
        }
        """
        let hubJSON = """
        {
          "metadata": { "title": "Libraries" },
          "navigation": [
            { "title": "Solo", "href": "/opds/v2/series/solo", "type": "application/opds+json" }
          ]
        }
        """
        let soloJSON = """
        {
          "metadata": { "title": "Solo" },
          "publications": [
            {
              "metadata": { "identifier": "solo-1", "title": "Solo 1" },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/books/solo-1.cbz", "type": "application/vnd.comicbook+zip" }]
            }
          ]
        }
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let body: String
            switch url.path {
            case "/opds/v2/catalog": body = rootJSON
            case "/opds/v2/libraries-hub": body = hubJSON
            case "/opds/v2/series/solo": body = soloJSON
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2/catalog")!,
            sourceID: "group-fallback",
            authHeader: nil
        )

        #expect(index.libraries.isEmpty)
        #expect(index.volumes.map(\.title) == ["Solo 1"])
    }

    @Test func testRootLibrariesGroupSkipsSelfHubFetchWhenPagedTotalsMatchNumberOfItems() async throws {
        let page1JSON = """
        {
          "metadata": { "title": "Root" },
          "links": [{ "rel": "next", "href": "/opds/v2/catalog?page=2", "type": "application/opds+json" }],
          "groups": [
            {
              "metadata": { "title": "Libraries", "numberOfItems": 2 },
              "links": [{ "rel": "self", "href": "/opds/v2/libraries", "type": "application/opds+json" }],
              "navigation": [
                { "title": "Comics", "href": "/opds/v2/libraries/comics", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """
        let page2JSON = """
        {
          "metadata": { "title": "Root" },
          "groups": [
            {
              "metadata": { "title": "Libraries", "numberOfItems": 2 },
              "links": [{ "rel": "self", "href": "/opds/v2/libraries", "type": "application/opds+json" }],
              "navigation": [
                { "title": "Manga", "href": "/opds/v2/libraries/manga", "type": "application/opds+json" }
              ]
            }
          ]
        }
        """
        let emptyFeed = """
        { "metadata": { "title": "Empty" }, "publications": [] }
        """

        let requested = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let key = url.query.map { "\(url.path)?\($0)" } ?? url.path
            requested.modify { $0.append(key) }
            let body: String
            switch key {
            case "/opds/v2/catalog": body = page1JSON
            case "/opds/v2/catalog?page=2": body = page2JSON
            case "/opds/v2/libraries/comics", "/opds/v2/libraries/manga": body = emptyFeed
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let index = try await OPDSAdapter(session: session).buildLibraryIndex(
            rootURL: URL(string: "https://\(host)/opds/v2/catalog")!,
            sourceID: "paged-libs",
            authHeader: nil
        )

        #expect(index.libraries.map(\.remoteKey) == ["comics", "manga"])
        #expect(!requested.get().contains("/opds/v2/libraries"))
    }

    @Test func testLibraryRemoteKeyIsHostIndependentAndFacetHelpersRecognizeFacets() throws {
        let oldRoot = try #require(URL(string: "https://old.example/opds/v2/catalog"))
        let newRoot = try #require(URL(string: "http://198.51.100.9:7070/opds/v2/catalog"))
        let oldURL = try #require(URL(string: "https://old.example/opds/v2/libraries/0000000COMICS"))
        let newURL = try #require(URL(string: "http://198.51.100.9:7070/opds/v2/libraries/0000000COMICS"))
        let oldKey = OPDSAdapter.libraryRemoteKey(for: oldURL, rootURL: oldRoot)
        let newKey = OPDSAdapter.libraryRemoteKey(for: newURL, rootURL: newRoot)
        #expect(oldKey == "0000000COMICS")
        #expect(oldKey == newKey)

        let shelfURL = try #require(URL(string: "https://old.example/opds/v2/libraries/browse"))
        #expect(OPDSAdapter.libraryRemoteKey(for: shelfURL, rootURL: oldRoot) == "/opds/v2/libraries/browse")

        let customOld = try #require(URL(string: "https://old.example/opds/custom/My%20Shelf/?sort=asc"))
        let customNew = try #require(URL(string: "http://198.51.100.9:7070/opds/custom/My%20Shelf?sort=asc"))
        #expect(OPDSAdapter.libraryRemoteKey(for: customOld, rootURL: oldRoot) == "/opds/custom/My Shelf?sort=asc")
        #expect(OPDSAdapter.libraryRemoteKey(for: customOld, rootURL: oldRoot) == OPDSAdapter.libraryRemoteKey(for: customNew, rootURL: newRoot))

        #expect(CatalogList.facetGroupTitles.contains("publisher"))
        #expect(CatalogList.facetGroupTitles.contains("publishers"))
        #expect(CatalogList.facetGroupTitles.contains("author"))
        #expect(CatalogList.facetGroupTitles.contains("authors"))
        #expect(CatalogList.facetGroupTitles.contains("genre"))
        #expect(CatalogList.facetGroupTitles.contains("genres"))
        #expect(CatalogList.facetGroupTitles.contains("tag"))
        #expect(CatalogList.facetGroupTitles.contains("tags"))
        #expect(CatalogList.facetGroupTitles.contains("language"))
        #expect(CatalogList.facetGroupTitles.contains("languages"))

        #expect(CatalogList.isFacetQueryURL(try #require(URL(string: "https://old.example/opds/v2/libraries/1/browse?publisher=Viz"))))
        #expect(CatalogList.isFacetQueryURL(try #require(URL(string: "https://old.example/opds/v2/browse?author=Azuma"))))
        #expect(CatalogList.isFacetQueryURL(try #require(URL(string: "https://old.example/opds/v2/browse?genre=Comedy"))))
        #expect(CatalogList.isFacetQueryURL(try #require(URL(string: "https://old.example/opds/v2/browse?tag=seinen"))))
        #expect(CatalogList.isFacetQueryURL(try #require(URL(string: "https://old.example/opds/v2/browse?language=ja"))))
        #expect(CatalogList.isFacetQueryURL(try #require(URL(string: "https://old.example/opds/v2/browse?rating=5"))))
        #expect(CatalogList.isFacetQueryURL(try #require(URL(string: "https://old.example/opds/v2/browse?format=cbz"))))
        #expect(!CatalogList.isFacetQueryURL(try #require(URL(string: "https://old.example/opds/v2/libraries/1/browse?page=2"))))
    }

    // MARK: - Asking for one address

    /// An adapter whose server gives these answers in turn, each for a method, and then the last one again and again.
    private func presence(
        of path: String = "/books/7", sentTo final: String? = nil, headers: [String: String] = [:], _ statuses: Int...
    ) async throws -> (presence: OPDSPresence, methods: [String]) {
        let methods = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let count = methods.modify { $0.append(request.httpMethod ?? ""); return $0.count }
            let url = final.map { URL(string: $0, relativeTo: request.url!)!.absoluteURL } ?? request.url!
            let status = statuses[min(count, statuses.count) - 1]
            return (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!, Data("Book".utf8))
        }
        defer { cleanup() }
        let presence = try await OPDSAdapter(session: session).presence(of: URL(string: "https://\(host)\(path)")!, authHeader: nil)
        return (presence, methods.get())
    }

    @Test(arguments: [405, 501])
    func testHeadRefused(status: Int) async throws {
        #expect(try await presence(status, 200) == (.there, ["HEAD", "GET"]))
        #expect(try await presence(status, 404) == (.gone, ["HEAD", "GET"]))
        #expect(try await presence(status) == (.unknown, ["HEAD", "GET"]))
    }

    /// A book can have hundreds of megabytes.
    @Test(.timeLimit(.minutes(1))) func testPresenceEndsTheGetAfterItsHeaders() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EndlessBookURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (stopped, stop) = AsyncStream<Void>.makeStream()
        EndlessBookURLProtocol.stop.modify { $0 = stop }
        let presence = try await OPDSAdapter(session: session)
            .presence(of: URL(string: "https://books.example/books/7")!, authHeader: nil)
        #expect(presence == .there)
        for await _ in stopped { break }
    }

    @Test func testPresenceByTheAnswer() async throws {
        for (status, expected) in [
            (200, OPDSPresence.there), (206, .there), (404, .gone), (410, .gone), (304, .unknown), (400, .unknown),
            (401, .unknown), (403, .unknown), (429, .unknown), (451, .unknown), (500, .unknown), (503, .unknown),
        ] {
            let answer = try await presence(status)
            #expect(answer.presence == expected && answer.methods == ["HEAD"], "\(status)")
        }
        // What a server shows to whoever is not signed in, or for all that it does not know.
        for type in ["text/html; charset=utf-8", "application/opds-authentication+json"] {
            #expect(try await presence(headers: ["Content-Type": type], 200).presence == .unknown, "\(type)")
        }
        let (session, host, cleanup) = makeMockSession { _ in throw URLError(.cannotConnectToHost) }
        defer { cleanup() }
        let adapter = OPDSAdapter(session: session)
        #expect(try await adapter.presence(of: URL(string: "https://\(host)/books/7")!, authHeader: nil) == .unknown)
    }

    @Test func testPresenceAfterARedirectCountsOnlyAtAnAddressOfTheBook() async throws {
        for (path, final, isOfTheBook) in [
            ("/books/7", "/files/7", true), ("/books/7", "/files/7.epub?token=1", true), ("/books/7", "/sign-in?next=/books/7", false),
            ("/books/7", "/", false), ("/file?id=7", "/new/file?id=7", true), ("/file?id=7", "/file?id=8", false),
            ("/file?id=7", "/file", false),
        ] {
            let gone = try await presence(of: path, sentTo: final, 404).presence
            #expect(gone == (isOfTheBook ? .gone : .unknown), "\(path) to \(final)")
            let there = try await presence(of: path, sentTo: final, 200).presence
            #expect(there == (isOfTheBook ? .there : .unknown), "\(path) to \(final)")
        }
    }

    @Test func testPresenceSendsNoSignInElsewhere() async throws {
        let signIns = LockedBox<[String?]>([])
        let handler: OPDSMockURLProtocol.Handler = { request in
            signIns.modify { $0.append(request.value(forHTTPHeaderField: "Authorization")) }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        let (session, host, cleanup) = makeMockSession(handler: handler)
        let elsewhere = Self.newHost()
        OPDSMockURLProtocol.register(host: elsewhere, handler: handler)
        defer {
            cleanup()
            OPDSMockURLProtocol.unregister(host: elsewhere)
        }
        let adapter = OPDSAdapter(session: session)
        for asked in [host, elsewhere] {
            let answer = try await adapter.presence(
                of: URL(string: "https://\(asked)/books/7")!, authHeader: authorization("Basic abc", host: host)
            )
            #expect(answer == .gone)
        }
        #expect(signIns.get() == ["Basic abc", nil])
    }

    @Test(.needsLoopback, arguments: [200, 404])
    func testPresenceKeepsNoSignInOverARedirectElsewhere(status: Int) async throws {
        let signIns = LockedBox<[String?]>([])
        let elsewhere = try LoopbackHTTPServer { _, headers in
            signIns.modify { $0.append(headers["authorization"]) }
            return (status, ["Content-Type": "application/epub+zip"], Data())
        }
        defer { elsewhere.stop() }
        let target = "http://127.0.0.1:\(elsewhere.port)/books/7"
        let server = try LoopbackHTTPServer { path, headers in
            signIns.modify { $0.append(headers["authorization"]) }
            switch path {
            case "/books/7": return (302, ["Location": target], Data())
            case "/books/8": return (302, ["Location": "/moved/8"], Data())
            default: return (status, ["Content-Type": "application/epub+zip"], Data())
            }
        }
        defer { server.stop() }
        let root = URL(string: "http://127.0.0.1:\(server.port)")!
        let adapter = OPDSAdapter(sessions: AuthenticatedSessionPool())
        let signIn = SourceAuthorization(headerValue: "Basic abc", sourceURL: root)
        // It is the answer of another server than the one asked.
        #expect(try await adapter.presence(of: root.appending(path: "books/7"), authHeader: signIn) == .unknown)
        #expect(signIns.get() == ["Basic abc", nil])
        let atHome = try await adapter.presence(of: root.appending(path: "books/8"), authHeader: signIn)
        #expect(atHome == (status == 404 ? .gone : .there))
        #expect(signIns.get() == ["Basic abc", nil, "Basic abc", "Basic abc"])
    }

    @Test func testPresenceCheckHoldsToThePausesOfTheServer() async throws {
        let count = LockedBox(0)
        let waits = LockedBox<[Duration]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let isRefused = count.modify { $0 += 1; return $0 != 2 }
            return (HTTPURLResponse(
                url: request.url!, statusCode: isRefused ? 503 : 404, httpVersion: nil, headerFields: ["Retry-After": "20"]
            )!, Data())
        }
        defer { cleanup() }
        let patience = OPDSCrawlPatience { wait in waits.modify { $0.append(wait) } }
        var check = OPDSPresenceCheck(adapter: OPDSAdapter(session: session, patience: patience), authHeader: nil)
        let url = URL(string: "https://\(host)/books/7")!
        #expect(try await check.presence(of: url) == .gone)
        // It asks for a pause again right after one, so it is left alone.
        for _ in 1...2 { #expect(try await check.presence(of: url) == .unknown) }
        #expect(count.get() == 4 && waits.get() == [.seconds(20), .seconds(20)])
    }

    @Test func testPresenceCheckGivesUpAServerThatDoesNotAnswer() async throws {
        let count = LockedBox(0)
        let (session, host, cleanup) = makeMockSession { request in
            // The third one answers, and the others do not.
            guard count.modify({ $0 += 1; return $0 }) == 3 else { throw URLError(.timedOut) }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }
        var check = OPDSPresenceCheck(adapter: OPDSAdapter(session: session), authHeader: nil)
        var answers: [OPDSPresence] = []
        for _ in 1...8 { answers.append(try await check.presence(of: URL(string: "https://\(host)/books/7")!)) }
        #expect(answers == [.unknown, .unknown, .gone] + Array(repeating: .unknown, count: 5))
        #expect(count.get() == 6)
    }

    @Test func testPresenceCheckAsksAgainWhenTheAppWasAway() async throws {
        let (count, departures) = (LockedBox(0), LockedBox(0))
        let (session, host, cleanup) = makeMockSession { request in
            guard count.modify({ $0 += 1; return $0 }) > 1 else {
                departures.modify { $0 += 1 }
                throw URLError(.networkConnectionLost)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }
        var check = OPDSPresenceCheck(
            adapter: OPDSAdapter(session: session), authHeader: nil, awaitForeground: { departures.get() }
        )
        #expect(try await check.presence(of: URL(string: "https://\(host)/books/7")!) == .gone)
        #expect(count.get() == 2)
    }

    @Test func testCancelledPresenceTellsNothing() async throws {
        let (isAsked, asked) = AsyncStream<Void>.makeStream()
        let isOpen = DispatchSemaphore(value: 0)
        let (session, host, cleanup) = makeMockSession { request in
            asked.yield()
            isOpen.wait()
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }
        let ask = Task {
            try await OPDSAdapter(session: session).presence(of: URL(string: "https://\(host)/books/7")!, authHeader: nil)
        }
        for await _ in isAsked { break }
        ask.cancel()
        await #expect(throws: CancellationError.self) { try await ask.value }
        isOpen.signal()
    }

    // MARK: - Test Helpers

    private func authorization(_ headerValue: String, host: String) -> SourceAuthorization? {
        SourceAuthorization(headerValue: headerValue, sourceURL: URL(string: "https://\(host)"))
    }

    private static func newHost() -> String {
        "opds-test-\(UUID().uuidString.lowercased()).local"
    }

    private func makeMockSession(
        host: String = newHost(),
        handler: @escaping OPDSMockURLProtocol.Handler
    ) -> (URLSession, String, () -> Void) {
        OPDSMockURLProtocol.register(host: host, handler: handler)
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 16
        config.protocolClasses = [OPDSMockURLProtocol.self]
        let session = URLSession(configuration: config)
        return (session, host, {
            session.invalidateAndCancel()
            OPDSMockURLProtocol.unregister(host: host)
        })
    }

    private func makePNGData(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ),
        let image = context.makeImage()
        else {
            throw TestImageError.failed
        }
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw TestImageError.failed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw TestImageError.failed
        }
        return mutableData as Data
    }

    private enum TestImageError: Error {
        case failed
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }

    @discardableResult
    func modify<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

private final class OPDSMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static nonisolated(unsafe) var handlers: [String: Handler] = [:]
    private static let executionQueue = DispatchQueue(
        label: "OPDSMockURLProtocol.execution",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private let stateLock = NSLock()
    private var isStopped = false

    static func register(host: String, handler: @escaping Handler) {
        lock.lock()
        defer { lock.unlock() }
        handlers[host] = handler
    }

    static func unregister(host: String) {
        lock.lock()
        defer { lock.unlock() }
        handlers.removeValue(forKey: host)
    }

    private static func handler(for host: String) -> Handler? {
        lock.lock()
        defer { lock.unlock() }
        return handlers[host]
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host,
              let handler = Self.handler(for: host)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let capturedRequest = request
        Self.executionQueue.async { [weak self] in
            guard let self, !self.stopped else { return }
            do {
                let (response, data) = try handler(capturedRequest)
                guard !self.stopped else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                guard !self.stopped else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        stateLock.lock()
        isStopped = true
        stateLock.unlock()
    }

    private var stopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isStopped
    }
}

/// Sends the headers of a book for a GET, and never the end of its body.
private final class EndlessBookURLProtocol: URLProtocol, @unchecked Sendable {
    /// Yields when the GET is ended.
    static let stop = LockedBox<AsyncStream<Void>.Continuation?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let isGet = request.httpMethod == "GET"
        // Without a type the system would wait for enough of the body to tell it.
        let response = HTTPURLResponse(
            url: request.url!, statusCode: isGet ? 200 : 405, httpVersion: nil,
            headerFields: ["Content-Type": "application/epub+zip"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("Book".utf8))
        if !isGet { client?.urlProtocolDidFinishLoading(self) }
    }

    override func stopLoading() {
        if request.httpMethod == "GET" { Self.stop.get()?.yield() }
    }
}

/// Minimal loopback HTTP/1.1 server for exercising real CFNetwork cookie storage behavior.
private final class LoopbackHTTPServer: @unchecked Sendable {
    typealias Handler = @Sendable (String, [String: String]) -> (status: Int, headers: [String: String], body: Data)

    let port: UInt16
    private let listenFD: Int32
    private let acceptQueue = DispatchQueue(label: "LoopbackHTTPServer.accept")
    private let clientQueue = DispatchQueue(label: "LoopbackHTTPServer.client", attributes: .concurrent)
    private let acceptSource: DispatchSourceRead
    private let handler: Handler
    private let lock = NSLock()
    private var isStopped = false

    init(handler: @escaping Handler) throws {
        self.handler = handler
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 32) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &boundLen)
            }
        }
        guard nameResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        self.acceptSource = source

        source.setEventHandler { [weak self] in
            self?.acceptPendingClients()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
    }

    deinit {
        stop()
    }

    func stop() {
        let shouldCancel = lock.withLock { () -> Bool in
            if isStopped { return false }
            isStopped = true
            return true
        }
        if shouldCancel {
            acceptSource.cancel()
        }
    }

    private func acceptPendingClients() {
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                return
            }
            var yes: Int32 = 1
            _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            let clientFlags = Darwin.fcntl(clientFD, F_GETFL, 0)
            if clientFlags >= 0 {
                _ = Darwin.fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK)
            }
            let requestHandler = handler
            clientQueue.async {
                Self.handleClient(clientFD, handler: requestHandler)
            }
        }
    }

    private static func handleClient(_ clientFD: Int32, handler: Handler) {
        defer { Darwin.close(clientFD) }
        var raw = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let headerTerminator = Data("\r\n\r\n".utf8)
        while raw.range(of: headerTerminator) == nil {
            let n = Darwin.read(clientFD, &buffer, buffer.count)
            if n <= 0 { break }
            raw.append(buffer, count: n)
            if raw.count > 65536 { break }
        }
        guard let requestText = String(data: raw, encoding: .utf8) else { return }
        let lines = requestText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        let (status, responseHeaders, body) = handler(path, headers)
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 401: reason = "Unauthorized"
        case 404: reason = "Not Found"
        default: reason = "Status"
        }
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in responseHeaders {
            head += "\(k): \(v)\r\n"
        }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        payload.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var sent = 0
            while sent < payload.count {
                let written = Darwin.write(clientFD, base.advanced(by: sent), payload.count - sent)
                if written <= 0 { break }
                sent += written
            }
        }
    }
}
