import Foundation
import GRDB
import Testing
@testable import AppUI
import CoreModels
@testable import OPDSClient
import Storage
import TaiyakuAPI

/// What a refresh of an OPDS source may add to, change in and remove from the library.
@MainActor
struct OPDSRefreshTests {
    // MARK: - What a refresh that saw only part of the catalog leaves alone

    @Test("A list that cannot be read takes nothing out of the library", arguments: [
        CatalogServer.Answer.status(500),
        .status(404),
        .status(401),
        .failure(.networkConnectionLost),
        .failure(.timedOut),
        .feed("{\"metadata\":{\"title\":\"Cut off"),
    ])
    func unreadableList(answer: CatalogServer.Answer) async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b", "c"])
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b", "c"])

        library.server["/series/b"] = answer
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b", "c"])
        #expect(try library.volumeIDs(inSeries: "b") == ["b-1"])
    }

    @Test("A later page that cannot be read takes nothing out of the library")
    func unreadablePage() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a"], next: "/opds?page=2")
        library.server["/opds?page=2"] = .feed(CatalogServer.navigation(["b"], next: "/opds?page=3"))
        library.server["/opds?page=3"] = .feed(CatalogServer.navigation(["c"]))
        library.server["/series/b"] = .feed(CatalogServer.volumes(["b-1"], next: "/series/b?page=2"))
        library.server["/series/b?page=2"] = .feed(CatalogServer.volumes(["b-2"]))
        library.server["/series/c"] = .feed(CatalogServer.volumes(["c-1"]))
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b", "c"])

        library.server["/opds?page=3"] = .status(503)
        library.server["/series/b?page=2"] = .status(503)
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b", "c"])
        #expect(try library.volumeIDs(inSeries: "b") == ["b-1", "b-2"])
        #expect(library.series("b")?.volumeCount == 2)
    }

    @Test("The next page is read, however its feed writes that it is the next", arguments: [
        #""http://www.iana.org/assignments/relation/next""#, #""https://www.iana.org/assignments/relation/Next""#,
        #""NEXT""#, #""last next""#, #"["last","next"]"#, #"["last next"]"#,
        #"["last","http://www.iana.org/assignments/relation/next"]"#,
    ])
    func relationOfTheNextPage(rel: String) async throws {
        let library = try await OPDSLibrary()
        func page(_ names: [String], next: String?) -> CatalogServer.Answer {
            let link = next.map { #"{"rel":\#(rel),"href":"\#($0)","type":"application/opds+json"}"# } ?? ""
            return .feed(CatalogServer.navigation(names).replacingOccurrences(of: #""links":[]"#, with: #""links":[\#(link)]"#))
        }
        library.serveSeries(["a", "b"])
        library.server["/opds"] = page(["a"], next: "/opds?page=2")
        library.server["/opds?page=2"] = page(["b"], next: nil)
        for _ in 1...3 {
            try await library.refresh()
            #expect(library.seriesTitles == ["a", "b"])
        }
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("A link that its relation keeps from being read is so however the relation is written", arguments: [
        "start", "START", "http://www.iana.org/assignments/relation/start",
    ])
    func relationThatIsNoList(rel: String) async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a"])
        library.server["/opds"] = .feed(CatalogServer.navigation(
            ["a"], links: [("Home", "/home", #""rel":"\#(rel)","type":"application/opds+json""#)]
        ))
        try await library.refresh()
        #expect(library.server.requests.map(\.url?.path) == ["/opds", "/series/a"])
    }

    @Test("The relations of an Atom feed count by their full addresses too")
    func relationsInAtom() async throws {
        let library = try await OPDSLibrary()
        let iana = "http://www.iana.org/assignments/relation/"
        let atom = "application/atom+xml;profile=opds-catalog"
        func feed(_ content: String) -> CatalogServer.Answer {
            .page("<feed xmlns=\"http://www.w3.org/2005/Atom\"><id>f</id><title>Feed</title>\(content)</feed>", type: atom)
        }
        func series(_ name: String) -> String {
            """
            <entry><id>\(name)</id><title>\(name)</title>
             <link rel="\(iana)related" type="\(atom)" href="/elsewhere"/>
             <link rel="\(iana)subsection" type="\(atom)" href="/series/\(name)"/></entry>
            """
        }
        func volume(_ name: String) -> String {
            """
            <entry><id>\(name)</id><title>\(name)</title>
             <link rel="http://opds-spec.org/acquisition" type="application/x-cbz" href="/files/\(name).cbz"/></entry>
            """
        }
        library.server["/opds"] = feed(#"<link rel="\#(iana)next" type="\#(atom)" href="/opds?page=2"/>"# + series("a"))
        library.server["/opds?page=2"] = feed(series("b"))
        library.server["/series/a"] = feed(volume("a-1"))
        library.server["/series/b"] = feed(volume("b-1"))
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b"])
        #expect(try library.volumeIDs(inSeries: "b") == ["b-1"])
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("What a refresh does see is added and updated, though the rest could not be read")
    func partialRefreshAddsAndUpdates() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b"])
        try await library.refresh()

        library.serveSeries(["a", "b", "new"])
        library.server["/series/a"] = .feed(CatalogServer.volumes(["a-1", "a-2"]))
        library.server["/series/b"] = .status(500)
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b", "new"])
        #expect(try library.volumeIDs(inSeries: "a") == ["a-1", "a-2"])
    }

    @Test("A linked catalog that refuses or does not answer leaves the rest of the refresh alone", arguments: [
        CatalogServer.Answer.status(401), .status(403), .failure(.cannotConnectToHost),
    ])
    func linkedCatalogFails(answer: CatalogServer.Answer) async throws {
        let library = try await OPDSLibrary()
        let partner = CatalogServer()
        partner["/opds"] = answer
        library.serveSeries(["a", "b"])
        try await library.refresh()

        library.server["/opds"] = .feed(CatalogServer.navigation(
            ["a", "b", "new"],
            links: [("Partner", partner.url("/opds").absoluteString)]
        ))
        library.server["/series/new"] = .feed(CatalogServer.volumes(["new-1"]))
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b", "new"])
        #expect(partner.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
    }

    @Test("A linked catalog that fails is named", arguments: [
        (CatalogServer.Answer.status(503), "A linked catalog on <host> answered with error 503."),
        (.status(403), """
            This link leads to another server, <host>, which refused the request. If that is your own server under \
            another name, use that name in the source's address.
            """),
        (.feed(CatalogServer.signIn), "A linked catalog on <host> refused access."),
        (.feed("Not a feed"), "A linked catalog on <host> sent something that is not a catalog."),
        (.failure(.timedOut), "A linked catalog on <host> could not be read. "),
    ])
    func linkedCatalogIsNamed(answer: CatalogServer.Answer, reason: String) async throws {
        let library = try await OPDSLibrary()
        let partner = CatalogServer()
        partner["/opds"] = answer
        library.serveSeries(["a"])
        library.server["/opds"] = .feed(CatalogServer.navigation(
            ["a"], links: [("Partner", partner.url("/opds").absoluteString)]
        ))
        try await library.refresh()
        let message = try #require(library.environment.refreshNotices(for: .all).first?.message)
        let expected = reason.replacingOccurrences(of: "<host>", with: partner.host)
        #expect(message.contains("One list could not be read. \(expected)"))

        library.server["/opds"] = .feed(CatalogServer.navigation(["a", "b"]))
        library.server["/series/b"] = answer
        try await library.refresh()
        let later = try #require(library.environment.refreshNotices(for: .all).first?.message)
        #expect(!later.contains("inked") && !later.contains("another server"))
    }

    @Test("An answer that lists nothing leaves the library as it was, and is told", arguments: [
        #"{"metadata":{"title":"Feed"},"navigation":[]}"#, #"{"metadata":{}}"#,
    ], [false, true])
    func emptyCatalog(answer: String, hasOnlyEPUBs: Bool) async throws {
        let library = try await OPDSLibrary()
        library.server["/opds"] = .feed(answer)
        try await library.refresh()
        #expect(library.environment.refreshNotices(for: .all).isEmpty)

        library.serveSeries(["a", "b", "c"])
        if hasOnlyEPUBs {
            for name in ["a", "b", "c"] {
                library.server["/series/\(name)"] = .feed(CatalogServer.feed(volumes: [CatalogServer.epub("\(name)-1")]))
            }
        }
        try await library.refresh()
        library.server["/opds"] = .feed(answer)
        for _ in 1...3 {
            try await library.refresh()
            #expect(library.seriesTitles == ["a", "b", "c"])
            let notice = library.environment.refreshNotices(for: .all).first
            #expect(notice?.message.hasSuffix("""
                The server listed no books or comics, so nothing was removed. If the server really is empty, \
                delete this source.
                """) == true)
        }
    }

    @Test("A book without a file is no gap, so what the server dropped goes")
    func bookWithoutAFile() async throws {
        let library = try await OPDSLibrary()
        library.server["/opds"] = CatalogServer.atom([CatalogServer.atomList("a", "/a"), CatalogServer.atomList("b", "/b")])
        library.server["/a"] = CatalogServer.atom([CatalogServer.atomBook("a-1"), CatalogServer.atomBook("a-2")])
        library.server["/b"] = CatalogServer.atom([
            CatalogServer.atomBook("b-1"), CatalogServer.atomBook("only on paper", hasFile: false),
        ])
        try await library.refresh()
        library.server["/a"] = CatalogServer.atom([CatalogServer.atomBook("a-1")])
        try await library.refresh()
        try await library.refresh()
        #expect(try library.volumeIDs(inSeries: "a") == ["a-1"])
        #expect(try library.volumeIDs(inSeries: "b") == ["b-1"])
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("A sign-in document in place of the catalog is a failed sign-in", arguments: [
        CatalogServer.Answer.feed(CatalogServer.signIn),
        .page(#"{"title":"Sign in","links":[]}"#, type: "application/opds-authentication+json"),
    ])
    func signInDocumentAtTheRoot(answer: CatalogServer.Answer) async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b", "c"])
        try await library.refresh()
        library.server["/opds"] = answer
        for _ in 1...2 {
            await library.environment.refreshAllSources()
            #expect(library.seriesTitles == ["a", "b", "c"])
            let notice = library.environment.refreshNotices(for: .all).first
            #expect(notice?.title == "“Komga” could not be refreshed")
            #expect(notice?.message.hasSuffix("Authentication failed. Please check your OPDS credentials.") == true)
        }
    }

    @Test("A sign-in document in place of a list is a list that cannot be read")
    func signInDocumentInAList() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b", "c"])
        try await library.refresh()
        library.server["/series/b"] = .feed(CatalogServer.signIn)
        for _ in 1...2 {
            try await library.refresh()
            #expect(library.seriesTitles == ["a", "b", "c"])
            let notice = library.environment.refreshNotices(for: .all).first
            #expect(notice?.message.hasSuffix("One list could not be read. The server refused access.") == true)
        }
    }

    @Test("A list behind a link that the app cannot follow is a gap, and is told", arguments: [
        #""type":"text/html""#, #""type":"application/opds-publication+json""#, #""rel":"alternate""#,
        #""rel":"first""#, #""rel":"http://opds-spec.org/shelf""#, #""templated":true"#,
    ])
    func linkThatCannotBeFollowed(attribute: String) async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b"])
        try await library.refresh()
        library.server["/opds"] = .feed(CatalogServer.navigation(["a"], links: [("b", "/series/b", attribute)]))
        for _ in 1...2 {
            try await library.refresh()
            #expect(library.seriesTitles == ["a", "b"])
            let notice = library.environment.refreshNotices(for: .all).first
            #expect(notice?.message.hasSuffix("The app cannot open one or more lists of this catalog.") == true)
        }
    }

    @Test("A list typed as plain JSON is read")
    func plainJSONLink() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b"])
        library.server["/opds"] = .feed(CatalogServer.navigation(
            ["a"], links: [("b", "/series/b", #""type":"application/json""#)]
        ))
        library.server["/series/b"] = .page(CatalogServer.volumes(["b-1"]), type: "application/json")
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b"])
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("A group that shows only some of its entries, without a link to the others, is a gap and is told")
    func groupCutOff() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b", "c"])
        try await library.refresh()
        library.server["/opds"] = .feed("""
        {"metadata":{"title":"Home"},"links":[],"groups":[{"metadata":{"title":"Manga","numberOfItems":3},
         "navigation":[{"title":"a","href":"/series/a","type":"application/opds+json"}]}]}
        """)
        for _ in 1...2 {
            try await library.refresh()
            #expect(library.seriesTitles == ["a", "b", "c"])
            #expect(library.environment.refreshNotices(for: .all).count == 1)
        }
    }

    @Test("A partial refresh neither moves a volume to another series nor deletes the series it left")
    func partialRefreshMovesNothing() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b"])
        library.server["/opds"] = .feed(CatalogServer.navigation(["a", "b"], links: [("Staff picks", "/picks")]))
        library.server["/picks"] = .feed(CatalogServer.volumes(["a-1"]))
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b"])
        library.server["/series/a"] = .status(500)
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b"])
        #expect(try library.volumeIDs(inSeries: "a") == ["a-1"])
        #expect(library.series("a")?.volumeCount == 1)
    }

    @Test("A refresh that reads a list late adds what is new and says nothing, and leaves the rest to the next one")
    func listReadLate() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b", "c"])
        library.server["/series/a"] = .feed(CatalogServer.volumes(["a-1", "a-2"]))
        library.server["/series/b"] = .feed(CatalogServer.volumes(["b-1", "b-2"]))
        try await library.refresh()
        library.server["/series/b"] = .feed(CatalogServer.volumes(["b-1"]))
        try await library.refresh()
        #expect(try library.volumeIDs(inSeries: "b") == ["b-1", "b-2"])

        // The series that lists a book first is the one it belongs to, and "b" is read before "a" now.
        library.server["/series/a"] = .feed(CatalogServer.volumes(["a-1", "a-3"]))
        library.server["/series/b"] = .feed(CatalogServer.volumes(["b-1", "a-1"]))
        library.server["/series/c"] = .feed(CatalogServer.volumes(["c-1", "a-2"]))
        library.server.dropRequests(for: "/series/a", count: 2)
        let requestCount = library.server.requests.count
        try await library.refresh()
        #expect(library.server.requests.count == requestCount + 4 + 2)
        #expect(try library.volumeIDs(inSeries: "a") == ["a-1", "a-2", "a-3"])
        #expect(try library.volumeIDs(inSeries: "b") == ["b-1", "b-2"])
        #expect(try library.volumeIDs(inSeries: "c") == ["c-1"])
        #expect(library.environment.refreshProblem(of: library.source) == nil)
        #expect(library.environment.lastErrorMessage == nil)

        try await library.refresh()
        #expect(try library.volumeIDs(inSeries: "a") == ["a-1", "a-3"])
        #expect(try library.volumeIDs(inSeries: "b") == ["b-1"])
        #expect(try library.volumeIDs(inSeries: "c") == ["a-2", "c-1"])
    }

    @Test("A catalog that lists nothing is told, also when one of its lists was read late")
    func emptyCatalogReadLate() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a"])
        try await library.refresh()
        library.server["/series/a"] = .feed(CatalogServer.volumes([]))
        library.server.dropRequests(for: "/series/a", count: 2)
        try await library.refresh()
        #expect(library.seriesTitles == ["a"])
        let notice = try #require(library.environment.refreshNotices(for: .all).first)
        #expect(notice.message.contains("The server listed no books or comics, so nothing was removed."))
    }

    // MARK: - What two complete refreshes in a row did not find

    @Test("What the server dropped goes with the second complete refresh that misses it")
    func secondCompleteRefreshRemoves() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b"])
        library.server["/series/a"] = .feed(CatalogServer.volumes(["a-1", "a-2"]))
        try await library.refresh()

        library.serveSeries(["a"])
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b"])
        #expect(try library.volumeIDs(inSeries: "a") == ["a-1", "a-2"])
        #expect(library.series("a")?.volumeCount == 2)
        #expect(library.environment.refreshNotices(for: .all).isEmpty)

        // Another launch of the app knows what was missed before.
        let relaunched = AppEnvironment(
            database: library.environment.database, credentials: library.environment.credentials,
            userDefaults: library.defaults, urlSession: CatalogServer.session()
        )
        try await relaunched.refreshSource(library.source)
        #expect(relaunched.series.map(\.title) == ["a"])
        library.environment.reloadFromStore()
        #expect(try library.volumeIDs(inSeries: "a") == ["a-1"])
        #expect(library.series("a")?.volumeCount == 1)
    }

    @Test("A page that moves up while the catalog is read costs no series")
    func pagesShiftDuringRefresh() async throws {
        let library = try await OPDSLibrary()
        func servePages(_ pages: [[String]]) {
            for (index, names) in pages.enumerated() {
                let next = index + 1 < pages.count ? "/opds?page=\(index + 1)" : nil
                library.server[index == 0 ? "/opds" : "/opds?page=\(index)"] = .feed(
                    CatalogServer.navigation(names, next: next)
                )
            }
        }
        library.serveSeries(["a", "b", "c", "d", "e"])
        servePages([["a", "b"], ["c", "d"], ["e"]])
        try await library.refresh()

        // The server drops "a" after its page was read, and "c" moves to that page.
        servePages([["a", "b"], ["d", "e"]])
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b", "c", "d", "e"])
        servePages([["b", "c"], ["d", "e"]])
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b", "c", "d", "e"])
        try await library.refresh()
        #expect(library.seriesTitles == ["b", "c", "d", "e"])
    }

    @Test("A refresh that was not complete counts neither as a miss nor as a sighting of what it did not list", arguments: [
        CatalogServer.Answer.status(500), .failure(.cancelled),
    ])
    func missesAroundAnIncompleteRefresh(answer: CatalogServer.Answer) async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b"])
        try await library.refresh()
        for path in ["/series/a", "/opds"] {
            library.serveSeries(["a", "b"])
            try await library.refresh()
            library.serveSeries(["a"])
            library.server[path] = answer
            for _ in 1...3 { try? await library.refresh() }
            #expect(library.seriesTitles == ["a", "b"])

            library.serveSeries(["a"])
            try await library.refresh()
            #expect(library.seriesTitles == ["a", "b"])
            library.server[path] = answer
            try? await library.refresh()
            #expect(library.seriesTitles == ["a", "b"])
            library.serveSeries(["a"])
            try await library.refresh()
            #expect(library.seriesTitles == ["a"])
        }
    }

    @Test("A volume that turns up again starts over", arguments: [false, true])
    func sightingBetweenMisses(isPartial: Bool) async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b", "c"])
        try await library.refresh()
        library.serveSeries(["a", "c"])
        try await library.refresh()
        library.serveSeries(["a", "b", "c"])
        if isPartial {
            library.server["/series/c"] = .status(500)
        }
        try await library.refresh()
        library.serveSeries(["a", "c"])
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b", "c"])
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "c"])
    }

    @Test("What was missed before a source was edited does not count after it")
    func editBetweenMisses() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b"])
        try await library.refresh()
        library.serveSeries(["a"])
        try await library.refresh()
        try await library.environment.saveSource(
            existingID: library.source.id, kind: .opds, name: "Home", baseURL: library.source.baseURL,
            sourceCredentials: nil, replaceCredentials: false
        )
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b"])
        try await library.refresh()
        #expect(library.seriesTitles == ["a"])
    }

    // MARK: - What the person has touched

    @Test("The volume that is open stays when the server no longer lists it", arguments: [false, true])
    func openVolume(wasReachedFromAnother: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a", "b", "c"])
        try await library.refresh()
        let id = library.volumeID("a-1")
        let opened = library.volumeID(wasReachedFromAnother ? "c-1" : "a-1")
        let volume = try #require(try environment.catalogStore.fetchVolume(id: opened))
        environment.openReader(volume: volume)
        if wasReachedFromAnother {
            environment.volumeIDReachedInReader = id
        }
        library.serveSeries(["b"])
        try await library.refresh()
        try await library.refresh()
        #expect(library.seriesTitles == (wasReachedFromAnother ? ["a", "b", "c"] : ["a", "b"]))
        try environment.progressStore.saveProgress(
            ReadingProgress(volumeID: id, editionKey: "default", pageIndex: 4, totalPages: 10, isCompleted: false)
        )
        environment.finishReaderSession(seriesID: volume.seriesID)
        #expect(environment.continueReading.map(\.id) == [id])

        // Closed at its first page, such a volume goes.
        environment.volumeIDReachedInReader = library.volumeID("c-1")
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b"])
    }

    @Test("A download and a first page turn during the refresh that would remove their volumes keep them")
    func volumesTakenIntoUseDuringRefresh() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b", "c", "d"])
        try await library.refresh()
        library.serveSeries(["a"])
        try await library.refresh()
        let gate = library.server.hold("/series/a")
        let refresh = Task { try await library.refresh() }
        await gate.reached()
        try library.environment.downloadStore.enqueue(
            sourceID: library.source.id, volumeID: library.volumeID("b-1"), editionKey: "default"
        )
        try library.environment.progressStore.saveProgress(ReadingProgress(
            volumeID: library.volumeID("c-1"), editionKey: "default", pageIndex: 1, totalPages: 10, isCompleted: false
        ))
        gate.open()
        try await refresh.value
        #expect(library.seriesTitles == ["a", "b", "c"])
    }

    @Test("A volume with a download or reading progress stays when the server no longer lists it")
    func volumesInUse() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b"])
        let states: [(String, DownloadState)] = [
            ("queued", .queued),
            ("loading", .downloading(bytesReceived: 1, totalBytes: 2)),
            ("paused", .paused),
            ("done", .completed(localPath: "/tmp/done.cbz", byteSize: 1)),
            ("failed", .failed(reason: "Offline")),
        ]
        let books: [(String, BookLocator)] = [
            ("chapter", BookLocator(chapterIndex: 1, chapterProgress: 0, bookProgress: 0)),
            ("started", BookLocator(chapterIndex: 0, chapterProgress: 0.25, bookProgress: 0)),
            ("opened", BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0)),
        ]
        let names = states.map(\.0) + ["read", "finished", "untouched"] + books.map(\.0)
        library.server["/series/a"] = .feed(CatalogServer.volumes(names))
        try await library.refresh()

        for (name, state) in states {
            try library.environment.downloadStore.updateState(
                sourceID: library.source.id, volumeID: library.volumeID(name), editionKey: "default", state: state
            )
        }
        for (name, page, isCompleted) in [("read", 3, false), ("finished", 9, true)] {
            try library.environment.progressStore.saveProgress(ReadingProgress(
                volumeID: library.volumeID(name), editionKey: "default",
                pageIndex: page, totalPages: 10, isCompleted: isCompleted
            ))
        }

        for (name, locator) in books {
            try library.environment.progressStore.saveProgress(ReadingProgress(
                volumeID: library.volumeID(name), editionKey: "default", pageIndex: 0, totalPages: 10,
                isCompleted: false, bookLocator: locator
            ))
        }

        library.serveSeries(["b"])
        try await library.refresh()
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b"])
        let kept = names.filter { !["untouched", "opened"].contains($0) }
        #expect(try library.volumeIDs(inSeries: "a") == kept.sorted())
        #expect(library.series("a")?.volumeCount == 9)
        #expect(library.environment.continueReading.map(\.id).contains(library.volumeID("read")))
        let done = try #require(try library.environment.catalogStore.fetchVolume(id: library.volumeID("done")))
        #expect(done.editions.map(\.key) == ["default"])

        // Without its download, and marked as unread, such a volume goes with the next refresh.
        try library.environment.downloadStore.deleteDownloadFileRecord(
            sourceID: library.source.id, volumeID: library.volumeID("done"), editionKey: "default"
        )
        let read = try #require(try library.environment.catalogStore.fetchVolume(id: library.volumeID("read")))
        library.environment.markVolume(read, completed: false)
        try await library.refresh()
        #expect(try library.volumeIDs(inSeries: "a") == [
            "chapter", "failed", "finished", "loading", "paused", "queued", "started",
        ])
    }

    @Test("A volume that turns up without its series, while a list cannot be read, stays in its series")
    func volumeSeenWithoutItsSeries() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a"])
        library.server["/opds"] = .feed(CatalogServer.feed(
            volumes: [CatalogServer.volume("a-1"), CatalogServer.volume("single")],
            links: [("a", "/series/a")]
        ))
        library.server["/series/a"] = .feed(CatalogServer.volumes(["a-1", "a-2"]))
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "single"])

        library.server["/series/a"] = .status(500)
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "single"])
        #expect(try library.volumeIDs(inSeries: "a") == ["a-1", "a-2"])

        // The server did take it out of the series.
        library.server["/series/a"] = .feed(CatalogServer.volumes(["a-2"]))
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "a-1", "single"])
        #expect(library.series("a")?.volumeCount == 1)
    }

    // MARK: - Lists beside the one that is read

    @Test("Lists of any name are read, but only once and only for what is in no other")
    func listsOfUnknownNames() async throws {
        let library = try await OPDSLibrary()
        library.server["/opds"] = .feed(CatalogServer.feed(
            volumes: [], links: [("Books", "/books"), ("Comics", "/comics"), ("Magazines", "/mags")]
        ))
        library.server["/books"] = .feed(CatalogServer.volumes(["book"]))
        library.server["/comics"] = .feed(CatalogServer.volumes(["comic", "book"]))
        library.server["/mags"] = .feed(CatalogServer.volumes(["mag"], links: [("Comics", "/comics")]))
        try await library.refresh()
        #expect(library.seriesTitles == ["book", "comic", "mag"])
        #expect(library.environment.series.allSatisfy { $0.itemKind == .book })
        #expect(library.server.requests.count == 4)
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("A list beside the one of all series gives no series its name, and takes none from a series")
    func listsBesideAllSeries() async throws {
        let library = try await OPDSLibrary()
        library.server["/opds"] = .feed(CatalogServer.feed(volumes: [], links: [
            ("Batman", "/series/Batman"), ("Authors", "/authors"), ("Series", "/all"), ("On Deck", "/deck"),
        ]))
        library.server["/all"] = .feed(CatalogServer.navigation(["Akira"], next: "/all?page=2"))
        library.server["/all?page=2"] = .feed(CatalogServer.navigation(["Batman"]))
        library.server["/series/Akira"] = .feed(CatalogServer.volumes(["akira-1"]))
        library.server["/series/Batman"] = .feed(CatalogServer.volumes(["batman-1", "batman-2"]))
        library.server["/authors"] = .feed(CatalogServer.feed(volumes: [], links: [("Asimov", "/authors/asimov")]))
        library.server["/authors/asimov"] = .feed(CatalogServer.volumes(["loose", "akira-1"]))
        try await library.refresh()
        #expect(library.seriesTitles == ["Akira", "Batman", "loose"])
        #expect(try library.volumeIDs(inSeries: "Batman") == ["batman-1", "batman-2"])
        #expect(library.server.requests.count == 7)

        // A list of all series names them wherever it is.
        library.server["/authors"] = .feed(CatalogServer.feed(volumes: [], links: [("All Series", "/authors/series")]))
        library.server["/authors/series"] = .feed(CatalogServer.navigation(["Dune"]))
        library.server["/series/Dune"] = .feed(CatalogServer.volumes(["dune-1"]))
        try await library.refresh()
        #expect(library.seriesTitles == ["Akira", "Batman", "Dune", "loose"])
    }

    @Test("A list of all books beside the one of all series shows a book that is in no series", arguments: [
        ("Books", "/books"), ("All books", "/all"), ("Bücher von A bis Z", "/opds/books"), ("Works", "/works"),
    ])
    func allBooksBesideAllSeries(title: String, path: String) async throws {
        let library = try await OPDSLibrary()
        library.server["/all-series"] = .feed(CatalogServer.navigation(["Akira"]))
        library.server["/series/Akira"] = .feed(CatalogServer.volumes(["akira-1"]))
        library.server[path] = .feed(CatalogServer.feed(volumes: [], links: [("A", "/letter/a")]))
        library.server["/letter/a"] = .feed(CatalogServer.volumes(["akira-1", "loose"]))
        let asLink = CatalogServer.feed(volumes: [], links: [("Series", "/all-series"), (title, path)])
        let asGroup = """
        {"metadata":{"title":"Home"},"links":[],
         "navigation":[{"title":"Series","href":"/all-series","type":"application/opds+json"}],
         "groups":[{"metadata":{"title":"\(title)","numberOfItems":2},
          "links":[{"rel":"self","href":"\(path)","type":"application/opds+json"}],
          "publications":[\(CatalogServer.volume("akira-1"))]}]}
        """
        for root in [asLink, asGroup] {
            library.server["/opds"] = .feed(root)
            let before = library.server.requests.count
            try await library.refresh()
            #expect(library.seriesTitles == ["Akira", "loose"])
            #expect(library.series("loose")?.itemKind == .book)
            let paths = library.server.requests[before...].map { $0.url?.path }
            #expect(paths == ["/opds", "/all-series", "/series/Akira", path, "/letter/a"])
            #expect(library.environment.refreshNotices(for: .all).isEmpty)
        }
    }

    @Test("Below a list of unknown name each list is a series, whatever stands beside it", arguments: [
        "Novels", "Books", "Series",
    ])
    func directories(first: String) async throws {
        let library = try await OPDSLibrary()
        let names = [first, "Comics", "Magazines"]
        library.server["/opds"] = .feed(CatalogServer.feed(volumes: [], links: names.map { ($0, "/\($0)") }))
        for name in names {
            let series = ["\(name) one", "\(name) two"]
            library.server["/\(name)"] = .feed(CatalogServer.navigation(series))
            for title in series {
                library.server["/series/\(title)"] = .feed(CatalogServer.volumes(["\(title) 1", "\(title) 2"]))
            }
        }
        try await library.refresh()
        #expect(library.seriesTitles == names.flatMap { ["\($0) one", "\($0) two"] }.sorted())
        #expect(library.environment.series.allSatisfy { $0.itemKind == .series && $0.volumeCount == 2 })
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("A series that a list of unknown name and one of all books lead to keeps its name")
    func seriesInAListOfAllBooks() async throws {
        let library = try await OPDSLibrary()
        library.server["/opds"] = .feed(CatalogServer.feed(
            volumes: [], links: [("All Series", "/all"), ("Books", "/books"), ("Comics", "/comics")]
        ))
        library.server["/all"] = .feed(CatalogServer.navigation([]))
        library.server["/books"] = .feed(CatalogServer.navigation(["Batman"]))
        library.server["/comics"] = .feed(CatalogServer.navigation(["Batman"]))
        library.server["/series/Batman"] = .feed(CatalogServer.volumes(["batman-1"]))
        try await library.refresh()
        #expect(library.seriesTitles == ["Batman"])
    }

    @Test("Below a group of unknown name each list is a series too")
    func groupOfSeriesBesideAllSeries() async throws {
        let library = try await OPDSLibrary()
        library.server["/all"] = .feed(CatalogServer.navigation(["Akira"]))
        library.server["/comics"] = .feed(CatalogServer.navigation(["Batman", "Saga"]))
        for name in ["Akira", "Batman", "Saga"] {
            library.server["/series/\(name)"] = .feed(CatalogServer.volumes(["\(name) 1"]))
        }
        library.server["/opds"] = .feed("""
        {"metadata":{"title":"Home"},"links":[],
         "navigation":[{"title":"All Series","href":"/all","type":"application/opds+json"}],
         "groups":[{"metadata":{"title":"Comics","numberOfItems":2},
          "links":[{"rel":"self","href":"/comics","type":"application/opds+json"}],
          "navigation":[{"title":"Batman","href":"/series/Batman","type":"application/opds+json"}]}]}
        """)
        try await library.refresh()
        #expect(library.seriesTitles == ["Akira", "Batman", "Saga"])
        #expect(library.environment.series.allSatisfy { $0.itemKind == .series })
    }

    @Test("A directory that is called like a list by author is read, though there is one called Books", arguments: [
        "/opds", "/shared",
    ])
    func directoriesCalledLikeLists(parent: String) async throws {
        let library = try await OPDSLibrary()
        let names = ["Books", "authors", "new", "Collections"]
        library.server["/opds"] = .feed(CatalogServer.feed(volumes: [], links: [("shared", "/shared")]))
        library.server[parent] = .feed(CatalogServer.feed(volumes: [], links: names.map { ($0, "/\($0)") }))
        for name in names {
            library.server["/\(name)"] = .feed(CatalogServer.navigation(["\(name) one"]))
            library.server["/series/\(name) one"] = .feed(CatalogServer.volumes(["\(name) 1"]))
        }
        try await library.refresh()
        #expect(library.seriesTitles == names.map { "\($0) one" }.sorted())
    }

    @Test("Where no list holds every book, those by author or tag are read, and name no series", arguments: [false, true])
    func listsByAuthorAlone(hasSeries: Bool) async throws {
        let library = try await OPDSLibrary()
        library.server["/opds"] = .feed(CatalogServer.feed(volumes: [], links: [
            ("Autoren", "/opds/author"), ("Publishers", "/opds/publisher"),
        ] + (hasSeries ? [("Serien", "/opds/series")] : [])))
        library.server["/opds/series"] = .feed(CatalogServer.navigation(["Dune"]))
        library.server["/series/Dune"] = .feed(CatalogServer.volumes(["dune-1"]))
        library.server["/opds/author"] = .feed(CatalogServer.feed(volumes: [], links: [("H", "/opds/author/letter/H")]))
        library.server["/opds/author/letter/H"] = .feed(CatalogServer.feed(volumes: [], links: [("Herbert", "/opds/author/1")]))
        library.server["/opds/author/1"] = .feed(CatalogServer.volumes(["dune-1", "soul-catcher"]))
        library.server["/opds/publisher"] = .feed(CatalogServer.feed(volumes: [], links: [("Ace", "/opds/publisher/1")]))
        library.server["/opds/publisher/1"] = .feed(CatalogServer.volumes(["anonymous"]))
        try await library.refresh()
        #expect(library.seriesTitles == ["anonymous", hasSeries ? "Dune" : "dune-1", "soul-catcher"].sorted())
        #expect(library.environment.series.filter { $0.itemKind == .series }.map(\.title) == (hasSeries ? ["Dune"] : []))
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    @Test(
        "A group of authors names no series, and is left out when there is a list of all books",
        arguments: [false, true], [false, true]
    )
    func groupOfAuthors(hasAllBooks: Bool, hasSeries: Bool) async throws {
        let library = try await OPDSLibrary()
        func group(_ title: String, _ path: String, _ entries: String) -> String {
            """
            {"metadata":{"title":"\(title)","numberOfItems":2},\(entries),
             "links":[{"rel":"self","href":"\(path)","type":"application/opds+json"}]}
            """
        }
        let authors = #""navigation":[{"title":"Herbert","href":"/people/1","type":"application/opds+json"}]"#
        let groups = [group("People", "/authors", authors)]
            + (hasAllBooks ? [group("Everything", "/books", #""publications":[]"#)] : [])
        let series = #"{"title":"Series","href":"/all","type":"application/opds+json"}"#
        library.server["/opds"] = .feed("""
        {"metadata":{"title":"Home"},"links":[],"navigation":[\(hasSeries ? series : "")],
         "groups":[\(groups.joined(separator: ","))]}
        """)
        library.server["/all"] = .feed(CatalogServer.navigation([]))
        library.server["/authors"] = .feed(CatalogServer.feed(
            volumes: [], links: [("Herbert", "/people/1"), ("Asimov", "/people/2")]
        ))
        library.server["/people/1"] = .feed(CatalogServer.volumes(["herbert"]))
        library.server["/people/2"] = .feed(CatalogServer.volumes(["asimov"]))
        library.server["/books"] = .feed(CatalogServer.feed(volumes: [], links: [("All", "/books/all")]))
        library.server["/books/all"] = .feed(CatalogServer.volumes(["asimov", "herbert"]))
        try await library.refresh()
        #expect(library.seriesTitles == ["asimov", "herbert"])
        #expect(library.environment.series.allSatisfy { $0.itemKind == .book })
        #expect(library.server.requests.count == (hasAllBooks ? 3 : 4) + (hasSeries ? 1 : 0))
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("A list by author on another server is read, though the source has a list of all books")
    func listByAuthorOnAnotherServer() async throws {
        let library = try await OPDSLibrary()
        let other = CatalogServer()
        library.server["/opds"] = .feed(CatalogServer.feed(volumes: [], links: [
            ("Series", "/all"), ("All books", "/books"), ("Authors", "/authors"),
            ("Public authors", other.url("/authors").absoluteString),
        ]))
        library.server["/all"] = .feed(CatalogServer.navigation([]))
        library.server["/books"] = .feed(CatalogServer.volumes(["mine"]))
        other["/authors"] = .feed(CatalogServer.volumes(["public"]))
        try await library.refresh()
        #expect(library.seriesTitles == ["mine", "public"])
        #expect(library.server.requests.count == 3)
    }

    /// Transcribed from calibre's src/calibre/srv/opds.py: opds(), get_navcatalog, opds_categorygroup and
    /// opds_category. It answers in JSON and in Atom, and lists a library below itself.
    @Test("Calibre is asked for its series and one list of all books", arguments: [false, true], [false, true])
    func calibre(inJSON: Bool, hasSeries: Bool) async throws {
        let library = try await OPDSLibrary()
        let query = "?library_id=L"
        func address(_ parts: String...) -> String {
            parts[0] + parts.dropFirst().map { "/" + $0.utf8.map { String(format: "%02x", $0) }.joined() }.joined() + query
        }
        func feed(lists: [(String, String)] = [], books: [String] = []) -> CatalogServer.Answer {
            guard inJSON else {
                return CatalogServer.atom(lists.map(CatalogServer.atomList) + books.map { CatalogServer.atomBook($0) })
            }
            let publications = books.map { name in
                guard name.hasPrefix("Dune") else { return CatalogServer.epub(name) }
                return CatalogServer.epub(name).replacingOccurrences(
                    of: #"\#(name)"},"#, with: #"\#(name)","belongsTo":{"series":{"name":"Dune","position":1.0}}},"#
                )
            }
            return .feed(CatalogServer.feed(volumes: publications, links: lists))
        }
        func serve(_ books: [String]) {
            let names = [("Autoren", "Nauthors"), ("Verlag", "Npublisher"), ("Schlagwörter", "Ntags"), ("Genre", "N#genre")]
                + (hasSeries ? [("Serien", "Nseries")] : [])
            let lists = ([("Neueste", "Onewest"), ("Titel", "Otitle")] + names).map {
                ("Nach \($0.0)", address("/opds/navcatalog", $0.1))
            }
            let root = feed(lists: lists + [("Bibliothek: L", "/opds" + query)])
            library.server["/opds"] = root
            library.server["/opds" + query] = root
            library.server[address("/opds/navcatalog", "Onewest")] = feed(books: books.reversed())
            library.server[address("/opds/navcatalog", "Otitle")] = feed(books: books)
            library.server[address("/opds/navcatalog", "Nseries")] = feed(
                lists: [("D", address("/opds/categorygroup", "series", "D"))]
            )
            library.server[address("/opds/categorygroup", "series", "D")] = feed(
                lists: [("Dune", address("/opds/category", "series", "I1:series"))]
            )
            library.server[address("/opds/category", "series", "I1:series")] = feed(
                books: books.filter { $0.hasPrefix("Dune") }
            )
        }
        serve(["Dracula", "Dune 1", "Dune 2", "Emma"])
        try await library.refresh()
        let hasDune = hasSeries || inJSON
        #expect(library.seriesTitles == ["Dracula"] + (hasDune ? ["Dune"] : ["Dune 1", "Dune 2"]) + ["Emma"])
        #expect(library.series("Emma")?.itemKind == .book)
        if hasDune {
            #expect(library.series("Dune")?.itemKind == .series)
            #expect(try library.volumeIDs(inSeries: "Dune") == ["Dune 1", "Dune 2"])
        }
        let paths = library.server.requests.map { $0.url?.path }
        #expect(paths.count == (hasSeries ? 7 : 4))
        // The newest books are read only to see what is new.
        #expect(paths.last == library.server.url(address("/opds/navcatalog", "Onewest")).path)
        if hasSeries {
            // All books come after the series, so that a series is read under its own name.
            #expect(paths.dropLast().last == library.server.url(address("/opds/navcatalog", "Otitle")).path)
        }

        serve(["Dune 1", "Emma"])
        try await library.refresh()
        try await library.refresh()
        #expect(library.seriesTitles == [hasDune ? "Dune" : "Dune 1", "Emma"])
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    /// Transcribed from calibre-web's cps/templates/index.xml and cps/opds.py. A person can switch each list
    /// off but the first.
    @Test("Calibre-Web is asked for its series and its list of all books", arguments: [
        false, true,
    ], ["Bücher von A bis Z", "Books"])
    func calibreWeb(hasSeries: Bool, titleOfAllBooks: String) async throws {
        let library = try await OPDSLibrary()
        let lists = [
            (titleOfAllBooks, "books"), ("Beliebte Bücher", "hot"), ("Bestbewertete Bücher", "rated"),
            ("Kürzlich hinzugefügt", "new"), ("Zufällige Bücher", "discover"), ("Gelesen", "readbooks"),
            ("Ungelesen", "unreadbooks"), ("Autoren", "author"), ("Publishers", "publisher"), ("Kategorien", "category"),
            ("Serien", "series"), ("Sprachen", "language"), ("Bewertungen", "ratings"), ("Formate", "formats"),
            ("Bücherregale", "shelfindex"),
        ].filter { hasSeries || $0.1 != "series" }
        library.server["/opds"] = CatalogServer.atom(lists.map { CatalogServer.atomList($0.0, "/opds/\($0.1)") })
        library.server["/opds/books"] = CatalogServer.atom([CatalogServer.atomList("Alle", "/opds/books/letter/00")])
        library.server["/opds/books/letter/00"] = CatalogServer.atom(["Dune 1", "Emma"].map { CatalogServer.atomBook($0) })
        library.server["/opds/series"] = CatalogServer.atom([CatalogServer.atomList("Alle", "/opds/series/letter/00")])
        library.server["/opds/series/letter/00"] = CatalogServer.atom([CatalogServer.atomList("Dune", "/opds/series/1")])
        library.server["/opds/series/1"] = CatalogServer.atom([CatalogServer.atomBook("Dune 1")])
        try await library.refresh()
        #expect(library.seriesTitles == [hasSeries ? "Dune" : "Dune 1", "Emma"])
        #expect(library.series("Emma")?.itemKind == .book)
        // With the newest books, which are read only to see what is new.
        #expect(library.server.requests.count == (hasSeries ? 7 : 4))
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("A series keeps its name in a list that Calibre-Web splits by letter, though a list could have that name too", arguments: [
        ["Dune", "Hot"], ["Books", "Collections", "Dune"], ["All Series", "Dune", "Latest", "Series"],
    ])
    func seriesUnderALetter(series: [String]) async throws {
        let library = try await OPDSLibrary()
        let letters = Dictionary(grouping: series) { String($0.prefix(1)) }.merging(["00": series]) { $1 }
        func address(_ name: String) -> String { "/opds/series/\(series.firstIndex(of: name)! + 1)" }
        library.server["/opds"] = CatalogServer.atom([
            CatalogServer.atomList("Alphabetical Books", "/opds/books"), CatalogServer.atomList("Series", "/opds/series"),
        ])
        library.server["/opds/books"] = CatalogServer.atom([CatalogServer.atomList("All", "/opds/books/letter/00")])
        library.server["/opds/books/letter/00"] = CatalogServer.atom((series + ["Emma"]).map { CatalogServer.atomBook("\($0) 1") })
        library.server["/opds/series"] = CatalogServer.atom(letters.keys.sorted().map {
            CatalogServer.atomList($0 == "00" ? "All" : $0, "/opds/series/letter/\($0)")
        })
        for (letter, names) in letters {
            library.server["/opds/series/letter/\(letter)"] = CatalogServer.atom(names.map {
                CatalogServer.atomList($0, address($0))
            })
        }
        for name in series {
            library.server[address(name)] = CatalogServer.atom([CatalogServer.atomBook("\(name) 1")])
        }
        try await library.refresh()
        #expect(library.seriesTitles == (series + ["Emma 1"]).sorted())
        for name in series {
            #expect(try library.volumeIDs(inSeries: name) == ["\(name) 1"])
        }
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    /// Transcribed from libraries_body and library_works in crates/taiyaku-serve/src/opds.rs.
    @Test("The works of a Taiyaku server keep their names when the source has the address of its libraries", arguments: [
        ["Books"], ["Novels"], ["Latest", "On Deck"], ["Books", "Reading List"], ["Series"], ["All Series", "Latest"],
    ])
    func addressOfTheLibraries(names: [String]) async throws {
        let library = try await OPDSLibrary()
        let base = "/opds/v1.2"
        func slug(_ work: String) -> String { work.lowercased().replacingOccurrences(of: " ", with: "-") }
        let libraries = [("Manga", ["Berserk", "Hot"]), ("Comics", ["Batman"])] + names.map { ($0, ["In \($0)"]) }
        library.server["\(base)/libraries"] = CatalogServer.atom(libraries.enumerated().map { index, library in
            CatalogServer.atomList(library.0, "\(base)/libraries/\(index + 1)/works", id: "taiyaku:library:\(index + 1)")
        })
        for (index, (_, works)) in libraries.enumerated() {
            library.server["\(base)/libraries/\(index + 1)/works"] = CatalogServer.atom(works.map {
                CatalogServer.atomList($0, "\(base)/works/\(slug($0))", id: "taiyaku:work:\(slug($0))")
            })
            for work in works {
                library.server["\(base)/works/\(slug(work))"] = CatalogServer.atom(
                    (1...2).map { CatalogServer.atomBook("\(work) v\($0)") }
                )
            }
        }
        let source = try await library.environment.saveSource(
            existingID: library.source.id, kind: .opds, name: "Taiyaku", baseURL: library.server.url("\(base)/libraries"),
            sourceCredentials: nil
        )
        try await library.environment.refreshSource(source)
        #expect(library.seriesTitles == (["Batman", "Berserk", "Hot"] + names.map { "In \($0)" }).sorted())
        #expect(library.environment.series.allSatisfy { $0.itemKind == .series && $0.volumeCount == 2 })
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    /// Transcribed from crates/taiyaku-serve/src/opds.rs: catalog, works_feed, libraries_body and library_works.
    @Test("A work of a Taiyaku server keeps its books and its name, though a list could have that name too")
    func worksCalledLikeLists() async throws {
        let library = try await OPDSLibrary()
        func serve(_ works: [String]) {
            let base = "/opds/v1.2"
            library.server["/opds"] = CatalogServer.atom([
                CatalogServer.atomList("Works", "\(base)/works", id: "taiyaku:works"),
                CatalogServer.atomList("Libraries", "\(base)/libraries", id: "taiyaku:libraries"),
                CatalogServer.atomList("Libraries (by work)", "\(base)/libraries/by-work", id: "taiyaku:libraries:by-work"),
            ])
            library.server["\(base)/libraries"] = CatalogServer.atom([
                CatalogServer.atomList("Manga", "\(base)/libraries/1/works", id: "taiyaku:library:1"),
            ])
            let lists = CatalogServer.atom(works.map {
                CatalogServer.atomList($0, "\(base)/works/\($0.lowercased())", id: "taiyaku:work:\($0.lowercased())")
            })
            library.server["\(base)/works"] = lists
            library.server["\(base)/libraries/1/works"] = lists
            for work in works {
                library.server["\(base)/works/\(work.lowercased())"] = CatalogServer.atom(
                    (1...2).map { CatalogServer.atomBook("\(work) v\($0)") }
                )
            }
        }
        for works in [
            ["Berserk", "Hot", "New"], ["Berserk", "Books", "Hot", "New"], ["Berserk", "Books", "Hot", "New", "Series"],
        ] {
            serve(works)
            for _ in 1...2 {
                let before = library.server.requests.count
                try await library.refresh()
                #expect(library.seriesTitles == works)
                #expect(library.environment.series.allSatisfy { $0.itemKind == .series && $0.volumeCount == 2 })
                for work in works {
                    #expect(try library.volumeIDs(inSeries: work) == ["\(work) v1", "\(work) v2"])
                }
                #expect(library.server.requests.count - before == works.count + 4)
                #expect(library.environment.refreshNotices(for: .all).isEmpty)
            }
        }
    }

    @Test("A source whose address is that of a list of works names each by its title")
    func addressOfAListOfWorks() async throws {
        let library = try await OPDSLibrary()
        let works = ["Books", "Hot", "Series"]
        library.server["/opds/v1.2/works"] = CatalogServer.atom(works.map {
            CatalogServer.atomList($0, "/opds/v1.2/works/\($0.lowercased())")
        })
        for work in works {
            library.server["/opds/v1.2/works/\(work.lowercased())"] = CatalogServer.atom([CatalogServer.atomBook("\(work) v1")])
        }
        let source = try await library.environment.saveSource(
            existingID: library.source.id, kind: .opds, name: "Taiyaku", baseURL: library.server.url("/opds/v1.2/works"),
            sourceCredentials: nil
        )
        try await library.environment.refreshSource(source)
        #expect(library.seriesTitles == works)
        #expect(library.environment.series.allSatisfy { $0.itemKind == .series })
    }

    @Test("The books of a library are read where no list of series stands beside them")
    func booksOfALibrary() async throws {
        let library = try await OPDSLibrary()
        library.server["/opds"] = .feed(CatalogServer.feed(
            volumes: [], links: [("Works", "/works"), ("书库书籍", "/libraries/1/books")]
        ))
        library.server["/works"] = .feed(CatalogServer.volumes(["a"]))
        library.server["/libraries/1/books"] = .feed(CatalogServer.volumes(["a", "b"]))
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b"])
    }

    /// Transcribed from PageIndex.php and the routes in PageHandler.php of COPS, with a custom column and the
    /// identifiers switched on.
    @Test("COPS is asked for its series and its list of all books")
    func cops() async throws {
        let library = try await OPDSLibrary()
        func list(_ lists: [(String, String)]) -> CatalogServer.Answer {
            CatalogServer.atom(lists.map { CatalogServer.atomList($0.0, "/feed.php\($0.1)") })
        }
        library.server["/opds"] = list([
            ("Auteurs", "/authors"), ("Séries", "/series"), ("Éditeurs", "/publishers"), ("Étiquettes", "/tags"),
            ("Notes", "/ratings"), ("Langues", "/languages"), ("Identifiants", "/identifiers"), ("Lu par", "/custom/1"),
            ("Tous les livres", "/books"),
        ])
        library.server["/feed.php/series"] = list([("Dune", "/series/1/Dune"), ("H", "/series/letter/H")])
        library.server["/feed.php/series/letter/H"] = list([("Hot", "/series/12/Hot")])
        library.server["/feed.php/series/1/Dune"] = CatalogServer.atom([CatalogServer.atomBook("Dune 1")])
        library.server["/feed.php/series/12/Hot"] = CatalogServer.atom([CatalogServer.atomBook("Hot 1")])
        library.server["/feed.php/identifiers"] = list([("isbn", "/identifiers/isbn")])
        library.server["/feed.php/identifiers/isbn"] = CatalogServer.atom([CatalogServer.atomBook("Emma")])
        library.server["/feed.php/custom/1"] = list([("Anna", "/custom/1/5")])
        library.server["/feed.php/custom/1/5"] = CatalogServer.atom([CatalogServer.atomBook("Dracula")])
        library.server["/feed.php/books"] = list([("D", "/books/letter/D"), ("E", "/books/letter/E")])
        library.server["/feed.php/books/letter/D"] = CatalogServer.atom(["Dracula", "Dune 1"].map { CatalogServer.atomBook($0) })
        library.server["/feed.php/books/letter/E"] = CatalogServer.atom([CatalogServer.atomBook("Emma")])
        for _ in 1...2 {
            try await library.refresh()
            #expect(library.seriesTitles == ["Dracula", "Dune", "Emma", "Hot"])
            #expect(library.environment.series.filter { $0.itemKind == .book }.map(\.title).sorted() == ["Dracula", "Emma"])
            #expect(library.environment.refreshNotices(for: .all).isEmpty)
        }
        #expect(library.server.requests.count == 2 * 8)
    }

    /// Transcribed from BookLore's OpdsFeedService.java, generateRootNavigation.
    @Test("BookLore's shelves are no series")
    func bookLore() async throws {
        let library = try await OPDSLibrary()
        let base = "/api/v1/opds"
        library.server["/opds"] = CatalogServer.atom([
            ("All Books", "catalog?page=1"), ("Recently Added", "recent?page=1"), ("Libraries", "libraries"),
            ("Shelves", "shelves"), ("Magic Shelves", "magic-shelves"), ("Authors", "authors"), ("Series", "series"),
            ("Surprise Me", "surprise"),
        ].map { CatalogServer.atomList($0.0, "\(base)/\($0.1)") })
        for (list, entry, filter, book) in [
            ("shelves", "Favorites", "shelfId=1", "Emma"), ("magic-shelves", "Long", "magicShelfId=1", "Ulysses"),
            ("authors", "Austen", "author=Austen", "Emma"), ("series", "Dune", "series=Dune", "Dune 1"),
        ] {
            library.server["\(base)/\(list)"] = CatalogServer.atom([CatalogServer.atomList(entry, "\(base)/catalog?\(filter)")])
            library.server["\(base)/catalog?\(filter)"] = CatalogServer.atom([CatalogServer.atomBook(book)])
        }
        let all = CatalogServer.atom(["Dune 1", "Emma", "Ulysses"].map { CatalogServer.atomBook($0) })
        library.server["\(base)/libraries"] = CatalogServer.atom([
            CatalogServer.atomList("Fiction", "\(base)/catalog?libraryId=1"),
        ])
        library.server["\(base)/catalog?libraryId=1"] = all
        library.server["\(base)/catalog?page=1"] = all
        library.server["\(base)/surprise"] = all
        try await library.refresh()
        #expect(library.seriesTitles == ["Dune", "Emma", "Ulysses"])
        #expect(library.environment.series.filter { $0.itemKind == .series }.map(\.title) == ["Dune"])
        let requested = library.server.requests.compactMap(\.url).map { $0.path + ($0.query.map { "?\($0)" } ?? "") }
        #expect(!requested.contains {
            $0.contains("shelves") || $0.contains("authors") || $0.contains("shelfId=")
                || $0.contains("magicShelfId=") || $0.contains("author=")
        })
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("In a catalog of files lists by author are known, and series keep their names", arguments: [
        "/series.xml", "/list-1.xml",
    ])
    func catalogOfFiles(pathOfAllSeries: String) async throws {
        let library = try await OPDSLibrary()
        func list(_ lists: [(String, String)]) -> CatalogServer.Answer {
            CatalogServer.atom(lists.map { CatalogServer.atomList($0.0, $0.1) })
        }
        library.server["/opds"] = list([
            ("Series", pathOfAllSeries), ("Authors", "/authors.xml"), ("Tags", "/tags.xml"), ("All books", "/all.xml"),
        ])
        library.server[pathOfAllSeries] = list([("Dune", "/s1.xml"), ("Hot", "/hot.xml"), ("Books", "/books.xml")])
        for (path, book) in [
            ("/s1.xml", "Dune 1"), ("/hot.xml", "Hot 1"), ("/books.xml", "Books 1"), ("/a1.xml", "Emma"),
        ] {
            library.server[path] = CatalogServer.atom([CatalogServer.atomBook(book)])
        }
        library.server["/authors.xml"] = list([("Jane Austen", "/a1.xml")])
        library.server["/tags.xml"] = list([("Classic", "/a1.xml")])
        library.server["/all.xml"] = CatalogServer.atom(["Books 1", "Dune 1", "Emma", "Hot 1"].map { CatalogServer.atomBook($0) })
        try await library.refresh()
        #expect(library.seriesTitles == ["Books", "Dune", "Emma", "Hot"])
        #expect(library.environment.series.filter { $0.itemKind == .book }.map(\.title) == ["Emma"])
        #expect(library.server.requests.count == 6)
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("A group leads to its whole list", arguments: ["Manga", "Series"])
    func groupWithALinkToItsWholeList(title: String) async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b", "c"])
        library.server["/manga"] = .feed(CatalogServer.navigation(["a", "b", "c"]))
        library.server["/opds"] = .feed("""
        {"metadata":{"title":"Home"},"links":[],"groups":[{"metadata":{"title":"\(title)","numberOfItems":3},
         "links":[{"rel":"self","href":"/manga","type":"application/opds+json"}],
         "navigation":[{"title":"a","href":"/series/a","type":"application/opds+json"}]}]}
        """)
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b", "c"])
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    /// Transcribed from Komga's OpdsController.kt, getCatalog, and Stump's v1_2.rs, catalog.
    @Test("Komga and Stump are asked in OPDS 1.2 for their libraries and series only", arguments: [
        [
            ("keepReading", "Keep Reading", "keep-reading"), ("ondeck", "On Deck", "ondeck"),
            ("allSeries", "All series", "series"), ("latestSeries", "Latest series", "series/latest"),
            ("latestBooks", "Latest books", "books/latest"), ("allLibraries", "All libraries", "libraries"),
            ("allCollections", "All collections", "collections"), ("allReadLists", "All read lists", "readlists"),
            ("allPublishers", "All publishers", "publishers"),
        ], [
            ("keepReading", "Keep reading", "keep-reading"), ("allSeries", "All series", "series"),
            ("latestSeries", "Latest series", "series/latest"), ("allLibraries", "All libraries", "libraries"),
            ("allBooks", "All books", "books"), ("latestBooks", "Latest books", "books/latest"),
        ],
    ])
    func catalogInAtom(lists: [(id: String, title: String, path: String)]) async throws {
        let library = try await OPDSLibrary()
        library.server["/opds"] = CatalogServer.atom(lists.map {
            CatalogServer.atomList($0.title, "/opds/v1.2/\($0.path)", id: $0.id)
        })
        library.server["/opds/v1.2/libraries"] = CatalogServer.atom([
            CatalogServer.atomList("Comics", "/opds/v1.2/libraries/1"),
        ])
        library.server["/opds/v1.2/libraries/1"] = CatalogServer.atom([
            CatalogServer.atomList("All books", "/opds/v1.2/libraries/1/books", id: "allBooks"),
            CatalogServer.atomList("a", "/opds/v1.2/series/1"),
        ])
        library.server["/opds/v1.2/series"] = CatalogServer.atom([CatalogServer.atomList("a", "/opds/v1.2/series/1")])
        library.server["/opds/v1.2/series/1"] = CatalogServer.atom([CatalogServer.atomBook("a-1")])
        try await library.refresh()
        #expect(library.seriesTitles == ["a"])
        let paths = library.server.requests.compactMap { $0.url?.path }
        // With the latest books, which are read only to see what is new.
        #expect(paths.count == 5)
        #expect(paths.last == "/opds/v1.2/books/latest")
        #expect(!paths.contains("/opds/v1.2/series"))
        #expect(!paths.contains { $0.hasSuffix("/books") })
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    /// Transcribed from Stump's apps/server/src/routers/opds/v2_0.rs and the titles in its en-US.json and zh-CN.json.
    @Test("A Stump server is asked for its libraries and series only, and what it drops goes", arguments: [8, 12], [
        [
            "Libraries", "Latest Books", "Keep Reading", "Series", "All Series", "Library Books - All",
            "Library Books - Latest", "Library Series",
        ],
        ["书库", "最新书籍", "继续阅读", "系列", "全部系列", "书库书籍 - 全部", "书库书籍 - 最新", "书库系列"],
    ])
    func stump(size: Int, titles: [String]) async throws {
        func group(_ title: String, _ path: String, total: Int, _ entries: String) -> String {
            """
            {"metadata":{"title":"\(title)","numberOfItems":\(total),"itemsPerPage":10,"currentPage":1},
             "links":[{"rel":"self","href":"/opds/v2.0/\(path)"}],\(entries)}
            """
        }
        func feed(navigation: [String] = [], groups: [String] = [], publications: [String] = []) -> CatalogServer.Answer {
            .feed("""
            {"metadata":{"title":"Stump"},"links":[],"navigation":[\(navigation.joined(separator: ","))],
             "groups":[\(groups.joined(separator: ","))],"publications":[\(publications.joined(separator: ","))]}
            """)
        }
        let library = try await OPDSLibrary()
        func serve(_ count: Int) {
            let comics = #"{"title":"Comics","href":"/opds/v2.0/libraries/L"}"#
            let series = (1...count).map { #"{"title":"s\#($0)","href":"/opds/v2.0/series/\#($0)"}"# }
            let books = (1...count).map { number in
                """
                {"metadata":{"title":"b\(number)","belongsTo":{"series":{"name":"s\(number)","position":1.0}}},"links":[
                 {"rel":"http://opds-spec.org/acquisition","href":"/opds/v2.0/books/\(number)/file","type":"application/zip"}]}
                """
            }
            let firstBooks = #""publications":[\#(books.prefix(10).joined(separator: ","))]"#
            let firstSeries = #""navigation":[\#(series.prefix(10).joined(separator: ","))]"#
            library.server["/opds"] = feed(
                navigation: [#"{"title":"\#(titles[0])","rel":"subsection","href":"/opds/v2.0/libraries"}"#],
                groups: [
                    group(titles[0], "libraries", total: 1, #""navigation":[\#(comics)]"#),
                    group(titles[1], "books/latest", total: count, firstBooks),
                    group(titles[2], "books/keep-reading", total: 0, #""publications":[]"#),
                ]
            )
            library.server["/opds/v2.0/libraries"] = feed(
                navigation: [comics], groups: [group(titles[3], "series", total: count, firstSeries)]
            )
            library.server["/opds/v2.0/libraries/L"] = feed(
                navigation: [#"{"title":"\#(titles[4])","rel":"subsection","href":"/opds/v2.0/libraries/L/series"}"#],
                groups: [
                    group(titles[5], "libraries/L/books", total: count, firstBooks),
                    group(titles[6], "libraries/L/books/latest", total: count, firstBooks),
                    group(titles[7], "libraries/L/series", total: count, firstSeries),
                ]
            )
            library.server["/opds/v2.0/libraries/L/series"] = feed(navigation: series)
            for number in 1...count {
                library.server["/opds/v2.0/series/\(number)"] = feed(publications: [books[number - 1]])
            }
        }
        serve(size)
        try await library.refresh()
        #expect(library.seriesTitles.count == size)
        // With the latest books, which are read only to see what is new.
        #expect(library.server.requests.count == size + 4)
        serve(size - 1)
        try await library.refresh()
        try await library.refresh()
        #expect(library.seriesTitles.count == size - 1)
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    /// Transcribed from Kavita's OpdsService.cs, GetCatalogue, and the titles in its I18N/en.json.
    @Test("A Kavita server is asked for its libraries only, and what it drops goes")
    func kavita() async throws {
        let lists = [
            ("On Deck", "on-deck"), ("Recently Added", "recently-added"), ("Recently Updated", "recently-updated"),
            ("Unread seinen", "smart-filters/3/"), ("Reading Lists", "reading-list"), ("Want to Read", "want-to-read"),
            ("All Libraries", "libraries"), ("All Collections", "collections"), ("Smart Filters", "smart-filters"),
        ]
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b"])
        library.server["/opds"] = .feed(CatalogServer.feed(
            volumes: [], links: lists.map { ($0, "/api/opds/KEY/\($1)") }
        ))
        library.server["/api/opds/KEY/libraries"] = .feed(CatalogServer.navigation(["a", "b"]))
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b"])
        #expect(library.server.requests.count == 4)
        library.server["/api/opds/KEY/libraries"] = .feed(CatalogServer.navigation(["a"]))
        try await library.refresh()
        try await library.refresh()
        #expect(library.seriesTitles == ["a"])
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    // MARK: - Size

    @Test("A linked server gets a limited number of requests, and the limit is told")
    func linkedPublicCatalog() async throws {
        let library = try await OPDSLibrary()
        let other = CatalogServer()
        library.serveSeries(["a", "b"])
        library.server["/opds"] = .feed(CatalogServer.navigation(
            ["a", "b"], links: [("Public library", other.url("/opds").absoluteString)]
        ))
        let names = (1...400).map { "p\($0)" }
        other["/opds"] = .feed(CatalogServer.navigation(names))
        for name in names {
            other["/series/\(name)"] = .feed(CatalogServer.volumes([name]))
        }
        try await library.refresh()
        #expect(other.requests.count == 200)
        #expect(library.seriesTitles.count == 2 + 199)
        let notice = library.environment.refreshNotices(for: .all).first
        #expect(notice?.message.hasSuffix("The app reads only part of the linked catalog on \(other.host).") == true)

        // Nothing stored says which volumes a linked server listed, so none of the source's go.
        library.server["/opds"] = .feed(CatalogServer.navigation(
            ["a"], links: [("Public library", other.url("/opds").absoluteString)]
        ))
        try await library.refresh()
        try await library.refresh()
        #expect(library.seriesTitles.contains("b"))
    }

    @Test("The limit for linked servers does not hold for the source's own, however its links are written")
    func ownServerUnderAnotherAddress() async throws {
        let library = try await OPDSLibrary()
        let names = (1...300).map { "s\($0)" }
        library.serveSeries(names)
        library.server["/opds"] = .feed(CatalogServer.feed(
            volumes: [], links: names.map { ($0, "http://\(library.server.host):8080/series/\($0)") }
        ))
        try await library.refresh()
        #expect(library.seriesTitles.count == 300)
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("A library of thousands of series appears whole")
    func largeLibrary() async throws {
        let library = try await OPDSLibrary()
        let names = (1...3000).map { String(format: "s%04d", $0) }
        for start in stride(from: 0, to: names.count, by: 20) {
            let next = start + 20 < names.count ? "/opds?from=\(start + 20)" : nil
            library.server[start == 0 ? "/opds" : "/opds?from=\(start)"] = .feed(
                CatalogServer.navigation(Array(names[start..<start + 20]), next: next)
            )
        }
        for name in names {
            library.server["/series/\(name)"] = .feed(CatalogServer.volumes(["\(name)-1"]))
        }
        try await library.refresh()
        #expect(library.seriesTitles.count == 3000)
    }

    // MARK: - A source that changes while it is refreshed

    @Test("A refresh that lands after its source was deleted writes nothing and says nothing", arguments: [false, true])
    func deletedDuringRefresh(refreshesAll: Bool) async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a"])
        let gate = library.server.hold("/series/a")
        let environment = library.environment
        let source = library.source
        let refresh = Task {
            if refreshesAll {
                await environment.refreshAllSources()
            } else {
                await environment.refreshSourceReportingError(source)
            }
        }
        await gate.reached()
        try environment.deleteSource(source)
        gate.open()
        await refresh.value
        #expect(environment.lastErrorMessage == nil)
        #expect(environment.series.isEmpty)
        #expect(try environment.catalogStore.fetchSeries(sourceID: source.id).isEmpty)
        let records = library.defaults.data(forKey: "dev.taiyaku.opdsRefreshes.v1") ?? Data("{}".utf8)
        #expect(String(decoding: records, as: UTF8.self) == "{}")
    }

    @Test("An edit whose password cannot be saved leaves the running refresh and the notice alone")
    func passwordCannotBeSaved() async throws {
        let credentials = CredentialsThatCanFail()
        let library = try await OPDSLibrary(credentials: credentials)
        let environment = library.environment
        library.serveSeries(["a", "b"])
        library.server["/series/b"] = .status(500)
        try await library.refresh()
        let notices = environment.refreshNotices(for: .all)
        #expect(notices.count == 1)

        library.serveSeries(["a", "b", "new"])
        let gate = library.server.hold("/series/new")
        let refresh = Task { try await library.refresh() }
        await gate.reached()
        credentials.fails.withLock { $0 = true }
        await #expect(throws: CocoaError.self) {
            try await environment.saveSource(
                existingID: library.source.id, kind: .opds, name: "Komga", baseURL: library.source.baseURL,
                sourceCredentials: .basic(username: "reader", password: "new")
            )
        }
        // The notice itself is hidden while the source is read.
        #expect(environment.refreshProblem(of: library.source) == notices.first)
        gate.open()
        try await refresh.value
        #expect(library.seriesTitles == ["a", "b", "new"])
        #expect(environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("A source that cannot be deleted keeps its running refresh, its notice and its password")
    func sourceCannotBeDeleted() async throws {
        let library = try await MovingLibrary()
        let (environment, server) = (library.environment, library.server)
        server["/opds"] = .feed(CatalogServer.navigation(["a", "b"]))
        server["/series/a"] = .feed(CatalogServer.volumes(["a-1"]))
        try await library.refresh()
        let notices = environment.refreshNotices(for: .all)
        #expect(notices.count == 1)
        try environment.directionCoordinator.set(.ltr, for: .localSource, source: library.source)
        let directions = DirectionScope.local(sourceID: library.source.id)

        server["/series/b"] = .feed(CatalogServer.volumes(["b-1"]))
        let gate = server.hold("/series/b")
        let refresh = Task { try await library.refresh() }
        await gate.reached()
        try library.execute("CREATE TRIGGER keep BEFORE DELETE ON sources BEGIN SELECT RAISE(ABORT, 'no'); END")
        #expect(throws: (any Error).self) { try environment.deleteSource(library.source) }
        // The notice itself is hidden while the source is read.
        #expect(environment.refreshProblem(of: library.source) == notices.first)
        #expect(try environment.directionStore.choices(in: directions) == [.localSource: .ltr])
        gate.open()
        try await refresh.value
        #expect(environment.series.map(\.title).sorted() == ["a", "b"])
        #expect(environment.refreshNotices(for: .all).isEmpty)

        let count = server.requests.count
        try await library.refresh()
        #expect(server.requests.dropFirst(count).allSatisfy { $0.value(forHTTPHeaderField: "Authorization") != nil })

        try library.execute("DROP TRIGGER keep")
        try environment.deleteSource(library.source)
        #expect(environment.sources.isEmpty)
        #expect(environment.series.isEmpty)
        #expect(try environment.directionStore.choices(in: directions).isEmpty)
    }

    @Test("A refresh that lands after its source moved to another server does not replace the new library")
    func movedDuringRefresh() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["old"])
        let gate = library.server.hold("/series/old")
        let newServer = CatalogServer()
        newServer["/opds"] = .feed(CatalogServer.navigation(["new"]))
        newServer["/series/new"] = .feed(CatalogServer.volumes(["new-1"]))

        let environment = library.environment
        let source = library.source
        let refresh = Task { await environment.refreshSourceReportingError(source) }
        await gate.reached()
        let moved = try await environment.saveSource(
            existingID: source.id, kind: .opds, name: "Komga", baseURL: newServer.url("/opds"),
            sourceCredentials: .basic(username: "new", password: "new")
        )
        await environment.refreshSourceReportingError(moved)
        #expect(library.seriesTitles == ["new"])
        gate.open()
        await refresh.value
        #expect(library.seriesTitles == ["new"])
        #expect(environment.lastErrorMessage == nil)

        let newCredential = SourceCredentials.basic(username: "new", password: "new").authorizationHeaderValue
        #expect(library.server.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") != newCredential })
    }

    @Test("A refresh asked for before the source moved goes to the new address with the new sign-in")
    func refreshOfAnOldCopyOfTheSource() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["old"])
        let newServer = CatalogServer()
        newServer["/opds"] = .feed(CatalogServer.navigation(["new"]))
        newServer["/series/new"] = .feed(CatalogServer.volumes(["new-1"]))
        let before = library.source
        try await library.environment.saveSource(
            existingID: before.id, kind: .opds, name: "Komga", baseURL: newServer.url("/opds"),
            sourceCredentials: .basic(username: "new", password: "new")
        )
        await library.environment.refreshSourceReportingError(before)
        #expect(library.server.requests.isEmpty)
        #expect(library.seriesTitles == ["new"])
    }

    @Test(
        "A Taiyaku refresh that lands after its source was deleted or moved writes nothing and says nothing",
        arguments: [false, true], [false, true]
    )
    func taiyakuSourceChangesDuringRefresh(isDeleted: Bool, detailFails: Bool) async throws {
        let card = #"{"id":1,"title":"Old","works":1,"editions":1,"aligned":0,"added":1,"unread":1}"#
        for path in ["/api/library/series", "/api/library/series/1"] {
            let server = CatalogServer()
            server["/api/library/status"] = .status(404)
            server["/api/library/series"] = .feed(#"{"series":[\#(card)],"unfiled":[]}"#)
            server["/api/library/series/1"] = detailFails ? .status(500) : .feed(#"{"series":\#(card),"works":[]}"#)
            let library = try await OPDSLibrary()
            let environment = library.environment
            let source = try await environment.saveSource(
                kind: .taiyaku, name: "Home", baseURL: server.url(""), sourceCredentials: .apiKey("tyk_old")
            )
            try await environment.refreshSource(source)
            let series = try #require(environment.series.first)

            let gate = server.hold(path)
            let refresh = Task {
                if path.hasSuffix("1") {
                    await environment.refreshSeriesDetail(series: series)
                } else {
                    await environment.refreshSourceReportingError(source)
                }
            }
            await gate.reached()
            if isDeleted {
                try environment.deleteSource(source)
            } else {
                try await environment.saveSource(
                    existingID: source.id, kind: .taiyaku, name: "Home", baseURL: CatalogServer().url(""),
                    sourceCredentials: .apiKey("tyk_new")
                )
                try environment.catalogStore.upsertCatalog(sourceID: source.id, series: [], volumes: [])
                environment.reloadFromStore()
            }
            gate.open()
            await refresh.value
            #expect(environment.lastErrorMessage == nil)
            #expect(environment.series.isEmpty)
            #expect(server.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization")?.contains("tyk_new") != true })
        }
    }

    @Test("A Taiyaku refresh that waits to send progress keeps the new sign-in from the old address")
    func taiyakuSourceMovesWhileProgressIsSent() async throws {
        let server = CatalogServer()
        let gate = server.hold("/api/works/w1")
        let library = try await OPDSLibrary()
        let environment = library.environment
        let source = try await environment.saveSource(
            kind: .taiyaku, name: "Home", baseURL: server.url(""), sourceCredentials: .apiKey("tyk_old")
        )
        try environment.progressStore.saveProgress(
            ReadingProgress(volumeID: "\(source.id):work:w1", editionKey: "raw", pageIndex: 1, totalPages: 10),
            needsSync: true
        )
        let refresh = Task { await environment.refreshSourceReportingError(source) }
        await gate.reached()
        try await environment.saveSource(
            existingID: source.id, kind: .taiyaku, name: "Home", baseURL: CatalogServer().url(""),
            sourceCredentials: .apiKey("tyk_new")
        )
        gate.open()
        await refresh.value
        #expect(!server.requests.contains { $0.url?.path.hasPrefix("/api/library") == true })
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("A Taiyaku refresh that failed says nothing when its source changes before it ends", arguments: [false, true])
    func taiyakuSourceChangesAfterTheFailure(isDeleted: Bool) async throws {
        let server = CatalogServer()
        server["/api/library/series"] = .status(500)
        let gate = server.hold("/api/me")
        let library = try await OPDSLibrary()
        let environment = library.environment
        let source = try await environment.saveSource(
            kind: .taiyaku, name: "Home", baseURL: server.url(""), sourceCredentials: .apiKey("tyk_old")
        )
        let refresh = Task { await environment.refreshSourceReportingError(source) }
        // The directions are asked for once the catalog has failed.
        await gate.reached()
        if isDeleted {
            try environment.deleteSource(source)
        } else {
            try await environment.saveSource(
                existingID: source.id, kind: .taiyaku, name: "Home", baseURL: CatalogServer().url(""),
                sourceCredentials: .apiKey("tyk_new")
            )
        }
        gate.open()
        await refresh.value
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("A source that is deleted once its catalog is read leaves no address behind")
    func deletedAfterTheCrawl() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a"])
        let gate = library.server.hold("/series/a")
        let refresh = Task { await library.environment.refreshSourceReportingError(library.source) }
        await gate.reached()
        gate.open()
        // The crawl ends in the background, and what comes after it has to wait for the main actor.
        Self.keepMainActorBusy(for: 0.3)
        try library.environment.deleteSource(library.source)
        await refresh.value
        #expect(library.server.requests.count == 2)
        #expect(library.defaults.dictionary(forKey: "dev.taiyaku.opdsFormerAddresses.v1")?.isEmpty != false)
    }

    private static func keepMainActorBusy(for seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    @Test("A source that is deleted once its books are stored leaves no record of the refresh behind")
    func deletedBeforeTheRecord() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a"])
        let environment = library.environment
        let reads = AsyncStream<Void>.makeStream()
        let goOn = DispatchSemaphore(value: 0)
        let isFirst = Locked(true)
        try await environment.database.dbQueue.write { db in
            db.trace { event in
                // The last thing a refresh waits for is which of the stored volumes it did not find.
                guard "\(event)".hasPrefix("SELECT id FROM volumes WHERE sourceID = "),
                      isFirst.withLock({ isFirst in defer { isFirst = false }; return isFirst })
                else {
                    return
                }
                reads.continuation.yield()
                _ = goOn.wait(timeout: .now() + 10)
            }
        }
        let refresh = Task {
            await environment.refreshSourceReportingError(library.source)
            reads.continuation.finish()
        }
        for await _ in reads.stream { break }
        // The deletion waits for the database on the main actor, so the refresh can only go on after it.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { goOn.signal() }
        try environment.deleteSource(library.source)
        await refresh.value
        #expect(environment.series.isEmpty)
        let records = library.defaults.data(forKey: "dev.taiyaku.opdsRefreshes.v1") ?? Data("{}".utf8)
        #expect(String(decoding: records, as: UTF8.self) == "{}")
    }

    // MARK: - What the person hears

    @Test("A partial refresh is told once, without an alert, until a refresh has no problem")
    func partialRefreshIsToldOnce() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a", "b"])
        library.server["/series/b"] = .status(500)
        await environment.refreshOnForegroundIfNeeded(now: Date(timeIntervalSince1970: 0))
        let notice = try #require(environment.refreshNotices(for: .all).first)
        #expect(notice.title == "“Komga” is not complete yet")
        #expect(notice.message == """
            Some series are missing. The app tries again by itself. One list could not be read. \
            The server answered with error 500.
            """)
        #expect(environment.refreshNotices(for: .source(sourceID: library.source.id)) == [notice])
        #expect(environment.refreshNotices(for: .source(sourceID: "another")).isEmpty)
        #expect(environment.lastErrorMessage == nil)

        environment.closeRefreshNotice(sourceID: library.source.id)
        #expect(environment.refreshNotices(for: .all).isEmpty)
        #expect(environment.refreshProblem(of: library.source) == notice)
        await environment.refreshOnForegroundIfNeeded(now: Date(timeIntervalSince1970: 100))
        #expect(environment.refreshNotices(for: .all).isEmpty)

        // Another launch of the app knows what was closed.
        let relaunched = AppEnvironment(database: environment.database, userDefaults: library.defaults)
        #expect(relaunched.refreshProblem(of: library.source) == notice)
        #expect(relaunched.refreshNotices(for: .all).isEmpty)

        // A person who asks gets the answer again.
        await environment.refreshAllSources()
        #expect(environment.refreshNotices(for: .all) == [notice])
        environment.closeRefreshNotice(sourceID: library.source.id)

        library.serveSeries(["a", "b"])
        await environment.refreshOnForegroundIfNeeded(now: Date().addingTimeInterval(1000))
        #expect(environment.refreshProblem(of: library.source) == nil)
        library.server["/series/b"] = .status(500)
        await environment.refreshOnForegroundIfNeeded(now: Date().addingTimeInterval(2000))
        #expect(environment.refreshNotices(for: .all).map(\.title) == ["“Komga” was refreshed only in part"])
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("A refresh that fails names the source and the reason", arguments: [
        (CatalogServer.Answer.status(401), "Authentication failed. Please check your OPDS credentials."),
        (.status(503), "The server answered with error 503."),
        (.feed("{"), "The server sent something that is not a catalog."),
        (.page("<html><body>Welcome</body></html>", type: "text/html"), "The server sent something that is not a catalog."),
    ])
    func failedRefresh(answer: CatalogServer.Answer, reason: String) async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a"])
        try await library.refresh()
        library.server["/opds"] = answer
        await library.environment.refreshAllSources()
        await #expect(throws: OPDSError.self) { try await library.refresh() }
        let notice = try #require(library.environment.refreshNotices(for: .all).first)
        #expect(notice.title == "“Komga” could not be refreshed")
        #expect(notice.message == "The library shown may be out of date. \(reason)")
        #expect(library.environment.lastErrorMessage == nil)
        #expect(library.seriesTitles == ["a"])
    }

    @Test("A malformed entry is left out, and the refresh counts as partial")
    func malformedEntry() async throws {
        let library = try await OPDSLibrary()
        library.server["/opds"] = .feed(CatalogServer.volumes(["a", "b", "c"]))
        try await library.refresh()
        library.server["/opds"] = .feed(CatalogServer.feed(volumes: [
            CatalogServer.volume("a"), #"{"metadata":{"identifier":"b","numberOfPages":"ten"}}"#, CatalogServer.volume("new"),
        ]))
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b", "c", "new"])
        let notice = library.environment.refreshNotices(for: .all).first
        #expect(notice?.message.hasSuffix("One entry could not be read.") == true)
    }

    @Test("A record that the version before stored keeps its notice, and what it missed goes at the next complete refresh")
    func recordFromTheVersionBefore() async throws {
        let (server, database) = (CatalogServer(), try DatabaseManager.inMemory())
        let defaults = InMemoryUserDefaults(suiteName: "taiyaku.test.\(UUID().uuidString)")
        func launch() -> AppEnvironment {
            AppEnvironment(database: database, userDefaults: defaults, urlSession: CatalogServer.session())
        }
        let source = Source(id: "komga", kind: .opds, name: "Komga", baseURL: server.url("/opds"))
        let before = launch()
        try before.catalogStore.upsertSources([source])
        before.reloadFromStore()
        server.listOPDSSeries(["a", "b"])
        try await before.refreshSource(source)
        #expect(before.series.map(\.title).sorted() == ["a", "b"])

        // Written out, because what this code encodes would change together with what it decodes. The number stands for
        // the volume "komga:vol:b-1".
        let stored = #"""
        {"komga":{"crawledAt":788000000,"wait":12,"missedVolumes":[15666806956579902469],"closed":["failed"],
         "problem":{"kind":"partial","reason":"2 lists could not be read. The server answered with error 500."}}}
        """#
        defaults.set(Data(stored.utf8), forKey: "dev.taiyaku.opdsRefreshes.v1")
        let environment = launch()
        let notice = try #require(environment.refreshNotices(for: .all).first)
        #expect(notice.title == "“Komga” was refreshed only in part")
        #expect(notice.message == """
            The library shown may be out of date. 2 lists could not be read. The server answered with error 500.
            """)

        server.listOPDSSeries(["a"])
        try await environment.refreshSource(source)
        #expect(environment.series.map(\.title) == ["a"])
        #expect(environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("A notice says what the library has of the source, and whether the app goes on trying")
    func noticeTexts() {
        let source = Source(id: "stump", kind: .opds, name: "Stump", baseURL: nil)
        let reason = "The request timed out."
        let timeout = URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: reason])
        let someLists = OPDSCrawlGaps(failedFeeds: 13, failureReason: reason)
        func expect(
            _ title: String, _ message: String, locale: String = "en_US",
            sourceLocation: SourceLocation = #_sourceLocation, _ note: (inout OPDSRefreshRecord) -> Void
        ) {
            var record = OPDSRefreshRecord()
            note(&record)
            let notice = record.problem.map {
                SourceRefreshNotice(source: source, problem: $0, locale: Locale(identifier: locale))
            }
            #expect(notice?.title == title, sourceLocation: sourceLocation)
            #expect(notice?.message == message, sourceLocation: sourceLocation)
        }
        func failed(isFirstRead: Bool, hasSeries: Bool) -> (inout OPDSRefreshRecord) -> Void {
            { $0.note(
                timeout, feedCount: nil, isFirstRead: isFirstRead, hasSeries: hasSeries, startedAt: Date(),
                wasAskedFor: true
            ) }
        }
        func partial(
            _ gaps: OPDSCrawlGaps, _ read: Int?, of listed: Int = 1127, isFirstRead: Bool
        ) -> (inout OPDSRefreshRecord) -> Void {
            let index = OPDSLibraryIndex(
                series: [], volumes: [], editions: [], feedCount: 1200, gaps: gaps,
                seriesCount: read.map { .init(read: $0, listed: listed) }
            )
            return { $0.note(index, isFirstRead: isFirstRead, startedAt: Date(), wasAskedFor: true) }
        }

        expect(
            "“Stump” could not be read", "Nothing was added. The app tries again by itself. \(reason)",
            failed(isFirstRead: true, hasSeries: false)
        )
        expect(
            "“Stump” could not be refreshed", "The library shown is not complete yet. \(reason)",
            failed(isFirstRead: true, hasSeries: true)
        )
        for hasSeries in [false, true] {
            expect(
                "“Stump” could not be refreshed", "The library shown may be out of date. \(reason)",
                failed(isFirstRead: false, hasSeries: hasSeries)
            )
        }

        expect(
            "“Stump” is not complete yet", "1,114 of 1,127 series are here. The app tries again by itself. \(reason)",
            partial(someLists, 1114, isFirstRead: true)
        )
        expect(
            "“Stump” is not complete yet", "1 of 14 series is here. The app tries again by itself. \(reason)",
            partial(someLists, 1, of: 14, isFirstRead: true)
        )
        expect(
            "“Stump” is not complete yet", "1.114 of 1.127 series are here. The app tries again by itself. \(reason)",
            locale: "de_DE", partial(someLists, 1114, isFirstRead: true)
        )
        expect(
            "“Stump” was refreshed only in part", "13 of 1,127 series could not be read and may be out of date. \(reason)",
            partial(someLists, 1114, isFirstRead: false)
        )

        // A list failed that is not the first page of a series, or no list of series was found.
        for read in [1115, 1127, nil] {
            expect(
                "“Stump” is not complete yet",
                "Some series are missing. The app tries again by itself. 13 lists could not be read. \(reason)",
                partial(someLists, read, isFirstRead: true)
            )
            expect(
                "“Stump” was refreshed only in part",
                "The library shown may be out of date. 13 lists could not be read. \(reason)",
                partial(someLists, read, isFirstRead: false)
            )
        }

        let noList = OPDSCrawlGaps(unreadableItems: 1)
        expect(
            "“Stump” was read only in part", "One entry could not be read.", partial(noList, 1127, isFirstRead: true)
        )
        expect(
            "“Stump” was refreshed only in part", "The library shown may be out of date. One entry could not be read.",
            partial(noList, 1127, isFirstRead: false)
        )
        // What else is missing is told beside the count.
        expect(
            "“Stump” is not complete yet",
            "1,114 of 1,127 series are here. The app tries again by itself. \(reason) One entry could not be read.",
            partial(
                OPDSCrawlGaps(failedFeeds: 13, failureReason: reason, unreadableItems: 1), 1114, isFirstRead: true
            )
        )
    }

    @Test("A source is not complete until a refresh misses nothing, and only after that can it be out of date")
    func firstReadInPart() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a", "b", "c"])
        library.server["/list"] = library.server["/opds"]
        library.server["/opds"] = .feed(CatalogServer.navigation([], links: [("Series", "/list")]))
        library.server["/series/b"] = .status(500)
        for _ in 1...2 {
            try await library.refresh()
            let notice = try #require(environment.refreshNotices(for: .all).first)
            #expect(notice.title == "“Komga” is not complete yet")
            #expect(notice.message == """
                2 of 3 series are here. The app tries again by itself. The server answered with error 500.
                """)
        }
        let root = library.server["/opds"]
        library.server["/opds"] = .status(503)
        try? await library.refresh()
        #expect(environment.refreshNotices(for: .all).first?.message == """
            The library shown is not complete yet. The server answered with error 503.
            """)

        library.server["/opds"] = root
        library.server["/series/b"] = .feed(CatalogServer.volumes(["b-1"]))
        try await library.refresh()
        #expect(environment.refreshProblem(of: library.source) == nil)

        library.server["/series/b"] = .status(500)
        try await library.refresh()
        let notice = try #require(environment.refreshNotices(for: .all).first)
        #expect(notice.title == "“Komga” was refreshed only in part")
        #expect(notice.message == """
            1 of 3 series could not be read and may be out of date. The server answered with error 500.
            """)
    }

    @Test("A source of which nothing came says so, also after the app has tried again by itself")
    func firstReadThatFails() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.server["/opds"] = .status(503)
        await environment.refreshOnForegroundIfNeeded(now: Date(timeIntervalSince1970: 1_000_000))
        let notice = try #require(environment.refreshNotices(for: .all).first)
        #expect(notice.title == "“Komga” could not be read")
        #expect(notice.message == "Nothing was added. The app tries again by itself. The server answered with error 503.")

        library.server["/opds"] = .failure(.cannotConnectToHost)
        await environment.refreshOnForegroundIfNeeded(now: Date(timeIntervalSince1970: 1_000_100))
        #expect(environment.refreshNotices(for: .all) == [notice])
    }

    /// Launches the app again on the library, whose list of series has "a", "b" and "c", and has it miss "b".
    private func missOneSeriesAfterALaunch(_ library: OPDSLibrary) async throws -> SourceRefreshNotice {
        let environment = AppEnvironment(
            database: library.environment.database, userDefaults: library.defaults, urlSession: CatalogServer.session()
        )
        environment.opdsCrawlPatience = .withoutPauses
        #expect(environment.opdsRefreshRecords.isEmpty)
        #expect(environment.series.contains { $0.title == "a" })
        library.server["/list"] = .feed(CatalogServer.navigation(["a", "b", "c"]))
        library.server["/opds"] = .feed(CatalogServer.navigation([], links: [("Series", "/list")]))
        library.server["/series/b"] = .status(500)
        try await environment.refreshSource(library.source)
        return try #require(environment.refreshNotices(for: .all).first)
    }

    @Test("A source whose first read was cut off during its save is still on its first read", .timeLimit(.minutes(1)))
    func firstReadCutOffDuringItsSave() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b", "c"])
        // As many as one step of the save takes, so that "a" is stored before "b" fails.
        library.server["/series/a"] = .feed(CatalogServer.volumes((1...200).map { "a-\($0)" }))
        let gate = CatalogServer.Gate()
        try await library.failSaves(true, ofSeries: "b", after: gate)
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        library.environment.didEnterBackground()
        gate.open()
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        try await library.failSaves(false)

        let notice = try await missOneSeriesAfterALaunch(library)
        #expect(notice.title == "“Komga” is not complete yet")
        #expect(notice.message == """
            2 of 3 series are here. The app tries again by itself. The server answered with error 500.
            """)
    }

    @Test("A first read outlives edits of the source until a refresh misses nothing, and nothing else does")
    func firstReadOutlivesAnEdit() async throws {
        let library = try await OPDSLibrary()
        var environment = library.environment
        library.serveSeries(["a", "b", "c"])
        library.server["/list"] = library.server["/opds"]
        library.server["/opds"] = .feed(CatalogServer.navigation([], links: [("Series", "/list")]))
        library.server["/series/b"] = .status(500)
        try await library.refresh()
        #expect(environment.unfinishedFirstReads.isEmpty)
        func edit() async throws {
            try await environment.saveSource(
                existingID: library.source.id, kind: .opds, name: "Komga", baseURL: library.source.baseURL,
                sourceCredentials: nil
            )
        }
        for _ in 1...2 { try await edit() }
        #expect(environment.refreshProblem(of: library.source) == nil)
        #expect(environment.unfinishedFirstReads.isEmpty)
        #expect(environment.opdsRefreshRecords[library.source.id]?.isDue(at: Date()) == true)

        environment = AppEnvironment(
            database: environment.database, userDefaults: library.defaults, urlSession: CatalogServer.session()
        )
        environment.opdsCrawlPatience = .withoutPauses
        try await environment.refreshSource(library.source)
        #expect(environment.refreshNotices(for: .all).map(\.title) == ["“Komga” is not complete yet"])

        // After an edit a good refresh ends it too.
        try await edit()
        library.server["/series/b"] = .feed(CatalogServer.volumes(["b-1"]))
        try await environment.refreshSource(library.source)
        #expect(environment.opdsRefreshRecords[library.source.id]?.isOnFirstRead == false)
        try await edit()
        #expect(environment.opdsRefreshRecords.isEmpty)
        library.server["/series/b"] = .status(500)
        try await environment.refreshSource(library.source)
        #expect(environment.refreshNotices(for: .all).map(\.title) == ["“Komga” was refreshed only in part"])
    }

    @Test(
        "An edit on the first read leaves nothing else of the record, and a source that is deleted leaves none",
        arguments: [false, true]
    )
    func recordAfterAnEditOnTheFirstRead(becomesTaiyaku: Bool) async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b"])
        library.server["/series/b"] = .status(500)
        try await library.refresh()
        var record = try #require(library.environment.opdsRefreshRecords[library.source.id])
        #expect(record.noteMissing(["gone"], isComplete: true).isEmpty)
        var afterEdit = try #require(record.afterEdit)
        #expect(record.noteMissing(["gone"], isComplete: true) == ["gone"])
        #expect(afterEdit.noteMissing(["gone"], isComplete: true).isEmpty)
        #expect(!record.isDue(at: Date()))
        #expect(afterEdit.isDue(at: Date()))
        #expect(!afterEdit.isNotice && afterEdit.remark() == nil)

        if becomesTaiyaku {
            try await library.environment.saveSource(
                existingID: library.source.id, kind: .taiyaku, name: "Komga", baseURL: library.source.baseURL,
                sourceCredentials: nil
            )
        } else {
            try library.environment.deleteSource(library.source)
        }
        let stored = try #require(library.defaults.data(forKey: "dev.taiyaku.opdsRefreshes.v1"))
        #expect(String(decoding: stored, as: UTF8.self) == "{}")
    }

    @Test(
        "A try without an answer keeps the notice of a first read, but not that nothing was added once series are here",
        .timeLimit(.minutes(1))
    )
    func seriesAddedByARefreshThatWasCutOff() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let start = Date(timeIntervalSince1970: 1_000_000)
        func toAnnounce() -> [SourceRefreshNotice] {
            environment.takeNoticesToAnnounce(of: environment.refreshNotices(for: .all))
        }
        library.server["/opds"] = .status(503)
        await environment.refreshOnForegroundIfNeeded(now: start)
        #expect(toAnnounce().map(\.title) == ["“Komga” could not be read"])

        library.serveSeries(["a", "b"])
        library.server["/series/a"] = .feed(CatalogServer.volumes((1...200).map { "a-\($0)" }))
        let gate = CatalogServer.Gate()
        try await library.failSaves(true, ofSeries: "b", after: gate)
        let refresh = RefreshUnderWay {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(100))
        }
        await gate.reached()
        environment.didEnterBackground()
        gate.open()
        try await refresh.end().get()
        try await library.failSaves(false)

        library.server["/opds"] = .failure(.cannotConnectToHost)
        await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(200))
        let notices = environment.refreshNotices(for: .all)
        #expect(notices.map(\.title) == ["“Komga” could not be refreshed"])
        #expect(notices.map(\.message) == [
            "The library shown is not complete yet. The server answered with error 503.",
        ])
        #expect(toAnnounce() == notices)
        await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(300))
        #expect(environment.refreshNotices(for: .all) == notices)
        #expect(toAnnounce().isEmpty)
    }

    @Test("A notice does not say that nothing was added when the library cannot be asked", .timeLimit(.minutes(1)))
    func failedLookupOfSeries() async throws {
        let library = try await OPDSLibrary()
        library.server["/opds"] = .status(503)
        let gate = library.server.hold("/opds")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        try await library.environment.database.dbQueue.write { try $0.execute(sql: "ALTER TABLE series RENAME TO away") }
        gate.open()
        let result = try await refresh.end()
        #expect(throws: OPDSError.self) { try result.get() }
        let notice = try #require(library.environment.refreshProblem(of: library.source))
        #expect(notice.message == "The library shown is not complete yet. The server answered with error 503.")

        // Nor does it take back what is known.
        for hadSeries in [false, true] {
            var record = OPDSRefreshRecord()
            for hasSeries in [hadSeries, nil] {
                record.note(
                    URLError(.timedOut), feedCount: nil, isFirstRead: true, hasSeries: hasSeries, startedAt: Date(),
                    wasAskedFor: false
                )
            }
            #expect(record.problem?.hasSeries == hadSeries)
        }
    }

    @Test("A source with series that an app without records has read is not on its first read")
    func sourceFromBeforeTheRecords() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b", "c"])
        try await library.refresh()
        library.defaults.removeObject(forKey: "dev.taiyaku.opdsRefreshes.v1")
        library.defaults.removeObject(forKey: "dev.taiyaku.unfinishedFirstReads.v1")

        let notice = try await missOneSeriesAfterALaunch(library)
        #expect(notice.title == "“Komga” was refreshed only in part")
        #expect(notice.message == """
            1 of 3 series could not be read and may be out of date. The server answered with error 500.
            """)
    }

    @Test("An automatic try without an answer is told only a day after the last good refresh, and before that in Sources")
    func automaticTryWithoutAnAnswer() async throws {
        let library = try await OPDSLibrary()
        let (environment, hour) = (library.environment, 3600.0)
        var remark: String? { environment.opdsRefreshRecords[library.source.id]?.remark() }
        library.serveSeries(["a", "b"])
        let start = Date()
        try await library.refresh()
        let root = library.server["/opds"]
        #expect(remark == nil)

        library.server["/opds"] = .failure(.cannotConnectToHost)
        await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(23 * hour))
        #expect(environment.refreshProblem(of: library.source) == nil)
        #expect(remark == "The last try got no answer.")
        await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(24 * hour + 60))
        #expect(environment.refreshNotices(for: .all).map(\.title) == ["“Komga” could not be refreshed"])

        // A partial refresh keeps its text, and what it says of the last try goes with the next answer.
        library.server["/opds"] = root
        library.server["/series/b"] = .status(500)
        await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(25 * hour))
        let partial = environment.refreshNotices(for: .all)
        #expect(partial.map(\.title) == ["“Komga” was refreshed only in part"])
        #expect(remark == nil)
        library.server["/opds"] = .failure(.cannotConnectToHost)
        await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(80 * hour))
        #expect(environment.refreshNotices(for: .all) == partial)
        #expect(remark == "The last try got no answer.")

        // A person who asks is told at once.
        library.server["/opds"] = root
        library.serveSeries(["a", "b"])
        try await library.refresh()
        #expect(environment.refreshNotices(for: .all).isEmpty)
        library.server["/opds"] = .failure(.cannotConnectToHost)
        await environment.refreshAllSources()
        #expect(environment.refreshNotices(for: .all).map(\.title) == ["“Komga” could not be refreshed"])
        #expect(remark == nil)

        // And so is an answer that is an error.
        library.serveSeries(["a", "b"])
        try await library.refresh()
        library.server["/opds"] = .failure(.cannotConnectToHost)
        await environment.refreshOnForegroundIfNeeded(now: Date().addingTimeInterval(hour / 2))
        #expect(remark == "The last try got no answer.")
        library.server["/opds"] = .status(401)
        await environment.refreshOnForegroundIfNeeded(now: Date().addingTimeInterval(hour))
        #expect(environment.refreshNotices(for: .all).map(\.title) == ["“Komga” could not be refreshed"])
        #expect(remark == nil)
    }

    @Test("A try without an answer is told when the time of the last good refresh is unknown or ahead of the clock")
    func lastGoodRefresh() throws {
        let start = Date(timeIntervalSinceReferenceDate: 788_000_000)
        func isTold(_ record: OPDSRefreshRecord, hoursLater hours: Double) -> Bool {
            var record = record
            // Twice, because a failure takes away the time at which the last crawl began.
            for _ in 1...2 {
                record.note(
                    URLError(.timedOut), feedCount: nil, isFirstRead: false, hasSeries: true,
                    startedAt: start.addingTimeInterval(hours * 3600), wasAskedFor: false
                )
            }
            return record.isNotice
        }
        var good = OPDSRefreshRecord()
        good.note(
            OPDSLibraryIndex(series: [], volumes: [], editions: [], feedCount: 3, gaps: OPDSCrawlGaps()),
            isFirstRead: true, startedAt: start, wasAskedFor: false
        )
        // The version before did not note which refresh was good, but it was the last one if that had no problem.
        let stored = #"{"crawledAt":788000000,"wait":12,"missedVolumes":[],"closed":[]}"#
        let fromBefore = try JSONDecoder().decode(OPDSRefreshRecord.self, from: Data(stored.utf8))
        for record in [good, fromBefore] {
            #expect(!isTold(record, hoursLater: 0))
            #expect(!isTold(record, hoursLater: 23.9))
            #expect(isTold(record, hoursLater: 24))
            #expect(isTold(record, hoursLater: -0.1))
        }
        #expect(isTold(OPDSRefreshRecord(), hoursLater: 0))
    }

    @Test("Sources says that a server is late every time after three refreshes in a row, and Library does not")
    func lateThreeTimes() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        var remark: String? { environment.opdsRefreshRecords[library.source.id]?.remark() }
        library.serveSeries(["a", "b", "c"])
        func refresh(isLate: Bool) async throws {
            if isLate { library.server.dropRequests(for: "/series/a", count: 2) }
            try await library.refresh()
            #expect(environment.refreshNotices(for: .all).isEmpty)
        }
        for _ in 1...2 {
            try await refresh(isLate: true)
            #expect(remark == nil)
        }
        try await refresh(isLate: true)
        #expect(remark == """
            The server answered some lists late each time, so books that it no longer has may still be shown.
            """)
        try await refresh(isLate: false)
        #expect(remark == nil)

        // In a row means that one in order starts the count again.
        for _ in 1...2 { try await refresh(isLate: true) }
        #expect(remark == nil)

        // So does one that misses something, but a try that did not reach the catalog says nothing about its lists.
        let root = library.server["/opds"]
        library.server["/series/b"] = .status(500)
        try await library.refresh()
        library.server["/series/b"] = .feed(CatalogServer.volumes(["b-1"]))
        try await refresh(isLate: true)
        #expect(remark == nil)
        try await refresh(isLate: true)
        library.server["/opds"] = .status(503)
        try? await library.refresh()
        library.server["/opds"] = root
        try await refresh(isLate: true)
        #expect(remark?.hasPrefix("The server answered some lists late each time") == true)
    }

    @Test(
        "A notice is gone while its source is read, and VoiceOver says it again only to a person who asked",
        .timeLimit(.minutes(1))
    )
    func noticeWhileItsSourceIsReadAgain() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a", "b"])
        library.server["/series/b"] = .status(500)
        await environment.refreshOnForegroundIfNeeded(now: Date(timeIntervalSince1970: 0))
        let notices = environment.refreshNotices(for: .all)
        #expect(notices.count == 1)
        #expect(environment.takeNoticesToAnnounce(of: []).isEmpty)
        #expect(environment.takeNoticesToAnnounce(of: notices) == notices)
        #expect(environment.takeNoticesToAnnounce(of: notices).isEmpty)

        for (isAskedFor, expected) in [(false, []), (true, notices)] {
            let gate = library.server.hold("/series/b")
            let refresh = RefreshUnderWay {
                if isAskedFor {
                    await environment.refreshAllSources()
                } else {
                    await environment.refreshOnForegroundIfNeeded(now: Date(timeIntervalSince1970: 100))
                }
            }
            await gate.reached()
            #expect(environment.refreshNotices(for: .all).isEmpty)
            gate.open()
            try await refresh.end().get()
            #expect(environment.refreshNotices(for: .all) == notices)
            #expect(environment.takeNoticesToAnnounce(of: notices) == expected)
        }

        // After a refresh without a problem the same one is news.
        library.serveSeries(["a", "b"])
        try await library.refresh()
        library.server["/series/b"] = .status(500)
        await environment.refreshOnForegroundIfNeeded(now: Date().addingTimeInterval(1000))
        let later = environment.refreshNotices(for: .all)
        #expect(later.count == 1)
        #expect(environment.takeNoticesToAnnounce(of: later) == later)
    }

    @Test("VoiceOver says each new notice that is shown, and one of another scope only when that is shown")
    func noticesOfTwoSources() async throws {
        let library = try await OPDSLibrary()
        let (environment, other) = (library.environment, CatalogServer())
        let otherSource = try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: other.url("/opds"), sourceCredentials: nil
        )
        for server in [library.server, other] {
            server.listOPDSSeries(["a", "b"])
            server["/series/b"] = .status(500)
        }
        func toAnnounce(in scope: LibraryScope) -> [SourceRefreshNotice] {
            environment.takeNoticesToAnnounce(of: environment.refreshNotices(for: scope))
        }
        await environment.refreshAllSources()
        let notices = environment.refreshNotices(for: .all)
        #expect(notices.count == 2)
        #expect(toAnnounce(in: .all) == notices)
        #expect(toAnnounce(in: .all).isEmpty)

        await environment.refreshAllSources()
        let ofOther = toAnnounce(in: .source(sourceID: otherSource.id))
        #expect(ofOther.map(\.id) == [otherSource.id])
        #expect(toAnnounce(in: .all).map(\.id) == [library.source.id])

        // One that the person has read and closed is not said, though VoiceOver has not said it.
        await environment.refreshAllSources()
        environment.closeRefreshNotice(sourceID: library.source.id)
        #expect(toAnnounce(in: .all).map(\.id) == [otherSource.id])
    }

    // MARK: - A refresh that the app leaves

    @Test(
        "A refresh that the app left goes on when it is back, and reads nothing twice",
        .timeLimit(.minutes(1)), arguments: [("/opds", 1), ("/series/a", 3)]
    )
    func interruptedRefresh(path: String, requestsBefore: Int) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a", "b"])
        library.server.dropRequests(for: path, count: 1)
        let gate = library.server.hold(path)
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        try await eventually("Too few requests arrive") { library.server.requests.count == requestsBefore }
        environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()
        #expect(library.server.requests.count == requestsBefore)
        #expect(refresh.result == nil)
        #expect(environment.refreshNotices(for: .all).isEmpty)

        try await library.comeBack()
        try await refresh.end().get()
        #expect(library.seriesTitles == ["a", "b"])
        #expect(library.server.requests.count == 4)
        #expect(environment.refreshNotices(for: .all).isEmpty)
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("Two series lost in the background are read when the app is back", .timeLimit(.minutes(1)))
    func twoSeriesLostInTheBackground() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a", "b"])
        let gates = ["/series/a", "/series/b"].map { path in
            library.server.dropRequests(for: path, count: 1)
            return library.server.hold(path)
        }
        let refresh = RefreshUnderWay { try await library.refresh() }
        for gate in gates { await gate.reached() }
        environment.didEnterBackground()
        gates.forEach { $0.open() }
        try await library.waitsForTheApp(requests: 2)

        try await library.comeBack()
        try await refresh.end().get()
        #expect(library.seriesTitles == ["a", "b"])
        #expect(environment.refreshNotices(for: .all).isEmpty)
        let paths = library.server.requests.compactMap(\.url?.path).sorted()
        #expect(paths == ["/opds", "/series/a", "/series/a", "/series/b", "/series/b"])
    }

    @Test("A return while the first activation still runs lets its refresh go on", .timeLimit(.minutes(1)))
    func returnDuringTheFirstActivation() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        library.server.dropRequests(for: "/series/a", count: 1)
        let gate = library.server.hold("/series/a")
        let first = RefreshUnderWay { await environment.handleForegroundActivation() }
        await gate.reached()
        environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()
        #expect(first.result == nil)

        try await library.comeBack()
        try await first.end().get()
        #expect(library.seriesTitles == ["a"])
        #expect(library.server.requests.count == 3)
        #expect(environment.refreshNotices(for: .all).isEmpty)
    }

    /// Begins an activation, or a refresh that a person asks for, that refreshes the Taiyaku library and then has one
    /// list of the OPDS library left. That list gets no answer when the gate opens, and is asked for again.
    private func refreshWithOneListLeft(
        in library: OPDSLibrary, _ taiyaku: CatalogServer, now: Date, isAskedFor: Bool = false
    ) async throws -> (refresh: RefreshUnderWay, gate: CatalogServer.Gate) {
        taiyaku.listTaiyakuSeries("Before")
        library.serveSeries(["a"])
        library.server.dropRequests(for: "/series/a", count: 1)
        let gate = library.server.hold("/series/a")
        let refresh = RefreshUnderWay {
            if isAskedFor {
                await library.environment.refreshAllSources()
            } else {
                await library.environment.handleForegroundActivation(now: now)
            }
        }
        await gate.reached()
        try await eventually("The Taiyaku library is not refreshed") { library.seriesTitles == ["Before"] }
        return (refresh, gate)
    }

    @Test(
        "A return refreshes the Taiyaku library while the refresh that waited goes on, and once within the minute",
        .timeLimit(.minutes(1)), arguments: [false, true]
    )
    func returnRefreshesTheTaiyakuLibrary(isAskedFor: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let taiyaku = try await library.addTaiyakuSource().server
        let start = Date()
        let (first, gate) = try await refreshWithOneListLeft(
            in: library, taiyaku, now: start, isAskedFor: isAskedFor
        )
        environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()

        taiyaku.listTaiyakuSeries("After")
        let secondGate = library.server.hold("/series/a")
        let morning = start.addingTimeInterval(8 * 3600)
        let onReturn = RefreshUnderWay { await environment.handleForegroundActivation(now: morning) }
        try await eventually("The Taiyaku library is as it was before the absence") {
            library.seriesTitles == ["After"] && environment.lastAutoRefreshDate == morning
        }
        #expect(first.result == nil)

        environment.didEnterBackground()
        let onNextReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: morning.addingTimeInterval(59))
        }
        try await eventually("The return is not noted") { environment.foregroundGate.isOpen }
        secondGate.open()
        for activation in [first, onReturn, onNextReturn] { try await activation.end().get() }
        #expect(taiyaku.requestCount(for: "/api/library/series") == 2)
        #expect(library.server.requests.count == 3)
        #expect(library.seriesTitles == ["After", "a"])
    }

    @Test(
        "A return within the minute, or without an absence, leaves the Taiyaku library to the activation under way",
        .timeLimit(.minutes(1)), arguments: [(true, 59.0), (false, 120)]
    )
    func returnThatRefreshesNoTaiyakuLibrary(hasLeft: Bool, seconds: TimeInterval) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let taiyaku = try await library.addTaiyakuSource().server
        let start = Date(timeIntervalSince1970: 1_000_000)
        let (first, gate) = try await refreshWithOneListLeft(in: library, taiyaku, now: start)
        if hasLeft {
            environment.didEnterBackground()
            gate.open()
            try await library.waitsForTheApp()
        }
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(seconds))
        }
        await Task.yield()
        gate.open()
        for activation in [first, onReturn] { try await activation.end().get() }
        #expect(taiyaku.requestCount(for: "/api/library/series") == 1)
        #expect(library.server.requests.count == 3)
        #expect(environment.lastAutoRefreshDate == (hasLeft ? start.addingTimeInterval(seconds) : start))
    }

    @Test(
        "Returns wait for a Taiyaku refresh that is still under way, and do it again once if it fails",
        .timeLimit(.minutes(1)), arguments: [(lostRequests: 0, reads: 1), (lostRequests: 1, reads: 2), (lostRequests: 100, reads: 2)]
    )
    func returnDuringATaiyakuRefresh(lostRequests: Int, reads: Int) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let taiyaku = try await library.addTaiyakuSource().server
        taiyaku.listTaiyakuSeries("Taiyaku")
        taiyaku.dropRequests(for: "/api/library/series", count: lostRequests)
        library.serveSeries(["a"])
        let (taiyakuGate, gate) = (taiyaku.hold("/api/library/series"), library.server.hold("/series/a"))
        let start = Date(timeIntervalSince1970: 1_000_000)
        var activations = [RefreshUnderWay { await environment.handleForegroundActivation(now: start) }]
        await taiyakuGate.reached()
        await gate.reached()
        for hours in 1...2 {
            environment.didEnterBackground()
            activations.append(RefreshUnderWay {
                await environment.handleForegroundActivation(now: start.addingTimeInterval(Double(hours) * 3600))
            })
            try await eventually("The return is not noted") { environment.foregroundGate.isOpen }
        }
        gate.open()
        try await eventually("The OPDS refresh does not end") { library.seriesTitles == ["a"] }
        taiyakuGate.open()
        for activation in activations { try await activation.end().get() }
        #expect(taiyaku.requestCount(for: "/api/library/series") == reads)
        #expect(library.seriesTitles == (lostRequests < reads ? ["Taiyaku", "a"] : ["a"]))
        #expect(environment.lastAutoRefreshDate == start.addingTimeInterval(2 * 3600))
        #expect(environment.lastErrorMessage == nil)
    }

    @Test(
        "A return leaves a failed Taiyaku refresh alone when its source was edited or deleted meanwhile",
        .timeLimit(.minutes(1)), arguments: [false, true]
    )
    func sourceChangesWhileAReturnWaitsForItsRefresh(isDeleted: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, newServer) = (library.environment, CatalogServer())
        let (source, oldServer) = try await library.addTaiyakuSource()
        for server in [oldServer, newServer] { server.listTaiyakuSeries("Taiyaku") }
        oldServer.dropRequests(for: "/api/library/series", count: 1)
        library.serveSeries(["a"])
        let (taiyakuGate, gate) = (oldServer.hold("/api/library/series"), library.server.hold("/series/a"))
        let start = Date(timeIntervalSince1970: 1_000_000)
        let first = RefreshUnderWay { await environment.handleForegroundActivation(now: start) }
        await taiyakuGate.reached()
        await gate.reached()
        environment.didEnterBackground()
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(3600))
        }
        try await eventually("The return is not noted") { environment.foregroundGate.isOpen }
        gate.open()
        try await eventually("The OPDS refresh does not end") { library.seriesTitles == ["a"] }

        if isDeleted {
            try environment.deleteSource(source)
        } else {
            try await environment.saveSource(
                existingID: source.id, kind: .taiyaku, name: "Taiyaku", baseURL: newServer.url(""), sourceCredentials: nil
            )
        }
        taiyakuGate.open()
        for activation in [first, onReturn] { try await activation.end().get() }
        #expect(oldServer.requestCount(for: "/api/library/series") == 1)
        // The app reads an edited source by itself, as part of the edit.
        #expect(newServer.requestCount(for: "/api/library/series") == 0)
        #expect(library.seriesTitles == ["a"])
    }

    @Test("Returns send progress again once when what was sent before the absence got no answer", .timeLimit(.minutes(1)))
    func returnWhileProgressIsSent() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let (source, taiyaku) = try await library.addTaiyakuSource()
        taiyaku.listTaiyakuSeries("Taiyaku")
        try environment.progressStore.saveProgress(
            ReadingProgress(volumeID: "\(source.id):work:w1", editionKey: "raw", pageIndex: 1, totalPages: 10),
            needsSync: true
        )
        taiyaku.dropRequests(for: "/api/works/w1", count: 100)
        let progressGate = taiyaku.hold("/api/works/w1")
        let start = Date()
        var activations = [RefreshUnderWay { await environment.handleForegroundActivation(now: start) }]
        await progressGate.reached()
        // Within the minute, so that no refresh sends it as well.
        for seconds in [20.0, 40] {
            environment.didEnterBackground()
            activations.append(RefreshUnderWay {
                await environment.handleForegroundActivation(now: start.addingTimeInterval(seconds))
            })
            try await eventually("The return is not noted") { environment.foregroundGate.isOpen }
        }
        progressGate.open()
        for activation in activations { try await activation.end().get() }
        #expect(taiyaku.requestCount(for: "/api/works/w1") == 2)
    }

    @Test("A return leaves out a Taiyaku source that has been asked for since the app was last away", .timeLimit(.minutes(1)))
    func returnDuringATaiyakuReadThatWasAskedFor() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let (source, taiyaku) = try await library.addTaiyakuSource()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let (first, gate) = try await refreshWithOneListLeft(in: library, taiyaku, now: start)
        environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()

        let (secondGate, taiyakuGate) = (library.server.hold("/series/a"), taiyaku.hold("/api/library/series"))
        // Within the minute, so that this return leaves the source to the person.
        var refreshes = [first, RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(30))
        }]
        await secondGate.reached()
        refreshes.append(RefreshUnderWay { try await environment.refreshSource(source) })
        await taiyakuGate.reached()
        // The app has not left since, as when the person looked at their notifications.
        refreshes.append(RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(3600))
        })
        secondGate.open()
        try await first.end().get()
        taiyakuGate.open()
        for refresh in refreshes { _ = try await refresh.end() }
        #expect(taiyaku.requestCount(for: "/api/library/series") == 2)
    }

    @Test("A Taiyaku refresh that lasted through a second absence is as recent as the return", .timeLimit(.minutes(1)))
    func secondAbsenceDuringATaiyakuRefresh() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let taiyaku = try await library.addTaiyakuSource().server
        let start = Date(timeIntervalSince1970: 1_000_000)
        let (first, gate) = try await refreshWithOneListLeft(in: library, taiyaku, now: start)
        environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()

        let taiyakuGate = taiyaku.hold("/api/library/series")
        let returnDate = start.addingTimeInterval(3600)
        let onReturn = RefreshUnderWay { await environment.handleForegroundActivation(now: returnDate) }
        await taiyakuGate.reached()
        try await first.end().get()
        #expect(environment.lastAutoRefreshDate == returnDate)

        environment.didEnterBackground()
        // Within the minute, so that only the refresh under way can note this return.
        let nextReturnDate = returnDate.addingTimeInterval(30)
        await environment.refreshOnForegroundIfNeeded(now: nextReturnDate)
        #expect(onReturn.result == nil)
        #expect(environment.lastAutoRefreshDate == returnDate)
        taiyakuGate.open()
        try await onReturn.end().get()
        #expect(taiyaku.requestCount(for: "/api/library/series") == 2)
        #expect(environment.lastAutoRefreshDate == nextReturnDate)
    }

    @Test("A Taiyaku refresh on return leaves the time that a later refresh noted", .timeLimit(.minutes(1)))
    func laterRefreshDuringATaiyakuRefresh() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let taiyaku = try await library.addTaiyakuSource().server
        let start = Date(timeIntervalSince1970: 1_000_000)
        let (first, gate) = try await refreshWithOneListLeft(in: library, taiyaku, now: start)
        environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()

        let taiyakuGate = taiyaku.hold("/api/library/series")
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(3600))
        }
        await taiyakuGate.reached()
        try await first.end().get()
        try await library.refresh()
        let later = try #require(environment.lastAutoRefreshDate)
        #expect(later > start.addingTimeInterval(3600))
        #expect(onReturn.result == nil)
        taiyakuGate.open()
        try await onReturn.end().get()
        #expect(environment.lastAutoRefreshDate == later)
    }

    @Test("A Taiyaku refresh on return is noted though the clock was set back", .timeLimit(.minutes(1)))
    func taiyakuRefreshAfterTheClockWasSetBack() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let taiyaku = try await library.addTaiyakuSource().server
        taiyaku.listTaiyakuSeries("Tomorrow")
        let start = Date()
        let tomorrow = start.addingTimeInterval(24 * 3600)
        await environment.refreshOnForegroundIfNeeded(now: tomorrow)
        #expect(environment.lastAutoRefreshDate == tomorrow)
        let (first, gate) = try await refreshWithOneListLeft(in: library, taiyaku, now: start)
        environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()

        let secondGate = library.server.hold("/series/a")
        let returnDate = start.addingTimeInterval(120)
        let onReturn = RefreshUnderWay { await environment.handleForegroundActivation(now: returnDate) }
        try await eventually("The refresh is not noted") { environment.lastAutoRefreshDate == returnDate }
        #expect(first.result == nil)
        secondGate.open()
        for activation in [first, onReturn] { try await activation.end().get() }
    }

    @Test("An activation that the app has left before it begins leaves the refresh to the next return", .timeLimit(.minutes(1)))
    func appLeavesBeforeTheActivationBegins() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        let activation = RefreshUnderWay { await environment.handleForegroundActivation() }
        // Its turn on the main actor is after the call above, and before the task that this call starts.
        await Task { environment.didEnterBackground() }.value
        try await activation.end().get()
        #expect(library.server.requests.isEmpty)
        #expect(environment.lastAutoRefreshDate == nil)

        let returnDate = Date().addingTimeInterval(3600)
        try await library.comeBack(now: returnDate)
        #expect(library.seriesTitles == ["a"])
        #expect(library.server.requests.count == 2)
        #expect(environment.lastAutoRefreshDate == returnDate)
    }

    @Test(
        "A return makes up for the refresh of an activation that is still sending progress and left it out",
        .timeLimit(.minutes(1))
    )
    func returnToAnActivationThatLeftOutItsRefresh() async throws {
        let library = try await OPDSLibrary()
        let (environment, taiyaku) = (library.environment, CatalogServer())
        let source = try await environment.saveSource(
            kind: .taiyaku, name: "Home", baseURL: taiyaku.url(""), sourceCredentials: .apiKey("tyk")
        )
        try environment.progressStore.saveProgress(
            ReadingProgress(volumeID: "\(source.id):work:w1", editionKey: "raw", pageIndex: 1, totalPages: 10),
            needsSync: true
        )
        library.serveSeries(["a"])
        let progressGate = taiyaku.hold("/api/works/w1")
        let activation = RefreshUnderWay { await environment.handleForegroundActivation() }
        // Its turn on the main actor is after the call above, and before the task that this call starts.
        await Task { environment.didEnterBackground() }.value
        await progressGate.reached()
        try await eventually("The refresh is not left out") {
            environment.activeForegroundActivation?.skippedRefresh == true
        }
        #expect(library.server.requests.isEmpty)

        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: Date().addingTimeInterval(3600))
        }
        try await eventually("The source is not read") { library.seriesTitles == ["a"] }
        #expect(activation.result == nil)
        #expect(environment.activeForegroundActivation?.skippedRefresh == false)
        progressGate.open()
        for refresh in [activation, onReturn] { try await refresh.end().get() }
        #expect(library.server.requests.count == 2)
    }

    @Test("A refresh of all leaves the time that a later refresh noted", .timeLimit(.minutes(1)))
    func laterRefreshDuringARefreshOfAll() async throws {
        let library = try await OPDSLibrary()
        let (environment, other) = (library.environment, CatalogServer())
        library.serveSeries(["a"])
        other["/opds"] = .feed(CatalogServer.volumes(["other"]))
        let gate = library.server.hold("/series/a")
        let start = Date(timeIntervalSince1970: 1_000_000)
        let all = RefreshUnderWay { await environment.refreshOnForegroundIfNeeded(now: start) }
        await gate.reached()
        let source = try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: other.url("/opds"), sourceCredentials: nil
        )
        try await environment.refreshSource(source)
        let later = try #require(environment.lastAutoRefreshDate)
        gate.open()
        try await all.end().get()
        #expect(environment.lastAutoRefreshDate == later)
    }

    @Test("A refresh of all is noted though the clock was set back")
    func refreshOfAllAfterTheClockWasSetBack() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        let now = Date()
        await environment.refreshOnForegroundIfNeeded(now: now.addingTimeInterval(24 * 3600))
        await environment.refreshOnForegroundIfNeeded(now: now)
        #expect(environment.lastAutoRefreshDate == now)
    }

    @Test(
        "A return asks the new server of a Taiyaku source that was edited, though the old one has not answered",
        .timeLimit(.minutes(1))
    )
    func returnAfterAnEditDuringATaiyakuRefresh() async throws {
        let library = try await OPDSLibrary()
        let (environment, newServer) = (library.environment, CatalogServer())
        let (source, oldServer) = try await library.addTaiyakuSource()
        oldServer.listTaiyakuSeries("Old")
        newServer.listTaiyakuSeries("New")
        library.serveSeries(["a"])
        let (oldGate, gate) = (oldServer.hold("/api/library/series"), library.server.hold("/series/a"))
        let start = Date(timeIntervalSince1970: 1_000_000)
        let first = RefreshUnderWay { await environment.handleForegroundActivation(now: start) }
        await oldGate.reached()
        await gate.reached()
        try await environment.saveSource(
            existingID: source.id, kind: .taiyaku, name: "Taiyaku", baseURL: newServer.url(""), sourceCredentials: nil
        )
        environment.didEnterBackground()
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(3600))
        }
        try await eventually("The new server is not asked") { library.seriesTitles == ["New"] }
        oldGate.open()
        gate.open()
        for activation in [first, onReturn] { try await activation.end().get() }
        #expect(library.seriesTitles == ["New", "a"])
    }

    @Test("A refresh that lasted through a long absence is as recent as the return", .timeLimit(.minutes(1)))
    func refreshThroughALongAbsence() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries((1...99).map { "s\($0)" })
        library.server.dropRequests(for: "/series/s99", count: 1)
        let gate = library.server.hold("/series/s99")
        let start = Date(timeIntervalSince1970: 1_000_000)
        let first = RefreshUnderWay { await environment.handleForegroundActivation(now: start) }
        await gate.reached()
        try await eventually("Too few requests arrive") { library.server.requests.count == 100 }
        environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()

        let morning = start.addingTimeInterval(8 * 3600)
        try await library.comeBack(now: morning)
        try await first.end().get()
        #expect(environment.lastAutoRefreshDate == morning)
        try await library.comeBack(now: morning.addingTimeInterval(120))
        #expect(library.server.requests.count == 101)
    }

    @Test("A refresh that is done again after a long absence is as recent as the return", .timeLimit(.minutes(1)))
    func refreshDoneAgainAfterALongAbsence() async throws {
        let library = try await OPDSLibrary()
        let (environment, otherServer) = (library.environment, CatalogServer())
        try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: otherServer.url("/opds"), sourceCredentials: nil
        )
        library.serveSeries((1...99).map { "s\($0)" })
        otherServer["/opds"] = .feed(CatalogServer.volumes(["b"]))
        otherServer.dropRequests(for: "/opds", count: 1)
        let (gate, otherGate) = (library.server.hold("/series/s99"), otherServer.hold("/opds"))
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let activation = RefreshUnderWay { await environment.handleForegroundActivation(now: start) }
        await otherGate.reached()
        try await eventually("Too few requests arrive") { library.server.requests.count == 100 }
        try await library.failSaves(true)
        environment.didEnterBackground()
        gate.open()
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        otherGate.open()
        try await library.waitsForTheApp()

        try await library.failSaves(false)
        let morning = start.addingTimeInterval(8 * 3600)
        try await library.comeBack(now: morning)
        try await activation.end().get()
        #expect(environment.lastAutoRefreshDate == morning)
        #expect(library.server.requests.count == 200)
        try await library.comeBack(now: morning.addingTimeInterval(120))
        #expect(library.server.requests.count == 200)
    }

    @Test(
        "A return within the minute does an interrupted refresh again, though it waits for a refresh of all first",
        .timeLimit(.minutes(1))
    )
    func interruptedRefreshInARefreshOfAll() async throws {
        let library = try await OPDSLibrary()
        let (environment, otherServer) = (library.environment, CatalogServer())
        try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: otherServer.url("/opds"), sourceCredentials: nil
        )
        library.serveSeries(["a"])
        otherServer["/opds"] = .feed(CatalogServer.volumes(["other"]))
        let start = Date()
        await environment.refreshOnForegroundIfNeeded(now: start)
        #expect(library.server.requests.count == 2)

        library.serveSeries(["a", "b"])
        otherServer.dropRequests(for: "/opds", count: 1)
        let (gate, otherGate) = (library.server.hold("/series/b"), otherServer.hold("/opds"))
        let all = RefreshUnderWay { await environment.refreshAllSources() }
        await gate.reached()
        await otherGate.reached()
        try await eventually("Too few requests arrive") { library.server.requests.count == 2 + 3 }
        try await library.failSaves(true)
        environment.didEnterBackground()
        gate.open()
        try await eventually("The refresh does not end") { !environment.isRefreshing(library.source) }
        otherGate.open()
        try await library.waitsForTheApp()

        try await library.failSaves(false)
        try await library.comeBack(now: start.addingTimeInterval(30))
        try await all.end().get()
        #expect(library.seriesTitles.contains("b"))
        #expect(library.server.requests.count == 2 + 3 + 3)
        #expect(otherServer.requests.count == 1 + 2)
    }

    @Test(
        "A source that is deleted, or edited, while its refresh waits ends the wait",
        .timeLimit(.minutes(1)), arguments: [false, true]
    )
    func sourceChangesWhileItsRefreshWaits(isDeleted: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, newServer) = (library.environment, CatalogServer())
        library.serveSeries(["old"])
        newServer["/opds"] = .feed(CatalogServer.navigation(["new"]))
        newServer["/series/new"] = .feed(CatalogServer.volumes(["new-1"]))
        library.server.dropRequests(for: "/series/old", count: 1)
        let gate = library.server.hold("/series/old")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()

        if isDeleted {
            try environment.deleteSource(library.source)
        } else {
            try await environment.saveSource(
                existingID: library.source.id, kind: .opds, name: "Komga", baseURL: newServer.url("/opds"),
                sourceCredentials: .basic(username: "new", password: "new")
            )
        }
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(try environment.catalogStore.fetchSeries(sourceID: library.source.id).isEmpty)
        let records = library.defaults.data(forKey: "dev.taiyaku.opdsRefreshes.v1") ?? Data("{}".utf8)
        #expect(String(decoding: records, as: UTF8.self) == "{}")

        try await library.comeBack()
        #expect(library.server.requests.count == 2)
        #expect(library.seriesTitles == (isDeleted ? [] : ["new"]))
        #expect(environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("A linked server's list that the app left behind is asked again", .timeLimit(.minutes(1)))
    func linkedListLostInTheBackground() async throws {
        let library = try await OPDSLibrary()
        let (environment, partner) = (library.environment, CatalogServer())
        partner["/opds"] = .feed(CatalogServer.volumes(["partner-1"]))
        library.serveSeries(["a", "old"])
        try await library.refresh()
        library.server["/opds"] = .feed(CatalogServer.navigation(
            ["a"], links: [("Partner", partner.url("/opds").absoluteString)]
        ))
        try await library.refresh()
        #expect(library.seriesTitles == ["Partner", "a", "old"])

        partner.dropRequests(for: "/opds", count: 1)
        let gate = partner.hold("/opds")
        let requestsBefore = library.server.requests.count
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        try await eventually("Too few requests arrive") { library.server.requests.count == requestsBefore + 2 }
        environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()

        try await library.comeBack()
        try await refresh.end().get()
        #expect(partner.requests.count == 3)
        #expect(environment.refreshNotices(for: .all).isEmpty)
        // What the server dropped goes only with a complete refresh, the second one that misses it.
        #expect(library.seriesTitles == ["Partner", "a"])
    }

    @Test(
        "A refresh whose save failed after the app left is done again on return",
        .timeLimit(.minutes(1)), arguments: [false, true]
    )
    func saveFailsInTheBackground(isAutomatic: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        try await library.refresh()

        library.serveSeries(["a", "b"])
        let gate = library.server.hold("/series/b")
        let refresh = RefreshUnderWay {
            if isAutomatic {
                await environment.refreshOnForegroundIfNeeded(now: Date().addingTimeInterval(1000))
            } else {
                await #expect(throws: CancellationError.self) { try await library.refresh() }
            }
        }
        await gate.reached()
        try await eventually("Too few requests arrive") { library.server.requests.count == 2 + 3 }
        try await library.failSaves(true)
        environment.didEnterBackground()
        gate.open()
        try await refresh.end().get()
        #expect(environment.refreshNotices(for: .all).isEmpty)
        #expect(library.seriesTitles == ["a"])

        try await library.failSaves(false)
        // Within the minute in which no refresh runs by itself.
        for _ in 1...2 {
            try await library.comeBack()
            #expect(library.seriesTitles == ["a", "b"])
            #expect(library.server.requests.count == 2 + 3 + 3)
        }
    }

    @Test("A refresh that the app left during its save, which then failed, is done again on return", .timeLimit(.minutes(1)))
    func appLeavesDuringTheSave() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        let gate = CatalogServer.Gate()
        try await library.failSaves(true, after: gate)
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        environment.didEnterBackground()
        gate.open()
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(environment.refreshNotices(for: .all).isEmpty)

        try await library.failSaves(false)
        try await library.comeBack()
        #expect(library.seriesTitles == ["a"])
        #expect(library.server.requests.count == 2 + 2)
    }

    @Test(
        "A refresh that cannot be saved after the return is told, though the app had left during it",
        .timeLimit(.minutes(1))
    )
    func saveFailsAfterTheReturn() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        library.server.dropRequests(for: "/series/a", count: 1)
        let gate = library.server.hold("/series/a")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()

        try await library.failSaves(true)
        let morning = Date().addingTimeInterval(8 * 3600)
        try await library.comeBack(now: morning)
        let result = try await refresh.end()
        #expect(throws: DatabaseError.self) { try result.get() }
        let notice = environment.refreshNotices(for: .all).first
        #expect(notice?.message.contains("It could not be saved.") == true)
        #expect(library.server.requests.count == 3)
        try await library.comeBack(now: morning.addingTimeInterval(2))
        #expect(library.server.requests.count == 3)
    }

    @Test("A refresh that cannot be saved while the app is in front is told, also when the app had left before it")
    func saveFailsInFront() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        try await library.failSaves(true)
        environment.didEnterBackground()
        try await library.comeBack()
        let notice = environment.refreshNotices(for: .all).first
        #expect(notice?.message.contains("It could not be saved.") == true)
        #expect(library.server.requests.count == 2)
    }

    @Test(
        "On return within the minute the directions are synced, and the refresh that waited goes on",
        .timeLimit(.minutes(1))
    )
    func interruptedRefreshBesideATaiyakuSource() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let taiyaku = try await library.addTaiyakuSource().server
        taiyaku.listTaiyakuSeries("Taiyaku")
        library.serveSeries(["a"])
        let start = Date()
        await environment.refreshOnForegroundIfNeeded(now: start)
        #expect(library.server.requests.count == 2)
        library.server.dropRequests(for: "/opds", count: 1)
        let gate = library.server.hold("/opds")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()

        for _ in 1...2 {
            let askedBefore = taiyaku.requests.count
            let onReturn = RefreshUnderWay {
                await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(30))
            }
            try await onReturn.end().get()
            #expect(taiyaku.requests.dropFirst(askedBefore).map(\.url?.path) == ["/api/me"])
            try await refresh.end().get()
            #expect(library.server.requests.count == 2 + 3)
        }
    }

    @Test(
        "On return within the minute the refresh that waited does not wait for Taiyaku direction sync",
        .timeLimit(.minutes(1))
    )
    func interruptedRefreshDoesNotWaitForTaiyakuSync() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let taiyaku = try await library.addTaiyakuSource().server
        taiyaku.listTaiyakuSeries("Taiyaku")
        library.serveSeries(["a"])
        let start = Date()
        await environment.refreshOnForegroundIfNeeded(now: start)
        library.server.dropRequests(for: "/opds", count: 1)
        let gate = library.server.hold("/opds")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()

        let taiyakuGate = taiyaku.hold("/api/me")
        let onReturn = RefreshUnderWay {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(30))
        }
        await taiyakuGate.reached()
        try await refresh.end().get()
        #expect(onReturn.result == nil)
        taiyakuGate.open()
        try await onReturn.end().get()
    }

    @Test(
        "On return within the minute the refresh that could not be saved does not wait for Taiyaku direction sync",
        .timeLimit(.minutes(1))
    )
    func refreshDoneAgainDoesNotWaitForTaiyakuSync() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let taiyaku = try await library.addTaiyakuSource().server
        taiyaku.listTaiyakuSeries("Taiyaku")
        library.serveSeries(["a"])
        let start = Date()
        await environment.refreshOnForegroundIfNeeded(now: start)
        library.serveSeries(["a", "b"])
        let gate = library.server.hold("/series/b")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        try await eventually("Too few requests arrive") { library.server.requests.count == 2 + 3 }
        try await library.failSaves(true)
        environment.didEnterBackground()
        gate.open()
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }

        try await library.failSaves(false)
        let taiyakuGate = taiyaku.hold("/api/me")
        let onReturn = RefreshUnderWay {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(30))
        }
        await taiyakuGate.reached()
        try await eventually("The refresh is not done again") { library.seriesTitles == ["Taiyaku", "a", "b"] }
        #expect(onReturn.result == nil)
        taiyakuGate.open()
        try await onReturn.end().get()
    }

    @Test(
        "A pull ends when the app leaves, and its refresh goes on to the end",
        .timeLimit(.minutes(1)), arguments: [false, true]
    )
    func pullThatTheAppLeaves(ofOneSource: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        environment.longestPull = .seconds(60)
        if ofOneSource { environment.selectedLibraryScope = .source(sourceID: library.source.id) }
        library.serveSeries(["a", "b"])
        let gate = library.server.hold("/series/b")
        let pull = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        await gate.reached()
        environment.didEnterBackground()
        try await pull.end().get()
        #expect(environment.isRefreshing)
        #expect(environment.isRefreshing(library.source))
        gate.open()
        try await library.comeBack()
        try await eventually("The refresh does not end") { !environment.isRefreshing }
        #expect(library.seriesTitles == ["a", "b"])
    }

    @Test(
        "A pull ends before a slow refresh does, and the refresh goes on to the end",
        .timeLimit(.minutes(1)), arguments: [false, true]
    )
    func pullOfASlowSource(ofOneSource: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        environment.longestPull = .milliseconds(20)
        if ofOneSource { environment.selectedLibraryScope = .source(sourceID: library.source.id) }
        library.serveSeries(["a", "b"])
        let gate = library.server.hold("/series/b")
        let pull = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        await gate.reached()
        try await pull.end().get()
        #expect(environment.isRefreshing(library.source))
        gate.open()
        try await eventually("The refresh does not end") { !environment.isRefreshing }
        #expect(library.seriesTitles == ["a", "b"])
    }

    @Test(
        "A second pull of a slow Taiyaku source waits for the refresh of the first, and one after its end reads again",
        .timeLimit(.minutes(1))
    )
    func secondPullOfASlowSource() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        environment.longestPull = .milliseconds(20)
        let (source, taiyaku) = try await library.addTaiyakuSource()
        taiyaku.listTaiyakuSeries("Taiyaku")
        environment.selectedLibraryScope = .source(sourceID: source.id)
        let gate = taiyaku.hold("/api/library/series")
        let first = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        await gate.reached()
        try await first.end().get()
        let second = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        try await second.end().get()
        #expect(environment.isRefreshing(source))
        environment.longestPull = .seconds(60)
        let third = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        // Long enough for a pull that waits for nothing to end.
        try await Task.sleep(for: .milliseconds(100))
        #expect(third.result == nil)
        gate.open()
        try await third.end().get()
        // A second read would have to end as well, so its request is among those counted.
        try await eventually("The refresh does not end") { !environment.isRefreshing }
        #expect(taiyaku.requestCount(for: "/api/library/series") == 1)

        let fourth = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        try await fourth.end().get()
        #expect(taiyaku.requestCount(for: "/api/library/series") == 2)
    }

    @Test("A pull after an absence does not wait for the refresh from before it", .timeLimit(.minutes(1)))
    func secondPullAfterAnAbsence() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        environment.longestPull = .seconds(60)
        let (source, taiyaku) = try await library.addTaiyakuSource()
        taiyaku.listTaiyakuSeries("Taiyaku")
        environment.selectedLibraryScope = .source(sourceID: source.id)
        let gate = taiyaku.hold("/api/library/series")
        let first = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        await gate.reached()
        environment.didEnterBackground()
        try await first.end().get()
        // Only the gate, because the whole return reads the source by itself.
        environment.foregroundGate.open()
        let second = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        try await eventually("The pull does not read") { taiyaku.requestCount(for: "/api/library/series") == 2 }
        gate.open()
        try await second.end().get()
        try await eventually("The refresh does not end") { !environment.isRefreshing }
    }

    @Test(
        "A pull after an edit reads the new server, and the next pull waits for that though the old refresh has ended",
        .timeLimit(.minutes(1))
    )
    func secondPullAfterAnEdit() async throws {
        let library = try await OPDSLibrary()
        let (environment, newServer) = (library.environment, CatalogServer())
        environment.longestPull = .seconds(60)
        let (source, oldServer) = try await library.addTaiyakuSource()
        oldServer.listTaiyakuSeries("Old")
        newServer.listTaiyakuSeries("New")
        environment.selectedLibraryScope = .source(sourceID: source.id)
        let (oldGate, newGate) = (oldServer.hold("/api/library/series"), newServer.hold("/api/library/series"))
        let first = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        await oldGate.reached()
        try await environment.saveSource(
            existingID: source.id, kind: .taiyaku, name: "Taiyaku", baseURL: newServer.url(""), sourceCredentials: nil
        )
        let second = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        try await eventually("The new server is not asked") {
            newServer.requestCount(for: "/api/library/series") == 1
        }
        oldGate.open()
        try await first.end().get()
        #expect(second.result == nil)
        let third = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        // Long enough for a pull that waits for nothing to end.
        try await Task.sleep(for: .milliseconds(100))
        #expect(third.result == nil)
        newGate.open()
        for pull in [second, third] { try await pull.end().get() }
        #expect(newServer.requestCount(for: "/api/library/series") == 1)
        #expect(library.seriesTitles == ["New"])
    }

    /// Neither edit drops the groups, and a new name leaves even their arrangement as it was.
    @Test(
        "A pull on a group after an edit of its server that keeps the groups reads the server again",
        .timeLimit(.minutes(1)), arguments: [(name: "Renamed", password: "old"), (name: "Taiyaku", password: "new")]
    )
    func secondPullOnAGroupAfterAnEdit(name: String, password: String) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        environment.longestPull = .seconds(60)
        let (source, server) = try await library.addTaiyakuSource()
        func edit(name: String, password: String) async throws {
            try await environment.saveSource(
                existingID: source.id, kind: .taiyaku, name: name, baseURL: source.baseURL,
                sourceCredentials: .basic(username: "reader", password: password)
            )
        }
        func list(_ title: String) {
            server.listTaiyakuSeries(title)
            for query in ["library=11", "group=7"] {
                server["/api/library/series?\(query)"] = server["/api/library/series"]
            }
            server["/api/library/status"] = .feed(#"""
            {
              "libraries": [{ "id": 11, "name": "Volumes", "scanned": true }], "restricted": false,
              "arrangement": [{ "kind": "group", "id": 7, "name": "Manga", "libraries": [11] }]
            }
            """#)
        }
        try await edit(name: "Taiyaku", password: "old")
        list("Old")
        await environment.refresh(scope: .source(sourceID: source.id))
        let group = LibraryScope.taiyakuGroup(
            sourceID: source.id, groupID: TaiyakuLibraryGroup.id(sourceID: source.id, remoteID: 7)
        )
        environment.selectedLibraryScope = group
        #expect(environment.scopedSeries(for: group).map(\.title) == ["Old"])

        let oldGate = server.hold("/api/library/series?group=7")
        let first = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        await oldGate.reached()
        server.hold("/api/library/series?group=7").open()
        list("New")
        try await edit(name: name, password: password)
        #expect(environment.selectedLibraryScope == group)
        let second = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        try await second.end().get()

        #expect(first.result == nil)
        #expect(environment.scopedSeries(for: group).map(\.title) == ["New"])
        oldGate.open()
        try await first.end().get()
        #expect(environment.scopedSeries(for: group).map(\.title) == ["New"])
    }

    @Test("A pull of another source does not wait for the refresh of the first", .timeLimit(.minutes(1)))
    func secondPullOfAnotherSource() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        environment.longestPull = .seconds(60)
        let (source, taiyaku) = try await library.addTaiyakuSource()
        taiyaku.listTaiyakuSeries("Taiyaku")
        library.serveSeries(["a"])
        environment.selectedLibraryScope = .source(sourceID: source.id)
        let gate = taiyaku.hold("/api/library/series")
        let first = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        await gate.reached()
        environment.selectedLibraryScope = .source(sourceID: library.source.id)
        let second = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        try await second.end().get()
        #expect(library.seriesTitles == ["a"])
        #expect(first.result == nil)
        gate.open()
        try await first.end().get()
    }

    @Test(
        "A pull on a page without another sign of loading ends with its work or when the app leaves, at no limit",
        .timeLimit(.minutes(1)), arguments: [false, true]
    )
    func pullOnAPage(appLeaves: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        environment.longestPull = .milliseconds(1)
        library.serveSeries(["a"])
        let gate = library.server.hold("/series/a")
        let work = Task { await environment.refreshAllSources() }
        let pull = RefreshUnderWay { await environment.waitForPull(work) }
        await gate.reached()
        try await Task.sleep(for: .milliseconds(50))
        #expect(pull.result == nil)
        if appLeaves {
            environment.didEnterBackground()
            try await pull.end().get()
            #expect(environment.isRefreshing)
            #expect(!work.isCancelled)
            gate.open()
            try await library.comeBack()
        } else {
            gate.open()
            try await pull.end().get()
        }
        try await eventually("The refresh does not end") { !environment.isRefreshing }
        #expect(library.seriesTitles == ["a"])
    }

    @Test("A pull lasts as long as a quick refresh while the app stays in front", .timeLimit(.minutes(1)))
    func pullInFront() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        environment.longestPull = .seconds(60)
        library.serveSeries(["a"])
        let gate = library.server.hold("/series/a")
        let pull = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        await gate.reached()
        try await Task.sleep(for: .milliseconds(50))
        #expect(pull.result == nil)
        gate.open()
        try await pull.end().get()
        #expect(!environment.isRefreshing)
        #expect(library.seriesTitles == ["a"])
    }

    @Test("A failure after the app returned is told, though the refresh began before it left", .timeLimit(.minutes(1)))
    func returnDuringInterruptedRefresh() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.server["/opds"] = .failure(.timedOut)
        let gate = library.server.hold("/opds")
        let refresh = RefreshUnderWay { await environment.refreshOnForegroundIfNeeded() }
        await gate.reached()
        environment.didEnterBackground()
        let onReturn = RefreshUnderWay { await environment.refreshOnForegroundIfNeeded() }
        try await eventually("The return is not noted") { environment.foregroundGate.isOpen }
        gate.open()
        try await refresh.end().get()
        try await onReturn.end().get()
        // One that does not count, because the app left during it, and the three tries of the root.
        #expect(library.server.requests.count == 1 + 3)
        #expect(environment.refreshNotices(for: .all).count == 1)
    }

    @Test(
        "A malformed entry in a refresh that the app left behind is told, and starts no other refresh",
        .timeLimit(.minutes(1))
    )
    func interruptedRefreshWithAMalformedEntry() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a", "b"])
        library.server["/series/b"] = .feed(CatalogServer.feed(volumes: [CatalogServer.volume("b-1"), "7"]))
        let start = Date(timeIntervalSince1970: 1_000_000)
        let gate = library.server.hold("/series/b")
        let refresh = RefreshUnderWay { await environment.refreshOnForegroundIfNeeded(now: start) }
        await gate.reached()
        // One that is not sent yet would wait for the app.
        try await eventually("Too few requests arrive") { library.server.requests.count == 3 }
        environment.didEnterBackground()
        gate.open()
        try await refresh.end().get()
        #expect(environment.refreshNotices(for: .all).count == 1)
        try await library.comeBack(now: start.addingTimeInterval(2))
        #expect(library.server.requests.count == 3)
    }

    @Test(
        "What a server answers in a refresh that the app left behind is told, and starts no other refresh",
        .timeLimit(.minutes(1)),
        arguments: [
            CatalogServer.Answer.status(404), .status(500), .status(401), .feed(CatalogServer.signIn),
            .feed("Not a feed"), .failure(.badServerResponse),
        ]
    )
    func interruptedRefreshWithAListThatFails(answer: CatalogServer.Answer) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a", "b"])
        library.server["/series/b"] = answer
        let start = Date(timeIntervalSince1970: 1_000_000)
        let gate = library.server.hold("/series/b")
        let refresh = RefreshUnderWay { await environment.refreshOnForegroundIfNeeded(now: start) }
        await gate.reached()
        try await eventually("Too few requests arrive") { library.server.requests.count == 3 }
        environment.didEnterBackground()
        gate.open()
        try await refresh.end().get()
        #expect(library.seriesTitles == ["a"])
        #expect(environment.refreshNotices(for: .all).count == 1)
        try await library.comeBack(now: start.addingTimeInterval(5))
        #expect(library.server.requests.count == 3)
    }

    @Test("A linked server that cannot be reached starts no other refresh either", .timeLimit(.minutes(1)))
    func interruptedRefreshWithALinkedServerThatIsGone() async throws {
        let library = try await OPDSLibrary()
        let (environment, gone) = (library.environment, CatalogServer())
        library.serveSeries(["a"])
        library.server["/opds"] = .feed(CatalogServer.navigation(
            ["a"], links: [("Gone", gone.url("/opds").absoluteString)]
        ))
        gone["/opds"] = .failure(.cannotFindHost)
        let start = Date(timeIntervalSince1970: 1_000_000)
        let gate = gone.hold("/opds")
        let refresh = RefreshUnderWay { await environment.refreshOnForegroundIfNeeded(now: start) }
        await gate.reached()
        try await eventually("Too few requests arrive") { library.server.requests.count == 2 }
        environment.didEnterBackground()
        gate.open()
        try await refresh.end().get()
        #expect(environment.refreshNotices(for: .all).count == 1)
        try await library.comeBack(now: start.addingTimeInterval(5))
        #expect(library.server.requests.count == 2)
        #expect(gone.requests.count == 1)
    }

    @Test("A catalog that answers with an error in a refresh that the app left behind is told", .timeLimit(.minutes(1)))
    func interruptedRefreshOfACatalogThatFails() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.server["/opds"] = .status(503)
        let gate = library.server.hold("/opds")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        environment.didEnterBackground()
        gate.open()
        let result = try await refresh.end()
        #expect(throws: OPDSError.self) { try result.get() }
        #expect(environment.refreshNotices(for: .all).count == 1)
    }

    // MARK: - How often

    @Test("After a refresh that did not reach the catalog the next one does not wait")
    func refreshAfterAFailure() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries((1...99).map { "s\($0)" })
        let start = Date()
        await environment.refreshOnForegroundIfNeeded(now: start)
        let root = library.server["/opds"]
        library.server["/opds"] = .status(503)
        await environment.refreshAllSources()
        #expect(environment.refreshNotices(for: .all).count == 1)
        library.server["/opds"] = root
        let before = library.server.requests.count
        await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(120))
        #expect(library.server.requests.count == before + 100)
        #expect(environment.refreshNotices(for: .all).isEmpty)
    }

    @Test("A list that failed is asked for again after half an hour at most")
    func waitAfterFailedLists() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        func wait(feedCount: Int, gaps: OPDSCrawlGaps) -> TimeInterval {
            var record = OPDSRefreshRecord()
            let index = OPDSLibraryIndex(series: [], volumes: [], editions: [], feedCount: feedCount, gaps: gaps)
            record.note(index, isFirstRead: false, startedAt: start, wasAskedFor: false)
            #expect(!record.isDue(at: start.addingTimeInterval(record.wait - 1)))
            #expect(record.isDue(at: start.addingTimeInterval(record.wait)))
            return record.wait
        }
        #expect(wait(feedCount: 5000, gaps: OPDSCrawlGaps()) == 20_000)
        #expect(wait(feedCount: 5000, gaps: OPDSCrawlGaps(failedFeeds: 1)) == 1800)
        #expect(wait(feedCount: 100, gaps: OPDSCrawlGaps(failedFeeds: 1)) == 400)
        // A list read late is no failure, and with the short wait a server that is late every time would be read in
        // full every half hour.
        #expect(wait(feedCount: 5000, gaps: OPDSCrawlGaps(readOutOfTurn: true)) == 20_000)
        // These are there again the next time.
        #expect(wait(feedCount: 5000, gaps: OPDSCrawlGaps(unreadableItems: 1, reachedLimit: true)) == 20_000)
    }

    @Test("A catalog that was read but could not be saved is not read again at every return")
    func waitAfterFailureToSave() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var record = OPDSRefreshRecord()
        let error = CocoaError(.fileWriteOutOfSpace)
        func note(feedCount: Int?) {
            record.note(
                error, feedCount: feedCount, isFirstRead: false, hasSeries: true, startedAt: start, wasAskedFor: false
            )
        }
        note(feedCount: 100)
        #expect(!record.isDue(at: start.addingTimeInterval(399)))
        note(feedCount: 5000)
        #expect(record.isDue(at: start.addingTimeInterval(1800)))
        note(feedCount: nil)
        #expect(record.isDue(at: start))
    }

    @Test("A clock that was set back does not stop the refreshes")
    func clockSetBack() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a"])
        // A clock that was set back leaves the time noted ahead of it.
        let start = Date().addingTimeInterval(24 * 3600)
        await library.environment.refreshOnForegroundIfNeeded(now: start)
        for (offset, count) in [(-7200.0, 4), (-7141, 4), (-7000, 6)] {
            await library.environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(offset))
            #expect(library.server.requests.count == count, "\(offset)")
        }
    }

    @Test("The larger a catalog, the longer until it refreshes by itself again")
    func refreshInterval() async throws {
        let library = try await OPDSLibrary()
        var environment = library.environment
        library.serveSeries((1...99).map { "s\($0)" })
        let start = Date(timeIntervalSince1970: 1_000_000)
        func requests(after seconds: TimeInterval) async -> Int {
            let before = library.server.requests.count
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(seconds))
            return library.server.requests.count - before
        }
        #expect(await requests(after: 0) == 100)
        #expect(await requests(after: 399) == 0)
        #expect(await requests(after: 400) == 100)

        // A new launch does not start over, and a clock that was set back does not put the refresh off.
        func relaunch() {
            environment = AppEnvironment(
                database: environment.database, userDefaults: library.defaults, urlSession: CatalogServer.session()
            )
        }
        relaunch()
        #expect(await requests(after: 799) == 0)
        library.serveSeries(["a"])
        #expect(await requests(after: -1000) == 2)
        #expect(await requests(after: -941) == 0)
        #expect(await requests(after: -940) == 2)

        // A person does not wait.
        let before = library.server.requests.count
        await environment.refreshAllSources()
        #expect(library.server.requests.count == before + 2)
    }

    @Test("A person who asks while a refresh runs by itself also gets the sources it left out")
    func askingDuringAutomaticRefresh() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let other = CatalogServer()
        library.serveSeries((1...50).map { "s\($0)" })
        other["/opds"] = .feed(CatalogServer.volumes(["other"]))
        let start = Date(timeIntervalSince1970: 1_000_000)
        await environment.refreshOnForegroundIfNeeded(now: start)
        try await environment.saveSource(kind: .opds, name: "Other", baseURL: other.url("/opds"), sourceCredentials: nil)
        #expect(library.server.requests.count == 51)

        let gate = other.hold("/opds")
        let automatic = Task { await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(61)) }
        await gate.reached()
        let asked = Task { await environment.refreshAllSources() }
        await Task.yield()
        gate.open()
        await automatic.value
        await asked.value
        #expect(other.requests.count == 1)
        #expect(library.server.requests.count == 102)
    }

    @Test("Two refreshes of one source at a time share a crawl")
    func sharedRefresh() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a"])
        let gate = library.server.hold("/opds")
        let environment = library.environment
        let first = Task { await environment.refreshAllSources() }
        await gate.reached()
        let second = Task { await environment.refreshSourceReportingError(library.source) }
        await Task.yield()
        gate.open()
        await first.value
        await second.value
        #expect(library.server.requests.count == 2)
        #expect(library.seriesTitles == ["a"])
    }

    // MARK: - Catalogs that link in circles

    @Test("Lists that link to each other and pages that link in a circle end, and count as read")
    func circles() async throws {
        let library = try await OPDSLibrary()
        library.server["/opds"] = .feed(CatalogServer.navigation(["a", "b"], next: "/opds?page=2"))
        library.server["/opds?page=2"] = .feed(CatalogServer.navigation(["b"], next: "/opds"))
        library.server["/series/a"] = .feed(CatalogServer.volumes(
            ["a-1", "a-2"], links: [("b", "/series/b"), ("Up", "/opds"), ("a", "/series/a")]
        ))
        library.server["/series/b"] = .feed(CatalogServer.volumes(["b-1"], links: [("a", "/series/a")]))
        try await library.refresh()
        #expect(library.seriesTitles == ["a", "b"])
        #expect(library.server.requests.count == 4)

        library.server["/series/a"] = .feed(CatalogServer.volumes(["a-1"], links: [("b", "/series/b")]))
        try await library.refresh()
        try await library.refresh()
        #expect(try library.volumeIDs(inSeries: "a") == ["a-1"])
    }
}

// MARK: - Helpers

/// An environment with one OPDS source, whose server is a stub.
@MainActor
final class OPDSLibrary {
    let server = CatalogServer()
    let environment: AppEnvironment
    let source: Source
    let defaults: UserDefaults

    init(credentials: any CredentialProvider = InMemoryCredentialProvider()) async throws {
        defaults = InMemoryUserDefaults(suiteName: "taiyaku.test.\(UUID().uuidString)")
        environment = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            credentials: credentials,
            userDefaults: defaults,
            urlSession: CatalogServer.session()
        )
        environment.opdsCrawlPatience = .withoutPauses
        source = try await environment.saveSource(
            kind: .opds,
            name: "Komga",
            baseURL: server.url("/opds"),
            sourceCredentials: .basic(username: "reader", password: "hunter2")
        )
    }

    /// A root that lists these series, with one volume in each.
    func serveSeries(_ names: [String], next: String? = nil) {
        server.listOPDSSeries(names, next: next)
    }

    func refresh() async throws {
        try await environment.refreshSource(source)
    }

    /// Adds a Taiyaku source, whose server is a stub as well.
    func addTaiyakuSource() async throws -> (source: Source, server: CatalogServer) {
        let taiyaku = CatalogServer()
        let source = try await environment.saveSource(
            kind: .taiyaku, name: "Taiyaku", baseURL: taiyaku.url(""), sourceCredentials: nil
        )
        return (source, taiyaku)
    }

    /// Makes each refresh that finds a series fail when it is saved, or lets them be saved again. With a title only that
    /// series fails, and others can be stored before it. With a gate the save fails only when that opens.
    func failSaves(_ fails: Bool, ofSeries title: String? = nil, after gate: CatalogServer.Gate? = nil) async throws {
        let condition = title.map { "WHEN NEW.title = '\($0)' " } ?? ""
        try await environment.database.dbQueue.write { db in
            db.add(function: DatabaseFunction("pass_gate", argumentCount: 0) { _ in
                gate?.pass()
                return nil
            })
            try db.execute(sql: fails
                ? """
                CREATE TRIGGER fail BEFORE INSERT ON series \(condition)
                BEGIN SELECT pass_gate(); SELECT RAISE(ABORT, 'no'); END
                """
                : "DROP TRIGGER fail")
        }
    }

    /// Returns once this many requests of a refresh wait for the app to come back.
    func waitsForTheApp(requests count: Int = 1, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually("The refresh does not wait for the app", sourceLocation: sourceLocation) {
            environment.foregroundGate.waiterCount == count
        }
    }

    /// Brings the app back to the front, and returns once all that it does then has ended.
    func comeBack(now: Date = Date()) async throws {
        let activation = RefreshUnderWay { [environment] in await environment.handleForegroundActivation(now: now) }
        try await activation.end().get()
    }

    var seriesTitles: [String] {
        environment.series.map(\.title).sorted()
    }

    func series(_ title: String) -> Series? {
        environment.series.first { $0.title == title }
    }

    func volumeID(_ name: String) -> String {
        "\(source.id):vol:\(name)"
    }

    /// The names of the volumes in a series, in alphabetical order.
    func volumeIDs(inSeries title: String) throws -> [String] {
        let id = try #require(series(title)?.id)
        return try environment.catalogStore.fetchVolumes(seriesID: id, includeEPUB: true)
            .map { String($0.id.dropFirst(volumeID("").count)) }
            .sorted()
    }
}

extension OPDSRefreshRecord {
    /// After a full read.
    mutating func note(_ index: OPDSLibraryIndex, isFirstRead: Bool, startedAt date: Date, wasAskedFor: Bool) {
        note(index, after: .full, isFirstRead: isFirstRead, startedAt: date, wasAskedFor: wasAskedFor)
    }

    /// After a full read.
    mutating func note(
        _ error: any Error, feedCount: Int?, isFirstRead: Bool, hasSeries: Bool?, startedAt date: Date, wasAskedFor: Bool
    ) {
        note(
            error, after: .full, feedCount: feedCount, isFirstRead: isFirstRead, hasSeries: hasSeries, startedAt: date,
            wasAskedFor: wasAskedFor
        )
    }
}

extension AppEnvironment {
    /// Holds each save of a series back in the middle of its write, until the gate opens or the save is cancelled.
    /// Nothing else can use the database then, so what a test does on the main actor with it waits as well.
    func holdSaves(ofSeries title: String) async throws -> CatalogServer.Gate {
        let gate = CatalogServer.Gate()
        try await database.dbQueue.write { db in
            db.add(function: DatabaseFunction("hold_save", argumentCount: 0) { _ in
                gate.passUnlessCancelled()
                return nil
            })
            try db.execute(sql: """
                CREATE TRIGGER hold BEFORE INSERT ON series WHEN NEW.title = '\(title)'
                BEGIN SELECT hold_save(); END
                """)
        }
        return gate
    }
}

/// A refresh whose end a test looks for. To await one that waits for the app for good would hang the test, and no time
/// limit could end it.
@MainActor
final class RefreshUnderWay {
    /// What it has ended with, if it has.
    private(set) var result: Result<Void, any Error>?

    init(_ refresh: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                result = .success(try await refresh())
            } catch {
                result = .failure(error)
            }
        }
    }

    func end(sourceLocation: SourceLocation = #_sourceLocation) async throws -> Result<Void, any Error> {
        try await eventually("The refresh does not end", sourceLocation: sourceLocation) { result != nil }
        return try #require(result)
    }
}

/// Returns once the condition holds, and fails when it does not within ten seconds.
@MainActor
func eventually(
    _ failure: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () throws -> Bool
) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while try !condition() {
        try #require(ContinuousClock.now < deadline, failure, sourceLocation: sourceLocation)
        try await Task.sleep(for: .milliseconds(2))
    }
}

/// An OPDS 2.0 server whose feeds a test sets by path, and which keeps the requests it gets.
final class CatalogServer: @unchecked Sendable {
    enum Answer: Sendable {
        case feed(String)
        case page(String, type: String)
        case status(Int)
        case failure(URLError.Code)
    }

    /// Holds the answer to one address back until it is opened.
    final class Gate: Sendable {
        private let arrivals = AsyncStream<Void>.makeStream()
        private let exit = DispatchSemaphore(value: 0)

        func reached() async {
            for await _ in arrivals.stream { return }
        }

        func open() {
            for _ in 0..<32 { exit.signal() }
        }

        func pass() {
            arrivals.continuation.yield()
            // Longer than `eventually` waits, so that a test that needs the answer held back cannot pass without it.
            _ = exit.wait(timeout: .now() + 30)
        }

        /// As `pass`, but goes on once the task it is called in is cancelled. An edit cancels a save and then waits on the
        /// main actor for the database, where nobody could open the gate.
        func passUnlessCancelled() {
            arrivals.continuation.yield()
            let deadline = ContinuousClock.now + .seconds(10)
            while !Task.isCancelled {
                if exit.wait(timeout: .now() + .milliseconds(1)) == .success { return }
                guard ContinuousClock.now < deadline else {
                    Issue.record("The gate was not opened, and what waited there was not cancelled")
                    return
                }
            }
        }
    }

    let host = "catalog-\(UUID().uuidString.lowercased()).local"
    private let lock = NSLock()
    private var answers: [String: Answer] = [:]
    private var gates: [String: Gate] = [:]
    private var requestsToDrop: [String: Int] = [:]
    private var received: [URLRequest] = []
    private var ended: [URLRequest] = []

    init() {
        CatalogProtocol.servers.withLock { $0[host] = self }
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogProtocol.self]
        return URLSession(configuration: configuration)
    }

    func url(_ path: String) -> URL {
        URL(string: "https://\(host)\(path)")!
    }

    subscript(path: String) -> Answer? {
        get { lock.withLock { answers[path] } }
        set { lock.withLock { answers[path] = newValue } }
    }

    var requests: [URLRequest] {
        lock.withLock { received }
    }

    /// The requests that the app ended before they were answered.
    var requestsEndedEarly: [URLRequest] {
        lock.withLock { ended }
    }

    fileprivate func noteEarlyEnd(of request: URLRequest) {
        lock.withLock { ended.append(request) }
    }

    func hold(_ path: String) -> Gate {
        let gate = Gate()
        lock.withLock { gates[path] = gate }
        return gate
    }

    /// Answers with a root that lists these series, with one volume in each.
    func listOPDSSeries(_ names: [String], next: String? = nil) {
        self["/opds"] = .feed(Self.navigation(names, next: next))
        for name in names {
            self["/series/\(name)"] = .feed(Self.volumes(["\(name)-1"]))
        }
    }

    /// Answers as a Taiyaku server whose library has one series.
    func listTaiyakuSeries(_ title: String) {
        self["/api/library/status"] = .feed(#"{"libraries":[],"restricted":false}"#)
        self["/api/library/series"] = .feed(#"""
        {"series":[{"id":1,"title":"\#(title)","works":1,"editions":1,"aligned":0,"added":1,"unread":1}],"unfiled":[]}
        """#)
    }

    /// How often it was asked for this address.
    func requestCount(for path: String) -> Int {
        requests.filter { $0.url?.path == path }.count
    }

    /// Gives the next requests for one address no answer.
    func dropRequests(for path: String, count: Int) {
        lock.withLock { requestsToDrop[path] = count }
    }

    fileprivate func answer(_ request: URLRequest) -> Answer {
        let url = request.url!
        let path = url.path + (url.query.map { "?\($0)" } ?? "")
        let (gate, answer): (Gate?, Answer?) = lock.withLock {
            received.append(request)
            if let count = requestsToDrop[path], count > 0 {
                requestsToDrop[path] = count - 1
                return (gates[path], .failure(.timedOut))
            }
            return (gates[path], answers[path])
        }
        gate?.pass()
        return answer ?? .status(404)
    }

    /// What a server sends to someone who has to sign in.
    static let signIn = """
    {"id":"https://catalog.local/auth","title":"Sign in","links":[{"rel":"help","href":"https://komga.org"},
     {"rel":"logo","href":"/logo.png"}],"authentication":[{"type":"http://opds-spec.org/auth/basic"}]}
    """

    /// A feed that lists series, and other lists under the titles given.
    static func navigation(_ series: [String], links: [(String, String)] = [], next: String? = nil) -> String {
        feed(volumes: [], links: series.map { ($0, "/series/\($0)") } + links, next: next)
    }

    /// A feed that lists series, and links whose other attributes are given.
    static func navigation(_ series: [String], links: [(String, String, String)]) -> String {
        let all = series.map { ($0, "/series/\($0)", #""type":"application/opds+json""#) } + links
        let navigation = all.map { #"{"title":"\#($0)","href":"\#($1)",\#($2)}"# }.joined(separator: ",")
        return #"{"metadata":{"title":"Feed"},"navigation":[\#(navigation)]}"#
    }

    /// A feed that lists volumes.
    static func volumes(_ names: [String], links: [(String, String)] = [], next: String? = nil) -> String {
        feed(volumes: names.map(volume), links: links, next: next)
    }

    static func volume(_ name: String) -> String {
        """
        {"metadata":{"identifier":"\(name)","title":"\(name)","numberOfPages":10},
         "links":[{"rel":"http://opds-spec.org/acquisition","href":"/files/\(name).cbz","type":"application/x-cbz"}]}
        """
    }

    static func epub(_ name: String) -> String {
        """
        {"metadata":{"identifier":"\(name)","title":"\(name)"},
         "links":[{"rel":"http://opds-spec.org/acquisition","href":"/files/\(name).epub","type":"application/epub+zip"}]}
        """
    }

    static func atom(_ entries: [String]) -> Answer {
        .page(
            #"<feed xmlns="http://www.w3.org/2005/Atom"><id>feed</id><title>Feed</title>\#(entries.joined())</feed>"#,
            type: "application/atom+xml;profile=opds-catalog"
        )
    }

    static func atomList(_ title: String, _ href: String) -> String {
        atomList(title, href, id: href)
    }

    static func atomList(_ title: String, _ href: String, id: String) -> String {
        """
        <entry><title>\(title)</title><id>\(id)</id>
         <link rel="subsection" type="application/atom+xml;profile=opds-catalog" href="\(href)"/></entry>
        """
    }

    /// Calibre lists a book that has no file with its cover alone.
    static func atomBook(_ name: String, hasFile: Bool = true, file path: String? = nil) -> String {
        let href = path ?? "/get/\(name)"
        let file = #"<link rel="http://opds-spec.org/acquisition" type="application/epub+zip" href="\#(href)"/>"#
        return """
        <entry><title>\(name)</title><id>\(name)</id>\(hasFile ? file : "")
         <link rel="http://opds-spec.org/image" type="image/jpeg" href="/cover"/></entry>
        """
    }

    static func feed(volumes: [String], links: [(String, String)] = [], next: String? = nil) -> String {
        let navigation = links.map { title, href in
            #"{"title":"\#(title)","href":"\#(href)","type":"application/opds+json"}"#
        }
        let pages = next.map { #"{"rel":"next","href":"\#($0)","type":"application/opds+json"}"# } ?? ""
        return """
        {"metadata":{"title":"Feed"},"links":[\(pages)],
         "navigation":[\(navigation.joined(separator: ","))],
         "publications":[\(volumes.joined(separator: ","))]}
        """
    }
}

private final class CatalogProtocol: URLProtocol, @unchecked Sendable {
    static let servers = Locked<[String: CatalogServer]>([:])
    // Held answers block a thread each.
    private static let queue = DispatchQueue(label: "CatalogProtocol", attributes: .concurrent)
    private let isAnswered = Locked(false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.queue.async { [self] in
            guard let url = request.url, let server = Self.servers.withLock({ $0[url.host ?? ""] }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
                return
            }
            let status: Int
            let body: String
            var type = "application/opds+json"
            let answer = server.answer(request)
            isAnswered.withLock { $0 = true }
            switch answer {
            case .failure(let code):
                client?.urlProtocol(self, didFailWithError: URLError(code))
                return
            case .status(let code):
                (status, body) = (code, "")
            case .feed(let feed):
                (status, body) = (200, feed)
            case .page(let page, let pageType):
                (status, body, type) = (200, page, pageType)
            }
            let headers = ["Content-Type": type]
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        guard !isAnswered.withLock({ $0 }) else { return }
        Self.servers.withLock { $0[request.url?.host ?? ""] }?.noteEarlyEnd(of: request)
    }
}

private final class CredentialsThatCanFail: CredentialProvider {
    let fails = Locked(false)
    private let stored = InMemoryCredentialProvider()

    func credentials(for authRef: String) throws -> SourceCredentials? {
        try stored.credentials(for: authRef)
    }

    func saveCredentials(_ credentials: SourceCredentials, for authRef: String) throws {
        if fails.withLock({ $0 }) { throw CocoaError(.fileWriteUnknown) }
        try stored.saveCredentials(credentials, for: authRef)
    }

    func deleteCredentials(for authRef: String) throws {
        try stored.deleteCredentials(for: authRef)
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.withLock { body(&value) }
    }
}
