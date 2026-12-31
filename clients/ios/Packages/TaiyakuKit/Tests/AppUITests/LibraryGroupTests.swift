import Foundation
import Testing
@testable import AppUI
import CoreModels
import GRDB
import Storage
import TaiyakuAPI

#if canImport(UIKit)
import SwiftUI
import TestSupport
import UIKit
#endif

/// A server whose account reads one of the contract's arrangements. Its libraries hold nothing.
private final class ArrangedServer: Sendable {
    let host = "arranged-\(UUID().uuidString.lowercased()).local"

    var url: URL { URL(string: "https://\(host)")! }

    init(_ read: ArrangementContract.Read, in contract: ArrangementContract) throws {
        let names = Dictionary(uniqueKeysWithValues: contract.libraries.map { ($0.id, $0.name) })
        let libraries = try read.expect.libraries.map { id -> String in
            let name = try #require(names[id])
            return #"{ "id": \#(id), "name": "\#(name)", "scanned": true }"#
        }.joined(separator: ", ")
        let arrangement = String(decoding: try JSONEncoder().encode(read.expect.items), as: UTF8.self)
        let status = #"{ "libraries": [\#(libraries)], "restricted": false, "arrangement": \#(arrangement) }"#
        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            let body: String? = switch url.path {
            case "/api/me": #"{ "user_id": 7 }"#
            case "/api/library/status": status
            case "/api/library/series": #"{ "series": [], "unfiled": [] }"#
            default: nil
            }
            let response = HTTPURLResponse(
                url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil
            )!
            return (response, Data((body ?? "").utf8))
        }
    }

    deinit {
        AppUITestURLProtocol.unregister(host: host)
    }
}

/// A server with two libraries and one group, whose account follows the credential it is sent.
private final class GroupServer: Sendable {
    let host = "groups-\(UUID().uuidString.lowercased()).local"
    /// `false` answers as a server too old to have an arrangement.
    let sendsArrangement = AppUITestBox(true)
    /// `false` lists the libraries without ever saying whose they are.
    let namesAccount = AppUITestBox(true)

    var url: URL { URL(string: "https://\(host)")! }

    init() {
        let sendsArrangement = sendsArrangement
        let namesAccount = namesAccount
        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            let isSecond = Self.isSecondAccount(request)
            func answer(_ body: String, code: Int = 200) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            switch url.path {
            case "/api/me":
                guard namesAccount.get() else { return answer("", code: 500) }
                return answer(#"{ "user_id": \#(isSecond ? 8 : 7) }"#)
            case "/api/library/status":
                let name = isSecond ? "Ebooks" : "Manga"
                let arrangement = sendsArrangement.get()
                    ? #", "arrangement": [{ "kind": "group", "id": 1, "name": "\#(name)", "libraries": [11] }, { "kind": "library", "id": 12 }]"#
                    : ""
                return answer("""
                {
                  "libraries": [
                    { "id": 11, "name": "Volumes", "scanned": true },
                    { "id": 12, "name": "Raw", "scanned": true }
                  ],
                  "restricted": false\(arrangement)
                }
                """)
            case "/api/library/series":
                return answer("""
                {
                  "series": [],
                  "unfiled": [{
                    "id": 5, "slug": "book", "title": "Book", "aligned": false, "pages": 12,
                    "opens": "raw", "unread": true,
                    "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 12, "missing": 0 }]
                  }]
                }
                """)
            default:
                // Neither progress nor a mark is ever accepted, so what is read here stays unsent.
                let isReading = url.path == "/api/library/marks" || url.path.hasPrefix("/api/works/")
                return answer("", code: isReading ? 500 : 404)
            }
        }
    }

    /// The second account signs in with the key `key-b` or as the user `other`. A key is sent
    /// as the password of a user without a name.
    private static func isSecondAccount(_ request: URLRequest) -> Bool {
        let header = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let pair = Data(base64Encoded: String(header.dropFirst("Basic ".count)))
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
        return pair == ":key-b" || pair.hasPrefix("other:")
    }

    deinit {
        AppUITestURLProtocol.unregister(host: host)
    }
}

/// A server whose Manga group holds Volumes, Raw and comics. Volumes and Raw share a series and one
/// of its volumes. Literature, outside the group, has one of Raw's and one of its own, and comics none.
private final class MangaGroupServer: Sendable {
    struct State: Sendable {
        /// `nil` once the group is deleted.
        var groupLibraries: [Int]? = [11, 12, 15]
        var failingLibrary: Int?
        /// Libraries that no longer hold the series, though the last refresh listed it there.
        var goneLibraries: Set<Int> = []
        /// Answers for the series' page as if nothing were finished yet.
        var libraryBehind: Int?
        var finishedVolumes: Set<Int> = []
        var clears: [Int: String] = [:]
        /// Volumes Raw has gained.
        var addedToRaw: Set<Int> = []
        /// A second group, which the server arranges beside the first.
        var otherGroupLibraries: [Int]?
        /// Libraries holding nothing, listed beside the others.
        var emptyLibraries: [Int] = []
        var pageRequestsInFlight = 0
        var mostPageRequestsInFlight = 0
        var markRequests = 0
        /// The server refuses every mark otherwise.
        var takesMarks = false
        /// Runs before a mark is answered.
        var beforeMarkAnswer: (@Sendable () -> Void)?
        /// Runs once the answer for the series' page is settled, so what it waits for is missing from the answer.
        var afterPageRead: (@Sendable () -> Void)?
        /// The query of each request for the series' page, `nil` for one narrowed to nothing.
        var pageQueries: [String?] = []
        var searchQueries: [String] = []
    }

    static let volumesByLibrary: [Int: Set<Int>] = [11: [1, 2], 12: [2, 3], 13: [3, 4], 15: []]

    let host = "manga-group-\(UUID().uuidString.lowercased()).local"
    let state = AppUITestBox(State())

    var url: URL { URL(string: "https://\(host)")! }

    init() {
        let state = state
        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            func answer(_ body: String, code: Int = 200) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            var now = state.get()
            switch url.path {
            case "/api/library/status":
                let group = now.groupLibraries.map {
                    #"{ "kind": "group", "id": 7, "name": "Manga", "libraries": \#($0) }, "#
                } ?? ""
                let other = now.otherGroupLibraries.map {
                    #"{ "kind": "group", "id": 8, "name": "Literature", "libraries": \#($0) }, "#
                } ?? ""
                let empty = now.emptyLibraries.map { #", { "id": \#($0), "name": "Empty \#($0)", "scanned": true }"# }
                    .joined()
                let grouped = (now.groupLibraries ?? []) + (now.otherGroupLibraries ?? [])
                let loose = (Self.volumesByLibrary.keys + now.emptyLibraries).sorted()
                    .filter { !grouped.contains($0) }
                    .map { #"{ "kind": "library", "id": \#($0) }"# }
                return answer("""
                {
                  "libraries": [
                    { "id": 11, "name": "Volumes", "scanned": true },
                    { "id": 12, "name": "Raw", "scanned": true },
                    { "id": 13, "name": "Literature", "scanned": true },
                    { "id": 15, "name": "comics", "scanned": true }\(empty)
                  ],
                  "restricted": false,
                  "arrangement": [\(group)\(other)\(loose.joined(separator: ", "))]
                }
                """)
            case "/api/library/series":
                return answer(Self.grid(query: url.query, now))
            case "/api/library/search":
                state.modify { $0.searchQueries.append(url.query ?? "") }
                // Series 20 is a match that this device has never listed in the group.
                return answer(#"{ "series": [\#(Self.card(20, "Shared Poems", [4], now)), \#(Self.card(10, "Shared", [1, 2, 3], now))], "unfiled": [], "searchVersion": 2 }"#)
            case "/api/library/marks":
                state.modify { $0.markRequests += 1 }
                now.beforeMarkAnswer?()
                return answer("", code: now.takesMarks ? 204 : 409)
            case "/api/library/series/10":
                state.modify {
                    $0.pageQueries.append(url.query)
                    $0.pageRequestsInFlight += 1
                    $0.mostPageRequestsInFlight = max($0.mostPageRequestsInFlight, $0.pageRequestsInFlight)
                }
                defer { state.modify { $0.pageRequestsInFlight -= 1 } }
                now.afterPageRead?()
                if !now.emptyLibraries.isEmpty {
                    // Held until six are in flight, and then long enough for any sent beyond them to join.
                    let deadline = Date().addingTimeInterval(10)
                    while state.get().mostPageRequestsInFlight < 6, Date() < deadline {
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                    Thread.sleep(forTimeInterval: 0.3)
                }
                let library = url.query.flatMap { Int($0.replacingOccurrences(of: "library=", with: "")) }
                if let library, library == now.failingLibrary {
                    // The other libraries have answered by then, so what they said is there to be stored.
                    Thread.sleep(forTimeInterval: 0.3)
                    return answer("", code: 500)
                }
                if let library, library == now.libraryBehind {
                    now.finishedVolumes = []
                }
                if let library, now.goneLibraries.contains(library) {
                    return answer("", code: 404)
                }
                let volumes = Self.volumes(query: url.query, now)
                guard !volumes.isEmpty else { return answer("", code: 404) }
                let works = volumes.sorted().map { Self.volume($0, now) }.joined(separator: ", ")
                return answer(#"{ "series": \#(Self.card(10, "Shared", volumes, now)), "works": [\#(works)] }"#)
            default:
                return answer("", code: 404)
            }
        }
    }

    private static func volumes(query: String?, _ state: State) -> Set<Int> {
        let libraries: [Int]
        if query == "group=7" {
            libraries = state.groupLibraries ?? []
        } else if query == "group=8" {
            libraries = state.otherGroupLibraries ?? []
        } else if let library = query.flatMap({ Int($0.replacingOccurrences(of: "library=", with: "")) }) {
            libraries = [library]
        } else {
            libraries = Array(volumesByLibrary.keys)
        }
        return libraries.reduce(into: []) {
            $0.formUnion(volumesByLibrary[$1] ?? [])
            if $1 == 12 {
                $0.formUnion(state.addedToRaw)
            }
        }
    }

    /// Series 20 is in Literature alone, and the book in Volumes. Covers name the scope asked for.
    private static func grid(query: String?, _ state: State) -> String {
        let volumes = volumes(query: query, state)
        var series: [String] = []
        if !volumes.isEmpty {
            series.append(card(10, "Shared", volumes, state))
        }
        if volumes.contains(4) {
            series.append(card(20, "Shared Poems", [4], state))
        }
        let book = """
        {
          "id": 5, "slug": "book", "title": "Book", "aligned": false, "pages": 12, "opens": "raw", "unread": true,
          "editions": [{
            "key": "raw", "label": "Raw", "members": 1, "pages": 12, "missing": 0,
            "cover": "/covers/book.jpg?\(query ?? "all")"
          }]
        }
        """
        return #"{ "series": [\#(series.joined(separator: ", "))], "unfiled": [\#(volumes.contains(1) ? book : "")] }"#
    }

    private static func card(_ id: Int, _ title: String, _ volumes: Set<Int>, _ state: State) -> String {
        let finished = volumes.intersection(state.finishedVolumes).count
        return """
        {
          "id": \(id), "title": "\(title)", "works": \(volumes.count), "editions": 1, "aligned": 0, "added": \(id),
          "unread": \(volumes.count - finished), "finished": \(finished)
        }
        """
    }

    private static func volume(_ number: Int, _ state: State) -> String {
        let isFinished = state.finishedVolumes.contains(number)
        let cleared = state.clears[number].map { #", "cleared": "\#($0)""# } ?? ""
        return """
        {
          "id": \(100 + number), "slug": "shared-\(number)", "title": "Shared \(number)", "volume": \(number),
          "aligned": false, "pages": 12, "opens": "raw", "unread": \(!isFinished), "finished": \(isFinished),
          "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 12, "missing": 0 }]\(cleared)
        }
        """
    }

    deinit {
        AppUITestURLProtocol.unregister(host: host)
    }
}

@Suite(.timeLimit(.minutes(5)))
struct LibraryGroupTests {
    enum Replacement: CaseIterable, Sendable {
        case key, userName, address, addressForSameUser

        var first: SourceCredentials {
            switch self {
            case .key, .address: return .apiKey("key-a")
            case .userName, .addressForSameUser: return .basic(username: "reader", password: "pw")
            }
        }
    }

    @MainActor
    private final class Fixture {
        let env: AppEnvironment
        let server = GroupServer()
        let defaults = EphemeralUserDefaults(prefix: "taiyaku.test.groups")
        private(set) var source: Source!

        init(credentials: SourceCredentials) async throws {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [AppUITestURLProtocol.self]
            env = AppEnvironment(
                database: try DatabaseManager.inMemory(),
                userDefaults: defaults.defaults,
                urlSession: URLSession(configuration: config)
            )
            await env.storedPathRewrite?.value
            source = try await env.saveSource(
                existingID: nil,
                kind: .taiyaku,
                name: "Home",
                baseURL: server.url,
                sourceCredentials: credentials,
                replaceCredentials: true
            )
        }

        func refresh() async {
            await env.refresh(scope: .source(sourceID: source.id))
        }

        func replace(url: URL, credentials: SourceCredentials) async throws {
            source = try await env.saveSource(
                existingID: source.id,
                kind: .taiyaku,
                name: source.name,
                baseURL: url,
                sourceCredentials: credentials,
                replaceCredentials: true
            )
        }

        var groupID: String { TaiyakuLibraryGroup.id(sourceID: source.id, remoteID: 1) }
        var verifiedUserID: Int? { env.directionCoordinator.verifiedUserID(forSourceID: source.id) }

        var group: TaiyakuLibraryGroup {
            get throws { try #require(env.taiyakuLibraryGroup(id: groupID)) }
        }

        /// Whether the sidebar shows the group collapsed.
        var isCollapsed: Bool {
            get throws { env.isLibraryGroupCollapsed(try group) }
        }

        func setCollapsed(_ collapsed: Bool) throws {
            env.setLibraryGroupCollapsed(collapsed, for: try group)
        }

        func collapseKey(userID: Int) -> String {
            "taiyaku.collapsedLibraryGroups.\(source.id).\(userID)"
        }

        /// The collapsed groups this device has stored, by key.
        var storedCollapse: [String: [Int]] {
            defaults.defaults.dictionaryRepresentation()
                .filter { $0.key.hasPrefix("taiyaku.collapsedLibraryGroups.") }
                .compactMapValues { $0 as? [Int] }
        }

        func tiles() throws -> [Series] {
            try env.catalogStore.fetchSeries(taiyakuGroupID: groupID)
        }
    }

    /// An app that has refreshed once from each of its servers, called `server-0` and on.
    @MainActor
    private final class SidebarFixture {
        let env: AppEnvironment
        private let servers: [ArrangedServer]
        private let defaults = EphemeralUserDefaults(prefix: "taiyaku.test.groups")

        init(_ servers: [ArrangedServer], others: [Source] = []) async throws {
            self.servers = servers
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [AppUITestURLProtocol.self]
            env = AppEnvironment(
                database: try DatabaseManager.inMemory(),
                userDefaults: defaults.defaults,
                urlSession: URLSession(configuration: config)
            )
            await env.storedPathRewrite?.value
            let sources = servers.enumerated().map { index, server in
                Source(id: "server-\(index)", kind: .taiyaku, name: "Server \(index)", baseURL: server.url)
            }
            try env.catalogStore.upsertSources(sources + others)
            env.reloadFromStore()
            for source in sources {
                try await env.refreshSource(source)
            }
        }
    }

    /// An app that has refreshed from a `MangaGroupServer` once, and from any others that a test gives it.
    @MainActor
    private final class MangaFixture {
        let env: AppEnvironment
        let server = MangaGroupServer()
        let source: Source
        private let defaults = EphemeralUserDefaults(prefix: "taiyaku.test.groups")

        init(others: [Source] = []) async throws {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [AppUITestURLProtocol.self]
            env = AppEnvironment(
                database: try DatabaseManager.inMemory(),
                userDefaults: defaults.defaults,
                urlSession: URLSession(configuration: config)
            )
            await env.storedPathRewrite?.value
            source = Source(id: "home", kind: .taiyaku, name: "Home", baseURL: server.url)
            try env.catalogStore.upsertSources([source] + others)
            env.reloadFromStore()
            for source in [source] + others {
                try await env.refreshSource(source)
            }
        }

        var groupID: String { TaiyakuLibraryGroup.id(sourceID: source.id, remoteID: 7) }
        var scope: LibraryScope { .taiyakuGroup(sourceID: source.id, groupID: groupID) }
        var sharedID: String { TaiyakuClient.seriesID(sourceID: source.id, remoteID: 10) }
        var bookID: String { TaiyakuClient.unfiledSeriesID(sourceID: source.id, slug: "book") }

        func libraryID(_ remoteID: Int) -> String {
            TaiyakuClient.libraryID(sourceID: source.id, remoteID: remoteID)
        }

        func volumeID(_ number: Int) -> String {
            TaiyakuClient.volumeID(sourceID: source.id, slug: "shared-\(number)")
        }

        func tile(_ seriesID: String, in scope: LibraryScope) throws -> Series {
            try #require(env.scopedSeries(for: scope, sortOrder: .default).first { $0.id == seriesID })
        }

        /// Opens the shared series' page, narrowed to one library, to the group, or to nothing.
        func load(library remoteID: Int? = nil, inGroup: Bool = false) async throws {
            await env.refreshSeriesDetail(
                series: try tile(sharedID, in: .all),
                taiyakuLibraryID: remoteID.map(libraryID),
                taiyakuGroupID: inGroup ? groupID : nil
            )
        }

        /// Reads what a search in the group matches on this device.
        var lookup: @Sendable () throws -> LibrarySearchLookup? { lookup(in: scope) }

        func lookup(in scope: LibraryScope) -> @Sendable () throws -> LibrarySearchLookup? {
            {
                [sources = env.sources, libraries = env.taiyakuLibraries, groups = env.taiyakuLibraryGroups,
                 catalog = env.catalogStore] in
                try LibrarySearchLookup(
                    scope: scope, sources: sources, libraries: libraries, groups: groups, catalog: catalog
                )
            }
        }

        /// The volumes a page opened in the group lists.
        func pageVolumes() throws -> [String] {
            try env.catalogStore.fetchVolumes(
                seriesID: sharedID,
                taiyakuGroupID: env.usableTaiyakuGroup(id: groupID, sourceID: source.id)?.id,
                includeEPUB: true
            ).map(\.title)
        }

        func read(_ number: Int, isCompleted: Bool = false, needsSync: Bool = false) throws {
            try env.progressStore.saveProgress(
                ReadingProgress(
                    volumeID: volumeID(number),
                    editionKey: "raw",
                    pageIndex: isCompleted ? 11 : 3,
                    totalPages: 12,
                    isCompleted: isCompleted,
                    updatedAt: Date()
                ),
                needsSync: needsSync
            )
        }
    }

    /// An app with one server, whose answers a test can hold back or lose.
    @MainActor
    private final class ReturnFixture {
        /// Asked for only once a read has its arrangement.
        static let groupGrid = "/api/library/series?group=7"
        static let first: [LibraryArrangementItem] = [
            .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [11, 12])),
        ]
        static let changed: [LibraryArrangementItem] = [
            .library(11), .group(LibraryArrangementGroup(id: 7, name: "Comics", libraries: [12])),
        ]

        let env: AppEnvironment
        let server = CatalogServer()
        private let source: Source
        private let start = Date()
        private let defaults = EphemeralUserDefaults(prefix: "taiyaku.test.groups")

        /// `isRead` is whether the app has refreshed from the server once.
        init(isRead: Bool = true) async throws {
            env = AppEnvironment(
                database: try DatabaseManager.inMemory(),
                userDefaults: defaults.defaults,
                urlSession: CatalogServer.session()
            )
            source = Source(id: "home", kind: .taiyaku, name: "Home", baseURL: server.url(""))
            await env.storedPathRewrite?.value
            try env.catalogStore.upsertSources([source])
            env.reloadFromStore()
            server.listTaiyakuSeries("Shared")
            for query in ["library=11", "library=12", "group=7"] {
                server["/api/library/series?\(query)"] = server["/api/library/series"]
            }
            try arrange(Self.first)
            if isRead {
                try await env.refreshSource(source)
            }
        }

        /// Answers the reads that begin from now on with this arrangement.
        func arrange(_ items: [LibraryArrangementItem]) throws {
            let arrangement = String(decoding: try JSONEncoder().encode(items), as: UTF8.self)
            server["/api/library/status"] = .feed("""
            {
              "libraries": [
                { "id": 11, "name": "Volumes", "scanned": true },
                { "id": 12, "name": "Raw", "scanned": true }
              ],
              "restricted": false,
              "arrangement": \(arrangement)
            }
            """)
        }

        /// What the sidebar draws.
        var drawn: [LibraryArrangementItem] {
            env.sidebarLayout.taiyakuSections.flatMap { items(of: $0.entries) }
        }

        /// Begins a read and has the app leave while the server holds one of its answers back.
        func leaveDuringARead() async -> (read: RefreshUnderWay, gate: CatalogServer.Gate) {
            let gate = server.hold(Self.groupGrid)
            let read = RefreshUnderWay { [env, source] in try await env.refreshSource(source) }
            await gate.reached()
            env.didEnterBackground()
            return (read, gate)
        }

        /// Brings the app back after more than a minute, when it reads its server again.
        func comeBack() -> RefreshUnderWay {
            RefreshUnderWay { [env, start] in
                await env.handleForegroundActivation(now: start.addingTimeInterval(120))
            }
        }
    }

    @Test @MainActor func aServerWithoutGroupsClearsStoredOnes() async throws {
        let fixture = try await Fixture(credentials: .apiKey("key-a"))
        await fixture.refresh()
        #expect(fixture.env.taiyakuLibraryGroups.map(\.name) == ["Manga"])
        #expect(fixture.env.taiyakuLibraryGroup(id: fixture.groupID)?.name == "Manga")
        #expect(try fixture.tiles().count == 1)

        fixture.server.sendsArrangement.set(false)
        await fixture.refresh()

        #expect(fixture.env.taiyakuLibraryGroups.isEmpty)
        #expect(try fixture.tiles().isEmpty)
        #expect(fixture.env.taiyakuLibraries.map(\.groupID) == [nil, nil])
    }

    @Test(arguments: Replacement.allCases)
    @MainActor
    func replacingTheAccountDropsItsGroups(_ replacement: Replacement) async throws {
        let fixture = try await Fixture(credentials: replacement.first)
        await fixture.refresh()
        #expect(fixture.env.taiyakuLibraryGroups.map(\.name) == ["Manga"])
        #expect(fixture.verifiedUserID == 7)
        try fixture.setCollapsed(true)
        fixture.env.selectedLibraryScope = .taiyakuGroup(sourceID: fixture.source.id, groupID: fixture.groupID)

        let otherServer = GroupServer()
        switch replacement {
        case .key:
            try await fixture.replace(url: fixture.server.url, credentials: .apiKey("key-b"))
        case .userName:
            try await fixture.replace(url: fixture.server.url, credentials: .basic(username: "other", password: "pw"))
        case .address:
            try await fixture.replace(url: otherServer.url, credentials: .apiKey("key-b"))
        case .addressForSameUser:
            // Another server's user of the same name is another account.
            try await fixture.replace(url: otherServer.url, credentials: replacement.first)
        }

        #expect(fixture.env.taiyakuLibraryGroups.isEmpty)
        #expect(try fixture.tiles().isEmpty)
        #expect(fixture.env.selectedLibraryScope == .all)
        #expect(fixture.verifiedUserID == nil)

        await fixture.refresh()

        let isFirstAccount = replacement == .addressForSameUser
        #expect(fixture.env.taiyakuLibraryGroups.map(\.name) == [isFirstAccount ? "Manga" : "Ebooks"])
        #expect(fixture.env.taiyakuLibraryGroups.map(\.id) == [fixture.groupID])
        #expect(fixture.verifiedUserID == (isFirstAccount ? 7 : 8))
        #expect(try !fixture.isCollapsed)
    }

    @Test @MainActor func aSaveThatCannotDropTheGroupsKeepsTheOldAccount() async throws {
        let fixture = try await Fixture(credentials: .apiKey("key-a"))
        await fixture.refresh()
        let before = try fixture.env.catalogStore.fetchSources()
        try await fixture.env.database.dbQueue.write { db in
            try db.execute(sql: """
            CREATE TRIGGER refuse_group_delete BEFORE DELETE ON taiyaku_library_groups
            BEGIN SELECT RAISE(ABORT, 'refused'); END
            """)
        }
        let otherServer = GroupServer()

        await #expect(throws: (any Error).self) {
            try await fixture.replace(url: otherServer.url, credentials: .apiKey("key-b"))
        }

        #expect(try fixture.env.catalogStore.fetchSources() == before)
        #expect(fixture.env.credentials(for: fixture.source) == .apiKey("key-a"))
        #expect(fixture.verifiedUserID == 7)

        try await fixture.env.database.dbQueue.write { db in
            try db.execute(sql: "DROP TRIGGER refuse_group_delete")
        }
        try await fixture.replace(url: otherServer.url, credentials: .apiKey("key-b"))

        #expect(try fixture.env.catalogStore.fetchSources().map(\.baseURL) == [otherServer.url])
        #expect(try fixture.env.catalogStore.fetchTaiyakuLibraryGroups().isEmpty)
    }

    @Test @MainActor func theSameBasicUserKeepsItsGroups() async throws {
        let fixture = try await Fixture(credentials: .basic(username: "reader", password: "old"))
        await fixture.refresh()
        try fixture.setCollapsed(true)

        try await fixture.replace(url: fixture.server.url, credentials: .basic(username: "reader", password: "new"))

        #expect(fixture.env.taiyakuLibraryGroups.map(\.name) == ["Manga"])
        #expect(try fixture.tiles().count == 1)
        #expect(fixture.verifiedUserID == 7)
        #expect(try fixture.isCollapsed)

        await fixture.refresh()

        #expect(fixture.verifiedUserID == 7)
        #expect(try fixture.isCollapsed)
        #expect(fixture.storedCollapse == [fixture.collapseKey(userID: 7): [1]])
    }

    @Test @MainActor func collapseIsKeptPerAccount() async throws {
        let fixture = try await Fixture(credentials: .apiKey("key-a"))
        await fixture.refresh()
        #expect(try !fixture.isCollapsed)
        try fixture.setCollapsed(true)
        #expect(try fixture.isCollapsed)

        try await fixture.replace(url: fixture.server.url, credentials: .apiKey("key-b"))
        await fixture.refresh()
        #expect(try fixture.group.name == "Ebooks")
        #expect(try !fixture.isCollapsed)
        try fixture.setCollapsed(true)
        try fixture.setCollapsed(false)

        try await fixture.replace(url: fixture.server.url, credentials: .apiKey("key-a"))
        await fixture.refresh()
        #expect(try fixture.group.name == "Manga")
        #expect(try fixture.isCollapsed)
        #expect(fixture.storedCollapse == [
            fixture.collapseKey(userID: 7): [1],
            fixture.collapseKey(userID: 8): [],
        ])

        let relaunched = AppEnvironment(database: fixture.env.database, userDefaults: fixture.defaults.defaults)
        #expect(relaunched.isLibraryGroupCollapsed(try fixture.group))
    }

    @Test @MainActor func deletingASourceForgetsItsCollapse() async throws {
        let fixture = try await Fixture(credentials: .apiKey("key-a"))
        await fixture.refresh()
        try fixture.setCollapsed(true)
        try await fixture.replace(url: fixture.server.url, credentials: .apiKey("key-b"))
        await fixture.refresh()
        try fixture.setCollapsed(true)
        let otherKey = "taiyaku.collapsedLibraryGroups.other.7"
        fixture.defaults.defaults.set([1], forKey: otherKey)
        #expect(fixture.storedCollapse.count == 3)

        try fixture.env.deleteSource(fixture.source)

        #expect(fixture.storedCollapse == [otherKey: [1]])
    }

    /// `collapsed` is how the reader leaves the group. The device already keeps other choices of the
    /// account, which stay as they are.
    @Test(arguments: [true, false])
    @MainActor
    func aChoiceMadeBeforeTheAccountIsKnownIsKeptUnderIt(_ collapsed: Bool) async throws {
        let fixture = try await Fixture(credentials: .apiKey("key-a"))
        let key = fixture.collapseKey(userID: 7)
        let earlier = collapsed ? [2] : [1, 2]
        fixture.defaults.defaults.set(earlier, forKey: key)
        fixture.server.namesAccount.set(false)
        await fixture.refresh()
        #expect(fixture.verifiedUserID == nil)
        #expect(try !fixture.isCollapsed)

        try fixture.setCollapsed(true)
        #expect(try fixture.isCollapsed)
        if !collapsed {
            try fixture.setCollapsed(false)
        }
        #expect(fixture.storedCollapse == [key: earlier])

        fixture.server.namesAccount.set(true)
        await fixture.refresh()

        #expect(fixture.verifiedUserID == 7)
        #expect(try fixture.isCollapsed == collapsed)
        #expect(fixture.storedCollapse == [key: collapsed ? [1, 2] : [2]])
    }

    @Test @MainActor func aChoiceMadeBeforeTheAccountIsKnownGoesWithItsCredentials() async throws {
        let fixture = try await Fixture(credentials: .apiKey("key-a"))
        fixture.server.namesAccount.set(false)
        await fixture.refresh()
        try fixture.setCollapsed(true)

        try await fixture.replace(url: fixture.server.url, credentials: .apiKey("key-b"))
        await fixture.refresh()
        #expect(fixture.verifiedUserID == nil)
        #expect(try !fixture.isCollapsed)

        fixture.server.namesAccount.set(true)
        await fixture.refresh()

        #expect(fixture.verifiedUserID == 8)
        #expect(try !fixture.isCollapsed)
        #expect(fixture.storedCollapse.isEmpty)
    }

    @Test @MainActor func aPasswordChangeKeepsAChoiceMadeBeforeTheAccountIsKnown() async throws {
        let fixture = try await Fixture(credentials: .basic(username: "reader", password: "old"))
        fixture.server.namesAccount.set(false)
        await fixture.refresh()
        try fixture.setCollapsed(true)

        try await fixture.replace(url: fixture.server.url, credentials: .basic(username: "reader", password: "new"))
        #expect(fixture.verifiedUserID == nil)
        #expect(try fixture.isCollapsed)
        #expect(fixture.storedCollapse.isEmpty)

        fixture.server.namesAccount.set(true)
        await fixture.refresh()

        #expect(fixture.verifiedUserID == 7)
        #expect(try fixture.isCollapsed)
        #expect(fixture.storedCollapse == [fixture.collapseKey(userID: 7): [1]])
    }

    @Test @MainActor func theSidebarFollowsTheArrangement() async throws {
        let contract = try ArrangementContract.load()
        #expect(!contract.arrangements.isEmpty)

        for read in contract.arrangements {
            let fixture = try await SidebarFixture([ArrangedServer(read, in: contract)])
            let sections = fixture.env.sidebarLayout.taiyakuSections
            #expect(sections.map { items(of: $0.entries) } == [read.drawn], "\(read.name)")
        }
    }

    @Test @MainActor func theOnlyServersGroupsSitUnderLibraries() async throws {
        let contract = try ArrangementContract.load()
        let read = try #require(contract.readsWithManga.first)

        let fixture = try await SidebarFixture([ArrangedServer(read, in: contract)])

        let layout = fixture.env.sidebarLayout
        #expect(layout.mergesSingleTaiyakuSectionIntoRoot)
        #expect(layout.taiyakuSections.map { items(of: $0.entries) } == [read.drawn])
    }

    @Test @MainActor func severalSourcesKeepGroupsInTheirSection() async throws {
        let contract = try ArrangementContract.load()
        // Both servers call their group 7 Manga, and hold other libraries in it.
        let reads = contract.readsWithManga
        #expect(reads.count == 2)
        #expect(reads.first?.drawn != reads.last?.drawn)
        let local = Source(id: "local", kind: .local, name: "On Device")

        let fixture = try await SidebarFixture(reads.map { try ArrangedServer($0, in: contract) }, others: [local])

        let layout = fixture.env.sidebarLayout
        #expect(!layout.mergesSingleTaiyakuSectionIntoRoot)
        #expect(layout.otherSources.map(\.id) == [local.id])
        #expect(Dictionary(uniqueKeysWithValues: layout.taiyakuSections.map { ($0.id, items(of: $0.entries)) }) == [
            "server-0": reads[0].drawn,
            "server-1": reads[1].drawn,
        ])

        // One person can have the same user id on both servers, too.
        let manga = fixture.env.taiyakuLibraryGroups.filter { $0.remoteID == 7 }
        #expect(manga.count == 2)
        fixture.env.setLibraryGroupCollapsed(true, for: manga[0])
        #expect(manga.map(fixture.env.isLibraryGroupCollapsed) == [true, false])
    }

    @Test @MainActor func aCollapsedGroupMarksTheOpenLibraryInIt() async throws {
        let fixture = try await MangaFixture()
        let env = fixture.env
        let group = try #require(env.taiyakuLibraryGroup(id: fixture.groupID))
        func open(_ remoteID: Int) {
            env.selectedLibraryScope = .taiyakuLibrary(
                sourceID: fixture.source.id, libraryID: fixture.libraryID(remoteID)
            )
        }

        open(11)
        #expect(!env.hidesOpenLibrary(group))
        env.setLibraryGroupCollapsed(true, for: group)
        #expect(env.hidesOpenLibrary(group))

        open(13)
        #expect(!env.hidesOpenLibrary(group))

        // Settings has a row of its own, which is the one to mark.
        open(11)
        env.selectedDestination = .settings
        #expect(!env.hidesOpenLibrary(group))
    }

    /// How the reader has finished a book without the server knowing.
    enum UnsentReading: CaseIterable, Sendable {
        case progress, mark
    }

    @Test(arguments: UnsentReading.allCases)
    @MainActor
    func aGroupTileCountsUnsentReadingAfterARefresh(_ reading: UnsentReading) async throws {
        let fixture = try await Fixture(credentials: .apiKey("key-a"))
        await fixture.refresh()
        #expect(try fixture.tiles().map(\.unreadCount) == [1])
        let volumeID = TaiyakuClient.volumeID(sourceID: fixture.source.id, slug: "book")
        switch reading {
        case .progress:
            try fixture.env.progressStore.saveProgress(
                ReadingProgress(
                    volumeID: volumeID,
                    editionKey: "raw",
                    pageIndex: 11,
                    totalPages: 12,
                    isCompleted: true,
                    updatedAt: Date()
                ),
                needsSync: true
            )
        case .mark:
            let volume = try #require(try fixture.env.catalogStore.fetchVolume(id: volumeID, includeEPUB: true))
            fixture.env.markVolume(volume, completed: true)
            await fixture.env.waitForPendingProgressSyncs()
        }

        // The server still lists the book as unread.
        await fixture.refresh()

        #expect(try fixture.env.catalogStore.hasPendingLibraryMark(volumeID: volumeID) == (reading == .mark))
        #expect(try fixture.tiles().map(\.unreadCount) == [0])
    }

    @Test @MainActor func aGroupScopeShowsItsGridAndContinue() async throws {
        let fixture = try await MangaFixture()
        try await fixture.load(library: 13)
        try await fixture.load(inGroup: true)
        try fixture.read(3)
        try fixture.read(4)
        fixture.env.reloadFromStore()

        let snapshot = LibraryBrowseSnapshot.build(
            environment: fixture.env,
            scope: fixture.scope,
            sortOrder: .default,
            statusFilter: .all,
            mediaFilter: .all,
            canRefreshScope: true
        )

        #expect(snapshot.filteredSeries.map(\.title) == ["Shared", "Book"])
        #expect(snapshot.filteredSeries.first?.volumeCount == 3)
        #expect(snapshot.filteredContinueReading.map(\.title) == ["Shared 3"])

        let byTitle = fixture.env.scopedSeries(for: fixture.scope, sortOrder: .titleAscending)
        #expect(byTitle.map(\.title) == ["Book", "Shared"])
    }

    @Test @MainActor func aServersPageShowsWhatAllShowsOfThatServer() async throws {
        let awayServer = MangaGroupServer()
        awayServer.state.modify { $0.finishedVolumes = [1, 2] }
        let away = Source(id: "away", kind: .taiyaku, name: "Away", baseURL: awayServer.url)
        let fixture = try await MangaFixture(others: [away])
        try await fixture.load()
        try fixture.read(3)
        let awaySeriesID = TaiyakuClient.seriesID(sourceID: away.id, remoteID: 10)
        await fixture.env.refreshSeriesDetail(
            series: try #require(fixture.env.scopedSeries(for: .all).first { $0.id == awaySeriesID })
        )
        try fixture.env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: TaiyakuClient.volumeID(sourceID: away.id, slug: "shared-4"),
                editionKey: "raw", pageIndex: 3, totalPages: 12, isCompleted: false, updatedAt: Date()
            ),
            needsSync: false
        )
        fixture.env.reloadFromStore()
        func snapshot(_ scope: LibraryScope) -> LibraryBrowseSnapshot {
            LibraryBrowseSnapshot.build(
                environment: fixture.env, scope: scope, sortOrder: .titleAscending, statusFilter: .all,
                mediaFilter: .all, canRefreshScope: true
            )
        }
        let all = snapshot(.all)
        #expect(all.filteredSeries.count == 6)
        #expect(Set(all.filteredContinueReading.map(\.title)) == ["Shared 3", "Shared 4"])

        for (source, unread, reading) in [(fixture.source, 4, "Shared 3"), (away, 2, "Shared 4")] {
            let page = snapshot(.source(sourceID: source.id))
            // Shared is in three of the libraries, and in the group.
            #expect(page.filteredSeries.map(\.title) == ["Book", "Shared", "Shared Poems"])
            #expect(page.filteredSeries == all.filteredSeries.filter { $0.sourceID == source.id })
            #expect(page.filteredSeries[1].unreadCount == unread)
            #expect(page.filteredContinueReading.map(\.title) == [reading])
        }
    }

    @Test @MainActor func aServersPageRefreshesAndSearchesThatServerAlone() async throws {
        let awayServer = MangaGroupServer()
        let away = Source(id: "away", kind: .taiyaku, name: "Away", baseURL: awayServer.url)
        let fixture = try await MangaFixture(others: [away])
        let env = fixture.env
        // The pull has to last until the refresh has ended.
        env.longestPull = .seconds(60)
        let page = LibraryScope.source(sourceID: fixture.source.id)
        env.selectedLibraryScope = page
        for server in [fixture.server, awayServer] {
            server.state.modify { $0.finishedVolumes = [1] }
        }

        await env.refreshCurrentScopeForPull()

        #expect(try fixture.tile(fixture.sharedID, in: page).unreadCount == 3)
        let awayTile = env.scopedSeries(for: .source(sourceID: away.id)).first { $0.title == "Shared" }
        #expect(awayTile?.unreadCount == 4)
        #expect(env.selectedLibraryScope == page)

        env.librarySearchText = "shared"
        let search = LibrarySearch(debounce: .zero)
        let request = env.librarySearchRequest
        await search.run(request, load: fixture.lookup(in: page)) { target, query in
            try await env.searchLibrary(target: target, query: query)
        }

        // No library and no group, so the server looks in all that the account can see.
        #expect(fixture.server.state.get().searchQueries == ["q=shared"])
        #expect(awayServer.state.get().searchQueries.isEmpty)
        let found = search.presentation(for: request).items
        #expect(Set(found.map(\.title)) == ["Shared", "Shared Poems"])
        #expect(found.allSatisfy { $0.sourceID == fixture.source.id })

        try env.deleteSource(fixture.source)
        #expect(env.selectedLibraryScope == .all)
        #expect(env.librarySearchText.isEmpty)
    }

    @Test @MainActor func aSourcesNameIsMarkedForWhatHasNoRow() async throws {
        let away = Source(id: "away", kind: .taiyaku, name: "Away")
        let feed = Source(id: "feed", kind: .opds, name: "Comics Feed")
        let fixture = try await MangaFixture()
        let env = fixture.env
        try env.catalogStore.upsertSources([fixture.source, away, feed])
        env.reloadFromStore()
        let library = LibraryScope.taiyakuLibrary(sourceID: fixture.source.id, libraryID: fixture.libraryID(11))
        func marked(_ destination: SidebarDestination) -> [String] {
            env.selectedDestination = destination
            return [fixture.source, away, feed].filter(env.sidebarMarksName).map(\.name)
        }

        #expect(marked(.library(.source(sourceID: fixture.source.id))) == ["Home"])
        #expect(marked(.library(.all)).isEmpty)
        #expect(marked(.library(library)).isEmpty)
        #expect(marked(.library(fixture.scope)).isEmpty)

        env.setSidebarSectionExpanded(false, for: fixture.source.id)
        #expect(marked(.library(.source(sourceID: fixture.source.id))) == ["Home"])
        #expect(marked(.library(.all)).isEmpty)
        #expect(marked(.library(library)) == ["Home"])
        #expect(marked(.library(fixture.scope)) == ["Home"])
        // Settings has a row of its own, which is the one to mark.
        #expect(marked(.settings).isEmpty)

        let zines = LibraryScope.opdsLibrary(sourceID: feed.id, libraryID: "zines")
        #expect(marked(.library(.source(sourceID: feed.id))) == ["Comics Feed"])
        #expect(marked(.library(zines)).isEmpty)
        env.setSidebarSectionExpanded(false, for: feed.id)
        #expect(marked(.library(.source(sourceID: feed.id))) == ["Comics Feed"])
        #expect(marked(.library(zines)) == ["Comics Feed"])
    }

    @Test @MainActor func refreshingAGroupRefreshesItsServer() async throws {
        let fixture = try await MangaFixture()
        fixture.server.state.modify { $0.finishedVolumes = [1] }

        await fixture.env.refresh(scope: fixture.scope)

        #expect(try fixture.tile(fixture.sharedID, in: fixture.scope).unreadCount == 2)
    }

    @Test @MainActor func aBookTileInAGroupUsesTheGroupsCover() async throws {
        let fixture = try await MangaFixture()
        let tile = try fixture.tile(fixture.bookID, in: fixture.scope)
        let volumeID = try #require(tile.standaloneVolumeID)
        let volume = try #require(try fixture.env.catalogStore.fetchVolume(id: volumeID))
        #expect(volume.coverURL?.query == "all")

        let cover = fixture.env.standaloneBookTileCoverURL(for: tile, volume: volume, scope: fixture.scope)

        #expect(cover?.query == "group=7")
    }

    @Test @MainActor func searchingAGroupSendsTheGroup() async throws {
        let fixture = try await MangaFixture()
        let env = fixture.env
        let search = LibrarySearch(debounce: .zero)
        env.selectedLibraryScope = fixture.scope
        env.librarySearchText = "shared"
        let request = env.librarySearchRequest

        await search.run(request, load: fixture.lookup) { target, query in
            try await env.searchLibrary(target: target, query: query)
        }

        let queries = fixture.server.state.get().searchQueries
        #expect(queries.map { $0.split(separator: "&").sorted() } == [["group=7", "q=shared"]])
        #expect(search.presentation(for: request).items.map(\.title) == ["Shared"])
    }

    /// Its source's chip is lit in a narrow window, or none with one source, as here.
    @Test @MainActor func aSearchNamesItsGroupWhereNothingElseDoes() async throws {
        let fixture = try await MangaFixture()
        let env = fixture.env
        env.selectedLibraryScope = fixture.scope
        env.librarySearchText = "shared"
        func name(besidePicker: Bool = false) -> String? {
            env.searchedGroupName(in: env.librarySearchRequest.scope, besidePicker: besidePicker)
        }

        #expect(name() == "Manga")
        // This Group is over the results of a wide window.
        #expect(name(besidePicker: true) == nil)

        env.searchAllLibraries = true
        #expect(name() == nil)
        env.searchAllLibraries = false
        #expect(name() == "Manga")

        // The lit chip is right for these.
        for scope in [
            .source(sourceID: fixture.source.id),
            .taiyakuLibrary(sourceID: fixture.source.id, libraryID: fixture.libraryID(11)),
        ] as [LibraryScope] {
            env.selectedLibraryScope = scope
            #expect(name() == nil, "\(scope)")
        }
    }

    @Test func aSearchSaysWhichGroupItCovers() {
        #expect(LibrarySearch.resultsHeading(inGroup: "Manga") == "Search Results in Manga")
        #expect(LibrarySearch.resultsHeading(inGroup: nil) == "Search Results")

        for (state, inGroup, elsewhere) in [
            (.searchNoMatches(query: "owl"), "No items in the group “Manga” match “owl”.", "No items match “owl”."),
            (
                .searchUnavailable(query: "owl"), "No available items in the group “Manga” match “owl”.",
                "No available items match “owl”."
            ),
            (
                .searchNeedsRefresh,
                "The server found matches in the group “Manga” that aren’t in the app’s library yet.",
                "The server found matches that aren’t in the app’s library yet."
            ),
        ] as [(LibraryEmptyState, String, String)] {
            #expect(state.message(searchingGroup: "Manga") == inGroup)
            #expect(state.message == elsewhere)
        }
    }

    @Test @MainActor func aGroupMatchesItsOwnVolumesAlone() async throws {
        let fixture = try await MangaFixture()
        try await fixture.load(library: 13)
        try await fixture.load(inGroup: true)

        let lookup = try #require(try fixture.lookup())

        #expect(lookup.localMatches(query: "Shared 3") == [fixture.sharedID])
        #expect(lookup.localMatches(query: "Shared 4").isEmpty)
    }

    @Test @MainActor func aSeriesInAGroupLoadsFromEachLibraryThatHoldsIt() async throws {
        let fixture = try await MangaFixture()

        try await fixture.load(inGroup: true)

        #expect(Set(fixture.server.state.get().pageQueries) == ["library=11", "library=12"])
        #expect(fixture.server.state.get().pageQueries.count == 2)
        #expect(try fixture.pageVolumes() == ["Shared 1", "Shared 2", "Shared 3"])
        #expect(fixture.env.lastErrorMessage == nil)
    }

    @Test @MainActor func aSeriesNoLibraryIsKnownToHoldIsAskedOfTheWholeGroup() async throws {
        let fixture = try await MangaFixture()
        try await fixture.env.database.dbQueue.write { db in
            try db.execute(sql: "DELETE FROM taiyaku_library_series")
        }

        try await fixture.load(inGroup: true)

        #expect(Set(fixture.server.state.get().pageQueries) == ["library=11", "library=12", "library=15"])
        // comics answers 404: it does not hold the series, which is no failure.
        #expect(try fixture.pageVolumes() == ["Shared 1", "Shared 2", "Shared 3"])
        #expect(fixture.env.lastErrorMessage == nil)
    }

    @Test @MainActor func aLibraryThatNoLongerHoldsTheSeriesLeavesTheGroupsCount() async throws {
        let fixture = try await MangaFixture()
        try await fixture.load(inGroup: true)
        #expect(try fixture.tile(fixture.sharedID, in: fixture.scope).unreadCount == 3)
        fixture.server.state.modify {
            $0.goneLibraries = [12]
            $0.finishedVolumes = [1]
        }

        try await fixture.load(inGroup: true)

        #expect(try fixture.pageVolumes() == ["Shared 1", "Shared 2"])
        #expect(try fixture.tile(fixture.sharedID, in: fixture.scope).unreadCount == 1)
        #expect(try fixture.tile(fixture.sharedID, in: fixture.scope).volumeCount == 2)

        // A later count, as a mark makes, leaves them out too.
        try fixture.env.catalogStore.recalculateUnreadCount(seriesID: fixture.sharedID)
        #expect(try fixture.tile(fixture.sharedID, in: fixture.scope).unreadCount == 1)
        #expect(try fixture.tile(fixture.sharedID, in: fixture.scope).volumeCount == 2)
    }

    @Test @MainActor func aSeriesNoLibraryAnswersForKeepsWhatIsStored() async throws {
        let fixture = try await MangaFixture()
        try await fixture.load(inGroup: true)
        fixture.server.state.modify { $0.goneLibraries = [11, 12] }

        try await fixture.load(inGroup: true)

        #expect(try fixture.pageVolumes() == ["Shared 1", "Shared 2", "Shared 3"])
        for library in [11, 12] {
            let listed = try fixture.env.catalogStore.fetchSeries(taiyakuLibraryID: fixture.libraryID(library))
            #expect(listed.contains { $0.id == fixture.sharedID }, "\(library)")
        }
        #expect(fixture.env.lastErrorMessage == nil)
    }

    @Test(arguments: [11, 12])
    @MainActor
    func oneFailedLibraryStoresNothing(_ failing: Int) async throws {
        let fixture = try await MangaFixture()
        fixture.server.state.modify { $0.failingLibrary = failing }

        try await fixture.load(inGroup: true)

        #expect(try fixture.pageVolumes().isEmpty)
        #expect(try fixture.env.catalogStore.fetchVolumes(seriesID: fixture.sharedID, includeEPUB: true).isEmpty)
        #expect(fixture.env.lastErrorMessage?.hasPrefix("Home: ") == true)

        fixture.server.state.modify { $0.failingLibrary = nil }
        try await fixture.load(inGroup: true)

        #expect(try fixture.pageVolumes().count == 3)
    }

    @Test @MainActor func aLoadedSeriesFollowsEveryLibrarysReadStates() async throws {
        let fixture = try await MangaFixture()
        try await fixture.load(inGroup: true)
        // Read here and sent, then marked unread on another device.
        try fixture.read(1, isCompleted: true)
        try fixture.read(3, isCompleted: true)
        let clears = [1: "11111111-1111-4111-8111-111111111111", 3: "33333333-3333-4333-8333-333333333333"]
        fixture.server.state.modify { $0.clears = clears }

        try await fixture.load(inGroup: true)

        for number in [1, 3] {
            #expect(try fixture.env.progressStore.fetchProgress(volumeID: fixture.volumeID(number)).isEmpty)
            #expect(try fixture.env.progressStore.fetchKnownClear(volumeID: fixture.volumeID(number)) == clears[number])
        }
        #expect(try fixture.tile(fixture.sharedID, in: fixture.scope).unreadCount == 3)
    }

    @Test @MainActor func aVolumeInTwoAnswersIsReconciledOnce() async throws {
        let fixture = try await MangaFixture()
        try fixture.read(2, isCompleted: true)
        fixture.server.state.modify {
            $0.finishedVolumes = [2]
            $0.libraryBehind = 11
        }

        try await fixture.load(inGroup: true)

        // Raw's answer is the one stored, so what Volumes said of it must not drop the finished place.
        #expect(try fixture.env.progressStore.fetchProgress(volumeID: fixture.volumeID(2)).map(\.isCompleted) == [true])
        #expect(try fixture.tile(fixture.sharedID, in: fixture.scope).unreadCount == 2)
    }

    @Test @MainActor func aLoadInOneLibraryLeavesTheGroupsTileToTheServer() async throws {
        let fixture = try await MangaFixture()
        try await fixture.load(inGroup: true)
        // Finished in Raw alone, on another device.
        fixture.server.state.modify { $0.finishedVolumes = [3] }
        try await fixture.env.refreshSource(fixture.source)
        #expect(try fixture.tile(fixture.sharedID, in: fixture.scope).unreadCount == 2)

        try await fixture.load(library: 11)

        #expect(try fixture.tile(fixture.sharedID, in: fixture.scope).unreadCount == 2)
    }

    @Test(arguments: [11, nil] as [Int?])
    @MainActor
    func aLoadOutsideTheGroupKeepsItsNewVolumeUnread(_ library: Int?) async throws {
        let fixture = try await MangaFixture()
        fixture.server.state.modify { $0.finishedVolumes = [1, 2, 3] }
        try await fixture.load(inGroup: true)
        fixture.server.state.modify { $0.addedToRaw = [6] }
        try await fixture.env.refreshSource(fixture.source)
        #expect(try fixture.tile(fixture.sharedID, in: fixture.scope).unreadCount == 1)

        try await fixture.load(library: library)

        #expect(try fixture.tile(fixture.sharedID, in: fixture.scope).unreadCount == 1)
    }

    @Test @MainActor func aLoadOfOneGroupLeavesAnotherGroupsTileToTheServer() async throws {
        let fixture = try await MangaFixture()
        fixture.server.state.modify { $0.otherGroupLibraries = [13] }
        try await fixture.env.refreshSource(fixture.source)
        let otherID = TaiyakuLibraryGroup.id(sourceID: fixture.source.id, remoteID: 8)
        let otherScope = LibraryScope.taiyakuGroup(sourceID: fixture.source.id, groupID: otherID)
        await fixture.env.refreshSeriesDetail(
            series: try fixture.tile(fixture.sharedID, in: .all),
            taiyakuGroupID: otherID
        )
        fixture.server.state.modify { $0.finishedVolumes = [4] }
        try await fixture.env.refreshSource(fixture.source)
        #expect(try fixture.tile(fixture.sharedID, in: otherScope).unreadCount == 1)

        try await fixture.load(inGroup: true)

        #expect(try fixture.tile(fixture.sharedID, in: otherScope).unreadCount == 1)
    }

    @Test @MainActor func aRefusedMarkLeavesTheGroupsTileAsItWas() async throws {
        let fixture = try await MangaFixture()
        fixture.server.state.modify { $0.finishedVolumes = [1, 2] }
        try await fixture.env.refreshSource(fixture.source)
        try await fixture.load(inGroup: true)
        #expect(try fixture.tile(fixture.sharedID, in: fixture.scope).unreadCount == 1)
        let volume = try #require(
            try fixture.env.catalogStore.fetchVolume(id: fixture.volumeID(3), includeEPUB: true)
        )

        fixture.env.markVolume(volume, completed: true)
        await fixture.env.waitForPendingProgressSyncs()

        #expect(fixture.server.state.get().markRequests == 2)
        #expect(try fixture.tile(fixture.sharedID, in: fixture.scope).unreadCount == 1)
    }

    @Test @MainActor func aGroupsAnswersFromBeforeAMarkDoNotUndoIt() async throws {
        let fixture = try await MangaFixture()
        try await fixture.load(inGroup: true)
        let volume = try #require(
            try fixture.env.catalogStore.fetchVolume(id: fixture.volumeID(1), includeEPUB: true)
        )
        let gate = CatalogServer.Gate()
        fixture.server.state.modify {
            $0.takesMarks = true
            $0.pageQueries = []
            $0.afterPageRead = { gate.pass() }
        }
        let load = Task { try await fixture.load(inGroup: true) }
        await gate.reached()

        fixture.env.markVolume(volume, completed: true)
        await fixture.env.waitForPendingProgressSyncs()
        #expect(try !fixture.env.catalogStore.hasPendingLibraryMark(volumeID: volume.id))
        gate.open()
        try await load.value

        #expect(try fixture.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.serverReadState == .finished)
        #expect(fixture.env.continueReading.map(\.id) == [fixture.volumeID(2)])
        // One for each library that holds the series, Volumes and Raw.
        #expect(fixture.server.state.get().pageQueries.count == 2)
    }

    @Test @MainActor func aMarkConfirmedWhileAGroupsAnswersAreStoredStays() async throws {
        let fixture = try await MangaFixture()
        try await fixture.load(inGroup: true)
        let volume = try #require(
            try fixture.env.catalogStore.fetchVolume(id: fixture.volumeID(1), includeEPUB: true)
        )
        let answerGate = CatalogServer.Gate(), sendGate = CatalogServer.Gate()
        fixture.server.state.modify {
            $0.takesMarks = true
            $0.pageQueries = []
            $0.afterPageRead = { answerGate.pass() }
            $0.beforeMarkAnswer = { sendGate.pass() }
        }
        let load = Task { try await fixture.load(inGroup: true) }
        await answerGate.reached()

        fixture.env.markVolume(volume, completed: true)
        await sendGate.reached()
        let write = HeldVolumeWrite()
        fixture.env.database.dbQueue.add(transactionObserver: write, extent: .databaseLifetime)
        answerGate.open()
        await write.reached()
        fixture.server.state.modify { $0.finishedVolumes = [1] }
        sendGate.open()
        try await load.value
        await fixture.env.waitForPendingProgressSyncs()

        #expect(try fixture.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.serverReadState == .finished)
        #expect(fixture.env.continueReading.map(\.id) == [fixture.volumeID(2)])
        #expect(fixture.server.state.get().pageQueries.count == 2)

        try await fixture.load(inGroup: true)
        #expect(fixture.env.continueReading.map(\.id) == [fixture.volumeID(2)])
    }

    @Test @MainActor func aGroupsAnswersFromBeforeAMarkAreShown() async throws {
        let fixture = try await MangaFixture()
        try await fixture.load(inGroup: true)
        let volume = try #require(
            try fixture.env.catalogStore.fetchVolume(id: fixture.volumeID(3), includeEPUB: true)
        )
        let answerGate = CatalogServer.Gate(), sendGate = CatalogServer.Gate()
        fixture.server.state.modify {
            $0.takesMarks = true
            $0.addedToRaw = [5]
            $0.pageQueries = []
            $0.afterPageRead = { answerGate.pass() }
            $0.beforeMarkAnswer = { sendGate.pass() }
        }
        let load = Task { try await fixture.load(inGroup: true) }
        await answerGate.reached()

        fixture.env.markVolume(volume, completed: true)
        await sendGate.reached()
        #expect(fixture.env.continueReading.isEmpty)
        let write = HeldVolumeWrite()
        fixture.env.database.dbQueue.add(transactionObserver: write, extent: .databaseLifetime)
        answerGate.open()
        await write.reached()
        sendGate.open()
        try await load.value
        await fixture.env.waitForPendingProgressSyncs()

        #expect(fixture.server.state.get().pageQueries.count == 2)
        #expect(fixture.env.continueReading.map(\.id) == [fixture.volumeID(5)])
    }

    @Test @MainActor func aGroupLoadSendsSixRequestsAtOnce() async throws {
        let fixture = try await MangaFixture()
        let empty = Array(21...30)
        fixture.server.state.modify {
            $0.emptyLibraries = empty
            $0.groupLibraries = empty
        }
        try await fixture.env.refreshSource(fixture.source)

        try await fixture.load(inGroup: true)

        let state = fixture.server.state.get()
        #expect(state.pageQueries.count == 10)
        #expect(state.mostPageRequestsInFlight == 6)
    }

    @Test @MainActor func aLibraryJoiningTheGroupChangesThePagesLoad() async throws {
        let fixture = try await MangaFixture()
        func pageLoadID() -> String {
            fixture.env.seriesPageLoadID(seriesID: fixture.sharedID, libraryID: nil, groupID: fixture.groupID)
        }
        let before = pageLoadID()
        try await fixture.env.refreshSource(fixture.source)
        #expect(pageLoadID() == before)

        fixture.server.state.modify { $0.groupLibraries = [11, 12, 13, 15] }
        try await fixture.env.refreshSource(fixture.source)

        #expect(pageLoadID() != before)
    }

    @Test @MainActor func aLoadLeavesTheCountOfAllLibrariesToTheServer() async throws {
        let fixture = try await MangaFixture()
        fixture.server.state.modify { $0.finishedVolumes = [2] }
        try await fixture.env.refreshSource(fixture.source)
        let before = try fixture.tile(fixture.sharedID, in: .all)
        #expect(before.unreadCount == 3)

        try await fixture.load(inGroup: true)

        let after = try fixture.tile(fixture.sharedID, in: .all)
        #expect(after.unreadCount == before.unreadCount)
        #expect(after.finishedCount == before.finishedCount)
    }

    @Test @MainActor func aSeriesPageOutlivesItsGroup() async throws {
        let fixture = try await MangaFixture()
        try await fixture.load(inGroup: true)
        fixture.server.state.modify {
            $0.groupLibraries = nil
            $0.pageQueries = []
        }
        try await fixture.env.refreshSource(fixture.source)
        #expect(try fixture.pageVolumes() == ["Shared 1", "Shared 2", "Shared 3"])

        try await fixture.load(inGroup: true)

        #expect(fixture.server.state.get().pageQueries == [nil])
        #expect(try fixture.pageVolumes() == ["Shared 1", "Shared 2", "Shared 3", "Shared 4"])
    }

    @Test @MainActor func aGroupThatGoesAwayFallsBackToAll() async throws {
        let fixture = try await MangaFixture()
        fixture.env.selectedLibraryScope = fixture.scope
        fixture.env.librarySearchText = "shared"
        await fixture.env.refresh(scope: fixture.scope)
        #expect(fixture.env.selectedLibraryScope == fixture.scope)

        fixture.server.state.modify { $0.groupLibraries = nil }
        await fixture.env.refresh(scope: fixture.scope)

        #expect(fixture.env.selectedLibraryScope == .all)
        #expect(fixture.env.librarySearchText.isEmpty)
    }

    @Test @MainActor func aGroupLeftWithNoLibraryFallsBackToAll() async throws {
        let fixture = try await MangaFixture()
        fixture.env.selectedLibraryScope = fixture.scope

        fixture.server.state.modify { $0.groupLibraries = [] }
        await fixture.env.refresh(scope: fixture.scope)

        #expect(fixture.env.taiyakuLibraryGroups.map(\.name) == ["Manga"])
        #expect(fixture.env.selectedLibraryScope == .all)
    }

    /// `isLost` is how the read from before the absence ends: without its connection, or with its answer.
    @Test(arguments: [false, true])
    @MainActor
    func theGroupsOfAReturnOutliveAnOlderRead(isLost: Bool) async throws {
        let fixture = try await ReturnFixture()
        #expect(fixture.drawn == ReturnFixture.first)
        if isLost {
            fixture.server.dropRequests(for: ReturnFixture.groupGrid, count: 1)
        }
        let (older, gate) = await fixture.leaveDuringARead()
        // The read of the return does not wait for that answer.
        fixture.server.hold(ReturnFixture.groupGrid).open()
        try fixture.arrange(ReturnFixture.changed)

        try await fixture.comeBack().end().get()
        #expect(older.result == nil)
        #expect(fixture.drawn == ReturnFixture.changed)

        gate.open()
        _ = try await older.end()
        #expect(fixture.drawn == ReturnFixture.changed)
    }

    @Test @MainActor func aReadLostInAnAbsenceKeepsTheStoredGroups() async throws {
        let fixture = try await ReturnFixture()
        try fixture.arrange(ReturnFixture.changed)
        fixture.server.dropRequests(for: ReturnFixture.groupGrid, count: 1)
        let (read, gate) = await fixture.leaveDuringARead()

        gate.open()
        let result = try await read.end()
        #expect(throws: (any Error).self) { try result.get() }
        #expect(fixture.drawn == ReturnFixture.first)

        try await fixture.comeBack().end().get()
        #expect(fixture.drawn == ReturnFixture.changed)
    }

    /// Both ask before anything of the server is stored.
    @Test @MainActor func theGroupsOfAReturnReplaceThoseOfAnOlderFirstRead() async throws {
        let fixture = try await ReturnFixture(isRead: false)
        let (older, gate) = await fixture.leaveDuringARead()
        let returnGate = fixture.server.hold(ReturnFixture.groupGrid)
        try fixture.arrange(ReturnFixture.changed)
        let onReturn = fixture.comeBack()
        await returnGate.reached()

        gate.open()
        try await older.end().get()
        #expect(fixture.drawn == ReturnFixture.first)

        returnGate.open()
        try await onReturn.end().get()
        #expect(fixture.drawn == ReturnFixture.changed)
    }

    @Test func aGroupIsCalledAGroup() {
        let group = LibraryScope.taiyakuGroup(sourceID: "home", groupID: "home:group:7")
        let library = LibraryScope.taiyakuLibrary(sourceID: "home", libraryID: "home:library:11")
        func emptyMessage(_ scope: LibraryScope, canRefresh: Bool) -> String? {
            LibraryEmptyState.resolve(
                searchText: "",
                activeScope: scope,
                showMediaFilterChips: false,
                selectedMediaFilter: .all,
                canRefreshScope: canRefresh
            ).message
        }

        #expect(group.narrowedSearchTitle == "This Group")
        #expect(library.narrowedSearchTitle == "This Library")
        #expect(LibraryScope.source(sourceID: "home").narrowedSearchTitle == "This Source")
        #expect(emptyMessage(group, canRefresh: true) == "This group has no readable items yet. Pull down to refresh.")
        #expect(emptyMessage(group, canRefresh: false) == "This group has no readable items yet.")
        #expect(emptyMessage(library, canRefresh: false) == "This library has no readable items yet.")
    }
}

#if canImport(UIKit)
/// The two layouts of a chip's title, which draw a name that is too long cut short.
@MainActor
struct LibraryGroupChipTests {
    private nonisolated static let names = [
        "雨の日にゆっくり読み返したいお気に入りの詩集と短い物語をあつめた本棚",
        "아주 긴 이름을 가진 책장에 꽂아 둔 시집과 소설과 만화를 모두 모은 곳",
        "Everything the household reads aloud on long winter evenings by the fire",
    ]
    private nonisolated static let textSizes = [DynamicTypeSize.large, .accessibility1]
    /// Less than a Japanese or Korean character is wide, and more than a font leaves free beside an ellipsis.
    private static let gap: CGFloat = 5

    @Test(arguments: names, textSizes)
    func aCutNameLeavesNoGapBeforeWhatFollows(name: String, textSize: DynamicTypeSize) throws {
        for limit in stride(from: CGFloat(120), through: 220, by: 1) {
            let ink = try Self.ink(NameGivesWayFirst(limit: limit) {
                Text(name).lineLimit(1)
                Text("█").lineLimit(1)
                Text(name.prefix(3) + "…").lineLimit(1).hidden()
            }, textSize: textSize)
            try #require(ink.runs.count > 2)
            let gap = ink.runs[ink.runs.count - 1].lowerBound - ink.runs[ink.runs.count - 2].upperBound
            #expect(gap < Self.gap, "\(limit)")
        }
    }

    /// Names shorter than the start that a title keeps room for, as long, a little longer, and too long for a chip.
    @Test(
        arguments: ["TV", "詩", "Raw", "絵本棚", "Manga", "お気に入り", names[0], names[2]],
        [DynamicTypeSize.large, .accessibility5]
    )
    func aTitleIsCutOnlyWhereItHasToBe(name: String, textSize: DynamicTypeSize) throws {
        let limit: CGFloat = 220
        let start = name.prefix(3) + "…"
        let wholeName = try Self.ink(Text(name).lineLimit(1), textSize: textSize)
        // The least that the name is offered: a few characters of a large text size can be most of the line.
        let floor = min(wholeName.width, try Self.ink(Text(start).lineLimit(1), textSize: textSize).width, limit / 2)
        for rest in [
            " · Poetry", " · Poetry and Dramas", " · Poetry for long winter evenings by the fire and the window",
        ] {
            let wholeRest = try Self.ink(Text(rest).lineLimit(1), textSize: textSize)
            // Each part is drawn alone, where the title has it.
            let drawnName = try Self.ink(NameGivesWayFirst(limit: limit) {
                Text(name).lineLimit(1)
                Text(rest).lineLimit(1).truncationMode(.middle).hidden()
                Text(start).lineLimit(1).hidden()
            }, textSize: textSize)
            let drawnRest = try Self.ink(NameGivesWayFirst(limit: limit) {
                Text(name).lineLimit(1).hidden()
                Text(rest).lineLimit(1).truncationMode(.middle)
                Text(start).lineLimit(1).hidden()
            }, textSize: textSize)

            #expect(drawnName.width <= limit, "\(rest)")
            if wholeName.width <= floor || wholeName.width + wholeRest.width <= limit {
                #expect(drawnName.runs == wholeName.runs, "\(rest)")
            }
            if floor + wholeRest.width <= limit {
                #expect(Self.pixels(drawnRest.runs) == Self.pixels(wholeRest.runs), "\(rest)")
            } else {
                #expect(try #require(drawnName.runs.last).upperBound <= floor + 1, "\(rest)")
            }
        }
    }

    /// The chip of a source with a long name, on the page of one of its libraries.
    @Test func aCutTitleStillTellsWhichLibraryIsOpen() throws {
        func runs(_ rest: String, _ textSize: DynamicTypeSize) throws -> [Range<CGFloat>] {
            try Self.ink(ChipTitle(name: Self.names[2], rest: rest, maxWidth: 220), textSize: textSize).runs
        }

        let library = try Self.ink(Text(" · Poetry").lineLimit(1), textSize: .large).runs
        #expect(Self.pixels(try runs(" · Poetry", .large).suffix(library.count)) == Self.pixels(library))
        // Neither of two names fits. These end alike. Larger text leaves too little room to tell them apart, and then
        // it is the heading over the library's books that names it.
        #expect(try runs(" · Light Novels", .accessibility3) != runs(" · Graphic Novels", .accessibility3))
        // These begin alike.
        let evenings = " · Everything for long winter evenings by the fire"
        #expect(try runs("\(evenings), Volumes", .large) != runs("\(evenings), Raw", .large))
    }

    /// The room left for a name beside a long rest can be a rounding error less than the name's own width.
    @Test func aNameIsNotCutForARoundingError() throws {
        let (limit, width) = (CGFloat(220), CGFloat(134) / 3)
        try #require(limit - (limit - width) < width)
        let title = try Self.ink(NameGivesWayFirst(limit: limit) {
            ExactLine(width: width) { Color.black }
            ExactLine(width: 300) { Color.clear }
            ExactLine(width: 60) { Color.clear }
        }, textSize: .large)
        #expect(Self.pixels(title.runs) == [134])
    }

    /// A line that is whole only in all of its width. Text allows for a little less, which a title does not count on.
    private struct ExactLine: Layout {
        let width: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            CGSize(width: proposal.width.map { $0 < width } == true ? width / 2 : width, height: 10)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }

    /// How wide each run is, wherever it is drawn.
    private static func pixels(_ runs: some Sequence<Range<CGFloat>>) -> [Int] {
        runs.map { Int((($0.upperBound - $0.lowerBound) * 3).rounded()) }
    }

    @Test(arguments: names, textSizes)
    func aCutNameLeavesNoGapAtItsEnd(name: String, textSize: DynamicTypeSize) throws {
        for limit in stride(from: CGFloat(120), through: 220, by: 1) {
            let ink = try Self.ink(CappedWidth(limit: limit) { Text(name).lineLimit(1) }, textSize: textSize)
            let end = try #require(ink.runs.last).upperBound
            #expect(ink.width - end < Self.gap, "\(limit)")
            #expect(ink.width <= limit + 1)
        }
    }

    /// This line reports just the width that its cut needs, so offering it 0.01 points less would cut it further.
    @Test func aCutIsNoShorterThanItHasToBe() throws {
        let server = Text(" (127.0.0.1)").lineLimit(1).truncationMode(.middle)
        let plain = try Self.ink(server.frame(width: 140, alignment: .leading), textSize: .accessibility5)
        let capped = try Self.ink(CappedWidth(limit: 140) { server }, textSize: .accessibility5)
        #expect(capped.runs.count == plain.runs.count)
        #expect(capped.runs.last == plain.runs.last)
    }

    /// Real text allows for a hair less than its cut needs. A line that does not is cut again at every step.
    @Test func aLineThatAllowsForNoHairKeepsMostOfItself() throws {
        let line = try Self.ink(CappedWidth(limit: 200) {
            WholeCharacters(count: 40) { Color.black }
        }, textSize: .large)
        #expect(line.width > 150)
    }

    /// A line cut to as many characters, each 10 points wide, as the width it is offered holds in full.
    private struct WholeCharacters: Layout {
        let count: Int

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let whole = CGFloat(count) * 10
            let offered = min(max(proposal.width ?? whole, 0), whole)
            return CGSize(width: (offered / 10).rounded(.down) * 10, height: 10)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }

    /// How wide a view is drawn, and the columns of it that are not blank, in points.
    private static func ink(
        _ view: some View, textSize: DynamicTypeSize
    ) throws -> (width: CGFloat, runs: [Range<CGFloat>]) {
        let scale = 3
        let renderer = ImageRenderer(
            content: view
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.black)
                .background(.white)
                .environment(\.dynamicTypeSize, textSize)
        )
        renderer.scale = CGFloat(scale)
        let image = try #require(renderer.cgImage)
        let (width, height) = (image.width, image.height)
        var pixels = [UInt8](repeating: 255, count: width * height)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var runs: [Range<CGFloat>] = []
        var start: Int?
        for x in 0...width {
            let isInked = x < width && (0..<height).contains { pixels[$0 * width + x] < 128 }
            if isInked, start == nil {
                start = x
            } else if !isInked, let first = start {
                runs.append(CGFloat(first) / CGFloat(scale)..<CGFloat(x) / CGFloat(scale))
                start = nil
            }
        }
        return (CGFloat(width) / CGFloat(scale), runs)
    }
}

/// The groups' rows in the sidebar, which only UIKit builds.
@Suite(.serialized)
@MainActor
struct LibraryGroupRowTests {
    @Test func aGroupsRowIsAsTallAsALibrarys() async throws {
        let sidebar = try await Sidebar()
        defer { sidebar.close() }

        let heights = try await sidebar.rows(5).map(\.bounds.height)

        #expect(Set(heights).count == 1, "\(heights)")
    }

    @Test func anOpenGroupStaysSelectedWhenItCollapses() async throws {
        let sidebar = try await Sidebar()
        defer { sidebar.close() }
        sidebar.environment.selectedDestination = .library(
            .taiyakuGroup(sourceID: sidebar.manga.sourceID, groupID: sidebar.manga.id)
        )
        // All Libraries is the first row, and Manga the second.
        let selected = [false, true, false, false, false]
        try await eventually("The group is not selected") { sidebar.selection(ofLast: 5) == selected }

        for isCollapsed in [true, false] {
            sidebar.environment.setLibraryGroupCollapsed(isCollapsed, for: sidebar.manga)
            let count = isCollapsed ? 3 : 5
            _ = try await sidebar.rows(count)
            #expect(sidebar.selection(ofLast: count) == Array(selected.prefix(count)), "collapsed: \(isCollapsed)")
        }
    }

    @Test func aCollapsedGroupIsSelectedForTheOpenLibraryInIt() async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let sidebar = try await Sidebar()
        defer { sidebar.close() }
        let environment = sidebar.environment
        let manga = sidebar.manga
        func open(_ remoteID: Int) {
            environment.selectedDestination = .library(.taiyakuLibrary(
                sourceID: manga.sourceID,
                libraryID: TaiyakuClient.libraryID(sourceID: manga.sourceID, remoteID: remoteID)
            ))
        }

        // Volumes is in the group, and has the mark while it has a row.
        open(11)
        try await sidebar.settle(rows: 5)
        var group = try await sidebar.element(manga.name) { _ in true }
        #expect(!group.accessibilityTraits.contains(.selected))

        environment.setLibraryGroupCollapsed(true, for: manga)
        try await sidebar.settle(rows: 3)
        group = try await sidebar.element(manga.name) { _ in true }
        #expect(group.accessibilityTraits.contains(.selected))

        // Literature is not in it.
        open(13)
        try await sidebar.settle(rows: 3)
        group = try await sidebar.element(manga.name) { _ in true }
        #expect(!group.accessibilityTraits.contains(.selected))
    }

    /// Only the indent says to the eye which group a library is in.
    @Test func aLibraryIsSpokenWithItsGroup() async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let sidebar = try await Sidebar()
        defer { sidebar.close() }
        try await sidebar.settle(rows: 5)
        func expect(_ rows: [String]) {
            let spoken = sidebar.elements.compactMap(\.accessibilityLabel)
            #expect(spoken == ["All Libraries"] + rows + ["Libraries"])
        }

        expect(["Manga", "Manga libraries", "Volumes, in Manga", "Raw, in Manga", "Literature"])
        // A link like that of a library in no group.
        for name in ["Volumes, in Manga", "Literature"] {
            let row = try #require(sidebar.elements.first { $0.accessibilityLabel == name })
            #expect(row.accessibilityTraits == .button, "\(name)")
            // Voice Control is told what is seen.
            #expect(row.accessibilityUserInputLabels == [name.replacingOccurrences(of: ", in Manga", with: "")])
        }

        let environment = sidebar.environment
        _ = try environment.catalogStore.storeLibraryArrangement(
            [.group(LibraryArrangementGroup(id: 7, name: "Comics", libraries: [12, 13])), .library(11)],
            sourceID: sidebar.manga.sourceID
        )
        environment.reloadFromStore()
        try await eventually("The rows are not those of the new arrangement") {
            sidebar.elements.contains { $0.accessibilityLabel == "Comics" }
        }
        try await sidebar.settle(rows: 5)
        expect(["Comics", "Comics libraries", "Raw, in Comics", "Literature, in Comics", "Volumes"])
    }

    @Test func aSourcesNameOpensItAndItsChevronCollapsesIt() async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let sidebar = try await Sidebar(besidesOPDS: true)
        defer { sidebar.close() }
        let environment = sidebar.environment

        for source in environment.sources {
            environment.selectedDestination = .library(.all)
            let name = try await sidebar.element(source.name) { !$0.accessibilityTraits.contains(.selected) }
            #expect(name.accessibilityTraits.isSuperset(of: [.button, .header]))

            #expect(name.accessibilityActivate())
            let page = SidebarDestination.library(.source(sourceID: source.id))
            #expect(environment.selectedDestination == page)
            #expect(environment.isSidebarSectionExpanded(for: source.id))
            // All of a source has no row, so its name has the mark.
            try await eventually("A row is selected beside the name of \(source.name)") { sidebar.selectedRows == [] }
            // Home's section is collapsed by the time Comics Feed is opened.
            try await sidebar.settle(rows: source.kind == .taiyaku ? 7 : 3)
            #expect(sidebar.selectedRows == [])
            let marked = try await sidebar.element(source.name) { _ in true }
            #expect(marked.accessibilityTraits.contains(.selected))

            let chevron = try await sidebar.element("\(source.name) libraries") { $0.accessibilityValue == "Expanded" }
            #expect(chevron.accessibilityTraits.contains(.button))
            environment.selectedDestination = .library(.all)
            #expect(chevron.accessibilityActivate())
            _ = try await sidebar.element("\(source.name) libraries") { $0.accessibilityValue == "Collapsed" }
            #expect(environment.selectedDestination == .library(.all))
            environment.selectedDestination = page
            _ = try await sidebar.element(source.name) { $0.accessibilityTraits.contains(.selected) }
        }
    }

    @Test func aSourcesChevronStandsAboveItsGroups() async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let sidebar = try await Sidebar(besidesOPDS: true)
        defer { sidebar.close() }

        let group = try await sidebar.element("Manga libraries") { _ in true }
        let source = try await sidebar.element("Home libraries") { _ in true }

        #expect(source.accessibilityFrame.minX == group.accessibilityFrame.minX)
    }

    @Test func theOpenRowStaysSelectedWhenSectionsComeAndGo() async throws {
        let sidebar = try await Sidebar(besidesOPDS: true)
        defer { sidebar.close() }
        let environment = sidebar.environment
        let zines = try #require(environment.opdsLibraries.last)
        let home = sidebar.manga.sourceID
        // All Libraries, Home's four rows with Manga first, and Comics Feed's two with Zines last.
        for (scope, row, sections) in [
            (LibraryScope.taiyakuGroup(sourceID: home, groupID: sidebar.manga.id), 1, [
                (id: zines.sourceID, rows: 5, selected: [1]), (id: home, rows: 3, selected: []),
            ]),
            (.opdsLibrary(sourceID: zines.sourceID, libraryID: zines.id), 6, [
                (id: home, rows: 3, selected: [2]), (id: zines.sourceID, rows: 5, selected: []),
            ]),
        ] {
            environment.selectedDestination = .library(scope)
            try await sidebar.settle(rows: 7)
            #expect(sidebar.selectedRows == [row])

            for section in sections {
                environment.setSidebarSectionExpanded(false, for: section.id)
                try await sidebar.settle(rows: section.rows)
                #expect(sidebar.selectedRows == section.selected, "\(scope), \(section.id)")
                environment.setSidebarSectionExpanded(true, for: section.id)
                try await sidebar.settle(rows: 7)
                #expect(sidebar.selectedRows == [row], "\(scope), \(section.id) again")
            }
        }
    }

    @Test func aSourcesRowIsSelectedWhenOnlyTheOpenLibraryIsLeft() async throws {
        let sidebar = try await Sidebar(besidesOPDS: true)
        defer { sidebar.close() }
        let environment = sidebar.environment
        let comics = try #require(environment.opdsLibraries.first)
        let page = SidebarDestination.library(.opdsLibrary(sourceID: comics.sourceID, libraryID: comics.id))
        environment.selectedDestination = page
        try await sidebar.settle(rows: 7)
        #expect(sidebar.selectedRows == [5])

        try environment.catalogStore.finishCompleteCrawl(
            sourceID: comics.sourceID,
            goneVolumeIDs: [],
            openVolumeIDs: [],
            crawledLibraryIDs: [comics.id],
            crawledSeriesIDs: []
        )
        environment.reloadFromStore()

        // Comics Feed's own row stands in place of its section.
        try await sidebar.settle(rows: 6)
        try await eventually("The row of Comics Feed is not selected") { sidebar.selectedRows == [5] }
        // The list can write its selection back, which would close a series that is open on the page.
        #expect(environment.selectedDestination == page)
    }

    /// The app in a window as wide as an iPad's, whose one server has Volumes and Raw in the group Manga, and
    /// Literature after it. Comics Feed, an OPDS source with Comics and Zines, can stand below the server.
    @MainActor
    private final class Sidebar {
        let environment: AppEnvironment
        let manga: TaiyakuLibraryGroup
        private let stage: Stage
        private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1194, height: 834))

        init(besidesOPDS: Bool = false) async throws {
            let stage = try Stage()
            let environment = stage.environment
            let source = Source(id: "home", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://home.local"))
            try environment.catalogStore.upsertSources([source])
            try environment.catalogStore.upsertTaiyakuLibraries(
                sourceID: source.id,
                libraries: [(11, "Volumes"), (12, "Raw"), (13, "Literature")].map { id, name in
                    TaiyakuLibrary(
                        id: TaiyakuClient.libraryID(sourceID: source.id, remoteID: id),
                        sourceID: source.id, remoteID: id, name: name
                    )
                },
                seriesMemberships: [],
                volumeMemberships: []
            )
            _ = try environment.catalogStore.storeLibraryArrangement(
                [.group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [11, 12])), .library(13)],
                sourceID: source.id
            )
            if besidesOPDS {
                let feed = Source(id: "feed", kind: .opds, name: "Comics Feed")
                try environment.catalogStore.upsertSources([source, feed])
                try await environment.catalogStore.addCrawled(
                    series: [],
                    volumes: [],
                    sourceID: feed.id,
                    isComplete: true,
                    libraries: ["Comics", "Zines"].enumerated().map { index, name in
                        CoreModels.OPDSLibrary(
                            sourceID: feed.id, remoteKey: name.lowercased(), name: name, sortOrder: index
                        )
                    }
                )
            }
            environment.reloadFromStore()
            manga = try #require(environment.taiyakuLibraryGroups.first)
            self.stage = stage
            self.environment = environment

            window.traitOverrides.horizontalSizeClass = .regular
            window.traitOverrides.verticalSizeClass = .regular
            window.rootViewController = UIHostingController(
                rootView: RootNavigationView(environment: environment, initialColumnVisibility: .all)
            )
            window.makeKeyAndVisible()
        }

        func close() {
            window.isHidden = true
        }

        /// The sidebar's rows, once there are `count` of them and the list has settled. It can draw them all at one
        /// estimated height before it measures them, and drop the selection after it has drawn them.
        func rows(_ count: Int) async throws -> [UICollectionViewCell] {
            try await eventually("The sidebar does not have \(count) rows") { cells(ofLast: count) != nil }
            try await Task.sleep(for: .milliseconds(300))
            return try #require(cells(ofLast: count))
        }

        /// Which of the rows are selected, `nil` while there are not `count` of them.
        func selection(ofLast count: Int) -> [Bool]? {
            cells(ofLast: count)?.map(\.isSelected)
        }

        /// Waits until the sidebar has `count` rows in all of its sections, and has settled.
        func settle(rows count: Int) async throws {
            try await eventually("The sidebar does not have \(count) rows") { allRows.count == count }
            try await Task.sleep(for: .milliseconds(300))
        }

        /// The selected rows' places among all of the sidebar's rows.
        var selectedRows: [Int] {
            allRows.enumerated().filter(\.element.isSelected).map(\.offset)
        }

        private var allRows: [UICollectionViewCell] {
            window.layoutIfNeeded()
            guard let list = Self.list(in: window) else { return [] }
            return list.indexPathsForVisibleItems.sorted().compactMap(list.cellForItem)
        }

        /// What VoiceOver can reach in the sidebar's list and has a name, in its order.
        var elements: [NSObject] {
            window.layoutIfNeeded()
            return Self.list(in: window).map(AccessibilityAutomation.elements)?
                .filter { $0.accessibilityLabel != nil } ?? []
        }

        /// The element that VoiceOver calls `label`, once it is as `isReady` says.
        func element(_ label: String, isReady: (NSObject) -> Bool) async throws -> NSObject {
            func found() -> NSObject? {
                window.layoutIfNeeded()
                return AccessibilityAutomation.elements(in: window)
                    .first { $0.accessibilityLabel == label && isReady($0) }
            }
            try await eventually("There is no \(label)") { found() != nil }
            return try #require(found())
        }

        /// A heading can be an item of the list too, before the rows.
        private func cells(ofLast count: Int) -> [UICollectionViewCell]? {
            window.layoutIfNeeded()
            guard let list = Self.list(in: window), list.numberOfSections == 1,
                  case let items = list.numberOfItems(inSection: 0), items == count || items == count + 1
            else { return nil }
            let cells = (items - count..<items).compactMap { list.cellForItem(at: IndexPath(item: $0, section: 0)) }
            return cells.count == count ? cells : nil
        }

        private static func list(in view: UIView) -> UICollectionView? {
            (view as? UICollectionView) ?? view.subviews.lazy.compactMap(list).first
        }
    }
}
#endif
