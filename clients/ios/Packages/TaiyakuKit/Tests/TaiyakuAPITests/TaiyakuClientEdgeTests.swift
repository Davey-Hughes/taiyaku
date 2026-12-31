import Foundation
import TestSupport
import Testing
@testable import CoreModels
@testable import TaiyakuAPI

extension StubServer {
    /// A client that has the server at its address "/base/".
    var client: TaiyakuClient {
        TaiyakuClient(baseURL: url("/base/"), credentials: .apiKey("tyk_test"), session: session)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct TaiyakuClientEdgeTests {
    @Test func aClientWithoutASessionOfItsOwnKeepsToItsTimeLimit() throws {
        let address = try #require(URL(string: "https://server.example"))
        let client = TaiyakuClient(baseURL: address, metadataTimeout: 7)
        #expect(client.metadataRequest(for: address).timeoutInterval == 7)
    }

    @Test func anEmptyAnswerAboutAWorkMeansThatItHasNoPlace() async throws {
        let server = StubServer(["/base/api/works/w/progress": .init()])
        defer { server.stop() }
        #expect(try await server.client.fetchProgressState(work: "w") == TaiyakuProgressState(positions: []))
    }

    @Test func aPictureThatComesWithoutContentIsAnError() async throws {
        let server = StubServer(["/base/api/works/w/en/book/images/0": .init(status: 204)])
        defer { server.stop() }
        await #expect(throws: TaiyakuAPIError.invalidResponse) {
            try await server.client.fetchBookImageData(work: "w", edition: "en", index: 0)
        }
    }

    @Test func anAnswerWithoutAStatusIsAnError() async throws {
        let server = StubServer(["/base/api/works/w/progress": .init(body: "{}", isHTTP: false)])
        defer { server.stop() }
        await #expect(throws: TaiyakuAPIError.invalidResponse) {
            try await server.client.fetchProgressState(work: "w")
        }
    }

    @Test func aPageThatIsNoPictureHasNoSize() async throws {
        let server = StubServer(["/base/api/works/w/en/pages/0": .init(body: "Not a picture")])
        defer { server.stop() }
        let provider = TaiyakuRemotePageProvider(client: server.client, work: "w", edition: "en", pageCount: 1)
        #expect(try await provider.pageData(at: 0) == Data("Not a picture".utf8))
        #expect(try await provider.pageDimensions(at: 0) == nil)
    }

    @Test(arguments: [-1, 3])
    func aThumbnailOutsideTheEditionIsRefused(index: Int) async throws {
        let server = StubServer([:])
        defer { server.stop() }
        let provider = TaiyakuRemotePageProvider(client: server.client, work: "w", edition: "en", pageCount: 3)
        await #expect(throws: TaiyakuAPIError.pageOutOfBounds(index: index, pageCount: 3)) {
            try await provider.thumbnailData(at: index)
        }
    }

    @Test func aTimeWithPartsOfASecondIsRead() throws {
        let time = try #require(TaiyakuClient.parseServerDate("2026-12-01T10:00:00.250Z"))
        let second = try #require(TaiyakuClient.parseServerDate("2026-12-01 10:00:00"))
        #expect(abs(time.timeIntervalSince(second) - 0.25) < 0.001)
    }

    // MARK: - The works to go on with

    /// Cards of the server's list, each with these fields beside those that every card has.
    private func home(_ cards: String...) -> StubServer {
        let works = cards.enumerated().map { index, fields in
            """
            {"id":\(index + 1),"slug":"w\(index + 1)","title":"W","aligned":false,"pages":1,"opens":"raw","editions":[],\(fields)}
            """
        }
        return StubServer([
            "/base/api/library/home": .init(
                body: #"{"continuing":[\#(works.joined(separator: ","))],"added":[],"read":[]}"#
            ),
        ])
    }

    @Test func theContinueListIsReadCardByCard() async throws {
        let server = home(
            """
            "unread":false,"finished":false,"place":{"page":19,"percent":40},"series_id":7,"continued_at":"2026-12-30T17:20:11Z"
            """,
            #""unread":true,"finished":false,"series_id":7,"continued_at":"2026-12-30T17:20:10Z""#,
            #""unread":false,"finished":false,"series_id":null,"continued_at":null"#
        )
        defer { server.stop() }
        let date = Date(timeIntervalSince1970: 1_798_651_211)
        #expect(try await server.client.fetchContinueList(sourceID: "src") == [
            ServerContinueCard(
                volumeID: "src:work:w1", seriesID: "src:series:7", date: date, isUpNext: false,
                place: ServerPlace(page: 19, percent: 40)
            ),
            ServerContinueCard(
                volumeID: "src:work:w2", seriesID: "src:series:7", date: date.addingTimeInterval(-1), isUpNext: true,
                place: nil
            ),
            // A list tells by its length whether it was cut off, so a card without a date is kept.
            ServerContinueCard(volumeID: "src:work:w3", seriesID: nil, date: .distantPast, isUpNext: false, place: nil),
        ])
        #expect(server.requests.map { $0.url?.query } == [nil])
    }

    @Test func aServerWithoutDatesGivesNoContinueList() async throws {
        let servers = [StubServer([:]), home(), home(#""unread":true"#, #""unread":true,"series_id":7,"continued_at":null"#)]
        defer { servers.forEach { $0.stop() } }
        for server in servers {
            #expect(try await server.client.fetchContinueList(sourceID: "src") == nil)
            #expect(server.requestedPaths == ["/base/api/library/home"])
        }
    }

    @Test func aContinueListThatFailsIsAnError() async throws {
        let server = StubServer(["/base/api/library/home": .init(status: 500)])
        defer { server.stop() }
        await #expect(throws: TaiyakuAPIError.httpStatus(500, "")) {
            try await server.client.fetchContinueList(sourceID: "src")
        }
    }

    // MARK: - A server that lists works alone

    private func works(_ json: String) -> [String: StubServer.Answer] {
        ["/base/api/works": .init(body: json)]
    }

    @Test(arguments: [
        ("/covers/1.jpg?v=2", "/base/covers/1.jpg?v=2"),
        ("/base/covers/1.jpg", "/base/covers/1.jpg"),
        // Holds for an address of the server that ends in a slash, as "/base/" does.
        ("covers/1.jpg", "/base/covers/1.jpg"),
        ("https://covers.example/1.jpg", nil),
    ] as [(String, String?)])
    func aCoverIsLookedForBelowTheAddressOfTheServer(cover: String, path: String?) async throws {
        let server = StubServer(works(#"[{"slug":"a","title":"A","editions":["en"],"cover":"\#(cover)"}]"#))
        defer { server.stop() }
        let catalog = try await server.client.fetchCatalogSnapshot(sourceID: "s")
        #expect(catalog.volumes.map(\.coverURL) == [path.map(server.url) ?? URL(string: cover)])
    }

    @Test func aSeriesTakesTheCoverOfItsFirstWorkThatHasOne() async throws {
        let server = StubServer(works("""
        [{"slug":"a1","title":"A 1","series":"A","editions":["en"]},
         {"slug":"a2","title":"A 2","series":"A","editions":["en"],"cover":"/2.jpg"},
         {"slug":"a3","title":"A 3","series":"A","editions":["en"],"cover":"/3.jpg"}]
        """))
        defer { server.stop() }
        let catalog = try await server.client.fetchCatalogSnapshot(sourceID: "s")
        #expect(catalog.series.map(\.coverURL) == [server.url("/base/2.jpg")])
        #expect(catalog.series.map(\.volumeCount) == [3])
    }
}
