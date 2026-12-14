import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ArchiveReader
@testable import CoreModels
@testable import TaiyakuAPI

struct TaiyakuAPITests {
    @Test func testBasicAuthHeaderForAPIKeyAndPassword() async throws {
        let apiKeyCreds = TaiyakuCredentials.apiKey("tyk_abc123")
        let apiKeyHeader = apiKeyCreds.authorizationHeaderValue
        #expect(apiKeyHeader.hasPrefix("Basic "))
        #expect(!apiKeyHeader.hasPrefix("Bearer "))

        let apiKeyBase64 = String(apiKeyHeader.dropFirst("Basic ".count))
        let decodedAPIKeyPair = try #require(Data(base64Encoded: apiKeyBase64).flatMap { String(data: $0, encoding: .utf8) })
        let apiKeyParts = decodedAPIKeyPair.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        #expect(apiKeyParts.count == 2)
        // taiyaku-serve auth.rs checks looks_like_api_key(&secret) on the password field.
        #expect(apiKeyParts[1] == "tyk_abc123")

        let basicCreds = TaiyakuCredentials.basic(username: "alice", password: "s3cr:et")
        let basicHeader = basicCreds.authorizationHeaderValue
        #expect(basicHeader.hasPrefix("Basic "))
        let basicBase64 = String(basicHeader.dropFirst("Basic ".count))
        let decodedBasicPair = try #require(Data(base64Encoded: basicBase64).flatMap { String(data: $0, encoding: .utf8) })
        #expect(decodedBasicPair == "alice:s3cr:et")

        // Verify the actual HTTP request sent by TaiyakuClient carries the Basic header.
        let (session, host, cleanup) = makeMockSession { request in
            let auth = request.value(forHTTPHeaderField: "Authorization")
            #expect(auth == apiKeyHeader)
            let response = HTTPURLResponse(
                url: try #require(request.url),
                statusCode: 204,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data())
        }
        defer { cleanup() }

        let client = TaiyakuClient(
            baseURL: URL(string: "https://\(host)")!,
            credentials: apiKeyCreds,
            session: session
        )
        let progress = try await client.fetchProgress(work: "yotsuba-v01")
        #expect(progress.isEmpty)
    }

    @Test func testLibrarySeriesFetchesDetailsWithBoundedConcurrencyAndMapsFiledWorks() async throws {
        let librarySeriesJSON = """
        {
          "series": [
            {
              "id": 7,
              "title": "Yotsuba&!",
              "works": 2,
              "editions": 3,
              "aligned": 1,
              "added": 42,
              "unread": 1,
              "cover": "/api/works/yotsuba-v01/raw/pages/0/thumb?v=abc"
            }
          ],
          "unfiled": [
            {
              "id": 99,
              "slug": "kokoro-epub",
              "title": "Kokoro",
              "volume": null,
              "volume_end": null,
              "aligned": false,
              "pages": 320,
              "opens": "book",
              "unread": true,
              "editions": [
                {
                  "key": "book",
                  "label": "Japanese EPUB",
                  "members": 1,
                  "pages": 320,
                  "missing": 0,
                  "book": true,
                  "cover": null
                }
              ]
            }
          ]
        }
        """

        let seriesDetailJSON = """
        {
          "series": {
            "id": 7,
            "title": "Yotsuba&!",
            "works": 2,
            "editions": 3,
            "aligned": 1,
            "added": 42,
            "unread": 1,
            "cover": "/api/works/yotsuba-v01/raw/pages/0/thumb?v=abc",
            "titles": [{ "title": "Yotsuba&!", "kind": "en", "primary": true }]
          },
          "works": [
            {
              "id": 1,
              "slug": "yotsuba-v01",
              "title": "Yotsuba&! Vol. 1",
              "volume": 1.0,
              "volume_end": null,
              "aligned": true,
              "pages": 192,
              "opens": "raw",
              "unread": false,
              "editions": [
                {
                  "key": "raw",
                  "label": "Japanese Edition",
                  "members": 1,
                  "pages": 192,
                  "missing": 0,
                  "book": false,
                  "cover": "/api/works/yotsuba-v01/raw/pages/0/thumb?v=abc"
                },
                {
                  "key": "en",
                  "label": "English",
                  "members": 1,
                  "pages": 190,
                  "missing": 0,
                  "book": false,
                  "cover": "/api/works/yotsuba-v01/en/pages/0/thumb?v=def"
                }
              ]
            },
            {
              "id": 2,
              "slug": "yotsuba-novel",
              "title": "Yotsuba&! Novel",
              "volume": 2.0,
              "volume_end": null,
              "aligned": false,
              "pages": 250,
              "opens": "epub",
              "unread": true,
              "editions": [
                {
                  "key": "epub",
                  "label": "EPUB",
                  "members": 1,
                  "pages": 250,
                  "missing": 0,
                  "book": true,
                  "cover": null
                }
              ]
            }
          ]
        }
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let body: String
            switch url.path {
            case "/api/library/series":
                body = librarySeriesJSON
            case "/api/library/series/7":
                body = seriesDetailJSON
            default:
                Issue.record("Unexpected path: \(url.path)")
                let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(body.utf8))
        }
        defer { cleanup() }

        let baseURL = URL(string: "https://\(host)")!
        let client = TaiyakuClient(baseURL: baseURL, credentials: .apiKey("tyk_test"), session: session)
        let catalog = try await client.fetchCatalog(sourceID: "src-1")

        // Yotsuba series (matched by card.id, including filed EPUB in volumeCount and unreadCount) + 1 unfiled series.
        #expect(catalog.series.count == 2)
        let yotsubaSeries = try #require(catalog.series.first { $0.id == "src-1:series:7" })
        #expect(yotsubaSeries.title == "Yotsuba&!")
        #expect(yotsubaSeries.sourceID == "src-1")
        #expect(yotsubaSeries.volumeCount == 2)
        #expect(yotsubaSeries.unreadCount == 1)
        #expect(yotsubaSeries.coverURL?.absoluteString == "https://\(host)/api/works/yotsuba-v01/raw/pages/0/thumb?v=abc")

        let yotsubaVol = try #require(catalog.volumes.first { $0.id == "src-1:work:yotsuba-v01" })
        #expect(yotsubaVol.seriesID == yotsubaSeries.id)
        #expect(yotsubaVol.volumeNumber == 1.0)
        #expect(yotsubaVol.mediaKind == .comic)
        #expect(yotsubaVol.editions.map(\.key) == ["raw", "en"])
        #expect(yotsubaVol.editions[0].id == "src-1:work:yotsuba-v01:raw")
        #expect(yotsubaVol.editions[0].label == "Japanese Edition")
        #expect(yotsubaVol.editions[0].pageCount == 192)
        #expect(yotsubaVol.editions[0].isDefault == true)
        #expect(yotsubaVol.editions[1].label == "English")
        #expect(yotsubaVol.editions[1].pageCount == 190)
        #expect(yotsubaVol.editions[1].isDefault == false)

        // Filed EPUB inside a series is accurately typed .epub.
        let filedNovel = try #require(catalog.volumes.first { $0.id == "src-1:work:yotsuba-novel" })
        #expect(filedNovel.seriesID == yotsubaSeries.id)
        #expect(filedNovel.mediaKind == .epub)
        #expect(filedNovel.editions[0].mediaKind == .epub)

        let kokoroVol = try #require(catalog.volumes.first { $0.id == "src-1:work:kokoro-epub" })
        #expect(kokoroVol.mediaKind == .epub)
        #expect(kokoroVol.editions.count == 1)
        #expect(kokoroVol.editions[0].mediaKind == .epub)
        #expect(kokoroVol.editions[0].label == "Japanese EPUB")
        #expect(kokoroVol.editions[0].pageCount == 320)

        let seriesIDs = Set(catalog.series.map(\.id))
        for volume in catalog.volumes {
            #expect(seriesIDs.contains(volume.seriesID))
        }
        #expect(catalog.editions.count == 4)
    }

    @Test func testWorksFallbackOn404AndNamespacedIDsAcrossMultipleServers() async throws {
        let worksJSON = """
        [
          {
            "slug": "shared-slug",
            "title": "The Girl Vol. 1",
            "series": "Girl, The",
            "volume": 1.0,
            "editions": ["raw"],
            "cover": "/api/works/shared-slug/raw/pages/0/thumb"
          },
          {
            "slug": "shared-slug",
            "title": "Duplicate Slug Should Dedupe",
            "series": "Girl, The",
            "volume": 1.0,
            "editions": ["raw"],
            "cover": "/api/works/shared-slug/raw/pages/0/thumb"
          }
        ]
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            if url.path == "/api/library/series" {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            if url.path == "/api/works" {
                return (
                    HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: ["Content-Type": "application/json"]
                    )!,
                    Data(worksJSON.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let baseURL = URL(string: "https://\(host)")!
        let client = TaiyakuClient(baseURL: baseURL, credentials: .apiKey("tyk_test"), session: session)

        let catA = try await client.fetchCatalog(sourceID: "server-a")
        let catB = try await client.fetchCatalog(sourceID: "server-b")

        #expect(catA.volumes.count == 1)
        #expect(catB.volumes.count == 1)
        #expect(catA.volumes[0].id == "server-a:work:shared-slug")
        #expect(catB.volumes[0].id == "server-b:work:shared-slug")
        #expect(catA.volumes[0].editions[0].id == "server-a:work:shared-slug:raw")
        #expect(catB.volumes[0].editions[0].id == "server-b:work:shared-slug:raw")
        #expect(catA.volumes[0].editions[0].remoteURL?.path == "/api/works/shared-slug/raw/download")
        #expect(TaiyakuClient.workSlug(fromVolumeID: catA.volumes[0].id, sourceID: "server-a") == "shared-slug")
        #expect(TaiyakuClient.workSlug(fromVolumeID: "server-b:work:other-slug") == "other-slug")
    }

    @Test func testLibrarySeriesBoundedConcurrencyOverManySeries() async throws {
        let seriesCards = (1...12).map { idx in
            """
            {
              "id": \(idx),
              "title": "Series \(idx)",
              "works": 1,
              "editions": 1,
              "aligned": 0,
              "added": \(idx),
              "unread": 1,
              "cover": null
            }
            """
        }.joined(separator: ",")
        let gridJSON = """
        { "series": [\(seriesCards)], "unfiled": [] }
        """

        let activeCount = LockedBox<Int>(0)
        let peakActiveCount = LockedBox<Int>(0)

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            if url.path == "/api/library/series" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(gridJSON.utf8)
                )
            }
            if url.path.hasPrefix("/api/library/series/"),
               let id = Int(url.lastPathComponent)
            {
                let current = activeCount.get() + 1
                activeCount.set(current)
                peakActiveCount.set(max(peakActiveCount.get(), current))
                Thread.sleep(forTimeInterval: 0.015)
                activeCount.set(activeCount.get() - 1)

                let detail = """
                {
                  "series": {
                    "id": \(id),
                    "title": "Series \(id)",
                    "works": 1,
                    "editions": 1,
                    "aligned": 0,
                    "added": \(id),
                    "unread": 1,
                    "cover": null
                  },
                  "works": [
                    {
                      "id": \(id * 10),
                      "slug": "work-\(id)",
                      "title": "Work \(id)",
                      "volume": 1.0,
                      "volume_end": null,
                      "aligned": false,
                      "pages": 50,
                      "opens": "raw",
                      "unread": true,
                      "editions": [
                        { "key": "raw", "label": "Raw", "members": 1, "pages": 50, "missing": 0, "book": false, "cover": null }
                      ]
                    }
                  ]
                }
                """
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(detail.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        let catalog = try await client.fetchCatalog(sourceID: "src-many")

        #expect(catalog.series.count == 12)
        #expect(catalog.volumes.count == 12)
        #expect(peakActiveCount.get() <= 6)
    }

    @Test func testEditionMapperUsesAlignmentWhenPresentAndFallsBackWhenAbsent() throws {
        let alignedJSON = """
        {
          "taiyaku": 1,
          "work": {
            "title": "Test Manga",
            "reading": "rtl"
          },
          "editions": {
            "raw": {
              "label": "Japanese Edition",
              "members": [{ "path": "raw.cbz", "sha256": "aaa", "pages": 100 }],
              "spreads": []
            },
            "en": {
              "label": "English",
              "members": [{ "path": "en.cbz", "sha256": "bbb", "pages": 110 }],
              "spreads": []
            },
            "fr": {
              "label": "French",
              "members": [{ "path": "fr.cbz", "sha256": "ccc", "pages": 105 }],
              "spreads": []
            }
          },
          "hub": "raw",
          "alignments": [
            {
              "from": "raw",
              "to": "en",
              "by": "solver",
              "runs": [
                { "a": "0-9", "b": "0-9" },
                { "a": "10-20", "b": "13-23" }
              ]
            },
            {
              "from": "raw",
              "to": "fr",
              "by": "solver",
              "runs": [
                { "a": "10-20", "b": "11-21" }
              ]
            }
          ]
        }
        """

        let alignedDetail = try JSONDecoder().decode(TaiyakuWorkDetail.self, from: Data(alignedJSON.utf8))
        // Direct edge: (raw, 12) -> (en, 15) since run 10-20 -> 13-23 has offset +3.
        #expect(EditionMapper.targetPage(fromEdition: "raw", pageIndex: 12, toEdition: "en", detail: alignedDetail) == 15)
        // Inverted edge: (en, 15) -> (raw, 12).
        #expect(EditionMapper.targetPage(fromEdition: "en", pageIndex: 15, toEdition: "raw", detail: alignedDetail) == 12)
        // Hub composition: (en, 15) -> (raw, 12) -> (fr, 13).
        #expect(EditionMapper.targetPage(fromEdition: "en", pageIndex: 15, toEdition: "fr", detail: alignedDetail) == 13)

        // Absent alignment: raw (100 pages) -> en (200 pages) maps proportionally.
        let unalignedJSON = """
        {
          "taiyaku": 1,
          "work": {
            "title": "Unaligned Manga",
            "reading": "rtl"
          },
          "editions": {
            "raw": {
              "label": "Japanese Edition",
              "members": [{ "path": "raw.cbz", "sha256": "aaa", "pages": 100 }],
              "spreads": []
            },
            "en": {
              "label": "English",
              "members": [{ "path": "en.cbz", "sha256": "bbb", "pages": 200 }],
              "spreads": []
            }
          },
          "hub": "raw",
          "alignments": []
        }
        """

        let unalignedDetail = try JSONDecoder().decode(TaiyakuWorkDetail.self, from: Data(unalignedJSON.utf8))
        #expect(EditionMapper.targetPage(fromEdition: "raw", pageIndex: 50, toEdition: "en", detail: unalignedDetail) == 100)
        // Clamping within 0..<pageCount.
        #expect(EditionMapper.targetPage(fromEdition: "raw", pageIndex: 150, toEdition: "en", detail: unalignedDetail) == 199)
        #expect(EditionMapper.targetPage(fromEdition: "raw", pageIndex: -5, toEdition: "en", detail: unalignedDetail) == 0)
    }

    @Test func testProgress204ReturnsEmptyAndPutSendsExpectedJSON() async throws {
        let capturedPutBody = LockedBox<Data?>(nil)
        let capturedPutMethod = LockedBox<String?>(nil)
        let capturedPutContentType = LockedBox<String?>(nil)

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            if request.httpMethod == "GET" && url.path == "/api/works/empty-work/progress" {
                let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
            if request.httpMethod == "GET" && url.path == "/api/works/active-work/progress" {
                let payload = """
                {
                  "positions": [
                    {
                      "edition": "raw",
                      "slot": 42,
                      "updated": "2026-08-27 16:08:33"
                    },
                    {
                      "edition": "en",
                      "slot": 191,
                      "updated": "2026-08-27 15:00:00",
                      "end": { "kind": "comic", "at": { "sha256": "abc", "nth": 0, "page": 191 } }
                    }
                  ]
                }
                """
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(payload.utf8))
            }
            if request.httpMethod == "PUT" && url.path == "/api/works/active-work/progress" {
                capturedPutMethod.set(request.httpMethod)
                capturedPutContentType.set(request.value(forHTTPHeaderField: "Content-Type"))
                capturedPutBody.set(readBody(from: request))
                let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }
        defer { cleanup() }

        let client = TaiyakuClient(
            baseURL: URL(string: "https://\(host)")!,
            credentials: .apiKey("tyk_progress"),
            session: session
        )

        let emptyProgress = try await client.fetchProgress(work: "empty-work")
        #expect(emptyProgress.isEmpty)

        let activeProgress = try await client.fetchProgress(work: "active-work")
        #expect(activeProgress.count == 2)
        #expect(activeProgress[0].volumeID == "active-work")
        #expect(activeProgress[0].editionKey == "raw")
        #expect(activeProgress[0].pageIndex == 42)
        #expect(activeProgress[0].isCompleted == false)
        #expect(activeProgress[1].editionKey == "en")
        #expect(activeProgress[1].pageIndex == 191)
        #expect(activeProgress[1].isCompleted == true)

        try await client.putProgress(work: "active-work", edition: "raw", slot: 55)
        #expect(capturedPutMethod.get() == "PUT")
        #expect(capturedPutContentType.get()?.contains("application/json") == true)
        let bodyData = try #require(capturedPutBody.get())
        let jsonObject = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(jsonObject["edition"] as? String == "raw")
        #expect(jsonObject["slot"] as? Int == 55)
    }

    @Test func testPercentEncodedURLsAndRemotePageProvider() async throws {
        let pngData = try makePNGData(width: 16, height: 24)
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            #expect(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "image/png"]
            )!
            return (response, pngData)
        }
        defer { cleanup() }

        let client = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/")!,
            credentials: .apiKey("tyk_pages"),
            session: session
        )

        let pageURL = client.pageURL(work: "よつばと v01", edition: "raw/jp", index: 7, longEdge: 1600)
        #expect(pageURL.absoluteString == "https://\(host)/api/works/%E3%82%88%E3%81%A4%E3%81%B0%E3%81%A8%20v01/raw%2Fjp/pages/7?w=1600")

        let fullPageURL = client.pageURL(work: "yotsuba-v01", edition: "raw", index: 0, longEdge: nil)
        #expect(fullPageURL.absoluteString == "https://\(host)/api/works/yotsuba-v01/raw/pages/0")

        let downloadURL = client.downloadURL(work: "よつばと v01", edition: "raw/jp")
        #expect(downloadURL.absoluteString == "https://\(host)/api/works/%E3%82%88%E3%81%A4%E3%81%B0%E3%81%A8%20v01/raw%2Fjp/download")

        let provider = TaiyakuRemotePageProvider(
            client: client,
            work: "yotsuba-v01",
            edition: "raw",
            pageCount: 10,
            longEdge: 1600
        )
        #expect(provider.pageCount == 10)
        let fetched = try await provider.pageData(at: 3)
        #expect(fetched == pngData)
        let dims = try await provider.pageDimensions(at: 3)
        #expect(dims?.width == 16)
        #expect(dims?.height == 24)

        await #expect(throws: Error.self) {
            _ = try await provider.pageData(at: 10)
        }
    }

    @Test func testFetchWorkDetailWithSpreadsAndUnauthorizedError() async throws {
        let sidecarJSON = """
        {
          "taiyaku": 1,
          "work": {
            "title": "Spread Manga",
            "reading": "rtl"
          },
          "editions": {
            "raw": {
              "label": "Japanese Edition",
              "members": [{ "path": "raw.cbz", "sha256": "aaa", "pages": 10 }],
              "spreads": [4],
              "credits": [9]
            },
            "en": {
              "label": "English",
              "members": [{ "path": "en.cbz", "sha256": "bbb", "pages": 15 }],
              "spreads": []
            }
          },
          "hub": "raw",
          "alignments": [
            {
              "from": "raw",
              "to": "en",
              "by": "solver",
              "solver": { "hash": "dhash", "floor": 0.85 },
              "quality": { "verdict": "good", "slots": 11, "paired": 10, "avg_run": 10.0 },
              "runs": [
                { "a": "0-3", "b": "0-3" },
                { "a": "4R-5", "b": "8-10" }
              ]
            }
          ]
        }
        """

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            if url.path == "/taiyaku/api/works/spread-vol" {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(sidecarJSON.utf8))
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 401,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"error":"unauthorized"}"#.utf8))
        }
        defer { cleanup() }

        let client = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/taiyaku/")!,
            credentials: .apiKey("tyk_spread"),
            session: session
        )

        let detail = try await client.fetchWorkDetail(slug: "spread-vol")
        #expect(detail.editions["raw"]?.totalPages == 10)
        #expect(detail.editions["raw"]?.spreads == [4])
        #expect(detail.editions["raw"]?.credits == [9])
        // Page 4 (spread 4R, 4L) maps to page 8 in `en`; page 9 in `en` maps back to spread page 4.
        #expect(EditionMapper.targetPage(fromEdition: "raw", pageIndex: 4, toEdition: "en", detail: detail) == 8)
        #expect(EditionMapper.targetPage(fromEdition: "en", pageIndex: 9, toEdition: "raw", detail: detail) == 4)
        #expect(EditionMapper.targetPage(fromEdition: "raw", pageIndex: 5, toEdition: "en", detail: detail) == 10)

        await #expect(throws: TaiyakuAPIError.unauthorized) {
            _ = try await client.fetchWorkDetail(slug: "forbidden-vol")
        }
    }

    @Test func testSpreadSlotConversionAndCompletedEndObservationPayload() async throws {
        // Edition with 10 pages across 2 members where page 4 and page 9 are spreads (12 slots total).
        let detail = TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Spreads", reading: .rtl),
            editions: [
                "raw": TaiyakuSidecarEdition(
                    label: "Raw",
                    members: [
                        TaiyakuMember(path: "part1.cbz", sha256: "sha-a", pages: 6),
                        TaiyakuMember(path: "part2.cbz", sha256: "sha-a", pages: 4),
                    ],
                    spreads: [4, 9]
                ),
            ],
            hub: "raw"
        )

        let capturedBodies = LockedBox<[Data]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            if request.httpMethod == "GET" && url.path == "/api/works/spread-work/progress" {
                let payload = """
                {
                  "positions": [
                    {
                      "edition": "raw",
                      "slot": 6,
                      "updated": "2026-12-13 04:00:00"
                    }
                  ]
                }
                """
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(payload.utf8)
                )
            }
            if request.httpMethod == "PUT" && url.path == "/api/works/spread-work/progress" {
                if let body = self.readBody(from: request) {
                    capturedBodies.set(capturedBodies.get() + [body])
                }
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)

        // GET slot 6 (after spread page 4 = slots 4,5) maps back to pageIndex 5.
        let fetched = try await client.fetchProgress(
            work: "spread-work",
            detail: detail,
            volumeID: "src-1:work:spread-work"
        )
        #expect(fetched.count == 1)
        #expect(fetched[0].volumeID == "src-1:work:spread-work")
        #expect(fetched[0].pageIndex == 5)
        #expect(fetched[0].totalPages == 10)
        #expect(fetched[0].isCompleted == false)

        // PUT in-progress page 5 converts to slot 6 and includes `at` (member 0 page 5).
        try await client.putProgress(
            work: "spread-work",
            edition: "raw",
            pageIndex: 5,
            isCompleted: false,
            detail: detail
        )

        // PUT completed converts to final terminal slot 11 (page 9 left half in RTL, member index 1 -> nth=1, local page 3) + end observation.
        try await client.putProgress(
            work: "spread-work",
            edition: "raw",
            pageIndex: 9,
            isCompleted: true,
            detail: detail
        )

        let bodies = capturedBodies.get()
        #expect(bodies.count == 2)

        let first = try JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: bodies[0])
        #expect(first.edition == "raw")
        #expect(first.slot == 6)
        #expect(first.at == TaiyakuMemberPageDTO(sha256: "sha-a", nth: 0, page: 5, half: nil))
        #expect(first.end == nil)

        let second = try JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: bodies[1])
        #expect(second.edition == "raw")
        #expect(second.slot == 11)
        #expect(second.at == TaiyakuMemberPageDTO(sha256: "sha-a", nth: 1, page: 3, half: "left"))
        #expect(second.end == TaiyakuEndObservationDTO(kind: "comic", at: second.at))
    }

    @Test func testTaiyakuAPIErrorLocalizedDescriptionsAreHumanReadable() {
        let http406: Error = TaiyakuAPIError.httpStatus(406, "  Not Acceptable  \n")
        #expect(http406.localizedDescription.contains("HTTP 406"))
        #expect(http406.localizedDescription.contains("Not Acceptable"))
        #expect(!http406.localizedDescription.contains("TaiyakuAPIError"))

        let httpEmpty: Error = TaiyakuAPIError.httpStatus(503, "   ")
        #expect(httpEmpty.localizedDescription.contains("HTTP 503"))
        #expect(!httpEmpty.localizedDescription.contains("TaiyakuAPIError"))

        let unauthorized: Error = TaiyakuAPIError.unauthorized
        #expect(unauthorized.localizedDescription.localizedCaseInsensitiveContains("authentication")
            || unauthorized.localizedDescription.localizedCaseInsensitiveContains("credentials"))
        #expect(!unauthorized.localizedDescription.contains("TaiyakuAPIError"))

        let invalidURL: Error = TaiyakuAPIError.invalidURL("bad://host")
        #expect(invalidURL.localizedDescription.contains("bad://host"))
        #expect(!invalidURL.localizedDescription.contains("TaiyakuAPIError"))

        let invalidResponse: Error = TaiyakuAPIError.invalidResponse
        #expect(!invalidResponse.localizedDescription.isEmpty)
        #expect(!invalidResponse.localizedDescription.contains("TaiyakuAPIError"))

        let outOfBounds: Error = TaiyakuAPIError.pageOutOfBounds(index: 5, pageCount: 3)
        #expect(outOfBounds.localizedDescription.contains("5"))
        #expect(outOfBounds.localizedDescription.contains("3"))
        #expect(!outOfBounds.localizedDescription.contains("TaiyakuAPIError"))
    }

    @Test func testFetchCatalogSharesUpdatedAtTimestampAcrossAllSeries() async throws {
        // 1. Library grid path (/api/library/series + /api/library/series/{id}) with both filed series and unfiled works.
        let seriesTitles = ["Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot"]
        let unfiledTitles = ["Zebra", "Yankee", "Xray", "Amber"]

        let seriesCardsJSON = seriesTitles.enumerated().map { idx, title in
            let id = idx + 1
            return """
            {
              "id": \(id),
              "title": "\(title)",
              "works": 1,
              "editions": 1,
              "aligned": 0,
              "added": \(id),
              "unread": 1,
              "cover": "/api/works/s\(id)/raw/pages/0/thumb"
            }
            """
        }.joined(separator: ",")

        let unfiledCardsJSON = unfiledTitles.enumerated().map { idx, title in
            let id = 100 + idx
            return """
            {
              "id": \(id),
              "slug": "unfiled-\(idx)",
              "title": "\(title)",
              "volume": null,
              "volume_end": null,
              "aligned": false,
              "pages": 100,
              "opens": "raw",
              "unread": true,
              "editions": [
                {
                  "key": "raw",
                  "label": "Raw",
                  "members": 1,
                  "pages": 100,
                  "missing": 0,
                  "book": false,
                  "cover": "/api/works/unfiled-\(idx)/raw/pages/0/thumb"
                }
              ]
            }
            """
        }.joined(separator: ",")

        let gridJSON = """
        {
          "series": [\(seriesCardsJSON)],
          "unfiled": [\(unfiledCardsJSON)]
        }
        """

        let (gridSession, gridHost, gridCleanup) = makeMockSession { request in
            let url = try #require(request.url)
            if url.path == "/api/library/series" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(gridJSON.utf8)
                )
            }
            if url.path.hasPrefix("/api/library/series/"),
               let id = Int(url.lastPathComponent),
               id >= 1 && id <= seriesTitles.count
            {
                let title = seriesTitles[id - 1]
                let detailJSON = """
                {
                  "series": {
                    "id": \(id),
                    "title": "\(title)",
                    "works": 1,
                    "editions": 1,
                    "aligned": 0,
                    "added": \(id),
                    "unread": 1,
                    "cover": "/api/works/s\(id)/raw/pages/0/thumb"
                  },
                  "works": [
                    {
                      "id": \(id * 10),
                      "slug": "s\(id)-v1",
                      "title": "\(title) Vol. 1",
                      "volume": 1.0,
                      "volume_end": null,
                      "aligned": false,
                      "pages": 120,
                      "opens": "raw",
                      "unread": true,
                      "editions": [
                        { "key": "raw", "label": "Raw", "members": 1, "pages": 120, "missing": 0, "book": false, "cover": "/api/works/s\(id)/raw/pages/0/thumb" }
                      ]
                    }
                  ]
                }
                """
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(detailJSON.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { gridCleanup() }

        let gridClient = TaiyakuClient(baseURL: URL(string: "https://\(gridHost)")!, session: gridSession)
        let gridCatalog = try await gridClient.fetchCatalog(sourceID: "src-grid")

        #expect(gridCatalog.series.count == seriesTitles.count + unfiledTitles.count)
        let uniqueGridTimestamps = Set(gridCatalog.series.map(\.updatedAt))
        #expect(uniqueGridTimestamps.count == 1)

        // Simulating CatalogStore.fetchSeries ordering: updatedAt DESC, title ASC, id ASC.
        let sortedGridTitles = gridCatalog.series.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            if lhs.title != rhs.title {
                return lhs.title < rhs.title
            }
            return lhs.id < rhs.id
        }.map(\.title)
        #expect(sortedGridTitles == (seriesTitles + unfiledTitles).sorted())

        // 2. Fallback /api/works path (buildCatalogFromWorkSummaries + resolveOrSynthesizeSeriesID).
        let worksJSON = """
        [
          { "slug": "a-1", "title": "Alpha Vol. 1", "series": "Alpha", "volume": 1.0, "editions": ["raw"], "cover": "/a.jpg" },
          { "slug": "b-1", "title": "Bravo Vol. 1", "series": "Bravo", "volume": 1.0, "editions": ["raw"], "cover": "/b.jpg" },
          { "slug": "c-1", "title": "Charlie Vol. 1", "series": "Charlie", "volume": 1.0, "editions": ["raw"], "cover": "/c.jpg" },
          { "slug": "u-1", "title": "Zebra Standalone", "series": null, "volume": null, "editions": ["raw"], "cover": "/z.jpg" },
          { "slug": "u-2", "title": "Amber Standalone", "series": null, "volume": null, "editions": ["raw"], "cover": "/am.jpg" }
        ]
        """

        let (worksSession, worksHost, worksCleanup) = makeMockSession { request in
            let url = try #require(request.url)
            if url.path == "/api/library/series" {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            if url.path == "/api/works" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(worksJSON.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { worksCleanup() }

        let worksClient = TaiyakuClient(baseURL: URL(string: "https://\(worksHost)")!, session: worksSession)
        let worksCatalog = try await worksClient.fetchCatalog(sourceID: "src-works")

        #expect(worksCatalog.series.count == 5)
        let uniqueWorksTimestamps = Set(worksCatalog.series.map(\.updatedAt))
        #expect(uniqueWorksTimestamps.count == 1)
    }

    @Test func testConnectPayloadParseValidURIsAndBareAPIKey() throws {
        let standard = try TaiyakuConnectPayload.parse(
            "taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_secret123"
        )
        #expect(standard.serverURL == URL(string: "https://taiyaku.example.com"))
        #expect(standard.apiKey == "tyk_secret123")

        let lanPort = try TaiyakuConnectPayload.parse(
            "taiyaku://connect?url=http%3A%2F%2F100.64.0.1%3A8484&key=tyk_lan_42"
        )
        #expect(lanPort.serverURL == URL(string: "http://100.64.0.1:8484"))
        #expect(lanPort.apiKey == "tyk_lan_42")

        let subpath = try TaiyakuConnectPayload.parse(
            "taiyaku://connect?url=https%3A%2F%2Fhost%2Ftaiyaku&key=tyk_subpath"
        )
        #expect(subpath.serverURL == URL(string: "https://host/taiyaku"))
        #expect(subpath.apiKey == "tyk_subpath")

        let trailingSlash = try TaiyakuConnectPayload.parse(
            "  \ntaiyaku://connect?url=https%3A%2F%2Fhost%2Ftaiyaku%2F&key=tyk_trailing\n  "
        )
        #expect(trailingSlash.serverURL == URL(string: "https://host/taiyaku"))
        #expect(trailingSlash.apiKey == "tyk_trailing")

        let rootTrailingSlash = try TaiyakuConnectPayload.parse(
            "taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com%2F&key=tyk_root"
        )
        #expect(rootTrailingSlash.serverURL == URL(string: "https://taiyaku.example.com"))
        #expect(rootTrailingSlash.apiKey == "tyk_root")

        let bareKey = try TaiyakuConnectPayload.parse(" \n\t tyk_secret123 \n ")
        #expect(bareKey.serverURL == nil)
        #expect(bareKey.apiKey == "tyk_secret123")
    }

    @Test func testConnectPayloadParseRejectsInvalidPayloads() {
        #expect(throws: TaiyakuConnectPayloadError.invalidServerURL) {
            _ = try TaiyakuConnectPayload.parse(
                "taiyaku://connect?url=javascript%3Aalert(1)&key=tyk_secret123"
            )
        }
        #expect(throws: TaiyakuConnectPayloadError.invalidServerURL) {
            _ = try TaiyakuConnectPayload.parse(
                "taiyaku://connect?url=ftp%3A%2F%2Fhost&key=tyk_secret123"
            )
        }
        #expect(throws: TaiyakuConnectPayloadError.invalidServerURL) {
            _ = try TaiyakuConnectPayload.parse(
                "taiyaku://connect?url=host-without-scheme&key=tyk_secret123"
            )
        }
        #expect(throws: TaiyakuConnectPayloadError.invalidServerURL) {
            _ = try TaiyakuConnectPayload.parse(
                "taiyaku://connect?url=https%3A%2F%2F&key=tyk_secret123"
            )
        }
        #expect(throws: TaiyakuConnectPayloadError.invalidServerURL) {
            _ = try TaiyakuConnectPayload.parse(
                "taiyaku://connect?key=tyk_secret123"
            )
        }
        #expect(throws: TaiyakuConnectPayloadError.invalidAPIKey) {
            _ = try TaiyakuConnectPayload.parse(
                "taiyaku://connect?url=https%3A%2F%2Fhost"
            )
        }
        #expect(throws: TaiyakuConnectPayloadError.invalidAPIKey) {
            _ = try TaiyakuConnectPayload.parse(
                "taiyaku://connect?url=https%3A%2F%2Fhost&key=not_a_key"
            )
        }
        #expect(throws: TaiyakuConnectPayloadError.invalidAPIKey) {
            _ = try TaiyakuConnectPayload.parse(
                "taiyaku://connect?url=https%3A%2F%2Fhost&key=tyk_"
            )
        }
        #expect(throws: TaiyakuConnectPayloadError.invalidAPIKey) {
            _ = try TaiyakuConnectPayload.parse("tyk_")
        }
        #expect(throws: TaiyakuConnectPayloadError.unsupportedPayload) {
            _ = try TaiyakuConnectPayload.parse("https://taiyaku.example.com")
        }
        #expect(throws: TaiyakuConnectPayloadError.unsupportedPayload) {
            _ = try TaiyakuConnectPayload.parse("random qr text")
        }
        #expect(throws: TaiyakuConnectPayloadError.unsupportedPayload) {
            _ = try TaiyakuConnectPayload.parse("   \n  ")
        }
    }

    @Test func testMintAPIKeySendsBasicAuthAndReturnsSecret() async throws {
        let capturedMethod = LockedBox<String?>(nil)
        let capturedPath = LockedBox<String?>(nil)
        let capturedAuth = LockedBox<String?>(nil)
        let capturedContentType = LockedBox<String?>(nil)
        let capturedBody = LockedBox<Data?>(nil)

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            capturedMethod.set(request.httpMethod)
            capturedPath.set(url.path)
            capturedAuth.set(request.value(forHTTPHeaderField: "Authorization"))
            capturedContentType.set(request.value(forHTTPHeaderField: "Content-Type"))
            capturedBody.set(self.readBody(from: request))

            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"secret":"tyk_minted_abc123"}"#.utf8))
        }
        defer { cleanup() }

        let credentials = TaiyakuCredentials.basic(username: "alice", password: "pw")
        let client = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/taiyaku/")!,
            credentials: credentials,
            session: session
        )

        let secret = try await client.mintAPIKey(name: "  Taiyaku iPad  ")
        #expect(secret == "tyk_minted_abc123")
        #expect(capturedMethod.get() == "POST")
        #expect(capturedPath.get() == "/taiyaku/api/keys")
        #expect(capturedAuth.get() == credentials.authorizationHeaderValue)
        #expect(capturedContentType.get()?.contains("application/json") == true)
        let bodyData = try #require(capturedBody.get())
        let jsonObject = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(jsonObject["name"] as? String == "Taiyaku iPad")
    }

    @Test func testMintAPIKeyRejectsEmptyNameAndPropagatesAuthAndStatusErrors() async throws {
        let requestCount = LockedBox<Int>(0)
        let nextStatus = LockedBox<Int>(401)
        let nextBody = LockedBox<String>("unauthorized")

        let (session, host, cleanup) = makeMockSession { request in
            requestCount.set(requestCount.get() + 1)
            let url = try #require(request.url)
            let response = HTTPURLResponse(
                url: url,
                statusCode: nextStatus.get(),
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data(nextBody.get().utf8))
        }
        defer { cleanup() }

        let client = TaiyakuClient(
            baseURL: URL(string: "https://\(host)")!,
            credentials: .basic(username: "alice", password: "wrong"),
            session: session
        )

        await #expect(throws: TaiyakuAPIError.httpStatus(400, "Key name cannot be empty")) {
            _ = try await client.mintAPIKey(name: "   \n\t  ")
        }
        #expect(requestCount.get() == 0)

        nextStatus.set(401)
        nextBody.set("unauthorized")
        await #expect(throws: TaiyakuAPIError.unauthorized) {
            _ = try await client.mintAPIKey(name: "Taiyaku iPad")
        }

        nextStatus.set(403)
        nextBody.set("keys cannot mint keys")
        await #expect(throws: TaiyakuAPIError.httpStatus(403, "keys cannot mint keys")) {
            _ = try await client.mintAPIKey(name: "Taiyaku iPad")
        }

        nextStatus.set(500)
        nextBody.set("server error")
        await #expect(throws: TaiyakuAPIError.httpStatus(500, "server error")) {
            _ = try await client.mintAPIKey(name: "Taiyaku iPad")
        }
    }

    @Test func testMintAPIKeyRejectsMalformedSecretResponse() async throws {
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"secret":"bad_prefix"}"#.utf8))
        }
        defer { cleanup() }

        let client = TaiyakuClient(
            baseURL: URL(string: "https://\(host)")!,
            credentials: .basic(username: "alice", password: "pw"),
            session: session
        )

        await #expect(throws: TaiyakuAPIError.invalidResponse) {
            _ = try await client.mintAPIKey(name: "Taiyaku iPad")
        }
    }

    @Test func testBookProgressSyncRoundTripAndBoundaryClamping() async throws {
        // Sidecar where `epub` is inferred as a book from `.epub` member path and `alt` has explicit `book: true`.
        let detail = TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Kokoro", reading: .ltr),
            editions: [
                "epub": TaiyakuSidecarEdition(
                    label: "Japanese EPUB",
                    members: [TaiyakuMember(path: "kokoro.epub", sha256: "deadbeef", pages: 200)]
                ),
                "short": TaiyakuSidecarEdition(
                    label: "Short Story",
                    members: [TaiyakuMember(path: "short.bin", sha256: "cafe", pages: 1)],
                    book: true
                ),
            ],
            hub: "epub"
        )
        #expect(detail.editions["epub"]?.isBook == true)
        #expect(detail.editions["short"]?.isBook == true)

        let capturedBodies = LockedBox<[Data]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            if request.httpMethod == "GET" && url.path == "/api/works/kokoro/progress" {
                let payload = """
                {
                  "positions": [
                    {
                      "edition": "epub",
                      "slot": 73,
                      "updated": "2026-12-13 08:00:00"
                    },
                    {
                      "edition": "short",
                      "slot": 0,
                      "updated": "2026-12-13 07:00:00",
                      "end": { "kind": "epub", "revision": "epub-v1:cafe:1" }
                    }
                  ]
                }
                """
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(payload.utf8)
                )
            }
            if request.httpMethod == "PUT" && url.path == "/api/works/kokoro/progress" {
                if let body = self.readBody(from: request) {
                    capturedBodies.set(capturedBodies.get() + [body])
                }
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        let fetched = try await client.fetchProgress(
            work: "kokoro",
            detail: detail,
            volumeID: "src-1:work:kokoro"
        )
        #expect(fetched.count == 2)

        let midProgress = fetched[0]
        #expect(midProgress.editionKey == "epub")
        #expect(midProgress.pageIndex == 73)
        #expect(midProgress.totalPages == 200)
        #expect(midProgress.isCompleted == false)
        let midLocator = try #require(midProgress.bookLocator)
        #expect(midLocator.chapterIndex == 0)
        #expect(midLocator.chapterProgress == 0.0)
        #expect(abs(midLocator.bookProgress - (73.0 / 199.0)) < 1e-9)

        let shortCompleted = fetched[1]
        #expect(shortCompleted.editionKey == "short")
        #expect(shortCompleted.pageIndex == 0)
        #expect(shortCompleted.totalPages == 1)
        #expect(shortCompleted.isCompleted == true)
        #expect(shortCompleted.bookLocator == BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.0))

        // Boundary clamping on readingProgress(from:detail:volumeID:).
        let overshootDTO = TaiyakuPositionDTO(edition: "epub", slot: 500, updated: "2026-12-13 09:00:00")
        let overshootProgress = TaiyakuClient.readingProgress(from: overshootDTO, detail: detail, volumeID: "src-1:work:kokoro")
        #expect(overshootProgress.pageIndex == 199)
        #expect(overshootProgress.bookLocator?.bookProgress == 1.0)

        let negativeDTO = TaiyakuPositionDTO(edition: "epub", slot: -4, updated: "2026-12-13 09:00:00")
        let negativeProgress = TaiyakuClient.readingProgress(from: negativeDTO, detail: detail, volumeID: "src-1:work:kokoro")
        #expect(negativeProgress.pageIndex == 0)
        #expect(negativeProgress.bookLocator?.bookProgress == 0.0)

        let singleBlockPastZeroDTO = TaiyakuPositionDTO(edition: "short", slot: 2, updated: "2026-12-13 09:00:00")
        let singleBlockPastZero = TaiyakuClient.readingProgress(from: singleBlockPastZeroDTO, detail: detail, volumeID: "src-1:work:kokoro")
        #expect(singleBlockPastZero.bookLocator?.bookProgress == 1.0)

        // 1. Round-trip fetched in-progress entry via `putProgress(work:progress:detail:)`.
        try await client.putProgress(work: "kokoro", progress: midProgress, detail: detail)

        // 2. Write progress using `bookProgress` scaling (e.g. local 1000-unit pageIndex mapped onto 200 blocks).
        try await client.putProgress(
            work: "kokoro",
            edition: "epub",
            pageIndex: 500,
            isCompleted: false,
            detail: detail,
            bookProgress: 0.5
        )

        // 3. Non-finite `bookProgress` (.nan) safely falls back to `pageIndex` without trapping.
        let nanPayload = try #require(
            detail.progressPayload(
                editionKey: "epub",
                pageIndex: 42,
                isCompleted: false,
                bookProgress: .nan
            )
        )
        #expect(nanPayload.slot == 42)
        #expect(nanPayload.at == TaiyakuMemberPageDTO(sha256: "deadbeef", nth: 0, page: 42, half: nil))
        #expect(nanPayload.end == nil)

        try await client.putProgress(
            work: "kokoro",
            edition: "epub",
            pageIndex: 42,
            isCompleted: false,
            detail: detail,
            bookProgress: .nan
        )

        // 4. Write completed book progress -> sends `kind: "epub"` + `revision: "epub-v1:<sha256>:<pages>"`.
        try await client.putProgress(
            work: "kokoro",
            edition: "epub",
            pageIndex: 199,
            isCompleted: true,
            detail: detail,
            bookProgress: 1.0
        )

        let bodies = capturedBodies.get()
        #expect(bodies.count == 4)

        let putRoundTrip = try JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: bodies[0])
        #expect(putRoundTrip.edition == "epub")
        #expect(putRoundTrip.slot == 73)
        #expect(putRoundTrip.at == TaiyakuMemberPageDTO(sha256: "deadbeef", nth: 0, page: 73, half: nil))
        #expect(putRoundTrip.end == nil)

        let putScaled = try JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: bodies[1])
        #expect(putScaled.edition == "epub")
        #expect(putScaled.slot == 100)
        #expect(putScaled.at == TaiyakuMemberPageDTO(sha256: "deadbeef", nth: 0, page: 100, half: nil))
        #expect(putScaled.end == nil)

        let putNaNFallback = try JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: bodies[2])
        #expect(putNaNFallback.edition == "epub")
        #expect(putNaNFallback.slot == 42)
        #expect(putNaNFallback.at == TaiyakuMemberPageDTO(sha256: "deadbeef", nth: 0, page: 42, half: nil))
        #expect(putNaNFallback.end == nil)

        let putCompleted = try JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: bodies[3])
        #expect(putCompleted.edition == "epub")
        #expect(putCompleted.slot == 199)
        #expect(putCompleted.at == TaiyakuMemberPageDTO(sha256: "deadbeef", nth: 0, page: 199, half: nil))
        #expect(putCompleted.end == TaiyakuEndObservationDTO(kind: "epub", at: nil, revision: "epub-v1:deadbeef:200"))

        // Verify raw JSON omits `at` inside `end` for EPUB observations.
        let completedJSON = try #require(JSONSerialization.jsonObject(with: bodies[3]) as? [String: Any])
        let endObj = try #require(completedJSON["end"] as? [String: Any])
        #expect(endObj["kind"] as? String == "epub")
        #expect(endObj["revision"] as? String == "epub-v1:deadbeef:200")
        #expect(endObj["at"] == nil)
    }

    // MARK: - Helpers

    private func makeMockSession(
        handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    ) -> (URLSession, String, () -> Void) {
        let host = "mock-\(UUID().uuidString.lowercased()).taiyaku.test"
        MockURLProtocol.register(host: host, handler: handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        let cleanup = {
            session.invalidateAndCancel()
            MockURLProtocol.unregister(host: host)
        }
        return (session, host, cleanup)
    }

    private func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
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
}

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static nonisolated(unsafe) var handlers: [String: Handler] = [:]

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
