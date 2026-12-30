import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ArchiveReader
@testable import CoreModels
@testable import TaiyakuAPI

struct TaiyakuAPITests {
    @Test(arguments: [7, nil] as [Int?], [2, nil] as [Int?])
    func librarySearchEncodesQueryAndDecodesBothCardKinds(libraryID: Int?, searchVersion: Int?) async throws {
        let versionField = searchVersion.map { "\"searchVersion\":\($0), \"query\":\"花嫁 + &?#\"," } ?? ""
        let json = """
        {
          \(versionField)
          "series": [{"id":9,"title":"Canonical title","works":2,"editions":3,"aligned":0,"added":42,"unread":1}],
          "unfiled": [{"id":99,"slug":"kokoro","title":"Kokoro","aligned":false,"pages":320,"opens":"jp","unread":true,"editions":[]}]
        }
        """
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic OnR5a190ZXN0")
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
            #expect(url.path == "/base/api/library/search")
            #expect(parts.queryItems == [URLQueryItem(name: "q", value: "花嫁 + &?#")]
                + (libraryID == nil ? [] : [URLQueryItem(name: "library", value: "7")]))
            #expect(parts.percentEncodedQuery?.contains("%2B") == true)
            #expect(parts.percentEncodedQuery?.contains("+") == false)
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        defer { cleanup() }
        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)/base/")!, credentials: .apiKey("tyk_test"), session: session)

        let result = try #require(await client.searchLibrary(query: "花嫁 + &?#", libraryID: libraryID))
        #expect(result.series.map(\.id) == [9])
        #expect(result.unfiled.map(\.slug) == ["kokoro"])
        #expect(result.searchVersion == searchVersion)
        #expect(result.order == nil)
    }

    @Test func librarySearchGridDecodesRoundTripsAndSkipsUnknownOrderKinds() throws {
        let json = """
        {
          "searchVersion": 2,
          "series": [{"id":7,"title":"Oshi no Ko","works":2,"editions":2,"aligned":0,"added":10,"unread":1}],
          "unfiled": [{"id":9,"slug":"oshi","title":"Oshi","aligned":false,"pages":100,"opens":"jp","unread":true,"editions":[]}],
          "order": [
            {"kind": "unfiled", "slug": "oshi"},
            {"kind": "future", "id": 123},
            {"kind": "series", "id": 7}
          ]
        }
        """
        let decoded = try JSONDecoder().decode(TaiyakuLibraryGridDTO.self, from: Data(json.utf8))
        #expect(decoded.order == [.unfiled(slug: "oshi"), .series(id: 7)])

        let encoded = try JSONEncoder().encode(decoded)
        let roundTripped = try JSONDecoder().decode(TaiyakuLibraryGridDTO.self, from: encoded)
        #expect(roundTripped == decoded)

        let withoutOrder = """
        {
          "searchVersion": 2,
          "series": [],
          "unfiled": []
        }
        """
        let legacy = try JSONDecoder().decode(TaiyakuLibraryGridDTO.self, from: Data(withoutOrder.utf8))
        #expect(legacy.order == nil)
    }

    @Test(arguments: [404, 401, 503, 200])
    func librarySearchOnlyFallsBackOn404(status: Int) async throws {
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            return (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, Data("unavailable".utf8))
        }
        defer { cleanup() }
        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)

        switch status {
        case 404:
            #expect(try await client.searchLibrary(query: "test") == nil)
        case 401:
            await #expect(throws: TaiyakuAPIError.unauthorized) { try await client.searchLibrary(query: "test") }
        case 503:
            await #expect(throws: TaiyakuAPIError.httpStatus(503, "unavailable")) { try await client.searchLibrary(query: "test") }
        default:
            await #expect(throws: DecodingError.self) { try await client.searchLibrary(query: "test") }
        }
    }

    @Test func testLibrarySeriesCatalogFetch() async throws {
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

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
            switch url.path {
            case "/api/library/status":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(#"{"libraries":[],"restricted":false}"#.utf8))
            case "/api/library/series":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(librarySeriesJSON.utf8))
            default:
                Issue.record("Unexpected path (no per-series detail fan-out allowed): \(url.path)")
                let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
        }
        defer { cleanup() }

        let baseURL = URL(string: "https://\(host)")!
        let client = TaiyakuClient(baseURL: baseURL, credentials: .apiKey("tyk_test"), session: session)
        let catalog = try await client.fetchCatalog(sourceID: "src-1")

        // Fast grid-only catalog: 1 series card (no eager /api/library/series/{id} fetch) + 1 unfiled book.
        #expect(catalog.series.count == 2)
        let yotsubaSeries = try #require(catalog.series.first { $0.id == "src-1:series:7" })
        #expect(yotsubaSeries.title == "Yotsuba&!")
        #expect(yotsubaSeries.sourceID == "src-1")
        #expect(yotsubaSeries.volumeCount == 2)
        #expect(yotsubaSeries.unreadCount == 1)
        #expect(yotsubaSeries.itemKind == .series)
        #expect(yotsubaSeries.editionCount == 3)
        #expect(yotsubaSeries.standaloneVolumeID == nil)
        #expect(yotsubaSeries.coverURL?.absoluteString == "https://\(host)/api/works/yotsuba-v01/raw/pages/0/thumb?v=abc")

        let kokoroSeries = try #require(catalog.series.first { $0.id == "src-1:unfiled:kokoro-epub" })
        #expect(kokoroSeries.itemKind == .book)
        #expect(kokoroSeries.volumeCount == 1)
        #expect(kokoroSeries.unreadCount == 1)
        #expect(kokoroSeries.editionCount == 1)
        #expect(kokoroSeries.standaloneVolumeID == "src-1:work:kokoro-epub")

        #expect(catalog.volumes.count == 1)
        let kokoroVol = try #require(catalog.volumes.first { $0.id == "src-1:work:kokoro-epub" })
        #expect(kokoroVol.seriesID == kokoroSeries.id)
        #expect(kokoroVol.mediaKind == .epub)
        #expect(kokoroVol.editions.count == 1)
        #expect(kokoroVol.editions[0].mediaKind == .epub)
        #expect(kokoroVol.editions[0].label == "Japanese EPUB")
        #expect(kokoroVol.editions[0].pageCount == 320)

        let seriesIDs = Set(catalog.series.map(\.id))
        for volume in catalog.volumes {
            #expect(seriesIDs.contains(volume.seriesID))
        }
        #expect(catalog.editions.count == 1)
    }

    @Test func testFetchCatalogSnapshotFetchesStatusAndPerLibraryGridsWithoutSeriesDetailFanOut() async throws {
        let statusJSON = """
        {
          "libraries": [
            { "id": 1, "name": "Manga", "scanned": true },
            { "id": 2, "name": "Books", "scanned": false }
          ],
          "restricted": false
        }
        """

        let globalGridJSON = """
        {
          "series": [
            {
              "id": 7,
              "title": "Yotsuba&!",
              "works": 3,
              "editions": 5,
              "aligned": 2,
              "added": 42,
              "unread": 2,
              "cover": "/api/works/yotsuba-v01/raw/pages/0/thumb?v=global"
            },
            {
              "id": 12,
              "title": "Zero Editions Series",
              "works": 1,
              "editions": 0,
              "aligned": 0,
              "added": 10,
              "unread": 1,
              "cover": null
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
              "opens": "jp",
              "unread": true,
              "editions": [
                {
                  "key": "jp",
                  "label": "Japanese EPUB",
                  "members": 1,
                  "pages": 320,
                  "missing": 0,
                  "book": true,
                  "cover": "/api/works/kokoro-epub/jp/pages/0/thumb?v=1"
                },
                {
                  "key": "en",
                  "label": "English EPUB",
                  "members": 1,
                  "pages": 310,
                  "missing": 0,
                  "book": true,
                  "cover": null
                }
              ]
            }
          ]
        }
        """

        let mangaGridJSON = """
        {
          "series": [
            {
              "id": 12,
              "title": "Zero Editions Series",
              "works": 1,
              "editions": 0,
              "aligned": 0,
              "added": 10,
              "unread": 1,
              "cover": null
            },
            {
              "id": 7,
              "title": "Yotsuba&!",
              "works": 2,
              "editions": 3,
              "aligned": 1,
              "added": 42,
              "unread": 1,
              "cover": "/api/works/yotsuba-v01/raw/pages/0/thumb?v=lib1"
            }
          ],
          "unfiled": [
            {
              "id": 101,
              "slug": "oneshot-manga",
              "title": "Oneshot Manga",
              "volume": null,
              "volume_end": null,
              "aligned": false,
              "pages": 48,
              "opens": "raw",
              "unread": false,
              "editions": [
                {
                  "key": "raw",
                  "label": "Raw",
                  "members": 1,
                  "pages": 48,
                  "missing": 0,
                  "book": false,
                  "cover": "/api/works/oneshot-manga/raw/pages/0/thumb?v=1"
                }
              ]
            }
          ]
        }
        """

        let booksGridJSON = """
        {
          "series": [],
          "unfiled": [
            {
              "id": 99,
              "slug": "kokoro-epub",
              "title": "Kokoro",
              "volume": null,
              "volume_end": null,
              "aligned": false,
              "pages": 320,
              "opens": "jp",
              "unread": true,
              "editions": [
                {
                  "key": "jp",
                  "label": "Japanese EPUB",
                  "members": 1,
                  "pages": 320,
                  "missing": 0,
                  "book": true,
                  "cover": "/api/works/kokoro-epub/jp/pages/0/thumb?v=1"
                },
                {
                  "key": "en",
                  "label": "English EPUB",
                  "members": 1,
                  "pages": 310,
                  "missing": 0,
                  "book": true,
                  "cover": null
                }
              ]
            }
          ]
        }
        """

        let capturedRequests = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
            let pathWithQuery = url.query.map { "\(url.path)?\($0)" } ?? url.path
            capturedRequests.withLock { $0.append(pathWithQuery) }

            let body: String
            switch pathWithQuery {
            case "/api/library/status":
                body = statusJSON
            case "/api/library/series":
                body = globalGridJSON
            case "/api/library/series?library=1":
                body = mangaGridJSON
            case "/api/library/series?library=2":
                body = booksGridJSON
            default:
                Issue.record("Unexpected request (series detail fan-out forbidden): \(pathWithQuery)")
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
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

        let client = TaiyakuClient(
            baseURL: URL(string: "https://\(host)")!,
            credentials: .apiKey("tyk_snap"),
            session: session
        )
        let snapshot: TaiyakuCatalogSnapshot = try await client.fetchCatalogSnapshot(sourceID: "src-1")

        // Libraries preserve server order.
        #expect(snapshot.libraries == [
            TaiyakuLibrary(id: "src-1:library:1", sourceID: "src-1", remoteID: 1, name: "Manga", scanned: true, sortOrder: 0),
            TaiyakuLibrary(id: "src-1:library:2", sourceID: "src-1", remoteID: 2, name: "Books", scanned: false, sortOrder: 1),
        ])

        // Series includes global series cards + global unfiled + library-only unfiled edge case.
        let yotsuba = try #require(snapshot.series.first { $0.id == "src-1:series:7" })
        #expect(yotsuba.itemKind == .series)
        #expect(yotsuba.volumeCount == 3)
        #expect(yotsuba.editionCount == 5)
        #expect(yotsuba.unreadCount == 2)
        #expect(yotsuba.standaloneVolumeID == nil)

        let zeroEd = try #require(snapshot.series.first { $0.id == "src-1:series:12" })
        #expect(zeroEd.itemKind == .series)
        #expect(zeroEd.editionCount == 1)
        #expect(zeroEd.standaloneVolumeID == nil)

        let kokoro = try #require(snapshot.series.first { $0.id == "src-1:unfiled:kokoro-epub" })
        #expect(kokoro.itemKind == .book)
        #expect(kokoro.volumeCount == 1)
        #expect(kokoro.unreadCount == 1)
        #expect(kokoro.editionCount == 2)
        #expect(kokoro.standaloneVolumeID == "src-1:work:kokoro-epub")

        let oneshot = try #require(snapshot.series.first { $0.id == "src-1:unfiled:oneshot-manga" })
        #expect(oneshot.itemKind == .book)
        #expect(oneshot.volumeCount == 1)
        #expect(oneshot.unreadCount == 0)
        #expect(oneshot.editionCount == 1)
        #expect(oneshot.standaloneVolumeID == "src-1:work:oneshot-manga")

        // Volumes contain ONLY unfiled books (no series detail fan-out).
        #expect(Set(snapshot.volumes.map(\.id)) == ["src-1:work:kokoro-epub", "src-1:work:oneshot-manga"])
        #expect(snapshot.editions.count == 3)

        // Per-library series memberships preserve server order (series then unfiled) and library-scoped counts.
        let mangaMemberships = snapshot.librarySeries
            .filter { $0.libraryID == "src-1:library:1" }
            .sorted { $0.sortOrder < $1.sortOrder }
        #expect(mangaMemberships.map(\.seriesID) == [
            "src-1:series:12",
            "src-1:series:7",
            "src-1:unfiled:oneshot-manga",
        ])
        #expect(mangaMemberships.map(\.sortOrder) == [0, 1, 2])
        #expect(mangaMemberships[0].editionCount == 1)
        #expect(mangaMemberships[1].volumeCount == 2)
        #expect(mangaMemberships[1].editionCount == 3)
        #expect(mangaMemberships[1].unreadCount == 1)
        #expect(mangaMemberships[1].coverURL?.absoluteString == "https://\(host)/api/works/yotsuba-v01/raw/pages/0/thumb?v=lib1")

        let booksMemberships = snapshot.librarySeries.filter { $0.libraryID == "src-1:library:2" }
        #expect(booksMemberships.count == 1)
        #expect(booksMemberships[0].seriesID == "src-1:unfiled:kokoro-epub")
        #expect(booksMemberships[0].sortOrder == 0)
        #expect(booksMemberships[0].editionCount == 2)

        // Library volume memberships record unfiled works per library.
        #expect(Set(snapshot.libraryVolumes) == [
            TaiyakuLibraryVolumeMembership(
                libraryID: "src-1:library:1", volumeID: "src-1:work:oneshot-manga", sourceID: "src-1",
                authorProjection: .init(nil)
            ),
            TaiyakuLibraryVolumeMembership(
                libraryID: "src-1:library:2", volumeID: "src-1:work:kokoro-epub", sourceID: "src-1",
                authorProjection: .init(nil)
            ),
        ])

        // prunableVolumeSeriesIDs contains ONLY unfiled book seriesIDs.
        #expect(snapshot.prunableVolumeSeriesIDs == [
            "src-1:unfiled:kokoro-epub",
            "src-1:unfiled:oneshot-manga",
        ])

        // Confirm zero /api/library/series/{id} requests occurred.
        let requested = capturedRequests.get()
        #expect(requested.count == 4)
        #expect(!requested.contains { $0.hasPrefix("/api/library/series/") })
    }

    // MARK: - Library groups

    private struct ArrangementContract: Decodable {
        struct Library: Decodable {
            let id: Int
            let name: String
        }
        struct Case: Decodable {
            struct Expect: Decodable {
                let items: [LibraryArrangementItem]
            }
            let visible: [Int]
            let expect: Expect
        }
        let libraries: [Library]
        let arrangements: [Case]
    }

    /// A server holding one of the contract's read cases, recording the query of each grid it is asked for.
    private func makeArrangedServer(
        case index: Int,
        sendsArrangement: Bool = true,
        groupStatus: [Int: Int] = [:]
    ) throws -> (client: TaiyakuClient, requests: LockedBox<[String]>, cleanup: () -> Void) {
        let contract = try loadContract("library-arrangement", as: ArrangementContract.self)
        let read = contract.arrangements[index]
        let status = TaiyakuLibraryStatusDTO(
            libraries: contract.libraries
                .filter { read.visible.contains($0.id) }
                .map { TaiyakuLibraryEntryDTO(id: $0.id, name: $0.name, scanned: true) },
            restricted: false,
            arrangement: sendsArrangement ? read.expect.items : nil
        )
        let statusData = try JSONEncoder().encode(status)
        // Group 7 lists a series and a book that no other grid does.
        let groupSeven = """
        {
          "series": [{ "id": 90, "title": "Grouped", "works": 4, "editions": 2, "aligned": 0, "added": 9, "unread": 3 }],
          "unfiled": [{
            "id": 91, "slug": "grouped-book", "title": "Grouped Book", "aligned": false, "pages": 8,
            "opens": "raw", "unread": true,
            "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 8, "missing": 0 }]
          }]
        }
        """
        let empty = #"{ "series": [], "unfiled": [] }"#
        let requests = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            var code = 200
            let body: Data
            if url.path == "/api/library/status" {
                requests.withLock { $0.append("status") }
                body = statusData
            } else {
                #expect(url.path == "/api/library/series")
                let query = url.query ?? ""
                requests.withLock { $0.append(query) }
                if query.hasPrefix("group="), let id = Int(query.dropFirst("group=".count)) {
                    code = groupStatus[id] ?? 200
                }
                body = Data((query == "group=7" ? groupSeven : empty).utf8)
            }
            return (HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!, body)
        }
        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        return (client, requests, cleanup)
    }

    @Test func aRefreshFetchesOneGridPerGroupThatHasLibraries() async throws {
        let server = try makeArrangedServer(case: 1)
        defer { server.cleanup() }

        let snapshot = try await server.client.fetchCatalogSnapshot(sourceID: "src")

        let expected = ["", "group=7", "group=8", "status"] + (11...16).map { "library=\($0)" }
        #expect(server.requests.get().sorted() == expected.sorted())
        #expect(snapshot.groups.map(\.id) == ["src:group:7", "src:group:8"])
        #expect(snapshot.groups.map(\.name) == ["Manga", "Ebooks"])
        #expect(snapshot.groups.map(\.position) == [0, 2])
        let ordered = snapshot.libraries.sorted { $0.sortOrder < $1.sortOrder }
        #expect(ordered.map(\.remoteID) == [11, 12, 15, 13, 14, 16])
        #expect(ordered.map(\.groupID) == ["src:group:7", "src:group:7", nil, "src:group:8", nil, nil])

        let listed = ["src:series:90", "src:unfiled:grouped-book"]
        #expect(snapshot.series.map(\.id) == listed)
        #expect(snapshot.volumes.map(\.id) == ["src:work:grouped-book"])
        #expect(snapshot.groupSeries.map(\.groupID) == ["src:group:7", "src:group:7"])
        #expect(snapshot.groupSeries.map(\.seriesID) == listed)
        #expect(snapshot.groupSeries.map(\.sortOrder) == [0, 1])
        #expect(snapshot.groupSeries.first?.volumeCount == 4)
        #expect(snapshot.groupSeries.first?.unreadCount == 3)

        let refetched = try await server.client.fetchGroupSeries(sourceID: "src", groups: [snapshot.groups[0]])
        #expect(refetched.series.map(\.id) == listed)
        #expect(refetched.memberships == snapshot.groupSeries)
    }

    @Test func aGroupWithNoListedLibraryIsNotAskedFor() async throws {
        let server = try makeArrangedServer(case: 3)
        defer { server.cleanup() }

        let snapshot = try await server.client.fetchCatalogSnapshot(sourceID: "src")

        let expected = ["", "status"] + (11...15).map { "library=\($0)" }
        #expect(server.requests.get().sorted() == expected.sorted())
        #expect(snapshot.groups.map(\.id) == ["src:group:9", "src:group:10"])
        #expect(snapshot.groupSeries.isEmpty)
    }

    @Test func aServerWithoutAnArrangementListsNoGroups() async throws {
        let server = try makeArrangedServer(case: 1, sendsArrangement: false)
        defer { server.cleanup() }

        let snapshot = try await server.client.fetchCatalogSnapshot(sourceID: "src")

        #expect(!server.requests.get().contains { $0.contains("group") })
        #expect(snapshot.groups.isEmpty)
        #expect(snapshot.libraries.map(\.remoteID) == Array(11...16))
        #expect(snapshot.libraries.map(\.sortOrder) == Array(0...5))
        #expect(snapshot.libraries.allSatisfy { $0.groupID == nil })
    }

    @Test func aGroupGridThatFailsFailsTheRefresh() async throws {
        let server = try makeArrangedServer(case: 1, groupStatus: [8: 500])
        defer { server.cleanup() }

        await #expect(throws: (any Error).self) {
            try await server.client.fetchCatalogSnapshot(sourceID: "src")
        }
    }

    @Test func aGroupGridThatIsGoneIsSkipped() async throws {
        let server = try makeArrangedServer(case: 1, groupStatus: [7: 404])
        defer { server.cleanup() }

        let snapshot = try await server.client.fetchCatalogSnapshot(sourceID: "src")

        #expect(snapshot.groups.map(\.remoteID) == [7, 8])
        #expect(snapshot.groupSeries.isEmpty)
    }

    @Test func librariesAndGroupsShareSixRequestsAtOnce() async throws {
        let contract = try loadContract("library-arrangement", as: ArrangementContract.self)
        let status = TaiyakuLibraryStatusDTO(
            libraries: contract.libraries.map { TaiyakuLibraryEntryDTO(id: $0.id, name: $0.name, scanned: true) },
            restricted: false,
            arrangement: contract.libraries.enumerated().map { index, library in
                .group(LibraryArrangementGroup(id: index + 1, name: library.name, libraries: [library.id]))
            }
        )
        let statusData = try JSONEncoder().encode(status)
        let scoped = LockedBox<(active: Int, peak: Int, asked: [String])>((0, 0, []))
        let (session, host, cleanup) = makeMockSession(concurrent: true) { request in
            let url = try #require(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.path == "/api/library/status" {
                return (response, statusData)
            }
            // The whole grid is asked for beside the status, outside the pool.
            if let query = url.query, !query.isEmpty {
                scoped.withLock { state in
                    state.active += 1
                    state.peak = max(state.peak, state.active)
                    state.asked.append(query)
                }
                // Held until six are in flight, and then long enough for any sent beyond them to join.
                let deadline = Date().addingTimeInterval(10)
                while scoped.get().peak < 6, Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                Thread.sleep(forTimeInterval: 0.3)
                scoped.withLock { $0.active -= 1 }
            }
            return (response, Data(#"{ "series": [], "unfiled": [] }"#.utf8))
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        _ = try await client.fetchCatalogSnapshot(sourceID: "src")

        let count = contract.libraries.count
        #expect(scoped.get().asked.filter { $0.hasPrefix("library=") }.count == count)
        #expect(scoped.get().asked.filter { $0.hasPrefix("group=") }.count == count)
        #expect(count > 3)
        #expect(scoped.get().peak == 6)
    }

    @Test func aSearchInAGroupNamesTheGroupAlone() async throws {
        let queries = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            queries.withLock { $0.append(url.query ?? "") }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{ "series": [], "unfiled": [] }"#.utf8)
            )
        }
        defer { cleanup() }
        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)

        _ = try await client.searchLibrary(query: "a", groupID: 7)

        #expect(queries.get() == ["q=a&group=7"])
    }

    @Test func testFetchCatalogSnapshotDegradesOn404AndEmptyStatus() async throws {
        let gridJSON = """
        {
          "series": [
            {
              "id": 5,
              "title": "Dorohedoro",
              "works": 23,
              "editions": 23,
              "aligned": 0,
              "added": 1,
              "unread": 23,
              "cover": null
            }
          ],
          "unfiled": [
            {
              "id": 88,
              "slug": "standalone-essay",
              "title": "Standalone Essay",
              "volume": null,
              "volume_end": null,
              "aligned": false,
              "pages": 120,
              "opens": "book",
              "unread": true,
              "editions": [
                {
                  "key": "book",
                  "label": "EPUB",
                  "members": 1,
                  "pages": 120,
                  "missing": 0,
                  "book": true,
                  "cover": null
                }
              ]
            }
          ]
        }
        """

        // 1. /api/library/status returns 404 -> still decodes /api/library/series with empty libraries.
        do {
            let (session, host, cleanup) = makeMockSession { request in
                let url = try #require(request.url)
                #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
                if url.path == "/api/library/status" {
                    return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
                }
                if url.path == "/api/library/series" && url.query == nil {
                    return (
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                        Data(gridJSON.utf8)
                    )
                }
                Issue.record("Unexpected request: \(url.absoluteString)")
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            defer { cleanup() }

            let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
            let snapshot = try await client.fetchCatalogSnapshot(sourceID: "src-404")
            #expect(snapshot.libraries.isEmpty)
            #expect(snapshot.librarySeries.isEmpty)
            #expect(snapshot.libraryVolumes.isEmpty)
            #expect(snapshot.series.count == 2)
            #expect(snapshot.series.first { $0.id == "src-404:series:5" }?.itemKind == .series)
            #expect(snapshot.series.first { $0.id == "src-404:unfiled:standalone-essay" }?.itemKind == .book)
            #expect(snapshot.prunableVolumeSeriesIDs == ["src-404:unfiled:standalone-essay"])
        }

        // 2. /api/library/status returns {"libraries":[],"restricted":false} -> empty libraries, grid intact.
        do {
            let (session, host, cleanup) = makeMockSession { request in
                let url = try #require(request.url)
                #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
                if url.path == "/api/library/status" {
                    return (
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                        Data(#"{"libraries":[],"restricted":false}"#.utf8)
                    )
                }
                if url.path == "/api/library/series" && url.query == nil {
                    return (
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                        Data(gridJSON.utf8)
                    )
                }
                Issue.record("Unexpected request: \(url.absoluteString)")
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            defer { cleanup() }

            let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
            let snapshot = try await client.fetchCatalogSnapshot(sourceID: "src-empty")
            #expect(snapshot.libraries.isEmpty)
            #expect(snapshot.librarySeries.isEmpty)
            #expect(snapshot.libraryVolumes.isEmpty)
            #expect(snapshot.series.count == 2)
        }

        // 3. Legacy /api/works fallback marks series == nil works as itemKind == .book + standaloneVolumeID.
        do {
            let worksJSON = """
            [
              {
                "slug": "filed-vol-1",
                "title": "Filed Series Vol. 1",
                "series": "Filed Series",
                "volume": 1.0,
                "editions": ["raw", "en"],
                "cover": "/api/works/filed-vol-1/raw/pages/0/thumb"
              },
              {
                "slug": "filed-vol-2",
                "title": "Filed Series Vol. 2",
                "series": "Filed Series",
                "volume": 2.0,
                "editions": ["raw"],
                "cover": null
              },
              {
                "slug": "unfiled-novel",
                "title": "Unfiled Novel",
                "series": null,
                "volume": null,
                "editions": ["jp", "en"],
                "cover": "/api/works/unfiled-novel/jp/pages/0/thumb",
                "book": true
              },
              {
                "slug": "unfiled-empty-editions",
                "title": "Empty Editions Book",
                "series": null,
                "volume": null,
                "editions": [],
                "cover": null
              }
            ]
            """

            let (session, host, cleanup) = makeMockSession { request in
                let url = try #require(request.url)
                #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
                if url.path == "/api/works" {
                    return (
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                        Data(worksJSON.utf8)
                    )
                }
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            defer { cleanup() }

            let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
            let snapshot = try await client.fetchCatalogSnapshot(sourceID: "src-legacy")
            #expect(snapshot.libraries.isEmpty)
            #expect(snapshot.series.count == 3)

            let filedSeries = try #require(snapshot.series.first { $0.id == "src-legacy:series:title:Filed Series" })
            #expect(filedSeries.itemKind == .series)
            #expect(filedSeries.standaloneVolumeID == nil)
            // The works list says nothing about reading, so no volume may count as read.
            #expect(filedSeries.volumeCount == 2)
            #expect(filedSeries.unreadCount == 2)
            #expect(snapshot.volumes.allSatisfy { $0.serverReadState == nil })

            let unfiledNovel = try #require(snapshot.series.first { $0.id == "src-legacy:unfiled:unfiled-novel" })
            #expect(unfiledNovel.itemKind == .book)
            #expect(unfiledNovel.editionCount == 2)
            #expect(unfiledNovel.standaloneVolumeID == "src-legacy:work:unfiled-novel")
            #expect(unfiledNovel.volumeCount == 1)
            #expect(unfiledNovel.unreadCount == 1)

            let emptyEdBook = try #require(snapshot.series.first { $0.id == "src-legacy:unfiled:unfiled-empty-editions" })
            #expect(emptyEdBook.itemKind == .book)
            #expect(emptyEdBook.editionCount == 1)
            #expect(emptyEdBook.standaloneVolumeID == "src-legacy:work:unfiled-empty-editions")
        }
    }

    @Test func testFetchSeriesVolumesWithAndWithoutLibraryFilter() async throws {
        #expect(TaiyakuClient.remoteSeriesID(fromSeriesID: "src:series:7", sourceID: "src") == 7)
        #expect(TaiyakuClient.remoteSeriesID(fromSeriesID: "src:series:7") == 7)
        #expect(TaiyakuClient.remoteSeriesID(fromSeriesID: "other:series:7", sourceID: "src") == nil)
        #expect(TaiyakuClient.remoteSeriesID(fromSeriesID: "src:unfiled:foo", sourceID: "src") == nil)
        #expect(TaiyakuClient.remoteSeriesID(fromSeriesID: "src:series:title:Yotsuba", sourceID: "src") == nil)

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

        let capturedPaths = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
            let pathWithQuery = url.query.map { "\(url.path)?\($0)" } ?? url.path
            capturedPaths.withLock { $0.append(pathWithQuery) }

            if pathWithQuery == "/api/library/series/7?library=2" || pathWithQuery == "/api/library/series/7" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(seriesDetailJSON.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)

        let filtered = try #require(try await client.fetchSeriesVolumes(sourceID: "src", remoteSeriesID: 7, libraryRemoteID: 2))
        #expect(filtered.series.id == "src:series:7")
        #expect(filtered.series.title == "Yotsuba&!")
        #expect(filtered.series.itemKind == .series)
        #expect(filtered.series.volumeCount == 2)
        #expect(filtered.series.editionCount == 3)
        #expect(filtered.series.unreadCount == 1)
        #expect(filtered.series.standaloneVolumeID == nil)
        #expect(filtered.volumes.count == 2)
        #expect(filtered.editions.count == 3)

        let comicVol = try #require(filtered.volumes.first { $0.id == "src:work:yotsuba-v01" })
        #expect(comicVol.seriesID == "src:series:7")
        #expect(comicVol.mediaKind == .comic)
        #expect(comicVol.editions.map(\.key) == ["raw", "en"])
        #expect(comicVol.editions[0].label == "Japanese Edition")
        #expect(comicVol.editions[0].isDefault == true)
        #expect(comicVol.editions[1].isDefault == false)

        let filedNovel = try #require(filtered.volumes.first { $0.id == "src:work:yotsuba-novel" })
        #expect(filedNovel.seriesID == "src:series:7")
        #expect(filedNovel.mediaKind == .epub)
        #expect(filedNovel.editions.count == 1)
        #expect(filedNovel.editions[0].mediaKind == .epub)

        let unfiltered = try #require(try await client.fetchSeriesVolumes(sourceID: "src", remoteSeriesID: 7))
        #expect(unfiltered.series.id == "src:series:7")
        #expect(unfiltered.volumes.count == 2)

        let missing = try await client.fetchSeriesVolumes(sourceID: "src", remoteSeriesID: 999)
        #expect(missing == nil)

        #expect(capturedPaths.get() == [
            "/api/library/series/7?library=2",
            "/api/library/series/7",
            "/api/library/series/999",
        ])
    }

    @Test func testLibraryCatalogDecodesAuthorAcrossSeriesWorkAndEditionCards() async throws {
        let statusJSON = """
        {
          "libraries": [
            { "id": 1, "name": "Books", "scanned": true }
          ],
          "restricted": false
        }
        """

        let globalGridJSON = """
        {
          "series": [
            {
              "id": 1,
              "title": "In Search of Lost Time",
              "author": "Marcel Proust",
              "works": 7,
              "editions": 7,
              "aligned": 0,
              "added": 10,
              "unread": 7,
              "cover": null
            },
            {
              "id": 2,
              "title": "Legacy Series",
              "works": 1,
              "editions": 1,
              "aligned": 0,
              "added": 11,
              "unread": 1,
              "cover": null
            },
            {
              "id": 3,
              "title": "Whitespace Series",
              "author": "  \\t ",
              "works": 1,
              "editions": 1,
              "aligned": 0,
              "added": 12,
              "unread": 1,
              "cover": null
            }
          ],
          "unfiled": [
            {
              "id": 10,
              "slug": "dual-ed-work",
              "title": "Dual Edition Book",
              "author": "Work Author",
              "volume": null,
              "volume_end": null,
              "aligned": false,
              "pages": 320,
              "opens": "en",
              "unread": true,
              "editions": [
                {
                  "key": "jp",
                  "label": "Japanese",
                  "members": 1,
                  "pages": 320,
                  "missing": 0,
                  "book": true,
                  "author": "JP Ed Author",
                  "cover": null
                },
                {
                  "key": "en",
                  "label": "English",
                  "members": 1,
                  "pages": 310,
                  "missing": 0,
                  "book": true,
                  "author": "Ed Author",
                  "cover": null
                }
              ]
            },
            {
              "id": 11,
              "slug": "fallback-ed-work",
              "title": "Fallback Edition Book",
              "author": "Work Author Fallback",
              "volume": null,
              "volume_end": null,
              "aligned": false,
              "pages": 250,
              "opens": "jp",
              "unread": true,
              "editions": [
                {
                  "key": "jp",
                  "label": "Japanese",
                  "members": 1,
                  "pages": 250,
                  "missing": 0,
                  "book": true,
                  "cover": null
                },
                {
                  "key": "en",
                  "label": "English",
                  "members": 1,
                  "pages": 240,
                  "missing": 0,
                  "book": true,
                  "author": "  Fallback Ed Author  ",
                  "cover": null
                }
              ]
            },
            {
              "id": 12,
              "slug": "blank-author-work",
              "title": "Blank Author Book",
              "author": "  ",
              "volume": null,
              "volume_end": null,
              "aligned": false,
              "pages": 120,
              "opens": "book",
              "unread": true,
              "editions": [
                {
                  "key": "book",
                  "label": "EPUB",
                  "members": 1,
                  "pages": 120,
                  "missing": 0,
                  "book": true,
                  "author": "   ",
                  "cover": null
                }
              ]
            }
          ]
        }
        """

        let booksGridJSON = """
        {
          "series": [
            {
              "id": 1,
              "title": "In Search of Lost Time",
              "author": "Library Scoped Author",
              "works": 5,
              "editions": 5,
              "aligned": 0,
              "added": 10,
              "unread": 5,
              "cover": null
            },
            {
              "id": 2,
              "title": "Legacy Series",
              "works": 1,
              "editions": 1,
              "aligned": 0,
              "added": 11,
              "unread": 1,
              "cover": null
            }
          ],
          "unfiled": [
            {
              "id": 10,
              "slug": "dual-ed-work",
              "title": "Dual Edition Book",
              "author": "Work Author",
              "volume": null,
              "volume_end": null,
              "aligned": false,
              "pages": 320,
              "opens": "en",
              "unread": true,
              "editions": [
                {
                  "key": "jp",
                  "label": "Japanese",
                  "members": 1,
                  "pages": 320,
                  "missing": 0,
                  "book": true,
                  "author": "JP Ed Author",
                  "cover": null
                },
                {
                  "key": "en",
                  "label": "English",
                  "members": 1,
                  "pages": 310,
                  "missing": 0,
                  "book": true,
                  "author": "Ed Author",
                  "cover": null
                }
              ]
            },
            {
              "id": 13,
              "slug": "lib-only-work",
              "title": "Library Only Book",
              "author": "Lib Only Work Author",
              "volume": null,
              "volume_end": null,
              "aligned": false,
              "pages": 180,
              "opens": "epub",
              "unread": true,
              "editions": [
                {
                  "key": "epub",
                  "label": "EPUB",
                  "members": 1,
                  "pages": 180,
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
            let pathWithQuery = url.query.map { "\(url.path)?\($0)" } ?? url.path
            let body: String
            switch pathWithQuery {
            case "/api/library/status":
                body = statusJSON
            case "/api/library/series":
                body = globalGridJSON
            case "/api/library/series?library=1":
                body = booksGridJSON
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        let snapshot = try await client.fetchCatalogSnapshot(sourceID: "src")

        let series1 = try #require(snapshot.series.first { $0.id == "src:series:1" })
        #expect(series1.author == "Marcel Proust")
        let series2 = try #require(snapshot.series.first { $0.id == "src:series:2" })
        #expect(series2.author == nil)
        let series3 = try #require(snapshot.series.first { $0.id == "src:series:3" })
        #expect(series3.author == nil)

        let dualSeries = try #require(snapshot.series.first { $0.id == "src:unfiled:dual-ed-work" })
        #expect(dualSeries.author == "Ed Author")
        let fallbackSeries = try #require(snapshot.series.first { $0.id == "src:unfiled:fallback-ed-work" })
        #expect(fallbackSeries.author == "Fallback Ed Author")
        let blankSeries = try #require(snapshot.series.first { $0.id == "src:unfiled:blank-author-work" })
        #expect(blankSeries.author == nil)
        let libOnlySeries = try #require(snapshot.series.first { $0.id == "src:unfiled:lib-only-work" })
        #expect(libOnlySeries.author == "Lib Only Work Author")

        let dualVolume = try #require(snapshot.volumes.first { $0.id == "src:work:dual-ed-work" })
        #expect(dualVolume.author == "Ed Author")
        let fallbackVolume = try #require(snapshot.volumes.first { $0.id == "src:work:fallback-ed-work" })
        #expect(fallbackVolume.author == "Fallback Ed Author")
        let blankVolume = try #require(snapshot.volumes.first { $0.id == "src:work:blank-author-work" })
        #expect(blankVolume.author == nil)
        let libOnlyVolume = try #require(snapshot.volumes.first { $0.id == "src:work:lib-only-work" })
        #expect(libOnlyVolume.author == "Lib Only Work Author")

        let libSeries1 = try #require(snapshot.librarySeries.first { $0.seriesID == "src:series:1" })
        #expect(libSeries1.author == "Library Scoped Author")
        let libSeries2 = try #require(snapshot.librarySeries.first { $0.seriesID == "src:series:2" })
        #expect(libSeries2.author == nil)
        let libDual = try #require(snapshot.librarySeries.first { $0.seriesID == "src:unfiled:dual-ed-work" })
        #expect(libDual.author == "Ed Author")
        let libOnly = try #require(snapshot.librarySeries.first { $0.seriesID == "src:unfiled:lib-only-work" })
        #expect(libOnly.author == "Lib Only Work Author")
    }

    @Test func testFetchSeriesVolumesPropagatesSeriesAndVolumeAuthor() async throws {
        let detailWithAuthorJSON = """
        {
          "series": {
            "id": 42,
            "title": "Collected Novels",
            "author": "  Natsume Soseki  ",
            "works": 3,
            "editions": 4,
            "aligned": 0,
            "added": 20,
            "unread": 3,
            "cover": null
          },
          "works": [
            {
              "id": 1,
              "slug": "work-opens-ed",
              "title": "Kokoro",
              "author": "Work Author",
              "volume": 1.0,
              "volume_end": null,
              "aligned": false,
              "pages": 320,
              "opens": "en",
              "unread": true,
              "editions": [
                {
                  "key": "jp",
                  "label": "Japanese",
                  "members": 1,
                  "pages": 320,
                  "missing": 0,
                  "book": true,
                  "author": "JP Ed Author",
                  "cover": null
                },
                {
                  "key": "en",
                  "label": "English",
                  "members": 1,
                  "pages": 300,
                  "missing": 0,
                  "book": true,
                  "author": "En Ed Author",
                  "cover": null
                }
              ]
            },
            {
              "id": 2,
              "slug": "work-fallback",
              "title": "Sanshiro",
              "author": "Work Fallback Author",
              "volume": 2.0,
              "volume_end": null,
              "aligned": false,
              "pages": 280,
              "opens": "epub",
              "unread": true,
              "editions": [
                {
                  "key": "epub",
                  "label": "EPUB",
                  "members": 1,
                  "pages": 280,
                  "missing": 0,
                  "book": true,
                  "cover": null
                }
              ]
            },
            {
              "id": 3,
              "slug": "work-blank",
              "title": "Untitled Sketch",
              "author": "   ",
              "volume": 3.0,
              "volume_end": null,
              "aligned": false,
              "pages": 20,
              "opens": "raw",
              "unread": true,
              "editions": [
                {
                  "key": "raw",
                  "label": "Raw",
                  "members": 1,
                  "pages": 20,
                  "missing": 0,
                  "book": false,
                  "author": null,
                  "cover": null
                }
              ]
            }
          ]
        }
        """

        let detailWithoutSeriesAuthorJSON = """
        {
          "series": {
            "id": 43,
            "title": "Series Without Author",
            "works": 1,
            "editions": 1,
            "aligned": 0,
            "added": 21,
            "unread": 1,
            "cover": null
          },
          "works": [
            {
              "id": 4,
              "slug": "work-series-fallback",
              "title": "Vol 1",
              "author": "Volume Author",
              "volume": 1.0,
              "volume_end": null,
              "aligned": false,
              "pages": 150,
              "opens": "epub",
              "unread": true,
              "editions": [
                {
                  "key": "epub",
                  "label": "EPUB",
                  "members": 1,
                  "pages": 150,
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
            case "/api/library/series/42":
                body = detailWithAuthorJSON
            case "/api/library/series/43":
                body = detailWithoutSeriesAuthorJSON
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                Data(body.utf8)
            )
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)

        let detail42 = try #require(try await client.fetchSeriesVolumes(sourceID: "src", remoteSeriesID: 42))
        #expect(detail42.series.author == "Natsume Soseki")
        let volOpensEd = try #require(detail42.volumes.first { $0.id == "src:work:work-opens-ed" })
        #expect(volOpensEd.author == "En Ed Author")
        let volFallback = try #require(detail42.volumes.first { $0.id == "src:work:work-fallback" })
        #expect(volFallback.author == "Work Fallback Author")
        let volBlank = try #require(detail42.volumes.first { $0.id == "src:work:work-blank" })
        #expect(volBlank.author == nil)

        let detail43 = try #require(try await client.fetchSeriesVolumes(sourceID: "src", remoteSeriesID: 43))
        #expect(detail43.series.author == nil)
        #expect(detail43.volumes.first?.author == "Volume Author")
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
        let libraryEntries = (1...12).map { idx in
            """
            { "id": \(idx), "name": "Library \(idx)", "scanned": true }
            """
        }.joined(separator: ",")
        let statusJSON = """
        { "libraries": [\(libraryEntries)], "restricted": false }
        """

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
        let globalGridJSON = """
        { "series": [\(seriesCards)], "unfiled": [] }
        """

        let concurrencyState = LockedBox<(active: Int, peak: Int)>((0, 0))

        let (session, host, cleanup) = makeMockSession(concurrent: true) { request in
            let url = try #require(request.url)
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
            if url.path == "/api/library/status" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(statusJSON.utf8)
                )
            }
            if url.path == "/api/library/series" {
                if let query = url.query,
                   let libStr = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "library" })?.value,
                   let id = Int(libStr),
                   !query.isEmpty
                {
                    concurrencyState.withLock { state in
                        state.active += 1
                        state.peak = max(state.peak, state.active)
                    }
                    // Held until a second is in flight, which a client sending one by one never has.
                    let deadline = Date().addingTimeInterval(10)
                    while concurrencyState.get().peak < 2, Date() < deadline {
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                    Thread.sleep(forTimeInterval: 0.015)
                    concurrencyState.withLock { state in
                        state.active -= 1
                    }

                    let perLibGrid = """
                    {
                      "series": [
                        {
                          "id": \(id),
                          "title": "Series \(id)",
                          "works": 1,
                          "editions": 1,
                          "aligned": 0,
                          "added": \(id),
                          "unread": 1,
                          "cover": null
                        }
                      ],
                      "unfiled": []
                    }
                    """
                    return (
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                        Data(perLibGrid.utf8)
                    )
                }
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(globalGridJSON.utf8)
                )
            }
            Issue.record("Unexpected path (no /api/library/series/{id} fan-out allowed): \(url.path)")
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        let snapshot = try await client.fetchCatalogSnapshot(sourceID: "src-many")

        #expect(snapshot.libraries.count == 12)
        #expect(snapshot.series.count == 12)
        #expect(snapshot.volumes.isEmpty)
        #expect(snapshot.librarySeries.count == 12)
        #expect(concurrencyState.get().peak > 1)
        #expect(concurrencyState.get().peak <= 6)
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

    @Test func testEditionMapperCorrespondenceHandlesAlignedGapUnalignedAndSpreads() throws {
        let alignedJSON = """
        {
          "taiyaku": 1,
          "work": {
            "title": "Compare Manga",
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
            },
            "de": {
              "label": "German",
              "members": [{ "path": "de.cbz", "sha256": "ddd", "pages": 100 }],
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
                { "a": "10-12", "b": null },
                { "a": "13-20", "b": "15-22" }
              ]
            },
            {
              "from": "raw",
              "to": "fr",
              "by": "solver",
              "runs": [
                { "a": "13-20", "b": "11-18" }
              ]
            }
          ]
        }
        """

        let alignedDetail = try JSONDecoder().decode(TaiyakuWorkDetail.self, from: Data(alignedJSON.utf8))
        // Direct edge, inverted edge (asymmetric range proves directionality), and two-leg hub composition.
        #expect(EditionMapper.correspondence(fromEdition: "raw", pageIndex: 15, toEdition: "en", detail: alignedDetail) == .aligned(pageIndex: 17))
        #expect(EditionMapper.correspondence(fromEdition: "en", pageIndex: 17, toEdition: "raw", detail: alignedDetail) == .aligned(pageIndex: 15))
        #expect(EditionMapper.correspondence(fromEdition: "en", pageIndex: 17, toEdition: "fr", detail: alignedDetail) == .aligned(pageIndex: 13))

        // Unpaired run (`b: nil`) and uncovered slot on aligned edges return `.gap`, never proportional fallback.
        #expect(EditionMapper.correspondence(fromEdition: "raw", pageIndex: 11, toEdition: "en", detail: alignedDetail) == .gap)
        #expect(EditionMapper.correspondence(fromEdition: "raw", pageIndex: 50, toEdition: "en", detail: alignedDetail) == .gap)
        #expect(EditionMapper.correspondence(fromEdition: "en", pageIndex: 50, toEdition: "raw", detail: alignedDetail) == .gap)
        #expect(EditionMapper.correspondence(fromEdition: "en", pageIndex: 5, toEdition: "fr", detail: alignedDetail) == .gap)

        // Manual edition switching (`targetPage`) still falls back proportionally on `.gap`.
        #expect(EditionMapper.targetPage(fromEdition: "raw", pageIndex: 11, toEdition: "en", detail: alignedDetail) == 12)

        // Disconnected edition and empty alignments return `.unaligned`.
        #expect(EditionMapper.correspondence(fromEdition: "raw", pageIndex: 5, toEdition: "de", detail: alignedDetail) == .unaligned)
        #expect(EditionMapper.correspondence(fromEdition: "de", pageIndex: 5, toEdition: "en", detail: alignedDetail) == .unaligned)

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
        #expect(EditionMapper.correspondence(fromEdition: "raw", pageIndex: 50, toEdition: "en", detail: unalignedDetail) == .unaligned)
        #expect(EditionMapper.targetPage(fromEdition: "raw", pageIndex: 50, toEdition: "en", detail: unalignedDetail) == 100)

        // Spread source page: slot 0 unpaired and slot 1 paired resolves to slot 1's target page;
        // both slots unpaired returns `.gap`.
        let spreadJSON = """
        {
          "taiyaku": 1,
          "work": {
            "title": "Spread Compare",
            "reading": "rtl"
          },
          "editions": {
            "raw": {
              "label": "Japanese Edition",
              "members": [{ "path": "raw.cbz", "sha256": "aaa", "pages": 10 }],
              "spreads": [2, 5]
            },
            "en": {
              "label": "English",
              "members": [{ "path": "en.cbz", "sha256": "bbb", "pages": 12 }],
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
                { "a": "0-1", "b": "0-1" },
                { "a": "2R", "b": null },
                { "a": "2L", "b": "7" },
                { "a": "5R-5L", "b": null }
              ]
            }
          ]
        }
        """
        let spreadDetail = try JSONDecoder().decode(TaiyakuWorkDetail.self, from: Data(spreadJSON.utf8))
        #expect(EditionMapper.correspondence(fromEdition: "raw", pageIndex: 2, toEdition: "en", detail: spreadDetail) == .aligned(pageIndex: 7))
        #expect(EditionMapper.correspondence(fromEdition: "raw", pageIndex: 5, toEdition: "en", detail: spreadDetail) == .gap)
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

    @Test func testPutProgressRejectsAnswerOtherThanNoContent() async throws {
        // What a PUT sees after a sign-in proxy redirects it to a login page.
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!
            return (response, Data("<html>Sign in</html>".utf8))
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        await #expect(throws: TaiyakuAPIError.invalidResponse) {
            try await client.putProgress(work: "active-work", edition: "raw", slot: 55)
        }
    }

    @Test func testPositionsWithUnreadableTimeAreRejected() async throws {
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{ "positions": [{ "edition": "raw", "slot": 150, "updated": "yesterday" }] }"#.utf8))
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        await #expect(throws: TaiyakuAPIError.invalidResponse) {
            try await client.fetchPositions(work: "active-work")
        }
    }

    @Test func testPutProgressWithoutWorkDetailSendsNothing() async throws {
        let requestCount = LockedBox(0)
        let (session, host, cleanup) = makeMockSession { request in
            requestCount.set(requestCount.get() + 1)
            let url = try #require(request.url)
            return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        let finished = ReadingProgress(volumeID: "v", editionKey: "raw", pageIndex: 9, totalPages: 10, isCompleted: true)
        await #expect(throws: TaiyakuAPIError.self) {
            try await client.putProgress(work: "active-work", progress: finished, detail: nil)
        }
        #expect(requestCount.get() == 0)
    }

    @Test func testPutProgressReturnsSavedOn204AndConflictPositionsOn409() async throws {
        let nextResponse = LockedBox<(Int, Data)>((204, Data()))
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let (status, body) = nextResponse.get()
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, body)
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)

        // 204 -> .saved
        nextResponse.set((204, Data()))
        let saved = try await client.putProgress(
            work: "active-work",
            edition: "raw",
            slot: 10,
            save: "p1",
            knew: [:]
        )
        #expect(saved == .saved)

        // 409 with populated positions (including `save`) -> .conflict(TaiyakuProgressState)
        nextResponse.set((
            409,
            Data(#"{"positions":[{"edition":"raw","slot":42,"updated":"2026-12-16 09:00:00","save":"w2"}]}"#.utf8)
        ))
        let conflict = try await client.putProgress(
            work: "active-work",
            edition: "raw",
            slot: 10,
            save: "p1",
            knew: ["raw": ["w1"]]
        )
        #expect(conflict == .conflict(TaiyakuProgressState(positions: [
            TaiyakuPositionDTO(
                edition: "raw",
                slot: 42,
                updated: "2026-12-16 09:00:00",
                at: nil,
                end: nil,
                save: "w2"
            )
        ])))

        // 409 with empty positions -> .conflict([])
        nextResponse.set((409, Data(#"{"positions":[]}"#.utf8)))
        let emptyConflict = try await client.putProgress(
            work: "active-work",
            edition: "raw",
            slot: 10,
            save: "p1",
            knew: ["raw": ["w1"]]
        )
        #expect(emptyConflict == .conflict(TaiyakuProgressState(positions: [])))

        // 409 with cleared id -> .conflict preserving cleared
        nextResponse.set((409, Data(#"{"positions":[],"cleared":"c1"}"#.utf8)))
        let clearedConflict = try await client.putProgress(
            work: "active-work",
            edition: "raw",
            slot: 10,
            save: "p1",
            knew: [:],
            knewClear: .null
        )
        #expect(clearedConflict == .conflict(TaiyakuProgressState(positions: [], cleared: "c1")))

        // 409 with malformed cleared id -> .invalidResponse
        nextResponse.set((409, Data(#"{"positions":[],"cleared":"bad id"}"#.utf8)))
        await #expect(throws: TaiyakuAPIError.invalidResponse) {
            try await client.putProgress(work: "active-work", edition: "raw", slot: 10)
        }

        // 409 with malformed JSON -> .invalidResponse
        nextResponse.set((409, Data("not json".utf8)))
        await #expect(throws: TaiyakuAPIError.invalidResponse) {
            try await client.putProgress(work: "active-work", edition: "raw", slot: 10)
        }

        // 409 with unparseable `updated` -> .invalidResponse
        nextResponse.set((
            409,
            Data(#"{"positions":[{"edition":"raw","slot":42,"updated":"yesterday","save":"w2"}]}"#.utf8)
        ))
        await #expect(throws: TaiyakuAPIError.invalidResponse) {
            try await client.putProgress(work: "active-work", edition: "raw", slot: 10)
        }

        // 200 proxy redirect -> .invalidResponse
        nextResponse.set((200, Data("<html>Sign in</html>".utf8)))
        await #expect(throws: TaiyakuAPIError.invalidResponse) {
            try await client.putProgress(work: "active-work", edition: "raw", slot: 10)
        }

        // 404, 422, 500 -> .httpStatus
        for status in [404, 422, 500] {
            nextResponse.set((status, Data("err-\(status)".utf8)))
            await #expect(throws: TaiyakuAPIError.httpStatus(status, "err-\(status)")) {
                try await client.putProgress(work: "active-work", edition: "raw", slot: 10)
            }
        }

        // 401 -> .unauthorized
        nextResponse.set((401, Data("nope".utf8)))
        await #expect(throws: TaiyakuAPIError.unauthorized) {
            try await client.putProgress(work: "active-work", edition: "raw", slot: 10)
        }
    }

    @Test func testPutProgressEncodesEmptyKnewVsOmittedKnew() async throws {
        let capturedBodies = LockedBox<[Data]>([])
        let (session, host, cleanup) = makeMockSession { request in
            if let body = self.readBody(from: request) {
                capturedBodies.withLock { $0.append(body) }
            }
            let url = try #require(request.url)
            return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        try await client.putProgress(work: "w", edition: "en", slot: 3, save: "s1", knew: [:])
        try await client.putProgress(work: "w", edition: "en", slot: 3, save: "s2", knew: nil)

        let bodies = capturedBodies.get()
        #expect(bodies.count == 2)

        let emptyKnewJSON = try #require(JSONSerialization.jsonObject(with: bodies[0]) as? [String: Any])
        #expect(emptyKnewJSON["save"] as? String == "s1")
        let emptyKnewMap = try #require(emptyKnewJSON["knew"] as? [String: Any])
        #expect(emptyKnewMap.isEmpty)

        let omittedKnewJSON = try #require(JSONSerialization.jsonObject(with: bodies[1]) as? [String: Any])
        #expect(omittedKnewJSON["save"] as? String == "s2")
        #expect(omittedKnewJSON["knew"] == nil)
    }

    @Test func testPutProgressEncodesThreeStateKnewClear() async throws {
        let capturedBodies = LockedBox<[Data]>([])
        let (session, host, cleanup) = makeMockSession { request in
            if let body = self.readBody(from: request) {
                capturedBodies.withLock { $0.append(body) }
            }
            let url = try #require(request.url)
            return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        try await client.putProgress(work: "w", edition: "en", slot: 3, save: "s1", knew: [:], knewClear: .absent)
        try await client.putProgress(work: "w", edition: "en", slot: 3, save: "s2", knew: [:], knewClear: .null)
        try await client.putProgress(work: "w", edition: "en", slot: 3, save: "s3", knew: [:], knewClear: .id("c1"))

        let bodies = capturedBodies.get()
        #expect(bodies.count == 3)

        let absentJSON = try #require(JSONSerialization.jsonObject(with: bodies[0]) as? [String: Any])
        #expect(!absentJSON.keys.contains("knew_clear"))

        let nullJSON = try #require(JSONSerialization.jsonObject(with: bodies[1]) as? [String: Any])
        #expect(nullJSON.keys.contains("knew_clear"))
        #expect(nullJSON["knew_clear"] is NSNull)

        let idJSON = try #require(JSONSerialization.jsonObject(with: bodies[2]) as? [String: Any])
        #expect(idJSON["knew_clear"] as? String == "c1")
    }

    @Test func testFetchProgressStateDecodes204AndClearedEmptyAndRejectsMalformedClear() async throws {
        let nextResponse = LockedBox<(Int, Data)>((204, Data()))
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let (status, body) = nextResponse.get()
            return (
                HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                body
            )
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)

        nextResponse.set((204, Data()))
        #expect(try await client.fetchProgressState(work: "w") == TaiyakuProgressState(positions: [], cleared: nil))

        nextResponse.set((200, Data(#"{"positions":[],"cleared":"c1"}"#.utf8)))
        #expect(try await client.fetchProgressState(work: "w") == TaiyakuProgressState(positions: [], cleared: "c1"))

        nextResponse.set((200, Data(#"{"positions":[],"cleared":""}"#.utf8)))
        await #expect(throws: TaiyakuAPIError.invalidResponse) {
            try await client.fetchProgressState(work: "w")
        }
    }

    @Test func testWorkCardClearedDecodesAndHydratesCatalogAndSeries() async throws {
        let workCardJSON = Data(#"{"id":10,"slug":"v1","title":"V1","aligned":false,"pages":10,"opens":"raw","unread":true,"cleared":"c-card","editions":[]}"#.utf8)
        let card = try JSONDecoder().decode(TaiyakuWorkCardDTO.self, from: workCardJSON)
        #expect(card.cleared == "c-card")

        let gridJSON = """
        {
          "series": [{"id":7,"title":"S","works":1,"editions":1,"aligned":0,"added":1,"unread":1}],
          "unfiled": [
            {"id":101,"slug":"u1","title":"U1","aligned":false,"pages":10,"opens":"raw","unread":true,"cleared":"c-u1","editions":[]},
            {"id":102,"slug":"u2","title":"U2","aligned":false,"pages":10,"opens":"raw","unread":true,"cleared":"bad id!","editions":[]}
          ]
        }
        """
        let detailJSON = """
        {
          "series": {"id":7,"title":"S","works":1,"editions":1,"aligned":0,"added":1,"unread":1},
          "works": [
            {"id":201,"slug":"m1","title":"M1","aligned":false,"pages":10,"opens":"raw","unread":true,"cleared":"c-m1","editions":[]},
            {"id":202,"slug":"m2","title":"M2","aligned":false,"pages":10,"opens":"raw","unread":true,"editions":[]}
          ]
        }
        """
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let headers = ["Content-Type": "application/json"]
            switch url.path {
            case "/api/library/status":
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, Data(#"{"libraries":[],"restricted":false}"#.utf8))
            case "/api/library/series":
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, Data(gridJSON.utf8))
            case "/api/library/series/7":
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, Data(detailJSON.utf8))
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        let snapshot = try await client.fetchCatalogSnapshot(sourceID: "src")
        #expect(snapshot.clearedByVolumeID == ["src:work:u1": "c-u1"])

        let hydrated = try #require(try await client.fetchSeriesVolumes(sourceID: "src", remoteSeriesID: 7))
        #expect(hydrated.clearedByVolumeID == ["src:work:m1": "c-m1"])
    }

    @Test func testWorkCardDecodesPlace() throws {
        let present = Data(#"{"id":10,"slug":"v1","title":"V1","volume":3,"volume_end":null,"aligned":false,"pages":48,"opens":"raw","unread":false,"finished":false,"editions":[],"place":{"page":19,"percent":40}}"#.utf8)
        #expect(try JSONDecoder().decode(TaiyakuWorkCardDTO.self, from: present).place == ServerPlace(page: 19, percent: 40))

        let absent = Data(#"{"id":10,"slug":"v1","title":"V1","aligned":false,"pages":48,"opens":"raw","unread":false,"finished":false,"editions":[]}"#.utf8)
        #expect(try JSONDecoder().decode(TaiyakuWorkCardDTO.self, from: absent).place == nil)
    }

    @Test func testCatalogAndSeriesVolumesCarryTheServersPlaceAndVolumeEnd() async throws {
        let gridJSON = """
        {
          "series": [{"id":7,"title":"S","works":2,"editions":2,"aligned":0,"added":1,"unread":0,"finished":0}],
          "unfiled": [
            {"id":101,"slug":"u1","title":"U1","volume":1,"volume_end":3,"aligned":false,"pages":48,"opens":"raw","unread":false,"finished":false,"editions":[],"place":{"page":19,"percent":40}}
          ]
        }
        """
        let detailJSON = """
        {
          "series": {"id":7,"title":"S","works":2,"editions":2,"aligned":0,"added":1,"unread":0,"finished":0},
          "works": [
            {"id":201,"slug":"m1","title":"M1","volume":4,"volume_end":5.5,"aligned":false,"pages":48,"opens":"raw","unread":false,"finished":false,"editions":[],"place":{"page":7,"percent":62}},
            {"id":202,"slug":"m2","title":"M2","volume":6,"volume_end":null,"aligned":false,"pages":48,"opens":"raw","unread":false,"finished":false,"editions":[]}
          ]
        }
        """
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let headers = ["Content-Type": "application/json"]
            switch url.path {
            case "/api/library/status":
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, Data(#"{"libraries":[],"restricted":false}"#.utf8))
            case "/api/library/series":
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, Data(gridJSON.utf8))
            case "/api/library/series/7":
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, Data(detailJSON.utf8))
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        let snapshot = try await client.fetchCatalogSnapshot(sourceID: "src")
        let unfiled = try #require(snapshot.volumes.first { $0.id == "src:work:u1" })
        #expect(unfiled.serverPlace == ServerPlace(page: 19, percent: 40))
        #expect(unfiled.volumeEnd == 3)

        let hydrated = try #require(try await client.fetchSeriesVolumes(sourceID: "src", remoteSeriesID: 7))
        let placed = try #require(hydrated.volumes.first { $0.id == "src:work:m1" })
        #expect(placed.serverPlace == ServerPlace(page: 7, percent: 62))
        #expect(placed.volumeEnd == 5.5)
        let unplaced = try #require(hydrated.volumes.first { $0.id == "src:work:m2" })
        #expect(unplaced.serverReadState == .inProgress)
        #expect(unplaced.serverPlace == nil)
        #expect(unplaced.volumeEnd == nil)
    }

    @Test func testProgressPayloadWithAnchorOverrideResolvesRenumberedSlot() throws {
        let initialEdition = TaiyakuSidecarEdition(
            label: "Raw",
            members: [
                TaiyakuMember(path: "ch2.cbz", sha256: "ch2-sha", pages: 10),
            ]
        )
        let capturedMid = try #require(initialEdition.memberPage(forSlot: 5, reading: .rtl))
        let capturedEnd = try #require(initialEdition.memberPage(forSlot: 9, reading: .rtl))

        // Server inserts a 10-page chapter 1 before chapter 2 and appends chapter 3 after.
        let renumberedDetail = TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Test", reading: .rtl),
            editions: [
                "raw": TaiyakuSidecarEdition(
                    label: "Raw",
                    members: [
                        TaiyakuMember(path: "ch1.cbz", sha256: "ch1-sha", pages: 10),
                        TaiyakuMember(path: "ch2.cbz", sha256: "ch2-sha", pages: 10),
                        TaiyakuMember(path: "ch3.cbz", sha256: "ch3-sha", pages: 8),
                    ]
                ),
            ],
            hub: "raw"
        )

        let midPayload = try #require(
            renumberedDetail.progressPayload(
                editionKey: "raw",
                pageIndex: 5,
                isCompleted: false,
                anchorOverride: capturedMid,
                save: "p1",
                knew: ["raw": ["w1"]]
            )
        )
        #expect(midPayload.slot == 15)
        #expect(midPayload.at == capturedMid)
        #expect(midPayload.end == nil)
        #expect(midPayload.save == "p1")
        #expect(midPayload.knew == ["raw": ["w1"]])

        let endPayload = try #require(
            renumberedDetail.progressPayload(
                editionKey: "raw",
                pageIndex: 9,
                isCompleted: true,
                anchorOverride: capturedEnd,
                save: "p2",
                knew: nil
            )
        )
        #expect(endPayload.slot == 19)
        #expect(endPayload.at == capturedEnd)
        #expect(endPayload.end == TaiyakuEndObservationDTO(kind: "comic", at: capturedEnd))
        #expect(endPayload.save == "p2")
        #expect(endPayload.knew == nil)
    }

    @Test func testProgressPayloadFallbackSlotOmitsStaleAnchorOverride() throws {
        let initialEdition = TaiyakuSidecarEdition(
            label: "Raw",
            members: [
                TaiyakuMember(path: "ch1.cbz", sha256: "ch1-old", pages: 10),
                TaiyakuMember(path: "ch2.cbz", sha256: "ch2-old", pages: 10),
            ]
        )
        let capturedMid = try #require(initialEdition.memberPage(forSlot: 14, reading: .rtl))
        let capturedEnd = try #require(initialEdition.memberPage(forSlot: 19, reading: .rtl))

        // Server repacks chapter 2 with a new digest so the stored anchor no longer resolves.
        let repackedDetail = TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Test", reading: .rtl),
            editions: [
                "raw": TaiyakuSidecarEdition(
                    label: "Raw",
                    members: [
                        TaiyakuMember(path: "ch1.cbz", sha256: "ch1-old", pages: 10),
                        TaiyakuMember(path: "ch2.cbz", sha256: "ch2-new", pages: 10),
                    ]
                ),
            ],
            hub: "raw"
        )

        let midPayload = try #require(
            repackedDetail.progressPayload(
                editionKey: "raw",
                pageIndex: 14,
                isCompleted: false,
                anchorOverride: capturedMid,
                save: "p1",
                knew: ["raw": ["w1"]]
            )
        )
        let expectedMid = TaiyakuMemberPageDTO(sha256: "ch2-new", nth: 0, page: 4, half: nil)
        #expect(midPayload.slot == 14)
        #expect(midPayload.at == expectedMid)
        #expect(midPayload.end == nil)

        let endPayload = try #require(
            repackedDetail.progressPayload(
                editionKey: "raw",
                pageIndex: 19,
                isCompleted: true,
                anchorOverride: capturedEnd,
                save: "p2",
                knew: nil
            )
        )
        let expectedEnd = TaiyakuMemberPageDTO(sha256: "ch2-new", nth: 0, page: 9, half: nil)
        #expect(endPayload.slot == 19)
        #expect(endPayload.at == expectedEnd)
        #expect(endPayload.end == TaiyakuEndObservationDTO(kind: "comic", at: expectedEnd))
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

    /// The server fits a page inside `w` on its long edge, which leaves 147 of a strip's 800 pixels across.
    @Test(.timeLimit(.minutes(1)))
    func theOriginalOfAPageIsAskedForWithoutASize() async throws {
        let requests = LockedBox<[String]>([])
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            requests.withLock { $0.append(url.lastPathComponent + (url.query.map { "?\($0)" } ?? "")) }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data((url.query == nil ? "original" : "fitted").utf8))
        }
        defer { cleanup() }
        let provider = TaiyakuRemotePageProvider(
            client: TaiyakuClient(baseURL: URL(string: "https://\(host)/")!, credentials: nil, session: session),
            work: "tower",
            edition: "raw",
            pageCount: 3,
            longEdge: 2200
        )

        #expect(provider.fittedLongEdge == 2200)
        #expect(try await provider.pageData(at: 1) == Data("fitted".utf8))
        #expect(try await provider.originalPageData(at: 1) == Data("original".utf8))
        #expect(requests.get() == ["1?w=2200", "1"])
        await #expect(throws: TaiyakuAPIError.self) { try await provider.originalPageData(at: 3) }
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
        // The address can hold a password.
        #expect(!invalidURL.localizedDescription.contains("bad://host"))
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
        // 1. Fast grid-only path (/api/library/series) with both filed series and unfiled works.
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
            if url.path == "/api/library/status" {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            Issue.record("Unexpected path: \(url.path)")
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
        #expect(midLocator.blockIndex == 73)
        #expect(abs(midLocator.bookProgress - (73.0 / 199.0)) < 1e-9)

        let shortCompleted = fetched[1]
        #expect(shortCompleted.editionKey == "short")
        #expect(shortCompleted.pageIndex == 0)
        #expect(shortCompleted.totalPages == 1)
        #expect(shortCompleted.isCompleted == true)
        #expect(shortCompleted.bookLocator == BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.0, blockIndex: 0))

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

    @Test func testConnectPayloadMatchesCrossClientContract() throws {
        struct ConnectPayloadContract: Decodable {
            struct ValidVector: Decodable {
                let origin: String
                let key: String
                let expectedURI: String
                let expectedNormalizedURL: String
            }

            struct InvalidVector: Decodable {
                let raw: String
            }

            let valid: [ValidVector]
            let invalid: [InvalidVector]
        }

        let contract = try loadContract("connect-payload", as: ConnectPayloadContract.self)
        #expect(!contract.valid.isEmpty)
        #expect(!contract.invalid.isEmpty)

        for vector in contract.valid {
            let parsed = try TaiyakuConnectPayload.parse(vector.expectedURI)
            #expect(parsed.serverURL?.absoluteString == vector.expectedNormalizedURL)
            #expect(parsed.apiKey == vector.key)
        }

        for vector in contract.invalid {
            #expect(throws: TaiyakuConnectPayloadError.self) {
                _ = try TaiyakuConnectPayload.parse(vector.raw)
            }
        }
    }

    @Test func testProgressProtocolMatchesCrossClientContract() throws {
        struct ProgressProtocolContract: Decodable {
            struct ExpectedSlot: Decodable {
                let page: Int
                let half: String?
            }

            struct SpreadVector: Decodable {
                let name: String
                let landscape: [Bool]
                let direction: String
                let expectedSlots: [ExpectedSlot]
            }

            struct EpubRevisionVector: Decodable {
                let sha256: String
                let pages: Int
                let expected: String
            }

            let spreadSlots: [SpreadVector]
            let epubRevisions: [EpubRevisionVector]
        }

        let contract = try loadContract("progress-protocol", as: ProgressProtocolContract.self)
        #expect(!contract.spreadSlots.isEmpty)
        #expect(!contract.epubRevisions.isEmpty)

        for vector in contract.spreadSlots {
            let reading = try #require(
                TaiyakuReadingDirection(rawValue: vector.direction),
                "Unknown reading direction \(vector.direction) in vector \(vector.name)"
            )
            let spreads = vector.landscape.enumerated().compactMap { $0.element ? $0.offset : nil }
            let edition = TaiyakuSidecarEdition(
                label: vector.name,
                members: [TaiyakuMember(path: "vol.cbz", sha256: "abc", pages: vector.landscape.count)],
                spreads: spreads
            )
            let expected = vector.expectedSlots.map { TaiyakuExpandedSlot(page: $0.page, half: $0.half) }
            #expect(edition.expandedSlots(reading: reading) == expected)
        }

        for vector in contract.epubRevisions {
            let edition = TaiyakuSidecarEdition(
                label: "Book",
                members: [TaiyakuMember(path: "book.epub", sha256: vector.sha256, pages: vector.pages)],
                book: true
            )
            #expect(edition.epubRevision == vector.expected)
        }
    }

    @Test func mobileServerAuthContract() async throws {
        struct Row: Decodable {
            let username: String?
            let secret, authorization: String
        }

        let rows = try loadContract("mobile-server-auth", as: [Row].self)
        try #require(!rows.isEmpty, "mobile-server-auth has no rows")
        for row in rows {
            let credentials: TaiyakuCredentials = if let username = row.username {
                .basic(username: username, password: row.secret)
            } else {
                .apiKey(row.secret)
            }
            let authorization = LockedBox<String?>(nil)
            let (session, host, cleanup) = makeMockSession { request in
                authorization.set(request.value(forHTTPHeaderField: "Authorization"))
                let url = try #require(request.url)
                let response = try #require(HTTPURLResponse(
                    url: url,
                    statusCode: 204,
                    httpVersion: nil,
                    headerFields: nil
                ))
                return (response, Data())
            }
            defer { cleanup() }
            let client = TaiyakuClient(
                baseURL: URL(string: "https://\(host)")!,
                credentials: credentials,
                session: session
            )
            _ = try await client.fetchProgress(work: "example")
            #expect(authorization.get() == row.authorization, "Basic auth for \(row.username ?? "an API key")")
        }
    }

    @Test func mobileEditionSwitchContract() throws {
        enum Match: String, Decodable {
            case exact, gap, unaligned
        }
        struct Switch: Decodable {
            let from, to: String
            let match: Match
            let page, target: Int
        }
        struct Case: Decodable {
            let detail: TaiyakuWorkDetail
            let switches: [Switch]
        }
        struct Contract: Decodable { let cases: [Case] }

        let contract = try loadContract("mobile-edition-switch", as: Contract.self)
        try #require(!contract.cases.isEmpty, "mobile-edition-switch has no cases")
        for item in contract.cases {
            try #require(!item.switches.isEmpty, "\(item.detail.work.title) has no switches")
            for step in item.switches {
                let description = "\(item.detail.work.title): \(step.from)[\(step.page)] → \(step.to)"
                let source = try #require(item.detail.editions[step.from], "Unknown source edition: \(description)")
                let destination = try #require(item.detail.editions[step.to], "Unknown target edition: \(description)")
                try #require(step.page >= 0 && step.page < source.totalPages, "Source page out of bounds: \(description)")
                try #require(step.target >= 0 && step.target < destination.totalPages, "Target page out of bounds: \(description)")
                let match = EditionMapper.correspondence(
                    fromEdition: step.from, pageIndex: step.page,
                    toEdition: step.to, detail: item.detail
                )
                let expected: EditionPageCorrespondence = switch step.match {
                case .exact: .aligned(pageIndex: step.target)
                case .gap: .gap
                case .unaligned: .unaligned
                }
                #expect(match == expected, "Correspondence: \(description)")
                let page = EditionMapper.targetPage(
                    fromEdition: step.from, pageIndex: step.page,
                    toEdition: step.to, detail: item.detail
                )
                #expect(page == step.target, "Switch target: \(description)")
            }
        }
    }

    // MARK: - Helpers

    private func loadContract<T: Decodable>(
        _ name: String,
        as type: T.Type,
        filePath: StaticString = #filePath
    ) throws -> T {
        var cursor = URL(fileURLWithPath: "\(filePath)").deletingLastPathComponent()
        var foundURL: URL?
        for _ in 0..<12 {
            let candidate = cursor.appendingPathComponent("docs/contracts/\(name).json")
            if FileManager.default.fileExists(atPath: candidate.path) {
                foundURL = candidate
                break
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path {
                break
            }
            cursor = parent
        }
        let contractURL = try #require(
            foundURL,
            "Missing cross-client contract file docs/contracts/\(name).json"
        )
        let data = try Data(contentsOf: contractURL)
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// `concurrent` runs the handler off the loading thread, so that requests sent at once are answered
    /// at once.
    private func makeMockSession(
        concurrent: Bool = false,
        handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    ) -> (URLSession, String, () -> Void) {
        let host = "mock-\(UUID().uuidString.lowercased()).taiyaku.test"
        MockURLProtocol.register(host: host, concurrent: concurrent, handler: handler)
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

    @Test func testSeriesAndWorkCardsDecodeOptionalFinishedAndMapUnfinishedCounts() async throws {
        let newServerGlobalGrid = """
        {
          "series": [
            {
              "id": 10,
              "title": "Main Series",
              "works": 10,
              "editions": 2,
              "aligned": 1,
              "added": 100,
              "unread": 4,
              "finished": 3
            },
            {
              "id": 11,
              "title": "Clamped Series",
              "works": 2,
              "editions": 1,
              "aligned": 0,
              "added": 99,
              "unread": 0,
              "finished": 5
            }
          ],
          "unfiled": [
            {
              "id": 101,
              "slug": "unfiled-finished",
              "title": "Unfiled Finished",
              "aligned": false,
              "pages": 120,
              "opens": "raw",
              "unread": false,
              "finished": true,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 120, "missing": 0 }]
            },
            {
              "id": 102,
              "slug": "unfiled-progress",
              "title": "Unfiled Progress",
              "aligned": false,
              "pages": 120,
              "opens": "raw",
              "unread": false,
              "finished": false,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 120, "missing": 0 }]
            },
            {
              "id": 103,
              "slug": "unfiled-unread",
              "title": "Unfiled Unread",
              "aligned": false,
              "pages": 120,
              "opens": "raw",
              "unread": true,
              "finished": false,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 120, "missing": 0 }]
            }
          ]
        }
        """

        let newServerLib1Grid = """
        {
          "series": [
            {
              "id": 10,
              "title": "Main Series",
              "works": 10,
              "editions": 2,
              "aligned": 1,
              "added": 100,
              "unread": 4,
              "finished": 3
            },
            {
              "id": 12,
              "title": "Lib-Only Series",
              "works": 6,
              "editions": 1,
              "aligned": 0,
              "added": 98,
              "unread": 1,
              "finished": 2
            }
          ],
          "unfiled": [
            {
              "id": 101,
              "slug": "unfiled-finished",
              "title": "Unfiled Finished",
              "aligned": false,
              "pages": 120,
              "opens": "raw",
              "unread": false,
              "finished": true,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 120, "missing": 0 }]
            },
            {
              "id": 104,
              "slug": "lib-only-progress",
              "title": "Lib Only Progress",
              "aligned": false,
              "pages": 90,
              "opens": "raw",
              "unread": false,
              "finished": false,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 90, "missing": 0 }]
            }
          ]
        }
        """

        let newServerSeriesDetail = """
        {
          "series": {
            "id": 10,
            "title": "Main Series",
            "works": 10,
            "editions": 2,
            "aligned": 1,
            "added": 100,
            "unread": 4,
            "finished": 3
          },
          "works": [
            {
              "id": 201,
              "slug": "main-1",
              "title": "Main 1",
              "volume": 1,
              "aligned": false,
              "pages": 100,
              "opens": "raw",
              "unread": false,
              "finished": true,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 100, "missing": 0 }]
            },
            {
              "id": 202,
              "slug": "main-2",
              "title": "Main 2",
              "volume": 2,
              "aligned": false,
              "pages": 100,
              "opens": "raw",
              "unread": false,
              "finished": false,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 100, "missing": 0 }]
            },
            {
              "id": 203,
              "slug": "main-3",
              "title": "Main 3",
              "volume": 3,
              "aligned": false,
              "pages": 100,
              "opens": "raw",
              "unread": true,
              "finished": false,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 100, "missing": 0 }]
            }
          ]
        }
        """

        let oldServerGlobalGrid = """
        {
          "series": [
            {
              "id": 30,
              "title": "Legacy Series",
              "works": 8,
              "editions": 1,
              "aligned": 0,
              "added": 50,
              "unread": 5
            }
          ],
          "unfiled": [
            {
              "id": 301,
              "slug": "legacy-started",
              "title": "Legacy Started",
              "aligned": false,
              "pages": 80,
              "opens": "raw",
              "unread": false,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 80, "missing": 0 }]
            },
            {
              "id": 302,
              "slug": "legacy-unread",
              "title": "Legacy Unread",
              "aligned": false,
              "pages": 80,
              "opens": "raw",
              "unread": true,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 80, "missing": 0 }]
            }
          ]
        }
        """

        let useLegacy = LockedBox(false)
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let jsonHeaders = ["Content-Type": "application/json"]
            if url.path == "/api/library/status" {
                let body = useLegacy.get()
                    ? #"{"libraries":[],"restricted":false}"#
                    : #"{"libraries":[{"id":1,"name":"Manga","scanned":true}],"restricted":false}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: jsonHeaders)!, Data(body.utf8))
            }
            if url.path == "/api/library/series" {
                if useLegacy.get() {
                    return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: jsonHeaders)!, Data(oldServerGlobalGrid.utf8))
                }
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                if query?.first(where: { $0.name == "library" })?.value == "1" {
                    return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: jsonHeaders)!, Data(newServerLib1Grid.utf8))
                }
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: jsonHeaders)!, Data(newServerGlobalGrid.utf8))
            }
            if url.path == "/api/library/series/10" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: jsonHeaders)!, Data(newServerSeriesDetail.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        let snapshot = try await client.fetchCatalogSnapshot(sourceID: "src-new")

        let seriesByID = Dictionary(uniqueKeysWithValues: snapshot.series.map { ($0.id, $0) })
        let volumesByID = Dictionary(uniqueKeysWithValues: snapshot.volumes.map { ($0.id, $0) })
        let membershipBySeriesID = Dictionary(uniqueKeysWithValues: snapshot.librarySeries.map { ($0.seriesID, $0) })

        #expect(seriesByID["src-new:series:10"]?.unreadCount == 7)
        #expect(membershipBySeriesID["src-new:series:10"]?.unreadCount == 7)
        #expect(seriesByID["src-new:series:11"]?.unreadCount == 0)
        #expect(seriesByID["src-new:series:12"]?.unreadCount == 4)
        #expect(membershipBySeriesID["src-new:series:12"]?.unreadCount == 4)

        #expect(seriesByID["src-new:unfiled:unfiled-finished"]?.unreadCount == 0)
        #expect(membershipBySeriesID["src-new:unfiled:unfiled-finished"]?.unreadCount == 0)
        #expect(volumesByID["src-new:work:unfiled-finished"]?.remoteWorkID == 101)
        #expect(volumesByID["src-new:work:unfiled-finished"]?.serverReadState == .finished)

        #expect(seriesByID["src-new:unfiled:unfiled-progress"]?.unreadCount == 1)
        #expect(volumesByID["src-new:work:unfiled-progress"]?.remoteWorkID == 102)
        #expect(volumesByID["src-new:work:unfiled-progress"]?.serverReadState == .inProgress)

        #expect(seriesByID["src-new:unfiled:unfiled-unread"]?.unreadCount == 1)
        #expect(volumesByID["src-new:work:unfiled-unread"]?.remoteWorkID == 103)
        #expect(volumesByID["src-new:work:unfiled-unread"]?.serverReadState == .unread)

        #expect(seriesByID["src-new:unfiled:lib-only-progress"]?.unreadCount == 1)
        #expect(membershipBySeriesID["src-new:unfiled:lib-only-progress"]?.unreadCount == 1)
        #expect(volumesByID["src-new:work:lib-only-progress"]?.remoteWorkID == 104)
        #expect(volumesByID["src-new:work:lib-only-progress"]?.serverReadState == .inProgress)

        let hydrated = try #require(try await client.fetchSeriesVolumes(sourceID: "src-new", remoteSeriesID: 10))
        #expect(hydrated.series.unreadCount == 7)
        let detailVolumesByID = Dictionary(uniqueKeysWithValues: hydrated.volumes.map { ($0.id, $0) })
        #expect(detailVolumesByID["src-new:work:main-1"]?.remoteWorkID == 201)
        #expect(detailVolumesByID["src-new:work:main-1"]?.serverReadState == .finished)
        #expect(detailVolumesByID["src-new:work:main-2"]?.remoteWorkID == 202)
        #expect(detailVolumesByID["src-new:work:main-2"]?.serverReadState == .inProgress)
        #expect(detailVolumesByID["src-new:work:main-3"]?.remoteWorkID == 203)
        #expect(detailVolumesByID["src-new:work:main-3"]?.serverReadState == .unread)

        // Old server without `finished` decodes cleanly and preserves legacy fallback.
        useLegacy.set(true)
        let legacyGridDTO = try JSONDecoder().decode(TaiyakuLibraryGridDTO.self, from: Data(oldServerGlobalGrid.utf8))
        #expect(legacyGridDTO.series.first?.finished == nil)
        #expect(legacyGridDTO.unfiled.first?.finished == nil)

        let legacySnapshot = try await client.fetchCatalogSnapshot(sourceID: "src-old")
        let legacySeriesByID = Dictionary(uniqueKeysWithValues: legacySnapshot.series.map { ($0.id, $0) })
        let legacyVolumesByID = Dictionary(uniqueKeysWithValues: legacySnapshot.volumes.map { ($0.id, $0) })

        #expect(legacySeriesByID["src-old:series:30"]?.unreadCount == 5)
        #expect(legacySeriesByID["src-old:unfiled:legacy-started"]?.unreadCount == 0)
        #expect(legacyVolumesByID["src-old:work:legacy-started"]?.remoteWorkID == 301)
        #expect(legacyVolumesByID["src-old:work:legacy-started"]?.serverReadState == nil)
        #expect(legacySeriesByID["src-old:unfiled:legacy-unread"]?.unreadCount == 1)
        #expect(legacyVolumesByID["src-old:work:legacy-unread"]?.remoteWorkID == 302)
        #expect(legacyVolumesByID["src-old:work:legacy-unread"]?.serverReadState == .unread)
    }

    @Test func testPostLibraryMarksWireContractAndStatusMapping() async throws {
        let nextResponse = LockedBox<(Int, String, Data, [String: String])>((204, "text/plain", Data(), [:]))
        let capturedRequests = LockedBox<[(method: String?, path: String, contentType: String?, auth: String?, body: Data?)]>([])

        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            capturedRequests.withLock {
                $0.append((
                    method: request.httpMethod,
                    path: url.path,
                    contentType: request.value(forHTTPHeaderField: "Content-Type"),
                    auth: request.value(forHTTPHeaderField: "Authorization"),
                    body: self.readBody(from: request)
                ))
            }
            let (status, contentType, body, extraHeaders) = nextResponse.get()
            var headers = extraHeaders
            headers["Content-Type"] = contentType
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: nil,
                headerFields: headers
            )!
            return (response, body)
        }
        defer { cleanup() }

        let client = TaiyakuClient(
            baseURL: URL(string: "https://\(host)")!,
            credentials: .apiKey("tyk_marks_secret"),
            session: session
        )

        // 204 -> .applied(clearID: nil), exact wire keys ["action", "works", "series"] with series: [] and Basic auth.
        nextResponse.set((204, "text/plain", Data(), [:]))
        let applied = try await client.postLibraryMarks(action: .read, works: [42, 99])
        #expect(applied == .applied(clearID: nil))

        let first = try #require(capturedRequests.get().first)
        #expect(first.method == "POST")
        #expect(first.path == "/api/library/marks")
        #expect(first.contentType?.contains("application/json") == true)
        #expect(first.auth?.hasPrefix("Basic ") == true)
        let firstBody = try #require(first.body)
        let firstJSON = try #require(JSONSerialization.jsonObject(with: firstBody) as? [String: Any])
        #expect(Set(firstJSON.keys) == ["action", "works", "series"])
        #expect(firstJSON["action"] as? String == "read")
        #expect((firstJSON["works"] as? [NSNumber])?.map(\.int64Value) == [42, 99])
        #expect((firstJSON["series"] as? [NSNumber])?.map(\.int64Value) == [])

        // Unread action parses valid Taiyaku-Clear header and treats invalid values as nil.
        nextResponse.set((204, "text/plain", Data(), ["Taiyaku-Clear": "c1"]))
        let appliedUnread = try await client.postLibraryMarks(action: .unread, works: [7], series: [3])
        #expect(appliedUnread == .applied(clearID: "c1"))
        let secondBody = try #require(capturedRequests.get().last?.body)
        let secondJSON = try #require(JSONSerialization.jsonObject(with: secondBody) as? [String: Any])
        #expect(secondJSON["action"] as? String == "unread")
        #expect((secondJSON["works"] as? [NSNumber])?.map(\.int64Value) == [7])
        #expect((secondJSON["series"] as? [NSNumber])?.map(\.int64Value) == [3])

        nextResponse.set((204, "text/plain", Data(), ["Taiyaku-Clear": "bad clear!"]))
        #expect(try await client.postLibraryMarks(action: .unread, works: [7]) == .applied(clearID: nil))

        // 404 -> .notSupported
        nextResponse.set((404, "text/plain", Data("Not Found".utf8), [:]))
        #expect(try await client.postLibraryMarks(action: .read, works: [42]) == .notSupported)

        // 409 -> .conflict(body)
        nextResponse.set((409, "text/plain", Data("Selection changed".utf8), [:]))
        #expect(try await client.postLibraryMarks(action: .read, works: [42]) == .conflict("Selection changed"))

        // 400 -> .invalid(body)
        nextResponse.set((400, "text/plain", Data("Invalid selection.".utf8), [:]))
        #expect(try await client.postLibraryMarks(action: .unread, works: []) == .invalid("Invalid selection."))

        // 401 -> .unauthorized
        nextResponse.set((401, "text/plain", Data("Unauthorized".utf8), [:]))
        await #expect(throws: TaiyakuAPIError.unauthorized) {
            try await client.postLibraryMarks(action: .read, works: [42])
        }

        // 500 -> .httpStatus(500, body)
        nextResponse.set((500, "text/plain", Data("boom".utf8), [:]))
        await #expect(throws: TaiyakuAPIError.httpStatus(500, "boom")) {
            try await client.postLibraryMarks(action: .read, works: [42])
        }

        // 200 HTML redirect from a reverse proxy must NOT be treated as applied.
        nextResponse.set((200, "text/html", Data("<html>Sign in</html>".utf8), [:]))
        await #expect(throws: TaiyakuAPIError.invalidResponse) {
            try await client.postLibraryMarks(action: .read, works: [42])
        }
    }

    @Test func testTaiyakuClientMapsAddedOrderAndFinishedCount() async throws {
        let globalGrid = """
        {
          "series": [
            { "id": 10, "title": "Series Ten", "works": 5, "editions": 1, "aligned": 0, "added": 77, "unread": 2, "finished": 2 },
            { "id": 11, "title": "Legacy Series", "works": 4, "editions": 1, "aligned": 0, "added": 12, "unread": 3 }
          ],
          "unfiled": [
            {
              "id": 501,
              "slug": "book-done",
              "title": "Book Done",
              "aligned": false,
              "pages": 100,
              "opens": "raw",
              "unread": false,
              "finished": true,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 100, "missing": 0 }]
            },
            {
              "id": 502,
              "slug": "book-progress",
              "title": "Book Progress",
              "aligned": false,
              "pages": 100,
              "opens": "raw",
              "unread": false,
              "finished": false,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 100, "missing": 0 }]
            },
            {
              "id": 503,
              "slug": "book-legacy",
              "title": "Book Legacy",
              "aligned": false,
              "pages": 100,
              "opens": "raw",
              "unread": true,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 100, "missing": 0 }]
            }
          ]
        }
        """
        let seriesDetail = """
        {
          "series": { "id": 10, "title": "Series Ten", "works": 5, "editions": 1, "aligned": 0, "added": 77, "unread": 2, "finished": 2 },
          "works": []
        }
        """
        let (session, host, cleanup) = makeMockSession { request in
            let url = try #require(request.url)
            let headers = ["Content-Type": "application/json"]
            if url.path == "/api/library/status" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, Data(#"{"libraries":[{"id":1,"name":"Manga","scanned":true}],"restricted":false}"#.utf8))
            }
            if url.path == "/api/library/series" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, Data(globalGrid.utf8))
            }
            if url.path == "/api/library/series/10" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, Data(seriesDetail.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { cleanup() }

        let client = TaiyakuClient(baseURL: URL(string: "https://\(host)")!, session: session)
        let snapshot = try await client.fetchCatalogSnapshot(sourceID: "tyk")
        let seriesByID = Dictionary(uniqueKeysWithValues: snapshot.series.map { ($0.id, $0) })
        let memberBySeriesID = Dictionary(uniqueKeysWithValues: snapshot.librarySeries.map { ($0.seriesID, $0) })

        #expect(seriesByID["tyk:series:10"]?.addedOrder == 77)
        #expect(seriesByID["tyk:series:10"]?.finishedCount == 2)
        #expect(memberBySeriesID["tyk:series:10"]?.addedOrder == 77)
        #expect(memberBySeriesID["tyk:series:10"]?.finishedCount == 2)

        #expect(seriesByID["tyk:series:11"]?.addedOrder == 12)
        #expect(seriesByID["tyk:series:11"]?.finishedCount == nil)
        #expect(memberBySeriesID["tyk:series:11"]?.addedOrder == 12)
        #expect(memberBySeriesID["tyk:series:11"]?.finishedCount == nil)

        #expect(seriesByID["tyk:unfiled:book-done"]?.addedOrder == 501)
        #expect(seriesByID["tyk:unfiled:book-done"]?.finishedCount == 1)
        #expect(memberBySeriesID["tyk:unfiled:book-done"]?.addedOrder == 501)
        #expect(memberBySeriesID["tyk:unfiled:book-done"]?.finishedCount == 1)

        #expect(seriesByID["tyk:unfiled:book-progress"]?.addedOrder == 502)
        #expect(seriesByID["tyk:unfiled:book-progress"]?.finishedCount == 0)
        #expect(memberBySeriesID["tyk:unfiled:book-progress"]?.addedOrder == 502)
        #expect(memberBySeriesID["tyk:unfiled:book-progress"]?.finishedCount == 0)

        #expect(seriesByID["tyk:unfiled:book-legacy"]?.addedOrder == 503)
        #expect(seriesByID["tyk:unfiled:book-legacy"]?.finishedCount == nil)
        #expect(memberBySeriesID["tyk:unfiled:book-legacy"]?.addedOrder == 503)
        #expect(memberBySeriesID["tyk:unfiled:book-legacy"]?.finishedCount == nil)

        let detail = try #require(try await client.fetchSeriesVolumes(sourceID: "tyk", remoteSeriesID: 10))
        #expect(detail.series.addedOrder == 77)
        #expect(detail.series.finishedCount == 2)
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

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static nonisolated(unsafe) var handlers: [String: Handler] = [:]
    private static nonisolated(unsafe) var concurrentHosts: Set<String> = []

    static func register(host: String, concurrent: Bool = false, handler: @escaping Handler) {
        lock.lock()
        defer { lock.unlock() }
        handlers[host] = handler
        if concurrent {
            concurrentHosts.insert(host)
        }
    }

    static func unregister(host: String) {
        lock.lock()
        defer { lock.unlock() }
        handlers.removeValue(forKey: host)
        concurrentHosts.remove(host)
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
        guard Self.lock.withLock({ Self.concurrentHosts.contains(host) }) else {
            deliver(Result { try handler(request) })
            return
        }
        // The handler runs elsewhere, so that handlers overlap, and the client is answered on this
        // thread, as `URLProtocol` requires.
        nonisolated(unsafe) let loop: CFRunLoop = CFRunLoopGetCurrent()
        let mode: CFRunLoopMode = CFRunLoopCopyCurrentMode(loop) ?? CFRunLoopMode.defaultMode
        DispatchQueue.global().async { [self] in
            let outcome = Result { try handler(request) }
            CFRunLoopPerformBlock(loop, mode.rawValue) { self.deliver(outcome) }
            CFRunLoopWakeUp(loop)
        }
    }

    private func deliver(_ outcome: Result<(HTTPURLResponse, Data), any Error>) {
        do {
            let (response, data) = try outcome.get()
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
