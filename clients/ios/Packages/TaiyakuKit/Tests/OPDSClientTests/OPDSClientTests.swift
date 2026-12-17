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
        let taskHandle = LockedBox<Task<(series: [Series], volumes: [Volume], editions: [Edition]), Error>?>(nil)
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
        #expect(invalidURL.localizedDescription.contains("bad://url"))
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

        // Verify 401 unauthorized propagates immediately from a child feed task.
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
        await #expect(throws: OPDSError.unauthorized) {
            _ = try await unauthAdapter.buildLibraryIndex(
                rootURL: URL(string: "https://\(unauthHost)/opds/v2/series")!,
                sourceID: "komga-unauth",
                authHeader: nil
            )
        }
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

    // MARK: - Test Helpers

    private func authorization(_ headerValue: String, host: String) -> SourceAuthorization? {
        SourceAuthorization(headerValue: headerValue, sourceURL: URL(string: "https://\(host)"))
    }

    private func makeMockSession(
        handler: @escaping OPDSMockURLProtocol.Handler
    ) -> (URLSession, String, () -> Void) {
        let host = "opds-test-\(UUID().uuidString.lowercased()).local"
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

    func modify(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&value)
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
